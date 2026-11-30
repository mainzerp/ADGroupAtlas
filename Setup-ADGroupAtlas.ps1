#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Complete ADGroupAtlas setup including the Microsoft Entra export (client secret).

.DESCRIPTION
  1. Downloads ADGroupAtlas from GitHub
  2. Checks Active Directory access over LDAPS (port 636) with the service account
  3. Installs the Microsoft Graph PowerShell modules (if missing)
  4. Creates a single-tenant Entra app registration with the required Graph application
     permissions, grants admin consent and creates a client secret
  5. Runs Install-ADGroupAtlas.ps1 with the Entra parameters and a scheduled export

  Run in an elevated Windows PowerShell on the management server. Active Directory is read
  over LDAPS only: the domain controller needs a server certificate that this computer trusts.
  Neither RSAT nor Active Directory Web Services is required. The Entra sign-in needs Global
  Administrator or Privileged Role Administrator (admin consent for application permissions).
#>
[CmdletBinding()]
param(
    [string]$InstallPath = 'C:\ADGroupAtlas',
    [string]$AppName = 'ADGroupAtlas Export',
    [PSCredential]$ServiceCredential = (Get-Credential -Message 'Active Directory account (DOMAIN\user or user@domain) with read access to AD. It is also used for the scheduled export.'),
    [string]$AdServer,   # Domain controller FQDN, for example dc01.contoso.com. Default: found through DNS.
    [ValidateRange(5,1440)][int]$IntervalMinutes = 60,
    [ValidateRange(1,24)][int]$SecretValidMonths = 12,
    [switch]$IncludeHiddenMembership,
    [string]$Ref = 'main'
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$InstallPath = [IO.Path]::GetFullPath($InstallPath)

function Invoke-Retry([scriptblock]$Action, [int]$Attempts = 8, [int]$DelaySeconds = 10) {
    for ($i = 1; $i -le $Attempts; $i++) {
        try { return & $Action }
        catch {
            if ($i -eq $Attempts) { throw }
            Write-Host "  Entra replication pending, retrying in ${DelaySeconds}s ($i/$Attempts)..."
            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

# --- 0. Preconditions ---------------------------------------------------------------------
if (Test-Path $InstallPath) { throw "$InstallPath already exists. Choose a new installation directory." }
if (Get-ScheduledTask -TaskName 'ADGroupAtlas Export' -ErrorAction SilentlyContinue) { throw 'Scheduled task "ADGroupAtlas Export" already exists.' }

$app = $null
$work = Join-Path ([IO.Path]::GetTempPath()) ('ADGroupAtlas-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    # --- 1. Download ADGroupAtlas ---------------------------------------------------------
    Write-Host '[1/5] Downloading ADGroupAtlas from GitHub'
    $zip = Join-Path $work 'source.zip'
    Invoke-WebRequest -Uri "https://github.com/mainzerp/ADGroupAtlas/archive/$Ref.zip" -OutFile $zip -UseBasicParsing
    Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'src')
    $source = (Get-ChildItem (Join-Path $work 'src') -Directory | Select-Object -First 1).FullName
    Get-ChildItem $source -Recurse -File | Unblock-File

    # --- 2. Active Directory over LDAPS ---------------------------------------------------
    # Checked before Entra, so a failure here does not leave an Entra app behind.
    Write-Host '[2/5] Checking Active Directory access over LDAPS (port 636)'
    . (Join-Path $source 'Scripts\AdLdap.ps1')
    $probeCredential = $ServiceCredential
    $needsDomain = $ServiceCredential.UserName -notmatch '[\\@]'
    if ($needsDomain) {
        # No domain given: try user@<domain of this computer>.
        $computer = Get-CimInstance Win32_ComputerSystem
        if (!$computer.PartOfDomain) { throw 'Enter the account as DOMAIN\user or user@domain (this computer is not domain-joined).' }
        $probeCredential = New-Object System.Management.Automation.PSCredential ("$($ServiceCredential.UserName)@$($computer.Domain)", $ServiceCredential.Password)
    }
    $ad = Connect-AtlasAd -Credential $probeCredential -Server $AdServer
    if ($needsDomain -and $ad.NetBiosName) {
        # The installer, ACLs and the scheduled task need DOMAIN\user.
        $ServiceCredential = New-Object System.Management.Automation.PSCredential ("$($ad.NetBiosName)\$($ServiceCredential.UserName)", $ServiceCredential.Password)
    } elseif ($needsDomain) {
        $ServiceCredential = $probeCredential
    }
    Write-Host "  Active Directory OK: $($ad.DnsRoot) via ldaps://$($ad.Server), account $($ServiceCredential.UserName)"

    # --- 3. Microsoft Graph modules -------------------------------------------------------
    Write-Host '[3/5] Checking Microsoft Graph PowerShell modules'
    foreach ($module in 'Microsoft.Graph.Authentication', 'Microsoft.Graph.Applications') {
        if (!(Get-Module -ListAvailable $module | Where-Object { $_.Version -ge [version]'2.0.0' })) {
            Install-Module $module -Scope AllUsers -MinimumVersion 2.0.0 -Force -AllowClobber
        }
    }
    Import-Module Microsoft.Graph.Authentication, Microsoft.Graph.Applications

    # --- 4. Entra app registration --------------------------------------------------------
    Write-Host '[4/5] Creating the Entra app registration'
    $graphScopes = 'Application.ReadWrite.All', 'AppRoleAssignment.ReadWrite.All'
    try {
        # WAM sign-in often fails in elevated sessions and on servers; use the system browser instead.
        try { Set-MgGraphOption -EnableLoginByWAM $false } catch { }
        Write-Host '  A browser window opens: sign in as Global Administrator or Privileged Role Administrator.'
        Connect-MgGraph -Scopes $graphScopes -ContextScope Process -NoWelcome | Out-Null
    } catch {
        Write-Warning "Browser sign-in failed: $($_.Exception.Message)"
        Write-Host '  Falling back to device code: open the URL shown below on any device and enter the code.'
        # Do not pipe to Out-Null: that would hide the device code message.
        Connect-MgGraph -Scopes $graphScopes -UseDeviceAuthentication -ContextScope Process -NoWelcome
    }
    try {
        $tenantId = (Get-MgContext).TenantId
        Write-Host "  Signed in to Entra as $((Get-MgContext).Account), tenant $tenantId"
        if (Get-MgApplication -Filter "displayName eq '$AppName'") { throw "An app registration named '$AppName' already exists. Remove it or use -AppName." }

        $graphAppId = '00000003-0000-0000-c000-000000000000'
        $graphSp = Get-MgServicePrincipal -Filter "appId eq '$graphAppId'"
        $permissionNames = @('GroupMember.Read.All', 'User.Read.All')
        if ($IncludeHiddenMembership) { $permissionNames += 'Member.Read.Hidden' }
        $roles = foreach ($name in $permissionNames) {
            $role = $graphSp.AppRoles | Where-Object { $_.Value -eq $name -and $_.AllowedMemberTypes -contains 'Application' }
            if (!$role) { throw "Graph application permission $name not found." }
            $role
        }

        $app = New-MgApplication -DisplayName $AppName -SignInAudience 'AzureADMyOrg' -RequiredResourceAccess @(
            @{ ResourceAppId = $graphAppId; ResourceAccess = @($roles | ForEach-Object { @{ Id = $_.Id; Type = 'Role' } }) }
        )
        Write-Host "  App created: $($app.DisplayName) (client ID $($app.AppId))"

        $sp = Invoke-Retry { New-MgServicePrincipal -AppId $app.AppId }
        foreach ($role in $roles) {
            Invoke-Retry {
                New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $sp.Id -PrincipalId $sp.Id -ResourceId $graphSp.Id -AppRoleId $role.Id | Out-Null
            }
            Write-Host "  Admin consent granted: $($role.Value)"
        }

        $expires = (Get-Date).AddMonths($SecretValidMonths)
        $credential = Add-MgApplicationPassword -ApplicationId $app.Id -PasswordCredential @{ DisplayName = 'ADGroupAtlas'; EndDateTime = $expires }
        $secret = ConvertTo-SecureString $credential.SecretText -AsPlainText -Force
        $credential = $null
        Write-Host "  Client secret created, valid until $($expires.ToString('yyyy-MM-dd'))"
    } finally {
        Disconnect-MgGraph | Out-Null
    }

    # Let the new permissions and secret propagate before the first export.
    Write-Host '  Waiting 60 seconds for Entra propagation'
    Start-Sleep -Seconds 60

    # --- 5. Install, first export and scheduled task --------------------------------------
    Write-Host '[5/5] Installing ADGroupAtlas'
    $installParams = @{
        InstallPath       = $InstallPath
        Credential        = $ServiceCredential
        Schedule          = $true
        IntervalMinutes   = $IntervalMinutes
        EntraTenantId     = $tenantId
        EntraClientId     = $app.AppId
        EntraClientSecret = $secret
    }
    if ($AdServer) { $installParams.AdServer = $AdServer }
    & (Join-Path $source 'Install-ADGroupAtlas.ps1') @installParams
} catch {
    if ($app) { Write-Warning "Setup failed after the Entra app was created. App: '$AppName', client ID $($app.AppId). Remove it in Entra before re-running." }
    throw
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Done. Open: $InstallPath\Web\index.html"
Write-Host "Entra tenant:  $tenantId"
Write-Host "Entra app:     $AppName ($($app.AppId))"
Write-Host "Secret expiry: $($expires.ToString('yyyy-MM-dd')) -> rotate before then with Scripts\Set-EntraClientSecret.ps1"
Write-Host 'The service account needs "Log on as a batch job" on this server. Check Logs\export.log after the first scheduled run.'

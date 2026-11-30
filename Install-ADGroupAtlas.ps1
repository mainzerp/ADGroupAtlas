#Requires -Version 5.1
[CmdletBinding()]
param(
  [string]$InstallPath='C:\ADGroupAtlas',
  [switch]$Schedule,
  [PSCredential]$Credential,
  [string]$AdServer,
  [ValidateRange(5,1440)][int]$IntervalMinutes=60,
  [guid]$EntraTenantId = [guid]::Empty,
  [guid]$EntraClientId = [guid]::Empty,
  [ValidatePattern('^[0-9a-fA-F]{40}$')][string]$EntraCertificateThumbprint,
  [SecureString]$EntraClientSecret
)
$ErrorActionPreference='Stop'
$InstallPath=[IO.Path]::GetFullPath($InstallPath)
if(Test-Path $InstallPath){throw 'Choose a new installation directory. Existing data will not be overwritten.'}
if($Schedule -and !$Credential){throw 'Scheduling requires -Credential.'}
$exportParams = @{}
$entraArguments = ''
$adArguments = ''
$secretFile = Join-Path $InstallPath 'Config\entra-client-secret.bin'
if ($EntraTenantId -ne [guid]::Empty -or $EntraClientId -ne [guid]::Empty -or $EntraCertificateThumbprint -or $EntraClientSecret) {
  if ($EntraTenantId -eq [guid]::Empty -or $EntraClientId -eq [guid]::Empty -or (!$EntraCertificateThumbprint -eq !$EntraClientSecret)) {
    throw 'Entra export requires EntraTenantId, EntraClientId and exactly one of EntraCertificateThumbprint or EntraClientSecret.'
  }
  $exportParams.EntraTenantId = $EntraTenantId
  $exportParams.EntraClientId = $EntraClientId
  $entraArguments = " -EntraTenantId $EntraTenantId -EntraClientId $EntraClientId"
  if ($EntraClientSecret) {
    $exportParams.EntraClientSecretFile = $secretFile
    $entraArguments += " -EntraClientSecretFile `"$secretFile`""
  } else {
    $exportParams.EntraCertificateThumbprint = $EntraCertificateThumbprint
    $entraArguments += " -EntraCertificateThumbprint $EntraCertificateThumbprint"
  }
}
# Verify LDAPS access before anything is installed.
. (Join-Path $PSScriptRoot 'Scripts\AdLdap.ps1')
if ($Credential) { $exportParams.Credential = $Credential }
if ($AdServer) {
  $exportParams.AdServer = $AdServer
  $adArguments = " -AdServer $AdServer"
}
$ad = Connect-AtlasAd -Credential $Credential -Server $AdServer
Write-Host "Active Directory reachable over LDAPS: $($ad.DnsRoot) via $($ad.Server)"
if($Schedule -and (Get-ScheduledTask -TaskName 'ADGroupAtlas Export' -ErrorAction SilentlyContinue)){throw 'Task already exists.'}
New-Item -ItemType Directory -Path $InstallPath | Out-Null
# Restrict sensitive files to administrators, SYSTEM and installer identity.
$identity=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
& icacls.exe $InstallPath /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' "*$($identity):(OI)(CI)F" | Out-Null
if($LASTEXITCODE -ne 0){throw 'Failed to secure installation directory.'}
foreach($folder in 'Scripts','Web','Config','Logs'){New-Item -ItemType Directory -Path (Join-Path $InstallPath $folder) | Out-Null; Copy-Item (Join-Path $PSScriptRoot "$folder\*") (Join-Path $InstallPath $folder) -Recurse -Force -ErrorAction SilentlyContinue}
Copy-Item (Join-Path $PSScriptRoot 'Uninstall-ADGroupAtlas.ps1') $InstallPath
Copy-Item (Join-Path $PSScriptRoot 'Update-ADGroupAtlas.ps1') $InstallPath
Copy-Item (Join-Path $PSScriptRoot 'README.md') $InstallPath
Copy-Item (Join-Path $PSScriptRoot 'docs') $InstallPath -Recurse
if ($EntraClientSecret) { & (Join-Path $InstallPath 'Scripts\Set-EntraClientSecret.ps1') -Path $secretFile -Secret $EntraClientSecret }
$script=Join-Path $InstallPath 'Scripts\Export-ADGroupAtlas.ps1'
& $script @exportParams
if($Schedule){
  $account=$Credential.UserName
  foreach($folder in 'Web','Logs'){ & icacls.exe (Join-Path $InstallPath $folder) /grant "$($account):(OI)(CI)M" | Out-Null; if($LASTEXITCODE){throw 'Service account ACL failed.'} }
  & icacls.exe $InstallPath /grant "$($account):RX" | Out-Null
  if($LASTEXITCODE){throw 'Service account ACL failed for the installation directory.'}
  & icacls.exe (Join-Path $InstallPath 'Scripts') /grant "$($account):(OI)(CI)RX" | Out-Null
  if($LASTEXITCODE){throw 'Service account ACL failed.'}
  if ($EntraClientSecret) {
    & icacls.exe $secretFile /grant "$($account):R" | Out-Null
    if($LASTEXITCODE){throw 'Service account ACL failed for the Entra client secret.'}
  }
  $action=New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument "-NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File `"$script`"$adArguments$entraArguments"
  $trigger=New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
  $settings=New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable
  Register-ScheduledTask -TaskName 'ADGroupAtlas Export' -Action $action -Trigger $trigger -Settings $settings -User $account -Password $Credential.GetNetworkCredential().Password -RunLevel Limited | Out-Null
}
Write-Host "Installed: $InstallPath\Web\index.html"

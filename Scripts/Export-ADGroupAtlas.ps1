# Read-only export; run in Windows PowerShell with RSAT ActiveDirectory module.
param(
    [string]$OutputPath = (Join-Path $PSScriptRoot '..\Web\ADGroupAtlas.json'),
    [PSCredential]$Credential,
    [guid]$EntraTenantId = [guid]::Empty,
    [guid]$EntraClientId = [guid]::Empty,
    [ValidatePattern('^[0-9a-fA-F]{40}$')][string]$EntraCertificateThumbprint,
    [string]$EntraClientSecretFile
)
$ErrorActionPreference = 'Stop'
$includeEntra = $EntraTenantId -ne [guid]::Empty -or $EntraClientId -ne [guid]::Empty -or $EntraCertificateThumbprint -or $EntraClientSecretFile
if ($includeEntra -and ($EntraTenantId -eq [guid]::Empty -or $EntraClientId -eq [guid]::Empty -or (!$EntraCertificateThumbprint -eq !$EntraClientSecretFile))) {
    throw 'Entra export requires EntraTenantId, EntraClientId and exactly one of EntraCertificateThumbprint or EntraClientSecretFile.'
}
if ($EntraClientSecretFile) { $EntraClientSecretFile = [IO.Path]::GetFullPath($EntraClientSecretFile) }
$OutputPath = [IO.Path]::GetFullPath($OutputPath)
$logDir = Join-Path $PSScriptRoot '..\Logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir 'export.log'
$tmp = $OutputPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
try {
Import-Module ActiveDirectory
$adParams = @{}
if ($Credential) {
    $adParams.Credential = $Credential
    $domain = Get-ADDomain -Current LocalComputer @adParams
    $adParams.Server = $domain.DNSRoot
} else {
    $domain = Get-ADDomain
}
$nodes = [System.Collections.Generic.List[object]]::new()
$edges = [System.Collections.Generic.List[object]]::new()
$map = @{}
function Add-Node($obj, $type) {
    $id = [string]$obj.DistinguishedName
    $map[$id] = $true
    $nodes.Add([ordered]@{ id=$id; label=[string]$obj.Name; type=$type; dn=$id; sam=$obj.SamAccountName; description=$obj.Description; enabled=$obj.Enabled; groupCategory=if ($type -eq 'group') { [string]$obj.GroupCategory } else { $null }; groupScope=if ($type -eq 'group') { [string]$obj.GroupScope } else { $null } })
    if ($includeEntra -and $obj.SID) { $nodes[$nodes.Count - 1].sid = [string]$obj.SID }
}
$nodes.Add([ordered]@{id=$domain.DistinguishedName;label=$domain.DNSRoot;type='domain';dn=$domain.DistinguishedName})
$map[$domain.DistinguishedName] = $true
Get-ADOrganizationalUnit @adParams -Filter * -Properties Description | ForEach-Object { Add-Node $_ 'ou' }
Get-ADObject @adParams -LDAPFilter '(objectClass=container)' -Properties Description | ForEach-Object { Add-Node $_ 'ou' }
$groups = @(Get-ADGroup @adParams -Filter * -Properties Description,Member)
$groupBySid = @{}
$groups | ForEach-Object { Add-Node $_ 'group'; $groupBySid[[string]$_.SID] = $_.DistinguishedName }
Get-ADUser @adParams -Filter * -Properties Description,Enabled,PrimaryGroupID | ForEach-Object {
    Add-Node $_ 'user'
    $primarySid = "$($domain.DomainSID)-$($_.PrimaryGroupID)"
    $primary = $groupBySid[$primarySid]
    if ($primary) { $edges.Add(@{from=$primary;to=$_.DistinguishedName;relation='member'}) }
}
Get-ADComputer @adParams -Filter * -Properties Description,Enabled | ForEach-Object { Add-Node $_ 'computer' }
foreach ($group in $groups) {
    foreach ($member in $group.Member) {
        if ($map.ContainsKey($member)) { $edges.Add(@{from=$group.DistinguishedName;to=$member;relation='member'}) }
    }
}
foreach ($node in $nodes) {
    if ($node.type -eq 'domain') { continue }
    # Match escaped character pairs before looking for the RDN separator.
    if ($node.id -match '(?s)^(?:\\.|[^\\,])*,(.+)$' -and $map.ContainsKey($Matches[1])) {
        $edges.Add(@{from=$Matches[1];to=$node.id;relation='contains'})
    }
}
if ($includeEntra) {
    & (Join-Path $PSScriptRoot 'Add-EntraSnapshot.ps1') -TenantId $EntraTenantId -ClientId $EntraClientId -CertificateThumbprint $EntraCertificateThumbprint -ClientSecretFile $EntraClientSecretFile -Nodes $nodes -Edges $edges
}
$json = @{domain=$domain.DNSRoot;exportedAt=[DateTime]::UtcNow.ToString('o');nodes=@($nodes.ToArray());edges=@($edges.ToArray())} | ConvertTo-Json -Depth 6
[IO.File]::WriteAllText($tmp,$json,(New-Object System.Text.UTF8Encoding($false)))
if ([IO.File]::Exists($OutputPath)) { [IO.File]::Replace($tmp,$OutputPath,[NullString]::Value) } else { [IO.File]::Move($tmp,$OutputPath) }
Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) OK nodes=$($nodes.Count) edges=$($edges.Count)"
Write-Host "Export: $OutputPath ($($nodes.Count) nodes, $($edges.Count) edges)"

} catch { Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) ERROR $($_.Exception.Message)"; throw }
finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }

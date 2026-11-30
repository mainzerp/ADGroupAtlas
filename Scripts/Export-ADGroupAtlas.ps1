# Read-only export over LDAPS (port 636); needs neither RSAT nor Active Directory Web Services.
param(
    [string]$OutputPath = (Join-Path $PSScriptRoot '..\Web\ADGroupAtlas.json'),
    [PSCredential]$Credential,
    [string]$AdServer,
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
# The same data as a script next to index.html: a page opened from disk (file://) may load a script, but browsers
# block it from fetching the JSON file.
$dataScript = Join-Path ([IO.Path]::GetDirectoryName($OutputPath)) 'ADGroupAtlas.data.js'
$tmpScript = $dataScript + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
try {
. (Join-Path $PSScriptRoot 'AdLdap.ps1')
$ad = Connect-AtlasAd -Credential $Credential -Server $AdServer
$domain = [pscustomobject]@{ DNSRoot = $ad.DnsRoot; DistinguishedName = $ad.DefaultNC; DomainSID = $ad.DomainSid }
$nodes = [System.Collections.Generic.List[object]]::new()
$edges = [System.Collections.Generic.List[object]]::new()
$map = @{}
function Add-Node($row, $type) {
    $id = [string](Get-AtlasFirst $row 'distinguishedname')
    $map[$id] = $true
    $sid = ConvertTo-AtlasSid (Get-AtlasFirst $row 'objectsid')
    $uac = Get-AtlasFirst $row 'useraccountcontrol'
    $groupType = Get-AtlasFirst $row 'grouptype'
    $enabled = $null
    if ($null -ne $uac) { $enabled = ([int]$uac -band 2) -eq 0 }
    $category = $null
    $scope = $null
    if ($type -eq 'group') {
        $category = if (([int]$groupType -band [int]::MinValue) -ne 0) { 'Security' } else { 'Distribution' }
        $scope = if (([int]$groupType -band 2) -ne 0) { 'Global' } elseif (([int]$groupType -band 4) -ne 0) { 'DomainLocal' } elseif (([int]$groupType -band 8) -ne 0) { 'Universal' } else { $null }
    }
    $nodes.Add([ordered]@{ id=$id; label=[string](Get-AtlasFirst $row 'name'); type=$type; dn=$id; sam=(Get-AtlasFirst $row 'samaccountname'); description=(Get-AtlasFirst $row 'description'); enabled=$enabled; groupCategory=$category; groupScope=$scope })
    if ($includeEntra -and $sid) { $nodes[$nodes.Count - 1].sid = $sid }
}
$nodes.Add([ordered]@{id=$domain.DistinguishedName;label=$domain.DNSRoot;type='domain';dn=$domain.DistinguishedName})
$map[$domain.DistinguishedName] = $true
$baseProps = 'name','distinguishedname','description'
Search-AtlasAd $ad -Filter '(objectClass=organizationalUnit)' -Properties $baseProps | ForEach-Object { Add-Node $_ 'ou' }
# CN= containers, including CN=Builtin (class builtinDomain) for the built-in groups. Containers
# without exported objects below them are removed further down.
$containerIds = @{}
Search-AtlasAd $ad -Filter '(|(objectClass=container)(objectClass=builtinDomain))' -Properties $baseProps | ForEach-Object {
    Add-Node $_ 'ou'
    $containerIds[[string](Get-AtlasFirst $_ 'distinguishedname')] = $true
}
$groups = @(Search-AtlasAd $ad -Filter '(objectClass=group)' -Properties ($baseProps + 'samaccountname','grouptype','member','objectsid'))
$groupBySid = @{}
$groups | ForEach-Object { Add-Node $_ 'group'; $groupBySid[(ConvertTo-AtlasSid (Get-AtlasFirst $_ 'objectsid'))] = [string](Get-AtlasFirst $_ 'distinguishedname') }
Search-AtlasAd $ad -Filter '(&(objectCategory=person)(objectClass=user))' -Properties ($baseProps + 'samaccountname','useraccountcontrol','primarygroupid','objectsid') | ForEach-Object {
    Add-Node $_ 'user'
    $primarySid = "$($domain.DomainSID)-$(Get-AtlasFirst $_ 'primarygroupid')"
    $primary = $groupBySid[$primarySid]
    if ($primary) { $edges.Add(@{from=$primary;to=[string](Get-AtlasFirst $_ 'distinguishedname');relation='member'}) }
}
Search-AtlasAd $ad -Filter '(objectCategory=computer)' -Properties ($baseProps + 'samaccountname','useraccountcontrol','objectsid') | ForEach-Object { Add-Node $_ 'computer' }
foreach ($group in $groups) {
    $groupDn = [string](Get-AtlasFirst $group 'distinguishedname')
    foreach ($member in (Get-AtlasGroupMembers $ad $group)) {
        if ($map.ContainsKey($member)) { $edges.Add(@{from=$groupDn;to=$member;relation='member'}) }
    }
}
$removedContainers = Remove-AtlasEmptyContainers -Nodes $nodes -Map $map -ContainerIds $containerIds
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
[IO.File]::WriteAllText($tmpScript,'window.ADGroupAtlasData=' + $json + ';',(New-Object System.Text.UTF8Encoding($false)))
if ([IO.File]::Exists($dataScript)) { [IO.File]::Replace($tmpScript,$dataScript,[NullString]::Value) } else { [IO.File]::Move($tmpScript,$dataScript) }
Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) OK nodes=$($nodes.Count) edges=$($edges.Count) emptyContainersSkipped=$removedContainers"
Write-Host "Export: $OutputPath ($($nodes.Count) nodes, $($edges.Count) edges)"

} catch { Add-Content -LiteralPath $log -Value "$(Get-Date -Format o) ERROR $($_.Exception.Message)"; throw }
finally { foreach ($file in $tmp, $tmpScript) { if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force } } }

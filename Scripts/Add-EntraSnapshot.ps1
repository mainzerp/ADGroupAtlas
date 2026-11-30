# Adds Microsoft Graph group data to the in-memory AD export before publication.
param(
    [guid]$TenantId,
    [guid]$ClientId,
    [string]$CertificateThumbprint,
    [string]$ClientSecretFile,
    [System.Collections.Generic.List[object]]$Nodes,
    [System.Collections.Generic.List[object]]$Edges
)
$ErrorActionPreference = 'Stop'

function Get-GraphCollection([uri]$Uri) {
    while ($Uri) {
        if ($Uri.Scheme -ne 'https' -or $Uri.Authority -ne 'graph.microsoft.com' -or !$Uri.AbsolutePath.StartsWith('/v1.0/')) {
            throw 'Unexpected Microsoft Graph paging URL.'
        }
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType Hashtable
        if (!$page.ContainsKey('value')) { throw 'Microsoft Graph returned an invalid collection.' }
        foreach ($item in $page.value) { $item }
        $Uri = $page['@odata.nextLink']
    }
}

function Get-UniqueSidIndex($Items, [string]$Property) {
    $index = @{}
    foreach ($item in $Items) {
        $sid = $item[$Property]
        if (!$sid) { continue }
        if ($index.ContainsKey($sid)) { $index[$sid] = $null }
        else { $index[$sid] = $item }
    }
    return $index
}

function Add-EntraObject($Cloud, [string]$Type, $LocalBySid, $CloudBySid) {
    $id = [string]$Cloud.id
    $sid = $Cloud.onPremisesSecurityIdentifier
    $synced = $Cloud.onPremisesSyncEnabled -eq $true
    $node = $null
    if ($synced -and $sid -and $CloudBySid[$sid].id -eq $id -and $LocalBySid[$sid].type -eq $Type) {
        $node = $LocalBySid[$sid]
    }
    if ($node) {
        $node.source = 'hybrid'
    } else {
        $label = $Cloud.displayName
        if (!$label) { $label = $id }
        $node = [ordered]@{
            id = "entra:${TenantId}:$id"
            label = $label
            type = $Type
            source = 'entra'
            description = $Cloud.description
        }
        if ($null -ne $Cloud.accountEnabled) { $node.enabled = $Cloud.accountEnabled }
        $Nodes.Add($node)
    }
    $node.entraId = $id
    if ($synced) { $node.onPremisesSyncEnabled = $true }
    if ($Cloud.mail) { $node.mail = $Cloud.mail }
    if ($Cloud.userPrincipalName) { $node.upn = $Cloud.userPrincipalName }
    return $node
}

if (!$CertificateThumbprint -eq !$ClientSecretFile) { throw 'Specify exactly one of CertificateThumbprint or ClientSecretFile.' }
Import-Module Microsoft.Graph.Authentication
if ($CertificateThumbprint) {
    $certificate = Get-Item -LiteralPath "Cert:\LocalMachine\My\$CertificateThumbprint"
    if (!$certificate.HasPrivateKey) { throw 'The Entra certificate must have a private key.' }
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -Certificate $certificate -ContextScope Process -NoWelcome | Out-Null
} else {
    Add-Type -AssemblyName System.Security
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($ClientSecretFile), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    $secureSecret = New-Object System.Security.SecureString
    try {
        foreach ($char in [Text.Encoding]::UTF8.GetChars($bytes)) { $secureSecret.AppendChar($char) }
    } finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
    $secureSecret.MakeReadOnly()
    $secretCredential = New-Object System.Management.Automation.PSCredential ([string]$ClientId), $secureSecret
    Connect-MgGraph -TenantId $TenantId -ClientSecretCredential $secretCredential -ContextScope Process -NoWelcome | Out-Null
}
try {
    $cloudGroups = @{}
    $cloudUsers = @{}
    $groupUrl = 'https://graph.microsoft.com/v1.0/groups?$select=id,displayName,description,mail,mailEnabled,securityEnabled,groupTypes,onPremisesSyncEnabled,onPremisesSecurityIdentifier'
    $userUrl = 'https://graph.microsoft.com/v1.0/users?$select=id,displayName,mail,userPrincipalName,accountEnabled,onPremisesSyncEnabled,onPremisesSecurityIdentifier'
    foreach ($group in (Get-GraphCollection $groupUrl)) { $cloudGroups[$group.id] = $group }
    foreach ($user in (Get-GraphCollection $userUrl)) { $cloudUsers[$user.id] = $user }

    $localBySid = Get-UniqueSidIndex $Nodes 'sid'
    $groupsBySid = Get-UniqueSidIndex $cloudGroups.Values 'onPremisesSecurityIdentifier'
    $usersBySid = Get-UniqueSidIndex $cloudUsers.Values 'onPremisesSecurityIdentifier'
    $mapped = @{}
    foreach ($group in ($cloudGroups.Values | Sort-Object displayName,id)) {
        $node = Add-EntraObject $group 'group' $localBySid $groupsBySid
        $node.groupKind = if ($group.groupTypes -contains 'Unified') { 'Microsoft 365' }
            elseif ($group.mailEnabled -and $group.securityEnabled) { 'Mail-enabled security' }
            elseif ($group.mailEnabled) { 'Distribution' }
            elseif ($group.securityEnabled) { 'Security' }
            else { 'Group' }
        if ($node.source -eq 'entra' -and $node.groupKind -ne 'Microsoft 365') {
            if ($group.securityEnabled) { $node.groupCategory = 'Security' }
            elseif ($group.mailEnabled) { $node.groupCategory = 'Distribution' }
        }
        $node.dynamicMembership = $group.groupTypes -contains 'DynamicMembership'
        $mapped[$group.id] = $node
    }

    # Index memberships by group and member ID to retain nested edges without duplicates.
    $memberships = @{}
    foreach ($edge in $Edges) {
        if ($edge.relation -ne 'member') { continue }
        if (!$memberships.ContainsKey($edge.from)) { $memberships[$edge.from] = @{} }
        $memberships[$edge.from][$edge.to] = $edge
    }
    foreach ($group in $cloudGroups.Values) {
        $groupId = $mapped[$group.id].id
        if (!$memberships.ContainsKey($groupId)) { $memberships[$groupId] = @{} }
        $groupEdges = $memberships[$groupId]
        foreach ($member in (Get-GraphCollection "https://graph.microsoft.com/v1.0/groups/$($group.id)/members")) {
            if (!$mapped.ContainsKey($member.id)) {
                $type = switch ($member['@odata.type']) {
                    '#microsoft.graph.user' { 'user' }
                    '#microsoft.graph.group' { 'group' }
                    '#microsoft.graph.device' { 'computer' }
                    '#microsoft.graph.orgContact' { 'contact' }
                    '#microsoft.graph.servicePrincipal' { 'servicePrincipal' }
                    default { 'directoryObject' }
                }
                $details = $member
                if ($type -eq 'user' -and $cloudUsers.ContainsKey($member.id)) { $details = $cloudUsers[$member.id] }
                $mapped[$member.id] = Add-EntraObject $details $type $localBySid $usersBySid
            }
            $memberId = $mapped[$member.id].id
            if ($groupEdges.ContainsKey($memberId)) {
                $edge = $groupEdges[$memberId]
                if (!$edge.source) { $edge.source = 'hybrid' }
            } else {
                $edge = @{ from = $groupId; to = $memberId; relation = 'member'; source = 'entra' }
                $Edges.Add($edge)
                $groupEdges[$memberId] = $edge
            }
        }
    }
} finally {
    Disconnect-MgGraph | Out-Null
}

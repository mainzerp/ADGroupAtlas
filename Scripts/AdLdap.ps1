# Read-only Active Directory access over LDAPS (TLS, port 636) with System.DirectoryServices.
# Plain LDAP (port 389) is never used. Needs neither the RSAT ActiveDirectory module nor
# Active Directory Web Services (port 9389).
# The domain controller needs a server certificate that this computer trusts, and the server
# name used for the connection must match that certificate (use the DC's FQDN).
# Dot-source this file: . (Join-Path $PSScriptRoot 'AdLdap.ps1')
Add-Type -AssemblyName System.DirectoryServices

function ConvertTo-LdapFilterValue([string]$Value) {
    $Value -replace '\\', '\5c' -replace '\*', '\2a' -replace '\(', '\28' -replace '\)', '\29' -replace "`0", '\00'
}

function Test-AtlasTcpPort([string]$HostName, [int]$Port, [int]$TimeoutMs = 3000) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        return ($task.Wait($TimeoutMs) -and $client.Connected)
    } catch { return $false } finally { $client.Close() }
}

function Resolve-AtlasLdapsServer([string]$DnsDomain) {
    # Finds a domain controller FQDN (from DNS SRV records) that answers on port 636.
    $records = @(Resolve-DnsName -Name "_ldap._tcp.dc._msdcs.$DnsDomain" -Type SRV -ErrorAction Stop |
        Where-Object { $_.Type -eq 'SRV' } | Sort-Object @{ Expression = 'Priority' }, @{ Expression = 'Weight'; Descending = $true })
    if (!$records) { throw "No domain controllers found in DNS for $DnsDomain. Specify one with -AdServer <DC FQDN>." }
    foreach ($record in $records) {
        $name = ([string]$record.NameTarget).TrimEnd('.')
        if (Test-AtlasTcpPort $name 636) { return $name }
    }
    throw "No domain controller answers on LDAPS port 636 (tried: $((@($records | ForEach-Object { $_.NameTarget.TrimEnd('.') })) -join ', ')). Open port 636 and install a server certificate on the DC, or specify one with -AdServer <DC FQDN>."
}

function New-AtlasAdEntry($Context, [string]$Path) {
    if ($Context.Credential) {
        # Simple bind inside the TLS channel; accepts DOMAIN\user, user@domain or a DN.
        New-Object System.DirectoryServices.DirectoryEntry($Path, $Context.Credential.UserName, $Context.Credential.GetNetworkCredential().Password, [System.DirectoryServices.AuthenticationTypes]::SecureSocketsLayer)
    } else {
        # Current Windows identity (for example the scheduled task account), negotiated inside TLS.
        # [NullString]::Value, not $null: PowerShell turns $null into an empty string for .NET string parameters,
        # and empty credentials make ADSI bind anonymously (RootDSE still works, searches then fail).
        New-Object System.DirectoryServices.DirectoryEntry($Path, [NullString]::Value, [NullString]::Value, ([System.DirectoryServices.AuthenticationTypes]::SecureSocketsLayer -bor [System.DirectoryServices.AuthenticationTypes]::Secure))
    }
}

function Close-AtlasObject($Object) {
    # Dispose() on a DirectoryEntry can throw again after a failed bind and would hide the real error.
    try { if ($Object -is [System.DirectoryServices.DirectoryEntry]) { $Object.psbase.Dispose() } else { $Object.Dispose() } } catch { }
}

function Get-AtlasFirst($Row, [string]$Name) {
    if ($Row.ContainsKey($Name) -and $Row[$Name].Count -gt 0) { return $Row[$Name][0] }
    return $null
}

function ConvertTo-AtlasSid($Bytes) {
    if (!$Bytes) { return $null }
    (New-Object System.Security.Principal.SecurityIdentifier ([byte[]]$Bytes, 0)).Value
}

function Connect-AtlasAd {
    # Returns a context object after verifying that the domain controller can be bound over LDAPS.
    param([PSCredential]$Credential, [string]$Server)
    if ($Server) {
        if ($Server -notmatch '^[A-Za-z0-9._-]+$') { throw "Invalid -AdServer '$Server'. Use the host name only, for example dc01.contoso.com." }
    } else {
        $computer = Get-CimInstance Win32_ComputerSystem
        if (!$computer.PartOfDomain) { throw 'This computer is not domain-joined. Specify the domain controller with -AdServer <DC FQDN>.' }
        $Server = Resolve-AtlasLdapsServer $computer.Domain
    }
    $context = [pscustomobject]@{ Server = $Server; Credential = $Credential; DefaultNC = $null; DnsRoot = $null; NetBiosName = $null; DomainSid = $null }
    $root = New-AtlasAdEntry $context "LDAP://${Server}:636/RootDSE"
    try {
        # psbase: PowerShell's ADSI adapter hides bind errors (Properties becomes $null).
        $root.psbase.RefreshCache()
        $context.DefaultNC = [string]$root.psbase.Properties['defaultNamingContext'].Value
        $configNC = [string]$root.psbase.Properties['configurationNamingContext'].Value
    } catch {
        $who = if ($Credential) { $Credential.UserName } else { [Security.Principal.WindowsIdentity]::GetCurrent().Name }
        throw "Cannot bind to ldaps://${Server}:636 as '$who'. Check the account and password, that the DC certificate is trusted by this computer and matches the name '$Server': $($_.Exception.Message)"
    } finally { Close-AtlasObject $root }
    if (!$context.DefaultNC) { throw "ldaps://$Server did not return a default naming context." }
    $context.DnsRoot = (($context.DefaultNC -split ',') | Where-Object { $_ -like 'DC=*' } | ForEach-Object { $_.Substring(3) }) -join '.'

    $domain = @(Search-AtlasAd $context -Filter '(objectClass=domain)' -Properties 'objectsid' -Scope Base)[0]
    if ($domain) { $context.DomainSid = ConvertTo-AtlasSid (Get-AtlasFirst $domain 'objectsid') }

    try {
        $filter = "(&(objectCategory=crossRef)(nCName=$(ConvertTo-LdapFilterValue $context.DefaultNC)))"
        $partition = @(Search-AtlasAd $context -SearchRoot "CN=Partitions,$configNC" -Filter $filter -Properties 'netbiosname')[0]
        if ($partition) { $context.NetBiosName = [string](Get-AtlasFirst $partition 'netbiosname') }
    } catch { }   # Not needed for the export; only used to qualify user names.
    return $context
}

function Search-AtlasAd {
    # Paged search. Emits one hashtable per object: lower-case attribute name -> list of values.
    param(
        $Context,
        [string]$Filter,
        [string[]]$Properties,
        [string]$SearchRoot,
        [ValidateSet('Base', 'OneLevel', 'Subtree')][string]$Scope = 'Subtree'
    )
    if (!$SearchRoot) { $SearchRoot = $Context.DefaultNC }
    $entry = New-AtlasAdEntry $Context "LDAP://$($Context.Server):636/$SearchRoot"
    $searcher = New-Object System.DirectoryServices.DirectorySearcher($entry, $Filter, $Properties, $Scope)
    $searcher.PageSize = 1000
    $searcher.ReferralChasing = [System.DirectoryServices.ReferralChasingOption]::None
    try {
        $results = $searcher.FindAll()
        try {
            foreach ($result in $results) {
                $row = @{}
                foreach ($name in $result.Properties.PropertyNames) {
                    $values = New-Object 'System.Collections.Generic.List[object]'
                    foreach ($value in $result.Properties[$name]) { $values.Add($value) }
                    $row[$name] = $values
                }
                $row
            }
        } finally { Close-AtlasObject $results }
    } finally { Close-AtlasObject $searcher; Close-AtlasObject $entry }
}

function Remove-AtlasEmptyContainers {
    # Drops CN= containers (for example CN=System with its group policy internals) that hold no
    # OU, group, user or computer anywhere below them. Organizational units are always kept.
    # Returns the number of removed nodes.
    param($Nodes, [hashtable]$Map, [hashtable]$ContainerIds)
    $parentOf = @{}
    foreach ($node in $Nodes) {
        # Match escaped character pairs before looking for the RDN separator.
        if ($node.type -ne 'domain' -and $node.id -match '(?s)^(?:\\.|[^\\,])*,(.+)$') { $parentOf[$node.id] = $Matches[1] }
    }
    $keep = @{}
    foreach ($node in $Nodes) {
        if ($node.type -eq 'domain' -or $ContainerIds.ContainsKey($node.id)) { continue }
        $parent = $parentOf[$node.id]
        while ($parent -and !$keep.ContainsKey($parent)) { $keep[$parent] = $true; $parent = $parentOf[$parent] }
    }
    $removed = 0
    for ($i = $Nodes.Count - 1; $i -ge 0; $i--) {
        $id = $Nodes[$i].id
        if ($ContainerIds.ContainsKey($id) -and !$keep.ContainsKey($id)) { $Nodes.RemoveAt($i); $Map.Remove($id); $removed++ }
    }
    return $removed
}

function Get-AtlasGroupMembers {
    # Member DNs of a group row, including ranged retrieval for groups with more than 1500 members.
    param($Context, [hashtable]$Group)
    $members = New-Object 'System.Collections.Generic.List[string]'
    foreach ($member in $Group['member']) { $members.Add([string]$member) }
    $key = @($Group.Keys | Where-Object { $_ -like 'member;range=*' })[0]
    $current = $Group
    while ($key) {
        foreach ($member in $current[$key]) { $members.Add([string]$member) }
        if ($key -notmatch '^member;range=\d+-(\d+)$') { break }   # "...-*" is the last range
        $next = [int]$Matches[1] + 1
        $current = @(Search-AtlasAd $Context -SearchRoot ([string](Get-AtlasFirst $Group 'distinguishedname')) -Filter '(objectClass=*)' -Properties "member;range=$next-*" -Scope Base)[0]
        $key = if ($current) { @($current.Keys | Where-Object { $_ -like 'member;range=*' })[0] } else { $null }
    }
    return , $members
}

# ADGroupAtlas

Install from an elevated Windows PowerShell 5.1 session on a management server that reaches a domain controller over **LDAPS (port 636)**. Neither RSAT nor Active Directory Web Services is needed, and plain LDAP (port 389) is never used. The domain controller needs a server certificate that the management server trusts. The installer runs with local administrator rights. A domain account with read access to the queried AD objects is sufficient for the export. Review scripts and unblock downloaded files if required by your policy. Do not bypass enterprise execution policy.

## Screenshots

![ADGroupAtlas group explorer in dark mode](docs/screenshots/group-explorer.png)

Captured with fictional directory data. See the [user guide](docs/user-guide.md) for screenshots of the OU hierarchy and the object inspector.

## Installation

1. On GitHub, select **Code → Download ZIP** and extract the archive on the management server. The ZIP contains all the source files needed for installation. [ADGroupAtlas on GitHub](https://github.com/mainzerp/ADGroupAtlas)
2. Open Windows PowerShell 5.1 as a local administrator and change to the extracted folder containing `Install-ADGroupAtlas.ps1`.
3. Run one of the installer commands below from that folder. The installer copies the application files to `C:\ADGroupAtlas` by default. To use a different destination, pass `-InstallPath`. The destination directory must not already exist.

Supply the domain account for the initial export from the management server's domain. Active Directory is read over LDAPS only. The exporter finds a domain controller through DNS (SRV records) that answers on port 636. To use a specific one, pass its FQDN with `-AdServer dc01.contoso.com`. Use the FQDN, because the name must match the domain controller's certificate. The installer checks the LDAPS connection before it installs anything.

```powershell
$cred = Get-Credential -UserName 'CONTOSO\svc_adgroupatlas' -Message 'Active Directory export account'
.\Install-ADGroupAtlas.ps1 -Credential $cred
```

For scheduled exports, use this installer command on a fresh installation.

```powershell
.\Install-ADGroupAtlas.ps1 -Schedule -Credential $cred -IntervalMinutes 60
```

Windows Task Scheduler stores the account credentials and runs subsequent exports under that account. The task starts PowerShell with `-ExecutionPolicy RemoteSigned` for this process only, so it also runs where the local policy is Restricted; a policy set by Group Policy still applies. The account needs **Log on as a batch job** on the management server. Check the task's last run result and `Logs\export.log` after a scheduled run.

Without `-Credential`, the initial export uses the current PowerShell account's AD permissions. `-AdServer` is also added to the scheduled task's arguments.

After installation succeeds, you can remove the extracted source folder.

Local file mode (opening `Web\index.html` from disk): the page loads the latest export on open from `Web\ADGroupAtlas.data.js`, which every export writes next to `ADGroupAtlas.json` with the same data. Browsers do not let a page opened from disk read the JSON file directly, but they do load a script next to it. **Refresh data** reloads it after the next export. Until the first export with this version has run, import `Web\ADGroupAtlas.json` via Snapshots > Import snapshot. HTTPS mode: automatic load of `ADGroupAtlas.json` on page open; Refresh data button for updates. No background browser polling. `ADGroupAtlas.data.js` holds the same directory data as the JSON file, so protect it the same way when the `Web` folder is shared or hosted.

## Optional Microsoft Entra ID export

The exporter can add Entra security groups, Microsoft 365 groups, and classic distribution groups and mail-enabled security groups visible to Microsoft Graph. Synced groups and users are merged with their local AD objects when the local SID uniquely matches Entra's on-premises SID.

1. Install `Microsoft.Graph.Authentication` on the management server with `Install-Module Microsoft.Graph.Authentication -Scope AllUsers`. See the [Graph PowerShell prerequisites](https://learn.microsoft.com/en-us/powershell/microsoftgraph/installation).
2. Register a single-tenant app in Microsoft Entra ID. Grant admin consent for the Microsoft Graph **application** permissions `GroupMember.Read.All` and `User.Read.All`. The exporter uses the latter to read names and on-premises SIDs for user members. If the tenant has groups with hidden membership, grant `Member.Read.Hidden` to include them. See [group member permissions](https://learn.microsoft.com/en-us/graph/api/group-list-members?view=graph-rest-1.0) and [user list permissions](https://learn.microsoft.com/en-us/graph/api/user-list?view=graph-rest-1.0).
3. Authenticate the app with **either** a certificate **or** a client secret (use one, not both):
   - **Certificate (recommended):** Upload the certificate's public key to the app registration. Install the certificate with its private key in the management server's **Local Computer → Personal** certificate store. The account running the first export and any scheduled export account both need read access to the private key. See [Graph PowerShell app-only authentication](https://learn.microsoft.com/en-us/powershell/microsoftgraph/authentication-commands).
   - **Client secret:** Under *Certificates & secrets* in the app registration, create a client secret and copy its **Value** (not the secret ID). Secrets expire (24 months at most), so the export fails after expiry until you create a new secret and store it again. Requires `Microsoft.Graph.Authentication` 2.0 or later.

Pass the Directory (tenant) ID, Application (client) ID, and either the certificate thumbprint or the client secret to the installer. Add `-Schedule -IntervalMinutes 60` to the command if you want scheduled exports.

```powershell
# Certificate
$entra = @{
    EntraTenantId               = '<directory-tenant-id>'
    EntraClientId               = '<application-client-id>'
    EntraCertificateThumbprint  = '<certificate-thumbprint>'
}
.\Install-ADGroupAtlas.ps1 -Credential $cred @entra

# Client secret
$entra = @{
    EntraTenantId     = '<directory-tenant-id>'
    EntraClientId     = '<application-client-id>'
    EntraClientSecret = Read-Host -Prompt 'Entra client secret value' -AsSecureString
}
.\Install-ADGroupAtlas.ps1 -Credential $cred @entra
```

With a client secret, the installer stores the value in `Config\entra-client-secret.bin`, encrypted with machine-scope DPAPI. Only that computer can decrypt it, and NTFS permissions limit the file to administrators, SYSTEM, the installing account and the scheduled task account. Anyone who can read the file on the server can use the secret, so treat it like the secret itself. The scheduled task references the file path and never contains the secret.

For an existing installation, update `Web\index.html` and add or replace the export scripts in `Scripts` (including `AdLdap.ps1`, which replaces the RSAT-based query, and `Set-EntraClientSecret.ps1` for secret authentication). Run `Scripts\Export-ADGroupAtlas.ps1` with `-EntraTenantId`, `-EntraClientId` and either `-EntraCertificateThumbprint` or `-EntraClientSecretFile`. For scheduled exports, append those parameters and their values to the task's PowerShell arguments. To create or rotate the secret file, run `Scripts\Set-EntraClientSecret.ps1 -Path <install>\Config\entra-client-secret.bin` as an administrator and enter the secret when prompted. Make sure the scheduled task account can read the file. The private key of a certificate stays in the certificate store.

### One-step setup

`Setup-ADGroupAtlas.ps1` does all of the above in one run from an elevated Windows PowerShell on the management server: it installs the Graph modules, creates the Entra app registration with the required permissions and admin consent, creates a client secret, downloads ADGroupAtlas from GitHub and runs the installer with a scheduled export. It asks for the service account (add `-AdServer dc01.contoso.com` to choose the domain controller), checks LDAPS access first and signs in to Entra in a browser window (falling back to a device code if no browser opens), which needs Global Administrator or Privileged Role Administrator. Add `-IncludeHiddenMembership` to also grant `Member.Read.Hidden`.

```powershell
.\Setup-ADGroupAtlas.ps1 -IntervalMinutes 60
```

If the Graph query fails, the exporter keeps the previous published snapshot and records the failure in `Logs\export.log`. Exchange Online dynamic distribution groups require a separate Exchange export. Microsoft Graph v1.0 can also omit service principals from group membership results. See [Graph group types](https://learn.microsoft.com/en-us/graph/api/resources/groups-overview?view=graph-rest-1.0) and [limitations of the members endpoint](https://learn.microsoft.com/en-us/graph/api/group-list-members?view=graph-rest-1.0).

## Optional IIS (manual)
Install Web-Server, Web-Windows-Auth and Web-Url-Auth. Create a dedicated site pointing only to Web, bind HTTPS with a trusted certificate and DNS. Disable anonymous authentication, enable Windows authentication, remove default allow-all authorization and allow only an explicitly approved AD group. Configure NTFS read/traverse rights for the relevant IIS identities and approved users on the installation root/Web as appropriate, never Scripts or Logs. Verify JSON MIME type application/json; block temporary .tmp files and directory browsing. Verify unauthorized users cannot retrieve index.html or ADGroupAtlas.json before opening access. No public exposure. No IIS configuration is automated by this installer.

## Limits
Single domain, direct group membership and user primary groups, OU/container hierarchy. All organizational units are exported; `CN=` containers only when an exported object lies below them, so system areas such as `CN=System` with its group policy containers are left out (`Logs\export.log` records the number as `emptyContainersSkipped`). External or unresolved members, cross-domain trust and actual ACL/NTFS/share permissions are not fully represented. Large graphs may be slow. Export replaces JSON atomically on the same filesystem and retains the prior snapshot on export failure; restrict access to temporary files as well. Log contains potentially sensitive error details; rotate logs manually. Configuration JSON documents defaults only. Uninstall script optionally removes scheduled task; files and IIS are manually removed. Windows/AD installation has not been tested in this environment.

## Upgrade existing installation
Run `Update-ADGroupAtlas.ps1` from an elevated Windows PowerShell 5.1 session. It downloads the latest version from GitHub, backs up the current program files to `Backup\<timestamp>` in the installation directory, and replaces `Scripts\*.ps1`, `Web\index.html`, `docs`, `README.md` and the uninstall and update scripts. The published export (`Web\ADGroupAtlas.json`), `Config` with the encrypted Entra client secret, `Logs`, the scheduled task and IIS settings stay as they are. Afterwards it starts the scheduled export once and shows the new lines of `Logs\export.log`.

```powershell
.\Update-ADGroupAtlas.ps1 -InstallPath C:\ADGroupAtlas
```

Installations from this version on contain the update script in the installation directory. For an older installation, run it from the extracted ZIP. Use `-SourcePath <extracted folder>` instead of downloading, `-Ref <tag or commit>` for a specific version, and `-SkipExport` to skip the test export. To roll back, copy the files from the backup folder back into the installation directory. The installer is for new directories only.

## UI features
Light and dark modes (dark default), collapsible sidebar, interactive graph and object type legend, snapshot import/export, object JSON and print-to-PDF reports with isolated relationship graph. PDF reports describe group memberships and known mappings, not verified effective permissions.

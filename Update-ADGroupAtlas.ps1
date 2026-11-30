#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Updates an existing ADGroupAtlas installation to the latest version.

.DESCRIPTION
  1. Gets the new version: downloads it from GitHub, or uses an extracted folder (-SourcePath)
  2. Backs up the program files that will be replaced to <InstallPath>\Backup\<timestamp>
  3. Replaces the program files: Scripts\*.ps1, Web\index.html, docs, README.md and the
     uninstall and update scripts
  4. Starts the scheduled export once and shows its result (skip with -SkipExport)

  Kept as they are: the published export (Web\ADGroupAtlas.json), Config (including the encrypted
  Entra client secret), Logs, the scheduled task and any IIS settings.

.EXAMPLE
  .\Update-ADGroupAtlas.ps1 -InstallPath C:\Tools\ADGroupAtlas
.EXAMPLE
  .\Update-ADGroupAtlas.ps1 -InstallPath C:\Tools\ADGroupAtlas -SourcePath C:\Temp\ADGroupAtlas-main
#>
[CmdletBinding()]
param(
    [string]$InstallPath = 'C:\ADGroupAtlas',
    [string]$SourcePath,     # Extracted ADGroupAtlas folder. Default: download from GitHub.
    [string]$Ref = 'main',   # Branch, tag or commit to download.
    [switch]$SkipExport,
    [ValidateRange(1,120)][int]$ExportTimeoutMinutes = 15
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$InstallPath = [IO.Path]::GetFullPath($InstallPath)
$taskName = 'ADGroupAtlas Export'

# Program files replaced by an update, relative to the installation and source folders.
$programFiles = @('Web\index.html', 'README.md', 'Uninstall-ADGroupAtlas.ps1', 'Update-ADGroupAtlas.ps1')

if (!(Test-Path (Join-Path $InstallPath 'Scripts\Export-ADGroupAtlas.ps1')) -or !(Test-Path (Join-Path $InstallPath 'Web\index.html'))) {
    throw "$InstallPath does not look like an ADGroupAtlas installation (Scripts\Export-ADGroupAtlas.ps1 or Web\index.html missing)."
}

$work = $null
try {
    # --- 1. New version ----------------------------------------------------------------------
    if ($SourcePath) {
        $source = [IO.Path]::GetFullPath($SourcePath)
        Write-Host "[1/4] Using new version from $source"
    } else {
        Write-Host "[1/4] Downloading ADGroupAtlas ($Ref) from GitHub"
        $work = Join-Path ([IO.Path]::GetTempPath()) ('ADGroupAtlas-update-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $work | Out-Null
        $zip = Join-Path $work 'source.zip'
        Invoke-WebRequest -Uri "https://github.com/mainzerp/ADGroupAtlas/archive/$Ref.zip" -OutFile $zip -UseBasicParsing
        Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'src')
        $source = (Get-ChildItem (Join-Path $work 'src') -Directory | Select-Object -First 1).FullName
        Get-ChildItem $source -Recurse -File | Unblock-File
    }
    foreach ($required in @('Scripts\Export-ADGroupAtlas.ps1', 'Scripts\AdLdap.ps1', 'Web\index.html')) {
        if (!(Test-Path (Join-Path $source $required))) { throw "The new version is incomplete: $required is missing in $source." }
    }
    if ([IO.Path]::GetFullPath($source).TrimEnd('\') -eq $InstallPath.TrimEnd('\')) { throw 'SourcePath must not be the installation directory.' }

    # --- 2. Backup ---------------------------------------------------------------------------
    $backup = Join-Path $InstallPath ('Backup\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-Host "[2/4] Backing up the current program files to $backup"
    New-Item -ItemType Directory -Path (Join-Path $backup 'Scripts') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $backup 'Web') -Force | Out-Null
    Copy-Item (Join-Path $InstallPath 'Scripts\*.ps1') (Join-Path $backup 'Scripts')
    foreach ($file in $programFiles) {
        $current = Join-Path $InstallPath $file
        if (Test-Path $current) { Copy-Item $current (Join-Path $backup $file) }
    }
    if (Test-Path (Join-Path $InstallPath 'docs')) { Copy-Item (Join-Path $InstallPath 'docs') $backup -Recurse }

    # --- 3. Replace program files ------------------------------------------------------------
    # Copied into the existing folders, so the files inherit the folder permissions set by the installer.
    Write-Host '[3/4] Replacing program files'
    Copy-Item (Join-Path $source 'Scripts\*.ps1') (Join-Path $InstallPath 'Scripts') -Force
    foreach ($file in $programFiles) {
        $new = Join-Path $source $file
        if (Test-Path $new) { Copy-Item $new (Join-Path $InstallPath $file) -Force }
    }
    if (Test-Path (Join-Path $source 'docs')) {
        if (Test-Path (Join-Path $InstallPath 'docs')) { Remove-Item (Join-Path $InstallPath 'docs') -Recurse -Force }
        Copy-Item (Join-Path $source 'docs') $InstallPath -Recurse
    }
    Write-Host "  Updated: Scripts ($(@(Get-ChildItem (Join-Path $source 'Scripts\*.ps1')).Count) files), $($programFiles -join ', '), docs"
    Write-Host '  Kept: Web\ADGroupAtlas.json, Config, Logs, scheduled task'
} finally {
    if ($work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- 4. Test export ---------------------------------------------------------------------------
if ($SkipExport) {
    Write-Host '[4/4] Export skipped (-SkipExport). The next scheduled run uses the new version.'
    return
}
$task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
$exportScript = Join-Path $InstallPath 'Scripts\Export-ADGroupAtlas.ps1'
if (!$task -or ($task.Actions | Where-Object { $_.Arguments -like "*$exportScript*" }).Count -eq 0) {
    Write-Host "[4/4] No scheduled task '$taskName' for this installation. Run the export once yourself, with the same parameters as at installation:"
    Write-Host "  & '$exportScript' -Credential (Get-Credential) [-AdServer <DC FQDN>] [Entra parameters]"
    return
}
if (($task.Actions | Select-Object -First 1).Arguments -notlike '*-ExecutionPolicy*') {
    Write-Warning "The scheduled task starts PowerShell without -ExecutionPolicy. Where the policy is Restricted (the default on Windows clients), the export script does not run (task result 1, no log entry). Add '-ExecutionPolicy RemoteSigned' in front of -File in the task arguments (Task Scheduler > Properties > Actions); saving asks for the task account password."
}
Write-Host "[4/4] Starting the scheduled task '$taskName' once to test the new version"
$log = Join-Path $InstallPath 'Logs\export.log'
$logLines = if (Test-Path $log) { @(Get-Content $log).Count } else { 0 }
$started = Get-Date
$previousRun = (Get-ScheduledTaskInfo -TaskName $taskName).LastRunTime
Start-ScheduledTask -TaskName $taskName
do {
    Start-Sleep -Seconds 5
    $state = (Get-ScheduledTask -TaskName $taskName).State
    $info = Get-ScheduledTaskInfo -TaskName $taskName
    # Wait while it runs or is queued, and give it up to a minute to start at all.
    $waiting = $state -in 'Running', 'Queued' -or ($info.LastRunTime -eq $previousRun -and (Get-Date) -lt $started.AddMinutes(1))
} while ($waiting -and (Get-Date) -lt $started.AddMinutes($ExportTimeoutMinutes))
if ($state -eq 'Running') {
    Write-Warning "The export is still running after $ExportTimeoutMinutes minutes. Check $log later."
    return
}
$newLines = if (Test-Path $log) { @(Get-Content $log | Select-Object -Skip $logLines) } else { @() }
foreach ($line in $newLines) { Write-Host "  $line" }
# 0x41303 (267011): the task has never run. Windows could not start it, so the export itself was not reached.
if ($info.LastTaskResult -eq 0x41303 -or $info.LastRunTime -eq $previousRun) {
    $account = (Get-ScheduledTask -TaskName $taskName).Principal.UserId
    Write-Warning "The scheduled task did not start, so the new version was not tested. The program files are updated. Most likely the task account '$account' lacks the right 'Log on as a batch job' on this server (secpol.msc > Local Policies > User Rights Assignment, or a GPO), or its stored password is outdated (re-enter it in Task Scheduler)."
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TaskScheduler/Operational'; StartTime = $started.AddSeconds(-5) } -ErrorAction Stop |
            Where-Object { $_.Message -like "*$taskName*" } | Select-Object -First 5)
        foreach ($event in $events) { Write-Host "  Task Scheduler $($event.TimeCreated.ToString('HH:mm:ss')) [$($event.Id)]: $(($event.Message -split "`r?`n")[0])" }
        if (!$events) { Write-Host '  Task Scheduler history has no entries for this start. Enable it under Task Scheduler > Action > Enable All Tasks History to see the reason.' }
    } catch {
        Write-Host '  Task Scheduler history is not available. Enable it under Task Scheduler > Action > Enable All Tasks History to see the reason.'
    }
    return
}
if ($info.LastTaskResult -ne 0 -or ($newLines -match ' ERROR ')) {
    Write-Warning "The export failed (task result $($info.LastTaskResult)). The previous published export is kept. To roll back, copy the files from $backup back into $InstallPath."
} else {
    Write-Host "Update complete. Open $InstallPath\Web\index.html (or reload it in the browser)."
}

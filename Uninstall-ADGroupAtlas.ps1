[CmdletBinding(SupportsShouldProcess,ConfirmImpact='High')]
param([switch]$RemoveTask)
if($RemoveTask -and $PSCmdlet.ShouldProcess('ADGroupAtlas Export','Remove scheduled task')){Unregister-ScheduledTask -TaskName 'ADGroupAtlas Export' -Confirm:$false -ErrorAction Stop}
Write-Host 'Application files and exports retained. Remove the IIS site (if configured), then delete the installation directory manually.'

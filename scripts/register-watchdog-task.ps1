# Registers a per-user scheduled task that runs one watchdog pass (scripts/watchdog.ps1 scan) every
# N minutes while the user is logged on (SPEC §3.16). Re-running overwrites the task of the same name.
# -DryRun prints what would be registered and registers nothing. -Unregister removes the task.
param([int]$Minutes = 5, [switch]$DryRun, [switch]$Unregister)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'watchdog.ps1'
$taskName = 'SupervisorAgent-HuddleWatchdog'

if ($Unregister) {
    if ($DryRun) { Write-Output "Would remove scheduled task '$taskName'."; return }
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Output "Removed scheduled task '$taskName'."
    return
}

# Task Scheduler does not search the per-user WindowsApps folder, where a
# Store/MSIX install of PowerShell lives, so resolve pwsh to a full path.
$pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
$arguments = "-NoProfile -WindowStyle Hidden -File `"$script`" scan"
if ($DryRun) {
    Write-Output "Would register '$taskName': every $Minutes min, $pwsh $arguments"
    return
}
$action = New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory (Split-Path -Parent $PSScriptRoot)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
    -Description 'Huddle agent runtime watchdog: one shadow-mode pass over office/work' -Force | Out-Null
Write-Output "Registered scheduled task '$taskName' (every $Minutes min)."

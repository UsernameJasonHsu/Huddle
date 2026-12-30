# Registers a per-user scheduled task that runs scripts/office-auto.ps1 every N minutes while the user
# is logged on (SPEC §3.18): the council's scout and autopilot without a session left open with /loop.
# A run starts a Claude Code session only when there is something to do, and a run that is still going
# is never started twice. Re-running overwrites the task of the same name.
# -NoScout / -NoAutopilot leave one of the two out. -DryRun prints what would be registered and
# registers nothing. -Unregister removes the task.
param([int]$Minutes = 10, [switch]$NoScout, [switch]$NoAutopilot, [switch]$DryRun, [switch]$Unregister)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'office-auto.ps1'
$taskName = 'SupervisorAgent-HuddleAuto'

if ($Unregister) {
    if ($DryRun) { Write-Output "Would remove scheduled task '$taskName'."; return }
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Output "Removed scheduled task '$taskName'."
    return
}
if ($NoScout -and $NoAutopilot) { throw 'Nothing to run: give at most one of -NoScout and -NoAutopilot.' }
if ($Minutes -lt 5) { throw '-Minutes must be 5 or more.' }

# Task Scheduler does not search the per-user WindowsApps folder, where a
# Store/MSIX install of PowerShell lives, so resolve pwsh to a full path.
$pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
$arguments = "-NoProfile -WindowStyle Hidden -File `"$script`"$(if ($NoScout) { ' -NoScout' })$(if ($NoAutopilot) { ' -NoAutopilot' })"
if ($DryRun) {
    Write-Output "Would register '$taskName': every $Minutes min, $pwsh $arguments"
    return
}
$action = New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory (Split-Path -Parent $PSScriptRoot)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
    -RepetitionInterval (New-TimeSpan -Minutes $Minutes)
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours 4)

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
    -Description 'Huddle office unattended: the council scout and autopilot, started only when there is work' -Force | Out-Null
Write-Output "Registered scheduled task '$taskName' (every $Minutes min$(if ($NoScout) { '; no scout' })$(if ($NoAutopilot) { '; no autopilot' }))."

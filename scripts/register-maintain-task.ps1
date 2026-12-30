# Registers a per-user scheduled task that writes the weekly maintenance report (SPEC §3.17) of the
# given projects: scripts/maintain-weekly.ps1, once a week while the user is logged on; a run that was
# missed (the machine was off) starts when it next can. Re-running overwrites the task of the same name.
# -NumbersOnly: the task never starts a Claude Code session (no reading pass, no usage).
# -Fix: the task also lets the council's developer change what the report found and, when every check
# of scripts/maintain-fix-deliver.ps1 passes, pushes the branch and opens the merge request (only for
# projects in fixProjects of config/maintain.json).
# -DryRun prints what would be registered and registers nothing. -Unregister removes the task.
param(
    [string[]]$Project,
    [ValidateSet('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday')][string]$Day = 'Monday',
    [string]$At = '09:00',
    [switch]$NumbersOnly,
    [switch]$Fix,
    [switch]$DryRun,
    [switch]$Unregister
)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'maintain-weekly.ps1'
$taskName = 'SupervisorAgent-HuddleMaintain'

if ($Unregister) {
    if ($DryRun) { Write-Output "Would remove scheduled task '$taskName'."; return }
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Output "Removed scheduled task '$taskName'."
    return
}
if (-not @($Project).Count) { throw 'Give at least one -Project <group/project>.' }
foreach ($p in $Project) { if ($p -notmatch '^[\w.-]+(/[\w.-]+)+$') { throw "'$p' is not a project path." } }
$time = [datetime]::ParseExact($At, 'HH:mm', [Globalization.CultureInfo]::InvariantCulture)

# Task Scheduler does not search the per-user WindowsApps folder, where a
# Store/MSIX install of PowerShell lives, so resolve pwsh to a full path.
$pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
$arguments = "-NoProfile -WindowStyle Hidden -File `"$script`" -Project $($Project -join ',')$(if ($NumbersOnly) { ' -NumbersOnly' })$(if ($Fix) { ' -Fix' })"
if ($DryRun) {
    Write-Output "Would register '$taskName': every $Day at $At, $pwsh $arguments"
    return
}
$action = New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory (Split-Path -Parent $PSScriptRoot)
$trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Day -At $time
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours $(if ($Fix) { 8 } else { 2 }))

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
    -Description 'Huddle weekly maintenance report: test, CI and document numbers into the vault; opens no issue' -Force | Out-Null
Write-Output "Registered scheduled task '$taskName' (every $Day at $At; $($Project -join ', ')$(if ($Fix) { '; with fixes' }))."

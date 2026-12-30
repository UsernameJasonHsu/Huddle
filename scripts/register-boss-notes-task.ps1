# Registers a per-user scheduled task that reads the bosses' notes (scripts/boss-notes.ps1) every
# N minutes while the user is logged on (SPEC §3.15), so the office view shows a new note without
# anyone running the script. Re-running overwrites the task of the same name.
# -DryRun prints what would be registered and registers nothing. -Unregister removes the task.
param([int]$Minutes = 10, [switch]$DryRun, [switch]$Unregister)

$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'boss-notes.ps1'
$taskName = 'SupervisorAgent-BossNotes'

if ($Unregister) {
    if ($DryRun) { Write-Output "Would remove scheduled task '$taskName'."; return }
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Output "Removed scheduled task '$taskName'."
    return
}

# Task Scheduler does not search the per-user WindowsApps folder, where a
# Store/MSIX install of PowerShell lives, so resolve pwsh to a full path.
$pwsh = (Get-Command pwsh.exe -CommandType Application | Select-Object -First 1).Source
$arguments = "-NoProfile -WindowStyle Hidden -File `"$script`""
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
    -Description 'Huddle office: reads what the two bosses wrote on GitLab (read only)' -Force | Out-Null
Write-Output "Registered scheduled task '$taskName' (every $Minutes min)."

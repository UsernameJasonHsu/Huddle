# What the weekly scheduled task runs (SPEC §3.17): the maintenance report of each given project.
# Per project it starts a headless Claude Code session in this repo with `/huddle-maintain <project>`
# (numbers and the reading pass); when that fails, cannot start, or leaves no report of today, it runs
# scripts/maintain-report.ps1 itself, so the numbers are there either way. -NumbersOnly never starts a
# session. Appends one line per step to office/maintenance/weekly.log. Opens no issue, changes no code.
# -Fix: the session is started with `/huddle-maintain <project> fix`, so the council's developer changes
# what the report found in a worktree of its own, and afterwards scripts/maintain-fix-deliver.ps1 runs
# here: it checks that change, runs the tests and, only when every check passes, pushes the branch and
# opens the merge request. Only projects in fixProjects of config/maintain.json are ever changed.
param(
    [Parameter(Mandatory)][string[]]$Project,
    [switch]$NumbersOnly,
    [switch]$Fix,
    [int]$SessionMinutes = $(if ($Fix) { 90 } else { 40 })
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$dir = Join-Path $repo 'office' 'maintenance'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$log = Join-Path $dir 'weekly.log'
function Write-Log([string]$Text) { Add-Content -LiteralPath $log -Encoding utf8 -Value "$(Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz') $Text" }

Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
if ($NumbersOnly -and $Fix) { throw '-Fix needs the session that reads the code; do not give -NumbersOnly with it.' }
$claude = if ($NumbersOnly) { $null } else { (Get-Command claude.exe -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source }
if (-not $NumbersOnly -and -not $claude) { Write-Log 'claude.exe not found; numbers only' }

foreach ($p in $Project) {
    if ($p -notmatch '^[\w.-]+(/[\w.-]+)+$') { Write-Log "skipped '$p': not a project path"; continue }
    $slug = (Get-OfficeWorkItemId -ProjectPath $p -Iid 1) -replace '-1$', ''
    $today = Join-Path $dir $slug "$(Get-Date -Format 'yyyy-MM-dd').json"
    $started = Get-Date
    $done = $false
    if ($claude) {
        try {
            $proc = Start-Process -FilePath $claude -ArgumentList @('-p', "`"/huddle-maintain $p$(if ($Fix) { ' fix' })`"", '--permission-mode', 'auto') `
                -WorkingDirectory $repo -WindowStyle Hidden -PassThru `
                -RedirectStandardOutput (Join-Path $dir "$slug-session.out") -RedirectStandardError (Join-Path $dir "$slug-session.err")
            if (-not $proc.WaitForExit($SessionMinutes * 60000)) {
                Stop-Process -Id $proc.Id -Force
                Write-Log "$p session stopped after $SessionMinutes min"
            }
            else {
                $done = $proc.ExitCode -eq 0 -and (Test-Path -LiteralPath $today) -and (Get-Item -LiteralPath $today).LastWriteTime -ge $started
                Write-Log "$p session exit $($proc.ExitCode), report $(if ($done) { 'written' } else { 'not written' })"
            }
        }
        catch { Write-Log "$p session failed: $($_.Exception.Message)" }
    }
    if (-not $done) {
        try {
            $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'maintain-report.ps1') -Project $p | ConvertFrom-Json
            Write-Log "$p numbers only: $(if ($out.ok) { "written, errors $(@($out.errors).Count)" } else { "failed: $($out.error)" })"
        }
        catch { Write-Log "$p numbers only failed: $($_.Exception.Message)" }
    }
    if ($Fix) {
        # Whatever the session did or did not finish: the script reads the run record and refuses a
        # change that is not complete and committed.
        try {
            $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'maintain-fix-deliver.ps1') -Project $p | ConvertFrom-Json
            Write-Log "$p fix: $($out.action)$(if ($out.reason) { " ($($out.reason))" })$(if ($out.mr) { " $($out.mr.url)" })"
        }
        catch { Write-Log "$p fix failed: $($_.Exception.Message)" }
    }
}

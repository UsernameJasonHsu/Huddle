# Unattended office (SPEC §3.18): what the scheduled task runs every few minutes so the council's scout
# and autopilot work without a Claude Code session left open with /loop.
#
# Each run first asks the read-only scripts whether there is anything to do (council-next.ps1,
# autopilot-next.ps1 and the inbox). Only then it starts a headless session in this repo: one with
# /huddle-scout, then one with /huddle-auto. Those commands and their rules are unchanged; this script
# only decides when to start them. A session that ended with exactly the same work still waiting is not
# started again for -BackoffMinutes, so a stuck item does not spend usage every run.
# One line per step goes to office/auto.log. -DryRun says what it would start and starts nothing.
param(
    [switch]$NoScout,
    [switch]$NoAutopilot,
    [int]$ScoutMinutes = 30,
    [int]$AutopilotMinutes = 150,
    [int]$BackoffMinutes = 60,
    [switch]$DryRun
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$office = Join-Path $repo 'office'
$dir = Join-Path $office 'auto'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$log = Join-Path $office 'auto.log'
$statePath = Join-Path $dir 'state.json'
function Write-Log([string]$Text) {
    $line = "$(Get-Date -Format 'yyyy-MM-ddTHH:mm:sszzz') $Text"
    if ($DryRun) { Write-Output "[dry-run] $line" } else { Add-Content -LiteralPath $log -Encoding utf8 -Value $line }
}

Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1')
Import-Module (Join-Path $PSScriptRoot 'AutoRun.psm1') -Force

function Read-Json([string]$Script) { (& pwsh -NoProfile -File (Join-Path $PSScriptRoot $Script)) -join "`n" | ConvertFrom-Json }
$work = @{
    scout     = { Get-AutoRunScoutWork -Next (Read-Json 'council-next.ps1') }
    autopilot = { Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot (Get-AutopilotConfig) -Next (Read-Json 'autopilot-next.ps1') }
}
$claude = (Get-Command claude.exe -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source

function Invoke-Kind([string]$Kind, [string]$Command, [int]$Minutes) {
    try { $w = & $work[$Kind] }
    catch { Write-Log "$Kind check failed: $($_.Exception.Message)"; return }
    if (-not $w.needed) { return }
    if (Test-AutoRunBackoff -StatePath $statePath -Kind $Kind -Signature $w.signature -Minutes $BackoffMinutes) {
        Write-Log "$Kind waits: the last session left the same work ($($w.signature))"
        return
    }
    if (-not $claude) { Write-Log "$Kind not started: claude.exe not found"; return }
    if ($DryRun) { Write-Log "$Kind would start $Command for: $($w.signature)"; return }
    Write-Log "$Kind starts $Command for: $($w.signature)"
    try {
        $proc = Start-Process -FilePath $claude -ArgumentList @('-p', "`"$Command`"", '--permission-mode', 'auto') `
            -WorkingDirectory $repo -WindowStyle Hidden -PassThru `
            -RedirectStandardOutput (Join-Path $dir "$Kind-session.out") -RedirectStandardError (Join-Path $dir "$Kind-session.err")
        if (-not $proc.WaitForExit($Minutes * 60000)) {
            Stop-Process -Id $proc.Id -Force
            Write-Log "$Kind session stopped after $Minutes min"
        }
        else { Write-Log "$Kind session exit $($proc.ExitCode)" }
    }
    catch { Write-Log "$Kind session failed: $($_.Exception.Message)" }
    # What is still waiting now is what the next run compares with.
    try { $after = & $work[$Kind]; Save-AutoRunResult -StatePath $statePath -Kind $Kind -Signature $after.signature }
    catch { Write-Log "$Kind check after the session failed: $($_.Exception.Message)" }
}

if (-not $NoScout) { Invoke-Kind 'scout' '/huddle-scout' $ScoutMinutes }
if (-not $NoAutopilot) { Invoke-Kind 'autopilot' '/huddle-auto' $AutopilotMinutes }

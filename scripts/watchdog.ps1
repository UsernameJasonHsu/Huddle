# Runs the agent runtime watchdog (SPEC §3.16): watchdog/huddle_watchdog, Python standard library only.
#   pwsh -NoProfile -File scripts/watchdog.ps1 scan          one pass over office/work
#   pwsh -NoProfile -File scripts/watchdog.ps1 watch         a pass every 60 s until Ctrl+C (--interval N)
#   pwsh -NoProfile -File scripts/watchdog.ps1 report        open incidents (--all, --item <id>, --json)
#   pwsh -NoProfile -File scripts/watchdog.ps1 runs          recent agent runs
#   pwsh -NoProfile -File scripts/watchdog.ps1 ack INC-00001 [--note "..."]
#   pwsh -NoProfile -File scripts/watchdog.ps1 health        is the watchdog itself working
#   pwsh -NoProfile -File scripts/watchdog.ps1 purge         events past privacy.retention_days
# Shadow mode: it reads office/work and writes only its own data folder (HUDDLE_WATCHDOG_HOME, else
# %LOCALAPPDATA%\huddle-watchdog). It never blocks, stops or changes anything in the office.
# Python: HUDDLE_WATCHDOG_PYTHON, else the py launcher (py -3), else python on PATH.
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$env:PYTHONPATH = Join-Path $repo 'watchdog'
$env:PYTHONIOENCODING = 'utf-8'
$office = Join-Path $repo 'office'

$cmd = @()
if ($env:HUDDLE_WATCHDOG_PYTHON) { $cmd = @($env:HUDDLE_WATCHDOG_PYTHON) }
elseif (Get-Command py -CommandType Application -ErrorAction SilentlyContinue) { $cmd = @('py', '-3') }
elseif (Get-Command python -CommandType Application -ErrorAction SilentlyContinue) { $cmd = @('python') }
else {
    Write-Error 'No Python found: install Python 3.11 or later, or set HUDDLE_WATCHDOG_PYTHON.'
    exit 2
}

$exe = $cmd[0]
$rest = @($cmd | Select-Object -Skip 1)
& $exe @rest -m huddle_watchdog --office $office @args
exit $LASTEXITCODE

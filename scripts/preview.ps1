# Starts (or with -Stop, stops) the preview of a work item's build for my manual check (SPEC §3.12):
# the project's commands.preview.start / .stop run with Git Bash from the item's worktree. /huddle-build
# starts it when the loop reaches READY; /huddle-deliver stops it after delivery. Local only.
# Prints JSON: { ok, id, action: started | stopped | none, url, exitCode, output }; action none when the
# project has no commands.preview. On error: { ok: false, id, error }. Always exits 0.
param(
    [Parameter(Mandatory)][string]$Id,
    [switch]$Stop,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'),
    [string]$ConfigPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config' 'office.json')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'TestRuns.psm1') -Force
    $config = Get-OfficeConfig -Path $ConfigPath
    $r = Invoke-OfficePreview -OfficeRoot $OfficeRoot -Id $Id -Config $config -Stop:$Stop
    $out = [ordered]@{ ok = $true; id = $Id }
    foreach ($k in 'action', 'url', 'exitCode', 'output') { $out[$k] = $r[$k] }
}
catch {
    $out = [ordered]@{ ok = $false; id = $Id; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 4
exit 0

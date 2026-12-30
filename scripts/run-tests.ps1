# Runs a work item's test command (SPEC §3.12, T22-T25).
#   -Tier fast   commands.testFast (the Builder's quick check); commands.test when testFast is null
#   -Tier full   commands.test, part by part; parts whose `paths` the change does not touch are skipped
#                (T24), and failed parts are compared with the baseline when there is one (vsBaseline)
#   -Baseline    commands.test at the item's base commit, in a throwaway detached worktree of my clone
#                (<workspaceRoot>\baselines\<slug>-<base8>); every part runs; shared by items on that base
#   -Force       run even when a record for this HEAD (or base), tier and command exists
# Each part runs on its own with Git Bash, so every part has its own exit code and log. A work item's
# records go to office/work/<id>/test-runs/<head8>-<tier>.json and are reused while HEAD, the command and
# a clean worktree stay the same. The worktree must stay clean (JUnit files go to {junitDir}, outside it).
# Prints JSON: { ok, id, tier, head, base, status, cached, cacheable, selection, parts, vsBaseline, recordPath }
# status: passed | failed | not-run (a part's command did not run at all). On error: { ok: false, id, error }.
# Always exits 0 so the caller reads the JSON.
param(
    [Parameter(Mandatory)][string]$Id,
    [ValidateSet('fast', 'full')][string]$Tier,
    [switch]$Baseline,
    [switch]$Force,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'),
    [string]$ConfigPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config' 'office.json')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    if ($Baseline -eq [bool]$Tier) { throw 'Give either -Tier fast|full or -Baseline.' }
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'TestRuns.psm1') -Force
    $config = Get-OfficeConfig -Path $ConfigPath
    $rec = if ($Baseline) { Invoke-OfficeBaselineRun -OfficeRoot $OfficeRoot -Id $Id -Config $config -Force:$Force }
           else { Invoke-OfficeTestRun -OfficeRoot $OfficeRoot -Id $Id -Config $config -Tier $Tier -Force:$Force }
    $out = [ordered]@{ ok = $true; id = $Id; tier = $(if ($Baseline) { 'baseline' } else { $Tier }) }
    foreach ($k in 'head', 'base', 'status', 'cached', 'cacheable', 'selection', 'parts', 'vsBaseline', 'recordPath') {
        if ($rec.Contains($k)) { $out[$k] = $rec[$k] }
    }
}
catch {
    $out = [ordered]@{ ok = $false; id = $Id; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 8
exit 0

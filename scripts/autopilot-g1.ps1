# Autopilot (SPEC §3.14, T32): approves the pending G1 of one work item when every Test-AutopilotG1 check
# passes, through the same Invoke-OfficeG1Ruling as my own approval. Otherwise the G1 stays pending for
# me (/huddle-decide) and nothing changes. Writes nothing outside the office folder and config/office.json
# (the latter only when an approved plan brings project settings, which Test-AutopilotG1 never passes).
# Prints JSON: { ok, action: approved | stopped, id, decision, state, reason, checks, builder }
#   builder: the input for the Builder's analysis-comment run (approved only), as resolve-decision.ps1 gives it.
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Id)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$officeRoot = Join-Path $repoRoot 'office'
$configPath = Join-Path $repoRoot 'config' 'office.json'

try {
    if ($Id -cnotmatch '^[a-z0-9._-]+-\d+$') { throw "'$Id' is not a work item id." }
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Huddle.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1') -Force
    $r = Invoke-AutopilotG1 -OfficeRoot $officeRoot -Id $Id -Config (Get-OfficeConfig -Path $configPath) -ConfigPath $configPath -Autopilot (Get-AutopilotConfig)
    $out = [ordered]@{ ok = $true; action = $r.action; id = $Id; decision = $r.decision; state = $r.state; reason = $r.reason; checks = @($r.checks); builder = $null }
    if ($r.action -ceq 'approved') {
        $out.builder = Get-HuddleAnalysisInput -OfficeRoot $officeRoot -Id $Id -WorkItemConfig (Get-WorkItemConfig) -OfficeConfig (Get-OfficeConfig -Path $configPath)
    }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
if (Get-Command Sync-OfficeVault -ErrorAction Ignore) { Sync-OfficeVault -OfficeRoot $officeRoot }   # SPEC §3.15
$out | ConvertTo-Json -Depth 6
exit 0

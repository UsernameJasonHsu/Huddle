# Autopilot (SPEC §3.14, T32): what /huddle-auto does next. Reads only: the office folder, config and
# one jira-sync-check.ps1 run (Jira search, GitLab issue search). Prints JSON:
#   { ok, enabled, limits: { maxIssuesPerPass, maxDeliveriesPerPass },
#     items: [{ id, ref, state, next: deliver | build | g1-check | take | stopped, reason }],
#     jira:  [{ key, project, next: draft | record-stop | stopped | skip, reason }], jiraError }
# A failed Jira read is reported in jiraError and leaves items untouched.
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
param()

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1') -Force
    $autopilot = Get-AutopilotConfig
    $rows = @(); $jiraError = $null
    if ($autopilot.enabled -and @($autopilot.jiraProjects.Keys).Count) {
        $json = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'jira-sync-check.ps1')
        $sync = ($json -join "`n") | ConvertFrom-Json -AsHashtable
        if ($sync['ok']) { $rows = @($sync['issues']) } else { $jiraError = $sync['error'] }
    }
    $next = Get-AutopilotNext -OfficeRoot (Join-Path $repoRoot 'office') -Config (Get-OfficeConfig) -Autopilot $autopilot -JiraRows $rows
    $out = [ordered]@{
        ok = $true; enabled = $next.enabled
        limits = [ordered]@{ maxIssuesPerPass = $autopilot.maxIssuesPerPass; maxDeliveriesPerPass = $autopilot.maxDeliveriesPerPass }
        items = @($next.items); jira = @($next.jira); jiraError = $jiraError
    }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 6
exit 0

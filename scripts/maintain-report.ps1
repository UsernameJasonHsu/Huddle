# Weekly maintenance report of one registered project (SPEC §3.17). Reads the office's test records, the
# project's clone at origin/<baseBranch> (git reads only) and its GitLab pipelines (GET only); writes
# office/maintenance/<slug>/<date>.json and, with vaultPath, <vaultPath>/maintenance/<date>-<slug>.md.
# It opens no issue and changes no code, work item or config.
#   -Project <path>   a registered project (config/office.json)
#   -Notes <md file>  what the session found by reading; added to the note as candidates
#   -NoCi             do not read pipelines
#   -DryRun           collect and print, write nothing
# Prints JSON: { ok, project, date, json, note, comparedWith, counts, errors }; { ok: false, error } on failure.
param(
    [Parameter(Mandatory)][string]$Project,
    [string]$Notes,
    [int]$Days = 30,
    [switch]$NoCi,
    [switch]$DryRun,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1')
    Import-Module (Join-Path $PSScriptRoot 'Maintain.psm1') -Force
    $config = Get-OfficeConfig
    $text = $null
    if ($Notes) {
        if (-not (Test-Path -LiteralPath $Notes -PathType Leaf)) { throw "notes file '$Notes' does not exist." }
        $text = Get-Content -Raw -Encoding utf8 -LiteralPath $Notes
    }
    $report = Get-MaintainReport -OfficeRoot $OfficeRoot -Config $config -WorkItemConfig (Get-WorkItemConfig) -ProjectPath $Project -Days $Days -NoCi:$NoCi
    $saved = if ($DryRun) { [pscustomobject]@{ json = $null; note = $null; comparedWith = $null } }
    else { Save-MaintainReport -OfficeRoot $OfficeRoot -Report $report -VaultPath $(if ($config.ContainsKey('vaultPath')) { $config['vaultPath'] }) -Notes $text }
    $out = [ordered]@{
        ok = $true; project = $report.project; date = $report.date; commit = $report.commit
        json = $saved.json; note = $saved.note; comparedWith = $saved.comparedWith
        counts = [ordered]@{
            failsAtBase = if ($report.tests) { @($report.tests.failsAtBase).Count } else { $null }
            acrossItems = if ($report.tests) { @($report.tests.acrossItems).Count } else { $null }
            excluded = @($report.excluded).Count
            skipped = if ($report.skipped) { $report.skipped.count } else { $null }
            docRefs = if ($report.docs) { $report.docs.count } else { $null }
            ciMedianSeconds = if ($report.ci) { $report.ci.medianSeconds } else { $null }
        }
        errors = @($report.errors)
    }
    if ($DryRun) { $out.report = $report }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 9
exit 0

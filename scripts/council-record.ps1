# /huddle-scout: saves the council's note on one waiting work item (SPEC §3.15).
#
#   pwsh -NoProfile -File scripts/council-record.ps1 -Ref <group/project#iid> -Report <json file>
#
# The report file (kept outside the repo) holds: verdict (take | ask | skip), summary, mode
# (teammates | subagents), members, and the optional lists scope, acceptance, questions, risks.
# Writes only office/council/<id>.json; no work item is registered and no state changes.
# Prints JSON: { ok, path, ref, verdict, route } or { ok: false, error }. Always exits 0.
param(
    [Parameter(Mandatory)][string]$Ref,
    [Parameter(Mandatory)][string]$Report,
    [string]$OfficeRoot,
    [string]$ConfigPath
)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Council.psm1') -Force
    if (-not $OfficeRoot) { $OfficeRoot = Join-Path $repoRoot 'office' }
    $config = if ($ConfigPath) { Get-OfficeConfig -Path $ConfigPath } else { Get-OfficeConfig }
    $doc = Get-Content -Raw -Encoding utf8 -LiteralPath $Report | ConvertFrom-Json -AsHashtable
    if ($doc -isnot [Collections.IDictionary]) { throw 'The report file must hold one JSON object.' }
    $saved = Save-CouncilNote -OfficeRoot $OfficeRoot -Config $config -Ref $Ref -Report $doc
    $out = [ordered]@{ ok = $true; path = $saved.path; ref = $saved.note.ref; verdict = $saved.note.verdict; route = $saved.note.route }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 4
exit 0

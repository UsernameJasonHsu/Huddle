# Writes the replay page of one work item (agent visualization level 3, static): office/work/<id>/replay.html,
# from its events.jsonl, thread.md, status.json history and decisions/. Local only; the file goes away with
# the work item folder (retention). Prints JSON: { ok, id, path, runs, events, sections }; on error
# { ok: false, id, error }. Always exits 0.
param(
    [Parameter(Mandatory)][string]$Id,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Replay.psm1') -Force
    $workDir = Join-Path $OfficeRoot 'work' $Id
    if (-not (Test-Path -LiteralPath (Join-Path $workDir 'status.json'))) { throw "no work item '$Id' in $OfficeRoot" }
    $model = Get-ReplayModel -WorkDir $workDir
    $path = Join-Path $workDir 'replay.html'
    [IO.File]::WriteAllText($path, (ConvertTo-ReplayHtml -Model $model), [Text.UTF8Encoding]::new($false))
    $out = [ordered]@{
        ok = $true; id = $Id; path = $path; runs = $model.runs.Count; events = $model.events.Count
        sections = @($model.sections | ForEach-Object { $_.key })
    }
}
catch {
    $out = [ordered]@{ ok = $false; id = $Id; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 4
exit 0

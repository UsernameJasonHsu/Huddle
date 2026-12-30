# /huddle-scout: which work items assigned to me wait for the council (SPEC §3.15). Reads only:
# office/assigned.json, office/work/, office/council/ and the office config. Prints JSON:
#   { ok, fetchedAt, stale, line: { work: { active, limit, free }, personal: { ... } },
#     waiting: [{ ref, id, title, webUrl, updatedAt, discussed, verdict, lane, lineFree, repoPath }],
#     next: [ the first -Max waiting items not discussed yet; empty while the list is stale ] }
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
param(
    [int]$Max = 1,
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
    $next = Get-CouncilNext -OfficeRoot $OfficeRoot -Config $config -Max $Max
    $out = [ordered]@{
        ok = $true; fetchedAt = $next.fetchedAt; stale = $next.stale; line = $next.line
        waiting = @($next.waiting); next = @($next.next)
    }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 6
exit 0

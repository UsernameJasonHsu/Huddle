# Lists the characters nobody can see in a review that a work item's change adds: bidirectional
# controls, zero-width characters, a BOM inside the text, control characters other than tab, CR and LF.
# Compares the build's diff base (its base commit, or the newest base-branch commit it has merged, also
# during an unfinished merge: Get-OfficeDiffBase) with the worktree as it is now (committed, staged,
# unstaged and untracked files), so the Builder runs it before each commit (`checks.hiddenChars` of
# build-step.ps1). What a merge brought in from the base branch is not counted.
# loop-complete.ps1 runs the same scan on the committed change and blocks the item on a finding.
# Local only: reads office/ and the worktree. Prints JSON:
#   { ok, id, base, clean, findings: [{ file, line, column, code, name }] }
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
param(
    [Parameter(Mandatory)][string]$Id,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'),
    [string]$ConfigPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config' 'office.json')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $build = $s['build']
    if (-not $build -or -not $build.worktree -or -not $build.baseCommit) { throw "'$Id' has no worktree yet; run build-step.ps1 first." }
    if (-not (Test-Path -LiteralPath $build.worktree -PathType Container)) { throw "worktree '$($build.worktree)' is missing." }
    $diffBase = Get-OfficeBuildDiffBase -Item $s -Config (Get-OfficeConfig -Path $ConfigPath)
    $found = @(Get-OfficeHiddenCharacters -Worktree $build.worktree -Base $diffBase)
    $out = [ordered]@{
        ok = $true; id = $Id; base = $diffBase; clean = ($found.Count -eq 0)
        findings = @($found | ForEach-Object { [ordered]@{ file = $_.File; line = $_.Line; column = $_.Column; code = $_.Code; name = $_.Name } })
    }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 5
exit 0

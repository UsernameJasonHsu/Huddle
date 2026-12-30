# Abandons a work item that will not be built (for example its issue was closed another way): a PARKED
# one, or one never built (NEW, BRIEFED, PLANNED, or BLOCKED from one of those; /huddle-tick reports
# those with a closed issue as `issue-closed`). It then no longer holds a build slot (`maxActiveBuilds`),
# no longer changes state, and is no longer briefed, planned or given G1; its state is kept and
# `abandonedAt` marks it. Refused with a pending decision or while its worktree still exists; this
# script removes nothing. Local only: nothing is read from or written to GitLab.
# Run it only when I ask to abandon the work item. Prints JSON:
#   { ok, id, state, resumeTo, abandonedAt }
# -Ref is 'group/project#iid', 'project#iid', the issue URL, or the office id.
# On failure: { ok: false, ref, error }. Always exits 0 so the caller reads the JSON.
param(
    [Parameter(Mandatory)][string]$Ref,
    [string]$Note,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    $id = $Ref.Trim()
    if (-not (Test-Path -LiteralPath (Join-Path $OfficeRoot 'work' $id 'status.json'))) {
        # Short refs ('project#iid') are resolved against the work items already in the office.
        $known = @(Get-ChildItem -LiteralPath (Join-Path $OfficeRoot 'work') -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'status.json') } |
            ForEach-Object { $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $_.Name; "$($s.project)#$($s.iid)" })
        $r = ConvertFrom-OfficeWorkItemRef -Ref $Ref -AssignedReferences $known
        $id = Get-OfficeWorkItemId -ProjectPath $r.ProjectPath -Iid $r.Iid
    }
    $res = Stop-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $id -Note $Note
    $out = [ordered]@{ ok = $true; id = $res.Id; state = $res.State; resumeTo = $res.ResumeTo; abandonedAt = $res.AbandonedAt }
}
catch {
    $out = [ordered]@{ ok = $false; ref = $Ref; error = $_.Exception.Message }
}
if (Get-Command Sync-OfficeVault -ErrorAction Ignore) { Sync-OfficeVault -OfficeRoot $OfficeRoot }   # SPEC §3.15
$out | ConvertTo-Json -Depth 5
exit 0

# Autopilot (SPEC §3.14, T32): after auto-deliver.ps1 refused a READY work item, raises the decision that
# waits for me: G2 manual-test when the manual test is the only failed check, otherwise G2 autopilot-stop.
# Reads office/work/<id>/auto-deliver-refused.json (it must be for the READY head). Run notify-decision.ps1
# next so Teams tells me. Prints JSON: { ok, id, decision, kind, failed }.
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Id)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    if ($Id -cnotmatch '^[a-z0-9._-]+-\d+$') { throw "'$Id' is not a work item id." }
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1') -Force
    $r = Invoke-AutopilotStop -OfficeRoot (Join-Path (Split-Path -Parent $PSScriptRoot) 'office') -Id $Id
    $out = [ordered]@{ ok = $true; id = $r.id; decision = $r.decision; kind = $r.kind; failed = @($r.failed) }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
if (Get-Command Sync-OfficeVault -ErrorAction Ignore) { Sync-OfficeVault -OfficeRoot (Join-Path (Split-Path -Parent $PSScriptRoot) 'office') }   # SPEC §3.15
$out | ConvertTo-Json -Depth 4
exit 0

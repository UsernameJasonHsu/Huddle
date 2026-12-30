# Autopilot (SPEC §3.14, T32): Jira issues autopilot did not open a GitLab issue for.
#   -Key <KEY> -Record reassign   records a stop for a Jira issue whose linked GitLab issue someone else
#                                 holds (autopilot never reassigns); /huddle-auto runs this for
#                                 next: record-stop, then notify-decision.ps1 sends the card.
#   -Key <KEY> -Choice 1|2|3      my ruling (/huddle-decide): 1 retry (the next pass drafts again),
#                                 2 manual (I use /jira-to-gitlab), 3 ignore. Nothing is deleted.
# Writes only office/jira/<KEY>/stop.json. Prints JSON: { ok, key, action, resolution }.
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
[CmdletBinding(DefaultParameterSetName = 'choice')]
param(
    [Parameter(Mandatory)][string]$Key,
    [Parameter(Mandatory, ParameterSetName = 'choice')][ValidateRange(1, 3)][int]$Choice,
    [Parameter(Mandatory, ParameterSetName = 'record')][ValidateSet('reassign')][string]$Record
)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$officeRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'office'

try {
    if ($Key -cnotmatch '^[A-Z][A-Z0-9]+-\d+$') { throw "'$Key' is not a Jira key." }
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1') -Force
    if ($PSCmdlet.ParameterSetName -ceq 'record') {
        Write-AutopilotJiraStop -OfficeRoot $officeRoot -Key $Key -Failed @([pscustomobject]@{
            name = 'reassign'; ok = $false; detail = 'a GitLab issue links this key but someone else holds it; autopilot never reassigns'
        })
        $out = [ordered]@{ ok = $true; key = $Key; action = 'recorded'; resolution = $null }
    }
    else {
        $r = Resolve-AutopilotJiraStop -OfficeRoot $officeRoot -Key $Key -Choice $Choice
        $out = [ordered]@{ ok = $true; key = $Key; action = 'resolved'; resolution = $r.resolution }
    }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
if (Get-Command Sync-OfficeVault -ErrorAction Ignore) { Sync-OfficeVault -OfficeRoot $officeRoot }   # SPEC §3.15
$out | ConvertTo-Json -Depth 4
exit 0

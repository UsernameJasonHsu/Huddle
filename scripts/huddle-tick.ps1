# One /huddle-tick pass without agent work (SPEC §3.5, §3.8): reads office/inbox, registers new
# items, checks every office work item's issue updated_at, raises G2 for changes after BUILDING,
# lists the Intake runs the session must dispatch, checks the MRs that work items wait for (T21) and
# the MRs of DELIVERED work items (T20), and runs the retention pass. Reads from GitLab only. Prints JSON:
#   { ok, inbox: [...], updates: [...], intake: [<huddle-take.ps1 result>...], delivered: [...],
#     unblocked: [...], purged: [...], purgeSkipped, scope, errors: [...] }
# -Autopilot: only inbox files and work items of the projects in config/autopilot.json (none while it is
# disabled); inbox files of other projects stay where they are, and the retention pass is skipped.
# An inbox file of a project in `councilProjects` stays too (`held`) until the council's scout left a
# current note with verdict `take` on it.
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
param(
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'),
    # /huddle-auto (SPEC §3.14): only the projects in config/autopilot.json, and no retention pass.
    [switch]$Autopilot
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Huddle.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1')
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
    $scope = @{}
    if ($Autopilot) {
        Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1')
        $ap = Get-AutopilotConfig
        $scope = @{ Projects = [string[]]@(if ($ap.enabled) { $ap.projects }); NoPurge = $true }
        if (@($ap.councilProjects).Count) {
            $office = $OfficeRoot
            $scope.InboxHold = {
                param([string]$ProjectPath, [int]$Iid)
                $g = Test-AutopilotCouncil -OfficeRoot $office -Autopilot $ap -ProjectPath $ProjectPath -Iid $Iid -RequireCurrent
                if (-not $g.pass) { $g.reason }
            }.GetNewClosure()
        }
    }
    $out = Invoke-HuddleTick -OfficeRoot $OfficeRoot -WorkItemConfig (Get-WorkItemConfig) -OfficeConfig (Get-OfficeConfig) @scope
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
if (Get-Command Sync-OfficeVault -ErrorAction Ignore) { Sync-OfficeVault -OfficeRoot $OfficeRoot }   # SPEC §3.15
$out | ConvertTo-Json -Depth 6
exit 0

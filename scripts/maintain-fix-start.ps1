# Maintenance fix (SPEC §3.17): makes the worktree the council's developer changes the project in, for
# a project in fixProjects of config/maintain.json: <workspaceRoot>\worktrees\maintain-<slug>-<date> on
# the new branch huddle/maintain-<date>, at the fetched tip of the base branch. My own clone's checkout
# is not touched and nothing is pushed. Reads GitLab only to see whether the merge request of the run
# before is still open (then it refuses).
# Prints JSON: { ok, action: started | resumed | refused, reason, project, date, branch, worktree, base,
# baseBranch, kinds, maxCandidates, maxFiles, cleaned }. Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Project)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'MaintainFix.psm1') -Force
    $gitlabHost = (Get-WorkItemConfig).gitlabHost
    $readMr = {
        param($project, $iid)
        (Invoke-GitLabApi -GitLabHost $gitlabHost -Endpoint "projects/$([uri]::EscapeDataString($project))/merge_requests/$iid")[0]['state']
    }.GetNewClosure()
    $result = Start-MaintainFix -OfficeRoot (Join-Path $repoRoot 'office') -Config (Get-OfficeConfig) -FixConfig (Get-MaintainFixConfig) `
        -ProjectPath $Project -ReadMr $readMr
}
catch {
    $result = [ordered]@{ ok = $false; action = 'refused'; reason = $_.Exception.Message; project = $Project }
}
$result | ConvertTo-Json -Depth 5
exit 0

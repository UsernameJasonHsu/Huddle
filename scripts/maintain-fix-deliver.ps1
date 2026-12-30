# Maintenance fix (SPEC §3.17): ends the run that maintain-fix-start.ps1 began. It checks what the
# council's developer committed in the run's worktree, runs the project's full tests there (and the
# baseline of the base commit when a part fails), and only when every check passes pushes the branch
# and opens the merge request with my account. Anything else: nothing is pushed, the branch stays
# local, and the reason goes to office/maintenance/<slug>/fix.json and the vault note.
#
# This is an outward write without a G3 prompt, so it takes nothing but the project: the branch, the
# worktree and the base come from the run record, the title and description are built here, and the
# project must be in fixProjects of config/maintain.json. The push never sets an upstream and never
# forces. It is what the weekly task runs (scripts/maintain-weekly.ps1 -Fix) or what I run by hand; a
# Claude Code session never runs it. -DryRun runs the checks and the tests and stops before the push.
#
# Prints JSON: { ok, action: delivered | refused | nothing | none, project, reason, checks, mr, note }.
# Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [switch]$DryRun
)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'MaintainFix.psm1') -Force
    $gitlabHost = (Get-WorkItemConfig).gitlabHost
    $readOpenMrs = {
        param($project, $branch)
        Invoke-GitLabApi -GitLabHost $gitlabHost -Endpoint "projects/$([uri]::EscapeDataString($project))/merge_requests?state=opened&source_branch=$([uri]::EscapeDataString($branch))"
    }.GetNewClosure()
    $push = {
        param($worktree, $branch)
        $out = & git -C $worktree push origin $branch 2>&1
        if ($LASTEXITCODE -ne 0) { throw "git push origin $branch failed (exit $LASTEXITCODE): $($out -join ' ')" }
    }.GetNewClosure()
    $createMr = {
        param($project, $body)
        $tmp = [IO.Path]::GetTempFileName()
        try {
            [IO.File]::WriteAllText($tmp, ($body | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
            $out = & glab api --hostname $gitlabHost --method POST "projects/$([uri]::EscapeDataString($project))/merge_requests" `
                --input $tmp -H 'Content-Type: application/json' 2>&1
            if ($LASTEXITCODE -ne 0) { throw "glab api POST merge_requests failed (exit $LASTEXITCODE): $($out -join ' ')" }
            ($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] }) -join "`n" | ConvertFrom-Json -AsHashtable
        }
        finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
    }.GetNewClosure()
    $result = Invoke-MaintainFixDeliver -OfficeRoot (Join-Path $repoRoot 'office') -Config (Get-OfficeConfig) -FixConfig (Get-MaintainFixConfig) `
        -ProjectPath $Project -ReadOpenMrs $readOpenMrs -Push $push -CreateMr $createMr -DryRun:$DryRun
}
catch {
    $result = [ordered]@{ ok = $false; action = 'refused'; project = $Project; reason = $_.Exception.Message; checks = @(); mr = $null; note = $null }
}
$result | ConvertTo-Json -Depth 6
exit 0

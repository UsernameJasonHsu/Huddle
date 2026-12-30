# Autopilot (SPEC §3.14, T30): delivers one READY work item without asking me: pushes its branch and
# opens the MR from mr-draft.md, then records the delivery (READY -> DELIVERED). It is one of the two
# outward writes that .claude/settings.json allows without a G3 prompt, so it takes nothing but the
# work item id: everything else comes from the office folder and config, and every check runs again
# here before the push (Invoke-AutopilotDeliver in Autopilot.psm1). [CmdletBinding()] rejects any other
# argument. The push never sets an upstream and never forces; the MR is opened with my account.
#
# Prints JSON: { ok, action: delivered | refused | blocked | opened-not-recorded, id, reason, checks,
# decision, mr, vault (delivered only, SPEC §3.15) }. Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Id)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$officeRoot = Join-Path $repoRoot 'office'

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Huddle.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1') -Force
    $workItemConfig = Get-WorkItemConfig
    $gitlabHost = $workItemConfig.gitlabHost

    $read = {
        param($project, $iid, $branch)
        $api = "projects/$([uri]::EscapeDataString($project))"
        $issue = (Invoke-GitLabApi -GitLabHost $gitlabHost -Endpoint "$api/issues/$iid")[0]
        $mrs = Invoke-GitLabApi -GitLabHost $gitlabHost -Endpoint "$api/merge_requests?state=opened&source_branch=$([uri]::EscapeDataString($branch))"
        @{ description = [string]$issue['description']; openMrs = @($mrs) }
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
    $complete = {
        param($id)
        Invoke-HuddleDeliverComplete -OfficeRoot $officeRoot -Id $id -WorkItemConfig $workItemConfig
    }.GetNewClosure()

    $result = Invoke-AutopilotDeliver -Id $Id -OfficeRoot $officeRoot -Config (Get-OfficeConfig) -Autopilot (Get-AutopilotConfig) `
        -JiraHost $workItemConfig.jiraHost -Read $read -Push $push -CreateMr $createMr -Complete $complete
    if ($result.action -ceq 'delivered') {
        $vault = Export-OfficeDelivered -OfficeRoot $officeRoot -Id $Id -ConfigPath (Join-Path $repoRoot 'config' 'office.json')
        $result | Add-Member -NotePropertyName 'vault' -NotePropertyValue $vault
    }
}
catch {
    $result = [ordered]@{ ok = $false; action = 'refused'; id = $Id; reason = $_.Exception.Message; checks = @(); decision = $null; mr = $null }
}
$result | ConvertTo-Json -Depth 6
exit 0

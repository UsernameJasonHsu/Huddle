# Stand-in for scripts/WorkItems.psm1 used by tests/session-brief.Tests.ps1.
# The real module talks to GitLab; this one returns fixed data chosen by $env:BRIEF_STUB_MODE.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-WorkItemConfig {
    $config = @{ gitlabHost = 'gitlab.example'; projectPriority = @('acme/SupportDesk') }
    if ($env:BRIEF_STUB_JIRA) { $config.jiraHost = 'jira.example' }
    # Any $env:BRIEF_STUB_PERSONAL value configures personal projects; 'none' does only that.
    if ($env:BRIEF_STUB_PERSONAL) { $config.personalProjects = @('me/*') }
    $config
}

function Get-SortedWorkItems {
    param([hashtable]$Config)
    switch ($env:BRIEF_STUB_MODE) {
        'fail'  { throw 'glab api issues failed (exit 1): stub failure' }
        'empty' { return @() }
        default {
            # $env:BRIEF_STUB_PERSONAL: 'add' appends two items of a personal project (the second has
            # open MR !4); 'one' appends only the first; 'only' returns just those two; 'none' adds no
            # item (personal projects are configured, nothing is open in them). Unset: assigned work
            # only and no personal projects configured, as it always was.
            $work = @(
                [pscustomobject]@{
                    Reference = 'acme/SupportDesk#348'; Title = 'Check TEST disk quota | threshold'
                    SeveritySource = 'priority::high (fallback)'; IdleDays = 37; DueDate = $null
                    WebUrl = 'https://gitlab.example/acme/SupportDesk/-/work_items/348'
                }
                [pscustomobject]@{
                    Reference = 'corp/portal/portal#407'; Title = 'PDF exports'
                    SeveritySource = 'priority::medium (fallback)'; IdleDays = 7; DueDate = '2026-12-01'
                    WebUrl = 'https://gitlab.example/corp/portal/portal/-/work_items/407'
                }
            )
            $personal = @(
                [pscustomobject]@{
                    Reference = 'me/sandbox#5'; Title = 'Median | helper'; Lane = 'personal'
                    SeveritySource = 'unset'; IdleDays = 2; DueDate = $null
                    WebUrl = 'https://gitlab.example/me/sandbox/-/work_items/5'
                }
                [pscustomobject]@{
                    Reference = 'me/sandbox#6'; Title = 'Variance'; Lane = 'personal'
                    SeveritySource = 'unset'; IdleDays = 1; DueDate = $null
                    WebUrl = 'https://gitlab.example/me/sandbox/-/work_items/6'
                }
            )
            switch ($env:BRIEF_STUB_PERSONAL) {
                'add'   { @($work) + @($personal) }
                'one'   { @($work) + @($personal[0]) }
                'only'  { $personal }
                default { $work }
            }
        }
    }
}

# Open MRs that close a work item. $env:BRIEF_STUB_OPENMR:
#   '348'   acme/SupportDesk#348 has open MR !573
#   'all'   both items have an open MR (portal#407's is a draft)
#   'error' the lookup fails for portal#407
#   unset   no item has an open MR
function Get-WorkItemOpenMrs {
    param([hashtable]$Config, [object[]]$Items = @())
    $map = @{}
    $errors = @()
    $mr573 = [pscustomobject]@{ Iid = 573; WebUrl = 'https://gitlab.example/acme/SupportDesk/-/merge_requests/573'; Draft = $false }
    $mr514 = [pscustomobject]@{ Iid = 514; WebUrl = 'https://gitlab.example/corp/portal/portal/-/merge_requests/514'; Draft = $true }
    switch ($env:BRIEF_STUB_OPENMR) {
        '348'   { $map['acme/SupportDesk#348'] = @($mr573) }
        'all'   { $map['acme/SupportDesk#348'] = @($mr573); $map['corp/portal/portal#407'] = @($mr514) }
        'error' { $errors = @('corp/portal/portal#407') }
    }
    if ($env:BRIEF_STUB_PERSONAL -and $env:BRIEF_STUB_PERSONAL -cne 'none') {
        $map['me/sandbox#6'] = @([pscustomobject]@{ Iid = 4; WebUrl = 'https://gitlab.example/me/sandbox/-/merge_requests/4'; Draft = $false })
    }
    [pscustomobject]@{ Map = $map; Errors = $errors }
}

# The only GitLab read the brief makes besides the list: a delivered work item's MR (T20).
# $env:BRIEF_STUB_MR = 'merged' serves a merged MR; anything else fails like an unreachable GitLab.
function Invoke-GitLabApi {
    param([string]$GitLabHost, [string]$Endpoint)
    if ($env:BRIEF_STUB_MR -ceq 'merged') {
        return , @(@{ iid = 9; state = 'merged'; merged_at = '2026-11-06T04:00:00.000Z'; head_pipeline = @{ status = 'success' } })
    }
    throw "glab api $Endpoint failed (exit 1): stub failure"
}

# Jira issues assigned to me. $env:BRIEF_STUB_JIRA:
#   'issues' two issues of three matching; SUPDEV-9 has no work item
#   'empty'  configured, nothing assigned
#   'error'  the read fails
#   unset    Jira is not configured (Get-WorkItemConfig has no jiraHost), so nothing is shown
function Get-JiraAssignedIssues {
    param([hashtable]$Config)
    $r = [ordered]@{ Configured = $true; Host = 'jira.example'; Issues = @(); Total = 0; Error = $null }
    switch ($env:BRIEF_STUB_JIRA) {
        'issues' {
            $r.Issues = @(
                [pscustomobject]@{
                    Key = 'SUPDEV-7'; Title = 'Quota | check'; Status = 'In Progress'; Priority = 'High'
                    DueDate = $null; IdleDays = 2; WebUrl = 'https://jira.example/browse/SUPDEV-7'
                }
                [pscustomobject]@{
                    Key = 'SUPDEV-9'; Title = 'Report export'; Status = 'Open'; Priority = 'Medium'
                    DueDate = '2026-12-05'; IdleDays = 11; WebUrl = 'https://jira.example/browse/SUPDEV-9'
                }
            )
            $r.Total = 3
        }
        'error' { $r.Error = 'Environment variable STUB_JIRA_TOKEN is not set (a Jira personal access token).' }
    }
    [pscustomobject]$r
}

function Find-WorkItemForJiraKey {
    param([string]$Key, [object[]]$Items = @())
    if ($Key -ceq 'SUPDEV-7') { return 'acme/SupportDesk#348' }
    $null
}

Export-ModuleMember -Function Get-WorkItemConfig, Get-SortedWorkItems, Invoke-GitLabApi, Get-WorkItemOpenMrs,
    Get-JiraAssignedIssues, Find-WorkItemForJiraKey

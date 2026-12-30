# Emits the ranked work item list as JSON for the work-items Claude Code mod.
# Output: { ok, fetchedAt, host, personalLane, mrLookupFailed: [reference],
#           items: [{ reference, project, lane, title, severitySource, idleDays, dueDate, webUrl,
#                     officeState, officeStage, openMrs: [{ iid, webUrl, draft }] }],
# `lane` is 'personal' for a project listed in `personalProjects` (ranked after all assigned work),
# otherwise 'work'. `personalLane` is true when `personalProjects` is configured: the pane then keeps
# the personal section even when no item is in it. `officeState` is the item's state in the Huddle office (null when it was never
# taken) and `officeStage` the state its progress is drawn from: the same, except that a PARKED or
# BLOCKED item keeps the stage it was held at.
#           jira?: { host, error, total,
#                    issues: [{ key, title, status, priority, idleDays, dueDate, webUrl, gitlab }] } }
# `jira` is present only when `jiraHost` is configured; `gitlab` is the reference of the open work
# item assigned to me whose description links the key ([KEY](https://<jiraHost>/browse/KEY), the
# rule CI jira-link-check uses), or null.
# On failure: { ok: false, error, check }. Always exits 0 so the caller reads the JSON.
[Console]::OutputEncoding = [Text.Encoding]::UTF8

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    $config = Get-WorkItemConfig
    $items = Get-SortedWorkItems -Config $config
    if ($null -eq $items) { $items = @() }

    # Open MRs that close an item (it waits for review or merge). A failed lookup leaves openMrs
    # empty for that item and lists its reference in mrLookupFailed.
    $openMrs = @{}
    $mrErrors = @()
    try {
        $lookup = Get-WorkItemOpenMrs -Config $config -Items $items
        $openMrs = $lookup.Map
        $mrErrors = @($lookup.Errors)
    }
    catch { $mrErrors = @($items | ForEach-Object Reference) }

    # Where each item stands in the Huddle office (local files only, no GitLab read). An item that was
    # never taken has no entry; a broken office folder leaves every item without one and hides nothing.
    $office = @{}
    try {
        Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
        $officeRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'office'
        foreach ($w in $items) {
            $project, $iid = "$($w.Reference)" -split '#', 2
            if (-not $project -or $iid -notmatch '^\d+$') { continue }
            $id = Get-OfficeWorkItemId -ProjectPath $project -Iid ([int]$iid)
            if (-not (Test-Path -LiteralPath (Join-Path $officeRoot "work/$id/status.json"))) { continue }
            try {
                $s = Get-OfficeWorkItem -OfficeRoot $officeRoot -Id $id
                # A held item (PARKED / BLOCKED) keeps the stage it was held at.
                $stage = if ($s.state -cin 'PARKED', 'BLOCKED' -and $s['resumeTo']) { $s['resumeTo'] } else { $s.state }
                $office[$w.Reference] = @{ State = [string]$s.state; Stage = [string]$stage }
            }
            catch { }
        }
    }
    catch { $office = @{} }

    $out = [ordered]@{
        ok             = $true
        fetchedAt      = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        host           = $config.gitlabHost
        personalLane   = [bool]($config.ContainsKey('personalProjects') -and @($config['personalProjects'] | Where-Object { $_ }).Count -gt 0)
        items          = @($items | ForEach-Object {
                [ordered]@{
                    reference      = $_.Reference
                    project        = $_.Project
                    lane           = if ("$($_.Lane)" -ceq 'personal') { 'personal' } else { 'work' }
                    title          = $_.Title
                    severitySource = $_.SeveritySource
                    idleDays       = $_.IdleDays
                    dueDate        = $_.DueDate
                    webUrl         = $_.WebUrl
                    officeState    = if ($office.ContainsKey($_.Reference)) { $office[$_.Reference].State } else { $null }
                    officeStage    = if ($office.ContainsKey($_.Reference)) { $office[$_.Reference].Stage } else { $null }
                    openMrs       = @($openMrs[$_.Reference] | Where-Object { $_ } | ForEach-Object {
                            [ordered]@{ iid = $_.Iid; webUrl = $_.WebUrl; draft = $_.Draft }
                        })
                }
            })
        mrLookupFailed = $mrErrors
    }

    # Jira issues where I am the assignee (only when `jiraHost` is configured). A failed read sets
    # jira.error and leaves the GitLab list as it is.
    if ($config.ContainsKey('jiraHost') -and $config['jiraHost']) {
        $jira = Get-JiraAssignedIssues -Config $config
        $out.jira = [ordered]@{
            host   = $jira.Host
            error  = $jira.Error
            total  = $jira.Total
            issues = @($jira.Issues | ForEach-Object {
                    [ordered]@{
                        key      = $_.Key
                        title    = $_.Title
                        status   = $_.Status
                        priority = $_.Priority
                        idleDays = $_.IdleDays
                        dueDate  = $_.DueDate
                        webUrl   = $_.WebUrl
                        gitlab   = Find-WorkItemForJiraKey -Key $_.Key -Items $items
                    }
                })
        }
    }
}
catch {
    $out = [ordered]@{
        ok    = $false
        error = "Fetching work items failed: $($_.Exception.Message)"
        check = 'Check `glab auth status --hostname gitlab.example.com`.'
    }
}

ConvertTo-Json -InputObject $out -Depth 5 -Compress

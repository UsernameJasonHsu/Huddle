# SessionStart hook: builds the ranked list of open work items assigned to me,
# followed by the Huddle office status (work item states, pending decisions).
# Emits hook JSON on stdout:
#   - hookSpecificOutput.additionalContext: markdown brief injected into the Claude session as context.
#   - systemMessage: plain-text list shown to the user in the terminal at startup.
# Never fails the session.
[Console]::OutputEncoding = [Text.Encoding]::UTF8

$context = [System.Collections.Generic.List[string]]::new()
$display = [System.Collections.Generic.List[string]]::new()

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    $config = Get-WorkItemConfig
    $items = Get-SortedWorkItems -Config $config
    if ($null -eq $items) { $items = @() }

    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    $context.Add("## Work item brief ($stamp, host: $($config.gitlabHost))")
    $context.Add('')
    $display.Add("Work items ($stamp, $($config.gitlabHost))")

    # With personal projects configured (`personalProjects`), their section is always there: when none
    # of them has an open item it says so, instead of the section going missing.
    $hasPersonalLane = $config.ContainsKey('personalProjects') -and @($config['personalProjects'] | Where-Object { $_ }).Count -gt 0
    $addEmptyPersonal = {
        $context.Add('')
        $context.Add('### Personal projects (my own, not assigned work): 0')
        $context.Add('')
        $context.Add('No open item in my personal projects is assigned to me.')
        $display.Add('  Personal projects (0)')
    }

    if ($items.Count -eq 0) {
        $context.Add('No open work items are assigned to me.')
        $display.Add('  No open work items are assigned to me.')
        if ($hasPersonalLane) { & $addEmptyPersonal }
    }
    else {
        # Items that already have an open MR closing them wait for review or merge, not for me to
        # start: they go in a section of their own, after the items that still need work. Each row
        # keeps its number in the ranked order. With no such item (or when the MR lookup is not
        # available) the list is exactly the single table it always was.
        $openMrs = @{}
        $mrErrors = @()
        try {
            $lookup = Get-WorkItemOpenMrs -Config $config -Items $items
            $openMrs = $lookup.Map
            $mrErrors = @($lookup.Errors)
        }
        catch { $mrErrors = @("all items ($($_.Exception.Message))") }

        $rank = 1
        $rows = @(foreach ($w in $items) {
                [pscustomobject]@{ Rank = $rank; Item = $w; Mrs = @($openMrs[$w.Reference] | Where-Object { $_ }) }
                $rank++
            })
        # Items in my personal projects (`personalProjects`) rank after all assigned work and get a
        # section of their own at the end; the two sections above it hold assigned work only. The
        # section is also there, empty, when personal projects are configured and none has an item.
        $personal = @($rows | Where-Object { "$($_.Item.Lane)" -ceq 'personal' })
        $work = @($rows | Where-Object { "$($_.Item.Lane)" -cne 'personal' })
        $todo = @($work | Where-Object { $_.Mrs.Count -eq 0 })
        $inReview = @($work | Where-Object { $_.Mrs.Count -gt 0 })
        $addDisplay = {
            param($r, [string]$suffix)
            $w = $r.Item
            $due = if ($w.DueDate) { $w.DueDate } else { '-' }
            $display.Add("  $($r.Rank). $($w.Reference)  [$($w.SeveritySource)]  idle $($w.IdleDays)d  due $due$suffix")
            $display.Add("     $($w.Title)")
            $display.Add("     $($w.WebUrl)")
        }

        $lead = "Open work items assigned to me: $($items.Count)."
        if ($personal.Count) {
            $verb = if ($personal.Count -eq 1) { 'is' } else { 'are' }
            $lead += " $($personal.Count) of them $verb in my personal projects: ranked after all assigned work and listed last, in a section of their own."
        }
        $context.Add("$lead Already ranked by source (Jira before GitLab) -> project priority -> severity -> idle days.")
        $context.Add('')
        if ($inReview.Count) {
            $context.Add("### Not started or still in progress (no open MR): $($todo.Count)")
            $context.Add('')
        }
        if (-not $work.Count) {
            $context.Add('No open assigned work: every open item is in my personal projects.')
        }
        elseif ($todo.Count -or -not $inReview.Count) {
            $context.Add('| # | Reference | Title | Severity (source) | Idle days | Due | URL |')
            $context.Add('|---|---|---|---|---|---|---|')
            foreach ($r in $todo) {
                $w = $r.Item
                $title = $w.Title -replace '\|', '\|'
                $due = if ($w.DueDate) { $w.DueDate } else { '-' }
                $context.Add("| $($r.Rank) | $($w.Reference) | $title | $($w.SeveritySource) | $($w.IdleDays) | $due | $($w.WebUrl) |")
                & $addDisplay $r ''
            }
        }
        else {
            # With personal items listed below, "every open work item" would wrongly cover them too.
            $scope = if ($personal.Count) { 'assigned work item' } else { 'work item' }
            $context.Add("None: every open $scope already has an open MR.")
        }
        if ($inReview.Count) {
            $context.Add('')
            $context.Add("### MR already open, waiting for review or merge: $($inReview.Count)")
            $context.Add('')
            $context.Add('`#` is the item''s place in the ranked order above. The MR closes the work item when it is merged.')
            $context.Add('')
            $context.Add('| # | Reference | Title | MR | Severity (source) | Idle days | Due | URL |')
            $context.Add('|---|---|---|---|---|---|---|---|')
            $display.Add("  MR already open, waiting for review or merge ($($inReview.Count)):")
            foreach ($r in $inReview) {
                $w = $r.Item
                $title = $w.Title -replace '\|', '\|'
                $due = if ($w.DueDate) { $w.DueDate } else { '-' }
                $mrText = ($r.Mrs | ForEach-Object { "!$($_.Iid)$(if ($_.Draft) { ' (draft)' })" }) -join ', '
                $context.Add("| $($r.Rank) | $($w.Reference) | $title | $mrText | $($w.SeveritySource) | $($w.IdleDays) | $due | $($w.WebUrl) |")
                & $addDisplay $r "  MR $mrText"
            }
        }
        if ($personal.Count) {
            $context.Add('')
            $context.Add("### Personal projects (my own, not assigned work): $($personal.Count)")
            $context.Add('')
            $context.Add('`#` is the item''s place in the ranked order above. `MR` is an open MR that closes the item when merged; `-` means there is none.')
            $context.Add('')
            $context.Add('| # | Reference | Title | MR | Severity (source) | Idle days | Due | URL |')
            $context.Add('|---|---|---|---|---|---|---|---|')
            $display.Add("  Personal projects ($($personal.Count)):")
            foreach ($r in $personal) {
                $w = $r.Item
                $title = $w.Title -replace '\|', '\|'
                $due = if ($w.DueDate) { $w.DueDate } else { '-' }
                $mrText = ($r.Mrs | ForEach-Object { "!$($_.Iid)$(if ($_.Draft) { ' (draft)' })" }) -join ', '
                $context.Add("| $($r.Rank) | $($w.Reference) | $title | $(if ($mrText) { $mrText } else { '-' }) | $($w.SeveritySource) | $($w.IdleDays) | $due | $($w.WebUrl) |")
                & $addDisplay $r $(if ($mrText) { "  MR $mrText" } else { '' })
            }
        }
        elseif ($hasPersonalLane) { & $addEmptyPersonal }
        if ($mrErrors.Count) {
            $context.Add('')
            $context.Add("MR lookup failed for: $($mrErrors -join ', '). These items are listed as having no open MR; that is not confirmed.")
            $display.Add("  MR lookup failed for $($mrErrors.Count) item(s); listed as having no open MR.")
        }
    }
}
catch {
    $context.Clear()
    $display.Clear()
    $msg = "Fetching work items failed: $($_.Exception.Message)"
    $check = 'Check `glab auth status --hostname gitlab.example.com`.'
    $context.Add('## Work item brief unavailable')
    $context.Add('')
    $context.Add($msg)
    $context.Add($check)
    $display.Add('Work item brief unavailable')
    $display.Add("  $msg")
    $display.Add("  $check")
}

# Jira issues where I am the assignee, read from Jira itself (only when `jiraHost` is configured).
# A list of its own after the ranked GitLab list: these are not ranked with it. A failed read is said,
# and never hides the work item list or the office status.
try {
    $jiraConfig = Get-WorkItemConfig
    if ($jiraConfig.ContainsKey('jiraHost') -and $jiraConfig['jiraHost']) {
        $jira = Get-JiraAssignedIssues -Config $jiraConfig
        $context.Add('')
        $display.Add('')
        if ($jira.Error) {
            $context.Add('## Jira issues unavailable')
            $context.Add('')
            $context.Add($jira.Error)
            $display.Add("Jira issues unavailable: $($jira.Error)")
        }
        else {
            $jiraIssues = @($jira.Issues)
            $context.Add("## Jira issues assigned to me (host: $($jira.Host)): $($jiraIssues.Count)")
            $context.Add('')
            $display.Add("Jira issues assigned to me ($($jira.Host)): $($jiraIssues.Count)")
            if ($jiraIssues.Count -eq 0) {
                $context.Add('No unresolved Jira issue is assigned to me.')
            }
            else {
                $gitlabItems = if (Test-Path variable:items) { @($items) } else { @() }
                $context.Add('Unresolved Jira issues where I am the assignee, in Jira''s order (priority, then least recently updated). They are not part of the ranked list above. `GitLab` is the open work item assigned to me whose description links the key (`[KEY](https://<jiraHost>/browse/KEY)`, the rule CI `jira-link-check` uses); `-` means there is none.')
                $context.Add('')
                $context.Add('| Key | Title | Status | Priority | Idle days | Due | GitLab | URL |')
                $context.Add('|---|---|---|---|---|---|---|---|')
                foreach ($j in $jiraIssues) {
                    $title = $j.Title -replace '\|', '\|'
                    $due = if ($j.DueDate) { $j.DueDate } else { '-' }
                    $ref = Find-WorkItemForJiraKey -Key $j.Key -Items $gitlabItems
                    if (-not $ref) { $ref = '-' }
                    $context.Add("| $($j.Key) | $title | $($j.Status) | $($j.Priority) | $($j.IdleDays) | $due | $ref | $($j.WebUrl) |")
                    $display.Add("  $($j.Key)  [$($j.Status), $($j.Priority)]  idle $($j.IdleDays)d  due $due$(if ($ref -ne '-') { "  GitLab $ref" })")
                    $display.Add("     $($j.Title)")
                    $display.Add("     $($j.WebUrl)")
                }
                if ($jira.Total -gt $jiraIssues.Count) {
                    $context.Add('')
                    $context.Add("Only the first $($jiraIssues.Count) of $($jira.Total) matching Jira issues are listed.")
                    $display.Add("  Only the first $($jiraIssues.Count) of $($jira.Total) are listed.")
                }
            }
        }
    }
}
catch {
    $context.Add('')
    $context.Add('## Jira issues unavailable')
    $context.Add('')
    $context.Add("Reading Jira failed: $($_.Exception.Message)")
    $display.Add('')
    $display.Add("Jira issues unavailable: $($_.Exception.Message)")
}

# Office status (Huddle) goes after the ranked list, which stays byte-for-byte as before.
# A broken office folder must not hide the work item list, so it is isolated in its own try.
$context.Add('')
$display.Add('')
try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    $officeRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'office'

    # Delivered MRs are read live here (T20), so a merge shows up without waiting for /huddle-tick.
    # A failed read keeps the last recorded status; the brief says so instead of failing.
    $mrNotes = @()
    try {
        Import-Module (Join-Path $PSScriptRoot 'Huddle.psm1') -Force
        $wcfg = Get-WorkItemConfig
        $mrCache = @{}
        # Waits too (T21): a work item whose MR was merged is shown as ready.
        $mrNotes = @((Update-HuddleWaits -OfficeRoot $officeRoot -WorkItemConfig $wcfg -MrCache $mrCache).errors) +
            @((Update-HuddleDeliveredMrs -OfficeRoot $officeRoot -WorkItemConfig $wcfg -MrCache $mrCache).errors)
    }
    catch { $mrNotes = @($_.Exception.Message) }

    Sync-OfficeVault -OfficeRoot $officeRoot   # SPEC §3.15: the MR states just read, and anything missed

    $office = Format-OfficeBrief -Summary (Get-OfficeSummary -OfficeRoot $officeRoot -WatchdogSummaryPath (Get-OfficeWatchdogSummaryPath))
    $context.AddRange([string[]]$office.Context)
    $display.AddRange([string[]]$office.Display)
    if ($mrNotes.Count) {
        $context.Add('')
        $context.Add("MR status could not be refreshed; the MR column shows the last recorded check. $($mrNotes -join ' | ')")
        $display.Add('  MR status could not be refreshed; showing the last recorded check.')
    }
}
catch {
    $context.Add('## Office status unavailable')
    $context.Add('')
    $context.Add("Reading the office folder failed: $($_.Exception.Message)")
    $display.Add("Office status unavailable: $($_.Exception.Message)")
}

[ordered]@{
    systemMessage      = ($display -join "`n")
    hookSpecificOutput = [ordered]@{
        hookEventName     = 'SessionStart'
        additionalContext = ($context -join "`n")
    }
} | ConvertTo-Json -Depth 4 -Compress

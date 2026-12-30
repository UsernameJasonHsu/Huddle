# For every unresolved Jira issue assigned to me, finds the GitLab issues that belong to it and says
# what is missing. Reads only: one Jira search, one `glab api user`, one GitLab issue search per key.
# Used by the `jira-to-gitlab` skill; the writes (create, reassign) are done there, after I approve.
#
# A GitLab issue belongs to a Jira issue when its description links the key as
# [KEY](https://<jiraHost>/browse/KEY), the rule CI `jira-link-check` uses. The search covers every
# project and state and any assignee, so an issue someone else holds, or a closed one, is found too.
#
# Output: { ok, jiraHost, me: { id, username }, total,
#           issues: [{ key, title, status, priority, webUrl, action, note,
#                      linked:   [{ reference, projectId, iid, state, assignee, title, webUrl }],
#                      mentions: [ same shape ] }] }
#   action  none      a linked issue is assigned to me
#           reassign  linked issues exist, none is assigned to me
#           create    no linked issue
#   note    why, in one line (for example the linked issue is closed, or issues only mention the key)
#   mentions  issues that name the key in title or description without the link; never a mapping
# On failure: { ok: false, error }. Always exits 0 so the caller reads the JSON.
param([string]$Key)

[Console]::OutputEncoding = [Text.Encoding]::UTF8

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    $config = Get-WorkItemConfig
    $jira = Get-JiraAssignedIssues -Config $config
    if (-not $jira.Configured) { throw 'jiraHost is not set in config/work-items.json.' }
    if ($jira.Error) { throw $jira.Error }

    $me = (Invoke-GitLabApi -GitLabHost $config.gitlabHost -Endpoint 'user')[0]
    $issues = @($jira.Issues)
    if ($Key) { $issues = @($issues | Where-Object { $_.Key -eq $Key.ToUpperInvariant() }) }

    $rows = foreach ($j in $issues) {
        $found = Invoke-GitLabApi -GitLabHost $config.gitlabHost `
            -Endpoint "issues?scope=all&state=all&in=title,description&per_page=100&search=$([uri]::EscapeDataString($j.Key))"
        $linked = @(); $mentions = @()
        foreach ($g in $found) {
            $row = [ordered]@{
                reference = "$($g['references']['full'])"
                projectId = $g['project_id']
                iid       = $g['iid']
                state     = "$($g['state'])"
                assignee  = if ($g['assignee']) { "$($g['assignee']['username'])" } else { $null }
                title     = "$($g['title'])"
                webUrl    = "$($g['web_url'])"
            }
            $keys = @(Get-JiraKeysFromDescription -Description "$($g['description'])" -JiraHost $jira.Host)
            if ($keys -contains $j.Key) { $linked += $row } else { $mentions += $row }
        }

        $mine = @($linked | Where-Object { $_.assignee -eq $me['username'] })
        $action = 'create'; $note = 'No GitLab issue links this key.'
        if ($mine.Count -gt 0) {
            $action = 'none'
            $open = @($mine | Where-Object { $_.state -eq 'opened' })
            $note = if ($open.Count -gt 0) { 'A linked issue is open and assigned to me.' }
            else { 'The linked issue assigned to me is closed while the Jira issue is unresolved.' }
        }
        elseif ($linked.Count -gt 0) {
            $action = 'reassign'
            $note = 'A linked issue exists but is not assigned to me.'
        }
        elseif ($mentions.Count -gt 0) {
            $note = 'Issues mention the key without the link; check them before opening a new one.'
        }

        [ordered]@{
            key = $j.Key; title = $j.Title; status = $j.Status; priority = $j.Priority; webUrl = $j.WebUrl
            action = $action; note = $note; linked = @($linked); mentions = @($mentions)
        }
    }

    [ordered]@{
        ok       = $true
        jiraHost = $jira.Host
        me       = [ordered]@{ id = $me['id']; username = "$($me['username'])" }
        total    = $jira.Total
        issues   = @($rows)
    } | ConvertTo-Json -Depth 6
}
catch {
    [ordered]@{ ok = $false; error = $_.Exception.Message } | ConvertTo-Json
}
exit 0

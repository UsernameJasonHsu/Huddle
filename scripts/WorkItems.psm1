Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot

function Get-WorkItemConfig {
    param([string]$Path = (Join-Path $script:RepoRoot 'config/work-items.json'))
    Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable
}

function Invoke-GitLabApi {
    param(
        [Parameter(Mandatory)][string]$GitLabHost,
        [Parameter(Mandatory)][string]$Endpoint
    )
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $out = & glab api --hostname $GitLabHost $Endpoint 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "glab api $Endpoint failed (exit $LASTEXITCODE): $($out -join "`n")"
    }
    $json = ($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    # ConvertFrom-Json may return a JSON array as a single object; piping flattens it.
    $parsed = $json | ConvertFrom-Json -AsHashtable
    , @($parsed | ForEach-Object { $_ })
}

# Open issues / work items assigned to the authenticated glab user, across all projects.
function Get-AssignedWorkItems {
    param([Parameter(Mandatory)][hashtable]$Config)
    $all = [System.Collections.Generic.List[object]]::new()
    $page = 1
    while ($true) {
        $batch = Invoke-GitLabApi -GitLabHost $Config.gitlabHost `
            -Endpoint "issues?scope=assigned_to_me&state=opened&per_page=100&page=$page"
        foreach ($i in $batch) { $all.Add($i) }
        if ($batch.Count -lt 100) { break }
        $page++
    }
    $all.ToArray()
}

function Get-ProjectRank {
    param([hashtable]$Config, [string]$ProjectPath)
    $list = @($Config.projectPriority)
    for ($k = 0; $k -lt $list.Count; $k++) {
        if ($ProjectPath -like $list[$k]) { return $k }
    }
    $list.Count
}

# Severity resolution order:
#   1. scoped label severity::<level>
#   2. built-in GitLab severity field (ignored when UNKNOWN)
#   3. scoped label priority::<level>  (only when priorityLabelFallback is true)
function Get-SeverityInfo {
    param([hashtable]$Config, [hashtable]$Item)
    $map = $Config.severityRank
    $unset = $map.Count

    foreach ($l in @($Item.labels)) {
        if ($l -match '^severity::(.+)$' -and $map.ContainsKey($Matches[1].ToLower())) {
            return @{ Rank = $map[$Matches[1].ToLower()]; Source = $l }
        }
    }
    $field = "$($Item.severity)".ToLower()
    if ($field -and $map.ContainsKey($field)) {
        return @{ Rank = $map[$field]; Source = "severity field: $field" }
    }
    if ($Config.priorityLabelFallback) {
        foreach ($l in @($Item.labels)) {
            if ($l -match '^priority::(.+)$' -and $map.ContainsKey($Matches[1].ToLower())) {
                return @{ Rank = $map[$Matches[1].ToLower()]; Source = "$l (fallback)" }
            }
        }
    }
    @{ Rank = $unset; Source = 'unset' }
}

# Where a work item came from: 'jira' when it carries the label named in `jiraLabel` (set by the Jira
# triage that opens the GitLab issue), otherwise 'gitlab'. Without `jiraLabel` every item ranks alike.
function Get-SourceInfo {
    param([hashtable]$Config, [hashtable]$Item)
    $label = if ($Config.ContainsKey('jiraLabel')) { "$($Config['jiraLabel'])" } else { '' }
    if (-not $label) { return @{ Source = 'gitlab'; Rank = 0 } }
    if (@($Item.labels) -contains $label) { return @{ Source = 'jira'; Rank = 0 } }
    @{ Source = 'gitlab'; Rank = 1 }
}

# Which lane a project is in: 'personal' when its path matches an entry of `personalProjects`
# (-like wildcards, as in `projectPriority`), otherwise 'work'. Without `personalProjects` every
# project is 'work'. Huddle counts build slots per lane with the same list (Office.psm1).
function Get-WorkItemLane {
    param([hashtable]$Config, [string]$ProjectPath)
    $list = if ($Config.ContainsKey('personalProjects')) { @($Config['personalProjects']) } else { @() }
    foreach ($pattern in $list) {
        if ($pattern -and $ProjectPath -like $pattern) { return 'personal' }
    }
    'work'
}

# Sort order: lane (assigned work before my personal projects) -> source (Jira before GitLab) ->
# project priority -> severity -> least recently updated first.
function Get-SortedWorkItems {
    param([Parameter(Mandatory)][hashtable]$Config)
    $now = [DateTimeOffset]::UtcNow
    $jiraHost = if ($Config.ContainsKey('jiraHost')) { "$($Config['jiraHost'])" } else { '' }
    $rows = foreach ($i in @(Get-AssignedWorkItems -Config $Config)) {
        $ref = $i.references.full
        $project = $ref.Split('#')[0]
        $sev = Get-SeverityInfo -Config $Config -Item $i
        $src = Get-SourceInfo -Config $Config -Item $i
        $updated = [DateTimeOffset]::Parse($i.updated_at)
        $lane = Get-WorkItemLane -Config $Config -ProjectPath $project
        [pscustomobject]@{
            Id             = $i.id
            Reference      = $ref
            Project        = $project
            Lane           = $lane
            LaneRank       = if ($lane -ceq 'personal') { 1 } else { 0 }
            Title          = $i.title
            JiraKeys       = @(Get-JiraKeysFromDescription -Description $i['description'] -JiraHost $jiraHost)
            Type           = $i.issue_type
            Labels         = @($i.labels)
            WebUrl         = $i.web_url
            DueDate        = $i.due_date
            Source         = $src.Source
            SourceRank     = $src.Rank
            ProjectRank   = Get-ProjectRank -Config $Config -ProjectPath $project
            SeverityRank   = $sev.Rank
            SeveritySource = $sev.Source
            UpdatedAt      = $updated
            IdleDays       = [int][Math]::Floor(($now - $updated).TotalDays)
        }
    }
    , @($rows | Sort-Object LaneRank, SourceRank, ProjectRank, SeverityRank, UpdatedAt)
}

# Keeps the open MRs out of an issue's `closed_by` answer (MRs that close the issue when merged).
function Select-OpenClosingMrs {
    param([AllowNull()][object[]]$MergeRequests)
    @(foreach ($m in @($MergeRequests)) {
            if ($null -eq $m -or $m['state'] -cne 'opened') { continue }
            [pscustomobject]@{ Iid = [int]$m['iid']; WebUrl = [string]$m['web_url']; Draft = [bool]$m['draft'] }
        })
}

# The open MRs in one `closed_by` response body. Always an array: the answer for an issue that no MR
# closes is `[]`, which parses to nothing, and `$null.Count` throws in strict mode.
function ConvertFrom-ClosedByJson {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Json)
    $parsed = $Json | ConvertFrom-Json -AsHashtable
    , @(Select-OpenClosingMrs -MergeRequests @($parsed | ForEach-Object { $_ }))
}

# Which of these work items already have an open MR that closes them (the work is waiting for review
# or merge, not for me to start). One read per item (`issues/:iid/closed_by`), run in parallel because
# this is on the session start path. Read-only. Returns:
#   Map     reference -> open MRs (Iid, WebUrl, Draft); only items that have at least one
#   Errors  references whose MR could not be read; they are treated as having no MR
function Get-WorkItemOpenMrs {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [AllowEmptyCollection()][object[]]$Items = @()
    )
    $map = @{}
    $errors = [System.Collections.Generic.List[string]]::new()
    if (@($Items).Count -eq 0) { return [pscustomobject]@{ Map = $map; Errors = @() } }
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $gitlabHost = $Config.gitlabHost
    $rows = @($Items | ForEach-Object Reference) | ForEach-Object -ThrottleLimit 6 -Parallel {
        $ref = $_
        $project, $iid = $ref.Split('#')
        $out = & glab api --hostname $using:gitlabHost "projects/$([uri]::EscapeDataString($project))/issues/$iid/closed_by" 2>&1
        [pscustomobject]@{
            Reference = $ref
            Ok        = ($LASTEXITCODE -eq 0)
            Json      = (($out | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n")
        }
    }
    foreach ($r in $rows) {
        if (-not $r.Ok) { $errors.Add($r.Reference); continue }
        try {
            $open = ConvertFrom-ClosedByJson -Json $r.Json
            if ($open.Count) { $map[$r.Reference] = $open }
        }
        catch { $errors.Add($r.Reference) }
    }
    [pscustomobject]@{ Map = $map; Errors = $errors.ToArray() }
}

# --- Jira issues assigned to me (read-only) ---------------------------------------------------------
# Jira Server / Data Center REST API v2 with a personal access token. The token lives only in the
# user environment variable named in `jiraTokenEnvVar`; it is never printed or written to a file.

$script:DefaultJiraJql = 'assignee = currentUser() AND resolution = Unresolved ORDER BY priority DESC, updated ASC'

# The issues in one `/rest/api/2/search` response body, in the order Jira returned them.
function ConvertFrom-JiraSearchJson {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory)][string]$JiraHost,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
    )
    $parsed = $Json | ConvertFrom-Json -AsHashtable
    if ($parsed -isnot [hashtable] -or -not $parsed.ContainsKey('issues')) {
        throw 'The Jira search answer has no "issues" list.'
    }
    $issues = @(foreach ($i in @($parsed['issues'])) {
            if ($null -eq $i) { continue }
            $f = $i['fields']
            $name = { param($v) if ($v -is [hashtable] -and $v['name']) { [string]$v['name'] } else { '-' } }
            # Jira writes the offset as +0800; DateTimeOffset wants +08:00.
            $updated = [DateTimeOffset]::Parse(("$($f['updated'])" -replace '([+-]\d{2})(\d{2})$', '$1:$2'),
                [Globalization.CultureInfo]::InvariantCulture)
            [pscustomobject]@{
                Key      = [string]$i['key']
                Title    = [string]$f['summary']
                Status   = & $name $f['status']
                Priority = & $name $f['priority']
                DueDate  = if ($f['duedate']) { [string]$f['duedate'] } else { $null }
                IdleDays = [int][Math]::Floor(($Now - $updated).TotalDays)
                WebUrl   = "https://$JiraHost/browse/$($i['key'])"
            }
        })
    $total = if ($parsed.ContainsKey('total')) { [int]$parsed['total'] } else { $issues.Count }
    [pscustomobject]@{ Issues = $issues; Total = $total }
}

# Unresolved Jira issues whose assignee is the token's user. Never throws:
#   Configured  $false when `jiraHost` is not set (the caller shows nothing)
#   Issues      Key, Title, Status, Priority, DueDate, IdleDays, WebUrl
#   Total       how many issues match; more than Issues.Count when the list was cut at 100
#   Error       why the list could not be read ($null when it was read)
function Get-JiraAssignedIssues {
    param([Parameter(Mandatory)][hashtable]$Config)
    $jiraHost = if ($Config.ContainsKey('jiraHost')) { "$($Config['jiraHost'])" } else { '' }
    $result = [ordered]@{ Configured = [bool]$jiraHost; Host = $jiraHost; Issues = @(); Total = 0; Error = $null }
    if (-not $jiraHost) { return [pscustomobject]$result }

    $envVar = if ($Config.ContainsKey('jiraTokenEnvVar')) { "$($Config['jiraTokenEnvVar'])" } else { '' }
    if (-not $envVar) {
        $result.Error = 'jiraTokenEnvVar is not set in config/work-items.json.'
        return [pscustomobject]$result
    }
    $token = [Environment]::GetEnvironmentVariable($envVar)
    if (-not $token) { $token = [Environment]::GetEnvironmentVariable($envVar, 'User') }
    if (-not $token) {
        $result.Error = "Environment variable $envVar is not set (a Jira personal access token)."
        return [pscustomobject]$result
    }
    $jql = if ($Config.ContainsKey('jiraJql') -and $Config['jiraJql']) { "$($Config['jiraJql'])" } else { $script:DefaultJiraJql }
    $uri = "https://$jiraHost/rest/api/2/search?jql=$([uri]::EscapeDataString($jql))" +
        '&fields=summary,status,priority,updated,duedate&maxResults=100'
    try {
        $response = Invoke-WebRequest -Uri $uri -Method Get -TimeoutSec 20 -UseBasicParsing `
            -Headers @{ Authorization = "Bearer $token"; Accept = 'application/json' }
        $body = [Text.Encoding]::UTF8.GetString($response.RawContentStream.ToArray())
        $parsed = ConvertFrom-JiraSearchJson -Json $body -JiraHost $jiraHost
        $result.Issues = @($parsed.Issues)
        $result.Total = $parsed.Total
    }
    catch {
        # The message of a failed request carries the status, never the request headers.
        $result.Error = "Reading Jira ($jiraHost) failed: $($_.Exception.Message)"
    }
    [pscustomobject]$result
}

# The Jira keys an issue description links to, with the rule the SupportDesk CI `jira-link-check`
# job uses: only a Markdown link `[text](https://<jiraHost>/browse/<KEY>)` counts, the key is taken
# from the URL (not the link text), and plain-text keys or links to another host are ignored.
# Keys come back in order of appearance, without duplicates.
function Get-JiraKeysFromDescription {
    param([AllowNull()][AllowEmptyString()][string]$Description, [AllowNull()][AllowEmptyString()][string]$JiraHost)
    if (-not $Description -or -not $JiraHost) { return @() }
    $pattern = '\[[^\]]*\]\(https://' + [regex]::Escape($JiraHost) + '/browse/([A-Za-z][A-Za-z0-9_]*-\d+)\)'
    $keys = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($Description, $pattern)) {
        $k = $m.Groups[1].Value.ToUpperInvariant()
        if (-not $keys.Contains($k)) { $keys.Add($k) }
    }
    $keys.ToArray()
}

# The GitLab work item opened for a Jira issue: the first one whose description links the key
# (`JiraKeys`, see Get-JiraKeysFromDescription), the same mapping CI uses to notify Jira.
function Find-WorkItemForJiraKey {
    param([Parameter(Mandatory)][string]$Key, [AllowEmptyCollection()][object[]]$Items = @())
    foreach ($w in @($Items)) {
        if (@($w.JiraKeys) -contains $Key) { return $w.Reference }
    }
    $null
}

Export-ModuleMember -Function Get-WorkItemConfig, Invoke-GitLabApi, Get-AssignedWorkItems, Get-SortedWorkItems,
    Get-WorkItemLane,
    Get-WorkItemOpenMrs, Select-OpenClosingMrs, ConvertFrom-ClosedByJson,
    ConvertFrom-JiraSearchJson, Get-JiraAssignedIssues, Get-JiraKeysFromDescription, Find-WorkItemForJiraKey

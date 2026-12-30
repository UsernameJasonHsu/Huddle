# Autopilot (SPEC §3.14): the checks that decide whether a work item may pass G1 or be delivered
# without asking me. Every check is a script rule; when any check fails, the caller raises the usual
# decision and notifies me instead. Read-only: nothing here changes a work item, a repo or GitLab.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1')
Import-Module (Join-Path $PSScriptRoot 'Council.psm1')

$script:ConfigKeys = @('enabled', 'projects', 'councilProjects', 'jiraProjects', 'maxIssuesPerPass', 'maxDeliveriesPerPass')
$script:Defaults = @{ maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }

# config/autopilot.json is edited by hand only. No file means autopilot is off. A file that is there
# but malformed throws instead of falling back to "off", so a typo is noticed.
function Get-AutopilotConfig {
    param([string]$Path = (Join-Path $script:RepoRoot 'config/autopilot.json'))
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ enabled = $false; projects = @(); councilProjects = @(); jiraProjects = @{}; maxIssuesPerPass = $script:Defaults.maxIssuesPerPass; maxDeliveriesPerPass = $script:Defaults.maxDeliveriesPerPass }
    }
    try { $c = Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable }
    catch { throw "autopilot config '$Path' is not valid JSON: $($_.Exception.Message)" }
    if ($c -isnot [hashtable]) { throw "autopilot config '$Path' must be a JSON object." }
    foreach ($key in $c.Keys) {
        if ($key -cnotin $script:ConfigKeys) { throw "autopilot config: unknown key '$key' (allowed: $($script:ConfigKeys -join ', '))." }
    }
    if (-not $c.ContainsKey('enabled') -or $c['enabled'] -isnot [bool]) { throw "autopilot config: 'enabled' must be true or false." }
    $projects = $c['projects']
    if ($null -eq $projects -or $projects -is [string] -or $projects -isnot [Collections.IEnumerable]) {
        throw "autopilot config: 'projects' must be a list of project paths."
    }
    $projects = @($projects)
    foreach ($p in $projects) {
        if ($p -isnot [string] -or [string]::IsNullOrWhiteSpace($p)) { throw "autopilot config: every entry of 'projects' must be a non-empty string." }
    }
    $council = @()
    if ($c.ContainsKey('councilProjects')) {
        $council = $c['councilProjects']
        if ($null -eq $council -or $council -is [string] -or $council -isnot [Collections.IEnumerable]) {
            throw "autopilot config: 'councilProjects' must be a list of project paths."
        }
        $council = @($council)
        foreach ($p in $council) {
            if ($p -isnot [string] -or [string]::IsNullOrWhiteSpace($p)) { throw "autopilot config: every entry of 'councilProjects' must be a non-empty string." }
        }
    }
    $map = @{}
    if ($c.ContainsKey('jiraProjects')) {
        if ($c['jiraProjects'] -isnot [hashtable]) { throw "autopilot config: 'jiraProjects' must be an object of Jira project key -> GitLab project path." }
        foreach ($k in $c['jiraProjects'].Keys) {
            $v = $c['jiraProjects'][$k]
            if ($k -cnotmatch '^[A-Z][A-Z0-9]+$') { throw "autopilot config: jiraProjects key '$k' is not a Jira project key (upper-case letters and digits)." }
            if ($v -isnot [string] -or $v -notmatch '^[^/\s]+(/[^/\s]+)+$') { throw "autopilot config: jiraProjects['$k'] must be a GitLab project path (got '$v')." }
            $map[$k] = $v
        }
    }
    $out = [ordered]@{ enabled = $c['enabled']; projects = [string[]]$projects; councilProjects = [string[]]$council; jiraProjects = $map }
    foreach ($key in 'maxIssuesPerPass', 'maxDeliveriesPerPass') {
        if (-not $c.ContainsKey($key)) { $out[$key] = $script:Defaults[$key]; continue }
        $v = $c[$key]
        if (($v -isnot [long] -and $v -isnot [int]) -or $v -lt 1) { throw "autopilot config: '$key' must be a positive integer (got '$v')." }
        $out[$key] = [int]$v
    }
    [pscustomobject]$out
}

function Test-AutopilotProject {
    param([Parameter(Mandatory)]$Autopilot, [Parameter(Mandatory)][string]$ProjectPath)
    if (-not $Autopilot.enabled) { return $false }
    foreach ($p in @($Autopilot.projects)) { if ($ProjectPath -like $p) { return $true } }
    $false
}

# The council gate (SPEC §3.14): for a project in `councilProjects`, autopilot starts on a work item
# only when the council's scout left a note with verdict `take`. Returns { required, pass, reason }.
# -RequireCurrent (the inbox, before the item is registered): the note must also be about the issue
# as it is now. Without a gate for the project: required false, pass true.
function Test-AutopilotCouncil {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)]$Autopilot,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][int]$Iid,
        [switch]$RequireCurrent
    )
    $patterns = @(if ($Autopilot.PSObject.Properties['councilProjects']) { $Autopilot.councilProjects })
    $required = [bool]@($patterns | Where-Object { $_ -and $ProjectPath -like $_ }).Count
    if (-not $required) { return [pscustomobject]@{ required = $false; pass = $true; reason = 'no council gate for this project' } }
    $v = Get-CouncilVerdict -OfficeRoot $OfficeRoot -ProjectPath $ProjectPath -Iid $Iid
    if (-not $v) { return [pscustomobject]@{ required = $true; pass = $false; reason = 'the council has not discussed it yet' } }
    if ($v.verdict -cne 'take') { return [pscustomobject]@{ required = $true; pass = $false; reason = "the council's verdict is '$($v.verdict)'" } }
    if ($RequireCurrent -and -not $v.current) { return [pscustomobject]@{ required = $true; pass = $false; reason = 'the issue changed after the council''s note, or is no longer in office/assigned.json' } }
    [pscustomobject]@{ required = $true; pass = $true; reason = "the council's verdict is 'take' ($($v.at))" }
}

function New-Check([string]$Name, [bool]$Ok, [string]$Detail) {
    [pscustomobject]@{ name = $Name; ok = $Ok; detail = $Detail }
}

function New-Result([object[]]$Checks) {
    [pscustomobject]@{ pass = -not @($Checks | Where-Object { -not $_.ok }).Count; checks = $Checks }
}

function Get-CommonChecks($Item, $Autopilot, [string]$State) {
    New-Check 'autopilot-enabled' ([bool]$Autopilot.enabled) $(if ($Autopilot.enabled) { 'on' } else { 'config/autopilot.json is missing or enabled is false' })
    $listed = Test-AutopilotProject -Autopilot $Autopilot -ProjectPath $Item.project
    New-Check 'project-listed' $listed $(if ($listed) { $Item.project } else { "$($Item.project) is not in config/autopilot.json projects" })
    New-Check 'state' ($Item.state -ceq $State) "$($Item.state) (needs $State)"
}

# Lines of one '## ' section (or '### ' subsection with -Level 3), up to the next heading of the same
# or a higher level.
function Get-PlanSectionLines([string]$Path, [string]$Heading, [int]$Level = 2) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $in = $false
    @(foreach ($line in Get-Content -Encoding utf8 -LiteralPath $Path) {
        if ($line -match '^(#{1,6})\s+(.+?)\s*$') {
            $depth = $Matches[1].Length
            if ($in -and $depth -le $Level) { $in = $false }
            if ($depth -eq $Level -and $Matches[2] -ceq $Heading) { $in = $true }
            continue
        }
        if ($in) { $line }
    })
}

# A planned-files line that deletes the file itself: the description right after the path starts with
# the deletion word, and the word stands alone or names the file ("刪除（不再使用）", "移除整個檔案",
# ": deleted"), or the path is followed by "（刪除）". "移除 `window.open`", "移除範圍檢查" or a deletion
# word later in the description remove code, not the file.
$script:FileDeletion = '`[^`]+`\s*(（|\()\s*(刪除|刪掉|移除|delete[sd]?|remove[sd]?)\s*(）|\))|`[^`]+`\s*[：:—–-]\s*\**\s*(刪除|刪掉|移除)(整個|這個|此)?(檔案|檔)?\**\s*([，,。.（(；;、]|$)|`[^`]+`\s*[：:—–-]\s*\**\s*(delete[sd]?|remove[sd]?)\b\**\s*(this file|the file|file)?\s*([,.;(]|$)'

# SPEC §3.14 G1 row: stop for a project that still needs settings, a plan that deletes files, or an
# external-system assumption marked as speculation.
function Test-AutopilotG1 {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$Autopilot
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $planPath = Join-Path $OfficeRoot 'work' $Id 'plan.md'
    $checks = [Collections.Generic.List[object]]::new()
    foreach ($c in Get-CommonChecks $item $Autopilot 'PLANNED') { $checks.Add($c) }

    $p = Resolve-OfficeProject -Config $Config -ProjectPath $item.project
    $checks.Add((New-Check 'project-registered' $p.Registered $(if ($p.Registered) { $p.Project.match } else { 'not in config/office.json: the project settings need my approval' })))

    $missing = @(Test-OfficePlan -Path $planPath)
    if ($Config.ContainsKey('reviewBaselinePath') -and (Test-Path -LiteralPath $planPath) -and
        -not @(Get-Content -Encoding utf8 -LiteralPath $planPath | Where-Object { $_ -match '^##\s+審查基準\s*$' }).Count) {
        $missing += '審查基準'
    }
    $checks.Add((New-Check 'plan-complete' (-not $missing.Count) $(if ($missing.Count) { "plan.md is missing: $($missing -join ', ')" } else { 'all sections present' })))

    $deleting = @(Get-PlanSectionLines $planPath '預計修改的檔案' | Where-Object { $_ -match $script:FileDeletion })
    $checks.Add((New-Check 'plan-no-deletion' (-not $deleting.Count) $(
        if ($deleting.Count) { "planned files with a deletion: $(@($deleting | ForEach-Object { $_.Trim() }) -join ' | ')" } else { 'no deletion in 預計修改的檔案' })))

    $guesses = @(Get-PlanSectionLines $planPath '對外部系統的假設' 3 | Where-Object { $_ -match '推測' })
    $checks.Add((New-Check 'plan-no-speculation' (-not $guesses.Count) $(
        if ($guesses.Count) { "$($guesses.Count) external-system assumption(s) marked 推測" } else { 'no speculative external-system assumption' })))

    New-Result $checks
}

function Invoke-AutopilotGit([string]$Repo) {
    $out = & git -C $Repo @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed in '$Repo': $($out -join ' ')" }
    @($out | ForEach-Object { "$_" })
}

$script:TestFilePattern = '(^|/)(tests?|__tests__|spec)/|\.(test|spec)\.[cm]?[jt]sx?$|(^|/)test_[^/]+\.py$|_test\.py$|\.Tests\.ps1$'
# An added line that skips, focuses or expects a test to fail.
$script:SkipPattern = '\b(it|test|describe|context)\.(skip|only|todo)\b|\bx(it|test|describe)\s*\(|\bf(it|describe)\s*\(|@pytest\.mark\.(skip|skipif|xfail)\b|\bpytest\.(skip|xfail)\s*\(|@unittest\.(skip|skipIf|skipUnless|expectedFailure)\b|\s-Skip(\s|:|$)|Set-ItResult\s+-(Skipped|Pending|Inconclusive)'
# A line that defines a test case; when the build removes one, the same definition must come back.
$script:TestDefPattern = '^\s*(it|test|describe|context)\s*\(|^\s*(async\s+)?def\s+test_\w*|^\s*(It|Describe|Context)\s+[''"]'

# Test files whose changes skip, focus or remove a test case (SPEC §3.14: deleting or disabling a test
# is never delivered without me). Compares diffBase..head only (Get-OfficeDiffBase); uncommitted changes are not built.
function Get-AutopilotTestRemovals([string]$Worktree, [string]$Base, [string]$Head) {
    $files = @(Invoke-AutopilotGit $Worktree diff --name-only --no-renames "$Base..$Head") | Where-Object { $_ -match $script:TestFilePattern }
    @(foreach ($file in $files) {
        $diff = Invoke-AutopilotGit $Worktree diff --no-renames -U0 "$Base..$Head" -- $file
        $added = @($diff | Where-Object { $_ -match '^\+' -and $_ -notmatch '^\+\+\+ ' } | ForEach-Object { $_.Substring(1) })
        $removed = @($diff | Where-Object { $_ -match '^-' -and $_ -notmatch '^--- ' } | ForEach-Object { $_.Substring(1) })
        $why = [Collections.Generic.List[string]]::new()
        foreach ($l in $added) { if ($l -match $script:SkipPattern) { $why.Add("skips or focuses: $($l.Trim())") } }
        $addedDefs = @($added | Where-Object { $_ -match $script:TestDefPattern } | ForEach-Object { ($_ -replace '\s+', ' ').Trim() })
        foreach ($l in $removed) {
            if ($l -notmatch $script:TestDefPattern) { continue }
            $sig = (($l -replace '\s+', ' ').Trim() -replace '(\(\s*[''"][^''"]*[''"]).*$', '$1')
            $kept = @($addedDefs | Where-Object { $_.StartsWith($sig, [StringComparison]::Ordinal) -and $_ -notmatch '^\s*(//|#)' })
            if (-not $kept.Count) { $why.Add("removes: $($l.Trim())") }
        }
        if ($why.Count) { [pscustomobject]@{ file = $file; reasons = @($why) } }
    })
}

# status.json manualTest (written by loop-complete.ps1 from the Tester's report, T28) for this head:
# none, or required and verified by my G2 manual-test ruling for the same head.
function Test-AutopilotManualTest($Item, [string]$Head) {
    $m = $Item['manualTest']
    if (-not $m) { return New-Check 'manual-test' $false 'no manualTest record from the Tester' }
    if ($m['head'] -cne $Head) { return New-Check 'manual-test' $false "the manualTest record is for $($m['head']), not $Head" }
    if ($m['value'] -ceq 'none') { return New-Check 'manual-test' $true "not needed: $($m['reason'])" }
    $v = $m['verified']
    if ($v -and $v['head'] -ceq $Head) { return New-Check 'manual-test' $true "required and passed (G2 #$($v['decision']))" }
    New-Check 'manual-test' $false "required: $($m['reason'])"
}
function Test-AutopilotFullTests([string]$WorkDir, [string]$Head) {
    $path = Join-Path $WorkDir 'test-runs' "$($Head.Substring(0, 8))-full.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return New-Check 'full-tests' $false "no full test record for $($Head.Substring(0, 8))" }
    try { $r = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable }
    catch { return New-Check 'full-tests' $false "unreadable full test record: $($_.Exception.Message)" }
    if ($r['head'] -cne $Head) { return New-Check 'full-tests' $false "the full test record is for $($r['head']), not $Head" }
    $parts = @($r['parts'] | Where-Object { $_ })
    if (-not $parts.Count) { return New-Check 'full-tests' $false 'the full test record has no parts' }
    $baseline = @(if ($r['vsBaseline'] -and $r['vsBaseline']['failedParts']) { $r['vsBaseline']['failedParts'] })
    $problems = @(foreach ($part in $parts) {
        switch ($part['status']) {
            'passed' { }
            'skipped' { }
            'failed' {
                $b = $baseline | Where-Object { $_['name'] -ceq $part['name'] } | Select-Object -First 1
                if (-not $b) { "$($part['name']) failed and no baseline compares it" }
                elseif (-not $b['comparable']) { "$($part['name']) failed and cannot be compared with the baseline" }
                elseif (@($b['newFailures']).Count) { "$($part['name']) has new failures: $(@($b['newFailures']) -join '; ')" }
            }
            default { "$($part['name']) is $($part['status'])" }
        }
    })
    if ($problems.Count) { return New-Check 'full-tests' $false ($problems -join ' | ') }
    New-Check 'full-tests' $true "$($parts.Count) part(s): passed, skipped, or failing at the base too"
}

# SPEC §3.14 delivery row. -JiraLinks: the Jira keys the issue description links, as deliver-prep reads
# them; only used when the work item came from Jira (status.json source.jiraKey).
function Test-AutopilotDelivery {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$Autopilot,
        [AllowEmptyCollection()][string[]]$JiraLinks = @()
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $workDir = Join-Path $OfficeRoot 'work' $Id
    $checks = [Collections.Generic.List[object]]::new()
    foreach ($c in Get-CommonChecks $item $Autopilot 'READY') { $checks.Add($c) }

    $build = $item['build']
    if (-not $build -or -not $build['head'] -or -not $build['baseCommit'] -or -not $build['worktree']) {
        $checks.Add((New-Check 'build' $false 'status.json has no committed build record'))
        return New-Result $checks
    }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $item.project
    $baseBranch = if ($p.Registered) { $p.Project.baseBranch } else { $null }
    $branchOk = $baseBranch -and $build['branch'] -and $build['branch'] -cne $baseBranch
    $checks.Add((New-Check 'branch-not-base' $branchOk "branch '$($build['branch'])', base branch '$baseBranch'"))

    # The item's own change only: what a merge of the base branch brought in is not its doing.
    $diffBase = Get-OfficeDiffBase -Worktree $build['worktree'] -BaseCommit $build['baseCommit'] -BaseBranch $baseBranch -Head $build['head']
    $range = "$diffBase..$($build['head'])"
    try {
        $deleted = @(Invoke-AutopilotGit $build['worktree'] diff --name-only --no-renames --diff-filter=D $range)
        $checks.Add((New-Check 'no-deleted-files' (-not $deleted.Count) $(if ($deleted.Count) { "deleted: $($deleted -join ', ')" } else { 'no file deleted' })))
        $removals = @(Get-AutopilotTestRemovals $build['worktree'] $diffBase $build['head'])
        $checks.Add((New-Check 'no-test-removal' (-not $removals.Count) $(
            if ($removals.Count) { @($removals | ForEach-Object { "$($_.file): $($_.reasons -join '; ')" }) -join ' | ' } else { 'no test removed, skipped or focused' })))
    }
    catch {
        $checks.Add((New-Check 'no-deleted-files' $false "could not read the diff: $($_.Exception.Message)"))
        $checks.Add((New-Check 'no-test-removal' $false 'could not read the diff'))
    }

    $checks.Add((Test-AutopilotManualTest $item $build['head']))
    $hold = $item['autopilotHold']
    $held = $hold -and $hold['head'] -ceq $build['head']
    $checks.Add((New-Check 'not-held' (-not $held) $(if ($held) { "G2 #$($hold['decision']): do not deliver this build ($($hold['note']))" } else { 'no hold on this build' })))

    $checks.Add((Test-AutopilotFullTests $workDir $build['head']))

    $jiraKey = if ($item['source'] -and $item['source']['jiraKey']) { [string]$item['source']['jiraKey'] } else { $null }
    if (-not $jiraKey) { $checks.Add((New-Check 'jira-link' $true 'not from Jira')) }
    else {
        $linked = @($JiraLinks) -ccontains $jiraKey
        $checks.Add((New-Check 'jira-link' $linked $(if ($linked) { "issue links $jiraKey" } else { "issue description does not link $jiraKey" })))
    }
    New-Result $checks
}

# --- Jira -> GitLab issue without asking (SPEC §3.14, T29) ----------------------------------------

$script:JiraKeyPattern = '^[A-Z][A-Z0-9]+-\d+$'
$script:AiLine = '> 🤖 AI 起草'
$script:TitleMax = 70
$script:RateWindowMinutes = 10

# office/jira/<KEY>/issue-draft.md: front matter (project, title, labels) and the description.
function Read-AutopilotIssueDraft([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $text = [string](Get-Content -Raw -Encoding utf8 -LiteralPath $Path)
    $m = [regex]::Match($text, '(?s)\A---[ \t]*\r?\n(?<fm>.*?)\r?\n---[ \t]*(\r?\n|\z)(?<body>.*)\z')
    if (-not $m.Success) { return [pscustomobject]@{ valid = $false; reason = 'issue-draft.md has no front matter' } }
    $fm = @{}
    foreach ($line in $m.Groups['fm'].Value -split '\r?\n') {
        if ($line -match '^\s*(project|title|labels)\s*:\s*(.*?)\s*$') { $fm[$Matches[1]] = $Matches[2] }
    }
    foreach ($k in 'project', 'title', 'labels') {
        if (-not $fm[$k]) { return [pscustomobject]@{ valid = $false; reason = "issue-draft.md front matter has no $k" } }
    }
    [pscustomobject]@{
        valid = $true; reason = $null; project = $fm.project; title = $fm.title
        labels = @($fm.labels -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        body = $m.Groups['body'].Value.Trim()
    }
}

function Get-AutopilotRecentIssues([string]$JiraDir, [datetime]$Now) {
    if (-not (Test-Path -LiteralPath $JiraDir)) { return 0 }
    $since = $Now.AddMinutes(-$script:RateWindowMinutes)
    @(Get-ChildItem -LiteralPath $JiraDir -Directory | ForEach-Object {
        $r = Join-Path $_.FullName 'result.json'
        if (-not (Test-Path -LiteralPath $r)) { return }
        try { $at = [datetimeoffset]::Parse((Get-Content -Raw -Encoding utf8 -LiteralPath $r | ConvertFrom-Json -DateKind String).createdAt) }
        catch { return }
        if ($at.LocalDateTime -gt $since -and $at.LocalDateTime -le $Now) { $_ }
    }).Count
}

# Opens the GitLab issue for one Jira issue from office/jira/<KEY>/issue-draft.md, assigned to me, when
# every check passes; otherwise opens nothing and says why (the caller stops and notifies me).
#   -Sync   { param($key) } -> jira-sync-check.ps1 -Key output: { ok, me: { id, username }, issue }
#           (issue is $null when the key is not an unresolved Jira issue assigned to me)
#   -Labels { param($project) } -> label names of the project
#   -Create { param($project, $body) } -> created issue { id, iid, web_url }; the only write
# Result: { ok, action: created | exists | refused | failed, key, reason, checks, issue }.
function Invoke-AutopilotIssue {
    param(
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)]$Autopilot,
        [Parameter(Mandatory)][string]$JiraHost,
        [Parameter(Mandatory)][scriptblock]$Sync,
        [Parameter(Mandatory)][scriptblock]$Labels,
        [Parameter(Mandatory)][scriptblock]$Create,
        [datetime]$Now = (Get-Date)
    )
    $out = [ordered]@{ ok = $false; action = 'refused'; key = $Key; reason = $null; checks = @(); issue = $null }
    $checks = [Collections.Generic.List[object]]::new()
    $keyOk = $Key -cmatch $script:JiraKeyPattern
    $checks.Add((New-Check 'key-format' $keyOk $(if ($keyOk) { $Key } else { "'$Key' is not a Jira key" })))
    if (-not $keyOk) { $out.reason = 'malformed key'; $out.checks = @($checks); return [pscustomobject]$out }

    $jiraDir = Join-Path $OfficeRoot 'jira'
    $dir = Join-Path $jiraDir $Key
    $resultPath = Join-Path $dir 'result.json'
    if (Test-Path -LiteralPath $resultPath) {
        $prev = Get-Content -Raw -Encoding utf8 -LiteralPath $resultPath | ConvertFrom-Json -AsHashtable -DateKind String
        $out.ok = $true; $out.action = 'exists'; $out.reason = "already opened: $($prev['project'])#$($prev['iid'])"
        $out.issue = [ordered]@{ reference = "$($prev['project'])#$($prev['iid'])"; iid = $prev['iid']; webUrl = $prev['webUrl'] }
        $out.checks = @($checks)
        return [pscustomobject]$out
    }

    $checks.Add((New-Check 'autopilot-enabled' ([bool]$Autopilot.enabled) $(if ($Autopilot.enabled) { 'on' } else { 'autopilot is off' })))
    $prefix = $Key -replace '-\d+$', ''
    $map = if ($Autopilot.PSObject.Properties['jiraProjects'] -and $Autopilot.jiraProjects) { $Autopilot.jiraProjects } else { @{} }
    $project = if ($map.ContainsKey($prefix)) { [string]$map[$prefix] } else { $null }
    $checks.Add((New-Check 'jira-project-mapped' ([bool]$project) $(if ($project) { "$prefix -> $project" } else { "$prefix is not in autopilot jiraProjects" })))
    $listed = $project -and (Test-AutopilotProject -Autopilot $Autopilot -ProjectPath $project)
    $checks.Add((New-Check 'project-listed' ([bool]$listed) $(if ($listed) { $project } else { "$project is not an autopilot project" })))

    $draft = Read-AutopilotIssueDraft (Join-Path $dir 'issue-draft.md')
    $draftOk = $draft -and $draft.valid
    $checks.Add((New-Check 'draft' $draftOk $(if (-not $draft) { 'office/jira/<KEY>/issue-draft.md does not exist' } elseif (-not $draft.valid) { $draft.reason } else { 'ok' })))
    if ($draftOk) {
        $checks.Add((New-Check 'draft-project' ($draft.project -ceq $project) "draft names $($draft.project), $prefix maps to $project"))
        $titleOk = $draft.title.StartsWith("[$Key]", [StringComparison]::Ordinal) -and $draft.title.Length -le $script:TitleMax
        $checks.Add((New-Check 'title' $titleOk "$($draft.title.Length) characters; must start with [$Key] and be at most $($script:TitleMax)"))
        $link = "[$Key](https://$JiraHost/browse/$Key)"
        $linked = $draft.body.Contains($link)
        $checks.Add((New-Check 'jira-link' $linked $(if ($linked) { $link } else { "the description lacks $link" })))
        $ai = @($draft.body -split '\r?\n' | Where-Object { $_.Trim() -ceq $script:AiLine }).Count -gt 0
        $checks.Add((New-Check 'ai-line' $ai $(if ($ai) { 'present' } else { "the description lacks the line '$($script:AiLine)'" })))
        $labelProblems = @()
        if ($draft.labels -cnotcontains 'jira') { $labelProblems += 'no jira label' }
        if ($project) {
            try {
                $known = @(& $Labels $project)
                $unknown = @($draft.labels | Where-Object { $known -cnotcontains $_ })
                if ($unknown.Count) { $labelProblems += "not in the project: $($unknown -join ', ')" }
            }
            catch { $labelProblems += "could not read labels: $($_.Exception.Message)" }
        }
        $checks.Add((New-Check 'labels' (-not $labelProblems.Count) $(if ($labelProblems.Count) { $labelProblems -join '; ' } else { $draft.labels -join ', ' })))
    }

    $row = $null; $me = $null
    try {
        $syncResult = & $Sync $Key
        if ($syncResult -and $syncResult['ok']) { $row = $syncResult['issue']; $me = $syncResult['me'] }
        $assigned = [bool]($row -and $me)
        $checks.Add((New-Check 'jira-assigned' $assigned $(if ($assigned) { 'unresolved and assigned to me' } elseif ($syncResult -and -not $syncResult['ok']) { "the Jira read failed: $($syncResult['error'])" } else { 'not an unresolved Jira issue assigned to me' })))
    }
    catch { $checks.Add((New-Check 'jira-assigned' $false "the Jira read failed: $($_.Exception.Message)")) }
    if ($row) {
        $linkedIssues = @($row['linked'] | Where-Object { $_ })
        $checks.Add((New-Check 'no-linked-issue' ($row['action'] -ceq 'create' -and -not $linkedIssues.Count) $(
            if ($linkedIssues.Count) { "already linked by $(@($linkedIssues | ForEach-Object { $_['reference'] }) -join ', ') (action $($row['action']))" } else { "action $($row['action'])" })))
        $mentions = @($row['mentions'] | Where-Object { $_ })
        $checks.Add((New-Check 'no-mentions' (-not $mentions.Count) $(
            if ($mentions.Count) { "possibly the same work: $(@($mentions | ForEach-Object { $_['reference'] }) -join ', ')" } else { 'no issue mentions the key' })))
    }

    $recent = Get-AutopilotRecentIssues $jiraDir $Now
    $limit = [int]$Autopilot.maxIssuesPerPass
    $checks.Add((New-Check 'rate-limit' ($recent -lt $limit) "$recent issue(s) opened in the last $($script:RateWindowMinutes) minutes (limit $limit)"))

    $out.checks = @($checks)
    $failed = @($checks | Where-Object { -not $_.ok })
    if ($failed.Count) {
        $out.reason = "refused: $(@($failed.name) -join ', ')"
        if ($Autopilot.enabled) { Write-AutopilotJiraStop -OfficeRoot $OfficeRoot -Key $Key -Failed $failed -Now $Now }
        return [pscustomobject]$out
    }

    $body = [ordered]@{ title = $draft.title; description = $draft.body; labels = ($draft.labels -join ','); assignee_id = $me['id'] }
    try { $created = & $Create $project $body }
    catch {
        $out.action = 'failed'; $out.reason = "create failed: $($_.Exception.Message)"
        return [pscustomobject]$out
    }
    $ts = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
    $record = [ordered]@{ key = $Key; project = $project; iid = $created['iid']; id = $created['id']; webUrl = $created['web_url']; createdAt = $ts }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText($resultPath, ($record | ConvertTo-Json), [Text.UTF8Encoding]::new($false))

    $item = Register-OfficeWorkItem -OfficeRoot $OfficeRoot -ProjectPath $project -Iid ([int]$created['iid']) -Title $draft.title -WebUrl $created['web_url'] -Now $Now
    Set-OfficeWorkItemSource -OfficeRoot $OfficeRoot -Id $item.id -JiraKey $Key -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $item.id -From 'office-manager' -To 'user' -Kind 'note' `
        -Body "Autopilot opened $project#$($created['iid']) for Jira $Key (assigned to me)." -Refs "../../jira/$Key/issue-draft.md" -Now $Now

    $out.ok = $true; $out.action = 'created'; $out.reason = "opened $project#$($created['iid'])"
    $out.issue = [ordered]@{ reference = "$project#$($created['iid'])"; iid = $created['iid']; webUrl = $created['web_url']; workItem = $item.id }
    [pscustomobject]$out
}
# --- Delivery without asking (SPEC §3.14, T30) ----------------------------------------------------

$script:IdPattern = '^[a-z0-9._-]+-\d+$'

function Get-AutopilotRecentDeliveries([string]$OfficeRoot, [datetime]$Now) {
    $work = Join-Path $OfficeRoot 'work'
    if (-not (Test-Path -LiteralPath $work)) { return 0 }
    $since = $Now.AddMinutes(-$script:RateWindowMinutes)
    @(Get-ChildItem -LiteralPath $work -Directory | ForEach-Object {
        $r = Join-Path $_.FullName 'auto-deliver.json'
        if (-not (Test-Path -LiteralPath $r)) { return }
        try { $at = [datetimeoffset]::Parse((Get-Content -Raw -Encoding utf8 -LiteralPath $r | ConvertFrom-Json -DateKind String).at) }
        catch { return }
        if ($at.LocalDateTime -gt $since -and $at.LocalDateTime -le $Now) { $_ }
    }).Count
}

function Set-AutopilotBlocked([string]$OfficeRoot, [string]$Id, [string]$Reason, [datetime]$Now) {
    $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BLOCKED' -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'blocked' -Body "Autopilot delivery stopped: $Reason" -Now $Now
}

# Pushes the READY build and opens its MR from mr-draft.md, when Test-AutopilotDelivery and the draft
# checks all pass. The push and the MR request are built here from status.json and mr-draft.md, not run
# from any saved command text.
#   -Read     { param($project, $iid, $branch) } -> { description: issue description, openMrs: open MRs from the branch }
#   -Push     { param($worktree, $branch) }       git push origin <branch> in the worktree; throws on failure
#   -CreateMr { param($project, $body) }          -> created MR { iid, web_url }; throws on failure
#   -Complete { param($id) }                      records the MR and moves READY -> DELIVERED (deliver-complete)
# Result: { ok, action: delivered | refused | blocked | opened-not-recorded, id, reason, checks, decision, mr }.
function Invoke-AutopilotDeliver {
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$Autopilot,
        [AllowNull()][AllowEmptyString()][string]$JiraHost,
        [Parameter(Mandatory)][scriptblock]$Read,
        [Parameter(Mandatory)][scriptblock]$Push,
        [Parameter(Mandatory)][scriptblock]$CreateMr,
        [Parameter(Mandatory)][scriptblock]$Complete,
        [datetime]$Now = (Get-Date)
    )
    $out = [ordered]@{ ok = $false; action = 'refused'; id = $Id; reason = $null; checks = @(); decision = $null; mr = $null }
    $idOk = $Id -cmatch $script:IdPattern
    if (-not $idOk) {
        $out.checks = @(New-Check 'id-format' $false "'$Id' is not a work item id")
        $out.reason = 'malformed id'
        return [pscustomobject]$out
    }
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $workDir = Join-Path $OfficeRoot 'work' $Id
    $build = $item['build']

    $readResult = $null; $readError = $null
    if ($build -and $build['branch']) {
        try { $readResult = & $Read $item.project ([int]$item.iid) $build['branch'] }
        catch { $readError = $_.Exception.Message }
    }
    $links = @(if ($readResult -and $JiraHost) { Get-JiraKeysFromDescription -Description ([string]$readResult['description']) -JiraHost $JiraHost })
    $delivery = Test-AutopilotDelivery -OfficeRoot $OfficeRoot -Id $Id -Config $Config -Autopilot $Autopilot -JiraLinks $links
    $checks = [Collections.Generic.List[object]]::new()
    $checks.Add((New-Check 'id-format' $true $Id))
    foreach ($c in $delivery.checks) { $checks.Add($c) }

    $draftPath = Join-Path $workDir 'mr-draft.md'
    $draft = $null
    if (Test-Path -LiteralPath $draftPath) {
        $text = [string](Get-Content -Raw -Encoding utf8 -LiteralPath $draftPath)
        if ($text -match '\A---') { try { $draft = ConvertFrom-OfficeMrDraft $text } catch { $draft = $null } }
    }
    $draftOk = [bool]($draft -and $draft.Title -and $draft.Title.Length -le 255 -and $draft.Title -notmatch '[\r\n]')
    $checks.Add((New-Check 'mr-draft' $draftOk $(if ($draftOk) { $draft.Title } elseif (Test-Path -LiteralPath $draftPath) { 'mr-draft.md has no usable front matter or title' } else { 'mr-draft.md does not exist (run the Builder in mr-draft mode)' })))
    $ctxPath = Join-Path $workDir 'delivery.json'
    $ctx = if (Test-Path -LiteralPath $ctxPath) { Get-Content -Raw -Encoding utf8 -LiteralPath $ctxPath | ConvertFrom-Json -AsHashtable -DateKind String } else { $null }
    $headOk = [bool]($ctx -and $build -and $ctx['head'] -ceq $build['head'])
    $checks.Add((New-Check 'mr-draft-head' $headOk $(if ($headOk) { 'written for the READY build' } else { 'delivery.json is missing or was written for another build (run deliver-prep.ps1 again)' })))
    if ($draftOk) {
        $known = @(if ($ctx) { $ctx['labels'] })
        $unknown = @($draft.Labels | Where-Object { $known -cnotcontains $_ })
        $checks.Add((New-Check 'mr-labels' (-not $unknown.Count) $(if ($unknown.Count) { "not in the project: $($unknown -join ', ')" } else { "$(@($draft.Labels) -join ', ')" })))
        $first = @($draft.Body -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
        $bodyProblems = @()
        if (-not $first.Count -or $first[0].Trim() -cne (Get-OfficeA1Line)) { $bodyProblems += 'does not start with the A1 line' }
        if ($draft.Body -cnotmatch "(?m)^Closes #$($item.iid)\b") { $bodyProblems += "has no 'Closes #$($item.iid)' line" }
        $checks.Add((New-Check 'mr-body' (-not $bodyProblems.Count) $(if ($bodyProblems.Count) { "the description $($bodyProblems -join ' and ')" } else { 'A1 line and Closes line present' })))
    }
    $openMrs = @(if ($readResult) { $readResult['openMrs'] | Where-Object { $_ } })
    $checks.Add((New-Check 'no-open-mr' ([bool]$readResult -and -not $openMrs.Count) $(
        if ($readError) { "could not read GitLab: $readError" }
        elseif ($openMrs.Count) { "the branch already has an open MR: $(@($openMrs | ForEach-Object { "!$($_['iid'])" }) -join ', ')" }
        else { 'no open MR from the branch' })))
    $recent = Get-AutopilotRecentDeliveries $OfficeRoot $Now
    $limit = [int]$Autopilot.maxDeliveriesPerPass
    $checks.Add((New-Check 'rate-limit' ($recent -lt $limit) "$recent delivery(ies) in the last $($script:RateWindowMinutes) minutes (limit $limit)"))

    $out.checks = @($checks)
    $failed = @($checks | Where-Object { -not $_.ok })
    if ($failed.Count) {
        $out.reason = "refused: $(@($failed.name) -join ', ')"
        # autopilot-stop.ps1 raises the decision from this record (same head only).
        [IO.File]::WriteAllText((Join-Path $workDir 'auto-deliver-refused.json'),
            ([ordered]@{ at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz'); head = $(if ($build) { $build['head'] } else { $null }); checks = @($checks) } | ConvertTo-Json -Depth 4),
            [Text.UTF8Encoding]::new($false))
        return [pscustomobject]$out
    }

    $ref = "$($item.project)#$($item.iid)"
    $out.decision = Add-OfficeAutopilotDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G3' -Kind 'autopilot-deliver' `
        -Question "G3: push $($build['branch']) and open the MR for ${ref}?" -Checks @($checks) -Now $Now

    try { & $Push $build['worktree'] $build['branch'] }
    catch {
        $out.action = 'blocked'; $out.reason = "git push failed, no MR opened: $($_.Exception.Message)"
        Set-AutopilotBlocked $OfficeRoot $Id $out.reason $Now
        return [pscustomobject]$out
    }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $item.project
    $body = [ordered]@{
        source_branch = $build['branch']; target_branch = $p.Project.baseBranch
        title = $draft.Title; description = $draft.Body; labels = (@($draft.Labels) -join ',')
    }
    try { $mr = & $CreateMr $item.project $body }
    catch {
        $out.action = 'blocked'; $out.reason = "the branch is pushed but the MR request failed: $($_.Exception.Message)"
        Set-AutopilotBlocked $OfficeRoot $Id $out.reason $Now
        return [pscustomobject]$out
    }
    $out.mr = [ordered]@{ iid = $mr['iid']; url = $mr['web_url'] }
    [IO.File]::WriteAllText((Join-Path $workDir 'auto-deliver.json'),
        ([ordered]@{ at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz'); mrIid = $mr['iid']; url = $mr['web_url']; decision = $out.decision } | ConvertTo-Json),
        [Text.UTF8Encoding]::new($false))
    try { $null = & $Complete $Id }
    catch {
        $out.action = 'opened-not-recorded'
        $out.reason = "MR !$($mr['iid']) is open but recording it failed: $($_.Exception.Message). Run scripts/deliver-complete.ps1 -Id $Id."
        return [pscustomobject]$out
    }
    $out.ok = $true; $out.action = 'delivered'; $out.reason = "MR !$($mr['iid']) opened"
    [pscustomobject]$out
}
# --- Jira stops (SPEC §3.14, T32) ----------------------------------------------------------------
# office/jira/<KEY>/stop.json: autopilot did not open the GitLab issue for this Jira issue and waits for
# me. { key, at, attempt, failed: [check names], details: [lines], resolution, resolvedAt }. A new stop
# after I chose retry counts as a new attempt, so it is notified again; the same stop repeated is not.

function Write-AutopilotJiraStop {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][ValidatePattern('^[A-Z][A-Z0-9]+-\d+$')][string]$Key,
        [Parameter(Mandatory)][object[]]$Failed,
        [datetime]$Now = (Get-Date)
    )
    $dir = Join-Path $OfficeRoot 'jira' $Key
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir 'stop.json'
    $attempt = 1
    if (Test-Path -LiteralPath $path) {
        $prev = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String
        $attempt = [int]$prev['attempt'] + $(if ($prev['resolution']) { 1 } else { 0 })
        if ($attempt -lt 1) { $attempt = 1 }
    }
    $record = [ordered]@{
        key = $Key; at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz'); attempt = $attempt
        failed = @($Failed.name); details = @($Failed | ForEach-Object { "$($_.name): $($_.detail)" })
        resolution = $null; resolvedAt = $null
    }
    [IO.File]::WriteAllText($path, ($record | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
}

# My ruling on a Jira stop: 1 retry (the next pass drafts again), 2 manual (I handle it with
# /jira-to-gitlab), 3 ignore (autopilot leaves this key alone). Nothing is deleted.
function Resolve-AutopilotJiraStop {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][ValidatePattern('^[A-Z][A-Z0-9]+-\d+$')][string]$Key,
        [Parameter(Mandatory)][ValidateRange(1, 3)][int]$Choice,
        [datetime]$Now = (Get-Date)
    )
    $path = Join-Path $OfficeRoot 'jira' $Key 'stop.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "$Key has no autopilot stop." }
    $stop = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String
    if ($stop['resolution']) { throw "The stop of $Key was already resolved ($($stop['resolution']))." }
    $stop['resolution'] = @('retry', 'manual', 'ignore')[$Choice - 1]
    $stop['resolvedAt'] = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
    [IO.File]::WriteAllText($path, ($stop | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
    [pscustomobject]@{ key = $Key; resolution = $stop['resolution'] }
}

# --- G1 without asking (SPEC §3.14, T32) ---------------------------------------------------------
# Approves the pending G1 through Invoke-OfficeG1Ruling (the same path as my own approval) when every
# Test-AutopilotG1 check passes. Otherwise the G1 stays pending for me and autopilot-g1.json records
# that autopilot already checked this decision. A taken build slot is not recorded: the next pass tries again.
function Invoke-AutopilotG1 {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)]$Autopilot,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $n = $item.pendingDecision
    $kind = $null
    if ($null -ne $n) {
        $kind = (Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $OfficeRoot 'work' $Id 'decisions' "$n.json") | ConvertFrom-Json).kind
    }
    if ($kind -cne 'g1') { throw "'$Id' has no pending G1 decision." }
    $r = Test-AutopilotG1 -OfficeRoot $OfficeRoot -Id $Id -Config $Config -Autopilot $Autopilot
    $out = [ordered]@{ ok = $true; action = 'stopped'; id = $Id; decision = [int]$n; state = $item.state; reason = $null; checks = $r.checks }
    if (-not $r.pass) {
        $out.reason = "G1 #${n}: $(@($r.checks | Where-Object { -not $_.ok } | ForEach-Object name) -join ', ')"
        [IO.File]::WriteAllText((Join-Path $OfficeRoot 'work' $Id 'autopilot-g1.json'),
            ([ordered]@{ decision = [int]$n; at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz'); checks = $r.checks } | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
        return [pscustomobject]$out
    }
    try {
        $g = Invoke-OfficeG1Ruling -OfficeRoot $OfficeRoot -Id $Id -DecisionId ([int]$n) -Choice 1 -Note 'autopilot: every check passed' -ConfigPath $ConfigPath -Now $Now
    }
    catch {
        $out.reason = $_.Exception.Message
        return [pscustomobject]$out
    }
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'note' `
        -Body ("Autopilot approved G1 #${n}; every check passed: " + (@($r.checks | ForEach-Object { $_.name }) -join ', ') + '.') -Refs "decisions/$n.md" -Now $Now
    $out.action = 'approved'; $out.state = $g.State
    [pscustomobject]$out
}

# --- What to do next (SPEC §3.14, T32) -----------------------------------------------------------
# Read-only. -JiraRows: jira-sync-check.ps1 issues ({ key, action }). Items of autopilot projects, in the
# order the pass works them: deliver (frees the build slot), build, g1-check, take, then stopped.
$script:NextOrder = @{ deliver = 0; build = 1; 'g1-check' = 2; take = 3; stopped = 4 }

function Get-AutopilotNext {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$Autopilot,
        [AllowEmptyCollection()][object[]]$JiraRows = @()
    )
    $out = [ordered]@{ enabled = [bool]$Autopilot.enabled; items = @(); jira = @() }
    if (-not $Autopilot.enabled) { return [pscustomobject]$out }

    $items = [Collections.Generic.List[object]]::new()
    $work = Join-Path $OfficeRoot 'work'
    if (Test-Path -LiteralPath $work) {
        foreach ($dir in Get-ChildItem -LiteralPath $work -Directory | Sort-Object Name) {
            if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'status.json'))) { continue }
            $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $dir.Name
            if ($s['abandonedAt'] -or $s.state -cin 'DELIVERED', 'PURGED') { continue }
            if (-not (Test-AutopilotProject -Autopilot $Autopilot -ProjectPath $s.project)) { continue }
            $next = $null; $reason = $null
            if ($null -ne $s.pendingDecision) {
                $n = [int]$s.pendingDecision
                $kind = (Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir.FullName 'decisions' "$n.json") | ConvertFrom-Json).kind
                $checked = Join-Path $dir.FullName 'autopilot-g1.json'
                $already = (Test-Path -LiteralPath $checked) -and ((Get-Content -Raw -LiteralPath $checked | ConvertFrom-Json).decision -eq $n)
                if ($kind -ceq 'g1' -and $s.state -ceq 'PLANNED' -and -not $already) { $next = 'g1-check'; $reason = "G1 #$n" }
                else { $next = 'stopped'; $reason = "decision #$n ($kind) is waiting for me$(if ($kind -ceq 'g1') { ': G1 checks failed' })" }
            }
            elseif ($s.state -cin 'BLOCKED', 'PARKED') { $next = 'stopped'; $reason = $s.state }
            elseif ($s.state -cin 'NEW', 'BRIEFED', 'PLANNED') {
                $gate = Test-AutopilotCouncil -OfficeRoot $OfficeRoot -Autopilot $Autopilot -ProjectPath $s.project -Iid $s.iid
                if ($gate.pass) { $next = 'take'; $reason = $s.state }
                else { $next = 'stopped'; $reason = "council gate: $($gate.reason); /huddle-take is mine" }
            }
            elseif ($s.state -cin 'BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW') { $next = 'build'; $reason = $s.state }
            elseif ($s.state -ceq 'READY') {
                $hold = $s['autopilotHold']
                if ($hold -and $s['build'] -and $hold['head'] -ceq $s['build']['head']) { $next = 'stopped'; $reason = "held by G2 #$($hold['decision'])" }
                else { $next = 'deliver'; $reason = 'READY' }
            }
            else { continue }
            $items.Add([pscustomobject]@{ id = $s.id; ref = "$($s.project)#$($s.iid)"; state = $s.state; next = $next; reason = $reason })
        }
    }
    $out.items = @($items | Sort-Object { $script:NextOrder[$_.next] }, id)

    $map = if ($Autopilot.PSObject.Properties['jiraProjects'] -and $Autopilot.jiraProjects) { $Autopilot.jiraProjects } else { @{} }
    $out.jira = @(foreach ($row in $JiraRows) {
        $key = [string]$row['key']
        if ($key -cnotmatch $script:JiraKeyPattern) { continue }
        $prefix = $key -replace '-\d+$', ''
        $project = if ($map.ContainsKey($prefix)) { [string]$map[$prefix] } else { $null }
        $dir = Join-Path $OfficeRoot 'jira' $key
        $stop = $null
        if (Test-Path -LiteralPath (Join-Path $dir 'stop.json')) { $stop = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir 'stop.json') | ConvertFrom-Json -AsHashtable -DateKind String }
        $next = 'skip'; $reason = $null
        if (-not $project -or -not (Test-AutopilotProject -Autopilot $Autopilot -ProjectPath $project)) { $reason = "$prefix is not an autopilot project" }
        elseif (Test-Path -LiteralPath (Join-Path $dir 'result.json')) { $reason = 'autopilot already opened its GitLab issue' }
        elseif ($stop -and -not $stop['resolution']) { $next = 'stopped'; $reason = "waiting for me: $(@($stop['failed']) -join ', ')" }
        elseif ($stop -and $stop['resolution'] -cne 'retry') { $reason = "I chose $($stop['resolution'])" }
        elseif ($row['action'] -ceq 'none') { $reason = 'a linked issue is assigned to me' }
        elseif ($row['action'] -ceq 'reassign') {
            if ($stop -and $stop['resolution'] -ceq 'retry') { $reason = 'I chose retry; reassigning is still mine to do' }
            else { $next = 'record-stop'; $reason = 'reassign: a linked issue is held by someone else' }
        }
        elseif ($row['action'] -ceq 'create') { $next = 'draft'; $reason = $(if ($stop) { 'retry after a stop' } else { 'no GitLab issue links it' }) }
        else { $reason = "unknown action $($row['action'])" }
        [pscustomobject]@{ key = $key; project = $project; next = $next; reason = $reason }
    })
    [pscustomobject]$out
}
# Raises the decision for a delivery autopilot refused (SPEC §3.14): a G2 manual-test when the manual test
# is the only failed check, otherwise a G2 autopilot-stop. Reads auto-deliver-refused.json for the READY head.
function Invoke-AutopilotStop {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $path = Join-Path $OfficeRoot 'work' $Id 'auto-deliver-refused.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "'$Id' has no refused autopilot delivery." }
    $rec = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json
    if (-not $item['build'] -or $rec.head -cne $item['build']['head']) { throw "The refused delivery of '$Id' was for another build; run auto-deliver.ps1 again." }
    $failed = @($rec.checks | Where-Object { -not $_.ok })
    if (-not $failed.Count) { throw "The refused delivery of '$Id' has no failed check." }
    if (@($failed.name) -join ',' -ceq 'manual-test' -and $item['manualTest'] -and $item['manualTest']['value'] -ceq 'required') {
        $n = Request-OfficeManualTestG2 -OfficeRoot $OfficeRoot -Id $Id -Now $Now
        return [pscustomobject]@{ id = $Id; decision = $n; kind = 'manual-test'; failed = @('manual-test') }
    }
    $n = Request-OfficeAutopilotStop -OfficeRoot $OfficeRoot -Id $Id -Checks @($rec.checks) -Now $Now
    [pscustomobject]@{ id = $Id; decision = $n; kind = 'autopilot-stop'; failed = @($failed.name) }
}
Export-ModuleMember -Function Invoke-AutopilotStop, Get-AutopilotConfig, Test-AutopilotProject, Test-AutopilotCouncil,Test-AutopilotG1, Test-AutopilotDelivery, Invoke-AutopilotIssue, Invoke-AutopilotDeliver,
    Write-AutopilotJiraStop, Resolve-AutopilotJiraStop, Invoke-AutopilotG1, Get-AutopilotNext, Get-AutopilotTestRemovals

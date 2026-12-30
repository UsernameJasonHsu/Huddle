# Maintenance fix (SPEC §3.17): what the weekly report found worth changing is changed by the council's
# developer (team-builder) in a worktree of its own, and this module decides whether that change may be
# pushed and opened as a merge request without asking me. Every rule is a script check; when one does
# not pass, nothing is pushed and the branch stays local for me to look at.
#
# One run per project at a time, recorded in office/maintenance/<slug>/fix.json:
#   { project, date, branch, worktree, base, baseBranch, status, at, reason, checks, head, mr }
#   status: working (worktree made, the developer may commit) -> delivered | refused | nothing
# Only projects in config/maintain.json (hand-edited only) are ever fixed.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1')
Import-Module (Join-Path $PSScriptRoot 'TestRuns.psm1')
Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1')

$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:ConfigKeys = @('fixProjects', 'fixKinds', 'maxCandidates', 'maxFiles')
$script:Kinds = @('docs', 'tests', 'unreferenced-code')
$script:Defaults = @{ maxCandidates = 3; maxFiles = 30 }
$script:BranchPattern = '^huddle/maintain-\d{4}-\d{2}-\d{2}$'
$script:TestFilePattern = '(^|/)(tests?|__tests__|spec)/|\.(test|spec)\.[cm]?[jt]sx?$|(^|/)test_[^/]+\.py$|_test\.py$|\.Tests\.ps1$'
# Never changed by a maintenance fix, whatever its kind: what the pipeline, the containers, the
# environment and the dependencies are made of.
$script:ProtectedPattern = '(^|/)(\.gitlab-ci\.yml|\.gitlab/|\.github/|docker-compose[^/]*\.ya?ml|Dockerfile[^/]*|\.env[^/]*|package\.json|package-lock\.json|yarn\.lock|pnpm-lock\.yaml|requirements[^/]*\.txt|pyproject\.toml|poetry\.lock|Pipfile(\.lock)?)$|(^|/)\.gitlab/|(^|/)\.github/'

function New-Check([string]$Name, [bool]$Ok, [string]$Detail) {
    [pscustomobject]@{ name = $Name; ok = $Ok; detail = $Detail }
}

function Invoke-FixGit([string]$Repo, [string[]]$GitArgs) {
    $out = & git -C $Repo -c core.quotepath=off @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed in '$Repo': $($out -join ' ')" }
    # One line comes back as a string, not an array: callers that index wrap the call in @().
    @($out | ForEach-Object { "$_" })
}

function Get-FixSlug([string]$ProjectPath) { (Get-OfficeWorkItemId -ProjectPath $ProjectPath -Iid 1) -replace '-1$', '' }

# config/maintain.json is edited by hand only. No file: no project is fixed.
function Get-MaintainFixConfig {
    param([string]$Path = (Join-Path $script:RepoRoot 'config/maintain.json'))
    $out = [ordered]@{ fixProjects = @(); fixKinds = @($script:Kinds); maxCandidates = $script:Defaults.maxCandidates; maxFiles = $script:Defaults.maxFiles }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return [pscustomobject]$out }
    $c = Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable
    if ($c -isnot [Collections.IDictionary]) { throw "maintain config: '$Path' is not a JSON object." }
    foreach ($k in $c.Keys) { if ($script:ConfigKeys -cnotcontains $k) { throw "maintain config: unknown key '$k'." } }
    foreach ($k in 'fixProjects', 'fixKinds') {
        if (-not $c.Contains($k)) { continue }
        foreach ($v in @($c[$k])) { if ($v -isnot [string] -or -not $v) { throw "maintain config: $k must be a list of strings." } }
        $out[$k] = @($c[$k])
    }
    foreach ($v in $out.fixProjects) { if ($v -notmatch '^[\w.-]+(/[\w.-]+)+$') { throw "maintain config: fixProjects entry '$v' is not a project path (no wildcards)." } }
    foreach ($v in $out.fixKinds) { if ($script:Kinds -cnotcontains $v) { throw "maintain config: unknown kind '$v' (known: $($script:Kinds -join ', '))." } }
    foreach ($k in 'maxCandidates', 'maxFiles') {
        if (-not $c.Contains($k)) { continue }
        if ($c[$k] -isnot [int] -and $c[$k] -isnot [long]) { throw "maintain config: $k must be a whole number." }
        if ($c[$k] -lt 1 -or $c[$k] -gt 200) { throw "maintain config: $k must be between 1 and 200." }
        $out[$k] = [int]$c[$k]
    }
    [pscustomobject]$out
}

function Get-MaintainFixStatePath([string]$OfficeRoot, [string]$ProjectPath) {
    Join-Path $OfficeRoot 'maintenance' (Get-FixSlug $ProjectPath) 'fix.json'
}

function Get-MaintainFixState {
    param([Parameter(Mandatory)][string]$OfficeRoot, [Parameter(Mandatory)][string]$ProjectPath)
    $path = Get-MaintainFixStatePath $OfficeRoot $ProjectPath
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String
}

function Save-MaintainFixState([string]$OfficeRoot, [Collections.IDictionary]$State) {
    $path = Get-MaintainFixStatePath $OfficeRoot $State['project']
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, ($State | ConvertTo-Json -Depth 8), $script:Utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# Makes the worktree the developer works in: <workspaceRoot>\worktrees\maintain-<slug>-<date> on the new
# branch huddle/maintain-<date>, at the fetched tip of the base branch. My own clone's checkout is not
# touched. Refused while the merge request of the run before is still open.
#   -ReadMr { param($project, $iid) } -> the MR's state (opened | merged | closed); GET only
# Result: { ok, action: started | resumed | refused, reason, project, date, branch, worktree, base,
#           baseBranch, kinds, maxCandidates, maxFiles, cleaned }.
function Start-MaintainFix {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$FixConfig,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][scriptblock]$ReadMr,
        [switch]$NoFetch,
        [datetime]$Now = (Get-Date)
    )
    $date = $Now.ToString('yyyy-MM-dd')
    $out = [ordered]@{
        ok = $false; action = 'refused'; reason = $null; project = $ProjectPath; date = $date; branch = $null; worktree = $null
        base = $null; baseBranch = $null; kinds = @($FixConfig.fixKinds); maxCandidates = $FixConfig.maxCandidates; maxFiles = $FixConfig.maxFiles; cleaned = $null
    }
    if (@($FixConfig.fixProjects) -cnotcontains $ProjectPath) { $out.reason = "'$ProjectPath' is not in fixProjects of config/maintain.json"; return [pscustomobject]$out }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    if (-not $p.Registered -or -not $p.Project.baseBranch) { $out.reason = "'$ProjectPath' is not a registered project with a base branch"; return [pscustomobject]$out }
    $root = [string]$Config['workspaceRoot']
    if (-not $root -or -not [IO.Path]::IsPathFullyQualified($root)) { $out.reason = 'office config: workspaceRoot must be an absolute path'; return [pscustomobject]$out }
    $repo = $p.RepoPath
    $baseBranch = [string]$p.Project.baseBranch
    $out.baseBranch = $baseBranch

    $before = Get-MaintainFixState -OfficeRoot $OfficeRoot -ProjectPath $ProjectPath
    if ($before) {
        if ($before['date'] -ceq $date) {
            if ($before['status'] -ceq 'working' -and (Test-Path -LiteralPath $before['worktree'] -PathType Container)) {
                $out.ok = $true; $out.action = 'resumed'; $out.reason = 'the run of today was already started'
                $out.branch = $before['branch']; $out.worktree = $before['worktree']; $out.base = $before['base']
                return [pscustomobject]$out
            }
            $out.reason = "the run of $date already ended ($($before['status']))"
            return [pscustomobject]$out
        }
        if ($before['status'] -ceq 'delivered' -and $before['mr']) {
            try { $state = [string](& $ReadMr $ProjectPath ([int]$before['mr']['iid'])) }
            catch { $out.reason = "could not read MR !$($before['mr']['iid']) of the run before: $($_.Exception.Message)"; return [pscustomobject]$out }
            if ($state -cnotin 'merged', 'closed') {
                $out.reason = "MR !$($before['mr']['iid']) of the run of $($before['date']) is still $state; merge or close it first"
                return [pscustomobject]$out
            }
            # Its work is on origin (merged, or still in the closed MR's branch): the local copy can go.
            $cleaned = [Collections.Generic.List[string]]::new()
            if ($before['worktree'] -and (Test-Path -LiteralPath $before['worktree'])) {
                $null = & git -C $repo worktree remove $before['worktree'] 2>&1
                if ($LASTEXITCODE -eq 0) { $cleaned.Add("worktree $($before['worktree'])") }
            }
            if ($state -ceq 'merged' -and $before['branch'] -cmatch $script:BranchPattern -and -not (Test-Path -LiteralPath $before['worktree'])) {
                $null = & git -C $repo branch -D $before['branch'] 2>&1
                if ($LASTEXITCODE -eq 0) { $cleaned.Add("branch $($before['branch'])") }
            }
            $out.cleaned = @($cleaned)
        }
    }

    $read = Update-OfficeReadBase -RepoPath $repo -BaseBranch $baseBranch -NoFetch:$NoFetch
    if ($read.error -or -not $read.baseCommit) { $out.reason = "could not read the base branch: $($read.error)"; return [pscustomobject]$out }
    $branch = "huddle/maintain-$date"
    $worktree = [IO.Path]::Combine($root, 'worktrees', "maintain-$(Get-FixSlug $ProjectPath)-$date")
    if (Test-Path -LiteralPath $worktree) { $out.reason = "'$worktree' already exists"; return [pscustomobject]$out }
    $null = & git -C $repo rev-parse --verify --quiet "refs/heads/$branch" 2>&1
    if ($LASTEXITCODE -eq 0) { $out.reason = "the branch '$branch' already exists in the clone"; return [pscustomobject]$out }
    $null = Invoke-FixGit $repo @('worktree', 'add', '-b', $branch, $worktree, $read.baseCommit)

    Save-MaintainFixState $OfficeRoot ([ordered]@{
            project = $ProjectPath; date = $date; branch = $branch; worktree = $worktree; base = $read.baseCommit; baseBranch = $baseBranch
            status = 'working'; at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz'); reason = $null; checks = @(); head = $null; mr = $null
        })
    $out.ok = $true; $out.action = 'started'; $out.branch = $branch; $out.worktree = $worktree; $out.base = $read.baseCommit
    [pscustomobject]$out
}

# The files a fix changed since the base, each with its kind: docs (a markdown file), tests (a test
# file), unreferenced-code (anything else), or protected (never changed by a fix).
function Get-MaintainFixChanges {
    param([Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Head)
    $status = @{}
    foreach ($l in Invoke-FixGit $Worktree @('diff', '--name-status', '--no-renames', "$Base..$Head")) {
        if ($l -match '^(\w)\t(.+)$') { $status[$Matches[2]] = $Matches[1] }
    }
    foreach ($l in Invoke-FixGit $Worktree @('diff', '--numstat', '--no-renames', "$Base..$Head")) {
        if ($l -notmatch '^(\S+)\t(\S+)\t(.+)$') { continue }
        # Taken before the next -match, which replaces $Matches.
        $addedText, $deletedText, $file = $Matches[1], $Matches[2], $Matches[3]
        $binary = $addedText -ceq '-'
        $kind = if ($file -match $script:ProtectedPattern) { 'protected' }
        elseif ($file -match '\.md$') { 'docs' }
        elseif ($file -match $script:TestFilePattern) { 'tests' }
        else { 'unreferenced-code' }
        [pscustomobject]@{
            file = $file; status = $status[$file]; kind = $kind; binary = $binary
            added = $(if ($binary) { $null } else { [int]$addedText }); deleted = $(if ($binary) { $null } else { [int]$deletedText })
        }
    }
}

# The checks on the change itself (no test is run here). Returns the checks and what they looked at:
# { checks, head, commits: [ { sha, subject } ], changes }.
function Test-MaintainFixChange {
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$State,
        [Parameter(Mandatory)]$FixConfig
    )
    $checks = [Collections.Generic.List[object]]::new()
    $result = [ordered]@{ checks = $null; head = $null; commits = @(); changes = @() }
    $wt = [string]$State['worktree']; $base = [string]$State['base']; $branch = [string]$State['branch']
    $shapeOk = $branch -cmatch $script:BranchPattern -and $branch -cne $State['baseBranch'] -and $base -cmatch '^[0-9a-f]{40}$' -and
        $wt -and (Test-Path -LiteralPath $wt -PathType Container)
    $checks.Add((New-Check 'run-record' ([bool]$shapeOk) "branch '$branch', worktree '$wt'"))
    if (-not $shapeOk) { $result.checks = @($checks); return [pscustomobject]$result }
    try {
        $on = @(Invoke-FixGit $wt @('rev-parse', '--abbrev-ref', 'HEAD'))[0]
        $head = @(Invoke-FixGit $wt @('rev-parse', 'HEAD'))[0]
        $result.head = $head
        $checks.Add((New-Check 'on-branch' ($on -ceq $branch) "the worktree is on '$on'"))
        $dirty = @(Invoke-FixGit $wt @('status', '--porcelain'))
        $checks.Add((New-Check 'worktree-clean' (-not $dirty.Count) $(if ($dirty.Count) { "$($dirty.Count) uncommitted or untracked path(s): $($dirty[0].Trim())" } else { 'nothing uncommitted' })))
        $null = & git -C $wt merge-base --is-ancestor $base $head 2>&1
        $checks.Add((New-Check 'from-base' ($LASTEXITCODE -eq 0) "base $($base.Substring(0, 8)), head $($head.Substring(0, 8))"))
        $commits = @(Invoke-FixGit $wt @('log', '--format=%H%x09%s', '--reverse', "$base..$head") | Where-Object { $_ } | ForEach-Object {
                $sha, $subject = $_ -split "`t", 2
                [pscustomobject]@{ sha = $sha; subject = "$subject" }
            })
        $result.commits = $commits
        $max = [int]$FixConfig.maxCandidates
        $checks.Add((New-Check 'commit-count' ($commits.Count -ge 1 -and $commits.Count -le $max) "$($commits.Count) commit(s), one per candidate, at most $max"))
        $merges = @(Invoke-FixGit $wt @('rev-list', '--merges', "$base..$head") | Where-Object { $_ })
        $checks.Add((New-Check 'no-merge' (-not $merges.Count) $(if ($merges.Count) { "$($merges.Count) merge commit(s)" } else { 'no merge commit' })))

        $changes = @(Get-MaintainFixChanges -Worktree $wt -Base $base -Head $head)
        $result.changes = $changes
        $checks.Add((New-Check 'file-count' ($changes.Count -le [int]$FixConfig.maxFiles) "$($changes.Count) file(s) changed, at most $($FixConfig.maxFiles)"))
        $protected = @($changes | Where-Object kind -ceq 'protected')
        $checks.Add((New-Check 'protected-paths' (-not $protected.Count) $(if ($protected.Count) { "changed: $(@($protected.file) -join ', ')" } else { 'no pipeline, container, environment or dependency file changed' })))
        $kinds = @($FixConfig.fixKinds)
        $notAllowed = @($changes | Where-Object { $_.kind -cne 'protected' -and $kinds -cnotcontains $_.kind })
        $checks.Add((New-Check 'kinds' (-not $notAllowed.Count) $(
                    if ($notAllowed.Count) { "not in fixKinds: $(@($notAllowed | ForEach-Object { "$($_.file) ($($_.kind))" }) -join ', ')" }
                    else { "docs $(@($changes | Where-Object kind -ceq 'docs').Count), tests $(@($changes | Where-Object kind -ceq 'tests').Count), code $(@($changes | Where-Object kind -ceq 'unreferenced-code').Count)" })))
        # Code that is not a test or a document may only lose lines: removing what nothing refers to.
        $grown = @($changes | Where-Object { $_.kind -ceq 'unreferenced-code' -and ($_.binary -or $_.added -gt 0) })
        $checks.Add((New-Check 'code-only-removed' (-not $grown.Count) $(if ($grown.Count) { "adds lines or is binary: $(@($grown.file) -join ', ')" } else { 'no line added outside tests and documents' })))
        $deletedTests = @($changes | Where-Object { $_.kind -ceq 'tests' -and $_.status -ceq 'D' })
        # A diff that cannot be read counts as a problem, never as "nothing removed".
        $removalLines = try { @(Get-AutopilotTestRemovals $wt $base $head | ForEach-Object { "$($_.file): $($_.reasons -join '; ')" }) }
        catch { @("the test changes could not be read: $($_.Exception.Message)") }
        $testProblems = @(@($deletedTests | ForEach-Object { "$($_.file): deleted" }) + @($removalLines))
        $checks.Add((New-Check 'no-test-removal' (-not $testProblems.Count) $(if ($testProblems.Count) { $testProblems -join ' | ' } else { 'no test deleted, removed, skipped or focused' })))
        $hidden = @(Get-OfficeHiddenCharacters -Worktree $wt -Base $base -Head $head)
        $checks.Add((New-Check 'hidden-characters' (-not $hidden.Count) $(if ($hidden.Count) { "$($hidden.Count): $($hidden[0].File):$($hidden[0].Line) $($hidden[0].Code)" } else { 'none added' })))
    }
    catch { $checks.Add((New-Check 'read-change' $false "could not read the change: $($_.Exception.Message)")) }
    $result.checks = @($checks)
    [pscustomobject]$result
}

# Runs the project's full test command on the fix (the parts its files touch, as a work item's full run
# chooses them) and, when a part fails, compares it with the baseline of the base commit, which is run
# if it is not there yet. Returns { check, record }.
function Invoke-MaintainFixTests {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][Collections.IDictionary]$State,
        [Parameter(Mandatory)][string]$Head,
        [string]$Shell
    )
    $project = [string]$State['project']; $wt = [string]$State['worktree']; $base = [string]$State['base']
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $project
    $commands = $p.Project.commands
    if ($commands -isnot [Collections.IDictionary]) { return [pscustomobject]@{ check = (New-Check 'full-tests' $false 'the project has no commands'); record = $null } }
    $parts = @(Get-OfficeTestParts -Commands $commands -Tier 'full')
    $ignore = @(if ($commands.Contains('testIgnore')) { ConvertTo-OfficeTestIgnore $commands['testIgnore'] })
    $changed = @(Get-OfficeChangedFiles -Worktree $wt -Base $base)
    $selection = Select-OfficeTestParts -Parts $parts -ChangedFiles $changed -Ignore $ignore
    if (-not $Shell) { $Shell = Get-OfficeTestShell }
    $runs = Join-Path $OfficeRoot 'maintenance' (Get-FixSlug $project) 'fix-runs'
    $head8 = $Head.Substring(0, 8)
    $junit = Join-Path $runs "junit-$head8"
    if (Test-Path -LiteralPath $junit) { Remove-Item -LiteralPath $junit -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $junit | Out-Null
    $started = Get-Date
    $results = @(Invoke-OfficeTestParts -Parts $parts -Shell $Shell -Worktree $wt -Base $base -JunitDir $junit -ChangedFiles $changed -Selection $selection -StemPrefix (Join-Path $runs "$head8-full"))
    $vs = $null
    if (@($results | Where-Object { $_['status'] -ceq 'failed' }).Count) {
        $baseline = Invoke-OfficeProjectBaseline -Config $Config -ProjectPath $project -Base $base -Shell $Shell
        $vs = Compare-OfficeTestRunToBaseline -Parts $results -Baseline $baseline
    }
    $record = [ordered]@{
        project = $project; tier = 'full'; head = $Head; base = $base
        startedAt = $started.ToString('yyyy-MM-ddTHH:mm:sszzz'); finishedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        selection = $selection.Reason; parts = $results; vsBaseline = $vs
    }
    [IO.File]::WriteAllText((Join-Path $runs "$head8-full.json"), ($record | ConvertTo-Json -Depth 8), $script:Utf8)

    $failedParts = @(if ($vs) { $vs['failedParts'] })
    $problems = @(foreach ($part in $results) {
            switch ($part['status']) {
                'passed' { }
                'skipped' { }
                'failed' {
                    $b = $failedParts | Where-Object { $_['name'] -ceq $part['name'] } | Select-Object -First 1
                    if (-not $b) { "$($part['name']) failed and no baseline compares it" }
                    elseif (-not $b['comparable']) { "$($part['name']) failed and cannot be compared with the baseline" }
                    elseif (@($b['newFailures']).Count) { "$($part['name']) has new failures: $(@($b['newFailures'] | Select-Object -First 5) -join '; ')" }
                }
                default { "$($part['name']) is $($part['status'])" }
            }
        })
    $check = if ($problems.Count) { New-Check 'full-tests' $false ($problems -join ' | ') }
    else { New-Check 'full-tests' $true "$($results.Count) part(s): passed, skipped ($($selection.Reason)), or failing at the base too" }
    [pscustomobject]@{ check = $check; record = $record }
}

function Get-MaintainFixMrBody($State, $Change, [object[]]$Checks) {
    $L = [Collections.Generic.List[string]]::new()
    $L.Add((Get-OfficeA1Line)); $L.Add('')
    $L.Add("## 每週維護 $($State['date'])"); $L.Add('')
    $L.Add('Huddle 每週維護報告挑出的項目，由議事部開發者修改。沒有對應的 issue；每個 commit 是一個項目。'); $L.Add('')
    $L.Add('### 修改'); $L.Add('')
    foreach ($c in $Change.commits) {
        $subject = ($c.subject -replace '[\r\n`]', ' ').Trim()
        if ($subject.Length -gt 100) { $subject = $subject.Substring(0, 100) + '…' }
        $L.Add("- $subject (``$($c.sha.Substring(0, 8))``)")
    }
    $L.Add(''); $L.Add('### 檔案'); $L.Add('')
    foreach ($f in $Change.changes) {
        $what = switch ($f.kind) { 'docs' { '文件' } 'tests' { '測試' } default { '移除未引用的程式' } }
        $L.Add("- ``$($f.file)``：$what（+$($f.added) / -$($f.deleted)）")
    }
    $L.Add(''); $L.Add('### 送出前的檢查'); $L.Add('')
    foreach ($c in $Checks) { $L.Add("- $($c.name)：$(($c.detail -replace '[\r\n]', ' '))") }
    $L.Add('')
    $L -join "`n"
}

function Write-MaintainFixNote([string]$VaultPath, $State) {
    if (-not $VaultPath -or -not (Test-Path -LiteralPath $VaultPath -PathType Container)) { return $null }
    $note = Join-Path $VaultPath 'maintenance' "$($State['date'])-$(Get-FixSlug $State['project'])-fix.md"
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $note) | Out-Null
    $L = [Collections.Generic.List[string]]::new()
    $L.Add("# 維護修改 $($State['project']) $($State['date'])"); $L.Add('')
    $what = switch ($State['status']) {
        'delivered' { "已開 MR：[!$($State['mr']['iid'])]($($State['mr']['url']))，等我審查。" }
        'nothing' { '這週沒有修改：開發者沒有留下 commit。' }
        default { '沒有送出：有檢查沒過，分支留在本機等我看。' }
    }
    $L.Add($what); $L.Add('')
    $L.Add("- 分支：``$($State['branch'])``"); $L.Add("- worktree：``$($State['worktree'])``")
    if ($State['reason']) { $L.Add("- 原因：$($State['reason'])") }
    $L.Add('')
    if (@($State['checks']).Count) {
        $L.Add('## 檢查'); $L.Add('')
        foreach ($c in $State['checks']) { $L.Add("- $(if ($c.ok) { '通過' } else { '**沒過**' }) $($c.name)：$(($c.detail -replace '[\r\n]', ' '))") }
        $L.Add('')
    }
    [IO.File]::WriteAllText($note, ($L -join "`n"), $script:Utf8)
    $note
}

# Ends the run of a project: checks the developer's change, runs the tests, and when everything passes
# pushes the branch and opens the merge request. The push and the request are built here from the run
# record; nothing is run from saved text.
#   -ReadOpenMrs { param($project, $branch) } -> open MRs from the branch (GET)
#   -Push        { param($worktree, $branch) }   git push origin <branch>; throws on failure
#   -CreateMr    { param($project, $body) }     -> created MR { iid, web_url }; throws on failure
#   -RunTests    { param($state, $head) }       -> { check, record }; default Invoke-MaintainFixTests
# Result: { ok, action: delivered | refused | nothing | none, project, reason, checks, mr, note }.
# -DryRun runs every check and the tests, then stops before the push and records nothing.
function Invoke-MaintainFixDeliver {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)]$FixConfig,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][scriptblock]$ReadOpenMrs,
        [Parameter(Mandatory)][scriptblock]$Push,
        [Parameter(Mandatory)][scriptblock]$CreateMr,
        [scriptblock]$RunTests,
        [switch]$DryRun,
        [datetime]$Now = (Get-Date)
    )
    $out = [ordered]@{ ok = $false; action = 'none'; project = $ProjectPath; reason = $null; checks = @(); mr = $null; note = $null }
    $state = Get-MaintainFixState -OfficeRoot $OfficeRoot -ProjectPath $ProjectPath
    if (-not $state -or $state['status'] -cne 'working') {
        $out.reason = if ($state) { "the run of $($state['date']) is $($state['status']); nothing to deliver" } else { 'no maintenance fix was started' }
        return [pscustomobject]$out
    }
    $vault = if ($Config.ContainsKey('vaultPath')) { [string]$Config['vaultPath'] }
    $end = {
        param([string]$Status, [string]$Reason, [object[]]$Checks, $Head, $Mr)
        $out.action = $Status; $out.reason = $Reason; $out.checks = @($Checks); $out.mr = $Mr
        if ($DryRun) { $out.action = "dry-run: $Status"; return }
        $state['status'] = $Status; $state['reason'] = $Reason; $state['checks'] = @($Checks); $state['head'] = $Head; $state['mr'] = $Mr
        $state['endedAt'] = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
        Save-MaintainFixState $OfficeRoot $state
        try { $out.note = Write-MaintainFixNote $vault $state } catch { $out.note = $null }
    }

    $checks = [Collections.Generic.List[object]]::new()
    $inConfig = @($FixConfig.fixProjects) -ccontains $ProjectPath
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    $checks.Add((New-Check 'project' ($inConfig -and $p.Registered -and $p.Project.baseBranch -ceq $state['baseBranch']) "'$ProjectPath' in fixProjects: $inConfig; base branch '$($state['baseBranch'])'"))

    # No commit at all: the developer found nothing it could change. The empty branch is removed.
    $wt = [string]$state['worktree']
    if ($checks[0].ok -and $wt -and (Test-Path -LiteralPath $wt -PathType Container) -and $state['branch'] -cmatch $script:BranchPattern) {
        $head = @(Invoke-FixGit $wt @('rev-parse', 'HEAD'))[0]
        $dirty = @(Invoke-FixGit $wt @('status', '--porcelain'))
        if ($head -ceq $state['base'] -and -not $dirty.Count) {
            if (-not $DryRun) {
                $null = & git -C $p.RepoPath worktree remove $wt 2>&1
                if ($LASTEXITCODE -eq 0) { $null = & git -C $p.RepoPath branch -D $state['branch'] 2>&1 }
            }
            & $end 'nothing' 'the developer left no commit' @($checks) $head $null
            $out.ok = $true
            return [pscustomobject]$out
        }
    }

    $change = Test-MaintainFixChange -State $state -FixConfig $FixConfig
    foreach ($c in $change.checks) { $checks.Add($c) }
    if (@($checks | Where-Object { -not $_.ok }).Count) {
        & $end 'refused' "refused: $(@($checks | Where-Object { -not $_.ok } | ForEach-Object name) -join ', ')" @($checks) $change.head $null
        return [pscustomobject]$out
    }

    # Tests last: they are the slow part, and only a change that passed every other check is worth them.
    try {
        $tests = if ($RunTests) { & $RunTests $state $change.head } else { Invoke-MaintainFixTests -OfficeRoot $OfficeRoot -Config $Config -State $state -Head $change.head }
        $checks.Add($tests.check)
    }
    catch { $checks.Add((New-Check 'full-tests' $false "the tests could not run: $($_.Exception.Message)")) }
    $after = Test-MaintainFixChange -State $state -FixConfig $FixConfig
    $same = $after.head -ceq $change.head -and -not @($after.checks | Where-Object { -not $_.ok }).Count
    $checks.Add((New-Check 'unchanged-by-tests' $same $(if ($same) { 'the worktree is as it was before the tests' } else { 'the worktree changed while the tests ran' })))
    try {
        $open = @(& $ReadOpenMrs $ProjectPath $state['branch'] | Where-Object { $_ })
        $checks.Add((New-Check 'no-open-mr' (-not $open.Count) $(if ($open.Count) { "the branch already has an open MR" } else { 'no open MR from the branch' })))
    }
    catch { $checks.Add((New-Check 'no-open-mr' $false "could not read GitLab: $($_.Exception.Message)")) }
    if (@($checks | Where-Object { -not $_.ok }).Count) {
        & $end 'refused' "refused: $(@($checks | Where-Object { -not $_.ok } | ForEach-Object name) -join ', ')" @($checks) $change.head $null
        return [pscustomobject]$out
    }
    if ($DryRun) { & $end 'delivered' 'every check passed; nothing was pushed' @($checks) $change.head $null; $out.ok = $true; return [pscustomobject]$out }

    try { & $Push $wt $state['branch'] }
    catch { & $end 'refused' "git push failed, no MR opened: $($_.Exception.Message)" @($checks) $change.head $null; return [pscustomobject]$out }
    $body = [ordered]@{
        source_branch = $state['branch']; target_branch = $state['baseBranch']
        title = "chore: weekly maintenance $($state['date'])"
        description = Get-MaintainFixMrBody $state $change @($checks)
    }
    try { $mr = & $CreateMr $ProjectPath $body }
    catch { & $end 'refused' "the branch is pushed but the MR request failed: $($_.Exception.Message)" @($checks) $change.head $null; return [pscustomobject]$out }
    & $end 'delivered' "MR !$($mr['iid']) opened" @($checks) $change.head ([ordered]@{ iid = $mr['iid']; url = $mr['web_url'] })
    $out.ok = $true
    [pscustomobject]$out
}

Export-ModuleMember -Function Get-MaintainFixConfig, Get-MaintainFixState, Start-MaintainFix, Get-MaintainFixChanges, Test-MaintainFixChange,
    Invoke-MaintainFixTests, Invoke-MaintainFixDeliver

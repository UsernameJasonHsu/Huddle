# Weekly maintenance report of one registered project (SPEC §3.17): numbers the office already has or
# can read, so I can decide what is worth a maintenance issue. Read-only everywhere but the report
# itself: office/work/*/test-runs (what the build line recorded), the project's clone at
# origin/<baseBranch> (git reads only, nothing is fetched or checked out), and GitLab pipelines (GET).
# It opens no issue, changes no code and changes no work item.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1')

$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:ListMax = 40
# A line that skips a test or expects it to fail (the autopilot delivery check's list, plus .todo).
$script:SkipPattern = '\b(it|test|describe|context)\.(skip|todo)\b|\bx(it|test|describe)\s*\(|@pytest\.mark\.(skip|skipif|xfail)\b|\bpytest\.(skip|xfail)\s*\(|@unittest\.(skip|skipIf|skipUnless|expectedFailure)\b'
$script:TestFilePattern = '(^|/)(tests?|__tests__|spec)/|\.(test|spec)\.[cm]?[jt]sx?$|(^|/)test_[^/]+\.py$|_test\.py$|\.Tests\.ps1$'

function Get-MaintainSlug([string]$ProjectPath) { (Get-OfficeWorkItemId -ProjectPath $ProjectPath -Iid 1) -replace '-1$', '' }

function Get-MaintainMedian([double[]]$Values) {
    $v = @($Values | Sort-Object)
    if (-not $v.Count) { return $null }
    $mid = [Math]::Floor($v.Count / 2)
    if ($v.Count % 2) { [Math]::Round($v[$mid], 1) } else { [Math]::Round(($v[$mid - 1] + $v[$mid]) / 2, 1) }
}

function Invoke-MaintainGit([string]$Repo, [string[]]$GitArgs) {
    $out = & git -C $Repo -c core.quotepath=off @GitArgs 2>$null
    [pscustomobject]@{ ok = ($LASTEXITCODE -eq 0); lines = @($out | ForEach-Object { "$_" }) }
}

# What the full test runs of this project's work items recorded in the last -Days days.
# failsAtBase: tests that fail at the base commit itself, from the newest run that compared with a
#   baseline (a test broken on the base branch, not by any work item).
# acrossItems: tests that failed in the runs of two or more work items (unrelated changes failing the
#   same test: unstable, or broken at the base).
# parts: per test part, runs, how many failed or did not run, and the median duration.
function Get-MaintainTestSignals {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$ProjectPath,
        [int]$Days = 30,
        [datetime]$Now = (Get-Date)
    )
    $slug = Get-MaintainSlug $ProjectPath
    $since = $Now.AddDays(-$Days)
    $work = Join-Path $OfficeRoot 'work'
    $records = [Collections.Generic.List[object]]::new()
    if (Test-Path -LiteralPath $work) {
        foreach ($dir in Get-ChildItem -LiteralPath $work -Directory | Where-Object { $_.Name -match "^$([regex]::Escape($slug))-\d+$" }) {
            $runs = Join-Path $dir.FullName 'test-runs'
            if (-not (Test-Path -LiteralPath $runs)) { continue }
            foreach ($f in Get-ChildItem -LiteralPath $runs -Filter '*-full.json') {
                try { $r = Get-Content -Raw -Encoding utf8 -LiteralPath $f.FullName | ConvertFrom-Json -AsHashtable } catch { continue }
                if ($r -isnot [hashtable] -or -not $r['finishedAt']) { continue }
                $at = [datetime]$r['finishedAt']
                if ($at -lt $since) { continue }
                $records.Add([pscustomobject]@{ item = $dir.Name; at = $at; record = $r })
            }
        }
    }
    $tests = @{}
    $parts = @{}
    foreach ($e in $records) {
        foreach ($p in @($e.record['parts'] | Where-Object { $_ })) {
            $name = "$($p['name'])"
            if (-not $parts.ContainsKey($name)) { $parts[$name] = [pscustomobject]@{ name = $name; runs = 0; failed = 0; notRun = 0; seconds = [Collections.Generic.List[double]]::new() } }
            $row = $parts[$name]
            if ($p['status'] -ceq 'skipped') { continue }
            $row.runs++
            if ($p['status'] -ceq 'failed') { $row.failed++ }
            if ($p['status'] -ceq 'not-run') { $row.notRun++ }
            if ($null -ne $p['durationSec'] -and $p['status'] -cin 'passed', 'failed') { $row.seconds.Add([double]$p['durationSec']) }
        }
        $vs = $e.record['vsBaseline']
        if (-not $vs) { continue }
        foreach ($fp in @($vs['failedParts'] | Where-Object { $_ })) {
            foreach ($kind in 'knownFailures', 'newFailures') {
                foreach ($id in @($fp[$kind] | Where-Object { $_ })) {
                    $key = "$($fp['name'])|$id"
                    if (-not $tests.ContainsKey($key)) { $tests[$key] = [pscustomobject]@{ part = "$($fp['name'])"; test = "$id"; items = [Collections.Generic.HashSet[string]]::new(); runs = 0; atBase = 0; last = $e.at } }
                    $t = $tests[$key]
                    $null = $t.items.Add($e.item); $t.runs++
                    if ($kind -ceq 'knownFailures') { $t.atBase++ }
                    if ($e.at -gt $t.last) { $t.last = $e.at }
                }
            }
        }
    }
    $newest = $records | Where-Object { $_.record['vsBaseline'] } | Sort-Object at | Select-Object -Last 1
    $atBase = @(if ($newest) {
        foreach ($fp in @($newest.record['vsBaseline']['failedParts'] | Where-Object { $_ })) {
            foreach ($id in @($fp['knownFailures'] | Where-Object { $_ })) { [pscustomobject]@{ part = "$($fp['name'])"; test = "$id" } }
        }
    })
    $across = @($tests.Values | Where-Object { $_.items.Count -ge 2 } | Sort-Object @{ e = { $_.items.Count }; Descending = $true }, test |
        ForEach-Object { [pscustomobject]@{ part = $_.part; test = $_.test; items = $_.items.Count; runs = $_.runs; atBase = $_.atBase; last = $_.last.ToString('yyyy-MM-dd') } })
    [pscustomobject]@{
        days = $Days; records = $records.Count; items = @($records | ForEach-Object item | Sort-Object -Unique).Count
        base = if ($newest) { "$($newest.record['vsBaseline']['base'])" } else { $null }
        baseAt = if ($newest) { $newest.at.ToString('yyyy-MM-dd') } else { $null }
        failsAtBase = $atBase
        acrossItems = $across
        parts = @($parts.Values | Sort-Object name | ForEach-Object {
            [pscustomobject]@{ name = $_.name; runs = $_.runs; failed = $_.failed; notRun = $_.notRun; medianSeconds = Get-MaintainMedian $_.seconds.ToArray() }
        })
    }
}

# Test files the project's own test command leaves out (`--exclude <path>`, pytest `--ignore=` /
# `--deselect`): nothing checks them, and each is a decision somebody made once.
function Get-MaintainExcludedTests {
    param([Parameter(Mandatory)]$Project)
    $commands = $Project.commands
    $test = if ($commands -is [Collections.IDictionary]) { $commands['test'] } else { $commands.test }
    $runs = @(if ($test -is [string]) { [pscustomobject]@{ name = 'test'; run = $test } }
        else { foreach ($p in @($test | Where-Object { $_ })) { [pscustomobject]@{ name = "$(if ($p -is [Collections.IDictionary]) { $p['name'] } else { $p.name })"; run = "$(if ($p -is [Collections.IDictionary]) { $p['run'] } else { $p.run })" } } })
    @(foreach ($r in $runs) {
        foreach ($m in [regex]::Matches("$($r.run)", '--(exclude|ignore|deselect)[=\s]+([^\s"'';]+)')) {
            [pscustomobject]@{ part = $r.name; path = $m.Groups[2].Value }
        }
    })
}

# Skipped or expected-to-fail tests in the code at -Ref (git grep; the checkout is not read).
function Get-MaintainSkippedTests {
    param([Parameter(Mandatory)][string]$RepoPath, [Parameter(Mandatory)][string]$Ref)
    $g = Invoke-MaintainGit $RepoPath @('grep', '-n', '-I', '-E', $script:SkipPattern, $Ref)
    $hits = @(foreach ($line in $g.lines) {
        if ($line -notmatch '^[^:]+:(?<file>[^:]+):(?<n>\d+):(?<text>.*)$') { continue }
        $file = $Matches.file; $n = [int]$Matches.n; $text = $Matches.text.Trim()
        if ($file -notmatch $script:TestFilePattern) { continue }
        [pscustomobject]@{ file = $file; line = $n; text = if ($text.Length -gt 120) { $text.Substring(0, 120) + '…' } else { $text } }
    })
    [pscustomobject]@{ count = $hits.Count; files = @($hits | ForEach-Object file | Sort-Object -Unique).Count; hits = @($hits | Select-Object -First $script:ListMax) }
}

# Paths that the markdown files at -Ref name in backticks and the tree at -Ref does not have: the
# document describes a file that was moved or removed. A path counts as there when a file or a folder
# of the tree is that path or ends with it, so a path relative to a subfolder is not reported.
# Left out: change logs (they name removed files on purpose), dot folders, and placeholders such as
# `YYYY-MM-DD` or `vX.Y.Z`. A file that is git-ignored on purpose (a certificate, a local secret)
# still shows up: the list is where to look, not a list of faults.
function Get-MaintainDocRefs {
    param([Parameter(Mandatory)][string]$RepoPath, [Parameter(Mandatory)][string]$Ref)
    $tree = Invoke-MaintainGit $RepoPath @('ls-tree', '-r', '--name-only', $Ref)
    if (-not $tree.ok) { throw "git ls-tree $Ref failed in '$RepoPath'." }
    $known = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($f in $tree.lines) {
        $parts = $f -split '/'
        for ($i = 0; $i -lt $parts.Count; $i++) {
            for ($j = $i; $j -lt $parts.Count; $j++) { $null = $known.Add(($parts[$i..$j] -join '/')) }
        }
    }
    $docs = @($tree.lines | Where-Object { $_ -match '\.md$' -and $_ -notmatch '(^|/)\.[^/]+/' -and $_ -notmatch '(^|/)CHANGELOG[^/]*$' })
    $missing = [Collections.Generic.List[object]]::new()
    foreach ($doc in $docs) {
        $show = Invoke-MaintainGit $RepoPath @('show', "${Ref}:$doc")
        if (-not $show.ok) { continue }
        $n = 0; $fence = $false
        foreach ($line in $show.lines) {
            $n++
            if ($line -match '^\s*(```|~~~)') { $fence = -not $fence; continue }
            if ($fence) { continue }
            foreach ($m in [regex]::Matches($line, '`([^`\s]+)`')) {
                $token = $m.Groups[1].Value -replace '^\./', '' -replace '[:#]L?\d+(-L?\d+)?$', '' -replace '/+$', ''
                # A repo path: has a folder and a file extension, and no placeholder, glob, URL or option.
                if ($token -notmatch '^[\w.@-]+(/[\w.@()\[\]-]+)+\.[A-Za-z0-9]{1,6}$') { continue }
                if ($token -match '^(https?|node_modules|dist|build|\.venv)\b' -or $token -match '^[\d.]+$') { continue }
                if ($token -cmatch 'YYYY|X\.Y\.Z|\bNNN+\b|xxx') { continue }
                # A link relative to the document's own folder (`../other.md`) is not a repo path.
                if ($token -match '^\.\.?/|/\.\./') { continue }
                if (-not $known.Contains($token)) { $missing.Add([pscustomobject]@{ doc = $doc; line = $n; path = $token }) }
            }
        }
    }
    $byDoc = @($missing | Group-Object doc | Sort-Object Count -Descending | Select-Object -First 10 | ForEach-Object { [pscustomobject]@{ doc = $_.Name; count = $_.Count } })
    [pscustomobject]@{ docs = $docs.Count; count = $missing.Count; byDoc = $byDoc; missing = @($missing | Select-Object -First $script:ListMax) }
}

# The last -Count finished pipelines of the base branch (GET only): how many succeeded, the median and
# longest duration, and the jobs of the newest successful one, slowest first.
function Get-MaintainCi {
    param(
        [Parameter(Mandatory)][string]$GitLabHost,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$BaseBranch,
        [int]$Count = 20,
        # For tests: called with an endpoint, returns what Invoke-GitLabApi would.
        [scriptblock]$Api = { param($Endpoint) Invoke-GitLabApi -GitLabHost $GitLabHost -Endpoint $Endpoint }
    )
    $p = "projects/$([uri]::EscapeDataString($ProjectPath))"
    # Invoke-GitLabApi gives its list as one object; assigning it first lets the pipeline unroll it.
    $get = { param($Endpoint) $res = & $Api $Endpoint; @($res | ForEach-Object { $_ }) }
    $list = @(& $get "$p/pipelines?ref=$([uri]::EscapeDataString($BaseBranch))&per_page=$Count" | Where-Object { $_ -and $_['status'] -cin 'success', 'failed' })
    $rows = @(foreach ($pl in $list) {
        $d = @(& $get "$p/pipelines/$($pl['id'])")[0]
        [pscustomobject]@{ id = [long]$pl['id']; status = "$($pl['status'])"; seconds = if ($null -ne $d['duration']) { [double]$d['duration'] } else { $null }; at = "$($pl['created_at'])" }
    })
    $timed = @($rows | Where-Object { $null -ne $_.seconds })
    $newest = $rows | Where-Object status -ceq 'success' | Select-Object -First 1
    $jobs = @(if ($newest) {
        & $get "$p/pipelines/$($newest.id)/jobs?per_page=100" | Where-Object { $_ -and $null -ne $_['duration'] } |
            ForEach-Object { [pscustomobject]@{ name = "$($_['name'])"; stage = "$($_['stage'])"; seconds = [Math]::Round([double]$_['duration'], 1) } } |
            Sort-Object seconds -Descending
    })
    [pscustomobject]@{
        branch = $BaseBranch; pipelines = $rows.Count; failed = @($rows | Where-Object status -ceq 'failed').Count
        medianSeconds = Get-MaintainMedian @($timed | ForEach-Object seconds)
        maxSeconds = if ($timed.Count) { ($timed | Measure-Object seconds -Maximum).Maximum } else { $null }
        newest = if ($newest) { $newest.id } else { $null }
        jobs = $jobs
    }
}

# Everything above for one registered project. A part that fails is reported in `errors` and left
# $null; the others are still collected.
function Get-MaintainReport {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][hashtable]$WorkItemConfig,
        [Parameter(Mandatory)][string]$ProjectPath,
        [int]$Days = 30,
        [switch]$NoCi,
        [datetime]$Now = (Get-Date)
    )
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    if (-not $p.Registered) { throw "'$ProjectPath' is not a registered project in config/office.json." }
    $base = "$($p.Project.baseBranch)"
    $ref = "origin/$base"
    $errors = [Collections.Generic.List[string]]::new()
    $out = [ordered]@{
        project = $ProjectPath; slug = Get-MaintainSlug $ProjectPath; date = $Now.ToString('yyyy-MM-dd'); at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
        ref = $ref; commit = $null; tests = $null; excluded = @(); skipped = $null; docs = $null; ci = $null
    }
    $head = Invoke-MaintainGit $p.RepoPath @('rev-parse', $ref)
    if ($head.ok) { $out.commit = $head.lines[0] } else { $errors.Add("the clone at '$($p.RepoPath)' has no $ref") }
    try { $out.tests = Get-MaintainTestSignals -OfficeRoot $OfficeRoot -ProjectPath $ProjectPath -Days $Days -Now $Now } catch { $errors.Add("tests: $($_.Exception.Message)") }
    try { $out.excluded = @(Get-MaintainExcludedTests -Project $p.Project) } catch { $errors.Add("excluded: $($_.Exception.Message)") }
    if ($head.ok) {
        try { $out.skipped = Get-MaintainSkippedTests -RepoPath $p.RepoPath -Ref $ref } catch { $errors.Add("skipped: $($_.Exception.Message)") }
        try { $out.docs = Get-MaintainDocRefs -RepoPath $p.RepoPath -Ref $ref } catch { $errors.Add("docs: $($_.Exception.Message)") }
    }
    if (-not $NoCi) {
        try { $out.ci = Get-MaintainCi -GitLabHost $WorkItemConfig.gitlabHost -ProjectPath $ProjectPath -BaseBranch $base } catch { $errors.Add("ci: $($_.Exception.Message)") }
    }
    $out.errors = @($errors)
    [pscustomobject]$out
}

function Format-MaintainDelta($Now, $Before) {
    if ($null -eq $Now -or $null -eq $Before) { return '' }
    $d = [Math]::Round([double]$Now - [double]$Before, 1)
    if ($d -eq 0) { '（與上次相同）' } elseif ($d -gt 0) { "（比上次 +$d）" } else { "（比上次 $d）" }
}

# The report as a vault note. $Previous: the report saved before this one, for the changes; $Notes:
# what the session found by reading (candidates, not measurements), put in a section of its own.
function ConvertTo-MaintainMarkdown {
    param([Parameter(Mandatory)]$Report, $Previous, [string]$Notes)
    $r = $Report
    $L = [Collections.Generic.List[string]]::new()
    $prev = { param([scriptblock]$Get) if ($Previous) { try { & $Get $Previous } catch { $null } } }
    $L.Add('---'); $L.Add('type: maintenance-report'); $L.Add("project: $($r.project)"); $L.Add("date: $($r.date)"); $L.Add('---'); $L.Add('')
    $L.Add("# 維護報告 $($r.project) $($r.date)"); $L.Add('')
    $L.Add("程式讀自 ``$($r.ref)``$(if ($r.commit) { "（``$($r.commit.Substring(0, 8))``）" })。這份報告只列出量到的東西，沒有開單、沒有改程式。")
    if ($Previous) { $L.Add("比較對象：$($Previous.date) 的報告。") }
    $L.Add('')

    $L.Add('## 測試'); $L.Add('')
    if (-not $r.tests) { $L.Add('讀不到測試紀錄。') }
    else {
        $t = $r.tests
        $L.Add("最近 $($t.days) 天，產線在 $($t.items) 張單上留下 $($t.records) 筆完整測試紀錄。"); $L.Add('')
        $n = @($t.failsAtBase).Count
        $L.Add("**基底分支本身就失敗的測試：$n** $(Format-MaintainDelta $n (& $prev { @($args[0].tests.failsAtBase).Count }))$(if ($t.base) { "（基準 ``$($t.base.Substring(0, 8))``，$($t.baseAt)）" })"); $L.Add('')
        foreach ($x in @($t.failsAtBase | Select-Object -First $script:ListMax)) { $L.Add("- ``$($x.part)`` $($x.test)") }
        if ($n) { $L.Add('') }
        $n = @($t.acrossItems).Count
        $L.Add("**在兩張以上的單都失敗過的測試：$n** $(Format-MaintainDelta $n (& $prev { @($args[0].tests.acrossItems).Count }))"); $L.Add('')
        if ($n) {
            $L.Add('| 測試 | 單數 | 失敗次數 | 其中基底也失敗 | 最後一次 |'); $L.Add('|---|---|---|---|---|')
            foreach ($x in @($t.acrossItems | Select-Object -First $script:ListMax)) { $L.Add("| ``$($x.part)`` $($x.test -replace '\|', '\|') | $($x.items) | $($x.runs) | $($x.atBase) | $($x.last) |") }
            $L.Add('')
        }
        if (@($t.parts).Count) {
            $L.Add('| 測試部分 | 執行次數 | 失敗 | 沒跑起來 | 時間中位數（秒） |'); $L.Add('|---|---|---|---|---|')
            foreach ($x in $t.parts) {
                $name = $x.name
                $L.Add("| $($x.name) | $($x.runs) | $($x.failed) | $($x.notRun) | $($x.medianSeconds) $(Format-MaintainDelta $x.medianSeconds (& $prev { (@($args[0].tests.parts) | Where-Object name -ceq $name | Select-Object -First 1).medianSeconds })) |")
            }
            $L.Add('')
        }
    }
    $n = @($r.excluded).Count
    $L.Add("**測試指令排除的檔案：$n** $(Format-MaintainDelta $n (& $prev { @($args[0].excluded).Count }))"); $L.Add('')
    foreach ($x in $r.excluded) { $L.Add("- ``$($x.part)`` $($x.path)") }
    if ($n) { $L.Add('') }
    if ($r.skipped) {
        $L.Add("**被跳過或預期失敗的測試：$($r.skipped.count) 處，$($r.skipped.files) 個檔案** $(Format-MaintainDelta $r.skipped.count (& $prev { $args[0].skipped.count }))"); $L.Add('')
        foreach ($x in $r.skipped.hits) { $L.Add("- ``$($x.file):$($x.line)`` $($x.text -replace '`', '''')") }
        if ($r.skipped.count -gt @($r.skipped.hits).Count) { $L.Add("- 另有 $($r.skipped.count - @($r.skipped.hits).Count) 處沒有列出") }
        if ($r.skipped.count) { $L.Add('') }
    }

    $L.Add('## CI'); $L.Add('')
    if (-not $r.ci) { $L.Add('這次沒有讀 pipeline。'); $L.Add('') }
    else {
        $c = $r.ci
        $L.Add("``$($c.branch)`` 最近 $($c.pipelines) 個跑完的 pipeline：失敗 $($c.failed) 個，時間中位數 $($c.medianSeconds) 秒 $(Format-MaintainDelta $c.medianSeconds (& $prev { $args[0].ci.medianSeconds }))，最長 $($c.maxSeconds) 秒。"); $L.Add('')
        if (@($c.jobs).Count) {
            $L.Add("最新一個成功的 pipeline（$($c.newest)）各 job："); $L.Add('')
            $L.Add('| job | stage | 秒 |'); $L.Add('|---|---|---|')
            foreach ($j in @($c.jobs | Select-Object -First 12)) { $L.Add("| $($j.name) | $($j.stage) | $($j.seconds) |") }
            $L.Add('')
        }
    }

    $L.Add('## 文件'); $L.Add('')
    if (-not $r.docs) { $L.Add('讀不到文件。'); $L.Add('') }
    else {
        $L.Add("$($r.docs.docs) 個 markdown 檔裡，提到但已經不存在的路徑：**$($r.docs.count)** $(Format-MaintainDelta $r.docs.count (& $prev { $args[0].docs.count }))"); $L.Add('')
        if (@($r.docs.byDoc).Count) {
            $L.Add('最多的文件：'); $L.Add('')
            foreach ($x in $r.docs.byDoc) { $L.Add("- ``$($x.doc)``：$($x.count) 處") }
            $L.Add(''); $L.Add('前幾處（刻意不進版控的檔案，例如憑證，也會出現在這裡）：'); $L.Add('')
        }
        foreach ($x in $r.docs.missing) { $L.Add("- ``$($x.doc):$($x.line)`` 提到 ``$($x.path)``") }
        if ($r.docs.count -gt @($r.docs.missing).Count) { $L.Add("- 另有 $($r.docs.count - @($r.docs.missing).Count) 處沒有列出") }
        if ($r.docs.count) { $L.Add('') }
    }

    $L.Add('## 這次沒有量的'); $L.Add('')
    $L.Add('- 打包體積：CI 沒有輸出大小的 job，要量就得另外跑一次前端 build。')
    $L.Add('- 模糊測試：沒有對 App 送任何輸入。')
    $L.Add('- 已上線的實驗：哪些實驗已經定案不在程式碼裡，要我給名單。'); $L.Add('')

    if ($Notes -and $Notes.Trim()) {
        $L.Add('## 讀程式看到的（候選，沒有量測）'); $L.Add('')
        $L.Add('下面是 session 讀程式後的判斷，不是量出來的數字，動手前要先確認。'); $L.Add('')
        $L.Add($Notes.Trim()); $L.Add('')
    }
    if (@($r.errors).Count) {
        $L.Add('## 沒讀到的'); $L.Add('')
        foreach ($e in $r.errors) { $L.Add("- $e") }
        $L.Add('')
    }
    $L -join "`n"
}

# Saves the numbers as office/maintenance/<slug>/<date>.json and, with a vault, the note as
# <vaultPath>/maintenance/<date>-<slug>.md. Returns both paths and the report compared with.
function Save-MaintainReport {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)]$Report,
        [string]$VaultPath,
        [string]$Notes
    )
    $dir = Join-Path $OfficeRoot 'maintenance' $Report.slug
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $previous = $null
    $before = Get-ChildItem -LiteralPath $dir -Filter '*.json' | Where-Object { $_.BaseName -lt $Report.date } | Sort-Object BaseName | Select-Object -Last 1
    if ($before) { try { $previous = Get-Content -Raw -Encoding utf8 -LiteralPath $before.FullName | ConvertFrom-Json } catch { $previous = $null } }
    $json = Join-Path $dir "$($Report.date).json"
    [IO.File]::WriteAllText($json, (ConvertTo-Json -InputObject $Report -Depth 8), $script:Utf8)
    $note = $null
    if ($VaultPath) {
        if (-not (Test-Path -LiteralPath $VaultPath -PathType Container)) { throw "vaultPath '$VaultPath' does not exist." }
        $note = Join-Path $VaultPath 'maintenance' "$($Report.date)-$($Report.slug).md"
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $note) | Out-Null
        [IO.File]::WriteAllText($note, (ConvertTo-MaintainMarkdown -Report $Report -Previous $previous -Notes $Notes), $script:Utf8)
    }
    [pscustomobject]@{ json = $json; note = $note; comparedWith = if ($previous) { "$($previous.date)" } else { $null } }
}

Export-ModuleMember -Function Get-MaintainTestSignals, Get-MaintainExcludedTests, Get-MaintainSkippedTests, Get-MaintainDocRefs, Get-MaintainCi, Get-MaintainReport, ConvertTo-MaintainMarkdown, Save-MaintainReport

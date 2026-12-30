# T27: autopilot config and checks (SPEC §3.14). Throwaway office folders and git repositories in
# $TestDrive; no GitLab, no Jira.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Autopilot.psm1') -Force
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME') { Set-Item "Env:$v" 'Huddle Test' }
    foreach ($v in 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Set-Item "Env:$v" 'huddle-test@example.invalid' }
    $script:T0 = [datetime]::new(2026, 12, 8, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Id = 'grp-proj-7'

    function G([string]$Repo) {
        $out = & git -C $Repo @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "test git $($args -join ' ') failed: $($out -join "`n")" }
        @($out | ForEach-Object { "$_" })
    }
    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function Write-Json([string]$Path, $Value) { W $Path ($Value | ConvertTo-Json -Depth 8) }

    function New-AutopilotConfigFile([string]$Root, $Value) {
        $path = Join-Path $Root 'autopilot.json'
        if ($Value -is [string]) { W $path $Value } else { Write-Json $path $Value }
        $path
    }

    $script:GoodPlan = @"
# Plan

## 概要
x

## 分析
y

### 對外部系統的假設
- 外部 API 回 200：依據 ``client.py:10``

## 選定做法與理由
z

## 考慮過但沒採用
-

## 任務清單
1. a

## 預計修改的檔案
- ``src/app.txt``：改計算方式
- ``tests/app.Tests.ps1``：新增案例

## 驗證與回退
ok
"@

    # Office config registering grp/proj, an autopilot config listing it, and a work item in $State.
    function New-Fixture([string]$State = 'PLANNED', [string]$Plan = $script:GoodPlan, [switch]$Unregistered) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $match = if ($Unregistered) { 'grp/other' } else { 'grp/proj' }
        $projects = @(@{ match = $match; repoPath = (Join-Path $root 'mine'); baseBranch = 'main'; commands = @{ build = $null; test = 'pwsh -c test' } })
        $config = @{
            workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
            maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30; projects = $projects
        }
        $configPath = Join-Path $root 'office.json'
        Write-Json $configPath $config
        $office = Join-Path $root 'office'
        $null = Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'grp/proj' -Iid 7 -Title 'Fix average' -WebUrl 'https://example.invalid/grp/proj/-/issues/7' -Now $script:T0
        $path = @('BRIEFED', 'PLANNED')
        foreach ($st in $path) { $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $script:Id -State $st -Now $script:T0 }
        W (Join-Path $office 'work' $script:Id 'plan.md') $Plan
        $ap = New-AutopilotConfigFile $root @{ enabled = $true; projects = @('grp/proj'); maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        [pscustomobject]@{
            Root = $root; Office = $office; Config = (Get-OfficeConfig -Path $configPath)
            Autopilot = (Get-AutopilotConfig -Path $ap)
        }
    }

    function Check($Result, [string]$Name) { @($Result.checks | Where-Object name -ceq $Name)[0] }
}

Describe 'Get-AutopilotConfig' {
    It 'is disabled when the file does not exist' {
        $c = Get-AutopilotConfig -Path (Join-Path $TestDrive 'missing-autopilot.json')
        $c.enabled | Should -BeFalse
        @($c.projects).Count | Should -Be 0
    }

    It 'reads a valid file' {
        $p = New-AutopilotConfigFile $TestDrive @{ enabled = $true; projects = @('a/b', 'c/*'); maxIssuesPerPass = 2; maxDeliveriesPerPass = 1 }
        $c = Get-AutopilotConfig -Path $p
        $c.enabled | Should -BeTrue
        $c.projects | Should -Be @('a/b', 'c/*')
        $c.maxIssuesPerPass | Should -Be 2
        $c.maxDeliveriesPerPass | Should -Be 1
    }

    It 'uses the default limits when they are left out' {
        $p = New-AutopilotConfigFile $TestDrive @{ enabled = $true; projects = @('a/b') }
        $c = Get-AutopilotConfig -Path $p
        $c.maxIssuesPerPass | Should -Be 3
        $c.maxDeliveriesPerPass | Should -Be 1
    }

    It 'rejects <case>' -ForEach @(
        @{ case = 'a non-boolean enabled'; value = @{ enabled = 'yes'; projects = @('a/b') } }
        @{ case = 'a missing enabled'; value = @{ projects = @('a/b') } }
        @{ case = 'projects that are not a list of strings'; value = @{ enabled = $true; projects = 'a/b' } }
        @{ case = 'an empty project'; value = @{ enabled = $true; projects = @('') } }
        @{ case = 'a zero limit'; value = @{ enabled = $true; projects = @('a/b'); maxIssuesPerPass = 0 } }
        @{ case = 'an unknown key'; value = @{ enabled = $true; projects = @('a/b'); autoMerge = $true } }
        @{ case = 'broken JSON'; value = '{ "enabled": true,' }
    ) {
        $p = New-AutopilotConfigFile (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))) $value
        { Get-AutopilotConfig -Path $p } | Should -Throw '*autopilot config*'
    }
}

Describe 'Test-AutopilotProject' {
    It 'matches exact names and -like patterns only' {
        $c = [pscustomobject]@{ enabled = $true; projects = @('grp/proj', 'jason/*') }
        Test-AutopilotProject -Autopilot $c -ProjectPath 'grp/proj' | Should -BeTrue
        Test-AutopilotProject -Autopilot $c -ProjectPath 'jason/huddle-sandbox' | Should -BeTrue
        Test-AutopilotProject -Autopilot $c -ProjectPath 'grp/proj2' | Should -BeFalse
        Test-AutopilotProject -Autopilot $c -ProjectPath 'other/proj' | Should -BeFalse
    }

    It 'is false for every project when autopilot is disabled' {
        $c = [pscustomobject]@{ enabled = $false; projects = @('grp/proj') }
        Test-AutopilotProject -Autopilot $c -ProjectPath 'grp/proj' | Should -BeFalse
    }
}

Describe 'Test-AutopilotG1' {
    It 'passes a complete plan of a registered, listed project with no deletion and no speculation' {
        $f = New-Fixture
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        $r.pass | Should -BeTrue
        @($r.checks | Where-Object { -not $_.ok }).Count | Should -Be 0
        @($r.checks.name) | Should -Be @('autopilot-enabled', 'project-listed', 'state', 'project-registered', 'plan-complete', 'plan-no-deletion', 'plan-no-speculation')
    }

    It 'stops when autopilot is disabled' {
        $f = New-Fixture
        $off = [pscustomobject]@{ enabled = $false; projects = @('grp/proj'); maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $off
        $r.pass | Should -BeFalse
        (Check $r 'autopilot-enabled').ok | Should -BeFalse
    }

    It 'stops when the project is not listed' {
        $f = New-Fixture
        $other = [pscustomobject]@{ enabled = $true; projects = @('grp/other'); maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $other
        (Check $r 'project-listed').ok | Should -BeFalse
        $r.pass | Should -BeFalse
    }

    It 'stops when the work item is not PLANNED' {
        $f = New-Fixture
        $null = Set-OfficeWorkItemState -OfficeRoot $f.Office -Id $script:Id -State 'PARKED' -Now $script:T0
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'state').ok | Should -BeFalse
    }

    It 'stops when the project is not registered (new settings need my approval)' {
        $f = New-Fixture -Unregistered
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'project-registered').ok | Should -BeFalse
        $r.pass | Should -BeFalse
    }

    It 'stops when plan.md is missing a section' {
        $f = New-Fixture -Plan ($script:GoodPlan -replace '(?s)## 驗證與回退.*', '')
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'plan-complete').ok | Should -BeFalse
        (Check $r 'plan-complete').detail | Should -Match '驗證與回退'
    }

    It 'stops when plan.md does not exist' {
        $f = New-Fixture
        Remove-Item -LiteralPath (Join-Path $f.Office 'work' $script:Id 'plan.md')
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        $r.pass | Should -BeFalse
        (Check $r 'plan-complete').ok | Should -BeFalse
    }

    It 'stops when the planned files include a deletion: <line>' -ForEach @(
        @{ line = '- `src/old.txt`：刪除（已不再使用）' }
        @{ line = '- `src/old.txt`：刪掉' }
        @{ line = '- `src/old.txt`：移除整個檔案' }
        @{ line = '- `src/old.txt`: delete' }
        @{ line = '- `src/old.txt`: Removed, replaced by `src/new.txt`' }
    ) {
        $plan = $script:GoodPlan -replace '(## 預計修改的檔案\r?\n)', "`$1$line`n"
        $f = New-Fixture -Plan $plan
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'plan-no-deletion').ok | Should -BeFalse
        (Check $r 'plan-no-deletion').detail | Should -Match 'src/old\.txt'
        $r.pass | Should -BeFalse
    }

    It 'stops when the path is marked （刪除）' {
        $plan = $script:GoodPlan -replace '(## 預計修改的檔案\r?\n)', "`$1- ``src/old.txt``（刪除）`n"
        $f = New-Fixture -Plan $plan
        (Check (Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot) 'plan-no-deletion').ok | Should -BeFalse
    }

    # Plan lines that remove code, not the file.
    It 'does not read removing code as deleting the file: <line>' -ForEach @(
        @{ line = '- `web/src/sorter.ts`：新增。清單的插入、移除、移動純函式' }
        @{ line = '- `web/src/viewer.tsx`：`Viewer` 移除 `window.open`；更新註解' }
        @{ line = '- `web/src/__tests__/page.deleted.test.tsx`（或新增 `page.extra.test.tsx`）：補上一個案例' }
        @{ line = '- `web/src/editor.tsx`：送出成功後寫入或刪除、提示文字。' }
        @{ line = '- `src/reader.py`：移除範圍檢查與用不到的匯入（`:18-19`、`:22`）' }
        @{ line = '- `src/app.py`: remove the unused import' }
    ) {
        $plan = $script:GoodPlan -replace '(## 預計修改的檔案\r?\n)', "`$1$line`n"
        $f = New-Fixture -Plan $plan
        (Check (Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot) 'plan-no-deletion').ok | Should -BeTrue
    }
    It 'does not read deletion words outside the planned files section' {
        $plan = $script:GoodPlan -replace '(## 考慮過但沒採用\r?\n)', "`$1- 刪除 ``src/app.txt`` 重寫：風險太高`n"
        $f = New-Fixture -Plan $plan
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'plan-no-deletion').ok | Should -BeTrue
    }

    It 'stops when an external-system assumption is marked as speculation, and lists each' {
        $plan = $script:GoodPlan -replace '(### 對外部系統的假設\r?\n)', "`$1- 回應會被快取：依據 推測（未驗證）`n- 舊版 API 仍可用：推測`n"
        $f = New-Fixture -Plan $plan
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        $c = Check $r 'plan-no-speculation'
        $c.ok | Should -BeFalse
        $c.detail | Should -Match '2'
        $r.pass | Should -BeFalse
    }

    It 'ignores speculation outside the external-system assumptions' {
        $plan = $script:GoodPlan -replace '(## 選定做法與理由\r?\n)', "`$1- 我推測這樣比較快`n### 尚未驗證的函式庫行為`n- 某函式庫：推測`n"
        $f = New-Fixture -Plan $plan
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'plan-no-speculation').ok | Should -BeTrue
    }

    It 'ends the assumptions section at the next ### heading' {
        $plan = $script:GoodPlan -replace '(## 選定做法與理由)', "### 尚未驗證的函式庫行為`n- 某函式庫：推測`n`n`$1"
        $f = New-Fixture -Plan $plan
        $r = Test-AutopilotG1 -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $f.Autopilot
        (Check $r 'plan-no-speculation').ok | Should -BeTrue
    }
}

Describe 'Test-AutopilotDelivery' {
    BeforeAll {
        # A READY work item with a real worktree: base commit, then the build commit(s) from $Change.
        function New-DeliveryFixture([scriptblock]$Change = {}, [hashtable]$Files = @{}, $ManualTest = @{ value = 'none'; reason = 'unit tests cover it' }, [hashtable]$Hold, [hashtable]$Full, [switch]$NoFull, [string]$JiraKey, [string]$Branch = 'huddle/7-fix') {
            $f = New-Fixture
            $wt = Join-Path $f.Root 'wt'
            New-Item -ItemType Directory -Path $wt -Force | Out-Null
            $null = G $wt init -q -b main
            W (Join-Path $wt 'src/app.txt') "v1`n"
            W (Join-Path $wt 'src/old.txt') "old`n"
            W (Join-Path $wt 'tests/app.test.ts') "describe('app', () => {`n  it('adds', () => {})`n  it('rounds', () => {})`n})`n"
            W (Join-Path $wt 'tests/test_app.py') "def test_adds():`n    pass`n"
            $null = G $wt add -A
            $null = G $wt commit -q -m base
            $base = "$(G $wt rev-parse HEAD)"
            if ($Branch -cne 'main') { $null = G $wt checkout -q -b $Branch }
            & $Change $wt
            foreach ($k in $Files.Keys) { W (Join-Path $wt $k) $Files[$k] }
            $null = G $wt add -A
            $null = G $wt commit -q --allow-empty -m build
            $head = "$(G $wt rev-parse HEAD)"

            foreach ($st in 'BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY') {
                $dec = if ($st -ceq 'BUILDING') { 1 } else { $null }
                $null = Set-OfficeWorkItemState -OfficeRoot $f.Office -Id $script:Id -State $st -DecisionId $dec -Now $script:T0
            }
            $statusPath = Join-Path $f.Office 'work' $script:Id 'status.json'
            $s = Get-Content -Raw -Encoding utf8 -LiteralPath $statusPath | ConvertFrom-Json -AsHashtable
            $s.build = @{ worktree = $wt; branch = $Branch; baseCommit = $base; head = $head }
            if ($JiraKey) { $s.source = @{ jiraKey = $JiraKey } }
            if ($ManualTest) {
                $m = @{} + $ManualTest
                if (-not $m.ContainsKey('head')) { $m.head = $head }
                if ($m['verified'] -and $m['verified']['head'] -ceq 'HEAD') { $m['verified']['head'] = $head }
                $s.manualTest = $m
            }
            if ($Hold) { $h = @{} + $Hold; if ($h['head'] -ceq 'HEAD') { $h['head'] = $head }; $s.autopilotHold = $h }
            Write-Json $statusPath $s

            $work = Join-Path $f.Office 'work' $script:Id
            if (-not $NoFull) {
                $rec = if ($Full) { $Full } else { @{ status = 'passed'; parts = @(@{ name = 'all'; status = 'passed' }) } }
                $rec.id = $script:Id; $rec.tier = 'full'; $rec.head = $head; $rec.base = $base
                Write-Json (Join-Path $work 'test-runs' "$($head.Substring(0, 8))-full.json") $rec
            }
            $f | Add-Member -NotePropertyName Worktree -NotePropertyValue $wt -PassThru
        }
        function Deliver($F, [string[]]$JiraLinks = @()) {
            Test-AutopilotDelivery -OfficeRoot $F.Office -Id $script:Id -Config $F.Config -Autopilot $F.Autopilot -JiraLinks $JiraLinks
        }
        $script:Edit = { param($wt) W (Join-Path $wt 'src/app.txt') "v2`n" }
    }

    It 'passes a READY build that changes code, passed full tests and needs no manual test' {
        $f = New-DeliveryFixture -Change $script:Edit
        $r = Deliver $f
        @($r.checks | Where-Object { -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) | Should -BeNullOrEmpty
        $r.pass | Should -BeTrue
        @($r.checks.name) | Should -Be @('autopilot-enabled', 'project-listed', 'state', 'branch-not-base', 'no-deleted-files', 'no-test-removal', 'manual-test', 'not-held', 'full-tests', 'jira-link')
    }

    It 'stops when the work item is not READY' {
        $f = New-DeliveryFixture -Change $script:Edit
        $null = Set-OfficeWorkItemState -OfficeRoot $f.Office -Id $script:Id -State 'PARKED' -Now $script:T0
        (Check (Deliver $f) 'state').ok | Should -BeFalse
    }

    It 'stops when the branch is the base branch' {
        $f = New-DeliveryFixture -Change $script:Edit -Branch 'main'
        (Check (Deliver $f) 'branch-not-base').ok | Should -BeFalse
    }

    It 'stops when the build deletes a file, and names it' {
        $f = New-DeliveryFixture -Change { param($wt) Remove-Item -LiteralPath (Join-Path $wt 'src/old.txt') }
        $c = Check (Deliver $f) 'no-deleted-files'
        $c.ok | Should -BeFalse
        $c.detail | Should -Match 'src/old\.txt'
    }

    It 'treats a renamed file as a deletion' {
        $f = New-DeliveryFixture -Change { param($wt) $null = G $wt mv src/old.txt src/renamed.txt }
        (Check (Deliver $f) 'no-deleted-files').ok | Should -BeFalse
    }

    It 'stops when a test is <case>' -ForEach @(
        @{ case = 'skipped with it.skip'; file = 'tests/app.test.ts'; text = "describe('app', () => {`n  it.skip('adds', () => {})`n  it('rounds', () => {})`n})`n" }
        @{ case = 'focused with .only'; file = 'tests/app.test.ts'; text = "describe('app', () => {`n  it.only('adds', () => {})`n  it('rounds', () => {})`n})`n" }
        @{ case = 'removed'; file = 'tests/app.test.ts'; text = "describe('app', () => {`n  it('rounds', () => {})`n})`n" }
        @{ case = 'commented out'; file = 'tests/app.test.ts'; text = "describe('app', () => {`n  // it('adds', () => {})`n  it('rounds', () => {})`n})`n" }
        @{ case = 'marked xfail in pytest'; file = 'tests/test_app.py'; text = "import pytest`n@pytest.mark.xfail`ndef test_adds():`n    pass`n" }
        @{ case = 'skipped in pytest'; file = 'tests/test_app.py'; text = "import pytest`n@pytest.mark.skip(reason='later')`ndef test_adds():`n    pass`n" }
        @{ case = 'skipped in Pester'; file = 'tests/x.Tests.ps1'; text = "Describe 'x' {`n  It 'works' -Skip {`n  }`n}`n" }
    ) {
        $f = New-DeliveryFixture -Files @{ $file = $text }
        $c = Check (Deliver $f) 'no-test-removal'
        $c.ok | Should -BeFalse
        $c.detail | Should -Match ([regex]::Escape($file))
    }

    It 'allows adding tests and changing a test body' {
        $f = New-DeliveryFixture -Change {
            param($wt)
            W (Join-Path $wt 'tests/app.test.ts') "describe('app', () => {`n  it('adds', () => { expect(1).toBe(1) })`n  it('rounds', () => {})`n  it('handles empty', () => {})`n})`n"
        }
        (Check (Deliver $f) 'no-test-removal').ok | Should -BeTrue
    }

    It 'allows a skip word in non-test code' {
        $f = New-DeliveryFixture -Change { param($wt) W (Join-Path $wt 'src/app.txt') "items.skip(2)`n" }
        (Check (Deliver $f) 'no-test-removal').ok | Should -BeTrue
    }

    It 'stops when the Tester asks for a manual test and it has not passed' {
        $f = New-DeliveryFixture -Change $script:Edit -ManualTest @{ value = 'required'; reason = '版面要用眼睛看' }
        $c = Check (Deliver $f) 'manual-test'
        $c.ok | Should -BeFalse
        $c.detail | Should -Match '版面要用眼睛看'
    }

    It 'passes a required manual test that my G2 ruling verified for this head' {
        $f = New-DeliveryFixture -Change $script:Edit -ManualTest @{ value = 'required'; reason = 'x'; verified = @{ decision = 4; head = 'HEAD' } }
        $c = Check (Deliver $f) 'manual-test'
        $c.ok | Should -BeTrue
        $c.detail | Should -Match 'G2 #4'
    }

    It 'stops when the verification was for another head' {
        $f = New-DeliveryFixture -Change $script:Edit -ManualTest @{ value = 'required'; reason = 'x'; verified = @{ decision = 4; head = 'abc123' } }
        (Check (Deliver $f) 'manual-test').ok | Should -BeFalse
    }

    It 'stops when the manualTest record is for another head' {
        $f = New-DeliveryFixture -Change $script:Edit -ManualTest @{ value = 'none'; reason = 'x'; head = 'abc123' }
        (Check (Deliver $f) 'manual-test').ok | Should -BeFalse
    }

    It 'stops when there is no manualTest record (fail closed)' {
        $f = New-DeliveryFixture -Change $script:Edit -ManualTest $null
        (Check (Deliver $f) 'manual-test').ok | Should -BeFalse
    }

    It 'stops when I held this build back, but not an earlier one' {
        $f = New-DeliveryFixture -Change $script:Edit -Hold @{ decision = 5; head = 'HEAD'; note = '拖曳會跳動' }
        $c = Check (Deliver $f) 'not-held'
        $c.ok | Should -BeFalse
        $c.detail | Should -Match '拖曳會跳動'
        $g = New-DeliveryFixture -Change $script:Edit -Hold @{ decision = 5; head = 'abc123'; note = 'old' }
        (Check (Deliver $g) 'not-held').ok | Should -BeTrue
    }
    It 'stops when there is no full test record for the head' {
        $f = New-DeliveryFixture -Change $script:Edit -NoFull
        (Check (Deliver $f) 'full-tests').ok | Should -BeFalse
    }

    It 'passes failures that the baseline has too, and skipped parts' {
        $full = @{
            status = 'failed'
            parts = @(@{ name = 'frontend'; status = 'failed' }, @{ name = 'backend'; status = 'skipped' })
            vsBaseline = @{ failedParts = @(@{ name = 'frontend'; comparable = $true; knownFailures = @('a::b'); newFailures = @() }) }
        }
        $f = New-DeliveryFixture -Change $script:Edit -Full $full
        (Check (Deliver $f) 'full-tests').ok | Should -BeTrue
    }

    It 'stops on <case>' -ForEach @(
        @{ case = 'a new failure'; full = @{ status = 'failed'; parts = @(@{ name = 'fe'; status = 'failed' }); vsBaseline = @{ failedParts = @(@{ name = 'fe'; comparable = $true; knownFailures = @(); newFailures = @('x::y') }) } } }
        @{ case = 'a failure that cannot be compared'; full = @{ status = 'failed'; parts = @(@{ name = 'fe'; status = 'failed' }); vsBaseline = @{ failedParts = @(@{ name = 'fe'; comparable = $false; knownFailures = @(); newFailures = @() }) } } }
        @{ case = 'a failure with no baseline'; full = @{ status = 'failed'; parts = @(@{ name = 'fe'; status = 'failed' }) } }
        @{ case = 'a part that did not run'; full = @{ status = 'not-run'; parts = @(@{ name = 'fe'; status = 'not-run' }) } }
        @{ case = 'a record with no parts'; full = @{ status = 'passed'; parts = @() } }
    ) {
        $f = New-DeliveryFixture -Change $script:Edit -Full $full
        (Check (Deliver $f) 'full-tests').ok | Should -BeFalse
    }

    It 'stops when the item came from Jira and the issue does not link the key' {
        $f = New-DeliveryFixture -Change $script:Edit -JiraKey 'SUPDEV-223'
        (Check (Deliver $f -JiraLinks @('SUPDEV-1')) 'jira-link').ok | Should -BeFalse
        (Check (Deliver $f -JiraLinks @('SUPDEV-223')) 'jira-link').ok | Should -BeTrue
    }

    It 'does not ask for a Jira link when the item did not come from Jira' {
        $f = New-DeliveryFixture -Change $script:Edit
        (Check (Deliver $f) 'jira-link').ok | Should -BeTrue
    }

    It 'stops when autopilot is disabled or the project is not listed' {
        $f = New-DeliveryFixture -Change $script:Edit
        $off = [pscustomobject]@{ enabled = $false; projects = @('grp/proj'); maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        (Test-AutopilotDelivery -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $off).pass | Should -BeFalse
        $other = [pscustomobject]@{ enabled = $true; projects = @('x/y'); maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        (Test-AutopilotDelivery -OfficeRoot $f.Office -Id $script:Id -Config $f.Config -Autopilot $other).pass | Should -BeFalse
    }
}

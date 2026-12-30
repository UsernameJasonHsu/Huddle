# Review baseline (SPEC §3.13): the optional `reviewBaselinePath` of config/office.json reaches the
# Builder's plan input and the Security / Reviewer loop input, and a plan written with it must have a
# '## 審查基準' section. Uses throwaway local git repositories in $TestDrive; GitLab is mocked.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Huddle.psm1') -Force
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME') { Set-Item "Env:$v" 'Huddle Test' }
    foreach ($v in 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Set-Item "Env:$v" 'huddle-test@example.invalid' }
    $script:T0 = [datetime]::new(2026, 12, 2, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Id = 'grp-proj-7'
    $script:PlanBody = "# Plan`n## 概要`n## 分析`n## 選定做法與理由`n## 考慮過但沒採用`n無`n## 任務清單`n## 預計修改的檔案`n## 驗證與回退`n"
    $script:Done = "Plan written.`n`n``````yaml`noutcome: done`nsummary: ""plan ready""`nnext: []`n```````n"
    $script:TestReport = "# Test report`n`n## 結果`n通過 3`n`n## 執行的指令`n- pester`n`n## 失敗項目`n無`n`n## 覆蓋率與缺口`n都有`n"

    function G([string]$Repo) {
        $out = & git -C $Repo @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "test git $($args -join ' ') failed: $($out -join "`n")" }
        @($out | ForEach-Object { "$_" })
    }

    function Reply([string]$Outcome, [string]$Report) {
        $r = "Work finished.`n`n"
        if ($Report) { $r += "<!-- huddle:draft:begin -->`n$Report`n<!-- huddle:draft:end -->`n`n" }
        $r + "``````yaml`noutcome: $Outcome`nsummary: ""$Outcome reply""`nnext: []`n```````n"
    }

    # origin -> my clone; office.json registers grp/proj on main. -Baseline: 'none' leaves the key out,
    # 'file' points it at an existing file, 'missing' at a file that is not there.
    function New-Fixture([ValidateSet('none', 'file', 'missing')][string]$Baseline = 'none') {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $origin = Join-Path $root 'origin'
        $repo = Join-Path $root 'mine'
        New-Item -ItemType Directory -Path $origin -Force | Out-Null
        $null = G $origin init -q -b main
        Set-Content -LiteralPath (Join-Path $origin 'app.txt') -Value 'v1'
        $null = G $origin add app.txt
        $null = G $origin commit -q -m init
        $null = & git clone -q $origin $repo 2>&1

        $config = [ordered]@{
            workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
            maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @([ordered]@{ match = 'grp/proj'; repoPath = $repo; baseBranch = 'main'; commands = [ordered]@{ build = $null; test = 'pwsh -c test' } })
        }
        $baselinePath = Join-Path $root 'review-baseline.md'
        if ($Baseline -cne 'none') { $config.reviewBaselinePath = $baselinePath }
        if ($Baseline -ceq 'file') { [IO.File]::WriteAllText($baselinePath, "# 審查基準`n", $script:Utf8) }
        $configPath = Join-Path $root 'office.json'
        [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 6), $script:Utf8)
        [pscustomobject]@{
            Root = $root; Origin = $origin; Repo = $repo; ConfigPath = $configPath; Office = Join-Path $root 'office'
            BaselinePath = $baselinePath; Config = (Get-OfficeConfig -Path $configPath)
        }
    }

    function Write-Config($F, [hashtable]$Extra) {
        $c = Get-Content -Raw -Encoding utf8 -LiteralPath $F.ConfigPath | ConvertFrom-Json -AsHashtable
        foreach ($k in $Extra.Keys) { $c[$k] = $Extra[$k] }
        [IO.File]::WriteAllText($F.ConfigPath, ($c | ConvertTo-Json -Depth 6), $script:Utf8)
    }

    function Register-Item($F, [string]$State) {
        $null = Register-OfficeWorkItem -OfficeRoot $F.Office -ProjectPath 'grp/proj' -Iid 7 -Title 'Fix average' `
            -WebUrl 'https://gitlab.example/grp/proj/-/issues/7' -Now $script:T0
        foreach ($to in 'BRIEFED', 'PLANNED', 'BUILDING') {
            if ((Get-OfficeWorkItem -OfficeRoot $F.Office -Id $script:Id).state -ceq $State) { break }
            $dec = if ($to -ceq 'BUILDING') { 1 } else { $null }
            $null = Set-OfficeWorkItemState -OfficeRoot $F.Office -Id $script:Id -State $to -DecisionId $dec -Now $script:T0
        }
    }

    function Step($F) { Get-OfficeLoopInput -OfficeRoot $F.Office -Id $script:Id -Config $F.Config -Now $script:T0 }

    # BUILDING -> TESTING -> SEC_REVIEW, returning the Builder's and the Tester's inputs on the way.
    function To-SecReview($F) {
        $builder = Step $F
        Set-Content -LiteralPath (Join-Path $builder.worktree.path 'fix.txt') -Value 'fixed'
        $null = G $builder.worktree.path add fix.txt
        $null = G $builder.worktree.path commit -q -m 'change fix.txt'
        $r = Complete-OfficeImplement -OfficeRoot $F.Office -Id $script:Id -ReplyText (Reply 'done') -Config $F.Config -Now $script:T0
        if ($r.State -cne 'TESTING') { throw "setup: expected TESTING, got $($r.State): $($r.Reason)" }
        $tester = Step $F
        $r = Complete-OfficeLoopReview -OfficeRoot $F.Office -Id $script:Id -Agent tester -ReplyText (Reply 'done' $script:TestReport) -Now $script:T0
        if ($r.State -cne 'SEC_REVIEW') { throw "setup: expected SEC_REVIEW, got $($r.State): $($r.Reason)" }
        [pscustomobject]@{ Builder = $builder; Tester = $tester }
    }
}

AfterAll {
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') {
        Remove-Item "Env:$v" -ErrorAction SilentlyContinue
    }
}

Describe 'reviewBaselinePath in the office config' {
    It 'is optional' {
        $f = New-Fixture
        $f.Config.ContainsKey('reviewBaselinePath') | Should -BeFalse
        Get-OfficeReviewBaseline -Config $f.Config | Should -BeNullOrEmpty
    }

    It 'rejects a value that is not a non-empty string' {
        $f = New-Fixture
        foreach ($bad in '', '   ', 5, $true) {
            Write-Config $f @{ reviewBaselinePath = $bad }
            { Get-OfficeConfig -Path $f.ConfigPath } | Should -Throw '*reviewBaselinePath*'
        }
    }

    It 'loads with a path whose file is missing, so a moved file does not break the brief' {
        $f = New-Fixture -Baseline missing
        $f.Config.reviewBaselinePath | Should -Be $f.BaselinePath
    }

    It 'survives a change of the project commands' {
        $f = New-Fixture -Baseline file
        $null = Set-OfficeProjectCommands -ConfigPath $f.ConfigPath -Project 'grp/proj' -Test 'pwsh -c other'
        $c = Get-OfficeConfig -Path $f.ConfigPath
        $c.projects[0].commands.test | Should -Be 'pwsh -c other'
        $c.reviewBaselinePath | Should -Be $f.BaselinePath
    }
}

Describe 'Get-OfficeReviewBaseline' {
    It 'returns the path of an existing file' {
        $f = New-Fixture -Baseline file
        (Get-OfficeReviewBaseline -Config $f.Config).path | Should -Be $f.BaselinePath
    }

    It 'throws, naming the key and the path, when the file is missing' {
        $f = New-Fixture -Baseline missing
        { Get-OfficeReviewBaseline -Config $f.Config } | Should -Throw "*reviewBaselinePath*$([WildcardPattern]::Escape($f.BaselinePath))*"
    }
}

Describe 'Invoke-HuddleTakePrep with a review baseline' {
    BeforeEach {
        Mock -ModuleName Huddle Invoke-GitLabApi {
            , @(@{ title = 'Issue'; web_url = 'https://gitlab.example/grp/proj/-/issues/7'; state = 'opened'; updated_at = '2026-12-01T00:00:00.000Z' })
        }
        function Invoke-Prep($F) {
            Invoke-HuddleTakePrep -Ref 'grp/proj#7' -OfficeRoot $F.Office -WorkItemConfig @{ gitlabHost = 'gitlab.example' } `
                -OfficeConfig $F.Config -Mode take -Now $script:T0
        }
    }

    It 'gives the Builder the path in plan mode' {
        $f = New-Fixture -Baseline file
        Register-Item $f 'BRIEFED'
        $r = Invoke-Prep $f
        $r.action | Should -Be 'run-planner'
        $r.reviewBaseline.path | Should -Be $f.BaselinePath
    }

    It 'gives null when no baseline is configured' {
        $f = New-Fixture
        Register-Item $f 'BRIEFED'
        $r = Invoke-Prep $f
        $r.action | Should -Be 'run-planner'
        $r.Contains('reviewBaseline') | Should -BeTrue
        $r.reviewBaseline | Should -BeNullOrEmpty
    }

    It 'fails before asking for a plan when the configured file is missing' {
        $f = New-Fixture -Baseline missing
        Register-Item $f 'BRIEFED'
        $r = Invoke-Prep $f
        $r.ok | Should -BeFalse
        $r.error | Should -BeLike '*reviewBaselinePath*'
        Get-Content -Raw -Encoding utf8 (Join-Path $f.Office 'work' $script:Id 'thread.md') | Should -Not -Match 'Plan requested'
    }

    It 'does not read the baseline for the Intake' {
        $f = New-Fixture -Baseline missing
        Register-Item $f 'NEW'
        $r = Invoke-Prep $f
        $r.ok | Should -BeTrue
        $r.action | Should -Be 'run-intake'
        $r.reviewBaseline | Should -BeNullOrEmpty
    }
}

Describe 'Complete-OfficePlan with a review baseline' {
    BeforeEach {
        function Complete-Plan($F, [string]$Plan) {
            Register-Item $F 'BRIEFED'
            [IO.File]::WriteAllText((Join-Path $F.Office 'work' $script:Id 'plan.md'), $Plan, $script:Utf8)
            Complete-OfficePlan -OfficeRoot $F.Office -Id $script:Id -ReplyText $script:Done -Config $F.Config -Now $script:T0
        }
    }

    It 'blocks a plan without the 審查基準 section' {
        $r = Complete-Plan (New-Fixture -Baseline file) $script:PlanBody
        $r.Result | Should -Be 'blocked'
        $r.State | Should -Be 'BLOCKED'
        $r.MissingSections | Should -Be '審查基準'
        $r.Reason | Should -BeLike '*審查基準*'
    }

    It 'accepts a plan that has the section' {
        $r = Complete-Plan (New-Fixture -Baseline file) ($script:PlanBody + "## 審查基準`n- B1：不適用，沒有輸出`n")
        $r.Result | Should -Be 'done'
        $r.State | Should -Be 'PLANNED'
    }

    It 'does not ask for the section when no baseline is configured' {
        $r = Complete-Plan (New-Fixture) $script:PlanBody
        $r.Result | Should -Be 'done'
        @($r.MissingSections).Count | Should -Be 0
    }
}

Describe 'Get-OfficeLoopInput with a review baseline' {
    It 'gives the path to Security and the Reviewer, not to the Builder or the Tester' {
        $f = New-Fixture -Baseline file
        Register-Item $f 'BUILDING'
        $before = To-SecReview $f
        $before.Builder.reviewBaseline | Should -BeNullOrEmpty
        $before.Tester.reviewBaseline | Should -BeNullOrEmpty

        $sec = Step $f
        $sec.agent | Should -Be 'security'
        $sec.reviewBaseline.path | Should -Be $f.BaselinePath
        $r = Complete-OfficeLoopReview -OfficeRoot $f.Office -Id $script:Id -Agent security `
            -ReplyText (Reply 'done' "# Security report`n`n## 範圍`nabc..def`n`n## Findings`n`n無`n") -Config $f.Config -Now $script:T0
        $r.State | Should -Be 'REVIEW'
        $rev = Step $f
        $rev.agent | Should -Be 'reviewer'
        $rev.reviewBaseline.path | Should -Be $f.BaselinePath
    }

    It 'gives null to every agent when no baseline is configured' {
        $f = New-Fixture
        Register-Item $f 'BUILDING'
        $null = To-SecReview $f
        $sec = Step $f
        $sec.agent | Should -Be 'security'
        $sec.Contains('reviewBaseline') | Should -BeTrue
        $sec.reviewBaseline | Should -BeNullOrEmpty
    }

    It 'throws before the worktree is created when the configured file is missing' {
        $f = New-Fixture -Baseline missing
        Register-Item $f 'BUILDING'
        { Step $f } | Should -Throw '*reviewBaselinePath*'
        (Get-OfficeWorkItem -OfficeRoot $f.Office -Id $script:Id)['build'] | Should -BeNullOrEmpty
        @(G $f.Repo worktree list --porcelain | Where-Object { $_ -like 'worktree *' }).Count | Should -Be 1
    }
}

Describe 'Agent definitions and the review baseline' {
    BeforeAll {
        function Get-AgentText([string]$Name) { Get-Content -Raw -Encoding utf8 (Join-Path $script:RepoRoot '.claude' 'agents' "$Name.md") }
    }

    It 'the Builder reads reviewBaseline.path in plan mode and documents the 審查基準 section' {
        $t = Get-AgentText builder
        $t | Should -Match 'reviewBaseline\.path'
        $t | Should -Match '(?m)^## 審查基準\s*$'
    }

    It '<_> reads reviewBaseline.path and cites the rule id' -ForEach 'security', 'reviewer' {
        $t = Get-AgentText $_
        $t | Should -Match 'reviewBaseline\.path'
        $t | Should -Match '（B\d+）'
    }

    It 'the Tester is not given the baseline' {
        Get-AgentText tester | Should -Not -Match 'reviewBaseline'
    }
}

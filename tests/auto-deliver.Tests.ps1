# T30: auto-deliver (SPEC §3.14): push and open the MR of a READY work item without asking me, only
# when every check passes. GitLab and git push are scriptblocks here; nothing leaves the machine.

# The -ForEach data below builds drafts while Pester discovers the tests, before BeforeAll runs.
BeforeDiscovery {
    function MrDraft([string]$Title = 'fix: 平均值四捨五入', [string]$Labels = 'bug, backend', [string]$Body) {
        if (-not $Body) { $Body = "> 🤖 AI 起草，開發者已確認`n`n## 變更內容`n改用四捨五入`n`nCloses #7`n" }
        "---`ntitle: $Title`nlabels: $Labels`n---`n$Body"
    }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Autopilot.psm1') -Force
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME') { Set-Item "Env:$v" 'Huddle Test' }
    foreach ($v in 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Set-Item "Env:$v" 'huddle-test@example.invalid' }
    $script:T0 = [datetime]::new(2026, 12, 8, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Id = 'grp-proj-7'
    $script:A1 = '> 🤖 AI 起草，開發者已確認'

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

    function MrDraft([string]$Title = 'fix: 平均值四捨五入', [string]$Labels = 'bug, backend', [string]$Body) {
        if (-not $Body) { $Body = "$($script:A1)`n`n## 變更內容`n改用四捨五入`n`nCloses #7`n" }
        "---`ntitle: $Title`nlabels: $Labels`n---`n$Body"
    }

    # A READY work item that passes Test-AutopilotDelivery, with delivery.json and mr-draft.md as
    # deliver-prep.ps1 and builder-complete.ps1 -Mode mr-draft leave them.
    function New-Fixture([string]$Draft = (MrDraft), [string[]]$KnownLabels = @('bug', 'backend', 'frontend'), [switch]$NoDraft, [switch]$StaleContext) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $config = @{
            workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
            maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @(@{ match = 'grp/proj'; repoPath = (Join-Path $root 'mine'); baseBranch = 'main'; commands = @{ build = $null; test = 'pwsh -c test' } })
        }
        $configPath = Join-Path $root 'office.json'
        Write-Json $configPath $config
        $office = Join-Path $root 'office'
        $null = Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'grp/proj' -Iid 7 -Title 'Fix average' -WebUrl 'https://example.invalid/grp/proj/-/issues/7' -Now $script:T0

        $wt = Join-Path $root 'wt'
        New-Item -ItemType Directory -Path $wt -Force | Out-Null
        $null = G $wt init -q -b main
        W (Join-Path $wt 'src/app.txt') "v1`n"
        $null = G $wt add -A
        $null = G $wt commit -q -m base
        $base = "$(G $wt rev-parse HEAD)"
        $null = G $wt checkout -q -b 'huddle/7-fix'
        W (Join-Path $wt 'src/app.txt') "v2`n"
        $null = G $wt add -A
        $null = G $wt commit -q -m build
        $head = "$(G $wt rev-parse HEAD)"

        foreach ($st in 'BRIEFED', 'PLANNED', 'BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY') {
            $dec = if ($st -ceq 'BUILDING') { 1 } else { $null }
            $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $script:Id -State $st -DecisionId $dec -Now $script:T0
        }
        $work = Join-Path $office 'work' $script:Id
        $statusPath = Join-Path $work 'status.json'
        $s = Get-Content -Raw -Encoding utf8 -LiteralPath $statusPath | ConvertFrom-Json -AsHashtable
        $s.build = @{ worktree = $wt; branch = 'huddle/7-fix'; baseCommit = $base; head = $head }
        $s.manualTest = @{ value = 'none'; reason = 'unit tests'; head = $head; verified = $null }
        Write-Json $statusPath $s
        Write-Json (Join-Path $work 'test-runs' "$($head.Substring(0, 8))-full.json") @{ id = $script:Id; tier = 'full'; head = $head; base = $base; status = 'passed'; parts = @(@{ name = 'all'; status = 'passed' }) }
        $ctxHead = if ($StaleContext) { $base } else { $head }
        Write-Json (Join-Path $work 'delivery.json') @{ labels = $KnownLabels; branch = 'huddle/7-fix'; head = $ctxHead; gitlabHost = 'gitlab.example.invalid'; at = '2026-12-08T09:59:00+08:00' }
        if (-not $NoDraft) { W (Join-Path $work 'mr-draft.md') $Draft }

        [pscustomobject]@{
            Root = $root; Office = $office; Worktree = $wt; Head = $head; Config = (Get-OfficeConfig -Path $configPath)
            Autopilot = [pscustomobject]@{ enabled = $true; projects = @('grp/proj'); jiraProjects = @{}; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
            Calls = [Collections.Generic.List[object]]::new()
        }
    }

    function Run($F, [string]$Id = $script:Id, [object[]]$OpenMrs = @(), [string]$Description = 'Fix it.', [switch]$PushFails, [switch]$MrFails, [switch]$CompleteFails) {
        $calls = $F.Calls
        $openMrs = $OpenMrs; $description = $Description; $pushFails = [bool]$PushFails; $mrFails = [bool]$MrFails; $completeFails = [bool]$CompleteFails
        $readBlock = { param($project, $iid, $branch) @{ description = $description; openMrs = $openMrs } }.GetNewClosure()
        $pushBlock = {
            param($worktree, $branch)
            $calls.Add([pscustomobject]@{ Kind = 'push'; Worktree = $worktree; Branch = $branch })
            if ($pushFails) { throw 'remote rejected' }
        }.GetNewClosure()
        $mrBlock = {
            param($project, $body)
            $calls.Add([pscustomobject]@{ Kind = 'mr'; Project = $project; Body = $body })
            if ($mrFails) { throw 'HTTP 409' }
            @{ iid = 31; web_url = "https://gitlab.example.invalid/$project/-/merge_requests/31" }
        }.GetNewClosure()
        $office = $F.Office
        $completeBlock = {
            param($id)
            $calls.Add([pscustomobject]@{ Kind = 'complete'; Id = $id })
            if ($completeFails) { throw 'MR not found yet' }
            Complete-OfficeDelivery -OfficeRoot $office -Id $id -OpenMrs @([pscustomobject]@{ iid = 31; web_url = 'https://gitlab.example.invalid/grp/proj/-/merge_requests/31'; source_branch = 'huddle/7-fix'; sha = $null }) -Now ([datetime]::new(2026, 12, 8, 10, 0, 0))
        }.GetNewClosure()
        Invoke-AutopilotDeliver -Id $Id -OfficeRoot $F.Office -Config $F.Config -Autopilot $F.Autopilot -JiraHost 'jira.example.invalid' `
            -Read $readBlock -Push $pushBlock -CreateMr $mrBlock -Complete $completeBlock -Now $script:T0
    }

    function Check($Result, [string]$Name) { @($Result.checks | Where-Object name -ceq $Name)[0] }
    function Item($F) { Get-OfficeWorkItem -OfficeRoot $F.Office -Id $script:Id }
}

Describe 'Invoke-AutopilotDeliver' {
    It 'pushes the branch, opens the MR from mr-draft.md, records an autopilot decision and moves to DELIVERED' {
        $f = New-Fixture
        $r = Run $f
        @($r.checks | Where-Object { -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) | Should -BeNullOrEmpty
        $r.ok | Should -BeTrue
        $r.action | Should -Be 'delivered'
        @($f.Calls.Kind) | Should -Be @('push', 'mr', 'complete')
        $f.Calls[0].Worktree | Should -Be $f.Worktree
        $f.Calls[0].Branch | Should -Be 'huddle/7-fix'
        $b = $f.Calls[1].Body
        $f.Calls[1].Project | Should -Be 'grp/proj'
        $b.source_branch | Should -Be 'huddle/7-fix'
        $b.target_branch | Should -Be 'main'
        $b.title | Should -Be 'fix: 平均值四捨五入'
        $b.labels | Should -Be 'bug,backend'
        $b.description | Should -Match 'Closes #7'
        $b.description | Should -Not -Match '^---'
        (Item $f).state | Should -Be 'DELIVERED'

        $d = Get-Content -Raw -Encoding utf8 (Join-Path $f.Office 'work' $script:Id 'decisions' "$($r.decision).json") | ConvertFrom-Json
        $d.gate | Should -Be 'G3'
        $d.kind | Should -Be 'autopilot-deliver'
        $d.ruling.choice | Should -Be 1
        $d.ruling.note | Should -Match 'autopilot'
        $d.context | Should -Match 'full-tests'
        (Item $f).pendingDecision | Should -BeNullOrEmpty
        Test-Path (Join-Path $f.Office 'work' $script:Id 'auto-deliver.json') | Should -BeTrue
    }

    It 'refuses a malformed id without reading anything: <id>' -ForEach @(
        @{ id = '../grp-proj-7' }
        @{ id = 'grp-proj-7; git push' }
        @{ id = 'GRP-PROJ-7' }
    ) {
        $f = New-Fixture
        $r = Run $f -Id $id
        $r.ok | Should -BeFalse
        (Check $r 'id-format').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'refuses, pushes nothing and keeps READY when a delivery check fails' {
        $f = New-Fixture
        $statusPath = Join-Path $f.Office 'work' $script:Id 'status.json'
        $s = Get-Content -Raw -Encoding utf8 -LiteralPath $statusPath | ConvertFrom-Json -AsHashtable
        $s.manualTest.value = 'required'
        Write-Json $statusPath $s
        $r = Run $f
        $r.ok | Should -BeFalse
        $r.action | Should -Be 'refused'
        (Check $r 'manual-test').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
        (Item $f).state | Should -Be 'READY'
        @(Get-ChildItem (Join-Path $f.Office 'work' $script:Id 'decisions') -Filter '*.json' -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'refuses when the MR draft <case>' -ForEach @(
        @{ case = 'is missing'; fixture = @{ NoDraft = $true }; check = 'mr-draft' }
        @{ case = 'has no front matter'; fixture = @{ Draft = 'just a body' }; check = 'mr-draft' }
        @{ case = 'uses an unknown label'; fixture = @{ Draft = (MrDraft -Labels 'bug, made-up') }; check = 'mr-labels' }
        @{ case = 'does not start with the A1 line'; fixture = @{ Draft = (MrDraft -Body "## 變更`nx`n`nCloses #7`n") }; check = 'mr-body' }
        @{ case = 'does not close the issue'; fixture = @{ Draft = (MrDraft -Body "> 🤖 AI 起草，開發者已確認`n`nx`n") }; check = 'mr-body' }
        @{ case = 'was written for another build'; fixture = @{ StaleContext = $true }; check = 'mr-draft-head' }
    ) {
        $f = New-Fixture @fixture
        $r = Run $f
        $r.ok | Should -BeFalse
        (Check $r $check).ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'refuses when the branch already has an open MR' {
        $f = New-Fixture
        $r = Run $f -OpenMrs @(@{ iid = 30; web_url = 'https://x/30'; source_branch = 'huddle/7-fix' })
        (Check $r 'no-open-mr').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'passes the Jira links of the issue description to the delivery check' {
        $f = New-Fixture
        $statusPath = Join-Path $f.Office 'work' $script:Id 'status.json'
        $s = Get-Content -Raw -Encoding utf8 -LiteralPath $statusPath | ConvertFrom-Json -AsHashtable
        $s.source = @{ jiraKey = 'SUPDEV-223' }
        Write-Json $statusPath $s
        (Check (Run $f -Description 'no link') 'jira-link').ok | Should -BeFalse
        $g = New-Fixture
        $s2 = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $g.Office 'work' $script:Id 'status.json') | ConvertFrom-Json -AsHashtable
        $s2.source = @{ jiraKey = 'SUPDEV-223' }
        Write-Json (Join-Path $g.Office 'work' $script:Id 'status.json') $s2
        (Check (Run $g -Description '- Jira：[SUPDEV-223](https://jira.example.invalid/browse/SUPDEV-223)') 'jira-link').ok | Should -BeTrue
    }

    It 'stops at maxDeliveriesPerPass deliveries within 10 minutes' {
        $f = New-Fixture
        W (Join-Path $f.Office 'work' 'grp-proj-6' 'auto-deliver.json') (@{ at = $script:T0.AddMinutes(-3).ToString('yyyy-MM-ddTHH:mm:sszzz'); mrIid = 30 } | ConvertTo-Json)
        $r = Run $f
        (Check $r 'rate-limit').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'blocks the work item and does not open an MR when the push fails' {
        $f = New-Fixture
        $r = Run $f -PushFails
        $r.ok | Should -BeFalse
        $r.action | Should -Be 'blocked'
        $r.reason | Should -Match 'remote rejected'
        @($f.Calls.Kind) | Should -Be @('push')
        (Item $f).state | Should -Be 'BLOCKED'
        (Item $f).resumeTo | Should -Be 'READY'
    }

    It 'blocks the work item and says the branch is pushed when the MR request fails' {
        $f = New-Fixture
        $r = Run $f -MrFails
        $r.action | Should -Be 'blocked'
        $r.reason | Should -Match 'pushed'
        $r.reason | Should -Match 'HTTP 409'
        @($f.Calls.Kind) | Should -Be @('push', 'mr')
        (Item $f).state | Should -Be 'BLOCKED'
    }

    It 'keeps READY and reports the MR when only recording the delivery fails' {
        $f = New-Fixture
        $r = Run $f -CompleteFails
        $r.ok | Should -BeFalse
        $r.action | Should -Be 'opened-not-recorded'
        $r.reason | Should -Match 'deliver-complete.ps1'
        $r.mr.iid | Should -Be 31
        (Item $f).state | Should -Be 'READY'
    }
}

Describe 'auto-deliver.ps1' {
    It 'takes -Id and nothing else' {
        $cmd = Get-Command (Join-Path $script:RepoRoot 'scripts' 'auto-deliver.ps1')
        @($cmd.Parameters.Keys | Where-Object { $_ -notin [Management.Automation.PSCmdlet]::CommonParameters }) | Should -Be @('Id')
    }

    It 'never pushes with -u or --force' {
        $text = Get-Content -Raw -Encoding utf8 (Join-Path $script:RepoRoot 'scripts' 'auto-deliver.ps1')
        $text | Should -Match 'push origin'
        $text | Should -Not -Match 'push\s+(-u|--set-upstream|--force|-f)\b'
        $text | Should -Not -Match '--force-with-lease'
    }
}

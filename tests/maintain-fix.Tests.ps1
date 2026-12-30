# Maintenance fix (SPEC §3.17): the worktree the council's developer works in and the checks that decide
# whether its change is pushed and opened as a merge request. Throwaway git repos in $TestDrive; the
# push, the GitLab calls and the test run are script blocks given by the test.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'MaintainFix.psm1') -Force
    $script:Now = [datetime]::new(2027, 1, 4, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function G([string]$Repo) {
        $out = & git -C $Repo -c user.email=t@example.invalid -c user.name=t @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "test git $($args -join ' ') failed: $($out -join "`n")" }
        $out
    }
    # A clone with a base branch, an office folder and the config that registers it as grp/proj.
    function New-Fixture {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $repo = Join-Path $root 'clone'
        W (Join-Path $repo 'README.md') "# proj`nsee src/old.py`n"
        W (Join-Path $repo 'src/app.py') "import os`n`ndef main():`n    return 1`n"
        W (Join-Path $repo 'src/unused.py') "def nobody_calls_me():`n    return 0`n"
        W (Join-Path $repo 'tests/test_app.py') "def test_main():`n    assert True`n`ndef test_other():`n    assert True`n"
        W (Join-Path $repo '.gitlab-ci.yml') "stages: [test]`n"
        $null = & git -C $repo init -q -b main 2>&1
        $null = G $repo add -A
        $null = G $repo commit -q -m init
        $null = G $repo update-ref refs/remotes/origin/main HEAD
        [pscustomobject]@{
            Root   = $root
            Repo   = $repo
            Office = Join-Path $root 'office'
            Config = @{ workspaceRoot = (Join-Path $root 'ws'); projects = @(@{ match = 'grp/proj'; repoPath = $repo; baseBranch = 'main'; commands = @{ build = $null; test = 'true' } }) }
            Fix    = [pscustomobject]@{ fixProjects = @('grp/proj'); fixKinds = @('docs', 'tests', 'unreferenced-code'); maxCandidates = 3; maxFiles = 30 }
        }
    }
    function Start-Run($F, [scriptblock]$ReadMr = { 'merged' }, [datetime]$At = $script:Now) {
        Start-MaintainFix -OfficeRoot $F.Office -Config $F.Config -FixConfig $F.Fix -ProjectPath 'grp/proj' -ReadMr $ReadMr -NoFetch -Now $At
    }
    function Commit-In([string]$Worktree, [string]$Message) {
        $null = G $Worktree add -A
        $null = G $Worktree commit -q -m $Message
    }
    # Runs the delivery with a passing test run unless -Tests says otherwise; returns the result and
    # what was pushed and requested.
    function Invoke-Deliver($F, $Tests, [switch]$DryRun, [object[]]$OpenMrs = @()) {
        $seen = @{ pushed = @(); body = $null }
        $pass = [pscustomobject]@{ check = [pscustomobject]@{ name = 'full-tests'; ok = $true; detail = 'stub' }; record = $null }
        $run = if ($Tests) { { $Tests }.GetNewClosure() } else { { $pass }.GetNewClosure() }
        $r = Invoke-MaintainFixDeliver -OfficeRoot $F.Office -Config $F.Config -FixConfig $F.Fix -ProjectPath 'grp/proj' -Now $script:Now -DryRun:$DryRun `
            -ReadOpenMrs { $OpenMrs }.GetNewClosure() `
            -Push { param($wt, $branch) $seen.pushed += "$branch" }.GetNewClosure() `
            -CreateMr { param($project, $body) $seen.body = $body; @{ iid = 12; web_url = 'https://gitlab.example.invalid/grp/proj/-/merge_requests/12' } }.GetNewClosure() `
            -RunTests $run
        [pscustomobject]@{ Result = $r; Seen = $seen }
    }
    function Failed($Result) { @($Result.checks | Where-Object { -not $_.ok } | ForEach-Object name) }
}

Describe 'Get-MaintainFixConfig' {
    It 'fixes no project without a file' {
        $c = Get-MaintainFixConfig -Path (Join-Path $TestDrive 'none.json')
        @($c.fixProjects).Count | Should -Be 0
        $c.maxCandidates | Should -Be 3
    }
    It 'reads the committed config/maintain.json' {
        $c = Get-MaintainFixConfig
        @($c.fixKinds | Where-Object { $_ -cnotin 'docs', 'tests', 'unreferenced-code' }).Count | Should -Be 0
        $c.maxFiles | Should -BeGreaterThan 0
    }
    It 'refuses <Name>' -TestCases @(
        @{ Name = 'an unknown key'; Json = '{"fixProjects":[],"push":true}' }
        @{ Name = 'a wildcard project'; Json = '{"fixProjects":["grp/*"]}' }
        @{ Name = 'an unknown kind'; Json = '{"fixKinds":["ci"]}' }
        @{ Name = 'a limit of zero'; Json = '{"maxCandidates":0}' }
    ) {
        $path = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
        W $path $Json
        { Get-MaintainFixConfig -Path $path } | Should -Throw
    }
}

Describe 'Start-MaintainFix' {
    It 'refuses a project that is not in fixProjects and makes nothing' {
        $f = New-Fixture
        $f.Fix.fixProjects = @('grp/other')
        $r = Start-Run $f
        $r.ok | Should -BeFalse
        $r.reason | Should -BeLike '*not in fixProjects*'
        Test-Path (Join-Path $f.Config.workspaceRoot 'worktrees') | Should -BeFalse
    }

    It 'makes a worktree on a new branch at the base and leaves my checkout alone' {
        $f = New-Fixture
        $base = (G $f.Repo rev-parse HEAD)
        $r = Start-Run $f
        $r.action | Should -Be 'started'
        $r.branch | Should -Be 'huddle/maintain-2027-01-04'
        $r.base | Should -Be "$base"
        (G $r.worktree rev-parse --abbrev-ref HEAD) | Should -Be 'huddle/maintain-2027-01-04'
        (G $f.Repo rev-parse --abbrev-ref HEAD) | Should -Be 'main'
        (Get-MaintainFixState -OfficeRoot $f.Office -ProjectPath 'grp/proj')['status'] | Should -Be 'working'
    }

    It 'gives the same run when started twice on a day' {
        $f = New-Fixture
        $first = Start-Run $f
        $again = Start-Run $f
        $again.action | Should -Be 'resumed'
        $again.worktree | Should -Be $first.worktree
    }

    It 'waits while the merge request of the run before is open, and cleans up once it is merged' {
        $f = New-Fixture
        $first = Start-Run $f
        W (Join-Path $first.worktree 'README.md') "# proj`n"
        Commit-In $first.worktree 'docs: drop a dead reference'
        (Invoke-Deliver $f).Result.action | Should -Be 'delivered'

        $week = $script:Now.AddDays(7)
        $open = Start-Run $f { 'opened' } $week
        $open.ok | Should -BeFalse
        $open.reason | Should -BeLike '*!12*still opened*'

        $next = Start-Run $f { 'merged' } $week
        $next.action | Should -Be 'started'
        $next.branch | Should -Be 'huddle/maintain-2027-01-11'
        Test-Path $first.worktree | Should -BeFalse
        @(G $f.Repo branch --list 'huddle/maintain-2027-01-04').Count | Should -Be 0
    }
}

Describe 'Invoke-MaintainFixDeliver' {
    It 'does nothing when no run was started' {
        $f = New-Fixture
        $d = Invoke-Deliver $f
        $d.Result.action | Should -Be 'none'
        $d.Seen.pushed.Count | Should -Be 0
    }

    It 'removes the empty branch when the developer left no commit' {
        $f = New-Fixture
        $r = Start-Run $f
        $d = Invoke-Deliver $f
        $d.Result.action | Should -Be 'nothing'
        $d.Seen.pushed.Count | Should -Be 0
        Test-Path $r.worktree | Should -BeFalse
        @(G $f.Repo branch --list 'huddle/maintain-*').Count | Should -Be 0
    }

    It 'pushes and opens the merge request for a document fix, a test fix and removed code' {
        $f = New-Fixture
        $r = Start-Run $f
        W (Join-Path $r.worktree 'README.md') "# proj`n"
        Commit-In $r.worktree 'docs: drop a dead reference'
        W (Join-Path $r.worktree 'tests/test_app.py') "def test_main():`n    assert 1 == 1`n`ndef test_other():`n    assert True`n"
        Commit-In $r.worktree 'tests: make test_main independent of time'
        Remove-Item (Join-Path $r.worktree 'src/unused.py')
        Commit-In $r.worktree 'remove unused.py, nothing imports it'

        $d = Invoke-Deliver $f
        Failed $d.Result | Should -BeNullOrEmpty
        $d.Result.action | Should -Be 'delivered'
        $d.Seen.pushed | Should -Be @('huddle/maintain-2027-01-04')
        $d.Seen.body.source_branch | Should -Be 'huddle/maintain-2027-01-04'
        $d.Seen.body.target_branch | Should -Be 'main'
        $d.Seen.body.title | Should -Be 'chore: weekly maintenance 2027-01-04'
        ($d.Seen.body.description -split "`n")[0] | Should -Be (Get-OfficeA1Line)
        $d.Seen.body.description | Should -BeLike '*docs: drop a dead reference*'
        $d.Seen.body.description | Should -BeLike '*src/unused.py*'
        $state = Get-MaintainFixState -OfficeRoot $f.Office -ProjectPath 'grp/proj'
        $state['status'] | Should -Be 'delivered'
        $state['mr']['iid'] | Should -Be 12
    }

    It 'refuses <Name> and pushes nothing' -TestCases @(
        @{ Name = 'code that gains a line'; Check = 'code-only-removed'; Change = { param($wt) W (Join-Path $wt 'src/app.py') "import os`nimport sys`n`ndef main():`n    return 1`n" } }
        @{ Name = 'a pipeline file'; Check = 'protected-paths'; Change = { param($wt) W (Join-Path $wt '.gitlab-ci.yml') "stages: []`n" } }
        @{ Name = 'a dependency file'; Check = 'protected-paths'; Change = { param($wt) W (Join-Path $wt 'frontend/package.json') "{}`n" } }
        @{ Name = 'a skipped test'; Check = 'no-test-removal'; Change = { param($wt) W (Join-Path $wt 'tests/test_app.py') "import pytest`n`n@pytest.mark.skip`ndef test_main():`n    assert True`n`ndef test_other():`n    assert True`n" } }
        @{ Name = 'a removed test case'; Check = 'no-test-removal'; Change = { param($wt) W (Join-Path $wt 'tests/test_app.py') "def test_main():`n    assert True`n" } }
        @{ Name = 'a deleted test file'; Check = 'no-test-removal'; Change = { param($wt) Remove-Item (Join-Path $wt 'tests/test_app.py') } }
        @{ Name = 'a hidden character'; Check = 'hidden-characters'; Change = { param($wt) W (Join-Path $wt 'README.md') "# proj$([char]0x202E)`n" } }
    ) {
        $f = New-Fixture
        $r = Start-Run $f
        & $Change $r.worktree
        Commit-In $r.worktree 'change'
        $d = Invoke-Deliver $f
        $d.Result.action | Should -Be 'refused'
        Failed $d.Result | Should -Contain $Check
        $d.Seen.pushed.Count | Should -Be 0
        (Get-MaintainFixState -OfficeRoot $f.Office -ProjectPath 'grp/proj')['status'] | Should -Be 'refused'
        Test-Path $r.worktree | Should -BeTrue
    }

    It 'refuses a kind that fixKinds leaves out' {
        $f = New-Fixture
        $f.Fix.fixKinds = @('docs')
        $r = Start-Run $f
        Remove-Item (Join-Path $r.worktree 'src/unused.py')
        Commit-In $r.worktree 'remove unused.py'
        Failed (Invoke-Deliver $f).Result | Should -Contain 'kinds'
    }

    It 'refuses more commits than maxCandidates' {
        $f = New-Fixture
        $f.Fix.maxCandidates = 1
        $r = Start-Run $f
        W (Join-Path $r.worktree 'README.md') "# proj`n"; Commit-In $r.worktree 'one'
        W (Join-Path $r.worktree 'README.md') "# project`n"; Commit-In $r.worktree 'two'
        Failed (Invoke-Deliver $f).Result | Should -Contain 'commit-count'
    }

    It 'refuses uncommitted work in the worktree' {
        $f = New-Fixture
        $r = Start-Run $f
        W (Join-Path $r.worktree 'README.md') "# proj`n"; Commit-In $r.worktree 'one'
        W (Join-Path $r.worktree 'notes.txt') 'left behind'
        Failed (Invoke-Deliver $f).Result | Should -Contain 'worktree-clean'
    }

    It 'refuses when the tests do not pass, when they cannot run, and when the branch has an open MR' {
        $f = New-Fixture
        $r = Start-Run $f
        W (Join-Path $r.worktree 'README.md') "# proj`n"; Commit-In $r.worktree 'one'
        $fail = [pscustomobject]@{ check = [pscustomobject]@{ name = 'full-tests'; ok = $false; detail = 'be has new failures: t::x' }; record = $null }
        $d = Invoke-Deliver $f -Tests $fail -DryRun
        Failed $d.Result | Should -Be @('full-tests')
        $d = Invoke-Deliver $f -DryRun -OpenMrs @(@{ iid = 3 })
        Failed $d.Result | Should -Be @('no-open-mr')
        $d.Seen.pushed.Count | Should -Be 0
    }

    It 'with -DryRun runs the checks, pushes nothing and leaves the run working' {
        $f = New-Fixture
        $r = Start-Run $f
        W (Join-Path $r.worktree 'README.md') "# proj`n"; Commit-In $r.worktree 'one'
        $d = Invoke-Deliver $f -DryRun
        $d.Result.action | Should -Be 'dry-run: delivered'
        $d.Seen.pushed.Count | Should -Be 0
        (Get-MaintainFixState -OfficeRoot $f.Office -ProjectPath 'grp/proj')['status'] | Should -Be 'working'
    }
}

Describe 'Invoke-MaintainFixTests' {
    It 'runs the test command in the worktree and passes a part that fails at the base too' {
        $f = New-Fixture
        # Fails wherever README.md still names src/old.py, and reports it as a JUnit failure.
        $f.Config.projects[0].commands.test = @(@{ name = 'unit'; junit = 'unit.xml'; paths = @(); run = 'printf ''<testsuite><testcase classname="t" name="known"><failure/></testcase></testsuite>'' > "{junitDir}/unit.xml"; exit 1' })
        $r = Start-Run $f
        Remove-Item (Join-Path $r.worktree 'src/unused.py'); Commit-In $r.worktree 'remove unused.py'
        $state = Get-MaintainFixState -OfficeRoot $f.Office -ProjectPath 'grp/proj'
        $head = "$(G $r.worktree rev-parse HEAD)"
        $t = Invoke-MaintainFixTests -OfficeRoot $f.Office -Config $f.Config -State $state -Head $head
        $t.record.parts[0].status | Should -Be 'failed'
        $t.record.vsBaseline.failedParts[0].knownFailures | Should -Be @('t::known')
        $t.check.ok | Should -BeTrue
    }
}

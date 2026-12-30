# T22: test runs (SPEC §3.12). Part lists in the config, set-project-commands, JUnit reading, and
# Invoke-OfficeTestRun against a throwaway git repository with small bash commands; no real test suite.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'TestRuns.psm1') -Force
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME') { Set-Item "Env:$v" 'Huddle Test' }
    foreach ($v in 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Set-Item "Env:$v" 'huddle-test@example.invalid' }
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Shell = Get-OfficeTestShell

    function G([string]$Repo) {
        $out = & git -C $Repo @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "test git $($args -join ' ') failed: $($out -join "`n")" }
        @($out | ForEach-Object { "$_" })
    }
    function Fwd([string]$Path) { $Path.Replace('\', '/') }

    # A worktree (plain git repo with one commit), an office folder with a work item whose build record
    # points at it, and a config registering grp/proj with the given commands.
    function New-RunFixture([Collections.IDictionary]$Commands) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $wt = Join-Path $root 'wt'
        New-Item -ItemType Directory -Path $wt -Force | Out-Null
        $null = G $wt init -q -b main
        [IO.File]::WriteAllText((Join-Path $wt 'a.txt'), "a`n", $script:Utf8)
        $null = G $wt add a.txt
        $null = G $wt commit -q -m init
        $head = "$(G $wt rev-parse HEAD)".Trim()
        $office = Join-Path $root 'office'
        $id = (Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'grp/proj' -Iid 7 -Title 't' -WebUrl 'https://x/7').id
        $statusPath = Join-Path $office 'work' $id 'status.json'
        $s = Get-Content -Raw $statusPath | ConvertFrom-Json -AsHashtable
        $s.build = [ordered]@{ worktree = $wt; branch = 'huddle/7'; baseCommit = $head; head = $head; repoSnapshot = $null }
        [IO.File]::WriteAllText($statusPath, ($s | ConvertTo-Json -Depth 6), $script:Utf8)
        $config = @{ workspaceRoot = $root; projects = @(@{ match = 'grp/proj'; repoPath = $wt; baseBranch = 'main'; commands = $Commands }) }
        [pscustomobject]@{ Root = $root; Worktree = $wt; Office = $office; Id = $id; Head = $head; Config = $config }
    }

    function Run([pscustomobject]$F, [string]$Tier = 'full', [switch]$Force) {
        Invoke-OfficeTestRun -OfficeRoot $F.Office -Id $F.Id -Config $F.Config -Tier $Tier -Force:$Force -Shell $script:Shell
    }

    $script:JUnitXml = @'
<?xml version="1.0" encoding="UTF-8"?>
<testsuites>
  <testsuite name="s" tests="4">
    <testcase classname="src/a.test.ts" name="adds"/>
    <testcase classname="src/a.test.ts" name="breaks"><failure message="x">boom</failure></testcase>
    <testcase classname="tests.test_b" name="errs"><error message="y"/></testcase>
    <testcase name="later"><skipped/></testcase>
  </testsuite>
</testsuites>
'@
}

Describe 'ConvertTo-OfficeTestParts' {
    It 'treats a string as one part named all' {
        $p = @(ConvertTo-OfficeTestParts 'npm test')
        $p.Count | Should -Be 1
        $p[0].name | Should -Be 'all'
        $p[0].run | Should -Be 'npm test'
        @($p[0].paths).Count | Should -Be 0
        $p[0].junit | Should -BeNullOrEmpty
    }
    It 'returns nothing for null' {
        @(ConvertTo-OfficeTestParts $null).Count | Should -Be 0
    }
    It 'reads a part list' {
        $p = @(ConvertTo-OfficeTestParts @(
                @{ name = 'frontend'; run = 'npx vitest run'; paths = @('frontend/**'); junit = 'frontend.xml' },
                @{ name = 'backend'; run = 'pytest' }))
        $p.Count | Should -Be 2
        $p[0].paths | Should -Be @('frontend/**')
        $p[0].junit | Should -Be 'frontend.xml'
        $p[1].junit | Should -BeNullOrEmpty
    }
    It 'rejects <case>' -ForEach @(
        @{ case = 'an empty list'; v = , @() }
        @{ case = 'a multi-line string'; v = "a`nb" }
        @{ case = 'a part without run'; v = @(@{ name = 'x' }) }
        @{ case = 'an upper-case name'; v = @(@{ name = 'X'; run = 'a' }) }
        @{ case = 'a duplicate name'; v = @(@{ name = 'x'; run = 'a' }, @{ name = 'x'; run = 'b' }) }
        @{ case = 'an unknown key'; v = @(@{ name = 'x'; run = 'a'; shell = 'sh' }) }
        @{ case = 'a junit path with a folder'; v = @(@{ name = 'x'; run = 'a'; junit = 'sub/r.xml' }) }
        @{ case = 'the same junit file twice'; v = @(@{ name = 'x'; run = 'a'; junit = 'r.xml' }, @{ name = 'y'; run = 'b'; junit = 'r.xml' }) }
        @{ case = 'a path leaving the repo'; v = @(@{ name = 'x'; run = 'a'; paths = @('../x') }) }
        @{ case = 'an absolute path'; v = @(@{ name = 'x'; run = 'a'; paths = @('/etc') }) }
    ) {
        { ConvertTo-OfficeTestParts $v } | Should -Throw
    }
}

Describe 'Config and set-project-commands' {
    BeforeEach {
        $script:Cfg = Join-Path $TestDrive "office-$([guid]::NewGuid().ToString('N').Substring(0, 6)).json"
        $c = [ordered]@{
            workspaceRoot = 'C:\ws'; unknownProject = 'auto-clone'; maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @([ordered]@{ match = 'grp/proj'; repoPath = 'C:\r'; baseBranch = 'main'; commands = [ordered]@{ build = $null; test = 'npm test' } })
        }
        [IO.File]::WriteAllText($script:Cfg, ($c | ConvertTo-Json -Depth 8), $script:Utf8)
    }

    It 'rejects a config whose part list is invalid, naming the project' {
        $c = Get-Content -Raw $script:Cfg | ConvertFrom-Json -AsHashtable
        $c.projects[0].commands.test = @(@{ name = 'Bad'; run = 'x' })
        [IO.File]::WriteAllText($script:Cfg, ($c | ConvertTo-Json -Depth 8), $script:Utf8)
        { Get-OfficeConfig -Path $script:Cfg } | Should -Throw "*grp/proj*"
    }
    It 'rejects a multi-line testFast' {
        $c = Get-Content -Raw $script:Cfg | ConvertFrom-Json -AsHashtable
        $c.projects[0].commands.testFast = "a`nb"
        [IO.File]::WriteAllText($script:Cfg, ($c | ConvertTo-Json -Depth 8), $script:Utf8)
        { Get-OfficeConfig -Path $script:Cfg } | Should -Throw '*testFast*'
    }
    It 'sets testFast and a part list, and keeps build' {
        $parts = Join-Path $TestDrive 'parts.json'
        [IO.File]::WriteAllText($parts, '[{"name":"frontend","run":"npx vitest run","paths":["frontend/**"],"junit":"fe.xml"},{"name":"backend","run":"pytest"}]', $script:Utf8)
        $r = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestPartsFile $parts -TestFast 'npx vitest --changed {base}'
        $r.Before.test | Should -Be 'npm test'
        $r.Before.testFast | Should -BeNullOrEmpty
        $cmds = (Get-OfficeConfig -Path $script:Cfg).projects[0].commands
        $cmds.testFast | Should -Be 'npx vitest --changed {base}'
        @($cmds.test).Count | Should -Be 2
        $cmds.test[0].junit | Should -Be 'fe.xml'
        $cmds.test[1].Contains('paths') | Should -BeFalse
        $cmds.Contains('build') | Should -BeTrue
    }
    It 'keeps commands.preview when another command changes, and sets or clears it' {
        $pv = Join-Path $TestDrive 'pv.json'
        [IO.File]::WriteAllText($pv, '{"start":"docker run -d x","stop":"docker stop x","url":"http://localhost:5174"}', $script:Utf8)
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -PreviewFile $pv
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestFast 'quick'
        (Get-OfficeConfig -Path $script:Cfg).projects[0].commands.preview.url | Should -Be 'http://localhost:5174'
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -ClearPreview
        (Get-OfficeConfig -Path $script:Cfg).projects[0].commands.Contains('preview') | Should -BeFalse
    }
    It 'clears testFast without writing the key' {
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestFast 'quick'
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -ClearTestFast
        (Get-OfficeConfig -Path $script:Cfg).projects[0].commands.Contains('testFast') | Should -BeFalse
    }
    It 'sets testIgnore from comma-separated patterns, keeps it when another command changes, and clears it' {
        $r = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestIgnore 'docs/**, *.md', 'docs/**'
        @($r.Before.testIgnore).Count | Should -Be 0
        @($r.After.testIgnore) | Should -Be @('docs/**', '*.md')
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestFast 'quick'
        $cmds = (Get-OfficeConfig -Path $script:Cfg).projects[0].commands
        @($cmds.testIgnore) | Should -Be @('docs/**', '*.md')
        $cmds.test | Should -Be 'npm test'
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -ClearTestIgnore
        (Get-OfficeConfig -Path $script:Cfg).projects[0].commands.Contains('testIgnore') | Should -BeFalse
    }
    It 'keeps a single testIgnore pattern as a list in the file' {
        $null = Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestIgnore 'docs/**'
        (Get-Content -Raw $script:Cfg | ConvertFrom-Json -AsHashtable).projects[0].commands.testIgnore -is [array] | Should -BeTrue
    }
    It 'refuses a testIgnore pattern that matches every file, leaves the repo, or is not a list' {
        { Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestIgnore '**' } | Should -Throw '*every file*'
        { Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestIgnore '**/*' } | Should -Throw '*every file*'
        { Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestIgnore '../x' } | Should -Throw '*invalid path pattern*'
        { Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestIgnore 'docs/**' -ClearTestIgnore } | Should -Throw '*not both*'
        (Get-OfficeConfig -Path $script:Cfg).projects[0].commands.Contains('testIgnore') | Should -BeFalse
        $c = Get-Content -Raw $script:Cfg | ConvertFrom-Json -AsHashtable
        $c.projects[0].commands.testIgnore = 'docs/**'
        [IO.File]::WriteAllText($script:Cfg, ($c | ConvertTo-Json -Depth 8), $script:Utf8)
        { Get-OfficeConfig -Path $script:Cfg } | Should -Throw '*grp/proj*testIgnore*'
    }
    It 'refuses -Test together with -TestPartsFile' {
        { Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -Test 'a' -TestPartsFile 'x.json' } | Should -Throw '*one of*'
    }
    It 'refuses an invalid part list and leaves the config as it was' {
        $parts = Join-Path $TestDrive 'bad-parts.json'
        [IO.File]::WriteAllText($parts, '[{"name":"x"}]', $script:Utf8)
        { Set-OfficeProjectCommands -ConfigPath $script:Cfg -Project 'grp/proj' -TestPartsFile $parts } | Should -Throw
        (Get-OfficeConfig -Path $script:Cfg).projects[0].commands.test | Should -Be 'npm test'
    }
}

Describe 'Read-OfficeJUnit and part status' {
    It 'lists failed and errored test cases and counts skipped ones' {
        $f = Join-Path $TestDrive 'r.xml'
        [IO.File]::WriteAllText($f, $script:JUnitXml, $script:Utf8)
        $j = Read-OfficeJUnit -Path $f
        $j.tests | Should -Be 4
        $j.failed | Should -Be 2
        $j.skipped | Should -Be 1
        $j.failures | Should -Be @('src/a.test.ts::breaks', 'tests.test_b::errs')
    }
    It 'refuses a DTD' {
        $f = Join-Path $TestDrive 'dtd.xml'
        [IO.File]::WriteAllText($f, '<?xml version="1.0"?><!DOCTYPE x [<!ENTITY e "v">]><testsuites/>', $script:Utf8)
        { Read-OfficeJUnit -Path $f } | Should -Throw
    }
    It '<exit> with junit=<has>, written=<written> is <want>' -ForEach @(
        @{ exit = 0; has = $true; written = $false; want = 'passed' }
        @{ exit = 1; has = $true; written = $true; want = 'failed' }
        @{ exit = 1; has = $true; written = $false; want = 'not-run' }
        @{ exit = 1; has = $false; written = $false; want = 'failed' }
    ) {
        Get-OfficeTestPartStatus -ExitCode $exit -HasJunit $has -JunitWritten $written | Should -Be $want
    }
}

Describe 'Resolve-OfficeTestCommand' {
    It 'replaces {base} and {junitDir}' {
        $sha = 'a' * 40
        Resolve-OfficeTestCommand -Command 'x --changed {base} --out {junitDir}/r.xml' -Base $sha -JunitDir 'C:\o\junit' |
            Should -Be "x --changed $sha --out C:/o/junit/r.xml"
    }
    It 'refuses a base that is not a full sha' {
        { Resolve-OfficeTestCommand -Command 'x {base}' -Base 'main; rm -rf /' } | Should -Throw
    }
    It 'refuses a JUnit folder with shell characters' {
        { Resolve-OfficeTestCommand -Command 'x {junitDir}' -JunitDir 'C:\a b\$(x)' } | Should -Throw
    }
    It 'leaves other braces alone' {
        Resolve-OfficeTestCommand -Command 'echo ${HOME}' | Should -Be 'echo ${HOME}'
    }
    It 'quotes {changedFiles} and strips the prefix of {changedFiles:<prefix>}' {
        $files = 'backend/app.py', 'frontend/src/a b.tsx', 'frontend/src/c.ts'
        Resolve-OfficeTestCommand -Command 'x {changedFiles}' -ChangedFiles $files |
            Should -Be "x 'backend/app.py' 'frontend/src/a b.tsx' 'frontend/src/c.ts'"
        Resolve-OfficeTestCommand -Command 'vitest related {changedFiles:frontend/}' -ChangedFiles $files |
            Should -Be "vitest related 'src/a b.tsx' 'src/c.ts'"
    }
    It 'gives an empty string when no file is under the prefix' {
        Resolve-OfficeTestCommand -Command 'x {changedFiles:docs/};' -ChangedFiles @('a.txt') | Should -Be 'x ;'
    }
    It 'refuses a changed file with a quote in its name' {
        { Resolve-OfficeTestCommand -Command 'x {changedFiles}' -ChangedFiles @("a'b.ts") } | Should -Throw
    }
}

Describe 'Baseline (T25)' {
    BeforeAll {
        function JUnit([string[]]$Failing) {
            $cases = ($Failing | ForEach-Object { "<testcase classname=""t"" name=""$_""><failure/></testcase>" }) -join ''
            "<?xml version=""1.0""?><testsuites><testsuite>$cases<testcase classname=""t"" name=""ok""/></testsuite></testsuites>"
        }
    }

    It 'runs at the base in a throwaway worktree, saves the record and reuses it' {
        $count = Fwd (Join-Path $TestDrive "bl-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = "echo run >> '$count'; cat a.txt" }
        $r = Invoke-OfficeBaselineRun -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell
        $r.status | Should -Be 'passed'
        $r.recordPath | Should -Be (Join-Path $f.Root 'baselines' "grp-proj-$($f.Head.Substring(0, 8)).json")
        Test-Path -LiteralPath ($r.recordPath -replace '\.json$', '') | Should -BeFalse
        @(G $f.Worktree worktree list).Count | Should -Be 1
        (Invoke-OfficeBaselineRun -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell).cached | Should -BeTrue
        @(Get-Content $count).Count | Should -Be 1
    }

    It 'is not reused after the command changed' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        $null = Invoke-OfficeBaselineRun -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell
        $f.Config.projects[0].commands.test = 'true; true'
        Get-OfficeBaselineRecord -Config $f.Config -ProjectPath 'grp/proj' -Base $f.Head | Should -BeNullOrEmpty
    }

    It 'tells failures already there at the base from new ones' {
        $f = New-RunFixture @{ build = $null; test = @(@{ name = 'all'; run = 'cp r.xml {junitDir}/r.xml; exit 1'; junit = 'r.xml' }) }
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'r.xml'), (JUnit 'old'), $script:Utf8)
        $null = G $f.Worktree add r.xml
        $null = G $f.Worktree commit -q -m base
        $base = "$(G $f.Worktree rev-parse HEAD)".Trim()
        $statusPath = Join-Path $f.Office 'work' $f.Id 'status.json'
        $s = Get-Content -Raw $statusPath | ConvertFrom-Json -AsHashtable
        $s.build.baseCommit = $base
        [IO.File]::WriteAllText($statusPath, ($s | ConvertTo-Json -Depth 6), $script:Utf8)
        $bl = Invoke-OfficeBaselineRun -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell
        $bl.parts[0].junit.failures | Should -Be @('t::old')
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'r.xml'), (JUnit 'old', 'new'), $script:Utf8)
        $null = G $f.Worktree commit -q -am head
        $r = Run $f
        $cmp = $r.vsBaseline.failedParts[0]
        $cmp.comparable | Should -BeTrue
        $cmp.knownFailures | Should -Be @('t::old')
        $cmp.newFailures | Should -Be @('t::new')
    }

    It 'gives no comparison without a baseline' {
        $f = New-RunFixture @{ build = $null; test = 'exit 1' }
        (Run $f).vsBaseline | Should -BeNullOrEmpty
    }
}

Describe 'Diff base after a merge of the base branch' {
    BeforeAll {
        # The fixture's repo with the build on its own branch: base B on main, the item's commit on
        # huddle/7, then main moves on with M (a file of its own, with a BOM inside the text).
        function New-MergeFixture([Collections.IDictionary]$Commands) {
            $f = New-RunFixture $Commands
            $null = G $f.Worktree checkout -q -b huddle/7
            [IO.File]::WriteAllText((Join-Path $f.Worktree 'mine.txt'), "mine`n", $script:Utf8)
            $null = G $f.Worktree add mine.txt
            $null = G $f.Worktree commit -q -m mine
            $null = G $f.Worktree checkout -q main
            [IO.File]::WriteAllText((Join-Path $f.Worktree 'theirs.txt'), "x$([char]0xFEFF)y`n", $script:Utf8)
            $null = G $f.Worktree add theirs.txt
            $null = G $f.Worktree commit -q -m theirs
            $f | Add-Member -NotePropertyName Main -NotePropertyValue "$(G $f.Worktree rev-parse HEAD)".Trim()
            $null = G $f.Worktree checkout -q huddle/7
            $f
        }
        function Set-Head([pscustomobject]$F) {
            $statusPath = Join-Path $F.Office 'work' $F.Id 'status.json'
            $s = Get-Content -Raw $statusPath | ConvertFrom-Json -AsHashtable
            $s.build.head = "$(G $F.Worktree rev-parse HEAD)".Trim()
            [IO.File]::WriteAllText($statusPath, ($s | ConvertTo-Json -Depth 6), $script:Utf8)
        }
    }

    It 'stays at the base commit while the branch has not merged the moved base branch' {
        $f = New-MergeFixture @{ build = $null; test = 'true' }
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch 'main' | Should -Be $f.Head
    }

    It 'moves to the merged base-branch commit after a merge, also for an explicit head' {
        $f = New-MergeFixture @{ build = $null; test = 'true' }
        $null = G $f.Worktree merge -q --no-ff main -m merge
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch 'main' | Should -Be $f.Main
        $head = "$(G $f.Worktree rev-parse HEAD)".Trim()
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch 'main' -Head $head | Should -Be $f.Main
    }

    It 'counts MERGE_HEAD during an unfinished merge' {
        $f = New-MergeFixture @{ build = $null; test = 'true' }
        $null = G $f.Worktree merge -q --no-ff --no-commit main
        Test-Path -LiteralPath (Join-Path $f.Worktree '.git' 'MERGE_HEAD') | Should -BeTrue
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch 'main' | Should -Be $f.Main
    }

    It 'gives the base commit without a base branch, for an unknown branch, and for a tip on the base branch' {
        $f = New-MergeFixture @{ build = $null; test = 'true' }
        $null = G $f.Worktree merge -q --no-ff main -m merge
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch $null | Should -Be $f.Head
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch 'nope' | Should -Be $f.Head
        Get-OfficeDiffBase -Worktree $f.Worktree -BaseCommit $f.Head -BaseBranch 'main' -Head $f.Main | Should -Be $f.Head
    }

    It 'leaves what the merge brought in out of the hidden-character scan and {changedFiles}' {
        $f = New-MergeFixture @{ build = $null; test = 'echo {changedFiles}' }
        $null = G $f.Worktree merge -q --no-ff main -m merge
        Set-Head $f
        $s = Get-OfficeWorkItem -OfficeRoot $f.Office -Id $f.Id
        $diffBase = Get-OfficeBuildDiffBase -Item $s -Config $f.Config
        $diffBase | Should -Be $f.Main
        @(Get-OfficeHiddenCharacters -Worktree $f.Worktree -Base $f.Head -Head $s.build.head).Count | Should -Be 1
        @(Get-OfficeHiddenCharacters -Worktree $f.Worktree -Base $diffBase -Head $s.build.head).Count | Should -Be 0
        $r = Run $f 'fast'
        $r.base | Should -Be $f.Main
        $log = Get-Content -Raw -LiteralPath $r.parts[0].log
        $log | Should -Match 'mine\.txt'
        $log | Should -Not -Match 'theirs\.txt'
    }

    It 'compares with the base commit''s baseline, marked as a fallback, until the merged commit has one' {
        $f = New-MergeFixture @{ build = $null; test = 'exit 1' }
        $null = Invoke-OfficeBaselineRun -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell
        $null = G $f.Worktree merge -q --no-ff main -m merge
        Set-Head $f
        $r = Run $f
        $r.vsBaseline.base | Should -Be $f.Head
        $r.vsBaseline.fallback | Should -BeTrue
        $bl = Invoke-OfficeBaselineRun -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell
        $bl.base | Should -Be $f.Main
        $again = Run $f
        $again.cached | Should -BeTrue
        $again.vsBaseline.base | Should -Be $f.Main
        $again.vsBaseline.fallback | Should -BeFalse
    }
}

Describe 'Preview' {
    It 'starts and stops the preview from the worktree with {worktree} and {id}' {
        $out = Fwd (Join-Path $TestDrive "pv-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = 'true'; preview = @{ start = "cat a.txt > '$out'; echo {id} {worktree} >> '$out'"; stop = "echo stop >> '$out'"; url = 'http://localhost:5174' } }
        $r = Invoke-OfficePreview -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell
        $r.action | Should -Be 'started'
        $r.url | Should -Be 'http://localhost:5174'
        (Get-Content $out) | Should -Be @('a', "$($f.Id) $(Fwd $f.Worktree)")
        (Invoke-OfficePreview -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Stop -Shell $script:Shell).action | Should -Be 'stopped'
        (Get-Content $out)[-1] | Should -Be 'stop'
    }
    It 'does nothing for a project without a preview' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        (Invoke-OfficePreview -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell).action | Should -Be 'none'
    }
    It 'fails when the start command fails' {
        $f = New-RunFixture @{ build = $null; test = 'true'; preview = @{ start = 'echo port busy; exit 3'; stop = 'true'; url = 'http://localhost:1' } }
        { Invoke-OfficePreview -OfficeRoot $f.Office -Id $f.Id -Config $f.Config -Shell $script:Shell } | Should -Throw '*port busy*'
    }
    It 'rejects an invalid preview setting' {
        { ConvertTo-OfficePreview @{ start = 'a'; stop = 'b'; url = 'not a url' } } | Should -Throw
        { ConvertTo-OfficePreview @{ start = 'a'; url = 'http://x' } } | Should -Throw
    }
}

Describe 'Select-OfficeTestParts (T24)' {
    BeforeAll {
        $script:Parts = @(
            [ordered]@{ name = 'frontend'; run = 'a'; paths = @('frontend/**'); junit = $null },
            [ordered]@{ name = 'backend'; run = 'b'; paths = @('backend/**', 'setup.cfg'); junit = $null },
            [ordered]@{ name = 'lint'; run = 'c'; paths = @(); junit = $null })
    }
    It 'skips the parts whose paths no changed file is under' {
        $s = Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('frontend/src/a.tsx', 'frontend/src/__tests__/a.test.tsx')
        @($s.Skip) | Should -Be @('backend')
    }
    It 'runs everything when a changed file is under no part''s paths' {
        $s = Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('frontend/src/a.tsx', 'docker-compose.yml')
        $s.Skip.Count | Should -Be 0
        $s.Reason | Should -Match 'docker-compose.yml'
    }
    It 'runs everything when nothing changed or no part has paths' {
        (Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @()).Skip.Count | Should -Be 0
        (Select-OfficeTestParts -Parts @([ordered]@{ name = 'all'; run = 'x'; paths = @() }) -ChangedFiles @('x')).Skip.Count | Should -Be 0
    }
    It 'runs no part, not even one without paths, when every changed file is ignored' {
        $s = Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('docs/a.md', 'docs/sub/b.md') -Ignore @('docs/**')
        @($s.Skip | Sort-Object) | Should -Be @('backend', 'frontend', 'lint')
        $s.Reason | Should -Match 'all 2 changed file\(s\) are under commands.testIgnore'
        $s.SkipReason | Should -Match 'testIgnore'
        $one = @([ordered]@{ name = 'all'; run = 'x'; paths = @() })
        @((Select-OfficeTestParts -Parts $one -ChangedFiles @('README.md') -Ignore @('*.md')).Skip) | Should -Be @('all')
    }
    It 'leaves ignored files out and lets the other changed files decide' {
        $s = Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('docs/a.md', 'frontend/src/a.tsx') -Ignore @('docs/**')
        @($s.Skip) | Should -Be @('backend')
        $s.Reason | Should -Match '1 changed file\(s\) under commands.testIgnore left out'
        $s.SkipReason | Should -Be 'no changed file under its paths'
        $all = Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('docs/a.md', 'docker-compose.yml') -Ignore @('docs/**')
        $all.Skip.Count | Should -Be 0
        $all.Reason | Should -Match 'docker-compose.yml'
    }
    It 'changes nothing without ignore patterns, when none matches, or when nothing changed' {
        (Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('docs/a.md')).Skip.Count | Should -Be 0
        (Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('docs/a.md') -Ignore @('wiki/**')).Reason | Should -Match "under no part's paths \(docs/a.md\): all parts run$"
        (Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @() -Ignore @('docs/**')).Skip.Count | Should -Be 0
    }
    It 'matches a pattern without wildcards as a file or a folder, and * within one segment' {
        (Select-OfficeTestParts -Parts $script:Parts -ChangedFiles @('setup.cfg')).Skip | Should -Contain 'frontend'
        $p = @([ordered]@{ name = 'top'; run = 'x'; paths = @('*.md') }, [ordered]@{ name = 'rest'; run = 'y'; paths = @('docs/**') })
        @((Select-OfficeTestParts -Parts $p -ChangedFiles @('README.md')).Skip) | Should -Be @('rest')
        (Select-OfficeTestParts -Parts $p -ChangedFiles @('docs/x/README.md')).Skip | Should -Contain 'top'
    }
}

Describe 'Get-OfficeChangedFiles' {
    It 'lists committed, uncommitted and untracked changes since the base, without deleted files' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'b.txt'), "b`n", $script:Utf8)
        $null = G $f.Worktree add b.txt
        $null = G $f.Worktree commit -q -m b
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'a.txt'), "changed`n", $script:Utf8)
        New-Item -ItemType Directory -Path (Join-Path $f.Worktree 'sub') | Out-Null
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'sub' 'new.ts'), "n`n", $script:Utf8)
        Get-OfficeChangedFiles -Worktree $f.Worktree -Base $f.Head | Should -Be @('a.txt', 'b.txt', 'sub/new.ts')
        $null = G $f.Worktree rm -q b.txt
        Get-OfficeChangedFiles -Worktree $f.Worktree -Base $f.Head | Should -Be @('a.txt', 'sub/new.ts')
    }
}

Describe 'Invoke-OfficeTestRun' {
    It 'runs each part with its own exit code, so a failing part is not hidden by a later one' {
        $f = New-RunFixture @{ build = $null; test = @(@{ name = 'one'; run = 'echo first; exit 3' }, @{ name = 'two'; run = 'echo second' }) }
        $r = Run $f
        $r.status | Should -Be 'failed'
        $r.parts[0].status | Should -Be 'failed'
        $r.parts[0].exitCode | Should -Be 3
        $r.parts[1].status | Should -Be 'passed'
        (Get-Content -Raw $r.parts[0].log) | Should -Match 'first'
        $r.head | Should -Be $f.Head
        $r.cached | Should -BeFalse
    }
    It 'runs the parts at the same time, keeps their order, and gives each its own duration' {
        $f = New-RunFixture @{ build = $null; test = @(@{ name = 'slow'; run = 'sleep 3; date +%s%N > slow-end.txt; echo a; exit 2' }, @{ name = 'quick'; run = 'pwd -W > where.txt; echo b' }, @{ name = 'also'; run = 'date +%s%N > also-start.txt; sleep 3; echo c' }) }
        $r = Run $f
        # The last part started before the first one ended.
        [decimal](Get-Content (Join-Path $f.Worktree 'also-start.txt')) | Should -BeLessThan ([decimal](Get-Content (Join-Path $f.Worktree 'slow-end.txt')))
        @($r.parts | ForEach-Object { $_.name }) | Should -Be @('slow', 'quick', 'also')
        @($r.parts | ForEach-Object { $_.status }) | Should -Be @('failed', 'passed', 'passed')
        $r.parts[0].exitCode | Should -Be 2
        $r.parts[0].durationSec | Should -BeGreaterThan 2.5
        $r.parts[1].durationSec | Should -BeLessThan 2.5
        (Get-Content -Raw $r.parts[2].log) | Should -Match 'c'
        (Get-Content -Raw (Join-Path $f.Worktree 'where.txt')).Trim().TrimEnd('/') | Should -Be (Fwd $f.Worktree).TrimEnd('/')
    }
    It 'runs the parts one after the other with HUDDLE_TEST_SERIAL=1' {
        $f = New-RunFixture @{ build = $null; test = @(@{ name = 'one'; run = 'sleep 2; date +%s%N > one.txt' }, @{ name = 'two'; run = 'date +%s%N > two.txt; exit 5' }) }
        $env:HUDDLE_TEST_SERIAL = '1'
        try { $r = Run $f } finally { Remove-Item Env:HUDDLE_TEST_SERIAL }
        [decimal](Get-Content (Join-Path $f.Worktree 'two.txt')) | Should -BeGreaterThan ([decimal](Get-Content (Join-Path $f.Worktree 'one.txt')))
        $r.parts[1].exitCode | Should -Be 5
    }
    It 'runs from the worktree and replaces {base}' {
        $out = Fwd (Join-Path $TestDrive "base-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = "cat a.txt > '$out' && echo {base} >> '$out'" }
        $r = Run $f
        $r.status | Should -Be 'passed'
        (Get-Content $out) | Should -Be @('a', $f.Head)
    }
    It 'reads the JUnit file a part writes to {junitDir}' {
        $xml = Join-Path $TestDrive 'src.xml'
        [IO.File]::WriteAllText($xml, $script:JUnitXml, $script:Utf8)
        $f = New-RunFixture @{ build = $null; test = @(@{ name = 'fe'; run = "cp '$(Fwd $xml)' {junitDir}/fe.xml; exit 1"; junit = 'fe.xml' }) }
        $r = Run $f
        $r.parts[0].status | Should -Be 'failed'
        $r.parts[0].junit.failures | Should -Contain 'src/a.test.ts::breaks'
    }
    It 'marks a part not-run when its command fails without writing the JUnit file' {
        $f = New-RunFixture @{ build = $null; test = @(@{ name = 'be'; run = 'echo "compose: file not found" >&2; exit 14'; junit = 'be.xml' }) }
        $r = Run $f
        $r.status | Should -Be 'not-run'
        $r.parts[0].status | Should -Be 'not-run'
        (Get-Content -Raw $r.parts[0].log) | Should -Match 'file not found'
    }
    It 'reuses the record for the same HEAD and command without running again' {
        $count = Fwd (Join-Path $TestDrive "count-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = "echo run >> '$count'" }
        $first = Run $f
        $second = Run $f
        $first.cached | Should -BeFalse
        $second.cached | Should -BeTrue
        $second.recordPath | Should -Be $first.recordPath
        @(Get-Content $count).Count | Should -Be 1
    }
    It 'runs again with -Force' {
        $count = Fwd (Join-Path $TestDrive "count-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = "echo run >> '$count'" }
        $null = Run $f
        (Run $f -Force).cached | Should -BeFalse
        @(Get-Content $count).Count | Should -Be 2
    }
    It 'runs again when the command changed' {
        $count = Fwd (Join-Path $TestDrive "count-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = "echo run >> '$count'" }
        $null = Run $f
        $f.Config.projects[0].commands.test = "echo run >> '$count'; true"
        (Run $f).cached | Should -BeFalse
        @(Get-Content $count).Count | Should -Be 2
    }
    It 'runs again after a new commit' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        $first = Run $f
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'b.txt'), "b`n", $script:Utf8)
        $null = G $f.Worktree add b.txt
        $null = G $f.Worktree commit -q -m b
        $second = Run $f
        $second.cached | Should -BeFalse
        $second.head | Should -Not -Be $first.head
    }
    It 'does not cache a run in a dirty worktree' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'scratch.txt'), "x`n", $script:Utf8)
        $r = Run $f
        $r.cacheable | Should -BeFalse
        $r.recordPath | Should -Match 'uncached\.json$'
        (Run $f).cached | Should -BeFalse
    }
    It 'does not cache a run that leaves files in the worktree' {
        $f = New-RunFixture @{ build = $null; test = 'touch leftover.txt' }
        $r = Run $f
        $r.cleanAfter | Should -BeFalse
        $r.cacheable | Should -BeFalse
    }
    It 'skips a full part whose paths the change does not touch, and fast ignores paths (T24)' {
        $f = New-RunFixture @{ build = $null; test = @(
                @{ name = 'web'; run = 'true'; paths = @('web/**') },
                @{ name = 'api'; run = 'exit 5'; paths = @('a.txt', 'api/**') }) }
        New-Item -ItemType Directory -Path (Join-Path $f.Worktree 'web') | Out-Null
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'web' 'x.ts'), "x`n", $script:Utf8)
        $null = G $f.Worktree add web/x.ts
        $null = G $f.Worktree commit -q -m web
        $full = Run $f
        $full.status | Should -Be 'passed'
        ($full.parts | Where-Object name -eq 'api').status | Should -Be 'skipped'
        ($full.parts | Where-Object name -eq 'web').status | Should -Be 'passed'
        $full.selection | Should -Match 'api'
        (Run $f -Tier fast).status | Should -Be 'failed'
    }
    It 'passes the changed files to a command that asks for them' {
        $out = Fwd (Join-Path $TestDrive "changed-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = 'true'; testFast = "printf '%s\n' {changedFiles} > '$out'" }
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'a.txt'), "changed`n", $script:Utf8)
        $r = Run $f -Tier fast
        $r.status | Should -Be 'passed'
        Get-Content $out | Should -Be @('a.txt')
    }
    It 'full runs nothing for a change under testIgnore only, records why, and runs again once the list changes' {
        $out = Fwd (Join-Path $TestDrive "ign-$([guid]::NewGuid().ToString('N').Substring(0, 6)).txt")
        $f = New-RunFixture @{ build = $null; test = "echo ran >> '$out'"; testIgnore = @('docs/**') }
        New-Item -ItemType Directory -Path (Join-Path $f.Worktree 'docs') | Out-Null
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'docs' 'design.md'), "d`n", $script:Utf8)
        $null = G $f.Worktree add docs
        $null = G $f.Worktree commit -q -m docs
        $r = Run $f
        $r.status | Should -Be 'passed'
        $r.parts[0].status | Should -Be 'skipped'
        $r.parts[0].reason | Should -Match 'testIgnore'
        $r.selection | Should -Match 'no part runs'
        Test-Path -LiteralPath $out | Should -BeFalse
        (Run $f).cached | Should -BeTrue
        (Run $f 'fast').parts[0].status | Should -Be 'passed'
        @(Get-Content $out).Count | Should -Be 1
        $f.Config.projects[0].commands.Remove('testIgnore')
        $again = Run $f
        $again.cached | Should -BeFalse
        $again.parts[0].status | Should -Be 'passed'
        @(Get-Content $out).Count | Should -Be 2
    }
    It 'full still runs when a file outside testIgnore changed too' {
        $f = New-RunFixture @{ build = $null; test = 'true'; testIgnore = @('docs/**') }
        New-Item -ItemType Directory -Path (Join-Path $f.Worktree 'docs') | Out-Null
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'docs' 'design.md'), "d`n", $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $f.Worktree 'a.txt'), "changed`n", $script:Utf8)
        $null = G $f.Worktree add -A
        $null = G $f.Worktree commit -q -m both
        $r = Run $f
        $r.parts[0].status | Should -Be 'passed'
        $r.selection | Should -Match '1 changed file\(s\) under commands.testIgnore left out'
    }
    It 'fast runs testFast as one part named fast' {
        $f = New-RunFixture @{ build = $null; test = 'exit 1'; testFast = 'true' }
        $r = Run $f -Tier fast
        $r.status | Should -Be 'passed'
        $r.parts[0].name | Should -Be 'fast'
    }
    It 'fast runs commands.test when testFast is null, and keeps its own record' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        $fast = Run $f -Tier fast
        $full = Run $f -Tier full
        $fast.parts[0].name | Should -Be 'all'
        $full.cached | Should -BeFalse
        $fast.recordPath | Should -Not -Be $full.recordPath
    }
    It 'refuses a project without a test command' {
        $f = New-RunFixture @{ build = $null; test = $null }
        { Run $f } | Should -Throw '*commands.test is null*'
    }
    It 'refuses a work item without a worktree' {
        $f = New-RunFixture @{ build = $null; test = 'true' }
        $statusPath = Join-Path $f.Office 'work' $f.Id 'status.json'
        $s = Get-Content -Raw $statusPath | ConvertFrom-Json -AsHashtable
        $s.build = $null
        [IO.File]::WriteAllText($statusPath, ($s | ConvertTo-Json -Depth 6), $script:Utf8)
        { Run $f } | Should -Throw '*no worktree*'
    }
}

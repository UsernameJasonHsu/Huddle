# Weekly maintenance report (SPEC §3.17): what it reads from the office's test records, a clone and
# GitLab pipelines, and the note it writes. Office folders and a git repo in $TestDrive; no GitLab.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Maintain.psm1') -Force
    $script:Now = [datetime]::new(2026, 12, 28, 9, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function New-Root { $r = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8)); New-Item -ItemType Directory $r | Out-Null; $r }
    # One full test record of grp/proj#<iid>, finished $DaysAgo days ago.
    function Add-Run([string]$Office, [int]$Iid, [string]$Head, [int]$DaysAgo = 1, [object[]]$Parts, $Vs) {
        $r = @{ id = "grp-proj-$Iid"; tier = 'full'; head = $Head; finishedAt = $script:Now.AddDays(-$DaysAgo).ToString('o'); parts = $Parts }
        if ($Vs) { $r.vsBaseline = $Vs }
        W (Join-Path $Office 'work' "grp-proj-$Iid" 'test-runs' "$Head-full.json") ($r | ConvertTo-Json -Depth 8)
    }
    function Part([string]$Name, [string]$Status, $Seconds) { @{ name = $Name; status = $Status; durationSec = $Seconds } }
    function Vs([string]$Part, [string[]]$Known = @(), [string[]]$New = @()) {
        @{ base = ('a' * 40); failedParts = @(@{ name = $Part; comparable = $true; knownFailures = $Known; newFailures = $New }) }
    }
    function New-Repo([hashtable]$Files) {
        $repo = New-Root
        foreach ($k in $Files.Keys) { W (Join-Path $repo $k) $Files[$k] }
        $null = & git -C $repo init -q -b main 2>&1
        $null = & git -C $repo -c user.email=t@example.invalid -c user.name=t add -A 2>&1
        $null = & git -C $repo -c user.email=t@example.invalid -c user.name=t commit -q -m init 2>&1
        $null = & git -C $repo update-ref refs/remotes/origin/main HEAD 2>&1
        $repo
    }
}

Describe 'Get-MaintainTestSignals' {
    It 'finds tests failing at the base and tests failing across work items' {
        $office = Join-Path (New-Root) 'office'
        Add-Run $office 1 '11111111' 5 @((Part 'be' 'failed' 100)) (Vs 'be' @('t::old') @('t::flaky'))
        Add-Run $office 2 '22222222' 3 @((Part 'be' 'failed' 300), (Part 'fe' 'passed' 50)) (Vs 'be' @('t::base') @('t::flaky'))
        Add-Run $office 3 '33333333' 2 @((Part 'be' 'passed' 200), (Part 'fe' 'skipped' $null))
        Add-Run $office 4 '44444444' 1 @((Part 'be' 'not-run' $null)) (Vs 'be' @() @('t::mine'))
        Add-Run $office 5 '55555555' 60 @((Part 'be' 'failed' 9999)) (Vs 'be' @('t::ancient'))
        W (Join-Path $office 'work' 'grp-proj2-1' 'test-runs' 'x-full.json') '{"finishedAt":"2026-12-27T00:00:00","parts":[{"name":"other","status":"failed"}]}'
        $t = Get-MaintainTestSignals -OfficeRoot $office -ProjectPath 'grp/proj' -Days 30 -Now $script:Now
        $t.records | Should -Be 4
        $t.items | Should -Be 4
        # The newest record with a baseline is #4, which has no known failure.
        @($t.failsAtBase).Count | Should -Be 0
        @($t.acrossItems).test | Should -Be @('t::flaky')
        $t.acrossItems[0].items | Should -Be 2
        $be = $t.parts | Where-Object name -ceq 'be'
        $be.runs | Should -Be 4
        $be.failed | Should -Be 2
        $be.notRun | Should -Be 1
        $be.medianSeconds | Should -Be 200
        ($t.parts | Where-Object name -ceq 'fe').runs | Should -Be 1
        @($t.parts | Where-Object name -ceq 'other').Count | Should -Be 0
    }

    It 'takes the base failures from the newest record that compared with a baseline' {
        $office = Join-Path (New-Root) 'office'
        Add-Run $office 1 '11111111' 5 @((Part 'be' 'failed' 1)) (Vs 'be' @('t::old'))
        Add-Run $office 2 '22222222' 2 @((Part 'be' 'failed' 1)) (Vs 'be' @('t::a', 't::b'))
        Add-Run $office 3 '33333333' 1 @((Part 'be' 'passed' 1))
        $t = Get-MaintainTestSignals -OfficeRoot $office -ProjectPath 'grp/proj' -Now $script:Now
        @($t.failsAtBase).test | Should -Be @('t::a', 't::b')
    }

    It 'is empty without an office folder' {
        $t = Get-MaintainTestSignals -OfficeRoot (Join-Path (New-Root) 'office') -ProjectPath 'grp/proj' -Now $script:Now
        $t.records | Should -Be 0
        @($t.parts).Count | Should -Be 0
    }
}

Describe 'Get-MaintainExcludedTests' {
    It 'reads the files a test command leaves out, per part' {
        $project = @{ commands = @{ test = @(
            @{ name = 'fe'; run = 'npx vitest run --exclude src/a.test.ts --exclude src/b.test.tsx --reporter=default' }
            @{ name = 'be'; run = "pytest tests/ --ignore=tests/slow --deselect tests/t.py::test_x -q" }
        ) } }
        $x = @(Get-MaintainExcludedTests -Project $project)
        @($x | Where-Object part -ceq 'fe').path | Should -Be @('src/a.test.ts', 'src/b.test.tsx')
        @($x | Where-Object part -ceq 'be').path | Should -Be @('tests/slow', 'tests/t.py::test_x')
        @(Get-MaintainExcludedTests -Project @{ commands = @{ test = 'pwsh -c test' } }).Count | Should -Be 0
        @(Get-MaintainExcludedTests -Project @{ commands = @{ test = $null } }).Count | Should -Be 0
    }
}

Describe 'reading the clone' {
    BeforeAll {
        $script:Repo = New-Repo @{
            'src/app.ts' = "export const a = 1`n"
            'backend/app/main.py' = "x = 1`n"
            'src/__tests__/a.test.ts' = "it('works', () => {})`nit.skip('later', () => {})`n"
            'backend/tests/test_x.py' = "import pytest`n@pytest.mark.skip(reason='x')`ndef test_a(): pass`n"
            'src/notes.ts' = "// it.skip( in a comment of a file that is not a test`n"
            'docs/guide.md' = "See ``src/app.ts`` and ``app/main.py`` and ``src/gone.ts:12``.`nFolder ``backend/app`` is fine, ``reports/SupportDesk_YYYY-MM-DD.md`` is a pattern, ``../sibling/other.md`` is relative.`n``````bash`ncat ``src/in-a-fence.ts```n```````n"
            'CHANGELOG.md' = "Removed ``src/removed-long-ago.ts``.`n"
            '.claude/skills/x/SKILL.md' = "Uses ``tools/not-here.py``.`n"
        }
    }

    It 'lists skipped tests in test files only' {
        $s = Get-MaintainSkippedTests -RepoPath $script:Repo -Ref 'origin/main'
        $s.count | Should -Be 2
        $s.files | Should -Be 2
        @($s.hits.file | Sort-Object) | Should -Be @('backend/tests/test_x.py', 'src/__tests__/a.test.ts')
        ($s.hits | Where-Object file -like '*.ts').line | Should -Be 2
    }

    It 'lists the paths a document names that the tree does not have' {
        $d = Get-MaintainDocRefs -RepoPath $script:Repo -Ref 'origin/main'
        $d.docs | Should -Be 1
        $d.count | Should -Be 1
        $d.missing[0].doc | Should -Be 'docs/guide.md'
        $d.missing[0].path | Should -Be 'src/gone.ts'
        $d.missing[0].line | Should -Be 1
        $d.byDoc[0].count | Should -Be 1
    }

    It 'fails clearly on a ref the clone does not have' {
        { Get-MaintainDocRefs -RepoPath $script:Repo -Ref 'origin/nope' } | Should -Throw '*ls-tree*'
    }
}

Describe 'Get-MaintainCi' {
    It 'summarizes finished pipelines and the jobs of the newest successful one' {
        $calls = [Collections.Generic.List[string]]::new()
        $api = {
            param($Endpoint)
            $calls.Add($Endpoint)
            if ($Endpoint -match '/pipelines\?') { return , @(@{ id = 3; status = 'running' }, @{ id = 2; status = 'failed'; created_at = 'b' }, @{ id = 1; status = 'success'; created_at = 'a' }) }
            if ($Endpoint -match '/pipelines/2$') { return , @(@{ duration = 300 }) }
            if ($Endpoint -match '/pipelines/1$') { return , @(@{ duration = 100 }) }
            if ($Endpoint -match '/pipelines/1/jobs') { return , @(@{ name = 'lint'; stage = 'test'; duration = 10.04 }, @{ name = 'sast'; stage = 'test'; duration = 80.5 }, @{ name = 'manual'; stage = 'deploy'; duration = $null }) }
            throw "unexpected $Endpoint"
        }.GetNewClosure()
        $c = Get-MaintainCi -GitLabHost 'h' -ProjectPath 'grp/proj' -BaseBranch 'main' -Api $api
        $c.pipelines | Should -Be 2
        $c.failed | Should -Be 1
        $c.medianSeconds | Should -Be 200
        $c.maxSeconds | Should -Be 300
        $c.newest | Should -Be 1
        @($c.jobs.name) | Should -Be @('sast', 'lint')
        $calls[0] | Should -BeLike 'projects/grp%2Fproj/pipelines?ref=main*'
    }
}

Describe 'the report' {
    BeforeAll {
        $script:Root = New-Root
        $script:Office = Join-Path $script:Root 'office'
        $script:Vault = Join-Path $script:Root 'vault'; New-Item -ItemType Directory $script:Vault | Out-Null
        $repo = New-Repo @{ 'src/app.ts' = "x`n"; 'README.md' = "See ``src/missing.ts``.`n" }
        $configPath = Join-Path $script:Root 'office.json'
        W $configPath (@{
            workspaceRoot = (Join-Path $script:Root 'ws'); unknownProject = 'auto-clone'; maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @(@{ match = 'grp/proj'; repoPath = $repo; baseBranch = 'main'; commands = @{ build = $null; test = 'vitest run --exclude src/a.test.ts' } })
        } | ConvertTo-Json -Depth 6)
        $script:Config = Get-OfficeConfig -Path $configPath
        Add-Run $script:Office 1 '11111111' 1 @((Part 'test' 'failed' 40)) (Vs 'test' @('t::base'))
    }

    It 'collects every part and reports what it could not read' {
        $r = Get-MaintainReport -OfficeRoot $script:Office -Config $script:Config -WorkItemConfig @{ gitlabHost = 'h' } -ProjectPath 'grp/proj' -NoCi -Now $script:Now
        $r.slug | Should -Be 'grp-proj'
        $r.date | Should -Be '2026-12-28'
        $r.commit | Should -Match '^[0-9a-f]{40}$'
        @($r.tests.failsAtBase).Count | Should -Be 1
        @($r.excluded).Count | Should -Be 1
        $r.docs.count | Should -Be 1
        $r.ci | Should -BeNullOrEmpty
        @($r.errors).Count | Should -Be 0
        { Get-MaintainReport -OfficeRoot $script:Office -Config $script:Config -WorkItemConfig @{ gitlabHost = 'h' } -ProjectPath 'grp/unknown' -NoCi } | Should -Throw '*not a registered project*'
    }

    It 'saves the numbers and the note, and compares with the report before' {
        $before = Get-MaintainReport -OfficeRoot $script:Office -Config $script:Config -WorkItemConfig @{ gitlabHost = 'h' } -ProjectPath 'grp/proj' -NoCi -Now $script:Now.AddDays(-7)
        $first = Save-MaintainReport -OfficeRoot $script:Office -Report $before -VaultPath $script:Vault
        $first.comparedWith | Should -BeNullOrEmpty
        $now = Get-MaintainReport -OfficeRoot $script:Office -Config $script:Config -WorkItemConfig @{ gitlabHost = 'h' } -ProjectPath 'grp/proj' -NoCi -Now $script:Now
        $s = Save-MaintainReport -OfficeRoot $script:Office -Report $now -VaultPath $script:Vault -Notes "- ``src/app.ts`` 看起來沒人用"
        $s.comparedWith | Should -Be '2026-12-21'
        $s.json | Should -Be (Join-Path $script:Office 'maintenance' 'grp-proj' '2026-12-28.json')
        (Get-Content -Raw $s.json | ConvertFrom-Json).project | Should -Be 'grp/proj'
        $s.note | Should -Be (Join-Path $script:Vault 'maintenance' '2026-12-28-grp-proj.md')
        $text = Get-Content -Raw -Encoding utf8 $s.note
        $text | Should -Match 'type: maintenance-report'
        $text | Should -Match '基底分支本身就失敗的測試：1'
        $text | Should -Match 't::base'
        $text | Should -Match '測試指令排除的檔案：1'
        $text | Should -Match 'src/missing\.ts'
        $text | Should -Match '比較對象：2026-12-21'
        $text | Should -Match '與上次相同'
        $text | Should -Match '候選，沒有量測'
        $text | Should -Match '看起來沒人用'
    }

    It 'writes no note without a vault and refuses a vault that is not there' {
        $r = Get-MaintainReport -OfficeRoot $script:Office -Config $script:Config -WorkItemConfig @{ gitlabHost = 'h' } -ProjectPath 'grp/proj' -NoCi -Now $script:Now
        (Save-MaintainReport -OfficeRoot $script:Office -Report $r).note | Should -BeNullOrEmpty
        { Save-MaintainReport -OfficeRoot $script:Office -Report $r -VaultPath (Join-Path $script:Root 'no-vault') } | Should -Throw '*does not exist*'
    }
}

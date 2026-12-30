# scripts/Council.psm1 and the two /huddle-scout scripts: which assigned work items wait for the
# council, and the note it leaves. Throwaway office folders in $TestDrive; no GitLab.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Council.psm1') -Force
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Now = [datetime]::new(2026, 12, 28, 11, 0, 0)

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function New-Assigned([string]$Office, [object[]]$Items, [datetime]$At = $script:Now.AddMinutes(-5)) {
        W (Join-Path $Office 'assigned.json') (@{ fetchedAt = ([DateTimeOffset]$At).ToString('o'); items = @($Items) } | ConvertTo-Json -Depth 5)
    }
    function New-Item7([string]$Ref = 'grp/proj#7', [string]$Updated = '2026-12-20T01:00:00.0000000+00:00') {
        @{ id = '1'; reference = $Ref; title = "Title of $Ref"; webUrl = "https://example.invalid/$Ref"; updatedAt = $Updated; severity = 'x' }
    }
    function New-Fixture([int]$MaxActiveBuilds = 1) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $configPath = Join-Path $root 'office.json'
        W $configPath (@{
                workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
                maxAutoRounds = 3; maxActiveBuilds = $MaxActiveBuilds; retentionDays = 30
                projects = @(@{ match = 'grp/proj'; repoPath = $root; baseBranch = 'main'; commands = @{ build = $null; test = $null } })
            } | ConvertTo-Json -Depth 6)
        [pscustomobject]@{ Root = $root; Office = (Join-Path $root 'office'); ConfigPath = $configPath; Config = (Get-OfficeConfig -Path $configPath) }
    }
    function New-Report([hashtable]$Change = @{}) {
        $r = @{ verdict = 'take'; summary = 'Small and clear.'; mode = 'teammates'; members = @('team-architect', 'team-skeptic')
            scope = @('Only the list page'); acceptance = @('The list shows borders') }
        foreach ($k in $Change.Keys) { $r[$k] = $Change[$k] }
        $r
    }
    # A work item of the office in BUILDING: it holds the one build slot.
    function Add-Building($F, [int]$Iid) {
        $null = Register-OfficeWorkItem -OfficeRoot $F.Office -ProjectPath 'grp/proj' -Iid $Iid -Title 'x' -WebUrl 'https://example.invalid/x' -Now $script:Now
        $id = "grp-proj-$Iid"
        foreach ($st in 'BRIEFED', 'PLANNED') { $null = Set-OfficeWorkItemState -OfficeRoot $F.Office -Id $id -State $st -Now $script:Now }
        $d = New-OfficeDecision -OfficeRoot $F.Office -Id $id -Gate 'G1' -Kind 'g1' -Question 'q' -Options @('approve', 'park') -Now $script:Now
        $null = Resolve-OfficeDecision -OfficeRoot $F.Office -Id $id -DecisionId $d -Choice 1 -Now $script:Now
        $null = Set-OfficeWorkItemState -OfficeRoot $F.Office -Id $id -State 'BUILDING' -DecisionId $d -Now $script:Now
    }
}

Describe 'Get-CouncilNext' {
    It 'is stale and empty without office/assigned.json' {
        $f = New-Fixture
        $n = Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Now $script:Now
        $n.stale | Should -BeTrue
        @($n.waiting).Count | Should -Be 0
        @($n.next).Count | Should -Be 0
    }
    It 'lists what the office has not taken and gives the first undiscussed ones' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7 'grp/proj#7'), (New-Item7 'grp/proj#8'), (New-Item7 'grp/other#2'), @{ reference = 'no number' })
        $null = Register-OfficeWorkItem -OfficeRoot $f.Office -ProjectPath 'grp/proj' -Iid 7 -Title 'x' -WebUrl 'https://example.invalid/x' -Now $script:Now
        $n = Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Now $script:Now
        $n.stale | Should -BeFalse
        @($n.waiting).ref | Should -Be @('grp/proj#8', 'grp/other#2')
        @($n.next).ref | Should -Be @('grp/proj#8')
        $n.next[0].id | Should -Be 'grp-proj-8'
        $n.next[0].lineFree | Should -BeTrue
        $n.next[0].repoPath | Should -Be $f.Root
        $n.waiting[1].repoPath | Should -BeNullOrEmpty
        @((Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Max 5 -Now $script:Now).next).Count | Should -Be 2
    }
    It 'gives nothing to discuss while the list is older than 30 minutes' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7)) -At $script:Now.AddMinutes(-45)
        $n = Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Now $script:Now
        $n.stale | Should -BeTrue
        @($n.waiting).Count | Should -Be 1
        @($n.next).Count | Should -Be 0
    }
    It 'skips an item with a note, and brings it back when its issue changed after the note' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7))
        $null = Save-CouncilNote -OfficeRoot $f.Office -Config $f.Config -Ref 'grp/proj#7' -Report (New-Report) -Now $script:Now
        $n = Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Now $script:Now
        $n.waiting[0].discussed | Should -BeTrue
        $n.waiting[0].verdict | Should -Be 'take'
        @($n.next).Count | Should -Be 0

        New-Assigned $f.Office @((New-Item7 -Updated '2026-12-27T09:00:00.0000000+00:00'))
        $n = Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Now $script:Now
        $n.waiting[0].discussed | Should -BeFalse
        @($n.next).ref | Should -Be @('grp/proj#7')
    }
    It 'says when the build line has no free slot' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7 'grp/proj#9'))
        Add-Building $f 3
        $n = Get-CouncilNext -OfficeRoot $f.Office -Config $f.Config -Now $script:Now
        $n.line.work.active | Should -Be 1
        $n.line.work.free | Should -Be 0
        $n.next[0].lineFree | Should -BeFalse
    }
}

Describe 'Save-CouncilNote' {
    It 'writes office/council/<id>.json with the title and time of the list, not of the report' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7))
        $saved = Save-CouncilNote -OfficeRoot $f.Office -Config $f.Config -Ref 'grp/proj#7' -Report (New-Report) -Now $script:Now
        $saved.path | Should -Be (Join-Path $f.Office 'council' 'grp-proj-7.json')
        $note = Get-Content -Raw -LiteralPath $saved.path | ConvertFrom-Json -AsHashtable -DateKind String
        $note.ref | Should -Be 'grp/proj#7'
        $note.title | Should -Be 'Title of grp/proj#7'
        $note.issueUpdatedAt | Should -Be '2026-12-20T01:00:00.0000000+00:00'
        $note.verdict | Should -Be 'take'
        $note.route | Should -Be 'line'
        $note.scope | Should -Be @('Only the list page')
        @($note.questions).Count | Should -Be 0
        $note.members | Should -Be @('team-architect', 'team-skeptic')
        Test-Path -LiteralPath (Join-Path $f.Office 'work') | Should -BeFalse
    }
    It 'routes to line-full when the lane has no free build slot' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7 'grp/proj#9'))
        Add-Building $f 3
        $saved = Save-CouncilNote -OfficeRoot $f.Office -Config $f.Config -Ref 'grp/proj#9' -Report (New-Report) -Now $script:Now
        $saved.note.route | Should -Be 'line-full'
        $saved.note.line.active | Should -Be 1
    }
    It 'cuts a long line and folds white space' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7))
        $saved = Save-CouncilNote -OfficeRoot $f.Office -Config $f.Config -Ref 'grp/proj#7' -Report (New-Report @{ summary = "a`n  b " + ('x' * 400) }) -Now $script:Now
        $saved.note.summary.Length | Should -Be 301
        $saved.note.summary | Should -BeLike 'a b x*'
    }
    It 'refuses <case>' -ForEach @(
        @{ case = 'an item that is not assigned'; ref = 'grp/proj#99'; change = @{}; like = '*not in office/assigned.json*' }
        @{ case = 'an unknown verdict'; ref = 'grp/proj#7'; change = @{ verdict = 'build' }; like = '*verdict must be*' }
        @{ case = 'an unknown mode'; ref = 'grp/proj#7'; change = @{ mode = 'alone' }; like = '*mode must be*' }
        @{ case = 'an empty summary'; ref = 'grp/proj#7'; change = @{ summary = '  ' }; like = '*summary is empty*' }
        @{ case = 'no members'; ref = 'grp/proj#7'; change = @{ members = @() }; like = '*members must list*' }
        @{ case = 'an unknown key'; ref = 'grp/proj#7'; change = @{ state = 'BUILDING' }; like = '*Unknown report key*' }
        @{ case = 'ask without a question'; ref = 'grp/proj#7'; change = @{ verdict = 'ask' }; like = "*needs at least one line in questions*" }
        @{ case = 'too many lines'; ref = 'grp/proj#7'; change = @{ risks = @(1..9 | ForEach-Object { "r$_" }) }; like = '*at most 8*' }
    ) {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7))
        { Save-CouncilNote -OfficeRoot $f.Office -Config $f.Config -Ref $ref -Report (New-Report $change) -Now $script:Now } | Should -Throw $like
        Test-Path -LiteralPath (Join-Path $f.Office 'council') | Should -BeFalse
    }
    It 'refuses an item the office has taken' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7))
        $null = Register-OfficeWorkItem -OfficeRoot $f.Office -ProjectPath 'grp/proj' -Iid 7 -Title 'x' -WebUrl 'https://example.invalid/x' -Now $script:Now
        { Save-CouncilNote -OfficeRoot $f.Office -Config $f.Config -Ref 'grp/proj#7' -Report (New-Report) -Now $script:Now } | Should -Throw '*already a work item*'
    }
}

Describe 'council-next.ps1 and council-record.ps1' {
    It 'print JSON, and a bad report is ok: false with nothing written' {
        $f = New-Fixture
        New-Assigned $f.Office @((New-Item7)) -At (Get-Date).AddMinutes(-1)
        $next = (& pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'council-next.ps1') -OfficeRoot $f.Office -ConfigPath $f.ConfigPath) -join "`n" | ConvertFrom-Json
        $next.ok | Should -BeTrue
        @($next.next).ref | Should -Be @('grp/proj#7')

        $bad = Join-Path $f.Root 'bad.json'; W $bad (New-Report @{ verdict = 'build' } | ConvertTo-Json)
        $r = (& pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'council-record.ps1') -Ref 'grp/proj#7' -Report $bad -OfficeRoot $f.Office -ConfigPath $f.ConfigPath) -join "`n" | ConvertFrom-Json
        $r.ok | Should -BeFalse
        $r.error | Should -BeLike '*verdict must be*'

        $good = Join-Path $f.Root 'good.json'; W $good (New-Report @{ verdict = 'ask'; questions = @('Which page?') } | ConvertTo-Json)
        $r = (& pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'council-record.ps1') -Ref 'grp/proj#7' -Report $good -OfficeRoot $f.Office -ConfigPath $f.ConfigPath) -join "`n" | ConvertFrom-Json
        $r.ok | Should -BeTrue
        $r.verdict | Should -Be 'ask'
        $r.route | Should -Be 'line'
        Test-Path -LiteralPath $r.path | Should -BeTrue
    }
}

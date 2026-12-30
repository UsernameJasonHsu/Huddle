# Obsidian vault export (SPEC §3.15): the page of one work item, the config key, the export by hand, and
# the retention pass that must not delete what it could not export. Local git repositories and an office
# folder in $TestDrive; no GitLab.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME') { Set-Item "Env:$v" 'Huddle Test' }
    foreach ($v in 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Set-Item "Env:$v" 'huddle-test@example.invalid' }
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Id = 'grp-proj-7'
    $script:Delivered = [datetime]::new(2026, 10, 1, 10, 0, 0)
    $script:Now = [datetime]::new(2026, 11, 10, 10, 0, 0)

    function G([string]$Repo) {
        $out = & git -C $Repo @args 2>&1
        if ($LASTEXITCODE -ne 0) { throw "test git $($args -join ' ') failed: $($out -join "`n")" }
        @($out | ForEach-Object { "$_" })
    }
    function Save([string]$Path, [string]$Text) {
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }

    # A DELIVERED work item whose branch has one commit of its own and one merge of main.
    function New-Fixture([switch]$NoVault) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $repo = Join-Path $root 'repo'
        $null = New-Item -ItemType Directory -Path $repo -Force
        $null = G $repo init -q -b main
        Save (Join-Path $repo 'app.txt') 'v1'
        $null = G $repo add .
        $null = G $repo commit -q -m init
        $base = @(G $repo rev-parse HEAD)[0]
        $null = G $repo checkout -q -b huddle/7-fix
        Save (Join-Path $repo 'src/修正.txt') 'fixed'
        $null = G $repo add .
        $null = G $repo commit -q -m fix
        $null = G $repo checkout -q main
        Save (Join-Path $repo 'other.txt') 'someone else'
        $null = G $repo add .
        $null = G $repo commit -q -m other
        $null = G $repo checkout -q huddle/7-fix
        $null = G $repo merge -q --no-edit main
        $head = @(G $repo rev-parse HEAD)[0]
        $null = G $repo checkout -q main

        $office = Join-Path $root 'office'
        $vault = Join-Path $root 'vault'
        $config = @{
            workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
            maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @(@{ match = 'grp/proj'; repoPath = $repo; baseBranch = 'main'; commands = @{ build = $null; test = $null } })
        }
        if (-not $NoVault) { $null = New-Item -ItemType Directory -Path $vault; $config.vaultPath = $vault }
        $null = Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'grp/proj' -Iid 7 -Title 'fix: "平均值" #1' -WebUrl 'https://example.invalid/grp/proj/-/issues/7' -Now $script:Delivered
        foreach ($st in 'BRIEFED', 'PLANNED') { $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $script:Id -State $st -Now $script:Delivered }
        $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $script:Id -State 'BUILDING' -DecisionId 1 -Now $script:Delivered
        foreach ($st in 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY', 'DELIVERED') { $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $script:Id -State $st -Now $script:Delivered }
        $f = [pscustomobject]@{
            Root = $root; Repo = $repo; Office = $office; Vault = $vault; Config = $config; Base = $base; Head = $head
            Dir = (Join-Path $office 'work' $script:Id); Page = ([IO.Path]::Combine($vault, 'work', "$($script:Id).md")); ConfigPath = (Join-Path $root 'office.json')
        }
        Set-Status $f @{
            build = @{ worktree = (Join-Path $root 'gone'); branch = 'huddle/7-fix'; baseCommit = $base; head = $head }
            mr = @{ iid = 9; url = 'https://example.invalid/mr/9'; state = 'merged' }
        }
        Save (Join-Path $f.Dir 'brief.md') "# Brief: x`r`n`r`n## 摘要`r`n內容`r`n"
        Save (Join-Path $f.Dir 'plan.md') "# Plan`n`n## 預計修改的檔案`n- ``src/a.cs``：改`n`n``````bash`n# comment`n``````"
        Save (Join-Path $f.Dir 'review-report.md') "# Review`n`n``````text`n# never closed"
        foreach ($n in 1, 2, 10) { Save (Join-Path $f.Dir "decisions/$n.md") "# Decision $n" }
        Save (Join-Path $f.Dir 'replies/builder-1.md') 'RAW REPLY'
        [IO.File]::WriteAllText($f.ConfigPath, ($config | ConvertTo-Json -Depth 6), $script:Utf8)
        $f
    }
    function Set-Status($F, [hashtable]$Values) {
        $s = Get-OfficeWorkItem -OfficeRoot $F.Office -Id $script:Id
        foreach ($k in $Values.Keys) { $s[$k] = $Values[$k] }
        Save (Join-Path $F.Dir 'status.json') ($s | ConvertTo-Json -Depth 10)
    }
    function Export($F, [switch]$DryRun) { Export-OfficeWorkItem -OfficeRoot $F.Office -Config $F.Config -Id $script:Id -DryRun:$DryRun }
    function Note($F, [string]$Agent, [string]$Name) { [IO.File]::ReadAllText([IO.Path]::Combine($F.Vault, 'offices', $Agent, "$($script:Id)-$Name.md")) }
    function Purge($F, [switch]$DryRun) { @(Invoke-OfficePurge -OfficeRoot $F.Office -Config $F.Config -DryRun:$DryRun -Now $script:Now) }
    function Run-Script([string]$Name, [string[]]$Arguments) {
        $raw = & pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' $Name) @Arguments
        ($raw -join "`n") | ConvertFrom-Json
    }
}

AfterAll {
    foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
}

Describe 'vaultPath in the office config' {
    It 'is optional; without it nothing is exported' {
        $f = New-Fixture -NoVault
        Get-OfficeVaultPath -Config (Get-OfficeConfig -Path $f.ConfigPath) | Should -BeNullOrEmpty
        Export $f | Should -BeNullOrEmpty
    }

    It 'must be an absolute path' {
        $f = New-Fixture
        foreach ($bad in 'vault', '', 5) {
            $f.Config.vaultPath = $bad
            [IO.File]::WriteAllText($f.ConfigPath, ($f.Config | ConvertTo-Json -Depth 6), $script:Utf8)
            { Get-OfficeConfig -Path $f.ConfigPath } | Should -Throw '*vaultPath*'
        }
    }

    It 'a missing folder stops the export and is not created' {
        $f = New-Fixture
        Remove-Item -LiteralPath $f.Vault -Recurse
        { Export $f } | Should -Throw '*vaultPath*does not exist*'
        Test-Path $f.Vault | Should -BeFalse
    }
}

Describe 'The page' {
    It 'has the frontmatter, with the files of its own commits only' {
        $f = New-Fixture
        (Export $f).result | Should -Be 'created'
        $text = [IO.File]::ReadAllText($f.Page)
        $text | Should -Match '(?s)^---\n.*?\n---\n'
        foreach ($line in 'type: huddle-work', 'project: "grp/proj"', 'iid: 7', 'state: DELIVERED', 'title: "fix: \"平均值\" #1"', 'mr_state: "merged"', 'delivered: 2026-10-01', 'files_source: commits', 'file_count: 1', '> - `src/修正.txt`') {
            ($text -split "`n") | Should -Contain $line
        }
        $text | Should -Not -Match 'other\.txt'
    }

    It 'falls back to the planned files when the commits cannot be read' {
        $f = New-Fixture
        Set-Status $f @{ build = @{ branch = 'b'; baseCommit = ('a' * 40); head = ('b' * 40) } }
        (Export $f).filesSource | Should -Be 'plan'
        [IO.File]::ReadAllText($f.Page) | Should -Match '(?m)^> - `src/a\.cs`$'
    }

    It 'nests each file under its section, leaves code alone and closes an open fence' {
        $f = New-Fixture
        $null = Export $f
        Note $f 'Intake' 'brief' | Should -Match '(?m)^## Brief\n\n### Brief: x\n\n#### 摘要$'
        Note $f 'Builder' 'plan' | Should -Match '(?m)^# comment$'
        Note $f 'Reviewer' 'review-report' | Should -Match '(?m)^# never closed\n```\n$'
        Note $f 'Office Manager' 'decisions' | Should -Match '(?s)### Decision 1\n.*### Decision 2\n.*### Decision 10\n'
        foreach ($file in Get-ChildItem -LiteralPath $f.Vault -Recurse -Filter '*.md') {
            $text = [IO.File]::ReadAllText($file.FullName)
            $text | Should -Not -Match 'RAW REPLY'
            $text | Should -Not -Match "`r"
        }
    }

    It 'writes only when something changed, and nothing with -DryRun' {
        $f = New-Fixture
        (Export $f -DryRun).result | Should -Be 'created'
        Test-Path $f.Page | Should -BeFalse
        $null = Export $f
        (Export $f).result | Should -Be 'unchanged'
        Set-Status $f @{ mr = @{ iid = 9; url = 'https://example.invalid/mr/9'; state = 'closed' } }
        (Export $f -DryRun).result | Should -Be 'updated'
        (Export $f).result | Should -Be 'updated'
        [IO.File]::ReadAllText($f.Page) | Should -Match 'mr_state: "closed"'
        @(Get-ChildItem (Split-Path $f.Page)).Count | Should -Be 1
    }

    It 'keeps the earlier page when the same issue is taken again' {
        $f = New-Fixture
        $null = Export $f
        $before = [IO.File]::ReadAllText($f.Page)
        Set-Status $f @{ createdAt = '2026-12-01T09:00:00+08:00' }
        $r = Export $f
        Split-Path -Leaf $r.path | Should -Be "$($script:Id)-20261201090000.md"
        (Export $f).result | Should -Be 'unchanged'
        [IO.File]::ReadAllText($f.Page) | Should -Be $before
    }
}

Describe 'A page that reads from the top' {
    BeforeAll {
        function Say($F, [string]$From, [string]$Kind, [string]$Body) {
            Add-OfficeThreadEntry -OfficeRoot $F.Office -Id $script:Id -From $From -To 'office-manager' -Kind $Kind -Body $Body -Refs 'x.md' -Now $script:Now
        }
    }

    It 'opens with the state and the last word of each loop agent' {
        $f = New-Fixture
        Say $f 'tester' 'done' 'OLD RESULT'
        Say $f 'tester' 'done' "ALL GREEN`nsecond line"
        Say $f 'reviewer' 'objection' 'NOT LIKE THIS'
        Say $f 'intake' 'done' 'BRIEF READY'
        Set-Status $f @{ state = 'PARKED'; resumeTo = 'REVIEW'; round = 2; pendingDecision = 3 }
        $null = Export $f
        $lines = [IO.File]::ReadAllText($f.Page) -split "`n"
        $at = [array]::IndexOf($lines, '> [!summary] 現況')
        $at | Should -BeGreaterThan 0
        $at | Should -BeLessThan ([array]::IndexOf($lines, '## Brief'))
        $lines[$at + 1] | Should -Be '> **PARKED**（之後回到 REVIEW） · 返工 2 輪 · 等裁決 #3'
        $lines[$at + 2] | Should -Match '^> - \*\*Tester\*\*（.* done）：ALL GREEN$'
        $lines[$at + 3] | Should -Match '^> - \*\*Reviewer\*\*（.* objection）：NOT LIKE THIS$'
        $lines[$at + 4] | Should -Not -Match '^> - '
    }

    It 'folds the thread by round with the last one open, a state change on one line' {
        $f = New-Fixture
        Say $f 'intake' 'done' 'BRIEF READY'
        Say $f 'office-manager' 'state' 'PLANNED -> BUILDING'
        Say $f 'builder' 'done' "BUILT`n`n- detail"
        Say $f 'office-manager' 'state' 'BUILDING -> BRIEFED (G2 #2: re-plan)'
        Say $f 'office-manager' 'state' 'PLANNED -> BUILDING (G1 #3 approved)'
        Say $f 'office-manager' 'state' 'TESTING -> BUILDING (round 1): why'
        Say $f 'builder' 'blocked' 'STUCK'
        Say $f 'office-manager' 'state' 'Resumed: BLOCKED -> BUILDING'
        Say $f 'builder' 'done' 'AGAIN'
        $null = Export $f
        $text = [IO.File]::ReadAllText($f.Page)
        $thread = $text.Substring($text.IndexOf("`n## Thread`n") + 11)
        @([regex]::Matches($thread, '(?m)^> \[!note\]([+-]) (.+?) · \S+ \S+ 起 · (\d+) 則$') | ForEach-Object { "$($_.Groups[1].Value)$($_.Groups[2].Value)/$($_.Groups[3].Value)" }) |
            Should -Be @('-準備/1', '-首次建置/3', '-重新計畫後開工/1', '+返工第 1 輪/4')
        $thread | Should -Match '(?m)^> ↪ \S+ \S+ · TESTING -> BUILDING \(round 1\): why\n> refs: x\.md$'
        $thread | Should -Match '(?m)^> \*\*.*\*\* <span class="huddle-who huddle-builder">builder</span> → <span class="huddle-who huddle-office-manager">office-manager</span> · done\n> BUILT\n>\n> - detail\n> refs: x\.md$'
        $thread | Should -Not -Match '(?m)^#'
        foreach ($line in ($thread.Trim() -split "`n")) { if ($line) { $line | Should -Match '^>' } }
    }

    It 'gives every embedded file a heading of the page, and no file list in the properties' {
        $f = New-Fixture
        $null = Export $f
        $text = [IO.File]::ReadAllText($f.Page)
        $text | Should -Match ([regex]::Escape("## Brief`n`n![[offices/Intake/$($script:Id)-brief#Brief]]"))
        $text | Should -Match '(?m)^> \[!abstract\]- 改動的檔案（1，來自 commits）$'
        $text | Should -Match '(?m)^> \[!abstract\]- 模組（1）\n> - \[\[modules/grp-proj/proj › src\|src\]\]$'
        ($text -split "`n---`n")[0] | Should -Not -Match '(?m)^files:'
    }
}

Describe 'The linked notes' {
    It 'every link and embed on the page and the notes leads to a note that exists' {
        $f = New-Fixture
        $null = Export $f
        $count = 0
        foreach ($file in Get-ChildItem -LiteralPath $f.Vault -Recurse -Filter '*.md') {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($file.FullName), '\[\[([^\]|#]+)(?:#([^\]|]+))?')) {
                $name = $m.Groups[1].Value
                $target = Join-Path $f.Vault $(if ($name.EndsWith('.canvas')) { $name } else { "$name.md" })
                Test-Path -LiteralPath $target | Should -BeTrue -Because $m.Value
                if ($m.Groups[2].Success) { ([IO.File]::ReadAllText($target) -split "`n") | Should -Contain "## $($m.Groups[2].Value)" }
                $count++
            }
        }
        $count | Should -BeGreaterThan 10
    }

    It 'keeps each text in the office of the agent that made it, and the thread on the page' {
        $f = New-Fixture
        Add-OfficeThreadEntry -OfficeRoot $f.Office -Id $script:Id -From 'tester' -To 'office-manager' -Kind 'done' -Body 'ALL GREEN'
        $null = Export $f
        $page = [IO.File]::ReadAllText($f.Page)
        $page | Should -Match ([regex]::Escape("![[offices/Intake/$($script:Id)-brief#Brief]]"))
        $page | Should -Not -Match '內容'
        $page | Should -Match 'ALL GREEN'
        $note = Note $f 'Intake' 'brief'
        $note | Should -Match ([regex]::Escape("[[work/$($script:Id)|proj#7]] · [[offices/Intake/Intake|Intake 辦公室]]"))
        $note | Should -Match '(?m)^active: false$'
    }

    It 'updates a note when only its source changed, and removes it when the source is gone' {
        $f = New-Fixture
        $null = Export $f
        Save (Join-Path $f.Dir 'plan.md') '# Plan B'
        (Export $f).result | Should -Be 'updated'
        Note $f 'Builder' 'plan' | Should -Match 'Plan B'
        (Export $f).result | Should -Be 'unchanged'
        Remove-Item -LiteralPath (Join-Path $f.Dir 'plan.md')
        $path = [IO.Path]::Combine($f.Vault, 'offices', 'Builder', "$($script:Id)-plan.md")
        (Export $f -DryRun).result | Should -Be 'updated'
        Test-Path $path | Should -BeTrue
        $null = Export $f
        Test-Path $path | Should -BeFalse
        [IO.File]::ReadAllText($f.Page) | Should -Not -Match '-plan#'
    }

    It 'links modules, without tests, translations, root files and what follows a wildcard' {
        $names = InModuleScope Office { & (Get-Module Vault) {
                (Get-VaultModules 'grp/Proj' @('README.md', 'src/a.cs', 'src/b.cs', 'src/ui/[id]/c.ts', 'src/__tests__/a.ts', 'tests/x.ps1', 'src/i18n/locales/en.json', 'lib/**/*.cs'))
            } }
        $names.Path | Should -Be @('lib', 'src', 'src/ui/[id]')
        $names[2].Target | Should -Be 'modules/grp-proj/Proj › src › ui › _id_'
    }

    It 'a note that cannot be written stops the purge' {
        $f = New-Fixture
        Save (Join-Path $f.Vault 'offices') 'a file where the folder should be'
        (Purge $f)[0].result | Should -Be 'skipped'
        Test-Path (Join-Path $f.Dir 'plan.md') | Should -BeTrue
    }
}

Describe 'The boards' {
    BeforeAll {
        function Board([string]$Path) { [IO.File]::ReadAllText($Path) | ConvertFrom-Json }
        function ItemBoard($F) { Board ([IO.Path]::Combine($F.Vault, 'boards', "$($script:Id).canvas")) }
        # The centre of a card lies in exactly one room; its name.
        function RoomOf($Board, $Node) {
            $x = $Node.x + $Node.width / 2; $y = $Node.y + $Node.height / 2
            (@($Board.nodes | Where-Object { $_.type -eq 'group' -and $x -gt $_.x -and $x -lt $_.x + $_.width -and $y -gt $_.y -and $y -lt $_.y + $_.height }).id -replace '^room-') -join ','
        }
        function Overview($F) {
            InModuleScope Office -Parameters @{ OfficeRoot = $F.Office; VaultPath = $F.Vault } { Export-OfficeOverview -OfficeRoot $OfficeRoot -VaultPath $VaultPath }
            Board (Join-Path $F.Vault '辦公室總覽.canvas')
        }
        function New-Move([string]$From, [string]$To) { @{ from = $From; to = $To; at = '2026-10-01T09:00:00+08:00'; decision = $null } }
    }

    It 'puts every file an agent made in its room, inside the room and without overlap' {
        $f = New-Fixture
        foreach ($n in 'analysis-comment', 'mr-draft', 'test-report', 'manual-test', 'security-report') { Save (Join-Path $f.Dir "$n.md") "# $n" }
        $null = Export $f
        $b = ItemBoard $f
        $files = @($b.nodes | Where-Object type -EQ 'file')
        $files.Count | Should -Be 9
        foreach ($n in $files) {
            Test-Path (Join-Path $f.Vault $n.file) | Should -BeTrue
            RoomOf $b $n | Should -Be ($n.file -split '/')[1]
        }
        $cards = @($b.nodes | Where-Object type -NE 'group')
        foreach ($p in $cards) { foreach ($q in $cards) {
            if ($p.id -lt $q.id) { ($p.x -lt $q.x + $q.width -and $q.x -lt $p.x + $p.width -and $p.y -lt $q.y + $q.height -and $q.y -lt $p.y + $p.height) | Should -BeFalse -Because "$($p.id) $($q.id)" }
        } }
        foreach ($e in $b.edges) { $b.nodes.id | Should -Contain $e.fromNode; $b.nodes.id | Should -Contain $e.toNode }
        @($b.nodes.id | Select-Object -Unique).Count | Should -Be @($b.nodes).Count
        @($b.edges.id | Select-Object -Unique).Count | Should -Be @($b.edges).Count
    }

    It 'labels the returns with their rounds, steps over holds and marks the current room' {
        $f = New-Fixture
        Set-Status $f @{ state = 'TESTING'; round = 4; history = @(
                (New-Move 'NEW' 'BRIEFED'), (New-Move 'BRIEFED' 'PLANNED'), (New-Move 'PLANNED' 'BUILDING'), (New-Move 'BUILDING' 'TESTING'), (New-Move 'TESTING' 'BUILDING')
                (New-Move 'BUILDING' 'BLOCKED'), (New-Move 'BLOCKED' 'BUILDING'), (New-Move 'BUILDING' 'TESTING'), (New-Move 'TESTING' 'SEC_REVIEW'), (New-Move 'SEC_REVIEW' 'REVIEW'), (New-Move 'REVIEW' 'BUILDING')
                (New-Move 'BUILDING' 'TESTING'), (New-Move 'TESTING' 'BUILDING'), (New-Move 'BUILDING' 'TESTING'), (New-Move 'TESTING' 'SEC_REVIEW'), (New-Move 'SEC_REVIEW' 'REVIEW'), (New-Move 'REVIEW' 'READY')
                (New-Move 'READY' 'BUILDING'), (New-Move 'BUILDING' 'TESTING')
            ) }
        $null = Export $f
        $b = ItemBoard $f
        $label = @{}; foreach ($e in $b.edges) { $label[$e.id] = $e.PSObject.Properties['label']?.Value }
        $label['edge-Tester-Builder'] | Should -Be 'Tester 退回 2 次：第 1、3 輪'
        $label['edge-Reviewer-Builder'] | Should -Be 'Reviewer 退回 1 次：第 2 輪'
        $label['edge-Office Manager-Builder'] | Should -Be 'G1 核准；交付前返工：第 4 輪'
        $label.ContainsKey('edge-Security-Builder') | Should -BeFalse
        @($b.nodes | Where-Object { $_.PSObject.Properties['label']?.Value -match '目前在這裡' }).id | Should -Be 'room-Tester'
    }

    It 'the overview has each open item in the room of whoever has it: <State> -> <Room>' -ForEach @(
        @{ State = 'NEW'; Room = 'Intake' }, @{ State = 'BRIEFED'; Room = 'Builder' }, @{ State = 'PLANNED'; Room = 'Office Manager' }, @{ State = 'BUILDING'; Room = 'Builder' }
        @{ State = 'TESTING'; Room = 'Tester' }, @{ State = 'SEC_REVIEW'; Room = 'Security' }, @{ State = 'REVIEW'; Room = 'Reviewer' }, @{ State = 'READY'; Room = '交付' }
        @{ State = 'PARKED'; Room = '暫停' }, @{ State = 'BLOCKED'; Room = 'Office Manager' }
    ) {
        $f = New-Fixture
        Set-Status $f @{ state = $State }
        $b = Overview $f
        $card = @($b.nodes | Where-Object id -EQ "item-$($script:Id)")
        $card.Count | Should -Be 1
        RoomOf $b $card[0] | Should -Be $Room
        $card[0].text | Should -Not -Match '\[\['   # no page yet, so no dead link
    }

    It 'the overview shows a pending decision at the Office Manager, and no delivered or abandoned item' {
        $f = New-Fixture
        $null = Export $f
        @((Overview $f).nodes | Where-Object type -EQ 'text').Count | Should -Be 0
        Set-Status $f @{ state = 'TESTING'; pendingDecision = 3 }
        $b = Overview $f
        $card = @($b.nodes | Where-Object type -EQ 'text')[0]
        RoomOf $b $card | Should -Be 'Office Manager'
        $card.text | Should -Match '等裁決 #3'
        @($card.text -split "`n") | Should -Contain "### [[boards/$($script:Id).canvas|查看流程 →]]"
        $card.text | Should -Not -Match '白板'
        Set-Status $f @{ state = 'PARKED'; pendingDecision = $null; abandonedAt = '2026-10-02T09:00:00+08:00' }
        @((Overview $f).nodes | Where-Object type -EQ 'text').Count | Should -Be 0
    }

    It 'says on the card what an agent is doing right now, and stops once it is done or went silent' {
        $f = New-Fixture
        Set-Status $f @{ state = 'BUILDING' }
        $now = [datetime]::new(2026, 12, 18, 8, 0, 0, [DateTimeKind]::Utc)
        function Live($F, [hashtable]$Values) {
            $l = @{ role = 'builder'; status = 'working'; action = '寫程式'; target = 'src/a_b.ts'; isDebugging = $false; since = '2026-12-18T07:53:20.000Z'; beat = '2026-12-18T07:59:50.000Z' }
            foreach ($k in $Values.Keys) { $l[$k] = $Values[$k] }
            Save (Join-Path $F.Dir 'live.json') ($l | ConvertTo-Json)
        }
        function Card($F) {
            InModuleScope Office -Parameters @{ Dir = $F.Dir; VaultPath = $F.Vault; Now = $now } { $null = Export-VaultOverview -VaultPath $VaultPath -WorkDirs @($Dir) -Now $Now }
            @((Board (Join-Path $F.Vault '辦公室總覽.canvas')).nodes | Where-Object type -EQ 'text')[0].text
        }
        (Card $f) | Should -Not -Match 'huddle-live'
        Live $f @{}
        $lines = @((Card $f) -split "`n")
        $lines | Should -Contain '<span class="huddle-live">●</span> **Builder** · 寫程式 · `src/a_b.ts` · 已 6 分鐘'
        Live $f @{ isDebugging = $true; target = 'a `b` [[x]] | <i>'; since = '2026-12-18T07:59:40.000Z' }
        (Card $f) | Should -Match ([regex]::Escape('**Builder** · 寫程式（除錯中） · `a b x i` · 不到 1 分鐘'))
        Live $f @{ status = 'waiting'; target = '' }
        (Card $f) | Should -Match ([regex]::Escape('**Builder** · 等背景工作 · 已 6 分鐘'))
        Live $f @{ status = 'waiting'; action = '等待'; target = '全量測試'; since = '2026-12-18T07:40:10.000Z' }
        (Card $f) | Should -Match ([regex]::Escape('**Builder** · 等待 · `全量測試` · 已 19 分鐘'))
        Live $f @{ status = 'done' }
        (Card $f) | Should -Not -Match 'huddle-live'
        Live $f @{ beat = '2026-12-18T07:58:00.000Z' }
        (Card $f) | Should -Not -Match 'huddle-live'
        Save (Join-Path $f.Dir 'live.json') '{ "role": "builder", "sta'
        (Card $f) | Should -Not -Match 'huddle-live'
        (Card $f) | Should -Match 'BUILDING'
    }
    It 'vault-live rewrites only the overview and says whether it changed' {
        $f = New-Fixture
        Set-Status $f @{ state = 'BUILDING' }
        $null = Export $f
        function Live-Run($F) { pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'vault-live.ps1') -OfficeRoot $F.Office | ConvertFrom-Json }
        (Live-Run $f).result | Should -Be 'none'   # no config next to the office
        Save ([IO.Path]::Combine($f.Root, 'config', 'office.json')) ($f.Config | ConvertTo-Json -Depth 6)
        $page = Get-ChildItem -LiteralPath (Join-Path $f.Vault 'work') -Filter '*.md' | Select-Object -First 1
        $before = $page.LastWriteTimeUtc
        Save (Join-Path $f.Dir 'live.json') (@{ role = 'tester'; status = 'working'; action = '測試中'; target = 'pytest'; isDebugging = $false; since = [datetime]::UtcNow.ToString('o'); beat = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json)
        $first = Live-Run $f
        $first.ok | Should -BeTrue
        $first.result | Should -Be 'created'
        (Live-Run $f).result | Should -Be 'unchanged'
        (Get-Content -Raw (Join-Path $f.Vault '辦公室總覽.canvas')) | Should -Match 'Tester'
        (Get-Item -LiteralPath $page.FullName).LastWriteTimeUtc | Should -Be $before
        InModuleScope Office -Parameters @{ Dir = $f.Dir; VaultPath = $f.Vault } { Test-VaultPageStale -WorkDir $Dir -VaultPath $VaultPath } | Should -BeFalse
    }

    It 'keeps many items in one room apart and inside it' {
        $f = New-Fixture
        foreach ($i in 11..16) { $null = Register-OfficeWorkItem -OfficeRoot $f.Office -ProjectPath 'grp/proj' -Iid $i -Title 'new' -WebUrl 'u' -Now $script:Now }
        $b = Overview $f
        $cards = @($b.nodes | Where-Object type -EQ 'text')
        $cards.Count | Should -Be 6
        @($cards.y | Select-Object -Unique).Count | Should -Be 6
        foreach ($c in $cards) { RoomOf $b $c | Should -Be 'Intake' }
        $room = $b.nodes | Where-Object id -EQ 'room-Intake'
        ($cards | Measure-Object -Property y -Maximum).Maximum + $cards[0].height | Should -BeLessThan ($room.y + $room.height)
    }

    It 'the sync and the delivery both write the overview' {
        $f = New-Fixture
        $path = Join-Path $f.Vault '辦公室總覽.canvas'
        $null = Export-OfficeDelivered -OfficeRoot $f.Office -Id $script:Id -ConfigPath $f.ConfigPath
        Test-Path $path | Should -BeTrue
        Remove-Item -LiteralPath $path
        Save ([IO.Path]::Combine($f.Root, 'config', 'office.json')) ($f.Config | ConvertTo-Json -Depth 6)
        Set-Status $f @{ state = 'REVIEW' }
        Sync-OfficeVault -OfficeRoot $f.Office
        [IO.File]::ReadAllText($path) | Should -Match "item-$($script:Id)"
    }
}

Describe 'Retention with a vault' {
    It 'exports the page, then purges' {
        $f = New-Fixture
        (Purge $f)[0].result | Should -Be 'purged'
        Test-Path $f.Dir | Should -BeFalse
        Test-Path $f.Page | Should -BeTrue
    }

    It 'deletes nothing when the export fails, and warns' {
        $f = New-Fixture
        Remove-Item -LiteralPath $f.Vault -Recurse
        $r = Purge $f -DryRun
        $r[0].result | Should -Be 'skipped'
        (Get-OfficeWorkItem -OfficeRoot $f.Office -Id $script:Id)['purgeWarning'] | Should -BeNullOrEmpty
        $r = Purge $f
        $r[0].result | Should -Be 'skipped'
        $r[0].reason | Should -Match 'vault export failed'
        Test-Path (Join-Path $f.Dir 'plan.md') | Should -BeTrue
        (Get-OfficeWorkItem -OfficeRoot $f.Office -Id $script:Id).purgeWarning | Should -Match 'vault export failed'
        (G $f.Repo branch --list huddle/7-fix) -join '' | Should -Match 'huddle/7-fix'
    }

    It '-DryRun writes no page' {
        $f = New-Fixture
        (Purge $f -DryRun)[0].result | Should -Be 'would-purge'
        Test-Path $f.Page | Should -BeFalse
    }
}

Describe 'Export-OfficeDelivered' {
    It 'returns the export, and reports a failure instead of throwing' {
        $f = New-Fixture
        (Export-OfficeDelivered -OfficeRoot $f.Office -Id $script:Id -ConfigPath $f.ConfigPath).result | Should -Be 'created'
        Remove-Item -LiteralPath $f.Vault -Recurse
        $r = Export-OfficeDelivered -OfficeRoot $f.Office -Id $script:Id -ConfigPath $f.ConfigPath
        $r.result | Should -Be 'failed'
        $r.error | Should -Match 'vaultPath'
    }
}

Describe 'The replay page' {
    It 'is written and linked, also for an item in progress' {
        $f = New-Fixture
        $replay = [IO.Path]::Combine($f.Vault, 'replay', "$($script:Id).html")
        Set-Status $f @{ state = 'REVIEW' }
        (Export $f -DryRun).replay | Should -Be 'created'
        Test-Path $replay | Should -BeFalse
        (Export $f).replay | Should -Be 'created'
        Test-Path $replay | Should -BeTrue
        [IO.File]::ReadAllText($replay) | Should -Not -Match '產生於'   # no clock in it, or every export would change it
        [IO.File]::ReadAllText($f.Page) | Should -Match ([regex]::Escape("(../replay/$($script:Id).html)"))
        (Export $f).replay | Should -Be 'unchanged'
        Set-Status $f @{ state = 'DELIVERED' }
        (Export $f).replay | Should -Be 'updated'
    }

    It 'leaves the page current when it cannot be written, without a dead link' {
        $f = New-Fixture
        Set-Status $f @{ state = 'REVIEW' }
        Save (Join-Path $f.Vault 'replay') 'a file where the folder should be'
        { Export $f } | Should -Throw 'replay page:*'
        $text = [IO.File]::ReadAllText($f.Page)
        $text | Should -Match '(?m)^state: REVIEW$'
        $text | Should -Not -Match 'replay/'
    }

    It 'stops the purge when it cannot be written' {
        $f = New-Fixture
        Save (Join-Path $f.Vault 'replay') 'a file where the folder should be'
        (Purge $f)[0].result | Should -Be 'skipped'
        Test-Path (Join-Path $f.Dir 'plan.md') | Should -BeTrue
    }
}

Describe 'Sync-OfficeVault' {
    BeforeAll {
        # The config that counts is the one next to the office folder.
        function New-SyncFixture([switch]$NoVault) {
            $f = New-Fixture -NoVault:$NoVault
            Save ([IO.Path]::Combine($f.Root, 'config', 'office.json')) ($f.Config | ConvertTo-Json -Depth 6)
            $f
        }
        function Age([string]$Path) { (Get-Item -LiteralPath $Path).LastWriteTimeUtc }
    }

    It 'exports an item in progress and follows its thread' {
        $f = New-SyncFixture
        Set-Status $f @{ state = 'TESTING' }
        Sync-OfficeVault -OfficeRoot $f.Office | Should -BeNullOrEmpty
        [IO.File]::ReadAllText($f.Page) | Should -Match '(?m)^state: TESTING$'
        Add-OfficeThreadEntry -OfficeRoot $f.Office -Id $script:Id -From 'tester' -To 'office-manager' -Kind 'done' -Body 'ALL GREEN'
        Sync-OfficeVault -OfficeRoot $f.Office
        [IO.File]::ReadAllText($f.Page) | Should -Match 'ALL GREEN'
    }

    It 'leaves the page of an unchanged item alone' {
        $f = New-SyncFixture
        Sync-OfficeVault -OfficeRoot $f.Office
        $before = Age $f.Page
        Sync-OfficeVault -OfficeRoot $f.Office
        Age $f.Page | Should -Be $before
    }

    It 'reports a failed replay page on every sync until it works, with the page itself up to date' {
        $f = New-SyncFixture
        Set-Status $f @{ state = 'REVIEW' }
        $blocker = Join-Path $f.Vault 'replay'
        Save $blocker 'a file where the folder should be'
        foreach ($i in 1, 2) {
            Sync-OfficeVault -OfficeRoot $f.Office
            (Get-OfficeSummary -OfficeRoot $f.Office).VaultError | Should -Match 'replay page:'
        }
        [IO.File]::ReadAllText($f.Page) | Should -Match '(?m)^state: REVIEW$'
        Remove-Item -LiteralPath $blocker
        Sync-OfficeVault -OfficeRoot $f.Office
        (Get-OfficeSummary -OfficeRoot $f.Office).VaultError | Should -BeNullOrEmpty
        Test-Path (Join-Path $blocker "$($script:Id).html") | Should -BeTrue
        [IO.File]::ReadAllText($f.Page) | Should -Match 'replay/'
    }

    It 'draws the replay page while an agent has the event log open for writing' {
        $f = New-SyncFixture
        Set-Status $f @{ state = 'BUILDING' }
        $log = [IO.File]::Open((Join-Path $f.Dir 'events.jsonl'), 'OpenOrCreate', 'Write', 'ReadWrite')
        try { Sync-OfficeVault -OfficeRoot $f.Office } finally { $log.Dispose() }
        (Get-OfficeSummary -OfficeRoot $f.Office).VaultError | Should -BeNullOrEmpty
        Test-Path ([IO.Path]::Combine($f.Vault, 'replay', "$($script:Id).html")) | Should -BeTrue
    }

    It 'skips NEW items' {
        $f = New-SyncFixture
        $null = Register-OfficeWorkItem -OfficeRoot $f.Office -ProjectPath 'grp/proj' -Iid 8 -Title 'new' -WebUrl 'u' -Now $script:Now
        Sync-OfficeVault -OfficeRoot $f.Office
        @(Get-ChildItem (Split-Path $f.Page)).Name | Should -Be "$($script:Id).md"
    }

    It 'does nothing without a vault or without a config next to the office' {
        $f = New-SyncFixture -NoVault
        Sync-OfficeVault -OfficeRoot $f.Office
        $g = New-Fixture
        Sync-OfficeVault -OfficeRoot $g.Office
        Test-Path $f.Vault | Should -BeFalse
        Test-Path $g.Page | Should -BeFalse
        Test-Path (Join-Path $g.Office 'vault-error.txt') | Should -BeFalse
    }

    It 'records a failure for the office brief instead of throwing, and clears it later' {
        $f = New-SyncFixture
        Remove-Item -LiteralPath $f.Vault -Recurse
        { Sync-OfficeVault -OfficeRoot $f.Office } | Should -Not -Throw
        $brief = Format-OfficeBrief -Summary (Get-OfficeSummary -OfficeRoot $f.Office)
        ($brief.Context -join "`n") | Should -Match 'vault export failed.*does not exist'
        ($brief.Display -join "`n") | Should -Match 'vault export failed'
        $null = New-Item -ItemType Directory -Path $f.Vault
        Sync-OfficeVault -OfficeRoot $f.Office
        (Get-OfficeSummary -OfficeRoot $f.Office).VaultError | Should -BeNullOrEmpty
        Test-Path $f.Page | Should -BeTrue
    }

    It '<_> calls it last, with the modules it imports' -ForEach @(
        'abandon', 'autopilot-g1', 'autopilot-jira-stop', 'autopilot-stop', 'build-step', 'builder-complete', 'deliver-prep', 'huddle-take',
        'huddle-tick', 'intake-complete', 'loop-complete', 'rename-branch', 'resolve-decision', 'rework', 'wait-for'
    ) {
        $path = Join-Path $script:RepoRoot 'scripts' "$_.ps1"
        $lines = @(Get-Content -Encoding utf8 -LiteralPath $path)
        $call = @($lines | Select-String -SimpleMatch 'Sync-OfficeVault -OfficeRoot')
        $call.Count | Should -Be 1
        $lines[$call[0].LineNumber] | Should -Match '^\$out \| ConvertTo-Json'
        # The call is skipped when the function is not visible, so make sure the script's imports bring it in.
        $imports = @($lines | Where-Object { $_ -match '^\s*Import-Module' } | ForEach-Object { $_.Trim() -replace '\$PSScriptRoot', "'$(Join-Path $script:RepoRoot 'scripts')'" })
        & pwsh -NoProfile -Command "$($imports -join '; '); [bool](Get-Command Sync-OfficeVault -ErrorAction Ignore)" | Should -Be 'True'
    }

    It 'a script run updates the page and still prints only its JSON' {
        $f = New-SyncFixture
        Set-Status $f @{ state = 'PARKED'; resumeTo = 'READY' }
        $out = Run-Script 'abandon.ps1' @('-Ref', $script:Id, '-Note', 'CLOSED ANOTHER WAY', '-OfficeRoot', $f.Office)
        $out.ok | Should -BeTrue
        [IO.File]::ReadAllText($f.Page) | Should -Match 'CLOSED ANOTHER WAY'
    }
}

Describe 'vault-export.ps1' {
    It '-All exports the delivered items and leaves the others' {
        $f = New-Fixture
        $null = Register-OfficeWorkItem -OfficeRoot $f.Office -ProjectPath 'grp/proj' -Iid 8 -Title 'new' -WebUrl 'u' -Now $script:Now
        $out = Run-Script 'vault-export.ps1' @('-All', '-OfficeRoot', $f.Office, '-ConfigPath', $f.ConfigPath)
        $out.ok | Should -BeTrue
        @($out.items).id | Should -Be $script:Id
        Test-Path $f.Page | Should -BeTrue
    }

    It 'says so when an item fails or no vault is configured' {
        $f = New-Fixture
        $out = Run-Script 'vault-export.ps1' @('-Id', 'grp-proj-99', '-OfficeRoot', $f.Office, '-ConfigPath', $f.ConfigPath)
        $out.ok | Should -BeFalse
        $out.errors[0].id | Should -Be 'grp-proj-99'
        $n = New-Fixture -NoVault
        $out = Run-Script 'vault-export.ps1' @('-All', '-OfficeRoot', $n.Office, '-ConfigPath', $n.ConfigPath)
        $out.ok | Should -BeFalse
        $out.error | Should -Match 'vaultPath'
    }
}

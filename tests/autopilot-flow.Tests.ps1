# T32: the autopilot pass (SPEC §3.14): automatic G1, stops that wait for me (G2 autopilot-stop, Jira
# stops), and the next step per work item and Jira issue. Office folders in $TestDrive; no GitLab.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Autopilot.psm1') -Force
    $script:T0 = [datetime]::new(2026, 12, 8, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function Write-Json([string]$Path, $Value) { W $Path ($Value | ConvertTo-Json -Depth 8) }

    $script:Plan = "# Plan`n`n## 概要`nx`n`n## 分析`ny`n`n## 選定做法與理由`nz`n`n## 考慮過但沒採用`n-`n`n## 任務清單`n1. a`n`n## 預計修改的檔案`n- ``src/app.txt``：改`n`n## 驗證與回退`nok`n"

    function New-Office {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        $config = @{
            workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
            maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @(
                @{ match = 'grp/proj'; repoPath = (Join-Path $root 'mine'); baseBranch = 'main'; commands = @{ build = $null; test = 'pwsh -c test' } }
                @{ match = 'grp/manual'; repoPath = (Join-Path $root 'mine2'); baseBranch = 'main'; commands = @{ build = $null; test = 'pwsh -c test' } }
            )
        }
        $configPath = Join-Path $root 'office.json'
        Write-Json $configPath $config
        [pscustomobject]@{
            Root = $root; Office = (Join-Path $root 'office'); ConfigPath = $configPath; Config = (Get-OfficeConfig -Path $configPath)
            Autopilot = [pscustomobject]@{ enabled = $true; projects = @('grp/proj'); jiraProjects = @{ SUPDEV = 'grp/proj'; OTHER = 'grp/manual' }; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        }
    }

    # A work item of grp/proj in $State (through the legal path), with a plan and, for PLANNED, a G1.
    function Add-Item($O, [int]$Iid, [string]$State, [string]$Project = 'grp/proj', [string]$Plan = $script:Plan) {
        $id = (Register-OfficeWorkItem -OfficeRoot $O.Office -ProjectPath $Project -Iid $Iid -Title "Item $Iid" -WebUrl "https://example.invalid/$Project/-/issues/$Iid" -Now $script:T0).id
        W (Join-Path $O.Office 'work' $id 'plan.md') $Plan
        $path = @{
            NEW = @(); BRIEFED = @('BRIEFED'); PLANNED = @('BRIEFED', 'PLANNED')
            BUILDING = @('BRIEFED', 'PLANNED', 'BUILDING'); TESTING = @('BRIEFED', 'PLANNED', 'BUILDING', 'TESTING')
            READY = @('BRIEFED', 'PLANNED', 'BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY')
            DELIVERED = @('BRIEFED', 'PLANNED', 'BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY', 'DELIVERED')
            PARKED = @('BRIEFED', 'PARKED'); BLOCKED = @('BRIEFED', 'BLOCKED')
        }[$State]
        foreach ($st in $path) {
            $dec = if ($st -ceq 'BUILDING') { 99 } else { $null }
            $null = Set-OfficeWorkItemState -OfficeRoot $O.Office -Id $id -State $st -DecisionId $dec -Now $script:T0
        }
        if ($State -cin 'READY', 'DELIVERED') {
            $sp = Join-Path $O.Office 'work' $id 'status.json'
            $s = Get-Content -Raw -Encoding utf8 -LiteralPath $sp | ConvertFrom-Json -AsHashtable
            $s.build = @{ worktree = (Join-Path $O.Root "wt-$Iid"); branch = "huddle/$Iid-x"; baseCommit = ('a' * 40); head = ('b' * 40) }
            Write-Json $sp $s
        }
        $id
    }
    function Add-G1($O, [string]$Id) {
        New-OfficeDecision -OfficeRoot $O.Office -Id $Id -Gate 'G1' -Kind 'g1' -Question "G1: approve the plan?" `
            -Options @('Approve: start building', 'Not approved: revise', 'Not approved: park') -Now $script:T0
    }
    function Item($O, [string]$Id) { Get-OfficeWorkItem -OfficeRoot $O.Office -Id $Id }
    function Decision($O, [string]$Id, [int]$N) { Get-Content -Raw -Encoding utf8 (Join-Path $O.Office 'work' $Id 'decisions' "$N.json") | ConvertFrom-Json }
    $script:Failed = @(
        [pscustomobject]@{ name = 'no-deleted-files'; ok = $false; detail = 'deleted: src/secret-customer-file.txt' }
        [pscustomobject]@{ name = 'full-tests'; ok = $false; detail = 'fe has new failures: a::b' }
        [pscustomobject]@{ name = 'state'; ok = $true; detail = 'READY' }
    )
}

Describe 'Request-OfficeAutopilotStop' {
    It 'raises a G2 autopilot-stop on a READY item whose question names only the failed checks' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        $n = Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $id -Checks $script:Failed -Now $script:T0
        $d = Decision $o $id $n
        $d.gate | Should -Be 'G2'
        $d.kind | Should -Be 'autopilot-stop'
        $d.question | Should -Match 'grp/proj#7'
        $d.question | Should -Match 'no-deleted-files, full-tests'
        $d.question | Should -Not -Match 'secret-customer-file'
        $d.question | Should -Not -Match 'Item 7'
        $d.context | Should -Match 'secret-customer-file'
        @($d.options).Count | Should -Be 3
        (Item $o $id).pendingDecision | Should -Be $n
    }

    It 'refuses without a failed check, or when the item is not READY' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        { Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $id -Checks @($script:Failed[2]) -Now $script:T0 } | Should -Throw
        $b = Add-Item $o 8 'TESTING'
        { Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $b -Checks $script:Failed -Now $script:T0 } | Should -Throw
    }

    It 'option <choice> holds the build back from autopilot and stays READY' -ForEach @(@{ choice = 1 }, @{ choice = 2 }) {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        $n = Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $id -Checks $script:Failed -Now $script:T0
        $r = Invoke-OfficeAutopilotStopRuling -OfficeRoot $o.Office -Id $id -DecisionId $n -Choice $choice -Now $script:T0
        $r.State | Should -Be 'READY'
        (Item $o $id).autopilotHold.decision | Should -Be $n
        (Item $o $id).autopilotHold.head | Should -Be ('b' * 40)
        (Item $o $id).pendingDecision | Should -BeNullOrEmpty
    }

    It 'option 3 parks the work item' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        $n = Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $id -Checks $script:Failed -Now $script:T0
        (Invoke-OfficeAutopilotStopRuling -OfficeRoot $o.Office -Id $id -DecisionId $n -Choice 3 -Now $script:T0).State | Should -Be 'PARKED'
    }

    It 'resolve-decision.ps1 applies an autopilot-stop ruling' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        $n = Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $id -Checks $script:Failed -Now $script:T0
        $out = pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'resolve-decision.ps1') -Id $id -DecisionId $n -Choice 1 -OfficeRoot $o.Office -ConfigPath $o.ConfigPath | ConvertFrom-Json
        $out.ok | Should -BeTrue
        $out.kind | Should -Be 'autopilot-stop'
        (Item $o $id).autopilotHold.decision | Should -Be $n
    }
}

Describe 'Invoke-AutopilotG1' {
    It 'approves a pending G1 whose checks all pass: BUILDING, ruled as autopilot, checks in thread.md' {
        $o = New-Office
        $id = Add-Item $o 7 'PLANNED'
        $n = Add-G1 $o $id
        $r = Invoke-AutopilotG1 -OfficeRoot $o.Office -Id $id -Config $o.Config -ConfigPath $o.ConfigPath -Autopilot $o.Autopilot -Now $script:T0
        $r.action | Should -Be 'approved'
        $r.state | Should -Be 'BUILDING'
        $r.decision | Should -Be $n
        (Decision $o $id $n).ruling.note | Should -Match 'autopilot'
        Get-Content -Raw -Encoding utf8 (Join-Path $o.Office 'work' $id 'thread.md') | Should -Match 'plan-no-deletion'
    }

    It 'leaves the G1 pending, records that it was checked and returns the failed checks' {
        $o = New-Office
        $plan = $script:Plan -replace '(## 預計修改的檔案\r?\n)', "`$1- ``src/old.txt``：刪除`n"
        $id = Add-Item $o 7 'PLANNED' -Plan $plan
        $n = Add-G1 $o $id
        $r = Invoke-AutopilotG1 -OfficeRoot $o.Office -Id $id -Config $o.Config -ConfigPath $o.ConfigPath -Autopilot $o.Autopilot -Now $script:T0
        $r.action | Should -Be 'stopped'
        $r.state | Should -Be 'PLANNED'
        @($r.checks | Where-Object { -not $_.ok }).name | Should -Be @('plan-no-deletion')
        (Item $o $id).pendingDecision | Should -Be $n
        (Get-Content -Raw (Join-Path $o.Office 'work' $id 'autopilot-g1.json') | ConvertFrom-Json).decision | Should -Be $n
    }

    It 'stops when the build slot is taken, leaving the G1 pending' {
        $o = New-Office
        $null = Add-Item $o 6 'TESTING'
        $id = Add-Item $o 7 'PLANNED'
        $n = Add-G1 $o $id
        $r = Invoke-AutopilotG1 -OfficeRoot $o.Office -Id $id -Config $o.Config -ConfigPath $o.ConfigPath -Autopilot $o.Autopilot -Now $script:T0
        $r.action | Should -Be 'stopped'
        $r.reason | Should -Match 'build slot'
        (Item $o $id).pendingDecision | Should -Be $n
    }

    It 'refuses when the pending decision is not a G1' {
        $o = New-Office
        $id = Add-Item $o 7 'PLANNED'
        { Invoke-AutopilotG1 -OfficeRoot $o.Office -Id $id -Config $o.Config -ConfigPath $o.ConfigPath -Autopilot $o.Autopilot -Now $script:T0 } | Should -Throw '*G1*'
    }
}

Describe 'Jira stops' {
    BeforeAll {
        function Refuse($O, [string]$Key = 'SUPDEV-5') {
            Invoke-AutopilotIssue -Key $Key -OfficeRoot $O.Office -Autopilot $O.Autopilot -JiraHost 'jira.example.invalid' `
                -Sync { param($k) @{ ok = $true; me = @{ id = 1; username = 'me' }; issue = @{ key = $k; action = 'create'; linked = @(); mentions = @(@{ reference = 'grp/proj#3' }) } } } `
                -Labels { param($p) @('jira') } -Create { param($p, $b) throw 'must not be called' } -Now $script:T0
        }
    }

    It 'writes stop.json with the failed check names when the issue is refused' {
        $o = New-Office
        $r = Refuse $o
        $r.action | Should -Be 'refused'
        $stop = Get-Content -Raw (Join-Path $o.Office 'jira' 'SUPDEV-5' 'stop.json') | ConvertFrom-Json
        @($stop.failed) | Should -Contain 'draft'
        @($stop.failed) | Should -Contain 'no-mentions'
        $stop.resolution | Should -BeNullOrEmpty
    }

    It 'does not write stop.json for a malformed key' {
        $o = New-Office
        $null = Refuse $o -Key 'bad key'
        Test-Path (Join-Path $o.Office 'jira') | Should -BeFalse
    }

    It 'sends one Autopilot stop notice per stop, with the key as the reference' {
        $o = New-Office
        $null = Refuse $o
        $n = @(Get-OfficePendingNotifications -OfficeRoot $o.Office)
        $n.Count | Should -Be 1
        $n[0].Id | Should -Be 'jira:SUPDEV-5'
        $n[0].Reference | Should -Be 'SUPDEV-5'
        $n[0].Gate | Should -Be 'Autopilot stop'
        $n[0].Summary | Should -Match 'did not open a GitLab issue'
        Add-OfficeNotificationRecord -OfficeRoot $o.Office -Id $n[0].Id -Key $n[0].Key -Gate $n[0].Gate -Result sent -Now $script:T0
        Test-Path (Join-Path $o.Office 'jira' 'SUPDEV-5' 'notifications.json') | Should -BeTrue
        @(Get-OfficePendingNotifications -OfficeRoot $o.Office).Count | Should -Be 0
        $null = Refuse $o
        @(Get-OfficePendingNotifications -OfficeRoot $o.Office).Count | Should -Be 0
    }

    It 'records my ruling on a Jira stop without deleting anything: <choice> -> <resolution>' -ForEach @(
        @{ choice = 1; resolution = 'retry' }
        @{ choice = 2; resolution = 'manual' }
        @{ choice = 3; resolution = 'ignore' }
    ) {
        $o = New-Office
        $null = Refuse $o
        $r = Resolve-AutopilotJiraStop -OfficeRoot $o.Office -Key 'SUPDEV-5' -Choice $choice -Now $script:T0
        $r.resolution | Should -Be $resolution
        (Get-Content -Raw (Join-Path $o.Office 'jira' 'SUPDEV-5' 'stop.json') | ConvertFrom-Json).resolution | Should -Be $resolution
        @(Get-OfficePendingNotifications -OfficeRoot $o.Office).Count | Should -Be 0
    }

    It 'refuses to resolve a key without an open stop' {
        $o = New-Office
        { Resolve-AutopilotJiraStop -OfficeRoot $o.Office -Key 'SUPDEV-5' -Choice 1 -Now $script:T0 } | Should -Throw
    }
}

Describe 'Get-AutopilotNext' {
    It 'gives the next step of every work item in an autopilot project' {
        $o = New-Office
        $new = Add-Item $o 1 'NEW'
        $briefed = Add-Item $o 2 'BRIEFED'
        $g1 = Add-Item $o 3 'PLANNED'; $null = Add-G1 $o $g1
        $queued = Add-Item $o 4 'PLANNED'
        $build = Add-Item $o 5 'TESTING'
        $ready = Add-Item $o 6 'READY'
        $done = Add-Item $o 7 'DELIVERED'
        $parked = Add-Item $o 8 'PARKED'
        $blocked = Add-Item $o 9 'BLOCKED'
        $other = Add-Item $o 10 'BRIEFED' -Project 'grp/manual'
        $r = Get-AutopilotNext -OfficeRoot $o.Office -Config $o.Config -Autopilot $o.Autopilot -JiraRows @()
        $next = @{}; foreach ($i in $r.items) { $next[$i.id] = $i.next }
        $next[$new] | Should -Be 'take'
        $next[$briefed] | Should -Be 'take'
        $next[$g1] | Should -Be 'g1-check'
        $next[$queued] | Should -Be 'take'
        $next[$build] | Should -Be 'build'
        $next[$ready] | Should -Be 'deliver'
        $next[$parked] | Should -Be 'stopped'
        $next[$blocked] | Should -Be 'stopped'
        $next.ContainsKey($done) | Should -BeFalse
        $next.ContainsKey($other) | Should -BeFalse
        @($r.items.next) | Should -Be @('deliver', 'build', 'g1-check', 'take', 'take', 'take', 'stopped', 'stopped')
    }

    It 'stops on a G1 autopilot already checked, a pending decision, or a held build' {
        $o = New-Office
        $plan = $script:Plan -replace '(## 預計修改的檔案\r?\n)', "`$1- ``src/old.txt``：刪除`n"
        $g1 = Add-Item $o 3 'PLANNED' -Plan $plan; $null = Add-G1 $o $g1
        $null = Invoke-AutopilotG1 -OfficeRoot $o.Office -Id $g1 -Config $o.Config -ConfigPath $o.ConfigPath -Autopilot $o.Autopilot -Now $script:T0
        $ready = Add-Item $o 6 'READY'
        $n = Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $ready -Checks $script:Failed -Now $script:T0
        $held = Add-Item $o 7 'READY'
        $m = Request-OfficeAutopilotStop -OfficeRoot $o.Office -Id $held -Checks $script:Failed -Now $script:T0
        $null = Invoke-OfficeAutopilotStopRuling -OfficeRoot $o.Office -Id $held -DecisionId $m -Choice 1 -Now $script:T0
        $r = Get-AutopilotNext -OfficeRoot $o.Office -Config $o.Config -Autopilot $o.Autopilot -JiraRows @()
        $next = @{}; foreach ($i in $r.items) { $next[$i.id] = $i }
        $next[$g1].next | Should -Be 'stopped'
        $next[$g1].reason | Should -Match 'G1'
        $next[$ready].next | Should -Be 'stopped'
        $next[$ready].reason | Should -Match "#$n"
        $next[$held].next | Should -Be 'stopped'
        $next[$held].reason | Should -Match 'held'
    }

    It 'gives the next step of every Jira issue' {
        $o = New-Office
        Write-Json (Join-Path $o.Office 'jira' 'SUPDEV-2' 'result.json') @{ key = 'SUPDEV-2'; project = 'grp/proj'; iid = 9; createdAt = '2026-12-08T09:00:00+08:00' }
        Write-Json (Join-Path $o.Office 'jira' 'SUPDEV-3' 'stop.json') @{ key = 'SUPDEV-3'; at = '2026-12-08T09:00:00+08:00'; failed = @('no-mentions'); resolution = $null }
        Write-Json (Join-Path $o.Office 'jira' 'SUPDEV-4' 'stop.json') @{ key = 'SUPDEV-4'; at = '2026-12-08T09:00:00+08:00'; failed = @('draft'); resolution = 'retry' }
        Write-Json (Join-Path $o.Office 'jira' 'SUPDEV-6' 'stop.json') @{ key = 'SUPDEV-6'; at = '2026-12-08T09:00:00+08:00'; failed = @('draft'); resolution = 'ignore' }
        $rows = @(
            @{ key = 'SUPDEV-1'; action = 'create' }
            @{ key = 'SUPDEV-2'; action = 'create' }
            @{ key = 'SUPDEV-3'; action = 'create' }
            @{ key = 'SUPDEV-4'; action = 'create' }
            @{ key = 'SUPDEV-6'; action = 'create' }
            @{ key = 'SUPDEV-7'; action = 'none' }
            @{ key = 'SUPDEV-8'; action = 'reassign' }
            @{ key = 'OTHER-1'; action = 'create' }
            @{ key = 'NOPE-1'; action = 'create' }
        )
        $r = Get-AutopilotNext -OfficeRoot $o.Office -Config $o.Config -Autopilot $o.Autopilot -JiraRows $rows
        $j = @{}; foreach ($x in $r.jira) { $j[$x.key] = $x }
        $j['SUPDEV-1'].next | Should -Be 'draft'
        $j['SUPDEV-1'].project | Should -Be 'grp/proj'
        $j['SUPDEV-2'].next | Should -Be 'skip'
        $j['SUPDEV-3'].next | Should -Be 'stopped'
        $j['SUPDEV-4'].next | Should -Be 'draft'
        $j['SUPDEV-6'].next | Should -Be 'skip'
        $j['SUPDEV-7'].next | Should -Be 'skip'
        $j['SUPDEV-8'].next | Should -Be 'record-stop'
        $j['SUPDEV-8'].reason | Should -Match 'reassign'
        $j['OTHER-1'].next | Should -Be 'skip'
        $j['OTHER-1'].reason | Should -Match 'not an autopilot project'
        $j['NOPE-1'].next | Should -Be 'skip'
    }

    It 'does nothing when autopilot is disabled' {
        $o = New-Office
        $null = Add-Item $o 1 'NEW'
        $off = [pscustomobject]@{ enabled = $false; projects = @('grp/proj'); jiraProjects = @{}; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        $r = Get-AutopilotNext -OfficeRoot $o.Office -Config $o.Config -Autopilot $off -JiraRows @(@{ key = 'SUPDEV-1'; action = 'create' })
        $r.enabled | Should -BeFalse
        @($r.items).Count | Should -Be 0
        @($r.jira).Count | Should -Be 0
    }
}

Describe 'autopilot commands' {
    It '/huddle-auto never asks me and writes outward only through the two allowed scripts' {
        $cmd = Get-Content -Raw -Encoding utf8 (Join-Path $script:RepoRoot '.claude' 'commands' 'huddle-auto.md')
        $cmd | Should -Match 'Never use AskUserQuestion'
        $cmd | Should -Match 'scripts/auto-issue\.ps1 -Key'
        $cmd | Should -Match 'scripts/auto-deliver\.ps1 -Id'
        $cmd | Should -Match 'scripts/notify-decision\.ps1'
        $cmd | Should -Not -Match 'glab issue create'
        $cmd | Should -Not -Match 'glab mr create'
    }

    It '/huddle-decide asks with AskUserQuestion and records with the scripts' {
        $cmd = Get-Content -Raw -Encoding utf8 (Join-Path $script:RepoRoot '.claude' 'commands' 'huddle-decide.md')
        $cmd | Should -Match 'AskUserQuestion'
        $cmd | Should -Match 'scripts/resolve-decision\.ps1'
        $cmd | Should -Match 'scripts/autopilot-jira-stop\.ps1'
    }
}

Describe 'Invoke-AutopilotStop' {
    BeforeAll {
        function Refused($O, [string]$Id, [object[]]$Checks, [string]$Head = ('b' * 40)) {
            Write-Json (Join-Path $O.Office 'work' $Id 'auto-deliver-refused.json') @{ at = '2026-12-08T10:00:00+08:00'; head = $Head; checks = $Checks }
        }
        function Set-Manual($O, [string]$Id) {
            $sp = Join-Path $O.Office 'work' $Id 'status.json'
            $s = Get-Content -Raw -Encoding utf8 -LiteralPath $sp | ConvertFrom-Json -AsHashtable
            $s.manualTest = @{ value = 'required'; reason = 'layout'; head = ('b' * 40); verified = $null }
            Write-Json $sp $s
        }
    }

    It 'raises a manual-test G2 when the manual test is the only failed check' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        Set-Manual $o $id
        Refused $o $id @(@{ name = 'manual-test'; ok = $false; detail = 'required: layout' }, @{ name = 'full-tests'; ok = $true; detail = 'ok' })
        $r = Invoke-AutopilotStop -OfficeRoot $o.Office -Id $id -Now $script:T0
        $r.kind | Should -Be 'manual-test'
        (Decision $o $id $r.decision).kind | Should -Be 'manual-test'
    }

    It 'raises an autopilot-stop G2 for any other failed check' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        Set-Manual $o $id
        Refused $o $id @(@{ name = 'manual-test'; ok = $false; detail = 'required' }, @{ name = 'no-test-removal'; ok = $false; detail = 'removes a test' })
        $r = Invoke-AutopilotStop -OfficeRoot $o.Office -Id $id -Now $script:T0
        $r.kind | Should -Be 'autopilot-stop'
        @($r.failed) | Should -Be @('manual-test', 'no-test-removal')
    }

    It 'refuses a record made for another build' {
        $o = New-Office
        $id = Add-Item $o 7 'READY'
        Refused $o $id @(@{ name = 'full-tests'; ok = $false; detail = 'x' }) -Head ('c' * 40)
        { Invoke-AutopilotStop -OfficeRoot $o.Office -Id $id -Now $script:T0 } | Should -Throw '*another build*'
    }
}

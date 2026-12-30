# The council gate of autopilot (SPEC §3.14): for a project in `councilProjects`, autopilot starts on
# a work item only after the council's scout left a note with verdict `take`. Office folders in
# $TestDrive; no GitLab.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Council.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Autopilot.psm1') -Force
    $script:T0 = [datetime]::new(2026, 12, 8, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Seen = '2026-12-20T01:00:00.0000000+00:00'

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function Write-Json([string]$Path, $Value) { W $Path ($Value | ConvertTo-Json -Depth 8) }

    function New-Office([string[]]$Council = @('grp/proj')) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $configPath = Join-Path $root 'office.json'
        Write-Json $configPath @{
            workspaceRoot = (Join-Path $root 'ws'); unknownProject = 'auto-clone'
            maxAutoRounds = 3; maxActiveBuilds = 1; retentionDays = 30
            projects = @(@{ match = 'grp/proj'; repoPath = (Join-Path $root 'mine'); baseBranch = 'main'; commands = @{ build = $null; test = 'pwsh -c test' } })
        }
        [pscustomobject]@{
            Office = (Join-Path $root 'office'); Config = (Get-OfficeConfig -Path $configPath)
            Autopilot = [pscustomobject]@{ enabled = $true; projects = @('grp/*'); councilProjects = $Council; jiraProjects = @{}; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        }
    }
    # office/assigned.json with grp/proj#<iid>, its issue last changed at $Updated.
    function Set-Assigned($O, [int[]]$Iids, [string]$Updated = $script:Seen) {
        Write-Json (Join-Path $O.Office 'assigned.json') @{
            fetchedAt = '2026-12-20T02:00:00+00:00'
            items = @($Iids | ForEach-Object { @{ reference = "grp/proj#$_"; title = "Item $_"; webUrl = "https://example.invalid/$_"; updatedAt = $Updated } })
        }
    }
    function Set-Note($O, [int]$Iid, [string]$Verdict, [string]$IssueUpdatedAt = $script:Seen) {
        Write-Json (Join-Path $O.Office 'council' "grp-proj-$Iid.json") @{
            ref = "grp/proj#$Iid"; id = "grp-proj-$Iid"; at = '2026-12-20T09:30:00+08:00'; issueUpdatedAt = $IssueUpdatedAt
            verdict = $Verdict; summary = 's'
        }
    }
    function Gate($O, [int]$Iid, [switch]$RequireCurrent, [string]$Project = 'grp/proj') {
        Test-AutopilotCouncil -OfficeRoot $O.Office -Autopilot $O.Autopilot -ProjectPath $Project -Iid $Iid -RequireCurrent:$RequireCurrent
    }
}

Describe 'Get-AutopilotConfig councilProjects' {
    It 'is empty when left out and read when given' {
        $p = Join-Path $TestDrive 'a.json'; Write-Json $p @{ enabled = $true; projects = @('a/b') }
        @((Get-AutopilotConfig -Path $p).councilProjects).Count | Should -Be 0
        Write-Json $p @{ enabled = $true; projects = @('a/b', 'c/d'); councilProjects = @('a/b') }
        (Get-AutopilotConfig -Path $p).councilProjects | Should -Be @('a/b')
    }

    It 'rejects <case>' -ForEach @(
        @{ case = 'a string'; value = 'a/b' }
        @{ case = 'an empty entry'; value = @('') }
    ) {
        $p = Join-Path $TestDrive 'b.json'; Write-Json $p @{ enabled = $true; projects = @('a/b'); councilProjects = $value }
        { Get-AutopilotConfig -Path $p } | Should -Throw '*councilProjects*'
    }
}

Describe 'Test-AutopilotCouncil' {
    It 'asks nothing of a project without a gate' {
        $o = New-Office -Council @()
        $g = Gate $o 7
        $g.required | Should -BeFalse
        $g.pass | Should -BeTrue
        (Gate (New-Office) 7 -Project 'grp/other').pass | Should -BeTrue
    }

    It 'works for an autopilot object without the property' {
        $o = New-Office
        $o.Autopilot = [pscustomobject]@{ enabled = $true; projects = @('grp/proj') }
        (Gate $o 7).pass | Should -BeTrue
    }

    It 'holds a work item the council has not discussed' {
        $o = New-Office; Set-Assigned $o 7
        $g = Gate $o 7 -RequireCurrent
        $g.required | Should -BeTrue
        $g.pass | Should -BeFalse
        $g.reason | Should -BeLike '*not discussed*'
    }

    It 'holds on verdict <verdict>' -ForEach @(@{ verdict = 'ask' }, @{ verdict = 'skip' }, @{ verdict = 'maybe' }) {
        $o = New-Office; Set-Assigned $o 7; Set-Note $o 7 $verdict
        (Gate $o 7 -RequireCurrent).pass | Should -BeFalse
        (Gate $o 7).pass | Should -BeFalse
    }

    It 'lets a current note with verdict take through' {
        $o = New-Office; Set-Assigned $o 7; Set-Note $o 7 'take'
        $g = Gate $o 7 -RequireCurrent
        $g.pass | Should -BeTrue
        $g.reason | Should -BeLike "*'take'*"
    }

    It 'holds when the issue changed after the note, or left the assigned list' {
        $o = New-Office; Set-Note $o 7 'take'
        Set-Assigned $o 7 -Updated '2026-12-21T01:00:00.0000000+00:00'
        (Gate $o 7 -RequireCurrent).pass | Should -BeFalse
        Set-Assigned $o 8
        (Gate $o 7 -RequireCurrent).pass | Should -BeFalse
        Remove-Item (Join-Path $o.Office 'assigned.json')
        (Gate $o 7 -RequireCurrent).pass | Should -BeFalse
    }

    It 'does not ask for a current note once the item is registered' {
        $o = New-Office; Set-Note $o 7 'take'
        Set-Assigned $o 7 -Updated '2026-12-21T01:00:00.0000000+00:00'
        (Gate $o 7).pass | Should -BeTrue
    }
}

Describe 'Get-AutopilotNext with a council gate' {
    It 'takes only what the council said to take; later steps are not gated' {
        $o = New-Office
        $ids = @{}
        foreach ($iid in 1, 2, 3) {
            $ids[$iid] = (Register-OfficeWorkItem -OfficeRoot $o.Office -ProjectPath 'grp/proj' -Iid $iid -Title "Item $iid" -WebUrl "https://example.invalid/$iid" -Now $script:T0).id
        }
        foreach ($st in 'BRIEFED', 'PLANNED', 'BUILDING', 'TESTING') {
            $null = Set-OfficeWorkItemState -OfficeRoot $o.Office -Id $ids[3] -State $st -DecisionId $(if ($st -ceq 'BUILDING') { 99 }) -Now $script:T0
        }
        Set-Note $o 1 'take'; Set-Note $o 2 'ask'
        $r = Get-AutopilotNext -OfficeRoot $o.Office -Config $o.Config -Autopilot $o.Autopilot -JiraRows @()
        $next = @{}; foreach ($i in $r.items) { $next[$i.id] = $i }
        $next[$ids[1]].next | Should -Be 'take'
        $next[$ids[2]].next | Should -Be 'stopped'
        $next[$ids[2]].reason | Should -BeLike "*council gate*'ask'*"
        $next[$ids[3]].next | Should -Be 'build'
    }
}

Describe 'huddle-tick.ps1 wiring' {
    It 'passes the gate to the tick only for an autopilot pass with councilProjects' {
        $text = Get-Content -Raw (Join-Path $script:RepoRoot 'scripts' 'huddle-tick.ps1')
        $text | Should -Match 'InboxHold'
        $text | Should -Match 'Test-AutopilotCouncil .* -RequireCurrent'
        (Get-Command Invoke-HuddleTick -Module Huddle -ErrorAction Ignore) ?? (Import-Module (Join-Path $script:RepoRoot 'scripts' 'Huddle.psm1') -PassThru) | Out-Null
        (Get-Command Invoke-HuddleTick).Parameters.ContainsKey('InboxHold') | Should -BeTrue
    }
}

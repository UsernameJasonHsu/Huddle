# Unattended office (SPEC §3.18): when office-auto.ps1 starts a session and when it waits. Office folders
# in $TestDrive; no session, no GitLab.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'AutoRun.psm1') -Force
    $script:Now = [datetime]::new(2026, 12, 30, 15, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }
    function New-Office { Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8)) 'office' }
    function Add-Inbox([string]$Office, [int]$Id, [string]$Ref) {
        W (Join-Path $Office 'inbox' "$Id.json") (@{ id = $Id; reference = $Ref; title = 't'; issueUpdatedAt = '2026-12-30T01:00:00.000Z' } | ConvertTo-Json)
    }
    function Auto([string[]]$Projects = @('grp/auto'), [string[]]$Council = @()) {
        [pscustomobject]@{ enabled = $true; projects = $Projects; councilProjects = $Council; jiraProjects = @{}; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
    }
    function Next([object[]]$Items = @(), [object[]]$Jira = @(), [bool]$Enabled = $true) {
        [pscustomobject]@{ ok = $true; enabled = $Enabled; items = $Items; jira = $Jira }
    }
    function Item([string]$Ref, [string]$State, [string]$Step) { [pscustomobject]@{ id = 'x'; ref = $Ref; state = $State; next = $Step; reason = '' } }
}

Describe 'Get-AutoRunAutopilotWork' {
    It 'finds nothing in an empty office, and nothing while autopilot is off' {
        $office = New-Office
        (Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot (Auto) -Next (Next)).needed | Should -BeFalse
        Add-Inbox $office 1 'grp/auto#1'
        (Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot (Auto) -Next (Next -Enabled $false)).needed | Should -BeFalse
    }

    It 'counts the steps that are autopilot''s own and leaves what waits for me' {
        $next = Next @((Item 'grp/auto#1' 'READY' 'deliver'), (Item 'grp/auto#2' 'BLOCKED' 'stopped')) @(
            [pscustomobject]@{ key = 'K-1'; next = 'draft' }, [pscustomobject]@{ key = 'K-2'; next = 'skip' }, [pscustomobject]@{ key = 'K-3'; next = 'stopped' })
        $w = Get-AutoRunAutopilotWork -OfficeRoot (New-Office) -Autopilot (Auto) -Next $next
        $w.needed | Should -BeTrue
        $w.reasons | Should -Be @('item grp/auto#1 READY deliver', 'jira K-1 draft')
    }

    It 'counts an inbox file of an autopilot project only' {
        $office = New-Office
        Add-Inbox $office 1 'grp/auto#1'
        Add-Inbox $office 2 'grp/other#2'
        W (Join-Path $office 'inbox' '3.json') 'not json'
        (Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot (Auto) -Next (Next)).reasons | Should -Be @('inbox grp/auto#1')
    }

    It 'leaves an inbox file of a council project until the scout noted take' {
        $office = New-Office
        Add-Inbox $office 1 'grp/auto#1'
        $auto = Auto -Council @('grp/auto')
        (Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot $auto -Next (Next)).needed | Should -BeFalse
        W (Join-Path $office 'assigned.json') (@{ fetchedAt = '2026-12-30T15:00:00+08:00'; items = @(@{ id = '1'; reference = 'grp/auto#1'; title = 't'; updatedAt = '2026-12-30T01:00:00.0000000Z' }) } | ConvertTo-Json -Depth 4)
        W (Join-Path $office 'council' 'grp-auto-1.json') (@{ ref = 'grp/auto#1'; verdict = 'take'; at = '2026-12-30T14:00:00+08:00'; issueUpdatedAt = '2026-12-30T01:00:00.0000000Z' } | ConvertTo-Json)
        (Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot $auto -Next (Next)).needed | Should -BeTrue
    }

    It 'gives another signature when an item moved' {
        $office = New-Office
        $a = Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot (Auto) -Next (Next @((Item 'grp/auto#1' 'BUILDING' 'build')))
        $b = Get-AutoRunAutopilotWork -OfficeRoot $office -Autopilot (Auto) -Next (Next @((Item 'grp/auto#1' 'TESTING' 'build')))
        $a.signature | Should -Not -Be $b.signature
    }
}

Describe 'Get-AutoRunScoutWork' {
    It 'needs a session only for an item the scout would look at' {
        $item = [pscustomobject]@{ ref = 'grp/proj#4'; updatedAt = '2026-12-30T01:00:00Z' }
        (Get-AutoRunScoutWork -Next ([pscustomobject]@{ ok = $true; stale = $false; next = $item })).signature | Should -Be 'scout grp/proj#4 2026-12-30T01:00:00Z'
        (Get-AutoRunScoutWork -Next ([pscustomobject]@{ ok = $true; stale = $false; next = $null })).needed | Should -BeFalse
        (Get-AutoRunScoutWork -Next ([pscustomobject]@{ ok = $true; stale = $true; next = $item })).needed | Should -BeFalse
        (Get-AutoRunScoutWork -Next ([pscustomobject]@{ ok = $false; error = 'x' })).needed | Should -BeFalse
    }
}

Describe 'Test-AutoRunBackoff' {
    It 'waits only while the same work is left and the time has not passed' {
        $state = Join-Path (New-Office) 'auto' 'state.json'
        Test-AutoRunBackoff -StatePath $state -Kind 'autopilot' -Signature 'a' -Now $script:Now | Should -BeFalse
        Save-AutoRunResult -StatePath $state -Kind 'autopilot' -Signature 'a' -Now $script:Now
        Test-AutoRunBackoff -StatePath $state -Kind 'autopilot' -Signature 'a' -Minutes 60 -Now $script:Now.AddMinutes(10) | Should -BeTrue
        Test-AutoRunBackoff -StatePath $state -Kind 'autopilot' -Signature 'b' -Minutes 60 -Now $script:Now.AddMinutes(10) | Should -BeFalse
        Test-AutoRunBackoff -StatePath $state -Kind 'autopilot' -Signature 'a' -Minutes 60 -Now $script:Now.AddMinutes(61) | Should -BeFalse
        Test-AutoRunBackoff -StatePath $state -Kind 'scout' -Signature 'a' -Minutes 60 -Now $script:Now.AddMinutes(10) | Should -BeFalse
    }

    It 'never waits for an empty signature and keeps the other kind''s record' {
        $state = Join-Path (New-Office) 'auto' 'state.json'
        Save-AutoRunResult -StatePath $state -Kind 'scout' -Signature 's' -Now $script:Now
        Save-AutoRunResult -StatePath $state -Kind 'autopilot' -Signature '' -Now $script:Now
        Test-AutoRunBackoff -StatePath $state -Kind 'autopilot' -Signature '' -Now $script:Now | Should -BeFalse
        Test-AutoRunBackoff -StatePath $state -Kind 'scout' -Signature 's' -Now $script:Now.AddMinutes(1) | Should -BeTrue
    }
}

# T5: scripts/session-brief.ps1 keeps the ranked list exactly as before and appends the office status.
# The script runs for real in a sandbox copy where WorkItems.psm1 is replaced by a stub (no GitLab).
# tests/fixtures/session-brief/snapshot.json was recorded from the script BEFORE the office section existed.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures' 'session-brief'
    $script:Snapshot = Get-Content -Raw -Encoding utf8 (Join-Path $script:Fixtures 'snapshot.json') | ConvertFrom-Json -AsHashtable
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force

    function New-Sandbox {
        $sb = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $scripts = Join-Path $sb 'scripts'
        New-Item -ItemType Directory -Path $scripts -Force | Out-Null
        foreach ($f in 'session-brief.ps1', 'office-brief.ps1', 'Office.psm1', 'Vault.psm1', 'VaultBoard.psm1', 'Huddle.psm1') {
            Copy-Item (Join-Path $script:RepoRoot 'scripts' $f) $scripts
        }
        Copy-Item (Join-Path $script:Fixtures 'WorkItems.stub.psm1') (Join-Path $scripts 'WorkItems.psm1')
        $sb
    }

    function Invoke-Brief {
        param([string]$Sandbox, [string]$Mode = 'items')
        $env:BRIEF_STUB_MODE = $Mode
        try { $raw = & pwsh -NoProfile -File (Join-Path $Sandbox 'scripts' 'session-brief.ps1') }
        finally { Remove-Item Env:BRIEF_STUB_MODE -ErrorAction SilentlyContinue }
        $j = ($raw -join "`n") | ConvertFrom-Json
        $norm = { param($s) $s -replace '\d{4}-\d{2}-\d{2} \d{2}:\d{2}', '<STAMP>' }
        [pscustomobject]@{
            Display = & $norm $j.systemMessage
            Context = & $norm $j.hookSpecificOutput.additionalContext
        }
    }
}

Describe 'session-brief.ps1' {
    Context 'the ranked work item list is unchanged (snapshot)' {
        It 'keeps the <Mode> output as a byte-for-byte prefix' -ForEach @(
            @{ Mode = 'items' }, @{ Mode = 'empty' }, @{ Mode = 'fail' }
        ) {
            $r = Invoke-Brief (New-Sandbox) $Mode
            $r.Context.StartsWith($script:Snapshot[$Mode].additionalContext + "`n`n", [StringComparison]::Ordinal) | Should -BeTrue
            $r.Display.StartsWith($script:Snapshot[$Mode].systemMessage + "`n`n", [StringComparison]::Ordinal) | Should -BeTrue
        }
    }

    Context 'work items that already have an open MR get a section of their own' {
        BeforeAll {
            function Invoke-BriefWithMrs([string]$OpenMr) {
                $env:BRIEF_STUB_OPENMR = $OpenMr
                try { Invoke-Brief (New-Sandbox) } finally { Remove-Item Env:BRIEF_STUB_OPENMR -ErrorAction SilentlyContinue }
            }
        }

        It 'lists items without an MR first and items with an open MR after, each keeping its rank' {
            $r = Invoke-BriefWithMrs '348'
            $r.Context | Should -Match 'Open work items assigned to me: 2\.'
            $todo = $r.Context.IndexOf('### Not started or still in progress (no open MR): 1')
            $review = $r.Context.IndexOf('### MR already open, waiting for review or merge: 1')
            $todo | Should -BeGreaterThan 0
            $review | Should -BeGreaterThan $todo
            # portal#407 is rank 2 and still needs work; SupportDesk#348 is rank 1 and has MR !573.
            $r.Context.IndexOf('| 2 | corp/portal/portal#407 | PDF exports | priority::medium (fallback) |') | Should -BeGreaterThan $todo
            $r.Context.IndexOf('| 2 | corp/portal/portal#407 |') | Should -BeLessThan $review
            $r.Context | Should -Match ([regex]::Escape('| 1 | acme/SupportDesk#348 | Check TEST disk quota \| threshold | !573 | priority::high (fallback) | 37 | - |'))
            $r.Context.IndexOf('| 1 | acme/SupportDesk#348 |') | Should -BeGreaterThan $review
            $r.Display | Should -Match 'MR already open, waiting for review or merge \(1\):'
            $r.Display | Should -Match ([regex]::Escape('1. acme/SupportDesk#348  [priority::high (fallback)]  idle 37d  due -  MR !573'))
            $r.Display.IndexOf('2. corp/portal/portal#407') | Should -BeLessThan $r.Display.IndexOf('MR already open')
        }

        It 'says so when every item already has an open MR, and marks a draft MR' {
            $r = Invoke-BriefWithMrs 'all'
            $r.Context | Should -Match '### Not started or still in progress \(no open MR\): 0'
            $r.Context | Should -Match 'None: every open work item already has an open MR\.'
            $r.Context | Should -Match '### MR already open, waiting for review or merge: 2'
            $r.Context | Should -Match ([regex]::Escape('| 2 | corp/portal/portal#407 | PDF exports | !514 (draft) |'))
        }

        It 'keeps the single table and says which items could not be checked when the lookup fails' {
            $r = Invoke-BriefWithMrs 'error'
            $r.Context | Should -Not -Match '### '
            $r.Context | Should -Match 'MR lookup failed for: corp/portal/portal#407\. These items are listed as having no open MR; that is not confirmed\.'
            $r.Display | Should -Match 'MR lookup failed for 1 item\(s\)'
        }
    }

    Context 'items in my personal projects get a last section of their own' {
        BeforeAll {
            function Invoke-BriefWithPersonal([string]$Personal, [string]$OpenMr, [string]$Mode = 'items') {
                $env:BRIEF_STUB_PERSONAL = $Personal
                $env:BRIEF_STUB_OPENMR = $OpenMr
                try { Invoke-Brief (New-Sandbox) $Mode }
                finally { Remove-Item Env:BRIEF_STUB_PERSONAL, Env:BRIEF_STUB_OPENMR -ErrorAction SilentlyContinue }
            }
        }

        It 'lists them after the assigned work, keeping their rank, with their open MR' {
            $r = Invoke-BriefWithPersonal 'add' '348'
            $r.Context | Should -Match 'Open work items assigned to me: 4\. 2 of them are in my personal projects'
            # The two sections above hold assigned work only.
            $r.Context | Should -Match '### Not started or still in progress \(no open MR\): 1'
            $r.Context | Should -Match '### MR already open, waiting for review or merge: 1'
            $review = $r.Context.IndexOf('### MR already open')
            $personal = $r.Context.IndexOf('### Personal projects (my own, not assigned work): 2')
            $personal | Should -BeGreaterThan $review
            $r.Context.IndexOf('| 3 | me/sandbox#5 | Median \| helper | - | unset | 2 | - |') | Should -BeGreaterThan $personal
            $r.Context.IndexOf('| 4 | me/sandbox#6 | Variance | !4 | unset | 1 | - |') | Should -BeGreaterThan $personal
            $r.Context.IndexOf('me/sandbox#6') | Should -BeGreaterThan $personal
            $r.Display | Should -Match 'Personal projects \(2\):'
            $r.Display.IndexOf('3. me/sandbox#5') | Should -BeGreaterThan $r.Display.IndexOf('Personal projects (2):')
            $r.Display | Should -Match ([regex]::Escape('4. me/sandbox#6  [unset]  idle 1d  due -  MR !4'))
        }

        It 'keeps the single table for assigned work when no assigned item has an open MR' {
            $r = Invoke-BriefWithPersonal 'add' ''
            $r.Context | Should -Not -Match '### Not started'
            $r.Context | Should -Not -Match '### MR already open'
            $r.Context.IndexOf('| 2 | corp/portal/portal#407 |') | Should -BeLessThan $r.Context.IndexOf('### Personal projects')
        }

        It 'uses the singular for one personal item, and limits "every open ... has an open MR" to assigned work' {
            $r = Invoke-BriefWithPersonal 'one' 'all'
            $r.Context | Should -Match 'Open work items assigned to me: 3\. 1 of them is in my personal projects'
            $r.Context | Should -Match '### Not started or still in progress \(no open MR\): 0'
            $r.Context | Should -Match 'None: every open assigned work item already has an open MR\.'
            # The personal item has no open MR, so the unqualified sentence would be wrong here.
            $r.Context | Should -Not -Match 'None: every open work item already'
            $r.Context | Should -Match ([regex]::Escape('| 3 | me/sandbox#5 | Median \| helper | - | unset |'))
        }

        It 'says so when every open item is in a personal project' {
            $r = Invoke-BriefWithPersonal 'only' ''
            $r.Context | Should -Match 'No open assigned work: every open item is in my personal projects\.'
            $r.Context | Should -Match '### Personal projects \(my own, not assigned work\): 2'
            $r.Context | Should -Match ([regex]::Escape('| 1 | me/sandbox#5 |'))
        }

        It 'keeps the section, empty, when personal projects are configured and none has an open item' {
            $r = Invoke-BriefWithPersonal 'none' '348'
            $r.Context | Should -Match 'Open work items assigned to me: 2\. Already ranked'
            $personal = $r.Context.IndexOf("### Personal projects (my own, not assigned work): 0`n`nNo open item in my personal projects is assigned to me.")
            $personal | Should -BeGreaterThan $r.Context.IndexOf('### MR already open')
            $r.Context.IndexOf('## Office status') | Should -BeGreaterThan $personal
            # No table follows the empty section.
            $r.Context.Substring($personal, $r.Context.IndexOf('## Office status') - $personal) | Should -Not -Match '\| # \|'
            $r.Display | Should -Match 'Personal projects \(0\)'
            $r.Display.IndexOf('Personal projects (0)') | Should -BeGreaterThan $r.Display.IndexOf('MR already open')
        }

        It 'keeps the empty section when no work item at all is assigned to me' {
            $r = Invoke-BriefWithPersonal 'none' '' 'empty'
            $r.Context | Should -Match 'No open work items are assigned to me\.'
            $r.Context | Should -Match '### Personal projects \(my own, not assigned work\): 0'
            $r.Display | Should -Match 'Personal projects \(0\)'
        }

        It 'shows no personal section when personal projects are not configured' {
            $r = Invoke-Brief (New-Sandbox)
            $r.Context | Should -Not -Match 'Personal projects'
            $r.Display | Should -Not -Match 'Personal projects'
        }
    }

    Context 'Jira issues assigned to me' {
        BeforeAll {
            function Invoke-BriefWithJira([string]$Jira, [string]$Mode = 'items') {
                $env:BRIEF_STUB_JIRA = $Jira
                try { Invoke-Brief (New-Sandbox) $Mode } finally { Remove-Item Env:BRIEF_STUB_JIRA -ErrorAction SilentlyContinue }
            }
        }

        It 'shows nothing about Jira when jiraHost is not configured' {
            $r = Invoke-Brief (New-Sandbox)
            $r.Context | Should -Not -Match 'Jira issues'
            $r.Display | Should -Not -Match 'Jira'
        }

        It 'lists them after the ranked list and before the office status, with the matching work item' {
            $r = Invoke-BriefWithJira 'issues'
            $r.Context.StartsWith($script:Snapshot['items'].additionalContext + "`n`n", [StringComparison]::Ordinal) | Should -BeTrue
            $jira = $r.Context.IndexOf('## Jira issues assigned to me (host: jira.example): 2')
            $jira | Should -BeGreaterThan 0
            $r.Context.IndexOf('## Office status') | Should -BeGreaterThan $jira
            $r.Context | Should -Match ([regex]::Escape('| SUPDEV-7 | Quota \| check | In Progress | High | 2 | - | acme/SupportDesk#348 | https://jira.example/browse/SUPDEV-7 |'))
            $r.Context | Should -Match ([regex]::Escape('| SUPDEV-9 | Report export | Open | Medium | 11 | 2026-12-05 | - | https://jira.example/browse/SUPDEV-9 |'))
            $r.Context | Should -Match 'Only the first 2 of 3 matching Jira issues are listed\.'
            $r.Display | Should -Match ([regex]::Escape('SUPDEV-7  [In Progress, High]  idle 2d  due -  GitLab acme/SupportDesk#348'))
        }

        It 'says so when nothing is assigned in Jira' {
            $r = Invoke-BriefWithJira 'empty'
            $r.Context | Should -Match '## Jira issues assigned to me \(host: jira\.example\): 0'
            $r.Context | Should -Match 'No unresolved Jira issue is assigned to me\.'
        }

        It 'reports a failed Jira read and keeps the work item list and the office status' {
            $r = Invoke-BriefWithJira 'error'
            $r.Context.StartsWith($script:Snapshot['items'].additionalContext + "`n`n", [StringComparison]::Ordinal) | Should -BeTrue
            $r.Context | Should -Match '## Jira issues unavailable'
            $r.Context | Should -Match 'Environment variable STUB_JIRA_TOKEN is not set'
            $r.Context | Should -Match '## Office status'
            $r.Display | Should -Match 'Jira issues unavailable: Environment variable STUB_JIRA_TOKEN'
        }

        It 'still lists Jira issues when GitLab could not be read' {
            $r = Invoke-BriefWithJira 'issues' 'fail'
            $r.Context | Should -Match '## Work item brief unavailable'
            $r.Context | Should -Match '## Jira issues assigned to me \(host: jira\.example\): 2'
        }
    }

    It 'reports an idle office when there is no office folder, without failing' {
        $sb = New-Sandbox
        Test-Path (Join-Path $sb 'office') | Should -BeFalse
        $r = Invoke-Brief $sb
        $r.Context | Should -Match '## Office status'
        $r.Context | Should -Match 'Office idle'
        $r.Display | Should -Match 'Office: idle'
    }

    It 'lists office work items with state and pending decisions' {
        $sb = New-Sandbox
        $office = Join-Path $sb 'office'
        $a = (Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'acme/SupportDesk' -Iid 348 -Title 'Disk | quota' -WebUrl 'u1').id
        $b = (Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'corp/portal/portal' -Iid 407 -Title 'Gateway' -WebUrl 'u2').id
        Set-OfficeWorkItemState -OfficeRoot $office -Id $b -State 'BRIEFED' | Out-Null
        Set-OfficeWorkItemPendingDecision -OfficeRoot $office -Id $b -DecisionId 2 | Out-Null

        $r = Invoke-Brief $sb
        $r.Context | Should -Match 'Work items in the office: 2\. Pending decisions: 1\.'
        $r.Context | Should -Match ([regex]::Escape('| acme/SupportDesk#348 | Disk \| quota | NEW | - |'))
        $r.Context | Should -Match ([regex]::Escape("| corp/portal/portal#407 | Gateway | BRIEFED | office/work/$b/decisions/2.md |"))
        $r.Display | Should -Match ([regex]::Escape('corp/portal/portal#407  BRIEFED  decision #2 pending'))
        $a | Should -Not -BeNullOrEmpty
    }

    Context 'delivered MRs are read live (T20)' {
        BeforeAll {
            function New-DeliveredSandbox {
                $sb = New-Sandbox
                $office = Join-Path $sb 'office'
                $id = (Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'a/b' -Iid 5 -Title 't' -WebUrl 'u').id
                foreach ($s in 'BRIEFED', 'PLANNED') { $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $id -State $s }
                $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $id -State 'BUILDING' -DecisionId 1
                foreach ($s in 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY', 'DELIVERED') { $null = Set-OfficeWorkItemState -OfficeRoot $office -Id $id -State $s }
                $status = Get-OfficeWorkItem -OfficeRoot $office -Id $id
                $status.mr = [ordered]@{ iid = 9; url = 'https://gitlab.example/a/b/-/merge_requests/9'; sha = 'abc'; at = '2026-11-05T10:00:00+08:00' }
                [IO.File]::WriteAllText((Join-Path $office 'work' $id 'status.json'), ($status | ConvertTo-Json -Depth 10), [Text.UTF8Encoding]::new($false))
                [pscustomobject]@{ Sandbox = $sb; Office = $office; Id = $id }
            }
        }

        It 'shows a merge that happened since the last tick' {
            $d = New-DeliveredSandbox
            $env:BRIEF_STUB_MR = 'merged'
            try { $r = Invoke-Brief $d.Sandbox } finally { Remove-Item Env:BRIEF_STUB_MR -ErrorAction SilentlyContinue }
            $r.Context | Should -Match '\| a/b#5 \| t \| DELIVERED \| - \| !9 merged 2026-11-0\d \|'
            $r.Display | Should -Match 'a/b#5  DELIVERED  !9 merged'
            $r.Context | Should -Not -Match 'could not be refreshed'
            (Get-OfficeWorkItem -OfficeRoot $d.Office -Id $d.Id).mr.state | Should -Be 'merged'
        }

        It 'keeps the last recorded status and says so when GitLab cannot be read' {
            $d = New-DeliveredSandbox
            $r = Invoke-Brief $d.Sandbox
            $r.Context | Should -Match '!9 \(not checked yet\)'
            $r.Context | Should -Match 'MR status could not be refreshed'
            $r.Display | Should -Match 'MR status could not be refreshed'
        }

        It 'adds no note when there is nothing to read' {
            $r = Invoke-Brief (New-Sandbox)
            $r.Context | Should -Not -Match 'could not be refreshed'
        }
    }

    It 'still shows the work item list when the office folder is corrupt' {
        $sb = New-Sandbox
        $office = Join-Path $sb 'office'
        $id = (Register-OfficeWorkItem -OfficeRoot $office -ProjectPath 'p/q' -Iid 1 -Title 't' -WebUrl 'u').id
        Set-Content -LiteralPath (Join-Path $office 'work' $id 'status.json') -Value '{ not json'
        $r = Invoke-Brief $sb
        $r.Context.StartsWith($script:Snapshot['items'].additionalContext, [StringComparison]::Ordinal) | Should -BeTrue
        $r.Context | Should -Match '## Office status unavailable'
        $r.Display | Should -Match 'Office status unavailable'
    }
}

Describe 'office-brief.ps1 (/huddle)' {
    It 'prints the office status markdown' {
        $sb = New-Sandbox
        $out = (& pwsh -NoProfile -File (Join-Path $sb 'scripts' 'office-brief.ps1')) -join "`n"
        $out | Should -Match '## Office status'
        $out | Should -Match 'Office idle'
    }
}

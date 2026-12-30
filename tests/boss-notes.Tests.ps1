# scripts/BossNotes.psm1: which notes of an issue count as a boss's. GitLab is never contacted:
# Invoke-GitLabApi is mocked.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'scripts' 'BossNotes.psm1') -Force

    function New-TestNote {
        param([long]$Id, [string]$User, [string]$Body, [bool]$System = $false, [object]$At = '2026-12-23T01:02:03Z')
        @{ id = $Id; system = $System; body = $Body; created_at = $At; author = @{ username = $User; name = "Name of $User" } }
    }
    $script:Bosses = @{ bear = 'bossbear'; duck = 'bossduck' }
}

Describe 'ConvertFrom-BossNotesRef' {
    It 'reads group/project#iid, with nested groups' {
        $r = ConvertFrom-BossNotesRef -Ref 'corp/portal/portal#421'
        $r.project | Should -Be 'corp/portal/portal'
        $r.iid | Should -Be 421
    }
    It 'gives nothing for anything else' {
        ConvertFrom-BossNotesRef -Ref 'portal#421' | Should -BeNullOrEmpty
        ConvertFrom-BossNotesRef -Ref 'corp/portal/portal' | Should -BeNullOrEmpty
        ConvertFrom-BossNotesRef -Ref 'corp/portal#12 and more' | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-BossNotes' {
    It 'keeps only what a boss wrote, not system notes and not anybody else' {
        $notes = @(
            (New-TestNote -Id 1 -User 'bossbear' -Body 'assigned to @jason' -System $true),
            (New-TestNote -Id 2 -User 'project_1_bot' -Body 'a review'),
            (New-TestNote -Id 3 -User 'bossduck' -Body "looks`n  good to   me"),
            (New-TestNote -Id 4 -User 'bossbear' -Body 'ship it')
        )
        $out = @(ConvertTo-BossNotes -Notes $notes -Bosses $script:Bosses -Project 'corp/portal/portal' -Iid 421 -GitLabHost 'gitlab.example')
        $out.Count | Should -Be 2
        $out[0].who | Should -Be 'duck'
        $out[0].text | Should -Be 'looks good to me'
        $out[0].ref | Should -Be 'portal#421'
        $out[0].url | Should -Be 'https://gitlab.example/corp/portal/portal/-/issues/421#note_3'
        $out[1].who | Should -Be 'bear'
    }
    It 'cuts a long note and writes a DateTime as UTC text' {
        $note = New-TestNote -Id 9 -User 'bossduck' -Body ('x' * 400) -At ([datetime]::new(2026, 12, 23, 9, 0, 0, [DateTimeKind]::Utc))
        $out = @(ConvertTo-BossNotes -Notes @($note) -Bosses $script:Bosses -Project 'a/b' -Iid 1 -GitLabHost 'gitlab.example')
        $out[0].text.Length | Should -Be 301
        $out[0].at | Should -Be '2026-12-23T09:00:00Z'
    }
    It 'gives nothing for an issue without notes' {
        @(ConvertTo-BossNotes -Notes @() -Bosses $script:Bosses -Project 'a/b' -Iid 1 -GitLabHost 'gitlab.example').Count | Should -Be 0
    }
}

Describe 'ConvertTo-BossNotesFromTodos' {
    BeforeAll {
        function New-TestTodo {
            param([long]$Id, [string]$User, [string]$Body, [string]$Type = 'Issue', [int]$Iid = 7, [string]$Url = 'https://gitlab.example/g/p/-/issues/7#note_55')
            @{ id = $Id; body = $Body; created_at = '2026-12-23T02:00:00Z'; target_type = $Type; target_url = $Url
               author = @{ username = $User; name = "Name of $User" }; target = @{ iid = $Iid }; project = @{ path_with_namespace = 'g/p' } }
        }
    }
    It 'keeps the notes in which a boss named me, on an issue or a merge request, and nobody else''s' {
        $todos = @(
            (New-TestTodo -Id 1 -User 'teammate1' -Body '@jason please look'),
            (New-TestTodo -Id 2 -User 'bossduck' -Body "@jason  thanks`nagain"),
            (New-TestTodo -Id 3 -User 'bossbear' -Body '@jason review' -Type 'MergeRequest' -Iid 12 -Url 'https://gitlab.example/g/p/-/merge_requests/12#note_77'),
            (New-TestTodo -Id 4 -User 'bossbear' -Body 'an epic' -Type 'Epic')
        )
        $out = @(ConvertTo-BossNotesFromTodos -Todos $todos -Bosses $script:Bosses)
        $out.Count | Should -Be 2
        $out[0].who | Should -Be 'duck'
        $out[0].ref | Should -Be 'p#7'
        $out[0].id | Should -Be 55
        $out[0].text | Should -Be '@jason thanks again'
        $out[1].ref | Should -Be 'p!12'
        $out[1].id | Should -Be 77
    }
    It 'keeps a to-do without a note under its own id' {
        $out = @(ConvertTo-BossNotesFromTodos -Todos @((New-TestTodo -Id 9 -User 'bossduck' -Body 'see @jason' -Url 'https://gitlab.example/g/p/-/issues/7')) -Bosses $script:Bosses)
        $out[0].id | Should -Be 'todo9'
    }
}

Describe 'Get-BossNotes' {
    It 'reads every watched issue; one that fails is reported and hides nothing else' {
        Mock -ModuleName BossNotes Invoke-GitLabApi {
            if ($Endpoint -like '*issues/2/*') { throw 'no such issue' }
            , @(@{ id = 5; system = $false; body = 'hello'; created_at = '2026-12-23T01:00:00Z'; author = @{ username = 'bossduck'; name = 'Duck' } })
        }
        $read = Get-BossNotes -Config @{ bosses = $script:Bosses; watch = @('a/b#1', 'a/b#2', 'nonsense') } -GitLabHost 'gitlab.example'
        @($read.notes).Count | Should -Be 1
        $read.notes[0].who | Should -Be 'duck'
        @($read.errors).Count | Should -Be 2
        Should -Invoke -ModuleName BossNotes Invoke-GitLabApi -Times 2 -Exactly
    }
    It 'with "assigned" also reads the open issues assigned to me that have notes, each issue once' {
        Mock -ModuleName BossNotes Get-AssignedWorkItems {
            @(
                @{ user_notes_count = 3; references = @{ full = 'g/p#7' } },
                @{ user_notes_count = 0; references = @{ full = 'g/p#8' } },
                @{ user_notes_count = 1; references = @{ full = 'a/b#1' } }
            )
        }
        Mock -ModuleName BossNotes Invoke-GitLabApi {
            , @(@{ id = 5; system = $false; body = 'hello'; created_at = '2026-12-23T01:00:00Z'; author = @{ username = 'bossbear'; name = 'Bear' } })
        }
        $read = Get-BossNotes -Config @{ bosses = $script:Bosses; watch = @('a/b#1'); assigned = $true } -GitLabHost 'gitlab.example'
        @($read.assigned) | Should -Be @('g/p#7', 'a/b#1')
        @($read.notes).Count | Should -Be 2
        Should -Invoke -ModuleName BossNotes Invoke-GitLabApi -Times 2 -Exactly
    }
    It 'with "mentions" also reads my to-dos, and a note found both ways is kept once' {
        Mock -ModuleName BossNotes Invoke-GitLabApi {
            if ($Endpoint -like 'todos?action=mentioned*') {
                return , @(
                    @{ id = 1; body = 'hello'; created_at = '2026-12-23T01:00:00Z'; target_type = 'Issue'; target_url = 'https://gitlab.example/a/b/-/issues/1#note_5'
                       author = @{ username = 'bossduck'; name = 'Duck' }; target = @{ iid = 1 }; project = @{ path_with_namespace = 'a/b' } },
                    @{ id = 2; body = '@jason elsewhere'; created_at = '2026-12-23T03:00:00Z'; target_type = 'Issue'; target_url = 'https://gitlab.example/x/y/-/issues/4#note_8'
                       author = @{ username = 'bossduck'; name = 'Duck' }; target = @{ iid = 4 }; project = @{ path_with_namespace = 'x/y' } }
                )
            }
            if ($Endpoint -like 'todos?*') { return , @() }
            , @(@{ id = 5; system = $false; body = 'hello'; created_at = '2026-12-23T01:00:00Z'; author = @{ username = 'bossduck'; name = 'Duck' } })
        }
        $read = Get-BossNotes -Config @{ bosses = $script:Bosses; watch = @('a/b#1'); mentions = $true } -GitLabHost 'gitlab.example'
        @($read.notes | ForEach-Object { "$($_.ref)/$($_.id)" }) | Should -Be @('b#1/5', 'y#4/8')
        $read.mentions | Should -Be 1
        @($read.errors).Count | Should -Be 0
    }
    It 'without "assigned" does not ask for my issues' {
        Mock -ModuleName BossNotes Get-AssignedWorkItems { throw 'must not be called' }
        Mock -ModuleName BossNotes Invoke-GitLabApi { , @() }
        $read = Get-BossNotes -Config @{ bosses = $script:Bosses; watch = @('a/b#1') } -GitLabHost 'gitlab.example'
        @($read.errors).Count | Should -Be 0
        @($read.assigned).Count | Should -Be 0
    }
}

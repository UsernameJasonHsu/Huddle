# Replay page (agent visualization level 3, static): reading the work item files, runs, sections, the
# compressed time scale, and the HTML (escaping, no script). Fixture work item: prep, round 0, a G2
# rework round 1, delivery, with a 2-hour idle gap in round 1.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Replay.psm1') -Force
    $script:Utf8 = [Text.UTF8Encoding]::new($false)

    function New-ReplayFixture {
        $office = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $dir = Join-Path $office 'work' 'grp-proj-7'
        New-Item -ItemType Directory -Path (Join-Path $dir 'decisions') -Force | Out-Null
        $h = @(
            @{ from = 'NEW'; to = 'BRIEFED'; at = '2026-11-30T09:05:00+08:00'; decision = $null }
            @{ from = 'BRIEFED'; to = 'PLANNED'; at = '2026-11-30T09:10:00+08:00'; decision = $null }
            @{ from = 'PLANNED'; to = 'BUILDING'; at = '2026-11-30T09:12:00+08:00'; decision = 1 }
            @{ from = 'BUILDING'; to = 'TESTING'; at = '2026-11-30T09:30:00+08:00'; decision = $null }
            @{ from = 'TESTING'; to = 'READY'; at = '2026-11-30T09:40:00+08:00'; decision = $null }
            @{ from = 'READY'; to = 'BUILDING'; at = '2026-11-30T09:50:00+08:00'; decision = 2 }
            @{ from = 'BUILDING'; to = 'READY'; at = '2026-11-30T12:20:00+08:00'; decision = $null }
            @{ from = 'READY'; to = 'DELIVERED'; at = '2026-11-30T12:30:00+08:00'; decision = $null }
        )
        $status = [ordered]@{ id = 'grp-proj-7'; project = 'grp/proj'; iid = 7; title = 'Fix <b>it</b>'; webUrl = 'https://x/7'
            state = 'DELIVERED'; createdAt = '2026-11-30T09:00:00+08:00'; history = $h }
        [IO.File]::WriteAllText((Join-Path $dir 'status.json'), ($status | ConvertTo-Json -Depth 5), $script:Utf8)
        foreach ($d in @(
                @{ id = 1; gate = 'G1'; kind = 'g1'; ruling = @{ choice = 1; option = 'Approve'; at = '2026-11-30T09:12:00+08:00' } }
                @{ id = 2; gate = 'G2'; kind = 'rework'; ruling = @{ choice = 1; option = 'Rework'; at = '2026-11-30T09:50:00+08:00' } })) {
            [IO.File]::WriteAllText((Join-Path $dir 'decisions' "$($d.id).json"), ($d | ConvertTo-Json -Depth 4), $script:Utf8)
        }
        # UTC = local - 8h. The Builder of round 1 stops at 10:00 for background work, goes on after a
        # 2-hour gap and hands back at 12:15.
        $ev = @(
            '{"ts":"2026-11-30T01:01:00Z","role":"intake","agentId":"a1","kind":"spawn","summary":"brief"}'
            '{"ts":"2026-11-30T01:02:00Z","role":"intake","agentId":"a1","kind":"tool","action":"閱讀","target":"x.md","ok":true}'
            '{"ts":"2026-11-30T01:04:00Z","role":"intake","agentId":"a1","kind":"done","ok":true,"summary":"brief done"}'
            '{"ts":"2026-11-30T01:14:00Z","role":"builder","agentId":"b0","kind":"spawn","summary":"implement"}'
            '{"ts":"2026-11-30T01:15:00Z","role":"builder","agentId":"b0","kind":"tool","action":"寫程式","target":"a.py","ok":true}'
            '{"ts":"2026-11-30T01:16:00Z","role":"builder","agentId":"b0","kind":"tool","action":"測試中","target":"pytest","ok":false}'
            '{"ts":"2026-11-30T01:29:00Z","role":"builder","agentId":"b0","kind":"done","ok":true,"summary":"r0 done"}'
            '{"ts":"2026-11-30T01:31:00Z","role":"tester","agentId":"t0","kind":"spawn","summary":"test"}'
            '{"ts":"2026-11-30T01:38:00Z","role":"tester","agentId":"t0","kind":"done","ok":true,"summary":"pass"}'
            '{"ts":"2026-11-30T01:51:00Z","role":"builder","agentId":"b1","kind":"spawn","summary":"rework"}'
            '{"ts":"2026-11-30T02:00:00Z","role":"builder","agentId":"b1","kind":"done","ok":true,"summary":""}'
            '{"ts":"2026-11-30T04:05:00Z","role":"builder","agentId":"b1","kind":"tool","action":"commit","target":"git commit","ok":true}'
            '{"ts":"2026-11-30T04:15:00Z","role":"builder","agentId":"b1","kind":"done","ok":true,"summary":"r1 done"}'
            '{"ts":"2026-11-30T04:25:00Z","role":"builder","agentId":"b2","kind":"spawn","summary":"mr-draft"}'
            '{"ts":"2026-11-30T04:26:00Z","role":"builder","agentId":"b2","kind":"done","ok":true,"summary":"draft"}'
            '{"ts":"2026-11-30T04:29:00Z","role":"office","kind":"tool","action":"Huddle 腳本","target":"deliver-complete","ok":true}'
            '{"ts":"2026-12-01T10:00:00Z","role":"office","kind":"tool","action":"Huddle 腳本","target":"office-replay","ok":true}'
            'not json'
        )
        [IO.File]::WriteAllText((Join-Path $dir 'events.jsonl'), ($ev -join "`n"), $script:Utf8)
        $thread = @'
# Thread: grp/proj#7

### [2026-11-30 09:01] office-manager → intake · assign
Brief requested.

### [2026-11-30 09:29] builder → office-manager · done
r0 done <script>alert(1)</script>
refs: plan.md

### [2026-11-30 09:38] tester → builder · objection
fails & breaks

### [2026-11-30 09:50] user → office-manager · ruling
Rework please
'@
        [IO.File]::WriteAllText((Join-Path $dir 'thread.md'), $thread, $script:Utf8)
        [pscustomobject]@{ Office = $office; Dir = $dir }
    }
}

Describe 'Replay model' {
    BeforeAll {
        $script:F = New-ReplayFixture
        $script:M = Get-ReplayModel -WorkDir $script:F.Dir
    }

    It 'reads event timestamps as instants and skips its own runs and bad lines' {
        $ev = Read-ReplayEvents -Path (Join-Path $script:F.Dir 'events.jsonl')
        $ev.Count | Should -Be 16
        $ev[0].at | Should -Be ([DateTimeOffset]::Parse('2026-11-30T09:01:00+08:00'))
        @($ev | Where-Object { $_['target'] -eq 'office-replay' }).Count | Should -Be 0
        $ev[-1].lane | Should -Be 'office'
    }

    It 'reads thread headings with the item offset' {
        $t = Read-ReplayThread -Path (Join-Path $script:F.Dir 'thread.md') -Offset ([TimeSpan]::FromHours(8))
        $t.Count | Should -Be 4
        $t[0].at | Should -Be ([DateTimeOffset]::Parse('2026-11-30T01:01:00Z'))
        $t[0].from | Should -Be 'office'
        $t[1].text | Should -Be 'r0 done <script>alert(1)</script>'
        $t[2].kind | Should -Be 'objection'
    }

    It 'takes a run from its first spawn to its last done' {
        $b1 = $script:M.runs | Where-Object { $_.agentId -eq 'b1' }
        $b1.end | Should -Be ([DateTimeOffset]::Parse('2026-11-30T04:15:00Z'))
        $b1.doneSummary | Should -Be 'r1 done'
        $b1.tools.Count | Should -Be 1
        $script:M.runs.Count | Should -Be 5
    }

    It 'cuts prep, one section per round, and delivery' {
        @($script:M.sections | ForEach-Object { $_.key }) | Should -Be @('prep', 'r0', 'r1', 'deliver')
        ($script:M.sections | Where-Object key -eq 'r1').note | Should -Be 'G2 #2 rework'
        ($script:M.sections | Where-Object key -eq 'deliver').start | Should -Be ([DateTimeOffset]::Parse('2026-11-30T12:20:00+08:00'))
    }

    It 'marks G1, G2 and G3' {
        @($script:M.marks | ForEach-Object { $_.label }) | Should -Be @('G1 #1', 'G2 #2', 'G3')
    }

    It 'compresses an idle gap longer than 20 minutes into one break' {
        $a = [DateTimeOffset]::Parse('2026-11-30T00:00:00Z')
        $iv = @(, @($a, $a.AddMinutes(30))) + @(, @($a.AddMinutes(150), $a.AddMinutes(180)))
        $s = New-ReplayScale -Intervals $iv -Width 1016
        $s.spans.Count | Should -Be 2
        $s.activeSeconds | Should -Be 3600
        Get-ReplayX -Scale $s -At $a.AddMinutes(30) | Should -Be 500
        Get-ReplayX -Scale $s -At $a.AddMinutes(150) | Should -Be 516
        Get-ReplayX -Scale $s -At $a.AddMinutes(180) | Should -Be 1016
        Get-ReplayX -Scale $s -At $a.AddMinutes(90) | Should -Be 516
    }

    It 'keeps a gap of at most 20 minutes inside one span' {
        $a = [DateTimeOffset]::Parse('2026-11-30T00:00:00Z')
        $s = New-ReplayScale -Intervals @(@($a, $a.AddMinutes(10)), @($a.AddMinutes(30), $a.AddMinutes(40))) -Width 1000
        $s.spans.Count | Should -Be 1
    }
}

Describe 'Replay HTML' {
    BeforeAll {
        $script:F = New-ReplayFixture
        $script:Html = ConvertTo-ReplayHtml -Model (Get-ReplayModel -WorkDir $script:F.Dir) -GeneratedAt ([datetime]'2026-12-01')
    }

    It 'has no script and escapes item text' {
        $script:Html | Should -Not -Match '<script'
        $script:Html | Should -Match '&lt;script&gt;alert\(1\)&lt;/script&gt;'
        $script:Html | Should -Match 'Fix &lt;b&gt;it&lt;/b&gt;'
        $script:Html | Should -Match 'fails &amp; breaks'
    }

    It 'draws an overview and one labelled diagram per section' {
        ([regex]::Matches($script:Html, '<svg role="img"')).Count | Should -Be 5
        $script:Html | Should -Match 'aria-labelledby="sec-r1-title sec-r1-desc"'
        $script:Html | Should -Match '>G3<'
        $script:Html | Should -Match 'class="tick fail"'
        $script:Html | Should -Match 'class="break"'
        $script:Html | Should -Match 'class="bar returned"'
    }

    It 'keeps gate labels inside the diagram' {
        $boxes = @([regex]::Matches($script:Html, '<rect class="gate-mask" x="([-\d.]+)" y="4" width="([\d.]+)"'))
        $boxes.Count | Should -Be 8
        foreach ($b in $boxes) {
            [double]$b.Groups[1].Value | Should -BeGreaterOrEqual 0
            ([double]$b.Groups[1].Value + [double]$b.Groups[2].Value) | Should -BeLessOrEqual 1120
        }
    }

    It 'shows local times' {
        $script:Html | Should -Match '2026-11-30 09:01–12:30'
    }

    It 'is the same for the same files' {
        $again = ConvertTo-ReplayHtml -Model (Get-ReplayModel -WorkDir $script:F.Dir) -GeneratedAt ([datetime]'2026-12-01')
        $again | Should -BeExactly $script:Html
    }
}

Describe 'office-replay.ps1' {
    It 'writes replay.html into the work item folder' {
        $f = New-ReplayFixture
        $out = & pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'office-replay.ps1') -Id 'grp-proj-7' -OfficeRoot $f.Office | ConvertFrom-Json
        $out.ok | Should -BeTrue
        $out.sections | Should -Be @('prep', 'r0', 'r1', 'deliver')
        Test-Path (Join-Path $f.Dir 'replay.html') | Should -BeTrue
    }

    It 'renders an item whose records all carry one moment' {
        $f = New-ReplayFixture
        $path = Join-Path $f.Dir 'status.json'
        $s = Get-Content -Raw -Encoding utf8 $path | ConvertFrom-Json -AsHashtable -DateKind String
        foreach ($h in $s.history) { $h.at = '2026-11-30T09:05:00+08:00' }
        [IO.File]::WriteAllText($path, ($s | ConvertTo-Json -Depth 6), $script:Utf8)
        Get-ChildItem $f.Dir -File | Where-Object Name -CNE 'status.json' | Remove-Item
        Get-ChildItem (Join-Path $f.Dir 'decisions') | Remove-Item
        ConvertTo-ReplayHtml -Model (Get-ReplayModel -WorkDir $f.Dir) | Should -Match '<svg'
    }

    It 'reports an unknown work item' {
        $f = New-ReplayFixture
        $out = & pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'office-replay.ps1') -Id 'nope-1' -OfficeRoot $f.Office | ConvertFrom-Json
        $out.ok | Should -BeFalse
        $out.error | Should -Match 'no work item'
    }
}

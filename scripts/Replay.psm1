# Replay page of one work item (agent visualization level 3, static first version): reads the item's
# events.jsonl, thread.md, status.json history and decisions/, and renders one self-contained HTML file
# with inline SVG. The page has an overview swimlane (one lane per role) and one detail diagram per
# section (prep, each build round, delivery). Output is deterministic: the same files give the same page.
# No script runs in the page; tooltips are SVG <title> elements.
#
# Diagram rules borrowed from cathrynlavery/diagram-design (MIT): 4px grid, 1px hairlines, no shadows,
# radius <= 6, connectors drawn before boxes, orthogonal connectors only, labels on an opaque mask,
# dashed 5,4 for returns. Tick colors follow the dataviz reference palette (3 categorical slots, validated
# all-pairs in light and dark); failures use the status "critical" color plus a taller tick.

Set-StrictMode -Version Latest

$script:Lanes = @(
    @{ key = 'office'; label = 'Office' }
    @{ key = 'intake'; label = 'Intake' }
    @{ key = 'builder'; label = 'Builder' }
    @{ key = 'tester'; label = 'Tester' }
    @{ key = 'security'; label = 'Security' }
    @{ key = 'reviewer'; label = 'Reviewer' }
    @{ key = 'user'; label = '你' }
)

# Tool action labels written by the huddle-board hook -> tick category. Anything else is 'other' (counted,
# not drawn).
$script:ActionCategory = @{
    '閱讀' = 'read'; '搜尋' = 'read'; '看 diff' = 'read'
    '寫程式' = 'write'; 'commit' = 'write'
    '執行' = 'run'; '測試中' = 'run'; 'Huddle 腳本' = 'run'; '等待' = 'run'
}
$script:CategoryLabel = [ordered]@{ read = '讀'; write = '寫'; run = '跑' }

# Thread kinds drawn as connectors; the ones not in $RoutineKinds also get a numbered note.
$script:ConnectorKinds = @('assign', 'done', 'objection', 'blocked', 'answer', 'ruling', 'decision')
$script:RoutineKinds = @('assign', 'done')

function ConvertTo-ReplayLane([string]$Role) {
    switch ($Role) {
        'office' { 'office' }
        'office-manager' { 'office' }
        default { $Role }
    }
}

# The lines of a file that an agent may be appending to right now (File.ReadAllLines refuses those).
function Read-ReplayLines([string]$Path) {
    $reader = [IO.StreamReader]::new([IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete'), [Text.Encoding]::UTF8)
    try { while ($null -ne ($line = $reader.ReadLine())) { $line } }
    finally { $reader.Dispose() }
}

function Read-ReplayEvents {
    param([Parameter(Mandatory)][string]$Path)
    $out = [Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $Path)) { return , $out }
    foreach ($line in (Read-ReplayLines $Path)) {
        if (-not $line.Trim()) { continue }
        try { $e = $line | ConvertFrom-Json -AsHashtable -DateKind String } catch { continue }
        if (-not $e.ContainsKey('ts')) { continue }
        # The replay page's own runs are logged by the huddle-board hook too; they are not part of the work.
        if ($e['kind'] -eq 'tool' -and "$($e['target'])" -eq 'office-replay') { continue }
        $e['at'] = [DateTimeOffset]::Parse($e.ts, [Globalization.CultureInfo]::InvariantCulture)
        $e['lane'] = ConvertTo-ReplayLane "$($e['role'])"
        $out.Add($e)
    }
    , $out
}

# thread.md entries: "### [yyyy-MM-dd HH:mm] from → to · kind" then text lines. The heading has no
# offset; $Offset is the item's own (from status.json).
function Read-ReplayThread {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][TimeSpan]$Offset)
    $out = [Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $Path)) { return , $out }
    $cur = $null
    foreach ($line in (Read-ReplayLines $Path)) {
        $m = [regex]::Match($line, '^### \[(\d{4}-\d{2}-\d{2} \d{2}:\d{2})\] (\S+) → (\S+) · (\S+)\s*$')
        if ($m.Success) {
            $local = [datetime]::ParseExact($m.Groups[1].Value, 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
            $cur = [ordered]@{
                at = [DateTimeOffset]::new($local, $Offset)
                from = ConvertTo-ReplayLane $m.Groups[2].Value
                to = ConvertTo-ReplayLane $m.Groups[3].Value
                kind = $m.Groups[4].Value
                lines = [Collections.Generic.List[string]]::new()
            }
            $out.Add($cur)
            continue
        }
        if ($cur -and $line.Trim() -and -not $line.StartsWith('refs:')) { $cur.lines.Add($line.Trim()) }
    }
    foreach ($t in $out) { $t['text'] = ($t.lines -join ' '); $t.Remove('lines') }
    , $out
}

# One run per agentId: first spawn to last done (an agent that stopped for its own background work and
# went on later has several done events; the last one is when it really handed back). A run with no done
# ends at its last tool event.
function Get-ReplayRuns {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Events)
    $runs = [ordered]@{}
    foreach ($e in $Events) {
        $aid = if ($e.ContainsKey('agentId')) { "$($e.agentId)" } else { '' }
        if (-not $aid) { continue }
        if (-not $runs.Contains($aid)) {
            $runs[$aid] = [ordered]@{
                agentId = $aid; lane = $e.lane; start = $e.at; end = $e.at; ok = $null
                summary = ''; doneSummary = ''; closed = $false
                tools = [Collections.Generic.List[object]]::new()
            }
        }
        $r = $runs[$aid]
        if ($e.at -lt $r.start) { $r.start = $e.at }
        if ($e.at -gt $r.end) { $r.end = $e.at }
        switch ($e.kind) {
            'spawn' { if (-not $r.summary) { $r.summary = "$($e['summary'])" } }
            'done' {
                $r.closed = $true
                if ($e.ContainsKey('ok')) { $r.ok = $e.ok }
                if ("$($e['summary'])") { $r.doneSummary = "$($e['summary'])" }
            }
            'tool' { $r.tools.Add($e) }
        }
    }
    , @($runs.Values | Sort-Object { $_.start })
}

# State intervals from status.json history. Round k starts at the k-th move into BUILDING (0-based).
function Get-ReplayStates {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$History, [Parameter(Mandatory)][DateTimeOffset]$Start,
        [Parameter(Mandatory)][DateTimeOffset]$End)
    $states = [Collections.Generic.List[object]]::new()
    $state = if ($History.Count) { "$($History[0].from)" } else { 'NEW' }
    $from = $Start
    foreach ($h in $History) {
        $at = [DateTimeOffset]::Parse("$($h.at)", [Globalization.CultureInfo]::InvariantCulture)
        if ($at -gt $from) { $states.Add([ordered]@{ state = $state; start = $from; end = $at }) }
        $state = "$($h.to)"
        $from = $at
    }
    if ($End -gt $from) { $states.Add([ordered]@{ state = $state; start = $from; end = $End }) }
    , $states
}

# Sections: prep (until the first BUILDING), one per round (from each move into BUILDING), and delivery
# (from the last move into READY when no BUILDING follows it and the item was delivered).
function Get-ReplaySections {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$History, [Parameter(Mandatory)][DateTimeOffset]$Start,
        [Parameter(Mandatory)][DateTimeOffset]$End, [hashtable]$Decisions = @{})
    $cuts = [Collections.Generic.List[object]]::new()
    $round = 0
    $lastReady = $null
    $delivered = $false
    foreach ($h in $History) {
        $at = [DateTimeOffset]::Parse("$($h.at)", [Globalization.CultureInfo]::InvariantCulture)
        if ("$($h.to)" -eq 'BUILDING' -and "$($h.from)" -ne 'BLOCKED') {
            $note = ''
            if ($null -ne $h.decision -and $Decisions.ContainsKey([int]$h.decision)) {
                $d = $Decisions[[int]$h.decision]
                $note = "$($d.gate) #$([int]$h.decision) $($d.kind)"
            }
            elseif ("$($h.from)" -ne 'PLANNED') { $note = "$($h.from) 退回" }
            $cuts.Add([ordered]@{ key = "r$round"; title = "第 $round 輪"; note = $note; start = $at })
            $round++
            $lastReady = $null
        }
        if ("$($h.to)" -eq 'READY') { $lastReady = $at }
        if ("$($h.to)" -eq 'DELIVERED') { $delivered = $true }
    }
    if ($delivered -and $lastReady) { $cuts.Add([ordered]@{ key = 'deliver'; title = '交付'; note = 'mr-draft、push、開 MR'; start = $lastReady }) }
    $sections = [Collections.Generic.List[object]]::new()
    $firstCut = if ($cuts.Count) { $cuts[0].start } else { $End }
    if ($firstCut -gt $Start) {
        $sections.Add([ordered]@{ key = 'prep'; title = '準備'; note = 'Intake、計畫、G1'; start = $Start; end = $firstCut })
    }
    for ($i = 0; $i -lt $cuts.Count; $i++) {
        $c = $cuts[$i]
        $c['end'] = if ($i + 1 -lt $cuts.Count) { $cuts[$i + 1].start } else { $End }
        $sections.Add($c)
    }
    , $sections
}

# Time scale with idle gaps compressed: activity (points and run intervals) is merged into spans when the
# gap between them is at most $GapSeconds; each longer gap becomes a fixed $BreakPx break.
function New-ReplayScale {
    param([Parameter(Mandatory)][AllowEmptyCollection()][Collections.IEnumerable]$Intervals, [Parameter(Mandatory)][double]$Width,
        [double]$GapSeconds = 1200, [double]$BreakPx = 16, [double]$MinSpanSeconds = 60)
    $pairs = [Collections.Generic.List[double[]]]::new()
    # A caller's `@(...)` around a single interval unrolls it into its two ends.
    $all = @($Intervals)
    if ($all.Count -eq 2 -and $all[0] -is [DateTimeOffset]) { $all = , @($all) }
    foreach ($p in $all) {
        # Parentheses matter: the comma operator binds tighter than '/'.
        $a = [double]$p[0].ToUnixTimeMilliseconds() / 1000
        $b = [double]$p[1].ToUnixTimeMilliseconds() / 1000
        $pairs.Add([double[]]@($a, $b))
    }
    $iv = [double[][]]@($pairs | Sort-Object { $_[0] } | ForEach-Object { , $_ })
    $spans = [Collections.Generic.List[object]]::new()
    foreach ($p in $iv) {
        if ($spans.Count -and $p[0] - $spans[-1].e -le $GapSeconds) {
            if ($p[1] -gt $spans[-1].e) { $spans[-1].e = $p[1] }
        }
        else { $spans.Add([ordered]@{ s = $p[0]; e = [Math]::Max($p[0], $p[1]) }) }
    }
    foreach ($s in $spans) { if ($s.e - $s.s -lt $MinSpanSeconds) { $s.e = $s.s + $MinSpanSeconds } }
    $total = 0.0
    foreach ($s in $spans) { $total += $s.e - $s.s }
    $breaks = [Math]::Max(0, $spans.Count - 1)
    $pxPerSec = if ($total -gt 0) { ($Width - $breaks * $BreakPx) / $total } else { 0 }
    $x = 0.0
    foreach ($s in $spans) {
        $s['x0'] = $x
        $x += ($s.e - $s.s) * $pxPerSec
        $s['x1'] = $x
        $x += $BreakPx
    }
    [ordered]@{ spans = $spans; width = $Width; breakPx = $BreakPx; activeSeconds = $total }
}

function Get-ReplayX {
    param([Parameter(Mandatory)]$Scale, [Parameter(Mandatory)][DateTimeOffset]$At)
    $t = [double]$At.ToUnixTimeMilliseconds() / 1000
    $spans = $Scale.spans
    if (-not $spans.Count) { return 0.0 }
    if ($t -le $spans[0].s) { return [double]$spans[0].x0 }
    foreach ($s in $spans) {
        if ($t -le $s.e) {
            if ($t -lt $s.s) { return [double]$s.x0 }
            $w = $s.e - $s.s
            return [double]($s.x0 + ($(if ($w -gt 0) { ($t - $s.s) / $w } else { 0 })) * ($s.x1 - $s.x0))
        }
    }
    [double]$spans[-1].x1
}

function ConvertTo-ReplayCategory([string]$Action) {
    if ($script:ActionCategory.ContainsKey($Action)) { $script:ActionCategory[$Action] } else { 'other' }
}

# --- Model ----------------------------------------------------------------------------------------------

function Get-ReplayModel {
    param([Parameter(Mandatory)][string]$WorkDir)
    $status = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $WorkDir 'status.json') | ConvertFrom-Json -AsHashtable -DateKind String
    $history = @($status['history'] | Where-Object { $_ })
    $offset = [DateTimeOffset]::Parse("$($status.createdAt)", [Globalization.CultureInfo]::InvariantCulture).Offset
    $events = Read-ReplayEvents -Path (Join-Path $WorkDir 'events.jsonl')
    $thread = Read-ReplayThread -Path (Join-Path $WorkDir 'thread.md') -Offset $offset
    $decisions = @{}
    $decDir = Join-Path $WorkDir 'decisions'
    if (Test-Path -LiteralPath $decDir) {
        foreach ($f in Get-ChildItem -LiteralPath $decDir -Filter '*.json') {
            $d = Get-Content -Raw -Encoding utf8 -LiteralPath $f.FullName | ConvertFrom-Json -AsHashtable -DateKind String
            $decisions[[int]$d.id] = $d
        }
    }
    $runs = Get-ReplayRuns -Events $events

    $points = [Collections.Generic.List[DateTimeOffset]]::new()
    foreach ($e in $events) { $points.Add($e.at) }
    foreach ($t in $thread) { $points.Add($t.at) }
    foreach ($h in $history) { $points.Add([DateTimeOffset]::Parse("$($h.at)", [Globalization.CultureInfo]::InvariantCulture)) }
    if (-not $points.Count) { throw "work item has no events, thread or history to replay: $WorkDir" }
    $start = ($points | Measure-Object -Minimum).Minimum
    $end = ($points | Measure-Object -Maximum).Maximum
    foreach ($r in $runs) { if ($r.end -gt $end) { $end = $r.end } }

    # Gates: each ruled decision (G1/G2) at its ruling time, G3 at the move into DELIVERED; BLOCKED moves too.
    $marks = [Collections.Generic.List[object]]::new()
    foreach ($d in ($decisions.Values | Sort-Object { [int]$_.id })) {
        if ($d['ruling'] -and $d.ruling['at']) {
            $marks.Add([ordered]@{ label = "$($d.gate) #$([int]$d.id)"; kind = 'gate'; at = [DateTimeOffset]::Parse("$($d.ruling.at)", [Globalization.CultureInfo]::InvariantCulture)
                    text = "$($d.gate) $($d.kind)：$($d.ruling.option)" })
        }
    }
    foreach ($h in $history) {
        $at = [DateTimeOffset]::Parse("$($h.at)", [Globalization.CultureInfo]::InvariantCulture)
        if ("$($h.to)" -eq 'DELIVERED') { $marks.Add([ordered]@{ label = 'G3'; kind = 'gate'; at = $at; text = 'G3 push 與開 MR' }) }
    }

    [ordered]@{
        id = "$($status.id)"; project = "$($status.project)"; iid = $status.iid; title = "$($status.title)"
        webUrl = "$($status.webUrl)"; state = "$($status.state)"; offset = $offset
        start = $start; end = $end; events = $events; thread = $thread; runs = $runs; marks = $marks
        states = Get-ReplayStates -History $history -Start $start -End $end
        sections = Get-ReplaySections -History $history -Start $start -End $end -Decisions $decisions
    }
}

# --- SVG ------------------------------------------------------------------------------------------------

function ConvertTo-ReplayText([string]$Text) { [Net.WebUtility]::HtmlEncode($Text) }

function Format-ReplayNum([double]$N) { [Math]::Round($N, 1).ToString([Globalization.CultureInfo]::InvariantCulture) }

function Format-ReplayDuration([double]$Seconds) {
    $m = [int][Math]::Round($Seconds / 60)
    if ($m -lt 60) { return "$m 分" }
    "$([Math]::Floor($m / 60)) 小時 $($m % 60) 分"
}

function Format-ReplayClock([DateTimeOffset]$At, [TimeSpan]$Offset, [string]$Format = 'HH:mm') {
    $At.ToOffset($Offset).ToString($Format, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-ReplayIntervals($Model, [DateTimeOffset]$From, [DateTimeOffset]$To) {
    $iv = [Collections.Generic.List[object]]::new()
    # Activity is points only (run starts and ends, tool calls, thread entries): a run that waits a long time
    # with no tool call (its own background work, a lunch break) is drawn across the break, not stretched.
    foreach ($r in $Model.runs) {
        foreach ($p in $r.start, $r.end) { if ($p -ge $From -and $p -le $To) { $iv.Add(@($p, $p)) } }
    }
    foreach ($e in $Model.events) { if ($e.at -ge $From -and $e.at -le $To) { $iv.Add(@($e.at, $e.at)) } }
    foreach ($t in $Model.thread) { if ($t.at -ge $From -and $t.at -le $To) { $iv.Add(@($t.at, $t.at)) } }
    $iv.Add(@($From, $From))
    # Unrolled on purpose: the caller collects the pairs into a plain array (a wrapped list would bind as
    # one element).
    $iv.ToArray()
}

# Axis labels: each span start, then whole hours (or quarter hours on a short axis) at least 56px apart.
function Get-ReplayAxisSvg($Scale, [double]$X0, [double]$Y, [TimeSpan]$Offset) {
    $sb = [Text.StringBuilder]::new()
    $last = -1000.0
    $spanSeconds = $Scale.activeSeconds
    $step = if ($spanSeconds -gt 3 * 3600) { 3600 } elseif ($spanSeconds -gt 3600) { 900 } else { 300 }
    foreach ($s in $Scale.spans) {
        $ticks = [Collections.Generic.List[double]]::new()
        $ticks.Add($s.s)
        $next = [Math]::Ceiling($s.s / $step) * $step
        while ($next -lt $s.e) { if ($next -gt $s.s) { $ticks.Add($next) }; $next += $step }
        foreach ($t in $ticks) {
            $at = [DateTimeOffset]::FromUnixTimeMilliseconds([long]($t * 1000))
            $x = $X0 + (Get-ReplayX -Scale $Scale -At $at)
            if ($x - $last -lt 56) { continue }
            $last = $x
            [void]$sb.Append("<line class=""grid"" x1=""$(Format-ReplayNum $x)"" y1=""$(Format-ReplayNum ($Y - 12))"" x2=""$(Format-ReplayNum $x)"" y2=""$(Format-ReplayNum ($Y - 8))""/>")
            [void]$sb.Append("<text class=""axis"" x=""$(Format-ReplayNum $x)"" y=""$(Format-ReplayNum ($Y + 4))"">$(Format-ReplayClock $at $Offset)</text>")
        }
    }
    $sb.ToString()
}

# Breaks: a paper band with two slanted hairlines across the plot for each compressed gap.
function Get-ReplayBreaksSvg($Scale, [double]$X0, [double]$Y0, [double]$Y1, [TimeSpan]$Offset) {
    $sb = [Text.StringBuilder]::new()
    for ($i = 0; $i -lt $Scale.spans.Count - 1; $i++) {
        $a = $Scale.spans[$i]; $b = $Scale.spans[$i + 1]
        $x = $X0 + $a.x1
        $w = $Scale.breakPx
        $gap = Format-ReplayDuration ($b.s - $a.e)
        $from = Format-ReplayClock ([DateTimeOffset]::FromUnixTimeMilliseconds([long]($a.e * 1000))) $Offset
        $to = Format-ReplayClock ([DateTimeOffset]::FromUnixTimeMilliseconds([long]($b.s * 1000))) $Offset
        [void]$sb.Append("<g class=""break""><title>略過 $from–$to（$gap 沒有活動）</title>")
        [void]$sb.Append("<rect class=""break-band"" x=""$(Format-ReplayNum $x)"" y=""$(Format-ReplayNum $Y0)"" width=""$(Format-ReplayNum $w)"" height=""$(Format-ReplayNum ($Y1 - $Y0))""/>")
        foreach ($dx in 4, 8) {
            [void]$sb.Append("<line class=""break-mark"" x1=""$(Format-ReplayNum ($x + $dx))"" y1=""$(Format-ReplayNum ($Y1 + 4))"" x2=""$(Format-ReplayNum ($x + $dx + 4))"" y2=""$(Format-ReplayNum ($Y1 - 4))""/>")
        }
        [void]$sb.Append('</g>')
    }
    $sb.ToString()
}

function Get-ReplayStateBandSvg($Model, $Scale, [double]$X0, [double]$Y, [DateTimeOffset]$From, [DateTimeOffset]$To) {
    $sb = [Text.StringBuilder]::new()
    foreach ($s in $Model.states) {
        if ($s.end -le $From -or $s.start -ge $To) { continue }
        $a = if ($s.start -lt $From) { $From } else { $s.start }
        $b = if ($s.end -gt $To) { $To } else { $s.end }
        $x = $X0 + (Get-ReplayX -Scale $Scale -At $a)
        $w = $X0 + (Get-ReplayX -Scale $Scale -At $b) - $x
        if ($w -lt 1) { continue }
        $cls = switch ($s.state) { 'BLOCKED' { 'state blocked' } 'PARKED' { 'state blocked' } 'DELIVERED' { 'state done' } default { 'state' } }
        [void]$sb.Append("<g><title>$($s.state) $(Format-ReplayClock $s.start $Model.offset 'HH:mm:ss')–$(Format-ReplayClock $s.end $Model.offset 'HH:mm:ss')</title>")
        [void]$sb.Append("<rect class=""$cls"" x=""$(Format-ReplayNum $x)"" y=""$Y"" width=""$(Format-ReplayNum $w)"" height=""20""/>")
        $label = $s.state -replace '_', ' '
        if ($w -ge $label.Length * 6.6 + 8) {
            [void]$sb.Append("<text class=""state-label"" x=""$(Format-ReplayNum ($x + 4))"" y=""$($Y + 14)"">$label</text>")
        }
        [void]$sb.Append('</g>')
    }
    $sb.ToString()
}

function Get-ReplayRunOutcome($Model, $Run) {
    # A run is "returned" when its role sent an objection or a blocked entry while it ran (or just after).
    foreach ($t in $Model.thread) {
        if ($t.from -ne $Run.lane) { continue }
        if ($t.kind -notin 'objection', 'blocked') { continue }
        if ($t.at -ge $Run.start.AddMinutes(-1) -and $t.at -le $Run.end.AddMinutes(2)) { return $t.kind }
    }
    if ($Run.ok -eq $false) { return 'blocked' }
    ''
}

function Get-ReplaySectionOf($Model, [DateTimeOffset]$At) {
    foreach ($s in $Model.sections) { if ($At -ge $s.start -and $At -lt $s.end) { return $s } }
    if ($Model.sections.Count) { $Model.sections[-1] } else { $null }
}

# One swimlane diagram. $Detail adds tool ticks and handoff connectors with numbered notes.
function Get-ReplayDiagramSvg {
    param($Model, [string]$Slug, [string]$Title, [DateTimeOffset]$From, [DateTimeOffset]$To, [switch]$Detail,
        [Collections.Generic.List[object]]$Notes)
    $svgW = 1120; $X0 = 96; $PW = $svgW - $X0 - 24
    $laneH = if ($Detail) { 48 } else { 40 }
    $runs = @($Model.runs | Where-Object { $_.end -ge $From -and $_.start -lt $To })
    $officeTools = @($Model.events | Where-Object { $_.lane -eq 'office' -and $_.kind -eq 'tool' -and $_.at -ge $From -and $_.at -lt $To })
    $threadIn = @($Model.thread | Where-Object { $_.at -ge $From -and $_.at -lt $To })
    $connectors = @($threadIn | Where-Object { $_.kind -in $script:ConnectorKinds -and $_.from -ne $_.to })
    $marks = @($Model.marks | Where-Object { $_.at -ge $From -and $_.at -le $To })

    $used = [Collections.Generic.HashSet[string]]::new()
    foreach ($r in $runs) { [void]$used.Add($r.lane) }
    if ($officeTools.Count -or $connectors.Count) { [void]$used.Add('office') }
    foreach ($c in $connectors) { [void]$used.Add($c.from); [void]$used.Add($c.to) }
    if ($marks.Count) { [void]$used.Add('user') }
    $lanes = @($script:Lanes | Where-Object { $used.Contains($_.key) -or -not $Detail })
    $laneY = @{}
    $yState = 32; $yLanes = 72
    for ($i = 0; $i -lt $lanes.Count; $i++) { $laneY[$lanes[$i].key] = $yLanes + $i * $laneH }
    $yEnd = $yLanes + $lanes.Count * $laneH
    $H = $yEnd + 40

    $scale = New-ReplayScale -Intervals (Get-ReplayIntervals $Model $From $To) -Width $PW
    $toX = { param($at) $X0 + (Get-ReplayX -Scale $scale -At $at) }

    $sb = [Text.StringBuilder]::new()
    $desc = "泳道圖：$($lanes.Count) 條泳道（$(@($lanes | ForEach-Object { $_.label }) -join '、')），$($runs.Count) 次派工，橫軸是時間，超過 20 分鐘沒有活動的空檔已壓縮。"
    [void]$sb.Append("<svg role=""img"" aria-labelledby=""$Slug-title $Slug-desc"" viewBox=""0 0 $svgW $H"" width=""$svgW"" height=""$H"">")
    [void]$sb.Append("<title id=""$Slug-title"">$(ConvertTo-ReplayText $Title)</title><desc id=""$Slug-desc"">$(ConvertTo-ReplayText $desc)</desc>")
    [void]$sb.Append("<defs><marker id=""$Slug-arrow"" viewBox=""0 0 8 8"" refX=""4"" refY=""4"" markerWidth=""8"" markerHeight=""8"" orient=""auto-start-reverse""><path d=""M0,0 L8,4 L0,8 z"" class=""arrowhead""/></marker>")
    [void]$sb.Append("<marker id=""$Slug-arrow-warn"" viewBox=""0 0 8 8"" refX=""4"" refY=""4"" markerWidth=""8"" markerHeight=""8"" orient=""auto-start-reverse""><path d=""M0,0 L8,4 L0,8 z"" class=""arrowhead-warn""/></marker></defs>")

    # Lane rules and labels.
    foreach ($l in $lanes) {
        $y = $laneY[$l.key]
        [void]$sb.Append("<line class=""lane-rule"" x1=""0"" y1=""$y"" x2=""$svgW"" y2=""$y""/>")
        [void]$sb.Append("<text class=""lane-label"" x=""0"" y=""$($y + [int]($laneH / 2) + 4)"">$($l.label)</text>")
    }
    [void]$sb.Append("<line class=""lane-rule"" x1=""0"" y1=""$yEnd"" x2=""$svgW"" y2=""$yEnd""/>")
    [void]$sb.Append("<text class=""lane-label"" x=""0"" y=""$($yState + 14)"">狀態</text>")
    [void]$sb.Append((Get-ReplayBreaksSvg $scale $X0 $yState $yEnd $Model.offset))
    [void]$sb.Append((Get-ReplayStateBandSvg $Model $scale $X0 $yState $From $To))

    # Gate lines (before boxes).
    foreach ($m in $marks) {
        $x = & $toX $m.at
        [void]$sb.Append("<line class=""gate"" x1=""$(Format-ReplayNum $x)"" y1=""$($yState - 8)"" x2=""$(Format-ReplayNum $x)"" y2=""$yEnd""><title>$(ConvertTo-ReplayText "$($m.text) · $(Format-ReplayClock $m.at $Model.offset 'HH:mm:ss')")</title></line>")
    }

    # Connectors (before boxes), nudged at least 12px apart.
    $lastX = -1000.0
    if ($Detail) {
        foreach ($c in ($connectors | Sort-Object { $_.at })) {
            if (-not $laneY.ContainsKey($c.from) -or -not $laneY.ContainsKey($c.to)) { continue }
            $x = [Math]::Max((& $toX $c.at), $lastX + 12)
            $x = [Math]::Min($x, $svgW - 16)
            $lastX = $x
            $mid1 = $laneY[$c.from] + $laneH / 2
            $down = $laneY[$c.to] -gt $laneY[$c.from]
            $y2 = if ($down) { $laneY[$c.to] + $laneH / 2 - 12 } else { $laneY[$c.to] + $laneH / 2 + 12 }
            $warn = $c.kind -in 'objection', 'blocked'
            $cls = if ($warn) { 'conn warn' } elseif ($c.kind -in $script:RoutineKinds) { 'conn' } else { 'conn key' }
            $marker = if ($warn) { "$Slug-arrow-warn" } else { "$Slug-arrow" }
            $note = $null
            if ($c.kind -notin $script:RoutineKinds -and $null -ne $Notes) {
                $note = $Notes.Count + 1
                $Notes.Add([ordered]@{ n = $note; at = $c.at; from = $c.from; to = $c.to; kind = $c.kind; text = $c.text })
            }
            $tip = ConvertTo-ReplayText "$(Format-ReplayClock $c.at $Model.offset) $($c.from) → $($c.to) · $($c.kind)：$($c.text)"
            [void]$sb.Append("<g><title>$tip</title><line class=""$cls"" x1=""$(Format-ReplayNum $x)"" y1=""$(Format-ReplayNum $mid1)"" x2=""$(Format-ReplayNum $x)"" y2=""$(Format-ReplayNum $y2)"" marker-end=""url(#$marker)""/>")
            if ($note) {
                $ny = ($mid1 + $y2) / 2
                [void]$sb.Append("<circle class=""note-mask"" cx=""$(Format-ReplayNum $x)"" cy=""$(Format-ReplayNum $ny)"" r=""8""/><text class=""note-num"" x=""$(Format-ReplayNum $x)"" y=""$(Format-ReplayNum ($ny + 4))"">$note</text>")
            }
            [void]$sb.Append('</g>')
        }
    }

    # Run bars.
    foreach ($r in $runs) {
        if (-not $laneY.ContainsKey($r.lane)) { continue }
        $a = if ($r.start -lt $From) { $From } else { $r.start }
        $b = if ($r.end -gt $To) { $To } else { $r.end }
        $x = & $toX $a
        $w = [Math]::Max(4, (& $toX $b) - $x)
        $y = $laneY[$r.lane] + [int](($laneH - 16) / 2)
        $outcome = Get-ReplayRunOutcome $Model $r
        $cls = if ($outcome) { 'bar returned' } else { 'bar' }
        $sec = Get-ReplaySectionOf $Model $r.start
        $what = if ($r.doneSummary) { $r.doneSummary } else { $r.summary }
        $tip = ConvertTo-ReplayText "$($r.lane) · $(Format-ReplayClock $r.start $Model.offset 'HH:mm:ss')–$(Format-ReplayClock $r.end $Model.offset 'HH:mm:ss')（$(Format-ReplayDuration ($r.end - $r.start).TotalSeconds)）· $($r.tools.Count) 次工具$(if ($outcome) { " · $outcome" })`n$what"
        [void]$sb.Append("<g><title>$tip</title><rect class=""bar-mask"" x=""$(Format-ReplayNum $x)"" y=""$y"" width=""$(Format-ReplayNum $w)"" height=""16"" rx=""4""/><rect class=""$cls"" x=""$(Format-ReplayNum $x)"" y=""$y"" width=""$(Format-ReplayNum $w)"" height=""16"" rx=""4""/>")
        if (-not $Detail -and $sec -and $w -ge 28) {
            $lbl = if ($sec.key -eq 'prep') { '準備' } elseif ($sec.key -eq 'deliver') { '交付' } else { $sec.key }
            [void]$sb.Append("<text class=""bar-label"" x=""$(Format-ReplayNum ($x + 6))"" y=""$($y + 12)"">$lbl</text>")
        }
        [void]$sb.Append('</g>')
    }

    # Tool ticks (detail only): run tools on their bar, office tools on the office lane.
    if ($Detail) {
        $tools = @($runs | ForEach-Object { $_.tools }) + $officeTools
        foreach ($t in ($tools | Where-Object { $_.at -ge $From -and $_.at -lt $To } | Sort-Object { $_.at })) {
            if (-not $laneY.ContainsKey($t.lane)) { continue }
            $cat = ConvertTo-ReplayCategory "$($t['action'])"
            if ($cat -eq 'other') { continue }
            $x = & $toX $t.at
            $failed = $t.ContainsKey('ok') -and $t.ok -eq $false
            $y = $laneY[$t.lane] + [int](($laneH - 16) / 2)
            $cls = if ($failed) { 'tick fail' } else { "tick $cat" }
            $ty = if ($failed) { $y - 4 } else { $y + 2 }
            $th = if ($failed) { 24 } else { 12 }
            $tip = ConvertTo-ReplayText "$(Format-ReplayClock $t.at $Model.offset 'HH:mm:ss') · $($t['action'])$(if ($failed) { '（失敗）' }) · $($t['target'])"
            [void]$sb.Append("<rect class=""$cls"" x=""$(Format-ReplayNum ($x - 1))"" y=""$ty"" width=""2"" height=""$th""><title>$tip</title></rect>")
        }
    }

    # User marks and gate labels (on a mask, last so nothing covers them).
    foreach ($m in $marks) {
        if (-not $laneY.ContainsKey('user')) { break }
        $x = & $toX $m.at
        $y = $laneY['user'] + $laneH / 2
        [void]$sb.Append("<path class=""user-mark"" d=""M$(Format-ReplayNum $x),$(Format-ReplayNum ($y - 6)) l6,6 l-6,6 l-6,-6 z""/>")
    }
    $lastLabel = -1000.0
    foreach ($m in ($marks | Sort-Object { $_.at })) {
        $x = & $toX $m.at
        $lw = $m.label.Length * 7 + 8
        $lx = [Math]::Min([Math]::Max($x - $lw / 2, $lastLabel + 4), $svgW - $lw)
        $lastLabel = $lx + $lw
        [void]$sb.Append("<rect class=""gate-mask"" x=""$(Format-ReplayNum $lx)"" y=""4"" width=""$(Format-ReplayNum $lw)"" height=""16"" rx=""2""/><text class=""gate-label"" x=""$(Format-ReplayNum ($lx + $lw / 2))"" y=""16"">$(ConvertTo-ReplayText $m.label)</text>")
    }

    [void]$sb.Append((Get-ReplayAxisSvg $scale $X0 ($yEnd + 20) $Model.offset))
    [void]$sb.Append('</svg>')
    $sb.ToString()
}

# Per-section table: tool counts by category per role (the table view the light-mode tick colors need).
function Get-ReplayTableHtml($Model, $Section) {
    $rows = [Text.StringBuilder]::new()
    foreach ($l in $script:Lanes) {
        $runs = @($Model.runs | Where-Object { $_.lane -eq $l.key -and $_.start -ge $Section.start -and $_.start -lt $Section.end })
        $tools = @($runs | ForEach-Object { $_.tools })
        if ($l.key -eq 'office') { $tools += @($Model.events | Where-Object { $_.lane -eq 'office' -and $_.kind -eq 'tool' -and $_.at -ge $Section.start -and $_.at -lt $Section.end }) }
        if (-not $runs.Count -and -not $tools.Count) { continue }
        $c = @{ read = 0; write = 0; run = 0; other = 0 }
        $fail = 0
        foreach ($t in $tools) {
            $c[(ConvertTo-ReplayCategory "$($t['action'])")]++
            if ($t.ContainsKey('ok') -and $t.ok -eq $false) { $fail++ }
        }
        $secs = 0.0
        foreach ($r in $runs) { $secs += ($r.end - $r.start).TotalSeconds }
        $time = if ($runs.Count) { Format-ReplayDuration $secs } else { '—' }
        [void]$rows.Append("<tr><th scope=""row"">$($l.label)</th><td>$($runs.Count)</td><td>$time</td><td>$($c.read)</td><td>$($c.write)</td><td>$($c.run)</td><td>$fail</td></tr>")
    }
    if (-not $rows.Length) { return '' }
    "<table class=""counts""><caption>工具呼叫次數</caption><thead><tr><th scope=""col"">角色</th><th scope=""col"">派工</th><th scope=""col"">時間</th><th scope=""col"">讀</th><th scope=""col"">寫</th><th scope=""col"">跑</th><th scope=""col"">失敗</th></tr></thead><tbody>$rows</tbody></table>"
}

function Get-ReplayNotesHtml($Model, [Collections.Generic.List[object]]$Notes) {
    if (-not $Notes.Count) { return '' }
    $sb = [Text.StringBuilder]::new('<ol class="notes">')
    foreach ($n in $Notes) {
        $text = if ($n.text.Length -gt 240) { $n.text.Substring(0, 240) + '…' } else { $n.text }
        [void]$sb.Append("<li value=""$($n.n)""><span class=""mono"">$(Format-ReplayClock $n.at $Model.offset) $($n.from) → $($n.to) · $($n.kind)</span> $(ConvertTo-ReplayText $text)</li>")
    }
    [void]$sb.Append('</ol>')
    $sb.ToString()
}

$script:Css = @'
:root{--paper:#fbfaf7;--surface:#ffffff;--ink:#191919;--muted:#666666;--hair:#e2dfd8;--axis:#c2c2c2;
--bar:#ecebe6;--read:#257de0;--write:#f47230;--run:#00b894;--fail:#dc3c3d;--warn:#f18a59;--done:#0aac23;color-scheme:light}
@media (prefers-color-scheme:dark){:root:not([data-theme="light"]){--paper:#0b0b0b;--surface:#191919;--ink:#efefef;--muted:#9c9c9c;
--hair:#303030;--axis:#474747;--bar:#2a2a2a;--read:#338ced;--write:#e76624;--run:#00a888;color-scheme:dark}}
:root[data-theme="dark"]{--paper:#0b0b0b;--surface:#191919;--ink:#efefef;--muted:#9c9c9c;--hair:#303030;--axis:#474747;
--bar:#2a2a2a;--read:#338ced;--write:#e76624;--run:#00a888;color-scheme:dark}
*{box-sizing:border-box}
body{margin:0;background:var(--paper);color:var(--ink);font:14px/1.6 "Geist",system-ui,-apple-system,"Segoe UI","Microsoft JhengHei",sans-serif}
main{max-width:1168px;margin:0 auto;padding:32px 24px 64px}
h1,h2{font-family:"Instrument Serif",Georgia,"Microsoft JhengHei",serif;font-weight:400;letter-spacing:0;margin:0}
h1{font-size:36px;line-height:1.2}h2{font-size:28px;margin-top:48px}
.sub{color:var(--muted);margin:4px 0 24px}.mono,.axis,.lane-label,.state-label,.gate-label,.note-num,.bar-label{font-family:"Geist Mono",ui-monospace,Consolas,monospace}
.cards{display:grid;grid-template-columns:1.2fr 1fr 1fr 0.8fr;gap:12px;margin:0 0 32px}
.card{background:var(--surface);border:1px solid var(--hair);border-radius:6px;padding:12px 16px}
.card b{display:block;font-size:24px;font-weight:600}.card span{color:var(--muted);font-size:12px}
figure{margin:16px 0 8px;background:var(--surface);border:1px solid var(--hair);border-radius:6px;padding:16px;overflow-x:auto}
svg{display:block;width:100%;height:auto;min-width:720px}
.lane-rule{stroke:var(--hair);stroke-width:1}.grid{stroke:var(--axis);stroke-width:1}
.lane-label{fill:var(--muted);font-size:12px}.axis{fill:var(--muted);font-size:11px;text-anchor:middle}
.state{fill:var(--bar);stroke:var(--surface);stroke-width:2}.state.blocked{fill:var(--fail)}.state.done{fill:var(--done)}
.state-label{fill:var(--ink);font-size:10px}.state.blocked+.state-label,.state.done+.state-label{fill:#ffffff}
.break-band{fill:var(--surface)}.break-mark{stroke:var(--muted);stroke-width:1}
.gate{stroke:var(--ink);stroke-width:1}.gate-mask{fill:var(--ink)}.gate-label{fill:var(--surface);font-size:11px;font-weight:600;text-anchor:middle}
.bar-mask{fill:var(--surface)}.bar{fill:var(--bar);stroke:var(--axis);stroke-width:1}.bar.returned{stroke:var(--warn);stroke-width:2}
.bar-label{fill:var(--muted);font-size:10px}
.tick.read{fill:var(--read)}.tick.write{fill:var(--write)}.tick.run{fill:var(--run)}.tick.fail{fill:var(--fail)}
.conn{stroke:var(--axis);stroke-width:1;fill:none}.conn.key{stroke:var(--ink)}.conn.warn{stroke:var(--warn);stroke-dasharray:5 4}
.arrowhead{fill:var(--muted)}.arrowhead-warn{fill:var(--warn)}
.note-mask{fill:var(--surface);stroke:var(--ink);stroke-width:1}.note-num{fill:var(--ink);font-size:10px;text-anchor:middle}
.user-mark{fill:var(--ink)}
.legend{display:flex;flex-wrap:wrap;gap:8px 20px;color:var(--muted);font-size:12px;margin:8px 0 0;padding:0;list-style:none}
.legend i{display:inline-block;width:12px;height:12px;margin-right:6px;vertical-align:-1px;border-radius:2px}
.notes{margin:12px 0 0;padding-left:24px;font-size:13px}.notes li{margin:4px 0}.notes .mono{color:var(--muted);font-size:12px;margin-right:6px}
.counts{border-collapse:collapse;margin:12px 0 0;font-size:13px;min-width:480px}.counts caption{text-align:left;color:var(--muted);font-size:12px;padding-bottom:4px}
.counts th,.counts td{border-bottom:1px solid var(--hair);padding:4px 12px 4px 0;text-align:right;font-variant-numeric:tabular-nums}
.counts th[scope=row],.counts thead th:first-child{text-align:left}
.section-note{color:var(--muted);margin:4px 0 0}
footer{color:var(--muted);font-size:12px;margin-top:48px}
@media (max-width:720px){main{padding:24px 16px}.cards{grid-template-columns:1fr 1fr}h1{font-size:28px}}
'@

function ConvertTo-ReplayHtml {
    param([Parameter(Mandatory)]$Model, [Nullable[datetime]]$GeneratedAt = (Get-Date))
    # -GeneratedAt $null leaves the time out of the footer, for a copy that must only change with its data.
    $when = if ($null -ne $GeneratedAt) { " 產生於 $($GeneratedAt.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture))" } else { ' 產生' }
    $ref = "$($Model.project)#$($Model.iid)"
    $all = New-ReplayScale -Intervals (Get-ReplayIntervals $Model $Model.start $Model.end) -Width 1000
    $tools = @($Model.events | Where-Object { $_.kind -eq 'tool' })
    $fails = @($tools | Where-Object { $_.ContainsKey('ok') -and $_.ok -eq $false })
    $rounds = @($Model.sections | Where-Object { $_.key -like 'r*' }).Count
    $sb = [Text.StringBuilder]::new()
    [void]$sb.Append("<!doctype html><html lang=""zh-Hant""><head><meta charset=""utf-8""><meta name=""viewport"" content=""width=device-width, initial-scale=1"">")
    [void]$sb.Append("<title>$(ConvertTo-ReplayText "$ref replay")</title>")
    [void]$sb.Append('<link rel="preconnect" href="https://fonts.googleapis.com"><link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Geist:wght@400;600&family=Geist+Mono&family=Instrument+Serif&display=swap">')
    [void]$sb.Append("<style>$script:Css</style></head><body><main>")
    [void]$sb.Append("<h1>$(ConvertTo-ReplayText $ref)</h1><p class=""sub"">$(ConvertTo-ReplayText $Model.title) · 目前狀態 $($Model.state) · $(Format-ReplayClock $Model.start $Model.offset 'yyyy-MM-dd HH:mm')–$(Format-ReplayClock $Model.end $Model.offset 'HH:mm')</p>")
    [void]$sb.Append('<div class="cards">')
    [void]$sb.Append("<div class=""card""><b>$(Format-ReplayDuration $all.activeSeconds)</b><span>有活動的時間（共 $(Format-ReplayDuration ($Model.end - $Model.start).TotalSeconds)）</span></div>")
    [void]$sb.Append("<div class=""card""><b>$($Model.runs.Count)</b><span>次派工</span></div>")
    [void]$sb.Append("<div class=""card""><b>$($tools.Count)</b><span>次工具呼叫，$($fails.Count) 次失敗</span></div>")
    [void]$sb.Append("<div class=""card""><b>$rounds</b><span>輪建置</span></div></div>")

    [void]$sb.Append('<h2>總覽</h2><figure>')
    [void]$sb.Append((Get-ReplayDiagramSvg -Model $Model -Slug 'overview' -Title "$ref 總覽" -From $Model.start -To $Model.end.AddSeconds(1)))
    [void]$sb.Append('</figure><ul class="legend"><li><i style="background:var(--bar);border:1px solid var(--axis)"></i>一次派工（spawn 到交回）</li><li><i style="background:var(--bar);border:2px solid var(--warn)"></i>這次派工提出異議或被擋下</li><li><i style="background:var(--ink)"></i>決策關卡 G1／G2／G3，◆ 是你做決定的時間</li><li><i style="background:var(--fail)"></i>BLOCKED</li><li>斜線：壓縮掉超過 20 分鐘沒有活動的空檔（游標移上去看時間）</li></ul>')

    foreach ($s in $Model.sections) {
        $notes = [Collections.Generic.List[object]]::new()
        $title = if ($s.note) { "$($s.title) · $($s.note)" } else { $s.title }
        [void]$sb.Append("<h2>$(ConvertTo-ReplayText $s.title)</h2><p class=""section-note"">$(ConvertTo-ReplayText $s.note) · $(Format-ReplayClock $s.start $Model.offset)–$(Format-ReplayClock $s.end $Model.offset)</p><figure>")
        [void]$sb.Append((Get-ReplayDiagramSvg -Model $Model -Slug "sec-$($s.key)" -Title $title -From $s.start -To $s.end -Detail -Notes $notes))
        [void]$sb.Append('</figure><ul class="legend"><li><i style="background:var(--read)"></i>讀（閱讀、搜尋、看 diff）</li><li><i style="background:var(--write)"></i>寫（寫程式、commit）</li><li><i style="background:var(--run)"></i>跑（執行、測試、Huddle 腳本）</li><li><i style="background:var(--fail)"></i>失敗的工具呼叫（較高的刻度）</li><li>虛線箭頭：異議或擋下；編號見下方</li></ul>')
        [void]$sb.Append((Get-ReplayNotesHtml $Model $notes))
        [void]$sb.Append((Get-ReplayTableHtml $Model $s))
    }
    [void]$sb.Append("<footer>由 scripts/office-replay.ps1$when，資料來自 office/work/$(ConvertTo-ReplayText $Model.id)/。圖的規則參考 cathrynlavery/diagram-design（MIT）。</footer>")
    [void]$sb.Append('</main></body></html>')
    $sb.ToString()
}

Export-ModuleMember -Function Read-ReplayEvents, Read-ReplayThread, Get-ReplayRuns, Get-ReplayStates, Get-ReplaySections,
New-ReplayScale, Get-ReplayX, ConvertTo-ReplayCategory, Get-ReplayModel, ConvertTo-ReplayHtml

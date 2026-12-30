# Obsidian Canvas boards of the vault export (SPEC §3.15), in the JSON Canvas format (jsoncanvas.org):
#   ConvertTo-VaultItemBoard      one work item: a room per agent with the files it made, and the moves
#   ConvertTo-VaultOverviewBoard  the office: every open work item in the room of whoever has it now
# Both return the file text and are deterministic: no clock in them, and every position is computed.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Rooms with their colour; the agents' are the same as in the vault's graph settings.
$script:BoardColors = [ordered]@{
    'Intake' = '#56b4e9'; 'Builder' = '#e69f00'; 'Tester' = '#2fbf71'; 'Security' = '#e5484d'; 'Reviewer' = '#b07cf7'
    'Office Manager' = '#f0e442'; '交付' = '#ffffff'; '暫停' = '#8a8f98'
}
# Who has a work item in each state. PLANNED waits for G1, which the Office Manager asks me.
$script:BoardRooms = @{
    NEW = 'Intake'; BRIEFED = 'Builder'; PLANNED = 'Office Manager'; BUILDING = 'Builder'; TESTING = 'Tester'
    SEC_REVIEW = 'Security'; REVIEW = 'Reviewer'; READY = '交付'; DELIVERED = '交付'; PARKED = '暫停'; BLOCKED = 'Office Manager'
}
$script:BoardFlow = @('Intake', 'Builder', 'Tester', 'Security', 'Reviewer', '交付')
$script:BoardGap = 160
$script:BoardPad = 30

function Get-VaultBoardRoom($Status) {
    if ($null -ne $Status['pendingDecision'] -and "$($Status.state)" -cne 'PARKED') { return 'Office Manager' }
    $script:BoardRooms["$($Status.state)"]
}

function New-BoardRoom([string]$Name, [string]$Label, [int]$X, [int]$Y, [int]$Width, [int]$Height) {
    [ordered]@{ id = "room-$Name"; type = 'group'; x = $X; y = $Y; width = $Width; height = $Height; color = $script:BoardColors[$Name]; label = $Label }
}

function New-BoardText([string]$Id, [string]$Text, [int]$X, [int]$Y, [int]$Width, [int]$Height, [string]$Color) {
    $n = [ordered]@{ id = $Id; type = 'text'; x = $X; y = $Y; width = $Width; height = $Height; text = $Text }
    if ($Color) { $n.color = $Color }
    $n
}

function New-BoardEdge([string]$From, [string]$FromSide, [string]$To, [string]$ToSide, [string]$Label, [string]$Color) {
    $e = [ordered]@{ id = "edge-$From-$To"; fromNode = "room-$From"; fromSide = $FromSide; toNode = "room-$To"; toSide = $ToSide }
    if ($Color) { $e.color = $Color }
    if ($Label) { $e.label = $Label }
    $e
}

function ConvertTo-BoardJson($Nodes, $Edges) {
    ((ConvertTo-Json -InputObject ([ordered]@{ nodes = @($Nodes); edges = @($Edges) }) -Depth 5) -replace "`r`n", "`n") + "`n"
}

# The moves between rooms, from the state history: { Forward: "From>To" -> count, Back: room -> the
# rounds its return started, Rework: rounds started from READY, Approved: G1 passed }. Holds (PARKED,
# BLOCKED) are stepped over. The round goes up the same way as in Set-OfficeWorkItemState.
function Get-VaultBoardMoves($Status) {
    $moves = @{ Forward = @{}; Back = [ordered]@{}; Rework = [Collections.Generic.List[int]]::new(); Approved = $false }
    $round = 0
    foreach ($h in @($Status['history'] | Where-Object { $_ })) {
        $from = "$($h.from)"; $to = "$($h.to)"
        if ($from -cin 'PARKED', 'BLOCKED' -or $to -cin 'PARKED', 'BLOCKED') { continue }
        if ($to -ceq 'BUILDING') {
            if ($from -ceq 'PLANNED') { $moves.Approved = $true; continue }
            $round++
            if ($from -ceq 'READY') { $moves.Rework.Add($round); continue }
            $room = $script:BoardRooms[$from]
            if (-not $moves.Back.Contains($room)) { $moves.Back[$room] = [Collections.Generic.List[int]]::new() }
            $moves.Back[$room].Add($round)
            continue
        }
        $key = "$($script:BoardRooms[$from])>$($script:BoardRooms[$to])"
        $moves.Forward[$key] = 1 + [int]$moves.Forward[$key]
    }
    $moves
}

# $Documents: { Agent, Heading, Target } of every note the item has, Target without .md, in page order.
function ConvertTo-VaultItemBoard {
    param(
        [Parameter(Mandatory)][hashtable]$Status,
        [Parameter(Mandatory)][string]$PageName,
        [Parameter(Mandatory)][string]$Reference,
        [AllowEmptyCollection()][object[]]$Documents = @()
    )
    $cardW = 520; $cardH = 640; $pad = $script:BoardPad
    $now = Get-VaultBoardRoom $Status
    $label = { param($name) if ($name -ceq $now) { "$name ● 目前在這裡" } else { $name } }
    $nodes = [Collections.Generic.List[object]]::new()
    $edges = [Collections.Generic.List[object]]::new()
    $slots = @{ 'Builder' = 3; 'Tester' = 2 }   # fixed, so a room does not move when a file appears
    $roomH = $cardH + 2 * $pad
    $x = 0
    $left = @{}
    foreach ($name in $script:BoardFlow) {
        $count = if ($slots[$name]) { $slots[$name] } else { 1 }
        $width = $count * $cardW + ($count + 1) * $pad
        $left[$name] = $x
        $nodes.Add((New-BoardRoom $name (& $label $name) $x 0 $width $roomH))
        $x += $width + $script:BoardGap
    }
    $lowY = $roomH + 240
    $left['Office Manager'] = $left['Builder']
    $nodes.Add((New-BoardRoom 'Office Manager' (& $label 'Office Manager') $left['Builder'] $lowY (2 * $cardW + 3 * $pad) $roomH))

    $used = @{}
    foreach ($d in $Documents) {
        $i = [int]$used[$d.Agent]; $used[$d.Agent] = $i + 1
        $y = if ($d.Agent -ceq 'Office Manager') { $lowY } else { 0 }
        $width = if ($d.Agent -ceq 'Office Manager') { 2 * $cardW + $pad } else { $cardW }
        $nodes.Add([ordered]@{
                id = "doc-$(Split-Path -Leaf $d.Target)"; type = 'file'; file = "$($d.Target).md"; subpath = "#$($d.Heading)"
                x = $left[$d.Agent] + $pad + $i * ($cardW + $pad); y = $y + $pad; width = $width; height = $cardH
            })
    }
    $mr = if ($Status['mr']) { $Status['mr'] } else { @{} }
    $delivery = if ($mr['url']) { "## [MR !$([int]$mr.iid)]($($mr.url))`n`n$(if ($mr['state']) { $mr.state } else { 'opened' })" } else { '尚未開 MR' }
    $nodes.Add((New-BoardText 'delivery' $delivery ($left['交付'] + $pad) $pad $cardW 200))
    $state = "$($Status.state)"
    if ($state -cin 'PARKED', 'BLOCKED' -and $Status['resumeTo']) { $state += "（之後回到 $($Status.resumeTo)）" }
    $nodes.Add((New-BoardText 'item' "## [[work/$PageName|$Reference]]`n`n$($Status.title)`n`n**$state** · 返工 $([int]$Status['round']) 輪" 0 $lowY ($cardW + 2 * $pad) 260 $script:BoardColors[$now]))

    $moves = Get-VaultBoardMoves $Status
    for ($i = 0; $i -lt $script:BoardFlow.Count - 1; $i++) {
        $from = $script:BoardFlow[$i]; $to = $script:BoardFlow[$i + 1]
        $count = [int]$moves.Forward["$from>$to"]
        if ($count) { $edges.Add((New-BoardEdge $from 'right' $to 'left' $(if ($count -gt 1) { "$count 次" } else { '' }))) }
    }
    foreach ($room in $moves.Back.Keys) {
        if ($room -ceq 'Builder') { continue }
        $edges.Add((New-BoardEdge $room 'top' 'Builder' 'top' "$room 退回 $($moves.Back[$room].Count) 次：第 $($moves.Back[$room] -join '、') 輪" $script:BoardColors[$room]))
    }
    $ruled = @(if ($moves.Approved) { 'G1 核准' }; if ($moves.Rework.Count) { "交付前返工：第 $($moves.Rework -join '、') 輪" })
    if ($ruled.Count) { $edges.Add((New-BoardEdge 'Office Manager' 'top' 'Builder' 'bottom' ($ruled -join '；') $script:BoardColors['Office Manager'])) }
    if ($moves.Rework.Count) { $edges.Add((New-BoardEdge '交付' 'bottom' 'Office Manager' 'right' '' $script:BoardColors['Office Manager'])) }
    ConvertTo-BoardJson $nodes $edges
}

# $Items: { Status, Reference, PageName } of the open work items; PageName is $null when there is no page.
function ConvertTo-VaultOverviewBoard {
    param([AllowEmptyCollection()][object[]]$Items = @())
    $cardW = 340; $cardH = 300; $pad = $script:BoardPad
    $nodes = [Collections.Generic.List[object]]::new()
    $byRoom = @{}
    foreach ($name in $script:BoardColors.Keys) { $byRoom[$name] = @($Items | Where-Object { (Get-VaultBoardRoom $_.Status) -ceq $name } | Sort-Object { $_.Reference }) }
    $height = { param($names) $most = 1; foreach ($n in $names) { $most = [math]::Max($most, $byRoom[$n].Count) }; $most * ($cardH + $pad) + $pad }
    $roomW = $cardW + 2 * $pad
    $topH = & $height $script:BoardFlow
    $lowY = $topH + 200
    $lowH = & $height @('暫停', 'Office Manager')
    $place = [ordered]@{}
    $i = 0
    foreach ($name in $script:BoardFlow) { $place[$name] = @(($i * ($roomW + $script:BoardGap)), 0, $topH); $i++ }
    $place['暫停'] = @(0, $lowY, $lowH)
    $place['Office Manager'] = @($place['Builder'][0], $lowY, $lowH)
    foreach ($name in $place.Keys) {
        $x, $y, $h = $place[$name]
        $title = switch ($name) { '交付' { '待交付' } 'Office Manager' { 'Office Manager：等我裁決或處理' } default { $name } }
        $nodes.Add((New-BoardRoom $name "$title（$($byRoom[$name].Count)）" $x $y $roomW $h))
        $cardY = $y + $pad
        foreach ($item in $byRoom[$name]) {
            $s = $item.Status
            $head = if ($item.PageName) { "[[work/$($item.PageName)|$($item.Reference)]]" } else { $item.Reference }
            # The way to the item's own board is a line of its own, as a heading, so it is easy to hit.
            $flow = if ($item.PageName) { "`n`n### [[boards/$($item.PageName).canvas|查看流程 →]]" } else { '' }
            $title = "$($s.title)"; if ($title.Length -gt 60) { $title = $title.Substring(0, 59) + '…' }
            $facts = @("**$($s.state)**"; if ([int]$s['round']) { "返工 $([int]$s['round']) 輪" }; if ($null -ne $s['pendingDecision']) { "等裁決 #$([int]$s.pendingDecision)" }) -join ' · '
            # What an agent is doing on it right now (Get-VaultLiveLine); absent when nobody is.
            $live = if ($item.PSObject.Properties['Live'] -and $item.Live) { "`n`n$($item.Live)" } else { '' }
            $nodes.Add((New-BoardText "item-$($s.id)" "$head`n`n$title`n`n$facts$live$flow" ($x + $pad) $cardY $cardW $cardH $script:BoardColors[$name]))
            $cardY += $cardH + $pad
        }
    }
    $edges = @(
        for ($i = 0; $i -lt $script:BoardFlow.Count - 1; $i++) { New-BoardEdge $script:BoardFlow[$i] 'right' $script:BoardFlow[$i + 1] 'left' }
        foreach ($room in 'Tester', 'Security', 'Reviewer') { New-BoardEdge $room 'top' 'Builder' 'top' $(if ($room -ceq 'Reviewer') { '退回' }) $script:BoardColors[$room] }
        New-BoardEdge 'Office Manager' 'top' 'Builder' 'bottom' '裁決' $script:BoardColors['Office Manager']
    )
    ConvertTo-BoardJson $nodes $edges
}

Export-ModuleMember -Function ConvertTo-VaultItemBoard, ConvertTo-VaultOverviewBoard

# Writes one /team discussion into an Obsidian vault: a note and a debate canvas (JSON Canvas format).
#
#   pwsh -NoProfile -File team-vault.ps1 -Report <report.json> [-VaultPath <vault>] [-DryRun]
#
#   <vault>/team/<date>-<topic>.md       the discussion: conclusion, lineup, findings, challenges
#   <vault>/team/<date>-<topic>.canvas   one column per teammate with its findings; an arrow per challenge
#   <vault>/team/roles/<role>.md         one note per role, so the graph links roles and discussions
#   <vault>/team/團隊討論.md              index of all discussions
#
# The report is written by the team lead. Fields:
#   topic       string, required
#   date        "yyyy-MM-dd", optional (today when absent)
#   project     string, optional
#   summary     string, required: the merged conclusion
#   members     [{ name, role }], at least one; role is the agent type (e.g. team-architect) or null
#   findings    [{ id, by, title, detail, evidence, severity }]; by is a member name; detail, evidence
#               and severity are optional
#   challenges  [{ from, finding, outcome, note }]; from is a member name, finding a finding id,
#               outcome "survived" or "dropped"
#   notCovered  [string], optional
# A finding's status is derived: dropped when a challenge dropped it, survived when it was challenged and
# none dropped it, unchallenged otherwise.
#
# Without -VaultPath the vault is the vaultPath of Huddle's config/office.json. The vault must exist. The
# same report gives the same files; a second run for the same date and topic overwrites them. Prints JSON.
# Local only: it reads the report, the agent definitions and that config, and writes only under <vault>/team.

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Report,
    [string]$VaultPath,
    [string]$HuddleConfig = (Join-Path $HOME 'Supervisor-Agent\config\office.json'),
    [string]$AgentsPath = (Join-Path $HOME '.claude\agents'),
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)

function Stop-WithErrors([string[]]$Errors) {
    [ordered]@{ ok = $false; errors = @($Errors) } | ConvertTo-Json -Depth 4
    exit 1
}

# A JSON string is also a valid double-quoted YAML scalar.
function ConvertTo-YamlString([AllowNull()][string]$Value) { ConvertTo-Json -InputObject ([string]$Value) -Compress }

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $null }
}

function Get-Text($Object, [string]$Name) {
    $v = Get-Prop $Object $Name
    if ($null -eq $v) { '' } else { ([string]$v).Trim() }
}

# Text that goes on one line: a table cell, a heading, a canvas label.
function ConvertTo-OneLine([string]$Text) { (($Text -replace '\s+', ' ') -replace '\|', '\|').Trim() }

# File name part of a topic: no path or link characters, at most 40 characters.
function ConvertTo-Slug([string]$Text) {
    $s = ($Text -replace '[\\/:*?"<>|#^\[\]\x00-\x1f]', ' ' -replace '\s+', ' ').Trim().Trim('.')
    if ($s.Length -gt 40) { $s = $s.Substring(0, 40).Trim() }
    $s
}

function Write-TextFile([string]$Path, [string]$Text) {
    $result = if (-not (Test-Path -LiteralPath $Path)) { 'created' }
    elseif ([IO.File]::ReadAllText($Path) -ceq $Text) { 'unchanged' }
    else { 'updated' }
    if ($result -cne 'unchanged' -and -not $DryRun) {
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
        $tmp = "$Path.$PID.tmp"
        try {
            [IO.File]::WriteAllText($tmp, $Text, $utf8)
            [IO.File]::Move($tmp, $Path, $true)
        }
        finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
    }
    $result
}

# --- read and check -------------------------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $Report -PathType Leaf)) { Stop-WithErrors "Report '$Report' not found." }
try { $r = Get-Content -Raw -Encoding utf8 -LiteralPath $Report | ConvertFrom-Json }
catch { Stop-WithErrors "Report is not valid JSON: $($_.Exception.Message)" }

if (-not $VaultPath) {
    if (-not (Test-Path -LiteralPath $HuddleConfig -PathType Leaf)) { Stop-WithErrors "No -VaultPath given and '$HuddleConfig' not found." }
    try { $VaultPath = Get-Prop (Get-Content -Raw -Encoding utf8 -LiteralPath $HuddleConfig | ConvertFrom-Json) 'vaultPath' }
    catch { Stop-WithErrors "'$HuddleConfig' is not valid JSON: $($_.Exception.Message)" }
    if (-not $VaultPath) { Stop-WithErrors "'$HuddleConfig' has no vaultPath; give -VaultPath." }
}
if (-not (Test-Path -LiteralPath $VaultPath -PathType Container)) { Stop-WithErrors "Vault '$VaultPath' does not exist." }

$errors = [Collections.Generic.List[string]]::new()
$topic = Get-Text $r 'topic'
$summary = Get-Text $r 'summary'
$project = Get-Text $r 'project'
$date = Get-Text $r 'date'
if (-not $date) { $date = (Get-Date).ToString('yyyy-MM-dd') }
if (-not $topic) { $errors.Add('topic is required.') }
if (-not $summary) { $errors.Add('summary is required.') }
if ($date -notmatch '^\d{4}-\d{2}-\d{2}$') { $errors.Add("date '$date' is not yyyy-MM-dd.") }
$slug = ConvertTo-Slug $topic
if ($topic -and -not $slug) { $errors.Add('topic has no character usable in a file name.') }

$members = @(Get-Prop $r 'members' | Where-Object { $null -ne $_ })
if ($members.Count -eq 0) { $errors.Add('members needs at least one entry.') }
$memberNames = [Collections.Generic.List[string]]::new()
foreach ($m in $members) {
    $name = Get-Text $m 'name'
    if (-not $name) { $errors.Add('a member has no name.'); continue }
    if ($memberNames -ccontains $name) { $errors.Add("member '$name' is listed twice."); continue }
    $memberNames.Add($name)
}

$findings = @(Get-Prop $r 'findings' | Where-Object { $null -ne $_ })
$findingIds = [Collections.Generic.List[string]]::new()
foreach ($f in $findings) {
    $id = Get-Text $f 'id'
    if (-not $id) { $errors.Add('a finding has no id.'); continue }
    if ($findingIds -ccontains $id) { $errors.Add("finding '$id' is listed twice."); continue }
    $findingIds.Add($id)
    if (-not (Get-Text $f 'title')) { $errors.Add("finding '$id' has no title.") }
    if ($memberNames -cnotcontains (Get-Text $f 'by')) { $errors.Add("finding '$id': by '$(Get-Text $f 'by')' is not a member.") }
}

$challenges = @(Get-Prop $r 'challenges' | Where-Object { $null -ne $_ })
foreach ($c in $challenges) {
    $what = "challenge '$(Get-Text $c 'from')' -> '$(Get-Text $c 'finding')'"
    if ($memberNames -cnotcontains (Get-Text $c 'from')) { $errors.Add("${what}: from is not a member.") }
    if ($findingIds -cnotcontains (Get-Text $c 'finding')) { $errors.Add("${what}: finding is not a finding id.") }
    if ((Get-Text $c 'outcome') -cnotin 'survived', 'dropped') { $errors.Add("${what}: outcome must be survived or dropped.") }
}
if ($errors.Count) { Stop-WithErrors $errors }

$statusOf = @{}
foreach ($f in $findings) {
    $mine = @($challenges | Where-Object { (Get-Text $_ 'finding') -ceq (Get-Text $f 'id') })
    $statusOf[(Get-Text $f 'id')] = if ($mine.Count -eq 0) { 'unchallenged' }
    elseif (@($mine | Where-Object { (Get-Text $_ 'outcome') -ceq 'dropped' }).Count) { 'dropped' }
    else { 'survived' }
}
$statusLabel = @{ survived = '經挑戰後成立'; dropped = '被推翻'; unchallenged = '未被挑戰' }
$outcomeLabel = @{ survived = '存活'; dropped = '推翻' }

$baseName = "$date-$slug"
$teamDir = Join-Path $VaultPath 'team'
$notePath = Join-Path $teamDir "$baseName.md"
$canvasPath = Join-Path $teamDir "$baseName.canvas"

# Role notes: only for roles whose name is safe as a file name.
$roleOf = @{}
foreach ($m in $members) {
    $role = Get-Text $m 'role'
    $roleOf[(Get-Text $m 'name')] = if ($role -match '^[A-Za-z0-9][A-Za-z0-9_-]*$') { $role } else { $null }
}
$roles = @($roleOf.Values | Where-Object { $_ } | Sort-Object -Unique)

# --- the note -------------------------------------------------------------------------------------------

function Format-Finding($Finding) {
    $id = Get-Text $Finding 'id'
    $severity = Get-Text $Finding 'severity'
    $by = Get-Text $Finding 'by'
    $head = "### $id $(ConvertTo-OneLine (Get-Text $Finding 'title'))"
    $meta = "提出：$by" + $(if ($severity) { " · 嚴重度：$severity" }) + " · $($statusLabel[$statusOf[$id]])"
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add($head); $lines.Add(''); $lines.Add($meta)
    $detail = Get-Text $Finding 'detail'
    if ($detail) { $lines.Add(''); $lines.Add($detail) }
    $evidence = Get-Text $Finding 'evidence'
    if ($evidence) { $lines.Add(''); $lines.Add("證據：$evidence") }
    $mine = @($challenges | Where-Object { (Get-Text $_ 'finding') -ceq $id })
    if ($mine.Count) {
        $lines.Add('')
        foreach ($c in $mine) {
            $note = ConvertTo-OneLine (Get-Text $c 'note')
            $lines.Add("- 挑戰（$(Get-Text $c 'from')）→ $($outcomeLabel[(Get-Text $c 'outcome')])" + $(if ($note) { "：$note" }))
        }
    }
    $lines -join "`n"
}

$kept = @($findings | Where-Object { $statusOf[(Get-Text $_ 'id')] -cne 'dropped' })
$dropped = @($findings | Where-Object { $statusOf[(Get-Text $_ 'id')] -ceq 'dropped' })
$survivedCount = @($findings | Where-Object { $statusOf[(Get-Text $_ 'id')] -ceq 'survived' }).Count

$note = [Collections.Generic.List[string]]::new()
$note.Add('---')
$note.Add('type: team-session')
$note.Add("topic: $(ConvertTo-YamlString $topic)")
$note.Add("date: $date")
if ($project) { $note.Add("project: $(ConvertTo-YamlString $project)") }
$note.Add("members: [$(($memberNames | ForEach-Object { ConvertTo-YamlString $_ }) -join ', ')]")
$note.Add("roles: [$(($roles | ForEach-Object { ConvertTo-YamlString $_ }) -join ', ')]")
# Who had which role, as "name:role" (role empty when it has none): the Huddle office plugin seats them.
$note.Add("lineup: [$(($memberNames | ForEach-Object { ConvertTo-YamlString "$($_):$($roleOf[$_])" }) -join ', ')]")
$note.Add("findings: $($findings.Count)")
$note.Add("survived: $survivedCount")
$note.Add("dropped: $($dropped.Count)")
$note.Add("challenges: $($challenges.Count)")
$note.Add('---')
$note.Add('')
$note.Add("# $(ConvertTo-OneLine $topic)")
$note.Add('')
$note.Add('> [!info] /team 的討論紀錄，由 `team-vault.ps1` 產生，重新匯出會整頁覆寫。')
$note.Add('')
$note.Add("[[team/$baseName.canvas|辯論畫布 →]] · [[team/團隊討論|所有討論]]")
$note.Add('')
$note.Add('## 結論')
$note.Add('')
$note.Add($summary)
$note.Add('')
$note.Add('## 陣容')
$note.Add('')
foreach ($name in $memberNames) {
    $role = $roleOf[$name]
    $count = @($findings | Where-Object { (Get-Text $_ 'by') -ceq $name }).Count
    $asked = @($challenges | Where-Object { (Get-Text $_ 'from') -ceq $name }).Count
    $note.Add("- $name" + $(if ($role) { "：[[team/roles/$role|$role]]" }) + "（提出 $count 項，挑戰 $asked 次）")
}
$note.Add('')
$note.Add("## 成立的發現（$($kept.Count)）")
$note.Add('')
if ($kept.Count) { foreach ($f in $kept) { $note.Add((Format-Finding $f)); $note.Add('') } } else { $note.Add('無。'); $note.Add('') }
$note.Add("## 被推翻的發現（$($dropped.Count)）")
$note.Add('')
if ($dropped.Count) { foreach ($f in $dropped) { $note.Add((Format-Finding $f)); $note.Add('') } } else { $note.Add('無。'); $note.Add('') }
$note.Add('## 沒有涵蓋到的範圍')
$note.Add('')
$notCovered = @(Get-Prop $r 'notCovered' | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
if ($notCovered.Count) { foreach ($n in $notCovered) { $note.Add("- $(ConvertTo-OneLine $n)") } } else { $note.Add('無。') }
$noteText = (($note -join "`n") -replace "`r`n", "`n") + "`n"

# --- the canvas -----------------------------------------------------------------------------------------
# A header card, then one column (group) per teammate with a card per finding. Positions are computed, so
# the same report gives the same canvas. Colours are the JSON Canvas presets: 1 red, 4 green.

$pad = 30; $cardW = 340; $gap = 200; $top = 260
$cardColor = @{ survived = '4'; dropped = '1'; unchallenged = $null }
$nodes = [Collections.Generic.List[object]]::new()
$edges = [Collections.Generic.List[object]]::new()

function Get-CardHeight([string]$Text) {
    # About 18 full-width characters a line at this width; every line break is a line too.
    $lines = 0
    foreach ($line in ($Text -split "`n")) { $lines += [math]::Max(1, [math]::Ceiling($line.Length / 18)) }
    [int][math]::Min(520, 60 + $lines * 26)
}

$columnOf = @{}
$groupId = @{}
$cardId = @{}
$x = 0
$i = 0
foreach ($name in $memberNames) {
    $columnOf[$name] = $i
    $groupId[$name] = "member-$i"
    $y = $top + $pad
    $cards = [Collections.Generic.List[object]]::new()
    $n = 0
    foreach ($f in @($findings | Where-Object { (Get-Text $_ 'by') -ceq $name })) {
        $id = Get-Text $f 'id'
        $severity = Get-Text $f 'severity'
        $text = "**$id** $(ConvertTo-OneLine (Get-Text $f 'title'))`n`n$($statusLabel[$statusOf[$id]])" + $(if ($severity) { " · $severity" })
        $evidence = ConvertTo-OneLine (Get-Text $f 'evidence')
        if ($evidence) { $text += "`n`n$evidence" }
        $h = Get-CardHeight $text
        $card = [ordered]@{ id = "finding-$i-$n"; type = 'text'; x = $x + $pad; y = $y; width = $cardW; height = $h; text = $text }
        if ($cardColor[$statusOf[$id]]) { $card.color = $cardColor[$statusOf[$id]] }
        $cards.Add($card)
        $cardId[$id] = $card.id
        $y += $h + $pad
        $n++
    }
    $role = $roleOf[$name]
    $label = if ($role) { "$name（$role）" } else { $name }
    $height = [math]::Max(200, $y - $top)
    $nodes.Add([ordered]@{ id = $groupId[$name]; type = 'group'; x = $x; y = $top; width = $cardW + 2 * $pad; height = $height; label = $label })
    foreach ($card in $cards) { $nodes.Add($card) }
    $x += $cardW + 2 * $pad + $gap
    $i++
}
$totalW = [math]::Max($cardW + 2 * $pad, $x - $gap)
$headText = "# $(ConvertTo-OneLine $topic)`n`n$date · 發現 $($findings.Count) 項 · 成立 $($kept.Count) · 推翻 $($dropped.Count) · 挑戰 $($challenges.Count) 次`n`n[[team/$baseName|討論紀錄 →]]"
$nodes.Insert(0, [ordered]@{ id = 'head'; type = 'text'; x = 0; y = 0; width = $totalW; height = 200; text = $headText })

$e = 0
foreach ($c in $challenges) {
    $from = Get-Text $c 'from'
    $finding = Get-Text $c 'finding'
    $owner = Get-Text ($findings | Where-Object { (Get-Text $_ 'id') -ceq $finding } | Select-Object -First 1) 'by'
    $outcome = Get-Text $c 'outcome'
    $edge = [ordered]@{ id = "challenge-$e"; fromNode = $groupId[$from]; toNode = $cardId[$finding] }
    if ($columnOf[$from] -lt $columnOf[$owner]) { $edge.fromSide = 'right'; $edge.toSide = 'left' }
    elseif ($columnOf[$from] -gt $columnOf[$owner]) { $edge.fromSide = 'left'; $edge.toSide = 'right' }
    else { $edge.fromSide = 'bottom'; $edge.toSide = 'bottom' }
    $edge.color = if ($outcome -ceq 'dropped') { '1' } else { '4' }
    $edge.label = $outcomeLabel[$outcome]
    $edges.Add($edge)
    $e++
}
$canvasText = ((ConvertTo-Json -InputObject ([ordered]@{ nodes = @($nodes); edges = @($edges) }) -Depth 5) -replace "`r`n", "`n") + "`n"

# --- role notes and the index ---------------------------------------------------------------------------

function Get-RoleDescription([string]$Role) {
    $file = Join-Path $AgentsPath "$Role.md"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
    foreach ($line in (Get-Content -Encoding utf8 -LiteralPath $file -TotalCount 12)) {
        if ($line -match '^description:\s*(.+)$') { return $Matches[1].Trim().Trim('"') }
    }
    $null
}

$results = [ordered]@{}
foreach ($role in $roles) {
    $description = Get-RoleDescription $role
    $text = @"
---
type: team-role
role: $(ConvertTo-YamlString $role)
---

# $role

> [!info] /team 的班底，由 ``team-vault.ps1`` 產生，會被覆寫。定義在 ``~/.claude/agents/$role.md``。

$(if ($description) { $description } else { '找不到這個角色的定義檔。' })

參與過的討論見這一頁的反向連結，或 [[team/團隊討論|所有討論]]。
"@ -replace "`r`n", "`n"
    $results["team/roles/$role.md"] = Write-TextFile (Join-Path $teamDir "roles\$role.md") ($text + "`n")
}

$indexText = @'
---
type: team-index
---

# 團隊討論

> [!info] /team 的討論紀錄索引，由 `team-vault.ps1` 產生，會被覆寫。

```base
filters:
  and:
    - type == "team-session"
views:
  - type: table
    name: 所有討論
    order:
      - file.name
      - topic
      - project
      - members
      - findings
      - survived
      - dropped
      - challenges
    sort:
      - property: date
        direction: DESC
```
'@ -replace "`r`n", "`n"
$results['team/團隊討論.md'] = Write-TextFile (Join-Path $teamDir '團隊討論.md') ($indexText + "`n")
$results["team/$baseName.md"] = Write-TextFile $notePath $noteText
$results["team/$baseName.canvas"] = Write-TextFile $canvasPath $canvasText

[ordered]@{
    ok      = $true
    dryRun  = [bool]$DryRun
    vault   = $VaultPath
    note    = $notePath
    canvas  = $canvasPath
    files   = $results
    counts  = [ordered]@{ findings = $findings.Count; kept = $kept.Count; dropped = $dropped.Count; challenges = $challenges.Count }
} | ConvertTo-Json -Depth 4

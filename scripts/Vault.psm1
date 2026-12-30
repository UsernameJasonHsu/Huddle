# Obsidian vault export (SPEC §3.15): renders one work item folder (office/work/<id>/) as one Markdown
# page, <vaultPath>/work/<id>.md, so its history outlives the retention (SPEC §3.7). One way only: Huddle
# writes the page and never reads a decision or a state back from it. Output is deterministic: the same
# files give the same page, so an export that changes nothing leaves the text alone. The item's replay
# page (Replay.psm1) goes to <vaultPath>/replay/<id>.html, linked from the page.
#
# The notes are linked so Obsidian's graph shows who made what and which items meet:
#   offices/<agent>/<agent>.md        home of an agent
#   offices/<agent>/<id>-<file>.md    one file that agent made, linked to its home and its work item
#   work/<id>.md                      the work item; embeds those files, so each text is stored once
#   modules/<project>/<module>.md     a folder of the repo, linked from the items that changed it
# boards/<id>.canvas lays the same notes out in a room per agent (VaultBoard.psm1).
#
# This module knows nothing about the office state machine; Office.psm1 imports it and finds the paths.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'VaultBoard.psm1')

$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)

# Page sections in order. Raw agent replies, test logs and events.jsonl are left out: the reports and
# thread.md already say what came of them.
$script:VaultSections = @(
    @{ File = 'brief.md'; Heading = 'Brief'; Agent = 'Intake' }
    @{ File = 'plan.md'; Heading = '計畫'; Agent = 'Builder' }
    @{ File = 'analysis-comment.md'; Heading = '分析留言草稿'; Agent = 'Builder' }
    @{ File = 'decisions'; Heading = '裁決'; Agent = 'Office Manager' }
    @{ File = 'test-report.md'; Heading = '測試報告'; Agent = 'Tester' }
    @{ File = 'security-report.md'; Heading = '安全審查'; Agent = 'Security' }
    @{ File = 'review-report.md'; Heading = '程式審查'; Agent = 'Reviewer' }
    @{ File = 'manual-test.md'; Heading = '手動測試'; Agent = 'Tester' }
    @{ File = 'mr-draft.md'; Heading = 'MR 草稿'; Agent = 'Builder' }
    @{ File = 'thread.md'; Heading = 'Thread'; Agent = $null }   # everyone's, so it stays on the item's page
)

# Folders that say nothing about what a change is about: nearly every item touches them.
$script:VaultModuleSkip = '^(tests?|__tests__|locales)$'

# A JSON string is also a valid double-quoted YAML scalar.
function ConvertTo-VaultYamlString([AllowNull()][string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return 'null' }
    ConvertTo-Json -InputObject $Value -Compress
}

# Moves every heading two levels down (at most level 6) so a whole file fits under a `##` section.
# Lines inside code fences are left alone; a fence the file never closes is closed at its end, or it
# would swallow the rest of the page.
function ConvertTo-VaultSectionBody([AllowEmptyString()][string]$Text) {
    $fence = $null
    $lines = foreach ($line in ($Text -replace "`r`n", "`n").TrimEnd() -split "`n") {
        if ($line -match '^\s*(`{3,}|~{3,})(.*)$') {
            $mark = $Matches[1]
            if (-not $fence) { $fence = $mark }
            elseif ($mark[0] -ceq $fence[0] -and $mark.Length -ge $fence.Length -and -not $Matches[2].Trim()) { $fence = $null }
            $line
        }
        elseif (-not $fence -and $line -match '^(#{1,6})(\s.*)$') {
            ('#' * [math]::Min(6, $Matches[1].Length + 2)) + $Matches[2]
        }
        else { $line }
    }
    if ($fence) { $lines = @($lines) + $fence }
    @($lines) -join "`n"
}

# Files changed by the work item's own commits (merges of the base branch do not count). $null when
# git cannot tell: no repo, or the commits are gone.
function Get-VaultChangedFiles([AllowNull()][string]$Repo, [AllowNull()][string]$Base, [AllowNull()][string]$Head) {
    if (-not $Repo -or -not $Base -or -not $Head -or -not (Test-Path -LiteralPath $Repo -PathType Container)) { return $null }
    # git prints UTF-8; PowerShell decodes it with the console encoding, which depends on the caller.
    $encoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = $script:Utf8NoBom
        $out = @(& git -C $Repo -c core.quotepath=false log --first-parent --no-merges --name-only --pretty=format: "$Base..$Head" 2>$null)
        $code = $LASTEXITCODE
    }
    finally { [Console]::OutputEncoding = $encoding }
    if ($code -ne 0) { return $null }
    , @($out | Where-Object { $_ } | Sort-Object -Unique -CaseSensitive)
}

# The folders of the changed files, as { Path, Name, Target }: Target is the note's path in the vault
# without .md. Files in the repo root have no module; a planned pattern counts up to its first wildcard.
function Get-VaultModules([string]$Project, [AllowEmptyCollection()][string[]]$Files) {
    $seen = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($f in $Files) {
        $parts = @("$f" -replace '\\', '/' -split '/')
        $dirs = [Collections.Generic.List[string]]::new()
        foreach ($p in ($parts | Select-Object -SkipLast 1)) { if ($p -match '[*?]') { break }; if ($p -and $p -cne '.') { $dirs.Add($p) } }
        if ($dirs.Count -and -not @($dirs | Where-Object { $_ -match $script:VaultModuleSkip }).Count) { $null = $seen.Add($dirs -join '/') }
    }
    $short = ($Project -split '/')[-1]
    foreach ($path in $seen) {
        # Not allowed in a file name, or special inside a [[link]].
        $name = "$short › $($path -replace '/', ' › ')" -replace '[\[\]#^|:"<>]', '_'
        [pscustomobject]@{ Path = $path; Name = $name; Target = "modules/$($Project.ToLowerInvariant() -replace '/', '-')/$name" }
    }
}

# Home note of an agent. The table lists its files, the items still open first.
function ConvertTo-VaultOfficeHome([string]$Agent) {
    @"
---
type: huddle-office
agent: "$Agent"
---

# $Agent 辦公室

> [!info] Huddle 自動產生，會被覆寫。

``````base
filters:
  and:
    - type == "huddle-doc"
    - agent == "$Agent"
views:
  - type: table
    name: 經手的文件
    order:
      - file.name
      - doc
      - work
      - title
      - state
      - created
    sort:
      - property: active
        direction: DESC
      - property: created
        direction: DESC
``````
"@ -replace "`r`n", "`n"
}

# Note of a module. The table lists the items that changed it.
function ConvertTo-VaultModulePage([string]$Project, [string]$Path) {
    @"
---
type: huddle-module
project: $(ConvertTo-VaultYamlString $Project)
path: $(ConvertTo-VaultYamlString $Path)
---

# $Path

> [!info] Huddle 自動產生，會被覆寫。

``````base
filters:
  and:
    - type == "huddle-work"
    - file.hasLink(this.file)
views:
  - type: table
    name: 改過這裡的單
    order:
      - file.name
      - title
      - state
      - delivered
    sort:
      - property: created
        direction: DESC
``````
"@ -replace "`r`n", "`n"
}

# thread.md as entries { At, From, To, Kind, Lines }: "### [yyyy-MM-dd HH:mm] from → to · kind", then text.
function Read-VaultThread([string]$Path) {
    $entries = [Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return , $entries }
    $cur = $null
    foreach ($line in "$(Get-Content -Raw -Encoding utf8 -LiteralPath $Path)" -replace "`r`n", "`n" -split "`n") {
        if ($line -match '^### \[(\d{4}-\d{2}-\d{2} \d{2}:\d{2})\] (\S+) → (\S+) · (\S+)\s*$') {
            $cur = [pscustomobject]@{ At = $Matches[1]; From = $Matches[2]; To = $Matches[3]; Kind = $Matches[4]; Lines = [Collections.Generic.List[string]]::new() }
            $entries.Add($cur)
        }
        elseif ($cur) { $cur.Lines.Add($line) }
    }
    foreach ($e in $entries) { while ($e.Lines.Count -and -not $e.Lines[$e.Lines.Count - 1].Trim()) { $e.Lines.RemoveAt($e.Lines.Count - 1) } }
    , $entries
}

# The first line of what an entry says.
function Get-VaultThreadGist($Entry) {
    "$(@($Entry.Lines | Where-Object { $_.Trim() -and -not $_.StartsWith('refs:') } | Select-Object -First 1))".Trim()
}

# The thread as one foldable callout per round, the last one open: a long item stays readable, and the
# old rounds are one click away. A new round starts where the round counter of the state machine goes up
# (a move into BUILDING that is not a resume; after a new plan it is a new start, not a round). The role names carry a class for the vault's CSS snippet.
function ConvertTo-VaultThread($Entries) {
    $groups = [Collections.Generic.List[object]]::new()
    $group = $null
    $built = $false
    $round = 0
    foreach ($e in $Entries) {
        $title = if (-not $group) { '準備' }
        if ($e.Kind -ceq 'state' -and (Get-VaultThreadGist $e) -match '^(?:Resumed: )?([A-Z_]+) -> BUILDING\b' -and $Matches[1] -cnotin 'PARKED', 'BLOCKED') {
            $title = if (-not $built) { '首次建置' } elseif ($Matches[1] -ceq 'PLANNED') { '重新計畫後開工' } else { $round++; "返工第 $round 輪" }
            $built = $true
        }
        if ($title) { $group = [pscustomobject]@{ Title = $title; Entries = [Collections.Generic.List[object]]::new() }; $groups.Add($group) }
        $group.Entries.Add($e)
    }
    $who = { param($role) "<span class=`"huddle-who huddle-$($role.ToLowerInvariant() -replace '[^a-z]', '-')`">$role</span>" }
    $blocks = for ($i = 0; $i -lt $groups.Count; $i++) {
        $g = $groups[$i]
        $lines = [Collections.Generic.List[string]]::new()
        $lines.Add("> [!note]$(if ($i -eq $groups.Count - 1) { '+' } else { '-' }) $($g.Title) · $($g.Entries[0].At) 起 · $($g.Entries.Count) 則")
        foreach ($e in $g.Entries) {
            $rest = @($e.Lines)
            if ($e.Kind -ceq 'state' -and $rest.Count) { $lines.Add("> ↪ $($e.At) · $($rest[0])"); $rest = @($rest | Select-Object -Skip 1) }
            else { $lines.Add("> **$($e.At)** $(& $who $e.From) → $(& $who $e.To) · $($e.Kind)") }
            foreach ($line in $rest) { $lines.Add("> $line".TrimEnd()) }
            $lines.Add('>')
        }
        $lines.RemoveAt($lines.Count - 1)
        $lines -join "`n"
    }
    @($blocks) -join "`n`n"
}

# The callout that opens the page: where the item is, and the last word of each agent of the loop.
function ConvertTo-VaultSummary($Status, $Entries) {
    $state = "**$($Status.state)**"
    if ($Status.state -cin 'PARKED', 'BLOCKED' -and $Status['resumeTo']) { $state += "（之後回到 $($Status.resumeTo)）" }
    $facts = @(
        $state
        if ([int]$Status['round']) { "返工 $([int]$Status['round']) 輪" }
        if ($null -ne $Status['pendingDecision']) { "等裁決 #$([int]$Status.pendingDecision)" }
        if ($Status['abandonedAt']) { '已放棄' }
    )
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add('> [!summary] 現況')
    $lines.Add("> $($facts -join ' · ')")
    foreach ($role in 'Builder', 'Tester', 'Security', 'Reviewer') {
        $last = @($Entries | Where-Object { $_.From -ceq $role.ToLowerInvariant() -and $_.Kind -cin 'done', 'blocked', 'objection' } | Select-Object -Last 1)
        if ($last.Count) { $lines.Add("> - **$role**（$($last[0].At) $($last[0].Kind)）：$(Get-VaultThreadGist $last[0])") }
    }
    $lines -join "`n"
}

# Renders the work item page and the notes it links to. $PageName is the page's file name without .md.
# Returns { Id, Files, FilesSource, Text, Notes: [ { Path, Text } ], Gone: paths of notes whose source
# file no longer exists }; paths are relative to the vault.
function ConvertTo-VaultPage {
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [Parameter(Mandatory)][string]$PageName,
        [AllowNull()][string]$RepoPath,
        [AllowEmptyCollection()][string[]]$PlannedPaths = @(),
        [string]$ReplayLink
    )
    $s = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $WorkDir 'status.json') | ConvertFrom-Json -AsHashtable -DateKind String
    $build = if ($s['build']) { $s['build'] } else { @{} }
    $mr = if ($s['mr']) { $s['mr'] } else { @{} }
    $reference = "$($s.project)#$($s.iid)"
    $short = "$(($s.project -split '/')[-1])#$($s.iid)"
    $delivered = @($s.history | Where-Object { $_.to -ceq 'DELIVERED' } | Select-Object -Last 1)
    $mrState = if ($mr['state']) { $mr['state'] } elseif ($mr['iid']) { 'opened' } else { $null }

    $files = Get-VaultChangedFiles $RepoPath $build['baseCommit'] $build['head']
    $filesSource = 'commits'
    if ($null -eq $files) { $files = @($PlannedPaths | Where-Object { $_ } | Select-Object -Unique); $filesSource = 'plan' }

    $y = [Collections.Generic.List[string]]::new()
    $y.Add('---')
    $y.Add('type: huddle-work')
    $y.Add("id: $(ConvertTo-VaultYamlString $s.id)")
    $y.Add("aliases: [$(ConvertTo-VaultYamlString $short)]")
    $y.Add("title: $(ConvertTo-VaultYamlString $s.title)")
    $y.Add("project: $(ConvertTo-VaultYamlString $s.project)")
    $y.Add("iid: $([int]$s.iid)")
    $y.Add("state: $($s.state)")
    $y.Add("issue: $(ConvertTo-VaultYamlString $s['webUrl'])")
    $y.Add("mr: $(ConvertTo-VaultYamlString $mr['url'])")
    $y.Add("mr_state: $(ConvertTo-VaultYamlString $mrState)")
    $y.Add("branch: $(ConvertTo-VaultYamlString $build['branch'])")
    $y.Add("base_commit: $(ConvertTo-VaultYamlString $build['baseCommit'])")
    $y.Add("head_commit: $(ConvertTo-VaultYamlString $build['head'])")
    $y.Add("rounds: $(if ($null -ne $s['round']) { [int]$s['round'] } else { 0 })")
    $y.Add("created: $(ConvertTo-VaultYamlString $s['createdAt'])")
    $y.Add("delivered: $(if ($delivered.Count) { $delivered[0].at.Substring(0, 10) } else { 'null' })")
    $y.Add("files_source: $filesSource")
    $y.Add("file_count: $(@($files).Count)")
    $y.Add('---')

    $b = [Collections.Generic.List[string]]::new()
    $b.Add("# $short $($s.title)")
    $b.Add('> [!info] Huddle 自動產生，重新匯出時會整頁覆寫；心得請另開筆記，用連結指回這頁。')
    $links = @(if ($s['webUrl']) { "[Issue $reference]($($s.webUrl))" }; if ($mr['url']) { "[MR !$([int]$mr.iid)]($($mr.url))" }; "[[boards/$PageName.canvas|白板]]"; if ($ReplayLink) { "[操作時間軸（用瀏覽器開啟）]($ReplayLink)" })
    if ($links.Count) { $b.Add($links -join ' · ') }
    $notes = [Collections.Generic.List[object]]::new()
    $gone = [Collections.Generic.List[string]]::new()
    $documents = [Collections.Generic.List[object]]::new()
    $modules = @(Get-VaultModules $s.project @($files))
    $thread = Read-VaultThread (Join-Path $WorkDir 'thread.md')
    $b.Add((ConvertTo-VaultSummary $s $thread))
    if ($modules.Count) { $b.Add((@("> [!abstract]- 模組（$($modules.Count)）") + @($modules | ForEach-Object { "> - [[$($_.Target)|$($_.Path)]]" })) -join "`n") }
    if (@($files).Count) { $b.Add((@("> [!abstract]- 改動的檔案（$(@($files).Count)，來自 $filesSource）") + @($files | ForEach-Object { "> - ``$_``" })) -join "`n") }
    foreach ($m in $modules) { $notes.Add([pscustomobject]@{ Path = "$($m.Target).md"; Text = (ConvertTo-VaultModulePage $s.project $m.Path) + "`n" }) }
    foreach ($agent in @($script:VaultSections | ForEach-Object { $_.Agent } | Where-Object { $_ } | Select-Object -Unique)) {
        $notes.Add([pscustomobject]@{ Path = "offices/$agent/$agent.md"; Text = (ConvertTo-VaultOfficeHome $agent) + "`n" })
    }
    foreach ($section in $script:VaultSections) {
        $path = Join-Path $WorkDir $section.File
        $sources = if ($section.File -ceq 'decisions') {
            @(if (Test-Path -LiteralPath $path) {
                Get-ChildItem -LiteralPath $path -Filter '*.md' -File | Where-Object { $_.BaseName -match '^\d+$' } | Sort-Object { [int]$_.BaseName } | ForEach-Object FullName
            })
        }
        else { @(if (Test-Path -LiteralPath $path -PathType Leaf) { $path }) }
        $bodies = @($sources | ForEach-Object { ConvertTo-VaultSectionBody "$(Get-Content -Raw -Encoding utf8 -LiteralPath $_)" } | Where-Object { $_ })
        $target = if ($section.Agent) { "offices/$($section.Agent)/$PageName-$([IO.Path]::GetFileNameWithoutExtension($section.File))" }
        if (-not $bodies.Count) { if ($target) { $gone.Add("$target.md") }; continue }
        $content = (@("## $($section.Heading)") + $bodies) -join "`n`n"
        if (-not $target) { $b.Add("## $($section.Heading)"); if ($thread.Count) { $b.Add((ConvertTo-VaultThread $thread)) }; continue }
        $documents.Add([pscustomobject]@{ Agent = $section.Agent; Heading = $section.Heading; Target = $target })
        $b.Add("## $($section.Heading)")   # the page's own heading, for the outline; the vault's CSS hides the embedded one
        $b.Add("![[$target#$($section.Heading)]]")
        $workLink = "[[work/$PageName|$short]]"
        $notes.Add([pscustomobject]@{ Path = "$target.md"; Text = (@(
                        '---', 'type: huddle-doc', "doc: $(ConvertTo-VaultYamlString $section.Heading)", "agent: $(ConvertTo-VaultYamlString $section.Agent)"
                        "work: $(ConvertTo-VaultYamlString $workLink)", "title: $(ConvertTo-VaultYamlString $s.title)", "project: $(ConvertTo-VaultYamlString $s.project)"
                        "state: $($s.state)", "active: $(if ($s.state -ceq 'DELIVERED' -or $s['abandonedAt']) { 'false' } else { 'true' })", "created: $(ConvertTo-VaultYamlString $s['createdAt'])", '---'
                    ) -join "`n") + "`n`n$workLink · [[offices/$($section.Agent)/$($section.Agent)|$($section.Agent) 辦公室]]`n`n$content`n" })
    }
    $notes.Add([pscustomobject]@{ Path = "boards/$PageName.canvas"; Text = ConvertTo-VaultItemBoard -Status $s -PageName $PageName -Reference $short -Documents $documents })
    [pscustomobject]@{
        Id = $s.id; Files = @($files).Count; FilesSource = $filesSource; Notes = $notes; Gone = $gone
        Text = ($y -join "`n") + "`n`n" + ($b -join "`n`n") + "`n"
    }
}

# Where the page goes. An issue taken again after its folder was purged gets the same id; its page must
# not replace the earlier one, so it gets a name of its own (the `created` value tells them apart).
function Get-VaultPagePath([string]$VaultPath, [string]$Id, [string]$CreatedAt) {
    $path = [IO.Path]::Combine($VaultPath, 'work', "$Id.md")
    if (-not (Test-Path -LiteralPath $path)) { return $path }
    $mine = "created: $(ConvertTo-VaultYamlString $CreatedAt)"
    if (@(Get-Content -Encoding utf8 -LiteralPath $path -TotalCount 40) -ccontains $mine) { return $path }
    [IO.Path]::Combine($VaultPath, 'work', "$Id-$(($CreatedAt -replace '[^0-9]', '').PadRight(14, '0').Substring(0, 14)).md")
}

# Writes a file whole or not at all, and only when its text changes. Returns created | updated | unchanged.
function Write-VaultFile([string]$Path, [string]$Text, [bool]$DryRun) {
    $result = if (-not (Test-Path -LiteralPath $Path)) { 'created' }
    elseif ([IO.File]::ReadAllText($Path) -ceq $Text) { 'unchanged' }
    else { 'updated' }
    if ($result -cne 'unchanged' -and -not $DryRun) {
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force
        $tmp = "$Path.$PID.tmp"   # two sessions may export at the same time
        try {
            [IO.File]::WriteAllText($tmp, $Text, $script:Utf8NoBom)
            if ([IO.File]::ReadAllText($tmp) -cne $Text) { throw "'$tmp' does not read back as written." }
            [IO.File]::Move($tmp, $Path, $true)
        }
        finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } }
    }
    $result
}

function Get-VaultCreatedAt([string]$WorkDir) {
    $s = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $WorkDir 'status.json') | ConvertFrom-Json -AsHashtable -DateKind String
    [string]$s['createdAt']
}

function Get-VaultReplayPath([string]$VaultPath, [string]$PagePath) {
    [IO.Path]::Combine($VaultPath, 'replay', "$([IO.Path]::GetFileNameWithoutExtension($PagePath)).html")
}

# True when the work item has no page or no replay page yet, or a file the page is made from changed since
# either was exported. events.jsonl does not count: it changes with every tool call of a running agent.
function Test-VaultPageStale {
    param([Parameter(Mandatory)][string]$WorkDir, [Parameter(Mandatory)][string]$VaultPath)
    $path = Get-VaultPagePath $VaultPath (Split-Path -Leaf $WorkDir) (Get-VaultCreatedAt $WorkDir)
    $replayPath = Get-VaultReplayPath $VaultPath $path
    if (-not (Test-Path -LiteralPath $path) -or -not (Test-Path -LiteralPath $replayPath)) { return $true }
    $exported = @([IO.File]::GetLastWriteTimeUtc($path), [IO.File]::GetLastWriteTimeUtc($replayPath)) | Sort-Object | Select-Object -First 1
    $sources = @('status.json') + @($script:VaultSections | ForEach-Object { $_.File } | Where-Object { $_ -cne 'decisions' }) | ForEach-Object { Join-Path $WorkDir $_ }
    $decisions = Join-Path $WorkDir 'decisions'
    if (Test-Path -LiteralPath $decisions) { $sources += @(Get-ChildItem -LiteralPath $decisions -Filter '*.md' -File | ForEach-Object FullName) }
    foreach ($f in $sources) { if ((Test-Path -LiteralPath $f) -and [IO.File]::GetLastWriteTimeUtc($f) -ge $exported) { return $true } }
    $false
}

# Writes the page of one work item, the notes it links to and its replay page. Returns { id, path, result:
# created | updated | unchanged (page and notes together), files, filesSource, notes: how many, replay: the
# same three }; with -DryRun nothing is written and the results are what would happen. Throws when something cannot be written or does not read back as written; a
# failed replay page throws only after the page itself is written, so the text stays current. The file
# time of both is when the export started, for Test-VaultPageStale; a failed one keeps its old time, so
# the next sync tries again.
function Export-VaultPage {
    param(
        [Parameter(Mandatory)][string]$WorkDir,
        [Parameter(Mandatory)][string]$VaultPath,
        [AllowNull()][string]$RepoPath,
        [AllowEmptyCollection()][string[]]$PlannedPaths = @(),
        [switch]$DryRun
    )
    $started = [datetime]::UtcNow
    $path = Get-VaultPagePath $VaultPath (Split-Path -Leaf $WorkDir) (Get-VaultCreatedAt $WorkDir)
    $replayPath = Get-VaultReplayPath $VaultPath $path
    $replayResult = $replayError = $null
    try {
        if (-not (Get-Module Replay)) { Import-Module (Join-Path $PSScriptRoot 'Replay.psm1') }
        $html = ConvertTo-ReplayHtml -Model (Get-ReplayModel -WorkDir $WorkDir) -GeneratedAt $null
        $replayResult = Write-VaultFile $replayPath $html ([bool]$DryRun)
        if (-not $DryRun) { [IO.File]::SetLastWriteTimeUtc($replayPath, $started) }
    }
    catch { $replayError = $_.Exception.Message }
    $link = if (-not $replayError -or (Test-Path -LiteralPath $replayPath)) { "../replay/$(Split-Path -Leaf $replayPath)" } else { '' }
    $page = ConvertTo-VaultPage -WorkDir $WorkDir -PageName ([IO.Path]::GetFileNameWithoutExtension($path)) -RepoPath $RepoPath -PlannedPaths $PlannedPaths -ReplayLink $link
    # The page goes last: it is the one whose file time says the export is complete.
    $changed = $false
    foreach ($n in $page.Notes) { if ((Write-VaultFile (Join-Path $VaultPath $n.Path) $n.Text ([bool]$DryRun)) -cne 'unchanged') { $changed = $true } }
    foreach ($g in $page.Gone) {
        $old = Join-Path $VaultPath $g
        if (Test-Path -LiteralPath $old) { $changed = $true; if (-not $DryRun) { Remove-Item -LiteralPath $old -Force } }
    }
    $result = Write-VaultFile $path $page.Text ([bool]$DryRun)
    if ($result -ceq 'unchanged' -and $changed) { $result = 'updated' }
    if (-not $DryRun) { [IO.File]::SetLastWriteTimeUtc($path, $started) }
    if ($replayError) { throw "replay page: $replayError" }
    [ordered]@{ id = $page.Id; path = $path; result = $result; files = $page.Files; filesSource = $page.FilesSource; notes = $page.Notes.Count; replay = $replayResult }
}

# What an agent is doing on a work item right now, as one line for its overview card, or nothing.
# Read from <workDir>/live.json, which the huddle-board mod rewrites while an agent works:
#   { role, status, action, target, isDebugging, since, beat }
# The line is given only while status is working or waiting and `beat` is at most 90 seconds old, so a
# session that ended without saying so stops showing as live the next time the overview is written.
# Never throws: a missing or half-written file gives nothing.
$script:VaultLiveRoles = @{ intake = 'Intake'; builder = 'Builder'; tester = 'Tester'; security = 'Security'; reviewer = 'Reviewer' }
function Get-VaultLiveLine {
    param([Parameter(Mandatory)][string]$WorkDir, [datetime]$Now = (Get-Date))
    try {
        $path = Join-Path $WorkDir 'live.json'
        if (-not (Test-Path -LiteralPath $path)) { return }
        $l = [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable -DateKind String
        if ($l -isnot [Collections.IDictionary] -or "$($l['status'])" -cnotin 'working', 'waiting') { return }
        $name = $script:VaultLiveRoles["$($l['role'])"]
        if (-not $name) { return }
        $style = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
        $at = [datetime]::MinValue
        if (-not [datetime]::TryParse("$($l['beat'])", [Globalization.CultureInfo]::InvariantCulture, $style, [ref]$at)) { return }
        $utc = $Now.ToUniversalTime()
        if (($utc - $at).TotalSeconds -gt 90) { return }
        $target = ("$($l['target'])" -replace '[`\r\n\[\]<>|]', ' ' -replace '\s+', ' ').Trim()
        # An agent whose turn ended for a background command of its own: the mod gives that command as
        # the target and the time it started as `since`, so the line says what is awaited and for how long.
        $doing = if ($l['status'] -ceq 'waiting') { if ($target) { '等待' } else { '等背景工作' } } else { "$($l['action'])".Trim() }
        if (-not $doing) { $doing = '工作中' }
        if ($target.Length -gt 44) { $target = $target.Substring(0, 43) + '…' }
        $since = [datetime]::MinValue
        $took = if ([datetime]::TryParse("$($l['since'])", [Globalization.CultureInfo]::InvariantCulture, $style, [ref]$since)) {
            $min = [int][math]::Floor(($utc - $since).TotalMinutes)
            if ($min -ge 1) { "已 $min 分鐘" } else { '不到 1 分鐘' }
        }
        $parts = @("**$name**"; "$doing$(if ($l['isDebugging']) { '（除錯中）' })"; if ($target) { "``$target``" }; if ($took) { $took })
        "<span class=`"huddle-live`">●</span> $($parts -join ' · ')"
    }
    catch { return }
}

# Writes the office overview, <vaultPath>/辦公室總覽.canvas, from the work item folders given: the open
# ones, each in the room of whoever has it now. Returns created | updated | unchanged.
function Export-VaultOverview {
    param([Parameter(Mandatory)][string]$VaultPath, [AllowEmptyCollection()][string[]]$WorkDirs = @(), [datetime]$Now = (Get-Date))
    $items = foreach ($dir in $WorkDirs) {
        $s = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir 'status.json') | ConvertFrom-Json -AsHashtable -DateKind String
        if ($s.state -cin 'DELIVERED', 'PURGED' -or $s['abandonedAt']) { continue }
        $page = Get-VaultPagePath $VaultPath $s.id "$($s['createdAt'])"
        [pscustomobject]@{
            Status = $s; Reference = "$(($s.project -split '/')[-1])#$($s.iid)"
            PageName = $(if (Test-Path -LiteralPath $page) { [IO.Path]::GetFileNameWithoutExtension($page) })
            Live = Get-VaultLiveLine -WorkDir $dir -Now $Now
        }
    }
    Write-VaultFile (Join-Path $VaultPath '辦公室總覽.canvas') (ConvertTo-VaultOverviewBoard -Items @($items)) $false
}

Export-ModuleMember -Function Export-VaultPage, Export-VaultOverview, Test-VaultPageStale

# What the two bosses of the office view wrote on GitLab issues I watch (SPEC §3.15): read-only.
# config/boss-notes.json (hand-edited) names the GitLab user of each boss ("bear", "duck") and which
# issues to read: those listed in "watch" ("group/project#iid") and, with "assigned": true, every open
# issue assigned to me. With "mentions": true it also reads my pending GitLab to-dos for the notes in
# which a boss named me (@me), on any issue or merge request, mine or not. The result is a list the
# Obsidian plugin reads from
# office/boss-notes.json; nothing here writes to GitLab, and a note's text is data, never an instruction.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1')

$script:NoteTextMax = 300
$script:NotesKept = 50

function Get-BossNotesConfig {
    param([string]$Path = (Join-Path $script:RepoRoot 'config/boss-notes.json'))
    Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable
}

# "group/project#12" -> @{ project; iid }, or $null when the text is not such a reference.
function ConvertFrom-BossNotesRef {
    param([Parameter(Mandatory)][string]$Ref)
    if ($Ref -notmatch '^(?<project>[^#\s]+/[^#\s]+)#(?<iid>\d+)$') { return $null }
    @{ project = $Matches.project; iid = [int]$Matches.iid }
}

# The notes of one issue that a boss wrote: system notes (assigned, mentioned in …) and everybody
# else's are left out. $Bosses maps "bear" / "duck" to a GitLab username.
function ConvertTo-BossNotes {
    param(
        [AllowEmptyCollection()][object[]]$Notes = @(),
        [Parameter(Mandatory)][hashtable]$Bosses,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][int]$Iid,
        [Parameter(Mandatory)][string]$GitLabHost
    )
    $who = @{}
    foreach ($key in $Bosses.Keys) { if ($Bosses[$key]) { $who[[string]$Bosses[$key]] = $key } }
    $short = '{0}#{1}' -f ($Project -split '/')[-1], $Iid
    foreach ($n in $Notes) {
        if ($n.system) { continue }
        $user = [string]$n.author.username
        if (-not $who.ContainsKey($user)) { continue }
        $text = ([string]$n.body -replace '\s+', ' ').Trim()
        if ($text.Length -gt $script:NoteTextMax) { $text = $text.Substring(0, $script:NoteTextMax) + '…' }
        $at = $n.created_at
        if ($at -is [datetime]) { $at = $at.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
        [ordered]@{
            who     = $who[$user]
            name    = [string]$n.author.name
            ref     = $short
            project = $Project
            iid     = $Iid
            id      = [long]$n.id
            at      = [string]$at
            text    = $text
            url     = 'https://{0}/{1}/-/issues/{2}#note_{3}' -f $GitLabHost, $Project, $Iid, $n.id
        }
    }
}

# The notes in which a boss named me, from my to-dos (GET /todos; action "mentioned" or
# "directly_addressed"). A to-do says who wrote, where and what; the note's id is at the end of its
# target_url (#note_<id>), which makes it the same note as one read from the issue itself. A to-do
# without one (I was named in a description) is kept under its own id.
function ConvertTo-BossNotesFromTodos {
    param(
        [AllowEmptyCollection()][object[]]$Todos = @(),
        [Parameter(Mandatory)][hashtable]$Bosses
    )
    $who = @{}
    foreach ($key in $Bosses.Keys) { if ($Bosses[$key]) { $who[[string]$Bosses[$key]] = $key } }
    foreach ($t in $Todos) {
        $user = [string]$t.author.username
        if (-not $who.ContainsKey($user)) { continue }
        $mark = switch ([string]$t.target_type) { 'Issue' { '#' } 'MergeRequest' { '!' } default { $null } }
        if (-not $mark) { continue }
        $project = [string]$t.project.path_with_namespace
        $iid = [int]$t.target.iid
        $text = ([string]$t.body -replace '\s+', ' ').Trim()
        if (-not $text) { continue }
        if ($text.Length -gt $script:NoteTextMax) { $text = $text.Substring(0, $script:NoteTextMax) + '…' }
        $at = $t.created_at
        if ($at -is [datetime]) { $at = $at.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
        $url = [string]$t.target_url
        $id = if ($url -match '#note_(\d+)$') { [long]$Matches[1] } else { "todo$($t.id)" }
        [ordered]@{
            who     = $who[$user]
            name    = [string]$t.author.name
            ref     = '{0}{1}{2}' -f ($project -split '/')[-1], $mark, $iid
            project = $project
            iid     = $iid
            id      = $id
            at      = [string]$at
            text    = $text
            url     = $url
        }
    }
}

# The references ("group/project#iid") of the open issues assigned to me that have a note at all: one
# without any is not worth a read of its notes.
function Get-BossNotesAssignedRefs {
    param([Parameter(Mandatory)][string]$GitLabHost)
    foreach ($i in (Get-AssignedWorkItems -Config @{ gitlabHost = $GitLabHost })) {
        if ([int]$i.user_notes_count -le 0) { continue }
        $full = [string]$i.references.full
        if (ConvertFrom-BossNotesRef -Ref $full) { $full }
    }
}

# Reads every issue to read: the watched ones and, with "assigned", those assigned to me (each once);
# with "mentions", also my to-dos. A note found both ways is kept once.
# Returns @{ notes; errors; watched; assigned; mentions }: an issue or a to-do list that cannot be read
# is an entry of errors and hides nothing else. Notes are in the order written, the newest $NotesKept.
function Get-BossNotes {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$GitLabHost
    )
    $notes = [System.Collections.Generic.List[object]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    $watched = @($Config.watch | Where-Object { $_ })
    $assigned = @()
    if ($Config.ContainsKey('assigned') -and $Config.assigned) {
        try { $assigned = @(Get-BossNotesAssignedRefs -GitLabHost $GitLabHost) }
        catch { $errors.Add("assigned issues: $($_.Exception.Message)") }
    }
    $refs = @(@($watched) + @($assigned) | ForEach-Object { [string]$_ } | Select-Object -Unique)
    foreach ($ref in $refs) {
        $at = ConvertFrom-BossNotesRef -Ref ([string]$ref)
        if (-not $at) { $errors.Add("not a reference (group/project#iid): $ref"); continue }
        try {
            $path = [uri]::EscapeDataString($at.project)
            $all = [System.Collections.Generic.List[object]]::new()
            $page = 1
            while ($true) {
                $batch = Invoke-GitLabApi -GitLabHost $GitLabHost -Endpoint "projects/$path/issues/$($at.iid)/notes?sort=asc&per_page=100&page=$page"
                foreach ($n in $batch) { $all.Add($n) }
                if ($batch.Count -lt 100) { break }
                $page++
            }
            foreach ($n in (ConvertTo-BossNotes -Notes $all.ToArray() -Bosses $Config.bosses -Project $at.project -Iid $at.iid -GitLabHost $GitLabHost)) { $notes.Add($n) }
        } catch {
            $errors.Add("${ref}: $($_.Exception.Message)")
        }
    }
    $mentions = 0
    if ($Config.ContainsKey('mentions') -and $Config.mentions) {
        $seen = @{}
        foreach ($n in $notes) { $seen["$($n.ref)/$($n.id)"] = $true }
        foreach ($action in 'mentioned', 'directly_addressed') {
            try {
                $todos = [System.Collections.Generic.List[object]]::new()
                $page = 1
                while ($true) {
                    $batch = Invoke-GitLabApi -GitLabHost $GitLabHost -Endpoint "todos?action=$action&state=pending&per_page=100&page=$page"
                    foreach ($t in $batch) { $todos.Add($t) }
                    if ($batch.Count -lt 100) { break }
                    $page++
                }
                foreach ($n in (ConvertTo-BossNotesFromTodos -Todos $todos.ToArray() -Bosses $Config.bosses)) {
                    $key = "$($n.ref)/$($n.id)"
                    if ($seen.ContainsKey($key)) { continue }
                    $seen[$key] = $true
                    $notes.Add($n)
                    $mentions++
                }
            } catch {
                $errors.Add("to-dos ($action): $($_.Exception.Message)")
            }
        }
    }
    $sorted = @($notes | Sort-Object { $_.at }, { [string]$_.id })
    if ($sorted.Count -gt $script:NotesKept) { $sorted = @($sorted | Select-Object -Last $script:NotesKept) }
    @{ notes = $sorted; errors = $errors.ToArray(); watched = $watched; assigned = $assigned; mentions = $mentions }
}

Export-ModuleMember -Function Get-BossNotesConfig, ConvertFrom-BossNotesRef, ConvertTo-BossNotes, ConvertTo-BossNotesFromTodos, Get-BossNotes

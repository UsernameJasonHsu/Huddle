# The council's scout (SPEC §3.15, /huddle-scout): which work items assigned to me the office has not
# taken and the council has not discussed yet, and the note the council leaves on one.
# Reads office/assigned.json (written by notify-new.ps1) and office/work/; writes only
# office/council/<id>.json. No GitLab, no state change: a note is advice, never a decision.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Office.psm1')

$script:Verdicts = 'take', 'ask', 'skip'
$script:Modes = 'teammates', 'subagents'
$script:Lists = 'scope', 'acceptance', 'questions', 'risks'
$script:MaxListItems = 8
$script:MaxLine = 300
$script:StaleMinutes = 30

function Get-CouncilNotePath([string]$OfficeRoot, [string]$Id) { Join-Path $OfficeRoot 'council' "$Id.json" }

function ConvertTo-CouncilInstant($Value) {
    if ($Value -is [datetime]) { return [DateTimeOffset]$Value }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { return $parsed }
    $null
}

# office/assigned.json as { fetchedAt, items: [{ reference, project, iid, id, title, webUrl, updatedAt }] },
# or $null without the file. Entries without a `group/project#iid` reference are left out.
function Read-CouncilAssigned {
    param([Parameter(Mandatory)][string]$OfficeRoot)
    $path = Join-Path $OfficeRoot 'assigned.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $doc = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String
    $items = foreach ($i in @($doc['items'])) {
        if ($i -isnot [Collections.IDictionary] -or "$($i['reference'])" -notmatch '^(?<p>[^#\s]+/[^#\s]+)#(?<iid>\d+)$') { continue }
        $project = $Matches.p; $iid = [int]$Matches.iid
        try { $id = Get-OfficeWorkItemId -ProjectPath $project -Iid $iid } catch { continue }
        [pscustomobject]@{
            reference = "$project#$iid"; project = $project; iid = $iid; id = $id
            title = "$($i['title'])"; webUrl = "$($i['webUrl'])"; updatedAt = "$($i['updatedAt'])"
        }
    }
    [pscustomobject]@{ fetchedAt = "$($doc['fetchedAt'])"; items = @($items) }
}

# Whether the office has the work item: registered, not abandoned and not purged (the plugin's rule).
function Test-CouncilTaken([string]$OfficeRoot, [string]$Id) {
    if (-not (Test-Path -LiteralPath (Join-Path $OfficeRoot 'work' $Id 'status.json'))) { return $false }
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    -not $s['abandonedAt'] -and $s.state -cne 'PURGED'
}

function Read-CouncilNote([string]$OfficeRoot, [string]$Id) {
    $path = Get-CouncilNotePath $OfficeRoot $Id
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String } catch { $null }
}

# What the council said about one work item, for the autopilot gate (SPEC §3.14): $null without a note,
# otherwise { verdict, at, current }. `current`: office/assigned.json lists the item and its issue has
# not changed since the note; an item the list no longer has is never current.
function Get-CouncilVerdict {
    param([Parameter(Mandatory)][string]$OfficeRoot, [Parameter(Mandatory)][string]$ProjectPath, [Parameter(Mandatory)][int]$Iid)
    $id = Get-OfficeWorkItemId -ProjectPath $ProjectPath -Iid $Iid
    $note = Read-CouncilNote $OfficeRoot $id
    if (-not $note -or "$($note['verdict'])" -cnotin $script:Verdicts) { return $null }
    $assigned = Read-CouncilAssigned -OfficeRoot $OfficeRoot
    $item = if ($assigned) { $assigned.items | Where-Object { $_.id -ceq $id } | Select-Object -First 1 }
    $current = $false
    if ($item) {
        $seen = ConvertTo-CouncilInstant $note['issueUpdatedAt']
        $updated = ConvertTo-CouncilInstant $item.updatedAt
        $current = -not $updated -or ($seen -and $seen -ge $updated)
    }
    [pscustomobject]@{ verdict = "$($note['verdict'])"; at = "$($note['at'])"; current = [bool]$current }
}

# Build slots of both lanes: { work: { active, limit, free }, personal: { ... } }.
function Get-CouncilLineLoad {
    param([Parameter(Mandatory)][string]$OfficeRoot, [Parameter(Mandatory)][hashtable]$Config)
    $out = [ordered]@{}
    foreach ($lane in 'work', 'personal') {
        $active = @(Get-OfficeActiveBuilds -OfficeRoot $OfficeRoot -Config $Config -Lane $lane).Count
        $limit = (Get-OfficeLaneLimit -Config $Config -Lane $lane).Limit
        $out[$lane] = [ordered]@{ active = $active; limit = $limit; free = [Math]::Max(0, $limit - $active) }
    }
    $out
}

# What the scout does next. `waiting`: every assigned item the office has not taken, with
# `discussed` (a note exists and the issue has not changed since) and the note's verdict;
# `next`: the first -Max of them that still need a discussion, each with the lane, whether that lane
# has a free build slot (`lineFree`) and where the code can be read (`repoPath`, $null when the
# project has no local clone yet). `stale`: the list is older than 30 minutes, or there is none.
function Get-CouncilNext {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [int]$Max = 1,
        [datetime]$Now = (Get-Date)
    )
    $assigned = Read-CouncilAssigned -OfficeRoot $OfficeRoot
    $load = Get-CouncilLineLoad -OfficeRoot $OfficeRoot -Config $Config
    if (-not $assigned) {
        return [pscustomobject]@{ fetchedAt = $null; stale = $true; line = $load; waiting = @(); next = @() }
    }
    $fetched = ConvertTo-CouncilInstant $assigned.fetchedAt
    $stale = -not $fetched -or ([DateTimeOffset]$Now - $fetched).TotalMinutes -gt $script:StaleMinutes
    $waiting = foreach ($i in $assigned.items) {
        if (Test-CouncilTaken $OfficeRoot $i.id) { continue }
        $note = Read-CouncilNote $OfficeRoot $i.id
        $seen = if ($note) { ConvertTo-CouncilInstant $note['issueUpdatedAt'] }
        $updated = ConvertTo-CouncilInstant $i.updatedAt
        $discussed = [bool]$note -and (-not $updated -or ($seen -and $seen -ge $updated))
        $lane = Get-OfficeProjectLane -Config $Config -ProjectPath $i.project
        $project = Resolve-OfficeProject -Config $Config -ProjectPath $i.project
        [pscustomobject]@{
            ref = $i.reference; id = $i.id; title = $i.title; webUrl = $i.webUrl; updatedAt = $i.updatedAt
            discussed = $discussed; verdict = if ($discussed) { "$($note['verdict'])" } else { $null }
            lane = $lane; lineFree = $load[$lane].free -gt 0
            repoPath = if (Test-Path -LiteralPath $project.RepoPath) { $project.RepoPath } else { $null }
        }
    }
    $waiting = @($waiting)
    $next = if ($stale) { @() } else { @($waiting | Where-Object { -not $_.discussed } | Select-Object -First ([Math]::Max(0, $Max))) }
    [pscustomobject]@{ fetchedAt = $assigned.fetchedAt; stale = $stale; line = $load; waiting = $waiting; next = $next }
}

function ConvertTo-CouncilLine([string]$Text) {
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -gt $script:MaxLine) { $t.Substring(0, $script:MaxLine) + '…' } else { $t }
}

# Saves the council's note on one waiting work item as office/council/<id>.json and returns it.
# $Report: verdict (take | ask | skip), summary, mode (teammates | subagents), members (role names),
# and the optional lists scope, acceptance, questions, risks. Throws on anything else: an unknown
# key, an item that is not waiting (not assigned, or already taken), a verdict `ask` without a
# question. Title, link and the issue's updatedAt come from office/assigned.json, never the report;
# `route` is worked out here from the build slots: `line`, or `line-full` when the lane has none free.
function Save-CouncilNote {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Ref,
        [Parameter(Mandatory)][Collections.IDictionary]$Report,
        [datetime]$Now = (Get-Date)
    )
    $assigned = Read-CouncilAssigned -OfficeRoot $OfficeRoot
    $item = if ($assigned) { $assigned.items | Where-Object { $_.reference -ceq $Ref.Trim() } | Select-Object -First 1 }
    if (-not $item) { throw "'$Ref' is not in office/assigned.json: the council notes only work items assigned to me." }
    if (Test-CouncilTaken $OfficeRoot $item.id) { throw "'$Ref' is already a work item of the office; the council's scout notes only items not taken yet." }

    $known = @('verdict', 'summary', 'mode', 'members') + $script:Lists
    $extra = @($Report.Keys | Where-Object { $_ -cnotin $known })
    if ($extra.Count) { throw "Unknown report key(s): $($extra -join ', ')." }
    $verdict = "$($Report['verdict'])"
    if ($verdict -cnotin $script:Verdicts) { throw "verdict must be one of: $($script:Verdicts -join ', ') (got '$verdict')." }
    $mode = "$($Report['mode'])"
    if ($mode -cnotin $script:Modes) { throw "mode must be one of: $($script:Modes -join ', ') (got '$mode')." }
    $summary = ConvertTo-CouncilLine "$($Report['summary'])"
    if (-not $summary) { throw 'summary is empty.' }
    $members = @(@($Report['members']) | Where-Object { $_ -is [string] -and $_ -match '^[a-z][a-z0-9-]{0,39}$' })
    if (-not $members.Count) { throw 'members must list the role names that took part (e.g. team-architect).' }

    $note = [ordered]@{
        ref = $item.reference; id = $item.id; title = $item.title; webUrl = $item.webUrl
        at = Format-CouncilTime $Now; issueUpdatedAt = $item.updatedAt
        verdict = $verdict; summary = $summary
    }
    foreach ($name in $script:Lists) {
        $value = if ($Report.Contains($name)) { $Report[$name] } else { @() }
        if ($null -ne $value -and $value -isnot [string] -and $value -isnot [Collections.IEnumerable]) { throw "$name must be a list of lines." }
        $lines = @(@($value) | Where-Object { $_ -is [string] } | ForEach-Object { ConvertTo-CouncilLine $_ } | Where-Object { $_ })
        if ($lines.Count -gt $script:MaxListItems) { throw "$name has $($lines.Count) lines; at most $($script:MaxListItems)." }
        $note[$name] = $lines
    }
    if ($verdict -ceq 'ask' -and -not @($note['questions']).Count) { throw "verdict 'ask' needs at least one line in questions." }

    $lane = Get-OfficeProjectLane -Config $Config -ProjectPath $item.project
    $load = (Get-CouncilLineLoad -OfficeRoot $OfficeRoot -Config $Config)[$lane]
    $note['route'] = if ($load.free -gt 0) { 'line' } else { 'line-full' }
    $note['line'] = [ordered]@{ lane = $lane; active = $load.active; limit = $load.limit }
    $note['mode'] = $mode
    $note['members'] = $members

    $path = Get-CouncilNotePath $OfficeRoot $item.id
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $note -Depth 5), [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force
    [pscustomobject]@{ path = $path; note = $note }
}

function Format-CouncilTime([datetime]$Now) { $Now.ToString('yyyy-MM-ddTHH:mm:sszzz') }

Export-ModuleMember -Function Read-CouncilAssigned, Get-CouncilLineLoad, Get-CouncilNext, Save-CouncilNote, Get-CouncilVerdict

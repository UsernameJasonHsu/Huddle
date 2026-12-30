Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = Split-Path -Parent $PSScriptRoot
$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)

Import-Module (Join-Path $PSScriptRoot 'Vault.psm1')

# --- State machine (SPEC §3.3) ------------------------------------------------------------------

$script:States = @(
    'NEW', 'BRIEFED', 'PLANNED', 'BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW',
    'READY', 'DELIVERED', 'PURGED', 'PARKED', 'BLOCKED'
)
$script:LoopStates = @('BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW')
$script:HoldStates = @('PARKED', 'BLOCKED')
# States that can no longer be paused or blocked.
$script:FinalStates = @('DELIVERED', 'PURGED')

function Assert-OfficeState([string]$State) {
    if ($State -cnotin $script:States) {
        throw "Unknown work item state '$State'. Valid states: $($script:States -join ', ')."
    }
}

# Pure check of one transition. Gate transitions need the id of the decision that approved them:
# PLANNED -> BUILDING (G1), reaching READY from anywhere but REVIEW (G2), and BUILDING -> BRIEFED
# (a G2 `base-moved` ruling to re-plan, before any worktree exists), and READY -> BUILDING (a G2
# `rework` ruling: I send the reviewed build back before delivery).
# PARKED / BLOCKED can only go back to the state recorded when they were entered (-ResumeTo).
function Test-OfficeTransition {
    param(
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To,
        [Nullable[int]]$DecisionId,
        [string]$ResumeTo
    )
    Assert-OfficeState $From
    Assert-OfficeState $To
    if ($From -ceq $To) { return $false }
    $hasDecision = $null -ne $DecisionId

    if ($From -cin $script:HoldStates) {
        return ([bool]$ResumeTo) -and ($To -ceq $ResumeTo)
    }
    if ($To -cin $script:HoldStates) {
        return $From -cnotin $script:FinalStates
    }

    if ($From -cin $script:LoopStates -and $To -cin $script:LoopStates) { return $true }
    if ($From -ceq 'BUILDING' -and $To -ceq 'BRIEFED') { return $hasDecision }

    switch ($From) {
        'NEW'       { return $To -ceq 'BRIEFED' }
        'BRIEFED'   { return $To -ceq 'PLANNED' }
        'PLANNED'   { return ($To -ceq 'BUILDING') -and $hasDecision }
        'READY'     { return ($To -ceq 'DELIVERED') -or ($To -ceq 'BUILDING' -and $hasDecision) }
        'DELIVERED' { return $To -ceq 'PURGED' }
    }
    if ($From -cin $script:LoopStates -and $To -ceq 'READY') {
        return ($From -ceq 'REVIEW') -or $hasDecision
    }
    return $false
}

# --- Config -------------------------------------------------------------------------------------

# `personalProjects` (which projects are my own, not assigned work) is not an office.json key: it is
# read from work-items.json next to the office config, the one place that list is kept, so the brief
# and the build slots agree. No such file or key means no personal lane.
function Get-OfficeConfig {
    param(
        [string]$Path = (Join-Path $script:RepoRoot 'config/office.json'),
        [string]$WorkItemsPath = (Join-Path (Split-Path -Parent $Path) 'work-items.json')
    )
    $c = Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable

    $c['personalProjects'] = @()
    if (Test-Path -LiteralPath $WorkItemsPath) {
        $w = Get-Content -Raw -Encoding utf8 -LiteralPath $WorkItemsPath | ConvertFrom-Json -AsHashtable
        if ($w.ContainsKey('personalProjects')) { $c['personalProjects'] = @($w['personalProjects'] | Where-Object { $_ }) }
    }
    if ($c.ContainsKey('maxActivePersonalBuilds') -and
        ($c['maxActivePersonalBuilds'] -isnot [long] -and $c['maxActivePersonalBuilds'] -isnot [int] -or $c['maxActivePersonalBuilds'] -lt 1)) {
        throw "office config: maxActivePersonalBuilds must be a positive integer (got '$($c['maxActivePersonalBuilds'])')."
    }
    # SPEC §3.13: optional. Only the type is checked here; whether the file is there is checked where
    # an agent is about to read it (Get-OfficeReviewBaseline), so a moved file does not break the brief.
    if ($c.ContainsKey('reviewBaselinePath') -and
        ($c['reviewBaselinePath'] -isnot [string] -or [string]::IsNullOrWhiteSpace($c['reviewBaselinePath']))) {
        throw "office config: reviewBaselinePath must be a non-empty string (got '$($c['reviewBaselinePath'])'). Remove the key to turn the review baseline off."
    }
    # SPEC §3.15: optional, same idea. Whether the folder is there is checked on export (Get-OfficeVaultPath).
    if ($c.ContainsKey('vaultPath') -and
        ($c['vaultPath'] -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($c['vaultPath']))) {
        throw "office config: vaultPath must be an absolute path (got '$($c['vaultPath'])'). Remove the key to turn the vault export off."
    }

    foreach ($key in 'workspaceRoot', 'unknownProject', 'maxAutoRounds', 'maxActiveBuilds', 'retentionDays', 'projects') {
        if (-not $c.ContainsKey($key)) { throw "office config '$Path' is missing required key '$key'." }
    }
    if ($c.unknownProject -cne 'auto-clone') {
        throw "office config: unknownProject must be 'auto-clone' (got '$($c.unknownProject)')."
    }
    foreach ($key in 'maxAutoRounds', 'maxActiveBuilds', 'retentionDays') {
        if ($c[$key] -isnot [long] -and $c[$key] -isnot [int] -or $c[$key] -lt 1) {
            throw "office config: $key must be a positive integer (got '$($c[$key])')."
        }
    }
    foreach ($p in @($c.projects)) {
        foreach ($key in 'match', 'repoPath', 'baseBranch', 'commands') {
            if (-not $p.ContainsKey($key)) { throw "office config: a project entry is missing '$key'." }
        }
        $cmds = $p['commands']
        if ($cmds -is [Collections.IDictionary]) {
            try {
                if ($cmds.Contains('test')) { $null = ConvertTo-OfficeTestParts $cmds['test'] }
                if ($cmds.Contains('testFast')) { $null = Assert-OfficeOneLineCommand $cmds['testFast'] 'commands.testFast' -AllowNull }
                if ($cmds.Contains('preview')) { $null = ConvertTo-OfficePreview $cmds['preview'] }
                if ($cmds.Contains('testIgnore')) { $null = ConvertTo-OfficeTestIgnore $cmds['testIgnore'] }
            }
            catch { throw "office config: project '$($p['match'])': $($_.Exception.Message)" }
        }
    }
    $c
}

# The review baseline (SPEC §3.13): a list of rules the Builder answers in plan.md and that Security
# and the Reviewer cite by id. Returns $null when `reviewBaselinePath` is not configured, otherwise
# { path }. A configured path whose file is missing throws: the agents would otherwise work without
# the list and nothing would say so.
function Get-OfficeReviewBaseline {
    param([Parameter(Mandatory)][hashtable]$Config)
    if (-not $Config.ContainsKey('reviewBaselinePath')) { return $null }
    $path = [string]$Config['reviewBaselinePath']
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "office config: reviewBaselinePath '$path' does not exist. Fix the path, or remove the key to turn the review baseline off."
    }
    [ordered]@{ path = (Resolve-Path -LiteralPath $path).Path }
}

# --- Obsidian vault (SPEC §3.15) -----------------------------------------------------------------

# The vault folder, or $null when `vaultPath` is not configured. A configured folder that is missing
# throws instead of being created: a moved vault must not be replaced by an empty one without a word.
function Get-OfficeVaultPath {
    param([Parameter(Mandatory)][hashtable]$Config)
    if (-not $Config.ContainsKey('vaultPath')) { return $null }
    $path = [string]$Config['vaultPath']
    if (-not (Test-Path -LiteralPath $path -PathType Container)) {
        throw "office config: vaultPath '$path' does not exist. Fix the path or create the folder, or remove the key to turn the vault export off."
    }
    (Resolve-Path -LiteralPath $path).ProviderPath
}

# Writes one work item's page and replay page into the vault (Export-VaultPage). $null when no vault is
# configured; throws when the export fails.
function Export-OfficeWorkItem {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$Id,
        [switch]$DryRun
    )
    $vault = Get-OfficeVaultPath -Config $Config
    if (-not $vault) { return $null }
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $workDir = Join-Path $OfficeRoot 'work' $s.id
    $planned = @(Get-OfficePlannedPaths $workDir | Where-Object Source -CEQ 'plan' | ForEach-Object Pattern)
    Export-VaultPage -WorkDir $workDir -VaultPath $vault -PlannedPaths $planned -DryRun:$DryRun `
        -RepoPath (Resolve-OfficeProject -Config $Config -ProjectPath $s.project).RepoPath
}

# Writes the office overview board of the vault.
function Export-OfficeOverview {
    param([Parameter(Mandatory)][string]$OfficeRoot, [Parameter(Mandatory)][string]$VaultPath)
    $dirs = @(Get-ChildItem -LiteralPath (Join-Path $OfficeRoot 'work') -Directory | ForEach-Object FullName | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'status.json') })
    $null = Export-VaultOverview -VaultPath $VaultPath -WorkDirs $dirs
}

# Brings the vault up to date: exports every work item past NEW whose files changed since its page was
# written. The scripts that change a work item call this last, after the thread entries are in, so the
# pages follow the stages. Returns nothing and never throws, because their JSON is what the caller reads:
# failures go to office/vault-error.txt, which the office brief shows and the next clean pass removes.
# The config is the one next to the office folder, so an office somewhere else (a test) never writes
# into my vault.
function Sync-OfficeVault {
    param([Parameter(Mandatory)][string]$OfficeRoot)
    $errorPath = Join-Path $OfficeRoot 'vault-error.txt'
    $errors = [Collections.Generic.List[string]]::new()
    try {
        $configPath = [IO.Path]::Combine((Split-Path -Parent $OfficeRoot), 'config', 'office.json')
        $workRoot = Join-Path $OfficeRoot 'work'
        if (-not (Test-Path -LiteralPath $configPath) -or -not (Test-Path -LiteralPath $workRoot)) { return }
        $config = Get-OfficeConfig -Path $configPath
        $vault = Get-OfficeVaultPath -Config $config
        if ($vault) {
            foreach ($dir in Get-ChildItem -LiteralPath $workRoot -Directory) {
                if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'status.json'))) { continue }
                try {
                    if ((Test-VaultPageStale -WorkDir $dir.FullName -VaultPath $vault) -and
                        (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $dir.Name).state -cne 'NEW') {
                        $null = Export-OfficeWorkItem -OfficeRoot $OfficeRoot -Config $config -Id $dir.Name
                    }
                }
                catch { $errors.Add("$($dir.Name): $($_.Exception.Message)") }
            }
            try { Export-OfficeOverview -OfficeRoot $OfficeRoot -VaultPath $vault }
            catch { $errors.Add("overview: $($_.Exception.Message)") }
        }
    }
    catch { $errors.Add($_.Exception.Message) }
    try {
        if ($errors.Count) { [IO.File]::WriteAllText($errorPath, ($errors -join "`n"), $script:Utf8NoBom) }
        elseif (Test-Path -LiteralPath $errorPath) { Remove-Item -LiteralPath $errorPath -Force }
    }
    catch { }
}

# The export right after a delivery. Never throws: the MR is open and recorded, and the retention pass
# exports again before it deletes anything. Returns the export result, { result: failed, error }, or $null.
function Export-OfficeDelivered {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$ConfigPath
    )
    try {
        $config = Get-OfficeConfig -Path $ConfigPath
        $result = Export-OfficeWorkItem -OfficeRoot $OfficeRoot -Config $config -Id $Id
        if ($result) { Export-OfficeOverview -OfficeRoot $OfficeRoot -VaultPath (Get-OfficeVaultPath -Config $config) }
        $result
    }
    catch { [ordered]@{ result = 'failed'; error = $_.Exception.Message } }
}

# --- Test commands (SPEC §3.12) -----------------------------------------------------------------

# Cache key of a test run (SPEC §3.12): the commands as configured (placeholders not yet replaced, so
# the per-run JUnit folder does not change it), the tier ('fast', 'full' or 'baseline') and the base commit.
function Get-OfficeTestCommandHash {
    param(
        [Parameter(Mandatory)][object[]]$Parts,
        [Parameter(Mandatory)][string]$Tier,
        [string]$Base,
        # commands.testIgnore, for a run that selects parts by it; left out of the key when empty, so
        # the hash of a project without it is what it was.
        [string[]]$Ignore
    )
    $key = [ordered]@{ tier = $Tier; base = $Base; parts = @($Parts | ForEach-Object { [ordered]@{ name = $_.name; run = $_.run; paths = @($_.paths); junit = $_.junit } }) }
    if (@($Ignore).Count) { $key.ignore = @($Ignore) }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($key | ConvertTo-Json -Depth 6 -Compress))
    ([Security.Cryptography.SHA256]::HashData($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
}

# Where the baseline of a project's base commit lives (SPEC §3.12, T25): the record is
# <workspaceRoot>\baselines\<project-slug>-<base8>.json; the detached worktree it runs in has the same
# name without .json and exists only while the baseline runs. Shared by every work item on that base.
function Get-OfficeBaselinePath {
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$ProjectPath, [Parameter(Mandatory)][string]$Base)
    $null = Split-ProjectPath $ProjectPath
    if ($Base -cnotmatch '^[0-9a-f]{40}$') { throw "Base commit '$Base' is not a full sha." }
    $slug = ($ProjectPath.ToLowerInvariant() -replace '[^a-z0-9._-]+', '-').Trim('-')
    [IO.Path]::Combine((Get-WorkspaceRoot $Config), 'baselines', "$slug-$($Base.Substring(0, 8))")
}

# The saved baseline for a project's base commit, when it was made with the project's current
# commands.test (an older command's baseline does not count). $null when there is none.
function Get-OfficeBaselineRecord {
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$ProjectPath, [AllowNull()][string]$Base)
    if (-not $Base) { return $null }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    if (-not $p.Registered -or $p.Project.commands -isnot [Collections.IDictionary]) { return $null }
    $parts = @(ConvertTo-OfficeTestParts $p.Project.commands['test'])
    if (-not $parts.Count) { return $null }
    $path = "$(Get-OfficeBaselinePath -Config $Config -ProjectPath $ProjectPath -Base $Base).json"
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { $r = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String }
    catch { return $null }
    if ($r['commandHash'] -cne (Get-OfficeTestCommandHash -Parts $parts -Tier 'baseline' -Base $Base)) { return $null }
    $r.recordPath = $path
    $r
}

# The run-tests.ps1 records already saved for a HEAD (office/work/<id>/test-runs/<head8>-<tier>.json),
# as { tier, status, head, parts: [ { name, status } ], recordPath }. Nothing for a null HEAD or no folder.
function Get-OfficeTestRunRecords {
    param([Parameter(Mandatory)][string]$WorkDir, [AllowNull()][string]$Head)
    if (-not $Head -or $Head.Length -lt 8) { return }
    $dir = Join-Path $WorkDir 'test-runs'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    foreach ($tier in 'fast', 'full') {
        $path = Join-Path $dir "$($Head.Substring(0, 8))-$tier.json"
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try { $r = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String }
        catch { continue }
        if ($r['head'] -cne $Head) { continue }
        [ordered]@{
            tier       = $tier
            status     = $r['status']
            head       = $r['head']
            parts      = @(@($r['parts']) | ForEach-Object { [ordered]@{ name = $_['name']; status = $_['status'] } })
            recordPath = $path
        }
    }
}

function Assert-OfficeOneLineCommand {
    param([AllowNull()]$Value, [string]$What, [switch]$AllowNull)
    if ($null -eq $Value) {
        if ($AllowNull) { return $null }
        throw "$What must be a one-line command."
    }
    if ($Value -isnot [string] -or -not $Value.Trim() -or $Value -match '[\r\n]') { throw "$What must be a one-line command." }
    $Value
}

# commands.preview (optional): how to start a preview of a READY build for my manual check, e.g. the
# frontend dev server from the worktree on its own port. { start, stop, url }: start and stop are
# one-line shell commands run from the worktree (placeholders {worktree} and {id}); start must return
# (e.g. `docker run -d`); url is where I open it. null gives $null. Throws on anything else.
function ConvertTo-OfficePreview {
    param([AllowNull()]$Preview)
    if ($null -eq $Preview) { return $null }
    if ($Preview -isnot [Collections.IDictionary]) { throw 'commands.preview must be an object with start, stop and url.' }
    foreach ($k in $Preview.Keys) { if ($k -cnotin 'start', 'stop', 'url') { throw "commands.preview: unknown key '$k'." } }
    $start = Assert-OfficeOneLineCommand $Preview['start'] 'commands.preview.start'
    $stop = Assert-OfficeOneLineCommand $Preview['stop'] 'commands.preview.stop'
    $url = $Preview['url']
    if ($url -isnot [string] -or $url -notmatch '^https?://[^\s]+$') { throw 'commands.preview.url must be an http(s) URL.' }
    [ordered]@{ start = $start; stop = $stop; url = $url }
}

# commands.testIgnore (optional): git pathspec globs of files whose change needs no test run, e.g.
# docs/**. A full run leaves them out when it picks the parts to run (Select-OfficeTestParts, SPEC
# §3.12). A pattern that matches every file is refused: it would turn the tests off. null gives an
# empty list. Throws on anything else.
function ConvertTo-OfficeTestIgnore {
    param([AllowNull()]$Ignore)
    if ($null -eq $Ignore) { return }
    if ($Ignore -is [string] -or $Ignore -is [Collections.IDictionary]) { throw 'commands.testIgnore must be a list of path patterns.' }
    $seen = @{}
    foreach ($pat in @($Ignore)) {
        if ($pat -isnot [string] -or -not $pat.Trim() -or $pat -match '[\r\n,]' -or $pat.StartsWith('/') -or $pat -match '(^|/)\.\.(/|$)') {
            throw "commands.testIgnore has an invalid path pattern '$pat'."
        }
        $p = $pat.Trim()
        if ($p -cmatch '^\*\*(/\*\*?)?$') { throw "commands.testIgnore: '$p' matches every file and would skip every test." }
        if ($seen.ContainsKey($p)) { continue }
        $seen[$p] = $true
        $p
    }
}

# commands.test as a list of parts. A string is one part named 'all' with no paths and no junit (the
# old form, unchanged). A list holds { name, run, paths?, junit? }:
#   name   lower-case letters, digits, '-' or '_'; unique
#   run    one-line shell command, run from the worktree; may use {base} and {junitDir}
#   paths  git pathspec globs relative to the repo root (used by T24 to skip untouched parts)
#   junit  file name under {junitDir} the command writes JUnit XML to; unique
# null gives an empty list. Throws on anything else.
function ConvertTo-OfficeTestParts {
    param([AllowNull()]$Test)
    if ($null -eq $Test) { return }
    if ($Test -is [string]) {
        $run = Assert-OfficeOneLineCommand $Test 'commands.test'
        return [ordered]@{ name = 'all'; run = $run; paths = @(); junit = $null }
    }
    $items = @($Test)
    if ($items.Count -eq 0) { throw 'commands.test: the part list is empty.' }
    $names = @{}; $junits = @{}
    $parts = foreach ($it in $items) {
        if ($it -isnot [Collections.IDictionary]) { throw 'commands.test: each part must be an object with name and run.' }
        foreach ($k in $it.Keys) { if ($k -cnotin 'name', 'run', 'paths', 'junit') { throw "commands.test: unknown part key '$k'." } }
        $name = $it['name']
        if ($name -isnot [string] -or $name -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
            throw "commands.test: part name '$name' must be lower-case letters, digits, '-' or '_'."
        }
        if ($names.ContainsKey($name)) { throw "commands.test: duplicate part name '$name'." }
        $names[$name] = $true
        $run = Assert-OfficeOneLineCommand $it['run'] "commands.test part '$name'"
        $paths = @()
        if ($it.Contains('paths') -and $null -ne $it['paths']) {
            $paths = @($it['paths'])
            foreach ($pat in $paths) {
                if ($pat -isnot [string] -or -not $pat.Trim() -or $pat -match '[\r\n]' -or $pat.StartsWith('/') -or $pat -match '(^|/)\.\.(/|$)') {
                    throw "commands.test: part '$name' has an invalid path pattern '$pat'."
                }
            }
        }
        $junit = $null
        if ($it.Contains('junit') -and $null -ne $it['junit']) {
            $junit = $it['junit']
            if ($junit -isnot [string] -or $junit -cnotmatch '^[A-Za-z0-9_.-]+\.xml$') {
                throw "commands.test: part '$name' junit must be a file name ending in .xml."
            }
            if ($junits.ContainsKey($junit)) { throw "commands.test: two parts write the same junit file '$junit'." }
            $junits[$junit] = $true
        }
        [ordered]@{ name = $name; run = $run; paths = $paths; junit = $junit }
    }
    $parts
}

# --- Work item storage --------------------------------------------------------------------------

# Folder name for a work item: '<project-slug>-<iid>', e.g. acme/SupportDesk #348 -> acme-supportdesk-348.
function Get-OfficeWorkItemId {
    param(
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][int]$Iid
    )
    $slug = ($ProjectPath.ToLowerInvariant() -replace '[^a-z0-9._-]+', '-').Trim('-')
    "$slug-$Iid"
}

# --- Project resolution and path naming (SPEC §3.6) ---------------------------------------------
# Pure functions: no file system or git access. Paths are built with [IO.Path]::Combine because
# Join-Path checks that the drive exists. Cloning is Initialize-OfficeProjectRepo, worktrees New-OfficeWorktree.

# GitLab project path segments: letters, digits, '_', '-', '.', not starting with '.'
# (so '.' and '..' segments, which could escape the workspace, are rejected).
function Split-ProjectPath([string]$ProjectPath) {
    $segments = $ProjectPath -split '/'
    if ($segments.Count -lt 2) {
        throw "Project path '$ProjectPath' must be '<namespace>/<project>'."
    }
    foreach ($s in $segments) {
        if ($s -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*$') {
            throw "Project path '$ProjectPath' has an unsafe segment '$s'."
        }
    }
    , $segments
}

function Get-WorkspaceRoot([hashtable]$Config) {
    $root = $Config.workspaceRoot
    if (-not $root -or -not [IO.Path]::IsPathFullyQualified($root)) {
        throw "office config: workspaceRoot must be an absolute path (got '$root')."
    }
    $root
}

# Clone location for a project that is not in the registry: <workspaceRoot>\repos\<namespace>\<project>.
# Nested namespaces become nested folders: corp/portal/portal -> repos\corp\portal\portal.
function Get-OfficeClonePath {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath
    )
    $parts = @(Get-WorkspaceRoot $Config) + 'repos' + (Split-ProjectPath $ProjectPath)
    [IO.Path]::Combine([string[]]$parts)
}

# Finds the project in the registry: the first projects[].match that $ProjectPath is -like
# (case-insensitive, wildcards allowed; same rule as projectPriority in work-items.json).
# RepoPath is the registered repoPath, or the auto-clone location when the project is unregistered.
function Resolve-OfficeProject {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath
    )
    $null = Split-ProjectPath $ProjectPath
    foreach ($p in @($Config.projects)) {
        if ($ProjectPath -like $p.match) {
            return [pscustomobject]@{
                ProjectPath = $ProjectPath
                Registered  = $true
                Project     = $p
                RepoPath    = $p.repoPath
            }
        }
    }
    [pscustomobject]@{
        ProjectPath = $ProjectPath
        Registered  = $false
        Project     = $null
        RepoPath    = Get-OfficeClonePath -Config $Config -ProjectPath $ProjectPath
    }
}

# Worktree location: <workspaceRoot>\worktrees\<project-slug>-<iid> (same name as the office folder).
function Get-OfficeWorktreePath {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][int]$Iid
    )
    $null = Split-ProjectPath $ProjectPath
    [IO.Path]::Combine((Get-WorkspaceRoot $Config), 'worktrees', (Get-OfficeWorkItemId -ProjectPath $ProjectPath -Iid $Iid))
}

# Branch name: huddle/<iid>-<title-slug>. The slug keeps only ASCII letters and digits (after
# compatibility decomposition, so full-width 'ＡＩ' -> 'ai' and 'é' -> 'e'), joined by '-',
# at most $MaxSlugLength characters. CJK-only titles give an empty slug and the branch is huddle/<iid>.
# The result always satisfies `git check-ref-format --branch`.
function Get-OfficeBranchName {
    param(
        [Parameter(Mandatory)][int]$Iid,
        [AllowEmptyString()][string]$Title = '',
        [int]$MaxSlugLength = 40
    )
    if ($Iid -lt 1) { throw "Iid must be a positive integer (got $Iid)." }
    $decomposed = ([string]$Title).Normalize([Text.NormalizationForm]::FormKD).ToLowerInvariant()
    $slug = ($decomposed -replace '[^a-z0-9]+', '-').Trim('-')
    if ($slug.Length -gt $MaxSlugLength) { $slug = $slug.Substring(0, $MaxSlugLength).TrimEnd('-') }
    if ($slug) { "huddle/$Iid-$slug" } else { "huddle/$Iid" }
}

function Get-WorkItemDir([string]$OfficeRoot, [string]$Id) { Join-Path $OfficeRoot 'work' $Id }

function Get-StatusPath([string]$OfficeRoot, [string]$Id) {
    $path = Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'status.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "Work item '$Id' is not registered in '$OfficeRoot'." }
    $path
}

function Format-Timestamp([datetime]$Now) { $Now.ToString('yyyy-MM-ddTHH:mm:sszzz') }

# Write to a temp file first so a crash never leaves a half-written status.json behind.
function Write-StatusFile([string]$Path, [hashtable]$Status) {
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($Status | ConvertTo-Json -Depth 6), $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-OfficeWorkItem {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id
    )
    $path = Get-StatusPath $OfficeRoot $Id
    # -DateKind String keeps timestamps exactly as written instead of re-formatting them on every save.
    $s = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String
    $s.history = @($s.history)
    $s
}

# Idempotent: an existing work item is returned as is; nothing is reset or overwritten.
function Register-OfficeWorkItem {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][int]$Iid,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$WebUrl,
        # The issue's updated_at at registration, compared later to detect edits (SPEC §3.8).
        [string]$IssueUpdatedAt,
        [datetime]$Now = (Get-Date)
    )
    $id = Get-OfficeWorkItemId -ProjectPath $ProjectPath -Iid $Iid
    $dir = Get-WorkItemDir $OfficeRoot $id
    $statusPath = Join-Path $dir 'status.json'
    if (Test-Path -LiteralPath $statusPath) { return Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $id }

    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $threadPath = Join-Path $dir 'thread.md'
    if (-not (Test-Path -LiteralPath $threadPath)) {
        [IO.File]::WriteAllText($threadPath, "# Thread: $ProjectPath#$Iid`n", $script:Utf8NoBom)
    }
    $ts = Format-Timestamp $Now
    $status = [ordered]@{
        id              = $id
        project         = $ProjectPath
        iid             = $Iid
        title           = $Title
        webUrl          = $WebUrl
        issueUpdatedAt  = if ($IssueUpdatedAt) { $IssueUpdatedAt } else { $null }
        state           = 'NEW'
        resumeTo        = $null
        round           = 0
        pendingDecision = $null
        createdAt       = $ts
        updatedAt       = $ts
        history         = @()
    }
    Write-StatusFile $statusPath $status
    Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $id
}

function Set-OfficeWorkItemState {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$State,
        [Nullable[int]]$DecisionId,
        [datetime]$Now = (Get-Date)
    )
    $path = Get-StatusPath $OfficeRoot $Id
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $from = $s.state
    if ($s['abandonedAt']) { throw "'$Id' was abandoned at $($s['abandonedAt']); it does not change state any more." }
    if (-not (Test-OfficeTransition -From $from -To $State -DecisionId $DecisionId -ResumeTo $s.resumeTo)) {
        $hint = if ($from -cin $script:HoldStates) { " (it can only resume to '$($s.resumeTo)')" }
                elseif ($State -ceq 'READY' -or ($from -cin 'PLANNED', 'READY' -and $State -ceq 'BUILDING')) { ' (a gate decision id is required)' }
                else { '' }
        throw "Illegal transition for '$Id': $from -> $State$hint."
    }

    # A return to BUILDING from inside the loop, or from READY for a rework, is one round (SPEC §3.3);
    # resuming from a hold is not.
    if ($State -ceq 'BUILDING' -and ($from -cin $script:LoopStates -or $from -ceq 'READY')) { $s.round = [int]$s.round + 1 }

    if ($State -cin $script:HoldStates) { $s.resumeTo = $from }
    elseif ($from -cin $script:HoldStates) { $s.resumeTo = $null }

    $ts = Format-Timestamp $Now
    $s.history = @($s.history) + [ordered]@{ from = $from; to = $State; at = $ts; decision = $DecisionId }
    $s.state = $State
    $s.updatedAt = $ts
    Write-StatusFile $path $s
    Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
}

function Set-OfficeWorkItemPendingDecision {
    [CmdletBinding(DefaultParameterSetName = 'Set')]
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory, ParameterSetName = 'Set')][int]$DecisionId,
        [Parameter(Mandatory, ParameterSetName = 'Clear')][switch]$Clear,
        [datetime]$Now = (Get-Date)
    )
    $path = Get-StatusPath $OfficeRoot $Id
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $s.pendingDecision = if ($Clear) { $null } else { $DecisionId }
    $s.updatedAt = Format-Timestamp $Now
    Write-StatusFile $path $s
    Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
}

# --- thread.md (SPEC §5): append-only ------------------------------------------------------------

function Add-OfficeThreadEntry {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$From,
        [Parameter(Mandatory)][string]$To,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Body,
        [string]$Refs,
        [datetime]$Now = (Get-Date)
    )
    $null = Get-StatusPath $OfficeRoot $Id
    foreach ($field in @{ From = $From; To = $To; Kind = $Kind; Refs = $Refs }.GetEnumerator()) {
        if ($field.Value -match '[\r\n]') { throw "thread entry field '$($field.Key)' must be a single line." }
    }
    $arrow = [char]0x2192
    $dot = [char]0x00B7
    $entry = "`n### [$($Now.ToString('yyyy-MM-dd HH:mm'))] $From $arrow $To $dot $Kind`n$($Body.TrimEnd())`n"
    if ($Refs) { $entry += "refs: $Refs`n" }
    [IO.File]::AppendAllText((Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'thread.md'), $entry, $script:Utf8NoBom)
}

# --- Summary ------------------------------------------------------------------------------------

# Where the watchdog (SPEC §3.16) writes summary.json after each pass: HUDDLE_WATCHDOG_HOME, else
# %LOCALAPPDATA%\huddle-watchdog. The office never writes there.
function Get-OfficeWatchdogSummaryPath {
    $homeDir = if ($env:HUDDLE_WATCHDOG_HOME) { $env:HUDDLE_WATCHDOG_HOME }
               elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'huddle-watchdog' }
               else { return $null }
    Join-Path $homeDir 'summary.json'
}

# The watchdog's last pass as the office brief shows it, or $null when it was never set up.
# A file that cannot be read is reported, not thrown: the brief never fails on the watchdog.
function Read-OfficeWatchdogSummary {
    param([string]$Path, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $data = Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable -DateKind String
        $last = [DateTimeOffset]::Parse("$($data['lastScanAt'])", [Globalization.CultureInfo]::InvariantCulture)
        [pscustomobject]@{
            LastScanAt   = $last
            MinutesSince = [int][Math]::Floor(($Now - $last).TotalMinutes)
            Incidents    = @($data['incidents'] | Where-Object { $_ })
            Error        = $null
        }
    }
    catch {
        [pscustomobject]@{ LastScanAt = $null; MinutesSince = $null; Incidents = @(); Error = "$($_.Exception.Message)" }
    }
}

function Get-OfficeSummary {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        # Only the office brief passes it (office-brief.ps1, session-brief.ps1); other callers and
        # the tests see no watchdog unless they name a file.
        [string]$WatchdogSummaryPath,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow
    )
    $workDir = Join-Path $OfficeRoot 'work'
    $items = @()
    if (Test-Path -LiteralPath $workDir) {
        $items = @(Get-ChildItem -LiteralPath $workDir -Directory |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'status.json') } |
                ForEach-Object {
                    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $_.Name
                    [pscustomobject]@{
                        Id              = $s.id
                        Reference       = "$($s.project)#$($s.iid)"
                        Title           = $s.title
                        State           = $s.state
                        PendingDecision = $s.pendingDecision
                        Warning         = $s['purgeWarning']
                        Mr              = $s['mr']
                        WaitsFor        = @(@($s['waitsFor']) | Where-Object { $_ })
                        Abandoned       = $s['abandonedAt']
                    }
                } |
                Where-Object State -CNE 'PURGED' |
                Sort-Object Id)
    }
    [pscustomobject]@{
        Idle                 = $items.Count -eq 0
        Items                = $items
        PendingDecisionCount = @($items | Where-Object { $null -ne $_.PendingDecision }).Count
        VaultError           = $(
            $vaultError = Join-Path $OfficeRoot 'vault-error.txt'
            if (Test-Path -LiteralPath $vaultError) { (Get-Content -Encoding utf8 -LiteralPath $vaultError) -join '; ' } else { $null }
        )
        Watchdog             = Read-OfficeWatchdogSummary -Path $WatchdogSummaryPath -Now $Now
    }
}

# Lines about the watchdog for the office brief: each open incident, or that its last pass is old.
# Shadow mode: these are observations for me, nothing was stopped (SPEC §3.16).
$script:WatchdogStaleMinutes = 15
function Format-OfficeWatchdogLines($Watchdog) {
    if ($null -eq $Watchdog) { return @() }
    if ($Watchdog.Error) { return @("Watchdog: summary.json could not be read: $($Watchdog.Error)") }
    $lines = [System.Collections.Generic.List[string]]::new()
    $open = @($Watchdog.Incidents)
    if ($open.Count) {
        $lines.Add("Watchdog (shadow mode, nothing was stopped): $($open.Count) open incident(s); details with ``pwsh -NoProfile -File scripts/watchdog.ps1 report``.")
        foreach ($i in $open) {
            $ack = if ($i['status'] -ceq 'acknowledged') { ' [acknowledged]' } else { '' }
            $lines.Add("- $($i['id']) $($i['rule']) $($i['level']) ($($i['riskScore'])): $($i['item']) $($i['role']): $($i['text'])$ack")
        }
    }
    if ($Watchdog.MinutesSince -gt $script:WatchdogStaleMinutes) {
        $lines.Add("Watchdog: last pass $($Watchdog.MinutesSince) min ago ($($Watchdog.LastScanAt.ToLocalTime().ToString('MM-dd HH:mm'))), so it is not watching now. Start it with ``pwsh -NoProfile -File scripts/watchdog.ps1 watch``.")
    }
    $lines.ToArray()
}

# The MR column of the office brief (T20): what the last read of the delivered MR found.
# Timestamps are stored in UTC and shown in local time.
function Format-OfficeMrCell($Mr) {
    if ($null -eq $Mr -or $null -eq $Mr['iid']) { return '-' }
    $local = {
        param([string]$Value, [string]$Format)
        if (-not $Value) { return $null }
        [DateTimeOffset]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture).ToLocalTime().ToString($Format)
    }
    $name = "!$($Mr['iid'])"
    $state = $Mr['state']
    if (-not $state) { return "$name (not checked yet)" }
    if ($state -ceq 'merged') {
        $on = & $local $Mr['mergedAt'] 'yyyy-MM-dd'
        return $(if ($on) { "$name merged $on" } else { "$name merged" })
    }
    $text = "$name $state"
    if ($state -ceq 'opened') {
        $text += $(if ($Mr['pipeline']) { ", pipeline $($Mr['pipeline'])" } else { ', no pipeline' })
        $checked = & $local $Mr['checkedAt'] 'MM-dd HH:mm'
        if ($checked) { $text += " (checked $checked)" }
    }
    $text
}

# What needs my attention about a delivered MR, or $null: closed without a merge, or a failed pipeline.
function Get-OfficeMrWarning($Mr) {
    if ($null -eq $Mr -or $null -eq $Mr['iid']) { return $null }
    if ($Mr['state'] -ceq 'closed') { return "MR !$($Mr['iid']) was closed without being merged." }
    if ($Mr['state'] -ceq 'opened' -and $Mr['pipeline'] -ceq 'failed') { return "MR !$($Mr['iid']) pipeline failed." }
    $null
}

# Renders a Get-OfficeSummary result for the SessionStart brief and /huddle.
# Context is markdown for the Claude session; Display is plain text for the terminal.
function Format-OfficeBrief {
    param([Parameter(Mandatory)][psobject]$Summary)
    $context = [System.Collections.Generic.List[string]]::new()
    $display = [System.Collections.Generic.List[string]]::new()
    $context.Add('## Office status')
    $context.Add('')
    if ($Summary.Idle) {
        $context.Add('Office idle: no work items in the office.')
        $display.Add('Office: idle')
    }
    else {
        $n = @($Summary.Items).Count
        $context.Add("Work items in the office: $n. Pending decisions: $($Summary.PendingDecisionCount).")
        $context.Add('')
        $context.Add('| Work item | Title | State | Pending decision | MR |')
        $context.Add('|---|---|---|---|---|')
        $display.Add("Office: $n work item(s), $($Summary.PendingDecisionCount) pending decision(s)")
        # Warnings go after the table: a line between two rows would end the markdown table.
        $warnings = [System.Collections.Generic.List[string]]::new()
        foreach ($i in $Summary.Items) {
            $title = $i.Title -replace '\|', '\|'
            $decision = if ($null -ne $i.PendingDecision) { "office/work/$($i.Id)/decisions/$($i.PendingDecision).md" } else { '-' }
            $mr = $i.PSObject.Properties['Mr'] ? $i.Mr : $null
            $mrCell = Format-OfficeMrCell $mr
            # T21: what the work item waits for, and a reminder once nothing is left to wait for.
            $waits = @($i.PSObject.Properties['WaitsFor'] ? $i.WaitsFor : @())
            $unmet = @($waits | Where-Object { -not $_['metAt'] })
            # An abandoned item keeps its state (Stop-OfficeWorkItem); the mark says it is finished.
            $abandoned = $i.PSObject.Properties['Abandoned'] -and $i.Abandoned
            $state = if ($abandoned) { "$($i.State) (abandoned)" }
                     elseif ($unmet.Count) { "$($i.State) (waits for $(($unmet | ForEach-Object { Format-OfficeMrRef $_ }) -join ', '))" }
                     else { $i.State }
            $context.Add("| $($i.Reference) | $title | $state | $decision | $mrCell |")
            $pending = if ($null -ne $i.PendingDecision) { "  decision #$($i.PendingDecision) pending" } else { '' }
            $mrText = if ($mrCell -cne '-') { "  $mrCell" } else { '' }
            $display.Add("  $($i.Reference)  $state$pending$mrText")
            $waitWarnings = @($unmet | Where-Object { $_['mrState'] -ceq 'closed' } |
                ForEach-Object { "It waits for $(Format-OfficeMrRef $_), which was closed without being merged." })
            foreach ($w in @($i.Warning, (Get-OfficeMrWarning $mr)) + $waitWarnings | Where-Object { $_ }) {
                $warnings.Add("Warning for $($i.Reference): $w")
                $display.Add("    warning: $w")
            }
            $metWaits = @($waits | Where-Object { $_['metAt'] })
            if (-not $abandoned -and $unmet.Count -eq 0 -and $metWaits.Count -and $i.State -cin 'NEW', 'BRIEFED') {
                $line = "$(($metWaits | ForEach-Object { Format-OfficeMrRef $_ }) -join ', ') merged: $($i.Reference) no longer waits and is ready for /huddle-take."
                $warnings.Add($line)
                $display.Add("    $line")
            }
        }
        if ($Summary.PSObject.Properties['VaultError'] -and $Summary.VaultError) {
            $warnings.Add("Warning: the last vault export failed (SPEC §3.15): $($Summary.VaultError)")
            $display.Add("  warning: vault export failed: $($Summary.VaultError)")
        }
        foreach ($w in $warnings) {
            $context.Add('')
            $context.Add($w)
        }
    }
    $watchdog = @(Format-OfficeWatchdogLines ($Summary.PSObject.Properties['Watchdog'] ? $Summary.Watchdog : $null))
    if ($watchdog.Count) {
        $context.Add('')
        foreach ($l in $watchdog) { $context.Add($l) }
        foreach ($l in $watchdog) { $display.Add("  $l") }
    }
    [pscustomobject]@{ Context = $context.ToArray(); Display = $display.ToArray() }
}

# --- Agent outcome (SPEC §3.2): the fenced YAML block that ends every agent reply ----------------
# A deliberately small YAML subset, enough for the contract and nothing more:
#   key: <flow value>            flow value = "double", 'single', plain, [a, b], { k: v, ... }, null / ~
#   key:                         followed by an indented block of '- <flow value>' items
#     sub: <flow value>          or of 'sub: <flow value>' pairs (whose value may again be a '- ' list)
# '#' starts a comment outside quotes. Anything else is a parse error.

class AgentYamlFlowReader {
    [string]$Text
    [int]$Pos = 0
    AgentYamlFlowReader([string]$text) { $this.Text = $text }

    [void] SkipSpace() { while ($this.Pos -lt $this.Text.Length -and $this.Text[$this.Pos] -match '\s') { $this.Pos++ } }
    [bool] AtEnd() { $this.SkipSpace(); return $this.Pos -ge $this.Text.Length }
    [char] Peek() { return $this.Text[$this.Pos] }
    [void] Expect([char]$c) {
        $this.SkipSpace()
        if ($this.Pos -ge $this.Text.Length -or $this.Text[$this.Pos] -ne $c) {
            throw "expected '$c' at column $($this.Pos + 1) in: $($this.Text)"
        }
        $this.Pos++
    }

    [object] ReadValue([bool]$inFlow) {
        $this.SkipSpace()
        if ($this.Pos -ge $this.Text.Length) { return $null }
        $c = $this.Peek()
        if ($c -eq '"') { return $this.ReadDouble() }
        if ($c -eq "'") { return $this.ReadSingle() }
        if ($c -eq '[') { return $this.ReadList() }
        if ($c -eq '{') { return $this.ReadMap() }
        return $this.ReadPlain($inFlow)
    }

    [string] ReadDouble() {
        $this.Pos++
        $sb = [Text.StringBuilder]::new()
        while ($this.Pos -lt $this.Text.Length) {
            $c = $this.Text[$this.Pos++]
            if ($c -eq '"') { return $sb.ToString() }
            if ($c -eq '\') {
                if ($this.Pos -ge $this.Text.Length) { break }
                $e = $this.Text[$this.Pos++]
                switch -CaseSensitive ($e) {
                    'n' { [void]$sb.Append("`n") } 't' { [void]$sb.Append("`t") }
                    '"' { [void]$sb.Append('"') } '\' { [void]$sb.Append('\') }
                    default { throw "unsupported escape '\$e' in: $($this.Text)" }
                }
                continue
            }
            [void]$sb.Append($c)
        }
        throw "unterminated double-quoted string in: $($this.Text)"
    }

    [string] ReadSingle() {
        $this.Pos++
        $sb = [Text.StringBuilder]::new()
        while ($this.Pos -lt $this.Text.Length) {
            $c = $this.Text[$this.Pos++]
            if ($c -eq "'") {
                if ($this.Pos -lt $this.Text.Length -and $this.Text[$this.Pos] -eq "'") { [void]$sb.Append("'"); $this.Pos++; continue }
                return $sb.ToString()
            }
            [void]$sb.Append($c)
        }
        throw "unterminated single-quoted string in: $($this.Text)"
    }

    [object] ReadPlain([bool]$inFlow) {
        $start = $this.Pos
        while ($this.Pos -lt $this.Text.Length) {
            $c = $this.Text[$this.Pos]
            if ($inFlow -and ($c -eq ',' -or $c -eq ']' -or $c -eq '}')) { break }
            $this.Pos++
        }
        $s = $this.Text.Substring($start, $this.Pos - $start).Trim()
        if ($s -eq '') { throw "empty value at column $($start + 1) in: $($this.Text)" }
        if ($s -ceq 'null' -or $s -ceq '~') { return $null }
        if ($s -match '^[&*!|>%@`]') { throw "unsupported YAML syntax '$s'" }
        return $s
    }

    [object[]] ReadList() {
        $this.Pos++
        $items = [Collections.Generic.List[object]]::new()
        $this.SkipSpace()
        if ($this.Pos -lt $this.Text.Length -and $this.Peek() -eq ']') { $this.Pos++; return $items.ToArray() }
        while ($true) {
            $items.Add($this.ReadValue($true))
            $this.SkipSpace()
            if ($this.Pos -ge $this.Text.Length) { throw "unterminated list in: $($this.Text)" }
            $c = $this.Text[$this.Pos++]
            if ($c -eq ']') { return $items.ToArray() }
            if ($c -ne ',') { throw "expected ',' or ']' in: $($this.Text)" }
        }
        return $null
    }

    [hashtable] ReadMap() {
        $this.Pos++
        $map = [ordered]@{}
        $this.SkipSpace()
        if ($this.Pos -lt $this.Text.Length -and $this.Peek() -eq '}') { $this.Pos++; return $map }
        while ($true) {
            $this.SkipSpace()
            $m = [regex]::Match($this.Text.Substring($this.Pos), '^([A-Za-z_][A-Za-z0-9_]*)\s*:')
            if (-not $m.Success) { throw "expected 'key:' at column $($this.Pos + 1) in: $($this.Text)" }
            $key = $m.Groups[1].Value
            if ($map.Contains($key)) { throw "duplicate key '$key'" }
            $this.Pos += $m.Length
            $map[$key] = $this.ReadValue($true)
            $this.SkipSpace()
            if ($this.Pos -ge $this.Text.Length) { throw "unterminated mapping in: $($this.Text)" }
            $c = $this.Text[$this.Pos++]
            if ($c -eq '}') { return $map }
            if ($c -ne ',') { throw "expected ',' or '}' in: $($this.Text)" }
        }
        return $null
    }
}

function ConvertFrom-FlowValue([string]$Text) {
    $r = [AgentYamlFlowReader]::new($Text)
    $v = $r.ReadValue($false)
    if (-not $r.AtEnd()) { throw "unexpected text after value in: $Text" }
    if ($null -eq $v) { return $null }
    , $v
}

# Removes a ' #...' comment that is outside quotes.
function Remove-YamlComment([string]$Line) {
    $quote = $null
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $c = $Line[$i]
        if ($quote) {
            if ($c -eq '\' -and $quote -eq '"') { $i++; continue }
            if ($c -eq $quote) { $quote = $null }
            continue
        }
        if ($c -eq '"' -or $c -eq "'") { $quote = $c; continue }
        if ($c -eq '#' -and ($i -eq 0 -or $Line[$i - 1] -match '\s')) { return $Line.Substring(0, $i).TrimEnd() }
    }
    $Line.TrimEnd()
}

# Parses lines (already comment-stripped, blank lines removed) at one indentation level.
function ConvertFrom-YamlBlock([object[]]$Lines) {
    $indent = $Lines[0].Indent
    if ($Lines[0].Text.StartsWith('- ') -or $Lines[0].Text -eq '-') {
        $items = [Collections.Generic.List[object]]::new()
        foreach ($l in $Lines) {
            if ($l.Indent -ne $indent -or -not ($l.Text.StartsWith('- '))) { throw "bad list item: '$($l.Text)'" }
            $items.Add((ConvertFrom-FlowValue $l.Text.Substring(2)))
        }
        return , $items.ToArray()
    }
    $map = [ordered]@{}
    $i = 0
    while ($i -lt $Lines.Count) {
        $l = $Lines[$i]
        if ($l.Indent -ne $indent) { throw "unexpected indentation: '$($l.Text)'" }
        $m = [regex]::Match($l.Text, '^([A-Za-z_][A-Za-z0-9_]*)\s*:(?:\s+(.*))?$')
        if (-not $m.Success) { throw "expected 'key: value', got '$($l.Text)'" }
        $key = $m.Groups[1].Value
        if ($map.Contains($key)) { throw "duplicate key '$key'" }
        $i++
        if ($m.Groups[2].Success -and $m.Groups[2].Value.Trim()) {
            $map[$key] = ConvertFrom-FlowValue $m.Groups[2].Value
            continue
        }
        $child = [Collections.Generic.List[object]]::new()
        while ($i -lt $Lines.Count -and $Lines[$i].Indent -gt $indent) { $child.Add($Lines[$i]); $i++ }
        $map[$key] = if ($child.Count) { ConvertFrom-YamlBlock $child.ToArray() } else { $null }
    }
    $map
}

$script:OutcomeKinds = @('done', 'blocked', 'needs_decision', 'objection')
$script:AgentNames = @('intake', 'builder', 'tester', 'security', 'reviewer')

function ConvertTo-OutcomeObject([Collections.IDictionary]$Map) {
    foreach ($k in $Map.Keys) {
        if ($k -cnotin 'outcome', 'summary', 'next', 'objection_to', 'decision') { throw "unknown key '$k'" }
    }
    $outcome = $Map['outcome']
    if ($outcome -isnot [string] -or $outcome -cnotin $script:OutcomeKinds) {
        throw "outcome must be one of $($script:OutcomeKinds -join ', ') (got '$outcome')"
    }
    $summary = $Map['summary']
    if ($summary -isnot [string] -or -not $summary.Trim()) { throw 'summary must be a non-empty string' }

    $next = @()
    if ($null -ne $Map['next']) {
        $next = @($Map['next'])
        foreach ($n in $next) {
            if ($n -isnot [string] -or $n -cnotin $script:AgentNames) { throw "next: unknown agent '$n'" }
        }
    }

    $objectionTo = $Map['objection_to']
    if ($outcome -ceq 'objection') {
        if ($objectionTo -isnot [string] -or $objectionTo -cnotin $script:AgentNames) {
            throw "objection_to must name an agent when outcome is objection (got '$objectionTo')"
        }
    }

    $decision = $Map['decision']
    if ($outcome -ceq 'needs_decision') {
        if ($decision -isnot [Collections.IDictionary]) { throw 'decision must be a mapping when outcome is needs_decision' }
        foreach ($k in $decision.Keys) {
            if ($k -cnotin 'question', 'options', 'recommendation') { throw "decision: unknown key '$k'" }
        }
        if ($decision['question'] -isnot [string] -or -not $decision['question'].Trim()) { throw 'decision.question must be a non-empty string' }
        $opts = @($decision['options'] | Where-Object { $_ -is [string] -and $_.Trim() })
        if ($opts.Count -lt 2 -or $opts.Count -ne @($decision['options']).Count) {
            throw 'decision.options must list at least two non-empty strings'
        }
        $decision = [pscustomobject]@{
            Question       = $decision['question']
            Options        = [string[]]$opts
            Recommendation = $decision['recommendation']
        }
    }
    else { $decision = $null }

    [pscustomobject]@{
        Valid       = $true
        Error       = $null
        Outcome     = $outcome
        Summary     = $summary.Trim()
        Next        = [string[]]$next
        ObjectionTo = if ($outcome -ceq 'objection') { $objectionTo } else { $null }
        Decision    = $decision
    }
}

# Parses the YAML block that must end an agent's final reply (SPEC §3.2). Never throws on bad agent
# output: a missing or malformed block yields Valid = $false and Outcome = 'blocked'. With
# -OfficeRoot / -Id / -Agent, a malformed reply is also recorded in that work item's thread.md.
function Get-AgentOutcome {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [string]$OfficeRoot,
        [string]$Id,
        [string]$Agent,
        [datetime]$Now = (Get-Date)
    )
    try {
        $fences = [regex]::Matches($Text, '(?ms)^[ \t]*```ya?ml[ \t]*\r?\n(.*?)^[ \t]*```[ \t]*\r?$')
        if ($fences.Count -eq 0) { throw 'no fenced ```yaml block found' }
        $last = $fences[$fences.Count - 1]
        if ($Text.Substring($last.Index + $last.Length).Trim()) {
            throw 'the ```yaml block is not the last thing in the reply'
        }
        $lines = foreach ($raw in ($last.Groups[1].Value -split '\r?\n')) {
            if ($raw -match '\t') { throw 'tabs are not allowed in the YAML block' }
            $t = Remove-YamlComment $raw
            if (-not $t.Trim()) { continue }
            [pscustomobject]@{ Indent = $t.Length - $t.TrimStart().Length; Text = $t.Trim() }
        }
        $lines = @($lines)
        if ($lines.Count -eq 0) { throw 'the ```yaml block is empty' }
        if ($lines[0].Indent -ne 0) { throw 'top-level keys must not be indented' }
        $map = ConvertFrom-YamlBlock $lines
        if ($map -isnot [Collections.IDictionary]) { throw 'the YAML block must be a mapping' }
        ConvertTo-OutcomeObject $map
    }
    catch {
        $err = $_.Exception.Message
        if ($OfficeRoot -and $Id -and $Agent) {
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From $Agent -To 'office-manager' -Kind 'blocked' `
                -Body "Agent reply could not be parsed as an outcome block; treated as blocked.`nParse error: $err" -Now $Now
        }
        [pscustomobject]@{
            Valid = $false; Error = $err; Outcome = 'blocked'
            Summary = "Unparseable agent reply: $err"; Next = [string[]]@(); ObjectionTo = $null; Decision = $null
        }
    }
}

# --- Inbox (SPEC §3.5): newly assigned items written by notify-new.ps1 ---------------------------

# Writes office/inbox/<id>.json, where <id> is the GitLab issue's global id (the same value kept in
# state/seen-work-items.json). Writing the same id again overwrites the file, so a notification that
# is retried on the next poll still leaves exactly one inbox file. Returns the file path.
function Write-OfficeInboxItem {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][long]$Id,
        [Parameter(Mandatory)][string]$Reference,
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$WebUrl,
        [Nullable[DateTimeOffset]]$IssueUpdatedAt,
        [datetime]$Now = (Get-Date)
    )
    if ($Id -lt 1) { throw "Inbox id must be a positive GitLab issue id (got $Id)." }
    if ($Reference -notmatch '^(?<p>[^#\s]+)#(?<iid>\d+)$') { throw "Inbox reference '$Reference' is not 'group/project#iid'." }
    $project = $Matches.p
    $iid = [int]$Matches.iid
    $null = Split-ProjectPath $project

    $dir = Join-Path $OfficeRoot 'inbox'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Join-Path $dir "$Id.json"
    $entry = [ordered]@{
        id             = $Id
        reference      = $Reference
        project        = $project
        iid            = $iid
        title          = $Title
        webUrl         = $WebUrl
        issueUpdatedAt = if ($null -ne $IssueUpdatedAt) { $IssueUpdatedAt.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.fffZ') } else { $null }
        receivedAt     = Format-Timestamp $Now
    }
    $tmp = "$path.tmp"
    [IO.File]::WriteAllText($tmp, ($entry | ConvertTo-Json), $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $path -Force
    $path
}

# --- /huddle-take inputs ------------------------------------------------------------------------

# Accepts 'group/project#123', a GitLab issue or work item URL, or a short 'project#123' that is
# resolved against the references of my assigned items (radar list). Returns ProjectPath and Iid.
function ConvertFrom-OfficeWorkItemRef {
    param(
        [Parameter(Mandatory)][string]$Ref,
        [string[]]$AssignedReferences = @()
    )
    $r = $Ref.Trim()
    if ($r -match '^https?://[^/]+/(?<p>.+?)/-/(?:issues|work_items)/(?<iid>\d+)/?(?:[?#].*)?$') {
        $project = $Matches.p; $iid = [int]$Matches.iid
    }
    elseif ($r -match '^(?<p>[^#\s]+/[^#\s]+)#(?<iid>\d+)$') {
        $project = $Matches.p; $iid = [int]$Matches.iid
    }
    elseif ($r -match '^(?<n>[^#/\s]+)#(?<iid>\d+)$') {
        $name = $Matches.n; $iid = [int]$Matches.iid
        $candidates = @($AssignedReferences | ForEach-Object { $_.Split('#')[0] } |
            Where-Object { ($_ -split '/')[-1] -ieq $name } | Sort-Object -Unique)
        if ($candidates.Count -eq 0) {
            throw "No assigned work item is in a project named '$name'. Use the full path, e.g. 'group/$name#$iid'."
        }
        if ($candidates.Count -gt 1) {
            throw "'$name' is ambiguous: $($candidates -join ', '). Use the full project path."
        }
        $project = $candidates[0]
    }
    else {
        throw "Cannot read work item reference '$Ref'. Use 'group/project#iid', 'project#iid' or the issue URL."
    }
    if ($iid -lt 1) { throw "Work item iid must be positive (got $iid)." }
    $null = Split-ProjectPath $project
    [pscustomobject]@{ ProjectPath = $project; Iid = $iid }
}

# Makes sure the project's repo exists locally (SPEC §3.6 step 3). A registered project must already
# have its repoPath; it is only read, never changed. An unregistered project is cloned once with
# `glab repo clone` (a read from GitLab) into the auto-clone location; an existing clone is reused.
function Initialize-OfficeProjectRepo {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$GitLabHost
    )
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    $cloned = $false
    if ($p.Registered) {
        if (-not (Test-Path -LiteralPath $p.RepoPath -PathType Container)) {
            throw "Registered repoPath '$($p.RepoPath)' for '$ProjectPath' does not exist. Fix config/office.json."
        }
    }
    elseif (-not (Test-Path -LiteralPath $p.RepoPath)) {
        if ($GitLabHost -notmatch '^[A-Za-z0-9.-]+$') { throw "Invalid GitLab host '$GitLabHost'." }
        New-Item -ItemType Directory -Path (Split-Path -Parent $p.RepoPath) -Force | Out-Null
        # 'group/project' plus GITLAB_HOST (not an https:// URL), so glab clones with the git protocol
        # configured for that host (SSH here); an https URL makes git ask for HTTP credentials.
        $savedHost = $env:GITLAB_HOST
        try {
            $env:GITLAB_HOST = $GitLabHost
            $out = & glab repo clone $ProjectPath $p.RepoPath 2>&1
        }
        finally { $env:GITLAB_HOST = $savedHost }
        if ($LASTEXITCODE -ne 0) {
            throw "glab repo clone failed for '$ProjectPath' (exit $LASTEXITCODE): $($out -join "`n")"
        }
        $cloned = $true
    }
    $p | Add-Member -NotePropertyName Cloned -NotePropertyValue $cloned -PassThru
}

# --- Worktree (SPEC §3.6 step 2) -------------------------------------------------------------------

# Runs git against one repository and returns its output lines; throws with git's message on failure.
function Invoke-OfficeGit {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string[]]$Arguments)
    $out = & git -C $Repo @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($Arguments -join ' ') failed (exit $LASTEXITCODE): $($out -join "`n")" }
    @($out | ForEach-Object { "$_" })
}

function Test-OfficeGitRef([string]$Repo, [string]$Ref) {
    & git -C $Repo rev-parse --verify --quiet "$Ref^{commit}" 2>$null | Out-Null
    $LASTEXITCODE -eq 0
}

# The commit a worktree would start from: origin/<base> (after `git fetch origin <base>` with -Fetch), or
# the local <base> when there is no remote-tracking branch. Shared by New-OfficeWorktree and the base
# check in Get-OfficeLoopInput, so both see the same commit.
function Resolve-OfficeBaseCommit {
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Base, [switch]$Fetch)
    if ($Fetch) { $null = Invoke-OfficeGit $Repo @('fetch', 'origin', $Base) }
    $baseRef = if (Test-OfficeGitRef $Repo "refs/remotes/origin/$Base") { "refs/remotes/origin/$Base" }
    elseif (Test-OfficeGitRef $Repo "refs/heads/$Base") { "refs/heads/$Base" }
    else { throw "Base branch '$Base' was found neither as origin/$Base nor as a local branch in '$Repo'." }
    [pscustomobject]@{ BaseRef = $baseRef; BaseCommit = @(Invoke-OfficeGit $Repo @('rev-parse', "$baseRef^{commit}"))[0] }
}

# The commit a build's own change is measured from (SPEC §3.12): its base commit, or, once the branch has
# merged newer commits of the base branch (for example `git merge origin/main` to resolve a conflict, or
# a merge of another branch that contains them), the newest base-branch commit the build contains:
# `git merge-base <head> origin/<baseBranch>` (the local <baseBranch> without a remote-tracking branch),
# used only when the base commit is an ancestor of it. With -Head omitted the worktree as it is counts:
# HEAD and, during an unfinished merge, MERGE_HEAD. What a merge brought in from the base branch is then
# not counted as the item's change: not by the changed files a test run selects, not by the hidden-
# character scan, not by the baseline it is compared with. Any doubt gives the base commit.
function Get-OfficeDiffBase {
    param(
        [Parameter(Mandatory)][string]$Worktree,
        [Parameter(Mandatory)][string]$BaseCommit,
        [AllowNull()][string]$BaseBranch,
        [string]$Head
    )
    if (-not $BaseBranch -or -not (Test-Path -LiteralPath $Worktree -PathType Container)) { return $BaseCommit }
    $ref = if (Test-OfficeGitRef $Worktree "refs/remotes/origin/$BaseBranch") { "refs/remotes/origin/$BaseBranch" }
    elseif (Test-OfficeGitRef $Worktree "refs/heads/$BaseBranch") { "refs/heads/$BaseBranch" }
    else { return $BaseCommit }
    $tips = @(if ($Head) { $Head } else { 'HEAD'; if (Test-OfficeGitRef $Worktree 'MERGE_HEAD') { 'MERGE_HEAD' } })
    $best = $BaseCommit
    foreach ($tip in $tips) {
        $tipSha = "$(@(& git -C $Worktree rev-parse --verify --quiet "$tip^{commit}" 2>$null)[0])".Trim()
        if ($LASTEXITCODE -ne 0 -or -not $tipSha) { continue }
        $mb = "$(@(& git -C $Worktree merge-base $tipSha $ref 2>$null)[0])".Trim()
        # A build tip that is itself on the base branch has no change of its own to measure from there;
        # MERGE_HEAD on the base branch is what is being merged in.
        if ($LASTEXITCODE -ne 0 -or $mb -cnotmatch '^[0-9a-f]{40}$' -or $mb -ceq $best) { continue }
        if ($mb -ceq $tipSha -and $tip -cne 'MERGE_HEAD') { continue }
        & git -C $Worktree merge-base --is-ancestor $best $mb 2>$null
        if ($LASTEXITCODE -eq 0) { $best = $mb }
    }
    $best
}

# Get-OfficeDiffBase for a work item's build record ($null when it has no worktree or base commit yet).
function Get-OfficeBuildDiffBase {
    param([Parameter(Mandatory)][Collections.IDictionary]$Item, [Parameter(Mandatory)][hashtable]$Config, [string]$Head)
    $build = $Item['build']
    if (-not $build -or -not $build['worktree'] -or -not $build['baseCommit']) { return $null }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $Item['project']
    $branch = if ($p.Registered) { $p.Project.baseBranch }
    Get-OfficeDiffBase -Worktree $build['worktree'] -BaseCommit $build['baseCommit'] -BaseBranch $branch -Head $Head
}

# Creates (or returns) the work item's worktree: <workspaceRoot>\worktrees\<project-slug>-<iid> on branch
# huddle/<iid>-<slug>, started from origin/<baseBranch> (or the local <baseBranch> when there is no
# remote-tracking branch). Only the registered repoPath's object store and refs gain the new branch and
# the worktree entry; its working directory, index and checked-out branch are never touched, because
# `git worktree add` checks out into the new folder only.
#   -Fetch   first runs `git fetch origin <baseBranch>` (a read from GitLab) so the base is current.
#   -Branch  the branch the work item's build record names, when it has one: a branch renamed with
#            Rename-OfficeBranch no longer has the huddle/<iid>-<slug> name.
# Refuses unregistered projects and a null baseBranch: both need my G1 approval of the project profile.
function New-OfficeWorktree {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][int]$Iid,
        [AllowEmptyString()][string]$Title = '',
        [string]$Branch,
        [switch]$Fetch
    )
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    if (-not $p.Registered) {
        throw "Project '$ProjectPath' is not in config/office.json. Approve its project-profile.json at G1 first."
    }
    $base = $p.Project.baseBranch
    if (-not $base) {
        throw "baseBranch for '$ProjectPath' is null. Approve the project settings at G1 and set baseBranch in config/office.json first."
    }
    $repo = $p.RepoPath
    if (-not (Test-Path -LiteralPath $repo -PathType Container)) { throw "repoPath '$repo' for '$ProjectPath' does not exist." }
    $null = Invoke-OfficeGit $repo @('rev-parse', '--git-dir')
    $null = Invoke-OfficeGit $repo @('check-ref-format', '--branch', $base)

    $path = Get-OfficeWorktreePath -Config $Config -ProjectPath $ProjectPath -Iid $Iid
    $branch = if ($Branch) { $Branch } else { Get-OfficeBranchName -Iid $Iid -Title $Title }

    # Already created: same repository, same branch. Anything else at that path is an error.
    $existing = @(Invoke-OfficeGit $repo @('worktree', 'list', '--porcelain'))
    $full = [IO.Path]::GetFullPath($path).TrimEnd('\', '/')
    for ($k = 0; $k -lt $existing.Count; $k++) {
        if ($existing[$k] -notmatch '^worktree (.+)$') { continue }
        if ([IO.Path]::GetFullPath($Matches[1]).TrimEnd('\', '/') -ine $full) { continue }
        # Lines of this entry run until the next blank line; 'branch refs/heads/<name>' is absent when detached.
        $head = '(detached HEAD)'
        for ($j = $k + 1; $j -lt $existing.Count -and $existing[$j]; $j++) {
            if ($existing[$j] -match '^branch refs/heads/(.+)$') { $head = $Matches[1] }
        }
        if ($head -ceq $branch) {
            return [pscustomobject]@{ Path = $path; Branch = $branch; RepoPath = $repo; BaseRef = $null; BaseCommit = $null; Created = $false }
        }
        throw "Worktree '$path' exists but is on '$head', not '$branch'."
    }
    if (Test-Path -LiteralPath $path) { throw "'$path' already exists and is not a worktree of '$repo'." }

    $bc = Resolve-OfficeBaseCommit -Repo $repo -Base $base -Fetch:$Fetch
    $baseRef = $bc.BaseRef
    $baseCommit = $bc.BaseCommit

    New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
    if (Test-OfficeGitRef $repo "refs/heads/$branch") {
        # Left over from an earlier attempt (e.g. the folder was removed); reuse it instead of resetting it.
        $null = Invoke-OfficeGit $repo @('worktree', 'add', $path, $branch)
        $baseRef = $null
        $baseCommit = $null
    }
    else {
        # --no-track: the branch must not get origin/<base> as upstream, so nothing can push to it by default.
        $null = Invoke-OfficeGit $repo @('worktree', 'add', '--no-track', '-b', $branch, $path, $baseRef)
    }
    [pscustomobject]@{ Path = $path; Branch = $branch; RepoPath = $repo; BaseRef = $baseRef; BaseCommit = $baseCommit; Created = $true }
}

# The commit Intake and the Builder (plan, analysis-comment) read the code at (T15b). The clone's working
# directory is never updated (its checkout is never touched), so reading files there can show code that is
# far behind the base branch. This fetches the base branch (only remote-tracking refs move) and returns
# origin/<base>, or the local <base> when there is no remote-tracking branch; without a base branch,
# origin/HEAD, else HEAD. Agents read with `git -C <repoPath> show <baseCommit>:<path>`.
# Never throws: a failed fetch or a folder that is not a repository is reported in `error`, and the best
# commit already present is still returned, so the agent can say what it read.
function Update-OfficeReadBase {
    param(
        [Parameter(Mandatory)][string]$RepoPath,
        [AllowEmptyString()][string]$BaseBranch,
        [switch]$NoFetch
    )
    $out = [ordered]@{ baseRef = $null; baseCommit = $null; fetched = $false; error = $null }
    try { $null = Invoke-OfficeGit $RepoPath @('rev-parse', '--git-dir') }
    catch { $out.error = "'$RepoPath' is not a git repository: $($_.Exception.Message)"; return $out }
    if ($BaseBranch) {
        try { $null = Invoke-OfficeGit $RepoPath @('check-ref-format', '--branch', $BaseBranch) }
        catch { $out.error = "'$BaseBranch' is not a valid branch name."; return $out }
    }
    if (-not $NoFetch) {
        $fetchArgs = if ($BaseBranch) { @('fetch', '--quiet', 'origin', $BaseBranch) } else { @('fetch', '--quiet', 'origin') }
        try { $null = Invoke-OfficeGit $RepoPath $fetchArgs; $out.fetched = $true }
        catch { $out.error = "fetch failed, so the code read may be behind origin: $($_.Exception.Message)" }
    }
    $candidates = if ($BaseBranch) { @("refs/remotes/origin/$BaseBranch", "refs/heads/$BaseBranch") } else { @('refs/remotes/origin/HEAD', 'HEAD') }
    foreach ($ref in $candidates) {
        if ($ref -ceq 'HEAD' -or (Test-OfficeGitRef $RepoPath $ref)) {
            try {
                $out.baseCommit = @(Invoke-OfficeGit $RepoPath @('rev-parse', '--verify', '--quiet', "$ref^{commit}"))[0]
                $out.baseRef = $ref
                break
            }
            catch { continue }
        }
    }
    if (-not $out.baseRef -and -not $out.error) { $out.error = "No base commit found in '$RepoPath' (tried $($candidates -join ', '))." }
    $out
}

# --- brief.md (SPEC §3.8 step 5, §3.10 V1/V4) ---------------------------------------------------

$script:BriefSections = @('摘要', '排序依據', '發現於', '驗收條件草稿', '範圍', '相關程式碼', '風險標記', '待釐清問題')

# Returns the $Sections that have no '## <name>' heading in the file (all of them when it is missing).
function Get-MissingSections([string]$Path, [string[]]$Sections) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $Sections }
    $headings = @(Get-Content -Encoding utf8 -LiteralPath $Path |
        Where-Object { $_ -match '^##\s+(.+?)\s*$' } | ForEach-Object { ($_ -replace '^##\s+', '').Trim() })
    $Sections | Where-Object { $_ -notin $headings }
}

# Returns the required '## ' sections that brief.md lacks (empty when complete).
function Test-OfficeBrief {
    param([Parameter(Mandatory)][string]$Path)
    Get-MissingSections $Path $script:BriefSections
}

# Applies the Intake agent's outcome to the work item (SPEC §3.8 step 6). Intake may only report
# done or blocked; any other or unparseable outcome counts as blocked. 'done' also requires a
# complete brief.md and, when -Config is given and the project needs settings, a project-profile.json
# that Read-OfficeProjectProfile accepts (the same check the Builder plan step makes later, so a bad
# draft blocks Intake instead of the plan). Every result is recorded in thread.md.
function Complete-OfficeIntake {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        # The issue's updated_at when Intake was dispatched (from huddle-take / huddle-tick prep).
        [string]$IssueUpdatedAt,
        # config/office.json (Get-OfficeConfig); without it the profile draft is not checked.
        [hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    Assert-OfficeNotAbandoned $item
    if ($item.state -cne 'BLOCKED' -and $item.state -cnotin $script:BriefStates) {
        throw "Intake results cannot be applied to '$Id' in state $($item.state)."
    }
    $o = Get-AgentOutcome -Text $ReplyText -OfficeRoot $OfficeRoot -Id $Id -Agent 'intake' -Now $Now
    $briefPath = Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'brief.md'
    $missing = @(Test-OfficeBrief -Path $briefPath)
    $profileErrors = [string[]]@()
    if ($null -ne $Config -and $o.Valid -and $o.Outcome -ceq 'done') {
        $prof = Read-OfficeProjectProfile -Config $Config -ProjectPath $item.project `
            -Path (Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'project-profile.json')
        if ($prof.Needed) { $profileErrors = [string[]]$prof.Errors }
    }

    $result = 'blocked'
    $reason = $o.Summary
    if ($o.Valid) {
        if ($o.Outcome -ceq 'done' -and $missing.Count -eq 0 -and $profileErrors.Count -eq 0) { $result = 'done' }
        elseif ($o.Outcome -ceq 'done' -and $missing.Count) { $reason = "brief.md is missing sections: $($missing -join ', ')" }
        elseif ($o.Outcome -ceq 'done') { $reason = "project-profile.json: $($profileErrors -join '; ')" }
        elseif ($o.Outcome -cne 'blocked') { $reason = "Intake returned '$($o.Outcome)', which it may not use: $($o.Summary)" }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'intake' -To 'office-manager' -Kind $o.Outcome `
            -Body $o.Summary -Refs 'brief.md' -Now $Now
    }

    # Intake runs before planning (NEW) or as a re-brief (BRIEFED, PLANNED, or BLOCKED from one of those).
    $from = $item.state
    if ($result -ceq 'done') {
        if ($from -ceq 'BLOCKED' -and $item.resumeTo -cin $script:BriefStates) {
            $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State $item.resumeTo -Now $Now
            $from = $item.resumeTo
        }
        if ($from -ceq 'NEW') { $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BRIEFED' -Now $Now }
        # A new brief after planning means the plan must be confirmed again (SPEC §3.8); G1 has not passed yet.
        if ($from -ceq 'PLANNED') { $null = Set-StatusField $OfficeRoot $Id 'planNeedsReview' $true $Now }
    }
    elseif ($from -cin $script:BriefStates) {
        $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BLOCKED' -Now $Now
        $null = Set-StatusField $OfficeRoot $Id 'blockedBy' 'intake' $Now
    }
    # The brief now reflects the issue as of -IssueUpdatedAt, so later ticks compare against it.
    # An unparseable reply did not process the issue, so the old value stays and the change is retried.
    if ($o.Valid -and $IssueUpdatedAt) { $null = Set-StatusField $OfficeRoot $Id 'issueUpdatedAt' $IssueUpdatedAt $Now }

    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($after.state -cne $item.state) {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'intake' -Kind 'state' `
            -Body "$($item.state) -> $($after.state)$(if ($result -ceq 'blocked') { ": $reason" })" -Now $Now
    }
    [pscustomobject]@{
        Id = $Id; Result = $result; Reason = $reason; From = $item.state; State = $after.state
        Valid = $o.Valid; MissingSections = [string[]]$missing; ProfileErrors = $profileErrors
    }
}

$script:BriefStates = @('NEW', 'BRIEFED', 'PLANNED')

# Sets one top-level status.json field (not 'state'; that only changes through Set-OfficeWorkItemState).
function Set-StatusField([string]$OfficeRoot, [string]$Id, [string]$Name, $Value, [datetime]$Now) {
    if ($Name -cin 'state', 'resumeTo', 'history', 'round', 'pendingDecision', 'id') { throw "Use the dedicated function to change '$Name'." }
    $path = Get-StatusPath $OfficeRoot $Id
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $s[$Name] = $Value
    $s.updatedAt = Format-Timestamp $Now
    Write-StatusFile $path $s
    Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
}

# --- Issue update detection (SPEC §3.8 "issue 被修改時") ------------------------------------------

function ConvertTo-Instant([string]$Value) {
    if (-not $Value) { return $null }
    [DateTimeOffset]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
}

# Pure: what /huddle-tick does when it sees the issue's current updated_at. Actions:
#   none            unchanged, or a state that is never re-processed (NEW, PARKED, DELIVERED, PURGED)
#   record          no value was recorded yet; store the current one without processing
#   rebrief         BRIEFED, or BLOCKED from NEW / BRIEFED: Intake rewrites the brief
#   rebrief-replan  PLANNED, or BLOCKED from PLANNED: re-brief and mark the plan for review
#   raise-g2        BUILDING and later (BLOCKED from those too): ask me whether to change scope (G2)
#   defer           like raise-g2, but a decision is already pending; ask after it is resolved
# PARKED is left alone and its recorded value is kept, so the change is picked up after resuming.
# Huddle's own comments do not trigger anything because post-issue-note.ps1 records the new
# updated_at with Set-OfficeIssueUpdatedAt right after posting.
function Get-OfficeUpdateAction {
    param(
        [Parameter(Mandatory)][string]$State,
        [string]$ResumeTo,
        [string]$RecordedUpdatedAt,
        [Parameter(Mandatory)][string]$CurrentUpdatedAt,
        [Nullable[int]]$PendingDecision
    )
    Assert-OfficeState $State
    $current = ConvertTo-Instant $CurrentUpdatedAt
    $recorded = ConvertTo-Instant $RecordedUpdatedAt
    $result = { param($a, $why) [pscustomobject]@{ Action = $a; Reason = $why } }

    if ($State -cin 'NEW', 'PARKED', 'DELIVERED', 'PURGED') { return & $result 'none' "state $State is not re-processed" }
    if ($null -eq $recorded) { return & $result 'record' 'no issue updated_at recorded yet' }
    if ($current -le $recorded) { return & $result 'none' 'issue unchanged' }

    $effective = if ($State -ceq 'BLOCKED') { $ResumeTo } else { $State }
    switch ($effective) {
        { $_ -cin 'NEW', 'BRIEFED' } { return & $result 'rebrief' "issue updated while $State" }
        'PLANNED' { return & $result 'rebrief-replan' "issue updated while $State; plan needs review" }
    }
    if ($null -ne $PendingDecision) { return & $result 'defer' "issue updated while $State; decision #$PendingDecision is pending" }
    & $result 'raise-g2' "issue updated while $State"
}

# Records the issue updated_at that Huddle has accounted for (after a re-brief, a G2, or its own comment).
function Set-OfficeIssueUpdatedAt {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$IssueUpdatedAt,
        [datetime]$Now = (Get-Date)
    )
    $null = ConvertTo-Instant $IssueUpdatedAt
    Set-StatusField $OfficeRoot $Id 'issueUpdatedAt' $IssueUpdatedAt $Now
}

# --- Decisions (SPEC §3.4): office/work/<id>/decisions/<n>.json + <n>.md --------------------------

# G3 appears only in records of what autopilot let through (SPEC §3.14); it is never left pending.
$script:Gates = @('G1', 'G2', 'G3', 'Clarify')

# Creates decision <n> (1, 2, ...) for a work item and marks it pending. The .json is the record the
# scripts read; the .md is what /huddle and I read. Only one decision can be pending at a time.
function New-OfficeDecision {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Gate,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Question,
        [Parameter(Mandatory)][string[]]$Options,
        [string]$Recommendation,
        [string]$Context,
        [datetime]$Now = (Get-Date)
    )
    if ($Gate -cnotin $script:Gates) { throw "Unknown gate '$Gate'. Valid: $($script:Gates -join ', ')." }
    if ($Kind -notmatch '^[a-z][a-z0-9-]*$') { throw "Decision kind must be a lower-case slug (got '$Kind')." }
    if (@($Options).Count -lt 2) { throw 'A decision needs at least two options.' }
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($null -ne $item.pendingDecision) { throw "Work item '$Id' already has decision #$($item.pendingDecision) pending." }

    $dir = Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'decisions'
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $n = 1 + (@(Get-ChildItem -LiteralPath $dir -Filter '*.json' | ForEach-Object { [int]$_.BaseName }) + 0 | Measure-Object -Maximum).Maximum
    $ts = Format-Timestamp $Now
    $record = [ordered]@{
        id = $n; workItem = $Id; gate = $Gate; kind = $Kind; question = $Question; options = @($Options)
        recommendation = $Recommendation; context = $Context; createdAt = $ts; ruling = $null
    }
    [IO.File]::WriteAllText((Join-Path $dir "$n.json"), ($record | ConvertTo-Json -Depth 4), $script:Utf8NoBom)

    $md = [Text.StringBuilder]::new()
    [void]$md.AppendLine("# Decision $n · $Gate · $($item.project)#$($item.iid)").AppendLine()
    [void]$md.AppendLine("- Created: $ts").AppendLine("- Kind: $Kind").AppendLine()
    [void]$md.AppendLine('## Question').AppendLine($Question).AppendLine().AppendLine('## Options')
    for ($k = 0; $k -lt $Options.Count; $k++) { [void]$md.AppendLine("$($k + 1). $($Options[$k])") }
    if ($Recommendation) { [void]$md.AppendLine().AppendLine('## Recommendation').AppendLine($Recommendation) }
    if ($Context) { [void]$md.AppendLine().AppendLine('## Context').AppendLine($Context) }
    [IO.File]::WriteAllText((Join-Path $dir "$n.md"), $md.ToString(), $script:Utf8NoBom)

    $null = Set-OfficeWorkItemPendingDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $n -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'decision' `
        -Body "$Gate decision #$n ($Kind): $Question" -Refs "decisions/$n.md" -Now $Now
    $n
}

# Records my ruling on a pending decision (append-only in the .md) and clears the pending marker.
# -Choice is the 1-based option number. Returns the chosen option text.
function Resolve-OfficeDecision {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$DecisionId,
        [Parameter(Mandatory)][int]$Choice,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($item.pendingDecision -ne $DecisionId) { throw "Decision #$DecisionId is not the pending decision of '$Id'." }
    $dir = Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'decisions'
    $jsonPath = Join-Path $dir "$DecisionId.json"
    $d = Get-Content -Raw -Encoding utf8 -LiteralPath $jsonPath | ConvertFrom-Json -AsHashtable -DateKind String
    $options = @($d.options)
    if ($Choice -lt 1 -or $Choice -gt $options.Count) { throw "Choice must be 1..$($options.Count) (got $Choice)." }
    if ($Note -match '[\r\n]') { throw 'The ruling note must be a single line.' }

    $ts = Format-Timestamp $Now
    $chosen = $options[$Choice - 1]
    $d.ruling = [ordered]@{ choice = $Choice; option = $chosen; note = $Note; at = $ts }
    [IO.File]::WriteAllText($jsonPath, ($d | ConvertTo-Json -Depth 4), $script:Utf8NoBom)
    $ruling = "`n## Ruling`n- At: $ts`n- Choice: $Choice. $chosen`n"
    if ($Note) { $ruling += "- Note: $Note`n" }
    [IO.File]::AppendAllText((Join-Path $dir "$DecisionId.md"), $ruling, $script:Utf8NoBom)

    $null = Set-OfficeWorkItemPendingDecision -OfficeRoot $OfficeRoot -Id $Id -Clear -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'ruling' `
        -Body "Decision #${DecisionId}: $chosen$(if ($Note) { " ($Note)" })" -Refs "decisions/$DecisionId.md" -Now $Now
    $chosen
}

# --- Decision notifications (SPEC §3.4, sent by notify-decision.ps1) -------------------------------
# Each work item keeps office/work/<id>/notifications.json: { "<key>": { result, at, error } }.
# A key is recorded once, whether the post succeeded or failed, so a decision is pushed at most once;
# the decision itself stays on disk and in the SessionStart office status either way.

$script:NotificationSummaryMax = 160
$script:ClarifySummary = 'Work item is BLOCKED and waiting for your answer.'

# A Jira stop (SPEC §3.14) has no work item: its id is 'jira:<KEY>' and its ledger is in office/jira/<KEY>/.
function Get-NotificationLedgerPath([string]$OfficeRoot, [string]$Id) {
    if ($Id -cmatch '^jira:([A-Z][A-Z0-9]+-\d+)$') { return Join-Path $OfficeRoot 'jira' $Matches[1] 'notifications.json' }
    Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'notifications.json'
}

function Get-NotificationLedger([string]$OfficeRoot, [string]$Id) {
    $path = Get-NotificationLedgerPath $OfficeRoot $Id
    if (-not (Test-Path -LiteralPath $path)) { return @{} }
    $ledger = Get-Content -Raw -Encoding utf8 -LiteralPath $path | ConvertFrom-Json -AsHashtable -DateKind String
    if ($ledger -is [hashtable]) { $ledger } else { @{} }
}

# One line, at most NotificationSummaryMax characters. Only the question goes on the card.
function ConvertTo-NotificationSummary([string]$Text) {
    $line = ($Text -replace '\s+', ' ').Trim()
    if ($line.Length -le $script:NotificationSummaryMax) { return $line }
    $line.Substring(0, $script:NotificationSummaryMax - 1).TrimEnd() + [char]0x2026
}

# Lists the Teams cards that still have to be sent: the pending decision of each work item (G1, G2,
# Clarify), and work items that are BLOCKED without a pending decision (Clarify, e.g. Intake found a
# blocking question). The card carries only the reference, the gate and a one-line summary; the
# work item title, issue text, brief and decision context are never read into it.
# Decision kinds autopilot raises when it stops (SPEC §3.14); their cards say so in the gate label.
$script:AutopilotStopKinds = @('manual-test', 'autopilot-stop')

function Get-OfficePendingNotifications {
    param([Parameter(Mandatory)][string]$OfficeRoot)
    $workDir = Join-Path $OfficeRoot 'work'
    $workDirs = if (Test-Path -LiteralPath $workDir) { @(Get-ChildItem -LiteralPath $workDir -Directory | Sort-Object Name) } else { @() }
    foreach ($dir in $workDirs) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'status.json'))) { continue }
        $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $dir.Name
        $ledger = Get-NotificationLedger $OfficeRoot $s.id
        $reference = "$($s.project)#$($s.iid)"
        $notes = [Collections.Generic.List[hashtable]]::new()
        if ($null -ne $s.pendingDecision) {
            $n = [int]$s.pendingDecision
            $d = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir.FullName 'decisions' "$n.json") |
                ConvertFrom-Json -AsHashtable -DateKind String
            $gate = if ($d.kind -cin $script:AutopilotStopKinds) { "Autopilot stop · $($d.gate)" } else { $d.gate }
            $notes.Add(@{ Key = "decision-$n"; Gate = $gate; Summary = ConvertTo-NotificationSummary $d.question; DecisionId = $n; Kind = 'decision' })
        }
        elseif ($s.state -ceq 'BLOCKED') {
            $entered = @($s.history | Where-Object { $_.to -ceq 'BLOCKED' } | Select-Object -Last 1)
            $key = if ($entered.Count) { "blocked-$($entered[0].at)" } else { 'blocked' }
            $notes.Add(@{ Key = $key; Gate = 'Clarify'; Summary = $script:ClarifySummary; DecisionId = $null; Kind = 'decision' })
        }
        # An MR autopilot opened (T31): a notice, not a question. Only the MR number goes on the card.
        $auto = Join-Path $dir.FullName 'auto-deliver.json'
        if (Test-Path -LiteralPath $auto) {
            $mrIid = $null
            try { $mrIid = (Get-Content -Raw -Encoding utf8 -LiteralPath $auto | ConvertFrom-Json -AsHashtable)['mrIid'] } catch { }
            if ($mrIid -as [int]) {
                $notes.Add(@{ Key = "mr-opened-$([int]$mrIid)"; Gate = 'MR opened'; Summary = "Autopilot opened MR !$([int]$mrIid)."; DecisionId = $null; Kind = 'notice' })
            }
        }
        foreach ($note in $notes) {
            if ($ledger.ContainsKey($note.Key)) { continue }
            [pscustomobject]@{
                Id = $s.id; Reference = $reference; Gate = $note.Gate; Summary = $note.Summary
                Key = $note.Key; DecisionId = $note.DecisionId; Kind = $note.Kind
            }
        }
    }
    # Jira issues autopilot did not open a GitLab issue for (office/jira/<KEY>/stop.json, unresolved).
    $jiraDir = Join-Path $OfficeRoot 'jira'
    if (Test-Path -LiteralPath $jiraDir) {
        foreach ($dir in Get-ChildItem -LiteralPath $jiraDir -Directory | Sort-Object Name) {
            if ($dir.Name -cnotmatch '^[A-Z][A-Z0-9]+-\d+$') { continue }
            $stopPath = Join-Path $dir.FullName 'stop.json'
            if (-not (Test-Path -LiteralPath $stopPath)) { continue }
            try { $stop = Get-Content -Raw -Encoding utf8 -LiteralPath $stopPath | ConvertFrom-Json -AsHashtable -DateKind String } catch { continue }
            if ($stop['resolution']) { continue }
            $id = "jira:$($dir.Name)"
            $key = "jira-stop-$([int]$stop['attempt'])"
            if ((Get-NotificationLedger $OfficeRoot $id).ContainsKey($key)) { continue }
            $failed = @($stop['failed'] | Where-Object { $_ }) -join ', '
            [pscustomobject]@{
                Id = $id; Reference = $dir.Name; Gate = 'Autopilot stop'; Key = $key; DecisionId = $null; Kind = 'decision'
                Summary = ConvertTo-NotificationSummary "Autopilot did not open a GitLab issue: $failed."
            }
        }
    }
}
# Records that a notification was sent or failed (so it is not sent again) and adds a thread entry.
function Add-OfficeNotificationRecord {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$Gate,
        [Parameter(Mandatory)][ValidateSet('sent', 'failed')][string]$Result,
        [string]$ErrorMessage,
        [datetime]$Now = (Get-Date)
    )
    $ledger = Get-NotificationLedger $OfficeRoot $Id
    $ledger[$Key] = [ordered]@{ result = $Result; at = Format-Timestamp $Now; error = if ($ErrorMessage) { $ErrorMessage } else { $null } }
    $path = Get-NotificationLedgerPath $OfficeRoot $Id
    [IO.File]::WriteAllText("$path.tmp", ($ledger | ConvertTo-Json -Depth 4), $script:Utf8NoBom)
    Move-Item -LiteralPath "$path.tmp" -Destination $path -Force

    $body = if ($Result -ceq 'sent') { "Teams notification sent ($Gate, $Key)." }
    else { "Teams notification failed ($Gate, $Key); the decision flow continues. $(($ErrorMessage -replace '\s+', ' ').Trim())" }
    if ($Id -cnotmatch '^jira:') {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'notify' -Body $body -Now $Now
    }
}

# --- Planning and G1 (SPEC §3.3, §3.4, §3.6, §3.10) -----------------------------------------------

# plan.md is Huddle's own format (written by the Builder agent, checked here); analysis-comment.md
# follows the gitlab-issue skill and is not checked section by section, so its rules live in one place.
$script:PlanSections = @('概要', '分析', '選定做法與理由', '考慮過但沒採用', '任務清單', '預計修改的檔案', '驗證與回退')
# Required in plan.md only while `reviewBaselinePath` is configured (SPEC §3.13).
$script:ReviewBaselineSection = '審查基準'

# States that hold a build slot: BUILDING up to READY. Slots are counted per lane (SPEC §3.3):
# assigned work against maxActiveBuilds, my personal projects against maxActivePersonalBuilds.
$script:BuildStates = @('BUILDING', 'TESTING', 'SEC_REVIEW', 'REVIEW', 'READY')

# Lane of a project: 'personal' when its path matches an entry of the config's `personalProjects`
# (-like wildcards), otherwise 'work'. A config without that key has the work lane only.
function Get-OfficeProjectLane {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath
    )
    $list = if ($Config.ContainsKey('personalProjects')) { @($Config['personalProjects']) } else { @() }
    foreach ($pattern in $list) {
        if ($pattern -and $ProjectPath -like $pattern) { return 'personal' }
    }
    'work'
}

# Build slots of a lane, as { Limit, Key } (Key is the config key the limit comes from, for messages).
# maxActivePersonalBuilds is optional and defaults to 1.
function Get-OfficeLaneLimit {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][ValidateSet('work', 'personal')][string]$Lane
    )
    if ($Lane -ceq 'work') { return [pscustomobject]@{ Limit = [int]$Config.maxActiveBuilds; Key = 'maxActiveBuilds' } }
    $limit = if ($Config.ContainsKey('maxActivePersonalBuilds')) { [int]$Config['maxActivePersonalBuilds'] } else { 1 }
    [pscustomobject]@{ Limit = $limit; Key = 'maxActivePersonalBuilds' }
}

# Returns the required '## ' sections that plan.md lacks (empty when complete).
function Test-OfficePlan {
    param([Parameter(Mandatory)][string]$Path)
    Get-MissingSections $Path $script:PlanSections
}

# Ids of work items that hold a build slot: in BUILDING..READY, or PARKED / BLOCKED from one of those
# (a paused build still owns its worktree, so it still counts). An abandoned build
# (Stop-OfficeWorkItem) has no worktree any more and holds no slot. With -Config and -Lane, only the
# builds of that lane.
function Get-OfficeActiveBuilds {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [string]$ExceptId,
        [hashtable]$Config,
        [ValidateSet('work', 'personal')][string]$Lane
    )
    if ($Lane -and -not $Config) { throw 'Get-OfficeActiveBuilds: -Lane needs -Config.' }
    $workDir = Join-Path $OfficeRoot 'work'
    if (-not (Test-Path -LiteralPath $workDir)) { return }
    foreach ($dir in Get-ChildItem -LiteralPath $workDir -Directory | Sort-Object Name) {
        if ($dir.Name -ceq $ExceptId) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'status.json'))) { continue }
        $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $dir.Name
        if ($s['abandonedAt']) { continue }
        if ($Lane -and (Get-OfficeProjectLane -Config $Config -ProjectPath $s.project) -cne $Lane) { continue }
        $state = if ($s.state -cin $script:HoldStates) { $s.resumeTo } else { $s.state }
        if ($state -cin $script:BuildStates) { $s.id }
    }
}

# Reads and checks office/work/<id>/project-profile.json against the registry (SPEC §3.6 step 3).
# G1 has to approve project settings when the project is unregistered, or registered with a null
# baseBranch. Never throws on a bad draft; returns:
#   Needed  whether this project needs approved settings at all
#   Errors  what is wrong with the draft (empty when it can be saved)
#   Entry   the projects[] entry to save: match, repoPath, baseBranch, commands (evidence is dropped)
#   Index   position of the registered entry to fill in, or $null to append a new entry
# match and repoPath are not taken from the draft: they must equal what the registry already says,
# or, for an unregistered project, its exact path and auto-clone location. baseBranch must exist in
# the repo (origin/<base> or a local branch); only git reads are used.
function Read-OfficeProjectProfile {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$Path
    )
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    $index = $null
    if ($p.Registered) {
        $all = @($Config.projects)
        for ($k = 0; $k -lt $all.Count; $k++) { if ($ProjectPath -like $all[$k].match) { $index = $k; break } }
    }
    $needed = (-not $p.Registered) -or (-not $p.Project.baseBranch)
    $result = [pscustomobject]@{ Needed = $needed; Errors = [string[]]@(); Entry = $null; Index = $index; Path = $Path }
    if (-not $needed) { return $result }

    $errors = [Collections.Generic.List[string]]::new()
    $draft = $null
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { $errors.Add('project-profile.json is missing') }
    else {
        try { $draft = Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable }
        catch { $errors.Add("project-profile.json is not valid JSON: $($_.Exception.Message)") }
        if ($null -ne $draft -and $draft -isnot [Collections.IDictionary]) { $errors.Add('project-profile.json must be a JSON object'); $draft = $null }
    }
    if ($null -ne $draft) {
        foreach ($k in $draft.Keys) {
            if ($k -cnotin 'match', 'repoPath', 'baseBranch', 'commands', 'evidence') { $errors.Add("unknown key '$k'") }
        }
        $expectMatch = if ($p.Registered) { $p.Project.match } else { $ProjectPath }
        if ($draft['match'] -cne $expectMatch) { $errors.Add("match must be '$expectMatch' (got '$($draft['match'])')") }
        $draftRepo = [string]$draft['repoPath']
        if (-not $draftRepo -or -not [IO.Path]::IsPathFullyQualified($draftRepo) -or
            [IO.Path]::GetFullPath($draftRepo).TrimEnd('\', '/') -ine [IO.Path]::GetFullPath($p.RepoPath).TrimEnd('\', '/')) {
            $errors.Add("repoPath must be '$($p.RepoPath)' (got '$draftRepo')")
        }

        $base = $draft['baseBranch']
        if ($base -isnot [string] -or -not $base.Trim()) { $errors.Add('baseBranch must be a non-empty string') }
        elseif (-not (Test-Path -LiteralPath $p.RepoPath -PathType Container)) { $errors.Add("repo '$($p.RepoPath)' does not exist, so baseBranch cannot be checked") }
        else {
            & git -C $p.RepoPath check-ref-format --branch $base 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { $errors.Add("baseBranch '$base' is not a valid branch name") }
            elseif (-not (Test-OfficeGitRef $p.RepoPath "refs/remotes/origin/$base") -and -not (Test-OfficeGitRef $p.RepoPath "refs/heads/$base")) {
                $errors.Add("baseBranch '$base' exists neither as origin/$base nor as a local branch in '$($p.RepoPath)'")
            }
        }

        $commands = $draft['commands']
        if ($commands -isnot [Collections.IDictionary]) { $errors.Add('commands must be an object with build and test') }
        else {
            foreach ($k in $commands.Keys) { if ($k -cnotin 'build', 'test') { $errors.Add("commands: unknown key '$k'") } }
            foreach ($k in 'build', 'test') {
                $v = $commands[$k]
                if ($null -ne $v -and ($v -isnot [string] -or -not $v.Trim() -or $v -match '[\r\n]')) {
                    $errors.Add("commands.$k must be null or a one-line command")
                }
            }
        }
        if ($errors.Count -eq 0) {
            $result.Entry = [ordered]@{
                match      = $expectMatch
                repoPath   = $p.RepoPath
                baseBranch = $base
                commands   = [ordered]@{ build = $commands['build']; test = $commands['test'] }
            }
        }
    }
    $result.Errors = [string[]]$errors.ToArray()
    $result
}

# Writes an approved project-profile.json into config/office.json (only called on G1 approval).
# Appends a new projects[] entry, or fills baseBranch and commands of the registered one. The new
# file is checked with Get-OfficeConfig before it replaces the old one. Returns $true when written,
# $false when the project needed no settings.
function Save-OfficeProjectProfile {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$ProfilePath
    )
    $config = Get-OfficeConfig -Path $ConfigPath
    $r = Read-OfficeProjectProfile -Config $config -ProjectPath $ProjectPath -Path $ProfilePath
    if (-not $r.Needed) { return $false }
    if ($r.Errors.Count) { throw "project-profile.json cannot be saved: $($r.Errors -join '; ')" }
    $projects = @($config.projects)
    if ($null -eq $r.Index) { $projects += $r.Entry }
    else {
        $projects[$r.Index].baseBranch = $r.Entry.baseBranch
        $projects[$r.Index].commands = $r.Entry.commands
    }
    $config.projects = $projects
    $config.Remove('personalProjects')   # read from work-items.json, never written to office.json
    $tmp = "$ConfigPath.tmp"
    [IO.File]::WriteAllText($tmp, (($config | ConvertTo-Json -Depth 6) + "`n"), $script:Utf8NoBom)
    try { $null = Get-OfficeConfig -Path $tmp }
    catch { Remove-Item -LiteralPath $tmp -Force; throw }
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
    $true
}

# Sets the build / test command of a registered project after G1 (SPEC §3.6). G1 only writes the
# commands Intake proposed in project-profile.json; a project whose commands were left null, or whose
# command has to change (e.g. tests that must run against a worktree instead of my own clone), is
# changed here, and only when I ask for it. The agents run these commands inside the work item's
# worktree, so a command must work from that folder. -Test / -Build set a command (one line);
# -ClearTest / -ClearBuild set it back to null; a command that is not named stays as it is.
# The new file is checked with Get-OfficeConfig before it replaces the old one.
# -TestFast / -ClearTestFast set commands.testFast (SPEC §3.12); -TestPartsFile <json> sets
# commands.test to a part list read from that file (checked by ConvertTo-OfficeTestParts).
# -TestIgnore <patterns> / -ClearTestIgnore set commands.testIgnore, the paths whose change needs no
# test run (SPEC §3.12).
# Returns { Project, Before = { build, test, testFast, preview, testIgnore }, After = { ... } }.
function Set-OfficeProjectCommands {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        # The project's `match` value in config/office.json, exactly (e.g. acme/SupportDesk).
        [Parameter(Mandatory)][string]$Project,
        [string]$Test,
        [string]$Build,
        [string]$TestFast,
        [string]$TestPartsFile,
        [string]$PreviewFile,
        [switch]$ClearPreview,
        [switch]$ClearTest,
        [switch]$ClearBuild,
        [switch]$ClearTestFast,
        # Path patterns for commands.testIgnore; one value may hold several, separated by commas.
        [string[]]$TestIgnore,
        [switch]$ClearTestIgnore
    )
    $ignore = @(@($TestIgnore) | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($ignore.Count -and $ClearTestIgnore) { throw 'Give -TestIgnore or -ClearTestIgnore, not both.' }
    if ($ignore.Count) { $ignore = @(ConvertTo-OfficeTestIgnore $ignore) }
    if (@(@($Test, $TestPartsFile, $ClearTest) | Where-Object { $_ }).Count -gt 1) { throw 'Give only one of -Test, -TestPartsFile or -ClearTest, not both.' }
    if ($Build -and $ClearBuild) { throw 'Give -Build or -ClearBuild, not both.' }
    if ($TestFast -and $ClearTestFast) { throw 'Give -TestFast or -ClearTestFast, not both.' }
    if ($PreviewFile -and $ClearPreview) { throw 'Give -PreviewFile or -ClearPreview, not both.' }
    if (-not ($Test -or $Build -or $TestFast -or $TestPartsFile -or $PreviewFile -or $ClearTest -or $ClearBuild -or $ClearTestFast -or $ClearPreview -or $ignore.Count -or $ClearTestIgnore)) {
        throw 'Nothing to change: give -Test, -TestPartsFile, -Build, -TestFast, -TestIgnore, -ClearTest, -ClearBuild, -ClearTestFast or -ClearTestIgnore.'
    }
    foreach ($cmd in $Test, $Build, $TestFast) {
        if ($cmd -match '[\r\n]') { throw 'A command must be a single line.' }
        if ($cmd -and -not $cmd.Trim()) { throw 'A command must not be blank.' }
    }
    $parts = $null
    if ($TestPartsFile) {
        if (-not (Test-Path -LiteralPath $TestPartsFile -PathType Leaf)) { throw "Test parts file '$TestPartsFile' does not exist." }
        $raw = Get-Content -Raw -Encoding utf8 -LiteralPath $TestPartsFile | ConvertFrom-Json -AsHashtable -NoEnumerate
        if ($raw -isnot [array]) { throw 'The test parts file must hold a JSON array of parts.' }
        $parts = @(ConvertTo-OfficeTestParts $raw | ForEach-Object {
                $o = [ordered]@{ name = $_.name; run = $_.run }
                if (@($_.paths).Count) { $o.paths = @($_.paths) }
                if ($_.junit) { $o.junit = $_.junit }
                $o
            })
    }

    $config = Get-OfficeConfig -Path $ConfigPath
    $projects = @($config.projects)
    $index = -1
    for ($k = 0; $k -lt $projects.Count; $k++) { if ([string]$projects[$k].match -ieq $Project) { $index = $k; break } }
    if ($index -lt 0) { throw "Project '$Project' is not registered in '$ConfigPath' (match must be exact). Project settings of a new project are approved at G1." }

    $old = $projects[$index].commands
    $before = [ordered]@{
        build    = $(if ($old) { $old['build'] })
        test     = $(if ($old) { $old['test'] })
        testFast = $(if ($old -and $old.Contains('testFast')) { $old['testFast'] })
        preview  = $(if ($old -and $old.Contains('preview')) { $old['preview'] })
        testIgnore = @(if ($old -and $old.Contains('testIgnore')) { ConvertTo-OfficeTestIgnore $old['testIgnore'] })
    }
    $after = [ordered]@{ build = $before.build; test = $before.test; testFast = $before.testFast; preview = $before.preview; testIgnore = $before.testIgnore }
    if ($ignore.Count) { $after.testIgnore = $ignore } elseif ($ClearTestIgnore) { $after.testIgnore = @() }
    if ($PreviewFile) {
        if (-not (Test-Path -LiteralPath $PreviewFile -PathType Leaf)) { throw "Preview file '$PreviewFile' does not exist." }
        $after.preview = ConvertTo-OfficePreview (Get-Content -Raw -Encoding utf8 -LiteralPath $PreviewFile | ConvertFrom-Json -AsHashtable)
    }
    elseif ($ClearPreview) { $after.preview = $null }
    if ($Test) { $after.test = $Test.Trim() } elseif ($parts) { $after.test = $parts } elseif ($ClearTest) { $after.test = $null }
    if ($Build) { $after.build = $Build.Trim() } elseif ($ClearBuild) { $after.build = $null }
    if ($TestFast) { $after.testFast = $TestFast.Trim() } elseif ($ClearTestFast) { $after.testFast = $null }

    $cmds = [ordered]@{ build = $after.build; test = $after.test }
    if ($null -ne $after.testFast) { $cmds.testFast = $after.testFast }
    if ($null -ne $after.preview) { $cmds.preview = $after.preview }
    if (@($after.testIgnore).Count) { $cmds.testIgnore = @($after.testIgnore) }
    $projects[$index].commands = $cmds
    $config.projects = $projects
    $config.Remove('personalProjects')   # read from work-items.json, never written to office.json
    $tmp = "$ConfigPath.tmp"
    [IO.File]::WriteAllText($tmp, (($config | ConvertTo-Json -Depth 10) + "`n"), $script:Utf8NoBom)
    try { $null = Get-OfficeConfig -Path $tmp }
    catch { Remove-Item -LiteralPath $tmp -Force; throw }
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
    [pscustomobject]@{ Project = [string]$projects[$index].match; Before = $before; After = $after }
}

# Raises the G1 decision for a PLANNED work item (SPEC §3.4), unless the build slot is taken
# (maxActiveBuilds; then the item stays PLANNED in the queue) or a decision is already pending.
# Returns { Result: raised | queued | pending, DecisionId, ActiveBuilds }.
function Request-OfficeG1 {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    Assert-OfficeNotAbandoned $item
    if ($item.state -cne 'PLANNED') { throw "G1 is only raised for PLANNED work items ('$Id' is $($item.state))." }
    if ($null -ne $item.pendingDecision) {
        return [pscustomobject]@{ Result = 'pending'; DecisionId = [int]$item.pendingDecision; ActiveBuilds = [string[]]@() }
    }
    if ($item['planNeedsReview']) { throw "The plan of '$Id' needs review (the brief changed); run the Builder again before G1." }
    $dir = Get-WorkItemDir $OfficeRoot $Id
    $missing = @(Test-OfficePlan -Path (Join-Path $dir 'plan.md'))
    if ($missing.Count) { throw "plan.md of '$Id' is missing sections: $($missing -join ', ')." }

    $lane = Get-OfficeProjectLane -Config $Config -ProjectPath $item.project
    $slots = Get-OfficeLaneLimit -Config $Config -Lane $lane
    $active = @(Get-OfficeActiveBuilds -OfficeRoot $OfficeRoot -ExceptId $Id -Config $Config -Lane $lane)
    if ($active.Count -ge $slots.Limit) {
        $slotName = if ($lane -ceq 'personal') { 'personal build slot' } else { 'build slot' }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'queued' `
            -Body "Plan is ready, but the $slotName is taken ($($active -join ', '); $($slots.Key) $($slots.Limit)). G1 is asked when /huddle-take is run again after that build is done." -Now $Now
        return [pscustomobject]@{ Result = 'queued'; DecisionId = $null; ActiveBuilds = [string[]]$active }
    }

    $prof = Read-OfficeProjectProfile -Config $Config -ProjectPath $item.project -Path (Join-Path $dir 'project-profile.json')
    if ($prof.Needed -and $prof.Errors.Count) { throw "project-profile.json of '$Id' is not valid: $($prof.Errors -join '; ')." }

    $ref = "$($item.project)#$($item.iid)"
    $context = [Collections.Generic.List[string]]::new()
    $context.Add("Read office/work/$Id/brief.md and office/work/$Id/plan.md.")
    $approve = 'Approve: start building'
    $question = "G1: approve the plan for $ref and start building?"
    if ($prof.Needed) {
        $e = $prof.Entry
        $what = if ($null -eq $prof.Index) { "adds a new project '$($e.match)' to config/office.json" } else { "fills baseBranch and commands of '$($e.match)' in config/office.json" }
        $question += ' This also approves the project settings.'
        $approve = 'Approve: start building and save the project settings'
        $context.Add("Project settings (project-profile.json; approving $what): repoPath $($e.repoPath), baseBranch $($e.baseBranch), build $(if ($e.commands.build) { $e.commands.build } else { 'null' }), test $(if ($e.commands.test) { $e.commands.test } else { 'null' }).")
    }
    $context.Add('Nothing is written to the repo or config before approval. The worktree is created when implementation starts.')
    $n = New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G1' -Kind 'g1' -Question $question `
        -Options @($approve, 'Not approved: keep it PLANNED and revise the plan (give the reason as the note)', 'Not approved: park the work item') `
        -Context ($context -join "`n") -Now $Now
    [pscustomobject]@{ Result = 'raised'; DecisionId = $n; ActiveBuilds = [string[]]@() }
}

# Applies the Builder's plan-mode reply (SPEC §3.8 "/huddle-take": BRIEFED -> PLANNED, then G1).
# 'done' needs a valid outcome, a complete plan.md and, when the project needs settings, a valid
# project-profile.json; anything else counts as blocked (BLOCKED with blockedBy = builder).
function Complete-OfficePlan {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        [Parameter(Mandatory)][hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    Assert-OfficeNotAbandoned $item
    $ok = ($item.state -ceq 'BRIEFED') -or
          ($item.state -ceq 'PLANNED' -and $null -eq $item.pendingDecision) -or
          ($item.state -ceq 'BLOCKED' -and $item['blockedBy'] -ceq 'builder' -and $item.resumeTo -cin 'BRIEFED', 'PLANNED')
    if (-not $ok) { throw "Builder plan results cannot be applied to '$Id' in state $($item.state)$(if ($null -ne $item.pendingDecision) { " with decision #$($item.pendingDecision) pending" })." }

    $o = Get-AgentOutcome -Text $ReplyText -OfficeRoot $OfficeRoot -Id $Id -Agent 'builder' -Now $Now
    $dir = Get-WorkItemDir $OfficeRoot $Id
    $missing = @(Test-OfficePlan -Path (Join-Path $dir 'plan.md'))
    # SPEC §3.13: with a review baseline configured, the plan has to say how it meets each rule.
    if ($Config.ContainsKey('reviewBaselinePath')) { $missing += @(Get-MissingSections (Join-Path $dir 'plan.md') @($script:ReviewBaselineSection)) }
    $prof = Read-OfficeProjectProfile -Config $Config -ProjectPath $item.project -Path (Join-Path $dir 'project-profile.json')

    $result = 'blocked'
    $reason = $o.Summary
    if ($o.Valid) {
        if ($o.Outcome -cne 'done' -and $o.Outcome -cne 'blocked') { $reason = "Builder returned '$($o.Outcome)', which it may not use when planning: $($o.Summary)" }
        elseif ($o.Outcome -ceq 'done' -and $missing.Count) { $reason = "plan.md is missing sections: $($missing -join ', ')" }
        elseif ($o.Outcome -ceq 'done' -and $prof.Needed -and $prof.Errors.Count) { $reason = "project-profile.json: $($prof.Errors -join '; ')" }
        elseif ($o.Outcome -ceq 'done') { $result = 'done' }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'builder' -To 'office-manager' -Kind $o.Outcome `
            -Body $o.Summary -Refs 'plan.md' -Now $Now
    }

    $from = $item.state
    $g1 = $null
    if ($result -ceq 'done') {
        if ($from -ceq 'BLOCKED') {
            $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State $item.resumeTo -Now $Now
            $from = $item.resumeTo
        }
        if ($from -ceq 'BRIEFED') { $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'PLANNED' -Now $Now }
        $null = Set-StatusField $OfficeRoot $Id 'planNeedsReview' $false $Now
    }
    elseif ($from -cin 'BRIEFED', 'PLANNED') {
        $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BLOCKED' -Now $Now
        $null = Set-StatusField $OfficeRoot $Id 'blockedBy' 'builder' $Now
    }
    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($after.state -cne $item.state) {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'state' `
            -Body "$($item.state) -> $($after.state)$(if ($result -ceq 'blocked') { ": $reason" })" -Now $Now
    }
    if ($result -ceq 'done') { $g1 = Request-OfficeG1 -OfficeRoot $OfficeRoot -Id $Id -Config $Config -Now $Now }

    [pscustomobject]@{
        Id = $Id; Result = $result; Reason = $reason; From = $item.state
        State = (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id).state
        Valid = $o.Valid; MissingSections = [string[]]$missing; ProfileErrors = [string[]]$prof.Errors; G1 = $g1
    }
}

# Records my G1 ruling (SPEC §3.4) and applies it:
#   1 approve   PLANNED -> BUILDING with this decision id; project settings saved to config/office.json first
#   2 revise    stays PLANNED, planNeedsReview = true, so /huddle-take runs the Builder again
#   3 park      PLANNED -> PARKED
# Approval is refused (the decision stays pending) when the plan was flagged for review after the
# decision was raised, when the build slot is taken, or when the profile draft is not valid.
# Nothing is written for options 2 and 3 except the ruling and the state.
function Invoke-OfficeG1Ruling {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$DecisionId,
        [Parameter(Mandatory)][int]$Choice,
        [string]$Note,
        [Parameter(Mandatory)][string]$ConfigPath,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $dir = Get-WorkItemDir $OfficeRoot $Id
    $d = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir 'decisions' "$DecisionId.json") | ConvertFrom-Json -AsHashtable -DateKind String
    if ($d.kind -cne 'g1') { throw "Decision #$DecisionId of '$Id' is not a G1 decision (kind '$($d.kind)')." }
    if ($item.pendingDecision -ne $DecisionId) { throw "Decision #$DecisionId is not the pending decision of '$Id'." }
    if ($item.state -cne 'PLANNED') { throw "'$Id' is $($item.state); a G1 ruling needs PLANNED." }

    if ($Choice -eq 1) {
        if ($item['planNeedsReview']) {
            throw "The plan of '$Id' was flagged for review after this G1 was raised (the issue changed). Choose option 2 to have the Builder revise it."
        }
        $config = Get-OfficeConfig -Path $ConfigPath
        $lane = Get-OfficeProjectLane -Config $config -ProjectPath $item.project
        $slots = Get-OfficeLaneLimit -Config $config -Lane $lane
        $active = @(Get-OfficeActiveBuilds -OfficeRoot $OfficeRoot -ExceptId $Id -Config $config -Lane $lane)
        if ($active.Count -ge $slots.Limit) {
            $slotName = if ($lane -ceq 'personal') { 'personal build slot' } else { 'build slot' }
            throw "The $slotName is taken ($($active -join ', ')); approving '$Id' would exceed $($slots.Key) $($slots.Limit)."
        }
        $prof = Read-OfficeProjectProfile -Config $config -ProjectPath $item.project -Path (Join-Path $dir 'project-profile.json')
        if ($prof.Needed -and $prof.Errors.Count) { throw "project-profile.json of '$Id' is not valid: $($prof.Errors -join '; ')." }
        $saved = Save-OfficeProjectProfile -ConfigPath $ConfigPath -ProjectPath $item.project -ProfilePath $prof.Path
        $option = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $DecisionId -Choice 1 -Note $Note -Now $Now
        $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BUILDING' -DecisionId $DecisionId -Now $Now
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'state' `
            -Body "PLANNED -> BUILDING (G1 #$DecisionId approved).$(if ($saved) { ' Project settings saved to config/office.json.' }) Next: analysis-comment.md." -Now $Now
    }
    else {
        $option = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $DecisionId -Choice $Choice -Note $Note -Now $Now
        if ($Choice -eq 2) { $null = Set-StatusField $OfficeRoot $Id 'planNeedsReview' $true $Now }
        else { $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'PARKED' -Now $Now }
    }
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    [pscustomobject]@{ Option = $option; State = $s.state; PlanNeedsReview = [bool]$s['planNeedsReview'] }
}

# Draft markers in the Builder's analysis-comment reply. Each must stand alone on its own line.
$script:DraftBegin = '<!-- huddle:draft:begin -->'
$script:DraftEnd = '<!-- huddle:draft:end -->'

# Returns the text between exactly one pair of draft markers (trimmed of surrounding blank lines),
# or throws when the markers are missing, repeated, or out of order.
function Get-AgentDraft([string]$Text) {
    $lines = $Text -split '\r?\n'
    $begin = @(for ($k = 0; $k -lt $lines.Count; $k++) { if ($lines[$k].Trim() -ceq $script:DraftBegin) { $k } })
    $end = @(for ($k = 0; $k -lt $lines.Count; $k++) { if ($lines[$k].Trim() -ceq $script:DraftEnd) { $k } })
    if ($begin.Count -ne 1 -or $end.Count -ne 1) {
        throw "the reply must contain exactly one '$($script:DraftBegin)' line and one '$($script:DraftEnd)' line (found $($begin.Count) and $($end.Count))"
    }
    if ($end[0] -le $begin[0]) { throw 'the draft end marker comes before the begin marker' }
    $body = if ($end[0] - $begin[0] -gt 1) { ($lines[($begin[0] + 1)..($end[0] - 1)] -join "`n").Trim("`n", "`r", ' ') } else { '' }
    if (-not $body.Trim()) { throw 'the draft between the markers is empty' }
    $body
}

# Applies the Builder's analysis-comment reply (SPEC §3.10 P / D3 / D4). Only after G1 (state in
# BUILDING..READY). The Builder returns the draft as text between the draft markers and this function
# writes it to analysis-comment.md (Claude Code does not let subagents write report files). The draft
# is not posted from here: that is post-issue-note.ps1 (T16) behind G3, or I paste it myself. Never
# changes the state: posting or not does not affect the build.
function Complete-OfficeAnalysisComment {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        [datetime]$Now = (Get-Date)
    )
    $item = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($item.state -cnotin $script:BuildStates) { throw "analysis-comment.md is written after G1; '$Id' is $($item.state)." }
    $o = Get-AgentOutcome -Text $ReplyText -OfficeRoot $OfficeRoot -Id $Id -Agent 'builder' -Now $Now
    $path = Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'analysis-comment.md'

    $result = 'blocked'
    $reason = $o.Summary
    if ($o.Valid) {
        if ($o.Outcome -cnotin 'done', 'blocked') { $reason = "Builder returned '$($o.Outcome)', which it may not use for the comment draft: $($o.Summary)" }
        elseif ($o.Outcome -ceq 'done') {
            try {
                $draft = Get-AgentDraft $ReplyText
                [IO.File]::WriteAllText($path, "$draft`n", $script:Utf8NoBom)
                $result = 'done'
            }
            catch { $reason = "no usable draft in the reply: $($_.Exception.Message)" }
        }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'builder' -To 'office-manager' -Kind $o.Outcome `
            -Body $o.Summary -Refs 'analysis-comment.md' -Now $Now
    }
    if ($result -cne 'done') {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'note' `
            -Body "analysis-comment.md not ready: $reason. The build is not affected." -Now $Now
    }
    [pscustomobject]@{ Id = $Id; Result = $result; Reason = $reason; State = $item.state; Valid = $o.Valid; Path = $path }
}

# --- Build loop (T13, T14, SPEC §3.3): BUILDING -> TESTING -> SEC_REVIEW -> REVIEW -> READY --------
#
# The Builder implements in the work item's worktree and commits there; the Tester, Security and the
# Reviewer only read the worktree and return their report as text between the draft markers, which these
# functions save as test-report.md / security-report.md / review-report.md (Claude Code does not let
# subagents write report files). Disagreements (SPEC §3.3 conditions 1-4, Test-OfficeDivergence) become a
# G2 decision; anything else the loop cannot apply on its own (blocked, a reply that breaks the rules)
# moves the work item to BLOCKED with blockedBy / blockedReason.

$script:LoopAgents = @{ BUILDING = 'builder'; TESTING = 'tester'; SEC_REVIEW = 'security'; REVIEW = 'reviewer' }
# Where each reviewing agent sends the work item when it passes, and the report it writes.
$script:LoopNext = @{ tester = 'SEC_REVIEW'; security = 'REVIEW'; reviewer = 'READY' }
$script:LoopReports = @{ tester = 'test-report.md'; security = 'security-report.md'; reviewer = 'review-report.md' }
$script:TestReportSections = @('結果', '執行的指令', '失敗項目', '覆蓋率與缺口')

# Where a work item came from (SPEC §3.14): source.jiraKey is set when autopilot opened its GitLab
# issue for a Jira issue; delivery then checks that the issue still links that key.
function Set-OfficeWorkItemSource {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidatePattern('^[A-Z][A-Z0-9]+-\d+$')][string]$JiraKey,
        [datetime]$Now = (Get-Date)
    )
    $null = Set-StatusField $OfficeRoot $Id 'source' ([ordered]@{ jiraKey = $JiraKey }) $Now
}
# Records a step autopilot took without asking me (SPEC §3.14) as a decision that is created and ruled
# at once: option 1, with the checks that passed as its context. Nothing is left pending, so no card is
# pushed; /huddle, the replay page and decisions/ show what went through and why.
function Add-OfficeAutopilotDecision {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('G1', 'G3')][string]$Gate,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Question,
        [Parameter(Mandatory)][object[]]$Checks,
        [datetime]$Now = (Get-Date)
    )
    $context = "Every autopilot check passed:`n" + (@($Checks | ForEach-Object { "- $($_.name): $($_.detail)" }) -join "`n")
    $n = New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate $Gate -Kind $Kind -Question $Question `
        -Options @('Proceed (autopilot: every check passed)', 'Stop and ask me') -Context $context -Now $Now
    $null = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $n -Choice 1 -Note 'autopilot: every check passed' -Now $Now
    $n
}

function Get-OfficeA1Line { $script:A1Line }

# G2 `autopilot-stop` (SPEC §3.14, T32): a READY build that autopilot would not deliver. The question
# names the reference and the failed check names only (it is what the Teams card shows); the details are
# in the context.
function Request-OfficeAutopilotStop {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][object[]]$Checks,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'READY') { throw "An autopilot-stop G2 needs READY; '$Id' is $($s.state)." }
    $failed = @($Checks | Where-Object { -not $_.ok })
    if (-not $failed.Count) { throw "No failed check: autopilot has no reason to stop '$Id'." }
    $ref = "$($s.project)#$($s.iid)"
    New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind 'autopilot-stop' `
        -Question "G2: autopilot did not deliver ${ref}: $(@($failed.name) -join ', ')." `
        -Options @(
            'Deliver it myself with /huddle-deliver (each write asks me)',
            'Not as it is: ask for a rework with scripts/rework.ps1',
            'Park the work item'
        ) `
        -Context ("Failed checks:`n" + (@($failed | ForEach-Object { "- $($_.name): $($_.detail)" }) -join "`n")) -Now $Now
}

function Invoke-OfficeAutopilotStopRuling {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$DecisionId,
        [Parameter(Mandatory)][int]$Choice,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $d = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'decisions' "$DecisionId.json") | ConvertFrom-Json -AsHashtable -DateKind String
    if ($d.kind -cne 'autopilot-stop') { throw "Decision #$DecisionId of '$Id' is not an autopilot-stop G2 (kind '$($d.kind)')." }
    if ($s.state -cne 'READY') { throw "'$Id' is $($s.state); an autopilot-stop ruling needs READY." }
    $option = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $DecisionId -Choice $Choice -Note $Note -Now $Now
    if ($Choice -eq 3) { $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'PARKED' -Now $Now }
    else {
        # Either way autopilot leaves this build alone: I deliver it myself, or a rework makes a new head.
        $null = Set-StatusField $OfficeRoot $Id 'autopilotHold' ([ordered]@{ decision = $DecisionId; head = $s['build']['head']; note = $Note; at = (Format-Timestamp $Now) }) $Now
    }
    [pscustomobject]@{ Option = $option; State = (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id).state }
}

# --- Manual test (SPEC §3.14, T28) ------------------------------------------------------------------
# The Tester's report says whether the change needs me to try it by hand: a `## 手動測試` section with
# `manualTest: required | none`, `manualTestReason: …` and, when required, the steps. Anything else
# (no section, no line, another value) counts as required, so autopilot never delivers on a guess.

function Read-OfficeManualTest([string]$Report) {
    $lines = @($Report -split '\r?\n')
    $in = $false
    $body = [Collections.Generic.List[string]]::new()
    foreach ($line in $lines) {
        if ($line -match '^##\s+(.+?)\s*$') { $in = ($Matches[1] -ceq '手動測試'); continue }
        if ($in) { $body.Add($line) }
    }
    $value = $null; $reason = $null
    $steps = [Collections.Generic.List[string]]::new()
    foreach ($line in $body) {
        if ($null -eq $value -and $line -match '^\s*manualTest:\s*(\S.*?)\s*$') { $value = $Matches[1]; continue }
        if ($null -eq $reason -and $line -match '^\s*manualTestReason:\s*(\S.*?)\s*$') { $reason = $Matches[1]; continue }
        $steps.Add($line)
    }
    $stepText = ($steps -join "`n").Trim()
    if ($value -cin 'required', 'none') { return [pscustomobject]@{ value = $value; reason = $reason; steps = $stepText } }
    $why = if (-not $body.Count) { 'the Tester report has no ## 手動測試 section' }
           elseif ($null -eq $value) { 'the Tester report has no manualTest line' }
           else { "the Tester report says manualTest: $value (expected required or none)" }
    [pscustomobject]@{ value = 'required'; reason = $(if ($reason) { "$reason ($why)" } else { $why }); steps = $stepText }
}

# Records the Tester's manualTest for the tested head in status.json and keeps manual-test.md in step:
# written when required, removed when not (a stale file from an earlier round would mislead me).
function Set-OfficeManualTest([string]$OfficeRoot, [string]$Id, [string]$Report, [string]$Head, [datetime]$Now) {
    $m = Read-OfficeManualTest $Report
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $record = [ordered]@{ value = $m.value; reason = $m.reason; head = $Head; at = (Format-Timestamp $Now); verified = $null }
    $null = Set-StatusField $OfficeRoot $Id 'manualTest' $record $Now
    $path = Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'manual-test.md'
    if ($m.value -ceq 'required') {
        $steps = if ($m.steps) { $m.steps } else { '（Tester 沒有寫步驟。）' }
        $text = "# 手動測試：$($s.project)#$($s.iid)`n`n- Commit：``$Head```n- 為什麼要手動測：$($m.reason)`n`n## 步驟`n`n$steps`n"
        [IO.File]::WriteAllText($path, $text, $script:Utf8NoBom)
    }
    elseif (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    $m
}

# G2 `manual-test` (SPEC §3.14): a READY build whose Tester asked for a manual test. Raised by autopilot
# instead of delivering. The question names the reference only: it is what the Teams card shows.
function Request-OfficeManualTestG2 {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'READY') { throw "A manual-test G2 needs READY; '$Id' is $($s.state)." }
    $m = $s['manualTest']
    if (-not $m -or $m['value'] -cne 'required') { throw "'$Id' has no manual test to ask about (manualTest is $(if ($m) { $m['value'] } else { 'not recorded' }))." }
    if (-not $s['build'] -or $m['head'] -cne $s['build']['head']) { throw "The manualTest record of '$Id' is for $($m['head']), not the READY build." }
    $ref = "$($s.project)#$($s.iid)"
    New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind 'manual-test' `
        -Question "G2: $ref is READY but needs a manual test before delivery. Did it pass?" `
        -Options @(
            'Passed: deliver it',
            'Not passed: do not deliver (ask for a rework with scripts/rework.ps1)',
            'Park the work item'
        ) `
        -Context "Why and the steps: office/work/$Id/manual-test.md. Commit $($m['head'])." -Now $Now
}

function Invoke-OfficeManualTestRuling {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$DecisionId,
        [Parameter(Mandatory)][int]$Choice,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $d = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'decisions' "$DecisionId.json") | ConvertFrom-Json -AsHashtable -DateKind String
    if ($d.kind -cne 'manual-test') { throw "Decision #$DecisionId of '$Id' is not a manual-test G2 (kind '$($d.kind)')." }
    if ($s.state -cne 'READY') { throw "'$Id' is $($s.state); a manual-test ruling needs READY." }
    $option = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $DecisionId -Choice $Choice -Note $Note -Now $Now
    $head = $s['build']['head']
    switch ($Choice) {
        1 {
            $m = $s['manualTest']
            $m['verified'] = [ordered]@{ decision = $DecisionId; head = $head; note = $Note; at = (Format-Timestamp $Now) }
            $null = Set-StatusField $OfficeRoot $Id 'manualTest' $m $Now
        }
        2 {
            $null = Set-StatusField $OfficeRoot $Id 'autopilotHold' ([ordered]@{ decision = $DecisionId; head = $head; note = $Note; at = (Format-Timestamp $Now) }) $Now
        }
        3 { $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'PARKED' -Now $Now }
    }
    [pscustomobject]@{ Option = $option; State = (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id).state }
}
$script:SecurityReportSections = @('範圍', 'Findings')
$script:ReviewReportSections = @('範圍', '審查意見')
$script:Severities = @('critical', 'high', 'medium', 'low')
# Severities that must be fixed before REVIEW (SPEC §3.3 condition 1 uses the same threshold).
$script:BlockingSeverities = @('critical', 'high', 'medium')
$script:ReviewAxes = @('正確性', '可讀性', '架構', '安全性', '效能')
$script:ReviewVerdicts = @('必須修', '建議')
# How many times the Builder may object to the Tester before it is a disagreement (SPEC §3.3 condition 2:
# both sides insisted for more than one round).
$script:TesterDisputeLimit = 2

# Fingerprint of my own clone: branch, HEAD, and a hash of its uncommitted state (status, the diff of
# tracked files against HEAD, and the content of every untracked file), so an edit to a file that was
# already modified is noticed too. Ignored files are not covered.
function Get-OfficeRepoSnapshot([string]$Repo) {
    $branch = & git -C $Repo symbolic-ref --short -q HEAD 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $branch) { $branch = '(detached)' }
    $parts = @(Invoke-OfficeGit $Repo @('status', '--porcelain=v1', '--untracked-files=all'))
    $parts += @(Invoke-OfficeGit $Repo @('diff', 'HEAD', '--binary', '--no-ext-diff', '--no-color'))
    $untracked = @(Invoke-OfficeGit $Repo @('ls-files', '--others', '--exclude-standard', '-z') | ForEach-Object { $_ -split "`0" } | Where-Object { $_ })
    if ($untracked.Count) { $parts += @(Invoke-OfficeGit $Repo (@('hash-object', '--') + $untracked)) }
    $sha = [Security.Cryptography.SHA256]::HashData($script:Utf8NoBom.GetBytes(($parts -join "`n")))
    [ordered]@{
        branch     = "$branch".Trim()
        head       = @(Invoke-OfficeGit $Repo @('rev-parse', 'HEAD'))[0]
        statusHash = [Convert]::ToHexString($sha).ToLowerInvariant()
    }
}

# Compares two snapshots of my own clone (T15d). The Builder may only write in the worktree, but I keep
# working in the clone while it runs, so only changes the Builder could have made are problems:
#   - the checked-out branch changed;
#   - HEAD moved to a commit that does not descend from the old one (reset, checkout of another commit);
#   - HEAD is the same but the uncommitted changes differ.
# HEAD advancing on the same branch is taken as my own commits and reported as a note (the commits are
# listed so I can audit them); the uncommitted changes may differ then, because committing changes them.
function Compare-OfficeRepoSnapshot {
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][Collections.IDictionary]$Before,
        [Parameter(Mandatory)][Collections.IDictionary]$After
    )
    $problems = @()
    $notes = @()
    $prefix = 'my clone at repoPath'
    if ($After.branch -cne $Before.branch) {
        $problems += "$prefix switched from branch '$($Before.branch)' to '$($After.branch)'; the Builder may only write in the worktree"
    }
    if ($After.head -cne $Before.head) {
        & git -C $Repo merge-base --is-ancestor $Before.head $After.head 2>$null
        if ($LASTEXITCODE -ne 0) {
            $problems += "$prefix moved from $($Before.head) to $($After.head), which does not descend from it (reset or checkout); the Builder may only write in the worktree"
        }
        elseif (-not $problems.Count) {
            $log = @(Invoke-OfficeGit $Repo @('log', '--format=%h %an %ad %s', '--date=iso-strict', '--no-decorate', "$($Before.head)..$($After.head)"))
            $status = if ($After.statusHash -cne $Before.statusHash) { 'the uncommitted changes differ too' } else { 'the uncommitted changes are unchanged' }
            $notes += "$prefix advanced by $($log.Count) commit(s) on '$($After.branch)' while the Builder ran, taken as my own work ($status): $(($log | Select-Object -First 5) -join '; ')$(if ($log.Count -gt 5) { '; ...' })"
        }
    }
    elseif ($After.statusHash -cne $Before.statusHash) {
        $problems += "$prefix has different uncommitted changes than when the Builder was dispatched (HEAD $($After.head) unchanged); the Builder may only write in the worktree"
    }
    [pscustomobject]@{ Problems = $problems; Notes = $notes }
}

# What changed in the worktree that nobody committed (empty when clean).
function Get-OfficeWorktreeChanges([string]$Worktree) {
    @(Invoke-OfficeGit $Worktree @('status', '--porcelain=v1', '--untracked-files=all') | Where-Object { $_ })
}

function Set-OfficeLoopBlocked {
    param([string]$OfficeRoot, [string]$Id, [string]$Agent, [string]$Reason, [datetime]$Now)
    $from = (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id).state
    $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BLOCKED' -Now $Now
    $null = Set-StatusField $OfficeRoot $Id 'blockedBy' $Agent $Now
    $null = Set-StatusField $OfficeRoot $Id 'blockedReason' $Reason $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'state' `
        -Body "$from -> BLOCKED: $Reason" -Now $Now
}

function Move-OfficeLoopState {
    param([string]$OfficeRoot, [string]$Id, [string]$To, [string]$Agent, [datetime]$Now)
    $from = (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id).state
    $s = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State $To -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To $Agent -Kind 'state' `
        -Body "$from -> $To$(if ($To -ceq 'BUILDING') { " (round $($s.round))" })" -Now $Now
}

function Get-OfficeRoundLimit([Collections.IDictionary]$Item, [Collections.IDictionary]$Config) {
    [int]$Config.maxAutoRounds + [int]$(if ($Item['extraRounds']) { $Item['extraRounds'] } else { 0 })
}

# SPEC §3.3: is this agent result a disagreement that needs my G2 ruling? Pure; reads the work item's
# status as it is before the result is applied. Returns { Diverged, Condition (1-4 or 0), Kind, Reason }:
#   1  Builder objects to Security (Security only sends work back for findings of medium or above)
#   2  Builder objects to the Tester again after the Tester insisted (both sides insisted a round)
#   3  Builder objects to a Reviewer must-fix item
#   4  a reviewing agent sends the work back and that round would exceed maxAutoRounds (+ extra rounds
#      I allowed at an earlier G2)
function Test-OfficeDivergence {
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Item,
        [Parameter(Mandatory)][ValidateSet('builder', 'tester', 'security', 'reviewer')][string]$Agent,
        [Parameter(Mandatory)][string]$Outcome,
        [string]$ObjectionTo,
        [Parameter(Mandatory)][Collections.IDictionary]$Config
    )
    $none = [pscustomobject]@{ Diverged = $false; Condition = 0; Kind = $null; Reason = $null }
    if ($Outcome -cne 'objection') { return $none }
    if ($Agent -ceq 'builder') {
        switch ($ObjectionTo) {
            'security' { return [pscustomobject]@{ Diverged = $true; Condition = 1; Kind = 'divergence-security'; Reason = 'The Builder disagrees with a Security finding of medium or above.' } }
            'reviewer' { return [pscustomobject]@{ Diverged = $true; Condition = 3; Kind = 'divergence-reviewer'; Reason = 'The Builder disagrees with a Reviewer must-fix item.' } }
            'tester' {
                $count = [int]$(if ($Item['testerDisputes']) { $Item['testerDisputes'] } else { 0 }) + 1
                if ($count -ge $script:TesterDisputeLimit) {
                    return [pscustomobject]@{ Diverged = $true; Condition = 2; Kind = 'divergence-tester'; Reason = "The Builder and the Tester each insisted ($count objections by the Builder)." }
                }
            }
        }
        return $none
    }
    $limit = Get-OfficeRoundLimit $Item $Config
    if ([int]$Item.round + 1 -gt $limit) {
        return [pscustomobject]@{ Diverged = $true; Condition = 4; Kind = 'round-limit'; Reason = "Round $([int]$Item.round + 1) would exceed the limit of $limit automatic rounds." }
    }
    $none
}

# Raises the G2 decision for a divergence (the work item stays where it is, with the decision pending).
function Request-OfficeG2 {
    param([string]$OfficeRoot, [string]$Id, [pscustomobject]$Divergence, [string]$Summary, [datetime]$Now)
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $ref = "$($s.project)#$($s.iid)"
    $dir = Get-WorkItemDir $OfficeRoot $Id
    if ($Divergence.Kind -ceq 'round-limit') {
        $question = "G2: $ref has reached round $($s.round) of the build loop, over the automatic limit. Allow another round?"
        $options = @('Allow one more automatic round (the Builder continues)', 'Park the work item')
        $last = if ($s['returnedBy']) { " The last report that sent the work back: $($script:LoopReports[[string]$s['returnedBy']])." } else { '' }
        $context = "$($Divergence.Reason)$last Every round is in thread.md."
    }
    else {
        $other = $Divergence.Kind -replace '^divergence-', ''
        $report = Join-Path $dir $script:LoopReports[$other]
        $next = $script:LoopNext[$other]
        $question = "G2: on $ref the Builder disagrees with the $other. Should the Builder fix it?"
        $options = @(
            "Fix it: the Builder addresses the $other's $($script:LoopReports[$other]) (back to BUILDING)",
            "Accept the Builder's view: record a waiver and continue to $next",
            'Park the work item'
        )
        $context = "$($Divergence.Reason)`nThe $other's side: $report`nThe Builder's side: $Summary`nBoth are in thread.md."
    }
    New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind $Divergence.Kind -Question $question `
        -Options $options -Context $context -Now $Now
}

# --- Base moved since the plan (T15c) -------------------------------------------------------------
#
# The plan was written against the base commit recorded in status.json (`planBase`, set when the Builder
# was dispatched in plan mode). The worktree is created from a freshly fetched base, which may be newer.
# Before the first BUILDING step creates it, the two are compared: the files changed between them are
# matched against the paths listed in plan.md「預計修改的檔案」and brief.md「相關程式碼」. No overlap:
# the move is recorded in thread.md and planBase is updated. Overlap: no worktree, G2 `base-moved`.

$script:BaseMoveLogMax = 20

# Records the commit the Builder's plan reads (Huddle.psm1 sets it when the plan is dispatched).
function Set-OfficePlanBase {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [AllowNull()][AllowEmptyString()][string]$Commit,
        [datetime]$Now = (Get-Date)
    )
    $null = Set-StatusField $OfficeRoot $Id 'planBase' $(if ($Commit) { $Commit } else { $null }) $Now
}

# Repo-relative path patterns in a markdown section: every backtick token that contains a '/' or looks
# like a file name (`name.ext`). `<placeholder>` parts match anything; a trailing '/' matches a folder.
# Bare names without a folder match only at the repo root (the brief sometimes lists `models.py` next to
# a full path; that is not resolved).
function Get-OfficeSectionPaths([string]$Path, [string]$Section) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $inSection = $false
    $found = [Collections.Generic.List[string]]::new()
    foreach ($line in Get-Content -Encoding utf8 -LiteralPath $Path) {
        if ($line -match '^##\s+(.+?)\s*$') { $inSection = ($Matches[1] -ceq $Section); continue }
        if (-not $inSection) { continue }
        foreach ($m in [regex]::Matches($line, '`([^`]+)`')) {
            $token = $m.Groups[1].Value.Trim() -replace '\\', '/'
            if (($token -replace '<[^>]*>', '') -match '\s') { continue }
            if ($token -notmatch '/' -and $token -notmatch '^[^/]+\.[A-Za-z0-9]+$') { continue }
            $token = $token -replace '^\./', ''
            if ($token -and -not $found.Contains($token)) { $found.Add($token) }
        }
    }
    @($found)
}

function Get-OfficePlannedPaths([string]$WorkDir) {
    @(
        foreach ($p in Get-OfficeSectionPaths (Join-Path $WorkDir 'plan.md') '預計修改的檔案') { [pscustomobject]@{ Pattern = $p; Source = 'plan' } }
        foreach ($p in Get-OfficeSectionPaths (Join-Path $WorkDir 'brief.md') '相關程式碼') { [pscustomobject]@{ Pattern = $p; Source = 'brief' } }
    )
}

function Test-OfficePathPattern([string]$File, [string]$Pattern) {
    if ($Pattern.EndsWith('/')) { return $File.StartsWith($Pattern, [StringComparison]::Ordinal) }
    if ($Pattern -match '<[^>]*>') {
        $rx = '^' + (($Pattern -split '<[^>]*>' | ForEach-Object { [regex]::Escape($_) }) -join '[^/]*') + '$'
        return $File -cmatch $rx
    }
    $File -ceq $Pattern
}

# Files changed between the plan's base and the new base, and which of them the plan or brief lists.
function Test-OfficeBaseMove {
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$OldCommit,
        [Parameter(Mandatory)][string]$NewCommit,
        [AllowEmptyCollection()][object[]]$Patterns = @()
    )
    $changed = @(Invoke-OfficeGit $Repo @('diff', '--name-only', $OldCommit, $NewCommit) | Where-Object { $_ })
    $overlaps = @(
        foreach ($file in $changed) {
            foreach ($p in $Patterns) {
                if (Test-OfficePathPattern $file $p.Pattern) { [pscustomobject]@{ Path = $file; Pattern = $p.Pattern; Source = $p.Source }; break }
            }
        }
    )
    $log = @(Invoke-OfficeGit $Repo @('log', '--oneline', '--no-decorate', "--max-count=$($script:BaseMoveLogMax + 1)", "$OldCommit..$NewCommit"))
    $more = $log.Count -gt $script:BaseMoveLogMax
    [pscustomobject]@{
        OldCommit = $OldCommit; NewCommit = $NewCommit; ChangedFiles = $changed; Overlaps = $overlaps
        Commits = @($log | Select-Object -First $script:BaseMoveLogMax); MoreCommits = $more
    }
}

function Request-OfficeBaseMovedG2 {
    param([string]$OfficeRoot, [string]$Id, [pscustomobject]$Move, [datetime]$Now)
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $ref = "$($s.project)#$($s.iid)"
    $old7 = $Move.OldCommit.Substring(0, 7)
    $new7 = $Move.NewCommit.Substring(0, 7)
    $question = "G2: the base branch of $ref moved since the plan was written ($old7 -> $new7; $($Move.ChangedFiles.Count) files changed, $($Move.Overlaps.Count) of them listed in the plan or brief). Continue with the current plan?"
    $options = @(
        'Re-plan on the new base: back to BRIEFED, the Builder writes a new plan.md and G1 is asked again',
        'Keep the plan: create the worktree from the new base and let the Builder deal with the differences',
        'Park the work item'
    )
    $ctx = [Text.StringBuilder]::new()
    [void]$ctx.AppendLine("plan.md and brief.md were written against $($Move.OldCommit); the worktree would start from $($Move.NewCommit). No worktree has been created.")
    [void]$ctx.AppendLine('Changed files listed in the plan (預計修改的檔案) or brief (相關程式碼):')
    foreach ($o in $Move.Overlaps) { [void]$ctx.AppendLine("- $($o.Path) ($($o.Source): $($o.Pattern))") }
    [void]$ctx.AppendLine("Commits $old7..$new7$(if ($Move.MoreCommits) { " (first $($script:BaseMoveLogMax))" }):")
    foreach ($c in $Move.Commits) { [void]$ctx.AppendLine("- $c") }
    $n = New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind 'base-moved' -Question $question `
        -Options $options -Context $ctx.ToString().TrimEnd() -Now $Now
    $null = Set-StatusField $OfficeRoot $Id 'baseMove' ([ordered]@{
        from = $Move.OldCommit; to = $Move.NewCommit; decision = $n
        changedFiles = $Move.ChangedFiles.Count; overlaps = @($Move.Overlaps | ForEach-Object { $_.Path })
    }) $Now
    $n
}

# Next step of the build loop for one work item. Never dispatches anything itself; returns the input
# for the agent the Office Manager should run, or why nothing should run:
#   action  run-agent         agent = builder (implement) | tester | security | reviewer
#           ready             READY: the loop is done; delivery is T15
#           blocked           BLOCKED by a loop agent; -Resume returns it to resumeTo and continues
#           pending-decision  a decision (G2 from the loop, or another gate) is waiting
#           none              any other state
# In BUILDING the worktree is created on first use (New-OfficeWorktree; -Fetch reads origin first) and
# a snapshot of my own clone (repoPath) is taken, so the Builder's result can be checked against it.
# Every agent gets `waivers`: findings I ruled at G2 need no fix, so they are not raised again.
function Get-OfficeLoopInput {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [switch]$Resume,
        [switch]$Fetch,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $workDir = Get-WorkItemDir $OfficeRoot $Id
    $out = [ordered]@{
        ok = $true; action = 'none'; reason = $null; agent = $null; mode = $null; id = $Id; workDir = $workDir
        replyFile = $null; state = $s.state; round = [int]$s.round; maxAutoRounds = (Get-OfficeRoundLimit $s $Config)
        project = $s.project; iid = $s.iid; title = $s.title; webUrl = $s.webUrl; pendingDecision = $s.pendingDecision
    }
    # SPEC §3.13: read first, so a configured but missing file stops the step before anything changes.
    $baseline = Get-OfficeReviewBaseline -Config $Config

    if ($null -ne $s.pendingDecision) {
        $out.action = 'pending-decision'; $out.reason = "Decision #$($s.pendingDecision) is waiting."
        return $out
    }
    if ($s.state -ceq 'BLOCKED' -and $s['blockedBy'] -cin @($script:LoopAgents.Values) -and $s.resumeTo -cin @($script:LoopAgents.Keys)) {
        if (-not $Resume) {
            $out.action = 'blocked'; $out.reason = $s['blockedReason']; $out.agent = $s['blockedBy']
            return $out
        }
        $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State $s.resumeTo -Now $Now
        $null = Set-StatusField $OfficeRoot $Id 'blockedBy' $null $Now
        $null = Set-StatusField $OfficeRoot $Id 'blockedReason' $null $Now
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'state' `
            -Body "Resumed: BLOCKED -> $($s.resumeTo)" -Now $Now
        $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
        $out.state = $s.state
    }
    if ($s.state -ceq 'READY') {
        $out.action = 'ready'; $out.reason = 'The Reviewer passed (or G2 accepted the result). Delivery (push and MR) is T15.'
        return $out
    }
    if ($s.state -cnotin @($script:LoopAgents.Keys)) {
        $out.reason = "The build loop does not run in state $($s.state)."
        return $out
    }
    if ([int]$s.round -gt (Get-OfficeRoundLimit $s $Config)) {
        # Normally raised when the work came back; this covers a status written before the limit applied.
        $div = [pscustomobject]@{ Diverged = $true; Condition = 4; Kind = 'round-limit'; Reason = "Round $($s.round) exceeds the limit of $(Get-OfficeRoundLimit $s $Config) automatic rounds." }
        $out.pendingDecision = Request-OfficeG2 $OfficeRoot $Id $div '' $Now
        $out.action = 'pending-decision'; $out.reason = $div.Reason
        return $out
    }

    $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
    $build = $s['build']
    if ($s.state -ceq 'BUILDING') {
        if (-not $build) {
            # T15c: the base may have moved since the plan read it. Checked once, before the worktree exists.
            $planBase = $s['planBase']
            if ($planBase -and $p.Registered -and $p.Project.baseBranch) {
                $bc = Resolve-OfficeBaseCommit -Repo $p.RepoPath -Base $p.Project.baseBranch -Fetch:$Fetch
                $Fetch = $false
                if ($bc.BaseCommit -cne $planBase) {
                    $move = Test-OfficeBaseMove -Repo $p.RepoPath -OldCommit $planBase -NewCommit $bc.BaseCommit -Patterns (Get-OfficePlannedPaths $workDir)
                    if ($move.Overlaps.Count) {
                        $out.pendingDecision = Request-OfficeBaseMovedG2 $OfficeRoot $Id $move $Now
                        $out.action = 'pending-decision'
                        $out.reason = "The base branch moved since the plan ($($planBase.Substring(0, 7)) -> $($bc.BaseCommit.Substring(0, 7))) and touches $($move.Overlaps.Count) file(s) the plan or brief lists."
                        return $out
                    }
                    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'note' `
                        -Body "Base moved since the plan: $planBase -> $($bc.BaseCommit) ($($move.ChangedFiles.Count) files changed, none listed in the plan or brief). The worktree starts from the new base." -Now $Now
                    $null = Set-StatusField $OfficeRoot $Id 'planBase' $bc.BaseCommit $Now
                }
            }
            elseif (-not $planBase) {
                Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'note' `
                    -Body 'No plan base recorded (planBase); the base was not compared with the plan.' -Now $Now
            }
        }
        $wt = New-OfficeWorktree -Config $Config -ProjectPath $s.project -Iid $s.iid -Title $s.title -Fetch:$Fetch `
            -Branch $(if ($build) { $build.branch } else { '' })
        if (-not $build) {
            if (-not $wt.Created) { throw "Worktree '$($wt.Path)' already exists but status.json has no build record; check it by hand." }
            $build = [ordered]@{ worktree = $wt.Path; branch = $wt.Branch; baseCommit = $wt.BaseCommit; head = $null; repoSnapshot = $null }
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'note' `
                -Body "Worktree created on $($wt.Branch) from $($wt.BaseRef) at $($wt.BaseCommit)." -Refs $wt.Path -Now $Now
        }
        $build.repoSnapshot = Get-OfficeRepoSnapshot $p.RepoPath
        $null = Set-StatusField $OfficeRoot $Id 'build' $build $Now
    }
    elseif (-not $build -or -not $build.head) {
        throw "'$Id' is $($s.state) but has no committed build to check; the Builder has to finish first."
    }

    $agent = $script:LoopAgents[$s.state]
    $out.action = 'run-agent'
    $out.agent = $agent
    $out.mode = if ($agent -ceq 'builder') { 'implement' } else { $null }
    $out.replyFile = Join-Path $workDir 'replies' "$agent-$($Now.ToString('yyyyMMdd-HHmmss')).md"
    $out.planPath = Join-Path $workDir 'plan.md'
    $out.briefPath = Join-Path $workDir 'brief.md'
    $out.threadPath = Join-Path $workDir 'thread.md'
    $out.repoPath = $p.RepoPath
    # diffBase: where the item's own change starts (Get-OfficeDiffBase); equal to baseCommit until the
    # branch merges newer commits of the base branch. baseline: whether that commit has a baseline run.
    # $s was read before this call may have created the build record (first BUILDING round).
    $s['build'] = $build
    $diffBase = Get-OfficeBuildDiffBase -Item $s -Config $Config -Head $(if ($build.head) { $build.head } else { $null })
    $out.baseBranch = $p.Project.baseBranch
    $out.worktree = [ordered]@{ path = $build.worktree; branch = $build.branch; baseCommit = $build.baseCommit; diffBase = $diffBase; head = $build.head }
    $out.baseline = [ordered]@{ base = $diffBase; recorded = [bool](Get-OfficeBaselineRecord -Config $Config -ProjectPath $s.project -Base $diffBase) }
    $pc = $p.Project.commands
    $out.commands = [ordered]@{
        build    = $pc.build
        test     = $pc.test
        testFast = $(if ($pc -is [Collections.IDictionary] -and $pc.Contains('testFast')) { $pc['testFast'] })
    }
    # SPEC §3.12 (T23): the agents run the test command only through run-tests.ps1, which records each
    # run and reuses it for the same HEAD; testRuns lists the records already there for the build's HEAD.
    $runTests = Join-Path $script:RepoRoot 'scripts' 'run-tests.ps1'
    $out.runTests = [ordered]@{
        fast = "pwsh -NoProfile -File '$runTests' -Id '$Id' -Tier fast"
        full = "pwsh -NoProfile -File '$runTests' -Id '$Id' -Tier full"
    }
    # The Builder runs this before each commit; Complete-OfficeImplement runs the same scan on the
    # committed change and blocks on a finding.
    $out.checks = [ordered]@{
        hiddenChars = "pwsh -NoProfile -File '$(Join-Path $script:RepoRoot 'scripts' 'check-hidden-chars.ps1')' -Id '$Id'"
    }
    $out.testRuns = @(Get-OfficeTestRunRecords -WorkDir $workDir -Head $build.head)
    $out.waivers = @(if ($s['waivers']) { $s['waivers'] })
    # SPEC §3.13: Security and the Reviewer cite the rules; the Builder follows plan.md, which already
    # answers them, and the Tester does not use them.
    $out.reviewBaseline = if ($agent -cin 'security', 'reviewer') { $baseline } else { $null }
    if ($agent -ceq 'builder') {
        $from = $s['returnedBy']
        $rework = $s['rework']
        $out.feedback = if ($from) {
            [ordered]@{ from = $from; report = Join-Path $workDir $script:LoopReports[[string]$from]; ruling = $s['fixRuling'] }
        }
        elseif ($rework) {
            # A rework I asked for from READY (Start-OfficeRework): the note of that ruling says what to
            # address; it may name items of any of the three reports, so all of them are listed.
            [ordered]@{
                from = 'user'; report = Join-Path $workDir $script:LoopReports['reviewer']
                reports = @('reviewer', 'security', 'tester' | ForEach-Object { Join-Path $workDir $script:LoopReports[$_] })
                ruling = [ordered]@{ decision = $rework.decision; note = $rework.note }
            }
        }
        else { $null }
    }
    else {
        $out.reportPath = Join-Path $workDir $script:LoopReports[$agent]
        if ($agent -ceq 'tester' -and $s['builderObjection']) {
            $out.dispute = [ordered]@{ count = [int]$s['testerDisputes']; builderObjection = $s['builderObjection'] }
        }
    }
    $body = switch ($agent) {
        'builder' {
            if ($out.feedback -and $out.feedback.from -ceq 'user') { "Rework (round $($s.round)) as ruled at G2 #$($out.feedback.ruling.decision): $($out.feedback.ruling.note)" }
            else { "Implement plan.md (round $($s.round))$(if ($out.feedback) { "; address $(Split-Path -Leaf $out.feedback.report)$(if ($out.feedback.ruling) { " as ruled at G2 #$($out.feedback.ruling.decision)" })" })." }
        }
        'tester' { "Test $($build.branch) at $($build.head)$(if ($out['dispute']) { '; the Builder objects to the last test report, re-check it' })." }
        'security' { "Security review of $($diffBase)..$($build.head)." }
        'reviewer' { "Code review of $($diffBase)..$($build.head)." }
    }
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To $agent -Kind 'assign' -Body $body `
        -Refs $(if ($agent -ceq 'builder') { 'plan.md' } else { Split-Path -Leaf $out.reportPath }) -Now $Now
    $out
}

# Why a character is reported by Get-OfficeHiddenCharacters, or $null when it may stay. Tab, CR and LF
# are ordinary; a BOM is allowed only as the first character of a file; a zero-width (non-)joiner only
# between two non-ASCII characters (emoji sequences, Persian, Indic scripts).
function Get-OfficeHiddenCharName([string]$Line, [int]$Index, [int]$LineNo) {
    $c = [int]$Line[$Index]
    if ($c -in 0x09, 0x0A, 0x0D) { return $null }
    if ($c -lt 0x20 -or ($c -ge 0x7F -and $c -le 0x9F)) { return 'control character' }
    if (($c -ge 0x202A -and $c -le 0x202E) -or ($c -ge 0x2066 -and $c -le 0x2069) -or $c -in 0x200E, 0x200F, 0x061C) { return 'bidirectional control' }
    if ($c -in 0x200B, 0x2060) { return 'zero-width character' }
    if ($c -in 0x2028, 0x2029) { return 'line or paragraph separator' }
    if ($c -eq 0xFEFF) { if ($LineNo -eq 1 -and $Index -eq 0) { return $null } else { return 'byte order mark inside the text' } }
    if ($c -in 0x200C, 0x200D) {
        $between = $Index -gt 0 -and $Index -lt $Line.Length - 1 -and [int]$Line[$Index - 1] -gt 0x7F -and [int]$Line[$Index + 1] -gt 0x7F
        if ($between) { return $null } else { return 'zero-width joiner outside a non-ASCII sequence' }
    }
    $null
}

# Characters that a reviewer cannot see, on the lines a change adds (three review rounds found them by
# eye: U+202E twice, a raw BOM once). With -Head: the committed change <Base>..<Head>. Without: <Base>
# against the working tree, plus every untracked file, so the Builder can check before it commits.
# Lines the change does not add are never reported; binary files are skipped. Returns one object per
# character: File, Line, Column, Code ('U+202E'), Name.
function Get-OfficeHiddenCharacters {
    param(
        [Parameter(Mandatory)][string]$Worktree,
        [Parameter(Mandatory)][string]$Base,
        [string]$Head
    )
    $found = [Collections.Generic.List[object]]::new()
    $scan = {
        param([string]$File, [string]$Text, [int]$LineNo)
        for ($i = 0; $i -lt $Text.Length; $i++) {
            $name = Get-OfficeHiddenCharName $Text $i $LineNo
            if ($name) {
                $found.Add([pscustomobject]@{ File = $File; Line = $LineNo; Column = $i + 1; Code = 'U+{0:X4}' -f [int]$Text[$i]; Name = $name })
            }
        }
    }
    $range = @(if ($Head) { "$Base..$Head" } else { $Base })
    # git's output is decoded with the console encoding; the diff is UTF-8 whatever the caller set.
    $before = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        $diff = Invoke-OfficeGit $Worktree (@('-c', 'core.quotepath=off', 'diff', '--no-color', '--no-ext-diff', '--no-renames', '-U0') + $range + @('--'))
        $untracked = @(if (-not $Head) { Invoke-OfficeGit $Worktree @('-c', 'core.quotepath=off', 'ls-files', '--others', '--exclude-standard') | Where-Object { $_ } })
    }
    finally { [Console]::OutputEncoding = $before }

    $file = $null; $lineNo = 0; $inHunk = $false
    foreach ($l in $diff) {
        if ($l.StartsWith('diff --git ')) { $file = $null; $inHunk = $false; continue }
        if (-not $inHunk -and $l.StartsWith('+++ ')) { $file = if ($l -ceq '+++ /dev/null') { $null } else { $l.Substring(4) -replace '^b/', '' }; continue }
        if ($l -cmatch '^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@') { $inHunk = $true; $lineNo = [int]$Matches[1]; continue }
        if ($inHunk -and $file -and $l.StartsWith('+')) {
            & $scan $file $l.Substring(1) $lineNo
            $lineNo++
        }
    }
    foreach ($u in $untracked) {
        $text = [IO.File]::ReadAllText((Join-Path $Worktree $u), [Text.UTF8Encoding]::new($false))
        if ($text.Contains([char]0)) { continue }   # binary
        # ReadAllText drops a leading BOM, so line 1 column 1 is already the text.
        $n = 0
        foreach ($line in ($text -split "`n")) { $n++; & $scan $u $line $n }
    }
    $found.ToArray()
}

# Applies the Builder's implement reply (state BUILDING). My own clone (repoPath) must be exactly as it
# was when the Builder was dispatched, whatever the outcome.
#   done       accepted when the worktree is on the recorded branch, clean, and has new commits on top of
#              the base (and of the last tested build) -> TESTING.
#   objection  only against the agent whose report sent the work back (objection_to = returnedBy), only
#              when no G2 already ruled that it must be fixed, and without new commits or changes.
#              Security / Reviewer: G2 right away (SPEC §3.3 conditions 1, 3). Tester: the first time the
#              Tester re-checks (TESTING with the Builder's argument); the second time it is G2 (condition 2).
#   anything else -> BLOCKED.
function Complete-OfficeImplement {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        [Parameter(Mandatory)][hashtable]$Config,
        # Set only by Resume-OfficeImplementAcceptingClone: changes to my own clone are my own work.
        [switch]$AcceptCloneChange,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'BUILDING') { throw "Builder implement results need BUILDING; '$Id' is $($s.state)." }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; the Builder's result cannot be applied now." }
    $build = $s['build']
    if (-not $build -or -not $build.repoSnapshot) { throw "'$Id' has no build record; run build-step.ps1 before dispatching the Builder." }
    $o = Get-AgentOutcome -Text $ReplyText -OfficeRoot $OfficeRoot -Id $Id -Agent 'builder' -Now $Now
    if ($o.Valid) {
        $to = if ($o.Outcome -ceq 'objection') { $o.ObjectionTo } else { 'office-manager' }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'builder' -To $to -Kind $o.Outcome -Body $o.Summary -Now $Now
    }

    $problems = @()
    $head = $null
    if ($o.Valid -and $o.Outcome -cin 'done', 'objection') {
        $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
        $cmp = Compare-OfficeRepoSnapshot -Repo $p.RepoPath -Before $build.repoSnapshot -After (Get-OfficeRepoSnapshot $p.RepoPath)
        if ($AcceptCloneChange) {
            $cmp = [pscustomobject]@{
                Problems = @()
                Notes = @($cmp.Notes) + @($cmp.Problems | ForEach-Object { "Accepted at my request as my own work: $_" })
            }
        }
        $problems += $cmp.Problems
        $wt = $build.worktree
        if (-not (Test-Path -LiteralPath $wt -PathType Container)) { $problems += "worktree '$wt' is missing" }
        else {
            $branch = & git -C $wt symbolic-ref --short -q HEAD 2>$null
            if ("$branch".Trim() -cne $build.branch) { $problems += "worktree is on '$("$branch".Trim())', not '$($build.branch)'" }
            $dirty = @(Get-OfficeWorktreeChanges $wt)
            if ($dirty.Count) { $problems += "worktree has uncommitted changes: $(($dirty | Select-Object -First 5) -join '; ')" }
            $head = @(Invoke-OfficeGit $wt @('rev-parse', 'HEAD'))[0]
            if ($o.Outcome -ceq 'done') {
                & git -C $wt merge-base --is-ancestor $build.baseCommit $head 2>$null
                if ($LASTEXITCODE -ne 0) { $problems += "HEAD $head does not contain the base commit $($build.baseCommit)" }
                elseif ($head -ceq $build.baseCommit) { $problems += 'no commit on top of the base commit' }
                elseif ($build.head -and $head -ceq $build.head) { $problems += "no new commit since the last tested build ($($build.head))" }
                else {
                    # Only the item's own change: what a merge of the base branch brought in is left out.
                    $diffBase = Get-OfficeBuildDiffBase -Item $s -Config $Config -Head $head
                    $hidden = @(Get-OfficeHiddenCharacters -Worktree $wt -Base $diffBase -Head $head)
                    if ($hidden.Count) {
                        $shown = @($hidden | Select-Object -First 5 | ForEach-Object { "$($_.File):$($_.Line) $($_.Code) ($($_.Name))" })
                        $more = if ($hidden.Count -gt 5) { " and $($hidden.Count - 5) more" } else { '' }
                        $problems += "the change adds characters nobody can see in a review; write them as escapes: $($shown -join '; ')$more"
                    }
                }
            }
            else {
                $expected = if ($build.head) { $build.head } else { $build.baseCommit }
                if ($head -cne $expected) { $problems += "an objecting Builder must not commit (HEAD $head, expected $expected)" }
            }
        }
        if ($o.Outcome -ceq 'objection') {
            $from = $s['returnedBy']
            if (-not $from -and $s['rework']) { $problems += "G2 #$($s['rework'].decision) is my own request for this rework; there is no report to object to" }
            elseif (-not $from) { $problems += 'nothing to object to: no report sent this work back' }
            elseif ($o.ObjectionTo -cne $from) { $problems += "objection_to must be $from, whose report sent the work back (got $($o.ObjectionTo))" }
            if ($s['fixRuling']) { $problems += "G2 #$($s['fixRuling'].decision) already ruled that the Builder fixes the $from's report" }
        }
    }

    $decision = $null
    if ($o.Valid -and $o.Outcome -cin 'done', 'objection' -and -not $problems.Count) {
        foreach ($note in $cmp.Notes) {
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'note' -Body $note -Now $Now
        }
        if ($o.Outcome -ceq 'done') {
            $build.head = $head
            $null = Set-StatusField $OfficeRoot $Id 'build' $build $Now
            foreach ($f in 'returnedBy', 'fixRuling', 'rework') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
            Move-OfficeLoopState $OfficeRoot $Id 'TESTING' 'tester' $Now
            $result = 'done'
            # SPEC §3.12 (T25): a baseline part whose command did not even run at the base means the test
            # command is broken; the Tester could not test anything. Blocked in TESTING, so -Resume (after
            # the command is fixed and the baseline re-run) goes straight to the Tester with this build.
            $bl = Get-OfficeBaselineRecord -Config $Config -ProjectPath $s.project -Base $build.baseCommit
            $notRun = @(if ($bl) { @($bl['parts']) | Where-Object { $_['status'] -ceq 'not-run' } | ForEach-Object { $_['name'] } })
            if ($notRun.Count) {
                $blockedWhy = "The test command does not run at the base commit (baseline part(s) not-run: $($notRun -join ', '); $($bl.recordPath)). Fix commands.test, re-run the baseline, then build-step.ps1 -Resume."
                Set-OfficeLoopBlocked $OfficeRoot $Id 'tester' $blockedWhy $Now
                $result = 'blocked'
            }
        }
        else {
            $null = Set-StatusField $OfficeRoot $Id 'builderObjection' $o.Summary $Now
            $div = Test-OfficeDivergence -Item $s -Agent 'builder' -Outcome 'objection' -ObjectionTo $o.ObjectionTo -Config $Config
            if ($div.Diverged) {
                $decision = Request-OfficeG2 $OfficeRoot $Id $div $o.Summary $Now
                $result = 'g2'
            }
            else {
                # Condition 2 needs both sides to insist: the Tester re-checks with the Builder's argument first.
                $null = Set-StatusField $OfficeRoot $Id 'testerDisputes' ([int]$(if ($s['testerDisputes']) { $s['testerDisputes'] } else { 0 }) + 1) $Now
                $null = Set-StatusField $OfficeRoot $Id 'returnedBy' $null $Now
                Move-OfficeLoopState $OfficeRoot $Id 'TESTING' 'tester' $Now
                $result = 'disputed'
            }
        }
        $reason = if ($result -ceq 'blocked') { $blockedWhy } else { $o.Summary }
    }
    else {
        $reason = if (-not $o.Valid) { $o.Summary }
                  elseif ($problems.Count) { "Builder said $($o.Outcome), but: $($problems -join '; ')" }
                  else { "Builder returned $($o.Outcome): $($o.Summary)" }
        Set-OfficeLoopBlocked $OfficeRoot $Id 'builder' $reason $Now
        $result = 'blocked'
    }
    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    [pscustomobject]@{
        Id = $Id; Result = $result; Reason = $reason; State = $after.state; Round = [int]$after.round; Valid = $o.Valid
        Head = $head; Problems = [string[]]$problems; Decision = $decision
    }
}

# Re-applies the Builder's saved implement reply after I confirm that the change to my own clone that
# blocked it was mine (for example I switched branches while the Builder ran). Only for a work item
# BLOCKED by the Builder that resumes to BUILDING, without a pending decision; the clone changes become
# thread notes, and every other check of Complete-OfficeImplement (worktree branch, clean, new commits)
# still applies, so a failing one blocks the item again. Run only when I ask.
function Resume-OfficeImplementAcceptingClone {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        [Parameter(Mandatory)][hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'BLOCKED' -or $s['blockedBy'] -cne 'builder' -or $s.resumeTo -cne 'BUILDING') {
        throw "A clone change can be accepted only for a work item BLOCKED by the Builder during BUILDING; '$Id' is $($s.state)$(if ($s['blockedBy']) { " (blocked by $($s['blockedBy']))" })."
    }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; rule on it first." }
    if ("$($s['blockedReason'])" -notmatch 'my clone at repoPath') { throw "'$Id' was not blocked by a change to my clone: $($s['blockedReason'])" }

    $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BUILDING' -Now $Now
    $null = Set-StatusField $OfficeRoot $Id 'blockedBy' $null $Now
    $null = Set-StatusField $OfficeRoot $Id 'blockedReason' $null $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'state' `
        -Body 'Resumed: BLOCKED -> BUILDING; the change to my clone was mine, re-applying the saved Builder reply.' -Now $Now
    Complete-OfficeImplement -OfficeRoot $OfficeRoot -Id $Id -ReplyText $ReplyText -Config $Config -AcceptCloneChange -Now $Now
}

# Parses the items of one '## <Section>' of a report: '### <Prefix>-<n>：<title>' headings, each followed
# by '- <field>：<value>' lines (full- or half-width colon). A section with no item must say 無.
# Returns { Items = @({ Id, Title, Fields }), Errors = @() }.
function Read-OfficeReportItems([string]$Text, [string]$Section, [string]$Prefix, [string[]]$Fields) {
    $items = [Collections.Generic.List[object]]::new()
    $errors = [Collections.Generic.List[string]]::new()
    $m = [regex]::Match($Text, '(?ms)^##[ \t]+' + [regex]::Escape($Section) + '[ \t]*\r?$(.*?)(?=^##[ \t]+[^#]|\z)')
    if (-not $m.Success) { $errors.Add("no ## $Section section"); return [pscustomobject]@{ Items = @(); Errors = @($errors) } }
    $body = $m.Groups[1].Value
    $blocks = [regex]::Matches($body, '(?ms)^###[ \t]+(?<id>[^\s：:]+)[ \t]*[：:]?[ \t]*(?<title>[^\r\n]*)\r?$(?<body>.*?)(?=^###[ \t]|\z)')
    if ($blocks.Count -eq 0) {
        $rest = ($body -split '\r?\n' | Where-Object { $_.Trim() }) -join ' '
        if ($rest.Trim() -cne '無') { $errors.Add("## $Section has no '### $Prefix-<n>' item; write 無 when there is none") }
    }
    $seen = @{}
    foreach ($b in $blocks) {
        $iid = $b.Groups['id'].Value
        if ($iid -cnotmatch "^$Prefix-\d+$") { $errors.Add("heading '$iid' must be $Prefix-<n>"); continue }
        if ($seen.ContainsKey($iid)) { $errors.Add("$iid appears more than once"); continue }
        $seen[$iid] = $true
        $field = @{}
        foreach ($name in $Fields) {
            # The value is on the same line, or (when the line ends at the colon) on the following lines
            # indented deeper than the field's own '-', e.g. a nested list; those lines are joined.
            $fm = [regex]::Match($b.Groups['body'].Value, "(?m)^(?<ind>[ \t]*)-[ \t]*$name[ \t]*[：:][ \t]*(?<v>[^\r\n]*?)[ \t]*(?<more>(?:\r?\n\k<ind>[ \t]+\S[^\r\n]*)*)(?=\r?$)")
            $value = if (-not $fm.Success) { '' }
                     elseif ($fm.Groups['v'].Value) { $fm.Groups['v'].Value }
                     else { (($fm.Groups['more'].Value -split '\r?\n' | ForEach-Object { $_.Trim() -replace '^-[ \t]*', '' } | Where-Object { $_ }) -join ' ') }
            if ($value.Trim()) { $field[$name] = ($value -replace '[`*]', '').Trim() } else { $errors.Add("${iid}: missing '- ${name}：'") }
        }
        $items.Add([pscustomobject]@{ Id = $iid; Title = $b.Groups['title'].Value.Trim(); Fields = $field })
    }
    [pscustomobject]@{ Items = @($items); Errors = @($errors) }
}

# Security findings (SPEC §5): '### F-<n>：<title>' with 嚴重度 / 位置 / 情境 / 建議修法.
# Returns { Findings = @({ Id, Title, Severity, Location }), Errors = @() }.
function Read-OfficeSecurityFindings([string]$Text) {
    $r = Read-OfficeReportItems $Text 'Findings' 'F' @('嚴重度', '位置', '情境', '建議修法')
    $errors = [Collections.Generic.List[string]]::new()
    foreach ($e in $r.Errors) { $errors.Add($e) }
    $findings = foreach ($i in $r.Items) {
        $sev = if ($i.Fields['嚴重度']) { $i.Fields['嚴重度'].ToLowerInvariant() } else { $null }
        if ($sev -and $sev -cnotin $script:Severities) { $errors.Add("$($i.Id): severity '$($i.Fields['嚴重度'])' is not one of $($script:Severities -join ', ')"); $sev = $null }
        [pscustomobject]@{ Id = $i.Id; Title = $i.Title; Severity = $sev; Location = $i.Fields['位置'] }
    }
    [pscustomobject]@{ Findings = @($findings); Errors = @($errors) }
}

# Reviewer items (SPEC §3.2 review-report.md): '### R-<n>：<title>' with 面向 / 判定 / 位置 / 說明 / 建議修法;
# 面向 is one of the five review axes, 判定 is 必須修 or 建議.
# Returns { Items = @({ Id, Title, Axis, Verdict, Location }), Errors = @() }.
function Read-OfficeReviewItems([string]$Text) {
    $r = Read-OfficeReportItems $Text '審查意見' 'R' @('面向', '判定', '位置', '說明', '建議修法')
    $errors = [Collections.Generic.List[string]]::new()
    foreach ($e in $r.Errors) { $errors.Add($e) }
    $items = foreach ($i in $r.Items) {
        $axis = $i.Fields['面向']; $verdict = $i.Fields['判定']
        if ($axis -and $axis -cnotin $script:ReviewAxes) { $errors.Add("$($i.Id): 面向 '$axis' is not one of $($script:ReviewAxes -join '、')"); $axis = $null }
        if ($verdict -and $verdict -cnotin $script:ReviewVerdicts) { $errors.Add("$($i.Id): 判定 '$verdict' must be 必須修 or 建議"); $verdict = $null }
        [pscustomobject]@{ Id = $i.Id; Title = $i.Title; Axis = $axis; Verdict = $verdict; Location = $i.Fields['位置'] }
    }
    [pscustomobject]@{ Items = @($items); Errors = @($errors) }
}

# Shared part of the Tester / Security / Reviewer results: the agent read the worktree only, so HEAD must
# still be the build that was handed to it and nothing may be left uncommitted in the worktree.
function Get-OfficeReadOnlyProblems([Collections.IDictionary]$Build) {
    $problems = @()
    $wt = $Build.worktree
    if (-not (Test-Path -LiteralPath $wt -PathType Container)) { return @("worktree '$wt' is missing") }
    $head = @(Invoke-OfficeGit $wt @('rev-parse', 'HEAD'))[0]
    if ($head -cne $Build.head) { $problems += "worktree HEAD moved from $($Build.head) to $head" }
    $dirty = @(Get-OfficeWorktreeChanges $wt)
    if ($dirty.Count) { $problems += "worktree has uncommitted changes: $(($dirty | Select-Object -First 5) -join '; ')" }
    $problems
}

# Applies a Tester (TESTING), Security (SEC_REVIEW) or Reviewer (REVIEW) reply. The report between the
# draft markers is saved as test-report.md / security-report.md / review-report.md. Outcomes:
#   done                              passed -> SEC_REVIEW / REVIEW / READY
#   objection (objection_to builder)  work to fix -> back to BUILDING (one more round); when that round is
#                                     over the limit, G2 (SPEC §3.3 condition 4) with the item in BUILDING
#   anything else, a missing or malformed report, an outcome that contradicts the findings / must-fix
#   items, or a changed worktree -> BLOCKED.
function Complete-OfficeLoopReview {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('tester', 'security', 'reviewer')][string]$Agent,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        [hashtable]$Config = @{ maxAutoRounds = 3 },
        [datetime]$Now = (Get-Date)
    )
    $state = @{ tester = 'TESTING'; security = 'SEC_REVIEW'; reviewer = 'REVIEW' }[$Agent]
    $next = $script:LoopNext[$Agent]
    $file = $script:LoopReports[$Agent]
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne $state) { throw "$Agent results need $state; '$Id' is $($s.state)." }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; the $Agent's result cannot be applied now." }
    $build = $s['build']
    if (-not $build -or -not $build.head) { throw "'$Id' has no committed build record." }
    $o = Get-AgentOutcome -Text $ReplyText -OfficeRoot $OfficeRoot -Id $Id -Agent $Agent -Now $Now
    $path = Join-Path (Get-WorkItemDir $OfficeRoot $Id) $file

    $problems = @()
    $items = @()
    $saved = $false
    if ($o.Valid) {
        $to = if ($o.Outcome -ceq 'objection') { $o.ObjectionTo } else { 'office-manager' }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From $Agent -To $to -Kind $o.Outcome -Body $o.Summary -Refs $file -Now $Now
        if ($o.Outcome -cin 'done', 'objection') {
            if ($o.Outcome -ceq 'objection' -and $o.ObjectionTo -cne 'builder') { $problems += "objection_to must be builder (got $($o.ObjectionTo))" }
            try {
                $report = Get-AgentDraft $ReplyText
                [IO.File]::WriteAllText($path, "$report`n", $script:Utf8NoBom)
                $saved = $true
                $sections = @{ tester = $script:TestReportSections; security = $script:SecurityReportSections; reviewer = $script:ReviewReportSections }[$Agent]
                $missing = @(Get-MissingSections $path $sections)
                if ($missing.Count) { $problems += "$file is missing sections: $($missing -join ', ')" }
                if ($Agent -ceq 'security') {
                    $parsed = Read-OfficeSecurityFindings $report
                    $problems += @($parsed.Errors)
                    $items = @($parsed.Findings | ForEach-Object { [ordered]@{ id = $_.Id; severity = $_.Severity; location = $_.Location; title = $_.Title } })
                    $blocking = @($parsed.Findings | Where-Object { $_.Severity -cin $script:BlockingSeverities })
                    if ($o.Outcome -ceq 'done' -and $blocking.Count) { $problems += "outcome is done but $(@($blocking.Id) -join ', ') is medium or above" }
                    if ($o.Outcome -ceq 'objection' -and -not $blocking.Count) { $problems += 'outcome is objection but no finding is medium or above' }
                }
                elseif ($Agent -ceq 'reviewer') {
                    $parsed = Read-OfficeReviewItems $report
                    $problems += @($parsed.Errors)
                    $items = @($parsed.Items | ForEach-Object { [ordered]@{ id = $_.Id; axis = $_.Axis; verdict = $_.Verdict; location = $_.Location; title = $_.Title } })
                    $mustFix = @($parsed.Items | Where-Object { $_.Verdict -ceq '必須修' })
                    if ($o.Outcome -ceq 'done' -and $mustFix.Count) { $problems += "outcome is done but $(@($mustFix.Id) -join ', ') is 必須修" }
                    if ($o.Outcome -ceq 'objection' -and -not $mustFix.Count) { $problems += 'outcome is objection but no item is 必須修' }
                }
            }
            catch { $problems += "no usable report in the reply: $($_.Exception.Message)" }
            $problems += @(Get-OfficeReadOnlyProblems $build)
        }
    }

    $decision = $null
    $manual = $null
    if ($o.Valid -and $o.Outcome -cin 'done', 'objection' -and -not $problems.Count) {
        if ($Agent -ceq 'tester') { $manual = Set-OfficeManualTest $OfficeRoot $Id $report $build.head $Now }
        if ($o.Outcome -ceq 'done') {
            if ($Agent -ceq 'tester') {
                foreach ($f in 'testerDisputes', 'builderObjection') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
            }
            Move-OfficeLoopState $OfficeRoot $Id $next $(if ($next -ceq 'READY') { 'user' } else { $script:LoopAgents[$next] }) $Now
            $result = 'done'
        }
        else {
            $div = Test-OfficeDivergence -Item $s -Agent $Agent -Outcome 'objection' -ObjectionTo 'builder' -Config $Config
            $null = Set-StatusField $OfficeRoot $Id 'returnedBy' $Agent $Now
            Move-OfficeLoopState $OfficeRoot $Id 'BUILDING' 'builder' $Now
            $result = 'returned'
            if ($div.Diverged) {
                $decision = Request-OfficeG2 $OfficeRoot $Id $div $o.Summary $Now
                $result = 'g2'
            }
        }
        $reason = $o.Summary
    }
    else {
        $reason = if (-not $o.Valid) { $o.Summary }
                  elseif ($problems.Count) { "$Agent reply not applied: $($problems -join '; ')" }
                  else { "$Agent returned $($o.Outcome): $($o.Summary)" }
        Set-OfficeLoopBlocked $OfficeRoot $Id $Agent $reason $Now
        $result = 'blocked'
    }
    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    [pscustomobject]@{
        Id = $Id; Agent = $Agent; Result = $result; Reason = $reason; State = $after.state; Round = [int]$after.round
        Valid = $o.Valid; ReportPath = $(if ($saved) { $path } else { $null }); Problems = [string[]]$problems
        Findings = @($items); Decision = $decision; ManualTest = $manual
    }
}

# Records my ruling on a G2 raised by the build loop and applies it:
#   divergence-<agent>  1 fix      stays BUILDING; the Builder gets the ruling with its feedback and may not
#                                  object to that report again
#                       2 accept   records a waiver (shown to every later agent) and moves on to where the
#                                  agent would have sent the work had it passed (READY needs this decision id)
#                       3 park     -> PARKED
#   round-limit         1 another  one more automatic round (extraRounds + 1); stays BUILDING
#                       2 park     -> PARKED
function Invoke-OfficeG2Ruling {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][int]$DecisionId,
        [Parameter(Mandatory)][int]$Choice,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $dir = Get-WorkItemDir $OfficeRoot $Id
    $d = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $dir 'decisions' "$DecisionId.json") | ConvertFrom-Json -AsHashtable -DateKind String
    if ($d.kind -cnotmatch '^(divergence-(tester|security|reviewer)|round-limit|base-moved)$') { throw "Decision #$DecisionId of '$Id' is not a build-loop G2 (kind '$($d.kind)')." }
    if ($s.pendingDecision -ne $DecisionId) { throw "Decision #$DecisionId is not the pending decision of '$Id'." }
    if ($s.state -cne 'BUILDING') { throw "'$Id' is $($s.state); a build-loop G2 ruling needs BUILDING." }
    if ($d.kind -ceq 'base-moved' -and ($null -eq $s['baseMove'] -or [int]$s['baseMove'].decision -ne $DecisionId)) {
        throw "Decision #$DecisionId of '$Id' has no matching baseMove record in status.json."
    }

    $option = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $DecisionId -Choice $Choice -Note $Note -Now $Now
    $park = ($d.kind -ceq 'round-limit' -and $Choice -eq 2) -or ($d.kind -cne 'round-limit' -and $Choice -eq 3)
    if ($park) {
        $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'PARKED' -Now $Now
    }
    elseif ($d.kind -ceq 'base-moved') {
        $mv = $s['baseMove']
        $null = Set-StatusField $OfficeRoot $Id 'baseMove' $null $Now
        if ($Choice -eq 1) {
            # Re-plan: the next /huddle-take dispatches the Builder in plan mode, which records a new planBase.
            $null = Set-StatusField $OfficeRoot $Id 'planBase' $null $Now
            $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BRIEFED' -DecisionId $DecisionId -Now $Now
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'state' `
                -Body "BUILDING -> BRIEFED (G2 #${DecisionId}: re-plan on $($mv.to); the plan read $($mv.from))$(if ($Note) { " ($Note)" })." -Now $Now
        }
        else {
            $null = Set-StatusField $OfficeRoot $Id 'planBase' $mv.to $Now
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'note' `
                -Body "G2 #${DecisionId}: keep the plan; the worktree starts from $($mv.to) although the plan read $($mv.from)$(if ($Note) { " ($Note)" })." -Now $Now
        }
    }
    elseif ($d.kind -ceq 'round-limit') {
        $null = Set-StatusField $OfficeRoot $Id 'extraRounds' ([int]$(if ($s['extraRounds']) { $s['extraRounds'] } else { 0 }) + 1) $Now
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'note' `
            -Body "G2 #${DecisionId}: one more automatic round allowed." -Now $Now
    }
    else {
        $other = $d.kind -replace '^divergence-', ''
        if ($Choice -eq 1) {
            $null = Set-StatusField $OfficeRoot $Id 'returnedBy' $other $Now
            $null = Set-StatusField $OfficeRoot $Id 'fixRuling' ([ordered]@{ decision = $DecisionId; note = $Note }) $Now
            foreach ($f in 'testerDisputes', 'builderObjection') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'note' `
                -Body "G2 #${DecisionId}: fix the $other's $($script:LoopReports[$other])$(if ($Note) { " ($Note)" })." -Refs $script:LoopReports[$other] -Now $Now
        }
        else {
            $waiver = [ordered]@{ from = $other; decision = $DecisionId; builderView = $s['builderObjection']; note = $Note; report = $script:LoopReports[$other] }
            $null = Set-StatusField $OfficeRoot $Id 'waivers' (@(if ($s['waivers']) { $s['waivers'] }) + $waiver) $Now
            foreach ($f in 'returnedBy', 'fixRuling', 'testerDisputes', 'builderObjection') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
            $to = $script:LoopNext[$other]
            $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State $to -DecisionId $DecisionId -Now $Now
            Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To $(if ($to -ceq 'READY') { 'user' } else { $script:LoopAgents[$to] }) -Kind 'state' `
                -Body "BUILDING -> $to (G2 #$DecisionId accepted the Builder's view; waiver recorded)." -Now $Now
        }
    }
    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    [pscustomobject]@{ Option = $option; State = $after.state }
}

# --- Rework from READY (SPEC §3.3) ----------------------------------------------------------------
#
# READY means every reviewing agent passed, but their reports may still hold things I want done before
# delivery (Reviewer 建議, Security low findings). Only I can ask for that: this records a G2 decision of
# kind `rework` together with my ruling (the request is the ruling, so nothing is left pending and no
# card is pushed), and moves READY -> BUILDING with that decision id. The Builder gets the ruling's note
# as its feedback and may not object; the Tester, Security and the Reviewer then check the new build as
# in any other round. The round counts; when it would be over the automatic limit, the extra round is
# allowed with it (I asked for this one).
function Start-OfficeRework {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        # What the Builder has to address, on one line (e.g. 'R-1, R-4 of review-report.md; F-1 of security-report.md').
        [Parameter(Mandatory)][string]$Note,
        [Parameter(Mandatory)][hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'READY') { throw "A rework starts from READY; '$Id' is $($s.state)." }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; rule on it first." }
    $Note = "$Note".Trim()
    if (-not $Note) { throw 'A rework needs a note that says what the Builder has to address.' }
    if ($Note -match '[\r\n]') { throw 'The rework note must be a single line.' }
    $build = $s['build']
    if (-not $build -or -not $build.head) { throw "'$Id' is READY but has no committed build record." }

    $ref = "$($s.project)#$($s.iid)"
    $n = New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind 'rework' `
        -Question "G2: send $ref back from READY to the Builder before delivery?" `
        -Options @(
            'Rework: the Builder addresses what the note lists (back to BUILDING; the Tester, Security and the Reviewer check the new build)',
            'Keep it READY'
        ) `
        -Context "Raised and ruled in one step at my request (rework.ps1). Reviewed build: $($build.head) on $($build.branch). Reports: test-report.md, security-report.md, review-report.md." `
        -Now $Now
    $null = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $n -Choice 1 -Note $Note -Now $Now

    foreach ($f in 'returnedBy', 'fixRuling', 'testerDisputes', 'builderObjection') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
    $null = Set-StatusField $OfficeRoot $Id 'rework' ([ordered]@{ decision = $n; note = $Note; fromHead = $build.head }) $Now
    $after = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BUILDING' -DecisionId $n -Now $Now
    $over = [int]$after.round - (Get-OfficeRoundLimit $after $Config)
    if ($over -gt 0) {
        $null = Set-StatusField $OfficeRoot $Id 'extraRounds' ([int]$(if ($after['extraRounds']) { $after['extraRounds'] } else { 0 }) + $over) $Now
    }
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'state' `
        -Body "READY -> BUILDING (round $($after.round); G2 #$n rework): $Note" -Refs "decisions/$n.md" -Now $Now
    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    [pscustomobject]@{ Id = $Id; Decision = $n; State = $after.state; Round = [int]$after.round; Note = $Note }
}

# A rework the Builder could not do (it returned blocked, e.g. the note asks for something outside its
# rules) can be changed or withdrawn by me, but only while nothing has happened to the reviewed build:
# the item is BLOCKED by the Builder during my rework, and the worktree is still clean at the head the
# rework started from. Returns the status, or throws why the rework cannot be changed.
function Assert-OfficeReworkChangeable([string]$OfficeRoot, [string]$Id) {
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $rework = $s['rework']
    if (-not $rework) { throw "'$Id' has no rework in progress; a new rework starts from READY." }
    if ($s.state -cne 'BLOCKED' -or $s['blockedBy'] -cne 'builder' -or $s.resumeTo -cne 'BUILDING') {
        throw "The rework of '$Id' can only be changed or withdrawn while the Builder has it BLOCKED; it is $($s.state)."
    }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; rule on it first." }
    $build = $s['build']
    $wt = if ($build) { $build.worktree }
    if (-not $wt -or -not (Test-Path -LiteralPath $wt -PathType Container)) { throw "The worktree of '$Id' is missing." }
    $head = @(Invoke-OfficeGit $wt @('rev-parse', 'HEAD'))[0]
    if ($head -cne $rework.fromHead) { throw "The worktree of '$Id' moved since the rework started ($($rework.fromHead) -> $head); the rework cannot be changed." }
    $dirty = @(Get-OfficeWorktreeChanges $wt)
    if ($dirty.Count) { throw "The worktree of '$Id' has uncommitted changes: $(($dirty | Select-Object -First 5) -join '; ')." }
    $s
}

# Replaces the note of a rework the Builder blocked on (rework.ps1 on a BLOCKED item): a new G2
# decision of kind `rework` records the new note as my ruling, it becomes the Builder's feedback, and
# the item resumes to BUILDING. Resuming from a hold is not a new round.
function Update-OfficeRework {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $Note = "$Note".Trim()
    if (-not $Note) { throw 'A rework needs a note that says what the Builder has to address.' }
    if ($Note -match '[\r\n]') { throw 'The rework note must be a single line.' }
    $s = Assert-OfficeReworkChangeable $OfficeRoot $Id
    $old = $s['rework']

    $ref = "$($s.project)#$($s.iid)"
    $n = New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind 'rework' `
        -Question "G2: change what the Builder addresses in the rework of ${ref}?" `
        -Options @(
            'Rework with the new note (replaces the note of the earlier rework decision; back to BUILDING)',
            'Keep the earlier note'
        ) `
        -Context "Raised and ruled in one step at my request (rework.ps1 on a BLOCKED item). Replaces G2 #$($old.decision) ($($old.note)). Reviewed build: $($old.fromHead)." `
        -Now $Now
    $null = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $n -Choice 1 -Note $Note -Now $Now

    $null = Set-StatusField $OfficeRoot $Id 'rework' ([ordered]@{ decision = $n; note = $Note; fromHead = $old.fromHead }) $Now
    foreach ($f in 'blockedBy', 'blockedReason') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
    $after = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BUILDING' -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'state' `
        -Body "BLOCKED -> BUILDING (round $($after.round); G2 #$n replaces the rework note of G2 #$($old.decision)): $Note" -Refs "decisions/$n.md" -Now $Now
    [pscustomobject]@{ Id = $Id; Decision = $n; State = $after.state; Round = [int]$after.round; Note = $Note }
}

# Withdraws a rework the Builder blocked on (rework.ps1 -Withdraw): the reviewed build is unchanged, so
# its reports still hold and the item goes back to READY with a G2 decision of kind `rework-withdrawn`.
# The round of the rework stays counted.
function Stop-OfficeRework {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $Note = "$Note".Trim()
    if ($Note -match '[\r\n]') { throw 'The note must be a single line.' }
    $s = Assert-OfficeReworkChangeable $OfficeRoot $Id
    $old = $s['rework']

    $ref = "$($s.project)#$($s.iid)"
    $n = New-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -Gate 'G2' -Kind 'rework-withdrawn' `
        -Question "G2: withdraw the rework of $ref and return it to READY?" `
        -Options @(
            'Withdraw: back to READY with the reviewed build and its reports unchanged',
            'Keep the rework'
        ) `
        -Context "Raised and ruled in one step at my request (rework.ps1 -Withdraw). Withdraws G2 #$($old.decision) ($($old.note)). Reviewed build: $($old.fromHead), unchanged." `
        -Now $Now
    $null = Resolve-OfficeDecision -OfficeRoot $OfficeRoot -Id $Id -DecisionId $n -Choice 1 -Note $Note -Now $Now

    foreach ($f in 'rework', 'blockedBy', 'blockedReason') { $null = Set-StatusField $OfficeRoot $Id $f $null $Now }
    $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'BUILDING' -Now $Now
    $after = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'READY' -DecisionId $n -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'state' `
        -Body "BLOCKED -> READY (G2 #$n withdraws the rework of G2 #$($old.decision); build $($old.fromHead) unchanged)$(if ($Note) { ": $Note" })" -Refs "decisions/$n.md" -Now $Now
    [pscustomobject]@{ Id = $Id; Decision = $n; State = $after.state; Round = [int]$after.round; Note = $Note }
}

# --- Branch rename (SPEC §3.6) --------------------------------------------------------------------
#
# The worktree branch starts as huddle/<iid>-<slug>. A target repo may require its own branch names
# (e.g. fix/issue-<id>-<slug>), and the push and MR commands of the delivery use the name in the build
# record, so the rename has to happen here: the local branch is renamed in the worktree
# (`git branch -m`, nothing is pushed) and `build.branch` follows. Allowed between BUILDING and READY,
# while no agent is running on the work item and before anything was pushed. Local git only; whether
# origin has the new name is judged from the remote-tracking refs as last fetched.
function Rename-OfficeBranch {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cnotin $script:BuildStates) { throw "The branch can be renamed between BUILDING and READY; '$Id' is $($s.state)." }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; rule on it first." }
    $build = $s['build']
    if (-not $build -or -not $build.branch) { throw "'$Id' has no worktree yet; there is no branch to rename." }
    $old = [string]$build.branch
    $Branch = "$Branch".Trim()
    if ($Branch -ceq $old) { throw "The branch of '$Id' is already '$old'." }

    $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
    $repo = $p.RepoPath
    & git -C $repo check-ref-format --branch $Branch 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "'$Branch' is not a valid branch name." }
    if ($Branch -ceq $p.Project.baseBranch) { throw "'$Branch' is the base branch of '$($s.project)'." }
    if (Test-OfficeGitRef $repo "refs/heads/$Branch") { throw "Branch '$Branch' already exists in '$repo'." }
    if (Test-OfficeGitRef $repo "refs/remotes/origin/$Branch") { throw "origin already has a branch '$Branch' (as last fetched)." }
    if (Test-OfficeGitRef $repo "refs/remotes/origin/$old") { throw "'$old' was already pushed to origin; renaming it locally would leave the pushed branch behind." }

    $wt = $build.worktree
    if (-not (Test-Path -LiteralPath $wt -PathType Container)) { throw "worktree '$wt' is missing." }
    $current = & git -C $wt symbolic-ref --short -q HEAD 2>$null
    if ("$current".Trim() -cne $old) { throw "worktree '$wt' is on '$("$current".Trim())', not '$old'." }

    $null = Invoke-OfficeGit $wt @('branch', '-m', $old, $Branch)
    $build.branch = $Branch
    $null = Set-StatusField $OfficeRoot $Id 'build' $build $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'note' `
        -Body "Branch renamed: $old -> $Branch (local only; nothing pushed)." -Refs $wt -Now $Now
    [pscustomobject]@{ Id = $Id; From = $old; Branch = $Branch; Worktree = $wt; State = $s.state }
}

# Abandons a work item that will not be built (for example its issue was closed another way):
# records `abandonedAt` in status.json, so the item no longer holds a build slot (Get-OfficeActiveBuilds),
# can no longer change state, and is no longer briefed, planned or given G1. Accepted: a PARKED item,
# or one that was never built (NEW, BRIEFED, PLANNED, or BLOCKED from one of those). Never with a
# pending decision, and only once its worktree is gone, so no build is left behind unseen. The state
# itself stays as it was; abandonedAt is the marker. Removes nothing itself; local only.
function Stop-OfficeWorkItem {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s['abandonedAt']) { throw "'$Id' was already abandoned at $($s['abandonedAt'])." }
    if ($s.state -cne 'PARKED' -and -not (Test-OfficeNeverBuilt $s)) {
        throw "Only a PARKED work item, or one never built (NEW, BRIEFED, PLANNED, or BLOCKED from one of those), can be abandoned; '$Id' is $($s.state)$(if ($s.resumeTo) { " (from $($s.resumeTo))" })."
    }
    if ($null -ne $s.pendingDecision) { throw "Decision #$($s.pendingDecision) of '$Id' is pending; rule on it first." }
    $build = $s['build']
    $wt = if ($build) { [string]$build.worktree } else { '' }
    if ($wt -and (Test-Path -LiteralPath $wt)) { throw "worktree '$wt' still exists; remove it before abandoning '$Id'." }

    $note = "$Note".Trim() -replace '\s+', ' '
    $after = Set-StatusField $OfficeRoot $Id 'abandonedAt' (Format-Timestamp $Now) $Now
    $while = if ($s.state -cin $script:HoldStates) { "$($s.state) (was $($s.resumeTo))" } else { $s.state }
    $what = if ($s.state -ceq 'PARKED') { 'it no longer holds a build slot' } else { 'it will not be briefed, planned or built' }
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'note' `
        -Body "Abandoned while $while; $what.$(if ($note) { " $note" })" -Now $Now
    [pscustomobject]@{ Id = $Id; State = $after.state; ResumeTo = $after.resumeTo; AbandonedAt = $after['abandonedAt'] }
}

# Whether a work item never reached BUILDING: NEW, BRIEFED, PLANNED, or BLOCKED from one of those.
# (PARKED from one of those is left out: a parked item is already out of the way.)
function Test-OfficeNeverBuilt($Status) {
    ($Status.state -cin $script:BriefStates) -or ($Status.state -ceq 'BLOCKED' -and $Status.resumeTo -cin $script:BriefStates)
}

# Refuses to brief, plan or raise G1 for an abandoned work item (Stop-OfficeWorkItem).
function Assert-OfficeNotAbandoned($Status) {
    if ($Status['abandonedAt']) { throw "'$($Status.id)' was abandoned at $($Status['abandonedAt']); it is not briefed, planned or built any more." }
}

# --- Delivery (T15, SPEC §3.3 READY -[G3]-> DELIVERED, §3.10) -------------------------------------
#
# The Builder writes the MR draft (gitlab-mr template) and returns it between the draft markers; these
# functions check and save it, and print the exact push and MR (`glab api --method POST`) commands. Those two commands
# are run by the Office Manager as they are, so the harness asks me before each (G3); nothing here
# pushes or writes to GitLab. The MR is opened with my account (gitlab-mr G3) and its description
# starts with the A1 line. Labels must already exist (L1, L2): Huddle never creates one.

$script:A1Line = '> 🤖 AI 起草，開發者已確認'

# Saved by Get-OfficeDeliveryInput so the draft is checked against the labels GitLab had at that time.
function Get-DeliveryContextPath([string]$OfficeRoot, [string]$Id) { Join-Path (Get-WorkItemDir $OfficeRoot $Id) 'delivery.json' }

# Input for the Builder's mr-draft run (state READY). -Labels are the project's existing label names
# (including inherited ones) and -OpenMrs the open MRs whose source branch is the work item's branch,
# both read from GitLab by the caller. An open MR already there means gitlab-mr G2 (update, do not
# open another): action existing-mr, nothing is dispatched.
#   action  run-agent | existing-mr | none
function Get-OfficeDeliveryInput {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [AllowEmptyCollection()][string[]]$Labels = @(),
        [AllowEmptyCollection()][object[]]$OpenMrs = @(),
        [string]$Note,
        # Saved in delivery.json: the MR command names the host instead of letting glab infer it.
        [string]$GitLabHost,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $workDir = Get-WorkItemDir $OfficeRoot $Id
    $out = [ordered]@{ ok = $true; action = 'none'; reason = $null; id = $Id; state = $s.state; project = $s.project; iid = $s.iid; workDir = $workDir }
    if ($s.state -cne 'READY') {
        $out.reason = "Delivery starts from READY; '$Id' is $($s.state)."
        return $out
    }
    $build = $s['build']
    if (-not $build -or -not $build.head) { throw "'$Id' is READY but has no committed build record." }
    $mrs = @($OpenMrs | Where-Object { $_ })
    if ($mrs.Count) {
        $out.action = 'existing-mr'
        $out.reason = "Branch $($build.branch) already has an open MR: $(@($mrs | ForEach-Object { "!$($_.iid) $($_.web_url)" }) -join ', '). Update it instead of opening another (gitlab-mr G2)."
        $out.existingMrs = @($mrs | ForEach-Object { [ordered]@{ iid = $_.iid; url = $_.web_url } })
        return $out
    }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
    if (-not $GitLabHost) { throw "Get-OfficeDeliveryInput needs -GitLabHost to prepare '$Id' for delivery." }
    $context = [ordered]@{ labels = @($Labels); branch = $build.branch; head = $build.head; gitlabHost = $GitLabHost; at = (Format-Timestamp $Now) }
    [IO.File]::WriteAllText((Get-DeliveryContextPath $OfficeRoot $Id), ($context | ConvertTo-Json -Depth 4), $script:Utf8NoBom)

    $out.action = 'run-agent'
    $out.agent = 'builder'
    $out.builderMode = 'mr-draft'
    $out.replyFile = Join-Path $workDir 'replies' "builder-$($Now.ToString('yyyyMMdd-HHmmss')).md"
    $out.title = $s.title
    $out.webUrl = $s.webUrl
    $out.planPath = Join-Path $workDir 'plan.md'
    $out.briefPath = Join-Path $workDir 'brief.md'
    $out.threadPath = Join-Path $workDir 'thread.md'
    $out.reports = [ordered]@{
        test = Join-Path $workDir 'test-report.md'; security = Join-Path $workDir 'security-report.md'; review = Join-Path $workDir 'review-report.md'
    }
    $out.mrDraftPath = Join-Path $workDir 'mr-draft.md'
    $out.repoPath = $p.RepoPath
    $out.baseBranch = $p.Project.baseBranch
    $out.worktree = [ordered]@{
        path = $build.worktree; branch = $build.branch; baseCommit = $build.baseCommit
        diffBase = (Get-OfficeBuildDiffBase -Item $s -Config $Config -Head $build.head); head = $build.head
    }
    $out.waivers = @(if ($s['waivers']) { $s['waivers'] })
    $out.availableLabels = @($Labels)
    $out.a1Line = $script:A1Line
    $out.revisionNote = if ($Note) { $Note } else { $null }
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'builder' -Kind 'assign' `
        -Body "MR draft requested for $($build.branch)$(if ($Note) { " (revise: $Note)" })." -Refs 'mr-draft.md' -Now $Now
    $out
}

# Splits mr-draft.md: a front matter block ('---' / 'title: …' / 'labels: a, b' / '---') and the body.
function ConvertFrom-OfficeMrDraft([string]$Text) {
    $m = [regex]::Match($Text, '(?s)\A---[ \t]*\r?\n(?<fm>.*?)\r?\n---[ \t]*(\r?\n|\z)(?<body>.*)\z')
    if (-not $m.Success) { throw "the draft must start with a front matter block: '---', 'title: …', 'labels: …', '---'" }
    $title = $null; $labels = $null
    foreach ($line in ($m.Groups['fm'].Value -split '\r?\n')) {
        if (-not $line.Trim()) { continue }
        if ($line -match '^title:[ \t]*(?<v>.*)$') { $title = $Matches.v.Trim() }
        elseif ($line -match '^labels:[ \t]*(?<v>.*)$') { $labels = @($Matches.v -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
        else { throw "unknown front matter line '$line' (only title and labels)" }
    }
    if ($null -eq $title) { throw "the front matter has no 'title:' line" }
    if ($null -eq $labels) { throw "the front matter has no 'labels:' line (leave it empty for no labels)" }
    [pscustomobject]@{ Title = $title; Labels = [string[]]@($labels); Body = $m.Groups['body'].Value.Trim("`r", "`n") }
}

# Bash single-quoted word (the Office Manager runs the commands with the Bash tool).
function ConvertTo-BashWord([string]$Value) { "'" + ($Value -replace "'", "'\''") + "'" }

# Applies the Builder's mr-draft reply (state READY; never changes the state). Checks: the reply is done
# and has one draft; the front matter has a one-line title and only labels from delivery.json; the
# body's first line is exactly the A1 line and it closes the issue (`Closes #<iid>`). Saves mr-draft.md
# (as returned) and mr-body.md (the body, for --description). Returns the push and MR commands.
function Complete-OfficeMrDraft {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ReplyText,
        [Parameter(Mandatory)][hashtable]$Config,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'READY') { throw "The MR draft is written in READY; '$Id' is $($s.state)." }
    $ctxPath = Get-DeliveryContextPath $OfficeRoot $Id
    if (-not (Test-Path -LiteralPath $ctxPath)) { throw "'$Id' has no delivery.json; run deliver-prep.ps1 first." }
    $ctx = Get-Content -Raw -Encoding utf8 -LiteralPath $ctxPath | ConvertFrom-Json -AsHashtable -DateKind String
    $build = $s['build']
    $dir = Get-WorkItemDir $OfficeRoot $Id
    $o = Get-AgentOutcome -Text $ReplyText -OfficeRoot $OfficeRoot -Id $Id -Agent 'builder' -Now $Now
    if ($o.Valid) {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'builder' -To 'office-manager' -Kind $o.Outcome -Body $o.Summary -Refs 'mr-draft.md' -Now $Now
    }

    $problems = @()
    if (-not $ctx['gitlabHost']) { $problems += 'delivery.json has no gitlabHost; run deliver-prep.ps1 again' }
    $draft = $null
    if ($o.Valid -and $o.Outcome -ceq 'done') {
        try {
            $text = Get-AgentDraft $ReplyText
            $draft = ConvertFrom-OfficeMrDraft $text
            if (-not $draft.Title -or $draft.Title.Length -gt 255) { $problems += 'title must be 1 to 255 characters' }
            if ($draft.Title -match '[\r\n]') { $problems += 'title must be one line' }
            $known = @($ctx.labels)
            foreach ($l in $draft.Labels) {
                if ($l -cnotin $known) { $problems += "label '$l' does not exist in $($s.project); Huddle never creates labels (L1, L2)" }
            }
            $first = @($draft.Body -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1)
            if (-not $first.Count -or $first[0].Trim() -cne $script:A1Line) { $problems += "the description must start with the line '$($script:A1Line)' (A1)" }
            if ($draft.Body -cnotmatch "(?m)^Closes #$($s.iid)\b") { $problems += "the description must close the issue with a line 'Closes #$($s.iid)'" }
            if ($ctx.head -cne $build.head) { $problems += "the build changed since deliver-prep ($($ctx.head) -> $($build.head)); run it again" }
            if (-not $problems.Count) {
                [IO.File]::WriteAllText((Join-Path $dir 'mr-draft.md'), "$text`n", $script:Utf8NoBom)
                [IO.File]::WriteAllText((Join-Path $dir 'mr-body.md'), "$($draft.Body)`n", $script:Utf8NoBom)
            }
        }
        catch { $problems += "no usable MR draft in the reply: $($_.Exception.Message)" }
    }

    $result = 'blocked'
    $commands = $null
    if ($o.Valid -and $o.Outcome -ceq 'done' -and -not $problems.Count) {
        $result = 'done'
        $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
        $wt = $build.worktree -replace '\\', '/'
        $body = (Join-Path $dir 'mr-body.md') -replace '\\', '/'
        # The MR is opened with `glab api`, not `glab mr create`: mr create resolves the source project from
        # the git remote of the directory it runs in (my own clone), adds a remote there and fetches into
        # it. The API call names the host and the project, uses no :placeholders and runs no git.
        # -f sends every value as a plain string; `--method POST` first so settings.json can ask on it.
        $endpoint = "projects/$([uri]::EscapeDataString($s.project))/merge_requests"
        $mr = "glab api --method POST --hostname $(ConvertTo-BashWord $ctx.gitlabHost) $(ConvertTo-BashWord $endpoint)" +
            " -f $(ConvertTo-BashWord "source_branch=$($build.branch)") -f $(ConvertTo-BashWord "target_branch=$($p.Project.baseBranch)")" +
            " -f $(ConvertTo-BashWord "title=$($draft.Title)") -f `"description=`$(cat $(ConvertTo-BashWord $body))`""
        if ($draft.Labels.Count) { $mr += " -f $(ConvertTo-BashWord "labels=$($draft.Labels -join ',')")" }
        $commands = [ordered]@{
            # No -u: setting an upstream would write to my clone's git config.
            push = "git -C $(ConvertTo-BashWord $wt) push origin $(ConvertTo-BashWord $build.branch)"
            mrCreate = $mr
        }
        $reason = $o.Summary
    }
    else {
        $reason = if (-not $o.Valid) { $o.Summary } elseif ($problems.Count) { "MR draft not accepted: $($problems -join '; ')" } else { "Builder returned $($o.Outcome): $($o.Summary)" }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'note' -Body "mr-draft.md not ready: $reason" -Now $Now
    }
    [pscustomobject]@{
        Id = $Id; Result = $result; Reason = $reason; State = $s.state; Valid = $o.Valid; Problems = [string[]]$problems
        Title = if ($draft) { $draft.Title } else { $null }; Labels = if ($draft) { $draft.Labels } else { [string[]]@() }
        DraftPath = Join-Path $dir 'mr-draft.md'; BodyPath = Join-Path $dir 'mr-body.md'; Commands = $commands
    }
}

# Records the opened MR (read back from GitLab by the caller) and moves READY -> DELIVERED, which frees
# the build slot. -Mr is the one open MR from the work item's branch; -IssueUpdatedAt is the issue's
# updated_at read after the MR was opened ('Closes #n' touches the issue), stored so /huddle-tick does
# not take Huddle's own MR for an edit of the issue (SPEC §3.8).
function Complete-OfficeDelivery {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [AllowEmptyCollection()][object[]]$OpenMrs = @(),
        [string]$IssueUpdatedAt,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'READY') { throw "Delivery completes from READY; '$Id' is $($s.state)." }
    $build = $s['build']
    $mrs = @($OpenMrs | Where-Object { $_ -and $_.source_branch -ceq $build.branch })
    if ($mrs.Count -ne 1) { throw "Expected exactly one open MR from $($build.branch), found $($mrs.Count). Nothing was recorded." }
    $mr = $mrs[0]
    if ($mr.sha -and $mr.sha -cne $build.head) { throw "MR !$($mr.iid) is at $($mr.sha), not the reviewed build $($build.head). Nothing was recorded." }
    $null = Set-StatusField $OfficeRoot $Id 'mr' ([ordered]@{ iid = $mr.iid; url = $mr.web_url; sha = $mr.sha; at = (Format-Timestamp $Now) }) $Now
    if ($IssueUpdatedAt) { $null = Set-OfficeIssueUpdatedAt -OfficeRoot $OfficeRoot -Id $Id -IssueUpdatedAt $IssueUpdatedAt -Now $Now }
    $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $Id -State 'DELIVERED' -Now $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'state' `
        -Body "READY -> DELIVERED: MR !$($mr.iid) opened." -Refs $mr.web_url -Now $Now
    $after = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    [pscustomobject]@{ Id = $Id; State = $after.state; MrIid = $mr.iid; MrUrl = $mr.web_url }
}

# --- After delivery (T20, SPEC §3.11): what became of the MR -----------------------------------------

# Records one read of a delivered work item's MR in status.json (`mr.state`, `mr.mergedAt`,
# `mr.pipeline`, `mr.checkedAt`) and notes a change in thread.md. The work item stays DELIVERED.
# The MR was open when it was delivered, so a first read that finds it open with a pipeline that
# did not fail is not a change. Returns what changed, for /huddle-tick's report.
function Set-OfficeMrStatus {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('opened', 'merged', 'closed', 'locked')][string]$State,
        [string]$MergedAt,
        [string]$Pipeline,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cne 'DELIVERED') { throw "MR status is tracked for DELIVERED work items; '$Id' is $($s.state)." }
    $old = $s['mr']
    if ($null -eq $old -or $null -eq $old['iid']) { throw "Work item '$Id' has no recorded MR." }

    $fromState = if ($old['state']) { [string]$old['state'] } else { 'opened' }
    $fromPipeline = if ($old['pipeline']) { [string]$old['pipeline'] } else { $null }
    $toPipeline = if ($Pipeline) { $Pipeline } else { $null }
    $stateChanged = $fromState -cne $State
    $pipelineChanged = $State -ceq 'opened' -and $fromPipeline -cne $toPipeline -and
        ($null -ne $fromPipeline -or $toPipeline -ceq 'failed')

    $new = [ordered]@{}
    foreach ($k in $old.Keys) { $new[$k] = $old[$k] }
    $new.state = $State
    $new.mergedAt = if ($MergedAt) { $MergedAt } else { $null }
    $new.pipeline = $toPipeline
    $new.checkedAt = Format-Timestamp $Now
    $null = Set-StatusField $OfficeRoot $Id 'mr' $new $Now

    if ($stateChanged -or $pipelineChanged) {
        $body = if ($stateChanged) { "MR !$($old['iid']) $fromState -> $State." }
        else { "MR !$($old['iid']) pipeline $(if ($fromPipeline) { $fromPipeline } else { 'none' }) -> $(if ($toPipeline) { $toPipeline } else { 'none' })." }
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'state' `
            -Body $body -Refs $old['url'] -Now $Now
    }
    [pscustomobject]@{
        Id = $Id; Mr = $old['iid']; Changed = ($stateChanged -or $pipelineChanged)
        From = $fromState; To = $State; PipelineFrom = $fromPipeline; Pipeline = $toPipeline
    }
}

# --- Waiting for another MR (T21, SPEC §3.11) ---------------------------------------------------------
#
# status.json `waitsFor`: [{ kind: 'mr-merged', project, iid, note, addedAt, metAt, mrState }].
# A wait is unmet while `metAt` is null. While a work item has an unmet wait, /huddle-tick does not
# brief it and /huddle-take does not start it; nothing else looks at waits.

function Format-OfficeMrRef($Wait) { "$($Wait['project'])!$($Wait['iid'])" }

function Get-OfficeUnmetWaits {
    param([Parameter(Mandatory)][Collections.IDictionary]$Item)
    , @(@($Item['waitsFor']) | Where-Object { $_ -and -not $_['metAt'] })
}

function Add-OfficeWait {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][int]$Iid,
        [string]$Note,
        [datetime]$Now = (Get-Date)
    )
    if ($Note -match '[\r\n]') { throw 'The note must be a single line.' }
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    if ($s.state -cnotin $script:BriefStates) {
        throw "A work item can wait for an MR only before it is built (NEW, BRIEFED, PLANNED); '$Id' is $($s.state)."
    }
    $waits = @(@($s['waitsFor']) | Where-Object { $_ })
    $same = @($waits | Where-Object { -not $_['metAt'] -and $_['project'] -ceq $Project -and [int]$_['iid'] -eq $Iid })
    if ($same.Count) { return [pscustomobject]@{ Id = $Id; Added = $false; Wait = $same[0] } }
    $wait = [ordered]@{
        kind = 'mr-merged'; project = $Project; iid = $Iid; note = $(if ($Note) { $Note } else { $null })
        addedAt = (Format-Timestamp $Now); metAt = $null; mrState = $null
    }
    $null = Set-StatusField $OfficeRoot $Id 'waitsFor' @($waits + $wait) $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'wait' `
        -Body "Waits for $(Format-OfficeMrRef $wait) to be merged.$(if ($Note) { " $Note" })" -Now $Now
    [pscustomobject]@{ Id = $Id; Added = $true; Wait = $wait }
}

# Drops every unmet wait; waits that were met stay as history. Returns how many were dropped.
function Clear-OfficeWaits {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $unmet = Get-OfficeUnmetWaits $s
    if ($unmet.Count -eq 0) { return 0 }
    $kept = @(@($s['waitsFor']) | Where-Object { $_ -and $_['metAt'] })
    $null = Set-StatusField $OfficeRoot $Id 'waitsFor' $kept $Now
    Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'user' -To 'office-manager' -Kind 'wait' `
        -Body "No longer waits for $(($unmet | ForEach-Object { Format-OfficeMrRef $_ }) -join ', ')." -Now $Now
    $unmet.Count
}

# Records one read of an MR that a work item waits for. 'merged' meets the wait; any other state is
# kept as `mrState` (a closed MR is shown as a warning). Returns whether the wait was met by this read.
function Set-OfficeWaitStatus {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][int]$Iid,
        [Parameter(Mandatory)][string]$MrState,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $waits = @(@($s['waitsFor']) | Where-Object { $_ })
    $met = $false
    $changed = $false
    foreach ($w in $waits) {
        if ($w['metAt'] -or $w['project'] -cne $Project -or [int]$w['iid'] -ne $Iid) { continue }
        if ($w['mrState'] -cne $MrState) { $w['mrState'] = $MrState; $changed = $true }
        if ($MrState -ceq 'merged') { $w['metAt'] = Format-Timestamp $Now; $met = $true }
    }
    if (-not $changed) { return [pscustomobject]@{ Id = $Id; Met = $false; Remaining = (Get-OfficeUnmetWaits $s).Count } }
    $after = Set-StatusField $OfficeRoot $Id 'waitsFor' $waits $Now
    if ($met) {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'wait' `
            -Body "$Project!$Iid was merged; the work item no longer waits for it." -Now $Now
    }
    elseif ($MrState -ceq 'closed') {
        Add-OfficeThreadEntry -OfficeRoot $OfficeRoot -Id $Id -From 'office-manager' -To 'user' -Kind 'wait' `
            -Body "$Project!$Iid was closed without being merged; the work item still waits for it." -Now $Now
    }
    [pscustomobject]@{ Id = $Id; Met = $met; Remaining = (Get-OfficeUnmetWaits $after).Count }
}

# --- Retention (T17, SPEC §3.7: DELIVERED -(retentionDays)-> PURGED) ---------------------------------
#
# Run by /huddle-tick. A work item DELIVERED for at least `retentionDays` is purged: its worktree is
# removed, its local branch deleted when a copy exists elsewhere (the same branch on origin, or its tip
# already contained in origin/<baseBranch>), and office/work/<id>/ deleted. A worktree with uncommitted
# changes stops the purge for that item (nothing is touched; the item keeps a `purgeWarning` that
# /huddle shows). With a vault configured (SPEC §3.15) the item's page is written there first, and a
# failed export stops the purge for that item in the same way. Everything is local except `git ls-remote` / `git fetch` (reads). Each outcome is
# appended to office/purge.log.

function Get-OfficeDeliveredAt([Collections.IDictionary]$Item) {
    $entry = @($Item.history | Where-Object { $_.to -ceq 'DELIVERED' } | Select-Object -Last 1)
    if ($entry.Count) { [DateTimeOffset]::Parse($entry[0].at, [Globalization.CultureInfo]::InvariantCulture) } else { $null }
}

function Add-OfficePurgeLog([string]$OfficeRoot, [string]$Line, [datetime]$Now) {
    [IO.File]::AppendAllText((Join-Path $OfficeRoot 'purge.log'), "[$(Format-Timestamp $Now)] $Line`n", $script:Utf8NoBom)
}

# True when deleting the local branch loses nothing: origin has the branch, or origin/<base> contains it.
function Test-OfficeBranchCopied([string]$Repo, [string]$Branch, [string]$BaseBranch) {
    $remote = @(& git -C $Repo ls-remote --heads origin $Branch 2>$null)
    if ($LASTEXITCODE -eq 0 -and @($remote | Where-Object { $_ -match "refs/heads/$([regex]::Escape($Branch))$" }).Count) { return $true }
    if (-not $BaseBranch) { return $false }
    & git -C $Repo fetch --quiet origin $BaseBranch 2>$null | Out-Null
    if (-not (Test-OfficeGitRef $Repo "refs/remotes/origin/$BaseBranch")) { return $false }
    & git -C $Repo merge-base --is-ancestor "refs/heads/$Branch" "refs/remotes/origin/$BaseBranch" 2>$null
    $LASTEXITCODE -eq 0
}

# Baseline records (SPEC §3.12, T25) older than the retention: <workspaceRoot>\baselines\<name>.json and
# its logs, scripts and JUnit folder. Skipped while its worktree exists (a baseline is still running).
function Invoke-OfficeBaselinePurge {
    param([hashtable]$Config, [int]$Days, [string]$OfficeRoot, [switch]$DryRun, [datetime]$Now)
    if (-not $Config['workspaceRoot']) { return }
    $dir = [IO.Path]::Combine((Get-WorkspaceRoot $Config), 'baselines')
    if (-not (Test-Path -LiteralPath $dir)) { return }
    foreach ($rec in Get-ChildItem -LiteralPath $dir -Filter '*.json' -File | Sort-Object Name) {
        $stem = Join-Path $dir $rec.BaseName
        $age = [int][math]::Floor(($Now - $rec.LastWriteTime).TotalDays)
        $row = [ordered]@{ id = "baseline/$($rec.BaseName)"; reference = $rec.BaseName; deliveredAt = $null; ageDays = $age; result = $null; reason = $null }
        if ($age -lt $Days) { $row.result = 'kept'; $row.reason = "baseline written $age day(s) ago; retention is $Days" }
        elseif (Test-Path -LiteralPath $stem) { $row.result = 'skipped'; $row.reason = 'its worktree exists (a baseline may be running)' }
        elseif ($DryRun) { $row.result = 'would-purge'; $row.reason = "baseline written $age day(s) ago" }
        else {
            Get-ChildItem -LiteralPath $dir -File | Where-Object { $_.Name -like "$($rec.BaseName)-*" -or $_.Name -ceq $rec.Name } | Remove-Item -Force
            if (Test-Path -LiteralPath "$stem-junit") { Remove-Item -LiteralPath "$stem-junit" -Recurse -Force }
            $row.result = 'purged'; $row.reason = 'baseline record, logs and JUnit files deleted'
            Add-OfficePurgeLog $OfficeRoot "baseline $($rec.BaseName) purged after $age day(s)" $Now
        }
        $row
    }
}

function Invoke-OfficePurge {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][hashtable]$Config,
        [switch]$DryRun,
        [datetime]$Now = (Get-Date)
    )
    # Get-OfficeConfig guarantees retentionDays; a hand-built config (tests) falls back to the SPEC default.
    $days = if ($null -ne $Config['retentionDays']) { [int]$Config['retentionDays'] } else { 30 }
    $rows = @(Invoke-OfficeBaselinePurge -Config $Config -Days $days -OfficeRoot $OfficeRoot -DryRun:$DryRun -Now $Now)
    $workDir = Join-Path $OfficeRoot 'work'
    if (-not (Test-Path -LiteralPath $workDir)) { return $rows }
    foreach ($dir in Get-ChildItem -LiteralPath $workDir -Directory | Sort-Object Name) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'status.json'))) { continue }
        $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $dir.Name
        if ($s.state -cne 'DELIVERED') { continue }
        $deliveredAt = Get-OfficeDeliveredAt $s
        if ($null -eq $deliveredAt) { continue }
        $age = [int][math]::Floor(([DateTimeOffset]$Now - $deliveredAt).TotalDays)
        $row = [ordered]@{ id = $s.id; reference = "$($s.project)#$($s.iid)"; deliveredAt = $deliveredAt.ToString('yyyy-MM-ddTHH:mm:sszzz'); ageDays = $age; result = $null; reason = $null }
        if ($age -lt $days) { $row.result = 'kept'; $row.reason = "delivered $age day(s) ago; retention is $days"; $rows += $row; continue }

        $build = $s['build']
        $wt = if ($build) { $build.worktree } else { $null }
        $hasWorktree = $wt -and (Test-Path -LiteralPath $wt -PathType Container)
        if ($hasWorktree) {
            $dirty = @(Get-OfficeWorktreeChanges $wt)
            if ($dirty.Count) {
                $row.result = 'skipped'
                $row.reason = "worktree has uncommitted changes: $(($dirty | Select-Object -First 5) -join '; ')"
                if (-not $DryRun) {
                    $null = Set-StatusField $OfficeRoot $s.id 'purgeWarning' "Purge skipped: $($row.reason)" $Now
                    Add-OfficePurgeLog $OfficeRoot "$($row.reference) ($($s.id)) skipped: $($row.reason)" $Now
                }
                $rows += $row
                continue
            }
        }
        try { $null = Export-OfficeWorkItem -OfficeRoot $OfficeRoot -Config $Config -Id $s.id -DryRun:$DryRun }
        catch {
            $row.result = 'skipped'
            $row.reason = "vault export failed: $($_.Exception.Message)"
            if (-not $DryRun) {
                $null = Set-StatusField $OfficeRoot $s.id 'purgeWarning' "Purge skipped: $($row.reason)" $Now
                Add-OfficePurgeLog $OfficeRoot "$($row.reference) ($($s.id)) skipped: $($row.reason)" $Now
            }
            $rows += $row
            continue
        }
        if ($DryRun) { $row.result = 'would-purge'; $row.reason = "delivered $age day(s) ago"; $rows += $row; continue }

        $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
        $repo = $p.RepoPath
        $actions = @()
        if ($build -and $repo -and (Test-Path -LiteralPath $repo -PathType Container)) {
            if ($hasWorktree) { $null = Invoke-OfficeGit $repo @('worktree', 'remove', $wt); $actions += 'worktree removed' }
            else { $null = Invoke-OfficeGit $repo @('worktree', 'prune'); $actions += 'worktree already gone (pruned)' }
            if ($build.branch -and (Test-OfficeGitRef $repo "refs/heads/$($build.branch)")) {
                if (Test-OfficeBranchCopied $repo $build.branch $p.Project.baseBranch) {
                    $null = Invoke-OfficeGit $repo @('branch', '-D', $build.branch); $actions += "branch $($build.branch) deleted"
                }
                else { $actions += "branch $($build.branch) kept (no copy on origin)" }
            }
        }
        $null = Set-OfficeWorkItemState -OfficeRoot $OfficeRoot -Id $s.id -State 'PURGED' -Now $Now
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
        $actions += 'office/work folder deleted'
        $row.result = 'purged'; $row.reason = $actions -join '; '
        Add-OfficePurgeLog $OfficeRoot "$($row.reference) ($($s.id)) purged after $age day(s): $($row.reason)" $Now
        $rows += $row
    }
    , $rows
}

# --- Inbox reading (written by notify-new.ps1) -----------------------------------------------------

function Get-OfficeInboxItems {
    param([Parameter(Mandatory)][string]$OfficeRoot)
    $dir = Join-Path $OfficeRoot 'inbox'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    foreach ($f in Get-ChildItem -LiteralPath $dir -Filter '*.json' -File | Sort-Object Name) {
        $entry = $null
        $err = $null
        try { $entry = Get-Content -Raw -Encoding utf8 -LiteralPath $f.FullName | ConvertFrom-Json -AsHashtable -DateKind String }
        catch { $err = $_.Exception.Message }
        if (-not $err -and ($entry -isnot [hashtable] -or -not $entry.reference)) { $err = 'missing reference' }
        [pscustomobject]@{ File = $f.FullName; Name = $f.Name; Entry = $entry; Error = $err }
    }
}

function Remove-OfficeInboxItem {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Name
    )
    if ($Name -notmatch '^\d+\.json$') { throw "Not an inbox file name: '$Name'." }
    Remove-Item -LiteralPath (Join-Path $OfficeRoot 'inbox' $Name) -Force
}

Export-ModuleMember -Function Request-OfficeAutopilotStop, Invoke-OfficeAutopilotStopRuling, Add-OfficeAutopilotDecision, Get-OfficeA1Line, ConvertFrom-OfficeMrDraft, Set-OfficeWorkItemSource, Request-OfficeManualTestG2, Invoke-OfficeManualTestRuling, Get-OfficeConfig, Get-OfficeReviewBaseline, Get-OfficeVaultPath, Export-OfficeWorkItem, Export-OfficeDelivered, Sync-OfficeVault, Get-OfficeWorkItemId, Test-OfficeTransition,
    Register-OfficeWorkItem, Get-OfficeWorkItem, Set-OfficeWorkItemState, Set-OfficeWorkItemPendingDecision,
    Add-OfficeThreadEntry, Get-OfficeSummary, Format-OfficeBrief, Get-OfficeWatchdogSummaryPath, Read-OfficeWatchdogSummary, Format-OfficeWatchdogLines,
    Resolve-OfficeProject, Get-OfficeClonePath, Get-OfficeWorktreePath, Get-OfficeBranchName,
    Get-AgentOutcome, ConvertFrom-OfficeWorkItemRef, Initialize-OfficeProjectRepo, Test-OfficeBrief,
    Complete-OfficeIntake, Write-OfficeInboxItem, Get-OfficeUpdateAction, Set-OfficeIssueUpdatedAt,
    New-OfficeDecision, Resolve-OfficeDecision, Get-OfficeInboxItems, Remove-OfficeInboxItem,
    Get-OfficePendingNotifications, Add-OfficeNotificationRecord, New-OfficeWorktree, Update-OfficeReadBase,
    Test-OfficePlan, Get-OfficeActiveBuilds, Get-OfficeProjectLane, Get-OfficeLaneLimit, Read-OfficeProjectProfile, Save-OfficeProjectProfile, Set-OfficeProjectCommands,
    ConvertTo-OfficeTestParts, ConvertTo-OfficeTestIgnore, ConvertTo-OfficePreview, Get-OfficeTestCommandHash, Get-OfficeBaselinePath, Get-OfficeBaselineRecord,
    Request-OfficeG1, Complete-OfficePlan, Invoke-OfficeG1Ruling, Complete-OfficeAnalysisComment,
    Get-OfficeLoopInput, Get-OfficeHiddenCharacters, Complete-OfficeImplement, Resume-OfficeImplementAcceptingClone, Complete-OfficeLoopReview, Read-OfficeSecurityFindings,
    Read-OfficeReviewItems, Test-OfficeDivergence, Invoke-OfficeG2Ruling, Start-OfficeRework, Update-OfficeRework, Stop-OfficeRework, Rename-OfficeBranch, Stop-OfficeWorkItem, Test-OfficeNeverBuilt,
    Resolve-OfficeBaseCommit, Get-OfficeDiffBase, Get-OfficeBuildDiffBase, Get-OfficePlannedPaths, Test-OfficeBaseMove, Set-OfficePlanBase, Compare-OfficeRepoSnapshot,
    Get-OfficeDeliveryInput, Complete-OfficeMrDraft, Complete-OfficeDelivery, Invoke-OfficePurge,
    Set-OfficeMrStatus, Get-OfficeUnmetWaits, Add-OfficeWait, Clear-OfficeWaits, Set-OfficeWaitStatus

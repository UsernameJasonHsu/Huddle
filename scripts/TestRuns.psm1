Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Test runs of a work item (SPEC §3.12, T22). The project's test command runs part by part inside the
# work item's worktree; each part gets its own exit code, log and (with `junit`) the failing test ids.
# The record goes to office/work/<id>/test-runs/<head8>-<tier>.json and is reused for the same HEAD,
# tier and command while the worktree is clean. Needs Office.psm1 (Get-OfficeWorkItem,
# Resolve-OfficeProject, ConvertTo-OfficeTestParts) imported first.

$script:Utf8NoBom = [Text.UTF8Encoding]::new($false)

# bash used to run the commands. Test commands are written for Git Bash (e.g. `$(pwd -W)`), so on
# Windows it is the bash.exe that comes with git, never System32\bash.exe (WSL). HUDDLE_TEST_SHELL
# overrides the lookup.
function Get-OfficeTestShell {
    param([string]$Override = $env:HUDDLE_TEST_SHELL)
    if ($Override) {
        if (-not (Test-Path -LiteralPath $Override -PathType Leaf)) { throw "HUDDLE_TEST_SHELL '$Override' does not exist." }
        return $Override
    }
    if ($IsWindows) {
        $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($git) {
            $dir = Split-Path -Parent $git.Source
            for ($i = 0; $i -lt 3 -and $dir; $i++) {
                $candidate = Join-Path $dir 'bin' 'bash.exe'
                if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
                $dir = Split-Path -Parent $dir
            }
        }
        throw 'Git Bash was not found next to git.exe; set HUDDLE_TEST_SHELL to the full path of bash.exe.'
    }
    $bash = Get-Command bash -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $bash) { throw 'bash was not found; set HUDDLE_TEST_SHELL.' }
    $bash.Source
}

# Replaces the placeholders a test command may use. All values come from Huddle or git, never from
# issue text, and are checked before they go into a command:
#   {base}                  full sha of the work item's base commit
#   {junitDir}              the run's JUnit folder, outside the worktree, with forward slashes
#   {changedFiles}          files changed since the base (committed, uncommitted and untracked), each
#                           single-quoted, paths from the repo root
#   {changedFiles:<prefix>} only the files under <prefix> (e.g. frontend/), with the prefix removed, for a
#                           command that runs inside that folder (vitest in a container that mounts only
#                           frontend/ cannot use --changed: git is not there)
# A list with no files becomes an empty string.
function Resolve-OfficeTestCommand {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string]$Base,
        [string]$JunitDir,
        [string[]]$ChangedFiles = @()
    )
    if ($Command.Contains('{base}')) {
        if ($Base -cnotmatch '^[0-9a-f]{40}$') { throw "The command uses {base} but the base commit '$Base' is not a full sha." }
        $Command = $Command.Replace('{base}', $Base)
    }
    if ($Command.Contains('{junitDir}')) {
        $dir = ([string]$JunitDir).Replace('\', '/')
        if (-not $dir -or $dir -match '[\s''"$`\\;&|<>(){}*?!]') { throw "The JUnit folder '$JunitDir' is not safe to put in a shell command." }
        $Command = $Command.Replace('{junitDir}', $dir)
    }
    $Command = [regex]::Replace($Command, '\{changedFiles(?::([A-Za-z0-9_./-]+))?\}', {
            param($m)
            $prefix = $m.Groups[1].Value
            $files = foreach ($f in $ChangedFiles) {
                if (-not $f) { continue }
                if ($f -match "['\r\n]") { throw "The changed file '$f' cannot be put in a shell command (quote or line break in its name)." }
                if ($prefix) {
                    if (-not $f.StartsWith($prefix, [StringComparison]::Ordinal)) { continue }
                    $f = $f.Substring($prefix.Length)
                    if (-not $f) { continue }
                }
                "'$f'"
            }
            @($files) -join ' '
        })
    $Command
}

# Files changed in the worktree since the base: committed and uncommitted changes (git diff against the
# base, deleted files left out) and untracked files, paths from the repo root, sorted, no duplicates.
function Get-OfficeChangedFiles {
    param(
        [Parameter(Mandatory)][string]$Worktree,
        [Parameter(Mandatory)][string]$Base
    )
    $diff = & git -C $Worktree -c core.quotepath=off diff --name-only --diff-filter=d $Base 2>$null
    if ($LASTEXITCODE -ne 0) { throw "git diff against '$Base' failed in '$Worktree' (exit code $LASTEXITCODE)." }
    $new = & git -C $Worktree -c core.quotepath=off ls-files --others --exclude-standard 2>$null
    if ($LASTEXITCODE -ne 0) { throw "git ls-files failed in '$Worktree' (exit code $LASTEXITCODE)." }
    @(@($diff) + @($new) | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Sort-Object -Unique)
}

# The parts a tier runs. fast: commands.testFast as one part named 'fast', or commands.test when it is
# null. full: commands.test. Throws when there is nothing to run.
function Get-OfficeTestParts {
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Commands,
        [Parameter(Mandatory)][ValidateSet('fast', 'full')][string]$Tier
    )
    if ($Tier -ceq 'fast' -and $Commands.Contains('testFast') -and $null -ne $Commands['testFast']) {
        return [ordered]@{ name = 'fast'; run = [string]$Commands['testFast']; paths = @(); junit = $null }
    }
    $parts = @(ConvertTo-OfficeTestParts $Commands['test'])
    if ($parts.Count -eq 0) { throw 'commands.test is null: there is no test command to run (set it with set-project-commands.ps1).' }
    $parts
}


# Failing test ids and counts from a JUnit XML file (vitest --reporter=junit, pytest --junitxml).
# A test id is '<classname>::<name>' (just <name> without a classname). A testcase with <failure> or
# <error> is failed, one with <skipped> is skipped.
function Read-OfficeJUnit {
    param([Parameter(Mandatory)][string]$Path)
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $reader = [Xml.XmlReader]::Create($Path, $settings)
    try { $doc = [Xml.XmlDocument]::new(); $doc.Load($reader) } finally { $reader.Dispose() }
    $failed = [Collections.Generic.List[string]]::new()
    $tests = 0; $skipped = 0
    foreach ($case in $doc.SelectNodes('//testcase')) {
        $tests++
        $class = $case.GetAttribute('classname'); $name = $case.GetAttribute('name')
        $id = if ($class) { "$class::$name" } else { $name }
        if ($case.SelectSingleNode('failure|error')) { $failed.Add($id) }
        elseif ($case.SelectSingleNode('skipped')) { $skipped++ }
    }
    [ordered]@{ tests = $tests; failed = $failed.Count; skipped = $skipped; failures = @($failed) }
}

# Status of one part from its exit code and JUnit file:
#   passed   exit code 0
#   not-run  `junit` is set, the exit code is not 0 and no JUnit file was written: the command itself
#            did not run (e.g. compose could not start)
#   failed   any other non-zero exit code
function Get-OfficeTestPartStatus {
    param([int]$ExitCode, [bool]$HasJunit, [bool]$JunitWritten)
    if ($ExitCode -eq 0) { return 'passed' }
    if ($HasJunit -and -not $JunitWritten) { return 'not-run' }
    'failed'
}

function Get-OfficeTestRunStatus([object[]]$Parts) {
    $states = @($Parts | ForEach-Object { $_.status })
    if ($states -contains 'not-run') { return 'not-run' }
    if ($states -contains 'failed') { return 'failed' }
    'passed'
}

function Test-OfficeWorktreeClean([string]$Worktree) {
    $out = & git -C $Worktree status --porcelain 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git status failed in '$Worktree': $($out -join ' ')" }
    -not (@($out | Where-Object { "$_".Trim() }).Count)
}

# git pathspec glob -> regex: '**' any depth, '*' and '?' within one path segment; a pattern without a
# wildcard matches that file or anything under that folder.
function ConvertTo-OfficePathRegex([string]$Pattern) {
    $p = $Pattern.TrimEnd('/')
    if ($p -notmatch '[*?]') { return '^' + [regex]::Escape($p) + '(/.*)?$' }
    $sb = [Text.StringBuilder]::new('^')
    for ($i = 0; $i -lt $p.Length; $i++) {
        $ch = $p[$i]
        if ($ch -eq '*' -and $i + 1 -lt $p.Length -and $p[$i + 1] -eq '*') {
            $i++
            if ($i + 1 -lt $p.Length -and $p[$i + 1] -eq '/') { $i++; [void]$sb.Append('(.*/)?') } else { [void]$sb.Append('.*') }
        }
        elseif ($ch -eq '*') { [void]$sb.Append('[^/]*') }
        elseif ($ch -eq '?') { [void]$sb.Append('[^/]') }
        else { [void]$sb.Append([regex]::Escape([string]$ch)) }
    }
    $sb.Append('$').ToString()
}

# Which parts a full run skips (SPEC §3.12, T24). A part with `paths` runs only when a changed file
# matches one of them; a part without `paths` always runs. Everything runs when a changed file is under
# no part's paths (a change outside the known areas, e.g. docker-compose.yml), or when nothing changed
# (nothing to narrow by).
# -Ignore (commands.testIgnore): changed files under these patterns need no test run and are left out
# first. When every changed file is one of them, no part runs, a part without `paths` included; when
# only some are, the rest decide as above.
# Returns { Skip: HashSet of part names, Reason, SkipReason: why a skipped part did not run }.
function Select-OfficeTestParts {
    param([Parameter(Mandatory)][object[]]$Parts, [string[]]$ChangedFiles = @(), [string[]]$Ignore = @())
    $skip = [Collections.Generic.HashSet[string]]::new()
    $why = 'no changed file under its paths'
    $files = @($ChangedFiles | Where-Object { $_ })
    $note = ''
    $patterns = @(@($Ignore) | Where-Object { $_ } | ForEach-Object { ConvertTo-OfficePathRegex $_ })
    if ($patterns.Count -and $files.Count) {
        $kept = @(foreach ($f in $files) {
                $ignored = $false
                foreach ($rx in $patterns) { if ($f -match $rx) { $ignored = $true; break } }
                if (-not $ignored) { $f }
            })
        $left = $files.Count - $kept.Count
        if ($left -and -not $kept.Count) {
            foreach ($part in $Parts) { [void]$skip.Add($part.name) }
            return [pscustomobject]@{ Skip = $skip; Reason = "all $left changed file(s) are under commands.testIgnore: no part runs"; SkipReason = 'every changed file is under commands.testIgnore' }
        }
        if ($left) { $note = "; $left changed file(s) under commands.testIgnore left out" }
        $files = $kept
    }
    $scoped = @($Parts | Where-Object { @($_.paths).Count })
    if (-not $scoped.Count) { return [pscustomobject]@{ Skip = $skip; Reason = "no part has paths: all parts run$note"; SkipReason = $why } }
    if (-not $files.Count) { return [pscustomobject]@{ Skip = $skip; Reason = 'no changed files: all parts run'; SkipReason = $why } }
    $hit = @{}
    $unowned = [Collections.Generic.List[string]]::new()
    foreach ($f in $files) {
        $owned = $false
        foreach ($part in $scoped) {
            foreach ($pat in @($part.paths)) {
                if ($f -match (ConvertTo-OfficePathRegex $pat)) { $hit[$part.name] = $true; $owned = $true; break }
            }
        }
        if (-not $owned) { $unowned.Add($f) }
    }
    if ($unowned.Count) {
        return [pscustomobject]@{ Skip = $skip; Reason = "changed file(s) under no part's paths ($($unowned[0])$(if ($unowned.Count -gt 1) { ", +$($unowned.Count - 1)" })): all parts run$note"; SkipReason = $why }
    }
    foreach ($part in $scoped) { if (-not $hit.ContainsKey($part.name)) { [void]$skip.Add($part.name) } }
    [pscustomobject]@{ Skip = $skip; Reason = "$(if ($skip.Count) { "skipped: $(@($skip) -join ', ')" } else { 'every part has changed files' })$note"; SkipReason = $why }
}

# Runs one part: the command goes into a script file (no quoting through the command line), bash runs
# it from the worktree and sends stdout and stderr to the log.
function Invoke-OfficeTestPart {
    param(
        [Parameter(Mandatory)][string]$Shell,
        [Parameter(Mandatory)][string]$Worktree,
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$LogPath
    )
    $log = $LogPath.Replace('\', '/')
    if ($log.Contains("'")) { throw "The log path '$LogPath' must not contain a single quote." }
    [IO.File]::WriteAllText($ScriptPath, "exec > '$log' 2>&1`n$Command`n", $script:Utf8NoBom)
    Push-Location -LiteralPath $Worktree
    try {
        $ErrorActionPreference = 'Continue'
        & $Shell --noprofile --norc $ScriptPath
        $LASTEXITCODE
    }
    finally { Pop-Location }
}

# Starts one part without waiting for it: the same script file and log as Invoke-OfficeTestPart, as a
# process of its own with the worktree as its folder.
function Start-OfficeTestPart {
    param(
        [Parameter(Mandatory)][string]$Shell,
        [Parameter(Mandatory)][string]$Worktree,
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$ScriptPath,
        [Parameter(Mandatory)][string]$LogPath
    )
    $log = $LogPath.Replace('\', '/')
    if ($log.Contains("'")) { throw "The log path '$LogPath' must not contain a single quote." }
    [IO.File]::WriteAllText($ScriptPath, "exec > '$log' 2>&1`n$Command`n", $script:Utf8NoBom)
    $psi = [Diagnostics.ProcessStartInfo]::new($Shell)
    foreach ($arg in '--noprofile', '--norc', $ScriptPath) { $psi.ArgumentList.Add($arg) }
    $psi.WorkingDirectory = $Worktree
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    [Diagnostics.Process]::Start($psi)
}

# Runs parts in a worktree and returns one result per part, in the order of $Parts (see
# Get-OfficeTestPartStatus). A part named in $Selection.Skip is recorded as skipped and not run.
# When more than one part runs, they run at the same time, each with its own script, log and JUnit
# file; durationSec is each part's own. HUDDLE_TEST_SERIAL=1 runs them one after the other, for
# parts that cannot share the machine (a port, a database, a container name).
function Invoke-OfficeTestParts {
    param(
        [Parameter(Mandatory)][object[]]$Parts,
        [Parameter(Mandatory)][string]$Shell,
        [Parameter(Mandatory)][string]$Worktree,
        [string]$Base,
        [Parameter(Mandatory)][string]$JunitDir,
        [string[]]$ChangedFiles = @(),
        $Selection,
        [Parameter(Mandatory)][string]$StemPrefix
    )
    $jobs = foreach ($part in $Parts) {
        if ($Selection -and $Selection.Skip.Contains($part.name)) {
            $why = if ($Selection.PSObject.Properties['SkipReason'] -and $Selection.SkipReason) { $Selection.SkipReason } else { 'no changed file under its paths' }
            @{ Part = $part; Skipped = $why }
            continue
        }
        @{
            Part    = $part
            Command = Resolve-OfficeTestCommand -Command $part.run -Base $Base -JunitDir $JunitDir -ChangedFiles $ChangedFiles
            Stem    = "$StemPrefix-$($part.name)"
        }
    }
    $jobs = @($jobs)
    $toRun = @($jobs | Where-Object { -not $_.ContainsKey('Skipped') })
    $isParallel = $toRun.Count -gt 1 -and $env:HUDDLE_TEST_SERIAL -cne '1'
    if ($isParallel) {
        try {
            foreach ($j in $toRun) {
                $j.Watch = [Diagnostics.Stopwatch]::StartNew()
                $j.Process = Start-OfficeTestPart -Shell $Shell -Worktree $Worktree -Command $j.Command -ScriptPath "$($j.Stem).sh" -LogPath "$($j.Stem).log"
            }
            # Every part is waited for, whatever another one did: a failing part hides no other.
            $left = [Collections.Generic.List[object]]::new($toRun)
            while ($left.Count) {
                foreach ($j in @($left)) {
                    if ($j.Process.WaitForExit(200)) {
                        $j.Watch.Stop()
                        $j.Process.WaitForExit()
                        $j.Code = $j.Process.ExitCode
                        [void]$left.Remove($j)
                    }
                }
            }
        }
        finally {
            # Stopped in the middle (Ctrl+C, an error starting a later part): leave no part running.
            foreach ($j in $toRun) {
                if ($j.Process) {
                    if (-not $j.Process.HasExited) { try { $j.Process.Kill($true) } catch { } }
                    $j.Process.Dispose()
                }
            }
        }
    }
    foreach ($j in $jobs) {
        $part = $j.Part
        if ($j.ContainsKey('Skipped')) {
            [ordered]@{ name = $part.name; status = 'skipped'; exitCode = $null; durationSec = 0; log = $null; junit = $null; reason = $j.Skipped }
            continue
        }
        $stem = $j.Stem
        if (-not $isParallel) {
            $j.Watch = [Diagnostics.Stopwatch]::StartNew()
            $j.Code = Invoke-OfficeTestPart -Shell $Shell -Worktree $Worktree -Command $j.Command -ScriptPath "$stem.sh" -LogPath "$stem.log"
            $j.Watch.Stop()
        }
        $junitPath = if ($part.junit) { Join-Path $JunitDir $part.junit }
        $written = [bool]($junitPath -and (Test-Path -LiteralPath $junitPath -PathType Leaf))
        $junit = $null
        if ($written) {
            try { $junit = Read-OfficeJUnit -Path $junitPath }
            catch { $junit = [ordered]@{ error = "JUnit file could not be read: $($_.Exception.Message)" } }
        }
        [ordered]@{
            name        = $part.name
            status      = Get-OfficeTestPartStatus -ExitCode $j.Code -HasJunit ([bool]$part.junit) -JunitWritten $written
            exitCode    = $j.Code
            durationSec = [math]::Round($j.Watch.Elapsed.TotalSeconds, 1)
            log         = "$stem.log"
            junit       = $junit
        }
    }
}

# Compares a full run's parts with the baseline of the same base and command (SPEC §3.12, T25).
# Per failed part: knownFailures (failed at the base too: not this change's doing), newFailures (only
# here) and comparable (both sides have JUnit ids; otherwise only the part status can be compared).
# $null without a baseline.
function Compare-OfficeTestRunToBaseline {
    param([object[]]$Parts, $Baseline)
    if (-not $Baseline) { return $null }
    $byName = @{}
    foreach ($b in @($Baseline['parts'])) { $byName[$b['name']] = $b }
    $out = foreach ($p in $Parts) {
        if ($p['status'] -cne 'failed') { continue }
        $b = $byName[$p['name']]
        $mine = @(if ($p['junit'] -and $p['junit'].Contains('failures')) { $p['junit']['failures'] })
        $theirs = @(if ($b -and $b['junit'] -and $b['junit'].Contains('failures')) { $b['junit']['failures'] })
        $comparable = [bool]($b -and $p['junit'] -and $b['junit'] -and $p['junit'].Contains('failures') -and $b['junit'].Contains('failures'))
        [ordered]@{
            name           = $p['name']
            baselineStatus = $(if ($b) { $b['status'] } else { $null })
            comparable     = $comparable
            knownFailures  = @(if ($comparable) { $mine | Where-Object { $theirs -ccontains $_ } })
            newFailures    = @(if ($comparable) { $mine | Where-Object { $theirs -cnotcontains $_ } })
        }
    }
    [ordered]@{ baseline = $Baseline['recordPath']; failedParts = @($out) }
}

# Compare-OfficeTestRunToBaseline with the baseline of the commit the run measured from ($Base, the item's
# diff base). When that commit has none yet (the branch merged the base branch and its baseline has not
# run), the baseline of the item's own base commit is used instead and `fallback` says so: a failure the
# merge brought in then shows as new, and the Tester judges it. Adds `base`, the baseline's commit.
function Compare-OfficeTestRunToItemBaseline {
    param([object[]]$Parts, [Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][Collections.IDictionary]$Item, [AllowNull()][string]$Base)
    $own = [string]$Item['build']['baseCommit']
    $used = $Base
    $bl = Get-OfficeBaselineRecord -Config $Config -ProjectPath $Item['project'] -Base $Base
    if (-not $bl -and $own -and $own -cne $Base) {
        $bl = Get-OfficeBaselineRecord -Config $Config -ProjectPath $Item['project'] -Base $own
        $used = $own
    }
    $cmp = Compare-OfficeTestRunToBaseline -Parts $Parts -Baseline $bl
    if ($cmp) {
        $cmp.base = $used
        $cmp.fallback = [bool]($used -cne $Base)
    }
    $cmp
}

# Runs commands.test at the work item's base commit, in a detached worktree of my clone that exists only
# for the run (<workspaceRoot>\baselines\<slug>-<base8>), and saves the record next to it (SPEC §3.12,
# T25). Every part runs (no path selection). Reused for the same base and command unless -Force. The
# Office Manager starts it in the background when the build loop creates the item's worktree.
function Invoke-OfficeBaselineRun {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [switch]$Force,
        [string]$Shell,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $build = $s['build']
    if (-not $build -or -not $build['baseCommit']) { throw "'$Id' has no build record yet; the baseline runs once the build loop has created the worktree." }
    # The commit the item's own change starts from (Get-OfficeDiffBase): after a merge of the base
    # branch, the merged base-branch commit, so the build is compared with what it merged.
    $base = [string](Get-OfficeBuildDiffBase -Item $s -Config $Config)
    Invoke-OfficeProjectBaseline -Config $Config -ProjectPath $s.project -Base $base -Force:$Force -Shell $Shell -Now $Now
}

# The baseline of one commit of a registered project (what Invoke-OfficeBaselineRun does for a work
# item's base): commands.test at $Base in a detached worktree that exists only for the run. Also used
# by the maintenance fix (SPEC §3.17), which has no work item.
function Invoke-OfficeProjectBaseline {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$ProjectPath,
        [Parameter(Mandatory)][string]$Base,
        [switch]$Force,
        [string]$Shell,
        [datetime]$Now = (Get-Date)
    )
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $ProjectPath
    if (-not $p.Registered) { throw "Project '$ProjectPath' is not registered in config/office.json." }
    $s = [pscustomobject]@{ project = $ProjectPath }
    $base = $Base
    $parts = @(Get-OfficeTestParts -Commands $p.Project.commands -Tier 'full')
    $hash = Get-OfficeTestCommandHash -Parts $parts -Tier 'baseline' -Base $base
    $stemBase = Get-OfficeBaselinePath -Config $Config -ProjectPath $s.project -Base $base
    $recordPath = "$stemBase.json"
    if (-not $Force) {
        $existing = Get-OfficeBaselineRecord -Config $Config -ProjectPath $s.project -Base $base
        if ($existing) { $existing.cached = $true; return $existing }
    }
    if (-not $Shell) { $Shell = Get-OfficeTestShell }
    $dir = Split-Path -Parent $stemBase
    $null = New-Item -ItemType Directory -Path $dir -Force
    $repo = $p.RepoPath
    $wt = $stemBase
    if (Test-Path -LiteralPath $wt) {
        $null = & git -C $repo worktree remove --force $wt 2>&1
        if (Test-Path -LiteralPath $wt) { throw "A baseline worktree '$wt' is left over and could not be removed; another baseline may be running." }
    }
    $out = & git -C $repo worktree add --detach $wt $base 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git worktree add for the baseline failed: $($out -join ' ')" }
    $junitDir = "$stemBase-junit"
    if (Test-Path -LiteralPath $junitDir) { Remove-Item -LiteralPath $junitDir -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $junitDir -Force
    try {
        $results = @(Invoke-OfficeTestParts -Parts $parts -Shell $Shell -Worktree $wt -Base $base -JunitDir $junitDir -StemPrefix $stemBase)
    }
    finally {
        $null = & git -C $repo worktree remove --force $wt 2>&1
        $null = & git -C $repo worktree prune 2>&1
    }
    $rec = [ordered]@{
        kind        = 'baseline'
        project     = $s.project
        base        = $base
        commandHash = $hash
        startedAt   = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
        finishedAt  = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        status      = Get-OfficeTestRunStatus $results
        cached      = $false
        parts       = $results
    }
    $tmp = "$recordPath.tmp"
    [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Depth 8), $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $recordPath -Force
    $rec.recordPath = $recordPath
    $rec
}

# Starts or stops the project's preview of a work item's build (commands.preview; SPEC §3.12) with Git
# Bash from the worktree. {worktree} becomes the worktree path with forward slashes, {id} the office id.
# Returns { action: started | stopped | none, url, exitCode, output }; 'none' when the project has no
# preview. Throws when the command fails.
function Invoke-OfficePreview {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [switch]$Stop,
        [string]$Shell
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $build = $s['build']
    if (-not $build -or -not $build['worktree'] -or -not (Test-Path -LiteralPath $build.worktree -PathType Container)) { throw "'$Id' has no worktree to preview." }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
    $cmds = if ($p.Registered) { $p.Project.commands }
    $preview = if ($cmds -is [Collections.IDictionary] -and $cmds.Contains('preview')) { ConvertTo-OfficePreview $cmds['preview'] }
    if (-not $preview) { return [ordered]@{ action = 'none'; url = $null; exitCode = $null; output = 'No commands.preview for this project.' } }
    $wt = ([string]$build.worktree).Replace('\', '/')
    if ($wt -match '[\s''"$`;&|<>(){}*?!]') { throw "The worktree path '$wt' is not safe to put in a shell command." }
    $cmd = ($(if ($Stop) { $preview.stop } else { $preview.start })).Replace('{worktree}', $wt).Replace('{id}', $Id)
    if (-not $Shell) { $Shell = Get-OfficeTestShell }
    $tmp = [IO.Path]::Combine([IO.Path]::GetTempPath(), "huddle-preview-$([guid]::NewGuid().ToString('N')).sh")
    [IO.File]::WriteAllText($tmp, "$cmd`n", $script:Utf8NoBom)
    Push-Location -LiteralPath $build.worktree
    try {
        $ErrorActionPreference = 'Continue'
        $out = @(& $Shell --noprofile --norc $tmp 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    }
    finally { Pop-Location; Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    $text = ($out | Select-Object -Last 20) -join "`n"
    if ($code -ne 0 -and -not $Stop) { throw "The preview did not start (exit code $code): $text" }
    [ordered]@{ action = $(if ($Stop) { 'stopped' } else { 'started' }); url = $preview.url; exitCode = $code; output = $text }
}

# Runs the tier's test command for a work item, or returns the cached record (SPEC §3.12).
# The cache is used when the record for this HEAD and tier exists, its command hash matches and both
# that run and the worktree now are clean; -Force runs anyway. A run in a dirty worktree, or one that
# leaves files behind, is saved as <head8>-<tier>-uncached.json and never reused.
function Invoke-OfficeTestRun {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][ValidateSet('fast', 'full')][string]$Tier,
        [switch]$Force,
        [string]$Shell,
        [datetime]$Now = (Get-Date)
    )
    $s = Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $Id
    $build = $s['build']
    if (-not $build -or -not $build['worktree']) { throw "'$Id' has no worktree yet; tests run once the build loop has created it." }
    $worktree = [string]$build.worktree
    if (-not (Test-Path -LiteralPath $worktree -PathType Container)) { throw "The worktree '$worktree' does not exist." }
    $p = Resolve-OfficeProject -Config $Config -ProjectPath $s.project
    if (-not $p.Registered) { throw "Project '$($s.project)' is not registered in config/office.json." }
    $commands = $p.Project.commands
    if ($commands -isnot [Collections.IDictionary]) { throw "Project '$($s.project)' has no commands." }
    $parts = @(Get-OfficeTestParts -Commands $commands -Tier $Tier)
    # {base}, {changedFiles} and the full tier's part selection use the item's own change only: what a
    # merge of the base branch brought in does not count (Get-OfficeDiffBase).
    $base = [string](Get-OfficeBuildDiffBase -Item $s -Config $Config)
    # commands.testIgnore only matters to a full run (the fast tier never skips a part).
    $ignore = @(if ($Tier -ceq 'full' -and $commands.Contains('testIgnore')) { ConvertTo-OfficeTestIgnore $commands['testIgnore'] })
    $hash = Get-OfficeTestCommandHash -Parts $parts -Tier $Tier -Base $base -Ignore $ignore

    $headOut = & git -C $worktree rev-parse HEAD 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git rev-parse failed in '$worktree': $($headOut -join ' ')" }
    $head = "$headOut".Trim()
    $head8 = $head.Substring(0, 8)
    $runsDir = Join-Path $OfficeRoot 'work' $Id 'test-runs'
    $recordPath = Join-Path $runsDir "$head8-$Tier.json"
    $cleanBefore = Test-OfficeWorktreeClean $worktree

    if (-not $Force -and $cleanBefore -and (Test-Path -LiteralPath $recordPath)) {
        $rec = Get-Content -Raw -Encoding utf8 -LiteralPath $recordPath | ConvertFrom-Json -AsHashtable -DateKind String
        if ($rec['head'] -ceq $head -and $rec['commandHash'] -ceq $hash -and $rec['cacheable']) {
            $rec.cached = $true
            $rec.recordPath = $recordPath
            # The baseline may have been recorded after this run; compare again with what is there now.
            if ($Tier -ceq 'full') { $rec.vsBaseline = Compare-OfficeTestRunToItemBaseline -Parts @($rec['parts']) -Config $Config -Item $s -Base $base }
            return $rec
        }
    }

    if (-not $Shell) { $Shell = Get-OfficeTestShell }
    $null = New-Item -ItemType Directory -Path $runsDir -Force
    $junitDir = Join-Path $runsDir "junit-$head8-$Tier"
    if (Test-Path -LiteralPath $junitDir) { Remove-Item -LiteralPath $junitDir -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $junitDir -Force

    $needChanged = $Tier -ceq 'full' -or @($parts | Where-Object { $_.run.Contains('{changedFiles') }).Count
    $changed = @(if ($needChanged) { Get-OfficeChangedFiles -Worktree $worktree -Base $base })
    $selection = if ($Tier -ceq 'full') { Select-OfficeTestParts -Parts $parts -ChangedFiles $changed -Ignore $ignore } else { $null }

    $started = $Now
    $results = @(Invoke-OfficeTestParts -Parts $parts -Shell $Shell -Worktree $worktree -Base $base -JunitDir $junitDir -ChangedFiles $changed -Selection $selection -StemPrefix (Join-Path $runsDir "$head8-$Tier"))
    $cleanAfter = Test-OfficeWorktreeClean $worktree
    $rec = [ordered]@{
        id          = $Id
        tier        = $Tier
        head        = $head
        base        = $base
        commandHash = $hash
        startedAt   = $started.ToString('yyyy-MM-ddTHH:mm:sszzz')
        finishedAt  = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        status      = Get-OfficeTestRunStatus $results
        cacheable   = ($cleanBefore -and $cleanAfter)
        cleanBefore = $cleanBefore
        cleanAfter  = $cleanAfter
        cached      = $false
        changedFiles = @($changed).Count
        selection   = $(if ($selection) { $selection.Reason })
        parts       = $results
        vsBaseline  = $(if ($Tier -ceq 'full') { Compare-OfficeTestRunToItemBaseline -Parts $results -Config $Config -Item $s -Base $base })
    }
    $target = if ($rec.cacheable) { $recordPath } else { Join-Path $runsDir "$head8-$Tier-uncached.json" }
    $tmp = "$target.tmp"
    [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Depth 8), $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $target -Force
    $rec.recordPath = $target
    $rec
}

Export-ModuleMember -Function Get-OfficeTestShell, Resolve-OfficeTestCommand, Get-OfficeChangedFiles, Select-OfficeTestParts, Get-OfficeTestParts,
    Invoke-OfficeBaselineRun, Invoke-OfficeProjectBaseline, Invoke-OfficeTestParts, Compare-OfficeTestRunToBaseline, Compare-OfficeTestRunToItemBaseline, Invoke-OfficePreview,
    Read-OfficeJUnit, Get-OfficeTestPartStatus, Invoke-OfficeTestRun

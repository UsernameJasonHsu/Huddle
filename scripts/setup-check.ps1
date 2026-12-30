# First-run check: says what this machine still needs before Huddle can run. It only reads: versions of
# the tools, whether glab is logged in to the configured host, whether the paths in config/office.json
# exist, and whether the environment variables the config names are set (their values are never read
# out). It installs nothing and changes nothing.
# Prints one line per check, then how many are missing. Exit code 1 when something required is missing.
[CmdletBinding()]
param()
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$repo = Split-Path -Parent $PSScriptRoot
$missing = 0

function Show([string]$State, [string]$What, [string]$Detail) {
    if ($State -ceq 'MISSING') { $script:missing++ }
    '{0,-8} {1,-28} {2}' -f $State, $What, $Detail
}
function Find([string]$Name) { (Get-Command $Name -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source }

Show $(if ($PSVersionTable.PSVersion.Major -ge 7) { 'ok' } else { 'MISSING' }) 'PowerShell 7' "found $($PSVersionTable.PSVersion)"
Show $(if ($IsWindows) { 'ok' } else { 'MISSING' }) 'Windows' 'the scheduled tasks and paths are written for Windows'
foreach ($tool in @(
        @{ Name = 'git'; Need = 'required'; Why = 'worktrees, and Git Bash runs the test commands' }
        @{ Name = 'glab'; Need = 'required'; Why = 'every GitLab read and write' }
        @{ Name = 'claude'; Need = 'required'; Why = 'Claude Code: the Office Manager and the agents' }
        @{ Name = 'py'; Need = 'optional'; Why = 'Python 3.11+ for the watchdog' }
        @{ Name = 'node'; Need = 'optional'; Why = 'only to run the Obsidian plugin''s own tests' }
    )) {
    $path = Find $tool.Name
    Show $(if ($path) { 'ok' } elseif ($tool.Need -ceq 'required') { 'MISSING' } else { 'optional' }) $tool.Name $(if ($path) { $path } else { "not found; $($tool.Why)" })
}
# The same lookup the test runs use (TestRuns.psm1), so what is reported is what they will start.
try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
    Import-Module (Join-Path $PSScriptRoot 'TestRuns.psm1')
    Show 'ok' 'Git Bash' (Get-OfficeTestShell)
}
catch { Show 'MISSING' 'Git Bash' "the bash.exe that comes with git: $($_.Exception.Message)" }
$pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
Show $(if ($pester -and $pester.Version.Major -ge 5) { 'ok' } else { 'optional' }) 'Pester 5+' $(if ($pester) { "found $($pester.Version)" } else { 'only needed to run tests/' })

try {
    $work = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $repo 'config/work-items.json') | ConvertFrom-Json -AsHashtable
    $gitlab = [string]$work['gitlabHost']
    $placeholder = $gitlab -like '*.example.*'
    Show $(if ($gitlab -and -not $placeholder) { 'ok' } else { 'MISSING' }) 'config/work-items.json' "gitlabHost '$gitlab'$(if ($placeholder) { ' is still the placeholder' })"
    if ($gitlab -and -not $placeholder -and (Find 'glab')) {
        $null = & glab auth status --hostname $gitlab 2>&1
        Show $(if ($LASTEXITCODE -eq 0) { 'ok' } else { 'MISSING' }) 'glab login' $(if ($LASTEXITCODE -eq 0) { "logged in to $gitlab" } else { "run: glab auth login --hostname $gitlab" })
    }
    foreach ($key in 'teamsWebhookEnvVar', 'jiraTokenEnvVar') {
        if (-not $work[$key]) { continue }
        $set = [bool][Environment]::GetEnvironmentVariable($work[$key], 'User') -or [bool][Environment]::GetEnvironmentVariable($work[$key], 'Process')
        Show $(if ($set) { 'ok' } else { 'optional' }) $work[$key] $(if ($set) { 'set' } else { "not set ($key); only that feature needs it" })
    }
}
catch { Show 'MISSING' 'config/work-items.json' $_.Exception.Message }

try {
    $office = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $repo 'config/office.json') | ConvertFrom-Json -AsHashtable
    $root = [string]$office['workspaceRoot']
    Show $(if ($root -and [IO.Path]::IsPathFullyQualified($root)) { 'ok' } else { 'MISSING' }) 'workspaceRoot' "'$root' (worktrees and clones go here; it is created when needed)"
    foreach ($p in @($office['projects'])) {
        $there = $p['repoPath'] -and (Test-Path -LiteralPath $p['repoPath'] -PathType Container)
        Show $(if ($there) { 'ok' } else { 'MISSING' }) "project $($p['match'])" $(if ($there) { $p['repoPath'] } else { "repoPath '$($p['repoPath'])' does not exist" })
    }
    foreach ($key in 'vaultPath', 'reviewBaselinePath') {
        if (-not $office.ContainsKey($key)) { continue }
        $there = Test-Path -LiteralPath $office[$key]
        Show $(if ($there) { 'ok' } else { 'MISSING' }) $key $(if ($there) { $office[$key] } else { "'$($office[$key])' does not exist; remove the key to turn it off" })
    }
}
catch { Show 'MISSING' 'config/office.json' $_.Exception.Message }

try {
    $auto = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $repo 'config/autopilot.json') | ConvertFrom-Json -AsHashtable
    Show 'note' 'autopilot' $(if ($auto['enabled']) { "ON for: $(@($auto['projects']) -join ', '). It pushes and opens merge requests with your account." } else { 'off (config/autopilot.json)' })
}
catch { Show 'note' 'autopilot' 'no config/autopilot.json: off' }

''
if ($missing) { "$missing required item(s) missing." } else { 'Everything required is here.' }
exit $(if ($missing) { 1 } else { 0 })

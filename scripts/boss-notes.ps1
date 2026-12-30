# Reads what the two bosses wrote on the GitLab issues config/boss-notes.json names (its "watch" list and,
# with "assigned": true, the open issues assigned to me; with "mentions": true, the notes in which one of
# them named me, from my GitLab to-dos) and saves it as
# office/boss-notes.json, which the Obsidian plugin shows (SPEC §3.15). Reads GitLab only (glab api, GET);
# writes that one local file. Prints JSON.
#
#   pwsh -NoProfile -File scripts/boss-notes.ps1 [-DryRun]
#
# -DryRun reads and prints, and writes nothing.

[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$OfficeRoot,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'BossNotes.psm1') -Force

$repo = Split-Path -Parent $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config/boss-notes.json' }
if (-not $OfficeRoot) { $OfficeRoot = Join-Path $repo 'office' }

$result = [ordered]@{ ok = $false; dryRun = [bool]$DryRun; path = $null; watched = @(); assigned = 0; mentions = 0; notes = 0; byBoss = [ordered]@{}; errors = @() }
try {
    $config = Get-BossNotesConfig -Path $ConfigPath
    $gitlabHost = (Get-WorkItemConfig).gitlabHost
    $read = Get-BossNotes -Config $config -GitLabHost $gitlabHost
    $result.watched = @($read.watched)
    $result.assigned = @($read.assigned).Count
    $result.mentions = [int]$read.mentions
    $result.errors = @($read.errors)
    $result.notes = @($read.notes).Count
    foreach ($key in $config.bosses.Keys) { $result.byBoss[$key] = @($read.notes | Where-Object { $_.who -eq $key }).Count }
    if (-not $DryRun) {
        if (-not (Test-Path -LiteralPath $OfficeRoot)) { New-Item -ItemType Directory -Path $OfficeRoot | Out-Null }
        $path = Join-Path $OfficeRoot 'boss-notes.json'
        $doc = [ordered]@{ fetchedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); errors = @($read.errors); notes = @($read.notes) }
        [IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
        $result.path = $path
    }
    $result.ok = $true
} catch {
    $result.errors = @($result.errors) + $_.Exception.Message
}
$result | ConvertTo-Json -Depth 6
if (-not $result.ok) { exit 1 }

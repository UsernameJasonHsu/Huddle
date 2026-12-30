# Unattended office (SPEC §3.18): decides, without starting a Claude Code session, whether there is
# anything for the council's scout or for autopilot to do, and whether the last session already tried
# the very same thing and changed nothing. A session costs usage; these checks cost none.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'Office.psm1')
Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1')

$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:ItemWork = @('deliver', 'build', 'g1-check', 'take')
$script:JiraWork = @('draft', 'record-stop')

# What autopilot would work on now: registered items whose next step is its own, Jira issues it would
# draft or record a stop for, and inbox files of its projects that the council gate lets through.
# $Next is what scripts/autopilot-next.ps1 prints. Returns { needed, reasons, signature }: the signature
# names every piece of work and its state, so two equal signatures mean nothing moved in between.
function Get-AutoRunAutopilotWork {
    param(
        [Parameter(Mandatory)][string]$OfficeRoot,
        [Parameter(Mandatory)]$Autopilot,
        [Parameter(Mandatory)]$Next
    )
    $parts = [Collections.Generic.List[string]]::new()
    if (-not $Next.ok -or -not $Next.enabled) { return [pscustomobject]@{ needed = $false; reasons = @(); signature = '' } }
    foreach ($i in @($Next.items)) { if ($script:ItemWork -ccontains $i.next) { $parts.Add("item $($i.ref) $($i.state) $($i.next)") } }
    foreach ($j in @($Next.jira)) { if ($script:JiraWork -ccontains $j.next) { $parts.Add("jira $($j.key) $($j.next)") } }
    foreach ($f in @(Get-OfficeInboxItems -OfficeRoot $OfficeRoot)) {
        if ($f.Error -or "$($f.Entry.reference)" -notmatch '^(?<project>[\w.-]+(/[\w.-]+)+)#(?<iid>\d+)$') { continue }
        $project = $Matches['project']; $iid = [int]$Matches['iid']
        if (-not (Test-AutopilotProject -Autopilot $Autopilot -ProjectPath $project)) { continue }
        if (-not (Test-AutopilotCouncil -OfficeRoot $OfficeRoot -Autopilot $Autopilot -ProjectPath $project -Iid $iid -RequireCurrent).pass) { continue }
        $parts.Add("inbox $($f.Entry.reference)")
    }
    $reasons = @($parts | Sort-Object)
    [pscustomobject]@{ needed = [bool]$reasons.Count; reasons = $reasons; signature = ($reasons -join ' | ') }
}

# What the scout would look at now. $Next is what scripts/council-next.ps1 prints.
function Get-AutoRunScoutWork {
    param([Parameter(Mandatory)]$Next)
    $item = if ($Next.ok -and -not $Next.stale -and $Next.PSObject.Properties['next']) { $Next.next }
    if (-not $item) { return [pscustomobject]@{ needed = $false; reasons = @(); signature = '' } }
    $sig = "scout $($item.ref) $($item.updatedAt)"
    [pscustomobject]@{ needed = $true; reasons = @($sig); signature = $sig }
}

function Read-AutoRunState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{} }
    try { Get-Content -Raw -Encoding utf8 -LiteralPath $Path | ConvertFrom-Json -AsHashtable -DateKind String } catch { @{} }
}

# True when the last session of this kind ended with exactly this work still waiting, less than
# $Minutes ago: starting again now would most likely spend usage on the same result.
function Test-AutoRunBackoff {
    param([Parameter(Mandatory)][string]$StatePath, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][AllowEmptyString()][string]$Signature,
        [int]$Minutes = 60, [datetime]$Now = (Get-Date))
    $s = (Read-AutoRunState $StatePath)[$Kind]
    if (-not $s -or -not $Signature -or $s['signature'] -cne $Signature) { return $false }
    try { $at = [datetimeoffset]::Parse([string]$s['at']).LocalDateTime } catch { return $false }
    ($Now - $at).TotalMinutes -lt $Minutes
}

# Records what was still waiting when a session of this kind ended.
function Save-AutoRunResult {
    param([Parameter(Mandatory)][string]$StatePath, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][AllowEmptyString()][string]$Signature, [datetime]$Now = (Get-Date))
    $state = Read-AutoRunState $StatePath
    $state[$Kind] = [ordered]@{ signature = $Signature; at = $Now.ToString('yyyy-MM-ddTHH:mm:sszzz') }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $StatePath) | Out-Null
    [IO.File]::WriteAllText($StatePath, ($state | ConvertTo-Json -Depth 4), $script:Utf8)
}

Export-ModuleMember -Function Get-AutoRunAutopilotWork, Get-AutoRunScoutWork, Test-AutoRunBackoff, Save-AutoRunResult

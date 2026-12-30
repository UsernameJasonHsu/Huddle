# Autopilot (SPEC §3.14, T29): opens the GitLab issue for one Jira issue, assigned to me, from the draft
# in office/jira/<KEY>/issue-draft.md, without asking me. It is one of the two outward writes that
# .claude/settings.json allows without a G3 prompt, so it takes nothing but the key: every other input
# comes from the office folder and config, and the script checks everything again before writing
# (Invoke-AutopilotIssue in Autopilot.psm1). [CmdletBinding()] rejects any other argument.
#
# Prints JSON: { ok, action: created | exists | refused | failed, key, reason, checks, issue }.
# Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Key)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$scriptsDir = $PSScriptRoot

try {
    Import-Module (Join-Path $PSScriptRoot 'WorkItems.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Autopilot.psm1') -Force
    $config = Get-WorkItemConfig
    if (-not $config.jiraHost) { throw 'jiraHost is not set in config/work-items.json.' }
    $gitlabHost = $config.gitlabHost

    $sync = {
        param($k)
        $json = & pwsh -NoProfile -File (Join-Path $scriptsDir 'jira-sync-check.ps1') -Key $k
        $r = ($json -join "`n") | ConvertFrom-Json -AsHashtable
        if (-not $r['ok']) { return @{ ok = $false; error = $r['error'] } }
        @{ ok = $true; me = $r['me']; issue = $r['issues'] | Where-Object { $_['key'] -ceq $k } | Select-Object -First 1 }
    }.GetNewClosure()
    $labels = {
        param($project)
        $names = [Collections.Generic.List[string]]::new()
        $page = 1
        while ($true) {
            $batch = Invoke-GitLabApi -GitLabHost $gitlabHost -Endpoint "projects/$([uri]::EscapeDataString($project))/labels?per_page=100&page=$page"
            foreach ($l in $batch) { $names.Add([string]$l['name']) }
            if ($batch.Count -lt 100) { break }
            $page++
        }
        $names.ToArray()
    }.GetNewClosure()
    $create = {
        param($project, $body)
        $tmp = [IO.Path]::GetTempFileName()
        try {
            [IO.File]::WriteAllText($tmp, ($body | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
            $out = & glab api --hostname $gitlabHost --method POST "projects/$([uri]::EscapeDataString($project))/issues" `
                --input $tmp -H 'Content-Type: application/json' 2>&1
            if ($LASTEXITCODE -ne 0) { throw "glab api POST issues failed (exit $LASTEXITCODE): $($out -join ' ')" }
            ($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] }) -join "`n" | ConvertFrom-Json -AsHashtable
        }
        finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
    }.GetNewClosure()

    $result = Invoke-AutopilotIssue -Key $Key -OfficeRoot (Join-Path $repoRoot 'office') -Autopilot (Get-AutopilotConfig) `
        -JiraHost $config.jiraHost -Sync $sync -Labels $labels -Create $create
}
catch {
    $result = [ordered]@{ ok = $false; action = 'failed'; key = $Key; reason = $_.Exception.Message; checks = @(); issue = $null }
}
$result | ConvertTo-Json -Depth 6
exit 0

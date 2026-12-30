# T29: auto-issue (SPEC §3.14): opening the GitLab issue for a Jira issue without asking me, only when
# every check passes. GitLab and Jira are scriptblocks here; nothing leaves the machine.

# The -ForEach data below builds drafts and sync rows while Pester discovers the tests, before BeforeAll runs.
BeforeDiscovery {
    function Draft([string]$Project = 'grp/proj', [string]$Title = '[SUPDEV-223] [報表] 匯出報表改為背景產生', [string]$Labels = 'jira, feature, priority::medium', [string]$Body) {
        if ($null -eq $Body -or $Body -eq '') {
            $Body = "> 🤖 AI 起草`n`n## 需求摘要`n匯出報表`n`n## 來源`n`n- Jira：[SUPDEV-223](https://jira.example.invalid/browse/SUPDEV-223)`n"
        }
        "---`nproject: $Project`ntitle: $Title`nlabels: $Labels`n---`n$Body"
    }
    function SyncRow([string]$Action = 'create', [object[]]$Mentions = @(), [object[]]$Linked = @()) {
        [ordered]@{
            ok = $true; me = [ordered]@{ id = 42; username = 'me' }
            issue = [ordered]@{ key = 'SUPDEV-223'; title = 'Large files'; action = $Action; linked = $Linked; mentions = $Mentions }
        }
    }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Office.psm1') -Force
    Import-Module (Join-Path $script:RepoRoot 'scripts' 'Autopilot.psm1') -Force
    $script:T0 = [datetime]::new(2026, 12, 8, 10, 0, 0)
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    $script:Key = 'SUPDEV-223'
    $script:JiraHost = 'jira.example.invalid'
    $script:Link = "[SUPDEV-223](https://jira.example.invalid/browse/SUPDEV-223)"

    function W([string]$Path, [string]$Text) {
        New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
        [IO.File]::WriteAllText($Path, $Text, $script:Utf8)
    }

    function Draft([string]$Project = 'grp/proj', [string]$Title = '[SUPDEV-223] [報表] 匯出報表改為背景產生', [string]$Labels = 'jira, feature, priority::medium', [string]$Body) {
        if ($null -eq $Body -or $Body -eq '') {
            $Body = "> 🤖 AI 起草`n`n## 需求摘要`n匯出報表`n`n## 來源`n`n- Jira：$($script:Link)`n"
        }
        "---`nproject: $Project`ntitle: $Title`nlabels: $Labels`n---`n$Body"
    }

    function New-Fixture([string]$DraftText = (Draft), [hashtable]$Autopilot) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $office = Join-Path $root 'office'
        New-Item -ItemType Directory -Path $office -Force | Out-Null
        if ($null -ne $DraftText) { W (Join-Path $office 'jira' $script:Key 'issue-draft.md') $DraftText }
        $ap = if ($Autopilot) { [pscustomobject]$Autopilot } else {
            [pscustomobject]@{ enabled = $true; projects = @('grp/proj'); jiraProjects = @{ SUPDEV = 'grp/proj' }; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 }
        }
        $calls = [Collections.Generic.List[object]]::new()
        [pscustomobject]@{ Root = $root; Office = $office; Autopilot = $ap; Calls = $calls }
    }

    # Jira sync row for the key as jira-sync-check.ps1 returns it.
    function SyncRow([string]$Action = 'create', [object[]]$Mentions = @(), [object[]]$Linked = @()) {
        [ordered]@{
            ok = $true; me = [ordered]@{ id = 42; username = 'me' }
            issue = [ordered]@{ key = $script:Key; title = 'Large files'; action = $Action; linked = $Linked; mentions = $Mentions }
        }
    }

    function Run($F, $Sync = (SyncRow), [string[]]$Labels = @('jira', 'feature', 'priority::medium', 'frontend'), [string]$Key = $script:Key, [switch]$CreateFails) {
        $calls = $F.Calls
        $createBlock = {
            param($Project, $Body)
            $calls.Add([pscustomobject]@{ Project = $Project; Body = $Body })
            if ($CreateFails) { throw 'HTTP 500' }
            @{ id = 9001; iid = 612; web_url = "https://gitlab.example.invalid/$Project/-/issues/612" }
        }.GetNewClosure()
        $syncRow = $Sync; $labelNames = $Labels
        $syncBlock = { param($k) $syncRow }.GetNewClosure()
        $labelBlock = { param($p) $labelNames }.GetNewClosure()
        Invoke-AutopilotIssue -Key $Key -OfficeRoot $F.Office -Autopilot $F.Autopilot -JiraHost $script:JiraHost `
            -Sync $syncBlock -Labels $labelBlock -Create $createBlock -Now $script:T0
    }

    function Check($Result, [string]$Name) { @($Result.checks | Where-Object name -ceq $Name)[0] }
}

Describe 'Invoke-AutopilotIssue' {
    It 'opens the issue assigned to me, records the result and registers the work item from Jira' {
        $f = New-Fixture
        $r = Run $f
        @($r.checks | Where-Object { -not $_.ok } | ForEach-Object { "$($_.name): $($_.detail)" }) | Should -BeNullOrEmpty
        $r.ok | Should -BeTrue
        $r.action | Should -Be 'created'
        $r.issue.reference | Should -Be 'grp/proj#612'
        $f.Calls.Count | Should -Be 1
        $body = $f.Calls[0].Body
        $f.Calls[0].Project | Should -Be 'grp/proj'
        $body.title | Should -Be '[SUPDEV-223] [報表] 匯出報表改為背景產生'
        $body.labels | Should -Be 'jira,feature,priority::medium'
        $body.assignee_id | Should -Be 42
        $body.description | Should -Match ([regex]::Escape($script:Link))
        $body.description | Should -Not -Match '^---'

        $result = Get-Content -Raw -Encoding utf8 (Join-Path $f.Office 'jira' $script:Key 'result.json') | ConvertFrom-Json
        $result.iid | Should -Be 612
        $result.project | Should -Be 'grp/proj'
        $s = Get-OfficeWorkItem -OfficeRoot $f.Office -Id 'grp-proj-612'
        $s.state | Should -Be 'NEW'
        $s.source.jiraKey | Should -Be $script:Key
        Get-Content -Raw -Encoding utf8 (Join-Path $f.Office 'work' 'grp-proj-612' 'thread.md') | Should -Match 'SUPDEV-223'
    }

    It 'does not open a second issue when the key already has a result' {
        $f = New-Fixture
        $null = Run $f
        $r = Run $f
        $r.ok | Should -BeTrue
        $r.action | Should -Be 'exists'
        $f.Calls.Count | Should -Be 1
    }

    It 'refuses a malformed key without reading anything: <key>' -ForEach @(
        @{ key = 'supdev-223' }
        @{ key = 'SUPDEV-223; glab api --method POST x' }
        @{ key = '../SUPDEV-223' }
        @{ key = 'SUPDEV' }
    ) {
        $f = New-Fixture
        $r = Run $f -Key $key
        $r.ok | Should -BeFalse
        $r.action | Should -Be 'refused'
        (Check $r 'key-format').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'refuses when <case>, and calls no write' -ForEach @(
        @{ case = 'autopilot is disabled'; check = 'autopilot-enabled'; ap = @{ enabled = $false; projects = @('grp/proj'); jiraProjects = @{ SUPDEV = 'grp/proj' }; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 } }
        @{ case = 'the Jira project is not mapped'; check = 'jira-project-mapped'; ap = @{ enabled = $true; projects = @('grp/proj'); jiraProjects = @{ OTHER = 'grp/proj' }; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 } }
        @{ case = 'the mapped project is not listed'; check = 'project-listed'; ap = @{ enabled = $true; projects = @('grp/x'); jiraProjects = @{ SUPDEV = 'grp/proj' }; maxIssuesPerPass = 3; maxDeliveriesPerPass = 1 } }
    ) {
        $f = New-Fixture -Autopilot $ap
        $r = Run $f
        $r.ok | Should -BeFalse
        (Check $r $check).ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'refuses a draft that <case>' -ForEach @(
        @{ case = 'does not exist'; draft = $null; check = 'draft' }
        @{ case = 'has no front matter'; draft = 'just text'; check = 'draft' }
        @{ case = 'names another project'; draft = (Draft -Project 'grp/other'); check = 'draft-project' }
        @{ case = 'has a title without the key'; draft = (Draft -Title '[報表] 匯出報表'); check = 'title' }
        @{ case = 'has a title over 70 characters'; draft = (Draft -Title ('[SUPDEV-223] ' + ('長' * 60))); check = 'title' }
        @{ case = 'does not link the Jira issue'; draft = (Draft -Body "> 🤖 AI 起草`n`nJira：SUPDEV-223`n"); check = 'jira-link' }
        @{ case = 'links another host'; draft = (Draft -Body "> 🤖 AI 起草`n`n[SUPDEV-223](https://evil.example.invalid/browse/SUPDEV-223)`n"); check = 'jira-link' }
        @{ case = 'has no AI line'; draft = (Draft -Body "## 來源`n- Jira：[SUPDEV-223](https://jira.example.invalid/browse/SUPDEV-223)`n"); check = 'ai-line' }
        @{ case = 'has no jira label'; draft = (Draft -Labels 'feature, priority::medium'); check = 'labels' }
        @{ case = 'uses a label the project does not have'; draft = (Draft -Labels 'jira, feature, made-up'); check = 'labels' }
    ) {
        $f = New-Fixture -DraftText $draft
        $r = Run $f
        $r.ok | Should -BeFalse
        (Check $r $check).ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'refuses when GitLab already has a linked issue, or one that only mentions the key' -ForEach @(
        @{ sync = (SyncRow -Action 'reassign' -Linked @(@{ reference = 'grp/proj#5'; assignee = 'someone' })); check = 'no-linked-issue' }
        @{ sync = (SyncRow -Action 'none' -Linked @(@{ reference = 'grp/proj#5'; assignee = 'me' })); check = 'no-linked-issue' }
        @{ sync = (SyncRow -Mentions @(@{ reference = 'grp/proj#9'; title = 'SUPDEV-223 large files' })); check = 'no-mentions' }
    ) {
        $f = New-Fixture
        $r = Run $f -Sync $sync
        $r.ok | Should -BeFalse
        (Check $r $check).ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'refuses when the Jira issue is no longer assigned to me or the read failed' -ForEach @(
        @{ sync = [ordered]@{ ok = $true; me = [ordered]@{ id = 42; username = 'me' }; issue = $null } }
        @{ sync = [ordered]@{ ok = $false; error = 'Jira returned 401' } }
    ) {
        $f = New-Fixture
        $r = Run $f -Sync $sync
        $r.ok | Should -BeFalse
        (Check $r 'jira-assigned').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0
    }

    It 'stops at maxIssuesPerPass issues within 10 minutes' {
        $f = New-Fixture -Autopilot @{ enabled = $true; projects = @('grp/proj'); jiraProjects = @{ SUPDEV = 'grp/proj' }; maxIssuesPerPass = 1; maxDeliveriesPerPass = 1 }
        W (Join-Path $f.Office 'jira' 'SUPDEV-1' 'result.json') (@{ key = 'SUPDEV-1'; createdAt = $script:T0.AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:sszzz') } | ConvertTo-Json)
        $r = Run $f
        $r.ok | Should -BeFalse
        (Check $r 'rate-limit').ok | Should -BeFalse
        $f.Calls.Count | Should -Be 0

        W (Join-Path $f.Office 'jira' 'SUPDEV-1' 'result.json') (@{ key = 'SUPDEV-1'; createdAt = $script:T0.AddMinutes(-11).ToString('yyyy-MM-ddTHH:mm:sszzz') } | ConvertTo-Json)
        (Run $f).ok | Should -BeTrue
    }

    It 'reports a failed create without writing a result' {
        $f = New-Fixture
        $r = Run $f -CreateFails
        $r.ok | Should -BeFalse
        $r.action | Should -Be 'failed'
        $r.reason | Should -Match 'HTTP 500'
        Test-Path (Join-Path $f.Office 'jira' $script:Key 'result.json') | Should -BeFalse
    }
}

Describe 'auto-issue.ps1' {
    It 'takes -Key and nothing else' {
        $cmd = Get-Command (Join-Path $script:RepoRoot 'scripts' 'auto-issue.ps1')
        @($cmd.Parameters.Keys | Where-Object { $_ -notin [Management.Automation.PSCmdlet]::CommonParameters }) | Should -Be @('Key')
    }

    It 'rejects an unknown argument' {
        $out = pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'auto-issue.ps1') -Key 'SUPDEV-1' -OfficeRoot 'C:\x' 2>&1
        $LASTEXITCODE | Should -Not -Be 0
        ($out -join "`n") | Should -Match 'OfficeRoot'
    }
}

Describe 'Get-AutopilotConfig jiraProjects' {
    It 'reads the Jira project map' {
        $p = Join-Path $TestDrive 'ap-jira.json'
        [IO.File]::WriteAllText($p, '{ "enabled": true, "projects": ["a/b"], "jiraProjects": { "SUPDEV": "a/b" } }')
        (Get-AutopilotConfig -Path $p).jiraProjects['SUPDEV'] | Should -Be 'a/b'
    }

    It 'is empty when left out' {
        $p = Join-Path $TestDrive 'ap-nojira.json'
        [IO.File]::WriteAllText($p, '{ "enabled": true, "projects": ["a/b"] }')
        @((Get-AutopilotConfig -Path $p).jiraProjects.Keys).Count | Should -Be 0
    }

    It 'rejects a malformed map: <json>' -ForEach @(
        @{ json = '{ "enabled": true, "projects": [], "jiraProjects": ["a/b"] }' }
        @{ json = '{ "enabled": true, "projects": [], "jiraProjects": { "sup": "a/b" } }' }
        @{ json = '{ "enabled": true, "projects": [], "jiraProjects": { "SUP": "" } }' }
    ) {
        $p = Join-Path $TestDrive "ap-bad-$([guid]::NewGuid().ToString('N')).json"
        [IO.File]::WriteAllText($p, $json)
        { Get-AutopilotConfig -Path $p } | Should -Throw '*autopilot config*'
    }
}

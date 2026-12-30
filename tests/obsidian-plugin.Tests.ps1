
BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:Plugin = Join-Path $script:RepoRoot 'obsidian' 'huddle-office'
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    # characters.js is my own and optional: the copy that is given to others has none.
    $script:Files = @('manifest.json', 'main.js', 'styles.css', 'three-view.js', 'three.lib.js') + @(if (Test-Path (Join-Path $script:Plugin 'characters.js')) { 'characters.js' })
    function New-PluginFixture([switch]$NoObsidian) {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $vault = Join-Path $root 'vault'
        $null = New-Item -ItemType Directory -Path $(if ($NoObsidian) { $vault } else { Join-Path $vault '.obsidian' }) -Force
        $config = Join-Path $root 'office.json'
        [IO.File]::WriteAllText($config, (@{ vaultPath = $vault } | ConvertTo-Json), $script:Utf8)
        [pscustomobject]@{ Root = $root; Vault = $vault; Config = $config; Office = (Join-Path $root 'office'); Target = [IO.Path]::Combine($vault, '.obsidian', 'plugins', 'huddle-office') }
    }
    function Install($F, [switch]$DryRun) {
        pwsh -NoProfile -File (Join-Path $script:RepoRoot 'scripts' 'install-obsidian-plugin.ps1') -ConfigPath $F.Config -OfficeRoot $F.Office -DryRun:$DryRun | ConvertFrom-Json
    }
}

Describe 'The Huddle office plugin' {
    It 'passes its own tests under node' -Skip:(-not (Get-Command node -ErrorAction Ignore)) {
        $out = & node --test (Join-Path $script:Plugin 'main.test.js') (Join-Path $script:Plugin 'three-view.test.js') 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($out -join "`n")
    }
}

Describe 'install-obsidian-plugin.ps1' {
    It 'copies the plugin files and points the plugin at the office, without turning it on' {
        $f = New-PluginFixture
        $r = Install $f
        $r.ok | Should -BeTrue
        @($r.files | ForEach-Object name) | Should -Be $script:Files
        @($r.files | ForEach-Object result) | Should -Be (@('created') * $script:Files.Count)
        $r.data | Should -Be 'created'
        $r.enabled | Should -BeFalse
        foreach ($name in $script:Files) {
            [IO.File]::ReadAllText((Join-Path $f.Target $name)) | Should -BeExactly ([IO.File]::ReadAllText((Join-Path $script:Plugin $name)))
        }
        (Get-Content -Raw (Join-Path $f.Target 'data.json') | ConvertFrom-Json).officeRoot | Should -Be ([IO.Path]::GetFullPath($f.Office))
        Test-Path -LiteralPath (Join-Path $f.Vault '.obsidian' 'community-plugins.json') | Should -BeFalse
    }
    It 'updates a changed file, keeps my settings, and says when the plugin is enabled' {
        $f = New-PluginFixture
        $null = Install $f
        [IO.File]::WriteAllText((Join-Path $f.Target 'main.js'), 'old', $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $f.Target 'data.json'), '{"officeRoot":"D:\\mine"}', $script:Utf8)
        [IO.File]::WriteAllText((Join-Path $f.Vault '.obsidian' 'community-plugins.json'), '["huddle-office"]', $script:Utf8)
        $r = Install $f
        @($r.files | ForEach-Object result) | Should -Be @($script:Files | ForEach-Object { if ($_ -ceq 'main.js') { 'updated' } else { 'unchanged' } })
        $r.data | Should -Be 'kept'
        $r.enabled | Should -BeTrue
        (Get-Content -Raw (Join-Path $f.Target 'data.json') | ConvertFrom-Json).officeRoot | Should -Be 'D:\mine'
    }
    It 'writes nothing with -DryRun' {
        $f = New-PluginFixture
        $r = Install $f -DryRun
        @($r.files | ForEach-Object result) | Should -Be (@('created') * $script:Files.Count)
        Test-Path -LiteralPath $f.Target | Should -BeFalse
    }
    It 'refuses a vault Obsidian has never opened, and a config without a vault' {
        $f = New-PluginFixture -NoObsidian
        $r = Install $f
        $r.ok | Should -BeFalse
        $r.error | Should -Match '\.obsidian'
        [IO.File]::WriteAllText($f.Config, '{}', $script:Utf8)
        (Install $f).error | Should -Match 'vaultPath'
    }
}

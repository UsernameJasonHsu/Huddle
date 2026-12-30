# Copies the Huddle office plugin (obsidian/huddle-office: manifest.json, main.js, styles.css, and for the
# free-camera view three-view.js and three.lib.js) into the
# vault of config/office.json, <vaultPath>/.obsidian/plugins/huddle-office/, and, when the plugin has no
# settings yet, writes data.json with this repo's office folder so the view finds it (SPEC §3.15).
# It does not turn the plugin on: Obsidian only loads it once I switch restricted mode off and enable
# "Huddle office" under Settings → Community plugins, and that list is never edited here.
# Local only: writes that one folder. Run it only when I ask to install or update the plugin.
# -DryRun writes nothing. Prints JSON:
#   { ok, target, files: [ { name, result: created | updated | unchanged } ], data: created | kept, enabled }
# On failure: { ok: false, error }. Always exits 0.
param(
    [string]$ConfigPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config' 'office.json'),
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'),
    [string]$Source = (Join-Path (Split-Path -Parent $PSScriptRoot) 'obsidian' 'huddle-office'),
    [switch]$DryRun
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
try {
    $config = Get-Content -Raw -Encoding utf8 -LiteralPath $ConfigPath | ConvertFrom-Json -AsHashtable
    $vault = if ($config -is [Collections.IDictionary] -and $config.ContainsKey('vaultPath')) { [string]$config['vaultPath'] }
    if (-not $vault) { throw "No vaultPath in '$ConfigPath': there is no vault to install the plugin into." }
    if (-not (Test-Path -LiteralPath $vault -PathType Container)) { throw "vaultPath '$vault' does not exist." }
    $settings = Join-Path $vault '.obsidian'
    if (-not (Test-Path -LiteralPath $settings -PathType Container)) { throw "'$vault' has no .obsidian folder: open it in Obsidian once first." }
    $target = [IO.Path]::Combine($settings, 'plugins', 'huddle-office')
    # characters.js (what the bosses and I look like) is optional: without it the figures are plain.
    $names = @('manifest.json', 'main.js', 'styles.css', 'three-view.js', 'three.lib.js') + @(if (Test-Path -LiteralPath (Join-Path $Source 'characters.js') -PathType Leaf) { 'characters.js' })
    $files = foreach ($name in $names) {
        $from = Join-Path $Source $name
        if (-not (Test-Path -LiteralPath $from -PathType Leaf)) { throw "'$from' is missing." }
        $text = [IO.File]::ReadAllText($from)
        $to = Join-Path $target $name
        $result = if (-not (Test-Path -LiteralPath $to)) { 'created' } elseif ([IO.File]::ReadAllText($to) -ceq $text) { 'unchanged' } else { 'updated' }
        if ($result -cne 'unchanged' -and -not $DryRun) {
            $null = New-Item -ItemType Directory -Path $target -Force
            [IO.File]::WriteAllText($to, $text, $utf8)
        }
        [ordered]@{ name = $name; result = $result }
    }
    $dataPath = Join-Path $target 'data.json'
    $data = if (Test-Path -LiteralPath $dataPath) { 'kept' } else { 'created' }
    if ($data -ceq 'created' -and -not $DryRun) {
        $null = New-Item -ItemType Directory -Path $target -Force
        [IO.File]::WriteAllText($dataPath, (([ordered]@{ officeRoot = [IO.Path]::GetFullPath($OfficeRoot) } | ConvertTo-Json) + "`n"), $utf8)
    }
    $listPath = Join-Path $settings 'community-plugins.json'
    $enabled = (Test-Path -LiteralPath $listPath) -and (@(Get-Content -Raw -Encoding utf8 -LiteralPath $listPath | ConvertFrom-Json) -contains 'huddle-office')
    $out = [ordered]@{ ok = $true; target = $target; files = @($files); data = $data; enabled = [bool]$enabled }
}
catch { $out = [ordered]@{ ok = $false; error = $_.Exception.Message } }
$out | ConvertTo-Json -Depth 5
exit 0

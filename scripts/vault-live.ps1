# Rewrites the office overview in the Obsidian vault, so each open work item's card says what an agent
# is doing on it right now (SPEC §3.15). Run by the huddle-board mod while an agent works; it reads
# office/work/<id>/live.json, which the mod writes. Loads only Vault.psm1, not the whole office, so a
# run stays short. Local only: writes <vaultPath>/辦公室總覽.canvas and nothing else, and only when its
# text changed. No page is exported and nothing is read from the vault. Prints JSON:
#   { ok, result: created | updated | unchanged | none }   (none: no vault configured)
# On failure: { ok: false, error }. Always exits 0.
param([string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'))
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
try {
    $out = [ordered]@{ ok = $true; result = 'none' }
    $configPath = [IO.Path]::Combine((Split-Path -Parent $OfficeRoot), 'config', 'office.json')
    $workRoot = Join-Path $OfficeRoot 'work'
    if ((Test-Path -LiteralPath $configPath) -and (Test-Path -LiteralPath $workRoot)) {
        $config = Get-Content -Raw -Encoding utf8 -LiteralPath $configPath | ConvertFrom-Json -AsHashtable
        $vault = if ($config -is [Collections.IDictionary] -and $config.ContainsKey('vaultPath')) { [string]$config['vaultPath'] }
        if ($vault) {
            if (-not (Test-Path -LiteralPath $vault -PathType Container)) { throw "vaultPath '$vault' does not exist." }
            Import-Module (Join-Path $PSScriptRoot 'Vault.psm1') -Force
            $dirs = @(Get-ChildItem -LiteralPath $workRoot -Directory | ForEach-Object FullName | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'status.json') })
            $out.result = "$(Export-VaultOverview -VaultPath (Resolve-Path -LiteralPath $vault).ProviderPath -WorkDirs $dirs)"
        }
    }
}
catch { $out = [ordered]@{ ok = $false; error = $_.Exception.Message } }
$out | ConvertTo-Json -Compress
exit 0

# Copies the /team set (claude-home/) into the user's Claude Code folder (~/.claude), so this
# repository is where those files are kept and changed.
#   pwsh -NoProfile -File scripts/install-claude-home.ps1 [-Target <folder>] [-DryRun]
# It only adds or overwrites the files listed in claude-home/; it deletes nothing and does not
# touch settings.json. Prints one JSON object: which files were new, updated or already the same.
param([string]$Target = (Join-Path $HOME '.claude'), [switch]$DryRun)

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path -Parent $PSScriptRoot) 'claude-home'
$created = @(); $updated = @(); $same = @()

foreach ($file in Get-ChildItem -LiteralPath $source -Recurse -File -Force) {
    $rel = [IO.Path]::GetRelativePath($source, $file.FullName)
    if ($rel -eq 'README.md') { continue }
    $dest = Join-Path $Target $rel
    if (Test-Path -LiteralPath $dest) {
        if ((Get-FileHash -LiteralPath $dest).Hash -eq (Get-FileHash -LiteralPath $file.FullName).Hash) { $same += $rel; continue }
        $updated += $rel
    }
    else { $created += $rel }
    if (-not $DryRun) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        Copy-Item -LiteralPath $file.FullName -Destination $dest -Force
    }
}

[ordered]@{ ok = $true; dryRun = [bool]$DryRun; target = $Target; created = $created; updated = $updated; same = $same } |
    ConvertTo-Json -Depth 4

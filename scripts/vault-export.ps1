# Writes work items as Markdown pages into the Obsidian vault (SPEC §3.15): <vaultPath>/work/<id>.md.
# Delivery and the retention pass do the same on their own; this is the export by hand. Local only, and
# nothing in office/ changes.
#   -Id <id>   one work item, in any state
#   -All       every work item that was DELIVERED
#   -DryRun    reports what would be written and writes nothing
# Prints JSON: { ok, dryRun, items: [ { id, path, result: created|updated|unchanged, files, filesSource, notes, replay } ],
# errors: [ { id, error } ] }; `ok` is false when any item failed. When nothing could start (no
# `vaultPath`, no such folder): { ok: false, error }. Always exits 0 so the caller reads the JSON.
[CmdletBinding()]
param(
    [Parameter(Mandatory, ParameterSetName = 'One')][string]$Id,
    [Parameter(Mandatory, ParameterSetName = 'All')][switch]$All,
    [switch]$DryRun,
    [string]$OfficeRoot = (Join-Path (Split-Path -Parent $PSScriptRoot) 'office'),
    [string]$ConfigPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'config' 'office.json')
)
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    Import-Module (Join-Path $PSScriptRoot 'Office.psm1') -Force
    $config = Get-OfficeConfig -Path $ConfigPath
    if (-not (Get-OfficeVaultPath -Config $config)) { throw "office config: 'vaultPath' is not set, so there is no vault to export to." }
    $ids = if ($All) {
        $work = Join-Path $OfficeRoot 'work'
        @(if (Test-Path -LiteralPath $work) {
            Get-ChildItem -LiteralPath $work -Directory | Sort-Object Name |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'status.json') } |
                Where-Object { (Get-OfficeWorkItem -OfficeRoot $OfficeRoot -Id $_.Name).state -ceq 'DELIVERED' } | ForEach-Object Name
        })
    }
    else { @($Id) }
    $items = [Collections.Generic.List[object]]::new()
    $errors = [Collections.Generic.List[object]]::new()
    foreach ($i in $ids) {
        try { $items.Add((Export-OfficeWorkItem -OfficeRoot $OfficeRoot -Config $config -Id $i -DryRun:$DryRun)) }
        catch { $errors.Add([ordered]@{ id = $i; error = $_.Exception.Message }) }
    }
    $out = [ordered]@{ ok = ($errors.Count -eq 0); dryRun = [bool]$DryRun; items = $items.ToArray(); errors = $errors.ToArray() }
}
catch {
    $out = [ordered]@{ ok = $false; error = $_.Exception.Message }
}
$out | ConvertTo-Json -Depth 5
exit 0

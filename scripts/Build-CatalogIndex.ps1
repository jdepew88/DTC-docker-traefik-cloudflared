#requires -version 5.1
# Regenerates catalog\index.json: the lightweight index of the curated catalog (sections, verification classes,
# resource estimates and download sizes) used for browsing, bundles and package-size accounting. Reads only the
# manifests in catalog\apps; download sizes come from each manifest's "download" record when present.
# Run after adding or changing a manifest; tests\Test-Repositories.ps1 fails when the index is out of date.
param([string]$Repo = '', [switch]$Check)
if (-not $Repo) { $Repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }
$ErrorActionPreference = 'Stop'
foreach ($m in 'SafeFetch', 'AppSources', 'AppCatalog', 'Repositories') { Import-Module (Join-Path $Repo "lib\$m.psm1") -Force }
$apps = @(Get-CatalogApps -CatalogDir (Join-Path $Repo 'catalog'))
$idx = New-CatalogIndex $apps
foreach ($a in $idx.apps) {
  $m = @($apps | Where-Object { $_.id -eq $a.id })[0].manifest
  $d = $(if ($m.PSObject.Properties['download']) { $m.download } else { $null })
  $a.downloadMB = $(if ($d -and $null -ne $d.compressedMB) { [int]$d.compressedMB } else { $null })
}
$json = ($idx | ConvertTo-Json -Depth 8) -replace "`r`n", "`n"
$path = Join-Path $Repo 'catalog\index.json'
if ($Check) {
  $cur = $(if (Test-Path -LiteralPath $path) { ([IO.File]::ReadAllText($path)) -replace "`r`n", "`n" } else { '' })
  if ($cur.TrimEnd() -ne $json.TrimEnd()) { Write-Output 'catalog\index.json is out of date: run scripts\Build-CatalogIndex.ps1'; exit 1 }
  Write-Output 'catalog\index.json is up to date'; exit 0
}
[IO.File]::WriteAllText($path, $json + "`n", (New-Object Text.UTF8Encoding($false)))
Write-Output "Wrote $path ($($idx.apps.Count) apps)"

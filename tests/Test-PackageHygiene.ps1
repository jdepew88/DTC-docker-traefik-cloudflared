#requires -version 5.1
<#
.SYNOPSIS
  Package size budget and repository hygiene: what DTC distributes stays small and text-based, and nothing that
  belongs to a deployment, a test run or an application payload is tracked or installed.

.DESCRIPTION
  Reads only the git index and the working tree. Checks:
    - no Docker image archives, disk images, databases, dependency folders, browser test artifacts, logs, backups,
      caches or temporary deployment folders are tracked;
    - no tracked file is larger than 1 MB;
    - size budgets (measured baseline 2026-11-28, DTC 1.4.2: source tree 4.04 MB, installed package 3.02 MB,
      catalog 184 KB for 36 manifests) with headroom: tree <= 6 MB, installed package <= 4.5 MB, catalog <= 900 KB,
      a single manifest <= 40 KB;
    - no credentials or personal values: token formats, private keys, user-profile paths and e-mail addresses other
      than documentation examples. Deployment-specific values (your own domains, addresses) can be listed one per
      line in %LOCALAPPDATA%\TraefikProxy\private-patterns.txt (never committed); they are checked too.
  Prints the measured sizes so release reports can quote them.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-PackageHygiene.ps1
#>
[CmdletBinding()]
param([string]$Repo = '', [string]$PrivatePatterns = '')
if (-not $Repo) { $Repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path) }

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow'; INFO = 'Cyan' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name $Detail } else { Add-Result 'FAIL' $Name $Detail } }
function Format-Size([int64]$b) { if ($b -ge 1MB) { '{0:N2} MB' -f ($b / 1MB) } else { '{0:N0} KB' -f ($b / 1KB) } }

Push-Location $Repo
try {
  $files = @(git ls-files -co --exclude-standard | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) })
} finally { Pop-Location }
$sizes = @{}
foreach ($f in $files) { $sizes[$f] = (Get-Item -LiteralPath (Join-Path $Repo $f)).Length }

# --- Forbidden content ------------------------------------------------------------------------------------------------
$forbidden = [ordered]@{
  'Docker image or disk archives' = '\.(tar|tar\.gz|tgz|oci|img|iso|vhdx?|qcow2|vmdk|squashfs)$'
  'databases and dumps' = '\.(db|sqlite3?|sql\.gz|dump|rdb|aof|mdb|ldb)$|(^|/)(pgdata|mysql|mariadb)/'
  'dependency caches' = '(^|/)(node_modules|bower_components|\.venv|venv|__pycache__|\.npm|\.yarn)(/|$)'
  'browser test artifacts' = '(^|/)(screens?|screenshots|test-results|playwright-report|traces?)/|\.(png|jpe?g|webm|mp4|har)$'
  'logs and temporary files' = '\.(log|tmp|bak|swp)$|(^|/)(logs|tmp|temp)/'
  'backups, caches and deployment folders' = '(^|/)(backups?|cache|dtc-upgrade|dtc-ram-snapshots|applications|DockerProjects)/'
  'secrets and local state' = '(^|/)(\.env|credentials\.txt|secrets/.+|.*\.pem|.*\.key|id_(rsa|ed25519))$'
}
# Shipped binaries that are part of the product (the browser icon is SVG; nothing else binary is expected).
$allowed = @('webui/icon.svg')
foreach ($k in $forbidden.Keys) {
  $hits = @($files | Where-Object { $allowed -notcontains $_ -and $_ -match $forbidden[$k] -and $_ -notmatch '\.example(\.|$)' })
  Test-Condition "hygiene: no $k are tracked" ($hits.Count -eq 0) (($hits | Select-Object -First 8) -join ', ')
}
$large = @($files | Where-Object { $sizes[$_] -gt 1MB })
Test-Condition 'hygiene: no tracked file is larger than 1 MB' ($large.Count -eq 0) ($large -join ', ')
$gi = [IO.File]::ReadAllText((Join-Path $Repo '.gitignore'))
Test-Condition 'hygiene: .gitignore keeps repository caches, logs and backups out' ($gi -match '(?m)^cache/' -and $gi -match '(?m)^logs/' -and $gi -match '(?m)^backups/') ''

# --- Size budgets -----------------------------------------------------------------------------------------------------
$tree = ($sizes.Values | Measure-Object -Sum).Sum
$catalog = (@($files | Where-Object { $_ -like 'catalog/*' } | ForEach-Object { $sizes[$_] }) | Measure-Object -Sum).Sum
$recipes = @($files | Where-Object { $_ -like 'catalog/apps/*.json' })
$recipeBytes = (@($recipes | ForEach-Object { $sizes[$_] }) | Measure-Object -Sum).Sum
$maxRecipe = @($recipes | Sort-Object { $sizes[$_] } -Descending)[0]
$tests = (@($files | Where-Object { $_ -like 'tests/*' } | ForEach-Object { $sizes[$_] }) | Measure-Object -Sum).Sum
$docs = (@($files | Where-Object { $_ -like 'docs/*' -or $_ -like '*.md' } | ForEach-Object { $sizes[$_] }) | Measure-Object -Sum).Sum
$core = (@($files | Where-Object { $_ -match '^(lib|webui|launcher|scripts)/' -or $_ -match '^[^/]+\.(ps1|cmd|yaml)$' } | ForEach-Object { $sizes[$_] }) | Measure-Object -Sum).Sum
# The installed package: the files install.ps1 manages.
$inst = [IO.File]::ReadAllText((Join-Path $Repo 'install.ps1'))
$block = [regex]::Match($inst, '(?s)\$ManagedFiles\s*=\s*@\((.*?)\r?\n\)').Groups[1].Value
$managed = @([regex]::Matches($block, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value.Replace('\', '/') } | Select-Object -Unique)
$missing = @($managed | Where-Object { -not $sizes.ContainsKey($_) })
$package = (@($managed | Where-Object { $sizes.ContainsKey($_) } | ForEach-Object { $sizes[$_] }) | Measure-Object -Sum).Sum
Test-Condition 'package: every file the installer manages exists in the source' ($missing.Count -eq 0) ($missing -join ', ')
$newRecipes = @($recipes | Where-Object { $managed -notcontains $_ })
Test-Condition 'package: every catalog recipe and the catalog index ship with the installer' ($newRecipes.Count -eq 0 -and $managed -contains 'catalog/index.json' -and $managed -contains 'catalog/bundles.json') (($newRecipes | Select-Object -First 10) -join ', ')
Add-Result 'INFO' 'sizes' ("tree $(Format-Size $tree); installed package $(Format-Size $package) ($($managed.Count) files); core $(Format-Size $core); catalog $(Format-Size $catalog) ($($recipes.Count) recipes, $(Format-Size $recipeBytes), largest $maxRecipe $(Format-Size $sizes[$maxRecipe])); tests $(Format-Size $tests); docs $(Format-Size $docs)")
Test-Condition 'budget: source tree <= 6 MB (baseline 4.04 MB)' ($tree -le 6MB) (Format-Size $tree)
Test-Condition 'budget: installed package <= 4.5 MB (baseline 3.02 MB)' ($package -le 4.5MB) (Format-Size $package)
Test-Condition 'budget: catalog metadata <= 900 KB (baseline 184 KB for 36 manifests)' ($catalog -le 900KB) (Format-Size $catalog)
Test-Condition 'budget: every recipe <= 40 KB of text' ($sizes[$maxRecipe] -le 40KB) "$maxRecipe $(Format-Size $sizes[$maxRecipe])"

# --- Credentials and personal values ----------------------------------------------------------------------------------
$patterns = [ordered]@{
  'API tokens' = '(ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|tskey-(auth|client)-[A-Za-z0-9]{10,}|xox[abp]-[A-Za-z0-9-]{20,}|AKIA[0-9A-Z]{16}|sk-ant-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{40,})'
  'private keys' = '-----BEGIN (RSA |EC |OPENSSH |)PRIVATE KEY-----'
  'user-profile paths' = '[A-Za-z]:\\Users\\(?!<|%|\$|Public\\|Default\\|you\\|YourName\\|me\\|user\\|name\\)[A-Za-z0-9._-]+\\'
  'personal e-mail addresses' = '[A-Za-z0-9._%+-]+@(gmail|googlemail|outlook|hotmail|icloud|yahoo|proton|protonmail)\.(com|me|ch)'
}
# Fictional values that tests and placeholders use on purpose (redaction fixtures, an input placeholder).
$fixtureLiterals = @('C:\Users\Alex\', 'ghp_abcdefghijklmnopqrstuvwxyz0123', 'you@gmail.com')
$private = $(if ($PrivatePatterns) { $PrivatePatterns } else { Join-Path $env:LOCALAPPDATA 'TraefikProxy\private-patterns.txt' })
$privateCount = 0
if (Test-Path -LiteralPath $private) { $n = 0; foreach ($l in [IO.File]::ReadAllLines($private)) { $t = $l.Trim(); if ($t -and -not $t.StartsWith('#')) { $n++; $patterns["private value $n"] = [regex]::Escape($t) } }; $privateCount = $n }
$text = @($files | Where-Object { $_ -notmatch '\.(svg|png|ico)$' -and $sizes[$_] -lt 1MB })
# The public copyright attribution of the top-level LICENSE ("Copyright (c) <year> <holder>") is published on purpose.
# Only that one line of that one file is left out, and only for the deployment-specific values: the holder's name
# anywhere else (including elsewhere in LICENSE) is still reported.
function Remove-PublicAttribution([string]$File, [string]$Content) {
  if ($File -ne 'LICENSE') { return $Content }
  return [regex]::Replace($Content, '(?m)^[ 	]*Copyright \([cC]\) \d{4}(-\d{4})?[ 	]+[^
]*$', '')
}
$probe = "MIT License`n`nCopyright (c) 2026 Example Holder`n`nExample Holder lives at example.test`n"
$probeLeft = Remove-PublicAttribution 'LICENSE' $probe
Test-Condition 'secrets: the LICENSE attribution exemption covers only the copyright line' (($probeLeft -notmatch 'Copyright') -and ($probeLeft -match 'Example Holder lives') -and ((Remove-PublicAttribution 'README.md' $probe) -match 'Copyright \(c\) 2026 Example Holder')) ''
foreach ($k in $patterns.Keys) {
  $rx = New-Object Text.RegularExpressions.Regex($patterns[$k], [Text.RegularExpressions.RegexOptions]::IgnoreCase)
  $hits = @(foreach ($f in $text) { if ($f -eq 'tests/Test-PackageHygiene.ps1') { continue }; $c = [IO.File]::ReadAllText((Join-Path $Repo $f)); foreach ($ok in $fixtureLiterals) { $c = $c.Replace($ok, '') }; if ($k -like 'private value *') { $c = Remove-PublicAttribution $f $c }; if ($rx.IsMatch($c)) { $f } })
  Test-Condition "secrets: no $k in tracked files" ($hits.Count -eq 0) (($hits | Select-Object -First 8) -join ', ')
}
if (-not $privateCount) { Add-Result 'SKIP' 'secrets: deployment-specific values' "no $private (optional, never committed)" }

$pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
Write-Host ''
Write-Host "$pass passed, $fail failed"
if ($fail) { exit 1 }

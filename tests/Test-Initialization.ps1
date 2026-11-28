#requires -version 5.1
<#
.SYNOPSIS
  Application initialization framework (lib\AppInitialization.psm1): recipe registry, the Apache Guacamole recipe,
  idempotence, resumption, already-initialized detection, the publication gate and credential handling.

.DESCRIPTION
  Without -Live: offline checks with a simulated executor (no Docker). With -Live: disposable Guacamole instances
  (guacamole/guacamole 1.6.0 + PostgreSQL 16, the images of the curated catalog entry; never pulled when missing ->
  SKIP) on their own network, named tpx-ini-<id>; production containers are only read (IDs and start times compared
  before and after). Live checks: database schema setup into an empty database (initdb.sh), administrator creation,
  sign-in with the new administrator, default credential replaced and the account disabled, guacadmin/guacadmin
  refused, a second run changes nothing, an interrupted run (sign-in check failing) resumes, an instance initialized
  by someone else is left untouched, and the generated password appears in no journal, container definition or log.
  About 700 MB of memory; stops before starting anything when less than 1.5 GB is free.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-Initialization.ps1 -Live
#>
[CmdletBinding()]
param([switch]$Live)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\TraefikProxy.psm1') -Force
Import-Module (Join-Path $repo 'lib\AppCatalog.psm1') -Force
Import-Module (Join-Path $repo 'lib\AppInitialization.psm1') -Force
Import-Module (Join-Path $repo 'tests\TestResources.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
function Steps($J) { (@($J.steps) | ForEach-Object { "$($_.id)=$($_.status)" }) -join ',' }

# ===== Offline =====================================================================================================
$recipe = Find-InitializationRecipe -Image 'guacamole/guacamole:1.6.0@sha256:f344085e618bb05e22b964b0208dbd06d3468275bac70206f93805245e067b40'
Test-Condition 'registry: the Guacamole image selects the automated recipe; a manifest can only name built-in ids; unknown images get none' (
  $recipe -and $recipe.id -eq 'guacamole-postgresql' -and $recipe.kind -eq 'automated' -and (Find-InitializationRecipe -ManifestRecipe 'guacamole-postgresql') -and
  -not (Find-InitializationRecipe -ManifestRecipe 'curl-bash') -and -not (Find-InitializationRecipe -Image 'nginx:1.27')) ''
$all = @(Get-InitializationRecipes)
Test-Condition 'registry: every recipe states its application, kind, versions, documentation and manual steps (data only, no code in the view)' (
  $all.Count -ge 5 -and -not @($all | Where-Object { -not $_.application -or $_.kind -notin 'automated', 'manual' -or -not @($_.docs).Count -or -not $_.summary }).Count -and
  -not (($all | ConvertTo-Json -Depth 6) -match 'ScriptBlock')) "$($all.Count) recipes"
Test-Condition 'registry: Uptime Kuma is manual (no documented setup API) and has no default credential' ((Find-InitializationRecipe -Image 'louislam/uptime-kuma:2.5.6').kind -eq 'manual' -and -not (Find-InitializationRecipe -Image 'louislam/uptime-kuma:2').defaultCredential.documented) ''
Test-Condition 'versions: 1.5.x and 1.6.x supported, 1.4 and 2.0 refused, a digest-only image is unknown (never guessed)' (
  (Test-RecipeVersion $recipe '1.6.0') -eq 'supported' -and (Test-RecipeVersion $recipe '1.5.5') -eq 'supported' -and (Test-RecipeVersion $recipe '1.4.0') -eq 'unsupported' -and
  (Test-RecipeVersion $recipe '2.0.0') -eq 'unsupported' -and (Test-RecipeVersion $recipe (Get-ImageVersion 'guacamole/guacamole@sha256:abc')) -eq 'unknown' -and (Get-ImageVersion 'guacamole/guacamole:1.6.0@sha256:f3') -eq '1.6.0') ''
Test-Condition 'hash: the published guacadmin salt and hash match SHA-256(password + upper-case hex salt)' ((Get-GuacamolePasswordHash 'guacadmin' 'fe24adc5e11e2b25288d1704abe67a79e342ecc26064ce69c5b3177795a82264') -eq 'CA458A7D494E3BE824F5E1E175A1556C0F8EEF2C2D7DF3633BEC4A29C4411960') ''
$pws = @(1..50 | ForEach-Object { New-InitializationPassword })
Test-Condition 'password: 24 characters from an unambiguous alphabet, all different' (-not @($pws | Where-Object { $_.Length -ne 24 -or $_ -notmatch '^[A-HJ-NP-Za-km-z2-9]+$' }).Count -and @($pws | Select-Object -Unique).Count -eq 50) ''
$refused = 0
foreach ($u in @("x'; DROP TABLE guacamole_user; --", 'Admin', 'a', 'dtc admin')) { try { $null = Get-GuacamoleCreateAdminSql $u ('A' * 64) ('B' * 64) } catch { $refused++ } }
Test-Condition 'SQL: user names outside a strict pattern and non-hex hashes are refused before any SQL is built' ($refused -eq 4 -and $(try { $null = Get-GuacamoleCreateAdminSql 'dtc-admin' 'zz' ('B' * 64); $false } catch { $true })) "$refused"
$sqlText = Get-GuacamoleCreateAdminSql 'dtc-admin' ('A' * 64) ('B' * 64)
Test-Condition 'SQL: the administrator is created in one transaction that refuses an existing user (never overwritten)' ($sqlText -match 'BEGIN;' -and $sqlText -match 'COMMIT;' -and $sqlText -match "RAISE EXCEPTION 'dtc-init: user exists'" -and $sqlText -match "ADMINISTER") ''
Test-Condition 'SQL: the default account is changed only while it still has the published password' ((Get-GuacamoleReplaceDefaultSql ('A' * 64) ('B' * 64)) -match "upper\(encode\(u.password_hash, 'hex'\)\) = 'CA458A7D") ''
$accs = ConvertFrom-GuacamoleAccounts @('dtc-admin|f|f|t', 'guacadmin|f|t|t', 'garbage', 'bob|t|f|f')
Test-Condition 'inspect: psql rows are parsed; malformed lines are ignored' ($accs.Count -eq 3 -and $accs[1].defaultPassword -and $accs[2].disabled) ''
$st1 = Get-GuacamoleState @([ordered]@{ name = 'guacadmin'; disabled = $false; defaultPassword = $true; administrator = $true }) 'dtc-admin' $false
$st2 = Get-GuacamoleState @([ordered]@{ name = 'guacadmin'; disabled = $true; defaultPassword = $true; administrator = $true }, [ordered]@{ name = 'joe'; disabled = $false; defaultPassword = $false; administrator = $true }) 'dtc-admin' $false
$st3 = Get-GuacamoleState @([ordered]@{ name = 'guacadmin'; disabled = $false; defaultPassword = $false; administrator = $true }) 'dtc-admin' $false
Test-Condition 'state: default credential active / initialized by someone else (disabled guacadmin, own admin) / password changed = already initialized' ($st1.state -eq 'default-credential' -and $st2.state -eq 'already-initialized' -and $st2.otherAdministrators -contains 'joe' -and $st3.state -eq 'already-initialized') "$($st1.state) $($st2.state) $($st3.state)"

# A simulated Guacamole: a list of accounts, a sign-in endpoint and a call log; failure injection per step.
function New-FakeGuac([switch]$Empty, [switch]$OtherAdmin) {
  $g = [ordered]@{ tables = $(if ($Empty) { 0 } else { 23 }); schema = (-not $Empty); accounts = New-Object System.Collections.ArrayList; secret = $null; journals = New-Object System.Collections.ArrayList
    log = New-Object System.Collections.ArrayList; failHttp = $false; failSql = '' ; hashes = @{} }
  if (-not $Empty) {
    $null = $g.accounts.Add([ordered]@{ name = 'guacadmin'; disabled = $false; defaultPassword = $true; administrator = $true; pw = 'guacadmin' })
    if ($OtherAdmin) { $g.accounts[0].disabled = $true; $null = $g.accounts.Add([ordered]@{ name = 'joe'; disabled = $false; defaultPassword = $false; administrator = $true; pw = 'x' }) }
  }
  return $g
}
function New-FakeExec($G) {
  return @{
    SecretName = 'init-test-admin'
    Sql = { param($s) $null = $G.log.Add($s)
      if ($G.failSql -and $s -match $G.failSql) { return [pscustomobject]@{ Ok = $false; Lines = @(); Error = 'simulated failure' } }
      if ($s -match 'information_schema.tables') { return [pscustomobject]@{ Ok = $true; Lines = @([string]$G.tables, $(if ($G.schema) { 'guacamole_entity' } else { '-' })); Error = '' } }
      if ($s -match "INSERT INTO guacamole_entity") {
        if ($s -notmatch "VALUES \('([a-z0-9._-]+)'") { throw 'no user' }; $u = $Matches[1]
        if (@($G.accounts | Where-Object { $_.name -eq $u }).Count) { return [pscustomobject]@{ Ok = $false; Lines = @(); Error = 'dtc-init: user exists' } }
        $s -match "decode\('([0-9A-F]{64})', 'hex'\), decode\('([0-9A-F]{64})'" | Out-Null; $G.hashes[$u] = @($Matches[1], $Matches[2])
        $null = $G.accounts.Add([ordered]@{ name = $u; disabled = $false; defaultPassword = $false; administrator = $true; pw = $null }); return [pscustomobject]@{ Ok = $true; Lines = @('dtc-init: created'); Error = '' } }
      if ($s -match 'UPDATE guacamole_user') { foreach ($a in $G.accounts) { if ($a.name -eq 'guacadmin' -and $a.defaultPassword) { $a.disabled = $true; $a.defaultPassword = $false; $a.pw = [Guid]::NewGuid().ToString() } }; return [pscustomobject]@{ Ok = $true; Lines = @('dtc-init: replaced'); Error = '' } }
      if ($s -match 'FROM guacamole_entity e JOIN guacamole_user') { return [pscustomobject]@{ Ok = $true; Lines = @($G.accounts | ForEach-Object { "$($_.name)|$(if ($_.disabled) { 't' } else { 'f' })|$(if ($_.defaultPassword) { 't' } else { 'f' })|$(if ($_.administrator) { 't' } else { 'f' })" }); Error = '' } }
      return [pscustomobject]@{ Ok = $true; Lines = @(); Error = '' } }.GetNewClosure()
    Http = { param($p, $b) $null = $G.log.Add("HTTP $p")
      if ($G.failHttp) { return [pscustomobject]@{ Status = 0; Error = 'simulated: unreachable' } }
      $q = @{}; foreach ($kv in $b.Split('&')) { $x = $kv.Split('=', 2); $q[$x[0]] = [Uri]::UnescapeDataString($x[1]) }
      $a = @($G.accounts | Where-Object { $_.name -eq $q.username -and -not $_.disabled })
      if (-not $a.Count) { return [pscustomobject]@{ Status = 403; Error = '' } }
      $ok = $(if ($G.hashes.ContainsKey($q.username)) { (Get-GuacamolePasswordHash $q.password $G.hashes[$q.username][1]) -eq $G.hashes[$q.username][0] } else { $a[0].pw -eq $q.password })
      return [pscustomobject]@{ Status = $(if ($ok) { 200 } else { 403 }); Error = '' } }.GetNewClosure()
    InitSchema = { $G.tables = 23; $G.schema = $true; $null = $G.accounts.Add([ordered]@{ name = 'guacadmin'; disabled = $false; defaultPassword = $true; administrator = $true; pw = 'guacadmin' }); [pscustomobject]@{ Ok = $true; Error = '' } }.GetNewClosure()
    SaveSecret = { param($v) $G.secret = $v }.GetNewClosure(); ReadSecret = { $G.secret }.GetNewClosure()
    SaveJournal = { param($j) $null = $G.journals.Add(($j | ConvertTo-Json -Depth 8)) }.GetNewClosure()
  }
}
$T = @{ version = '1.6.0'; adminUser = 'dtc-admin' }

$g = New-FakeGuac -Empty; $x = New-FakeExec $g
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000001' @{}) $T $x
Test-Condition 'fresh (empty database): schema loaded, administrator created and verified, default replaced and disabled, default refused' (
  $j.state -eq 'initialized' -and (Steps $j) -eq 'version=done,ready=done,schema=done,inspect=done,admin=done,verify-admin=done,replace-default=done,verify-default=done' -and
  @($g.accounts | Where-Object { $_.name -eq 'guacadmin' -and $_.disabled -and -not $_.defaultPassword }).Count) (Steps $j)
$leak = @($g.journals | Where-Object { $_.Contains($g.secret) }).Count + @($g.log | Where-Object { $_.Contains($g.secret) }).Count + [int](($j | ConvertTo-Json -Depth 8).Contains($g.secret))
Test-Condition 'credentials: the generated password is in no journal, no SQL statement (only its salted hash) and not in the result' ($g.secret -and $leak -eq 0) "leaks=$leak"
$before = $g.log.Count
$j2 = Invoke-InitializationRecipe $recipe $j $T $x
$writes = @($g.log | Select-Object -Skip $before | Where-Object { $_ -match 'INSERT|UPDATE' }).Count
Test-Condition 'idempotent: a second run re-checks and changes nothing (no INSERT/UPDATE), still initialized' ($j2.state -eq 'initialized' -and $writes -eq 0 -and (Get-JournalStep $j2 'admin').status -eq 'skipped') "writes=$writes $(Steps $j2)"

$g = New-FakeGuac; $x = New-FakeExec $g; $g.failHttp = $true
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000002' @{}) $T $x
$defaultStill = [bool]@($g.accounts | Where-Object { $_.name -eq 'guacadmin' -and -not $_.disabled -and $_.defaultPassword }).Count
Test-Condition 'interrupted: when the sign-in check fails the default account is NOT changed and the run is partial (secret kept)' ($j.state -eq 'partial' -and (Get-JournalStep $j 'verify-admin').status -eq 'failed' -and $defaultStill -and $g.secret) (Steps $j)
$g.failHttp = $false
$j = Invoke-InitializationRecipe $recipe $j $T $x
Test-Condition 'resume: the next run reuses the administrator created before (same stored password) and completes' ($j.state -eq 'initialized' -and (Get-JournalStep $j 'admin').status -eq 'skipped' -and @($g.accounts | Where-Object { $_.name -eq 'dtc-admin' }).Count -eq 1) (Steps $j)

$g = New-FakeGuac; $x = New-FakeExec $g; $g.failSql = 'UPDATE guacamole_user'
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000003' @{}) $T $x
Test-Condition 'partial failure: a failed replacement is reported as such; publication stays blocked' ($j.state -eq 'partial' -and (Get-JournalStep $j 'replace-default').status -eq 'failed' -and -not (Get-PublicationGate $recipe $j).allowed) (Steps $j)

$g = New-FakeGuac -OtherAdmin; $x = New-FakeExec $g
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000004' @{}) $T $x
Test-Condition 'already initialized (guacadmin disabled, own administrator): nothing is created, changed or reset' ($j.state -eq 'already-initialized' -and -not @($g.log | Where-Object { $_ -match 'INSERT|UPDATE' }).Count -and -not $g.secret) (Steps $j)

$g = New-FakeGuac; $null = $g.accounts.Add([ordered]@{ name = 'dtc-admin'; disabled = $false; defaultPassword = $false; administrator = $true; pw = 'theirs' }); $x = New-FakeExec $g
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000005' @{}) $T $x
Test-Condition 'a user with the same name that DTC did not create is never overwritten (blocked)' ($j.state -eq 'blocked' -and (Get-JournalStep $j 'admin').status -eq 'failed' -and -not @($g.log | Where-Object { $_ -match 'INSERT|UPDATE' }).Count) (Steps $j)

$g = New-FakeGuac; $x = New-FakeExec $g
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000006' @{}) @{ version = '2.0.0'; adminUser = 'dtc-admin' } $x
Test-Condition 'unsupported version: blocked before any database access' ($j.state -eq 'blocked' -and $g.log.Count -eq 0) (Steps $j)

$g = New-FakeGuac -Empty; $g.tables = 4; $x = New-FakeExec $g
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000007' @{}) $T $x
Test-Condition 'a database with other tables but no Guacamole schema is never written to' ($j.state -eq 'blocked' -and -not @($g.log | Where-Object { $_ -match 'INSERT|UPDATE|CREATE' }).Count) (Steps $j)

$g = New-FakeGuac; $x = New-FakeExec $g
$j = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'itest00000008' @{}) $T $x -PreviewOnly
Test-Condition 'preview: reports what would run and writes nothing' (-not @($g.log | Where-Object { $_ -match 'INSERT|UPDATE' }).Count -and (Get-JournalStep $j 'admin').status -eq 'planned' -and (Get-JournalStep $j 'replace-default').status -eq 'planned' -and -not $g.secret) (Steps $j)

$kuma = Find-InitializationRecipe -Image 'louislam/uptime-kuma:2'; $mealie = Find-InitializationRecipe -Image 'ghcr.io/mealie-recipes/mealie:v2'
Test-Condition 'publication gate: blocked while the default credential is active or unchecked; allowed after initialization; documented manual defaults need confirmation' (
  -not (Get-PublicationGate $recipe $null ([ordered]@{ state = 'default-credential' })).allowed -and -not (Get-PublicationGate $recipe $null $null).allowed -and
  (Get-PublicationGate $recipe $null ([ordered]@{ state = 'initialized' })).allowed -and (Get-PublicationGate $recipe $null ([ordered]@{ state = 'already-initialized' })).allowed -and
  (Get-PublicationGate $kuma).allowed -and -not (Get-PublicationGate $mealie).allowed -and (Get-PublicationGate $mealie $null $null $true).allowed -and (Get-PublicationGate $null).allowed) ''
try { $null = Invoke-InitializationRecipe $kuma (New-InitializationJournal $kuma 'k' @{}) $T (New-FakeExec (New-FakeGuac)); $manualRefused = $false } catch { $manualRefused = $true }
Test-Condition 'manual recipes never run anything' $manualRefused ''
$m = Get-Content -Raw (Join-Path $repo 'catalog\apps\apache-guacamole.json') | ConvertFrom-Json
$e1 = @(Test-AppManifest $m)
$m.initialization | Add-Member -NotePropertyName script -NotePropertyValue 'echo hi'
$e2 = @(Test-AppManifest $m)
Test-Condition 'manifest: the curated Guacamole entry is valid and names the recipe; a manifest that adds a command or script to initialization is refused' (-not $e1.Count -and $m.initialization.recipe -eq 'guacamole-postgresql' -and ($e2 -join ' ') -match 'only name a built-in recipe') "$($e1 -join '; ') | $($e2 -join '; ')"

# ===== Live (disposable Guacamole) ===================================================================================
if (-not $Live) { Add-Result 'SKIP' 'live: disposable Guacamole' 'run with -Live' }
elseif (-not (Get-DockerStatus).EngineRunning) { Add-Result 'SKIP' 'live: disposable Guacamole' 'Docker engine not running' }
else {
  $free = [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 2)
  $guacImg = 'guacamole/guacamole:1.6.0@sha256:f344085e618bb05e22b964b0208dbd06d3468275bac70206f93805245e067b40'
  $pgImg = 'postgres:16.16-alpine@sha256:1d5b02d3a9941fbd52437db4107f8c52d6297dac553ca1e5c299ebb3756b4857'
  $probeImg = 'traefik:v3.7.15'
  $missing = @($guacImg, $pgImg, $probeImg | Where-Object { (Invoke-Docker image inspect $_).ExitCode -ne 0 })
  if ($free -lt 1.5) { Add-Result 'SKIP' 'live: disposable Guacamole' "only $free GB free; nothing was started" }
  elseif ($missing.Count) { Add-Result 'SKIP' 'live: disposable Guacamole' "images not present (never pulled by this test): $($missing -join ', ')" }
  else {
    Invoke-TestOrphanSweep | Out-Null
    $prefix = "tpx-ini-$([Guid]::NewGuid().ToString('N').Substring(0, 6))"
    Register-TestRun -Prefix $prefix -Suite 'Test-Initialization'
    $snap = { $m2 = @{}; foreach ($l in (Invoke-Docker ps -a --format '{{.Names}}').Output) { if ($l -and -not $l.StartsWith('tpx-') -and -not $l.StartsWith('tpm-')) { $m2[$l] = ((Invoke-Docker inspect $l --format '{{.Id}} {{.State.StartedAt}} {{.State.Status}}').Output -join '').Trim() } }; $m2 }
    $prodBefore = & $snap
    $work = Join-Path ([IO.Path]::GetTempPath()) $prefix; New-Item -ItemType Directory -Force -Path $work | Out-Null
    $dbPass = [Guid]::NewGuid().ToString('N')
    $startPair = {
      param([string]$Tag)
      $net = "$prefix-$Tag"; $null = Invoke-Docker network create $net
      $null = Invoke-Docker run -d --name "$prefix-$Tag-db" --network $net --label "com.docker.compose.project=$prefix-$Tag" -e POSTGRES_DB=guacamole_db -e POSTGRES_USER=guacamole_user -e "POSTGRES_PASSWORD=$dbPass" --memory 256m $pgImg
      for ($i = 0; $i -lt 40; $i++) { if ((Invoke-Docker exec "$prefix-$Tag-db" pg_isready -U guacamole_user -d guacamole_db).ExitCode -eq 0) { break }; Start-Sleep -Seconds 2 }
      Start-Sleep -Seconds 3
      $null = Invoke-Docker run -d --name "$prefix-$Tag-web" --network $net --label "com.docker.compose.project=$prefix-$Tag" -e "POSTGRESQL_HOSTNAME=$prefix-$Tag-db" -e POSTGRESQL_DATABASE=guacamole_db -e POSTGRESQL_USERNAME=guacamole_user -e "POSTGRESQL_PASSWORD=$dbPass" -e GUACD_HOSTNAME=localhost -e WEBAPP_CONTEXT=ROOT --memory 512m $guacImg
      return $net
    }
    $saved = @{}
    $mkExec = {
      param([string]$Tag)
      $T2 = @{ DbContainer = "$prefix-$Tag-db"; DbUser = 'guacamole_user'; DbName = 'guacamole_db'; WebContainer = "$prefix-$Tag-web"; Network = "$prefix-$Tag"; ContextPath = '/'; Image = $guacImg; ProbeImage = $probeImg }
      $sv = $saved; $jf = Join-Path $work "$Tag-journal.json"
      New-GuacamoleDockerExecutor $T2 { param($v) $sv[$Tag] = $v }.GetNewClosure() { $sv[$Tag] }.GetNewClosure() { param($j) [IO.File]::WriteAllText($jf, ($j | ConvertTo-Json -Depth 8)) }.GetNewClosure() "init-$Tag"
    }
    $waitWeb = { param([string]$Tag) $e = & $mkExec $Tag; for ($i = 0; $i -lt 40; $i++) { $r = & $e.Http '' $null; if ($r.Status -eq 200) { return $true }; Start-Sleep -Seconds 3 }; return $false }
    try {
      # A: an empty database (the schema is loaded by the recipe through initdb.sh).
      $null = & $startPair 'a'
      $up = & $waitWeb 'a'
      Test-Condition 'live: disposable Guacamole 1.6.0 started against an empty PostgreSQL database' $up ''
      $xa = & $mkExec 'a'
      $ida = ((Invoke-Docker inspect "$prefix-a-web" --format '{{.Id}}').Output -join '').Trim()
      $ja = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'iliveaaaaaaaa' @{}) $T $xa
      Test-Condition 'live: initial database setup, administrator created, signed in (HTTP 200), default replaced and disabled, guacadmin/guacadmin refused' (
        $ja.state -eq 'initialized' -and (Get-JournalStep $ja 'schema').status -eq 'done' -and (Get-JournalStep $ja 'verify-admin').status -eq 'done' -and (Get-JournalStep $ja 'verify-default').status -eq 'done' -and (Get-JournalStep $ja 'verify-default').message -match 'refused') "$(Steps $ja) | $(@($ja.steps | ForEach-Object { $_.message }) -join ' / ')"
      $rows = @((Invoke-Docker exec "$prefix-a-db" psql -U guacamole_user -d guacamole_db -At -c "select e.name, u.disabled from guacamole_entity e join guacamole_user u on u.entity_id=e.entity_id order by 1").Output)
      Test-Condition 'live: the database shows dtc-admin enabled and guacadmin disabled' (($rows -join ',') -eq 'dtc-admin|f,guacadmin|t') ($rows -join ',')
      $before = Get-Date
      $ja2 = Invoke-InitializationRecipe $recipe $ja $T $xa
      Test-Condition 'live: already initialized by DTC - a second run changes nothing and stays initialized' ($ja2.state -eq 'initialized' -and (Get-JournalStep $ja2 'admin').status -eq 'skipped') (Steps $ja2)
      $idAfter = ((Invoke-Docker inspect "$prefix-a-web" --format '{{.Id}}').Output -join '').Trim()
      Test-Condition 'live: the application container was not recreated or restarted by initialization' ($idAfter -eq $ida -and ((Invoke-Docker inspect "$prefix-a-web" --format '{{.RestartCount}}').Output -join '').Trim() -eq '0') ''
      # Leak checks: journal file, container definitions, container logs.
      $pw = $saved['a']
      $inspectText = ((Invoke-Docker inspect "$prefix-a-web" "$prefix-a-db").Output -join "`n")
      $logText = ((Invoke-Docker logs "$prefix-a-web" 2>&1).Output -join "`n") + ((Invoke-Docker logs "$prefix-a-db" 2>&1).Output -join "`n")
      $jText = [IO.File]::ReadAllText((Join-Path $work 'a-journal.json'))
      Test-Condition 'live: the generated password is in no journal, no container definition (env, args) and no container log' ($pw -and -not $jText.Contains($pw) -and -not $inspectText.Contains($pw) -and -not $logText.Contains($pw)) ''

      # B: interrupted (the sign-in check cannot reach the application) then resumed.
      $null = & $startPair 'b'
      $null = Invoke-Docker exec "$prefix-b-db" sh -c 'true'
      $initSql = (Invoke-DockerWithInput @('run', '--rm', '--pull', 'never', '--network', 'none', '--entrypoint', '/opt/guacamole/bin/initdb.sh', $guacImg, '--postgresql') '').Out
      $null = Invoke-DockerWithInput @('exec', '-i', "$prefix-b-db", 'psql', '-U', 'guacamole_user', '-d', 'guacamole_db', '-v', 'ON_ERROR_STOP=1', '-1', '-q', '-f', '-') $initSql
      $upb = & $waitWeb 'b'
      $xb = & $mkExec 'b'
      $realHttp = $xb.Http; $xb.Http = { param($p, $b) [pscustomobject]@{ Status = 0; Error = 'simulated interruption' } }
      $jb = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'ilivebbbbbbbb' @{}) $T $xb
      $rowsB = @((Invoke-Docker exec "$prefix-b-db" psql -U guacamole_user -d guacamole_db -At -c "select e.name, u.disabled from guacamole_entity e join guacamole_user u on u.entity_id=e.entity_id order by 1").Output) -join ','
      Test-Condition 'live: interrupted after the administrator was created - partial, default account untouched' ($upb -and $jb.state -eq 'partial' -and $rowsB -eq 'dtc-admin|f,guacadmin|f') "$(Steps $jb) rows=$rowsB"
      $xb.Http = $realHttp
      $jb = Invoke-InitializationRecipe $recipe $jb $T $xb
      Test-Condition 'live: recovery - the next run continues with the same administrator and completes' ($jb.state -eq 'initialized' -and (Get-JournalStep $jb 'admin').status -eq 'skipped') (Steps $jb)

      # C: initialized by someone else (guacadmin disabled by hand, own administrator): left untouched.
      $null = Invoke-Docker exec "$prefix-b-db" psql -U guacamole_user -d guacamole_db -c "update guacamole_user set disabled = false where entity_id = (select entity_id from guacamole_entity where name='guacadmin')"
      $xc = & $mkExec 'b'
      $hashBefore = ((Invoke-Docker exec "$prefix-b-db" psql -U guacamole_user -d guacamole_db -At -c "select encode(password_hash,'hex') from guacamole_user order by user_id").Output -join ',')
      $jc = Invoke-InitializationRecipe $recipe (New-InitializationJournal $recipe 'ilivecccccccc' @{}) $T $xc
      $hashAfter = ((Invoke-Docker exec "$prefix-b-db" psql -U guacamole_user -d guacamole_db -At -c "select encode(password_hash,'hex') from guacamole_user order by user_id").Output -join ',')
      Test-Condition 'live: an instance someone else initialized (default password already replaced, re-enabled account) is detected and nothing is changed' ($jc.state -eq 'already-initialized' -and $hashBefore -eq $hashAfter) "$(Steps $jc)"
    } finally {
      foreach ($c in @((Invoke-Docker ps -a --filter "name=^$prefix" --format '{{.Names}}').Output | Where-Object { $_ })) { $null = Invoke-Docker rm -f -v $c }
      foreach ($n in @((Invoke-Docker network ls --filter "name=^$prefix" --format '{{.Name}}').Output | Where-Object { $_ })) { $null = Invoke-Docker network rm $n }
      Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
      $left = @(Complete-TestRun $prefix)
      Test-Condition 'live: cleanup removed every disposable container, network and folder' (-not $left.Count) ($left -join ', ')
      $prodAfter = & $snap
      $changed = @($prodBefore.Keys | Where-Object { $prodAfter[$_] -ne $prodBefore[$_] })
      Test-Condition 'live: production containers unchanged (same IDs, start times and states)' (-not $changed.Count) ($changed -join ', ')
    }
  }
}

$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
Write-Host ''
Write-Host ("{0} passed, {1} failed, {2} skipped" -f @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count, $fail, @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count)
exit $(if ($fail) { 1 } else { 0 })

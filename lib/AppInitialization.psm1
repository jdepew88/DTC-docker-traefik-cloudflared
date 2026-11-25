#requires -version 5.1
# Application initialization: the first-run setup an application needs after its containers run (an administrator, the
# removal of a known default credential, a database schema). Installing (lib\AppCatalog.psm1), adopting
# (lib\AppContract.psm1) and initializing are separate steps; see docs\initialization.md.
#
# Rules this module enforces:
#   - Recipes are code shipped with DTC (this file). A manifest or an imported draft can only NAME a recipe id; nothing
#     executable is ever read from a manifest, a repository or the web UI.
#   - Every recipe states the application, the image and the versions it supports, and the documentation it follows.
#     Unknown versions are refused, not guessed.
#   - Steps are idempotent and resumable: a journal (config\initialization\<key>.json, no secrets) records each step;
#     a re-run re-checks the application's real state first and continues where it stopped.
#   - An application that is already initialized is reported as such and left alone: no administrator is created,
#     overwritten or reset, and no password is changed, unless the recipe proves the known default credential is
#     still active.
#   - Generated credentials go to the DPAPI secret store (lib\SecretStore.psm1) BEFORE they are used, so an
#     interruption never loses them; they never appear in a journal, a result, an audit line or a command line
#     (they are passed to containers on standard input).
#   - Applications without supported automation get manual instructions only.
#
# The executor ($Exec) isolates every side effect so the logic is testable without Docker:
#   Sql([string]$Sql) -> @{ Ok; Lines; Error }        psql in the database container, statement text on stdin
#   Http([string]$Path, [string]$FormBody) -> @{ Status; Error }   POST from a short-lived probe container, body on stdin
#   Get([string]$Path) -> @{ Status; Error }          GET from the probe container
#   InitSchema() -> @{ Ok; Error }                     the application's own schema script (official command)
#   SaveSecret([string]$Value); ReadSecret() -> string|null
#   SaveJournal($Journal)
Set-StrictMode -Version 2.0

$script:JournalVersion = 1

# Guacamole's initdb.sh creates the user guacadmin with this salt and hash (password "guacadmin"); the values are part
# of the published schema script (guacamole-auth-jdbc, 002-create-admin-user.sql) and identical in 1.5.x and 1.6.x.
$script:GuacDefaultSalt = 'FE24ADC5E11E2B25288D1704ABE67A79E342ECC26064CE69C5B3177795A82264'
$script:GuacDefaultHash = 'CA458A7D494E3BE824F5E1E175A1556C0F8EEF2C2D7DF3633BEC4A29C4411960'

$script:Recipes = [ordered]@{
  'guacamole-postgresql' = [ordered]@{
    id = 'guacamole-postgresql'; application = 'Apache Guacamole'; kind = 'automated'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)guacamole/guacamole(:|@|$)'; versions = '^1\.(5|6)\.\d+$'; versionsLabel = '1.5.x and 1.6.x with PostgreSQL authentication' }
    defaultCredential = [ordered]@{ user = 'guacadmin'; documented = $true; detection = 'automatic' }
    summary = 'Creates a DTC administrator with a generated password, verifies that it can sign in, then replaces the password of the default guacadmin account and disables it, and verifies that guacadmin/guacadmin is refused.'
    docs = @(
      [ordered]@{ title = 'Guacamole manual: Docker image, database initialization (initdb.sh)'; url = 'https://guacamole.apache.org/doc/1.6.0/gug/guacamole-docker.html' }
      [ordered]@{ title = 'Guacamole manual: database authentication, default user and modifying data manually'; url = 'https://guacamole.apache.org/doc/1.6.0/gug/jdbc-auth.html' })
    steps = @(
      [ordered]@{ id = 'version'; title = 'Supported version' }
      [ordered]@{ id = 'ready'; title = 'Database and web application ready' }
      [ordered]@{ id = 'schema'; title = 'Database schema (initdb.sh, only into an empty database)' }
      [ordered]@{ id = 'inspect'; title = 'Existing accounts' }
      [ordered]@{ id = 'admin'; title = 'DTC administrator (generated password, stored encrypted)' }
      [ordered]@{ id = 'verify-admin'; title = 'The new administrator can sign in' }
      [ordered]@{ id = 'replace-default'; title = 'Default account guacadmin: password replaced and account disabled' }
      [ordered]@{ id = 'verify-default'; title = 'guacadmin/guacadmin is refused' })
    manual = @('Sign in with the DTC administrator (Applications > the application > Initialization > Show password), then create your own administrator under Settings > Users and, if you like, disable the DTC administrator.',
      'Connections (RDP, SSH, VNC) are configured in Guacamole itself; DTC does not create them.')
    limitations = @('Only the PostgreSQL authentication back end is automated (MySQL/MariaDB and LDAP are not).', 'Guacamole bans an address after repeated failed sign-ins; the recipe makes at most one failed attempt (the check that the default password is refused).')
  }
  'uptime-kuma' = [ordered]@{
    id = 'uptime-kuma'; application = 'Uptime Kuma'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)louislam/uptime-kuma(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = ''; documented = $false; detection = 'none' }
    summary = 'No default credential. The first visitor creates the administrator on the setup page; Uptime Kuma has no documented API for this step, so DTC does not automate it.'
    docs = @([ordered]@{ title = 'Uptime Kuma wiki'; url = 'https://github.com/louislam/uptime-kuma/wiki' })
    steps = @()
    manual = @('Open the application right after it starts and create the administrator: until then anyone who can open the page can claim it.', 'Keep it behind authentik or local-only until the administrator exists.')
    limitations = @('Public status pages and push monitors (/api/push/...) need to be reachable without a browser session; ForwardAuth blocks them.')
  }
  'portainer' = [ordered]@{
    id = 'portainer'; application = 'Portainer CE'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)portainer/portainer-(ce|ee)(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = ''; documented = $false; detection = 'none' }
    summary = 'No default credential. The administrator is created on first visit; Portainer stops accepting the setup after a few minutes for security and must then be restarted by its owner.'
    docs = @([ordered]@{ title = 'Portainer documentation: initial setup'; url = 'https://docs.portainer.io/start/install-ce/server/setup' })
    steps = @(); manual = @('Create the administrator on the first page right after the first start.'); limitations = @()
  }
  'jellyfin' = [ordered]@{
    id = 'jellyfin'; application = 'Jellyfin'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)jellyfin/jellyfin(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = ''; documented = $false; detection = 'none' }
    summary = 'No default credential. The startup wizard creates the administrator on first visit.'
    docs = @([ordered]@{ title = 'Jellyfin documentation: quick start'; url = 'https://jellyfin.org/docs/general/quick-start' })
    steps = @(); manual = @('Complete the startup wizard right after the first start.'); limitations = @('Jellyfin apps on TVs and phones cannot pass a browser sign-in such as authentik.')
  }
  'immich' = [ordered]@{
    id = 'immich'; application = 'Immich'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)immich-app/immich-server(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = ''; documented = $false; detection = 'none' }
    summary = 'No default credential. The first account registered on the web page becomes the administrator.'
    docs = @([ordered]@{ title = 'Immich documentation: post-install steps'; url = 'https://immich.app/docs/install/post-install' })
    steps = @(); manual = @('Register the administrator right after the first start.'); limitations = @('The Immich mobile app cannot pass a browser sign-in such as authentik.')
  }
  'n8n' = [ordered]@{
    id = 'n8n'; application = 'n8n'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)n8nio/n8n(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = ''; documented = $false; detection = 'none' }
    summary = 'No default credential. The owner account is created on first visit.'
    docs = @([ordered]@{ title = 'n8n documentation: user management'; url = 'https://docs.n8n.io/user-management/' })
    steps = @(); manual = @('Create the owner account right after the first start.'); limitations = @('Webhook URLs (/webhook/...) are called by other services without a browser session; ForwardAuth blocks them.')
  }
  'mealie' = [ordered]@{
    id = 'mealie'; application = 'Mealie'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)mealie-recipes/mealie(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = 'changeme@example.com'; documented = $true; detection = 'none' }
    summary = 'Has a documented default account (changeme@example.com). DTC cannot check it automatically, so publishing it on the Internet needs your confirmation that the default password was changed.'
    docs = @([ordered]@{ title = 'Mealie documentation: installation checklist (default credentials)'; url = 'https://docs.mealie.io/documentation/getting-started/installation/installation-checklist/' })
    steps = @(); manual = @('Sign in with the documented default account, change its email and password at once (or create your own administrator and delete it).'); limitations = @()
  }
  'arcane' = [ordered]@{
    id = 'arcane'; application = 'Arcane'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)(getarcaneapp|ofkm)/arcane(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = 'arcane'; documented = $true; detection = 'none' }
    summary = 'Has a documented default login (arcane). DTC cannot check it automatically, so publishing it on the Internet needs your confirmation that the default password was changed.'
    docs = @([ordered]@{ title = 'Arcane documentation'; url = 'https://getarcane.app/docs' })
    steps = @(); manual = @('Sign in with the documented default login and change the password at once.'); limitations = @('Arcane controls Docker on this PC: keep it local or behind authentik.')
  }
  'authentik' = [ordered]@{
    id = 'authentik'; application = 'authentik'; kind = 'manual'; recipeVersion = 1
    match = [ordered]@{ image = '(^|/)goauthentik/server(:|@|$)'; versions = ''; versionsLabel = 'all' }
    defaultCredential = [ordered]@{ user = 'akadmin'; documented = $false; detection = 'none' }
    summary = 'The administrator (akadmin) is created on the initial-setup page (/if/flow/initial-setup/). The Identity & Access page connects DTC to authentik afterwards.'
    docs = @([ordered]@{ title = 'authentik documentation: first steps'; url = 'https://docs.goauthentik.io/docs/install-config/first-steps/' })
    steps = @(); manual = @('Open /if/flow/initial-setup/ on this PC right after the first start and set the akadmin password.'); limitations = @()
  }
}

function Get-InProp($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] }; return $Default }
  $p = $Object.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value) { return $p.Value }
  return $Default
}

# Public description of every recipe (data only).
function Get-InitializationRecipes {
  return @($script:Recipes.Values | ForEach-Object {
      [ordered]@{ id = $_.id; application = $_.application; kind = $_.kind; recipeVersion = $_.recipeVersion; versions = $_.match.versionsLabel
        defaultCredential = $_.defaultCredential; summary = $_.summary; docs = @($_.docs); steps = @($_.steps); manual = @($_.manual); limitations = @($_.limitations) } })
}

function Test-InitializationRecipeId([string]$Id) { return [bool]($Id -and $script:Recipes.Contains($Id)) }

# The recipe for an application: the id its manifest names (validated against the built-in list), else the first
# recipe whose image pattern matches the web container's image. $null when nothing applies.
function Find-InitializationRecipe([string]$Image = '', [string]$ManifestRecipe = '') {
  if ($ManifestRecipe) { if ($script:Recipes.Contains($ManifestRecipe)) { return $script:Recipes[$ManifestRecipe] }; return $null }
  if (-not $Image) { return $null }
  foreach ($r in $script:Recipes.Values) { if ($Image -match $r.match.image) { return $r } }
  return $null
}

# Pure: the application version an image reference names (tag), or '' (digest only / latest).
function Get-ImageVersion([string]$Image) {
  $ref = ($Image -split '@')[0]
  if ($ref -match ':([0-9][0-9A-Za-z._-]*)$') { return ($Matches[1] -replace '^v', '') }
  return ''
}

# Pure: is this version supported by the recipe? 'supported' | 'unsupported' | 'unknown'.
function Test-RecipeVersion($Recipe, [string]$Version) {
  $pattern = [string]$Recipe.match.versions
  if (-not $pattern) { return 'supported' }
  if (-not $Version) { return 'unknown' }
  if ($Version -match $pattern) { return 'supported' }
  return 'unsupported'
}

# --- Guacamole (PostgreSQL) ---------------------------------------------------------------------------------------------

# Pure: Guacamole's password hash: SHA-256 of the password followed by the salt in upper-case hex (jdbc-auth manual).
function Get-GuacamolePasswordHash([string]$Password, [string]$SaltHex) {
  if ($SaltHex -notmatch '^[0-9A-Fa-f]{64}$') { throw 'The salt must be 32 bytes in hex.' }
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Password + $SaltHex.ToUpperInvariant())) | ForEach-Object { $_.ToString('X2') })) } finally { $sha.Dispose() }
}

function New-RandomHex([int]$Bytes = 32) {
  $b = New-Object byte[] $Bytes
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($b) } finally { $rng.Dispose() }
  return (-join ($b | ForEach-Object { $_.ToString('X2') }))
}

# A generated password: 24 characters from letters and digits without look-alikes (about 137 bits).
function New-InitializationPassword([int]$Length = 24) {
  $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
  $b = New-Object byte[] ($Length * 2)
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($b) } finally { $rng.Dispose() }
  $chars = for ($i = 0; $i -lt $Length; $i++) { $alphabet[(([int]$b[2 * $i] -shl 8) + [int]$b[2 * $i + 1]) % $alphabet.Length] }
  return (-join $chars)
}

function Assert-GuacUser([string]$Name) { if ($Name -cnotmatch '^[a-z][a-z0-9._-]{2,31}$') { throw "Invalid Guacamole user name '$Name' (3-32 characters: a-z, 0-9, dot, dash, underscore)." } }

# Pure: SQL that lists accounts as name|disabled|isDefaultHash|isAdministrator (no hashes leave the database).
function Get-GuacamoleInspectSql {
  return @"
SELECT e.name, u.disabled,
  (upper(encode(u.password_hash, 'hex')) = '$script:GuacDefaultHash' AND upper(encode(u.password_salt, 'hex')) = '$script:GuacDefaultSalt'),
  EXISTS (SELECT 1 FROM guacamole_system_permission p WHERE p.entity_id = e.entity_id AND p.permission = 'ADMINISTER')
FROM guacamole_entity e JOIN guacamole_user u ON u.entity_id = e.entity_id WHERE e.type = 'USER' ORDER BY e.name;
"@
}

# Pure: parses Get-GuacamoleInspectSql output (psql -At, '|' separated, t/f booleans).
function ConvertFrom-GuacamoleAccounts([string[]]$Lines) {
  return @(@($Lines) | Where-Object { $_ -match '^[^|]+\|[tf]\|[tf]\|[tf]$' } | ForEach-Object {
      $p = $_.Split('|'); [ordered]@{ name = $p[0]; disabled = ($p[1] -eq 't'); defaultPassword = ($p[2] -eq 't'); administrator = ($p[3] -eq 't') } })
}

# Pure: what the accounts say about the application's state.
#   not-initialized       guacadmin exists, enabled, with the published default password (and nothing else to protect)
#   initialized-by-dtc    the DTC administrator exists and guacadmin is no longer usable with the default password
#   already-initialized   someone else already secured it: guacadmin disabled or its password changed
#   default-credential    the default credential is active (also when other administrators exist)
function Get-GuacamoleState($Accounts, [string]$AdminUser, [bool]$AdminCreatedByDtc) {
  $def = @($Accounts | Where-Object { $_.name -eq 'guacadmin' })
  $mine = @($Accounts | Where-Object { $_.name -eq $AdminUser })
  $defaultActive = [bool]($def.Count -and -not $def[0].disabled -and $def[0].defaultPassword)
  $others = @($Accounts | Where-Object { $_.administrator -and -not $_.disabled -and $_.name -ne 'guacadmin' -and $_.name -ne $AdminUser })
  $state = $(if ($defaultActive) { 'default-credential' } elseif ($mine.Count -and $AdminCreatedByDtc) { 'initialized-by-dtc' } else { 'already-initialized' })
  return [ordered]@{ state = $state; defaultActive = $defaultActive; defaultExists = [bool]$def.Count; adminExists = [bool]$mine.Count; otherAdministrators = @($others | ForEach-Object { $_.name }); accounts = @($Accounts).Count }
}

# Pure: one transaction that creates the administrator with every system permission and the usual permissions on
# itself. Refuses (raises) when the user already exists, so an existing account is never overwritten.
function Get-GuacamoleCreateAdminSql([string]$User, [string]$HashHex, [string]$SaltHex) {
  Assert-GuacUser $User
  if ($HashHex -cnotmatch '^[0-9A-F]{64}$' -or $SaltHex -cnotmatch '^[0-9A-F]{64}$') { throw 'Invalid hash or salt.' }
  return @"
\set ON_ERROR_STOP on
BEGIN;
DO `$`$ BEGIN IF EXISTS (SELECT 1 FROM guacamole_entity WHERE name = '$User' AND type = 'USER') THEN RAISE EXCEPTION 'dtc-init: user exists'; END IF; END `$`$;
INSERT INTO guacamole_entity (name, type) VALUES ('$User', 'USER');
INSERT INTO guacamole_user (entity_id, password_hash, password_salt, password_date)
  SELECT entity_id, decode('$HashHex', 'hex'), decode('$SaltHex', 'hex'), CURRENT_TIMESTAMP FROM guacamole_entity WHERE name = '$User' AND type = 'USER';
INSERT INTO guacamole_system_permission (entity_id, permission)
  SELECT e.entity_id, p::guacamole_system_permission_type FROM guacamole_entity e,
    unnest(ARRAY['ADMINISTER','CREATE_CONNECTION','CREATE_CONNECTION_GROUP','CREATE_SHARING_PROFILE','CREATE_USER','CREATE_USER_GROUP']) AS p
  WHERE e.name = '$User' AND e.type = 'USER';
INSERT INTO guacamole_user_permission (entity_id, affected_user_id, permission)
  SELECT e.entity_id, u.user_id, p::guacamole_object_permission_type FROM guacamole_entity e JOIN guacamole_user u ON u.entity_id = e.entity_id,
    unnest(ARRAY['READ','UPDATE','ADMINISTER']) AS p
  WHERE e.name = '$User' AND e.type = 'USER';
COMMIT;
SELECT 'dtc-init: created';
"@
}

# Pure: replaces guacadmin's password with an unknown random one and disables the account, only while it still has
# the published default password (a changed password is somebody's decision and is left alone).
function Get-GuacamoleReplaceDefaultSql([string]$HashHex, [string]$SaltHex) {
  if ($HashHex -cnotmatch '^[0-9A-F]{64}$' -or $SaltHex -cnotmatch '^[0-9A-F]{64}$') { throw 'Invalid hash or salt.' }
  return @"
\set ON_ERROR_STOP on
UPDATE guacamole_user u SET password_hash = decode('$HashHex', 'hex'), password_salt = decode('$SaltHex', 'hex'), password_date = CURRENT_TIMESTAMP, disabled = true
FROM guacamole_entity e WHERE e.entity_id = u.entity_id AND e.type = 'USER' AND e.name = 'guacadmin'
  AND upper(encode(u.password_hash, 'hex')) = '$script:GuacDefaultHash' AND upper(encode(u.password_salt, 'hex')) = '$script:GuacDefaultSalt';
SELECT 'dtc-init: replaced';
"@
}

function ConvertTo-FormValue([string]$Value) { return [Uri]::EscapeDataString($Value) }

# --- Journal and runner -------------------------------------------------------------------------------------------------

function New-InitializationJournal($Recipe, [string]$Key, $Target) {
  $now = (Get-Date).ToUniversalTime().ToString('s') + 'Z'
  return [ordered]@{ kind = 'dtc-initialization'; journalVersion = $script:JournalVersion; key = $Key; recipe = $Recipe.id; recipeVersion = $Recipe.recipeVersion
    application = $Recipe.application; target = $Target; state = 'new'; adminUser = ''; adminCreatedByDtc = $false; secretName = ''
    steps = @(); startedAt = $now; updatedAt = $now; runs = 0 }
}

function Set-JournalStep($Journal, [string]$Id, [string]$Status, [string]$Message) {
  $now = (Get-Date).ToUniversalTime().ToString('s') + 'Z'
  $list = @(@($Journal.steps) | Where-Object { [string](Get-InProp $_ 'id' '') -ne $Id })
  $Journal.steps = @($list + [ordered]@{ id = $Id; status = $Status; message = $Message; at = $now })
  $Journal.updatedAt = $now
}

function Get-JournalStep($Journal, [string]$Id) { return @(@(Get-InProp $Journal 'steps' @()) | Where-Object { [string](Get-InProp $_ 'id' '') -eq $Id })[0] }

# Runs (or resumes) the Guacamole recipe. $Target: @{ version; adminUser }. Returns the journal; the result's state is
# one of: initialized, already-initialized, failed, blocked. A failed step leaves the journal 'partial' so the next run
# resumes after re-checking the database (the source of truth), never from the journal alone.
function Invoke-GuacamoleInitialization($Recipe, $Journal, $Target, $Exec, [switch]$PreviewOnly) {
  $Journal.runs = [int](Get-InProp $Journal 'runs' 0) + 1
  $save = { & $Exec.SaveJournal $Journal }
  $fail = { param($id, $msg, [string]$state = 'partial') Set-JournalStep $Journal $id 'failed' $msg; $Journal.state = $state; & $save; return $Journal }
  # 1. version
  $support = Test-RecipeVersion $Recipe ([string]$Target.version)
  if ($support -ne 'supported') {
    Set-JournalStep $Journal 'version' 'blocked' $(if ($support -eq 'unknown') { "The image does not name a version (tag); this recipe supports $($Recipe.match.versionsLabel). Nothing was changed." } else { "Version $($Target.version) is not supported by this recipe ($($Recipe.match.versionsLabel)). Nothing was changed." })
    $Journal.state = 'blocked'; & $save; return $Journal
  }
  Set-JournalStep $Journal 'version' 'done' "Guacamole $($Target.version)"
  # 2. ready
  $tables = & $Exec.Sql "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public';`nSELECT coalesce(to_regclass('public.guacamole_entity')::text, '-');"
  if (-not $tables.Ok) { return (& $fail 'ready' "The database does not answer: $($tables.Error)") }
  $lines = @($tables.Lines | Where-Object { $_ -ne '' })
  $count = 0; [void][int]::TryParse([string]$lines[0], [ref]$count)
  $hasSchema = ([string]$lines[-1] -eq 'guacamole_entity')
  Set-JournalStep $Journal 'ready' 'done' "Database answers ($count table(s))."
  # 3. schema
  if (-not $hasSchema) {
    if ($count -gt 0) { return (& $fail 'schema' "The database has $count table(s) but no Guacamole schema. It is not an empty database, so nothing is written to it." 'blocked') }
    if ($PreviewOnly) { Set-JournalStep $Journal 'schema' 'planned' 'The database is empty: the schema from initdb.sh would be loaded.'; return $Journal }
    $s = & $Exec.InitSchema
    if (-not $s.Ok) { return (& $fail 'schema' "Loading the schema failed: $($s.Error)") }
    Set-JournalStep $Journal 'schema' 'done' 'Schema loaded from initdb.sh (one transaction).'
  } elseif (-not (Get-JournalStep $Journal 'schema')) { Set-JournalStep $Journal 'schema' 'skipped' 'The schema already exists.' }
  & $save
  # 4. inspect
  $adminUser = [string]$(if ($Journal.adminUser) { $Journal.adminUser } else { $Target.adminUser })
  Assert-GuacUser $adminUser
  $acc = & $Exec.Sql (Get-GuacamoleInspectSql)
  if (-not $acc.Ok) { return (& $fail 'inspect' "Reading the accounts failed: $($acc.Error)") }
  $accounts = ConvertFrom-GuacamoleAccounts $acc.Lines
  $st = Get-GuacamoleState $accounts $adminUser ([bool]$Journal.adminCreatedByDtc)
  Set-JournalStep $Journal 'inspect' 'done' "$($st.accounts) account(s); default credential $(if ($st.defaultActive) { 'ACTIVE' } else { 'not active' })$(if (@($st.otherAdministrators).Count) { "; other administrators: $(@($st.otherAdministrators) -join ', ')" })."
  if ($st.state -eq 'already-initialized') {
    foreach ($id in 'admin', 'verify-admin', 'replace-default') { Set-JournalStep $Journal $id 'skipped' 'Already initialized outside DTC: no account is created, changed or reset.' }
    $Journal.state = 'already-initialized'; & $save; return $Journal
  }
  if ($PreviewOnly) {
    Set-JournalStep $Journal 'admin' $(if ($st.adminExists) { 'skipped' } else { 'planned' }) $(if ($st.adminExists) { "$adminUser exists (created by DTC)." } else { "$adminUser would be created with a generated password." })
    Set-JournalStep $Journal 'replace-default' $(if ($st.defaultActive) { 'planned' } else { 'skipped' }) $(if ($st.defaultActive) { 'guacadmin would get an unknown random password and be disabled.' } else { 'Already done.' })
    return $Journal
  }
  # 5. admin (secret saved before the account is written, so an interruption never loses the password)
  if ($st.adminExists -and -not $Journal.adminCreatedByDtc) {
    return (& $fail 'admin' "A user named '$adminUser' already exists and DTC did not create it. It is not overwritten; choose another name." 'blocked')
  }
  $password = $null
  if (-not $st.adminExists) {
    $password = & $Exec.ReadSecret
    if (-not $password) { $password = New-InitializationPassword; & $Exec.SaveSecret $password }
    $Journal.adminUser = $adminUser; $Journal.secretName = [string]$Exec.SecretName; & $save
    $salt = New-RandomHex 32
    $r = & $Exec.Sql (Get-GuacamoleCreateAdminSql $adminUser (Get-GuacamolePasswordHash $password $salt) $salt)
    if (-not $r.Ok -or -not (@($r.Lines) -contains 'dtc-init: created')) { return (& $fail 'admin' "Creating the administrator failed (nothing was changed: one transaction): $($r.Error)") }
    $Journal.adminCreatedByDtc = $true
    Set-JournalStep $Journal 'admin' 'done' "$adminUser created with every system permission; its password is stored encrypted for this Windows account."
    & $save
  } else { Set-JournalStep $Journal 'admin' 'skipped' "$adminUser exists (created by DTC in an earlier run)." }
  # 6. verify-admin (a real sign-in through the application's login endpoint)
  if (-not $password) { $password = & $Exec.ReadSecret }
  if (-not $password) { return (& $fail 'verify-admin' 'The stored password of the DTC administrator cannot be read (another Windows account or a deleted secret). It is not reset automatically.' 'blocked') }
  $v = & $Exec.Http 'api/tokens' ("username=$(ConvertTo-FormValue $adminUser)&password=$(ConvertTo-FormValue $password)")
  $password = $null
  if ([int]$v.Status -eq 429) { return (& $fail 'verify-admin' "Guacamole is temporarily refusing sign-ins from this address after earlier failed attempts (HTTP 429, its brute-force protection). Wait about 5 minutes and run the initialization again; it continues from here. The default account was not changed.") }
  if ([int]$v.Status -ne 200) { return (& $fail 'verify-admin' "Signing in as $adminUser was not accepted (HTTP $($v.Status)$(if ($v.Error) { ": $($v.Error)" })). The default account was not changed.") }
  Set-JournalStep $Journal 'verify-admin' 'done' "$adminUser signed in (HTTP 200)."
  & $save
  # 7. replace-default
  if ($st.defaultActive) {
    $salt = New-RandomHex 32
    $r = & $Exec.Sql (Get-GuacamoleReplaceDefaultSql (Get-GuacamolePasswordHash (New-RandomHex 32) $salt) $salt)
    if (-not $r.Ok) { return (& $fail 'replace-default' "Replacing the default password failed: $($r.Error)") }
    Set-JournalStep $Journal 'replace-default' 'done' 'guacadmin has an unknown random password and is disabled.'
  } elseif (-not (Get-JournalStep $Journal 'replace-default') -or (Get-JournalStep $Journal 'replace-default').status -ne 'done') { Set-JournalStep $Journal 'replace-default' 'skipped' 'The default credential was not active.' }
  & $save
  # 8. verify-default: the database first (deterministic), then one real sign-in attempt that must be refused.
  $acc2 = & $Exec.Sql (Get-GuacamoleInspectSql)
  $st2 = Get-GuacamoleState (ConvertFrom-GuacamoleAccounts $acc2.Lines) $adminUser $true
  if (-not $acc2.Ok -or $st2.defaultActive) { return (& $fail 'verify-default' 'The default credential is still active in the database.') }
  $d = & $Exec.Http 'api/tokens' 'username=guacadmin&password=guacadmin'
  if ([int]$d.Status -eq 200) { return (& $fail 'verify-default' 'guacadmin/guacadmin was ACCEPTED. The application is not secure; it stays blocked from publication.') }
  Set-JournalStep $Journal 'verify-default' 'done' $(if ([int]$d.Status -in 401, 403) { "guacadmin/guacadmin refused (HTTP $($d.Status))." } else { "The database shows the default credential replaced; the sign-in check answered HTTP $($d.Status) (not accepted)." })
  $Journal.state = 'initialized'
  & $save
  return $Journal
}

# Runs a recipe (automated ones only). Manual recipes return their instructions without touching anything.
function Invoke-InitializationRecipe($Recipe, $Journal, $Target, $Exec, [switch]$PreviewOnly) {
  if ($Recipe.kind -ne 'automated') { throw "$($Recipe.application) has no automated initialization; follow the manual steps." }
  switch ($Recipe.id) {
    'guacamole-postgresql' { return (Invoke-GuacamoleInitialization $Recipe $Journal $Target $Exec -PreviewOnly:$PreviewOnly) }
    default { throw "Recipe '$($Recipe.id)' has no implementation." }
  }
}

# --- Docker executor ----------------------------------------------------------------------------------------------------

# Runs docker with text on standard input (no BOM; the text never appears on a command line, in the environment or in
# `docker inspect`). Returns @{ ExitCode; Out; Err }.
function Invoke-DockerWithInput([string[]]$Arguments, [string]$InputText, [int]$TimeoutSeconds = 120) {
  $quoted = @($Arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
  $psi = New-Object Diagnostics.ProcessStartInfo 'docker', $quoted
  $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.CreateNoWindow = $true
  $prev = $null; try { $prev = [Console]::InputEncoding } catch { }
  $p = $null
  try {
    # The child's stdin writer takes the console input encoding; UTF-8 without BOM keeps the first bytes intact.
    try { [Console]::InputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
    $p = [Diagnostics.Process]::Start($psi)
  } finally { if ($prev) { try { [Console]::InputEncoding = $prev } catch { } } }
  $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
  if ($InputText) { $p.StandardInput.Write($InputText) }
  $p.StandardInput.Close()
  if (-not $p.WaitForExit($TimeoutSeconds * 1000)) { try { $p.Kill() } catch { }; return [pscustomobject]@{ ExitCode = -1; Out = ''; Err = "timed out after $TimeoutSeconds s" } }
  $p.WaitForExit()
  return [pscustomobject]@{ ExitCode = $p.ExitCode; Out = $outTask.Result; Err = $errTask.Result }
}

# The side effects of the Guacamole recipe against real containers. $T: @{ DbContainer; DbUser; DbName; WebContainer;
# Network; ContextPath; Image; ProbeImage; ProbeLabel }; $SaveSecret/$ReadSecret/$SaveJournal: scriptblocks.
function New-GuacamoleDockerExecutor($T, [scriptblock]$SaveSecret, [scriptblock]$ReadSecret, [scriptblock]$SaveJournal, [string]$SecretName) {
  foreach ($n in @($T.DbContainer, $T.WebContainer, $T.Network)) { if ([string]$n -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$') { throw "Invalid container or network name '$n'." } }
  foreach ($n in @($T.DbUser, $T.DbName)) { if ([string]$n -notmatch '^[A-Za-z_][A-Za-z0-9_]{0,62}$') { throw "Invalid database user or name '$n'." } }
  if ([string]$T.ContextPath -notmatch '^/([A-Za-z0-9_-]+/)?$') { throw "Invalid web context '$($T.ContextPath)'." }
  $sql = {
    param([string]$Text)
    $r = Invoke-DockerWithInput @('exec', '-i', $T.DbContainer, 'psql', '-U', $T.DbUser, '-d', $T.DbName, '-v', 'ON_ERROR_STOP=1', '-At', '-q', '-f', '-') $Text
    $lines = @(([string]$r.Out) -split "`r?`n" | Where-Object { $_ -ne '' })
    # psql errors name the failing statement, never a value we pass (hashes are not secrets, passwords never reach SQL).
    return [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); Lines = $lines; Error = ((([string]$r.Err) -split "`r?`n" | Where-Object { $_ } | Select-Object -First 2) -join ' ') }
  }.GetNewClosure()
  $http = {
    param([string]$Path, [string]$FormBody)
    $url = "http://$($T.WebContainer):8080$($T.ContextPath)$Path"
    $cmd = $(if ($null -ne $FormBody) { "cat > /tmp/b && wget -S -q -O /dev/null -T 8 --post-file=/tmp/b '$url'" } else { "wget -S -q -O /dev/null -T 8 '$url'" })
    $r = Invoke-DockerWithInput @('run', '--rm', '-i', '--pull', 'never', '--network', $T.Network, '--read-only', '--tmpfs', '/tmp:size=64k', '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
      '--memory', '32m', '--label', 'org.traefik-proxy.probe=1', '--entrypoint', 'sh', $T.ProbeImage, '-c', $cmd) ([string]$FormBody) 60
    $m = [regex]::Matches([string]$r.Err, 'HTTP/\d(?:\.\d)?\s+(\d{3})')
    $status = $(if ($m.Count) { [int]$m[$m.Count - 1].Groups[1].Value } else { 0 })
    return [pscustomobject]@{ Status = $status; Error = $(if ($status) { '' } else { ((([string]$r.Err) -split "`r?`n" | Where-Object { $_ } | Select-Object -Last 1)) }) }
  }.GetNewClosure()
  $schema = {
    $g = Invoke-DockerWithInput @('run', '--rm', '--pull', 'never', '--network', 'none', '--entrypoint', '/opt/guacamole/bin/initdb.sh', $T.Image, '--postgresql') '' 120
    if ($g.ExitCode -ne 0 -or [string]$g.Out -notmatch 'CREATE TABLE') { return [pscustomobject]@{ Ok = $false; Error = "initdb.sh failed: $((([string]$g.Err) -split "`n" | Select-Object -Last 1))" } }
    $r = Invoke-DockerWithInput @('exec', '-i', $T.DbContainer, 'psql', '-U', $T.DbUser, '-d', $T.DbName, '-v', 'ON_ERROR_STOP=1', '-1', '-q', '-f', '-') ([string]$g.Out) 180
    return [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); Error = ((([string]$r.Err) -split "`r?`n" | Where-Object { $_ } | Select-Object -First 2) -join ' ') }
  }.GetNewClosure()
  return @{ Sql = $sql; Http = $http; InitSchema = $schema; SaveSecret = $SaveSecret; ReadSecret = $ReadSecret; SaveJournal = $SaveJournal; SecretName = $SecretName }
}

# Pure: whether an application may be published on the Internet given its initialization status. A known default
# credential that is active (detected) or not confirmed changed (manual recipes) blocks publication.
function Get-PublicationGate($Recipe, $Journal = $null, $Detection = $null, [bool]$ManualConfirmed = $false) {
  if (-not $Recipe) { return [ordered]@{ allowed = $true; reason = '' } }
  $dc = $Recipe.defaultCredential
  if ($Recipe.kind -eq 'automated') {
    $state = [string]$(if ($Detection) { Get-InProp $Detection 'state' '' } elseif ($Journal) { Get-InProp $Journal 'state' '' } else { '' })
    if ($state -in 'initialized', 'already-initialized', 'initialized-by-dtc') { return [ordered]@{ allowed = $true; reason = '' } }
    if ($state -eq 'default-credential' -or $state -in 'new', 'partial', 'failed', 'blocked', '' ) {
      return [ordered]@{ allowed = $false; reason = "$($Recipe.application) still accepts its published default credential ($($dc.user)) or was not checked. Run its initialization (it runs privately, before publication) and publish afterwards." }
    }
    return [ordered]@{ allowed = $false; reason = "Initialization state '$state' is not complete." }
  }
  if ([bool]$dc.documented -and -not $ManualConfirmed) { return [ordered]@{ allowed = $false; reason = "$($Recipe.application) ships a documented default credential ($($dc.user)) that DTC cannot check. Confirm that you changed it before publishing on the Internet." } }
  return [ordered]@{ allowed = $true; reason = '' }
}

Export-ModuleMember -Function Get-InitializationRecipes, Test-InitializationRecipeId, Find-InitializationRecipe, Get-ImageVersion, Test-RecipeVersion,
  Get-GuacamolePasswordHash, New-RandomHex, New-InitializationPassword, Get-GuacamoleInspectSql, ConvertFrom-GuacamoleAccounts, Get-GuacamoleState,
  Get-GuacamoleCreateAdminSql, Get-GuacamoleReplaceDefaultSql, New-InitializationJournal, Set-JournalStep, Get-JournalStep, Invoke-GuacamoleInitialization,
  Invoke-InitializationRecipe, Get-PublicationGate, Invoke-DockerWithInput, New-GuacamoleDockerExecutor

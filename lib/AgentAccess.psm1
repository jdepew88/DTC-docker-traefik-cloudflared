#requires -version 5.1
# Agent access (Claude Code and other local agents): bearer tokens for /api/agent/*, their scopes and the approval
# records that bind an agent's plan to a person's decision in the browser. docs/claude-code.md describes the model.
#
# - A token is created by a person in the signed-in web UI (session + CSRF), never by an agent. The manager keeps only
#   its SHA-256 hash; the value is written once, DPAPI-encrypted for this Windows account, to a connection file that the
#   local client reads. It is never shown in the browser, printed or logged.
# - A token belongs to one deployment (install folder), expires, and has scopes: read (status, catalog, discovery),
#   plan (drafts, plans, approval requests, verification) and apply (run a plan a person approved in the browser).
# - Nothing an agent sends can approve anything: approvals are decided only through the browser endpoints.
#
# The functions here are pure or touch only the files they are given; webui.ps1 owns the request handling.
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Security

$script:TokenPrefix = 'dtca_'
$script:TokenPattern = '^dtca_[A-Za-z0-9_-]{43}$'
$script:ClientEntropy = [Text.Encoding]::UTF8.GetBytes('dtc-agent-access/client/v1')
$script:Scopes = [ordered]@{
  read  = 'Read status, the catalog, installed applications, containers, routes and drafts; resolve a name or link.'
  plan  = 'Import sources into drafts, answer a draft''s web port, prepare plans, request your approval, verify deployments.'
  apply = 'Run a plan only after you approved it on the Claude Code page of this manager (one approval, one run).'
}
$script:ApprovalMinutes = 15

function Get-AgentScopeInfo { return $script:Scopes }

function Get-AgentApprovalMinutes { return $script:ApprovalMinutes }

# Normalizes requested scopes: read is always included, apply needs plan. Unknown scopes are refused.
function ConvertTo-AgentScopes([string[]]$Requested) {
  $out = New-Object System.Collections.ArrayList
  foreach ($s in @($Requested | Where-Object { $_ })) {
    $v = ([string]$s).Trim().ToLowerInvariant()
    if (-not $script:Scopes.Contains($v)) { throw "Unknown permission '$v'. Allowed: $($script:Scopes.Keys -join ', ')." }
  }
  $set = @($Requested | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() })
  $null = $out.Add('read')
  if ($set -contains 'plan' -or $set -contains 'apply') { $null = $out.Add('plan') }
  if ($set -contains 'apply') { $null = $out.Add('apply') }
  return @($out)
}

function Get-AgentTokenHash([string]$Token) {
  $sha = [Security.Cryptography.SHA256]::Create()
  try { return (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Token)) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $sha.Dispose() }
}

function New-AgentRandom([int]$Bytes) {
  $b = New-Object byte[] $Bytes
  $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($b) } finally { $rng.Dispose() }
  return $b
}

# A new token: { Token (the value, 256 random bits); Record (what the manager stores: the hash, never the value) }.
function New-AgentToken {
  param([string[]]$Scopes = @('read', 'plan'), [string]$Label = 'Claude Code', [Parameter(Mandatory = $true)][string]$InstallPath, [ValidateRange(1, 90)][int]$Days = 7, [datetime]$Now = (Get-Date).ToUniversalTime())
  $value = $script:TokenPrefix + ([Convert]::ToBase64String((New-AgentRandom 32))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
  $id = 'at-' + ((New-AgentRandom 5 | ForEach-Object { $_.ToString('x2') }) -join '')
  $label2 = ([string]$Label).Trim()
  if (-not $label2) { $label2 = 'Claude Code' }
  if ($label2.Length -gt 60 -or $label2 -match '[\x00-\x1f<>]') { throw 'The label may have at most 60 characters and no control characters or angle brackets.' }
  $record = [ordered]@{ id = $id; label = $label2; sha256 = (Get-AgentTokenHash $value); scopes = @(ConvertTo-AgentScopes $Scopes)
    installPath = [IO.Path]::GetFullPath($InstallPath); createdAt = $Now.ToString('s') + 'Z'; expiresAt = $Now.AddDays($Days).ToString('s') + 'Z'; lastUsedAt = '' }
  return [pscustomobject]@{ Token = $value; Record = $record }
}

# The token store: { schema = 1; kind = 'dtc-agent-access'; tokens = [...] }. A damaged or unknown file accepts no token
# (fail closed) and is reported, never repaired silently.
function Read-AgentAccessStore([string]$Path) {
  $empty = [pscustomobject]@{ schema = 1; kind = 'dtc-agent-access'; tokens = @(); damaged = $false }
  if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $empty }
  try {
    $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
    if ([int]$j.schema -ne 1 -or [string]$j.kind -ne 'dtc-agent-access') { throw 'unknown format' }
    $tokens = @(@($j.tokens) | Where-Object { $_ -and [string]$_.sha256 -match '^[0-9a-f]{64}$' -and [string]$_.id -match '^at-[0-9a-f]{10}$' })
    return [pscustomobject]@{ schema = 1; kind = 'dtc-agent-access'; tokens = $tokens; damaged = $false }
  } catch {
    $empty.damaged = $true
    return $empty
  }
}

function Save-AgentAccessStore([string]$Path, $Tokens) {
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $doc = [ordered]@{ schema = 1; kind = 'dtc-agent-access'; tokens = @($Tokens) }
  $tmp = "$Path.tmp-" + [Guid]::NewGuid().ToString('N').Substring(0, 8)
  [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $doc -Depth 6) + "`n")
  if (Get-Command Set-SecretFileAcl -ErrorAction SilentlyContinue) { Set-SecretFileAcl $tmp }
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Test-AgentConstantTimeEqual([string]$A, [string]$B) {
  if ($null -eq $A -or $null -eq $B -or $A.Length -ne $B.Length) { return $false }
  $diff = 0
  for ($i = 0; $i -lt $A.Length; $i++) { $diff = $diff -bor ([int][char]$A[$i] -bxor [int][char]$B[$i]) }
  return $diff -eq 0
}

function ConvertFrom-AgentTime([string]$Text) {
  $d = [datetime]::MinValue
  if (-not [datetime]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal', [ref]$d)) { return $null }
  return $d
}

# Checks a presented token. Returns { Ok; Reason (no-token | malformed | unknown | expired | other-deployment | store-damaged); Record }.
function Test-AgentToken {
  param($Store, [string]$Presented, [Parameter(Mandatory = $true)][string]$InstallPath, [datetime]$Now = (Get-Date).ToUniversalTime())
  $no = { param($r) [pscustomobject]@{ Ok = $false; Reason = $r; Record = $null } }
  if (-not $Presented) { return & $no 'no-token' }
  if ($Presented -notmatch $script:TokenPattern) { return & $no 'malformed' }
  if ($Store.damaged) { return & $no 'store-damaged' }
  $hash = Get-AgentTokenHash $Presented
  $match = $null
  foreach ($t in @($Store.tokens)) { if (Test-AgentConstantTimeEqual ([string]$t.sha256) $hash) { $match = $t } }
  if (-not $match) { return & $no 'unknown' }
  $exp = ConvertFrom-AgentTime ([string]$match.expiresAt)
  if (-not $exp -or $Now -ge $exp) { return [pscustomobject]@{ Ok = $false; Reason = 'expired'; Record = $match } }
  if (-not ([string]$match.installPath).Equals([IO.Path]::GetFullPath($InstallPath), [StringComparison]::OrdinalIgnoreCase)) { return [pscustomobject]@{ Ok = $false; Reason = 'other-deployment'; Record = $match } }
  return [pscustomobject]@{ Ok = $true; Reason = ''; Record = $match }
}

function Test-AgentScope($Record, [string]$Scope) { return [bool]($Record -and @($Record.scopes) -contains $Scope) }

function Get-AgentRefusalMessage([string]$Reason) {
  switch ($Reason) {
    'no-token' { return 'An agent token is required (Authorization: Bearer). Create one on the Claude Code page of the Deployment Manager.' }
    'malformed' { return 'This is not a DTC agent token.' }
    'unknown' { return 'This agent token is not valid (it was revoked or replaced). Create a new one on the Claude Code page.' }
    'expired' { return 'This agent token has expired. Create a new one on the Claude Code page.' }
    'other-deployment' { return 'This agent token belongs to another deployment than the one this manager has open.' }
    'store-damaged' { return 'The agent access file of this manager is damaged; no agent token is accepted until it is replaced on the Claude Code page.' }
  }
  return 'Agent access refused.'
}

# Every agent endpoint and the permission it needs. Anything not listed here does not exist for agents; the browser
# API (/api/...) never accepts agent tokens and the agent API never accepts browser sessions.
function Get-AgentRoutePolicy {
  return [ordered]@{
    'GET /api/agent/status'            = 'read'
    'GET /api/agent/catalog'           = 'read'
    'GET /api/agent/apps'              = 'read'
    'GET /api/agent/health'            = 'read'
    'GET /api/agent/domain'            = 'read'
    'GET /api/agent/applications'      = 'read'
    'GET /api/agent/containers'        = 'read'
    'GET /api/agent/services'          = 'read'
    'GET /api/agent/claims'            = 'read'
    'GET /api/agent/resolve'           = 'read'
    'GET /api/agent/repositories'      = 'read'
    'GET /api/agent/repositories/linuxserver' = 'read'
    'GET /api/agent/repositories/linuxserver/preview' = 'read'
    'GET /api/agent/drafts'            = 'read'
    'GET /api/agent/draft'             = 'read'
    'GET /api/agent/operation'         = 'read'
    'GET /api/agent/approval'          = 'read'
    'POST /api/agent/import'           = 'plan'
    'POST /api/agent/catalog-draft'    = 'plan'
    'POST /api/agent/draft/web'        = 'plan'
    'POST /api/agent/plan'             = 'plan'
    'POST /api/agent/integration/plan' = 'plan'
    'POST /api/agent/rollback/plan'    = 'plan'
    'POST /api/agent/approval/request' = 'plan'
    'POST /api/agent/verify'           = 'plan'
    'POST /api/agent/apply'            = 'apply'
  }
}

# Body fields an agent may send per endpoint; everything else is dropped before the existing handlers see it (so an
# agent can never pass confirm, confirmOverwrites, confirmPrivileges, acceptUnverifiedBackend, switchToIntegrated, ...).
function Get-AgentBodyFields {
  return @{
    'POST /api/agent/import'           = @('url', 'text', 'texts', 'sourceUrl', 'name', 'format')
    'POST /api/agent/catalog-draft'    = @('appId')
    'POST /api/agent/draft/web'        = @('draftId', 'webService', 'webPort', 'protocol')
    'POST /api/agent/plan'             = @('draftId', 'appId', 'access', 'auth', 'hostname', 'acknowledge', 'project', 'anotherInstance', 'instanceLabel', 'localPort', 'timezone', 'inputs', 'reuseData')
    'POST /api/agent/integration/plan' = @('container', 'port', 'protocol', 'hostname', 'name', 'publish', 'access', 'displayName')
    'POST /api/agent/rollback/plan'    = @('operationId', 'deleteData')
    'POST /api/agent/approval/request' = @('planId', 'digest')
    'POST /api/agent/verify'           = @('operationId')
    'POST /api/agent/apply'            = @('requestId')
  }
}

function Select-AgentBody([string]$Key, $Body) {
  $allowed = (Get-AgentBodyFields)[$Key]
  $out = [pscustomobject]@{}
  if (-not $allowed -or $null -eq $Body) { return $out }
  foreach ($f in $allowed) { if ($Body.PSObject.Properties[$f]) { $out | Add-Member -NotePropertyName $f -NotePropertyValue $Body.$f } }
  return $out
}

# Setting values an agent may choose: plain, non-secret settings only. Passwords, secrets, generated and derived values
# are created on this PC by the installer; host folders are chosen by a person in the web UI.
function Test-AgentInputAllowed([string]$Type) { return ($Type -in 'text', 'boolean', 'timezone', 'number', 'select', 'email', 'url') }

# The digest that binds an approval to exactly what was reviewed: SHA-256 over the plan's canonical JSON.
function Get-AgentDigest($Object) {
  $json = ConvertTo-Json -InputObject $Object -Depth 40 -Compress
  return (Get-AgentTokenHash $json)
}

# A short, readable form of the digest for matching the chat and the browser (12 hex characters in 3 groups).
function Get-AgentDigestCode([string]$Digest) {
  if ($Digest -notmatch '^[0-9a-f]{12}') { return '' }
  return ('{0}-{1}-{2}' -f $Digest.Substring(0, 4), $Digest.Substring(4, 4), $Digest.Substring(8, 4))
}

# The state of an approval at $Now: pending | approved | denied | used | expired.
function Get-AgentApprovalState($Approval, [datetime]$Now = (Get-Date).ToUniversalTime()) {
  $s = [string]$Approval.state
  if ($s -in 'pending', 'approved') {
    $exp = ConvertFrom-AgentTime ([string]$Approval.expiresAt)
    if (-not $exp -or $Now -ge $exp) { return 'expired' }
  }
  return $s
}

# Which separate confirmations a person must give in the browser for a plan, besides "Approve".
function Get-AgentRequiredConfirmations {
  param([bool]$PublicHostname, [string]$Hostname, [bool]$Privileged, [object[]]$Overwrites = @(), [bool]$BackendUnverified, [bool]$DeleteData, [string]$Project, [object[]]$Extra = @())
  $out = @()
  if ($PublicHostname) { $out += [ordered]@{ id = 'public-hostname'; label = "Publish $Hostname on the Internet through the Cloudflare Tunnel" } }
  if ($Privileged) { $out += [ordered]@{ id = 'privileges'; label = 'Grant the elevated privileges this application declares' } }
  foreach ($o in @($Overwrites | Where-Object { $_ })) { $out += [ordered]@{ id = "cloudflare-overwrite:$([string]$o.id)"; label = "Overwrite the existing Cloudflare resource: $([string]$o.summary)" } }
  if ($BackendUnverified) { $out += [ordered]@{ id = 'backend-unverified'; label = 'Save the route although the backend did not answer the connection test' } }
  if ($DeleteData) { $out += [ordered]@{ id = 'delete-data'; label = "Delete the data volumes and folder of $Project (type the project name)" } }
  # Other ticks a person gives in the browser: acknowledgements of findings or of an authentication choice, settings an
  # agent chose, ports opened to the network, reused data ({ id; label }).
  foreach ($e in @($Extra | Where-Object { $_ })) { $out += [ordered]@{ id = [string]$e.id; label = [string]$e.label } }
  return @($out)
}

# Checks the confirmations a person gave against the required ones. Returns the missing labels (empty: complete).
function Test-AgentConfirmations {
  param([object[]]$Required, [bool]$ApprovePublic, [bool]$ConfirmPrivileges, [string[]]$ConfirmOverwrites = @(), [bool]$AcceptUnverifiedBackend, [string]$ConfirmText, [string]$Project, [string[]]$Confirmed = @())
  $missing = @()
  foreach ($r in @($Required)) {
    $id = [string]$r.id
    $ok = switch -Wildcard ($id) {
      'public-hostname' { $ApprovePublic }
      'privileges' { $ConfirmPrivileges }
      'cloudflare-overwrite:*' { @($ConfirmOverwrites) -contains $id.Substring('cloudflare-overwrite:'.Length) }
      'backend-unverified' { $AcceptUnverifiedBackend }
      'delete-data' { $Project -and $ConfirmText -ceq $Project }
      default { @($Confirmed) -contains $id }
    }
    if (-not $ok) { $missing += [string]$r.label }
  }
  return @($missing)
}

# --- Client connection file -----------------------------------------------------------------------------------------
# <dir>\dtc-agent-<port>.json: where the manager listens, the token id, scopes and expiry, and the token itself as a
# DPAPI (CurrentUser) blob. Only this Windows account can decrypt it; the file gets the restricted ACL of secret files.

function Get-AgentClientFilePath([string]$Dir, [int]$Port) { return (Join-Path $Dir "dtc-agent-$Port.json") }

function Write-AgentClientFile {
  param([Parameter(Mandatory = $true)][string]$Dir, [Parameter(Mandatory = $true)][int]$Port, [Parameter(Mandatory = $true)][string]$Token, [Parameter(Mandatory = $true)]$Record, [string]$StackName = '')
  if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
  $cipher = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Token), $script:ClientEntropy, [Security.Cryptography.DataProtectionScope]::CurrentUser)
  $doc = [ordered]@{ schema = 1; kind = 'dtc-agent-connection'; manager = "http://127.0.0.1:$Port"; tokenId = [string]$Record.id; label = [string]$Record.label
    scopes = @($Record.scopes); expiresAt = [string]$Record.expiresAt; stackName = $StackName; protection = 'DPAPI-CurrentUser'; token = [Convert]::ToBase64String($cipher) }
  $path = Get-AgentClientFilePath $Dir $Port
  $tmp = "$path.tmp-" + [Guid]::NewGuid().ToString('N').Substring(0, 8)
  [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $doc -Depth 4) + "`n")
  if (Get-Command Set-SecretFileAcl -ErrorAction SilentlyContinue) { Set-SecretFileAcl $tmp }
  Move-Item -LiteralPath $tmp -Destination $path -Force
  return $path
}

# Removes the connection file only when it holds the given token (a newer token's file is kept).
function Remove-AgentClientFile([string]$Dir, [int]$Port, [string]$TokenId) {
  $path = Get-AgentClientFilePath $Dir $Port
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  try { $j = [IO.File]::ReadAllText($path) | ConvertFrom-Json } catch { return $false }
  if ([string]$j.tokenId -ne $TokenId) { return $false }
  Remove-Item -LiteralPath $path -Force
  return $true
}

function Read-AgentClientToken([string]$Path) {
  $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
  $plain = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String([string]$j.token), $script:ClientEntropy, [Security.Cryptography.DataProtectionScope]::CurrentUser)
  return [Text.Encoding]::UTF8.GetString($plain)
}

# The token as the browser may see it: metadata only.
function ConvertTo-AgentTokenView($Record, [datetime]$Now = (Get-Date).ToUniversalTime()) {
  $exp = ConvertFrom-AgentTime ([string]$Record.expiresAt)
  return [ordered]@{ id = [string]$Record.id; label = [string]$Record.label; scopes = @($Record.scopes); createdAt = [string]$Record.createdAt; expiresAt = [string]$Record.expiresAt
    lastUsedAt = [string]$Record.lastUsedAt; expired = [bool](-not $exp -or $Now -ge $exp) }
}

Export-ModuleMember -Function Get-AgentScopeInfo, Get-AgentApprovalMinutes, ConvertTo-AgentScopes, Get-AgentTokenHash, New-AgentToken, Read-AgentAccessStore, Save-AgentAccessStore,
  Test-AgentConstantTimeEqual, ConvertFrom-AgentTime, Test-AgentToken, Test-AgentScope, Get-AgentRefusalMessage, Get-AgentRoutePolicy, Get-AgentBodyFields, Select-AgentBody,
  Test-AgentInputAllowed, Get-AgentDigest, Get-AgentDigestCode, Get-AgentApprovalState, Get-AgentRequiredConfirmations, Test-AgentConfirmations,
  Get-AgentClientFilePath, Write-AgentClientFile, Remove-AgentClientFile, Read-AgentClientToken, ConvertTo-AgentTokenView

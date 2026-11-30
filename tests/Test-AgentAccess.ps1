#requires -version 5.1
<#
.SYNOPSIS
  Agent access (Claude Code): tokens, scopes, the agent API, approvals bound to plans, the DTC client script and the
  Claude Code skill files. Disposable resources only; production is never contacted or changed.

.DESCRIPTION
  Part 1 (no server): token format and storage (hash only), scopes, expiry, deployment binding, the route policy and
  body whitelist, digests, separate confirmations, the DPAPI connection file, the client script's static safety
  (no Docker, Cloudflare, Invoke-Expression, process starts, browser sessions; loopback only), the skill files.
  Part 2 (throwaway manager + Cloudflare mock, no containers): authentication failures (no token, wrong token,
  browser cookie or Origin on the agent API, bearer on the browser API, CSRF), scopes, source resolution (names,
  links, images, ambiguity, unsupported and local links), pasted Compose imports (database, init job, worker,
  volumes, missing secrets, unsupported features), plans (catalog, imported, hostname collision, public outside the
  domains, secrets an agent may not set), approvals (wrong digest, deny, public hostname, Cloudflare overwrite,
  stale plan, replaced token), the client script end to end and read-only tokens.
  Part 3 (Docker, -SkipDocker skips it; nothing downloaded): an imported two-service app through the agent API:
  a failing deployment rolled back after approval, a working one applied once after approval (retry refused with the
  recorded result), verified, scanned for secrets in every agent response, then rolled back with its data; every
  container that existed before keeps its ID and start time.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-AgentAccess.ps1 -SkipDocker
#>
[CmdletBinding()]
param([switch]$SkipDocker)

$ErrorActionPreference = 'Stop'
# Version 1: a response without an expected field fails its check instead of aborting the whole run.
Set-StrictMode -Version 1.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
foreach ($m in @('TraefikProxy', 'AppCatalog', 'SafeFetch', 'AppSources', 'AgentAccess')) { Import-Module (Join-Path $repo "lib\$m.psm1") -Force }
Import-Module (Join-Path $repo 'tests\WebUiTestHelpers.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $(if ($Detail.Length -gt 600) { $Detail.Substring(0, 600) + '...' } else { $Detail })) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
function Short($R) { if ($null -eq $R) { return '(null)' }; $b = [string]$R.Body; return "HTTP $($R.Status) $($b.Substring(0, [Math]::Min(500, $b.Length)))" }
$client = Join-Path $repo '.claude\skills\dtc\scripts\dtc.ps1'
$skillDir = Join-Path $repo '.claude\skills\dtc'
$fakeDigest = 'sha256:' + ('b' * 64)
$prodAgentFile = Join-Path $env:LOCALAPPDATA 'TraefikProxy\agent-access.json'
$prodAgentDir = Join-Path $env:LOCALAPPDATA 'TraefikProxy\agent'
$prodBefore = [pscustomobject]@{ File = (Test-Path -LiteralPath $prodAgentFile); Dir = (Test-Path -LiteralPath $prodAgentDir) }

# --- Part 1: no server -------------------------------------------------------------------------------------------------
$t1 = New-AgentToken -Scopes @('read') -InstallPath 'C:\dtc-test\a' -Days 7
$t2 = New-AgentToken -Scopes @('read') -InstallPath 'C:\dtc-test\a' -Days 7
Test-Condition 'tokens: dtca_ + 256 random bits, unique, stored as SHA-256 only' ($t1.Token -match '^dtca_[A-Za-z0-9_-]{43}$' -and $t1.Token -ne $t2.Token -and $t1.Record.sha256 -eq (Get-AgentTokenHash $t1.Token) -and ($t1.Record | ConvertTo-Json) -notmatch [regex]::Escape($t1.Token)) ''
Test-Condition 'scopes: read is always included, apply brings plan, unknown scopes are refused' ((@(ConvertTo-AgentScopes @()) -join ',') -eq 'read' -and (@(ConvertTo-AgentScopes @('apply')) -join ',') -eq 'read,plan,apply' -and $(try { $null = ConvertTo-AgentScopes @('admin'); $false } catch { $true })) ''
$store = [pscustomobject]@{ damaged = $false; tokens = @([pscustomobject]$t1.Record) }
$now = (Get-Date).ToUniversalTime()
$checks = @(
  (Test-AgentToken -Store $store -Presented $t1.Token -InstallPath 'C:\dtc-test\a').Ok,
  ((Test-AgentToken -Store $store -Presented $t2.Token -InstallPath 'C:\dtc-test\a').Reason -eq 'unknown'),
  ((Test-AgentToken -Store $store -Presented 'Bearer x' -InstallPath 'C:\dtc-test\a').Reason -eq 'malformed'),
  ((Test-AgentToken -Store $store -Presented '' -InstallPath 'C:\dtc-test\a').Reason -eq 'no-token'),
  ((Test-AgentToken -Store $store -Presented $t1.Token -InstallPath 'C:\dtc-test\b').Reason -eq 'other-deployment'),
  ((Test-AgentToken -Store $store -Presented $t1.Token -InstallPath 'C:\dtc-test\a' -Now $now.AddDays(8)).Reason -eq 'expired'),
  ((Test-AgentToken -Store ([pscustomobject]@{ damaged = $true; tokens = @([pscustomobject]$t1.Record) }) -Presented $t1.Token -InstallPath 'C:\dtc-test\a').Reason -eq 'store-damaged'))
Test-Condition 'token check: valid, unknown, malformed, missing, other deployment, expired and damaged store are told apart (fail closed)' (-not @($checks | Where-Object { -not $_ }).Count) ($checks -join ',')
$policy = Get-AgentRoutePolicy
$fields = Get-AgentBodyFields
$posts = @($policy.Keys | Where-Object { $_ -like 'POST *' })
Test-Condition 'policy: every agent route is under /api/agent/ with a known scope; only apply needs apply; every POST has a body whitelist' (-not @($policy.Keys | Where-Object { $_ -notmatch '^(GET|POST) /api/agent/' -or $policy[$_] -notin 'read', 'plan', 'apply' }).Count -and (@($policy.Keys | Where-Object { $policy[$_] -eq 'apply' }) -join ',') -eq 'POST /api/agent/apply' -and -not @($posts | Where-Object { -not $fields.ContainsKey($_) }).Count) ''
$sel = Select-AgentBody 'POST /api/agent/plan' ([pscustomobject]@{ draftId = 'x'; confirm = $true; confirmPrivileges = $true; confirmOverwrites = @('a'); acceptUnverifiedBackend = $true; access = 'lan' })
$sel2 = Select-AgentBody 'POST /api/agent/integration/plan' ([pscustomobject]@{ container = 'c'; switchToIntegrated = $true })
Test-Condition 'body whitelist: confirm, privileges, overwrites, unverified backends and ownership switches never pass from an agent' (($sel.PSObject.Properties.Name -join ',') -eq 'draftId,access' -and ($sel2.PSObject.Properties.Name -join ',') -eq 'container') (($sel.PSObject.Properties.Name -join ','))
Test-Condition 'settings: agents may set plain settings only (never passwords, secrets, generated or derived values, host folders)' ((Test-AgentInputAllowed 'text') -and (Test-AgentInputAllowed 'boolean') -and -not (Test-AgentInputAllowed 'password') -and -not (Test-AgentInputAllowed 'secret') -and -not (Test-AgentInputAllowed 'generated') -and -not (Test-AgentInputAllowed 'derived') -and -not (Test-AgentInputAllowed 'folder')) ''
$dA = Get-AgentDigest ([ordered]@{ a = 1; b = @('x') }); $dB = Get-AgentDigest ([ordered]@{ a = 1; b = @('y') })
Test-Condition 'digest: stable for the same plan, different for any change; short code is 3x4 hex' ($dA -eq (Get-AgentDigest ([ordered]@{ a = 1; b = @('x') })) -and $dA -ne $dB -and (Get-AgentDigestCode $dA) -match '^[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}$') ''
$req = @(Get-AgentRequiredConfirmations -PublicHostname $true -Hostname 'a.example.test' -Privileged $true -Overwrites @([pscustomobject]@{ id = 'dns:a.example.test'; summary = 'DNS a' }) -BackendUnverified $true -DeleteData $true -Project 'p1')
$miss = @(Test-AgentConfirmations -Required $req -ApprovePublic $true -ConfirmPrivileges $true -ConfirmOverwrites @('dns:a.example.test') -AcceptUnverifiedBackend $true -ConfirmText 'P1' -Project 'p1')
$none = @(Test-AgentConfirmations -Required $req -ApprovePublic $true -ConfirmPrivileges $true -ConfirmOverwrites @('dns:a.example.test') -AcceptUnverifiedBackend $true -ConfirmText 'p1' -Project 'p1')
Test-Condition 'confirmations: publication, privileges, each overwrite, unverified backend and data deletion (exact project name) are separate' ($req.Count -eq 5 -and $miss.Count -eq 1 -and $miss[0] -match 'Delete the data' -and $none.Count -eq 0) ($miss -join ';')
$ap = [pscustomobject]@{ state = 'approved'; expiresAt = $now.AddMinutes(-1).ToString('s') + 'Z' }
Test-Condition 'approvals expire with their plan (approved but not run in time = expired)' ((Get-AgentApprovalState $ap $now) -eq 'expired' -and (Get-AgentApprovalState ([pscustomobject]@{ state = 'used'; expiresAt = '' }) $now) -eq 'used') ''

$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$work = Join-Path ([IO.Path]::GetTempPath()) "tpm-agent-$id"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$cf = Write-AgentClientFile -Dir (Join-Path $work 'p1-client') -Port 18190 -Token $t1.Token -Record $t1.Record -StackName 'x'
$cfText = [IO.File]::ReadAllText($cf)
$acl = (& icacls $cf) -join ' '
Test-Condition 'connection file: DPAPI blob only (no plaintext or base64 token), restricted ACL, decrypts for this account' ($cfText -notmatch [regex]::Escape($t1.Token) -and $cfText -notmatch [regex]::Escape([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($t1.Token))) -and $cfText -match 'DPAPI-CurrentUser' -and (Read-AgentClientToken $cf) -eq $t1.Token -and $acl -notmatch 'BUILTIN\\Users|Everyone|\(I\)') $acl
Test-Condition 'connection file: removed only by the token it holds' (-not (Remove-AgentClientFile (Join-Path $work 'p1-client') 18190 'at-0000000000') -and (Remove-AgentClientFile (Join-Path $work 'p1-client') 18190 $t1.Record.id) -and -not (Test-Path -LiteralPath $cf)) ''

$clientText = [IO.File]::ReadAllText($client)
# Code only: the comment-based help, line comments and the usage text (help here-string) are documentation.
$code = [regex]::Replace($clientText, '(?s)<#.*?#>', '')
$code = [regex]::Replace($code, "(?s)@'.*?'@", '')
$code = ($code -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
$forbidden = @('docker', 'Invoke-Docker', 'cloudflare.com', 'Invoke-Expression', 'iex ', 'Start-Process', 'Invoke-Item', '& cmd', 'cookie', 'Cookie', 'x-csrf', 'X-CSRF', "'Origin'", 'Set-Content', 'Out-File', 'Remove-Item', 'New-Item', 'Copy-Item', 'Move-Item', 'WriteAllText', '/api/agent-access', 'goauthentik', '/api/v3', 'launch.url')
$hits = @($forbidden | Where-Object { $code.Contains($_) })
Test-Condition 'client: never runs Docker, calls Cloudflare/authentik, writes or deletes files, starts processes, evaluates text, uses cookies/Origin/CSRF or the browser API' (-not $hits.Count) ($hits -join ', ')
$paths = @([regex]::Matches($code, "'(/api/[^'?$ ]*)") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
$badPaths = @($paths | Where-Object { $_ -notlike '/api/agent/*' })
Test-Condition 'client: talks to /api/agent/* only, through a loopback manager address check' (-not $badPaths.Count -and $code -match [regex]::Escape("'^http://(127\.0\.0\.1|localhost):[0-9]{4,5}$'")) ($badPaths -join ', ')
$skill = [IO.File]::ReadAllText((Join-Path $skillDir 'SKILL.md'))
$fm = [regex]::Match($skill, '^---\r?\n([\s\S]*?)\r?\n---')
Test-Condition 'skill: SKILL.md has front matter with name dtc and a description; references and client exist' ($fm.Success -and $fm.Groups[1].Value -match '(?m)^name:\s*dtc\s*$' -and $fm.Groups[1].Value -match '(?m)^description:\s*\S' -and (Test-Path (Join-Path $skillDir 'references\application-discovery.md')) -and (Test-Path (Join-Path $skillDir 'references\deployment-workflow.md')) -and (Test-Path (Join-Path $skillDir 'references\security-policy.md'))) ''
$allSkill = (Get-ChildItem -LiteralPath $skillDir -Recurse -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
$allSkill += [IO.File]::ReadAllText((Join-Path $repo 'integrations\claude-code\README.md')) + [IO.File]::ReadAllText((Join-Path $repo 'integrations\claude-code\install-skill.ps1'))
# Private names come from this PC (never written into the test); host names and e-mail addresses must be examples.
$private = @($env:USERPROFILE, $env:USERNAME, $env:COMPUTERNAME) | Where-Object { $_ -and $_.Length -ge 3 }
$privHits = @($private | Where-Object { $allSkill -match ('(?i)(^|[^A-Za-z0-9])' + [regex]::Escape($_) + '([^A-Za-z0-9]|$)') })
$domains = @([regex]::Matches($allSkill, '(?i)\b[a-z0-9-]+(\.[a-z0-9-]+)*\.(com|net|org|io|dev|app|de|uk|cloud)\b') | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique |
    Where-Object { $_ -notmatch '(^|\.)example\.(com|net|org)$' -and $_ -notin 'github.com', 'hub.docker.com', 'docker.io', 'ghcr.io', 'quay.io', 'lscr.io', 'linuxserver.io', 'docs.linuxserver.io', 'api.cloudflare.com', 'claude.com', 'raw.githubusercontent.com', 'dtc.example.com' })
$mails = @([regex]::Matches($allSkill, '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}') | ForEach-Object { $_.Value } | Where-Object { $_ -notmatch '@example\.(com|net|org|test)$' })
Test-Condition 'skill and installer: no private paths, account or machine names; only example domains and e-mail addresses' (-not $privHits.Count -and -not $domains.Count -and -not $mails.Count) "private=$($privHits.Count) domains=$($domains -join ',') mails=$($mails -join ',')"

# Installer (into a temporary skills folder; the user's folder is never touched by the test).
$installer = Join-Path $repo 'integrations\claude-code\install-skill.ps1'
$skRoot = Join-Path $work 'skills'
function Invoke-Installer([string[]]$Arguments) {
  $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $o = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $installer -SkillsRoot $skRoot @Arguments 2>&1 | ForEach-Object { "$_" } | Out-String; $c = $LASTEXITCODE }
  finally { $ErrorActionPreference = $prev }
  return [pscustomobject]@{ Code = $c; Text = $o }
}
$i1 = Invoke-Installer @()
$i2 = Invoke-Installer @()
Test-Condition 'installer: installs the skill, and a second run with the same version changes nothing' ($i1.Code -eq 0 -and (Test-Path (Join-Path $skRoot 'dtc\SKILL.md')) -and (Test-Path (Join-Path $skRoot 'dtc\scripts\dtc.ps1')) -and $i2.Code -eq 0 -and $i2.Text -match 'already up to date' -and @(Get-ChildItem -LiteralPath $skRoot -Directory).Count -eq 1) "$($i1.Text) | $($i2.Text)"
[IO.File]::AppendAllText((Join-Path $skRoot 'dtc\SKILL.md'), "`nlocal edit`n")
$i3 = Invoke-Installer @()
$i3w = Invoke-Installer @('-WhatIf')
$stillEdited = [IO.File]::ReadAllText((Join-Path $skRoot 'dtc\SKILL.md')) -match 'local edit'
$i4 = Invoke-Installer @('-Force')
$backups = @(Get-ChildItem -LiteralPath $skRoot -Directory -Filter 'dtc.backup-*')
Test-Condition 'installer: a different installed copy is not replaced without -Force (non-interactive) or by -WhatIf; -Force keeps a backup first' ($i3.Code -eq 1 -and $i3.Text -match '-Force' -and $stillEdited -and $i4.Code -eq 0 -and $backups.Count -eq 1 -and ([IO.File]::ReadAllText((Join-Path $backups[0].FullName 'SKILL.md')) -match 'local edit') -and -not ([IO.File]::ReadAllText((Join-Path $skRoot 'dtc\SKILL.md')) -match 'local edit')) "$($i3.Code) $($i4.Code) backups=$($backups.Count) $($i3w.Text)"
$linkRoot = Join-Path $work 'skills-link'
$null = & cmd.exe /c mklink /J "$linkRoot" "$skRoot" 2>&1
$prevRoot = $skRoot; $skRoot = $linkRoot
$i5 = Invoke-Installer @('-Force')
$skRoot = $prevRoot
$skRoot = Join-Path $linkRoot 'inner'
$i5b = Invoke-Installer @('-Force')
$skRoot = $prevRoot
Test-Condition 'installer: a skills folder that is a link or junction, or sits in one, is refused' ($i5.Code -ne 0 -and $i5.Text -match 'link or junction' -and $i5b.Code -ne 0 -and $i5b.Text -match 'link or junction' -and -not (Test-Path (Join-Path $linkRoot 'inner'))) "$($i5.Text) | $($i5b.Text)"
if (Test-Path -LiteralPath $linkRoot) { & cmd.exe /c rmdir "$linkRoot" | Out-Null }
$i6 = Invoke-Installer @('-Uninstall')
Test-Condition 'installer: -Uninstall moves the skill to a backup folder (nothing is deleted)' ($i6.Code -eq 0 -and -not (Test-Path (Join-Path $skRoot 'dtc')) -and @(Get-ChildItem -LiteralPath $skRoot -Directory -Filter 'dtc.backup-*').Count -ge 1) $i6.Text

# --- Part 2: throwaway manager --------------------------------------------------------------------------------------------
# Docker: Part 2 needs a disposable network (the throwaway deployment's proxy network); Part 3 deploys containers.
$dockerUp = $false
try { $null = & docker version --format '{{.Server.Version}}' 2>$null; $dockerUp = ($LASTEXITCODE -eq 0) } catch { }
$dockerOk = $dockerUp -and -not $SkipDocker
$script:AgentBodies = New-Object System.Collections.ArrayList
function Invoke-Agent($Server, [string]$Token, [string]$Method, [string]$Path, $Body = $null, [hashtable]$Headers = @{}) {
  $h = @{ Accept = 'application/json' }
  if ($Token) { $h['Authorization'] = "Bearer $Token" }
  if ($Method -ne 'GET') { $h['Content-Type'] = 'application/json' }
  foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
  $json = $null
  if ($null -ne $Body) { $json = $(if ($Body -is [string]) { $Body } else { ConvertTo-Json -InputObject $Body -Depth 12 -Compress }) } elseif ($Method -ne 'GET') { $json = '{}' }
  $r = Invoke-RawHttp -Port $Server.Port -Method $Method -Path $Path -Headers $h -Body $json
  $null = $script:AgentBodies.Add($r.Body)
  $data = $null; try { $data = $r.Body | ConvertFrom-Json } catch { }
  return [pscustomobject]@{ Status = $r.Status; Data = $data; Body = $r.Body }
}
function Get-Ticks($Plan) { return @(@($Plan.Data.agent.summary.required) | ForEach-Object { [string]$_.id } | Where-Object { $_ -like 'ack:*' -or $_ -in 'agent-settings', 'lan-ports', 'reuse-data' }) }
function New-UiToken($Ui, [string[]]$Scopes, [int]$Days = 1) {
  $r = Invoke-WebUi $Ui POST '/api/agent-access/token' @{ label = 'Test agent'; scopes = $Scopes; days = $Days; confirm = $true }
  if ($r.Status -ne 200) { throw "token creation failed: $(Short $r)" }
  return [pscustomobject]@{ Token = (Read-AgentClientToken $r.Data.clientFile); Id = $r.Data.token.id; File = $r.Data.clientFile; Response = $r }
}
function Invoke-Client([string[]]$Arguments) {
  $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $client @Arguments 2>&1 | ForEach-Object { "$_" } | Out-String; $code = $LASTEXITCODE }
  finally { $ErrorActionPreference = $prev }
  $null = $script:AgentBodies.Add($out)
  $data = $null; try { $data = $out | ConvertFrom-Json } catch { }
  return [pscustomobject]@{ Code = $code; Text = $out; Data = $data }
}
function Get-ComposeText([string]$WebImage, [string]$DbImage, [int]$WebPort = 8080) {
  return @"
services:
  web:
    image: $WebImage
    ports: ["18080:$WebPort"]
    environment:
      DATABASE_URL: postgres://app:`${DB_PASSWORD}@db/app
      APP_SECRET_KEY: changeme
      ADMIN_EMAIL: `${ADMIN_EMAIL}
    depends_on:
      db: { condition: service_healthy }
      migrate: { condition: service_completed_successfully }
    volumes: [uploads:/app/uploads]
    networks: [backend]
  migrate:
    image: $WebImage
    command: ["migrate"]
    restart: "no"
    environment:
      DB_PASSWORD: `${DB_PASSWORD}
    networks: [backend]
  worker:
    image: $WebImage
    command: ["worker"]
    environment:
      DB_PASSWORD: `${DB_PASSWORD}
    networks: [backend]
  db:
    image: $DbImage
    environment:
      POSTGRES_PASSWORD: `${DB_PASSWORD}
    healthcheck: { test: ["CMD", "pg_isready"], interval: 10s }
    volumes: [pgdata:/var/lib/postgresql/data]
    networks: [backend]
networks: { backend: {} }
volumes: { uploads: {}, pgdata: {} }
"@
}

$ui = $null; $mock = $null; $netName = ''; $before = @()
$apiToken = 'mockTok_' + [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$acct = 'acc0000000000000000000000000001'
$tunnelId = '11111111-2222-3333-4444-555555555555'
$agentFile = Join-Path $work 'agent-access.json'
$agentDir = Join-Path $work 'agent'
try {
  $install = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName "tpm-agent-$id"
  $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token $apiToken
  if ($dockerUp) { $netName = "tpm-agent-$id-proxy"; $null = Invoke-Docker network create $netName }
  $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base -ExtraArgs @('-AgentAccessFile', "`"$agentFile`"", '-AgentClientDir', "`"$agentDir`"")
  $null = Connect-WebUi $ui

  # Authentication and the separation of the two APIs.
  $noTok = Invoke-Agent $ui '' GET '/api/agent/status'
  $badTok = Invoke-Agent $ui ('dtca_' + ('A' * 43)) GET '/api/agent/status'
  $cookieOnly = Invoke-RawHttp -Port $ui.Port -Path '/api/agent/status' -Headers @{ Cookie = $ui.Cookie }
  Test-Condition 'auth: the agent API refuses no token (401), an unknown token (401) and a browser session cookie (403)' ($noTok.Status -eq 401 -and $noTok.Data.code -eq 'no-token' -and $badTok.Status -eq 401 -and $badTok.Data.code -eq 'unknown' -and $cookieOnly.Status -eq 403) "$($noTok.Status) $($badTok.Status) $($cookieOnly.Status)"
  $badHost = Invoke-RawHttp -Port $ui.Port -Path '/api/agent/status' -HostHeader 'evil.example:80' -Headers @{ Authorization = 'Bearer x' }
  Test-Condition 'auth: DNS rebinding protection applies to the agent API (wrong Host header: 421)' ($badHost.Status -eq 421) "$($badHost.Status)"
  $tokNoConfirm = Invoke-WebUi $ui POST '/api/agent-access/token' @{ scopes = @('read', 'plan', 'apply') }
  $tokNoCsrf = Invoke-WebUi $ui POST '/api/agent-access/token' @{ scopes = @('read', 'plan', 'apply'); confirm = $true } -NoCsrf
  $tokXOrigin = Invoke-WebUi $ui POST '/api/agent-access/token' @{ scopes = @('read', 'plan', 'apply'); confirm = $true } -Origin 'http://evil.example'
  $tokBearer = Invoke-RawHttp -Port $ui.Port -Method POST -Path '/api/agent-access/token' -Headers @{ Authorization = 'Bearer x'; 'Content-Type' = 'application/json' } -Body '{"confirm":true}'
  Test-Condition 'tokens: only a signed-in browser creates them (confirmation, CSRF token and same origin required; a bearer token cannot)' ($tokNoConfirm.Status -eq 400 -and $tokNoCsrf.Status -eq 403 -and $tokXOrigin.Status -eq 403 -and $tokBearer.Status -eq 401 -and -not (Test-Path -LiteralPath $agentFile)) "$($tokNoConfirm.Status) $($tokNoCsrf.Status) $($tokXOrigin.Status) $($tokBearer.Status)"

  $ro = New-UiToken $ui @('read')
  $storeText = [IO.File]::ReadAllText($agentFile)
  Test-Condition 'tokens: the store keeps the hash only; the browser never receives the value' ($storeText -notmatch [regex]::Escape($ro.Token) -and $storeText -match (Get-AgentTokenHash $ro.Token) -and $ro.Response.Body -notmatch 'dtca_') ''
  $st = Invoke-Agent $ui $ro.Token GET '/api/agent/status'
  Test-Condition 'status: manager version, deployment, token scopes and capabilities (apply not available to a read token)' ($st.Status -eq 200 -and $st.Data.manager.agentApi -eq 1 -and (@($st.Data.token.scopes) -join ',') -eq 'read' -and -not @($st.Data.capabilities | Where-Object { $_.id -eq 'apply-approved' })[0].available) (Short $st)
  $withOrigin = Invoke-Agent $ui $ro.Token GET '/api/agent/status' $null @{ Origin = "http://127.0.0.1:$($ui.Port)" }
  $bearerBrowserApi = Invoke-RawHttp -Port $ui.Port -Path '/api/services' -Headers @{ Authorization = "Bearer $($ro.Token)" }
  Test-Condition 'auth: a valid token with an Origin header is refused (browser-originated); a token never opens the browser API' ($withOrigin.Status -eq 403 -and $bearerBrowserApi.Status -eq 401) "$($withOrigin.Status) $($bearerBrowserApi.Status)"
  $roPlan = Invoke-Agent $ui $ro.Token POST '/api/agent/catalog-draft' @{ appId = 'uptime-kuma' }
  $roUnknown = Invoke-Agent $ui $ro.Token GET '/api/agent/nothing'
  Test-Condition 'scopes: a read-only token cannot create drafts or plans (403); unknown agent endpoints are 404' ($roPlan.Status -eq 403 -and $roPlan.Data.code -eq 'scope' -and $roUnknown.Status -eq 404) "$($roPlan.Status) $($roUnknown.Status)"

  # Resolution: names, links, images (no download).
  $rv = { param($q) Invoke-Agent $ui $ro.Token GET "/api/agent/resolve?q=$([Uri]::EscapeDataString($q))" }
  $rMealie = & $rv 'Mealie'; $rLdap = & $rv 'ldap'; $rGh = & $rv 'https://github.com/miniflux/v2'; $rEvil = & $rv 'https://evil.example.com/install.sh'
  $rLocal = & $rv 'http://127.0.0.1:8080/compose.yaml'; $rCa = & $rv 'https://ca.unraid.net/apps/plex'; $rImg = & $rv "ghcr.io/example/app:1.0"; $rUnknown = & $rv 'Zzyzx Totally Unknown App'
  $rKuma = & $rv 'https://github.com/louislam/uptime-kuma'
  Test-Condition 'resolve: a catalog name is matched exactly and the catalog is preferred (or the existing copy is reported first)' ($rMealie.Status -eq 200 -and @($rMealie.Data.catalog | Where-Object { $_.id -eq 'mealie' -and $_.match -eq 'exact' }).Count -eq 1 -and $rMealie.Data.next -in 'catalog-draft', 'ask-existing-or-new') (Short $rMealie)
  Test-Condition 'resolve: several partial matches are ambiguous (ask which one), never guessed' ($rLdap.Data.ambiguous -and $rLdap.Data.next -eq 'ask-which-one' -and @($rLdap.Data.catalog).Count -ge 2) (Short $rLdap)
  Test-Condition 'resolve: a GitHub repository is a supported link (import), checked without DNS or download' ($rGh.Data.classification -eq 'supported-link' -and $rGh.Data.sourceKind -eq 'github-repo' -and $rGh.Data.link.ok) (Short $rGh)
  Test-Condition 'resolve: unknown hosts, local http addresses and Community Applications pages are unsupported links with guidance' ($rEvil.Data.classification -eq 'unsupported-link' -and $rLocal.Data.classification -eq 'unsupported-link' -and $rLocal.Data.link.reason -match 'https' -and $rCa.Data.classification -eq 'unsupported-link' -and (@($rCa.Data.guidance) -join ' ') -match 'template') "$(Short $rEvil) | $(Short $rLocal)"
  Test-Condition 'resolve: image references and unknown names (find the official source, confirm with the person)' ($rImg.Data.classification -eq 'image' -and $rUnknown.Data.classification -eq 'name' -and $rUnknown.Data.next -eq 'find-official-source') "$(Short $rImg) | $(Short $rUnknown)"
  Test-Condition 'resolve: an upstream link of a curated app points to the catalog entry' (@($rKuma.Data.catalog | Where-Object { $_.id -eq 'uptime-kuma' }).Count -eq 1) (Short $rKuma)
  $tooLong = & $rv ('a' * 600)
  Test-Condition 'resolve: oversized input is refused' ($tooLong.Status -eq 400) "$($tooLong.Status)"

  # Planning token (read + plan + apply).
  $tok = New-UiToken $ui @('read', 'plan', 'apply')
  $roAfter = Invoke-Agent $ui $ro.Token GET '/api/agent/status'
  Test-Condition 'tokens: one per deployment; creating a new one revokes the previous token' ($roAfter.Status -eq 401 -and $roAfter.Data.code -eq 'unknown') (Short $roAfter)
  $imp = Invoke-Agent $ui $tok.Token POST '/api/agent/import' @{ texts = @(Get-ComposeText "ghcr.io/example/agentapp:2.1.0@$fakeDigest" "postgres:16.4-alpine@$fakeDigest"); format = 'compose'; name = 'Agent App'; confirm = $true }
  $svcRoles = @{}; foreach ($s in @($imp.Data.services)) { $svcRoles[$s.name] = $s.role }
  $gen = @($imp.Data.inputs | Where-Object { $_.type -eq 'generated' })
  Test-Condition 'import: pasted multi-service Compose (app, database, init job, worker, volumes) becomes a draft with roles' ($imp.Status -eq 200 -and $svcRoles['db'] -eq 'database' -and $svcRoles['migrate'] -eq 'init' -and $svcRoles['worker'] -eq 'worker' -and $svcRoles['web'] -eq 'app' -and @($imp.Data.services | Where-Object { $_.name -eq 'db' })[0].volumes.Count -ge 1) (Short $imp)
  Test-Condition 'import: secrets are generated on this PC (one shared database secret, the example value replaced); missing settings are open questions' ($gen.Count -ge 2 -and @($imp.Data.unresolved | Where-Object { $_.field -eq 'inputs.adminEmail' }).Count -eq 1) (($imp.Data.inputs | ConvertTo-Json -Compress -Depth 4))
  Test-Condition 'import: pasted Compose without a project link is never deployable (no invented documentation)' (-not $imp.Data.deployable) ''
  $impBad = Invoke-Agent $ui $tok.Token POST '/api/agent/import' @{ texts = @("services:`n  app:`n    image: ghcr.io/example/vpnapp:1.0@$fakeDigest`n    cap_add: [NET_ADMIN]`n    ports: ['8080:80']`n  builder:`n    build: .`n"); format = 'compose' }
  Test-Condition 'import: unsupported features (source builds, capabilities) are reported and block deployment' ($impBad.Status -eq 200 -and @($impBad.Data.unsupported).Count -ge 1 -and -not $impBad.Data.deployable) (Short $impBad)
  $impLocal = Invoke-Agent $ui $tok.Token POST '/api/agent/import' @{ url = 'http://127.0.0.1:8080/compose.yaml' }
  Test-Condition 'import: local or unsupported links are refused (422) before anything is fetched' ($impLocal.Status -eq 422) (Short $impLocal)
  $impOk = Invoke-Agent $ui $tok.Token POST '/api/agent/import' @{ texts = @(Get-ComposeText "ghcr.io/example/agentapp:2.1.0@$fakeDigest" "postgres:16.4-alpine@$fakeDigest"); format = 'compose'; name = 'Agent App'; sourceUrl = 'https://github.com/example/agentapp' }
  $planOpen = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $impOk.Data.draftId; access = 'local'; auth = 'none' }
  Test-Condition 'plan: open questions (required setting) block the plan and nothing can be approved' ($planOpen.Status -eq 200 -and -not $planOpen.Data.canApply -and -not $planOpen.Data.agent.planId -and @($planOpen.Data.blockers).Count) (Short $planOpen)

  $acksImp = @(@($impOk.Data.findings | ForEach-Object { $_.id }) + 'auth:none')
  $planSet = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $impOk.Data.draftId; access = 'local'; auth = 'none'; acknowledge = $acksImp; inputs = @{ adminEmail = 'owner@example.test' }; project = "imp-$id" }
  $setReq = @($planSet.Data.agent.summary.required | Where-Object { $_.id -eq 'agent-settings' })
  Test-Condition 'settings: values an agent chose are shown and need their own confirmation; acknowledged findings too' ($planSet.Data.canApply -and $setReq.Count -eq 1 -and $setReq[0].label -match 'adminEmail=owner@example\.test' -and @($planSet.Data.agent.summary.settings).Count -eq 1 -and @($planSet.Data.agent.summary.required | Where-Object { $_.id -like 'ack:*' }).Count -ge 1) (Short $planSet)
  $badTz = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $impOk.Data.draftId; access = 'local'; auth = 'none'; timezone = "Europe/Berlin'`nX=1" }
  Test-Condition 'settings: an invalid time zone is refused (400)' ($badTz.Status -eq 400) (Short $badTz)
  $null = Invoke-RawHttp -Port $ui.Port -Path '/api/agent/x%0d%0aFORGED-LINE%20agent-approval-approved' -Headers @{ Authorization = 'Bearer x' }
  $auditNow = [IO.File]::ReadAllText((Join-Path $install 'logs\webui-audit.log'))
  Test-Condition 'audit: request paths cannot inject lines into the audit log' (-not ($auditNow -split "`r?`n" | Where-Object { $_ -like 'FORGED-LINE*' }).Count -and $auditNow -match 'FORGED-LINE') ''

  # Catalog plans, approvals, refusals.
  $cd = Invoke-Agent $ui $tok.Token POST '/api/agent/catalog-draft' @{ appId = 'uptime-kuma' }
  $pl = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $cd.Data.draftId; access = 'local'; auth = 'none'; project = "kuma-$id"; anotherInstance = $true; instanceLabel = 'Agent test' }
  $sm = $pl.Data.agent.summary
  Test-Condition 'plan: a catalog plan returns a plan id, a digest, a short code, an expiry and the server-built summary' ($pl.Status -eq 200 -and $pl.Data.canApply -and $pl.Data.agent.planId -and $pl.Data.agent.digest -match '^[0-9a-f]{64}$' -and $pl.Data.agent.code -and $sm.ownership.mode -eq 'managed' -and @($sm.images | Where-Object { $_.image -match '@sha256:' }).Count -ge 1 -and $sm.exposure.access -eq 'local' -and $sm.rollback) (Short $pl)
  $earlyApply = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = 'nope' }
  $wrongDigest = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $pl.Data.agent.planId; digest = ('0' * 64) }
  Test-Condition 'approval: unknown requests cannot be applied; a wrong digest cannot request approval' ($earlyApply.Status -eq 404 -and $wrongDigest.Status -eq 409) "$($earlyApply.Status) $($wrongDigest.Status)"
  $rq = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $pl.Data.agent.planId; digest = $pl.Data.agent.digest }
  $rq2 = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $pl.Data.agent.planId; digest = $pl.Data.agent.digest }
  Test-Condition 'approval: a request is pending with the same code; asking again returns the same request' ($rq.Status -eq 200 -and $rq.Data.state -eq 'pending' -and $rq.Data.code -eq $pl.Data.agent.code -and $rq2.Data.requestId -eq $rq.Data.requestId) (Short $rq)
  $pendingApply = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $rq.Data.requestId }
  $selfApprove = Invoke-Agent $ui $tok.Token POST '/api/agent-access/decide' @{ requestId = $rq.Data.requestId; decision = 'approve'; digest = $pl.Data.agent.digest; confirm = $true }
  $selfApprove2 = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/decide' @{ requestId = $rq.Data.requestId; decision = 'approve' }
  Test-Condition 'approval: a pending plan cannot be applied (409); the agent cannot approve through either API' ($pendingApply.Status -eq 409 -and $pendingApply.Data.code -eq 'pending' -and $selfApprove.Status -eq 401 -and $selfApprove2.Status -eq 404) "$($pendingApply.Status) $($selfApprove.Status) $($selfApprove2.Status)"
  $view = Invoke-WebUi $ui GET '/api/agent-access'
  $mine = @($view.Data.requests | Where-Object { $_.requestId -eq $rq.Data.requestId })
  Test-Condition 'browser: the pending request shows the server summary and the same code' ($view.Status -eq 200 -and $mine.Count -eq 1 -and $mine[0].state -eq 'pending' -and $mine[0].code -eq $rq.Data.code -and $mine[0].summary.title -match 'Uptime Kuma') (Short $view)
  $decNoCsrf = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rq.Data.requestId; decision = 'approve'; digest = $pl.Data.agent.digest; confirm = $true } -NoCsrf
  $decWrong = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rq.Data.requestId; decision = 'approve'; digest = ('1' * 64); confirm = $true }
  $decNoConfirm = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rq.Data.requestId; decision = 'approve'; digest = $pl.Data.agent.digest }
  Test-Condition 'browser: approving needs the CSRF token, the reviewed digest and an explicit confirmation' ($decNoCsrf.Status -eq 403 -and $decWrong.Status -eq 409 -and $decNoConfirm.Status -eq 400) "$($decNoCsrf.Status) $($decWrong.Status) $($decNoConfirm.Status)"
  $deny = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rq.Data.requestId; decision = 'deny' }
  $deniedApply = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $rq.Data.requestId }
  $reDecide = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rq.Data.requestId; decision = 'approve'; digest = $pl.Data.agent.digest; confirm = $true }
  Test-Condition 'approval: a denied plan cannot be applied (403) or approved later (409)' ($deny.Status -eq 200 -and $deny.Data.state -eq 'denied' -and $deniedApply.Status -eq 403 -and $deniedApply.Data.code -eq 'denied' -and $reDecide.Status -eq 409) "$($deny.Status) $($deniedApply.Status) $($reDecide.Status)"

  # Stale plan: approved, then the installation folder is no longer empty before the run.
  $pl2 = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $cd.Data.draftId; access = 'local'; auth = 'none'; project = "kuma2-$id"; anotherInstance = $true; instanceLabel = 'Agent test' }
  $rq3 = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $pl2.Data.agent.planId; digest = $pl2.Data.agent.digest }
  $ok3 = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rq3.Data.requestId; decision = 'approve'; digest = $pl2.Data.agent.digest; confirm = $true }
  $folder2 = [string]$pl2.Data.container.folder
  New-Item -ItemType Directory -Force -Path $folder2 | Out-Null
  [IO.File]::WriteAllText((Join-Path $folder2 'someone-else.txt'), 'x')
  $stale = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $rq3.Data.requestId }
  $stage = @($stale.Data.journal.stages | Where-Object { $_.stage -eq 'install' })[0]
  Test-Condition 'stale plan: an approved plan whose target changed fails at the first stage; nothing is written; the journal says why' ($ok3.Data.state -eq 'approved' -and $stale.Status -eq 200 -and -not $stale.Data.ok -and $stage.status -eq 'failed' -and $stage.message -match 'no longer empty' -and @(Get-ChildItem -LiteralPath $folder2).Count -eq 1) (Short $stale)
  $retry = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $rq3.Data.requestId }
  Test-Condition 'idempotent: an approval runs once; a retry is refused with the recorded result (operation id)' ($retry.Status -eq 409 -and $retry.Data.code -eq 'used' -and $retry.Data.result.operationId -eq $stale.Data.operationId) (Short $retry)
  Remove-Item -LiteralPath $folder2 -Recurse -Force

  # Settings an agent may not choose; hostname collisions; public hostnames outside the domains.
  $cat = Invoke-Agent $ui $tok.Token GET '/api/agent/catalog'
  $withPw = @($cat.Data.apps | Where-Object { $_.installable -and -not $_.headless -and @($_.inputs | Where-Object { -not $_.agentMaySet -and $_.type -in 'password', 'secret' }).Count })[0]
  if ($withPw) {
    $pwInput = @($withPw.inputs | Where-Object { $_.type -in 'password', 'secret' })[0]
    $pwPlan = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ appId = $withPw.id; access = 'local'; auth = 'none'; inputs = @{ $pwInput.id = 'hunter2' } }
    Test-Condition "settings: an agent cannot choose a password or secret ($($withPw.id).$($pwInput.id)) - 403" ($pwPlan.Status -eq 403) (Short $pwPlan)
  } else { Add-Result 'SKIP' 'settings: password input refusal' 'no catalog app with a password input' }
  $busy = Invoke-WebUiChange $ui @{ op = 'add'; name = 'busy'; service = @{ name = 'busy'; hostnames = @("busy-$id.home.example"); target = @{ type = 'auto'; host = '192.0.2.11'; port = 8080; protocol = 'http' }; cloudflare = @{ publish = $false; access = $false }; middlewares = @('default-headers@file') }; cloudflare = @{ automate = $false } }
  $coll = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $cd.Data.draftId; access = 'lan'; auth = 'none'; hostname = "busy-$id.home.example"; project = "kuma3-$id"; acknowledge = @('auth:none'); anotherInstance = $true }
  Test-Condition 'plan: a host name another route already serves is a blocker (one owner per host name)' ($busy.Apply.Status -eq 200 -and -not $coll.Data.canApply -and (@($coll.Data.blockers) -join ' ') -match "busy-$id") "$(Short $busy.Apply) | $(Short $coll)"
  $outside = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $cd.Data.draftId; access = 'public'; auth = 'cloudflare-access'; hostname = 'app.not-my-domain.test' }
  Test-Condition 'plan: a public host name outside the deployment''s Cloudflare domains is refused' ($outside.Status -eq 400 -and $outside.Body -match 'not in a Cloudflare domain') (Short $outside)

  # Cloudflare connected (mock): public hostname and overwrite confirmations.
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $apiToken }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/domains' @{ zoneIds = @('zone00000000000000000000000000001') }
  $sel = Invoke-WebUi $ui POST '/api/cloudflare/select' @{ accountId = $acct; tunnelId = $tunnelId }
  $st2 = Invoke-Agent $ui $tok.Token GET '/api/agent/status'
  Test-Condition 'status: Cloudflare readiness and the allowed domains are reported' ($sel.Status -eq 200 -and $st2.Data.cloudflare.connected -and (@($st2.Data.cloudflare.domains) -join ',') -eq 'example.test') (Short $st2)
  # The application's own sign-in (authentik is not set up here; Cloudflare Access in provisioning needs allowed e-mails).
  $pubPlan = { param($h)
    Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $cd.Data.draftId; access = 'public'; auth = 'native'; hostname = $h; acknowledge = @('auth:native'); anotherInstance = $true; instanceLabel = 'Agent test'; project = ('k' + ($h -replace '[^a-z0-9]', '').Substring(0, 8) + $id) } }
  $pp = & $pubPlan "kuma-$id.example.test"
  $ppReq = @($pp.Data.agent.summary.required | ForEach-Object { $_.id })
  Test-Condition 'public plan: the summary marks the new public host name and requires its separate confirmation' ($pp.Data.canApply -and $pp.Data.agent.summary.exposure.public -and $ppReq -contains 'public-hostname' -and @($pp.Data.agent.summary.cloudflare).Count -ge 1) (Short $pp)
  if ($pp.Data.canApply) {
    $pr = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $pp.Data.agent.planId; digest = $pp.Data.agent.digest }
    $noPub = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $pr.Data.requestId; decision = 'approve'; digest = $pp.Data.agent.digest; confirm = $true }
    $noAck = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $pr.Data.requestId; decision = 'approve'; digest = $pp.Data.agent.digest; confirm = $true; approvePublic = $true }
    $withPub = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $pr.Data.requestId; decision = 'approve'; digest = $pp.Data.agent.digest; confirm = $true; approvePublic = $true; confirmed = @(Get-Ticks $pp) }
    Test-Condition 'public plan: approving without the publication confirmation is refused (400); with it, approved' ($noPub.Status -eq 400 -and $noPub.Body -match 'Publish' -and $withPub.Status -eq 200 -and $withPub.Data.state -eq 'approved') "$(Short $noPub) | $(Short $withPub)"
    Test-Condition 'acknowledgements: an acknowledgement the agent sent (auth:native) is a separate confirmation the person must tick' ($ppReq -contains 'ack:auth:native' -and $noAck.Status -eq 400 -and $noAck.Body -match 'sign-in choice') (Short $noAck)
  }
  $tk = & $pubPlan 'taken.example.test'
  $tkReq = @($tk.Data.agent.summary.required | ForEach-Object { $_.id })
  if ($tk.Data.canApply) {
    $tr = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $tk.Data.agent.planId; digest = $tk.Data.agent.digest }
    $noOw = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $tr.Data.requestId; decision = 'approve'; digest = $tk.Data.agent.digest; confirm = $true; approvePublic = $true }
    Test-Condition 'overwrite: an existing Cloudflare record needs its own confirmation before the plan can be approved' (@($tkReq | Where-Object { $_ -like 'cloudflare-overwrite:*' }).Count -ge 1 -and $noOw.Status -eq 400 -and $noOw.Body -match 'Overwrite') "$($tkReq -join ',') $(Short $noOw)"
  } else { Test-Condition 'overwrite: plan for an existing DNS record' $false (Short $tk) }
  $mockAfter = Get-MockState $mock
  Test-Condition 'cloudflare: planning and approving changed nothing at Cloudflare (no record for the planned host names)' (-not @($mockAfter.dns | Where-Object { $_.name -eq "kuma-$id.example.test" }).Count -and @($mockAfter.dns | Where-Object { $_.name -eq 'taken.example.test' })[0].content -eq 'elsewhere.example.net') ''

  # Replacing the token denies everything the old token asked for.
  $tokB = New-UiToken $ui @('read', 'plan', 'apply')
  $oldApprovals = @((Invoke-WebUi $ui GET '/api/agent-access').Data.requests | Where-Object { $_.tokenId -eq $tok.Id -and $_.state -in 'pending', 'approved' })
  $foreign = $(if ($pp.Data.canApply) { Invoke-Agent $ui $tokB.Token GET "/api/agent/approval?id=$($pr.Data.requestId)" } else { $null })
  Test-Condition 'replace: approvals of a replaced token are denied and invisible to the new token' (-not $oldApprovals.Count -and (-not $foreign -or $foreign.Status -eq 404)) "$($oldApprovals.Count) $(Short $foreign)"
  $tok = $tokB

  # The client script end to end (its own process, the connection file the manager wrote).
  $cs = Invoke-Client @('status', '-ConnectionFile', $tok.File)
  $cr = Invoke-Client @('resolve', '-ConnectionFile', $tok.File, '-Query', 'uptime kuma')
  $cdr = Invoke-Client @('catalog-draft', '-ConnectionFile', $tok.File, '-App', 'uptime-kuma')
  $cpl = Invoke-Client @('plan', '-ConnectionFile', $tok.File, '-Draft', [string]$cdr.Data.draftId, '-Access', 'local', '-Auth', 'none', '-Project', "kc-$id", '-AnotherInstance')
  Test-Condition 'client: status, resolve, catalog draft and a condensed plan (plan id, digest, summary) through the connection file' ($cs.Code -eq 0 -and $cs.Data.manager.agentApi -eq 1 -and $cr.Code -eq 0 -and @($cr.Data.catalog | Where-Object { $_.id -eq 'uptime-kuma' }).Count -and $cdr.Code -eq 0 -and $cpl.Code -eq 0 -and $cpl.Data.canApply -and $cpl.Data.agent.digest -and -not $cpl.Data.PSObject.Properties['container']) "$($cs.Code) $($cr.Code) $($cdr.Code) $($cpl.Code) $($cpl.Text.Substring(0, [Math]::Min(400, $cpl.Text.Length)))"
  $creq = Invoke-Client @('request-approval', '-ConnectionFile', $tok.File, '-Plan', [string]$cpl.Data.agent.planId, '-Digest', [string]$cpl.Data.agent.digest)
  $capply = Invoke-Client @('apply', '-ConnectionFile', $tok.File, '-Request', [string]$creq.Data.requestId)
  $cwait = Invoke-Client @('wait-approval', '-ConnectionFile', $tok.File, '-Request', [string]$creq.Data.requestId, '-WaitSeconds', '10')
  Test-Condition 'client: approval requested; apply before approval exits 2 with the manager''s reason; waiting reports still pending' ($creq.Code -eq 0 -and $creq.Data.state -eq 'pending' -and $capply.Code -eq 2 -and $capply.Data.code -eq 'pending' -and $cwait.Code -eq 0 -and $cwait.Data.state -eq 'pending') "$($creq.Code) $($capply.Code) $($capply.Text) $($cwait.Text)"
  $null = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $creq.Data.requestId; decision = 'deny' }
  $cRemote = Invoke-Client @('status', '-ConnectionFile', $tok.File, '-Manager', 'http://dtc.example.com:8190')
  $cNone = Invoke-Client @('status', '-ConnectionFile', (Join-Path $work 'missing.json'))
  Test-Condition 'client: refuses a manager that is not on this PC and reports a missing connection (exit 3)' ($cRemote.Code -eq 3 -and $cRemote.Text -match 'only to a manager on this PC' -and $cNone.Code -eq 3) "$($cRemote.Code) $($cNone.Code)"
  Test-Condition 'client: no output contains a token' (-not @($script:AgentBodies | Where-Object { $_ -match 'dtca_[A-Za-z0-9_-]{20}' }).Count) ''

  # --- Part 3: Docker, disposable ----------------------------------------------------------------------------------------
  if (-not $dockerOk) { Add-Result 'SKIP' 'docker: agent deployment, failure rollback, verification and rollback' $(if ($SkipDocker) { '-SkipDocker' } else { 'Docker is not running' }) }
  else {
    $img = ([regex]::Match([IO.File]::ReadAllText((Join-Path $repo 'compose.yaml')), 'image: (traefik:v[0-9.]+@sha256:[0-9a-f]{64})')).Groups[1].Value
    if ((Invoke-Docker image inspect $img).ExitCode -ne 0) { Add-Result 'SKIP' 'docker: agent deployment' "image $img not on this PC (nothing is downloaded)" }
    else {
      $before = @((Invoke-Docker ps -a --format '{{.ID}} {{.Names}}').Output | Where-Object { $_ } | ForEach-Object { $p = $_ -split ' '; [pscustomobject]@{ Id = $p[0]; Name = $p[1]; Started = ((Invoke-Docker inspect -f '{{.State.StartedAt}}' $p[0]).Output -join '') } })
      $stackText = @"
services:
  web:
    image: $img
    command: ["--api.insecure=true", "--ping=true"]
    ports: ["18999:8080"]
    environment: { APP_SECRET_KEY: changeme }
    depends_on:
      helper: { condition: service_healthy }
  helper:
    image: $img
    command: ["--ping=true"]
    healthcheck: { test: ["CMD", "traefik", "healthcheck", "--ping"], interval: 3s, retries: 10 }
    volumes: [helperdata:/data]
volumes: { helperdata: {} }
"@
      $di = Invoke-Agent $ui $tok.Token POST '/api/agent/import' @{ texts = @($stackText); format = 'compose'; name = "Agent E2E $id"; sourceUrl = 'https://github.com/example/agent-e2e' }
      $acks = @(@($di.Data.findings | ForEach-Object { $_.id }) + 'auth:none')
      # 1. A deployment that fails at the backend stage (wrong web port), rolled back after approval.
      $null = Invoke-Agent $ui $tok.Token POST '/api/agent/draft/web' @{ draftId = $di.Data.draftId; webService = 'web'; webPort = 8099; protocol = 'http' }
      $fp = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $di.Data.draftId; project = "agf-$id"; access = 'local'; auth = 'none'; acknowledge = $acks }
      Test-Condition 'e2e: an image that already runs here (Traefik) is never installed again silently' (-not $fp.Data.canApply -and (@($fp.Data.blockers) -join ' ') -match 'already runs on this PC') (Short $fp)
      $fp = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $di.Data.draftId; project = "agf-$id"; access = 'local'; auth = 'none'; acknowledge = $acks; anotherInstance = $true; instanceLabel = 'Agent test' }
      $fr = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $fp.Data.agent.planId; digest = $fp.Data.agent.digest }
      $null = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $fr.Data.requestId; decision = 'approve'; digest = $fp.Data.agent.digest; confirm = $true; confirmed = @(Get-Ticks $fp) }
      $fa = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $fr.Data.requestId }
      $fstages = @($fa.Data.journal.stages | ForEach-Object { "$($_.stage)=$($_.status)" }) -join ','
      Test-Condition 'e2e failure: the approved deployment stops at the failing stage (backend) and records what exists' ($fa.Status -eq 200 -and -not $fa.Data.ok -and $fstages -match 'install=passed' -and $fstages -match 'backend=failed' -and [string]$fa.Data.journal.state -eq 'failed') "$fstages $(Short $fa)"
      $frb = Invoke-Agent $ui $tok.Token POST '/api/agent/rollback/plan' @{ operationId = $fa.Data.operationId; deleteData = $true }
      $frq = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $frb.Data.agent.planId; digest = $frb.Data.agent.digest }
      $frNoText = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $frq.Data.requestId; decision = 'approve'; digest = $frb.Data.agent.digest; confirm = $true; confirmText = 'wrong' }
      $frOk = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $frq.Data.requestId; decision = 'approve'; digest = $frb.Data.agent.digest; confirm = $true; confirmText = "agf-$id" }
      $fra = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $frq.Data.requestId }
      $leftF = @((Invoke-Docker ps -a --filter "label=com.docker.compose.project=agf-$id" -q).Output | Where-Object { $_ })
      $volsF = @((Invoke-Docker volume ls -q --filter "name=agf-${id}_").Output | Where-Object { $_ })
      Test-Condition 'e2e failure rollback: deleting data needs the typed project name in the browser; then containers and volumes are gone' (@($frb.Data.agent.summary.required | Where-Object { $_.id -eq 'delete-data' }).Count -and $frNoText.Status -eq 400 -and $frOk.Data.state -eq 'approved' -and $fra.Status -eq 200 -and $fra.Data.ok -and -not $leftF.Count -and -not $volsF.Count) "$($frNoText.Status) $(Short $fra) left=$($leftF.Count) vols=$($volsF.Count)"
      # 2. A working deployment on a LAN route.
      $null = Invoke-Agent $ui $tok.Token POST '/api/agent/draft/web' @{ draftId = $di.Data.draftId; webService = 'web'; webPort = 8080; protocol = 'http' }
      $project = "agt-$id"
      $gp = Invoke-Agent $ui $tok.Token POST '/api/agent/plan' @{ draftId = $di.Data.draftId; project = $project; access = 'lan'; hostname = "$project.home.example"; auth = 'none'; acknowledge = $acks; anotherInstance = $true; instanceLabel = 'Agent test' }
      $gsum = $gp.Data.agent.summary
      Test-Condition 'e2e plan: the summary lists services with roles, pinned images, volumes, generated secrets (names), networks and the route' ($gp.Data.canApply -and @($gsum.services).Count -eq 2 -and @($gsum.images | Where-Object { $_.image -match '@sha256:' }).Count -eq 2 -and @($gsum.volumes).Count -ge 1 -and @($gsum.secrets).Count -ge 1 -and @($gsum.networks).Count -eq 2 -and (@($gsum.changes) -join ' ') -match "svc-$project\.yml") (Short $gp)
      $gr = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $gp.Data.agent.planId; digest = $gp.Data.agent.digest }
      $null = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $gr.Data.requestId; decision = 'approve'; digest = $gp.Data.agent.digest; confirm = $true; confirmed = @(Get-Ticks $gp) }
      $ga = Invoke-Client @('apply', '-ConnectionFile', $tok.File, '-Request', [string]$gr.Data.requestId)
      $gstages = @($ga.Data.stages | ForEach-Object { "$($_.stage)=$($_.status)" }) -join ','
      Test-Condition 'e2e apply (client): install, backend and route pass in order after approval' ($ga.Code -eq 0 -and $ga.Data.ok -and $gstages -eq 'install=passed,backend=passed,route=passed') "$gstages $($ga.Text.Substring(0, [Math]::Min(600, $ga.Text.Length)))"
      $again = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $gr.Data.requestId }
      Test-Condition 'e2e idempotent: running the same approval again is refused with the recorded operation' ($again.Status -eq 409 -and $again.Data.result.operationId -eq $ga.Data.operationId) (Short $again)
      $ver = Invoke-Agent $ui $tok.Token POST '/api/agent/verify' @{ operationId = $ga.Data.operationId }
      $vs = { param($n) [string](@($ver.Data.verification | Where-Object { $_.stage -eq $n })[0].status) }
      Test-Condition 'e2e verify: compose, images, containers, dependencies, backend pass; nothing untested is reported as passed' ($ver.Status -eq 200 -and (& $vs 'compose') -eq 'passed' -and (& $vs 'containers') -eq 'passed' -and (& $vs 'dependencies') -eq 'passed' -and (& $vs 'backend') -eq 'passed' -and (& $vs 'cloudflare') -eq 'not-applicable') (($ver.Data.verification | ForEach-Object { "$($_.stage)=$($_.status)" }) -join ', ')
      $op = Invoke-Agent $ui $tok.Token GET "/api/agent/operation?id=$($ga.Data.operationId)"
      $folder = [string](@($op.Data.resources | Where-Object { $_.kind -eq 'compose-project' })[0].detail)
      # The values of the secrets the plan listed (generated on this PC, stored only in the project's .env).
      $secretNames = @($gsum.secrets)
      $envSecrets = @(if ($folder -and (Test-Path -LiteralPath (Join-Path $folder '.env'))) { Get-Content -LiteralPath (Join-Path $folder '.env') | Where-Object { $_ -match '^([A-Z][A-Z0-9_]*)=(.+)$' -and $secretNames -contains $Matches[1] } | ForEach-Object { $kv = $_ -split '=', 2; [pscustomobject]@{ Name = $kv[0]; Value = $kv[1] } } })
      $leak = @($envSecrets | Where-Object { $v = $_.Value; @($script:AgentBodies | Where-Object { $_ -and $_.Contains($v) }).Count } | ForEach-Object { $_.Name })
      Test-Condition 'e2e secrets: no generated secret value appears in any agent API response or client output' ($envSecrets.Count -ge 1 -and $envSecrets.Count -eq $secretNames.Count -and -not $leak.Count) "names=$($secretNames -join ',') found=$($envSecrets.Count) leaked=$($leak -join ',')"
      $rb = Invoke-Agent $ui $tok.Token POST '/api/agent/rollback/plan' @{ operationId = $ga.Data.operationId; deleteData = $true }
      $rbq = Invoke-Agent $ui $tok.Token POST '/api/agent/approval/request' @{ planId = $rb.Data.agent.planId; digest = $rb.Data.agent.digest }
      $null = Invoke-WebUi $ui POST '/api/agent-access/decide' @{ requestId = $rbq.Data.requestId; decision = 'approve'; digest = $rb.Data.agent.digest; confirm = $true; confirmText = $project }
      $rba = Invoke-Agent $ui $tok.Token POST '/api/agent/apply' @{ requestId = $rbq.Data.requestId }
      $left = @((Invoke-Docker ps -a --filter "label=com.docker.compose.project=$project" -q).Output | Where-Object { $_ })
      $vols = @((Invoke-Docker volume ls -q --filter "name=${project}_").Output | Where-Object { $_ })
      Test-Condition 'e2e rollback: after approval, route, containers, volumes and files are gone' ($rba.Status -eq 200 -and $rba.Data.ok -and -not $left.Count -and -not $vols.Count -and -not (Test-Path -LiteralPath (Join-Path $install "traefik\dynamic\svc-$project.yml")) -and -not (Test-Path -LiteralPath $folder)) "$(Short $rba) left=$($left.Count) vols=$($vols.Count)"
      $rbAgain = Invoke-Agent $ui $tok.Token POST '/api/agent/rollback/plan' @{ operationId = $ga.Data.operationId }
      Test-Condition 'e2e rollback: an operation is rolled back only once' ($rbAgain.Status -eq 409) (Short $rbAgain)
      $after = @((Invoke-Docker ps -a --format '{{.ID}} {{.Names}}').Output | Where-Object { $_ } | ForEach-Object { $p = $_ -split ' '; [pscustomobject]@{ Id = $p[0]; Name = $p[1]; Started = ((Invoke-Docker inspect -f '{{.State.StartedAt}}' $p[0]).Output -join '') } })
      $changed = @($before | Where-Object { $b = $_; -not @($after | Where-Object { $_.Id -eq $b.Id -and $_.Started -eq $b.Started }).Count })
      Test-Condition 'safety: every container that existed before keeps its ID and start time (production untouched)' (-not $changed.Count) (($changed | ForEach-Object { $_.Name }) -join ', ')
    }
  }

  $rev = Invoke-WebUi $ui POST '/api/agent-access/revoke' @{ id = $tok.Id; confirm = $true }
  $afterRevoke = Invoke-Agent $ui $tok.Token GET '/api/agent/status'
  Test-Condition 'revoke: the token stops working at once and its connection file is removed' ($rev.Status -eq 200 -and $afterRevoke.Status -eq 401 -and -not (Test-Path -LiteralPath $tok.File)) "$($rev.Status) $($afterRevoke.Status)"
  $expired = New-AgentToken -Scopes @('read') -InstallPath $install -Days 1 -Now ((Get-Date).ToUniversalTime().AddDays(-3))
  $other = New-AgentToken -Scopes @('read') -InstallPath (Join-Path $work 'another') -Days 1
  Save-AgentAccessStore $agentFile @([pscustomobject]$expired.Record, [pscustomobject]$other.Record)
  $e1 = Invoke-Agent $ui $expired.Token GET '/api/agent/status'; $e2 = Invoke-Agent $ui $other.Token GET '/api/agent/status'
  [IO.File]::WriteAllText($agentFile, '{ not json')
  $e3 = Invoke-Agent $ui $expired.Token GET '/api/agent/status'
  Test-Condition 'auth: expired tokens, tokens of another deployment and a damaged store are refused (401)' ($e1.Status -eq 401 -and $e1.Data.code -eq 'expired' -and $e2.Status -eq 401 -and $e2.Data.code -eq 'other-deployment' -and $e3.Status -eq 401) "$($e1.Data.code) $($e2.Data.code) $($e3.Status)"
  $audit = [IO.File]::ReadAllText((Join-Path $install 'logs\webui-audit.log'))
  Test-Condition 'audit: agent actions and refusals are logged without token values' ($audit -match 'agent-token-created' -and $audit -match 'agent-approval-requested' -and $audit -match 'agent-refused' -and $audit -notmatch 'dtca_') ''
} finally {
  if ($ui) { Stop-TestServer $ui }
  if ($mock) { New-Item -ItemType File -Force -Path $mock.StopFile | Out-Null; Start-Sleep -Milliseconds 300; Stop-Process -Id $mock.Process.Id -Force -ErrorAction SilentlyContinue }
  if ($dockerOk) {
    foreach ($p in @("agt-$id", "agf-$id")) {
      foreach ($c2 in @((Invoke-Docker ps -a --filter "label=com.docker.compose.project=$p" -q).Output | Where-Object { $_ })) { $null = Invoke-Docker rm -f $c2 }
      foreach ($v2 in @((Invoke-Docker volume ls -q --filter "name=${p}_").Output | Where-Object { $_ })) { $null = Invoke-Docker volume rm $v2 }
      foreach ($n2 in @((Invoke-Docker network ls -q --filter "name=${p}_").Output | Where-Object { $_ })) { $null = Invoke-Docker network rm $n2 }
    }
  }
  if ($dockerUp -and $netName) { $null = Invoke-Docker network rm $netName }
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
  foreach ($p in @("agt-$id", "agf-$id", "kuma-$id", "kuma2-$id", "kc-$id")) { $sib = Join-Path ([IO.Path]::GetTempPath()) $p; if (Test-Path -LiteralPath $sib) { Remove-Item -LiteralPath $sib -Recurse -Force -ErrorAction SilentlyContinue } }
}
Test-Condition 'safety: the default agent access file and connection folder of this PC were not created or touched by the test' ((Test-Path -LiteralPath $prodAgentFile) -eq $prodBefore.File -and (Test-Path -LiteralPath $prodAgentDir) -eq $prodBefore.Dir) ''

$failed = @($script:Results | Where-Object { $_.Status -eq 'FAIL' })
Write-Host ''
Write-Host ('{0} passed, {1} failed, {2} skipped' -f @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count, $failed.Count, @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count)
if ($failed.Count) { exit 1 }

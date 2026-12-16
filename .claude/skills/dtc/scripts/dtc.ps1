#requires -version 5.1
<#
.SYNOPSIS
  DTC agent client for Claude Code: talks to a local DTC Deployment Manager through its agent API (/api/agent/*).

.DESCRIPTION
  The only thing this script does is send HTTP requests to the manager on 127.0.0.1 with the agent token a person
  created on the manager's Claude Code page. It never runs Docker, never calls Cloudflare or authentik, never edits
  Compose, Traefik or DTC files, and cannot approve anything: approvals happen in the browser, on the manager's
  Claude Code page. Output is JSON on stdout; tokens never appear in it.

  Connection: the manager writes %LOCALAPPDATA%\TraefikProxy\agent\dtc-agent-<port>.json when a person creates a
  token (the token inside is DPAPI-encrypted for this Windows account). Use -ConnectionFile or the environment
  variable DTC_AGENT_CONNECTION to pick another file, -Manager http://127.0.0.1:<port> to pick one of several.

  Exit codes: 0 ok, 2 refused by the manager (4xx: read the error), 3 manager not reachable or not set up, 1 other error.

.EXAMPLE
  .\dtc.ps1 status
  .\dtc.ps1 resolve -Query "mealie"
  .\dtc.ps1 catalog-draft -App mealie
  .\dtc.ps1 plan -Draft 0123abcd4567ef89 -Access public -Auth authentik -Hostname recipes.example.com
  .\dtc.ps1 request-approval -Plan <planId> -Digest <digest>
  .\dtc.ps1 wait-approval -Request <requestId>
  .\dtc.ps1 apply -Request <requestId>
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)][string]$Command = 'help',
  [Parameter(Position = 1)][string]$Query,
  [string]$Manager,
  [string]$ConnectionFile,
  # import
  [string]$Url, [string]$ComposeFile, [string[]]$OverrideFile = @(), [string]$UnraidFile, [string]$SourceUrl, [string]$Name,
  # drafts and plans
  [string]$Draft, [string]$App, [string]$Service, [int]$Port = 0, [ValidateSet('http', 'https')][string]$Protocol = 'http',
  [ValidateSet('', 'local', 'lan', 'public')][string]$Access = '', [ValidateSet('', 'authentik', 'cloudflare-access', 'native', 'none')][string]$Auth = '',
  [string]$Hostname, [string]$Subdomain, [string]$Project, [string[]]$Acknowledge = @(), [string[]]$Setting = @(), [switch]$AnotherInstance, [string]$InstanceLabel,
  # integrations
  [string]$Container, [string]$RouteName, [switch]$Publish,
  # approvals, operations
  [string]$Plan, [string]$Digest, [string]$Request, [string]$Operation, [switch]$DeleteData,
  [ValidateRange(10, 3600)][int]$WaitSeconds = 900,
  [switch]$Full
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Security
$script:Entropy = [Text.Encoding]::UTF8.GetBytes('dtc-agent-access/client/v1')
$script:Conn = $null

function Write-Json($Object) { Write-Output (Hide-Secrets (ConvertTo-Json -InputObject $Object -Depth 30)) }

# Defense in depth: nothing token- or key-shaped leaves this script, even if a server bug put one in a response.
function Hide-Secrets([string]$Text) {
  $t = $Text -replace 'dtca_[A-Za-z0-9_-]{20,}', 'dtca_<redacted>'
  $t = $t -replace 'sk-ant-[A-Za-z0-9_-]{10,}', 'sk-ant-<redacted>'
  $t = $t -replace '(?i)(bearer\s+)[A-Za-z0-9._~+/=-]{16,}', '$1<redacted>'
  $t = $t -replace 'eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}', '<jwt-redacted>'
  return $t
}

function Stop-Client([int]$Code, [string]$Message, $Extra = $null) {
  $o = [ordered]@{ ok = $false; error = $Message }
  if ($Extra) { foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] } }
  Write-Json $o
  exit $Code
}

function Test-LoopbackManager([string]$U) { return ($U -match '^http://(127\.0\.0\.1|localhost):[0-9]{4,5}$') }

function Get-Connection {
  $file = $ConnectionFile
  if (-not $file -and $env:DTC_AGENT_CONNECTION) { $file = $env:DTC_AGENT_CONNECTION }
  if (-not $file) {
    $dir = Join-Path $env:LOCALAPPDATA 'TraefikProxy\agent'
    $all = @(if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Filter 'dtc-agent-*.json' -File })
    $cands = @(foreach ($f in $all) { try { $j = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json; [pscustomobject]@{ Path = $f.FullName; Manager = [string]$j.manager } } catch { } })
    if ($Manager) { $cands = @($cands | Where-Object { $_.Manager -eq $Manager.TrimEnd('/') }) }
    if (-not $cands.Count) { Stop-Client 3 'No DTC agent connection found. Ask the person to open the Deployment Manager, page "Claude Code", and create a token (see integrations\claude-code\README.md).' }
    if ($cands.Count -gt 1) { Stop-Client 3 "Several DTC managers have agent tokens: $(@($cands | ForEach-Object { $_.Manager }) -join ', '). Pass -Manager http://127.0.0.1:<port>." }
    $file = $cands[0].Path
  }
  if (-not (Test-Path -LiteralPath $file)) { Stop-Client 3 "The connection file $file does not exist." }
  try { $j = [IO.File]::ReadAllText($file) | ConvertFrom-Json } catch { Stop-Client 3 "The connection file $file cannot be read." }
  if ([string]$j.kind -ne 'dtc-agent-connection' -or [int]$j.schema -ne 1) { Stop-Client 3 "$file is not a DTC agent connection file." }
  $mgr = $(if ($Manager) { $Manager.TrimEnd('/') } else { [string]$j.manager })
  if (-not (Test-LoopbackManager $mgr)) { Stop-Client 3 "Refusing $mgr : the DTC agent client talks only to a manager on this PC (http://127.0.0.1:<port>)." }
  try { $token = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String([string]$j.token), $script:Entropy, [Security.Cryptography.DataProtectionScope]::CurrentUser)) }
  catch { Stop-Client 3 'The token in the connection file cannot be decrypted by this Windows account. Ask the person to create a new token on the Claude Code page.' }
  return [pscustomobject]@{ Manager = $mgr; Token = $token; File = $file; TokenId = [string]$j.tokenId; ExpiresAt = [string]$j.expiresAt; Scopes = @($j.scopes) }
}

# One request: no cookies, no Origin header, no proxy, the bearer token only. Returns { Status; Data; Text }.
function Invoke-Dtc([string]$Method, [string]$Path, $Body = $null, [int]$TimeoutSec = 300) {
  if (-not $script:Conn) { $script:Conn = Get-Connection }
  $req = [Net.HttpWebRequest]::Create($script:Conn.Manager + $Path)
  $req.Method = $Method
  $req.Proxy = $null
  $req.KeepAlive = $false
  $req.ServicePoint.Expect100Continue = $false
  $req.AllowAutoRedirect = $false
  $req.Timeout = $TimeoutSec * 1000
  $req.ReadWriteTimeout = $TimeoutSec * 1000
  $req.Accept = 'application/json'
  $req.Headers.Add('Authorization', "Bearer $($script:Conn.Token)")
  if ($Method -ne 'GET') {
    $req.ContentType = 'application/json; charset=utf-8'
    $bytes = [Text.Encoding]::UTF8.GetBytes($(if ($null -eq $Body) { '{}' } else { ConvertTo-Json -InputObject $Body -Depth 12 -Compress }))
    $req.ContentLength = $bytes.Length
    $s = $req.GetRequestStream(); try { $s.Write($bytes, 0, $bytes.Length) } finally { $s.Dispose() }
  }
  $resp = $null
  try { $resp = $req.GetResponse() }
  catch [Net.WebException] {
    $resp = $_.Exception.Response
    if (-not $resp) { Stop-Client 3 "The Deployment Manager at $($script:Conn.Manager) did not answer ($($_.Exception.Message)). Is it running? Start it from the DTC tray icon." }
  }
  try {
    $reader = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
    $text = $reader.ReadToEnd()
    $status = [int]$resp.StatusCode
  } finally { $resp.Close() }
  $data = $null; try { $data = $text | ConvertFrom-Json } catch { }
  return [pscustomobject]@{ Status = $status; Data = $data; Text = $text }
}

# Calls the manager and stops with exit code 2 on a refusal (the manager's error and code are printed).
function Invoke-DtcOk([string]$Method, [string]$Path, $Body = $null, [int]$TimeoutSec = 300) {
  $r = Invoke-Dtc $Method $Path $Body $TimeoutSec
  if ($r.Status -eq 404 -and $r.Data -and [string]$r.Data.error -match '^No such endpoint') { Stop-Client 3 'This Deployment Manager has no agent API (DTC older than the Claude Code integration). Upgrade the deployment first.' }
  if ($r.Status -ge 400) {
    $extra = [ordered]@{ status = $r.Status }
    if ($r.Data) { foreach ($p in $r.Data.PSObject.Properties) { if ($p.Name -ne 'error') { $extra[$p.Name] = $p.Value } } }
    Stop-Client $(if ($r.Status -ge 500) { 1 } else { 2 }) $(if ($r.Data -and $r.Data.error) { [string]$r.Data.error } else { "HTTP $($r.Status)" }) $extra
  }
  return $r.Data
}

function Get-Q([string]$Value) { return [Uri]::EscapeDataString($Value) }

function Need([string]$What, $Value) { if (-not $Value) { Stop-Client 1 "Missing $What." } }

# Plans are large (Compose text, diffs). Unless -Full, keep what a review needs: blockers, warnings, the server's
# summary and the approval handle.
function Get-PlanView($R) {
  if ($Full) { return $R }
  $o = [ordered]@{ canApply = [bool]$R.canApply; blockers = @($(if ($R.PSObject.Properties['blockers']) { $R.blockers })); warnings = @($(if ($R.PSObject.Properties['warnings']) { $R.warnings })) }
  if ($R.PSObject.Properties['findings']) { $o.findings = @($R.findings | ForEach-Object { [ordered]@{ id = $_.id; severity = $_.severity; message = $_.message } }) }
  if ($R.PSObject.Properties['acknowledgements']) { $o.acknowledgements = $R.acknowledgements }
  if ($R.PSObject.Properties['authentication'] -and $R.authentication) { $o.authenticationOptions = @($R.authentication.options | ForEach-Object { [ordered]@{ id = $_.id; available = $_.available; reason = $_.reason; requiresAck = $(if ($_.PSObject.Properties['requiresAck']) { $_.requiresAck } else { $false }) } }) }
  if ($R.PSObject.Properties['container'] -and $R.container) { $o.checks = @($R.container.checks | Where-Object { $_.state -ne 'ok' } | ForEach-Object { [ordered]@{ label = $_.label; state = $_.state; message = $_.message } }) }
  $o.agent = $R.agent
  return $o
}

function Get-DraftView($D) {
  if ($Full) { return $D }
  return [ordered]@{ draftId = $D.draftId; reused = $D.reused; kind = $D.kind; url = $D.url; id = $D.id; name = $D.name; description = $D.description; license = $D.license; maintainer = $D.maintainer
    source = $D.source; trust = $D.trust; deployable = $D.deployable; catalogMatch = $D.catalogMatch; web = $D.web
    services = @($D.services | ForEach-Object { [ordered]@{ name = $_.name; role = $_.role; image = $_.image; ports = $_.ports; volumes = @($_.volumes | ForEach-Object { $_.name }); settings = $_.settings; dependsOn = $_.dependsOn } })
    inputs = $D.inputs; privileges = $D.privileges; unresolved = $D.unresolved; unsupported = $D.unsupported; findings = $D.findings; compatibility = $D.compatibility
    manifestErrors = $D.manifestErrors; protection = $D.protection; authOptions = $D.authOptions; knownIssues = $D.knownIssues; architectures = $D.architectures }
}

switch ($Command) {
  'help' {
    Write-Output @'
DTC agent client (Claude Code). Commands:
  status                                   manager, deployment, token, Cloudflare/authentik readiness, capabilities
  resolve -Query <name|image|link>         classify and match the catalog, installed apps, containers, drafts (no download)
  catalog | apps | applications | containers | services | drafts
  claims -Hostname <host>                  who already serves a host name
  health                                   core infrastructure, optional subsystems and application states (stopped is normal)
  domain                                   the primary domain new hostnames use (-Subdomain app -> app.<primary domain>) and the default sign-in
  import -Url <link>                       LinuxServer.io / Docker Hub / GitHub / ghcr / quay / lscr / Unraid XML / awesome-selfhosted
  repositories                             external repository sources, their capabilities and the LinuxServer.io cache state
  linuxserver [-Query <text>]              search the cached LinuxServer.io index (no download, no install)
  linuxserver-preview -Query <name|link>   what importing a LinuxServer.io image would contain (warnings, settings)
  import -ComposeFile <f> [-OverrideFile <f>...] -SourceUrl <https project link> [-Name <n>]
  import -UnraidFile <f> [-SourceUrl <link>]
  catalog-draft -App <id>                  a curated catalog entry as a draft
  draft -Draft <id>  |  set-web -Draft <id> -Service <s> -Port <n> [-Protocol http|https]
  plan -Draft <id> | -App <id>  -Access local|lan|public [-Auth authentik|cloudflare-access|native|none] [-Hostname h]
       [-Project p] [-Acknowledge id,...] [-Setting id=value ...] [-AnotherInstance] [-InstanceLabel l] [-Full]
  plan-integration -Container <name> -Port <n> [-Protocol] -Subdomain <s> | -Hostname <h> [-Auth authentik|none|cloudflare-access] [-RouteName r] [-Publish]
                                           an existing route of the same application is updated (mode update), never duplicated
  plan-rollback -Operation <id> [-DeleteData]
  request-approval -Plan <planId> -Digest <digest>
  approval -Request <id>  |  wait-approval -Request <id> [-WaitSeconds 900]
  apply -Request <id>                      runs an approved plan once (needs the apply permission)
  verify -Operation <id>  |  operation -Operation <id>
  connection                               which manager and token this client uses (never the token itself)
'@
  }
  'connection' { $c = Get-Connection; Write-Json ([ordered]@{ manager = $c.Manager; file = $c.File; tokenId = $c.TokenId; scopes = $c.Scopes; expiresAt = $c.ExpiresAt }) }
  'status' { Write-Json (Invoke-DtcOk GET '/api/agent/status') }
  'catalog' {
    $d = Invoke-DtcOk GET '/api/agent/catalog'
    if ($Query) { $q = $Query.ToLowerInvariant(); $d.apps = @($d.apps | Where-Object { ([string]$_.id).ToLowerInvariant().Contains($q) -or ([string]$_.name).ToLowerInvariant().Contains($q) }) }
    Write-Json $d
  }
  'apps' { Write-Json (Invoke-DtcOk GET '/api/agent/apps') }
  'health' { Write-Json (Invoke-DtcOk GET '/api/agent/health') }
  'domain' { Write-Json (Invoke-DtcOk GET '/api/agent/domain') }
  'applications' { Write-Json (Invoke-DtcOk GET '/api/agent/applications') }
  'containers' { Write-Json (Invoke-DtcOk GET '/api/agent/containers') }
  'services' { Write-Json (Invoke-DtcOk GET '/api/agent/services') }
  'drafts' { Write-Json (Invoke-DtcOk GET '/api/agent/drafts') }
  'claims' { Need '-Hostname' $Hostname; Write-Json (Invoke-DtcOk GET "/api/agent/claims?hostname=$(Get-Q $Hostname)") }
  'resolve' { Need '-Query' $Query; Write-Json (Invoke-DtcOk GET "/api/agent/resolve?q=$(Get-Q $Query)") }
  'repositories' { Write-Json (Invoke-DtcOk GET '/api/agent/repositories') }
  'linuxserver' { Write-Json (Invoke-DtcOk GET "/api/agent/repositories/linuxserver?q=$(Get-Q ([string]$Query))") }
  'linuxserver-preview' { Need '-Query' $Query; Write-Json (Invoke-DtcOk GET "/api/agent/repositories/linuxserver/preview?name=$(Get-Q $Query)") }
  'import' {
    $b = [ordered]@{}
    if ($ComposeFile) {
      $texts = @([IO.File]::ReadAllText((Resolve-Path -LiteralPath $ComposeFile))) + @($OverrideFile | Where-Object { $_ } | ForEach-Object { [IO.File]::ReadAllText((Resolve-Path -LiteralPath $_)) })
      $b.texts = $texts; $b.format = 'compose'
      if ($SourceUrl) { $b.sourceUrl = $SourceUrl }; if ($Name) { $b.name = $Name }
    } elseif ($UnraidFile) {
      $b.texts = @([IO.File]::ReadAllText((Resolve-Path -LiteralPath $UnraidFile))); $b.format = 'unraid'
      if ($SourceUrl) { $b.sourceUrl = $SourceUrl }; if ($Name) { $b.name = $Name }
    } else { $u = $(if ($Url) { $Url } else { $Query }); Need '-Url' $u; $b.url = $u }
    Write-Json (Get-DraftView (Invoke-DtcOk POST '/api/agent/import' $b 180))
  }
  'catalog-draft' { $a = $(if ($App) { $App } else { $Query }); Need '-App' $a; Write-Json (Get-DraftView (Invoke-DtcOk POST '/api/agent/catalog-draft' @{ appId = $a })) }
  'draft' { $d = $(if ($Draft) { $Draft } else { $Query }); Need '-Draft' $d; Write-Json (Get-DraftView (Invoke-DtcOk GET "/api/agent/draft?id=$(Get-Q $d)")) }
  'set-web' { Need '-Draft' $Draft; Need '-Service' $Service; Need '-Port' $Port; Write-Json (Get-DraftView (Invoke-DtcOk POST '/api/agent/draft/web' @{ draftId = $Draft; webService = $Service; webPort = $Port; protocol = $Protocol })) }
  'plan' {
    if (-not $Draft -and -not $App) { Stop-Client 1 'Missing -Draft or -App.' }
    Need '-Access' $Access
    $b = [ordered]@{ access = $Access }
    if ($Draft) { $b.draftId = $Draft } else { $b.appId = $App }
    if ($Auth) { $b.auth = $Auth }; if ($Subdomain) { $b.subdomain = $Subdomain } elseif ($Hostname) { $b.hostname = $Hostname }; if ($Project) { $b.project = $Project }
    $acks = @($Acknowledge | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
    if ($acks.Count) { $b.acknowledge = $acks }
    if ($AnotherInstance) { $b.anotherInstance = $true }; if ($InstanceLabel) { $b.instanceLabel = $InstanceLabel }
    if ($Setting.Count) { $inp = [ordered]@{}; foreach ($kv in $Setting) { $i = $kv.IndexOf('='); if ($i -lt 1) { Stop-Client 1 "Settings are id=value ($kv)." }; $inp[$kv.Substring(0, $i)] = $kv.Substring($i + 1) }; $b.inputs = $inp }
    Write-Json (Get-PlanView (Invoke-DtcOk POST '/api/agent/plan' $b 300))
  }
  'plan-integration' {
    Need '-Container' $Container; Need '-Port' $Port; if (-not $Subdomain) { Need '-Hostname or -Subdomain' $Hostname }
    $b = [ordered]@{ container = $Container; port = $Port; protocol = $Protocol; publish = [bool]$Publish }
    if ($Subdomain) { $b.subdomain = $Subdomain } else { $b.hostname = $Hostname }
    if ($Auth) { $b.auth = $Auth }
    if ($RouteName) { $b.name = $RouteName }
    $r = Invoke-DtcOk POST '/api/agent/integration/plan' $b 300
    if ($Full) { Write-Json $r } else { Write-Json ([ordered]@{ canApply = $r.canApply; container = $r.container; route = $r.route; hostname = $r.hostname; backendUrl = $r.backendUrl; ownership = $r.ownership; warnings = $r.warnings; needsBackendAck = $r.needsBackendAck; mode = $r.mode; existingIntegration = $r.existingIntegration; diagnostics = $r.diagnostics; agent = $r.agent }) }
  }
  'plan-rollback' { Need '-Operation' $Operation; Write-Json (Invoke-DtcOk POST '/api/agent/rollback/plan' @{ operationId = $Operation; deleteData = [bool]$DeleteData }) }
  'request-approval' { Need '-Plan' $Plan; Need '-Digest' $Digest; Write-Json (Invoke-DtcOk POST '/api/agent/approval/request' @{ planId = $Plan; digest = $Digest }) }
  'approval' { $r = $(if ($Request) { $Request } else { $Query }); Need '-Request' $r; Write-Json (Invoke-DtcOk GET "/api/agent/approval?id=$(Get-Q $r)") }
  'wait-approval' {
    $r = $(if ($Request) { $Request } else { $Query }); Need '-Request' $r
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    do {
      $a = Invoke-DtcOk GET "/api/agent/approval?id=$(Get-Q $r)"
      if ([string]$a.state -ne 'pending') { break }
      Start-Sleep -Seconds 5
    } while ((Get-Date) -lt $deadline)
    Write-Json ([ordered]@{ requestId = $a.requestId; state = $a.state; code = $a.code; expiresAt = $a.expiresAt; decidedAt = $a.decidedAt; result = $a.result })
  }
  'apply' {
    $r = $(if ($Request) { $Request } else { $Query }); Need '-Request' $r
    $res = Invoke-DtcOk POST '/api/agent/apply' @{ requestId = $r } 1800
    if ($Full) { Write-Json $res }
    else {
      $o = [ordered]@{ ok = $res.ok }
      foreach ($k in @('operationId', 'url', 'localUrl', 'credentialsFile', 'instanceId', 'integrationId', 'route', 'state', 'done', 'kept', 'error')) { if ($res.PSObject.Properties[$k]) { $o[$k] = $res.$k } }
      if ($res.PSObject.Properties['journal'] -and $res.journal) { $o.stages = $res.journal.stages; $o.verification = $res.journal.verification; $o.journalState = $res.journal.state }
      if ($o.Contains('credentialsFile')) { $o.credentialsNote = 'Sign-in details are in this file, readable by the person''s Windows account. Tell the person where it is; do not open or print it.' }
      Write-Json $o
    }
  }
  'verify' { $o = $(if ($Operation) { $Operation } else { $Query }); Need '-Operation' $o; Write-Json (Invoke-DtcOk POST '/api/agent/verify' @{ operationId = $o } 300) }
  'operation' { $o = $(if ($Operation) { $Operation } else { $Query }); Need '-Operation' $o; Write-Json (Invoke-DtcOk GET "/api/agent/operation?id=$(Get-Q $o)") }
  default { Stop-Client 1 "Unknown command '$Command'. Run: dtc.ps1 help" }
}
exit 0

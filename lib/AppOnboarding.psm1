#requires -version 5.1
# Add application: one onboarding model over the existing engine (docs\onboarding.md). Three entry points converge on
# the same plan/apply pipeline in webui.ps1:
#   A. Discover existing application  -> an existing container or Compose project, integrated without recreating it
#                                        (lib\AppContract.psm1 ownership: DTC Integrated)
#   B. Install new application        -> the provisioning engine (catalog, link, Compose, Unraid) - unchanged
#   C. Connect existing service       -> a backend outside this Docker engine (Windows, WSL, a VM, another computer or
#                                        Docker host), routed through Traefik (lib\BackendResolver.psm1 decides the address)
# This module is pure (no Docker, no network): grouping, frontend ranking, names, the review sections and warnings.
Set-StrictMode -Version 2.0

$script:FrontendServiceHint = '^(web|app|frontend|front|ui|server|www|nginx|http|portal|site|dashboard)$'
$script:WorkerServiceHint = '(worker|cron|scheduler|queue|celery|job|beat|migrat|init|setup|backup|exporter)'
$script:RoleImages = [ordered]@{
  database = '(^|/)(postgres|postgresql|mariadb|mysql|mongo|mongodb-community-server|immich-app/postgres|tensorchord/pgvecto-rs|pgvector/pgvector|couchdb|influxdb|clickhouse)(:|@|$)'
  cache = '(^|/)(redis|valkey|keydb|memcached|dragonfly)(:|@|$)'
  broker = '(^|/)(nats|rabbitmq|mosquitto|eclipse-mosquitto|kafka)(:|@|$)'
  directory = '(^|/)(openldap|osixia/openldap|lldap)(:|@|$)'
}

function Get-ObProp($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] }; return $Default }
  $p = $Object.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value) { return $p.Value }
  return $Default
}

# Pure: what part a container plays in its application.
function Get-ContainerRole($Container) {
  $img = [string](Get-ObProp $Container 'image' '')
  foreach ($k in $script:RoleImages.Keys) { if ($img -match $script:RoleImages[$k]) { return $k } }
  if ([bool](Get-ObProp $Container 'infrastructure' $false)) { return 'infrastructure' }
  $svc = [string](Get-ObProp (Get-ObProp $Container 'compose' $null) 'service' '')
  $web = @(@(Get-ObProp $Container 'ports' @()) | Where-Object { [string]$_.guess -in 'http', 'https' })
  if ($svc -match $script:WorkerServiceHint -and -not $web.Count) { return 'worker' }
  if ($web.Count) { return 'web' }
  if (@(@(Get-ObProp $Container 'ports' @()) | Where-Object { [string]$_.guess -eq 'unknown' -and $_.proto -eq 'tcp' }).Count) { return 'web-candidate' }
  return 'worker'
}

# Pure: ranked web front-end candidates (container + port) of one application. Databases, caches, brokers, directory
# servers and infrastructure are never candidates; UDP ports and the Docker API never. Nothing is "validated" here.
function Get-FrontendCandidates([object[]]$Containers) {
  $list = @()
  foreach ($c in @($Containers)) {
    $role = Get-ContainerRole $c
    if ($role -in 'database', 'cache', 'broker', 'directory', 'infrastructure') { continue }
    $svc = [string](Get-ObProp (Get-ObProp $c 'compose' $null) 'service' '')
    $name = [string](Get-ObProp $c 'name' '')
    foreach ($p in @(Get-ObProp $c 'ports' @())) {
      if ([string]$p.guess -in 'blocked', 'not-http' -or [string]$p.proto -ne 'tcp') { continue }
      $score = [int]$p.score
      if ($svc -match $script:FrontendServiceHint -or $name -match '(^|[-_])(web|app|frontend|ui|server)$') { $score += 25 }
      if ($svc -match $script:WorkerServiceHint) { $score -= 40 }
      if ([string](Get-ObProp $c 'state' '') -eq 'running') { $score += 5 }
      if ([int](Get-ObProp $p 'hostPort' 0) -gt 0) { $score += 5 }
      $list += [ordered]@{ container = $name; service = $svc; port = [int]$p.port; protocol = $(if ([string]$p.guess -eq 'https') { 'https' } else { 'http' }); guess = [string]$p.guess; reason = [string]$p.reason; score = $score
        state = [string](Get-ObProp $c 'state' ''); onProxyNetwork = [bool](Get-ObProp $c 'onProxyNetwork' $false) }
    }
  }
  return @($list | Sort-Object @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.port } })
}

# Pure: route id from a friendly name (lowercase letters, digits, dashes; at most 40).
function ConvertTo-RouteName([string]$Text) {
  $n = ([string]$Text).ToLowerInvariant() -replace '[^a-z0-9-]', '-' -replace '-+', '-'
  $n = $n.Trim('-'); if ($n.Length -gt 40) { $n = $n.Substring(0, 40).Trim('-') }
  return $n
}

# Pure: every application on this Docker engine for the "Discover existing application" view, grouped (one Compose
# project = one application; a standalone container = one application), with its registration in DTC.
#   -Inventory  Get-ApplicationInventory output (applications[] registered, unmanaged[] not yet)
#   -Containers DockerDiscovery inventory; -Services service registry; -OwnContainers / -StackName this deployment
function Get-OnboardingDiscovery {
  param($Inventory, [object[]]$Containers = @(), [object[]]$Services = @(), [string[]]$OwnContainers = @(), [string]$StackName = '', [string]$ProxyNetwork = '', [scriptblock]$RecipeFor = $null)
  $own = @($OwnContainers)
  $keyOf = { param($c) $p = [string](Get-ObProp (Get-ObProp $c 'compose' $null) 'project' ''); if ($p) { "project:$p" } else { "container:$([string]$c.name)" } }
  $groups = [ordered]@{}
  foreach ($c in @($Containers)) {
    $p = [string](Get-ObProp (Get-ObProp $c 'compose' $null) 'project' '')
    if ($own -contains [string]$c.name -or ($StackName -and $p -eq $StackName) -or [bool](Get-ObProp $c 'infrastructure' $false)) { continue }
    $k = & $keyOf $c
    if (-not $groups.Contains($k)) { $groups[$k] = @() }
    $groups[$k] += $c
  }
  # Registration: which registered application claims a group (by project, else by container name).
  $registered = @(@(Get-ObProp $Inventory 'applications' @()))
  $regFor = {
    param([string]$Key, $Members)
    foreach ($a in $registered) {
      $proj = [string](Get-ObProp $a 'project' '')
      if ($proj -and $Key -eq "project:$proj") { return $a }
      $names = @(@(Get-ObProp $a 'containers' @()) | ForEach-Object { [string]$_.name })
      if (@($Members | Where-Object { $names -contains [string]$_.name }).Count) { return $a }
    }
    return $null
  }
  $out = @()
  foreach ($k in $groups.Keys) {
    $cs = @($groups[$k])
    $reg = & $regFor $k $cs
    $cands = @(Get-FrontendCandidates $cs)
    $names = @($cs | ForEach-Object { [string]$_.name })
    $routes = @($Services | Where-Object { [string]$_.target.type -eq 'docker' -and $names -contains [string]$_.target.host } | ForEach-Object {
        [ordered]@{ name = [string]$_.name; hostnames = @($_.hostnames); container = [string]$_.target.host; port = [int]$_.target.port; enabled = [bool]$_.enabled
          protection = $(if ($_.PSObject.Properties['auth']) { [string]$_.auth.provider } elseif ([bool]$_.cloudflare.publish -and [bool]$_.cloudflare.access) { 'cloudflare-access' } else { 'none' })
          publish = [bool]$_.cloudflare.publish; owner = $(if ($_.PSObject.Properties['owner']) { [string]$_.owner.kind } else { '' }) } })
    $labelRoutes = @($cs | ForEach-Object { $c = $_; @(Get-ObProp (Get-ObProp $c 'traefik' $null) 'routers' @()) | ForEach-Object { [ordered]@{ container = [string]$c.name; router = [string]$_.name; hosts = @($_.hosts) } } })
    $running = @($cs | Where-Object { [string]$_.state -eq 'running' }).Count
    $front = $(if ($cands.Count) { $cands[0] } else { $null })
    $recipe = $null
    if ($RecipeFor) { foreach ($c in $cs) { $r = & $RecipeFor ([string]$c.image); if ($r) { $recipe = [ordered]@{ id = $r.id; application = $r.application; kind = $r.kind; defaultCredential = $r.defaultCredential }; break } } }
    $first = $cs[0]
    $out += [ordered]@{
      key = $k; kind = $(if ($k -like 'project:*') { 'compose' } else { 'container' })
      name = $(if ($k -like 'project:*') { $k.Substring(8) } else { [string]$first.name }); project = [string](Get-ObProp (Get-ObProp $first 'compose' $null) 'project' '')
      workingDir = [string](Get-ObProp (Get-ObProp $first 'compose' $null) 'workingDir' '')
      state = $(if ($running -eq $cs.Count) { 'running' } elseif ($running) { 'partial' } else { 'stopped' })
      registration = $(if ($reg) { [ordered]@{ mode = [string]$reg.mode; instanceId = [string]$reg.instanceId; name = [string]$reg.name } } else { [ordered]@{ mode = 'none'; instanceId = ''; name = '' } })
      containers = @($cs | ForEach-Object {
          [ordered]@{ name = [string]$_.name; image = ([string]$_.image -replace '@sha256:[0-9a-f]{64}', ''); state = [string]$_.state; health = [string](Get-ObProp $_ 'health' ''); role = (Get-ContainerRole $_)
            service = [string](Get-ObProp (Get-ObProp $_ 'compose' $null) 'service' '')
            published = @(@(Get-ObProp $_ 'published' @()) | ForEach-Object { [ordered]@{ hostIp = $(if ([string]$_.hostIp) { [string]$_.hostIp } else { '0.0.0.0' }); hostPort = [int]$_.hostPort; port = [int]$_.port; proto = [string]$_.proto } })
            ports = @(@(Get-ObProp $_ 'ports' @()) | ForEach-Object { [ordered]@{ port = [int]$_.port; proto = [string]$_.proto; guess = [string]$_.guess; reason = [string]$_.reason } })
            networks = @(@(Get-ObProp $_ 'networks' @()) | ForEach-Object { [string]$_.name }); onProxyNetwork = [bool](Get-ObProp $_ 'onProxyNetwork' $false)
            storage = @(Get-ObProp $_ 'storage' @()) } })
      frontendCandidates = $cands; frontend = $front
      routes = $routes; labelRoutes = $labelRoutes
      protection = $(if (@($routes | Where-Object { $_.protection -eq 'authentik' }).Count) { 'authentik' } elseif (@($routes | Where-Object { $_.protection -eq 'cloudflare-access' }).Count) { 'cloudflare-access' } elseif ($routes.Count) { 'none' } else { 'no-route' })
      initialization = $recipe
      canAdopt = [bool]($front -and -not $reg -and $k -notlike "project:$StackName")
      reason = $(if ($reg) { "Already in DTC as $([string]$reg.mode)." } elseif (-not $front) { 'No web port was found (databases, caches and workers are not routed).' } else { '' })
    }
  }
  return @($out | Sort-Object @{ Expression = { $_.registration.mode -ne 'none' } }, @{ Expression = { $_.state -ne 'running' } }, @{ Expression = { $_.name } })
}

# Pure: where a connected service runs -> the resolver's location and the explanation shown in the form.
function Get-ServiceLocations {
  return @(
    [ordered]@{ id = 'windows'; label = 'This Windows PC'; resolver = 'this-computer'; example = '127.0.0.1:4173'; help = 'A program on this PC (a dev server, a media app). Traefik runs in Docker, so it reaches this PC as host.docker.internal, never 127.0.0.1 (inside Traefik that is Traefik itself). The program must accept connections from Docker Desktop: some dev servers listen on 127.0.0.1 only and need --host.' }
    [ordered]@{ id = 'wsl'; label = 'WSL (Linux on this PC)'; resolver = 'this-computer'; example = 'localhost:8000'; help = 'WSL 2 forwards ports it listens on to this PC, so Traefik reaches them as host.docker.internal. If forwarding is off (mirrored networking or a custom .wslconfig), use the WSL address instead and test it.' }
    [ordered]@{ id = 'vm'; label = 'A virtual machine'; resolver = 'lan'; example = '192.168.1.50:8080'; help = 'Use the VM''s address on your network (bridged adapter). A NAT-only VM is reachable only through a port forwarded to this PC (then choose This Windows PC).' }
    [ordered]@{ id = 'lan'; label = 'Another computer on the network'; resolver = 'lan'; example = '192.168.1.20:8096'; help = 'Its LAN address or DNS name. Nothing is changed on that computer, your router or a firewall.' }
    [ordered]@{ id = 'docker-host'; label = 'Another Docker host'; resolver = 'lan'; example = 'nas.lan:8080'; help = 'A container on another machine: use that machine''s address and the port it publishes.' }
    [ordered]@{ id = 'url'; label = 'A URL I know'; resolver = 'auto'; example = 'https://10.0.0.5:8443'; help = 'Paste the address; DTC works out where it runs and tests it from Traefik''s network.' })
}

# Pure: the sections of the onboarding review. Every input is already computed by the caller.
function New-OnboardingReview {
  param([string]$Source, [string]$Name, [string]$Hostname, [string]$RouteName, $Existing, [object[]]$Creates = @(), [object[]]$Modifies = @(), [object[]]$Untouched = @(),
    $Ownership, $Connectivity, [object[]]$Storage = @(), $Initialization, $Authentication, $Publication, [object[]]$Warnings = @(), [object[]]$Blockers = @(), [object[]]$Rollback = @())
  return [ordered]@{ source = $Source; name = $Name; hostname = $Hostname; route = $RouteName
    existing = $Existing; creates = @($Creates); modifies = @($Modifies); untouched = @($Untouched); ownership = $Ownership; connectivity = $Connectivity
    storage = @($Storage); initialization = $Initialization; authentication = $Authentication; publication = $Publication
    warnings = @($Warnings | Where-Object { $_ }); blockers = @($Blockers | Where-Object { $_ }); rollback = @($Rollback)
    mode = 'add'; existingIntegration = $null; reuses = @(); diagnostics = @(); network = $null; upToDate = $false }
}

# Pure: the completion summary's health words. Distinguishes availability (backend), initialization, routing and
# authentication problems; a stopped application is never healthy.
function Get-OnboardingHealth {
  param([string]$ContainerState = '', [string]$BackendResult = '', [string]$RouterStatus = '', [string]$AuthMode = '', [string]$Challenge = '', [string]$InitState = '', [bool]$WantsAuth = $false, [bool]$Published = $false, [string]$PublicResult = '')
  $problems = @()
  if ($ContainerState -and $ContainerState -notin 'running', 'host', 'external') { $problems += [ordered]@{ kind = 'backend'; title = 'Application stopped'; detail = "The container is $ContainerState. Start it with the tool that manages it." } }
  elseif ($BackendResult -and $BackendResult -notin 'ok', 'auth', 'http', 'https', 'warning', 'skipped') { $problems += [ordered]@{ kind = 'backend'; title = 'Backend unreachable'; detail = "Traefik cannot reach the application ($BackendResult)." } }
  if ($RouterStatus -and $RouterStatus -notin 'enabled', 'ok') { $problems += [ordered]@{ kind = 'routing'; title = 'Route not loaded'; detail = "Traefik reports the route as $RouterStatus." } }
  if ($WantsAuth -and ($AuthMode -notin 'authentik', 'layered', 'layered-unconfirmed' -or $Challenge -notin '', 'auth')) { $problems += [ordered]@{ kind = 'authentication'; title = 'Sign-in not confirmed'; detail = $(if ($AuthMode -notin 'authentik', 'layered', 'layered-unconfirmed') { 'The route is not protected by authentik.' } else { "An anonymous request was not sent to sign in ($Challenge)." }) } }
  if ($InitState -in 'default-credential', 'partial', 'failed', 'blocked', 'new') { $problems += [ordered]@{ kind = 'initialization'; title = 'Initialization incomplete'; detail = "First-run setup: $InitState." } }
  if ($Published -and $PublicResult -and $PublicResult -notin 'auth', 'ok') { $problems += [ordered]@{ kind = 'publication'; title = 'Public address not answering as expected'; detail = $PublicResult } }
  return [ordered]@{ healthy = (-not $problems.Count); problems = $problems }
}

Export-ModuleMember -Function Get-ObProp, Get-ContainerRole, Get-FrontendCandidates, ConvertTo-RouteName, Get-OnboardingDiscovery, Get-ServiceLocations, New-OnboardingReview, Get-OnboardingHealth

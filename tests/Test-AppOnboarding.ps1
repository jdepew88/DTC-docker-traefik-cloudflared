#requires -version 5.1
<#
.SYNOPSIS
  Add application (docs\onboarding.md) end to end on a disposable deployment: discovery, adoption without recreation,
  connected services outside Docker, the review, rollback, health, initialization before publication, and the page in
  headless Edge (screenshots).

.DESCRIPTION
  Everything runs on its own disposable proxy deployment (install.ps1 -Start: Traefik + socket proxy on free ports, its
  own networks) with the Cloudflare API mock; names start with tpx-onb-<id>. Production containers are only read (IDs
  and start times compared before and after). authentik is not installed here: the authentik choice is checked to fail
  closed (refused while Identity & Access is not ready) and its publication preview to contain no Cloudflare Access
  application; live authentik ForwardAuth is covered by tests\Test-IdentityLive.ps1.

  Fixtures: a standalone container (traefik/whoami, with a data volume) on a network of its own; a three-container
  Compose project (whoami web front end, PostgreSQL with a volume, an Alpine worker); a Windows HTTP server on
  127.0.0.1 (Python's http.server); an HTTPS backend with a self-signed certificate (Traefik's default certificate); and,
  with enough memory, Apache Guacamole 1.6.0 with PostgreSQL. Images are never pulled (missing -> SKIP).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-AppOnboarding.ps1 -ScreenshotDir .\onboarding-screens
#>
[CmdletBinding()]
param([string]$ScreenshotDir, [switch]$SkipGuacamole, [switch]$SkipBrowser, [string]$TunnelSubnet = '172.31.246.0/28')

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\TraefikProxy.psm1') -Force
Import-Module (Join-Path $repo 'lib\AppOnboarding.psm1') -Force
Import-Module (Join-Path $repo 'lib\AppInitialization.psm1') -Force
Import-Module (Join-Path $repo 'tests\WebUiTestHelpers.psm1') -Force
Import-Module (Join-Path $repo 'tests\TestResources.psm1') -Force
Import-Module (Join-Path $repo 'tests\EdgeCdp.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
function Short([string]$Text, [int]$Max = 500) { if (-not $Text) { return '' }; return $Text.Substring(0, [Math]::Min($Max, $Text.Length)) }
function Get-FreeGB { [math]::Round((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB, 2) }
function Invoke-Ps([string]$Script, [string[]]$Arguments) {
  $previous = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $previous }
  return [pscustomobject]@{ ExitCode = $code; Text = (@($out) -join "`n") }
}
function Get-Http([int]$Port, [string]$HostName, [string]$Path = '/', [int]$Seconds = 30, [int[]]$Want = @(200)) {
  $deadline = (Get-Date).AddSeconds($Seconds); $r = $null
  do { try { $r = Invoke-RawHttp -Port $Port -HostHeader $HostName -Path $Path -TimeoutMs 8000; if ($Want -contains $r.Status) { return $r } } catch { }; Start-Sleep -Seconds 2 } while ((Get-Date) -lt $deadline)
  return $r
}
function Get-Snapshot { $m = @{}; foreach ($l in (Invoke-Docker ps -a --format '{{.Names}}').Output) { if ($l -and -not $l.StartsWith('tpx-') -and -not $l.StartsWith('tpm-') -and $l -notmatch '-validate-|-probe-') { $m[$l] = ((Invoke-Docker inspect $l --format '{{.Id}} {{.State.StartedAt}} {{.State.Status}}').Output -join '').Trim() } }; return $m }
function Cid([string]$Name) { return ((Invoke-Docker inspect $Name --format '{{.Id}}').Output -join '').Trim() }
function Read-Shared([string]$Path) { try { $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite); try { return (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() } } catch { return '' } }
function Read-Marker { return (@((Invoke-Docker run --rm -v "$stack-solo-data:/data:ro" --network none $alpine cat /data/marker.txt).Output) -join '') }
function Nets([string]$Name) { return ((Invoke-Docker inspect $Name --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}').Output -join '').Trim() }

# ===== Offline: pure helpers ==========================================================================================
$c1 = [ordered]@{ name = 'shop-web-1'; image = 'ghcr.io/acme/shop:1'; state = 'running'; compose = [ordered]@{ project = 'shop'; service = 'web' }; ports = @([ordered]@{ port = 3000; proto = 'tcp'; guess = 'unknown'; score = 10; reason = '' }, [ordered]@{ port = 9229; proto = 'tcp'; guess = 'unknown'; score = 10; reason = '' }); published = @(); networks = @(); storage = @() }
$c2 = [ordered]@{ name = 'shop-db-1'; image = 'postgres:16'; state = 'running'; compose = [ordered]@{ project = 'shop'; service = 'db' }; ports = @([ordered]@{ port = 5432; proto = 'tcp'; guess = 'not-http'; score = -50; reason = '' }); published = @(); networks = @(); storage = @() }
$c3 = [ordered]@{ name = 'shop-worker-1'; image = 'ghcr.io/acme/shop:1'; state = 'running'; compose = [ordered]@{ project = 'shop'; service = 'worker' }; ports = @([ordered]@{ port = 3000; proto = 'tcp'; guess = 'unknown'; score = 10; reason = '' }); published = @(); networks = @(); storage = @() }
$c4 = [ordered]@{ name = 'shop-cache-1'; image = 'redis:7'; state = 'running'; compose = [ordered]@{ project = 'shop'; service = 'cache' }; ports = @([ordered]@{ port = 6379; proto = 'tcp'; guess = 'unknown'; score = 10; reason = '' }); published = @(); networks = @(); storage = @() }
$cands = @(Get-FrontendCandidates @($c2, $c3, $c4, $c1))
Test-Condition 'frontend: the web service ranks first; databases and caches are never candidates; a worker ranks below' ($cands[0].container -eq 'shop-web-1' -and -not @($cands | Where-Object { $_.container -in 'shop-db-1', 'shop-cache-1' }).Count -and @($cands | Where-Object { $_.container -eq 'shop-worker-1' })[0].score -lt $cands[0].score) (($cands | ForEach-Object { "$($_.container):$($_.port)=$($_.score)" }) -join ', ')
Test-Condition 'roles: database, cache, worker and web are told apart' ((Get-ContainerRole $c2) -eq 'database' -and (Get-ContainerRole $c4) -eq 'cache' -and (Get-ContainerRole $c1) -eq 'web-candidate') "$(Get-ContainerRole $c2) $(Get-ContainerRole $c4) $(Get-ContainerRole $c1)"
$g = @(Get-OnboardingDiscovery -Inventory @{ applications = @() } -Containers @($c1, $c2, $c3, $c4) -Services @())
Test-Condition 'grouping: a web front end with its database, cache and worker is one application' ($g.Count -eq 1 -and @($g[0].containers).Count -eq 4 -and $g[0].kind -eq 'compose' -and $g[0].frontend.container -eq 'shop-web-1') "$($g.Count)"
$h1 = Get-OnboardingHealth -ContainerState 'exited' -BackendResult 'ok' -RouterStatus 'enabled'
$h2 = Get-OnboardingHealth -ContainerState 'running' -BackendResult 'failed' -RouterStatus 'enabled'
$h3 = Get-OnboardingHealth -ContainerState 'running' -BackendResult 'ok' -RouterStatus 'enabled' -WantsAuth $true -AuthMode 'authentik' -Challenge 'open'
$h4 = Get-OnboardingHealth -ContainerState 'running' -BackendResult 'ok' -RouterStatus 'missing' -InitState 'default-credential'
Test-Condition 'health: a stopped application is never healthy; unreachable backend, sign-in, routing and initialization problems are named separately' (
  -not $h1.healthy -and $h1.problems[0].kind -eq 'backend' -and $h1.problems[0].title -match 'stopped' -and $h2.problems[0].title -match 'unreachable' -and $h3.problems[0].kind -eq 'authentication' -and
  @($h4.problems | ForEach-Object { $_.kind }) -join ',' -eq 'routing,initialization' -and (Get-OnboardingHealth -ContainerState 'running' -BackendResult 'ok' -RouterStatus 'enabled').healthy) ''
Test-Condition 'route names: friendly names become ids' ((ConvertTo-RouteName 'Recipe Workshop!') -eq 'recipe-workshop' -and (ConvertTo-RouteName '  Vite  Preview ') -eq 'vite-preview') ''

# ===== Live ===========================================================================================================
if (-not (Get-DockerStatus).EngineRunning) { Add-Result 'SKIP' 'live onboarding' 'Docker engine not running'; exit 0 }
$free = Get-FreeGB
if ($free -lt 1.5) { Add-Result 'SKIP' 'live onboarding' "only $free GB of memory free (1.5 GB needed); nothing was started"; exit 0 }
$whoami = 'traefik/whoami:v1.12.0@sha256:c4717a8d1f0134a7444e24f881160e033991f23027c6c5a9a3f8fd22e70d1d44'
$pgImg = 'postgres:16.16-alpine@sha256:1d5b02d3a9941fbd52437db4107f8c52d6297dac553ca1e5c299ebb3756b4857'
$guacImg = 'guacamole/guacamole:1.6.0@sha256:f344085e618bb05e22b964b0208dbd06d3468275bac70206f93805245e067b40'
$alpine = 'alpine:3.20'
$missing = @($whoami, $pgImg, $alpine | Where-Object { (Invoke-Docker image inspect $_).ExitCode -ne 0 })
if ($missing.Count) { Add-Result 'SKIP' 'live onboarding' "images not present (never pulled): $($missing -join ', ')"; exit 0 }
$python = (Get-Command python -ErrorAction SilentlyContinue)
Invoke-TestOrphanSweep | Out-Null
$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$stack = "tpx-onb-$id"; $network = "$stack-proxy"
Register-TestRun -Prefix $stack -Suite 'Test-AppOnboarding'
$work = Join-Path ([IO.Path]::GetTempPath()) $stack
$installPath = Join-Path $work 'instance'
New-Item -ItemType Directory -Force -Path $work | Out-Null
if (-not $ScreenshotDir) { $ScreenshotDir = Join-Path $work 'screens' }
New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null; $ScreenshotDir = (Resolve-Path $ScreenshotDir).Path
$o = $TunnelSubnet.Split('/')[0].Split('.')
$envFile = Join-Path $work 'instance.env'
$httpPort = Get-FreeTcpPort
@("STACK_NAME=$stack", "TRAEFIK_HTTP_PORT=$httpPort", "TRAEFIK_DASHBOARD_PORT=$(Get-FreeTcpPort)", "PROXY_NETWORK=$network", "TUNNEL_SUBNET=$TunnelSubnet",
  "TUNNEL_IP_RANGE=$($o[0]).$($o[1]).$($o[2]).$($o[3])/29", "CLOUDFLARED_IP=$($o[0]).$($o[1]).$($o[2]).$([int]$o[3] + 10)", 'TRAEFIK_LOG_LEVEL=INFO') | Set-Content -LiteralPath $envFile -Encoding ASCII
$prodBefore = Get-Snapshot
$ui = $null; $mock = $null; $pyProc = $null; $cdp = $null
$zone = 'example.test'
try {
  $install = Invoke-Ps (Join-Path $repo 'install.ps1') @('-InstallPath', $installPath, '-EnvFile', $envFile, '-Start')
  Test-Condition 'deployment: disposable proxy deployment installed and started' ($install.ExitCode -eq 0) (($install.Text -split "`n" | Select-Object -Last 8) -join ' | ')
  if ($install.ExitCode -ne 0) { throw 'Install failed.' }
  $token = 'mockTok_' + [Guid]::NewGuid().ToString('N')
  $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token $token
  $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $installPath -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base
  $null = Connect-WebUi $ui
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $token }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/domains' @{ zoneIds = @('zone00000000000000000000000000001') }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/select' @{ accountId = 'acc0000000000000000000000000001'; tunnelId = '11111111-2222-3333-4444-555555555555' }

  # --- Fixtures ---------------------------------------------------------------------------------------------------
  $other = "$stack-other"; $null = Invoke-Docker network create $other
  $solo = "$stack-solo"
  $null = Invoke-Docker run -d --name $solo --network $other -v "$stack-solo-data:/data" --label 'org.example.purpose=onboarding-test' --memory 32m $whoami
  $null = Invoke-Docker run --rm -v "$stack-solo-data:/data" --network none $alpine sh -c 'echo keep-me > /data/marker.txt'
  $proj = "$stack-shop"; $projDir = Join-Path $work 'shop'; New-Item -ItemType Directory -Force -Path $projDir | Out-Null
  @"
name: $proj
services:
  web:
    image: $whoami
    networks: [default, proxy]
    mem_limit: 32m
  db:
    image: $pgImg
    environment: { POSTGRES_PASSWORD: onboarding-test-only }
    volumes: [ 'dbdata:/var/lib/postgresql/data' ]
    mem_limit: 256m
  worker:
    image: $alpine
    command: ['sleep', '3600']
    mem_limit: 16m
volumes:
  dbdata: {}
networks:
  proxy: { external: true, name: $network }
"@ | Set-Content -LiteralPath (Join-Path $projDir 'compose.yaml') -Encoding ASCII
  $up = Invoke-Docker compose --project-directory $projDir -f (Join-Path $projDir 'compose.yaml') up -d
  Test-Condition 'fixtures: a standalone container and a three-service Compose project are running (created outside DTC)' ($up.ExitCode -eq 0 -and (Invoke-Docker inspect $solo --format '{{.State.Running}}').Output -contains 'true') (Short (@($up.Output) -join ' '))
  $webC = "$proj-web-1"; $dbC = "$proj-db-1"
  $soloId = Cid $solo; $webId = Cid $webC; $dbId = Cid $dbC
  $hostPort = Get-FreeTcpPort; $deadPort = Get-FreeTcpPort
  if ($python) {
    $site = Join-Path $work 'site'; New-Item -ItemType Directory -Force -Path (Join-Path $site 'sub') | Out-Null
    'onb-host-ok' | Set-Content -LiteralPath (Join-Path $site 'index.html') -Encoding ASCII
    'onb-sub-ok' | Set-Content -LiteralPath (Join-Path $site 'sub\index.html') -Encoding ASCII
    $pyProc = Start-Process $python.Source -PassThru -WindowStyle Hidden -WorkingDirectory $site -ArgumentList @('-m', 'http.server', $hostPort, '--bind', '127.0.0.1')
    $null = Wait-TcpPort $hostPort 20
  }
  $tlsPort = Get-FreeTcpPort
  $null = Invoke-Docker run -d --name "$stack-tls" -p "127.0.0.1:${tlsPort}:8443" --memory 64m traefik:v3.7.15 '--entrypoints.websecure.address=:8443' '--entrypoints.websecure.http.tls=true'

  # --- Overview and discovery -----------------------------------------------------------------------------------------
  $ov = (Invoke-WebUi $ui GET '/api/onboarding').Data
  Test-Condition 'onboarding: three entry points (discover, install, connect); domains from Cloudflare; Cloudflare ready, authentik not ready here' (
    (@($ov.sources | ForEach-Object { $_.id }) -join ',') -eq 'discover,install,connect' -and @($ov.domains) -contains $zone -and $ov.cloudflare.ready -and -not $ov.identity.ready -and @($ov.recipes).Count -ge 5 -and @($ov.locations).Count -eq 6) ($ov | ConvertTo-Json -Depth 3 -Compress | Short)
  $disc = Invoke-WebUi $ui GET '/api/onboarding/discover'
  $apps = @($disc.Data.applications)
  $shop = @($apps | Where-Object { $_.project -eq $proj })[0]; $soloApp = @($apps | Where-Object { $_.key -eq "container:$solo" })[0]
  Test-Condition 'discovery: the Compose project is ONE application (web, database, worker) with the web front end selected; databases are never offered as front end' (
    $shop -and @($shop.containers).Count -eq 3 -and $shop.frontend.container -eq $webC -and $shop.frontend.port -eq 80 -and -not @($shop.frontendCandidates | Where-Object { $_.container -eq $dbC }).Count -and
    @($shop.containers | Where-Object { $_.name -eq $dbC })[0].role -eq 'database') ($shop | ConvertTo-Json -Depth 4 -Compress | Short)
  Test-Condition 'discovery: names, images, state, ports, networks, Compose membership, storage, registration and authority are reported' (
    $shop.kind -eq 'compose' -and $shop.state -eq 'running' -and $shop.registration.mode -eq 'none' -and $shop.authority.id -eq 'compose' -and
    @($shop.containers | Where-Object { $_.name -eq $webC })[0].networks -contains $network -and @(@($shop.containers | Where-Object { $_.name -eq $dbC })[0].storage | Where-Object { $_.type -eq 'volume' -and $_.destination -eq '/var/lib/postgresql/data' }).Count -and
    $soloApp -and $soloApp.kind -eq 'container' -and $soloApp.authority.id -eq 'docker-cli' -and @($soloApp.containers[0].storage | Where-Object { $_.name -eq "$stack-solo-data" }).Count) ($soloApp | ConvertTo-Json -Depth 4 -Compress | Short)
  Test-Condition 'discovery: this deployment''s own containers are not offered' (-not @($apps | Where-Object { $_.name -like "$stack-traefik*" -or @($_.containers | Where-Object { $_.name -match "^$stack-(traefik|socket)" }).Count }).Count) ''
  $pr = Invoke-WebUi $ui POST '/api/onboarding/probe' @{ container = $webC; port = 80 }
  Test-Condition 'probe: the web port answers HTTP from a network Traefik can reach (safe GET from a short-lived probe container)' ($pr.Status -eq 200 -and $pr.Data.result -eq 'http') $pr.Body

  # --- Adoption of the standalone container ---------------------------------------------------------------------------
  $soloHost = "solo-$id.$zone"
  $bad = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Solo'; container = $solo; port = 8081; hostname = $soloHost; auth = 'none'; exposure = 'local' }
  Test-Condition 'incorrect port: a port the container does not expose is refused' ($bad.Status -eq 400 -and $bad.Body -match 'does not expose') $bad.Body
  $p0 = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Solo'; container = $solo; port = 80; hostname = $soloHost; auth = 'none'; exposure = 'local' }
  Test-Condition 'network: a container on no shared network is not applied silently (blocker until the attachment is approved)' ($p0.Status -eq 200 -and -not $p0.Data.canApply -and (@($p0.Data.blockers) -join ' ') -match 'Approve attaching') (Short $p0.Body)
  $pa = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Solo'; container = $solo; port = 80; hostname = $soloHost; auth = 'none'; exposure = 'local'; attachNetwork = $true }
  $rv = $pa.Data
  Test-Condition 'review: existing infrastructure, creates, modifies (network attachment), untouched (same container IDs, data), ownership, storage, initialization, sign-in, publication and rollback are all present' (
    $pa.Status -eq 200 -and $rv.canApply -and $rv.existing.containers[0].id -and @($rv.creates | Where-Object { $_.kind -eq 'traefik-route' }).Count -and @($rv.modifies | Where-Object { $_.kind -eq 'docker-network' }).Count -and
    (@($rv.untouched) -join ' ') -match 'same container IDs' -and $rv.ownership.mode -eq 'integrated' -and @($rv.storage | Where-Object { $_.name -eq "$stack-solo-data" }).Count -and $rv.initialization.state -eq 'none' -and
    $rv.authentication.provider -eq 'none' -and $rv.publication.exposure -eq 'local' -and @($rv.rollback).Count -ge 1) (Short $pa.Body 900)
  $ap = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $rv.planId; confirm = $true }
  Test-Condition 'adoption: applied (network attached, route, registry); completion reports the URL, healthy backend and route' ($ap.Status -eq 200 -and $ap.Data.ok -and $ap.Data.status.url -eq "http://$soloHost/" -and $ap.Data.status.health.healthy) (Short $ap.Body 900)
  $rr = Get-Http $httpPort $soloHost '/'
  Test-Condition 'adoption: the application answers through Traefik at its hostname' ($rr -and $rr.Status -eq 200 -and $rr.Body -match "Hostname:") "$(if ($rr) { $rr.Status })"
  $marker = Read-Marker
  Test-Condition 'adoption without recreation: same container ID, still running, volume data intact, on the shared network now' ((Cid $solo) -eq $soloId -and $marker -match 'keep-me' -and (Nets $solo) -match [regex]::Escape($network)) (Nets $solo)
  $reg = [IO.File]::ReadAllText((Join-Path $installPath 'config\applications.json')) | ConvertFrom-Json
  $inst = @($reg.instances | Where-Object { $_.target.container -eq $solo })[0]
  Test-Condition 'ownership: recorded as DTC Integrated owning only the route; the network attachment it made is recorded' ($inst -and $inst.mode -eq 'integrated' -and @($inst.integrations).Count -eq 1 -and $inst.networkAttachedByDtc -eq $network) ($reg | ConvertTo-Json -Depth 6 -Compress | Short)
  $dup = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Solo again'; container = $solo; port = 80; hostname = "solo2-$id.$zone"; auth = 'none'; exposure = 'local' }
  Test-Condition 'duplicates: the same application cannot be registered twice' ($dup.Status -eq 200 -and -not $dup.Data.canApply -and (@($dup.Data.blockers) -join ' ') -match 'already') (Short $dup.Body)
  $conf = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Shop'; container = $webC; port = 80; hostname = $soloHost; auth = 'none'; exposure = 'local' }
  Test-Condition 'conflicting hostname: a hostname another route owns is refused' ($conf.Status -eq 200 -and -not $conf.Data.canApply -and (@($conf.Data.blockers) -join ' ') -match 'already routed|already exists|routed by') (Short $conf.Body)

  # --- Sign-in and publication rules (fail closed; no redundant Cloudflare Access) -------------------------------------
  $shopHost = "shop-$id.$zone"
  $ak = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Shop'; container = $webC; port = 80; hostname = $shopHost; auth = 'authentik'; exposure = 'public' }
  $acts = @($ak.Data.publication.actions)
  Test-Condition 'authentik not ready: refused (fail closed), and the publication preview adds DNS + tunnel route but NO Cloudflare Access application' (
    $ak.Status -eq 200 -and -not $ak.Data.canApply -and (@($ak.Data.blockers) -join ' ') -match 'Identity & Access' -and @($acts | Where-Object { $_.step -eq 'dns' -and $_.kind -eq 'create' }).Count -and
    @($acts | Where-Object { $_.step -eq 'tunnel' -and $_.kind -eq 'create' }).Count -and -not @($acts | Where-Object { $_.step -eq 'access' -and $_.kind -in 'create', 'update' }).Count) (($acts | ForEach-Object { "$($_.step):$($_.kind)" }) -join ', ')
  $np = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Shop'; container = $webC; port = 80; hostname = $shopHost; auth = 'none'; exposure = 'public' }
  Test-Condition 'public without a sign-in needs an explicit acknowledgement' (-not $np.Data.canApply -and (@($np.Data.blockers) -join ' ') -match 'public-without-signin') (Short $np.Body)
  $pp = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Shop'; container = $webC; port = 80; hostname = $shopHost; auth = 'none'; exposure = 'public'; acknowledge = @('public-without-signin') }
  Test-Condition 'publication preview: DNS record and tunnel route through the existing tunnel; storage of the database is listed and kept' ($pp.Data.canApply -and @($pp.Data.publication.actions | Where-Object { $_.step -eq 'dns' }).Count -and @($pp.Data.storage | Where-Object { $_.destination -eq '/var/lib/postgresql/data' }).Count) (Short $pp.Body)
  # Rollback: the Cloudflare token is replaced by a read-only one after the review, so the publication step fails.
  $ro = 'mockReadOnly_' + [Guid]::NewGuid().ToString('N')
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $ro; confirmReplace = $true }
  $fa = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $pp.Data.planId; confirm = $true }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $token; confirmReplace = $true }
  $svcs = [IO.File]::ReadAllText((Join-Path $installPath 'config\services.json'))
  $reg2 = [IO.File]::ReadAllText((Join-Path $installPath 'config\applications.json'))
  Test-Condition 'failed onboarding: the publication failed and everything this operation created was removed (route, file, registry); the containers were not touched' (
    $fa.Status -eq 200 -and -not $fa.Data.ok -and $fa.Data.journal.state -eq 'rolled-back' -and $svcs -notmatch [regex]::Escape($shopHost) -and -not (Test-Path (Join-Path $installPath 'traefik\dynamic\svc-shop.yml')) -and
    $reg2 -notmatch [regex]::Escape($webC) -and (Cid $webC) -eq $webId -and (Cid $dbC) -eq $dbId) (Short $fa.Body 900)
  $lp = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Shop'; container = $webC; port = 80; hostname = $shopHost; auth = 'none'; exposure = 'local' }
  $la = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $lp.Data.planId; confirm = $true }
  $sr = Get-Http $httpPort $shopHost '/'
  Test-Condition 'Compose application adopted locally: route works, the database and worker kept running untouched (same IDs)' ($la.Data.ok -and $sr -and $sr.Status -eq 200 -and (Cid $dbC) -eq $dbId -and (Cid $webC) -eq $webId) (Short $la.Body)

  # --- Connect existing services (outside Docker) ------------------------------------------------------------------------
  if (-not $python) { Add-Result 'SKIP' 'connect: Windows host service' 'python not found (used as the Windows HTTP server)' }
  else {
    $res = Invoke-WebUi $ui POST '/api/services/backend' @{ location = 'this-computer'; address = "127.0.0.1:$hostPort"; protocol = 'http'; test = $true }
    $rec = $res.Data.resolution.recommended
    Test-Condition 'connect: 127.0.0.1 on Windows becomes host.docker.internal (never 127.0.0.1 inside Traefik) and answers from Traefik''s own network' ($res.Status -eq 200 -and $rec.host -eq 'host.docker.internal' -and $rec.port -eq $hostPort -and $res.Data.verification.state -in 'ok', 'warning') "$($rec.host):$($rec.port) $($res.Data.verification.state) $($res.Data.verification.message)"
    $devHost = "vite-$id.$zone"
    $cp = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'connect'; location = 'windows'; name = 'Vite preview'; target = @{ type = 'host'; host = 'host.docker.internal'; port = $hostPort; protocol = 'http' }; hostname = $devHost; auth = 'none'; exposure = 'local' }
    Test-Condition 'connect: the review names the location, says nothing on that computer, firewall or router changes, and tested the backend from Traefik' ($cp.Data.canApply -and $cp.Data.existing.kind -eq 'service' -and (@($cp.Data.untouched) -join ' ') -match 'Windows Firewall' -and $cp.Data.connectivity.test.state -in 'ok', 'warning') (Short $cp.Body)
    $ca = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $cp.Data.planId; confirm = $true }
    $hr = Get-Http $httpPort $devHost '/'
    Test-Condition 'connect: a Windows service is routed by hostname through Traefik' ($ca.Data.ok -and $hr -and $hr.Status -eq 200 -and $hr.Body -match 'onb-host-ok') (Short $ca.Body)
    $bp = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'connect'; location = 'url'; name = 'Sub app'; target = @{ type = 'host'; host = 'host.docker.internal'; port = $hostPort; protocol = 'http' }; backendPath = '/sub'; hostname = "sub-$id.$zone"; auth = 'none'; exposure = 'local' }
    $ba = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $bp.Data.planId; confirm = $true }
    $br = Get-Http $httpPort "sub-$id.$zone" '/'
    Test-Condition 'manual HTTP backend with a base path: https://host/ goes to the backend /sub/' ($ba.Data.ok -and $br -and $br.Body -match 'onb-sub-ok') "$(Short $ba.Body 300) | $(if ($br) { "$($br.Status) $(Short $br.Body 80)" })"
    $apl = (Invoke-WebUi $ui GET '/api/applications').Data
    $svcApp = @($apl.applications | Where-Object { $_.name -eq 'Vite preview' })[0]
    Test-Condition 'connect: listed as DTC Integrated with its address (no container), found' ($svcApp -and $svcApp.mode -eq 'integrated' -and $svcApp.kind -eq 'service' -and $svcApp.found -and $svcApp.endpoint.port -eq $hostPort) ($svcApp | ConvertTo-Json -Depth 4 -Compress | Short)
    $dr = Invoke-WebUi $ui POST '/api/applications/drift' @{ instanceId = $svcApp.instanceId }
    Test-Condition 'connect: drift of a connected service checks its route and backend (in sync while it runs)' ($dr.Status -eq 200 -and $dr.Data.summary.state -eq 'in-sync') (Short $dr.Body)
    Stop-Process -Id $pyProc.Id -Force -ErrorAction SilentlyContinue; Start-Sleep -Seconds 1
    $st = (Invoke-WebUi $ui GET "/api/onboarding/status?route=vite-preview").Data
    $dr2 = (Invoke-WebUi $ui POST '/api/applications/drift' @{ instanceId = $svcApp.instanceId }).Data
    Test-Condition 'connect: when the Windows service stops, the status says the backend is unreachable (not healthy) and drift reports it' (-not $st.health.healthy -and @($st.health.problems | Where-Object { $_.kind -eq 'backend' }).Count -and @($dr2.findings | Where-Object { $_.id -eq 'backend-unreachable' }).Count) ($st.health | ConvertTo-Json -Depth 4 -Compress)
  }
  $un = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'connect'; location = 'windows'; name = 'Nothing here'; target = @{ type = 'host'; host = 'host.docker.internal'; port = $deadPort; protocol = 'http' }; hostname = "dead-$id.$zone"; auth = 'none'; exposure = 'local' }
  $ua = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $un.Data.planId; confirm = $true }
  Test-Condition 'unreachable backend: the review says so and needs an acknowledgement; applying without it keeps nothing' ($un.Data.needsBackendAck -and $un.Data.connectivity.test.state -eq 'failed' -and -not $ua.Data.ok -and ([IO.File]::ReadAllText((Join-Path $installPath 'config\services.json'))) -notmatch "dead-$id") "$($un.Data.connectivity.test.message) | $(Short $ua.Body 300)"
  $tl = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'connect'; location = 'windows'; name = 'Device UI'; target = @{ type = 'host'; host = 'host.docker.internal'; port = $tlsPort; protocol = 'https' }; hostname = "dev-$id.$zone"; auth = 'none'; exposure = 'local' }
  $tl2 = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'connect'; location = 'windows'; name = 'Device UI'; target = @{ type = 'host'; host = 'host.docker.internal'; port = $tlsPort; protocol = 'https'; tlsSkipVerify = $true }; hostname = "dev-$id.$zone"; auth = 'none'; exposure = 'local' }
  Test-Condition 'HTTPS backend: the certificate is verified (a self-signed one fails the test); turning verification off is explicit and shown as a warning' (
    $tl.Data.connectivity.test.state -eq 'failed' -and (@($tl.Data.warnings) -join ' ') -match 'certificate is verified' -and $tl2.Data.connectivity.test.state -ne 'failed' -and (@($tl2.Data.warnings) -join ' ') -match 'verification .* is OFF') "$($tl.Data.connectivity.test.message) | $($tl2.Data.connectivity.test.state) $($tl2.Data.connectivity.test.message)"

  # --- Stopped application and removal --------------------------------------------------------------------------------
  $null = Invoke-Docker stop -t 2 $solo
  $ss = (Invoke-WebUi $ui GET '/api/onboarding/status?route=solo').Data
  Test-Condition 'stopped application: reported as stopped (availability), never healthy' (-not $ss.health.healthy -and $ss.container.state -eq 'exited' -and @($ss.health.problems | Where-Object { $_.kind -eq 'backend' -and $_.title -match 'stopped' }).Count) ($ss | ConvertTo-Json -Depth 4 -Compress | Short)
  $null = Invoke-Docker start $solo
  $rp = Invoke-WebUi $ui POST '/api/integrations/remove/plan' @{ instanceId = $inst.instanceId }
  $rm = Invoke-WebUi $ui POST '/api/integrations/remove' @{ instanceId = $inst.instanceId; key = $rp.Data.key; confirm = $true }
  Test-Condition 'removal: only the route DTC created and the network attachment it made are removed; the container keeps running with the same ID and data' (
    $rm.Data.ok -and (Cid $solo) -eq $soloId -and (Nets $solo) -notmatch [regex]::Escape($network) -and (Read-Marker) -match 'keep-me' -and -not (Test-Path (Join-Path $installPath 'traefik\dynamic\svc-solo.yml'))) (Short $rm.Body)

  # --- Guacamole: initialization privately, before publication ----------------------------------------------------------
  $guacOk = -not $SkipGuacamole -and (Invoke-Docker image inspect $guacImg).ExitCode -eq 0 -and (Get-FreeGB) -ge 1.2
  if (-not $guacOk) { Add-Result 'SKIP' 'Guacamole: initialization before publication' 'skipped, image missing or not enough memory' }
  else {
    $gp = "$stack-guac"; $gnet = "$gp-net"; $null = Invoke-Docker network create $gnet
    $dbPass = [Guid]::NewGuid().ToString('N')
    $null = Invoke-Docker run -d --name "$gp-db" --network $gnet --label "com.docker.compose.project=$gp" --label 'com.docker.compose.service=guacamole-db' -e POSTGRES_DB=guacamole_db -e POSTGRES_USER=guacamole_user -e "POSTGRES_PASSWORD=$dbPass" --memory 256m $pgImg
    for ($i = 0; $i -lt 40; $i++) { if ((Invoke-Docker exec "$gp-db" pg_isready -U guacamole_user -d guacamole_db).ExitCode -eq 0) { break }; Start-Sleep -Seconds 2 }
    Start-Sleep -Seconds 3
    $sql = (Invoke-DockerWithInput @('run', '--rm', '--pull', 'never', '--network', 'none', '--entrypoint', '/opt/guacamole/bin/initdb.sh', $guacImg, '--postgresql') '').Out
    $null = Invoke-DockerWithInput @('exec', '-i', "$gp-db", 'psql', '-U', 'guacamole_user', '-d', 'guacamole_db', '-v', 'ON_ERROR_STOP=1', '-1', '-q', '-f', '-') $sql
    $null = Invoke-Docker run -d --name "$gp-web" --network $gnet --label "com.docker.compose.project=$gp" --label 'com.docker.compose.service=guacamole' -e "POSTGRESQL_HOSTNAME=$gp-db" -e POSTGRESQL_DATABASE=guacamole_db -e POSTGRESQL_USERNAME=guacamole_user -e "POSTGRESQL_PASSWORD=$dbPass" -e GUACD_HOSTNAME=localhost -e WEBAPP_CONTEXT=ROOT --memory 512m $guacImg
    $null = Invoke-Docker network connect $network "$gp-web"
    $gh = "remote-$id.$zone"
    $ready = Get-Http $httpPort 'x.invalid' '/' 1 @(404)
    for ($i = 0; $i -lt 40; $i++) { $gd = @((Invoke-WebUi $ui GET '/api/onboarding/discover').Data.applications | Where-Object { $_.project -eq $gp })[0]; if ($gd -and $gd.frontend) { break }; Start-Sleep 2 }
    Test-Condition 'Guacamole discovered: one application (web + database), the first-run recipe is recognized' ($gd -and $gd.initialization.id -eq 'guacamole-postgresql' -and $gd.frontend.container -eq "$gp-web") ($gd | ConvertTo-Json -Depth 4 -Compress | Short)
    Start-Sleep -Seconds 15
    $g1 = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Remote'; container = "$gp-web"; port = 8080; hostname = $gh; auth = 'none'; exposure = 'public'; acknowledge = @('public-without-signin'); initialize = $false }
    Test-Condition 'publication gate: while guacadmin/guacadmin works, publishing without initialization is refused' (-not $g1.Data.canApply -and $g1.Data.initialization.state -eq 'default-credential' -and (@($g1.Data.blockers) -join ' ') -match 'default credential') "$($g1.Data.initialization.state) $(@($g1.Data.blockers) -join ' | ')"
    $g2 = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Remote'; container = "$gp-web"; port = 8080; hostname = $gh; auth = 'none'; exposure = 'local' }
    $g2a = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $g2.Data.planId; confirm = $true }
    $stage = @($g2a.Data.journal.stages | Where-Object { $_.stage -eq 'initialization' })[0]
    Test-Condition 'Guacamole adopted with first-run setup: route, then initialization privately; completion shows it initialized' ($g2a.Data.ok -and $stage.status -eq 'passed' -and $g2a.Data.status.initialization.state -eq 'initialized') "$(Short $g2a.Body 700)"
    $g3 = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'discover'; name = 'Remote'; container = "$gp-web"; port = 8080; hostname = "remote2-$id.$zone"; auth = 'none'; exposure = 'public'; acknowledge = @('public-without-signin') }
    Test-Condition 'publication gate: after initialization the gate no longer blocks (only the duplicate-registration rule does)' (-not (@($g3.Data.blockers) -join ' ').Contains('default credential') -and $g3.Data.initialization.state -eq 'initialized') (@($g3.Data.blockers) -join ' | ')
    $cr = Invoke-WebUi $ui POST '/api/initialization/credential' @{ container = "$gp-web"; confirm = $true }
    $pw = [string]$cr.Data.password
    Test-Condition 'credential: shown only on an explicit, confirmed request (user dtc-admin, a generated password)' ($cr.Status -eq 200 -and $cr.Data.user -eq 'dtc-admin' -and $pw.Length -eq 24 -and (Invoke-WebUi $ui POST '/api/initialization/credential' @{ container = "$gp-web" }).Status -ne 200) ''
    $files = @(Get-ChildItem -LiteralPath $installPath -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -ne '.dpapi' -and $_.Length -lt 5MB })
    $hits = @($files | Where-Object { (Read-Shared $_.FullName).Contains($pw) } | ForEach-Object { $_.FullName })
    $uiLogs = @(Get-ChildItem -LiteralPath (Join-Path $work 'ui') -File | Where-Object { (Read-Shared $_.FullName).Contains($pw) })
    $inspectText = ((Invoke-Docker inspect "$gp-web" "$gp-db").Output -join "`n")
    Test-Condition 'credential leakage: the password is in no file of the deployment (config, journals, audit log, backups) except the DPAPI secret, in no server output and no container definition' ($pw -and -not $hits.Count -and -not $uiLogs.Count -and -not $inspectText.Contains($pw)) ($hits -join ', ')
  }

  # --- Browser: the Add application page (headless Edge, screenshots) ----------------------------------------------------
  if ($SkipBrowser -or -not (Get-EdgePath)) { Add-Result 'SKIP' 'browser' 'Edge not found or -SkipBrowser' }
  else {
    $cdp = Start-EdgeSession -WorkDir $work
    $null = Invoke-Cdp $cdp 'Page.addScriptToEvaluateOnNewDocument' @{ source = "window.__errs = []; window.addEventListener('error', (e) => window.__errs.push(String(e.message))); window.addEventListener('unhandledrejection', (e) => window.__errs.push(String(e.reason && e.reason.message || e.reason)));" }
    $Js = { param($e) Invoke-PageScript $cdp $e }
    $Wait = { param($c, $s = 25) Wait-PageCondition $cdp $c $s }
    $Shot = { param($n) try { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir "$n.png") } catch { Write-Host "  (screenshot $n skipped)" } }
    Set-Viewport $cdp 1366 900
    $null = Connect-WebUi $ui
    $base = "http://127.0.0.1:$($ui.Port)"
    Open-Page $cdp ([string](Get-Content -Raw (Join-Path (Join-Path $work 'ui') 'webui.url')))
    $null = & $Wait "document.readyState === 'complete' && !!window.TPMApp" 30
    Open-Page $cdp "$base/?r=625785571#add"
    $ok = & $Wait "document.querySelectorAll('.add-source').length === 3" 30
    Test-Condition 'browser: Add application is a tab of Applications (sidebar entry highlighted) and offers Discover, Install and Connect' ($ok -and (& $Js "!!document.querySelector('.hub-tabs a[href=""#add""][aria-current=page]') && !!document.querySelector('#rail a[href=""#applications""][aria-current=page]')")) ''
    & $Shot 'onboarding-1-entry'
    $null = & $Js "document.querySelector('.add-source[data-source=discover] input').click(); true"
    $ok = & $Wait "!!document.querySelector('[data-app=""project:$proj""]')" 40
    $cardText = & $Js "document.querySelector('[data-app=""project:$proj""]').textContent"
    Test-Condition 'browser: discovery lists the Compose project as one application with roles, state and ownership' ($ok -and $cardText -match 'database' -and $cardText -match 'DTC Integrated|Not in DTC') (Short $cardText 300)
    & $Shot 'onboarding-2-discover'
    $null = & $Js "document.querySelector('[data-app=""container:$solo""] [data-action=adopt]').click(); true"
    $ok = & $Wait "!!document.querySelector('#add-form')" 15
    $null = & $Js "(() => { const s = document.querySelector('#add-host'); s.value = 'solo-ui-$id'; s.dispatchEvent(new Event('input')); const a = document.querySelector('#add-attach'); if (a && !a.checked) a.click(); return true; })()"
    & $Shot 'onboarding-3-form'
    $null = & $Js "document.querySelector('[data-action=add-preview]').click(); true"
    $ok = & $Wait "!!document.querySelector('.add-review')" 40
    $revText = & $Js "document.querySelector('.add-review').textContent"
    $disabled = & $Js "document.querySelector('[data-action=add-apply]') ? document.querySelector('[data-action=add-apply]').disabled : 'none'"
    Test-Condition 'browser: the review shows what exists, what DTC creates, modifies and leaves untouched, ownership, connectivity, storage, sign-in and publication; Apply stays disabled until reviewed' (
      $ok -and $revText -match 'What exists today' -and $revText -match 'DTC will create' -and $revText -match 'DTC will modify' -and $revText -match 'Left untouched' -and $revText -match 'Backend connectivity' -and $revText -match 'Persistent storage' -and $revText -match 'Hostname and publication' -and $disabled -eq $true) (Short $revText 400)
    & $Shot 'onboarding-4-review'
    $null = & $Js "document.querySelector('#add-reviewed').click(); document.querySelector('[data-action=add-apply]').click(); true"
    $ok = & $Wait "!!document.querySelector('.add-done')" 60
    $doneText = & $Js "document.querySelector('.add-done') ? document.querySelector('.add-done').textContent : ''"
    $link = & $Js "(() => { const a = document.querySelector('.add-done a[data-link=app]'); return a ? a.href + '|' + a.target : ''; })()"
    Test-Condition 'browser: completion shows a clickable URL, an Open button, backend, route, sign-in and publication status' ($ok -and $link -eq "http://solo-ui-$id.$zone/|_blank" -and (& $Js "!!document.querySelector('.add-done [data-action=open]')") -and $doneText -match 'Backend' -and $doneText -match 'Local only') "$link | $(Short $doneText 300)"
    & $Shot 'onboarding-5-done'
    if ($guacOk) {
      Open-Page $cdp "$base/?r=475395907#applications"
      $null = & $Wait "!!document.querySelector('[data-action=init]')" 40
      $null = & $Js "document.querySelector('[data-action=init]').click(); true"
      $null = & $Wait "!!document.querySelector('[data-action=init-plan]')" 15
      $null = & $Js "document.querySelector('[data-action=init-plan]').click(); true"
      $ok = & $Wait "!!document.querySelector('[data-init] .checks')" 60
      $initText = & $Js "document.querySelector('[data-init]').textContent"
      Test-Condition 'browser: first-run setup on the Applications page reports the initialized Guacamole (nothing to run again)' ($ok -and $initText -match 'initialized' -and $initText -notmatch [regex]::Escape($pw)) (Short $initText 300)
      & $Shot 'onboarding-6-first-run'
    }
    Open-Page $cdp "$base/?r=537782952#add/connect"
    $null = & $Wait "!!document.querySelector('#con-form')" 30
    & $Shot 'onboarding-7-connect'
    Set-Viewport $cdp 390 844 -Mobile
    Open-Page $cdp "$base/?r=269181061#add/discover"
    $null = & $Wait "!!document.querySelector('[data-app]')" 40
    $over = & $Js "document.documentElement.scrollWidth - document.documentElement.clientWidth"
    Test-Condition 'browser: no horizontal scrolling at 390 px' ([int]$over -le 1) "$over px"
    & $Shot 'onboarding-8-390px'
    $errs = & $Js "JSON.stringify(window.__errs)"
    Test-Condition 'browser: no script errors' ($errs -eq '[]') $errs
  }
} finally {
  if ($cdp) { try { Stop-EdgeSession $cdp } catch { } }
  if ($pyProc -and -not $pyProc.HasExited) { Stop-Process -Id $pyProc.Id -Force -ErrorAction SilentlyContinue }
  Stop-TestServer $ui
  if ($mock) { New-Item -ItemType File -Force -Path $mock.StopFile | Out-Null; Start-Sleep -Milliseconds 500; Stop-Process -Id $mock.Process.Id -Force -ErrorAction SilentlyContinue }
  if (Test-Path (Join-Path $work 'shop\compose.yaml')) { $null = Invoke-Docker compose --project-directory (Join-Path $work 'shop') -f (Join-Path $work 'shop\compose.yaml') down -v }
  foreach ($c in @((Invoke-Docker ps -a --filter "name=^$stack" --format '{{.Names}}').Output | Where-Object { $_ })) { $null = Invoke-Docker rm -f -v $c }
  if (Test-Path -LiteralPath $installPath) { $null = Invoke-Ps (Join-Path $installPath 'install.ps1') @('-InstallPath', $installPath, '-Stop') }
  foreach ($c in @((Invoke-Docker ps -a --filter "name=^$stack" --format '{{.Names}}').Output | Where-Object { $_ })) { $null = Invoke-Docker rm -f -v $c }
  foreach ($v in @((Invoke-Docker volume ls -q --filter "name=^$stack").Output | Where-Object { $_ })) { $null = Invoke-Docker volume rm $v }
  foreach ($n in @((Invoke-Docker network ls --filter "name=^$stack" --format '{{.Name}}').Output | Where-Object { $_ })) { $null = Invoke-Docker network rm $n }
  $keepShots = $ScreenshotDir -and -not $ScreenshotDir.StartsWith($work)
  if ($keepShots) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } else { Get-ChildItem -LiteralPath $work -Exclude 'screens' -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    # No screenshots kept: the emptied folder goes too (it would otherwise remain as an unregistered orphan).
    if ((Test-Path -LiteralPath $work) -and -not @(Get-ChildItem -LiteralPath $work -Force -Recurse -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer }).Count) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } }
  $left = @(Get-TestOrphans | Where-Object { $_.prefix -eq $stack } | ForEach-Object { @($_.containers) + @($_.volumes) + @($_.networks) })
  if (-not $left.Count) { Unregister-TestRun $stack }
  Test-Condition 'cleanup: every disposable container, volume and network was removed' (-not $left.Count) ($left -join ', ')
  $prodAfter = Get-Snapshot
  $changed = @($prodBefore.Keys | Where-Object { $prodAfter[$_] -ne $prodBefore[$_] })
  Test-Condition 'production containers unchanged (same IDs, start times and states)' (-not $changed.Count) ($changed -join ', ')
}

$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
Write-Host ''
Write-Host ("{0} passed, {1} failed, {2} skipped" -f @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count, $fail, @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count)
exit $(if ($fail) { 1 } else { 0 })

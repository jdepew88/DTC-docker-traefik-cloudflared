#requires -version 5.1
<#
.SYNOPSIS
  Health layers: core infrastructure apart from optional applications (lib\AppStatus.psm1, GET /api/health).

.DESCRIPTION
  Part 1 (no Docker): the pure model. Core infrastructure with every optional application stopped; Traefik, the socket
  proxy or the Docker engine down; cloudflared absent on a local-only deployment and down on a tunnel deployment; an
  application stopped by a stop request, never started, stopped by Docker Desktop (SIGKILL, bulk stop), crashed,
  killed for memory, unhealthy, restarting in a loop; stopped without a network endpoint and running without the shared
  network; external services unavailable and not checked; authentik down while protected routes exist; multi-container
  aggregation (stopped main container with a running database, partial, completed setup jobs); the "always running"
  preference; preferences migration (absent file = defaults, round trip, validation); counts with mixed states; the
  request-path availability that tells "stopped" from "broken"; the Explorer's application hop.
  Part 2 (Docker, unless -SkipDocker): a throwaway manager instance (never started) with disposable containers made of
  an image already on this PC (nothing is downloaded): stopped, never created, crashed, out of memory, unhealthy, not on
  the shared network, two Compose projects managed by DTC, routes to closed and open ports outside Docker. Checks
  GET /api/health, lifecycle of a multi-container application through /api/apps/action, that stopping one project
  leaves the other alone, the shared-dependency confirmation, live state changes, the preference API, the request-path
  check of a stopped application, and that no health check, page load or manager restart ever starts a container.
  Every other container on the engine must keep its ID, start time and state.
  Part 3 (browser, unless -SkipBrowser; with -ScreenshotDir): the Overview's Core infrastructure and Applications cards
  at 1366 and 390 px, filters, details, and no red core status from stopped applications.
  Part 4 (-LiveReadOnly): the health layers of a real installation with this code, read-only; its files and every
  container must be unchanged afterwards.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-AppStatus.ps1 -ScreenshotDir $env:TEMP\tpm-health-shots
#>
[CmdletBinding()]
param([switch]$SkipDocker, [switch]$SkipBrowser, [string]$ScreenshotDir,
  [switch]$LiveReadOnly, [string]$LivePath = (Join-Path $env:USERPROFILE '.docker\projects\traefik-proxy'),
  # Memory safeguard: Part 2 and 3 are skipped when less than this is free (MB).
  [int]$ReserveMB = 2048)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\TraefikProxy.psm1') -Force
Import-Module (Join-Path $repo 'lib\ComposeLifecycle.psm1') -Force
Import-Module (Join-Path $repo 'lib\AppStatus.psm1') -Force
Import-Module (Join-Path $repo 'lib\Infrastructure.psm1') -Force
Import-Module (Join-Path $repo 'lib\ServiceHealth.psm1') -Force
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
function Get-FreeMB { $o = Get-CimInstance Win32_OperatingSystem; return [int]($o.FreePhysicalMemory / 1024) }

# --- Fixtures -------------------------------------------------------------------------------------------------------------
function New-Fact([string]$Name, [string]$State = 'running', [int]$Exit = 0, [string]$Health = '', [bool]$Oom = $false, [int]$Restarts = 0, [string]$Finished = '2026-11-29T06:12:24Z', [string]$Project = '', [string]$Service = '', [string[]]$Networks = @('proxynet')) {
  return [ordered]@{ name = $Name; state = $State; exitCode = $Exit; health = $Health; hasHealthcheck = [bool]$Health; oomKilled = $Oom; restartCount = $Restarts; finishedAt = $Finished
    startedAt = '2026-11-29T05:00:00Z'; project = $Project; service = $Service; oneoff = $false; image = 'x'; restartPolicy = 'unless-stopped'; error = ''
    networks = @($Networks | ForEach-Object { [ordered]@{ name = $_; ip = ''; dnsNames = @() } }) }
}
function New-CoreFacts([string]$Mode = 'tunnel', [hashtable]$States = @{}, [bool]$Engine = $true, [bool]$Api = $true, $Tunnel = 'default') {
  $roles = [ordered]@{}
  foreach ($r in 'traefik', 'socket-proxy', 'cloudflared') {
    $st = $(if ($States.ContainsKey($r)) { $States[$r] } else { 'running' })
    $roles[$r] = [ordered]@{ Role = $r; Name = "x-$r"; Exists = ($st -ne 'missing'); State = $st; Health = $(if ($st -eq 'running' -and $r -ne 'socket-proxy') { 'healthy' } else { '' }) }
  }
  $tn = $(if ($Tunnel -is [string] -and $Tunnel -eq 'default') { [ordered]@{ status = 'healthy'; connections = 4; error = '' } } else { $Tunnel })
  return [ordered]@{ installed = $true; mode = $Mode; docker = [ordered]@{ EngineRunning = $Engine }; containers = $roles; traefikApi = $Api; tunnel = $tn }
}
function Get-CoreItem($Core, [string]$Id) { return @($Core.components | Where-Object { $_.id -eq $Id })[0] }
function New-App([string]$Name, $State) { return [ordered]@{ name = $Name; status = $State; bucket = (Get-ApplicationBucket $State) } }

Write-Host '--- Part 1: model (no Docker) ---' -ForegroundColor Cyan
# 1. Core healthy, every optional application stopped.
$core = Get-CoreInfrastructureState (New-CoreFacts)
$stoppedApps = @(foreach ($n in 'arcane', 'channels-dvr', 'dispatcharr', 'rocket-chat', 'uptime-kuma') { New-App $n (Get-ApplicationRuntimeState -Members @(New-Fact $n 'exited' $(if ($n -in 'dispatcharr', 'uptime-kuma') { 137 } else { 0 })) -Primary $n) })
$sum = Get-HealthSummary $core @() $stoppedApps
Test-Condition '1. core healthy while every optional application is stopped: infrastructure ok, 5 stopped, 0 problems' ($core.state -eq 'ok' -and $sum.infrastructure.state -eq 'ok' -and $sum.applications.stopped -eq 5 -and $sum.applications.problem -eq 0 -and @($stoppedApps | Where-Object { $_.status.tone -ne 'neutral' }).Count -eq 0) ($sum | ConvertTo-Json -Depth 4 -Compress)
Test-Condition '1. the core lists only Manager, Docker, Traefik, socket proxy and cloudflared' ((@($core.components | ForEach-Object { $_.id }) -join ',') -eq 'manager,docker,traefik,socket-proxy,cloudflared') ''
Test-Condition '1. groups: Docker, Traefik and cloudflared are the foundation; the socket proxy supports Traefik' ((@($core.components | ForEach-Object { "$($_.id)=$($_.group)" }) -join ',') -eq 'manager=manager,docker=foundation,traefik=foundation,socket-proxy=supporting,cloudflared=foundation') (@($core.components | ForEach-Object { "$($_.id)=$($_.group)" }) -join ',')
# 2. Traefik stopped unexpectedly / API down.
$c2 = Get-CoreInfrastructureState (New-CoreFacts -States @{ traefik = 'exited' })
$c2b = Get-CoreInfrastructureState (New-CoreFacts -Api $false)
Test-Condition '2. Traefik stopped is a core failure; a running Traefik whose API does not answer too' ($c2.state -eq 'failed' -and (Get-CoreItem $c2 'traefik').state -eq 'failed' -and $c2b.state -eq 'failed' -and (Get-CoreItem $c2b 'traefik').detail -match 'API') "$($c2.state) $($c2b.state)"
# 3. Manager dependency unavailable: the socket proxy, or the Docker engine.
$c3 = Get-CoreInfrastructureState (New-CoreFacts -States @{ 'socket-proxy' = 'exited' })
$c3b = Get-CoreInfrastructureState (New-CoreFacts -Engine $false)
Test-Condition '3. socket proxy stopped or Docker engine down is a core failure' ($c3.state -eq 'failed' -and (Get-CoreItem $c3 'socket-proxy').state -eq 'failed' -and $c3b.state -eq 'failed' -and (Get-CoreItem $c3b 'docker').state -eq 'failed') "$($c3.state) $($c3b.state)"
# 4. Cloudflared disabled on a local-only deployment.
$c4 = Get-CoreInfrastructureState (New-CoreFacts -Mode 'local' -States @{ cloudflared = 'missing' } -Tunnel $null)
Test-Condition '4. local only: cloudflared absent is "not used", not a failure; core ok' ($c4.state -eq 'ok' -and (Get-CoreItem $c4 'cloudflared').state -eq 'disabled' -and -not (Get-CoreItem $c4 'cloudflared').required) ($c4 | ConvertTo-Json -Depth 4 -Compress)
# 5. Cloudflared down on a tunnel deployment (container stopped, or running without a connection).
$c5 = Get-CoreInfrastructureState (New-CoreFacts -States @{ cloudflared = 'exited' })
$c5b = Get-CoreInfrastructureState (New-CoreFacts -Tunnel ([ordered]@{ status = 'down'; connections = 0; error = '' }))
Test-Condition '5. tunnel enabled: cloudflared stopped, or Cloudflare seeing no connection, is a core failure' ($c5.state -eq 'failed' -and $c5b.state -eq 'failed' -and (Get-CoreItem $c5b 'cloudflared').detail -match 'no connection') "$($c5.state) $($c5b.state)"
# 6. Manually stopped (a stop event recorded before the exit).
$ev = @([ordered]@{ action = 'kill'; time = 1000 }, [ordered]@{ action = 'stop'; time = 1001 }, [ordered]@{ action = 'die'; time = 1002 })
$s6 = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 0) 'on-demand' $ev
$s6b = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 1) 'on-demand' $ev
Test-Condition '6. stopped by request: neutral Stopped, the reason names the recorded stop request (also when the program exits 1 on SIGTERM)' ($s6.key -eq 'stopped' -and $s6.tone -eq 'neutral' -and $s6.reason -match 'stop request was recorded' -and $s6b.key -eq 'stopped') "$($s6.key) $($s6b.key)"
# 7. Never started.
$s7 = Get-ContainerRuntimeState (New-Fact 'a' 'created')
$s7b = Get-ApplicationRuntimeState -Members @() -Primary 'web' -Prepared
Test-Condition '7. never started: a created container and a prepared application are "Not started" (neutral)' ($s7.key -eq 'not-started' -and $s7b.key -eq 'not-started' -and $s7.tone -eq 'neutral') "$($s7.key) $($s7b.key)"
# 8. Stopped through Docker Desktop: SIGKILL 137 without OOM, SIGTERM 143, another exit code during a bulk stop.
$s8 = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 137)
$s8b = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 143)
$bulk = @(Add-BulkStopContext @((New-Fact 'p' 'exited' 2 -Finished '2026-11-19T23:07:28Z'), (New-Fact 'q' 'exited' 0 -Finished '2026-11-19T23:07:22Z'), (New-Fact 'r' 'exited' 137 -Finished '2026-11-19T23:07:40Z'),
    (New-Fact 't' 'exited' 143 -Finished '2026-11-19T23:07:41Z'), (New-Fact 's' 'exited' 255 -Finished '2026-11-17T01:23:19Z'), (New-Fact 'u' 'exited' 3 -Finished '2026-11-17T01:23:30Z'), (New-Fact 'v' 'exited' 0 -Finished '2026-11-17T01:23:31Z')))
$s8c = Get-ContainerRuntimeState $bulk[0]; $s8d = Get-ContainerRuntimeState $bulk[4]; $s8e = Get-ContainerRuntimeState $bulk[5]
Test-Condition '8. Docker Desktop stop: 137 and 143 are Stopped; code 2 within a minute of 3 clean stops is a bulk stop, not a crash; an error exit next to one other stop is still a failure' ($s8.key -eq 'stopped' -and $s8.reason -match 'SIGKILL' -and $s8b.key -eq 'stopped' -and $s8c.key -eq 'stopped' -and $s8c.reason -match 'bulk stop' -and $s8d.key -eq 'failed' -and $s8e.key -eq 'failed') "$($s8.key) $($s8b.key) $($s8c.key) $($s8d.key) $($s8e.key)"
# 9. Unexpected crash.
$s9 = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 3)
Test-Condition '9. crash: exit code 3 without a stop request is Failed (red) with the code in the reason' ($s9.key -eq 'failed' -and $s9.tone -eq 'err' -and $s9.reason -match 'code 3') $s9.reason
# 10. Out of memory (flag, or the oom event).
$s10 = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 137 -Oom $true)
$s10b = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 137) 'on-demand' @([ordered]@{ action = 'oom'; time = 10 }, [ordered]@{ action = 'die'; time = 11 })
Test-Condition '10. out of memory: Failed, from the OOMKilled flag or from the oom event' ($s10.key -eq 'failed' -and $s10.reason -match 'out of memory' -and $s10b.key -eq 'failed') "$($s10.key) $($s10b.key)"
# 11. Running with a failed health check; restart loop.
$s11 = Get-ContainerRuntimeState (New-Fact 'a' 'running' 0 'unhealthy')
$a11 = Get-ApplicationRuntimeState -Members @((New-Fact 'web' 'running' 0 'unhealthy' -Service 'web'), (New-Fact 'db' 'running' 0 'healthy' -Service 'db')) -Primary 'web'
$s11c = Get-ContainerRuntimeState (New-Fact 'a' 'restarting' 1 -Restarts 5)
Test-Condition '11. failed health check: Running - unhealthy (red), also for the application; a restart loop is Failed' ($s11.key -eq 'running-unhealthy' -and $s11.tone -eq 'err' -and $a11.key -eq 'running-unhealthy' -and $s11c.key -eq 'failed') "$($s11.key) $($a11.key) $($s11c.key)"
# 12. Stopped without an active network endpoint.
$n12 = Get-ApplicationNetworkState (New-Fact 'a' 'exited' 0 -Networks @()) $true 'proxynet'
$m12 = ConvertTo-InfrastructureModel -Facts ([ordered]@{ mode = 'local'; installed = $true; services = @([pscustomobject]@{ name = 'kuma'; enabled = $true; hostnames = @('k.example.com'); middlewares = @(); target = [pscustomobject]@{ type = 'docker'; host = 'uptime-kuma'; port = 3001; protocol = 'http' }; cloudflare = [pscustomobject]@{ publish = $false; access = $false } })
    targets = [ordered]@{ 'uptime-kuma' = [ordered]@{ exists = $true; state = 'exited'; health = ''; image = 'x'; exitCode = 137; oomKilled = $false; restartCount = 0 } }
    networks = [ordered]@{ proxy = [ordered]@{ name = 'proxynet'; exists = $true; driver = 'bridge'; internal = $false; subnets = @(); containers = @() } }
    stack = [pscustomobject]@{ Containers = @() }; traefikApi = [ordered]@{ ok = $false; routers = @(); services = @(); middlewares = @(); entryPoints = @() }; proxyNetwork = 'proxynet' })
$app12 = @($m12.components | Where-Object { $_.id -eq 'app' })[0]
Test-Condition '12. stopped application: network "not applicable" (no failure); the Explorer application hop gets no false evidence' ($n12.active -eq 'not-applicable' -and $n12.configured -contains 'proxynet' -and @($app12.evidence | Where-Object { $_.ok -eq $false }).Count -eq 0 -and $null -eq $app12.dims.reachable -and $app12.scope -eq 'application' -and $app12.facts.counts.stopped -eq 1) ($app12 | ConvertTo-Json -Depth 5 -Compress)
# 13. Running without the shared network.
$n13 = Get-ApplicationNetworkState (New-Fact 'a' 'running' -Networks @('bridge')) $true 'proxynet'
$s13 = Merge-NetworkState (Get-ContainerRuntimeState (New-Fact 'a' 'running' -Networks @('bridge'))) $n13
Test-Condition '13. running without the shared network: an application problem ("not reachable by Traefik"), counted as a problem' ($n13.active -eq 'missing' -and $s13.key -eq 'unreachable' -and (Get-ApplicationBucket $s13) -eq 'problem') "$($n13.active) $($s13.key)"
# 14 / 15. External services.
$s14 = Get-ExternalRuntimeState ([ordered]@{ performed = $true; ok = $false; detail = 'closed' })
$s14b = Get-ExternalRuntimeState ([ordered]@{ performed = $true; ok = $false; detail = 'closed' }) 'always-running'
$s15 = Get-ExternalRuntimeState $null
$s15b = Get-ExternalRuntimeState ([ordered]@{ performed = $true; ok = $true; detail = 'open' })
Test-Condition '14. external unavailable: its own state (bucket external, not a problem), an alert only when marked Always running' ($s14.key -eq 'external-unavailable' -and (Get-ApplicationBucket $s14) -eq 'external' -and -not $s14.alert -and $s14b.alert -and (Get-ApplicationBucket $s14b) -eq 'problem') ''
Test-Condition '15. external not checked / available' ($s15.key -eq 'external-not-checked' -and $s15.tone -eq 'neutral' -and $s15b.key -eq 'external-available') "$($s15.key) $($s15b.key)"
# 16. authentik unavailable while protected routes exist.
$sub = @(Get-SubsystemStates ([ordered]@{ protectedRoutes = @('media', 'photos'); identity = [ordered]@{ server = [ordered]@{ name = 'authentik-server'; state = 'exited'; health = ''; onProxyNetwork = $false } } }))
$sum16 = Get-HealthSummary (Get-CoreInfrastructureState (New-CoreFacts)) $sub @()
Test-Condition '16. authentik down with protected routes: the subsystem fails and names the affected routes; the core stays healthy' ($sub[0].state -eq 'failed' -and $sub[0].impact -match 'media, photos' -and $sum16.infrastructure.state -eq 'ok' -and $sum16.subsystems.state -eq 'warning' -and @($sum16.notes).Count -eq 1) ($sub | ConvertTo-Json -Depth 4 -Compress)
$sub16b = @(Get-SubsystemStates ([ordered]@{ protectedRoutes = @(); identity = [ordered]@{ server = [ordered]@{ name = 'authentik-server'; state = 'exited'; health = ''; onProxyNetwork = $true } } }))
Test-Condition '16. authentik stopped with no protected route is only a warning' ($sub16b[0].state -eq 'warning') $sub16b[0].state
# 17 (model). Multi-container aggregation.
$roles = @{ web = 'long-running'; db = 'long-running'; init = 'run-once' }
$a17 = Get-ApplicationRuntimeState -Members @((New-Fact 'rc-web' 'exited' 0 -Service 'web'), (New-Fact 'rc-db' 'running' 0 'healthy' -Service 'db'), (New-Fact 'rc-init' 'exited' 0 -Service 'init')) -Primary 'rc-web' -Roles $roles
$a17b = Get-ApplicationRuntimeState -Members @((New-Fact 'rc-web' 'running' 0 'healthy' -Service 'web'), (New-Fact 'rc-db' 'exited' 0 -Service 'db'), (New-Fact 'rc-init' 'exited' 0 -Service 'init')) -Primary 'rc-web' -Roles $roles
$a17c = Get-ApplicationRuntimeState -Members @((New-Fact 'rc-web' 'running' 0 'healthy' -Service 'web'), (New-Fact 'rc-db' 'running' 0 'healthy' -Service 'db'), (New-Fact 'rc-init' 'exited' 0 -Service 'init')) -Primary 'rc-web' -Roles $roles
$a17d = Get-ApplicationRuntimeState -Members @((New-Fact 'rc-web' 'exited' 1 -Service 'web' -Finished '2026-01-01T00:00:00Z'), (New-Fact 'rc-init' 'exited' 0 -Service 'init')) -Primary 'rc-web' -Roles $roles
Test-Condition '17. multi-container: main container stopped with its database running = Stopped (supporting services named); main running without its database = Partially running; completed setup jobs do not count' ($a17.key -eq 'stopped' -and $a17.reason -match 'rc-db' -and $a17b.key -eq 'partial' -and $a17c.key -eq 'running-healthy') "$($a17.key) $($a17b.key) $($a17c.key)"
Test-Condition '17. multi-container: an error exit of the main container is Failed' ($a17d.key -eq 'failed') $a17d.key
# Preferences.
$s18 = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 0) 'always-running' $ev
$s18b = Get-ContainerRuntimeState (New-Fact 'a' 'exited' 137) 'always-running' @([ordered]@{ action = 'die'; time = 5 })
$s18c = Get-ApplicationRuntimeState -Members @(New-Fact 'a' 'exited' 0) -Primary 'a' -Preference 'disabled'
Test-Condition 'preference: Always running + stopped by request = Stopped with an application alert (warn); without a recorded request = Failed; Disabled = not monitored' ($s18.key -eq 'stopped' -and $s18.tone -eq 'warn' -and $s18.alert -and $s18b.key -eq 'failed' -and $s18b.alert -and $s18c.key -eq 'disabled' -and (Get-ApplicationBucket $s18) -eq 'problem') "$($s18.key)/$($s18.tone) $($s18b.key) $($s18c.key)"
Test-Condition 'preference: an application alert never changes the core state' ((Get-HealthSummary (Get-CoreInfrastructureState (New-CoreFacts)) @() @((New-App 'a' $s18))).infrastructure.state -eq 'ok') ''
# 20. Configuration migration.
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("tpm-ast-prefs-" + [Guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'config') | Out-Null
try {
  $set = [pscustomobject]@{ InstallPath = $tmp }
  $d0 = Read-AppPreferences $set
  Test-Condition '20. migration: an existing installation without app-preferences.json reads as defaults (on demand; enabled routes are not "always running")' ($d0.apps.Count -eq 0 -and (Get-EffectivePreference $d0 'dtc:uptime-kuma') -eq 'on-demand' -and -not (Test-Path (Join-Path $tmp 'config\app-preferences.json'))) ''
  $d1 = Set-AppPreference $d0 'dtc:uptime-kuma' 'always-running'; Save-AppPreferences $set $d1
  $d2 = Read-AppPreferences $set
  $d3 = Set-AppPreference $d2 'dtc:uptime-kuma' 'default'; Save-AppPreferences $set $d3
  $d4 = Read-AppPreferences $set
  Test-Condition '20. preferences: save, read back, reset to default' ((Get-EffectivePreference $d2 'dtc:uptime-kuma') -eq 'always-running' -and $d4.apps.Count -eq 0) ''
  $bad1 = $false; try { $null = Set-AppPreference $d0 'dtc:x' 'sometimes' } catch { $bad1 = $true }
  $bad2 = $false; try { $null = Set-AppPreference $d0 '../etc' 'on-demand' } catch { $bad2 = $true }
  [IO.File]::WriteAllText((Join-Path $tmp 'config\app-preferences.json'), '{"version":1,"apps":{"dtc:a":{"preference":"bogus"},"dtc:b":{"preference":"disabled"}}}')
  $d5 = Read-AppPreferences $set
  Test-Condition '20. preferences: unknown values and ids are refused; an unknown stored value falls back to the default' ($bad1 -and $bad2 -and -not $d5.apps.Contains('dtc:a') -and (Get-EffectivePreference $d5 'dtc:b') -eq 'disabled') ''
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
# 22. Mixed states.
$mixed = @((New-App 'a' (Get-ContainerRuntimeState (New-Fact 'a' 'running' 0 'healthy'))), (New-App 'b' (Get-ContainerRuntimeState (New-Fact 'b' 'exited' 0))), (New-App 'c' (Get-ContainerRuntimeState (New-Fact 'c' 'exited' 3))),
  (New-App 'd' (Get-ExternalRuntimeState ([ordered]@{ performed = $true; ok = $true }))), (New-App 'e' (Get-ContainerRuntimeState (New-Fact 'e' 'running' 0 'starting'))), (New-App 'f' (Get-ExternalRuntimeState $null)))
$sum22 = Get-HealthSummary (Get-CoreInfrastructureState (New-CoreFacts)) @() $mixed
Test-Condition '22. mixed states: core ok; counts running 1, stopped 1, problem 1, starting 1, external 2' ($sum22.infrastructure.state -eq 'ok' -and $sum22.applications.running -eq 1 -and $sum22.applications.stopped -eq 1 -and $sum22.applications.problem -eq 1 -and $sum22.applications.starting -eq 1 -and $sum22.applications.external -eq 2) ($sum22.applications | ConvertTo-Json -Compress)
# 23. Request-path availability separates "stopped" from "broken".
$ok = { param($id, $st) [ordered]@{ id = $id; label = $id; state = $st; performed = $true; message = "$id $st" } }
$p1 = Get-PathAvailability @((& $ok 'router' 'ok'), (& $ok 'backend' 'stopped'), (& $ok 'http' 'skipped')) 'stopped (exit code 0)'
$p2 = Get-PathAvailability @((& $ok 'router' 'failed'), (& $ok 'backend' 'stopped')) 'stopped (exit code 0)'
$p3 = Get-PathAvailability @((& $ok 'router' 'ok'), (& $ok 'backend' 'failed'), (& $ok 'http' 'failed'))
$p4 = Get-PathAvailability @((& $ok 'router' 'ok'), (& $ok 'backend' 'ok'), (& $ok 'http' 'ok'))
Test-Condition '23. request path: stopped app = "unavailable because stopped"; a broken router is still reported as the path failing; app faults and success are distinct' ($p1.state -eq 'unavailable-stopped' -and $p2.state -eq 'failed-path' -and $p3.state -eq 'unavailable-application' -and $p4.state -eq 'available') "$($p1.state) $($p2.state) $($p3.state) $($p4.state)"

# --- Part 2: Docker -------------------------------------------------------------------------------------------------------
$free = Get-FreeMB
if ($SkipDocker) { Add-Result 'SKIP' 'docker: disposable containers' '-SkipDocker' }
elseif (-not (Get-DockerStatus).EngineRunning) { Add-Result 'SKIP' 'docker: disposable containers' 'Docker engine not running' }
elseif ($free -lt $ReserveMB) { Add-Result 'SKIP' 'docker: disposable containers' "only $free MB free (reserve $ReserveMB MB)" }
else {
  $img = ([regex]::Match([IO.File]::ReadAllText((Join-Path $repo 'compose.yaml')), 'image: (traefik:v[0-9.]+@sha256:[0-9a-f]{64})')).Groups[1].Value
  if ((Invoke-Docker image inspect $img).ExitCode -ne 0) { Add-Result 'SKIP' 'docker: disposable containers' "image $img not on this PC (nothing is downloaded)" }
  else {
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $stack = "tpm-ast-$id"; $fx = "tpm-astfx-$id"
    $work = Join-Path ([IO.Path]::GetTempPath()) $stack
    foreach ($orphanLine in (Invoke-TestOrphanSweep)) { Write-Host "  [orphans] $orphanLine" -ForegroundColor DarkYellow }
    Register-TestRun -Prefix $stack -Suite 'Test-AppStatus'
    Register-TestRun -Prefix $fx -Suite 'Test-AppStatus'
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $ui = $null; $mock = $null; $cdp = $null
    $snap = { $map = @{}; foreach ($l in (Invoke-Docker ps -a --format '{{.Names}}').Output) { if ($l -and -not $l.StartsWith($fx) -and -not $l.StartsWith($stack)) { $map[$l] = ((Invoke-Docker inspect $l --format '{{.Id}} {{.State.StartedAt}} {{.State.Status}}').Output -join '').Trim() } }; $map }
    $fxState = { param([string]$n) ((Invoke-Docker inspect $n --format '{{.State.Status}}|{{.State.StartedAt}}').Output -join '').Trim() }
    $engineBefore = & $snap
    try {
      $install = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName $stack
      $net = "$stack-proxy"
      $null = Invoke-Docker network create --label "org.traefik-proxy.test=$stack" $net
      # Standalone containers (routes only, managed elsewhere).
      $run = { param([string[]]$a) $r = Invoke-Docker @(@('run', '-d', '--label', "org.traefik-proxy.test=$fx") + $a); if ($r.ExitCode -ne 0) { throw "docker run failed: $(@($r.Output) -join ' ')" } }
      & $run @('--name', "$fx-stopped", '--network', $net, '--entrypoint', 'sh', $img, '-c', 'exec sleep 100000')
      & $run @('--name', "$fx-crash", '--entrypoint', 'sh', $img, '-c', 'exit 3')
      & $run @('--name', "$fx-oom", '--memory', '8m', '--memory-swap', '8m', '--entrypoint', 'sh', $img, '-c', 'tail /dev/zero')
      & $run @('--name', "$fx-unhealthy", '--network', $net, '--health-cmd', 'false', '--health-interval', '1s', '--health-retries', '1', '--health-start-period', '0s', '--entrypoint', 'sh', $img, '-c', 'exec sleep 100000')
      & $run @('--name', "$fx-nonet", '--entrypoint', 'sh', $img, '-c', 'exec sleep 100000')
      $null = Invoke-Docker create --name "$fx-created" --label "org.traefik-proxy.test=$fx" --entrypoint sh $img -c 'exec sleep 100000'
      $null = Invoke-Docker stop -t 1 "$fx-stopped"
      # Two Compose projects managed by DTC: a two-service application and a separate one.
      $appsRoot = Join-Path $work 'apps'
      $mk = {
        param([string]$Project, [string]$Yaml)
        $dir = Join-Path $appsRoot $Project; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'compose.yaml'), $Yaml)
        $r = Invoke-Docker compose --project-directory $dir -f (Join-Path $dir 'compose.yaml') up -d
        if ($r.ExitCode -ne 0) { throw "compose up failed: $(@($r.Output) -join ' ')" }
        return $dir
      }
      $webYaml = @"
name: $fx-web
services:
  web:
    image: $img
    container_name: $fx-web-web
    entrypoint: ['sh', '-c', 'exec sleep 100000']
    restart: unless-stopped
    healthcheck: { test: ['CMD', 'true'], interval: 2s, timeout: 2s, retries: 3 }
    depends_on: { db: { condition: service_started } }
    networks: [default, proxy]
    labels: { org.traefik-proxy.project: $fx-web }
  db:
    image: $img
    container_name: $fx-web-db
    entrypoint: ['sh', '-c', 'exec sleep 100000']
    restart: unless-stopped
    labels: { org.traefik-proxy.project: $fx-web }
networks:
  proxy: { external: true, name: $net }
"@
      $otherYaml = @"
name: $fx-other
services:
  idp:
    image: $img
    container_name: $fx-other-idp
    entrypoint: ['sh', '-c', 'exec sleep 100000']
    restart: unless-stopped
    networks: [proxy]
    labels: { org.traefik-proxy.project: $fx-other }
networks:
  proxy: { external: true, name: $net }
"@
      $webDir = & $mk "$fx-web" $webYaml
      $otherDir = & $mk "$fx-other" $otherYaml
      $records = @([ordered]@{ project = "$fx-web"; appId = 'echo'; name = 'Fixture Web'; folder = $webDir; installedAt = '2026-11-30T10:00:00' },
        [ordered]@{ project = "$fx-other"; appId = 'echo'; name = 'Fixture Sign-in'; folder = $otherDir; installedAt = '2026-11-30T10:00:00'; instanceLabel = 'idp' })
      [IO.File]::WriteAllText((Join-Path $install 'config\apps.json'), (([ordered]@{ version = 1; apps = $records }) | ConvertTo-Json -Depth 5))
      $route = { param([string]$Name, [string]$Type, [string]$TargetHost, [int]$Port, [bool]$Auth = $false)
        $s = [ordered]@{ name = $Name; enabled = $true; hostnames = @("$Name.example.com"); middlewares = @(); target = [ordered]@{ type = $Type; host = $TargetHost; port = $Port; protocol = 'http' }; cloudflare = [ordered]@{ publish = $false; access = $false } }
        if ($Auth) { $s.auth = [ordered]@{ provider = 'authentik'; endpoint = "http://$fx-other-idp:9000" } }
        $s }
      $closedPort = Get-FreeTcpPort
      $listener = New-Object System.Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $listener.Start(); $openPort = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
      $svc = @((& $route 'fx-web' 'docker' "$fx-web-web" 80 $true), (& $route 'fx-stopped' 'docker' "$fx-stopped" 80), (& $route 'fx-crash' 'docker' "$fx-crash" 80), (& $route 'fx-oom' 'docker' "$fx-oom" 80),
        (& $route 'fx-unhealthy' 'docker' "$fx-unhealthy" 80), (& $route 'fx-nonet' 'docker' "$fx-nonet" 80), (& $route 'fx-created' 'docker' "$fx-created" 80),
        (& $route 'fx-hostclosed' 'host' 'host.docker.internal' $closedPort), (& $route 'fx-hostopen' 'host' 'host.docker.internal' $openPort))
      [IO.File]::WriteAllText((Join-Path $install 'config\services.json'), (([ordered]@{ version = 1; services = $svc }) | ConvertTo-Json -Depth 6))
      [IO.File]::WriteAllText((Join-Path $install 'config\identity.json'), (([ordered]@{ provider = 'authentik'; authentik = [ordered]@{ serverContainer = "$fx-other-idp"; project = "$fx-other" } }) | ConvertTo-Json -Depth 4))
      # Settle: OOM and unhealthy take a few seconds.
      $deadline = (Get-Date).AddSeconds(40)
      do { Start-Sleep -Seconds 2; $u = & $fxState "$fx-unhealthy"; $o = & $fxState "$fx-oom" } while ((Get-Date) -lt $deadline -and -not ((((Invoke-Docker inspect "$fx-unhealthy" --format '{{.State.Health.Status}}').Output -join '') -match 'unhealthy') -and $o -match '^exited'))
      $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token ('mockTok_' + [Guid]::NewGuid().ToString('N'))
      $fixtureNames = @("$fx-stopped", "$fx-crash", "$fx-oom", "$fx-unhealthy", "$fx-nonet", "$fx-created", "$fx-web-web", "$fx-web-db", "$fx-other-idp")
      $before = @{}; foreach ($n in $fixtureNames) { $before[$n] = & $fxState $n }
      $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base
      $null = Connect-WebUi $ui
      $hr = Invoke-WebUi $ui GET '/api/health?fresh=1'
      $H = $hr.Data
      $app = { param([string]$Name) @($H.applications | Where-Object { $_.name -eq $Name })[0] }
      Test-Condition 'api: GET /api/health answers with core, subsystems, applications and counts' ($hr.Status -eq 200 -and $H.core -and @($H.applications).Count -ge 9 -and $H.counts.total -ge 9) "HTTP $($hr.Status) $($hr.Body.Substring(0, [Math]::Min(300, $hr.Body.Length)))"
      Test-Condition 'api: the never-started test instance reports its own Traefik as the core failure, never an application' ($H.core.state -eq 'failed' -and (@($H.core.components | Where-Object { $_.state -eq 'failed' } | ForEach-Object { $_.id }) -join ',') -match 'traefik' -and -not (@($H.core.components | ForEach-Object { $_.id }) -match 'fx')) ($H.core | ConvertTo-Json -Depth 4 -Compress)
      Test-Condition '6/8. live: a container stopped with docker stop is Stopped (neutral), with the stop request from Docker''s events' ((& $app 'fx-stopped').status.key -eq 'stopped' -and (& $app 'fx-stopped').status.tone -eq 'neutral' -and (& $app 'fx-stopped').status.reason -match 'stop request') ((& $app 'fx-stopped').status | ConvertTo-Json -Compress)
      Test-Condition '7. live: a created, never started container is Not started' ((& $app 'fx-created').status.key -eq 'not-started') (& $app 'fx-created').status.key
      Test-Condition '9. live: exit 3 is Failed' ((& $app 'fx-crash').status.key -eq 'failed' -and (& $app 'fx-crash').bucket -eq 'problem') ((& $app 'fx-crash').status | ConvertTo-Json -Compress)
      $oomFlag = (((Invoke-Docker inspect "$fx-oom" --format '{{.State.OOMKilled}}').Output) -join '').Trim()
      if ($oomFlag -eq 'true') { Test-Condition '10. live: an out-of-memory kill is Failed with "out of memory"' ((& $app 'fx-oom').status.key -eq 'failed' -and (& $app 'fx-oom').status.reason -match 'out of memory') ((& $app 'fx-oom').status | ConvertTo-Json -Compress) }
      else { Add-Result 'SKIP' '10. live: out-of-memory kill' "Docker did not mark the container OOMKilled on this engine (state $(& $fxState "$fx-oom")); covered by the model tests" }
      Test-Condition '11. live: a failing health check is Running - unhealthy' ((& $app 'fx-unhealthy').status.key -eq 'running-unhealthy') ((& $app 'fx-unhealthy').status | ConvertTo-Json -Compress)
      Test-Condition '13. live: running without the shared network is "not reachable by Traefik" (an application problem)' ((& $app 'fx-nonet').status.key -eq 'unreachable' -and (& $app 'fx-nonet').network.active -eq 'missing') ((& $app 'fx-nonet') | ConvertTo-Json -Depth 4 -Compress)
      Test-Condition '12. live: the stopped container''s network is "not applicable"' ((& $app 'fx-stopped').network.active -eq 'not-applicable') (& $app 'fx-stopped').network.active
      Test-Condition '14/15. live: a closed port outside Docker is External - unavailable; an open one External - available' ((& $app 'fx-hostclosed').status.key -eq 'external-unavailable' -and (& $app 'fx-hostopen').status.key -eq 'external-available' -and (& $app 'fx-hostopen').kind -eq 'windows-host') "$((& $app 'fx-hostclosed').status.key) $((& $app 'fx-hostopen').status.key)"
      $web = @($H.applications | Where-Object { $_.id -eq "dtc:$fx-web" })[0]
      Test-Condition 'live: the DTC-managed two-service application runs healthy, with lifecycle controls and both containers listed' ($web.kind -eq 'dtc-managed' -and $web.management.canControl -and $web.status.key -eq 'running-healthy' -and @($web.containers).Count -eq 2 -and $web.primary -eq "$fx-web-web") ($web | ConvertTo-Json -Depth 4 -Compress)
      Test-Condition 'live: applications DTC did not install are read-only with an explanation' (-not (& $app 'fx-crash').management.canControl -and (& $app 'fx-crash').management.note -match 'did not install') ''
      Test-Condition '16. live: the sign-in subsystem is reported with the protected route it serves' (@($H.subsystems | Where-Object { $_.id -eq 'authentik' -and @($_.dependents) -contains 'fx-web' }).Count -eq 1) ($H.subsystems | ConvertTo-Json -Depth 4 -Compress)
      # 23. Request path of a stopped application.
      $sh = Invoke-WebUi $ui POST '/api/services/health' @{ name = 'fx-stopped' }
      $bk = @($sh.Data.checks | Where-Object { $_.id -eq 'backend' })[0]; $ht = @($sh.Data.checks | Where-Object { $_.id -eq 'http' })[0]
      Test-Condition '23. Check health on a stopped application: backend "stopped", no HTTP request sent, start it first; nothing started' ($sh.Status -eq 200 -and $bk.state -eq 'stopped' -and $bk.message -match 'does not start it' -and $ht.state -eq 'skipped' -and -not $ht.performed -and (& $fxState "$fx-stopped") -eq $before["$fx-stopped"]) ($sh.Body.Substring(0, [Math]::Min(600, $sh.Body.Length)))
      # 21. Nothing starts by itself: health (cached and fresh), infrastructure, overview, apps, request-path checks, a manager restart.
      foreach ($p in '/api/health', '/api/health?fresh=1', '/api/infrastructure', '/api/overview', '/api/apps', '/api/applications') { $null = Invoke-WebUi $ui GET $p }
      $null = Invoke-WebUi $ui POST '/api/services/health' @{ name = 'fx-created' }
      Stop-TestServer $ui
      $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (Join-Path $work 'ui') -ApiBase $mock.Base
      $null = Connect-WebUi $ui
      $null = Invoke-WebUi $ui GET '/api/health?fresh=1'
      $changed = @(foreach ($n in "$fx-stopped", "$fx-created", "$fx-crash", "$fx-oom") { if ((& $fxState $n) -ne $before[$n]) { "$n $($before[$n]) -> $(& $fxState $n)" } })
      Test-Condition '21. no automatic start: health checks, page data, request-path checks and a manager restart leave stopped containers stopped' ($changed.Count -eq 0) ($changed -join '; ')
      # 19. State changes are reflected.
      $null = Invoke-Docker start "$fx-stopped"
      $h1 = (Invoke-WebUi $ui GET '/api/health?fresh=1').Data
      $null = Invoke-Docker stop -t 1 "$fx-stopped"
      $h2 = (Invoke-WebUi $ui GET '/api/health?fresh=1').Data
      $k1 = @($h1.applications | Where-Object { $_.name -eq 'fx-stopped' })[0].status.key; $k2 = @($h2.applications | Where-Object { $_.name -eq 'fx-stopped' })[0].status.key
      Test-Condition '19. a start and a stop done in Docker (as in Docker Desktop) show up on the next refresh' ($k1 -like 'running-*' -and $k2 -eq 'stopped') "$k1 -> $k2"
      # Preference API.
      $pr = Invoke-WebUi $ui POST '/api/apps/preference' @{ id = "dtc:$fx-web"; preference = 'always-running' }
      $prBad = Invoke-WebUi $ui POST '/api/apps/preference' @{ id = "dtc:$fx-web"; preference = 'forever' }
      $prCsrf = Invoke-WebUi $ui POST '/api/apps/preference' @{ id = "dtc:$fx-web"; preference = 'on-demand' } -NoCsrf
      $h3 = (Invoke-WebUi $ui GET '/api/health').Data
      Test-Condition 'preference API: saved (cache refreshed), invalid values refused, CSRF required; nothing else changed' ($pr.Status -eq 200 -and $prBad.Status -eq 400 -and $prCsrf.Status -eq 403 -and @($h3.applications | Where-Object { $_.id -eq "dtc:$fx-web" })[0].preference -eq 'always-running' -and (& $fxState "$fx-web-web") -eq $before["$fx-web-web"]) "$($pr.Status) $($prBad.Status) $($prCsrf.Status)"
      # 17 / 18. Lifecycle of the multi-container application; the other project and the shared dependency.
      $otherBefore = & $fxState "$fx-other-idp"
      $stop = Invoke-WebUi $ui POST '/api/apps/action' @{ project = "$fx-web"; action = 'stop'; confirm = $true }
      $hs = (Invoke-WebUi $ui GET '/api/health?fresh=1').Data
      $ws = @($hs.applications | Where-Object { $_.id -eq "dtc:$fx-web" })[0]
      Test-Condition '17. stop: both containers of the application stop; it is reported Stopped with an Always-running alert (no restart is attempted)' ($stop.Status -eq 200 -and (& $fxState "$fx-web-web") -match '^exited' -and (& $fxState "$fx-web-db") -match '^exited' -and $ws.status.key -eq 'stopped' -and $ws.status.alert) "$($stop.Status) $($ws.status | ConvertTo-Json -Compress)"
      Test-Condition '18. stopping one application leaves every other project untouched (the shared sign-in container keeps running)' ((& $fxState "$fx-other-idp") -eq $otherBefore) ''
      Test-Condition '17. stop keeps containers, volumes and configuration (containers still exist)' ((Invoke-Docker inspect "$fx-web-web").ExitCode -eq 0 -and (Test-Path (Join-Path $webDir 'compose.yaml'))) ''
      $start = Invoke-WebUi $ui POST '/api/apps/action' @{ project = "$fx-web"; action = 'start'; confirm = $true }
      $deadline = (Get-Date).AddSeconds(30)
      do { Start-Sleep -Seconds 2; $hw = @((Invoke-WebUi $ui GET '/api/health?fresh=1').Data.applications | Where-Object { $_.id -eq "dtc:$fx-web" })[0] } while ((Get-Date) -lt $deadline -and $hw.status.key -ne 'running-healthy')
      Test-Condition '17. start: both containers start again and the application is Running - healthy' ($start.Status -eq 200 -and (& $fxState "$fx-web-db") -match '^running' -and $hw.status.key -eq 'running-healthy') $hw.status.key
      $dep = Invoke-WebUi $ui POST '/api/apps/action' @{ project = "$fx-other"; action = 'stop'; confirm = $true }
      Test-Condition '18. shared dependency: stopping the sign-in server while a protected route exists needs a second confirmation (409, routes named); nothing stopped' ($dep.Status -eq 409 -and $dep.Body -match 'fx-web' -and (& $fxState "$fx-other-idp") -eq $otherBefore) $dep.Body
      $null = Invoke-WebUi $ui POST '/api/apps/preference' @{ id = "dtc:$fx-web"; preference = 'default' }

      # --- Part 3: browser ------------------------------------------------------------------------------------------------
      if ($SkipBrowser -or -not (Get-EdgePath)) { Add-Result 'SKIP' 'browser checks' $(if ($SkipBrowser) { '-SkipBrowser' } else { 'Edge not found' }) }
      elseif ((Get-FreeMB) -lt $ReserveMB) { Add-Result 'SKIP' 'browser checks' "only $(Get-FreeMB) MB free" }
      else {
        if ($ScreenshotDir) { New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null }
        $base = "http://127.0.0.1:$($ui.Port)"
        $cdp = Start-EdgeSession -WorkDir $work
        Set-Viewport $cdp 1366 900
        Open-Page $cdp $ui.LaunchUrl
        $null = Wait-PageCondition $cdp "document.readyState === 'complete' && window.TPMApp && document.querySelector('main h1')" 30
        # Overview: the core model decides the status; applications appear only as counts and actionable exceptions.
        Open-Page $cdp "$base/#overview"
        $ready = Wait-PageCondition $cdp "document.querySelectorAll('.fd-card').length === 3 && !!(document.querySelector('.overview-status') || { dataset: {} }).dataset.coreState && !!document.querySelector('[data-figure=apps] .figure-sub')" 40
        $ov = Invoke-PageScript $cdp "JSON.stringify({ state: document.querySelector('.overview-status').dataset.coreState, traefik: document.querySelector('[data-foundation=traefik]').dataset.tone, items: [...document.querySelectorAll('[data-attention]')].map((l) => l.dataset.attention + '|' + ((l.querySelector('a') || {}).getAttribute ? l.querySelector('a').getAttribute('href') : '')), text: document.querySelector('.ov-attention') ? document.querySelector('.ov-attention').innerText : '', apps: document.querySelector('[data-figure=apps]').innerText, rows: document.querySelectorAll('.app-row').length })" | ConvertFrom-Json
        Test-Condition 'browser: Overview status comes from the core (the never-started Traefik), not from applications' ($ready -and $ov.state -eq 'failed' -and $ov.traefik -eq 'err' -and (@($ov.items) -join ' ') -match 'core-traefik\|#diagnostics') (@($ov.items) -join ' ')
        Test-Condition 'browser: Needs attention lists the crashed application with a link to it, never the intentionally stopped ones' ((@($ov.items) -join ' ') -match 'app-[^|]*\|#applications/' -and $ov.text -match 'fx-crash' -and $ov.text -notmatch 'fx-stopped' -and $ov.rows -eq 0) $ov.text
        Test-Condition 'browser: the Applications figure counts stopped applications as stopped on purpose' ($ov.apps -match 'stopped on purpose' -and $ov.apps -match 'need attention') $ov.apps
        if ($ScreenshotDir) { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir 'overview-health-1366.png') }
        $crash = [string](Invoke-PageScript $cdp "(() => { const li = [...document.querySelectorAll('[data-attention]')].find((l) => l.textContent.includes('fx-crash:')); const a = li && li.querySelector('a[href^=""#applications/""]'); return a ? a.getAttribute('href') : ''; })()")
        Open-Page $cdp "$base/$crash"
        $okOpen = Wait-PageCondition $cdp "document.querySelectorAll('.app-row').length >= 9 && [...document.querySelectorAll('.app-row')].some((r) => r.querySelector('strong').textContent === 'fx-crash' && !!r.querySelector('.app-detail:not([hidden])'))" 40
        Test-Condition 'browser: the attention link opens Applications with that application expanded' ($crash -and $okOpen) $crash
        $chips = [string](Invoke-PageScript $cdp "JSON.stringify([...document.querySelectorAll('.app-row')].map((r) => [r.querySelector('strong').textContent, r.dataset.state, r.querySelector('.chip').className]))")
        Test-Condition 'browser: Applications lists every application with lifecycle details; stopped rows are neutral grey, not red' ($chips -match '"fx-stopped","stopped","chip neutral"' -and $chips -match '"fx-crash","failed","chip err"') $chips
        if ($ScreenshotDir) { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir 'applications-health-1366.png') }
        $null = Invoke-PageScript $cdp "document.querySelector('.filter-btn[data-filter=stopped]').click(); true"
        $null = Wait-PageCondition $cdp "document.querySelector('.filter-btn[data-filter=stopped][aria-pressed=true]')" 10
        $visible = [int](Invoke-PageScript $cdp "document.querySelectorAll('.app-row').length")
        $stoppedCount = [int](Invoke-PageScript $cdp "+document.querySelector('.filter-btn[data-filter=stopped] .filter-count').textContent")
        Test-Condition 'browser: the Stopped filter shows exactly the stopped applications' ($visible -eq $stoppedCount -and $visible -ge 2) "$visible vs $stoppedCount"
        $null = Invoke-PageScript $cdp "document.querySelector('.app-row[data-state=stopped] .icon-btn').click(); true"
        $null = Wait-PageCondition $cdp "document.querySelector('.app-row[data-state=stopped] .app-detail:not([hidden])')" 10
        $det = [string](Invoke-PageScript $cdp "document.querySelector('.app-row[data-state=stopped] .app-detail').innerText")
        Test-Condition 'browser: details show runtime and expected state, exit code, network, last start/stop and the containers' ($det -match 'Runtime state' -and $det -match 'Expected state' -and $det -match 'Network' -and $det -match 'Last stop' -and $det -match 'Container') $det.Substring(0, [Math]::Min(400, $det.Length))
        if ($ScreenshotDir) { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir 'overview-health-stopped-details-1366.png') }
        Set-Viewport $cdp 390 900 -Mobile
        $null = Invoke-PageScript $cdp "document.querySelector('.filter-btn[data-filter=all]').click(); true"
        Start-Sleep -Milliseconds 500
        $overflow = [int](Invoke-PageScript $cdp "document.documentElement.scrollWidth - document.documentElement.clientWidth")
        Test-Condition 'browser: no horizontal page scroll at 390 px' ($overflow -le 1) "overflow $overflow px"
        if ($ScreenshotDir) { $null = Invoke-PageScript $cdp "document.querySelector('.health-apps').scrollIntoView(); true"; Save-PageScreenshot $cdp (Join-Path $ScreenshotDir 'applications-health-390.png') }
        Set-Viewport $cdp 1366 900
        Open-Page $cdp "$base/#explorer/app"
        $null = Wait-PageCondition $cdp "document.querySelector('[data-xp-ready]') && document.querySelector('#xp-detail-title')" 30
        $xd = [string](Invoke-PageScript $cdp "document.querySelector('#xp-detail') ? document.querySelector('#xp-detail').innerText : ''")
        Test-Condition 'browser: the Explorer''s application hop explains that stopped applications are normal' ($xd -match 'Applications are optional') $xd.Substring(0, [Math]::Min(300, $xd.Length))
        if ($ScreenshotDir) { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir 'explorer-app-hop-1366.png') }
      }
    } catch {
      Add-Result 'FAIL' 'docker part aborted' "$($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
    } finally {
      if ($cdp) { try { Stop-EdgeSession $cdp } catch { } }
      if ($ui) { Stop-TestServer $ui }
      if ($mock) { try { Stop-TestServer $mock } catch { } }
      if (Get-Variable listener -ErrorAction SilentlyContinue) { try { $listener.Stop() } catch { } }
      foreach ($p in "$fx-web", "$fx-other") { $d = Join-Path (Join-Path $work 'apps') $p; if (Test-Path (Join-Path $d 'compose.yaml')) { $null = Invoke-Docker compose --project-directory $d -f (Join-Path $d 'compose.yaml') down --remove-orphans } }
      $ids3 = @((Invoke-Docker ps -a -q --filter "label=org.traefik-proxy.test=$fx").Output | Where-Object { $_ })
      if ($ids3.Count) { $null = Invoke-Docker @(@('rm', '-f') + $ids3) }
      $null = Invoke-Docker network rm "$stack-proxy"
      $engineAfter = & $snap
      $diff = @($engineBefore.Keys | Where-Object { $engineAfter[$_] -ne $engineBefore[$_] })
      Test-Condition 'teardown: every other container kept its ID, start time and state' ($diff.Count -eq 0) ($diff -join ', ')
      Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
      $left = @(@(Complete-TestRun $stack) + @(Complete-TestRun $fx))
      Test-Condition 'teardown: no disposable container, network or folder is left' ($left.Count -eq 0) ($left -join ', ')
    }
  }
}

# --- Part 4: a real installation, read-only ---------------------------------------------------------------------------------
if ($LiveReadOnly) {
  if (-not (Test-Path -LiteralPath (Join-Path $LivePath '.env'))) { Add-Result 'SKIP' 'live read-only' "$LivePath is not an installation" }
  else {
    $files = { Get-ChildItem -LiteralPath $LivePath -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch '\\(logs|cache)\\' } | ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$($_.Length)" } }
    $conts = { (Invoke-Docker ps -a --format '{{.Names}} {{.ID}} {{.State}}').Output | Sort-Object }
    $f0 = & $files; $c0 = & $conts
    $out = Join-Path ([IO.Path]::GetTempPath()) ("tpm-ast-live-" + [Guid]::NewGuid().ToString('N').Substring(0, 6))
    $harness = Join-Path $out 'harness.ps1'
    New-Item -ItemType Directory -Force -Path $out | Out-Null
    # Loads webui.ps1's modules and function definitions without starting the server, then calls Get-HealthData.
    [IO.File]::WriteAllText($harness, @'
param([string]$Repo, [string]$InstallPath, [string]$Out)
$ErrorActionPreference = 'Stop'; Set-StrictMode -Version 2.0
$here = $Repo; $CatalogDir = Join-Path $Repo 'catalog'; $ProjectsRoot = Join-Path $env:USERPROFILE '.docker\projects'; $StateFile = Join-Path $Out 'unused.json'
$src = Join-Path $Repo 'webui.ps1'; $t = $null; $e = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($src, [ref]$t, [ref]$e)
foreach ($line in [IO.File]::ReadAllLines($src)) { if ($line -match "^Import-Module \(Join-Path \`$here '(lib\\[A-Za-z]+\.psm1)'\)") { Import-Module (Join-Path $Repo $Matches[1]) -Force -DisableNameChecking -Global } }
Set-CloudflareApiBase ''
foreach ($f in $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] }) { . ([scriptblock]::Create($f.Extent.Text)) }
$keep = @{ here = $here; CatalogDir = $CatalogDir; InstallPath = $InstallPath; StateFile = $StateFile; ProjectsRoot = $ProjectsRoot }
foreach ($a in $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.AssignmentStatementAst] }) { try { . ([scriptblock]::Create($a.Extent.Text)) } catch { } }
foreach ($k in $keep.Keys) { Set-Variable -Name $k -Value $keep[$k] }
$State = @{ Sessions = @{}; Plans = @{}; ManagerSnapshots = @{}; Chosen = $true }
[IO.File]::WriteAllText((Join-Path $Out 'health.json'), ((Get-HealthData $true) | ConvertTo-Json -Depth 12))
[IO.File]::WriteAllText((Join-Path $Out 'infrastructure.json'), ((Get-InfrastructureData) | ConvertTo-Json -Depth 12))
'@)
    $r = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $harness -Repo $repo -InstallPath $LivePath -Out $out 2>&1
    $f1 = & $files; $c1 = & $conts
    if (-not (Test-Path (Join-Path $out 'health.json'))) { Add-Result 'FAIL' 'live read-only: health data' (@($r) -join ' ') }
    else {
      $lh = [IO.File]::ReadAllText((Join-Path $out 'health.json')) | ConvertFrom-Json
      $li = [IO.File]::ReadAllText((Join-Path $out 'infrastructure.json')) | ConvertFrom-Json
      $appHop = @($li.components | Where-Object { $_.id -eq 'app' })[0]
      Write-Host "  live: core $($lh.core.state); counts $($lh.counts | ConvertTo-Json -Compress)"
      foreach ($a in $lh.applications) { Write-Host ("  live: {0,-24} {1,-20} {2}" -f $a.name, $a.status.key, $a.kind) }
      $stoppedNames = @($lh.applications | Where-Object { $_.bucket -eq 'stopped' } | ForEach-Object { $_.name })
      Test-Condition 'live: stopped optional applications are classified (neutral) and never counted as problems' (@($lh.applications | Where-Object { $_.bucket -eq 'stopped' -and $_.status.tone -eq 'err' }).Count -eq 0) ($stoppedNames -join ', ')
      Test-Condition 'live: the Explorer application hop has no false evidence from stopped applications' (@($appHop.evidence | Where-Object { $_.ok -eq $false -and $_.text -match 'stopped|exited|NOT attached' -and $_.text -notmatch 'running but' }).Count -eq 0) (@($appHop.evidence | Where-Object { $_.ok -eq $false } | ForEach-Object { $_.text }) -join ' | ')
      Test-Condition 'live: the core state comes from core components only' ((@($lh.core.components | ForEach-Object { $_.id }) -join ',') -eq 'manager,docker,traefik,socket-proxy,cloudflared') ''
    }
    Test-Condition 'live: no file of the installation and no container changed' (@(Compare-Object @($f0) @($f1)).Count -eq 0 -and @(Compare-Object @($c0) @($c1)).Count -eq 0) "files $(@(Compare-Object @($f0) @($f1)).Count) containers $(@(Compare-Object @($c0) @($c1)).Count)"
    Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
  }
}

$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$skip = @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count
Write-Host ''
Write-Host "Test-AppStatus: $pass passed, $fail failed, $skip skipped" -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $(if ($fail) { 1 } else { 0 })

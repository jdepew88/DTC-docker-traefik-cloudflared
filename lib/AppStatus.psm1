Set-StrictMode -Version 2.0

# Health of a deployment in separate layers, so that an optional application being stopped never reads as a broken DTC:
#
#   core          what DTC itself needs: the Docker engine, Traefik, the restricted Docker socket proxy, cloudflared (only
#                 when Cloudflare Tunnel is used) and this manager. Only this layer sets the infrastructure status.
#   subsystems    optional integrations (authentik sign-in, Cloudflare Access, container managers). A failure here is
#                 reported for the routes that depend on it, never as a failure of DTC.
#   applications  installed applications (DTC-managed, other Docker apps with a route or a registry record, Windows-host
#                 and LAN services). Their runtime state is reported next to the operational preference the user chose
#                 (on demand, always running, external, disabled). Stopped is a normal state.
#
# An application is "failed" only with evidence: out-of-memory termination, an error exit code, a dead container,
# repeated restarts, an unhealthy health check, or an unexpected stop of an application the user marked "always
# running". Exit codes 0, 137 (SIGKILL: `docker stop` after its grace period, Docker Desktop shutting down) and 143
# (SIGTERM) are stops; nothing claims who stopped it unless Docker's event log says so.
#
# Pure functions take facts collected elsewhere (docker inspect, docker events, the stored configuration) and are
# unit-tested with fixtures. The few adapters at the end only read: one `docker events` query with --until (it returns
# at once) and TCP connects to external services. Nothing here starts, stops, restarts or reconfigures anything.

$script:Dash = [string][char]0x2014
$script:Preferences = [ordered]@{
  'on-demand'      = 'On demand: started when needed; being stopped is normal.'
  'always-running' = 'Always running: expected to stay available; an unexpected stop is reported as an application alert.'
  'external'       = 'Manual or externally managed: DTC observes it but does not control its lifecycle.'
  'disabled'       = 'Disabled: intentionally inactive; not monitored.'
}
# key -> tone (ok, live, info, neutral, warn, err), label. Tones: ok = verified healthy, live = running but not verified,
# neutral = stopped / not checked (never red), warn = needs attention, err = failed with evidence.
$script:States = [ordered]@{
  'running-healthy'      = @('ok', "Running $($script:Dash) healthy")
  'running-unchecked'    = @('live', "Running $($script:Dash) health not checked")
  'running-unhealthy'    = @('err', "Running $($script:Dash) unhealthy")
  'partial'              = @('warn', 'Partially running')
  'unreachable'          = @('err', "Running $($script:Dash) not reachable by Traefik")
  'starting'             = @('info', 'Starting')
  'stopping'             = @('info', 'Stopping')
  'stopped'              = @('neutral', 'Stopped')
  'not-started'          = @('neutral', 'Not started')
  'paused'               = @('neutral', 'Paused')
  'restarting'           = @('warn', 'Restarting')
  'failed'               = @('err', 'Failed')
  'missing'              = @('warn', 'Missing')
  'disabled'             = @('neutral', 'Disabled')
  'external-available'   = @('ok', "External $($script:Dash) available")
  'external-unavailable' = @('warn', "External $($script:Dash) unavailable")
  'external-not-checked' = @('neutral', "External $($script:Dash) not checked")
  'unknown'              = @('neutral', 'Unknown')
}
# Exit codes of a requested stop: 0 (clean exit), 137 (SIGKILL after the stop grace period, or Docker Desktop quitting),
# 143 (SIGTERM).
$script:StopCodes = @(0, 137, 143)
# Restarts at or above this count while restarting = a restart loop.
$script:RestartLoop = 3

function Get-AsProp($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] } else { return $Default } }
  $p = $Object.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value) { return $p.Value }
  return $Default
}

function Get-AppStatusStates { return $script:States }
function Get-AppPreferenceNames { return @($script:Preferences.Keys) }
function Get-AppPreferenceText([string]$Preference) { if ($script:Preferences.Contains($Preference)) { return $script:Preferences[$Preference] } else { return '' } }

function New-AppState([string]$Key, [string]$Reason = '', [string[]]$Evidence = @(), [string]$Tone = '') {
  $s = $script:States[$Key]
  if (-not $s) { throw "Unknown application state '$Key'." }
  return [ordered]@{ key = $Key; tone = $(if ($Tone) { $Tone } else { $s[0] }); label = $s[1]; reason = $Reason; evidence = @($Evidence | Where-Object { $_ }); alert = $false }
}

# Pure: the newest stop-related Docker events of one container, from Get-ContainerLifecycleEvents. Returns
# { stopRequested; oom; lastDie; lastStop } where stopRequested means a stop / kill event came shortly before the last die.
function Get-StopEvidence([object[]]$Events) {
  $evs = @($Events | Where-Object { $_ } | Sort-Object { [double](Get-AsProp $_ 'time' 0) })
  $out = [ordered]@{ known = ($evs.Count -gt 0); stopRequested = $false; oom = $false; lastDie = $null; lastRequest = $null }
  $die = @($evs | Where-Object { $_.action -eq 'die' } | Select-Object -Last 1)
  if ($die.Count) {
    $out.lastDie = $die[0]
    $dt = [double]$die[0].time
    # A stop or kill request at most 5 minutes before the die (docker stop waits 10 s by default, compose up to its timeout).
    $req = @($evs | Where-Object { $_.action -in 'stop', 'kill' -and [double]$_.time -le ($dt + 1) -and [double]$_.time -ge ($dt - 300) } | Select-Object -Last 1)
    if ($req.Count) { $out.stopRequested = $true; $out.lastRequest = $req[0] }
    $out.oom = [bool](@($evs | Where-Object { $_.action -eq 'oom' -and [double]$_.time -le ($dt + 1) -and [double]$_.time -ge ($dt - 300) }).Count)
  } else {
    $out.oom = [bool](@($evs | Where-Object { $_.action -eq 'oom' }).Count)
  }
  return $out
}

# Pure: the runtime state of one container. $Fact from ConvertFrom-ContainerInspect (or $null when the container does
# not exist); $Preference one of Get-AppPreferenceNames; $Events this container's lifecycle events (may be empty: Docker
# keeps only recent events in memory, so their absence proves nothing).
function Get-ContainerRuntimeState($Fact, [string]$Preference = 'on-demand', [object[]]$Events = @()) {
  if ($null -eq $Fact) { return New-AppState 'missing' 'No container with this name exists (removed or renamed outside DTC).' }
  $name = [string](Get-AsProp $Fact 'name' '')
  $state = [string](Get-AsProp $Fact 'state' '')
  $code = [int](Get-AsProp $Fact 'exitCode' 0)
  $health = [string](Get-AsProp $Fact 'health' '')
  $restarts = [int](Get-AsProp $Fact 'restartCount' 0)
  $finished = [string](Get-AsProp $Fact 'finishedAt' '')
  if ($finished -like '0001-*') { $finished = '' }
  $ev = Get-StopEvidence $Events
  $ending = $(if ($finished) { " at $finished" } else { '' })
  switch ($state) {
    'created' { return New-AppState 'not-started' 'The container exists but was never started.' }
    'paused' { return New-AppState 'paused' 'Paused (its processes are frozen; it keeps its memory).' }
    'removing' { return New-AppState 'stopping' 'Docker is removing the container.' }
    'restarting' {
      if ($restarts -ge $script:RestartLoop) { return New-AppState 'failed' "Docker keeps restarting it: $restarts restart(s), last exit code $code." @("restartCount=$restarts", "exitCode=$code") }
      return New-AppState 'restarting' "Docker is restarting it (exit code $code, $restarts restart(s) so far)." @("restartCount=$restarts")
    }
    'running' {
      if ($health -eq 'healthy') { return New-AppState 'running-healthy' 'Its own health check passes.' @('health=healthy') }
      if ($health -eq 'unhealthy') { return New-AppState 'running-unhealthy' 'It runs, but its own health check fails.' @('health=unhealthy') }
      if ($health -eq 'starting') { return New-AppState 'starting' 'Started; its health check has not passed yet.' @('health=starting') }
      return New-AppState 'running-unchecked' 'It runs. It has no health check of its own, so readiness is not verified.'
    }
  }
  if ($state -notin 'exited', 'dead') { return New-AppState 'unknown' "Docker reports the state '$state'." @("state=$state") }
  # Exited or dead: decide only from evidence.
  if ([bool](Get-AsProp $Fact 'oomKilled' $false) -or $ev.oom) {
    return New-AppState 'failed' "Terminated because it ran out of memory$ending." @('oomKilled=true', "exitCode=$code")
  }
  if ($state -eq 'dead') { return New-AppState 'failed' "Docker marks the container dead (it could not be stopped or removed cleanly)$(if ([string](Get-AsProp $Fact 'error' '')) { ": $([string]$Fact.error)" })." @('state=dead') }
  $evidence = @("exitCode=$code")
  if ($ev.stopRequested) { $evidence += "event=$($ev.lastRequest.action)" }
  if ($script:StopCodes -contains $code -or $ev.stopRequested) {
    $why = $(if ($ev.stopRequested) { "A stop request was recorded by Docker (Docker Desktop, DTC, docker stop or Compose) before it exited with code $code$ending." }
      elseif ($code -eq 0) { "Exited with code 0$ending. Docker's recent events do not say who stopped it." }
      elseif ($code -eq 137) { "Ended by SIGKILL (code 137)${ending}: what docker stop sends after its grace period and what Docker Desktop does when it quits. It was not marked out of memory." }
      else { "Ended by SIGTERM (code 143)$ending, a normal stop request." })
    if ($Preference -eq 'always-running') {
      if (-not $ev.stopRequested -and $ev.known) {
        $s = New-AppState 'failed' "It is marked Always running and stopped without a recorded stop request. $why" ($evidence + 'preference=always-running')
        $s.alert = $true; return $s
      }
      $s = New-AppState 'stopped' "It is marked Always running but is stopped. $why" ($evidence + 'preference=always-running') 'warn'
      $s.alert = $true; return $s
    }
    return New-AppState 'stopped' $why $evidence
  }
  # Exit codes during a bulk stop (Docker Desktop quitting, the PC shutting down, a stack stopped) are not crashes: many
  # programs exit with their own code when signalled. Several containers ending within the same minute is the evidence.
  $peers = [int](Get-AsProp $Fact 'stoppedTogether' 0)
  if ($peers -ge 3) {
    $s = New-AppState 'stopped' "Exited with code $code$ending, within a minute of $peers other container(s): a bulk stop (Docker Desktop quitting, a shutdown or a stack stop), not treated as a crash." ($evidence + "stoppedTogether=$peers") $(if ($Preference -eq 'always-running') { 'warn' } else { '' })
    $s.alert = ($Preference -eq 'always-running'); return $s
  }
  $s = New-AppState 'failed' "Exited with code $code$ending without a stop request: an error exit. See its logs." $evidence
  $s.alert = ($Preference -eq 'always-running')
  return $s
}

# Pure: adds stoppedTogether (how many OTHER containers ended cleanly - exit 0, 137 or 143, not out of memory - within
# $WindowSeconds of it) to every exited container fact. Three or more is the evidence of a bulk stop (Docker Desktop
# quitting, a shutdown): one other stop nearby proves nothing. Facts are changed in place and returned.
function Add-BulkStopContext([object[]]$Facts, [int]$WindowSeconds = 60) {
  $times = @(foreach ($f in @($Facts | Where-Object { $_ })) {
      $t = [string](Get-AsProp $f 'finishedAt' ''); $d = [DateTime]::MinValue
      if ([string](Get-AsProp $f 'state' '') -in 'exited', 'dead' -and $t -and $t -notlike '0001-*' -and [DateTime]::TryParse($t, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$d)) { [pscustomobject]@{ fact = $f; at = $d } }
    })
  foreach ($x in $times) {
    $n = @($times | Where-Object { $_ -ne $x -and [Math]::Abs(($_.at - $x.at).TotalSeconds) -le $WindowSeconds -and [int](Get-AsProp $_.fact 'exitCode' 0) -in $script:StopCodes -and -not [bool](Get-AsProp $_.fact 'oomKilled' $false) }).Count
    if ($x.fact -is [System.Collections.IDictionary]) { $x.fact['stoppedTogether'] = $n } else { $x.fact | Add-Member -NotePropertyName stoppedTogether -NotePropertyValue $n -Force }
  }
  return $Facts
}

# Pure: one application from its containers. $Members: facts of its containers; $Primary: the container its route or
# manifest points at (the one users reach); $Roles: optional map service -> lifecycle ('run-once' jobs are not part of
# the runtime state unless they failed); $EventsByName: name -> events. Disabled preference short-circuits.
function Get-ApplicationRuntimeState {
  param([object[]]$Members = @(), [string]$Primary = '', $Roles = $null, [string]$Preference = 'on-demand', $EventsByName = $null, [switch]$Prepared, [string]$PrimaryMissingName = '')
  if ($Preference -eq 'disabled') { return New-AppState 'disabled' 'Marked Disabled: intentionally inactive and not monitored.' }
  $ms = @($Members | Where-Object { $_ -and -not [bool](Get-AsProp $_ 'oneoff' $false) })
  if (-not $ms.Count) {
    if ($Prepared) { return New-AppState 'not-started' 'Installed and prepared; its containers are created on the first start.' }
    if ($PrimaryMissingName) { return New-AppState 'missing' "No container named $PrimaryMissingName exists (removed or renamed outside DTC)." }
    return New-AppState 'missing' 'None of its containers exist (removed outside DTC, or never created).'
  }
  $parts = @(foreach ($m in $ms) {
      $svc = [string](Get-AsProp $m 'service' '')
      $life = $(if ($Roles -and $svc -and (Get-AsProp $Roles $svc '')) { [string](Get-AsProp $Roles $svc '') } else { 'unknown' })
      $events = @(if ($EventsByName) { Get-AsProp $EventsByName ([string]$m.name) @() })
      [ordered]@{ name = [string]$m.name; service = $svc; lifecycle = $life; primary = ([string]$m.name -eq $Primary); status = (Get-ContainerRuntimeState $m $Preference $events) }
    })
  # One-time jobs: only a failed job counts (an init job that completed with code 0 is not a stopped service).
  $jobs = @($parts | Where-Object { $_.lifecycle -eq 'run-once' })
  $failedJobs = @($jobs | Where-Object { $_.status.key -eq 'failed' -or ([string]$_.status.key -eq 'stopped' -and ($_.status.evidence -notcontains 'exitCode=0')) })
  $svcs = @($parts | Where-Object { $_.lifecycle -ne 'run-once' })
  if (-not $svcs.Count) { $svcs = $parts }
  $prim = @($svcs | Where-Object { $_.primary })
  if (-not $prim.Count) { $prim = @($svcs[0]) }
  $p = $prim[0]
  $others = @($svcs | Where-Object { -not $_.primary -and $_.name -ne $p.name })
  $keys = @($svcs | ForEach-Object { $_.status.key })
  $up = @($svcs | Where-Object { $_.status.key -in 'running-healthy', 'running-unchecked', 'running-unhealthy', 'starting' })
  $evidence = @($svcs | ForEach-Object { "$($_.name): $($_.status.label)" })
  $failed = @($svcs | Where-Object { $_.status.key -eq 'failed' })
  if ($failed.Count) {
    $s = New-AppState 'failed' "$($failed[0].name): $($failed[0].status.reason)" $evidence
    $s.alert = [bool](@($failed | Where-Object { $_.status.alert }).Count) -or $Preference -eq 'always-running'; return $s
  }
  if ($failedJobs.Count) { return New-AppState 'failed' "Setup job $($failedJobs[0].name) failed: $($failedJobs[0].status.reason)" $evidence }
  if ($keys -contains 'running-unhealthy') { $u = @($svcs | Where-Object { $_.status.key -eq 'running-unhealthy' })[0]; return New-AppState 'running-unhealthy' "$($u.name): its health check fails." $evidence }
  if ($keys -contains 'restarting') { return New-AppState 'restarting' (@($svcs | Where-Object { $_.status.key -eq 'restarting' })[0].status.reason) $evidence }
  if ($keys -contains 'stopping') { return New-AppState 'stopping' 'Docker is stopping or removing a container of this application.' $evidence }
  $pk = [string]$p.status.key
  if ($pk -in 'stopped', 'not-started', 'paused') {
    if (-not $up.Count) {
      $s = New-AppState $pk $p.status.reason $evidence $p.status.tone; $s.alert = [bool]$p.status.alert; return $s
    }
    # The part users reach is stopped while supporting services still run (e.g. the database): stopped, not failed.
    $s = New-AppState $pk "$($p.status.reason) $($up.Count) supporting service(s) still run: $(($up | ForEach-Object { $_.name }) -join ', ')." $evidence $p.status.tone
    $s.alert = [bool]$p.status.alert; return $s
  }
  if ($pk -eq 'missing') { return New-AppState 'missing' $p.status.reason $evidence }
  # The main container runs.
  $down = @($others | Where-Object { $_.status.key -in 'stopped', 'not-started', 'paused', 'missing' })
  if ($down.Count) { return New-AppState 'partial' "$($p.name) runs, but $(($down | ForEach-Object { "$($_.name) ($($_.status.label.ToLowerInvariant()))" }) -join ', ') $(if ($down.Count -eq 1) { 'does' } else { 'do' }) not." $evidence }
  if ($keys -contains 'starting') { return New-AppState 'starting' 'A health check has not passed yet.' $evidence }
  if ($pk -eq 'running-healthy' -and -not @($svcs | Where-Object { $_.status.key -ne 'running-healthy' -and $_.status.key -ne 'running-unchecked' }).Count) {
    return New-AppState 'running-healthy' $(if (@($svcs | Where-Object { $_.status.key -eq 'running-unchecked' }).Count) { 'The main container passes its health check; some supporting containers have none.' } else { 'Every container passes its own health check.' }) $evidence
  }
  return New-AppState 'running-unchecked' $p.status.reason $evidence
}

# Pure: an external service (Windows host, LAN, connected endpoint) from an optional reachability probe
# { performed; ok; detail }.
function Get-ExternalRuntimeState($Probe, [string]$Preference = 'external') {
  if ($Preference -eq 'disabled') { return New-AppState 'disabled' 'Marked Disabled: intentionally inactive and not checked.' }
  if (-not $Probe -or -not [bool](Get-AsProp $Probe 'performed' $false)) { return New-AppState 'external-not-checked' $(if ($Probe -and (Get-AsProp $Probe 'detail' '')) { [string]$Probe.detail } else { 'Runs outside Docker; its availability was not checked.' }) }
  if ([bool](Get-AsProp $Probe 'ok' $false)) { return New-AppState 'external-available' ([string](Get-AsProp $Probe 'detail' 'Its port accepts connections.')) }
  $s = New-AppState 'external-unavailable' ([string](Get-AsProp $Probe 'detail' 'Its port does not accept connections.'))
  $s.alert = ($Preference -eq 'always-running')
  return $s
}

# Pure: network evidence of a Docker application. Configured membership comes from the route (it needs the shared
# proxy network); active attachment only exists while the container runs. A stopped container is "not applicable",
# never a network failure.
function Get-ApplicationNetworkState($PrimaryFact, [bool]$NeedsProxyNetwork, [string]$ProxyNetwork) {
  $out = [ordered]@{ configured = $(if ($NeedsProxyNetwork) { @($ProxyNetwork) } else { @() }); attached = @(); active = 'not-applicable'; text = '' }
  if (-not $PrimaryFact) { $out.text = 'No container: network not checked.'; return $out }
  $out.attached = @(@(Get-AsProp $PrimaryFact 'networks' @()) | ForEach-Object { [string](Get-AsProp $_ 'name' '') } | Where-Object { $_ })
  if ([string](Get-AsProp $PrimaryFact 'state' '') -ne 'running') { $out.text = 'Not running: active network connectivity is checked once it starts.'; return $out }
  if (-not $NeedsProxyNetwork) { $out.active = 'not-required'; $out.text = 'No route needs the shared network.'; return $out }
  $on = $out.attached -contains $ProxyNetwork
  $out.active = $(if ($on) { 'attached' } else { 'missing' })
  $out.text = $(if ($on) { "Attached to '$ProxyNetwork'; Traefik can reach it." } else { "Running but NOT attached to '$ProxyNetwork': Traefik cannot reach it (an application configuration problem)." })
  return $out
}

# Pure: a running application whose route needs the shared network but that is not attached to it is an application
# configuration problem ("unreachable"); every other combination keeps the runtime state.
function Merge-NetworkState($State, $Network) {
  if ($State -and $Network -and [string](Get-AsProp $Network 'active' '') -eq 'missing' -and [string]$State.key -in 'running-healthy', 'running-unchecked', 'starting', 'partial') {
    $s = New-AppState 'unreachable' ([string]$Network.text) (@($State.evidence) + 'network=missing')
    $s.alert = [bool]$State.alert; return $s
  }
  return $State
}

# group: 'foundation' for the three products a deployment is built on (Docker, Traefik, cloudflared), 'supporting' for
# components that only serve one of them (the socket proxy serves Traefik), 'manager' for this website.
$script:CoreGroups = @{ docker = 'foundation'; traefik = 'foundation'; cloudflared = 'foundation'; 'socket-proxy' = 'supporting'; manager = 'manager' }
function New-CoreComponent([string]$Id, [string]$Label, [string]$State, [string]$Detail, [bool]$Required = $true) {
  $tone = @{ ok = 'ok'; running = 'live'; warning = 'warn'; failed = 'err'; disabled = 'neutral'; unknown = 'neutral' }[$State]
  $group = $(if ($script:CoreGroups.ContainsKey($Id)) { $script:CoreGroups[$Id] } else { 'supporting' })
  return [ordered]@{ id = $Id; label = $Label; state = $State; tone = $tone; detail = $Detail; required = $Required; group = $group }
}

# Pure: core infrastructure. $Facts: { installed; mode ('tunnel'|'local'); docker {EngineRunning}; containers (role ->
# {Name, Exists, State, Health}); traefikApi (bool); tunnel ({status, connections, error} or $null) }.
# Overall: failed if any required component failed, warning if any warned, ok otherwise. Applications never enter.
function Get-CoreInfrastructureState($Facts) {
  $installed = [bool](Get-AsProp $Facts 'installed' $false)
  $tunnelMode = [string](Get-AsProp $Facts 'mode' 'local') -eq 'tunnel'
  $engine = [bool](Get-AsProp (Get-AsProp $Facts 'docker' $null) 'EngineRunning' $false)
  $cs = Get-AsProp $Facts 'containers' @{}
  $items = New-Object System.Collections.ArrayList
  $null = $items.Add((New-CoreComponent 'manager' 'DTC Manager' 'running' 'This website answers (127.0.0.1 only).'))
  $null = $items.Add((New-CoreComponent 'docker' 'Docker engine' $(if ($engine) { 'ok' } else { 'failed' }) $(if ($engine) { 'The Docker engine answers.' } else { 'The Docker engine is not reachable: start Docker Desktop.' })))
  $container = {
    param([string]$Role, [string]$Label, [bool]$Required, [string]$OffText)
    if (-not $Required) { return (New-CoreComponent $Role $Label 'disabled' $OffText $false) }
    if (-not $installed) { return (New-CoreComponent $Role $Label 'unknown' 'Not installed yet.') }
    if (-not $engine) { return (New-CoreComponent $Role $Label 'unknown' 'Not checked: the Docker engine is not reachable.') }
    $c = Get-AsProp $cs $Role $null
    if (-not $c -or -not [bool](Get-AsProp $c 'Exists' $false)) { return (New-CoreComponent $Role $Label 'failed' "Its container $(Get-AsProp $c 'Name' '') does not exist.") }
    $st = [string](Get-AsProp $c 'State' ''); $h = [string](Get-AsProp $c 'Health' '')
    if ($st -ne 'running') { return (New-CoreComponent $Role $Label 'failed' "$(Get-AsProp $c 'Name' '') is $st.") }
    if ($h -eq 'unhealthy') { return (New-CoreComponent $Role $Label 'failed' "$(Get-AsProp $c 'Name' '') runs but its health check fails.") }
    if ($h -eq 'starting') { return (New-CoreComponent $Role $Label 'warning' "$(Get-AsProp $c 'Name' '') is starting.") }
    return (New-CoreComponent $Role $Label $(if ($h -eq 'healthy') { 'ok' } else { 'running' }) "$(Get-AsProp $c 'Name' '') is running$(if ($h) { " ($h)" }).")
  }
  $t = & $container 'traefik' 'Traefik' $true ''
  if ($t.state -in 'ok', 'running' -and -not [bool](Get-AsProp $Facts 'traefikApi' $false)) { $t = New-CoreComponent 'traefik' 'Traefik' 'failed' 'The container runs but its API does not answer.' }
  elseif ($t.state -in 'ok', 'running') { $t = New-CoreComponent 'traefik' 'Traefik' 'ok' 'Running; its API answers.' }
  $null = $items.Add($t)
  $null = $items.Add((& $container 'socket-proxy' 'Docker socket proxy' $true ''))
  $cfd = & $container 'cloudflared' 'Cloudflare Tunnel (cloudflared)' $tunnelMode 'Not used: this deployment is local only.'
  if ($tunnelMode -and $cfd.state -in 'ok', 'running') {
    $tn = Get-AsProp $Facts 'tunnel' $null
    if ($tn -and -not [string](Get-AsProp $tn 'error' '')) {
      $conns = [int](Get-AsProp $tn 'connections' 0)
      if ([string](Get-AsProp $tn 'status' '') -eq 'healthy' -or $conns -gt 0) { $cfd = New-CoreComponent 'cloudflared' $cfd.label 'ok' "Connected: Cloudflare reports $conns connection(s)." }
      else { $cfd = New-CoreComponent 'cloudflared' $cfd.label 'failed' "The container runs, but Cloudflare reports the tunnel as '$(Get-AsProp $tn 'status' '')' with no connection." }
    } elseif ($tn) { $cfd.detail += " Cloudflare was not reachable: $([string]$tn.error)" }
    else { $cfd.detail += ' Cloudflare was not asked (automation is not connected).' }
  }
  $null = $items.Add($cfd)
  $arr = $items.ToArray()
  $req = @($arr | Where-Object { $_.required })
  $overall = $(if (@($req | Where-Object { $_.state -eq 'failed' }).Count) { 'failed' } elseif (@($req | Where-Object { $_.state -eq 'warning' }).Count) { 'warning' } elseif (@($req | Where-Object { $_.state -eq 'unknown' }).Count) { 'unknown' } else { 'ok' })
  $bad = @($req | Where-Object { $_.state -in 'failed', 'warning' })
  return [ordered]@{ state = $overall; tone = @{ ok = 'ok'; warning = 'warn'; failed = 'err'; unknown = 'neutral' }[$overall]
    label = @{ ok = 'Healthy'; warning = 'Needs attention'; failed = 'Problem'; unknown = 'Not checked' }[$overall]
    summary = $(if ($bad.Count) { ($bad | ForEach-Object { "$($_.label): $($_.detail)" }) -join ' ' } elseif ($overall -eq 'ok') { 'Every component DTC needs is running.' } else { 'Some components could not be checked.' })
    components = $arr }
}

# Pure: optional subsystems. $Facts: { protectedRoutes (names); identity { server {state, health, onProxyNetwork} };
# accessRoutes (names); managers (container-manager list) }.
function Get-SubsystemStates($Facts) {
  $out = New-Object System.Collections.ArrayList
  $protected = @(Get-AsProp $Facts 'protectedRoutes' @())
  $srv = Get-AsProp (Get-AsProp $Facts 'identity' $null) 'server' $null
  if ($protected.Count -or $srv) {
    $state = 'ok'; $detail = ''
    if (-not $srv) { $state = $(if ($protected.Count) { 'failed' } else { 'disabled' }); $detail = 'No authentik server container is recorded.' }
    elseif ([string](Get-AsProp $srv 'state' '') -ne 'running') { $state = $(if ($protected.Count) { 'failed' } else { 'warning' }); $detail = "authentik ($([string]$srv.name)) is $([string]$srv.state)." }
    elseif ([string](Get-AsProp $srv 'health' '') -eq 'unhealthy') { $state = 'failed'; $detail = 'authentik runs but its health check fails.' }
    elseif (-not [bool](Get-AsProp $srv 'onProxyNetwork' $false)) { $state = 'failed'; $detail = 'authentik is not on the shared network, so Traefik cannot ask it.' }
    else { $detail = "authentik ($([string]$srv.name)) is running." }
    $impact = $(if ($protected.Count -and $state -eq 'failed') { "Protected routes refuse every request until it works: $($protected -join ', '). Other routes are not affected." } elseif ($protected.Count) { "Protects $($protected.Count) route(s): $($protected -join ', ')." } else { 'No route uses it.' })
    $null = $out.Add([ordered]@{ id = 'authentik'; label = 'authentik sign-in'; state = $state; tone = @{ ok = 'ok'; warning = 'warn'; failed = 'err'; disabled = 'neutral' }[$state]; detail = $detail; impact = $impact; dependents = $protected })
  }
  $access = @(Get-AsProp $Facts 'accessRoutes' @())
  if ($access.Count) { $null = $out.Add([ordered]@{ id = 'cloudflare-access'; label = 'Cloudflare Access'; state = 'unknown'; tone = 'neutral'; detail = 'Checked per route (Check health).'; impact = "Protects $($access.Count) route(s)."; dependents = $access }) }
  foreach ($m in @(Get-AsProp $Facts 'managers' @())) {
    $null = $out.Add([ordered]@{ id = "manager-$([string]$m.kind)"; label = $(if ($m.kind -eq 'portainer') { 'Portainer' } elseif ($m.kind -eq 'arcane') { 'Arcane' } else { [string]$m.kind }); state = $(if ([string](Get-AsProp $m 'state' 'running') -eq 'running') { 'ok' } else { 'disabled' }); tone = $(if ([string](Get-AsProp $m 'state' 'running') -eq 'running') { 'ok' } else { 'neutral' })
        detail = $(if ([string](Get-AsProp $m 'state' 'running') -eq 'running') { "Container manager at $([string](Get-AsProp $m 'url' ''))." } else { 'Container manager, stopped.' }); impact = 'Optional: DTC never needs it.'; dependents = @() })
  }
  return $out.ToArray()
}

# Pure: counts of the application overview. Buckets: running (healthy, unchecked, partial), stopped (stopped, not
# started, paused, disabled), starting (starting, stopping, restarting), problem (failed, unhealthy, missing, alerts),
# external (every external state), notChecked (unknown, external not checked).
function Get-ApplicationBucket($State) {
  $k = [string](Get-AsProp $State 'key' '')
  # An application alert (marked Always running, but not running / not reachable) is a problem whatever its kind.
  if ($k -in 'failed', 'running-unhealthy', 'unreachable', 'missing' -or [bool](Get-AsProp $State 'alert' $false)) { return 'problem' }
  if ($k -like 'external-*') { return 'external' }
  if ($k -in 'running-healthy', 'running-unchecked', 'partial') { return 'running' }
  if ($k -in 'starting', 'stopping', 'restarting') { return 'starting' }
  if ($k -in 'stopped', 'not-started', 'paused', 'disabled') { return 'stopped' }
  return 'notChecked'
}

function Get-ApplicationCounts([object[]]$Apps) {
  $c = [ordered]@{ total = 0; running = 0; stopped = 0; starting = 0; problem = 0; external = 0; notChecked = 0; externalAvailable = 0; externalUnavailable = 0; externalNotChecked = 0; alerts = 0 }
  foreach ($a in @($Apps | Where-Object { $_ })) {
    $c.total++
    $st = Get-AsProp $a 'status' $null
    $b = Get-ApplicationBucket $st
    $c[$b]++
    $k = [string](Get-AsProp $st 'key' '')
    if ($k -eq 'external-available') { $c.externalAvailable++ } elseif ($k -eq 'external-unavailable') { $c.externalUnavailable++ } elseif ($k -eq 'external-not-checked') { $c.externalNotChecked++ }
    if ([bool](Get-AsProp $st 'alert' $false)) { $c.alerts++ }
  }
  return $c
}

# Pure: the whole picture. The infrastructure state is the core state, unchanged by subsystems or applications.
function Get-HealthSummary($Core, [object[]]$Subsystems = @(), [object[]]$Apps = @()) {
  $counts = Get-ApplicationCounts $Apps
  $subBad = @($Subsystems | Where-Object { $_.state -eq 'failed' })
  $notes = @()
  if ($subBad.Count) { $notes += ($subBad | ForEach-Object { "$($_.label): $($_.detail) $($_.impact)" }) }
  if ($counts.problem) { $notes += "$($counts.problem) application(s) need attention." }
  return [ordered]@{ infrastructure = [ordered]@{ state = $Core.state; tone = $Core.tone; label = $Core.label; summary = $Core.summary }
    subsystems = [ordered]@{ state = $(if ($subBad.Count) { 'warning' } else { 'ok' }); failed = @($subBad | ForEach-Object { $_.id }) }
    applications = $counts; notes = $notes }
}

# --- Operational preferences (config\app-preferences.json) -----------------------------------------------------------
# Absent file = every application uses its default (on demand; external for services outside Docker). Nothing existing
# is reinterpreted: an enabled route does not mean "always running".

function Get-AppPreferencesPath($Settings) { return (Join-Path $Settings.InstallPath 'config\app-preferences.json') }

function Read-AppPreferences($Settings) {
  $p = Get-AppPreferencesPath $Settings
  $out = [ordered]@{ version = 1; apps = [ordered]@{} }
  if (-not (Test-Path -LiteralPath $p)) { return $out }
  try { $j = [IO.File]::ReadAllText($p) | ConvertFrom-Json } catch { throw "config\app-preferences.json is not valid JSON: $($_.Exception.Message)" }
  $apps = Get-AsProp $j 'apps' $null
  if ($apps) { foreach ($x in $apps.PSObject.Properties) { $pref = [string](Get-AsProp $x.Value 'preference' ''); if ($script:Preferences.Contains($pref)) { $out.apps[$x.Name] = [ordered]@{ preference = $pref; updatedAt = [string](Get-AsProp $x.Value 'updatedAt' '') } } } }
  return $out
}

function Test-AppPreferenceId([string]$Id) { return ($Id -match '^(dtc|docker|route|registry):[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$') }

# Returns the updated preference document; 'default' removes the entry.
function Set-AppPreference($Document, [string]$Id, [string]$Preference) {
  if (-not (Test-AppPreferenceId $Id)) { throw "Invalid application id '$Id'." }
  if ($Preference -ne 'default' -and -not $script:Preferences.Contains($Preference)) { throw "Unknown preference '$Preference'. Use one of: $(@($script:Preferences.Keys) -join ', '), default." }
  $apps = [ordered]@{}
  foreach ($k in @($Document.apps.Keys)) { if ($k -ne $Id) { $apps[$k] = $Document.apps[$k] } }
  if ($Preference -ne 'default') { $apps[$Id] = [ordered]@{ preference = $Preference; updatedAt = (Get-Date).ToUniversalTime().ToString('s') + 'Z' } }
  return [ordered]@{ version = 1; apps = $apps }
}

function Save-AppPreferences($Settings, $Document) {
  $p = Get-AppPreferencesPath $Settings
  $tmp = "$p.tmp"
  [IO.File]::WriteAllText($tmp, ($Document | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
  Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Get-EffectivePreference($Document, [string]$Id, [string]$Default = 'on-demand') {
  if ($Document -and $Document.apps.Contains($Id)) { return [string]$Document.apps[$Id].preference }
  return $Default
}

# --- Adapters (read-only) ---------------------------------------------------------------------------------------------

# Docker's recent lifecycle events of containers (stop, kill, die, oom), grouped by container name. --until makes the
# query return at once instead of streaming. Docker keeps a limited number of events in memory, so missing events are
# "unknown", never "not stopped".
function Get-ContainerLifecycleEvents([int]$Hours = 72) {
  $since = [DateTimeOffset]::UtcNow.AddHours(-$Hours).ToUnixTimeSeconds()
  $until = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $r = Invoke-Docker events --since $since --until $until --filter 'type=container' --filter 'event=die' --filter 'event=stop' --filter 'event=kill' --filter 'event=oom' --format '{{json .}}'
  $map = @{}
  if ($r.ExitCode -ne 0) { return $map }
  foreach ($line in @($r.Output)) {
    $t = "$line".Trim(); if (-not $t.StartsWith('{')) { continue }
    try { $e = $t | ConvertFrom-Json } catch { continue }
    $name = [string](Get-AsProp (Get-AsProp (Get-AsProp $e 'Actor' $null) 'Attributes' $null) 'name' '')
    if (-not $name) { continue }
    $action = ([string](Get-AsProp $e 'Action' (Get-AsProp $e 'status' ''))).Split(':')[0]
    $time = [double](Get-AsProp $e 'time' 0)
    if (-not $map.ContainsKey($name)) { $map[$name] = New-Object System.Collections.ArrayList }
    $null = $map[$name].Add([ordered]@{ action = $action; time = $time; exitCode = [string](Get-AsProp (Get-AsProp (Get-AsProp $e 'Actor' $null) 'Attributes' $null) 'exitCode' '') })
  }
  return $map
}

# One TCP connect (no HTTP request) to an external service. Returns { performed; ok; detail; ms }.
function Test-ExternalEndpoint([string]$HostName, [int]$Port, [int]$TimeoutMs = 700) {
  if (-not $HostName -or $Port -lt 1 -or $Port -gt 65535) { return [ordered]@{ performed = $false; ok = $false; detail = 'No address to check.'; ms = 0 } }
  $client = New-Object System.Net.Sockets.TcpClient
  $sw = [Diagnostics.Stopwatch]::StartNew()
  try {
    $task = $client.ConnectAsync($HostName, $Port)
    $done = $task.Wait($TimeoutMs)
    if ($done -and $client.Connected) { return [ordered]@{ performed = $true; ok = $true; detail = "${HostName}:$Port accepts connections ($($sw.ElapsedMilliseconds) ms)."; ms = $sw.ElapsedMilliseconds } }
    return [ordered]@{ performed = $true; ok = $false; detail = "${HostName}:$Port does not accept connections$(if (-not $done) { " (no answer within $TimeoutMs ms)" })."; ms = $sw.ElapsedMilliseconds }
  } catch {
    $msg = $_.Exception.Message; if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
    return [ordered]@{ performed = $true; ok = $false; detail = "${HostName}:$Port refused the connection ($msg)."; ms = $sw.ElapsedMilliseconds }
  } finally { $client.Dispose() }
}

Export-ModuleMember -Function Add-BulkStopContext, Get-AppStatusStates, Get-AppPreferenceNames, Get-AppPreferenceText, New-AppState, Get-StopEvidence, Get-ContainerRuntimeState,
  Get-ApplicationRuntimeState, Get-ExternalRuntimeState, Get-ApplicationNetworkState, Merge-NetworkState, Get-CoreInfrastructureState, Get-SubsystemStates, Get-ApplicationBucket,
  Get-ApplicationCounts, Get-HealthSummary, Get-AppPreferencesPath, Read-AppPreferences, Test-AppPreferenceId, Set-AppPreference, Save-AppPreferences,
  Get-EffectivePreference, Get-ContainerLifecycleEvents, Test-ExternalEndpoint

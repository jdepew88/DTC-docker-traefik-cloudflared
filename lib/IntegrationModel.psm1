Set-StrictMode -Version 2.0

# Pure helpers shared by every flow that puts an application behind a hostname (Add application, Applications >
# Integrate, catalog and repository installs, service editing, the agent API):
#   - the primary domain (one setting, derived from Cloudflare when unambiguous) and subdomain input;
#   - structured diagnostics: validation issues scoped to the application being changed, with stable identifiers,
#     merged so the same finding is shown once (the details of every stage that found it are kept);
#   - ownership of an existing hostname: the same application (update it), legacy duplicates (reconcile), an unrelated
#     owner (a real conflict);
#   - network membership (attached now / declared in Compose) and backend transport notes.
# Nothing here reads Docker, files or Cloudflare; callers pass the facts.

$script:LabelPattern = '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
$script:HostnamePattern = '^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
$script:AuthPreferences = @('authentik', 'none', 'cloudflare-access')

function Get-ImProp($Object, [string]$Name, $Default = $null) {
  if ($null -eq $Object) { return $Default }
  if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] } else { return $Default } }
  $p = $Object.PSObject.Properties[$Name]
  if ($p -and $null -ne $p.Value) { return $p.Value }
  return $Default
}

# --- Primary domain -----------------------------------------------------------------------------------------------------

function Test-DomainName([string]$Domain) { return ([string]$Domain).ToLowerInvariant() -match $script:HostnamePattern }

# The primary domain: the saved setting wins; otherwise the only allowed Cloudflare domain; otherwise none (local only,
# or several domains: the user chooses once). Returns { domain; source: setting|cloudflare|local|none; candidates;
# needsChoice }.
function Get-PrimaryDomainState([string]$Setting = '', [string[]]$CloudflareDomains = @(), [bool]$LocalOnly = $false) {
  $cands = @($CloudflareDomains | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() } | Select-Object -Unique)
  $s = ([string]$Setting).Trim().ToLowerInvariant()
  if ($s -eq '-') { return [ordered]@{ domain = ''; source = 'local'; candidates = $cands; needsChoice = $false } }
  if ($s -and (Test-DomainName $s)) { return [ordered]@{ domain = $s; source = 'setting'; candidates = $cands; needsChoice = $false } }
  if ($cands.Count -eq 1) { return [ordered]@{ domain = $cands[0]; source = 'cloudflare'; candidates = $cands; needsChoice = $false } }
  return [ordered]@{ domain = ''; source = 'none'; candidates = $cands; needsChoice = ($cands.Count -gt 1 -or -not $LocalOnly) }
}

# The default sign-in for new applications: the saved preference, else authentik when it is ready, else none.
function Get-DefaultAuthPreference([string]$Setting = '', [bool]$IdentityReady = $false) {
  if ($script:AuthPreferences -contains $Setting) { return [ordered]@{ value = $Setting; source = 'setting' } }
  return [ordered]@{ value = $(if ($IdentityReady) { 'authentik' } else { 'none' }); source = 'derived' }
}

# --- Hostname input -----------------------------------------------------------------------------------------------------

# Pure: a subdomain friendly name from an application name ("Orchestra Workshop" -> "orchestra-workshop").
function ConvertTo-SubdomainSuggestion([string]$Name) {
  $s = ([string]$Name).ToLowerInvariant() -replace '[^a-z0-9]+', '-' -replace '-+', '-'
  $s = $s.Trim('-')
  if ($s.Length -gt 63) { $s = $s.Substring(0, 63).Trim('-') }
  return $s
}

# Pure: what the user typed (subdomain or full hostname) -> { ok; hostname; subdomain; error; normalized }.
# A full hostname under the primary domain is accepted and reduced to its subdomain; another domain only with
# -AllowFull (Advanced / Expert); the suffix is never doubled ("app.example.com.example.com").
function Resolve-HostnameInput([string]$Text, [string]$PrimaryDomain = '', [switch]$AllowFull) {
  $t = ([string]$Text).Trim().ToLowerInvariant() -replace '\s+', ''
  $t = $t -replace '^https?://', '' -replace '/.*$', '' -replace '\.$', ''
  $d = ([string]$PrimaryDomain).Trim().ToLowerInvariant().TrimStart('.')
  $out = [ordered]@{ ok = $false; hostname = ''; subdomain = ''; error = ''; normalized = ($t -ne ([string]$Text).Trim()) }
  if (-not $t) { $out.error = 'Enter a subdomain, for example app.'; return $out }
  if ($d -and ($t -eq $d)) { $out.error = "Enter a name in front of $d, for example app.$d."; return $out }
  if ($d -and $t.EndsWith(".$d")) {
    $sub = $t.Substring(0, $t.Length - $d.Length - 1)
    while ($d -and $sub.EndsWith(".$d")) { $sub = $sub.Substring(0, $sub.Length - $d.Length - 1); $out.normalized = $true }
    $t = $sub
  } elseif ($t.Contains('.')) {
    if (-not $d -or $AllowFull) {
      if ($t -notmatch $script:HostnamePattern) { $out.error = "'$t' is not a valid hostname."; return $out }
      $out.ok = $true; $out.hostname = $t; $out.subdomain = ''; return $out
    }
    $out.error = "$t is not under $d. Enter only the subdomain, or switch to Advanced to use another domain."; return $out
  }
  if (-not $d) { $out.error = 'No primary domain is set: enter the full hostname (for example app.example.com) or set a primary domain in Settings.'; return $out }
  foreach ($label in $t.Split('.')) { if ($label -notmatch $script:LabelPattern) { $out.error = "'$label' is not a valid DNS label: letters, digits and dashes, not starting or ending with a dash, at most 63 characters."; return $out } }
  $h = "$t.$d"
  if ($h -notmatch $script:HostnamePattern) { $out.error = "$h is too long or not a valid hostname."; return $out }
  $out.ok = $true; $out.hostname = $h; $out.subdomain = $t
  return $out
}

# --- Diagnostics --------------------------------------------------------------------------------------------------------

function New-Diagnostic([string]$Id, [string]$Severity, [string]$Subject, [string]$Message, [string]$Resolution = '', [string]$Source = '', [string]$Detail = '') {
  return [ordered]@{ id = $Id; severity = $Severity; subject = $Subject; message = $Message; resolution = $Resolution; sources = @($(if ($Source) { $Source })); details = @($(if ($Detail) { $Detail })) }
}

# Pure: a validation issue (lib\TraefikProxy.psm1 New-Issue: Level, Service, Field, Message) -> a diagnostic with a stable
# identifier. $Hostnames: the hostnames of the service (the subject of hostname and publication findings).
function ConvertTo-Diagnostic($Issue, [string]$Source = 'validation', [string[]]$Hostnames = @()) {
  $lvl = [string](Get-ImProp $Issue 'Level' 'Warning'); $sev = $(if ($lvl -eq 'Error') { 'error' } elseif ($lvl -eq 'Info') { 'info' } else { 'warning' })
  $svc = [string](Get-ImProp $Issue 'Service' ''); $field = [string](Get-ImProp $Issue 'Field' ''); $msg = [string](Get-ImProp $Issue 'Message' '')
  $subject = $(if (@($Hostnames).Count) { [string]@($Hostnames)[0] } else { $svc })
  if ($msg -match '^(\S+?) is already routed by service ''([^'']+)''') { return (New-Diagnostic 'hostname.conflict' 'error' $Matches[1] "$($Matches[1]) is already routed by another DTC service." 'Update that route instead of adding a second one, or choose another subdomain.' $Source "$svc <-> $($Matches[2])") }
  if ($msg -match '^(\S+?) is already routed elsewhere:') { return (New-Diagnostic 'hostname.conflict' 'error' $Matches[1] $msg 'Remove or change the other definition first, so one configuration owns the hostname.' $Source $svc) }
  switch -Regex ($field) {
    '^cloudflare\.access$' { return (New-Diagnostic 'publication.unauthenticated' 'warning' $subject 'This application will be publicly reachable without verified authentication. Continue only if you intend to make it public.' 'Choose authentik (or Cloudflare Access), or confirm that it should be public.' $Source $svc) }
    '^target\.tlsSkipVerify$' {
      if ($msg -match 'disabled') { return (New-Diagnostic 'backend.tls-verify-disabled' 'warning' $subject 'Certificate verification between Traefik and this HTTPS backend is disabled (acceptable on a trusted LAN only).' '' $Source $svc) }
      if ($msg -match 'only applies') { return (New-Diagnostic 'backend.tls-verify-not-applicable' 'error' $subject $msg '' $Source $svc) }
      return (New-Diagnostic 'backend.tls-ip-certificate' 'info' $subject $msg '' $Source $svc)
    }
    '^target\.host$' {
      if ($msg -match 'must be attached to the shared proxy network') { return (New-Diagnostic 'backend.network-reminder' 'info' $subject $msg '' $Source $svc) }
      if ($msg -match 'must listen on 0\.0\.0\.0') { return (New-Diagnostic 'backend.host-listen-reminder' 'info' $subject $msg '' $Source $svc) }
    }
    '^middlewares$' { if ($msg -match 'default-headers is not applied') { return (New-Diagnostic 'route.default-headers-missing' 'warning' $subject $msg 'Keep default-headers@file on the route.' $Source $svc) } }
    '^cloudflare$' { if ($msg -match 'media streaming') { return (New-Diagnostic 'publication.media-terms' 'warning' $subject $msg '' $Source $svc) } }
    '^auth$' { if ($msg -match '^Layered') { return (New-Diagnostic 'auth.layered' 'info' $subject $msg '' $Source $svc) } }
  }
  return (New-Diagnostic ("validation.$(if ($field) { $field } else { 'general' })") $sev $subject $msg '' $Source $svc)
}

# Pure: diagnostics with the same id and subject become one; the highest severity, every source and detail are kept.
function Merge-Diagnostics([object[]]$Diagnostics) {
  $rank = @{ error = 3; warning = 2; info = 1 }
  $order = New-Object System.Collections.ArrayList
  $byKey = @{}
  foreach ($d in @($Diagnostics | Where-Object { $_ })) {
    $k = "$($d.id)|$($d.subject)"
    if (-not $byKey.ContainsKey($k)) {
      $byKey[$k] = [ordered]@{ id = $d.id; severity = $d.severity; subject = $d.subject; message = $d.message; resolution = $d.resolution; sources = @($d.sources); details = @($d.details); count = 1 }
      $null = $order.Add($k); continue
    }
    $m = $byKey[$k]; $m.count++
    if ($rank[[string]$d.severity] -gt $rank[[string]$m.severity]) { $m.severity = $d.severity; $m.message = $d.message }
    if (-not $m.resolution -and $d.resolution) { $m.resolution = $d.resolution }
    $m.sources = @(@($m.sources) + @($d.sources) | Select-Object -Unique)
    $m.details = @(@($m.details) + @($d.details) | Select-Object -Unique)
  }
  $list = @(foreach ($k in $order) { $byKey[$k] })
  # Stable: errors first, then warnings, then notes, each in the order they were found.
  return @(@(for ($i = 0; $i -lt $list.Count; $i++) { [pscustomobject]@{ d = $list[$i]; r = - $rank[[string]$list[$i].severity]; i = $i } }) | Sort-Object r, i | ForEach-Object { $_.d })
}

# Pure: the findings of one change. Issues of the service being changed, and the mirror findings other services report
# about it (a hostname conflict is reported by both sides); findings that belong only to other, unrelated services are
# left out of the preview (they are counted). Returns { diagnostics; unrelated; unrelatedErrors }.
function Get-ChangeDiagnostics([object[]]$Issues, [string[]]$ServiceNames, [string[]]$Hostnames = @(), [object[]]$Extra = @()) {
  $mine = @(); $unrelated = 0; $unrelatedErrors = 0
  foreach ($i in @($Issues | Where-Object { $_ })) {
    $svc = [string](Get-ImProp $i 'Service' ''); $msg = [string](Get-ImProp $i 'Message' '')
    $mirror = @($ServiceNames | Where-Object { $_ -and $msg -match "service '$([regex]::Escape($_))'" }).Count -gt 0
    if ($ServiceNames -contains $svc -or $mirror) { $mine += ConvertTo-Diagnostic $i 'validation' $Hostnames }
    else { $unrelated++; if ([string](Get-ImProp $i 'Level' '') -eq 'Error') { $unrelatedErrors++ } }
  }
  return [ordered]@{ diagnostics = @(Merge-Diagnostics (@($mine) + @($Extra))); unrelated = $unrelated; unrelatedErrors = $unrelatedErrors }
}

# Pure: the publication finding of the complete authentication picture. One diagnostic at most:
#   published + authentik / Cloudflare Access          -> none (protected; verification is reported separately)
#   published + nothing + native login declared         -> info (native login, not verified by DTC)
#   published + nothing                                 -> warning publication.unauthenticated (needs acknowledgment)
#   not published                                       -> none
function Get-PublicationDiagnostic([bool]$Published, [string]$Auth = 'none', [string]$NativeAuth = 'unknown', [string]$Hostname = '') {
  if (-not $Published) { return $null }
  if ($Auth -in 'authentik', 'cloudflare-access', 'layered', 'oidc') { return $null }
  if ($NativeAuth -in 'verified', 'declared') { return (New-Diagnostic 'publication.native-auth' 'info' $Hostname $(if ($NativeAuth -eq 'verified') { 'Published with the application''s own login (verified by a check of its sign-in page; not every endpoint is proven protected).' } else { 'Published with the application''s own login, as you declared (DTC has not verified it).' }) '' 'publication') }
  return (New-Diagnostic 'publication.unauthenticated' 'warning' $Hostname 'This application will be publicly reachable without verified authentication. Continue only if you intend to make it public.' 'Choose authentik (or Cloudflare Access), or confirm that it should be public.' 'publication')
}

# Pure: the transport between Traefik and the backend. A certificate note only for an HTTPS backend.
function Get-BackendTransportDiagnostic([string]$Protocol, [bool]$SkipVerify, [string]$Subject) {
  if ($Protocol -ne 'https') { return (New-Diagnostic 'backend.plain-http' 'info' $Subject 'Traefik reaches the application over plain HTTP inside Docker (normal for containers). Visitors still use HTTPS: Cloudflare and Traefik terminate it.' '' 'backend') }
  if ($SkipVerify) { return (New-Diagnostic 'backend.tls-verify-disabled' 'warning' $Subject 'Certificate verification between Traefik and this HTTPS backend is disabled (acceptable on a trusted LAN only).' '' 'backend') }
  return (New-Diagnostic 'backend.tls-verified' 'info' $Subject 'Traefik verifies the backend''s HTTPS certificate.' '' 'backend')
}

# --- Ownership of an existing hostname -----------------------------------------------------------------------------------

# Pure: who already routes $Hostname (+ $PathPrefix) among the DTC services, and whether it is the same application.
# $App: { containers: names; project; publishedPorts: host ports this application publishes on Windows; name }.
# Same application evidence: the route targets one of its containers; or a Windows-host target on a port the
# application publishes (a description is never evidence). A route owned by another instance is never the same
# application. Returns
# { kind: none | same-app | duplicates | conflict; routes; sameApp; others; reason }.
function Find-HostnameOwnership([object[]]$Services, [string]$Hostname, [string]$PathPrefix = '', $App) {
  $h = ([string]$Hostname).ToLowerInvariant()
  $owners = @($Services | Where-Object { $_ -and @(@(Get-ImProp $_ 'hostnames' @()) | ForEach-Object { ([string]$_).ToLowerInvariant() }) -contains $h -and [string](Get-ImProp $_ 'pathPrefix' '') -eq $PathPrefix })
  $names = @(@(Get-ImProp $App 'containers' @()) | ForEach-Object { [string]$_ })
  $ports = @(@(Get-ImProp $App 'publishedPorts' @()) | ForEach-Object { [int]$_ })
  $evidence = {
    param($s)
    $t = Get-ImProp $s 'target' $null; $type = [string](Get-ImProp $t 'type' ''); $th = [string](Get-ImProp $t 'host' ''); $tp = [int](Get-ImProp $t 'port' 0)
    if ($type -eq 'docker' -and $names -contains $th) { return "routes to its container $th" }
    if ($type -eq 'host' -and $ports -contains $tp) { return "routes to Windows port $tp, which $(if ($names.Count) { $names[0] } else { 'the application' }) publishes" }
    return ''
  }
  $same = @(); $others = @()
  $myOwner = [string](Get-ImProp $App 'ownerInstanceId' '')
  foreach ($s in $owners) {
    # A route another integration or app owns is never taken over, whatever it points at.
    $o = Get-ImProp $s 'owner' $null
    $ownedElsewhere = [bool]($o -and [string](Get-ImProp $o 'instanceId' '') -and [string](Get-ImProp $o 'instanceId' '') -ne $myOwner)
    $e = $(if ($ownedElsewhere) { '' } else { & $evidence $s })
    if ($e) { $same += [ordered]@{ name = [string]$s.name; evidence = $e; service = $s } } else { $others += [ordered]@{ name = [string]$s.name; service = $s } } }
  $kind = $(if (-not $owners.Count) { 'none' } elseif ($others.Count) { 'conflict' } elseif ($same.Count -gt 1) { 'duplicates' } else { 'same-app' })
  $reason = switch ($kind) {
    'none' { '' }
    'same-app' { "$h already belongs to this application: route '$($same[0].name)' $($same[0].evidence). Update that route instead of adding another." }
    'duplicates' { "$h is routed by $($same.Count) DTC records that all point at this application ($(($same | ForEach-Object { $_.name }) -join ', ')). Choose the one to keep (and disable or remove the others on the Services page): two enabled routes cannot serve one hostname." }
    'conflict' { "$h is already routed by '$(($others | ForEach-Object { $_.name }) -join "', '")', which does not point at this application. Choose another subdomain, or change that route first." }
  }
  return [ordered]@{ kind = $kind; hostname = $h; routes = @($owners | ForEach-Object { [string]$_.name }); sameApp = $same; others = $others; reason = $reason }
}

# Pure: the network view of the application's web container. $Attached: networks the container is attached to now
# (docker inspect); $Declared: 'declared' | 'not-declared' | 'unknown' (its owner's Compose file names the network).
function Get-NetworkMembershipView([string[]]$Attached, [string]$Declared, [string]$ProxyNetwork, [string]$State = 'running') {
  $on = @($Attached) -contains $ProxyNetwork
  $v = [ordered]@{ network = $ProxyNetwork; attached = $on; declared = $Declared; state = ''; message = '' }
  if ($on -and $Declared -eq 'not-declared') { $v.state = 'attached-manually'; $v.message = "Attached to '$ProxyNetwork' now, but its Compose file does not declare it: the attachment is lost when its owner recreates the container. Add the network in its Compose file to keep it." }
  elseif ($on) { $v.state = 'attached'; $v.message = "Attached to '$ProxyNetwork'$(if ($Declared -eq 'declared') { ' (declared in its Compose file)' })." }
  elseif ($State -ne 'running' -and -not @($Attached).Count) { $v.state = 'unknown-stopped'; $v.message = 'The container is not running, so its network attachment is checked when it starts.' }
  else { $v.state = 'not-attached'; $v.message = "Not attached to '$ProxyNetwork': Traefik cannot reach it by name." }
  return $v
}

Export-ModuleMember -Function Get-ImProp, Test-DomainName, Get-PrimaryDomainState, Get-DefaultAuthPreference, ConvertTo-SubdomainSuggestion, Resolve-HostnameInput, New-Diagnostic,
  ConvertTo-Diagnostic, Merge-Diagnostics, Get-ChangeDiagnostics, Get-PublicationDiagnostic, Get-BackendTransportDiagnostic, Find-HostnameOwnership, Get-NetworkMembershipView

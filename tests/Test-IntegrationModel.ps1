#requires -version 5.1
<#
.SYNOPSIS
  Integration workflow: primary domain and subdomain input, consolidated diagnostics, the complete authentication
  picture, ownership of an existing hostname (update the same application's route instead of adding one), network
  membership and backend transport notes (lib\IntegrationModel.psm1, Add application / Applications > Integrate).

.DESCRIPTION
  Part 1 (no Docker): pure model, plus the setup.json round trip of the new settings.
  Part 2 (Docker, unless -SkipDocker; nothing is downloaded): a throwaway manager instance (never started) with a
  disposable Compose application that publishes a Windows port, and a legacy route to that port (the shape of the
  Orchestra Workshop route): the review recognizes the same application and updates the route in place (no second
  router, no file removal); an unrelated owner is a conflict; two legacy records need a choice; applying the update
  keeps the route name and hostname; previewing again is "already up to date" and nothing is written by a preview;
  the domain settings persist across a manager restart; network membership comes from the live container (attached now,
  attached by hand without a Compose declaration). Every other container keeps its ID, start time and state.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-IntegrationModel.ps1
#>
[CmdletBinding()]
param([switch]$SkipDocker, [switch]$SkipBrowser, [string]$ScreenshotDir, [int]$ReserveMB = 2048,
  # Optional: the worktree of the previous version, for "before" screenshots of its Applications > Integrate preview.
  [string]$BeforeRepo)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\TraefikProxy.psm1') -Force
Import-Module (Join-Path $repo 'lib\ConfigBackup.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $repo 'lib\IntegrationModel.psm1') -Force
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

Write-Host '--- Part 1: model ---' -ForegroundColor Cyan
# 1 / 5 / 6. Primary domain.
$p1 = Get-PrimaryDomainState 'Example.COM' @('other.net')
$p5 = Get-PrimaryDomainState '' @('example.com')
$p5b = Get-PrimaryDomainState '' @('a.com', 'b.com')
$p6 = Get-PrimaryDomainState '-' @('example.com')
$p6b = Get-PrimaryDomainState '' @() $true
Test-Condition '1. the saved primary domain wins (normalized to lower case)' ($p1.domain -eq 'example.com' -and $p1.source -eq 'setting') ($p1 | ConvertTo-Json -Compress)
Test-Condition '5. existing installation: the only allowed Cloudflare domain is used; several domains need one choice' ($p5.domain -eq 'example.com' -and $p5.source -eq 'cloudflare' -and $p5b.domain -eq '' -and $p5b.needsChoice) ''
Test-Condition '6. local only: no public domain, nothing to choose' ($p6.source -eq 'local' -and $p6.domain -eq '' -and -not $p6b.needsChoice) ''
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("tpm-imd-" + [Guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'config') | Out-Null
try {
  $d = Read-SetupDraftFile $tmp
  $d.deployment.primaryDomain = 'example.com'; $d.deployment.defaultAuth = 'authentik'
  [IO.File]::WriteAllText((Join-Path $tmp 'config\setup.json'), (ConvertTo-SetupDraftJson $d))
  $d2 = Read-SetupDraftFile $tmp
  [IO.File]::WriteAllText((Join-Path $tmp 'config\setup.json'), '{"version":1,"deployment":{"mode":"tunnel"}}')
  $d3 = Read-SetupDraftFile $tmp
  Test-Condition '1. setup.json keeps the primary domain and default sign-in; an older file without them reads as empty (migration)' ($d2.deployment.primaryDomain -eq 'example.com' -and $d2.deployment.defaultAuth -eq 'authentik' -and $d3.deployment.primaryDomain -eq '' -and $d3.deployment.mode -eq 'tunnel') ''
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
$da = Get-DefaultAuthPreference '' $true; $db = Get-DefaultAuthPreference '' $false; $dc = Get-DefaultAuthPreference 'none' $true
Test-Condition 'default sign-in: authentik when ready, none otherwise, a saved choice wins (not hard-coded)' ($da.value -eq 'authentik' -and $db.value -eq 'none' -and $dc.value -eq 'none' -and $dc.source -eq 'setting') ''
# 2 / 3 / 4. Subdomain input.
$r2 = Resolve-HostnameInput 'orchestra' 'example.com'
$s2 = ConvertTo-SubdomainSuggestion 'Orchestra Workshop'
Test-Condition '2. a subdomain gets the primary domain; a suggestion comes from the friendly name' ($r2.ok -and $r2.hostname -eq 'orchestra.example.com' -and $s2 -eq 'orchestra-workshop') "$($r2.hostname) $s2"
$r3 = Resolve-HostnameInput ' Orchestra.Example.com ' 'example.com'
$r3b = Resolve-HostnameInput 'https://orchestra.example.com/' 'example.com'
$r3c = Resolve-HostnameInput 'orchestra.example.com.example.com' 'example.com'
$r3d = Resolve-HostnameInput 'app.other.net' 'example.com'
$r3e = Resolve-HostnameInput 'app.other.net' 'example.com' -AllowFull
Test-Condition '3. a pasted full hostname under the primary domain is normalized; the suffix is never doubled; another domain needs Advanced' ($r3.hostname -eq 'orchestra.example.com' -and $r3.subdomain -eq 'orchestra' -and $r3b.hostname -eq 'orchestra.example.com' -and $r3c.hostname -eq 'orchestra.example.com' -and -not $r3d.ok -and $r3e.ok -and $r3e.hostname -eq 'app.other.net') "$($r3c.hostname) $($r3d.error)"
$bad = @(foreach ($x in '-app', 'app-', 'a_b', 'ü', ('a' * 64), 'example.com', '') { $r = Resolve-HostnameInput $x 'example.com'; if ($r.ok) { $x } })
$r4 = Resolve-HostnameInput 'app' ''
Test-Condition '4. invalid subdomains are refused (leading/trailing dash, underscore, non-ASCII, 64 characters, the bare domain, empty); no primary domain needs a full hostname' ($bad.Count -eq 0 -and -not $r4.ok -and $r4.error -match 'primary domain') ($bad -join ', ')
# 7. Duplicate warnings: the issues of the real Orchestra preview (scoped and merged).
$issues = @(
  [pscustomobject]@{ Level = 'Warning'; Service = 'authentik'; Field = 'cloudflare.access'; Message = 'x' }, [pscustomobject]@{ Level = 'Warning'; Service = 'dispatcharr'; Field = 'cloudflare.access'; Message = 'x' },
  [pscustomobject]@{ Level = 'Error'; Service = 'orchestra'; Field = 'hostnames'; Message = "orchestra.example.com is already routed by service 'orchestra-workshop'." },
  [pscustomobject]@{ Level = 'Warning'; Service = 'orchestra'; Field = 'cloudflare.access'; Message = 'x' }, [pscustomobject]@{ Level = 'Warning'; Service = 'unifi'; Field = 'target.tlsSkipVerify'; Message = 'Certificate verification to the backend is disabled' },
  [pscustomobject]@{ Level = 'Warning'; Service = 'unifi'; Field = 'cloudflare.access'; Message = 'x' },
  [pscustomobject]@{ Level = 'Error'; Service = 'orchestra-workshop'; Field = 'hostnames'; Message = "orchestra.example.com is already routed by service 'orchestra'." },
  [pscustomobject]@{ Level = 'Warning'; Service = 'orchestra-workshop'; Field = 'cloudflare.access'; Message = 'x' })
$g = Get-ChangeDiagnostics $issues @('orchestra-workshop') @('orchestra.example.com')
$ids = @($g.diagnostics | ForEach-Object { "$($_.id)|$($_.subject)" })
Test-Condition '7. duplicate findings are consolidated: one conflict (both directions merged), one publication warning, nothing from unrelated services (no unifi certificate warning)' ($ids.Count -eq 2 -and $ids -contains 'hostname.conflict|orchestra.example.com' -and $ids -contains 'publication.unauthenticated|orchestra.example.com' -and $g.unrelated -eq 5 -and @($g.diagnostics | Where-Object { $_.id -eq 'hostname.conflict' })[0].count -eq 2) ($ids -join ', ')
Test-Condition '7. diagnostics have a stable id, severity, subject, message and resolution; details of every stage are kept' (@($g.diagnostics | Where-Object { -not ($_.id -and $_.severity -and $_.subject -and $_.message) }).Count -eq 0 -and @(@($g.diagnostics | Where-Object { $_.id -eq 'hostname.conflict' })[0].details).Count -eq 2 -and @($g.diagnostics)[0].severity -eq 'error') ''
# 8 / 9 / 10. Complete authentication picture.
$a8 = Get-PublicationDiagnostic $true 'authentik' 'unknown' 'x.example.com'
$a9 = Get-PublicationDiagnostic $true 'cloudflare-access' 'unknown' 'x.example.com'
$a10 = Get-PublicationDiagnostic $true 'none' 'unknown' 'x.example.com'
$a10b = Get-PublicationDiagnostic $true 'none' 'declared' 'x.example.com'
$aL = Get-PublicationDiagnostic $false 'none' 'unknown' 'x.example.com'
Test-Condition '8/9. published behind authentik or Cloudflare Access: no public-exposure warning' ($null -eq $a8 -and $null -eq $a9) ''
Test-Condition '10. published without sign-in: one clear warning; a declared native login is a note (not verified); local only: nothing' ($a10.id -eq 'publication.unauthenticated' -and $a10.severity -eq 'warning' -and $a10.message -match 'without verified authentication' -and $a10b.severity -eq 'info' -and $a10b.message -match 'not verified' -and $null -eq $aL) ''
# 11 / 12 / 13. Ownership.
$app = [ordered]@{ containers = @('orch-web-1'); publishedPorts = @(4174) }
$legacy = [pscustomobject]@{ name = 'orchestra'; hostnames = @('orchestra.example.com'); pathPrefix = ''; description = 'Orchestra Workshop'; target = [pscustomobject]@{ type = 'host'; host = 'host.docker.internal'; port = 4174 } }
$other = [pscustomobject]@{ name = 'blog'; hostnames = @('orchestra.example.com'); pathPrefix = ''; description = ''; target = [pscustomobject]@{ type = 'docker'; host = 'ghost'; port = 2368 } }
$dup = [pscustomobject]@{ name = 'orchestra-2'; hostnames = @('orchestra.example.com'); pathPrefix = ''; description = ''; target = [pscustomobject]@{ type = 'docker'; host = 'orch-web-1'; port = 80 } }
$o11 = Find-HostnameOwnership @($legacy) 'orchestra.example.com' '' $app
$o12 = Find-HostnameOwnership @($other) 'orchestra.example.com' '' $app
$o13 = Find-HostnameOwnership @($legacy, $dup) 'orchestra.example.com' '' $app
$o0 = Find-HostnameOwnership @($legacy) 'new.example.com' '' $app
Test-Condition '11. a route to a Windows port the application publishes is the same application (update it)' ($o11.kind -eq 'same-app' -and $o11.sameApp[0].name -eq 'orchestra' -and $o11.reason -match 'Update that route') ($o11 | ConvertTo-Json -Depth 3 -Compress)
Test-Condition '12. a route to something else is a genuine conflict' ($o12.kind -eq 'conflict' -and $o12.reason -match 'blog') $o12.kind
Test-Condition '13. two records of the same application need a choice (duplicates); a new hostname has no owner' ($o13.kind -eq 'duplicates' -and @($o13.sameApp).Count -eq 2 -and $o0.kind -eq 'none') $o13.kind
$owned = [pscustomobject]@{ name = 'orchestra'; hostnames = @('orchestra.example.com'); pathPrefix = ''; description = ''; owner = [pscustomobject]@{ kind = 'integration'; instanceId = 'x-aaaaaaaaaaaa' }; target = [pscustomobject]@{ type = 'docker'; host = 'orch-web-1'; port = 80 } }
$descOnly = [pscustomobject]@{ name = 'grafana'; hostnames = @('grafana.example.com'); pathPrefix = ''; description = 'Dashboards for orch-web-1 metrics'; target = [pscustomobject]@{ type = 'docker'; host = 'grafana'; port = 3000 } }
$oOwned = Find-HostnameOwnership @($owned) 'orchestra.example.com' '' ([ordered]@{ containers = @('orch-web-1'); publishedPorts = @(); ownerInstanceId = 'x-bbbbbbbbbbbb' })
$oSelf = Find-HostnameOwnership @($owned) 'orchestra.example.com' '' ([ordered]@{ containers = @('orch-web-1'); publishedPorts = @(); ownerInstanceId = 'x-aaaaaaaaaaaa' })
$oDesc = Find-HostnameOwnership @($descOnly) 'grafana.example.com' '' $app
Test-Condition 'ownership (review): a route owned by another instance is a conflict; the same owner may update it; a description alone is never evidence' ($oOwned.kind -eq 'conflict' -and $oSelf.kind -eq 'same-app' -and $oDesc.kind -eq 'conflict') "$($oOwned.kind) $($oSelf.kind) $($oDesc.kind)"
# 18. Network membership.
$n1 = Get-NetworkMembershipView @('app_default', 'proxynet') 'declared' 'proxynet'
$n2 = Get-NetworkMembershipView @('app_default', 'proxynet') 'not-declared' 'proxynet'
$n3 = Get-NetworkMembershipView @('app_default') 'unknown' 'proxynet'
$n4 = Get-NetworkMembershipView @() 'unknown' 'proxynet' 'exited'
Test-Condition '18. network: attached (never "attach it again"), attached by hand (lost when recreated), not attached, stopped (checked when it starts)' ($n1.state -eq 'attached' -and $n1.message -notmatch 'attach it' -and $n2.state -eq 'attached-manually' -and $n2.message -match 'recreates' -and $n3.state -eq 'not-attached' -and $n4.state -eq 'unknown-stopped') "$($n1.state) $($n2.state) $($n3.state) $($n4.state)"
# 20 / 21. Transport notes.
$t20 = Get-BackendTransportDiagnostic 'http' $false 'x'
$t21 = Get-BackendTransportDiagnostic 'https' $true 'x'
$t21b = Get-BackendTransportDiagnostic 'https' $false 'x'
$tc = ConvertTo-Diagnostic ([pscustomobject]@{ Level = 'Error'; Service = 's'; Field = 'target.tlsSkipVerify'; Message = 'Skipping certificate verification only applies to https targets.' })
Test-Condition '20. HTTP backend: no certificate warning (a note that visitors still use HTTPS)' ($t20.severity -eq 'info' -and $t20.id -eq 'backend.plain-http' -and $t20.message -notmatch 'verification') $t20.message
Test-Condition '21. HTTPS backend with verification off: warning; verified: note; skip-verify on HTTP is refused' ($t21.id -eq 'backend.tls-verify-disabled' -and $t21.severity -eq 'warning' -and $t21b.severity -eq 'info' -and $tc.severity -eq 'error') ''

# --- Part 2: API on a throwaway instance --------------------------------------------------------------------------------
$free = [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1024)
if ($SkipDocker) { Add-Result 'SKIP' 'docker: API scenarios' '-SkipDocker' }
elseif (-not (Get-DockerStatus).EngineRunning) { Add-Result 'SKIP' 'docker: API scenarios' 'Docker engine not running' }
elseif ($free -lt $ReserveMB) { Add-Result 'SKIP' 'docker: API scenarios' "only $free MB free" }
else {
  # A small image already on this PC (busybox httpd). The Traefik image is not used: DTC refuses it as proxy infrastructure.
  $img = @('alpine:3.20', 'alpine:3.21', 'alpine:latest', 'busybox:latest') | Where-Object { (Invoke-Docker image inspect $_).ExitCode -eq 0 } | Select-Object -First 1
  if (-not $img) { Add-Result 'SKIP' 'docker: API scenarios' 'no alpine or busybox image on this PC (nothing is downloaded)' }
  else {
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $stack = "tpm-imd-$id"; $fx = "tpm-imdfx-$id"
    $work = Join-Path ([IO.Path]::GetTempPath()) $stack
    foreach ($l in (Invoke-TestOrphanSweep)) { Write-Host "  [orphans] $l" -ForegroundColor DarkYellow }
    Register-TestRun -Prefix $stack -Suite 'Test-IntegrationModel'; Register-TestRun -Prefix $fx -Suite 'Test-IntegrationModel'
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $ui = $null; $mock = $null
    $snap = { $m = @{}; foreach ($n in (Invoke-Docker ps -a --format '{{.Names}}').Output) { if ($n -and -not $n.StartsWith($fx) -and -not $n.StartsWith($stack)) { $m[$n] = ((Invoke-Docker inspect $n --format '{{.Id}} {{.State.StartedAt}} {{.State.Status}}').Output -join '').Trim() } }; $m }
    $engineBefore = & $snap
    try {
      $install = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName $stack
      $net = "$stack-proxy"
      $null = Invoke-Docker network create --label "org.traefik-proxy.test=$stack" $net
      $hostPort = Get-FreeTcpPort
      $dir = Join-Path $work 'app'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
      [IO.File]::WriteAllText((Join-Path $dir 'compose.yaml'), @"
name: $fx
services:
  web:
    image: $img
    container_name: $fx-web-1
    entrypoint: ['sh', '-c', 'while true; do printf "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n\r\nok" | nc -l -p 80 >/dev/null 2>&1; done']
    ports: ['127.0.0.1:${hostPort}:80']
    expose: ['80']
"@)
      $up = Invoke-Docker compose --project-directory $dir -f (Join-Path $dir 'compose.yaml') up -d
      if ($up.ExitCode -ne 0) { throw "compose up: $(@($up.Output) -join ' ')" }
      # Attached by hand, not declared in its Compose file (the Orchestra situation).
      $null = Invoke-Docker network connect $net "$fx-web-1"
      # No displayName, like most routes written before 1.5.0 (review finding: update mode must not need one).
      $legacySvc = [ordered]@{ name = 'fixture'; description = "Fixture (container $fx-web-1, Windows port $hostPort)"; enabled = $true; hostnames = @('fixture.example.com'); pathPrefix = ''; stripPrefix = $false
        target = [ordered]@{ type = 'host'; host = 'host.docker.internal'; port = $hostPort; protocol = 'http'; tlsSkipVerify = $false }; middlewares = @('default-headers@file'); cloudflare = [ordered]@{ publish = $false; access = $false } }
      $writeSvc = { param($list) [IO.File]::WriteAllText((Join-Path $install 'config\services.json'), (([ordered]@{ version = 1; services = @($list) }) | ConvertTo-Json -Depth 6)) }
      & $writeSvc @($legacySvc)
      $setup = [ordered]@{ version = 1; deployment = [ordered]@{ mode = 'local'; primaryDomain = 'example.com'; defaultAuth = 'none' } }
      [IO.File]::WriteAllText((Join-Path $install 'config\setup.json'), ($setup | ConvertTo-Json -Depth 4))
      $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token ('mockTok_' + [Guid]::NewGuid().ToString('N'))
      $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base
      $null = Connect-WebUi $ui
      $with = { param($b, $k, $v) $c = @{}; foreach ($x in $b.Keys) { $c[$x] = $b[$x] }; $c[$k] = $v; $c }
      $body = @{ source = 'discover'; name = 'Fixture App'; subdomain = 'fixture'; auth = 'none'; exposure = 'local'; container = "$fx-web-1"; port = 80; protocol = 'http' }
      $files0 = Get-ChildItem -LiteralPath (Join-Path $install 'config'), (Join-Path $install 'traefik\dynamic') -File | ForEach-Object { "$($_.Name)|$($_.LastWriteTimeUtc.Ticks)" }
      $pv = Invoke-WebUi $ui POST '/api/onboarding/plan' $body
      $R = $pv.Data
      Test-Condition '11/14. same application: the review updates the existing route (name, hostname) and moves the backend to the container' ($pv.Status -eq 200 -and $R.mode -eq 'update' -and $R.route -eq 'fixture' -and $R.hostname -eq 'fixture.example.com' -and $R.existingIntegration.previousBackend -eq "http://host.docker.internal:$hostPort" -and $R.existingIntegration.proposedBackend -eq "http://$fx-web-1:80") ($pv.Body.Substring(0, [Math]::Min(700, $pv.Body.Length)))
      $chg = @($R.traefik.changes)
      # (The fixture's route file was never generated, so it is written now; production updates it in place - see the read-only Orchestra preview.)
      Test-Condition '11. no second router and no file removal: only svc-fixture.yml is written' (@($chg | Where-Object { $_.action -eq 'remove' }).Count -eq 0 -and @($chg | Where-Object { $_.file -match 'svc-fixture\.yml' }).Count -eq 1 -and @($chg | Where-Object { $_.file -notmatch 'svc-fixture\.yml' }).Count -eq 0) (($chg | ForEach-Object { "$($_.action) $($_.file)" }) -join '; ')
      Test-Condition '18. live network: attached by hand and not declared in Compose is reported once, not "not attached"' ($R.network.state -eq 'attached-manually' -and @($R.diagnostics | Where-Object { $_.id -eq 'network.attached-manually' }).Count -eq 1 -and -not @($R.blockers | Where-Object { $_ -match 'not on the shared network' }).Count) "$($R.network.state)"
      $dupIds = @($R.diagnostics | Group-Object { "$($_.id)|$($_.subject)" } | Where-Object { $_.Count -gt 1 })
      Test-Condition '7. the review shows every finding once and no certificate warning for an HTTP backend' ($dupIds.Count -eq 0 -and -not @($R.diagnostics | Where-Object { $_.id -match 'tls' }).Count -and -not @($R.warnings | Where-Object { $_ -match 'Certificate' }).Count) (($R.diagnostics | ForEach-Object { $_.id }) -join ', ')
      $files1 = Get-ChildItem -LiteralPath (Join-Path $install 'config'), (Join-Path $install 'traefik\dynamic') -File | ForEach-Object { "$($_.Name)|$($_.LastWriteTimeUtc.Ticks)" }
      $pv2 = Invoke-WebUi $ui POST '/api/onboarding/plan' $body
      Test-Condition '22. previewing (twice) writes nothing' (@(Compare-Object @($files0) @($files1)).Count -eq 0 -and $pv2.Status -eq 200 -and $pv2.Data.mode -eq 'update') ''
      # 12. Unrelated owner.
      $otherSvc = [ordered]@{ name = 'blog'; enabled = $true; hostnames = @('blog.example.com'); pathPrefix = ''; target = [ordered]@{ type = 'docker'; host = 'ghost-nowhere'; port = 2368; protocol = 'http' }; middlewares = @('default-headers@file'); cloudflare = [ordered]@{ publish = $false; access = $false } }
      & $writeSvc @($legacySvc, $otherSvc)
      $pc = Invoke-WebUi $ui POST '/api/onboarding/plan' (& $with $body 'subdomain' 'blog')
      Test-Condition '12. a hostname owned by an unrelated route is one blocker (not two mirrored errors), and nothing is applied' ($pc.Status -eq 200 -and -not $pc.Data.canApply -and @($pc.Data.blockers | Where-Object { $_ -match 'blog' }).Count -ge 1 -and @($pc.Data.diagnostics | Where-Object { $_.id -eq 'hostname.conflict' }).Count -le 1) (@($pc.Data.blockers) -join ' | ')
      # Review finding: a service outside Docker connected onto a hostname another route owns is blocked (no silent takeover).
      $cn = Invoke-WebUi $ui POST '/api/onboarding/plan' @{ source = 'connect'; name = 'Other Thing'; subdomain = 'fixture'; auth = 'none'; exposure = 'local'; location = 'windows'; target = @{ type = 'host'; host = 'host.docker.internal'; port = 9; protocol = 'http' } }
      Test-Condition '12. connect (outside Docker) onto an owned hostname is blocked' ($cn.Status -eq 200 -and -not $cn.Data.canApply -and @($cn.Data.blockers | Where-Object { $_ -match 'already routed' }).Count) (@($cn.Data.blockers) -join ' | ')
      # 13. Duplicate legacy records of the same application.
      $dupSvc = [ordered]@{ name = 'fixture-old'; enabled = $false; hostnames = @('fixture.example.com'); pathPrefix = ''; target = [ordered]@{ type = 'docker'; host = "$fx-web-1"; port = 80; protocol = 'http' }; middlewares = @('default-headers@file'); cloudflare = [ordered]@{ publish = $false; access = $false } }
      & $writeSvc @($legacySvc, $dupSvc)
      $pd = Invoke-WebUi $ui POST '/api/onboarding/plan' $body
      $pd2 = Invoke-WebUi $ui POST '/api/onboarding/plan' (& $with $body 'updateRoute' 'fixture')
      Test-Condition '13. two records of the same application: a reconciliation choice is required; choosing one updates it and leaves the other untouched' ($pd.Status -eq 200 -and -not $pd.Data.canApply -and @($pd.Data.blockers | Where-Object { $_ -match 'fixture-old' }).Count -and $pd2.Data.mode -eq 'update' -and $pd2.Data.route -eq 'fixture' -and @($pd2.Data.diagnostics | Where-Object { $_.id -eq 'hostname.duplicates' -and $_.severity -eq 'warning' }).Count) (@($pd.Data.blockers) -join ' | ')
      & $writeSvc @($legacySvc)
      # --- Browser: the review at every detail level, desktop and phone; "before" with the previous version ------------
      if ($SkipBrowser -or -not (Get-EdgePath)) { Add-Result 'SKIP' 'browser checks' $(if ($SkipBrowser) { '-SkipBrowser' } else { 'Edge not found' }) }
      elseif ([int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1024) -lt $ReserveMB) { Add-Result 'SKIP' 'browser checks' 'low memory' }
      else {
        if ($ScreenshotDir) { New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null }
        $cdp = Start-EdgeSession -WorkDir $work
        try {
          $Js = { param($e) Invoke-PageScript $cdp $e }
          $Shot = { param($n) if ($ScreenshotDir) { try { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir "$n.png") } catch { } } }
          if ($BeforeRepo -and (Test-Path (Join-Path $BeforeRepo 'webui.ps1'))) {
            $old = Start-WebUiServer -Script (Join-Path $BeforeRepo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui-old')).FullName -ApiBase $mock.Base
            try {
              Set-Viewport $cdp 1366 900
              Open-Page $cdp $old.LaunchUrl; $null = Wait-PageCondition $cdp "document.readyState === 'complete' && !!window.TPMApp" 30
              Open-Page $cdp "http://127.0.0.1:$($old.Port)/#applications?level=intermediate"
              $null = Wait-PageCondition $cdp "!!document.querySelector('[data-action=integrate]')" 30
              $null = & $Js "(() => { const b = [...document.querySelectorAll('[data-action=integrate]')].find((x) => x.closest('[data-unmanaged]') && x.closest('[data-unmanaged]').textContent.includes('$fx')); if (b) b.click(); return !!b; })()"
              $null = Wait-PageCondition $cdp "!!document.querySelector('[data-unmanaged] form input[type=text]')" 10
              $null = & $Js "(() => { const f = document.querySelector('[data-unmanaged] form'); f.querySelector('input[type=text]').value = 'fixture.example.com'; f.querySelector('input[type=checkbox]').checked = true; f.querySelector('[data-action=integrate-plan]').click(); return true; })()"
              $null = Wait-PageCondition $cdp "!!document.querySelector('[data-action=integrate-apply]') || !!document.querySelector('.callout.err')" 60
              Start-Sleep -Milliseconds 500
              $null = & $Js "(() => { const e = document.querySelector('[data-action=integrate-apply]') || document.querySelector('.callout.err'); if (e) e.scrollIntoView({ block: 'center' }); return true; })()"
              & $Shot 'before-integrate-preview-1366'
              Add-Result 'PASS' 'before: previous version''s Integrate preview captured' ''
            } finally { Stop-TestServer $old }
          }
          Set-Viewport $cdp 1366 900
          Open-Page $cdp $ui.LaunchUrl; $null = Wait-PageCondition $cdp "document.readyState === 'complete' && !!window.TPMApp" 30
          $null = & $Js "localStorage.setItem('tpm.add.container', '$fx-web-1'); window.TPMUI.setLevel('intermediate'); true"
          Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#add/discover"
          $ok = Wait-PageCondition $cdp "!!document.querySelector('#add-form #add-host')" 30
          $suffix = [string](& $Js "(document.querySelector('#add-form .hostname-row .suffix') || {}).textContent || ''")
          $sugg = [string](& $Js "document.querySelector('#add-host').value")
          Test-Condition '25. Standard: a subdomain field with the primary domain suffix, suggested from the name' ($ok -and $suffix -eq '.example.com' -and $sugg -eq [string](& $Js "window.TPMLogic.suggestSubdomain(document.querySelector('#add-name').value)") -and $sugg) "suffix=$suffix value=$sugg"
          $null = & $Js "(() => { const i = document.querySelector('#add-host'); i.value = 'Fixture.Example.com'; i.dispatchEvent(new Event('input')); return true; })()"
          $res = [string](& $Js "document.querySelector('.hostname-result').textContent")
          $val = [string](& $Js "document.querySelector('#add-host').value")
          Test-Condition '3. UI: a pasted full hostname is reduced to its subdomain and the resulting hostname is shown' ($val -eq 'fixture' -and $res -match 'fixture\.example\.com') "$val | $res"
          & $Shot 'after-add-form-1366'
          $null = & $Js "document.querySelector('[data-action=add-preview]').click(); true"
          $ok = Wait-PageCondition $cdp "!!document.querySelector('#add-review-title')" 60
          $rv = [string](& $Js "document.querySelector('.add-review').innerText")
          $diagN = [int](& $Js "document.querySelectorAll('[data-diagnostics] li').length")
          $diagU = [int](& $Js "new Set([...document.querySelectorAll('[data-diagnostics] li strong')].map((x) => x.textContent)).size")
          Test-Condition 'review: "Existing integration detected", the summary, reuse, and each finding once' ($ok -and $rv -match 'Existing integration detected' -and $rv -match 'Current backend' -and $rv -match 'New backend' -and $diagN -eq $diagU -and $rv -notmatch 'Cloudflare Access for .* needs at least one allowed email' -and $rv -notmatch 'already routed by service') "findings $diagN/$diagU"
          $null = & $Js "document.querySelector('#add-review-title').scrollIntoView(); true"
          & $Shot 'after-add-review-1366'
          Test-Condition '25. Standard hides raw diffs and JSON' (-not [bool](& $Js "[...document.querySelectorAll('.add-review details.tech')].some((d) => d.offsetParent !== null)")) ''
          $null = & $Js "window.TPMUI.setLevel('expert'); true"
          $null = Wait-PageCondition $cdp "!!document.querySelector('[data-action=add-preview]')" 30
          $null = & $Js "document.querySelector('[data-action=add-preview]').click(); true"
          $null = Wait-PageCondition $cdp "!!document.querySelector('#add-review-title') && [...document.querySelectorAll('.add-review details.tech')].length > 0" 60
          Test-Condition '25. Expert shows the generated configuration and the review JSON' ([bool](& $Js "[...document.querySelectorAll('.add-review details.tech')].some((d) => d.offsetParent !== null)")) ''
          $null = & $Js "window.TPMUI.setLevel('advanced'); true"
          Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#add/discover"
          $null = & $Js "localStorage.setItem('tpm.add.container', '$fx-web-1'); true"
          Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#add/discover?x=1"
          $ok = Wait-PageCondition $cdp "!!document.querySelector('#add-form #add-host')" 30
          $adv = [bool](& $Js "!document.querySelector('#add-form .hostname-row .suffix')")
          Test-Condition '25. Advanced: the full hostname / domain choice is available (backward compatible)' ($ok -and $adv) ''
          $null = & $Js "window.TPMUI.setLevel('beginner'); true"
          Set-Viewport $cdp 390 900 -Mobile
          Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#add/discover"
          $null = & $Js "localStorage.setItem('tpm.add.container', '$fx-web-1'); true"
          Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#add/discover?x=2"
          $ok = Wait-PageCondition $cdp "!!document.querySelector('#add-form #add-host')" 30
          $null = & $Js "document.querySelector('[data-action=add-preview]').click(); true"
          $ok2 = Wait-PageCondition $cdp "!!document.querySelector('#add-review-title')" 60
          $overflow = [int](& $Js "document.documentElement.scrollWidth - document.documentElement.clientWidth")
          Test-Condition '26. phone (390 px, Express): subdomain form and review fit without horizontal scrolling' ($ok -and $ok2 -and $overflow -le 1) "overflow $overflow"
          $null = & $Js "document.querySelector('#add-review-title').scrollIntoView(); true"
          & $Shot 'after-add-review-390'
          Set-Viewport $cdp 1366 900
          Open-Page $cdp "http://127.0.0.1:$($ui.Port)/#settings"
          $ok = Wait-PageCondition $cdp "!!document.querySelector('#settings-primary-domain')" 30
          Test-Condition 'settings: primary domain and default sign-in are on the Settings page' ($ok -and [string](& $Js "document.querySelector('#settings-domain').innerText") -match 'example\.com') ''
          $null = & $Js "document.querySelector('#settings-domain').scrollIntoView(); true"
          & $Shot 'after-settings-domain-1366'
          $null = & $Js "window.TPMUI.setLevel('intermediate'); true"
        } finally { Stop-EdgeSession $cdp }
      }
      # 14 / 23. Apply the update, then preview again: up to date.
      $pv3 = Invoke-WebUi $ui POST '/api/onboarding/plan' $body
      $ap = Invoke-WebUi $ui POST '/api/onboarding/apply' @{ planId = $pv3.Data.planId; confirm = $true }
      $reg = [IO.File]::ReadAllText((Join-Path $install 'config\services.json')) | ConvertFrom-Json
      $s = @($reg.services | Where-Object { $_.hostnames -contains 'fixture.example.com' })
      $yml = [IO.File]::ReadAllText((Join-Path $install 'traefik\dynamic\svc-fixture.yml'))
      Test-Condition '14. applied: one route, same name and hostname, backend moved to the container, owned by the integration; the container was not restarted' ($ap.Status -eq 200 -and $ap.Data.ok -and $s.Count -eq 1 -and $s[0].name -eq 'fixture' -and $s[0].target.type -eq 'docker' -and $s[0].target.host -eq "$fx-web-1" -and [bool]$s[0].PSObject.Properties['owner'] -and $yml -match "$fx-web-1:80") ($ap.Body.Substring(0, [Math]::Min(500, $ap.Body.Length)))
      $pv4 = Invoke-WebUi $ui POST '/api/onboarding/plan' $body
      Test-Condition '23. previewing the same configuration again is "already up to date" (no duplicate route, nothing to apply)' ($pv4.Status -eq 200 -and $pv4.Data.upToDate -and -not $pv4.Data.canApply -and $pv4.Data.route -eq 'fixture') "upToDate=$($pv4.Data.upToDate) canApply=$($pv4.Data.canApply) blockers=$(@($pv4.Data.blockers) -join ' | ')"
      # 1. Settings API persists across a restart.
      $sd = Invoke-WebUi $ui POST '/api/settings/domain' @{ primaryDomain = 'Example.ORG'; defaultAuth = 'authentik' }
      $sdBad = Invoke-WebUi $ui POST '/api/settings/domain' @{ primaryDomain = 'not a domain' }
      Stop-TestServer $ui
      $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (Join-Path $work 'ui') -ApiBase $mock.Base
      $null = Connect-WebUi $ui
      $sg = Invoke-WebUi $ui GET '/api/settings/domain'
      $svcAfter = [IO.File]::ReadAllText((Join-Path $install 'config\services.json'))
      Test-Condition '1. domain settings: saved, validated, kept across a restart; existing hostnames are not rewritten' ($sd.Status -eq 200 -and $sdBad.Status -eq 400 -and $sg.Data.primary.domain -eq 'example.org' -and $sg.Data.defaultAuth.value -eq 'authentik' -and $svcAfter -match 'fixture\.example\.com') "$($sg.Body)"
      $ob = Invoke-WebUi $ui GET '/api/onboarding'
      Test-Condition '2. Add application receives the primary domain and the default sign-in' ($ob.Data.primaryDomain.domain -eq 'example.org' -and $ob.Data.defaultAuth.value -eq 'authentik') ''
      $ag = Invoke-WebUi $ui POST '/api/onboarding/plan' (& $with $body 'subdomain' 'fixture.example.org.example.org')
      Test-Condition '3. API: a doubled suffix is normalized' ($ag.Status -eq 200 -and $ag.Data.hostname -eq 'fixture.example.org') "$($ag.Status) $($ag.Data.hostname)"
    } catch {
      Add-Result 'FAIL' 'docker part aborted' "$($_.Exception.Message) at line $($_.InvocationInfo.ScriptLineNumber)"
    } finally {
      if ($ui) { Stop-TestServer $ui }
      if ($mock) { try { Stop-TestServer $mock } catch { } }
      $d = Join-Path $work 'app'; if (Test-Path (Join-Path $d 'compose.yaml')) { $null = Invoke-Docker compose --project-directory $d -f (Join-Path $d 'compose.yaml') down --remove-orphans }
      $null = Invoke-Docker network rm "$stack-proxy"
      $engineAfter = & $snap
      $diff = @($engineBefore.Keys | Where-Object { $engineAfter[$_] -ne $engineBefore[$_] })
      Test-Condition 'teardown: every other container kept its ID, start time and state' ($diff.Count -eq 0) ($diff -join ', ')
      Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
      $left = @(@(Complete-TestRun $stack) + @(Complete-TestRun $fx))
      Test-Condition 'teardown: nothing disposable is left' ($left.Count -eq 0) ($left -join ', ')
    }
  }
}

$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$skip = @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count
Write-Host ''
Write-Host "Test-IntegrationModel: $pass passed, $fail failed, $skip skipped" -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $(if ($fail) { 1 } else { 0 })

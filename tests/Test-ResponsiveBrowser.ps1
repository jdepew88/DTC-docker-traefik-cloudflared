#requires -version 5.1
<#
.SYNOPSIS
  Browser test of the responsive manager: the Services page in all three layout modes, connection methods, publication
  settings, the collapsible navigation and a no-horizontal-scroll sweep of the other pages. No Docker containers.

.DESCRIPTION
  Runs webui.ps1 for a throwaway install folder against the Cloudflare API mock (token, domain and tunnel chosen through
  the API, as a user would) in headless Edge. GET /api/services and /api/services/connections are answered in the page
  with fixtures: realistic long names, hostnames and backends (Apache Guacamole's apache-guacamole-guacamole:8080
  among them); the connection methods are built by the real lib\BackendResolver.psm1 from a fixture Docker inventory.
  Plan requests go to the real server (they fail for the fixture services, which is fine: the test checks that a
  destructive action asks for a preview and never applies anything by itself). Clipboard writes are recorded, not made.

  Viewports: 2560, 1920, 1440, 1280, 1024, 960, 768, 600, 390 and 320 px, with the expanded, compact and hidden
  sidebar, resized without reloading. Screenshots (dark and light) go to -ScreenshotDir.

  -Before: screenshots only (no assertions) for comparing an older version: -Repo points at its worktree.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-ResponsiveBrowser.ps1 -ScreenshotDir .\ui-screens
#>
param([string]$ScreenshotDir, [string]$Repo, [switch]$Before, [switch]$SkipPageSweep)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$here = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $Repo) { $Repo = $here }
Import-Module (Join-Path $here 'lib\BackendResolver.psm1') -Force
Import-Module (Join-Path $here 'tests\WebUiTestHelpers.psm1') -Force
Import-Module (Join-Path $here 'tests\EdgeCdp.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Before) { return }; if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
if (-not (Get-EdgePath)) { Add-Result 'SKIP' 'browser tests' 'Microsoft Edge not found'; exit 0 }

# --- Fixtures -----------------------------------------------------------------------------------------------------------
function New-Svc([string]$Name, [string]$Display, [string[]]$Hosts, [string]$Type, [string]$TargetHost, [int]$Port, [string]$Proto = 'http', [bool]$Publish = $true, [bool]$Access = $false, [bool]$Authentik = $false, [bool]$Enabled = $true, [string]$Router = 'enabled', [string]$Description = '') {
  $sv = [ordered]@{ name = $Name; displayName = $Display; description = $Description; enabled = $Enabled; hostnames = $Hosts; pathPrefix = ''; stripPrefix = $false; middlewares = @('default-headers@file')
    target = [ordered]@{ type = $Type; host = $TargetHost; port = $Port; protocol = $Proto; tlsSkipVerify = $false }; cloudflare = [ordered]@{ publish = $Publish; access = $Access } }
  if ($Authentik) { $sv.auth = [ordered]@{ provider = 'authentik'; endpoint = 'http://authentik-server:9000/outpost.goauthentik.io/auth/traefik'; layered = $Access } }
  return [ordered]@{ service = $sv; url = "$($Proto)://$($TargetHost):$Port"; rule = "Host(``$($Hosts[0])``)"; router = $Router
    exposure = $(if (-not $Publish) { 'local' } elseif ($Access) { 'access' } else { 'public' }); cloudflareManaged = @() }
}
$views = @(
  (New-Svc 'apache-guacamole' 'Apache Guacamole' @('remote.example.com') 'docker' 'apache-guacamole-guacamole' 8080 -Authentik $true -Description 'Remote desktop gateway (RDP, SSH, VNC) in the browser.')
  (New-Svc 'immich' 'Immich Photo Library and Family Backup' @('photos-family-archive.home-lab.example.com', 'immich.example.com') 'docker' 'immich-server-production-primary' 2283 -Access $true)
  (New-Svc 'jellyfin' 'Jellyfin' @('media.example.com') 'host' 'host.docker.internal' 8096 -Publish $false)
  (New-Svc 'synology-dsm' 'Synology DiskStation Manager' @('nas-diskstation-manager.example.com') 'lan' '192.168.1.20' 5001 'https')
  (New-Svc 'paperless' 'Paperless-ngx Document Management' @('documents.example.com') 'docker' 'paperless-ngx-webserver-1' 8000 -Authentik $true)
  (New-Svc 'old-wiki' 'Old wiki' @('wiki.example.com') 'docker' 'bookstack-app' 80 -Enabled $false -Router 'not loaded')
)
$inventory = @(
  [ordered]@{ name = 'apache-guacamole-guacamole'; state = 'running'; privateService = $false; networks = @([ordered]@{ name = 'proxy'; ipv4 = '172.20.0.5'; aliases = @('guacamole') }, [ordered]@{ name = 'apache-guacamole_default'; ipv4 = '172.21.0.3'; aliases = @() }); published = @() }
  [ordered]@{ name = 'apache-guacamole-guacamole-db'; state = 'running'; privateService = $true; networks = @([ordered]@{ name = 'apache-guacamole_default'; ipv4 = '172.21.0.2'; aliases = @() }); published = @([ordered]@{ port = 5432; proto = 'tcp'; hostIp = '127.0.0.1'; hostPort = 5432 }) }
  [ordered]@{ name = 'immich-server-production-primary'; state = 'running'; privateService = $false; networks = @([ordered]@{ name = 'proxy'; ipv4 = '172.20.0.7'; aliases = @() }); published = @([ordered]@{ port = 2283; proto = 'tcp'; hostIp = '0.0.0.0'; hostPort = 2283 }) }
  [ordered]@{ name = 'paperless-ngx-webserver-1'; state = 'exited'; privateService = $false; networks = @([ordered]@{ name = 'proxy'; ipv4 = ''; aliases = @() }); published = @([ordered]@{ port = 8000; proto = 'tcp'; hostIp = '127.0.0.1'; hostPort = 8010 }) }
  [ordered]@{ name = 'bookstack-app'; state = 'running'; privateService = $false; networks = @([ordered]@{ name = 'proxy'; ipv4 = '172.20.0.9'; aliases = @() }); published = @() }
)
$connections = @($views | ForEach-Object { Get-ServiceConnectionMethods -Service $_.service -Containers $inventory })
$fixtureJson = ConvertTo-Json -Depth 12 -Compress ([ordered]@{ services = [ordered]@{ installed = $true; services = $views; middlewares = @('default-headers@file'); drift = @(); issues = @(); traefikUp = $true }; connections = [ordered]@{ dockerAvailable = $true; services = $connections } })
$Shim = @'
(() => {
  const realFetch = window.fetch.bind(window);
  const F = __FIXTURES__;
  window.__calls = [];
  window.__copied = [];
  try { Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText: async (t) => { window.__copied.push(t); } } }); } catch (e) { /* ignore */ }
  const json = (o) => new Response(JSON.stringify(o), { status: 200, headers: { 'Content-Type': 'application/json' } });
  window.fetch = async (input, init) => {
    const url = new URL(typeof input === 'string' ? input : input.url, location.href);
    window.__calls.push(`${(init && init.method) || 'GET'} ${url.pathname}`);
    if (url.pathname === '/api/services') return json(F.services);
    // Cloudflare connected (token, account, tunnel): the publication choices are enabled as on a real deployment.
    if (url.pathname === '/api/setup' || url.pathname === '/api/status') {
      const r = await realFetch(input, init); if (!r.ok) return r; const o = await r.json();
      if (o.cloudflare) Object.assign(o.cloudflare, { tokenStored: true, tokenReadable: true, accountId: o.cloudflare.accountId || 'acc0000000000000000000000000001', tunnelId: o.cloudflare.tunnelId || '11111111-2222-3333-4444-555555555555' });
      return json(o);
    }
    if (url.pathname === '/api/services/connections') { await new Promise((r) => setTimeout(r, 150)); return json(F.connections); }
    return realFetch(input, init);
  };
  // Layout probes used by the test.
  window.__lay = {
    hscroll: () => document.documentElement.scrollWidth - window.innerWidth,
    visible: (el) => !!el && el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden',
    // One line, and (when full) not cut: endpoint text of a cell.
    line: (el) => { if (!el) return null; const r = el.getBoundingClientRect(); const lh = parseFloat(getComputedStyle(el).lineHeight) || 20; return { lines: Math.round(r.height / lh), cut: el.scrollWidth > el.clientWidth + 1, w: Math.round(r.width), text: el.textContent }; },
    mode: () => { const th = document.querySelector('.svc-table thead'); const host = document.querySelector('.svc-table td.svc-host');
      if (!th || getComputedStyle(th).display === 'none') return 'list'; return host && getComputedStyle(host).display !== 'none' ? 'table' : 'combined'; },
    overlaps: () => { const out = []; document.querySelectorAll('.svc-row').forEach((r) => { const cells = [...r.children].filter((c) => c.getClientRects().length);
      for (let i = 0; i < cells.length; i++) for (let j = i + 1; j < cells.length; j++) { const a = cells[i].getBoundingClientRect(); const b = cells[j].getBoundingClientRect();
        if (a.width && b.width && a.left < b.right - 1 && b.left < a.right - 1 && a.top < b.bottom - 1 && b.top < a.bottom - 1) out.push(r.dataset.service); } }); return out; },
    offscreen: () => [...document.querySelectorAll('.svc-row button, .svc-row a')].filter((b) => b.getClientRects().length && getComputedStyle(b).display !== 'none').filter((b) => { const r = b.getBoundingClientRect(); return r.right > window.innerWidth + 1 || r.left < -1; }).length,
  };
})();
'@.Replace('__FIXTURES__', $fixtureJson)

$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$work = Join-Path ([IO.Path]::GetTempPath()) "tpm-rsp-$id"
New-Item -ItemType Directory -Force -Path $work | Out-Null
if ($ScreenshotDir) { New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null; $ScreenshotDir = (Resolve-Path $ScreenshotDir).Path }
$apiToken = 'mockTok_' + [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$mock = $null; $ui = $null; $cdp = $null
$prefix = $(if ($Before) { 'before-' } else { '' })
function Js([string]$Expr) { return Invoke-PageScript $cdp $Expr }
$script:VW = 1440; $script:VH = 1000
function View([int]$W, [int]$H = 0) { if (-not $H) { $H = $(if ($W -lt 800) { 844 } else { 1000 }) }; $script:VW = $W; $script:VH = $H; Set-Viewport $cdp $W $H -Mobile:($W -lt 800); Start-Sleep -Milliseconds 350 }
function Shot([string]$Name, [switch]$Viewport) {
  if (-not $ScreenshotDir) { return }
  try {
    $null = Js 'window.scrollTo(0, 0); true'
    if (-not $Viewport) { $full = [Math]::Min(7000, [int](Js 'document.documentElement.scrollHeight')); Set-Viewport $cdp $script:VW $full -Mobile:($script:VW -lt 800); Start-Sleep -Milliseconds 300 }
    Save-PageScreenshot $cdp (Join-Path $ScreenshotDir "$prefix$Name.png")
    if (-not $Viewport) { Set-Viewport $cdp $script:VW $script:VH -Mobile:($script:VW -lt 800); Start-Sleep -Milliseconds 200 }
  } catch { Write-Host "  (screenshot $Name skipped: $($_.Exception.Message))" -ForegroundColor DarkYellow }
}
function Go([string]$Hash, [string]$Ready, [int]$Seconds = 40) {
  Open-Page $cdp "$base/?r=$([Guid]::NewGuid().ToString('N').Substring(0, 6))#$Hash"
  return (Wait-PageCondition $cdp "document.readyState === 'complete' && ($Ready)" $Seconds)
}
function SetNav([string]$Width, [bool]$Hidden) { $null = Js "localStorage.setItem('tpm.nav', '$Width'); localStorage.setItem('tpm.navHidden', '$(if ($Hidden) { 1 } else { 0 })'); true" }
$svcReady = "!!document.querySelector('.svc-row[data-service=""apache-guacamole""]') || !!document.querySelector('tr td strong') && document.body.innerText.includes('Apache Guacamole')"
$guacDest = "document.querySelector('.svc-row[data-service=""apache-guacamole""] td.svc-dest .endpoint')"

try {
  $install = New-TestInstance -Repo $Repo -Path (Join-Path $work 'instance') -StackName "tpm-rsp-$id"
  $mock = Start-CloudflareMock -Repo $here -WorkDir $work -Token $apiToken
  $ui = Start-WebUiServer -Script (Join-Path $Repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base
  $null = Connect-WebUi $ui
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $apiToken }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/domains' @{ zoneIds = @('zone00000000000000000000000000001') }
  $null = Invoke-WebUi $ui POST '/api/setup/deployment' @{ mode = 'tunnel'; tunnelChoice = 'existing'; tunnelId = '11111111-2222-3333-4444-555555555555' }
  $null = Invoke-WebUi $ui POST '/api/setup/contact' @{ email = 'owner@example.test' }
  $base = "http://127.0.0.1:$($ui.Port)"
  $cdp = Start-EdgeSession -WorkDir $work
  $null = Invoke-Cdp $cdp 'Page.addScriptToEvaluateOnNewDocument' @{ source = $Shim }
  View 1440
  Open-Page $cdp $ui.LaunchUrl
  $null = Wait-PageCondition $cdp "document.readyState === 'complete' && !!window.TPMApp" 30
  if (-not $Before) { SetNav 'expanded' $false }

  # --- Services across widths ---------------------------------------------------------------------------------------------
  $ok = Go 'services?level=intermediate' $svcReady
  Test-Condition 'services: the page renders the fixture services' $ok ''
  # Milestone 7: search, and guidance that steps aside at the higher levels.
  $total = [int](Js "document.querySelectorAll('.svc-row').length")
  $null = Js "(() => { const s = document.querySelector('#svc-search'); s.value = 'guacamole'; s.dispatchEvent(new Event('input')); })(); true"
  $shown = [int](Js "[...document.querySelectorAll('.svc-row')].filter((r) => !r.hidden).length")
  $count = [string](Js "document.querySelector('#svc-search-count').textContent")
  Test-Condition 'services: search narrows the list by name or hostname and says how many match' ($total -gt 3 -and $shown -eq 1 -and $count -eq "1 of $total shown") "total $total shown $shown '$count'"
  $null = Js "(() => { const s = document.querySelector('#svc-search'); s.value = ''; s.dispatchEvent(new Event('input')); })(); true"
  $noteInt = [bool](Js "!!document.querySelector('#svc-identity-note') && document.querySelector('#svc-identity-note').checkVisibility()")
  $null = Go 'services?level=expert' $svcReady
  $noteExp = [bool](Js "!!document.querySelector('#svc-identity-note') && document.querySelector('#svc-identity-note').checkVisibility()")
  $rowsExp = [int](Js "[...document.querySelectorAll('.svc-row')].filter((r) => !r.hidden).length")
  Test-Condition 'levels: guidance shown at Intermediate steps aside at Expert; every service row stays' ($noteInt -and -not $noteExp -and $rowsExp -eq $total) "intermediate $noteInt expert $noteExp rows $rowsExp"
  $ok = Go 'services?level=intermediate' $svcReady
  $widths = @(2560, 1920, 1440, 1280, 1024, 960, 768, 600, 390, 320)
  $modes = @{}
  foreach ($w in $widths) {
    View $w
    $null = Wait-PageCondition $cdp $svcReady 10
    if ($Before) { Shot "services-$w"; continue }
    $m = [string](Js '__lay.mode()'); $modes[$w] = $m
    $hs = [int](Js '__lay.hscroll()')
    $ov = @(Js '__lay.overlaps()')
    $off = [int](Js '__lay.offscreen()')
    Test-Condition "services ${w}px: no horizontal page scroll, no overlapping cells, every control on screen (mode: $m)" ($hs -le 1 -and $ov.Count -eq 0 -and $off -eq 0) "hscroll=$hs overlaps=$($ov -join ',') offscreen=$off"
    if ($m -eq 'table') {
      $l = Js "__lay.line($guacDest)"
      Test-Condition "services ${w}px: apache-guacamole-guacamole:8080 stays on one line, uncut" ($l -and $l.lines -le 1 -and -not $l.cut) "$($l | ConvertTo-Json -Compress)"
      $hl = Js "__lay.line(document.querySelector('.svc-row[data-service=""immich""] td.svc-host .endpoint'))"
      Test-Condition "services ${w}px: a long hostname stays on one line" ($hl -and $hl.lines -le 1) "$($hl | ConvertTo-Json -Compress)"
    } elseif ($m -eq 'combined') {
      $l = Js "__lay.line(document.querySelector('.svc-row[data-service=""apache-guacamole""] .svc-inline-dest .endpoint'))"
      Test-Condition "services ${w}px: hostname and destination are readable lines under the name; the Guacamole backend is one line" ($l -and $l.lines -le 1 -and -not $l.cut) "$($l | ConvertTo-Json -Compress)"
    } else {
      $card = Js "(() => { const r = document.querySelector('.svc-row[data-service=""apache-guacamole""]'); const vis = (s) => __lay.visible(r.querySelector(s)) && getComputedStyle(r.querySelector(s)).display !== 'none'; return { open: vis('.svc-open'), details: vis('.svc-details-btn'), menu: vis('.menu-btn'), edit: vis('.svc-edit'), columns: ['.svc-host', '.svc-dest', '.svc-route'].filter((s) => getComputedStyle(r.querySelector(s)).display !== 'none').length, routedOnce: (r.innerText.match(/Route loaded/g) || []).length, status: r.querySelector('.svc-access').innerText }; })()"
      Test-Condition "services ${w}px: compact list entry shows name, status, Open, Details and the menu (Edit moves into the menu)" ($card.open -and $card.details -and $card.menu -and -not $card.edit -and $card.columns -eq 0 -and $card.routedOnce -eq 1 -and $card.status -match 'authentik' -and $card.status -match 'Route loaded') "$($card | ConvertTo-Json -Compress)"
    }
    if ($w -in 2560, 1920, 1440, 1024, 768, 390, 320) { Shot "services-$w" }
  }
  if (-not $Before) {
    Test-Condition 'services: wide windows show the full table, intermediate widths the combined layout, phones the compact list' ($modes[2560] -eq 'table' -and $modes[1920] -eq 'table' -and $modes[1440] -eq 'table' -and $modes[960] -eq 'combined' -and $modes[768] -in 'combined', 'list' -and $modes[390] -eq 'list' -and $modes[320] -eq 'list') (($modes.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ' ')
    $words = [string](Js "document.querySelector('.svc-table').innerText")
    Test-Condition 'services: authentication indicators per layer (authentik, Cloudflare Access, App login only); no "Unprotected" label' ($words -match 'authentik sign-in' -and $words -match 'Cloudflare Access' -and $words -match 'App login only' -and $words -notmatch 'Unprotected') ''
    $stopped = Wait-PageCondition $cdp "document.querySelector('[data-ctr=""paperless""]') && document.querySelector('[data-ctr=""paperless""]').innerText.includes('exited')" 10
    Test-Condition 'services: a stopped container is shown on its row once Docker facts load' $stopped ''
    $disabled = [string](Js "document.querySelector('.svc-row[data-service=""old-wiki""]').innerText")
    Test-Condition 'services: a disabled service says "Routing off" and has no Open link' ($disabled -match 'Routing off' -and -not [bool](Js "!!document.querySelector('.svc-row[data-service=""old-wiki""] .svc-open')")) ''

    # --- Dynamic resize without reload ----------------------------------------------------------------------------------
    $null = Js "window.__marker = 1; true"
    View 1920; $a = [string](Js '__lay.mode()'); View 900; $b = [string](Js '__lay.mode()'); View 480; $c = [string](Js '__lay.mode()'); View 1600; $d = [string](Js '__lay.mode()')
    Test-Condition 'resize: the layout follows the window without a reload (table -> combined -> list -> table)' ($a -eq 'table' -and $b -eq 'combined' -and $c -eq 'list' -and $d -eq 'table' -and [int](Js 'window.__marker || 0') -eq 1) "$a $b $c $d"

    # --- Details, connection methods, copy ------------------------------------------------------------------------------
    View 1440
    $null = Js "document.querySelector('.svc-row[data-service=""apache-guacamole""] .svc-details-btn').click(); true"
    $okD = Wait-PageCondition $cdp "!document.querySelector('#svc-detail-apache-guacamole').hidden && document.querySelector('#svc-detail-apache-guacamole').innerText.includes('Docker backend')" 10
    $det = [string](Js "document.querySelector('#svc-detail-apache-guacamole').innerText")
    Test-Condition 'details: Guacamole lists the public hostname and the Docker backend; no host port is invented; its database never appears' ($okD -and $det -match 'https://remote\.example\.com' -and $det -match 'http://apache-guacamole-guacamole:8080' -and $det -match 'reachable through Traefik only' -and $det -notmatch '5432' -and $det -notmatch 'localhost') $det
    Test-Condition 'details: the Docker backend has a copy control but no browser link (it does not resolve from the desktop)' ([bool](Js "(() => { const li = document.querySelector('#svc-detail-apache-guacamole .conn-docker'); return !!li.querySelector('button[aria-label^=""Copy""]') && !li.querySelector('a'); })()")) ''
    $null = Js "document.querySelector('#svc-detail-apache-guacamole .conn-docker button[aria-label^=""Copy""]').click(); true"
    Start-Sleep -Milliseconds 300
    Test-Condition 'details: copy puts the endpoint on the clipboard' ([string](Js 'window.__copied.join(""|"")') -eq 'http://apache-guacamole-guacamole:8080') ([string](Js 'window.__copied.join(""|"")'))
    Test-Condition 'details: Identity & Access link goes to the application on the Protect applications step' ([string](Js "document.querySelector('#svc-detail-apache-guacamole a[href^=""#identity""]').getAttribute('href')") -eq '#identity/apps/apache-guacamole') ''
    Shot 'services-details-1440'
    $null = Js "document.querySelector('.svc-row[data-service=""immich""] .svc-details-btn').click(); true"
    $null = Wait-PageCondition $cdp "!document.querySelector('#svc-detail-immich').hidden" 5
    $im = [string](Js "document.querySelector('#svc-detail-immich').innerText")
    Test-Condition 'details: a published host port is a direct method (this PC and the LAN), with a browser link' ($im -match 'This PC and the local network' -and $im -match 'http://localhost:2283' -and [bool](Js "!!document.querySelector('#svc-detail-immich .conn-direct a[href=""http://localhost:2283""]')")) $im
    $null = Js "document.querySelector('.svc-row[data-service=""synology-dsm""] .svc-details-btn').click(); true"
    $null = Wait-PageCondition $cdp "!document.querySelector('#svc-detail-synology-dsm').hidden" 5
    Test-Condition 'details: a LAN device shows its configured address as the direct method' ([string](Js "document.querySelector('#svc-detail-synology-dsm').innerText") -match 'https://192\.168\.1\.20:5001') ''
    View 390
    $null = Js "document.querySelector('#svc-detail-immich').scrollIntoView(); true"
    Test-Condition 'details on a phone: no horizontal scroll with long endpoints open; Edit, health, routing and Remove are all there' ([int](Js '__lay.hscroll()') -le 1 -and [string](Js "document.querySelector('#svc-detail-immich').innerText") -match 'Edit settings' -and [string](Js "document.querySelector('#svc-detail-immich').innerText") -match 'Remove') ''
    Shot 'services-details-390'
    View 1440

    # --- Overflow menu: keyboard, destructive actions ask for a preview -------------------------------------------------
    $null = Js "window.__calls.length = 0; document.querySelector('.svc-row[data-service=""jellyfin""] .menu-btn').focus(); true"
    Send-Key $cdp 'ArrowDown'; Start-Sleep -Milliseconds 200
    $m1 = Js "(() => { const b = document.querySelector('.svc-row[data-service=""jellyfin""] .menu-btn'); const l = b.parentElement.querySelector('[role=menu]'); return { expanded: b.getAttribute('aria-expanded'), shown: !l.hidden, focus: document.activeElement.textContent }; })()"
    Send-Key $cdp 'ArrowDown'; Start-Sleep -Milliseconds 100
    $m2 = [string](Js 'document.activeElement.textContent')
    Send-Key $cdp 'Escape'; Start-Sleep -Milliseconds 200
    $m3 = Js "(() => { const b = document.querySelector('.svc-row[data-service=""jellyfin""] .menu-btn'); return { expanded: b.getAttribute('aria-expanded'), back: document.activeElement === b }; })()"
    Test-Condition 'menu: ArrowDown opens it on the first item, arrows move, Escape closes and returns focus' ($m1.expanded -eq 'true' -and $m1.shown -and $m1.focus -match 'Details' -and $m2 -match 'health' -and $m3.expanded -eq 'false' -and $m3.back) "$($m1 | ConvertTo-Json -Compress) $m2 $($m3 | ConvertTo-Json -Compress)"
    $null = Js "document.querySelector('.svc-row[data-service=""jellyfin""] .menu-btn').click(); [...document.querySelectorAll('.svc-row[data-service=""jellyfin""] [role=menuitem]')].find((b) => b.textContent.startsWith('Remove')).click(); true"
    Start-Sleep -Milliseconds 1500
    $calls = @(Js 'window.__calls')
    Test-Condition 'menu: Remove asks the server for a preview (plan) and applies nothing by itself' (@($calls | Where-Object { $_ -eq 'POST /api/services/plan' }).Count -ge 1 -and -not @($calls | Where-Object { $_ -match 'apply' }).Count) ($calls -join ', ')
    $null = Js "document.querySelectorAll('dialog[open]').forEach((d) => d.close()); true"

    # --- Publication settings -------------------------------------------------------------------------------------------
    $null = Js "document.querySelector('button[aria-label=""Edit synology-dsm""]').click(); true"
    $okF = Wait-PageCondition $cdp "!!document.querySelector('input[name=svc-exp][value=public]')" 15
    $labels = [string](Js "document.querySelector('[role=radiogroup][aria-label=Publication]').innerText")
    Test-Condition 'form: three publication modes: Public \u2014 Cloudflare Tunnel, Public \u2014 Cloudflare Tunnel + Access, Local only' ($okF -and $labels -match 'Public \u2014 Cloudflare Tunnel\s' -and $labels -match 'Public \u2014 Cloudflare Tunnel \+ Access' -and $labels -match 'Local only' -and $labels -notmatch 'Unprotected') $labels
    Test-Condition 'form: the Identity & Access note and link are shown; Access is explained as a login, not Turnstile' ([bool](Js "!!document.querySelector('#service-form-host .svc-identity-note a[href=""#identity/apps/synology-dsm""]')") -and $labels -match 'Turnstile is a separate bot check') ''
    Test-Condition 'form: an existing public service without sign-in is not asked again (no new exposure)' (-not [bool](Js "!!document.querySelector('#svc-public-ack')")) ''
    $null = Js "document.querySelector('input[name=svc-exp][value=local]').click(); true"; Start-Sleep -Milliseconds 300
    $null = Js "document.querySelector('input[name=svc-exp][value=public]').click(); true"; Start-Sleep -Milliseconds 300
    Test-Condition 'form: routing toggle (Advanced) is separate from Local only and keeps the app running' ([string](Js "document.querySelector('#service-form-host').textContent") -match 'Traefik routing on') ''
    $null = Js "document.querySelector('#service-form-host .icon-btn[aria-label=Close]').click(); true"
    $null = Js "location.hash = '#services/add'; true"
    $okA = Wait-PageCondition $cdp "!!document.querySelector('#svc-display') && !!document.querySelector('input[name=svc-exp][value=public]')" 15
    $null = Js "document.querySelector('input[name=svc-exp][value=public]').click(); true"; Start-Sleep -Milliseconds 300
    $ack = [bool](Js "!!document.querySelector('#svc-public-ack')")
    $null = Js "const i = document.querySelector('#svc-display'); i.value = 'Test app'; i.dispatchEvent(new Event('input')); [...document.querySelectorAll('#service-form-host button[type=submit]')].find((b) => b.textContent === 'Preview changes').click(); true"; Start-Sleep -Milliseconds 400
    $err = [string](Js "document.querySelector('#service-form-host form > .form-error').textContent")
    Test-Condition 'form: publishing a new app without any sign-in needs an explicit confirmation' ($okA -and $ack -and $err -match 'Confirm publishing without any sign-in') "okA=$okA ack=$ack err=$err hash=$([string](Js 'location.hash')) exp=$([string](Js "(document.querySelector('input[name=svc-exp]:checked')||{}).value"))"
    $null = Js "document.querySelector('#service-form-host .icon-btn[aria-label=Close]').click(); true"
    $null = Go 'services' $svcReady
    $null = Wait-PageCondition $cdp "!!document.querySelector('button[aria-label=""Edit apache-guacamole""]')" 20
    $null = Js "document.querySelector('button[aria-label=""Edit apache-guacamole""]').click(); true"
    $null = Wait-PageCondition $cdp "!!document.querySelector('input[name=svc-exp][value=public]')" 15
    $first = [string](Js "document.querySelector('[role=radiogroup][aria-label=Publication] input').value")
    $null = Js "document.querySelector('input[name=svc-exp][value=access]').click(); true"; Start-Sleep -Milliseconds 300
    Test-Condition 'form: with authentik, Tunnel is recommended first and Tunnel + Access warns about two sign-ins (layered)' ($first -eq 'public' -and [bool](Js "!!document.querySelector('#svc-layered')") -and -not [bool](Js "!!document.querySelector('#svc-public-ack')")) $first
    Shot 'services-form-1440'
    $null = Js "document.querySelector('#service-form-host .icon-btn[aria-label=Close]').click(); true"
  }

  # --- Navigation: expanded, compact, hidden, drawer ------------------------------------------------------------------------
  if (-not $Before) {
    View 1440
    $null = Go 'services' $svcReady
    $navInfo = { Js "(() => { const r = document.querySelector('#rail'); const c = document.querySelector('.content-col'); const rr = r.getBoundingClientRect(); return { nav: document.body.dataset.nav, rail: __lay.visible(r) ? Math.round(rr.width) : 0, left: Math.round(c.getBoundingClientRect().left), width: Math.round(c.getBoundingClientRect().width) }; })()" }
    $e = & $navInfo
    Test-Condition 'nav expanded: icons and labels, the content starts right after the sidebar' ($e.nav -eq 'expanded' -and $e.rail -ge 200 -and [Math]::Abs($e.left - $e.rail) -le 1 -and [string](Js "document.querySelector('#rail a[href=""#services""]').innerText") -match 'Services') ($e | ConvertTo-Json -Compress)
    Shot 'nav-expanded-1440' -Viewport
    $null = Js "document.querySelector('#rail-collapse').click(); true"; Start-Sleep -Milliseconds 400
    $c = & $navInfo
    $null = Js "document.querySelector('#rail a[href=""#services""]').dispatchEvent(new MouseEvent('mouseover', { bubbles: true })); true"; Start-Sleep -Milliseconds 100
    $tip = Js "(() => { const t = document.querySelector('#nav-tip'); return { shown: !t.hidden, text: t.textContent }; })()"
    $cur = [string](Js "document.querySelector('#rail a[aria-current=page]').getAttribute('href')")
    Test-Condition 'nav compact: icons only, content widens immediately, a tooltip names the icon, the active page stays highlighted' ($c.nav -eq 'compact' -and $c.rail -le 72 -and [Math]::Abs($c.left - $c.rail) -le 1 -and $c.width -gt $e.width + 120 -and $tip.shown -and $tip.text -eq 'Published Services' -and $cur -eq '#services') "$($c | ConvertTo-Json -Compress) $($tip | ConvertTo-Json -Compress) $cur"
    Shot 'nav-compact-1440' -Viewport
    $null = Js "document.querySelector('#nav-toggle').focus(); true"; Send-Key $cdp 'Enter'; Start-Sleep -Milliseconds 400
    $hd = & $navInfo
    Test-Condition 'nav hidden: the sidebar leaves the layout completely (no empty offset); the header toggle (keyboard) restores it' ($hd.nav -eq 'hidden' -and $hd.rail -eq 0 -and $hd.left -le 1 -and [string](Js "document.querySelector('#nav-toggle').getAttribute('aria-expanded')") -eq 'false' -and [string](Js "document.querySelector('#nav-toggle').getAttribute('aria-label')") -eq 'Show navigation') ($hd | ConvertTo-Json -Compress)
    Shot 'nav-hidden-1440' -Viewport
    Shot 'services-hidden-nav-1440'
    $null = Go 'overview' "!!document.querySelector('.page-head')"
    $p1 = & $navInfo
    Test-Condition 'nav: the hidden state is remembered across navigation and reloads' ($p1.nav -eq 'hidden' -and $p1.left -le 1) ($p1 | ConvertTo-Json -Compress)
    $null = Js "document.querySelector('#nav-toggle').click(); true"; Start-Sleep -Milliseconds 300
    $null = Go 'services' $svcReady
    $p2 = & $navInfo
    Test-Condition 'nav: restoring brings back the last width (compact), also after a reload' ($p2.nav -eq 'compact') ($p2 | ConvertTo-Json -Compress)
    foreach ($combo in @(@('expanded', 1920), @('compact', 1280), @('compact', 960))) {
      SetNav $combo[0] $false; View $combo[1]; $null = Go 'services' $svcReady
      Test-Condition "nav $($combo[0]) at $($combo[1])px: services has no horizontal scroll" ([int](Js '__lay.hscroll()') -le 1) ''
      Shot "services-$($combo[1])-$($combo[0])"
    }
    # Side by side: two windows of about 960px on a 1920px screen.
    SetNav 'compact' $false; View 960 1040; $null = Go 'services' $svcReady; Shot 'side-by-side-960-services' -Viewport
    $null = Js "document.querySelector('.svc-row[data-service=""apache-guacamole""] .svc-details-btn').click(); true"; Start-Sleep -Milliseconds 400; Shot 'side-by-side-960-services-details' -Viewport

    # Drawer on a phone.
    View 390
    $null = Go 'services' $svcReady
    # Headless Edge advances CSS transitions only when frames are captured: measure without motion.
    $null = Invoke-Cdp $cdp 'Emulation.setEmulatedMedia' @{ features = @(@{ name = 'prefers-reduced-motion'; value = 'reduce' }) }
    $d0 = & $navInfo
    $null = Js "document.querySelector('#nav-toggle').click(); true"; $null = Wait-PageCondition $cdp "document.querySelector('#rail').getBoundingClientRect().left === 0" 3
    $d1 = Js "(() => { const r = document.querySelector('#rail'); const c = document.querySelector('.content-col'); return { nav: document.body.dataset.nav, railVisible: __lay.visible(r), railLeft: Math.round(r.getBoundingClientRect().left), contentWidth: Math.round(c.getBoundingClientRect().width), focusInRail: r.contains(document.activeElement), contentInert: c.inert }; })()"
    Shot 'nav-drawer-390' -Viewport
    Send-Key $cdp 'Escape'; Start-Sleep -Milliseconds 400
    $d2 = Js "({ nav: document.body.dataset.nav, focus: document.activeElement && document.activeElement.id })"
    Test-Condition 'drawer: opens over the page (content keeps its full width), focus moves in; Escape closes and returns focus to the toggle' ($d0.left -le 1 -and $d1.nav -eq 'open' -and $d1.railVisible -and $d1.railLeft -eq 0 -and $d1.contentWidth -eq $d0.width -and $d1.focusInRail -and $d1.contentInert -and $d2.nav -eq 'closed' -and $d2.focus -eq 'nav-toggle') "$($d0 | ConvertTo-Json -Compress) $($d1 | ConvertTo-Json -Compress) $($d2 | ConvertTo-Json -Compress)"
    $null = Js "document.querySelector('#nav-toggle').click(); true"; Start-Sleep -Milliseconds 400
    $null = Js "document.querySelector('#rail a[href=""#overview""]').click(); true"
    $okN = Wait-PageCondition $cdp "location.hash.startsWith('#overview') && document.body.dataset.nav === 'closed'" 10
    Test-Condition 'drawer: choosing a page navigates and closes the drawer' $okN ''

    # Reduced motion and a dialog on the smallest phone.
    $null = Invoke-Cdp $cdp 'Emulation.setEmulatedMedia' @{ features = @(@{ name = 'prefers-reduced-motion'; value = 'reduce' }) }
    $tr = [string](Js "getComputedStyle(document.querySelector('#rail')).transitionDuration")
    Test-Condition 'reduced motion: the sidebar and drawer do not animate' ($tr -match '^0s(, 0s)*$') $tr
    $null = Invoke-Cdp $cdp 'Emulation.setEmulatedMedia' @{ features = @(@{ name = 'prefers-reduced-motion'; value = '' }) }
    View 320
    $null = Js "window.TPMUI.confirmDialog({ title: 'Remove Apache Guacamole?', body: 'The route apache-guacamole-guacamole:8080 and remote.example.com are removed after a preview.', okText: 'Remove', danger: true }); true"; Start-Sleep -Milliseconds 300
    $dlg = Js "(() => { const r = document.querySelector('#confirm-dialog').getBoundingClientRect(); return { l: Math.round(r.left), r: Math.round(r.right), w: window.innerWidth }; })()"
    Test-Condition 'dialogs: a confirmation dialog fits a 320px screen' ($dlg.l -ge 0 -and $dlg.r -le $dlg.w) ($dlg | ConvertTo-Json -Compress)
    Shot 'dialog-320' -Viewport
    $null = Js "document.querySelector('#confirm-dialog').close(); true"
  }

  # --- Light theme ------------------------------------------------------------------------------------------------------------
  if (-not $Before) { SetNav 'expanded' $false }
  foreach ($w in @(1440, 390)) { View $w; $null = Go 'services?theme=light' $svcReady; Shot "services-light-$w" }
  $null = Go 'services?theme=dark' $svcReady

  # --- Other pages: no horizontal page scroll ------------------------------------------------------------------------------
  if (-not $SkipPageSweep) {
    $pages = @('overview', 'explorer', 'applications', 'provision', 'catalog', 'apps', 'identity', 'cloudflare', 'backups', 'diagnostics', 'settings', 'setup', 'help')
    foreach ($w in @(1920, 1024, 390)) {
      View $w
      foreach ($pg in $pages) {
        $okP = Go $pg "!!document.querySelector('#main .page-head, #main h1') && !document.body.innerText.includes('Loading\u2026')" 25
        Start-Sleep -Milliseconds 400
        $hs = [int](Js '__lay.hscroll()')
        if (-not $Before) { Test-Condition "page $pg at ${w}px: no horizontal page scroll" ($hs -le 1) "hscroll=$hs loaded=$okP" }
        if ($w -ne 1024 -or $pg -in 'explorer', 'identity', 'catalog') { Shot "page-$pg-$w" }
      }
    }
  }
} catch {
  Add-Result 'FAIL' 'test run' "$($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
  Stop-EdgeSession $cdp
  Stop-TestServer $ui
  Stop-TestServer $mock
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
$failed = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$passed = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
Write-Host ("{0} passed, {1} failed" -f $passed, $failed)
if ($failed) { exit 1 }

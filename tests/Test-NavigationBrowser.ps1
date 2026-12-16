#requires -version 5.1
<#
.SYNOPSIS
  The consolidated navigation in headless Edge against a throwaway manager (Cloudflare mock): sidebar groups and
  entries, hub tabs, the highlighted entry and tab for every page and deep link, tab clicks and browser history,
  keyboard order, and the 390 px layout.

.DESCRIPTION
  Needs Microsoft Edge and Docker (a disposable network only; no container is created). One browser at a time.
  Nothing outside the temporary instance is read or changed.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-NavigationBrowser.ps1 -ScreenshotDir .\screens
#>
[CmdletBinding()]
param([string]$ScreenshotDir)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'lib\TraefikProxy.psm1') -Force
Import-Module (Join-Path $repo 'tests\WebUiTestHelpers.psm1') -Force
Import-Module (Join-Path $repo 'tests\EdgeCdp.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor (@{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status])
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
if ($ScreenshotDir) { New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null }
if (-not (Get-EdgePath)) { Add-Result 'SKIP' 'browser tests' 'Microsoft Edge not found'; exit 0 }

$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$work = Join-Path ([IO.Path]::GetTempPath()) "tpm-navb-$id"
New-Item -ItemType Directory -Force -Path $work | Out-Null
$apiToken = 'mockTok_' + [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$ui = $null; $mock = $null; $cdp = $null; $net = ''
function Js([string]$Expr) { return (Invoke-PageScript $cdp $Expr) }
function Shot([string]$Name) { if ($ScreenshotDir) { try { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir "$Name.png") } catch { } } }
# Every page that existed before the consolidation (kept in step with ROUTABLE_PAGES in ui-logic.test.js).
$pages = @('add', 'agent', 'applications', 'apps', 'backups', 'bundles', 'catalog', 'cloudflare', 'dashboard', 'diagnostics', 'discover',
  'explorer', 'help', 'identity', 'install', 'overview', 'projects', 'provision', 'publish', 'repositories', 'routing', 'services', 'settings', 'setup')
# The state of the navigation after a route: hash, highlighted sidebar entry, hub tabs and the current tab.
$navState = @"
JSON.stringify({
  hash: location.hash,
  rail: Array.from(document.querySelectorAll('#rail a[aria-current=page]')).map((a) => a.getAttribute('href')),
  tabs: Array.from(document.querySelectorAll('#main .hub-tabs a')).map((a) => a.getAttribute('href')),
  tab: Array.from(document.querySelectorAll('#main .hub-tabs a[aria-current=page]')).map((a) => a.getAttribute('href')),
  page: (document.querySelector('#main') || {}).dataset ? document.querySelector('#main').dataset.page : ''
})
"@
function Get-NavState { return (Js $navState | ConvertFrom-Json) }
function Open-Route([string]$Hash) {
  Open-Page $cdp "http://127.0.0.1:$($ui.Port)/$Hash"
  $p = ($Hash.TrimStart('#') -split '[/?]')[0]
  $null = Wait-PageCondition $cdp "document.querySelector('#main') && document.querySelector('#main').dataset.page === '$p' && !!document.querySelector('#main .page')" 20
  Start-Sleep -Milliseconds 300
}
try {
  $install = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName "tpm-navb-$id"
  $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token $apiToken
  $net = "tpm-navb-$id-proxy"; $null = Invoke-Docker network create $net
  $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base
  $null = Connect-WebUi $ui
  $null = Invoke-WebUi $ui POST '/api/cloudflare/token' @{ token = $apiToken }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/domains' @{ zoneIds = @('zone00000000000000000000000000001') }
  $null = Invoke-WebUi $ui POST '/api/cloudflare/select' @{ accountId = 'acc0000000000000000000000000001'; tunnelId = '11111111-2222-3333-4444-555555555555' }

  $cdp = Start-EdgeSession -WorkDir $work
  Set-Viewport $cdp 1920 1080
  Open-Page $cdp $ui.LaunchUrl
  $null = Wait-PageCondition $cdp "document.readyState === 'complete' && !!window.TPMPages && !!window.TPMLogic" 30
  Open-Route '#overview'
  Shot 'nav-overview-1920'

  # --- Sidebar --------------------------------------------------------------------------------------------------
  $rail = Js @"
JSON.stringify({
  sections: Array.from(document.querySelectorAll('#rail h2')).map((e) => e.textContent.trim()),
  links: Array.from(document.querySelectorAll('#rail a')).map((a) => a.getAttribute('href') + '|' + a.textContent.trim())
})
"@ | ConvertFrom-Json
  $expectSections = @('Deployment', 'Manage', 'Infrastructure', 'Maintenance', 'Resources')
  Test-Condition 'sidebar: Deployment, Manage, Infrastructure, Maintenance, Resources in that order' ((@($rail.sections) -join ',') -eq ($expectSections -join ',')) (@($rail.sections) -join ',')
  $expectLinks = @('#projects|Switch deployment', '#overview|Overview', '#applications|Applications', '#services|Published Services', '#identity|Identity & Access',
    '#cloudflare|Cloudflare', '#dashboard|Traefik', '#backups|Backups', '#diagnostics|Diagnostics', '#settings|Settings', '#agent|Claude Code', '#help|Help & Learning')
  Test-Condition 'sidebar: the deployment switcher and the 11 entries, with their names' ((@($rail.links) -join ';') -eq ($expectLinks -join ';')) (@($rail.links) -join ';')
  Test-Condition 'sidebar: no Setup journey, Explorer, New app, Catalog or Installed apps entry after installation' (-not (@($rail.links) | Where-Object { $_ -match '^#(setup|explorer|provision|catalog|apps)\|' })) (@($rail.links) -join ';')

  # --- Every page: highlighted sidebar entry and hub tab come from the shared model ------------------------------
  $bad = New-Object System.Collections.ArrayList
  foreach ($p in $pages) {
    Open-Route "#$p"
    $s = Get-NavState
    $exp = Js "JSON.stringify({ hub: TPMLogic.navHubFor('$p'), tabs: TPMLogic.navTabs('$p').map((t) => '#' + t.page), tab: TPMLogic.navTabs('$p').filter((t) => t.current).map((t) => '#' + t.page) })" | ConvertFrom-Json
    $why = @()
    if ($s.page -ne $p) { $why += "page=$($s.page)" }
    if ((@($s.rail) -join ',') -ne "#$($exp.hub)") { $why += "rail=$(@($s.rail) -join ',')" }
    if ((@($s.tabs) -join ',') -ne (@($exp.tabs) -join ',')) { $why += "tabs=$(@($s.tabs) -join ',')" }
    if ((@($s.tab) -join ',') -ne (@($exp.tab) -join ',')) { $why += "tab=$(@($s.tab) -join ',')" }
    if ($why) { $null = $bad.Add("#${p}: $($why -join ' ')") }
  }
  Test-Condition "pages: all $($pages.Count) pages open by their own link, with exactly one sidebar entry and the right hub tab highlighted" (-not $bad.Count) ($bad -join ' | ')

  # --- Deep links with a sub-route keep their hub --------------------------------------------------------------
  $deep = @(
    @('#install/echo', '#applications', '#add'),
    @('#apps/whoami', '#applications', '#applications'),
    @('#catalog', '#applications', '#add'),
    @('#provision', '#applications', '#add'),
    @('#explorer', '#overview', ''),
    @('#explorer/traefik', '#overview', ''),
    @('#discover', '#applications', '#add'),
    @('#routing', '#services', ''),
    @('#setup', '#settings', '')
  )
  $bad = New-Object System.Collections.ArrayList
  foreach ($d in $deep) {
    Open-Route $d[0]
    $s = Get-NavState
    if ($s.hash -ne $d[0] -or (@($s.rail) -join ',') -ne $d[1] -or (@($s.tab) -join ',') -ne $d[2]) { $null = $bad.Add("$($d[0]): hash=$($s.hash) rail=$(@($s.rail) -join ',') tab=$(@($s.tab) -join ',')") }
  }
  Test-Condition 'deep links: #install/<app>, #apps/<name>, #explorer, #explorer/<component>, #discover, #routing and #setup keep their address and highlight their hub' (-not $bad.Count) ($bad -join ' | ')
  # The Explorer is a section of the one Overview page: #explorer opens the Overview (no tabs) at its request flow.
  Open-Route '#explorer'
  $tX = Get-Date
  $okX = Wait-PageCondition $cdp "!!document.querySelector('#main h1') && document.querySelector('#main h1').textContent === 'Overview' && !!document.querySelector('#overview-flow') && !document.querySelector('#main .hub-tabs')" 90
  Write-Host ("overview after #explorer: {0:N1} s" -f ((Get-Date) - $tX).TotalSeconds)
  $tX = Get-Date; $null = Wait-PageCondition $cdp "!!document.querySelector('[data-xp-ready]')" 90
  Write-Host ("request flow ready: {0:N1} s more" -f ((Get-Date) - $tX).TotalSeconds)
  Open-Route '#overview'; $tX = Get-Date
  $null = Wait-PageCondition $cdp "!!document.querySelector('[data-xp-ready]') && document.querySelectorAll('.fd-card').length === 3" 90
  Write-Host ("fresh #overview fully loaded: {0:N1} s" -f ((Get-Date) - $tX).TotalSeconds)
  Test-Condition 'overview: one page without tabs; #explorer opens it at the request flow' $okX (Js "JSON.stringify({ h1: (document.querySelector('#main h1') || {}).textContent, tabs: !!document.querySelector('#main .hub-tabs'), flow: !!document.querySelector('#overview-flow'), page: document.querySelector('#main').dataset.page, text: document.querySelector('#main').innerText.slice(0, 300), errors: window.__errs || '' })")
  Open-Route '#install/echo'
  Shot 'nav-install-deeplink-1920'

  # --- Hub tabs: plain links, browser history ------------------------------------------------------------------
  Open-Route '#applications'
  Shot 'nav-applications-1920'
  Test-Condition 'hub tabs: Applications shows All applications and Add application (installed apps, catalog and imports are inside them)' ((Js "Array.from(document.querySelectorAll('#main .hub-tabs a')).map((a) => a.textContent.trim()).join('|')") -eq 'All applications|Add application') (Js "Array.from(document.querySelectorAll('#main .hub-tabs a')).map((a) => a.textContent.trim()).join('|')")
  Test-Condition 'hub tabs: the tab bar is a labelled navigation landmark' ((Js "(document.querySelector('#main .hub-tabs') || {}).tagName + '|' + (document.querySelector('#main .hub-tabs') || { getAttribute: () => '' }).getAttribute('aria-label')") -eq 'NAV|Applications sections') ''
  $null = Js "document.querySelector('#main .hub-tabs a[href=""#add""]').click()"
  $null = Wait-PageCondition $cdp "document.querySelector('#main').dataset.page === 'add'" 20
  $s = Get-NavState
  Test-Condition 'hub tabs: clicking Add application opens #add, keeps Applications highlighted and marks its tab' ($s.hash -eq '#add' -and (@($s.rail) -join ',') -eq '#applications' -and (@($s.tab) -join ',') -eq '#add') ($s | ConvertTo-Json -Compress)
  $null = Js "history.back()"
  $null = Wait-PageCondition $cdp "document.querySelector('#main').dataset.page === 'applications'" 20
  $s = Get-NavState
  Test-Condition 'history: Back returns from a tab to the hub page' ($s.hash -eq '#applications' -and (@($s.tab) -join ',') -eq '#applications') ($s | ConvertTo-Json -Compress)
  $null = Js "history.forward()"
  $null = Wait-PageCondition $cdp "document.querySelector('#main').dataset.page === 'add'" 20
  Test-Condition 'history: Forward goes to the tab again' ((Get-NavState).hash -eq '#add') ''

  # --- Keyboard: the tabs come right after the sidebar and before the page content ------------------------------
  Open-Route '#applications'
  $order = Js @"
(() => {
  const f = Array.from(document.querySelectorAll('a[href], button:not([disabled]), input, select, textarea, [tabindex]:not([tabindex="-1"])'))
    .filter((e) => e.offsetParent !== null || e.getClientRects().length);
  const tabs = f.filter((e) => e.closest('.hub-tabs'));
  const firstPage = f.find((e) => e.closest('#main .page'));
  return tabs.length === 2 && (!firstPage || f.indexOf(tabs[1]) < f.indexOf(firstPage)) && tabs.every((t) => t.tabIndex === 0);
})()
"@
  Test-Condition 'keyboard: the Applications tabs are focusable and come before the page content' ($order -eq $true) ''

  # --- Single highlighted entry; level switch keeps the hub ------------------------------------------------------
  Open-Route '#catalog?level=expert'
  $s = Get-NavState
  Test-Condition 'levels: switching the detail level on a tab page keeps the hub and tab' ((@($s.rail) -join ',') -eq '#applications' -and (@($s.tab) -join ',') -eq '#add') ($s | ConvertTo-Json -Compress)

  # --- 390 px ---------------------------------------------------------------------------------------------------
  Set-Viewport $cdp 390 844 -Mobile
  Open-Route '#applications?level=beginner'
  Shot 'nav-applications-390'
  Test-Condition 'layout 390 px: no page-wide horizontal scrolling; the tab bar scrolls on its own' (Js "document.documentElement.scrollWidth <= window.innerWidth + 1 && (() => { const t = document.querySelector('#main .hub-tabs'); return !!t && t.clientWidth <= window.innerWidth && getComputedStyle(t).overflowX !== 'visible'; })()") (Js "document.documentElement.scrollWidth + ' > ' + window.innerWidth")
  Test-Condition 'layout 390 px: the current tab is visible inside the tab bar' (Js "(() => { const t = document.querySelector('#main .hub-tabs'); const a = t.querySelector('a[aria-current=page]'); const r = a.getBoundingClientRect(), b = t.getBoundingClientRect(); return r.left >= b.left - 1 && r.right <= b.right + 1; })()") ''
  Open-Route '#install/echo'
  Shot 'nav-install-deeplink-390'
  Test-Condition 'layout 390 px: a deep link to a tab further right still shows the tab bar without page overflow' (Js "document.documentElement.scrollWidth <= window.innerWidth + 1 && !!document.querySelector('#main .hub-tabs a[aria-current=page]')") ''
  Open-Route '#overview'
  Shot 'nav-overview-390'
  $null = Js "(() => { const b = document.querySelector('#nav-toggle, .nav-toggle, [aria-controls=rail]'); if (b) b.click(); return !!b; })()"
  Start-Sleep -Milliseconds 400
  Shot 'nav-drawer-390'

  $errs = @($cdp.Errors)
  Test-Condition 'console: no script errors' (-not $errs.Count) (($errs | Select-Object -First 3) -join ' | ')
} catch {
  Add-Result 'FAIL' 'run' $_.Exception.Message
} finally {
  if ($cdp) { Stop-EdgeSession $cdp }
  if ($ui) { Stop-TestServer $ui }
  if ($mock) { New-Item -ItemType File -Force -Path $mock.StopFile | Out-Null; Start-Sleep -Milliseconds 300; Stop-Process -Id $mock.Process.Id -Force -ErrorAction SilentlyContinue }
  if ($net) { $null = Invoke-Docker network rm $net }
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
$failed = @($script:Results | Where-Object { $_.Status -eq 'FAIL' })
Write-Host ''
Write-Host ('{0} passed, {1} failed, {2} skipped' -f @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count, $failed.Count, @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count)
if ($failed.Count) { exit 1 }

#requires -version 5.1
<#
.SYNOPSIS
  Browser test of the application removal dialog (1.6.1) and the scoped findings of a route-removal preview, at all four
  experience levels on desktop and phone, without Docker (small memory footprint).

.DESCRIPTION
  Runs webui.ps1 for a throwaway install folder (Cloudflare API mock) in headless Edge. An in-page stand-in answers
  GET /api/health (a DTC-managed media recorder published with authentik, and a LAN service published by DTC), the
  removal preview and apply calls (shaped as lib\AppRemoval.psm1 returns them) and one route-removal plan whose 17
  validation findings all belong to other services. Covers: Remove on the application row, the three operations
  (unavailable ones with their reason), the inventory (tunnel hostname route versus the tunnel, data kept by default,
  recordings outside the application folder never deleted), the apply gate (review box; typed project name for a
  permanent deletion), the result with a failed step and Review again, and the collapsed unrelated findings.
  Screenshots: the dialog for each operation at Beginner, Intermediate, Advanced and Expert, desktop and phone.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\tests\Test-RemovalBrowser.ps1 -ScreenshotDir .\removal-screens
#>
param([string]$ScreenshotDir)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Import-Module (Join-Path $repo 'tests\WebUiTestHelpers.psm1') -Force
Import-Module (Join-Path $repo 'tests\EdgeCdp.psm1') -Force
$script:Results = New-Object System.Collections.ArrayList
function Add-Result([string]$Status, [string]$Name, [string]$Detail) {
  $null = $script:Results.Add([pscustomobject]@{ Status = $Status; Test = $Name; Detail = $Detail })
  $color = @{ PASS = 'Green'; FAIL = 'Red'; SKIP = 'DarkYellow' }[$Status]
  Write-Host ('[{0}] {1}  {2}' -f $Status, $Name, $Detail) -ForegroundColor $color
}
function Test-Condition([string]$Name, [bool]$Condition, [string]$Detail = '') { if ($Condition) { Add-Result 'PASS' $Name '' } else { Add-Result 'FAIL' $Name $Detail } }
if (-not (Get-EdgePath)) { Add-Result 'SKIP' 'browser tests' 'Microsoft Edge not found'; exit 0 }

$Shim = @'
(() => {
  window.__errs = [];
  window.addEventListener('error', (e) => window.__errs.push(String(e.message)));
  window.addEventListener('unhandledrejection', (e) => window.__errs.push(String(e.reason && e.reason.message || e.reason)));
  const realFetch = window.fetch.bind(window);
  const st = window.__rmmock = { calls: [] };
  const json = (o, status) => new Response(JSON.stringify(o), { status: status || 200, headers: { 'Content-Type': 'application/json' } });
  const route = (name, host, extra) => Object.assign({ name, enabled: true, hostnames: [host], publish: true, access: false, auth: '', publicUrl: `https://${host}/`, localUrl: `http://${host}/`, target: { type: 'docker', host: name, port: 80, protocol: 'http' }, middlewares: ['default-headers@file'] }, extra || {});
  const health = () => ({ checkedAt: '2026-12-17T10:00:00', installed: true, mode: 'tunnel', core: { state: 'ok', tone: 'ok', label: 'Healthy', summary: '', components: [] }, subsystems: [], counts: { total: 2, running: 1, external: 1, stopped: 0, problem: 0, starting: 0, notChecked: 0, alerts: 0 },
    preferences: [], applications: [
      { id: 'dtc:channels-dvr', name: 'Channels DVR Server', kind: 'dtc-managed', project: 'channels-dvr', management: { by: 'DTC', canControl: true, note: '' }, preference: 'on-demand', preferenceDefault: 'on-demand',
        status: { key: 'running-healthy', label: 'Running', tone: 'ok', reason: 'Running; its health check passes.', evidence: [] }, bucket: 'running', network: { configured: ['traefik-proxy'], attached: ['traefik-proxy'], active: 'attached', text: "Attached to 'traefik-proxy'." }, primary: 'channels-dvr',
        lastStartedAt: '', lastStoppedAt: '', exitCode: null, containers: [{ name: 'channels-dvr', image: 'fancybits/channels-dvr:latest', state: 'running', health: 'healthy', networks: ['traefik-proxy'], ports: [{ port: '8089', protocol: 'tcp', hostIp: '127.0.0.1', hostPort: '8089' }] }],
        routes: [route('channels-dvr-server', 'channels-dvr.example.test', { auth: 'authentik', target: { type: 'docker', host: 'channels-dvr', port: 8089, protocol: 'http' } })], localUrl: 'http://127.0.0.1:8089/', publicUrl: 'https://channels-dvr.example.test/', routeUrl: '' },
      { id: 'route:nas', name: 'NAS', kind: 'lan', project: '', management: { by: 'Another computer on the network', canControl: false, note: 'Runs outside Docker.' }, preference: 'external', preferenceDefault: 'external',
        status: { key: 'external-not-checked', label: 'Not checked', tone: 'neutral', reason: 'Outside Docker; not checked yet.', evidence: [] }, bucket: 'external', network: null, primary: '', lastStartedAt: '', lastStoppedAt: '', exitCode: null, containers: [],
        routes: [route('nas', 'nas.example.test', { publish: false, publicUrl: '', target: { type: 'lan', host: '192.0.2.10', port: 5000, protocol: 'http' } })], localUrl: '', publicUrl: '', routeUrl: 'http://nas.example.test/', address: '192.0.2.10:5000' }] });
  const OPS = { unpublish: ['Unpublish', 'Unpublish application', 'Removes its published addresses (Traefik route, DNS record, tunnel hostname route) and its sign-in protection. The application keeps running and its data stays.'],
    uninstall: ['Uninstall', 'Uninstall application', 'Unpublishes it and removes its containers. Its data and downloaded Docker images are kept, so it can be installed again with the same data.'],
    everything: ['Remove everything', 'Remove everything', 'Uninstalls it and, only where you choose, permanently deletes its data, its unused Docker images and the sign-in resources created for it.'] };
  const ops = (managed) => Object.keys(OPS).map((k) => ({ id: k, label: OPS[k][0], title: OPS[k][1], summary: OPS[k][2], available: managed || k === 'unpublish', reason: managed || k === 'unpublish' ? '' : 'It runs outside Docker (on Windows or another computer). DTC only routes to it.' }));
  const item = (action, text, detail, permanent) => ({ action, text, detail: detail || '', permanent: !!permanent, id: '' });
  const plan = (b) => {
    const managed = b.app === 'dtc:channels-dvr';
    const op = b.operation; const un = op !== 'unpublish'; const all = op === 'everything';
    const data = all && !!b.deleteData; const images = all && !!b.deleteImages; const auth = b.removeAuth === null || b.removeAuth === undefined ? all : !!b.removeAuth;
    if (!managed) {
      return { app: { id: b.app, name: 'NAS', kind: 'outside', project: '', folder: '' }, operation: op, operations: ops(false), options: { deleteData: false, deleteImages: false, removeAuth: false },
        sections: [{ id: 'traefik', title: 'Traefik configuration', items: [item('remove', 'Route nas (nas.example.test)', 'traefik\\dynamic\\svc-nas.yml')] },
          { id: 'kept', title: 'Left untouched', items: [item('keep', 'Docker, Traefik, cloudflared, the socket proxy and authentik (outpost, flows, users, groups, policies) are never changed by a removal.')] }],
        steps: [{ id: 'recovery-point:config', kind: 'recovery-point', target: 'config', label: 'Save a recovery point', destructive: false }, { id: 'route:nas', kind: 'route', target: 'nas', label: 'Remove route nas', destructive: false }],
        blockers: op === 'unpublish' ? [] : [{ id: 'operation.unavailable', message: 'It runs outside Docker (on Windows or another computer). DTC only routes to it.', preExisting: true }], warnings: [], unrelatedFindings: 17, permanent: false, typedConfirmation: '', canApply: op === 'unpublish', key: `k-nas-${op}` };
    }
    const sections = [
      { id: 'containers', title: 'Containers', items: [un ? item('remove', 'channels-dvr (running: stopped first)', 'Image fancybits/channels-dvr:latest') : item('keep', 'channels-dvr keeps running')] },
      { id: 'traefik', title: 'Traefik configuration', items: [item('remove', 'Route channels-dvr-server (channels-dvr.example.test)', 'traefik\\dynamic\\svc-channels-dvr-server.yml')] },
      { id: 'dns', title: 'DNS records', items: [item('remove', 'Delete DNS record channels-dvr.example.test CNAME 11111111-2222-3333-4444-555555555555.cfargotunnel.com', 'The hostname stops resolving.')] },
      { id: 'tunnel', title: 'Tunnel hostname routes', items: [item('remove', 'Remove tunnel route channels-dvr.example.test -> traefik:80', "Only this hostname's route is removed from the tunnel 'home-tunnel'. The tunnel itself stays and keeps serving your other hostnames.")] },
      { id: 'auth', title: 'Sign-in (authentik)', items: [item('remove', 'Sign-in check (authentik ForwardAuth) on channels-dvr.example.test', 'Removed together with the route, so the address never answers without sign-in.'), item('remove', "Unassign provider 'dm-channels-dvr-server' from the authentik outpost", 'The outpost stops serving it; the outpost itself stays.')]
        .concat(auth ? [item('remove', "Delete authentik application and proxy provider 'dm-channels-dvr-server'", 'Created by DTC for this route only. Its 1 access rule(s) go with it; the groups and users they name stay.', true)] : []) },
    ];
    if (un) {
      sections.push({ id: 'data', title: 'Application data', items: [
        data ? item('delete', 'Volume channels-dvr_config', 'Permanently deleted (mounted at /channels-dvr).', true) : item('keep', 'Volume channels-dvr_config', 'Kept.'),
        item('keep', 'Folder L:\\DVR', 'Kept: outside the application\'s folder (for example media, recordings or a share): never deleted by DTC.'),
        data ? item('delete', 'Files DTC generated in C:\\Users\\you\\.docker\\projects\\channels-dvr: compose.yaml, .env, README.md', 'Deleted. The folder itself is removed only when nothing else (for example backups) is left in it.', true) : item('keep', 'Application folder C:\\Users\\you\\.docker\\projects\\channels-dvr (compose.yaml, .env, README.md)', 'Kept.')] });
      sections.push({ id: 'images', title: 'Docker images', items: [images ? item('delete', 'Image fancybits/channels-dvr:latest', 'Deleted (it can be downloaded again).') : item('keep', 'Image fancybits/channels-dvr:latest', 'Kept.')] });
    }
    const kept = [item('keep', 'Network traefik-proxy', 'kept: the shared proxy network'), item('keep', 'Docker, Traefik, cloudflared, the socket proxy and authentik (outpost, flows, users, groups, policies) are never changed by a removal.')];
    if (!auth) kept.unshift(item('keep', "authentik application and provider 'dm-channels-dvr-server' (created for this route; kept because you did not choose to remove sign-in resources)"));
    sections.push({ id: 'kept', title: 'Left untouched', items: kept });
    const steps = [['recovery-point', 'config'], ['route', 'channels-dvr-server'], ['authentik', 'channels-dvr-server']].concat(un ? [['containers', 'channels-dvr']] : [])
      .concat(data ? [['volume', 'channels-dvr_config'], ['files', 'C:\\Users\\you\\.docker\\projects\\channels-dvr']] : []).concat(images ? [['image', 'sha256:438e']] : []).concat(un ? [['record', 'channels-dvr']] : [])
      .map(([kind, target]) => ({ id: `${kind}:${target}`, kind, target, label: `${kind} ${target}`, destructive: ['volume', 'files'].includes(kind) }));
    const warnings = un ? [{ id: 'containers.running', severity: 'info', message: 'Its running containers are stopped and removed.', preExisting: false }] : [];
    if (data) warnings.push({ id: 'data.no-backup', message: 'No DTC backup of this application exists. Deleted data cannot be recovered unless you have another backup.', preExisting: false });
    return { app: { id: b.app, name: 'Channels DVR Server', kind: 'managed', project: 'channels-dvr', folder: 'C:\\Users\\you\\.docker\\projects\\channels-dvr' }, operation: op, operations: ops(true), options: { deleteData: data, deleteImages: images, removeAuth: auth },
      sections, steps, blockers: [], warnings, unrelatedFindings: 17, permanent: data, typedConfirmation: data ? 'channels-dvr' : '', canApply: true, key: `k-${op}-${data}-${images}-${auth}` };
  };
  const servicesPlan = () => ({ planId: 'sp1', summary: "Remove service 'dispatcharr'", notes: [], traefik: { changes: [{ file: 'traefik\\dynamic\\svc-dispatcharr.yml', action: 'remove', diff: ['- http:'] }], issues: [], registryChanged: true, fileChanges: 1 },
    cloudflare: { connected: true, actions: [{ id: 'dns:dispatcharr', step: 'dns', kind: 'delete', hostname: 'dispatcharr.example.test', summary: 'Delete DNS record dispatcharr.example.test CNAME 1111.cfargotunnel.com', detail: 'The hostname stops resolving.', overwrite: false }], notes: [], errors: [], manualSteps: [] },
    canApply: true, hasWork: true, backend: null, backendUrl: '', needsBackendAck: false, diagnostics: [],
    context: { change: [], resolved: 1, otherErrors: 0, introducedOthers: [], others: Array.from({ length: 17 }, (x, i) => ({ service: ['photos', 'nas', 'pc-tool', 'wiki'][i % 4], level: 'Warning', field: i % 2 ? 'target.host' : 'target.tlsSkipVerify', message: i % 2 ? `The container app-${i} must be attached to the shared proxy network` : `Certificate verification is disabled for app-${i}`, preExisting: true })) } });
  window.fetch = async (input, init) => {
    const url = new URL(typeof input === 'string' ? input : input.url, location.href);
    const method = ((init && init.method) || 'GET').toUpperCase();
    if (url.pathname === '/api/health') return json(health());
    const ours = url.pathname.startsWith('/api/apps/removal') || url.pathname === '/api/applications' || url.pathname === '/api/services/plan';
    if (!ours) return realFetch(input, init);
    const body = init && init.body ? JSON.parse(init.body) : null;
    st.calls.push({ method, path: url.pathname, body });
    switch (url.pathname) {
      case '/api/applications': return json({ contractVersion: 1, modes: {}, applications: [], unmanaged: [], entryPoints: [] });
      case '/api/services/plan': return json(servicesPlan());
      case '/api/apps/removal/plan': return json(plan(body));
      case '/api/apps/removal/apply': {
        const p = plan(body);
        if (body.key !== p.key) return json({ error: 'changed' }, 409);
        if (p.typedConfirmation && body.confirmText !== p.typedConfirmation) return json({ error: `Type ${p.typedConfirmation} to confirm the permanent deletion.` }, 400);
        const fail = body.operation === 'everything';
        const steps = p.steps.map((s) => ({ id: s.id, kind: s.kind, label: s.label, status: fail && s.kind === 'authentik' ? 'failed' : fail && s.kind === 'record' ? 'not-run' : 'done',
          message: fail && s.kind === 'authentik' ? "authentik's API cannot be reached, so its objects for this route were not changed. The route is gone, so nothing is reachable without sign-in. Retry when authentik runs." : '' }));
        return json({ ok: !fail, operation: body.operation, app: p.app, steps, retry: fail, message: fail ? '2 step(s) did not complete. Nothing that finished is repeated when you retry.' : 'Channels DVR Server: uninstall application completed.' });
      }
      default: return json({ error: 'not in this test' }, 404);
    }
  };
})();
'@

$id = [Guid]::NewGuid().ToString('N').Substring(0, 6)
$work = Join-Path ([IO.Path]::GetTempPath()) "tpm-rmb-$id"
New-Item -ItemType Directory -Force -Path $work | Out-Null
if ($ScreenshotDir) { New-Item -ItemType Directory -Force -Path $ScreenshotDir | Out-Null; $ScreenshotDir = (Resolve-Path $ScreenshotDir).Path }
$mock = $null; $ui = $null; $cdp = $null
function Js([string]$Expr) { return Invoke-PageScript $cdp $Expr }
function Shot([string]$Name) { if (-not $ScreenshotDir) { return }; try { Save-PageScreenshot $cdp (Join-Path $ScreenshotDir "$Name.png") } catch { Write-Host "  (screenshot $Name skipped: $($_.Exception.Message))" } }
function ShotTall([string]$Name, [int]$W = 1366, [int]$H = 900) { if (-not $ScreenshotDir) { return }; Set-Viewport $cdp $W 2600 -Mobile:($W -lt 800); Start-Sleep -Milliseconds 500; Shot $Name; Set-Viewport $cdp $W $H -Mobile:($W -lt 800) }
function Click([string]$Sel) { return (Js "(() => { const e = document.querySelector('$Sel'); if (!e) return 'missing'; if (e.disabled) return 'disabled'; e.click(); return 'ok'; })()") }
function Wait([string]$Cond, [int]$Seconds = 15) { return (Wait-PageCondition $cdp $Cond $Seconds) }
function Calls([string]$Path) { return @((Js "JSON.stringify(window.__rmmock.calls.filter((c) => c.path === '$Path'))") | ConvertFrom-Json) }
function Text([string]$Sel) { return [string](Js "(() => { const e = document.querySelector('$Sel'); return e ? e.innerText : ''; })()") }
function Visible([string]$Sel) { return [bool](Js "(() => { const e = document.querySelector('$Sel'); return !!e && !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length); })()") }
function Overflow { return [bool](Js "(() => { const d = document.querySelector('#removal-dialog .dialog-scroll'); const f = document.querySelector('#removal-foot'); return (d && d.scrollWidth > d.clientWidth + 1) || (f && f.scrollWidth > f.clientWidth + 1) || document.documentElement.scrollWidth > window.innerWidth + 1; })()") }
$dialogReady = "!!document.querySelector('#removal-dialog[open] #removal-summary')"
function Open-Removal([string]$Level, [string]$App = 'dtc:channels-dvr') {
  Open-Page $cdp "$base/?r=$([Guid]::NewGuid().ToString('N').Substring(0, 6))#applications?level=$Level"
  $null = Wait "!!document.querySelector('.app-row[data-app=""$App""] [data-action=removal]')" 30
  $null = Click ".app-row[data-app=""$App""] [data-action=removal]"
  return (Wait $dialogReady 15)
}
function Choose([string]$Op) { $null = Js "(() => { const r = document.querySelector('#removal-ops input[data-op=$Op]'); r.checked = true; r.dispatchEvent(new Event('change')); return true; })()"; return (Wait "document.querySelector('#removal-ops input[data-op=$Op]').checked && !!document.querySelector('#removal-summary')" 10) }

try {
  $install = New-TestInstance -Repo $repo -Path (Join-Path $work 'instance') -StackName "tpm-rmb-$id"
  $mock = Start-CloudflareMock -Repo $repo -WorkDir $work -Token ('mockTok_' + [Guid]::NewGuid().ToString('N'))
  $ui = Start-WebUiServer -Script (Join-Path $repo 'webui.ps1') -InstallPath $install -WorkDir (New-Item -ItemType Directory -Force -Path (Join-Path $work 'ui')).FullName -ApiBase $mock.Base
  $base = "http://127.0.0.1:$($ui.Port)"
  $cdp = Start-EdgeSession -WorkDir $work
  $null = Invoke-Cdp $cdp 'Page.addScriptToEvaluateOnNewDocument' @{ source = $Shim }
  Set-Viewport $cdp 1366 900
  Open-Page $cdp $ui.LaunchUrl
  $null = Wait "document.readyState === 'complete' && !!window.TPMApp" 30

  # --- The dialog from the Applications page ---------------------------------------------------------------------------
  $ok = Open-Removal 'intermediate'
  $first = @(Calls '/api/apps/removal/plan')[0]
  Test-Condition 'row: Remove opens the removal dialog for the application; a DTC-managed application opens on Uninstall' ($ok -and $first.body.app -eq 'dtc:channels-dvr' -and $first.body.operation -eq 'uninstall' -and [bool](Js "document.querySelector('#removal-ops input[data-op=uninstall]').checked") -and (Text '#removal-title') -eq 'Remove Channels DVR Server') ''
  $opsText = Text '#removal-ops'
  Test-Condition 'operations: Unpublish, Uninstall and Remove everything are offered, each explained' ($opsText -match 'Unpublish application' -and $opsText -match 'Uninstall application' -and $opsText -match 'Remove everything' -and $opsText -match 'keeps running and its data stays') $opsText
  $secs = (Js "JSON.stringify([...document.querySelectorAll('.removal-section')].map((s) => s.dataset.section))")
  Test-Condition 'inventory: containers, Traefik, DNS records, tunnel hostname routes, sign-in, data, images and what stays are each listed' ($secs -eq '["containers","traefik","dns","tunnel","auth","data","images","kept"]') $secs
  $tun = Text '.removal-section[data-section=tunnel]'
  Test-Condition 'tunnel: the hostname route is removed and the tunnel itself is explicitly kept' ($tun -match 'Remove tunnel route channels-dvr\.example\.test' -and $tun -match 'The tunnel itself stays') $tun
  $dataText = Text '.removal-section[data-section=data]'
  Test-Condition 'data: by default everything is kept; recordings outside the application folder are never deleted' (-not [bool](Js "!!document.querySelector('.removal-section[data-section=data] li[data-action=delete]')") -and $dataText -match 'L:\\DVR' -and $dataText -match 'never deleted') $dataText
  Test-Condition 'gate: Uninstall needs the review box; no typed confirmation without permanent deletion' ((Click '#removal-apply') -eq 'disabled' -and -not [bool](Js "!!document.querySelector('#removal-typed')")) ''
  Test-Condition 'other services: their 17 existing findings are only mentioned with links, not listed' ((Text '#removal-unrelated') -match '17 existing findings about other services' -and -not [bool](Js "!!document.querySelector('#removal-warnings') && document.querySelector('#removal-warnings').innerText.includes('proxy network')")) (Text '#removal-unrelated')

  $okE = Choose 'everything'
  $optText = Text '#removal-options'
  $last = @(Calls '/api/apps/removal/plan')[-1]
  Test-Condition 'remove everything: options appear with data and image deletion off and dedicated sign-in cleanup on' ($okE -and $last.body.operation -eq 'everything' -and -not [bool](Js "document.querySelector('#removal-delete-data').checked") -and -not [bool](Js "document.querySelector('#removal-delete-images').checked") -and [bool](Js "document.querySelector('#removal-remove-auth').checked") -and $optText -match 'Permanently delete its data') $optText
  $null = Js "(() => { const b = document.querySelector('#removal-delete-data'); b.checked = true; b.dispatchEvent(new Event('change')); return true; })()"
  $okT = Wait "!!document.querySelector('#removal-typed')" 10
  $last = @(Calls '/api/apps/removal/plan')[-1]
  Test-Condition 'permanent deletion: choosing it previews again with the exact volume and files marked "Delete permanently" and asks for the project name' ($okT -and $last.body.deleteData -eq $true -and (Text '.removal-section[data-section=data]') -match 'Delete permanently\s+Volume channels-dvr_config' -and (Text '#removal-foot') -match 'Type channels-dvr') (Text '.removal-section[data-section=data]')
  $null = Js "document.querySelector('#removal-reviewed').click(); true"
  $null = Js "(() => { const t = document.querySelector('#removal-typed'); t.value = 'channels'; t.dispatchEvent(new Event('input')); return true; })()"
  $dis1 = [bool](Js "document.querySelector('#removal-apply').disabled")
  $null = Js "(() => { const t = document.querySelector('#removal-typed'); t.value = 'channels-dvr'; t.dispatchEvent(new Event('input')); return true; })()"
  $dis2 = [bool](Js "document.querySelector('#removal-apply').disabled")
  Test-Condition 'gate: the button stays disabled until the exact project name is typed' ($dis1 -and -not $dis2) "$dis1 $dis2"
  ShotTall 'removal-everything-data-intermediate-desktop'
  $null = Click '#removal-apply'
  $okR = Wait "!!document.querySelector('#removal-steps')" 10
  $ap = @(Calls '/api/apps/removal/apply')[-1]
  $res = Text '#removal-steps'
  Test-Condition 'result: every step with its outcome; a failed authentik step is shown as failed, never as success; Review again is offered' ($okR -and $ap.body.confirm -eq $true -and $ap.body.confirmText -eq 'channels-dvr' -and [bool](Js "!!document.querySelector('#removal-steps li[data-kind=authentik][data-status=failed]')") -and [bool](Js "!!document.querySelector('#removal-steps li[data-kind=record][data-status=not-run]')") -and (Visible '#removal-retry')) $res
  ShotTall 'removal-result-partial-desktop'
  $nBefore = @(Calls '/api/apps/removal/plan').Count
  $clickRe = Click '#removal-retry'
  $okRe = Wait "window.__rmmock.calls.filter((c) => c.path === '/api/apps/removal/plan').length > $nBefore && !!document.querySelector('#removal-summary')" 10
  Test-Condition 'retry: Review again previews from the current state' ($okRe) "click=$clickRe before=$nBefore after=$(@(Calls '/api/apps/removal/plan').Count)"

  # --- An application DTC did not install ---------------------------------------------------------------------------------
  $okN = Open-Removal 'intermediate' 'route:nas'
  $nasOps = Js "JSON.stringify([...document.querySelectorAll('#removal-ops input')].map((i) => i.dataset.op + ':' + (i.disabled ? 'off' : 'on')))"
  Test-Condition 'outside Docker: opens on Unpublish; Uninstall and Remove everything are unavailable with the reason' ($okN -and $nasOps -eq '["unpublish:on","uninstall:off","everything:off"]' -and (Text '#removal-ops') -match 'DTC only routes to it') $nasOps

  # --- Every level, desktop and phone --------------------------------------------------------------------------------------
  $levelOk = @{}
  foreach ($vp in @(@('desktop', 1366, 900), @('phone', 390, 844))) {
    Set-Viewport $cdp $vp[1] $vp[2] -Mobile:($vp[1] -lt 800)
    foreach ($lv in @('beginner', 'intermediate', 'advanced', 'expert')) {
      foreach ($op in @('unpublish', 'uninstall', 'everything')) {
        $o = Open-Removal $lv
        if ($op -ne 'uninstall') { $o = $o -and (Choose $op) }
        $help = Visible '.removal-section[data-section=dns] [data-max-level]'
        $help2 = [bool](Js "(() => { const p = document.querySelector('.removal-section[data-section=dns] p.small.muted'); return !!p && !!(p.offsetWidth || p.offsetHeight); })()")
        $summ = [bool](Js "(() => { const s = document.querySelector('#removal-ops label[data-op=unpublish] .small.muted'); return !!s && !!(s.offsetWidth || s.offsetHeight); })()")
        $steps = [bool](Js "(() => { const d = [...document.querySelectorAll('#removal-content details.tech')]; return d.some((x) => !!(x.offsetWidth || x.offsetHeight)); })()")
        $keepWhy = ($op -eq 'unpublish') -or ((Text '.removal-section[data-section=data]') -match 'never deleted by DTC')
        $levelOk["$($vp[0])-$lv-$op"] = [ordered]@{ ok = $o; keepWhy = $keepWhy; help = $help2; summary = $summ; steps = $steps; overflow = (Overflow) }
        ShotTall "removal-$op-$lv-$($vp[0])" $vp[1] $vp[2]
      }
    }
  }
  $k = { param($s) $levelOk[$s] }
  Test-Condition 'levels: Beginner explains each section in plain words; Intermediate keeps the operation explanations; Advanced and Expert drop both' (
    (& $k 'desktop-beginner-uninstall').help -and -not (& $k 'desktop-intermediate-uninstall').help -and (& $k 'desktop-intermediate-uninstall').summary -and -not (& $k 'desktop-advanced-uninstall').summary -and -not (& $k 'desktop-expert-uninstall').summary) (($levelOk.Keys | Sort-Object | Where-Object { $_ -like 'desktop-*-uninstall' } | ForEach-Object { "$_=$(($levelOk[$_] | ConvertTo-Json -Compress))" }) -join ' ')
  Test-Condition 'levels: Expert shows the ordered steps; lower levels do not' ((& $k 'desktop-expert-uninstall').steps -and -not (& $k 'desktop-advanced-uninstall').steps -and -not (& $k 'desktop-beginner-uninstall').steps) ''
  Test-Condition 'levels: the reason a folder is kept (outside the application folder, never deleted) is shown at every level' (-not @($levelOk.Keys | Where-Object { -not $levelOk[$_].keepWhy }).Count) (($levelOk.Keys | Where-Object { -not $levelOk[$_].keepWhy }) -join ', ')
  $bad = @($levelOk.Keys | Where-Object { -not $levelOk[$_].ok -or $levelOk[$_].overflow })
  Test-Condition 'layout: the dialog opens for every operation at every level on desktop and phone without sideways scrolling' (-not $bad.Count -and $levelOk.Count -eq 24) (($bad | Select-Object -First 6) -join ', ')
  Set-Viewport $cdp 1366 900

  # --- Scoped findings on Published Services ---------------------------------------------------------------------------------
  Open-Page $cdp "$base/?r=$id#services?level=intermediate"
  $null = Wait "document.readyState === 'complete' && !!window.TPMApp && !!document.querySelector('main h1')" 20
  $null = Js "window.TPMApp.startPlan({ op: 'remove', name: 'dispatcharr', cloudflare: { automate: true, cleanup: true } }); true"
  $okP = Wait "!!document.querySelector('#plan-dialog[open] #plan-content')" 10
  $det = [bool](Js "(() => { const d = document.querySelector('#plan-content details[data-findings=unchanged]'); return !!d && !d.open; })()")
  $sum = Text '#plan-content details[data-findings=unchanged] summary'
  $visibleWarn = [int](Js "[...document.querySelectorAll('#plan-content ul.checks li')].filter((li) => !li.closest('details:not([open])')).length")
  Test-Condition 'services: removing one service shows none of the 17 findings of other services as its warnings; they are collapsed and labelled unchanged' ($okP -and $det -and $sum -match '17 existing findings about other services, not affected by this change' -and $visibleWarn -eq 0 -and (Text '#plan-content') -match 'resolves 1 existing finding') "$det $sum visible=$visibleWarn"
  $null = Js "document.querySelector('#plan-content details[data-findings=unchanged]').open = true; true"
  $rem = Text '#plan-content details[data-findings=unchanged]'
  Test-Condition 'services: opened, generic network reminders are labelled Reminder, not Warning' ($rem -match 'Reminder' -and $rem -match 'Warning') ''
  $null = Js "document.querySelector('#plan-content details[data-findings=unchanged]').open = false; true"
  Shot 'services-remove-scoped-findings-desktop'
  $errs = [string](Js "JSON.stringify(window.__errs)")
  Test-Condition 'no script errors' ($errs -eq '[]') $errs
} catch {
  Add-Result 'FAIL' 'unexpected error' "$($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
} finally {
  if ($cdp) { Stop-EdgeSession $cdp }
  Stop-TestServer $ui
  if ($mock) { try { New-Item -ItemType File -Force -Path $mock.StopFile | Out-Null } catch { } }
  Start-Sleep -Seconds 1
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
$p = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count; $f = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
Write-Host ''; Write-Host "$p passed, $f failed"
exit $(if ($f) { 1 } else { 0 })

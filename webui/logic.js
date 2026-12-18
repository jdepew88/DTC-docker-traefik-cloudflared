'use strict';
// Pure presentation logic shared by the web UI (window.TPMLogic) and the developer tests (Node: require()).
// No DOM access and no network: everything here is deterministic and unit-tested in tests\ui-logic.test.js.
(function (root, factory) {
  const api = factory();
  if (typeof module === 'object' && module.exports) module.exports = api;
  else root.TPMLogic = api;
})(typeof self !== 'undefined' ? self : this, () => {
  // --- Navigation (consolidated sidebar) ---------------------------------------------------------------------------
  // Fewer places to start an operation, not fewer operations: every page keeps its own route (#catalog, #apps/<name>,
  // #explorer, ...), so bookmarks and internal links keep working. Pages without a sidebar entry of their own belong to
  // a hub: the hub's sidebar entry is highlighted and, where the hub has tabs, the page is shown under the hub's tab bar.
  const NAV_GROUPS = [
    { id: 'manage', label: 'Manage', items: [['overview', 'Overview', 'home'], ['applications', 'Applications', 'box'], ['services', 'Published Services', 'list'], ['identity', 'Identity & Access', 'lock']] },
    { id: 'infrastructure', label: 'Infrastructure', items: [['cloudflare', 'Cloudflare', 'cloud'], ['dashboard', 'Traefik', 'gauge']] },
    { id: 'maintenance', label: 'Maintenance', items: [['backups', 'Backups', 'archive'], ['diagnostics', 'Diagnostics', 'terminal'], ['settings', 'Settings', 'settings'], ['agent', 'Claude Code', 'key']] },
    { id: 'resources', label: 'Resources', items: [['help', 'Help & Learning', 'book']] },
  ];
  // Hubs with tabs. Each tab is an existing page; `members` are further pages reached from a tab (they highlight it).
  const NAV_HUBS = {
    applications: {
      label: 'Applications',
      // Milestone 3: one list (installed applications are part of it) and one Add application flow (its six sources:
      // catalog, Docker Hub or GitHub link, Compose, Unraid template, existing containers, services outside Docker).
      tabs: [
        { page: 'applications', label: 'All applications', members: ['apps'] },
        { page: 'add', label: 'Add application', members: ['discover', 'publish', 'catalog', 'install', 'repositories', 'bundles', 'provision'] },
      ],
    },
  };
  // Pages without a sidebar entry or tab of their own, and the sidebar entry they belong to.
  // The Infrastructure Explorer is part of the Overview page (#explorer opens the Overview at its request flow).
  const NAV_PARENT = { routing: 'services', setup: 'settings', projects: 'projects', explorer: 'overview' };

  // Pure: the sidebar entry a page belongs to (its own entry, its hub, or its parent).
  function navHubFor(page) {
    for (const g of NAV_GROUPS) if (g.items.some(([id]) => id === page)) return page;
    for (const [hub, def] of Object.entries(NAV_HUBS)) if (def.tabs.some((t) => t.page === page || (t.members || []).includes(page))) return hub;
    return NAV_PARENT[page] || page;
  }
  // Pure: the hub tab a page is shown under ('' when its hub has no tabs).
  function navTabFor(page) {
    const def = NAV_HUBS[navHubFor(page)];
    if (!def) return '';
    const tab = def.tabs.find((t) => t.page === page || (t.members || []).includes(page));
    return tab ? tab.page : '';
  }
  // Pure: the tabs to show above a page, with the current one marked; [] when the page is not in a tabbed hub.
  function navTabs(page) {
    const def = NAV_HUBS[navHubFor(page)];
    if (!def) return [];
    const current = navTabFor(page);
    return def.tabs.map((t) => ({ page: t.page, label: t.label, current: t.page === current }));
  }

  // --- Detail levels -------------------------------------------------------------------------------------------
  // Presentation only: a level decides what is shown, never what is allowed, validated or sent to the server.
  const LEVELS = ['beginner', 'intermediate', 'advanced', 'expert'];
  const LEVEL_TITLES = { beginner: 'Beginner', intermediate: 'Intermediate', advanced: 'Advanced', expert: 'Expert' };
  const DEFAULT_LEVEL = 'intermediate';

  function normalizeLevel(value) { return LEVELS.includes(value) ? value : DEFAULT_LEVEL; }
  function levelIndex(level) { return LEVELS.indexOf(normalizeLevel(level)); }
  // True when content marked "show from minLevel" is visible at the current level.
  function isVisibleAt(minLevel, current) { return levelIndex(current) >= levelIndex(minLevel || 'beginner'); }

  // --- Naming ----------------------------------------------------------------------------------------------------
  // A DNS label from a display name: "Mediabox" -> "mediabox", "Home Assistant!" -> "home-assistant".
  function suggestLabel(name, maxLength = 63) {
    let s = String(name || '').toLowerCase().normalize('NFKD').replace(/[̀-ͯ]/g, '');
    s = s.replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').replace(/-{2,}/g, '-');
    if (s.length > maxLength) s = s.slice(0, maxLength).replace(/-+$/g, '');
    return s;
  }
  // Service ids (registry names) are at most 40 characters.
  function suggestServiceName(displayName) { return suggestLabel(displayName, 40); }

  // An auto-named field (a subdomain derived from a name). Once the user edits it, later name changes no longer
  // overwrite it until the user resets automatic naming.
  function autoName(source, current) { return { value: suggestLabel(source), custom: false, ...(current || {}) }; }
  function autoNameFromSource(state, source) { return state.custom ? state : { value: suggestLabel(source), custom: false }; }
  function autoNameEdit(state, value, source) {
    const v = String(value || '').trim().toLowerCase();
    return { value: v, custom: v !== suggestLabel(source) };
  }
  function autoNameReset(source) { return { value: suggestLabel(source), custom: false }; }

  const LABEL_RE = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;
  function isValidSubdomain(value) {
    if (!value) return false;
    return String(value).split('.').every((p) => LABEL_RE.test(p)) && String(value).length <= 200;
  }
  function joinHostname(sub, domain) { return sub ? `${sub}.${domain}` : domain; }
  // Splits a hostname into subdomain + the longest matching allowed domain.
  function splitHostname(hostname, domains) {
    const hn = String(hostname || '').toLowerCase();
    const zone = (domains || []).map((d) => (typeof d === 'string' ? d : d.name))
      .filter((z) => hn === z || hn.endsWith(`.${z}`)).sort((a, b) => b.length - a.length)[0];
    if (zone) return { sub: hn === zone ? '' : hn.slice(0, hn.length - zone.length - 1), domain: zone, allowed: true };
    const parts = hn.split('.');
    if (parts.length <= 2) return { sub: '', domain: hn, allowed: false };
    return { sub: parts[0], domain: parts.slice(1).join('.'), allowed: false };
  }

  // --- Targets -------------------------------------------------------------------------------------------------------
  const PRIVATE_RE = /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/;
  // Where a backend runs, from what the user typed: docker (container name), host (this PC) or lan.
  function detectTarget(hostValue, type = 'auto') {
    const v = String(hostValue || '').trim().toLowerCase();
    if (type && type !== 'auto') return type;
    if (/^(localhost|127\.\d+\.\d+\.\d+|host\.docker\.internal|::1)$/.test(v)) return 'host';
    if (/^\d+\.\d+\.\d+\.\d+$/.test(v) || v.includes('.')) return 'lan';
    return 'docker';
  }
  function isPrivateIPv4(v) { return PRIVATE_RE.test(String(v || '')); }

  // --- Backend selection ("How should Traefik connect to this application?") -----------------------------------------
  // The wizard's three connection options and the registry's target types. "this-computer" is Windows itself. The option
  // helps discovery and recommendations; it never restricts the address the user may choose.
  const BACKEND_QUESTION = 'How should Traefik connect to this application?';
  const WHERE = ['docker', 'this-computer', 'lan'];
  function whereFromTargetType(type) { return type === 'docker' ? 'docker' : type === 'host' ? 'this-computer' : 'lan'; }
  function isLoopbackHost(v) { return /^(127\.\d+\.\d+\.\d+|localhost|::1|0\.0\.0\.0)$/.test(String(v || '').trim().toLowerCase()); }
  // "http://127.0.0.1:4119/x" -> { scheme: 'http', host: '127.0.0.1', port: 4119 }; "4119" -> { host: '', port: 4119 }.
  function parseBackendAddress(text) {
    let v = String(text || '').trim();
    let scheme = '';
    const m = /^(https?|h2c):\/\//i.exec(v);
    if (m) { scheme = m[1].toLowerCase(); v = v.slice(m[0].length); }
    v = v.split(/[/?#]/)[0];
    if (/^\d{1,5}$/.test(v)) return { scheme, host: '', port: Number(v) };
    const hp = /^([^:]+):(\d{1,5})$/.exec(v);
    if (hp) return { scheme, host: hp[1].toLowerCase(), port: Number(hp[2]) };
    return { scheme, host: v.toLowerCase(), port: 0 };
  }
  function sameTarget(a, b) { return !!(a && b && a.type === b.type && a.host === b.host && Number(a.port) === Number(b.port)); }
  function targetUrl(t, protocol) { return t ? `${protocol || t.protocol || 'http'}://${t.host}:${t.port}` : ''; }
  // The candidates as the form lists them: one per address, the address the user entered (or their custom address)
  // first, then the recommendation, then other discovered paths. role -> the label shown next to each.
  const ROLE_LABELS = { entered: 'Address you entered', custom: 'Custom address', recommended: 'Recommended alternative', alternative: 'Discovered alternative' };
  function backendCandidates(resolution) {
    const res = resolution || {};
    const rank = { custom: 0, entered: 1, recommended: 2, alternative: 3 };
    const seen = new Set();
    const rec = res.recommended || null;
    return (res.candidates || []).filter((c) => { if (seen.has(c.url)) return false; seen.add(c.url); return true; })
      .map((c) => ({ ...c, role: c.role || 'alternative', isRecommended: !!(rec && c.url === rec.url) }))
      .sort((a, b) => (rank[a.role] ?? 3) - (rank[b.role] ?? 3))
      .map((c) => ({ ...c, label: c.role === 'recommended' && !(res.candidates || []).some((x) => x.role === 'entered' || x.role === 'custom') ? 'Recommended' : ROLE_LABELS[c.role] || ROLE_LABELS.alternative }));
  }
  // Which backend the form uses after the resolver answered. A recommendation never replaces a choice:
  //   - custom address (Advanced/Expert override): kept when it is valid, else nothing is selected;
  //   - an existing service's backend, or one the user picked: kept until the user picks another;
  //   - exactly one usable candidate: selected automatically;
  //   - an address the user typed that can work: selected as typed (the recommendation is offered next to it);
  //   - several discovered paths and nothing typed: the user chooses (needsChoice), each option has a control.
  function chooseBackend(state, resolution) {
    const st = state || {};
    const res = resolution || {};
    if (st.override) return res.override && res.custom && !res.custom.rejected ? { target: res.custom, source: 'override', needsChoice: false } : { target: null, source: 'override', needsChoice: false };
    if ((st.source === 'existing' || st.source === 'chosen') && st.target) return { target: st.target, source: st.source, needsChoice: false };
    const usable = backendCandidates(res).filter((c) => !c.rejected);
    if (!usable.length) return { target: null, source: '', needsChoice: false };
    if (usable.length === 1) return { target: usable[0], source: 'auto', needsChoice: false };
    const entered = usable.find((c) => c.role === 'entered');
    if (entered) return { target: entered, source: 'entered', needsChoice: false };
    if (res.ambiguous) return { target: null, source: '', needsChoice: true };
    return { target: usable.find((c) => c.isRecommended) || usable[0], source: 'auto', needsChoice: false };
  }
  // Notices the user dismissed stay hidden until their condition (what they are about) changes; restrictions always show.
  // ctx { target, verification }: a recommendation already followed is hidden, and connectivity warnings disappear once
  // the selected backend answered a connection test (the problem they warn about did not stop it).
  function visibleGuidance(list, dismissed, ctx) {
    const d = dismissed || {};
    const c = ctx || {};
    const passed = !!(c.verification && (c.verification.state === 'ok' || c.verification.state === 'auth') && c.target && c.verification.targetUrl === targetUrl(c.target, c.verification.target && c.verification.target.protocol));
    return (list || []).filter((g) => {
      if (g.severity === 'error') return true;
      if (d[g.condition]) return false;
      if (g.category === 'connectivity' && passed) return false;
      if (g.category === 'recommendation' && c.recommended && c.target && sameTarget(c.recommended, c.target)) return false;
      return true;
    });
  }
  // A complete backend URL typed by an Advanced or Expert user: scheme, host and port; a path is refused (Traefik sends
  // the request path unchanged) and loopback is refused (inside Traefik it is Traefik).
  function parseBackendUrl(text) {
    const v = String(text || '').trim();
    if (!v) return { ok: false, error: 'Enter a complete backend URL, e.g. http://10.20.30.8:8080.' };
    const m = /^(https?|h2c):\/\/(\[[^\]]+\]|[^/:?#\s]+)(?::(\d{1,5}))?([/?#].*)?$/i.exec(v);
    if (!m) return { ok: false, error: 'Enter a complete backend URL with its protocol, e.g. http://10.20.30.8:8080.' };
    const scheme = m[1].toLowerCase(); const host = m[2].toLowerCase();
    const port = m[3] ? Number(m[3]) : scheme === 'https' ? 443 : 80;
    const path = m[4] && m[4] !== '/' ? m[4] : '';
    if (!(port >= 1 && port <= 65535)) return { ok: false, error: 'The port must be from 1 to 65535.' };
    if (isLoopbackHost(host)) return { ok: false, error: `${host} inside Traefik's container is Traefik itself: use host.docker.internal for an app on this computer.` };
    if (path) return { ok: false, error: 'A base path in the backend URL is not supported: use Path prefix under Advanced routing instead.' };
    return { ok: true, scheme, host, port, path: '', url: `${scheme}://${host}:${port}` };
  }
  // The validation message when no usable backend is selected, or ''.
  function backendValidation(f) {
    const s = f || {};
    if (s.override) { const p = parseBackendUrl(s.custom); if (!p.ok) return p.error; }
    if (s.target) return '';
    const usable = s.backend ? backendCandidates(s.backend.resolution).filter((c) => !c.rejected) : [];
    if (usable.length) return 'Select the address Traefik should use to reach your application.';
    return s.where === 'docker' ? 'Choose the container and its port.' : 'Enter the address and port of the application.';
  }
  // The sentence that heads a connection test result.
  function backendHeadline(v, target) {
    if (!v) return '';
    const where = target ? `${target.host}:${target.port}` : 'the backend';
    if (v.state === 'ok') return 'Traefik successfully connected to the selected application.';
    if (v.state === 'auth') return 'Traefik reached the selected application; it asks for a login.';
    if (['timeout', 'refused', 'dns', 'error'].includes(v.result)) return `Traefik could not connect to ${where}. Test another address or explicitly save the route without verification.`;
    if (v.result === 'host-rejected') return `Traefik reached ${where}, but the application rejected the public hostname.`;
    if (v.state === 'skipped') return 'The connection test could not run.';
    return `Traefik reached ${where}, but the answer needs attention.`;
  }
  // A verification result -> how it is shown. Green only for an application answer (verified, or a redirect to a page
  // that answered); a login is "auth"; everything else is a warning or a failure; no test is neutral.
  function backendStatus(v) {
    if (!v) return { key: 'not-tested', label: 'Not tested', tone: 'neutral', icon: 'minus' };
    const tone = v.state === 'ok' ? 'ok' : v.state === 'auth' ? 'auth' : v.state === 'warning' ? 'warn' : v.state === 'failed' ? 'err' : 'neutral';
    return { key: v.result || 'not-tested', label: v.label || 'Not tested', tone, icon: { ok: 'check', auth: 'lock', warn: 'alert', err: 'x' }[tone] || 'minus' };
  }

  // --- Review state -----------------------------------------------------------------------------------------------
  // A short, stable fingerprint of what the user reviewed. When the content changes, the review is invalidated.
  function stableStringify(value) {
    if (value === null || typeof value !== 'object') return JSON.stringify(value === undefined ? null : value);
    if (Array.isArray(value)) return `[${value.map(stableStringify).join(',')}]`;
    return `{${Object.keys(value).sort().map((k) => `${JSON.stringify(k)}:${stableStringify(value[k])}`).join(',')}}`;
  }
  function fingerprint(value) {
    const s = stableStringify(value);
    let h1 = 0x811c9dc5, h2 = 0x01000193;
    for (let i = 0; i < s.length; i++) {
      const c = s.charCodeAt(i);
      h1 = Math.imul(h1 ^ c, 16777619) >>> 0;
      h2 = Math.imul(h2 + c, 2246822519) >>> 0;
    }
    return h1.toString(36) + h2.toString(36);
  }
  // reviewed: the user reviewed exactly this content. stale: they reviewed an earlier version. unreviewed: never.
  function reviewState(store, id, fp) {
    if (!store || !Object.prototype.hasOwnProperty.call(store, id)) return 'unreviewed';
    return store[id] === fp ? 'reviewed' : 'stale';
  }
  function markReviewed(store, id, fp) { return { ...(store || {}), [id]: fp }; }
  function reopenReview(store, id) { const next = { ...(store || {}) }; delete next[id]; return next; }

  // --- Status vocabulary ------------------------------------------------------------------------------------------
  // Validated (checked by the app), Reviewed (seen by the user), Applied (executed), Healthy (runtime check passed),
  // Warning, Failed, plus neutral states. Reviewing never changes a validation status.
  const STATUS = {
    validated: { label: 'Validated', tone: 'ok', icon: 'check' },
    reviewed: { label: 'Reviewed', tone: 'info', icon: 'eye' },
    applied: { label: 'Applied', tone: 'ok', icon: 'check-double' },
    healthy: { label: 'Healthy', tone: 'ok', icon: 'pulse' },
    warning: { label: 'Warning', tone: 'warn', icon: 'alert' },
    failed: { label: 'Failed', tone: 'err', icon: 'x' },
    pending: { label: 'Pending', tone: 'neutral', icon: 'clock' },
    info: { label: 'Note', tone: 'neutral', icon: 'info' },
    skipped: { label: 'Skipped', tone: 'neutral', icon: 'minus' },
    unknown: { label: 'Not checked', tone: 'neutral', icon: 'minus' },
    stale: { label: 'Changed since review', tone: 'warn', icon: 'refresh' },
    // Attaching an existing deployment: found in files (detected), confirmed live (verified), absent (missing),
    // credentials to reconnect, newer application files available.
    detected: { label: 'Detected', tone: 'info', icon: 'eye' },
    verified: { label: 'Verified', tone: 'ok', icon: 'check' },
    missing: { label: 'Missing', tone: 'err', icon: 'x' },
    reconnect: { label: 'Needs reconnection', tone: 'warn', icon: 'key' },
    upgrade: { label: 'Upgrade available', tone: 'info', icon: 'download' },
  };
  // Server review items use ok/failed/warning/pending/info; map them onto the vocabulary for a given stage.
  function statusFromReview(state, stage) {
    if (state === 'ok') return stage === 'applied' ? 'applied' : stage === 'verified' ? 'healthy' : 'validated';
    if (state === 'failed') return 'failed';
    if (state === 'warning') return 'warning';
    if (state === 'pending') return 'pending';
    return 'info';
  }
  // The worst status of a list (failed > warning > pending > ok-ish).
  function worstStatus(list) {
    const rank = { failed: 4, missing: 4, warning: 3, stale: 3, reconnect: 3, pending: 2, upgrade: 1, unknown: 1, info: 0, skipped: 0, validated: 0, reviewed: 0, applied: 0, healthy: 0, detected: 0, verified: 0 };
    let worst = 'validated';
    for (const s of list || []) if ((rank[s] || 0) > (rank[worst] || 0)) worst = s;
    return worst;
  }

  // --- Formatting -------------------------------------------------------------------------------------------------
  function formatBytes(n) {
    const v = Number(n) || 0;
    if (v < 1024) return `${v} B`;
    if (v < 1048576) return `${(v / 1024).toFixed(1)} KB`;
    return `${(v / 1048576).toFixed(1)} MB`;
  }
  function splitEmails(text) { return String(text || '').split(/[\s,;]+/).map((x) => x.trim()).filter(Boolean); }
  const EMAIL_RE = /^[A-Za-z0-9._%+'-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,63}$/;
  function isEmail(v) { return EMAIL_RE.test(String(v || '')); }

  // --- Docker discovery ------------------------------------------------------------------------------------------------
  // An application name for a discovered container: its Compose service, else its name without the Compose project
  // prefix and replica suffix ("media-prowlarr-1" -> "prowlarr"), else the image name.
  function suggestAppName(c) {
    const compose = (c && c.compose) || {};
    let base = compose.service || (c && c.name) || '';
    if (!compose.service && compose.project && base.startsWith(`${compose.project}-`)) base = base.slice(compose.project.length + 1);
    base = base.replace(/[-_]\d+$/, '');
    if (!base && c && c.image) base = String(c.image).split('@')[0].split('/').pop().split(':')[0];
    return suggestLabel(base);
  }
  // "uptime-kuma" -> "Uptime Kuma".
  function displayNameFromLabel(label) { return String(label || '').split('-').filter(Boolean).map((w) => w[0].toUpperCase() + w.slice(1)).join(' '); }
  // The port to preselect: the best HTTP(S) candidate, else the first TCP port that is not blocked, else none.
  function choosePort(ports) {
    const list = (ports || []).filter((p) => p.proto === 'tcp' && p.guess !== 'blocked');
    return list.find((p) => p.guess === 'http' || p.guess === 'https') || list.find((p) => p.guess === 'unknown') || null;
  }
  // How Traefik will reach a container: over the shared network, or through a port published on this PC.
  function reachOptions(c, port) {
    const pub = (c.published || []).find((p) => p.port === port && p.proto === 'tcp' && p.hostPort > 0);
    if (c.onProxyNetwork) return { default: 'network', options: ['network'], hostPort: pub ? pub.hostPort : 0 };
    return { default: pub && pub.hostIp !== '127.0.0.1' ? 'hostport' : 'attach', options: pub ? ['attach', 'hostport'] : ['attach'], hostPort: pub ? pub.hostPort : 0, loopbackOnly: !!(pub && pub.hostIp === '127.0.0.1') };
  }

  // --- Infrastructure Explorer ---------------------------------------------------------------------------------------
  // A component carries six independent dimensions (true / false / null = not checked). The summary never turns
  // green from configuration alone: "verified" needs a verification, "running" a live observation.
  const DIMENSIONS = [
    ['detected', 'Detected'], ['configured', 'Configured'], ['running', 'Running'],
    ['reachable', 'Reachable'], ['authenticated', 'Authenticated'], ['verified', 'Verified'],
  ];
  const COMPONENT_STATUS = {
    off: { tone: 'off', label: 'Not used', icon: 'minus' },
    failed: { tone: 'err', label: 'Problem', icon: 'x' },
    verified: { tone: 'ok', label: 'Verified', icon: 'check-double' },
    running: { tone: 'live', label: 'Running', icon: 'check' },
    configured: { tone: 'neutral', label: 'Configured', icon: 'clock' },
    detected: { tone: 'neutral', label: 'Detected', icon: 'eye' },
    unknown: { tone: 'neutral', label: 'Not checked', icon: 'minus' },
  };
  function componentStatus(c) {
    if (!c || c.applicable === false) return { key: 'off', ...COMPONENT_STATUS.off };
    const d = c.dims || {};
    const vals = DIMENSIONS.map(([k]) => d[k]);
    if (vals.some((v) => v === false)) return { key: 'failed', ...COMPONENT_STATUS.failed };
    const key = d.verified === true ? 'verified' : d.running === true || d.reachable === true ? 'running'
      : d.configured === true ? 'configured' : d.detected === true ? 'detected' : 'unknown';
    return { key, ...COMPONENT_STATUS[key] };
  }
  // Index (in path order) of the first component that blocks requests, or -1. Components that are not used are skipped.
  function firstBlocked(components, order) {
    const byId = {};
    for (const c of components || []) byId[c.id] = c;
    for (let i = 0; i < order.length; i += 1) { const c = byId[order[i]]; if (c && componentStatus(c).key === 'failed') return i; }
    return -1;
  }

  // --- Identity & Access ------------------------------------------------------------------------------------------
  // States of identity setup steps and components (lib\IdentityProvider.psm1). "Verified" only ever comes from evidence
  // of a real sign-in; "Authentication required" means a login page answered, nobody signed in yet.
  const IDENTITY_STATES = {
    'not-configured': { label: 'Not configured', tone: 'neutral', icon: 'minus' },
    configured: { label: 'Configured', tone: 'info', icon: 'settings' },
    'awaiting-user': { label: 'Awaiting your action', tone: 'warn', icon: 'user' },
    reachable: { label: 'Reachable', tone: 'ok', icon: 'pulse' },
    'auth-required': { label: 'Authentication required', tone: 'auth', icon: 'lock' },
    verified: { label: 'Verified', tone: 'ok', icon: 'check' },
    failed: { label: 'Failed', tone: 'err', icon: 'x' },
    skipped: { label: 'Skipped', tone: 'neutral', icon: 'minus' },
  };
  function identityState(state) { return IDENTITY_STATES[state] || IDENTITY_STATES['not-configured']; }
  // Google's "Authorized redirect URI" for an authentik OAuth source (authentik: /source/oauth/callback/<slug>/).
  function googleRedirectUri(publicUrl, slug = 'google') {
    const base = String(publicUrl || '').trim().replace(/\/+$/, '');
    if (!/^https:\/\/[a-z0-9.-]+(:\d+)?$/i.test(base) || !/^[a-z0-9][a-z0-9_-]*$/i.test(slug)) return '';
    return `${base.toLowerCase()}/source/oauth/callback/${slug}/`;
  }
  const GOOGLE_CLIENT_ID = /^[0-9]{6,20}-[a-z0-9]{8,64}\.apps\.googleusercontent\.com$/;
  function isGoogleClientId(v) { return GOOGLE_CLIENT_ID.test(String(v || '').trim()); }
  // The Identity & Access wizard: which steps apply to the chosen sign-in path, which are complete (from what the
  // server observed, never from clicks), which can be opened (all earlier required steps complete) and where to resume.
  // d: GET /api/identity.
  function identityWizard(d) {
    const data = d || {};
    const cfg = data.config || {};
    const a = cfg.authentik || {};
    const mode = cfg.authMode || '';
    const google = mode === 'google';
    const inst = data.install;
    const health = data.health || {};
    const running = !!(inst && inst.server && inst.server.state === 'running');
    const tokenOk = !!(data.credential ? data.credential.ok : data.token && data.token.ok);
    const route = data.route;
    const outpost = data.overview && data.overview.outpost;
    const pub = String(a.publicUrl || '').replace(/\/+$/, '');
    const outpostOk = !!(outpost && pub && String(outpost.authentikHost || '').replace(/\/+$/, '') === pub);
    const owner = a.owner || {};
    const protection = protectionSummary(data);
    const steps = [
      { id: 'mode', title: 'Choose how people sign in', done: !!mode && cfg.provider === 'authentik' },
      { id: 'authentik', title: 'Install or connect authentik', done: running && !!health.Ready && health.Setup === 'done' },
      { id: 'connect', title: 'Connect the manager to authentik', done: tokenOk },
      { id: 'address', title: 'Public sign-in address', done: !!(route && route.exists && route.router === 'enabled' && outpostOk) },
      google ? { id: 'google', title: 'Register with Google', done: !!(data.google && data.google.source) } : null,
      google ? { id: 'signin', title: 'Sign-in page', done: !!(a.loginPage && a.loginPage.appliedAt), optional: true } : null,
      { id: 'owner', title: google ? 'Verify the owner with Google' : 'Verify the owner', done: google ? !!(owner.verifiedAt && owner.subject) : !!owner.verifiedAt },
      // Complete only when every protected application was just verified (an anonymous request is sent to sign in);
      // skipped only when nothing is protected and the user chose to skip. A count is shown either way.
      { id: 'apps', title: 'Protect applications', done: protection.state === 'done', skipped: protection.state === 'skipped', optional: true, protection,
        badge: protection.state === 'skipped' ? 'skipped' : protection.total ? `${protection.protected}/${protection.total} protected` : '' },
      { id: 'done', title: 'Finished', done: false, final: true },
    ].filter(Boolean);
    let blockedBy = null;
    steps.forEach((s, i) => {
      s.number = i + 1;
      s.available = !blockedBy;
      s.blockedBy = blockedBy ? blockedBy.title : '';
      if (!s.done && !s.optional && !s.final && !blockedBy) blockedBy = s;
    });
    // Finished: every required step complete (from what the server observed) and the optional ones complete or
    // deliberately skipped, with no failing protection. Opening the summary page alone never completes it.
    const last = steps[steps.length - 1];
    const missing = steps.filter((s) => !s.final && !s.done && !(s.optional && (s.skipped || s.id !== 'apps')));
    last.done = !missing.length && protection.state !== 'attention' && protection.state !== 'checking';
    last.missing = missing.map((s) => s.title);
    const byId = Object.fromEntries(steps.map((s) => [s.id, s]));
    const saved = cfg.wizardStep && byId[cfg.wizardStep] && byId[cfg.wizardStep].available ? cfg.wizardStep : '';
    const firstOpen = (steps.find((s) => s.available && !s.done && !s.skipped && !s.final) || last).id;
    return { steps, mode, current: saved || firstOpen, firstOpen, protection, complete: last.done };
  }

  // Protection of one application from real evidence: the anonymous probe through Traefik (challenge) and whether the
  // route file and Traefik carry the authentik ForwardAuth middleware. 'verified' = visitors are sent to sign in now.
  function appProtectionState(app) {
    if (!app) return 'none';
    const ch = app.challenge;
    const fa = app.forwardAuth || {};
    if (app.enabled === false) return 'disabled';
    if (app.authentik === false || fa.configured === false || fa.loaded === false) return 'failed';
    if (ch && ch.State === 'auth') return 'verified';
    if (ch && ch.State === 'misrouted') return 'misrouted';
    if (ch) return 'failed';
    return 'unchecked';
  }
  // How many applications are protected, and whether that is verified. total: applications that can be protected
  // (the authentik sign-in page itself excluded).
  function protectionSummary(d) {
    const data = d || {};
    const apps = Array.isArray(data.apps) ? data.apps : [];
    const services = (Array.isArray(data.services) ? data.services : []).filter((s) => !s.isIdentity);
    const states = apps.map((x) => ({ service: x.service, state: appProtectionState(x) }));
    const count = (k) => states.filter((x) => x.state === k).length;
    const failing = states.filter((x) => x.state === 'failed' || x.state === 'misrouted').map((x) => x.service);
    const unchecked = count('unchecked');
    const skippedAt = ((data.config || {}).protectSkippedAt) || '';
    const state = !apps.length ? (skippedAt ? 'skipped' : 'open') : failing.length ? 'attention' : unchecked ? 'checking' : 'done';
    return { total: Math.max(services.length, apps.length), protected: apps.length, verified: count('verified'), disabled: count('disabled'), unchecked, failing, skippedAt, state,
      unprotected: Math.max(0, Math.max(services.length, apps.length) - apps.length) };
  }
  function wizardNeighbours(wiz, id) {
    const i = wiz.steps.findIndex((s) => s.id === id);
    return { prev: i > 0 ? wiz.steps[i - 1] : null, next: i >= 0 && i < wiz.steps.length - 1 ? wiz.steps[i + 1] : null, index: i };
  }

  // Status of a managed API credential (lib\CredentialManager.psm1). "unreachable" is about the server, not the token.
  const CREDENTIAL_STATUS = {
    valid: { label: 'Connected', tone: 'ok', icon: 'check' },
    insufficient: { label: 'Not usable: missing permissions', tone: 'err', icon: 'x' },
    rejected: { label: 'Rejected by the server', tone: 'err', icon: 'x' },
    expired: { label: 'Expired', tone: 'err', icon: 'x' },
    revoked: { label: 'Revoked', tone: 'err', icon: 'x' },
    unreadable: { label: 'Cannot be decrypted here', tone: 'err', icon: 'x' },
    unreachable: { label: 'Server unreachable', tone: 'warn', icon: 'alert' },
    missing: { label: 'Not connected', tone: 'warn', icon: 'key' },
    unknown: { label: 'Not checked yet', tone: 'neutral', icon: 'minus' },
  };
  function credentialStatus(view) { return CREDENTIAL_STATUS[(view && view.status) || 'missing'] || CREDENTIAL_STATUS.unknown; }

  // The first step that needs the user (or failed), else the first unfinished one.
  function identityNextStep(steps) {
    const list = Array.isArray(steps) ? steps : [];
    return list.find((s) => s.state === 'failed') || list.find((s) => s.state === 'awaiting-user') || null;
  }

  // --- Authentication & Routing ------------------------------------------------------------------------------------------
  // States of one stage of a request path (lib\RoutingModel.psm1). "verified" needs a real request; configuration that
  // exists is only "configured".
  const ROUTING_STATES = {
    verified: { label: 'Verified', tone: 'ok', icon: 'check', text: 'A real request proved this part works.' },
    configured: { label: 'Configured, not tested', tone: 'neutral', icon: 'minus', text: 'The configuration is in place; connectivity was not tested.' },
    warning: { label: 'Warning', tone: 'warn', icon: 'alert', text: 'Works, but not the way it should.' },
    failed: { label: 'Failed', tone: 'err', icon: 'x', text: 'This part does not work; see what to do.' },
    na: { label: 'Not applicable', tone: 'neutral', icon: 'minus', text: 'Not used by this application.' },
  };
  function routingState(state) { return ROUTING_STATES[state] || ROUTING_STATES.configured; }
  const ROUTING_EVIDENCE = { connectivity: 'Proven by a real request', configuration: 'Configuration only, not tested', none: '' };
  function routingEvidence(e) { return ROUTING_EVIDENCE[e] || ''; }
  // Browser endpoints are addresses a visitor's browser opens; internal endpoints are only used between containers.
  const ENDPOINT_AUDIENCE = {
    browser: { label: 'Browser endpoint', tone: 'info', icon: 'globe', text: 'An address your visitors\' browsers open. It must be a public HTTPS hostname.' },
    internal: { label: 'Internal endpoint', tone: 'neutral', icon: 'lock', text: 'Used only between containers inside Docker. Browsers never see it.' },
  };
  function endpointAudience(a) { return ENDPOINT_AUDIENCE[a] || ENDPOINT_AUDIENCE.internal; }
  // Mirrors Get-EndpointKind: which addresses a browser outside this PC can use.
  function endpointKind(url) {
    let u;
    try { u = new URL(url); } catch (e) { return 'invalid'; }
    if (!['http:', 'https:'].includes(u.protocol)) return 'invalid';
    const host = u.hostname.toLowerCase().replace(/^\[|\]$/g, '');
    if (/^(localhost|127\.\d{1,3}\.\d{1,3}\.\d{1,3}|::1|0\.0\.0\.0)$/.test(host) || host.endsWith('.localhost')) return 'loopback';
    if (/^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.)/.test(host) || /^(f[cd][0-9a-f]{2}|fe80):/.test(host)) return 'private';
    if (/^\d{1,3}(\.\d{1,3}){3}$/.test(host) || host.includes(':')) return 'public-ip';
    if (!host.includes('.') || /\.(internal|local|lan|home|docker|localdomain|home\.arpa)$/.test(host)) return 'internal-name';
    return 'public';
  }
  // What each stage is, for the "?" next to it: what it does, why it is needed, what the manager configures, what you
  // may manage yourself, and the usual reasons it fails.
  const ROUTING_HELP = {
    'public-url': { title: 'Public address', what: 'The https:// address people type or bookmark, for example https://mediabox.example.com.', why: 'It is the only address visitors need. Everything behind it stays private.', dtc: 'Publishes the hostname through Cloudflare when you choose "Publish".', you: 'Choose the hostname under a domain you own in Cloudflare.', fails: 'DNS not created yet (wait a few minutes), the tunnel is down, or a Cloudflare login is in front.' },
    dns: { title: 'DNS at Cloudflare', what: 'A DNS record that points the hostname at your Cloudflare Tunnel (a proxied CNAME).', why: 'Browsers find Cloudflare through DNS; Cloudflare then knows to use your tunnel.', dtc: 'Creates and checks the record with your Cloudflare API token.', you: 'Nothing, unless another record already uses the name.', fails: 'An older A/CNAME record with the same name, the record not proxied, or the domain not in your Cloudflare account.' },
    access: { title: 'Cloudflare Access', what: 'An optional Cloudflare login (Zero Trust) that runs at Cloudflare, before the request reaches your PC.', why: 'Useful for apps without a login. With authentik it is a second login and usually not wanted.', dtc: 'Creates an Access application when you tick "Require Cloudflare Access", and removes the one it created when you turn it off.', you: 'Access applications created by hand in Cloudflare Zero Trust are yours; the manager leaves them alone.', fails: 'A leftover Access application still asks for a Cloudflare login (the "challenge" before your sign-in page).' },
    tunnel: { title: 'Cloudflare Tunnel', what: 'An outbound connection from cloudflared on this PC to Cloudflare. Requests come back through it.', why: 'No port on your router has to be opened, and your home IP address stays hidden.', dtc: 'Adds a route hostname -> http://traefik:80 to the tunnel and runs cloudflared next to Traefik.', you: 'Nothing for routes. Tunnels created elsewhere keep their own settings.', fails: 'cloudflared not running or not connected, or the route pointing at localhost (inside the cloudflared container that is cloudflared itself).' },
    router: { title: 'Traefik router', what: 'A rule in Traefik, the reverse proxy: requests for this hostname go to this application.', why: 'One Traefik serves many applications; the hostname decides which one gets the request.', dtc: 'Writes traefik/dynamic/svc-<name>.yml from the Services page; Traefik loads it within seconds.', you: 'Nothing. Hand edits to generated files are overwritten.', fails: 'The route file is missing or invalid (Traefik answers 404), or the service is disabled.' },
    middlewares: { title: 'Middleware chain', what: 'Steps Traefik runs before passing a request on, in order: the sign-in check, then security headers.', why: 'The sign-in check must come first, so nothing reaches the application unchecked.', dtc: 'Puts the authentik check first when you protect an application.', you: 'Extra middlewares can be added on the Services page (advanced).', fails: 'The sign-in middleware missing or not first in the chain.' },
    forwardauth: { title: 'ForwardAuth (internal)', what: 'For every request Traefik asks authentik\'s outpost, server to server, whether the visitor may pass. The address is internal, like http://authentik-server:9000/...', why: 'Your application does not need to know about sign-in at all; Traefik enforces it.', dtc: 'Writes the ForwardAuth middleware with authentik\'s container name on the shared Docker network. If authentik does not answer, Traefik refuses the request (fails closed).', you: 'Keep authentik running: while it is down, protected applications refuse visitors instead of opening without sign-in.', fails: 'authentik stopped or not on the shared network (HTTP 500), or the address set to localhost, which inside Traefik\'s container is Traefik itself.' },
    authentik: { title: 'authentik application, provider and outpost', what: 'In authentik: an application (what users see), a proxy provider (how it is protected, with the public address) and the embedded outpost that answers Traefik.', why: 'authentik decides who may open what using its users, groups and access rules (policies).', dtc: 'Creates or reuses them once, assigns the provider to the embedded outpost, and starts new applications owner-only.', you: 'Users, groups and who may open which application: in authentik. The manager never overwrites access rules.', fails: 'Provider not assigned to the outpost (404), wrong external address, or the application deleted in authentik.' },
    redirect: { title: 'Redirect to the sign-in page', what: 'When you are not signed in, authentik answers Traefik with a redirect, and your browser opens the sign-in page.', why: 'The browser must be able to open that address from anywhere, so it has to be the public https://auth.<domain> address.', dtc: 'Points authentik\'s embedded outpost at the public sign-in address when you set it up or protect an application.', you: 'Nothing. If you change the outpost in authentik, keep its authentik_host at the public address.', fails: 'The outpost set to http://127.0.0.1:9000 or another local address: it works on the authentik PC only; everywhere else the browser cannot connect.' },
    signin: { title: 'Public sign-in page', what: 'authentik\'s own page, published like any other application (for example https://auth.example.com). Google returns here after you choose your account.', why: 'Visitors and Google both need to reach it from the internet. Traefik still talks to authentik internally.', dtc: 'Publishes it through Cloudflare (without Cloudflare Access) and checks that it answers.', you: 'Sign-in options, branding and flows: in authentik.', fails: 'Not published, Cloudflare Access in front (Google\'s return gets blocked), or authentik not running.' },
    callback: { title: 'Return to the application', what: 'After signing in, authentik sends the browser back to https://<app>/outpost.goauthentik.io/callback, which sets the sign-in cookie and then opens the page you asked for.', why: 'The cookie belongs to the application\'s own hostname, so the return must go through the same public address.', dtc: 'Adds a route for /outpost.goauthentik.io/ on the application\'s hostname and sets the provider to the public https address.', you: 'Nothing, as long as the application keeps its public https address in authentik.', fails: 'No outpost route (404 after signing in), or the provider set to another address (you land on the wrong page or loop).' },
    backend: { title: 'Application backend', what: 'Where Traefik sends authorised requests: a container by its Docker name (http://app:8080) or a program on Windows (http://host.docker.internal:port).', why: 'Only Traefik talks to the application; it is not exposed to the internet directly.', dtc: 'Finds a working address with the backend finder and tests it from inside Traefik\'s container.', you: 'Keep the application running. Some applications need their public URL set in their own settings.', fails: 'Wrong port or scheme, the app stopped, or a container not on the shared network (502/504).' },
    networks: { title: 'Docker networks', what: 'Private networks between containers. Traefik, authentik and container applications meet on one shared network.', why: 'Containers reach each other by name only on a network they share; nothing else on the network is published.', dtc: 'Creates the shared network, attaches Traefik and authentik, and offers to attach applications.', you: 'Containers you manage yourself must stay attached after you recreate them (add the network to their compose file).', fails: 'A recreated container that lost its network attachment.' },
  };
  function routingHelp(id) { return ROUTING_HELP[id] || null; }
  // Journey step path: whose request it is.
  function journeyPath(path) { return path === 'browser' ? { label: 'Browser', tone: 'info', icon: 'globe' } : { label: 'Server to server', tone: 'neutral', icon: 'server' }; }

  // --- Installed apps: lifecycle of Compose services ----------------------------------------------------------
  // The server (lib\ComposeLifecycle.psm1) decides roles and statuses; these helpers only present them. A setup job
  // that completed is not counted as a stopped container, and a running container is not shown as verified healthy.
  const DEPLOYMENT_STATES = {
    running: { label: 'Running', tone: 'ok' }, warning: { label: 'Needs attention', tone: 'warn' }, failed: { label: 'Problem', tone: 'err' },
    stopped: { label: 'Stopped', tone: 'neutral' }, prepared: { label: 'Prepared, not started', tone: 'info' }, absent: { label: 'No containers', tone: 'warn' },
  };
  function deploymentState(state) { return DEPLOYMENT_STATES[state] || { label: 'Unknown', tone: 'neutral' }; }
  const TONES = ['ok', 'neutral', 'info', 'warn', 'err'];
  function statusTone(status) { return status && TONES.includes(status.tone) ? status.tone : 'neutral'; }
  // Services grouped for the details view (display order); empty groups are left out.
  function serviceGroups(lifecycle) {
    const list = (lifecycle && lifecycle.services) || [];
    return [
      { id: 'long-running', title: 'Long-running services', items: list.filter((s) => s.lifecycle === 'long-running') },
      { id: 'run-once', title: 'Setup jobs (run once, then exit)', items: list.filter((s) => s.lifecycle === 'run-once') },
      { id: 'unknown', title: 'Role unknown', items: list.filter((s) => s.lifecycle !== 'long-running' && s.lifecycle !== 'run-once') },
    ].filter((g) => g.items.length);
  }
  // How a service ended: running, or its exit code and whether stopping was expected for its role.
  function terminationText(s) {
    if (!s) return '';
    if (s.exitCode === null || s.exitCode === undefined) return s.state === 'running' ? 'Running' : s.state ? s.state : 'No container';
    const expected = s.expectedToExit === true ? 'expected' : s.expectedToExit === false ? 'not expected' : 'not known whether expected';
    return `Exit code ${s.exitCode} (${expected})`;
  }
  function healthText(s) { return !s ? '' : s.health === 'none' ? 'No health check' : s.health === 'not run yet' ? 'Health check not run yet' : `Health check: ${s.health}`; }
  // repository:tag plus the start of the digest (a digest alone identifies the exact build).
  function shortImage(ref) {
    const m = /^(.*?)(?:@sha256:([0-9a-f]{64}))?$/.exec(String(ref || ''));
    return m[2] ? `${m[1]} @ sha256:${m[2].slice(0, 12)}…` : m[1];
  }
  const ROLE_SOURCES = { manifest: 'declared by the app\'s manifest', compose: 'from its Compose settings', inferred: 'inferred from its restart policy', none: 'unknown' };
  function roleSource(src) { return ROLE_SOURCES[src] || ROLE_SOURCES.none; }
  // Catalog card: whether (and how often) the application is installed.
  function catalogInstallState(app) {
    const n = ((app && app.instances) || []).length;
    return n === 0 ? { installed: false, text: '' } : { installed: true, text: n === 1 ? 'Installed' : `Installed: ${n} instances` };
  }
  // Catalog card: the one state that decides its primary action and the state filter.
  //   managed     installed or adopted here (Manage)
  //   detected    running on this PC, not managed here (Review and adopt / Inspect; never a plain Install)
  //   unsupported cannot run on this host (platform, architecture or a failed host check)
  //   manual      not installable from the catalog: a recipe or listing that needs manual setup
  //   available   can be installed
  // installed = managed or detected ("Already installed"). manualSteps = an installable app that still needs setup in
  // the app itself afterwards (shown as a chip, not a separate state).
  const CATALOG_STATES = {
    managed: { text: 'Managed here', tone: 'ok' },
    detected: { text: 'Detected on this PC', tone: 'info' },
    unsupported: { text: 'Not supported on this PC', tone: 'err' },
    manual: { text: 'Requires manual setup', tone: 'warn' },
    available: { text: 'Available', tone: 'neutral' },
  };
  function catalogStatus(app) {
    const a = app || {};
    const managed = (a.instances || []).length;
    const detected = (a.detected || []).length;
    const compatFailed = (a.compatibility || []).some((c) => c.state === 'failed');
    const platformOk = !a.platform || a.platform.installable !== false || !a.installable;
    let key = 'available';
    if (managed) key = 'managed';
    else if (detected) key = 'detected';
    else if (a.platform && a.platform.support === 'unsupported') key = 'unsupported';
    else if (!a.installable) key = 'manual';
    else if (compatFailed || !platformOk) key = 'unsupported';
    return { key, ...CATALOG_STATES[key], installed: key === 'managed' || key === 'detected', manualSteps: (a.manualSetup || []).length > 0 };
  }
  function catalogStatusMatches(app, filter) {
    if (!filter) return true;
    const s = catalogStatus(app);
    if (filter === 'installed') return s.installed;
    if (filter === 'manual') return s.key === 'manual' || (s.key === 'available' && s.manualSteps);
    return s.key === filter;
  }
  // Catalog card: what has been demonstrated (live installation on a disposable deployment vs static checks only).
  function verificationText(v) {
    if (!v) return { tone: 'neutral', text: 'Verification: not recorded' };
    if (v.live === 'passed') return { tone: 'ok', text: `Live-tested${v.date ? ` ${v.date}` : ''}` };
    if (v.live === 'partial') return { tone: 'warn', text: 'Partly live-tested' };
    if (v.live === 'failed') return { tone: 'err', text: 'Live test failed' };
    return { tone: 'warn', text: v.static === 'passed' ? 'Static checks only (not live-tested)' : 'Not verified' };
  }

  // Display name of an installed instance: the application, plus its label when it has one (e.g. "Testing").
  function instanceTitle(a) { return a && a.label ? `${a.name} (${a.label})` : (a ? a.name : ''); }

  // Catalog card: where an installation is reachable (public through Cloudflare, routed on a hostname, or this PC only).
  function catalogAccessText(instance) {
    const a = (instance && instance.access) || {};
    const hosts = a.hostnames || [];
    if (!instance) return { tone: 'neutral', text: '' };
    if (instance.prepared) return { tone: 'neutral', text: 'Prepared, not started' };
    if (a.public) return { tone: a.protected ? 'ok' : 'warn', text: `Public: ${hosts.join(', ')}${a.protected ? ' (sign-in required)' : ''}` };
    if (hosts.length) return { tone: 'info', text: `Routed: ${hosts.join(', ')}${a.protected ? ' (sign-in required)' : ''}` };
    return { tone: 'neutral', text: a.localUrl ? 'This PC only' : 'Not published' };
  }
  // Catalog card: how well generic ForwardAuth (authentik) suits the application.
  const AUTH_FIT = {
    compatible: { tone: 'ok', text: 'Sign-in: authentik or Cloudflare Access' },
    caution: { tone: 'warn', text: 'Sign-in: own clients (ForwardAuth blocks them)' },
    unsuitable: { tone: 'err', text: 'Sign-in: not with ForwardAuth' },
    'not-applicable': { tone: 'neutral', text: 'Sign-in provider or no web interface' },
  };
  function authFitText(auth) { return AUTH_FIT[auth && auth.forwardAuth] || { tone: 'neutral', text: 'Sign-in: not assessed' }; }
  // Catalog card: the worst host-compatibility check (failed > warning > ok; info alone counts as ok).
  function compatSummary(checks) {
    const list = checks || [];
    const failed = list.find((c) => c.state === 'failed');
    if (failed) return { tone: 'err', text: `Not compatible: ${failed.label}`, detail: failed.message };
    const warn = list.find((c) => c.state === 'warning');
    if (warn) return { tone: 'warn', text: `Limited: ${warn.label}`, detail: warn.message };
    const arch = list.find((c) => c.label === 'CPU architecture');
    return { tone: 'ok', text: 'Compatible with this PC', detail: arch ? arch.message : '' };
  }
  // Installed app: findings of the stack view, worst first.
  const FINDING_ORDER = { error: 0, warning: 1, info: 2, ok: 3 };
  function sortFindings(list) { return (list || []).slice().sort((x, y) => (FINDING_ORDER[x.level] ?? 9) - (FINDING_ORDER[y.level] ?? 9)); }
  function findingTone(level) { return { error: 'err', warning: 'warn', info: 'neutral', ok: 'ok' }[level] || 'neutral'; }
  // Installed app: a backup's one-line description.
  const BACKUP_REASONS = { manual: 'Manual backup', 'before-update': 'Before an update', 'before-restore': 'Before a restore' };
  function backupTitle(b) {
    if (!b) return '';
    const m = /^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})$/.exec(b.id || '');
    const when = m ? `${m[1]}-${m[2]}-${m[3]} ${m[4]}:${m[5]}` : b.id;
    const size = (b.volumes || []).reduce((s, v) => s + (Number(v.sizeMB) || 0), 0);
    return `${when} · ${BACKUP_REASONS[b.reason] || b.reason || 'Backup'} · ${(b.volumes || []).length} volume${(b.volumes || []).length === 1 ? '' : 's'}${size ? ` (${size.toFixed(1)} MB)` : ''}`;
  }

  // --- New app (provisioning): Container -> Reverse proxy -> Authentication -> Review and deploy ---------------------
  // Findings the user must acknowledge before a deployment can be reviewed (block findings cannot be acknowledged).
  function provisionAckIds(findings) { return (findings || []).filter((f) => f.severity === 'high' || f.severity === 'review').map((f) => f.id); }
  // Where the app is reachable, and which sign-in choices make sense there (the server decides availability).
  const PROVISION_ACCESS = {
    local: { label: 'Only this PC', text: 'Opens on 127.0.0.1; no route, nothing published.' },
    lan: { label: 'A host name on your network', text: 'An explicit Traefik route. In this deployment Traefik listens on this PC only.' },
    public: { label: 'A public address (Cloudflare Tunnel)', text: 'An explicit Traefik route, published through your existing Cloudflare Tunnel.' },
  };
  // Pure: step states of the wizard. s: { draft, acknowledged[], access, hostname, auth, review, result }.
  // Pure: the Add application wizard (one wizard for every source). Eight stages; the informational ones (stack,
  // storage, publication) are complete as soon as the stage before them is, so they never add mandatory clicks.
  function provisionWizard(s) {
    const st = s || {};
    const draft = st.draft || null;
    const acks = new Set(st.acknowledged || []);
    const pending = draft ? provisionAckIds(draft.findings).filter((id) => !acks.has(id)) : [];
    const containerDone = !!(draft && draft.deployable && !pending.length);
    const hostOk = /^(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(String(st.hostname || ''));
    const proxyDone = containerDone && (st.access === 'local' || ((st.access === 'lan' || st.access === 'public') && hostOk));
    const authDone = proxyDone && !!st.auth && !(st.access === 'public' && st.auth === 'none') && !(st.access === 'local' && st.auth !== 'none' && st.auth !== 'native');
    const deployed = !!(st.result && st.result.ok);
    const verdict = deployed ? provisionVerdict(((st.result || {}).journal || {}).verification) : null;
    const steps = [
      { id: 'container', number: 1, title: 'Application source', done: containerDone, available: true, missing: !draft ? 'Import an application' : !draft.deployable ? 'The draft cannot be deployed yet' : pending.length ? `${pending.length} item(s) to review` : '' },
      { id: 'stack', number: 2, title: 'Stack and dependencies', done: containerDone, available: !!draft, missing: containerDone ? '' : 'Complete the source first' },
      { id: 'storage', number: 3, title: 'Storage and networking', done: containerDone, available: !!draft, missing: containerDone ? '' : 'Complete the source first' },
      { id: 'proxy', number: 4, title: 'Routing', done: proxyDone, available: containerDone, missing: proxyDone ? '' : (st.access && st.access !== 'local' && !hostOk ? 'Enter a host name' : 'Choose where it is reachable') },
      { id: 'auth', number: 5, title: 'Authentication', done: authDone, available: proxyDone, missing: authDone ? '' : 'Choose who has access' },
      { id: 'publish', number: 6, title: 'Publication', done: authDone, available: authDone, missing: authDone ? '' : 'Choose who has access first' },
      { id: 'review', number: 7, title: 'Review and deploy', done: deployed, available: authDone, missing: deployed ? '' : 'Review, then deploy' },
      { id: 'verify', number: 8, title: 'Verify and manage', done: !!(verdict && verdict.state === 'verified'), available: !!st.result, missing: !st.result ? 'Deploy first' : verdict && verdict.state === 'verified' ? '' : 'Some checks are not passed yet' },
    ];
    const current = (steps.find((x) => !x.done && x.available) || steps[steps.length - 1]).id;
    return { steps, current, pendingAcks: pending };
  }
  // Pure: the component states after a deployment, in order: planned, installing, running, healthy, routed,
  // authenticated, published, verified, failed (or skipped when it does not apply). A running container is never
  // reported healthy without its health / backend checks.
  function provisionProgress(result, choices) {
    const c = choices || {};
    const j = (result && result.journal) || {};
    const stage = (id) => (j.stages || []).find((x) => x.stage === id);
    const ver = (id) => (j.verification || []).find((x) => x.stage === id);
    const st = (s) => (!s ? 'pending' : s.status === 'passed' ? 'done' : s.status === 'failed' ? 'failed' : s.status === 'not-applicable' ? 'skipped' : 'pending');
    const failedAny = (j.stages || []).some((x) => x.status === 'failed');
    const items = [
      { id: 'planned', label: 'Planned', state: result ? 'done' : 'pending' },
      { id: 'installing', label: 'Installed', state: st(stage('install')) },
      { id: 'running', label: 'Running', state: st(ver('containers')) },
      { id: 'healthy', label: 'Healthy', state: st(ver('dependencies')) === 'failed' || st(ver('backend')) === 'failed' ? 'failed' : (st(ver('backend')) === 'done' ? 'done' : 'pending') },
      { id: 'routed', label: 'Routed', state: c.access === 'local' ? 'skipped' : st(stage('route')) },
      { id: 'authenticated', label: 'Sign-in', state: c.auth === 'authentik' ? st(stage('authentication')) : 'skipped' },
      { id: 'published', label: 'Published', state: c.access === 'public' ? st(stage('publish')) : 'skipped' },
    ];
    const v = provisionVerdict(j.verification);
    items.push({ id: 'verified', label: 'Verified', state: failedAny || v.counts.failed ? 'failed' : v.state === 'verified' ? 'done' : 'pending' });
    return { items, failed: failedAny || items.some((x) => x.state === 'failed') };
  }
  // Pure: the Compose file a service lands in (same rule as the server's ConvertTo-AppComposeSet).
  function provisionComposeFile(role) {
    const m = { database: 'database', cache: 'cache', messaging: 'messaging', worker: 'workers', support: 'support', init: 'setup', migration: 'setup', maintenance: 'setup' };
    return m[role] ? `compose.${m[role]}.yaml` : 'compose.yaml';
  }
  // Pure: the overall verdict of a deployment's verification stages. Untested stages never count as passed.
  function provisionVerdict(stages) {
    const list = stages || [];
    const n = (st) => list.filter((x) => x.status === st).length;
    const counts = { passed: n('passed'), failed: n('failed'), notTested: n('not-tested'), notApplicable: n('not-applicable') };
    const state = counts.failed ? 'attention' : counts.notTested ? 'partial' : counts.passed ? 'verified' : 'unknown';
    return { counts, state };
  }
  // Pure: a host name suggestion: <app id>.<first domain>.
  function suggestProvisionHostname(appId, domains) {
    const label = suggestLabel(appId || '');
    const d = (domains || []).find(Boolean);
    return label && d ? `${label}.${d}` : '';
  }

  // --- Launcher (DTC tray, start modes, default deployment) ------------------------------------------------------------
  // Pure: Windows paths compare without case and without a trailing backslash.
  function samePath(a, b) {
    const n = (p) => String(p || '').replace(/[\\/]+$/, '').toLowerCase();
    return !!a && !!b && n(a) === n(b);
  }
  // Pure: the banner at the top of the chooser for this start (recovery mode, a missing default, a port fallback).
  function launcherNotice(l) {
    if (!l || !l.available) return null;
    if (l.startMode === 'recovery') {
      const text = String(l.notice || 'No deployment was opened automatically.').replace(/^Recovery mode:\s*/i, '');
      return { tone: 'warn', title: 'Recovery mode', text: text.charAt(0).toUpperCase() + text.slice(1) };
    }
    if (l.notice) return { tone: l.defaultDeployment && l.defaultDeployment.path && !l.defaultDeployment.usable ? 'warn' : 'info', title: '', text: l.notice };
    return null;
  }
  // Pure: what the chooser shows for one deployment: "Default at startup", a "Make default" action, or nothing.
  function launcherDefaultAction(l, project) {
    if (!l || !l.available || !project || !project.summary) return 'none';
    const d = l.defaultDeployment || {};
    if (samePath(d.path, project.summary.path)) return 'is-default';
    return project.summary.kind === 'manager' && project.summary.usable ? 'make-default' : 'none';
  }
  // Pure: one line about Start with Windows.
  function autostartText(a) {
    if (!a || !a.enabled) return { tone: 'neutral', text: 'Off' };
    if (!a.allowedByWindows) return { tone: 'warn', text: 'On, but disabled in Task Manager > Startup apps' };
    if (!a.pointsHere) return { tone: 'warn', text: 'On, but it starts another copy of DTC. Turn it off and on again to use this one.' };
    return { tone: 'ok', text: a.windowless ? 'On (silent, waits for Docker Desktop)' : 'On (waits for Docker Desktop; a console may flash briefly)' };
  }

  // --- Hostname input (lib\IntegrationModel.psm1 Resolve-HostnameInput: the server checks the same rules) -----------------
  const HOSTNAME_INPUT_RE = /^(?=.{1,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/;
  const DNS_LABEL_RE = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;
  function suggestSubdomain(name) { return String(name || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/-+/g, '-').replace(/^-+|-+$/g, '').slice(0, 63).replace(/-+$/, ''); }
  // Pure: what was typed (subdomain or full hostname) -> { ok, hostname, subdomain, error }. A pasted full hostname under
  // the primary domain becomes its subdomain; another domain only with allowFull (Advanced / Expert).
  function resolveHostnameInput(text, primary, allowFull) {
    let t = String(text || '').trim().toLowerCase().replace(/\s+/g, '').replace(/^https?:\/\//, '').replace(/\/.*$/, '').replace(/\.$/, '');
    const d = String(primary || '').trim().toLowerCase().replace(/^\./, '');
    const out = { ok: false, hostname: '', subdomain: '', error: '' };
    if (!t) { out.error = 'Enter a subdomain, for example app.'; return out; }
    if (d && t === d) { out.error = `Enter a name in front of ${d}, for example app.${d}.`; return out; }
    if (d && t.endsWith(`.${d}`)) { t = t.slice(0, -(d.length + 1)); while (t.endsWith(`.${d}`)) t = t.slice(0, -(d.length + 1)); }
    else if (t.includes('.')) {
      if (!d || allowFull) { if (!HOSTNAME_INPUT_RE.test(t)) { out.error = `'${t}' is not a valid hostname.`; return out; } return { ok: true, hostname: t, subdomain: '', error: '' }; }
      out.error = `${t} is not under ${d}. Enter only the subdomain, or switch to Advanced to use another domain.`; return out;
    }
    if (!d) { out.error = 'No primary domain is set: enter the full hostname or set a primary domain in Settings.'; return out; }
    for (const label of t.split('.')) { if (!DNS_LABEL_RE.test(label)) { out.error = `'${label}' is not a valid DNS label: letters, digits and dashes, not starting or ending with a dash.`; return out; } }
    const h = `${t}.${d}`;
    if (!HOSTNAME_INPUT_RE.test(h)) { out.error = `${h} is too long or not a valid hostname.`; return out; }
    return { ok: true, hostname: h, subdomain: t, error: '' };
  }
  const DIAG_TONE = { error: 'err', warning: 'warn', info: 'neutral' };
  function diagnosticTone(d) { return DIAG_TONE[(d && d.severity) || 'info'] || 'neutral'; }

  // --- Health layers (GET /api/health, lib\AppStatus.psm1) -----------------------------------------------------------
  // Core infrastructure decides the deployment status; applications have their own overview where stopped is neutral.
  const APP_FILTERS = [
    ['all', 'All'], ['running', 'Running'], ['stopped', 'Stopped'], ['starting', 'Starting'], ['problem', 'Unhealthy or failed'], ['external', 'External'], ['notChecked', 'Not checked'],
  ];
  const APP_KIND_LABELS = { 'dtc-managed': 'Managed by DTC', 'docker-external': 'Docker, managed elsewhere', 'windows-host': 'Windows host', lan: 'LAN service', connected: 'Connected service' };
  const PREFERENCE_LABELS = { 'on-demand': 'On demand', 'always-running': 'Always running', external: 'Manual / external', disabled: 'Disabled' };
  // Pure: the applications that match a filter (bucket from the server; 'all' matches everything).
  function filterApps(apps, filter) {
    const list = Array.isArray(apps) ? apps : [];
    if (!filter || filter === 'all') return list;
    return list.filter((a) => a && a.bucket === filter);
  }
  // Pure: counts per filter from the list (the server's counts are the same numbers; this keeps the UI consistent).
  function appFilterCounts(apps) {
    const out = { all: 0, running: 0, stopped: 0, starting: 0, problem: 0, external: 0, notChecked: 0 };
    for (const a of Array.isArray(apps) ? apps : []) { out.all += 1; if (a && Object.prototype.hasOwnProperty.call(out, a.bucket)) out[a.bucket] += 1; }
    return out;
  }
  // Pure: which controls an application gets. Only DTC-managed apps get lifecycle controls; everything else is read-only
  // (Open and Check health stay available when it has an address or a route).
  function appControls(a) {
    const st = (a && a.status && a.status.key) || '';
    const running = ['running-healthy', 'running-unchecked', 'running-unhealthy', 'unreachable', 'starting', 'partial', 'restarting'].includes(st);
    const managed = !!(a && a.management && a.management.canControl && a.kind === 'dtc-managed');
    return {
      start: managed && !running && st !== 'stopping', stop: managed && running, restart: managed && running,
      open: !!(a && (a.routeUrl || a.localUrl || a.publicUrl)), logs: managed, health: !!(a && Array.isArray(a.routes) && a.routes.some((r) => r.enabled)),
      settings: true, readOnlyReason: managed ? '' : ((a && a.management && a.management.note) || 'DTC does not control this application.'),
    };
  }
  // Pure: the deployment headline from the core state only. Applications never turn it red.
  function coreHeadline(core) {
    if (!core) return { tone: 'neutral', label: 'Not checked' };
    return { tone: core.tone || 'neutral', label: core.label || 'Not checked' };
  }
  // --- Overview: foundation, attention, request path (GET /api/health, /api/overview, /api/infrastructure) ---------------
  // The core model of GET /api/health is the one authority for infrastructure health; the other two only add facts
  // (tunnel name, domains, routers). Every function here is pure and tolerates missing parts (data still loading).
  const coreItem = (health, id) => ((health && health.core && health.core.components) || []).find((c) => c && c.id === id) || null;
  const isTunnel = (overview, infra) => ((overview && overview.mode) || (infra && infra.mode)) === 'tunnel';
  const RUNNING_CORE = ['ok', 'running'];
  // Pure: the three foundation cards, always Docker, Traefik, cloudflared. A local-only cloudflared is neutral
  // ("Local only") and never makes the deployment unhealthy: the core marks it not required.
  function foundationCards(health, overview, infra) {
    const tunnel = isTunnel(overview, infra);
    const comps = (infra && infra.components) || [];
    const comp = (id) => comps.find((c) => c && c.id === id) || { facts: {} };
    const tone = (c) => (c ? c.tone || 'neutral' : 'neutral');
    const engine = coreItem(health, 'docker'); const proxy = coreItem(health, 'socket-proxy');
    const traefik = coreItem(health, 'traefik'); const cfd = coreItem(health, 'cloudflared');
    const roles = tunnel ? ['traefik', 'socket-proxy', 'cloudflared'] : ['traefik', 'socket-proxy'];
    const up = roles.filter((r) => { const c = coreItem(health, r); return c && RUNNING_CORE.includes(c.state); }).length;
    const version = (comp('docker').facts || {}).serverVersion || '';
    const engineOk = !!engine && engine.state === 'ok';
    const docker = {
      id: 'docker', title: 'Docker', tone: !engine ? 'neutral' : engine.state === 'failed' ? 'err' : proxy && proxy.state === 'failed' ? 'err' : engineOk ? 'ok' : tone(engine),
      label: !engine ? 'Not checked' : engineOk ? 'Engine answering' : engine.state === 'failed' ? 'Engine not reachable' : 'Not checked',
      lines: [
        ['Engine', !engine ? 'Not checked' : engineOk ? `Answering${version ? ` · version ${version}` : ''}` : engine.detail],
        ['Infrastructure containers', engine && !engineOk ? 'Not checked (engine not reachable)' : `${up} of ${roles.length} running`],
      ],
      supporting: proxy ? [{ id: 'socket-proxy', label: 'Docker socket proxy', tone: tone(proxy), state: proxy.state, detail: proxy.detail, role: 'Supporting component: gives Traefik read-only access to Docker.' }] : [],
    };
    const routers = ((infra && infra.flows) || []).filter((f) => f && f.enabled);
    const loaded = routers.filter((f) => f.router && f.router.status === 'enabled').length;
    const broken = routers.filter((f) => f.router && f.router.status !== 'enabled').length;
    const missing = routers.filter((f) => !f.router).length;
    const dash = (overview && overview.dashboard) || (infra && infra.dashboard) || {};
    const tr = {
      id: 'traefik', title: 'Traefik', tone: tone(traefik), label: !traefik ? 'Not checked' : traefik.state === 'ok' ? 'Running, API answering' : traefik.state === 'failed' ? 'Problem' : traefik.state === 'warning' ? 'Starting' : 'Not checked',
      lines: [
        ['State', traefik ? traefik.detail : 'Not checked'],
        ['Routes', !infra ? 'Reading…' : !routers.length ? 'No enabled service yet' : `${loaded} of ${routers.length} loaded${broken ? ` · ${broken} with errors` : ''}${missing ? ` · ${missing} not loaded` : ''}`],
        ['Dashboard', (() => { const r = dashboardReach(dash, overview && overview.status, null); return `On this PC: ${r.local.text.toLowerCase()}; public: ${r.public.state === 'not-configured' ? 'not configured' : `${r.public.text.toLowerCase()} (${String(dash.publicUrl || '').replace(/^https:\/\//, '')})`}`; })()],
      ],
      supporting: [],
    };
    const t = (overview && overview.tunnel) || null;
    const cf = !tunnel
      ? { id: 'cloudflared', title: 'cloudflared', tone: 'neutral', label: 'Local only', notConfigured: true,
        lines: [['Tunnel', 'Not configured: this deployment is local only, so nothing is published through Cloudflare.']], supporting: [] }
      : { id: 'cloudflared', title: 'cloudflared', tone: tone(cfd), label: !cfd ? 'Not checked' : cfd.state === 'ok' ? 'Connected' : cfd.state === 'failed' ? 'Problem' : cfd.state === 'warning' ? 'Starting' : 'Not checked',
        lines: [['Connector', cfd ? cfd.detail : 'Not checked'],
          ['Tunnel', t ? `${t.name || 'tunnel'}: ${t.status || 'unknown'}` : 'Not checked with Cloudflare'],
          ['Connections', t && !t.error ? String(t.connections || 0) : 'Not checked']], supporting: [] };
    return [docker, tr, cf];
  }
  // Pure: the key figures under the foundation (domains, published services, application availability).
  function overviewFigures(health, overview) {
    const s = (overview && overview.services) || {};
    const c = (health && health.counts) || null;
    const domains = ((overview && overview.domains) || []).map((d) => d && d.name).filter(Boolean);
    return {
      domains: { value: domains.length ? domains.join(', ') : isTunnel(overview) ? 'None' : 'Not needed', sub: isTunnel(overview) ? 'Services publish only under these' : 'Local only' },
      services: { value: `${s.published || 0} published`, sub: `${s.enabled || 0} enabled of ${s.total || 0}` },
      apps: c ? { value: `${c.running || 0} running`, sub: [c.stopped ? `${c.stopped} stopped on purpose` : '', c.problem ? `${c.problem} need attention` : '', c.starting ? `${c.starting} starting` : '', c.external ? `${c.external} external` : ''].filter(Boolean).join(' · ') || `${c.total || 0} known`, tone: c.problem ? 'err' : 'ok', problem: c.problem || 0, total: c.total || 0 }
        : { value: 'Reading…', sub: '', tone: 'neutral', problem: 0, total: 0 },
    };
  }
  const CORE_TARGET = { docker: 'diagnostics', traefik: 'diagnostics', 'socket-proxy': 'diagnostics', cloudflared: 'cloudflare', manager: 'diagnostics' };
  const SUB_TARGET = { authentik: 'identity', 'cloudflare-access': 'cloudflare' };
  const TONE_ORDER = { err: 0, warn: 1, neutral: 2, info: 2 };
  // Pure: one list of what genuinely needs doing. Each problem appears once: infrastructure from the core model,
  // configuration notices from /api/overview, applications only when they fail or are marked Always running and are
  // not running. Intentionally stopped applications never appear. opts: { verified, cloudflareReady, max }.
  function attentionItems(health, overview, opts = {}) {
    const out = [];
    for (const c of (health && health.core && health.core.components) || []) {
      if (c && c.required !== false && ['failed', 'warning'].includes(c.state)) out.push({ id: `core-${c.id}`, tone: c.state === 'failed' ? 'err' : 'warn', text: `${c.label}: ${c.detail}`, target: CORE_TARGET[c.id] || 'diagnostics' });
    }
    for (const s of (health && health.subsystems) || []) {
      if (s && ['failed', 'warning'].includes(s.state)) out.push({ id: `sub-${s.id}`, tone: s.state === 'failed' ? 'err' : 'warn', text: `${s.label}: ${s.detail}${s.impact ? ` ${s.impact}` : ''}`, target: SUB_TARGET[s.id] || 'applications' });
    }
    for (const n of (overview && overview.notices) || []) if (n) out.push({ id: n.id, tone: n.tone || 'warn', text: n.text, target: n.target || 'services' });
    const problems = ((health && health.applications) || []).filter((a) => a && a.bucket === 'problem');
    const max = opts.max || 6;
    problems.slice(0, max).forEach((a) => out.push({ id: `app-${a.id}`, tone: a.status && a.status.alert && !['failed', 'running-unhealthy', 'missing'].includes(a.status.key) ? 'warn' : 'err',
      text: `${a.name}: ${(a.status && a.status.label) || 'problem'}${a.status && a.status.reason ? `. ${a.status.reason}` : ''}`, target: `applications/${encodeURIComponent(a.id)}`, app: a.id }));
    if (problems.length > max) out.push({ id: 'app-more', tone: 'warn', text: `${problems.length - max} more application(s) need attention.`, target: 'applications' });
    if (overview && overview.upgrade && overview.upgrade.state === 'available') out.push({ id: 'upgrade', tone: 'info', action: 'upgrade', text: `Newer application files are available (${overview.upgrade.installedVersion} → ${overview.upgrade.sourceVersion}): preview the upgrade.` });
    if (overview && overview.installed && overview.services && overview.services.total === 0) out.push({ id: 'first-service', tone: 'info', text: 'Add your first application or service.', target: 'add' });
    if (isTunnel(overview) && opts.cloudflareReady && !(overview.dashboard && overview.dashboard.enabled)) out.push({ id: 'publish-dashboard', tone: 'info', text: 'Publish the Traefik dashboard to test the whole public path.', target: 'dashboard' });
    if (overview && overview.installed && !opts.verified) out.push({ id: 'verify', tone: 'info', action: 'verify', text: 'Not verified end to end in this session: use Verify end to end at the top of this page.' });
    return out.map((x, i) => ({ ...x, i })).sort((a, b) => (TONE_ORDER[a.tone] ?? 2) - (TONE_ORDER[b.tone] ?? 2) || a.i - b.i).map(({ i, ...x }) => x);
  }

  // Request path (Infrastructure Explorer). HTTP hops in forwarding order; DNS is a lookup the browser makes before it
  // connects, and authentik is asked by Traefik on the side (ForwardAuth): neither is a hop on the request line.
  const PATH_LANES = [
    ['internet', 'Internet', ['browser']],
    ['cloudflare', 'Cloudflare', ['edge', 'access', 'tunnel']],
    ['host', 'This PC · Docker', ['cloudflared', 'traefik', 'router', 'middleware', 'service', 'network', 'app']],
  ];
  const BEGINNER_HIDDEN = ['router', 'middleware', 'service', 'network'];
  const isAuthMiddleware = (name) => /-authentik(@\w+)?$/.test(String(name || ''));
  // Pure: the middleware chain of one followed service in Traefik's order (the loaded router when there is one, else
  // what the generator writes: the authentik ForwardAuth first, then the service's own middlewares).
  function middlewareChain(flow) {
    if (!flow) return [];
    if (flow.router && Array.isArray(flow.router.middlewares) && flow.router.middlewares.length) return flow.router.middlewares.slice();
    return [...(flow.auth === 'authentik' ? [`${flow.name}-authentik`] : []), ...(flow.middlewares || [])];
  }
  // Pure: what the diagram draws for the whole deployment or one followed service at one level.
  // Returns { lanes: [[zone, label, ids]], lookup: 'dns'|null, auth: { at, id }|null, chain: [names], destination:
  // 'docker'|'host'|'lan'|'mixed'|'none', notConfigured: [ids], levelHidden: [ids] }.
  function pathTopology(m, flow, level) {
    const comps = {}; for (const c of (m && m.components) || []) if (c) comps[c.id] = c;
    const tunnel = (m && m.mode) === 'tunnel';
    const lvl = levelIndex(level);
    const enabled = ((m && m.flows) || []).filter((f) => f && f.enabled);
    const types = flow ? [flow.target && flow.target.type] : [...new Set(enabled.map((f) => f.target && f.target.type))];
    const destination = !types.length || !types[0] ? 'none' : types.length > 1 ? 'mixed' : types[0] === 'docker' ? 'docker' : types[0] === 'host' ? 'host' : 'lan';
    const chain = flow ? middlewareChain(flow) : [];
    const usesAuth = flow ? flow.auth === 'authentik' || chain.some(isAuthMiddleware) : !!comps.identity && comps.identity.applicable !== false;
    const configured = (id) => {
      const c = comps[id];
      if (!c || c.applicable === false) return false;
      if (!flow) {
        if (id === 'network') return destination === 'docker' || destination === 'mixed' || destination === 'none';
        if (id === 'middleware') return enabled.some((f) => middlewareChain(f).length);
        return true;
      }
      const local = flow.exposure === 'local';
      if (['edge', 'tunnel', 'cloudflared', 'dns'].includes(id)) return tunnel && !local;
      if (id === 'access') return flow.exposure === 'access';
      if (id === 'middleware') return chain.length > 0;
      if (id === 'network') return flow.target && flow.target.type === 'docker';
      return true;
    };
    const notConfigured = []; const levelHidden = [];
    const lanes = PATH_LANES.map(([zone, label, ids]) => [zone, label, ids.filter((id) => {
      if (!comps[id]) return false;
      if (!configured(id)) { notConfigured.push(id); return false; }
      if (lvl === 0 && BEGINNER_HIDDEN.includes(id)) { levelHidden.push(id); return false; }
      return true;
    })]).filter(([, , ids]) => ids.length);
    const lookup = comps.dns && configured('dns') ? 'dns' : null;
    if (comps.dns && !lookup) notConfigured.push('dns');
    const at = lvl === 0 || !lanes.some(([, , ids]) => ids.includes('middleware')) ? 'traefik' : 'middleware';
    const auth = usesAuth && comps.identity ? { at, id: 'identity' } : null;
    if (comps.identity && !auth) notConfigured.push('identity');
    return { lanes, lookup, auth, chain: lvl >= 2 ? chain : [], chainText: chain.join(' → '), destination, notConfigured, levelHidden };
  }

  // --- Applications (Milestone 3): one row per application, joining GET /api/health (runtime) and GET /api/applications
  // (ownership registry). Ownership decides what DTC may change; these helpers only describe and link.
  const OWNERSHIP = {
    managed: { label: 'DTC Managed', tone: 'ok', text: 'Installed by DTC: DTC may start, stop, update, back up and remove it.' },
    integrated: { label: 'DTC Integrated', tone: 'info', text: 'Another tool owns the containers; DTC owns only the route, sign-in and publication it created.' },
    observed: { label: 'DTC Observed', tone: 'neutral', text: 'Listed and monitored only: DTC changes nothing about it.' },
    route: { label: 'Route only', tone: 'neutral', text: 'DTC routes to a container it did not install; start and stop it where it was created.' },
    external: { label: 'Outside Docker', tone: 'neutral', text: 'Runs on this PC, a NAS or another device; DTC only routes to it and checks that it answers.' },
  };
  // Pure: the ownership class of an application (registry mode when known, else from the runtime kind).
  function appOwnership(a, reg) {
    const key = reg && OWNERSHIP[reg.mode] ? reg.mode : a && a.kind === 'dtc-managed' ? 'managed' : a && a.kind === 'docker-external' ? 'route' : 'external';
    return { key, ...OWNERSHIP[key] };
  }
  // Pure: where an application came from.
  function appSourceText(a, reg) {
    const o = appOwnership(a, reg).key;
    if (o === 'managed') return `DTC installation${reg && reg.recipe ? ` (recipe ${reg.recipe})` : ''}`;
    if (o === 'integrated' || o === 'observed') return `Found running on this Docker engine${reg && reg.authority && reg.authority.label ? `, created with ${reg.authority.label}` : ''}`;
    if (o === 'route') return 'A route added to an existing container';
    return a && a.kind === 'connected' ? 'Connected service (outside Docker)' : 'A route to a service outside Docker';
  }
  // Pure: how visitors sign in on one route. Cloudflare Access and authentik are identity checks; nothing else is.
  function routeAuthText(r) {
    if (!r) return '';
    const parts = [];
    if (r.publish && r.access) parts.push('Cloudflare Access');
    if (r.auth === 'authentik') parts.push('authentik');
    if (parts.length) return parts.join(' + ');
    return r.publish ? 'No sign-in in front (the application\'s own login, if any)' : 'This network only (no sign-in in front)';
  }
  // Pure: one container port as Docker reports it. Never assumes a host port: only a hostPort means it is published.
  function portText(p) {
    if (!p) return '';
    const base = `${p.port}/${p.protocol || 'tcp'}`;
    if (!p.hostPort) return `${base} (Docker networks only, not published on the host)`;
    const ip = !p.hostIp || p.hostIp === '0.0.0.0' || p.hostIp === '::' ? 'all addresses' : p.hostIp;
    return `${base} → host port ${p.hostPort} on ${ip}`;
  }
  // Pure: the addresses Open Application may offer. Only configured addresses, each labelled with what it is; none is
  // claimed to work until a check verifies it.
  function appOpenTargets(a) {
    const out = []; const seen = new Set();
    const add = (label, url, note) => { if (url && !seen.has(url)) { seen.add(url); out.push({ label, url, note }); } };
    for (const r of (a && a.routes) || []) if (r && r.enabled && r.publish && r.publicUrl) add(`Public: ${r.hostnames[0]}`, r.publicUrl, r.access ? 'Cloudflare Access asks for a login first.' : '');
    if (a && a.localUrl) add('On this PC (published host port)', a.localUrl, 'The port DTC published for it.');
    for (const r of (a && a.routes) || []) if (r && r.enabled && !r.publish && r.localUrl) add(`Local route: ${r.hostnames[0]}`, r.localUrl, 'Works where this name resolves to this PC.');
    return out;
  }
  // Pure: the published routes Configure Security can open on Identity & Access (#identity/apps/<route>).
  function appSecurityTargets(a) {
    return ((a && a.routes) || []).filter((r) => r && r.enabled).map((r) => ({ name: r.name, label: (r.hostnames || [])[0] || r.name, auth: routeAuthText(r), href: `#identity/apps/${encodeURIComponent(r.name)}` }));
  }
  // Pure: text search over name, hostnames, images, containers and project.
  function appMatches(a, reg, q) {
    const t = String(q || '').trim().toLowerCase();
    if (!t) return true;
    const hay = [a && a.name, a && a.project, reg && reg.recipe, ...((a && a.routes) || []).flatMap((r) => r.hostnames || []), ...((a && a.containers) || []).flatMap((c) => [c.name, c.image])].filter(Boolean).join(' ').toLowerCase();
    return hay.includes(t);
  }

  // --- Published Services (Milestone 4) -----------------------------------------------------------------------------
  // Pure: reachability of one published service from its last request-path check (POST /api/services/health):
  // backend (Traefik to the backend), on this PC (through Traefik's local entry point) and public (the public URL).
  // Before a check, or for a check that was not performed, the answer is "Not checked" - never reachable.
  const REACH_CHECKS = [['backend', 'Backend'], ['http', 'On this PC'], ['public', 'Public']];
  function serviceReachability(v, r) {
    const local = !v || v.exposure === 'local';
    return REACH_CHECKS.map(([id, label]) => {
      if (id === 'public' && local) return { id, label, state: 'unused', text: 'Not published' };
      const c = r && Array.isArray(r.checks) ? r.checks.find((x) => x && x.id === id) : null;
      if (!c || !c.performed || c.state === 'skipped') return { id, label, state: 'unchecked', text: 'Not checked', detail: c ? c.message : '' };
      const state = { ok: 'verified', failed: 'failed', warning: 'warning', auth: 'auth', stopped: 'stopped' }[c.state] || 'unchecked';
      const text = { verified: 'Verified', failed: c.resultLabel || 'Failed', warning: c.resultLabel || 'Warning', auth: 'Login page answers', stopped: 'Application stopped', unchecked: 'Not checked' }[state];
      return { id, label, state, text, detail: c.message };
    });
  }

  // --- Identity & Access (Milestone 5) --------------------------------------------------------------------------------
  // Pure: the rows of one route's authentication policy. x: launcher entry (GET /api/identity), s: the service, d: the
  // identity state. Identity checks (authentik, Cloudflare Access) are kept apart from bot protection (Turnstile, which
  // DTC does not manage) and from the application's own login (which DTC never changes and usually cannot see).
  function authPolicyRows(x, s, d) {
    const mode = (x && x.authMode) || (s && s.auth === 'authentik' ? 'authentik' : 'none');
    const ak = ['authentik', 'layered', 'layered-unconfirmed'].includes(mode) || (s && s.auth === 'authentik');
    const publish = x ? !!x.publish : !!(s && s.publish);
    const chain = (x && Array.isArray(x.middlewares) ? x.middlewares : []);
    const health = d && d.health;
    const acc = x && x.access;
    const accApps = acc && acc.checked ? (acc.apps || []) : null;
    return [
      ['Published service', (x && x.service) || (s && s.name) || ''],
      ['Hostname', (x && x.hostname) || (s && (s.hostnames || [])[0]) || ''],
      ['Identity provider', ak ? 'authentik (ForwardAuth)' : 'None in front of the application'],
      ['Traefik middlewares, in order', chain.length ? chain.join(' → ') : 'none'],
      ['Provider connectivity', !ak ? 'Not used by this route' : !health ? 'Not checked' : health.Live ? (health.Ready ? 'authentik answers and is ready' : 'authentik answers, not ready') : `Unreachable: ${health.Message || 'no answer'}`],
      ['Configuration', x && x.diagnosis ? (x.diagnosis.label || x.diagnosis.state) : 'Not checked'],
      // An Access application covering the hostname is reported whatever the route's publication says (a leftover
      // Access application still asks visitors to log in).
      ['Cloudflare Access', accApps && accApps.length ? `${publish ? 'In front' : 'Access application exists'} (${accApps.map((a) => a.name).join(', ')})`
        : !publish ? 'Not used (not published through Cloudflare)' : accApps === null ? `Not checked${acc && acc.error ? `: ${acc.error}` : ''}` : 'No Access application covers it'],
      ['Bot protection (Cloudflare Turnstile)', 'Not managed by DTC. Turnstile is bot protection, not sign-in; set it in Cloudflare if you use it.'],
      ['The application\'s own login', 'Not changed by DTC (never disabled); its status is not visible to DTC'],
    ];
  }

  // --- Runtime and health accuracy (Milestone 6) ------------------------------------------------------------------------
  // Pure: where the Traefik dashboard is reachable, from evidence only. Local: Traefik's API (the dashboard port on
  // 127.0.0.1) answered, or the verification's local check. Public: configured is not reachable; only the verification's
  // public URL check (the Cloudflare Access login answering) verifies it. States: verified, unreachable, configured,
  // not-configured, unchecked.
  const REACH_TEXT = { verified: 'Verified reachable', unreachable: 'Unreachable', configured: 'Configured, not verified', 'not-configured': 'Not configured', unchecked: 'Not checked' };
  function dashboardReach(dash, status, verify) {
    const checks = {}; for (const c of (verify && verify.dv && verify.dv.checks) || []) if (c && c.id) checks[c.id] = c;
    const st = (status && status.stack) || null;
    const traefik = st && (st.Containers || []).find((c) => c && c.Role === 'traefik');
    let local = 'unchecked'; let localWhy = '';
    if (checks['local-dashboard']) { local = checks['local-dashboard'].state === 'ok' ? 'verified' : checks['local-dashboard'].state === 'failed' ? 'unreachable' : 'unchecked'; localWhy = checks['local-dashboard'].message || ''; }
    else if (st && st.TraefikApi) { local = 'verified'; localWhy = 'Traefik\'s API answered on this PC.'; }
    else if (traefik && traefik.State === 'running') { local = 'unreachable'; localWhy = 'Traefik runs, but its API does not answer.'; }
    else if (traefik) { local = 'unreachable'; localWhy = `Traefik is ${traefik.State || 'not running'}.`; }
    let pub = 'not-configured'; let pubWhy = '';
    if (dash && dash.enabled) {
      const c = checks['public-url'];
      pub = !c ? 'configured' : c.state === 'ok' ? 'verified' : c.state === 'failed' ? 'unreachable' : 'configured';
      pubWhy = c ? c.message || '' : 'Run the verification to check the public address.';
    }
    return { local: { state: local, text: REACH_TEXT[local], why: localWhy }, public: { state: pub, text: REACH_TEXT[pub], why: pubWhy } };
  }

  // Pure: the availability line of one request-path check (POST /api/services/health).
  function pathAvailabilityText(r) {
    const a = r && r.availability;
    if (!a) return null;
    const tone = { available: 'ok', 'unavailable-stopped': 'neutral', 'unavailable-application': 'warn', 'failed-path': 'err', 'not-verified': 'neutral' }[a.state] || 'neutral';
    return { tone, text: a.text };
  }

  // --- Application removal (1.6.1) -----------------------------------------------------------------------------------
  // What each item of a removal preview does, as a chip: removed, permanently deleted, kept, to do by hand, not checked.
  const rmArr = (v) => (Array.isArray(v) ? v : []);
  const REMOVAL_ACTIONS = {
    remove: ['Remove', 'warn'], delete: ['Delete permanently', 'err'], keep: ['Keep', 'ok'], manual: ['Do by hand', 'info'], blocked: ['Not checked', 'neutral'],
  };
  function removalActionChip(action, permanent) {
    const a = REMOVAL_ACTIONS[action] || [String(action || ''), 'neutral'];
    return { label: action === 'delete' && permanent === false ? 'Delete' : a[0], tone: action === 'delete' && permanent === false ? 'warn' : a[1] };
  }
  const REMOVAL_STEP = { done: ['Done', 'ok'], skipped: ['Skipped', 'neutral'], failed: ['Failed', 'err'], 'not-run': ['Not run', 'warn'] };
  function removalStepChip(status) { const s = REMOVAL_STEP[status] || [String(status || ''), 'neutral']; return { label: s[0], tone: s[1] }; }
  // Counts for the dialog's summary line (what is removed, permanently deleted and kept).
  function removalCounts(plan) {
    const out = { remove: 0, delete: 0, keep: 0, manual: 0, blocked: 0 };
    for (const s of rmArr(plan && plan.sections)) for (const i of rmArr(s.items)) if (out[i.action] !== undefined) out[i.action] += 1;
    return out;
  }
  // The apply button is enabled only for a plan without blockers, after the review box is ticked and, for a permanent
  // deletion, after the exact project name is typed.
  function removalCanApply(plan, reviewed, typed) {
    if (!plan || !plan.canApply || !reviewed) return false;
    if (plan.typedConfirmation) return String(typed || '').trim() === plan.typedConfirmation;
    return true;
  }
  // The label of the apply button for an operation.
  function removalVerb(operation) { return ({ unpublish: 'Unpublish', uninstall: 'Uninstall', everything: 'Remove everything' })[operation] || 'Remove'; }
  // Which operation the dialog opens with: the requested one when it is available, else the first available one.
  function removalDefaultOperation(operations, requested) {
    const list = rmArr(operations);
    const want = list.find((o) => o.id === requested && o.available);
    if (want) return want.id;
    const first = list.find((o) => o.available);
    return first ? first.id : (requested || 'unpublish');
  }
  // Findings of one service change for the preview (Split-ChangeFindings): this change's own findings, errors of other
  // services (they block every change and are never hidden), findings of other services the change introduces, and the
  // unchanged findings of other services (collapsed).
  const GUIDANCE = /^(The container .+ must be attached|The Windows app must listen)/;
  function changeFindingGroups(context) {
    const c = context || {};
    const tag = (i) => Object.assign({}, i, { guidance: GUIDANCE.test(i.message || '') });
    const others = rmArr(c.others).map(tag);
    return {
      change: rmArr(c.change).map(tag),
      resolved: Number(c.resolved) || 0,
      blocking: others.filter((i) => i.level === 'Error'),
      introduced: others.filter((i) => i.level !== 'Error' && !i.preExisting),
      unchanged: others.filter((i) => i.level !== 'Error' && i.preExisting),
    };
  }
  function changeFindingTone(i) { return i.level === 'Error' ? 'err' : (i.guidance || i.level === 'Info') ? 'neutral' : 'warn'; }
  function changeFindingLabel(i) { return `${i.service ? `${i.service}: ` : ''}${i.level === 'Error' ? 'Error' : i.guidance ? 'Reminder' : i.level === 'Info' ? 'Note' : 'Warning'}${i.preExisting === false ? ' (new)' : ''}`; }

  return {
    ROUTING_STATES, routingState, routingEvidence, endpointAudience, endpointKind, ROUTING_HELP, routingHelp, journeyPath,
    DEPLOYMENT_STATES, deploymentState, statusTone, serviceGroups, terminationText, healthText, shortImage, roleSource, catalogInstallState, instanceTitle,
    catalogAccessText, authFitText, compatSummary, sortFindings, findingTone, backupTitle, catalogStatus, catalogStatusMatches, verificationText,
    provisionAckIds, PROVISION_ACCESS, provisionWizard, provisionVerdict, provisionProgress, provisionComposeFile, suggestProvisionHostname,
    samePath, launcherNotice, launcherDefaultAction, autostartText,
    IDENTITY_STATES, identityState, googleRedirectUri, isGoogleClientId, identityNextStep, identityWizard, wizardNeighbours, CREDENTIAL_STATUS, credentialStatus,
    appProtectionState, protectionSummary,
    LEVELS, LEVEL_TITLES, DEFAULT_LEVEL, normalizeLevel, levelIndex, isVisibleAt,
    DIMENSIONS, COMPONENT_STATUS, componentStatus, firstBlocked, suggestAppName, displayNameFromLabel, choosePort, reachOptions,
    suggestLabel, suggestServiceName, autoName, autoNameFromSource, autoNameEdit, autoNameReset, isValidSubdomain, joinHostname, splitHostname,
    detectTarget, isPrivateIPv4,
    BACKEND_QUESTION, WHERE, whereFromTargetType, isLoopbackHost, parseBackendAddress, sameTarget, targetUrl, ROLE_LABELS, backendCandidates, chooseBackend,
    visibleGuidance, parseBackendUrl, backendValidation, backendHeadline, backendStatus,
    stableStringify, fingerprint, reviewState, markReviewed, reopenReview,
    STATUS, statusFromReview, worstStatus,
    formatBytes, splitEmails, isEmail,
    APP_FILTERS, APP_KIND_LABELS, PREFERENCE_LABELS, filterApps, appFilterCounts, appControls, coreHeadline, pathAvailabilityText,
    foundationCards, overviewFigures, attentionItems, PATH_LANES, middlewareChain, pathTopology, isAuthMiddleware,
    OWNERSHIP, appOwnership, appSourceText, routeAuthText, portText, appOpenTargets, appSecurityTargets, appMatches,
    serviceReachability, authPolicyRows, REACH_TEXT, dashboardReach,
    suggestSubdomain, resolveHostnameInput, diagnosticTone,
    NAV_GROUPS, NAV_HUBS, navHubFor, navTabFor, navTabs,
    REMOVAL_ACTIONS, removalActionChip, removalStepChip, removalCounts, removalCanApply, removalVerb, removalDefaultOperation, changeFindingGroups, changeFindingTone, changeFindingLabel,
  };
});

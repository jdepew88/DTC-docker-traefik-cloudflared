'use strict';
// Developer tests for webui\logic.js (Node.js is a development tool only; end users never need it).
//   node tests\ui-logic.test.js
const assert = require('assert');
const L = require('../webui/logic.js');

let passed = 0;
const failures = [];
function test(name, fn) {
  try { fn(); passed++; console.log(`[PASS] ${name}`); } catch (e) { failures.push(name); console.log(`[FAIL] ${name}  ${e.message}`); }
}

test('detail levels: order, normalization, visibility', () => {
  assert.deepStrictEqual(L.LEVELS, ['beginner', 'intermediate', 'advanced', 'expert']);
  assert.strictEqual(L.DEFAULT_LEVEL, 'intermediate'); // new users start at Intermediate (a saved choice wins)
  assert.strictEqual(L.normalizeLevel('nope'), 'intermediate');
  assert.ok(L.isVisibleAt('advanced', 'expert'));
  assert.ok(!L.isVisibleAt('advanced', 'intermediate'));
  assert.ok(L.isVisibleAt(undefined, 'beginner'));
});

test('labels: display names become DNS labels', () => {
  assert.strictEqual(L.suggestLabel('Mediabox'), 'mediabox');
  assert.strictEqual(L.suggestLabel('Home Assistant!'), 'home-assistant');
  assert.strictEqual(L.suggestLabel('traefik-home'), 'traefik-home');
  assert.strictEqual(L.suggestLabel('traefik__home'), 'traefik-home');
  assert.strictEqual(L.suggestLabel('  Café Ünïcode  '), 'cafe-unicode');
  assert.strictEqual(L.suggestLabel('x'.repeat(80)).length, 63);
  assert.strictEqual(L.suggestServiceName('A'.repeat(60)).length, 40);
  assert.strictEqual(L.suggestLabel('---'), '');
});

test('auto naming: follows the source until edited, then keeps the manual value', () => {
  let st = L.autoNameFromSource({ value: '', custom: false }, 'Mediabox');
  assert.deepStrictEqual(st, { value: 'mediabox', custom: false });
  st = L.autoNameEdit(st, 'movies', 'Mediabox');
  assert.deepStrictEqual(st, { value: 'movies', custom: true });
  st = L.autoNameFromSource(st, 'Mediabox 2');
  assert.strictEqual(st.value, 'movies', 'a later display-name change must not overwrite the edit');
  st = L.autoNameReset('Mediabox 2');
  assert.deepStrictEqual(st, { value: 'mediabox-2', custom: false });
  st = L.autoNameEdit(st, 'mediabox-2', 'Mediabox 2');
  assert.strictEqual(st.custom, false, 'typing the suggestion is not a manual override');
});

test('dashboard hostname suggestion from the instance name', () => {
  assert.strictEqual(L.joinHostname(L.suggestLabel('traefik-home'), 'example.com'), 'traefik-home.example.com');
  assert.strictEqual(L.joinHostname('', 'example.com'), 'example.com');
});

test('subdomain validation', () => {
  assert.ok(L.isValidSubdomain('movies'));
  assert.ok(L.isValidSubdomain('a.b-c'));
  for (const bad of ['', '-a', 'a-', 'a_b', 'a..b', 'UP', 'a b']) assert.ok(!L.isValidSubdomain(bad), bad);
});

test('hostname splitting uses the longest allowed domain', () => {
  const zones = ['example.com', 'lab.example.com'];
  assert.deepStrictEqual(L.splitHostname('app.lab.example.com', zones), { sub: 'app', domain: 'lab.example.com', allowed: true });
  assert.deepStrictEqual(L.splitHostname('example.com', zones), { sub: '', domain: 'example.com', allowed: true });
  assert.strictEqual(L.splitHostname('x.other.net', zones).allowed, false);
});

test('target detection', () => {
  assert.strictEqual(L.detectTarget('uptime-kuma'), 'docker');
  assert.strictEqual(L.detectTarget('localhost'), 'host');
  assert.strictEqual(L.detectTarget('127.0.0.1'), 'host');
  assert.strictEqual(L.detectTarget('10.20.30.11'), 'lan');
  assert.strictEqual(L.detectTarget('nas.lan'), 'lan');
  assert.strictEqual(L.detectTarget('x', 'host'), 'host');
  assert.ok(L.isPrivateIPv4('192.168.1.2') && !L.isPrivateIPv4('8.8.8.8'));
});

test('fingerprints are stable and order-independent for objects', () => {
  assert.strictEqual(L.fingerprint({ a: 1, b: [1, 2] }), L.fingerprint({ b: [1, 2], a: 1 }));
  assert.notStrictEqual(L.fingerprint({ a: 1 }), L.fingerprint({ a: 2 }));
  assert.notStrictEqual(L.fingerprint([1, 2]), L.fingerprint([2, 1]));
});

test('review state: reviewed, invalidated by changes, reopened', () => {
  const fp1 = L.fingerprint({ port: 8180 });
  const fp2 = L.fingerprint({ port: 8280 });
  let store = {};
  assert.strictEqual(L.reviewState(store, 'local-config', fp1), 'unreviewed');
  store = L.markReviewed(store, 'local-config', fp1);
  assert.strictEqual(L.reviewState(store, 'local-config', fp1), 'reviewed');
  assert.strictEqual(L.reviewState(store, 'local-config', fp2), 'stale', 'a changed configuration invalidates the review');
  store = L.reopenReview(store, 'local-config');
  assert.strictEqual(L.reviewState(store, 'local-config', fp1), 'unreviewed');
});

test('reviewing never changes a validation status', () => {
  // The vocabulary keeps them separate: worstStatus ignores "reviewed".
  assert.strictEqual(L.worstStatus(['failed', 'reviewed']), 'failed');
  assert.strictEqual(L.worstStatus(['validated', 'reviewed']), 'validated');
  assert.strictEqual(L.STATUS.reviewed.tone, 'info');
  assert.strictEqual(L.STATUS.failed.tone, 'err');
});

test('server review items map onto the status vocabulary', () => {
  assert.strictEqual(L.statusFromReview('ok', 'validated'), 'validated');
  assert.strictEqual(L.statusFromReview('ok', 'applied'), 'applied');
  assert.strictEqual(L.statusFromReview('ok', 'verified'), 'healthy');
  assert.strictEqual(L.statusFromReview('failed', 'validated'), 'failed');
  assert.strictEqual(L.worstStatus(['validated', 'warning', 'pending']), 'warning');
});

test('emails and sizes', () => {
  assert.deepStrictEqual(L.splitEmails('a@b.co, c@d.org;\n e@f.net'), ['a@b.co', 'c@d.org', 'e@f.net']);
  assert.ok(L.isEmail('a.b+c@example.com') && !L.isEmail('nope@'));
  assert.strictEqual(L.formatBytes(1536), '1.5 KB');
});

test('discovery: application names from containers', () => {
  assert.strictEqual(L.suggestAppName({ name: 'docker-compose-prowlarr-1', compose: { project: 'docker-compose', service: 'prowlarr' } }), 'prowlarr');
  assert.strictEqual(L.suggestAppName({ name: 'media-sonarr-2', compose: { project: 'media', service: '' } }), 'sonarr');
  assert.strictEqual(L.suggestAppName({ name: 'Uptime_Kuma', compose: {} }), 'uptime-kuma');
  assert.strictEqual(L.suggestAppName({ name: '', compose: {}, image: 'ghcr.io/hotio/prowlarr:latest' }), 'prowlarr');
  assert.strictEqual(L.displayNameFromLabel('uptime-kuma'), 'Uptime Kuma');
});

test('discovery: port preselection never picks UDP, blocked or database ports first', () => {
  const ports = [{ port: 5432, proto: 'tcp', guess: 'not-http' }, { port: 3478, proto: 'udp', guess: 'not-http' }, { port: 2375, proto: 'tcp', guess: 'blocked' }, { port: 8191, proto: 'tcp', guess: 'unknown' }, { port: 8096, proto: 'tcp', guess: 'http' }];
  assert.strictEqual(L.choosePort(ports).port, 8096);
  assert.strictEqual(L.choosePort(ports.slice(0, 4)).port, 8191);
  assert.strictEqual(L.choosePort(ports.slice(0, 3)), null);
});

test('discovery: reachability options', () => {
  assert.deepStrictEqual(L.reachOptions({ onProxyNetwork: true, published: [] }, 80).options, ['network']);
  const pub = { onProxyNetwork: false, published: [{ port: 8000, proto: 'tcp', hostPort: 8000, hostIp: '0.0.0.0' }] };
  assert.strictEqual(L.reachOptions(pub, 8000).default, 'hostport');
  assert.strictEqual(L.reachOptions(pub, 9000).default, 'attach');
  const loop = { onProxyNetwork: false, published: [{ port: 8000, proto: 'tcp', hostPort: 8000, hostIp: '127.0.0.1' }] };
  assert.strictEqual(L.reachOptions(loop, 8000).default, 'attach');
  assert.ok(L.reachOptions(loop, 8000).loopbackOnly);
});

test('explorer: a component is never green from configuration alone', () => {
  const c = (dims, extra = {}) => ({ id: 'x', applicable: true, dims: { detected: null, configured: null, running: null, reachable: null, authenticated: null, verified: null, ...dims }, ...extra });
  assert.strictEqual(L.componentStatus(c({})).key, 'unknown');
  assert.strictEqual(L.componentStatus(c({ configured: true })).key, 'configured');
  assert.strictEqual(L.componentStatus(c({ configured: true })).tone, 'neutral');
  assert.strictEqual(L.componentStatus(c({ detected: true })).key, 'detected');
  assert.strictEqual(L.componentStatus(c({ configured: true, running: true })).key, 'running');
  assert.notStrictEqual(L.componentStatus(c({ configured: true, running: true })).tone, 'ok');
  assert.strictEqual(L.componentStatus(c({ running: true, verified: true })).key, 'verified');
  assert.strictEqual(L.componentStatus(c({ running: true, verified: true })).tone, 'ok');
  assert.strictEqual(L.componentStatus(c({ configured: true, running: false })).key, 'failed');
  assert.strictEqual(L.componentStatus(c({ verified: true, authenticated: false })).key, 'failed');
  assert.strictEqual(L.componentStatus(c({ running: false }, { applicable: false })).key, 'off');
  assert.strictEqual(L.DIMENSIONS.length, 6);
});

test('explorer: the first failing component in path order blocks the rest', () => {
  const mk = (id, dims, applicable = true) => ({ id, applicable, dims });
  const order = ['a', 'b', 'c', 'd'];
  assert.strictEqual(L.firstBlocked([mk('a', { running: true }), mk('b', { configured: true }), mk('c', { running: true })], order), -1);
  assert.strictEqual(L.firstBlocked([mk('a', { running: true }), mk('b', { running: false }, false), mk('c', { running: false }), mk('d', { running: false })], order), 2);
});

test('backend: connection option from a saved target type', () => {
  assert.strictEqual(L.whereFromTargetType('docker'), 'docker');
  assert.strictEqual(L.whereFromTargetType('host'), 'this-computer');
  assert.strictEqual(L.whereFromTargetType('lan'), 'lan');
});

test('backend: pasted addresses are parsed; loopback is recognised', () => {
  assert.deepStrictEqual(L.parseBackendAddress('http://127.0.0.1:4119/'), { scheme: 'http', host: '127.0.0.1', port: 4119 });
  assert.deepStrictEqual(L.parseBackendAddress('4119'), { scheme: '', host: '', port: 4119 });
  assert.deepStrictEqual(L.parseBackendAddress('NAS.local'), { scheme: '', host: 'nas.local', port: 0 });
  assert.ok(L.isLoopbackHost('localhost') && L.isLoopbackHost('127.0.0.1') && !L.isLoopbackHost('10.20.30.11'));
});

// Candidates as the resolver returns them for HFS on this PC, typed as 10.20.30.11:80 under "another device".
const ENTERED = { type: 'lan', host: '10.20.30.11', port: 80, protocol: 'http', url: 'http://10.20.30.11:80', role: 'entered', rejected: false };
const GATEWAY = { type: 'host', host: 'host.docker.internal', port: 80, protocol: 'http', url: 'http://host.docker.internal:80', role: 'recommended', rejected: false };
const HFS = { recommended: GATEWAY, suggested: GATEWAY, entered: ENTERED, candidates: [ENTERED, GATEWAY],
  guidance: [{ id: 'own-lan-ip', severity: 'info', category: 'recommendation', action: 'use-recommended', condition: 'own-lan-ip|10.20.30.11|80', about: ENTERED.url },
    { id: 'subnet-overlap', severity: 'warn', category: 'connectivity', action: '', condition: 'subnet-overlap|10.20.30.11|unifi', about: ENTERED.url }] };

test('backend: the question and the three connection options', () => {
  assert.strictEqual(L.BACKEND_QUESTION, 'How should Traefik connect to this application?');
  assert.deepStrictEqual(L.WHERE, ['docker', 'this-computer', 'lan']);
});

test('backend: the address entered stays selected; the recommendation is offered next to it, never forced (HFS 10.20.30.11:80)', () => {
  const r = L.chooseBackend({}, HFS);
  assert.strictEqual(r.source, 'entered'); assert.ok(L.sameTarget(r.target, ENTERED)); assert.strictEqual(r.needsChoice, false);
  const list = L.backendCandidates(HFS);
  assert.deepStrictEqual(list.map((c) => c.label), ['Address you entered', 'Recommended alternative']);
  assert.ok(list[1].isRecommended && !list[0].isRecommended);
});

test('backend: an explicitly chosen non-recommended backend survives a new recommendation', () => {
  const later = { ...HFS, recommended: { ...GATEWAY, port: 81, url: 'http://host.docker.internal:81' } };
  const r = L.chooseBackend({ source: 'chosen', target: ENTERED }, later);
  assert.strictEqual(r.source, 'chosen'); assert.ok(L.sameTarget(r.target, ENTERED));
  const g = L.chooseBackend({ source: 'chosen', target: GATEWAY }, HFS);
  assert.ok(L.sameTarget(g.target, GATEWAY));
});

test('backend: exactly one usable candidate is selected automatically (localhost typed: only the gateway can work)', () => {
  const loop = { ...ENTERED, host: '127.0.0.1', url: 'http://127.0.0.1:80', rejected: true, rejectedReason: 'Traefik itself' };
  const r = L.chooseBackend({}, { recommended: GATEWAY, candidates: [loop, GATEWAY], guidance: [{ id: 'loopback', action: 'use-recommended' }] });
  assert.strictEqual(r.source, 'auto'); assert.ok(L.sameTarget(r.target, GATEWAY)); assert.strictEqual(r.needsChoice, false);
});

test('backend: several discovered paths and nothing typed: a choice is needed, and the message says what to do', () => {
  const a = { type: 'host', host: 'host.docker.internal', port: 8088, url: 'http://host.docker.internal:8088', role: 'recommended' };
  const b = { type: 'docker', host: 'isolated', port: 80, url: 'http://isolated:80', role: 'alternative' };
  const res = { recommended: a, ambiguous: true, guidance: [], candidates: [a, b] };
  const r = L.chooseBackend({}, res);
  assert.strictEqual(r.target, null); assert.ok(r.needsChoice);
  assert.strictEqual(L.backendValidation({ where: 'docker', target: null, backend: { resolution: res } }), 'Select the address Traefik should use to reach your application.');
});

test('backend: no candidates -> no "choose an option" error; a plain instruction instead', () => {
  const r = L.chooseBackend({}, { candidates: [], guidance: [] });
  assert.strictEqual(r.target, null); assert.strictEqual(r.needsChoice, false);
  assert.strictEqual(L.backendValidation({ where: 'lan', target: null, backend: { resolution: { candidates: [] } } }), 'Enter the address and port of the application.');
  assert.strictEqual(L.backendValidation({ where: 'docker', target: null, backend: null }), 'Choose the container and its port.');
  assert.strictEqual(L.backendValidation({ where: 'lan', target: ENTERED }), '');
});

test('backend: an existing service keeps its saved backend; a custom URL is used exactly, an invalid one selects nothing', () => {
  const saved = { type: 'lan', host: '10.20.30.11', port: 4119 };
  assert.ok(L.sameTarget(L.chooseBackend({ source: 'existing', target: saved }, HFS).target, saved));
  const ov = { type: 'lan', host: '10.20.0.5', port: 8080, url: 'http://10.20.0.5:8080', role: 'custom', rejected: false };
  const r = L.chooseBackend({ override: true }, { override: true, custom: ov, recommended: GATEWAY, candidates: [ov, GATEWAY], guidance: [] });
  assert.strictEqual(r.source, 'override'); assert.ok(L.sameTarget(r.target, ov));
  const bad = L.chooseBackend({ override: true }, { override: false, custom: null, recommended: GATEWAY, candidates: [GATEWAY], guidance: [] });
  assert.strictEqual(bad.target, null);
  assert.deepStrictEqual(L.backendCandidates({ candidates: [GATEWAY, ov], recommended: GATEWAY }).map((c) => c.role), ['custom', 'recommended']);
});

test('backend: complete backend URLs (Advanced/Expert): protocol, host, port; no loopback, no base path', () => {
  assert.deepStrictEqual(L.parseBackendUrl('http://10.20.30.8:8080'), { ok: true, scheme: 'http', host: '10.20.30.8', port: 8080, path: '', url: 'http://10.20.30.8:8080' });
  assert.strictEqual(L.parseBackendUrl('https://nas.home.arpa').port, 443);
  assert.ok(!L.parseBackendUrl('10.20.30.8:8080').ok);
  assert.match(L.parseBackendUrl('http://127.0.0.1:80').error, /Traefik itself/);
  assert.match(L.parseBackendUrl('http://10.20.30.8:8080/files').error, /Path prefix/);
  assert.match(L.backendValidation({ override: true, custom: 'http://localhost:1' }), /Traefik itself/);
});

test('backend: notices - dismissed stay hidden, restrictions always show, a followed recommendation hides', () => {
  const g = [{ id: 'loopback', severity: 'warn', condition: 'loopback|127.0.0.1|4119' }, { id: 'private', severity: 'error', condition: 'x' }];
  assert.strictEqual(L.visibleGuidance(g, { 'loopback|127.0.0.1|4119': true, x: true }).length, 1);
  assert.strictEqual(L.visibleGuidance([{ id: 'loopback', severity: 'warn', condition: 'loopback|127.0.0.1|4120' }], { 'loopback|127.0.0.1|4119': true }).length, 1);
  const shown = L.visibleGuidance(HFS.guidance, {}, { target: ENTERED, verification: null, recommended: GATEWAY });
  assert.deepStrictEqual(shown.map((x) => x.id), ['own-lan-ip', 'subnet-overlap']);
  const followed = L.visibleGuidance(HFS.guidance, {}, { target: GATEWAY, verification: null, recommended: GATEWAY });
  assert.deepStrictEqual(followed.map((x) => x.id), ['subnet-overlap']);
});

test('backend: connectivity warnings disappear after the selected backend passes a test, not after a failure', () => {
  const ok = { state: 'ok', result: 'verified', targetUrl: 'http://host.docker.internal:80', target: { protocol: 'http' } };
  assert.deepStrictEqual(L.visibleGuidance(HFS.guidance, {}, { target: GATEWAY, verification: ok, recommended: GATEWAY }).map((x) => x.id), []);
  const fail = { state: 'failed', result: 'timeout', targetUrl: 'http://10.20.30.11:80', target: { protocol: 'http' } };
  assert.ok(L.visibleGuidance(HFS.guidance, {}, { target: ENTERED, verification: fail, recommended: GATEWAY }).some((x) => x.id === 'subnet-overlap'));
});

test('backend: test headlines - success, could not connect (with the address), hostname rejected', () => {
  assert.strictEqual(L.backendHeadline({ state: 'ok', result: 'verified' }, GATEWAY), 'Traefik successfully connected to the selected application.');
  assert.strictEqual(L.backendHeadline({ state: 'failed', result: 'timeout' }, ENTERED), 'Traefik could not connect to 10.20.30.11:80. Test another address or explicitly save the route without verification.');
  assert.match(L.backendHeadline({ state: 'failed', result: 'host-rejected' }, ENTERED), /rejected the public hostname/);
  assert.match(L.backendHeadline({ state: 'auth', result: 'auth' }, ENTERED), /login/);
});

test('backend: status tones - green only for an application answer; a login is "auth"; untested is neutral', () => {
  assert.strictEqual(L.backendStatus(null).label, 'Not tested');
  assert.strictEqual(L.backendStatus({ state: 'ok', result: 'verified', label: 'Verified reachable' }).tone, 'ok');
  assert.strictEqual(L.backendStatus({ state: 'auth', result: 'auth', label: 'x' }).tone, 'auth');
  assert.strictEqual(L.backendStatus({ state: 'failed', result: 'host-rejected', label: 'Hostname rejected' }).tone, 'err');
  assert.strictEqual(L.backendStatus({ state: 'warning', result: 'unavailable', label: 'x' }).tone, 'warn');
});

test('identity: state vocabulary; verified and authentication required are distinct', () => {
  assert.strictEqual(L.identityState('verified').label, 'Verified');
  assert.strictEqual(L.identityState('auth-required').label, 'Authentication required');
  assert.strictEqual(L.identityState('auth-required').tone, 'auth');
  assert.strictEqual(L.identityState('awaiting-user').tone, 'warn');
  assert.strictEqual(L.identityState('nonsense').label, 'Not configured');
  for (const s of ['not-configured', 'configured', 'awaiting-user', 'reachable', 'auth-required', 'verified', 'failed', 'skipped']) assert.ok(L.IDENTITY_STATES[s]);
});

test('identity: Google redirect URI from the public URL and source slug (https only, no hard-coded domain)', () => {
  assert.strictEqual(L.googleRedirectUri('https://auth.example.com'), 'https://auth.example.com/source/oauth/callback/google/');
  assert.strictEqual(L.googleRedirectUri('https://Login.Example.org/', 'gws'), 'https://login.example.org/source/oauth/callback/gws/');
  assert.strictEqual(L.googleRedirectUri('http://auth.example.com'), '');
  assert.strictEqual(L.googleRedirectUri('https://auth.example.com/path'), '');
  assert.strictEqual(L.googleRedirectUri('https://auth.example.com', '../x'), '');
});

test('identity: Google client ID shape', () => {
  assert.ok(L.isGoogleClientId('123456789012-abcdefgh12345678.apps.googleusercontent.com'));
  assert.ok(!L.isGoogleClientId('GOCSPX-secret'));
  assert.ok(!L.isGoogleClientId('1234567-x.apps.googleusercontent.com.evil.com'));
});

test('identity: next step is the first failure, else the first step waiting for the user', () => {
  const steps = [{ id: 'install', state: 'reachable' }, { id: 'google', state: 'awaiting-user' }, { id: 'apps', state: 'failed' }];
  assert.strictEqual(L.identityNextStep(steps).id, 'apps');
  assert.strictEqual(L.identityNextStep(steps.slice(0, 2)).id, 'google');
  assert.strictEqual(L.identityNextStep([{ id: 'x', state: 'verified' }]), null);
});

test('credentials: status labels; an unreachable server is a warning, not a token failure', () => {
  assert.strictEqual(L.credentialStatus({ status: 'valid' }).tone, 'ok');
  assert.strictEqual(L.credentialStatus({ status: 'insufficient' }).tone, 'err');
  assert.strictEqual(L.credentialStatus({ status: 'expired' }).label, 'Expired');
  assert.strictEqual(L.credentialStatus({ status: 'unreachable' }).tone, 'warn');
  assert.strictEqual(L.credentialStatus(null).label, 'Not connected');
  assert.strictEqual(L.credentialStatus({ status: 'whatever' }).label, 'Not checked yet');
});

const wizData = (over = {}) => {
  const base = {
    provider: 'authentik',
    config: { provider: 'authentik', authMode: 'local', wizardStep: '', authentik: { publicUrl: 'https://auth.example.com', owner: {}, loginPage: {} } },
    install: { server: { state: 'running' } }, health: { Ready: true, Setup: 'done' }, credential: { ok: true },
    route: { exists: true, router: 'enabled' }, overview: { outpost: { authentikHost: 'https://auth.example.com/' } }, google: { source: null }, apps: [],
  };
  return JSON.parse(JSON.stringify({ ...base, ...over, config: { ...base.config, ...(over.config || {}), authentik: { ...base.config.authentik, ...((over.config || {}).authentik || {}) } } }));
};

test('wizard: the local path has no Google steps; the owner step is next after the address', () => {
  const w = L.identityWizard(wizData());
  assert.deepStrictEqual(w.steps.map((s) => s.id), ['mode', 'authentik', 'connect', 'address', 'owner', 'apps', 'done']);
  assert.strictEqual(w.current, 'owner');
  assert.ok(!w.steps.find((s) => s.id === 'apps').available, 'protecting waits for the owner');
});

test('wizard: the Google path adds Register with Google and the optional sign-in page', () => {
  const w = L.identityWizard(wizData({ config: { authMode: 'google' } }));
  assert.deepStrictEqual(w.steps.map((s) => s.id), ['mode', 'authentik', 'connect', 'address', 'google', 'signin', 'owner', 'apps', 'done']);
  assert.strictEqual(w.current, 'google');
  assert.ok(!w.steps.find((s) => s.id === 'owner').available);
  const w2 = L.identityWizard(wizData({ config: { authMode: 'google' }, google: { source: { Slug: 'google' } } }));
  assert.ok(w2.steps.find((s) => s.id === 'owner').available, 'the optional sign-in page does not block the owner step');
  assert.strictEqual(w2.current, 'signin');
});

test('wizard: steps complete only from observed state; earlier gaps lock later steps', () => {
  const w = L.identityWizard(wizData({ credential: { ok: false }, config: { authMode: 'google' } }));
  assert.strictEqual(w.current, 'connect');
  assert.ok(!w.steps.find((s) => s.id === 'address').available);
  assert.strictEqual(w.steps.find((s) => s.id === 'address').blockedBy, 'Connect the manager to authentik');
  const outpostWrong = L.identityWizard(wizData({ overview: { outpost: { authentikHost: '' } } }));
  assert.strictEqual(outpostWrong.current, 'address', 'the address step needs the outpost pointed at the public URL too');
});

test('wizard: resumes at the saved step if it is reachable, else at the first open step', () => {
  assert.strictEqual(L.identityWizard(wizData({ config: { wizardStep: 'address' } })).current, 'address');
  assert.strictEqual(L.identityWizard(wizData({ config: { wizardStep: 'apps' } })).current, 'owner', 'a locked saved step is not reopened');
  const done = wizData({ config: { authentik: { owner: { verifiedAt: '2026-10-25T10:00:00' } } }, apps: [{ protected: true, challenge: { State: 'auth' } }] });
  assert.strictEqual(L.identityWizard(done).current, 'done');
});

test('wizard: protection step and summary complete from verified ForwardAuth, skips and counts', () => {
  const owner = { config: { authentik: { owner: { verifiedAt: '2026-10-25T10:00:00' } } } };
  const svc = (n) => ({ name: n, isIdentity: false });
  const services = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'].map(svc).concat([{ name: 'authentik', isIdentity: true }]);
  const app = (n, ch, fa) => ({ service: n, protected: true, authentik: true, enabled: true, challenge: ch === undefined ? { State: 'auth' } : ch, forwardAuth: fa || { configured: true, loaded: true } });
  const all = wizData({ ...owner, services, apps: services.filter((s) => !s.isIdentity).map((s) => app(s.name)) });
  const w = L.identityWizard(all);
  const st = (x, id) => x.steps.find((s) => s.id === id);
  assert.ok(st(w, 'apps').done, 'all eight verified: step 8 complete');
  assert.strictEqual(st(w, 'apps').badge, '8/8 protected');
  assert.ok(st(w, 'done').done && w.complete, 'step 9 complete from verified state');
  assert.strictEqual(w.current, 'done');
  // Not verified yet (no probe), or a failing route: never complete.
  const unchecked = L.identityWizard({ ...all, apps: all.apps.map((x) => ({ ...x, challenge: null })) });
  assert.ok(!st(unchecked, 'apps').done && !unchecked.complete && unchecked.protection.state === 'checking');
  const failing = L.identityWizard({ ...all, apps: all.apps.map((x, i) => (i === 2 ? { ...x, challenge: { State: 'open' } } : x)) });
  assert.ok(!st(failing, 'apps').done && !failing.complete && failing.protection.failing.join() === 'c');
  const noMiddleware = L.identityWizard({ ...all, apps: all.apps.map((x, i) => (i === 0 ? { ...x, forwardAuth: { configured: false, loaded: false } } : x)) });
  assert.strictEqual(noMiddleware.protection.state, 'attention', 'a stored flag without the middleware in the route is not protection');
  // Some protected: complete, with an honest count.
  const some = L.identityWizard({ ...all, apps: all.apps.slice(0, 3) });
  assert.ok(st(some, 'apps').done && some.complete);
  assert.strictEqual(st(some, 'apps').badge, '3/8 protected');
  assert.strictEqual(some.protection.unprotected, 5);
  // Nothing protected: open (blocks the summary) until deliberately skipped; a skip is not shown as done.
  const none = L.identityWizard(wizData({ ...owner, services }));
  assert.ok(!st(none, 'apps').done && !st(none, 'apps').skipped && !none.complete && none.current === 'apps');
  const skipped = L.identityWizard(wizData({ ...owner, services, config: { ...owner.config, protectSkippedAt: '2026-10-26T09:00:00' } }));
  assert.ok(st(skipped, 'apps').skipped && !st(skipped, 'apps').done, 'skipped, not verified');
  assert.strictEqual(st(skipped, 'apps').badge, 'skipped');
  assert.ok(skipped.complete, 'a deliberate skip of the optional step does not block completion');
  // Revisiting a step changes nothing about completion.
  const revisit = L.identityWizard({ ...all, config: { ...all.config, wizardStep: 'apps' } });
  assert.strictEqual(revisit.current, 'apps');
  assert.ok(st(revisit, 'apps').done && revisit.complete);
});

test('wizard: adding Google later only adds steps; the owner then also has to sign in with Google', () => {
  const local = wizData({ config: { authentik: { owner: { verifiedAt: '2026-10-25T10:00:00' } } } });
  const g = L.identityWizard({ ...local, config: { ...local.config, authMode: 'google' } });
  assert.ok(!g.steps.find((s) => s.id === 'owner').done, 'a local verification does not count as a Google sign-in');
  const gv = L.identityWizard({ ...local, config: { ...local.config, authMode: 'google', authentik: { ...local.config.authentik, owner: { verifiedAt: 'x', subject: '1098' } } } });
  assert.ok(gv.steps.find((s) => s.id === 'owner').done);
  assert.strictEqual(g.current, 'google');
  const nb = L.wizardNeighbours(g, 'google');
  assert.strictEqual(nb.prev.id, 'address'); assert.strictEqual(nb.next.id, 'signin');
});

test('routing: browser endpoints versus local, LAN and Docker-only addresses (same rules as the server)', () => {
  assert.strictEqual(L.endpointKind('http://127.0.0.1:9000/application/o/authorize/'), 'loopback');
  assert.strictEqual(L.endpointKind('http://localhost:9000'), 'loopback');
  assert.strictEqual(L.endpointKind('http://192.168.1.20:9000'), 'private');
  assert.strictEqual(L.endpointKind('http://172.25.0.11:9000'), 'private');
  assert.strictEqual(L.endpointKind('http://authentik-server:9000'), 'internal-name');
  assert.strictEqual(L.endpointKind('http://host.docker.internal:4119'), 'internal-name');
  assert.strictEqual(L.endpointKind('https://203.0.113.7/'), 'public-ip');
  assert.strictEqual(L.endpointKind('https://auth.example.com/'), 'public');
  assert.strictEqual(L.endpointKind('not a url'), 'invalid');
});

test('routing: stage states never call configuration "verified"; every stage has five-part help', () => {
  assert.strictEqual(L.routingState('verified').label, 'Verified');
  assert.strictEqual(L.routingState('configured').label, 'Configured, not tested');
  assert.strictEqual(L.routingState('unknown-state').label, 'Configured, not tested');
  assert.strictEqual(L.routingEvidence('configuration'), 'Configuration only, not tested');
  assert.strictEqual(L.endpointAudience('browser').label, 'Browser endpoint');
  assert.strictEqual(L.endpointAudience('internal').label, 'Internal endpoint');
  const ids = ['public-url', 'dns', 'access', 'tunnel', 'router', 'middlewares', 'forwardauth', 'authentik', 'redirect', 'signin', 'callback', 'backend', 'networks'];
  for (const id of ids) {
    const t = L.routingHelp(id);
    assert.ok(t, `help for ${id}`);
    for (const k of ['what', 'why', 'dtc', 'you', 'fails']) assert.ok(t[k] && t[k].length > 20, `${id}.${k}`);
  }
  assert.ok(/127\.0\.0\.1:9000/.test(L.routingHelp('redirect').fails));
  assert.strictEqual(L.journeyPath('browser').label, 'Browser');
  assert.strictEqual(L.journeyPath('server').label, 'Server to server');
});

test('installed apps: lifecycle groups, termination and health wording', () => {
  const lc = { services: [
    { service: 'rocketchat', lifecycle: 'long-running', state: 'running', exitCode: null, health: 'healthy' },
    { service: 'nats', lifecycle: 'long-running', state: 'running', exitCode: null, health: 'none' },
    { service: 'mongodb-init', lifecycle: 'run-once', state: 'exited', exitCode: 0, expectedToExit: true, health: 'none' },
    { service: 'tool', lifecycle: 'unknown', state: 'exited', exitCode: 0, expectedToExit: null, health: 'none' },
  ] };
  assert.deepStrictEqual(L.serviceGroups(lc).map((g) => `${g.id}:${g.items.length}`), ['long-running:2', 'run-once:1', 'unknown:1']);
  assert.deepStrictEqual(L.serviceGroups({ services: [lc.services[0]] }).map((g) => g.id), ['long-running']);
  assert.strictEqual(L.terminationText(lc.services[0]), 'Running');
  assert.strictEqual(L.terminationText(lc.services[2]), 'Exit code 0 (expected)');
  assert.strictEqual(L.terminationText(lc.services[3]), 'Exit code 0 (not known whether expected)');
  assert.strictEqual(L.terminationText({ state: 'exited', exitCode: 137, expectedToExit: false }), 'Exit code 137 (not expected)');
  assert.strictEqual(L.healthText(lc.services[1]), 'No health check');
  assert.strictEqual(L.healthText(lc.services[0]), 'Health check: healthy');
  assert.strictEqual(L.deploymentState('running').tone, 'ok');
  assert.strictEqual(L.deploymentState('failed').tone, 'err');
  assert.strictEqual(L.deploymentState('prepared').label, 'Prepared, not started');
  assert.strictEqual(L.deploymentState('nope').tone, 'neutral');
  assert.strictEqual(L.statusTone({ tone: 'warn' }), 'warn');
  assert.strictEqual(L.statusTone({ tone: '<script>' }), 'neutral');
  assert.strictEqual(L.roleSource('inferred'), 'inferred from its restart policy');
});

test('installed apps: images, catalog install state and instance titles', () => {
  const d = 'a'.repeat(64);
  assert.strictEqual(L.shortImage(`registry.rocket.chat/rocketchat/rocket.chat:8.9.0@sha256:${d}`), 'registry.rocket.chat/rocketchat/rocket.chat:8.9.0 @ sha256:aaaaaaaaaaaa…');
  assert.strictEqual(L.shortImage('nats:2.11-alpine'), 'nats:2.11-alpine');
  assert.deepStrictEqual(L.catalogInstallState({ instances: [] }), { installed: false, text: '' });
  assert.strictEqual(L.catalogInstallState({ instances: [{ project: 'a' }] }).text, 'Installed');
  assert.strictEqual(L.catalogInstallState({ instances: [{ project: 'a' }, { project: 'b' }] }).text, 'Installed: 2 instances');
  assert.strictEqual(L.instanceTitle({ name: 'Rocket.Chat', label: 'Testing' }), 'Rocket.Chat (Testing)');
  assert.strictEqual(L.instanceTitle({ name: 'Rocket.Chat', label: '' }), 'Rocket.Chat');
});

test('new app: step completion from the draft, acknowledgements, access and sign-in; untested stages never count as passed', () => {
  const findings = [{ id: 'socket:web', severity: 'high' }, { id: 'registry:web', severity: 'review' }, { id: 'unverified', severity: 'info' }, { id: 'x', severity: 'block' }];
  assert.deepStrictEqual(L.provisionAckIds(findings), ['socket:web', 'registry:web']);
  const draft = { deployable: true, findings };
  const S = (w, id) => w.steps.find((x) => x.id === id);
  let w = L.provisionWizard({});
  assert.strictEqual(w.current, 'container');
  assert.deepStrictEqual(w.steps.map((x) => x.id), ['container', 'stack', 'storage', 'proxy', 'auth', 'publish', 'review', 'verify'], 'one wizard, eight stages');
  assert.ok(!S(w, 'proxy').available && !S(w, 'stack').available, 'routing and the stack view are locked without a draft');
  w = L.provisionWizard({ draft, acknowledged: ['socket:web'] });
  assert.ok(!S(w, 'container').done); assert.deepStrictEqual(w.pendingAcks, ['registry:web']); assert.match(S(w, 'container').missing, /1 item/);
  assert.ok(S(w, 'stack').available && !S(w, 'stack').done && !S(w, 'proxy').available, 'the stack and storage can be inspected before the source is complete; routing cannot');
  w = L.provisionWizard({ draft: { deployable: false, findings: [] } });
  assert.ok(!S(w, 'container').done, 'an undeployable draft never completes step 1');
  const acked = { draft, acknowledged: ['socket:web', 'registry:web'] };
  w = L.provisionWizard({ ...acked, access: 'local', auth: 'none' });
  assert.deepStrictEqual(w.steps.map((x) => x.done), [true, true, true, true, true, true, false, false]); assert.strictEqual(w.current, 'review');
  w = L.provisionWizard({ ...acked, access: 'public', hostname: 'not a host', auth: 'authentik' });
  assert.ok(!S(w, 'proxy').done); assert.match(S(w, 'proxy').missing, /host name/);
  w = L.provisionWizard({ ...acked, access: 'public', hostname: 'notes.example.com', auth: 'none' });
  assert.ok(S(w, 'proxy').done && !S(w, 'auth').done && !S(w, 'publish').available, "a public address never completes with 'no sign-in'");
  const verified = { ok: true, journal: { verification: [{ stage: 'backend', status: 'passed' }, { stage: 'router', status: 'passed' }] } };
  w = L.provisionWizard({ ...acked, access: 'public', hostname: 'notes.example.com', auth: 'authentik', result: verified });
  assert.ok(w.steps.every((x) => x.done));
  w = L.provisionWizard({ ...acked, access: 'public', hostname: 'notes.example.com', auth: 'authentik', result: { ok: true, journal: { verification: [{ stage: 'backend', status: 'passed' }, { stage: 'authorized-access', status: 'not-tested' }] } } });
  assert.ok(S(w, 'review').done && !S(w, 'verify').done && w.current === 'verify', 'a deployment with untested checks is not "verified"');
  w = L.provisionWizard({ ...acked, access: 'local', auth: 'authentik' });
  assert.ok(!S(w, 'auth').done, 'authentik needs a route');
  const pr = L.provisionProgress({ ok: true, journal: { stages: [{ stage: 'install', status: 'passed' }, { stage: 'backend', status: 'passed' }, { stage: 'route', status: 'passed' }, { stage: 'authentication', status: 'failed' }],
    verification: [{ stage: 'containers', status: 'passed' }, { stage: 'dependencies', status: 'passed' }, { stage: 'backend', status: 'passed' }] } }, { access: 'lan', auth: 'authentik' });
  const ps = Object.fromEntries(pr.items.map((x) => [x.id, x.state]));
  assert.deepStrictEqual(ps, { planned: 'done', installing: 'done', running: 'done', healthy: 'done', routed: 'done', authenticated: 'failed', published: 'skipped', verified: 'failed' });
  assert.ok(pr.failed);
  const run = L.provisionProgress({ ok: true, journal: { stages: [{ stage: 'install', status: 'passed' }], verification: [{ stage: 'containers', status: 'passed' }] } }, { access: 'local', auth: 'none' });
  assert.strictEqual(run.items.find((x) => x.id === 'healthy').state, 'pending', 'a running container is not healthy until its checks pass');
  assert.strictEqual(L.provisionComposeFile('database'), 'compose.database.yaml'); assert.strictEqual(L.provisionComposeFile('app'), 'compose.yaml'); assert.strictEqual(L.provisionComposeFile('init'), 'compose.setup.yaml');
  const v = L.provisionVerdict([{ status: 'passed' }, { status: 'not-tested' }, { status: 'not-applicable' }]);
  assert.deepStrictEqual(v.counts, { passed: 1, failed: 0, notTested: 1, notApplicable: 1 }); assert.strictEqual(v.state, 'partial');
  assert.strictEqual(L.provisionVerdict([{ status: 'passed' }, { status: 'failed' }]).state, 'attention');
  assert.strictEqual(L.provisionVerdict([{ status: 'passed' }, { status: 'not-applicable' }]).state, 'verified');
  assert.strictEqual(L.suggestProvisionHostname('Uptime Kuma', ['example.com']), 'uptime-kuma.example.com');
  assert.strictEqual(L.suggestProvisionHostname('x', []), '');
});

test('launcher: default deployment, start notices and autostart text', () => {
  assert.ok(L.samePath('C:\\Users\\me\\proxy\\', 'c:\\users\\ME\\proxy'));
  assert.ok(!L.samePath('C:\\a', 'C:\\ab') && !L.samePath('', ''));
  const l = { available: true, startMode: 'default', notice: '', defaultDeployment: { path: 'C:\\p\\traefik-proxy', usable: true } };
  const proj = (path, kind = 'manager', usable = true) => ({ summary: { path, kind, usable } });
  assert.strictEqual(L.launcherDefaultAction(l, proj('c:\\p\\traefik-proxy\\')), 'is-default');
  assert.strictEqual(L.launcherDefaultAction(l, proj('C:\\p\\other')), 'make-default');
  assert.strictEqual(L.launcherDefaultAction(l, proj('C:\\p\\draft', 'draft', true)), 'none', 'only installed deployments can be the default');
  assert.strictEqual(L.launcherDefaultAction({ available: false }, proj('C:\\p\\other')), 'none', 'not started by the launcher');
  assert.strictEqual(L.launcherNotice(l), null);
  const rec = L.launcherNotice({ ...l, startMode: 'recovery', notice: 'Recovery mode: no deployment was opened.' });
  assert.strictEqual(rec.title, 'Recovery mode');
  assert.strictEqual(rec.text, 'No deployment was opened.', 'the title is not repeated in the text');
  assert.strictEqual(L.launcherNotice({ ...l, notice: 'gone', defaultDeployment: { path: 'C:\\gone', usable: false } }).tone, 'warn');
  assert.strictEqual(L.launcherNotice({ ...l, notice: 'Port 8190 is in use' }).tone, 'info');
  assert.strictEqual(L.autostartText(null).text, 'Off');
  assert.strictEqual(L.autostartText({ enabled: true, allowedByWindows: false, pointsHere: true }).tone, 'warn');
  assert.strictEqual(L.autostartText({ enabled: true, allowedByWindows: true, pointsHere: false }).tone, 'warn');
  assert.strictEqual(L.autostartText({ enabled: true, allowedByWindows: true, pointsHere: true, windowless: true }).tone, 'ok');
});

test('app catalog: access, sign-in fit, host compatibility, findings and backups', () => {
  assert.strictEqual(L.catalogAccessText({ access: { localUrl: 'http://127.0.0.1:3001/', hostnames: [] } }).text, 'This PC only');
  assert.strictEqual(L.catalogAccessText({ prepared: true, access: {} }).text, 'Prepared, not started');
  assert.strictEqual(L.catalogAccessText({ access: { hostnames: ['a.example.com'], public: true, protected: false } }).tone, 'warn', 'public without sign-in is flagged');
  assert.match(L.catalogAccessText({ access: { hostnames: ['a.example.com'], public: true, protected: true } }).text, /sign-in required/);
  assert.match(L.catalogAccessText({ access: { hostnames: ['a.lan'], public: false } }).text, /^Routed: a\.lan/);
  assert.strictEqual(L.authFitText({ forwardAuth: 'caution' }).tone, 'warn');
  assert.strictEqual(L.authFitText(null).text, 'Sign-in: not assessed');
  assert.strictEqual(L.compatSummary([{ label: 'CPU architecture', state: 'ok', message: 'ok' }]).tone, 'ok');
  assert.strictEqual(L.compatSummary([{ label: 'CPU architecture', state: 'ok' }, { label: 'GPU', state: 'warning', message: 'x' }]).text, 'Limited: GPU');
  assert.strictEqual(L.compatSummary([{ label: 'CPU architecture', state: 'failed', message: 'arm only' }, { label: 'GPU', state: 'warning' }]).tone, 'err');
  assert.deepStrictEqual(L.sortFindings([{ level: 'ok' }, { level: 'error' }, { level: 'warning' }]).map((f) => f.level), ['error', 'warning', 'ok']);
  assert.strictEqual(L.findingTone('error'), 'err');
  assert.strictEqual(L.backupTitle({ id: '20261116-201500', reason: 'before-update', volumes: [{ sizeMB: 1.5 }, { sizeMB: 2 }] }), '2026-11-16 20:15 · Before an update · 2 volumes (3.5 MB)');
});

test('catalog: one state per card (managed, detected, unsupported, manual setup, available) and the state filter', () => {
  const ok = { installable: true, platform: { support: 'supported', installable: true }, compatibility: [{ label: 'CPU architecture', state: 'ok' }] };
  assert.strictEqual(L.catalogStatus(ok).key, 'available');
  assert.strictEqual(L.catalogStatus({ ...ok, instances: [{ project: 'a' }], detected: [{ project: 'b' }] }).key, 'managed', 'a managed instance wins');
  const det = L.catalogStatus({ ...ok, detected: [{ project: 'docker-compose' }] });
  assert.strictEqual(det.key, 'detected'); assert.ok(det.installed, 'detected counts as already installed');
  assert.strictEqual(L.catalogStatus({ ...ok, compatibility: [{ label: 'CPU architecture', state: 'failed' }] }).key, 'unsupported');
  assert.strictEqual(L.catalogStatus({ installable: false, installNote: 'x', platform: { support: 'supported', installable: false } }).key, 'manual');
  assert.strictEqual(L.catalogStatus({ installable: true, platform: { support: 'unsupported', installable: false } }).key, 'unsupported');
  assert.ok(L.catalogStatus({ ...ok, manualSetup: ['Claim the server'] }).manualSteps);
  assert.ok(L.catalogStatusMatches({ ...ok, detected: [{ project: 'x' }] }, 'installed'));
  assert.ok(!L.catalogStatusMatches(ok, 'installed'));
  assert.ok(L.catalogStatusMatches({ ...ok, manualSetup: ['x'] }, 'manual'), 'installable apps with setup steps appear under manual setup');
  assert.ok(L.catalogStatusMatches(ok, ''));
  assert.strictEqual(L.verificationText({ static: 'passed', live: 'passed', date: '2026-11-17' }).text, 'Live-tested 2026-11-17');
  assert.strictEqual(L.verificationText({ static: 'passed', live: 'not-run' }).tone, 'warn');
  assert.match(L.verificationText({ static: 'passed', live: 'not-run' }).text, /not live-tested/);
  assert.strictEqual(L.verificationText(null).text, 'Verification: not recorded');
});

test('health: application filters and counts follow the server buckets; stopped is never a problem', () => {
  const apps = [
    { id: 'a', bucket: 'running', status: { key: 'running-healthy' } }, { id: 'b', bucket: 'stopped', status: { key: 'stopped', tone: 'neutral' } },
    { id: 'c', bucket: 'stopped', status: { key: 'not-started' } }, { id: 'd', bucket: 'problem', status: { key: 'failed' } },
    { id: 'e', bucket: 'external', status: { key: 'external-available' } }, { id: 'f', bucket: 'notChecked', status: { key: 'unknown' } },
  ];
  assert.deepStrictEqual(L.appFilterCounts(apps), { all: 6, running: 1, stopped: 2, starting: 0, problem: 1, external: 1, notChecked: 1 });
  assert.deepStrictEqual(L.filterApps(apps, 'stopped').map((a) => a.id), ['b', 'c']);
  assert.strictEqual(L.filterApps(apps, 'all').length, 6);
  assert.strictEqual(L.filterApps(null, 'running').length, 0);
  assert.deepStrictEqual(L.APP_FILTERS.map(([k]) => k), ['all', 'running', 'stopped', 'starting', 'problem', 'external', 'notChecked']);
});

test('health: lifecycle controls only for DTC-managed applications; external ones are read-only with a reason', () => {
  const managed = (key) => ({ kind: 'dtc-managed', management: { canControl: true }, status: { key }, routes: [{ enabled: true }], localUrl: 'http://127.0.0.1:1/' });
  assert.deepStrictEqual(['start', 'stop', 'restart'].map((k) => L.appControls(managed('stopped'))[k]), [true, false, false]);
  assert.deepStrictEqual(['start', 'stop', 'restart'].map((k) => L.appControls(managed('running-healthy'))[k]), [false, true, true]);
  assert.ok(L.appControls(managed('unreachable')).stop, 'a running app that Traefik cannot reach can still be stopped');
  assert.ok(L.appControls(managed('stopped')).health && L.appControls(managed('stopped')).logs && L.appControls(managed('stopped')).open);
  const ext = L.appControls({ kind: 'docker-external', management: { canControl: false, note: 'Managed in Portainer.' }, status: { key: 'stopped' }, routes: [] });
  assert.ok(!ext.start && !ext.stop && !ext.restart && !ext.logs && !ext.health);
  assert.strictEqual(ext.readOnlyReason, 'Managed in Portainer.');
  const spoof = L.appControls({ kind: 'windows-host', management: { canControl: true }, status: { key: 'external-unavailable' } });
  assert.ok(!spoof.start && !spoof.stop, 'only the dtc-managed kind gets controls');
});

test('health: the deployment headline comes from the core only; path availability tones', () => {
  assert.deepStrictEqual(L.coreHeadline({ state: 'ok', tone: 'ok', label: 'Healthy' }), { tone: 'ok', label: 'Healthy' });
  assert.deepStrictEqual(L.coreHeadline(null), { tone: 'neutral', label: 'Not checked' });
  assert.strictEqual(L.pathAvailabilityText({ availability: { state: 'unavailable-stopped', text: 'x' } }).tone, 'neutral');
  assert.strictEqual(L.pathAvailabilityText({ availability: { state: 'failed-path', text: 'x' } }).tone, 'err');
  assert.strictEqual(L.pathAvailabilityText({ availability: { state: 'available', text: 'x' } }).tone, 'ok');
  assert.strictEqual(L.pathAvailabilityText({}), null);
});

test('explorer: an application hop with only stopped (not checked) applications is not a problem', () => {
  const app = { id: 'app', applicable: true, dims: { detected: true, configured: true, running: null, reachable: null, authenticated: null, verified: null } };
  assert.notStrictEqual(L.componentStatus(app).key, 'failed');
  assert.strictEqual(L.componentStatus({ ...app, dims: { ...app.dims, running: false } }).key, 'failed', 'a crashed application still shows');
});

test('hostname input: subdomain + primary domain, pasted full hostnames, no doubled suffix, invalid labels', () => {
  assert.deepStrictEqual(L.resolveHostnameInput('recipes', 'example.com'), { ok: true, hostname: 'recipes.example.com', subdomain: 'recipes', error: '' });
  assert.strictEqual(L.resolveHostnameInput(' Recipes.Example.com ', 'example.com').subdomain, 'recipes');
  assert.strictEqual(L.resolveHostnameInput('https://app.example.com/x', 'example.com').hostname, 'app.example.com');
  assert.strictEqual(L.resolveHostnameInput('app.example.com.example.com', 'example.com').hostname, 'app.example.com');
  assert.ok(!L.resolveHostnameInput('app.other.net', 'example.com').ok, 'another domain needs Advanced');
  assert.strictEqual(L.resolveHostnameInput('app.other.net', 'example.com', true).hostname, 'app.other.net');
  for (const bad of ['-app', 'app-', 'a_b', 'example.com', '', 'a'.repeat(64)]) assert.ok(!L.resolveHostnameInput(bad, 'example.com').ok, bad);
  assert.match(L.resolveHostnameInput('app', '').error, /primary domain/);
  assert.strictEqual(L.suggestSubdomain('Recipe Workshop'), 'recipe-workshop');
  assert.strictEqual(L.diagnosticTone({ severity: 'warning' }), 'warn');
  assert.strictEqual(L.diagnosticTone({ severity: 'info' }), 'neutral');
});

// Consolidated navigation: every page that existed before is still reachable, from a sidebar entry or a hub tab.
const ROUTABLE_PAGES = ['add', 'agent', 'applications', 'apps', 'backups', 'bundles', 'catalog', 'cloudflare', 'dashboard', 'diagnostics', 'discover',
  'explorer', 'help', 'identity', 'install', 'overview', 'projects', 'provision', 'publish', 'repositories', 'routing', 'services', 'settings', 'setup'];
test('navigation: sidebar groups in order, 11 entries, nothing duplicated', () => {
  assert.deepStrictEqual(L.NAV_GROUPS.map((g) => g.label), ['Manage', 'Infrastructure', 'Maintenance', 'Resources']);
  const ids = L.NAV_GROUPS.flatMap((g) => g.items.map(([id]) => id));
  assert.deepStrictEqual(ids, ['overview', 'applications', 'services', 'identity', 'cloudflare', 'dashboard', 'backups', 'diagnostics', 'settings', 'agent', 'help']);
  assert.strictEqual(new Set(ids).size, ids.length);
  assert.strictEqual(L.NAV_GROUPS[0].items[2][1], 'Published Services');
});
test('navigation: every existing page belongs to a sidebar entry (no functionality lost)', () => {
  const entries = new Set([...L.NAV_GROUPS.flatMap((g) => g.items.map(([id]) => id)), 'projects']);
  for (const p of ROUTABLE_PAGES) assert.ok(entries.has(L.navHubFor(p)), `${p} -> ${L.navHubFor(p)}`);
});
test('navigation: hubs and tabs (Explorer is part of the one Overview page; New app, Catalog, Installed apps under Applications)', () => {
  assert.strictEqual(L.navHubFor('explorer'), 'overview');
  for (const p of ['apps', 'add', 'catalog', 'provision', 'install', 'publish', 'discover', 'repositories', 'bundles']) assert.strictEqual(L.navHubFor(p), 'applications', p);
  assert.strictEqual(L.navHubFor('routing'), 'services');
  assert.strictEqual(L.navHubFor('setup'), 'settings');
  assert.strictEqual(L.navTabFor('install'), 'add');
  assert.strictEqual(L.navTabFor('apps'), 'applications');
  assert.strictEqual(L.navTabFor('provision'), 'add');
  assert.strictEqual(L.navTabFor('publish'), 'add');
  assert.strictEqual(L.navTabFor('services'), '');
  assert.deepStrictEqual(L.navTabs('explorer'), []);
  assert.deepStrictEqual(L.navTabs('overview'), []);
  assert.deepStrictEqual(L.navTabs('apps').map((x) => x.page), ['applications', 'add']);
  assert.strictEqual(L.navTabs('repositories').find((x) => x.current).page, 'add');
  assert.deepStrictEqual(L.navTabs('identity'), []);
  assert.deepStrictEqual(L.navTabs('unknown-page'), []);
});

test('levels: Beginner, Intermediate, Advanced, Expert', () => {
  assert.deepStrictEqual(L.LEVELS.map((l) => L.LEVEL_TITLES[l]), ['Beginner', 'Intermediate', 'Advanced', 'Expert']);
});

// --- Overview (Milestone 2) ---------------------------------------------------------------------------------------
const core = (over = {}, mode = 'tunnel') => {
  const base = { manager: ['manager', 'running'], docker: ['foundation', 'ok'], traefik: ['foundation', 'ok'], 'socket-proxy': ['supporting', 'ok'], cloudflared: ['foundation', mode === 'tunnel' ? 'ok' : 'disabled'] };
  const comps = Object.entries(base).map(([id, [group, state]]) => ({ id, group, label: id, detail: `${id} detail`, required: !(id === 'cloudflared' && mode !== 'tunnel'), ...{ state, tone: { ok: 'ok', running: 'live', failed: 'err', warning: 'warn', disabled: 'neutral', unknown: 'neutral' }[state] }, ...(over[id] || {}) }));
  return { core: { state: 'ok', tone: 'ok', label: 'Healthy', components: comps }, subsystems: [], applications: [], counts: { total: 0 } };
};
const tone = (s) => ({ ok: 'ok', failed: 'err', warning: 'warn', disabled: 'neutral', unknown: 'neutral' }[s]);
test('overview: three foundation cards in order; the socket proxy is supporting, not a fourth foundation', () => {
  const cards = L.foundationCards(core(), { mode: 'tunnel', tunnel: { name: 't1', status: 'healthy', connections: 4 } }, null);
  assert.deepStrictEqual(cards.map((c) => c.id), ['docker', 'traefik', 'cloudflared']);
  assert.deepStrictEqual(cards[0].supporting.map((s) => s.id), ['socket-proxy']);
  assert.ok(cards.every((c) => c.tone === 'ok'));
  assert.match(cards[2].lines.map((l) => l.join(' ')).join(' '), /t1: healthy.*4/);
});
test('overview: Docker engine answering is distinct from the infrastructure container count', () => {
  const h = core({ traefik: { state: 'failed', tone: tone('failed') } });
  const d = L.foundationCards(h, { mode: 'tunnel' }, null)[0];
  assert.strictEqual(d.label, 'Engine answering');
  assert.strictEqual(d.tone, 'ok');
  assert.strictEqual(d.lines[1][1], '2 of 3 running');
  const down = L.foundationCards(core({ docker: { state: 'failed', tone: 'err', detail: 'not reachable' } }), { mode: 'tunnel' }, null)[0];
  assert.strictEqual(down.tone, 'err');
  assert.strictEqual(down.label, 'Engine not reachable');
  assert.match(down.lines[1][1], /Not checked/);
});
test('overview: a stopped socket proxy marks the Docker card as a problem', () => {
  assert.strictEqual(L.foundationCards(core({ 'socket-proxy': { state: 'failed', tone: 'err' } }), { mode: 'tunnel' }, null)[0].tone, 'err');
});
test('overview: local only shows cloudflared neutral (Local only), counts 2 containers, no attention item', () => {
  const h = core({}, 'local');
  const cards = L.foundationCards(h, { mode: 'local' }, null);
  assert.strictEqual(cards[2].tone, 'neutral');
  assert.strictEqual(cards[2].label, 'Local only');
  assert.ok(cards[2].notConfigured);
  assert.strictEqual(cards[0].lines[1][1], '2 of 2 running');
  assert.deepStrictEqual(L.attentionItems(h, { mode: 'local', installed: true, services: { total: 1 } }, { verified: true }), []);
});
test('overview: Traefik card separates loaded routes from errors and from a configured (not verified) public dashboard', () => {
  const infra = { mode: 'tunnel', components: [], flows: [{ enabled: true, router: { status: 'enabled' } }, { enabled: true, router: { status: 'disabled' } }, { enabled: true, router: null }, { enabled: false }] };
  const tr = L.foundationCards(core(), { mode: 'tunnel', dashboard: { enabled: true, publicUrl: 'https://tr.example.com/dashboard/' } }, infra)[1];
  assert.strictEqual(tr.lines[1][1], '1 of 3 loaded · 1 with errors · 1 not loaded');
  assert.match(tr.lines[2][1], /public: configured, not verified \(tr\.example\.com\/dashboard\/\)/);
  assert.match(tr.lines[2][1], /On this PC: not checked/);
});
test('overview: figures count published services and application availability (stopped on purpose is not a problem)', () => {
  const f = L.overviewFigures({ counts: { total: 9, running: 3, stopped: 5, problem: 1 } }, { mode: 'tunnel', domains: [{ name: 'example.com' }], services: { total: 4, enabled: 3, published: 2 } });
  assert.strictEqual(f.domains.value, 'example.com');
  assert.strictEqual(f.services.value, '2 published');
  assert.strictEqual(f.apps.sub, '5 stopped on purpose · 1 need attention');
  assert.strictEqual(f.apps.tone, 'err');
});
test('attention: each problem once, errors first; stopped applications never listed; failing ones link to the application', () => {
  const h = core({ cloudflared: { state: 'failed', tone: 'err', label: 'Cloudflare Tunnel (cloudflared)', detail: 'no connection' } });
  h.applications = [
    { id: 'arcane', name: 'Arcane', bucket: 'stopped', status: { key: 'stopped', label: 'Stopped' } },
    { id: 'jelly', name: 'Jellyfin', bucket: 'problem', status: { key: 'failed', label: 'Failed', reason: 'Out of memory.' } },
    { id: 'kuma', name: 'Uptime Kuma', bucket: 'problem', status: { key: 'stopped', label: 'Stopped', alert: true, reason: 'Marked Always running.' } },
  ];
  const items = L.attentionItems(h, { mode: 'tunnel', installed: true, services: { total: 2 }, notices: [{ id: 'route-drift', tone: 'warn', text: '1 route file differs.', target: 'services' }], upgrade: { state: 'available', installedVersion: '1.4', sourceVersion: '1.5' } }, { verified: false });
  assert.deepStrictEqual(items.map((x) => x.id), ['core-cloudflared', 'app-jelly', 'route-drift', 'app-kuma', 'upgrade', 'verify']);
  assert.strictEqual(items[0].target, 'cloudflare');
  assert.strictEqual(items[1].target, 'applications/jelly');
  assert.ok(!items.some((x) => /Arcane/.test(x.text)));
  assert.strictEqual(items.find((x) => x.id === 'verify').action, 'verify');
});
test('attention: many failing applications are capped with a link to Applications', () => {
  const h = core();
  h.applications = Array.from({ length: 9 }, (_, i) => ({ id: `a${i}`, name: `A${i}`, bucket: 'problem', status: { key: 'failed', label: 'Failed' } }));
  const items = L.attentionItems(h, { installed: true, services: { total: 1 } }, { verified: true, max: 6 });
  assert.strictEqual(items.filter((x) => x.app).length, 6);
  assert.strictEqual(items.find((x) => x.id === 'app-more').target, 'applications');
});

// Request path.
const comp = (id, applicable = true) => ({ id, applicable, dims: {}, facts: {} });
const model = (mode, over = {}) => ({
  mode,
  components: ['browser', 'dns', 'edge', 'access', 'tunnel', 'cloudflared', 'traefik', 'router', 'middleware', 'identity', 'service', 'network', 'app', 'docker', 'compose', 'socket-proxy', 'manager']
    .map((id) => comp(id, over[id] !== undefined ? over[id] : !(mode === 'local' && ['dns', 'edge', 'access', 'tunnel', 'cloudflared'].includes(id)))),
  flows: over.flows || [],
});
const ids = (t) => t.lanes.flatMap(([, , x]) => x);
const flowOf = (o) => ({ name: 'web', enabled: true, exposure: 'public', target: { type: 'docker', host: 'web', port: 80 }, middlewares: [], auth: '', router: null, ...o });
test('path: DNS is a lookup, never a hop on the request line', () => {
  const t = L.pathTopology(model('tunnel', { access: false, identity: false }), null, 'intermediate');
  assert.strictEqual(t.lookup, 'dns');
  assert.ok(!ids(t).includes('dns'));
  assert.deepStrictEqual(ids(t), ['browser', 'edge', 'tunnel', 'cloudflared', 'traefik', 'router', 'middleware', 'service', 'network', 'app'].filter((x) => x !== 'middleware'));
});
test('path: Access is drawn only where it is configured; never for a public service', () => {
  const m = model('tunnel', { access: true });
  assert.ok(ids(L.pathTopology(m, flowOf({ exposure: 'access' }), 'intermediate')).includes('access'));
  const pub = L.pathTopology(m, flowOf({ exposure: 'public' }), 'intermediate');
  assert.ok(!ids(pub).includes('access'));
  assert.ok(pub.notConfigured.includes('access'));
  assert.ok(!ids(L.pathTopology(model('tunnel', { access: false }), null, 'intermediate')).includes('access'));
});
test('path: a local service in a tunnel deployment skips every Cloudflare component and the DNS lookup', () => {
  const t = L.pathTopology(model('tunnel'), flowOf({ exposure: 'local' }), 'intermediate');
  assert.deepStrictEqual(ids(t), ['browser', 'traefik', 'router', 'service', 'network', 'app']);
  assert.strictEqual(t.lookup, null);
});
test('path: authentik ForwardAuth is a side call from the middleware, and the chain keeps Traefik order', () => {
  const f = flowOf({ auth: 'authentik', middlewares: ['default-headers@file'], router: { name: 'svc-web@file', status: 'enabled', middlewares: ['web-authentik@file', 'default-headers@file'] } });
  const t = L.pathTopology(model('tunnel', { identity: true }), f, 'advanced');
  assert.deepStrictEqual(t.auth, { at: 'middleware', id: 'identity' });
  assert.ok(!ids(t).includes('identity'));
  assert.deepStrictEqual(t.chain, ['web-authentik@file', 'default-headers@file']);
  assert.ok(L.isAuthMiddleware(t.chain[0]));
  assert.strictEqual(L.pathTopology(model('tunnel', { identity: true }), f, 'intermediate').chain.length, 0); // one box below Advanced
  assert.deepStrictEqual(L.middlewareChain(flowOf({ auth: 'authentik', middlewares: ['h@file'] })), ['web-authentik', 'h@file']);
  assert.strictEqual(L.pathTopology(model('tunnel', { identity: true }), flowOf({}), 'advanced').auth, null);
});
test('path: host and LAN backends have no Docker network hop; Docker ones do', () => {
  const m = model('local');
  assert.ok(!ids(L.pathTopology(m, flowOf({ target: { type: 'host', host: 'host.docker.internal', port: 8080 } }), 'intermediate')).includes('network'));
  assert.strictEqual(L.pathTopology(m, flowOf({ target: { type: 'lan', host: '192.0.2.5', port: 80 } }), 'intermediate').destination, 'lan');
  assert.ok(ids(L.pathTopology(m, flowOf({}), 'intermediate')).includes('network'));
  const mixed = model('local', { flows: [flowOf({}), flowOf({ name: 'b', target: { type: 'host' } })] });
  assert.strictEqual(L.pathTopology(mixed, null, 'intermediate').destination, 'mixed');
});
test('path: Beginner keeps the foundations and the app, hides Traefik internals, and says so', () => {
  const t = L.pathTopology(model('tunnel', { identity: true, access: false }), null, 'beginner');
  assert.deepStrictEqual(ids(t), ['browser', 'edge', 'tunnel', 'cloudflared', 'traefik', 'app']);
  assert.deepStrictEqual(t.levelHidden.sort(), ['network', 'router', 'service']);
  assert.deepStrictEqual(t.auth, { at: 'traefik', id: 'identity' });
});
test('path: local only draws no Cloudflare lane at all', () => {
  const t = L.pathTopology(model('local'), null, 'expert');
  assert.deepStrictEqual(t.lanes.map(([z]) => z), ['internet', 'host']);
  assert.ok(['edge', 'tunnel', 'cloudflared', 'dns'].every((x) => t.notConfigured.includes(x)));
});

// --- Applications (Milestone 3) -------------------------------------------------------------------------------------
test('applications: ownership from the registry first, else from the runtime kind', () => {
  assert.strictEqual(L.appOwnership({ kind: 'docker-external' }, { mode: 'integrated' }).label, 'DTC Integrated');
  assert.strictEqual(L.appOwnership({ kind: 'dtc-managed' }, null).label, 'DTC Managed');
  assert.strictEqual(L.appOwnership({ kind: 'docker-external' }, null).key, 'route');
  assert.strictEqual(L.appOwnership({ kind: 'windows-host' }, null).key, 'external');
  assert.match(L.appSourceText({ kind: 'dtc-managed' }, { mode: 'managed', recipe: 'uptime-kuma' }), /recipe uptime-kuma/);
});
test('applications: a container port is never assumed to be a host port', () => {
  assert.strictEqual(L.portText({ port: '80', protocol: 'tcp', hostIp: '', hostPort: '' }), '80/tcp (Docker networks only, not published on the host)');
  assert.strictEqual(L.portText({ port: '3001', protocol: 'tcp', hostIp: '127.0.0.1', hostPort: '8090' }), '3001/tcp → host port 8090 on 127.0.0.1');
  assert.strictEqual(L.portText({ port: '53', protocol: 'udp', hostIp: '0.0.0.0', hostPort: '53' }), '53/udp → host port 53 on all addresses');
});
test('applications: sign-in text separates identity checks from no protection', () => {
  assert.strictEqual(L.routeAuthText({ publish: true, access: true, auth: 'authentik' }), 'Cloudflare Access + authentik');
  assert.strictEqual(L.routeAuthText({ publish: false, access: true, auth: '' }), 'This network only (no sign-in in front)');
  assert.match(L.routeAuthText({ publish: true, access: false, auth: '' }), /No sign-in in front/);
});
test('applications: Open offers only configured addresses, public first, no invented local URL', () => {
  const a = { localUrl: '', routes: [{ name: 'web', enabled: true, publish: true, access: true, hostnames: ['web.example.com'], publicUrl: 'https://web.example.com/', localUrl: 'http://web.example.com/' }, { name: 'off', enabled: false, publish: true, hostnames: ['x.example.com'], publicUrl: 'https://x.example.com/' }] };
  assert.deepStrictEqual(L.appOpenTargets(a).map((t) => t.url), ['https://web.example.com/']);
  assert.deepStrictEqual(L.appOpenTargets({ localUrl: 'http://127.0.0.1:8090/', routes: [] }).map((t) => t.label), ['On this PC (published host port)']);
  assert.deepStrictEqual(L.appOpenTargets({ routes: [] }), []);
  assert.strictEqual(L.appOpenTargets({ routes: [{ name: 'lan', enabled: true, publish: false, hostnames: ['nas.lan'], localUrl: 'http://nas.lan/' }] })[0].label, 'Local route: nas.lan');
});
test('applications: Configure Security targets each enabled route on Identity & Access', () => {
  const t = L.appSecurityTargets({ routes: [{ name: 'my app', enabled: true, hostnames: ['a.example.com'], publish: true }, { name: 'b', enabled: false, hostnames: [] }] });
  assert.deepStrictEqual(t.map((x) => x.href), ['#identity/apps/my%20app']);
  assert.deepStrictEqual(L.appSecurityTargets({ routes: [] }), []);
});
test('applications: search covers names, hostnames, images and projects', () => {
  const a = { name: 'Jellyfin', project: 'media', routes: [{ hostnames: ['tv.example.com'] }], containers: [{ name: 'jf', image: 'jellyfin/jellyfin:10' }] };
  for (const q of ['jelly', 'TV.example', 'jellyfin/', 'media', '']) assert.ok(L.appMatches(a, null, q), q);
  assert.ok(!L.appMatches(a, null, 'plex'));
});

// --- Published Services (Milestone 4) -------------------------------------------------------------------------------
test('published services: nothing is reachable before a check; a local service has no public reach', () => {
  const none = L.serviceReachability({ exposure: 'public' }, null);
  assert.deepStrictEqual(none.map((x) => x.state), ['unchecked', 'unchecked', 'unchecked']);
  assert.strictEqual(L.serviceReachability({ exposure: 'local' }, null)[2].state, 'unused');
});
test('published services: a configured route with a failing backend is reported as such, not as working', () => {
  const r = { checks: [{ id: 'router', state: 'ok', performed: true }, { id: 'backend', state: 'failed', performed: true, resultLabel: 'Connection refused', message: 'x' },
    { id: 'http', state: 'skipped', performed: false }, { id: 'public', state: 'ok', performed: true }] };
  const out = L.serviceReachability({ exposure: 'access' }, r);
  assert.deepStrictEqual(out.map((x) => `${x.id}:${x.state}:${x.text}`), ['backend:failed:Connection refused', 'http:unchecked:Not checked', 'public:verified:Verified']);
  assert.strictEqual(L.serviceReachability({ exposure: 'public' }, { checks: [{ id: 'http', state: 'auth', performed: true }] })[1].text, 'Login page answers');
});

// --- Identity & Access (Milestone 5) ---------------------------------------------------------------------------------
test('identity: a route policy shows provider, middleware order, connectivity and Access; Turnstile is never a sign-in', () => {
  const x = { service: 'wiki', hostname: 'wiki.example.com', authMode: 'authentik', publish: true, middlewares: ['wiki-authentik', 'default-headers@file'],
    diagnosis: { state: 'healthy', label: 'Healthy, protected' }, access: { checked: true, apps: [] } };
  const rows = Object.fromEntries(L.authPolicyRows(x, null, { health: { Live: true, Ready: true } }));
  assert.strictEqual(rows['Identity provider'], 'authentik (ForwardAuth)');
  assert.strictEqual(rows['Traefik middlewares, in order'], 'wiki-authentik → default-headers@file');
  assert.strictEqual(rows['Provider connectivity'], 'authentik answers and is ready');
  assert.strictEqual(rows['Cloudflare Access'], 'No Access application covers it');
  assert.strictEqual(rows.Configuration, 'Healthy, protected');
  assert.strictEqual(Object.fromEntries(L.authPolicyRows({ authMode: 'layered' }, null, {}))['Identity provider'], 'authentik (ForwardAuth)');
  assert.match(rows['Bot protection (Cloudflare Turnstile)'], /Not managed by DTC.*not sign-in/);
});
test('identity: an unprotected local route says so; unknown facts stay "not checked"', () => {
  const rows = Object.fromEntries(L.authPolicyRows(null, { name: 'nas', hostnames: ['nas.lan'], publish: false }, {}));
  assert.strictEqual(rows['Identity provider'], 'None in front of the application');
  assert.strictEqual(rows['Provider connectivity'], 'Not used by this route');
  assert.strictEqual(rows['Cloudflare Access'], 'Not used (not published through Cloudflare)');
  assert.strictEqual(rows.Configuration, 'Not checked');
  const down = Object.fromEntries(L.authPolicyRows({ authMode: 'authentik', publish: true, access: { checked: false, error: 'no token' } }, null, { health: { Live: false, Message: 'refused' } }));
  assert.strictEqual(down['Provider connectivity'], 'Unreachable: refused');
  assert.strictEqual(down['Cloudflare Access'], 'Not checked: no token');
  const left = Object.fromEntries(L.authPolicyRows({ publish: false, access: { checked: true, apps: [{ name: 'old (stack)' }] } }, null, {}));
  assert.strictEqual(left['Cloudflare Access'], 'Access application exists (old (stack))');
});

// --- Health accuracy (Milestone 6) ------------------------------------------------------------------------------------
test('dashboard: "Public + local" is never claimed from configuration; each side needs its own evidence', () => {
  const running = { stack: { TraefikApi: true, Containers: [{ Role: 'traefik', State: 'running' }] } };
  let r = L.dashboardReach({ enabled: true, publicUrl: 'https://tr.example.com/dashboard/' }, running, null);
  assert.deepStrictEqual([r.local.state, r.public.state], ['verified', 'configured']);
  r = L.dashboardReach({ enabled: false }, { stack: { TraefikApi: false, Containers: [{ Role: 'traefik', State: 'running' }] } }, null);
  assert.deepStrictEqual([r.local.state, r.public.state], ['unreachable', 'not-configured']);
  r = L.dashboardReach({ enabled: true }, running, { dv: { checks: [{ id: 'local-dashboard', state: 'ok' }, { id: 'public-url', state: 'failed', message: '530' }] } });
  assert.deepStrictEqual([r.local.state, r.public.state, r.public.why], ['verified', 'unreachable', '530']);
  assert.strictEqual(L.dashboardReach({}, null, null).local.state, 'unchecked');
});

test('removal: chips, counts, the apply gate and the default operation', () => {
  assert.deepStrictEqual(L.removalActionChip('delete', true), { label: 'Delete permanently', tone: 'err' });
  assert.deepStrictEqual(L.removalActionChip('delete', false), { label: 'Delete', tone: 'warn' }); // images can be downloaded again
  assert.strictEqual(L.removalActionChip('keep').tone, 'ok');
  assert.strictEqual(L.removalStepChip('failed').tone, 'err');
  assert.strictEqual(L.removalStepChip('not-run').label, 'Not run');
  const plan = { canApply: true, typedConfirmation: 'shop', sections: [{ items: [{ action: 'remove' }, { action: 'delete' }, { action: 'keep' }, { action: 'keep' }] }] };
  assert.deepStrictEqual(L.removalCounts(plan), { remove: 1, delete: 1, keep: 2, manual: 0, blocked: 0 });
  assert.ok(!L.removalCanApply(plan, false, 'shop'));
  assert.ok(!L.removalCanApply(plan, true, 'sho'));
  assert.ok(L.removalCanApply(plan, true, ' shop '));
  assert.ok(L.removalCanApply({ canApply: true, typedConfirmation: '' }, true, ''));
  assert.ok(!L.removalCanApply({ canApply: false }, true, ''));
  const ops = [{ id: 'unpublish', available: true }, { id: 'uninstall', available: false }, { id: 'everything', available: false }];
  assert.strictEqual(L.removalDefaultOperation(ops, 'uninstall'), 'unpublish');
  assert.strictEqual(L.removalDefaultOperation(ops.map((o) => Object.assign({}, o, { available: true })), 'uninstall'), 'uninstall');
  assert.strictEqual(L.removalVerb('everything'), 'Remove everything');
});

test('findings: the change first; other services\' errors never hidden; their unchanged findings collapsed; reminders are not warnings', () => {
  const g = L.changeFindingGroups({ resolved: 2, change: [{ service: 'shop', level: 'Warning', message: 'default-headers is not applied', preExisting: false }],
    others: [{ service: 'nas', level: 'Warning', message: 'Certificate verification is disabled', preExisting: true },
      { service: 'pc', level: 'Warning', message: 'The Windows app must listen on 0.0.0.0', preExisting: true },
      { service: 'wiki', level: 'Error', message: 'bad rule', preExisting: true },
      { service: 'other', level: 'Warning', message: 'now shadowed', preExisting: false }] });
  assert.strictEqual(g.change.length, 1);
  assert.strictEqual(g.resolved, 2);
  assert.deepStrictEqual(g.blocking.map((i) => i.service), ['wiki']);
  assert.deepStrictEqual(g.introduced.map((i) => i.service), ['other']);
  assert.deepStrictEqual(g.unchanged.map((i) => i.service), ['nas', 'pc']);
  assert.strictEqual(L.changeFindingTone(g.unchanged[1]), 'neutral');
  assert.strictEqual(L.changeFindingLabel(g.unchanged[1]), 'pc: Reminder');
  assert.strictEqual(L.changeFindingLabel(g.change[0]), 'shop: Warning (new)');
  assert.deepStrictEqual(L.changeFindingGroups(null), { change: [], resolved: 0, blocking: [], introduced: [], unchanged: [] });
});

console.log(`\n${passed} passed, ${failures.length} failed`);
process.exit(failures.length ? 1 : 0);

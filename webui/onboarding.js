'use strict';
// Add application (docs/onboarding.md): one entry point with three paths that end in the same review and the same
// engine. A. Discover an application already running on this Docker engine (integrated without recreating it);
// B. Install a new one (the provisioning engine: catalog, links, Compose, Unraid); C. Connect a service that runs
// outside Docker (Windows, WSL, a VM, another computer). Nothing changes until the review is approved. Generated
// credentials are never shown unless the user asks (masked, with an explicit Show), and never logged.
(() => {
  const U = window.TPMUI; const L = window.TPMLogic;
  const { arr, h, fill, clear, icon, plainChip, toast, api, withBusy, field, gate, kv, technical, checkItem } = U;
  const P = (window.TPMPages = window.TPMPages || {});
  const ROLE = { web: 'web', 'web-candidate': 'web?', database: 'database', cache: 'cache', broker: 'broker', directory: 'directory', worker: 'worker', infrastructure: 'infrastructure' };
  const MODE = { managed: 'DTC Managed', integrated: 'DTC Integrated', observed: 'DTC Observed', none: 'Not in DTC' };
  const head = (title, text, ...actions) => h('div', { class: 'page-head' },
    h('div', null, h('div', { class: 'eyebrow' }, 'Apps'), h('h1', null, title), text ? h('p', null, text) : null),
    actions.length ? h('div', { class: 'actions' }, actions) : null);
  const S = { data: null, discover: null, selected: null, source: '', form: {}, plan: null, result: null };
  const section = (id, title, ...body) => h('section', { class: 'card', 'aria-labelledby': id }, h('h2', { id }, title), body);
  const idOf = (s) => String(s || '').toLowerCase().replace(/[^a-z0-9-]+/g, '-').replace(/^-+|-+$/g, '');

  P.add = async (main, ctx, sub) => {
    const s = ctx.state;
    if (!s.setup) await ctx.refresh();
    if (!s.setup.installed) { fill(main, head('Add application', 'Available after the installation.')); return; }
    fill(main, head('Add application', 'Loading…'));
    try { S.data = await api('GET', '/api/onboarding'); } catch (e) { fill(main, head('Add application', ''), h('div', { class: 'callout err' }, h('p', null, e.message))); return; }
    const src = ['discover', 'install', 'connect'].includes((sub || '').split('/')[0]) ? sub.split('/')[0] : S.source;
    S.source = src || '';
    const host = h('div', { id: 'add-body', 'aria-live': 'polite' });
    fill(main, head('Add application', 'Put an application behind your hostname, sign-in and Cloudflare in a few steps. Start from what you have; every path ends in the same review, and nothing changes until you approve it.'),
      sourceCards(main, ctx), host);
    if (S.source === 'discover') await renderDiscover(host);
    else if (S.source === 'connect') renderConnect(host);
    else if (S.source === 'install') renderInstall(host);
  };

  function sourceCards(main, ctx) {
    const icons = { discover: 'box', install: 'download', connect: 'network' };
    return h('div', { class: 'choice-cards add-sources', role: 'radiogroup', 'aria-label': 'Where is the application?' },
      arr(S.data.sources).map((x) => h('label', { class: 'choice add-source', 'data-source': x.id },
        h('input', { type: 'radio', name: 'add-source', value: x.id, checked: S.source === x.id, onchange: () => { S.source = x.id; S.selected = null; S.plan = null; S.result = null; ctx.navigate('add', x.id); } }),
        h('span', { class: 'xp-icon' }, icon(icons[x.id])), h('strong', null, x.title), h('span', { class: 'small muted' }, x.text))));
  }

  // --- B. Install new application: the provisioning engine, unchanged -------------------------------------------------
  function renderInstall(host) {
    fill(host, section('add-install', 'Install new application',
      h('p', { class: 'muted' }, 'DTC writes a reviewed Compose project, starts it, checks it, then adds the route, sign-in and publication you choose. Applications with a first-run recipe (for example Apache Guacamole) are initialized privately before they are published.'),
      h('div', { class: 'entry-cards', role: 'list' }, arr(S.data.install).map((e) => h('a', { class: 'entry-card', role: 'listitem', href: e.href, 'data-entry': e.id },
        h('span', { class: 'xp-icon' }, icon(e.id === 'catalog' ? 'download' : 'plus')), h('span', null, h('strong', null, e.label))))),
      h('p', { class: 'small muted' }, 'Imported repositories are never executed: DTC reads their Compose file or manifest, pins images and shows privileges (host folders, devices, the Docker socket) for your approval.')));
  }

  // --- A. Discover existing application ---------------------------------------------------------------------------------
  async function renderDiscover(host) {
    fill(host, section('add-disc', 'Discover existing application', h('p', { class: 'muted' }, 'Reading Docker…')));
    try { S.discover = await api('GET', '/api/onboarding/discover'); } catch (e) { fill(host, h('div', { class: 'callout err' }, h('p', null, e.message))); return; }
    const list = arr(S.discover.applications);
    const filter = h('input', { type: 'search', id: 'add-filter', placeholder: 'Filter by name or image', 'aria-label': 'Filter applications' });
    const listHost = h('div', { class: 'disc-list', id: 'add-apps' });
    const draw = () => {
      const q = filter.value.trim().toLowerCase();
      const shown = list.filter((a) => !q || a.name.toLowerCase().includes(q) || arr(a.containers).some((c) => (c.image + c.name).toLowerCase().includes(q)));
      fill(listHost, shown.length ? shown.map((a) => appCard(a, host)) : h('p', { class: 'empty' }, 'No application matches.'));
    };
    filter.addEventListener('input', draw);
    const formHost = h('div', { id: 'add-form-host' });
    fill(host, formHost, section('add-disc', 'Discover existing application',
      h('p', { class: 'muted' }, `Containers and Compose projects on this Docker engine, grouped into applications (a web front end with its database and cache is one application). Nothing is recreated or restarted; DTC adds only a route, sign-in and publication it owns. Proxy network: ${S.discover.proxyNetwork}.`),
      field({ id: 'add-filter', label: 'Filter', control: filter }), listHost));
    draw();
    let want = ''; try { want = U.store('tpm.add.container') || ''; if (want) localStorage.removeItem('tpm.add.container'); } catch (e) { want = ''; }
    if (want) { const a = list.find((x) => arr(x.containers).some((c) => c.name === want)); if (a) S.selected = a.key; }
    if (S.selected) { const a = list.find((x) => x.key === S.selected); if (a) discoverForm(a, formHost); }
  }

  function appCard(a, host) {
    const reg = a.registration || { mode: 'none' };
    const web = arr(a.containers).filter((c) => c.role === 'web' || c.role === 'web-candidate');
    const storage = arr(a.containers).flatMap((c) => arr(c.storage).map((m) => `${c.name}: ${m.type === 'volume' ? `volume ${m.name || '(anonymous)'}` : m.type === 'bind' ? `folder ${m.source}` : m.type} → ${m.destination}${m.readOnly ? ' (read-only)' : ''}`));
    const choose = h('button', { type: 'button', class: 'btn primary', 'data-action': 'adopt', disabled: !a.canAdopt, onclick: () => { S.selected = a.key; S.plan = null; S.result = null; discoverForm(a, document.getElementById('add-form-host')); const t = document.getElementById('add-form-title'); if (t) { t.focus(); t.scrollIntoView({ block: 'start' }); } } }, 'Add to DTC…');
    return h('article', { class: 'card disc-card', 'aria-label': a.name, 'data-app': a.key },
      h('div', { class: 'card-head' }, h('h3', null, a.name),
        plainChip(a.kind === 'compose' ? 'Compose project' : 'container', 'neutral'),
        plainChip(a.state, a.state === 'running' ? 'ok' : a.state === 'partial' ? 'warn' : 'err'),
        plainChip(MODE[reg.mode] || reg.mode, reg.mode === 'none' ? 'neutral' : 'info'),
        a.initialization ? plainChip(`first-run: ${a.initialization.kind}`, 'neutral') : null),
      a.authority ? h('p', { class: 'small' }, 'Managed by ', h('strong', null, a.authority.label), U.gateSpan('advanced', h('span', { class: 'muted' }, ` · ${arr(a.authority.evidence).join('; ')}`))) : null,
      h('ul', { class: 'port-list small' }, arr(a.containers).map((c) => h('li', null,
        h('strong', null, c.name), ' ', plainChip(ROLE[c.role] || c.role, c.role === 'web' ? 'info' : 'neutral'), ' ', plainChip(c.state, c.state === 'running' ? 'ok' : 'warn'),
        h('span', { class: 'mono muted' }, ` ${c.image}`),
        arr(c.published).length ? h('div', { class: 'muted' }, 'Published: ', arr(c.published).map((p) => `${p.hostIp}:${p.hostPort}→${p.port}/${p.proto}`).join(', ')) : null,
        U.gateSpan('intermediate', h('div', { class: 'muted' }, 'Ports: ', arr(c.ports).map((p) => `${p.port}/${p.proto} (${p.guess})`).join(', ') || 'none', ' · Networks: ', arr(c.networks).join(', ') || 'none'))))),
      storage.length ? h('details', null, h('summary', null, `Storage (${storage.length})`), h('ul', { class: 'small' }, storage.map((x) => h('li', { class: 'mono' }, x)))) : null,
      arr(a.routes).length ? h('ul', { class: 'small' }, arr(a.routes).map((r) => h('li', null, `Route ${r.name}: ${arr(r.hostnames).join(', ')} → ${r.container}:${r.port} · sign-in: ${r.protection}${r.publish ? ' · public' : ''}`))) : null,
      arr(a.labelRoutes).length ? h('p', { class: 'small muted' }, 'Traefik labels on the container: ', arr(a.labelRoutes).map((r) => `${r.router} (${arr(r.hosts).join(', ')})`).join('; ')) : null,
      !web.length ? h('p', { class: 'small muted' }, 'No web port recognized.') : null,
      a.reason ? h('p', { class: 'small' }, a.reason) : null,
      h('div', { class: 'actions' }, choose));
  }

  // Beginner / Intermediate: a subdomain in front of the primary domain (Settings). Advanced / Expert: any allowed domain, or a
  // full hostname. A pasted full hostname under the primary domain is reduced to its subdomain.
  function hostnameField(f, idp) {
    const pd = (S.data.primaryDomain && S.data.primaryDomain.domain) || '';
    if (pd && !U.atLeast('advanced')) {
      if (f.sub === undefined) f.sub = L.suggestSubdomain(f.name);
      const sub = h('input', { id: `${idp}-host`, value: f.sub || '', placeholder: 'app', autocomplete: 'off', spellcheck: 'false', 'aria-label': 'Subdomain', 'aria-describedby': `${idp}-host-result` });
      const result = h('p', { id: `${idp}-host-result`, class: 'small hostname-result', 'aria-live': 'polite' });
      const sync = () => {
        const r = L.resolveHostnameInput(sub.value, pd, false);
        if (r.ok && r.subdomain && sub.value.trim().toLowerCase() !== r.subdomain && /\./.test(sub.value)) sub.value = r.subdomain;
        f.sub = r.ok ? r.subdomain : sub.value.trim().toLowerCase(); f.domain = pd; f.hostname = r.ok ? r.hostname : '';
        fill(result, r.ok ? ['Result: ', h('strong', { class: 'mono' }, r.hostname)] : h('span', { class: 'warn-text' }, r.error));
      };
      sub.addEventListener('input', sync); sub.addEventListener('change', sync); sync();
      return field({ id: `${idp}-host`, label: 'Subdomain', control: h('div', null, h('div', { class: 'hostname-row' }, sub, h('span', { class: 'suffix mono' }, `.${pd}`)), result),
        hint: 'Suggested from the name; edit it if you like. The domain comes from Settings > Primary domain.' });
    }
    const domains = arr(S.data.domains);
    if (!domains.length) {
      const inp = h('input', { id: `${idp}-host`, value: f.hostname || '', placeholder: 'app.example.com', autocomplete: 'off', spellcheck: 'false' });
      inp.addEventListener('input', () => { f.hostname = inp.value.trim().toLowerCase(); });
      return field({ id: `${idp}-host`, label: 'Hostname', control: inp, hint: 'The full address, for example app.example.com.' });
    }
    if (!f.domain) f.domain = domains[0];
    if (!f.sub && f.hostname) f.sub = f.hostname.split('.')[0];
    const sub = h('input', { id: `${idp}-host`, value: f.sub || '', placeholder: 'app', autocomplete: 'off', spellcheck: 'false', 'aria-label': 'Subdomain' });
    const dom = h('select', { 'aria-label': 'Domain', id: `${idp}-domain` }, domains.map((d) => h('option', { value: d, selected: d === f.domain }, d)));
    const sync = () => { f.sub = sub.value.trim().toLowerCase(); f.domain = dom.value; f.hostname = f.sub ? `${f.sub}.${f.domain}` : ''; };
    sub.addEventListener('input', sync); dom.addEventListener('change', sync); sync();
    return field({ id: `${idp}-host`, label: 'Hostname', control: h('div', { class: 'hostname-row' }, sub, h('span', { class: 'sep' }, '.'), dom) });
  }

  function choiceGroup(name, label, value, options, onPick) {
    return h('div', { class: 'choice-cards', role: 'radiogroup', 'aria-label': label }, options.map((o) => h('label', { class: `choice ${o.disabled ? 'disabled' : ''}`, 'data-choice': `${name}:${o.v}` },
      h('input', { type: 'radio', name, value: o.v, checked: value === o.v, disabled: !!o.disabled, onchange: () => onPick(o.v) }), h('strong', null, o.title), h('span', { class: 'small muted' }, o.disabled ? o.why : o.text))));
  }

  function authAndPublish(f, idp, rerender) {
    const idReady = !!(S.data.identity && S.data.identity.ready);
    const cfReady = !!(S.data.cloudflare && S.data.cloudflare.ready);
    const pref = (S.data.defaultAuth && S.data.defaultAuth.value) || (idReady ? 'authentik' : 'none');
    if (!f.auth) f.auth = pref === 'authentik' && !idReady ? 'none' : pref;
    if (!f.exposure) f.exposure = 'local';
    const emails = h('input', { id: `${idp}-emails`, value: f.emails || '', placeholder: 'you@example.com', spellcheck: 'false' });
    emails.addEventListener('input', () => { f.emails = emails.value; });
    return [
      h('h3', null, 'Sign-in'),
      choiceGroup(`${idp}-auth`, 'Sign-in', f.auth, [
        { v: 'authentik', title: 'authentik (recommended)', text: `Visitors sign in with your Google account through ${(S.data.identity && S.data.identity.publicUrl) || 'authentik'}; owner-only, your existing session is reused.`, disabled: !idReady, why: `Identity & Access is not ready: ${arr(S.data.identity && S.data.identity.missing).join(' ') || 'finish it first.'}` },
        { v: 'none', title: 'No extra sign-in', text: f.exposure === 'public' ? 'Only the application\'s own login protects it on the Internet (needs your confirmation).' : 'The application\'s own login only.' }],
        (v) => { f.auth = v; rerender(); }),
      gate('advanced', choiceGroup(`${idp}-auth-adv`, 'Other sign-in methods', f.auth, [
        { v: 'cloudflare-access', title: 'Cloudflare Access only', text: 'Email code or identity provider at Cloudflare (public hostnames only).', disabled: !cfReady, why: 'Connect Cloudflare first.' },
        { v: 'layered', title: 'Layered: Cloudflare Access + authentik', text: 'Two separate logins, chosen on purpose.', disabled: !(cfReady && idReady), why: 'Needs Cloudflare and authentik.' }], (v) => { f.auth = v; rerender(); })),
      f.auth === 'cloudflare-access' || f.auth === 'layered' ? field({ id: `${idp}-emails`, label: 'Who may sign in at Cloudflare (emails)', control: emails }) : null,
      h('h3', null, 'Publication'),
      choiceGroup(`${idp}-exp`, 'Publication', f.exposure, [
        { v: 'local', title: 'Local only', text: 'A Traefik route on this PC; nothing in Cloudflare.' },
        { v: 'public', title: 'Public through Cloudflare', text: `Through the existing tunnel${S.data.cloudflare && S.data.cloudflare.tunnel ? ` (${S.data.cloudflare.tunnel})` : ''}: no port is opened on your router.`, disabled: !cfReady, why: 'Connect Cloudflare (token and tunnel) first.' }],
        (v) => { f.exposure = v; rerender(); }),
      f.exposure === 'public' && f.auth === 'none' ? h('label', { class: 'check callout warn' }, h('input', { type: 'checkbox', id: `${idp}-ack-public`, checked: !!f.ackPublic, onchange: (e) => { f.ackPublic = e.target.checked; } }),
        h('span', null, 'I understand that anyone on the Internet can reach it and only the application\'s own login protects it.')) : null];
  }

  function bodyCommon(f) {
    const ack = [];
    if (f.ackPublic) ack.push('public-without-signin');
    if (f.ackDefault) ack.push('default-credential-changed');
    const pd = (S.data.primaryDomain && S.data.primaryDomain.domain) || '';
    const sub = pd && f.hostname && f.hostname.endsWith(`.${pd}`) ? f.hostname.slice(0, -(pd.length + 1)) : '';
    return { name: f.name, ...(sub ? { subdomain: sub } : { hostname: f.hostname, fullHostname: true }), auth: f.auth, exposure: f.exposure, acknowledge: ack, accessEmails: String(f.emails || '').split(/[\s,;]+/).filter(Boolean),
      ...(f.updateRoute ? { updateRoute: f.updateRoute } : {}) };
  }

  function discoverForm(a, host) {
    const f = S.form[a.key] || (S.form[a.key] = { name: a.name, sub: idOf(a.name) });
    const cands = arr(a.frontendCandidates);
    if (!f.frontend && cands.length) f.frontend = `${cands[0].container}:${cands[0].port}`;
    const draw = () => {
      const [cname, cport] = String(f.frontend || ':').split(':');
      const cand = cands.find((c) => c.container === cname && String(c.port) === cport) || cands[0];
      if (!f.protocol && cand) f.protocol = cand.protocol;
      const ctr = arr(a.containers).find((c) => c.name === (cand && cand.container));
      const name = h('input', { id: 'add-name', value: f.name || '', maxlength: '60' });
      name.addEventListener('input', () => { f.name = name.value; });
      const sel = h('select', { id: 'add-frontend' }, cands.map((c) => h('option', { value: `${c.container}:${c.port}`, selected: f.frontend === `${c.container}:${c.port}` }, `${c.container} : ${c.port} (${c.guess}${c.state !== 'running' ? `, ${c.state}` : ''})`)));
      sel.addEventListener('change', () => { f.frontend = sel.value; f.protocol = ''; f.probe = null; draw(); });
      const probeOut = h('span', { id: 'add-probe-out', 'aria-live': 'polite' }, f.probe ? plainChip(`${f.probe.result}${f.probe.status ? ` ${f.probe.status}` : ''}: ${f.probe.detail}`, ['http', 'https'].includes(f.probe.result) ? 'ok' : 'warn') : null);
      const probe = h('button', { type: 'button', class: 'btn', 'data-action': 'probe', onclick: (e) => withBusy(e.currentTarget, async () => { f.probe = await api('POST', '/api/onboarding/probe', { container: cand.container, port: cand.port }); if (f.probe.result === 'https') f.protocol = 'https'; draw(); }) }, 'Test HTTP / HTTPS');
      const proto = h('select', { id: 'add-proto' }, ['http', 'https'].map((p) => h('option', { value: p, selected: (f.protocol || 'http') === p }, p)));
      proto.addEventListener('change', () => { f.protocol = proto.value; });
      const offNet = ctr && !ctr.onProxyNetwork;
      const preview = h('button', { type: 'submit', class: 'btn primary', 'data-action': 'add-preview' }, 'Review');
      const form = h('form', { id: 'add-form', onsubmit: (e) => { e.preventDefault(); withBusy(preview, async () => {
        const body = Object.assign(bodyCommon(f), { source: 'discover', container: cand.container, port: cand.port, protocol: f.protocol || 'http', attachNetwork: !!f.attach, switchToIntegrated: (a.registration || {}).mode === 'observed' });
        S.plan = await api('POST', '/api/onboarding/plan', body); S.planBody = body; renderReview(document.getElementById('add-review-host'));
      }); } },
        h('h2', { id: 'add-form-title', tabindex: '-1' }, `Add ${a.name} to DTC`),
        field({ id: 'add-name', label: 'Name', control: name, hint: 'How it is shown in DTC and authentik.' }),
        cands.length ? field({ id: 'add-frontend', label: 'Web interface', control: sel, hint: 'The container and port that serve the web pages. Databases, caches and workers are not offered.' }) : h('p', { class: 'callout warn' }, 'No web port was found.'),
        h('div', { class: 'actions' }, probe, probeOut),
        hostnameField(f, 'add'),
        offNet ? h('label', { class: 'check callout warn', 'data-network-attach': '' }, h('input', { type: 'checkbox', id: 'add-attach', checked: !!f.attach, onchange: (e) => { f.attach = e.target.checked; } }),
          h('span', null, h('strong', null, `${cand.container} is not on ${S.discover.proxyNetwork}. `), 'Attach it now (docker network connect: no restart, no recreation). The attachment lasts until its owner recreates the container; the review shows the Compose lines that keep it.')) : null,
        authAndPublish(f, 'add', draw),
        h('details', { class: 'advanced' }, h('summary', null, 'Advanced'),
          field({ id: 'add-proto', label: 'Backend protocol', control: proto, hint: 'https only when the container itself serves HTTPS; its certificate is verified.' }),
          a.initialization && a.initialization.defaultCredential && a.initialization.defaultCredential.documented && a.initialization.kind === 'manual' ? h('label', { class: 'check' }, h('input', { type: 'checkbox', checked: !!f.ackDefault, onchange: (e) => { f.ackDefault = e.target.checked; } }), h('span', null, `I changed the default login of ${a.initialization.application} (${a.initialization.defaultCredential.user}).`)) : null),
        h('div', { class: 'actions' }, preview));
      fill(host, h('section', { class: 'card', 'aria-labelledby': 'add-form-title' }, form), h('div', { id: 'add-review-host', 'aria-live': 'polite' }));
      if (S.plan) renderReview(document.getElementById('add-review-host'));
    };
    draw();
  }

  // --- C. Connect existing service --------------------------------------------------------------------------------------
  function renderConnect(host) {
    const f = S.form.__connect || (S.form.__connect = { location: 'windows', protocol: 'http' });
    const draw = () => {
      const locs = arr(S.data.locations);
      const loc = locs.find((l) => l.id === f.location) || locs[0];
      const name = h('input', { id: 'con-name', value: f.name || '', maxlength: '60', placeholder: 'Vite preview' });
      name.addEventListener('input', () => { f.name = name.value; if (!f.subTouched) { f.sub = idOf(name.value); const s = document.getElementById('con-host'); if (s) { s.value = f.sub; s.dispatchEvent(new Event('input')); } } });
      const where = h('select', { id: 'con-where' }, locs.map((l) => h('option', { value: l.id, selected: l.id === f.location }, l.label)));
      where.addEventListener('change', () => { f.location = where.value; f.test = null; draw(); });
      const addr = h('input', { id: 'con-addr', value: f.address || '', placeholder: loc.example, autocomplete: 'off', spellcheck: 'false' });
      addr.addEventListener('input', () => { f.address = addr.value.trim(); f.test = null; });
      const proto = h('select', { id: 'con-proto' }, ['http', 'https'].map((p) => h('option', { value: p, selected: f.protocol === p }, p)));
      proto.addEventListener('change', () => { f.protocol = proto.value; f.test = null; });
      const path = h('input', { id: 'con-path', value: f.path || '', placeholder: '/app', spellcheck: 'false' });
      path.addEventListener('input', () => { f.path = path.value.trim(); });
      const skip = h('input', { type: 'checkbox', id: 'con-skip', checked: !!f.skip, onchange: (e) => { f.skip = e.target.checked; f.test = null; } });
      const testOut = h('div', { id: 'con-test-out', 'aria-live': 'polite' }, f.test ? testView(f.test) : null);
      const test = h('button', { type: 'button', class: 'btn', 'data-action': 'connect-test', onclick: (e) => withBusy(e.currentTarget, async () => {
        const r = await api('POST', '/api/services/backend', { location: loc.resolver, address: f.address, protocol: f.protocol, hostname: f.hostname || '', test: true, target: f.target ? Object.assign({}, f.target, { tlsSkipVerify: !!f.skip }) : null });
        const pick = r.verification && r.verification.target ? r.verification.target : (r.resolution && r.resolution.recommended);
        f.target = pick ? { type: pick.type, host: pick.host, port: pick.port, protocol: pick.protocol || f.protocol, tlsSkipVerify: !!f.skip } : null;
        f.test = r; draw();
      }) }, 'Test connection from Traefik');
      const preview = h('button', { type: 'submit', class: 'btn primary', 'data-action': 'connect-preview' }, 'Review');
      const form = h('form', { id: 'con-form', onsubmit: (e) => { e.preventDefault(); withBusy(preview, async () => {
        if (!f.target) { toast('Test the connection first, so DTC knows the address Traefik must use.', true); return; }
        const body = Object.assign(bodyCommon(f), { source: 'connect', location: f.location, target: Object.assign({}, f.target, { tlsSkipVerify: !!f.skip }), backendPath: f.path || '' });
        S.plan = await api('POST', '/api/onboarding/plan', body); S.planBody = body; renderReview(document.getElementById('add-review-host'));
      }); } },
        h('h2', { id: 'con-title', tabindex: '-1' }, 'Connect existing service'),
        field({ id: 'con-name', label: 'Name', control: name }),
        field({ id: 'con-where', label: 'Where it runs', control: where, hint: loc.help }),
        field({ id: 'con-addr', label: 'Address and port', control: addr, hint: `For example ${loc.example}. DTC works out the address Traefik must use and never opens firewall or router ports.` }),
        field({ id: 'con-proto', label: 'Protocol', control: proto }),
        h('div', { class: 'actions' }, test), testOut,
        hostnameField(f, 'con'),
        authAndPublish(f, 'con', draw),
        h('details', { class: 'advanced' }, h('summary', null, 'Advanced'),
          field({ id: 'con-path', label: 'Backend path (optional)', control: path, hint: 'When the service lives under a path, e.g. /app: https://your-host/x goes to the backend /app/x.' }),
          h('label', { class: 'check' }, skip, h('span', null, h('strong', null, 'Do not verify the backend\'s HTTPS certificate. '), 'Only for a device on your own network with a self-signed certificate; the review shows this as a warning.'))),
        h('div', { class: 'actions' }, preview));
      const sub = form.querySelector('#con-host'); if (sub) sub.addEventListener('input', () => { f.subTouched = true; });
      fill(host, h('section', { class: 'card', 'aria-labelledby': 'con-title' }, form), h('div', { id: 'add-review-host', 'aria-live': 'polite' }));
      if (S.plan) renderReview(document.getElementById('add-review-host'));
    };
    draw();
  }

  function testView(r) {
    const v = r.verification;
    const g = arr(r.resolution && r.resolution.guidance);
    const rec = r.resolution && r.resolution.recommended;
    return h('div', { class: 'card inset' },
      rec ? h('p', { class: 'small' }, 'Traefik will use ', h('strong', { class: 'mono' }, `${rec.protocol || 'http'}://${rec.host}:${rec.port}`), rec.reason ? ` — ${rec.reason}` : '') : null,
      v ? h('ul', { class: 'checks' }, checkItem(['ok', 'auth'].includes(v.state) ? 'ok' : v.state === 'warning' ? 'warn' : 'err', v.label || v.result, v.message)) : null,
      g.length ? h('ul', { class: 'small' }, g.map((x) => h('li', null, h('strong', null, `${x.title}: `), x.text))) : null);
  }

  // --- Review and apply -------------------------------------------------------------------------------------------------
  function list(items, fmt) { return arr(items).length ? h('ul', null, arr(items).map((x) => h('li', null, fmt ? fmt(x) : x))) : h('p', { class: 'small muted' }, 'None.'); }

  function renderReview(host) {
    const r = S.plan;
    if (!r) { clear(host); return; }
    const reviewed = h('input', { type: 'checkbox', id: 'add-reviewed' });
    const ack = r.needsBackendAck ? h('input', { type: 'checkbox', id: 'add-backend-ack' }) : null;
    const overwrites = arr(r.publication && r.publication.overwrites).map((id) => h('label', { class: 'check' }, h('input', { type: 'checkbox', class: 'add-overwrite', 'data-id': id }), h('span', null, `Overwrite the existing Cloudflare record ${id}`)));
    const apply = h('button', { type: 'button', class: 'btn primary', disabled: true, 'data-action': 'add-apply', onclick: (e) => withBusy(e.currentTarget, async () => {
      const body = { planId: r.planId, confirm: true, acceptUnverifiedBackend: !!(ack && ack.checked), confirmOverwrites: Array.from(host.querySelectorAll('.add-overwrite:checked')).map((b) => b.dataset.id) };
      S.result = await api('POST', '/api/onboarding/apply', body); S.plan = null; renderResult(host);
    }) }, 'Add application');
    const sync = () => { apply.disabled = !(r.canApply && reviewed.checked && (!ack || ack.checked) && Array.from(host.querySelectorAll('.add-overwrite')).every((b) => b.checked)); };
    const conn = r.connectivity || {};
    const test = conn.test;
    const init = r.initialization || {};
    const auth = r.authentication || {};
    const pub = r.publication || {};
    const ex = r.existing || {};
    fill(host, h('section', { class: 'card add-review', 'aria-labelledby': 'add-review-title' },
      h('h2', { id: 'add-review-title', tabindex: '-1' }, `Review: ${r.name} at ${r.hostname}`),
      r.existingIntegration ? h('div', { class: 'callout info', 'data-existing-integration': '' },
        h('p', null, h('strong', null, r.existingIntegration.message)),
        kv([['Existing route', r.existingIntegration.route], ['Hostname', r.existingIntegration.hostname], ['Current backend', r.existingIntegration.previousBackend], ['New backend', r.existingIntegration.proposedBackend],
          ['Why it is the same application', r.existingIntegration.evidence, 'intermediate'], ['Sign-in today', r.existingIntegration.auth === 'none' ? 'none' : r.existingIntegration.auth], ['Published', r.existingIntegration.published ? 'yes, through Cloudflare' : 'no']])) : null,
      r.upToDate ? h('div', { class: 'callout', role: 'status' }, h('p', null, 'Already up to date: nothing to change.')) : null,
      h('section', { class: 'review-summary', 'aria-label': 'Summary' }, kv([
        ['Application', r.name], ['Hostname', r.hostname], ['Backend', (r.connectivity && r.connectivity.backendUrl) || ''],
        ['Sign-in', auth.provider === 'authentik' ? (auth.choice === 'layered' ? 'Cloudflare Access + authentik' : 'authentik') : auth.provider === 'cloudflare-access' ? 'Cloudflare Access' : 'none'],
        ['Publication', pub.exposure === 'public' ? 'Public through the Cloudflare Tunnel' : 'Local only'],
        ['Creates / updates', `${arr(r.creates).length} / ${arr(r.modifies).length}`], ['Reuses', String(arr(r.reuses).length)]])),
      arr(r.blockers).length ? h('div', { class: 'callout err', 'data-blockers': '' }, h('p', null, h('strong', null, 'This cannot be applied yet:')), list(r.blockers)) : null,
      arr(r.diagnostics).filter((d) => d.severity !== 'error').length ? h('ul', { class: 'checks diagnostics', 'data-diagnostics': '' }, arr(r.diagnostics).filter((d) => d.severity !== 'error' && (d.severity !== 'info' || U.atLeast('intermediate'))).map((d) =>
        checkItem(L.diagnosticTone(d), d.message, d.resolution || '', U.atLeast('advanced') ? `${d.id}${d.count > 1 ? ` · found ${d.count} times (${arr(d.sources).join(', ')})` : ''}` : ''))) : null,
      arr(r.warnings).filter((w) => !arr(r.diagnostics).some((d) => d.message === w)).length ? h('div', { class: 'callout warn' }, list(arr(r.warnings).filter((w) => !arr(r.diagnostics).some((d) => d.message === w)))) : null,
      h('div', { class: 'review-grid' },
        h('div', null, h('h3', null, 'What exists today'),
          ex.kind === 'service' ? h('p', null, `${ex.locationLabel}: `, h('span', { class: 'mono' }, ex.url)) :
            h('ul', null, arr(ex.containers).map((c) => h('li', null, h('strong', null, c.name), ` ${c.image} · ${c.state} · ${c.role}`, U.gateSpan('advanced', h('span', { class: 'mono muted' }, ` · id ${c.id}`))))),
          ex.project ? h('p', { class: 'small' }, `Compose project ${ex.project}${ex.workingDir ? ` (${ex.workingDir})` : ''}`) : null),
        h('div', null, h('h3', null, 'Ownership'), h('p', null, plainChip('DTC Integrated', 'info'), ' ', r.ownership && r.ownership.authority ? `Externally managed by ${r.ownership.authority.label}.` : ''),
          h('p', { class: 'small' }, h('strong', null, 'DTC manages: '), arr(r.ownership && r.ownership.dtcManages).join('; ')),
          h('p', { class: 'small' }, h('strong', null, 'Stays externally managed: '), arr(r.ownership && r.ownership.externallyManaged).join('; '))),
        h('div', null, h('h3', null, 'DTC will create'), list(r.creates, (x) => [h('strong', null, x.name), x.detail ? ` — ${x.detail}` : ''])),
        h('div', null, h('h3', null, 'DTC will modify'), list(r.modifies, (x) => [h('strong', null, x.name), x.detail ? ` — ${x.detail}` : ''])),
        h('div', null, h('h3', null, 'Reused as it is'), list(r.reuses, (x) => [h('strong', null, x.name), x.detail ? ` — ${x.detail}` : ''])),
        h('div', null, h('h3', null, 'Left untouched'), list(r.untouched)),
        h('div', null, h('h3', null, 'Backend connectivity'), h('p', { class: 'mono' }, conn.backendUrl || ''),
          test ? h('ul', { class: 'checks' }, checkItem(['ok', 'auth'].includes(test.state) ? 'ok' : test.state === 'warning' ? 'warn' : ['skipped', 'pending'].includes(test.state) ? 'neutral' : 'err', test.label || test.result || 'Connection test', test.message)) : null,
          h('p', { class: 'small muted' }, conn.note || ''), h('p', { class: 'small muted' }, conn.websocket || '')),
        arr(r.storage).length ? h('div', null, h('h3', null, 'Persistent storage (kept as it is)'), list(r.storage, (m) => `${m.container}: ${m.type === 'volume' ? `volume ${m.name || '(anonymous)'}` : m.type === 'bind' ? `folder ${m.source}` : m.type} → ${m.destination}`)) : null,
        h('div', null, h('h3', null, 'First-run setup'),
          init.recipe ? h('p', null, `${init.application}: `, plainChip(init.state, init.state === 'initialized' || init.state === 'already-initialized' ? 'ok' : init.state === 'manual' ? 'neutral' : 'warn'), init.willRun ? ' — DTC initializes it privately, before publication.' : '') : null,
          init.summary ? h('p', { class: 'small' }, init.summary) : null, list(init.manual)),
        h('div', null, h('h3', null, 'Sign-in'), h('p', null, plainChip(auth.provider === 'authentik' ? (auth.choice === 'layered' ? 'Cloudflare Access + authentik' : 'authentik') : auth.provider === 'cloudflare-access' ? 'Cloudflare Access' : 'none', auth.provider === 'none' ? 'warn' : 'ok')),
          list(auth.notes), arr(auth.actions).length ? U.gateSpan('advanced', list(auth.actions, (x) => `${x.kind} ${x.object} ${x.name}`)) : null),
        h('div', null, h('h3', null, 'Hostname and publication'), h('p', null, h('strong', { class: 'mono' }, r.hostname), ' ', plainChip(pub.exposure === 'public' ? 'public' : 'local only', pub.exposure === 'public' ? 'warn' : 'neutral')),
          list(pub.actions, (x) => `${x.summary}${x.overwrite ? ' (overwrites an existing record)' : ''}`), list(pub.notes)),
        h('div', null, h('h3', null, 'If something fails'), list(r.rollback))),
      gate('expert', arr(r.traefik && r.traefik.changes).map((ch) => h('div', null, h('p', { class: 'mono small' }, `${ch.action}: ${ch.file}`), U.diffBlock(ch.diff)))),
      gate('expert', technical([JSON.stringify(r, null, 2)], 'Review (JSON)')),
      overwrites,
      ack ? h('label', { class: 'check callout warn' }, ack, h('span', null, 'Save the route although the backend did not answer correctly from Traefik\'s network (it is not marked healthy).')) : null,
      r.canApply ? h('div', { class: 'actions' }, h('label', { class: 'check' }, reviewed, h('span', null, 'I reviewed what DTC will create, modify and leave untouched.')), apply) : h('p', { class: 'muted' }, 'Fix the points above and review again.')));
    reviewed.addEventListener('change', sync); if (ack) ack.addEventListener('change', sync); host.querySelectorAll('.add-overwrite').forEach((b) => b.addEventListener('change', sync));
    const t = document.getElementById('add-review-title'); if (t) t.focus();
  }

  // --- Completion ---------------------------------------------------------------------------------------------------------
  function renderResult(host) {
    const r = S.result;
    if (!r.ok) {
      fill(host, h('section', { class: 'card', 'aria-labelledby': 'add-done-title' }, h('h2', { id: 'add-done-title', tabindex: '-1' }, 'Not added'),
        h('div', { class: 'callout err' }, h('p', null, r.message)),
        h('ul', { class: 'checks' }, arr(r.journal && r.journal.stages).map((s) => checkItem(s.status === 'passed' ? 'ok' : s.status === 'failed' ? 'err' : 'neutral', s.stage, s.message)))));
      document.getElementById('add-done-title').focus();
      return;
    }
    fill(host, statusCard(r.status, 'add-done-title', `${r.status.name} is in DTC`));
    document.getElementById('add-done-title').focus();
  }

  function statusCard(st, titleId, title) {
    const hl = st.health || { problems: [] };
    const be = st.backend || {};
    const init = st.initialization;
    const initHost = h('div', { id: 'add-init-host', 'aria-live': 'polite' });
    const card = h('section', { class: 'card add-done', 'aria-labelledby': titleId },
      h('h2', { id: titleId, tabindex: '-1' }, title),
      h('p', null, h('a', { href: st.url, target: '_blank', rel: 'noopener noreferrer', class: 'mono', 'data-link': 'app' }, st.url)),
      h('div', { class: 'actions' },
        h('a', { class: 'btn primary', href: st.url, target: '_blank', rel: 'noopener noreferrer', 'data-action': 'open' }, icon('external'), 'Open'),
        st.authentikUrl ? h('a', { class: 'btn', href: st.authentikUrl, target: '_blank', rel: 'noopener noreferrer', 'data-action': 'authentik' }, icon('lock'), 'authentik') : null,
        h('a', { class: 'btn', href: '#applications' }, 'Applications')),
      h('div', { class: 'chips' },
        plainChip(`Backend: ${be.state === 'ok' || be.state === 'auth' ? 'reachable' : be.state || 'unknown'}`, be.state === 'ok' || be.state === 'auth' ? 'ok' : be.state === 'stopped' || be.state === 'failed' ? 'err' : 'warn'),
        plainChip(`Route: ${st.router}`, st.router === 'enabled' ? 'ok' : 'warn'),
        plainChip(`Sign-in: ${(st.authentication || {}).label || 'none'}${(st.authentication || {}).challenge === 'auth' ? ' (verified)' : ''}`, (st.authentication || {}).mode === 'none' ? 'neutral' : (st.authentication || {}).challenge === 'auth' ? 'ok' : 'warn'),
        plainChip(st.publication && st.publication.published ? 'Published' : 'Local only', st.publication && st.publication.published ? 'info' : 'neutral'),
        init ? plainChip(`First-run: ${init.state}`, ['initialized', 'already-initialized'].includes(init.state) ? 'ok' : init.state === 'manual' ? 'neutral' : 'warn') : null),
      hl.healthy ? h('p', { class: 'callout ok' }, 'Healthy: the backend answers and the route is loaded' + ((st.authentication || {}).mode === 'none' ? '.' : '; the sign-in is in front of it.')) :
        h('ul', { class: 'checks', 'data-problems': '' }, arr(hl.problems).map((p) => checkItem(p.kind === 'initialization' ? 'warn' : 'err', `${p.title} (${p.kind})`, p.detail))),
      arr(st.manual).length ? h('div', null, h('h3', null, 'Still to do by hand'), list(st.manual)) : null,
      init && init.kind === 'automated' ? initHost : null);
    if (init && init.kind === 'automated' && st.container && st.container.name) initPanel(initHost, st.container.name, init);
    return card;
  }

  // First-run setup panel (also used on the Applications page): plan -> apply; the generated password only on "Show".
  function initPanel(host, container, known) {
    const out = h('div', { 'aria-live': 'polite' });
    const show = h('button', { type: 'button', class: 'btn', 'data-action': 'init-show', onclick: (e) => withBusy(e.currentTarget, async () => {
      const c = await api('POST', '/api/initialization/credential', { container, confirm: true });
      const pw = h('input', { type: 'password', readonly: true, value: c.password, id: `init-pw-${container}`, 'aria-label': 'Generated password', autocomplete: 'off', class: 'mono' });
      const toggle = h('button', { type: 'button', class: 'btn', onclick: () => { pw.type = pw.type === 'password' ? 'text' : 'password'; } }, 'Show / hide');
      const copy = h('button', { type: 'button', class: 'btn', onclick: async () => { try { await navigator.clipboard.writeText(pw.value); toast('Copied.'); } catch (x) { toast('Copy is not available; use Show and copy it by hand.', true); } } }, 'Copy');
      fill(out, h('div', { class: 'card inset' }, kv([['User', c.user]]), h('div', { class: 'actions' }, pw, toggle, copy), h('p', { class: 'small muted' }, c.note)));
    }) }, 'Show administrator password…');
    const run = h('button', { type: 'button', class: 'btn primary', 'data-action': 'init-plan', onclick: (e) => withBusy(e.currentTarget, async () => {
      const p = await api('POST', '/api/initialization/plan', { container });
      const go = h('button', { type: 'button', class: 'btn primary', disabled: !p.canApply, 'data-action': 'init-apply', onclick: (ev) => withBusy(ev.currentTarget, async () => {
        const r = await api('POST', '/api/initialization/apply', { planId: p.planId, confirm: true });
        fill(out, h('p', null, plainChip(r.state, r.ok ? 'ok' : 'warn')), h('ul', { class: 'checks' }, arr(r.steps).map((s) => checkItem(s.status === 'done' ? 'ok' : s.status === 'skipped' ? 'neutral' : s.status === 'planned' ? 'neutral' : 'err', s.id, s.message))));
        toast(r.ok ? 'First-run setup complete.' : 'First-run setup did not complete; run it again to continue.', !r.ok);
      }) }, 'Run first-run setup');
      fill(out, h('p', null, `${p.application || ''}: `, plainChip(p.state, 'neutral')), p.summary ? h('p', { class: 'small' }, p.summary) : null,
        h('ul', { class: 'checks' }, arr(p.steps).map((s) => checkItem(s.status === 'done' ? 'ok' : s.status === 'failed' || s.status === 'blocked' ? 'err' : 'neutral', s.id, s.message))),
        arr(p.docs).length ? h('p', { class: 'small' }, 'Follows: ', arr(p.docs).map((d, i) => [i ? ' · ' : '', h('a', { href: d.url, target: '_blank', rel: 'noopener noreferrer' }, d.title)])) : null,
        p.canApply ? h('div', { class: 'actions' }, go) : h('p', { class: 'small muted' }, p.state === 'already-initialized' ? 'Already initialized outside DTC: nothing will be changed.' : 'Nothing to run.'));
    }) }, 'First-run setup…');
    fill(host, h('div', { class: 'card inset', 'data-init': container }, h('h3', null, 'First-run setup'),
      known ? h('p', { class: 'small' }, `${known.application}: `, plainChip(known.state, ['initialized', 'already-initialized'].includes(known.state) ? 'ok' : 'warn')) : null,
      h('div', { class: 'actions' }, run, known && known.state === 'initialized' ? show : null), out));
  }

  window.TPMOnboarding = { initPanel, statusCard };
})();

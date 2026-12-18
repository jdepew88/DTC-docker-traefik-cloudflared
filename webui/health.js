'use strict';
// Health layers on the Overview (GET /api/health, lib\AppStatus.psm1): a compact Core infrastructure card - the only
// thing that decides whether DTC is healthy - and a separate Applications card where stopped is a neutral, normal state.
// Lifecycle controls appear only for applications DTC manages; others are read-only with an explanation. Nothing here
// starts an application by itself: Start is always a click.
(() => {
  const U = window.TPMUI; const L = window.TPMLogic; const P = window.TPMPages;
  const { arr, h, fill, clear, icon, plainChip, toast, api, withBusy, checkItem, technical } = U;
  const view = { filter: 'all', q: '', qt: 0, open: {}, resources: null, health: {}, logs: {} };
  try { view.filter = U.store('tpm.health.filter') || 'all'; } catch (e) { view.filter = 'all'; }
  if (!L.APP_FILTERS.some(([k]) => k === view.filter)) view.filter = 'all';

  const toneChip = (st) => h('span', { class: `chip ${st.tone || 'neutral'}` }, icon({ ok: 'check-double', live: 'check', err: 'x', warn: 'alert', info: 'clock' }[st.tone] || 'minus'), st.label);
  const when = (t) => (t ? String(t).replace('T', ' ').replace(/\.\d+Z?$/, '').replace(/Z$/, ' UTC') : '');

  function coreCard(d) {
    const c = d.core || {};
    const head = L.coreHeadline(c);
    return h('section', { class: 'card health-core', 'aria-labelledby': 'health-core-title' },
      h('div', { class: 'card-head' }, h('h2', { id: 'health-core-title' }, 'Core infrastructure'), h('span', { class: 'grow' }), h('span', { class: `chip ${head.tone}`, 'data-core-state': c.state || '' }, head.label)),
      h('p', { class: 'small muted' }, 'What DTC itself needs. Stopped applications never change this status.'),
      h('ul', { class: 'checks health-core-list' }, arr(c.components).map((x) => checkItem(x.tone === 'live' ? 'ok' : x.tone, x.label, x.detail))),
      arr(d.subsystems).length ? h('div', null, h('h3', { class: 'small-head' }, 'Optional subsystems'),
        h('ul', { class: 'checks' }, arr(d.subsystems).map((s) => checkItem(s.tone === 'live' ? 'ok' : s.tone, s.label, `${s.detail} ${s.impact || ''}`.trim())))) : null);
  }

  function filterBar(d, rerender) {
    const counts = L.appFilterCounts(d.applications);
    return h('div', { class: 'app-filters', role: 'group', 'aria-label': 'Filter applications' }, L.APP_FILTERS.map(([k, label]) =>
      h('button', { type: 'button', class: `filter-btn ${k}`, 'aria-pressed': view.filter === k ? 'true' : 'false', 'data-filter': k,
        onclick: () => { view.filter = k; try { U.store('tpm.health.filter', k); } catch (e) { /* storage unavailable */ } rerender(); } },
        h('span', { class: 'filter-count' }, String(counts[k] || 0)), ` ${label}`)));
  }

  function preferenceForm(a, reload) {
    const sel = h('select', { 'aria-label': `Expected state of ${a.name}` },
      h('option', { value: 'default' }, `Default (${L.PREFERENCE_LABELS[a.preferenceDefault] || a.preferenceDefault})`),
      Object.entries(L.PREFERENCE_LABELS).map(([k, label]) => h('option', { value: k }, label)));
    sel.value = a.preference === a.preferenceDefault ? 'default' : a.preference;
    return h('div', { class: 'pref-row' }, h('label', null, h('span', { class: 'small' }, 'Expected state '), sel),
      h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => {
        try { await api('POST', '/api/apps/preference', { id: a.id, preference: sel.value }); toast(`${a.name}: expected state saved`); reload(true); } catch (x) { toast(x.message, true); }
      }) }, 'Save'),
      h('p', { class: 'small muted' }, 'Only changes how DTC reports this application. It never starts, stops or restarts it, and Docker restart policies stay as they are.'));
  }

  async function lifecycle(a, verb, label, reload) {
    if (verb !== 'start') {
      const ok = await U.confirmDialog({ title: `${label} ${a.name}`, okText: label, body: [verb === 'stop' ? 'The application stops until you start it again. Its containers, images, volumes, configuration and data are kept.' : 'The application restarts; it is unavailable for a moment.'] });
      if (!ok) return;
    }
    const send = (extra) => api('POST', '/api/apps/action', { project: a.project, action: verb, confirm: true, ...extra });
    try {
      let r;
      try { r = await send({}); } catch (x) {
        if (x.status === 409 && x.data && x.data.needsConfirmDependents) {
          const again = await U.confirmDialog({ title: `${a.name} is a shared dependency`, okText: `${label} anyway`, danger: true, body: [x.message] });
          if (!again) return;
          r = await send({ confirmDependents: true });
        } else throw x;
      }
      toast(r.ok ? `${a.name}: ${verb} done` : `${a.name}: ${verb} failed`, !r.ok);
    } catch (x) { toast(x.message, true); }
    reload(true);
  }

  // One application: a compact line (name, runtime state, ownership, hostnames, Open, Configure Security) and details
  // with everything else. opts.registryFor(a) joins the ownership registry (GET /api/applications);
  // opts.registryActions(reg, out, reload) adds the drift, repair, integration and observation actions it permits.
  const linkMenu = (label, ic, items, cls) => (items.length === 1
    ? h('a', { class: `btn small ${cls || ''}`.trim(), href: items[0].href, target: items[0].external ? '_blank' : null, rel: items[0].external ? 'noopener noreferrer' : null, title: items[0].title || null }, icon(ic), label)
    : h('details', { class: 'menu' }, h('summary', { class: `btn small ${cls || ''}`.trim() }, icon(ic), `${label} (${items.length})`),
      h('ul', { class: 'menu-list' }, items.map((x) => h('li', null, h('a', { href: x.href, target: x.external ? '_blank' : null, rel: x.external ? 'noopener noreferrer' : null }, x.text), x.title ? h('span', { class: 'small muted' }, x.title) : null)))));
  function containerTable(a) {
    if (!arr(a.containers).length) return h('p', { class: 'small muted' }, a.kind === 'windows-host' || a.kind === 'lan' || a.kind === 'connected' ? `Runs outside Docker at ${a.address || 'its address'}.` : 'No container exists.');
    return h('div', { class: 'table-wrap' }, h('table', { class: 'table small app-containers' },
      h('thead', null, h('tr', null, ['Container', 'Image', 'State', 'Ports', 'Networks', 'Health check', 'Started', 'Stopped'].map((t) => h('th', { scope: 'col' }, t)))),
      h('tbody', null, arr(a.containers).map((c) => h('tr', null,
        h('td', { class: 'mono' }, c.name), h('td', { class: 'mono' }, c.image || ''),
        h('td', null, c.state + (c.oomKilled ? ' (out of memory)' : '') + (c.exitCode === null || c.exitCode === undefined ? '' : ` (exit ${c.exitCode})`)),
        h('td', { class: 'mono' }, arr(c.ports).length ? h('ul', { class: 'plain' }, arr(c.ports).map((p) => h('li', null, L.portText(p)))) : c.state === 'running' ? 'none exposed' : 'reported while running'),
        h('td', { class: 'mono' }, arr(c.networks).join(', ')), h('td', null, c.health), h('td', null, when(c.startedAt)), h('td', null, c.state === 'running' ? '' : when(c.finishedAt)))))));
  }
  function routesTable(a) {
    if (!arr(a.routes).length) return h('p', { class: 'small muted' }, 'No route: reached only directly (Docker networks or its own ports). Add one on Published Services.');
    return h('div', { class: 'table-wrap' }, h('table', { class: 'table small app-routes' },
      h('thead', null, h('tr', null, ['Hostname', 'Backend', 'Sign-in', 'Reach', 'Route'].map((t) => h('th', { scope: 'col' }, t)))),
      h('tbody', null, arr(a.routes).map((r) => h('tr', null,
        h('td', { class: 'mono' }, arr(r.hostnames).join(', ') || r.name),
        h('td', { class: 'mono' }, r.target ? `${r.target.protocol || 'http'}://${r.target.host}:${r.target.port}${r.target.type === 'docker' ? ' (Docker network)' : r.target.type === 'host' ? ' (this PC)' : r.target.type === 'lan' ? ' (LAN)' : ''}` : ''),
        h('td', null, L.routeAuthText(r)), h('td', null, r.publish ? 'Public (Cloudflare)' : 'Local only'),
        h('td', null, r.enabled ? h('a', { href: `#routing/${encodeURIComponent(r.name)}` }, r.name) : `${r.name} (off)`))))));
  }
  function appRow(a, reload, opts = {}) {
    const reg = opts.registryFor ? opts.registryFor(a) : null;
    const own = L.appOwnership(a, reg);
    const ctl = L.appControls(a);
    const detailId = `app-health-${a.id.replace(/[^A-Za-z0-9_-]/g, '-')}`;
    const open = !!view.open[a.id];
    const toggle = h('button', { type: 'button', class: 'icon-btn', 'aria-expanded': open ? 'true' : 'false', 'aria-controls': detailId, 'aria-label': `Details of ${a.name}`,
      onclick: () => { view.open[a.id] = !view.open[a.id]; reload(false); } }, icon(open ? 'chevron-down' : 'chevron'));
    const res = view.resources && arr(a.containers).map((c) => arr(view.resources.containers).find((x) => x.name === c.name)).filter(Boolean);
    const healthBox = h('div', { class: 'app-health-result' });
    const logsBox = h('div', { class: 'app-logs' });
    const regOut = h('div', { class: 'app-registry-out', 'aria-live': 'polite' });
    const routeName = (arr(a.routes).find((r) => r.enabled) || {}).name;
    const opens = L.appOpenTargets(a);
    const secure = L.appSecurityTargets(a);
    const hostnames = arr(a.routes).filter((r) => r.enabled).flatMap((r) => arr(r.hostnames));
    const primary = h('div', { class: 'app-primary' },
      opens.length ? linkMenu('Open', 'external', opens.map((t) => ({ href: t.url, text: t.label, title: t.note, external: true })), 'primary') : null,
      secure.length ? linkMenu('Configure security', 'lock', secure.map((t) => ({ href: t.href, text: t.label, title: t.auth }))) : null);
    const actions = h('div', { class: 'actions' },
      ctl.start ? h('button', { type: 'button', class: 'btn small primary', onclick: (e) => withBusy(e.currentTarget, () => lifecycle(a, 'start', 'Start', reload)) }, icon('play'), 'Start') : null,
      ctl.stop ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, () => lifecycle(a, 'stop', 'Stop', reload)) }, icon('pause'), 'Stop') : null,
      ctl.restart ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, () => lifecycle(a, 'restart', 'Restart', reload)) }, icon('refresh'), 'Restart') : null,
      ctl.health ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => {
        view.open[a.id] = true;
        try { view.health[a.id] = await api('POST', '/api/services/health', { name: routeName }); } catch (x) { view.health[a.id] = { error: x.message }; }
        reload(false);
      }) }, icon('pulse'), 'Check health') : null,
      ctl.logs ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => {
        view.open[a.id] = true;
        try { view.logs[a.id] = await api('GET', `/api/apps/logs?project=${encodeURIComponent(a.project)}&tail=100`); } catch (x) { view.logs[a.id] = { error: x.message }; }
        reload(false);
      }) }, icon('terminal'), 'View logs') : null,
      own.key === 'managed' && a.project ? h('a', { class: 'btn small', href: `#apps/${encodeURIComponent(a.project)}` }, icon('settings'), 'Update, back up or remove') : null,
      // One removal flow for every application DTC installed or publishes (Unpublish / Uninstall / Remove everything).
      (own.key === 'managed' || arr(a.routes).length) && window.TPMRemoval ? h('button', { type: 'button', class: 'btn small', 'data-action': 'removal', 'aria-label': `Remove ${a.name}`,
        onclick: () => window.TPMRemoval.open({ id: a.id, name: a.name }, () => reload(true), own.key === 'managed' ? 'uninstall' : 'unpublish') }, icon('trash'), 'Remove…') : null,
      reg && opts.registryActions ? opts.registryActions(reg, regOut, () => reload(true)) : null);
    const hr = view.health[a.id];
    if (hr) {
      if (hr.error) fill(healthBox, h('div', { class: 'callout err' }, h('p', null, hr.error)));
      else {
        const av = L.pathAvailabilityText(hr);
        fill(healthBox, av ? h('div', { class: `callout ${av.tone === 'neutral' ? '' : av.tone}`.trim(), role: 'status' }, h('p', null, av.text)) : null, P.healthList ? P.healthList(hr) : null);
      }
    }
    const lg = view.logs[a.id];
    if (lg) fill(logsBox, lg.error ? h('div', { class: 'callout err' }, h('p', null, lg.error)) : h('pre', { class: 'log small', tabindex: '0', 'aria-label': `Last log lines of ${a.name}` }, arr(lg.lines).join('\n') || '(no output)'));
    return h('li', { class: `app-row ${a.bucket}`, 'data-app': a.id, 'data-state': a.status.key, 'data-ownership': own.key },
      h('div', { class: 'app-row-head' },
        h('div', { class: 'app-row-title' }, h('strong', null, a.name),
          h('span', { class: 'app-row-hosts mono small' }, hostnames.length ? `${hostnames[0]}${hostnames.length > 1 ? ` +${hostnames.length - 1}` : ''}` : (a.address || ''))),
        h('div', { class: 'app-row-state' }, toneChip(a.status), plainChip(own.label, own.tone),
          a.preference !== a.preferenceDefault ? plainChip(L.PREFERENCE_LABELS[a.preference] || a.preference, 'info') : null,
          res && res.length ? plainChip(res.map((x) => x.memory).join(' + '), 'neutral') : null),
        primary, toggle),
      h('p', { class: 'small app-reason' }, a.status.reason),
      h('div', { id: detailId, class: 'app-detail', hidden: open ? null : '' },
        U.kv([
          ['Ownership', `${own.label}: ${own.text}`],
          ['Managed by', (a.management && a.management.by) || ''],
          ['Installation source', L.appSourceText(a, reg)],
          ['Compose project', a.project || (reg && reg.project) || ''],
          ['Runtime state', a.status.label],
          ['Expected state', L.PREFERENCE_LABELS[a.preference] || a.preference],
          ['Last start', when(a.lastStartedAt) || '(unknown)'],
          ['Last stop', when(a.lastStoppedAt) || (a.status.key.startsWith('running') ? '(running)' : '(unknown)')],
          ['Exit code', a.exitCode === null || a.exitCode === undefined ? '' : String(a.exitCode)],
          ['Network', a.network ? `${arr(a.network.configured).length ? `needs ${arr(a.network.configured).join(', ')}` : 'no shared network needed'} · ${a.network.text}` : ''],
          ['Last HTTP check', hr && !hr.error ? `${when(hr.checkedAt)}: ${(L.pathAvailabilityText(hr) || {}).text || ''}` : 'Not checked in this session (stopped applications are never polled)'],
          ['Address', a.address || ''],
        ].filter(([, v]) => v !== '')),
        h('h4', { class: 'small-head' }, 'Containers'), containerTable(a),
        h('h4', { class: 'small-head' }, 'Routes'), routesTable(a),
        ctl.readOnlyReason ? h('p', { class: 'small hint' }, icon('info'), ` ${ctl.readOnlyReason}`) : null,
        actions, regOut, healthBox, logsBox, preferenceForm(a, reload),
        arr(a.status.evidence).length ? technical(arr(a.status.evidence), 'Evidence', 'advanced') : null));
  }

  function appsCard(d, reload, opts = {}) {
    const list = L.filterApps(d.applications, view.filter).filter((a) => L.appMatches(a, opts.registryFor ? opts.registryFor(a) : null, view.q));
    const counts = d.counts || {};
    const search = h('input', { type: 'search', id: 'apps-search', value: view.q || '', placeholder: 'Search name, hostname, image or project', 'aria-label': 'Search applications', autocomplete: 'off' });
    search.addEventListener('input', () => { view.q = search.value; clearTimeout(view.qt); view.qt = setTimeout(() => { reload(false); const s = document.querySelector('#apps-search'); if (s) { s.focus(); s.setSelectionRange(s.value.length, s.value.length); } }, 200); });
    return h('section', { class: 'card health-apps', 'aria-labelledby': 'health-apps-title' },
      h('div', { class: 'card-head' }, h('h2', { id: 'health-apps-title' }, 'Applications'), h('span', { class: 'grow' }),
        h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => { try { view.resources = await api('GET', '/api/health/resources'); } catch (x) { toast(x.message, true); } reload(false); }) }, icon('gauge'), view.resources ? 'Refresh memory use' : 'Show memory use'),
        h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, () => reload(true)) }, icon('refresh'), 'Refresh')),
      U.guide('intermediate', h('p', { class: 'small muted' }, 'Every application DTC installed, integrates, observes or routes to. Stopped is normal for on-demand applications and is shown in grey.')),
      counts.alerts ? h('p', { class: 'small warn' }, `${counts.alerts} application(s) marked Always running are not running.`) : null,
      h('div', { class: 'apps-toolbar' }, search, filterBar(d, () => reload(false))),
      list.length ? h('ul', { class: 'app-list' }, list.map((a) => appRow(a, reload, opts)))
        : h('p', { class: 'muted' }, arr(d.applications).length ? 'No application matches this filter or search.' : 'No application is installed yet.'),
      d.preferencesError ? h('p', { class: 'small hint warn' }, icon('alert'), ` ${d.preferencesError}`) : null);
  }

  // Renders both cards into host; reload(fresh) re-reads /api/health (fresh = skip the 15 s server cache).
  P.healthCards = async (host, ctx) => {
    let data = null;
    const render = () => { if (host.isConnected && data) fill(host, coreCard(data), appsCard(data, reload)); };
    async function reload(fresh) {
      if (fresh || !data) {
        try { data = await api('GET', `/api/health${fresh ? '?fresh=1' : ''}`); } catch (e) { if (host.isConnected) fill(host, h('div', { class: 'callout err' }, h('p', null, `Health is not available: ${e.message}`))); return null; }
      }
      render();
      return data;
    }
    if (!host.childElementCount) fill(host, h('p', { class: 'muted' }, 'Reading core infrastructure and application states…'));
    return reload(false);
  };
  // The Applications card alone, on the Applications page: the Overview shows only counts and exceptions, so starting,
  // stopping, logs and the expected state live here. openId (#applications/<id>) expands that application and scrolls to it.
  P.healthApps = async (host, ctx, openId, opts = {}) => {
    let data = null;
    const render = () => { if (host.isConnected && data) fill(host, appsCard(data, reload, opts)); };
    async function reload(fresh) {
      if (fresh || !data) {
        try { data = await api('GET', `/api/health${fresh ? '?fresh=1' : ''}`); } catch (e) { if (host.isConnected) fill(host, h('div', { class: 'callout err' }, h('p', null, `Application states are not available: ${e.message}`))); return null; }
      }
      render();
      return data;
    }
    if (openId) { view.open[openId] = true; view.filter = 'all'; }
    if (!host.childElementCount) fill(host, h('p', { class: 'muted' }, 'Reading application states…'));
    const r = await reload(false);
    if (openId && host.isConnected) {
      const row = [...host.querySelectorAll('.app-row')].find((x) => x.dataset.app === openId);
      if (row) { row.scrollIntoView({ block: 'center' }); row.classList.add('flash'); }
    }
    return r;
  };
  P.healthView = view;
})();

'use strict';
// Health layers on the Overview (GET /api/health, lib\AppStatus.psm1): a compact Core infrastructure card - the only
// thing that decides whether DTC is healthy - and a separate Applications card where stopped is a neutral, normal state.
// Lifecycle controls appear only for applications DTC manages; others are read-only with an explanation. Nothing here
// starts an application by itself: Start is always a click.
(() => {
  const U = window.TPMUI; const L = window.TPMLogic; const P = window.TPMPages;
  const { arr, h, fill, clear, icon, plainChip, toast, api, withBusy, checkItem, technical } = U;
  const view = { filter: 'all', open: {}, resources: null, health: {}, logs: {} };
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

  function containerTable(a) {
    if (!arr(a.containers).length) return h('p', { class: 'small muted' }, a.kind === 'windows-host' || a.kind === 'lan' || a.kind === 'connected' ? `Runs outside Docker at ${a.address || 'its address'}.` : 'No container exists.');
    return h('div', { class: 'table-wrap' }, h('table', { class: 'table small' },
      h('thead', null, h('tr', null, ['Container', 'State', 'Exit code', 'Health check', 'Started', 'Stopped', 'Networks'].map((t) => h('th', { scope: 'col' }, t)))),
      h('tbody', null, arr(a.containers).map((c) => h('tr', null,
        h('td', { class: 'mono' }, c.name), h('td', null, c.state + (c.oomKilled ? ' (out of memory)' : '')), h('td', null, c.exitCode === null || c.exitCode === undefined ? '' : String(c.exitCode)),
        h('td', null, c.health), h('td', null, when(c.startedAt)), h('td', null, c.state === 'running' ? '' : when(c.finishedAt)), h('td', { class: 'mono' }, arr(c.networks).join(', ')))))));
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

  function appRow(a, reload) {
    const ctl = L.appControls(a);
    const detailId = `app-health-${a.id.replace(/[^A-Za-z0-9_-]/g, '-')}`;
    const open = !!view.open[a.id];
    const toggle = h('button', { type: 'button', class: 'icon-btn', 'aria-expanded': open ? 'true' : 'false', 'aria-controls': detailId, 'aria-label': `Details of ${a.name}`,
      onclick: () => { view.open[a.id] = !view.open[a.id]; reload(false); } }, icon(open ? 'chevron-down' : 'chevron'));
    const res = view.resources && arr(a.containers).map((c) => arr(view.resources.containers).find((x) => x.name === c.name)).filter(Boolean);
    const healthBox = h('div', { class: 'app-health-result' });
    const logsBox = h('div', { class: 'app-logs' });
    const routeName = (arr(a.routes).find((r) => r.enabled) || {}).name;
    const actions = h('div', { class: 'actions' },
      ctl.start ? h('button', { type: 'button', class: 'btn small primary', onclick: (e) => withBusy(e.currentTarget, () => lifecycle(a, 'start', 'Start', reload)) }, icon('play'), 'Start') : null,
      ctl.stop ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, () => lifecycle(a, 'stop', 'Stop', reload)) }, icon('pause'), 'Stop') : null,
      ctl.restart ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, () => lifecycle(a, 'restart', 'Restart', reload)) }, icon('refresh'), 'Restart') : null,
      ctl.open ? h('a', { class: 'btn small', href: a.publicUrl || a.routeUrl || a.localUrl, target: '_blank', rel: 'noopener noreferrer' }, icon('external'), 'Open') : null,
      ctl.health ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => {
        view.open[a.id] = true;
        try { view.health[a.id] = await api('POST', '/api/services/health', { name: routeName }); } catch (x) { view.health[a.id] = { error: x.message }; }
        reload(false);
      }) }, icon('pulse'), 'Check health') : null,
      ctl.logs ? h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => {
        view.open[a.id] = true;
        try { view.logs[a.id] = await api('GET', `/api/apps/logs?project=${encodeURIComponent(a.project)}&tail=100`); } catch (x) { view.logs[a.id] = { error: x.message }; }
        reload(false);
      }) }, icon('terminal'), 'View logs') : null);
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
    return h('li', { class: `app-row ${a.bucket}`, 'data-app': a.id, 'data-state': a.status.key },
      h('div', { class: 'app-row-head' },
        h('div', { class: 'app-row-title' }, h('strong', null, a.name), h('span', { class: 'small muted' }, ` ${L.APP_KIND_LABELS[a.kind] || a.kind}`)),
        h('div', { class: 'app-row-state' }, toneChip(a.status), a.preference !== a.preferenceDefault ? plainChip(L.PREFERENCE_LABELS[a.preference] || a.preference, 'info') : null,
          res && res.length ? plainChip(res.map((x) => x.memory).join(' + '), 'neutral') : null, toggle)),
      h('p', { class: 'small app-reason' }, a.status.reason),
      h('div', { id: detailId, class: 'app-detail', hidden: open ? null : '' },
        U.kv([
          ['Runtime state', a.status.label],
          ['Expected state', L.PREFERENCE_LABELS[a.preference] || a.preference],
          ['Managed by', (a.management && a.management.by) || ''],
          ['Last start', when(a.lastStartedAt) || '(unknown)'],
          ['Last stop', when(a.lastStoppedAt) || (a.status.key.startsWith('running') ? '(running)' : '(unknown)')],
          ['Exit code', a.exitCode === null || a.exitCode === undefined ? '' : String(a.exitCode)],
          ['Network', a.network ? `${arr(a.network.configured).length ? `needs ${arr(a.network.configured).join(', ')}` : 'no shared network needed'} · ${a.network.text}` : ''],
          ['Last HTTP check', hr && !hr.error ? `${when(hr.checkedAt)}: ${(L.pathAvailabilityText(hr) || {}).text || ''}` : 'Not checked in this session (stopped applications are never polled)'],
          ['Direct address', a.localUrl || a.address || ''],
          ['Public address', a.publicUrl || '(not published)'],
        ].filter(([, v]) => v !== '')),
        containerTable(a),
        ctl.readOnlyReason ? h('p', { class: 'small hint' }, icon('info'), ` ${ctl.readOnlyReason}`) : null,
        actions, healthBox, logsBox, preferenceForm(a, reload),
        arr(a.status.evidence).length ? technical(arr(a.status.evidence), 'Evidence', 'advanced') : null));
  }

  function appsCard(d, reload) {
    const list = L.filterApps(d.applications, view.filter);
    const counts = d.counts || {};
    return h('section', { class: 'card health-apps', 'aria-labelledby': 'health-apps-title' },
      h('div', { class: 'card-head' }, h('h2', { id: 'health-apps-title' }, 'Applications'), h('span', { class: 'grow' }),
        h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, async () => { try { view.resources = await api('GET', '/api/health/resources'); } catch (x) { toast(x.message, true); } reload(false); }) }, icon('gauge'), view.resources ? 'Refresh memory use' : 'Show memory use'),
        h('button', { type: 'button', class: 'btn small', onclick: (e) => withBusy(e.currentTarget, () => reload(true)) }, icon('refresh'), 'Refresh')),
      h('p', { class: 'small muted' }, `Installed applications DTC knows about. Stopped is normal for on-demand applications and is shown in grey. ${counts.alerts ? `${counts.alerts} application(s) marked Always running are not running.` : ''}`.trim()),
      filterBar(d, () => reload(false)),
      list.length ? h('ul', { class: 'app-list' }, list.map((a) => appRow(a, reload)))
        : h('p', { class: 'muted' }, arr(d.applications).length ? 'No application matches this filter.' : 'No application is installed yet.'),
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
  P.healthApps = async (host, ctx, openId) => {
    let data = null;
    const render = () => { if (host.isConnected && data) fill(host, appsCard(data, reload)); };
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

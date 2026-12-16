'use strict';
// Overview: one page for the deployment. One health model decides the status (the core of GET /api/health); the
// three foundations (Docker, Traefik, cloudflared) and the key figures come from it and from /api/overview; the
// request flow (webui\explorer.js) is a section of this page, so #explorer and #explorer/<component> open the Overview
// at the diagram. Applications are counted here; starting, stopping and managing them happens on Applications.
// The three requests share one status reading on the server (Get-StatusData memo).
(() => {
  const L = window.TPMLogic;
  const U = window.TPMUI;
  const { $, arr, h, fill, icon, toast, api, withBusy, checkItem, technical } = U;
  const P = (window.TPMPages = window.TPMPages || {});

  const BRAND = { docker: ['docker', 'box'], traefik: ['traefikproxy', 'route'], cloudflared: ['cloudflare', 'tunnel'] };
  const TARGET_TEXT = { services: 'Published Services', cloudflare: 'Cloudflare', diagnostics: 'Diagnostics', identity: 'Identity & Access', applications: 'Applications', add: 'Add application', dashboard: 'Traefik' };
  const cfReady = (s) => !!(s && s.cloudflare && s.cloudflare.tokenStored && s.cloudflare.tokenReadable && s.cloudflare.accountId && s.cloudflare.tunnelId);
  const head = (...actions) => h('div', { class: 'page-head' },
    h('div', null, h('div', { class: 'eyebrow' }, 'Manage'), h('h1', null, 'Overview'), h('p', null, 'The health of this deployment, what needs attention, and how requests reach your applications.')),
    actions.length ? h('div', { class: 'actions' }, actions) : null);

  // Shows a component of the request flow in place (no navigation), then scrolls to it.
  function showComponent(e, id) {
    if (e) e.preventDefault();
    const flow = $('#overview-flow');
    if (P.explorerSelect && P.explorerModel && P.explorerModel()) P.explorerSelect(id);
    if (flow) flow.scrollIntoView({ block: 'start', behavior: 'smooth' });
  }

  function statusBar(health) {
    const core = (health && health.core) || null;
    const hl = L.coreHeadline(core);
    return h('section', { class: `overview-status ${hl.tone}`, 'aria-labelledby': 'ov-status-title', 'data-core-state': core ? core.state : '' },
      h('div', { class: 'ov-status-main' }, h('span', { class: `dot ${hl.tone}`, 'aria-hidden': 'true' }),
        h('h2', { id: 'ov-status-title' }, 'Deployment: ', h('span', { class: 'ov-status-label' }, core ? hl.label : 'Reading…'))),
      core ? h('p', { class: 'small' }, core.summary) : null,
      health ? h('p', { class: 'small muted' }, `Checked ${String(health.checkedAt || '').replace('T', ' ')}.`, h('span', { 'data-max-level': 'intermediate' }, ' Applications never change this status: a stopped application is a normal state.')) : null);
  }

  function foundationCard(c) {
    const [brand, ic] = BRAND[c.id];
    return h('section', { class: `card fd-card ${c.tone}`, 'data-foundation': c.id, 'data-tone': c.tone, 'aria-labelledby': `fd-${c.id}` },
      h('div', { class: 'fd-head' }, h('span', { class: 'xp-icon' }, P.explorerBrand ? P.explorerBrand(brand, ic) : icon(ic)),
        h('h3', { id: `fd-${c.id}` }, c.title), h('span', { class: `chip ${c.tone}` }, c.label)),
      h('dl', { class: 'fd-lines' }, c.lines.map(([k, v]) => h('div', null, h('dt', null, k), h('dd', null, v)))),
      c.supporting.length ? h('div', { class: 'fd-support' }, c.supporting.map((s) => h('p', { 'data-supporting': s.id },
        h('span', { class: `dot ${s.tone}`, 'aria-hidden': 'true' }), h('strong', null, s.label), ` ${s.detail}`, h('span', { class: 'small muted fd-role' }, s.role)))) : null,
      h('a', { class: 'small fd-more', href: `#explorer/${c.id}`, onclick: (e) => showComponent(e, c.id) }, `${c.title} in the request flow`));
  }

  function figures(health, o) {
    const f = L.overviewFigures(health, o);
    const fig = (id, label, ic, x, link) => h('div', { class: `figure ${x.tone || ''}`.trim(), 'data-figure': id },
      h('span', { class: 'figure-label' }, icon(ic), label), h('span', { class: 'figure-value' }, x.value), x.sub ? h('span', { class: 'figure-sub' }, x.sub) : null, link || null);
    return h('div', { class: 'figures', role: 'group', 'aria-label': 'Key figures' },
      fig('domains', 'Authorized domains', 'globe', f.domains),
      fig('services', 'Published services', 'list', f.services, h('a', { class: 'small', href: '#services' }, 'Published Services')),
      fig('apps', 'Applications', 'box', f.apps, h('a', { class: 'small', href: '#applications' }, f.apps.problem ? 'See what needs attention' : 'Manage applications')));
  }

  function attention(items, ctx, o) {
    if (!items.length) return null;
    const link = (x) => {
      if (x.action === 'verify') return null; // the one Verify end to end button is in the page head
      if (x.action === 'upgrade') return h('button', { type: 'button', class: 'link-btn', onclick: () => P.previewUpgrade && P.previewUpgrade(ctx, o.path, null) }, 'Preview the upgrade');
      if (!x.target) return null;
      const page = x.target.split('/')[0];
      return h('a', { href: `#${x.target}` }, x.app ? 'Open in Applications' : TARGET_TEXT[page] || page);
    };
    return h('section', { class: 'card ov-attention', 'aria-labelledby': 'ov-attention-title' }, h('h2', { id: 'ov-attention-title' }, 'Needs attention'),
      h('ul', { class: 'checks' }, items.map((x) => {
        const li = checkItem(x.tone === 'info' ? 'neutral' : x.tone, x.text);
        li.dataset.attention = x.id;
        const l = link(x); if (l) li.append(h('span', { class: 'ov-attention-link' }, l));
        return li;
      })));
  }

  async function verify(btn, ctx) {
    if (!P.runVerify) return;
    await withBusy(btn, async () => {
      await P.runVerify(ctx);
      const box = $('#overview-verify');
      if (box && P.renderVerification) { fill(box, P.renderVerification(ctx, ctx.state.verify)); const d = box.closest('details'); if (d) d.open = true; }
      render(ctx);
    });
  }

  // --- Page ------------------------------------------------------------------------------------------------------------
  const data = { o: null, health: null, infra: null };
  let mainRef = null;

  // Re-draws the status parts from what has arrived so far; the request-flow section keeps its own state.
  function render(ctx) {
    const main = mainRef;
    if (!main || !main.isConnected || !data.o) return;
    const { o, health, infra } = data;
    const s = ctx.state;
    const parts = $('#overview-parts', main);
    if (!parts) return;
    const cards = health ? L.foundationCards(health, o, infra) : null;
    const items = health ? L.attentionItems(health, o, { verified: !!s.verify, cloudflareReady: cfReady(s.setup || o.status) }) : [];
    const manager = infra && arr(infra.containerManagers)[0];
    const dash = o.dashboard || {};
    fill(parts,
      statusBar(health),
      h('div', { class: 'foundation', role: 'group', 'aria-label': 'Infrastructure foundation' },
        cards ? cards.map(foundationCard) : h('p', { class: 'muted' }, 'Reading Docker, Traefik and cloudflared…')),
      figures(health, o),
      attention(items, ctx, o),
      h('div', { class: 'quick-actions', role: 'group', 'aria-label': 'Quick actions' },
        h('a', { class: 'btn', href: '#add' }, icon('plus'), 'Add application'),
        h('a', { class: 'btn', href: '#add/discover' }, icon('globe'), 'Publish service'),
        h('a', { class: 'btn', href: dash.localUrl, target: '_blank', rel: 'noopener noreferrer' }, icon('gauge'), 'Open Traefik dashboard'),
        manager ? h('a', { class: 'btn', href: manager.url, target: '_blank', rel: 'noopener noreferrer' }, icon('box'), `Open ${manager.kind === 'portainer' ? 'Portainer' : manager.kind === 'arcane' ? 'Arcane' : manager.kind}`) : null));
  }

  P.overview = async (main, ctx, opts = {}) => {
    const s = ctx.state;
    mainRef = main;
    fill(main, head(), h('p', { class: 'muted' }, 'Loading…'));
    const o = s.overview = await api('GET', '/api/overview');
    if (mainRef !== main || !main.isConnected) return;
    if (!o.installed) {
      fill(main, head(), h('div', { class: 'callout warn' }, h('p', null, 'The overview is available after the installation. '), h('div', { class: 'actions' }, h('button', { type: 'button', class: 'btn', onclick: () => ctx.navigate('setup') }, 'Go to the setup journey'))));
      return;
    }
    data.o = o;
    if (data.health && data.health.installed === false) data.health = null;
    const verifyBox = h('div', { id: 'overview-verify' }, s.verify && P.renderVerification ? P.renderVerification(ctx, s.verify) : h('p', { class: 'muted small' }, 'Not verified in this session. Verify end to end checks each component on its own: containers, tunnel, local dashboard, routing, DNS and Access.'));
    const flowHost = h('section', { class: 'card xp-section', id: 'overview-flow', 'aria-labelledby': 'xp-title' });
    fill(main,
      head(h('button', { type: 'button', class: 'btn', onclick: (e) => withBusy(e.currentTarget, () => P.overview(main, ctx, { fresh: true })) }, icon('refresh'), 'Refresh'),
        h('button', { type: 'button', class: 'btn primary', id: 'ov-verify', onclick: (e) => verify(e.currentTarget, ctx) }, icon('pulse'), 'Verify end to end')),
      h('div', { id: 'overview-parts' }),
      flowHost,
      h('details', { class: 'card more ov-verification', open: s.verify ? true : null }, h('summary', null, h('h2', null, 'Verification results')), verifyBox),
      h('details', { class: 'card more ov-recent' }, h('summary', null, h('h2', null, `Recent changes${o.recent.length ? ` (${o.recent.length})` : ''}`)),
        o.recent.length ? h('ul', { class: 'checks' }, o.recent.map((line) => {
          const m = /^(\S+)\s+(\S+)\s*(.*)$/.exec(line) || [line, '', line, ''];
          return h('li', null, h('span', { class: 'ci neutral' }, icon('clock')), h('span', null, h('strong', null, m[2]), h('span', { class: 'msg' }, m[3]), h('span', { class: 'why' }, m[1].replace('T', ' '))));
        })) : h('p', { class: 'muted' }, 'No changes recorded yet.')),
      technical([JSON.stringify(o, null, 2)], 'Raw overview data', 'expert'));
    render(ctx);
    // Health decides the status; the infrastructure model adds routes and the diagram. Both arrive after the page.
    try { data.health = await api('GET', `/api/health${opts.fresh ? '?fresh=1' : ''}`); } catch (e) { data.health = null; toast(`Health is not available: ${e.message}`, true); }
    if (mainRef !== main || !main.isConnected) return; // the user moved on: a newer render owns the page
    render(ctx);
    if (opts.explorer && flowHost.isConnected) flowHost.scrollIntoView({ block: 'start' });
    data.infra = P.explorerSection ? await P.explorerSection(flowHost, ctx, opts.select || '') : null;
    render(ctx);
    if (opts.explorer && flowHost.isConnected) {
      const t = opts.select ? $('#xp-detail-title') : null;
      (t && window.matchMedia('(max-width: 960px)').matches ? t : flowHost).scrollIntoView({ block: 'start' });
    }
    if (opts.check) await verify($('#ov-verify'), ctx);
  };

  // #explorer, #explorer/<component> and #explorer/check: the Overview, at its request flow.
  P.explorer = (main, ctx, sub) => P.overview(main, ctx, { explorer: true, select: sub && sub !== 'check' ? sub : '', check: sub === 'check' });
})();

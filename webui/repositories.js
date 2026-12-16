'use strict';
// External repositories (GET /api/repositories, /api/repositories/linuxserver*) and application bundles
// (GET /api/catalog/bundles, POST /api/catalog/bundles/plan). Browsing, refreshing and previewing read metadata only:
// nothing is pulled, no folder is created. Importing creates a New app draft (POST /api/provision/import) that is
// reviewed, planned and approved like every other source; a bundle only plans, each app is installed on its own.
(() => {
  const L = window.TPMLogic;
  const U = window.TPMUI;
  const { arr, h, clear, fill, icon, plainChip, toast, api, withBusy, field, gate, kv, technical, checkItem } = U;
  const P = (window.TPMPages = window.TPMPages || {});
  const head = (eyebrow, title, text, ...actions) => h('div', { class: 'page-head' },
    h('div', null, h('div', { class: 'eyebrow' }, eyebrow), h('h1', null, title), text ? h('p', null, text) : null),
    actions.length ? h('div', { class: 'actions' }, actions) : null);
  const ext = (url, text, label) => (url ? h('a', { class: 'btn ghost', href: url, target: '_blank', rel: 'noopener noreferrer', 'aria-label': label || text }, text, ' ', icon('external')) : null);
  const CAP = { search: 'Search', browse: 'Browse', resolveUrl: 'Resolve links', metadata: 'Metadata', templates: 'Deployment template', validate: 'Validate', versions: 'Versions', preview: 'Preview', refresh: 'Refresh' };
  const capTone = { yes: 'ok', partial: 'warn', no: 'neutral' };
  const mb = (n) => (n >= 1024 ? `${(n / 1024).toFixed(1)} GB` : `${n} MB`);
  const when = (iso) => { if (!iso) return 'never'; const d = new Date(iso); return Number.isNaN(d.getTime()) ? iso : d.toLocaleString(); };

  async function importLink(btn, url) {
    await withBusy(btn, async () => {
      try { const d = await api('POST', '/api/provision/import', { url }); toast(d.reused ? 'This source was imported before: opening its draft.' : 'Draft created: review it before anything is installed.'); location.hash = `#provision/${d.draftId}`; } catch (x) { toast(x.message, true); }
    });
  }

  // --- External repositories --------------------------------------------------------------------------------------------
  const rs = { q: '', category: '', deprecated: false };
  P.repositories = async (main, ctx) => {
    fill(main, head('Apps', 'External repositories', 'Loading…'));
    const data = await api('GET', '/api/repositories');
    const ls = data.linuxserver;
    const statusHost = h('div', { id: 'ls-status' });
    const results = h('div', { class: 'cat-grid', id: 'ls-results', 'aria-live': 'polite' });
    const q = h('input', { type: 'search', id: 'ls-q', value: rs.q, placeholder: 'Search LinuxServer.io images', autocomplete: 'off' });
    const sec = h('select', { id: 'ls-section' }, [['', 'All sections'], ['infrastructure', 'Infrastructure'], ['identity', 'Networking and remote access'], ['media', 'Media'], ['downloading', 'Downloading'], ['storage', 'Storage and productivity'], ['development', 'Development'], ['household', 'Household']]
      .map(([k, v]) => h('option', { value: k, selected: rs.category === k }, v)));
    const dep = h('input', { type: 'checkbox', id: 'ls-deprecated', checked: rs.deprecated });
    let timer = 0;
    const search = async () => {
      const qs = new URLSearchParams({ q: rs.q, category: rs.category, deprecated: rs.deprecated ? '1' : '0' });
      try {
        const r = await api('GET', `/api/repositories/linuxserver?${qs}`);
        drawStatus(r);
        if (!r.available) { fill(results, h('p', { class: 'empty' }, r.enabled ? 'The LinuxServer.io index has not been downloaded yet. Refresh it (metadata only, about 450 KB).' : 'The LinuxServer.io repository is turned off.')); return; }
        const list = arr(r.images);
        if (!list.length) { fill(results, h('p', { class: 'empty' }, 'No image matches.')); return; }
        fill(results, list.slice(0, 60).map((i) => imageCard(i)), list.length > 60 ? h('p', { class: 'small muted' }, `${list.length - 60} more: refine the search.`) : null);
      } catch (x) { fill(results, h('div', { class: 'callout err' }, h('p', null, x.message))); }
    };
    q.addEventListener('input', () => { rs.q = q.value.trim(); clearTimeout(timer); timer = setTimeout(search, 250); });
    sec.addEventListener('change', () => { rs.category = sec.value; search(); });
    dep.addEventListener('change', () => { rs.deprecated = dep.checked; search(); });
    function drawStatus(r) {
      fill(statusHost, h('div', { class: 'chips' },
        r.available ? plainChip(`${r.total} images cached`, 'ok') : plainChip('Not downloaded yet', 'warn'),
        r.available ? plainChip(`Refreshed ${when(r.fetchedAt)}`, r.stale ? 'warn' : 'neutral') : null,
        r.stale && r.available ? h('span', { class: 'chip plain warn', 'data-stale': 'true' }, 'Stale: older than the cache lifetime') : null,
        r.lastError ? h('span', { class: 'chip plain err', title: r.lastError }, 'Last refresh failed: showing the cached index') : null));
    }
    const hours = h('input', { type: 'number', id: 'ls-hours', min: '1', max: '720', value: String(ls.cacheHours), style: 'max-width:7rem' });
    const enabled = h('input', { type: 'checkbox', id: 'ls-enabled', checked: ls.enabled });
    const link = h('input', { type: 'url', id: 'repo-link', placeholder: 'https://docs.linuxserver.io/images/docker-sabnzbd/', autocomplete: 'off' });
    const linkOut = h('div', { id: 'repo-link-out', 'aria-live': 'polite' });
    fill(main,
      head('Apps', 'External repositories', 'Find applications outside the DTC catalog. Metadata is read on demand and cached; nothing is pulled or installed until you import an application and approve its plan. External applications are not DTC Verified.',
        h('a', { class: 'btn', href: '#catalog' }, icon('download'), 'DTC catalog'), h('a', { class: 'btn', href: '#bundles' }, icon('list'), 'Bundles')),
      h('section', { class: 'card', id: 'repo-link-card' }, h('h2', null, 'Paste a link'),
        h('p', { class: 'small muted' }, 'LinuxServer.io documentation, GitHub, Docker Hub and lscr.io/ghcr.io links, other Docker Hub and GitHub repositories, Unraid templates and image names. If DTC has a recipe for the application, it is recommended instead.'),
        h('div', { class: 'disc-toolbar' }, field({ id: 'repo-link', label: 'Link or image', control: link }),
          h('button', { type: 'button', class: 'btn', id: 'repo-resolve', onclick: (e) => withBusy(e.currentTarget, async () => {
            try {
              const r = await api('POST', '/api/repositories/resolve', { text: link.value.trim() });
              if (!r.resolved) { fill(linkOut, h('div', { class: 'callout warn' }, h('p', null, 'Not a supported source. For a project website, find its official GitHub repository or published image.'))); return; }
              const ad = arr(data.adapters).find((a) => a.id === r.resolved.adapter) || { name: r.resolved.adapter };
              fill(linkOut, h('div', { class: 'callout info' }, h('p', null, h('strong', null, ad.name), r.resolved.reference && r.resolved.reference.name ? `: ${r.resolved.reference.name}` : ''),
                r.verified ? h('p', null, `DTC has a curated recipe for ${r.verified.name}. `, h('a', { href: r.verified.installable ? `#install/${r.verified.id}` : '#catalog' }, 'Use the DTC recipe'), ' (recommended), or import the external one anyway.') : null,
                h('div', { class: 'chips' }, Object.entries(r.capabilities || {}).map(([k, v]) => plainChip(`${CAP[k] || k}: ${v}`, capTone[v]))),
                h('div', { class: 'actions' }, h('button', { type: 'button', class: `btn${r.verified ? '' : ' primary'}`, id: 'repo-import', onclick: (ev) => importLink(ev.currentTarget, link.value.trim()) }, icon('download'), 'Import as a draft…'))));
            } catch (x) { toast(x.message, true); }
          }) }, 'Check link')), linkOut),
      h('section', { class: 'card', id: 'ls-card' },
        h('div', { class: 'card-head' }, h('h2', null, 'LinuxServer.io'), h('span', { class: 'grow' }),
          h('button', { type: 'button', class: 'btn', id: 'ls-refresh', onclick: (e) => withBusy(e.currentTarget, async () => {
            try { const r = await api('POST', '/api/repositories/refresh', { adapter: 'linuxserver' }); toast(r.ok ? `Refreshed: ${r.count} images.` : `Refresh failed: ${r.error}. The cached index is kept.`, !r.ok); search(); } catch (x) { toast(x.message, true); }
          }) }, icon('refresh'), 'Refresh index'),
          ext('https://www.linuxserver.io/our-images', 'All images', 'LinuxServer.io image list')),
        h('p', { class: 'small muted' }, 'From the documented LinuxServer.io API (api.linuxserver.io). Images follow LinuxServer.io conventions (PUID/PGID, TZ, /config); DTC turns their published parameters into a draft and asks for anything it cannot know.'),
        statusHost,
        h('div', { class: 'disc-toolbar' }, field({ id: 'ls-q', label: 'Search', control: q }), field({ id: 'ls-section', label: 'Section', control: sec }),
          h('label', { class: 'check' }, dep, ' Show deprecated images')),
        results,
        gate('advanced', h('details', { class: 'more' }, h('summary', null, 'Repository settings'),
          h('div', { class: 'disc-toolbar' }, h('label', { class: 'check' }, enabled, ' Use LinuxServer.io'), field({ id: 'ls-hours', label: 'Cache lifetime (hours)', control: hours }),
            h('button', { type: 'button', class: 'btn', id: 'ls-save', onclick: (e) => withBusy(e.currentTarget, async () => {
              try { await api('POST', '/api/repositories/settings', { linuxserver: { enabled: enabled.checked, cacheHours: Number(hours.value) } }); toast('Saved.'); search(); } catch (x) { toast(x.message, true); }
            }) }, 'Save')),
          h('p', { class: 'small muted' }, `Cache: last attempt ${when(ls.lastAttempt)}; upstream index updated ${ls.upstreamUpdated || 'unknown'}. Refreshing never pulls images.`)))),
      h('section', { class: 'card', id: 'repo-adapters' }, h('h2', null, 'Sources and what they support'),
        h('div', { class: 'table-wrap' }, h('table', { class: 'table small' },
          h('thead', null, h('tr', null, h('th', { scope: 'col' }, 'Source'), arr(data.capabilityNames).map((c) => h('th', { scope: 'col' }, CAP[c] || c)))),
          h('tbody', null, arr(data.adapters).map((a) => h('tr', { 'data-adapter': a.id }, h('th', { scope: 'row' }, a.name, h('div', { class: 'small muted' }, a.layer === 'C' ? 'DTC Verified catalog' : a.trust === 'custom' ? 'Your own input' : 'External')),
            arr(data.capabilityNames).map((c) => { const v = a.capabilities[c]; return h('td', { title: (a.notes && a.notes[c]) || '' }, plainChip(v, capTone[v])); })))))),
        h('p', { class: 'small muted' }, 'Every source produces the same reviewed draft and installs through the same engine. Hover a cell for details.')));
    search();
  };

  function imageCard(i) {
    const flags = i.flags || {};
    const previewHost = h('div', { class: 'ls-preview' });
    return h('article', { class: 'card cat-card', 'data-image': i.name, 'aria-label': i.name },
      h('div', { class: 'card-head' }, h('span', { class: 'xp-icon' }, icon('box')), h('div', null, h('h2', null, i.name), h('span', { class: 'small muted' }, `${i.category || 'Uncategorised'} · version ${i.version || 'unknown'}`))),
      h('p', null, i.description || 'No description.'),
      h('div', { class: 'chips' }, plainChip('External Repository', 'warn'), i.deprecated ? plainChip('Deprecated', 'err') : null, arr(i.architectures).map((a) => plainChip(a.replace(/^linux\//, ''))),
        flags.privileged ? plainChip('Privileged', 'err') : null, flags.hostNetwork ? plainChip('Host network', 'warn') : null, flags.devices ? plainChip('Devices', 'warn') : null, flags.caps ? plainChip('Linux capabilities', 'warn') : null),
      i.verified ? h('p', { class: 'small callout info' }, `DTC has a recipe for ${i.verified.name}. `, h('a', { href: i.verified.installable ? `#install/${i.verified.id}` : '#catalog' }, 'Use the DTC recipe')) : null,
      gate('advanced', h('p', { class: 'mono small' }, `${i.image}${arr(i.tags).length ? ` · tags: ${i.tags.map((t) => t.tag).join(', ')}` : ''}`)),
      previewHost,
      h('div', { class: 'actions' },
        h('button', { type: 'button', class: 'btn', 'data-preview': i.name, onclick: (e) => withBusy(e.currentTarget, async () => {
          if (previewHost.childNodes.length) { clear(previewHost); return; }
          try { fill(previewHost, previewBlock(await api('GET', `/api/repositories/linuxserver/preview?name=${encodeURIComponent(i.name)}`))); } catch (x) { toast(x.message, true); }
        }) }, icon('eye'), 'Preview'),
        i.deprecated ? null : h('button', { type: 'button', class: `btn${i.verified ? '' : ' primary'}`, 'data-import': i.name, onclick: (e) => importLink(e.currentTarget, i.docsUrl) }, icon('download'), 'Import…'),
        ext(i.docsUrl, 'Docs', `${i.name} LinuxServer.io documentation`), ext(i.projectUrl, 'Project', `${i.name} upstream project`), U.atLeast('advanced') ? ext(i.githubUrl, 'Source', `${i.name} container source`) : null));
  }

  function previewBlock(p) {
    const svc = Object.entries((p.compose && p.compose.services) || {})[0] || ['', {}];
    const s = svc[1];
    return h('div', { class: 'ls-preview-body' },
      arr(p.warnings).length ? h('ul', { class: 'checks' }, p.warnings.map((w) => checkItem('warn', w, ''))) : h('p', { class: 'small' }, 'No privileged access, host networking, devices or capabilities.'),
      kv([['Image', h('span', { class: 'mono small' }, s.image || '-')], ['Ports', arr(s.ports).map((x) => `${x.target}/${x.protocol}`).join(', ') || 'none'],
        ['Storage', arr(s.volumes).map((v) => v.target).join(', ') || 'none'], ['Settings', Object.keys(s.environment || {}).join(', ') || 'none']]),
      arr(p.optional).length ? h('details', { class: 'more' }, h('summary', null, `Optional settings, not added (${p.optional.length})`), h('ul', { class: 'small' }, p.optional.map((o) => h('li', null, o)))) : null,
      h('p', { class: 'small muted' }, p.note),
      gate('expert', technical([JSON.stringify(p.compose, null, 2)], 'Compose model from the published parameters')));
  }

  // --- Bundles -----------------------------------------------------------------------------------------------------------
  P.bundles = async (main, ctx) => {
    fill(main, head('Apps', 'Bundles', 'Loading…'));
    const [b, cat] = await Promise.all([api('GET', '/api/catalog/bundles'), ctx.state.catalog ? Promise.resolve(ctx.state.catalog) : api('GET', '/api/catalog')]);
    ctx.state.catalog = cat;
    const byId = {}; arr(cat.apps).forEach((a) => { byId[a.id] = a; });
    fill(main,
      head('Apps', 'Bundles', 'Groups of catalog applications for a purpose. Choose the apps you want, see the combined requirements and plan, then install each one through its own reviewed plan. A bundle never installs anything by itself.',
        h('a', { class: 'btn', href: '#catalog' }, icon('download'), 'DTC catalog')),
      h('div', { class: 'cat-grid' }, arr(b.bundles).map((x) => bundleCard(x, byId))));
  };

  function bundleCard(b, byId) {
    const boxes = arr(b.apps).map((a) => ({ id: a.id, box: h('input', { type: 'checkbox', checked: !a.optional, 'data-bundle-app': a.id }) }));
    const out = h('div', { class: 'bundle-plan', 'aria-live': 'polite' });
    return h('article', { class: 'card', 'data-bundle': b.id, 'aria-label': b.name }, h('h2', null, b.name), h('p', null, b.description),
      h('ul', { class: 'plain-list' }, boxes.map(({ id, box }) => { const a = byId[id] || { name: id }; return h('li', null, h('label', { class: 'check' }, box, ' ', a.name, ' ', a.class ? plainChip(({ verified: 'DTC Verified', recipe: 'Recipe', limited: 'Limited' })[a.class] || a.class, ({ verified: 'ok', recipe: 'info', limited: 'warn' })[a.class] || 'neutral') : null)); })),
      h('div', { class: 'actions' }, h('button', { type: 'button', class: 'btn primary', 'data-plan': b.id, onclick: (e) => withBusy(e.currentTarget, async () => {
        try { fill(out, planBlock(await api('POST', '/api/catalog/bundles/plan', { id: b.id, selected: boxes.filter((x) => x.box.checked).map((x) => x.id) }))); } catch (x) { toast(x.message, true); }
      }) }, icon('list'), 'Review plan')), out);
  }

  function planBlock(p) {
    const sel = arr(p.apps).filter((a) => a.selected);
    return h('div', null,
      kv([['Selected', `${p.totals.apps} apps`], ['Memory', `about ${mb(p.totals.memoryMB)}`], ['Disk', `about ${mb(p.totals.diskMB)} (plus image downloads)`],
        ['This PC', p.hostFit && p.hostFit.known ? `${mb(p.hostFit.freeMemoryMB)} memory and ${mb(p.hostFit.freeDiskMB)} disk free` : 'not checked']]),
      h('p', { class: 'small muted' }, p.totals.estimate),
      arr(p.warnings).length ? h('ul', { class: 'checks' }, p.warnings.map((w) => checkItem('warn', w, ''))) : null,
      arr(p.sharedImages).length ? h('p', { class: 'small' }, `Shared images (downloaded once): ${p.sharedImages.map((s) => `${s.image} (${s.apps.join(', ')})`).join('; ')}`) : null,
      h('ol', { class: 'small' }, sel.map((a) => h('li', null, h('strong', null, a.name), arr(a.dependencies).length ? ` with ${a.dependencies.join(', ')}` : '', ' ',
        a.installable ? h('a', { href: `#install/${a.id}`, 'data-install': a.id }, 'Install…') : h('span', { class: 'muted' }, 'not installable automatically')))),
      h('p', { class: 'small muted' }, p.note));
  }
})();

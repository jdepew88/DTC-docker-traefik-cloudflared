'use strict';
// App Catalog (GET /api/catalog), the installation wizard (plan -> preview -> validate -> approve -> deploy -> health ->
// publish) and the installed apps (GET /api/apps) with start / stop / restart, logs, health, updates and removal.
// Every installed app is an ordinary Compose project in its own folder; this page only drives docker compose.
(() => {
  const L = window.TPMLogic;
  const U = window.TPMUI;
  const { $, arr, h, clear, fill, icon, plainChip, chip, toast, api, withBusy, field, gate, kv, technical, checkItem } = U;
  // A long licence name is shortened on the card (full text on hover and under Details) so it cannot widen the page.
  const licenceChip = (t) => (t && t.length > 40 ? h('span', { class: 'chip neutral clip', title: t }, t) : plainChip(t));
  const P = (window.TPMPages = window.TPMPages || {});
  const brand = (id, fallback) => (P.explorerBrand ? P.explorerBrand(id.replace(/-/g, ''), fallback) : icon(fallback));
  const head = (eyebrow, title, text, ...actions) => h('div', { class: 'page-head' },
    h('div', null, h('div', { class: 'eyebrow' }, eyebrow), h('h1', null, title), text ? h('p', null, text) : null),
    actions.length ? h('div', { class: 'actions' }, actions) : null);
  const CATEGORY = { monitoring: 'Monitoring', media: 'Media', management: 'Container management', authentication: 'Sign-in and identity', networking: 'Networking', tools: 'Tools', productivity: 'Productivity', communication: 'Communication', photos: 'Photos', dashboard: 'Dashboard', updates: 'Updates',
    security: 'Security', passwords: 'Passwords', files: 'Files', development: 'Development', automation: 'Automation', games: 'Games', surveillance: 'Cameras', downloading: 'Downloading', household: 'Household' };
  // Catalog sections (GET /api/catalog .sections) and verification classes; the fallbacks keep older servers working.
  const SECTIONS = { infrastructure: 'Infrastructure and system management', identity: 'Authentication, networking and remote access', media: 'Media and entertainment', downloading: 'Downloading and media acquisition',
    storage: 'Storage, documents and productivity', development: 'Development, automation and communication', household: 'Smart home and household management' };
  const CLASSES = { verified: ['DTC Verified', 'ok', 'Installed and tested end to end on a disposable Windows Docker Desktop deployment.'], recipe: ['DTC Recipe Available', 'info', 'Curated recipe; full compatibility verification is not complete.'],
    limited: ['Limited Compatibility', 'warn', 'Needs extra configuration or host capabilities Docker Desktop does not provide.'], external: ['External Repository', 'warn', 'From an external source; reviewed before installation, not verified by DTC.'],
    custom: ['Custom Import', 'neutral', 'Your own configuration.'], reference: ['Reference only', 'neutral', 'Not installed on its own.'] };
  const classChip = (c) => { const x = CLASSES[c] || [c, 'neutral', '']; return h('span', { class: `chip plain ${x[1]}`, 'data-class': c, title: x[2] }, x[0]); };
  const GROUPS = { A: 'A · Docker management, infrastructure and monitoring', B: 'B · Sign-in, passwords and directories', C: 'C · Media and personal libraries', D: 'D · Productivity, files and communication', E: 'E · Cameras and surveillance', '': 'Other' };
  const STATES = { '': 'Any state', available: 'Available', installed: 'Already installed', managed: 'Managed here', detected: 'Detected on this PC', manual: 'Requires manual setup', unsupported: 'Not supported on this PC' };
  const PRIV = { 'docker-socket': 'Controls Docker', 'host-network': 'Host network', device: 'Hardware devices', gpu: 'GPU', privileged: 'Privileged' };
  const mb = (n) => (n >= 1024 ? `${(n / 1024).toFixed(1)} GB` : `${n} MB`);
  const supportChip = (p) => ({ supported: plainChip('Windows: supported', 'ok'), limited: plainChip('Windows: limited', 'warn'), untested: plainChip('Windows: untested', 'warn') })[p.support] || plainChip('Not on this platform', 'err');
  const stateTone = (s) => (s === 'ok' ? 'ok' : s === 'failed' ? 'err' : s === 'warning' ? 'warn' : 'neutral');
  async function loadCatalog(ctx) { ctx.state.catalog = await api('GET', '/api/catalog'); return ctx.state.catalog; }

  // --- Catalog ---------------------------------------------------------------------------------------------------------
  const filt = { q: '', cat: '', state: '', section: '', cls: '', win: '' };
  P.catalog = async (main, ctx) => {
    fill(main, head('Apps', 'App Catalog', 'Loading…'));
    const cat = await loadCatalog(ctx);
    const gridHost = h('div', { class: 'cat-groups' });
    const q = h('input', { type: 'search', id: 'cat-q', value: filt.q, placeholder: 'Search apps', autocomplete: 'off' });
    const used = new Set(arr(cat.apps).map((a) => a.category));
    const sel = h('select', { id: 'cat-cat' }, h('option', { value: '' }, 'All categories'), Object.entries(CATEGORY).filter(([k]) => used.has(k)).map(([k, v]) => h('option', { value: k, selected: filt.cat === k }, v)));
    const stSel = h('select', { id: 'cat-state' }, Object.entries(STATES).map(([k, v]) => h('option', { value: k, selected: filt.state === k }, v)));
    q.addEventListener('input', () => { filt.q = q.value.trim().toLowerCase(); draw(); });
    sel.addEventListener('change', () => { filt.cat = sel.value; draw(); });
    stSel.addEventListener('change', () => { filt.state = stSel.value; draw(); });
    const sections = cat.sections || SECTIONS;
    const secSel = h('select', { id: 'cat-section' }, h('option', { value: '' }, 'All sections'), Object.entries(sections).filter(([k]) => k !== 'building-blocks').map(([k, v]) => h('option', { value: k, selected: filt.section === k }, v)));
    const clsSel = h('select', { id: 'cat-class' }, h('option', { value: '' }, 'Any verification'), Object.entries(CLASSES).filter(([k]) => ['verified', 'recipe', 'limited'].includes(k)).map(([k, v]) => h('option', { value: k, selected: filt.cls === k }, v[0])));
    const winSel = h('select', { id: 'cat-win' }, [['', 'Any compatibility'], ['supported', 'Supported on Windows'], ['untested', 'Not yet tested on Windows'], ['limited', 'Limited on Windows'], ['unsupported', 'Not supported on Windows']].map(([k, v]) => h('option', { value: k, selected: filt.win === k }, v)));
    secSel.addEventListener('change', () => { filt.section = secSel.value; draw(); });
    clsSel.addEventListener('change', () => { filt.cls = clsSel.value; draw(); });
    winSel.addEventListener('change', () => { filt.win = winSel.value; draw(); });
    function draw() {
      const list = arr(cat.apps).filter((a) => (!filt.cat || a.category === filt.cat) && L.catalogStatusMatches(a, filt.state)
        && (!filt.section || a.section === filt.section) && (!filt.cls || a.class === filt.cls) && (!filt.win || (a.platform && a.platform.support) === filt.win)
        && (!filt.q || `${a.name} ${a.description} ${a.category} ${a.maintainer} ${arr(a.aliases).join(' ')}`.toLowerCase().includes(filt.q)));
      if (!list.length) { fill(gridHost, h('p', { class: 'empty' }, 'No app matches.')); return; }
      // Grouped by catalog section; manifests from older servers without sections fall back to their group letter.
      const keys = [...Object.keys(sections).filter((k) => k !== 'building-blocks'), ...Object.keys(GROUPS)];
      fill(gridHost, keys.map((g) => { const items = list.filter((a) => (a.section ? a.section === g : (a.group || '') === g)); const title = sections[g] || GROUPS[g]; return items.length ? h('section', { class: 'cat-group', 'aria-label': title, 'data-section': g }, h('h2', null, `${title} (${items.length})`), h('div', { class: 'cat-grid' }, items.map((a) => appCard(a)))) : null; }));
    }
    const resHost = h('section', { class: 'card res-panel', 'aria-live': 'polite' }, h('p', { class: 'muted small' }, 'Checking free memory and disk…'));
    api('GET', '/api/system/resources').then((r) => { if (resHost.isConnected) fill(resHost, resourcePanel(r)); }).catch(() => clear(resHost));
    fill(main,
      head('Apps', 'App Catalog', 'Curated applications, installed as ordinary Docker Compose projects in their own folders. They keep running, and stay yours, without this manager. Nothing is downloaded until you install an app: the catalog is a few hundred kilobytes of recipes; images come from their registries on demand.',
        h('a', { class: 'btn', href: '#apps' }, icon('box'), 'Installed'), h('a', { class: 'btn', href: '#bundles' }, icon('list'), 'Bundles'), h('a', { class: 'btn', href: '#repositories' }, icon('network'), 'External repositories'), h('a', { class: 'btn', href: '#add' }, icon('plus'), 'Add application')),
      resHost,
      h('div', { class: 'disc-toolbar' }, field({ id: 'cat-q', label: 'Search', control: q }), field({ id: 'cat-section', label: 'Section', control: secSel }), field({ id: 'cat-cat', label: 'Category', control: sel }), field({ id: 'cat-state', label: 'Installation state', control: stSel }),
        field({ id: 'cat-class', label: 'Verification', control: clsSel }), field({ id: 'cat-win', label: 'Compatibility', control: winSel })),
      cat.counts || arr(cat.apps).length ? h('p', { class: 'small muted', id: 'cat-counts' }, `${arr(cat.apps).length} applications: ${Object.keys(CLASSES).map((k) => [k, arr(cat.apps).filter((a) => a.class === k).length]).filter(([, n]) => n).map(([k, n]) => `${n} ${CLASSES[k][0]}`).join(', ')}. Only apps with a recorded live installation are DTC Verified.`) : null,
      gridHost,
      referenceSections(cat),
      gate('advanced', h('section', { class: 'card' }, h('h2', null, 'Catalog sources'),
        h('p', { class: 'muted small' }, 'Only the curated catalog can install apps in this version. Images found in registries are image discoveries, not installable templates; community templates are never executed automatically.'),
        h('ul', { class: 'checks' }, arr(cat.sources).map((s) => checkItem(s.enabled ? 'ok' : 'neutral', s.name, s.enabled ? 'enabled' : 'planned'))))),
      arr(cat.invalid).length ? gate('expert', h('div', { class: 'callout warn' }, h('p', null, 'Invalid manifests (ignored): '), h('ul', null, cat.invalid.map((x) => h('li', null, `${x.file}: ${x.errors.join('; ')}`))))) : null,
      gate('expert', technical([JSON.stringify(cat, null, 2)], 'Raw catalog')));
    draw();
  };

  function resourcePanel(r) {
    return [h('div', { class: 'card-head' }, h('h2', null, 'Free resources'), h('span', { class: 'grow' }), h('span', { class: 'small muted' }, 'Install one group at a time; each installation checks memory and disk first.')),
      kv([['Docker Desktop memory', `${mb(r.dockerFreeMB)} free of ${mb(r.dockerTotalMB)} (${r.running} running containers use ${mb(r.dockerUsedMB)})`], ['Windows memory', `${mb(r.windowsFreeMB)} free of ${mb(r.windowsTotalMB)}`],
        ['Disk', `${mb(r.projectsDiskFreeMB)} free for app folders, ${mb(r.dockerDiskFreeMB)} on the system drive (Docker images)`], ['CPUs for Docker', String(r.cpus)]]),
      U.atLeast('advanced') && arr(r.containers).length ? h('details', { class: 'more' }, h('summary', null, 'Memory by container'), kv(r.containers.slice(0, 15).map((c) => [c.name, mb(c.memoryMB)]))) : null];
  }

  // One card per application. Installed instances are linked (Manage), variants (e.g. a modular compose) are listed
  // under the application instead of as separate products.
  function appCard(a) {
    const socket = arr(a.privileges).some((p) => p.kind === 'docker-socket');
    const inst = L.catalogInstallState(a);
    const st = L.catalogStatus(a);
    const ver = L.verificationText(a.verification);
    const detected = arr(a.detected);
    const cg = a.choiceGroup;
    const compat = L.compatSummary(a.compatibility);
    const canInstall = a.installable && a.platform.installable && compat.tone !== 'err';
    const auth = L.authFitText(a.authentication);
    const source = a.source && a.source.url;
    return h('article', { class: 'card cat-card', 'aria-label': a.name, 'data-app': a.id, 'data-installed': st.installed ? 'true' : 'false', 'data-state': st.key },
      h('div', { class: 'card-head' }, h('span', { class: 'xp-icon' }, brand(a.id, 'box')), h('div', null, h('h2', null, a.name), h('span', { class: 'small muted' }, `${CATEGORY[a.category] || a.category} · by ${a.maintainer}`)),
        h('span', { class: 'grow' }), cg && cg.recommended ? plainChip('Recommended', 'ok') : null),
      h('p', null, a.description),
      cg && cg.note ? h('p', { class: 'small hint' }, cg.note) : null,
      h('div', { class: 'chips' }, h('span', { class: `chip plain ${st.tone}`, 'data-status': st.key }, inst.installed ? inst.text : st.text), a.class ? classChip(a.class) : null, a.deprecated ? plainChip('Deprecated', 'err') : null, supportChip(a.platform),
        a.installable ? h('span', { class: `chip plain ${ver.tone}`, 'data-verified': a.verification ? a.verification.live : 'unknown' }, ver.text) : null,
        st.manualSteps && a.installable ? plainChip('Setup steps after installing', 'neutral') : null,
        a.installable ? h('span', { class: `chip plain ${compat.tone}`, title: compat.detail || '', 'data-compat': compat.tone }, compat.text) : null,
        a.headless ? plainChip('No web interface', 'neutral') : null, licenceChip(a.license), arr(a.privileges).filter((p) => p.kind !== 'docker-socket').map((p) => plainChip(PRIV[p.kind] || p.kind, 'warn')), socket ? plainChip('Controls Docker', 'warn') : null,
        a.resources && a.resources.memoryMB ? plainChip(`~${mb(a.resources.memoryMB)} RAM`) : null, a.download && a.download.compressedMB ? h('span', { class: 'chip plain', title: 'Compressed image download (registry manifests); expanded on disk it is roughly 2-3 times larger.' }, `${mb(a.download.compressedMB)} download`) : null,
        a.installable && a.authentication ? plainChip(auth.text, auth.tone) : null),
      arr(a.instances).length ? h('ul', { class: 'checks cat-instances' }, a.instances.map((x) => { const acc = L.catalogAccessText(x); return checkItem(acc.tone, `${x.project}${x.label ? ` (${x.label})` : ''}`, acc.text); })) : null,
      detected.length ? h('ul', { class: 'checks cat-detected', 'aria-label': `${a.name} found on this PC` }, detected.map((x) => checkItem('info', x.standalone ? `${x.container} (container)` : `${x.project} (Compose project)`,
        `${x.standalone ? 'Started without Docker Compose: inspect and route it; it cannot be adopted.' : 'Not managed here; nothing is changed unless you adopt it.'} ${arr(x.containers).map((c) => `${c.name}: ${c.state}`).join(', ')}`))) : null,
      a.deprecated && a.deprecationNote ? h('p', { class: 'small hint warn' }, a.deprecationNote) : null,
      detailsBlock(a, compat, source),
      U.gateSpan('advanced', h('p', { class: 'mono small' }, arr(a.services).map((s) => s.image.replace(/@sha256:[0-9a-f]{64}/, '@sha256:…')).join(', ') || (a.imageReference || '').replace(/@sha256:[0-9a-f]{64}/, '@sha256:…'))),
      arr(a.variants).length ? h('details', { class: 'more cat-variants' }, h('summary', null, `Advanced: other ways to install (${a.variants.length})`),
        h('ul', null, a.variants.map((v) => h('li', null, h('strong', null, v.variant ? v.variant.label : v.name), ' ', h('span', { class: 'small muted' }, v.variant ? v.variant.reason : v.description), ' ',
          v.installable && v.platform.installable ? h('a', { href: `#install/${v.id}`, 'aria-label': `Install ${a.name} (${v.variant ? v.variant.label : v.name})` }, 'Install this variant…') : null)))) : null,
      h('div', { class: 'actions' },
        inst.installed ? h('a', { class: 'btn primary', href: `#apps/${encodeURIComponent(a.instances[0].project)}`, 'aria-label': `Manage ${a.name}` }, icon('box'), arr(a.instances).length > 1 ? 'Manage installations' : 'Manage') : null,
        !inst.installed && detected.some((x) => !x.standalone) ? h('a', { class: 'btn primary', href: '#apps', 'aria-label': `Review and adopt ${a.name}` }, icon('box'), 'Review and adopt…') : null,
        !inst.installed && detected.length && detected.every((x) => x.standalone) ? h('a', { class: 'btn primary', href: `#publish/${encodeURIComponent(detected[0].container)}`, 'aria-label': `Inspect and route ${a.name}` }, icon('eye'), 'Inspect and route…') : null,
        canInstall ? h('a', { class: `btn${st.installed ? '' : ' primary'}`, href: `#install/${a.id}`, 'aria-label': `Install ${a.name}` }, icon('download'), st.installed ? 'Install another…' : 'Install…')
          : null,
        canInstall && !st.installed && !a.headless && !(a.web && a.web.proxy === false) ? h('button', { type: 'button', class: 'btn ghost', 'aria-label': `Install and publish ${a.name} in one pass`, 'data-provision': a.id, onclick: (e) => withBusy(e.currentTarget, async () => {
          try { const d = await api('POST', '/api/provision/catalog', { appId: a.id }); location.hash = `#provision/${d.draftId}`; } catch (x) { toast(x.message, true); }
        }) }, icon('rocket'), 'Install and publish…') : null,
        canInstall ? null
          : h('p', { class: 'small muted' }, a.installable && compat.tone === 'err' ? compat.detail : (a.installNote || 'Not installable on this platform.')),
        arr(a.docs)[0] ? h('a', { class: 'btn ghost', href: a.docs[0].url, target: '_blank', rel: 'noopener noreferrer', 'aria-label': `${a.name} documentation` }, 'Docs ', icon('external')) : null));
  }

  // "View details": everything the catalog knows before installation (publisher, source, images and architectures,
  // requirements, Compose files, sign-in, host limitations, updates and backups).
  const COMPONENT = { app: 'compose.yaml (application)', database: 'compose.database.yaml', cache: 'compose.cache.yaml', messaging: 'compose.messaging.yaml', workers: 'compose.workers.yaml', support: 'compose.support.yaml', setup: 'compose.setup.yaml' };
  function detailsBlock(a, compat, source) {
    const auth = a.authentication || {};
    const res = a.resources || {};
    const vols = arr(a.services).flatMap((s) => arr(s.volumes)).filter((v) => v.kind === 'volume' || v.kind === 'folder');
    return h('details', { class: 'more cat-details', 'data-details': a.id }, h('summary', null, `Details: ${a.name}`),
      kv([['Publisher', a.maintainer], ['Licence', a.license],
        ['Source', source ? h('a', { href: source, target: '_blank', rel: 'noopener noreferrer' }, source.replace(/^https:\/\//, ''), ' ', icon('external')) : '-'],
        ['Images', h('span', { class: 'mono small' }, arr(a.services).map((s) => `${s.name}: ${L.shortImage(s.image)}`).join('; '))],
        ['CPU architectures', arr(a.architectures).join(', ') || 'not declared'],
        ['Compatibility', a.installable ? `${compat.text}${compat.detail ? ` (${compat.detail})` : ''}` : 'Not assessed: not installable from the catalog'],
        ['Requirements', `about ${mb(res.memoryMB || 0)} memory, ${mb(res.diskMB || 0)} disk${arr(a.dependencies).length ? `; also runs ${a.dependencies.join(', ')}` : ''} (estimates${a.verification && a.verification.live === 'passed' ? ', checked during the live test' : ' from upstream guidance'})`],
        ['Download', a.download && a.download.compressedMB ? `${mb(a.download.compressedMB)} compressed (${a.download.source}). Images are stored by Docker Desktop on its own disk, not in the app folder.` : 'unknown'],
        ['Verification class', a.class ? `${(CLASSES[a.class] || [a.class])[0]}: ${(CLASSES[a.class] || ['', '', ''])[2]}` : '-'],
        ['Compose files', arr(a.components).map((c) => COMPONENT[c] || `compose.${c}.yaml`).join(', ') || 'compose.yaml'],
        ['Data', vols.length ? vols.map((v) => `${v.name} → ${v.target}`).join('; ') : 'none'],
        ['Sign-in', `${L.authFitText(auth).text}${arr(auth.native).length ? `; built in: ${auth.native.join(', ')}` : ''}`],
        ['Updates', a.update ? `${a.update.strategy === 'pinned-digest' ? 'Pinned images; nothing updates automatically.' : a.update.strategy}${a.update.notes ? ` ${a.update.notes}` : ''}` : '-'],
        ['Optional ports', arr(a.optionalPorts).length ? a.optionalPorts.map((p) => `${p.label || `port ${p.container}`}: ${p.protocol.toUpperCase()} ${p.hostPort} (${p.address === 'lan' ? 'this PC and your network' : 'this PC only'}, off unless you choose it)`).join('; ') : 'none'],
        ['Verification', a.verification ? `${L.verificationText(a.verification).text}${a.verification.notes ? `. ${a.verification.notes}` : ''}` : 'not recorded'],
        ['After installing', arr(a.postInstall).join('; ') || (a.headless ? 'Configure it in its folder; there is no web interface.' : 'Open it and finish its own setup.')]]),
      arr(a.manualSetup).length ? [h('p', { class: 'small' }, h('strong', null, 'Manual setup')), h('ol', { class: 'small cat-manual' }, a.manualSetup.map((n) => h('li', null, n)))] : null,
      arr(auth.notes).length ? h('ul', { class: 'small' }, auth.notes.map((n) => h('li', null, n))) : null,
      arr(a.limitations).length ? [h('p', { class: 'small' }, h('strong', null, 'Known limitations on this host')), h('ul', { class: 'small cat-limits' }, a.limitations.map((n) => h('li', null, n)))] : null,
      arr(a.docs).length ? h('ul', { class: 'xp-docs' }, a.docs.map((d) => h('li', null, h('a', { href: d.url, target: '_blank', rel: 'noopener noreferrer' }, d.title, ' ', icon('external'))))) : null);
  }

  // Building blocks bundled inside other apps, and entries no longer offered (explained, never installable).
  function referenceSections(cat) {
    return [arr(cat.reference).length ? h('details', { class: 'more card', id: 'cat-reference' }, h('summary', null, `Building blocks, not installed on their own (${cat.reference.length})`),
      h('ul', null, cat.reference.map((r) => h('li', { class: 'small' }, h('strong', null, r.name), `: ${r.note || r.description}`)))) : null,
    // Retired entries (e.g. Watchtower) are not part of the catalog; they are named only while an installation exists.
    arr(cat.retired).some((r) => r.installed) ? gate('advanced', h('details', { class: 'more card', id: 'cat-retired' }, h('summary', null, `No longer offered (${cat.retired.length})`),
      h('p', { class: 'small muted' }, 'Removed from new installations. Existing installations keep running, are still recognized, and are never removed by this change.'),
      h('ul', null, cat.retired.filter((r) => r.installed).map((r) => h('li', { class: 'small' }, h('strong', null, r.name), `: ${r.note}`, arr(r.replacement).length ? ` Instead: ${r.replacement.map((x) => (arr(cat.apps).find((ap) => ap.id === x) || { name: x }).name).join(', ')}.` : ''))))) : null];
  }

  // --- Installation wizard -------------------------------------------------------------------------------------------------
  P.install = async (main, ctx, sub) => {
    const s = ctx.state;
    if (!s.setup) await ctx.refresh();
    fill(main, head('Apps', 'Install an app', 'Loading…'));
    const cat = s.catalog || await loadCatalog(ctx);
    const a = arr(cat.apps).flatMap((x) => [x, ...arr(x.variants)]).find((x) => x.id === sub);
    if (!a || !a.installable) { fill(main, head('Apps', 'Install an app', ''), h('div', { class: 'callout err' }, h('p', null, a ? a.installNote : `No catalog app '${sub}'.`)), h('a', { href: '#catalog' }, '← App Catalog')); return; }
    if (!s.forms.install || s.forms.install.appId !== a.id) {
      const d = await api('GET', `/api/catalog/defaults?id=${encodeURIComponent(a.id)}`);
      const web = arr(a.services).flatMap((x) => x.ports).find((p) => p.primary) || { container: 8080 };
      const inputs = {}; arr(a.inputs).filter((i) => i.type === 'boolean').forEach((i) => { inputs[i.id] = i.default === 'true' ? 'true' : 'false'; });
      s.forms.install = { appId: a.id, project: d.project, folder: d.folder, folderAuto: true, timezone: d.timezone, local: d.localPort > 0, localPort: String(d.localPort > 0 ? d.localPort : (web.container >= 1024 ? web.container : 18000 + web.container)), inputs, privileges: false, reviewed: false, plan: null, result: null,
        existing: arr(d.existing), alternatives: arr(d.alternativesInstalled), anotherInstance: false, instanceLabel: '' };
    }
    renderInstall(main, ctx, a);
  };

  function renderInstall(main, ctx, a) {
    const s = ctx.state; const f = s.forms.install;
    const rerender = () => renderInstall(main, ctx, a);
    const invalidate = () => { if (f.plan) { f.plan = null; f.reviewed = false; rerender(); } };
    const net = s.status && s.status.instance ? s.status.instance.proxyNetwork : 'proxy';
    const webSvc = arr(a.services).find((x) => x.ports.some((p) => p.primary)) || arr(a.services)[0];
    const webPort = (webSvc.ports.find((p) => p.primary) || {}).container;
    const container = arr(a.services).length === 1 ? f.project : `${f.project}-${webSvc.name}`;
    const step = (n, title, ...body) => h('section', { class: 'wiz-step', 'aria-labelledby': `inst-${n}` }, h('h2', { id: `inst-${n}` }, h('span', { class: 'step-num' }, String(n)), title), body);
    const text = (id, value, onInput, attrs = {}) => { const el = h('input', { id, value, autocomplete: 'off', spellcheck: 'false', ...attrs }); el.addEventListener('input', () => { onInput(el.value); invalidate(); }); el.addEventListener('change', () => { f.plan = null; f.reviewed = false; rerender(); }); return el; };
    const project = text('inst-project', f.project, (v) => { f.project = v.trim().toLowerCase(); if (f.folderAuto) { f.folder = f.folder.replace(/[^\\]+$/, f.project); folder.value = f.folder; } });
    const folder = text('inst-folder', f.folder, (v) => { f.folder = v.trim(); f.folderAuto = false; });
    const folderInputs = arr(a.inputs).filter((i) => i.type === 'folder');
    const otherInputs = arr(a.inputs).filter((i) => !['folder', 'generated', 'derived', 'boolean'].includes(i.type));
    const boolInputs = arr(a.inputs).filter((i) => i.type === 'boolean');
    const boolField = (i) => { const b = h('input', { type: 'checkbox', checked: f.inputs[i.id] === 'true' }); b.addEventListener('change', () => { f.inputs[i.id] = b.checked ? 'true' : 'false'; f.plan = null; rerender(); }); return h('div', null, h('label', { class: 'check' }, b, h('span', null, i.label)), i.help ? h('p', { class: 'hint' }, i.help) : null); };
    const generated = arr(a.inputs).filter((i) => i.type === 'generated');
    const inputField = (i) => field({ id: `inst-in-${i.id}`, label: `${i.label}${i.required ? '' : ' (optional)'}`, hint: i.type === 'password' ? `${i.help ? `${i.help} ` : ''}Leave empty to generate a strong one (shown nowhere; it is in the app's .env).` : i.help,
      control: text(`inst-in-${i.id}`, f.inputs[i.id] || '', (v) => { f.inputs[i.id] = v; }, i.type === 'secret' || i.type === 'password' ? { type: 'password', autocomplete: 'new-password' } : {}) });
    const localBox = h('input', { type: 'checkbox', checked: f.local }); localBox.addEventListener('change', () => { f.local = localBox.checked; f.plan = null; rerender(); });
    const localPort = text('inst-port', f.localPort, (v) => { f.localPort = v.trim(); }, { inputmode: 'numeric' });
    const tz = text('inst-tz', f.timezone, (v) => { f.timezone = v.trim(); });
    const privBox = h('input', { type: 'checkbox', checked: f.privileges }); privBox.addEventListener('change', () => { f.privileges = privBox.checked; syncDeploy(); });
    const prepBox = h('input', { type: 'checkbox', checked: !!f.prepareOnly }); prepBox.addEventListener('change', () => { f.prepareOnly = prepBox.checked; f.plan = null; f.reviewed = false; rerender(); });
    const reviewed = h('input', { type: 'checkbox', checked: f.reviewed, disabled: !f.plan || !f.plan.canApply }); reviewed.addEventListener('change', () => { f.reviewed = reviewed.checked; syncDeploy(); });
    const deploy = h('button', { type: 'button', class: 'btn primary' }, icon('rocket'), 'Deploy');
    const needsPriv = arr(a.privileges).length > 0;
    function syncDeploy() { deploy.disabled = !(f.plan && f.plan.canApply && f.reviewed && (!needsPriv || f.privileges)) || !!f.result; }
    const err = h('p', { class: 'form-error', role: 'alert' });
    const preview = h('button', { type: 'button', class: 'btn', onclick: (e) => withBusy(e.currentTarget, async () => {
      err.textContent = '';
      try {
        f.plan = await api('POST', '/api/catalog/plan', { appId: a.id, project: f.project, folder: f.folder, timezone: f.timezone, localPort: f.local ? parseInt(f.localPort, 10) || 0 : 0, inputs: f.inputs, reuseData: !!f.reuseData, startNow: !f.prepareOnly,
          anotherInstance: !!f.anotherInstance, instanceLabel: f.instanceLabel || '' });
        f.reviewed = false; rerender(); const p = $('#inst-7'); if (p) p.scrollIntoView({ block: 'start' });
      } catch (x) { err.textContent = x.message; }
    }) }, icon('eye'), f.plan ? 'Preview again' : 'Preview the Compose project');
    deploy.addEventListener('click', () => withBusy(deploy, async () => {
      const ok = await U.confirmDialog({ title: `${f.prepareOnly ? 'Prepare' : 'Deploy'} ${a.name}`, okText: f.prepareOnly ? 'Prepare' : 'Deploy',
        body: [f.prepareOnly ? `Creates ${f.plan.folder} (${arr(f.plan.composeFiles).map((x) => x.file).join(', ') || 'compose.yaml'}, .env, README.md, dtc-stack.json). Nothing is downloaded or started until you press Start on the Installed apps page.` : `Creates ${f.plan.folder} (${arr(f.plan.composeFiles).map((x) => x.file).join(', ') || 'compose.yaml'}, .env, README.md, dtc-stack.json) and runs docker compose up -d. Images are downloaded first; this can take several minutes.`,
          'Nothing is published until you choose to in the last step.'] });
      if (!ok) return;
      f.progress = true; rerender();
      try { f.result = await api('POST', '/api/catalog/apply', { planId: f.plan.planId, confirm: true, confirmPrivileges: f.privileges }); }
      catch (x) { f.result = { ok: false, steps: [{ name: 'Deploy', status: 'Failed', message: x.message }] }; f.plan = null; }
      f.progress = false; rerender(); const r = $('#inst-10'); if (r) r.scrollIntoView({ block: 'start' });
    }));
    syncDeploy();
    const plan = f.plan; const res = f.result;
    const health = res && res.health;
    const exposureWarn = a.exposure && a.exposure.warning;
    fill(main,
      head('Apps', `Install ${a.name}`, 'Eleven steps; nothing changes on this PC until step 9.'),
      h('p', null, h('a', { href: '#catalog' }, '← App Catalog')),
      P.installExisting ? P.installExisting(a, f, rerender) : null,
      arr(f.alternatives).length ? h('div', { class: 'callout' }, h('p', { class: 'small' }, `${f.alternatives.map((x) => x.name).join(', ')} is already installed for the same purpose. ${a.choiceGroup && a.choiceGroup.note ? a.choiceGroup.note : 'You rarely need both.'}`)) : null,
      h('form', { class: 'card wizard', novalidate: true, 'aria-label': `Install ${a.name}`, onsubmit: (e) => e.preventDefault() },
        step(1, 'The app', h('div', { class: 'cat-head' }, h('span', { class: 'xp-icon big' }, brand(a.id, 'box')), h('div', null, h('strong', null, a.name), h('p', { class: 'small muted' }, a.description))),
          kv([['Maintainer', a.maintainer], ['Licence', a.license], ['Platform', `${a.platform.platform}: ${a.platform.support}`]]),
          h('ul', { class: 'xp-docs' }, arr(a.docs).map((d) => h('li', null, h('a', { href: d.url, target: '_blank', rel: 'noopener noreferrer' }, d.title, ' ', icon('external')))))),
        step(2, 'Installation location', h('div', { class: 'grid' },
          field({ id: 'inst-project', label: 'Project name', control: project, hint: 'The Compose project and container name; also prefixes its data volumes.' }),
          field({ id: 'inst-folder', label: 'Folder', control: folder, hint: 'A new or empty folder for compose.yaml, .env and README.md.' }))),
        step(3, 'Storage', h('ul', { class: 'checks' }, arr(a.services).flatMap((sv) => sv.volumes).filter((v) => v.kind !== 'folder').sort((x, y) => (y.description ? 1 : 0) - (x.description ? 1 : 0)).filter((v, i, all) => all.findIndex((o) => o.name === v.name) === i).map((v) => checkItem('neutral', `${f.project}_${v.name} → ${v.target}`, `${v.description} Docker volume: kept across updates, restarts and removal unless you delete it.`))),
          folderInputs.map(inputField),
          arr(a.services).every((sv) => !sv.volumes.length) ? h('p', { class: 'muted small' }, 'This app stores no data.') : null),
        step(4, 'Networking', a.headless ? h('p', { id: 'inst-headless' }, 'No web interface: it runs on its own private network only. Nothing is published, and there is nothing to route.')
          : [a.web && a.web.proxy === false ? h('p', null, 'Stays off the shared proxy network: its own private network only, opened on this PC (127.0.0.1).')
            : h('p', null, `Joins the shared network '${net}', so Traefik can reach it as `, h('code', null, `http://${container}:${webPort}`), '. It is not reachable from the Internet or your LAN until you publish it (step 11).'),
          arr(a.components).length > 1 ? h('p', { class: 'small muted' }, `Databases, caches and other dependencies stay on the app's private network (${arr(a.components).filter((c) => c !== 'app').join(', ')}).`) : null,
          h('label', { class: 'check' }, localBox, h('span', null, 'Also open it on this PC (127.0.0.1 only)')),
          f.local ? field({ id: 'inst-port', label: 'Local port', control: localPort, hint: `http://127.0.0.1:${f.localPort || '?'}/` }) : null]),
        step(5, 'Settings and secrets', field({ id: 'inst-tz', label: 'Time zone', control: tz, hint: 'IANA name, e.g. Europe/Berlin.' }), boolInputs.map(boolField), otherInputs.map(inputField),
          generated.length ? h('ul', { class: 'checks' }, generated.map((g) => checkItem('ok', g.label, 'Generated on this PC and stored only in the app\'s .env (readable by your Windows account only). Never shown here.'))) : null),
        step(6, 'Dependencies and privileges',
          needsPriv ? [h('div', { class: 'callout warn' }, arr(a.privileges).map((p) => h('p', null, h('strong', null, 'Elevated access: '), p.explain))), h('label', { class: 'check' }, privBox, h('span', null, 'I understand what this app can do on this PC.'))] : h('p', { class: 'muted' }, 'No elevated privileges: no Docker socket, no host network, no added capabilities.'),
          arr(a.dependencies).length ? h('p', null, `Also runs: ${a.dependencies.join(', ')}`) : null,
          arr(a.security).length ? h('ul', null, a.security.map((x) => h('li', { class: 'small' }, x))) : null),
        step(7, 'Preview the Compose project', h('div', { class: 'actions' }, preview), err,
          plan && plan.compose ? [arr(plan.composeFiles).length > 1 ? h('p', { class: 'small', id: 'inst-modular' }, `One Compose project in ${plan.composeFiles.length} files: ${plan.composeFiles.map((x) => `${x.file} (${x.services.join(', ')})`).join('; ')}.`) : null,
            (arr(plan.composeFiles).length ? plan.composeFiles : [{ file: 'compose.yaml', content: plan.compose }]).map((x) => technical(String(x.content).split('\n'), x.file)),
            technical(plan.envPreview.split('\n'), '.env (secrets masked)'), plan.stack ? technical(JSON.stringify(plan.stack, null, 2).split('\n'), 'dtc-stack.json (no secrets)') : null,
            arr(plan.files).map((x) => technical(String(x.content).split('\n'), `${x.path} (written once; your later edits are kept)`))] : null),
        step(8, 'Validation', plan ? [h('ul', { class: 'checks' }, arr(plan.checks).map((c) => checkItem(stateTone(c.state), c.label, c.message))),
          arr(plan.existingVolumes).length ? h('label', { class: 'check' }, (() => { const b = h('input', { type: 'checkbox', checked: !!f.reuseData }); b.addEventListener('change', () => { f.reuseData = b.checked; f.plan = null; rerender(); }); return b; })(), h('span', null, `Reuse the data in ${plan.existingVolumes.join(', ')} (then preview again)`)) : null] : h('p', { class: 'muted' }, 'Runs with the preview: folder, project name, volumes, ports, network, settings and docker compose config.')),
        step(9, 'Approve and deploy', h('label', { class: 'check' }, prepBox, h('span', null, 'Prepare only: write the project now, download and start it later (when memory allows)')), h('label', { class: 'check' }, reviewed, h('span', null, 'I reviewed the Compose project and the checks.')), h('div', { class: 'actions' }, deploy),
          f.progress ? h('p', { class: 'muted', role: 'status' }, 'Downloading images and starting… this can take several minutes.') : null),
        step(10, 'Health', res ? [h('ul', { class: 'checks' }, arr(res.steps).map((x) => checkItem(x.status === 'Done' ? 'ok' : x.status === 'Skipped' ? 'neutral' : 'err', x.name, x.message))),
          res.credentialsFile ? h('p', { class: 'hint' }, 'Sign-in details: ', h('code', null, res.credentialsFile), ' (readable by your Windows account only).') : null,
          res.localUrl && !res.prepared ? h('p', null, h('a', { href: res.localUrl, target: '_blank', rel: 'noopener noreferrer' }, `Open ${a.name} on this PC `, icon('external'))) : null,
          health ? h('ul', { class: 'checks' }, checkItem(health.running ? 'ok' : 'err', 'Container running', arr(health.containers).map((c) => `${c.name}: ${c.status}`).join(', ')),
            health.http && health.http.result === 'not-applicable' ? checkItem('neutral', 'No web interface', health.http.detail)
              : health.http ? checkItem(health.http.result === 'http' || health.http.result === 'https' ? 'ok' : 'warn', 'Web interface answers', health.http.detail) : checkItem('neutral', 'Web interface answers', 'Not checked.')) : null,
          gate('expert', res.output ? technical(res.output.split('\n'), 'docker compose output') : null)] : h('p', { class: 'muted' }, 'Checked right after deploying.')),
        step(11, 'Publish (optional)', res && res.ok ? [
          exposureWarn ? h('div', { class: 'callout warn' }, h('p', null, exposureWarn)) : null,
          a.headless ? h('div', { class: 'actions' }, h('p', { class: 'small muted' }, 'Nothing to publish: this app has no web interface.'), h('a', { class: 'btn', href: '#apps' }, 'Installed apps'))
          : a.id === 'authentik' ? h('div', { class: 'actions' }, h('a', { class: 'btn primary', href: '#identity' }, icon('lock'), 'Continue in Identity & Access…'), h('a', { class: 'btn', href: '#apps' }, 'Installed apps'))
            : h('div', { class: 'actions' }, h('a', { class: 'btn primary', href: `#publish/${encodeURIComponent(res.container)}` }, icon('globe'), 'Publish through Traefik…'), h('a', { class: 'btn', href: '#apps' }, 'Installed apps'))] : h('p', { class: 'muted' }, 'After deploying: publish it with a hostname, behind Cloudflare Access by default, or keep it private.'))));
  }
})();

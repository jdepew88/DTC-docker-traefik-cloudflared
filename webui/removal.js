'use strict';
// Application removal (1.6.1): Unpublish, Uninstall and Remove everything from the Applications page, in one dialog.
// The server computes an exact preview from facts (POST /api/apps/removal/plan); nothing changes until the user ticks the
// review box (and, for a permanent deletion, types the project name) and applies. The result lists every step as done,
// skipped, failed or not run; a retry previews again from the current state (docs\app-removal.md).
(() => {
  const U = window.TPMUI;
  const L = window.TPMLogic;
  const { $, arr, h, fill, icon, plainChip, toast, api, gate, guide, checkItem } = U;
  const R = (window.TPMRemoval = {});
  let S = null;

  const SECTION_HELP = {
    containers: 'The programs that make up the application.',
    traefik: 'The local route that sends requests for the address to the application.',
    dns: 'The public name in Cloudflare that points at your tunnel.',
    tunnel: 'The entry for this address in your Cloudflare Tunnel. Only this address is removed, never the tunnel.',
    auth: 'The sign-in check in front of the application.',
    access: 'A Cloudflare login page in front of the address.',
    data: 'What the application stored: its settings, databases and files.',
    credentials: 'Passwords DTC stored for this application.',
    images: 'The downloaded program files Docker keeps to start the application.',
    kept: 'Shared resources that other applications or DTC itself need.',
  };

  function body() {
    return { app: S.app.id, operation: S.operation, deleteData: S.deleteData, deleteImages: S.deleteImages, removeAuth: S.removeAuth };
  }

  // Opens the dialog for an application of the Applications list. app: { id, name }.
  R.open = async (app, onDone, operation) => {
    S = { app, onDone, operation: operation || 'uninstall', deleteData: false, deleteImages: false, removeAuth: null, plan: null, changed: false };
    const dlg = $('#removal-dialog');
    $('#removal-title').textContent = `Remove ${app.name}`;
    fill($('#removal-content'), h('p', { class: 'muted' }, 'Checking what this would change…'));
    fill($('#removal-foot'), h('button', { type: 'button', class: 'btn', 'data-close': true }, 'Cancel'));
    if (!dlg.dataset.wired) { dlg.dataset.wired = '1'; dlg.addEventListener('close', () => { if (S && S.changed && S.onDone) S.onDone(); }); }
    U.openDialog(dlg);
    await preview(true);
  };

  async function preview(first) {
    try {
      let plan = await api('POST', '/api/apps/removal/plan', body());
      const op = L.removalDefaultOperation(plan.operations, S.operation);
      if (first && op !== S.operation) { S.operation = op; plan = await api('POST', '/api/apps/removal/plan', body()); }
      S.plan = plan;
      render();
    } catch (x) {
      fill($('#removal-content'), h('div', { class: 'callout err' }, h('p', null, x.message)));
    }
  }

  function operationChooser(plan) {
    return h('fieldset', { class: 'removal-ops', id: 'removal-ops' }, h('legend', null, 'What should happen?'),
      arr(plan.operations).map((o) => {
        const input = h('input', { type: 'radio', name: 'removal-op', value: o.id, checked: o.id === S.operation, disabled: !o.available, 'data-op': o.id });
        input.addEventListener('change', () => { S.operation = o.id; preview(); });
        return h('label', { class: `removal-op${o.available ? '' : ' disabled'}`, 'data-op': o.id }, input,
          h('span', null, h('strong', null, o.title),
            guide('intermediate', h('span', { class: 'small muted' }, o.summary)),
            !o.available ? h('span', { class: 'small muted', 'data-op-reason': '' }, o.reason) : null));
      }));
  }

  function optionBox(id, label, hint, checked, onChange, danger) {
    const box = h('input', { type: 'checkbox', id, checked: !!checked });
    box.addEventListener('change', () => { onChange(box.checked); preview(); });
    return h('label', { class: `check${danger ? ' danger' : ''}` }, box, h('span', null, h('strong', null, label), hint ? h('span', { class: 'small muted' }, ` ${hint}`) : null));
  }

  function options(plan) {
    const o = plan.options || {};
    const auth = arr(plan.sections).some((s) => s.id === 'auth') || arr(plan.sections).some((s) => s.id === 'kept' && arr(s.items).some((i) => /authentik application/.test(i.text)));
    const items = [];
    if (S.operation === 'everything') {
      items.push(optionBox('removal-delete-data', 'Permanently delete its data', 'Off by default. Only data that belongs to this application alone; the exact volumes and folders are listed below.', o.deleteData, (v) => { S.deleteData = v; }, true));
      items.push(optionBox('removal-delete-images', 'Delete its unused Docker images', 'Images another container uses are kept. They can be downloaded again.', o.deleteImages, (v) => { S.deleteImages = v; }));
    }
    if (auth) items.push(optionBox('removal-remove-auth', 'Remove the sign-in resources created for it', 'authentik application and provider, only when DTC created them for this application and nothing else uses them.', o.removeAuth, (v) => { S.removeAuth = v; }));
    return items.length ? h('fieldset', { class: 'removal-options', id: 'removal-options' }, h('legend', null, 'Options'), items) : null;
  }

  function section(s) {
    return h('section', { class: 'removal-section', 'data-section': s.id }, h('h3', null, s.title),
      guide('beginner', SECTION_HELP[s.id] ? h('p', { class: 'small muted' }, SECTION_HELP[s.id]) : null),
      h('ul', { class: 'removal-items' }, arr(s.items).map((i) => {
        const c = L.removalActionChip(i.action, i.permanent);
        return h('li', { 'data-action': i.action, class: i.action === 'delete' ? 'permanent' : null }, plainChip(c.label, c.tone), ' ', h('span', { class: 'removal-text' }, i.text),
          // Permanent deletions, unchecked items and the reason something is kept are shown at every level.
          i.detail ? (i.action === 'delete' || i.action === 'blocked' || /^Kept: /.test(i.detail) ?h('span', { class: 'small detail' }, i.detail) : gate('intermediate', h('span', { class: 'small detail' }, i.detail))) : null);
      })));
  }

  function render() {
    const p = S.plan;
    const n = L.removalCounts(p);
    const content = fill($('#removal-content'),
      h('p', { class: 'removal-app' }, h('strong', null, p.app.name), p.app.project ? plainChip(p.app.project) : null, plainChip(({ managed: 'DTC Managed', integrated: 'DTC Integrated', observed: 'DTC Observed', external: 'Not installed by DTC', outside: 'Outside Docker' })[p.app.kind] || p.app.kind, 'neutral')),
      operationChooser(p),
      options(p),
      arr(p.blockers).length ? h('div', { class: 'callout err', id: 'removal-blockers', role: 'alert' }, arr(p.blockers).map((b) => h('p', null, b.message, b.preExisting ? h('span', { class: 'small muted' }, ' (existing problem)') : null, b.resolution ? h('span', { class: 'small' }, ` ${b.resolution}`) : null))) : null,
      arr(p.warnings).length ? h('ul', { class: 'checks', id: 'removal-warnings' }, arr(p.warnings).map((w) => checkItem(w.severity === 'info' ? 'neutral' : 'warn', w.preExisting ? 'Existing' : 'Note', w.message))) : null,
      h('p', { class: 'small', id: 'removal-summary' }, `${n.remove} removed · ${n.delete} permanently deleted · ${n.keep} kept${n.manual ? ` · ${n.manual} to do by hand` : ''}`),
      arr(p.sections).map(section),
      p.unrelatedFindings ? h('p', { class: 'small muted', id: 'removal-unrelated' }, `${p.unrelatedFindings} existing finding${p.unrelatedFindings === 1 ? '' : 's'} about other services ${p.unrelatedFindings === 1 ? 'is' : 'are'} not affected by this removal and not listed here. `, h('a', { href: '#services' }, 'Published Services'), ' and ', h('a', { href: '#diagnostics' }, 'Diagnostics'), ' show them.') : null,
      gate('expert', U.technical(arr(p.steps).map((s) => `${s.kind.padEnd(14)} ${s.target}${s.destructive ? '   (permanent)' : ''}`), 'Steps in order')));
    content.scrollTop = 0;
    renderFoot();
  }

  function renderFoot() {
    const p = S.plan;
    const foot = fill($('#removal-foot'));
    const cancel = h('button', { type: 'button', class: 'btn', 'data-close': true }, 'Cancel');
    if (!p.canApply) { foot.append(h('div', { class: 'grow' }, h('span', { class: 'muted' }, arr(p.blockers).length ? 'This cannot be done until the problem above is solved.' : 'Nothing to remove.')), cancel); return; }
    const reviewed = h('input', { type: 'checkbox', id: 'removal-reviewed' });
    const typed = p.typedConfirmation ? h('input', { id: 'removal-typed', autocomplete: 'off', spellcheck: 'false', placeholder: p.typedConfirmation }) : null;
    const go = h('button', { type: 'button', class: 'btn danger', id: 'removal-apply', disabled: true }, icon('trash'), L.removalVerb(S.operation));
    const sync = () => { go.disabled = !L.removalCanApply(p, reviewed.checked, typed ? typed.value : ''); };
    reviewed.addEventListener('change', sync); if (typed) typed.addEventListener('input', sync);
    go.addEventListener('click', () => apply(go, typed ? typed.value.trim() : ''));
    foot.append(h('div', { class: 'grow removal-confirm' },
      h('label', { class: 'check' }, reviewed, h('span', null, 'I reviewed what will be removed and kept.')),
      typed ? h('div', { class: 'field' }, h('label', { for: 'removal-typed' }, `Type ${p.typedConfirmation} to permanently delete the data listed above`), typed) : null), cancel, go);
  }

  async function apply(button, confirmText) {
    button.disabled = true; button.setAttribute('aria-busy', 'true');
    let r = null;
    try { r = await api('POST', '/api/apps/removal/apply', Object.assign(body(), { key: S.plan.key, confirm: true, confirmText })); }
    catch (x) { toast(x.message, true); button.disabled = false; button.removeAttribute('aria-busy'); return; }
    S.changed = true;
    fill($('#removal-content'),
      h('div', { class: `callout ${r.ok ? 'ok' : 'warn'}`, role: 'status', id: 'removal-result' }, h('p', null, r.message)),
      h('ul', { class: 'removal-steps', id: 'removal-steps' }, arr(r.steps).map((s) => { const c = L.removalStepChip(s.status); return h('li', { 'data-status': s.status, 'data-kind': s.kind }, plainChip(c.label, c.tone), ' ', h('strong', null, s.label), s.message ? h('span', { class: 'small detail' }, s.message) : null); })));
    const foot = fill($('#removal-foot'));
    if (r.retry) foot.append(h('div', { class: 'grow' }, h('span', { class: 'small muted' }, 'Steps that finished are not repeated.')), h('button', { type: 'button', class: 'btn', id: 'removal-retry', onclick: () => preview() }, icon('refresh'), 'Review again'));
    foot.append(h('button', { type: 'button', class: 'btn primary', 'data-close': true }, 'Close'));
    toast(r.message, !r.ok);
  }
})();

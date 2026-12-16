'use strict';
// Claude Code access (docs/claude-code.md). A person creates (and revokes) the agent token here and decides every plan
// an agent asks to run. The summaries come from the server (built from the stored plan, never from text the agent
// sent); Approve stays disabled until every separate confirmation is given (publication of a new hostname, privileges,
// Cloudflare overwrites, an unverified backend, deleting data). Everything is built with DOM nodes, never innerHTML.
(() => {
  const U = window.TPMUI;
  const { arr, h, fill, icon, plainChip, toast, api, withBusy, field, kv, gate, technical } = U;
  const P = (window.TPMPages = window.TPMPages || {});
  const TONE = { pending: 'warn', approved: 'ok', denied: 'err', used: 'neutral', expired: 'neutral' };
  const KIND = { provision: 'Install application', integration: 'Route an existing container', rollback: 'Roll back an operation' };
  const head = (title, text, ...actions) => h('div', { class: 'page-head' },
    h('div', null, h('div', { class: 'eyebrow' }, 'Automation'), h('h1', null, title), text ? h('p', null, text) : null),
    actions.length ? h('div', { class: 'actions' }, actions) : null);
  const list = (title, items, cls = '') => (arr(items).length ? [h('h4', null, title), h('ul', { class: cls || 'small' }, arr(items).map((x) => h('li', null, x)))] : null);

  P.agent = async (main, ctx) => {
    const s = ctx.state;
    if (!s.setup) await ctx.refresh();
    if (!s.setup.installed) { fill(main, head('Claude Code', 'Available after the installation.')); return; }
    let d;
    try { d = await api('GET', '/api/agent-access'); } catch (e) { fill(main, head('Claude Code', ''), h('div', { class: 'callout err' }, h('p', null, e.message))); return; }
    const reload = () => P.agent(main, ctx);
    const pending = arr(d.requests).filter((r) => r.state === 'pending');
    fill(main,
      head('Claude Code', 'Let Claude Code discover applications and prepare installation plans through this manager. Claude never changes anything on its own: every plan it wants to run waits here for your decision.',
        h('button', { type: 'button', class: 'btn', onclick: (e) => withBusy(e.currentTarget, reload) }, icon('refresh'), 'Refresh')),
      h('section', { class: 'card', 'aria-labelledby': 'agent-pending' },
        h('div', { class: 'card-head' }, h('h2', { id: 'agent-pending' }, 'Waiting for your decision'), h('span', { class: 'grow' }), plainChip(String(pending.length), pending.length ? 'warn' : 'neutral')),
        pending.length ? h('div', { class: 'disc-list', id: 'agent-requests' }, pending.map((r) => requestCard(r, reload)))
          : h('p', { class: 'empty' }, 'No request is waiting. When Claude asks for approval, it tells you the request code; refresh this page to see it.')),
      tokenSection(d, reload),
      historySection(arr(d.requests).filter((r) => r.state !== 'pending')),
      explainSection(d));
  };

  // One request: what will happen (from the server), the separate confirmations, Approve / Deny.
  function requestCard(r, reload) {
    const sm = r.summary || {};
    const app = sm.application || {};
    const req = arr(r.required);
    const checks = {};
    const approve = h('button', { type: 'button', class: 'btn primary', disabled: req.length ? true : null }, icon('check'), 'Approve and let Claude run it');
    const update = () => { approve.disabled = !req.every((x) => (x.id === 'delete-data' ? checks[x.id] && checks[x.id].value === (sm.operation || {}).project : checks[x.id] && checks[x.id].checked)); };
    const confirmNodes = req.map((x) => {
      if (x.id === 'delete-data') {
        const inp = h('input', { type: 'text', id: `agent-del-${r.requestId}`, autocomplete: 'off', spellcheck: 'false' });
        checks[x.id] = inp; inp.addEventListener('input', update);
        return field({ id: `agent-del-${r.requestId}`, label: x.label, control: inp, hint: `Type ${(sm.operation || {}).project || 'the project name'} exactly.` });
      }
      const b = h('input', { type: 'checkbox' });
      checks[x.id] = b; b.addEventListener('change', update);
      return h('label', { class: 'check' }, b, h('span', null, x.label));
    });
    approve.addEventListener('click', () => withBusy(approve, async () => {
      const body = { requestId: r.requestId, digest: r.digest, decision: 'approve', confirm: true, approvePublic: !!(checks['public-hostname'] && checks['public-hostname'].checked),
        confirmPrivileges: !!(checks.privileges && checks.privileges.checked), acceptUnverifiedBackend: !!(checks['backend-unverified'] && checks['backend-unverified'].checked),
        confirmOverwrites: req.filter((x) => x.id.startsWith('cloudflare-overwrite:') && checks[x.id].checked).map((x) => x.id.slice('cloudflare-overwrite:'.length)),
        confirmText: checks['delete-data'] ? checks['delete-data'].value : '',
        confirmed: req.filter((x) => x.id !== 'delete-data' && checks[x.id] && checks[x.id].checked).map((x) => x.id) };
      try { await api('POST', '/api/agent-access/decide', body); toast(`Approved ${r.code}. Claude can run it once, until ${r.expiresAt}.`); } catch (e) { toast(e.message, true); }
      await reload();
    }));
    const deny = h('button', { type: 'button', class: 'btn' }, icon('x'), 'Deny');
    deny.addEventListener('click', () => withBusy(deny, async () => {
      try { await api('POST', '/api/agent-access/decide', { requestId: r.requestId, decision: 'deny' }); toast(`Denied ${r.code}.`); } catch (e) { toast(e.message, true); }
      await reload();
    }));
    const ex = sm.exposure || {};
    return h('article', { class: 'card inset agent-req', 'data-request': r.requestId, 'aria-labelledby': `agent-r-${r.requestId}` },
      h('div', { class: 'card-head' }, h('h3', { id: `agent-r-${r.requestId}` }, sm.title || KIND[r.kind] || r.kind), h('span', { class: 'grow' }), plainChip(`Code ${r.code}`, 'info'), plainChip(r.state, TONE[r.state] || 'neutral')),
      h('p', { class: 'small muted' }, `Asked by ${r.tokenLabel || r.tokenId} at ${r.createdAt}. Expires ${r.expiresAt} (UTC). Check that Claude shows you the same code.`),
      ex.public ? h('div', { class: 'callout warn', role: 'status' }, h('p', null, h('strong', null, 'New public exposure. '), ex.text)) : ex.text ? h('p', null, ex.text) : null,
      kv([
        ['Kind', KIND[r.kind] || r.kind],
        app.name ? ['Application', `${app.name}${app.id && app.id !== app.name ? ` (${app.id})` : ''}`] : null,
        app.sourceUrl ? ['Source', `${app.sourceKind || ''} ${app.sourceUrl}`.trim()] : null,
        app.license ? ['Licence (declared)', app.license] : null,
        app.trust ? ['Recipe trust', `${app.trust.level || ''} ${app.trust.status || ''}`.trim(), 'intermediate'] : null,
        sm.ownership ? ['Ownership', sm.ownership.text] : null,
        sm.authentication ? ['Sign-in', sm.authentication.text] : null,
        sm.backend ? ['Backend', sm.backend] : null,
      ]),
      list('What will change', sm.changes),
      list('Services', arr(sm.services).map((x) => `${x.name}${x.role ? ` (${x.role})` : ''}: ${x.image}${x.stateful ? ', keeps data' : ''}`)),
      gate('intermediate', list('Images (pinned)', arr(sm.images).map((x) => `${x.service}: ${x.image}${x.present ? ' (already on this PC)' : ''}`))),
      list('Data volumes', sm.volumes), list('Secrets generated on this PC (names only)', sm.secrets),
      gate('intermediate', list('Networks', sm.networks)), list('Ports', sm.ports), list('Declared privileges', sm.privileges),
      list('Cloudflare', arr(sm.cloudflare).map((x) => `${x.summary}${x.overwrite ? ' (overwrites an existing resource)' : ''}`)),
      list('Findings of the security review', arr(sm.findings).map((x) => `${x.severity}: ${x.message}`)), list('Warnings', sm.warnings),
      list('Kept', sm.kept), gate('intermediate', list('Steps', sm.steps, 'small muted')),
      sm.rollback ? h('p', { class: 'small muted' }, sm.rollback) : null, sm.verification ? h('p', { class: 'small muted' }, sm.verification) : null,
      app.licenseNote ? h('p', { class: 'small muted' }, app.licenseNote) : null,
      confirmNodes.length ? h('div', { class: 'agent-confirm' }, h('h4', null, 'Confirm separately'), confirmNodes) : null,
      h('div', { class: 'actions' }, approve, deny),
      gate('expert', technical([JSON.stringify(r, null, 2)], `Request ${r.requestId} (digest ${r.digest})`)));
  }

  function tokenSection(d, reload) {
    const t = arr(d.tokens)[0];
    const label = h('input', { type: 'text', id: 'agent-label', value: 'Claude Code', maxlength: '60', autocomplete: 'off' });
    const allowApply = h('input', { type: 'checkbox', id: 'agent-apply' });
    const days = h('select', { id: 'agent-days' }, [1, 7, 30, 90].map((n) => h('option', { value: String(n), selected: n === 7 ? true : null }, `${n} day${n > 1 ? 's' : ''}`)));
    const create = h('button', { type: 'button', class: 'btn primary' }, icon('key'), t ? 'Replace the token' : 'Create a token for Claude Code');
    create.addEventListener('click', () => withBusy(create, async () => {
      const scopes = allowApply.checked ? ['read', 'plan', 'apply'] : ['read', 'plan'];
      const ok = await U.confirmDialog({ title: t ? 'Replace the Claude Code token' : 'Create a Claude Code token', okText: t ? 'Replace' : 'Create',
        body: [`Permissions: ${scopes.join(', ')}. Valid for ${days.value} day(s).`, 'The token is stored encrypted for your Windows account in the file below; it is never shown. Programs running as your Windows account can read it, like your browser profile.',
          t ? 'The current token stops working immediately; requests it made are denied.' : ''].filter(Boolean) });
      if (!ok) return;
      try { const r = await api('POST', '/api/agent-access/token', { label: label.value, scopes, days: Number(days.value), confirm: true }); toast(`Token ${r.token.id} created. Claude Code reads it from ${r.clientFile}.`); } catch (e) { toast(e.message, true); }
      await reload();
    }));
    const revoke = t ? h('button', { type: 'button', class: 'btn' }, icon('x'), 'Revoke') : null;
    if (revoke) revoke.addEventListener('click', () => withBusy(revoke, async () => {
      const ok = await U.confirmDialog({ title: 'Revoke the Claude Code token', okText: 'Revoke', danger: true, body: ['Claude Code can no longer use this manager. Waiting requests are denied.'] });
      if (!ok) return;
      try { await api('POST', '/api/agent-access/revoke', { id: t.id, confirm: true }); toast('Token revoked.'); } catch (e) { toast(e.message, true); }
      await reload();
    }));
    return h('section', { class: 'card', 'aria-labelledby': 'agent-token' },
      h('div', { class: 'card-head' }, h('h2', { id: 'agent-token' }, 'Access token'), h('span', { class: 'grow' }), t ? plainChip(t.expired ? 'expired' : 'active', t.expired ? 'err' : 'ok') : plainChip('none', 'neutral')),
      d.damaged ? h('div', { class: 'callout err', role: 'alert' }, h('p', null, 'The agent access file is damaged: no token is accepted. Create a new token to replace it.')) : null,
      t ? kv([['Label', t.label], ['Permissions', arr(t.scopes).join(', ')], ['Created', t.createdAt], ['Expires', t.expiresAt], ['Last used', t.lastUsedAt || 'never'],
        ['Connection file', d.clientFileExists ? d.clientFile : `${d.clientFile} (missing: replace the token)`, 'intermediate']]) : h('p', { class: 'muted' }, 'No token: Claude Code cannot reach this deployment.'),
      t ? h('div', { class: 'actions' }, revoke) : null,
      h('h3', null, t ? 'Replace the token' : 'Create a token'),
      field({ id: 'agent-label', label: 'Label', control: label }),
      h('label', { class: 'check' }, allowApply, h('span', null, 'Allow Claude to run plans after I approve each one here (apply). Without it, Claude can only prepare plans; you install from the New app page.')),
      field({ id: 'agent-days', label: 'Valid for', control: days }),
      h('div', { class: 'actions' }, create));
  }

  function historySection(items) {
    if (!items.length) return null;
    return h('section', { class: 'card', 'aria-labelledby': 'agent-history' }, h('h2', { id: 'agent-history' }, 'Recent requests'),
      h('ul', { class: 'small' }, items.slice(0, 20).map((r) => h('li', null, plainChip(r.state, TONE[r.state] || 'neutral'), ' ', h('strong', null, (r.summary && r.summary.title) || KIND[r.kind] || r.kind), ` (code ${r.code}, ${r.createdAt})`,
        r.result ? h('span', { class: 'muted' }, ` result: ${r.result.ok ? 'ok' : 'failed'}${r.result.operationId ? `, operation ${r.result.operationId}` : ''}${r.result.error ? `, ${r.result.error}` : ''}`) : null))),
      h('p', { class: 'small muted' }, 'Requests are kept in memory for 24 hours; restarting the manager forgets them (an approved plan that was not run must be planned again).'));
  }

  function explainSection(d) {
    return h('section', { class: 'card', 'aria-labelledby': 'agent-explain' }, h('h2', { id: 'agent-explain' }, 'What Claude Code can and cannot do'),
      h('ul', { class: 'small' },
        h('li', null, 'Read: status, the catalog, installed applications, containers, routes and drafts; resolve an application name or link.'),
        h('li', null, 'Plan: import a link or pasted Compose file into a draft, prepare an installation or integration plan, ask you to approve it.'),
        h('li', null, 'Apply (only with that permission): run a plan once, after you approved exactly that plan here. Rollbacks need their own approval.'),
        h('li', null, 'Never: approve anything, set passwords or secrets, choose host folders, change Cloudflare, authentik or AI credentials, remove or update installed apps, or use this browser session.')),
      gate('intermediate', kv([['Manager address', d.manager], ['Approval window', `${d.approvalMinutes} minutes per plan`], ['Permissions', h('ul', { class: 'small' }, Object.entries(d.scopes || {}).map(([k, v]) => h('li', null, h('strong', null, `${k}: `), v)))]])),
      h('p', { class: 'small muted' }, 'Install the Claude Code skill with integrations\\claude-code\\install-skill.ps1 from the manager folder; see docs\\claude-code.md.'));
  }
})();

# Claude Code integration: agent access and the `/dtc` skill

Claude Code (or another local agent) can discover, plan and, after a person's approval in the browser, run DTC
installations. It operates DTC; it never bypasses it. Setup and usage: [integrations/claude-code/README.md](../integrations/claude-code/README.md).

Status (2026-11-20): implemented and tested on Windows 11 + Docker Desktop (`tests\Test-AgentAccess.ps1`, 81 checks:
unit, installer, a throwaway manager against the Cloudflare mock, and a disposable two-service deployment;
`tests\Test-AgentBrowser.ps1`, 13 checks: the Claude Code page in headless Edge). Not run against a production manager,
a real Cloudflare account or a real authentik through the agent API.

## Why a separate API

Before this change the manager only knew browser sessions: a one-time launch link sets an HttpOnly, SameSite=Strict
cookie, and every change needs a same-origin `Origin`, a per-session CSRF token and `confirm: true` from the same
session that made the plan. A command-line agent could only have used that by scraping the session or the launch
link, and it could then also approve its own plans. The agent API gives agents their own credential with fewer rights
and moves approval to a different principal: the person in the browser.

## Components

| Part | File | Role |
| --- | --- | --- |
| Tokens, scopes, policy, digests, confirmations, connection file | `lib\AgentAccess.psm1` | pure functions + the token store |
| Agent API, approval state, summaries, browser endpoints | `webui.ps1` ("Agent access" section) | reuses the existing handlers |
| Claude Code page | `webui\agent.js` | create/revoke the token, approve/deny requests |
| Client | `.claude\skills\dtc\scripts\dtc.ps1` | HTTP to `/api/agent/*` only |
| Skill | `.claude\skills\dtc\SKILL.md` + `references\` | workflow and rules for Claude |
| Installer | `integrations\claude-code\install-skill.ps1` | copies the skill to the user's or a project's skills folder |
| Tests | `tests\Test-AgentAccess.ps1`, `tests\Test-AgentBrowser.ps1` | everything above; the page in headless Edge |

## Tokens

- Created only on the Claude Code page (browser session + CSRF + `confirm`). One token per deployment: a new token
  revokes the previous one and denies everything it asked for.
- `dtca_` + 256 random bits. The manager stores `{ id, label, sha256, scopes, installPath, createdAt, expiresAt,
  lastUsedAt }` in `%LOCALAPPDATA%\TraefikProxy\agent-access.json` (restricted ACL; `-AgentAccessFile` overrides). A
  damaged or unknown store accepts no token.
- The value is written once, DPAPI-encrypted (CurrentUser, entropy `dtc-agent-access/client/v1`), to
  `%LOCALAPPDATA%\TraefikProxy\agent\dtc-agent-<port>.json` (restricted ACL; `-AgentClientDir` overrides) together with
  the manager address, token id, scopes and expiry. It is never returned to the browser, printed or logged.
- Bound to the install folder the manager has open, valid 1-90 days (default 7), revocable.

| Scope | Endpoints |
| --- | --- |
| `read` (always) | `GET status, catalog, apps, applications, containers, services, claims?hostname=, resolve?q=, drafts, draft?id=, operation?id=, approval?id=` |
| `plan` (always) | `POST import, catalog-draft, draft/web, plan, integration/plan, rollback/plan, approval/request, verify` |
| `apply` (optional) | `POST apply` |

All under `/api/agent/`; the table in `Get-AgentRoutePolicy` is the only source. Each POST has a field whitelist
(`Get-AgentBodyFields`); `confirm`, `confirmOverwrites`, `confirmPrivileges`, `acceptUnverifiedBackend` and
`switchToIntegrated` never pass from an agent. Settings an agent may set in a plan are plain ones (text, boolean, time
zone, ...); passwords, secrets, generated and derived values and host folders are refused (403).

## Request handling

`Invoke-Request` checks the Host header (DNS rebinding) for every request, then sends `/api/agent/*` to
`Invoke-AgentRequest` before the session check:

1. A `Cookie` or `Origin` header: 403 (browser requests never reach the agent API).
2. `Authorization: Bearer <token>`: missing, malformed, unknown, expired, other deployment or damaged store: 401
   with a reason code; refusals are audited without the value.
3. Unknown endpoint: 404. No deployment open: 409. Missing scope: 403.
4. POST bodies: JSON only, whitelisted fields, then the existing handler (`Invoke-ProvisionImport`,
   `Invoke-ProvisionPlan`, `Get-IntegrationPlan`, `Invoke-ProvisionVerify`, ...).

The browser API (`/api/...`) is unchanged: it still needs the session cookie, and a bearer token gets 401 there.

## Plans, approvals, apply

```
agent: plan / integration/plan / rollback/plan
   -> the existing plan (stored server-side, single use) + agent.planId, digest = SHA-256(kind, planId, summary, plan),
      code (12 hex), expiresAt (15 min), summary (built on the server from the stored plan)
agent: approval/request {planId, digest}        -> requestId, state pending          (same plan: same request)
person (browser, Claude Code page): decide {requestId, digest, approve|deny, confirm, separate confirmations}
agent: approval?id=  (poll)                     -> pending | approved | denied | used | expired
agent: apply {requestId}                        -> runs once with the person's confirmations; result recorded
```

- The summary the person approves is built from the plan the server stored, never from text the agent sent: identity,
  source, licence (declared) and trust, ownership, services and roles, pinned images, volumes, secret names, networks,
  ports, privileges, exposure, sign-in, Cloudflare actions (overwrites flagged), findings, warnings, steps, backup,
  rollback and verification notes, and the separate confirmations required.
- Separate confirmations, checked on the server (`Test-AgentConfirmations`): a new public hostname (provision with
  `public`, integration with `publish`, taken from the request, not from whether Cloudflare records already exist),
  declared privileges, each Cloudflare overwrite (by action id), a backend that failed its test (integrations),
  deleting data (rollback; the project name typed in the browser), and everything the agent chose on the person's
  behalf: each acknowledged security finding and sign-in choice (`ack:<id>`; in the browser flow these are the
  person's own ticks), the setting values it supplied (`agent-settings`, values shown), extra ports opened to the
  network (`lan-ports`) and reused data volumes (`reuse-data`).
- An approval is bound to the plan id, the digest, the token that asked and the plan's expiry. It is consumed before
  anything runs; a retry gets 409 with the recorded result (operation id), so a lost answer never causes a second
  run. Denied, expired, replaced-token and revoked-token requests cannot run.
- The existing apply paths keep their own checks: the installation folder must still be empty, Traefik validation in a
  throwaway container, integration plans are recomputed and refused when the configuration or Cloudflare changed,
  Cloudflare overwrites need their ids, authentik-protected apps are published only after the sign-in challenge passed.
- State is in memory (like every other plan in the manager): a restarted manager forgets plans and approvals.

## Source resolution (`GET /api/agent/resolve?q=`)

No download: `Get-AppSourceKind`, `Test-ImportUrl -SkipDns`, the catalog (id, name, aliases, image, upstream link),
DTC-managed apps, integrated/observed applications, `docker ps -a` (names, images, Compose project, state) and existing
drafts. `next` is one of `catalog-draft`, `import`, `ask-existing-or-new`, `ask-which-one`, `find-official-source`,
`ask-for-supported-source`.

## Threat model and limits

| Threat | Control |
| --- | --- |
| An agent (or a prompt injection it read) installs, publishes or deletes something | Writes need `apply` **and** a person's approval of that exact plan in the browser; destructive and exposing choices need separate confirmations; the skill treats all fetched content as data |
| An agent approves its own plan | Approvals only through the browser API (cookie + CSRF + Origin); the agent API has no decide endpoint; bearer tokens never open the browser API |
| A web page talks to the agent API | Loopback only, Host check, no CORS, any `Origin` or `Cookie` header refused, token required |
| Token theft | Hash only on the manager side; DPAPI file with a restricted ACL; short lifetime; revocation; bound to one deployment; scopes |
| Plan substitution between review and run | Server-side plan, digest bound approval, single use, expiry, existing re-checks at apply |
| Secret disclosure | Responses carry secret names only (tested against the real `.env` values); the client redacts token, key and JWT shapes; credential files are never read by the skill |
| Agent bypasses DTC (docker, Compose, Traefik, Cloudflare directly) | Not technically preventable for a process running as the same Windows user: the skill forbids it and the client cannot do it (statically tested). Use Claude Code permissions to deny `docker` and file edits outside the project if you want an enforced boundary |

**Same-user limit.** Anything that runs as your Windows account can decrypt DPAPI data for that account, read the
launch-link file and use your browser profile. The agent API does not change that boundary; it removes the reasons for
an agent to cross it and makes approval a separate, auditable act. Keep the token short-lived and grant `apply` only
when you want Claude to run plans. Optional hardening in Claude Code's settings (`permissions.deny`), for example
`Read(~/AppData/Local/TraefikProxy/launch.url)`, `Read(~/AppData/Local/TraefikProxy/sessions.json)` and
`Bash(docker:*)`: such rules limit Claude's own tools; they are not an operating-system boundary (a shell command can
still read files), so they reduce mistakes rather than stop a determined process.

Security review (2026-11-20, before the first commit): an independent review found the approval summary did not show
agent-chosen settings, LAN ports or reused data, derived integration exposure from Cloudflare actions, let agent
acknowledgements stand in for the person's, allowed control characters from request paths into the audit log, did not
validate the time zone, missed junctions above the skills folder and showed approvals of other deployments. All were
fixed and are covered by tests.

## Not available to agents (gaps)

Updating, restarting, backing up, restoring or removing installed apps; protecting/unprotecting existing routes and
integrations (`/api/identity/protect*`, `/api/integrations/protect`); switching Observed to Integrated; removing
integrations; Cloudflare Access for provisioned apps (an existing limitation of New app, not of the agent API:
provisioning passes no Access e-mails, so `cloudflare-access` is blocked unless an Access application already protects
the hostname; use authentik or the app's own sign-in); AI assistance; credentials and settings; Setup,
Cloudflare, Backups and Projects. Each would need its own reviewed endpoint, summary and approval kind. Persistent
approvals across manager restarts and a native OIDC wiring are not planned here.

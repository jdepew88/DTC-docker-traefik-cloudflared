# Claude Code integration (`/dtc`)

A Claude Code skill that installs self-hosted applications **through** DTC: Claude resolves the application,
prepares a DTC plan (Compose project, Traefik route, authentik ForwardAuth, Cloudflare publication), shows you the
plan, and runs it only after you approve that exact plan in the Deployment Manager. Claude never edits Compose,
Traefik, authentik or Cloudflare configuration itself, and it cannot approve anything.

Design, API and security model: [docs/claude-code.md](../../docs/claude-code.md).

## What you need

- A DTC deployment with the Deployment Manager running on this PC (tray icon or `START-HERE.cmd`), in a version that
  has the **Claude Code** page (the agent API). Older managers answer "no agent API": upgrade the deployment first.
- Claude Code on the same Windows account.

## 1. Install the skill

Inside a DTC repository checkout nothing needs installing: Claude Code loads `.claude/skills/dtc` from the project.
To use `/dtc` from anywhere, install it into your personal skills folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\integrations\claude-code\install-skill.ps1
```

| Option | Effect |
| --- | --- |
| (none) | `%USERPROFILE%\.claude\skills\dtc` (or `%CLAUDE_CONFIG_DIR%\skills\dtc`) |
| `-Scope Project -ProjectPath <folder>` | `<folder>\.claude\skills\dtc` |
| `-WhatIf` | shows what would happen |
| `-Force` | replaces a different installed copy without asking (the old copy is moved to `dtc.backup-<timestamp>`) |
| `-Uninstall` | moves the installed copy to a backup folder |

Running it again with the same version does nothing. It never follows links or junctions and changes nothing but
that one folder.

## 2. Connect it to your manager (once)

1. Open the Deployment Manager and go to **Claude Code**.
2. **Create a token for Claude Code.** Choose how long it is valid (1 to 90 days). Tick **Allow Claude to run plans
   after I approve each one here** only if you want Claude to apply plans; without it Claude prepares plans and you
   install from the New app page.
3. The manager stores only a hash of the token and writes the token, encrypted with DPAPI for your Windows account,
   to `%LOCALAPPDATA%\TraefikProxy\agent\dtc-agent-<port>.json`. The skill's client reads it from there. The token
   is never shown, printed or logged.

Several managers on different ports: the client asks you to choose (`-Manager http://127.0.0.1:<port>`). A
connection file elsewhere: set `DTC_AGENT_CONNECTION` to its path.

Revoke the token on the same page at any time; creating a new token replaces the old one.

### Permissions

| Permission | Allows |
| --- | --- |
| `read` (always) | status, catalog, installed apps, applications, containers, routes, hostname claims, drafts, operations; resolving a name or link |
| `plan` (always) | importing a link or pasted Compose into a draft, answering a draft's web port, installation, integration and rollback plans, asking for approval, re-running verification |
| `apply` (optional) | running a plan **once**, only after you approved exactly that plan on the Claude Code page |

Never available to Claude: approving, setting passwords or secrets, choosing host folders, Cloudflare/authentik/AI
credentials, updating or removing installed apps, protecting existing routes, anything on Setup, Cloudflare, Backups
or Projects.

## 3. Use it

```
/dtc status
/dtc install Mealie and publish it at recipes.example.com
/dtc install Apache Guacamole at remote.example.com, protect with authentik
/dtc install https://github.com/example/project
/dtc inspect the existing Orchestra container and propose an integrated route
```

What happens:

1. Claude checks the manager (`status`) and resolves the application: catalog first, then what already runs on this
   PC, then the official upstream source. Ambiguous names, existing copies and unofficial sources are questions for
   you, not guesses.
2. Claude imports or selects the source as a DTC draft and prepares a plan with your choices.
3. Claude shows the plan: application and source, pinned images, services, volumes, generated secrets (names only),
   networks, ports, ownership, route, sign-in, Cloudflare changes, new public exposure, findings, rollback and
   verification, and a code such as `3f2a-91c0-7d4e`.
4. If you want it, Claude requests approval. Open **Claude Code** in the manager, check the code, tick the separate
   confirmations (new public hostname, privileges, Cloudflare overwrites, deleting data) you agree to, and press
   **Approve** or **Deny**. Plans expire after 15 minutes.
5. With the `apply` permission Claude runs the approved plan once, then verifies every stage and reports each as
   passed, failed or not tested.

### Examples in detail

- **Mealie** is in the catalog: Claude uses the curated entry, plans `public` access at your hostname (it must be in
  one of the deployment's Cloudflare domains) with authentik in front when Identity & Access is ready.
- **Apache Guacamole** is not in the catalog. Claude checks whether it already runs (it may have been installed
  earlier), proposes the official images, and tells you about manual steps (database schema initialisation,
  connection setup) before any plan. If it already runs, Claude offers an integrated route instead of a second copy.
- **A GitHub link** is imported through DTC's importer (allow-listed hosts, digest-pinned images, security review).
  Not every GitHub project has a supported Docker deployment: repositories that only build from source, need host
  networking, devices, extra UDP/TCP ports or private registries are reported as unsupported.
- **An existing Docker app** (Portainer, Arcane, plain Compose): Claude plans a DTC-owned route to its container
  (DTC Integrated). The container and its Compose project are never changed; protect or remove the route later on
  the Applications page.

## Troubleshooting

| Client says | Do |
| --- | --- |
| No DTC agent connection found | Create a token on the Claude Code page (the manager must be running). |
| has no agent API | The manager is older than this integration: upgrade the deployment. |
| did not answer | Start the manager (tray icon > Open Dashboard, or `START-HERE.cmd`). |
| token is not valid / expired | Create a new token on the Claude Code page. |
| does not have the 'apply' permission | Replace the token with "apply" ticked, or install from the New app page. |
| Waiting for approval | Approve the request code on the Claude Code page. |
| approval expired | Ask Claude to plan again; approvals live as long as their plan (15 minutes). |

## Security notes

- The agent API listens on `127.0.0.1` only, checks the Host header, refuses browser cookies and Origin headers, and
  accepts only the token's scopes. The browser API never accepts the token.
- The token file is readable by programs running as your Windows account (like your browser profile). Give it a short
  lifetime, revoke it when you do not use Claude with DTC, and do not grant `apply` unless you want Claude to run plans.
- Every approval is bound to the plan's digest, the token that asked and the plan's expiry, and runs once. A
  restarted manager forgets pending approvals.

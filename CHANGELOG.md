# Changelog

Versions are the manager version (`ManagerVersion` in `lib\TraefikProxy.psm1`, shown on the Overview and by
`GET /api/status`). Earlier history is in the Git log.

## 1.6.1 (2026-12-17): application removal and contextual validation

A maintenance release. Upgrading from 1.6.0 (or 1.4.2 / 1.5.0) is a manager-only upgrade: no container is recreated and
no configuration file is changed. See [docs/app-removal.md](docs/app-removal.md).

- **Remove… on every application row** (Applications): one previewed flow with three operations.
  - **Unpublish:** the route, the DNS record and tunnel hostname route DTC created, the Cloudflare Access application
    DTC created and the authentik ForwardAuth are removed. The application keeps running with its data.
  - **Uninstall:** also removes the containers and DTC's record. Data and images are kept.
  - **Remove everything:** also deletes, only where chosen, the application's dedicated data (volumes; folders inside
    its own folder), its unused images and the authentik application and provider DTC created for it.
- **Ownership is respected.** Only DTC-managed applications can be uninstalled. Integrated, observed and
  outside-Docker applications can be unpublished only. DTC's stack and the authentik installation are never removed
  here.
- **Shared resources stay.** Never removed:
  - volumes, folders and images another container uses, running or stopped;
  - folders outside the application folder (media, recordings);
  - backups and the shared proxy network;
  - the Cloudflare Tunnel itself (only the hostname's route is removed);
  - authentik providers another application uses, and authentik's outpost, users, groups and policies.
- **The preview is exact.** Every resource is marked Remove, Delete permanently, Keep (with the reason) or Do by hand.
  - A permanent deletion names the volumes and folders and needs the project name typed.
  - Without a DTC backup, the preview says that deleted data cannot be recovered.
  - The text follows the detail level.
- **Partial failures are safe.** Steps run in order: recovery point, routes with Cloudflare, authentik, containers,
  then the chosen data and images. Each step reports done, skipped, failed or not run. Review again finishes what is
  left without repeating anything.
  - authentik being unreachable is reported as a failure, never as success, and its cleanup stays retryable.
- **Contextual validation in route previews.** A change lists its own findings, marked new or existing.
  - Errors of other services stay visible, because they block every change.
  - Other services' unchanged findings are collapsed. Before, removing one route listed every warning of the
    deployment.
  - Generic reminders are labelled Reminder.
- **Tests:** Test-AppRemoval (live behind a new test Docker guard that refuses any change outside the test) and
  Test-RemovalBrowser.

## 1.6.0 (2026-12-16): interface consolidation

Includes 1.5.0, which was never installed separately. Upgrading from 1.4.2 or 1.5.0 is a manager-only upgrade
(no container is recreated, no configuration file is changed).

Fewer places to perform operations, not fewer operations. Every earlier address still opens its page.

- **Navigation:** sidebar groups Manage (Overview, Applications, Published Services, Identity & Access),
  Infrastructure (Cloudflare, Traefik), Maintenance (Backups, Diagnostics, Settings, Claude Code) and Resources (Help &
  Learning). Detail levels are named Beginner, Intermediate, Advanced and Expert (saved choices carry over).
- **Overview:** one page with the Infrastructure Explorer. One status from the core health model; Docker, Traefik and
  cloudflared foundation cards (the socket proxy as Docker's supporting component; cloudflared "Local only" without a
  tunnel); key figures; one Needs attention list; one Verify end to end button. The request flow draws only
  configured components, DNS as a lookup, authentik ForwardAuth as a side call, each middleware from Advanced, and the
  backend by kind (container, this PC, LAN device). `#explorer` opens the Overview at the request flow.
- **Applications:** one list joining runtime state and ownership (DTC Managed / Integrated / Observed, route only,
  outside Docker), with Open application, Configure security, containers with images and ports as Docker reports
  them, routes, ownership-gated actions and search. Starting, stopping, logs and the expected state moved here from
  the Overview. Two tabs: All applications and Add application (catalog, link, Compose, Unraid template, existing
  containers, services outside Docker).
- **Published Services:** "Route loaded" is configuration; backend, local and public reachability come only from
  checks (Check health, Check all). Traefik router, rule, entry points and middleware order at Advanced. One Add
  published service. Search.
- **Identity & Access:** an authentik administration bar (the local address only when authentik answered there) and
  the authentication policy of the selected route: provider, middleware order, provider connectivity, Cloudflare
  Access, Turnstile (not managed by DTC: bot protection, not sign-in) and the application's own login.
- **Health accuracy:** the Traefik dashboard's local and public addresses each show verified, unreachable,
  configured, not configured or not checked; "Public + local" is no longer claimed from configuration.
- **Responsiveness:** leaving a page cancels its slow read-only requests and the server skips reads whose browser has
  gone (the server stays single-threaded); the Overview's three requests share one Docker / Traefik reading.
- **Local server keep-alive** (also in 1.5.0): fixes pages that stayed blank when a browser gave up on new loopback
  connections.

## 1.5.0 (2026-12-01)

A consolidated release: the modular catalog, health layers, the simplified integration workflow and the responsive
manager. Upgrading from 1.4.2 is a manager-only upgrade (no container is recreated); see "Upgrading" below.

### Health: core infrastructure apart from optional applications

- **Core infrastructure decides the deployment status:** DTC Manager, Docker engine, Traefik, the Docker socket
  proxy and cloudflared (only when the tunnel is used). Nothing else can mark DTC as failed.
- **Optional subsystems** (authentik, Cloudflare Access, Portainer / Arcane) report failures with the routes they
  affect.
- **Applications** have lifecycle states: running, starting, stopped, not started, paused, failed, missing,
  external. A stopped application is grey, never an infrastructure failure. The stop reason comes from evidence
  (Docker events, exit codes, bulk stops such as Docker Desktop quitting, out-of-memory kills).
- **Expected state per application** (On demand, Always running, Manual / external, Disabled) in
  `config\app-preferences.json`. Only an app marked Always running raises an alert when it stops.
- **DTC never starts a container on its own.** Start / Stop / Restart apply only to applications DTC installed, act
  on their own Compose project, and ask again before stopping the server that protected routes depend on.
- **Request-path health** reports a stopped backend as "unavailable because it is stopped" instead of a broken
  path. The Infrastructure Explorer's application hop no longer turns red for stopped applications.
- **New endpoints:** `GET /api/health`, `GET /api/health/resources`, `POST /api/apps/preference`;
  agent `GET /api/agent/health`; skill command `dtc.ps1 health`.
- **Docs:** [docs/health-model.md](docs/health-model.md).

### Integration workflow: primary domain, subdomains, existing routes

- **Primary domain** and default sign-in method in Settings (inherited from the single Cloudflare domain when not
  set). Hostnames are entered as a subdomain with the domain shown as a fixed suffix; a pasted full hostname is
  normalized and a doubled suffix is collapsed.
- **Findings are shown once:** stable ids (`hostname.conflict`, `publication.unauthenticated`,
  `network.attached-manually`, `backend.plain-http`, ...), limited to the change being reviewed, errors first. The
  preview no longer lists warnings that belong to other routes.
- **Existing routes of the same application are updated in place** instead of being mirrored as a conflict with a
  hidden removal. Evidence is the target container or a Windows port the application publishes; a route owned by
  another integration is always a conflict. DNS, tunnel routes and authentik objects that already match are reused
  and listed as such; a second preview of an applied change is "up to date".
- **Cloudflare Access is used only when chosen.** An update keeps the existing route's Access unless the request
  chooses a sign-in method.
- **Live network membership:** a container attached to the shared network by hand (not in its Compose file) is
  reported so the attachment can be made persistent.
- **Plain HTTP backends** get a note, and HTTPS backends with unverified certificates a warning.
- **Rollback of an update** restores the previous route definition exactly (sign-in, owner and publication).
- **Docs:** [docs/integration-workflow.md](docs/integration-workflow.md).

### Modular catalog and external repositories

- **66 manifests** (63 offered, 2 reference building blocks, 1 retired), grouped in sections, with bundles and a
  catalog index.
- **LinuxServer.io repository adapter** (documented API, cached) with verification classes. Every recipe states its
  static and live test status.
- **Engine support for a shared network namespace** (`networkMode: service:<gateway>`) and `NET_ADMIN`, used by
  Deluge through a Gluetun VPN gateway (fail closed).
- **Installer fix:** 1.4.2 did not ship 15 of the curated recipes; every recipe is now installed.
- **Docs:** [docs/modular-catalog.md](docs/modular-catalog.md),
  [docs/catalog-inventory.md](docs/catalog-inventory.md).

### Responsive manager

- **Navigation:** a collapsible sidebar (expanded, compact, hidden) and a phone drawer.
- **Services page:** table, combined and list layouts chosen by the available width, an overflow menu, and
  connection methods (public hostname, direct published port, Docker backend) with copy controls.
- **Docs:** [docs/interface.md](docs/interface.md).

### Claude Code integration

- **Skill:** the `/dtc` skill prefers subdomains, understands update mode and its findings, and has `health` and
  `domain` commands.

### Fixes

- **StrictMode crashes fixed:** the identity status endpoint, and older routes without a display name.
- **Compose paths are read safely:** paths taken from container labels are read only when they are local drive paths
  to YAML files of at most 1 MB, never network shares.
- **Package hygiene:** the public LICENSE attribution is no longer reported as a private value.

### Upgrading

Follow "Upgrading the manager on an installed instance" in the README:

1. **Back up:** Backups > "Download full backup (.zip)".
2. **Dry run:** `install.ps1 -InstallPath <deployment> -DryRun`.
3. **Install:** `install.ps1 -InstallPath <deployment>` without `-Start`. Only manager files are updated, and
   Traefik, cloudflared and the applications keep running. Then restart the manager.

Nothing needs to be migrated. The new settings (`deployment.primaryDomain` and `deployment.defaultAuth` in
`setup.json`) and `config\app-preferences.json` are optional, and 1.4.2 ignores them.

**Rollback:** `install.ps1 -InstallPath <deployment> -Rollback` restores the previous package files from
`backups\<timestamp>\`, then restart the manager. Routes updated by 1.5.0 keep working under 1.4.2.

### Known limitations

See "Known limitations" in the README and the limitations sections of the health-model and integration-workflow
documents.

# Changelog

Versions are the manager version (`ManagerVersion` in `lib\TraefikProxy.psm1`, shown on the Overview and by
`GET /api/status`). Earlier history is in the Git log.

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

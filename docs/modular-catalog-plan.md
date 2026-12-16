# Modular catalog and repositories: initial implementation plan (2026-11-28)

Branch `feature/modular-catalog-repositories`, worktree `traefik-cloudflared-windows-modular-catalog`, created from
`development` f05ea4e (= DTC 1.4.2, the same tree as `main` 55651f9). The installed production manager (1.4.2, port
8190), its containers, data, routes, Cloudflare configuration, LAN access and the private authentik customization are not
touched by this work.

## 1. Audit: what already exists

| Area | Where | State |
| --- | --- | --- |
| Curated catalog engine (manifests, validation, digest-pinned images, modular Compose stacks, `dtc-stack.json`, backup/restore, removal) | `lib/AppCatalog.psm1`, `catalog/apps/*.json` (36 manifests) | Released (1.3.0+) |
| Universal provisioning engine: import -> draft -> security review -> plan -> approval -> apply with journal and rollback | `webui.ps1` `/api/provision/*`, `lib/ProvisionPolicy.psm1`, `lib/Recipes.psm1` | Released |
| External source importers: Docker Hub, GitHub repo/file, Unraid XML, awesome-selfhosted, OCI registries (GHCR, Quay, lscr.io image names), pasted Compose | `lib/AppSources.psm1`, `lib/SafeFetch.psm1` (allow-list, SSRF guard, size limit, redirect checks) | Released |
| Four detail levels (beginner / intermediate / advanced / expert), kept per browser | `webui/logic.js`, `webui/ui.js` | Released |
| Host resource panel (free RAM/disk) | `/api/system/resources` | Released |
| External managers (Portainer, Arcane) as optional connectors | `lib/ExternalManagers.psm1` | Released |
| Restricted socket proxy (`tecnativa/docker-socket-proxy`, per-app, read-only) | catalog manifests (Dozzle, Diun, WUD, CrowdSec) and the core stack | Released |
| Add application (discover running apps, connect a service, first-run initialization) + Apache Guacamole recipe | `feature/universal-application-onboarding` b6cad52 | **Unmerged** |
| Claude Code `/dtc` skill + approval-gated agent API | `feature/claude-dtc-skill` 42203a1 | **Unmerged** (based on 1.3.0) |
| Responsive manager / Services layouts | `feature/services-ui-and-navigation` d9b54a7 | Unmerged, not needed here |
| Networking v2 (Pi-hole dual routing) | `feature/networking-v2-pihole-dual-routing` da752e9 | Unmerged, not needed here |
| OmniVoice adoption | `feature/omnivoice-adoption` 4d720c6 | Unmerged, not needed here |

**Integration decision.** This assignment extends "the existing Add Application workflow" and "the existing DTC Claude
Code skill". Both exist only on unmerged branches. They are merged (not rebased, not modified) into this branch:
`ea8288d` merges onboarding, `ee6a57f` merges the skill. The four conflicts were purely additive (README rows, CSS
blocks, one navigation line, two `Import-Module` lines) and were resolved by keeping both sides. The source branches are
unchanged. Merging this branch therefore also merges those two; they should be reviewed together or merged first.

Overlap with the other unmerged branches: `services-ui` edits `webui/app.css`, `app.js` (navigation) and `pages.js`
(expect small textual conflicts); `networking-v2` touches the Pi-hole manifest area of provisioning (expect a conflict
only if both change `catalog/apps/pihole.json`, which this branch does not).

## 2. Gap analysis against the assignment

| Requirement | Existing | Missing / to build |
| --- | --- | --- |
| 56-app curated catalog | 28 of the 56 already have manifests (plus Diun, HFS, OpenLDAP, Traefik Manager, echo, building blocks) | 28 new manifests; a `downloading` category; catalog sections; Rex identity confirmation |
| Layer separation (core / integrations / verified catalog / external) | implicit | explicit `layer` in the repository and catalog index, documented component inventory |
| LinuxServer.io as a first-class repository | lscr.io image names only (no metadata) | adapter on the documented LinuxServer API (`api.linuxserver.io/openapi.json`: `GET /api/v1/images?include_config=true&include_deprecated=true`), URL resolution for docs/www/GitHub/Docker Hub/lscr.io/ghcr.io forms, PUID/PGID/TZ/UMASK conventions, cache |
| Generic repository adapter interface | importers are functions keyed by link kind | `lib/Repositories.psm1`: adapter registry with an explicit capability matrix; every adapter returns the same draft manifest and goes through the existing provisioning engine |
| Repository cache | none | per-adapter cache file, TTL, manual refresh, last success, stale flag, offline browsing, graceful failure, never pulls |
| Verification classifications | `testStatus` static/live | derived classification: DTC Verified / Recipe Available / External Repository / Custom Import / Limited Compatibility |
| Bundles | none | `catalog/bundles.json` referencing ids; combined resource and dependency plan; individual deselection |
| Resource awareness | per-app memoryMB/diskMB, host free RAM/disk | download size from registry manifests, measured vs upstream vs unknown labels, bundle totals, insufficient-resource warnings, shared images |
| Four configuration levels | 4 UI levels | labelled Beginner / Intermediate / Advanced / Expert; level switching already preserves form state (settings are kept in the draft, not the form) |
| Package hygiene | none | `tests/Test-PackageHygiene.ps1`: forbidden file types, size budget, personal values |
| Claude skill | `/dtc` skill resolves Docker Hub/GitHub/Unraid links | resolve LinuxServer.io links and names through the same agent API; skill docs |

## 3. Architecture changes

- **No reorganisation of working code.** `catalog/apps/*.json` stays the recipe store (one small file per application,
  individually maintainable). New: `catalog/index.json` (generated, sections + classification, used for offline
  browsing and size accounting), `catalog/bundles.json`, `catalog/repositories.json` (adapter definitions, no data).
- **One execution path.** A LinuxServer.io import produces an `imported` draft manifest exactly like a Docker Hub import
  and is installed by `/api/provision/*` after the existing security review. A curated entry is installed by the same
  engine via `catalog-draft`. Nothing new runs containers.
- **Payloads stay upstream.** The package contains manifests and templates only. Images are pulled by `docker compose
  pull` during an approved apply. Repository refreshes download metadata only, into the deployment's cache folder
  (`<install>\cache\repositories\`), which is not part of the package.
- **Socket proxy.** Keep `tecnativa/docker-socket-proxy` as the single implementation; document
  `lscr.io/linuxserver/socket-proxy` (a maintained fork of the same design with the same environment switches) as an
  evaluated, compatible alternative rather than adding a second proxy.

## 4. Risks

- Several requested applications cannot be fully supported on Windows Docker Desktop (host networking, TUN, USB tuners,
  multicast, privileged containers). They are catalogued with `limited` or `unsupported` and a clear explanation, or as
  "connect an instance on a Linux host".
- Live deployment of every new application is not feasible on a 32 GB PC with production running; representative
  applications are deployed sequentially and disposably; the rest are statically validated and labelled as such.
- "Rex" is ambiguous; the most likely project is `debridmediamanager/rex`. It is catalogued as not installable until
  its identity is confirmed.

# Modular catalog and application repositories

DTC ships recipes, not payloads. The installation package holds the manager, its scripts, a few hundred kilobytes
of application recipes and their metadata. Docker images, databases and media come from their own registries and
folders when you choose an application and approve its plan, never before.

See also: [catalog-inventory.md](catalog-inventory.md) (every application, generated from the recipes),
[app-catalog.md](app-catalog.md) (how a catalog app is installed and managed), [universal-apps.md](universal-apps.md)
(imports), [provisioning.md](provisioning.md) (plan, approval, journal, rollback), [claude-code.md](claude-code.md).

## Four layers

| Layer | What | Where | Installed by default |
| --- | --- | --- | --- |
| A. Core platform | Manager (web UI, local API, agent API), Traefik, optional Cloudflare Tunnel, restricted socket proxy, configuration, deployment engine, catalog engine, backups, diagnostics | `webui.ps1`, `lib\*.psm1`, `webui\`, `compose.yaml`, `traefik\`, `install.ps1` | Yes. Cloudflare Tunnel is optional: local and LAN-only deployments work without it. |
| B. Optional integrations | Arcane, Portainer, authentik, Tailscale | Catalog entries plus connectors (`lib\ExternalManagers.psm1`, `lib\Authentik.psm1`) | No. Offered in setup and later; an existing instance is offered for integration instead of a second copy. DTC never needs Arcane or Portainer. |
| C. DTC Verified catalog | Curated recipes with pinned images, compatibility notes and test evidence | `catalog\apps\<id>.json`, `catalog\index.json`, `catalog\bundles.json` | Recipes only (text). |
| D. External repositories | LinuxServer.io, Docker Hub, GitHub, Unraid templates, OCI registries, pasted Compose, image names | `lib\Repositories.psm1`, `lib\AppSources.psm1`, `lib\SafeFetch.psm1` | Adapters only; metadata is fetched on demand into the deployment's cache. |

There is one execution path. A curated entry becomes a plan through `/api/catalog/plan` or a New app draft
(`/api/provision/catalog`). Everything from layer D becomes an `imported` draft (`/api/provision/import`). Both are
reviewed by `lib\ProvisionPolicy.psm1`, planned, approved, applied with a journal and rolled back by the same
engine. No adapter starts containers.

### Directory layout

The working layout is kept: it already separates the layers, and reorganizing it would only break upgrades.

```
DTC (installation folder)
  webui.ps1, install.ps1, compose.yaml        core manager, installer, core stack
  lib\                                        engine modules (Repositories.psm1 = adapters, cache, classes, bundles)
  webui\                                      browser interface (repositories.js = external repositories, bundles)
  catalog\apps\<id>.json                      one recipe per application (66; 1-9 KB each)
  catalog\index.json                          generated index: sections, classes, resources, download sizes
  catalog\bundles.json                        bundles: references to recipe ids only
  scripts\Build-CatalogIndex.ps1, Export-CatalogInventory.ps1
  config\repositories.json                    (deployment) repository preferences, created when changed
  cache\repositories\linuxserver.json         (deployment) cached LinuxServer.io index, about 450 KB, never shipped
DockerProjects\ (or any folder or drive you choose per app)
  <app>\compose.yaml, compose.<component>.yaml, .env, dtc-stack.json, README.md, config\   created when installed
```

Larger optional recipe collections can later be distributed as separate downloads that drop more files into
`catalog\apps` (the loader reads every valid manifest there). No DTC release is needed when LinuxServer.io adds an
image: the adapter reads the live index.

## Repository adapters

| Source | Search | Browse | Resolve links | Metadata | Deployment template | Validate | Versions | Preview | Refresh |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| DTC Verified Catalog | yes | yes | partial | yes | yes | yes | yes | yes | no (ships with DTC) |
| LinuxServer.io | yes | yes | yes | yes | partial | yes | yes | yes | yes |
| Docker Hub | no | no | yes | yes | partial | yes | yes | yes | no |
| GitHub | no | no | yes | yes | yes | yes | partial | yes | no |
| Unraid Community Apps | no | no | partial (template XML) | yes | yes | yes | partial | yes | no |
| OCI registries (GHCR, Quay, lscr.io, ...) | no | no | yes | partial (labels) | no | yes | yes | yes | no |
| Custom Docker Compose (pasted) | no | no | no | partial | yes | yes | no | yes | no |
| Direct image reference | no | no | yes | partial | no | yes | yes | yes | no |
| awesome-selfhosted | no | no | yes | yes | partial | yes | no | yes | no |

`GET /api/repositories` returns the same matrix with a note per cell. An unsupported capability is shown as "no"
and is never emulated. For example, a Docker Hub image without a Compose file becomes a single-container draft
whose open questions you must answer.

## LinuxServer.io

**Source of truth.** LinuxServer.io publishes a documented API (`https://api.linuxserver.io/openapi.json`) with one
endpoint, `GET /api/v1/images`. With `include_config=true&include_deprecated=true` it returns about 220 images,
each with:
- description, category, current version, documented tags, architectures, deprecation;
- links to its GitHub repository and upstream project;
- the structured container parameters behind its documentation: environment variables, volumes, ports, devices,
  capabilities, security options, host networking and privileged mode, each marked required or optional.

DTC reads only this endpoint. HTML pages are never scraped, and no undocumented endpoint is used.

**Links that resolve.** Every form below resolves to the same image name, without fetching the link itself:

| Pasted | Resolves to |
| --- | --- |
| `https://docs.linuxserver.io/images/docker-sabnzbd/` (also `deprecated_images/`) | `sabnzbd` |
| `https://github.com/linuxserver/docker-sabnzbd` (any path) | `sabnzbd` |
| `https://hub.docker.com/r/linuxserver/sabnzbd` (`/tags` ...) | `sabnzbd` |
| `lscr.io/linuxserver/sabnzbd:5.1.3-ls281`, `ghcr.io/linuxserver/sabnzbd`, `linuxserver/sabnzbd` | `sabnzbd` (tag kept) |
| `https://github.com/orgs/linuxserver/packages/container/package/sabnzbd`, `https://lscr.io/linuxserver/sabnzbd` | `sabnzbd` |

`https://www.linuxserver.io/our-images` is the list of all images and has no page per image, so it opens the
browser. Look-alike hosts, plain http, credentials in a URL, traversal and over-long names are rejected
(`tests\Test-Repositories.ps1`).

**From parameters to a draft** (`Import-LinuxServerSource`):

1. Required parameters become a Compose model, which then goes through the normal importer
   (`ConvertFrom-ComposeModel`), so the security handling is shared with every other source:
   - PUID/PGID become inputs (default 1000);
   - TZ follows the manager's time zone;
   - `/config` becomes a Docker volume;
   - documented data paths (`/downloads`, `/data`, `/media`, ...) become optional folders;
   - the documented web port becomes the web interface, published on 127.0.0.1 only.
2. Optional parameters are listed in the draft, never added silently. That covers optional ports, devices,
   capabilities, Compose options and UMASK.
3. Some settings are never generated:
   - Docker Mods: they download and run code at start;
   - an optional Docker socket;
   - required capabilities and sysctls (for example WireGuard): the draft is not installable and says why.

   Privileged containers, host networking and devices are declared privileges and high-severity review findings.
4. The chosen tag (default `latest`, or the tag in the link) is pinned to its digest. Deprecated images are
   reference-only.
5. If DTC has a curated recipe for the same application (by `identifiedBy` image, alias or name), the draft carries
   `CatalogMatch`, and the UI and the agent recommend the recipe instead.

**Docker Desktop and WSL2.**
- PUID/PGID set the Linux user inside the container. Windows folders shared into Docker Desktop ignore Linux
  ownership, so the default 1000 is right unless the data lives on a Linux share.
- `/config` is a Docker volume because it keeps permissions, file locking and SQLite reliable.
- Hardlinks do not work across Windows folders shared into Docker Desktop, so imports between download and media
  apps are copied there.

**Cache.**
- Location: `<deployment>\cache\repositories\linuxserver.json`, plus `linuxserver-state.json` with the last
  attempt and error.
- Lifetime: 24 hours by default, configurable from 1 to 720 hours in `config\repositories.json` or on the
  External repositories page.
- Refresh: manual (Refresh index). It also runs automatically when an import needs a missing or stale index.
- After a failure (network down, invalid answer, a redirect to a private address), the previous index is kept and
  stays browsable offline; the page marks it stale and shows the last error.
- A refresh contacts only `api.linuxserver.io` (allow-listed in SafeFetch), keeps the answer under 4 MB and 2000
  images, and creates no other folder. It never pulls an image.

### Examples

```
Browser: Apps -> External repositories -> paste https://docs.linuxserver.io/images/docker-sabnzbd/ -> Check link
  -> "DTC has a curated recipe for SABnzbd. Use the DTC recipe (recommended), or import the external one anyway."

API:   POST /api/repositories/resolve {"text":"lscr.io/linuxserver/calibre-web"}  -> adapter linuxserver, capabilities
       GET  /api/repositories/linuxserver/preview?name=calibre-web              -> warnings, ports, storage, settings
       POST /api/provision/import {"url":"https://docs.linuxserver.io/images/docker-calibre-web/"}  -> draft id

Claude Code (/dtc):
       "Use DTC to install SABnzbd from LinuxServer.io."   resolve -> catalog recipe sabnzbd -> catalog-draft -> plan
       "Use DTC to install https://docs.linuxserver.io/images/docker-sabnzbd/"   the same
       dtc.ps1 linuxserver -Query calibre ; dtc.ps1 linuxserver-preview -Query calibre-web ; dtc.ps1 import -Url <docs link>
```

## Verification classes

| Class | Meaning | Assigned when |
| --- | --- | --- |
| DTC Verified | Tested against Windows 11 + Docker Desktop (WSL2) | `testStatus.live = passed` (a recorded full lifecycle run of `tests\Test-CatalogInstall.ps1`) and Windows support `supported` |
| DTC Recipe Available | Curated recipe, statically validated, not yet installed live | curated, installable, no live pass (or support `untested`) |
| Limited Compatibility | Needs extra configuration or host capabilities Docker Desktop lacks | Windows support `limited`/`unsupported`, or not installable |
| External Repository | From layer D; reviewed before installation | imported draft |
| Custom Import | Your own Compose file or template | pasted Compose/Unraid |

The class is computed from the evidence in the manifest (`Get-VerificationClass`). It is never stored separately,
so it cannot drift from the test record. An image that pulls successfully is not evidence.

## On-demand installation

The 22 steps of an installation map onto the existing engine as follows. Nothing on the left happens because an app
appears in a list.

| Step | Where |
| --- | --- |
| Resolve the entry or reference; retrieve recipe and metadata | catalog loader / repository adapter |
| Host compatibility, dependencies, storage and memory estimate, port/network/folder conflicts | `/api/catalog/plan` and `/api/provision/plan` (host adapter, resource check, port probe, existing installations) |
| Configuration wizard (Beginner / Intermediate / Advanced / Expert) | Install wizard / New app review |
| Installation plan, intended changes, explicit approval | plan + preview; agent plans need approval on the Claude Code page |
| Create folders, write Compose and `.env`, generate or collect credentials | apply (folders only now; secrets only in `.env`, owner-only) |
| Pull only this application's images; deploy with its dependencies | `docker compose pull` / `up` in the app folder |
| Verify health and availability; first-run initialization | health wait, backend probe, `postInstall`, `lib\AppInitialization.psm1` recipes |
| Traefik route, authentik, Cloudflare or private access if requested | provisioning steps (route, ForwardAuth, publish) |
| Register; show connection details and management | `config\apps.json`, Installed apps / Applications pages |

Offline preparation (pre-downloading images) is deliberately not implemented. It would be a separate, explicit
action.

## Storage

| Kind | Where | Chosen by |
| --- | --- | --- |
| DTC installation | the installation folder (for example `%USERPROFILE%\.docker\projects\traefik-proxy`) | installer |
| Application deployment configuration | `<projects folder>\<app>\` (Compose files, `.env`, `dtc-stack.json`) | install wizard (folder field), created at apply |
| Application persistent data | Docker volumes (default) or folders you choose per input, for example `D:\Media` | install wizard |
| Media libraries | your existing folders, mounted read-only where the app only reads | install wizard |
| Backups | the manager's backup folder (Backups page) | Backups page |
| Repository caches | `<deployment>\cache\repositories` | automatic, metadata only |
| Temporary installation files | the system temp folder, removed after apply | automatic |
| Docker images and volumes | Docker Desktop's own disk (`docker_data.vhdx` inside WSL2) | Docker Desktop settings, not DTC |

DTC never moves Docker Desktop's disk image or existing volumes. Images are counted against the system drive
(where Docker Desktop keeps its disk, unless you moved it in Docker Desktop's settings). Application folders can be
on any drive.

## Configuration levels

The four detail levels are Beginner, Intermediate, Advanced and Expert (stored as beginner, intermediate, advanced and
expert, so saved choices carry over). They change what is shown, never what is stored. Form values live in the page
state and in the draft, so switching level keeps everything entered. Security findings, privilege warnings and
public-exposure confirmations are shown at every level.

## Bundles

`catalog\bundles.json` defines eight bundles:
- Essential HomeLab;
- Media Server;
- Downloading and Media Acquisition;
- Personal Cloud;
- Development Environment;
- Smart Home;
- Remote Access;
- Monitoring and Administration.

They reference catalog ids only. Optional members start deselected, and any member can be deselected.

`POST /api/catalog/bundles/plan` returns, without installing anything:
- per-app and total memory and disk;
- dependencies;
- images shared by several apps;
- local-port clashes;
- platform limits;
- whether this PC has the memory (with a 2 GB reserve) and disk.

Each selected app is then installed through its own plan.

## Downloading and media acquisition

- The category is its own section:
  - download clients: SABnzbd, qBittorrent, Deluge through a VPN;
  - automation: Prowlarr, Radarr, Sonarr;
  - requests and other sources: Seerr, MeTube, Rex (identity unconfirmed).
- Download clients and the *arr apps default to local exposure and are never published publicly by default.
- **Shared paths.** Every download and media app takes the same optional "shared data folder" mounted at `/data`
  (for example `D:\Data` with `downloads\` and `media\` inside). Download clients and *arr apps then see identical
  paths. On a Linux host, hardlinks and atomic moves work within that one mount. Through Docker Desktop's Windows
  file sharing they do not, and imports are copied.
- **Deluge through a VPN** (`deluge-vpn`). LinuxServer.io's Deluge image has no VPN. The recipe runs Deluge with no
  network of its own, inside the network namespace of a Gluetun gateway (`network_mode: service:vpn`):
  - Gluetun has `NET_ADMIN` and `/dev/net/tun` (declared as the `net-admin` and `device` privileges and shown as
    review findings);
  - its firewall is on (kill switch) and DNS goes over TLS;
  - Deluge starts only after the tunnel reports healthy;
  - if the tunnel drops, Deluge has no route out (fail-closed);
  - the web UI is reachable through the gateway on 127.0.0.1 and DTC's proxy network only;
  - VPN credentials are stored only in the app's `.env`.

  This needed two narrowly scoped engine additions:
  - `networkMode: service:<gateway>`, which must name another service of the same app; that service may not
    publish ports or be the web service;
  - `capAdd`, allowing only `NET_ADMIN`.

  binhex/arch-delugevpn was evaluated and not chosen. It needs privileged-like settings (capabilities and sysctls)
  on the Deluge container itself, and bundles the VPN client with the downloader.

## Windows Docker Desktop compatibility

| Application | Requirement | On Windows Docker Desktop | DTC |
| --- | --- | --- | --- |
| Kasm Workspaces | privileged Docker-in-Docker, cgroups, GPU/audio devices | not reliable | Not installable; run on a Linux host and connect it as a service |
| TVHeadend | DVB tuners (`/dev/dvb`), multicast discovery, `/dev/dri` | no USB/PCIe tuners, no discovery, no hardware transcoding | Limited: network tuners and IPTV by address |
| Home Assistant | host networking (mDNS, UPnP, HomeKit), USB radios | bridge networking only; no USB | Limited: add devices by IP; network-attached coordinators; or Home Assistant OS on separate hardware |
| Tailscale | TUN device or userspace networking | userspace mode works | Limited: exposes Docker services to the tailnet; use the Windows client for the PC itself |
| Pi-hole and Unbound | port 53, client addresses, DHCP | DNS works; clients appear as one address; no DHCP | Pi-hole verified; Unbound published on 127.0.0.1:5335 only |
| Deluge VPN | TUN, NET_ADMIN | available in the Docker Desktop VM | Recipe (static checks; tunnel needs your VPN account) |
| Shinobi | camera streams, GPU | no GPU; works by RTSP | Listed with manual setup |
| Immich | PostgreSQL on a volume, ML CPU | works (database on a Docker volume) | Verified |
| CrowdSec | firewall bouncers (iptables/nftables) | cannot protect the Windows host | Verified for detection; block in Traefik |
| Jellyfin, Plex, Channels DVR, Dispatcharr | `/dev/dri`, NVIDIA, DLNA/SSDP/mDNS | NVIDIA through WSL2 only; no Quick Sync/VA-API; no LAN discovery | Verified/limited as listed; add clients by address |
| RustDesk Server | direct TCP/UDP 21115-21117 | published through Docker Desktop's proxy; NAT traversal less reliable | Limited; ports are opt-in |
| Syncthing | UDP broadcast discovery | does not cross the VM | Global discovery or explicit addresses |

## Resource awareness

Each recipe carries:
- `resources.memoryMB` / `diskMB`: an estimate, measured during live tests where available;
- `download.compressedMB`: read from the registry manifests, linux/amd64.

The catalog card and its details show both, labelled as estimates or measured. The free-resources panel shows
Docker Desktop and Windows memory and disk. Installation plans refuse to start below the reserve, and bundle plans
warn before anything is installed. Images shared by several apps of a bundle are listed. DTC never deletes images,
containers, volumes or backups to make room.

## Security

- **External content is data.**
  - Descriptions are shown as text and truncated.
  - Links are kept only when they are https.
  - Documentation code blocks, install scripts and Docker Mods are never executed.
  - Repository metadata cannot add commands: only documented parameters map to Compose fields.
  - `initialization` in a manifest may only name a built-in recipe.
- **Fetching.** SafeFetch enforces:
  - an allow-listed host (`api.linuxserver.io` added);
  - https only, with no credentials in the URL;
  - public addresses only (SSRF guard, re-checked on every redirect, at most 4 hops);
  - a size limit per response;
  - no cookies.
- **Parsing.**
  - Compose goes through `docker compose config` in an empty folder, with no interpolation, env files or paths.
  - XML is parsed without DTDs.
  - Container mount targets with `..` segments are refused (validator, Compose importer and this adapter).
- **Review findings**, before approval: privileged containers, Docker socket mounts (read-only or read-write),
  host networking, devices, GPUs, capabilities, shared network namespaces, unpinned or `latest` images, untrusted
  registries, databases on the proxy network, default credentials (listed in recipes), and embedded credentials
  in URLs.
- **Agents.** The `/dtc` skill uses only `/api/agent/*`. The new repository routes are read-only (`read` scope);
  imports need `plan`; applying needs `apply` and a person's approval on the Claude Code page. Agents cannot change
  Docker, Traefik, authentik or Cloudflare outside that workflow.
- **Socket proxy.** DTC keeps `tecnativa/docker-socket-proxy` as its single implementation, with a read-only,
  per-consumer proxy inside each app that needs one. `lscr.io/linuxserver/socket-proxy` was evaluated. Its
  documentation calls it "conceptually based on" Tecnativa's proxy and "designed to act as a drop-in replacement":
  - it uses the same section switches (`CONTAINERS`, `POST`, `EXEC`, ...);
  - it adds finer ones (`ALLOW_START`, `ALLOW_STOP`, `ALLOW_RESTARTS`, ...);
  - it supports a read-only container filesystem.

  That makes it the preferred candidate if DTC switches images (a one-line change per recipe, followed by the live
  tests of Dozzle, Diun, What's Up Docker and CrowdSec). Running both would only duplicate the mechanism. The Docker API is never published on a host port.

## Package size and hygiene

`tests\Test-PackageHygiene.ps1` measures and enforces the size budgets and the hygiene rules (figures from
2026-11-28):

| Measure | Baseline (1.4.2) | Now | Budget |
| --- | --- | --- | --- |
| Source tree (tracked files) | 4.04 MB | see the test output | 6 MB |
| Installed package (files the installer manages) | 3.02 MB, 119 files | see the test output | 4.5 MB |
| Catalog metadata (`catalog\`) | 184 KB, 36 manifests | see the test output | 900 KB |
| Largest recipe | - | - | 40 KB |
| LinuxServer.io cache (per deployment, not shipped) | - | about 450 KB | 4 MB |

**Never tracked or shipped:**
- image archives, disk images, databases, dependency folders, browser test artifacts, logs, backups, caches and
  deployment folders;
- files over 1 MB;
- tokens, private keys, user-profile paths and personal e-mail addresses.

Deployment-specific values can be checked too, from a private pattern file that is never committed
(`-PrivatePatterns <file>`, or `%LOCALAPPDATA%\TraefikProxy\private-patterns.txt`).

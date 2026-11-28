# Add application: universal onboarding

One entry point, **Add application** (navigation, second item), for every way an application reaches DTC:

| Path | For | Engine underneath |
| --- | --- | --- |
| **A. Discover existing application** | a container or Compose project already running on this Docker engine (docker run, Compose, Portainer, Arcane) | the integration pipeline (DTC Integrated; nothing recreated) |
| **B. Install new application** | catalog, application name, Docker Hub / GitHub / registry link, pasted Compose, Unraid template | the provisioning engine (`docs/provisioning.md`), unchanged |
| **C. Connect existing service** | something outside this Docker engine: this Windows PC, WSL, a VM, another computer or Docker host, a URL | the service route pipeline with the backend resolver |

All three end in the same review and the same engine: `Build-ChangePlan` / `Invoke-ChangePlanSteps` (validation in a
throwaway Traefik, backups, reload), the identity contract for authentik, the Cloudflare service plan for publication,
the applications registry (`config\applications.json`) for ownership, and the initialization framework
(`docs/initialization.md`) for first-run setup. There is no second deployment engine.

## 1. Audit (2026-11-25, baseline DTC 1.4.1 = `a87111c`)

| Area | Found | Status before | Done in this branch |
| --- | --- | --- | --- |
| Universal application engine | `lib\AppContract.psm1`, `lib\Reconcile.psm1`, `docs/universal-apps.md` | complete for containers | connected services (no container) added to the registry, inventory and drift |
| Provisioning wizard | `webui\provision.js`, `/api/provision/*` | complete | initialization runs privately before route and publication; plan blocks publishing apps with a documented default login DTC cannot change |
| Catalog | `catalog\apps\*.json`, `lib\AppCatalog.psm1` | 36 apps | Apache Guacamole added (same pinned images as the 2026-11-20 installation); manifests may name a built-in initialization recipe, nothing executable |
| Docker discovery | `lib\DockerDiscovery.psm1` | containers, ports, port guesses, probes | storage details (volumes and bind mounts) for the view |
| Compose discovery / grouping | `Get-ApplicationInventory` | grouped by project, first web container | `lib\AppOnboarding.psm1`: roles (web, database, cache, broker, directory, worker), ranked front-end candidates, registration, routes, labels, protection |
| Portainer / Arcane | `lib\ExternalManagers.psm1` (read-only) | complete | reused (authority evidence) |
| Services configuration | `config\services.json`, `lib\TraefikProxy.psm1` | complete | optional `backendPath` (addPrefix middleware), stored only when set |
| Ownership modes | Managed / Integrated / Observed | complete | reused; apps another DTC deployment manages are not adoptable |
| Traefik routing | file provider, hostname-claim check | complete | reused |
| Authentik protection | identity contract, `Request-IdentityProtection` | complete | reused; applied before publication, verified, rolled back on failure |
| Cloudflare publication | service plan through the existing tunnel | complete | reused; previewed in the review; refuses an Access app when authentik was chosen |
| Credential storage | `lib\SecretStore.psm1` (DPAPI) | complete | reused for generated administrator passwords |
| Backup / recovery | service backups, recovery points, journals | complete | onboarding journals with automatic rollback |
| Initialization / recipes | `lib\Recipes.psm1` = deployment recipes only | **missing** | `lib\AppInitialization.psm1` (framework + Guacamole recipe + manual recipes) |
| Unified entry point | entry cards on the Applications page | partial (no "connect a service" path, no single review) | `webui\onboarding.js`, `/api/onboarding/*` |
| Claude skill APIs | `/api/provision/*`, `/api/identity/*` | complete | unchanged; new endpoints below |

## 2. The flow

1. **Choose the source.**
2. **Simple form:** name, web interface (container + port, with a safe HTTP/HTTPS test) or address and port,
   hostname, sign-in (authentik recommended when ready / no extra sign-in), publication (local only / public through
   Cloudflare). **Advanced** (collapsed): backend protocol, backend path, certificate verification off, Cloudflare
   Access only, layered authentication, the default-login confirmation for manual recipes.
3. **Review** (`POST /api/onboarding/plan`): what exists today, what DTC creates, modifies and leaves untouched,
   ownership (what DTC manages, what stays external), backend connectivity tested from Traefik's network, persistent
   storage, first-run setup, sign-in (authentik objects), hostname and Cloudflare actions, warnings, blockers and
   rollback. Nothing has changed yet. Apply stays disabled until the review is confirmed; Cloudflare overwrites need
   one confirmation each; a backend that failed the test needs an explicit acknowledgement.
4. **Apply** (`POST /api/onboarding/apply`), in this order:
   1. network attachment, when approved (`docker network connect`; the container keeps running);
   2. the route, **local only**, the backend tested again from Traefik's network;
   3. the registry record (DTC Integrated, owning only that route);
   4. sign-in: authentik application, provider, owner-only access, embedded outpost; an anonymous request must be
      sent to authentik or the operation is rolled back;
   5. first-run setup (initialization), privately;
   6. publication (DNS record and tunnel route through the existing tunnel), only after 4 and 5.
   Any failure undoes what the operation created, newest first, and the journal
   (`config\onboarding\operations\<id>.json`) says what happened.
5. **Completion** (`GET /api/onboarding/status?route=`): clickable URL, Open, authentik link (public authentik
   address), backend health, route, sign-in (verified or not), publication and first-run status, remaining manual
   steps. Problems are classified: `backend` (stopped or unreachable: availability), `routing`, `authentication`,
   `initialization`, `publication`. A stopped application is never shown healthy.

## 3. Rules the engine enforces

- **No recreation.** Adoption never recreates, restarts, stops or edits a container, its Compose files, environment,
  volumes or credentials. The only Docker change it can make is an approved network attachment, which is removed again
  when the integration is removed.
- **Ownership.** DTC Integrated: DTC owns the route, sign-in and publication it created. Databases, caches, message
  brokers, directory servers and proxy infrastructure are never routed or attached. Applications another DTC
  deployment manages are not adopted.
- **Duplicates and conflicts.** An application already integrated, a container port or backend address already
  routed, and a hostname another route, router or container label claims are refused in the review.
- **Ports.** Ports are ranked by evidence (Traefik labels, image hints, common ports); nothing is assumed to be HTTP
  until the probe says so. UDP ports and the Docker API are never offered.
- **Connected services.** The address is resolved by `lib\BackendResolver.psm1`: Windows `127.0.0.1`/`localhost`
  becomes `host.docker.internal` (inside Traefik's container `localhost` is Traefik), LAN addresses stay as typed,
  Docker subnets that capture an address are reported. The connection test runs from Traefik's own network, not from
  Windows. DTC never changes Windows Firewall, the router, the service's bindings or the computer it runs on.
- **TLS.** HTTPS backends are verified. Turning verification off is a separate, explicit choice shown as a warning;
  it is never turned off silently.
- **WebSockets** pass through Traefik unchanged.
- **Sign-in.** authentik is the default when Identity & Access is ready; if it is not, choosing it fails closed (the
  review refuses). With authentik no Cloudflare Access application is created; layered authentication is an explicit
  choice validated by `auth.layered`. A public hostname without any sign-in needs the acknowledgement
  `public-without-signin`. Nothing bypasses the sign-in for API or streaming paths; the review warns when the
  application's own clients (IPTV players, media servers, mobile apps, webhooks, push monitors) would be blocked.
- **Publication.** Only through the existing Cloudflare Tunnel; no new WAN port. Blocked while a known default
  credential is active (detected by an automated recipe) or, for documented defaults DTC cannot check, until you
  confirm (`default-credential-changed`).

## 4. API (for the web UI and the Claude DTC skill)

All endpoints need the manager session and the `X-CSRF-Token` header (POST); changes need `confirm: true` and a plan
id from a preview made in the last 15 minutes. Existing contracts (`/api/provision/*`, `/api/identity/*`,
`/api/integrations/*`, `/api/applications/*`, `/api/services/*`) are unchanged.

| Method and path | Purpose | Body / query | Response (main fields) |
| --- | --- | --- | --- |
| `GET /api/onboarding` | what the page needs | | `sources[]`, `install[]` (entry links), `locations[]`, `domains[]`, `identity {ready, missing[], publicUrl}`, `cloudflare {ready, tunnel}`, `recipes[]`, `proxyNetwork` |
| `GET /api/onboarding/discover` | discovered applications (read-only) | | `applications[]`: `key`, `kind` (compose/container), `name`, `project`, `state`, `registration {mode, instanceId}`, `authority`, `containers[]` (image, state, role, published, ports, networks, storage), `frontendCandidates[]`, `frontend`, `routes[]`, `labelRoutes[]`, `protection`, `initialization`, `canAdopt`, `reason` |
| `POST /api/onboarding/probe` | safe HTTP/HTTPS probe of a container port | `{container, port}` | `{result: http/https/closed/timeout/not-http/error, status, detail, method, network}` |
| `POST /api/onboarding/plan` | the review (no change) | `source: discover` with `container, port, protocol, attachNetwork, switchToIntegrated`, or `source: connect` with `location, target {type, host, port, protocol, tlsSkipVerify}, backendPath`; both: `name, hostname, auth (authentik/none/cloudflare-access/layered), exposure (local/public), acknowledge[], accessEmails[], initialize` | `planId, canApply, needsBackendAck, blockers[], warnings[], existing, creates[], modifies[], untouched[], ownership, connectivity, storage[], initialization, authentication, publication {actions[], overwrites[]}, rollback[], traefik` |
| `POST /api/onboarding/apply` | apply a review | `{planId, confirm: true, acceptUnverifiedBackend, confirmOverwrites[]}` | `{ok, message, operationId, journal {stages[], created[], rollback[]}, status}` |
| `GET /api/onboarding/status?route=<id>` | completion and health | | `url, openUrl, authentikUrl, container {state}, backend {state}, router, authentication {mode, challenge}, publication, initialization, health {healthy, problems[{kind, title, detail}]}, manual[]` |
| `GET /api/initialization` | recipes and journals (no secrets) | | `recipes[]`, `journals[]` |
| `POST /api/initialization/plan` | first-run state of a container (read-only) | `{container}` | `planId, recipe, kind, state (default-credential/not-initialized/initialized/already-initialized/blocked/unknown/manual), steps[], canApply, manual[], docs[]` |
| `POST /api/initialization/apply` | run or resume the recipe | `{planId, confirm: true}` | `{ok, state, adminUser, secretStored, steps[]}` (never the password) |
| `POST /api/initialization/credential` | the generated administrator password, on explicit request | `{container, confirm: true}` | `{user, password, note}`; audited without the value; responses are `no-store` |

A connected service is recorded in `config\applications.json` as an integrated instance with `kind: "service"` and an
`endpoint` (`location, type, host, port, protocol, path`) instead of a container.

**For Claude.** "Install this application and put it behind authentik" = `POST /api/provision/import` (or the catalog
draft) -> `POST /api/provision/plan` with `auth: authentik` -> `/api/provision/apply`; initialization runs inside apply.
"Find my Orchestra Workshop container and integrate it into DTC" = `GET /api/onboarding/discover` -> pick the
application whose `name` matches -> `POST /api/onboarding/plan` (`source: discover`, its `frontend.container` and
`frontend.port`) -> show the review -> `POST /api/onboarding/apply`. The skill never changes Docker, Traefik,
authentik or Cloudflare itself.

## 5. Verification

| Suite | What | Result (2026-11-25) |
| --- | --- | --- |
| `tests\Test-AppOnboarding.ps1` | disposable deployment + Cloudflare mock: grouping, front-end choice, probe, wrong port, network attachment, adoption without recreation (same IDs, volume data), duplicates, hostname conflicts, authentik fail-closed, no Access app with authentik, public acknowledgement, publication preview, failed publication rolled back, Windows host service, backend path, connected-service drift, stopped service, unreachable backend, HTTPS verification, stopped container, removal (network attachment undone), Guacamole adopted and initialized before publication, credential leakage, browser page with screenshots and 390 px | 52 passed |
| `tests\Test-Initialization.ps1 -Live` | framework offline + disposable Guacamole 1.6.0 | 36 passed |

Not verified here: authentik ForwardAuth on an onboarded route with a real authentik (the same identity contract is
verified by `tests\Test-IdentityLive.ps1`), publication through the real Cloudflare API (mock only), WSL, VM and other
LAN hosts (resolver unit tests only), a screen-reader session.

## 6. Limitations

- One web front end per onboarding (add another hostname as a second route).
- Connected services: HTTP/HTTPS only; no TCP/UDP passthrough.
- A network attachment made by DTC is lost when the owner recreates the container; the review shows the Compose
  lines that keep it, and drift reports it.
- Discovery reads one Docker engine (this PC's).
- Onboarding journals (`config\onboarding`) and initialization journals (`config\initialization`) are not yet part of the
  portable configuration backup (`lib\ConfigBackup.psm1`); the routes and the applications registry they produce are.
  Generated passwords are DPAPI secrets bound to this Windows account (see `docs/credential-portability.md`).

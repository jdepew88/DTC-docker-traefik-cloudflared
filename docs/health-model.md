# Health model: core infrastructure, optional subsystems, applications (1.5.0)

DTC is a deployment and management platform. Installing many applications and starting them only when needed is a
normal way to use it. Before 1.5.0, the Infrastructure Explorer's application hop combined the state of every enabled
route, so any stopped container (and its missing network endpoint) turned it into a red "Problem". The per-route
health check also reported a stopped backend as a failure. Health is now reported in separate layers
(`lib\AppStatus.psm1`, `GET /api/health`). The Overview shows the core layer (status and the Docker, Traefik and
cloudflared cards) and counts applications, listing only failing or Always-running applications that are down;
the full application list with its controls is on Applications.

## Layers

| Layer | Contents | Effect |
| --- | --- | --- |
| **Core infrastructure** | DTC Manager, Docker engine, Traefik (container and API), Docker socket proxy, cloudflared (only when Cloudflare Tunnel is used; "not used" on a local-only deployment) | The only layer that decides the deployment's status. |
| **Optional subsystems** | authentik (with the protected routes that depend on it), Cloudflare Access, Portainer / Arcane | A failure names the affected routes. It never marks DTC as failed. |
| **Applications** | DTC-managed apps, other Docker apps with a route or registry record, Windows-host, LAN and connected services | Runtime state plus the expected state you chose. Catalog entries that were never installed are not listed. |
| **Request path** | Per route: DNS, Access, tunnel, router, service, backend, HTTP, public URL | A stopped application is "unavailable because it is stopped", not a broken path. |

## Application states

| State | When | Colour |
| --- | --- | --- |
| Running — healthy / health not checked / unhealthy | Container running; its own health check passes / is absent / fails | green / teal / red |
| Running — not reachable by Traefik | Running, its route needs the shared network, not attached | red (application problem) |
| Partially running | Main container runs, a supporting service does not | amber |
| Starting, Stopping, Restarting | Health check pending, being removed, restart policy restarting | blue / amber |
| Stopped, Not started, Paused, Disabled | Exit 0 / 137 / 143, a recorded stop request, or a bulk stop; created and never started; frozen; marked Disabled | **grey** |
| Failed | Out of memory, an error exit without a stop request, a dead container, a restart loop (3 or more restarts), a failed setup job, or an unexpected stop of an app marked Always running | red |
| Missing | The route or registry names a container that does not exist | amber |
| External — available / unavailable / not checked | Outside Docker: one TCP connect to its port (no HTTP), cached for 30 s | green / amber / grey |

Evidence is used, not guessed:

- Docker's recent events (`docker events --until now`, which returns at once) show stop and kill requests and
  out-of-memory kills. Docker keeps only recent events, so missing events mean "unknown", never "not stopped".
- An exit code other than 0, 137 or 143 within a minute of at least three clean stops (Docker Desktop quitting, a
  shutdown) is a bulk stop, not a crash.
- If the reason cannot be established, the state is Stopped (or Unknown) with the exit code and time.

## Expected state (operational preference)

Stored in `config\app-preferences.json` and changed from each application's details on Applications.

| Preference | Meaning |
| --- | --- |
| On demand (default for Docker apps) | Started when needed; being stopped is normal. |
| Always running | Expected to stay available; a stop becomes an application alert (never a core failure). |
| Manual / external (default for services outside Docker) | DTC observes it and does not control its lifecycle. |
| Disabled | Intentionally inactive; not monitored. |

What each term means for an application:

- **Installed:** DTC knows the application (apps.json, the application registry, or a route to it).
- **Configured:** its route exists.
- **Route-enabled:** Traefik serves its hostname.
- **Expected running:** marked Always running.
- **Currently running:** what Docker reports now.

An enabled route never means "always running".

## What DTC never does automatically

- **Starting containers:** DTC never starts or restarts a container on its own: not when DTC starts or is upgraded,
  not when the catalog or a repository is refreshed, not when the Overview or Applications page opens, not during a
  health check, and not when a stopped application receives a request.
- **Restart policies and networks:** it never changes Docker restart policies, and never attaches or detaches
  networks during diagnostics.
- **Cloudflare, routes and sign-in:** it never removes DNS records, tunnel routes or sign-in configuration because an
  application is stopped.

Lifecycle controls:

- **Start, Stop and Restart:** offered only for applications DTC installed. They act on the whole Compose project and
  never on another project.
- **Stop keeps everything else:** stopping keeps the containers, images, volumes and configuration.
- **Shared sign-in server:** stopping the project that runs the authentik server while protected routes exist asks a
  second time, and names the routes that would refuse requests.
- **Other applications:** read-only, with the reason (for example "managed in Portainer").

## Resource use

- **Docker queries:** one `docker ps -a` and one `docker inspect` per refresh, plus one events query.
- **Caching:** the result is cached for 15 s (`?fresh=1` skips the cache).
- **Polling:** stopped applications are never polled over HTTP; HTTP checks run only on Check health.
- **Memory figures:** come from one `docker stats --no-stream` sample, only when "Show memory use" is clicked.
- **Logs:** load only on request (last 100 lines).

## API

- `GET /api/health` and `GET /api/agent/health` (agent scope `read`; skill command `dtc.ps1 health`) return:
  `{ core, subsystems, applications[], counts, summary, preferences }`.
- `GET /api/health/resources` returns the memory sample.
- `POST /api/apps/preference { id, preference | "default" }` changes only `config\app-preferences.json`.
- `GET /api/infrastructure` components now carry `scope` (core, tunnel, routing, subsystem, application, tool).
- `POST /api/services/health` adds `availability` (available, unavailable-stopped, unavailable-application,
  failed-path, not-verified).

## Migration and rollback

**Migration:**

- No file changes. Without `config\app-preferences.json`, every application uses its default; nothing is reinterpreted.
- Existing routes, restart policies, authentication, Cloudflare configuration, storage and credentials are untouched.

**Rollback:**

- Reinstall the previous version. `config\app-preferences.json` is ignored by it and can be deleted.

## Limitations

- **Docker events:** kept only in memory since Docker started, so who stopped a container is often unknown after a restart.
- **External services:** checked with a TCP connect only (an open port, not a working application).
- **Portainer / Arcane stacks:** stacks without a DTC route or registry record are not listed as installed applications.
- **No auto-restart:** there is no automatic restart or recovery. That would be a separate, explicitly enabled feature.

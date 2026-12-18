# Application removal (1.6.1)

DTC removes an application in one previewed flow from **Applications**: each row has **Remove…**. The flow covers
Docker, Traefik, Cloudflare and authentik, so none of them has to be visited separately.

The code:
- `lib\AppRemoval.psm1` decides what each operation touches, from facts only (pure functions).
- `webui.ps1` gathers the facts:
  - containers from Docker inspect;
  - a Cloudflare plan per route;
  - a read-only authentik assessment;
  - links found in data folders.

  It then runs the steps in order.
- `webui\removal.js` is the dialog.

## The three operations

| Operation | Removes | Keeps |
| --- | --- | --- |
| **Unpublish** | Traefik route, DNS record and tunnel hostname route DTC created, Cloudflare Access application DTC created, authentik ForwardAuth on the route, the provider's outpost assignment | The application, its containers, data and images |
| **Uninstall** | Everything Unpublish removes, the containers (`docker compose down`), the record in `config\apps.json` | Data volumes, data folders, the application folder, images |
| **Remove everything** | Everything Uninstall removes. Only when chosen: dedicated data, unused images. On by default: dedicated sign-in resources | Everything shared (below) |

- Only applications DTC installed (**DTC Managed**) can be uninstalled.
- Integrated, observed and outside-Docker applications can only be unpublished. DTC owns the route, sign-in and
  publication it created, never their containers. The dialog names the tool that owns them.

**Never removed from here:**
- DTC's own stack (Traefik, cloudflared, socket proxy).
- The authentik installation that protects other applications.

### The tunnel

Removing a **tunnel hostname route** deletes one public-hostname entry from the tunnel's configuration. The **tunnel**
itself is never deleted: it keeps serving every other hostname. The preview says so for each route.

## What "dedicated" means

**Data volume:** deleted only when all of these hold:
- DTC created the application (not adopted);
- the volume carries the project name (`<project>_…`) or is an anonymous volume of the application's own containers;
- no other container uses it, running or stopped.

**Data folder (bind mount):** deleted only when all of these hold:
- it is inside the application's own folder;
- no other container mounts it or a folder overlapping it;
- it contains no junction or symbolic link.

These folders are never deleted:
- folders outside the application folder (media libraries, recordings, shares);
- the application's `backups` folder.

**Application folder:**
- The generated files (`compose.yaml`, `.env`, `README.md`, …) are deleted with the data.
- The folder itself is removed only when it is empty afterwards. Backups keep it.

**Image:** deleted (by name, without `-f`) only when no other container uses the same image ID, running or stopped.

**Stored credential:** the first-run administrator password is deleted together with the data it belongs to.

**authentik application and provider (`dm-<route>`):** deleted only when all of these hold:
- they belong together;
- no other authentik application uses the provider;
- `config\identity.json` records that DTC protected this route with exactly these objects.

| Assessment state | Meaning | What happens |
| --- | --- | --- |
| `shared` | Another application uses the provider | Nothing in authentik changes, not even the outpost assignment |
| `not-recorded` | DTC has no matching record | The objects are kept, with the reason shown |
| `unavailable` | The API cannot be read | Nothing is claimed |

Groups, users, policies, flows and the outpost are never deleted. Access rules bound to a deleted application go with
it in authentik.

**Cloudflare:** only DNS records and Access applications DTC created and recorded (`config\cloudflare.json`) are
deleted, and only tunnel routes that point at this instance. Anything else is listed as left untouched. Without a
Cloudflare connection, the steps to do by hand are listed instead.

## Order, partial failures and retries

1. Recovery point of the configuration.
2. Each route, with its Cloudflare records. The hostname stops answering first, so nothing is ever reachable without
   its sign-in.
3. authentik.
4. Containers.
5. The chosen data, credentials and images.
6. The record.

Every step reports **done**, **skipped** (already gone), **failed** or **not run**.

What a failure stops:
- A failed recovery point, route or container removal stops everything after it. Data is never deleted while its
  containers or routes remain.
- authentik, volume, folder and image failures do not stop the other steps.

**Retrying:**
- **Review again** previews from the current state, so finished steps are not repeated.
- If authentik could not be reached, the route is still removed and the step is reported **failed**.
- The unfinished cleanup is recorded (`pendingRemoval` in `config\identity.json`), and a managed application stays in
  the list. Its next preview offers only the remaining authentik step.

## Confirmation

- The preview lists every container, DNS record, tunnel hostname route, Traefik file, sign-in resource, volume,
  folder and image, each marked *Remove*, *Delete permanently*, *Keep* (with the reason) or *Do by hand*.
- Data and image deletion are off by default.
- A permanent deletion names the exact volumes and folders, and needs the project name typed.
- Without a DTC backup, the preview says that deleted data cannot be recovered.
- Applying recomputes the preview and refuses if anything changed since it was shown.

**Detail levels:**
- **Beginner:** explains each section in one sentence.
- **Intermediate:** adds the operation explanations and item details.
- **Expert:** adds the ordered steps.

## Contextual validation (route previews)

Every route change still runs the full validation of the deployment. The preview (`context` in
`/api/services/plan`, `Split-ChangeFindings`) separates the findings:

- **Findings for this change:** the changed route's own findings, each marked new or existing. Findings it resolves
  are counted.
- **Errors of other services:** they block every change and are always shown.
- **Effects on other services:** findings the change introduces elsewhere.
- **Other services' unchanged findings:** collapsed, with their number. Diagnostics and Published Services keep
  showing them.
- **Generic reminders** (network attachment, listening on 0.0.0.0) are labelled *Reminder*, not *Warning*. They are
  dropped once a real request from Traefik's network succeeded.

## Audit: what each resource was removed by before 1.6.1

| Resource | Before 1.6.1 | Now |
| --- | --- | --- |
| Containers, app networks | Installed apps page; refused while a route existed | Uninstall |
| Named volumes | Same, with the project name typed | Remove everything (dedicated only) |
| Bind-mounted data | Never | Remove everything (inside the application folder only) |
| Images | Never | Remove everything (unused only) |
| Traefik route, DNS record, tunnel hostname route, Access application | Services page (one route at a time) | Every operation |
| authentik application and provider | Provisioning rollback only | Every operation; deleted only when dedicated |
| DTC records | App removal / integration removal | Uninstall / Unpublish |

The earlier endpoints are kept: `/api/apps/remove`, `/api/integrations/remove`, and the Services page removal.

**Endpoints:**
- `POST /api/apps/removal/plan` `{ app, operation, deleteData, deleteImages, removeAuth }`
- `POST /api/apps/removal/apply` adds `{ key, confirm, confirmText }`

**Tests:**
- `tests\Test-AppRemoval.ps1`:
  - pure rules;
  - an in-memory authentik;
  - live on the shared engine behind `tests\DockerGuard.psm1`, which refuses any Docker change to an object outside
    the test.
- `tests\Test-RemovalBrowser.ps1`: the dialog at four levels, desktop and phone.

# Application initialization (first-run setup)

Installing or adopting an application makes its containers run and routes them. **Initialization** is the
application's own first-run setup: a database schema, the first administrator, the removal of a known default login.
The 2026-11-20 Guacamole installation showed the gap: DTC installed it, but creating an administrator and disabling
`guacadmin/guacadmin` was manual. `lib\AppInitialization.psm1` closes it for applications with a documented, reliable
mechanism and gives manual instructions for the others.

## Where it runs

- **New installation** (provisioning, `/api/provision/apply`): after the containers answer and **before** the route,
  sign-in and publication. A failure stops the operation before anything is published.
- **Adoption** (`/api/onboarding/apply`): after the local route and the sign-in, **before** publication.
- **On demand**: Applications page > *First-run setup…*, or `/api/initialization/plan` + `/apply`.

Publication is refused while an automated recipe detects the default credential, or, for documented defaults DTC
cannot check, until the user confirms they changed it (`Get-PublicationGate`).

## Recipes

| Recipe | Application | Kind | Mechanism | Default credential |
| --- | --- | --- | --- | --- |
| `guacamole-postgresql` | Apache Guacamole 1.5.x / 1.6.x (PostgreSQL) | automated | schema from the image's `initdb.sh` (only into an empty database); accounts through SQL as documented in the manual's database-authentication chapter; sign-in checks through the web application's login endpoint (`POST api/tokens`) | `guacadmin` (detected) |
| `uptime-kuma` | Uptime Kuma | manual | first visitor creates the administrator; no documented API | none |
| `portainer` | Portainer CE/EE | manual | administrator on first visit (time-limited) | none |
| `jellyfin` | Jellyfin | manual | startup wizard | none |
| `immich` | Immich | manual | first registered account | none |
| `n8n` | n8n | manual | owner on first visit | none |
| `mealie` | Mealie | manual | documented default account | `changeme@example.com` (confirmation needed) |
| `arcane` | Arcane | manual | documented default login | `arcane` (confirmation needed) |
| `authentik` | authentik | manual | `/if/flow/initial-setup/` | none (setup page) |

Uptime Kuma was evaluated for automation: its first-run setup is a Socket.IO event of the web interface, not a
documented API, so it stays manual.

### Guacamole steps

1. **version**: from the image tag; 1.5.x and 1.6.x supported; a digest-only image is "unknown" and refused.
2. **ready**: the database answers (`psql` in the database container, local socket; no password is read).
3. **schema**: only when the database has no tables at all: `initdb.sh --postgresql` from the same image, loaded in
   one transaction. A database with other tables is never written to.
4. **inspect**: accounts as name / disabled / has the published default password / administrator. No hash leaves
   the database.
5. **admin**: `dtc-admin` with a generated 24-character password. The password is saved to the DPAPI store
   **before** the account is written, so an interruption never loses it. One transaction; it refuses an existing user
   of that name (never overwritten).
6. **verify-admin**: a real sign-in with the new account (HTTP 200) from a short-lived probe container on the
   application's network; the form body is passed on standard input, never on a command line.
7. **replace-default**: only if `guacadmin` still has the published password: an unknown random password and
   `disabled = true`.
8. **verify-default**: the database shows no active default credential, and `guacadmin/guacadmin` is refused.

Guacamole bans an address after repeated failed sign-ins (HTTP 429). The recipe makes at most one failed attempt and
reports a ban as a pause, not a success.

## Guarantees

- **Idempotent / resumable**: the journal (`config\initialization\<key>.json`, no secrets) records each step; every
  run re-reads the real state first. A second run on an initialized application changes nothing.
- **Already initialized**: if the default account is disabled or its password changed (somebody else secured it),
  nothing is created, changed or reset.
- **Partial failure**: each step reports `done`, `skipped`, `failed`, `blocked` or `planned`; the overall state is
  `initialized`, `already-initialized`, `partial` or `blocked`.
- **Scoped**: a recipe states its image pattern and versions; it acts only on the containers of that application
  (the web container and the database it names).
- **No credential leakage**: generated passwords are in the DPAPI store only (`secrets\init-<key>-admin.dpapi`); never
  in journals, audit lines, results, command lines, container definitions or logs (tested). The page shows one only on
  an explicit *Show administrator password…* (masked until shown).
- **No untrusted code**: recipes are DTC code. A manifest may only name a built-in recipe
  (`"initialization": { "recipe": "<id>" }`); `Test-AppManifest` refuses anything else.

## Writing a recipe

1. Find the application's **documented** mechanism (official CLI, documented API, documented SQL or configuration).
   If there is none, add a `manual` entry with instructions instead. Never automate an undocumented endpoint.
2. Add an entry to `$script:Recipes` in `lib\AppInitialization.psm1`: `id`, `application`, `kind`, `recipeVersion`,
   `match { image; versions; versionsLabel }`, `defaultCredential { user; documented; detection }`, `summary`, `docs[]`,
   `steps[]`, `manual[]`, `limitations[]`.
3. For an automated recipe, write `Invoke-<App>Initialization($Recipe, $Journal, $Target, $Exec, [switch]$PreviewOnly)`:
   - every side effect through `$Exec` (so tests can simulate it);
   - detect the real state first; return `already-initialized` without changing anything when someone else set it up;
   - save a generated secret with `$Exec.SaveSecret` before using it; never put it in the journal, a command line
     or an error message;
   - refuse unsupported versions;
   - call `Set-JournalStep` and `$Exec.SaveJournal` after each step;
   - with `-PreviewOnly`, only read.
4. Dispatch it in `Invoke-InitializationRecipe`, add a Docker executor if it needs other commands, and a resolver in
   `Resolve-InitializationTarget` (webui.ps1) that finds its containers.
5. Tests: offline with a simulated executor (fresh, idempotent, interrupted + resumed, already initialized, name
   collision, unsupported version, leak checks) and live on disposable containers, like `tests\Test-Initialization.ps1`.
6. Reference it from the catalog manifest with `"initialization": { "recipe": "<id>" }`.

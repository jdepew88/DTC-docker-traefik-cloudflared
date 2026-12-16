# Integration workflow: primary domain, consolidated findings, existing routes (1.5.0)

Putting an existing container behind a hostname is one workflow: **Add application > Discover existing application**.
The **Integrate…** button on the Applications page opens the same form for that container. The API endpoint
`POST /api/integrations/plan` (agent: `plan-integration`) uses the same rules.

1. Select the application.
2. Enter a **subdomain** (suggested from the name). The domain is the primary domain from Settings.
3. Choose the sign-in (default: Settings > Default sign-in).
4. Choose local only or public through Cloudflare.
5. Review, approve, verify.

## Primary domain and default sign-in

Settings > **Primary domain and default sign-in** stores two values in `config\setup.json` (`deployment.primaryDomain`,
`deployment.defaultAuth`). Like the rest of `config\`, they are kept by upgrades and backups.

The primary domain is resolved in this order:

1. the saved setting;
2. the only allowed Cloudflare domain;
3. otherwise none. "Local only" stores `-`. With several Cloudflare domains, the page asks once.

Changing it never rewrites existing hostnames.

**Beginner and Intermediate** show `subdomain .primary-domain` and the resulting hostname:
- a pasted `app.primary-domain` (or `https://…/`) becomes `app`;
- a doubled suffix is removed;
- invalid DNS labels are refused.

**Advanced and Expert** keep the full hostname and domain choice. The API accepts `subdomain`, or `hostname` as before.

## Findings (diagnostics)

Validation runs over the whole service registry. A preview now shows only the findings of the application being changed,
including the mirror finding another service reports about it. Each finding has:

- a stable `id`, a `severity` and a `subject`;
- a message and a resolution;
- the stages that found it.

The same id and subject appear once; the details of every stage are kept. Findings that belong only to other services
are counted, not listed; if those services have errors, one `registry.unrelated-errors` finding says so.

| id | when |
| --- | --- |
| `publication.unauthenticated` | published with no authentik, no Cloudflare Access and no declared native login; one warning, needs acknowledgment |
| `publication.native-auth` | published with the application's own login (declared or verified; a note) |
| `hostname.conflict` | an unrelated route owns the hostname (one blocker) |
| `hostname.duplicates` | several records of the same application route the hostname (choose `updateRoute`) |
| `network.attached-manually` | attached to the proxy network now, but its Compose file does not declare it |
| `network.not-attached` | not attached (the attachment is offered, never silent) |
| `backend.plain-http` / `backend.tls-verify-disabled` / `backend.tls-verified` | transport between Traefik and the backend; certificate wording only for HTTPS |

**Cloudflare Access** is used only when it is chosen (`auth: cloudflare-access` or `layered`, or `access: true`).
Publishing alone no longer turns it on, so authentik-protected publications never ask for Access emails.

## Existing routes of the same application

Before planning, DTC asks who already routes the hostname:

| Ownership | DTC treats the route as the same application when… | Result |
| --- | --- | --- |
| **same application** | the route targets one of its containers, a Windows port it publishes, or names its container in the description | **Update** that route: same name, hostname, router file, middlewares and sign-in. Only the backend moves to the container. The route is adopted by the integration if it had no owner. DNS and tunnel are reused (`none` actions), and existing authentik objects are reused. |
| **duplicates** | several records match | a reconciliation choice is required; the others are left untouched |
| **unrelated owner** | the route matches none of the above | one conflict blocker |

Further behaviour:

- **Preview:** a preview writes nothing.
- **Re-applying:** an unchanged configuration is "Already up to date".
- **Rollback of an update:** restores the previous route definition. It never removes the route, and never deletes reused authentik objects.
- **Network state:** network membership comes from `docker inspect` at preview time. The connection test runs inside Traefik's network namespace.

## Migration and rollback

**Migration:**

- Nothing needs migrating. Without `primaryDomain`, the only Cloudflare domain is used.
- Existing routes are untouched until you update them through a review.

**Rollback of the release:**

- Reinstall the previous version. The two new `setup.json` keys are ignored by older versions.
- An updated route keeps working under older versions.
- Its `owner` field is understood since 1.3.

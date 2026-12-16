# Manager interface: layout, navigation and the Services page

This document covers how the manager adapts to the space it has: the sidebar, page widths, the Services page in its
three layout modes, connection methods and the publication settings.

## Shared layout

- **Page width.** Operational pages (Overview with its request flow, Services, Applications, App Catalog, Installed apps,
  Identity & Access, Cloudflare, Backups, Diagnostics) use the available width, up to 2400px. Reading pages (Help,
  Settings, Setup journey, the deployment chooser) keep a reading width of 1180px. Paragraphs never run wider than
  about 110 characters, whatever the page width.
- **Side padding** scales with the window: `clamp(1rem, 2.2vw, 2.25rem)`.
- **No mid-word breaks in tables.** Table text uses `overflow-wrap: break-word` instead of `anywhere`. A container
  name or hostname only breaks when it cannot fit at all, so columns are sized by their content and names are not
  split into fragments. Long endpoints use the shared `endpoint` treatment instead:
  - one line, ending in an ellipsis where space runs out;
  - the full value in the tooltip;
  - a copy control where it matters.
- **Container queries.** Layouts that depend on space respond to the width of their own container, not the window:
  - the Services table (`svc` container);
  - the Identity & Access application list (`launcher` container).

  Opening or collapsing the sidebar changes them immediately.

## Navigation

| State | Desktop (wider than 760px) |
| --- | --- |
| Expanded | Icons and labels (236px). |
| Compact | Icons only (64px). A tooltip names each icon on hover and keyboard focus. Section headings become dividers. |
| Hidden | The sidebar is removed from the layout. The content starts at the left edge, with no empty offset. |

- **Header button** (always visible, top left): hides or shows the sidebar.
  - It is a real button with `aria-expanded`, `aria-controls="rail"` and a label naming the action ("Hide
    navigation" or "Show navigation").
  - It therefore always restores the sidebar.
- **Collapse / Expand** at the bottom of the sidebar switches between expanded and compact.
- **Saved preference.** The choice is saved per browser in `tpm.nav` (expanded or compact) and `tpm.navHidden`, so it
  survives navigation and reloads.
- **Default without a saved choice:** compact in windows narrower than 1100px, which suits two side-by-side windows,
  and expanded otherwise.
- **Drawer (760px and narrower).**
  - The sidebar becomes a drawer over the page, so the content keeps its full width.
  - Focus moves into the drawer, and the page behind it is inert.
  - Escape, the backdrop or choosing a page closes it, and focus returns to the toggle.
  - The old drop-down navigation list is gone.
  - During the setup journey, a slim progress bar stays under the header.
- **Active page** highlighting is kept in every state.
- **Reduced motion.** With `prefers-reduced-motion`, nothing animates.

## Services page

The page shows one table, presented according to the width the table actually has:

| Table width | Presentation |
| --- | --- |
| 1400px and wider | Full table: Service, Hostname, Destination, Publication and sign-in, Traefik, and the actions Open, Edit, Details and ⋯. |
| 1041 to 1399px | As above, with the Traefik status moved under publication and sign-in. |
| 621 to 1040px | Combined. The hostname and destination are readable lines under the name, and the status chips share one column. The actions are Open, Details and ⋯; Edit is in the menu. |
| 620px and narrower | Compact list. Each entry shows the name, hostname, publication, sign-in and routing status, then Open, Details and ⋯. |

- **Column widths.** Hostname and Destination take fixed shares of the width and never push the table wider than the
  page. Typical names stay whole: `apache-guacamole-guacamole:8080` fits on one line at a 1440px window with the
  expanded sidebar. An exceptionally long value ends in an ellipsis, with the full value in the tooltip and in
  Details.
- **Details** expands under the row:
  - connection methods;
  - publication, Traefik routing and backend type;
  - sign-in status, with **Go to Identity & Access** (`#identity/apps/<service>`, which highlights the application);
  - Edit settings, Check health, Turn routing on or off, and Remove….

  On a phone, every management control is reachable here.
- **Actions menu (⋯).** It follows the WAI-ARIA menu-button pattern:
  - Enter, Space or ArrowDown opens it;
  - the arrow keys, Home and End move between items;
  - Escape closes it and returns focus to the button;
  - Tab closes it.

  It contains Details, Edit (narrow layouts only), Check health, Disable or Enable, and Remove….
- **Safeguards.** Disable and Remove still go through the server's change preview and confirmation; nothing is applied
  from the menu itself.
- **Container state.** A stopped container is shown on its row (for example "Container exited") once the Docker facts
  load.
- **Sign-in indicators** show each sign-in layer separately: `Cloudflare Access`, `authentik sign-in`, `App login only`
  (no sign-in in front of the app) and `This network only`. The old "Public, no sign-in" style of label is gone.

### Connection methods

Connection methods come from `GET /api/services/connections`, which is read-only and makes one `docker inspect` call.
The function behind it is `Get-ServiceConnectionMethods` in `lib/BackendResolver.psm1`.

| Kind | When it is shown | Link |
| --- | --- | --- |
| `public` | The service is published through Cloudflare Tunnel: one entry per hostname. | Yes, unless the route is turned off. |
| `local-proxy` | Only when the service has `localHostnames`. Nothing sets it today; it is reserved for a future local reverse proxy with local DNS. | Yes. |
| `direct` | A host port Docker really publishes for the routed container port (`localhost:<hostPort>`): "This PC only" for loopback bindings, "This PC and the local network" for all interfaces. Also a Windows app (`localhost:<port>`) or the configured address of a LAN device. | Yes. |
| `docker` | The backend Traefik uses (`http://container:port`), with its Docker networks. | No. It does not resolve from the desktop browser. Copy only. |

The connection methods follow these rules:

- **Nothing is invented.**
  - No LAN IP address is guessed.
  - No port is published.
  - No local DNS name is assumed.
  - Databases and caches (`privateService`) never get an access method, even when they publish a port.
- **No Docker facts.** When Docker does not answer, the configured addresses are shown, with the reason.

### Publication settings

The Services page manages routing and publication. **Identity & Access** manages authentik: the form shows authentik's
status and a link there, and editing a service keeps its current sign-in.

| Mode | Meaning |
| --- | --- |
| Public — Cloudflare Tunnel | Published through the tunnel without a Cloudflare Access login. The app may still be protected by authentik. Recommended when it is. |
| Public — Cloudflare Tunnel + Access | Cloudflare Access (a sign-in page) in front of the app. Turnstile is a separate bot check and is not involved. With authentik as well, this is layered authentication: visitors sign in twice. The form says so, and the existing explicit layered flag is kept. Recommended without authentik. |
| Local only | Not published through Cloudflare. The local Traefik route and any direct or LAN access stay as they are. |

- **Publishing without any sign-in.** Publishing a new service publicly, with neither Cloudflare Access nor authentik,
  needs an explicit confirmation checkbox. Changing an existing service to that mode needs it too.
- **Turning routing off** is a separate advanced control, "Traefik routing on". It removes routing without removing
  the service. It is not the same as Local only, which keeps the local route.
- **The app keeps running.** No publication setting stops or uninstalls the app.

Changing labels does not change any existing service. The stored model (`cloudflare.publish`, `cloudflare.access`,
`auth`) is unchanged.

## Testing

| Suite | What it covers |
| --- | --- |
| `tests/Test-ResponsiveBrowser.ps1` | Headless Edge, the Cloudflare API mock, fixture services (no Docker containers). Widths 2560, 1920, 1440, 1280, 1024, 960, 768, 600, 390 and 320px. Expanded, compact and hidden sidebar; resizing without reload; drawer; keyboard menu; copy; publication safeguards; reduced motion; a dialog at 320px; light and dark themes; no horizontal scroll on every main page at 1920, 1024 and 390px. `-Before -Repo <older worktree>` takes the same screenshots of an older version without assertions. |
| `tests/Test-BackendResolver.ps1` | Connection methods (unit). |

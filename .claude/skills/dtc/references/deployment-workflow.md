# Deployment workflow

## Plan

```
dtc.ps1 plan -Draft <draftId> -Access local|lan|public [-Hostname <host>] [-Auth authentik|cloudflare-access|native|none]
             [-Project <name>] [-Acknowledge <finding-id>,auth:<choice>] [-Setting id=value ...] [-AnotherInstance]
```

- `local`: no route, nothing published. `lan`: Traefik route (this PC; LAN access needs Traefik on the LAN, which DTC
  does not change). `public`: route plus Cloudflare DNS and tunnel route through the existing tunnel; the hostname
  must be in a domain listed by `status`.
- Default authentication for `lan`/`public` is authentik ForwardAuth when `status.identity.authentikReady`; with
  authentik the route is published only after an anonymous request is verified to be sent to sign in, and no direct
  port bypasses it. Apps with their own clients (mobile, API, sync) may break behind ForwardAuth: the plan's
  `authenticationOptions` and `warnings` say so; present the trade-off.
- `-Acknowledge` only finding ids the user has read and accepted in the chat, and `auth:<choice>` only when the
  user chose that option knowing why it needs acknowledgement.
- `-Setting` only for plain settings (`agentMaySet = true`, e.g. an e-mail address or time zone the user gave you).
  Passwords, secrets, generated values and host folders are refused by DTC (403) by design.
- `blockers` must be empty and `agent.planId` present before anything can be approved. The client prints a condensed
  plan; add `-Full` only when you need the Compose text or diffs.

Integrations (existing container, DTC Integrated): `plan-integration -Container <name> -Port <n> -Hostname <host>
[-Publish]`. Rollback of an operation: `plan-rollback -Operation <id> [-DeleteData]`.

## Present (always, before asking to proceed)

Build it from `agent.summary` and the plan; do not embellish. Use these headings, skipping empty ones:

```
Plan <agent.code> - <summary.title>        (expires <agent.expiresAt> UTC)
Application   name, catalog or imported, source link, declared licence (+ licence caveat), recipe trust
Ownership     summary.ownership.text; what will be created; what existing things change (should be none)
Services      name (role): image@digest; health checks / dependencies from the draft; resources if listed
Data          volumes; secrets (names only, generated on the PC)
Network       networks; ports (none published unless listed); hostname, access
Sign-in       summary.authentication.text; native login kept; client-app caveats
Cloudflare    each action; OVERWRITES flagged
Exposure      NEW PUBLIC HOSTNAME ... (if public)
Review        findings (severity: message), warnings
Separate confirmations required in the browser: summary.required[].label
Backups / rollback / verification: summary.backup, summary.rollback, summary.verification
```

Then ask whether to request approval. A plan the user does not approve is simply left to expire (15 minutes).

## Approve, apply, verify

1. `dtc.ps1 request-approval -Plan <agent.planId> -Digest <agent.digest>` -> `requestId`, `code`.
2. Tell the user: open the Deployment Manager, page **Claude Code**, check that the request shows code `<code>`,
   tick the separate confirmations they agree to, and press Approve (or Deny). Every acknowledgement you passed
   (`-Acknowledge`), every setting you chose (`-Setting`), ports opened to the network and reused data appear there as
   their own confirmations: list them in the chat so the user knows what they are accepting. Never open the browser, click, or use
   a signed-in session for them.
3. `dtc.ps1 wait-approval -Request <requestId>` (polls up to 15 minutes). `denied`: stop and ask what to change.
   `expired`: plan again (new digest, new approval).
4. `dtc.ps1 apply -Request <requestId>` exactly once. It can take minutes (image downloads). The result has `ok`,
   `operationId`, `stages`, `verification`, and for installs the URL and a credentials file path (tell the user where
   it is; never open it).
5. `dtc.ps1 verify -Operation <operationId>`; report every stage with its status. `authorized-access` is always "not
   tested" (it needs the user's own sign-in): ask the user to sign in once and confirm.

If `apply` exits non-zero or `ok` is false: do not apply again (an approval runs once; a retry returns the recorded
result). Read `dtc.ps1 operation -Operation <id>`, explain the failed stage, and offer either a fix plus a new plan, or
`plan-rollback -Operation <id>` followed by its own approval and `apply`.

## What the agent API does not do (send the user to the manager)

Updating, restarting, stopping, backing up, restoring or removing installed apps (Installed apps page); protecting
or unprotecting existing routes and integrations (Identity & Access, Applications pages); switching an Observed app to
Integrated; Cloudflare/authentik/AI credentials and settings; AI assistance for open questions; anything on Setup,
Cloudflare, Backups or Projects. Say so plainly instead of working around it.

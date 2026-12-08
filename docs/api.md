# The client API (v1) — design of record

Mari consumes SessionBridge through this API, not by writing job files
directly. The file contract does not go away: it remains the bridge's
local shape underneath. The API is a thin, authenticated HTTP surface
that writes submissions into the same `inbox/`, reads the same
`outbox/`, and inherits the runner's validation, claim, and
exactly-once semantics wholesale — it reimplements none of them.
(Ruling of record: the API is the v1 integration shape, chosen over a
file-contract-only integration, 2026-12-07.)

## Shape

A companion service, `windows/sessionbridge-api.ps1` (PowerShell,
`System.Net.HttpListener`), installed **opt-in** (`install.ps1
-WithApi`) and run by its own scheduled task in the bridge user's
interactive session, headless like the runner's. It never executes
jobs. It only:

- accepts a submission and writes `<id>.json` into `inbox/`
  (atomically), then best-effort fires the runner task — a failed fire
  is not an error; the runner's tick drains anyway;
- serves status, output, and health reads out of `outbox/`;
- deletes a still-queued job (present in `inbox/`, never claimed).
  It cannot kill a running job — the runner's orphan semantics are
  untouched, and v1 does not pretend otherwise.

Config (in `sessionbridge.config.json`): `api.enabled` (default
`false`; the service refuses to start without it), `api.port`
(default 8734), `api.bind` (below), `api.fireOnSubmit` (default
`true`). The API script is part of the integrity manifest whenever it
is installed, like the runner and the adapters; the token file is a
secret and is never hashed into the manifest.

## Exposure

Default bind is **loopback only** (`http://127.0.0.1:<port>/`).
`api.bind: "tailnet"` binds the machine's tailnet address instead —
the Mari shape: the poster lives on another machine of the same
tailnet, and the tailnet's encryption and device identity carry the
transport (see `docs/tailscale.md`; the ACL guidance there applies to
this port exactly as to SSH). The address must sit on the **Tailscale
interface**: 100.64.0.0/10 alone is not proof (it is also ISP CGNAT
space), so the service checks the adapter and refuses to start if
the only addresses in the range are not Tailscale's. There is
deliberately **no LAN/wildcard bind in v1**: a bind-all-interfaces
option is how a job-execution surface ends up reachable from a
coffee-shop network.

**One-time URL reservation (non-loopback binds).** Windows requires
a URL reservation before a non-administrator account can listen on a
non-loopback prefix. The first start with `"bind": "tailnet"` is
refused with "Access is denied", and `api.log` names the exact fix —
run once from an elevated prompt:
`netsh http add urlacl url=http://<tailnet-ip>:<port>/ user=<the bridge user>`.
Loopback binds need no reservation. (Proven live on the 0.5.0
verification pass: the refusal, the reservation, then the successful
tailnet listen and a cross-machine round trip.)

## Auth

A per-install bearer token: 32 random bytes, generated at install
time into `api.token` in the bridge root (protected by the root's own
permissions — the same trust boundary as the inbox itself). Every
endpoint, health included, requires `Authorization: Bearer <token>`;
anything else gets 401 and nothing else — no unauthenticated surface
exists to enumerate. Rotation is replacing the file and restarting
the service. HMAC request signing is a documented future hardening
option, not v1: over loopback or a WireGuard tailnet, a bearer token
is proportionate, and signing can be added as `/v1` evolves without
changing the resource shape.

## Versioning

The version is a path prefix: `/v1/...`. An unknown version returns
404 with a JSON error naming the supported versions. Breaking changes
ship as a new prefix; `/v1` never changes meaning under a client.

## Endpoints (v1)

| Method & path | Behavior |
|---|---|
| `POST /v1/jobs` | Body is a job JSON object (the file contract's schema). Minimally validated at the edge (JSON object; safe-string `id`; `adapter` and `mode` present — the runner remains the validator of record). Writes the inbox file; 202 `{id, state:"queued"}`. **Ids are single-use through the API:** 409 whenever the id already exists — queued in `inbox/`, holding a status record, or present in the runner's claim set (which retention never prunes). A client that gets a 409 after a network failure should GET the job to learn its state, not pick a new id blindly. |
| `GET /v1/jobs/{id}` | The status JSON from `outbox/` (200). A job still only in `inbox/` returns a synthesized `{id, state:"queued"}`. Unknown id → 404. |
| `GET /v1/jobs/{id}/output` | The output text (200, `text/plain`). No output yet → 404. |
| `GET /v1/jobs` | Array: every status in `outbox/`, plus synthesized `queued` entries for inbox-only jobs. |
| `DELETE /v1/jobs/{id}` | Removes a queued, unclaimed job → 200. A job with any status or claim record → 409 (v1 does not cancel running or finished work). Unknown id → 404. One honest caveat: DELETE is exact against the records, but a drain that has *already read the job file* in the instant before the delete — before its claim lands — may still run the job; its status will then appear. A client that needs certainty checks the job's state after deleting. |
| `GET /v1/health` | The bridge health record (200), or a synthesized record saying none exists yet. |

All errors are JSON: `{"error": "..."}` with the matching HTTP status.

## Operating notes

- **Single-threaded by design.** Requests are served one at a time;
  every operation is a small file read or write, so this is ample for
  a single-user bridge — but a client that stalls mid-request blocks
  the queue behind it until it finishes or disconnects. Keep client
  timeouts short.
- **Removing the API.** `uninstall.ps1` unregisters the API task (and
  `-RemoveData` deletes the whole bridge root). The service script
  itself is part of the install — `install.ps1` refreshes it on every
  run, like the runner — so deleting `sessionbridge-api.ps1` by hand
  leaves the integrity manifest pointing at a missing file and the
  runner refuses to run until `install.ps1` is re-run (its message
  names the fix). To stop the API without removing it, set
  `api.enabled` back to `false` and stop the API task.

## What the API does not change

- The runner still validates every job (mode required, ceilings,
  adapter rules) — an API-accepted job can still be *rejected by the
  runner*, and its status says so. 202 means queued, never "will run".
- Exactly-once is the runner's claim machinery, unchanged.
- Whoever holds the token can run code as the bridge user — the same
  rule as inbox write access, stated for the new surface: guard the
  token like the credential it is.

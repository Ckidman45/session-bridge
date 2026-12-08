# Security policy and threat model

## The one-sentence version

**Anyone who can write a file into the bridge's `inbox/` folder can run code as
you, in your desktop session, with your signed-in CLI's credentials.** The inbox
folder's permissions *are* SessionBridge's security boundary. Everything else
in this document is defense in depth around that fact.

## What SessionBridge is (and is not)

SessionBridge is a local automation bridge for *your own* agent workflows: an
external program you control drops a JSON job into a folder; a runner inside
your interactive session executes a coding CLI you are already signed in to;
results come back as files. It opens **no network listener** and adds no remote
access of its own — reaching the inbox requires whatever transport *you* chose
(local folder, SSH, a synced folder, a network share), and that transport's
security is yours to configure.

It is **not** a sandbox, a multi-tenant service, or a safe way to accept jobs
from parties you do not fully trust.

## What the runner enforces

These controls assume the job author is *semi-trusted* (your own orchestrator)
and exist to stop accidents, prompt-injected field values, and silent misuse —
not a determined attacker with inbox write access, who does not need them to
be weak:

- Prompts are delivered on stdin, or as a single quoted argument for CLIs that
  only accept an argument prompt. Job fields are never shell-interpolated, and
  the composed command line quotes every argument using the Win32
  `CommandLineToArgvW` rules (backslashes doubled before quotes) — the test
  suite proves an adversarial prompt arrives as exactly one argv element.
- `mode` is a **required, explicit** job field: a job that does not declare
  its permission level is rejected, never silently defaulted. `mode`,
  `effort`, and `model` are validated against per-adapter allowlists
  and patterns that reject option-shaped values (anything starting with `-`),
  so a job file cannot smuggle flags such as `--dangerously-skip-permissions`
  into the invocation. The runner additionally scans the *composed* argument
  list against a bypass-flag denylist (`--dangerously-*`, `*bypass*`,
  `--yolo`, `skip-permissions` patterns) and rejects the job if an adapter
  file tries to emit one. Adapters are still data files — review any adapter
  you did not write.
- A configurable **mode ceiling** is the *owner's* dial. The shipped example
  config sets it to the read-only mode, but the owner may set it to any
  tier (or an adapter-specific mode name), or to `none` / omitted *in a
  present config* — **no ceiling at all**, in which case any mode an
  adapter defines is available to any job that declares it. When a ceiling
  is set, jobs above it are rejected, and the rejection record still states
  the mode the job asked for. Safety here comes from explicitness, not
  restriction: every status record states the mode the job ran (or asked
  to run) at. **A missing config file is never an implicit "no ceiling":**
  since 0.4.0 the runner refuses to run without a config (the installer
  always seeds one), so ceilings can only be removed deliberately, in
  writing, inside a present config.
- **Ambient CLI-config isolation (0.4.0).** For adapters that declare an
  isolation surface (today: Claude Code), every run is isolated from the
  *user's* ambient CLI configuration: the runner passes a bridge-owned
  `--settings` file, restricts setting sources to `project,local` (the
  user source — which carries the owner's interactive grants — is never
  loaded), and applies `--strict-mcp-config` with a bridge-owned MCP
  config: empty by default; when the job declares MCP tools, a per-job
  config filtered to *only the declared servers*, copied from the
  project `.mcp.json` / user config (a declared server defined in
  neither keeps the empty config — the tools are unavailable, never a
  silent widening to every configured server). When a job
  declares **`allowedTools`**, the bridge-owned settings file's
  `permissions.deny` enumerates every known tool the job did *not*
  declare — and deny beats allow across all sources in Claude Code's
  precedence, so a project allow-rule cannot widen a job past its
  declared set. Declared tools are validated against the adapter's known
  tool list and the owner's `toolCeiling` config dial; when a job
  declares no `allowedTools` but a `toolCeiling` is set, the ceiling
  itself becomes the deny basis, so omitting the declaration cannot
  defeat the owner's cap. Every status
  record states the isolation applied and the deny list in force. The
  residues of this isolation are listed under "What it does not protect
  against" — they are real, and they are recorded per-run, not hidden.
- A configurable **model ceiling** (0.4.0) bounds model cost the same way:
  adapters that declare ranked model aliases (`modelRanks`) reject jobs
  naming a model above the owner's `modelCeiling` dial (default
  `sonnet`) before the CLI runs. A job that declares *no* model is also
  checked against the project settings' own `model` pin (the project
  sources are loaded for isolation adapters, so an over-ceiling pin
  would otherwise spend silently); the CLI's built-in default, with no
  project pin, remains the owner's global choice and is not bounded by
  the dial.
- Status and artifact writes are **reader-tolerant** (0.4.0): the atomic
  write retries with backoff and falls back to an in-place overwrite, so
  a client polling a status file cannot silently destroy the run's
  outcome record; a final status that still cannot be written is logged
  as a `WRITE FAILURE` and preserved under `outbox\_dropped-status\`.
- Retention is bounded by **age and count** (0.4.0): each tree (done,
  archive, outbox) is also pruned to a configured maximum file count.
- **Console suppression** (0.4.0): the scheduled task's action runs the
  runner under `conhost.exe --headless` where available, and the
  runner's process capture inherits that headless console — a drain
  opens no visible windows on the logged-in desktop (proven with a
  window-event watcher on a real Windows host). Where `conhost.exe` is
  absent the installer falls back to a plain action and warns; the
  bridge still works, but job processes may flash console windows.
- The health record **pins what ran** (0.4.0): it carries the runner and
  config SHA-256 hashes alongside the active dials. On the
  missing-config refusal record (H4) the config hash is null — there is
  no file to hash; that record's `configOk` flag and error text carry
  the refusal.
- Drains execute up to `maxConcurrency` jobs in parallel (**default 5**;
  set 1 for serial). Parallelism does not weaken at-most-once: claims are
  taken serially, in inbox order, as one atomic check-and-append per id
  under a per-id claim lock, before any execution starts; and a per-job
  execution lock means two jobs under one id never run at the same time
  while the runner lives (the second defers to a later pass of the same
  drain). If the runner is killed mid-job, the orphaned CLI keeps
  running and the bridge deliberately will not start a same-id job
  until it exits — the bridge never kills an orphan itself (see
  "Orphans" below). The limits are
  the ones stated for claiming below — a crash between claim and status
  still resolves to "already processed" / `interrupted`, never a re-run.
- `cwd` must exist and sit under a configured allowlist of roots, with
  junctions and symlinks resolved before the comparison.
- Timeouts are enforced by the runner, which kills the CLI's whole process
  tree. Captured output is capped (default 50 MB): the runner checks the
  captured total as it polls (every ~100 ms) and kills the CLI past the
  cap — the check is at poll granularity, so a fast producer can exceed
  the cap in memory before the check lands; stored artifacts are
  additionally truncated at 1,000,000 chars per stream. Jobs are at-most-once, claimed by **content hash**: every status
  record carries `jobSha256`, the SHA-256 of the job file's exact bytes,
  and every claimed hash is also appended — before validation, so rejected
  and malformed posts claim their bytes too — to a per-id **claim set**
  (`outbox\archive\<id>.claims.json`) that retention never prunes.
  Identical bytes under an id never run twice — an intervening
  different-bytes post under the same id cannot evict an earlier claim,
  because the set, not the one live status record, is the authority. A
  duplicate delivery is reported "already processed" and archived with the
  recorded status left untouched, and one left mid-run by a crash (status
  still `running` with the same hash) is recorded `interrupted`, never
  blindly re-run. Changed bytes under the same id are a deliberate repost
  and run fresh, with the prior artifacts archived first. The job file is
  archived *before* the final status is written, on every path, so no crash
  window can leave a finished job looking unclaimed in the inbox. Two
  honest limits: a claims file that exists but cannot be parsed **fails
  closed** — jobs for that id are recorded `failed` and never run until an
  operator deletes the file and lets the runner rebuild a conservative set
  from prior records — and if the runner dies in the milliseconds between
  recording a claim and writing the job's `running` status, those bytes
  are refused as "already processed" even though they never ran; repost
  with changed content or a new id. (A job *held* by a failed auth
  preflight is not processed at all: its claim is withdrawn, and it runs
  normally on a later drain.)
- **Orphans.** If the runner is killed mid-job (or the machine stops),
  the job's CLI may outlive it — an *orphan*. The bridge detects it on
  the next drain: a `running` status records the CLI's pid (`cliPid`),
  and while that pid is alive the drain logs an `ORPHAN:` line in
  `runner.log` and leaves every same-id job queued, unclaimed — no
  same-id job starts until the orphan exits, at which point the
  original attempt is resolved `interrupted` and the queued job runs
  normally. The bridge **never kills an orphan itself**: it did not
  start that process in this drain, and killing a process it cannot
  fully account for would be worse than waiting. One narrow case has no
  pid to check: if the runner died in the instant between starting the
  CLI and recording its pid, the `running` status has no `cliPid`.
  While such a status is younger than the job's timeout window the
  attempt is treated as possibly alive — same-id work defers with an
  `ORPHAN-UNKNOWN:` log line — and only a pid-less `running` status
  older than that window is resolved `interrupted`. The cost of a
  crash is therefore a same-id job that sits queued until its orphan
  exits (or its window passes), never a double execution.
- The runner verifies a SHA-256 **manifest** recorded at install time,
  covering the runner script, the config, and every adapter file, and refuses
  to run on any mismatch, missing file, or unlisted file. This is
  tamper-evidence against accidents and drift — anyone who can write the
  bridge root can also re-record the manifest (that is the installer's normal
  job), so it does not protect against a writer to the root.
- A malformed **or missing** config fails closed: the runner logs the
  error, records it in the health file, and refuses to run — it never
  silently falls back to default policy, and a deleted config never
  silently removes the ceilings. A legacy single-hash integrity manifest
  is likewise refused (it covered only the runner); re-running the
  installer records the full manifest.
- Every run leaves an audit trail: the exact prompt, stdout/stderr, and a
  structured status record with the job's author/charter provenance fields.
  That trail is retained in the outbox (readable by anyone with access to
  your profile) and pruned after the configured retention window.

## What it does not protect against

- **Inbox writers.** Write access to `inbox/` is code execution as the
  logged-in user, at any mode your ceiling allows. If you raise the ceiling
  to an edit or auto mode — or remove the ceiling entirely, which is your
  right as the owner — an inbox writer can make the CLI edit files and run
  commands accordingly. **No mode setting changes this boundary**: a
  read-only ceiling limits what a job can *do*, but the inbox's permissions
  decide who can *ask*, and anyone who can ask can spend your CLI quota and
  read whatever the CLI can read. The threat model is unchanged by every
  dial in this document.
- **The CLI's own configuration in the job's `cwd` — the bounded part and
  the residue.** A job's mode bounds what the *bridge* asks the CLI to do;
  it does not sandbox the CLI. Since 0.4.0, for Claude Code the bridge
  *bounds* the project config surface: project allow-rules cannot widen a
  job that declares `allowedTools` past its declared set (deny beats
  allow), and `.mcp.json` servers load only when the job declares MCP
  tools — and then only the declared servers, through the bridge's
  filtered strict config. Two residues stand, and both are recorded on every status
  record: **(1) hooks** — shell commands defined in project
  `.claude/settings(.local).json` execute on CLI events; no Claude Code
  machinery bounds them short of not loading project sources at all,
  which the bridge does not do (project sources also carry legitimate
  non-permission configuration); **(2) jobs that declare no
  `allowedTools`** get a deny enumeration only when the owner set a
  `toolCeiling` (the ceiling becomes the basis); with no ceiling set,
  workspace allow-rules govern tool approval under the declared
  permission mode, exactly as in an interactive run. For the other adapters there is no equivalent
  machinery today: Codex reads its `config.toml` / project `.codex/`
  configuration, including MCP servers and approval defaults; Gemini CLI
  reads `.gemini/settings.json`, including MCP servers; OpenCode reads
  `opencode.json`, including its permission rules and MCP servers — all
  unbounded by the job's mode. Review a directory's CLI config before
  pointing jobs at it, the same as you would before running the CLI
  there yourself.
- **Prompt content.** A read-only-*mode* job still sends its prompt to a model
  with your CLI account. Prompts you did not write can waste quota, and a CLI's
  read-only mode is the vendor's enforcement, not ours.
- **The CLI itself.** SessionBridge inherits each CLI's own bugs, permission
  model, and data handling. Read the vendor's documentation for the mode you
  map to `auto` — for some adapters that mode is intentionally unsandboxed and
  exists only so the common scale is complete.
- **Your transport.** A synced-folder provider can read your job files and
  results (they contain prompts and model output). An SSH route is only as
  strong as your key management. A world-writable network share would be a
  critical misconfiguration. Synced folders carry one more risk: a conflict
  copy delivered again under the *same* id is recognized by its content
  hash and never executes twice, but a duplicate renamed to a *different*
  id is a new claim the runner cannot recognize as the same job — prefer
  the SSH route for edit-enabled bridges.
- **A compromised runner machine.** If the machine or the user account is
  compromised, the bridge's hash check and logs do not save you.

## Recommendations

- Choose your mode ceiling deliberately. The shipped example starts at
  read-only, which is the right default while a bridge's inbox writers are
  unproven; raising it, or removing it entirely, is a legitimate owner
  choice once you trust everyone who can write to the inbox — the bridge
  does not second-guess it. If you want edit-enabled work *separated*
  (its own audit trail, its own root), a second bridge profile (see
  `docs/customization.md`, Profiles) gives you that separation; it is an
  organizational option, not a requirement.
- Set `maxConcurrency` to 1 for job streams whose jobs edit the same
  working tree: parallel CLIs are independent processes, and the bridge
  cannot merge their edits for them.
- Keep the bridge root under your user profile, with default ACLs. Never place
  the inbox on an anonymously writable share.
- Treat job files from other machines as code: prefer the SSH transport with
  key auth over synced folders for anything beyond read-only jobs.
- Review `outbox/` results and `runner.log` periodically; the audit trail only
  helps if someone reads it.

## Reporting a vulnerability

Please report suspected vulnerabilities privately to the maintainers rather
than in a public issue: if you obtained this project from a git host with a
private vulnerability-reporting feature (for example GitHub Security
Advisories, "Report a vulnerability"), use it; otherwise use the contact
shown on the repository page. Allow a reasonable fix window before
disclosure. Because this project's central
risk is by-design (inbox write = execution), reports that restate the threat
model above are appreciated as documentation feedback, not security issues.

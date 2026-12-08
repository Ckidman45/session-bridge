# Transport guide: Tailscale (the tailnet option)

SessionBridge has no Tailscale code, and it needs none. The bridge root
stays a plain local folder on the runner machine; Tailscale's job is to
carry the SSH/scp transport (Route 2 in `docs/setup.md`) between your
machines over an encrypted, identity-checked network that works wherever
the machines are — no port forwarding, no VPN server to run, no exposing
SSH to the internet. This guide is that route, end to end, in the shape
it is actually run in production: one Windows machine hosting the
bridge, one or more client machines posting jobs to it over the tailnet.

If you have not set up the basic SSH route yet, read Route 2 first —
everything there applies unchanged; only the network underneath and the
hostnames differ.

## What you need

- A Tailscale account (a tailnet). Free tiers are fine.
- Tailscale installed and signed in on **both** machines — the runner
  (the Windows host with SessionBridge installed) and each client
  machine — under the same tailnet.
- The Windows OpenSSH Server on the runner, with key-based auth for the
  bridge user's account (Route 2's setup).
- SessionBridge installed on the runner (`docs/install.md`).

## Step 1 — Put both machines on the tailnet

Install Tailscale on the runner and the client, sign both into the same
tailnet, and confirm they can see each other:

```bash
tailscale status          # both machines listed
tailscale ping <runner>   # from the client; answers over the tailnet
```

Use the runner's **MagicDNS name** as the SSH hostname — the short name
(`desktop-1`) or the full one (`desktop-1.tail1234.ts.net`). MagicDNS is
on by default for the tailnet. Pick the name form and stay with it: a
machine's 100.x tailnet IP also works, but the name is the stable handle
(IPs can change when a node is re-registered, and in practice the name
form has proven the more reliable of the two).

## Step 2 — Post jobs over the tailnet

Nothing about the job flow changes; only `SB_HOST` (bash) /
`-HostName` (PowerShell) points at the tailnet name instead of a LAN
name:

Bash:

```bash
export SB_HOST="alex@desktop-1"                       # tailnet MagicDNS name
export SB_REMOTE="C:/Users/alex/session-bridge"       # bridge root on the runner
export SB_TASK="SessionBridge"                        # optional; this is the default
client/sessionbridge.sh submit job.json --wait
```

PowerShell:

```powershell
client\sessionbridge.ps1 -Action submit -JobFile .\job.json `
  -HostName "alex@desktop-1" -RemoteDir "C:/Users/alex/session-bridge" -Wait
```

The client scp's the job into the runner's `inbox/`, fires the
scheduled task over the same SSH connection, and polls `outbox/` for
the status and output files — seconds end to end when the fire step
works, tick-bound (logon / 15-minute tick) when it doesn't. Test the
full round trip with the smoke job from `docs/install.md` before
sending real work, exactly as with any other route.

## Step 3 — Tighten the tailnet ACLs

A fresh tailnet's default policy lets every device reach every other
device on every port. That is broader than this bridge needs. The only
tailnet traffic SessionBridge uses is SSH (tcp/22) from your client
machines to the runner. In the tailnet policy file (admin console →
Access controls), restrict it to that — shape:

```json
{
  "acls": [
    {
      "action": "accept",
      "src": ["tag:bridge-client"],
      "dst": ["tag:bridge-runner:22"]
    }
  ]
}
```

(tag the runner and the client machines under Machines in the admin
console, and declare the `tagOwners` in the policy so the tags can be
applied.) Everything else about your tailnet policy is yours; this one
rule is the bridge's whole network ask.

**Tailscale SSH** (the `ssh` section of the policy file) can replace
key management with tailnet-identity authentication where the *server*
supports it. SessionBridge's runner is a Windows host, and the route
this guide documents — and the one in production use — is the Windows
OpenSSH Server with key auth, carried over the tailnet. If your runner
were a platform with a Tailscale SSH server, the same ACL discipline
applies: only job-posting identities get SSH access to the runner.

## What the tailnet does and does not protect

Be precise about this, because it is the whole security story of the
route:

- **It does:** encrypt the transport (WireGuard), authenticate the
  *devices* on the network, and keep SSH off the public internet
  entirely. A job's content is exposed to nothing between the client
  and the runner except the two endpoints.
- **It does not:** authorize jobs. The bridge's rule is unchanged —
  **whoever can write the inbox can run code as the bridge user.**
  Tailnet membership is device identity, not per-job authorization:
  any process on a client machine that can use your SSH key can post
  jobs, and the bridge will run them. Treat the set of machines with
  inbox access as the set of machines trusted to submit work, because
  that is what it is.
- Node sharing and invited devices extend that trust to machines you
  do not operate. Do not share the runner node, or a client node, with
  anyone whose job submissions you would not accept.
- The usual endpoint hygiene still applies: key-based SSH auth only
  (no passwords), the bridge user's key kept on the client machines
  that post jobs and nowhere else, and the bridge root itself never
  re-shared over a second route (a synced folder, an SMB share) that
  quietly widens inbox write access past the tailnet ACLs above.

## Troubleshooting

- **`tailscale ping` works, SSH doesn't:** the OpenSSH Server is the
  usual gap on a Windows runner — check the service is installed and
  running, and that your ACLs (Step 3) actually permit tcp/22 from
  this client.
- **SSH connects but jobs sit in the inbox:** the runner drains at
  logon and on its tick, and only while the bridge user is logged in
  (the task is interactive-session only — see `docs/install.md`). The
  tailnet makes the runner *reachable*; it does not keep the bridge
  user logged in. If the client's fire step (`Start-ScheduledTask`
  over SSH) is permitted, jobs start immediately anyway.
- **Name resolves but the connection stalls, IP works (or the
  reverse):** switch to the other address form and stay with the one
  that works; a flaky form on one network is a known tailnet quirk,
  not a bridge problem.
- **Relayed connections are slow to start:** when two nodes can't
  connect directly, traffic relays through Tailscale's DERP servers.
  Job files are small; the latency shows up as a slower scp/ssh
  handshake, not as a failed round trip.

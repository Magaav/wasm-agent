# Managed guest onboarding (protocol 1)

For a **new local Windows guest**, use the [verified Latest line](INSTALL.md#windows-x64-github-latest-client).
That guest starts unbound. `wa setup` identifies it; setup neither authorizes automation nor changes
roles. Optional `/bind` uses two-sided approval. The preview package's interactive `setup` is separate:
choose `guest` for offline setup or `personal` for your own model on a **fresh** home. It refuses to
switch an existing role or reconfigure a bound, managed or unrecognized home.

For an already-running personal CLI on Linux or Windows, use the two-sided
[`/bind` flow](BINDING.md): preserve identity/session/local model, explicitly
approve expiring remote account access, and have a configured administrator
accept the exact pairing request before attachment. It requires
`binding_protocol:1` from the service; an older service fails closed. The
Windows fresh-install bootstrap below remains compatible and is not silently
migrated or treated as approval for an existing personal node.

Managed channel only: choose a name while a verified package is
installed in the background, approve remote assistance, and connect outbound as
a guest. No model key, Git checkout, compiler or inbound customer port is needed.
The operator's agent reasons on the operator side and sends signed tool calls.

## Required service boundary

The public bootstrap must refuse a legacy/open registry. A managed rendezvous
has `WASM_AGENT_NETWORK_ADMINS` set to comma-separated **node IDs**, never names.
Its `/service` response advertises protocol 1 and the registered administrator
public keys. Registration defaults to guest; a claimed master role is ignored.
Only a signed, body-bound request from a configured administrator changes a
non-administrator's network role. Registration cannot overwrite a node ID with
another key; node IDs are derived from the public key.

Managed guests pin the administrator IDs **and keys** approved during onboarding.
Every incoming call verifies the signature, freshness, target node ID, active
local consent and that the pinned administrator is still a current service admin.
The relay transports only signed node API routes, not unauthenticated UI routes.
Requests/results are bound to sender and recipient, including across retries.
Guest chat/sync forwarding is disabled: assistance does not require a model on
the guest and must not replicate customer transcripts by default.

Access is explicitly **full Windows-user-account automation**, not a workspace
sandbox: approved file/process tools can reach what that account can reach.
The consent prompt must say this before enabling remote execution. Do not market
a deny list as protection against an authorized operator running arbitrary code.
The owner can revoke with `wa disconnect`; `wa access log` shows recent local
operator/capability/completion records (not a tamper-proof account of shell effects).
If the owner explicitly converts the guest with `/bind` (BIND or PERMANENT), the binding is
the consent record from then on: `wa disconnect` revokes it (`wa unbind`), `wa connect`
refuses, and `/bind status` reports it.
Revocation refuses queued/future calls and survives restart. It cannot undo already completed effects or reliably cancel every native
operation already executing. Initial consent expires after 24 hours by default (`-Hours` may be selected by the
owner); `wa connect` renews it with consent. No automatic login task is installed.
Renewal is a local owner action, not a model decision. Disconnecting assistance
does not remove an already promoted owner's local master role.

## What an authorized master controls

An approved master can operate the guest's files and run programs with the connected
Windows account's authority, subject to the guest's grants. The guest need not become a
master. This does not grant Windows administrator rights, access to unrelated machines,
or permission to extend or replace the owner's consent.

Use `wa update <node> --check` on the master to inspect a supported peer without
requesting installation. [Remote update](REMOTE-UPDATE.md) requires its own grant and
working update machinery. Registration and an active connection alone prove neither.
For an existing managed installation follow [Recovery](#recovery), not a fresh install.

## Promotion

`wa network role <node-id> master` is an administrator operation, independent of
any model. The registry grants the role first; a signed, target-bound call then
updates the enrolled node's local role. A failed second step is reported as a
partial change, not success. Demotion uses the same command with `guest`.

Promotion is a trust decision: a network master can discover peer registry
records, but does not gain execution/file access to every other customer. Each
managed recipient still checks its pinned operator grant. A node owner can edit their own computer;
they cannot obtain a network role merely by changing a local role string.

## Distribution and launch

The bootstrap downloads a versioned ZIP while asking for the name. It verifies
the declared SHA-256, checks archive entry paths, runs the fresh installer and
uses an isolated service data home. It never inherits operator credentials or
overwrites an existing installation. A per-user command shim makes `wa` usable
in the current PowerShell and future terminals. It starts only the new node,
checks its PID/port, registration and outbound relay attachment, and records how
to disconnect it.

A release descriptor identifies the exact package URL/hash and expected service
administrator IDs/keys. Names and URLs alone are not operator identity. HTTPS is
required except explicitly selected loopback test endpoints. Cancellation stops
the background installation job; no consent means no network connection. If an
installation completed before cancellation, report its location rather than
silently claiming nothing happened.

## Recovery

A managed install is not a Latest client. If either installer finds the managed program, data or
command directory, **do not install another default, delete the home, run setup or repeat enrollment**.

1. For an intact installation use the original command shim, not the package's bare executable.
   In PowerShell run `& "$env:LOCALAPPDATA\wasm-agent-service-cli\wa.cmd" doctor`, then use
   the same full path with `access` to check role, consent and attachment. These checks may contact
   the service. Use `disconnect` to revoke, or `connect` **only** to explicitly authorize again.
   Never reconnect just to check a version. An old shim may still have its original behavior.
2. Missing shim, key, enrollment, broken integrity or interrupted install? Stop. Record the paths,
   error and version if known. Recover the matching program and shim from a trusted backup with
   the operator. Preserve `%LOCALAPPDATA%\wasm-agent-service-data` intact, including `.wasm-agent`
   (key, enrollment, operator pins, sessions and role). Do not send secrets or hand-edit a grant.
3. Upgrade via the operator's external maintenance procedure, not `install.ps1` or a client ZIP.
   Arrange an idle window, back up program, shim and private state securely, verify the approved
   package and retain rollback. Keep the original home, identity, role and pins; check integrity,
   identity and consent again before resuming. There is no in-place managed updater in this bootstrap.
   For custom installations use the recorded paths instead of these defaults.

### Offline replacement of an intact default managed guest

Only for an approved **managed** ZIP containing `scripts/upgrade-managed.ps1`.
The owner runs this locally, as the installing user. No Bash, checkout, Sentinel or network
is needed for replacement. This does not install Bash, renew consent or reconnect WA.
An older ZIP with only `upgrade.sh` cannot perform this procedure. Do not use a Latest client ZIP.

1. Record the current identity and access status via the original launcher. Arrange downtime,
   close WA and stop its runtime and any supervisor by verified path/PID. If uncertain, sign out
   and back in without starting WA. Back up all three `wasm-agent-service*` directories securely.
   Do not proceed with a custom layout, missing key or shim, or other incomplete installation.
2. Obtain the approved ZIP and its exact SHA-256 independently from the operator. From a fresh
   PowerShell outside the installation, set `$zip` to the absolute ZIP path and `$expected` to the
   approved 64 hex digits. Check the digest **before executing anything from the archive**:

   ```powershell
   if ($expected -notmatch '^[0-9a-fA-F]{64}$' -or (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $expected) { throw 'Unapproved ZIP' }
   $tools = Join-Path $env:TEMP ('wa-maintenance-' + [guid]::NewGuid())
   Expand-Archive -LiteralPath $zip -DestinationPath $tools
   & (Join-Path $tools 'scripts/upgrade-managed.ps1') -ArchivePath $zip -ExpectedSha256 $expected
   ```

3. Check the displayed destination, version and source revision before typing `UPGRADE`.
   Only the program folder moves; the previous one stays at `%LOCALAPPDATA%\wasm-agent-service.previous`.
   Another upgrade refuses until that backup has been archived elsewhere. A successful check proves
   file integrity, not runtime health. Before resuming, use the **original shim** to compare `node`,
   `doctor` and `access` with the recorded identity, role and consent. Never reconnect as a test.
   The upgrade also runs `wa setup fonts`: the bundled faces are copied to the user font directory,
   registered under `HKCU\\Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts`, and Windows Terminal's
   default face is set to JetBrains Mono (the classic console has no fallback face; run `wt` for the icons).
4. If interrupted, keep WA stopped. On a failed swap the tool attempts to restore the original.
   If `.previous` remains and rollback is needed, first verify it against the backup, move any new
   program directory aside, then rename `.previous` back to `wasm-agent-service`. Do not replace
   the home or shim. If the new runtime has already used the database, consult the operator about
   data compatibility before rollback. Never restore an older grant to regain access.

## Operator preparation (not performed by the bootstrap)

1. Build and verify a versioned Windows package. Publish that exact ZIP to a public
   HTTPS release URL only after release approval.
2. Upgrade the rendezvous and exposed operator runtimes through the external
   deployment gate; configure `WASM_AGENT_NETWORK_ADMINS=<operator-node-id>,...`.
   Test the managed boundary before admitting customers. This setting is required
   at every service launch; missing configuration makes `/service` unavailable for
   enrollment. Legacy open mode is not safe for a customer environment.
3. Populate `releases/windows-service.json` with `schema: 1`, `available: true`,
   `version`, `package_url`, the exact lowercase `sha256`, `service`, and an
   `operators` array of approved `{node_id, public_key}` pairs. Do not infer trust
   from a display name or automatically trust every discovered master.
4. Use a reviewed copy of `scripts/bootstrap-windows.ps1` only after service verification.
   If fetched as `https://rendezvous.colmeio.com/releases/install.ps1`, save it locally first,
   compare `Get-FileHash -Algorithm SHA256` with the independently reviewed release pin, then run
   `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1` only on a match.
   This checkout's CRLF script SHA-256 is `6f80cd2f25a86a133f8ac2d6e65f8e1905e0faf1ce3615f80828210dce392786`;
   the package publisher updates the descriptor and ZIP, **not** that hosted script.
   Never run a remote script body directly. Public enrollment and renewal require local `CONNECT`.
   For isolated fixtures `-ManifestPath` can name a local descriptor with a `file:` archive;
   unattended `-AcceptAccess` is limited to HTTP IPv4 loopback test service URLs (initial setup also
   requires `-ManifestPath` and `-NoRegisterCommand`).

## Deployment gate

Implementation/tests do not authorize publishing a package or upgrading the live
registry. Upgrade the operator/registry through its external lifecycle procedure,
configure the admin IDs, and verify `/service` before advertising the one-liner.
Old unrestricted operator nodes must not remain exposed to newly enrolled peers.
Public GitHub release assets require publishing credentials; missing assets must
produce an explicit failure, never SSH fallback or an unverified download.

Verification uses an isolated registry, administrator and at least two guest homes:
registration and naming without a model; signed file effect; unrelated caller and
wrong target refused; role self-escalation refused; admin promotion/demotion;
relay result ownership; revocation and restart; no customer-to-customer access.
Do not probe these attacks against the live service.

# Installing a node: one command, then the same command to update

`wa-omni-installer` owns the platform adapters, offline installers and managed install helpers in
`factory/module-map.json`. The public paths stay stable because existing bundles, launchers and
release verification depend on them. Rerun the same command to update. No implicit enrollment.
The Android channel is independent of GitHub Latest; its installer never falls back to a local build.

**wa-omni-installer** uses public GitHub releases. Linux and Android arm64 (Termux), or Git Bash on Windows x64:

```sh
curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/i|sh
```

Windows x64 PowerShell (local guest, no enrollment):

```powershell
irm https://raw.githubusercontent.com/Magaav/wasm-agent/main/w|iex
```

Both short commands trust the bootstrap on GitHub `main`. For Windows with an independently
pinned bootstrap see the [long command](#windows-x64-github-latest-client).
The explicit Unix URL (also used by installed updaters) is:

```sh
curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh | sh
```

```sh
sh -s -- --check                                        # verify the published bundle; change nothing
sh -s -- --join https://rendezvous.colmeio.com           # announce this node to a fleet registry
sh -s -- --prefix ~/bin --port 8799 --no-service         # passed through to the installer core
```

No compiler, no `git`, no checkout of this repository. `scripts/install.sh` is the front door: it names the
platform, the channel that platform has, the commit the release was built from, and delegates to the
reviewed installer core (`scripts/linux/bootstrap.sh`, or `scripts/termux/bootstrap.sh` on a phone) with the
options translated. The core owns the verifying install - size, `sha256(bundle.manifest)` against the
index, every member against `files.sha256`, the ELF machine, one run of the candidate - and nothing is
written before all of it passes.

**Measured on `wa-desktop` (x86_64 WSL Ubuntu 24.04, glibc 2.39, warm network), 12/11, from an empty
`HOME`:**

| what | wall time | what it did |
| --- | --- | --- |
| fresh install, no service | **6.95 s** | index read, core fetch, 11.9 MB bundle + Node v24.22.1 (SHASUMS256-verified), verify chain, install `wa` + `wa-sentinel` + `ui/` + MCP runtime, `installed.txt`, `wa --version` answers |
| `--check` on an installed node | **0.40 s** | index + core + bundle verified, `install … : current`, nothing written |
| re-run (idempotent) | **0.40 s** | same bundle: `current`, no file replaced, no second Node download |
| before this change (by hand) | ~40 min, ~5 steps | apt toolchain, rustup, clone, provision code-mode assets, prepare, cold release build |

The number that matters for onboarding is the first row: **one command, seven seconds, no toolchain** - and
`wa` works when it returns.

## What the best installers actually do (read 12/11, not remembered)

| project | one command | channel | verification | install dir | self-update |
| --- | --- | --- | --- | --- | --- |
| Claude Code | `curl -fsSL https://claude.ai/install.sh \| bash` ([install.sh](https://claude.ai/install.sh)) | `downloads.claude.ai/claude-code-releases/latest` names a version, then `/<version>/manifest.json` names the per-platform artifact | per-platform `checksum` (64-hex SHA-256) read from `manifest.json`; refuses nothing but refuses to run under `sudo` (`CLAUDE_INSTALL_ALLOW_SUDO=1` is the explicit opt-in) | under `$HOME` (`~/.local/bin`, downloads in `~/.claude/downloads`); the downloaded binary then runs its own `claude install` to place the launcher and shell integration | the CLI updates itself from the same release service |
| opencode | `curl -fsSL https://opencode.ai/install \| bash` ([install](https://opencode.ai/install), 484 lines) | `github.com/anomalyco/opencode/releases/download/v<version>/<os>-<arch>`; the version comes from the npm registry or the GitHub releases list | probe of the asset URL (`curl -sIL`, status) before download; no checksum file in the script | `$HOME/.opencode/bin` (`INSTALL_DIR`), `mv` from a temp dir, `chmod 755` | `opencode upgrade` (and `--major`) |
| OpenAI Codex CLI | GitHub release assets per triple plus `npm i -g @openai/codex` ([releases API](https://api.github.com/repos/openai/codex/releases/latest): `codex-<triple>.tar.gz`, `.zst`, `.exe`, `.dmg`) | a versioned GitHub release, one asset per target triple | **sigstore bundles** ship beside the Linux musl assets (`codex-x86_64-unknown-linux-musl.sigstore`) | npm prefix, or the unpacked asset | `codex update` / npm |
| rustup | `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \| sh` ([sh.rustup.rs](https://sh.rustup.rs), 930 lines) | `$RUSTUP_UPDATE_ROOT/archive/<version>/<arch>/rustup-init`, pinned by a `RUSTUP_VERSION` in the script | HTTPS only (no checksum in the script); the toolchain it installs is then hash-pinned by rustup itself | `~/.cargo/bin`, `--no-modify-path`, `--default-host`; PATH is prepended in `~/.profile`/`env` files | `rustup self update` / `rustup update` |
| bun | `curl -fsSL https://bun.sh/install \| bash` ([install](https://bun.sh/install), 326 lines) | `github.com/oven-sh/bun/releases/latest/download/bun-<target>.zip` (or a named tag) | none in the script | `$BUN_INSTALL` (default `~/.bun/bin`), `mv` out of the unpacked dir; PATH written into `.bashrc`/`.zshrc`/fish config | `bun upgrade` |
| deno | `curl -fsSL https://deno.land/install.sh \| sh` ([install.sh](https://deno.land/install.sh), 116 lines) | `dl.deno.land/release-latest.txt` names the version, then `dl.deno.land/releases/download/v<version>/deno-<target>.zip` | none in the script | `$DENO_INSTALL` (default `~/.deno/bin`) | `deno upgrade` |
| uv | `curl -LsSf https://astral.sh/uv/install.sh \| sh` ([install.sh](https://astral.sh/uv/install.sh), 2191 lines) | `INSTALLER_DOWNLOAD_URL` / the GitHub release for the resolved version | archive-internal digests; `UV_NO_MODIFY_PATH` | `$XDG_BIN_HOME`-ish (`~/.local/bin`) **and an install receipt** (`RECEIPT_HOME/<app>-receipt.json`, "$RECEIPT_HOME/$APP_NAME-receipt.json") | `uv self update`, which reads that receipt |
| Homebrew | `install.sh` (tap/bottle model) | a git tap: formulae pin a URL and a `sha256` per bottle | `sha256` per bottle in the formula; optional signatures for casks | `/opt/homebrew` or `/home/linuxbrew`, no sudo, `brew` manages its own prefix | `brew update && brew upgrade` |

The eight things they agree on - this is the "best path" the mission asked to extract:

1. **One line, HTTPS, no `sudo`.** Every one of them. Claude Code refuses `sudo` outright, because an
   install into `root`'s home behind a user's shell is how a machine ends up with two installs and no
   owner. Nothing here needs root; the one privileged step (a systemd unit) is the operator's.
2. **Platform/arch detection first, and a named refusal otherwise.** `uname -s`/`uname -m` maps to a
   target triple; the script says what it detected before it downloads anything.
3. **A prebuilt artifact per target, never a build on the target.** A compiler on the target is a
   support burden (toolchain versions, hours of CPU) that the publisher can pay once.
4. **A small index or manifest in front of the artifacts.** `latest` + `manifest.json` (Claude),
   `release-latest.txt` (deno), the releases list (opencode, bun), a tap's formula (Homebrew). It answers
   "what is current for *this* machine" in one small request, and it is where the pin lives.
5. **Verify the bytes before placing them.** Claude Code checks a per-platform SHA-256 from its manifest;
   Codex ships sigstore bundles; Homebrew checks the bottle's `sha256`. The projects without a checksum
   (rustup, bun, deno) are the exception, and they are older than the norm.
6. **An install directory in the user's home, and a PATH line they own.** `~/.local/bin`, `~/.bun/bin`,
   `~/.cargo/bin`, `$HOME/.opencode/bin` - and one guarded block in the shell startup file, added once.
7. **Idempotent re-run.** Paste the line again: same version means nothing is replaced (uv writes a
   receipt, rustup compares, opencode compares the version, bun/deno re-unpack the same artifact).
8. **Self-update through the same channel.** `bun upgrade`, `deno upgrade`, `uv self update`,
   `opencode upgrade`, `rustup self update`, the Claude CLI's own updater, `brew upgrade`. Not one of them
   asks the operator to re-run the installer to stay current.

Two things they do that this project cannot copy as-is, and the reason:

- **"latest" is enough for them.** An agent CLI is a leaf: it talks to an API. A wasm-agent node is a
  *peer* - it holds state, serves a UI, is driven by other nodes - so "install the newest thing" would
  silently move a fleet member across schema migrations. The channel here is a **release tag** and
  `installed.txt` records it (`release=`, `source_commit=`, `manifest_sha256=`), so "which build is this
  node" is answerable months later, and `/update` compares commits, not a moving `latest`.

  **AND A NODE CAN RUN TWO COMMITS AT ONCE** (measured 24/11, after a scripts-only landing): a deploy that
  changes only `scripts/` or `lua/` installs the new LUA TREE and keeps the older binary - the fast path,
  `lua_fast_path=1`. `installed.txt` then says `commit=fe108a8c` (the tree) while the bytes were built from
  `9a0c589a`, and `wa --version` said only the second, so the one command an operator is told to check named
  a commit that does not hold what the node runs. The label now names both when they differ:

      wasm-agent v0.1.2 · v9a0c589a · tree fe108a8c

  and `/health`'s `build` field is the same string, from the same composer
  (`rust/wa-host/src/build_info.rs`, `install_label`). A record that names the binary's own commit adds no
  `tree` half, so an ordinary install's line does not change.
- **Replacing the running binary in place.** Every CLI above ships one executable and replaces it in
  place, because nothing else is inside it. A node runs *two* long-lived processes (`wa-sentinel`
  supervising `wa serve`), so the swap has to come from outside them, and has to be reversible.

## The torus: the updater is a neighbour of the binary, never the binary itself

The idea the mission called "on the torus": a process may not replace its own image. Three consequences,
all implemented:

1. **Update is a different process, beside the binary.** On a Linux node, `wa update` (and `/update`)
   does not write `wa`; it starts the installer as a transient `systemd --user` unit
   (`lua/core/update.lua`, `run_release_updater`), which stops the sentinel service, stages the verified
   release, swaps the files and starts the service again. A node is never the thing that overwrites it.
2. **The updater travels with the release.** A bundle carries `scripts/install.sh` and
   `scripts/linux/bootstrap.sh` as ordinary members, pinned by `files.sha256` and by the index entry that
   names the bundle. The installer installs them beside `wa`, so `<prefix>/scripts/install.sh --update` is
   both the front door and the update path - **one command**, and the bytes that update a node are the
   bytes its release was verified with. An install from before this change keeps the update path it had
   (a bootstrap clone); nothing is invented for it, and the front door says `updater=absent` instead of
   fetching a file called `install.sh` from an older ref - before 11/11 that name held an SSH client
   wrapper.
3. **Slots, and a named rollback.** Every install keeps the pair it replaced in `<prefix>/.prev/` (both
   binaries and `installed.txt`), and `--rollback` puts them back with renames, offline, no index read. It
   restores the binary pair and the record - not `ui/`, and it says so: a half-restored tree is a worse
   answer than a narrow, honest one. (The phone channel has the full A/B slot switch: `scripts/termux/
   release-lib.sh`, `rl_recover`, `wa update --rollback`.)

## The channels, per platform, and what each one honestly is

| platform | one command | channel | state |
| --- | --- | --- | --- |
| Linux, glibc or musl, x86_64/aarch64 | `curl … install.sh \| sh` | `releases/index-linux.json` → bundle (`wa-linux-<arch>[-musl]-<sha12>.tar.gz`) | **works, measured (6.95 s)**; static musl bundle runs on any libc |
| Android / Termux, aarch64 | same line, detected from `PREFIX`/`uname -o` | `scripts/termux/bootstrap.sh`, bundles from `releases/index.json` | works (the phone installer is the mature one; `docs/WHATSAPP-ARM64.md`) |
| Windows x86_64 | [Native PowerShell or CMD](#windows-x64-github-latest-client) | GitHub Latest client; managed service separate | Windows uses `install-windows.ps1`, not the Unix front door or the legacy SSH `scripts/install.ps1`. |
| macOS (arm64/x86_64) | **no node bundle is published** | - | refuses by name; a Mac builds with `scripts/deploy.sh`, and the front door then installs published bundles from that checkout (`--repo`) |

The refusal is a feature: the failure mode it replaces is a download that 404s halfway, or - worse - an
installer that download an asset for the wrong libc. The front door asks the channel question before any
download, and answers it in the operator's words.

### Optional macOS iTerm2 profile

With a profile-enabled **macOS source build** and iTerm2, run `wa setup terminal --preview`
from the installed `wa` to inspect the command, paths and colors. `wa setup terminal` installs
WA Mono in `~/Library/Fonts`, the license and receipt under `~/Library/Application Support/wasm-agent`,
and a single **WA** entry in `~/Library/Application Support/iTerm2/DynamicProfiles`. Reopen iTerm2
and select **Profiles → WA**. This does not install iTerm2, edit existing profiles, switch the default,
or change Terminal.app. Use bare `wa` in your usual shell for custom node homes and vaults.

`wa doctor terminal` checks the files, not which face is drawing the active window. To remove the
profile, run `wa setup terminal --undo`. Edited files are protected: save your changes separately
and restore the installed bytes first. Undo and reapply after moving the executable or changing the
bundled profile. These commands do not create a published Apple bundle.

## One vault per node

The installer runs `wa vault ensure` on installation and update, including reruns. On older
releases advertising only `status` and `init`, it checks presence, not verified unlock. A
failed native check never selects this fallback. No existing root is replaced, no secrets are
copied between nodes and no guest permissions change. The installer uses the node's own
`.wasm-agent/vault`; `--check`, rollback and files-only installs do not initialize it.

A fleet update restarts the installed node. **That node** runs the same check on startup,
not the updater or a temporary candidate. Its node-wide `/health` response includes a
`vault` boot snapshot. A working recovery channel (`ok: true`) does not imply a usable
vault. Read `vault.state` and `vault.automatic`, or run `wa vault ensure --check --json`
locally for a fresh result. See [vault readiness](VAULT.md#vault-readiness).

- **Linux or Termux:** install in a private terminal. Save the one-time recovery code offline.
  On Termux, use a strong, unique passphrase when prompted. If the terminal is redirected,
  setup cannot print a recovery code: provision a durable method such as a working TPM2
  or an operator-supplied `WASM_AGENT_VAULT_PASSPHRASE` through a secure environment, not a
  command-line argument, shell history or a shared env file. Otherwise setup refuses.
- **Windows:** the installer uses user-scoped DPAPI in the guest
  home or standalone user's profile, before opening a guest. Run the standalone installer
  without home or vault overrides. A guest does not import the caller's vault.
- **If setup stops:** client files may already be installed. Inspect `wa vault status` as
  that node's owner. For a missing root run `wa vault init` privately, save the code offline
  and rerun the installer. For a keyring-only root that still opens, use `wa vault slot add
  recovery` **before rebooting**, save the code offline and check status again. Never reset a
  locked or damaged vault to satisfy the installer. See [key slots](VAULT.md#key-slots-the-root-key-survives-a-reboot).

## The glibc floor: what a release binary may need, and what a host must have

A glibc-linked `wa` needs the symbol versions it was linked against, and a host whose glibc is older
refuses it at exec time in one line - `GLIBC_2.39 not found`. That is a node that cannot start, and because
the node *is* the channel you would fix it through, there is no way back in.

**Measured 18/11**: mail (Ubuntu aarch64, glibc **2.35**) was down for two days. The binary installed the
day before needed **GLIBC_2.39** - it had been built on a host whose glibc is 2.39 and linked against it -
and the sentinel retried `GLIBC_2.39 not found` 424 times. The binary it replaced needed GLIBC_2.30.

**The floor is 2.31**, and it is a property of the build, not a hope. `scripts/publish-node-binaries.sh`
builds both Linux targets with `cargo zigbuild --target <triple>.2.31` (zig links against no symbol newer
than glibc 2.31), and then **reads the floor back out of each artifact's own bytes**: the newest
`GLIBC_2.x` symbol in a payload must not be above the floor its manifest claims, or the release is refused
before anything is printed for upload (`glibc_floor_exceeded`). `--glibc <major>.<minor>` moves the floor;
the read-back is what keeps the pin honest. docs/COMPONENTS.md has the build numbers.

**The measured fleet** - `ldd --version` on each host, and the newest `GLIBC_` symbol in the `wa` that host
actually runs (read 18/11, one command each, no build):

| host | arch / OS | glibc (`ldd --version`) | installed `wa` needs | runs a 2.31-floor binary |
| --- | --- | --- | --- | --- |
| avell (this node) | x86_64, Arch | 2.44 | GLIBC_2.30 | yes |
| openclaw | aarch64, Ubuntu 24.04 | 2.39 | GLIBC_2.30 | yes |
| mail | aarch64, Ubuntu 22.04 | 2.35 | GLIBC_2.30 | yes |
| nextcloud | - | not measured (node offline 18/11) | - | unknown; its git is of the 2.25 era, i.e. **below the floor** |

So the floor covers every host that could be measured, with margin, and 2.30 is what the fleet is actually
running today. A host older than 2.31 - the nextcloud box, on the one reading available for it - cannot run
a 2.31-floor binary, and the point of the two checks below is that it is **told so in a sentence** and keeps
the binary it has, instead of dying on a restart for a reason nobody can read.

### Both ends refuse, by name, before anything is replaced

The install side asks the question of the bytes in front of it and of the host it is on
(`scripts/lib/glibc-floor.sh`, one measurement shared with the publisher):

| step | when it refuses | what is left behind |
| --- | --- | --- |
| `scripts/fleet-install.sh` | after the download and its sha/signature, **before** the exec test, the backup and the swap (the script carries the four functions itself, so a copy fetched on its own still makes the check) | the installed binary, byte for byte, and no `.prev` |
| `scripts/upgrade.sh` | after the signature gate, **before** the scratch proof, the `.pre-upgrade` backup and the swap | the running node and its binary |
| `scripts/deploy.sh` | **before it executes the candidate at all** (`--capability-digest`, `--lua-tree`, the graph proof all run it) and so before the prove phase, for the node *and* its supervisor (a sentinel that cannot start cannot roll a node back either) | the running node, its binary and its record |

The sentence names both versions and where the host's came from:

```
glibc_floor_exceeded: wa needs GLIBC_2.39 and this host has glibc 2.35 (ldd --version), so it was refused
before anything was replaced and the installed binary was left alone. The artifact was linked against a
newer libc than this node runs: publish it with a floor this fleet can run (cargo zigbuild --target
<triple>.<floor>), or install a static musl build
```

A host whose libc is **not glibc** (musl, and every non-Linux host a deploy runs on) has no version to
compare with, so the check stands aside rather than guessing - `ldd --version` answering "musl libc" is
"unknown", not "satisfied" - and the exec/health proof downstream is what answers there.

A host with no **version-sorting `sort`** (`-V` is GNU coreutils; a busybox `sort` on a glibc host rejects
it, and a `sort` that ignores the flag answers byte order, which puts 2.9 above 2.10) is "unknown" for the
same reason, and stands aside the same way: the comparison prints `glibc_floor_unknown:` and the bytes go
through to the exec/health proof. It never did refuse the *right* binaries - it refused **every** binary on
such a host, a tool that could not read itself turned into a fleet-wide refusal.

A host below the floor is not left without options: publish the same commit with a lower floor
(`--glibc 2.27`), or install the static musl bundle from `releases/index-linux.json` (the `-musl` rows),
which needs no glibc at all.

`bash scripts/test-glibc-floor.sh` pins all of it (109 checks, no network, no node, no cargo; 113 with the
built artifacts, see below): the measurement reads `GLIBC_2.2.5` as *older* than `GLIBC_2.31`; a fixture
artifact that needs 2.39 is refused by all three installers with both versions in the output and the
installed binary unchanged; the same artifact at 2.31 gets *past* that step (so the guard is not a blanket
refusal); a host without a version-sorting `sort` is "unknown" and allowed, not refused; the copy of
`fleet-install.sh` fetched on its own makes the check, and the two copies of the four functions are diffed
byte for byte, with each file carrying exactly one of them; and that script sources nothing from the
directory it happens to be run in - a planted `./lib/glibc-floor.sh` in the cwd is proved unread under
`bash -s` (the `curl | bash` shape) and under a bare relative path, a lib lookup that used to
resolve to `./lib` precisely because `$0` is `bash` there; the guard in `deploy.sh` is checked to be **before the candidate is first executed** as well
as before the proof, the backup and the swap (the block is read out of `deploy.sh` by its markers and run
against fixtures); and the byte scan is compared with `readelf -V`'s `.gnu.version_r` on real linked binaries
- and on the built artifacts when `WA_GLIBC_ARTIFACT_DIR` names them - which is what would catch a
`GLIBC_x.y` string in a payload that is not a version need at all.

## What this replaced, and what went away with it

Before 12/11 `scripts/install.sh` installed a **client**: an `ssh -t <host> wasm-agent "$@"` wrapper named
`wa`, aimed at a laptop that talks to somebody else's node, plus a copy of the MCP runtime, a pinned Node,
`mail-mcp` and the self-update skill in `~/.local/bin`. It never installed a node, and the measured cost of
actually bringing one up by hand was ~40 minutes - which is what an operator following the front door
experienced.

That client behaviour is **gone from this file**, on purpose, and nothing else in the tree depended on it
(no test, script or doc pinned the wrapper). A laptop that used it wants one of two things instead:

- a node of its own: the one command above;
- a client for a node elsewhere: `ssh <host> wa …` directly, or a published release's `wa` with
  `WA_REMOTE`-style configuration - the wrapper only ever saved typing.

## Windows x64: GitHub Latest client

**New Windows x64 guest, without remote access.** To pin the installer before execution,
paste the whole line into an interactive CMD or PowerShell window (Windows PowerShell 5.1, .NET Framework 4.6.1 or later, no admin).
It checks the installer **before** running it. Only the exact reviewed installer and its published
v0.1.38 predecessor are accepted during rollout. **The predecessor does not set up the vault**:
run `wa vault status`, then `wa vault init` privately if missing. Other bytes fail closed; get the
matching instructions from a trusted release, not a replacement hash from the download.

```text
powershell.exe -NoProfile -Command "Set-Variable ErrorActionPreference Stop; [Net.ServicePointManager]::SecurityProtocol=3072; Set-Variable waBytes ((New-Object Net.WebClient).DownloadData('https://github.com/Magaav/wasm-agent/releases/latest/download/install-windows.ps1')); if ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([byte[]](Get-Variable waBytes -ValueOnly))).Replace('-','') -notin 'b19d3eda99ed67cfa0191aa50fc78056e5b8423e0170bf97be6495409dae49c5','db0d9336b87ab719209510e38b196fa835c0d2978977a7af436e0d2d36d1a9a9') { throw 'Installer hash mismatch; check the release instructions' }; & ([scriptblock]::Create([Text.Encoding]::UTF8.GetString([byte[]](Get-Variable waBytes -ValueOnly)))) -Guest"
```

Enter a name (blank cancels). This selects **local guest**, not personal/master or managed enrollment.
The installer checks the client ZIP, provisions native Bash and search, creates an isolated guest
under `%LOCALAPPDATA%\WA-Client\guest`, checks `wa node` and opens `wa` in this terminal.
No model, login task, service, operator grant, terminal setting change or registry signup is required.
Local tools have your Windows account's authority. A guest role is not a sandbox or a model subscription.

- In a new terminal, `wa` reopens the CLI; `wa setup` shows the identity and pairing instructions,
  not a role selector. `wa --version`, `wa node` and `wa setup fonts --dry-run` use the native CLI.
  If PATH hasn't refreshed, run `"%LOCALAPPDATA%\WA-Client\bin\cli\wa.cmd"` in CMD or
  `& "$env:LOCALAPPDATA\WA-Client\bin\cli\wa.cmd"` in PowerShell. Use this shim, not `wa.exe`
  directly: it selects the guest and clears inherited WA settings and common provider keys.
- **Optional: Windows Terminal** (with a profile-enabled build). Run `wa setup terminal --preview`
  to see the exact launcher, fragment and per-user font paths. `wa setup terminal` adds a **WA**
  profile and the WA Mono face for this user only. Reopen Windows Terminal and choose **WA**; if the
  face is unavailable, sign out and back in. The profile starts the same guest or managed shim, or
  the standalone client. Nothing edits `settings.json`, changes the default profile or starts WT
  automatically. The standard `wa` command still works in your existing console.
  `wa doctor terminal` checks the files and registration, not the active renderer or glyphs.
  `wa setup terminal --undo` removes only the unchanged WA installation. If you edited a file, save
  that edit separately and restore the installed bytes first. Undo before switching install modes;
  for an out-of-date profile, undo and reapply. Use `wa setup fonts` separately only if you want to
  configure other terminals.
- **Optional and separate:** in `wa`, use `/bind https://your-fabric` only if you want assistance.
  Check operator keys, authority and expiry before typing `BIND`. The administrator must separately
  accept the pairing. `wa bind status` inspects it; `wa unbind` revokes it. See [Binding](BINDING.md).
- Close this client's WA programs before rerunning the same line. It preserves the guest home and
  does not open a second terminal, renew access or re-pair. Updates and repairs keep a backup of the
  previous client. If every file already matches the verified copy, the installer skips the swap and
  backup but still checks user PATH.
- Both modes keep at most one installer cache file per large download in `%LOCALAPPDATA%\WA-Client`:
  `.wa-cache-verifier.nupkg` and `.wa-cache-wa-windows-x64.zip`. Removing these two files while the
  installer is closed just means downloading them again. Reruns still fetch release metadata, the
  signature and checksum. Cached bytes must match the pinned verifier or signed client digest;
  the cache does not enable offline installation.
- **Standalone client:** omit the final `-Guest` inside the quotes. This installs/updates the normal
  `%LOCALAPPDATA%\WA-Client\bin\wa.exe` on user PATH without provisioning an identity or launching WA.
  Keep using the original mode. The installer refuses conflicting `wa` commands, managed install
  remnants and mode switches. A fresh guest also refuses a pre-existing profile `.wasm-agent`,
  `WASM_AGENT_HOME` or `WASM_AGENT_NODE_KEY`. Never delete data to bypass a refusal.
  For managed installations use [Recovery](ONBOARDING.md#recovery), not this line.

The same ZIP supplies `wa.exe`, `wa-term.exe`, the supervisor, window, UI and Bash helper. The
installer checks `wa-windows-x64.zip.sha256` before extraction and checks expected paths and required
files before loading the helper. It verifies both the pinned ripgrep archive and `rg.exe` (or reuses a
verified copy). With no usable native Bash, it installs a pinned Git for Windows MinGit x64 archive
under `%LOCALAPPDATA%\wa-tools` and checks the shell before use. No WSL or system PATH change;
`where.exe bash.exe` can still be empty. ARM64 and 32-bit Windows are unsupported.

**Trust boundary:** get the command from trusted instructions. It pins the exact CRLF bytes of
`install-windows.ps1` before execution. In both modes the script uses the pinned
[BouncyCastle.Cryptography 2.7.0](https://www.nuget.org/packages/BouncyCastle.Cryptography/2.7.0)
package (8,730,569 bytes, MIT) from NuGet, checks its SHA-256 before opening it, and checks the
.NET Framework assembly before loading it in memory. No NuGet installation or `wa` is needed.
It verifies the Ed25519 signature in `SHA256SUMS.sig` over the SHA-256 digest of `SHA256SUMS`
with the reviewed public key from `config/release-keys.txt` embedded in the installer. The running
installer, ZIP and checksum must each match exactly one signed entry before client extraction.
Missing signatures, unavailable verifier, mixed cuts and older unsigned Windows assets stop installation.
After the initial script pin, the installer resolves one published tag and commit through the GitHub
API. It checks the signed manifest against the whole asset list and the signed ZIP comment against
that tag and commit. If the release changed, retry with current trusted instructions. A signed install
records its version and manifest digest in `bin\.wa-client` with the files being swapped. Older versions
or different manifests for that same version are refused. Fresh or legacy installs have no prior
version floor and still rely on GitHub to select Latest. For key rotation,
review the embedded key and refresh the command pin, as for any change to the script. Never take
a replacement key or pin from the failed download. `-Guest` uses local role/name files and the
existing binding flow, not a second download of the separately published managed package.

### How the factory publishes GitHub Latest

`wa factory release` builds the same-commit Windows x64 candidate through the Windows
publisher's build-only mode. It stages the standalone client automatically, uploads it
with the Linux bundles and signed checksums to one GitHub prerelease, then verifies the
release commit and asset digests before promoting an eligible version to Latest.
The separate managed Windows step reuses the cached build and still publishes to the
rendezvous channel. No manual ZIP staging or Windows-only tag is needed.

`wa factory next` checks GitHub Latest for the Windows assets, signed checksum files and
installer digest. An older installer can have the right name but fail the paste command's pin.
The factory compares the advertised SHA-256 with the exact CRLF script at the target commit.
A measured gap calls for a public client cut, not a Lua-only update. An unavailable or malformed
API response is not evidence that a cut is due. This inventory check does not attest to downloaded
bytes: signature verification, release health and the normal publication gates still apply.

## The trust chain, end to end

```
releases/index-linux.json          # reviewed and committed; the trust root
  └─ entry: tag, commit(40-hex), target, size, manifest_sha256, installer_sha256
       ├─ bundle.tar.gz            # size + sha256 verified; the index names it
       │    ├─ bundle.manifest     # sha256(bundle.manifest) == entry.manifest_sha256
       │    │    ├─ source_commit  # == entry.commit
       │    │    ├─ target_triple  # == the target this machine asked for
       │    │    └─ files_sha256   # == sha256(bundle's files.sha256)
       │    ├─ files.sha256        # every member, including scripts/install.sh and scripts/linux/bootstrap.sh
       │    └─ wa, wa-sentinel     # ELF machine of the target, and `wa --version` is run before install
       └─ installer_sha256         # sha256 of scripts/linux/bootstrap.sh at that commit; the front door
                                   # refuses a core that is not these bytes (installer_hash_mismatch)
```

`SHA256SUMS` is published beside the assets as well - one line per asset, `sha256sum -c`-able, merged
across targets so publishing x86_64 after aarch64 keeps both rows (`scripts/release-linux.sh`,
`scripts/publish-node-binaries.sh`). It is the flat, conventional view of the same bytes, and it is
**signed** (`SHA256SUMS.sig`), see below. The index chain above is still what the installer reads first;
the signature is what makes a checksum worth checking at all, because a checksum from the same release as
the bytes proves only that the release agrees with itself.

## Signed releases

On the signed node bundle channels (not the Windows client above), `SHA256SUMS` is signed by an ed25519
key that **never leaves wa-vault** (`release-signing`). A node verifies that signature against a public
key it already holds, so swapping a binary and its checksum together stops working: the attacker would
need the key, and the key is behind an admin listener the agents cannot reach.

```
release-signing (wa-vault, admin listener only)  --signs-->  SHA256SUMS.sig
                                                                 │ verified by
config/release-keys.txt  (embedded in the wa binary)  ───────────┤ scripts/lib/release-signing.sh
<home>/.wasm-agent/release-keys.txt  (the node's copy) ──────────┤ rust/wa-host/src/release.rs  (`wa release verify`)
                                                                 └ the deploy, `wa update`, the binary-only updater
```

**Create the key** (operator, once, on the vault's admin page - never from a node):

1. open the vault's admin origin, enter the admin token;
2. *Release signing key* -> **Generate the key**. The vault makes the seed inside its own process, shows
   the **public** key and its key id (`release-signing-<16 hex>`), and offers the backup below;
3. take the ONE backup: either **write it to a file** on the vault's volume (`/data/backups/...`, mode
   0600, an existing file is never overwritten) and copy that to offline media, or **show it once** and
   write it down. After that call the seed is not readable by any route again - not by the admin API, not
   by a page reload, not with the admin token. If it is lost, rotate;
4. put the public key in `config/release-keys.txt` (`key release-signing-<id> <64 hex>`) and commit it.
   That is the anchor: the value is compiled into the `wa` binary, and a node also reads its own
   `<home>/.wasm-agent/release-keys.txt` so it can trust a rotation before it rebuilds.

**Publish** - the publisher needs the admin token where the vault's operator tooling already reads it
(`WA_VAULT_ADMIN_TOKEN`, or `WA_VAULT_ADMIN_TOKEN_FILE`, never on a command line): the release is signed
between building the sums and printing the `gh` line, and **a release that could not be signed is not
published** (`release_not_signed`, exit 6). Every signature is one line in the vault's log, with the key id
and the manifest's sha256 - never key material.

**Rotate** - a new key is trusted only when a release announces it:

1. generate the new key on the page (rotation replaces the seed; the new key gets its own single backup);
2. publish a release that carries `TRUSTED-KEYS` (the `wa-trusted-keys v1` list) and `TRUSTED-KEYS.sig`,
   signed by a key that is trusted **now**, and sign that release's `SHA256SUMS` with either key;
3. nodes accept the announced list for that release and can then be rebuilt/configured with it. A
   `TRUSTED-KEYS` signed by an unknown key is refused (`release_signature_invalid`, exit 5).

**How a node verifies it** - three backends, tried in this order, because a node must be able to check a
release with what its OS already has and a deploy started by the sentinel runs with a *service's* `PATH`
(no `~/bin`, so a `python3` the operator installed there used to be invisible - `release_unverified` on a
good release):

1. the **installed `wa` binary's** own verifier - `wa release verify <dir|SHA256SUMS> [SHA256SUMS.sig]`,
   dispatched before the interpreter, so it answers on a node whose tree is broken;
2. **OpenSSL 3** and newer (`openssl pkeyutl -verify -rawin` over the ed25519 SPKI) - what a binary-only
   node such as Debian 12 or Ubuntu 20.04 already has, no python and no extra package;
3. **`python3`**, from `PATH` or from `~/bin`, `/usr/bin`, `/usr/local/bin` - the reference implementation
   (`scripts/lib/release_verify.py`), for the callers that run before a `wa` binary exists.

With none of the three a node installs nothing and says what it tried
(`release_unverified: no verifier on this node can check ... (tried: ...)`). Every backend is judged by the
same fixtures, and none of them is a way around the signature: a missing `SHA256SUMS.sig`, a flipped byte,
a key this node does not trust and a rotation nobody vouched for are refused by whichever backend answers.

**What this does not do**: the signing host is the publishing host, so a compromised publisher account can
ask the vault for one signature - the differences are that the key itself is not on that host and every
signature is logged (key id + digest) where an operator can see it. The shell paths
(`scripts/install.sh`, `scripts/linux/bootstrap.sh`) verify against the key list in the commit they run
from, which is the same anchor the installer itself already rests on (`installer_sha256`); a node that has
a `wa` binary verifies against the list embedded in it. Until `config/release-keys.txt` holds a key every
release is refused **by name** and a node falls back to building its tree - that refusal is the feature.

## Choices, knobs, refusals

| knob | default | meaning |
| --- | --- | --- |
| `--check` | off | resolve, download and verify; install nothing |
| `--join URL\|none` | unset | `WASM_AGENT_RENDEZVOUS` for the fleet registry. **Not** a binding: binding operators to a device is `wa bind <fabric-url>` + a typed `BIND`, and an installer must never type consent for the operator |
| `--prefix DIR` | `~/.local/bin` | install directory (Linux) |
| `--no-service` / `--port` / `--client-port` | service on, 8799/8800 | the systemd unit and its ports (Linux) |
| `--adopt` | off | take over an install this channel did not make (it is backed up first) |
| `--rollback` | off | restore the binary pair the last install replaced |
| `--ref` / `--base` / `--repo DIR` | `main` / raw.githubusercontent.com / unset | which core to run: a ref, a mirror, or a local checkout |
| `WA_OFFLINE=1` | unset | never touch the network; the core must come from `--repo` |
| `WA_INSTALL_ALLOW_LOCAL=1` | unset | allow `file:` bases (fixtures) |

Named refusals, all before anything is written: `prerequisites_missing` (with the exact package line),
`os_unsupported`, `arch_unsupported`, `no_published_bundle_for_macos`,
`no_published_bundle_for_windows`, `index_unreachable`, `index_invalid`, `no_release_for_target`,
`installer_hash_mismatch`, `local_url_refused`, `url_scheme_refused`, `offline`,
`join_unsupported_on_android`, `prefix_unsupported_on_android`, `rollback_unavailable`, plus the core's own
names (`download_truncated`, `hash_mismatch`, `bundle_manifest`/`manifest_target`/`manifest_commit`
mismatches, `elf_machine_mismatch`, `candidate_does_not_run`, `node_busy`, `existing_install_not_ours` …).

## Tests

```sh
bash scripts/test-install.sh                 # 56 checks, no network, no systemd - in the fast path and the gate
scripts/fast.sh                              # the row: `check install-front-door`
```

`scripts/test-install.sh` pins, in order:

- the **platform matrix** by putting a fixture `uname` on `PATH`: Linux x86_64/aarch64 → the Linux
  channel; `PREFIX=…com.termux` or `uname -o Android` → the phone channel; macOS, Windows/MSYS and an
  unknown OS/arch → their named refusals, *before* any download;
- the **argument map** read from a stub core's own `$@`: `--join` → `--rendezvous`, `--check` → `--check`,
  `--prefix`/`--port`/`--client-port`/`--no-service` passed through in order, nothing invented when the
  operator did not ask;
- the **pin**: a correct `installer_sha256` runs the core, a wrong one refuses with
  `installer_hash_mismatch` and the core never runs;
- **one path with real bytes** (`/bin/true` as `wa`, so the ELF and "candidate runs" checks are real):
  fresh install → `installed.txt` says `release=`, `via=linux-bootstrap`, `updater=scripts/install.sh`;
  re-run → `current`, bytes unchanged; next release → bytes change, `.prev/` keeps the pair;
  `--rollback` → previous bytes back and `rollback_of=` recorded;
- a **tampered bundle** (index pin vs bundle) → the core's `hash_mismatch`, installed release unchanged;
- **offline** (`WA_OFFLINE=1`) and a `file:` base without the opt-in → refusals that name themselves.
- `scripts/test-update-release-updater.lua` (14 checks) pins the node side: `/update` prefers the installed
  front door, reports `behind`/`current` from the core's own words, and reports a refusing core as
  `release_check_failed` with its output.

Known limit of this suite: it runs on Linux only (it installs ELF files) and it cannot prove the Windows
installer. Windows has its own entry point above; `install.sh` still refuses it.

## Building and publishing a release

Nothing here publishes by itself; a release is a reviewed action (`docs/RELEASE-UPDATE.md`):

```sh
bash scripts/release-linux.sh --target x86_64-unknown-linux-musl --publish v0.1.0-alpha.16 --reason "…"
bash scripts/release-linux.sh --target aarch64-unknown-linux-musl --publish v0.1.0-alpha.16 --reason "…"
```

Each run builds the bundle with the shipping code-mode assets embedded (`scripts/codemode-build.mjs`),
verifies it, uploads the bundle plus `SHA256SUMS` (merged, not replaced), and writes the index entry -
including `installer_sha256`, so the installer a node fetches is the installer of the release it installs.
The index entry is the trust root and is committed by hand, reviewed like code.

# wasm-agent

**Your agent. Your machines. Automation you can hold to account.**

wasm-agent is building a personal agent that remembers what you ask it to,
works with your files and applications, and can use other computers with your
permission. Models provide the reasoning; they are not the agent's identity.

There are **two ways into the same product**:

- **Personal:** run your own agent, connect your model, and automate your work.
- **Assisted:** join an automation provider's environment as a guest. An operator
  helps build and run automations on your machine through access you explicitly
  grant, can observe, and can revoke.

For an automation professional, this means turning expertise, tools and tested
procedures into a service for customers—not asking every customer to become an
agent developer. For the customer, it should mean **“help me automate this”**, not
“configure an infrastructure stack.”

> **Status: live assisted alpha, not a general customer-ready release.** The
> Windows paste-once guest installer and managed service are public and have passed
> one disposable end-to-end operator-effect/revocation check. Clean-VM usability,
> publisher signing, conversation isolation and recovery remain release gates.

## The experience we are building

### My own agent

Install → name the agent → connect my model → choose a workspace → do useful
work → inspect the result → return later with continuity.

A friendly name belongs to the agent, not to a Git branch. Switching models or
adding a device should not replace its identity or erase its memory.

### Help from an automation professional

Accept an invitation → verify the operator → review requested access and data
sharing → connect this computer as a guest → approve a task → see what happened.

The operator can use their models, tools, skills and reusable automations to help
on the customer's machine. A customer should not need a model subscription or a
coding toolchain merely to receive assisted automation. The service must explain
who pays for model use and what data goes to which provider.

The customer remains in control: visible operator access, pause/disconnect,
revocation, and approval before expanding access. Being discoverable on the
network is **not** permission to control a machine. Customers must not be able to
see or operate each other's nodes, tasks, credentials or memories.

These are the target experience and release requirements. See the
[roadmap](ROADMAP.md) and [release contract](docs/release/RELEASE_CONTRACT.md)
for the implementation boundary.

## What exists today

| Capability | Current implementation and boundary |
| --- | --- |
| Local agent | Rust host with an embedded Lua core; terminal chat and a web UI. You supply an OpenAI-compatible model endpoint. |
| Desktop companion | Windows WebView2 window with avatar, compact chat and management views. The shell is Windows-first. |
| Memory and continuity | Explicit remember/recall, resumable conversations and context compaction. Memory retrieval is on demand. |
| Evidence | Stored transcript, tool traces, usage accounting and retrievable large tool results. An answered run is not proof of task success. |
| Tracked file changes | Content-addressed file snapshots, diffs and conflict-aware undo. This does not undo arbitrary shell, network or application effects. |
| Multiple machines | Node keys, signed peer calls, rendezvous discovery and an outbound relay for NAT'd nodes. |
| Guest execution | Managed guests pin operator keys, require expiring local consent, reject unrelated callers and support local revocation. The managed registry—not a node's claimed role—controls promotion. Public rollout remains gated. |
| How the model acts: CodeAct (default) | The model acts by writing code: it ends a message with one ` ```js run ` block, which runs as one sandboxed script where every tool is `tools.<name>(args)`, and the result comes back as an observation. `vars` is session state - whatever a script assigns to it, functions included, persists across scripts and turns. A call the model writes in its own tool markup (DSML, `<tool_call>`) runs the same way instead of ending the turn. [Code mode](docs/CODEMODE.md). |
| How the model acts: one path | `run(code=...)`, a native tool call, is the ONLY execution path (operator decision, 21/11). Never set `WASM_AGENT_RAW_CODE`: the switch, its values and the fenced `run` block are gone, and a node that still exports the variable refuses every run by name. |
| Reusable procedures | Skills for on-demand instructions; spells for repeatable procedures with postconditions; WASM tool plugins. |
| WhatsApp audio | Persistent linked-device journal and opt-in incoming + own-outgoing original-chat transcription; EN default/PT per-account. [Pipeline](docs/WHATSAPP-TRANSCRIPTION.md). |
| Supervision | A separate sentinel handles requested restarts/upgrades and budgeted event-triggered wakes. |
| Worker pool | On-demand interpreters keep reads responsive and route chat work across workers. Conversation ownership and overlapping streams still need release-level isolation verification. |
| Components (WASI) | Request components (MCP servers, the graph indexer) and long-lived service components (the WhatsApp client) run as pinned `.wasm` on WASI 0.2/0.3, each with a manifest of declared capabilities that the kernel grants. Same bytes on every node; distributed as release assets checked by sha256. [Components](docs/COMPONENTS.md), [services](docs/SERVICE-COMPONENTS.md). |
| Kernel interface | `wa:kernel@0.2` on WASI 0.3 (native async: streams/futures for websocket, HTTP, kv, speech) beside the 0.1 interface; both runners live, so old components keep working. [Kernel](docs/KERNEL.md). |
| Governance | Node grant policy (rate limits, allowlists, approvals, default-deny for sensitive capabilities once a policy file exists; manifest-only otherwise), audit without message text, fixed-size per-component telemetry, per-component disk quotas, record/replay buffer saved on failure. [Grant policy](docs/GRANT-POLICY.md), [telemetry](docs/TELEMETRY.md), [replay](docs/REPLAY.md). |
| Queue, bus, state | Durable fresh-only job queue (`wa:queue`), in-node event bus (`wa:bus`), versioned component state with crash-safe migrations and snapshots, all served to components by the kernel. [Queue](docs/QUEUE.md), [bus](docs/BUS.md), [state](docs/STATE.md). |
| WhatsApp (component) | The `wa-whatsapp` service component is the linked-device client on the node: shadow transcription with a warm speech worker, `whatsapp_send` through the durable outbox (rate-limited and audited), and an index of every message kind — text, reactions, all media, edits, deletions — queryable with `whatsapp_search` / `whatsapp_read` / `whatsapp_download`. This is the only WhatsApp client in the tree: the Go/whatsmeow connector was removed on 11/11. |
| Lua core as a component | The agent core can run inside the `agent-core` wasm component (`wa --core-component`), with an instance pool and a pre-initialised snapshot; the native interpreter remains the default. |
| Fast evolution | Lua-only changes deploy in ~30 s without compiling; the host is split into crates (capability-layer edits rebuild in ~45 s); `wa dev` rebuilds a component and hot-swaps it; a fake kernel runs component tests without a node. |
| Releases | Linux binaries (arm64/x86_64, glibc ≥ 2.31) are cross-built once and published per commit; nodes install the prebuilt, sha-checked binary instead of compiling. Components ship the same way. The CLI and web UI show “Update available”. |

Default transcript retention is **seven days**; debug transcripts are retained.
Explicit memories are a separate store. Tool artifacts and telemetry have their
own retention limitations. “Evidence” does not mean unlimited archival storage;
see [memory](docs/MEMORY.md) and [observability](docs/OBSERVABILITY.md).

## One execution path: `run(code=...)`

**The model does its work as code, through one door: the `run` tool call.** It passes the script in the
call's `code` argument (`tools.<name>(args)` inside it), and what the script returns comes back to it.
RAW blocks ride in the same call's `raw` argument: each value reaches the script byte for byte, as the
variable named by its key and as the whole object under `raw`. `vars.<name>` persists for the session,
functions included (`vars.lastMine = async (n) => ...`).

The operator's decision (21/11): **one path, and it is the one that is proven.** The fenced `run` block,
the `WASM_AGENT_RAW_CODE` switch with every value it took (`only`, `first`, `stop`, `on`, `e2`, `e3`,
`bash`, `codemode`, `off`, ...) and the A/B arms behind them are **gone**. Their measured cost is in
`docs/missions/reports/one-run-path.md`.

What that means for an operator:

- **Never set `WASM_AGENT_RAW_CODE`.** A node that still exports it (in its env file, a unit or a
  launcher) refuses every run **by name**, and the refusal says which value and which file it came from.
  Delete the line and restart the node.
- A thread started under one of the removed modes **moves** to the `run` tool the first time it is
  resumed, with one `[session update]` line naming the move; its earlier messages are untouched.
- A model that writes its call, or a fenced `run` block, as plain **text** gets one named continue that
  names the `run` tool; a second consecutive one fails the turn by name. Markup quoted inside a fence or
  inside backticks is prose and is left alone.
- A provider that cannot answer with a tool call is refused **by name** at start, with the one repair:
  add a row to `model_profile.DEFAULT_TRANSPORTS`, or measure the model with `wa conform <model>`.

[Code mode](docs/CODEMODE.md) describes the sandbox the script runs in.

## Trust before reach

The current runtime is intended for controlled development environments.

- Native shell and desktop tools act with the process/user's authority. Selecting
  a workspace is not an enforced filesystem sandbox.
- WASM plugin isolation does **not** sandbox the entire agent or native tools.
- HTTP authentication, origin checks and cross-worker state isolation need
  hardening before public/customer use. Localhost alone is not authentication.
- Peer signatures establish identity; they do not establish customer consent.
  Existing master/guest roles and optional trusted-master configuration are not
  a substitute for explicit enrollment, scoped grants and revocation.
- Do not expose the development HTTP service publicly or enroll customer
  machines as though those release gates had already passed.

Remote assistance will be opt-in. There will be no silent enrollment, copied
operator credentials, hidden control, or fallback to unrestricted access when
a provider or authorization service is unavailable.

## Linux node

**wa-omni-installer** uses public GitHub releases. Linux and Android arm64 (Termux), or Git Bash on Windows x64:

```sh
curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/i|sh
```

Windows x64 PowerShell (local guest, no enrollment):

```powershell
irm https://raw.githubusercontent.com/Magaav/wasm-agent/main/w|iex
```

Both short commands trust the bootstrap on GitHub `main`. For Windows with an independently
pinned bootstrap see the [long command](docs/INSTALL.md#windows-x64-github-latest-client).
The explicit Unix URL (also used by installed updaters) is:

```sh
curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh | sh
```

No compiler, no checkout, no `git`: `scripts/install.sh` is the front door. It detects the platform
(Linux glibc or musl, x86_64 or aarch64), reads the release index for this machine's bundle, fetches the
installer core from the very commit that bundle was built from, and hands it the options. The core is the
verifying installer: size, `sha256(bundle.manifest)` against the index, every member against
`files.sha256`, the ELF machine, one run of the candidate - and only then does anything get written.
`--check` verifies without changing anything; `--join <url>` announces the node to a fleet registry;
`--prefix DIR`, `--port N`, `--no-service` and `--adopt` are passed through; `--help` lists them all.
The same command updates the node: from release to release the bundle carries the updater beside the
binary, so `wa update` runs the neighbour of its own `wa` with no clone and no toolchain. The research
behind this shape, the channel per platform and the measurements: `docs/INSTALL.md`.

Prerequisites: `curl ca-certificates tar sha256sum python3` (present on Ubuntu server/cloud images;
Alpine: `apk add bash curl ca-certificates tar coreutils python3 libstdc++`) and, for the service, a
systemd user session (an SSH login; `--no-service` otherwise).

A machine that already has `git` can also run the installer out of a shallow clone, which is what a
development host and an air-gapped mirror use - the same core, fetched by `git` instead of `curl`:

```sh
d=~/wasm-agent-bootstrap; if [ -d "$d/.git" ]; then git -C "$d" fetch -q --depth 1 origin main && git -C "$d" reset -q --hard FETCH_HEAD; else git clone -q --depth 1 https://github.com/Magaav/wasm-agent.git "$d"; fi && bash "$d/scripts/linux/bootstrap.sh"
``` `wa` and `wa-sentinel` are fully static (musl), so
they run whatever the C library is. `scripts/linux/bootstrap.sh` prints what it detected (architecture,
libc and its version) and what it chose, reads `releases/index-linux.json`, verifies the bundle (size,
`sha256(bundle.manifest)` against the index, every member, the ELF machine, one run of the candidate),
installs `wa`, `wa-sentinel`, `ui/` and the MCP runtime into `~/.local/bin`, and the pinned Node the MCP
connectors run on: the official build on glibc >= 2.28, the unofficial-builds musl build on musl, none
(said by name; the node still runs) on an older glibc. It writes `installed.txt` (`release=`,
`via=linux-bootstrap`), and installs a
`systemd --user` unit for `wa-sentinel`, which starts and supervises `wa serve`. The node announces
itself to the rendezvous; pin the masters allowed to drive it with `WASM_AGENT_TRUSTED_MASTERS` in
`~/.wasm-agent/env` (the installer prints its node id and the exact step). Paste the same line again to
update: the launcher fetches `main` into `~/wasm-agent-bootstrap` first, so a re-paste also runs today's
`bootstrap.sh` instead of the copy from the day the clone was made (a clone that predates a channel
change keeps asking for a retired bundle); `--check` verifies without changing anything, `--help` lists
the options.
If `~/.local/bin` was not on your `PATH` yet, the installer adds it to the startup files you have
(`~/.profile`, `~/.bashrc`, `~/.zshrc`; once, guarded, so a re-run does not duplicate it) - later shells
find `wa` on their own. A child cannot change the shell it ran in, so for that one session it prints the
export to use now instead of leaving `wa: command not found`.
Bundles are built with `scripts/release-linux.sh --target <arch>-unknown-linux-musl` (cargo-zigbuild, from
any Linux host; the candidate is executed - through binfmt emulation for a foreign architecture - before
it is bundled) and published with `--publish-bundle`; `scripts/test-linux-release-fetch.sh` is the
installer's fixture suite, `scripts/test-linux-launcher.sh` proves the paste-able line above refreshes its
clone (no network).

### Windows x64: local guest or standalone client

For the signed GitHub Latest Windows client, use the
[verified CMD or PowerShell command](docs/INSTALL.md#windows-x64-github-latest-client).
It checks the installer before execution and verifies the signed client before extraction.
No admin or enrollment. The default command creates a local guest. For a standalone client,
omit `-Guest`. Rerun in the same mode to update without changing identity or data.

## Running the developer preview

Published assets are the Linux bundles above, the Android bundles (`releases/index.json`) and the
Windows pilot. `scripts/install.sh` is the public installer for Linux and Termux (the section above);
`scripts/install.ps1` is a **legacy operator provisioning script**: it installs a `wa` that talks to the
maintainers' host over SSH, and it is not the way to install a node on Windows (`docs/INSTALL.md` says
what Windows has today).

From a source checkout with the Rust/C build prerequisites and cached crates:

```bash
cargo build --release --offline --manifest-path rust/Cargo.toml
```

The executable is `rust/target/release/wa` (`wa.exe` on Windows). Use its `help`,
`paths` and `status` commands. Configure your own endpoint through the existing
`<config>/env` file reported by `paths`, or process environment:

```text
WASM_AGENT_LLM_BASE_URL=https://your-compatible-provider.example/v1
WASM_AGENT_LLM_MODEL=your-model
WASM_AGENT_LLM_API_KEY=your-own-key
```

Keep that file private and out of Git. Do not copy a maintainer's configuration.
Then run `wa chat`, or `wa serve --ui <absolute-path-to-ui>` and open
`http://127.0.0.1:8799/` in a trusted local browser. Here `wa` means the built
executable, not an assumed installed command. Without a model, local memory and
ledger commands remain available.

Public packaging work starts with `scripts/package-windows.ps1`: it builds a
versioned **candidate archive**, not a release approval. The archive includes a
fresh-install script and `bin/wa.cmd setup`, `doctor` and `ui`. Setup stores your
own credentials with restricted file permissions; guest mode stays disconnected.
See the [candidate guide](docs/release/RUNTIME.md) and
[release status](docs/release/RELEASE_STATUS.md) for instructions and verification.

### Android / Termux developer preview

In Termux on Android arm64, install `curl`, `bash`, `tar`, `coreutils`, `findutils`, `diffutils` and `grep` if missing. Run:

```sh
curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/i|sh
```

Append ` -s -- --check` to verify without installing. `scripts/termux/bootstrap.sh` selects the newest
**Android** bundle in `releases/index.json`, not a desktop tag. No checkout, SSH or compiler.
Rerun to update; the switch keeps a verified previous release and leaves node state alone.
Source work below is optional; use `--checkout DIR` for the developer bootstrap.
This is a Termux program, not an APK or a background service. Pairing is separate.

Type `wa` to open terminal chat (`/exit` returns to Termux). `wa ui` starts the separate web
interface. For configuration and diagnostics use `wa setup` and `wa doctor`. If an older
installation prints help instead of opening chat, rerun the install command above.

On bundles whose `wa help` lists `setup terminal`, `wa doctor terminal` compares the local
files with the shipped profile. `wa setup terminal --preview` changes nothing. Opt in with
`wa setup terminal` to back up `~/.termux/{font.ttf,colors.properties}` and use WA Mono and
Tokyo Night **in every Termux session**. Run `termux-reload-settings` after applying or
restoring. `wa setup terminal --undo` restores the original files and refuses to discard
subsequent edits. Installation and updates alone do not change the Termux theme. Check
`/icons` in chat after reload; use `/icons wa` only if the profile is loaded.

New Android bundles include the local `wa vault` CLI and the terminal and operation
helpers. Check `wa vault status`; run `wa vault init` interactively and keep the recovery
code offline. The launcher prompts for a passphrase on the terminal, not at boot.
Binding is not provider credential transfer. A local vault does not make a guest a
member of the shared fleet vault. Never put a passphrase in a boot script.

Use `wa mobile status` and `wa mobile storage` without Android integrations. For
`wa mobile battery`, `notify 'text'`, `speak 'text'` or `vibrate`, install the
Termux:API app from the same signing source as Termux and run `pkg install termux-api`.
These are fixed commands under the Termux user; no UI control or new fleet grants.
For opt-in outbound reconnect, install and open Termux:Boot once, then after pairing
use `wa mobile boot enable`. `wa mobile boot check` checks the hook, not delivery:
verify remote status after reboot and first unlock. `wa mobile boot disable` removes
only that hook. Android battery policy can still stop Termux.

The explicit form is still supported and does the same thing by hand. A fresh
install, from a checkout in Termux:

```sh
bash scripts/install-termux.sh
wa setup
wa doctor
wa ui
```

The installer obtains build prerequisites through Termux `pkg`, builds the locked
Rust workspace on the phone, and installs it under `$PREFIX/opt`. `wa ui` remains
in the foreground and opens `http://127.0.0.1:8799/`; keep that Termux session
running. Reinstallation currently refuses an existing preview so it cannot
overwrite a running or stateful installation silently. Agent state and credentials
live under `~/.wasm-agent`, outside the replaceable runtime directory.

#### Building on a phone: the build ladder

A phone is not a build server: several rustc processes at once, on a device that is
also running Android and the UI, is more memory than it has. A measured failure on an
Android 10 arm64 phone was rustc killed by a signal while compiling
`cranelift_codegen` (the Wasmtime engine), with ~2.7 GB available on 8 cores. So the
Android build sets the knobs it can justify for exactly that failure, on every attempt:

* `CARGO_BUILD_JOBS=1` - one rustc at a time, so peak memory stops scaling with the
  core count. This is the lever that matters most, and the one worth losing build time
  to.
* **no** `RUSTFLAGS=-C codegen-units=1`. That flag puts a whole crate into one LLVM
  codegen unit and therefore *raises* peak memory inside that rustc - the opposite of
  what a memory-starved compiler needs - and the crashing build was already running
  it. Default codegen units let LLVM split a crate that size into several units, each
  finished and released in turn.
* `RUST_MIN_STACK=33554432` from the second attempt on: a SIGSEGV is as much the
  signature of a stack overflow as of a wild pointer, and rustc's query and const-eval
  recursion is legitimately deep in crates like this one. It costs address space, not
  memory - thread stacks are mapped lazily - so on a memory-starved device it is close
  to free.
* `CARGO_INCREMENTAL=0` only on the debug attempt, where it does something: a
  `--release` build already has incremental off, and cargo's `dev` profile turns it on
  for a fresh build that has nothing to reuse.

If the compiler crashes, the script walks a **ladder** instead of stopping at the first
attempt, reports each rung, and keeps one log per attempt under
`$PREFIX/opt/wasm-agent-update/build-logs/`:

| attempt | profile | what it does |
| --- | --- | --- |
| 1 | `default` | one job; everything else cargo's own default |
| 2 | `conservative` | one job and a 32 MiB compiler stack |
| 3 | `debug` | `cargo build --profile dev`: a debug, unoptimized build |

The third rung is not another mitigation, it is a way through: a debug build does the
type checking but almost none of the optimizer work, so it can build a crate the
release build cannot, and **an unoptimized runtime that starts is better on a phone
than no install**. It is slower to run and a larger binary on disk, and it *is* the
installed runtime: the attempt that succeeds decides which binary is installed,
`installed.txt` records `build_profile=dev`, and `wa doctor` reports it.

A value **you** set is never overridden: the build reports it as kept, e.g.
`CARGO_BUILD_JOBS=3 (yours, kept)`, and says where every value came from. A value the
script sets for a rung is labelled as the script's, for that rung - never as yours.
Non-Android hosts are untouched: one rung, host defaults, no profile variables, so CI
and Windows build exactly as before (and a host whose compiler crashes is refused after
that one rung, because the phone's knobs exist for the phone's memory, not to be walked
onto CI).
`WA_TERMUX_BUILD_PROFILE=default|conservative|debug` forces one rung anywhere (one
attempt, no ladder); an unknown value is refused by name.

#### If all three attempts fail

When the compiler dies of a signal, cargo reports it as `process didn't exit
successfully: \`rustc ...\` (signal: 11, SIGSEGV)` and a build that stops there says
nothing useful. This one recognises that shape (`signal: 11`, `SIGSEGV`, `process
didn't exit successfully`), prints `THE COMPILER CRASHED` instead of a build error, and
moves to the next rung. If every rung fails it stops with a named refusal
(`compiler_crash_build_refused`) that names every attempt, every retained log, the
crate the last log points at (from its `crate-name` line - that is how
`cranelift_codegen` was identified) and where each build setting came from, and asks
you to paste three lines:

```sh
rustc -V
free -m | head -3
nproc
```

No release is assembled, switched or installed, and node state is not read or written.

#### When the phone cannot compile it: a prebuilt bundle

The ladder above is the right first answer. On one measured device it ran out of answers:
all three rungs died inside rustc with `(signal: 11, SIGSEGV: invalid memory reference)`,
`cranelift_codegen` was the last crate in every log, and that same dependency at the same
version had already built and installed successfully on that phone. The code did not
change; the device's toolchain and memory state did. So the runtime can also be built **on
a desktop** and installed **from bytes** - the phone then never compiles cranelift at all.

Build the bundle on any desktop (Linux, macOS, or bash on Windows) with the Android NDK:

```sh
rustup target add aarch64-linux-android
# Android NDK r27d (NDK 27.3.13750724). Official archive and checksum from Google's
# repository2-3.xml: windows 781506724 bytes sha1 56607cbccd3642d4a1991f6bb3114a00f884f426,
# linux 663956036 bytes sha1 22105e410cf29afcf163760cc95522b9fb981121. The sha256 below was
# computed from the windows archive this repository was verified with.
curl -LO https://dl.google.com/android/repository/android-ndk-r27d-windows.zip   # or -linux / -darwin
printf '%s  %s\n' 82094f53e66a76b6a9ec4fc35a5076091a92de3b91d13c5d4a7cfdb226304c59 \
  android-ndk-r27d-windows.zip | sha256sum -c -
unzip -q android-ndk-r27d-windows.zip
bash scripts/termux/cross-build-android.sh --ndk "$PWD/android-ndk-r27d"
```

`--check` prints the resolved toolchain and the exact command without building anything.
The script sets exactly these variables and makes exactly this one cargo call:

```
CC_aarch64_linux_android                  <ndk>/toolchains/llvm/prebuilt/<host>/bin/clang
CFLAGS_aarch64_linux_android              --target=aarch64-linux-android21
AR_aarch64_linux_android                  <ndk>/toolchains/llvm/prebuilt/<host>/bin/llvm-ar
CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER <ndk>/toolchains/llvm/prebuilt/<host>/bin/clang
RUSTFLAGS                                 -C link-arg=--target=aarch64-linux-android21

cargo build --release --locked --target aarch64-linux-android \
  --manifest-path rust/Cargo.toml -p wa-host --bin wa
```

Three choices are deliberate. `clang --target=` is used rather than the NDK's
`aarch64-linux-android<api>-clang` wrapper, because the wrappers are shell scripts or
`.cmd` files that a native desktop cargo cannot exec on every host, while one clang driver
with an explicit `--target` works the same everywhere (the NDK clang finds its own sysroot
next to itself). None of the phone's memory knobs are set - `CARGO_BUILD_JOBS`,
`RUST_MIN_STACK` and codegen units exist for a memory-starved compiler, and this is a
build host, so it builds with cargo's own defaults exactly like any non-phone host in the
ladder. `--locked` is used because a bundle must be the tree, not the tree plus whatever
dependency resolution felt like that day. Nothing is downloaded implicitly: if the local
rustc has no Android std the script refuses and names `rustup target add`, in keeping with
this repository's local-toolchain rule (nothing is resolved or downloaded implicitly).

What comes out (nothing of it is versioned):

```
build/android-bundle/
  wa-android-bundle/            the closure the phone installs:
    wa                          the aarch64 Android runtime
    bin/wa  bin/wa-update  bin/release-lib.sh
    ui/index.html ... icon-512.png    the nine assets the launcher serves
    LICENSE  installed.txt  installed.sha256
    bundle.manifest             what produced these bytes
  wa-android-bundle.tar.gz      the same bundle plus the installer scripts, for the phone
  wa-android-bundle.tar.gz.sha256
  bundle.manifest.sha256        the one hash to paste (also printed at the end)
```

`bundle.manifest` records the target triple, the ELF machine, the Android API level, the
source commit and tree, the built-at time, the host triple, the rustc version and commit,
the NDK version and the archive it came from, `build_profile=cross-android`, the release
manifest's own sha256, and one `artefact <sha256> <path>` line per file. That gives one
chain: `sha256(bundle.manifest)` -> `release_manifest_sha256` -> `installed.sha256` ->
every byte, which is why a single pasted hash pins the whole bundle.

Install it on the phone. Two lines, no compiler, no network, one `adb push` beforehand:

```sh
# from the desktop:  adb push build/android-bundle/wa-android-bundle.tar.gz /sdcard/Download/
cd ~ && rm -rf wa-android-bundle && tar -xzf /sdcard/Download/wa-android-bundle.tar.gz
bash ~/wa-android-bundle/scripts/install-termux.sh --bundle ~/wa-android-bundle/bundle --manifest-sha256 <sha>
```

That is the same installer and the same release rules as the source path, with the same
guarantees as `--adopt-existing`, and it refuses by name rather than guessing:
`manifest_sha256_invalid` (not a 64-character hex sha256), `bundle_missing`,
`bundle_manifest_sha256_mismatch` (a partial copy, a modified bundle, or the wrong hash),
`bundle_incomplete` (a required file is absent), `bundle_modified` (a member changed, was
added, or was truncated), `bundle_member_mismatch` (a file disagrees with its per-artefact
hash), `wrong_abi` and `wrong_target_triple` (the ELF machine is read from the header, not
the filename), `bundle_manifest_mismatch` (the records contradict each other),
`installed_release_modified`, `state_inside_install`, `backup_conflict`, and the Termux
guards (`run this inside the Termux app`, `android_required`, arm64 only). The current
installation is copied aside byte-for-byte, verified file by file against a manifest, and
kept under its own commit as the rollback release, so `wa update --rollback` works offline.
`installed.txt` records `build_profile=cross-android`, `source_provenance=cross-built-android`,
the bundle's manifest hash, the NDK and the rustc version; `wa doctor` prints all of that.
A release also records the name it was switched in under (`release_key`), which is what lets
a source-built and a cross-built release **of the same revision** replace each other and roll
back to each other instead of one being dismissed as already active. `~/.wasm-agent` is never
read, copied or written, and `wa setup` is never run.

**Honest limit:** a cross-built Android binary is verified on the desktop by hashes and by
its ELF machine, and on the phone by the same hash chain, the same ELF check, and the
installer's candidate probe (the new runtime is executed once against a scratch home before
it is switched in). That it really runs is proven only when it runs **on the phone**, which
is the coordinator's device step and not something this repository can claim from a
fixture. The fixture suite (`scripts/test-termux-bundle.sh`) exercises the hash chain, every
refusal above, the backup, the switch and the rollback with a fabricated ELF and announces
what it cannot represent on a non-Android host - 41 checks plus one announced host skip on a
Windows fixture host. One more limit is deliberate: `wa update` on
the phone still builds locally, so until the updater learns to fetch a bundle, a
bundle-installed node is updated by installing the next bundle.

### Keeping the preview current: `wa update`, and the one-time bootstrap

An installation that already carries `wa update` stays current with two commands
in Termux, and **nothing about your node state is recreated**:

```sh
wa update --check    # read-only: installed revision vs upstream; exits 0 when current
wa update            # fetch pinned revision -> build -> verify -> switch
wa update --rollback # back to the previous release, no network needed
```

The update fetches the exact resolved commit into a private staging directory,
builds the locked Rust workspace on the phone, verifies the candidate (manifest,
ELF machine, it runs), then switches and prints `updated <from> -> <to>` plus the
rollback path. It refuses rather than guessing: unknown installed revision, unknown
or unreachable upstream, a candidate that is not a descendant of what is installed,
a modified installation, a wrong-ABI candidate, a failed build, a concurrent update,
or an interrupted leftover release. **Preserved byte-for-byte** (and asserted with
sha256 before/after in the fixture suite): the node key/identity, `memory.db` and
history/sessions, bindings and grants, provider environment and credentials, the
workspace path, instructions and unrelated files. No state file is ever copied into
a release or staging area; `wa setup` is never re-run and no provider key is asked
for again.

An installation **older than this feature** has no working `wa update` by design.
Migrate it once, from a checkout in Termux:

```sh
cd ~ && git clone https://github.com/Magaav/wasm-agent.git wa-bootstrap
cd wa-bootstrap && git checkout main
bash scripts/install-termux.sh --adopt-existing
#   upstream_url_unknown -> the checkout has no remote; pass --upstream <git-url>
#   state_inside_install:<path> -> it refuses to move your state; fix the layout first
```

The explicit developer bootstrap does this migration (`bootstrap.sh` picks it, and
defaults `--upstream` from the clone's own remote).
The bootstrap takes a verified byte-for-byte copy of the old installation as the
rollback release, builds the checked-out revision and switches it in; the checkout
itself is not installed into the runtime. If a switch is ever interrupted badly
enough that `wa` is gone, run `bash scripts/install-termux.sh --recover` from that
checkout. Restart the UI (`Ctrl-C`, then `wa ui`) to run the new runtime.

**Honest limit:** this is developed and fixture-tested on a non-Android host. A real
`pkg install rust` build, real ELF execution of the candidate, real `$PREFIX`
symlinks, a real rustc crash and the phone's actual `~/.wasm-agent` layout are **not**
proven here: the build ladder (`CARGO_BUILD_JOBS=1`, default codegen units, the raised
compiler stack and the debug rung), which rung's binary gets installed, and the refusal
are exercised by fixtures with a fake compiler, and the Windows fixture announces the
checks it skips (`WA_TERMUX_HOST_PROBES=0`, the symlink case). A debug rung install has
never been built on the phone either.

### Bind an existing CLI to the fabric

In `wa chat`, `/bind https://rendezvous.colmeio.com` inspects the managed service
and requests explicit 24-hour current-user-account automation consent. Compare
the pairing phrase on both consoles; an existing service administrator uses
`/nodes pending` and `/accept <code>`. Acceptance joins as guest; `/promote <id>`
and `/demote <id>` are separate confirmed network-role decisions, not fabric
administrator grants. `/unbind` locally revokes remote access; `/revoke <id>` is
the administrator's matching control. Identity, conversation and local provider
settings remain unchanged. Commands make no model call. Keep the CLI open for
outbound relay access; `wa bind run` is the explicit model-free foreground path.
Both runtime and rendezvous need the binding protocol; unavailable versions
refuse rather than falling back. See [binding/recovery limits](docs/BINDING.md).

### Model-free assisted onboarding

`scripts/bootstrap-windows.ps1` installs a checksum-pinned package in the background
while asking for the node name, then asks for explicit full-account automation
consent. It connects outbound through a **managed** rendezvous, without a model key.
`wa disconnect` revokes access; `wa connect` renews it; `wa access log` shows recent
operator activity. Consent defaults to 24 hours. No automatic Windows-login task is
installed: reconnect after logout when wanted.

An authorized operator can run `wa network role <node-id> master` (or `guest`).
Promotion does not automatically authorize that node to control other customers.

The public descriptor is served by the managed rendezvous after its package,
operator pins and service protocol pass the live gate. The current assisted-alpha
one-liner is:

```powershell
& ([scriptblock]::Create((Invoke-RestMethod https://rendezvous.colmeio.com/releases/install.ps1)))
```

It installs in the background, asks for a node name, then requires explicit
`CONNECT` consent for broad Windows-account automation. The one-liner fails closed
when its descriptor is unavailable. [Managed onboarding](docs/ONBOARDING.md)
documents the service, publication and verification gates.

## Architecture

```text
   watchdog (native, tiny)        starts the kernel, restarts it, swaps it with rollback
        │
   microkernel (native)           wasm runtime · component loader + pins · capability broker
        │                         governance · queue · bus · state · node identity + relay
        │
   components (pinned .wasm)      agent core · WhatsApp · MCP servers · graph · STT/OCR · …
```

Everything with logic is moving into components that the kernel loads by pin and
grants capabilities to; the kernel is the only per-OS/CPU binary. See
[kernel](docs/KERNEL.md) for the target architecture, the carve-out map and what is
still on the way (hot-swap installs, start-by-imports, revocable registrations,
the memory component, the self-loop and hooks).

| Part | Responsibility |
| --- | --- |
| `lua/core/` | Agent loop, prompt/context policy, tools, memory, sessions and node policy. |
| `rust/wa-host/` | The `wa` binary: CLI dispatch and wiring. |
| `rust/wa-capabilities/` | The capability registry and the `host.*` surface the Lua core calls. |
| `rust/wa-kernel-runtime/` | wasmtime engine, component/service runners (0.1 + 0.2), queue/bus/state providers. |
| `rust/wa-governance/` | Grant policy, telemetry, bounded stores. |
| `rust/wa-rendezvous/`, `rust/wa-term/`, `rust/wa-host-support/` | Node identity and transport; console/editor; shared floor. |
| `rust/wa-queue`, `wa-bus`, `wa-state`, `wa-kv`, `wa-telemetry`, `wa-bounded`, `wa-grant-policy` | Libraries behind the kernel services. |
| `rust/components/` | Components: `agent-core`, `wa-whatsapp`, `graph`, `mcp-*`, fixtures. |
| `rust/wa-watchdog/` | Kernel supervisor with swap and rollback (opt-in, `WA_WATCHDOG=1`). |
| `rust/wa-fake-kernel/` | In-memory `wa:kernel@0.2` host for component tests and `wa dev`. |
| `ui/` and `rust/wa-window/` | Conversation, evidence and control surfaces; Windows desktop shell. |
| `rust/wa-sentinel/` | External lifecycle supervision and deploys (installs prebuilt releases). |
| `wit/` | The contracts: `wa:kernel` (0.1, 0.2), `wa:seams`, `wa:queue`, `wa:bus`. |

## Development and verification

Read [AGENTS.md](AGENTS.md) before editing. It governs contributor worktrees,
commit provenance, testing and live-node safety; it is not an end-user identity.

```bash
bash scripts/test.sh
powershell -File scripts/test-ui.ps1
bash scripts/handoff.sh
```

Build from your own change branch. Deploy existing developer nodes only through
`scripts/deploy.sh` and the external sentinel procedure—never copy over a running
binary or restart someone else's session. Public candidate packaging does not
install or deploy anything.

Further reading: [architecture](ARCHITECTURE.md), [UI contract](DESIGN.md),
[host boundary](docs/HOST.md), [live reload](docs/HOTRELOAD.md), [node fabric](docs/RENDEZVOUS.md),
[sentinel](docs/SENTINEL.md), [self-evolution](docs/EVOLUTION.md).

## License

MIT. Vendored Lua is MIT; see `rust/wa-host-support/vendor/lua` (moved with the crate split).

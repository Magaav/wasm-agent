#!/usr/bin/env bash
# Make this Linux machine a wasm-agent node from a published prebuilt bundle - one command, no compiler.
#
#   d=~/wasm-agent-bootstrap; if [ -d "$d/.git" ]; then git -C "$d" fetch -q --depth 1 origin main && git -C "$d" reset -q --hard FETCH_HEAD; else git clone -q --depth 1 https://github.com/Magaav/wasm-agent.git "$d"; fi && bash "$d/scripts/linux/bootstrap.sh"
#
# Paste the same line again later to update: the run is idempotent (same bundle: nothing replaced).
# The launcher fetches main into the clone first, so a re-paste runs THIS script as it is today, not the
# copy from the day the clone was made: a clone that predates the static-musl channel kept asking for a
# withdrawn glibc-linked bundle and refused on every older Ubuntu with candidate_does_not_run.
# The launcher never `exec`s and never `exit`s: it must not replace the shell it was pasted into, or a
# failing step would close the session and take its own error message with it.
#
# What it does, and every step refuses by name:
#   1. reads releases/index-linux.json over HTTPS from the public repository and picks the newest
#      entry for this machine's architecture (aarch64 or x86_64): the static musl bundle, which runs on
#      any Linux libc (glibc of any age, musl/Alpine), else an older glibc-linked entry;
#   2. downloads the asset, checks its size, sha256(bundle.manifest) against the index, the manifest's
#      files_sha256 against files.sha256, every member against files.sha256, the ELF machine of `wa`,
#      and runs the candidate once - a mismatch installs nothing;
#   3. installs `wa`, `wa-sentinel`, `ui/` and the MCP runtime into the install directory (default
#      ~/.local/bin, the layout a sentinel deploy produces) and the pinned Node (SHASUMS256-verified)
#      the MCP runtime runs on - the official build on glibc >= 2.28, the unofficial-builds musl build on
#      musl, none (named, MCP connectors unavailable) anywhere else; writes installed.txt;
#   4. writes <config>/env keys it owns only when absent (the rendezvous, trusted masters, ports);
#   5. installs a systemd --user unit `wa-sentinel.service`; the sentinel (autostart) starts and
#      supervises `wa serve`. Linger is enabled when allowed without sudo, else the one sudo line is printed;
#   6. prints the node's status, its id, and how to pair it with the fleet as a standalone peer.
#
# Options:
#   --check                 resolve and verify, print the plan, change nothing
#   --index URL             index to read (default: WA_LINUX_RELEASE_INDEX_URL, else the public main copy);
#                           file: URLs need WA_LINUX_RELEASE_ALLOW_LOCAL=1 (fixtures)
#   --prefix DIR            install directory (default ~/.local/bin)
#   --port N / --client-port N   node ports (default 8799 / 8800)
#   --rendezvous URL|none   registry the node announces itself to (default https://rendezvous.colmeio.com)
#   --trusted-masters IDS   comma-separated node ids allowed to act as master on this node
#   --no-service            do not install or touch the systemd unit (tests, containers)
#   --adopt                 take over an install this script did not make (it is backed up first)
#   --force                 update even while the node reports a running turn
#   --rollback               put back the binary pair the last install replaced (from <prefix>/.prev;
#                           no network, no index: rolling back must work when an update went wrong)
set -euo pipefail

REPO="Magaav/wasm-agent"
DEFAULT_INDEX="https://raw.githubusercontent.com/$REPO/main/releases/index-linux.json"
index="${WA_LINUX_RELEASE_INDEX_URL:-$DEFAULT_INDEX}"
prefix="$HOME/.local/bin"; port=8799; cport=8800
rendezvous="https://rendezvous.colmeio.com"; masters=; check=0; service=1; adopt=0; force=0; rollback=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) check=1; shift ;;
    --index) index=${2:?index URL}; shift 2 ;;
    --prefix) prefix=${2:?prefix}; shift 2 ;;
    --port) port=${2:?port}; shift 2 ;;
    --client-port) cport=${2:?client port}; shift 2 ;;
    --rendezvous) rendezvous=${2:?rendezvous URL or none}; shift 2 ;;
    --trusted-masters) masters=${2:?node ids}; shift 2 ;;
    --no-service) service=0; shift ;;
    --adopt) adopt=1; shift ;;
    --force) force=1; shift ;;
    --reason) reason=${2:?reason text}; shift 2 ;;
    --rollback) rollback=1; shift ;;
    -h|--help) sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "bootstrap: unknown_option: $1" >&2; exit 2 ;;
  esac
done
case "$port$cport" in *[!0-9]*) echo 'bootstrap: port_invalid' >&2; exit 2 ;; esac

# ONE HOME, AND EVERY WRITE TO IT BELONGS TO IT (mission installer-writes-only-its-own-home, 02/12).
#
# This script writes four things into a HOME: the env file (7), the sentinel unit (8), the shell startup
# files (6, `wa` on PATH), and - through scripts/install.sh - the user's fonts. On 01/12 (avell) `wa update`
# ran this script from a transient `systemd-run --user` unit, and a transient USER unit's HOME is the PASSWD
# home, never the caller's: a scratch install therefore wrote its own prefix into the operator's real
# ~/.profile, ~/.bashrc, ~/.config/systemd/user/wa-sentinel.service and ~/.wasm-agent/env, and the sentinel it
# installed crash-looped on refused(foreign_home) 3226 times.
#
# Two walls now stand where one held. The first: the caller's home TRAVELS into the unit explicitly
# (lua/core/update.lua writes --setenv=HOME=... into the systemd-run argv), so there is ONE home and it is
# resolved once, by the shell the operator typed into. The second is here: a run whose install prefix is not
# under the home it would write refuses that writer, by name, and writes nothing there. A prefix elsewhere is
# still installed (a system-wide or a scratch-tree install is legitimate) - it just does not hand itself to a
# home it does not live in.
install_home="${WA_INSTALL_HOME:-${HOME:-}}"
install_home="${install_home%/}"
prefix_with_slash="$prefix/"
home_writes=0; env_writes=0; unit_writes=0
# AN EMPTY HOME IS NOT A HOME THAT MATCHES EVERYTHING. `"$install_home"/*` with an empty home is `/*`, which
# says every prefix on the machine lives under it - the same "unknown read as yes" shape as the 01/12
# false-positive. A run that cannot resolve its home writes none of the four things below and says home_unknown,
# which is what lua/core/update.lua does before it starts a unit (mission installer-writes-only-its-own-home).
if [ -n "$install_home" ]; then
  case "$prefix_with_slash" in
    "$install_home"/*|"$install_home/") home_writes=1 ;;
  esac
fi
data_home="${WASM_AGENT_HOME:-$install_home}"
data_home="${data_home%/}"
if [ -n "$data_home" ]; then
  case "$prefix_with_slash" in
    "$data_home"/*|"$data_home/") env_writes=1 ;;
  esac
fi
# THE UNIT WRITER HAS A SECOND HOME TO CHECK: the unit directory is ${XDG_CONFIG_HOME:-$HOME/.config}. A run with
# XDG_CONFIG_HOME inherited from the operator desktop writes the OPERATOR unit even when HOME and the prefix are
# both scratch - measured 02/12 while writing this row: the fixture install overwrote the operator
# wa-sentinel.service, naming a scratch prefix, because only the prefix was compared with HOME. Both have to be
# under the same home before a unit is written.
config_home="${XDG_CONFIG_HOME:-$install_home/.config}"
if [ "$home_writes" = 1 ]; then
  case "${config_home%/}/" in
    "$install_home"/*) unit_writes=1 ;;
  esac
fi
# ONE WORD FOR THE STATUS, ONE SENTENCE SHAPE: a caller (and a row) reads `foreign_prefix` and the two paths
# that disagree, instead of inferring a refusal from a file that did not appear.
foreign_prefix() { # <what> <what-was-not-written>
  if [ -z "$install_home" ]; then
    say "home_unknown: $1: this run cannot say which home the install prefix $prefix belongs to (HOME and WA_INSTALL_HOME are both empty), so $2 was not written"
  else
    say "foreign_prefix: $1: the install prefix $prefix is not under the home $install_home, so $2 was not written"
  fi
}

say()  { printf 'bootstrap: %s\n' "$*"; }
fail() { printf 'bootstrap: %s\n' "$*" >&2; exit 1; }
# The release-signature gate, from the checkout this script runs out of (scripts/lib/release-signing.sh).
# Without it this script would install a bundle whose checksums ship in the same release as the bundle -
# which is the hole signed releases close. A missing lib is a refusal, never a silent pass.
# Where it can be, in order: the same layout as this repository (scripts/linux/../lib), a copy that brought
# lib/ beside itself, and an explicit path for a hand-run. `scripts/install.sh` downloads this core AS
# scripts/linux/bootstrap.sh with scripts/lib/ beside it, so a release-installed updater has it too.
WA_BOOTSTRAP_LIB=""
for candidate in "${WA_RELEASE_SIGNING_LIB:-}" \
                 "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/lib/release-signing.sh" \
                 "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/lib/release-signing.sh"; do
  [ -n "$candidate" ] && [ -f "$candidate" ] && { WA_BOOTSTRAP_LIB="$candidate"; break; }
done
[ -n "$WA_BOOTSTRAP_LIB" ] || fail "release_signing_lib_missing: no scripts/lib/release-signing.sh beside $(dirname -- "$0")/../lib (a release-installed updater needs it: it is what verifies the releases it installs)"
. "$WA_BOOTSTRAP_LIB"
# The record writer and the ancestry verdict (scripts/lib/install-record.sh), beside the signing lib: a
# release install has no checkout at all, so the binary's own build identity and its own embedded ancestry are
# the only witnesses it has. Absent, this script refuses rather than writing the index's claim as if it were a
# fact - that claim is how an install record said commit=14963b6f for other bytes (18/11).
WA_INSTALL_RECORD_LIB=""
for candidate in "${WA_INSTALL_RECORD_LIB_OVERRIDE:-}" \
                 "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/lib/install-record.sh" \
                 "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/lib/install-record.sh"; do
  [ -n "$candidate" ] && [ -f "$candidate" ] && { WA_INSTALL_RECORD_LIB="$candidate"; break; }
done
[ -n "$WA_INSTALL_RECORD_LIB" ] || fail "install_record_lib_missing: no scripts/lib/install-record.sh beside $(dirname -- "$0")/../lib (it is what writes installed.txt from the binary, and what asks whether this bundle would move the node backwards)"
. "$WA_INSTALL_RECORD_LIB"
# The node's own pin store (scripts/lib/node-pins.sh): where a rollback wrote "this node stays here" on THIS node.
WA_NODE_PINS_LIB=""
for candidate in "${WA_NODE_PINS_LIB_OVERRIDE:-}" \
                 "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/lib/node-pins.sh" \
                 "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/lib/node-pins.sh"; do
  [ -n "$candidate" ] && [ -f "$candidate" ] && { WA_NODE_PINS_LIB="$candidate"; break; }
done
[ -n "$WA_NODE_PINS_LIB" ] || fail "node_pins_lib_missing: no scripts/lib/node-pins.sh beside $(dirname -- "$0")/../lib (it is what reads this node's own pin, which a rollback writes)"
. "$WA_NODE_PINS_LIB"

# ---- 0a. rollback: the one action that must work with no network and no index --------------------
#
# An update that installed a binary this machine cannot run needs an answer that is not "paste the line
# again". Every install keeps the pair it replaced in <prefix>/.prev, so the previous release is a fact
# on disk, not a release feed to be re-read. What it restores is exactly named: the two binaries and the
# record - not ui/ (the window is served by the tree the node runs, and a mixed pair is a worse answer
# than an honest, narrow one).
if [ "$rollback" = 1 ]; then
  prev="$prefix/.prev"
  [ -d "$prev" ] || fail "rollback_unavailable: $prev does not exist; this install recorded no previous release (an install from before rollback existed cannot be rolled back)"
  for f in wa wa-sentinel; do [ -f "$prev/$f" ] || fail "rollback_incomplete: $prev/$f is missing"; done
  # wa and wa-sentinel are required (checked above); any other member the previous install kept comes back too. Every
  # name is checked EXACTLY before anything is stopped or written (Fable 01/12): it becomes a path this script writes.
  restore="wa wa-sentinel"
  for f in "$prev"/wa-*; do
    [ -f "$f" ] || continue
    [[ "${f##*/}" =~ ^wa(-[a-z0-9]+)*$ ]] \
      || fail "bundle_member_invalid: $prev holds '${f##*/}', which is not a member name (^wa(-[a-z0-9]+)*$); nothing was restored"
    case "${f##*/}" in wa-sentinel) ;; *) restore="$restore ${f##*/}" ;; esac
  done
  was=$(sed -n 's/^release=//p' "$prefix/installed.txt" 2>/dev/null | head -1 || true)
  to=$(sed -n 's/^release=//p' "$prev/installed.txt" 2>/dev/null | head -1 || true)
  say "rollback: restoring ${to:-the previous binary pair} (replacing ${was:-the installed one})"
  if [ "$service" = 1 ] && systemctl --user is-active -q wa-sentinel.service 2>/dev/null; then
    systemctl --user stop wa-sentinel.service || true
  fi
  # Rename, not overwrite: the new file is complete before it becomes the one the path names.
  for f in $restore; do
    cp -p "$prev/$f" "$prefix/.$f.rollback" 2>/dev/null || cp -p "$prev/$f" "$prefix/.$f.rollback" \
      || fail "rollback_failed: could not copy $prev/$f"
    mv -f "$prefix/.$f.rollback" "$prefix/$f" || fail "rollback_failed: could not put $prev/$f in place"
    chmod 755 "$prefix/$f" 2>/dev/null || true
  done
  [ -x "$prefix/wa" ] || fail "rollback_does_not_run: $prefix/wa is not executable after the restore"
  "$prefix/wa" --version >/dev/null 2>&1 \
    || fail "rollback_does_not_run: $prefix/wa --version failed; the previous pair is still in $prev and nothing else was touched"
  if [ -f "$prev/installed.txt" ]; then
    { cat "$prev/installed.txt"
      printf 'rolled_back_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf 'rollback_of=%s\n' "${was:-unknown}"; } > "$prefix/installed.txt.tmp" \
      && mv -f "$prefix/installed.txt.tmp" "$prefix/installed.txt" || say 'installed.txt was not rewritten; the binaries were restored'
  fi
  say "rolled back: $("$prefix/wa" --version 2>/dev/null | head -1)"
  if [ "$service" = 1 ] && systemctl --user show-environment >/dev/null 2>&1; then
    systemctl --user start wa-sentinel.service 2>/dev/null || say 'the sentinel service did not start; start it: systemctl --user start wa-sentinel.service'
  fi
  say 'rollback ok'
  exit 0
fi

# ---- 0b. CAN A SERVICE EXIST HERE? - decided BEFORE anything is written (amendment 02/12 00:00:31Z, job 8) ----
# MEASURED on a container (Victor's second work screenshot): this script verified and backed up the previous
# install, installed v0.1.3, the Node runtime and the config - and THEN failed at systemd_user_unavailable, so
# install.sh printed "nothing was installed" about a prefix that had just been replaced. A refusal that needs no
# download is decided before the first write, and this one needs none: either there is a user manager to install a
# unit into, or there is not. A container, a login-less host and a CI runner have none of it - and for those this
# proceeds as if --no-service had been asked for (the better of the two answers: a curl | sh on a container must
# not end in a refusal that leaves the operator to compose a second command), naming it and printing the start
# command in a fence at the end. Nothing below writes before this decision.
service_why=""
if [ "$service" = 1 ] && [ "$check" != 1 ]; then
  if ! command -v systemctl >/dev/null 2>&1; then
    service=0; service_why="this machine has no systemctl"
  elif ! systemctl --user show-environment >/dev/null 2>&1; then
    service=0; service_why="there is no systemd --user session for this user"
  fi
  [ -n "$service_why" ] && say "preflight: no service will be installed ($service_why) - this install continues as --no-service and prints the start command at the end; nothing is left half-done"
fi

# ---- 0. prerequisites ----------------------------------------------------------------------------
[ "$(uname -s)" = Linux ] || fail "not_linux: $(uname -s) (Android/Termux: scripts/termux/bootstrap.sh; Windows: scripts/install.ps1)"
case "${PREFIX:-}" in *com.termux*) fail 'termux_detected: Android uses scripts/termux/bootstrap.sh' ;; esac
case "$(uname -m)" in
  aarch64|arm64) cpu=aarch64; narch=arm64; elf_machine=b7 ;;
  x86_64|amd64)  cpu=x86_64;  narch=x64;   elf_machine=3e ;;
  *) fail "arch_unsupported: $(uname -m) (published: aarch64, x86_64)" ;;
esac
# The C library decides only which Node can run; the static musl bundle runs on every one of them (30/10:
# the first glibc-linked bundle needed glibc 2.39 and refused on an older Ubuntu).
glibc=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}' || true)
# WA_BOOTSTRAP_LIBC ("glibc 2.17" | "musl") stands in for the probe in fixtures only (test-linux-release-fetch.sh).
case "${WA_BOOTSTRAP_LIBC:-}" in glibc\ *) glibc=${WA_BOOTSTRAP_LIBC#glibc } ;; musl) glibc= ;; esac
if [ "${WA_BOOTSTRAP_LIBC:-}" = musl ]; then libc=musl
elif [ -n "$glibc" ]; then libc=glibc
elif ls /lib/ld-musl-* >/dev/null 2>&1 || ldd --version 2>&1 | grep -qi musl; then libc=musl
else libc=unknown; fi
targets="$cpu-unknown-linux-musl $cpu-unknown-linux-gnu"
missing=
for tool in curl tar sha256sum python3 od; do command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"; done
if [ -n "$missing" ]; then
  if command -v apk >/dev/null 2>&1; then fail "prerequisites_missing:$missing - on Alpine: apk add bash curl ca-certificates tar coreutils python3"
  elif command -v dnf >/dev/null 2>&1; then fail "prerequisites_missing:$missing - on Fedora/RHEL: sudo dnf install -y curl ca-certificates tar coreutils python3"
  else fail "prerequisites_missing:$missing - on Ubuntu/Debian: sudo apt-get install -y curl ca-certificates tar coreutils python3"; fi
fi
# THE DOWNLOAD SCRATCH IS THE JUDGED HOME'S TOO (amendment 02/12 09:52:22Z). It is not one of the four
# writers, but with WA_INSTALL_HOME=/scratchA and HOME=/scratchB ``${HOME}/.cache`` put the bundle, the Node
# tarball and the extracted tree under a home this run does not belong to. A run that can name neither a cache
# nor a home cannot download, and says so by name instead of inventing a directory.
[ -n "${XDG_CACHE_HOME:-$install_home}" ] || fail 'home_unknown: cache: this run cannot name a cache directory or the home it belongs to (HOME, WA_INSTALL_HOME and XDG_CACHE_HOME are all empty), so nothing was downloaded'
work="${XDG_CACHE_HOME:-$install_home/.cache}/wasm-agent-bootstrap"
mkdir -p "$work"
tmp=$(mktemp -d "$work/run.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

fetch() { # URL DEST
  case "$1" in
    https://*|http://*) curl -fsSL --retry 3 --connect-timeout 20 -o "$2" "$1" ;;
    file://*) [ "${WA_LINUX_RELEASE_ALLOW_LOCAL:-0}" = 1 ] || { say "local_url_refused: $1 (set WA_LINUX_RELEASE_ALLOW_LOCAL=1 for a fixture)"; return 1; }
              cp -f -- "${1#file://}" "$2" ;;
    *) say "url_scheme_refused: $1"; return 1 ;;
  esac
}

# ---- 1. the index entry for this machine -----------------------------------------------------------
fetch "$index" "$tmp/index.json" || fail "index_unreachable: $index"
entry=$(python3 - "$tmp/index.json" $targets <<'PY'
import json,sys,re
try: doc=json.load(open(sys.argv[1]))
except Exception: print("ERR index_invalid: not JSON"); sys.exit()
if doc.get("schema")!="wasm-agent-linux-release-index" or doc.get("schema_version")!=1:
    print("ERR index_invalid: schema %r v%r is not wasm-agent-linux-release-index v1"%(doc.get("schema"),doc.get("schema_version"))); sys.exit()
# Preference order is the argument order (static musl first, then glibc-linked); newest entry per target.
for want in sys.argv[2:]:
  for r in doc.get("releases") or []:
    if r.get("target")!=want: continue
    ok=all(isinstance(r.get(k),str) and r.get(k) for k in ("tag","commit","manifest_sha256","url","node_version")) \
       and isinstance(r.get("size"),int) and re.fullmatch(r"[0-9a-f]{64}",r["manifest_sha256"]) and re.fullmatch(r"[0-9a-f]{40}",r["commit"])
    if not ok: print("ERR index_invalid: malformed entry for %s"%want); sys.exit()
    print("\t".join([want,r["tag"],r["commit"],r["manifest_sha256"],r["url"],str(r["size"]),r["node_version"]])); sys.exit()
print("ERR no_release_for_target: the index has no entry for %s"%" or ".join(sys.argv[2:]))
PY
)
case "$entry" in ERR*) fail "${entry#ERR }" ;; esac
IFS=$'\t' read -r target tag commit manifest_sha url size node_version <<< "$entry"
short=$(printf '%.12s' "$commit")
# Node: official on glibc >= 2.28 (its floor), the unofficial musl build on musl, else none - by name.
node_flavor=none; node_why=
case "$libc" in
  glibc) if [ "$(printf '%s\n%s\n' 2.28 "$glibc" | sort -t. -k1,1n -k2,2n | head -1)" = 2.28 ]; then node_flavor=official
         else node_why="glibc $glibc is older than Node's 2.28"; fi ;;
  musl)  node_flavor=musl ;;
  *)     node_why='the C library could not be identified' ;;
esac
say "detected: $cpu, libc ${libc}${glibc:+ $glibc} -> bundle $target, Node $node_flavor${node_why:+ ($node_why)}"
say "release $tag ($short) for $target"

# ---- 2. what is installed, and may this script touch it ---------------------------------------------
record="$prefix/installed.txt"
installed_commit=$(sed -n 's/^commit=//p' "$record" 2>/dev/null | head -1 || true)
installed_manifest=$(sed -n 's/^manifest_sha256=//p' "$record" 2>/dev/null | head -1 || true)
installed_via=$(sed -n 's/^via=//p' "$record" 2>/dev/null | head -1 || true)
state=fresh
if [ -e "$prefix/wa" ] || [ -f "$record" ]; then
  if [ "$installed_via" = linux-bootstrap ]; then state=update
  elif [ "$adopt" = 1 ]; then state=adopt
  else
    # A DEAD END IS A REFUSAL THAT DOES NOT SAY WHAT TO DO (amendment 01/12 23:45:36Z, jobs 5 and 6). On a
    # v0.1.2-era deploy install this said "Re-run with --adopt" without the command to run, so somebody who
    # arrived through `curl ... | sh` had no way to re-run it, and nothing said which of the two update paths
    # that node actually has. Both are named now, with the command a person can paste as they came in
    # (WA_INSTALL_INVOCATION, from scripts/install.sh; a hand-run core falls back to `bash <this file>`).
    invoked="${WA_INSTALL_INVOCATION:-bash $0}"
    fail "existing_install_not_ours: $prefix holds a wa this script did not install (${installed_via:-no record}, commit ${installed_commit:-unknown}).
This is a TREE install (deploy.sh, or a checkout): its own update path is its tree deploy - run \`wa update\` there and the sentinel builds the tree and installs it. This front door installs PUBLISHED BUNDLES, and it does not replace an install it did not make unless it is told to.
To move this node onto the published bundle channel instead, take it over:
  ⧉ ${invoked} --adopt
--adopt BACKS UP the whole prefix first - cp -a $prefix $prefix.pre-bootstrap-<UTC> - and removes nothing, then installs this release. Its --rollback afterwards restores the binary pair it replaced from $prefix/.prev (one generation); to undo the adoption itself, stop the node and put the backup back:
  ⧉ mv $prefix.pre-bootstrap-<UTC> $prefix
Or install this bundle beside the existing node and leave that node alone:
  ⧉ ${invoked} --prefix <a directory of its own>"
  fi
fi
if [ "$state" = update ] && [ "$installed_manifest" = "$manifest_sha" ] && [ -x "$prefix/wa" ]; then
  state=current
fi
say "install $prefix: $state${installed_commit:+ (installed ${installed_commit:0:12})}"

# ---- 3. download and verify (always, even when current: --check proves the published bytes) ---------
if [ "$state" != current ] || [ "$check" = 1 ]; then
  # SIGNED FIRST: the sums beside this bundle in the SAME release, signed by wa-vault's `release-signing`
  # key, verified against the keys this node already carries. The index's own `manifest_sha256` comes from
  # the repository's main branch, not from the release, and both must agree: the signed sums name the
  # bundle's sha256 and the index names its size, so a release whose bytes were swapped fails one of them.
  signed="$(mktemp -d "$work/signed.XXXXXX")" || fail 'scratch_unwritable'
  trap 'rm -rf "$tmp" "$signed"' EXIT
  release_base="${url%/*}"; release_asset="${url##*/}"
  fetch "$release_base/SHA256SUMS" "$signed/SHA256SUMS" \
    || fail "release_unsigned: $tag carries no SHA256SUMS beside $release_asset - refusing to install from a release that is not signed"
  fetch "$release_base/SHA256SUMS.sig" "$signed/SHA256SUMS.sig" \
    || fail "release_unsigned: $tag publishes no SHA256SUMS.sig - refusing to install $release_asset"
  for optional in TRUSTED-KEYS TRUSTED-KEYS.sig; do
    fetch "$release_base/$optional" "$signed/$optional" >/dev/null 2>&1 || rm -f "$signed/$optional"
  done
  wa_release_verify_sums "$signed" || fail "release_signature_invalid: the sums beside $tag do not verify against a trusted release key"
  signed_sha=$(sed -n "s|^\\([0-9a-f]\\{64\\}\\)  $release_asset\$|\\1|p" "$signed/SHA256SUMS" | head -1)
  [ -n "$signed_sha" ] || fail "release_not_listed: the signed SHA256SUMS of $tag does not name $release_asset; refusing to install it"
  say "verified: $tag is signed ($(sed -n 's/^key //p' "$signed/SHA256SUMS.sig")) and names $release_asset"
  fetch "$url" "$tmp/bundle.tar.gz" || fail "download_failed: $url"
  got=$(wc -c < "$tmp/bundle.tar.gz" | tr -d ' ')
  [ "$got" = "$size" ] || fail "download_truncated: $got bytes, the index records $size"
  got_sha=$(sha256sum "$tmp/bundle.tar.gz" | cut -d' ' -f1)
  [ "$got_sha" = "$signed_sha" ] \
    || fail "release_hash_mismatch: $release_asset is $got_sha, the signed SHA256SUMS of $tag names $signed_sha; nothing installed"
  mkdir -p "$tmp/x"
  tar -xzf "$tmp/bundle.tar.gz" -C "$tmp/x" --no-same-owner || fail 'archive_invalid'
  dirs=$(find "$tmp/x" -mindepth 1 -maxdepth 1 | wc -l)
  bundle=$(find "$tmp/x" -mindepth 1 -maxdepth 1 -type d | head -1)
  [ "$dirs" = 1 ] && [ -n "$bundle" ] || fail 'archive_layout_invalid: expected one top-level directory'
  [ -f "$bundle/bundle.manifest" ] && [ -f "$bundle/files.sha256" ] || fail 'bundle_incomplete: bundle.manifest/files.sha256 missing'
  [ "$(sha256sum "$bundle/bundle.manifest" | cut -d' ' -f1)" = "$manifest_sha" ] \
    || fail 'hash_mismatch: bundle.manifest does not match the index; nothing installed'
  mval() { sed -n "s/^$1=//p" "$bundle/bundle.manifest" | head -1; }
  [ "$(mval source_commit)" = "$commit" ] || fail 'manifest_commit_mismatch'
  [ "$(mval target_triple)" = "$target" ] || fail "manifest_target_mismatch: $(mval target_triple)"
  [ "$(sha256sum "$bundle/files.sha256" | cut -d' ' -f1)" = "$(mval files_sha256)" ] || fail 'hash_mismatch: files.sha256'
  ( cd "$bundle" && sha256sum --quiet --strict -c files.sha256 ) >/dev/null 2>&1 || fail 'hash_mismatch: a bundle member differs from files.sha256'
  listed=$(wc -l < "$bundle/files.sha256"); present=$(cd "$bundle" && find . -type f ! -name bundle.manifest ! -name files.sha256 | wc -l)
  [ "$listed" = "$present" ] || fail "bundle_unlisted_files: $present files, $listed listed"
  # THE MEMBERS THE BUNDLE NAMES (members= in bundle.manifest, written by scripts/release-linux.sh from the one list
  # WA_BUNDLE_MEMBERS). A manifest without the line is an older bundle: wa and wa-sentinel. Measured 01/12: a bundle that
  # shipped only those two left an upgraded node printing term_program_missing on every command.
  members="$(mval members)"; [ -n "$members" ] || members="wa wa-sentinel"
  for f in $members; do
    # EXACT, before any file test (Fable 01/12): a glob let 'wa-x/../../.bashrc' through, and the name becomes an
    # install path. The manifest is signed; an installer still does not trust a name it then writes to.
    [[ "$f" =~ ^wa(-[a-z0-9]+)*$ ]] || fail "bundle_member_invalid: bundle.manifest names member '$f' (a member is ^wa(-[a-z0-9]+)*$: no slash, no dot); nothing installed"
    [ -f "$bundle/$f" ] || fail "bundle_member_missing: bundle.manifest names $f and the archive does not carry it; nothing installed"
    [ "$(od -An -tx1 -j18 -N1 "$bundle/$f" | tr -d ' ')" = "$elf_machine" ] || fail "elf_machine_mismatch: $f is not built for $target"
  done
  case " $members " in *" wa "*) ;; *) fail "bundle_member_missing: bundle.manifest's members= does not name wa" ;; esac
  case " $members " in *" wa-sentinel "*) ;; *) fail "bundle_member_missing: bundle.manifest's members= does not name wa-sentinel" ;; esac
  ran=$("$bundle/wa" --version 2>&1) || fail "candidate_does_not_run: wa --version failed on this machine ($libc${glibc:+ $glibc}, bundle $target): $(printf '%s' "$ran" | head -2 | tr '\n' ' ')"
  # AND IT REPORTS ITS OWN BUILD. The index names the commit the bundle was built from; the binary knows. On
  # 18/11 a node ran a build of 8 commits that were on no landed branch under the record commit=14963b6f, so
  # the record is taken from the bytes here, and a bundle whose bytes are not the commit the index names is a
  # mislabelled release that installs nothing.
  if CANDIDATE_INFO="$(wa_build_info "$bundle/wa")"; then
    vault_usage=$("$bundle/wa" vault --help 2>&1) || fail 'candidate_vault_missing: wa vault --help failed'
    case "$vault_usage" in *'usage: wa vault <command>'*) ;; *) fail 'candidate_vault_missing: no native vault CLI' ;; esac
    candidate_commit="$(wa_build_field "$CANDIDATE_INFO" commit)"
    case "$candidate_commit" in
      ''|unknown) fail "candidate_names_no_commit: this bundle's binary cannot report its own build, so neither the record nor an ancestry check can name it; nothing was installed" ;;
    esac
    [ "${candidate_commit:0:8}" = "${commit:0:8}" ] \
      || fail "release_commit_mismatch: the index names commit ${commit:0:12} and this bundle's binary reports ${candidate_commit:0:12}; the release is mislabelled and nothing was installed"
    say "candidate reports its own build: ${candidate_commit:0:12} (tree $(wa_build_field "$CANDIDATE_INFO" tree | cut -c1-12), dirty $(wa_build_field "$CANDIDATE_INFO" dirty))"
  else
    fail "candidate_names_no_commit: wa --build-info answered nothing on this bundle's binary (a build older than the flag); a release this node cannot identify installs nothing"
  fi
  # A BUNDLE THAT DOES NOT CONTAIN WHAT IS RUNNING IS A DOWNGRADE. A release install has no checkout at all, so
  # there is no git to ask: the candidate binary carries its own ancestry (wa --contains, compiled in by
  # rust/wa-host/build.rs), and that is the one witness available. Refused by name unless the operator says
  # --force --reason <text>, which is then recorded in installed.txt.
  #
  # WHAT IS RUNNING HERE IS ASKED THE SAME WAY ON EVERY PATH (wa_running_identity, scripts/lib/install-record.sh):
  # the binary first, and the record only when the record is about THESE bytes. An earlier revision asked only
  # the binary and let "it cannot say" through, so a node whose binary predates --build-info was replaced with
  # no ancestry question at all - and "cannot tell" is refused now, not noted.
  #
  # The message below used to say "the sentinel's 'wa update <node> --rollback'" between DOUBLE quotes: in bash that
  # is a command substitution, so a refusal on this path ran 'wa update <node> --rollback' as a command and put
  # its output in the middle of the sentence. Quoted as a word now.
  RUNNING_DIR="$(dirname -- "$prefix/wa")"
  wa_running_identity "$RUNNING_DIR" || true
  RUNNING_COMMIT="$WA_RUNNING_COMMIT"; RUNNING_SOURCE="$WA_RUNNING_SOURCE"
  RUNNING_WHY="$WA_RUNNING_WHY"; RUNNING_DIRTY="$WA_RUNNING_DIRTY"
  if [ -x "$prefix/wa" ] && [ -z "$WA_RUNNING_BIN" ]; then
    RUNNING_COMMIT="$(wa_build_field "$(wa_build_info "$prefix/wa" 2>/dev/null)" commit)"
    [ "$RUNNING_COMMIT" = unknown ] && RUNNING_COMMIT=""
    [ -n "$RUNNING_COMMIT" ] && RUNNING_SOURCE=binary
  fi
  ANCESTRY_CHECKED=unknown
  if [ "$check" = 1 ]; then
    say "check only: the ancestry question needs the install; on a real run this bundle would be checked against what ${prefix} runs (${RUNNING_COMMIT:-nothing that names a commit}; ${RUNNING_WHY:-no detail})"
  elif [ "$RUNNING_SOURCE" = record_mismatch ]; then
    if [ "$force" = 1 ] && [ -n "${reason:-}" ]; then
      ANCESTRY_CHECKED=override
      say "OVERRIDE, recorded: the install record beside $prefix/wa is not these bytes (${RUNNING_WHY:-record mismatch}); going on because --force --reason says so"
      say "force_requested reason=${reason:-} by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    else
      fail "downgrade_unprovable(record_not_this_binary): $prefix/installed.txt names a sha256 that is not the running binary's, so the record says nothing about what this node runs (${RUNNING_WHY:-no detail}). Nothing was installed. Pass --force --reason <text> and the override is recorded."
    fi
  elif [ "$RUNNING_DIRTY" = true ]; then
    if [ "$force" = 1 ] && [ -n "${reason:-}" ]; then
      ANCESTRY_CHECKED=override
      say "OVERRIDE, recorded: the running binary reports dirty=true, so its bytes carry uncommitted work; going on because --force --reason says so"
      say "force_requested reason=${reason:-} by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    else
      fail "downgrade_refused(dirty_running_binary): the binary at $prefix/wa reports commit ${RUNNING_COMMIT:0:12} with dirty=true, so those bytes are a commit PLUS edits no commit contains - installing this bundle destroys them and no rollback brings them back. Nothing was installed. Commit them in that tree and rebuild, or say --force --reason <text> to lose them on purpose (recorded)."
    fi
  elif [ -z "$RUNNING_COMMIT" ]; then
    # A FIRST INSTALL MEANS NOTHING IS INSTALLED (round-3 item 1). A binary that IS here and cannot name its
    # commit - an install older than --build-info, or a record with commit= and no sha256= - used to be
    # announced as "a first install, not a downgrade" and replaced with no ancestry question at all.
    if wa_running_first_install && [ ! -e "$prefix/wa" ]; then
      say "nothing is installed at ${prefix}/wa - a first install, not a downgrade"
      ANCESTRY_CHECKED=first_install
    else
      if [ "$force" = 1 ] && [ -n "${reason:-}" ]; then
        ANCESTRY_CHECKED=override
        say "OVERRIDE, recorded: a binary is installed at ${prefix}/wa and nothing can prove which commit it is (${RUNNING_WHY:-no detail}); going on because --force --reason says so"
        say "force_requested rule=running_commit_unprovable reason=${reason} by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      else
        fail "refused(running_commit_unprovable): ${RUNNING_WHY:-the binary at ${prefix}/wa cannot name its own commit}. A binary IS installed here and nothing can show whether this bundle contains it, so installing could remove work that exists nowhere else. Nothing was installed. Make it answerable (write a record whose sha256= is the binary's: sha256sum < ${prefix}/wa), or pass --force --reason <text> and the override is recorded."
      fi
    fi
  elif [ "$RUNNING_COMMIT" != "$candidate_commit" ]; then
    wa_ancestry_verdict "" "$candidate_commit" "$RUNNING_COMMIT" "$bundle/wa"
    case $? in
      0) ANCESTRY_CHECKED=yes
         say "ancestry ok: this bundle contains the running commit ${RUNNING_COMMIT:0:12}" ;;
      1) if [ "$force" = 1 ] && [ -n "${reason:-}" ]; then
           ANCESTRY_CHECKED=override
           say "OVERRIDE, recorded: ${candidate_commit:0:12} does not contain running commit ${RUNNING_COMMIT:0:12}; going on because --force --reason says so"
           say "force_requested reason=${reason:-} by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
         else
           fail "downgrade_refused: this bundle (${candidate_commit:0:12}) does not contain the RUNNING commit ${RUNNING_COMMIT:0:12}, so installing it would remove work that is running now (${WA_ANCESTRY_WHY:-reason unknown}). Nothing was installed. To go back on purpose use the sentinel's 'wa update <node> --rollback' (it records a pin), or say --force --reason <text> and the override is recorded"
         fi ;;
      *) if [ "$force" = 1 ] && [ -n "${reason:-}" ]; then
           ANCESTRY_CHECKED=override
           say "OVERRIDE, recorded: nothing could establish whether this bundle goes backwards (${WA_ANCESTRY_WHY:-unknown}); going on because --force --reason says so"
           say "force_requested reason=${reason:-} by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
         else
           fail "refused(ancestry_unknown): nothing can establish whether this bundle goes backwards: ${WA_ANCESTRY_WHY:-the verdict answered nothing}. Nothing was installed. Make it answerable (a bundle built by the current build.rs carries its own ancestry), or say --force --reason <text> and the override is recorded."
         fi ;;
    esac
  else
    ANCESTRY_CHECKED=yes
    say "the bundle is the running commit (${RUNNING_COMMIT:0:12}): nothing to compare"
  fi
  # A release install has no checkout, so the pin's release question is answered from the commits it was given:
  # PIN_TREE stays empty and "cannot tell" is a pin that holds.
  PIN_TARGET="${candidate_commit:-}"; PIN_TREE=""
  # THE NODE'S OWN PIN. A pin in the coordinator's store gates requests made THROUGH that coordinator; an install
  # started here never reads that store, so the node keeps its own copy (written by a rollback: lua/core/
  # remote_update.lua, read by scripts/lib/node-pins.sh) and it is read before anything is replaced.
  # Only a target that IS the pinned commit, IS the awaited commit, or CONTAINS it releases the pin; anything
  # this reader cannot decide stays pinned, and the way out is named in the refusal.
  NODE_NAME="$(wa_node_name)"
  PIN_STATE=0; PIN_REPORT="$(wa_node_pin_gate "$NODE_NAME" "" "${PIN_TARGET:-}" "${PIN_TREE:-}" 2>&1)" || PIN_STATE=$?
  [ -n "$PIN_REPORT" ] && say "$PIN_REPORT"
  if [ "$PIN_STATE" != 0 ]; then
    # THE OVERRIDE THAT COULD NEVER HAPPEN. This tested the LITERAL strings "force" and "reason"
    # ([ "force" = 1 ] is false, always) and then printed ${reasonVar}, a variable that does not exist - so
    # --force --reason on a pinned node refused every time, with a message that could not say why, and there was
    # no way to install over a pin with this script at all (round-3 item 4). It reads its own variables now.
    if [ "$force" = 1 ] && [ -n "${reason:-}" ]; then
      ANCESTRY_CHECKED=override
      say "OVERRIDE, recorded: $NODE_NAME is pinned and this install does not release it; going on because --force --reason says so"
      say "force_requested rule=node_pinned reason=${reason} by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    else
      fail "node_pinned: $NODE_NAME carries an active pin, so this install was refused - a pin is a record that the node was put somewhere on purpose, and an ordinary install is exactly what undoes it (measured 18/11: three hand-made rollbacks did not survive the next one). Nothing was replaced. $(wa_pin_escape "$NODE_NAME")"
    fi
  fi
  say "verified: $(mval wa_version) - every member matches"
fi

if [ "$check" = 1 ]; then
  say "check only: would install $tag into $prefix ($state), Node v$node_version, rendezvous ${rendezvous}, service $([ $service = 1 ] && echo wa-sentinel.service || echo none)"
  exit 0
fi

# ---- 4. a running turn is not interrupted unless asked -----------------------------------------------
health=$(curl -fsS -m 3 "http://127.0.0.1:$port/health" 2>/dev/null || true)
if [ "$state" != current ] && [ -n "$health" ] && [ "$force" = 0 ] \
   && printf '%s' "$health" | grep -q '"node_state":{[^}]*"state":"busy"'; then
  fail 'node_busy: the node on this port is running a turn; re-run when idle, or --force'
fi

# ---- 5. install the files ----------------------------------------------------------------------------
mkdir -p "$prefix"
if [ "$state" = adopt ]; then
  backup="$prefix.pre-bootstrap-$(date -u +%Y%m%dT%H%M%SZ)"
  cp -a "$prefix" "$backup" && say "previous install backed up to $backup"
  # A BUNDLE INSTALL IS NOT A TREE INSTALL, and the marker that says otherwise is not decoration: wa-host reads
  # $prefix/runtime-worktree.txt at startup and refuses to serve when the tree it names is gone
  # (`runtime_worktree_unavailable`, measured 02/12 by the deploy takeover leg below). Adoption replaces the
  # bytes with a release bundle, so the marker goes - the copy in $backup keeps the tree install whole, which is
  # the way back.
  if [ -f "$prefix/runtime-worktree.txt" ]; then
    rm -f "$prefix/runtime-worktree.txt"
    say "adopted: runtime-worktree.txt removed - this node is a published bundle install now (the tree install is in $backup)"
  fi
fi
if [ "$state" != current ]; then
  if [ "$service" = 1 ] && systemctl --user is-active -q wa-sentinel.service 2>/dev/null; then
    systemctl --user stop wa-sentinel.service || true
  fi
  # The pair this install replaces, kept whole so `--rollback` restores a release rather than a file:
  # the two binaries AND the record that says which release they are. Small, bounded, one generation.
  rm -rf "$prefix/.prev" && mkdir -p "$prefix/.prev"
  for f in $members installed.txt; do
    [ -f "$prefix/$f" ] && cp -p "$prefix/$f" "$prefix/.prev/$f" 2>/dev/null || true
  done
  # kept.txt beside the pair, by the ONE keeper (scripts/lib/rollback-pair.sh): which install replaced it, so a
  # reader proves .prev belongs to THIS install, the same file a tree install's rollback/ carries (C3, Fable 03/12).
  # An older core fetched without the lib keeps the pair and no kept.txt, and the reader then names no "from".
  for kept_lib in "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)/lib/rollback-pair.sh" \
                  "$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/lib/rollback-pair.sh"; do
    [ -f "$kept_lib" ] && { . "$kept_lib"; break; }
  done
  if command -v wa_rollback_kept_record >/dev/null 2>&1; then
    [ -f "$prefix/.prev/wa" ] && wa_rollback_kept_record "$prefix/.prev" "$candidate_commit" || true
  else
    say "note: scripts/lib/rollback-pair.sh is not beside this core, so .prev carries no kept.txt"
  fi
  for f in $members; do install -m755 "$bundle/$f" "$prefix/$f.new" && mv -f "$prefix/$f.new" "$prefix/$f"; done
  for d in ui scripts; do
    rm -rf "$prefix/$d.new" "$prefix/$d.old"
    cp -r "$bundle/$d" "$prefix/$d.new"
    if [ "$d" = scripts ] && [ -d "$prefix/scripts" ]; then
      # Keep what a later sentinel deploy shipped beside the runtime (deploy.sh, lib/, jobs); refresh the runtime.
      cp -rn "$prefix/scripts/." "$prefix/scripts.new/" 2>/dev/null || true
      # Recursive, not `cp -f *`: since 11/11 the bundle's scripts/ holds a DIRECTORY (`linux/`, the installer
      # core beside install.sh), and `cp -f` on a directory fails with 'omitting directory' -> exit 1 under
      # `set -e`, which refused the whole update on every node. Caught by scripts/test-install.sh's update
      # fixture, which is why that fixture now installs a bundle shaped like the published one.
      cp -Rf "$bundle/scripts/." "$prefix/scripts.new/"
    fi
    [ -d "$prefix/$d" ] && mv "$prefix/$d" "$prefix/$d.old"
    mv "$prefix/$d.new" "$prefix/$d" && rm -rf "$prefix/$d.old"
  done
  {
    # THE RECORD IS THE INSTALLED BINARY'S OWN ANSWER (`wa --build-info`), not the index entry's claim and not
    # this script's intention. Checked against the index above, before anything was replaced.
    echo "commit=${candidate_commit}"
    echo "branch=main"
    if RECORD_INFO="$(wa_build_info "$prefix/wa")"; then
      echo "tree=$(wa_build_field "$RECORD_INFO" tree)"
      echo "dirty=$(wa_build_field "$RECORD_INFO" dirty)"
      echo "build_info=yes"
      echo "contains_commits=$(wa_build_field "$RECORD_INFO" ancestors)"
    else
      echo "tree=$(wa_build_field "$CANDIDATE_INFO" tree)"
      echo "dirty=$(wa_build_field "$CANDIDATE_INFO" dirty)"
      echo "build_info=staged"
      echo "contains_commits=$(wa_build_field "$CANDIDATE_INFO" ancestors)"
    fi
    echo "sha256=$(sha256sum "$prefix/wa" | cut -d' ' -f1)"
    echo "sentinel_sha256=$(sha256sum "$prefix/wa-sentinel" | cut -d' ' -f1)"
    echo "members=$members"
    for f in $members; do
      case "$f" in wa|wa-sentinel) ;; *) echo "$f-sha256=$(sha256sum "$prefix/$f" | cut -d' ' -f1)" ;; esac
    done
    echo "release=$tag"
    echo "source_commit=$commit"
    echo "ancestry_checked=${ANCESTRY_CHECKED:-no}"
    echo "manifest_sha256=$manifest_sha"
    echo "target=$target"
    echo "install_dir=$prefix"
    echo "source_provenance=release-bundle"
    echo "via=linux-bootstrap"
    # The updater that ships WITH the bundle (scripts/install.sh, pinned by files.sha256 like every other
    # member). `wa update` runs this neighbour of the binary, so an update needs no checkout, no clone and
    # no toolchain - install and update are one command, and the command is the bytes the bundle carried.
    if [ -f "$prefix/scripts/install.sh" ]; then echo 'updater=scripts/install.sh'; fi
    echo "at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$record.tmp" && mv -f "$record.tmp" "$record"
  say "installed $tag into $prefix"
fi

# ---- 6. Node for the MCP runtime (web search/read, mail, WhatsApp bridges) ---------------------------
node_dir="$prefix/node"
# THE NODE RUNTIME IS THE JUDGED HOME'S, NOT $HOME'S (amendment 02/12 09:52:22Z): with
# WA_INSTALL_HOME=/scratchA and HOME=/scratchB a fallback to ``$HOME/.wasm-agent/node`` would put 30 MB of Node
# into the home this run does not belong to - the same door the four writers just closed.
if [ -e "$node_dir" ] && [ ! -d "$node_dir" ]; then
  [ -n "$data_home" ] || fail "home_unknown: node: $node_dir is not a directory and this run cannot name the home it belongs to (HOME and WA_INSTALL_HOME are both empty), so the Node runtime was not installed there"
  node_dir="$data_home/.wasm-agent/node"
fi
if [ "$node_flavor" = musl ] && [ "$("$node_dir/bin/node" --version 2>/dev/null)" != "v$node_version" ] \
   && ! for f in /usr/lib/libstdc++.so.6* /lib/libstdc++.so.6* /usr/local/lib/libstdc++.so.6*; do [ -e "$f" ] && break; done; then
  node_flavor=none; node_why='the musl Node build needs libstdc++ (Alpine: apk add libstdc++), then re-run'
fi
if [ "$node_flavor" = none ]; then
  say "node_runtime_skipped: $node_why - the node runs; MCP connectors (web, mail, WhatsApp) are unavailable"
elif [ "$("$node_dir/bin/node" --version 2>/dev/null)" != "v$node_version" ]; then
  if [ "$node_flavor" = musl ]; then base="https://unofficial-builds.nodejs.org/download/release/v$node_version"; archive="node-v$node_version-linux-$narch-musl.tar.gz"
  else base="https://nodejs.org/dist/v$node_version"; archive="node-v$node_version-linux-$narch.tar.gz"; fi
  say "installing Node v$node_version ($node_flavor, SHASUMS256-verified) into $node_dir"
  fetch "$base/$archive" "$tmp/$archive" || fail "node_download_failed: $base/$archive"
  fetch "$base/SHASUMS256.txt" "$tmp/SHASUMS256.txt" || fail 'node_shasums_unreachable'
  expected=$(awk -v f="$archive" '$2==f {print $1}' "$tmp/SHASUMS256.txt")
  [ -n "$expected" ] && [ "$expected" = "$(sha256sum "$tmp/$archive" | cut -d' ' -f1)" ] || fail 'node_hash_mismatch: not installed'
  rm -rf "$node_dir.new" && mkdir -p "$node_dir.new" && tar -xzf "$tmp/$archive" -C "$node_dir.new" --strip-components=1 \
    && rm -rf "$node_dir" && mv "$node_dir.new" "$node_dir" || fail 'node_install_failed'
  "$node_dir/bin/node" --version >/dev/null 2>&1 || fail "node_does_not_run: $("$node_dir/bin/node" --version 2>&1 | head -1)"
fi

# ---- 7. configuration keys this script owns (written only when absent; nothing secret) ---------------
# BUILT FROM THE VARIABLE THE GUARD JUDGED (amendment 02/12 09:52:22Z): env_writes was decided against
# $data_home, so this path is $data_home's. ``${WASM_AGENT_HOME:-$HOME}`` let WA_INSTALL_HOME=/scratchA with
# HOME=/scratchB pass the guard and write the env file into the home the run does not belong to.
config="$data_home/.wasm-agent"
env_file="$config/env"
if [ "$env_writes" = 1 ]; then
  mkdir -p "$config" && chmod 700 "$config"
  touch "$env_file" && chmod 600 "$env_file"
  set_key() { grep -q "^$1=" "$env_file" || { printf '%s=%s\n' "$1" "$2" >> "$env_file"; say "config: $1 set"; }; }
  [ "$rendezvous" = none ] || set_key WASM_AGENT_RENDEZVOUS "$rendezvous"
  [ -n "$masters" ] && set_key WASM_AGENT_TRUSTED_MASTERS "$masters"
  [ "$node_flavor" = none ] || set_key WA_NODE "$node_dir/bin/node"
else
  foreign_prefix env "$env_file"
fi

# ---- 8. the supervisor -------------------------------------------------------------------------------
# THE UNIT IS THE HOME'S, TOO. `--no-service` was the only thing standing between an install and the operator's
# live wa-sentinel.service; a prefix outside the home is the second, and it refuses by name instead of writing a
# unit that names a directory this home does not own.
if [ "$service" = 1 ] && [ "$unit_writes" != 1 ]; then
  if [ "$home_writes" = 1 ]; then
    say "foreign_prefix: unit: the install prefix $prefix is under the home $install_home, but the unit directory ${config_home%/}/systemd/user is not, so no unit was written there"
  else
    foreign_prefix unit "${config_home%/}/systemd/user/wa-sentinel.service"
  fi
elif [ "$service" = 1 ]; then
  # The preflight (0b) already decided this, before the first write. This is the second look, and it degrades the
  # same way: a user manager that disappeared between the two must not turn a written prefix into a failed install.
  if ! command -v systemctl >/dev/null 2>&1 || ! systemctl --user show-environment >/dev/null 2>&1; then
    service=0; service_why="the systemd --user session went away after the preflight"
    say "service=not-configured: $service_why"
  fi
fi
if [ "$service" = 1 ] && [ "$unit_writes" = 1 ]; then
  # THE DIRECTORY THE GUARD JUDGED ($config_home), not $HOME's: unit_writes already required this path to be
  # under $install_home, so this is the one directory this run may write (amendment 02/12 09:52:22Z).
  unit_dir="${config_home%/}/systemd/user"
  mkdir -p "$unit_dir"
  cat > "$unit_dir/wa-sentinel.service.new" <<UNIT
# Written by wasm-agent (scripts/lib/sentinel-unit.sh and scripts/linux/bootstrap.sh write the same text).
# The sentinel (autostart) starts and supervises wa serve.
[Unit]
Description=wasm-agent sentinel (starts, restarts and upgrades the node from outside)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$prefix/wa-sentinel watch
Restart=always
RestartSec=5
WorkingDirectory=$prefix
EnvironmentFile=-$env_file
Environment=WA_INSTALL_DIR=$prefix
Environment=WA_SENTINEL_AUTOSTART=1
Environment=WA_SENTINEL_SUPERVISOR=user:wa-sentinel.service
Environment=WA_SENTINEL_SCRIPTS=$prefix/scripts
Environment=WA_SENTINEL_WAKE_BUDGET=6
Environment=WASM_AGENT_PORT=$port
Environment=WASM_AGENT_CLIENT_PORT=$cport
Environment=PATH=$prefix:$node_dir/bin:/usr/local/bin:/usr/bin:/bin

[Install]
WantedBy=default.target
UNIT
  mv -f "$unit_dir/wa-sentinel.service.new" "$unit_dir/wa-sentinel.service"
  systemctl --user daemon-reload
  systemctl --user enable -q wa-sentinel.service
  systemctl --user restart wa-sentinel.service
  if [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
    loginctl enable-linger "$(id -un)" 2>/dev/null \
      || say "to keep the node running after logout and across reboots, run once: sudo loginctl enable-linger $(id -un)"
  fi
  say 'waiting for the node to answer'
  for _ in $(seq 1 60); do curl -fsS -m 2 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break; sleep 1; done
fi

# ---- 9. status and the next step -------------------------------------------------------------------
echo
# IS THE NODE THAT ANSWERS **THIS** INSTALL? (mission installer-writes-only-its-own-home, 02/12). This asked
# curl for /health and printed "node up" for ANY process on the port. On 01/12 (avell) a scratch install that
# started no node was told "node up on 127.0.0.1:8799" because the operator's OWN live node was there - the
# message an install prints about itself was an answer about somebody else's node, on a port that happens to be
# the default. A health answer is not an identity; the identity is the process: the pid that holds the LISTEN
# socket on this port, and what /proc/<pid>/exe points at. Only a process running <prefix>/wa is this install's
# node. A listener whose owner cannot be read is "cannot tell", and cannot tell is never "node up".
listener_pid() { # <port> -> the pid holding its LISTEN socket on stdout; nothing when no process does
  local port=$1 hex inode table pid
  hex=$(printf '%04X' "$port" 2>/dev/null) || return 0
  for table in /proc/net/tcp /proc/net/tcp6; do
    [ -r "$table" ] || continue
    inode=$(awk -v want=":$hex" '$2 ~ want "$" && $4 == "0A" { print $10; exit }' "$table" 2>/dev/null)
    [ -n "$inode" ] && break
  done
  [ -n "$inode" ] || return 0
  for pid in /proc/[0-9]*; do
    if ls -l "$pid/fd" 2>/dev/null | grep -qF "socket:[$inode]"; then printf '%s\n' "${pid#/proc/}"; return 0; fi
  done
}
node_answers=0
curl -fsS -m 3 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && node_answers=1
listening_pid="$(listener_pid "$port")"
listening_exe=""
# THE KERNEL TARGET IS READ LITERALLY. A plain readlink keeps the " (deleted)" suffix an in-place update
# leaves behind; a canonicalizing -f would have to resolve a name that no longer exists, so it is the wrong reader
# on this side. The prefix side keeps -f, so a symlinked prefix is compared as the path the kernel would name.
if [ -n "$listening_pid" ]; then listening_exe=$(readlink "/proc/$listening_pid/exe" 2>/dev/null || true); fi
# AN UPDATE REPLACES THE FILE THE RUNNING NODE WAS STARTED FROM, and the kernel then names that node's exe
# `<path> (deleted)`. Read as a path, that is the same node: the marker is the kernel's word for "replaced under
# me", not an identity - and without reading it, the update that installed this bundle would report its OWN live
# node as somebody else's, on exactly the run that replaced the binary (measured on this node: cp over a running
# binary turns readlink /proc/<pid>/exe into "<path> (deleted)"). The line says the process predates the update,
# because it does: the bytes it is running are the previous ones.
node_replaced=0
case "$listening_exe" in
  *" (deleted)") listening_exe="${listening_exe% (deleted)}"; node_replaced=1 ;;
esac
prefix_exe=$(readlink -f "$prefix/wa" 2>/dev/null || printf '%s' "$prefix/wa")
if [ -n "$listening_pid" ] && [ "$listening_exe" = "$prefix_exe" ]; then
  if [ "$node_answers" = 1 ] && [ "$node_replaced" = 1 ]; then
    say "node up on 127.0.0.1:$port (UI) / $cport (client bridge) - $("$prefix/wa" --version 2>/dev/null | head -1) (pid $listening_pid; started before this update replaced $prefix/wa, so it runs the previous bytes until it restarts)"
  elif [ "$node_answers" = 1 ]; then
    say "node up on 127.0.0.1:$port (UI) / $cport (client bridge) - $("$prefix/wa" --version 2>/dev/null | head -1) (pid $listening_pid)"
  else
    say "this install's node is listening on 127.0.0.1:$port (pid $listening_pid) but has not answered /health yet - check: $prefix/wa-sentinel status"
  fi
elif [ -n "$listening_pid" ]; then
  # SOMEBODY ELSE'S NODE. Name it, and do not claim a status this install does not have.
  say "node_not_ours: port $port is answered by pid $listening_pid, which runs ${listening_exe:-something this user cannot read}, not $prefix/wa - this install is NOT running there"
  say "start it on a free port: ⧉ WA_SENTINEL_AUTOSTART=1 WA_INSTALL_DIR=$prefix WASM_AGENT_PORT=$port WASM_AGENT_CLIENT_PORT=$cport $prefix/wa-sentinel start"
elif [ "$node_answers" = 1 ]; then
  # A health answer with no listener this user can see: a socket in another user's process, or /proc without
  # the tables this check reads. Unknown is not yes.
  say "node_unverified: 127.0.0.1:$port answers /health, but no listening process of this user owns that port, so this install cannot say the node there is its own"
elif [ "$service" = 1 ]; then
  say "node not answering yet - check: $prefix/wa-sentinel status ; journalctl --user -u wa-sentinel"
else
  # THE STATE, NAMED, IN A FENCE A PERSON CAN COPY (amendment 02/12 00:00:31Z, jobs 8 and 9): the binaries are in
  # place, the service is not, and the one command that finishes it is here - not in a paragraph above.
  say "service=not-configured: ${service_why:-no service was asked for (--no-service)}"
  say "installed (no service): the binaries and the record are in place; this node is NOT supervised yet"
  say "  ⧉ WA_SENTINEL_AUTOSTART=1 WA_INSTALL_DIR=$prefix WASM_AGENT_PORT=$port WASM_AGENT_CLIENT_PORT=$cport $prefix/wa-sentinel start"
fi
# ---- 6. `wa` on PATH -------------------------------------------------------------------------------
# A child cannot change the shell it was started from, but it can make every LATER shell find `wa`: the
# install dir goes into the startup files this user actually has, once, behind a guard that is a no-op
# when it is already there. On a clean Ubuntu `~/.profile` already provides ~/.local/bin; a minimal image
# or a --prefix elsewhere does not, and 'wa: command not found' right after 'node up' is a bad hand-off
# (31/10: the aarch64 Nextcloud host installed, ran, and then could not find its own `wa`).
path_marker='# wasm-agent: `wa` lives in'
add_path_block() { # FILE -> 0 wrote the line, 1 already mentions $prefix, 2 could not write
  local f=$1
  grep -qF -- "$prefix" "$f" && return 1
  { printf '\n%s %s (added by scripts/linux/bootstrap.sh)\n' "$path_marker" "$prefix"
    printf 'case ":$PATH:" in *":%s:"*) ;; *) PATH="%s:$PATH"; export PATH ;; esac\n' "$prefix" "$prefix"
  } >> "$f" 2>/dev/null || return 2
}
case ":$PATH:" in *":$prefix:"*) on_path=1 ;; *) on_path=0 ;; esac
if [ "$on_path" = 0 ] && [ "$home_writes" != 1 ]; then
  if [ -n "$install_home" ]; then
    foreign_prefix dotfiles "$install_home/.profile, $install_home/.bashrc and $install_home/.zshrc"
  else
    foreign_prefix dotfiles 'the shell startup files (~/.profile, ~/.bashrc, ~/.zshrc)'
  fi
elif [ "$on_path" = 0 ]; then
  # THE FILES THE GUARD JUDGED ($install_home), not $HOME's (amendment 02/12 09:52:22Z): home_writes=1 here,
  # so $install_home is non-empty and is the home this run belongs to - $HOME may be another one entirely.
  path_added=
  [ -f "$install_home/.profile" ] || : > "$install_home/.profile" 2>/dev/null || true
  for f in "$install_home/.profile" "$install_home/.bashrc" "$install_home/.zshrc"; do
    [ -f "$f" ] || continue
    if add_path_block "$f"; then path_added="$path_added ${f/#$install_home/~}"; fi
  done
  if [ -n "$path_added" ]; then say "PATH: added $prefix to$path_added - new shells run wa"; fi
  say "note: this shell started before the install - for now: export PATH=\"$prefix:\$PATH\""
fi

# A node that carries the bundled updater updates itself; one that does not is told the truth about how.
if [ -f "$prefix/scripts/install.sh" ]; then
  UPDATE_HINT="$prefix/scripts/install.sh --update   (or: wa update)"
else
  UPDATE_HINT="paste the same install line again."
fi
node_id=$("$prefix/wa" node 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("node_id",""))' 2>/dev/null || true)
cat <<NEXT

  Next steps
  1. Model credentials:   $prefix/wa paths      (put your provider key in $env_file)
  2. This node's id:      ${node_id:-run: $prefix/wa node}
  3. Join the fleet as a standalone peer (registry: ${rendezvous}):
       - it announces itself to the rendezvous on start (WASM_AGENT_RENDEZVOUS in $env_file);
       - pin the masters that may drive it: add WASM_AGENT_TRUSTED_MASTERS=<master node id>[,...]
         to $env_file, then: systemctl --user restart wa-sentinel
         (unset, the rendezvous's network admins are the authority - docs/RENDEZVOUS.md, Guest nodes);
       - from a master: the nodes tool lists it; remote {node:"<name>", capability:"ls", path:"/"} reaches it.
  4. Update later: ${UPDATE_HINT:-paste the same install line again.}
NEXT

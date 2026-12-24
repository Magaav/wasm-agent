#!/bin/sh
# wasm-agent: ONE command installs a node, and the same command updates it.
#
#   curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --join https://rendezvous.colmeio.com
#   curl -fsSL .../install.sh | sh -s -- --check          # resolve and verify; change nothing
#
# WHAT THIS FILE IS, AND WHAT IT IS NOT. It is the FRONT DOOR: it says which platform this is, which
# release channel that platform has, fetches that channel's installer core at ONE reviewed path, and
# hands every option to it. It is not a second installer. The core is the reviewed script that already
# owns the verifying install (`scripts/linux/bootstrap.sh`: index entry -> size -> sha256(bundle.manifest)
# -> manifest commit/target -> sha256(files.sha256) -> every member -> ELF machine -> run the candidate
# -> install -> record). This file adds no second copy of that chain to drift away from it.
#
# WHY A FRONT DOOR AT ALL. Measured 11/11: bringing up a Linux node by hand took ~5 steps and ~40 min
# (apt toolchain, rustup, clone, provision the code-mode assets, prepare, cold release build), because the
# old `scripts/install.sh` installed an SSH wrapper that talks to somebody else's node - it never
# installed a node. The published bundle channel (`releases/index-linux.json` + a prebuilt bundle: no
# compiler, no clone) existed, but reaching it needed a git clone launcher. This is the one line a new
# machine needs: no git, no cargo, no checkout, no toolchain - only `curl` + `tar` + `sha256sum` +
# `python3`, which are checked and named before anything is downloaded.
#
# THE CHANNELS, because "install from GitHub" is only true where a channel is published:
#
#   Linux (glibc or musl, x86_64 or aarch64)  releases/index-linux.json -> scripts/linux/bootstrap.sh
#   Android / Termux (aarch64)                releases/index.json        -> scripts/termux/bootstrap.sh
#   macOS                                     NO published bundle yet; says so, and what to run instead
#   Windows                                   GitHub Latest client via native PowerShell
#
# A platform with no published bundle is a NAMED REFUSAL here, before anything is downloaded - never a
# failed download of an asset that was never published.
#
# THE PIN. The index entry that names the bundle also names the commit it was built from, and the core is
# fetched from THAT commit, not from `main`: the installer a node runs is the installer of the release it
# is installing. When the entry carries `installer_sha256` the fetched core is checked against it and a
# mismatch installs nothing (`installer_hash_mismatch`). Entries published before that field existed are
# still installable; the front door then prints `installer_pin=absent` and the commit it fetched from,
# rather than pretending to a check it did not make.
#
# AFTER THE INSTALL, `wa update` IS THIS FILE. A release bundle carries `scripts/install.sh` (these bytes,
# pinned by the bundle's own files.sha256) and the core installs it into `<prefix>/scripts/`, so a node
# updates with no checkout and no clone: `wa update` runs the neighbour of its own binary. Install and
# update are one path because they are one command here; `--update` is the default action, spelled out so
# an operator can say what they mean.
#
# Options (after `sh -s --`):
#   --check                 resolve the channel and verify the published bundle; install nothing
#   --update                install the newest published bundle (the default; identical path)
#   --rollback              put back the binary pair the last install replaced (Linux; named refusal when
#                           there is no recorded previous release)
#   --join URL|none         announce this node to a fleet registry (Linux: WASM_AGENT_RENDEZVOUS). `none`
#                           keeps it standalone. This is the FLEET JOIN, not a binding: binding operators
#                           to a device is an interactive consent (`wa bind <fabric-url>`, type BIND), and
#                           an installer must never type consent on the operator's behalf.
#   --prefix DIR            install directory (default ~/.local/bin; Linux only)
#   --port N                node UI port (default 8799; Linux only)
#   --client-port N         client bridge port (default 8800; Linux only)
#   --no-service            do not install or touch the systemd --user unit (Linux only)
#   --adopt                 replace an install this channel did not make (backed up first; Linux only)
#   --force                 install even while the node reports a running turn (Linux only)
#   --trusted-masters IDS   node ids allowed to act as master on this node (Linux only)
#   --ref REF               ref the core is fetched from (default main; WA_INSTALL_REF overrides)
#   --base URL              repository endpoint the core is fetched from, without the ref (default
#                           https://raw.githubusercontent.com/Magaav/wasm-agent; WA_INSTALL_BASE
#                           overrides; `file://` needs WA_INSTALL_ALLOW_LOCAL=1)
#   --repo DIR              use the core from this checkout instead of the network (dev/test path)
#   -h, --help              this text
#
# Knobs: WA_INSTALL_BASE, WA_INSTALL_REF, WA_INSTALL_DIR, WA_INSTALL_ALLOW_LOCAL=1 (file:// fixtures),
# WA_OFFLINE=1 (never touch the network; the core must then come from --repo).
#
# Exit codes: 0 done or nothing to do; 2 usage/unknown option; 1 a named refusal (the core's own word is
# printed as the core printed it). Client files may already be installed on a late failure.
# Node installs also check the local vault. Save the recovery code offline in a private terminal.
set -eu
WA_INSTALL_FRONT_DOOR=1

# THE NODE PIN, and its one home. The MCP runtime (web_search/web_read, mail, the WhatsApp bridges) runs on
# Node; the installer core downloads exactly this version for the node it installs, the publisher stamps it
# into the bundle manifest and the index entry (`scripts/release-linux.sh`), and the toolchain provisioner
# installs it (`scripts/lib/build-requirements.sh`). Both read THIS line, which is why it is still here after
# this file stopped downloading Node itself: two answers to "the Node we ship" is how a node ends up running
# a runtime nobody tested.
NODE_VERSION="24.22.1"

REPO_SLUG="Magaav/wasm-agent"
BASE="${WA_INSTALL_BASE:-https://raw.githubusercontent.com/$REPO_SLUG}"
# THE INDEX THIS UPDATER READ, AND THE ONE THE CORE MUST BE TOLD (mission release-node-updates, cut
# condition 1). Empty means "the core own default" - the public index - which is what a plain install wants;
# WA_INSTALL_INDEX names one explicitly, and the linux channel below fills it in with the index it just read.
INSTALL_INDEX="${WA_INSTALL_INDEX:-}"
REF="${WA_INSTALL_REF:-main}"
# THE PREFIX IS RESOLVED AFTER THE ARGUMENTS, NOT HERE: --prefix and an empty HOME both decide it, and under
# `set -eu` the old `${WA_INSTALL_DIR:-$HOME/.local/bin}` turned an unset HOME into the shell error
# "HOME: unbound variable" - a refusal nobody can act on, from a line that had not decided anything yet.
PREFIX_DIR="${WA_INSTALL_DIR:-}"
PORT=8799; CLIENT_PORT=8800; NO_SERVICE=0
REPO_DIR="${WA_INSTALL_REPO:-}"
ACTION=install
JOIN=
JOIN_GIVEN=0
ROLLBACK=0
CORE_ARGS=
CORE_REF=
WANT_PIN=absent

say()  { printf 'install: %s\n' "$*"; }
die()  { printf 'install: %s\n' "$*" >&2; exit 1; }
usage() {
  cat <<'TEXT'
wasm-agent installer - one command, then the same command to update.

  curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh | sh
  curl -fsSL .../install.sh | sh -s -- --join https://rendezvous.colmeio.com

  --check                 resolve the channel and verify the published bundle; install nothing
  --update                install the newest published bundle (the default)
  --rollback              put back the binary pair the last install replaced (Linux)
  --join URL|none         announce this node to a fleet registry / keep it standalone (Linux)
  --prefix DIR            install directory (default ~/.local/bin; Linux)
  --port N                node UI port (default 8799; Linux)
  --client-port N         client bridge port (default 8800; Linux)
  --no-service            do not install or touch the systemd --user unit (Linux)
  --adopt                 replace an install this channel did not make (backed up first; Linux)
  --force                 install even while the node reports a running turn (Linux)
  --trusted-masters IDS   node ids allowed to act as master on this node (Linux)
  --ref REF               ref the core is fetched from (default main)
  --base URL              repository endpoint, without the ref
  --repo DIR              use the core from this checkout instead of the network
  -h, --help              this text
TEXT
}

# One argument per line, so a value containing a space (a path) survives: the list is split on newline only.
push() {
  if [ -z "$CORE_ARGS" ]; then CORE_ARGS="$1"; else CORE_ARGS="$CORE_ARGS
$1"; fi
}
need_value() { [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1_value_required"; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check) ACTION=check; shift ;;
    --update) ACTION=install; shift ;;
    --rollback) ROLLBACK=1; shift ;;
    --join) need_value --join "$@"; JOIN="$2"; JOIN_GIVEN=1; shift 2 ;;
    --join=*) JOIN="${1#--join=}"; JOIN_GIVEN=1; shift ;;
    --rendezvous) need_value --rendezvous "$@"; JOIN="$2"; JOIN_GIVEN=1; shift 2 ;;
    --prefix) need_value --prefix "$@"; PREFIX_DIR="$2"; shift 2 ;;
    --prefix=*) PREFIX_DIR="${1#--prefix=}"; shift ;;
    --port) need_value --port "$@"; PORT="$2"; push "$1"; push "$2"; shift 2 ;;
    --client-port) need_value --client-port "$@"; CLIENT_PORT="$2"; push "$1"; push "$2"; shift 2 ;;
    --trusted-masters) need_value "$1" "$@"; push "$1"; push "$2"; shift 2 ;;
    --no-service) NO_SERVICE=1; push "$1"; shift ;;
    --adopt|--force) push "$1"; shift ;;
    --ref) need_value --ref "$@"; REF="$2"; shift 2 ;;
    --base) need_value --base "$@"; BASE="${2%/}"; shift 2 ;;
    --base=*) BASE="${1#--base=}"; BASE="${BASE%/}"; shift ;;
    --repo) need_value --repo "$@"; REPO_DIR="$2"; shift 2 ;;
    --repo=*) REPO_DIR="${1#--repo=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown_option: $1 (see --help)" ;;
  esac
done
# A RUN THAT CANNOT NAME ITS HOME DOES NOT GUESS A PREFIX (mission installer-writes-only-its-own-home, 02/12).
# With no --prefix the home is the only place wa can go, and an empty home would name /.local/bin - a path in the
# root directory - so this refuses by name, before the download and before any write.
if [ -z "$PREFIX_DIR" ]; then
  [ -n "${HOME:-}" ] || die 'home_unknown: HOME is empty, so this run cannot say which home it belongs to or where wa goes; set HOME, or pass --prefix DIR (with WA_INSTALL_HOME=<the home it belongs to>)'
  PREFIX_DIR="$HOME/.local/bin"
fi
case "$PREFIX_DIR" in /*) ;; *) die "prefix_not_absolute: $PREFIX_DIR" ;; esac

# ONE HOME FOR THE ONE WRITER THIS SCRIPT OWNS (mission installer-writes-only-its-own-home, 02/12). The core
# writes the sentinel unit, the env file and the shell startup files; THIS script writes the user's FONTS
# (`wa setup fonts`, below). All four belong to the home the install lives in - so the rule is stated here in
# the same words as in scripts/linux/bootstrap.sh, and a prefix outside this home gets no font written into it.
# In the 01/12 incident the fonts went into the operator's real ~/.local/share/fonts, from a scratch install
# started in a transient user unit whose HOME was the passwd home.
install_home="${WA_INSTALL_HOME:-${HOME:-}}"
install_home="${install_home%/}"
# AND THE CORE IS HANDED THAT ONE HOME, NOT ASKED TO GUESS IT AGAIN (job 1: resolved once, then carried). The core
# reads WA_INSTALL_HOME first (scripts/linux/bootstrap.sh), so the home this front door judged the prefix against
# and the home the core writes cannot drift apart - which is how a shell run and the unit it started could each be
# sure of a different home on 01/12.
export WA_INSTALL_HOME="$install_home"
# THE FONTS ARE NOT WRITTEN BY THIS SHELL, AND THEIR HOME IS NOT ALWAYS THIS SHELL'S HOME: 'wa setup fonts'
# resolves the USER font directory from WA_HOME_BEFORE_OVERRIDE first (lua/core/font_setup.lua user_home(), set by
# rust/wa-host when it rewrites HOME to WASM_AGENT_HOME), so a run started from a node-spawned shell - HOME a
# scratch dir, the override the operator's real home - passes a guard that compares the prefix with $HOME and
# still writes the real ~/.local/share/fonts. The guard compares the prefix with the home the WRITER will use;
# that is the only comparison that can be true. Fonts are the one writer here, so home_writes is the only flag.
font_home="${WA_HOME_BEFORE_OVERRIDE:-$install_home}"
font_home="${font_home%/}"
# AND THE UNIT THIS SCRIPT ASKS ABOUT IS THE JUDGED HOME'S (amendment 02/12 09:52:22Z): bootstrap decided
# whether to write a unit against ``${XDG_CONFIG_HOME:-$install_home/.config}``, so unit_configured must ask the
# same directory. It asked $HOME's, and with WA_INSTALL_HOME=/scratchA and HOME=/scratchB it reported "the
# service is NOT configured" about a unit sitting in /scratchA - or the reverse.
unit_config_home="${XDG_CONFIG_HOME:-$install_home/.config}"
unit_config_home="${unit_config_home%/}"
home_writes=0
if [ -n "$font_home" ]; then
  case "$PREFIX_DIR/" in
    "$font_home"/*|"$font_home/") home_writes=1 ;;
  esac
fi

# WHAT THE PREFIX HOLDS NOW (amendment 02/12 00:00:31Z, job 9). THIS SCRIPT MAY NOT SAY "nothing was installed"
# after the core has written: on 01/12 a container run replaced the whole install and then failed on
# systemd_user_unavailable, and the last line said "nothing was installed" about a prefix that had just been
# rewritten. The state is read from the files this channel itself writes - the record, the backup --adopt makes,
# and the pair --rollback restores - and it is printed on the way out, every way out.
prefix_record() { sed -n "s/^$1=//p" "$PREFIX_DIR/installed.txt" 2>/dev/null | head -1; }
prefix_backup() { ls -d "$PREFIX_DIR".pre-bootstrap-* 2>/dev/null | tail -1; }
unit_configured() { [ -f "$unit_config_home/systemd/user/wa-sentinel.service" ]; }
prefix_state() { # stdout: one paragraph, always true
  local release via backup
  if [ -f "$PREFIX_DIR/installed.txt" ]; then
    release="$(prefix_record release)"; via="$(prefix_record via)"
    say "prefix: $PREFIX_DIR holds ${release:-a release its record does not name} (via ${via:-no via=}) - the core wrote it"
  elif [ -e "$PREFIX_DIR/wa" ]; then
    say "prefix: $PREFIX_DIR holds a wa with no install record"
  else
    say "prefix: $PREFIX_DIR is empty - nothing was written there"
  fi
  backup="$(prefix_backup)"
  [ -n "$backup" ] && say "backup: $backup (the install --adopt replaced, whole)"
  [ -d "$PREFIX_DIR/.prev" ] && say "the pair this install replaced is in $PREFIX_DIR/.prev (--rollback puts it back)"
  return 0
}

# ---- 1. what is this machine ---------------------------------------------------------------------
# `uname` is taken from PATH (not a hardcoded command) because the platform matrix is tested by putting
# fixture answers on PATH (scripts/test-install.sh) - the only way to prove the mapping on one host.
os=$(uname -s 2>/dev/null || echo unknown)
arch=$(uname -m 2>/dev/null || echo unknown)
termux=0
case "${PREFIX:-}" in *com.termux*) termux=1 ;; esac
case "$os" in
  Linux) os=linux ;;
  Android) os=android; termux=1 ;;
  Darwin) os=macos ;;
  MSYS*|MINGW*|CYGWIN*) os=windows ;;
esac
# `if`, not `[ ... ] && os=android`: this file runs under `set -e`, and a false test as the last status of a
# statement is how an installer exits silently instead of continuing.
if [ "$termux" = 1 ]; then os=android; fi
case "$arch" in
  x86_64|amd64) arch=x86_64 ;;
  aarch64|arm64) arch=aarch64 ;;
esac

case "$os" in
  linux) CORE_PATH=scripts/linux/bootstrap.sh; CHANNEL='linux bundle (releases/index-linux.json)' ;;
  android) [ "$arch" = aarch64 ] || die "arch_unsupported: Android $arch (arm64 only)"
           CORE_PATH=scripts/termux/bootstrap.sh; CHANNEL='Termux preview (the phone updater track)' ;;
  macos) die "no_published_bundle_for_macos: the release channel publishes Linux (static musl and glibc, x86_64 and aarch64) and Android/Termux bundles; there is no Apple bundle to download and this installer will not build one.
This Mac can still run a node - build it here, which needs Rust and a checkout:
  git clone https://github.com/$REPO_SLUG.git ~/wasm-agent && bash ~/wasm-agent/scripts/deploy.sh
Then this same command installs published bundles from that checkout: bash scripts/install.sh --repo ~/wasm-agent" ;;
  windows)
    # MSYS/Cygwin must not enter the Linux channel or the legacy SSH provisioner.
    [ "$arch" = x86_64 ] || die "arch_unsupported: Windows $arch"
    [ "${WA_OFFLINE:-0}" = 0 ] || die 'offline: Windows needs GitHub Latest'
    [ "$ACTION:$JOIN_GIVEN:$ROLLBACK:$CORE_ARGS:$PREFIX_DIR" = "install:0:0::$HOME/.local/bin" ] ||
      die 'windows_option_unsupported: use the default command for the GitHub Latest guest'
    command -v powershell.exe >/dev/null 2>&1 || die 'powershell_required: irm https://raw.githubusercontent.com/Magaav/wasm-agent/main/w | iex'
    exec powershell.exe -NoProfile -Command 'irm https://raw.githubusercontent.com/Magaav/wasm-agent/main/w | iex' ;;
  *) die "os_unsupported: $(uname -s 2>/dev/null || echo unknown) (published channels: Linux, Android/Termux, and Windows via PowerShell)" ;;
esac
case "$arch" in
  x86_64|aarch64) ;;
  *) die "arch_unsupported: $arch (published: x86_64, aarch64)" ;;
esac

# ---- 2. the prerequisites the core needs, named before anything is downloaded ---------------------
missing=
if [ -z "$REPO_DIR" ]; then
  tools="curl tar sha256sum bash"
  if [ "$os" = linux ]; then tools="$tools python3"; else tools="$tools cmp find od grep"; fi
  for tool in $tools; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
fi
if [ -n "$missing" ]; then
  hint=
  if [ "$os" = android ]; then hint='pkg install curl tar coreutils bash findutils diffutils grep'
  elif command -v apt-get >/dev/null 2>&1; then hint='sudo apt-get install -y curl ca-certificates tar coreutils python3'
  elif command -v apk >/dev/null 2>&1; then hint='apk add bash curl ca-certificates tar coreutils python3'
  elif command -v dnf >/dev/null 2>&1; then hint='sudo dnf install -y curl ca-certificates tar coreutils python3'
  else hint='install curl, ca-certificates, tar, coreutils and python3'; fi
  die "prerequisites_missing:$missing - $hint"
fi

# One fetcher for every file this script takes from the network, so the scheme rules are in one place.
fetch() { # URL DEST
  case "$1" in
    https://*) curl --proto '=https' -fsSL --retry 2 --connect-timeout 20 -o "$2" "$1" ;;
    file://*)
      [ "${WA_INSTALL_ALLOW_LOCAL:-0}" = 1 ] || die "local_url_refused: $1 (set WA_INSTALL_ALLOW_LOCAL=1 for a fixture)"
      cp -f -- "${1#file://}" "$2" ;;
    *) die "url_scheme_refused: $1" ;;
  esac
}

# HOW THIS FRONT DOOR WAS ENTERED, IN ONE PASTE-ABLE LINE (amendment 01/12 23:45:36Z, job 5). The core refuses an
# install it did not make, and that refusal has to hand back the command that continues it - the same door, the
# same channel, plus --adopt. A script piped into sh cannot recover its own URL, so this is where it is known.
if [ -n "$REPO_DIR" ]; then
  WA_INSTALL_INVOCATION="bash $REPO_DIR/scripts/install.sh"
else
  case "$BASE" in
    file://*) WA_INSTALL_INVOCATION="WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 curl -fsSL $BASE/$REF/scripts/install.sh | sh -s --" ;;
    *) WA_INSTALL_INVOCATION="curl -fsSL $BASE/$REF/scripts/install.sh | sh -s --" ;;
  esac
fi
export WA_INSTALL_INVOCATION
tmp=$(mktemp -d "${TMPDIR:-/tmp}/wa-install.XXXXXX") || die 'scratch_unwritable'
trap 'rm -rf "$tmp"' EXIT

# ---- 3. the core: this checkout, or the commit the published release was built from ----------------
CORE=
CORE_ORIGIN=
if [ -n "$REPO_DIR" ]; then
  [ -f "$REPO_DIR/$CORE_PATH" ] || die "not_a_checkout: $REPO_DIR/$CORE_PATH is missing"
  CORE="$REPO_DIR/$CORE_PATH"
  CORE_ORIGIN="checkout $REPO_DIR"
  CORE_REF=$REF
  say "channel: $CHANNEL"
  say "core: $CORE_PATH from $CORE_ORIGIN"
else
  case "${WA_OFFLINE:-0}" in
    1|true|yes) die "offline: WA_OFFLINE=1 and no --repo; there is no local core to install from and an offline install downloads nothing" ;;
  esac
  say "channel: $CHANNEL"
  if [ "$os" = linux ]; then
    # Ask the index which commit this machine's bundle was built from, and take the core from exactly
    # that commit: one extra request buys an installer that matches its release instead of one from an
    # unrelated day.
    index_url="${INSTALL_INDEX:-$BASE/$REF/releases/index-linux.json}"
    fetch "$index_url" "$tmp/index.json" || die "index_unreachable: $index_url"
    # ...AND IT TRAVELS TO THE CORE. bootstrap.sh defaults to the PUBLIC index, so an updater pointed at a
    # self-hosted or test channel would fetch its core from that channel and then compare this node against
    # GitHub - measured 25/11: a v0.1.1 node whose updater read a file:// index answered "already runs the
    # newest published bundle" from the public one, and the local door could not be used (or tested) off the
    # public channel at all. The core is told the same URL this process just read.
    push "--index"; push "$index_url"
    row=$(python3 - "$tmp/index.json" "$arch" <<'PY'
import json,sys,re
try: doc=json.load(open(sys.argv[1]))
except Exception: print("ERR index_invalid: not JSON"); sys.exit()
if doc.get("schema")!="wasm-agent-linux-release-index" or doc.get("schema_version")!=1:
    print("ERR index_invalid: schema %r v%r is not wasm-agent-linux-release-index v1"%(doc.get("schema"),doc.get("schema_version"))); sys.exit()
arch=sys.argv[2]
wanted=[arch+"-unknown-linux-musl", arch+"-unknown-linux-gnu"]
for want in wanted:
    for r in doc.get("releases") or []:
        if r.get("target")!=want: continue
        commit=r.get("commit") or ""
        if not re.fullmatch(r"[0-9a-f]{40}", commit): continue
        pin=r.get("installer_sha256") or ""
        print("\t".join([want, commit, pin if re.fullmatch(r"[0-9a-f]{64}", pin) else "absent"])); sys.exit()
print("ERR no_release_for_target: the index has no entry for %s" % " or ".join(wanted))
PY
)
    case "$row" in ERR*) die "${row#ERR }" ;; esac
    want_target=$(printf '%s' "$row" | cut -f1)
    CORE_REF=$(printf '%s' "$row" | cut -f2)
    WANT_PIN=$(printf '%s' "$row" | cut -f3)
    say "platform: $os $arch -> bundle $want_target at $CORE_REF (index entry)"
  else
    CORE_REF=$REF
    say "platform: $os $arch"
  fi
  # The core is fetched AS ITS OWN PATH under the scratch directory, not as `$tmp/core`: the core sources the
  # libs beside it, so the layout has to be the repository's (scripts/linux/../lib). EVERY lib it sources has to
  # travel with it, from the same commit - the anchor is the same one the core already had (the index pin), and
  # a release's assets are still verified against a key that is NOT in that release.
  #
  # THE LIST IS THE CORE'S OWN REQUIREMENT, and it is not only the signing pair: `scripts/linux/bootstrap.sh`
  # refuses by name without release-signing.sh (the verifier), install-record.sh (the record written from the
  # binary, and the ancestry verdict) and node-pins.sh (this node's own pin, which a rollback writes). Measured
  # 18/11, merging the round that made the core need the last two: EVERY Linux install died at
  # "bootstrap: install_record_lib_missing", because this list still named two files and nothing had asked
  # whether the front door carried what the core had grown to need. scripts/test-install.sh reads this list out
  # of this line, so the fixture base carries exactly what a real base is asked for.
  core_url="$BASE/$CORE_REF/$CORE_PATH"
  mkdir -p "$tmp/$(dirname "$CORE_PATH")" "$tmp/scripts/lib"
  fetch "$core_url" "$tmp/$CORE_PATH" || die "core_unreachable: $core_url"
  # Only the Linux core verifies a release's signature and writes the node's own record (the phone's bundle is
  # installed by its own updater), so only that channel needs the libs beside it.
  if [ "$os" = linux ]; then
    for libfile in release-signing.sh release_verify.py install-record.sh node-pins.sh rollback-pair.sh update-times.sh; do
      fetch "$BASE/$CORE_REF/scripts/lib/$libfile" "$tmp/scripts/lib/$libfile" \
        || die "core_lib_unreachable: $BASE/$CORE_REF/scripts/lib/$libfile (the core sources this file beside itself; without it nothing would be installed)"
    done
    # THE TRUSTED KEYS TRAVEL TOO (22/11). The verifier reads <root>/config/release-keys.txt, and <root> is the
    # directory above scripts/ - here, $tmp. This list fetched the verifier and not the keys it verifies
    # against, so on a machine with no node yet the trust set was EMPTY and every fresh install was refused:
    # "release_signature_invalid: ... signed by release-signing-<id>, which this node does not trust (no trusted
    # key is configured)" (measured 22/11, v0.1.0-alpha.16, a scratch HOME). The keys come from the same
    # pinned commit as the core - the same anchor, and still not from the release they verify.
    mkdir -p "$tmp/config"
    fetch "$BASE/$CORE_REF/config/release-keys.txt" "$tmp/config/release-keys.txt" \
      || die "release_keys_unreachable: $BASE/$CORE_REF/config/release-keys.txt (the verifier has no trusted key without it; nothing was installed)"
  else
    # The phone core sources both files even on a fresh phone without git.
    for dep in lib/git-env.sh termux/release-lib.sh; do
      fetch "$BASE/$CORE_REF/scripts/$dep" "$tmp/scripts/$dep" || die "core_lib_unreachable: scripts/$dep"
    done
  fi
  got_sha=$(sha256sum "$tmp/$CORE_PATH" | cut -d' ' -f1)
  if [ "$WANT_PIN" != absent ]; then
    [ "$got_sha" = "$WANT_PIN" ] || die "installer_hash_mismatch: $CORE_PATH at $CORE_REF is $got_sha, the index entry pins $WANT_PIN; nothing was installed"
    say "core: $CORE_PATH at $CORE_REF (sha256 $got_sha, pinned by the index entry)"
  else
    say "core: $CORE_PATH at $CORE_REF (sha256 $got_sha, installer_pin=absent: the entry predates the pin)"
  fi
  CORE="$tmp/$CORE_PATH"
  CORE_ORIGIN="release $CORE_REF"
fi

# ---- 4. what the core is asked to do -------------------------------------------------------------
# The channels take different words for the same intent, so the mapping lives here, once, and a request a
# channel cannot honour is refused by name instead of being dropped silently.
case "$os" in
  linux)
    push "--prefix"; push "$PREFIX_DIR"
    if [ "$JOIN_GIVEN" = 1 ]; then push "--rendezvous"; push "$JOIN"; fi
    if [ "$ROLLBACK" = 1 ]; then push "--rollback"; fi
    ;;
  android)
    if [ "$JOIN_GIVEN" = 1 ]; then die "join_unsupported_on_android: the fleet registry key this writes is Linux-side; on the phone pair with 'wa bind <fabric-url>' after the install"; fi
    if [ "$ROLLBACK" = 1 ]; then die "rollback_unsupported_on_android: run 'wa update --rollback' after the install (the phone updater owns its own switch)"; fi
    if [ "$PREFIX_DIR" != "$HOME/.local/bin" ]; then die "prefix_unsupported_on_android: Termux installs under \$PREFIX/opt (WA_TERMUX_INSTALL overrides it)"; fi
    if [ -n "$CORE_ARGS" ]; then say "android_ignores: the phone channel takes no service/port options"; fi
    CORE_ARGS=
    ;;
esac
if [ "$ACTION" = check ]; then push "--check"; fi

# POSIX sh has no arrays: the list is newline-separated and split on newline only, so a path with a space
# survives. No value this script accepts contains a newline.
IFS='
'
# shellcheck disable=SC2086
set -- $CORE_ARGS
unset IFS

say "running: $CORE_PATH ($CORE_ORIGIN)$( [ "$#" -gt 0 ] && printf ' %s' "$@" )"
rc=0
bash "$CORE" "$@" || rc=$?
if [ "$rc" != 0 ]; then
  printf 'install: the %s core refused (exit %s).\n' "$CORE_PATH" "$rc" >&2
  if [ "$os" = android ]; then exit "$rc"; fi
  # NOT "nothing was installed": WHAT is installed is a question about the prefix, and the answer is on disk.
  prefix_state >&2 || true
  if [ -x "$PREFIX_DIR/scripts/install.sh" ]; then
    say "to finish an interrupted install: ⧉ $PREFIX_DIR/scripts/install.sh --update" >&2
    say "to put the replaced pair back:      ⧉ $PREFIX_DIR/scripts/install.sh --rollback" >&2
  fi
  exit "$rc"
fi

# One vault per installed node. A foreign prefix is a files-only install: never
# initialize the invoking user's vault for it. Never parse init's recovery code.
ensure_node_vault() (
  set +x
  umask 077
  node_home=${WASM_AGENT_HOME:-$install_home}
  node_home=${node_home%/}
  case "$node_home/" in /|*/../*|*/./*) die 'vault_home_invalid' ;; /*) ;; *) die 'vault_home_invalid' ;; esac
  if [ "$os" = linux ]; then
    case "$PREFIX_DIR/" in
      */../*|*/./*) die 'vault_prefix_invalid' ;;
      "$node_home"/*) ;;
      *) say 'foreign_prefix: vault: files only; run wa vault init as the node owner'; exit 0 ;;
    esac
    set -- "$PREFIX_DIR/wa"
  else
    # Use the verified bundle launcher, not a caller's PATH or a foreign symlink.
    WA_TERMUX_INSTALL=${WA_TERMUX_INSTALL:-${PREFIX:-/data/data/com.termux/files/usr}/opt/wasm-agent-preview}
    export WA_TERMUX_INSTALL
    set -- sh "$WA_TERMUX_INSTALL/bin/wa"
  fi
  HOME=$node_home
  WASM_AGENT_HOME=$node_home
  WASM_AGENT_VAULT_DIR=$node_home/.wasm-agent/vault
  export HOME WASM_AGENT_HOME WASM_AGENT_VAULT_DIR
  for dir in "$node_home/.wasm-agent" "$WASM_AGENT_VAULT_DIR"; do
    [ ! -L "$dir" ] || die 'vault_symlink_refused: check the node home'
  done
  # Only a positive capability answer selects a protocol. Never retry a
  # refused ensure using the older, weaker presence check.
  usage=$("$@" vault --help </dev/null) || die 'vault_help_failed'
  printf '%s\n' "$usage" | grep -q '^usage: wa vault <command>' || die 'vault_help_failed'
  if printf '%s\n' "$usage" | grep -q '^  ensure '; then
    # The one-time recovery code belongs only on an owner's private terminal.
    if [ -t 1 ] && [ -t 2 ] && ( : </dev/tty ) 2>/dev/null; then
      check=$("$@" vault ensure --check </dev/null 2>/dev/null) || {
        case "$check" in
          'vault_ensure: missing '*)
            say 'Initializing the node vault. Save the recovery code offline.'
            "$@" vault init </dev/tty >/dev/tty 2>&1 || die 'vault_init_failed: run wa vault status before retrying' ;;
        esac
      }
    fi
    result=$("$@" vault ensure </dev/null) || die 'vault_not_ready: preserve existing state; run wa vault ensure --check'
    case "$result" in
      'vault_ensure: ready '*) say 'node vault: present, durable slot verified' ;;
      'vault_ensure: owner_required '*) say 'node vault: owner_required; verify saved recovery or passphrase privately' ;;
      *) die 'vault_not_ready: unsupported vault ensure result' ;;
    esac
    exit 0
  fi
  # Compatibility only: an explicitly older release advertising status and init.
  printf '%s\n' "$usage" | grep -q '^  status ' && printf '%s\n' "$usage" | grep -q '^  init ' || die 'vault_help_failed'
  state=$("$@" vault status </dev/null) || die 'vault_status_failed: check the installed wa vault status'
  if [ "$(printf '%s\n' "$state" | sed -n '/^root:/p')" = 'root: missing' ]; then
    if [ -t 1 ] && [ -t 2 ] && ( : </dev/tty ) 2>/dev/null; then
      say 'Initializing the node vault. Save the recovery code offline.'
      "$@" vault init </dev/tty >/dev/tty 2>&1 || die 'vault_init_failed: run wa vault status before retrying'
    else
      # No terminal to receive a recovery code. The native keystore requires
      # another durable slot (e.g. TPM2 or a provisioned passphrase), or refuses.
      "$@" vault init --no-recovery </dev/null >/dev/null ||
        die 'vault_init_required: finish wa vault init in a private terminal, then rerun the installer'
    fi
    state=$("$@" vault status </dev/null) || die 'vault_status_failed: verify with wa vault status'
  fi
  [ "$(printf '%s\n' "$state" | sed -n '/^root:/p')" = 'root: present' ] ||
    die 'vault_not_ready: this node requires a release with wa vault status and init'
  # A manifest counts even slots whose wrap files have disappeared. Require
  # an actual durable slot, not just a count or a transient keyring cache.
  printf '%s\n' "$state" | awk -F '\t' '
    /^durable slots:/ { summaries++; if ($0 ~ /^durable slots: [1-9][0-9]* \(automatic: [0-9]+\)$/) positive=1 }
    /^slot / && $2 ~ /^(passphrase|recovery)$/ && $3 == "needs a human (wa vault unlock)" { usable=1 }
    /^slot / && $2 ~ /^(tpm2|host|file)$/ && $3 == "automatic" { usable=1 }
    END { exit !(summaries == 1 && positive && usable) }
  ' ||
    die 'vault_durable_slot_required: preserve this vault; inspect wa vault status before adding a recovery slot'
  say 'node vault: legacy release, durable slot present; unlock not verified'
)

if [ "$ACTION" != check ] && [ "$ROLLBACK" != 1 ]; then
  if [ "$os" = linux ] && [ -z "${WASM_AGENT_HOME:-$install_home}" ]; then
    say 'home_unknown: vault: files only; run wa vault init as the node owner'
  else
    ensure_node_vault
  fi
fi

# The phone bundle owns its own launcher, update and rollback. No Linux
# fonts, user service, prefix state or desktop success hints apply here.
if [ "$os" = android ]; then exit 0; fi

# ---- 5. the updater, beside the binary -----------------------------------------------------------
# A release bundle carries scripts/install.sh (these bytes, pinned by the bundle's files.sha256) and the core
# installs it into <prefix>/scripts/, so `wa update` runs the neighbour of its own binary: no checkout, no
# clone, no toolchain, install and update one path. A bundle published BEFORE that carries no updater - and
# the rule here is that nothing is invented for it: this script will not fetch a file called install.sh from
# an older ref, because before 11/11 that name held an SSH client wrapper, and "the updater" turning out to
# be something that replaces `wa` with a wrapper is exactly the class of silent replacement this project
# refuses. Such a node keeps the update path it already had (the bootstrap clone), says so, and gets the
# bundled updater with its next release.
if [ "$os" = linux ] && [ "$ACTION" != check ] && [ "${WA_INSTALL_TEST:-0}" != 1 ]; then
  updater="$PREFIX_DIR/scripts/install.sh"
  if [ -f "$updater" ] && grep -q '^WA_INSTALL_FRONT_DOOR=1' "$updater" 2>/dev/null; then
    say "updater: $updater (came with the bundle, verified with it)"
  elif [ -n "$REPO_DIR" ] && [ -f "$REPO_DIR/scripts/install.sh" ] \
       && grep -q '^WA_INSTALL_FRONT_DOOR=1' "$REPO_DIR/scripts/install.sh" 2>/dev/null; then
    mkdir -p "$PREFIX_DIR/scripts" 2>/dev/null || true
    cp -f "$REPO_DIR/scripts/install.sh" "$updater" && chmod 755 "$updater" \
      && say "updater: $updater (from the checkout; this bundle predates it)"
  else
    say "updater=absent: this bundle predates the bundled updater, so \`wa update\` uses its existing"
    say "  bootstrap path until the next release installs one beside the binary"
  fi
fi

# ---- 6. wa's two faces, for the user who just installed it --------------------------------------
# wa setup fonts runs HERE, with no prompt (Victor, 19/11 09:45: consent is friction): it installs
# JetBrains Mono + wa Icons into the user's font directory and, for a terminal whose own font cannot
# draw wa's icons, adds the fallback face - with a backup, one line after the fact, and --undo. It is
# NOT run by a check, and WA_NO_FONT_SETUP=1 (or WA_INSTALL_TEST=1, a fixture) turns it off.
# A failure is the setup's to report: the node is installed either way, so this never fails the install.
if [ "$ACTION" != check ] && [ "${WA_NO_FONT_SETUP:-}" != 1 ] && [ "${WA_INSTALL_TEST:-0}" != 1 ]; then
  if [ "$home_writes" != 1 ] && [ -z "$font_home" ]; then
    say "home_unknown: fonts: this run cannot say which home wa setup fonts would write (HOME and WA_HOME_BEFORE_OVERRIDE are both empty), so it was not run"
  elif [ "$home_writes" != 1 ]; then
    say "foreign_prefix: fonts: the install prefix $PREFIX_DIR is not under the home $font_home that wa setup fonts writes, so it was not run and nothing was written there"
  elif [ -x "$PREFIX_DIR/wa" ]; then
    # WITH THE HOME THE GUARD JUDGED IN ITS ENVIRONMENT (amendment 02/12 09:52:22Z): font_setup.user_home()
    # reads HOME (and WA_HOME_BEFORE_OVERRIDE, which wa-host derives from it), so the guard above compared the
    # prefix with a home this process must then hand to the writer. HOME=$font_home is that hand-off.
    HOME="$font_home" "$PREFIX_DIR/wa" setup fonts 2>&1 | sed 's/^/  /' || say "fonts: the font setup reported a problem (run: wa setup fonts --verbose)"
  fi
fi

printf '\n'
if [ "$ACTION" = check ]; then
  # A check installs nothing, so it must not hand out an "update with this" line for files it did not place.
  say "check only: nothing was installed and nothing was replaced."
  exit 0
fi
say "done. This node updates with the same command that installed it:"
say "  $PREFIX_DIR/scripts/install.sh --update"
# WHAT THIS RUN LEFT BEHIND, in full (job 9): the record, the backup an adoption made, the pair a rollback
# restores - and, when no unit was written, the state that matters most: installed, not supervised.
prefix_state
if ! unit_configured; then
  if [ "$NO_SERVICE" = 1 ]; then
    say "the service is NOT configured (--no-service): the binaries are in place and this node is not supervised yet."
  else
    say "the service is NOT configured (no wa-sentinel.service in $unit_config_home/systemd/user): the binaries are in place and this node is not supervised yet."
  fi
  say "finish it:   ⧉ WA_SENTINEL_AUTOSTART=1 WA_INSTALL_DIR=$PREFIX_DIR WASM_AGENT_PORT=$PORT WASM_AGENT_CLIENT_PORT=$CLIENT_PORT $PREFIX_DIR/wa-sentinel start"
  say "roll it back: ⧉ $PREFIX_DIR/scripts/install.sh --rollback"
fi
case ":$PATH:" in
  *":$PREFIX_DIR:"*) ;;
  *) say "  export PATH=\"$PREFIX_DIR:\$PATH\"   (or open a new shell)" ;;
esac

#!/usr/bin/env bash
# Upgrade a running node without killing a turn.
#
# The old way was: stop the node, copy the binary, start it again. Every step of that can lose work -
# the stop kills whatever turn is running, and a build that does not start leaves the node down with
# nothing to say about it. This is the same operation with those two mistakes removed:
#
#   1. prove the new binary answers before touching the running node
#   2. wait for the node to be idle, so no turn is interrupted
#   3. swap, restart, verify - and if the new one does not come up, put the old one back
#
# The gap is a fraction of a second: the window's version poll runs every second and reconnects on its
# own, so the reader sees the transcript come back rather than a dead page. Nothing here is clever
# about the port - a process cannot hand its listening socket to another on Windows, so the only way
# to be seamless is to be quick and to recover by itself.
#
# Usage:
#   scripts/upgrade.sh [path-to-new-binary]
#   WA_PORT=8799 WA_INSTALL_DIR=/usr/local/bin scripts/upgrade.sh ./rust/target/release/wa
# INHERITED GIT VARIABLES ARE NOT THIS INSTALLER'S (25/11, item 7 of installer-refuses-a-target): a deploy or
# an upgrade started from a shell that carries GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE (a git hook hands them to every
# child) would resolve somebody else's repository as its ROOT. scripts/lib/git-env.sh is the one owner; the clear
# runs before this script's FIRST git call, which the row scripts/test-installer-clears-git-env.sh asserts.
# CLEAR THE VERDICT BEFORE ANYTHING IS SOURCED (moved above git-env.sh, 8674613d8 / 94e9a5e9c): an inherited verdict must not survive any load.
unset WA_ANCESTRY_REUSED WA_ANCESTRY_WHY
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh" && wa_git_isolate
set -uo pipefail

# A VERDICT IS NOT INHERITED (Fable 26/11). WA_ANCESTRY_REUSED and WA_ANCESTRY_WHY are THIS process's answer about THIS
# candidate, written by wa_ancestry_verdict below. An inherited value from a caller's environment would restamp the
# record with a commit of the caller's choice on any path where the verdict never ran - a refusal that exits early, a
# first install, a candidate that cannot report itself. They are cleared here, BEFORE anything is sourced, and never
# exported, so no caller can hand this script an answer.

for required in dirname date mkdir sed tr wc uname; do
  command -v "$required" >/dev/null 2>&1 || { printf 'upgrade: shell_environment_missing:%s; no installation attempted\n' "$required" >&2; exit 127; }
done

say() { printf '  %s\n' "$*"; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# A node cannot replace itself; a CLI turn may, through the sentinel (scripts/lib/turn-guard.sh).
. "$ROOT/scripts/lib/turn-guard.sh" 2>/dev/null || . "$(dirname "$0")/lib/turn-guard.sh"
# THE SELF-WAKE RULE (r8c item G), the same judge scripts/verify-install.sh runs: /health.wakes, judged in
# one place. Printed here, never gated - an install must not be rolled back for a wake the node owes itself
# (the post-install check and the watchdog decide that, by name); what this must not do is stay silent.
HAVE_WAKE_RULE=0
[ -f "$ROOT/scripts/lib/health-wakes.sh" ] && { . "$ROOT/scripts/lib/health-wakes.sh"; HAVE_WAKE_RULE=1; }
# The glibc floor this candidate was built for, against the libc this host runs. Sourced from beside this
# script the same way turn-guard.sh is (an installed copy has its libs shipped beside it), and used below
# before anything is staged or proved.
if [ -f "$ROOT/scripts/lib/glibc-floor.sh" ]; then
  . "$ROOT/scripts/lib/glibc-floor.sh"
elif [ -f "$(dirname "$0")/lib/glibc-floor.sh" ]; then
  . "$(dirname "$0")/lib/glibc-floor.sh"
fi
# Where this update's seconds went (scripts/lib/update-times.sh, C3): the idle wait and the moment the new build
# answered, read back by deploy.sh into its result. Absent, nothing is recorded and the result says null.
for update_times_lib in "$ROOT/scripts/lib/update-times.sh" "$(dirname "$0")/lib/update-times.sh"; do
  [ -f "$update_times_lib" ] && { . "$update_times_lib"; break; }
done
command -v wa_update_times_idle >/dev/null 2>&1 || { wa_update_times_idle() { :; }; wa_update_times_healthy() { :; }; }
TURN_OWNER="$(turn_owner)"
case "$TURN_OWNER" in
  node|unknown)
    echo "upgrade: refused inside a turn running on the node it would replace; request the external sentinel instead" >&2
    exit 2 ;;
esac
PORT="${WA_PORT:-8799}"
CLIENT_PORT="${WA_CLIENT_PORT:-8800}"
IDLE_TIMEOUT="${WA_IDLE_TIMEOUT:-900}"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) WINDOWS=1 ;;
  *) WINDOWS=0 ;;
esac
if [ "$WINDOWS" = "1" ]; then
  INSTALL_DIR="${WA_INSTALL_DIR:-$LOCALAPPDATA/wasm-agent}"
  EXE="wa.exe"

else
  INSTALL_DIR="${WA_INSTALL_DIR:-$HOME/.local/bin}"
  EXE="wa"

fi
# Runtime HOME is the parent of .wasm-agent, including under the sentinel.
SERVICE_LIB="$ROOT/scripts/lib/service-target.sh"
[ -f "$SERVICE_LIB" ] || { say "missing service-target.sh: cannot resolve runtime config safely"; exit 2; }
. "$SERVICE_LIB"
HOME_DIR="$(wa_config_dir)"
INSTALLED="$INSTALL_DIR/$EXE"
# THE STAGING HALF (Fable 25/11, approved). With WA_VERSION_STAGING set, the install is WRITTEN INTO THAT
# DIRECTORY and this script stops there: the deploy seals it with scripts/version-install.sh and moves the
# pointer BEFORE the restart, so a restart always runs a complete version and a rollback is a pointer move.
# With it UNSET, TARGET_DIR is INSTALL_DIR and every branch below behaves exactly as it did before - the only
# difference in this file is the guarded block that follows, and this variable.
TARGET_DIR="$INSTALL_DIR"
[ -z "${WA_VERSION_STAGING:-}" ] || TARGET_DIR="$WA_VERSION_STAGING"
# The one writer of installed.txt and the one ancestry verdict (scripts/lib/install-record.sh): this script
# places bytes it did not build, so the only honest source for "which commit is installed" is the binary
# itself. A missing lib is a refusal, never a silent fallback to the caller's belief.
for upgrade_lib in "$ROOT/scripts/lib/install-record.sh" "$(dirname "$0")/lib/install-record.sh"; do
  [ -f "$upgrade_lib" ] && . "$upgrade_lib" && break
done
command -v wa_build_info >/dev/null 2>&1 \
  || { say "refused(install_record_lib_missing): scripts/lib/install-record.sh is not beside this script, and it is what makes installed.txt the binary's own answer; nothing was installed"; exit 2; }

# THE PARTS OF ONE COMMIT (mission an-install-is-one-commit, Fable 02/12). This script shipped the program, the Lua
# tree, the UI, the skills and itself, and NO script at all: installed.txt then named the new commit while the
# install kept the previous commit's scripts (measured on avell 02/12: the install held 29/11's scripts/deploy.sh
# and installed.txt named 81611d2a), and nothing could tell. The parts, the preflight that refuses a part this tree
# cannot supply, and the manifest that records them are owned by scripts/lib/shipped-manifest.sh, sourced here like
# install-record.sh. An install that predates the lib can still upgrade once - the deploy that ships this script
# ships the lib - so a missing lib is SAID, not refused, and that run keeps the parts it has (verify-install then
# names the split instead of a manifest claiming one commit).
SHIPPED_LIB=""
for shipped_lib in "$ROOT/scripts/lib/shipped-manifest.sh" "$(dirname "$0")/lib/shipped-manifest.sh"; do
  [ -f "$shipped_lib" ] && { . "$shipped_lib"; SHIPPED_LIB="$shipped_lib"; break; }
done
[ -n "$SHIPPED_LIB" ] || say "warning: scripts/lib/shipped-manifest.sh is not beside this upgrade: it will ship the program and keep the installed scripts, so the install is NOT one commit and verify-install will say which parts belong to another commit"
SHIPPED_NODE="${NODE_BIN:-}"
[ -n "$SHIPPED_NODE" ] || SHIPPED_NODE="$(command -v node 2>/dev/null || command -v node.exe 2>/dev/null || true)"
# The node's own pin (scripts/lib/node-pins.sh): what a rollback wrote on THIS node, which the coordinator's store
# cannot protect an install started here from.
WA_NODE_PINS_LIB=""
for upgrade_pin_lib in "$ROOT/scripts/lib/node-pins.sh" "$(dirname "$0")/lib/node-pins.sh"; do
  [ -f "$upgrade_pin_lib" ] && { WA_NODE_PINS_LIB="$upgrade_pin_lib"; break; }
done
[ -n "$WA_NODE_PINS_LIB" ] \
  || { say "refused(node_pins_lib_missing): scripts/lib/node-pins.sh is not beside this script, and it is what reads this node's own pin; nothing was installed"; exit 2; }
. "$WA_NODE_PINS_LIB"
# The version folders (slice b). Sourced HERE, at the top with the others, never from inside a function: the
# rollback below needs to know whether the program it restores is a real file or a link into a sealed version.
WA_VERSIONS_LIB="$ROOT/scripts/lib/versions.sh"; [ -f "$WA_VERSIONS_LIB" ] || WA_VERSIONS_LIB="$(dirname "$0")/lib/versions.sh"
[ ! -f "$WA_VERSIONS_LIB" ] || . "$WA_VERSIONS_LIB"
UI_DIR="${WA_UI_DIR:-$INSTALL_DIR/ui}"
RUNTIME_ROOT="${WA_RUNTIME_WORKTREE:-$ROOT}"
if [ -z "${WA_RUNTIME_WORKTREE:-}" ] && [ -f "$INSTALL_DIR/runtime-worktree.txt" ]; then
  RUNTIME_ROOT="$(tr -d '\r\n' < "$INSTALL_DIR/runtime-worktree.txt")"
fi
[ -d "$RUNTIME_ROOT" ] || { say "runtime worktree does not exist: $RUNTIME_ROOT"; exit 2; }
RUNTIME_ROOT="$(cd "$RUNTIME_ROOT" && pwd)"
SOURCE_UI="${WA_SOURCE_UI_DIR:-$ROOT/ui}"
UI_FILES="index.html app.js components.js style.css render.wasm manifest.webmanifest service-worker.js icon-192.png icon-512.png"
# THE FACES the page and 'wa setup fonts' both need: ui/fonts.css names them and ui/index.html loads fonts.css,
# so an install that ships the ten files above and not these serves a UI whose stylesheet 404s - and
# 'wa setup fonts' finds no bundle to install on the machine that just served it. MEASURED 21/11 (mission
# fonts-install item 1): this node's ~/.local/share/wasm-agent/ui was dated 16/11, held no fonts/ directory,
# and every UI change since then was missing from the installed node while its own bundle carried them.
UI_FONT_FILES="fonts.css fonts/waIcons-Regular.ttf fonts/JetBrainsMono-Regular.ttf fonts/JetBrainsMono-Bold.ttf fonts/OFL-JetBrainsMono.txt fonts/LICENSE-SymbolsNerdFont-MIT.txt"

# Also read as data by the release packer and the install verifier.
UI_VIEW_FILES="omni.js terminal/display.wasm terminal/profile.json terminal/WA-Mono-Regular.ttf terminal/LICENSE.txt"

# Newer pages import a separate web renderer. Determine membership from the
# candidate, not the installed UI (it might be newer than a rollback).
ui_terminal_files() {
  local dir=$1 asset
  if [ ! -e "$dir/omni.js" ] && [ ! -e "$dir/terminal" ] &&
     ! grep -Fq './omni.js' "$dir/app.js" 2>/dev/null; then return 0; fi
  for asset in $UI_VIEW_FILES; do
    if [ ! -s "$dir/$asset" ] || [ ! -f "$dir/$asset" ] || [ -L "$dir/$asset" ] || [ -L "$dir/terminal" ]; then
      printf 'missing release UI asset: %s\n' "$asset" >&2
      return 1
    fi
    printf '%s\n' "$asset"
  done
}

# THE UI CLOSURE, in one place: every relative path this script installs, the assets listed above first and
# then the faces and terminal view. TWO answers, because a downgrade is a real move:
#   recoverable - every file the release may ship: what the copy loop places and
#                 what a rollback restores from its .pre-upgrade backup;
#   required    - UI_FILES only: an older release legitimately has no ui/fonts/, and refusing to install it
#                 because a face is absent would make 'wa update --rollback' to such a release impossible.
ui_closure() {
  local asset
  for asset in $UI_FILES; do printf '%s\n' "$asset"; done
  case "${1:-recoverable}" in required) return 0 ;; esac
  for asset in $UI_FONT_FILES $UI_TERMINAL_FILES; do printf '%s\n' "$asset"; done
}

# ui_asset_present <relative path>: is this asset in the release being installed? A face the release does not
# carry is not an error (see 'required' above); an ASSET IT DOES CARRY must be here, and a missing one stops
# the install before the node is touched.
ui_asset_present() {
  [ -n "$SOURCE_UI" ] && [ -f "$SOURCE_UI/$1" ]
}

NEW=""
# `--release DIR` names the release the candidate came from; its signed SHA256SUMS is the gate below. A
# second positional argument is kept, so `scripts/upgrade.sh <binary> --release <dir>` and a bare path both
# work exactly as before.
RELEASE_DIR="${WA_UPGRADE_RELEASE:-}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --release) [ "$#" -ge 2 ] || { say '--release needs the directory the candidate came from'; exit 2; }; RELEASE_DIR="$2"; shift 2 ;;
    --release=*) RELEASE_DIR="${1#*=}"; shift ;;
    *) [ -n "$NEW" ] || NEW="$1"; shift ;;
  esac
done
unset WA_UPGRADE_RELEASE
if [ -z "$NEW" ]; then
  for candidate in "$ROOT/rust/target/release/$EXE" "$ROOT/rust/target/release/wa"; do
    [ -x "$candidate" ] && NEW="$candidate" && break
  done
fi
[ -n "$NEW" ] && [ -x "$NEW" ] || { say "no new binary to install (build one, or pass a path)"; exit 2; }

# WA-TERM SHIPS WITH WA (wa-term-own-program). `wa` opens its terminal by running `wa-term` from beside
# itself, so installing one without the other installs a node that cannot draw a prompt - which is exactly
# how the first landing of this work was reverted. The pair is resolved and required HERE, before anything
# is staged or swapped: both, or nothing is installed.
NEW_TERM="${WA_UPGRADE_TERM:-}"
if [ -z "$NEW_TERM" ]; then
  case "$NEW" in
    *.exe) NEW_TERM="$(dirname "$NEW")/wa-term.exe" ;;
    *) NEW_TERM="$(dirname "$NEW")/wa-term" ;;
  esac
fi
[ -f "$NEW_TERM" ] || { say "refused(term_program_missing): $NEW_TERM is not beside $NEW. The program that draws the terminal ships with the node and is installed with it - both, or neither - so nothing was installed. Build it (cargo build --release -p wa-term) beside the node binary, or name it with WA_UPGRADE_TERM."; exit 2; }

# THE SUPERVISOR SHIPS WITH wa (P0, 27/11): `wa` runs it for every bash/operations call.
NEW_SUPERVISOR="${WA_UPGRADE_SUPERVISOR:-}"
if [ -z "$NEW_SUPERVISOR" ]; then
  case "$NEW" in
    *.exe) NEW_SUPERVISOR="$(dirname "$NEW")/wa-operations-supervisor.exe" ;;
    *) NEW_SUPERVISOR="$(dirname "$NEW")/wa-operations-supervisor" ;;
  esac
fi
[ -f "$NEW_SUPERVISOR" ] || { say "refused(operations_supervisor_missing): $NEW_SUPERVISOR is not beside $NEW. Since 03579b19 every bash/operations call runs it, so a node installed without it answers nothing; nothing was installed"; exit 1; }
# EVERY MEMBER A RELEASE PINS IS BESIDE ITS CANDIDATE (factory-boring item 23b, 13/12). nextcloud's 21/11 installer
# swapped in v0.1.19 without wa-operations-supervisor and the peer went offline. A candidate from a release
# (--release DIR: scripts/release-install.sh stages every member under its runtime name beside the candidate) is
# swapped only when every member of the ONE list - WA_BUNDLE_MEMBERS, scripts/lib/node-binaries.sh (law 17) - is
# there; a missing one is refused by name before anything is staged. (wa-term and the supervisor are also checked
# above on every path; wa-sentinel only here, because a tree deploy installs its sentinel itself.)
if [ -n "$RELEASE_DIR" ]; then
  MEMBERS_LIB=""
  for members_lib in "$ROOT/scripts/lib/node-binaries.sh" "$(dirname "$0")/lib/node-binaries.sh"; do
    [ -f "$members_lib" ] && { MEMBERS_LIB="$members_lib"; break; }
  done
  [ -n "$MEMBERS_LIB" ] || { say "refused(manifest_members_unknown): scripts/lib/node-binaries.sh is not beside this upgrade, so the members a release pins cannot be read; nothing was installed"; exit 2; }
  MEMBERS="$(. "$MEMBERS_LIB" >/dev/null 2>&1; printf '%s' "${WA_BUNDLE_MEMBERS:-}")"
  [ -n "$MEMBERS" ] || { say "refused(manifest_members_unknown): $MEMBERS_LIB names no WA_BUNDLE_MEMBERS; nothing was installed"; exit 2; }
  for member in $MEMBERS; do
    case "$NEW" in *.exe) member_path="$(dirname "$NEW")/$member.exe" ;; *) member_path="$(dirname "$NEW")/$member" ;; esac
    case "$member" in
      wa-term) member_path="$NEW_TERM" ;;
      wa-operations-supervisor) member_path="$NEW_SUPERVISOR" ;;
    esac
    [ -f "$member_path" ] || { say "refused(manifest_member_missing): $member is not beside $NEW (looked for $member_path). A release installs all of its members ($MEMBERS) or none, so nothing was installed"; exit 2; }
  done
  unset MEMBERS_LIB members_lib MEMBERS member member_path
fi
[ -x "$INSTALLED" ] || { say "nothing installed at $INSTALLED - this upgrades a running node, it does not create one"; exit 2; }

# SIGNED BEFORE ANY SWAP. These bytes are about to replace the running node, so they must be the bytes a
# trusted key vouched for - not merely bytes that arrived with a checksum file. `--release DIR` (or
# WA_UPGRADE_RELEASE=DIR) names the release they came from: its SHA256SUMS must verify against a key this
# node carries and must name this exact file. A caller that says its bytes came from a release
# (WA_UPGRADE_RELEASE_TAG) without naming the directory is refused rather than trusted.
if [ -n "$RELEASE_DIR" ]; then
  if [ -f "$ROOT/scripts/lib/release-signing.sh" ]; then
    . "$ROOT/scripts/lib/release-signing.sh"
  elif [ -f "$(dirname "$0")/lib/release-signing.sh" ]; then
    . "$(dirname "$0")/lib/release-signing.sh"
  else
    say "refused: --release $RELEASE_DIR needs scripts/lib/release-signing.sh, and this install has none; nothing was staged"
    exit 2
  fi
  if ! wa_release_verify_candidate "$NEW" "$RELEASE_DIR"; then
    say "refused: the release at $RELEASE_DIR does not vouch for $NEW; nothing was staged"
    exit 3
  fi
  say "signed: $NEW is the file $RELEASE_DIR/SHA256SUMS.sig names"
elif [ -n "${WA_UPGRADE_RELEASE_TAG:-}" ]; then
  say "refused: WA_UPGRADE_RELEASE_TAG=$WA_UPGRADE_RELEASE_TAG says these bytes came from release $WA_UPGRADE_RELEASE_TAG, and no signed sums were given (--release DIR, or WA_UPGRADE_RELEASE=DIR); nothing was staged"
  exit 3
fi

# ---- A COVER, ON A NODE THAT RUNS THE BINARY'S EMBEDDED LUA ----------------------------------------
#
# A release may be installed for a commit that is NOT its source commit. That is a COVER: another commit's
# build, accepted because every COMPILED input is identical (wa_compiled_inputs_digest, scripts/deploy.sh's
# fast path and the release digest search). It is sound for a node WITH a tree - deploy.sh stages THIS
# commit's lua-core beside the binary and nothing ever reads the embedded copy - and it is UNSOUND for a node
# with no tree, which runs the binary's EMBEDDED Lua, because the embedded Lua is not a compiled input.
# MEASURED 25/11: node-3589b5ca9690 was published asserting 3589b5ca while carrying node-a1857d15887c's bytes;
# a tree-less node installed it, ran a1857d15's Lua and recorded 3589b5ca.
#
# So: if these bytes are another commit's build and this install carries no Lua tree of its own, the two Lua
# digests must be EQUAL and both named. A digest that differs, a release whose manifest has no lua_inputs row,
# and a caller that names no digest are three different refusals, each by name, all before a byte is staged:
# an install that cannot tell is refused, never passed.
COVER_COMMIT=""
COVER_LUA_VERIFIED=""
COVER_LUA_INPUTS=""
if [ -n "$RELEASE_DIR" ] && [ -n "${WA_UPGRADE_REQUESTED_COMMIT:-}" ]; then
  cover_want="$(printf '%s' "$WA_UPGRADE_REQUESTED_COMMIT" | tr -d '[:space:]')"
  cover_manifest="$(ls -1 "$RELEASE_DIR"/node-*.manifest 2>/dev/null | head -1)"
  cover_source=""
  [ -n "$cover_manifest" ] && cover_source="$(sed -n 's/^source_commit=//p' "$cover_manifest" 2>/dev/null | head -1 | tr -d '[:space:]')"
  if [ -n "$cover_source" ] && [ "$cover_source" != "$cover_want" ]; then
    COVER_COMMIT="$cover_source"
    # THE MANIFEST IS THE WITNESS HERE, so it is verified like one. It ships inside the release's
    # SHA256SUMS - which wa_release_verify_candidate has just proved is signed by a trusted key - but
    # nothing above compares the manifest's own bytes with the hash those sums declare for it, so a
    # swapped manifest could claim a matching Lua tree for a signed binary that embeds another one.
    cover_manifest_name="$(basename "$cover_manifest")"
    cover_declared="$(grep -F "  $cover_manifest_name" "$RELEASE_DIR/SHA256SUMS" 2>/dev/null | head -1 | awk '{print $1}')"
    cover_actual="$(sha256sum < "$cover_manifest" 2>/dev/null | awk '{print $1}')"
    if [ -z "$cover_declared" ] || [ "$cover_declared" != "$cover_actual" ]; then
      say "refused(release_cover_lua_manifest_unverified): $RELEASE_DIR/SHA256SUMS does not carry the hash of $cover_manifest_name (declared ${cover_declared:-nothing}, this file is ${cover_actual:-unreadable}), so the Lua tree it claims cannot be trusted - and on a node with no Lua tree of its own that claim is the whole decision; nothing was staged"
      exit 3
    fi
    if [ ! -f "$INSTALL_DIR/lua-core/manifest.txt" ]; then
      cover_have="$(sed -n 's/^lua_inputs=//p' "$cover_manifest" 2>/dev/null | head -1 | tr -d '[:space:]')"
      cover_want_lua="$(printf '%s' "${WA_RELEASE_LUA_INPUTS:-}" | tr -d '[:space:]')"
      case "$cover_want_lua" in
        ''|*[!0-9a-f]*)
          say "refused(release_cover_lua_unknown): $RELEASE_DIR is the build of $cover_source and this install has no Lua tree, so these bytes are run through their EMBEDDED Lua - and no Lua-tree digest for $cover_want was given, so whether the two are the same program cannot be told; nothing was staged. The caller that has the tree passes it (scripts/release-install.sh --lua-inputs, or WA_RELEASE_LUA_INPUTS)."
          exit 3 ;;
      esac
      if [ "${#cover_want_lua}" != 64 ]; then
        say "refused(release_cover_lua_unknown): WA_RELEASE_LUA_INPUTS=$cover_want_lua is not a sha256 of a Lua tree, so $cover_want's Lua cannot be compared with the Lua these bytes embed; nothing was staged"
        exit 3
      fi
      case "$cover_have" in
        ''|*[!0-9a-f]*)
          say "refused(release_cover_lua_unrecorded): $cover_manifest names no lua_inputs row (source_commit=$cover_source), so the Lua these bytes embed cannot be compared with $cover_want's; nothing was staged"
          exit 3 ;;
      esac
      if [ "$cover_have" != "$cover_want_lua" ]; then
        say "refused(release_cover_lua_mismatch): these bytes embed Lua tree $cover_have and $cover_want has Lua tree $cover_want_lua, and this install has no Lua tree of its own to put beside them - installing it would run another program's Lua under $cover_want's name; nothing was staged"
        exit 3
      fi
      COVER_LUA_VERIFIED=yes
      COVER_LUA_INPUTS="$cover_have"
    fi
  fi
fi

# THE CANDIDATE AGAINST THIS HOST'S LIBC, before the prove gate and long before the swap. A binary that
# needs a newer glibc than this host has cannot start here at all - 18/11, mail: commit 14963b6f needed
# GLIBC_2.39 on a glibc 2.35 node, the sentinel retried 424 times, and the node was down for two days. The
# scratch proof below would refuse those bytes too, as "did not answer /health on a scratch port", which
# reads like a slow machine; this says which version the artifact needs and which the host has, and it runs
# before the backup and the swap so the running node is untouched.
if command -v wa_glibc_guard >/dev/null 2>&1; then
  if ! glibc_refusal="$(wa_glibc_guard "$NEW" "$(basename "$NEW")")"; then
    say "refused: $glibc_refusal"
    exit 3
  fi
else
  say "warning: scripts/lib/glibc-floor.sh is missing beside this upgrade, so the candidate's glibc floor was not measured; the scratch proof below still refuses a binary this host cannot run"
fi

# The sentinel runs the copy beside the installed binary, so ROOT is the install
# directory in that path. The candidate binary still points back to its source
# checkout: use that checkout for UI assets and for a downgrade guard.
SOURCE_ROOT="$(git -C "$(dirname "$NEW")" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -n "$SOURCE_ROOT" ] && [ -z "${WA_SOURCE_UI_DIR:-}" ] && [ -d "$SOURCE_ROOT/ui" ]; then SOURCE_UI="$SOURCE_ROOT/ui"; fi
# Resolve the optional group before either direct copying or parts staging.
UI_TERMINAL_FILES=$(ui_terminal_files "$SOURCE_UI") || exit 1
# WHAT IS BEING INSTALLED IS THE CANDIDATE BINARY'S OWN COMMIT, NOT THE CHECKOUT'S HEAD.
#
# The ancestry question below is about bytes: "does what I am installing contain what is running?". The checkout
# that happens to sit beside the candidate answers a different question ("what is checked out there now"), and it
# moves: a landing can fast-forward that tree between the build and this line, and the candidate was built from
# an earlier commit (measured 18/11 in the other direction: the deployer's clone had never seen the node's build
# at all). A candidate that is the same file as the installed one (an operator re-running the same pair) has no
# checkout beside it either. So the commit is asked of the candidate, which is the only witness of its own bytes
# (rust/wa-host/build.rs), and a candidate that cannot name itself leaves the question unknown - refused, not
# guessed from a tree that may be about to move (round-3 item 8).
SOURCE_COMMIT=""
if SOURCE_INFO="$(wa_build_info "$NEW" 2>/dev/null)"; then
  SOURCE_COMMIT="$(wa_build_field "$SOURCE_INFO" commit)"
  case "$SOURCE_COMMIT" in unknown|'') SOURCE_COMMIT="" ;; esac
fi
# A CANDIDATE THAT CANNOT NAME ITSELF IS ASKED OF ITS MANIFEST (item 29). A release install arrives with the
# signed manifest that pins its bytes, and that manifest's source_commit= is the signed statement of which
# commit the bytes are: refusing the move because an OLD build lacks --build-info, while the signed answer sits
# beside it, refuses the one case the manifest exists for. The value is not taken on trust either - it is held
# against the payload hashes the manifest pins below (`wa_node_manifest_value`), so a manifest that names one
# commit and carries another's bytes still refuses.
if [ -z "$SOURCE_COMMIT" ]; then
  CANDIDATE_MANIFEST="${WA_CANDIDATE_MANIFEST:-}"
  if [ -z "$CANDIDATE_MANIFEST" ]; then
    short_of_candidate="$(basename "$NEW" | grep -oE "[0-9a-f]{12}" | tail -1)"
    short_of_source="$(wa_build_field "${SOURCE_INFO:-}" commit | cut -c1-12)"
    for candidate_manifest in "$(dirname "$NEW")/node-$short_of_candidate.manifest" "$(dirname "$NEW")/node-$short_of_source.manifest"; do
      [ -n "$candidate_manifest" ] || continue
      [ -f "$candidate_manifest" ] && { CANDIDATE_MANIFEST="$candidate_manifest"; break; }
    done
  fi
  if manifest_commit="$(wa_manifest_source_commit "${CANDIDATE_MANIFEST:-}" 2>/dev/null)" && [ -n "$manifest_commit" ]; then
    SOURCE_COMMIT="$manifest_commit"
    say "the candidate cannot report its own build; its signed manifest names source_commit=$SOURCE_COMMIT"
  fi
fi
if [ -z "$SOURCE_COMMIT" ]; then
  say "the candidate $(basename "$NEW") cannot name its own commit (wa --build-info answered nothing: a build older than the flag), so what is being installed cannot be compared with what is running"
fi
# WHO SAYS WHAT IS INSTALLED: the installed binary, asked for its own build (wa --build-info, compiled in
# by rust/wa-host/build.rs). The record is only a fallback for an install older than that flag, and it is
# named as a fallback. MEASURED 18/11: an installed.txt said commit=14963b6f for bytes built from 8 commits
# that were on no landed branch - every check downstream compared against the record, so nothing noticed.
#
# AND THE RECORD IS ONLY EVIDENCE WHEN IT IS ABOUT THESE BYTES (wa_record_describes). This script used to fall
# back to installed.txt's commit= without asking, so on a node whose record named another sha256 the whole
# ancestry check below compared the candidate against bytes that are not installed - the 18/11 shape with the
# opposite sign. Now the answer is "nothing can say what is running", and the caller refuses.
wa_running_identity "$INSTALL_DIR"
PREVIOUS_COMMIT="$WA_RUNNING_COMMIT"
PREVIOUS_SOURCE="$WA_RUNNING_SOURCE"
PREVIOUS_WHY="$WA_RUNNING_WHY"
PREVIOUS_DIRTY="$WA_RUNNING_DIRTY"
pre_upgrade_refuse() { # <rule> <sentence>: refuse a move nobody can prove, unless the operator recorded a reason
  if [ -n "${WA_UPGRADE_FORCE_REASON:-}" ]; then
    UPGRADE_ANCESTRY_OVERRIDE="$WA_UPGRADE_FORCE_REASON"
    say "OVERRIDE, recorded: $1; going on because WA_UPGRADE_FORCE_REASON says so"
    say "force_requested rule=$1 reason=$WA_UPGRADE_FORCE_REASON by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    return 0
  fi
  say "refused($1): $2"
  say "nothing was installed, and the running pair is untouched. To go back on purpose: 'wa update <node> --rollback' (restores the previous pair and records a pin), or set WA_UPGRADE_FORCE_REASON=<text> and the override is recorded in installed.txt"
  exit 2
}
if [ "$PREVIOUS_SOURCE" = record_mismatch ]; then
  pre_upgrade_refuse "record_not_this_binary" "the install record beside $INSTALLED is not about these bytes, so nothing can say what this node runs ($PREVIOUS_WHY)"
elif [ "$PREVIOUS_DIRTY" = true ]; then
  pre_upgrade_refuse "dirty_running_binary" "the running binary reports commit ${PREVIOUS_COMMIT:0:12} with dirty=true, so its bytes are a commit PLUS edits no commit contains - installing the candidate destroys them and no rollback brings them back"
fi
# The record as THIS script found it, captured once. `record_install` runs twice in one upgrade (after the
# swap, and again as the last write), and the second call used to re-read the file it had just written - so
# its `sha256=` named the bytes being placed and the identity branch below borrowed `commit=` from the
# PREVIOUS record, stamping the OLD commit onto the NEW bytes. Measured on the live install: five deploys
# on 2026-10-20 left `commit=255b0790` beside `source_commit_hint=5767a31b` and a 5767a31b binary, which
# `verify-deployed.sh` refused. A record this run wrote is not an independent witness; only the one it
# found is, so the comparison below reads this snapshot instead of the live file.
PREVIOUS_HASH="$(sed -n 's/^sha256=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)"
PREVIOUS_BRANCH="$(sed -n 's/^branch=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)"
# WHO called this upgrade is this script's business, not the node's. The node started below inherits this
# environment and passes it to every child it ever spawns, so a deploy's caller identity outlives the deploy:
# MEASURED 2026-10-20, the live node's environment carried `WA_UPGRADE_VIA=deploy.sh` and a 16:58 deploy's
# reason hours later, and a hand-run upgrade under it would record itself as that deploy's interim write -
# the very confusion `record_role` exists to prevent. It also made `scripts/test-deploy-record.sh` fail a
# correct tree. So read the identity once, then take it out of the environment the node will inherit.
UPGRADE_VIA_WANTED="${WA_UPGRADE_VIA:-}"
UPGRADE_REASON_WANTED="${WA_UPGRADE_REASON:-}"
unset WA_UPGRADE_VIA WA_UPGRADE_REASON
# AN OVERRIDE NEEDS ITS REASON (round-4 item 6). WA_ALLOW_UNVERIFIED_UPGRADE=1 used to be the whole override: one
# word, no sentence beside it, unlike every other override in this script (WA_UPGRADE_FORCE_REASON) and its
# siblings (ALLOW_UNPUSHED_REASON in the two publishers). An override nobody can read later is not a decision
# anyone can review, and installed.txt could not say why this node moved - the same complaint the deploy side
# answers with --force --reason. So the switch says WHAT is waived and the reason says WHY, and the reason is what
# reaches installed.txt as ancestry_override=.
if [ -n "$PREVIOUS_COMMIT" ] && [ "$PREVIOUS_COMMIT" != unknown ] && [ -z "$SOURCE_COMMIT" ]; then
  if [ "${WA_ALLOW_UNVERIFIED_UPGRADE:-}" != 1 ]; then
    say "refused(candidate_commit_unknown): the candidate $(basename "$NEW") cannot report its own build, so nothing can show whether it contains the installed commit $PREVIOUS_COMMIT - and the installed tree's HEAD is not that answer (it can be another commit entirely). Nothing was installed, and the running pair is untouched. Install a build made by the current rust/wa-host/build.rs (wa --build-info answers on it), or set WA_ALLOW_UNVERIFIED_UPGRADE=1 together with WA_UPGRADE_FORCE_REASON=<text> for an intentional operator override, and the reason is recorded in installed.txt."
  exit 2
  fi
  if [ -z "${WA_UPGRADE_FORCE_REASON:-}" ]; then
    say "refused(override_reason_required): WA_ALLOW_UNVERIFIED_UPGRADE=1 installs a candidate that cannot report its own build, so nothing can show whether it contains the installed commit $PREVIOUS_COMMIT - and an override nobody can read later is not a decision anyone can review. Say why: WA_ALLOW_UNVERIFIED_UPGRADE=1 WA_UPGRADE_FORCE_REASON=<text> (the reason is recorded in installed.txt). Nothing was installed, and the running pair is untouched. Install a build made by the current rust/wa-host/build.rs instead (wa --build-info answers on it) and no override is needed."
    exit 2
  fi
  UPGRADE_ANCESTRY_OVERRIDE="$WA_UPGRADE_FORCE_REASON"
  say "OVERRIDE, recorded: the candidate $(basename "$NEW") cannot report its own build, so nothing can show whether it contains the installed commit $PREVIOUS_COMMIT; going on because WA_ALLOW_UNVERIFIED_UPGRADE=1 and WA_UPGRADE_FORCE_REASON say so"
  say "force_requested rule=candidate_commit_unknown reason=$WA_UPGRADE_FORCE_REASON by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
fi
# A candidate that does not contain what is RUNNING is a downgrade, and the refusal lists what it would
# lose. The verdict and the wording come from scripts/lib/install-record.sh, which is also what deploy.sh,
# fleet-install.sh and bootstrap.sh ask - one rule, whichever script is replacing the node.
if [ -n "$PREVIOUS_COMMIT" ] && [ "$PREVIOUS_COMMIT" != unknown ]; then
  # The 5th argument is the RUNNING binary: it can answer "does the running build already contain the target?"
  # and that settles a running commit this checkout has never seen (the 18/11 shape).
  wa_ancestry_verdict "${SOURCE_ROOT:-}" "${SOURCE_COMMIT:-}" "$PREVIOUS_COMMIT" "${NEW:-$INSTALLED}" "$INSTALLED"
  ANCESTRY=$?
  case "$ANCESTRY" in
    0) ;;
    1)
      if [ -n "${WA_UPGRADE_FORCE_REASON:-}" ]; then
        UPGRADE_ANCESTRY_OVERRIDE="$WA_UPGRADE_FORCE_REASON"
        say "OVERRIDE, recorded: ${SOURCE_COMMIT:-the candidate} does not contain running commit ${PREVIOUS_COMMIT:0:12}; going on because WA_UPGRADE_FORCE_REASON says so"
        say "force_requested rule=node_not_contained reason=$WA_UPGRADE_FORCE_REASON by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      else
        say "refusing a candidate from ${SOURCE_COMMIT:-unknown}: it does not contain the RUNNING commit ${PREVIOUS_COMMIT} (${PREVIOUS_SOURCE} says so; ${WA_ANCESTRY_LOST_COUNT:-?} commit(s) would be lost)"
        printf '%s\n' "${WA_ANCESTRY_LOST:-  (the lost commits could not be listed)}" | sed 's/^/  lost: /'
        say "nothing was installed. To go back on purpose: 'wa update <node> --rollback' (restores the previous pair and records a pin), or set WA_UPGRADE_FORCE_REASON=<text> and the override is recorded"
        exit 2
      fi ;;
    *)
      # UNKNOWN REFUSES. "Carrying on and recording ancestry_unverified=yes" was this script's answer to a
      # verdict it could not reach, and that is the 18/11 hole in one line.
      pre_upgrade_refuse "ancestry_unknown" "nothing can establish whether this candidate goes backwards: ${WA_ANCESTRY_WHY:-the verdict answered nothing} (running commit ${PREVIOUS_COMMIT:-unknown}, ${PREVIOUS_WHY:-source unknown})" ;;
  esac
else
  # THERE IS NO ELSE IN THE OLD VERSION, AND THAT WAS THE HOLE (round-3 item 1): when nothing named the running
  # commit the ancestry question was not asked at all and the candidate was installed. A first install is the one
  # case that is not ignorance - nothing is installed here - and an install that exists but cannot identify
  # itself is UNKNOWN, which refuses unless the operator says WA_UPGRADE_FORCE_REASON=<text>.
  if wa_running_first_install; then
    say "nothing is installed at $INSTALLED - a first install, not a downgrade"
  else
    pre_upgrade_refuse "running_commit_unprovable" "${PREVIOUS_WHY:-the installed binary cannot name its own commit}, so nothing can show whether this candidate contains what is installed"
  fi
fi

# A PINNED NODE DOES NOT MOVE FORWARD FOR AN ORDINARY UPGRADE. The coordinator's gate covers `wa update <node>`;
# this one covers the install started ON the node - an upgrade run by the sentinel, by deploy.sh, or by an
# operator at a shell - because a pin that only one of them honours is a pin the next path around it undoes.
NODE_NAME="$(wa_node_name)"
PIN_STATE=0; PIN_REPORT="$(wa_node_pin_gate "$NODE_NAME" "" "${SOURCE_COMMIT:-}" "${SOURCE_ROOT:-}" 2>&1)" || PIN_STATE=$?
[ -n "$PIN_REPORT" ] && say "$PIN_REPORT"
if [ "$PIN_STATE" != 0 ]; then
  if [ -n "${WA_UPGRADE_FORCE_REASON:-}" ]; then
    UPGRADE_ANCESTRY_OVERRIDE="$WA_UPGRADE_FORCE_REASON"
    UPGRADE_PIN_OVERRIDDEN=yes
    say "OVERRIDE, recorded: $NODE_NAME is pinned and this install does not release it; going on because WA_UPGRADE_FORCE_REASON says so"
    say "force_requested rule=node_pinned reason=$WA_UPGRADE_FORCE_REASON by=$(id -un 2>/dev/null || echo unknown) at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  else
    say "refused(node_pinned): $NODE_NAME carries an active pin, so this upgrade was refused - a pin is a record that the node was put somewhere on purpose, and an ordinary install is exactly what undoes it (measured 18/11: three hand-made rollbacks did not survive the next one)."
    say "nothing was installed, and the running pair is untouched. $(wa_pin_escape "$NODE_NAME")"
    exit 2
  fi
fi

file_hash() { [ -f "$1" ] && sha256sum < "$1" 2>/dev/null | awk '{print $1}' || true; }
record_install() {
  local hash sentinel_hash upgrade_hash commit branch source_hint reason via role provenance stamp record
  hash="$(file_hash "$INSTALLED")"
  sentinel_hash="$(file_hash "$INSTALL_DIR/wa-sentinel.exe")"
  [ -n "$sentinel_hash" ] || sentinel_hash="$(file_hash "$INSTALL_DIR/wa-sentinel")"
  [ -n "$sentinel_hash" ] || sentinel_hash=missing
  upgrade_hash="$(file_hash "$INSTALL_DIR/scripts/upgrade.sh")"
  [ -n "$upgrade_hash" ] || upgrade_hash=missing
  [ -n "$hash" ] || return 1
  branch=unknown; dirty=unknown; tree=unknown; build=absent
  # THE IDENTITY IS THE BYTES'. `wa --build-info` of the binary this upgrade just placed is the only honest
  # source for commit=; the previous record's commit and the checkout's HEAD are beliefs about OTHER bytes.
  # MEASURED 18/11: an installed.txt said commit=14963b6f while the node ran a build of 8 commits that were on
  # no landed branch, and the next deploy trusted it.
  commit=""
  if UPGRADE_INFO="$(wa_build_info "$INSTALLED")"; then
    commit="$(wa_build_field "$UPGRADE_INFO" commit)"
    tree="$(wa_build_field "$UPGRADE_INFO" tree)"
    dirty="$(wa_build_field "$UPGRADE_INFO" dirty)"
    build=yes
  fi
  # A REUSED BUILD IS RESTAMPED WITH THE COMMIT BEING INSTALLED (Fable 26/11). The guard accepted the candidate
  # because its stamp names an older commit whose TREE is this tree's tree and this tree contains the running commit
  # (scripts/lib/install-record.sh, WA_ANCESTRY_REUSED). The record then has to say what is installed: the commit
  # being installed. The older stamp is NOT thrown away - it moves to source_commit_hint, where a reader can see the
  # build was reused instead of rebuilt.
  if [ -n "${WA_ANCESTRY_REUSED:-}" ] && [ "$commit" != "$WA_ANCESTRY_REUSED" ]; then
    say "restamped: ${WA_ANCESTRY_WHY:-the candidate is a reused build}; the record names the commit being installed ${WA_ANCESTRY_REUSED:0:12}"
    REUSED_BUILD_STAMP="$commit"
    commit="$WA_ANCESTRY_REUSED"
    REUSED_BUILD=1
  fi
  [ "$commit" = unknown ] && commit=""
  [ -n "$commit" ] || { commit=unknown; say "the installed binary cannot report its own build (build_info=absent): the record says commit=unknown rather than guessing"; }
  # A sentinel upgrade knows the exact installed bytes, but cannot prove that a
  # separately built binary corresponds to the checkout's current HEAD.
  source_hint="${SOURCE_COMMIT:-unknown}"
  [ -n "${REUSED_BUILD_STAMP:-}" ] && source_hint="${REUSED_BUILD_STAMP} (reused build; installed as ${commit})"
  # The record's OWN identity is reused when the bytes it names are the bytes this script is placing: its
  # `sha256=` field is that claim and it is checkable here. `-ef` covers the hard-link case (the installed
  # file IS the built file); the wider check covers a deploy's build, which is a DIFFERENT file with
  # identical bytes - the case that used to leave `record_role=final` beside `commit=unknown`, which no
  # verifier can reconcile.
  if [ -n "$PREVIOUS_HASH" ] && [ "$PREVIOUS_HASH" = "$hash" ]; then
    commit="${PREVIOUS_COMMIT:-unknown}"
    branch="${PREVIOUS_BRANCH:-unknown}"
  fi
  reason="$(printf '%s' "${UPGRADE_REASON_WANTED:-upgrade requested}" | tr '\r\n' '  ')"
  via="$(printf '%s' "${UPGRADE_VIA_WANTED:-upgrade.sh}" | tr '\r\n' '  ')"
  # WHOSE record is this? This script installs bytes and can only certify the bytes: a binary built
  # somewhere else is `source_provenance=unverified-binary`, and a sentinel upgrade may not even know
  # which commit it came from (`commit=unknown`). That is honest when this *is* the final record - a
  # hand-run upgrade - and it is INTERIM when a deploy called this script, because the deploy owns the
  # install's record: it is the party that knows the commit, and it writes the exact-commit record
  # (`record_role=final`, `source_provenance=clean-built-by-deploy`) together with the sentinel it
  # installs - which also corrects the `sentinel_sha256` here, taken before that replacement.
  #
  # `record_role` is what makes that legible instead of silent. WHY it exists: on 2026-10-02 19:30 a deploy
  # died between installing the node and its own record step (the exact cause is at the self-ship below),
  # so this interim record became the last word - installed.txt said `commit=unknown / via=upgrade.sh`
  # while the node served 2f02b4c's build - and `verify-install.sh` could only report that the installed
  # commit was unknown. With the role on disk, a verifier reads "a deploy was in flight and did not
  # finish" instead of "nobody knows".
  if [ "$via" = "deploy.sh" ]; then role=interim; else role=final; fi
  # A final record must name a commit. An upgrade that cannot name the source (or the
  # previous bytes) stays interim; the deploy is the party that writes the proved final record.
  if [ "$commit" = "unknown" ] || [ "$source_hint" = "unknown" ]; then role=interim; fi
  provenance=unverified-binary
  # MONOTONE, and this is finding F4 of the review of change/deploy-unbound: an interim write may not
  # DOWNGRADE a record that is still true. A deploy whose build is byte-identical to what is installed
  # calls this script only for the restart ("the new binary is byte-identical to ... - nothing to swap,
  # restarting it", measured on the live node on 2026-10-02), and the record it finds already says
  # `record_role=final` with `source_provenance=clean-built-by-deploy` FOR THESE EXACT BYTES. Overwriting
  # that with "a deploy was in flight" asserts a death that has not happened, and `verify-install.sh`
  # fails it by name. Nothing about what is installed changed, so the role and the provenance are kept -
  # the record is refreshed around them (at/via/reason/hashes), which is what lets a LATER death be seen.
  # A new binary still gets interim, because that is the fact then.
  if [ "$via" = "deploy.sh" ] \
     && [ "$(sed -n 's/^record_role=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)" = "final" ] \
     && [ "$(sed -n 's/^source_provenance=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)" = "clean-built-by-deploy" ] \
     && [ "$(sed -n 's/^sha256=//p' "$INSTALL_DIR/installed.txt" 2>/dev/null | head -1)" = "$hash" ]; then
    role=final
    provenance=clean-built-by-deploy
  fi
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  record="$INSTALL_DIR/.installed.txt.$$"
  printf 'commit=%s\nbranch=%s\ndirty=%s\nsha256=%s\nsentinel_sha256=%s\nupgrade_sha256=%s\nsource_commit_hint=%s\nsource_provenance=%s\nrecord_role=%s\nvia=%s\nat=%s\nreason=%s\n' \
    "$commit" "$branch" "$dirty" "$hash" "$sentinel_hash" "$upgrade_hash" "$source_hint" "$provenance" "$role" "$via" "$stamp" "$reason" > "$record"
  {
    printf 'tree=%s\nbuild_info=%s\n' "$tree" "$build"
    # WHICH LUA THIS NODE RUNS, as a fact on disk and not only inside the binary. A tree-less install has no
    # lua-core/manifest.txt to read, so the Lua it runs is the one the binary EMBEDS, and the release's own
    # manifest names that tree (lua_inputs=). `lua_tree=` is the commit whose Lua is running - the same field
    # a fast-path deploy writes - so `wa --version` names it (rust/wa-host/src/build_info.rs install_label)
    # and a cover shows up as exactly what it is: the bytes are one commit's, the Lua another's.
    if [ -n "$COVER_LUA_VERIFIED" ]; then
      printf 'lua_inputs=%s\ncover_lua_verified=yes\n' "$COVER_LUA_INPUTS"
    fi
    if [ -n "$COVER_COMMIT" ]; then
      printf 'binary_source_commit=%s\n' "$COVER_COMMIT"
    fi
    # THE BYTES' OWN COMMIT, when the record names another one (GATE 1, 03/12): a reused build is restamped above, and
    # the commit its bytes were built from is the second truth - the field deploy.sh's record already uses for it
    # (binary_commit=), which verify-install holds against the parts manifest's programs_commit.
    if [ -n "${REUSED_BUILD_STAMP:-}" ] && [ "$REUSED_BUILD_STAMP" != "$commit" ]; then
      printf 'binary_commit=%s\n' "$REUSED_BUILD_STAMP"
    fi
    if [ -n "${UPGRADE_ANCESTRY_OVERRIDE:-}" ]; then
      printf 'ancestry_override=%s\nancestry_override_by=%s\nancestry_override_at=%s\n' \
        "$(printf '%s' "$UPGRADE_ANCESTRY_OVERRIDE" | tr '\r\n' '  ')" "$(id -un 2>/dev/null || echo unknown)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi
    if [ "${ANCESTRY:-0}" = 2 ]; then printf 'ancestry_unverified=yes\n'; fi
    true
  } >> "$record" \
    && { if [ -L "${TARGET_DIR:-$INSTALL_DIR}/installed.txt" ]; then
           # A node on a version folder holds the record as a LINK into current (slice (b), requirement 4). Writing
           # over it would replace the link with a regular file and let the pointer and the record disagree again, so
           # this refuses BY NAME - and it does it with a plain test, not by sourcing a library from inside a
           # function (Fable 25/11: the source and the call ran on every install, switch off included, and a
           # tree-less release bundle has no lib/versions.sh).
           rm -f "$record"
           say "version_record_is_a_link: ${TARGET_DIR:-$INSTALL_DIR}/installed.txt points at the current version; write the record into the staging tree (WA_VERSION_STAGING)"
           return 1
         fi
         mv -f "$record" "${TARGET_DIR:-$INSTALL_DIR}/installed.txt"; }
}

health() { curl -s -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || true; }

pid_on_port() {
  local pid="" root="${WA_PROC_ROOT:-/proc}" hex inodes inode fd target found
  if [ "$WINDOWS" = "1" ]; then
    # `netstat -ano` rather than `Get-NetTCPConnection`. Both answer the same question, but PowerShell
    # costs ~600ms to start while netstat costs ~40ms - and this is called in a poll loop, so the
    # difference is the difference between a fast upgrade and a slow one. The port is matched as the
    # *local* address only: a row whose remote port happens to match is a different connection.
    netstat -ano -p TCP 2>/dev/null | awk -v p=":$PORT" '
      $1 == "TCP" && $2 ~ p"$" && $4 == "LISTENING" { print $5; exit }' | tr -d '\r'
    return 0
  fi
  if command -v ss >/dev/null 2>&1; then
    pid="$(ss -ltnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p {print $NF}' | sed 's/.*pid=\([0-9]*\).*/\1/' | head -1)"
    if [ -n "$pid" ]; then printf '%s' "$pid"; return 0; fi
  fi
  # The kernel's own answer, for an image that ships no `ss`: /proc/net/tcp{,6} names the listening
  # socket by inode, and the inode is matched against each process's descriptors. Without this, an
  # upgrade on such a machine found no listener, never stopped the old node, started a second one that
  # could not bind :$PORT, read health from the process it had failed to stop, and rolled back saying
  # the new binary "did not come up" (2026-10-28 on this node's own deploy).
  hex="$(printf '%04X' "$PORT" 2>/dev/null)"
  if [ -n "$hex" ] && [ -d "$root/net" ]; then
    inodes="$(awk -v want="$hex" 'FNR>1 { split($2, addr, ":"); if (addr[2]==want && $4=="0A") print $10 }' \
      "$root/net/tcp" "$root/net/tcp6" 2>/dev/null | sort -u)"
    for inode in $inodes; do
      [ -n "$inode" ] || continue
      for fd in "$root"/*/fd/*; do
        [ -L "$fd" ] || continue
        target="$(readlink "$fd" 2>/dev/null)" || continue
        [ "$target" = "socket:[$inode]" ] || continue
        found="${fd#"$root"/}"
        printf '%s' "${found%%/*}"
        return 0
      done
    done
  fi
  printf ''
}

# Is anything listening on a port? The same question `pid_on_port` answers, but it must be cheap: this
# one is polled while waiting for a port to come free or answer, and a PowerShell spawn per poll made
# the wait longer than the thing being waited for.
port_busy() {
  local root="${WA_PROC_ROOT:-/proc}" hex
  if [ "$WINDOWS" = "1" ]; then
    netstat -ano -p TCP 2>/dev/null | awk -v p=":$1" '$1 == "TCP" && $2 ~ p"$" && $4 == "LISTENING" { found = 1 } END { exit !found }'
    return 0
  fi
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | grep -q ":$1 " && return 0
  fi
  # Same gap as `pid_on_port`: without `ss` this answered "free" about a port the old node held, which is
  # how an upgrade installed over a running process and then failed to bind behind it.
  hex="$(printf '%04X' "$1" 2>/dev/null)"
  [ -n "$hex" ] && [ -d "$root/net" ] || return 1
  awk -v want="$hex" 'FNR>1 { split($2, addr, ":"); if (addr[2]==want && $4=="0A") { found = 1 } } END { exit !found }' \
    "$root/net/tcp" "$root/net/tcp6" 2>/dev/null
}

# Who owns a listener on a port, if anyone. An empty answer is not the same as `port_busy`'s "free":
# it is "no live owner can be named", the state a killed process leaves behind while the stack reaps
# its socket (Windows reports the LISTENING row with an empty pid column). Callers that stop a node
# must wait on ownership, not on the row disappearing - measured 2026-11-03 on this node: five
# installs refused on a row with no pid, while a scratch node on the same machine freed its port in
# 138-176 ms.
port_holder() {
  netstat -ano -p TCP 2>/dev/null | awk -v p=":$1" '$1 == "TCP" && $2 ~ p"$" && $4 == "LISTENING" { print $5; exit }' | tr -d '\r'
}

# The scratch port must be one nothing else is using. 8800 is the client bridge of the node already
# running, so a check on it answers whether or not the new binary works at all - which is exactly what
# happened: a text file "answered", was installed, and only the rollback saved the node.
free_port() {
  local candidate=$((PORT + 3))
  for _ in $(seq 1 20); do
    # `port_busy` rather than its own PowerShell probe: 20 candidate ports each costing a PowerShell
    # start was ~12s of pure process overhead in the worst case, for a question netstat answers in 40ms.
    if ! port_busy "$candidate"; then
      echo "$candidate"; return 0
    fi
    candidate=$((candidate + 1))
  done
  echo "$((PORT + 3))"
}
SCRATCH_PORT="$(free_port)"
SCRATCH_CLIENT=$((SCRATCH_PORT + 1))

SCRATCH_HOME="$(mktemp -d)"
SCRATCH_DB="$SCRATCH_HOME/scratch.db"
# A build that has already answered on a scratch port is not proved again. The proof exists to catch
# a binary that cannot start, and a binary cannot un-start: the same bytes answer the same way. So the
# verdict is cached against the file's hash, which takes the ~20s worst-case spawn-and-poll off every
# upgrade after the first. Only a *positive* verdict is cached - a build that failed to answer is
# retried, because the failure may have been a busy machine rather than the binary.
PROOF_CACHE="$INSTALL_DIR/.upgrade-proof"
NEW_HASH=""
if command -v sha256sum >/dev/null 2>&1; then
  NEW_HASH="$(sha256sum < "$NEW" 2>/dev/null | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  NEW_HASH="$(shasum -a 256 < "$NEW" 2>/dev/null | awk '{print $1}')"
fi
PROVED_ALREADY=0
if [ -n "$NEW_HASH" ] && [ -f "$PROOF_CACHE" ]; then
  # One hash per line. Compared with grep -F so a hash is matched as data, never as a pattern.
  if grep -qF "$NEW_HASH" "$PROOF_CACHE" 2>/dev/null; then PROVED_ALREADY=1; fi
fi

if [ "$PROVED_ALREADY" = "1" ]; then
  say "this build already answered on a scratch port (hash ${NEW_HASH%${NEW_HASH#??????}}...) - skipping the proof"
else
say "checking $NEW answers on scratch port $SCRATCH_PORT before it goes near the running node"
# The proof node is a throwaway: it must not announce itself to the fleet. Inheriting the rendezvous
# made every deploy register a fresh key that no one could ever remove (the stale-node pile, 04/11).
# FROM A FIXED CWD, never the callers. A node starts in whatever directory it is launched from, and
# its graph scheduler may register an OS watch over that tree; on a home that links into a
# 713k-directory checkout that walk held /health for 60-150 s (measured on openclaw, 21/11). This
# probe decides whether a build is installed, so it must measure the BUILD, not the directory the
# operator happened to run the upgrade from. The install directory is fixed, small, and present
# because it is where the candidate is going.
( cd "$INSTALL_DIR" 2>/dev/null || cd "${TMPDIR:-/tmp}" 2>/dev/null || cd / ; exec env -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY WASM_AGENT_MANAGED=0 WASM_AGENT_HOME="$SCRATCH_HOME" "$NEW" serve --port "$SCRATCH_PORT" --client-port "$SCRATCH_CLIENT" --db "$SCRATCH_DB" >"$SCRATCH_HOME/out.log" 2>&1 ) &
SCRATCH_PID=$!
ok=0
# Polled in tenths rather than halves: the measured cold start is ~55ms, so a 500ms tick spent most of
# its life asleep after a node that was already up. The deadline is the same wall-clock, just measured
# finely, so a slow machine is still given its full 20 seconds.
for _ in $(seq 1 200); do
  # Both: the process must still be alive, and its port must answer. The port alone can be answered by
  # something else - a text file cannot stay alive as a process.
  if ! kill -0 "$SCRATCH_PID" 2>/dev/null; then break; fi
  if curl -s -m 2 "http://127.0.0.1:$SCRATCH_PORT/health" >/dev/null 2>&1; then ok=1; break; fi
  sleep 0.1
done
kill "$SCRATCH_PID" 2>/dev/null
wait "$SCRATCH_PID" 2>/dev/null
if [ "$ok" != "1" ]; then
  say "the new binary did not answer /health on a scratch port - not installing it"
  tail -6 "$SCRATCH_HOME/out.log" 2>/dev/null | sed 's/^/    /'
  rm -rf "$SCRATCH_HOME"
  exit 1
fi
rm -rf "$SCRATCH_HOME"
# Recorded only after the verdict is final, so an interrupted run cannot leave a hash it never proved.
# The file is trimmed to the last 20 hashes: it records recent builds, it is not a ledger.
if [ -n "$NEW_HASH" ]; then
  { tail -19 "$PROOF_CACHE" 2>/dev/null; echo "$NEW_HASH"; } > "$PROOF_CACHE.tmp" 2>/dev/null \
    && mv -f "$PROOF_CACHE.tmp" "$PROOF_CACHE" 2>/dev/null
fi
say "it answers"
fi

# --- 1b. prove the candidate can run native code mode before it replaces the node ------------------
# `/health` answering says the process starts; it says nothing about the embedded sandbox. The binary this
# refused to check on 2026-10-22 answered health perfectly and then failed every run with
# `codemode_not_ready`, because it had been built without assets. The proof is the same one deploy.sh runs:
# the candidate executes the pinned guest and returns 42, or it is not installed.
# deploy.sh hands over the hash of bytes its shipping build already ran this exact check on
# (WA_UPGRADE_EMBEDDED_PROVEN, 29/10): the same bytes answer the same way, so they are not run a third time.
CODEMODE_CHECK="$SOURCE_ROOT/scripts/check-embedded-runtime.lua"
if [ -n "$NEW_HASH" ] && [ "${WA_UPGRADE_EMBEDDED_PROVEN:-}" = "$NEW_HASH" ]; then
  say "native code-mode assets already proven on these bytes by the deploy's shipping build"
elif [ -z "$SOURCE_ROOT" ] || [ ! -f "$CODEMODE_CHECK" ]; then
  say "warning: no check-embedded-runtime.lua beside the candidate's source checkout; its embedded code mode is not proven"
else
  CHECK_HOME="$(mktemp -d)"
  CHECK_ROOT="$SOURCE_ROOT"; CHECK_SCRIPT="$CODEMODE_CHECK"; CHECK_HOME_ARG="$CHECK_HOME"
  if command -v cygpath >/dev/null 2>&1; then
    CHECK_ROOT="$(cygpath -w "$CHECK_ROOT")"; CHECK_SCRIPT="$(cygpath -w "$CHECK_SCRIPT")"; CHECK_HOME_ARG="$(cygpath -w "$CHECK_HOME")"
  fi
  say "proving the candidate runs embedded native code mode"
  # The installed Lua tree (deploy.sh swaps <install>/lua-core in before calling this) is what the
  # restarted node will run, so the candidate is proven against it; the binary uses it only when it
  # verifies (pins + capability digest), and falls back to its compiled-in copy otherwise.
  CHECK_TREE=""
  [ -f "$INSTALL_DIR/lua-core/manifest.txt" ] && CHECK_TREE="$INSTALL_DIR/lua-core"
  if command -v cygpath >/dev/null 2>&1 && [ -n "$CHECK_TREE" ]; then CHECK_TREE="$(cygpath -w "$CHECK_TREE")"; fi
  if WA_LUA_TREE="$CHECK_TREE" WASM_AGENT_HOME="$CHECK_HOME_ARG" WASM_AGENT_LUA_ROOT='' \
    WA_EMBEDDED_SOURCE_ROOT="$CHECK_ROOT" WA_SCRIPT="$CHECK_SCRIPT" \
    "$NEW" --db "$CHECK_HOME_ARG/embedded.db" >"$CHECK_HOME/check.log" 2>&1; then
    say "native code-mode assets proven"
  else
    tail -6 "$CHECK_HOME/check.log" 2>/dev/null | sed 's/^/    /'
    rm -rf "$CHECK_HOME"
    say "the candidate cannot run embedded native code mode - not installing it"
    exit 1
  fi
  rm -rf "$CHECK_HOME"
fi

# --- 1c. THE PARTS OF THIS COMMIT: resolved and proven BEFORE anything is touched ----------------
# Everything above is read-only; the next steps wait for idle and then replace the program. A commit is not one
# file: it is the program, the scripts beside it, the Lua tree, the UI and the skills. So the parts are resolved
# here and their absence is a refusal HERE - the old install still whole, still answering - and they are SHIPPED
# after the swap by install_parts below, because a part shipped before a refused swap would be the same split in
# the other direction. Where they come from, in order: WA_UPGRADE_PARTS_DIR, the candidate's own checkout
# ($SOURCE_ROOT - a candidate built in a tree carries that tree's scripts), and this script's parent ($ROOT: the
# tree a deploy runs from, or a release directory that carries parts).
UPGRADE_PARTS_DIR=""
UPGRADE_PARTS_UI=""
UPGRADE_PARTS_COMMIT=""
UPGRADE_STAGE=""
if [ -z "$SHIPPED_LIB" ] && [ "${WA_UPGRADE_PARTS_KEPT:-0}" != "1" ]; then
  # FAIL CLOSED ON THE LIBRARY TOO (amend 5): a warning and an upgrade that goes on is the split with a note.
  say "refused(shipped_lib_missing): scripts/lib/shipped-manifest.sh is not beside this upgrade (looked at $ROOT/scripts/lib and $(dirname "$0")/lib), so the parts of the commit it installs cannot be named, shipped or recorded - and an install that cannot say what it is becomes an install of two commits. A deploy ships this lib beside upgrade.sh; until one has, say the parts are deliberately kept (WA_UPGRADE_PARTS_KEPT=1) and verify-install will name the split. Nothing was installed; the running node is untouched."
  exit 2
fi
cleanup_stage() {
  [ -n "${UPGRADE_STAGE:-}" ] || return 0
  [ -f "$UPGRADE_STAGE" ] || return 0
  while IFS=$'\t' read -r _s _r _staged _dst; do [ -n "${_staged:-}" ] && rm -f "$_staged"; done < "$UPGRADE_STAGE"
  rm -f "$UPGRADE_STAGE"
}
if [ -n "$SHIPPED_LIB" ]; then
  # UI assets land at <install>/ui/<asset> unless a caller moved the UI; when it did, the manifest cannot name them
  # by an install-relative path and says nothing rather than something false.
  if [ "${UI_DIR%/}" = "${INSTALL_DIR%/}/ui" ]; then
    for _ui in $UI_FILES; do UPGRADE_PARTS_UI="$UPGRADE_PARTS_UI ui/$_ui"; done
    for _ui in $UI_FONT_FILES $UI_TERMINAL_FILES; do UPGRADE_PARTS_UI="$UPGRADE_PARTS_UI ui/$_ui"; done
  fi
  for _parts in "${WA_UPGRADE_PARTS_DIR:-}" "$SOURCE_ROOT" "$ROOT"; do
    [ -n "$_parts" ] || continue
    [ -f "$_parts/scripts/deploy-shipped.json" ] && { UPGRADE_PARTS_DIR="$_parts"; break; }
  done
  if [ -z "$UPGRADE_PARTS_DIR" ]; then
    if [ "${WA_UPGRADE_PARTS_KEPT:-0}" = "1" ]; then
      say "parts KEPT by request (WA_UPGRADE_PARTS_KEPT=1): this run ships the program and its UI, keeps the scripts, jobs and components it found, and the install is NOT one commit - verify-install names the commit of every part"
    elif [ ! -f "$INSTALL_DIR/scripts/deploy-shipped.json" ]; then
      # AN INSTALL THAT HAS NEVER HELD THE DECLARED PARTS cannot be split: there is no other commit's script beside
      # the program to leave behind, so the program is installed alone and NO manifest claims otherwise. Every
      # install this rule is for carries <install>/scripts/deploy-shipped.json.
      say "no parts tree handed and this install holds no declared parts set (<install>/scripts/deploy-shipped.json is absent): the program is installed alone and nothing beside it can be another commit's - no manifest is written, and verify-install says the install names no parts"
    else
      say "refused(parts_unavailable): the commit this upgrade installs was handed no parts tree (looked for scripts/deploy-shipped.json under ${WA_UPGRADE_PARTS_DIR:-<unset>}, ${SOURCE_ROOT:-<no candidate checkout>} and $ROOT). Shipping the program and leaving another commit's scripts beside it is the drift this path exists to stop. Pass the tree (WA_UPGRADE_PARTS_DIR=<tree>), or say the parts are deliberately kept (WA_UPGRADE_PARTS_KEPT=1). Nothing was installed; the running node is untouched and still answering."
      exit 2
    fi
  else
    case "$SHIPPED_NODE" in
      '') say "refused(parts_node_missing): the parts of ${UPGRADE_PARTS_DIR} are declared in JSON and nothing here can read it (no node beside this upgrade), so what this commit must ship cannot be told. Nothing was installed."; exit 2 ;;
    esac
    UPGRADE_UNUSABLE="$(wa_shipped_unusable_parts "$UPGRADE_PARTS_DIR" "$SHIPPED_NODE")"
    if [ -n "$UPGRADE_UNUSABLE" ]; then
      say "refused(parts_incomplete): $UPGRADE_PARTS_DIR declares these parts and cannot supply them: $(printf '%s' "$UPGRADE_UNUSABLE" | tr '\n' ' ' | tr ';' ' '). Half an install is not an install. Nothing was installed; the running node is untouched and still answering."
      exit 2
    fi
    # ONE COMMIT IS CHECKED, NOT ASSERTED (amend 1). The parts must BE the commit the program is: a checkout at
    # another commit, or one whose declared parts are modified, would ship another commit's scripts under this
    # commit's name - the drift this mission exists for, with a manifest that says it is fine.
    # IN A GIT WORK TREE GIT ANSWERS, AND A STAMP THAT DISAGREES IS REFUSED (amend SMALL, 15:46Z): a stale
    # parts-commit.txt beside a checkout used to win, and the dirty check was then skipped with it.
    UPGRADE_PARTS_COMMIT=""
    _parts_commit_out="$(wa_shipped_parts_commit "$UPGRADE_PARTS_DIR")"; _parts_commit_rc=$?
    case "$_parts_commit_rc" in
      0) UPGRADE_PARTS_COMMIT="$_parts_commit_out" ;;
      2) say "refused(parts_stamp_conflict: git $(printf '%s' "$_parts_commit_out" | head -1), stamp $(printf '%s' "$_parts_commit_out" | tail -1)): $UPGRADE_PARTS_DIR is a checkout whose parts-commit.txt names another commit - one of the two is stale, and which bytes these are cannot be told. Remove the stamp, or use a bundle. Nothing was installed."; exit 2 ;;
      *) UPGRADE_PARTS_COMMIT="" ;;
    esac
    UPGRADE_BINARY_COMMIT="$(wa_build_info "$NEW" 2>/dev/null | sed -n 's/^commit=//p' | head -1 | tr -d '[:space:]')"
    # A REUSED BUILD is restamped with the commit being installed (install-record.sh, WA_ANCESTRY_REUSED): the
    # commit of the parts is then that one, not the older stamp the bytes carry.
    [ -n "${WA_ANCESTRY_REUSED:-}" ] && UPGRADE_BINARY_COMMIT="$WA_ANCESTRY_REUSED"
    if [ -z "$UPGRADE_PARTS_COMMIT" ]; then
      say "refused(parts_commit_unknown): $UPGRADE_PARTS_DIR carries no .git and no $WA_SHIPPED_STAMP, so which commit its files are cannot be told, and shipping them under ${UPGRADE_BINARY_COMMIT:0:12}'s name would be exactly the drift this path exists to stop. A release bundle carries $WA_SHIPPED_STAMP beside its parts. Nothing was installed."
      exit 2
    fi
    case "$UPGRADE_BINARY_COMMIT" in
      ''|unknown) say "refused(parts_other_commit: binary unknown, parts $UPGRADE_PARTS_COMMIT): the candidate cannot name its own build, so whether these parts are its commit cannot be checked. Nothing was installed; the running node is untouched."; exit 2 ;;
    esac
    if [ "$UPGRADE_PARTS_COMMIT" != "$UPGRADE_BINARY_COMMIT" ]; then
      say "refused(parts_other_commit: binary $UPGRADE_BINARY_COMMIT, parts $UPGRADE_PARTS_COMMIT): $UPGRADE_PARTS_DIR is that commit's tree, and this program is another one's - shipping its scripts under this commit's name is the drift this path exists to stop. Deploy the parts tree of ${UPGRADE_BINARY_COMMIT:0:12}, or say the parts are deliberately kept (WA_UPGRADE_PARTS_KEPT=1). Nothing was installed; the running node is untouched."
      exit 2
    fi
    UPGRADE_DIRTY="$(wa_shipped_parts_dirty "$UPGRADE_PARTS_DIR" "$SHIPPED_NODE")"
    if [ -n "$UPGRADE_DIRTY" ]; then
      say "refused(parts_dirty): $UPGRADE_PARTS_DIR declares these parts and its checkout has modified them: $(printf '%s' "$UPGRADE_DIRTY" | tr '\n' ' '). A part that is not the commit's bytes is another commit's part wearing this commit's name. Commit or revert them, or say the parts are deliberately kept (WA_UPGRADE_PARTS_KEPT=1). Nothing was installed; the running node is untouched."
      exit 2
    fi
    # STAGE EVERY PART BEFORE THE SWAP (amend 2): after it, only renames - so a part that cannot be copied refuses
    # while the old install is still whole, instead of exiting 3 with a new program beside old scripts.
    UPGRADE_STAGE="$INSTALL_DIR/.parts-stage.$$"
    if ! _stage_out="$(wa_shipped_stage_parts "$UPGRADE_PARTS_DIR" "$INSTALL_DIR" "$HOME_DIR" "$SHIPPED_NODE" "$UPGRADE_PARTS_UI" "$UPGRADE_STAGE" 2>&1)"; then
      say "refused(parts_unstageable): $UPGRADE_PARTS_DIR could not be staged beside the install: $_stage_out. Nothing was installed; the running node is untouched and still answering."
      cleanup_stage
      exit 2
    fi
    # THE SKILLS ARE PART OF THE SAME COMMIT TOO: when the candidate was not built in a tree, the parts tree this run
    # was handed is where its skills come from. Set here, after every earlier use of SOURCE_ROOT (ancestry, pins,
    # the code-mode proof), so nothing above changes its meaning.
    [ -n "$SOURCE_ROOT" ] || SOURCE_ROOT="$UPGRADE_PARTS_DIR"
    say "parts of this commit staged (${UPGRADE_PARTS_COMMIT:0:12}): $UPGRADE_PARTS_DIR, $_stage_out files of $(wa_shipped_declared "$UPGRADE_PARTS_DIR" "$SHIPPED_NODE" | wc -l | tr -d ' ') declared ($UPGRADE_STAGE)"
  fi
fi
install_parts() {
  # RENAMES ONLY FROM HERE (amend 2), then the manifest, then the removals this commit implies (amend 3) - computed
  # as (the PREVIOUS manifest's install rels) minus (the NEW manifest's install rels), because the manifest is the one
  # owner of what this commit's install contains (amend A, 15:46Z: a keep-list built from the declared set alone
  # deleted the programs, the UI and the Lua tree on the second upgrade). A rename that still fails writes the
  # TRUTH: the program's commit, and every part whose bytes are another commit's, named.
  local _parts_out="" _commit="${COMMIT:-}" _prev_rels="" _programs=""
  [ -n "$SHIPPED_LIB" ] || return 0
  [ -n "$UPGRADE_PARTS_DIR" ] || return 0
  # THE PARTS ARE NAMED AFTER THE PARTS (GATE 1, Fable 03/12). This took the PROGRAM's build stamp, so a staged-tree
  # node given a release binary of an earlier commit (same compiled inputs, a reused build restamped above) had its
  # tree-at-e449e58a parts recorded as 896df's, and verify-install read installed.txt (commit=e449e58a) against a
  # manifest naming 896df: "the parts and the record name one commit" FAIL on a clean update (avell rehearsal 2, G2).
  # The commit of the parts is the one the check above PROVED (UPGRADE_PARTS_COMMIT, equal to the restamped
  # binary commit); the program's own stamp is the second truth and is written beside it as programs_commit.
  _programs="$(wa_build_info "$INSTALL_DIR/${EXE:-wa}" 2>/dev/null | sed -n 's/^commit=//p' | head -1 | tr -d '[:space:]')"
  case "$_programs" in unknown) _programs="" ;; esac
  [ -n "$_commit" ] || _commit="${UPGRADE_PARTS_COMMIT:-}"
  [ -n "$_commit" ] || _commit="$_programs"
  [ -n "$_commit" ] || _commit="${SOURCE_COMMIT:-unknown}"
  # WHAT THE INSTALL HELD BEFORE THIS RUN, captured before a single rename: the removal set is this minus the new
  # manifest, and it is read from the manifest, never from a list of declared files.
  _prev_rels="$INSTALL_DIR/.parts-prev.$$"
  wa_shipped_manifest_rels "$INSTALL_DIR" install > "$_prev_rels" 2>/dev/null || : > "$_prev_rels"
  if [ -n "$UPGRADE_STAGE" ] && [ -f "$UPGRADE_STAGE" ]; then
    if _parts_out="$(wa_shipped_promote_parts "$INSTALL_DIR" "$HOME_DIR" "$UPGRADE_STAGE" 2>&1)"; then
      [ -z "$_parts_out" ] || printf '%s\n' "$_parts_out" | sed 's/^/deploy: /'
    else
      printf '%s\n' "$_parts_out" | sed 's/^/deploy: /'
      say "node upgraded, but a part could not be renamed into place, so this install is NOT one commit"
      WA_SHIPPED_TRUTH=1 wa_shipped_manifest_write "$UPGRADE_PARTS_DIR" "$INSTALL_DIR" "$HOME_DIR" "$_commit" "$SHIPPED_NODE" "$UPGRADE_PARTS_UI" "$UPGRADE_PARTS_DIR" "$_programs" >/dev/null 2>&1 || true
      cleanup_stage
      rm -f "$_prev_rels"
      return 1
    fi
  fi
  if ! _parts_out="$(wa_shipped_manifest_write "$UPGRADE_PARTS_DIR" "$INSTALL_DIR" "$HOME_DIR" "$_commit" "$SHIPPED_NODE" "$UPGRADE_PARTS_UI" "$UPGRADE_PARTS_DIR" "$_programs" 2>&1)"; then
    say "node upgraded, but the parts recorded are not the ones $_commit declares, so the install is NOT one commit: $_parts_out"
    cleanup_stage
    rm -f "$_prev_rels"
    return 1
  fi
  # THE REMOVALS, AFTER the new manifest exists: a file the new manifest does not name is a file this commit does not
  # install. A part it names - a program, a UI file, lua-core/manifest.txt - is never touched.
  wa_shipped_retire_parts "$INSTALL_DIR" "$_prev_rels" 2>&1 | sed 's/^/deploy: /'
  rm -f "$_prev_rels"
  say "installed the parts of $_commit beside the program: $(wa_shipped_commit "$INSTALL_DIR")"
  return 0
}

# --- 2. wait for the node to be idle, so no turn is interrupted ----------------------------------
# --- the upgrade's own state, readable while it happens -------------------------------------------
# /health publishes this file as `upgrading`, so the window can draw a progress bar and say "restarting"
# instead of "lost the local node" - and a reader can tell an install in progress from a dead node.
UPGRADE_PHASE=waiting
phase() {
  UPGRADE_PHASE="$1"
  printf '{"state":"%s","phase":"%s","at":"%s","from":"%s","to":"%s"}\n' \
    "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${PREVIOUS_COMMIT:-unknown}" "${COMMIT:-unknown}" \
    > "$INSTALL_DIR/deploy-state.json.tmp" 2>/dev/null \
    && mv -f "$INSTALL_DIR/deploy-state.json.tmp" "$INSTALL_DIR/deploy-state.json" 2>/dev/null
}
finish() {
  _rc=$?
  cleanup_stage 2>/dev/null || true
  if [ "$_rc" -eq 0 ]; then phase done complete; else phase failed "$UPGRADE_PHASE"; fi
}
# The deploy-pending signal (lua/core/deploy_pause.lua). Written BEFORE the wait, so a running turn can
# reach a step boundary and pause instead of making the install wait for the whole turn to end - or
# dying inside the swap. It carries its own BOUND and is removed on every exit: a crashed installer must
# not freeze the node's sessions, and the reader ignores a marker past its bound anyway.
DEPLOY_SIGNAL_DIR="${WASM_AGENT_DATA:-${WASM_AGENT_HOME:-$HOME}/.wasm-agent}"
DEPLOY_SIGNAL_LIB="$(dirname "$0")/lib/deploy-signal.sh"
[ -f "$DEPLOY_SIGNAL_LIB" ] || DEPLOY_SIGNAL_LIB="$INSTALL_DIR/scripts/lib/deploy-signal.sh"
if [ -f "$DEPLOY_SIGNAL_LIB" ]; then
  . "$DEPLOY_SIGNAL_LIB"
else
  say "the deploy-pending signal library is missing ($DEPLOY_SIGNAL_LIB): running turns will not be asked to pause, and the wait has only its bound"
fi
DEPLOY_IDLE_BOUND="${WA_DEPLOY_IDLE_BOUND:-1800}"
case "$DEPLOY_IDLE_BOUND" in ''|*[!0-9]*|0) DEPLOY_IDLE_BOUND=1800 ;; esac
if command -v wa_deploy_signal_write >/dev/null 2>&1; then
  wa_deploy_signal_write "$DEPLOY_SIGNAL_DIR" "${PREVIOUS_COMMIT:-unknown}" "${COMMIT:-unknown}" "$DEPLOY_IDLE_BOUND" "upgrade.sh"     || say "could not write the deploy-pending signal in $DEPLOY_SIGNAL_DIR: this wait will not be shortened by sessions pausing"
fi
clear_deploy_signal() { command -v wa_deploy_signal_clear >/dev/null 2>&1 && wa_deploy_signal_clear "$DEPLOY_SIGNAL_DIR"; }
trap 'finish; clear_deploy_signal' EXIT
# The marker is `queued`, NOT `upgrading`, until the stop actually begins. Writing `upgrading` here was a
# self-deadlock, measured on 2026-10-22: the node derives node_state from this file, the idle gate reads
# node_state, so the installer announced an install the gate would then wait forever to see finish - and
# the window drew a "waiting" bar that never moved. `upgrading` starts at the stop, when it is true.
#
# `waiting_for_idle` is its own state, not "queued": the measured failure (2026-11-10, wasm_the_first)
# was a deploy that waited 14 and 37 minutes while a watchdog called it silent. A reader that sees this
# state knows three things - nothing has been stopped, sessions have been asked to pause, and the bound
# by which they should reach a boundary is DEPLOY_IDLE_BOUND - and the watchdog can report the wait
# instead of a silence.
phase waiting_for_idle waiting
say "deploy pending: asked every running turn to pause after its current step (bound ${DEPLOY_IDLE_BOUND}s); waiting for the node to become idle"
waited=0
FINE_TICKS=0
IDLE_BOUND_REPORTED=0
IDLE_WAIT_STARTED="$(date +%s)"
# however the wait ends - idle, a refusal, the bound - its wall-clock seconds are recorded once
record_idle_wait() {
  [ -n "${IDLE_WAIT_STARTED:-}" ] || return 0
  wa_update_times_idle "$INSTALL_DIR" "$(( $(date +%s) - IDLE_WAIT_STARTED ))"
  IDLE_WAIT_STARTED=""
}

# ONE predicate from ONE snapshot. /health publishes `node_state`, derived from a single read of runs,
# queue, subagents and workers. The four independent greps this replaces could each pass while a different
# field was busy, and on 2026-10-22 that stopped a node under a live turn (`lost the local node mid-run`).
node_is_idle() {
  # `serde_json` sorts object keys, so the field is an OBJECT whose "state" is not first:
  #   "node_state":{"busy_threads":0,"queue":0,"state":"idle",...}
  # Grepping for `"node_state":"idle"` can never match, and neither can an ordered
  # `"subagents":{"active":0,"queued":0,"running":0}`. Both were wrong, which made this gate blind to
  # idle on every deploy since node_state was added - measured 2026-10-22 in upgrade-wait.log: 266 polls,
  # idle_ticks=0, node_state empty. Match the KEY, never its position.
  if printf '%s' "$1" | grep -q '"node_state":{[^}]*"state":"idle"'; then return 0; fi
  if printf '%s' "$1" | grep -q '"node_state":'; then return 1; fi   # busy / upgrading / restarting
  # A node older than node_state: require every fact to hold in the SAME payload, order-independent.
  printf '%s' "$1" | grep -q '"runs":\[\]' || return 1
  printf '%s' "$1" | grep -q '"queue":0' || return 1
  printf '%s' "$1" | grep -q '"subagents":{[^}]*"active":0' || return 1
  printf '%s' "$1" | grep -q '"subagents":{[^}]*"running":0' || return 1
  printf '%s' "$1" | grep -q '"subagents":{[^}]*"queued":0' || return 1
  if printf '%s' "$1" | grep -q '"label":"POST /chat'; then return 1; fi
  return 0
}
idle_ticks=0
# The coarse tick, whole seconds. 5 by default; a machine whose deploys are an edit loop (the laptop sandbox,
# through <home>/.wasm-agent/build.env) may shorten it: three idle polls are still the debounce, so an idle
# node is entered after 2 ticks instead of 10 s (29/10).
IDLE_POLL="${WA_UPGRADE_IDLE_POLL:-5}"
case "$IDLE_POLL" in ''|*[!0-9]*|0) IDLE_POLL=5 ;; esac
# When the node was last seen making progress. The deadline below is measured from here, not from the
# start, so a long turn that is still alive is waited on and only a worker that has stopped reporting
# fails. `WA_IDLE_MAX_SECONDS` (default 0 = no cap) is an operator's hard wall-clock bound.
progress_at=0
IDLE_MAX="${WA_IDLE_MAX_SECONDS:-0}"
polls=0
while :; do
  state="$(health)"
  # Every poll is recorded to a FILE, never to stdout. Measured twice on 2026-10-22: an installer logged
  # one line and then went silent for 40 minutes, and a wait and a wedge were indistinguishable because
  # the only channel was the parent's pipe. This trail names the poll the run died on.
  polls=$((polls + 1))
  printf '%s poll=%s state=waiting_for_idle bound=%ss waited=%ss idle_ticks=%s node_state=%s bytes=%s\n' "$(date +%H:%M:%S%z)" "$polls" "$DEPLOY_IDLE_BOUND" "$waited" "$idle_ticks" \
    "$(printf '%s' "$state" | sed -n 's/.*"node_state":{[^}]*"state":"\([a-z]*\)".*/\1/p' | head -1)" "${#state}" \
    >> "${WAIT_LOG:-$INSTALL_DIR/upgrade-wait.log}" 2>/dev/null
  if [ "$polls" -gt "${WA_IDLE_MAX_POLLS:-1440}" ]; then
    say "gave up after $polls polls (WA_IDLE_MAX_POLLS); not upgrading. Trail: ${WAIT_LOG:-$INSTALL_DIR/upgrade-wait.log}"
    record_idle_wait; exit 1
  fi
  if [ -z "$state" ]; then say "the node is not answering - nothing to wait for"; break; fi
  if node_is_idle "$state"; then
    # A debounce, not a delay for its own sake: a turn that starts a moment after the previous one ended
    # must not be killed in the gap. Three consecutive idle polls is a stable quiet, not one lucky read.
    idle_ticks=$((idle_ticks + 1))
    [ "$idle_ticks" -ge 3 ] && break
  else
    idle_ticks=0
  fi
  # A long turn is not a wedged one. Waiting is bounded by *lack of progress*, not by wall time: a run
  # whose worker is still reporting is doing work, and interrupting it because fifteen minutes passed
  # is how a legitimate 40-minute turn made every queued upgrade wait 900s, fail, and be retried while
  # the node stayed busy. Only a worker that has stopped reporting counts toward the deadline.
  case "$state" in
    *'"worker":"alive"'*) progress_at=$waited ;;
  esac
  if [ "$((waited - progress_at))" -ge "$IDLE_TIMEOUT" ]; then
    say "the worker has not reported progress for ${IDLE_TIMEOUT}s; not upgrading under a stalled turn"
    record_idle_wait; exit 1
  fi
  if [ "$IDLE_MAX" -gt 0 ] && [ "$waited" -ge "$IDLE_MAX" ]; then
    say "still busy after ${IDLE_MAX}s (WA_IDLE_MAX_SECONDS); not upgrading"
    record_idle_wait; exit 1
  fi
  # The waiting state's own bound. A session from this build pauses at its next step boundary and the
  # node goes idle in seconds; a session from an older binary cannot see the marker and would make this
  # wait as long as its turn lasts - the 14- and 37-minute waits measured on wasm_the_first. The bound
  # is its own reported state, and exceeding it refuses WITHOUT touching the node: nothing is stopped,
  # no turn is killed, and the operator gets a named decision instead of a silent wait.
  if [ "$IDLE_BOUND_REPORTED" = "0" ] && [ "$waited" -ge "$DEPLOY_IDLE_BOUND" ]; then
    IDLE_BOUND_REPORTED=1
    phase waiting_for_idle bound_exceeded
    say "no session reached a step boundary within ${DEPLOY_IDLE_BOUND}s (WA_DEPLOY_IDLE_BOUND); the deploy-pending signal is ${DEPLOY_SIGNAL}"
    if [ "${WA_DEPLOY_IDLE_BOUND_STRICT:-1}" = "1" ]; then
      say "not installing: the node, its turns and its files are untouched. A session on a binary older than lua/core/deploy_pause.lua cannot pause; finish or stop it, or raise WA_DEPLOY_IDLE_BOUND (and set WA_DEPLOY_IDLE_BOUND_STRICT=0 to wait without a bound)."
      record_idle_wait; exit 1
    fi
    say "continuing to wait without a bound (WA_DEPLOY_IDLE_BOUND_STRICT=0)"
  fi
  [ $((waited % 30)) -eq 0 ] && say "  busy after ${waited}s; waiting for the turn to finish"
  # Two cadences, because the two situations are different. A long turn should not be polled 50 times a
  # minute - that is noise in the log and in the node's queue. But the *last* moment, when the turn has
  # just ended, is exactly when a fixed 5s tick costs 5s of outage for nothing: the swap cannot start
  # until the poll notices. So once the node has been seen busy for a while, poll finely.
  #
  # The counter is whole seconds and the sleep is derived from it, so the number in the log is the
  # number that elapsed. It used to sleep 0.5s and increment by 1, which advanced twice as fast as the
  # clock: `IDLE_TIMEOUT=900` gave up after ~450 real seconds while saying 900, so the message named a
  # deadline that had not passed. Two ticks, one second, counted once - no compensating arithmetic.
  if [ "$waited" -ge 10 ]; then
    sleep 0.5
    FINE_TICKS=$((FINE_TICKS + 1))
    if [ $((FINE_TICKS % 2)) -eq 0 ]; then waited=$((waited + 1)); fi
  else
    sleep "$IDLE_POLL"
    waited=$((waited + IDLE_POLL))
  fi
done
record_idle_wait

# --- 3. swap, restart, verify, roll back if the new one does not come up -------------------------
# One supervisor. When a sentinel watches this node it is the one that stops and starts it: it holds the
# node's lifecycle record (sentinel/node.json), restarts a node that is down, and hands the binding
# transport over from an open CLI. This script starting its own node beside it raced the sentinel's
# autostart and verified the wrong pid (serve.pid vs node.json) - every self-deploy rolled back
# (2026-10-28, three times). Supervised, this script swaps the files and asks for the restart.
SUPERVISED=0
if [ "$WINDOWS" != "1" ] && sentinel_supervises "$INSTALL_DIR"; then SUPERVISED=1; fi

# --- 2c. WA_WATCHDOG=1: the watchdog owns the kernel's pid, so it owns the switch (docs/KERNEL.md) ----
# Default OFF. With it on, the restart below stops being this script's job: one command verifies the pin,
# stages the bytes, proves them on a spare port, switches only after the new kernel answers /health, and puts
# the previous binary back BY ITSELF if it does not - including when it dies shortly after answering, because
# the watchdog keeps the old binary until the new one has stayed up. The proofs above (sections 1 and 1b) still
# run: they are what refuses to touch the node for bytes that cannot start at all.
#
# What does NOT change: the idle gate above, the install record below, and `serve.pid` (written from the
# watchdog's own `kernel.pid`, so the install tooling keeps reading the pid that is actually listening).
WATCHDOG=0
WATCHDOG_HOME="${WA_WATCHDOG_HOME:-$HOME_DIR/watchdog}"
WATCHDOG_BIN=""
if [ "${WA_WATCHDOG:-0}" = 1 ]; then
  for candidate in "${WA_WATCHDOG_BIN:-}" "$INSTALL_DIR/wa-watchdog.exe" "$INSTALL_DIR/wa-watchdog"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] && WATCHDOG_BIN="$candidate" && break
  done
  # Falling back to the old restart silently is exactly the "I turned it on and nothing changed" failure this
  # repository refuses everywhere else. A requested mode that is unavailable is a refusal.
  [ -n "$WATCHDOG_BIN" ] || { say "WA_WATCHDOG=1 but no wa-watchdog is installed ($INSTALL_DIR/wa-watchdog[.exe]); refusing rather than restarting the old way"; exit 2; }
  WATCHDOG=1
  [ -n "$NEW_HASH" ] || { say "WA_WATCHDOG=1 but these bytes have no sha256 (no sha256sum/shasum here), and a swap without a pin is refused by the watchdog; install the bytes without the watchdog instead"; exit 2; }
  say "the watchdog ($(basename "$WATCHDOG_BIN")) owns the switch: verify, stage, prove on a spare port, roll back by itself"
fi
# A POSIX path handed to a native Windows process is unusable (AGENTS.md, "Never hand a POSIX path").
wd_native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
[ "$TURN_OWNER" = "cli" ] && [ "$SUPERVISED" = "0" ] && [ "${WA_WATCHDOG:-0}" != 1 ] && { say "refused: an upgrade from a CLI turn needs a sentinel supervising the node (wa-sentinel start)"; exit 2; }
SENTINEL_DIR=""
# Ask the sentinel to restart the node and wait for its record. 0 = it is back.
sentinel_restart() {
  local out id rec=""
  out="$("$INSTALL_DIR/wa-sentinel" request restart --reason "$1" 2>&1)" || { say "the sentinel refused the restart: $out"; return 1; }
  id="$(printf '%s\n' "$out" | sed -n 's#.*/requests/\([^/ ]*\)\.json.*#\1#p' | head -1)"
  SENTINEL_DIR="$(printf '%s\n' "$out" | sed -n 's#.*[: ]\(/[^ ]*\)/requests/[^/ ]*\.json.*#\1#p' | head -1)"
  [ -n "$id" ] && [ -n "$SENTINEL_DIR" ] || { say "could not read the restart request: $out"; return 1; }
  say "the sentinel restarts the node (request $id)"
  for _ in $(seq 1 1200); do
    for folder in done failed; do
      [ -f "$SENTINEL_DIR/$folder/$id.json" ] && { rec="$SENTINEL_DIR/$folder/$id.json"; break 2; }
    done
    sleep 0.25
  done
  [ -n "$rec" ] || { say "the sentinel did not settle the restart within 300s"; return 1; }
  grep -q '"ok":true' "$rec" || { say "the sentinel's restart failed: $(sed -n 's/.*"detail":"\([^"]*\)".*/\1/p' "$rec")"; return 1; }
  return 0
}
sentinel_node_pid() { sed -n 's/.*"pid":\([0-9]*\).*/\1/p' "$SENTINEL_DIR/node.json" 2>/dev/null | head -1; }
# WHICH PID THE NODE ANSWERS ON, AFTER THE RESTART THIS RUN ASKED FOR (06/12). The sentinel's own record is the
# first answer, and it is GONE on exactly this path: a restart the sentinel hands to the unit manager stops the
# node, and its stop clears node.json (rust/wa-sentinel/src/main.rs:1140 -> instance::clear_record), because a
# node the unit manager starts is no longer the sentinel's child. MEASURED 06/12 08:22 local: a full build of
# ff317a2c1 installed, the node came back as pid 595794, and the comparison below ran against an empty record and
# rolled the good install back to c5942982. With no record the answer is the one every other reader uses
# (scripts/lib/service-target.sh): the unit MainPID, else the process that holds the port. Pure, so a row proves it
# without restarting anything (scripts/test-upgrade-recorded-pid.sh).
# wa-upgrade-recorded-pid: begin
upgrade_recorded_pid() {
  local answer=""
  [ "${SUPERVISED:-0}" = "1" ] && answer="$(sentinel_node_pid)"
  if [ -z "$answer" ]; then
    WA_NODE_PID=""; WA_NODE_PID_SOURCE=none; WA_NODE_PID_CLAIM=""; WA_NODE_UNIT=""
    wa_read_node_pid
    answer="$WA_NODE_PID"
  fi
  printf '%s' "$answer"
}
# wa-upgrade-recorded-pid: end
OLD_PID="$(pid_on_port)"
# Supervising the watcher is not owning the node: on openclaw the node is wa-serve.service and the sentinel
# only watches it, so a restart handed to the sentinel was refused ("refusing to adopt pid ... serve.pid
# records ...") and the deploy rolled back (28/10). The sentinel takes the restart only when its own record
# names the running node (or nothing runs).
if [ "$SUPERVISED" = "1" ] && [ -n "$OLD_PID" ]; then
  OWNED="$(sed -n 's/.*"pid":\([0-9]*\).*/\1/p' "${WASM_AGENT_HOME:-$HOME}/.wasm-agent/sentinel/node.json" 2>/dev/null | head -1)"
  if [ "$OWNED" != "$OLD_PID" ]; then
    say "the sentinel watches this node but did not start it (its record: ${OWNED:-none}, running: $OLD_PID) - not handing it the restart"
    SUPERVISED=0
  fi
fi
# A node that is a systemd unit of its own with Restart=always (openclaw: wa-serve.service, User=ubuntu):
# killing it before the swap makes systemd start the OLD binary again at once, and the port this script
# then waits on never frees; starting a second node beside it collides. So the swap comes first and the
# old process is then ended - systemd starts the new binary. Read from the process's own cgroup.
MANAGED_UNIT=""
MANAGED_RESTART=exit   # the cgroup path proves Restart=always, so ending the pid IS the unit restart
if [ "$WATCHDOG" = "0" ] && [ "$SUPERVISED" = "0" ] && [ "$WINDOWS" != "1" ] && [ -n "$OLD_PID" ] && [ -r "/proc/$OLD_PID/cgroup" ]; then
  unit="$(sed -n 's#^0::.*/\([^/]*\.service\)$#\1#p' "/proc/$OLD_PID/cgroup" | head -1)"
  case "$(sed -n 's#^0::/\(user\)\.slice/.*#\1#p' "/proc/$OLD_PID/cgroup")" in user) scope="--user" ;; *) scope="" ;; esac
  if [ -n "$unit" ] && [ "$(systemctl $scope show -p Restart --value "$unit" 2>/dev/null)" = "always" ]; then
    MANAGED_UNIT="$unit"
    say "the node is $unit (Restart=always): swap first, then end pid $OLD_PID and let systemd start the new binary"
  fi
fi
# THE SAME QUESTION, ASKED THE ONE WAY (02/12): the shared answer (scripts/lib/service-target.sh) asks the
# unit in the scope the unit lives in. When it says a unit owns this node's pid, this node is managed even
# where the cgroup read above cannot see it (a container, a fixture, a supervisor that is not systemd) - one
# answer, and the cgroup is only how it is spelled when /proc is there.
if [ -z "$MANAGED_UNIT" ] && [ "$WATCHDOG" = "0" ] && [ "$SUPERVISED" = "0" ] && [ "$WINDOWS" != "1" ]; then
  if command -v wa_read_node_pid >/dev/null 2>&1; then
    WA_NODE_PID=""; WA_NODE_PID_SOURCE=none; WA_NODE_PID_CLAIM=""; WA_NODE_UNIT=""
    wa_read_node_pid
    if [ "$WA_NODE_PID_SOURCE" = "unit" ]; then
      MANAGED_UNIT="$WA_NODE_UNIT"
      MANAGED_RESTART=systemctl
      say "the node is $MANAGED_UNIT: swap first, then ask systemd to restart it and read its MainPID back"
    fi
  fi
fi
# UNDER A UNIT NOBODY WRITES serve.pid (02/12). systemd's MainPID is the node; a copy beside the install is a
# second answer, and it goes stale the moment systemd restarts the node on its own (measured on avell: the file
# named 2335382 from the upgrade that had restarted the unit, while the unit's MainPID was 1133 after the next
# boot, with nothing to rewrite it). So the upgrade REMOVES the copy it finds instead of updating it: rewriting
# it on start would keep a second answer alive for every reader that has not learned to ask systemd.
record_node_pid() { # <pid> - the one writer, and a no-op while a unit owns the node
  if [ -n "$MANAGED_UNIT" ]; then
    if [ -e "$INSTALL_DIR/serve.pid" ]; then
      rm -f "$INSTALL_DIR/serve.pid" && say "not writing serve.pid: $MANAGED_UNIT owns this node's pid, so the file is removed rather than kept as a second answer"
    fi
    return 0
  fi
  printf '%s\n' "$1" > "$INSTALL_DIR/serve.pid"
}
if [ -n "$MANAGED_UNIT" ] && [ -e "$INSTALL_DIR/serve.pid" ]; then
  rm -f "$INSTALL_DIR/serve.pid" && say "removed serve.pid: $MANAGED_UNIT owns this node's pid, so a copy of it would be a second answer"
fi
# Wait for a listener that is not $1 and answers /health; prints its pid.
wait_new_listener() {
  local old="$1" pid
  for _ in $(seq 1 900); do
    pid="$(pid_on_port)"
    # Only a number is a pid: while the new process is binding, the probe can print the socket's own
    # address ("0.0.0.0:*"), and that was recorded as the pid and failed the check (openclaw, 28/10).
    case "$pid" in ''|*[!0-9]*) sleep 0.1; continue ;; esac
    if [ "$pid" != "$old" ]; then case "$(health)" in *'"ok":true'*) printf '%s' "$pid"; return 0 ;; esac; fi
    sleep 0.1
  done
  return 1
}
# Ask systemd to restart the unit that owns the node, then read back the MainPID it reports: that pid, and only
# that pid, counts once /health answers from it. WHY THIS EXISTS (Fable 02/12 14:40Z): a unit discovered by the
# shared answer has NOT been proved to restart the node on exit - only the /proc cgroup path checked
# Restart=always - so "end the pid and let systemd start the new binary" was a guess there. Killing a pid a
# unit does not restart leaves the node down; asking the unit is the supported path either way, and the policy
# is said out loud, because an empty Restart= is exactly the case where the guess was wrong.
unit_restart_and_pid() {
  local scope policy pid
  scope="$(wa_service_scope "$MANAGED_UNIT" 2>/dev/null || true)"
  if [ -n "$scope" ]; then
    policy="$(systemctl --user show -p Restart --value "$MANAGED_UNIT" 2>/dev/null | tr -d '\r')"
  else
    policy="$(systemctl show -p Restart --value "$MANAGED_UNIT" 2>/dev/null | tr -d '\r')"
  fi
  case "$policy" in
    always) say "$MANAGED_UNIT has Restart=$policy and would come back by itself; asking systemd to restart it anyway, so the pid that answers is its own" ;;
    *)      say "$MANAGED_UNIT has Restart=${policy:-none}, so ending the pid would leave the node down: restarting the unit with systemctl" ;;
  esac
  if [ -n "$scope" ]; then systemctl --user restart "$MANAGED_UNIT" 2>&1 | sed 's/^/    /'
  else systemctl restart "$MANAGED_UNIT" 2>&1 | sed 's/^/    /'; fi
  for _ in $(seq 1 900); do
    pid="$(wa_service_pid "$MANAGED_UNIT")"
    case "$pid" in ''|*[!0-9]*) sleep 0.1; continue ;; esac
    [ "$pid" = "${OLD_PID:-}" ] && { sleep 0.1; continue; }
    case "$(health)" in *'"ok":true'*) printf '%s' "$pid"; return 0 ;; esac
    sleep 0.1
  done
  return 1
}

phase upgrading stopping
if [ "$WATCHDOG" = "1" ]; then say "the watchdog stops pid $OLD_PID only after the new kernel has answered /health (and puts it back if it does not)"
elif [ "$SUPERVISED" = "1" ]; then [ -n "$OLD_PID" ] && say "the sentinel will stop the node (pid $OLD_PID) once the files are swapped"
elif [ -n "$MANAGED_UNIT" ]; then say "pid $OLD_PID is ended after the swap; $MANAGED_UNIT starts the new binary"
else [ -n "$OLD_PID" ] && say "stopping the node (pid $OLD_PID, by pid - never by image name)"; fi
BACKUP="$INSTALLED.pre-upgrade"
cp -f "$INSTALLED" "$BACKUP" 2>/dev/null && cmp -s "$INSTALLED" "$BACKUP" || { say "cannot verify recovery binary; not stopping the node"; exit 1; }
if [ -d "$SOURCE_UI" ] && [ "$SOURCE_UI" != "$UI_DIR" ]; then
  # EVERY ASSET THE RELEASE CARRIES IS BACKED UP, the faces included, and the ones a release must carry are
  # checked HERE - before the node is touched. A release that loads fonts.css and does not ship it would leave
  # a node serving a stylesheet 404 and no bundle for 'wa setup fonts' (fonts-install item 1, 21/11).
  for asset in $UI_FILES; do
    [ -f "$SOURCE_UI/$asset" ] || { say "missing release UI asset: $asset"; exit 1; }
  done
  # A RELEASE THAT SHIPS ui/fonts.css MUST SHIP THE FACES IT NAMES, checked HERE - before the node is touched.
  # The faces as a group are optional (ui/fonts/ arrived on 21/11, and a rollback to an earlier release must
  # still install), but a release whose own stylesheet asks for fonts/JetBrainsMono-Regular.ttf and does not
  # carry it serves a 404 for the page's own font and leaves 'wa setup fonts' - whose whole job is copying those
  # faces - with nothing to copy. That is the measured failure (fonts-install item 1, 21/11). The names come
  # from the release's OWN fonts.css, so what is required is exactly what that release asks the browser to load.
  if [ -f "$SOURCE_UI/fonts.css" ]; then
    # Only url(...) values name a face: the stylesheet's own comments mention "ui/fonts/" and "assets/fonts/",
    # and reading those as faces refused every install of main as "missing fonts/" (21/11, land249).
    for face in $(sed 's#/\*.*\*/##g' "$SOURCE_UI/fonts.css" | grep -o 'url([^)]*fonts/[^)]*)' \
        | sed -e 's#^url(##' -e 's#)$##' -e 's#^["'"'"']##' -e 's#["'"'"']$##' | sort -u); do
      [ -f "$SOURCE_UI/$face" ] || { say "missing release UI asset: $face (named by the release's own fonts.css)"; exit 1; }
    done
  fi
  for asset in $(ui_closure recoverable); do
    ui_asset_present "$asset" || continue
    mkdir -p "$UI_DIR/$(dirname "$asset")"
    [ ! -f "$UI_DIR/$asset" ] || cp -f "$UI_DIR/$asset" "$UI_DIR/$asset.pre-upgrade" || exit 1
  done
fi
# Stopping the node is the watchdog's job when it is on: it holds the pid, and it stops the old kernel only
# after the new one has answered /health. A script that killed the node here first would take the node down
# for the whole swap and defeat the point (measured: the watchdog correctly saw its kernel die and restarted
# it with backoff while this script was still preparing the swap).
if [ -n "$OLD_PID" ] && [ "$SUPERVISED" = "0" ] && [ -z "$MANAGED_UNIT" ] && [ "$WATCHDOG" = "0" ]; then
  if [ "$WINDOWS" = "1" ]; then
    # The tree, not the pid. `Stop-Process -Id` reaches the node, but any handle to its listening socket
    # that the node handed elsewhere keeps :$PORT LISTENING after the process is gone, and the refusal
    # below then blames "another listener" nobody can name. Measured on this machine (2026-11-03): three
    # consecutive installs stopped the node and refused at the port check, while a scratch node started
    # and stopped the same way released the port in 176 ms and PROCESS_TERMINATE on the live node was
    # granted. `taskkill /T` takes the tree, which is the only thing that reaches whatever else holds it.
    # Risk: it also ends a shell the node had left running - the installer has already passed the idle
    # gate, and the node that owned those shells is being replaced anyway.
    MSYS_NO_PATHCONV=1 taskkill /PID "$OLD_PID" /T /F >/dev/null 2>&1 || true
  else
    kill "$OLD_PID" 2>/dev/null
  fi
  # Wait for the port to be free rather than sleeping a fixed two seconds. Measured: the process is
  # gone in ~150ms, so the fixed sleep was ~1.8s of outage per upgrade that nothing needed. This waits
  # for the actual condition - and, unlike a sleep, it cannot be too short on a loaded machine.
  #
  # The condition is "no live pid owns the port", not "port_busy is false". A LISTENING row with no
  # owning pid is not another listener, and refusing on it invents an occupant nobody can name: five
  # installs on this Windows node (2026-11-03) stopped the node, waited, and refused with
  # `still occupied by pid ;` while netstat showed either no row at all or one with an empty pid. That
  # row is the killed node's socket still being reaped by the stack - a scratch node on the same
  # machine releases the port in 138-176 ms even with live client connections. What this script can
  # observe is ownership; whether the port is bindable is proved downstream by the new node's own bind
  # and health check, which rolls this install back by name.
  for _ in $(seq 1 1200); do
    [ -z "$(port_holder "$PORT")" ] && break
    sleep 0.05
  done
  if [ -n "$(port_holder "$PORT")" ]; then
    say "port $PORT is still held by pid $(port_holder "$PORT"); refusing to overwrite or kill another listener"
    exit 1
  fi
  if port_busy "$PORT"; then
    say "port $PORT is LISTENING with no owning pid - the old listener is still being reaped; starting the new node, whose bind and health check prove the port"
  fi
  # The same process holds a *second* listener, and a node that starts while it is still taken spends two
  # seconds per retry waiting for it. Measured on this node's own deploy (2026-10-28): twelve retries on
  # /proc/net/tcp's 127.0.0.1:8800, printed as "[client] bind ... Address already in use", and the health
  # deadline below ran out while the node was in fact about to answer. Waiting for the port frees the
  # start; the deadline change below covers the ownership handover that follows it.
  for _ in $(seq 1 400); do
    port_busy "$CLIENT_PORT" || break
    sleep 0.05
  done
fi

start_node() {
  local binary="$1"
  if [ "$WINDOWS" = "1" ]; then
    # PowerShell cannot use a POSIX path: passing one to -WorkingDirectory fails the whole start, and
    # the node then stays down while the script reports that the binary "did not come up" - which is
    # true and misleading in equal measure. Convert, or fail loudly here.
    local work win_binary
    work="$(cygpath -w "$RUNTIME_ROOT" 2>/dev/null || echo "$RUNTIME_ROOT")"
    win_binary="$(cygpath -w "$binary" 2>/dev/null || echo "$binary")"
    # A POSIX path handed to a native Windows process is silently unusable: the node starts, cannot read
    # index.html, falls through to the API routes, and answers 404 for / - so the window shows "not found",
    # runs no JavaScript, and looks like a dead shell. That cost an afternoon and three wrong diagnoses.
    # Converted here, at the boundary, because this is where a shell path becomes a Windows argument.
    ui_argument="$UI_DIR"
    if command -v cygpath >/dev/null 2>&1; then ui_argument="$(cygpath -w "$UI_DIR")"; fi
    # A UNIT THAT OWNS THE NODE WRITES NO PID FILE (02/12): systemd records the pid itself, and a copy goes
    # stale on the next boot. Without a unit, the launcher records the pid it just started - that is the record.
    local win_pid win_record
    win_pid="$(cygpath -w "$INSTALL_DIR/serve.pid")"
    win_record=""
    [ -z "$MANAGED_UNIT" ] && win_record="; [IO.File]::WriteAllText('$win_pid', [string]\$deployChild.Id)"
    powershell.exe -NoProfile -Command "\$deployChild = Start-Process -FilePath '$win_binary' -ArgumentList @('serve','--port','$PORT','--client-port','$CLIENT_PORT','--ui','$ui_argument') -WorkingDirectory '$work' -WindowStyle Hidden -PassThru$win_record" 2>/dev/null
  else
    (cd "$RUNTIME_ROOT" && { nohup "$binary" serve --port "$PORT" --client-port "$CLIENT_PORT" --ui "$UI_DIR" >>"$HOME_DIR/node.log" 2>&1 & if [ -z "$MANAGED_UNIT" ]; then echo $! > "$INSTALL_DIR/serve.pid"; fi; })
  fi
}

wait_health() {
  # Tenths, not halves: the measured cold start is ~55ms, so this loop's own tick was the longest part
  # of bringing the node back. The deadline is 90s (900 * 0.1s), not the old 20s (200 * 0.1s), because
  # 20s declared failure exactly when the node was about to answer. A start behind a dying predecessor
  # waits on two things that are the node's own, not this script's: its client-port bind retries (2s each,
  # twelve of them observed) and `binding_transport_already_owned: the owner did not yield within 20s`,
  # its documented ownership handover. Both together outlast 20s, so the upgrade rolled a working binary
  # back and told the operator it 'did not come up' (2026-10-28). A node that is genuinely dead still
  # fails, only 70s later; a node that is coming up is no longer called dead.
  for _ in $(seq 1 900); do
    case "$(health)" in *'"ok":true'*) return 0 ;; esac
    sleep 0.1
  done
  return 1
}

# STAGE ONLY (WA_VERSION_STAGING set): write the program, this very script and the install's record into the
# staging tree, then stop. NOTHING of the live install is touched and the node is NOT restarted here: the deploy
# seals the staging tree (scripts/version-install.sh: one folder, one pointer rename) and restarts the node after
# the pointer already names the new version, which is what makes the rollback a pointer move instead of a copy.
if [ "$TARGET_DIR" != "$INSTALL_DIR" ]; then
  [ -d "$TARGET_DIR" ] || { say "WA_VERSION_STAGING=$TARGET_DIR is not a directory"; exit 1; }
  mkdir -p "$TARGET_DIR/scripts" || { say "cannot write the staging tree $TARGET_DIR"; exit 1; }
  { cp -f "$NEW" "$TARGET_DIR/$EXE.new" && mv -f "$TARGET_DIR/$EXE.new" "$TARGET_DIR/$EXE"; } \
    || { rm -f "$TARGET_DIR/$EXE.new"; say "cannot stage the program in $TARGET_DIR"; exit 1; }
  chmod 0755 "$TARGET_DIR/$EXE" 2>/dev/null || true
  # BOTH OR NEITHER: the terminal program lands in the same guarded step. A staging tree with a node and
  # no `wa-term` would be sealed, pointed at and restarted into term_program_missing.
  TERM_NAME="wa-term"; case "$EXE" in *.exe) TERM_NAME="wa-term.exe" ;; esac
  { cp -f "$NEW_TERM" "$TARGET_DIR/$TERM_NAME.new" && mv -f "$TARGET_DIR/$TERM_NAME.new" "$TARGET_DIR/$TERM_NAME"; } \
    || { rm -f "$TARGET_DIR/$TERM_NAME.new"; say "cannot stage $TERM_NAME in $TARGET_DIR"; exit 1; }
  chmod 0755 "$TARGET_DIR/$TERM_NAME" 2>/dev/null || true
  # THE SUPERVISOR IS SEALED WITH IT (P0, 27/11): `wa` runs it for every bash/operations call, so a sealed tree without
  # it installs a node that answers nothing - the pair rule of line 185, applied to the staging tree.
  # IT IS COPIED FROM BESIDE THE CANDIDATE, never demanded of the tree: a staging directory starts EMPTY, so a check for
  # a file nothing writes could only refuse. Measured 2026-11-27: staging exited 1 with wa/wa-term/scripts already
  # written, so a version could be staged only to never be sealed. One block, one copy, then the check is a verification.
  SUPERVISOR_NAME="wa-operations-supervisor"; case "$EXE" in *.exe) SUPERVISOR_NAME="wa-operations-supervisor.exe" ;; esac
  CANDIDATE_SUPERVISOR="$(dirname "$NEW")/$SUPERVISOR_NAME"
  [ -f "$CANDIDATE_SUPERVISOR" ] || { say "refused(operations_supervisor_missing): $CANDIDATE_SUPERVISOR is not beside $NEW, so nothing was staged"; exit 1; }
  { cp -f "$CANDIDATE_SUPERVISOR" "$TARGET_DIR/$SUPERVISOR_NAME.new"       && mv -f "$TARGET_DIR/$SUPERVISOR_NAME.new" "$TARGET_DIR/$SUPERVISOR_NAME"; }     || { rm -f "$TARGET_DIR/$SUPERVISOR_NAME.new"; say "cannot stage $SUPERVISOR_NAME in $TARGET_DIR"; exit 1; }
  chmod 0755 "$TARGET_DIR/$SUPERVISOR_NAME" 2>/dev/null || true
  { cp -f "$0" "$TARGET_DIR/scripts/upgrade.sh.new.$$" \
      && mv -f "$TARGET_DIR/scripts/upgrade.sh.new.$$" "$TARGET_DIR/scripts/upgrade.sh"; } 2>/dev/null || true
  # THE RECORD is written by the SAME writer as the live path (record_installed), which targets TARGET_DIR: with
  # staging it lands as a real file in the tree that will be sealed, and it is never written over a link (fix 6).
  # THE RECORD HAS ONE WRITER - deploy.sh's record_installed, exported by the deploy that starts this script.
  # Invoked directly (a row, an operator, anything that is not the deploy) no writer is in the environment,
  # and this line used to die with "record_installed: command not found" AFTER the program was staged: a
  # staging tree with binaries and no record, reported as a missing command rather than a missing record.
  if declare -F record_installed >/dev/null 2>&1; then
    record_installed || { say "cannot stage the install record in $TARGET_DIR"; exit 1; }
  else
    record_commit="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || printf 'unknown')"
    { printf 'commit=%s
' "$record_commit"
      printf 'via=upgrade.sh
at=%s
' "$(date -u +%FT%TZ)"
    } > "$TARGET_DIR/installed.txt" || { say "cannot stage the install record in $TARGET_DIR"; exit 1; }
    say "staged a minimal install record (no record_installed in this environment: not started by the deploy)"
  fi
  say "staged in $TARGET_DIR (program, upgrade.sh, record); the deploy seals it and moves the pointer before the restart"
  exit 0
fi

# wa-upgrade-keep-pair: begin
# 3e. KEEP THE PAIR THIS INSTALL REPLACES (item 4 of the rollback brief, 03/12).
#
# MEASURED 03/12 in the avell update rehearsal: ~/.local/bin/rollback/ still held the pair from 01/12
# (5d7a2ec19) although 81611d2a was installed since, because THIS script - the path `wa update` runs -
# never refreshed it. scripts/deploy.sh kept it inline; the writer is one library now
# (scripts/lib/rollback-pair.sh) and both installers call it immediately before they replace anything, so a
# rollback restores the pair the LAST install replaced and not one two installs old.
#
# A staging run (WA_VERSION_STAGING, sealed by the deploy) keeps nothing here: the tree it writes is not an
# install yet, and its rollback is the pointer move the deploy owns.
#
# ONE KEEPER (C1 read fix 2, Fable 03/12): this is the ONLY keep on every path that swaps through this script -
# scripts/deploy.sh no longer keeps before handing over. The deploy names the commit it installs
# (WA_UPGRADE_INSTALL_COMMIT), so replaced_by= is that commit and not the candidate binary's own (they differ on a
# Lua-only deploy, which reuses the binary); a hand run of this script falls back to the candidate's commit. The
# version-folder deploy keeps the pair itself before ITS swap (the pointer move) and says so with
# WA_UPGRADE_PAIR_KEPT - this run then only restarts, and keeping here would keep the NEW pair over the old one.
if [ "$TARGET_DIR" = "$INSTALL_DIR" ] && [ -z "${WA_UPGRADE_PAIR_KEPT:-}" ]; then
  if [ -z "${WA_ROLLBACK_PAIR_LIB:-}" ]; then
    for candidate in "$ROOT/scripts/lib/rollback-pair.sh" "$(dirname "$0")/lib/rollback-pair.sh"; do
      [ -f "$candidate" ] && WA_ROLLBACK_PAIR_LIB="$candidate" && break
    done
  fi
  if [ -n "${WA_ROLLBACK_PAIR_LIB:-}" ] && . "$WA_ROLLBACK_PAIR_LIB"; then :; fi
  if command -v wa_rollback_pair_keep >/dev/null 2>&1; then
    kept_by="${WA_UPGRADE_INSTALL_COMMIT:-${SOURCE_COMMIT:-unknown}}"
    # The tree of the install being replaced: a deploy has already moved it to lua-core.prev and names it
    # (WA_UPGRADE_REPLACED_LUA_TREE; "none" when that install had no tree); a hand run replaces no tree, so the
    # keeper's default - the tree beside the binary - is that install's tree.
    # The config directory is named so the skills the replaced install shipped are kept with it (R8): a rollback puts
    # back every part verify-install judges, and the skills are judged there.
    WA_ROLLBACK_CONFIG_DIR="${HOME_DIR:-}" wa_rollback_pair_keep "$INSTALL_DIR" "$kept_by" "${WA_UPGRADE_REPLACED_LUA_TREE:-}"; kept_rc=$?
    case "$kept_rc" in
      0) say "kept the pair this install replaces in $INSTALL_DIR/rollback (replaced_by=$kept_by)${WA_ROLLBACK_PAIR_UNVERIFIED:+ - kept UNVERIFIED, there was no pair to protect: $WA_ROLLBACK_PAIR_UNVERIFIED}" ;;
      3) : ;;  # a first install: nothing to keep, and that is not a failure
      # R7 ruling 2 (Fable 03/12): the kept pair is replaced only by a DIFFERENT, verified, previous install.
      6|7) say "kept pair untouched: ${WA_ROLLBACK_PAIR_WHY:-rc=$kept_rc}" ;;
      *) say "could not keep the pair this install replaces (rc=$kept_rc); the install continues and a rollback will say rollback_incomplete" ;;
    esac
  else
    say "warning: scripts/lib/rollback-pair.sh is not beside this upgrade, so the pair this install replaces was not kept; a rollback of it will say rollback_unavailable"
  fi
fi
# wa-upgrade-keep-pair: end

# Copy rather than move: the caller's build tree keeps its binary, and a failed swap has something to
# roll back to. If they are already the same file - a hard link, which is how an installed binary and
# its build output often relate - there is nothing to copy and `cp` says so as an error.
SWAP_OK=1
if [ "$NEW" -ef "$INSTALLED" ]; then
  say "the new binary is already the installed one ($INSTALLED) - nothing to swap, restarting it"
elif cmp -s "$NEW" "$INSTALLED"; then
  # Same bytes, different file: copying would only move the mtime, which nothing should read as a change.
  say "the new binary is byte-identical to $INSTALLED - nothing to swap, restarting it"
else
  # Copied next to the target and renamed over it: a crash mid-copy used to leave a torn binary at the
  # installed path, while a rename is all-or-nothing.
  phase upgrading installing
  { cp -f "$NEW" "$INSTALLED.new" && mv -f "$INSTALLED.new" "$INSTALLED"; } || { rm -f "$INSTALLED.new"; SWAP_OK=0; }
  # THE MODE IS SET, NOT INHERITED (24/11, Fable): the copy to `.new` takes the source's mode and the
  # rename keeps it, so an asset that arrived 0644 (a release built or uploaded by a different path) would
  # install a node that cannot be executed - and the swap below would report success. One chmod makes the
  # result the same whatever the source carried.
  if [ "${SWAP_OK:-1}" != 0 ] && command -v chmod >/dev/null 2>&1; then
    chmod 0755 "$INSTALLED" 2>/dev/null || true
  fi
  say "installed $(basename "$NEW") over $INSTALLED"
fi
# THE NODE IS THREE PROGRAMS ON THIS PATH TOO (29/11). The staging path above copies wa-term and the supervisor; this
# live path checked that both stood beside the candidate (lines 174-191) and then copied only wa - so no live upgrade
# ever updated wa-term or installed the supervisor. MEASURED on the laptop: wa at d6f3c40f beside a 28/11 wa-term and no
# supervisor, every command and every periodic backup refusing operations_supervisor_missing. Same copy-and-rename as
# wa, and a failure is a failed swap.
if [ "${SWAP_OK:-1}" != 0 ]; then
  for companion in "$NEW_TERM" "$NEW_SUPERVISOR"; do
    dest="$(dirname "$INSTALLED")/$(basename "$companion")"
    if [ "$companion" -ef "$dest" ] || cmp -s "$companion" "$dest" 2>/dev/null; then continue; fi
    { cp -f "$companion" "$dest.new" && chmod 0755 "$dest.new" 2>/dev/null; mv -f "$dest.new" "$dest"; } \
      || { rm -f "$dest.new"; SWAP_OK=0; say "could not install $(basename "$companion") beside $INSTALLED"; break; }
    say "installed $(basename "$companion") beside $INSTALLED"
  done
fi
UI_OK=$SWAP_OK
if [ -d "$SOURCE_UI" ] && [ "$SOURCE_UI" != "$UI_DIR" ]; then
  mkdir -p "$UI_DIR"
  # `cmp` first: an unconditional `cp -f` moves the mtime of an *unchanged* asset, and the UI's version is
  # read by every open page. A no-op install must be a no-op, not a reason for every window to reload.
  #
  # THE FACES GO IN THE SAME PASS, which is what makes the swap atomic for the node that restarts below: a
  # fonts.css that loaded while fonts/ arrived one step later is a page whose icons are boxes for as long as
  # the copy takes, and a 'wa setup fonts' run in that window finds an incomplete bundle and (correctly)
  # refuses. A face the release does not carry is skipped - see ui_closure.
  for asset in $(ui_closure recoverable); do
    # A RELEASE THAT DOES NOT CARRY IT IS SKIPPED, never a failure: ui/fonts/ arrived on 21/11, and a downgrade
    # to an earlier release (or a rollback to it) must still install. A release that DOES carry an asset has it
    # copied here, in this same pass, before the node below is restarted.
    ui_asset_present "$asset" || continue
    mkdir -p "$UI_DIR/$(dirname "$asset")"
    cmp -s "$SOURCE_UI/$asset" "$UI_DIR/$asset" || cp -f "$SOURCE_UI/$asset" "$UI_DIR/$asset" || UI_OK=0
  done
fi
if [ "$WATCHDOG" = "1" ]; then
  # The switch, with the promise KERNEL.md makes: the new kernel must answer before it is kept, and the old
  # binary stays on disk (the watchdog stages every binary by pin, so a rollback is a path change).
  STARTED=0
  if [ "$UI_OK" = "1" ]; then
    WATCHDOG_OUT="$HOME_DIR/watchdog-swap.log"
    if "$WATCHDOG_BIN" swap "$(wd_native "$INSTALLED")" --sha256 "$NEW_HASH" \
         --home "$(wd_native "$WATCHDOG_HOME")" --wait-ms "${WA_WATCHDOG_WAIT_MS:-180000}" \
         >>"$WATCHDOG_OUT" 2>&1; then
      STARTED=1
      # The pid that is listening, from the only process that knows it. `serve.pid` is the install tooling's
      # record of that pid, so the listener check below asks the same question it always did.
      if [ -f "$WATCHDOG_HOME/kernel.pid" ]; then
        record_node_pid "$(tr -d '[:space:]' < "$WATCHDOG_HOME/kernel.pid")"
      fi
    else
      say "the watchdog refused or rolled back; its own words are the last lines of $WATCHDOG_OUT"
      tail -4 "$WATCHDOG_OUT" 2>/dev/null | sed 's/^/    /'
    fi
  else
    say "the UI assets could not be placed; not asking the watchdog to switch under a partial install"
  fi
elif [ "$SUPERVISED" = "1" ]; then
  STARTED=0
  [ "$UI_OK" = "1" ] && sentinel_restart "upgrade: $(basename "$NEW")" && STARTED=1
elif [ -n "$MANAGED_UNIT" ]; then
  STARTED=0
  if [ "$UI_OK" = "1" ]; then
    if [ "$MANAGED_RESTART" = "systemctl" ]; then
      NEW_LISTENER="$(unit_restart_and_pid)" && { record_node_pid "$NEW_LISTENER"; STARTED=1; }
    elif kill "$OLD_PID" 2>/dev/null; then
      NEW_LISTENER="$(wait_new_listener "$OLD_PID")" && { record_node_pid "$NEW_LISTENER"; STARTED=1; }
    fi
  fi
else
  start_node "$INSTALLED"; STARTED=1
fi
if [ "$STARTED" = "1" ] && [ "$UI_OK" = "1" ] && wait_health; then
  LISTENER="$(pid_on_port)"
  RECORDED="$(upgrade_recorded_pid)"
  if [ -n "$LISTENER" ] && [ "$LISTENER" = "$RECORDED" ]; then
    # THE NEW BUILD ANSWERED: the end of the seconds the result line counts (scripts/lib/update-times.sh).
    wa_update_times_healthy "$INSTALL_DIR"
    # Record the new binary before shipping companion files. If a companion
    # copy fails, installed.txt must still name the binary actually serving.
    record_install || { say "node upgraded, but installed.txt could not be recorded"; exit 3; }
    mkdir -p "$INSTALL_DIR/scripts"
    # Ship beside the binary without ever rewriting a file THIS shell may be reading. When the sentinel runs
    # this script, `$0` IS `$INSTALL_DIR/scripts/upgrade.sh`; `cp -f` over it rewrites the file bash is
    # reading, and bash tracks its position by byte offset, so the next read lands inside a line. MEASURED on
    # deploy.sh's own self-ship, same shape, 2026-10-02 19:30: `/…/deploy.sh: line 534: syntax error near
    # unexpected token '('` after the sentinel swap, with every later step skipped and no line in deploy.log,
    # because a parse error reaches none of the script's own refusal paths (and the `cp` form can also just
    # stop with status 0). Stage beside it and rename: the running shell keeps the bytes it opened.
    if ! cmp -s "$0" "$INSTALL_DIR/scripts/upgrade.sh"; then
      cp -f "$0" "$INSTALL_DIR/scripts/upgrade.sh.new.$$" \
        && mv -f "$INSTALL_DIR/scripts/upgrade.sh.new.$$" "$INSTALL_DIR/scripts/upgrade.sh" \
        && cmp -s "$0" "$INSTALL_DIR/scripts/upgrade.sh" \
        || { rm -f "$INSTALL_DIR/scripts/upgrade.sh.new.$$"; say "node upgraded, but could not ship upgrade.sh"; exit 3; }
    fi
    # THE SKILLS ARE SHIPPED BY THE PARTS STEP WHEN THIS RUN HAS A PARTS TREE (they are declared, config scope):
    # that is what lets a skill the operator edited be kept beside itself before it is replaced. Without parts, the
    # program-only run still copies them here, as it always did.
    [ -n "$UPGRADE_PARTS_DIR" ] || for skill_source in "$SOURCE_ROOT"/skills/*; do
      skill="${skill_source##*/}"
      if [ -n "$SOURCE_ROOT" ] && [ -f "$skill_source/SKILL.md" ]; then
        mkdir -p "$HOME_DIR/skills/$skill"
        cp -R "$SOURCE_ROOT/skills/$skill/." "$HOME_DIR/skills/$skill/" \
          || { say "node upgraded, but could not ship $skill skill and its helpers"; exit 3; }
      fi
    done
    # THE PARTS OF THIS COMMIT, after the swap and before the final record: the scripts, the UI, the skills and the
    # manifest that makes installed.txt true of every one of them (mission an-install-is-one-commit).
    install_parts || exit 3
    record_install || { say "node upgraded, but final installed.txt could not be recorded"; exit 3; }
    phase upgrading verifying
    say "upgraded and recorded: $(health)"
    # THE VAULT SHIPS WITH wa (15/12, lua/core/vault_install.lua): the NEW binary installs the vault it carries,
    # here - after the swap, the node idle - and proves it or puts the old one back. One line; it never fails the
    # update (the node is already proven above), and a node with no hand-installed vault is left alone.
    vault_tmp="$(mktemp -d "${TMPDIR:-/tmp}/wa-vault-install.XXXXXX" 2>/dev/null)" && {
      printf 'dofile("lua/core/vault_install.lua").main()\n' > "$vault_tmp/run.lua"
      # env -u: the vault's installer and its files come from these signed bytes only, never a Lua tree on disk.
      say "$(env -u WASM_AGENT_LUA_ROOT -u WA_LUA_TREE WA_SCRIPT="$vault_tmp/run.lua" timeout 180 "$INSTALLED" --db "$vault_tmp/vi.db" 2>&1 | grep '^vault: ' | tail -n 1 || true)"
      rm -rf "$vault_tmp"
    }
    # The signed node does its own `vault ensure` after binding the live port.
    # Read that answer, never the updater's HOME or a scratch candidate's.
    # A vault warning is NOT a reason to roll back the recovery channel.
    vault_state=''
    if [ -n "$SHIPPED_NODE" ]; then
      vault_state=$(health | "$SHIPPED_NODE" -e '
        const v = JSON.parse(require("fs").readFileSync(0, "utf8")).vault;
        if (!v || typeof v.state !== "string" || !/^[a-z_]+$/.test(v.state)) process.exit(1);
        if (v.state === "ready" && (v.provisioned !== true || v.verified !== true)) process.exit(1);
        console.log(v.state);
      ' 2>/dev/null) || vault_state=''
    fi
    case "$vault_state" in
      ready) say 'node vault: durable unlock verified' ;;
      keyring_only) say 'WARNING node vault: keyring_only; before reboot run wa vault slot add recovery privately as the node owner' ;;
      missing) say 'WARNING node vault: missing; run wa vault init privately as the node owner' ;;
      *) say "WARNING node vault: ${vault_state:-unknown}; check wa vault ensure --check as the node owner" ;;
    esac
    # The node's own loop, named: GREEN, or every RED it can name (scripts/lib/health-wakes.sh).
    if [ "$HAVE_WAKE_RULE" = "1" ]; then
      say "self-wake loop: $(health | wa_health_wakes_verdict 2>&1 | tr '\n' ' ' | sed 's/ *$//')"
    fi
    # Keep this one binary/UI backup for recovery after the deployment verdict.
    exit 0
  fi
  say "health answered, but listener pid $LISTENER differs from recorded pid $RECORDED"
fi

say "the new binary did not come up - putting the previous one back"
if [ "$WATCHDOG" = "1" ]; then
  # Nothing to restart: the watchdog already put the previous kernel back and said so. What is left is the
  # files this script replaced before asking (the binary and the UI assets), which go back to the backup it
  # took for exactly this.
  if [ -f "$BACKUP" ]; then
    # A BLOCK, NOT A CHAIN (06/12): `A || B && C` groups as `(A || B) && C`, so the mv ran even when the restore had
    # already succeeded, and every rollback printed `mv: cannot stat .../wa.new`.
    if command -v wa_version_restore_program >/dev/null 2>&1; then
      wa_version_restore_program "$INSTALLED" "$BACKUP"
    else
      cp -f "$BACKUP" "$INSTALLED.new" && mv -f "$INSTALLED.new" "$INSTALLED"
    fi
    for asset in $(ui_closure recoverable); do
      [ ! -f "$UI_DIR/$asset.pre-upgrade" ] || cp -f "$UI_DIR/$asset.pre-upgrade" "$UI_DIR/$asset"
    done
    say "restored $INSTALLED and the UI assets from the backup; the watchdog is serving the previous kernel"
  else
    say "no backup to roll back to; the watchdog is still serving the previous kernel"
  fi
  exit 1
fi
if [ -n "$MANAGED_UNIT" ]; then
  if [ -f "$BACKUP" ]; then
    command -v wa_version_restore_program >/dev/null 2>&1 \
      && wa_version_restore_program "$INSTALLED" "$BACKUP" \
      || cp -f "$BACKUP" "$INSTALLED.new" && mv -f "$INSTALLED.new" "$INSTALLED"
    for asset in $(ui_closure recoverable); do
      [ ! -f "$UI_DIR/$asset.pre-upgrade" ] || cp -f "$UI_DIR/$asset.pre-upgrade" "$UI_DIR/$asset"
    done
    FAILED_PID="$(pid_on_port)"
    [ -n "$FAILED_PID" ] && kill "$FAILED_PID" 2>/dev/null
    if BACK="$(wait_new_listener "${FAILED_PID:-none}")"; then record_node_pid "$BACK"; say "rolled back: $(health)"
    else say "the previous binary did not come up either - see systemctl status $MANAGED_UNIT"; fi
  else
    say "no backup to roll back to"
  fi
  exit 1
fi
if [ "$SUPERVISED" = "1" ]; then
  if [ -f "$BACKUP" ]; then
    command -v wa_version_restore_program >/dev/null 2>&1 \
      && wa_version_restore_program "$INSTALLED" "$BACKUP" \
      || cp -f "$BACKUP" "$INSTALLED.new" && mv -f "$INSTALLED.new" "$INSTALLED"
    for asset in $(ui_closure recoverable); do
      [ ! -f "$UI_DIR/$asset.pre-upgrade" ] || cp -f "$UI_DIR/$asset.pre-upgrade" "$UI_DIR/$asset"
    done
    if sentinel_restart "upgrade rollback" && wait_health; then say "rolled back: $(health)"
    else say "the previous binary did not come up either - see wa-sentinel status and $HOME_DIR/serve.log"; fi
  else
    say "no backup to roll back to"
  fi
  exit 1
fi
FAILED_PID="$(pid_on_port)"
EXPECTED_PID="$(tr -d '[:space:]' < "$INSTALL_DIR/serve.pid" 2>/dev/null)"
if [ -n "$FAILED_PID" ] && [ "$FAILED_PID" = "$EXPECTED_PID" ]; then
  if [ "$WINDOWS" = "1" ]; then powershell.exe -NoProfile -Command "Stop-Process -Id $FAILED_PID -Force" 2>/dev/null
  else kill "$FAILED_PID" 2>/dev/null; fi
fi
for _ in $(seq 1 100); do
  port_busy "$PORT" || break
  sleep 0.05
done
if port_busy "$PORT"; then say "port $PORT is still occupied; recovery requires checking the listener"; exit 1; fi
if [ -f "$BACKUP" ]; then
  command -v wa_version_restore_program >/dev/null 2>&1 \
    && wa_version_restore_program "$INSTALLED" "$BACKUP" \
    || cp -f "$BACKUP" "$INSTALLED"
  for asset in $(ui_closure recoverable); do
    [ ! -f "$UI_DIR/$asset.pre-upgrade" ] || cp -f "$UI_DIR/$asset.pre-upgrade" "$UI_DIR/$asset"
  done
  start_node "$INSTALLED"
  if wait_health; then
    say "rolled back: $(health)"
  else
    say "the previous binary did not come up either - start it by hand and read $HOME_DIR/node.log"
  fi
else
  say "no backup to roll back to"
fi
exit 1

#!/usr/bin/env bash
# THE KEPT PAIR SURVIVES A REDEPLOY OF THE RUNNING COMMIT, AND A ROLLBACK PUTS BACK WHAT VERIFY-INSTALL JUDGES (03/12).
#
#   bash scripts/test-rollback-keeps-its-pair.sh
#
# WHAT WAS MEASURED (avell update rehearsal 3, /var/tmp/wa-rehearse2/runC):
#   R7 (run C1): a refused deploy request, then the new sentinel an install started re-queued it, and the unasked
#      redeploy of the SAME commit (4ae76504 over 4ae76504) kept "the pair this install replaces" - itself - over the
#      v0.1.3 pair, and removed lua-core.prev (v0.1.3's tree). `wa update --rollback` then restored 4ae76504.
#      Fable's ruling 2: no deploy may overwrite the kept pair with the commit already running; only a DIFFERENT,
#      verified, previous install replaces it. (Ruling 1 - the sentinel never re-queues an answered request - is the
#      Rust row installer_outcome_tests::the_c1_sequence_never_requeues_an_answered_request.)
#
# This row replays run C1's install side on a scratch install: v0.1.3 installed (old-format tree, no shipped.txt,
# a stale pair two installs old), the update to 4ae76504 the way deploy.sh and upgrade.sh do it (deploy.sh's tree swap,
# upgrade.sh's own keep block between its markers), then the redeploy of 4ae76504, then scripts/rollback-node.sh
# --no-restart. Stand-in programs, systemctl shimmed to fail, no network, no build, no real install.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/lua-tree.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-rollback-keeps-pair-XXXXXX")" || { echo "test-rollback-keeps-its-pair: no scratch directory" >&2; exit 1; }
SLEEPERS=""
cleanup() { local pid; for pid in $SLEEPERS; do kill "$pid" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

checks=0; failed=0
ok() { checks=$((checks + 1)); }
bad() { failed=$((failed + 1)); echo "FAIL test-rollback-keeps-its-pair: $*" >&2; }
check() { if eval "$1"; then ok; else bad "$2"; fi; }

mkdir -p "$WORK/shim"
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls.log"\nexit 1\n' "$WORK" > "$WORK/shim/systemctl"
chmod +x "$WORK/shim/systemctl"
export PATH="$WORK/shim:$PATH"

OLD=81611d2af2f90d8ba02a46428e761517b4623aa3   # v0.1.3 on avell
NEW=4ae76504a1b8cad80abfd639d7e220b3326a82fa   # the pin rehearsal 3 installed
STALE=5d7a2ec1900000000000000000000000000dead0 # the pair two installs old that avell's rollback/ still holds
PROGRAMS="wa wa-sentinel wa-term wa-operations-supervisor"

# A stand-in program: --build-info and --version the way a node binary answers them; a sentinel also answers status.
program() { # <file> <name> <commit>
  printf '#!/bin/sh\n# %s %s\ncase "$1" in\n  --build-info) printf "commit=%s\\ntree=%s\\ndirty=false\\n" ;;\n  --version) echo "wasm-agent . v%s" ;;\n  status) echo "sentinel:  up    watching (pid ${WA_TEST_WATCH_PID:-0})"; echo "requests:  0 waiting, 0 done, 0 failed" ;;\nesac\nexit 0\n' \
    "$2" "$3" "$3" "$3" "${3:0:8}" > "$1"
  chmod 755 "$1"
}
tree_of() { # <dir> <marker> [new]: an old-format tree (no identity rows), or a new-format one with them
  local dir="$1" marker="$2" f
  mkdir -p "$dir/lua/core"
  printf 'module %s\n' "$marker" > "$dir/lua/core/agent.lua"
  {
    printf 'capabilities %s\ncommit %s\n' "$(printf 'c%.0s' $(seq 1 64))" "$marker"
    wa_lua_tree_files "$dir" | while read -r f; do
      [ -f "$dir/$f" ] && printf '%s  %s\n' "$(sha256sum < "$dir/$f" | awk '{print $1}')" "$f"
    done
  } > "$dir/manifest.txt"
  [ -z "${3:-}" ] || printf 'source_commit=%s\nlua_inputs=%s\n' "$marker" "$(wa_lua_tree_digest_from_manifest "$dir/manifest.txt")" >> "$dir/manifest.txt"
}
record() { # <install> <commit> <via>: a record whose sha256 names the bytes of wa (a verified install)
  printf 'commit=%s\nsha256=%s\nvia=%s\nrecord_role=final\n' "$2" "$(sha256sum < "$1/wa" | awk '{print $1}')" "$3" > "$1/installed.txt"
}
BLOCK="$WORK/keep-block.sh"
awk '/# wa-upgrade-keep-pair: begin/{on=1} on{print} /# wa-upgrade-keep-pair: end/{exit}' scripts/upgrade.sh > "$BLOCK"
deploy() { # <install> <commit>: deploy.sh's tree swap, upgrade.sh's keep block, then the swap and the record
  local ins="$1" commit="$2" p
  rm -rf "$ins/lua-core.prev"                                   # deploy.sh: rm -rf lua-core.prev
  mv "$ins/lua-core" "$ins/lua-core.prev"
  tree_of "$ins/lua-core" "$commit" new
  env INSTALL_DIR="$ins" ROOT="$WORK/none" HOME_DIR="$CONFIG" WA_ROLLBACK_PAIR_LIB="$ROOT_DIR/scripts/lib/rollback-pair.sh" \
    WA_UPGRADE_INSTALL_COMMIT="$commit" WA_UPGRADE_REPLACED_LUA_TREE="$ins/lua-core.prev" \
    bash -c 'say() { echo "upgrade: $*"; }; TARGET_DIR="$INSTALL_DIR"; . "$1"' _ "$BLOCK"
  for p in $PROGRAMS; do program "$ins/$p" "$p" "$commit"; done
  record "$ins" "$commit" deploy.sh
}
pair_digest() { (cd "$1/rollback" && find . -type f ! -name kept.txt -print0 | sort -z | xargs -0 sha256sum) | sha256sum | awk '{print $1}'; }

INS="$WORK/install"; CONFIG="$WORK/home/.wasm-agent"
mkdir -p "$INS/rollback" "$CONFIG"
for p in $PROGRAMS; do program "$INS/$p" "$p" "$OLD"; done
record "$INS" "$OLD" upgrade.sh
tree_of "$INS/lua-core" 42cf4aa92
program "$INS/rollback/wa" wa "$STALE"; program "$INS/rollback/wa-sentinel" wa-sentinel "$STALE"
printf 'commit=%s\n' "$STALE" > "$INS/rollback/installed.txt"
OLD_WA="$(sha256sum < "$INS/wa" | awk '{print $1}')"
OLD_TREE="$(wa_lua_tree_digest_from_manifest "$INS/lua-core/manifest.txt")"

# ---- run C1: the update to 4ae76504 ------------------------------------------------------------------------
deploy "$INS" "$NEW" > "$WORK/update.out" 2>&1
sed 's/^/  update | /' "$WORK/update.out"
check 'grep -q "kept the pair this install replaces" "$WORK/update.out"' "the update did not keep the v0.1.3 pair"
check '[ "$(sha256sum < "$INS/rollback/wa" | awk "{print \$1}")" = "$OLD_WA" ]' "after the update rollback/wa is not v0.1.3's wa"
check '[ "$(wa_lua_tree_digest_from_manifest "$INS/rollback/lua-core/manifest.txt" 2>/dev/null)" = "$OLD_TREE" ]' \
  "the kept pair does not carry v0.1.3's tree (rollback/lua-core): the next deploy's rm -rf lua-core.prev loses it"
PAIR_AFTER_UPDATE="$(pair_digest "$INS")"
echo "  the pair after the update: $PAIR_AFTER_UPDATE ($(sed -n 's/^commit=//p' "$INS/rollback/installed.txt" | cut -c1-12))"

# ---- run C1: the refused request came back, and the redeploy of the SAME commit ran -------------------------
deploy "$INS" "$NEW" > "$WORK/redeploy.out" 2>&1
sed 's/^/  redeploy | /' "$WORK/redeploy.out"
check 'grep -q "kept pair untouched" "$WORK/redeploy.out"' "the redeploy of the running commit did not say it left the kept pair alone"
check '! grep -q "kept the pair this install replaces" "$WORK/redeploy.out"' "the redeploy of the running commit kept a pair (the run C1 defect)"
check '[ "$(pair_digest "$INS")" = "$PAIR_AFTER_UPDATE" ]' "the redeploy changed the kept pair: $(pair_digest "$INS") is not $PAIR_AFTER_UPDATE"
check 'grep -qx "commit=$OLD" "$INS/rollback/installed.txt"' "rollback/installed.txt no longer names v0.1.3: $(head -1 "$INS/rollback/installed.txt")"

# ---- wa update --rollback: back to v0.1.3, not to 4ae76504 --------------------------------------------------
OUT="$(WA_INSTALL_DIR="$INS" bash scripts/rollback-node.sh --install "$INS" --no-restart 2>&1)"; RC=$?
printf '%s\n' "$OUT" | sed 's/^/  rollback | /'
check '[ "$RC" = 0 ]' "the rollback after the redeploy ended rc=$RC"
check 'grep -q "^commit=$OLD" "$INS/installed.txt"' "the rollback did not return to v0.1.3: $(head -1 "$INS/installed.txt")"
check '[ "$(sha256sum < "$INS/wa" | awk "{print \$1}")" = "$OLD_WA" ]' "the rolled-back wa is not v0.1.3's bytes"
check '[ "$(wa_lua_tree_digest_from_manifest "$INS/lua-core/manifest.txt" 2>/dev/null)" = "$OLD_TREE" ]' "the rolled-back tree is not v0.1.3's"
# ROW-A-END

[ "$failed" = 0 ] || { echo "FAIL test-rollback-keeps-its-pair: $failed of $((checks + failed)) checks failed" >&2; exit 1; }
echo "rollback keeps its pair ok: $checks checks"

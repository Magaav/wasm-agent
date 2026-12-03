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
record() { # <install> <commit> <via>: a record whose sha256 names the bytes of wa (a verified install), and its verdict
  local at; at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'commit=%s\nsha256=%s\nvia=%s\nrecord_role=final\nat=%s\n' "$2" "$(sha256sum < "$1/wa" | awk '{print $1}')" "$3" "$at" > "$1/installed.txt"
  printf '{"ok":true,"verdict":"installed","commit":"%s","detail":"fixture","at":"%s"}\n' "${2:0:12}" "$at" > "$1/deploy-result.json"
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
check 'printf "%s\n" "$OUT" | grep -q "limit: .*scripts/ and the skills stay the newer commit"' "a rollback to an install with no parts record does not say its limit in its own output"
# ROW-A-END

# ---- R8: the rollback restored everything verify-install judges --------------------------------------------
# verify-install, run against the scratch install the way scripts/test-verify-install.mjs runs it: a synthetic /proc
# names the node (pid 1234 executes <install>/wa and holds :8799), /health and ss are stand-ins, no unit is read.
FAKE="$WORK/fake"; PROC="$WORK/proc"
mkdir -p "$FAKE" "$PROC/1234/fd" "$PROC/net"
printf '%s\n' "$INS/wa" > "$PROC/1234/exe"
ln -s 'socket:[4242]' "$PROC/1234/fd/3"
printf '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n   0: 0100007F:225F 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 4242 1 0000000000000000 100 0 0 10 0\n' > "$PROC/net/tcp"
printf '#!/bin/sh\necho %s\n' "'{\"ok\":true,\"worker\":\"alive\",\"node_state\":{\"state\":\"idle\"},\"wakes\":{\"dispatchable\":0,\"due\":0,\"held_due\":0,\"known\":true,\"deploy_waiting\":0,\"first_tick_at\":1795547600,\"ticks_since_start\":42,\"ticking_for_s\":84,\"last_dispatch_at\":1795547610.6,\"last_tick\":{\"at\":1795547610,\"error\":\"\",\"outcome\":\"ok\"},\"oldest_dispatchable_age_s\":0,\"published_age_ms\":386}}'" > "$FAKE/curl"
printf '#!/bin/sh\necho %s\n' "'LISTEN 0 4096 127.0.0.1:8799 0.0.0.0:* users:((\"wa\",pid=1234,fd=3))'" > "$FAKE/ss"
chmod 755 "$FAKE/curl" "$FAKE/ss"
printf '1234' > "$INS/serve.pid"
verify() { # <name>: verify-install --json against the scratch install; its exit code, its rows in $WORK/<name>.json
  ( cd "$WORK" && env -u WASM_AGENT_HOME HOME="$WORK/home" USERPROFILE="$WORK/home" WA_INSTALL_DIR="$INS" WA_DEPLOY_ROOT="$WORK/no-tree" \
      WA_PROC_ROOT="$PROC" WA_SERVICE_UNIT_FILE="$FAKE/no-such.service" WA_SERVICE_PID=0 \
      WA_TEST_WATCH_PID=5678 PATH="$FAKE:$PATH" bash "$ROOT_DIR/scripts/verify-install.sh" --json > "$WORK/$1.json" 2>"$WORK/$1.err" )
}
rows_failed() { node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));for(const x of r.results||[])if(x.status==="fail")console.log("    FAIL "+x.name+" - "+x.detail)' "$WORK/$1.json" 2>/dev/null; }
verify after-c1; RC=$?
rows_failed after-c1
check '[ "$RC" = 0 ]' "R8: verify-install after the rollback to v0.1.3 exited $RC (an install from before shipped.txt: the pair's record lists what it holds)"
check 'grep -q "^commit $OLD" "$INS/shipped.txt"' "R8: shipped.txt after the rollback does not name v0.1.3: $(head -1 "$INS/shipped.txt" 2>/dev/null)"

# ---- R8, an install WITH a parts record: update -> rollback -> verify-install exit 0 ----------------------
# The installed parts differ between the two commits (a script and a skill), so a rollback that put back only the
# programs and the tree would leave the newer parts under the older record - the run C2 failure, one level down.
NEXT=c0ffee0000000000000000000000000000000c1d
parts() { # <install> <commit> <marker>: the scripts and skill a commit ships, and the shipped.txt that lists them
  local ins="$1" commit="$2" marker="$3" p rel
  mkdir -p "$ins/scripts" "$CONFIG/skills/self-update"
  printf '#!/bin/sh\n# deploy %s\n' "$marker" > "$ins/scripts/deploy.sh"
  printf '#!/bin/sh\n# upgrade %s\n' "$marker" > "$ins/scripts/upgrade.sh"
  printf 'skill %s\n' "$marker" > "$CONFIG/skills/self-update/SKILL.md"
  {
    printf 'commit %s\nparts_from %s\n' "$commit" "$ins"
    for p in $PROGRAMS; do printf '%s install %s\n' "$(sha256sum < "$ins/$p" | awk '{print $1}')" "$p"; done
    printf '%s install lua-core/manifest.txt\n' "$(sha256sum < "$ins/lua-core/manifest.txt" | awk '{print $1}')"
    for rel in scripts/deploy.sh scripts/upgrade.sh; do printf '%s install %s\n' "$(sha256sum < "$ins/$rel" | awk '{print $1}')" "$rel"; done
    printf '%s config skills/self-update/SKILL.md\n' "$(sha256sum < "$CONFIG/skills/self-update/SKILL.md" | awk '{print $1}')"
  } > "$ins/shipped.txt"
}
deploy "$INS" "$NEW" > "$WORK/update2.out" 2>&1; parts "$INS" "$NEW" new
verify before-update2; RC=$?
rows_failed before-update2
check '[ "$RC" = 0 ]' "the fixture install of $NEW does not verify by itself (rc=$RC), so the rollback rows below prove nothing"
NEW_DEPLOY="$(sha256sum < "$INS/scripts/deploy.sh" | awk '{print $1}')"
NEW_SKILL="$(sha256sum < "$CONFIG/skills/self-update/SKILL.md" | awk '{print $1}')"
deploy "$INS" "$NEXT" > "$WORK/update3.out" 2>&1; parts "$INS" "$NEXT" next
sed 's/^/  update | /' "$WORK/update3.out"
check '[ -f "$INS/rollback/parts/install/scripts/deploy.sh" ] && [ -f "$INS/rollback/parts/config/skills/self-update/SKILL.md" ]' \
  "R8: the keeper did not keep the parts the replaced install's record lists (rollback/parts/)"
OUT="$(WA_INSTALL_DIR="$INS" WASM_AGENT_HOME="$WORK/home" bash scripts/rollback-node.sh --install "$INS" --no-restart 2>&1)"; RC=$?
printf '%s\n' "$OUT" | sed 's/^/  rollback | /'
check '[ "$RC" = 0 ]' "the rollback of $NEXT ended rc=$RC"
check '! printf "%s\n" "$OUT" | grep -q "^rollback-node: limit:"' "a rollback whose pair kept its parts record claimed the pre-shipped.txt limit"
check '[ "$(sha256sum < "$INS/scripts/deploy.sh" | awk "{print \$1}")" = "$NEW_DEPLOY" ]' "R8: scripts/deploy.sh is not the kept install's after the rollback"
check '[ "$(sha256sum < "$CONFIG/skills/self-update/SKILL.md" | awk "{print \$1}")" = "$NEW_SKILL" ]' "R8: the skill is not the kept install's after the rollback"
verify after-rollback2; RC=$?
rows_failed after-rollback2
check '[ "$RC" = 0 ]' "R8: update -> rollback -> verify-install exited $RC, not 0"

# ---- R8: the sentinel it rolled back to is the one that runs -------------------------------------------------
# A watcher executing other bytes (a copy of sleep) is named by the restored wa-sentinel's status; the restart is
# handed to systemd-run (shimmed: it records its argv), outside the watcher - the node half is not this case's, so
# the shimmed systemctl reports no unit and the script ends rollback_unverified after the hand-off.
cp "$(command -v sleep)" "$WORK/old-sentinel-image"
"$WORK/old-sentinel-image" 60 & SLEEPERS="$SLEEPERS $!"; WATCH=$!
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/systemd-run.log"\nexit 0\n' "$WORK" > "$WORK/shim/systemd-run"
printf '#!/bin/sh\ncase "$*" in "--user show-environment") exit 0 ;; *show*) echo 0; exit 0 ;; esac\nexit 1\n' > "$WORK/shim/systemctl"
chmod 755 "$WORK/shim/systemd-run" "$WORK/shim/systemctl"
deploy "$INS" "$NEXT" > "$WORK/update4.out" 2>&1
OUT="$(WA_TEST_WATCH_PID="$WATCH" WA_INSTALL_DIR="$INS" bash scripts/rollback-node.sh --install "$INS" 2>&1)"; RC=$?
printf '%s\n' "$OUT" | sed 's/^/  restart | /'
check 'grep -q -- "$INS/wa-sentinel\" restart\|wa-sentinel.* restart" "$WORK/systemd-run.log" 2>/dev/null && grep -q -- "--user" "$WORK/systemd-run.log" && grep -q -- "$INS" "$WORK/systemd-run.log"' \
  "R8: the watching sentinel (pid $WATCH, other bytes) was not handed a restart onto the restored wa-sentinel: $(cat "$WORK/systemd-run.log" 2>/dev/null)"
check 'printf "%s" "$OUT" | grep -q "handed to the transient unit"' "R8: the hand-off is not said"
rm -f "$WORK/systemd-run.log"; kill "$WATCH" 2>/dev/null
# A sentinel intentionally not watching is left alone, and said so (the deploy's rule: never start one that was stopped).
deploy "$INS" "$NEXT" > "$WORK/update5.out" 2>&1
OUT="$(WA_TEST_WATCH_PID=0 WA_INSTALL_DIR="$INS" bash scripts/rollback-node.sh --install "$INS" 2>&1)"
check '[ ! -s "$WORK/systemd-run.log" ] && printf "%s" "$OUT" | grep -q "no sentinel is watching"' "R8: with no watcher, the rollback started or restarted one, or did not say so: $(cat "$WORK/systemd-run.log" 2>/dev/null) $OUT $(cat "$WORK/update5.out")"

# ---- rc 7 NEVER LEAVES A NODE WITH NO PAIR (Fable 03/12): a first update from an install it cannot verify -------
INS2="$WORK/install-unverified"; mkdir -p "$INS2"
for p in $PROGRAMS; do program "$INS2/$p" "$p" "$OLD"; done
printf 'via=upgrade.sh\n' > "$INS2/installed.txt"; tree_of "$INS2/lua-core" 42cf4aa92
deploy "$INS2" "$NEW" > "$WORK/unverified.out" 2>&1
sed 's/^/  unverified | /' "$WORK/unverified.out"
check '[ -f "$INS2/rollback/wa" ] && grep -q "^unverified=" "$INS2/rollback/kept.txt"' "an unverified install with no pair yet was not kept (or not marked unverified): $(cat "$INS2/rollback/kept.txt" 2>/dev/null)"
check 'grep -q "kept UNVERIFIED" "$WORK/unverified.out"' "upgrade.sh did not say the pair was kept unverified"
OUT="$(WA_INSTALL_DIR="$INS2" bash scripts/rollback-node.sh --install "$INS2" --no-restart 2>&1)"; RC=$?
printf '%s\n' "$OUT" | grep UNVERIFIED | sed 's/^/  unverified | /'
check '[ "$RC" = 0 ] && printf "%s" "$OUT" | grep -q "kept UNVERIFIED.*this rollback returns to"' "--rollback of an unverified pair did not say what it returns to (rc=$RC): $OUT"
# ...and once a pair exists, the next unverified install protects it (rc 7) instead of replacing it.
PAIR2="$(pair_digest "$INS2")"
printf 'via=upgrade.sh\n' > "$INS2/installed.txt"
deploy "$INS2" "$NEXT" > "$WORK/unverified2.out" 2>&1
check 'grep -q "kept pair untouched" "$WORK/unverified2.out" && [ "$(pair_digest "$INS2")" = "$PAIR2" ]' "an unverified install replaced an existing pair: $(cat "$WORK/unverified2.out")"

# ---- THE HAND-OFF WAITS FOR THIS SCRIPT (Fable 03/12, review of R8 item 1) ----------------------------------
# rollback-node.sh runs INSIDE the watcher (a sentinel 'request run'), and the watcher's restart ends its whole
# group - here as systemd ends a unit's cgroup. The node's restart takes 5 s (the rehearsal's node answered at 2.7 s,
# then verify ran), so a hand-off that fires on a fixed timer cuts the rollback short. Stand-ins: the watcher and the
# programs are real processes (the sentinel a copy of bash running scripts found on PATH, the node a copy of sleep), so
# /proc/<pid>/exe answers "which bytes run"; systemctl and systemd-run are shims (systemd-run = setsid, outside the
# watcher's group). Nothing of the machine's own systemd is asked anything.
R1="$WORK/r1"; INS1="$R1/bin"; SCR="$R1/scr"
mkdir -p "$INS1/rollback" "$SCR" "$R1/shim" "$R1/empty"
BASE_PATH="${PATH#"$WORK/shim:"}"
cp "$(command -v sleep)" "$INS1/rollback/wa"; cp "$(command -v sleep)" "$INS1/wa"; printf 'newer' >> "$INS1/wa"
cp "$(command -v bash)" "$INS1/rollback/wa-sentinel"; cp "$(command -v bash)" "$INS1/wa-sentinel"; printf 'newer' >> "$INS1/wa-sentinel"
chmod 755 "$INS1/wa" "$INS1/wa-sentinel" "$INS1/rollback/wa" "$INS1/rollback/wa-sentinel"
printf 'commit=%s\n' "$OLD" > "$INS1/rollback/installed.txt"; printf 'commit=%s\n' "$NEW" > "$INS1/installed.txt"
cat > "$SCR/status" <<EOF
echo "sentinel:  up    watching (pid \$(cat "$R1/watcher.pid" 2>/dev/null || echo 0))"
EOF
cat > "$SCR/restart" <<EOF
old="\$(cat "$R1/watcher.pid" 2>/dev/null)"
group="\$(ps -o pgid= -p "\$old" 2>/dev/null | tr -d ' ')"
echo "restart: ending watcher group \$group" >> "$R1/journal"
[ -z "\$group" ] || kill -TERM -- "-\$group" 2>/dev/null
sleep 0.3
setsid -f "\$WA_INSTALL_DIR/wa-sentinel" watch-loop >/dev/null 2>&1 < /dev/null
EOF
cat > "$SCR/watch-loop" <<EOF
echo \$\$ > "$R1/watcher.pid"
if [ ! -f "$R1/ran" ]; then
  touch "$R1/ran"
  ( cd "$R1/empty" && WA_INSTALL_DIR="$INS1" WA_ROLLBACK_SENTINEL_GRACE=0 bash "$ROOT_DIR/scripts/rollback-node.sh" --install "$INS1" > "$R1/rollback.out" 2>&1; echo \$? > "$R1/rollback.rc" )
fi
while :; do sleep 1; done
EOF
cat > "$R1/shim/systemctl" <<EOF
#!/bin/bash
[ "\$1" = --user ] && shift
case "\$1" in
  show-environment|is-active) exit 0 ;;
  list-units) echo "wa-r1.service loaded active running fake node"; exit 0 ;;
  show) if [ "\$2" = wa-r1.service ]; then cat "$R1/serve.pid" 2>/dev/null || echo 0; else echo 0; fi; exit 0 ;;
  stop) p="\$(cat "$R1/serve.pid" 2>/dev/null)"; [ "\${p:-0}" -gt 0 ] && kill "\$p" 2>/dev/null; echo 0 > "$R1/serve.pid"; exit 0 ;;
  restart)
    p="\$(cat "$R1/serve.pid" 2>/dev/null)"; [ "\${p:-0}" -gt 0 ] && kill "\$p" 2>/dev/null   # never 'kill 0': that is this whole group
    sleep 5   # the slow node: the rollback is still verifying long after a fixed 2 s timer would have fired
    setsid -f bash -c 'echo \$\$ > "\$1/serve.pid"; exec -a "wa serve" "\$2" 600' _ "$R1" "$INS1/wa" >/dev/null 2>&1 < /dev/null
    sleep 0.3; exit 0 ;;
esac
echo "fake systemctl: unsupported: \$*" >&2; exit 1
EOF
cat > "$R1/shim/systemd-run" <<EOF
#!/bin/bash
while [ "\$#" -gt 0 ]; do case "\$1" in --unit|--setenv|-E|-p) shift 2 ;; --*) shift ;; *) break ;; esac; done
echo "systemd-run: unit started" >> "$R1/journal"
setsid -f "\$@" >> "$R1/journal" 2>&1 < /dev/null
EOF
chmod 755 "$R1/shim/systemctl" "$R1/shim/systemd-run"
# The node serves from the newer wa; the watcher runs the newer wa-sentinel, in a group of its own.
setsid -f bash -c 'echo $$ > "$1/serve.pid"; exec -a "wa serve" "$2" 600' _ "$R1" "$INS1/wa" >/dev/null 2>&1 < /dev/null
( cd "$R1/empty" && PATH="$R1/shim:$BASE_PATH:$SCR" WA_INSTALL_DIR="$INS1" setsid -f "$INS1/wa-sentinel" watch-loop >/dev/null 2>&1 < /dev/null )
sleep 0.5
FIRST_WATCHER="$(cat "$R1/watcher.pid" 2>/dev/null)"
for _ in $(seq 1 60); do
  [ -f "$R1/rollback.rc" ] && [ -n "$(cat "$R1/watcher.pid" 2>/dev/null)" ] && [ "$(cat "$R1/watcher.pid")" != "$FIRST_WATCHER" ] && break
  sleep 0.5
done
sleep 0.5
NEW_WATCHER="$(cat "$R1/watcher.pid" 2>/dev/null)"
sed 's/^/  hand-off | /' "$R1/rollback.out" 2>/dev/null; sed 's/^/  journal | /' "$R1/journal" 2>/dev/null
check '[ "$(cat "$R1/rollback.rc" 2>/dev/null)" = 0 ]' "R8 hand-off: the rollback inside the watcher did not exit 0 (rc=$(cat "$R1/rollback.rc" 2>/dev/null || echo 'none: the restart it handed off killed it'))"
check 'tail -1 "$R1/rollback.out" 2>/dev/null | grep -q "^rollback-node: rollback\(_unverified\| ok\)"' "R8 hand-off: the rollback did not print its last line: $(tail -1 "$R1/rollback.out" 2>/dev/null)"
check 'grep -q "runs the restored binary" "$R1/rollback.out" 2>/dev/null' "R8 hand-off: the 5 s node restart was not verified"
check '[ -n "$NEW_WATCHER" ] && [ "$NEW_WATCHER" != "$FIRST_WATCHER" ] && cmp -s "/proc/$NEW_WATCHER/exe" "$INS1/wa-sentinel"' \
  "R8 hand-off: afterwards the watcher (pid ${NEW_WATCHER:-none}, was $FIRST_WATCHER) does not execute the restored wa-sentinel"
check 'grep -q "ended after" "$R1/journal"' "R8 hand-off: the unit did not wait for the rollback's pid: $(cat "$R1/journal" 2>/dev/null)"
for pidfile in serve.pid watcher.pid; do
  p="$(cat "$R1/$pidfile" 2>/dev/null)"; g="$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' ')"
  [ -n "$g" ] && [ "$g" != 0 ] && kill -TERM -- "-$g" 2>/dev/null
done

[ "$failed" = 0 ] || { echo "FAIL test-rollback-keeps-its-pair: $failed of $((checks + failed)) checks failed" >&2; exit 1; }
echo "rollback keeps its pair ok: $checks checks"

#!/usr/bin/env bash
# `wa update --check` LEAVES NO CHILD BEHIND (C2 c, 03/12).
#
#   bash scripts/test-update-check-reaps.sh                  # WA_BIN defaults to ~/.local/bin/wa (run read-only)
#   WA_REAP_STRICT=1 bash scripts/test-update-check-reaps.sh # also refuses the supervisor's watchdog window
#
# WHAT WAS MEASURED. STEP 0's `wa update --check` on avell was killed by the tool runner as
# `background_descendants`. This row runs the same command on a scratch node (scratch HOME/WASM_AGENT_HOME under
# ~/.wasm-agent/tmp, a local bare origin one commit ahead, a stand-in wa-sentinel, no feed) with a unique token in
# its environment, and after the command has exited lists every process still carrying that token. The ONE
# survivor, every run (03/12, installed v0.1.3 . 81611d2a):
#
#   wa-operations-supervisor --port 0 --owner-pid <the wa that just exited> --rendezvous <home>/.wasm-agent/...
#
# for ~0.4 s. It is not a --check child: the host starts one supervisor per process on the first host.exec
# (rust/wa-capabilities/src/operations.rs `target()`, Command::spawn, never waited), and the supervisor's own
# watchdog (rust/wa-operations-supervisor/src/main.rs `watch`, a 500 ms poll of --owner-pid) settles and exits
# after its owner is gone. The git fetch, the sentinel preflight and the published-bundle question all finish
# inside the command: no git maintenance/gc daemon, no curl, no bash outlives it (measured here, and with
# gc.auto=1 on a scratch fetch: none).
#
# THE CLAIMS:
#   1. --check answers (exit 0, "behind" on this fixture);
#   2. NOTHING but that supervisor outlives the command - any other survivor fails the row by name;
#   3. the supervisor that does is owned by the exited wa, and is gone within the watchdog bound (2 s);
#   4. WA_REAP_STRICT=1: no survivor at all. RED until the host reaps its own supervisor at exit - a Rust change
#      (cargo held 03/12; the patch is written down in the mission REPORT, C2 c). The default run prints PENDING.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WA_BIN="${WA_BIN:-$HOME/.local/bin/wa}"
checks=0
fail() { echo "FAIL test-update-check-reaps: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
[ -x "$WA_BIN" ] || fail "no node binary at $WA_BIN"

BASE="$HOME/.wasm-agent/tmp"
mkdir -p "$BASE" || fail "cannot create $BASE"
S="$(mktemp -d "$BASE/update-check-reaps-XXXXXX")" || fail "no scratch directory"
trap 'rm -rf "$S"' EXIT
mkdir -p "$S/home" "$S/install"

# ---- the scratch node: a tree one commit behind its origin, a sentinel that answers preflight --------------
git init -q --bare "$S/origin.git"
git clone -q "$S/origin.git" "$S/tree" 2>/dev/null
( cd "$S/tree" && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m one && git push -q origin HEAD:main ) || fail "fixture: first commit"
OLD="$(git -C "$S/tree" rev-parse HEAD)"
( cd "$S/tree" && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m two && git push -q origin HEAD:main && git reset -q --hard "$OLD" ) || fail "fixture: second commit"
printf '%s\n' "$S/tree" > "$S/install/runtime-worktree.txt"
printf 'commit=%s\n' "$OLD" > "$S/install/installed.txt"
cat > "$S/install/wa-sentinel" <<'EOF'
#!/bin/sh
echo '{"schema":1,"ownership":"watcher_lifetime_lock","watcher":"running","watcher_pid":1,"capabilities":{"health_free":true,"atomic_deploy_dedupe":true},"pending_deploys":[],"inventory_verified":true}'
EOF
chmod +x "$S/install/wa-sentinel"

TOKEN="wa-reap-$$-$RANDOM"
survivors() { grep -lsa "WA_ROW_TOKEN=$TOKEN" /proc/[0-9]*/environ 2>/dev/null | sed 's#/proc/##; s#/environ##' | grep -vx "$$" || true; }

# ---- the command, in the background so its pid is known, then waited for ------------------------------------
( cd / && exec env HOME="$S/home" WASM_AGENT_HOME="$S/home" WA_INSTALL_DIR="$S/install" WASM_AGENT_LUA_ROOT="$ROOT_DIR" \
    WA_RELEASE_FEED=off WA_UPDATE_CHECK_TRANSPORT=none WA_ROW_TOKEN="$TOKEN" \
    "$WA_BIN" update --check ) > "$S/out.txt" 2>&1 &
WA_PID=$!
wait "$WA_PID"; RC=$?
[ "$RC" = 0 ] || fail "wa update --check exited $RC: $(head -5 "$S/out.txt")"
ok
grep -q 'behind origin/main' "$S/out.txt" || fail "--check did not answer 'behind' on a fixture one commit behind: $(head -3 "$S/out.txt")"
ok

T0=$(date +%s%N)
first="$(survivors)"
supervisor_seen=""
other=""
for p in $first; do
  cmd="$(tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null)"
  case "$cmd" in
    *wa-operations-supervisor*"--owner-pid $WA_PID "*) supervisor_seen="$p" ;;
    "") : ;;   # gone between the listing and the read
    *) other="$other
  pid $p: $cmd" ;;
  esac
done
[ -z "$other" ] || fail "a child outlived wa update --check:$other"
ok
gone_ms=0
if [ -n "$supervisor_seen" ]; then
  while kill -0 "$supervisor_seen" 2>/dev/null; do
    gone_ms=$(( ($(date +%s%N) - T0) / 1000000 ))
    [ "$gone_ms" -lt 2000 ] || fail "the supervisor of the exited wa ($supervisor_seen) is still alive after 2 s"
    sleep 0.02
  done
  gone_ms=$(( ($(date +%s%N) - T0) / 1000000 ))
fi
ok
left="$(survivors)"
[ -z "$left" ] || fail "processes still carry the row's token after the watchdog bound: $left"
ok

if [ -n "$supervisor_seen" ]; then
  line="wa-operations-supervisor (pid $supervisor_seen, --owner-pid $WA_PID = the exited wa) outlived the command by ~${gone_ms} ms, then exited by its own watchdog; nothing else survived"
  if [ "${WA_REAP_STRICT:-0}" = 1 ]; then
    fail "strict: $line"
  fi
  echo "  PENDING (Rust, cargo held): $line"
else
  echo "  no survivor at all: the host reaped its supervisor before exit"
fi
ok
echo "update check reaps ok: $checks checks"

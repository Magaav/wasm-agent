#!/usr/bin/env bash
# WHICH PID IS THE NODE (02/12, Fable): under a systemd unit it is the unit's MainPID, and the pid file is
# not read; without a unit the file must name the process on the node's port, and a disagreement is said.
#
#   bash scripts/test-node-pid-has-one-owner.sh            # every row
#   bash scripts/test-node-pid-has-one-owner.sh --row X    # one row: unit-verify | unit-upgrade | no-unit-mismatch
#
# Why: measured on avell 02/12. `scripts/verify-install.sh` failed 2 of 79 because it read
# `~/.local/bin/serve.pid`, which named 2335382 - the pid an upgrade had restarted the unit onto - while the
# unit's MainPID was 1133, started by systemd at the next boot with nothing to rewrite the file. The node was
# fine and the RECORD was stale; a pid file beside a unit is a second copy of a fact systemd already owns.
#
# Hermetic: one temp directory per row, a scratch install, a scratch home, a stub `ss`/`curl` and (for the
# upgrade row) a stub node binary. No real install, no real unit, no real manager: the machine's answer is
# stated through WA_SERVICE_PID / WA_SERVICE_UNIT_FILE, the seams scripts/lib/service-target.sh already has.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LIB="$ROOT/scripts/lib/service-target.sh"
FAILS=0; RAN=0
ok() { RAN=$((RAN+1)); echo "  ok   $*"; }
fail() { RAN=$((RAN+1)); FAILS=$((FAILS+1)); echo "  FAIL $*"; }
has() { case "$1" in *"$2"*) ok "$3" ;; *) fail "$3 (missing '$2' in: $1)" ;; esac; }
hasnt() { case "$1" in *"$2"*) fail "$3 (found '$2' in: $1)" ;; *) ok "$3" ;; esac; }

# The row's own scratch: an install, a home and a bin holding the stubs the scripts ask.
scratch() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-node-pid-XXXXXX")" || exit 2
  INST="$WORK/install"; HOME_DIR="$WORK/home"; BIN="$WORK/bin"
  mkdir -p "$INST" "$HOME_DIR" "$BIN" || exit 2
  # The scratch of the LAST row is cleared on exit: a RETURN trap would delete it under the
  # row still using it.
  trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
}

# A machine answer for the unit, without a unit manager: the install is where the unit's ExecStart points.
fake_unit() { # <pid>
  printf '[Service]\nExecStart=%s/wa serve --port 8799\nRestart=always\n' "$INST" > "$WORK/wa-serve.service"
  cat > "$BIN/ss" <<'SH'
#!/bin/sh
# The listener the fixture's unit runs. Nothing real is bound: the pid is the answer being tested.
  printf 'LISTEN 0 4096 127.0.0.1:8799 0.0.0.0:* users:(("wa",pid=%s,fd=3))\n' "$WA_TEST_LISTENER"
SH
  cat > "$BIN/curl" <<'SH'
#!/bin/sh
exit 22
SH
  chmod +x "$BIN/ss" "$BIN/curl" || return 1
  printf '%s' "$1" > "$WORK/unit-mainpid"
}

verify_json() { # <extra env...> -> the verifier's --json on stdout
  env HOME="$HOME_DIR" WASM_AGENT_HOME="$HOME_DIR" WA_INSTALL_DIR="$INST" WA_PORT=8799 \
    WA_SERVICE_UNIT=wa-serve.service WA_SERVICE_UNIT_FILE="$WORK/wa-serve.service" \
    WA_TEST_LISTENER="${WA_TEST_LISTENER:-}" \
    PATH="$BIN:$PATH" "$@" bash "$ROOT/scripts/verify-install.sh" --json 2>/dev/null
}

json_row() { # <json> <name> -> "status<TAB>detail" for the row whose name matches
  python3 - "$1" "$2" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
for row in data.get('results', []):
    if row.get('name') == sys.argv[2]:
        print('%s\t%s' % (row.get('status'), row.get('detail', '')))
        break
PY
}

# 1. A stale pid file beside a live unit: the verifier is green on the node's pid CHECK, and never reads the file.
row_unit_verify() {
  scratch
  fake_unit 4242
  printf '999999\n' > "$INST/serve.pid"
  chmod 000 "$INST/serve.pid"
  local json row
  json="$(WA_SERVICE_PID=4242 WA_TEST_LISTENER=4242 verify_json)"
  row="$(json_row "$json" 'the pid on :8799 is the node')"
  case "$row" in
    ok*) ok "a stale pid file beside a live unit is green" ;;
    *) fail "the pid check under a unit: ${row:-no such row} (json: ${json:0:200})" ;;
  esac
  has "$row" 'wa-serve.service' "the verdict names the unit that owns the pid"
  has "$row" 'MainPID 4242' "and the MainPID it asked for"
  hasnt "$json" '999999' "the stale file was never read (its pid appears nowhere in the verdict)"
}

# 2. An upgrade under a unit writes no serve.pid, and removes the copy it finds.
#
# The upgrade is refused inside a node turn by design (a node cannot replace itself), and this row may well be
# run from one: `setsid --fork` puts the run in its own session so the fixture is the machine, not the turn.
row_unit_upgrade() {
  scratch
  local port="$((21000 + (($$ + 11) % 20000)))"
  # A stub node: upgrade.sh asks it for --build-info and never gets as far as serving (the staging run stops
  # before the swap, which is why the exit it takes is 0 and no listener is needed).
  cat > "$INST/wa" <<'SH'
#!/bin/sh
case "${1:-}" in
  --build-info) printf 'commit=%s\n' "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ;;
  *) sleep 300 ;;
esac
SH
  chmod +x "$INST/wa"
  cp -f "$INST/wa" "$WORK/candidate"
  # The terminal program ships with the node: a release without it is refused before anything is placed.
  printf '#!/bin/sh\nexit 0\n' > "$WORK/wa-term" && chmod +x "$WORK/wa-term"
  cp -f "$WORK/wa-term" "$WORK/wa-operations-supervisor"
  chmod +x "$WORK/candidate"
  local hash; hash="$(sha256sum < "$WORK/candidate" | awk '{print $1}')"
  printf 'commit=unknown\nsource_commit_hint=unknown\nsha256=%s\n' "$(sha256sum < "$INST/wa" | awk '{print $1}')" > "$INST/installed.txt"
  printf '%s\n' "$hash" > "$INST/.upgrade-proof"
  # The copy this rule is about: a pid file left by the last upgrade that restarted the unit.
  printf '1000001\n' > "$INST/serve.pid"
  sleep 300 & local old_pid=$!
  fake_unit "$old_pid"
  cat > "$BIN/curl" <<'SH'
#!/bin/sh
printf '%s' '{"ok":true,"node_state":{"state":"idle","busy_threads":0,"queue":0},"runs":[],"queue":0,"subagents":{"active":0,"running":0,"queued":0},"state":"alive"}'
SH
  chmod +x "$BIN/curl"
  local out="$WORK/upgrade.out" rc="$WORK/upgrade.rc"
  # The child shell expands these, so they are spelled out here: a setsid run inherits no parent variables.
  local run="bash '$ROOT/scripts/upgrade.sh' '$WORK/candidate' >>'$out' 2>&1; echo \$? >'$rc'"
  local owner; owner="$(. "$ROOT/scripts/lib/turn-guard.sh"; turn_owner)"
  if [ -n "$owner" ]; then
    if ! command -v setsid >/dev/null 2>&1; then
      echo "  SKIP unit-upgrade: this shell is inside a '$owner' turn and there is no setsid to leave it"
      kill "$old_pid" 2>/dev/null; return 0
    fi
    env ROOT="$ROOT" WA_INSTALL_DIR="$INST" WA_PORT="$port" WA_SERVICE_UNIT=wa-serve.service \
      WA_SERVICE_UNIT_FILE="$WORK/wa-serve.service" WA_SERVICE_PID="$old_pid" \
      WA_VERSION_STAGING="$WORK/stage" WASM_AGENT_HOME="$HOME_DIR" HOME="$HOME_DIR" \
      WA_UPGRADE_VIA=test-node-pid PATH="$BIN:$PATH" \
      setsid --fork bash -c "$run" >/dev/null 2>&1
  else
    env ROOT="$ROOT" WA_INSTALL_DIR="$INST" WA_PORT="$port" WA_SERVICE_UNIT=wa-serve.service \
      WA_SERVICE_UNIT_FILE="$WORK/wa-serve.service" WA_SERVICE_PID="$old_pid" \
      WA_VERSION_STAGING="$WORK/stage" WASM_AGENT_HOME="$HOME_DIR" HOME="$HOME_DIR" \
      WA_UPGRADE_VIA=test-node-pid PATH="$BIN:$PATH" \
      bash -c "$run" >/dev/null 2>&1
  fi
  local i; for i in $(seq 1 300); do [ -f "$rc" ] && break; sleep 0.1; done
  local log; log="$(cat "$out" 2>/dev/null)"
  kill "$old_pid" 2>/dev/null
  if [ ! -f "$rc" ]; then fail "the upgrade never finished (see $out): ${log:0:300}"; return 0; fi
  hasnt "$log" 'a CLI turn needs a sentinel' "the run was not refused as a turn (the fixture is its own machine)"
  has "$log" 'wa-serve.service' "the upgrade saw the unit that owns the node"
  if [ -e "$INST/serve.pid" ]; then
    fail "an upgrade under a unit left a serve.pid behind: $(cat "$INST/serve.pid" 2>/dev/null)"
  else
    ok "an upgrade under a unit removed the serve.pid copy"
  fi
  case "$log" in
    *"removed serve.pid"*|*"not writing serve.pid"*) ok "and it says so by name" ;;
    *) fail "the removal was silent: ${log:0:300}" ;;
  esac
}

# 3. No unit and a disagreement: the port holder is the answer and the file is said to be stale, never trusted.
row_no_unit_mismatch() {
  scratch
  fake_unit 1234
  printf '4242\n' > "$INST/serve.pid"
  local json row
  json="$(WA_SERVICE_PID=0 WA_TEST_LISTENER=1234 verify_json)"
  row="$(json_row "$json" 'the pid on :8799 is the node')"
  case "$row" in
    fail*) ok "a disagreement with no unit is red" ;;
    *) fail "the pid check with no unit and a stale file: ${row:-no such row}" ;;
  esac
  has "$row" '1234' "the verdict names the process on the port"
  has "$row" '4242' "and the pid the file names"
  has "$row" 'is not that process' "and that the file's pid is not the node"
  has "$row" 'stale' "and that the file is stale"
  has "$row" 'not trusted' "and that it is not trusted"
  has "$row" "$INST/serve.pid" "naming the file it refused to trust"
}


# 4. Fable 02/12 14:40Z (1): A FOREIGN PROCESS ON THE PORT IS NOT "THE NODE THIS DEPLOY WILL RESTART".
# wa_read_node_pid answers source=port with whoever holds the port, so taking EXPECTED_PID from it made that
# sentence true for any process there and the refusal below it unreachable. The fixture has no unit and no
# pid file, and the port held by a node of ANOTHER install.
row_deploy_foreign_port() {
  scratch
  local port="$((22000 + (($$ + 13) % 20000)))"
  printf 'commit=unknown\nvia=fixture\n' > "$INST/installed.txt"
  printf '#!/bin/sh\nexit 0\n' > "$INST/wa"; chmod +x "$INST/wa"
  # A source tree that IS origin/main and clean, so the deploy's own "quiet canonical tree" gate passes at once
  # and the row judges the PORT gate. Nothing here is the operator's checkout.
  mkdir -p "$WORK/tree"
  cp -a "$ROOT/scripts" "$ROOT/lua" "$WORK/tree/" 2>/dev/null || true
  git -C "$WORK/tree" init -q -b main
  git -C "$WORK/tree" add -A >/dev/null 2>&1; git -C "$WORK/tree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m fixture
  git -C "$WORK/tree" update-ref refs/remotes/origin/main HEAD
  git -C "$WORK/tree" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  sleep 300 & local foreign=$!
  cat > "$BIN/ss" <<SH
#!/bin/sh
printf 'LISTEN 0 4096 127.0.0.1:$port 0.0.0.0:* users:((\"wa\",pid=$foreign,fd=3))\\n'
SH
  cat > "$INST/wa-sentinel" <<'SH'
#!/bin/sh
echo "sentinel: up"
SH
  chmod +x "$BIN/ss" "$INST/wa-sentinel"
  mkdir -p "$WORK/proc/$foreign"
  printf '/opt/another-install/wa\n' > "$WORK/proc/$foreign/exe"
  local log
  log="$(env HOME="$HOME_DIR" WASM_AGENT_HOME="$HOME_DIR" WA_INSTALL_DIR="$INST" WA_PORT="$port" \
    WA_DEPLOY_ROOT="$WORK/tree" WA_DEPLOY_TREE_WAIT=10 WA_PROC_ROOT="$WORK/proc" WA_SERVICE_PID=0 WA_SERVICE_UNIT_FILE="$WORK/no-such.service" \
    PATH="$BIN:$PATH" timeout 90 bash "$ROOT/scripts/deploy.sh" --reason "row: a foreign port holder" 2>&1)"
  kill "$foreign" 2>/dev/null
  has "$log" 'two installs, one port' "a listener from another install is refused as two installs, one port"
  hasnt "$log" 'the node this deploy will restart' "and the port holder is not called the node this deploy will restart"
}

# 5. The same fixture with the port held by a node of THIS install and nothing naming it: the gate says so and
# carries on - it must not claim the holder is named (that was the vacuous sentence), and it must not refuse a
# node that is this install's.
row_deploy_unnamed_holder() {
  scratch
  local port="$((24000 + (($$ + 17) % 20000)))"
  printf 'commit=unknown\nvia=fixture\n' > "$INST/installed.txt"
  printf '#!/bin/sh\nexit 0\n' > "$INST/wa"; chmod +x "$INST/wa"
  # A source tree that IS origin/main and clean, so the deploy's own "quiet canonical tree" gate passes at once
  # and the row judges the PORT gate. Nothing here is the operator's checkout.
  mkdir -p "$WORK/tree"
  cp -a "$ROOT/scripts" "$ROOT/lua" "$WORK/tree/" 2>/dev/null || true
  git -C "$WORK/tree" init -q -b main
  git -C "$WORK/tree" add -A >/dev/null 2>&1; git -C "$WORK/tree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m fixture
  git -C "$WORK/tree" update-ref refs/remotes/origin/main HEAD
  git -C "$WORK/tree" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  sleep 300 & local holder=$!
  cat > "$BIN/ss" <<SH
#!/bin/sh
printf 'LISTEN 0 4096 127.0.0.1:$port 0.0.0.0:* users:((\"wa\",pid=$holder,fd=3))\\n'
SH
  cat > "$INST/wa-sentinel" <<'SH'
#!/bin/sh
echo "sentinel: up"
SH
  chmod +x "$BIN/ss" "$INST/wa-sentinel"
  mkdir -p "$WORK/proc/$holder"
  printf '%s/wa\n' "$INST" > "$WORK/proc/$holder/exe"
  local log
  log="$(env HOME="$HOME_DIR" WASM_AGENT_HOME="$HOME_DIR" WA_INSTALL_DIR="$INST" WA_PORT="$port" \
    WA_DEPLOY_ROOT="$WORK/tree" WA_DEPLOY_TREE_WAIT=10 WA_PROC_ROOT="$WORK/proc" WA_SERVICE_PID=0 WA_SERVICE_UNIT_FILE="$WORK/no-such.service" \
    PATH="$BIN:$PATH" timeout 90 bash "$ROOT/scripts/deploy.sh" --reason "row: an unnamed holder" 2>&1)"
  kill "$holder" 2>/dev/null
  has "$log" 'nothing names it' "a port holder nothing names is said, not called the node"
  has "$log" 'no unit runs this node' "with the reason: no unit, and no serve.pid naming it"
  hasnt "$log" 'the node this deploy will restart' "the vacuous sentence is gone"
}

ROWS="unit-verify unit-upgrade no-unit-mismatch deploy-foreign-port deploy-unnamed-holder"
case "${1:-}" in
  --row) ROWS="${2:-}"; shift 2 ;;
  ''|--all) shift || true ;;
  *) echo "usage: bash scripts/test-node-pid-has-one-owner.sh [--row unit-verify|unit-upgrade|no-unit-mismatch|deploy-foreign-port|deploy-unnamed-holder]" >&2; exit 2 ;;
esac
for row in $ROWS; do
  case "$row" in
    unit-verify) echo "== a stale pid file beside a live unit"; row_unit_verify ;;
    unit-upgrade) echo "== an upgrade under a unit"; row_unit_upgrade ;;
    no-unit-mismatch) echo "== no unit and a disagreement"; row_no_unit_mismatch ;;
    deploy-foreign-port) echo "== a foreign process on the port"; row_deploy_foreign_port ;;
    deploy-unnamed-holder) echo "== a holder nothing names"; row_deploy_unnamed_holder ;;
    *) echo "test-node-pid-has-one-owner: unknown row '$row'" >&2; exit 2 ;;
  esac
done
if [ "$FAILS" -gt 0 ]; then echo "node-pid-has-one-owner FAILED ($FAILS of $RAN checks)"; exit 1; fi
echo "node-pid-has-one-owner ok ($RAN checks)"

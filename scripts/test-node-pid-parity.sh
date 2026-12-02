#!/usr/bin/env bash
# ONE QUESTION, THREE IMPLEMENTATIONS (Fable 02/12 14:40Z): the shell library, the CLI and the sentinel all
# answer "which pid is the node". They may stay three - each is written in the language of its own layer - but
# they must agree, and this row is the agreement: the same six machines, run through all three, compared.
#
#   bash scripts/test-node-pid-parity.sh
#
# The machines (scratch only: a fake systemctl, a fake ss, a scratch install, a scratch home):
#   1. a unit loaded in the USER scope, MainPID 4242      -> unit 4242
#   2. a unit loaded in the SYSTEM scope, MainPID 4242    -> unit 4242
#   3. the same unit inactive (MainPID 0) + a pid file naming a live process -> file <pid>
#   4. a stale pid file (a pid that is gone) + the port held by a live process -> port <pid>
#   5. no pid file + the port held                                     -> port <pid>
#   6. nothing at all (no unit, no file, no listener)                  -> none
#
# THE ONE KNOWN ASYMMETRY, stated here rather than hidden: the CLI (lua/core/services_cli.lua) has no port
# probe - its file branch asks liveness, which is the question its own gate needs - so on 4 and 5 it answers
# nil where the other two answer the port holder. This row asserts that exactly: shell == sentinel on every
# machine, and the CLI equal to them wherever it answers (1, 2, 3, 6), nil on 4 and 5 by name.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
SENTINEL="${WA_SENTINEL_BIN:-${CARGO_TARGET_DIR:-$ROOT/rust/wa-sentinel/target}/debug/wa-sentinel}"
if [ ! -x "$SENTINEL" ]; then
  if command -v cargo >/dev/null 2>&1; then
    echo "parity: building the sentinel (the third implementation)"
    cargo build --offline --quiet --manifest-path rust/wa-sentinel/Cargo.toml >/dev/null 2>&1 || true
    [ -x "$SENTINEL" ] || SENTINEL="$ROOT/rust/wa-sentinel/target/debug/wa-sentinel"
    [ -x "$SENTINEL" ] || SENTINEL="${CARGO_TARGET_DIR:-$ROOT/rust/wa-sentinel/target}/debug/wa-sentinel"
  fi
fi
if [ ! -x "$SENTINEL" ]; then
  echo "test-node-pid-parity: SKIPPED (no wa-sentinel binary: build rust/wa-sentinel or set WA_SENTINEL_BIN)"
  exit 3
fi
BIN_BIN="${WA_BIN:-}"
NODE="$BIN_BIN"
[ -n "$NODE" ] && [ -x "$NODE" ] || NODE="$(command -v wa || true)"
if [ -z "$NODE" ] || [ ! -x "$NODE" ]; then
  echo "test-node-pid-parity: SKIPPED (no wa binary for the CLI half: set WA_BIN)"
  exit 3
fi

FAILS=0; RAN=0
ok() { RAN=$((RAN+1)); echo "  ok   $*"; }
fail() { RAN=$((RAN+1)); FAILS=$((FAILS+1)); echo "  FAIL $*"; }
same() { case "$1" in "$2") ok "$3" ;; *) fail "$3 (shell/lua/sentinel said: $1 | $2)" ;; esac; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-node-pid-parity-XXXXXX")" || exit 2
trap 'rm -rf "$WORK"' EXIT
INST="$WORK/install"; HOME_DIR="$WORK/home"; BIN="$WORK/bin"
mkdir -p "$INST" "$HOME_DIR" "$BIN" || exit 2
printf '#!/bin/sh\nexit 0\n' > "$INST/wa"; chmod +x "$INST/wa"
# A PORT NOTHING LISTENS ON: with the fixtures' fake ss silent, the real /proc scan runs next, and a
# fixture that used the node's own port would read THIS machine's node into the comparison.
PORT=$((30000 + ($$ % 20000)))

# The machine's own answer, stated: one fake systemctl per fixture.
fake_systemctl() { # <user-scope: 1|0> <loadstate> <mainpid>
  cat > "$BIN/systemctl" <<SH
#!/bin/sh
uv=0; case "\$1" in --user) uv=1; shift ;; esac
case "\$*" in show-environment) exit 0 ;; esac
if [ "\$uv" = "$1" ]; then ls="$2"; mp="$3"; else ls=not-found; mp=0; fi
case "\$*" in
  "show wa-serve.service -p LoadState --value") echo "\$ls" ;;
  "show wa-serve.service -p MainPID --value") echo "\$mp" ;;
  "show wa-serve.service -p ExecStart --value") [ "\$ls" = loaded ] && echo "path=$INST/wa" || echo "" ;;
  "show wa-serve.service -p Restart --value") echo "" ;;
  *) echo "" ;;
esac
exit 0
SH
  chmod +x "$BIN/systemctl"
}
fake_ss() { # <pid|empty>
  printf '#!/bin/sh\n' > "$BIN/ss"
  if [ -n "${1:-}" ]; then printf 'echo %s\n' "'LISTEN 0 4096 127.0.0.1:$PORT 0.0.0.0:* users:((\"wa\",pid=$1,fd=3))'" >> "$BIN/ss"
  else printf 'exit 0\n' >> "$BIN/ss"; fi
  chmod +x "$BIN/ss"
}

# The CLI's answer, as its own module computes it (the node runs this file).
cat > "$WORK/answer.lua" <<'LUA'
local cli = dofile('lua/core/services_cli.lua')
local who = cli.node_pid({})
if who and who.pid then print(string.format('%s\t%s', tostring(who.pid), tostring(who.source)))
elseif who and who.refused then print('none\trefused')
else print('none\tnone') end
return 0
LUA

answer_shell() { # -> "<pid|none>	<source>"
  env HOME="$HOME_DIR" WASM_AGENT_HOME="$HOME_DIR" WA_INSTALL_DIR="$INST" WA_PORT=$PORT WA_SERVICE_UNIT=wa-serve.service \
    PATH="$BIN:$PATH" bash -c '. "$1/scripts/lib/service-target.sh"; wa_read_node_pid; printf "%s\t%s\n" "${WA_NODE_PID:-none}" "$WA_NODE_PID_SOURCE"' _ "$ROOT" 2>/dev/null
}
answer_lua() {
  env HOME="$HOME_DIR" WASM_AGENT_HOME="$HOME_DIR" WA_INSTALL_DIR="$INST" WA_PORT=$PORT WASM_AGENT_PORT=$PORT \
    WA_SERVICE_UNIT=wa-serve.service WASM_AGENT_LUA_ROOT="$ROOT" WA_SCRIPT="$WORK/answer.lua" PATH="$BIN:$PATH" \
    "$NODE" --db "$WORK/p.db" 2>/dev/null | tail -1
}
answer_rust() {
  env HOME="$HOME_DIR" WASM_AGENT_HOME="$HOME_DIR" WA_INSTALL_DIR="$INST" WA_PORT=$PORT WASM_AGENT_PORT=$PORT \
    WA_SERVICE_UNIT=wa-serve.service PATH="$BIN:$PATH" "$SENTINEL" which-pid 2>/dev/null | tail -1
}

run_machine() { # <name> <expected answer for shell+sentinel> <expected answer for the CLI>
  local name="$1" want_shell="$2" want_lua="$3" shell lua rust
  sleep 0.2
  shell="$(answer_shell)"; lua="$(answer_lua)"; rust="$(answer_rust)"
  same "$shell" "$rust" "$name: the shell library and the sentinel agree ($rust)"
  if [ "$want_shell" != "$want_lua" ]; then
    same "$lua" "$want_lua" "$name: the CLI answers what it can ($want_lua)"
  else
    same "$lua" "$want_shell" "$name: all three agree ($want_shell)"
  fi
}

echo "== 1. a unit loaded in the user scope"
fake_systemctl 1 loaded 4242; fake_ss ""
run_machine "user-scope unit" $'4242\tunit' $'4242\tunit'

echo "== 2. a unit loaded in the system scope"
fake_systemctl 0 loaded 4242; fake_ss ""
run_machine "system-scope unit" $'4242\tunit' $'4242\tunit'

echo "== 3. the unit inactive, a live pid file"
sleep 300 & LIVE=$!
fake_systemctl 1 loaded 0; fake_ss ""
printf '%s\n' "$LIVE" > "$INST/serve.pid"
run_machine "inactive unit, live file" "$LIVE"$'\t'"file" "$LIVE"$'\t'"file"

echo "== 4. a stale pid file, the port held"
printf '999999\n' > "$INST/serve.pid"; fake_systemctl 1 loaded 0; fake_ss "$LIVE"
run_machine "stale file, held port" "$LIVE"$'\t'"port" "none"$'\t'"none"

echo "== 5. no pid file, the port held"
rm -f "$INST/serve.pid"; fake_systemctl 1 loaded 0; fake_ss "$LIVE"
run_machine "no file, held port" "$LIVE"$'\t'"port" "none"$'\t'"none"

echo "== 6. nothing at all"
rm -f "$INST/serve.pid"; fake_systemctl 1 not-found 0; fake_ss ""
run_machine "nothing" $'none\tnone' $'none\tnone'
kill "$LIVE" 2>/dev/null

if [ "$FAILS" -gt 0 ]; then echo "node-pid parity FAILED ($FAILS of $RAN checks)"; exit 1; fi
echo "node-pid parity ok ($RAN checks)"

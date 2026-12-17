#!/usr/bin/env bash
# AN UPDATE THAT TELLS BOTH TRUTHS PASSES verify-install (GATE 1, Fable 03/12 17:41Z).
#
# THE FAILURE THIS EXISTS FOR, measured in the avell update rehearsal 2 (run C, G2): a clean 'wa update' on a
# staged-tree install (<install>/lua-core/lua/core exists) whose binary came from release node-896df3244557 while the
# tree was at e449e58a1e5f (a later commit that differs by Lua only) left scripts/verify-install.sh at rc 1 twice:
#   FAIL the install is one commit - changed: install wa-sentinel (94bbdc6aba33 is not 4a527f9f0d7c)
#   FAIL the parts and the record name one commit - installed.txt e449e58a1e5f, the parts 896df3244557
# (1) upgrade.sh named the parts after the PROGRAM's build stamp, though it had just proved they are the tree's;
# (2) deploy.sh replaces wa-sentinel after upgrade.sh wrote the parts list, and nothing re-read it.
#
# WHAT IT DOES, on a scratch install and a scratch git tree, with the REAL scripts:
#   1. a tree with three commits: R (running), A (a compiled change: the release binary's commit), B (Lua only);
#   2. the REAL scripts/upgrade.sh installs a candidate stamped A from tree B (a reused build: same compiled inputs),
#      then the REAL sentinel-install and sentinel-parts blocks of scripts/deploy.sh replace wa-sentinel;
#   3. the parts list says commit B and programs_commit A, the record says commit=B and binary_commit=A, and it holds
#      the NEW wa-sentinel digest; scripts/verify-install.sh exits 0;
#   4. one program's bytes flipped (wa-term): rc 1, and the failing row names wa-term;
#   5. a real mismatch is still refused: the record naming another binary commit, or the same split on an embedded
#      node that never proved its Lua equal (no lua-core/lua/core, no cover_lua_verified=yes).
#
# Hermetic: mktemp under the runner's TMPDIR, a scratch home, stubbed curl/systemctl, a stub node on a free port, and
# nothing outside the temp tree is read or written. Processes are killed by the pids this row recorded, never by name.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-twotruths-XXXXXX")" || { echo "REFUSED two-truths: no scratch directory under ${TMPDIR:-/tmp}" >&2; exit 2; }
PIDS="$WORK/pids"; : > "$PIDS"
cleanup() {
  while read -r pid; do [ -n "$pid" ] && kill "$pid" 2>/dev/null; done < "$PIDS"
  rm -rf "$WORK"
  [ -n "${SCRATCH_HOME:-}" ] && rm -rf "$SCRATCH_HOME"
}
trap cleanup EXIT
checks=0; failed=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); failed=$((failed + 1)); printf '  FAIL %s\n' "$*"; }

. "$ROOT/scripts/lib/scratch-home.sh"
scratch_root="$(wa_scratch_root test-two-truths)" || exit 2
mkdir -p "$scratch_root"
SCRATCH_HOME="$(mktemp -d "$scratch_root/home.XXXXXX" 2>/dev/null)" || { echo "REFUSED two-truths: no scratch home under $scratch_root" >&2; exit 2; }
wa_scratch_home_guard "$SCRATCH_HOME" || exit 2
CONFIG_DIR="$SCRATCH_HOME/.wasm-agent"; mkdir -p "$CONFIG_DIR"

# THE NODE'S /health, as a GREEN self-wake loop publishes it (scripts/lib/health-wakes.sh reads every field here).
HEALTH_BODY='{"ok":true,"build":"9.9.9","node_state":{"busy_threads":0,"queue":0,"state":"idle"},"subagents":{"active":0,"queued":0,"running":0},"runs":[],"queue":0,"worker":"alive","wakes":{"known":true,"last_tick":{"outcome":"ok"},"ticks_since_start":3,"ticking_for_s":30,"published_age_ms":100,"dispatchable":0,"oldest_dispatchable_age_s":0,"deploy_waiting":0}}'
STUB="$WORK/bin"; mkdir -p "$STUB"
printf '#!/bin/sh\nprintf %%s %s\n' "'$HEALTH_BODY'" > "$STUB/curl"
# NO REAL UNIT IS ASKED ANYTHING: the machine this runs on has its own wa-serve/wa-sentinel units.
printf '#!/bin/sh\nexit 1\n' > "$STUB/systemctl"
chmod +x "$STUB/curl" "$STUB/systemctl"

make_node() { # path commit label -> a stub that names its build, answers 'status' as a watching sentinel, serves /health
  cat > "$1" <<WASH
#!/bin/sh
# $3
case "\$1" in
  --build-info) printf 'version=9.9.9\ncommit=$2\ntree=2222222222222222222222222222222222222222\ndirty=false\nsource=git\nbuilt_epoch=1795000000\nancestors=1\nancestors_complete=true\n' ;;
  --version) echo 'wasm-agent 9.9.9' ;;
  status) printf 'sentinel:  up    watching (pid 1)  no port of its own\nrequests:  0 waiting, 0 done, 0 failed\n' ;;
  serve)
    port=''
    while [ \$# -gt 0 ]; do case "\$1" in --port) shift; port="\${1:-}" ;; esac; shift; done
    exec python3 -c "
import http.server, sys
port = int(sys.argv[1]); body = sys.argv[2].encode()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
" "\$port" '$HEALTH_BODY' ;;
  *) exit 0 ;;
esac
WASH
  chmod +x "$1"
}
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }

echo "--- 1. a tree of three commits: R running, A a compiled change (the release), B Lua only (the tip) ---"
TREE="$WORK/tree"
mkdir -p "$TREE/scripts/lib" "$TREE/rust/wa-host/src" "$TREE/lua/core"
cp -f "$ROOT/scripts/upgrade.sh" "$ROOT/scripts/verify-install.sh" "$TREE/scripts/"
cp -f "$ROOT"/scripts/lib/*.sh "$ROOT/scripts/lib/shipped-set.mjs" "$TREE/scripts/lib/"
printf '#!/bin/sh\necho tree deploy\n' > "$TREE/scripts/deploy.sh"
printf 'tree components\n' > "$TREE/components.lock"
mkdir -p "$TREE/config"; printf 'tree keys\n' > "$TREE/config/release-keys.txt"
cat > "$TREE/scripts/deploy-shipped.json" <<'JSON'
{
  "schema": 1,
  "files": ["scripts/deploy.sh", "scripts/verify-install.sh", "components.lock", "config/release-keys.txt"],
  "globs": [],
  "wave_closure_files": []
}
JSON
# THE UI upgrade.sh ships beside the program (the set scripts/test-one-commit-install.sh's parts tree carries).
mkdir -p "$TREE/ui/fonts"
for name in index.html app.js components.js style.css render.wasm manifest.webmanifest service-worker.js icon-192.png icon-512.png; do
  printf 'tree %s\n' "$name" > "$TREE/ui/$name"
done
printf '@font-face { font-family: "JetBrains Mono"; src: url("fonts/JetBrainsMono-Regular.ttf") format("truetype"); }\n' > "$TREE/ui/fonts.css"
for face in waIcons-Regular.ttf JetBrainsMono-Regular.ttf JetBrainsMono-Bold.ttf OFL-JetBrainsMono.txt LICENSE-SymbolsNerdFont-MIT.txt; do
  printf 'tree %s\n' "$face" > "$TREE/ui/fonts/$face"
done
printf 'target/\n' > "$TREE/.gitignore"
printf 'fn main() {}\n' > "$TREE/rust/wa-host/src/main.rs"
printf 'return "R"\n' > "$TREE/lua/core/agent.lua"
git_c() { git -C "$TREE" -c user.email=row@example.invalid -c user.name='two truths row' "$@"; }
git_c init -q . && git_c add -A && git_c commit -q -m R
R="$(git -C "$TREE" rev-parse HEAD)"
printf 'fn main() { println!("A"); }\n' > "$TREE/rust/wa-host/src/main.rs"
git_c commit -q -am A
A="$(git -C "$TREE" rev-parse HEAD)"
printf 'return "B"\n' > "$TREE/lua/core/agent.lua"
git_c commit -q -am B
B="$(git -C "$TREE" rev-parse HEAD)"
. "$ROOT/scripts/lib/node-binaries.sh"
if [ "$(wa_compiled_inputs_digest "$TREE" "$A")" = "$(wa_compiled_inputs_digest "$TREE" "$B")" ] \
   && [ "$(wa_compiled_inputs_digest "$TREE" "$R")" != "$(wa_compiled_inputs_digest "$TREE" "$A")" ]; then
  ok "A and B have the same compiled inputs (B differs by Lua only), R does not"
else
  bad "the fixture is not the case: compiled inputs R/A/B do not split as R != A = B"
fi
mkdir -p "$TREE/target"
make_node "$TREE/target/wa" "$A" "the release binary, built from A"
make_node "$TREE/target/wa-term" "$A" "wa-term from A"
make_node "$TREE/target/wa-operations-supervisor" "$A" "supervisor from A"
NEW_SENTINEL="$WORK/wa-sentinel-new"; make_node "$NEW_SENTINEL" "$A" "the release's wa-sentinel"

echo "--- 2. a staged-tree install running R; the REAL upgrade.sh installs A's binary with B's parts ---"
INST="$WORK/install"
mkdir -p "$INST/scripts/lib" "$INST/ui" "$INST/lua-core/lua/core"
cp -f "$ROOT"/scripts/lib/*.sh "$ROOT/scripts/lib/shipped-set.mjs" "$INST/scripts/lib/"
make_node "$INST/wa" "$R" "the running node, R"
make_node "$INST/wa-sentinel" "$R" "the running wa-sentinel, R"
printf 'return "B"\n' > "$INST/lua-core/lua/core/agent.lua"
printf 'commit %s\n' "$B" > "$INST/lua-core/manifest.txt"
printf 'old index\n' > "$INST/ui/index.html"
printf 'commit=%s\ntree=2222222222222222222222222222222222222222\ndirty=false\nsha256=%s\n' "$R" "$(sha256sum < "$INST/wa" | awk '{print $1}')" > "$INST/installed.txt"
sha256sum < "$TREE/target/wa" | awk '{print $1}' > "$INST/.upgrade-proof"
cat > "$INST/wa-watchdog" <<'WSH'
#!/bin/sh
case "$1" in
  swap)
    binary="$2"; home=''
    while [ "$#" -gt 0 ]; do case "$1" in --home) shift; home="${1:-}" ;; --sha256|--wait-ms) shift ;; esac; shift; done
    [ -n "$home" ] || exit 2
    mkdir -p "$home"
    old=''; [ -f "${binary%/*}/serve.pid" ] && old="$(tr -d '[:space:]' < "${binary%/*}/serve.pid")"
    [ -n "$old" ] && kill "$old" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do ss -ltn 2>/dev/null | grep -q ":${WA_TEST_PORT:-1} " || break; sleep 0.1; done
    "$binary" serve --port "${WA_TEST_PORT:-1}" >/dev/null 2>&1 &
    echo $! >> "${WA_TEST_PIDS:-/dev/null}"; echo $! > "$home/kernel.pid"; echo $! > "${binary%/*}/serve.pid"
    for _ in $(seq 1 100); do ss -ltn 2>/dev/null | grep -q ":${WA_TEST_PORT:-1} " && exit 0; sleep 0.1; done
    exit 1 ;;
  *) exit 0 ;;
esac
WSH
chmod +x "$INST/wa-watchdog"
PORT="$(free_port)"
"$INST/wa" serve --port "$PORT" >/dev/null 2>&1 &
echo $! >> "$PIDS"; echo $! > "$INST/serve.pid"
for _ in $(seq 1 50); do ss -ltn 2>/dev/null | grep -q ":$PORT " && break; sleep 0.1; done
UPG="$(env -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY -u WA_DEPLOY_ROOT -u COMMIT \
  WA_INSTALL_DIR="$INST" WA_PORT="$PORT" WA_SENTINEL_SCRIPTS="$WORK/no-sentinel" \
  WA_WATCHDOG=1 WA_TEST_PORT="$PORT" WA_TEST_PIDS="$PIDS" WA_IDLE_TIMEOUT=5 WA_UPGRADE_IDLE_POLL=1 \
  WASM_AGENT_HOME="$SCRATCH_HOME" WA_HOME_BEFORE_OVERRIDE="$SCRATCH_HOME" PATH="$STUB:$PATH" \
  bash "$TREE/scripts/upgrade.sh" "$TREE/target/wa" 2>&1)"; UPG_RC=$?
printf '%s\n' "$UPG" | grep -E 'restamped|parts of this commit staged|installed the parts|refused|upgraded and recorded' | sed 's/^/    /'
[ "$UPG_RC" = 0 ] && ok "upgrade.sh installed the reused build (rc 0)" || bad "upgrade.sh rc $UPG_RC: $(printf '%s\n' "$UPG" | tail -5 | tr '\n' ' ')"

echo "--- 3. deploy.sh's REAL sentinel steps replace wa-sentinel after the parts list was written ---"
OLD_SENT="$(sha256sum < "$INST/wa-sentinel" | awk '{print $1}')"
BLOCK="$WORK/sentinel-steps.sh"
{
  echo 'set -uo pipefail'
  printf 'INSTALL_DIR=%q\nROOT=%q\nCONFIG_DIR=%q\n' "$INST" "$ROOT" "$CONFIG_DIR"
  echo 'SENTINEL_NAME=wa-sentinel'
  echo 'SENTINEL_OWNER_FILE=""'
  echo 'fail() { echo "REFUSED: $*" >&2; exit 3; }'
  echo 'note() { echo "note: $*"; }'
  echo 'post_swap_problem() { echo "post-swap problem: $*"; }'
  echo 'wa_config_dir() { printf "%s\n" "$CONFIG_DIR"; }'
  awk '/^# wa-deploy-sentinel-install: begin$/{on=1} on{print} on && /^# wa-deploy-sentinel-parts: end$/{exit}' "$ROOT/scripts/deploy.sh"
} > "$BLOCK"
grep -q 'wa_shipped_part_reread' "$BLOCK" && ok "deploy.sh re-reads the sentinel into the parts list right after it installs it" \
  || bad "deploy.sh has no sentinel-parts step after the sentinel install (markers wa-deploy-sentinel-install / -parts)"
SOUT="$(env SENTINEL_SOURCE="$NEW_SENTINEL" bash "$BLOCK" 2>&1)"; SRC=$?
printf '%s\n' "$SOUT" | sed 's/^/    /'
[ "$SRC" = 0 ] && ok "the sentinel steps ran (rc 0)" || bad "the sentinel steps rc $SRC"
NEW_SENT="$(sha256sum < "$INST/wa-sentinel" | awk '{print $1}')"
[ "$NEW_SENT" != "$OLD_SENT" ] && ok "wa-sentinel was replaced (${OLD_SENT:0:12} -> ${NEW_SENT:0:12})" || bad "wa-sentinel was not replaced"

echo "--- 4. the parts list and the record tell both truths ---"
M_COMMIT="$(sed -n 's/^commit //p' "$INST/shipped.txt" 2>/dev/null | head -1)"
M_PROG="$(sed -n 's/^programs_commit //p' "$INST/shipped.txt" 2>/dev/null | head -1)"
M_SENT="$(awk '$2 == "install" && $3 == "wa-sentinel" {print $1}' "$INST/shipped.txt" 2>/dev/null | head -1)"
R_COMMIT="$(sed -n 's/^commit=//p' "$INST/installed.txt" | head -1)"
R_BIN="$(sed -n 's/^binary_commit=//p' "$INST/installed.txt" | head -1)"
[ "$M_COMMIT" = "$B" ] && ok "the parts list names the tree's commit B (${B:0:12})" || bad "the parts list names '${M_COMMIT:-nothing}', the parts are B ${B:0:12}"
[ "$M_PROG" = "$A" ] && ok "and programs_commit A (${A:0:12}), the release binary's" || bad "programs_commit is '${M_PROG:-absent}', the binary is A ${A:0:12}"
[ "$R_COMMIT" = "$B" ] && [ "$R_BIN" = "$A" ] && ok "installed.txt says commit=B and binary_commit=A" || bad "installed.txt says commit=${R_COMMIT:-?} binary_commit=${R_BIN:-absent}"
[ "$M_SENT" = "$NEW_SENT" ] && ok "the parts list carries the NEW wa-sentinel digest" || bad "the parts list names wa-sentinel ${M_SENT:0:12}, the install holds ${NEW_SENT:0:12}"
# EXACTLY ONE line for the part (Fable 03/12): an awk that does not drop the old line (an interval regex read literally
# by an older mawk) appends a second one, and the reader then takes the stale first - the failure this fixes, silently.
N_SENT="$(awk '$2 == "install" && $3 == "wa-sentinel"' "$INST/shipped.txt" 2>/dev/null | wc -l | tr -d ' ')"
[ "$N_SENT" = 1 ] && ok "the parts list holds exactly one wa-sentinel line after the re-read" || bad "the parts list holds ${N_SENT} wa-sentinel lines after the re-read"

verify() { # -> the verifier's text output in VOUT, its rc in VRC
  # THE MACHINE'S ANSWER, through the seam service-target.sh gives a fixture: a unit file that runs this install's wa,
  # and the pid that unit owns (the stub node is python, so the port's process image is not an answer here).
  printf '[Service]\nExecStart=%s serve --port %s\n' "$INST/wa" "$PORT" > "$WORK/wa-serve.service"
  # GIT_CEILING_DIRECTORIES=$WORK (16/12): verify-install asks git for "the tree" of the install; a scratch dir nested in
  # another checkout (a worktree under ~/wasm-agent) let git climb out of $WORK and grade THAT repo's HEAD and status.
  VOUT="$(env -u WA_DEPLOY_ROOT -u WASM_AGENT_LUA_ROOT GIT_CEILING_DIRECTORIES="$WORK" WA_INSTALL_DIR="$INST" WA_PORT="$PORT" WA_WAKES_WAIT_SECONDS=3 \
    WA_SERVICE_UNIT_FILE="$WORK/wa-serve.service" WA_SERVICE_PID="$(tr -d '[:space:]' < "$INST/serve.pid" 2>/dev/null)" \
    WASM_AGENT_HOME="$SCRATCH_HOME" WA_HOME_BEFORE_OVERRIDE="$SCRATCH_HOME" PATH="$STUB:$PATH" \
    bash "$INST/scripts/verify-install.sh" 2>&1)"; VRC=$?
}
verify
printf '%s\n' "$VOUT" | grep -E 'FAIL|one commit|verify-install' | sed 's/^/    /'
[ "$VRC" = 0 ] && ok "verify-install rc 0 on the staged-tree update" || bad "verify-install rc $VRC on the staged-tree update"
printf '%s\n' "$VOUT" | grep -q '^  ok   the parts and the record name one commit - tree .*programs .*staged-tree' \
  && ok "the row says both truths: tree B, programs A, a staged-tree node" || bad "the record row does not say both truths"

echo "--- 5. one program's bytes flipped: rc 1, naming it ---"
cp -f "$INST/wa-term" "$WORK/wa-term.kept"
printf '\n# flipped\n' >> "$INST/wa-term"
verify
[ "$VRC" = 1 ] && ok "verify-install rc 1 with wa-term flipped" || bad "verify-install rc $VRC with wa-term flipped"
printf '%s\n' "$VOUT" | grep -q '^  FAIL the install is one commit - .*changed: install wa-term ' \
  && ok "the failing row names wa-term" || bad "no failing row names wa-term: $(printf '%s\n' "$VOUT" | grep FAIL | tr '\n' ' ')"
cp -f "$WORK/wa-term.kept" "$INST/wa-term"

echo "--- 6. a real mismatch is refused ---"
cp -f "$INST/installed.txt" "$WORK/installed.kept"
sed -i "s/^binary_commit=.*/binary_commit=$R/" "$INST/installed.txt"
verify
[ "$VRC" = 1 ] && printf '%s\n' "$VOUT" | grep -q '^  FAIL the parts and the record name one commit - the programs half disagrees' \
  && ok "a record naming another binary commit: rc 1, the programs half named" || bad "a record naming another binary commit was not refused by name (rc $VRC)"
cp -f "$WORK/installed.kept" "$INST/installed.txt"
mv "$INST/lua-core/lua" "$WORK/lua.kept"
verify
[ "$VRC" = 1 ] && printf '%s\n' "$VOUT" | grep -q '^  FAIL the parts and the record name one commit - .*embedded' \
  && ok "the same split on an embedded node that never proved its Lua: rc 1" || bad "an embedded split was not refused (rc $VRC)"
mv "$WORK/lua.kept" "$INST/lua-core/lua"
verify
[ "$VRC" = 0 ] && ok "and restored, it is green again" || bad "restored install is rc $VRC"

if [ "$failed" -eq 0 ]; then echo "two truths after an update: ok ($checks checks)"; exit 0; fi
echo "two truths after an update: FAILED ($checks checks, $failed failed)"
exit 1

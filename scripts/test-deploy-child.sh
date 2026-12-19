#!/usr/bin/env bash
# A RUNNING SUBAGENT CHILD NEVER HOLDS A DEPLOY FOR EVER (24/11).
#
#   bash scripts/test-deploy-child.sh
#
# MEASURED before this (avell, 24/11 02:39Z, the sentinel against a stub node): a deploy request held behind ONE
# running child was told `(no session named)  1 subagent(s) running, 0 queued for an unrecorded time`; `status`
# named nobody, and past its bound the request could neither proceed (nothing proved a pause) nor be failed
# (the holder named no session). A child that never pauses is a bound that never arrives, for as long as the
# child runs - and a swap over a running child loses its work (`recover()` reads any unsettled record from
# another boot as `unknown`, "never replayed"). This is the follow-up brief of deploy-never-starved.
#
# This row drives the REAL THING across processes - one scratch home, one scratch ledger:
#
#   1. a real `wa serve` node runs a turn whose stub model starts a REAL subagent child (the runtime's own
#      thread, its own interpreter, its own session);
#   2. the deploy request arrives while the child is inside its first model call: `/health` NAMES the child's
#      session, and the REAL `wa-sentinel status` prints it as a holder (`subagent explore`), where it used to
#      print `(no session named)`;
#   3. the child pauses at its own step boundary: the node reports `subagents.paused` 1 and NOT running, the
#      pause is recorded under the child's session, and the node goes IDLE by itself - so the installer runs
#      within seconds, without waiting for the bound;
#   4. the pause survives the swap: the record reads `paused` (never `unknown`), with the continuation its own
#      pause wrote - which is what makes the work recoverable instead of lost;
#   5. the deploy ends and the node's OWN tick gives the run back: the same task continues from the same session,
#      settles `completed`, its answer is in its transcript, and the completion the parent is owed reaches it
#      (`child_completions` -> delivered).
#
# Hermetic: its own WASM_AGENT_HOME under $TMPDIR, its own ports and ledger, a stub model on 127.0.0.1, a real
# sentinel binary BUILT FROM THIS TREE, a fake installer that only writes its own log, no rendezvous, no relay,
# no provider, no live fleet - and it signals only PIDs it started.
set -uo pipefail

# THIS ROW NEVER READS ITS CALLER'S STDIN: `wa chat --once` treats a non-terminal stdin as a queue of prompts
# (docs/SCRIPTED-RUNS.md), and a row that inherits it eats the rest of a discrimination gate's row list.
exec </dev/null

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# A hole this row names itself, in the ONE spelling both judges read (`SKIP ` at the start of a line):
# scripts/fast.sh collects `^SKIP `, and scripts/test-discriminates.sh records it as a named non-judgment
# instead of reading exit 0 as "it passed on the old code".
skip() { printf 'SKIP test-deploy-child: %s\n' "$*"; exit 0; }

BIN="${WA_BIN:-}"
if [ -z "$BIN" ]; then
  for candidate in "${CARGO_TARGET_DIR:-$ROOT/rust/target}/release/wa" "${CARGO_TARGET_DIR:-$ROOT/rust/target}/debug/wa" \
                   "$ROOT/rust/target/release/wa" "$ROOT/rust/target/debug/wa" \
                   "$(command -v wa 2>/dev/null || true)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] && { BIN="$candidate"; break; }
  done
fi
[ -z "$BIN" ] || [ -x "$BIN" ] || skip "no wa binary: set WA_BIN, or build rust/wa-host"
[ -n "$BIN" ] || skip "no wa binary: set WA_BIN, or build rust/wa-host"
case "$BIN" in /*|[A-Za-z]:*) ;; *) BIN="$ROOT/$BIN" ;; esac
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

command -v node >/dev/null 2>&1 || skip "no node on this host: the stub model is a node script"
command -v curl >/dev/null 2>&1 || skip "no curl: the node is asked over HTTP"

# THE SENTINEL OF THIS TREE, PROVABLY - built from $ROOT's own sources by a cargo invoked with its own manifest,
# copied out of the shared target directory before it is used (a concurrent build of the same package could swap
# the file between a check and a run). The same rule scripts/test-deploy-bound.sh learned the hard way.
CARGO="${WA_CARGO:-$(command -v cargo 2>/dev/null || true)}"
[ -z "$CARGO" ] && [ -x "$HOME/.cargo/bin/cargo" ] && CARGO="$HOME/.cargo/bin/cargo"
[ -z "$CARGO" ] && skip "no cargo on this host, so this tree's wa-sentinel cannot be built"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-deploy-child-XXXXXX")"
SERVER_PID=""
MODEL_PID=""
cleanup() {
  local status=$?
  for pid in "$SERVER_PID" "$MODEL_PID"; do [ -n "$pid" ] && kill "$pid" 2>/dev/null; done
  for pid in "$SERVER_PID" "$MODEL_PID"; do
    [ -n "$pid" ] || continue
    for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill -9 "$pid" 2>/dev/null
  done
  wait 2>/dev/null || true
  [ "$status" != "0" ] && echo "  fixture logs kept at $WORK" >&2
  [ "$status" = "0" ] && rm -rf "$WORK"
  return "$status"
}
trap cleanup EXIT

fails=0
step() { printf '  %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; fails=$((fails + 1)); }
ok()   { printf '    ok: %s\n' "$*"; }
want() { case "$1" in *"$2"*) ok "$3" ;; *) fail "$3: expected '$2' in: $1" ;; esac; }
unwant() { case "$1" in *"$2"*) fail "$3: unexpected '$2' in: $1" ;; *) ok "$3" ;; esac; }
same() { if [ "$1" = "$2" ]; then ok "$3 (still $1)"; else fail "$3: expected $2, got $1"; fi; }

PORT="${WA_TEST_PORT:-$(( 9400 + (RANDOM % 300) ))}"
CLIENT_PORT=$((PORT + 1))
MODEL_PORT=$((PORT + 2))
[ "$PORT" = "8799" ] && PORT=8901

HOME_DIR="$WORK/home"
mkdir -p "$HOME_DIR/.wasm-agent/components" || skip "no scratch home"
export WASM_AGENT_HOME="$(native "$HOME_DIR")"
export WASM_AGENT_LUA_ROOT="$(native "$ROOT")"
export WA_COMPONENTS_DIR="$(native "$HOME_DIR/.wasm-agent/components")"
export WASM_AGENT_RENDEZVOUS="" WASM_AGENT_RELAY="" WASM_AGENT_MANAGED=0
export GATE_ROOT="$WORK"
unset WASM_AGENT_DB WASM_AGENT_IN_TURN OPENAI_API_KEY OPENCODE_GO_API_KEY WASM_AGENT_VAULT_URL
export WASM_AGENT_COMPLETION_WAKE=1
DB="$WORK/serve.db"
SUBAGENT_ROOT="$HOME_DIR/.wasm-agent/subagents"

SENT_DIR="$HOME_DIR/.wasm-agent/sentinel"
BOX="$SENT_DIR/requests"
PAUSED_DIR="$HOME_DIR/.wasm-agent/deploy-paused"
SHA="8082b42e11112222333344445555666677778888"
REQUEST_ID="1795341684727384607-2971842-00000000000000000000"
CHILD_FILE="$WORK/child-task.txt"
printf '%s\n' "the child reads this file: child-fixture-ok" > "$CHILD_FILE"

# ------------------------------------------------------------------------------ the stub model (loopback only)
# Two behaviours, told apart by the marker the parent's own task text carries: the PARENT'S first answer asks for
# a real `subagent start` (profile explore, the marker in the task), its second answers; the CHILD'S first answer
# asks for a real `read` of a file this row wrote, its second answers. Both delays are files, so the row controls
# when each call returns and can therefore write the deploy request while the child is INSIDE a call.
cat > "$WORK/model.mjs" <<'JS'
import { createServer } from 'node:http';
import { readFileSync, writeFileSync, appendFileSync } from 'node:fs';
const [port, parentCalls, childCalls, parentDelayFile, childDelayFile, childFile, childPrompts] = process.argv.slice(2);
let parentSystem = '';
writeFileSync(parentCalls, '');
writeFileSync(childCalls, '');
const delay = (file) => { try { return Number(readFileSync(file, 'utf8').trim()) || 0; } catch { return 0; } };
const usedTools = (body) => (Array.isArray(body.messages) ? body.messages : []).some((m) => m && (m.role === 'tool' || (m.tool_calls && m.tool_calls.length)));
function chunk(delta, finish) {
  return 'data: ' + JSON.stringify({ id: 'stub', object: 'chat.completion.chunk', model: 'stub-model',
    choices: [{ index: 0, delta, finish_reason: finish }],
    usage: { prompt_tokens: 10, completion_tokens: 2, total_tokens: 12 } }) + '\n\n';
}
function toolCall(name, args) {
  return chunk({ role: 'assistant', tool_calls: [{ index: 0, id: 'call-' + name + '-1', type: 'function',
    function: { name, arguments: JSON.stringify(args) } }] }, null) + chunk({}, 'tool_calls') + 'data: [DONE]\n\n';
}
function answer(text) {
  return chunk({ role: 'assistant', content: text }, null) + chunk({}, 'stop') + 'data: [DONE]\n\n';
}
const server = createServer((request, response) => {
  let raw = '';
  request.on('data', (part) => { raw += part; });
  request.on('end', () => {
    let body = {};
    try { body = JSON.parse(raw || '{}'); } catch { body = {}; }
    const messages = Array.isArray(body.messages) ? body.messages : [];
    // WHO IS ASKING: the parent and the child differ in their SYSTEM prompt (the child gets its profile's own
    // instructions and child rules; the parent gets the master prompt), and in nothing else this stub can see. The
    // task marker cannot be used: the parent's own transcript quotes it in the tool call it made.
    const transcript = JSON.stringify(messages);
    const system = String((messages.find((m) => m && m.role === 'system') || {}).content || '');
    if (!parentSystem) parentSystem = system;
    const isChild = system !== parentSystem;
    appendFileSync(isChild ? childCalls : parentCalls, '1\n');
    const wait = isChild ? delay(childDelayFile) : delay(parentDelayFile);
    if (wait) writeFileSync(isChild ? childDelayFile : parentDelayFile, '0');
    const withTools = usedTools(body);
    const send = () => {
      response.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' });
      if (isChild) {
        // What the child was ASKED, one line per call: a resumed run is asked a different question (its own pause's
        // continuation), and that is the only thing that distinguishes "given back" from "never stopped".
        const asked = String(([...messages].reverse().find((m) => m && m.role === 'user') || {}).content || '').replace(/\s+/g, ' ');
        appendFileSync(childPrompts, asked.slice(0, 200) + '\n');
        response.end(withTools ? answer('child-answer-ok') : toolCall('read', { path: childFile }));
      } else {
        response.end(withTools ? answer('parent-ok')
          : toolCall('subagent', { action: 'start', profile: 'explore',
              prompt: 'CHILD-TASK-MARKER read the file and report one line' }));
      }
    };
    if (wait) setTimeout(send, wait); else send();
  });
});
server.listen(Number(port), '127.0.0.1');
JS
printf '0' > "$WORK/parent.delay"
printf '0' > "$WORK/child.delay"
printf '' > "$WORK/child.prompts"
node "$WORK/model.mjs" "$MODEL_PORT" "$WORK/parent.calls" "$WORK/child.calls" \
  "$WORK/parent.delay" "$WORK/child.delay" "$CHILD_FILE" "$WORK/child.prompts" > "$WORK/model.log" 2>&1 &
MODEL_PID=$!

export WASM_AGENT_PROVIDER=opencode-go
export WASM_AGENT_LLM_BASE_URL="http://127.0.0.1:$MODEL_PORT/v1"
export WASM_AGENT_LLM_API_KEY=stub-key-not-a-secret
export WASM_AGENT_LLM_MODEL=deepseek-v4.1-flash
unset WASM_AGENT_LLM_SUMMARY_MODEL
# THE NODE'S OWN STORES, read by a fresh process against the same home and ledger
# (scripts/lib/deploy-child-e2e.lua). WA_SCRIPT is how every row in this tree runs a Lua fixture.
ledger() { DC_MODE="$1" WA_SCRIPT="scripts/lib/deploy-child-e2e.lua" "$BIN" --db "$DB" 2>&1 | grep -v 'served natively'; }
ledger_has() { DC_MODE=has DC_SESSION="$1" DC_NEEDLE="$2" WA_SCRIPT="scripts/lib/deploy-child-e2e.lua" "$BIN" --db "$DB" 2>&1 | grep -v 'served natively'; }
parent_calls() { local n; n=$(wc -l < "$WORK/parent.calls" 2>/dev/null | tr -d ' '); echo "${n:-0}"; }
child_calls()  { local n; n=$(wc -l < "$WORK/child.calls" 2>/dev/null | tr -d ' '); echo "${n:-0}"; }

# ------------------------------------------------------------------------------- the node
step "the node boots on 127.0.0.1:$PORT (this tree's wa: $BIN)"
"$BIN" --db "$DB" serve --port "$PORT" --client-port "$CLIENT_PORT" --ui "$ROOT/ui" > "$WORK/serve.log" 2>&1 &
SERVER_PID=$!
code=""
for _ in $(seq 1 120); do
  code="$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:$PORT/health" 2>/dev/null)"
  [ "$code" = "200" ] && break
  sleep 0.25
done
if [ "${code:-}" != "200" ]; then
  fail "the node did not come up on $PORT"
  tail -15 "$WORK/serve.log" | sed 's/^/      /'
  echo "deploy child: $fails failure(s)" >&2
  exit 1
fi
ok "/health answered 200"

pick() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let v=null;try{v=JSON.parse(s)}catch{};for(const k of String(process.argv[1]||"").split(".")){v=v==null?null:(typeof v==="object"?v[k]:null)};console.log(v==null?"":(typeof v==="object"?JSON.stringify(v):String(v)))})' "$2" < "$1"; }
num() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
health() { curl -s -m 2 "http://127.0.0.1:$PORT/health" > "$WORK/health.json" 2>/dev/null; }
# The child's own session, as the node's runtime publishes it (one entry per live task).
children_now() { pick "$WORK/health.json" subagents_detail.tasks; }

# ------------------------------------------------------------------------------- the sentinel of this tree
step "build this tree's wa-sentinel"
TARGET="${CARGO_TARGET_DIR:-$ROOT/rust/target}"
if ! CARGO_TARGET_DIR="$TARGET" "$CARGO" build --offline --manifest-path "$ROOT/rust/wa-sentinel/Cargo.toml" > "$WORK/sentinel-build.log" 2>&1; then
  tail -5 "$WORK/sentinel-build.log" >&2
  skip "this tree's wa-sentinel did not build (full log ${WORK}/sentinel-build.log)"
fi
cp -f "$TARGET/debug/wa-sentinel" "$WORK/wa-sentinel" 2>/dev/null || skip "cannot copy the sentinel into $WORK"
chmod +x "$WORK/wa-sentinel" 2>/dev/null
SENTINEL="$WORK/wa-sentinel"
ok "sentinel $SENTINEL ($(sha256sum "$SENTINEL" | cut -c1-16))"

INSTALLER_LOG="$WORK/installer.log"
cat > "$WORK/installer.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "installed \$*" >> "$INSTALLER_LOG"
SH
chmod +x "$WORK/installer.sh"
export WA_SENTINEL_DEPLOY="$WORK/installer.sh"
export WA_SENTINEL_SCRIPTS="$WORK"
export WA_SENTINEL_SUPERVISOR=none
export WASM_AGENT_PORT="$PORT"
write_request() {
  mkdir -p "$BOX"
  printf '{"verb":"deploy","target_commit":"%s","queued_at":%s,"reason":"the child test"}\n' \
    "$SHA" "$(date +%s)" > "$BOX/$REQUEST_ID.json"
}
clear_request() { rm -f "$BOX"/*.json "$SENT_DIR/claimed"/*.json 2>/dev/null; }
# THE INSTALL MAY RUN DETACHED (03/12): `sentinel once` answers "deploy started detached" and the installer
# writes its log from that child a moment later, so this waits for the FACT (bounded) instead of for the
# instant. Measured with the same row, same box: main bffc94ffb and change/core-loads-a bc573f480 BOTH answer
# "deploy started detached", and the old zero-wait check failed both - it judged the scheduler, not the
# product. The bound is 20 s: an installer that has not written by then has not run.
ran() {
  local waited=0
  while [ ! -s "$INSTALLER_LOG" ] && [ "$waited" -lt 200 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -s "$INSTALLER_LOG" ]
}

# ------------------------------------------------------------------------------- 1. a child, in flight
step "1. a parent turn starts a REAL child; the request arrives while the child is inside its first call"
printf '1500' > "$WORK/child.delay"
before_parent="$(parent_calls)"
turn_started=$(( $(date +%s) ))
curl -sN -m 120 -X POST --data '{"text":"start a child that reads a file","operator":true}' \
  "http://127.0.0.1:$PORT/chat" > "$WORK/parent-stream.txt" 2>&1 &
PARENT_PID=$!
# The request goes in as soon as the child's own first completion has been ASKED FOR: before that the child does
# not exist, after it the child has already decided its next step. "The stub was asked on the child's behalf" is
# the exact evidence, so it is waited for instead of guessed with a sleep.
for _ in $(seq 1 200); do [ "$(child_calls)" -gt 0 ] && break; sleep 0.05; done
if [ "$(child_calls)" -gt 0 ]; then ok "the child reached its first model call"; else
  fail "the fixture never started a child: parent calls $(parent_calls), serve.log: $(tail -3 "$WORK/serve.log" | tr '\n' ' ')"
fi
write_request
ok "the deploy request was written while the child was in flight"

# ------------------------------------------------------------------------------- 2. the child is NAMED
step "2. while the child runs, /health and wa-sentinel status NAME its session"
named=""
for _ in $(seq 1 60); do
  health
  kid="$(pick "$WORK/health.json" subagents_detail.tasks.0.session_id)"
  [ -n "$kid" ] && { named="$kid"; break; }
  sleep 0.05
done
if [ -n "$named" ]; then ok "/health names the running child's session (${named:0:8})"; else
  fail "/health named no running child: $(cut -c1-400 "$WORK/health.json" 2>/dev/null)"
fi
same "$(num "$(pick "$WORK/health.json" subagents.running)")" "1" "the node reports one child running"
status="$("$SENTINEL" status 2>&1)"
want "$status" "session ${named:0:8}  subagent explore" "status names the child's session and its profile"
unwant "$status" "(no session named)  1 subagent" "and no longer reports it as an anonymous subagent count"

# ------------------------------------------------------------------------------- 3. the child pauses, the node idles
step "3. the child pauses at its own step boundary: the node goes IDLE and the install starts by itself"
paused=0
for _ in $(seq 1 200); do
  health
  if [ "$(num "$(pick "$WORK/health.json" subagents.paused)")" -ge 1 ]; then paused=1; break; fi
  sleep 0.1
done
if [ "$paused" = "1" ]; then ok "the runtime reports the child as PAUSED ($(( $(date +%s) - turn_started ))s after the turn began)"; else
  fail "the child never paused: $(cut -c1-400 "$WORK/health.json" 2>/dev/null)"
fi
# THE NODE IS IDLE *BECAUSE* THE CHILD LET GO - asked after the pause, so an idle node that merely means "the child
# finished" cannot pass for it (measured on the base: the child finished, the node idled, and this claim would have
# been true for the wrong reason).
health
same "$(num "$(pick "$WORK/health.json" subagents.running)")" "0" "and not as running: it has let go of the node"
same "$(pick "$WORK/health.json" node_state.state)" "idle" "with the child paused the node is IDLE, so the install needs no bound"
if [ -s "$PAUSED_DIR/$named.json" ]; then ok "the pause is recorded under the child's session"; else
  fail "no pause record for the child at $PAUSED_DIR/$named.json"
fi
# THE INSTALL STARTS WITHIN THE BOUND - and without needing it: with nothing busy there is no hold to bound.
rm -f "$INSTALLER_LOG"
WA_DEPLOY_HOLD_BOUND=180 "$SENTINEL" once > "$WORK/once.log" 2>&1
if ran; then ok "the installer ran with the child paused"; else
  fail "the installer did not run: $(tail -3 "$WORK/once.log" | tr '\n' ' ')"
fi
# The child never answered: it stopped at a step boundary, and the node was told so.
child_task=""
for record in "$SUBAGENT_ROOT"/*/record.json; do
  [ -s "$record" ] || continue
  if grep -q "$named" "$record" 2>/dev/null; then child_task="$record"; fi
done
if [ -n "$child_task" ]; then ok "the child's durable record is $child_task"; else
  fail "no subagent record names the child session $named"
fi
want "$(node -e 'const r=require(process.argv[1]);console.log(String(r.state)+" settled="+String(r.settled))' "$child_task" 2>/dev/null)" \
  "paused settled=false" "the swap can see it paused and still owed a completion"
want "$(node -e 'const r=require(process.argv[1]);console.log(String((r.resume||{}).prompt||""))' "$child_task" 2>/dev/null)" \
  "[deploy pending] This child run paused" "and carries the continuation its own pause wrote"
# The parent's own turn is over (its second round answered), so nothing else holds the node.
wait "$PARENT_PID" 2>/dev/null
want "$(cat "$WORK/parent-stream.txt" 2>/dev/null)" "parent-ok" "the parent's turn reached its own answer"

# ------------------------------------------------------------------------------- 4. the swap happens
step "4. the deploy ends; the node's OWN tick gives the child back, and its answer still arrives"
clear_request
printf '0' > "$WORK/child.delay"
settled=""
for _ in $(seq 1 300); do
  for record in "$SUBAGENT_ROOT"/*/record.json; do
    [ -s "$record" ] || continue
    grep -q "$named" "$record" 2>/dev/null || continue
    if [ "$(node -e 'const r=require(process.argv[1]);console.log(String(r.state)+" settled="+String(r.settled))' "$record" 2>/dev/null)" = "completed settled=true" ]; then
      settled="$record"; break
    fi
  done
  [ -n "$settled" ] && break
  sleep 0.1
done
if [ -n "$settled" ]; then ok "the SAME run continued after the pause and settled completed"; else
  fail "the child never settled completed after the deploy ended: $(health; cat "$WORK/health.json" | cut -c1-400)"
fi
out="$(ledger_has "$named" 'child-answer-ok')"
want "$out" "found=1" "the child's own transcript holds its answer"
# AND IT WAS THE SAME RUN, CONTINUED: the stub saw a later child call carrying the continuation the pause wrote. A
# tree without the pause never asks a child that question, and the child's own finish would otherwise pass here.
want "$(cat "$WORK/child.prompts" 2>/dev/null | tr '\n' ' ')" \
  "This child run paused at its step boundary" "the resumed run was asked to continue, not to start the task again"
# THE COMPLETION THE PARENT IS OWED: the outbox row for this child reaches `delivered`, which is the one place the
# node records that the parent was woken with the settlement.
delivered=""
for _ in $(seq 1 120); do
  rows="$(ledger delivery)"
  case "$rows" in *"state=delivered"*) delivered="$rows"; break ;; esac
  sleep 0.2
done
if [ -n "$delivered" ]; then ok "the parent was told its child settled (child_completions: delivered)"; else
  fail "the completion never reached the parent: $(ledger delivery | tr '\n' ' ')"
fi
children="$(ledger children)"
want "$children" "child=$named" "the child session the node wrote is the one this row followed"

if [ "$fails" -ne 0 ]; then
  echo "deploy child: $fails failure(s)" >&2
  exit 1
fi
echo "deploy child ok"

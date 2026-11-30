#!/usr/bin/env bash
# memory.setup() on a real store, real wa processes (wa-always-opens item 2, 30/11). A start whose fingerprint the
# store already carries takes NO write lock; two builds sharing the store do not flip-flop; two starts on a new
# build migrate once; the span-kind rename of 200k rows never holds the write lock past the stated bound; a failed
# migration records nothing; a store newer than the binary is refused by name. Measured before: every start of
# every wa process ran the whole migration under the write lock (52.4 s + 11.8 s cold on avell's 2.8 GB store).
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BIN=${WA_BIN:-}
[ -x "$BIN" ] || { echo "SKIP memory-setup-once: no wa binary (WA_BIN)"; exit 0; }
command -v python3 >/dev/null || { echo "SKIP memory-setup-once: no python3"; exit 0; }
T=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$T/err" 2>/dev/null | tail -5; exit 1; fi; }
DB="$T/home/.wasm-agent/memory.db"; mkdir -p "$T/home/.wasm-agent"
printf '%s\n' 'local memory = dofile("lua/core/memory.lua"); memory.setup(); print("started")' > "$T/start.lua"
start() { # env... -> one wa process start; stderr in $T/err
  env -i PATH="$PATH" HOME="$T/home" WASM_AGENT_HOME="$T/home/.wasm-agent" WASM_AGENT_LUA_ROOT="$ROOT" WASM_AGENT_MANAGED=0 \
    WASM_AGENT_RENDEZVOUS= WASM_AGENT_RELAY= WA_SKIP_UPDATE_CHECK=1 WA_SETUP_TRACE=1 WA_SCRIPT="$T/start.lua" "$@" \
    "$BIN" --db "$DB" > "${OUTF:-$T/out}" 2> "${ERRF:-$T/err}"; }
sql() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1],isolation_level=None); r=c.execute(sys.argv[2]).fetchall(); print(r[0][0] if r and r[0] else "")' "$DB" "$1"; }
hold() { python3 -c 'import sqlite3,sys,time
c=sqlite3.connect(sys.argv[1],isolation_level=None); c.execute("BEGIN IMMEDIATE"); open(sys.argv[3],"w").close(); time.sleep(float(sys.argv[2])); c.execute("ROLLBACK")' "$DB" "$1" "$T/held"; }

start WA_SETUP_FINGERPRINT=A; ok '[ $? = 0 ] && grep -q "setup: applying A" "$T/err"' 'a new store is set up'
# A store from before the fix: 200k spans with the old kinds, no rename marker.
python3 - "$DB" <<'EOF'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1], isolation_level=None)
cols = [r[1] for r in c.execute("pragma table_info(harness_events)")]
c.execute("BEGIN")
kinds = ['turn', 'turn_span', 'llm', 'step']
for i in range(200000):
    row = {k: None for k in cols}; row.update(id=f'e{i}', session_id='s', kind=kinds[i % 4], phase='x', at=1.0, payload='[]')
    if 'run_id' in row: row['run_id'] = ''
    if 'span_id' in row: row['span_id'] = ''
    row.pop('seq', None)
    c.execute(f"INSERT INTO harness_events({','.join(row)}) VALUES({','.join('?'*len(row))})", list(row.values()))
c.execute("DELETE FROM meta WHERE key='harness_kinds_renamed' OR key LIKE 'setup_applied:%'")
c.execute("COMMIT")
EOF
ok '[ "$(sql "select count(*) from harness_events where kind in (\"turn\",\"turn_span\",\"llm\")")" = 150000 ]' 'the store carries 150k spans with the old kinds'

# THE BOUND: the one migration after an upgrade never holds the write lock longer than 1000 ms (200k rows).
bash "$ROOT/scripts/store-lock-watch.sh" --db "$DB" --out "$T/locks" --min-ms 1 --every-ms 10 --for 120 & w=$!
sleep 0.3; start WA_SETUP_FINGERPRINT=B; rc=$?; sleep 0.2; kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
longest=$(awk -F'\t' 'BEGIN{m=0} $2>m{m=$2} END{print m}' "$T/locks" 2>/dev/null || echo 0)
echo "  longest write hold during the upgrade migration: ${longest} ms"
ok '[ "$rc" = 0 ] && [ "$(sql "select count(*) from harness_events where kind in (\"turn\",\"turn_span\",\"llm\")")" = 0 ]' 'the upgrade renames every old span kind'
ok '[ -s "$T/locks" ]' 'the watch saw the migration take the write lock (it measured something)'
ok '[ "${longest:-0}" -lt 1000 ]' "and never holds the write lock 1000 ms or more (longest ${longest} ms, chunks of 2000 rows)"
ok '[ -n "$(sql "select value from meta where key=\"harness_kinds_renamed\"")" ]' 'the rename is recorded as done'

# NO WRITE LOCK ON A KNOWN STORE: another process holds BEGIN IMMEDIATE for 5 s; a start still returns at once.
rm -f "$T/held"; hold 5 & h=$!; while [ ! -f "$T/held" ]; do sleep 0.05; done
s=$(date +%s%3N); start WA_SETUP_FINGERPRINT=B; rc=$?; e=$(( $(date +%s%3N) - s )); wait "$h"
ok '[ "$rc" = 0 ] && [ "$e" -lt 3000 ] && grep -q "setup: already applied" "$T/err"' "a start on a store that carries its fingerprint takes no write lock (${e} ms while another process held it)"

# TWO BUILDS, ONE STORE: A (applied once again: the seed above removed every record), then B, A, B - each already
# applied; a single value would have flipped and re-migrated on every one of them.
start WA_SETUP_FINGERPRINT=A; ok 'grep -q "setup: applying A" "$T/err"' 'build A applies once on the store B migrated'
flips=0; for f in B A B A; do start WA_SETUP_FINGERPRINT=$f; grep -q "setup: already applied" "$T/err" || flips=$((flips + 1)); done
ok '[ "$flips" = 0 ]' 'then two builds alternating on one store never re-migrate'
ok '[ "$(sql "select count(*) from meta where key like \"setup_applied:%\"")" = 2 ]' 'one row per applied fingerprint'

# TWO STARTS ON A NEW BUILD: both run, one applies, the other sees it under the lock.
( OUTF="$T/out1" ERRF="$T/err1" start WA_SETUP_FINGERPRINT=C ) & ( OUTF="$T/out2" ERRF="$T/err2" start WA_SETUP_FINGERPRINT=C ) & wait
ok '[ "$(cat "$T/err1" "$T/err2" | grep -c "setup: applying C")" = 1 ] && [ -n "$(sql "select value from meta where key=\"setup_applied:C\"")" ]' 'two concurrent starts on a new build: exactly one applies it'

# A FAILED MIGRATION RECORDS NOTHING; the next start applies it.
start WA_SETUP_FINGERPRINT=D WA_SETUP_FAIL_AFTER_SCHEMA=1; rc=$?
ok '[ "$rc" != 0 ] && [ -z "$(sql "select value from meta where key=\"setup_applied:D\"")" ]' 'a migration that fails records nothing'
start WA_SETUP_FINGERPRINT=D; ok '[ $? = 0 ] && grep -q "setup: applying D" "$T/err"' 'and the next start applies it'

# A STORE NEWER THAN THE BINARY is refused by name and left as it was.
sql "pragma user_version=99" >/dev/null
start WA_SETUP_FINGERPRINT=E; rc=$?
ok '[ "$rc" != 0 ] && grep -q "database_newer_than_binary" "$T/err" "$T/out" && [ "$(sql "pragma user_version")" = 99 ] && [ -z "$(sql "select value from meta where key=\"setup_applied:E\"")" ]' 'a store newer than the binary is refused by name and left alone'
echo "memory setup once: $n checks passed"

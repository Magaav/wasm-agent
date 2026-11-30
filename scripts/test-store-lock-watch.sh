#!/usr/bin/env bash
# scripts/store-lock-watch.sh on a scratch store: a process holding BEGIN IMMEDIATE for 3 s is named (pid, command,
# held ms); a 0.2 s hold is not; the watcher never opens the database. Seconds, python3's sqlite3 only.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; cat "$T/rows" 2>/dev/null; exit 1; fi; }
command -v python3 >/dev/null || { echo "SKIP store-lock-watch: no python3"; exit 0; }
hold() { python3 -c 'import sqlite3,sys,time
c=sqlite3.connect(sys.argv[1],isolation_level=None); c.execute("pragma journal_mode=wal"); c.execute("create table if not exists t(x)")
c.execute("BEGIN IMMEDIATE"); time.sleep(float(sys.argv[2])); c.execute("ROLLBACK")' "$T/memory.db" "$1"; }
hold 0 # creates the store and its -shm
bash "$ROOT/scripts/store-lock-watch.sh" --db "$T/memory.db" --out "$T/rows" --min-ms 1000 --every-ms 100 --for 8 & w=$!
sleep 0.5; hold 0.2; hold 3 & h=$!; wait "$h"; sleep 0.5; kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
ok '[ "$(grep -c . "$T/rows")" -ge 1 ]' 'a 3 s hold is recorded'
ok 'awk -F"\t" "\$4==\"held\" && \$2 >= 2500 && \$2 <= 4000 && \$5 ~ /python3/" "$T/rows" | grep -q .' 'with the holder command and how long it held'
ok '[ "$(awk -F"\t" "\$4==\"held\"" "$T/rows" | wc -l)" = 1 ]' 'a 0.2 s hold is not'
ok '! grep -qE "sqlite3|python" <<< "$(grep -E "^\s*(sqlite3|python)" "$ROOT/scripts/store-lock-watch.sh")"' 'the watcher never opens the database (reads /proc/locks only)'
echo "store lock watch: $n checks passed"

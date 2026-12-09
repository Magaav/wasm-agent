#!/usr/bin/env bash
# scripts/lib/whole-node-rows.sh - a whole-node row is left out only for a Lua-only change its node did not load.
#
# WHAT THIS CAN FAIL ON: a row dropped for a change it loads (a Lua test row file its node loaded included); a row
# dropped for a compiled, script or driver change; a Lua+test-row change that cannot drop anything;
# a row dropped with no list, or with a list measured on a tree that is not an ancestor of the base;
# a row that is not a whole-node row touched at all; a dropped row that is not named.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$ROOT/scripts/lib/whole-node-rows.sh"
W="$(mktemp -d "${TMPDIR:-/tmp}/wa-wn.XXXXXX")"; trap 'rm -rf "$W"' EXIT
checks=0 failed=0
ok() { checks=$((checks + 1)); [ "$1" = 0 ] || { failed=$((failed + 1)); printf 'FAIL %s\n' "$2"; }; }
has() { printf '%s\n' "$1" | grep -qxF -- "$2"; }

# A repository with two commits: the list is measured on the first, the base is the second.
R="$W/repo"; mkdir -p "$R" && cd "$R" && git init -q && git config user.email t@t && git config user.name t
git commit -q --allow-empty -m one; T1=$(git rev-parse HEAD)
git commit -q --allow-empty -m two; BASE=$(git rev-parse HEAD)
BR=$(git symbolic-ref --short HEAD)
git checkout -q --orphan other && git commit -q --allow-empty -m elsewhere; OTHER=$(git rev-parse HEAD); git checkout -q "$BR"
export WA_WHOLE_NODE_ROWS="$W/whole.txt" WA_LOADED_DIR="$W/loaded"
printf '# whole-node rows\nundo-pty\nrun-live-pty\n' > "$WA_WHOLE_NODE_ROWS"
mkdir -p "$WA_LOADED_DIR"
printf '# tree %s\nlua/core/chat.lua\nlua/core/undo.lua\n' "$T1" > "$WA_LOADED_DIR/undo-pty.txt"
printf '# tree %s\nlua/core/chat.lua\n' "$OTHER" > "$WA_LOADED_DIR/run-live-pty.txt"
printf 'undo-pty\nrun-live-pty\nscripts/test-factory-door.lua\n' > "$W/rows"
run() { wa_whole_node_filter "$W/rows" "$BASE" "$@" 2>"$W/err"; }

out=$(run lua/core/factory_door.lua)
ok $(has "$out" undo-pty && echo 1 || echo 0) "a Lua change its node did not load drops the row: $out"
ok $(grep -q 'undo-pty left out' "$W/err" && echo 0 || echo 1) "and the dropped row is named"
ok $(has "$out" run-live-pty && echo 0 || echo 1) "a row whose list was measured on a tree that is not an ancestor is kept"
ok $(has "$out" scripts/test-factory-door.lua && echo 0 || echo 1) "a row that is not a whole-node row is never touched"
out=$(run lua/core/undo.lua)
ok $(has "$out" undo-pty && echo 0 || echo 1) "a Lua change its node loads keeps the row"
out=$(run lua/core/factory_door.lua rust/wa-host/src/main.rs)
ok $(has "$out" undo-pty && echo 0 || echo 1) "a compiled path in the change keeps every whole-node row"
out=$(run lua/core/factory_door.lua scripts/test-undo-pty.mjs)
ok $(has "$out" undo-pty && echo 0 || echo 1) "a script (the row's own file included) keeps the row"
out=$(run lua/core/factory_door.lua scripts/test-factory-door.lua)
ok $(has "$out" undo-pty && echo 1 || echo 0) "a Lua change with its Lua test row still drops a row whose node loaded neither: $out"
printf 'scripts/test-undo-row.lua\n' >> "$WA_LOADED_DIR/undo-pty.txt"
out=$(run lua/core/factory_door.lua scripts/test-undo-row.lua)
ok $(has "$out" undo-pty && echo 0 || echo 1) "a Lua test row the node loaded keeps the row"
out=$(run lua/core/factory_door.lua scripts/lib/fast-rows.sh)
ok $(has "$out" undo-pty && echo 0 || echo 1) "a script that is not a Lua test row keeps the row"
rm -f "$WA_LOADED_DIR/undo-pty.txt"
out=$(run lua/core/factory_door.lua)
ok $(has "$out" undo-pty && echo 0 || echo 1) "no list: the row is kept"
out=$(wa_whole_node_filter "$W/rows" "$BASE" 2>/dev/null)
ok $(has "$out" undo-pty && echo 0 || echo 1) "no changed path: nothing is dropped"

if [ "$failed" -gt 0 ]; then printf 'whole-node rows: %s of %s checks FAILED\n' "$failed" "$checks"; exit 1; fi
printf 'whole-node rows ok (%s checks)\n' "$checks"

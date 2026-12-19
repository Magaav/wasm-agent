#!/usr/bin/env bash
# factory-boring item 24 (13/12): deploy never deletes a tree another process holds (scripts/lib/held-dir.sh).
# Scratch directory only; a `sleep` holds a file in it, then lets go.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ -d /proc/self/fd ] || { echo "SKIP test-held-dir: no /proc on this platform"; exit 77; }
. "$ROOT/scripts/lib/held-dir.sh"
W="$(mktemp -d "${TMPDIR:-/tmp}/wa-held-dir-XXXXXX")"
trap 'kill "${holder:-0}" 2>/dev/null; rm -rf "$W"' EXIT
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then echo "  ok   $2"; else failed=$((failed + 1)); echo "  FAIL $2 ${3:-}"; fi; }
mkdir -p "$W/build/release" "$W/elsewhere"; echo x > "$W/build/release/.cargo-lock"
ok "$(wa_dir_held "$W/build" >/dev/null && echo 0 || echo 1)" "a tree nobody holds is free"
( cd "$W/elsewhere" && exec 3<"$W/build/release/.cargo-lock" && exec sleep 30 ) &
holder=$!
for _ in $(seq 1 50); do wa_dir_held "$W/build" >/dev/null && break; sleep 0.1; done
said="$(wa_dir_held "$W/build")"
ok "$([ -n "$said" ] && echo 1 || echo 0)" "a tree with a file held open is held" "$said"
ok "$(case "$said" in "$holder "*"$W/build/release/.cargo-lock") echo 1 ;; *) echo 0 ;; esac)" "and the answer names the pid and the path" "$said"
ok "$(wa_dir_held "$W/buil" >/dev/null && echo 0 || echo 1)" "a prefix of the name is not the tree"
ok "$(grep -q 'wa_dir_held "\$TARGET_TREE"' "$ROOT/scripts/deploy.sh" && echo 1 || echo 0)" "deploy.sh asks before it removes the pin tree"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
ok "$(wa_dir_held "$W/build" >/dev/null && echo 0 || echo 1)" "released, it is free again"
echo "test-held-dir: $checks checks, $failed failed"
[ "$failed" = 0 ]

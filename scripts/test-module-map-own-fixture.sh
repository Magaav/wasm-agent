#!/usr/bin/env bash
# scripts/test-module-map-own.mjs (Law 13, 15/12): a proof is charged only for the paths ITS branch adds with no module;
# paths main already had are reported, never charged (door-proof-6a9f389fb9d8 went red 37 min in for main's files).
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
fx=$(mktemp -d "${TMPDIR:-/tmp}/wa-map-own.XXXXXX"); trap 'rm -rf "$fx"' EXIT
mkdir -p "$fx/scripts" "$fx/factory"; cp "$here/scripts/check-module-map.mjs" "$here/scripts/test-module-map-own.mjs" "$fx/scripts/"
cd "$fx" && git init -q && git config user.email t@t && git config user.name t
printf '%s' '{"version":1,"modules":[{"id":"all-scripts","kind":"shell","paths":["scripts/*.mjs"],"checks":[]},{"id":"map","kind":"docs","paths":["factory/module-map.json"],"checks":[]},{"id":"old","kind":"docs","paths":["old.txt"],"checks":[]}]}' > factory/module-map.json
echo o > old.txt; echo m > main-unmapped.txt; git add -A; git commit -qm base; git branch -q origin/main
fail=0
echo b > branch-unmapped.txt; git add -A; git commit -qm branch
out=$(node scripts/test-module-map-own.mjs); rc=$?
[ $rc = 1 ] && printf '%s' "$out" | grep -q 'adds 1 path(s) no module owns.*branch-unmapped.txt' && echo "ok - a path the branch adds with no module fails it" || { echo "FAIL a branch's own unmapped path must fail it: $out"; fail=1; }
printf '%s' "$out" | grep -q 'main-unmapped' && { echo "FAIL main's path was charged to the branch: $out"; fail=1; } || echo "ok - main's unmapped path is not charged to the branch"
git rm -q branch-unmapped.txt; git commit -qm drop
out=$(node scripts/test-module-map-own.mjs); rc=$?
[ $rc = 0 ] && printf '%s' "$out" | grep -q '^ADVISORY module-map: 1 path(s) main already has.*main-unmapped.txt' && echo "ok - main's own unmapped path is reported, advisory" || { echo "FAIL main's own path must be advisory: rc=$rc $out"; fail=1; }
[ $fail = 0 ] && echo "module-map-own ok (3 checks)"; exit $fail

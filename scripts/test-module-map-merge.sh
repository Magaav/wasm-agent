#!/usr/bin/env bash
# The module-map merge driver, on real git merges (15/12): two branches that each add a module merge clean; both
# changing one module's paths unite them; a deletion on one side holds; both changing the same note conflicts.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
fx=$(mktemp -d "${TMPDIR:-/tmp}/wa-mm-merge.XXXXXX"); trap 'rm -rf "$fx"' EXIT
cd "$fx" && git init -q -b main . && git config user.email t@t && git config user.name t
mkdir factory && echo 'factory/module-map.json merge=wa-module-map' > .gitattributes
drv=(-c "merge.wa-module-map.driver=node $here/scripts/lib/module-map-merge.mjs %O %A %B")
map() { node -e 'const m=JSON.parse(process.argv[1]); console.log(JSON.stringify({version:1,modules:m},null,2))' "$1" > factory/module-map.json; }
map '[{"id":"a","paths":["a"],"checks":["x"]},{"id":"b","paths":["b"],"checks":[]},{"id":"c","paths":["c"],"checks":[],"note":"n"}]'
git add -A && git commit -qm base
git checkout -q -b one; map '[{"id":"a","paths":["a","a2"],"checks":["x"]},{"id":"b","paths":["b"],"checks":[]},{"id":"c","paths":["c"],"checks":[],"note":"n1"},{"id":"d","paths":["d"],"checks":[]}]'; git commit -qam one
git checkout -q main; map '[{"id":"a","paths":["a","a3"],"checks":["x"]},{"id":"c","paths":["c"],"checks":[],"note":"n"},{"id":"e","paths":["e"],"checks":[]}]'; git commit -qam main
n=0; fail=0; ok() { n=$((n+1)); if [ "$1" = 0 ]; then echo "ok - $2"; else echo "FAIL $2"; fail=$((fail+1)); fi; }
git "${drv[@]}" merge -q --no-edit one >/dev/null 2>&1; ok $? "two branches that each add and change modules merge clean"
ids=$(node -e 'console.log(JSON.parse(require("fs").readFileSync("factory/module-map.json","utf8")).modules.map(m=>m.id).join(","))')
[ "$ids" = "a,c,e,d" ]; ok $? "modules by id: both additions kept, the one main deleted (b) stays deleted (got $ids)"
pa=$(node -e 'console.log(JSON.parse(require("fs").readFileSync("factory/module-map.json","utf8")).modules[0].paths.join(","))')
[ "$pa" = "a,a3,a2" ]; ok $? "both sides added a path to one module: united (got $pa)"
note=$(node -e 'console.log(JSON.parse(require("fs").readFileSync("factory/module-map.json","utf8")).modules[1].note)')
[ "$note" = n1 ]; ok $? "a field one side changed is taken from it (got $note)"
git reset -q --hard HEAD~1
git checkout -q -b two HEAD~1; map '[{"id":"a","paths":["a"],"checks":["x"]},{"id":"b","paths":["b"],"checks":[]},{"id":"c","paths":["c"],"checks":[],"note":"n2"}]'; git commit -qam two
git checkout -q one; git "${drv[@]}" merge -q --no-edit two >/dev/null 2>&1; [ $? != 0 ]; ok $? "both sides set one module's note differently: a real conflict, as before"
git merge --abort 2>/dev/null
# the door asks git merge-tree --write-tree which tree a landing would push: the driver must hold there too
git checkout -q main; t=$(git "${drv[@]}" merge-tree --write-tree main one 2>/dev/null); ok $? "merge-tree --write-tree (the door's question) merges with the driver: $(printf '%s' "$t" | head -1 | cut -c1-12)"
git merge-tree --write-tree main one >/dev/null 2>&1; [ $? = 1 ]; ok $? "without the driver the same merge conflicts (what refused #612)"
[ "$fail" = 0 ] && echo "module-map-merge ok ($n checks)"; exit $(( fail > 0 ))

#!/usr/bin/env bash
# First check of wa-ledger inside the container: miss, hit, why, and a deliberate break.
set -u
cd "$(dirname "$0")" && gcc -O2 -fPIC -shared -o watrace.so trace/watrace.c -ldl && rustc -O --edition 2021 -o wa-ledger src/main.rs 2>&1 | head -40
ls -la wa-ledger | cut -c1-60 || exit 1
L="$PWD/wa-ledger"; export WA_LEDGER_STORE=/tmp/ledger-t2 WA_LEDGER_TRACER=$PWD/watrace.so; rm -rf $WA_LEDGER_STORE
rm -rf /tmp/tree && mkdir -p /tmp/tree/sub && cd /tmp/tree && echo one > a.txt && echo two > sub/b.txt && echo unused > c.txt
row='cat a.txt >/dev/null; ls sub >/dev/null; test -f maybe.txt && cat maybe.txt; exit 0'
echo "--1 first run: MISS expected";  $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--2 second run: HIT expected";  $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--3 unrelated file changes: HIT expected"; echo x >> c.txt; $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--4 input changes: MISS expected"; echo x >> a.txt; $L why --tree /tmp/tree --name demo; $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--5 an absent file appears: MISS expected"; echo hi > maybe.txt; $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--6 a listed directory gains a file: MISS expected"; touch sub/new; $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--7 go back to an earlier state: HIT expected (older record)"; rm sub/new; $L run --tree /tmp/tree --name demo -- bash -c "$row"; echo "rc=$?"
echo "--8 a red row is never stored"; $L run --tree /tmp/tree --name red -- bash -c 'cat a.txt >/dev/null; exit 3'; echo "rc=$?"; $L run --tree /tmp/tree --name red -- bash -c 'cat a.txt >/dev/null; exit 3'; echo "rc=$?"
echo "--9 same tree content at another path: HIT expected"; cp -r /tmp/tree /tmp/tree2; cd /tmp/tree2; $L run --tree /tmp/tree2 --name demo -- bash -c "$row"; echo "rc=$?"
echo "--10 an explicit input changes: MISS expected"; $L run --tree /tmp/tree2 --name demo --input bin=aaa -- bash -c "$row" | tail -1; $L run --tree /tmp/tree2 --name demo --input bin=aaa -- bash -c "$row" | tail -1; $L run --tree /tmp/tree2 --name demo --input bin=bbb -- bash -c "$row" | tail -1
echo "--11 git is ASKED, not read: a commit that does not change the answer is a HIT"
rm -rf /tmp/gt && mkdir -p /tmp/gt/scripts /tmp/gt/docs && cd /tmp/gt && git init -q . && git config user.email t@t && git config user.name t
echo a > scripts/one.sh; echo d > docs/d.md; git add -A && git commit -q -m first
grow='git ls-files scripts/ | wc -l >/dev/null; git status --porcelain scripts/ >/dev/null; exit 0'
$L run --tree /tmp/gt --name gitrow -- bash -c "$grow" | tail -1
echo more >> docs/d.md; git commit -q -am "docs only"
$L run --tree /tmp/gt --name gitrow -- bash -c "$grow" | tail -1
echo "--12 a commit that changes the answer is a MISS"
echo b > scripts/two.sh; git add -A && git commit -q -m "a new script"
$L run --tree /tmp/gt --name gitrow -- bash -c "$grow" | tail -1
echo "--13 a row that asks for HEAD runs after every commit (it depends on the commit)"
$L run --tree /tmp/gt --name headrow -- bash -c 'git rev-parse HEAD >/dev/null' | tail -1
echo x >> docs/d.md; git commit -q -am "docs again"
$L run --tree /tmp/gt --name headrow -- bash -c 'git rev-parse HEAD >/dev/null' | tail -1
echo "--14 a row whose git WRITES falls back to the files: MISS after any commit"
$L run --tree /tmp/gt --name writerow -- bash -c 'git ls-files >/dev/null; git update-index --refresh >/dev/null' | tail -1
echo y >> docs/d.md; git commit -q -am "docs third"
$L run --tree /tmp/gt --name writerow -- bash -c 'git ls-files >/dev/null; git update-index --refresh >/dev/null' | tail -1
echo "--15 a row that reads .git/HEAD itself (not through git) depends on the file"
$L run --tree /tmp/gt --name rawrow -- bash -c 'cat .git/HEAD >/dev/null; git ls-files >/dev/null' | tail -1
git checkout -q -b other
$L run --tree /tmp/gt --name rawrow -- bash -c 'cat .git/HEAD >/dev/null; git ls-files >/dev/null' | tail -1
echo "--16 the embedded copy is an input only for a row whose wa did not read the tree's Lua"
rm -rf /tmp/et && mkdir -p /tmp/et/lua/core /tmp/et/bin && cd /tmp/et && echo m > lua/core/m.lua
printf '#!/bin/sh\n[ -n "$1" ] && cat "$1" >/dev/null\nexit 0\n' > bin/wa && chmod +x bin/wa
# /bin/sh is the process here, so the stand-in is named wa by a copy of a real program.
cp "$(command -v cat)" bin/wa
$L run --tree /tmp/et --name with-tree-lua --embedded embedded=B1 -- bin/wa lua/core/m.lua | tail -1
$L run --tree /tmp/et --name with-tree-lua --embedded embedded=B2 -- bin/wa lua/core/m.lua | tail -1
$L run --tree /tmp/et --name on-embedded --embedded embedded=B1 -- bin/wa /dev/null | tail -1
$L run --tree /tmp/et --name on-embedded --embedded embedded=B1 -- bin/wa /dev/null | tail -1
$L run --tree /tmp/et --name on-embedded --embedded embedded=B2 -- bin/wa /dev/null | tail -1
echo "--stats"; $L stats

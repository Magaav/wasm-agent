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
echo "--stats"; $L stats

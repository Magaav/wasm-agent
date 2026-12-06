#!/usr/bin/env bash
# THE RECORDER'S JUDGE: run one command under watrace AND under strace, and print every path inside the tree
# that the kernel was asked about and the recorder did not record. A miss is an input the ledger would not
# know, so a row class with a miss must always run until the recorder sees it.
#
#   bash judge-trace.sh <watrace.so> <tree> <command...>
#
# Prints: JUDGE <rc-traced> <rc-strace> recorded=<n> kernel=<n> missed=<n> static=<n>  then each missed path.
# Exit 0 when nothing was missed, 1 otherwise, 2 when strace is not here.
set -uo pipefail
so=$1; tree=$(cd "$2" && pwd -P); shift 2
command -v strace >/dev/null 2>&1 || { echo "JUDGE cannot run: no strace"; exit 2; }
tmp=$(mktemp -d)
WA_TRACE_FILE=$tmp/trace LD_PRELOAD=$so "$@" >/dev/null 2>&1; rc1=$?
strace -f -qq -y -e trace=%file,execve -o "$tmp/strace" "$@" >/dev/null 2>&1; rc2=$?
# What the recorder saw, inside the tree, normalised.
grep -v '^g' "$tmp/trace" 2>/dev/null | cut -f4 | grep -F "$tree/" | python3 -c '
import sys,os
for l in sys.stdin: print(os.path.normpath(l.rstrip("\n")))' | sort -u > "$tmp/recorded"
# What the kernel was asked: every quoted path of a file call, resolved against the dirfd strace printed.
python3 - "$tmp/strace" "$tree" > "$tmp/kernel" <<'EOF'
import os, re, sys
tree = sys.argv[2]
seen = set()
cwd = {}
line_re = re.compile(r'^(\d+)\s+(\w+)\((.*)$')
for raw in open(sys.argv[1], errors='replace'):
    m = line_re.match(raw)
    if not m: continue
    pid, call, rest = m.groups()
    if call in ('chdir',):
        q = re.search(r'"((?:[^"\\]|\\.)*)"', rest)
        if q and ' = 0' in rest: cwd[pid] = q.group(1) if q.group(1).startswith('/') else os.path.join(cwd.get(pid, tree), q.group(1))
        continue
    base = None
    d = re.match(r'(AT_FDCWD|\d+)(?:<([^>]*)>)?, ', rest)
    if d and d.group(2): base = d.group(2)
    q = re.search(r'"((?:[^"\\]|\\.)*)"', rest)
    if not q: continue
    p = q.group(1)
    if not p: continue
    if not p.startswith('/'):
        p = os.path.join(base or cwd.get(pid, os.getcwd()), p)
    p = os.path.normpath(p)
    if p.startswith(tree + '/'): seen.add(p)
for p in sorted(seen): print(p)
EOF
comm -13 "$tmp/recorded" "$tmp/kernel" > "$tmp/missed"
# A statically linked program cannot be preloaded: count the ones this command started.
static=0
for exe in $(grep -o 'execve("[^"]*"' "$tmp/strace" | cut -d'"' -f2 | sort -u); do
  [ -f "$exe" ] || continue
  if file -L "$exe" 2>/dev/null | grep -q 'statically linked'; then static=$((static + 1)); echo "STATIC $exe"; fi
done
echo "JUDGE $rc1 $rc2 recorded=$(wc -l <"$tmp/recorded") kernel=$(wc -l <"$tmp/kernel") missed=$(wc -l <"$tmp/missed") static=$static :: $*" | cut -c1-200
head -12 "$tmp/missed" | sed 's/^/  MISSED /'
missed=$(wc -l <"$tmp/missed"); rm -rf "$tmp"
[ "$missed" = 0 ] && [ "$static" = 0 ]

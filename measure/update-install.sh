#!/usr/bin/env bash
# five-lanes step 2: time a fresh install and an update from the PUBLIC channel in a scratch home, every
# output line stamped, so the table names the slowest steps. Touches nothing outside the scratch home:
# --no-service, --join none, scratch ports. Usage: bash measure/update-install.sh [OUT_DIR]
set -u
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT="${1:-$(mktemp -d)}"; mkdir -p "$OUT"
stamp() { awk -v t0="$1" '{ "date +%s.%N" | getline now; close("date +%s.%N"); printf "%7.2f %s\n", now - t0, $0; fflush() }'; }
run() { # name, then the command
  name=$1; shift; H="$OUT/home-$name"; rm -rf "$H"; mkdir -p "$H"
  t0=$(date +%s.%N)
  ( env -i PATH=/usr/bin:/bin HOME="$H" TMPDIR="$H/tmp" "$@" ) > >(stamp "$t0" > "$OUT/$name.log") 2>&1
  code=$?; t1=$(date +%s.%N); sleep 0.2
  printf '%s\t%.1f\t%s\n' "$name" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$code" >> "$OUT/table.tsv"
}
: > "$OUT/table.tsv"
ARGS="--no-service --join none --port 18799 --client-port 18800"
mkdir -p "$OUT/home-install/tmp"
run install sh -c "mkdir -p \$HOME/tmp && sh '$ROOT/scripts/install.sh' $ARGS --prefix \$HOME/bin"
# The update: the same home, already at the newest release (a no-op update is the common case), via the
# installed wa's own update verb.
H="$OUT/home-install"; t0=$(date +%s.%N)
( env -i PATH=/usr/bin:/bin HOME="$H" TMPDIR="$H/tmp" "$H/bin/wa" update $ARGS --prefix "$H/bin" ) > >(stamp "$t0" > "$OUT/update.log") 2>&1
code=$?; t1=$(date +%s.%N); sleep 0.2
printf 'update\t%.1f\t%s\n' "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$code" >> "$OUT/table.tsv"
# The same path the update verb hands to on a node with no sentinel: the installer's own --update, twice (a
# no-op update is the common case).
for n in 1 2; do
  t0=$(date +%s.%N)
  ( env -i PATH=/usr/bin:/bin HOME="$H" TMPDIR="$H/tmp" sh "$H/bin/scripts/install.sh" --update $ARGS --prefix "$H/bin" ) > >(stamp "$t0" > "$OUT/update-installer-$n.log") 2>&1
  code=$?; t1=$(date +%s.%N); sleep 0.2
  printf 'update-installer-%s\t%s\t%s\n' "$n" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$code" >> "$OUT/table.tsv"
done
run check sh -c "mkdir -p \$HOME/tmp && sh '$ROOT/scripts/install.sh' --check"
echo "== table (name, seconds, exit)"; cat "$OUT/table.tsv"
# THE RECORD wa factory status reads: <epoch> name seconds exit, appended to <git dir>/wa-factory/measure.tsv.
rec="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/wa-factory"
if mkdir -p "$rec" 2>/dev/null; then
  now=$(date -u +%s); awk -v t="$now" -F'\t' 'NF >= 3 { printf "%s\t%s\t%s\t%s\n", t, $1, $2, $3 }' "$OUT/table.tsv" >> "$rec/measure.tsv"
fi
for f in install update update-installer-1 update-installer-2 check; do
  echo "== $f: the three longest gaps between lines"
  awk 'NR>1{print $1-p, prev} {p=$1; prev=$0}' "$OUT/$f.log" | sort -rn | head -3 | cut -c1-200
  echo "-- last lines"; tail -3 "$OUT/$f.log" | cut -c1-200
done

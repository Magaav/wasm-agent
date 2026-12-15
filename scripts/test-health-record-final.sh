#!/usr/bin/env bash
# THE RECORD EQUALS THE LAST LOGGED VERDICT (docs/missions/factory-boring.md item 5). Measured 14/12: health.log said
# 0557bf149 green (its one red row flaky, not counted) at 12:26Z while main-health.json kept the red its suite run
# wrote at 12:22Z, so every reader of the record refused a commit health had passed. scripts/factory-health.sh now
# hands its final verdict to the record's writer (scripts/main-health.sh --judged) in the step that logs it.
#
# Fixture repo, stub measure/row/land seams (as scripts/test-factory-health.sh): a clean tip, a tip whose only red
# row is flaky (green), a tip a landing broke (red until its revert lands). After each run the record's verdict and
# its judged line equal the last "judged:" line of health.log. Seconds, no node, no suite.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq is not on PATH"; exit 77; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0; ok() { if eval "$1"; then n=$((n + 1)); echo "ok - $2"; else echo "FAIL $2"; echo "--- health.log"; cat "$REPO/.git/wa-factory/health.log" 2>/dev/null; echo "--- record"; cat "$REC" 2>/dev/null; exit 1; fi; }
g() { git -C "$REPO" -c user.name=t -c user.email=t@t "$@"; }
git init -q --bare "$T/origin.git" -b main
REPO="$T/canonical"; git clone -q "$T/origin.git" "$REPO" 2>/dev/null
echo base > "$REPO/README"; g add -A; g commit -qm base; g push -q origin HEAD:main
land() { g checkout -q -b "$1" main; echo "$1" > "$REPO/$2"; g add -A; g commit -qm "$1"; g checkout -q main
  g merge -q --no-ff -m "merge($1)" "$1"; g push -q origin main; }
cat > "$T/measure" <<'EOF'
#!/usr/bin/env bash
# sha out record: y is red in the full run where the tree has c; x where it has broken. The record is the suite's
# verdict, as scripts/main-health.sh writes it: red when any row failed.
f=''; git -C "$REPO" cat-file -e "$1:c" 2>/dev/null && f='{"row":"y","section":"checks"}'
git -C "$REPO" cat-file -e "$1:broken" 2>/dev/null && f='{"row":"x","section":"lua"}'"${f:+,$f}"
printf '{"sha":"%s","failed":[%s]}\n' "$1" "$f" > "$2"
n=$(jq '.failed | length' "$2")
jq --argjson n "$n" '. + {verdict: (if $n == 0 then "green" else "red" end), ok: ($n == 0), counts: {failed: $n}}' "$2" > "$3"
EOF
cat > "$T/row" <<'EOF'
#!/usr/bin/env bash
# tree section name: x red where broken exists; y alternates red/green alone (flaky).
case "$3" in
  x) [ -f "$1/broken" ] && exit 1; exit 0 ;;
  y) c=$(cat "$T/y" 2>/dev/null || echo 0); echo $((c + 1)) > "$T/y"; [ $((c % 2)) = 0 ] && exit 1; exit 0 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/land"
chmod +x "$T/measure" "$T/row" "$T/land"
export WA_BG_LANE=0 WA_MISSIONS_ROOT="$T/missions"
mkdir -p "$WA_MISSIONS_ROOT"; REC="$WA_MISSIONS_ROOT/main-health.json"
export REPO T WA_HEALTH_MEASURE="$T/measure" WA_HEALTH_ROW="$T/row" WA_HEALTH_LAND="$T/land" WA_HEALTH_REPO="$REPO"
H() { bash "$ROOT/scripts/factory-health.sh" --repo "$REPO" > "$T/out" 2>&1; }
LOG="$REPO/.git/wa-factory/health.log"
last_judged() { grep -E 'factory-health: [0-9a-f]{12} judged: ' "$LOG" | tail -n 1 | sed 's/^[^ ]* factory-health: //'; }
same() { # verdict: the record says it, names this tip, and carries the log's last judged line word for word
  [ "$(jq -r .verdict "$REC")" = "$1" ] && [ "$(jq -r .sha "$REC")" = "$(g rev-parse HEAD)" ] \
    && [ "$(jq -r .judged.line "$REC")" = "$(last_judged)" ] && [ -n "$(last_judged)" ]; }

H; ok 'same green' 'a clean tip: the record and the log say green, the same line'

land l1 c; H
ok 'grep -q "y: flaky" "$LOG"' 'the suite red row y is flaky alone'
ok 'same green' 'a tip whose only red row is flaky: the record turns green in the step the log says green (14/12)'
ok '[ "$(jq -r .ok "$REC")" = true ] && [ "$(jq -r .full_run.verdict "$REC")" = red ] && [ "$(jq -c "[.confirmed_alone.rows[].row]" "$REC")" = "[\"y\"]" ] && [ "$(jq -r .counts.failed "$REC")" = 1 ]' 'a confirmed green keeps the --confirmed-alone shape: full run red, y confirmed alone, the full run counts kept'
ok '[ "$(jq -r ".failed[0].row" "$REC")" = y ]' 'the rows red in the suite stay in the record'

land l2 broken; H
ok 'same red' 'a tip a landing broke: the record says red with the same judged line'
ok '[ "$(jq -r .counts.failed "$REC")" = 1 ] && [ "$(jq -r .ok "$REC")" = false ]' 'one blocking row, not ok'

# The writer refuses a verdict about another commit, by name, and writes nothing.
before=$(cat "$REC")
out=$(bash "$ROOT/scripts/main-health.sh" --out "$REC" --sha 0000000000000000000000000000000000000000 --judged x --verdict green --blocking 0 2>&1); rc=$?
ok '[ "$rc" = 2 ] && grep -q record_names_another_commit <<< "$out" && [ "$(cat "$REC")" = "$before" ]' "a verdict about another commit is refused and the record is untouched ($out)"
# A final green over full-run reds the record never confirmed (no --confirmed-alone) is refused: one green rule.
printf '{"sha":"%s","verdict":"red","ok":false,"counts":{"failed":1},"failed":[{"row":"y"}]}\n' "$(g rev-parse HEAD)" > "$REC"
before=$(cat "$REC")
out=$(bash "$ROOT/scripts/main-health.sh" --out "$REC" --sha "$(g rev-parse HEAD)" --judged x --verdict green --blocking 0 2>&1); rc=$?
ok '[ "$rc" = 2 ] && grep -q "refused(unconfirmed)" <<< "$out" && [ "$(cat "$REC")" = "$before" ]' "a green over unconfirmed full-run reds is refused and the record stays red ($out)"
echo "health record final ok ($n checks)"

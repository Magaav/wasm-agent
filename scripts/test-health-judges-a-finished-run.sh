#!/usr/bin/env bash
# THE CROSSING THAT MADE A GOOD RUN "NOT JUDGED" (mission a-live-run-holds-its-scratch, 03/12).
#
# MEASURED 02/12 and 03/12: main-health ended "not judged: environment - the binary this run measured (...)
# went away while it ran" for runs that were fine. The crossing: scripts/fast.sh pins the binary it built into
# its own scratch ($work/bin/wa) so no row can execute anything else, recorded THAT path as the run's binary,
# and its EXIT trap deletes the scratch - so scripts/main-health.sh's `[ ! -e "$fast_bin" ] && reds > 0`
# branch was true of every finished run with a red row. The fix is in the record: bin= names the binary the run
# RESOLVED (outside any scratch) and bin_pinned= names the pinned copy.
#
# This row holds both halves of the judgement, running the SHIPPED decision block itself (extracted by line
# range from scripts/main-health.sh, never retyped):
#   1. a finished run with one red and a RESOLVED binary that is there: JUDGED, not "not judged";
#   2. a resolved binary that really is missing: still "environment" (that signal must survive);
#   3. when WA_HEALTH_ROW_RESULT names a real run's result JSON: bin= outlives the run, bin_pinned= is inside
#      the scratch, and bin= is not inside a scratch (the crossing, measured rather than argued).
# Hermetic: jq and bash only.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v jq >/dev/null 2>&1 || { echo "SKIP health-judges: jq is not on PATH"; exit 0; }
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s%s\n' "$2" "$3"; fi; }

W="$(mktemp -d "${TMPDIR:-/tmp}/health-judges-XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT INT TERM

start=$(grep -n '^fast_bin=\$(jq' "$ROOT/scripts/main-health.sh" | cut -d: -f1)
if [ -z "$start" ]; then echo "FAIL health-judges: the decision block is not where this row looks for it"; exit 1; fi
sed -n "${start},$((start + 40))p" "$ROOT/scripts/main-health.sh" | sed -n '1,/^fi$/p' > "$W/decide.sh"
if ! grep -q 'went away while it ran' "$W/decide.sh"; then echo "FAIL health-judges: the extracted block is not the judgement"; exit 1; fi

# The block counts reds from the verdict file's own `failed` list (main-health.sh: reds=$(jq '(.failed // []) | length' "$out")),
# so the fixture carries that list - without it every case reads 0 reds and nothing is judged at all.
judge() { # <result json> <out json>
  ( export result="$1" out="$2"; set -uo pipefail; . "$W/decide.sh" ) >/dev/null 2>&1
}
make_result() { # <path> <bin>
  cat > "$1" <<JSON
{"env":{"bin":"$2","bin_pinned":"/nonexistent/wa-fast-XXXX/bin/wa"},
 "summary":{"checks":2,"passed":1,"failed":1},
 "checks":[{"name":"row-a","status":"pass","exit":0},{"name":"row-b","status":"fail","exit":1,"first_error":"FAIL a row"}],
 "failed":[{"row":"row-b","first_lines":["FAIL a row"]}]}
JSON
}

mkdir -p "$W/bin"; cp /bin/true "$W/bin/wa"
make_result "$W/result-a.json" "$W/bin/wa"; cp "$W/result-a.json" "$W/out-a.json"
judge "$W/result-a.json" "$W/out-a.json"
verdict_a=$(jq -r '.verdict // ""' "$W/out-a.json" 2>/dev/null)
if [ "$verdict_a" = "not judged" ]; then
  ok 0 "a red run with an EXISTING resolved binary is judged" "it was called not judged: $(jq -r '.reason // ""' "$W/out-a.json" 2>/dev/null)"
else
  ok 1 "a red run with an EXISTING resolved binary is judged (verdict '${verdict_a:-untouched}')"
fi

make_result "$W/result-b.json" "$W/gone/wa"; cp "$W/result-b.json" "$W/out-b.json"
judge "$W/result-b.json" "$W/out-b.json"
verdict_b=$(jq -r '.verdict // ""' "$W/out-b.json" 2>/dev/null)
if [ "$verdict_b" = "not judged" ]; then ok 1 "a resolved binary that is really gone is still 'not judged' (environment)"; else ok 0 "a resolved binary that is really gone is 'not judged'" "verdict=${verdict_b}"; fi

if [ -n "${WA_HEALTH_ROW_RESULT:-}" ] && [ -f "${WA_HEALTH_ROW_RESULT}" ]; then
  real_bin=$(jq -r '.env.bin // empty' "$WA_HEALTH_ROW_RESULT" 2>/dev/null)
  pinned=$(jq -r '.env.bin_pinned // empty' "$WA_HEALTH_ROW_RESULT" 2>/dev/null)
  if [ -n "$real_bin" ] && [ -e "$real_bin" ]; then ok 1 "a real run's bin= outlives the run: $real_bin"; else ok 0 "a real run's bin= outlives the run" "$real_bin"; fi
  case "$real_bin" in *wa-fast-*) ok 0 "and it is not inside a run scratch" "$real_bin" ;; *) ok 1 "and it is not inside a run scratch" ;; esac
  case "$pinned" in *wa-fast-*) ok 1 "while bin_pinned= is the copy inside the scratch: ${pinned:-<absent>}" ;; *) ok 0 "bin_pinned= names the pinned copy" "${pinned:-<absent>}" ;; esac
else
  printf 'SKIP health-judges: no real run result named (WA_HEALTH_ROW_RESULT), so the crossing itself is not re-measured here\n'
fi

printf 'health judges a finished run: %d checks, %d failed\n' "$checks" "$failed"
[ "$failed" = 0 ] || exit 1
exit 0

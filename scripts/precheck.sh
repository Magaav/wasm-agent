#!/usr/bin/env bash
# THE PRECHECK: the cheap consistency rows (scripts/precheck-rows.txt) through the fast path's own runner, in about
# a minute, before the gate. `wa land` runs it first and stops on a red one (lua/core/land.lua, M.precheck); a
# worker runs it on its own worktree before handing a branch back:
#
#   bash scripts/precheck.sh            run the list on this tree; exit 0 green, 1 red, 2 refused, 3 the machine
#   bash scripts/precheck.sh --list     print the rows it would run, and nothing else
#
# HOW. One scripts/fast.sh run with WA_FAST_ALONE=1 (exactly the named rows: the branch's diff does not widen it),
# WA_FAST_ROWS (the Lua rows) and WA_FAST_CHECKS (the named checks), the same knobs health's row_at uses - so the
# ledger keeps a row that passed on the same inputs. scripts/fast.sh is NOT edited for this (an edit there resets
# the ledger for every session on the machine). A named row the runner did not record as pass or fail is RED: a
# row that did not run judged nothing.
#
# Environment: WA_PRECHECK_ROWS (another list), WA_PRECHECK_KEEP_LOGS (where the failed rows' logs are kept, passed
# on as WA_FAST_KEEP_LOGS), WA_PRECHECK_WORK (the work directory; default a fresh mktemp, kept on red).
# NOTE: scripts/fast.sh still runs the Rust tests of crates this branch changes; a precheck of a Rust branch pays
# for those too (the runner has no switch for it, and it is not edited here).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 2
list=${WA_PRECHECK_ROWS:-$ROOT/scripts/precheck-rows.txt}
mode=run
case "${1:-}" in
  --list) mode=list ;;
  -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  '') ;;
  *) echo "precheck: unknown option $1" >&2; exit 2 ;;
esac
[ -f "$list" ] || { echo "precheck: refused(precheck_list_missing): $list is not there" >&2; exit 2; }

rows=() checks=() bad=()
while IFS= read -r line; do
  line=${line%%#*}
  read -r kind name extra <<< "$line"
  [ -n "${kind:-}" ] || continue
  case "$kind" in
    lua) [ -f "$ROOT/$name" ] && rows+=("$name") || bad+=("lua $name (no such file)") ;;
    check)
      if grep -qE "(^|[[:space:];&|])check(_alone)?[[:space:]]+$name([[:space:]]|\$)" "$ROOT/scripts/fast.sh" 2>/dev/null; then checks+=("$name")
      else bad+=("check $name (not a check in scripts/fast.sh)"); fi ;;
    *) bad+=("$kind $name (kind must be lua or check)") ;;
  esac
done < "$list"
if [ "${#bad[@]}" -gt 0 ]; then
  printf 'precheck: refused(precheck_unknown_row): %s\n' "${bad[@]}" >&2
  echo "precheck: nothing ran; fix $list" >&2
  exit 2
fi
if [ "$mode" = list ]; then
  printf 'lua %s\n' "${rows[@]}"; printf 'check %s\n' "${checks[@]}"
fi

# THE COMPONENTS THESE ROWS NEED, AND NO OTHER (WA_FAST_COMPONENTS): scripts/fast.sh builds its whole component set
# before the first row, minutes on a cold tree, and a precheck row names the one it needs the way the runner reads it
# (scripts/lib/fast-row-exec.sh: `-- fast-components: <name>` or `WA_<NAME>_COMPONENT_WASM`). WA_PRECHECK_COMPONENTS
# overrides; no named component at all leaves the runner's default.
components=${WA_PRECHECK_COMPONENTS:-}
if [ -z "$components" ]; then
  all=$(sed -n 's/^FAST_COMPONENT_NAMES=${WA_FAST_COMPONENTS:-\(.*\)}$/\1/p' "$ROOT/scripts/fast.sh" | head -1)
  for name in $all; do
    upper=$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')
    for row in "${rows[@]}"; do
      if grep -q "WA_${upper}_COMPONENT_WASM" "$ROOT/$row" 2>/dev/null \
        || grep -Eq "^(--|#) fast-components:(.* )?${name}( |\$)" "$ROOT/$row" 2>/dev/null; then
        components="${components:+$components }$name"; break
      fi
    done
  done
fi
if [ "$mode" = list ]; then echo "components ${components:-default set of scripts/fast.sh}"; exit 0; fi

work=${WA_PRECHECK_WORK:-}
if [ -z "$work" ]; then work=$(mktemp -d "${TMPDIR:-/tmp}/wa-precheck.XXXXXX") || { echo "precheck: no work directory" >&2; exit 3; }; fi
mkdir -p "$work" || exit 3
printf '%s\n' "${rows[@]:-none}" > "$work/rows"
printf '%s\n' "${checks[@]}" > "$work/checks"
rm -f "$work/result.json"
started=$(date +%s)
echo "precheck: ${#rows[@]} Lua row(s) and ${#checks[@]} check(s) from ${list#"$ROOT"/}, alone, through scripts/fast.sh (components: ${components:-default set of scripts/fast.sh})"
keep=()
[ -n "${WA_PRECHECK_KEEP_LOGS:-}" ] && keep=(WA_FAST_KEEP_LOGS="$WA_PRECHECK_KEEP_LOGS")
[ -n "$components" ] && keep+=(WA_FAST_COMPONENTS="$components")
env "${keep[@]}" WA_FAST_ALONE=1 WA_FAST_ROWS="$work/rows" WA_FAST_CHECKS="$work/checks" WA_FAST_RESULT="$work/result.json" \
  bash "$ROOT/scripts/fast.sh" > "$work/fast.log" 2>&1
code=$?
seconds=$(( $(date +%s) - started ))

# Every named row must have RUN: pass or fail in the runner's own result file. A row it skipped or never reached is red.
missing=''
if [ -s "$work/result.json" ] && command -v node >/dev/null 2>&1; then
  missing=$(node -e '
    const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const seen = new Map((r.checks || []).map(c => [c.name, c.status]));
    const want = process.argv.slice(2).filter(n => n && n !== "none");
    for (const n of want) { const s = seen.get(n); if (s !== "pass" && s !== "fail") console.log(n + " (" + (s || "not run") + ")"); }
  ' "$work/result.json" "${rows[@]}" "${checks[@]}" 2>&1)
elif [ ! -s "$work/result.json" ]; then
  missing="the runner wrote no result file"
fi

fails=$(grep -E '^FAIL ' "$work/fast.log" || true)
if [ "$code" = 0 ] && [ -z "$missing" ]; then
  echo "precheck: green - ${#rows[@]} Lua row(s) and ${#checks[@]} check(s) in ${seconds}s ($(grep -c 'ledger: HIT' "$work/fast.log") kept by the ledger)"
  [ -z "${WA_PRECHECK_WORK:-}" ] && rm -rf "$work"
  exit 0
fi
if [ -n "$fails" ]; then
  printf '%s\n' "$fails"
  echo "precheck: FAILED at precheck: $(printf '%s\n' "$fails" | head -1)"
elif [ -n "$missing" ]; then
  printf 'precheck: did not run: %s\n' $missing
  echo "precheck: FAILED at precheck: a named row did not run: $(printf '%s' "$missing" | head -1)"
else
  echo "precheck: FAILED at precheck: scripts/fast.sh exited $code: $(tail -1 "$work/fast.log")"
fi
echo "precheck: ${seconds}s; the runner's log: $work/fast.log"
[ "$code" = 3 ] && [ -z "$missing" ] && exit 3
exit 1

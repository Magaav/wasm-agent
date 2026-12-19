#!/usr/bin/env bash
# scripts/factory-artifact.sh on a fixture repo, after "one release path" (04/12): health RECORDS the tips it judged
# green - a `requested` row, the commits a release may be cut from - and NOTHING here builds or publishes: `build`
# refuses by name, points at the one entry (`wa factory release --commit <sha>`), writes no row and runs no publisher.
# Seconds; no network.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/wa-factory-artifact-XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT
R="$T/repo"; mkdir -p "$R"
g() { git -C "$R" -c user.name=row -c user.email=row@example.invalid -c commit.gpgsign=false "$@"; }
g init -q -b main
echo a > "$R/a"; g add -A; g commit -qm a; A=$(g rev-parse HEAD)
echo b > "$R/b"; g add -A; g commit -qm b; B=$(g rev-parse HEAD)
ROWS="$R/.git/wa-factory/artifacts.tsv"
# The old seam's name, pointed at a stub that leaves a mark: if anything ever runs a publisher again, the mark says so.
printf '#!/usr/bin/env bash\necho ran >> "%s/published"\n' "$T" > "$T/publish"; chmod +x "$T/publish"
A_() { WA_ARTIFACT_PUBLISH="$T/publish" bash "$ROOT/scripts/factory-artifact.sh" --repo "$R" "$@"; }
checks=0; failed=0
ok() { checks=$((checks + 1)); if eval "$1"; then echo "  ok   $2"; else echo "  FAIL $2"; failed=$((failed + 1)); fi; }

out=$(A_ request "$A"); rc=$?
ok '[ "$rc" = 0 ] && [ "$out" = "factory-artifact: requested ${A:0:12}" ]' 'a green tip is recorded as requested'
ok 'grep -qP "^\d+\trequested\t$A\thealth green$" "$ROWS"' 'the row names the commit and why'
A_ request 0000000000000000000000000000000000000000 > /dev/null 2> "$T/err"; rc=$?
ok '[ "$rc" = 2 ] && grep -q "refused(unknown_commit)" "$T/err"' 'an unknown commit is refused by name'

# A commit a release already covers is not requested again. The row a release leaves is the one deploy reads
# (scripts/lib/deploy-target.sh): built|covered, "installable by download: yes".
printf '%s\tbuilt\t%s\tnode-%s in 9s; installable by download: yes; code %s\n' "$(date -u +%s)" "$B" "${B:0:12}" "${B:0:12}" >> "$ROWS"
ok '[ "$(A_ request "$B")" = "factory-artifact: ${B:0:12} already has its artifact" ]' 'a commit that already has its release is not requested again'
printf '%s\tbuilt\t%s\tnode-%s in 9s; installable by download: no (bundle missing)\n' "$(date -u +%s)" "$A" "${A:0:12}" >> "$ROWS"
ok '[ "$(A_ request "$A")" = "factory-artifact: requested ${A:0:12}" ]' 'a row that is not installable by download does not count as done'

# ONE RELEASE PATH: build refuses by name and changes nothing.
before=$(sha256sum "$ROWS" | cut -d' ' -f1)
A_ build > "$T/out" 2> "$T/err"; rc=$?
ok '[ "$rc" = 2 ] && grep -q "refused(one_release_path)" "$T/err"' 'build is refused by name: nothing here builds or publishes'
ok 'grep -q "wa factory release --commit" "$T/err"' 'and the refusal names the one entry'
ok '[ "$(sha256sum "$ROWS" | cut -d" " -f1)" = "$before" ] && [ ! -e "$T/published" ]' 'no row is written and no publisher runs'
A_ nonsense > /dev/null 2> "$T/err"; rc=$?
ok '[ "$rc" = 2 ] && grep -q "usage:" "$T/err"' 'an unknown verb is usage, exit 2'

if [ "$failed" = 0 ]; then echo "PASS test-factory-artifact ($checks checks)"; exit 0; fi
echo "FAIL test-factory-artifact ($failed of $checks check(s) failed)"; exit 1

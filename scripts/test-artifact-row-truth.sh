#!/usr/bin/env bash
# THE ARTIFACT ROW TELLS THE TRUTH THE CHECK TOLD (mission embedded-key-is-one-set, item 3, 03/12).
#
# MEASURED: artifacts.tsv recorded "installable by download: yes" for node-7507789279a6 while the log of the
# same run said "NOT installable by download: node-7507789279a6.manifest missing" - the row's detail was read
# out of the PUBLISHER'S LOG, which can disagree with scripts/check-release-complete.sh about one commit.
# Now the check answers (scripts/lib/artifact-completeness.sh, which scripts/factory-artifact.sh sources).
#
# Driven as a PROCESS, with a stubbed check and no lane: nothing is published, built or fetched. One function
# is under test - the one both the row writer and this test call.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/scripts/lib/artifact-completeness.sh"
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s%s\n' "$2" "$3"; fi; }

W="$(mktemp -d "${TMPDIR:-/tmp}/artifact-row-XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT INT TERM
tree="$W/tree"; mkdir -p "$tree"

missing="$W/check-missing.sh"      # the check's answer: the manifest is not published
cat > "$missing" <<'SH'
#!/usr/bin/env bash
echo "check-release-complete: NOT installable by download: node-7507789279a6.manifest missing"
exit 1
SH
complete="$W/check-complete.sh"    # ...and one that answers yes
cat > "$complete" <<'SH'
#!/usr/bin/env bash
echo "check-release-complete: installable by download: 7507789279a6"
exit 0
SH
chmod +x "$missing" "$complete"

text=$(WA_ARTIFACT_COMPLETENESS="$missing" installable_text "$tree" 7507789279a6 "$W")
case "$text" in
  "installable by download: no (node-7507789279a6.manifest missing)") ok 1 "a missing manifest makes the ROW say no, with the check's own why: $text" ;;
  *) ok 0 "a missing manifest makes the row say no, with the check's own why" "got: $text" ;;
esac
case "$text" in
  *": yes"*) ok 0 "and it does not copy a yes from anywhere" "got: $text" ;;
  *) ok 1 "and it does not copy a yes from anywhere" ;;
esac
text=$(WA_ARTIFACT_COMPLETENESS="$complete" installable_text "$tree" 7507789279a6 "$W")
[ "$text" = "installable by download: yes" ] && ok 1 "a complete release makes the row say yes: $text" \
  || ok 0 "a complete release makes the row say yes" "got: $text"
# A TREE WITH NO CHECK STILL GETS A CHECK ANSWERE (2026-12-03): the library falls back to the repository the
# lane runs from, whose scripts/check-release-complete.sh always ships - so the answer is still a named NO
# from a check, never a yes read out of a log.
text=$(installable_text "$W/no-such-tree" 7507789279a6 "$W")
case "$text" in
  "installable by download: no"*) ok 1 "with no check in the tree, the repository check answers (a named no): $text" ;;
  *) ok 0 "with no check in the tree, the repository check answers a named no" "got: $text" ;;
esac
if grep -q 'artifact-completeness.sh' "$ROOT/scripts/factory-artifact.sh"; then
  ok 1 "and the row writer uses this one function (factory-artifact.sh sources it)"
else
  ok 0 "and the row writer uses this one function"
fi

printf 'artifact row tells the check truth: %d checks, %d failed\n' "$checks" "$failed"
[ "$failed" = 0 ] || exit 1
exit 0

#!/usr/bin/env bash
# ONE RELEASE PATH (Victor 04/12): a release is cut by ONE entry, on command - `wa factory release` (lua/core/land.lua) -
# and this row fails when a second path appears.
#
# WHY. Until 04/12 there were two. `wa factory release` cut releases; and the orch-release unit (a .path on
# artifacts.tsv plus a 10-minute timer) ran factory/release-lane.sh -> scripts/factory-artifact.sh build, which built,
# signed and published the node binaries of the newest health-green commit by itself. Measured that day: the second
# one failed every 10 minutes on 15bb4b160acc while the first shipped v0.1.4 from the same commit. The ruling was one
# path, on command; an automatic release, if it ever comes back, is a TRIGGER of the same entry, never a second builder.
#
# WHAT IT HOLDS
#   1. Only the files listed below NAME a publisher on a line that is not a comment. A file that runs a publisher has
#      to name it, so a new name outside the list is a new caller until a person reads it and adds it here with its
#      reason - and a listed file that stops naming one is taken off, so the list stays true.
#   2. No factory unit releases: factory/units.sh has loop and timer units only, none named `release`, and no script
#      a unit runs names a publisher or the cut.
#   3. The old path stays gone: no factory/release-lane.sh, and scripts/factory-artifact.sh refuses `build` by name.
#   4. The map says so: factory/MAP.md names the entry.
# The scan is a function of a root, and the row first proves on a fixture that it CAN fail: a rogue caller is named,
# a comment and a test are not.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
checks=0; failed=0
ok() { checks=$((checks + 1)); if eval "$1"; then echo "  ok   $2"; else echo "  FAIL $2"; failed=$((failed + 1)); fi; }

PUBLISHERS="publish-node-binaries.sh publish-lua-tree.sh publish-artifacts-branch.sh publish-linux-channel.sh release-linux.sh"
pattern="$(printf '%s\n' $PUBLISHERS | sed 's/\./\\./g' | paste -sd'|')"

# <file>|<why it may name a publisher>. ONE of them runs any: the path.
NAMERS="$(cat <<'EOF'
lua/core/land.lua|THE PATH: wa factory release runs them, each in its own step
factory/module-map.json|the module map lists each script by path so a change selects its checks (C1); runs none
rust/wa-operations-runner/src/operations.rs|a unit test's fixture strings (a chmod line, an operation_kind case); runs none
scripts/check-linux-channel-fresh.sh|a message that points at the cut's linux step; runs none
scripts/deploy.sh|refusals that tell a person what is not published; runs none
scripts/lib/fast-binary.sh|a message: a binary of an unshared commit cannot be published; runs none
scripts/lib/land-row.lua|the land rows' fixture tree marks its stub copies executable; runs none
scripts/lib/landing-queue-fixture.mjs|writes a stub publisher into a fixture checkout; runs none
scripts/provision-publish-toolchain.sh|prints the command for a person once the toolchain is there; runs none
scripts/release-install.sh|a refusal message; runs none
scripts/release-lua-only.sh|compares publisher paths with git diff to select the release plan; runs none
tests/test-wa-fonts.mjs|reads the channel packager's text to assert the fonts are packaged; runs none
EOF
)"

# <root> -> the files under it that name a publisher on a non-comment line; tests, docs, records, fixtures and the
# publishers themselves aside. One grep over the list, never one process per file.
namers_of() {
  local root="$1"
  ( cd "$root" || exit 1
    if [ -e .git ]; then git ls-files; else find . -type f | sed 's|^\./||'; fi \
      | grep -vE '^(scripts|factory)/test-|\.md$|^docs/|^records/|^fixtures/|^scripts/fixtures/|^skills/' \
      | grep -vE "^scripts/($pattern)\$" \
      | tr '\n' '\0' | xargs -0 -r grep -InHE "$pattern" 2>/dev/null ) \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|--|//|\*)' | cut -d: -f1 | sort -u
}

# ---- 0. the scan can fail: a fixture with a rogue caller, a comment, a test and the path itself
F="$(mktemp -d "${TMPDIR:-/tmp}/wa-one-release-path-XXXXXX")" || exit 1
trap 'rm -rf "$F"' EXIT
mkdir -p "$F/scripts" "$F/lua/core" "$F/docs"
printf '#!/usr/bin/env bash\nbash scripts/publish-node-binaries.sh --ensure --publish\n' > "$F/scripts/rogue-lane.sh"
printf '#!/usr/bin/env bash\n# the build is scripts/publish-node-binaries.sh, run by the cut\necho hi\n' > "$F/scripts/quiet.sh"
printf '#!/usr/bin/env bash\nbash scripts/release-linux.sh --target x\n' > "$F/scripts/test-some-row.sh"
printf 'local command = "bash scripts/publish-lua-tree.sh --commit " .. sha\n' > "$F/lua/core/land.lua"
printf 'run bash scripts/publish-linux-channel.sh by hand\n' > "$F/docs/RELEASE.md"
printf '#!/usr/bin/env bash\necho the publisher itself\n' > "$F/scripts/publish-lua-tree.sh"
got="$(namers_of "$F" | paste -sd' ')"
ok '[ "$got" = "lua/core/land.lua scripts/rogue-lane.sh" ]' "on a fixture the scan names the path and a rogue caller - not a comment, a test, a doc or a publisher (got: $got)"

# ---- 1. only the listed files name a publisher
expected="$(printf '%s\n' "$NAMERS" | cut -d'|' -f1 | sort -u)"
actual="$(namers_of "$ROOT")"
extra="$(comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") | paste -sd' ')"
gone="$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$actual") | paste -sd' ')"
ok '[ -z "$extra" ]' "no file outside the list names a release publisher${extra:+ - A SECOND RELEASE PATH? $extra (if it runs none, add it to NAMERS in this row with its reason)}"
ok '[ -z "$gone" ]' "every listed file still names one${gone:+ - no longer true of: $gone (take it off the list)}"
ok '[ "$(printf "%s\n" "$NAMERS" | grep -c "|THE PATH")" = 1 ]' 'the list names exactly one path'

# ---- 2. no factory unit releases
units="$ROOT/factory/units.sh"
rowsof() { grep -E '^[a-z0-9-]+\|[a-z0-9-]+\.sh\|' "$units"; }
ok '[ "$(rowsof | wc -l)" -gt 0 ]' 'factory/units.sh has unit rows to read'
ok '! rowsof | cut -d"|" -f3 | grep -qvE "^(loop|timer)$"' 'every factory unit is a loop or a timer (the path-shaped release unit is gone)'
ok '! rowsof | cut -d"|" -f1,2 | grep -qiE "release"' 'no factory unit is named for a release or runs a release script'
releasing=""
while IFS='|' read -r name script _; do
  [ -f "$ROOT/factory/$script" ] || continue
  if grep -nE "$pattern|wa factory release|gh release (create|upload)" "$ROOT/factory/$script" | grep -qvE '^[0-9]+:[[:space:]]*#'; then releasing="$releasing $script"; fi
done < <(rowsof)
ok '[ -z "$releasing" ]' "no script a factory unit runs names a publisher or the cut${releasing:+ - but:$releasing}"

# ---- 3. the old path stays gone
ok '[ ! -e "$ROOT/factory/release-lane.sh" ]' 'factory/release-lane.sh does not exist'
ok 'grep -q "refused(one_release_path)" "$ROOT/scripts/factory-artifact.sh"' 'scripts/factory-artifact.sh refuses build by name (scripts/test-factory-artifact.sh runs it)'

# ---- 4. the map
ok 'grep -q "^## One release path" "$ROOT/factory/MAP.md" && grep -q "wa factory release" "$ROOT/factory/MAP.md"' 'factory/MAP.md names the one entry'

if [ "$failed" = 0 ]; then echo "PASS test-one-release-path ($checks checks)"; exit 0; fi
echo "FAIL test-one-release-path ($failed of $checks check(s) failed)"; exit 1

#!/bin/bash
# WHEN MAY A RELEASE WEAR THE LATEST BADGE (Fable 26/11).
#
#   bash scripts/test-release-latest-gate.sh
#
# `gh release create --latest` marks Latest at CREATE time, and a release has one asset per target: a node of the
# other target would see a Latest with no asset for it, and a failed later upload would leave a half release
# wearing the badge. The rule (scripts/lib/release-latest.sh) is therefore decided at the END, and these are the
# cases it must answer - each one naming what stopped it, not just saying no.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=/dev/null
. "$ROOT/scripts/lib/release-latest.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/latest-gate.XXXXXX")
trap 'rm -rf "$T"' EXIT
checks=0; failed=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); failed=$((failed + 1)); printf '  FAIL %s\n' "$*"; }
same() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', wanted '$3')"; fi; }
has()  { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (got '$2')" ;; esac; }

LINUX='x86_64-unknown-linux-musl aarch64-unknown-linux-musl'
BOTH=$(printf 'wa-linux-x64-musl-aaaa.tar.gz\nwa-linux-arm64-musl-aaaa.tar.gz\nSHA256SUMS\nSHA256SUMS.sig')
X64=$(printf 'wa-linux-x64-musl-aaaa.tar.gz\nSHA256SUMS\nSHA256SUMS.sig')

# 1. every target present and the version is newer: TAKE
d=$(wa_release_latest_decision v0.2.0 v0.1.2 "$LINUX" "$BOTH")
has 'all targets present and newer -> take' "$d" 'take'

# 2. A MISSING TARGET -> not Latest, and the missing target is NAMED
d=$(wa_release_latest_decision v0.2.0 v0.1.2 "$LINUX" "$X64")
has 'a missing target skips the promotion' "$d" 'skip:missing_target'
has 'and the target that is missing is named' "$d" 'aarch64-unknown-linux-musl'
case "$d" in *'x86_64-unknown-linux-musl,'*|*'x86_64-unknown-linux-musl '*) bad 'the present target was named as missing' ;; *) ok 'the present target is not named as missing' ;; esac

# 3. AN OLDER VERSION -> not Latest (a patch of an older line must not take the badge)
d=$(wa_release_latest_decision v0.1.1 v0.1.2 "$LINUX" "$BOTH")
has 'an older version skips the promotion' "$d" 'skip:not_newer'
has 'and says why' "$d" 'older than the Latest v0.1.2'

# 4. the same version twice: nothing to promote
d=$(wa_release_latest_decision v0.1.2 v0.1.2 "$LINUX" "$BOTH")
has 'the version already holding the badge is not promoted again' "$d" 'skip:not_newer'

# 5. the numeric core compares as numbers, not as strings
same '0.1.10 is newer than 0.1.9' "$(wa_release_compare v0.1.10 v0.1.9)" 'gt'
same '0.2.0 is newer than 0.10.0 is false' "$(wa_release_compare v0.2.0 v0.10.0)" 'lt'
same 'equal cores compare eq' "$(wa_release_compare v1.2.3 v1.2.3)" 'eq'

# 6. a suffixed tag never takes it, whatever the assets say
d=$(wa_release_latest_decision v0.2.0-rc1 v0.1.2 "$LINUX" "$BOTH")
has 'a rehearsal tag stays a prerelease' "$d" 'skip:not_full_version'

# 7. no current Latest at all (first release): take, and say so
d=$(wa_release_latest_decision v0.1.0 '' "$LINUX" "$BOTH")
has 'a first release is promoted' "$d" 'take'
has 'and the missing current Latest is stated' "$d" 'none'

# 7b. COULD NOT ASK IS NOT NOTHING PUBLISHED (Fable 26/11): a 403, a rate limit or a dead network makes
# `gh api .../releases/latest` fail, and reading that as `none` would let a patch of an older line take the badge.
d=$(wa_release_latest_decision v0.1.1 unknown "$LINUX" "$BOTH")
has 'an unanswered question about the current Latest skips the promotion' "$d" 'skip:latest_unknown'
has 'and says the question went unanswered' "$d" 'could not ask GitHub which release is Latest'
has 'and says how to take the badge by hand' "$d" 'gh release edit v0.1.1'
d=$(wa_release_latest_decision v0.2.0 unknown "$LINUX" "$BOTH")
has 'and it does so even for a NEWER version: an unanswered question never hands out the badge' "$d" 'skip:latest_unknown'

# 7c. THE TARGETS ARE THE ONES THE CUT BUILT - read from the release index and this run, never from an env var
IDX=$T/index.json
cat > "$IDX" <<JSON
{ "releases": [
  { "tag": "v0.9.9", "target": "x86_64-unknown-linux-musl" },
  { "tag": "v0.2.0", "target": "x86_64-unknown-linux-musl" },
  { "tag": "v0.2.0", "target": "aarch64-unknown-linux-musl" }
] }
JSON
same 'the built targets are the ones this tag carries in the index' "$(wa_release_built_targets "$IDX" v0.2.0 '' | tr ' ' '
' | sed '/^$/d' | sort | tr '
' ' ')" 'aarch64-unknown-linux-musl x86_64-unknown-linux-musl '
same 'another tag is not mixed in' "$(wa_release_built_targets "$IDX" v0.9.9 '' | tr ' ' '
' | sed '/^$/d' | sort | tr '
' ' ')" 'x86_64-unknown-linux-musl '
same 'the target of this run is added' "$(wa_release_built_targets "$IDX" v0.2.0 'x86_64-unknown-linux-gnu' | tr ' ' '
' | sed '/^$/d' | sort | tr '
' ' ')" 'aarch64-unknown-linux-musl x86_64-unknown-linux-gnu x86_64-unknown-linux-musl '
same 'and nothing is answered for a tag the index does not carry' "$(wa_release_built_targets "$IDX" v0.3.0 '')" ''
# a cut that built two targets and published one asset: NOT Latest, and the missing target is named
d=$(wa_release_latest_decision v0.2.0 v0.1.2 "$(wa_release_built_targets "$IDX" v0.2.0 '' | sed 's/ $//')" "$X64")
has 'a cut missing a target it built skips the promotion' "$d" 'skip:missing_target'
has 'and names the target it did not publish' "$d" 'aarch64-unknown-linux-musl'
# and the product carries no environment override for it
case "$(cat "$ROOT/scripts/release-linux.sh")" in *WA_RELEASE_EXPECTED_TARGETS*) bad 'the release script still reads an EXPECTED_TARGETS environment override' ;; *) ok 'no environment override decides the expected targets' ;; esac
grep -q 'wa_release_built_targets' "$ROOT/scripts/release-linux.sh" && ok 'the targets come from the build record (wa_release_built_targets)' || bad 'release-linux.sh does not read the built targets'
# and the operator gets a CONCRETE by-hand line, with this repo in it, not a placeholder to fill in
case "$(grep -n 'to take the badge by hand' "$ROOT/scripts/release-linux.sh")" in
  *'--repo $REPO'*) ok 'the by-hand line names the repo the script already knows' ;;
  *) bad 'the by-hand line still says <owner/repo>' ;;
esac

# 8. the shipped script promotes LAST, and creates without the badge
sh=$(cat "$ROOT/scripts/release-linux.sh")
case "$sh" in *'gh release create'*'--prerelease'*) ok 'the create is a prerelease (never Latest at create time)' ;; *) bad 'the create does not say --prerelease' ;; esac
# the COMMAND line, not a comment that mentions it: measured trap, the first match was the comment above it
create_said=$(grep -E '^[[:space:]]*gh release create' "$ROOT/scripts/release-linux.sh" | head -1)
case "$create_said" in *'--latest'*) bad 'the create still carries --latest' ;; *) ok 'the create carries no --latest' ;; esac
case "$create_said" in *'--prerelease'*) ok 'and the create names --prerelease' ;; *) bad 'the create does not name --prerelease' ;; esac
case "$sh" in *'gh release edit'*'--latest'*) ok 'the promotion is a separate, final edit' ;; *) bad 'no gh release edit --latest' ;; esac
create_line=$(grep -nE '^[[:space:]]*gh release create' "$ROOT/scripts/release-linux.sh" | head -1 | cut -d: -f1)
edit_line=$(grep -nE '^[[:space:]]*gh release edit' "$ROOT/scripts/release-linux.sh" | head -1 | cut -d: -f1)
if [ -n "$create_line" ] && [ -n "$edit_line" ] && [ "$edit_line" -gt "$create_line" ]; then ok 'and it comes AFTER the create'; else bad 'the edit is not after the create'; fi
grep -q 'wa_release_latest_decision' "$ROOT/scripts/release-linux.sh" && ok 'the decision is the lib rule, not an inline test' || bad 'release-linux.sh does not call the lib'
grep -q 'release-latest.sh' "$ROOT/scripts/release-linux.sh" && ok 'and the lib is sourced' || bad 'the lib is not sourced'

windows_assets=$'install-windows.ps1\nwa-windows-x64.zip\nwa-windows-x64.zip.sha256'
same 'all Windows client assets present' "$(wa_release_missing_windows_client "$windows_assets")" ''
same 'Windows ZIP name must match exactly' "$(wa_release_missing_windows_client $'install-windows.ps1\nx-wa-windows-x64.zip\nwa-windows-x64.zip.sha256')" 'wa-windows-x64.zip'

# Query a local API fixture. The target can differ from the checkout (the
# release planner runs from its own tree and may be asked about another one).
test_client_gap() {
  local revision digest changed inventory response stale bad_filter
  git -C "$T" init -q
  mkdir "$T/scripts"
  printf '*.ps1 text eol=crlf\n' >"$T/.gitattributes"
  printf 'reviewed\r\n' >"$T/scripts/install-windows.ps1"
  git -C "$T" add .
  git -C "$T" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm reviewed
  revision=$(git -C "$T" rev-parse HEAD)
  digest=$(sha256sum "$T/scripts/install-windows.ps1" | cut -d' ' -f1)
  printf 'edited\r\n' >"$T/scripts/install-windows.ps1"
  changed=$(sha256sum "$T/scripts/install-windows.ps1" | cut -d' ' -f1)
  inventory=$(jq -cn --arg pin "sha256:$digest" '{tag_name:"v1.2.3",draft:false,prerelease:false,
    assets:(["install-windows.ps1","wa-windows-x64.zip","wa-windows-x64.zip.sha256","SHA256SUMS","SHA256SUMS.sig"]
      | map({name:.,state:"uploaded",size:1,digest:$pin}))}')
  local auth=no
  timeout() { shift; "$@"; }
  gh() {
    [ "$*" != --version ] || return 0
    [ "$auth" = yes ] || return 1
    case "$*" in
      'auth token --hostname github.com') return 0 ;;
      'api --hostname github.com repos/Magaav/wasm-agent/releases/latest') printf '%s\n' "$response" ;;
      *) return 1 ;;
    esac
  }
  curl() { [ "$response" != unavailable ] || return 22; printf '%s\n' "$response"; }
  probe() {
    response=$1
    local line rc
    line=$(wa_release_latest_client_gap "$T" "${2:-$revision}" 2>"$T/probe.err"); rc=$?
    printf '%s:%s' "$rc" "$line"
  }
  same 'exact release CRLF bytes, not dirty checkout or LF blob' "$(probe "$inventory")" '0:'
  stale=$(jq -c --arg digest "sha256:$changed" '.assets[0].digest=$digest' <<<"$inventory")
  has 'same filenames but stale installer is a measured gap' "$(probe "$stale")" '0:GitHub Latest v1.2.3 installer digest differs'
  has 'missing signature is not complete coverage' "$(probe "$(jq -c 'del(.assets[4])' <<<"$inventory")")" '0:GitHub Latest v1.2.3 lacks Windows client assets: SHA256SUMS.sig'
  same 'unreadable target is not a reason to publish' "$(probe "$inventory" "$(printf '%040d' 0)")" '2:'
  same 'API error is not a reason to publish' "$(probe unavailable)" '2:'
  for bad_filter in '.assets += [.assets[0]]' '.assets[0].digest=null' '.assets[0].digest="sha256:broken"' \
                    '.assets[0].state="new"' '.assets[1].size=0' '.draft=true' '.prerelease=true' '.assets[0].name="a\nb"'; do
    same "ambiguous Latest is unknown: $bad_filter" "$(probe "$(jq -c "$bad_filter" <<<"$stale")")" '2:'
  done
  auth=yes
  curl() { return 22; }
  same 'authenticated coverage survives anonymous quota exhaustion' "$(probe "$inventory")" '0:'
  same 'authenticated metadata still requires validation' "$(probe '{}')" '2:'
  unset -f gh curl probe timeout
}
test_client_gap

printf 'release-latest-gate: %s checks, %s failed\n' "$checks" "$failed"
if [ "$failed" -eq 0 ]; then echo 'release-latest-gate ok'; exit 0; fi
exit 1

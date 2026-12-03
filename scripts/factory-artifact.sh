#!/usr/bin/env bash
# THE RELEASE LANE'S ARTIFACTS (Fable 30/11): build and sign the node binaries for the newest commit factory health
# proved green - never per landing, never a red tip.
#
#   bash scripts/factory-artifact.sh [--repo <checkout>] request <sha>   health asks (a tip it measured green)
#   bash scripts/factory-artifact.sh [--repo <checkout>] build           the release lane builds (wa factory artifact)
#
# WHY NOT THE SHIP. Until 30/11 every landing published, inside the ship queue - whose environment runs branch code
# and branch tests, so it must hold nothing worth stealing: no vault URL, no signing access. Every one of those
# publishes failed on signing (#180-#191). So a ship requests nothing, health requests what it proved, and `build`
# runs where the release lane's environment is (WA_VAULT_ADMIN_URL there only, never printed here or anywhere).
# LATEST GREEN WINS: `build` takes the newest request; an older one not yet built is recorded `skipped`, superseded.
# The publisher is scripts/publish-node-binaries.sh --ensure --publish (both Linux targets, one manifest,
# GitHub release node-<sha12> with --latest=false - never "Latest"); a commit whose compiled inputs an earlier
# release covers answers `covered` in seconds.
# Every outcome is a row in <git dir>/wa-factory/artifacts.tsv: <epoch> requested|built|covered|failed|skipped <sha> <detail>.
# Seam (test): WA_ARTIFACT_PUBLISH <tree> <sha> replaces the publisher.
set -uo pipefail
art_here="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"   # absolute: the build below runs after a cd
repo=${WA_ARTIFACT_REPO:-$HOME/wasm-agent/checkout}
[ "${1:-}" = --repo ] && { repo=$2; shift 2; }
verb=${1:-}
items="$(cd "$repo" 2>/dev/null && git rev-parse --path-format=absolute --git-common-dir)/wa-factory" \
  || { echo "factory-artifact: refused(no_repo): $repo" >&2; exit 2; }
mkdir -p "$items"; rows="$items/artifacts.tsv"; touch "$rows"
row() { printf '%s\t%s\t%s\t%s\n' "$(date -u +%s)" "$1" "$2" "${3:-}" >> "$rows"; }
# Done means INSTALLABLE BY DOWNLOAD (Fable 30/11): a built/covered row whose detail does not say "installable by
# download: yes" (a node binary without its components bundle; rows written before 30/11) is built again.
# THE COMPLETENESS VERDICT HAS ONE SOURCE (2026-12-03). A built/covered row's "installable by download" was read
# out of the PUBLISHER'S LOG, so the row and scripts/check-release-complete.sh could disagree about the same
# commit - measured: artifacts.tsv said "installable by download: yes" for node-7507789279a6 while the check
# said "NOT installable by download: node-7507789279a6.manifest missing". The CHECK answers now.
# WA_ARTIFACT_COMPLETENESS names the check itself, so a row can drive this without a release lane.
completeness_of() { # <tree> <commit> -> "yes", or "no (<the check's own why>)"
  local tree="${1:-}" commit="${2:-}" script out rc why
  script="${WA_ARTIFACT_COMPLETENESS:-$tree/scripts/check-release-complete.sh}"
  if [ ! -f "$script" ]; then printf 'no (no completeness check in %s)' "$tree"; return 0; fi
  out="$(bash "$script" "$commit" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then printf 'yes'; return 0; fi
  why="$(printf '%s\n' "$out" | grep 'NOT installable' | tail -1)"
  [ -n "$why" ] || why="$(printf '%s\n' "$out" | tail -1)"
  printf 'no (%s)' "${why##*by download: }"
}

done_for() { awk -F'\t' -v s="$1" '$3 == s && ($2 == "built" || $2 == "covered") && index($4, "installable by download: yes") { f = 1 } END { exit !f }' "$rows"; }

case "$verb" in
  request)
    sha=$(git -C "$repo" rev-parse --verify -q "${2:-}^{commit}") || { echo "factory-artifact: refused(unknown_commit): ${2:-}" >&2; exit 2; }
    done_for "$sha" && { echo "factory-artifact: ${sha:0:12} already has its artifact"; exit 0; }
    row requested "$sha" "health green"; echo "factory-artifact: requested ${sha:0:12}"; exit 0 ;;
  build) ;;
  *) echo "usage: factory-artifact.sh [--repo <checkout>] request <sha> | build" >&2; exit 2 ;;
esac

# THE COMPONENTS ARE BUILT WHERE THE PINS WERE MADE (30/11). The background lane gives its builds a component root
# of their own (<default>-background) so they never take the source lock a ship waits on - but the root reaches
# the bytes through Cargo's -C metadata (scripts/lib/component-build-root.sh), so a build there can never be the
# pinned set, and every release build of 0f34064d (and two of 5ef85bb) failed with build_root_mismatch ->
# components_publish_failed. This build publishes the pins, so it builds in the pinned root (components.lock
# "# BUILD-ROOT:"). It shares that root's source lock with the train, and it is warm from the train's own
# builds, so the hold is a cargo no-op in the usual case; it is one build per health-green commit.
if [ -z "${WA_COMPONENT_BUILD_ROOT:-}" ] && . "$art_here/lib/component-build-root.sh" 2>/dev/null; then
  export WA_COMPONENT_BUILD_ROOT="$(wa_component_build_root_default)"
fi
# The train has priority: the build runs in the background lane (scripts/background-lane.sh).
if [ -z "${WA_ARTIFACT_LANED:-}" ]; then
  WA_ARTIFACT_LANED=1 exec bash "$(dirname -- "${BASH_SOURCE[0]}")/background-lane.sh" bash "${BASH_SOURCE[0]}" --repo "$repo" build
fi
exec 9>"$items/artifact.lock"
flock -n 9 || { echo "factory-artifact: a build is running ($items/artifact.lock); it takes the newest request when it ends"; exit 0; }
newest=$(awk -F'\t' '$2 == "requested" { s = $3 } END { print s }' "$rows")
[ -n "$newest" ] || { echo "factory-artifact: nothing requested"; exit 0; }
# Older requests nobody built are superseded: a newer green tip covers what they would have shipped.
awk -F'\t' -v n="$newest" '$2 == "requested" && $3 != n { print $3 }' "$rows" | sort -u | while read -r old; do
  done_for "$old" || awk -F'\t' -v s="$old" '$3 == s && $2 == "skipped" { f = 1 } END { exit !f }' "$rows" || row skipped "$old" "superseded by ${newest:0:12}"
done
if done_for "$newest"; then echo "factory-artifact: ${newest:0:12} already has its artifact"; exit 0; fi
# THE SAME QUESTION GETS NO NEW ROW (Fable 30/11: orch-release re-covered 5ef85bb every 10 min with the same "installable:
# no", four rows in 40 min). An attempt row carries the lane's own code (this script's commit); the newest request is
# tried again only when that code changed or a request came after the last attempt.
code=$(git -C "$art_here/.." rev-parse --short=12 HEAD 2>/dev/null || echo unknown)
last=$(awk -F'\t' -v s="$newest" '$3 == s && ($2 == "built" || $2 == "covered" || $2 == "failed") { l = $0 } END { print l }' "$rows")
if [ -n "$last" ]; then
  last_at=$(printf '%s' "$last" | cut -f1)
  req_at=$(awk -F'\t' -v s="$newest" '$3 == s && $2 == "requested" { t = $1 } END { print t + 0 }' "$rows")
  case "$last" in *"; code $code") if [ "$req_at" -le "$last_at" ]; then
    echo "factory-artifact: ${newest:0:12} was tried with this code ($code) and nothing changed since: $(printf '%s' "$last" | cut -f2,4 | tr '\t' ' '); no new row"; exit 0; fi ;; esac
fi

# One stable tree pinned at the commit (warm builds; the publisher builds from a checkout whose HEAD is the commit).
tree="$items/artifact-tree"
if git -C "$tree" rev-parse --git-dir >/dev/null 2>&1; then
  git -C "$tree" checkout -q --detach --force "$newest" && git -C "$tree" clean -qfd || { row failed "$newest" "cannot move $tree"; exit 1; }
else
  rm -rf "$tree"; git -C "$repo" worktree prune
  git -C "$repo" worktree add -q --detach "$tree" "$newest" || { row failed "$newest" "cannot pin $tree"; exit 1; }
fi
log="$items/artifact-${newest:0:12}.log"
# THE BUILD'S TOOLCHAIN, from its one owner (scripts/lib/build-requirements.sh wa_build_env: cargo, zig, wasi-sdk, the
# node's tool dir - what fast.sh applies). Measured 30/11: the first build by orch-release ran with systemd's bare PATH
# and failed in 9 s with "cargo_missing: the build half needs cargo". A refusal there is a failed row naming it.
if [ -f "$art_here/lib/build-requirements.sh" ]; then
  . "$art_here/lib/build-requirements.sh"
  # In THIS shell, never in $( ): its exports are the point.
  if ! wa_build_env 2> "$log.env"; then envwhy=$(tail -1 "$log.env" | cut -c1-200); row failed "$newest" "build_env: $envwhy; code $code"; echo "factory-artifact: build environment refused: $envwhy"; exit 1; fi
  rm -f "$log.env"
fi
echo "factory-artifact: building ${newest:0:12} (log $log)"
started=$(date +%s)
# THE COMMIT'S COMPONENTS BUNDLE TOO (30/11): node-8dd2e0b44950 was published and still "NOT installable by
# download: components-910b215373ee/agent-core.wasm missing" - a node binary without the bundle its lock names is
# an artifact no node can install. WA_PUBLISH_COMPONENTS=1 (scripts/lib/landing-components-publish.sh): the bundle
# for this commit's components.lock, rebuilt from the pinned green tree and verified against the lock, created with
# --latest=false, uploading only missing assets (never --clobber). Victor authorised components bundles per landing;
# the release lane is where a commit is published now.
export WA_PUBLISH_COMPONENTS=1
if [ -n "${WA_ARTIFACT_PUBLISH:-}" ]; then $WA_ARTIFACT_PUBLISH "$tree" "$newest" > "$log" 2>&1; rc=$?
else
  ( cd "$tree" && bash "$art_here/no-progress-watchdog.sh" --name artifact-build -- bash scripts/publish-node-binaries.sh --ensure --publish --target aarch64-unknown-linux-gnu --target x86_64-unknown-linux-gnu \
      --commit "$newest" --target-dir "${WA_ARTIFACT_TARGET_DIR:-$HOME/.wasm-agent/build/target/publish-node}" ) > "$log" 2>&1; rc=$?
fi
secs=$(( $(date +%s) - started ))
tag=$(sed -n 's/.*publish-node-binaries ok: \([^ ]*\).*/\1/p' "$log" | tail -1)
# INSTALLABLE BY DOWNLOAD, from the publisher's own completeness line (scripts/lib/release-completeness.sh via
# landing-components-publish.sh: "installable-by-download: <sha12> is NOT installable by download: <asset> missing").
# Anything but a plain yes is a no with its why, and done_for builds it again (Fable 30/11).
verdict() {
  # ONE SOURCE (2026-12-03): the completeness CHECK answers this, never the publisher log text - measured,
  # artifacts.tsv said "installable by download: yes" for node-7507789279a6 while the check said the
  # manifest was missing. The log line stays where it was: what the publisher CLAIMED, not what is true.
  inst="$(completeness_of "$tree" "$newest" | sed 's/^no (/NOT installable by download: /; s/)$//; s/^yes$/complete/')"
  # On a re-ask the publisher's line is the old answer: ask the release itself.
  if [ "$tries" -gt 0 ] && [ -f "$tree/scripts/check-release-complete.sh" ]; then
    inst_out=$(bash "$tree/scripts/check-release-complete.sh" "$newest" 2>&1) && inst="complete node-${newest:0:12}" \
      || { inst=$(printf '%s\n' "$inst_out" | grep 'NOT installable' | tail -1); [ -n "$inst" ] || inst=$(printf '%s\n' "$inst_out" | tail -1); }
  fi
  # A COVERED COMMIT INSTALLS FROM ITS COVERING RELEASE (deploy.sh takes it): the publisher's completeness line asks for
  # node-<this sha12>, which a covered commit never has (measured 30/11: 5ef85bb "NOT installable: node-5ef85bbf522e.manifest
  # missing" while node-8dd2e0b44950 covered it). So ask the covering release's completeness, and - when components.lock
  # moved since that commit - whether THIS commit's bundle is published.
  covering=$(sed -n 's/.*publish-node-binaries: covered: .*(source_commit \([0-9a-f]\{40\}\).*/\1/p' "$log" | tail -1)
  if [ "$rc" = 0 ] && [ -n "$covering" ] && [ -f "$tree/scripts/check-release-complete.sh" ]; then
    # BY ITS EXIT STATUS (30/11): a complete release's LAST line is "check-release-complete: installable by download:
    # <sha12>", so reading `tail -1` for "complete" called every covered commit not installable.
    inst_out=$(bash "$tree/scripts/check-release-complete.sh" "$covering" 2>&1); crc=$?
    if [ "$crc" = 0 ]; then inst="complete (covering release of ${covering:0:12})"
    else inst=$(printf '%s\n' "$inst_out" | grep 'NOT installable' | tail -1); [ -n "$inst" ] || inst=$(printf '%s\n' "$inst_out" | tail -1); fi
    case "$inst" in
      "complete "*)
        if ! git -C "$tree" diff --quiet "$covering" "$newest" -- components.lock 2>/dev/null; then
          comp=$(bash "$tree/scripts/check-release-complete.sh" "$newest" --components 2>&1 | tail -1)
          case "$comp" in components=published*) ;; *) inst="${newest:0:12} is NOT installable by download: its components bundle (${comp#*note=})" ;; esac
        fi ;;
    esac
  fi
    case "$inst" in
    *"NOT installable"*) installable="installable by download: no (${inst##*by download: })" ;;
    "complete "*) installable="installable by download: yes" ;;   # "complete node-<sha12> and <bundle> answer 200 for every asset"
    *) installable="installable by download: no (${inst:-the publisher did not answer})" ;;
  esac
}
tries=0
verdict
# A "NO" SECONDS AFTER THE UPLOAD IS ASKED AGAIN (30/11): 4fae07d5's bundle was uploaded and the same minute's check said
# "components-910b215373ee/agent-core.wasm missing"; a minute later every asset answered 200. The row is written once
# and never retried for the same code and request, so the verdict waits out the download host's lag first.
while [ "$rc" = 0 ] && [ "${installable#installable by download: }" != yes ] && [ "$tries" -lt "${WA_ARTIFACT_RECHECKS:-4}" ]; do
  tries=$((tries + 1)); sleep "${WA_ARTIFACT_RECHECK_S:-20}"; verdict
done
[ "$tries" -gt 0 ] && echo "factory-artifact: installability asked $((tries + 1)) times: ${installable}"
if [ "$rc" = 0 ] && grep -q 'publish-node-binaries: covered:' "$log"; then row covered "$newest" "${tag:-covered} in ${secs}s; $installable; code $code"; echo "factory-artifact: ${newest:0:12} covered (${tag:-}); $installable"
elif [ "$rc" = 0 ]; then row built "$newest" "${tag:-node-${newest:0:12}} in ${secs}s; $installable; code $code"; echo "factory-artifact: ${newest:0:12} built and published as ${tag:-node-${newest:0:12}}; $installable"
else why=$(grep -v '^\s*$' "$log" | tail -1 | cut -c1-200); row failed "$newest" "exit $rc: $why; code $code"; echo "factory-artifact: ${newest:0:12} FAILED: $why"; exit 1; fi

#!/usr/bin/env bash
# Publish the PUBLIC Linux bundle channel for one commit: build the bundles, sign them, upload them, and write
# the index entry `scripts/install.sh` -> `scripts/linux/bootstrap.sh` install from.
#
# WHY (Fable, 22/11). The public installer reads `releases/index-linux.json`, and `wa factory release` published
# only `node-<sha12>` releases. Measured 22/11: six node releases cut that day, the channel's newest x86_64
# entry 23 days old (`v0.1.0-alpha.13` at `d80d86bd`, 30/10), and the fresh-install proof died with
# `core_lib_unreachable` (404 on `scripts/lib/release-signing.sh` at that commit). A machine with no node
# installs from the INDEX; an existing node updates from a `node-<sha12>` release. Two channels, and only one
# of them was being published.
#
# THE TAG: `v<version>` - `v0.1.0`, then `v0.1.1`, one release per cut, from the tree's ONE version owner (the
# `VERSION` file, which `wa factory release` writes). It used to be `wa-linux-<sha12>`, one tag per commit, and the
# channel was a third numbering beside the product's (Victor, 22/11: "make v0.1.0 be reflected into the entrance
# ... each release we add v0.1.0 then v0.1.1"). Deliberately NOT the `node-<sha12>` release: that one's
# SHA256SUMS + SHA256SUMS.sig are the node binaries' own trust root (scripts/publish-node-binaries.sh), and a
# second SHA256SUMS uploaded into it would silently re-point every node's verification at other bytes.
#
# TRUST, unchanged and checked in this order: the index entry pins sha256(bundle.manifest) and the archive's
# size; the manifest pins sha256(files.sha256); files.sha256 pins every member; the release's signed
# SHA256SUMS names the archive. `scripts/linux/bootstrap.sh` verifies all of it before it installs anything,
# and this script proves the same chain over the bytes it is about to upload - including the signature, which
# is made by wa-vault's `release-signing` key and verified here against the keys this tree trusts.
#
# WHAT IT DOES NOT DO: commit or push `releases/index-linux.json`. The index is the trust root and it is a
# commit on `main`; the caller that owns a checkout and a credential (`wa factory release`'s linux step) commits
# exactly that one path and reads it back. A script that also pushed main would be a second, unreviewed way to
# move the source of truth.
#
# Usage: bash scripts/publish-linux-channel.sh [--commit SHA] [--tree DIR] [--tag TAG]
#                                             [--targets "T T"] [--out DIR] [--index FILE]
#                                             [--reason TEXT] [--check] [--no-publish]
#   --commit SHA     the source commit (default HEAD; must be the checked-out HEAD, on origin/main unless the
#                    tree is a fixture - release-linux.sh enforces that per target)
#   --tree DIR       the checkout to build from (default: this script's repository)
#   --tag TAG        the release tag (default v<the tree's VERSION>, e.g. v0.1.0)
#   --targets "T"    the triples to publish (default: x86_64-unknown-linux-musl aarch64-unknown-linux-musl)
#   --out DIR        the build/channel directory (default <tree>/build/linux-channel)
#   --index FILE     the index to write (default <tree>/releases/index-linux.json)
#   --reason TEXT    recorded in the release notes
#   --check          print what would be built and published; build nothing, upload nothing
#   --no-publish     build and sign the bundles, then stop: no gh, no index write, no upload (a proof run)
#   --build-only     build the bundles and write SHA256SUMS, then stop UNSIGNED - for a run whose signer is
#                    another node (`wa factory release --signer <node>`): that node signs, then --upload-only finishes
#   --upload-only    do not build: verify the signed sums this directory already holds, upload, write the entry
#                    (the second half of a deferred signature; it refuses an unsigned directory)
#   --latest-client  include the Windows x64 client and verify the complete cut before promoting Latest
#   --verify-components-only  check the released component set without building or publishing (factory reuse)
#   --ensure-components-only  repair missing component assets, then prove downloads before node publication
#
# Exit codes: 0 published (or built, with --no-publish); 1 a named refusal, printed as `linux-channel: <name>`.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
REPO="Magaav/wasm-agent"
commit=; tree="$ROOT"; tag=; targets=; out=; index=; reason=; check=0; publish=1; build_only=0; upload_only=0; components_only=0; latest_client=0; binaries=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --commit)  [ "$#" -ge 2 ] || { echo 'linux-channel: commit_value_required' >&2; exit 1; }; commit=$2; shift 2 ;;
    --tree)    [ "$#" -ge 2 ] || { echo 'linux-channel: tree_value_required' >&2; exit 1; }; tree=$2; shift 2 ;;
    --tag)     [ "$#" -ge 2 ] || { echo 'linux-channel: tag_value_required' >&2; exit 1; }; tag=$2; shift 2 ;;
    --targets) [ "$#" -ge 2 ] || { echo 'linux-channel: targets_value_required' >&2; exit 1; }; targets=$2; shift 2 ;;
    --out)     [ "$#" -ge 2 ] || { echo 'linux-channel: out_value_required' >&2; exit 1; }; out=$2; shift 2 ;;
    --index)   [ "$#" -ge 2 ] || { echo 'linux-channel: index_value_required' >&2; exit 1; }; index=$2; shift 2 ;;
    --reason)  [ "$#" -ge 2 ] || { echo 'linux-channel: reason_value_required' >&2; exit 1; }; reason=$2; shift 2 ;;
    --check)   check=1; shift ;;
    --binaries) [ "$#" -ge 2 ] || { echo 'linux-channel: binaries_value_required' >&2; exit 1; }; binaries=$2; shift 2 ;;
    --no-publish) publish=0; shift ;;
    --build-only) build_only=1; shift ;;
    --upload-only) upload_only=1; shift ;;
    --latest-client) latest_client=1; shift ;;
    --verify-components-only|--ensure-components-only)
      [ "$components_only" = 0 ] || { echo 'linux-channel: modes_conflict: choose one component mode' >&2; exit 1; }
      components_only=$1; shift ;;
    -h|--help) sed -n '2,49p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "linux-channel: unknown_option: $1" >&2; exit 1 ;;
  esac
done

[ "$upload_only" = 1 ] && [ "$publish" = 0 ] && { echo 'linux-channel: modes_conflict: --upload-only requires publication' >&2; exit 1; }
[ "$build_only" = 1 ] && [ "$upload_only" = 1 ] && { echo 'linux-channel: modes_conflict: --build-only and --upload-only are two halves of one run; pick the half that is missing' >&2; exit 1; }

say()  { printf 'linux-channel: %s\n' "$*" >&2; }
fail() { printf 'linux-channel: %s\n' "$*" >&2; exit 1; }

[ "$(uname -s 2>/dev/null || echo unknown)" = Linux ] || fail "not_linux: $(uname -s 2>/dev/null || echo unknown); the bundle is built on Linux (scripts/release-linux.sh)"
command -v git >/dev/null 2>&1 || fail 'git_missing: this script reads the commit it publishes with git'
command -v sha256sum >/dev/null 2>&1 || fail 'sha256sum_missing: the trust chain is sha256 over the bytes uploaded'
[ -d "$tree/.git" ] || [ -f "$tree/.git" ] || fail "tree_not_a_checkout: $tree"

head_sha=$(git -C "$tree" rev-parse HEAD 2>/dev/null) || fail "tree_not_a_checkout: git rev-parse HEAD failed in $tree"
commit=${commit:-$head_sha}
commit=$(git -C "$tree" rev-parse --verify -q "$commit^{commit}") || fail "commit_unknown: $commit is not a commit of $tree"
[ "$commit" = "$head_sha" ] || fail "commit_not_checked_out: build the channel from a checkout of $commit (HEAD is $head_sha)"
[ -z "$(git -C "$tree" status --porcelain --untracked-files=no)" ] || fail 'source_dirty: commit before publishing a channel entry: the entry is the trust root for the bytes this tree would build'
short=$(printf '%.12s' "$commit")

verify_components() {
  command -v gh >/dev/null 2>&1 || fail 'gh_missing: component verification requires the GitHub CLI'
  . "$ROOT/scripts/lib/release-completeness.sh" || fail 'release_completeness_lib_missing'
  wa_release_verify_components "$tree" "$commit" "$REPO" \
    || fail 'component_release_incomplete: released components could not be verified'
}

# A cold cut can move components.lock even when the previous *installed* node
# already had those bytes. A successful readback is the fast path. Only the
# existing no-clobber publisher may fill confirmed holes; an unknown is a stop.
ensure_components() (
  command -v gh >/dev/null 2>&1 || fail 'gh_missing: cannot verify public components'
  . "$ROOT/scripts/lib/release-completeness.sh" || fail 'release_completeness_lib_missing'
  OUT=$(mktemp -d "${TMPDIR:-/tmp}/wa-cut-components.XXXXXXXX") || fail 'components_stage_failed'
  trap 'rm -rf -- "$OUT"' EXIT
  local rc=0
  wa_release_verify_components "$tree" "$commit" "$REPO" "$OUT/repair" || rc=$?
  case "$rc" in
    0) exit 0 ;;
    3) ;; # only verified gaps may proceed to the independent publisher probes
    *) fail 'component_release_incomplete: corrupt or unverified assets; no repair attempted' ;;
  esac
  [ "${WA_PUBLISH_COMPONENTS:-1}" = 1 ] || fail 'component_release_incomplete: component publication disabled'
  . "$ROOT/scripts/lib/deploy-components.sh" || fail 'deploy_components_lib_missing'
  . "$ROOT/scripts/lib/landing-components-publish.sh" || fail 'component_publisher_missing'
  # Reuse the bundle built by the artifacts step if present. publish-components.sh
  # verifies this directory against the checked-out lock before any upload.
  if [ -z "${WA_COMPONENTS_BUNDLE:-}" ] && [ -n "$out" ] && [ -f "$out/components/components.lock" ]; then
    WA_COMPONENTS_BUNDLE="$out/components"
  fi
  ROOT=$tree COMMIT=$commit REPO_SLUG=$REPO
  components_step "$OUT/repair" || fail 'component_release_incomplete: could not safely resolve pinned components'
  verify_components
)

if [ "$components_only" != 0 ]; then
  if [ "$check" = 1 ]; then
    say "would verify released components for $commit"
    exit 0
  fi
  [ "$publish" = 1 ] && [ "$build_only" = 0 ] && [ "$upload_only" = 0 ] \
    || fail 'modes_conflict: component verification is a separate online check'
  if [ "$components_only" = --ensure-components-only ]; then
    ensure_components || exit 1
  else
    verify_components
  fi
  exit 0
fi

# THE VERSION IS THE TREE'S, not a second number decided here: the tag is `v` + the first line of `VERSION`.
if [ -z "$tag" ]; then
  version_source="$tree/lua/core/build_identity.lua"
  [ -f "$version_source" ] || fail "version_missing: $version_source (the one owner of the product version, M.PRODUCT_VERSION; wa factory release writes it)"
  product=$(grep -m1 'M[.]PRODUCT_VERSION' "$version_source" | sed 's/.*= *//' | tr -d '"' | tr -d ' \r')
  [ -n "$product" ] || fail "version_missing: $version_source has no M.PRODUCT_VERSION line"
  tag="v$product"
fi
case "$tag" in
  v[0-9]*.[0-9]*.[0-9]*) ;;
  *) fail "tag_invalid: '$tag' (a channel release is v<major>.<minor>.<patch>, e.g. v0.1.0)" ;;
esac

# AN ALLOW-LIST, not a rejection list: the two static triples this channel publishes, because a bundle that is
# not static musl needs a libc floor on the installing machine - the 30/10 defect that made the first published
# bundle refuse on an older Ubuntu.
targets=${targets:-"x86_64-unknown-linux-musl aarch64-unknown-linux-musl"}
for triple in $targets; do
  case "$triple" in
    x86_64-unknown-linux-musl|aarch64-unknown-linux-musl) ;;
    *) fail "target_unsupported: $triple (this channel publishes x86_64-unknown-linux-musl and aarch64-unknown-linux-musl)" ;;
  esac
done

out=${out:-$tree/build/linux-channel}
index=${index:-$tree/releases/index-linux.json}
[ -f "$index" ] || fail "index_missing: $index (the channel's trust root must exist before a release is published into it)"
[ -f "$tree/scripts/release-linux.sh" ] || fail "builder_missing: $tree/scripts/release-linux.sh"
[ -f "$tree/scripts/sign-release.sh" ] || fail "signer_missing: $tree/scripts/sign-release.sh (the release-signing key lives in wa-vault)"
[ -f "$tree/scripts/lib/release-signing.sh" ] || fail "release_signing_lib_missing: $tree/scripts/lib/release-signing.sh (the verifier is what makes the signature worth anything; without it this script cannot tell a signed set from an unsigned one)"

assets=
for triple in $targets; do
  case "$triple" in x86_64-*) arch=x64 ;; *) arch=arm64 ;; esac
  name="wa-linux-$arch-musl-$short"
  assets="$assets $name.tar.gz"
done
assets=${assets# }

# THE CREDENTIAL IS ASKED FOR BEFORE THE BUILD, not after it: a cut that spent the bundle build and then found
# gh signed out is the 19/11 defect (gh installed, its token unreadable in a unit) paid for twice.
if [ "$publish" = 1 ] && [ "$build_only" = 0 ]; then
  command -v gh >/dev/null 2>&1 || fail 'gh_missing: install the GitHub CLI (gh auth status must answer for the account that owns the release)'
  gh auth status >/dev/null 2>&1 || fail 'publish_needs_credentials: gh here is missing or signed out (gh reads its token from the desktop keyring; a systemd user unit has no session bus to unlock it), so nothing was built and nothing was uploaded; run the cut from a desktop shell, or build with --no-publish and upload by hand'
fi

if [ "$check" = 1 ]; then
  say "would build   $commit ($targets) with scripts/release-linux.sh, one bundle per target"
  say "would sign    SHA256SUMS over $assets with scripts/sign-release.sh (wa-vault's release-signing key)"
  if [ "$publish" = 1 ]; then
    say "would publish $REPO release $tag (pre-release when created) with $assets SHA256SUMS SHA256SUMS.sig"
    say "would write   one entry per target into $index (not committed here)"
  else
    say 'would stop after signing (--no-publish: no gh, no index write)'
  fi
  exit 0
fi

mkdir -p "$out" || fail "out_unwritable: $out"
out=$(CDPATH= cd -- "$out" && pwd) || fail "out_unwritable: $out (cannot resolve it to an absolute path)"
paths=()
for asset in $assets; do paths+=("$out/$asset"); done
sums="$out/SHA256SUMS"
rows=; installer_sha=

# <none> -> one row per target, read from the bundle in --out. A row is the index entry minus the fields the tag
# supplies, and it is read from the BUNDLE (never from the build's output): --upload-only trusts only bytes it can
# measure, and a bundle that records another commit, another triple or local_only=1 never becomes an entry.
collect_rows() {
  rows=; installer_sha=
  for triple in $targets; do
    case "$triple" in x86_64-*) arch=x64 ;; *) arch=arm64 ;; esac
    name="wa-linux-$arch-musl-$short"; asset="$name.tar.gz"; stage="$out/$name"
    [ -f "$stage/bundle.manifest" ] || fail "bundle_incomplete: $stage/bundle.manifest is missing (build it first: --build-only)"
    [ -f "$out/$asset" ] || fail "bundle_incomplete: $out/$asset is missing (build it first: --build-only)"
    mval() { sed -n "s/^$1=//p" "$stage/bundle.manifest" | head -1; }
    [ "$(mval source_commit)" = "$commit" ] || fail "commit_mismatch: the bundle records $(mval source_commit), not $commit"
    [ "$(mval target_triple)" = "$triple" ] || fail "target_mismatch: the bundle records $(mval target_triple), not $triple"
    [ "$(mval local_only)" = 0 ] || fail "local_bundle: the bundle was built with --local (a test artefact) and is not publishable"
    manifest_sha=$(sha256sum "$stage/bundle.manifest" | cut -d' ' -f1)
    size=$(wc -c < "$out/$asset" | tr -d ' ')
    [ -n "$manifest_sha" ] && [ -n "$size" ] || fail "bundle_unmeasurable: $out/$asset"
    if [ -f "$stage/scripts/linux/bootstrap.sh" ]; then
      installer_sha=$(sha256sum "$stage/scripts/linux/bootstrap.sh" | cut -d' ' -f1)
    fi
    rows="${rows}$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s' "$triple" "$(mval arch)" "$manifest_sha" "$asset" "$size" "$(mval node_version)" "$(mval built_utc)")"$'\n'
    say "bundle  $out/$asset ($size bytes, manifest sha256 $manifest_sha)"
  done
}

build_channel() {
  for triple in $targets; do
    case "$triple" in x86_64-*) arch=x64 ;; *) arch=arm64 ;; esac
    log="$out/build-$arch.log"
    say "building $triple -> wa-linux-$arch-musl-$short.tar.gz"
    # --binaries: the node release already built these bytes (one build per architecture, 04/12); package them.
    if ! bash "$tree/scripts/release-linux.sh" --commit "$commit" --out "$out" --target "$triple" ${binaries:+--binaries "$binaries"} > "$log" 2>&1; then
      tail -20 "$log" >&2
      fail "build_failed: scripts/release-linux.sh --target $triple (log $log)"
    fi
  done
  collect_rows
}

# <none> -> one SHA256SUMS over the archives, unsigned. A release can be revisited (a second target later, a
# rerun after a stop): the rows already published stay, and only the rows for the archives about to be uploaded
# are replaced - the rule scripts/release-linux.sh uses.
write_sums() {
  local sums_new="$out/.SHA256SUMS.$$"
  : > "$sums_new" || fail "sums_unwritable: $sums_new"
  if [ "$publish" = 1 ] && command -v gh >/dev/null 2>&1 && gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    mkdir -p "$out/sums-prev"
    gh release download "$tag" --repo "$REPO" --pattern SHA256SUMS --dir "$out/sums-prev" >/dev/null 2>&1 || true
    if [ -s "$out/sums-prev/SHA256SUMS" ]; then
      grep -v -F -f <(for asset in $assets; do printf ' %s\n' "$asset"; done) "$out/sums-prev/SHA256SUMS" >> "$sums_new" 2>/dev/null || true
    fi
    rm -rf "$out/sums-prev"
  fi
  for asset in $assets; do
    ( cd "$out" && sha256sum "$asset" ) >> "$sums_new" || { rm -f "$sums_new"; fail "checksums_failed: sha256sum $asset"; }
  done
  LC_ALL=C sort -k2 "$sums_new" > "$sums" && rm -f "$sums_new" || fail 'checksums_failed: could not write SHA256SUMS'
  say "checksums $sums ($(wc -l < "$sums" | tr -d ' ') asset(s))"
}

verify_sums() {
  [ -f "$sums" ] || fail "sums_missing: $sums (build it first: --build-only)"
  [ -f "$sums.sig" ] || fail "release_not_signed: $sums.sig is missing: sign the sums where the vault answers (scripts/sign-release.sh), then --upload-only - a release without a signature is not installable and is never published"
  ( cd "$tree" && . scripts/lib/release-signing.sh && wa_release_verify_sums "$out" ) \
    || fail "release_key_not_trusted: the signature beside $sums does not verify against the keys $tree (and this node) trust; a machine installing from this entry would refuse it"
  say "signature $sums.sig ($(sed -n 's/^key //p' "$sums.sig"))"
}

sign_sums() {
  ( cd "$tree" && bash scripts/sign-release.sh "$sums" "$sums.sig" ) \
    || fail 'release_not_signed: the sums were not signed by wa-vault, so no channel entry may name these bytes (WA_VAULT_ADMIN_URL/WA_VAULT_ADMIN_TOKEN where the vault reads them; or --build-only, sign where the vault answers, then --upload-only)'
  verify_sums
}

upload_and_index() (
  command -v gh >/dev/null 2>&1 || fail 'gh_missing: install the GitHub CLI (asked before the build; gh disappeared since)'
  command -v node >/dev/null 2>&1 || fail 'node_missing: asset validation and index writing require node'
  # The builder never receives --publish. Gate here, including clobber/resume
  # and the upload half of a deferred signature, before any remote mutation.
  verify_components
  local stage notes listing expected file current_latest= resolved= latest_err= decision= receipt= kind= version= hash= candidate=
  local -a client=()
  if [ "$latest_client" = 1 ]; then
    . "$ROOT/scripts/lib/release-latest.sh" || fail 'release_latest_lib_missing'
    wa_release_full_tag "$tag" || fail "tag_invalid: Latest client requires a full version ($tag)"
    # Same commit/version cache key as the managed Windows step; this invocation never touches rendezvous.
    version="${tag#v}-$short"
    receipt=$(bash "$tree/scripts/publish-windows.sh" --tree "$tree" --commit "$commit" --version "$version" --build-only) \
      || fail 'windows_client_build_failed: could not obtain the Windows package'
    IFS=$'\t' read -r kind resolved version hash candidate <<< "$receipt"
    [ "$kind" = windows-channel ] && [ "$resolved" = built ] && [ "$version" = "${tag#v}-$short" ] && [ -f "$candidate" ] \
      || fail 'windows_client_build_failed: missing build receipt or archive'
    stage=$(mktemp -d "$out/.latest-client.XXXXXXXX") || fail 'windows_client_stage_failed: cannot create scratch directory'
    trap 'rm -rf -- "$stage"' EXIT
    python3 "$tree/scripts/stage-windows-client.py" "$candidate" "$commit" "$stage/assets" \
      || fail 'windows_client_stage_failed: candidate did not verify'
    client=("$stage/assets/install-windows.ps1" "$stage/assets/wa-windows-x64.zip" "$stage/assets/wa-windows-x64.zip.sha256")
    latest_err="$stage/latest.err"
    if current_latest=$(gh api "repos/$REPO/releases/latest" --jq '.tag_name' 2>"$latest_err"); then
      [ -n "$current_latest" ] || fail 'latest_unknown: GitHub returned no Latest tag'
    elif grep -Eq 'HTTP 404|\(404\)' "$latest_err"; then
      current_latest=none
    else
      fail "latest_unknown: $(cat "$latest_err")"
    fi
  fi
  notes="Linux prebuilt node bundle(s) for the public installer channel, source commit $commit.
Install a node on a fresh Linux machine - one command, no checkout and no toolchain:
  curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/install.sh | sh
The same command updates it. Verification: the signed SHA256SUMS beside these assets, and inside the bundle
bundle.manifest -> files.sha256 -> every member, which the installer checks before it installs anything.
reason: ${reason:-none stated}"
  if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    if [ "$latest_client" = 1 ]; then
      resolved=$(gh api "repos/$REPO/commits/$tag" --jq '.sha') && [ "$resolved" = "$commit" ] \
        || fail "release_commit_mismatch: $tag does not resolve to $commit"
    fi
    # Never clobber the assets clients already see on Latest; verify them on a retry instead.
    if [ "$current_latest" != "$tag" ]; then
      gh release upload "$tag" "${paths[@]}" "$sums" "$sums.sig" "${client[@]}" --repo "$REPO" --clobber || fail "publish_failed: gh release upload $tag"
    fi
  else
    gh release create "$tag" "${paths[@]}" "$sums" "$sums.sig" "${client[@]}" --repo "$REPO" --target "$commit" --title "$tag" --notes "$notes" --prerelease \
      || fail "publish_failed: gh release create $tag"
  fi
  # THE EFFECT, NOT THE COMMAND: ask the release what it carries and hold it to the bytes measured here.
  listing=$(gh release view "$tag" --repo "$REPO" --json assets 2>/dev/null) || fail "publish_not_readback: gh release view $tag answered nothing after the upload"
  expected=$(printf '%s' "$rows" | cut -f4,5; for file in "$sums" "$sums.sig" "${client[@]}"; do
    printf '%s\t%s\n' "${file##*/}" "$(wc -c < "$file")"
  done)
  printf '%s' "$listing" | node -e '
const fs = require("fs");
const {assets} = JSON.parse(fs.readFileSync(0, "utf8"));
if (!Array.isArray(assets)) throw new Error("missing assets array");
for (const row of process.argv[1].split("\n")) {
  const [name, bytes] = row.split("\t");
  const matches = assets.filter(asset => asset?.name === name);
  if (matches.length !== 1 || !Number.isSafeInteger(matches[0].size) || matches[0].size !== Number(bytes)) {
    console.error(`${name}: expected one asset of ${bytes} bytes; found sizes ${JSON.stringify(matches.map(a => a.size))}`);
    process.exitCode = 1;
  }
}
' "$expected" || fail "publish_not_readback: $tag assets do not match the local files; index unchanged"
  if [ "$latest_client" = 1 ]; then
    # The release asset API exposes the digest (unlike gh release view's asset fields).
    resolved=$(gh api "repos/$REPO/commits/$tag" --jq '.sha') && [ "$resolved" = "$commit" ] \
      || fail "release_commit_mismatch: $tag does not resolve to $commit"
    listing=$(gh api "repos/$REPO/releases/tags/$tag") || fail "publish_not_readback: cannot read asset digests for $tag"
    for file in "${paths[@]}" "$sums" "$sums.sig" "${client[@]}"; do
      hash=$(sha256sum "$file") || fail "checksums_failed: $file"
      printf '%s' "$listing" | node -e '
const {assets} = JSON.parse(require("fs").readFileSync(0, "utf8"));
const [name, digest] = process.argv.slice(1);
const matches = assets.filter(asset => asset.name === name);
if (matches.length !== 1 || matches[0].digest !== `sha256:${digest}`) process.exit(1);
' "${file##*/}" "${hash%% *}" || fail "publish_not_readback: digest mismatch or missing asset ${file##*/}"
    done

  fi
  say "published https://github.com/$REPO/releases/download/$tag"

  # ---- the index entry: one write for the whole cut --------------------------------------------------------
  local index_file="$index"
  node - "$index_file" "$commit" "$short" "$tag" "$REPO" "${installer_sha:-}" "$rows" <<'JS' || fail "index_update_failed: $index_file"
const fs = require('fs');
const [file, commit, short, tag, repo, installer, rows] = process.argv.slice(2);
const doc = JSON.parse(fs.readFileSync(file, 'utf8'));
if (doc.schema !== 'wasm-agent-linux-release-index' || doc.schema_version !== 1) {
  console.error('linux-channel: index_invalid: ' + file + ' is not schema wasm-agent-linux-release-index v1');
  process.exit(1);
}
const entries = [];
for (const line of String(rows).split('\n')) {
  if (!line.trim()) continue;
  const [target, arch, manifest, asset, size, nodeVersion, built] = line.split('\t');
  const entry = { tag, commit, commit_short: short, target, arch, manifest_sha256: manifest,
    url: 'https://github.com/' + repo + '/releases/download/' + tag + '/' + asset,
    size: Number(size), node_version: nodeVersion, built_utc: built };
  if (installer) entry.installer_sha256 = installer;
  entries.push(entry);
}
if (entries.length === 0) { console.error('linux-channel: index_update_empty: no entry to write'); process.exit(1); }
const kept = (doc.releases || []).filter((r) => !entries.some((e) => e.commit === r.commit && e.target === r.target));
doc.releases = [...entries, ...kept];
doc.generated_utc = entries[entries.length - 1].built_utc;
fs.writeFileSync(file, JSON.stringify(doc, null, 2) + '\n');
console.log('linux-channel: index ' + file + ' (' + doc.releases.length + ' entries)');
JS

  # ---- the channel has to be as new as the release it was cut with -----------------------------------------
  local fresh_out fresh_rc
  fresh_out=$(bash "$tree/scripts/check-linux-channel-fresh.sh" --index "$index_file" --repo "$tree" 2>&1)
  fresh_rc=$?
  say "$(printf '%s' "$fresh_out" | head -1)"
  case "$fresh_rc" in
    0) ;;
    1) fail "index_stale: $(printf '%s' "$fresh_out" | head -1)" ;;
    *) fail "index_freshness_unknown: the channel could not be judged: $(printf '%s' "$fresh_out" | head -1)" ;;
  esac
  if [ "$latest_client" = 1 ]; then
    # Exact names and digests for all requested assets are proven above. Keep the shared version policy.
    decision=$(wa_release_latest_decision "$tag" "$current_latest" "$targets" "$(printf '%s\n' "$expected" | cut -f1)")
    case "$decision" in
      take*) gh release edit "$tag" --repo "$REPO" --prerelease=false --latest || fail "latest_failed: $tag" ;;
      skip:not_newer*) ;;
      *) fail "latest_refused: $decision" ;;
    esac
    say "latest: $decision"
  fi
  say "tag      $tag"
  say "index    $index_file (not committed here: the index is the trust root and a commit on main)"
)

if [ "$upload_only" = 1 ]; then
  collect_rows
  verify_sums
  upload_and_index || exit 1
  say 'done'
  exit 0
fi

build_channel
write_sums
if [ "$build_only" = 1 ]; then
  say "built, sums written, NOT signed (--build-only): $sums"
  say 'next: sign it where the vault answers, then --upload-only'
  exit 0
fi
sign_sums
if [ "$publish" = 0 ]; then
  say "built and signed, not published (--no-publish): $out"
  say "channel  $targets"
  exit 0
fi
upload_and_index || exit 1
say 'done'

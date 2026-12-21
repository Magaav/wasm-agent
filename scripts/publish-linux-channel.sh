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
windows_assets='install-windows.ps1 wa-windows-x64.zip wa-windows-x64.zip.sha256'
if [ "$latest_client" = 1 ]; then
  . "$ROOT/scripts/lib/release-latest.sh" || fail 'release_latest_lib_missing'
  wa_release_full_tag "$tag" && [[ "$tag" != *$'\n'* ]] || fail "tag_invalid: Latest client requires a full version ($tag)"
  [ -n "$assets" ] && [ "$(printf '%s\n' $assets | sort | uniq -d)" = '' ] || fail 'targets_invalid: missing or repeated target'
  version="${tag#v}-$short"
  assets="$assets $windows_assets"
fi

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
rows=; installer_sha=; verified_cut=

# The routed signer receives only SHA256SUMS. Keep the finished client beside
# the Linux bundles for --upload-only; never consult the build cache again.
stage_client() (
  local stage asset
  stage=$(mktemp -d "$out/.latest-client.XXXXXXXX") || fail 'windows_client_stage_failed: cannot create scratch directory'
  trap 'rm -rf -- "$stage"' EXIT
  bash "$tree/scripts/publish-windows.sh" --tree "$tree" --commit "$commit" --version "$version" --build-only > "$stage/receipt" \
    || fail 'windows_client_build_failed: could not obtain the Windows package'
  python3 "$tree/scripts/stage-windows-client.py" --version "$version" "$stage/receipt" "$commit" "$stage/assets" \
    || fail 'windows_client_stage_failed: candidate did not verify'
  for asset in $windows_assets; do
    mv -fT -- "$stage/assets/$asset" "$out/$asset" || fail "windows_client_stage_failed: $asset"
  done
)

verify_cut() {
  local asset
  for asset in $assets SHA256SUMS; do
    [ -s "$out/$asset" ] && [ -f "$out/$asset" ] && [ ! -L "$out/$asset" ] || fail "signed_asset_invalid: $asset"
  done
  # Exact canonical rows, not a first-match lookup or a check of whatever
  # subset the file happens to list. Includes both the ZIP and its sidecar.
  ( cd "$out" && sha256sum -- $assets ) | LC_ALL=C sort -k2 | cmp -s - "$sums" \
    || fail 'signed_assets_mismatch: expected exactly the requested Linux and Windows files'
  git -C "$tree" cat-file --filters "$commit:scripts/install-windows.ps1" | cmp -s - "$out/install-windows.ps1" \
    || fail 'installer_mismatch: expected the release commit installer'
  python3 "$tree/scripts/stage-windows-client.py" --check --version "$version" "$commit" "$out" \
    || fail 'windows_client_invalid: wrong client version, archive or checksum'
}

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
    if [ "$latest_client" = 1 ]; then
      # Index the manifest actually shipped, not a swapped staging directory.
      tar -xOzf "$out/$asset" "$name/bundle.manifest" | cmp -s - "$stage/bundle.manifest" \
        || fail "bundle_mismatch: manifest differs from $asset"
    fi
    mval() { sed -n "s/^$1=//p" "$stage/bundle.manifest"; }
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

# Linux-only accumulation must not become a way to sign unmeasured client
# rows, or to finish a combined deferred cut without its verification gate.
refuse_client_rows() {
  if grep -Fiq -e install-windows.ps1 -e wa-windows-x64.zip "$1"; then
    fail 'client_mode_required: Windows rows require --latest-client'
  else
    [ "$?" = 1 ] || fail 'checksums_failed: cannot inspect previous rows'
  fi
}

# <none> -> one SHA256SUMS over the archives, unsigned. A release can be revisited (a second target later, a
# rerun after a stop): the rows already published stay, and only the rows for the archives about to be uploaded
# are replaced - the rule scripts/release-linux.sh uses.
write_sums() (
  local sums_new previous=
  sums_new=$(mktemp "$out/.SHA256SUMS.XXXXXXXX") || fail 'sums_unwritable: cannot create sums'
  trap 'rm -f -- "$sums_new"; if [ -n "$previous" ]; then rm -rf -- "$previous"; fi' EXIT
  # Latest is a closed set. Never sign rows imported from the network.
  if [ "$latest_client" = 0 ] && [ "$publish" = 1 ] && command -v gh >/dev/null 2>&1 && gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    previous=$(mktemp -d "$out/.sums-prev.XXXXXXXX") || fail 'sums_unwritable: cannot stage previous rows'
    gh release download "$tag" --repo "$REPO" --pattern SHA256SUMS --dir "$previous" >/dev/null 2>&1 || true
    if [ -s "$previous/SHA256SUMS" ]; then
      refuse_client_rows "$previous/SHA256SUMS"
      grep -v -F -f <(for asset in $assets; do printf ' %s\n' "$asset"; done) "$previous/SHA256SUMS" >> "$sums_new" 2>/dev/null || true
    fi
  fi
  for asset in $assets; do
    ( cd "$out" && sha256sum "$asset" ) >> "$sums_new" || { rm -f "$sums_new"; fail "checksums_failed: sha256sum $asset"; }
  done
  LC_ALL=C sort -k2 -o "$sums_new" "$sums_new" && mv -fT "$sums_new" "$sums" || fail 'checksums_failed: could not write SHA256SUMS'
  say "checksums $sums ($(wc -l < "$sums" | tr -d ' ') asset(s))"
)

cut_identity() ( cd "$out" && sha256sum SHA256SUMS SHA256SUMS.sig; )

verify_sums() {
  [ -f "$sums" ] || fail "sums_missing: $sums (build it first: --build-only)"
  [ -f "$sums.sig" ] || fail "release_not_signed: $sums.sig is missing: sign the sums where the vault answers (scripts/sign-release.sh), then --upload-only - a release without a signature is not installable and is never published"
  if [ "$latest_client" = 1 ]; then
    # Reject ambiguous envelopes even if a verifier would take the last key.
    # Trust, algorithm and signature verification still belong to the library.
    [ ! -L "$sums.sig" ] && LC_ALL=C awk '
      $1 == "key" || $1 == "alg" || $1 == "sha256" || $1 == "sig" { if (++seen[$1] > 1) exit 1 }
    ' "$sums.sig" || fail 'signature_invalid: indirect or ambiguous signature'
  fi
  ( cd "$tree" && . scripts/lib/release-signing.sh && wa_release_verify_sums "$out" ) \
    || fail "release_key_not_trusted: the signature beside $sums does not verify against the keys $tree (and this node) trust; a machine installing from this entry would refuse it"
  if [ "$latest_client" = 1 ]; then
    verify_cut
    local identity
    identity=$(cut_identity) || fail 'checksums_failed: cannot pin signed cut'
    [ -z "$verified_cut" ] || [ "$verified_cut" = "$identity" ] || fail 'signed_assets_mismatch: signed cut changed during verification'
    verified_cut=$identity
  else
    refuse_client_rows "$sums"
  fi
  say "signature $sums.sig ($(sed -n 's/^key //p' "$sums.sig"))"
}

sign_sums() {
  ( cd "$tree" && bash scripts/sign-release.sh "$sums" "$sums.sig" ) \
    || fail 'release_not_signed: the sums were not signed by wa-vault, so no channel entry may name these bytes (WA_VAULT_ADMIN_URL/WA_VAULT_ADMIN_TOKEN where the vault reads them; or --build-only, sign where the vault answers, then --upload-only)'
  verify_sums
}

# Only a measured 404 is absence. The CLI may also fail on auth, network or parsing.
not_found() { grep -Eq 'HTTP 404([^0-9]|$)|\(404\)' "$stage/api.err"; }

read_latest() {
  local current
  if current=$(gh api "repos/$REPO/releases/latest" --jq '.tag_name' 2>"$stage/api.err"); then
    [[ "$current" != *$'\n'* ]] && wa_release_full_tag "$current" || return 1
    printf '%s\n' "$current"
  elif not_found; then
    echo none
  else
    return 1
  fi
}

check_target() {
  local resolved
  resolved=$(gh api "repos/$REPO/commits/refs/tags/$tag" --jq '.sha') && [ "$resolved" = "$commit" ] \
    || fail "release_commit_mismatch: $tag does not resolve to $commit"
}

check_readback() {
  check_target
  gh api "repos/$REPO/releases/tags/$tag" | node -e '
const {tag_name, assets} = JSON.parse(require("fs").readFileSync(0, "utf8"));
const rows = process.argv[2].split("\n");
if (tag_name !== process.argv[1] || !Array.isArray(assets) || assets.length !== rows.length) process.exit(1);
for (const row of rows) {
  const [name, size, digest] = row.split("\t");
  const matches = assets.filter(a => a.name === name);
  if (matches.length !== 1 || matches[0].size !== Number(size) || matches[0].state !== "uploaded" ||
      matches[0].digest !== `sha256:${digest}`) process.exit(1);
}
' "$tag" "$expected" || fail "publish_not_readback: wrong tag, asset set, size or digest for $tag"
}

upload_and_index() (
  command -v gh >/dev/null 2>&1 || fail 'gh_missing: install the GitHub CLI (asked before the build; gh disappeared since)'
  command -v node >/dev/null 2>&1 || fail 'node_missing: asset validation and index writing require node'
  # The builder never receives --publish. Gate here, including clobber/resume
  # and the upload half of a deferred signature, before any remote mutation.
  verify_components
  local stage notes listing expected file current_latest= decision= exists=0 hash size
  if [ "$latest_client" = 1 ]; then
    stage=$(mktemp -d "$out/.upload.XXXXXXXX") || fail 'upload_stage_failed'
    trap 'rm -rf -- "$stage"' EXIT
    current_latest=$(read_latest) || fail 'latest_unknown: cannot determine Latest'
    if gh api "repos/$REPO/releases/tags/$tag" > /dev/null 2>"$stage/api.err"; then
      exists=1
      check_target
    else
      not_found && [ "$current_latest" != "$tag" ] || fail "release_unknown: $tag"
      # --target is ignored if a tag already exists without a release.
      if gh api "repos/$REPO/git/ref/tags/$tag" >/dev/null 2>"$stage/api.err"; then
        check_target
      else
        not_found || fail "release_unknown: cannot resolve tag $tag"
      fi
    fi
    # Private byte-for-byte snapshot, not a second build. Reverify after all
    # remote probes and pin the readback to these bytes BEFORE gh sees them.
    for file in "${paths[@]}" "$sums" "$sums.sig"; do
      [ -f "$file" ] && [ ! -L "$file" ] && cp --reflink=auto -- "$file" "$stage/" || fail "signed_asset_invalid: $file"
    done
    out=$stage; sums="$out/SHA256SUMS"; paths=()
    for file in $assets; do paths+=("$out/$file"); done
    verify_sums
  elif gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    exists=1
    # A Linux-only retry may accumulate Linux targets, but must never
    # overwrite a combined release with Linux-only sums (including deferral).
    gh release view "$tag" --repo "$REPO" --json assets | node -e '
const {assets} = JSON.parse(require("fs").readFileSync(0, "utf8"));
if (!Array.isArray(assets) || assets.some(a => typeof a.name !== "string" || process.argv.slice(1).includes(a.name))) process.exit(1);
' $windows_assets || fail 'release_not_linux_only: cannot rule out existing Windows assets'
  fi
  expected=$(for file in "${paths[@]}" "$sums" "$sums.sig"; do
    size=$(wc -c < "$file") || exit 1
    hash=$(sha256sum < "$file") || exit 1
    printf '%s\t%s\t%s\n' "${file##*/}" "$size" "${hash%% *}"
  done) || fail 'checksums_failed: cannot pin upload'
  notes="Linux prebuilt node bundle(s) for the public installer channel, source commit $commit.
Install a node on a fresh Linux machine - one command, no checkout and no toolchain:
  curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/install.sh | sh
The same command updates it. Verification: the signed SHA256SUMS beside these assets, and inside the bundle
bundle.manifest -> files.sha256 -> every member, which the installer checks before it installs anything.
reason: ${reason:-none stated}"
  if [ "$exists" = 0 ]; then
    gh release create "$tag" "${paths[@]}" "$sums" "$sums.sig" --repo "$REPO" --target "$commit" --title "$tag" --notes "$notes" --prerelease \
      || fail "publish_failed: gh release create $tag"
  elif [ "$latest_client" = 0 ]; then
    gh release upload "$tag" "${paths[@]}" "$sums" "$sums.sig" --repo "$REPO" --clobber || fail "publish_failed: gh release upload $tag"
  fi
  # A Latest retry must prove the existing release, never clobber it.
  # THE EFFECT, NOT THE COMMAND: ask the release what it carries and hold it to the bytes measured here.
  listing=$(gh release view "$tag" --repo "$REPO" --json assets 2>/dev/null) || fail "publish_not_readback: gh release view $tag answered nothing after the upload"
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
    check_readback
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
    # Refresh both the badge and target after the index freshness check.
    current_latest=$(read_latest) || fail 'latest_unknown: cannot recheck Latest'
    check_readback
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
  verify_sums
  collect_rows
  upload_and_index || exit 1
  say 'done'
  exit 0
fi

if [ "$latest_client" = 1 ]; then
  rm -f -- "$sums" "$sums.sig" || fail 'sums_unwritable: cannot clear previous signature'
fi
build_channel
if [ "$latest_client" = 1 ]; then stage_client || exit 1; fi
write_sums || exit 1
if [ "$latest_client" = 1 ]; then verify_cut; fi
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

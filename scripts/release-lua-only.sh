#!/usr/bin/env bash
# release-lua-only: IS THIS RELEASE LUA-ONLY? A decision, asked by `wa factory release` (lua/core/land.lua) when it plans
# a release. It builds, signs and publishes nothing: the cut is the one release path (Victor 04/12,
# scripts/test-one-release-path.sh), and this only tells it which of its step sets a commit needs.
#
# WHY (measured 08/12, factory-steps-1-3 item A). A release was always planned on the compiled step set: re-run
# gate, cross-build both musl targets (320-359 s), ship, publish - even when the host program was ALREADY
# published (a release records the same compiled_inputs=) and components.lock had not moved, so the only new bytes
# were the Lua tree. For such a commit the cut's own lua-scripts-only step set is enough: the signed Lua-tree
# record, no node release.
#
#   release-lua-only.sh --commit <sha> [--repo DIR]
#
# Exit 0 and one `lua_only: ...` line (a published release holds this host program; components.lock and public
# installer/release wiring unchanged), or
# `covered: ...` (a release holds this exact binary and Lua already). Exit 3 and a `not_lua_only: ...` line
# otherwise: the cut keeps the compiled set. Exit 2: a question it could not answer (the cut keeps the compiled set).
set -uo pipefail
SELF="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SELF/.." && pwd)"
REPO="" COMMIT=""
say() { printf 'release-lua-only: %s\n' "$*"; }
fail() { printf 'release-lua-only: %s\n' "$*" >&2; exit "${2:-2}"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --commit) COMMIT="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "usage: unknown argument $1" ;;
  esac
done
[ -n "$REPO" ] || REPO="$ROOT"
[ -n "$COMMIT" ] || fail 'commit_required: --commit <sha>'
COMMIT="$(git -C "$REPO" rev-parse --verify -q "${COMMIT}^{commit}")" || fail "commit_unknown: $COMMIT"
SHORT="${COMMIT:0:12}"
STARTED=$(date +%s)
. "$ROOT/scripts/lib/node-binaries.sh" || fail 'node_binaries_lib_missing'

. "$ROOT/scripts/lib/release-latest.sh" || fail 'release_latest_lib_missing'
if gap=$(wa_release_latest_client_gap "$REPO" "$COMMIT" 2>/dev/null) && [ -n "$gap" ]; then
  say "not_lua_only: $gap; the public clients must be cut"
  exit 3
fi

KEY="$(wa_node_cover_key "$REPO" "$COMMIT")" || fail "cover_key_unavailable: $KEY"
read -r _kind BINARY LUA <<<"$KEY"
[ -n "$BINARY" ] && [ -n "$LUA" ] || fail "cover_key_unreadable: $KEY"
# binary_inputs= is compiled + EMBEDDED Lua (wa_binary_inputs_digest), so it moves with every Lua edit. "Is this host
# program already published" is compiled_inputs= - the row a tree node compares (the staged-tree key).
COMPILED="$(wa_compiled_inputs_digest "$REPO" "$COMMIT" 2>/dev/null)" || COMPILED=""
[ -n "$COMPILED" ] || fail "compiled_inputs_unavailable: $SHORT has no readable compiled-inputs digest"

# One walk of the newest releases. Manifests are cached by tag (a release's manifest never changes), so a second
# ask reads no network.
CACHE="${WA_RELEASE_MANIFEST_CACHE:-${HOME}/.wasm-agent/cache/release-manifests}"
mkdir -p "$CACHE" || fail "cache_unwritable: $CACHE"
COVER_TAG="" COVER_SOURCE="" seen=0 budget="${WA_RELEASE_LUA_ONLY_SECONDS:-30}"
for tag in $(wa_node_release_list "$REPO" "${WA_RELEASE_LUA_ONLY_SCAN:-20}"); do
  [ $(( $(date +%s) - STARTED )) -lt "$budget" ] || { say "scan stopped at the ${budget}s bound after $seen release(s)"; break; }
  seen=$((seen + 1))
  manifest="$CACHE/$tag.manifest"
  if [ ! -s "$manifest" ]; then
    work="$CACHE/.fetch.$$"; rm -rf "$work"
    wa_node_fetch_asset "$REPO" "$tag" "$tag.manifest" "$work" "$(wa_node_tag_base "$tag")" >/dev/null 2>&1 \
      && [ -s "$work/$tag.manifest" ] && mv -f "$work/$tag.manifest" "$manifest"
    rm -rf "$work"
    [ -s "$manifest" ] || continue
  fi
  if [ "$(wa_node_manifest_value "$manifest" binary_inputs)" = "$BINARY" ] && [ "$(wa_node_manifest_value "$manifest" lua_inputs)" = "$LUA" ]; then
    say "covered: $tag already holds this binary and this Lua tree ($(( $(date +%s) - STARTED )) s)"
    exit 0
  fi
  if [ -z "$COVER_TAG" ] && [ "$(wa_node_manifest_value "$manifest" compiled_inputs)" = "$COMPILED" ]; then
    COVER_TAG="$tag"; COVER_SOURCE="$(wa_node_manifest_value "$manifest" source_commit)"
  fi
done
if [ -z "$COVER_TAG" ]; then
  say "not_lua_only: none of the $seen newest release(s) holds compiled_inputs=${COMPILED:0:12}, so the host program is new and must be built"
  exit 3
fi
blob() { git -C "$REPO" rev-parse -q --verify "$1:components.lock" 2>/dev/null || printf 'absent'; }
if [ -z "$COVER_SOURCE" ] || ! git -C "$REPO" cat-file -e "${COVER_SOURCE}^{commit}" 2>/dev/null; then
  say "not_lua_only: $COVER_TAG names source ${COVER_SOURCE:-none}, which this checkout cannot read, so components.lock cannot be compared"
  exit 3
fi
if [ "$(blob "$COVER_SOURCE")" != "$(blob "$COMMIT")" ]; then
  say "not_lua_only: components.lock moved since $COVER_TAG, so the components bundle is new and must be built"
  exit 3
fi
# These files affect the public Linux/Windows cut without changing the host
# program. Compare to the node release that covers the compiled inputs, not
# HEAD's parent (the wiring can already be on main for several commits).
# Keep this list separate from the compiled digest and release outputs: test
# fixtures and generated channel indexes don't require a new client cut.
git -C "$REPO" diff --quiet --no-ext-diff "$COVER_SOURCE" "$COMMIT" -- \
  scripts/install.sh scripts/linux/bootstrap.sh scripts/install-windows.ps1 \
  scripts/publish-linux-channel.sh scripts/release-linux.sh \
  scripts/publish-windows.sh scripts/release-windows.sh scripts/stage-windows-client.py \
  scripts/lib/windows-bash.ps1 scripts/release/install.ps1 scripts/lib/release-latest.sh
case $? in
  0) ;;
  1) say "not_lua_only: public installer/release wiring changed since $COVER_TAG, so the public clients must be cut"; exit 3 ;;
  *) fail "public_release_wiring_unreadable: cannot compare $COVER_TAG with $SHORT" ;;
esac
say "lua_only: $COVER_TAG holds the host program of $SHORT (compiled_inputs=${COMPILED:0:12}) and components.lock and public installer/release wiring are unchanged: 0 component bytes, no node release ($(( $(date +%s) - STARTED )) s)"
exit 0

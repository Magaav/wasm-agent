#!/usr/bin/env bash
# release-lua-only: release a commit whose ONLY new bytes are Lua, in seconds, without a cut.
#
# WHY (measured 08/12, factory-steps-1-3 item A). `wa release cut` forces the compiled step set for every release:
# it re-runs a gate that factory health already judged (772-884 s), cross-builds both musl targets (320-359 s) and
# then deploys the peers, exiting 1 when one of them is unreachable. For a commit whose host binary is ALREADY
# PUBLISHED (a release records the same binary_inputs=) and whose components.lock did not move, none of that
# produces a new byte: the binary exists, the components exist, and the Lua tree is the only thing that changed.
#
# WHAT IT DOES, in order, and refuses by name:
#   1  the commit's cover key (scripts/lib/node-binaries.sh wa_node_cover_key): binary_inputs= and lua_inputs=
#   2  a release that covers BOTH already -> nothing to publish (exit 0, `covered`)
#   3  the newest published release with the same binary_inputs=  (none -> exit 3 not_lua_only: cut it)
#   4  components.lock identical to that release's source commit  (moved -> exit 3 not_lua_only: cut it)
#   5  the signed Lua-tree record (scripts/publish-lua-tree.sh, signed by scripts/sign-release.sh - the release
#      key, never a fixture key), and with --publish a GitHub prerelease lua-<sha12> holding it
#   6  one row in <git common dir>/wa-factory/artifacts.tsv: state `lua-record`. NOT `built`/`covered`: a node
#      installed from a release (no checkout) cannot take a Lua tree from this record yet, so the row says
#      "installable by: tree nodes" and never "installable by download: yes" (scripts/lib/deploy-target.sh reads
#      exactly that phrase; claiming it here would send a release-mode node to a download that does not exist).
#
#   release-lua-only.sh --commit <sha> [--repo DIR] [--out DIR] [--publish] [--check] [--no-record]
#
# WA_RELEASE_SIGN_COMMAND replaces the signer for a test row only (scripts/test-release-lua-only.sh); a release signs
# with scripts/sign-release.sh, the vault's release key.
#
# Exit: 0 released (or covered, or --check passed); 3 not Lua-only (the caller cuts); 2 a refusal named on stderr.
# It deploys nothing and touches no peer.
set -uo pipefail
SELF="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SELF/.." && pwd)"
REPO="" COMMIT="" OUT="" PUBLISH=0 CHECK=0 RECORD=1
say() { printf 'release-lua-only: %s\n' "$*"; }
fail() { printf 'release-lua-only: %s\n' "$*" >&2; exit "${2:-2}"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --commit) COMMIT="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    --publish) PUBLISH=1; shift ;;
    --check) CHECK=1; shift ;;
    --no-record) RECORD=0; shift ;;  # a row or a rehearsal: everything but the artifacts.tsv row
    -h|--help) sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "usage: unknown argument $1" ;;
  esac
done
[ -n "$REPO" ] || REPO="$ROOT"
[ -n "$COMMIT" ] || fail 'commit_required: --commit <sha>'
COMMIT="$(git -C "$REPO" rev-parse --verify -q "${COMMIT}^{commit}")" || fail "commit_unknown: $COMMIT"
SHORT="${COMMIT:0:12}"
STARTED=$(date +%s)
. "$ROOT/scripts/lib/node-binaries.sh" || fail 'node_binaries_lib_missing'

# 1. the key
KEY="$(wa_node_cover_key "$REPO" "$COMMIT")" || fail "cover_key_unavailable: $KEY"
read -r _kind BINARY LUA <<<"$KEY"
[ -n "$BINARY" ] && [ -n "$LUA" ] || fail "cover_key_unreadable: $KEY"
# binary_inputs= is compiled + EMBEDDED Lua (wa_binary_inputs_digest), so it moves with every Lua edit. The question
# "is this host program already published" is compiled_inputs= - the row a tree node compares (staged-tree key).
COMPILED="$(wa_compiled_inputs_digest "$REPO" "$COMMIT" 2>/dev/null)" || COMPILED=""
[ -n "$COMPILED" ] || fail "compiled_inputs_unavailable: $SHORT has no readable compiled-inputs digest"
say "commit $SHORT compiled_inputs=${COMPILED:0:12} binary_inputs=${BINARY:0:12} lua_inputs=${LUA:0:12}"

# 2 + 3. one walk of the newest releases: a full cover ends it, the first binary-only cover is remembered.
# Manifests are cached by tag (a release's manifest never changes), so a second ask reads no network.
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
    say "covered: $tag already holds this binary and this Lua tree - nothing to publish"
    say "seconds=$(( $(date +%s) - STARTED )) component_bytes=0 lua_bytes=0"
    exit 0
  fi
  if [ -z "$COVER_TAG" ] && [ "$(wa_node_manifest_value "$manifest" compiled_inputs)" = "$COMPILED" ]; then
    COVER_TAG="$tag"; COVER_SOURCE="$(wa_node_manifest_value "$manifest" source_commit)"
    # The newest compiled cover is the one to name; the walk goes on only to find a FULL cover further down.
  fi
done
if [ -z "$COVER_TAG" ]; then
  say "not_lua_only: none of the $seen newest release(s) holds compiled_inputs=${COMPILED:0:12}, so the host program is new and must be built"
  exit 3
fi
say "binary cover: $COVER_TAG (source ${COVER_SOURCE:0:12})"

# 4. the components must not have moved since that release.
blob() { git -C "$REPO" rev-parse -q --verify "$1:components.lock" 2>/dev/null || printf 'absent'; }
if [ -z "$COVER_SOURCE" ] || ! git -C "$REPO" cat-file -e "${COVER_SOURCE}^{commit}" 2>/dev/null; then
  say "not_lua_only: $COVER_TAG names source ${COVER_SOURCE:-none}, which this checkout cannot read, so components.lock cannot be compared"
  exit 3
fi
if [ "$(blob "$COVER_SOURCE")" != "$(blob "$COMMIT")" ]; then
  say "not_lua_only: components.lock moved since $COVER_TAG, so the components bundle is new and must be built"
  exit 3
fi
say "components.lock unchanged since $COVER_TAG: 0 component bytes to publish"

if [ "$CHECK" = 1 ]; then
  bash "$ROOT/scripts/publish-lua-tree.sh" --repo "$REPO" --commit "$COMMIT" --check | sed 's/^/  /'
  say "would publish the Lua-tree record of $SHORT over $COVER_TAG; nothing was written (--check)"
  exit 0
fi

# ASKED TWICE IS ZERO WORK: a commit this factory already released Lua-only answers from its row and its signed record,
# without signing or uploading again.
TSV="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/wa-factory/artifacts.tsv"
if [ "$RECORD" = 1 ] && [ -f "$TSV" ]; then
  prior="$(awk -F'\t' -v s="$COMMIT" '$2=="lua-record" && $3==s {print $4}' "$TSV" | tail -1)"
  if [ -n "$prior" ]; then
    say "released already: $prior"
    say "seconds=$(( $(date +%s) - STARTED )) component_bytes=0 lua_bytes=0"
    exit 0
  fi
fi

# 5. the signed record. THE SIGNING ENVIRONMENT IS THE RELEASE LANE'S (lua/core/land.lua release_lane_env): the vault URL
# and the token's path live in ONE file, ~/.wasm-agent/lane/release.env, which the release units read. Read here only
# when the caller set neither, so a caller that names its own vault is never overridden.
if [ -z "${WA_VAULT_ADMIN_TOKEN:-}${WA_VAULT_ADMIN_TOKEN_FILE:-}" ] && [ -r "${HOME}/.wasm-agent/lane/release.env" ]; then
  set -a; . "${HOME}/.wasm-agent/lane/release.env"; set +a
fi
[ -n "$OUT" ] || OUT="${HOME}/.wasm-agent/land/lua-release-$SHORT"
bash "$ROOT/scripts/publish-lua-tree.sh" --repo "$REPO" --commit "$COMMIT" --out "$OUT" \
  --sign-command "${WA_RELEASE_SIGN_COMMAND:-bash $ROOT/scripts/sign-release.sh}" >"$OUT.log" 2>&1 \
  || { tail -n 5 "$OUT.log" >&2; fail "lua_record_failed: see $OUT.log"; }
[ -f "$OUT/SHA256SUMS.sig" ] || fail "lua_record_unsigned: $OUT/SHA256SUMS has no signature; a release is signed or it is not a release"
printf 'cover_tag=%s\ncover_source=%s\ncompiled_inputs=%s\nlua_inputs=%s\n' "$COVER_TAG" "$COVER_SOURCE" "$COMPILED" "$LUA" > "$OUT/cover.txt"
LUA_BYTES=$(cat "$OUT"/node-lua-tree.manifest "$OUT"/SHA256SUMS "$OUT"/SHA256SUMS.sig "$OUT"/cover.txt 2>/dev/null | wc -c | tr -d ' ')
say "signed record $OUT ($(sed -n 's/^key //p' "$OUT/SHA256SUMS.sig" | head -1))"

TAG="lua-$SHORT"
if [ "$PUBLISH" = 1 ]; then
  slug="$(wa_node_release_repo "$REPO")"
  [ -n "$slug" ] || fail 'publish_repo_unknown: no GitHub slug for this checkout'
  if gh release view "$TAG" -R "$slug" >/dev/null 2>&1; then
    gh release upload "$TAG" -R "$slug" --clobber "$OUT/node-lua-tree.manifest" "$OUT/SHA256SUMS" "$OUT/SHA256SUMS.sig" "$OUT/cover.txt" >/dev/null 2>&1 \
      || fail "publish_failed: gh release upload $TAG"
  else
    gh release create "$TAG" -R "$slug" --target "$COMMIT" --prerelease --latest=false --title "$TAG" \
      --notes "Lua-only release of $COMMIT: the host program is $COVER_TAG (same compiled_inputs), components.lock unchanged; this holds the signed Lua-tree record. Installable by tree nodes; a release-mode node still needs a node release." \
      "$OUT/node-lua-tree.manifest" "$OUT/SHA256SUMS" "$OUT/SHA256SUMS.sig" "$OUT/cover.txt" >/dev/null 2>&1 \
      || fail "publish_failed: gh release create $TAG"
  fi
  say "published $TAG on $slug ($LUA_BYTES bytes)"
fi

# 6. the record row.
if [ "$RECORD" = 1 ]; then
mkdir -p "$(dirname "$TSV")"
printf '%s\tlua-record\t%s\tbinary %s + signed Lua-tree record %s%s; component bytes 0; seconds %s; installable by: tree nodes (a release-mode node needs a node release)\n' \
  "$(date +%s)" "$COMMIT" "$COVER_TAG" "$OUT" "$([ "$PUBLISH" = 1 ] && printf ' (published %s)' "$TAG")" "$(( $(date +%s) - STARTED ))" >> "$TSV"
fi
say "seconds=$(( $(date +%s) - STARTED )) component_bytes=0 lua_bytes=$LUA_BYTES tag=$([ "$PUBLISH" = 1 ] && printf '%s' "$TAG" || printf 'none')"
exit 0

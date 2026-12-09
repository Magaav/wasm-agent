#!/usr/bin/env bash
# scripts/release-lua-only.sh - a commit whose only new bytes are Lua is released by a signed record, in seconds.
#
# WHAT THIS CAN FAIL ON:
#   * a commit a release already holds completely is published again (it must say `covered`, write nothing);
#   * a one-Lua-file commit over a published host program is NOT released Lua-only, or moves a component byte;
#   * its row claims "installable by download: yes" - the phrase scripts/lib/deploy-target.sh reads - which would
#     send a release-mode node to a download that does not exist;
#   * asked twice, it signs or writes a second row (asked twice must be zero work);
#   * a change to the host program, or a moved components.lock, is released Lua-only instead of exit 3 (cut it).
#
# Hermetic: the channel is a stub directory (WA_NODE_BINARIES_URL), the repository is a throwaway clone of this
# tree's HEAD, and the signer is a stub that writes a .sig (crypto is `wa release verify`'s, judged elsewhere).
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-release-lua-only.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
checks=0 failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 0 ]; then :; else failed=$((failed + 1)); printf 'FAIL %s\n' "$2"; fi; }
has() { printf '%s' "$1" | grep -qF -- "$2"; }

# A repository whose HEAD is this tree, committed (a proof tree may carry no .git of its own commits we can trust).
REPO="$WORK/repo"
git -C "$ROOT" rev-parse HEAD >/dev/null 2>&1 || { echo 'release lua only: SKIP (no git here)'; exit 0; }
git clone -q --no-hardlinks --shared "$ROOT" "$REPO" 2>/dev/null || git clone -q "$ROOT" "$REPO"
git -C "$REPO" checkout -q --detach "$(git -C "$ROOT" rev-parse HEAD)"
git -C "$REPO" config user.email t@t; git -C "$REPO" config user.name t
BASE="$(git -C "$REPO" rev-parse HEAD)"
# The scripts under test come from THIS tree, not from the clone's HEAD (they may be uncommitted in a worktree).
S="$ROOT/scripts"
. "$S/lib/node-binaries.sh"

# The stub channel: one release, node-<base12>, whose manifest records BASE's own digests.
CH="$WORK/channel" TAG="node-${BASE:0:12}"
mkdir -p "$CH/$TAG"
printf '%s\n' "$TAG" > "$CH/releases.txt"
key="$(wa_node_cover_key "$REPO" "$BASE")"; read -r _k BIN LUA <<<"$key"
COMP="$(wa_compiled_inputs_digest "$REPO" "$BASE")"
printf 'schema=wasm-agent-node-binaries/1\nsource_commit=%s\ncompiled_inputs=%s\nlua_inputs=%s\nbinary_inputs=%s\n' "$BASE" "$COMP" "$LUA" "$BIN" > "$CH/$TAG/$TAG.manifest"
export WA_NODE_BINARIES_URL="$CH" WA_RELEASE_MANIFEST_CACHE="$WORK/cache"
# THE SIGNER IS THE VAULT'S OWN ed25519 CODE WITH A FIXED TEST SEED (the scripts/test-land-signing.sh signer), and the
# clone's config/release-keys.txt trusts that key and nothing else - so the record's signature is really verified by
# the rule every node applies, and a key nobody trusts would be refused here exactly as in a release.
cat > "$WORK/sign-fixture" <<'SIGNER'
#!/usr/bin/env python3
import hashlib, importlib.util, os, sys
root = os.environ["WA_FIXTURE_ROOT"]
spec = importlib.util.spec_from_file_location("wa_vault", os.path.join(root, "vault", "wa_vault.py"))
vault = importlib.util.module_from_spec(spec); spec.loader.exec_module(vault)
seed = hashlib.sha256(b"wasm-agent release-lua-only fixture seed").digest()
public = vault.ed25519_public(seed).hex()
key_id = "release-signing-" + hashlib.sha256(bytes.fromhex(public)).hexdigest()[:16]
if sys.argv[1] == "--keys":
    open(sys.argv[2], "w").write("wa-trusted-keys v1\nkey %s %s\n" % (key_id, public))
    raise SystemExit(0)
sums = sys.argv[1]
out = sys.argv[2] if len(sys.argv) > 2 else sums + ".sig"
digest = hashlib.sha256(open(sums, "rb").read()).hexdigest()
sig = vault.ed25519_sign(seed, bytes.fromhex(digest)).hex()
open(out, "w").write("wa-release-signature v1\nkey %s\nalg ed25519\nsha256 %s\nsig %s\n" % (key_id, digest, sig))
SIGNER
export WA_FIXTURE_ROOT="$ROOT"
mkdir -p "$REPO/config"
python3 "$WORK/sign-fixture" --keys "$REPO/config/release-keys.txt"
export WA_RELEASE_SIGN_COMMAND="python3 $WORK/sign-fixture"
# The home's trusted keys must not vouch for the fixture (nor the fixture for the home): an empty home.
export HOME="$WORK/home"; mkdir -p "$HOME"

commit_with() { # <path> <appended line> -> a new commit on BASE changing that one file
  printf '%s\n' "$2" >> "$REPO/$1"; git -C "$REPO" add "$1"; git -C "$REPO" commit -qm "probe $1"; git -C "$REPO" rev-parse HEAD
  git -C "$REPO" checkout -q --detach "$BASE"
}
run() { bash "$S/release-lua-only.sh" --repo "$REPO" "$@" 2>&1; }
TSV="$REPO/.git/wa-factory/artifacts.tsv"

# 1. covered: nothing written.
out="$(run --commit "$BASE" --out "$WORK/out-base")"; rc=$?
ok $([ $rc = 0 ] && has "$out" "covered: $TAG" && echo 0 || echo 1) "a commit the release holds completely is covered: $out"
ok $([ ! -e "$WORK/out-base" ] && [ ! -s "$TSV" ] && echo 0 || echo 1) "and nothing is written for it"

# 2. one Lua file: released by a signed record, 0 component bytes, an honest row.
LUAC="$(commit_with lua/core/factory_door.lua '-- probe')"
out="$(run --commit "$LUAC" --out "$WORK/out-lua")"; rc=$?
ok $([ $rc = 0 ] && echo 0 || echo 1) "a one-Lua-file commit over a published host program is released (rc=$rc): $out"
ok $(has "$out" "binary cover: $TAG" && has "$out" "component_bytes=0" && echo 0 || echo 1) "it names the cover and moves 0 component bytes"
ok $([ -f "$WORK/out-lua/SHA256SUMS.sig" ] && [ -f "$WORK/out-lua/node-lua-tree.manifest" ] && echo 0 || echo 1) "the record is written and signed"
ok $(grep -q "^lua_inputs=" "$WORK/out-lua/node-lua-tree.manifest" && grep -q "^cover_tag=$TAG" "$WORK/out-lua/cover.txt" && echo 0 || echo 1) "the record names its Lua digest and its cover"
row="$(awk -F'\t' -v s="$LUAC" '$3==s' "$TSV" 2>/dev/null)"
ok $(printf '%s' "$row" | grep -q $'\tlua-record\t' && echo 0 || echo 1) "one lua-record row: $row"
ok $(has "$row" "installable by download: yes" && echo 1 || echo 0) "the row never claims installable by download (a release-mode node cannot take it)"
. "$S/lib/deploy-target.sh"
ok $(wa_deploy_proven "$REPO" "$LUAC" >/dev/null 2>&1 && echo 1 || echo 0) "so the deploy target check does not call it proven by download"

# 3. asked twice: zero work.
rm -f "$WORK/out-lua/SHA256SUMS.sig"
out="$(run --commit "$LUAC" --out "$WORK/out-lua")"; rc=$?
ok $([ $rc = 0 ] && has "$out" "released already" && echo 0 || echo 1) "asked twice, it answers from its row: $out"
ok $([ ! -f "$WORK/out-lua/SHA256SUMS.sig" ] && [ "$(awk -F'\t' -v s="$LUAC" '$3==s' "$TSV" | wc -l)" = 1 ] && echo 0 || echo 1) "and signs nothing and writes no second row"

# 4. the host program changed: exit 3, nothing written.
host="$(git -C "$REPO" ls-tree -r --name-only "$BASE" -- rust/wa-host/src | grep '\.rs$' | head -1)"
RUSTC="$(commit_with "$host" '// probe')"
out="$(run --commit "$RUSTC" --out "$WORK/out-rust")"; rc=$?
ok $([ $rc = 3 ] && has "$out" "not_lua_only" && echo 0 || echo 1) "a host change is not Lua-only (rc=$rc): $out"
ok $([ ! -e "$WORK/out-rust" ] && echo 0 || echo 1) "and nothing is written for it"

# 5. components.lock moved: exit 3.
LOCKC="$(commit_with components.lock '# probe')"
out="$(run --commit "$LOCKC" --out "$WORK/out-lock")"; rc=$?
# components.lock is itself a compiled input, so it fails the compiled cover before the lock comparison: either way 3.
ok $([ $rc = 3 ] && has "$out" "not_lua_only" && echo 0 || echo 1) "a moved components.lock is not Lua-only (rc=$rc): $out"

if [ "$failed" -gt 0 ]; then printf 'release lua only: %s of %s checks FAILED\n' "$failed" "$checks"; exit 1; fi
printf 'release lua only ok (%s checks)\n' "$checks"

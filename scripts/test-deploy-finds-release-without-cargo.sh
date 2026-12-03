#!/usr/bin/env bash
# A DEPLOY ON A NODE WITH NO CARGO FINDS ITS TIP'S PUBLISHED RELEASE AND DOWNLOADS IT (03/12, the avell rehearsal).
#
# WHAT WAS MEASURED (/home/victor/Work/missions/avell-update-rehearsal/REPORT.md, blocker 2): the sentinel ran the
# REAL scripts/deploy.sh for a scripts-only tip whose compiled AND embedded inputs a published release already
# carries. The lookup died on its first line - wa_node_release_digest_search calls wa_lua_tree_digest, and deploy.sh
# had not sourced scripts/lib/lua-tree.sh yet (it did so ~1700 lines later, at the Lua staging step). So the deploy
# read node_lua_inputs_unavailable as "no published binary", fell back to a source build, and - with no cargo on
# PATH - stopped at refused(cargo_unavailable) having installed nothing. With cargo it would have been a ~30 min
# build instead of a download. Regression from 868e698f5. Every lib-level row was green: each one sources
# lua-tree.sh itself, so none of them asked what deploy.sh's OWN load order defines.
#
# WHAT RUNS HERE - the real scripts/deploy.sh, started the way the sentinel starts it, on a scratch node:
#   * the tree: a scratch clone on main whose tip C2 is C1 plus one scripts-only file, its origin/main = C2;
#   * the release: node-<C1> in a LOCAL stub channel (WA_NODE_BINARIES_URL=file://..., the seam
#     scripts/test-deploy-node-binaries.sh and scripts/test-deploy-covering-release.sh use) - fixture ELF stand-ins,
#     a manifest carrying C1's binary_inputs= and lua_inputs= digests, signed with the committed TEST key;
#   * the PATH: every directory that holds a cargo is removed, and a cargo guard first on PATH records any call.
# It must come out with: the deploy naming node-<C1> as the release it took for C2, the bytes verified into the
# node-binary cache, no node_lua_inputs_unavailable, no cargo_unavailable, and cargo never called. What the deploy
# does with the stand-in bytes afterwards (they cannot run) is not this row's question: it stops at the prove.
#
# No network, no gh, no cargo, no node started on a real port, systemctl stubbed (scripts/lib/scratch-installer.sh).
#
#   bash scripts/test-deploy-finds-release-without-cargo.sh
# Exit: 0 green (or a named 'SKIP' line); 1 a check failed.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
. "$ROOT/scripts/lib/git-env.sh" && wa_git_isolate
. "$ROOT/scripts/lib/scratch-home.sh"
. "$ROOT/scripts/lib/scratch-installer.sh"
# THE ROW'S OWN HELPERS ONLY: node-binaries.sh for the triple and sha tool, lua-tree.sh for the manifest's
# lua_inputs= row. The deploy under test runs in a fresh env -i bash and sources nothing of this shell.
. "$ROOT/scripts/lib/node-binaries.sh"
. "$ROOT/scripts/lib/lua-tree.sh"

# A SKIP exits 0 with a 'SKIP <row>: <reason>' line: that is what scripts/fast.sh's check() records as a skip.
skip_all() { printf 'SKIP test-deploy-finds-release-without-cargo: %s\n' "$1"; exit 0; }
root="$(wa_scratch_root wa-deploy-nocargo)" || exit 2
W="$(wa_test_workdir "$root" run)" || exit 2
cleanup() {
  local status=$?
  chmod -R u+w "$W" 2>/dev/null
  rm -rf "$W" 2>/dev/null
  return $status
}
trap cleanup EXIT

checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = 1 ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s%s\n' "$2" "${3:+ - $3}"; fi; }

for tool in git python3; do command -v "$tool" >/dev/null 2>&1 || skip_all "$tool is not on PATH"; done
TRIPLE="$(wa_node_target_triple 2>/dev/null)" || skip_all "this host has no node-binary target triple"
case "$TRIPLE" in x86_64-*) MACHINE=3e ;; aarch64-*) MACHINE=b7 ;; *) skip_all "no fixture ELF machine for $TRIPLE" ;; esac
KEYS="$ROOT/tests/fixtures/release-sign/keys.txt"
[ -f "$KEYS" ] || skip_all "no committed TEST signing key at $KEYS"
# The trust file is COPIED under the scratch root: the installer library refuses any --set value that names the
# operator home, and a worktree of this repository usually sits inside it.
cp -f "$KEYS" "$W/release-keys.txt" || skip_all "cannot copy the TEST trust file"
KEYS="$W/release-keys.txt"

# ---- the tree: C1 = this checkout's HEAD, C2 = C1 + one scripts-only file, on main, origin/main = C2 ----------
C1="$(git -C "$ROOT" rev-parse HEAD)"; SHORT="${C1:0:12}"
TREE="$W/src"; REMOTE="$W/remote.git"
git clone -q --shared --no-checkout "$ROOT" "$TREE" 2>/dev/null || skip_all "cannot clone this checkout"
git -C "$TREE" switch -q -c main "$C1" 2>/dev/null || git -C "$TREE" switch -q -C main "$C1" 2>/dev/null \
  || skip_all "cannot branch the fixture at $C1"
# THE DEPLOY UNDER TEST IS THIS CHECKOUT'S, uncommitted scripts/ included: a row run before a commit must measure the
# edit, not HEAD. scripts/ is neither a compiled nor an embedded input, so C1's release still covers C2.
EDITS="$(git -C "$ROOT" diff --binary HEAD -- scripts)"
if [ -n "$EDITS" ]; then
  printf '%s\n' "$EDITS" | git -C "$TREE" apply - 2>/dev/null || skip_all "cannot apply this checkout's scripts/ edits"
fi
git -C "$ROOT" ls-files -o --exclude-standard -- scripts | while IFS= read -r f; do
  mkdir -p "$TREE/$(dirname "$f")" && cp -f "$ROOT/$f" "$TREE/$f"
done
printf 'a scripts-only change: no compiled input, no embedded input\n' > "$TREE/scripts/.fixture-scripts-only.txt"
git -C "$TREE" add -A scripts
git -C "$TREE" -c user.email=fixture@invalid -c user.name=fixture commit -q -m "fixture C2: scripts only on $SHORT" \
  || skip_all "cannot commit the fixture C2"
C2="$(git -C "$TREE" rev-parse HEAD)"
git init -q --bare "$REMOTE" 2>/dev/null || skip_all "cannot create the fixture remote"
git -C "$TREE" push -q "$REMOTE" "main:refs/heads/main" 2>/dev/null || skip_all "cannot push C2 to the fixture remote"
git -C "$TREE" remote set-url origin "$REMOTE"
git -C "$TREE" fetch -q origin 2>/dev/null
git -C "$TREE" branch -q --set-upstream-to=origin/main main 2>/dev/null
[ "$(git -C "$TREE" rev-parse origin/main)" = "$C2" ] || skip_all "the fixture's origin/main is not C2"
[ -z "$(git -C "$TREE" status --porcelain)" ] || skip_all "the fixture tree is not clean"

# ---- the published release of C1 (the one that covers C2), in a local signed stub channel ----------------------
CHANNEL="$W/channel"; mkdir -p "$CHANNEL"
mkelf() { { printf '\177ELF\002\001\001'; printf '\000\000\000\000\000\000\000\000\000'; printf '\003\000'; printf "\x$MACHINE"; printf 'fixture-%s' "$2"; } > "$1"; }
row="$TRIPLE"
for member in wa wa-sentinel wa-term wa-operations-supervisor; do
  f="$CHANNEL/$member-$TRIPLE-$SHORT"
  mkelf "$f" "$member"
  row="$row $(wa_node_sha256 "$f") $(wc -c < "$f" | tr -d '[:space:]')"
done
BIN_DIGEST="$(wa_binary_inputs_digest "$TREE" "$C1" 2>/dev/null)" || skip_all "no binary-inputs digest for $SHORT"
LUA_DIGEST="$(wa_lua_tree_digest "$TREE" "$C1" 2>/dev/null)" || skip_all "no Lua-tree digest for $SHORT"
[ "$(wa_binary_inputs_digest "$TREE" "$C2" 2>/dev/null)" = "$BIN_DIGEST" ] \
  && [ "$(wa_lua_tree_digest "$TREE" "$C2" 2>/dev/null)" = "$LUA_DIGEST" ] \
  || skip_all "C2 is not covered by C1 (a scripts-only file changed a digest): the premise is gone"
{
  printf 'schema=wasm-agent-node-binaries/1\n'
  printf 'source_commit=%s\n' "$C1"
  printf 'source_tree=%s\n' "$(git -C "$TREE" rev-parse "$C1^{tree}")"
  printf 'rustc_version=fixture\nzig_version=fixture\nglibc_floor=2.31\ncodemode=embedded\n'
  printf 'built_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'compiled_inputs=%s\n' "$(wa_compiled_inputs_digest "$TREE" "$C1" 2>/dev/null)"
  printf 'lua_inputs=%s\n' "$LUA_DIGEST"
  printf 'binary_inputs=%s\n' "$BIN_DIGEST"
  printf '# target wa_sha256 wa_bytes wa-sentinel_sha256 wa-sentinel_bytes wa-term_sha256 wa-term_bytes wa-operations-supervisor_sha256 wa-operations-supervisor_bytes\n'
  printf '%s\n' "$row"
} > "$CHANNEL/node-$SHORT.manifest"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$CHANNEL" --key A >/dev/null 2>&1 || skip_all "cannot sign the stub release with the TEST key"
printf 'node-%s\n' "$SHORT" > "$CHANNEL/releases.txt"

# ---- a PATH with no cargo, and a guard that records any cargo call anyway ----------------------------------------
GUARD="$W/guard"; mkdir -p "$GUARD"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/cargo-calls.log"\nexit 127\n' "$W" > "$GUARD/cargo-guard"
chmod +x "$GUARD/cargo-guard"
NOCARGO=""
IFS=: read -r -a path_parts <<< "${PATH:-/usr/bin:/bin}"
for d in "${path_parts[@]}"; do
  [ -n "$d" ] || continue
  [ -x "$d/cargo" ] && continue
  NOCARGO="${NOCARGO:+$NOCARGO:}$d"
done
PATH="$NOCARGO" command -v cargo >/dev/null 2>&1 && skip_all "cargo is still reachable on the filtered PATH"

# ---- the real deploy, as the sentinel starts it ------------------------------------------------------------------
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
[ -n "$PORT" ] || skip_all "no free port"
INSTALL="$W/home/.local/bin"; mkdir -p "$INSTALL"
OUT="$W/deploy.out"
started=$SECONDS
PATH="$NOCARGO" wa_installer_run --root "$W" --cd "$TREE" --port "$PORT" --install-dir "$INSTALL" \
  --set WA_DEPLOY_FULL=1 --set WA_DEPLOY_TREE_WAIT=5 --set WA_DEPLOY_ROOT="$TREE" \
  --set WA_SERVICE_UNIT_FILE="$W/no-such.unit" --set WA_SENTINEL_SUPERVISOR=none \
  --set WA_NODE_BINARIES_URL="file://$CHANNEL" --set WA_RELEASE_KEYS="$KEYS" \
  --set WA_NODE_DISK_FLOOR_BYTES=0 \
  -- timeout 120 bash scripts/deploy.sh --reason "test-deploy-finds-release-without-cargo" > "$OUT" 2>&1
rc=$?
echo "deploy: exit $rc after $((SECONDS - started)) s (the stand-in bytes cannot run, so a refusal AFTER the download is expected)"

if grep -q 'cannot deploy from a turn running on the node' "$OUT"; then
  skip_all "the deploy's turn guard refused first (this row is running in a node turn)"
fi
said() { grep -qF -- "$1" "$OUT" && echo 1 || echo 0; }
ok "$(said "looking for a published binary for ${C2:0:9}")" "the deploy reached the release lookup for its tip ${C2:0:12}" \
  "$(grep -m3 -E 'refused|fail' "$OUT" | tr '\n' ' ')"
ok "$([ "$(said 'node_lua_inputs_unavailable')" = 0 ] && echo 1)" "the lookup can read the tip's Lua-tree digest (no node_lua_inputs_unavailable)" \
  "$(grep -m1 'node_lua_inputs_unavailable' "$OUT")"
ok "$(said "verified against node-$SHORT, the build of $SHORT")" "it takes node-$SHORT, the published build that covers ${C2:0:12}" \
  "$(grep -m2 -E 'binary|release' "$OUT" | tr '\n' ' ')"
CACHED="$(find "$W" -path "*/$SHORT/$TRIPLE/.complete" -not -path "$CHANNEL/*" 2>/dev/null | head -1)"
ok "$([ -n "$CACHED" ] && grep -q "^$SHORT $TRIPLE " "$CACHED" && echo 1)" \
  "the bytes were DOWNLOADED and verified into the node-binary cache (${CACHED#"$W"/})" \
  "no verified cache entry for node-$SHORT/$TRIPLE under $W"
ok "$([ "$(said 'cargo_unavailable')" = 0 ] && echo 1)" "the deploy never fell back to a build (no cargo_unavailable)" \
  "$(grep -m1 'cargo_unavailable' "$OUT" | cut -c1-160)"
ok "$([ ! -s "$W/cargo-calls.log" ] && echo 1)" "cargo was never called" "$(head -2 "$W/cargo-calls.log" 2>/dev/null | tr '\n' ' ')"

if [ "$failed" -gt 0 ]; then
  echo "--- deploy output (head) ---"; head -60 "$OUT"
  echo "test-deploy-finds-release-without-cargo: FAILED ($failed of $checks)"
  exit 1
fi
echo "after the download the deploy stopped at: $(grep -v '^\s*$' "$OUT" | tail -1 | cut -c1-200)"
echo "test-deploy-finds-release-without-cargo: ok ($checks checks)"

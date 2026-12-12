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
#   * the tree: C1 is THIS CHECKOUT PLUS ONE FIXTURE COMMIT that replaces components.lock (the components block
#     below has the why: the lock is a COMPILED input, so it belongs to the commit the release is a build of, never
#     to the tip - a lock added at C2 would move the digest and the row would skip). A scratch clone on main whose
#     tip C2 is C1 plus one scripts-only file, its origin/main = C2;
#   * the release: node-<C1> in a LOCAL stub channel (WA_NODE_BINARIES_URL=file://..., the seam
#     scripts/test-deploy-node-binaries.sh and scripts/test-deploy-covering-release.sh use) - fixture ELF stand-ins,
#     a manifest carrying C1's binary_inputs= and lua_inputs= digests, signed with the committed TEST key;
#   * the PATH: every directory that holds a cargo is removed.
# Case "found" must come out with: the deploy naming node-<C1> as the release it took for C2, the bytes verified into
# the node-binary cache, no node_lua_inputs_unavailable, no 'deploy: building', no cargo_unavailable. What the deploy
# does with the stand-in bytes afterwards (they cannot run) is not this row's question: it stops at the prove.
# Case "no-lua-tree" (Fable 03/12) removes scripts/lib/lua-tree.sh from the tree: the lookup must STOP by name
# (node_lua_tree_lib_missing) and the deploy refuse, never degrade to "no published binary -> source build".
#
# WHAT IT NOW GUARANTEES (11/12): the fixture supplies BOTH halves of an install, so the deploy's own questions
# are all answered by this row and none by a real channel: the node release from a local signed stub (above), and
# the components from a fixture components.lock whose pinned bytes the row makes itself and installs in the
# deploy's component directory (the block "THE COMPONENTS THE TIP'S LOCK PINS ARE THE FIXTURE'S TOO"). The first
# check of case found asserts the deploy never asked for a components bundle, so a future deploy that goes back to
# the channel is RED HERE BY NAME instead of being charged to whatever the channel answers that minute. What the
# row measures is unchanged and still the point: a node with no cargo finds node-<C1> for its scripts-only tip C2,
# downloads and verifies it, and never starts a build - and with lua-tree.sh gone it refuses by name.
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

# ---- THE COMPONENTS THE TIP'S LOCK PINS ARE THE FIXTURE'S TOO (11/12) -----------------------------------------
# WHAT WAS MEASURED, in the landing gate, in eight proofs in a day: the deploy refused at its FIRST question -
#   deploy: refused(component_not_installable): this commit needs components-548bacd346d4, which is not published;
#   this node cannot build it (cargo rustup missing on PATH), and agent-core ... are not installed or cached here
# and never reached the release lookup this row judges (6 of 13 checks red, always the same six). The fixture
# published the NODE half of the install into a stub channel of its own and left the OTHER half to the real world:
# wa_components_preflight asks the real channel whether components-<sha12 of THIS tree's components.lock> is
# published, and for this tree that tag does not exist (measured: api and download URL both 404). So the row's
# verdict was a fact about GitHub, not about the lookup - and it flipped with the ASK's answer: a 404 is a refusal,
# while a request that did not complete is "unknown" and the deploy goes on. That is why the same row is red in the
# pool and green alone in main-health, and why it is green on the commit whose lock happens to be published.
# THE FIXTURE OWNS BOTH HALVES NOW, and what it builds is the state a node that has deployed before is in: a
# components.lock pinning bytes this row makes itself, and those bytes INSTALLED in the deploy's own component
# directory - the source wa_component_source_resolve asks first, and the one wa_components_preflight answers with
# one sha256 per component and no network. The components are a fixture fact; the channel is not asked at all.
FIXTURE_COMPONENTS="graph memory"
COMPONENT_SEED="$W/fixture-components"; mkdir -p "$COMPONENT_SEED" || exit 2
FIXTURE_LOCK="$W/components.lock"
{
  printf '# A FIXTURE components.lock, written by scripts/test-deploy-finds-release-without-cargo.sh.\n'
  printf '# The bytes it pins are made by this row and never built; its one job is that the deploy component\n'
  printf '# question is answered by the fixture instead of by a channel this tree never published to.\n'
} > "$FIXTURE_LOCK" || exit 2
for comp in $FIXTURE_COMPONENTS; do
  { printf '\000asm\001\000\000\000'; printf 'fixture-component-%s' "$comp"; } > "$COMPONENT_SEED/$comp.wasm" || exit 2
  printf '{"component":"%s","fixture":"a stand-in for a pinned wasm module, never built"}\n' "$comp" > "$COMPONENT_SEED/$comp.json" || exit 2
  printf '%s %s %s\n' "$comp" "$(wa_node_sha256 "$COMPONENT_SEED/$comp.wasm")" \
    "$(wc -c < "$COMPONENT_SEED/$comp.wasm" | tr -d '[:space:]')" >> "$FIXTURE_LOCK" || exit 2
done

# ---- C1 = THIS CHECKOUT PLUS THE FIXTURE components.lock, and its own stub channel ------------------------------
# WHY THE LOCK IS IN C1 AND NOT ADDED TO C2 (measured while fixing this, 11/12): components.lock is a COMPILED
# input - wa_compiled_inputs_digest reads it, so changing it moves binary_inputs= - and a lock written into the
# fixture TIP would move the digest C1's release is keyed by, so the row's own premise ("C2 is a scripts-only
# change of C1, so C1's release covers it") would be false and the row would SKIP. The lock belongs to the commit
# the stub release is a build of: C1 is this checkout's HEAD plus one fixture commit that replaces components.lock.
# scripts/ is not touched by that commit, so the deploy under test is still THIS checkout's scripts, uncommitted
# edits included (run_case applies them).
BASE="$W/base"
git clone -q --shared --no-checkout "$ROOT" "$BASE" 2>/dev/null || skip_all "cannot clone this checkout"
git -C "$BASE" switch -q -c main "$(git -C "$ROOT" rev-parse HEAD)" 2>/dev/null \
  || git -C "$BASE" switch -q -C main "$(git -C "$ROOT" rev-parse HEAD)" 2>/dev/null \
  || skip_all "cannot branch the fixture base at this checkout's HEAD"
cp -f "$FIXTURE_LOCK" "$BASE/components.lock" || skip_all "cannot write the fixture components.lock"
git -C "$BASE" add -A components.lock || skip_all "cannot stage the fixture components.lock"
git -C "$BASE" -c user.email=fixture@invalid -c user.name=fixture commit -q -m "fixture C1: this checkout plus the fixture components.lock" \
  || skip_all "cannot commit the fixture C1"
C1="$(git -C "$BASE" rev-parse HEAD)"; SHORT="${C1:0:12}"
CHANNEL="$W/channel"; mkdir -p "$CHANNEL"
mkelf() { { printf '\177ELF\002\001\001'; printf '\000\000\000\000\000\000\000\000\000'; printf '\003\000'; printf "\x$MACHINE"; printf 'fixture-%s' "$2"; } > "$1"; }
row="$TRIPLE"
for member in wa wa-sentinel wa-term wa-operations-supervisor; do
  f="$CHANNEL/$member-$TRIPLE-$SHORT"
  mkelf "$f" "$member"
  row="$row $(wa_node_sha256 "$f") $(wc -c < "$f" | tr -d '[:space:]')"
done
BIN_DIGEST="$(wa_binary_inputs_digest "$BASE" "$C1" 2>/dev/null)" || skip_all "no binary-inputs digest for $SHORT"
LUA_DIGEST="$(wa_lua_tree_digest "$BASE" "$C1" 2>/dev/null)" || skip_all "no Lua-tree digest for $SHORT"
{
  printf 'schema=wasm-agent-node-binaries/1\n'
  printf 'source_commit=%s\n' "$C1"
  printf 'source_tree=%s\n' "$(git -C "$BASE" rev-parse "$C1^{tree}")"
  printf 'rustc_version=fixture\nzig_version=fixture\nglibc_floor=2.31\ncodemode=embedded\n'
  printf 'built_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'compiled_inputs=%s\n' "$(wa_compiled_inputs_digest "$BASE" "$C1" 2>/dev/null)"
  printf 'lua_inputs=%s\n' "$LUA_DIGEST"
  printf 'binary_inputs=%s\n' "$BIN_DIGEST"
  printf '# target wa_sha256 wa_bytes wa-sentinel_sha256 wa-sentinel_bytes wa-term_sha256 wa-term_bytes wa-operations-supervisor_sha256 wa-operations-supervisor_bytes\n'
  printf '%s\n' "$row"
} > "$CHANNEL/node-$SHORT.manifest"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$CHANNEL" --key A >/dev/null 2>&1 || skip_all "cannot sign the stub release with the TEST key"
printf 'node-%s\n' "$SHORT" > "$CHANNEL/releases.txt"

# ---- a PATH with no cargo -----------------------------------------------------------------------------------------
# NO CARGO AT ALL, the rehearsal's own case: every directory holding one is dropped. A cargo call is then impossible,
# so "no build" is read from the deploy itself: it never prints 'deploy: building' and never refuses cargo_unavailable.
NOCARGO=""
IFS=: read -r -a path_parts <<< "${PATH:-/usr/bin:/bin}"
for d in "${path_parts[@]}"; do
  [ -n "$d" ] || continue
  [ -x "$d/cargo" ] && continue
  NOCARGO="${NOCARGO:+$NOCARGO:}$d"
done
PATH="$NOCARGO" command -v cargo >/dev/null 2>&1 && skip_all "cargo is still reachable on the filtered PATH"

# ---- one case: a scratch tree whose tip C2 is C1 plus scripts-only changes, deployed for real ------------------------
#   <case> found       C2 = C1 + one scripts-only file
#   <case> no-lua-tree C2 = the same, and scripts/lib/lua-tree.sh REMOVED (an install or fixture that lacks it)
run_case() {
  local name="$1" CW TREE REMOTE PORT INSTALL started rc COMP comp
  CW="$W/$name"; mkdir -p "$CW"
  TREE="$CW/src"; REMOTE="$CW/remote.git"
  git clone -q --shared --no-checkout "$BASE" "$TREE" 2>/dev/null || skip_all "cannot clone the fixture base"
  git -C "$TREE" switch -q -c main "$C1" 2>/dev/null || git -C "$TREE" switch -q -C main "$C1" 2>/dev/null \
    || skip_all "cannot branch the fixture at $C1"
  # THE DEPLOY UNDER TEST IS THIS CHECKOUT'S, uncommitted scripts/ included: a row run before a commit must measure the
  # edit, not HEAD. scripts/ is neither a compiled nor an embedded input, so C1's release still covers C2.
  local edits
  edits="$(git -C "$ROOT" diff --binary HEAD -- scripts)"
  if [ -n "$edits" ]; then
    printf '%s\n' "$edits" | git -C "$TREE" apply - 2>/dev/null || skip_all "cannot apply this checkout's scripts/ edits"
  fi
  git -C "$ROOT" ls-files -o --exclude-standard -- scripts | while IFS= read -r f; do
    mkdir -p "$TREE/$(dirname "$f")" && cp -f "$ROOT/$f" "$TREE/$f"
  done
  printf 'a scripts-only change: no compiled input, no embedded input\n' > "$TREE/scripts/.fixture-scripts-only.txt"
  [ "$name" = no-lua-tree ] && rm -f "$TREE/scripts/lib/lua-tree.sh"
  # THE COMPONENTS, FROM THE FIXTURE (see the block above): the tip's lock came WITH C1 (the fixture commit), and
  # the bytes it pins are already INSTALLED in the deploy's own component directory ($HOME/.wasm-agent/components
  # of the scratch home) - a node that has deployed before, the one state in which the components question costs
  # no network. Nothing in this case asks a real channel for a component.
  COMP="$CW/home/.wasm-agent/components"
  mkdir -p "$COMP" || skip_all "cannot make the deploy's component directory"
  for comp in $FIXTURE_COMPONENTS; do
    cp -f "$COMPONENT_SEED/$comp.wasm" "$COMP/$comp.wasm" && cp -f "$COMPONENT_SEED/$comp.json" "$COMP/$comp.json" \
      || skip_all "cannot install the fixture component $comp"
    wa_node_sha256 "$COMP/$comp.wasm" > "$COMP/$comp.wasm.sha256" || skip_all "cannot pin the fixture component $comp"
  done
  git -C "$TREE" add -A scripts
  git -C "$TREE" -c user.email=fixture@invalid -c user.name=fixture commit -q -m "fixture C2 ($name): scripts only on $SHORT" \
    || skip_all "cannot commit the fixture C2 ($name)"
  C2="$(git -C "$TREE" rev-parse HEAD)"
  git init -q --bare "$REMOTE" 2>/dev/null || skip_all "cannot create the fixture remote"
  git -C "$TREE" push -q "$REMOTE" "main:refs/heads/main" 2>/dev/null || skip_all "cannot push C2 to the fixture remote"
  git -C "$TREE" remote set-url origin "$REMOTE"
  git -C "$TREE" fetch -q origin 2>/dev/null
  git -C "$TREE" branch -q --set-upstream-to=origin/main main 2>/dev/null
  [ "$(git -C "$TREE" rev-parse origin/main)" = "$C2" ] || skip_all "the fixture's origin/main is not C2"
  [ -z "$(git -C "$TREE" status --porcelain)" ] || skip_all "the fixture tree is not clean"
  [ "$(wa_binary_inputs_digest "$TREE" "$C2" 2>/dev/null)" = "$BIN_DIGEST" ] \
    && [ "$(wa_lua_tree_digest "$TREE" "$C2" 2>/dev/null)" = "$LUA_DIGEST" ] \
    || skip_all "C2 ($name) is not covered by C1 (a scripts-only change moved a digest): the premise is gone"

  PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  [ -n "$PORT" ] || skip_all "no free port"
  INSTALL="$CW/home/.local/bin"; mkdir -p "$INSTALL"
  OUT="$CW/deploy.out"
  # The trust file lives under THIS case's root: the installer library refuses a --set path outside --root.
  cp -f "$KEYS" "$CW/release-keys.txt" || skip_all "cannot copy the TEST trust file"
  started=$SECONDS
  PATH="$NOCARGO" wa_installer_run --root "$CW" --cd "$TREE" --port "$PORT" --install-dir "$INSTALL" \
    --set WA_DEPLOY_FULL=1 --set WA_DEPLOY_TREE_WAIT=5 --set WA_DEPLOY_ROOT="$TREE" \
    --set WA_SERVICE_UNIT_FILE="$CW/no-such.unit" --set WA_SENTINEL_SUPERVISOR=none \
    --set WA_NODE_BINARIES_URL="file://$CHANNEL" --set WA_RELEASE_KEYS="$CW/release-keys.txt" \
    --set WA_NODE_DISK_FLOOR_BYTES=0 \
    -- timeout 120 bash scripts/deploy.sh --reason "test-deploy-finds-release-without-cargo ($name)" > "$OUT" 2>&1
  rc=$?
  echo "[$name] deploy: exit $rc after $((SECONDS - started)) s"
  if grep -q 'cannot deploy from a turn running on the node' "$OUT"; then
    skip_all "the deploy's turn guard refused first (this row is running in a node turn)"
  fi
  # THE SAME GUARD, ITS OTHER ANSWER (04/12). Under a wa CLI session, with no sentinel supervising this scratch
  # install, deploy.sh refuses as a CLI turn before it reaches the release lookup this row judges. Measured: red in
  # every proof a session started, `pass` in health's run of the same commit (1eb447cea) - so a branch whose diff
  # never reaches this row was charged for it. The row says it could not judge here; health is where it is judged.
  if grep -q 'deploying from a CLI turn needs a sentinel supervising the node' "$OUT"; then
    skip_all "the deploy's turn guard refused first (this row is running under a wa CLI session, and no sentinel supervises the scratch install)"
  fi
  DEPLOY_RC=$rc
}
said() { grep -qF -- "$1" "$OUT" && echo 1 || echo 0; }
not_said() { grep -qF -- "$1" "$OUT" && echo 0 || echo 1; }
dump() { echo "--- [$1] deploy output (head) ---"; head -60 "$OUT"; }

# ---- case 1: the release is found and DOWNLOADED ------------------------------------------------------------------
run_case found
# THE COMPONENTS QUESTION IS THE FIXTURE'S (11/12, the block above): if the deploy ever asks a real channel for
# components-<this tree's lock> again, THIS check is the one that says so by name - and the six checks below would
# fail behind it, exactly as they did in eight landing-gate proofs.
COMPONENTS_LOCAL=1
[ "$(said 'component_not_installable')" = 1 ] && COMPONENTS_LOCAL=0
[ "$(said 'components_unknown')" = 1 ] && COMPONENTS_LOCAL=0
ok "$COMPONENTS_LOCAL" "[found] the fixture answered the deploy's components question (no component_not_installable, no components_unknown)" \
  "$(grep -m1 -E 'component_not_installable|components_unknown' "$OUT" | cut -c1-200)"
ok "$(said "looking for a published binary for ${C2:0:9}")" "[found] the deploy reached the release lookup for its tip ${C2:0:12}" \
  "$(grep -m3 -E 'refused|fail' "$OUT" | tr '\n' ' ')"
ok "$(not_said 'node_lua_inputs_unavailable')" "[found] the lookup can read the tip's Lua-tree digest (no node_lua_inputs_unavailable)" \
  "$(grep -m1 'node_lua_inputs_unavailable' "$OUT")"
ok "$(said "verified against node-$SHORT, the build of $SHORT")" "[found] it takes node-$SHORT, the published build that covers ${C2:0:12}" \
  "$(grep -m2 -E 'binary|release' "$OUT" | tr '\n' ' ')"
CACHED="$(find "$W/found" -path "*/$SHORT/$TRIPLE/.complete" 2>/dev/null | head -1)"
ok "$([ -n "$CACHED" ] && grep -q "^$SHORT $TRIPLE " "$CACHED" && echo 1)" \
  "[found] the bytes were DOWNLOADED and verified into the node-binary cache (${CACHED#"$W"/})" \
  "no verified cache entry for node-$SHORT/$TRIPLE under $W/found"
ok "$(not_said 'deploy: building')" "[found] the deploy never started a build (no 'deploy: building')"
ok "$(not_said 'cargo_unavailable')" "[found] and never asked for cargo (no cargo_unavailable)" \
  "$(grep -m1 'cargo_unavailable' "$OUT" | cut -c1-160)"
[ "$failed" -gt 0 ] && dump found
echo "[found] after the download the deploy stopped at: $(grep -v '^\s*$' "$OUT" | tail -1 | cut -c1-200)"

# ---- case 2: lua-tree.sh is not beside node-binaries.sh -> a NAMED refusal, never a silent build --------------------
# (Fable 03/12: the silent downgrade "no published binary -> source build" WAS B2.)
f2=$failed
run_case no-lua-tree
# The negative checks below only mean something for a deploy that REACHED the lookup.
ok "$(said "looking for a published binary for ${C2:0:9}")" "[no-lua-tree] the deploy reached the release lookup for its tip ${C2:0:12}" \
  "$(grep -m3 -E 'refused|fail' "$OUT" | tr '\n' ' ')"
ok "$(said 'node_lua_tree_lib_missing: lua-tree.sh is not beside node-binaries.sh, so a release cannot be matched')" \
  "[no-lua-tree] the lookup stops with the lib's name" "$(grep -m2 -E 'binary:|refused' "$OUT" | cut -c1-200 | tr '\n' ' ')"
ok "$(said 'refused(prebuilt_binary_refused)')" "[no-lua-tree] and the deploy refuses by name (refused(prebuilt_binary_refused))" \
  "$(grep -m1 'refused' "$OUT" | cut -c1-200)"
ok "$([ "$DEPLOY_RC" != 0 ] && echo 1)" "[no-lua-tree] with a non-zero exit ($DEPLOY_RC)"
ok "$(not_said 'deploy: building')" "[no-lua-tree] no build was started (no 'deploy: building')"
ok "$(not_said 'no published binary for this commit; building this tree')" "[no-lua-tree] no 'no published binary -> building this tree' downgrade"
ok "$(not_said 'cargo_unavailable')" "[no-lua-tree] cargo was never asked for (no cargo_unavailable)"
[ "$failed" -gt "$f2" ] && dump no-lua-tree
echo "[no-lua-tree] the deploy stopped at: $(grep -m1 'refused(' "$OUT" | cut -c1-260)"

if [ "$failed" -gt 0 ]; then
  echo "test-deploy-finds-release-without-cargo: FAILED ($failed of $checks)"
  exit 1
fi
echo "test-deploy-finds-release-without-cargo: ok ($checks checks)"

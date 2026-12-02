#!/usr/bin/env bash
# A RUN EXECUTES A PINNED COPY OF WHAT IT BUILT (mission three-flakies-at-the-source, second commit).
#
# MEASURED, 15:00:41Z: the mcp suite lost its own fresh binary mid-run and 76 Lua rows answered
#   env: '/home/victor/.wasm-agent/build/target/wt-c1e72e1baa35/release/wa': No such file or directory   (exit 127)
# with the run executing exactly that path. A row execs a PATH, and a path is something another process can take
# away: `cargo build --release` after a source change REPLACES release/wa (measured here: same directory inode, a
# new file inode), `cargo test --no-run --release` alone leaves it untouched, and the onebuild cap deletes whole
# build roots whose lock is not held (its own logs on this node: `deleted wt-9f58a53da99a`, `deleted
# wt-af7a6a92565b`), while the build root is per WORKTREE - every run in one worktree builds into it.
#
# SO THE FIX IS NOT "who removed it": the run pins what it built, once, in its own scratch
# (scripts/lib/fast-pin.sh, wa_fast_pin_run; scripts/fast.sh calls it right after the build). This row judges that
# function where it ships: a build root of its own, the pin, the BUILD ROOT DELETED, and then the two answers that
# matter - the unpinned path is gone (the 15:00:41Z failure, reproduced) and the pinned copy still runs a node.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT" || exit 2
BIN="${WA_BIN:-$ROOT/rust/target/release/wa}"
[ -x "$BIN" ] || BIN="$(command -v wa || true)"
[ -x "$BIN" ] || { echo 'SKIP test-fast-pin: no wa binary to pin (set WA_BIN)'; exit 0; }
. scripts/lib/scratch-home.sh
WA_ROOT="${WA_TEST_ROOT:-$(wa_scratch_root fast-pin)}" || exit 2
W="$(wa_test_workdir "$WA_ROOT" fast-pin)" || exit 2
cleanup() { local s=$?; set +e; rm -rf "$W"; exit $s; }
trap cleanup EXIT
fail() { echo "test-fast-pin: $*" >&2; exit 1; }

. scripts/lib/fast-pin.sh
command -v wa_fast_pin_run >/dev/null 2>&1 || fail 'scripts/lib/fast-pin.sh defines no wa_fast_pin_run'

# A BUILD ROOT OF THIS ROW'S OWN, in the shape the runner builds into: <root>/release/<bins> and a component set.
BUILD="$W/build"
mkdir -p "$BUILD/release" "$BUILD/components" || fail 'cannot make the fixture build root'
bin_dir=$(dirname -- "$BIN")
cp -f --reflink=auto "$BIN" "$BUILD/release/wa" 2>/dev/null || cp -f "$BIN" "$BUILD/release/wa" || fail "cannot copy $BIN"
companions=0
for name in wa-term wa-sentinel wa-operations-supervisor; do
  [ -f "$bin_dir/$name" ] || continue
  { cp -f --reflink=auto "$bin_dir/$name" "$BUILD/release/$name" 2>/dev/null || cp -f "$bin_dir/$name" "$BUILD/release/$name"; } \
    && companions=$((companions + 1))
done
printf 'component fixture, not a real wasm: this row judges the copy\n' > "$BUILD/components/graph.wasm"
printf '{"name":"graph"}\n' > "$BUILD/components/graph.json"
sha_before=$(sha256sum "$BUILD/release/wa" | cut -d' ' -f1)

# (1) THE SHIPPED PIN, on that build root
wa_fast_pin_run "$W/work" "$BUILD/release/wa" "$BUILD/release" || fail 'the shipped pin refused a build root it was just handed'
pinned=${WA_FAST_PINNED:-}
[ -n "$pinned" ] && [ -x "$pinned" ] || fail "the pin answered [$pinned], which is not an executable"
case "$pinned" in "$W/work/bin/wa") ;; *) fail "the pin put the binary at $pinned, not inside the run's own scratch ($W/work/bin/wa)" ;; esac
[ -L "$pinned" ] && fail "$pinned is a LINK: a link follows whatever the build root does next, which is the failure this pin exists to end"
[ "$(stat -c %i "$pinned" 2>/dev/null || echo a)" != "$(stat -c %i "$BUILD/release/wa" 2>/dev/null || echo b)" ] \
  || fail 'the pinned binary and the build root share an inode: a hardlink is not a copy'
cmp -s "$BUILD/release/wa" "$pinned" || fail 'the pinned binary is not the bytes the build produced'
[ "$(sha256sum "$pinned" | cut -d' ' -f1)" = "$sha_before" ] || fail 'the pinned binary is not the bytes the build produced (sha256 differs)'
[ "$WA_FAST_PINNED_FILES" -ge 1 ] || fail "the pin counted $WA_FAST_PINNED_FILES file(s)"
if [ "$companions" -gt 0 ]; then
  for name in wa-term wa-sentinel wa-operations-supervisor; do
    [ -f "$BUILD/release/$name" ] || continue
    [ -x "$W/work/bin/$name" ] || fail "$name was in the build root and is not pinned beside the binary: the node looks for it there"
  done
fi

# (2) THE COMPONENTS, the same way
components=$(wa_fast_pin_components "$BUILD/components" "$W/work")
[ "$components" = "$W/work/bin/components" ] || fail "the components were not pinned: the pin answered [$components]"
[ -f "$components/graph.wasm" ] || fail 'the pinned component set does not hold the component the build produced'
[ "$(cat "$components/graph.wasm")" = "$(cat "$BUILD/components/graph.wasm")" ] || fail 'the pinned component is not the bytes the build produced'

# (3) THE BUILD ROOT GOES - cap eviction, a relink, another run, a hand: the same end state
rm -rf "$BUILD"
[ -e "$BUILD/release/wa" ] && fail 'the fixture build root is still there, so nothing was measured'

# (3a) THE UNPINNED PATH IS GONE. This is 15:00:41Z, reproduced: a row that execs the build root's path.
unpinned="$W/nothing/../build/release/wa"
out=$(WASM_AGENT_HOME="$W/home-unpinned" WASM_AGENT_MANAGED=0 "$BUILD/release/wa" --version 2>&1); code=$?
[ "$code" = 0 ] && fail "the build root's binary still answers after the deletion: nothing was measured"
case "$out" in
  *'No such file'*|*'not found'*) ;;
  *) fail "the unpinned path failed in some other way (exit $code): $out" ;;
esac

# (3b) THE PINNED COPY IS GREEN: a real node, on the same deletion.
mkdir -p "$W/home" || fail 'cannot make a scratch home'
wa_scratch_home_guard "$W/home" || exit 2
out=$(WASM_AGENT_HOME="$W/home" WASM_AGENT_LUA_ROOT="$ROOT" WASM_AGENT_MANAGED=0 WASM_AGENT_RENDEZVOUS="" WASM_AGENT_RELAY="" \
  timeout 60 "$pinned" --db "$W/home/t.db" nodes list 2>&1)
code=$?
[ "$code" = 0 ] || fail "the pinned copy did not run a node after the build root was deleted (exit $code): $out"
case "$out" in *'"node_id"'*) ;; *) fail "the pinned copy answered nothing a node answers: $out" ;; esac
[ -x "$pinned" ] || fail 'the pinned copy went with the build root: it was not a copy'

printf 'test-fast-pin: ok (the pin took %s file(s) and the component set after the build; the build root was deleted, the unpinned path then answered No such file - the 15:00:41Z failure - and the pinned copy still ran a node)\n' "$WA_FAST_PINNED_FILES"

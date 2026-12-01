#!/bin/bash
# A SENTINEL ACTS ONLY ON THE HOME IT IS INSTALLED IN (Fable 01/12).
#
# MEASURED 30/11 23:14Z and 23:15Z: a scratch install proof's cleanup ran `<scratch>/install/wa-sentinel stop` from a
# shell whose HOME was the operator's. The copy resolved the LIVE home: it wrote ~/.wasm-agent/sentinel/stop and asked
# the live unit manager to stop wa-sentinel.service ("supervisor-stop ... sentinel stop went to the unit manager",
# twice in the live sentinel.log), and the live sentinel stayed down until 01/12 01:15Z.
#
# WHAT THIS ROW PINS, on the real binary and fixture homes (never the operator's): the home's box records its owner
# (<home>/.wasm-agent/sentinel/owner), and a sentinel that is not it is refused (exit 2, refused(foreign_home)) for
# stop, start, watch and request even with WA_INSTALL_DIR naming its own dir - no stop file, no request, no owner
# change, no manager action. A home with no record is claimed by its installed sentinel, never by a copy calling
# first; a fresh home is claimed by its first caller, and then only by it.
#
# Hermetic: temp directories only, systemctl is a stub on PATH that logs. Skips (exit 0) when no binary can be had.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT=$PWD
SKIP() { echo "sentinel-foreign-home: SKIP ($*)"; exit 0; }
FAIL() { echo "sentinel-foreign-home: FAIL $*"; exit 1; }
pass=0; ok() { pass=$((pass + 1)); echo "ok - $*"; }

SENTINEL=${WA_SENTINEL_BIN:-}
if [ -z "$SENTINEL" ] || [ ! -x "$SENTINEL" ]; then
  CARGO=$(command -v cargo 2>/dev/null || true)
  [ -z "$CARGO" ] && [ -x "$HOME/.cargo/bin/cargo" ] && CARGO="$HOME/.cargo/bin/cargo"
  [ -n "$CARGO" ] || SKIP 'no WA_SENTINEL_BIN and no cargo to build this tree'"'"'s sentinel'
  TARGET=${WA_SENTINEL_TARGET:-$ROOT/rust/target}
  CARGO_TARGET_DIR="$TARGET" "$CARGO" build --offline --manifest-path "$ROOT/rust/wa-sentinel/Cargo.toml" >"${TMPDIR:-/tmp}/sentinel-foreign-home-build.log" 2>&1 \
    || SKIP "this tree's wa-sentinel did not build (log ${TMPDIR:-/tmp}/sentinel-foreign-home-build.log)"
  SENTINEL="$TARGET/debug/wa-sentinel"
fi
[ -x "$SENTINEL" ] || SKIP "no sentinel binary at $SENTINEL"

W=$(mktemp -d "${TMPDIR:-/tmp}/sentinel-foreign-home.XXXXXX") || FAIL 'no temp dir'
trap 'rm -rf "$W"' EXIT
COPY="$W/scratch/install"; mkdir -p "$COPY" "$W/bin"; cp "$SENTINEL" "$COPY/wa-sentinel"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/systemctl-calls.log"\nexit 0\n' "$W" > "$W/bin/systemctl"; chmod +x "$W/bin/systemctl"
mkhome() { mkdir -p "$1/.local/bin"; cp "$SENTINEL" "$1/.local/bin/wa-sentinel"; }
# The incident's environment plus the one variable most scratch scripts export: WA_INSTALL_DIR names the scratch install.
run() { local home=$1; shift; env -i PATH="$W/bin:/usr/bin:/bin" HOME="$home" WA_INSTALL_DIR="$COPY" WA_SENTINEL_UNIT=wa-sentinel-fixture.service timeout 20 "$@" 2>&1; }
owner_of() { head -1 "$1/.wasm-agent/sentinel/owner" 2>/dev/null; }
refused_clean() { # <home> <what> <rc> <out> <owner before>
  [ "$3" = 2 ] && printf '%s' "$4" | grep -q 'refused(foreign_home)' || FAIL "$2 must be refused (exit 2, foreign_home): rc $3: $4"
  [ ! -e "$1/.wasm-agent/sentinel/stop" ] || FAIL "$2 wrote the home's stop file"
  [ -z "$(ls -A "$1/.wasm-agent/sentinel/requests" 2>/dev/null)" ] || FAIL "$2 wrote a request into the home's box"
  [ "$(owner_of "$1")" = "$5" ] || FAIL "$2 changed the home's owner record: '$(owner_of "$1")', was '$5'"
  if [ -f "$W/systemctl-calls.log" ] && grep -vqE '^(--user )?show ' "$W/systemctl-calls.log"; then
    FAIL "$2 asked the unit manager to act: $(cat "$W/systemctl-calls.log")"
  fi
}

# 1. A HOME WITH A RECORDED OWNER: a copy is refused for every place-ruled verb, WA_INSTALL_DIR notwithstanding.
H="$W/live"; mkhome "$H"; mkdir -p "$H/.wasm-agent/sentinel"
OWNER="$(cd "$H/.local/bin" && pwd -P)/wa-sentinel"; printf '%s\nfixture\n' "$OWNER" > "$H/.wasm-agent/sentinel/owner"
for verb in stop start watch "request restart --reason fixture"; do
  rm -f "$W/systemctl-calls.log"
  # shellcheck disable=SC2086
  out=$(run "$H" "$COPY/wa-sentinel" $verb); rc=$?
  refused_clean "$H" "a scratch copy's \"$verb\" (WA_INSTALL_DIR=the copy's dir) against a home with a recorded owner" "$rc" "$out" "$OWNER"
  printf '%s' "$out" | grep -q "$OWNER" || FAIL "the refusal must name the recorded owner: $out"
  ok "recorded owner: a scratch copy's $verb is refused with WA_INSTALL_DIR set - no stop file, no request, no manager action"
done
out=$(run "$H" "$H/.local/bin/wa-sentinel" stop); printf '%s' "$out" | grep -q foreign_home && FAIL "the recorded owner was refused: $out"
ok "recorded owner: the owner itself is not refused"

# 2. A HOME WITH NO RECORD (migration): claimed by its installed sentinel, never by a copy that calls first.
M="$W/unrecorded"; mkhome "$M"
rm -f "$W/systemctl-calls.log"
out=$(run "$M" "$COPY/wa-sentinel" stop); rc=$?
refused_clean "$M" "a scratch copy's stop against an unrecorded home with an installed sentinel" "$rc" "$out" ""
ok "no record: a copy calling first is refused and records nothing"
out=$(run "$M" "$M/.local/bin/wa-sentinel" stop); printf '%s' "$out" | grep -q foreign_home && FAIL "the home's installed sentinel was refused: $out"
[ "$(owner_of "$M")" = "$(cd "$M/.local/bin" && pwd -P)/wa-sentinel" ] || FAIL "the installed sentinel did not claim the home: '$(owner_of "$M")'"
ok "no record: the home's installed sentinel claims it"

# 3. A FRESH HOME (no record, nothing installed): the first caller claims it, and then only it.
F="$W/fresh"; mkdir -p "$F"
out=$(run "$F" "$COPY/wa-sentinel" stop); printf '%s' "$out" | grep -q foreign_home && FAIL "a fresh home was refused: $out"
[ "$(owner_of "$F")" = "$(cd "$COPY" && pwd -P)/wa-sentinel" ] || FAIL "the first caller did not claim the fresh home: '$(owner_of "$F")'"
mkdir -p "$W/other"; cp "$SENTINEL" "$W/other/wa-sentinel"
out=$(run "$F" "$W/other/wa-sentinel" stop); rc=$?
[ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'refused(foreign_home)' || FAIL "a second sentinel against a claimed fresh home must be refused: rc $rc: $out"
ok "fresh home: the first caller claims it and a second sentinel is refused"

# 4. A WATCHER WHOSE BOX IS REMOVED EXITS (law 3, 01/12): measured, a row removed its scratch home under a running
# watcher, which ran on - every tick recreated the box, so a stop file could never be seen. The row starts one in a
# fresh home, removes the home, and the watcher must be gone within the bound; the row's own cleanup stops it by the
# pid it started, never by a pattern.
B="$W/boxgone"; mkdir -p "$B"
env -i PATH="$W/bin:/usr/bin:/bin" HOME="$B" WASM_AGENT_PORT=18977 WASM_AGENT_CLIENT_PORT=18978 WA_SENTINEL_AUTOSTART=0 WA_SENTINEL_SUPERVISOR=none \
  WA_SENTINEL_UNIT=wa-sentinel-fixture.service "$COPY/wa-sentinel" watch > "$W/boxgone.log" 2>&1 &
WPID=$!
trap 'kill "$WPID" 2>/dev/null; rm -rf "$W"' EXIT
for _ in $(seq 100); do [ -f "$B/.wasm-agent/sentinel/sentinel.pid" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.1; done
kill -0 "$WPID" 2>/dev/null || FAIL "the fixture watcher did not start: $(tail -3 "$W/boxgone.log")"
rm -rf "$B"
gone=no; for _ in $(seq 200); do kill -0 "$WPID" 2>/dev/null || { gone=yes; break; }; sleep 0.1; done
[ "$gone" = yes ] || FAIL "a watcher whose box was removed is still running 20 s later (pid $WPID): $(tail -3 "$W/boxgone.log")"
grep -q 'node on port 18977' "$W/boxgone.log" || FAIL "the fixture watcher did not watch its own port (never the live 8799): $(grep 'node on port' "$W/boxgone.log")"
grep -q 'my box is gone' "$W/boxgone.log" || FAIL "the watcher exited without saying why: $(tail -3 "$W/boxgone.log")"
ok "a watcher whose box is removed exits by itself and says why"

echo "sentinel-foreign-home: $pass checks passed"

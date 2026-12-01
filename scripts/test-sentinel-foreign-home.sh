#!/bin/bash
# A SENTINEL ACTS ONLY ON THE HOME IT IS INSTALLED IN (Fable 01/12).
#
# MEASURED 30/11 23:14Z and 23:15Z: a scratch install proof's cleanup ran `<scratch>/install/wa-sentinel stop` from a
# shell whose HOME was the operator's. The copy resolved the LIVE home: it wrote ~/.wasm-agent/sentinel/stop and asked
# the live unit manager to stop wa-sentinel.service ("supervisor-stop ... sentinel stop went to the unit manager",
# twice in the live sentinel.log), and the live sentinel stayed down until 01/12 01:15Z.
#
# WHAT THIS ROW PINS, on the real binary and a fixture home (never the operator's): a copy of the sentinel outside the
# home's install directory is refused (exit 2, refused(foreign_home)) for stop, start and request - no stop file, no
# request file, no call to the unit manager - while the home's own installed sentinel is not refused, and a home with
# no installed sentinel is not refused either.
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
H="$W/home"; INST="$H/.local/bin"; COPY="$W/scratch/install"
mkdir -p "$INST" "$COPY" "$W/bin" "$W/fresh"
cp "$SENTINEL" "$INST/wa-sentinel"; cp "$SENTINEL" "$COPY/wa-sentinel"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/systemctl-calls.log"\nexit 0\n' "$W" > "$W/bin/systemctl"; chmod +x "$W/bin/systemctl"
run() { env -i PATH="$W/bin:/usr/bin:/bin" HOME="$1" WA_SENTINEL_UNIT=wa-sentinel-fixture.service timeout 30 "${@:2}" 2>&1; }

for verb in stop start "request restart --reason fixture"; do
  rm -f "$W/systemctl-calls.log"
  # shellcheck disable=SC2086
  out=$(run "$H" "$COPY/wa-sentinel" $verb); rc=$?
  [ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'refused(foreign_home)' \
    || FAIL "a scratch copy's \"$verb\" against another home's install must be refused (exit 2, foreign_home): rc $rc: $out"
  printf '%s' "$out" | grep -q "$INST/wa-sentinel" || FAIL "the refusal must name the home's own sentinel: $out"
  [ ! -e "$H/.wasm-agent/sentinel/stop" ] || FAIL "\"$verb\" from the copy wrote the home's stop file"
  [ -z "$(ls -A "$H/.wasm-agent/sentinel/requests" 2>/dev/null)" ] || FAIL "\"$verb\" from the copy wrote a request into the home's box"
  # Only the ExecStart question (`show ... -p ExecStart`) may reach the manager; never stop/start/restart.
  if [ -f "$W/systemctl-calls.log" ] && grep -vqE '^(--user )?show ' "$W/systemctl-calls.log"; then
    FAIL "\"$verb\" from the copy asked the unit manager to act: $(cat "$W/systemctl-calls.log")"
  fi
  ok "a scratch copy's $verb is refused: no stop file, no request, no manager action"
done

out=$(run "$H" "$INST/wa-sentinel" stop); rc=$?
printf '%s' "$out" | grep -q 'foreign_home' && FAIL "the home's own sentinel was refused: $out"
ok "the home's own installed sentinel is not refused (rc $rc)"

out=$(run "$W/fresh" "$COPY/wa-sentinel" stop); rc=$?
printf '%s' "$out" | grep -q 'foreign_home' && FAIL "a home with no installed sentinel was refused: $out"
ok "a home with no installed sentinel is not refused (rc $rc)"

echo "sentinel-foreign-home: $pass checks passed"

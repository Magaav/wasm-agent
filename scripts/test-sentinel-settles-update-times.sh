#!/usr/bin/env bash
# A RESULT CARRYING THE UPDATE'S TIMES IS STILL "INSTALLED" TO THE REAL SENTINEL (C3, Fable 03/12).
#
#   bash scripts/test-sentinel-settles-update-times.sh
#   WA_SENTINEL_RELEASED=<path> WA_SENTINEL_INSTALLED=<path> bash scripts/test-sentinel-settles-update-times.sh
#
# deploy.sh's write_result now adds at_epoch / idle_wait_s / healthy_epoch to deploy-result.json and to
# deploy-protocol/<id>/result.json - files the SENTINEL reads to settle a deploy. A reader that refused unknown
# members would turn every install into a failure. The Rust readers parse into serde_json::Value and index by name
# (deploy_outcome.rs installer_result, sentinel_return.rs, installer_outcome.rs, deploy_protocol.rs - no
# deny_unknown_fields), and this row proves it on the BINARIES that will read the file, not on the source:
#   (a) the released sentinel node-058588afa171 (the factory's artifact tree),
#   (b) the sentinel installed on this machine (a staged node keeps its sentinel across a Lua/script-only update).
# For each: a COPY of the binary on a scratch home (HOME, WASM_AGENT_HOME, XDG_CONFIG_HOME all scratch; a stub
# `systemctl` first on PATH so no unit manager is ever asked; WA_SENTINEL_UNIT names no unit; an unused port; a
# stub `wa` that exits 1), a pending deploy-outcome record, and a result written by deploy.sh's OWN write_result
# with the three members - one of them with a detail that ends in "}" (the ${record%\}} splice). `wa-sentinel watch`
# settles unreported deploys at start (deploy_outcome::sweep); the row reads the settled record: outcome "success"
# (Verdict::Installed), never "failure". The watcher is stopped and waited for; nothing outside the scratch is touched.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
checks=0
fail() { echo "FAIL test-sentinel-settles-update-times: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
RELEASED="${WA_SENTINEL_RELEASED:-$HOME/wasm-agent/checkout/.git/wa-factory/artifact-tree/build/node-binaries/wa-sentinel-x86_64-unknown-linux-gnu-058588afa171}"
INSTALLED="${WA_SENTINEL_INSTALLED:-$HOME/.local/bin/wa-sentinel}"
BASE="$HOME/.wasm-agent/tmp"; mkdir -p "$BASE" || fail "no $BASE"
WORK="$(mktemp -d "$BASE/sentinel-settle-XXXXXX")" || fail "no scratch directory"
TOKEN="wa-sentinel-settle-$$-$RANDOM"
cleanup() {
  for _ in $(seq 1 50); do grep -lsa "WA_ROW_TOKEN=$TOKEN" /proc/[0-9]*/environ >/dev/null 2>&1 || break; sleep 0.1; done
  rm -rf "$WORK"
}
trap cleanup EXIT
valid() { python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null; }
WR="$(sed -n '/^write_result() {/,/^}/p' scripts/deploy.sh)"
[ -n "$WR" ] || fail "write_result not found in deploy.sh"
printf '%s' "$WR" | grep -q 'wa_update_times_json' || fail "write_result does not carry the times (nothing to prove)"
ok

# <label> <sentinel binary>
prove() {
  local label="$1" bin="$2" S H INS SD now id1 id2 pid out
  [ -f "$bin" ] || fail "($label) no sentinel binary at $bin"
  S="$WORK/$label"; H="$S/home"; INS="$H/.local/bin"; SD="$H/.wasm-agent/sentinel"
  mkdir -p "$INS" "$SD/deploy-outcome" "$S/xdg" "$S/fakebin" || fail "($label) scratch"
  cp "$bin" "$INS/wa-sentinel" && chmod +x "$INS/wa-sentinel" || fail "($label) copy"
  printf '#!/bin/sh\nexit 1\n' > "$INS/wa"; chmod +x "$INS/wa"
  printf '#!/bin/sh\nexit 0\n' > "$S/fakebin/systemctl"; chmod +x "$S/fakebin/systemctl"
  printf 'commit=c0ffeec0ffeec0ffeec0ffeec0ffeec0ffeec0ff\nvia=upgrade.sh\n' > "$INS/installed.txt"
  now="$(date +%s)"; id1="$((now - 60))000000000-c3times"; id2="$((now - 59))000000000-c3brace"; id3="$((now - 58))000000000-c3failed"
  printf 'idle_wait_s=40\nhealthy_epoch=%s\n' "$((now - 5))" > "$INS/upgrade-times.txt"
  for id in "$id1" "$id2" "$id3"; do
    printf '{"schema":1,"id":"%s","session":"","prompt":"","reason":"c3 row","requested_at":%s,"installer_pid":null,"started_at":%s,"state":"pending","outcome":null,"detail":"","settled_at":null,"notice":null}\n' \
      "$id" "$((now - 60))" "$((now - 50))" > "$SD/deploy-outcome/$id.json"
  done
  # deploy.sh's own write_result, once per request: the second detail ends in "}"
  for pair in "$id1|installed c0ffeec0; watcher 4242" "$id2|installed c0ffeec0; watcher {4242}"; do
    out="$( INSTALL_DIR="$INS" SENTINEL_CONFIG="$H/.wasm-agent" REQUEST_ID="${pair%%|*}" COMMIT=c0ffeec0 REASON="c3 row" EXPECTED_SHA="" \
      bash -c ". scripts/lib/update-times.sh; wa_phases_json() { printf '[]'; }; $WR
      write_result true \"\$1\"" _ "${pair#*|}" 2>&1 )" || fail "($label) write_result: $out"
  done
  # the control: the same members on a FAILED result settle as a failure - the settle really reads the file
  out="$( INSTALL_DIR="$INS" SENTINEL_CONFIG="$H/.wasm-agent" REQUEST_ID="$id3" COMMIT=c0ffeec0 REASON="c3 row" EXPECTED_SHA="" \
    bash -c ". scripts/lib/update-times.sh; wa_phases_json() { printf '[]'; }; $WR
    write_result false 'the new binary did not come up'" 2>&1 )" || fail "($label) write_result false: $out"
  for id in "$id1" "$id2"; do
    f="$SD/deploy-protocol/$id/result.json"
    valid < "$f" || fail "($label) $f is not JSON: $(cat "$f")"
    grep -q '"idle_wait_s":40,"healthy_epoch":[0-9]*' "$f" && grep -q '"at_epoch":[0-9]' "$f" || fail "($label) $f lacks the times: $(cat "$f")"
  done
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["detail"]=="installed c0ffeec0; watcher {4242}", d["detail"]' \
    "$SD/deploy-protocol/$id2/result.json" || fail "($label) a detail ending in } did not survive the splice: $(cat "$SD/deploy-protocol/$id2/result.json")"
  ok
  # the real binary, a copy, on the scratch home only
  ( cd "$S" && exec env -i PATH="$S/fakebin:/usr/bin:/bin" HOME="$H" WASM_AGENT_HOME="$H" XDG_CONFIG_HOME="$S/xdg" \
      XDG_RUNTIME_DIR="$S/xdg" WA_INSTALL_DIR="$INS" WA_SENTINEL_UNIT="wa-sentinel-c3-row-none.service" \
      WASM_AGENT_PORT=18997 WASM_AGENT_CLIENT_PORT=18998 WA_ROW_TOKEN="$TOKEN" \
      timeout 20 "$INS/wa-sentinel" watch ) > "$S/watch.out" 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do
    grep -q '"state": *"settled"' "$SD/deploy-outcome/$id1.json" 2>/dev/null && grep -q '"state": *"settled"' "$SD/deploy-outcome/$id2.json" 2>/dev/null \
      && grep -q '"state": *"settled"' "$SD/deploy-outcome/$id3.json" 2>/dev/null && break
    sleep 0.1
  done
  : > "$SD/stop" 2>/dev/null; touch "$H/.wasm-agent/sentinel/stop" 2>/dev/null
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  for id in "$id1" "$id2"; do
    python3 - "$SD/deploy-outcome/$id.json" <<'PY' || fail "($label) the sentinel did not settle $id as installed: $(cat "$SD/deploy-outcome/$id.json") -- watch said: $(head -c 1500 "$S/watch.out")"
import json, sys
r = json.load(open(sys.argv[1]))
assert r["state"] == "settled", r
assert r["outcome"] == "success", r
PY
    ok
  done
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); assert r["state"]=="settled" and r["outcome"]=="failure", r' "$SD/deploy-outcome/$id3.json" \
    || fail "($label) the failed control did not settle as failure: $(cat "$SD/deploy-outcome/$id3.json")"
  ok
  echo "  ($label) $(basename "$bin") ($(sha256sum "$bin" | cut -c1-12)): two settled as success, the control as failure - $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["detail"][:70])' "$SD/deploy-outcome/$id2.json")"
}

prove released "$RELEASED"
prove installed "$INSTALLED"
echo "sentinel settles update times ok: $checks checks (two real sentinel binaries, copies on a scratch home)"

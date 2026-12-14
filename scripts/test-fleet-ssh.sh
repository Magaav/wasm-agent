#!/usr/bin/env bash
# Rows for fleet SSH recovery (docs/VAULT.md "Fleet SSH recovery"): `wa vault fleet ...` and `wa ssh`.
#
# Scratch only. Throwaway sshd instances on random loopback ports (key-only auth, their own host keys and
# authorized_keys in the scratch dir), scratch vault dirs under a passphrase-file keystore, and a stub
# roster standing in for `wa nodes --json` (WA_FLEET_NODES_BIN). It never reads or writes ~/.ssh, never
# opens the node's vault, never reaches a real node.
#
#   bash scripts/test-fleet-ssh.sh     (builds nothing: WA_VAULT_BIN - the wa-vault binary or the node's
#                                       wa - else rust/target/debug/wa-vault; exit 77 = skipped)
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${WA_VAULT_BIN:-$ROOT/rust/target/debug/wa-vault}
SSHD=${WA_TEST_SSHD:-/usr/bin/sshd}
[ -x "$BIN" ] || { echo "SKIP wa-vault binary missing: $BIN (cargo build --manifest-path rust/Cargo.toml -p wa-vault)"; exit 77; }
[ -x "$SSHD" ] || { echo "SKIP sshd missing: $SSHD"; exit 77; }
ssh -Q kex | grep -qx mlkem768x25519-sha256 || { echo "SKIP local ssh lacks mlkem768x25519-sha256"; exit 77; }

S=$(mktemp -d "${TMPDIR:-/tmp}/wa-fleet-ssh.XXXXXX")
mkdir -p "$S/tmp" && chmod 700 "$S/tmp"
PIDS=()
cleanup() { for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$S"; }
trap cleanup EXIT
export TMPDIR="$S/tmp" WASM_AGENT_VAULT_KEYSTORE=passphrase WASM_AGENT_VAULT_PASSPHRASE=fleet-row-passphrase
ME=$(id -un)
OUT="$S/all-output.log"
pass=0 fail=0
row() { if [ "$1" = ok ]; then pass=$((pass + 1)); echo "PASS $2"; else fail=$((fail + 1)); echo "FAIL $2"; [ -n "${3:-}" ] && sed 's/^/    | /' "$3" | head -20; fi; }

# ---- roster stubs: what `wa nodes --json` answers on a master and on a guest ------------------------
roster() { # <local-name> <local-role>
  local nodes='' name role
  for pair in avell:master openclaw:master testnode:master nodeb:guest nodec:guest classic:guest apps-vnic:guest; do
    name=${pair%%:*} role=${pair#*:}
    local is_local=false
    [ "$name" = "$1" ] && { is_local=true; role=$2; }
    nodes="$nodes${nodes:+,}{\"name\":\"$name\",\"role\":\"$role\",\"local_node\":$is_local}"
  done
  printf '#!/bin/sh\necho %s\n' "'{\"nodes\":[$nodes]}'"
}
roster avell master > "$S/nodes-master"; roster apps-vnic guest > "$S/nodes-guest"
chmod +x "$S/nodes-master" "$S/nodes-guest"
M="$S/vault-master" G="$S/vault-guest"
# Both binaries answer `vault ...` and `ssh ...`: the standalone wa-vault and the node's own wa.
cmd() { if [ "$1" = ssh ]; then "$BIN" "$@"; else "$BIN" vault "$@"; fi; }
master() { WA_FLEET_NODES_BIN="$S/nodes-master" WASM_AGENT_VAULT_DIR="$M" cmd "$@"; }
guest() { WA_FLEET_NODES_BIN="$S/nodes-guest" WASM_AGENT_VAULT_DIR="$G" cmd "$@"; }
# run <file> <cmd...>: stdout+stderr into <file>, appended to the all-output log; exit code returned.
run() { local file=$1; shift; "$@" > "$file" 2>&1; local code=$?; cat "$file" >> "$OUT"; return $code; }

# ---- throwaway sshd ---------------------------------------------------------------------------------
sshd_start() { # <name> <port> [extra config line]
  local d="$S/sshd-$1"; mkdir -p "$d"
  [ -f "$d/hostkey" ] || ssh-keygen -q -t ed25519 -N '' -f "$d/hostkey"
  touch "$d/authorized_keys"; chmod 600 "$d/authorized_keys"
  { echo "Port $2"; echo "ListenAddress 127.0.0.1"; echo "HostKey $d/hostkey"; echo "PidFile $d/pid"
    echo "AuthorizedKeysFile $d/authorized_keys"; echo "PasswordAuthentication no"; echo "KbdInteractiveAuthentication no"
    echo "UsePAM no"; echo "StrictModes no"; [ -n "${3:-}" ] && echo "$3"; } > "$d/config"
  "$SSHD" -D -e -f "$d/config" > "$d/log" 2>&1 &
  PIDS+=($!); eval "SSHD_PID_$1=$!"
  for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$2") 2>/dev/null && return 0; sleep 0.1; done
  echo "sshd $1 did not listen"; return 1
}
port() { echo $((20000 + RANDOM % 30000)); }
PA=$(port); PB=$(port); PC=$(port)
sshd_start a "$PA" || exit 1
sshd_start c "$PC" "KexAlgorithms curve25519-sha256" || exit 1
# authorize <vault-fn> <node> <sshd-name>: the public lines enroll printed, through `fleet authorize`.
authorize() {
  grep -E "^ssh-(mldsa44-)?ed25519 .* wa-fleet-recovery $2" "$S/enroll-$2.out" | while read -r line; do
    "$1" fleet authorize --line "$line" --file "$S/sshd-$3/authorized_keys" >> "$OUT" 2>&1
  done
}

# 1. enrollment on a master prints no secret, makes the PQ key, probes PQ kex + PQ signatures
run "$S/enroll-testnode.out" master fleet enroll testnode --host 127.0.0.1 --user "$ME" --port "$PA"
code=$?
if [ $code = 0 ] && ! grep -q 'PRIVATE KEY' "$S/enroll-testnode.out" && grep -q 'key ssh-mldsa44-ed25519 SHA256:' "$S/enroll-testnode.out" \
  && grep -q 'auth pq' "$S/enroll-testnode.out" && grep -q 'wa-fleet-recovery testnode by:avell' "$S/enroll-testnode.out"; then
  row ok "enroll: ssh/testnode made in the vault, PQ auth probed, only public lines printed"
else row fail "enroll testnode (exit $code)" "$S/enroll-testnode.out"; fi
authorize master testnode a

# 2. wa ssh negotiates mlkem768x25519-sha256 + ssh-mldsa44-ed25519, first line says so
run "$S/ssh-testnode.out" master ssh testnode -- echo hello-remote
code=$?
first=$(head -1 "$S/ssh-testnode.out")
if [ $code = 0 ] && grep -qx hello-remote "$S/ssh-testnode.out" && echo "$first" | grep -q 'kex mlkem768x25519-sha256 (post-quantum), key ssh-mldsa44-ed25519 SHA256:'; then
  row ok "wa ssh testnode: $first"
else row fail "wa ssh testnode (exit $code)" "$S/ssh-testnode.out"; fi

# 3. a classical-only server is refused at enrollment, and at use when the server loses PQ after enrollment
run "$S/enroll-classic.out" master fleet enroll classic --host 127.0.0.1 --user "$ME" --port "$PC"
code=$?
if [ $code != 0 ] && grep -q 'kex_not_post_quantum:classic negotiated curve25519-sha256' "$S/enroll-classic.out"; then
  row ok "enroll against classical-only sshd refused: kex_not_post_quantum"
else row fail "classical enroll not refused (exit $code)" "$S/enroll-classic.out"; fi
sshd_start b "$PB" || exit 1
run "$S/enroll-nodeb.out" master fleet enroll nodeb --host 127.0.0.1 --user "$ME" --port "$PB"
authorize master nodeb b
kill "$SSHD_PID_b"; wait "$SSHD_PID_b" 2>/dev/null
sshd_start b "$PB" "KexAlgorithms curve25519-sha256" || exit 1
run "$S/ssh-nodeb.out" master ssh nodeb -- echo should-not-run
code=$?
if [ $code = 255 ] && grep -q '^wa ssh: kex_not_post_quantum:nodeb' "$S/ssh-nodeb.out" && ! grep -q should-not-run "$S/ssh-nodeb.out"; then
  row ok "wa ssh to a server that dropped PQ kex refused: $(grep -o 'kex_not_post_quantum:nodeb[^)]*)' "$S/ssh-nodeb.out")"
else row fail "classical server not refused at use (exit $code)" "$S/ssh-nodeb.out"; fi

# 4. --allow-classical-kex is recorded and every use warns once
run "$S/enroll-nodec.out" master fleet enroll nodec --host 127.0.0.1 --user "$ME" --port "$PC" --allow-classical-kex
code=$?
authorize master nodec c
run "$S/ssh-nodec.out" master ssh nodec -- echo classical-ok
scode=$?
warnings=$(grep -c '^wa ssh: WARNING nodec kex curve25519-sha256 is not post-quantum' "$S/ssh-nodec.out")
if [ $code = 0 ] && grep -q 'classical allowed (recorded)' "$S/enroll-nodec.out" && [ $scode = 0 ] && [ "$warnings" = 1 ] \
  && grep -qx classical-ok "$S/ssh-nodec.out" && head -1 "$S/ssh-nodec.out" | grep -q 'kex curve25519-sha256 (CLASSICAL)'; then
  row ok "allow-classical-kex: recorded at enrollment, use works with exactly one WARNING line"
else row fail "allow-classical path (enroll $code, ssh $scode, warnings $warnings)" "$S/ssh-nodec.out"; fi

# 5. a guest: no wa ssh, no fleet enrollment, never a sync target
run "$S/guest-ssh.out" guest ssh testnode -- echo nope
code=$?
[ $code = 255 ] && grep -q '^wa ssh: guest_no_ssh:apps-vnic' "$S/guest-ssh.out" && row ok "guest wa ssh refused: guest_no_ssh" || row fail "guest ssh (exit $code)" "$S/guest-ssh.out"
run "$S/guest-enroll.out" guest fleet enroll testnode --host 127.0.0.1 --user "$ME" --port "$PA"
code=$?
[ $code != 0 ] && grep -q 'guest_not_vault_member:apps-vnic' "$S/guest-enroll.out" && row ok "guest fleet enroll refused: guest_not_vault_member" || row fail "guest enroll (exit $code)" "$S/guest-enroll.out"
run "$S/share-guest.out" master fleet share testnode --to apps-vnic
code=$?
[ $code != 0 ] && grep -q 'guest_not_vault_member:apps-vnic' "$S/share-guest.out" && row ok "sync of a fleet entry to a guest refused: guest_not_vault_member" || row fail "share to guest (exit $code)" "$S/share-guest.out"
run "$S/share-master.out" master fleet share testnode --to openclaw
code=$?
[ $code != 0 ] && grep -q 'fleet_sync_not_landed: enroll on openclaw itself' "$S/share-master.out" && row ok "master-to-master sync: documented per-master fallback (fleet_sync_not_landed)" || row fail "share to master" "$S/share-master.out"
run "$S/grant-master.out" master fleet grant openclaw testnode
code=$?
[ $code != 0 ] && grep -q 'grant_not_a_guest:openclaw' "$S/grant-master.out" && row ok "a grant names a guest only (grant_not_a_guest)" || row fail "grant to master" "$S/grant-master.out"

# 6. a granted guest works; a revoked grant is refused
run "$S/grant.out" guest fleet grant apps-vnic testnode
run "$S/enroll-testnode.out" guest fleet enroll testnode --host 127.0.0.1 --user "$ME" --port "$PA"
code=$?
grep -q 'grant:apps-vnic' "$S/enroll-testnode.out" || code=99
authorize guest testnode a
run "$S/guest-granted.out" guest ssh testnode -- echo granted-ok
scode=$?
if [ $code = 0 ] && [ $scode = 0 ] && grep -qx granted-ok "$S/guest-granted.out"; then row ok "granted guest reaches its granted target"
else row fail "granted guest (enroll $code, ssh $scode)" "$S/guest-granted.out"; fi
run "$S/guest-other.out" guest ssh nodeb -- echo nope
grep -q '^wa ssh: guest_no_ssh:apps-vnic' "$S/guest-other.out" && row ok "a grant is per target: guest still refused for nodeb" || row fail "grant leaked to another target" "$S/guest-other.out"
run "$S/revoke.out" guest fleet revoke apps-vnic testnode
run "$S/guest-revoked.out" guest ssh testnode -- echo nope
code=$?
if [ $code = 255 ] && grep -q '^wa ssh: guest_no_ssh:apps-vnic' "$S/guest-revoked.out" && grep -q 'ssh/testnode: deleted' "$S/revoke.out" \
  && ! guest list | grep -q '^ssh/testnode'; then row ok "revoked grant refused (guest_no_ssh) and the granted entry is deleted"
else row fail "revoke (exit $code)" "$S/guest-revoked.out"; fi

# 7. named refusals: missing entry, sealed vault
run "$S/missing.out" master ssh avell -- true
grep -q '^wa ssh: fleet_entry_missing:avell' "$S/missing.out" && row ok "missing entry refused: fleet_entry_missing" || row fail "missing entry" "$S/missing.out"
run "$S/sealed.out" env WASM_AGENT_VAULT_PASSPHRASE=wrong-passphrase WA_FLEET_NODES_BIN="$S/nodes-master" WASM_AGENT_VAULT_DIR="$M" "$BIN" ssh testnode -- true
grep -q '^wa ssh: vault_sealed:' "$S/sealed.out" && row ok "sealed vault refused: $(head -1 "$S/sealed.out" | cut -c1-90)" || row fail "sealed vault" "$S/sealed.out"

# 8. list: metadata only
run "$S/list.out" master fleet list
if grep -q '^testnode	role master	' "$S/list.out" && grep -q 'held_by avell' "$S/list.out" && grep -q 'kex post-quantum only' "$S/list.out" && ! grep -q 'PRIVATE' "$S/list.out"; then
  row ok "fleet list: role, endpoint, kex policy, key types, fingerprints, holders - no value"
else row fail "fleet list" "$S/list.out"; fi

# 9. no private key in any output, log, audit or document; no agent or scratch dir left behind
leaks=$(cat "$OUT" "$M/audit.log" "$G/audit.log" "$M/vault.json" "$G/vault.json" "$S"/sshd-*/log 2>/dev/null | grep -c -E 'PRIVATE KEY|b3BlbnNzaC1rZXktdjE')
left=$(find "$S/tmp" -mindepth 1 | wc -l)
agents=$(pgrep -f "$S/tmp" | wc -l)
if [ "$leaks" = 0 ] && [ "$left" = 0 ] && [ "$agents" = 0 ]; then row ok "no private key in outputs/audit/documents/sshd logs; scratch dirs removed; no agent left"
else row fail "leak check: key-text lines $leaks, scratch entries $left, agents $agents"; fi

echo "fleet ssh rows: $pass passed, $fail failed"
[ "$fail" = 0 ]

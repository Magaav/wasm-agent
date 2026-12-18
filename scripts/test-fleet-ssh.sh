#!/usr/bin/env bash
# Rows for fleet SSH recovery (docs/VAULT.md "Fleet SSH recovery"): `wa vault fleet ...` and `wa ssh`.
#
# Scratch only. Throwaway sshd instances on random loopback ports (key-only auth, their own host keys and
# authorized_keys in the scratch dir), scratch vault dirs under a passphrase-file keystore, a stub
# roster standing in for `wa nodes --json` (WA_FLEET_NODES_BIN), and a scratch fleet key that signs the
# mesh roster (WASM_AGENT_MESH_ROSTER) its scratch policy pins (WA_GRANT_POLICY). It never reads or
# writes ~/.ssh, never opens the node's vault, never reaches a real node.
#
#   bash scripts/test-fleet-ssh.sh     (builds nothing: WA_VAULT_BIN - the wa-vault binary or the node's
#                                       wa - else rust/target/debug/wa-vault; exit 77 = skipped)
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=${WA_VAULT_BIN:-$ROOT/rust/target/debug/wa-vault}
SSHD=${WA_TEST_SSHD:-/usr/bin/sshd}
[ -x "$BIN" ] || { echo "SKIP wa-vault binary missing: $BIN (cargo build --manifest-path rust/Cargo.toml -p wa-vault)"; exit 77; }
if [ "${1:-}" != --strings-only ]; then
[ -x "$SSHD" ] || { echo "SKIP sshd missing: $SSHD"; exit 77; }
ssh -Q kex | grep -qx mlkem768x25519-sha256 || { echo "SKIP local ssh lacks mlkem768x25519-sha256"; exit 77; }
fi
command -v openssl >/dev/null || { echo "SKIP openssl missing (scratch node keys)"; exit 77; }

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

# ---- scratch keys: node.key in the production format (hex PKCS#8 v2, the bytes ring's generate_pkcs8
# writes - rust/wa-mesh/src/identity.rs), a PEM copy to sign with, and the public half as hex -----------
hexof() { od -An -v -tx1 | tr -d ' \n'; }
unhex() { python3 -c 'import sys, binascii; sys.stdout.buffer.write(binascii.unhexlify(sys.stdin.read().strip()))'; }
command -v python3 >/dev/null || { echo "SKIP python3 missing (signed scratch roster)"; exit 77; }
for name in avell openclaw apps-vnic testnode nodeb nodec classic mallory fleet fleetx; do
  openssl genpkey -algorithm ed25519 -out "$S/key-$name.pem" 2>/dev/null || { echo "SKIP openssl cannot make ed25519 keys"; exit 77; }
  seed=$(openssl pkey -in "$S/key-$name.pem" -outform DER | tail -c 32 | hexof)
  pub=$(openssl pkey -in "$S/key-$name.pem" -pubout -outform DER | tail -c 32 | hexof)
  printf '3053020101300506032b657004220420%sa123032100%s\n' "$seed" "$pub" > "$S/key-$name"
  eval "PUB_${name//-/_}=$pub"
done

# 0. the scratch node.key is the production format: 85-byte PKCS#8 v2 hex that openssl reads back as the
#    same ed25519 key (it was a bare hex seed, which no node writes)
keyhex=$(tr -d '\n' < "$S/key-avell")
reread=$(unhex < "$S/key-avell" | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | tail -c 32 | hexof)
if [ ${#keyhex} = 170 ] && [ "${keyhex:0:32}" = 3053020101300506032b657004220420 ] && [ "$reread" = "$PUB_avell" ]; then
  row ok "scratch node.key is hex PKCS#8 v2 (85 bytes), the format rust/wa-mesh/src/identity.rs writes"
else row fail "scratch node.key format (${#keyhex} hex chars, reread ${reread:0:16})"; fi

# ---- the signed mesh roster (docs/MESH.md section 1) and the policy that pins its fleet key ----------
signroster() { # <out> <policy-out> <fleet-key-name> <name>:<level>[=<key-of>] ...
  local out=$1 policy=$2 fleet=$3; shift 3
  local spec='' item name level of key
  for item in "$@"; do
    name=${item%%:*} level=${item#*:} of=$name
    case $level in *=*) of=${level#*=}; level=${level%%=*};; esac
    eval "key=\${PUB_${of//-/_}}"
    spec="$spec $name:$level:$key"
  done
  python3 - "$out" "$S/key-$fleet.pem" $spec <<'PY' || return 1
import hashlib, json, subprocess, sys
out, pem, specs = sys.argv[1], sys.argv[2], sys.argv[3:]
nodes = []
for spec in specs:
    name, level, key = spec.split(':')
    nodes.append({"node_id": hashlib.sha256(bytes.fromhex(key)).hexdigest()[:32], "public_key": key,
                  "name": name, "level": int(level), "addresses": [], "revoked_at": 0})
issued = 1700000000
canonical = "mesh-roster-v1|wa-fleet-rows|%d|0|{\"nodes\":%s}" % (issued, json.dumps(nodes, separators=(',', ':')))
open(out + ".canonical", "w").write(canonical)  # -rawin needs a file: it reads the whole message first
sig = subprocess.run(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", pem, "-in", out + ".canonical"],
                     capture_output=True, check=True).stdout.hex()
json.dump({"version": 1, "fleet": "wa-fleet-rows", "issued_at": issued, "expires_at": 0, "nodes": nodes,
           "signature": sig}, open(out, "w"))
PY
  eval "printf '{\"mesh\":{\"version\":1,\"roster_key\":\"%s\"}}\\n' \"\$PUB_$fleet\" > \"\$policy\""
}
# Masters sit at levels 0-1, guests at 2 (docs/MESH.md section 1).
signroster "$S/mesh-roster.json" "$S/policy.json" fleet avell:0 openclaw:1 testnode:1 nodeb:2 nodec:2 classic:2 apps-vnic:2 \
  || { echo "SKIP openssl cannot sign a raw ed25519 message"; exit 77; }

# ---- roster stubs: what `wa nodes --json` answers on a master and on a guest ------------------------
roster() { # <local-name> <local-role> [<name>=<key-of> ...]: the rendezvous' (unsigned) answer
  local nodes='' name role key pair swap of
  local me=$1 my_role=$2; shift 2
  for pair in avell:master openclaw:master testnode:master nodeb:guest nodec:guest classic:guest apps-vnic:guest; do
    name=${pair%%:*} role=${pair#*:} of=$name
    for swap in "$@"; do [ "${swap%%=*}" = "$name" ] && of=${swap#*=}; done
    local is_local=false
    [ "$name" = "$me" ] && { is_local=true; role=$my_role; }
    eval "key=\${PUB_${of//-/_}:-}"
    nodes="$nodes${nodes:+,}{\"name\":\"$name\",\"role\":\"$role\",\"local_node\":$is_local${key:+,\"public_key\":\"$key\"}}"
  done
  printf '#!/bin/sh\necho %s\n' "'{\"nodes\":[$nodes]}'"
}
roster avell master > "$S/nodes-master"; roster apps-vnic guest > "$S/nodes-guest"; roster openclaw master > "$S/nodes-master2"
# A rendezvous that lies: it hands out mallory's key as openclaw's (to avell) and as avell's (to openclaw).
roster avell master openclaw=mallory > "$S/nodes-evil"; roster openclaw master avell=mallory > "$S/nodes-evil2"
roster avell master avell=mallory > "$S/nodes-mallory"
chmod +x "$S"/nodes-*
M="$S/vault-master" G="$S/vault-guest" M2="$S/vault-master2" MX="$S/vault-mallory"
# Every node reads the signed roster its policy pins; NODES (when set) swaps in another rendezvous answer.
export WA_GRANT_POLICY="$S/policy.json" WASM_AGENT_MESH_ROSTER="$S/mesh-roster.json"
# Both binaries answer `vault ...` and `ssh ...`: the standalone wa-vault and the node's own wa.
cmd() { if [ "$1" = ssh ]; then "$BIN" "$@"; else "$BIN" vault "$@"; fi; }
master() { WA_FLEET_NODES_BIN="${NODES:-$S/nodes-master}" WASM_AGENT_VAULT_DIR="$M" WASM_AGENT_NODE_KEY="$S/key-avell" cmd "$@"; }
master2() { WA_FLEET_NODES_BIN="${NODES:-$S/nodes-master2}" WASM_AGENT_VAULT_DIR="$M2" WASM_AGENT_NODE_KEY="$S/key-openclaw" cmd "$@"; }
guest() { WA_FLEET_NODES_BIN="$S/nodes-guest" WASM_AGENT_VAULT_DIR="$G" WASM_AGENT_NODE_KEY="$S/key-apps-vnic" cmd "$@"; }
# mallory: holds its own key, signs its own roster with its own fleet key, and claims to be avell.
mallory() { WA_GRANT_POLICY="$S/policy-x.json" WASM_AGENT_MESH_ROSTER="$S/mesh-roster-x.json" WA_FLEET_NODES_BIN="$S/nodes-mallory" \
  WASM_AGENT_VAULT_DIR="$MX" WASM_AGENT_NODE_KEY="$S/key-mallory" cmd "$@"; }
# run <file> <cmd...>: stdout+stderr into <file>, appended to the all-output log; exit code returned.
run() { local file=$1; shift; "$@" > "$file" 2>&1; local code=$?; cat "$file" >> "$OUT"; return $code; }
fleet_audit() { grep '"fleet-share' "$1/audit.log" 2>/dev/null; }

# Local transfer only: no ssh daemon or network needed.
if [ "${1:-}" = --strings-only ]; then
  set -eo pipefail
  M="$S/string-a" M2="$S/string-b"
  unset NODES
  master2 fleet pq-key --out "$S/pq"
  master fleet pq-pin "$S/pq"
  printf '%s' synthetic-string-canary | master set string/sample --stdin > "$OUT"
  master fleet share-string sample --to openclaw --out "$S/envelope" >> "$OUT"
  master2 fleet import-string sample "$S/envelope" --from avell >> "$OUT"
  master2 show string/sample >> "$OUT"
  grep -q '^version: 1$' "$OUT"
  if master2 fleet import-string sample "$S/envelope" --from avell >> "$OUT" 2>&1; then exit 1; fi
  grep -q string_bundle_replay "$OUT"
  master audit verify
  master2 audit verify
  if grep -Fq synthetic-string-canary "$OUT" "$S/envelope" "$M"/{audit.log,vault.json} "$M2"/{audit.log,vault.json}; then exit 1; fi
  echo 'PASS local sealed string transfer, replay refusal and metadata-only output'
  exit 0
fi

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
run "$S/share-guest.out" master fleet share testnode --to apps-vnic --out "$S/bundle-guest.json"
code=$?
[ $code != 0 ] && grep -q 'guest_not_vault_member:apps-vnic' "$S/share-guest.out" && row ok "sync of a fleet entry to a guest refused: guest_not_vault_member" || row fail "share to guest (exit $code)" "$S/share-guest.out"
[ ! -e "$S/bundle-guest.json" ] && row ok "no bundle file is written for a guest" || row fail "a bundle for a guest was written"

# 5a0. the ML-KEM key is pinned only under the signed mesh roster: no roster installed, or a rendezvous that
#      names another mesh key for openclaw, pins nothing (the pq-key's signer must be the SIGNED roster's key)
run "$S/pq-key-pre.out" master2 fleet pq-key --out "$S/pq-openclaw-pre.json"; c0=$?
run "$S/pin-unsigned.out" env WA_GRANT_POLICY="$S/no-policy.json" WA_FLEET_NODES_BIN="$S/nodes-master" WASM_AGENT_VAULT_DIR="$M" \
  WASM_AGENT_NODE_KEY="$S/key-avell" "$BIN" vault fleet pq-pin "$S/pq-openclaw-pre.json"; c1=$?
NODES="$S/nodes-evil"; run "$S/pin-evil.out" master fleet pq-pin "$S/pq-openclaw-pre.json"; c2=$?; unset NODES
run "$S/pq-key-unsigned.out" env WA_GRANT_POLICY="$S/no-policy.json" WA_FLEET_NODES_BIN="$S/nodes-master2" WASM_AGENT_VAULT_DIR="$M2" \
  WASM_AGENT_NODE_KEY="$S/key-openclaw" "$BIN" vault fleet pq-key; c3=$?
if [ $c0 = 0 ] && [ $c1 != 0 ] && grep -q 'roster_unsigned:' "$S/pin-unsigned.out" && [ $c2 != 0 ] && grep -q 'roster_disagrees:openclaw key' "$S/pin-evil.out" \
  && [ $c3 != 0 ] && grep -q 'roster_unsigned:' "$S/pq-key-unsigned.out"; then
  row ok "pq-pin refuses without a signed roster (roster_unsigned) and under a rendezvous key swap (roster_disagrees); pq-key needs the signed roster"
else row fail "pq pin provenance (pq-key $c0, unsigned pin $c1, evil pin $c2, unsigned pq-key $c3)" "$S/pin-evil.out"; fi

# 5b. master-to-master sync (docs/VAULT.md "Sync between masters"): hybrid X25519 + ML-KEM-768, sealed for
# openclaw only. Without a pinned ML-KEM key there is no bundle (never a silent classical fallback).
run "$S/share-unpinned.out" master fleet share testnode --to openclaw --out "$S/bundle-unpinned.json"; c1=$?
run "$S/pq-key-guest.out" guest fleet pq-key; c2=$?
run "$S/pq-key.out" master2 fleet pq-key --out "$S/pq-openclaw.json"; c3=$?
run "$S/pq-pin.out" master fleet pq-pin "$S/pq-openclaw.json"; c4=$?
if [ $c1 != 0 ] && grep -q 'peer_pq_key_unpinned:openclaw' "$S/share-unpinned.out" && [ ! -e "$S/bundle-unpinned.json" ] \
  && [ $c2 != 0 ] && grep -q 'guest_not_vault_member:apps-vnic' "$S/pq-key-guest.out" && [ $c3 = 0 ] && [ $c4 = 0 ] \
  && grep -q '^openclaw: ML-KEM-768 key pinned (sha256 ' "$S/pq-pin.out"; then
  row ok "pq-key on openclaw + pq-pin on avell (signer = roster key); unpinned share refused (peer_pq_key_unpinned); guest has no pq-key"
else row fail "pq pin (unpinned $c1, guest $c2, pq-key $c3, pin $c4)" "$S/pq-pin.out"; fi

# 5a. the recipient's role and key come from the signed mesh roster, never from the rendezvous alone
run "$S/share-unsigned.out" env WA_GRANT_POLICY="$S/no-policy.json" WA_FLEET_NODES_BIN="$S/nodes-master" WASM_AGENT_VAULT_DIR="$M" \
  WASM_AGENT_NODE_KEY="$S/key-avell" "$BIN" vault fleet share testnode --to openclaw --out "$S/bundle-unsigned.json"
code=$?
[ $code != 0 ] && grep -q 'roster_unsigned:' "$S/share-unsigned.out" && [ ! -e "$S/bundle-unsigned.json" ] \
  && row ok "no signed mesh roster installed: share refused (roster_unsigned), no bundle written" || row fail "share without a signed roster (exit $code)" "$S/share-unsigned.out"
NODES="$S/nodes-evil"; run "$S/share-evil.out" master fleet share testnode --to openclaw --out "$S/bundle-evil.json"
code=$?; unset NODES
[ $code != 0 ] && grep -q 'roster_disagrees:openclaw key' "$S/share-evil.out" && [ ! -e "$S/bundle-evil.json" ] \
  && row ok "rendezvous key for openclaw differs from the signed roster: share refused (roster_disagrees), nothing sealed to it" \
  || row fail "swapped rendezvous key not refused (exit $code)" "$S/share-evil.out"

# 5a'. --out is created new, 0600: an existing file keeps its bytes and mode, a symlink is not followed,
#      and a failed write records no holder and audits no success
echo keep > "$S/existing.json"; chmod 644 "$S/existing.json"; echo victim > "$S/victim"; ln -s "$S/victim" "$S/link.json"
run "$S/share-existing.out" master fleet share testnode --to openclaw --out "$S/existing.json"; c1=$?
run "$S/share-link.out" master fleet share testnode --to openclaw --out "$S/link.json"; c2=$?
if [ $c1 != 0 ] && grep -q 'bundle_exists:' "$S/share-existing.out" && [ "$(cat "$S/existing.json")" = keep ] && [ "$(stat -c %a "$S/existing.json")" = 644 ] \
  && [ $c2 != 0 ] && grep -q 'bundle_exists:' "$S/share-link.out" && [ "$(cat "$S/victim")" = victim ]; then
  row ok "share --out refuses an existing file (bytes and 0644 kept) and a symlink (target untouched): bundle_exists"
else row fail "existing --out path (file $c1, symlink $c2)" "$S/share-link.out"; fi
run "$S/share-nodir.out" master fleet share testnode --to openclaw --out "$S/no-such-dir/bundle.json"; code=$?
run "$S/list-unsent.out" master fleet list
if [ $code != 0 ] && grep -q 'bundle_write:' "$S/share-nodir.out" && grep -q 'held_by avell (enrolled here)' "$S/list-unsent.out" \
  && ! fleet_audit "$M" | grep -q '"ok"' && fleet_audit "$M" | grep -q 'failed:bundle'; then
  row ok "a bundle that was never written records no holder and audits failed:, not ok"
else row fail "failed write still recorded (exit $code)" "$S/list-unsent.out"; fi

# 5b'. the v2 share itself (sealed above to openclaw's signed mesh key and its pinned ML-KEM key)
run "$S/share-master.out" master fleet share testnode --to openclaw --out "$S/bundle-testnode.json"
code=$?
# 6'. an ssh/testnode the receiver holds with no fleet record is its own value: never overwritten
echo operator-own-value > "$S/own-value"
master2 set ssh/testnode --from "$S/own-value" >> "$OUT" 2>&1
run "$S/import-unregistered.out" master2 fleet import "$S/bundle-testnode.json"; ucode=$?
if [ $ucode != 0 ] && grep -q 'fleet_entry_unregistered:testnode' "$S/import-unregistered.out" && master2 show ssh/testnode | grep -qx 'version: 1'; then
  row ok "import refuses to overwrite an unregistered ssh/testnode (fleet_entry_unregistered), its version unchanged"
else row fail "unregistered entry overwritten (exit $ucode)" "$S/import-unregistered.out"; fi
master2 delete ssh/testnode >> "$OUT" 2>&1
run "$S/import.out" master2 fleet import "$S/bundle-testnode.json"
icode=$?
run "$S/ssh-synced.out" master2 ssh testnode -- echo synced-ok
scode=$?
if [ $code = 0 ] && [ $icode = 0 ] && grep -q '^ssh/testnode: received from avell' "$S/import.out" && [ $scode = 0 ] \
  && grep -qx synced-ok "$S/ssh-synced.out" && [ "$(stat -c %a "$S/bundle-testnode.json")" = 600 ] \
  && grep -q '"kind":"wa-fleet-share-v2"' "$S/bundle-testnode.json" && grep -q '"kem_ct":"' "$S/bundle-testnode.json" \
  && grep -q 'hybrid X25519 + ML-KEM-768' "$S/share-master.out"; then
  row ok "hybrid round trip: v2 bundle (X25519 + ML-KEM-768) imported on openclaw; its own vault holds ssh/testnode and wa ssh testnode works from it"
else row fail "sync to a master (share $code, import $icode, ssh $scode)" "$S/import.out"; fi
run "$S/import-again.out" master2 fleet import "$S/bundle-testnode.json"
code=$?
[ $code = 0 ] && grep -q '^ssh/testnode: already held (from avell' "$S/import-again.out" && row ok "import is idempotent (already held)" || row fail "re-import (exit $code)" "$S/import-again.out"
run "$S/list-holders.out" master fleet list
run "$S/list-synced.out" master2 fleet list
grep -q 'held_by avell,openclaw (enrolled here)' "$S/list-holders.out" && grep -q 'held_by avell,openclaw (synced from avell at' "$S/list-synced.out" \
  && row ok "both registries record the holders and the origin" || row fail "holders not recorded" "$S/list-synced.out"
run "$S/share-revoke-nodir.out" master fleet share testnode --to openclaw --revoke --out "$S/no-such-dir/revoke.json"; code=$?
run "$S/list-unrevoked.out" master fleet list
[ $code != 0 ] && grep -q 'held_by avell,openclaw (enrolled here)' "$S/list-unrevoked.out" \
  && row ok "a revocation that was never written keeps openclaw as a holder" || row fail "failed revoke dropped the holder (exit $code)" "$S/list-unrevoked.out"
flip() { python3 - "$@" <<'PY'
import json, sys
src, field, out = sys.argv[1:4]
bundle = json.load(open(src))
value = bundle[field]
if field in ('ct', 'kem_ct', 'epk'):
    bundle[field] = value[:40] + ('0' if value[40] != '0' else '1') + value[41:]
elif field == 'kind':
    bundle[field] = 'wa-fleet-share-v1'
else:
    bundle[field] = 'nodeb'
json.dump(bundle, open(out, 'w'))
PY
}
flip "$S/bundle-testnode.json" ct "$S/bundle-ct.json"; flip "$S/bundle-testnode.json" target "$S/bundle-target.json"
flip "$S/bundle-testnode.json" kem_ct "$S/bundle-kemct.json"; flip "$S/bundle-testnode.json" epk "$S/bundle-epk.json"
flip "$S/bundle-testnode.json" kind "$S/bundle-v1.json"
run "$S/tamper-kemct.out" master2 fleet import "$S/bundle-kemct.json"; c1=$?
run "$S/tamper-epk.out" master2 fleet import "$S/bundle-epk.json"; c2=$?
if [ $c1 != 0 ] && grep -q 'bundle_tampered' "$S/tamper-kemct.out" && [ $c2 != 0 ] && grep -q 'bundle_tampered' "$S/tamper-epk.out"; then
  row ok "either KEM ciphertext changed is refused: ML-KEM ciphertext, X25519 ephemeral key (bundle_tampered; re-signed tamper -> aead in unit tests)"
else row fail "KEM tamper (kem_ct $c1, epk $c2)" "$S/tamper-kemct.out"; fi
run "$S/v1.out" master2 fleet import "$S/bundle-v1.json"; c1=$?
run "$S/v1-allowed.out" master2 fleet import "$S/bundle-v1.json" --allow-classical-v1; c2=$?
if [ $c1 != 0 ] && grep -q 'bundle_classical_v1:testnode' "$S/v1.out" && [ $c2 != 0 ] && grep -q 'bundle_tampered:signature' "$S/v1-allowed.out"; then
  row ok "a v1 (classical) bundle is refused by default (bundle_classical_v1); the flag does not bypass the signature (a downgraded v2 stays tampered)"
else row fail "v1 refusal (default $c1, allowed $c2)" "$S/v1.out"; fi
run "$S/tamper-ct.out" master2 fleet import "$S/bundle-ct.json"; c1=$?
run "$S/tamper-target.out" master2 fleet import "$S/bundle-target.json"; c2=$?
if [ $c1 != 0 ] && grep -q 'bundle_tampered:signature' "$S/tamper-ct.out" && [ $c2 != 0 ] && grep -q 'bundle_tampered:signature' "$S/tamper-target.out" \
  && ! master2 fleet list | grep -q '^nodeb'; then row ok "tampered bundle refused: one ciphertext byte, or the target name (bundle_tampered:signature; the AEAD is behind it)"
else row fail "tampered bundle (ct $c1, target $c2)" "$S/tamper-target.out"; fi
run "$S/import-guest.out" guest fleet import "$S/bundle-testnode.json"; c1=$?
run "$S/import-avell.out" master fleet import "$S/bundle-testnode.json"; c2=$?
if [ $c1 != 0 ] && grep -q 'guest_not_vault_member:apps-vnic' "$S/import-guest.out" && [ $c2 != 0 ] && grep -q 'bundle_not_for_this_node:avell' "$S/import-avell.out"; then
  row ok "a guest cannot import (guest_not_vault_member); another master is not the recipient (bundle_not_for_this_node)"
else row fail "wrong importer (guest $c1, avell $c2)" "$S/import-guest.out"; fi
run "$S/share-revoke.out" master fleet share testnode --to openclaw --revoke --out "$S/revoke-testnode.json"; c1=$?
run "$S/import-revoke.out" master2 fleet import "$S/revoke-testnode.json"; c2=$?
run "$S/ssh-revoked.out" master2 ssh testnode -- echo nope; c3=$?
run "$S/replay.out" master2 fleet import "$S/bundle-testnode.json"; c4=$?
if [ $c1 = 0 ] && [ $c2 = 0 ] && grep -q '^ssh/testnode: removed (revoked by avell' "$S/import-revoke.out" && [ $c3 = 255 ] \
  && grep -q 'fleet_entry_missing:testnode' "$S/ssh-revoked.out" && [ $c4 != 0 ] && grep -q 'bundle_superseded:testnode' "$S/replay.out" \
  && ! master2 list | grep -q '^ssh/testnode'; then row ok "revocation propagates: ssh/testnode removed on openclaw, replay of the old share refused (bundle_superseded)"
else row fail "revocation (share $c1, import $c2, ssh $c3, replay $c4)" "$S/import-revoke.out"; fi
# 5c. the sender is checked against the signed roster too: mallory, claiming to be avell with a roster of
#     its own fleet key, is refused by openclaw even when openclaw's rendezvous vouches for mallory's key
signroster "$S/mesh-roster-x.json" "$S/policy-x.json" fleetx avell:0=mallory openclaw:1 testnode:1 nodeb:2 nodec:2 classic:2 apps-vnic:2
run "$S/enroll-mallory.out" mallory fleet enroll testnode --host 127.0.0.1 --user "$ME" --port "$PA"
# v2 needs an ML-KEM pin: mallory pins openclaw's real pq-key (its own roster carries openclaw's real key)
run "$S/pin-mallory.out" mallory fleet pq-pin "$S/pq-openclaw.json"
run "$S/share-mallory.out" mallory fleet share testnode --to openclaw --out "$S/bundle-mallory.json"; c1=$?
NODES="$S/nodes-evil2"; run "$S/import-mallory.out" master2 fleet import "$S/bundle-mallory.json"; c2=$?; unset NODES
if [ $c1 = 0 ] && [ $c2 != 0 ] && grep -q 'roster_disagrees:avell key' "$S/import-mallory.out" && ! master2 list | grep -q '^ssh/testnode'; then
  row ok "a bundle signed by a key the rendezvous (not the signed roster) gives avell is refused: roster_disagrees"
else row fail "forged sender (mallory share $c1, import $c2)" "$S/import-mallory.out"; fi
shares=$(grep -c 'fleet-share' "$M/audit.log"); receives=$(grep -c 'fleet-receive' "$M2/audit.log"); refused=$(grep -c 'refused:bundle_tampered' "$M2/audit.log")
[ "$shares" -ge 2 ] && [ "$receives" -ge 5 ] && [ "$refused" -ge 2 ] && row ok "audited: $shares share lines on avell, $receives receive lines on openclaw ($refused tamper refusals)" \
  || row fail "audit lines: shares $shares receives $receives refused $refused"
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
leaks=$(cat "$OUT" "$M/audit.log" "$G/audit.log" "$M2/audit.log" "$M/vault.json" "$G/vault.json" "$M2/vault.json" "$S"/bundle-*.json "$S"/revoke-*.json "$S"/pq-*.json "$S"/sshd-*/log 2>/dev/null | grep -c -E 'PRIVATE KEY|b3BlbnNzaC1rZXktdjE')
# node.key seeds and openclaw's derived ML-KEM-768 seed (docs/VAULT.md "Sync between masters") never appear either
mlkem_seed=$(python3 -c 'import hashlib,sys; print(hashlib.sha512(b"wa-fleet-mlkem768-seed-v1"+bytes.fromhex(sys.argv[1])).hexdigest())' "$(cat "$S/key-openclaw")")
seeds=$(cat "$OUT" "$M/audit.log" "$M2/audit.log" "$S"/bundle-*.json "$S"/revoke-*.json "$S"/pq-*.json 2>/dev/null | grep -c -i -F -e "$(cat "$S/key-avell")" -e "$(cat "$S/key-openclaw")" -e "$mlkem_seed" -e "${mlkem_seed:0:64}")
leaks=$((leaks + seeds))
left=$(find "$S/tmp" -mindepth 1 | wc -l)
agents=$(pgrep -f "$S/tmp" | wc -l)
if [ "$leaks" = 0 ] && [ "$left" = 0 ] && [ "$agents" = 0 ]; then row ok "no private key in outputs/audit/documents/sshd logs; scratch dirs removed; no agent left"
else row fail "leak check: key-text lines $leaks, scratch entries $left, agents $agents"; fi

echo "fleet ssh rows: $pass passed, $fail failed"
[ "$fail" = 0 ]

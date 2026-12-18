#!/usr/bin/env bash
# Key slots through the real binary (docs/VAULT.md "Key slots"): a reboot cannot lock the vault for good.
#
# Measured on avell (14/12): ~/.wasm-agent/vault/root-key.wrap was keyring-only, the 06:29 reboot wiped the
# kernel user keyring, and every open answered `sealed_blob_refused`. This row drives `wa vault` on SCRATCH
# vault directories only (never ~/.wasm-agent/vault): init prints a recovery code once, `lock` is the
# simulated reboot (it drops only this scratch vault's own keyring entry), and the vault must come back -
# by tpm2 with no human where this host has one, by recovery code and by passphrase otherwise - with every
# refusal named and no secret in any output but the one line that shows the code at init.
#
# 77 = skipped: no binary, or no kernel keyring for this uid. The tpm2 half skips BY NAME where
# `systemd-creds --user --with-key=host+tpm2` does not round-trip (a peer VM with no TPM).
set -euo pipefail

BIN="${WA_VAULT_BIN:-}"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP vault-slots: no binary (WA_VAULT_BIN)" >&2
  exit 77
fi
unset WA_TEST_VAULT_ROOT WASM_AGENT_VAULT_PASSPHRASE WASM_AGENT_VAULT_KEYSTORE WASM_AGENT_VAULT_DIR WASM_AGENT_VAULT_AUTO_TPM2
if [[ $(uname -s) == Linux ]]; then
  lock=/tmp/wa-vault-fixtures-$EUID
  mkdir -m 700 "$lock" 2>/dev/null || [[ -d $lock && -O $lock && ! -L $lock ]]
  exec 9<"$lock"
  flock -x 9
fi
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/wa-vault-slots.XXXXXX")
export HOME="$SCRATCH" WASM_AGENT_HOME="$SCRATCH"
V="$SCRATCH/vault"
OUT="$SCRATCH/out"
mkdir -p "$OUT"
entries=()
cleanup() {
  local dir entry serial listing failed=0
  # V switches to old/vault during the row; never use it for teardown.
  for dir in "$SCRATCH/vault" "$SCRATCH/old/vault"; do
    [ -d "$dir" ] && "$BIN" vault lock --dir "$dir" >/dev/null 2>&1 || true
  done
  # Independently catch a missed lock, even after a successful row.
  for entry in "${entries[@]}"; do
    listing=$(keyctl list @u) || { failed=1; continue; }
    if grep -Fq "user: $entry" <<<"$listing"; then
      echo "FAIL vault-slots: scratch wrapping key survived lock: $entry" >&2
      failed=1
      # Early failure before reinit can leave a keyring-only vault that refuses lock.
      serial=$(keyctl search @u user "$entry") && keyctl unlink "$serial" @u || true
    fi
  done
  rm -rf "$SCRATCH"
  if (( failed )); then exit 1; fi
}
trap cleanup EXIT
if command -v keyctl >/dev/null 2>&1; then
  listing=$(keyctl list @u)
  for dir in "$SCRATCH/vault" "$SCRATCH/old/vault"; do
    canonical=$(realpath -m "$dir")
    entry="wa-keystore-v1:$(printf %s "$canonical" | sha256sum | cut -c1-16)"
    if grep -Fq "user: $entry" <<<"$listing"; then
      echo "FAIL vault-slots: scratch key already exists" >&2
      exit 1
    fi
    entries+=("$entry")
  done
fi
n=0
# Callers feed stdin with < <(...), never a pipe: a pipe runs wa in a subshell and loses the step counter.
wa() { # wa <name> <args...>: stdout+stderr kept per step, for the no-secret sweep
  local name=$1; shift
  n=$((n + 1))
  "$BIN" vault "$@" --dir "$V" >"$OUT/$n-$name.out" 2>"$OUT/$n-$name.err"
}
out() { cat "$OUT/$n-$1.out" "$OUT/$n-$1.err"; }
fail() { echo "FAIL vault-slots: $*" >&2; for f in "$OUT"/$n-*; do echo "--- $f" >&2; cat "$f" >&2; done; exit 1; }

if ! wa init init; then
  # Automatic protection may report a missing fallback passphrase on probe refusal.
  # Don't classify exhausted shared quota as a machine with no kernel support.
  if grep -Eq 'keystore_keyring_unavailable|keystore_passphrase_missing|edquot' "$OUT/$n-init.err"; then
    echo "vault-slots: inspect uid $UID in /proc/key-users (charged keys/bytes), kernel.keys.maxkeys and kernel.keys.maxbytes; retry with quota headroom" >&2
    if grep -qi edquot "$OUT/$n-init.err" || awk -v uid="$UID:" '
      $1 == uid { for (i=4; i<=5; i++) { split($i, q, "/"); if (q[2]+0 > 0 && q[1]+0 >= q[2]+0) full=1 } }
      END { exit !full }' /proc/key-users; then
      fail "kernel key quota exhausted"
    fi
  fi
  if grep -q keystore_keyring_unavailable "$OUT/$n-init.err"; then
    echo "SKIP vault-slots: no kernel keyring for this uid" >&2
    exit 77
  fi
  fail "init"
fi
INIT_OUT="$OUT/$n-init.out"
CODE=$(grep -A1 '^RECOVERY CODE' "$INIT_OUT" | tail -1 | tr -d ' ')
[[ "$CODE" =~ ^([A-Z2-7]{4}-){8}[A-Z2-7]{4}$ ]] || fail "init printed no recovery code"
grep -q $'^slot keyring\tkeyring' "$INIT_OUT" || fail "init: no keyring slot"
TPM=0
if grep -q $'\ttpm2$' "$INIT_OUT"; then TPM=1; fi

CANARY="canary-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
PASS="pass-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
wa set set k --stdin < <(printf %s "$CANARY") || fail "set"
wa status status || fail "status"
out status | grep -q '^keyring key: present' || fail "status: keyring key not present"

# tpm2: the reboot opens with no human and re-seeds the keyring.
if [ "$TPM" = 1 ]; then
  wa lock lock || fail "lock"
  wa status status || fail "status after reboot"
  out status | grep -q '^keyring key: lost' || fail "status does not name the lost keyring key"
  wa list list || fail "tpm2 did not open after the reboot"
  out list | grep -q 'keyring_reseeded_from:tpm2-' || fail "the keyring slot was not re-seeded from tpm2"
  wa status status || fail "status"
  out status | grep -q '^keyring key: present' || fail "the re-seeded key is not present"
  TPM_ID=$(out status | sed -n 's/^slot \(tpm2-[0-9a-f]*\)\t.*/\1/p')
  wa remove-tpm2 slot remove "$TPM_ID" || fail "remove tpm2 slot"
  echo "vault-slots: tpm2 reboot row ran"
else
  echo "SKIP vault-slots tpm2 reboot: tpm2_absent ($(grep -o 'tpm2_slot_not_enrolled:[^;]*' "$OUT"/1-init.err || echo unknown))"
fi

# No automatic slot now: a reboot locks it, by name, and the recovery code opens it.
wa lock lock || fail "lock"
if wa list list; then fail "opened with no slot that could"; fi
out list | grep -q 'vault_locked_after_reboot: the keyring slot was lost (reboot) and no automatic slot is enrolled; run wa vault unlock' || fail "locked reason not named"
out list | grep -q sealed_blob_refused && fail "a bare sealed_blob_refused"
if wa recover-typo recover --recovery-code < <(echo "AAAA-BBBB"); then fail "a malformed code opened"; fi
out recover-typo | grep -q recovery_code_malformed || fail "malformed code not named"
wa recover recover --recovery-code < <(echo "$CODE") || fail "the recovery code did not open"
out recover | grep -q 're-seeded' || fail "recover did not re-seed the keyring"
wa reveal reveal k || fail "reveal after recovery"
[ "$(head -1 "$OUT/$n-reveal.out")" = "$CANARY" ] || fail "recovered vault answers another value"

# A passphrase slot: wrong refused by name, right unlocks.
wa add-pass slot add passphrase --stdin < <(printf '%s\n' "$PASS") || fail "slot add passphrase"
wa lock lock || fail "lock"
if wa unlock-wrong unlock --stdin < <(echo "wrong-passphrase"); then fail "a wrong passphrase opened"; fi
out unlock-wrong | grep -q passphrase_refused || fail "wrong passphrase not named"
wa unlock unlock --stdin < <(printf '%s\n' "$PASS") || fail "unlock"
out unlock | grep -q 're-seeded' || fail "unlock did not re-seed"

# The last durable slot cannot go.
wa status status || fail "status"
REC_ID=$(out status | sed -n 's/^slot \(recovery-[0-9a-f]*\)\t.*/\1/p')
PASS_ID=$(out status | sed -n 's/^slot \(passphrase-[0-9a-f]*\)\t.*/\1/p')
wa rm-rec slot remove "$REC_ID" || fail "remove a durable slot while another remains"
if wa rm-pass slot remove "$PASS_ID"; then fail "the last durable slot was removed"; fi
out rm-pass | grep -q "slot_remove_refused_last_durable:$PASS_ID" || fail "last durable not named"

# No secret in any output but init's one code line and reveal's one value.
for f in "$OUT"/*; do
  case "$f" in "$INIT_OUT") continue ;; esac
  grep -qF "$CODE" "$f" && fail "the recovery code leaked into $f"
  grep -qF "${CODE//-/}" "$f" && fail "the recovery code leaked into $f"
  grep -qF "$PASS" "$f" && fail "the passphrase leaked into $f"
  case "$f" in *-reveal.out) continue ;; esac
  grep -qF "$CANARY" "$f" && fail "the value leaked into $f"
done
if grep -rqF -e "$CODE" -e "${CODE//-/}" -e "$PASS" -e "$CANARY" "$V"; then fail "a secret is on disk in the clear"; fi

# A keyring-only vault whose key is lost (avell): named, reinit moves it aside and starts fresh.
if command -v keyctl >/dev/null 2>&1; then
  wa finish lock || fail "release first fixture before legacy init"
  if keyctl search @u user "${entries[0]}" >/dev/null 2>&1; then fail "first fixture still linked"; fi
  V="$SCRATCH/old/vault"
  mkdir -p "$V"
  # New roots must be durable. Prove the refusal, then model the pre-slots layout
  # from a real wrapped root, removing only this fixture's recovery material.
  if WASM_AGENT_VAULT_KEYSTORE=keyring wa volatile init --no-recovery; then fail "volatile root created"; fi
  out volatile | grep -q vault_creation_refused_no_durable_slot || fail "volatile refusal not named"
  [ ! -e "$V/root-key.wrap" ] && [ ! -e "$V/root-key.slots" ] || fail "volatile root published"
  WASM_AGENT_VAULT_KEYSTORE=keyring wa legacy init || fail "legacy seed init"
  grep -q $'^slot keyring\tkeyring' "$OUT/$n-legacy.out" || fail "legacy seed missing keyring"
  wa old-set set k --stdin < <(printf %s "$CANARY") || fail "legacy set"
  rm -- "$V/root-key.slots" "$V"/slot-recovery-*.wrap
  wa old-reveal reveal k || fail "legacy root did not open"
  [ "$(head -1 "$OUT/$n-old-reveal.out")" = "$CANARY" ] || fail "wrong legacy value"
  wa old-status status || fail "status"
  out old-status | grep -q '^WARNING: only the volatile keyring slot' || fail "no loud warning for a keyring-only vault"
  if wa old-lock lock; then fail "lock dropped the only slot"; fi
  out old-lock | grep -q lock_refused_no_durable_slot || fail "lock refusal not named"
  serial=$(keyctl search @u user "${entries[1]}") || fail "missing old key"
  keyctl unlink "$serial" @u || fail "unlink old key"
  if wa old-list list; then fail "a lost keyring-only vault opened"; fi
  out old-list | grep -q 'vault_keyring_lost_no_durable_slot' || fail "lost keyring-only not named"
  if wa reinit-noflag reinit; then fail "reinit without the flag"; fi
  wa reinit reinit --i-understand-the-old-entries-are-lost || fail "reinit"
  ASIDE=$(sed -n 's/^old vault (.*) moved aside, not deleted: //p' "$OUT/$n-reinit.out")
  [ -f "$ASIDE/vault.json" ] && [ -f "$ASIDE/root-key.wrap" ] || fail "the old files were not kept"
  grep -q '^RECOVERY CODE' "$OUT/$n-reinit.out" || fail "reinit printed no recovery code"
  if wa reinit-again reinit --i-understand-the-old-entries-are-lost; then fail "reinit of a vault with durable slots"; fi
  out reinit-again | grep -q reinit_refused_durable_slot_exists || fail "reinit refusal not named"
else
  echo "SKIP vault-slots keyring-only/reinit: no keyctl to remove the only key"
fi
echo "vault-slots ok"

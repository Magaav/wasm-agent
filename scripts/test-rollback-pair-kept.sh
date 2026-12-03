#!/usr/bin/env bash
# THE PAIR A ROLLBACK RESTORES IS THE PAIR THE *LAST* INSTALL REPLACED (03/12).
#
#   bash scripts/test-rollback-pair-kept.sh
#
# WHAT WAS MEASURED (avell update rehearsal, _queue/rehearsal-7507789.md item 4): ~/.local/bin/rollback/ still
# held the pair from 01/12 (5d7a2ec19) although 81611d2a had been installed since, because scripts/upgrade.sh -
# the path `wa update` runs - never refreshed it. scripts/deploy.sh kept the pair inline; upgrade.sh did not.
# Two installers, one fact on disk: the writer is scripts/lib/rollback-pair.sh now and both call it.
#
# Hermetic: a scratch install in TMPDIR, four tiny files as stand-in binaries, no node, no network, no build.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/rollback-pair.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-rollback-pair-XXXXXX")" || { echo "test-rollback-pair-kept: no scratch directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

checks=0
fail() { echo "FAIL test-rollback-pair-kept: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

# ---- a first install keeps nothing, and says so without failing -------------------------------
INS="$WORK/install"
mkdir -p "$INS"
wa_rollback_pair_keep "$INS" "aaa"; RC=$?
[ "$RC" = 3 ] || fail "a first install answered rc=$RC, wanted 3 (nothing to keep is not a failure)"
ok
[ ! -d "$INS/rollback" ] || fail "a first install created a rollback directory with nothing in it"
ok

# ---- install A, then install B: rollback/ holds what B replaced, not something older -------------
printf 'binary A\n' > "$INS/wa"; printf 'sentinel A\n' > "$INS/wa-sentinel"
printf 'commit=aaaaaaaaaaaa\nvia=deploy.sh\n' > "$INS/installed.txt"
wa_rollback_pair_keep "$INS" "aaaa"; RC=$?
[ "$RC" = 0 ] || fail "keeping the pair of install A answered rc=$RC"
ok
[ "$(cat "$INS/rollback/wa")" = "binary A" ] || fail "rollback/wa is not the installed binary"
ok
grep -qx 'replaced_by=aaaa' "$INS/rollback/kept.txt" || fail "kept.txt does not name the commit the kept pair was replaced by"
ok
grep -qx 'replaced_by=aaaa' "$INS/rollback/kept.txt" && grep -q '^kept_utc=' "$INS/rollback/kept.txt" \
  || fail "kept.txt does not carry its own stamp"
ok

# The measured shape: an install replaces a pair that is OLDER than the install currently on disk.
printf 'binary B\n' > "$INS/wa"; printf 'sentinel B\n' > "$INS/wa-sentinel"
printf 'commit=bbbbbbbbbbbb\nvia=upgrade.sh\n' > "$INS/installed.txt"
wa_rollback_pair_keep "$INS" "bbbb"; RC=$?
[ "$RC" = 0 ] || fail "the second install did not refresh the pair (rc=$RC)"
ok
[ "$(cat "$INS/rollback/wa")" = "binary B" ] || fail "rollback/wa is stale: it holds '$(cat "$INS/rollback/wa")' after install B"
ok
[ "$(cat "$INS/rollback/wa-sentinel")" = "sentinel B" ] || fail "rollback/wa-sentinel is stale"
ok
grep -q '^commit=bbbbbbbbbbbb' "$INS/rollback/installed.txt" || fail "rollback/installed.txt is not the record of the pair kept"
ok
grep -qx 'replaced_by=bbbb' "$INS/rollback/kept.txt" || fail "kept.txt still names the older install"
ok

# ---- both installers take the step, before they replace anything --------------------------------
grep -q 'wa_rollback_pair_keep' scripts/deploy.sh || fail "deploy.sh does not keep the pair through the library"
ok
grep -q 'wa_rollback_pair_keep' scripts/upgrade.sh || fail "upgrade.sh does not keep the pair (the 03/12 defect)"
ok
DEFINED="$(grep -rl '^wa_rollback_pair_keep()' scripts/ | sort | tr '\n' ' ')"
[ "$DEFINED" = "scripts/lib/rollback-pair.sh " ] || fail "wa_rollback_pair_keep is not defined in exactly one file: '$DEFINED'"
ok
# THE ORDER IS THE POINT: keeping the pair after the swap keeps the NEW bytes and a rollback becomes a no-op.
keep_at() { grep -n 'wa_rollback_pair_keep' "$1" | head -1 | cut -d: -f1; }
swap_at() { grep -n "cp -f \"\$NEW\" \"\$INSTALLED.new\"" "$1" | head -1 | cut -d: -f1; }
K=$(keep_at scripts/upgrade.sh); S=$(swap_at scripts/upgrade.sh)
[ -n "$K" ] && [ -n "$S" ] && [ "$K" -lt "$S" ] || fail "upgrade.sh keeps the pair at line ${K:-?} but swaps at ${S:-?}: the kept pair must be the one being replaced"
ok
K=$(keep_at scripts/deploy.sh); S=$(grep -n '^UPGRADE="\$ROOT/scripts/upgrade.sh"' scripts/deploy.sh | head -1 | cut -d: -f1)
[ -n "$K" ] && [ -n "$S" ] && [ "$K" -lt "$S" ] || fail "deploy.sh keeps the pair at line ${K:-?} but hands off to upgrade.sh at ${S:-?}"
ok

# The library ships: the install must be able to keep the pair with no checkout on disk.
grep -q 'scripts/lib/\*' scripts/deploy-shipped.json || fail "scripts/deploy-shipped.json no longer declares scripts/lib/* as shipped"
ok

echo "rollback pair kept ok: $checks checks"

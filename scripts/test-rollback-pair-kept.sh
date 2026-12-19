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
# The keeper's second argument is the commit BEING INSTALLED (B over A), never the one on disk (R7 ruling 2, below).
wa_rollback_pair_keep "$INS" "bbbb"; RC=$?
[ "$RC" = 0 ] || fail "keeping the pair of install A answered rc=$RC"
ok
[ "$(cat "$INS/rollback/wa")" = "binary A" ] || fail "rollback/wa is not the installed binary"
ok
grep -qx 'replaced_by=bbbb' "$INS/rollback/kept.txt" || fail "kept.txt does not name the commit the kept pair was replaced by"
ok
grep -qx 'replaced_by=bbbb' "$INS/rollback/kept.txt" && grep -q '^kept_utc=' "$INS/rollback/kept.txt" \
  || fail "kept.txt does not carry its own stamp"
ok

# The measured shape: an install replaces a pair that is OLDER than the install currently on disk.
printf 'binary B\n' > "$INS/wa"; printf 'sentinel B\n' > "$INS/wa-sentinel"
printf 'commit=bbbbbbbbbbbb\nvia=upgrade.sh\n' > "$INS/installed.txt"
wa_rollback_pair_keep "$INS" "cccc"; RC=$?
[ "$RC" = 0 ] || fail "the second install did not refresh the pair (rc=$RC)"
ok
[ "$(cat "$INS/rollback/wa")" = "binary B" ] || fail "rollback/wa is stale: it holds '$(cat "$INS/rollback/wa")' after install B"
ok
[ "$(cat "$INS/rollback/wa-sentinel")" = "sentinel B" ] || fail "rollback/wa-sentinel is stale"
ok
grep -q '^commit=bbbbbbbbbbbb' "$INS/rollback/installed.txt" || fail "rollback/installed.txt is not the record of the pair kept"
ok
grep -qx 'replaced_by=cccc' "$INS/rollback/kept.txt" || fail "kept.txt still names the older install"
ok

# ---- R7 ruling 2 (Fable 03/12): only a DIFFERENT, VERIFIED, previous install replaces the pair ------------------
# A redeploy of the commit already installed (run C1: the unasked redeploy of 4ae76504 over 4ae76504) keeps nothing.
BEFORE="$(cat "$INS/rollback/wa" "$INS/rollback/installed.txt" "$INS/rollback/kept.txt" | sha256sum)"
printf 'binary B2\n' > "$INS/wa"
wa_rollback_pair_keep "$INS" "bbbbbbbbbbbbbbbbbbbb"; RC=$?
[ "$RC" = 6 ] || fail "a redeploy of the installed commit answered rc=$RC, wanted 6 (same commit: the pair is not replaced)"
ok
[ "$(cat "$INS/rollback/wa" "$INS/rollback/installed.txt" "$INS/rollback/kept.txt" | sha256sum)" = "$BEFORE" ] \
  || fail "a redeploy of the installed commit changed the kept pair"
ok
case "$WA_ROLLBACK_PAIR_WHY" in *"redeploy of the running commit"*) ;; *) fail "rc 6 does not say why: '$WA_ROLLBACK_PAIR_WHY'" ;; esac
ok
# An install whose record does not name the bytes of wa is not verified: the pair stays.
printf 'commit=dddddddddddd\nsha256=%s\n' "$(printf 'not these bytes' | sha256sum | awk '{print $1}')" > "$INS/installed.txt"
wa_rollback_pair_keep "$INS" "eeee"; RC=$?
[ "$RC" = 7 ] || fail "an install whose record names other bytes answered rc=$RC, wanted 7 (not verified)"
ok
[ "$(cat "$INS/rollback/wa" "$INS/rollback/installed.txt" "$INS/rollback/kept.txt" | sha256sum)" = "$BEFORE" ] \
  || fail "an unverified install replaced the kept pair"
ok
# ...and so is one with no record of its commit at all.
printf 'via=upgrade.sh\n' > "$INS/installed.txt"
wa_rollback_pair_keep "$INS" "eeee"; RC=$?
[ "$RC" = 7 ] || fail "an install with no commit in its record answered rc=$RC, wanted 7"
ok
# A verified record (its sha256 names wa's bytes) of a different commit is kept as before.
printf 'commit=dddddddddddd\nsha256=%s\n' "$(sha256sum < "$INS/wa" | awk '{print $1}')" > "$INS/installed.txt"
wa_rollback_pair_keep "$INS" "eeee"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$INS/rollback/wa")" = "binary B2" ] || fail "a verified, different install did not replace the pair (rc=$RC)"
ok

# ---- ONE KEEPER (C1 read fix 2, Fable 03/12): upgrade.sh keeps, the deploy only names the commit ----------
grep -q 'wa_rollback_pair_keep' scripts/upgrade.sh || fail "upgrade.sh does not keep the pair (the 03/12 defect)"
ok
DEFINED="$(grep -rl '^wa_rollback_pair_keep()' scripts/ | sort | tr '\n' ' ')"
[ "$DEFINED" = "scripts/lib/rollback-pair.sh " ] || fail "wa_rollback_pair_keep is not defined in exactly one file: '$DEFINED'"
ok
# THE ORDER IS THE POINT: keeping the pair after the swap keeps the NEW bytes and a rollback becomes a no-op.
keep_at() { grep -n 'wa_rollback_pair_keep "' "$1" | head -1 | cut -d: -f1; }
swap_at() { grep -n "cp -f \"\$NEW\" \"\$INSTALLED.new\"" "$1" | head -1 | cut -d: -f1; }
K=$(keep_at scripts/upgrade.sh); S=$(swap_at scripts/upgrade.sh)
[ -n "$K" ] && [ -n "$S" ] && [ "$K" -lt "$S" ] || fail "upgrade.sh keeps the pair at line ${K:-?} but swaps at ${S:-?}: the kept pair must be the one being replaced"
ok
# deploy.sh calls the keeper ONCE, and only on the one path that swaps without upgrade.sh: the version-folder
# install, before scripts/version-install.sh moves the pointer.
CALLS="$(grep -c 'wa_rollback_pair_keep "' scripts/deploy.sh)"
[ "$CALLS" = 1 ] || fail "deploy.sh calls the keeper $CALLS times; the live path must leave it to upgrade.sh"
ok
K=$(keep_at scripts/deploy.sh)
VF=$(grep -n '^case "${WA_VERSION_FOLDERS:-0}" in' scripts/deploy.sh | head -1 | cut -d: -f1)
PT=$(grep -n 'bash "$ROOT/scripts/version-install.sh"' scripts/deploy.sh | head -1 | cut -d: -f1)
[ -n "$K" ] && [ -n "$VF" ] && [ -n "$PT" ] && [ "$VF" -lt "$K" ] && [ "$K" -lt "$PT" ] \
  || fail "deploy.sh's keep (line ${K:-?}) is not inside the version-folder branch (case at ${VF:-?}) before the pointer move (${PT:-?})"
ok
# The live invocation names the deploy's commit; the version-folder restart says the pair is already kept.
LIVE="$(awk '/# wa-deploy-upgrade-invocation: begin/{on=1} on{print} /# wa-deploy-upgrade-invocation: end/{exit}' scripts/deploy.sh)"
printf '%s\n' "$LIVE" | grep -q 'WA_UPGRADE_INSTALL_COMMIT="$COMMIT"' || fail "the live upgrade.sh invocation does not name the commit being installed"
ok
grep -q 'WA_UPGRADE_PAIR_KEPT=version-folders' scripts/deploy.sh || fail "the version-folder restart does not tell upgrade.sh the pair is kept"
ok

# ---- after a deploy, kept.txt is written ONCE and names the installed commit --------------------
# upgrade.sh's own block (between its markers), run with the deploy's environment and a counting keeper.
BLOCK="$WORK/keep-block.sh"
awk '/# wa-upgrade-keep-pair: begin/{on=1} on{print} /# wa-upgrade-keep-pair: end/{exit}' scripts/upgrade.sh > "$BLOCK"
grep -q 'wa-upgrade-keep-pair: end' "$BLOCK" || fail "upgrade.sh has no keep-pair markers to run"
ok
COUNTING="$WORK/counting-keeper.sh"
cat > "$COUNTING" <<EOF
. "$ROOT_DIR/scripts/lib/rollback-pair.sh"
eval "real_\$(declare -f wa_rollback_pair_keep)"
  wa_rollback_pair_keep() { echo "\$2" >> "$WORK/keeper-calls"; real_wa_rollback_pair_keep "\$@"; }
EOF
run_block() { # <install> [env assignments...]
  local ins="$1"; shift
  env "$@" INSTALL_DIR="$ins" ROOT="$WORK/none" WA_ROLLBACK_PAIR_LIB="$COUNTING" \
    bash -c 'say() { echo "upgrade: $*"; }; TARGET_DIR="${TARGET_DIR_OVERRIDE:-$INSTALL_DIR}"; . "$1"' _ "$BLOCK"
}
DEP="$WORK/deployed"; mkdir -p "$DEP"
printf 'binary OLD\n' > "$DEP/wa"; printf 'sentinel OLD\n' > "$DEP/wa-sentinel"
printf 'commit=0000000000aa\nvia=deploy.sh\n' > "$DEP/installed.txt"
rm -f "$WORK/keeper-calls"
# a Lua-only deploy: the candidate binary is from an older commit than the tree being installed
out="$(run_block "$DEP" SOURCE_COMMIT=b1b1b1b1b1b1 WA_UPGRADE_INSTALL_COMMIT=c0ffee0c0ffee0c0ffee0c0ffee0c0ffee0c0ff)"
[ "$(wc -l < "$WORK/keeper-calls" | tr -d ' ')" = 1 ] || fail "the keeper ran $(wc -l < "$WORK/keeper-calls") times for one deploy"
ok
grep -qx 'replaced_by=c0ffee0c0ffee0c0ffee0c0ffee0c0ffee0c0ff' "$DEP/rollback/kept.txt" \
  || fail "kept.txt does not name the installed commit: $(cat "$DEP/rollback/kept.txt")"
ok
[ "$(cat "$DEP/rollback/wa")" = "binary OLD" ] || fail "the kept binary is not the one replaced"
ok
echo "  after a deploy: $(grep replaced_by "$DEP/rollback/kept.txt") (keeper calls: $(wc -l < "$WORK/keeper-calls" | tr -d ' '))"
# the version-folder restart: the deploy kept before its pointer move, upgrade.sh must not keep the NEW pair over it
printf 'binary NEW\n' > "$DEP/wa"
run_block "$DEP" SOURCE_COMMIT=b1b1b1b1b1b1 WA_UPGRADE_INSTALL_COMMIT=c0ffee0c WA_UPGRADE_PAIR_KEPT=version-folders >/dev/null
[ "$(wc -l < "$WORK/keeper-calls" | tr -d ' ')" = 1 ] || fail "upgrade.sh kept again after the version-folder deploy had kept"
ok
[ "$(cat "$DEP/rollback/wa")" = "binary OLD" ] || fail "the version-folder restart overwrote the kept pair with the new one"
ok
# a staging run keeps nothing; a hand run of upgrade.sh names the candidate's own commit
run_block "$DEP" SOURCE_COMMIT=b1b1b1b1b1b1 TARGET_DIR_OVERRIDE="$WORK/stage" >/dev/null
[ "$(wc -l < "$WORK/keeper-calls" | tr -d ' ')" = 1 ] || fail "a staging run kept a pair"
ok
run_block "$DEP" SOURCE_COMMIT=b1b1b1b1b1b1 >/dev/null
grep -qx 'replaced_by=b1b1b1b1b1b1' "$DEP/rollback/kept.txt" || fail "a hand upgrade.sh run does not name the candidate's commit"
ok

# The library ships: the install must be able to keep the pair with no checkout on disk.
grep -q 'scripts/lib/\*' scripts/deploy-shipped.json || fail "scripts/deploy-shipped.json no longer declares scripts/lib/* as shipped"
ok

# ---- C3: a release install's .prev carries the SAME kept.txt, from the same writer ---------------------------
PREV="$WORK/prefix/.prev"; mkdir -p "$PREV"
wa_rollback_kept_record "$PREV" "cccccccccccc"; RC=$?
[ "$RC" = 0 ] || fail "wa_rollback_kept_record on .prev answered rc=$RC"
ok
grep -qx 'replaced_by=cccccccccccc' "$PREV/kept.txt" && grep -q '^kept_utc=20' "$PREV/kept.txt" || fail ".prev/kept.txt: $(cat "$PREV/kept.txt")"
ok
wa_rollback_kept_record "$WORK/no-such-dir" "x"; RC=$?
[ "$RC" = 2 ] || fail "kept.txt for a missing dir answered rc=$RC, wanted 2"
ok
# the keeper of rollback/ writes it through the same function, and bootstrap's .prev step calls it (one writer)
[ "$(grep -c 'kept.txt' scripts/lib/rollback-pair.sh)" -ge 1 ] && [ "$(grep -c "printf 'kept_utc" scripts/lib/rollback-pair.sh)" = 1 ] \
  || fail "rollback-pair.sh has more than one kept.txt writer"
ok
BOOT_KEEP="$(sed -n '/rm -rf "\$prefix\/.prev" && mkdir -p/,/for f in \$members; do install/p' scripts/linux/bootstrap.sh)"
printf '%s' "$BOOT_KEEP" | grep -q 'wa_rollback_kept_record "\$prefix/.prev" "\$candidate_commit"' \
  || fail "bootstrap.sh does not record kept.txt for .prev before it installs the new members"
ok
! grep -rnE '>+ *"?[^ ]*kept\.txt' scripts/linux/bootstrap.sh scripts/upgrade.sh scripts/deploy.sh >/dev/null || fail "a second kept.txt writer outside scripts/lib/rollback-pair.sh"
ok
grep -q 'install-record.sh node-pins.sh rollback-pair.sh' scripts/install.sh || fail "install.sh does not fetch rollback-pair.sh beside the core"
ok
echo "rollback pair kept ok: $checks checks"

#!/usr/bin/env bash
# Synthetic Linux harness slices only; no vault, kernel keys or builds.
set -euo pipefail
[[ $(uname -s) == Linux ]] || exit 0
cd "$(dirname "$0")/.."
ROOT=$PWD
base=$(mktemp -d)
trap 'rm -rf -- "$base"' EXIT
secret=.wa-test-vault-passphrase
# The retention judge must still see the EXIT trap as its last line.
[[ $(sed '/^# ---- end of the bounded gate-home block/,$d' scripts/test.sh | tail -1) == 'trap gate_exit EXIT' ]]
sed -n '/^# Phase timing:/q; /^GATE_ROOT=/,$p' scripts/test.sh > "$base/gate"
grep -q '^trap gate_exit EXIT' "$base/gate"
[[ $(wc -l < "$base/gate") -lt 100 ]]
for mode in partial complete; do
  mkdir "$base/$mode"
  rc=0
  TMPDIR="$base/$mode" mode="$mode" bash -euo pipefail -c '
    GATE_HOME_KEEP=all
    od() { printf "%064d" 0; [[ $mode == complete ]]; }
    source "$1"
    [[ $TMPDIR == "$GATE_HOME" && -s $GATE_HOME/.wa-test-vault-passphrase ]]
    touch "$GATE_HOME/diagnostic"
    exit 27
  ' _ "$base/gate" || rc=$?
  homes=("$base/$mode"/wa-gate-home-*)
  [[ -d ${homes[0]} && ! -e ${homes[0]}/$secret ]]
  if [[ $mode == partial ]]; then [[ $rc == 1 ]]; else [[ $rc == 27 && -f ${homes[0]}/diagnostic ]]; fi
done
work=$base/work
mkdir "$work"
printf synthetic > "$work/$secret"
touch "$work/diagnostic"
printf 'scratch kept for diagnosis: %s\n' "$work" > "$base/log"
wa_fast_failed_root() { echo "$base/evidence"; }
source <(sed -n '/^wa_fast_keep_row() {/,/^}/p' scripts/fast.sh)
evidence=$(wa_fast_keep_row synthetic "$base/log" "$work/.")
for copy in "$evidence/home" "$evidence/kept-work"; do
  [[ -f $copy/diagnostic && ! -e $copy/$secret ]]
done
[[ -s $work/$secret ]]
(
  unset FAST_LUA_TREE_DIR fast_build_hold
  wa_fast_keep_failed_logs() { [[ ! -e $work/$secret ]] && cp "$work/diagnostic" "$base/saved"; }
  source <(grep '^trap .*wa_fast_keep_failed_logs.* EXIT$' scripts/fast.sh)
)
[[ -f $base/saved && ! -e $work ]]
echo 'vault scratch teardown ok'

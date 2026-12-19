#!/usr/bin/env bash
# THE PRE-FLIGHT FOR A NODE'S FIRST UPDATE FROM AN INSTALL THAT PREDATES THE R7/R8 FIXES (Fable 03/12).
#
#   bash scripts/first-update-preflight.sh record <file>   # BEFORE `wa update`: refuses unless the box is clean,
#                                                          # then records the digests the kept pair must become
#   bash scripts/first-update-preflight.sh check <file>    # AFTER the update (and after anything that redeployed),
#                                                          # BEFORE `wa update --rollback`: the pair is still those
#
# WHY. On a node's first update the code that decides is split (avell update rehearsal 3, R7):
#   * the sentinel that RECEIVES the update request, and runs until scripts/deploy.sh restarts the watcher, is the
#     INSTALLED one. On avell that is v0.1.3 (81611d2a): it still parks the request of a spawned installer that ended
#     unobserved (rust/wa-sentinel/src/installer_outcome.rs:211 at 81611d2a) and replays it the first quiet tick
#     (main.rs:2973, :3064 there) - the unasked redeploy of run C1. The fix (an answered request is never re-queued)
#     only runs once the NEW sentinel does, so the box must hold nothing that sentinel can turn into a redeploy;
#   * the keeper (scripts/lib/rollback-pair.sh, called from the tree's scripts/upgrade.sh) and scripts/rollback-node.sh
#     are the NEW tree's, so a redeploy of the running commit no longer overwrites the pair - but the kept pair is the
#     one fact a rollback has, so its bytes are recorded here before and compared after, not assumed.
#
# It reads only: the install (WA_INSTALL_DIR, else ~/.local/bin) and the sentinel's box (<home>/.wasm-agent/sentinel).
# It never writes into either; <file> is the only thing written. Exit 0 ok, 1 refused (each reason named), 2 usage.
set -uo pipefail
mode="${1:-}"; out="${2:-}"
case "$mode" in record|check) ;; *) echo "usage: $0 record|check <file>" >&2; exit 2 ;; esac
[ -n "$out" ] || { echo "usage: $0 record|check <file>" >&2; exit 2; }
INSTALL="${WA_INSTALL_DIR:-$HOME/.local/bin}"
BOX="${WASM_AGENT_HOME:-$HOME}/.wasm-agent/sentinel"
PROGRAMS="wa wa-sentinel wa-term wa-operations-supervisor"
problems=0
say() { printf 'preflight: %s\n' "$*"; }
refuse() { problems=$((problems + 1)); printf 'preflight: REFUSED %s\n' "$*"; }
digest() { [ -f "$1" ] && sha256sum < "$1" 2>/dev/null | awk '{print $1}' || printf 'absent'; }
entries() { [ -d "$1" ] && find "$1" -mindepth 1 -maxdepth 1 -printf '%f ' 2>/dev/null; }

# THE BOX: nothing the installed sentinel can turn into an unasked deploy.
box() {
  local dir names problems_file ids
  for dir in requeue requests claimed; do
    names="$(entries "$BOX/$dir")"
    if [ -n "$names" ]; then
      refuse "$BOX/$dir is not empty ($names): the installed sentinel runs what is there before the new one starts; withdraw it (wa-sentinel request withdraw <id>) or let it finish, then run this again"
    else
      say "$BOX/$dir is empty"
    fi
  done
  # An installer the installed sentinel could not observe becomes a park + replay once its grace (300 s) expires.
  problems_file="$BOX/observation-problems.json"
  ids="$(grep -oE '"[0-9]{19}-[0-9]+-[0-9]{20}"' "$problems_file" 2>/dev/null | tr -d '"' | sort -u | tr '\n' ' ')"
  if [ -n "$ids" ]; then
    refuse "the sentinel holds unobserved installer(s) ($ids) in $problems_file: the installed sentinel parks and replays each one when its grace expires. For each id whose done/<id>.json shows it was spawned (answered), retire its directory the way the sentinel itself does: mv $BOX/deploy-protocol/<id> $BOX/deploy-protocol-retired/<id> - then run this again"
  else
    say "no unobserved installer is pending in $problems_file"
  fi
}

if [ "$mode" = record ]; then
  [ -f "$INSTALL/wa" ] || { refuse "no $INSTALL/wa: nothing to update"; exit 1; }
  box
  [ "$problems" = 0 ] || { say "nothing recorded: $problems reason(s) above"; exit 1; }
  commit="$(sed -n 's/^commit=//p' "$INSTALL/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  record_sha="$(sed -n 's/^sha256=//p' "$INSTALL/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
  [ -n "$commit" ] || refuse "$INSTALL/installed.txt names no commit: the keeper will not keep an unverified install (rc 7), so there would be no pair to roll back to"
  [ -z "$record_sha" ] || [ "$record_sha" = "$(digest "$INSTALL/wa")" ] \
    || refuse "installed.txt names wa sha256 ${record_sha:0:12} but $INSTALL/wa is $(digest "$INSTALL/wa" | cut -c1-12): the keeper will refuse it as unverified (rc 7)"
  [ "$problems" = 0 ] || { say "nothing recorded: $problems reason(s) above"; exit 1; }
  {
    printf 'recorded_utc=%s\ninstall=%s\ncommit=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$INSTALL" "$commit"
    for p in $PROGRAMS; do printf 'program %s %s\n' "$p" "$(digest "$INSTALL/$p")"; done
    printf 'tree %s\n' "$(digest "$INSTALL/lua-core/manifest.txt")"
    for p in $PROGRAMS; do printf 'pair_before %s %s\n' "$p" "$(digest "$INSTALL/rollback/$p")"; done
  } > "$out" || { echo "preflight: could not write $out" >&2; exit 1; }
  say "recorded in $out: the pair the update must keep is $commit ($(grep -c '^program ' "$out") programs, tree manifest $(sed -n 's/^tree //p' "$out" | cut -c1-12))"
  say "next: wa update; then, BEFORE any wa update --rollback: bash $0 check $out"
  exit 0
fi

[ -f "$out" ] || { echo "preflight: no record at $out - run '$0 record $out' before the update" >&2; exit 2; }
commit="$(sed -n 's/^commit=//p' "$out" | head -1)"
kept="$(sed -n 's/^commit=//p' "$INSTALL/rollback/installed.txt" 2>/dev/null | head -1 | tr -d '[:space:]')"
[ "$kept" = "$commit" ] && say "rollback/installed.txt names $commit" \
  || refuse "rollback/installed.txt names ${kept:-nothing}, not $commit: a rollback would not return to the install the update replaced"
while read -r kind name want; do
  [ "$kind" = program ] || continue
  have="$(digest "$INSTALL/rollback/$name")"
  if [ "$have" = "$want" ]; then say "rollback/$name is the recorded ${want:0:12}"
  else refuse "rollback/$name is ${have:0:12}, recorded ${want:0:12}"; fi
done < "$out"
want="$(sed -n 's/^tree //p' "$out")"
if [ "$want" != absent ]; then
  have="$(digest "$INSTALL/rollback/lua-core/manifest.txt")"
  [ "$have" = "$want" ] || have="$(digest "$INSTALL/lua-core.prev/manifest.txt")"
  [ "$have" = "$want" ] && say "the kept tree is the recorded one (manifest ${want:0:12})" \
    || refuse "neither rollback/lua-core nor lua-core.prev holds the recorded tree (manifest ${want:0:12}): a rollback would refuse rollback_lua_tree_missing"
fi
box
[ "$problems" = 0 ] || { say "the pair is NOT what the update replaced, or the box is not clean: $problems reason(s) above. Do not run wa update --rollback until they are answered."; exit 1; }
say "the kept pair is $commit, byte for byte: wa update --rollback returns to it"

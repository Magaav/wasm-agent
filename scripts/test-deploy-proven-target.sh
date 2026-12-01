#!/usr/bin/env bash
# DEPLOY DEPLOYS A PROVEN ARTIFACT (Fable 30/11, the deploy lane's first rule): `--commit <sha>` installs a commit
# only when it is on origin/main and a release installs it by download; otherwise it refuses naming the newest one
# that does. It never moves a node backwards without WA_DEPLOY_ROLLBACK=1. A detached tree at a proven main commit is
# accepted by ancestry - measured 30/11 on the release proof: deploy refused source_pin_stale for a detached tree at
# the green 5bf3dc6 because main had moved to 4b8a0a4, although that tree IS a main commit.
#
# Fixture: a shared clone whose main is HEAD -> P1 -> P2 (commit-tree, same tree), P1 proven by the factory's
# record (<git dir>/wa-factory/artifacts.tsv), P2 not; the network check is a stub that proves nothing. Every case
# stops before a build (WA_DEPLOY_PREBUILT_ONLY with nothing published).
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
checks=0; failed=0
ok()   { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad()  { checks=$((checks + 1)); failed=$((failed + 1)); printf '  FAIL %s\n' "$*"; }
shows() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: '$3' not found in: $(printf '%s' "$2" | tail -4 | tr '\n' '|')" ;; esac; }
hides() { case "$2" in *"$3"*) bad "$1: '$3' should not be there" ;; *) ok "$1" ;; esac; }
command -v setsid >/dev/null 2>&1 || { echo "SKIP test-deploy-proven-target: no setsid"; exit 0; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
TREE="$WORK/tree"; INSTALL="$WORK/install"; SHIM="$WORK/bin"; AGENT_HOME="$WORK/agent-home"
mkdir -p "$INSTALL" "$SHIM" "$AGENT_HOME/.wasm-agent" "$WORK/pins"
printf '#!/bin/sh\nexit 1\n' > "$SHIM/systemctl"; chmod +x "$SHIM/systemctl"
git clone -q --shared "$ROOT" "$TREE" || { echo "cannot clone $ROOT" >&2; exit 1; }
git -C "$TREE" config user.email test@example.com; git -C "$TREE" config user.name test
HEAD="$(git -C "$TREE" rev-parse HEAD)"; T="$(git -C "$TREE" rev-parse 'HEAD^{tree}')"
P1="$(git -C "$TREE" commit-tree "$T" -p "$HEAD" -m 'P1: proven')"
P2="$(git -C "$TREE" commit-tree "$T" -p "$P1" -m 'P2: the tip, no artifact yet')"
OFF="$(git -C "$TREE" commit-tree "$T" -p "$HEAD" -m 'OFF: on no main')"
git -C "$TREE" remote set-url origin "$TREE"
git -C "$TREE" checkout -q -B main "$P2"
git -C "$TREE" update-ref refs/remotes/origin/main "$P2"
mkdir -p "$TREE/.git/wa-factory"
printf '1\tbuilt\t%s\tnode-%s in 99s; installable by download: yes; code %s\n' "$P1" "${P1:0:12}" "${P1:0:12}" > "$TREE/.git/wa-factory/artifacts.tsv"
printf '#!/bin/sh\nexit 1\n' > "$WORK/no-network-proof"; chmod +x "$WORK/no-network-proof"

# The library alone.
(
  . "$TREE/scripts/lib/deploy-target.sh" 2>/dev/null || { echo "  FAIL scripts/lib/deploy-target.sh is missing"; exit 1; }
  export WA_DEPLOY_PROVEN_CHECK="$WORK/no-network-proof"
  wa_deploy_proven "$TREE" "$P1" || { echo "  FAIL P1's artifacts row does not prove it"; exit 1; }
  wa_deploy_proven "$TREE" "$P2" && { echo "  FAIL P2 is proven with no row and a network check that says no"; exit 1; }
  [ "$(wa_deploy_newest_proven "$TREE")" = "$P1" ] || { echo "  FAIL the newest proven is not P1"; exit 1; }
  mv "$TREE/.git/wa-factory/artifacts.tsv" "$WORK/tsv.saved"
  printf '#!/bin/sh\n[ "$2" = "%s" ]\n' "$P1" > "$WORK/proves-p1"; chmod +x "$WORK/proves-p1"
  [ "$(WA_DEPLOY_PROVEN_CHECK="$WORK/proves-p1" wa_deploy_newest_proven "$TREE")" = "$P1" ] \
    || { mv "$WORK/tsv.saved" "$TREE/.git/wa-factory/artifacts.tsv"; echo "  FAIL without the factory record the network scan did not find P1"; exit 1; }
  WA_DEPLOY_PROVEN_SCAN=1 WA_DEPLOY_PROVEN_CHECK="$WORK/proves-p1" wa_deploy_newest_proven "$TREE" >/dev/null \
    && { mv "$WORK/tsv.saved" "$TREE/.git/wa-factory/artifacts.tsv"; echo "  FAIL a scan of 1 commit (P2 only) proved something"; exit 1; }
  mv "$WORK/tsv.saved" "$TREE/.git/wa-factory/artifacts.tsv"
  exit 0
) && ok "the library: record first, network scan bounded, unknown is not proven" || bad "the library"

deploy() { # <install-dir> <args...> -> DEPLOY_OUT, DEPLOY_RC
  local dir="$1"; shift
  rm -f "$WORK/out" "$WORK/rc"
  setsid --fork env -u WASM_AGENT_IN_TURN -u WA_SESSION_ID -u WA_DEPLOY_ROOT PATH="$SHIM:$PATH" \
    HOME="$AGENT_HOME" WA_PORT=18799 WA_CLIENT_PORT=18800 WA_INSTALL_DIR="$dir" WA_DEPLOY_PREBUILT_ONLY=1 \
    WASM_AGENT_HOME="$AGENT_HOME" WA_DEPLOY_PIN_DIR="$WORK/pins" WA_DEPLOY_PROVEN_CHECK="$WORK/no-network-proof" \
    WA_DEPLOY_TREE_WAIT=5 ${DEPLOY_EXTRA_ENV:-} \
    bash -c 'timeout 300 bash "$1" "${@:2}" >"'$WORK'/out" 2>&1; echo $? > "'$WORK'/rc"' runner \
      "$TREE/scripts/deploy.sh" "$@" >/dev/null 2>&1
  local waited=0
  while [ ! -f "$WORK/rc" ] && [ "$waited" -lt 300 ]; do sleep 1; waited=$((waited + 1)); done
  DEPLOY_OUT="$(cat "$WORK/out" 2>/dev/null)"; DEPLOY_RC="$(cat "$WORK/rc" 2>/dev/null || echo timeout)"
}

echo "test-deploy-proven-target: the tip has no artifact"
deploy "$INSTALL" --commit "$P2" --reason t
[ "$DEPLOY_RC" != 0 ] && ok "refused (exit $DEPLOY_RC)" || bad "an unproven commit was deployed"
shows "named target_not_proven" "$DEPLOY_OUT" "refused(target_not_proven): ${P2:0:12}"
shows "it names the newest proven, as a command" "$DEPLOY_OUT" "--commit $P1"

echo "test-deploy-proven-target: a commit on no main"
deploy "$INSTALL" --commit "$OFF" --reason t
shows "named target_not_on_main" "$DEPLOY_OUT" "refused(target_not_on_main)"

echo "test-deploy-proven-target: forward only"
printf 'commit=%s\nvia=deploy.sh\n' "$P2" > "$INSTALL/installed.txt"
deploy "$INSTALL" --commit "$P1" --reason t
shows "an older target than the installed one is refused" "$DEPLOY_OUT" "refused(target_behind_installed)"
DEPLOY_EXTRA_ENV="WA_DEPLOY_ROLLBACK=1" deploy "$INSTALL" --commit "$P1" --reason "rolling back on purpose"
hides "WA_DEPLOY_ROLLBACK=1 lets a rollback through that rule" "$DEPLOY_OUT" "target_behind_installed"
rm -f "$INSTALL/installed.txt"

echo "test-deploy-proven-target: a proven commit behind the tip, from a detached tree"
deploy "$INSTALL" --commit "$P1" --reason t
shows "it deploys the proven artifact from a worktree at it" "$DEPLOY_OUT" "deploying the proven artifact ${P1:0:12}"
hides "the detached tree is NOT refused as a stale pin (ancestry decides)" "$DEPLOY_OUT" "source_pin_stale"
hides "and it does not wait for the tree to become the tip" "$DEPLOY_OUT" "canonical_busy"
[ "$(git -C "$WORK/pins/target-${P1:0:12}" rev-parse HEAD 2>/dev/null)" = "$P1" ] && ok "the target worktree is at P1" || bad "no worktree at P1"

echo "test-deploy-proven-target: --expected-sha means this exact PROVEN sha (Fable 30/11, (iv) and old requesters)"
# An old requester sends the tip, which has no artifact: a distinct answer (exit 75) naming the newest proven.
deploy "$INSTALL" --expected-sha "$P2" --request-id t1 --reason t
[ "$DEPLOY_RC" = 75 ] && ok "the unproven tip is refused with exit 75" || bad "the unproven tip: exit $DEPLOY_RC, want 75"
shows "...by name" "$DEPLOY_OUT" "refused(target_not_proven): ${P2:0:12}"
shows "...with the machine-readable newest proven" "$DEPLOY_OUT" "newest_proven=$P1"
shows "...and the sha it may ask for" "$DEPLOY_OUT" "--expected-sha $P1"
# The answer is a FIELD a sentinel keys on (Fable 30/11), not the sentence above.
T1_RESULT="$(find "$AGENT_HOME" -path '*deploy-protocol/t1/result.json' 2>/dev/null | head -1)"
shows "the request's result.json says outcome=not_proven" "$(cat "$T1_RESULT" 2>/dev/null)" '"outcome":"not_proven"'
shows "...and names the newest proven" "$(cat "$T1_RESULT" 2>/dev/null)" "\"newest_proven\":\"$P1\""
# A proven sha behind the tip is taken: it is on main, not the tip, and that is the point.
deploy "$INSTALL" --expected-sha "$P1" --request-id t2 --reason t
hides "a proven sha behind the tip is not refused as 'not exact origin/main'" "$DEPLOY_OUT" "not exact origin/main"
hides "...nor as unproven" "$DEPLOY_OUT" "target_not_proven"
shows "...and it is deployed from a worktree at it" "$DEPLOY_OUT" "deploying the proven artifact ${P1:0:12}"
# --commit and --expected-sha naming two different commits is refused.
deploy "$INSTALL" --commit "$P1" --expected-sha "$P2" --request-id t3 --reason t
shows "two different targets are refused" "$DEPLOY_OUT" "refused(target_twice)"

echo "test-deploy-proven-target: WA_DEPLOY_UNPROVEN=1 builds an unproven commit, said out loud (v)"
DEPLOY_EXTRA_ENV="WA_DEPLOY_UNPROVEN=1" deploy "$INSTALL" --commit "$P2" --reason "a source build on purpose"
hides "it is not refused" "$DEPLOY_OUT" "target_not_proven"
shows "it says the record will carry it" "$DEPLOY_OUT" "proven=unproven-by-request"
shows "the install record has the field" "$(grep -c 'proven=%s' "$TREE/scripts/deploy.sh")" "1"

echo "test-deploy-proven-target: $checks checks, $failed failed"
[ "$failed" = 0 ]

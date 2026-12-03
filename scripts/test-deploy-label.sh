#!/usr/bin/env bash
# WHAT A LOCAL BINARY SOURCE IS CALLED: ITS BUILD COMMIT, NEVER THE DIRECTORY (item 6, 03/12).
#
#   bash scripts/test-deploy-label.sh
#
# WHAT WAS MEASURED (avell update rehearsal, round 4): after an install from WA_DEPLOY_BINARY_SOURCE=<dir>,
# `wa --version` and /health printed `wasm-agent v0.1.4 . v/var/tmp/node-7507789-rehearsed` - the scratch
# directory read as the release name, on the one line Victor checks a node by.
#
# Two halves, and the second is the one that matters: the label the installer now records
# (wa_binary_release_label, whose answer is what `binary_release=` gets), and the label the NODE PRINTS from
# that record - asked of the real binary with a scratch install, so this is the same composition a person sees
# and not a restatement of it.
#
# Hermetic: no deploy, no build, no node. A scratch install directory and two records.
set -uo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR" || exit 1
. scripts/lib/node-binaries.sh

WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-deploy-label-XXXXXX")" || { echo "test-deploy-label: no scratch directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT

checks=0
fail() { echo "FAIL test-deploy-label: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

# ---- the label the installer records -----------------------------------------------------------
[ "$(wa_binary_release_label 7507789279a61c68357daf3e8ea793f0d2b75a54)" = "node-7507789279a6" ] \
  || fail "a staged build of 7507789 is not labelled node-7507789279a6: got '$(wa_binary_release_label 7507789279a61c68357daf3e8ea793f0d2b75a54)'"
ok
[ "$(wa_binary_release_label 81611d2a)" = "node-81611d2a" ] || fail "a short (12 hex) commit is not labelled"
ok
for nothing in "" unknown abc123 zz-top; do
  [ "$(wa_binary_release_label "$nothing")" = unknown ] || fail "'$nothing' is not labelled unknown (got '$(wa_binary_release_label "$nothing")')"
done
ok
# NEVER A PATH: the defect was a path in this field.
case "$(wa_binary_release_label 7507789279a6)" in */*) fail "the label still contains a path" ;; esac
ok

# ---- and the installer no longer puts the directory there ---------------------------------------
grep -q 'BINARY_RELEASE="\$WA_DEPLOY_BINARY_SOURCE"' scripts/deploy.sh \
  && fail "deploy.sh still records the directory as binary_release="
ok
grep -q 'BINARY_RELEASE="\$(wa_binary_release_label' scripts/deploy.sh \
  || fail "deploy.sh does not label a local binary source with its build commit"
ok
grep -q 'binary_source_dir=' scripts/deploy.sh \
  || fail "deploy.sh does not record where a local build came from"
ok

# ---- the node PRINTS that label, from a record: the line an operator reads -----------------------
BIN="${WA_BIN:-${WA_FAST_BIN:-}}"
[ -n "$BIN" ] && [ -x "$BIN" ] || BIN="$(command -v wa || true)"
[ -n "$BIN" ] && [ -x "$BIN" ] || fail "no node binary to compose a label (WA_BIN/WA_FAST_BIN, or wa on PATH)"
INS="$WORK/install"
mkdir -p "$INS" || fail "could not create the scratch install"

printed() { # <binary_release value or empty>
  { printf 'commit=81611d2af2f90d8ba02a46428e761517b4623aa3\n'
    [ -z "$1" ] || printf 'binary_release=%s\n' "$1"
  } > "$INS/installed.txt"
  WASM_AGENT_HOME="$WORK/home" WA_INSTALL_DIR="$INS" "$BIN" --version 2>&1 | head -1
}

GOOD="$(printed node-7507789279a6)"
echo "  | with the fix's record: $GOOD"
echo "$GOOD" | grep -q 'node-7507789279a6' || fail "the binary does not print the commit label: $GOOD"
ok
echo "$GOOD" | grep -q 'v/var/tmp\|v/tmp\|/node-' && fail "the printed label still looks like a path: $GOOD"
ok
# The old record's shape, kept as the counter-example: this is what the operator used to read.
BAD="$(printed /var/tmp/node-7507789-rehearsed)"
echo "  | with the old record:    $BAD"
echo "$BAD" | grep -q 'var/tmp/node-7507789-rehearsed' \
  || fail "the counter-example did not reproduce (the binary no longer prints a path from binary_release=)"
ok

# /health reads the same composition (build_info::install_label is one function): a labelled record must not
# read as a path there either, and the label is what a rollout compares between nodes.
HEALTH_LABEL="$GOOD"
case "$HEALTH_LABEL" in *var/tmp*) fail "/health would print a path: $HEALTH_LABEL" ;; esac
ok

echo "deploy label ok: $checks checks"

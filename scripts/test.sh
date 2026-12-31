#!/usr/bin/env bash
# Smoke test for the Rust+Lua wasm-agent: build, then exercise memory and a WASM plugin.
set -euo pipefail
# A skipped test must be visible in the verdict, not only in the middle of the log:
# "smoke ok" over a run that skipped the UI tests claims more than it did.
SKIPPED=0
cd "$(dirname "$0")/.."
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh" && wa_git_isolate
# ^ EVERY ROW THIS RUNNER STARTS INHERITS A CLEAN GIT ENVIRONMENT (27/11): one owner clears it before the first row.
export PATH="$HOME/.cargo/bin:$PATH"

# The disk is a reserved resource too, and this is the reservation. It is read here - before the
# environment fence below and before the first `cargo` line - so a run that cannot finish is refused
# before any of it is paid for. On 2026-09-30 this node reached 1.9 GB free and nothing said so: a gate
# died 10.6 seconds into its build with `There is not enough space on the disk. (os error 112)` and the
# only signal was a cargo error deep in a log, while the same commit passed in 21.4 minutes once space
# was freed. The floor is a measurement of what one run costs, and the refusal names both numbers; the
# derivation, and what that measurement does not settle, are the header of scripts/check-disk-floor.sh.
# It runs outside the fence deliberately: the floor is this file's, an ambient variable cannot move it,
# and `--floor-bytes` is the one deliberate way past it.
bash scripts/check-disk-floor.sh

# A scratch DB does not isolate profile/config/effect files. Fence the ENTIRE gate,
# including new fixtures whose authors might otherwise forget to select a home.
# Keep the explicit skip request, the in-turn deploy guard, this gate's own parallelism
# knob and the count that bounds this gate's own home; never inherit provider accounts, a real
# instance registry, a job auth token, or the user's runtime paths. The knobs are numbers, not
# runtime state.
while IFS= read -r variable; do
  case "$variable" in
    WASM_AGENT_SKIP_UI_TESTS|WASM_AGENT_SKIP_UI_BROWSER|WASM_AGENT_IN_TURN|WA_GATE_JOBS|WA_GATE_HOME_KEEP|WA_CHECK_JOBS) ;;
    WASM_AGENT_*|WA_*|OPENAI_*|OPENCODE_*|ANTHROPIC_*) unset "$variable" ;;
  esac
done < <(compgen -e)

# The gate builds test artifacts, not shippable ones. `wa-host`'s build script refuses to embed empty
# code-mode assets unless this is set by name, because that is the exact defect that shipped on
# 2026-10-22 (a plain `cargo build` produced a native-default binary that failed every run). The real
# shipping build is proven separately by scripts/test-codemode-shipping.mjs and by deploy.sh.
export WA_CODEMODE_ALLOW_EMPTY=1

# Build/test parallelism is the repository's knob, not whatever cargo happens to do. With it
# unset - the default - every `cargo` below compiles one job per logical core (16 on the machine
# this was measured on), so two concurrent gate runs each claim the whole box and the second one
# only makes the first slower. WA_GATE_JOBS=<n> caps both cargo's build job count and the test
# harness's thread count; an explicit CARGO_BUILD_JOBS or RUST_TEST_THREADS still wins, because a
# request for one variable is more specific than one number for both. The measurement behind this,
# and why the default is still the uncapped one, are in docs/EVOLUTION.md ("Gate parallelism").
if [ -n "${WA_GATE_JOBS:-}" ]; then
  export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$WA_GATE_JOBS}"
  export RUST_TEST_THREADS="${RUST_TEST_THREADS:-$WA_GATE_JOBS}"
fi
# The run says what it ran with, so two gate times can be compared without guessing which
# parallelism produced them.
echo "gate parallelism: cargo jobs=${CARGO_BUILD_JOBS:-cargo default} test threads=${RUST_TEST_THREADS:-harness default} (WA_GATE_JOBS=${WA_GATE_JOBS:-unset})"
# ---- the gate's own temp, bounded -----------------------------------------------------------------
# This home is the whole gate's isolated WASM_AGENT_HOME, 22 MB measured, and until now every run kept
# it: 278 `wa-gate-home-*` directories were measured in this machine's temp root, beside the merge
# lane's 135 clones (the larger half of the same leak, bounded the same way in scripts/merge-lane.mjs).
# A day of gates therefore cost a day of temp, and the disk filled: the retained log of the run that
# died for it is `.wasm-agent/merge-lane-batch14.json.gate.log` - `There is not enough space on the
# disk. (os error 112)` at 1.9 GB free of 477 GB, ten seconds into a comment-only change's gate.
#
# THE POLICY. A passing run removes its home: a pass has nothing to diagnose, and its verdict line,
# exit status, skip count and sha256-pinned log are the record. A failing run keeps its own, because
# that is the state of the run that went red (profile, db, instance registry, whatever a test wrote
# into it) and it is 22 MB, not a gigabyte. A sweep of the family then keeps the newest
# WA_GATE_HOME_KEEP failures (default 1) and deletes the older ones, so a day of gates costs one home
# instead of one per run.
#
# LIVENESS DECIDES WHAT MAY BE PRUNED, NOT AGE, and where the name carries no pid the window is a
# fallback with its arithmetic stated rather than a claim about rollouts. The pid of the run is part of
# the directory name, so a sweep never touches a home whose process is still alive: on a machine running
# more than one gate - the plugin-staging note below is what deleting a live sibling's temp already cost
# this repository - that would turn a passing neighbour into an unattributed red gate. A home whose name
# carries no pid is from before this change: it is pruned only once it is an hour old, and that hour is
# the lane's own gate timeout (`--timeout-seconds`, 3600 s by default) and not comfortably more than it.
# Unlike the clone family, no queue arithmetic enters here: the lane waits for its slot BEFORE this block
# runs, so a home cannot be aged by a wait - but a gate started by hand, or by a lane whose timeout was
# raised, can still be running at that boundary and is then a candidate. Residual limits, named: the
# predicate here is Cygwin `kill -0`, which cannot see a native Windows pid; and a gate killed by a
# signal it does not trap leaves its home behind - the next gate's sweep is what removes it, and that
# sweep bounds the family.
#
# A PASSING RUN'S TRAP IS SILENT, and that is not a style choice: `scripts/merge-lane.mjs` reads this
# gate's LAST line as its verdict (`smoke ok`), so a notice printed after it - even on stderr, which the
# lane streams into the same log - would make the lane read its own pass as `gate_failed`. The failing
# path may speak, because a failing run has no verdict line to protect.
#
# THE KNOBS EXIST TO FALSIFY THE BOUND, not to tune it: WA_GATE_HOME_KEEP=all keeps every home forever
# (exactly the behaviour that filled the disk), WA_GATE_HOME_KEEP=0 keeps nothing (a failure with
# nothing left to diagnose).
GATE_HOME_KEEP="${WA_GATE_HOME_KEEP:-1}"
case "$GATE_HOME_KEEP" in
  all) ;;
  ''|*[!0-9]*) echo "gate home: WA_GATE_HOME_KEEP must be a non-negative whole number or 'all' (got '$GATE_HOME_KEEP')" >&2; exit 4 ;;
esac
GATE_ROOT="${TMPDIR:-/tmp}"  # where gate homes (and the suites' own scratch) live
GATE_HOME="$(mktemp -d "${TMPDIR:-/tmp}/wa-gate-home-$$-XXXXXX")"
if command -v cygpath >/dev/null 2>&1; then
  export WASM_AGENT_HOME="$(cygpath -w "$GATE_HOME")"
else
  export WASM_AGENT_HOME="$GATE_HOME"
fi
export WASM_AGENT_RENDEZVOUS="" WASM_AGENT_RELAY="" WASM_AGENT_MANAGED=0
export WASM_AGENT_LLM_BASE_URL=http://127.0.0.1:1 WASM_AGENT_LLM_API_KEY=fixture-only
export HTTP_PROXY="" HTTPS_PROXY="" ALL_PROXY="" NO_PROXY=127.0.0.1,localhost,::1
echo "gate isolated home: $WASM_AGENT_HOME (a passing run removes it; a failing run keeps its own, newest $GATE_HOME_KEEP of this family kept: WA_GATE_HOME_KEEP)"

# Runs on every exit path, including the first `exit 1` of a failing section - which is the path that
# used to leave the home behind. It exits with the status it was given, so a bounded gate home can
# never change what the gate says about the tree; that is asserted by
# scripts/test-merge-lane-retention.mjs against a sliced copy of this very block.
gate_home_release() {
  local status=${1:-$?} home="$GATE_HOME" keep="$GATE_HOME_KEEP" root="${GATE_ROOT:-${TMPDIR:-/tmp}}"
  local ranked='' line='' path='' name='' pid='' index=0 own_kept=0 budget=0
  set +e
  # 1. This run's own home. A pass costs nothing; so does a failure when the bound is 0. `own_kept`
  #    is what the family budget below subtracts, because the budget counts this run's own home: it
  #    is the newest by construction, and a budget of 1 spent on somebody else's home keeps two.
  if [ "$keep" = "all" ]; then
    own_kept=1
  elif [ "$status" -eq 0 ] || [ "$keep" = "0" ]; then
    # Silent on purpose (see above); a home that survives this is one whose pid is already dead, so
    # the next sweep removes it.
    rm -rf "$home" 2>/dev/null
  else
    own_kept=1
    printf 'gate isolated home: %s (kept: this run exited %s, WA_GATE_HOME_KEEP=%s)\n' "$home" "$status" "$keep" >&2
  fi
  # 2. The family: the newest `keep` homes survive, and a home whose process is alive is not a
  #    candidate at all. Only a failing run narrates this - a pass has a verdict line to protect.
  if [ "$keep" != "all" ]; then
    budget=$((keep - own_kept))
    [ "$budget" -lt 0 ] && budget=0
    ranked="$(find "$root" -maxdepth 1 -name 'wa-gate-home-*' -printf '%T@ %p\n' 2>/dev/null | sort -rn)"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      path="${line#* }"
      [ -d "$path" ] || continue
      [ "$path" = "$home" ] && continue
      name="${path##*/}"
      case "$name" in
        wa-gate-home-[0-9]*-??????)
          pid="${name#wa-gate-home-}"; pid="${pid%%-*}"
          kill -0 "$pid" 2>/dev/null && continue ;;              # a live sibling's home is never a candidate
        wa-gate-home-??????)
          [ -n "$(find "$path" -maxdepth 0 -mmin +60 2>/dev/null)" ] || continue ;;   # a pre-lease home
        *) continue ;;
      esac
      index=$((index + 1))
      [ "$index" -le "$budget" ] && continue
      if rm -rf "$path" 2>/dev/null; then
        [ "$status" -ne 0 ] && printf 'gate home: removed %s (only the newest %s home(s) of a run that failed are kept)\n' "$path" "$keep" >&2
      else
        [ "$status" -ne 0 ] && printf 'gate home: could not remove %s; the next sweep will see a dead pid\n' "$path" >&2
      fi
    done <<<"$ranked"
  fi
  exit "$status"
}
gate_exit() {
  local status=$?
  rm -f -- "$GATE_HOME/.wa-test-vault-passphrase" || exit 1
  if declare -F gate_fixture_cleanup >/dev/null; then gate_fixture_cleanup; fi
  if declare -F gate_phase_summary >/dev/null; then gate_phase_summary; fi
  gate_home_release "$status"
}
trap gate_exit EXIT
# ---- end of the bounded gate-home block: scripts/test-merge-lane-retention.mjs slices this file at
# the line above and runs these exact bytes with its own body, so the policy is tested where it lives.


# A fresh, per-run sealed-file backend for nested scratch homes, including Rust subprocesses.
if [[ $(uname -s) == Linux ]]; then
  export TMPDIR="$GATE_HOME"
  export WA_TEST_VAULT_ROOT="$GATE_HOME"
  (umask 077; od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$WA_TEST_VAULT_ROOT/.wa-test-vault-passphrase") || exit 1
fi

# Phase timing: instrumentation, not a redesign. Every phase marker below is a call between two
# existing commands, so no check is added, removed, reordered or skipped; the table is printed into
# this log before the verdict line (which must stay last) and written as JSON. scripts/lib/gate-phases.sh
. scripts/lib/gate-timing.sh
# carries the contract. Until this landed, a 21-minute gate log had no durations in it at all.
. scripts/lib/gate-phases.sh
. scripts/lib/gate-timing.sh
# gate_exit retains phase reporting and the original exit status on failure.
run_proof_fixture() {
  local kind="$1" minimum="$2" status=0 nested_skipped
  shift 2
  local log="${DB:-$GATE_HOME/proof}.$kind-proof.log"
  gate_run "$@" > "$log" 2>&1 || status=$?
  if ! nested_skipped="$(node scripts/lib/proof-verdict.cjs "$kind" "$status" "$minimum" < "$log")"; then
    echo "FAIL: $kind proof; retained output: $log" >&2
    tail -40 "$log" >&2
    exit 1
  fi
  SKIPPED=$((SKIPPED + nested_skipped))
  tail -4 "$log"
}

# BEGIN wave-owner safety proofs (required, not coverage discovery)
run_proof_fixture waveOwner 53 node scripts/test-wave-owner-refusal.mjs
run_proof_fixture waveOwnerMutations 3 node scripts/test-wave-owner-mutations.mjs
run_proof_fixture waveCorners 24 node scripts/test-wave-activity-corners.mjs
run_proof_fixture waveDerived 55 node scripts/test-wave-derived-state.mjs
gate_run node scripts/test-wave-withdrawal.mjs
gate_run node scripts/test-rows-clear-git-env.mjs
gate_run node scripts/test-lane-guard-session.mjs  # a worker cannot name its parent's session through WA_OPERATION_SESSION
# AN INSTALLER DOES NOT INHERIT A GIT REPOSITORY (installer-refuses-a-target, item 7): deploy.sh, upgrade.sh and the
# bootstraps must clear GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE before their first git call, because a git hook hands
# them to every child and the installer would then resolve somebody else's repository as its ROOT.
gate_run bash scripts/test-installer-clears-git-env.sh
# A REFUSED DEPLOY DOES NOT WRITE THE RUNNING DEPLOY'S RESULT (installer-refuses-a-target, item 6): a refusal that never
# took the running-state record writes only its own request, so a follower of the first deploy never reads the
# second one's refusal as its own failure.
gate_run bash scripts/test-deploy-refusal-keeps-the-running-result.sh
# /health NAMES ITS INSTALL AND ITS SUPERVISOR (installer-refuses-a-target, item 4): a runtime-worktree.txt naming a
# path that no longer exists, and a supervisor record naming another home - the 24/11 shape - are both answered.
WA_BIN="$BIN" gate_run bash scripts/test-health-names-its-install.sh
WA_BIN="$BIN" gate_run bash scripts/test-mcp-page-http.sh
# A ROW BUILDS ITS ENVIRONMENT ONCE (installer-refuses-a-target, item 10): a statement that runs an installer through a
# line continuation lost its env prefix to one stray line on 25/11 and deployed to the LIVE install.
gate_run bash scripts/test-rows-build-one-environment.sh
# A RELEASE DOOR NAMES A MISSING INSTALL BEFORE IT EXECS ANYTHING (installer-refuses-a-target, item 11): a node
# installed from a bundle with no scripts/release-install.sh answered bash 127 and a mute "failed"; it now answers
# release_install_missing with a code of its own.
gate_run bash scripts/test-release-door-names-a-missing-install.sh  # a row that writes a git repository must clear git's redirect (or say why)

# The node's build heat and build seeding (change/gate-speed, 21/11). Both are about the gate itself, so
# they belong in the gate: one heavy build at a time with a bounded job count, and a NEW target dir
# seeded from the newest sibling - never a seed that makes a tree run another tree's code. Each runs in
# its own scratch home (.mjs fixtures) and the seeding row needs a filesystem where reflink works.
gate_run node scripts/test-build-heat.mjs
gate_run node scripts/test-build-seed.mjs
run_proof_fixture waveActivityFix 62 node scripts/test-wave-activity-fix.mjs
# END wave-owner safety proofs

gate_phase_begin build
ACTUAL_RELEASE_BUILD_LOG="$(git rev-parse --git-path "wa-release-build-${GATE_HOME##*/}.log")"
echo "actual release build retained: $ACTUAL_RELEASE_BUILD_LOG"
gate_run cargo build --release --offline --manifest-path rust/Cargo.toml >"$ACTUAL_RELEASE_BUILD_LOG" 2>&1 \
  || { build_status=$?; cat "$ACTUAL_RELEASE_BUILD_LOG" >&2; exit "$build_status"; }

# BEGIN sentinel-intake required proofs
# One thread: wa-sentinel's tests share process-wide environment (PATH, WASM_AGENT_HOME, ports) and not
# every reader takes ENV_LOCK, so two threads raced - "program not found" / a foreign home, a different
# test each time (04/11: 1 in 5 runs). The whole suite is ~26 s; it runs once (the release-profile rerun
# of the same tests further down was removed: same assertions, a second compile, a second chance to race).
gate_run cargo test --offline --manifest-path rust/wa-sentinel/Cargo.toml -- --test-threads=1
# The rendezvous sheds FAIRLY (19/11 12:20-12:45 UTC: 503 too_many_connections to everyone, the fleet did
# not converge for half an hour). Relayed calls may no longer take the connections that polls and binding
# checks need: a reservation is held back for those lanes, one caller and one target are each capped, and
# every shed answer carries Retry-After in the header and retry_after_ms in the body. The unit tests hold
# the policy. tests/storm.rs reproduces the WHOLE event with four scratch nodes that have real ed25519
# keys, 300 held sockets past the base cap, and a proxy the test owns so the link can be CUT for 60 s:
# every node must answer a real relayed call after the restore (measured: 252 ms after the link came
# back, peak 301 connections), and ordinary traffic converges (this test FAILS on the base registry with
# 503 too_many_connections). Hermetic: a temp db, scratch keys, no live fleet.
gate_run cargo test --offline --manifest-path rust/Cargo.toml -p wa-rendezvous
if [ "${OS:-}" = "Windows_NT" ]; then
gate_run cargo build --offline --manifest-path rust/wa-sentinel/Cargo.toml
# ABSOLUTE, from `--absolute-git-dir`: `--git-path` prints `.git/<name>` relative to the cwd, and these
# paths are handed to a NATIVE Windows process (`cygpath -w` of a relative path stays relative). The
# installer refuses a non-rooted scratch (`absolute existing install/home required`) and the whole gate
# dies on a proof directory it created itself - measured 2026-10-26, gate lane #238 and #239.
SERVICE_PROOF="$(git rev-parse --absolute-git-dir)/service-gate-$(date +%s)-$$"
# A CONTAINER'S WATCHER START RETRIES AND SAYS SO (Fable 26/11, work): deploy/wa-start-watcher.sh - bounded backoff, a line
# per try, and one give-up line in sentinel.log when it runs out. The entrypoint the image ships calls it instead of a bare
# `wa-sentinel start`.
gate_run bash scripts/test-sentinel-start-retry.sh
gate_run node scripts/test-sentinel-service.cjs "$PWD/rust/wa-sentinel/target/debug/wa-sentinel.exe" "$(cygpath -w "$SERVICE_PROOF/cli")"
gate_run powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$(cygpath -w "$PWD/scripts/test-sentinel-service-installer.ps1")" -Scratch "$(cygpath -w "$SERVICE_PROOF/installer")"
INTAKE_PROOF="$(git rev-parse --absolute-git-dir)/intake-gate-$(date +%s)-$$"
run_proof_fixture sentinelIntake 10 python scripts/test-sentinel-intake-cli.py --sentinel "$PWD/rust/wa-sentinel/target/debug/wa-sentinel.exe" --evidence "$INTAKE_PROOF/cli"
run_proof_fixture sentinelIntakeMutants 2 python scripts/test-sentinel-intake-mutants.py --repo "$PWD" --evidence "$INTAKE_PROOF/mutants"
else
  echo "SKIP: Windows service CLI/installer proofs (native SCM unavailable)"
  SKIPPED=$((SKIPPED + 1))
  echo "SKIP: Windows Job CLI proof (portable native intake tests above are required)"
  SKIPPED=$((SKIPPED + 1))
fi
# END sentinel-intake required proofs
gate_run node scripts/test-sentinel-service-deploy.cjs
if [ "${OS:-}" = "Windows_NT" ]; then
  gate_run node scripts/test-sentinel-reconcile.cjs "$PWD/rust/wa-sentinel/target/debug/wa-sentinel.exe" "$(cygpath -w "$GATE_HOME/rc")"
else
  echo "SKIP: native Windows reconciliation CLI fixture (1 skipped)"
  SKIPPED=$((SKIPPED + 1))
fi
gate_run node scripts/test-install-isolation.mjs
gate_run node scripts/test-gate-check.mjs
# AN ENTRY GUARD ASKS BY REAL PATH (24/11, work): the host build of a deploy ran through a symlinked pin
# worktree and did NOTHING - empty output, exit 0 - so the deploy died 361 s later with 'no built binary'
# and no line saying why. Cheap: it never builds, and it keeps the fragile idiom from being copied.
gate_run node scripts/test-main-module-entry.mjs
# THE LANDING QUEUE, SEVEN ROWS BY SUBJECT (01/12): the same 202 checks the fast path runs, split so that no row
# is nine minutes long. Wired here as well as in scripts/fast.sh, or the gate would run a seventh of the evidence.
gate_run node scripts/test-landing-queue.mjs
gate_run node scripts/test-landing-queue-delta.mjs
gate_run node scripts/test-landing-queue-recovery.mjs
gate_run node scripts/test-landing-queue-deploy.mjs
gate_run node scripts/test-landing-queue-ship.mjs
gate_run node scripts/test-landing-queue-train.mjs
gate_run node scripts/test-landing-queue-lane.mjs
gate_run node scripts/test-landing-queue-prove.mjs
gate_run node scripts/test-prove-budget.mjs
gate_run node scripts/test-queue-code-closure.mjs
gate_run node scripts/test-landing-queue-seat.mjs
# THE INVENTORY STAYS AN INVENTORY (Fable 27/11): every private wait below the shared 60 s and every crate that crosses a
# queue or a socket must be named in docs/missions/reports/seam-inventory.md, and the inventory must carry at least one
# KEEP with its reason. It derives the facts from the tree, so a new private wait cannot appear unlisted.
gate_run node scripts/test-seam-inventory.mjs
# ONE QUESTION, ONE OWNER (ARCHITECTURE.md law 17, Victor 27/11): a second answer to a question the seam inventory already
# gives an owner fails by name. It derives the waits from the tree, so a new private timeout cannot be added quietly.
gate_run node scripts/test-one-question-one-owner.mjs
# The module map: every tracked path belongs to exactly one module (factory/module-map.md). An unowned path is
# refused by name, which is what makes a missing module visible before it becomes a hole in every selection.
gate_run node scripts/test-module-map.mjs
# The engine plan beside the old selection - ADVISORY: it records what each would do and decides nothing (phase 3).
gate_run node scripts/test-engine-plan.mjs
gate_run node scripts/test-engine-select.mjs
gate_run node scripts/test-engine-stack.mjs
gate_run node scripts/test-queue-stale.mjs
# The proof engine's own judges: a break inside a module moves only that module, a break of its interface moves
# it and its direct dependents, a comment is not an interface, and asking twice costs nothing (08/12).
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-engine
gate_run node scripts/test-deploy-pin-prune.mjs
run_proof_fixture producer 16 node scripts/test-producer-admission.mjs
gate_run node scripts/test-full-gate-proof.mjs
gate_run node scripts/test-runtime-install-binding.mjs
gate_run node scripts/test-wave-ship.mjs
gate_run node scripts/test-wave-hot-guards.mjs
gate_run node scripts/test-wave-monitor-budget.mjs
gate_run node scripts/test-parallel-finish.mjs
# The execution and automation contracts have native, model-free adversarial tests.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-operation -p wa-jobs
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities file_search::tests
# A remote call is never killed for waiting (change/remote-pending, review r1 MUST 3): the relay stamps the
# caller's deadline and the node installs it as this run's cancel flag; the FOREGROUND bash cancels its own
# operation when it flips, and the adopted operation must survive it and run exactly once. This drives the
# real flag (host::set_run_cancel_probe + serve::test_set_run_cancel) against real operations, so it needs
# a scratch HOME - manager() roots its records there once per process. HOME=$GATE_HOME is that home; the
# test itself refuses to run when HOME is not a scratch/temp directory or is the node's own ~/.wasm-agent.
gate_run env HOME="$GATE_HOME" cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities adoption_survives_the_relay_deadline
# A relayed await answers at the caller wait_ms instead of holding the relay and a peer slot until the
# operation settles (verification r3). It starts real operations, so it needs the gate scratch HOME.
gate_run env HOME="$GATE_HOME" cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities await_returns_at_its_own_wait
# The certificate authorities every outbound TLS connection trusts (rust/wa-tls): SSL_CERT_FILE and
# SSL_CERT_DIR are read the way OpenSSL reads them, and each client path answers a scratch HTTPS
# server presenting a certificate from a private CA. Without the variables the handshake is refused
# as the certificate step (never as a timeout, never by falling back to the compiled-in roots); with
# them it completes. The paths are the provider call and the release fetch (wa-capabilities), the
# mesh relay hop (wa-host), the guest's own exchange and its websocket (wa-kernel-runtime) and the
# relay answer (wa-rendezvous). Each row names its own module because the filters above name theirs.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-tls
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities tls_anchor_tests
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-host tls_anchor_tests
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-kernel-runtime tls_anchor_tests
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-rendezvous tls_anchor_tests
# The line boundaries `host.http_sse` hands over are tested against real recorded SSE bodies (under
# `tests/fixtures/subscription/`, kept as generic SSE recordings): a reader that re-frames or drops a
# line fails here. Every filter above names its own module, so this one is named explicitly.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities sse_line_tests
# The OpenAI-compatible stream must show a tool decision while the call is being written. These are
# the reader's own events, captured from a real loopback SSE body and checked against
# `tests/fixtures/decision-events/parity.json`.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities decision_stream
# The ticker's clock is the twin of `cli_view.duration` on the Lua side: the elapsed time of a
# call that has not finished can only be computed by the host, so both sides pin the same three
# values and a one-sided change fails here rather than on a screen.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities ticker_tests
# The console size is the one number the CLI cannot learn for itself, and the only thing standing
# between a detached console (which reports 0x0, not failure) and a screen wrapped to nothing.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities terminal_tests
# The native editor is the only side that can edit input while Lua is blocked. Its
# parser, history, multiline viewport and submit/clear behavior are not Lua tests.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-term terminal_editor::tests
# The live region (TUI polish 2, items 1-3): every row it draws is one SCREEN row at 60/80/120/200
# columns - a 300-column code line included - and twenty ticks of the running call move nothing.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-term --test live_region
# The transcript is the chat itself: item G's repaint-from-state - a chat resized 120 -> 60 -> 120
# is the view a session at that width shows, and a long session draws one screenful and re-measures
# nothing at an unchanged width.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-term transcript::tests
# The debounced repaint itself: the 150 ms deadline is a DECISION a test makes - not due before it,
# due at it - and the clear it emits covers the screen AND the scrollback.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities repaint_tests
# The graph is a capability the agent navigates its own code with, so its extractor and
# incremental reindex are part of the contract, not a side project.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-graph
# The one store three libraries share (rust/wa-kv): the namespaced adapter that presents the host's
# per-component kv through `wa-queue`, `wa-bus` and `wa-state` (docs/QUEUE.md item 1, docs/BUS.md
# "Retention", docs/STATE.md). It has no wasmtime in it, so it runs here beside the other crates.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-kv
# The grant policy's own crate: what a rule means, what a check answers and what the audit keeps.
# Until 23/11 it ran in no row at all, which is how policies/default.json came to refuse two keys the
# wa-whatsapp component writes on every settle (queue, holds) with nothing red anywhere. One of its
# tests now holds the shipped file against that component's own write sites.
gate_run cargo test --offline --manifest-path rust/Cargo.toml -p wa-grant-policy
# Queue phase 2 (docs/QUEUE.md, "Phase 2"): the request payload, the signed worker envelope with its
# admission rules, the remote-first preference policy and the two-node simulation (two queues, two
# clocks and a relay in one process). No wasmtime in it, so it runs here beside the other crates.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-stt-remote
# The node half of phase 2 (rust/wa-kernel-runtime/src/stt_node.rs): the relay handler a remote
# worker calls, the audio's lease rule, the component slot that mirrors a job, and the operator view.
# The library above proves the two-node *logic*; these prove the host's dispatch and admission.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-kernel-runtime stt_node::
# The stt seam as a component (wit/stt): build the artifact, then prove the seam against it - the
# guest admits a call, refuses its own replay from its own ledger, and the five capabilities answer
# byte-identically with the component absent and installed (scripts/test-stt-seam.sh).
gate_run bash scripts/test-stt-seam.sh --offline
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities graph::tests
# WASI components and service components (docs/COMPONENTS.md, docs/SERVICE-COMPONENTS.md). Three
# fixtures, one per runner, each with its own end-to-end test in wa-kernel-runtime: `svc-echo-wasip1` (a plain
# wasip1 core module on the raw wa_sock/wa_ctl imports), `svc-echo-v1` (a wa:kernel@0.1 component,
# the compat path) and `svc-echo` (a wa:kernel@0.2 component, WASI 0.3 native async). Five more
# (`svc-wasi-{env,stdin,fs,net,kv}`) are the WASI grant-policy fixtures (docs/WASI-INTERFACES.md):
# one per tier B interface, each imported alone so its test can tell "granted" from "not granted".
# `svc-drain` is the drained-hot-swap fixture (docs/SERVICE-COMPONENTS.md, "A swap waits for the work
# in flight"): it consumes one queue job, takes its time over it and reports `idle` when a swap asks,
# which is what proves a swap completes the job exactly once instead of retrying it.
# A fixture that did not build turns its test into a skip that says so; it never passes by absence.
# A component is its own cargo workspace and `build-components.sh` reads the module from
# `rust/components/<name>/target/<target>/release/` (a redirect would make it install nothing and
# silently turn this into a skip), so a gate-wide CARGO_TARGET_DIR - which the host build and the
# `cargo test` lines above deliberately honour - is unset for the component builds only.
SERVICE_FIXTURE_DIR="$(mktemp -d)"
if env -u CARGO_TARGET_DIR WA_COMPONENTS_DIR="$SERVICE_FIXTURE_DIR" bash scripts/build-components.sh svc-echo svc-echo-v1 svc-echo-wasip1 svc-wasi-env svc-wasi-stdin svc-wasi-fs svc-wasi-net svc-wasi-kv svc-drain >/dev/null 2>&1; then
  export WA_TEST_SERVICE_DIR="$SERVICE_FIXTURE_DIR"
else
  echo "note: the service fixtures were not built (no wasm32-wasip1/wasip2 toolchain?); the three service end-to-end tests are skipped"
fi
# The node governance wiring (docs/GRANT-POLICY.md, docs/TELEMETRY.md, docs/REPLAY.md): the policy
# engine's checks in the wa:kernel host calls, the telemetry recording points and the bounded
# stores' quotas, each with unit tests of its own. Both runners are covered: the wa:kernel@0.1
# compat path (service_components.rs) and the wa:kernel@0.2 native-async path (service_components_v2.rs).
# Three crates now hold these, so the filters are split: the runner and its providers
# (wa-kernel-runtime), the policy and its stores (wa-governance), the registry and the capability
# surface (wa-capabilities). A filter left on the binary would match nothing and pass by absence.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-kernel-runtime -- components::tests services::tests service_components::tests service_components_v2::tests state_host::tests bus_host::tests queue_host::tests drain::tests
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-governance -- node_policy::tests node_telemetry::tests store::tests
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities -- capabilities::tests
# A capability's registration is DATA (mission capability-registration-is-data): every row lives in a
# file under src/capability_rows/, one file per area, and capabilities.rs declares none - so adding or
# moving a capability never edits the file every other capability edits. Both rows read the sources on
# disk. The first fails on the code before that change, by name: 152 rows were still in capabilities.rs.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities --test capability_registration --test capability_row_discovery
# Run the serve-level invariants, each a measured regression: routing by session (a wake carries its
# conversation in the body's `thread`, not the auth header) and the UI version tracking content rather
# than mtime (a `cp -f` of identical files must not force every open page to reload).
# The shipped default policy and its install (docs/GRANT-POLICY.md, "The shipped default"): the file
# parses, an operator's policy.json is never overwritten, a missing one is installed once, and a
# component the file does not name is named rather than discovered as a refused write later. Hermetic:
# scratch directories, no cargo, no network. `cargo test -p wa-governance node_policy::tests` above is what
# proves the default keeps the components of this tree working.
gate_run bash scripts/test-install-default-policy.sh
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities serve::
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities subagents::
# What an operation says about itself when its bound kills it: the measured phases, and never a
# cause it cannot know. A pure function of the operation record, so it is tested as one - the
# sentence it replaced was quoted onward as a diagnosis of a read-only `grep`.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities deadline_note_tests
# The named-instance lifecycle, against two real co-located nodes: separate homes, keys, databases
# and ports; a refused wrong listener; and a stop/restart of one that cannot reach the other. No
# model and no network, so it belongs in the hermetic gate rather than the on-demand guest e2e.
gate_phase_begin instances
cargo build --release --offline --manifest-path rust/wa-sentinel/Cargo.toml >/dev/null
gate_run node scripts/test-sentinel-ownership.cjs "rust/wa-sentinel/target/release/wa-sentinel"
gate_run node scripts/test-sentinel-task-launcher.mjs
gate_run node scripts/test-recovery-diagnosis.mjs
if command -v powershell.exe >/dev/null 2>&1; then
  gate_run powershell.exe -NoProfile -NonInteractive -File scripts/test-restore-sentinel-task.ps1
fi
if command -v cygpath >/dev/null 2>&1; then
  SENTINEL_DETACHED_BIN="$(cygpath -w "$(pwd)/rust/wa-sentinel/target/release/wa-sentinel.exe")"
  SENTINEL_DETACHED_EVIDENCE="$(cygpath -w "$GATE_HOME/sentinel-detached")"
  gate_run node scripts/test-sentinel-detached.cjs "$SENTINEL_DETACHED_BIN" "$SENTINEL_DETACHED_EVIDENCE"
fi
INSTANCE_VERDICT="$(mktemp)"
rm -f "$INSTANCE_VERDICT" # The child must produce NEW evidence, never a previous run's verdict.
INSTANCE_STATUS=0
WA_INSTANCE_VERDICT="$INSTANCE_VERDICT" bash scripts/test-node-instances.sh || INSTANCE_STATUS=$?
INSTANCE_SKIPPED=$(node scripts/lib/suite-verdict.cjs "$INSTANCE_VERDICT" test-node-instances "$INSTANCE_STATUS" 62)
SKIPPED=$((SKIPPED + INSTANCE_SKIPPED))
rm -f "$INSTANCE_VERDICT"
gate_phase_begin self-update
BIN=rust/target/release/wa
[ ! -f "$BIN.exe" ] || BIN="$BIN.exe"
# BEGIN native-target recovery required proofs
# --release like every other wa-host test here: this was the gate's only debug-profile build of the main
# workspace, so a cold gate compiled the whole dependency tree (wasmtime, cranelift, ...) a second time
# for one test module. resources::tests has no debug_assertions dependency (04/11).
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities resources::tests
run_proof_fixture nativeTarget 29 node scripts/test-native-target-resource.cjs "$BIN"
run_proof_fixture resourceClaims 46 node scripts/test-resource-claims.cjs "$BIN"
run_proof_fixture nativeAlias 12 node scripts/test-native-target-alias.cjs "$BIN"
run_proof_fixture nativeRecovery 66 node scripts/test-wave-native-recovery.mjs "$BIN" "$ACTUAL_RELEASE_BUILD_LOG" '--build-command=cargo build --release --offline --manifest-path rust/Cargo.toml'
# END native-target recovery required proofs
# Combined-tree wave fixtures are required when shipped; absence is explicit intermediate coverage.
for wave_spec in 'lifecycle mjs waveLifecycle 40 no' 'retire mjs waveRetire 20 no' 'executor cjs waveExecutor 11 yes' 'proof mjs waveProof 18 no' 'restart mjs waveRestart 9 no' 'public mjs wavePublic 20 yes'; do
  set -- $wave_spec
  wave_fixture="scripts/test-wave-$1.$2"
  if [ ! -f "$wave_fixture" ]; then
    echo "SKIP: wave $1 fixture absent from this intermediate source tree"
    SKIPPED=$((SKIPPED + 1))
  elif [ "$5" = yes ]; then
    run_proof_fixture "$3" "$4" node "$wave_fixture" "$BIN"
  else
    run_proof_fixture "$3" "$4" node "$wave_fixture"
  fi
done
# A turn cannot deploy the process serving that same turn. The marker crosses
# the Rust host's shell boundary; both entry points must refuse before waiting
# for idle or touching an installed binary.
GUARD_HOME="$(mktemp -d)"
mkdir -p "$GUARD_HOME/install"
if WASM_AGENT_IN_TURN=1 WA_INSTALL_DIR="$GUARD_HOME/install" bash scripts/deploy.sh --reason guard >"$GUARD_HOME/deploy.log" 2>&1; then
  echo "FAIL: deploy.sh accepted a running-turn invocation" >&2; exit 1
fi
grep -q 'cannot deploy from a turn running on the node' "$GUARD_HOME/deploy.log"
if WASM_AGENT_IN_TURN=1 bash scripts/upgrade.sh "$BIN" >"$GUARD_HOME/upgrade.log" 2>&1; then
  echo "FAIL: upgrade.sh accepted a running-turn invocation" >&2; exit 1
fi
grep -q 'refused inside a turn running on the node' "$GUARD_HOME/upgrade.log"
# `deploy.sh` now records a machine-readable result beside the install, so the temp home is not empty of
# files after the guard fires; remove the whole tree rather than a fixed list, or the smoke gate aborts
# here and never reaches the tests that matter.
rm -rf "$GUARD_HOME"
echo "self-update turn guard ok"
# The other half of the install gate: it must refuse to replace an install that is ahead of this tree. Its
# own file, because it asserts five cases (ahead, ancestor, no record, no commit=, an unresolvable commit)
# and both directions of the check - a gate that refuses everything is as wrong as one that refuses nothing.
# It stops at or before the build, so it costs about a second.
set +e
gate_run bash scripts/test-deploy-downgrade.sh
GATE_STATUS=$?
set -e
if [ "$GATE_STATUS" = "3" ]; then
  # Exit 3 is "this tree cannot reach the check": a clean tree that is not behind origin/main is required,
  # and the gate asks about the tree first. Counted, not hidden - a skipped check is not a passing check.
  SKIPPED=$((SKIPPED + 1))
elif [ "$GATE_STATUS" != "0" ]; then
  echo "FAIL: the deploy downgrade gate did not pass (exit $GATE_STATUS)" >&2
  exit 1
fi
# And the deploy's two other refusals, from the cloud node's own incident: it must refuse to install
# somewhere the service does not run - the unit ran a ten-day-old install while two other directories
# existed and the process exited 0 into 61,117 restarts - and refuse a port a stray process already
# holds. The fixture runs the real `scripts/deploy.sh` against a fake install, a fake unit and a listener
# of its own, all inside one temp directory: no build is reached (the scratch tree has no `rust/`) and no
# network, no model and no node binary are used. What makes it a check rather than a story is the
# falsification - the same cases are re-run against `scripts/deploy.sh` and `scripts/verify-install.sh`
# pinned by *blob sha* as they were before the check, and there they must proceed, so the file cannot pass
# by the check never firing. That pin is why it can be in the gate at all: its first version compared
# against `origin/main`, so the day the check landed on main the comparison went red on a clean tree and
# would have stayed red. The port is found free at run time rather than fixed, so it cannot collide with
# the two port suites above; the two pinned blobs have to be in this repository's object store, and a
# shallow checkout fails here by name instead of reading as a pass.
set +e
# WHICH PID IS THE NODE (02/12): under a unit it is the unit MainPID and no serve.pid is read; an upgrade under
# a unit writes none and removes the copy it finds; without a unit a mismatch is said by name. Hermetic: a
# scratch install, a stub ss/curl and a stub node binary, and the machine answer stated through the seams
# scripts/lib/service-target.sh already has (WA_SERVICE_PID / WA_SERVICE_UNIT_FILE).
gate_run bash scripts/test-node-pid-has-one-owner.sh
gate_run bash scripts/test-node-pid-parity.sh   # the three implementations of one answer, compared
gate_run bash scripts/test-deploy-service-target.sh
SERVICE_TARGET_STATUS=$?
set -e
if [ "$SERVICE_TARGET_STATUS" = "3" ]; then
  # Exit 3 is "this tree cannot reach the check": the fixture needs `node` for the listener that stands in
  # for a stray. Counted, not hidden - a skipped check is not a passing check.
  SKIPPED=$((SKIPPED + 1))
elif [ "$SERVICE_TARGET_STATUS" != "0" ]; then
  echo "FAIL: the deploy service-target fixture did not pass (exit $SERVICE_TARGET_STATUS)" >&2
  exit 1
fi
# ---- the ancestry, the record, the pins, and the two overrides --------------------------------------------
# Round 4 of the deploy-ancestry review: seven files were written WITH a fix and named by no harness, so every
# gate in this repository was green without running one of them (scripts/test-orphan-tests.mjs reported them as
# orphans, which is the ledger doing its job). Each is hermetic - no network, no cargo, no node binary unless
# WA_BIN hands it the one this run already built - and each exists for the same reason: an install must never
# decide about bytes it cannot name, and must refuse rather than guess.
# The run lease must be released BEFORE the failure is announced. The control reverts the order in a
# SCRATCH copy of the Lua tree (it never writes this checkout) and requires the row to fail, then
# restores nothing because nothing was touched. Exit 77 = no python3 to build that copy.
lease_order=0
WA_BIN="$BIN" bash scripts/test-run-lease-order.sh || lease_order=$?
if [ "$lease_order" = "77" ]; then
  echo "SKIP: the run-lease ordering proof (no python3)"
  SKIPPED=$((SKIPPED + 1))
else
  [ "$lease_order" = "0" ] || exit "$lease_order"
fi
# `wa update requests` and its sweep, driven through the VERB the operator types, on a scratch home
# (update-requests-settle, item 3 end to end; orphan-tests, 27/11).
WA_BIN="$BIN" gate_run bash scripts/test-piped-start.sh                              # the path every worker takes: first line through a pipe
WA_BIN="$BIN" gate_run bash scripts/test-update-requests-cli.sh
WA_BIN="$BIN" gate_run bash scripts/test-install-record.sh            # installed.txt is the binary's own answer
# fail() IN TWO HALVES (25/11, Fable's A, B, C): main own body before the swap, and the same four writes with a
# verdict of its own after it. This branch had replaced it with printf + exit, which lost the status file, the
# deploy.log line, the result.json and the exit status every reader keys on.
gate_run bash scripts/test-deploy-fail-verdict.sh                      # a refusal writes four things, and exit 1
# ALIVE-FIRST (25/11, Fable's G): the deploy says it is running before the preflight, the fetches and the download,
# and nobody else may take that record over or erase it. scripts/test-deploy-alive-first.sh reads the order off
# deploy.sh and puts the record's ownership rules through the real functions.
gate_run bash scripts/test-deploy-alive-first.sh                       # the record is written first, and it is ours
gate_run bash scripts/test-deploy-guards-before-alive.sh                 # a refused deploy leaves NO running record and pauses nobody (Fable 25/11)
gate_run bash scripts/test-install-window.sh                             # the web installer picks the exact build it was asked for (orphan check, 25/11)
# The version window (Fable 25/11, the orphan rule): a fixture feed, so no node, no network, no clock.
# It lives on the gate rather than in the declared list for the same reason its sibling above does.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-version-window.lua" "$BIN" --db "$DB.version-window" | grep "version window ok"
# A FINISHED INSTALL SETTLES THE REQUEST IT SERVED (update-requests-settle): the STATE, finished_at and the
# installed commit land in the record FILE, which is what a caller reads - and a second read rewrites nothing.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-update-settles.lua" "$BIN" --db "$DB.update-settles" | grep "update settles ok"
# A CANARY THAT CANNOT SEE AN ACCOUNT IS NOT A BROKEN FEATURE (25/11 stop): not_proven is a third state beside
# pass/fail/off, account canaries answer it only when the node has no account of that kind, and a canary proven
# on no node asked is red.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-canary-not-proven.lua" "$BIN" --db "$DB.canary-not-proven" | grep "canary not proven ok"

# THE CUT CANARIES STEP IS ADVISORY UNTIL THE REHEARSAL IS GREEN (Fable 26/11, r6): the step runs, names every finding
# - a FAIL, an unreachable node, a cutting canary proven nowhere, the rollback line - under the heading
# LIVE CHECKS (advisory until rehearsed), and the cut continues to the tag. The row drives land.impl.canaries with
# fixture canaries; the wrapper owns the scratch root the test-home guard needs and runs the tree under test.
gate_run bash scripts/test-release-canaries-advisory.sh
# THE TAG RULE (Fable 26/11): a full version takes Latest, a suffix never does; and WHEN a release may wear
# the badge is decided at the END, by scripts/lib/release-latest.sh. Both rows extract the SHIPPED expression
# and run it on the tags a cut meets - no copy of the rule, and no node, so seconds each (orphan-tests, 27/11).
gate_run bash scripts/test-release-full-tag.sh
gate_run bash scripts/test-release-latest-gate.sh
# THE CUT BUILDS ITS OWN RELEASE (25/11, nextcloud-b): a tree-less node runs the binary EMBEDDED Lua, so a
# release renamed from a cover gives it the cover Lua while --build-info names the release commit. A commit
# whose compiled inputs a published release already covers must still be BUILT by the cut.
gate_run bash scripts/test-cut-builds-own.sh                                # the cut builds node-<sha12> even when a signed cover already covers the commit
# A COVER IS THE SAME PROGRAM ONLY IF ITS EMBEDDED LUA IS EQUAL TOO (week 1, 25/11): the publisher names
# the Lua tree its bytes embed (lua_inputs=), and scripts/upgrade.sh - the one path that installs new
# bytes - refuses a cover on a tree-less node unless that tree equals the target commit's, by name.
gate_run bash scripts/test-cover-lua.sh                                    # a cover carries another commit Lua: the tree-less door refuses it, by name
gate_run bash scripts/test-release-lua-only.sh                             # a release is planned Lua-only (signed Lua-tree record, no node release) only over a published host program; it publishes nothing itself
gate_run bash scripts/test-deploy-hold-never-fails-our-load.sh             # a hold under our own load waits or proceeds, never fails at the bound (72bd8ec22)
gate_run bash scripts/test-deploy-sweep-after-record.sh                  # a refused second deploy never sweeps a live install's staged file (Fable 25/11)
gate_run bash scripts/test-installer-doors.sh                              # a scratch run reads its OWN unit and its OWN port, never the operator's (Fable 25/11)
gate_run bash scripts/test-broken-pipe.sh                                  # a reader that walks away (head, a pager) is a quiet 141, never a panic (Fable 25/11)

gate_run bash scripts/test-install-guards.sh                          # every installer refuses an unprovable identity
# NOTHING A ROW RUNS MAY REACH THE OPERATOR'S INSTALL (25/11, Fable's G condition). A harness of 24/11 replaced
# HOME, ran the real deploy, reported "ok (16 checks, 0 failed)" - and left a wa-sentinel with HOME=/home/victor and
# no WASM_AGENT_PORT behind, having rewritten the LIVE unit file, restarted the LIVE sentinel and run it on the LIVE
# ledger. This row measures the six dimensions on a real child of scripts/lib/scratch-installer.sh, proves its
# checker catches that harness and clears the wrapper's own leftover, and fails any row that strips the turn guard
# or detaches an installer it cannot isolate. It runs nothing that installs.
gate_run bash scripts/test-installer-data-isolation.sh
gate_run bash scripts/test-deploy-ancestry.sh                         # a deploy never silently goes backwards
WA_BIN="$BIN" gate_run bash scripts/test-node-pins.sh                 # a rollback is a record, and it gates the next move
# One name for the build, composed in Rust: the pin ledger is fleet-wide, so a record for ANOTHER node
# must not mark this one "(pinned)", and a cleared record releases it whatever the line order.
# 77 is the repository's skip code: a run with no binary present must be a COUNTED skip, not a pass.
pin_label=0
WA_BIN="$BIN" gate_run bash scripts/test-pin-label.sh || pin_label=$?
if [ "$pin_label" = "77" ]; then
  echo "SKIP: the pin composer proof (no wa binary built)"
  SKIPPED=$((SKIPPED + 1))
else
  [ "$pin_label" = "0" ] || exit "$pin_label"
fi
if [ "$(uname -s)" = Linux ] && command -v python3 >/dev/null; then
  gate_run python3 scripts/test-fleet-bootstrap.py "$BIN"
else
  echo "SKIP: offline fleet bootstrap requires Linux and python3"
  SKIPPED=$((SKIPPED + 1))
fi
# First enrollment needs a Linux pseudo-terminal (util-linux script) and disposable homes.
if [ "$(uname -s)" = Linux ] && command -v script >/dev/null && command -v python3 >/dev/null; then
  gate_run python3 scripts/test-fleet-first-enroll.py "$BIN"
else
  echo "SKIP: fleet first enrollment requires Linux, script and python3"
  SKIPPED=$((SKIPPED + 1))
fi
# Fleet SSH recovery (docs/VAULT.md): post-quantum KEX pinned, ML-DSA hybrid auth, guests refused, no private key in any
# output - against throwaway loopback sshd instances. 77 = skipped (no sshd, no wa binary, or a local ssh without mlkem).
fleet_ssh=0
WA_VAULT_BIN="$BIN" gate_run bash scripts/test-fleet-ssh.sh || fleet_ssh=$?
if [ "$fleet_ssh" = "77" ]; then
  echo "SKIP: fleet SSH recovery (no sshd, no wa binary, or no post-quantum ssh here)"
  SKIPPED=$((SKIPPED + 1))
else
  [ "$fleet_ssh" = "0" ] || exit "$fleet_ssh"
fi
# Key slots (docs/VAULT.md "Key slots"): a reboot wipes the kernel keyring, and must not lock the vault for good
# (measured on avell 14/12: a keyring-only root-key.wrap answered sealed_blob_refused to everyone after the reboot).
# Scratch vault dirs only; tpm2 runs where systemd-creds round-trips and skips by name where not. 77 = no binary or
# no kernel keyring for this uid.
vault_slots=0
WA_VAULT_BIN="$BIN" gate_run bash scripts/test-vault-slots.sh || vault_slots=$?
if [ "$vault_slots" = "77" ]; then
  echo "SKIP: vault key slots (no wa binary or no kernel keyring)"
  SKIPPED=$((SKIPPED + 1))
else
  [ "$vault_slots" = "0" ] || exit "$vault_slots"
fi
gate_run bash scripts/test-publish-shared-commit.sh                   # a published commit is one the remote can see
gate_run bash scripts/test-bootstrap-gate.sh                          # the release-install path honours its override
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-build-info.sh  # the bytes answer for themselves (--build-info)
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-ancestry-window.sh  # the window reaches the previous release, and its floor is named
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-publish-from-ancestry.sh
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-publish-builds-the-program.sh
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-deploy-behind-tip.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-fast-cargo-lock.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-fast-report-assertions.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-no-stray-root-files.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-peer-update-installs.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-release-completeness-403.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-rows-cost.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-runner-reports.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-supervisor-ships.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-update-binding-first-second.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-update-channel-row.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-update-prefers-the-bundle.sh  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-version-folders-real-upgrade.sh
WA_BIN="$BIN" WA_TEST_SCRATCH_HOME=1 gate_run bash scripts/test-tmp-cleanliness.sh  # the suite's own hygiene: no row roots a temp family at a literal /tmp, and tmp_low is refused by name (~30 s)  # wired from the orphan sweep (27/11): passes in seconds and guards something no other row does  # the publisher BUILDS wa-term for every target (stub toolchains; 2 s)  # a --from publish names the floor it verifies, and never dies on it
# The suite must exercise the Lua in the working tree. cargo rebuilds the binary when a
# Lua file changes (they are include_str!-ed), so this is belt as well as braces - but it
# is the difference between testing the tree and testing a build artefact, and it went
# missing in a merge without anyone noticing.
export WASM_AGENT_LUA_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if command -v cygpath >/dev/null 2>&1; then
  export WASM_AGENT_LUA_ROOT="$(cygpath -w "$WASM_AGENT_LUA_ROOT")"
fi
# The node governance surfaces themselves (docs/GRANT-POLICY.md, docs/TELEMETRY.md): the policy status
# (Moved here 21/11: it ran before BIN and WASM_AGENT_LUA_ROOT were defined - "BIN: unbound variable".)
# and the telemetry capability answer from the libraries the host enforces, over the bounded stores
# both write into. Its own scratch home, so the policy file it writes cannot govern a later check.
# Both modes, because a policy file's presence is what turns the policy layer on and one process loads
# it once: manifest mode (no file: the manifest grant stays the only gate) and policy mode (a file,
# with default-deny for a sensitive capability that has no rule).
GOVERNANCE_HOME="$(mktemp -d)"
WASM_AGENT_HOME="$GOVERNANCE_HOME" WA_GOVERNANCE_CASE=manifest WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-node-governance.lua" "$BIN" --db "$GOVERNANCE_HOME/db.sqlite" | grep 'node governance ok'
rm -rf "$GOVERNANCE_HOME"
GOVERNANCE_HOME="$(mktemp -d)"
WASM_AGENT_HOME="$GOVERNANCE_HOME" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-node-governance.lua" "$BIN" --db "$GOVERNANCE_HOME/db.sqlite" | grep 'node governance ok'
rm -rf "$GOVERNANCE_HOME"
# This is a fixture, not the operator's deployment configuration.
export WASM_AGENT_LLM_CONTEXT=128000
# host.graph_* is served by the `graph` component (docs/KERNEL.md, stream C): every graph test below
# runs against the component built from this tree, pinned in its own directory. Required, not
# guarded - the graph is part of the contract. Building it needs wasi-sdk (C inside: tree-sitter,
# SQLite); scripts/build-components.sh says so when it is missing.
GRAPH_COMPONENTS="$GATE_HOME/components-graph"
WA_COMPONENTS_DIR="$GRAPH_COMPONENTS" bash scripts/build-components.sh graph >&2 </dev/null \
  || { echo "graph component build failed (needs wasi-sdk: WASI_SDK=<dir>)" >&2; exit 1; }
export WA_COMPONENTS_DIR="$GRAPH_COMPONENTS"
command -v cygpath >/dev/null 2>&1 && export WA_COMPONENTS_DIR="$(cygpath -w "$GRAPH_COMPONENTS")"
# ...and the install path a deploy takes for it (scripts/lib/deploy-components.sh): the pin, the
# sha256 and size check, the atomic swap and the rollback. No toolchain, no node: the component itself
# is proved by the graph tests below and by scripts/check-graph-component.lua during a deploy.
gate_run bash scripts/test-deploy-components.sh
# THE FALLBACK BUILD'S RUSTC WRAPPER, AND THE REFUSAL A NODE WITHOUT A TOOLCHAIN OWES (24/11, work). The
# wrapper install trusted a file it had not tested and a directory it had not tested at all, so on work the
# deploy's fallback build died with "could not execute process wa-remap-rustc ... Permission denied (os error
# 13)" after two minutes of toolchain fetch, naming none of it. This row proves the install repairs a copy
# without its execute bit, refuses (by name) a directory this process cannot write or execute from, never
# quietly replaces an explicit WA_REMAP_DIR, falls back from an unusable TMPDIR to the home cache saying why,
# and that a PATH without cargo/rustup refuses the component stage AT ONCE with component_build_impossible
# instead of starting a build. No network, no cargo, no node.
gate_run bash scripts/test-component-build-wrapper.sh
# IS A PUBLISHED COMMIT INSTALLABLE BY DOWNLOAD? (24/11). Publishing is per landing and covered the node
# binary only, while a node also needs the components bundle named by the sha256 of components.lock - so a
# landing that moved the lock published a binary whose bundle was never made (components-df6f97708c72: HTTP
# 404) and every node without a toolchain refused the update, with nothing saying which asset was missing.
# This row asks every URL the node release and that commit's lock name for a HEAD, against a LOCAL stand-in
# of the channel (no network, no gh, no node): complete, the 24/11 shape (bundle absent), a missing
# signature, a missing manifest, a channel that does not answer (unknown, never complete), and that the tag
# asked for is the one the COMMIT's lock names rather than the working tree's.
gate_run bash scripts/test-release-completeness.sh
# AN INSTALLER RUN IN A HARNESS IS ISOLATED OR IT DOES NOT RUN (25/11, mission release-node-updates, the G
# condition). A scratch run that inherited the desktop's XDG_CONFIG_HOME rewrote the LIVE
# wa-sentinel.service that night; this row proves the guard refuses a live-looking environment, that it passes
# a scratch one, and that the installer-running harnesses in this tree call it.
gate_run bash scripts/test-installer-data-isolation.sh
# THE LANDING'S SECOND PUBLISH (24/11). Publishing covered the node binary only, so a landing that moved
# components.lock published a binary whose components bundle was never made (components-df6f97708c72: HTTP
# 404) and no node without a toolchain could update. The row proves the step in scripts/lib/landing-components-
# publish.sh: ON by default since 14/12, OFF only with WA_PUBLISH_COMPONENTS=0 (nothing uploaded, the log says this
# landing is not installable by download and names the flag), unknown when the channel cannot answer (never "missing, so publish"), and with
# WA_PUBLISH_COMPONENTS=1 the bundle verified by the REAL publish-components.sh and uploaded with every pinned
# asset plus components.lock, --latest=false, under components-<sha12 of the lock>, over an existing tag rather
# than recreating it, and refused when the bytes are not the pins. gh is a shim that only records its
# arguments; no network, no cargo, no node.
gate_run bash scripts/test-publish-components-at-landing.sh
# THE COMPONENTS QUESTION, ASKED BEFORE A DEPLOY TOUCHES ANYTHING (24/11, work 20:56Z: "wa update" spent
# 117 s - a binary download, then two minutes of toolchain fetch for a fallback build - and died inside cargo,
# for an answer available in its first second: the bundle its lock names was not published and the node could
# not build one). scripts/lib/deploy-components.sh's wa_components_preflight, and scripts/deploy.sh's own first
# lines, are that question: local bytes first (no network), then the channel, then "can this node build it".
gate_run bash scripts/test-components-preflight.sh
# The shipped set: a component is shipped by being PINNED (`components.lock`), and a deploy installs,
# records and rolls back that whole set (docs/FEATURES.md). Proves the lock (production set, no fixture),
# the set's install/rollback/refusal mechanics on a fixture lock, and - when this checkout has built
# artifacts - the real set end to end. No toolchain, no network, no node.
gate_run bash scripts/test-deploy-components-shipped.sh
# WHAT NONE OF THE ABOVE ASKS: does a fresh build of this tree still produce the pinned bytes? Half 1 of
# test-component-pins.sh compares the lock to the SOURCE, half 2 to a COPY of bytes somebody built, so
# eleven lines sat at artifacts no build of main produced (23/11: ten of them - another machine's rustc,
# and another checkout path for the five components with a `path =` dependency). This row rebuilds them
# through the shipped pipeline and compares sha256 and size to the lock, so a pin nothing here can
# reproduce is red instead of green. It needs wasi-sdk and minutes, which is why it is here and not in
# scripts/fast.sh.
gate_run bash scripts/test-component-lock-rebuild.sh
# The same idea one level up: the node BINARY from a release, so a node that cannot afford a rebuild
# (openclaw: 2 cores, 99% disk) installs the bytes another machine built (docs/COMPONENTS.md "The node
# binary itself"). Two halves, both with fixtures and no network, no cargo, no zig and no gh: the deploy
# side (verify, cache, the refusals, the disk-conditioned fallback, and the order of the calls inside
# scripts/deploy.sh) and the publish side (--check, --from, every way a manifest can be wrong).
gate_run bash scripts/test-deploy-node-binaries.sh
# A COVERING RELEASE ON A NODE THAT MUST CHANGE ITS BINARY (24/11, work 22:17Z). deploy.sh took node-39e862d60bad
# for a scripts-only tree, installed it, swapped, restarted the node - and then refused build_commit_mismatch
# because it expected the bytes to report HEAD instead of the release's own commit, leaving the INTERIM record
# and the scripts unshipped. The row runs the REAL deploy end to end on a scratch node seeded with that interim
# record: exit 0, commit=/lua_tree= the tree, binary_commit= the bytes, scripts shipped, `wa --version` naming
# both, verify-install green. It needs the network (the covering release is a published one) and cannot start a
# sentinel in a scratch HOME on a machine with a systemd user session, so it says SKIP by name when it cannot
# run - never a pass by absence.
gate_run bash scripts/test-deploy-covering-release.sh
# IS THIS COMMIT INSTALLABLE BY DOWNLOAD? The row that was missing (24/11): work's update downloaded and
# verified node-9a0c589adfa0 and then had no components bundle to install - components-df6f97708c72 is
# HTTP 404, because publishing is per landing and covers the node binary only - so a node without a
# toolchain could not install the landing at all, and nothing said so before the fleet step. The row asks
# the node's own question on a scratch HOME with no cargo/rustup/rustc/zig on PATH and empty caches: the
# binary from its release, every pinned component from components-<sha12 of the lock>, installed, and the
# pair proves itself through scripts/check-component-proof.lua. It reads the real release channel and it is
# RED until the assets it needs are published, so the gate does not spend a network round on it unless
# asked: WA_INSTALLABLE_BY_DOWNLOAD=1 bash scripts/test-installable-by-download.sh [<commit>].
if [ "${WA_INSTALLABLE_BY_DOWNLOAD:-0}" = 1 ]; then
  gate_run bash scripts/test-installable-by-download.sh
else
  echo "SKIP: installable-by-download (needs the network and the published release channel; WA_INSTALLABLE_BY_DOWNLOAD=1 runs it, and it is the cut condition before the fleet step)"
  SKIPPED=$((SKIPPED + 1))
fi
# THE VERIFIED BYTES MUST BE INSTALLABLE (21/11, hand fix 3 of the node-7ddbfa98036a rollout). A release asset
# arrives 0644; wa_node_binary_download verified the signature, every sha256 and every size and left the bit off,
# and scripts/upgrade.sh refuses a candidate without it ("no new binary to install") - so release-install.sh, the
# one path for a node with no tree and no toolchain, could never install what it had just verified. It also
# re-downloaded the whole release into the same cache on every run. This test serves a signed fixture release
# from a local directory, downloads it with the real lib, asserts the +x and the unchanged bytes, hands the
# candidate to the REAL upgrade.sh as its own process, and proves a complete cache entry is reused rather than
# fetched again (and that a hand-edited entry is not).
gate_run bash scripts/test-release-install-exec.sh
gate_run bash scripts/test-release-install-target-installer.sh
gate_run bash scripts/test-node-binaries.sh
# THE TRANSFER ITSELF (24/11, the `wa update` that refused on `work`): a release-asset download with NO
# total-time cap, a STALL window instead, resume on a partial file, and a refusal that names curl's exit, the
# HTTP status, the bytes and the attempts - plus the progress line a follower reads. Every row is against a
# local stub HTTP server on 127.0.0.1 (tests/fixtures/http-stub/server.py): no network, no fleet. The 55 MB row
# is a real >120 s transfer, which is why this is here and not in scripts/fast.sh.
gate_run bash scripts/test-node-download.sh
# The glibc floor at both ends: the bytes an artifact needs against the libc the installing host has
# (18/11, mail: a published binary needed GLIBC_2.39 on a glibc 2.35 node and was down two days). Hermetic -
# fixture ELFs, a stand-in host version, and the three installers' own refusals.
gate_run bash scripts/test-glibc-floor.sh
# Ring 1 of docs/TORUS.md: the binary decision (content-addressed first), the phases a deploy record
# carries, and the structure that keeps the reuse path free of a download. Shell, so it runs here and
# not in the fast path's Lua rows; it is hermetic and takes about 2 seconds.
gate_run bash scripts/test-update-ring.sh
gate_phase_begin cli
DB="$(mktemp -u /tmp/wa-smoke-XXXXXX.db)"
# `wa status` reports *the current thread*, so it gets its own database: with the
# shared one, every earlier session in this run sits in the same second and the
# "latest session" assertion would be a coin flip.
SDB="$(mktemp -u /tmp/wa-status-XXXXXX.db)"
# Session recovery works on its own threads: which session is "the current
# thread" decides what `wa status` and `wa resume` report, so sharing the smoke
# database would make the assertions below depend on what ran before them.
RDB="$(mktemp -u /tmp/wa-resume-XXXXXX.db)"
QDB="$(mktemp -u /tmp/wa-resume-q-XXXXXX.db)"
PLUGINS="$(mktemp -d)"
# Suites mktemp straight into the system temp, and nothing removed them: 3369 wa-* directories, 16 GB on
# the Windows node (04/11). Re-pointing TMPDIR/TEMP into the gate home was tried and reverted: the extra
# 29 characters pushed a sentinel delivery path past Windows MAX_PATH (os error 3). So each gate removes
# wa-* scratch older than two days instead - never a gate home (the sweep above owns those), never fresh.
gate_scratch_sweep() { find "$GATE_ROOT" -maxdepth 1 -name 'wa-*' ! -name 'wa-gate-home-*' -mtime +2 -exec rm -rf {} + 2>/dev/null || true; }
gate_fixture_cleanup() { gate_scratch_sweep; rm -f "$DB" "$DB"-wal "$DB"-shm "$SDB" "$SDB"-wal "$SDB"-shm "$RDB" "$RDB"-wal "$RDB"-shm "$QDB" "$QDB"-wal "$QDB"-shm "$DB.title" "$DB.title"-wal "$DB.title"-shm "$DB.exec" "$DB.exec"-wal "$DB.exec"-shm; rm -rf "$PLUGINS" "$DB.home"; }

# Fresh retained output + process status + terminal count evidence for every new
# integrated proof. A child that silently exits 0 or drops checks cannot pass.


"$BIN" --db "$DB" init >/dev/null

# A dev-mode node must not write the operator's ledger. The dangerous combination is on-disk Lua,
# the operator's home, and the default database; an explicit --db or any WASM_AGENT_HOME is a
# candidate node. Asserted by the message, not by the exit code, so this cannot pass vacuously -
# and both directions, because a guard that refuses everything is as wrong as one that refuses
# nothing. The refusal runs before memory.setup(), so the first invocation touches no database.
# Simulate an unscoped home, never the real operator home. Otherwise the gate's
# outer WASM_AGENT_HOME makes this negative case vacuous (and a broken guard could
# write to the operator's real ledger). Test --db independently of the home override.
GUARD_ENV=(env -u WASM_AGENT_HOME "HOME=$WASM_AGENT_HOME" "USERPROFILE=$WASM_AGENT_HOME"
  "LOCALAPPDATA=$WASM_AGENT_HOME/LocalAppData" "APPDATA=$WASM_AGENT_HOME/AppData")
guard_out="$("${GUARD_ENV[@]}" "$BIN" status 2>&1 || true)"
case "$guard_out" in
  *"refusing on-disk Lua"*) ;;
  *) echo "FAIL: on-disk Lua against the operator's database must be refused, got:" >&2
     printf '%s\n' "$guard_out" | tail -3 >&2; exit 1 ;;
esac
if "${GUARD_ENV[@]}" "$BIN" --db "$DB" status 2>&1 | grep -q "refusing on-disk Lua"; then
  echo "FAIL: a scratch ledger is a candidate node and must not be refused" >&2; exit 1
fi
mkdir -p "$DB.home"
if WASM_AGENT_HOME="$DB.home" WASM_AGENT_LUA_ROOT="$WASM_AGENT_LUA_ROOT" "$BIN" status >/dev/null 2>&1; then :; else
  echo "FAIL: a candidate home must not be refused" >&2; exit 1
fi
echo "dev home guard ok"
ID="$("$BIN" --db "$DB" remember "smoke fact about the rust lua core")"
"$BIN" --db "$DB" recall smoke | grep -q "smoke fact"
"$BIN" --db "$DB" memories | grep -q "$ID"
"$BIN" --db "$DB" forget "$ID" | grep -q '"forgotten":true'
"$BIN" --db "$DB" memories | grep -q "(empty)"
"$BIN" --db "$DB" stats | grep -q '"memories":0'

# The CLI's own surface. Resolving a merge once dropped an `else` and made
# `wa help` fall through to "unknown command" - valid Lua, so every Lua-level
# test passed while the command was broken.
HELP="$("$BIN" --db "$DB" help)"
case "$HELP" in
  *"unknown command"*) echo "FAIL: wa help falls through to the unknown-command branch" >&2; exit 1 ;;
esac
for entry in chat paths status skills sessions resume; do
  echo "$HELP" | grep -q "$entry" || { echo "FAIL: wa help must list '$entry'" >&2; exit 1; }
done
echo "cli ok"
# The REPL's `/` commands are the window's, and `/new` is the one that was missing: the window could
# start a thread and the CLI could not, and nothing in the repo said so. This drives it the way a
# reader does - typed into the real REPL - because a help line is not evidence that a command is
# handled, and asserts the two halves of the promise: the REPL moved to another session, and the
# session it left is still in the ledger (the ledger is append-only, so "unchanged" is a claim this
# can check). Which commands the two surfaces share is `scripts/test-command-parity.cjs`'s half.
"$BIN" --db "$DB" chat --help | grep -qE '^ */new ' \
  || { echo "FAIL: /help must offer /new" >&2; exit 1; }
CLI_CMD_DB="$DB.cli-commands"
CLI_CMD_STATUS=0
CLI_CMD_OUT="$(printf '/new\n/session\n/exit\n' | "$BIN" --db "$CLI_CMD_DB" chat 2>&1 | tr -d '\r')" || CLI_CMD_STATUS=$?
if [ "$CLI_CMD_STATUS" != 0 ]; then
  echo "FAIL: wa chat exited $CLI_CMD_STATUS" >&2; printf '%s\n' "$CLI_CMD_OUT" >&2; exit 1
fi
printf '%s\n' "$CLI_CMD_OUT" | grep -q 'new session' \
  || { echo "FAIL: /new must say which session the REPL moved to" >&2; exit 1; }
UUID='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
# The banner's session id is the first id printed; `/session` answers on the line holding the prompt
# the command was typed at, and the first id on such a line is the session the REPL is in now (the
# `/new` notice names the same one). Both searches are for the full id, so a shortened one cannot pass.
UUID='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
BEFORE="$(printf '%s\n' "$CLI_CMD_OUT" | grep -oE "$UUID" | head -1)"
AFTER="$(printf '%s\n' "$CLI_CMD_OUT" | grep -E '^(wa>|❯) ' | grep -oE "$UUID" | head -1)"
if [ -z "$BEFORE" ] || [ -z "$AFTER" ] || [ "$BEFORE" = "$AFTER" ]; then
  echo "FAIL: /new must move /session to a different session (before='$BEFORE' after='$AFTER')" >&2
  printf '%s\n' "$CLI_CMD_OUT" >&2
  exit 1
fi
printf '%s\n' "$CLI_CMD_OUT" | grep -q "$BEFORE" \
  || { echo "FAIL: /new must name the session it left" >&2; exit 1; }
"$BIN" --db "$CLI_CMD_DB" sessions | grep -q "$BEFORE" \
  || { echo "FAIL: /new must leave the session it left in the ledger" >&2; exit 1; }
rm -f "$CLI_CMD_DB"*
echo "cli /new ok"
# Actions that need the user's machine must fail immediately when nothing is
# polling the client bridge, instead of blocking for the call timeout: an agent
# spent rounds on a tool that looked half-working. There is never a client
# attached in this suite, so the failure is deterministic here.
#
# The failure must also say *which* failure it is. It used to say "start the
# desktop client with `wa ui`" for every case, including the one that actually
# happens - a wedged bridge with a perfectly healthy window - which sent the
# reader to fix the wrong thing.
cat > "$DB.client.lua" <<'LUA'
local json = dofile('lua/vendor/json.lua')
local started = host.now()
local raw = host.client('screenshot', '{}')
local elapsed = host.now() - started
local result = json.decode(raw)
assert(result.error == 'client_not_connected', 'expected client_not_connected, got ' .. tostring(result.error))
assert(result.next and #result.next > 10, 'the failure must say what to do')
assert(result.observed and #result.observed > 10, 'the failure must say what was seen, not just what to do')
-- The state fields are read flat, exactly as `status` returns them: an agent
-- follows `bridge.health`, so an error that nests it one level deeper is a trap.
assert(result.bridge and result.bridge.health, 'the bridge state must travel with the failure')
assert(result.connected == false, 'the failure must say whether a client is connected')
assert(not tostring(result.next):lower():find('restart'),
  'a wedged bridge must never be answered with "restart the window": two windows split one bridge')
assert(elapsed < 2, 'must fail fast, took ' .. string.format('%.2f', elapsed) .. 's')
-- `status` is the cheap question, and it is answerable with nothing attached:
-- that is the whole point of it.
local status = json.decode(host.client('status', '{}'))
assert(status.error == 'client_not_connected' and status.bridge and status.observed,
  'status must answer with the state and the diagnosis')
-- A result whose caller gave up is kept, and asking for one that is not kept is
-- an answer rather than a crash.
local late = json.decode(host.client('result', '{"id":"nothing"}'))
assert(late.error == 'result_not_kept' and late.next, 'asking for an unkept result must explain itself')
local link = json.decode(host.client_status())
assert(link.bridge and link.bridge.health ~= nil and link.results_kept ~= nil,
  'client_status must carry bridge/health/results_kept')
print('client fast-fail ok')
LUA
WA_SCRIPT="$DB.client.lua" "$BIN" --db "$DB" | grep "client fast-fail ok"
rm -f "$DB.client.lua"
# The three states a control failure can be in are three different sentences with
# three different remedies, and getting them the same way round is a unit test
# rather than a guess.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities client_diagnosis >/dev/null
echo "client diagnosis ok"
# And what the agent is *told* about the tool, since that is what decides whether
# it reaches for `status` after a failure or guesses at `cdp` again.
cat > "$DB.clientschema.lua" <<'LUA'
local tools = dofile('lua/core/tools.lua')
local spec
for _, tool in ipairs(tools.all('master')) do
  if tool["function"] and tool["function"].name == 'client' then spec = tool["function"] end
end
assert(spec, 'the client tool must be in the schema')
local props = spec.parameters.properties
local actions = {}
for _, action in ipairs(props.action.enum) do actions[action] = true end
for _, action in ipairs({ 'status', 'browser', 'cdp', 'shell', 'screenshot' }) do
  assert(actions[action], 'the client action enum must offer ' .. action)
end
assert(props.timeout_ms and props.timeout_ms.description:find('waits', 1, true)
  and props.timeout_ms.description:find('result', 1, true),
  'the schema must say what a timeout means and how to collect the outcome')
assert(props.target and props.target.description:find('read', 1, true),
  'the browser targets must be named in the schema')
assert(spec.description:find('status', 1, true), 'the description must point at status when a call fails')
assert(not spec.description:find('default 9222', 1, true),
  'a port must not be advertised as the way in: it is discovered and reported')
print('client schema ok')
LUA
WA_SCRIPT="$DB.clientschema.lua" "$BIN" --db "$DB" | grep "client schema ok"
rm -f "$DB.clientschema.lua"
# The shell deadline is invisible to a model that only meets it by being killed. The
# description carries the number and the route for longer work, read from the host
# that enforces the number, so a long command is planned instead of lost.
cat > "$DB.bashschema.lua" <<'LUA'
local tools = dofile('lua/core/tools.lua')
local spec
for _, tool in ipairs(tools.all('master')) do
  if tool["function"] and tool["function"].name == 'bash' then spec = tool["function"] end
end
assert(spec, 'the bash tool must be in the schema')
local deadline = math.floor(host.exec_timeout())
assert(spec.description:find(deadline .. 's', 1, true),
  'the description must state the enforced foreground deadline in seconds, got: ' .. spec.description)
-- The escape hatch for work that outlives the deadline is the handle (bash contract step 5/6, peer-is-local P2: the
-- operation tool is retired): bash({command, wait_s:0}), then wait(op)/read(op)/cancel(op).
assert(spec.description:find('wait_s:0', 1, true) and spec.description:find('timeout_seconds', 1, true),
  'the description must name the handle (wait_s:0) for work that outlives the deadline')
local timeout = spec.parameters.properties.timeout_seconds
assert(timeout and timeout.minimum == 1 and timeout.maximum == 86400,
  'the schema must offer a per-call timeout_seconds in the 1-86400 range')
local refused = tools.dispatch(nil, 'bash', { command = 'echo hi', timeout_seconds = 0 }, 'master')
assert(refused and refused.error == 'invalid_timeout_seconds',
  'an out-of-range per-call timeout must be refused before it reaches the shell')
print('bash schema ok')
LUA
WA_SCRIPT="$DB.bashschema.lua" "$BIN" --db "$DB" | grep "bash schema ok"
rm -f "$DB.bashschema.lua"
# `/update` decides whether there is anything to install and writes one request for the sentinel -
# it never installs anything itself (the node is the process being replaced). The decision is a pure
# function of the facts, so every case is checkable without a tree, a build or a sentinel; the one
# case that is *not* pure - the path a recorded worktree is handed to the shell in - is checked with
# a real file, because that is where a Windows backslash actually breaks.
cat > "$DB.update.lua" <<'LUA'
local update = dofile('lua/core/update.lua')
local json = dofile('lua/vendor/json.lua')
local function ok(condition, message) if not condition then error(message, 2) end end

-- Nothing to update from at all.
local v = update.verdict({ install = '/install' })
ok(v.ok == false and v.error == 'no_runtime_tree', 'no tree must be a refusal, got ' .. tostring(v.error))
ok(v.message and #v.message > 20, 'every answer must carry a sentence')
ok(v.next and #v.next > 20, 'a refusal must say where to go')

-- A tree with nothing built in it: a deploy *builds*, so this is no longer a reason to refuse.
v = update.verdict({ install = '/i', tree = '/tree', candidate = '/tree/rust/target/release/wa.exe',
  sentinel_present = true, sentinel_running = true })
ok(v.queued == true, 'an unbuilt tree must still queue - the gate builds it, got ' .. tostring(v.status))

-- Built, but the only process that could deploy it is not there.
v = update.verdict({ install = '/i', tree = '/t', candidate = '/c', candidate_bytes = 10, sentinel_present = false })
ok(v.error == 'no_sentinel', 'a missing sentinel must be a refusal, got ' .. tostring(v.error))

-- The same commit still queues. The commit does not describe the install - measured on this
-- machine: `installed.txt` read commit=unknown while the shipped deploy.sh was ten lines behind the
-- tree - so "you already run that" would be a claim about scripts and a sentinel it never looked at.
v = update.verdict({ install = '/i', tree = '/t', candidate = '/c', candidate_bytes = 10,
  sentinel_present = true, sentinel_running = true, tree_commit = 'abc1234', installed_commit = 'abc1234', dirty = 0 })
ok(v.queued == true and v.status == 'queue', 'the same commit must still deploy, got ' .. tostring(v.status))
ok(v.message:find('sentinel and scripts', 1, true),
  'the answer must say what a deploy installs: ' .. tostring(v.message))

-- A different commit queues, and says queued rather than done.
v = update.verdict({ install = '/i', tree = '/t', candidate = '/c', candidate_bytes = 10,
  sentinel_present = true, sentinel_running = true, tree_commit = 'def5678', installed_commit = 'abc1234', dirty = 0 })
ok(v.queued == true and v.commit == 'def5678', 'a newer tree must queue')
ok(v.message:find('queued', 1, true) and v.message:find('not done yet', 1, true),
  'queued must not read as done: ' .. tostring(v.message))

-- Uncommitted work is refused here rather than queued: the gate refuses a dirty tree, so a request
-- would be written only to fail.
v = update.verdict({ install = '/i', tree = '/t', candidate = '/c', candidate_bytes = 10,
  sentinel_present = true, tree_commit = 'abc1234', installed_commit = 'abc1234', dirty = 3 })
ok(v.ok == false and v.error == 'tree_dirty', 'a dirty tree must be refused, got ' .. tostring(v.error))
ok(v.next:find('commit or stash', 1, true), 'the refusal must say what to do: ' .. tostring(v.next))

-- Nothing a watcher would perform, so nothing may be queued. This is the live shape the check
-- answers: a deploy request that sat in the sentinel's box for over an hour while the install stayed
-- on the old commit, reported as queued by a path that never asked whether a watcher was running.
-- The sentinel state is a directory of this test's own, so the machine's real pid file and request box
-- are neither read nor written here.
local sentinel = '/i/' .. update.sentinel_name()
v = update.verdict({ install = '/i', tree = '/t', sentinel = sentinel, sentinel_present = true, sentinel_running = false })
ok(v.ok == false and v.error == 'no_watcher', 'no watcher must be a refusal, got ' .. tostring(v.error))
ok(not v.queued, 'and it must not read as queued')
ok(v.next and v.next:find(sentinel .. ' start', 1, true), 'the refusal must name how to start one: ' .. tostring(v.next))
local windows = update.binary_name() == 'wa.exe'
ok((v.next:find('schtasks /Run /TN wasm-agent-sentinel', 1, true) ~= nil) == windows,
  'only Windows may suggest its registered task: ' .. tostring(v.next))
local stopped = update.verdict({ install = '/i', tree = '/t', sentinel_present = true, sentinel_running = false,
  sentinel_stopped = true, stop_file = '/state/stop' })
ok(stopped.error == 'sentinel_stopped', 'a stop file must be reported as the stop it is, got ' .. tostring(stopped.error))
local duplicate = update.verdict({ install = '/i', tree = '/t', sentinel_present = true, sentinel_running = true,
  pending_deploys = { 'requests/1-9.json' }, sentinel_dir = '/state' })
ok(duplicate.error == 'already_pending', 'a deploy already in the box must not be duplicated, got ' .. tostring(duplicate.error))

-- The path a recorded worktree comes back as is a Windows path with backslashes, which the shell
-- this node runs commands in cannot use: a backslash inside a single-quoted word reaches a native
-- git as an escape. It must be normalised before it is quoted.
local home = host.paths().temp .. '/wa-update-test'
host.write_file(home .. '/runtime-worktree.txt', 'C:\\work\\foundation\r\n')
local tree, source = update.runtime_tree(home)
ok(tree == 'C:/work/foundation', 'the recorded tree must be normalised, got ' .. tostring(tree))
ok(source == 'runtime-worktree.txt', 'the source of the tree must be named, got ' .. tostring(source))

-- The command that will be run, without running it. A reason with a quote in it must not be able to
-- end the quoting early: the sentinel would then read a different verb than the one intended.
local command = update.request_command(
  { sentinel = 'C:/install/wa-sentinel.exe', candidate = 'C:/tree/rust/target/release/wa.exe' },
  "/update: it's mine", { session_id = 'thread-123', prompt = 'verify and continue' })
ok(command:find("'C:/install/wa%-sentinel%.exe' request deploy"), 'the verb must be deploy, spelled out: ' .. command)
ok(not command:find('%-%-binary', 1), 'a deploy names no candidate binary: ' .. command)
ok(not command:find("it's", 1, true) and command:find("it'\\''s", 1, true),
  'a quote in the reason must be escaped, not left to end the word: ' .. command)
ok(command:find("--session 'thread-123' --prompt 'verify and continue'", 1, true),
  'the update must durably continue the session after replacement: ' .. command)

-- The whole path, through `run`, over a real tree and a real (empty) sentinel state: with no watcher
-- running, the refusal happens before anything is written. The fixture is a real file that is not a
-- program, reached through the same seam a node uses (WA_INSTALL_DIR), so nothing here touches the
-- machine's own install or its sentinel; the tree is a directory of this test's own, because the
-- candidate binary is derived from it (a fixture that put it anywhere else tested the wrong thing, and
-- did, once). A sentinel that refuses - and one that cannot be run - is covered by
-- scripts/test-update-watcher.lua, which scripts the sentinel's own answer.
local tree = host.paths().temp .. '/wa-update-tree'
local broken = host.paths().temp .. '/wa-update-broken'
local state = host.paths().temp .. '/wa-update-state'
host.exec("rm -rf '" .. state .. "' && mkdir -p '" .. tree .. "/rust/target/release' '" .. broken .. "' '" .. state .. "'", "")
host.write_file(tree .. '/rust/target/release/' .. update.binary_name(), 'placeholder\n')
host.write_file(broken .. '/runtime-worktree.txt', (tree:gsub('/', '\\')) .. "\r\n")
host.write_file(broken .. '/installed.txt', 'commit=0000000\nsource_commit_hint=0000000\n')
host.write_file(broken .. '/' .. update.sentinel_name(), 'not a program\n')
local report = update.run({ install = broken, reason = 'the update test', skip_source_sync = true, skip_backup = true,
  sentinel_dir = state })
ok(report.ok == false, 'a request no watcher can perform must not report success: ' .. tostring(report.message))
ok(report.error == 'no_watcher', 'the refusal must name the missing watcher, got ' .. tostring(report.error))
ok(not report.queued, 'a refused request must not claim to be queued')
ok(report.message:find('was not queued', 1, true), 'the answer must say the request was not queued')
ok(report.next and report.next:find(broken .. '/' .. update.sentinel_name() .. ' start', 1, true),
  'the refusal must carry the command that starts a watcher: ' .. tostring(report.next))
ok(report.observed and #report.observed > 10, 'the refusal must carry what was seen')

-- The path the new refusal must not have swallowed: a sentinel that exists and does not work is still
-- a refusal - never a crash, and never a claim of success. Reaching it needs a watcher the OS reports
-- alive, and a pid that was only *written* would prove nothing about a probe that asks the OS, so the
-- pid is real on both platforms: on Windows the System process (pid 4), which `tasklist` is asked
-- about first, and elsewhere the shell's own parent - the node running this script, which cannot be
-- gone while it runs.
local watcher = (function()
  local raw = host.exec(update.binary_name() == 'wa.exe'
    and 'MSYS_NO_PATHCONV=1 tasklist /FI "PID eq 4" /NH'
    or 'echo $PPID', "")
  local answer = raw and json.decode(raw) or nil
  return tostring(answer and answer.stdout or ''):match('(%d+)')
end)()
ok(watcher and watcher ~= '', 'the fixture needs a live watcher pid, got ' .. tostring(watcher))
host.write_file(state .. '/sentinel.pid', watcher .. '\n')
report = update.run({ install = broken, reason = 'the update test', skip_source_sync = true,
  sentinel_dir = state })
ok(report.ok == false, 'a sentinel that cannot run must not report success: ' .. tostring(report.message))
ok(report.error == 'no_watcher',
  'a live recycled pid cannot prove watcher ownership, got ' .. tostring(report.error) .. ' (' .. tostring(report.observed) .. ')')
ok(not report.queued, 'a refused request must not claim to be queued')
ok(report.observed and #report.observed > 10, 'the refusal must carry what was seen')
print('update decision ok')
LUA
gate_phase_begin memory-update
WA_SCRIPT="$DB.update.lua" "$BIN" --db "$DB" | grep "update decision ok"
rm -f "$DB.update.lua"
# The check that was missing from those decisions: no watcher running means no request is written, and
# the refusal names the command that starts one. It drives the real command path with a stub host, so it
# needs no node, no install and no request box of this machine's.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-update-watcher.lua" "$BIN" --db "$DB" | grep "update watcher decision ok"
# THE WATCHER IS ON `wa status`, AND ITS ABSENCE NAMES THE FIX (Fable 26/11, work): the page a person reads said nothing
# about the watcher while two starts had failed. Four answers on the module's seam, then the real path in a scratch home.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-status-watcher-line.lua" "$BIN" --db "$DB.status-watcher" | grep "status watcher line ok"
# Whether a published release is newer than the one this node runs. Pure comparison plus a fixture
# feed: no network, no clock. It is here because a node that cannot say "I am behind" updates only
# when someone remembers to.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-release.lua" "$BIN" --db "$DB.release" | grep "release ok"
# THE TRUST SET, WRITTEN BY THE COMMAND THAT READS IT (21/11, hand fix 2 of the node-7ddbfa98036a rollout).
# Nothing in wa wrote a trusted-keys file, so an operator wrote one by hand and, without the
# "wa-trusted-keys v1" header, every release on that node refused as release_unsigned_or_forged. This runs the
# real binary against a scratch HOME: the header is written, the file is read back through the same parser a
# verification uses, the replaced file is kept, an unreadable one is never overwritten, a retire removes the
# key, and the fleet door refuses an unknown node by name instead of reporting success. Its source rows make it
# discriminate without a built binary as well.
gate_run bash scripts/test-release-trust.sh "$BIN"
# The route's two modes on a fixture install: a read-only check (no sentinel, no request written) and
# a deploy path that reports the cached release state without paying for a fetch.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-update-release.lua" "$BIN" --db "$DB.update-release" | grep "update release ok"
# A NODE WITH NO TREE, AND THE TWO COMMANDS AN OPERATOR TYPES AT IT (21/11, hand fix 4). "wa update <node>
# --binary" answered no_runtime_tree about a tree the mode never wanted, while the documented release path was
# one word away; and "wa update --check" said "no tree or release record to compare with" while installed.txt
# held a stale hand rollback - naming neither the record nor the command that moves such a node. The fixture
# process runs from a scratch cwd with a fixture install, so it IS tree-less (update.runtime_tree answers
# runtime-worktree.txt, then a cwd holding rust/Cargo.toml), and nothing in the module is stubbed.
gate_run bash -c 'd=$(mktemp -d); mkdir -p "$d/cwd" "$d/install"; cd "$d/cwd" || exit 1; WASM_AGENT_LUA_ROOT="$1" WASM_AGENT_HOME="$d" WA_INSTALL_DIR="$d/install" WA_SCRIPT="$1/scripts/test-update-treeless.lua" "$2" --db "$d/db"' _ "$WASM_AGENT_LUA_ROOT" "$BIN" > "$DB.treeless.log" 2>&1
grep -q "update treeless ok" "$DB.treeless.log" || { tail -12 "$DB.treeless.log" >&2; exit 1; }
# THE FOLLOW DOES NOT END ON AN UNREADABLE STATUS (25/11, mission release-node-updates D3). "wa update <node>"
# printed "unknown - node_no_answer - 0s" and returned while the request was still running on that node, and the
# loop had no bound at all. This row drives M.follow_remote through its own seams (call, clock, out, sleep) with
# the relay deadline's REAL shape (nodes.remote_call:1786-1800): the deadline is "no answer yet", the follow
# keeps polling to its bound, a refusal still ends it, and the module's own bound ends a follow nobody bounded.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-remote-follow.lua" "$BIN" --db "$DB.remote-follow" | grep "remote follow ok"
# A CHILD SHELL DOES NOT INSTALL, AND THE ACCEPTED TAIL IS NOT A CHILD (25/11, mission release-node-updates
# D7). The fleet step was accepted and then refused by the peer's own detached child ("update_coordinator_only")
# because the operation manager stamps every detached operation with the spawner's provenance. These rows drive
# the real update.run and the real run_accepted: the child refusal is unchanged, the tail that continues a
# verified master request is not stopped by it, and the accept verb runs only a record this node wrote.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-update-child-guard.lua" "$BIN" --db "$DB.update-child-guard" | grep "update child guard ok"
# The pre-update backup skips every lock file the Rust sources open (binding.transport.sqlite broke /update, 04/11).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-backup-locks.lua" "$BIN" --db "$DB.backup-locks" | grep "backup locks ok"
# The same decisions through the route, on a node whose install dir is a fixture. Its sentinel is a
# stub: a live check that dropped a request into the operator's real request box could install a
# placeholder over the node that is running. It also asserts that it did not.
WA_BIN="$BIN" bash scripts/test-update.sh 8874 | grep "the real sentinel's request box is untouched"
# `wa update` FOLLOWS THE INSTALL IT ASKED FOR (Fable/Victor 24/11, slice 1). MEASURED on work the same day:
# nothing was printed while a deploy compiled 48 of 456 crates after 3.5 minutes, and nothing at all when a
# build died 361 s in. This row drives the REAL command against a scratch node whose stub deploy writes the
# same files a real one writes (`scripts/lib/build-status.sh`, `queue::observe`, `write_result`) and asserts:
# the first line names target and download-or-build; every phase prints with its elapsed time; the final line
# names the commit (exit 0); a failed build prints phase, reason, elapsed and next (exit 1); `--detach`
# returns in under 4 s naming the re-attach command; `--follow` attaches to the deploy in flight; and
# `--check` answers for the installed commit and the one behind it from the local release list. It refuses a
# home inside the operator's store (scripts/lib/scratch-home.sh) and touches no node but its own.
WA_BIN="$BIN" gate_run bash scripts/test-update-follow.sh | grep 'update follow ok'
# THE WAIT BETWEEN SNAPSHOTS IS AN EVENT, NOT A 1 s POLL (mission update-is-one-line, step 9): a phase the
# deploy already wrote must not wait for a tick, and a command that finished in 200 ms must not pay a sleep.
# The row proves `inotifywait` fires on a real file write, that the wait is bounded so it cannot hang the
# command, and that the follower uses it (and that a caller handing a sleep seam still gets its sleep).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-update-wait.lua" "$BIN" --db "$DB.update-wait" | grep "update wait ok"

# The idle wait before an upgrade is bounded by *lack of progress*, not wall time. A legitimate
# 40-minute turn must not make every queued upgrade wait, fail, and retry while the node stays busy.
# No test may run the installer with the operator's real data dir: one run pauses every session here.
bash scripts/test-installer-data-isolation.sh 2>&1 | tee "$DB.installer-isolation.log" | grep -q "installer data isolation ok" || { tail -20 "$DB.installer-isolation.log" >&2; exit 1; }
gate_run bash scripts/test-upgrade-idle.sh | grep 'upgrade idle-wait ok'
# AN INSTALL CARRIES THE UI THE RELEASE SHIPS, faces included (mission fonts-install item 1, 21/11): the measured
# node had ui/ dated 16/11 with no fonts/ at all, so the page's own stylesheet 404ed and 'wa setup fonts' had no
# bundle to copy from. This runs upgrade.sh against a scratch install and release and reads the installed ui/
# back - including a release whose fonts.css names faces it does not carry (refused) and a downgrade to a
# release from before the faces existed (still installs).
gate_run bash scripts/test-upgrade-ui-fonts.sh | grep 'ui fonts install: ok'
# AN UPGRADE'S /health NAMES THE RELEASE IT JUST INSTALLED (mission fonts-install item 4, 21/11): the node is
# started a couple of seconds BEFORE installed.txt is written, so a label composed once at boot reported the
# PREVIOUS release for the rest of the process's life (canary: serve 10:19:13, record 10:19:15, health said
# node-7ddbfa98036a while the bytes were node-bfad4f8fbe59). This asserts both the source shape and, on a real
# scratch node, that /health follows a record written after it started - with no restart.
WA_BIN="$BIN" gate_run bash scripts/test-health-build-label.sh | grep 'health build label: ok'
# THE VERSION LINE NAMES WHAT THIS NODE RUNS (Fable, 24/11). MEASURED after a scripts-only landing
# (fe108a8c): installed.txt said commit=fe108a8c - the Lua tree that fast-path deploy installed - while
# `wa --version` and /health said v9a0c589a, the binary's compile-time commit. The one command an operator
# is told to check named a commit that does not hold what the node runs. This row installs a fast-path
# record in a scratch home and asserts that --version, /health (a real node) and `wa update --follow`'s
# final line all name the tree, that a record naming the bytes adds no tree, and that an empty record
# still answers a name.
gate_run bash scripts/test-version-names-the-tree.sh | grep 'version names the tree: ok'
# The watchdog (docs/KERNEL.md, "Watchdog"): its own tests plus the CLI contract the upgrade path depends on,
# then a scratch install upgraded THROUGH the flag - including the assertion that the default path does not
# touch the watchdog at all. The fake kernel is `wa-watchdog selftest-kernel`; no real node is involved.
gate_run bash scripts/test-watchdog.sh | grep 'test-watchdog: ok'
# The fast path own per-row watchdog: a hung row names itself and takes every child it forked with it
# (scripts/lib/fast-watchdog.sh; measured 18/11 on avell - a fixture child outlived its row).
gate_run bash scripts/test-fast-watchdog.sh | grep 'test-fast-watchdog: ok'
# A RUN THAT CANNOT SAY WHY IT STOPPED IS THE DEFECT (Fable, 24/11). scripts/fast.sh opened its owner lock
# with `exec 8>>"$work/lock" 2>/dev/null`, and `exec` with only redirections applies them to the shell for
# the rest of its life: every later message of the run went to /dev/null, the runner's own "narrowed run
# REFUSED ... is not a row this run can execute" included. MEASURED three times on 24/11: a narrowed plan
# naming one excluded row exited 2 in eight seconds with nothing on either stream. This row drives that
# exact plan and asserts the refusal is printed and names the bad row.
gate_run bash scripts/test-fast-stderr.sh | grep 'test-fast-stderr: ok'
gate_run bash scripts/test-gate-cargo-codemode.sh | grep 'test-gate-cargo-codemode: ok'
gate_run bash scripts/test-fast-watchdog-reap.sh | grep 'test-fast-watchdog-reap: ok'
gate_run bash scripts/test-scratch-home.sh | grep 'test-scratch-home: ok'
gate_run bash scripts/test-scratch-home-lua.sh | grep 'test-scratch-home-lua: ok'
# Backup and restore: the manifest, the restore, and the five refusals that write nothing
# (scripts/test-backup-restore.lua runs under this wrapper with its own scratch home).
gate_run bash scripts/test-backup-restore.sh | grep 'backup restore ok'
# What a peer accepts, answered by the peer from its own gate, with a named reason when it cannot be
# asked (scripts/test-nodes-capabilities.lua under this wrapper).
gate_run bash scripts/test-nodes-capabilities.sh | grep 'nodes capabilities ok'
# The rollback identity check: a live pid is the restored bytes, mismatch and unknown are refused, and
# the Lua tree moves with the binary (scripts/test-rollback-verify.sh).
gate_run bash scripts/test-rollback-verify.sh | grep 'test-rollback-verify: ok'
# The build-environment record: one file every build entry point reads, a key no build reads refused by
# name with its remedy (scripts/test-build-env.sh).
gate_run bash scripts/test-build-env.sh | grep 'test-build-env: ok'
# The build relation and the allow-list environment (scripts/test-build-status.lua under this wrapper).
gate_run bash scripts/test-build-status.sh | grep 'build status ok'
# A row at a base commit and at the change, as one supervised comparison (scripts/test-row-at-sha.sh).
gate_run bash scripts/test-row-at-sha.sh | grep 'test-row-at-sha: ok'
# A green row that printed SKIP is a SKIP, not a pass (item 10 of the node-ops round): the shipped
# check() is read out of fast.sh and run, so a drift between the two fails here.
gate_run bash scripts/test-fast-skip-count.sh | grep 'test-fast-skip-count: ok'
# A stray line of prose is a RED row, not a warning (Fable 02/12 16:42Z): the guard is read out of fast.sh.
gate_run bash scripts/test-fast-stray-command.sh | grep 'test-fast-stray-command: ok'
# Peers probe at once, through supervised children (item 10 of the node-ops round).
gate_run bash scripts/test-nodes-probe-parallel.sh | grep 'nodes probe parallel ok'
# A probe mark is process-wide: two real instances, the unmarked one fans out and the marked one
# starts nothing (scripts/test-nodes-probe-instances.lua, the 19/11 recursion).
gate_run bash scripts/test-nodes-probe-instances.sh | grep 'nodes probe instances ok'
# A REAL node probes a stub peer over HTTP: the only row that can see an ownerless await or a wait_s the
# host ignores, because every other probe row stubs the host (test-nodes-probe-real.sh).
gate_run bash scripts/test-nodes-probe-real.sh | grep 'test-nodes-probe-real: ok'
# A peer the rendezvous reports as NOT relay-attached is named instead of waited out: the relay is
# never asked, so no probe child pays the ATTACH_HOLD the parent kills it inside of
# (scripts/test-nodes-probe-not-attached.sh, mission why-probe-takes-20s).
gate_run bash scripts/test-nodes-probe-not-attached.sh | grep 'test-nodes-probe-not-attached: ok'
# THE QUEUE HALF OF THE build LOCK GRANT (docs/EVOLUTION-PLAN.md section 1): a granted child queues
# behind the node-wide build lock and its command then runs; an ungranted one is refused by name.
# A check, not a Lua row: a background holder is allowed here and the row's contained bash answers an
# empty table for a command that backgrounds a job (measured 12/12).
gate_run bash scripts/test-build-lock-grant.sh | grep 'test-build-lock-grant: ok'
gate_run bash scripts/test-watchdog-upgrade.sh | grep 'test-watchdog-upgrade: ok'
# Context budget is per model (provider.budget), and it is NOT the same thing as
# provider.limits, which fetches the account's rate limits for the UI. Confusing
# the two silently disabled compaction once: the window came back nil, so
# maybe_compact returned early and nothing ever compacted.
cat > "$DB.budget.lua" <<'LUA'
local provider = dofile("lua/core/provider.lua")
local windowlib = dofile("lua/core/model_window.lua")
local fallback = provider.budget("some-unknown-model")
assert(fallback.context == 128000, "the env window is the fallback, got " .. tostring(fallback.context))
assert(fallback.source == "env-WASM_AGENT_LLM_CONTEXT", "an unknown model must say the env was used, got " .. tostring(fallback.source))
local per_model = provider.budget("kimi-k2.6")
assert(per_model.context == 262144, "a per-model window must win, got " .. tostring(per_model.context))
assert(per_model.reserve == 32768, "a per-model reserve must win")
assert(provider.limits and provider.limits ~= provider.budget, "limits and budget are different things")

-- The window belongs to the model, not to the process. WASM_AGENT_LLM_CONTEXT is 128000
-- here, and deepseek-v4.1-flash has a 1000000-token window; the model's own number must
-- win, or compaction fires ~10x too early and nothing reports it because "compacted" is
-- not an error.
local deep = provider.budget("deepseek-v4.1-flash")
assert(deep.context == 1000000, "a known model keeps its own window, got " .. tostring(deep.context))
-- The source is now specific: pi's local store, the fetched catalogue, the shipped table
-- or the operator's override. Asserting the property (a real window, and a named source)
-- rather than one string keeps this true whichever source answers on the day.
assert(deep.context > 900000, "a known model must get its own window, got " .. tostring(deep.context))
assert(type(deep.source) == "string" and deep.source ~= "" and deep.source ~= "unknown",
  "and must say where the number came from, got " .. tostring(deep.source))
-- The trigger must scale with the window and keep real headroom below it. A large window
-- reserves proportionally (ten percent), because the catalogue's window is a *claim* and the
-- provider's real ceiling can sit below it - deepseek-v4.1-flash publishes 1,000,000 and
-- rejects near 950,000, so pi's fixed 16384 put the trigger (983,616) above the wall and
-- compaction never fired. A small window keeps the fixed reserve, which already exceeds ten
-- percent of it. Either way the trigger is near the window, not the old global's 96k.
assert(deep.context - deep.reserve > 850000, "a 1M window must not compact at 96k, trigger at " .. tostring(deep.context - deep.reserve))
local small = windowlib.policy(20000)
assert(small < 20000, "a small window must still reserve proportionally, got " .. tostring(small))
print("budget ok")
LUA
WASM_AGENT_MODEL_LIMITS='{"kimi-k2.6":{"context":262144,"reserve":32768}}' WA_SCRIPT="$DB.budget.lua" "$BIN" --db "$DB" | grep "budget ok"
rm -f "$DB.budget.lua"

# The request path must not fetch the catalogue. A scratch home has no cache and the catalogue URL
# cannot be reached, so a fetch would wait for the connect timeout - which is what used to happen:
# the first /models after a fresh install blocked the interpreter for as long as a 4.7MB download
# takes, and everything behind it queued, while /health kept answering as if all was well. A guest
# node with a fresh home is exactly that shape, which is where this was found. Immediate is the
# assertion; the value is not, because an unconfigured node legitimately knows nothing yet.
cat > "$DB.cold.lua" <<'LUA'
local provider = dofile("lua/core/provider.lua")
local started = host.now()
local answer = provider.budget("a-model-nobody-publishes")
local elapsed = host.now() - started
assert(elapsed < 2, "budget must not fetch the catalogue on the request path: took " .. elapsed .. "s")
assert(type(answer) == "table" and type(answer.source) == "string" and answer.source ~= "",
  "and it must still say where the answer came from")
print("cold budget ok")
LUA
WASM_AGENT_HOME="$DB.home" WASM_AGENT_MODELS_CATALOGUE='http://10.255.255.1/api.json' \
  WASM_AGENT_PI_MODELS_STORE="$DB.home/none.json" \
  WA_SCRIPT="$DB.cold.lua" "$BIN" --db "$DB" | grep "cold budget ok"
rm -f "$DB.cold.lua"
rm -f "$DB.budget.lua"

# What a provider's edge is told about the caller, and which conversation this is. OpenCode Go
# documents the requirement - "Send a stable session ID in x-opencode-session for each conversation
# so we can optimize routing and prompt caching" - and this node sent the constant "wasm-agent" for
# every conversation, so every conversation shared one cache shard. The assertion is the property,
# not a string: two conversations get different ids, each equal to its own, the id does not change
# between rounds, and a request that is not a conversation carries none. The catalogue is asserted
# too, so adding a provider forces a decision about its headers instead of silently defaulting.
# The base URL env vars are cleared because this asserts the *shipped* catalogue, not the shell's.
cat > "$DB.headers.lua" <<'LUA'
local provider = dofile("lua/core/provider.lua")
local json = dofile("lua/vendor/json.lua")

local gaps = provider.attribution_gaps()
assert(#gaps == 0, "no attribution rule for: " .. table.concat(gaps, ", ") ..
  " - decide what that host needs in ATTRIBUTION (lua/core/provider.lua)")

local opencode
for _, profile in ipairs(provider.providers()) do
  if profile.id == "opencode-go" then opencode = profile end
end
assert(opencode, "the opencode-go profile must exist")
local rule = provider.attribution_rule(opencode)
assert(rule and rule.session == "x-opencode-session",
  "opencode-go must route a conversation by x-opencode-session")

-- Drive the real request path with a stubbed transport and keep what it sent. Both
-- transports: the turn streams, the summariser does not, and the header must be on both.
local sent = {}
local real_http, real_stream = host.http, host.http_stream
host.http = function(_, _, headers)
  sent[#sent + 1] = json.decode(headers)
  return json.encode({ status = 200, body = json.encode({
    id = "fixture", model = "fixture",
    choices = { { message = { content = "ok" }, finish_reason = "stop" } },
    usage = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 },
  }) })
end
host.http_stream = function(_, _, headers)
  sent[#sent + 1] = json.decode(headers)
  return json.encode({ status = 200, content = "ok", finish_reason = "stop",
    stream_complete = true, tool_calls = {},
    usage = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 } })
end
local function ask(session_id, stream)
  return provider.complete_with("deepseek-v4.1-flash",
    { { role = "system", content = "s" }, { role = "user", content = "u" } },
    nil, stream, { session_id = session_id, round = 1 })
end
local first = ask("conversation-one", false)
ask("conversation-one", true)
ask("conversation-two", false)
provider.list_models("opencode-go")
host.http, host.http_stream = real_http, real_stream

assert(#sent == 4, "expected four captured requests, got " .. #sent)
local function session_header(i) return sent[i]["x-opencode-session"] end
assert(session_header(1) == "conversation-one",
  "the header must carry the conversation's own id, got " .. tostring(session_header(1)))
assert(session_header(1) == session_header(2), "the id must not change between rounds")
assert(session_header(1) ~= session_header(3), "two conversations must not share one routing id")
assert(session_header(3) == "conversation-two", "and each must carry its own id")
assert(session_header(4) == nil, "a model listing is not a conversation and must claim no id")
assert(session_header(1) ~= "wasm-agent", "the constant that caused this must not come back")

-- The routing used is recorded with the request, so a miss in the ledger can be read
-- against the instruction that produced it instead of being argued about later.
local meta = first.request_meta and first.request_meta.attribution
assert(meta, "the request must record its attribution")
assert(meta.host == "opencode.ai", "and the host it matched, got " .. tostring(meta.host))
assert(meta.session_header == "x-opencode-session", "and the header it applied")
assert(meta.session_id_present == true, "and whether the conversation id was sent")
print("provider headers ok")
LUA
env -u WASM_AGENT_LLM_BASE_URL -u WASM_AGENT_OPENAI_BASE_URL -u OPENAI_BASE_URL \
  WASM_AGENT_LLM_API_KEY=fixture-provider-headers \
  WA_SCRIPT="$DB.headers.lua" "$BIN" --db "$DB" | grep "provider headers ok"
rm -f "$DB.headers.lua"
# `wa status` must report whether the toolchains its tools need resolve - a
# service has no login PATH, which is how a remote build failed with
# "cargo: not found" while nothing else said a word.
cat > "$DB.tools.lua" <<'LUA'
local status = dofile("lua/core/status.lua")
local line = status.tools()
assert(line:find("git=", 1, true), "the tools line must report git: " .. line)
assert(line:find("cargo=", 1, true), "the tools line must report cargo: " .. line)
local lines = status.lines()
local found = false
for _, text in ipairs(lines) do if text:find("tools", 1, true) then found = true end end
assert(found, "status must print the tools line")
print("tools ok")
LUA
WA_SCRIPT="$DB.tools.lua" "$BIN" --db "$DB" | grep "tools ok"
rm -f "$DB.tools.lua"
# The shell the tools run in. The model speaks POSIX, so a cmd shell on Windows
# made `ls`, `pwd`, `tail` and `grep` fail with "is not recognized" - pi refuses
# to start without bash for exactly this reason, and this asserts ours found one.
cat > "$DB.shell.lua" <<'LUA'
local platform = dofile("lua/core/platform.lua")
local shell = platform.shell()
assert(shell:find("bash", 1, true) or shell:find("sh ", 1, true),
  "tools must run in a POSIX shell, got: " .. shell)
local raw = host.exec('echo "$0"', "")
local decoded = dofile("lua/vendor/json.lua").decode(raw)
assert(decoded and decoded.code == 0, "echo must succeed in the tool shell")
local name = tostring(decoded.stdout or ""):gsub("%s+$", "")
assert(name:find("bash", 1, true) or name:find("sh", 1, true),
  "$0 should name a POSIX shell, got: " .. name)
-- The commands the model reaches for by habit, which cmd cannot run.
for _, command in ipairs({ "pwd", "ls -a . | head -3", "echo hi | cat" }) do
  local result = dofile("lua/vendor/json.lua").decode(host.exec(command, ""))
  assert(result and result.code == 0, command .. " failed: " .. tostring(result and result.stderr))
end
print("posix shell ok")
LUA
WA_SCRIPT="$DB.shell.lua" "$BIN" --db "$DB" | grep "posix shell ok"
rm -f "$DB.shell.lua"
# Tool results are stored whole and budgeted only for the context, per tool. The
# old 600-character write-time cap made a 20 KB read a keyhole for every later
# turn - the reason 'read then edit' kept missing - and dropped a command's error
# with the tail of its output. pi keeps the tail and points at the full text.
cat > "$DB.evidence.lua" <<'LUA'
local memory = dofile("lua/core/memory.lua")
local agentlib = dofile("lua/core/agent.lua")
memory.setup()
local sid = memory.start_session("", "evidence", { user_id = "master", node_id = "", title = "evidence" })
local big = string.rep("0123456789", 7000)
memory.append_turn(sid, { role = "user", content = "read it" })
-- A tool result whose call is not declared is dropped by the exchange repair,
-- correctly: the assistant message that asked for it has to be here too.
memory.append_turn(sid, { role = "assistant", content = "", tool_calls = {
  { id = "c1", type = "function", ["function"] = { name = "read", arguments = "{}" } },
  { id = "c2", type = "function", ["function"] = { name = "bash", arguments = "{}" } },
} })
memory.append_turn(sid, { role = "tool", tool_call_id = "c1", tool_name = "read", content = big })
memory.append_turn(sid, { role = "tool", tool_call_id = "c2", tool_name = "bash",
  content = string.rep("noise ", 2000) .. "FATAL: the error is at the end" })
local stored_read
for _, row in ipairs(memory.session_messages(sid, { limit = 10 })) do
  if row.tool_name == "read" then stored_read = row end
end
assert(stored_read, "the read result must be in the transcript")
assert(#stored_read.content > 20000, "the transcript must keep the whole result, got " .. #stored_read.content)
assert(stored_read.content == big, "and keep it verbatim")
local bot = agentlib.new(sid, function() end, "master", "master", "")
local read_view, bash_view
for _, message in ipairs(bot:build_context()) do
  if message.role == "tool" and message.name == "read" then read_view = message.content end
  if message.role == "tool" and message.name == "bash" then bash_view = message.content end
end
assert(#read_view > 600, "the read budget must be far larger than the old 600, got " .. #read_view)
-- The stored row keeps the whole result; only the *context* view is bounded, and an oversized
-- view keeps the head and points at the artifact that holds the rest. `big` is deliberately
-- larger than any budget the projector may be configured with, so this exercises the artifact
-- path whether the budget is at its 50 KiB default or moved by WASM_AGENT_TOOL_OUTPUT_BYTES.
assert(read_view:find(big:sub(1, 20), 1, true), "read keeps the head, which identifies the file")
assert(read_view:find("full_result", 1, true), "an oversized view must point at its artifact")
assert(bash_view:find("FATAL", 1, true), "bash keeps the tail, because the error lives there")
print("tool evidence ok")
LUA
gate_phase_begin tools
WA_SCRIPT="$DB.evidence.lua" "$BIN" --db "$DB" | grep "tool evidence ok"
rm -f "$DB.evidence.lua"
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-worker-integrate-refusals.lua" "$BIN" --db "$DB.integration-refusals" | grep 'worker integrate refusals ok'
# spawn(prompt, locks): a lock only narrows, a profile is a saved preset, and landing follows may_land
# (subagent redesign step 4). The native child runtime is faked by the row, so this proves the policy and
# the surface without a child process and without a model call.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-spawn-locks.lua" "$BIN" --db "$DB.spawn-locks" | grep 'spawn locks ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-supervised-sibling.lua" "$BIN" --db "$DB.supervised-sibling" | grep 'supervised sibling ok'
node scripts/test-supervised-sibling-ui.cjs
# A `paths` lock is REAL for bash (subagent redesign step 6): a locked child's shell runs in a mount
# namespace where only its roots are writable (a write outside fails inside the command), a session with no
# lock writes outside unchanged, and a node that cannot start the sandbox REFUSES the command by name. Real
# bash on this node, no model call, its own scratch tree under $WA_TEST_ROOT.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-bash-path-lock.lua" "$BIN" --db "$DB.bash-path-lock" | grep 'bash path lock ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-orchestration-mode.lua" "$BIN" --db "$DB.orchestration-mode" | grep 'orchestration mode ok'
# ONE CAPABILITY, ONE ENTRY POINT (subagent redesign step 6b): no file outside the module may name its
# implementation or row store, call host.subagent, or have the interpreter loader boot the implementation by
# path. It reads the tree itself (git ls-files), so it covers every file the tree has, not a hand-kept list.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-subagent-single-module.lua" "$BIN" --db "$DB.subagent-single-module" | grep 'subagent single module ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-subagent-in-script.lua" "$BIN" --db "$DB.subagent-in-script" | grep 'subagent in script ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-orchestration-screen.lua" "$BIN" --db "$DB.orchestration-screen" | grep 'orchestration screen ok'
# /OPTIONS, THE DEV SWITCH AND THE DEV ENVELOPE (docs/EVOLUTION-PLAN.md sections 2 and 3). The balloon lists
# every switch with where its value came from; a flip writes the node default (~/.wasm-agent/env) so a session
# started afterwards inherits it; the block is APPENDED once and the off note is two lines; the provenance line
# names the session and the time; and a flip runs no command, rewrites no frozen prefix and creates no session.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-options-dev.lua" "$BIN" --db "$DB.options-dev" | grep 'options dev ok'
# The same provenance line from the bytes' own answer, which needs no interpreter (rust/wa-host/src/build_info.rs).
"$BIN" --build-info | grep -q '^dev=\(on\|off\)' || { echo "FAIL wa --build-info carries no dev= line"; exit 1; }
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-observability.lua" "$BIN" --db "$DB.observability" | grep 'observability ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-remote-call-shape.lua" "$BIN" --db "$DB.remote-call-shape" | grep 'remote call shape ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-remote-refusals.lua" "$BIN" --db "$DB.remote-refusals" | grep 'remote refusals ok'
# A remote call is never killed for waiting (change/remote-pending, item 1): on this node the peer half IS
# this process (wa_peer_dispatch, the seam test-session-isolation.lua also reaches) and the caller half is
# the real pending executor over a relay stand-in, so adoption, wait(op), cancel(op) and the
# exactly-once append are measured without a second machine and without the real fleet.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-remote-pending.lua" "$BIN" --db "$DB.remote-pending" | grep 'remote pending ok'
# THE FLEET STEP'S OWN PATH, END TO END (mission fleet-update-survives-a-slow-relay, item c): two real
# processes, a real relay that withholds the answer past the master's deadline, and the product's own
# discovery, authority and relay loop on both sides. It starts its own scratch rendezvous, a real
# `wa serve` for the peer and a relay process; nothing builds anything and no live node is touched.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-accept-two-process.lua" "$BIN" --db "$DB.accept-two-process" | grep 'accept two process ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-run-counts.lua" "$BIN" --db "$DB.run-counts" | grep 'run counts ok'
# The turn note (#33): the <turn> block kept and stripped from the answer, the day roll-up `wa turns
# --day` answers, the split keeping every byte on both sides of the block, the stored note drawn as
# one row under the answer, and the handles a detached call answers (#37) plus the operation
# list/await shape (#43). Its own scratch home, so a row that journals a note and starts an
# operation writes neither into the gate home nor into the operator's.
# The home this row writes into must be provably scratch (item 3, review 19/11). The old line
# compared the path with "$HOME/.wasm-agent", a comparison that can never fire: the host resolves HOME
# FROM WASM_AGENT_HOME, so $HOME is the scratch home and the right-hand side is <home>/.wasm-agent.
# Same rule as scripts/lib/test-home-guard.lua: the home must sit under GATE_ROOT (else TMPDIR), and
# it must not carry a live node's own markers; a row that cannot tell refuses.
TURN_SIGNAL_HOME="$(mktemp -d "${GATE_ROOT:-${TMPDIR:-/tmp}}/wa-turn-signal-$$-XXXXXX")"
case "$TURN_SIGNAL_HOME" in
  "${GATE_ROOT:-${TMPDIR:-/tmp}}"/*) : ;;
  *) echo "FAIL: turn-signal row got a home outside its scratch root: $TURN_SIGNAL_HOME" >&2; exit 1 ;;
esac
for _marker in node.key memory.db; do
  if [ -e "$TURN_SIGNAL_HOME/.wasm-agent/$_marker" ]; then
    echo "FAIL: turn-signal row home carries a live node's $_marker: $TURN_SIGNAL_HOME" >&2; exit 1
  fi
done
WASM_AGENT_HOME="$TURN_SIGNAL_HOME" \
  WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-turn-signal.lua" \
  "$BIN" --db "$TURN_SIGNAL_HOME/db.sqlite" | grep "turn-signal:"
rm -rf "$TURN_SIGNAL_HOME"
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-context-growth.lua" "$BIN" --db "$DB.context-growth" | grep 'context growth ok'
# Idle /compact after a main run settles. The cached agent keeps that run's id as the run's
# identity; treating it as liveness answered node_busy forever after the first chat and is why
# onStale never compacted an idle node. The queued/running refusal is the Rust listener's
# (compact_admission tests); Lua must not re-decide it. Master auth, the threshold and the
# subagent exclusion are asserted here so removing that guard did not remove them too.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-compact-idle-route.lua" "$BIN" --db "$DB.compact-idle" | grep 'compact idle route ok'
# The same route, one step further: an IDLE /compact while the session it targets still has work.
# With always-available a session is idle while its own handles run, and rewriting its history then
# breaks the provider prefix cache and drops the detail that work is read against. Refused by name
# for a pending code-mode handle, a pending self-wake or a child run; performed once they clear;
# an explicit operator /compact unchanged. Every store is the node own, not a stub.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-compact-idle-pending.lua" "$BIN" --db "$DB.compact-idle-pending" | grep 'compact idle pending ok'

# The operator switch for transcript posting (lua/core/whatsapp_posting.lua, `wa whatsapp posting`):
# the gate is the wa-whatsapp COMPONENT's own config (post_transcripts + post_allow + alerts +
# language), so the switch writes the stored definition through the services registry, restarts the
# component and answers with the health line the component prints. The door it replaces POSTed to the
# Go connector removed on 11/11 and is refused by name here. The row runs its own scratch home (it
# writes a services registry) and refuses a home that is not under one.
POSTING_HOME="$(mktemp -d "${GATE_ROOT:-${TMPDIR:-/tmp}}/wa-posting-$$-XXXXXX")"
case "$POSTING_HOME" in
  "${GATE_ROOT:-${TMPDIR:-/tmp}}"/*) : ;;
  *) echo "FAIL: the posting row got a home outside its scratch root: $POSTING_HOME" >&2; exit 1 ;;
esac
GATE_ROOT="${GATE_ROOT:-${TMPDIR:-/tmp}}" WASM_AGENT_HOME="$POSTING_HOME" \
  WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-whatsapp-posting-toggle.lua" \
  "$BIN" --db "$POSTING_HOME/t.db" | grep 'whatsapp posting toggle ok'
rm -rf "$POSTING_HOME"
# The node clock is its OS local time with a numeric offset, not a bare UTC value; the model must
# be able to ask for it (`time`) and see the zone in its environment line.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-time.lua" "$BIN" --db "$DB.time" | grep 'node local time ok'
# THE WHATSAPP REGISTRY DOOR, run where the components are: the door is a host capability and answers
# `whatsapp_ops_slow` with the job it enqueued when no worker is up, so it needs its own home with the
# whatsapp-index component in it - which is why it is excluded from the fast path and lives here.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-whatsapp-registry.lua" "$BIN" --db "$DB.whatsapp-registry" | grep 'whatsapp registry ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-telemetry-incremental.lua" "$BIN" --db "$DB.telemetry-incremental" | grep 'telemetry incremental ok'
# The prompt index is an authored cue, not a slice of the schema description. Without this,
# the same text is sent twice and nothing in the suite notices when the slicing returns.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-tool-cues.lua" "$BIN" --db "$DB.tool-cues" | grep 'tool cues ok'
# Every tool the prompt names is callable in that envelope, and the on-demand index lists every
# undeclared permitted tool; the generated prompt docs match the code (scripts/sync-prompt-docs.lua).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-prompt-tool-names.lua" "$BIN" --db "$DB.prompt-tool-names" | grep 'prompt tool names ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-project-instructions.lua" "$BIN" --db "$DB.project-instructions" | grep 'project instructions ok'
# Environment notes: `AGENTS.<environment>.md` for what is true of this machine (an Omarchy
# desktop, a sandboxed container), chosen by one detector, with sandbox winning when both apply and
# neither note when neither matches. Fixture env and fixture filesystem, so the gate answers the same
# on every host - a detection only observable where it runs is a detection nobody has tested.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-environment-notes.lua" "$BIN" --db "$DB.environment-notes" | grep 'environment notes ok'
# ...and the two notes are in the set the deploy actually stages, asked of the function that answers
# it (scripts/lib/lua-tree.sh) rather than of a copy of its list. A note that is embedded but not
# staged, or staged but not embedded, reaches some nodes and not others.
LUA_TREE_LIST="$(bash -c '. "$1/scripts/lib/lua-tree.sh" && wa_lua_tree_files "$1"' _ "$WASM_AGENT_LUA_ROOT")" \
  || { echo "the Lua tree file list could not be produced"; exit 1; }
for note in AGENTS.omarchy.md AGENTS.sandbox.md; do
  printf '%s\n' "$LUA_TREE_LIST" | grep -qx "$note" || { echo "the deployed Lua tree does not stage $note"; exit 1; }
done
(cd "$WASM_AGENT_LUA_ROOT" && WA_SCRIPT=scripts/sync-prompt-docs.lua "$BIN" --db "$DB.prompt-docs") | grep 'sync-prompt-docs: ok'
# Candidate batching is opt-in; exact evidence/order and response-group telemetry stay visible.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-batching-guidance.lua" "$BIN" --db "$DB.batching-guidance" | grep 'batching guidance ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-retry-context.lua" "$BIN" --db "$DB.retry-context" | grep 'retry context ok'
# A session can own a checkout so parallel sessions on one node do not overwrite each other. The
# default is the contract: a session with no worktree must resolve relative paths exactly as before,
# or this feature would silently relocate every existing session's files.
HISTORY_BIN="$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")"
HISTORY_EVIDENCE="$GATE_HOME/history-search"
if command -v cygpath >/dev/null 2>&1; then
  HISTORY_BIN="$(cygpath -w "$HISTORY_BIN")"
  HISTORY_EVIDENCE="$(cygpath -w "$HISTORY_EVIDENCE")"
fi
gate_run node scripts/test-history-search.cjs "$HISTORY_BIN" "$HISTORY_EVIDENCE"
HOOK_EVIDENCE="$GATE_HOME/hook-events"
if command -v cygpath >/dev/null 2>&1; then HOOK_EVIDENCE="$(cygpath -w "$HOOK_EVIDENCE")"; fi
gate_run node scripts/test-hook-events.cjs "$HISTORY_BIN" "$HOOK_EVIDENCE"
IMPACT_EVIDENCE="$GATE_HOME/graph-impact-paging"
if command -v cygpath >/dev/null 2>&1; then IMPACT_EVIDENCE="$(cygpath -w "$IMPACT_EVIDENCE")"; fi
gate_run node scripts/test-graph-impact-paging.cjs "$HISTORY_BIN" "$IMPACT_EVIDENCE"
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-session-owner.lua" "$BIN" --db "$DB.session-owner" | grep 'session owner ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-session-worktree.lua" "$BIN" --db "$DB.session-worktree" | grep 'session worktree ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-session-fork.lua" "$BIN" --db "$DB.session-fork" | grep 'session fork ok'
# A session whose mission was stopped must STAY stopped (Fable 22/11): parked, its due wake dispatches
# nothing and is held (not dropped), `wa chat --resume` refuses it by name, and releasing it runs that same wake
# exactly once. The lua row is the ledger and the tick on a real store (it is also a fast-path row by name);
# the shell row is the operator path across processes - the verb, the refusal a script reads, and a wake that
# was written by `deploy_pause` and performed only after the release.
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-session-park.lua" "$BIN" --db "$DB.session-park" | grep 'session park ok'
gate_run bash scripts/test-session-park.sh
# A DEPLOY THAT IS ONLY WAITING ALREADY STOPS THIS NODE FROM STARVING IT (22/11, mission deploy-never-starved,
# item 4 of sentinel-on-avell): a request held 34 and 30 minutes behind worker turns, with the installer's pause
# marker covering only the swap. A real node refuses new turns and holds due wakes while it waits; the real
# sentinel binary names each holder and, past its bound, proceeds over the sessions that have PAUSED only.
WA_BIN="$BIN" gate_run bash scripts/test-deploy-wait.sh
# WHAT A REQUEST RECORDS WHEN A NAMED MAIN IS BEHIND ORIGIN (24/11, G blocker): the real sentinel writes the
# request in a fixture repository whose `wa.deployRemote` main is seven days behind origin/main, and the
# node's own Lua reads the box and prints the pause, 'did not happen' and release lines. Every one of them
# must name the commit a deploy would install, never the bundle's stale main.
WA_BIN="$BIN" gate_run bash scripts/test-deploy-target.sh
# A PAUSE'S RELEASE SAYS WHAT HAPPENED, DECIDED BY THE INSTALLED RECORD (r8c 1, mission one-resume-per-install):
# the pause record names installed.txt's tree and bytes, a scripts-only install makes the release say
# "[deploy] installed", a marker gone with nothing installed says "[deploy] the update did not happen", the resume
# queue is collapsed PER SESSION, and a parked session's rows are left alone.
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-deploy-release-honest.lua" "$BIN" --db "$DB.deploy-release-honest" | grep 'deploy release ok'
# THE RULE EVERY LEDGER-WRITING ROW PASSES FIRST, AND THE ROOT A RUNNER GIVES IT (factory-small-items, 25/11): the
# allow-list admits a home under GATE_ROOT/TMPDIR or the row contract's WA_ROW_SCRATCH_ROOT, refuses one under
# neither by name, and still refuses a home that carries the live node's own markers. Measured: the row runner gives
# HOME=<root>/home with TMPDIR=<root>/tmp, and the old guard refused every Lua row there (row 20261125T223107Z-6213).
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-home-guard.lua" "$BIN" --db "$DB.home-guard" | grep 'home guard ok'
# ONE KEPT TURN PER SESSION, AND A DIFFERENT MESSAGE IS APPENDED (r8c 2): the real writer into the real ledger, the
# bound on what a kept prompt holds, and the line that says the bound cut.
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-kept-message-one.lua" "$BIN" --db "$DB.kept-message-one" | grep 'kept-message-one ok'
# WHEN A PAUSE IS RELEASED, AND WHAT ONE INSTALL COSTS A SESSION (the r8c SECOND part, MEASURED):
# the four phases of a real install (request waiting, claimed and performing, the installer's marker, done) on the
# sentinel's own lanes and the installer's own marker file - the release fires in none of the first three, so the
# suspected "gap" is covered by the CLAIMED lane; a due resume held by a waiting deploy spends no resume turn; and a
# session that paused three times inside one install is owed ONE paid resume turn, not three.
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-resume-window.lua" "$BIN" --db "$DB.resume-window" | grep 'resume window ok'
# A DEPLOY THAT IS RUNNING HOLDS A PAUSED SESSION (r8c 21:15Z): the sentinel detaches the deploy and moves the request
# to done/ in 8 s, so for the minutes a Rust install compiles there is no request, no claimed request and no marker -
# the deploy's own running state is what says the install is still coming. Its reader's judgement (start time,
# zombie, recycled pid, the record's own bound, no /proc), the wait every caller sees, and the release that must not
# happen while it runs.
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-deploy-alive.lua" "$BIN" --db "$DB.deploy-alive" | grep 'deploy alive ok'
# THE SAME HOLD ON A REAL NODE (r8c G blocker): the deploy is claimed and moved to done/ at once, then compiles
# for 60 s with no request, no claimed request and no marker; killed, scripts-only and back-to-back, every resume
# counted at the loopback model.
WA_BIN="$BIN" gate_run bash scripts/test-deploy-alive-hold.sh
# THE VERSION FOLDERS (slice (b), Fable's nine requirements): one variable names versions/ and current in
# the share root beside ui; a version folder is made once and sealed; an unchanged member is a HARD LINK;
# installed.txt is a link to current's own record; retention keeps 3 and never current, the one before it, a
# version a live process runs from, or a pinned one; and a full disk is refused by name before anything is
# staged. Rows R3/R5 (a kill at every migration boundary) and R8 (the sentinel) come with their commits.
gate_run bash scripts/test-versions.sh
# THE INSTALLER OF A VERSION FOLDER, and a cut at every step boundary (R3): the install's own wa answers after a
# SIGKILL at each of the 8 steps and the same install runs again to the end. It is an INSTALLER row, so it is
# isolated by construction (scripts/lib/scratch-env.sh: clean prefix + stub systemctl + the checker) and refuses
# to run unless the checker says ISOLATED - Fable's G condition, which is the row below it.
WA_BIN="$BIN" gate_run bash scripts/test-version-install.sh
# THE NODE SHAPE AND ITS TWO HALVES (version folders, Fable 25/11): the conversion (adopt, once per node, with its
# rollback), the sentinel order/fallback, and the whole sequence through a failed restart and a failed move. Each
# applies its own scratch env (scripts/lib/scratch-env.sh) and refuses a live node by name, so they run here the
# way the row runner runs them (orphan-tests, 27/11: they were wired nowhere).
gate_run bash scripts/test-versions-adopt.sh
gate_run bash scripts/test-sentinel-version-move.sh
gate_run bash scripts/test-version-sequence.sh
# The shared scratch checker the version-folder rows use (scripts/lib/scratch-env.sh), judged on its own:
# every live dimension refused by name, an IN-A-TURN run refused rather than stripped, ISOLATED when clean.
gate_run bash scripts/test-scratch-env.sh
# THE LUA CORE AS A PART (Fable 25/11): the lock line, the verifier and the declared interface - a good part
# verifies, a truncated/flipped/tampered one is refused by name, an interface mismatch names BOTH digests, and a
# tarball path that escapes is refused. Milliseconds; no install, no pointer, no network.
gate_run bash scripts/test-lua-part.sh
# A lua part is accepted only under the SAME trusted-key check as a node build (27/11): unsigned or signed by a key
# this node does not carry is refused by name before anything is unpacked.
gate_run bash scripts/test-lua-part-signature.sh
# THE PART IS PINNED (lua-core-is-a-signed-part slice 1): release.lock names the bytes of the lua part, and a
# fresh build of this tree must BE those bytes - a pin nobody can reproduce is worse than none. Also judges that
# one changed byte is refused by name (lua_part_digest_mismatch) and a foreign interface is refused by name
# (lua_part_interface_mismatch). Seconds; no node, no cargo, nothing published.
WA_BIN="$BIN" gate_run bash scripts/test-release-lock-pin.sh
# THE HOST DECLARES ITS LUA INTERFACE (wa --interface) and names the tree in force with its digest
# (wa --build-info lua_tree/lua_tree_digest). A binary older than the verbs SKIPS by name.
WA_BIN="$BIN" gate_run bash scripts/test-lua-interface.sh
# THE G CONDITION ITSELF: the checker rejects every live dimension on its own (HOME, install dir, unit dir, the
# real systemctl, the ledger path, XDG_CONFIG_HOME, a live port, a vault URL), the installer row asks it before
# it runs anything, and neutralising a live-inheriting harness lands on ISOLATED with no live file changed.
# The half requirement 5 asks for: on the next start, wa IT ITSELF puts back a link the pointer names and a cut
# left absent - and never replaces a real directory. The module's contract (no pointer / half-done / real dir /
# idempotent) has its own row; the shell row above proves the same through the real start path.
GATE_ROOT="$GATE_ROOT" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-version-repair.lua" "$BIN" --db "$DB.version-repair" | grep 'version repair ok'
WA_BIN="$BIN" gate_run bash scripts/test-deploy-bound.sh
# THE RUNNING SUBAGENT CHILD (24/11): the named limit of the two rows above. A child in flight held the deploy for
# as long as it ran and the bound could not pass over it (its holder named no session), and a swap over a running
# child lost its work. One scratch home and ledger: a real node, a REAL child on the runtime's own thread, the real
# sentinel binary, a fake installer, and the node's own placement tick giving the paused run back afterwards.
WA_BIN="$BIN" gate_run bash scripts/test-deploy-child.sh
# The installer's own pause marker is the other half of the same signal: its bytes, its atomic write and its
# clear (`scripts/lib/deploy-signal.sh`). Its reader's judgement is the Lua row above.
gate_run bash scripts/test-deploy-signal.sh
# WHO counts as this node's operator session, through the real constructors: a bare `wa chat` and `/new` build
# their sessions with objective "chat" (`chat.lua`, `commands.new_session`), so a rule that only accepted an empty
# objective refused the node's own conversation and admitted nobody else. A `remote` session (another node's
# operator, over the mesh) and a root session of another principal still refuse on a node with no wave registration.
# It was written by the 18/11 review and named by no harness until the 18/11 round-3 review: a test nobody runs is
# a comment. It owns a scratch git repository and a stub wave entrypoint, so it needs no node state and no network.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-wave-operator-session.lua" "$BIN" --db "$DB.wave-operator-session" | grep 'wave operator session ok'
gate_run node scripts/test-session-workspaces.cjs "$BIN"
gate_run node scripts/test-workspace-root-recovery.cjs "$BIN"
# A placed child arrives at a node that never saw its parent, so the source it forks from is the tree
# *that* node runs from - and a node with no usable checkout of its own must refuse by name rather
# than leave a session shell behind. Two disposable checkouts, no model.
gate_run node scripts/test-placed-child-workspace.cjs "$BIN"
gate_run node scripts/test-run-recovery.cjs "$BIN"
if [ -f scripts/test-selection-state.cjs ]; then
  run_proof_fixture selection 24 node scripts/test-selection-state.cjs "$BIN"
else
  echo "selection state proof SKIPPED - primary selection fixture absent from this producer tree"
  SKIPPED=$((SKIPPED + 1))
fi
gate_run node scripts/test-resource-claims.cjs "$BIN"
# The tool-choice experiment's verifier must reject a plausible-looking wrong answer, and
# its treatment must reach the child prompt the rig runs. Both are what make the arm's
# result mean anything, so they are tested without a model and before any paid run.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-experiment-verify.lua" "$BIN" --db "$DB.experiment-verify" | grep 'experiment verify ok'
# The paid edit-workflow experiment is never run by the gate, but its coordinator and
# independent verifier must at least remain executable JavaScript. Behavioral proof uses
# --provider mock explicitly; real inference requires --confirm-paid yes.
node --check "$WASM_AGENT_LUA_ROOT/scripts/experiment-edit-workflow.cjs"
node --check "$WASM_AGENT_LUA_ROOT/scripts/lib/experiment-edit-verify.cjs"
# The efficiency report is deterministic and spends no model call. It must price the
# provider's own cache categories, name a prefix break, and keep an unmeasured call
# unmeasured - the fields a reader would otherwise trust to be right.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-efficiency-report.lua" "$BIN" --db "$DB.efficiency-report" | grep 'efficiency report ok'
# A provider 400 on a too-large request must compact and retry once. Without it, one
# oversized turn makes every later turn of the session fail and the thread never answers.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-overflow-recovery.lua" "$BIN" --db "$DB.overflow" | grep 'overflow recovery ok'
# A provider edge can accept a model request and then send no response headers. Retrying is safe for
# tool effects only before a response exists, is bounded to one attempt, and remains operator-disableable
# because an upstream inference may still have been billed even though its response was lost.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-provider-timeout-recovery.lua" "$BIN" --db "$DB.provider-timeout" | grep 'provider timeout recovery ok'
# A provider that answers 429/5xx refused the request - it did not lose an inference. That is the
# ordinary shape of a busy upstream, so it retries by default (three attempts, honouring Retry-After)
# instead of ending the run; a terminal quota 429 stays a landed outcome.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-provider-rate-limit-recovery.lua" "$BIN" --db "$DB.provider-rate-limit" | grep 'provider rate-limit recovery ok'
# A Windows host can abort an established socket (WSAECONNABORTED, os error 10053) when the network
# drops. That is a lost local link: the request produced no answer, so it takes the patient,
# default-on connection policy. Observed: a mid-run internet outage ended the turn with
# `provider_error: io: An established connection was aborted ... (os error 10053)` because
# neither spelling was in the connection bucket; only a manual Continue resumed the run.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-provider-connection-abort-recovery.lua" "$BIN" --db "$DB.provider-connection-abort" | grep 'provider connection abort recovery ok'
# A two-minute outage in the middle of a run must not end it (19/11 12:17 UTC, home internet down: the
# run stopped with 'provider refused the request' x3 and 'run_failed: provider_http_502
# vault_upstream_unreachable (gaierror)', and nothing resumed when the link came back). The vault's own
# 502 was claimed by the short refusal bucket because 502 is a transient STATUS, so a dead LINK was
# treated as a provider answer. This row drives the bytes the real vault/wa_vault.py sends (measured in
# PHASE 0 against a closed port and an unresolvable host) through a real turn: the run waits visibly,
# survives the outage, finishes with the right answer, never re-runs a tool call it already made, fails
# at once by name on auth, stops on cancellation, and gives an unclassified provider failure a bounded
# five retries before naming it. Hermetic: the provider is replaced; no network, no inference.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-network-outage-recovery.lua" "$BIN" --db "$DB.provider-network-outage" | grep 'network outage recovery ok'
# A peer that is merely unreachable stays in the roster (19/11: after the link returned, 'wa nodes'
# listed only itself and every 'wa call <peer>' answered unknown_node:<peer>). A failed roster read
# used to REPLACE the cache with the empty table it had started from, so an outage erased the fleet
# until a restart. The fix keeps every known peer, marked offline with its last-seen stamp, and a call
# to one answers peer_offline:<name> (last seen ...). A successful read may still remove a peer.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-network-roster-offline.lua" "$BIN" --db "$DB.network-roster-offline" | grep 'network roster offline ok'
# A node that never REGISTERED hears so by name (23/11): with only the peer serving, every attempt answered
# roster_unavailable - a network problem's name for a node's own missing registration (the rendezvous
# answers GET /nodes only to a node it can verify, and it learns a key when that node registers). The
# answer is now not_registered:<peer> with the fix; an outage or a key mismatch keeps roster_unavailable.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-network-not-registered.lua" "$BIN" --db "$DB.network-not-registered" | grep 'network not registered ok'
# The dispatcher builds no catalogue and recompiles no module for a call that reads neither (23/11: every
# dispatch rebuilt all ~60 tool schemas and re-dofile'd orchestration_mode, which loads nodes.lua - 30-45 ms
# per tool call, paid by a peer's await and a model's bash alike).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-tool-dispatch-cost.lua" "$BIN" --db "$DB.tool-dispatch-cost" | grep 'tool dispatch cost ok'
# The roster's local row must not sleep 120 ms for a CPU delta it only displays (23/11: host.system_resources
# measures CPU between two /proc/stat reads; nodes.find built that sample for every remote call).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-roster-sample-quick.lua" "$BIN" --db "$DB.roster-sample-quick" | grep 'roster sample quick ok'
# The caller's half of the relay storm (19/11 12:20-12:45 UTC: 503 too_many_connections to everyone
# while ~470 connections kept arriving and ~600 relayed calls/min were abandoned). A caller held as
# many relayed calls against one node as it liked and retried an over-cap relay with no jittered wait.
# Now: at most RELAY_MAX_IN_FLIGHT per node (refused by name BEFORE anything is sent), and a growing,
# capped, jittered wait that honours Retry-After - never a tight retry.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-network-relay-backpressure.lua" "$BIN" --db "$DB.network-relay-backpressure" | grep 'network relay backpressure ok'
# A rendezvous OUTAGE must not turn an already-bound operator into a stranger (19/11: the work node
# answered no relayed call for the length of the drop, because every call's admission asked the registry
# twice and "unknown" refused). A POSITIVE admission is remembered with its time and stands through a
# LINK failure inside a window; anything the registry ANSWERS still wins (revoked, removed, expired
# refuse at once), and a caller never admitted before is refused as before - a new binding can never be
# created against an unreachable registry.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-network-binding-outage.lua" "$BIN" --db "$DB.network-binding-outage" | grep 'network binding outage ok'
# The NODE's half of a relay outage, at UNIT level - not an end-to-end storm, and it no longer claims
# to be one. It drives the REAL binding tick (lua/core/binding.lua M.tick) and the REAL caller
# (lua/core/nodes.lua remote_call) against a relay the row owns: through a 60 s outage the node KEEPS
# TRYING to poll on every second (attempts are counted, not successes: before the fix a failed
# /register returned before the poll, the 19/11 deadlock), it re-attaches with no restart, and a caller
# then holds the node's verified answer. The END-TO-END storm - real nodes, a real cut, and the relay
# redesign it needs - moved to the fabric-transport mission.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-network-outage-tick.lua" "$BIN" --db "$DB.network-outage-tick" | grep 'network outage tick ok'
# A route must refuse a model it cannot serve before the first provider request - and only that.
# A child with `gpt-6-luna` on the opencode-go route failed in 0.67s with zero tool calls on the
# edge's `Model does not support this protocol`, and 26 child runs of `deepseek-v4.1-flash` died
# on Pi's catalogue. The first version of this check refused ids a route served, by deciding
# from a picker list, so this test ships a catalogue fixture and asserts the
# floor as well: an id the catalogue never mentions stays allowed. No network: HTTP is a counter.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-model-route-servability.lua" "$BIN" --db "$DB.model-route" | grep 'model route servability ok'
# The OTHER well-known argument names (`old_string`/`new_string`, `file_path`) are the same request as
# this node's own, they go through the same checks afterwards, and a call that sends both spellings is
# refused by name. A model trained on another harness writes them first, and the refusal used to arrive
# only after the round was spent (change/edit-accepts-common-names, a turn note of 22/11).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-edit-aliases.lua" "$BIN" --db "$DB.edit-aliases" | grep 'edit aliases ok'
# THE GRAPH IS OFF BY DEFAULT (docs/GRAPH.md, 23/11), and this is the row that holds the default: with no
# policy file the graph tool is not in the catalogue, a by-name call is refused as dormant, a write sends no
# hint and no store appears; with "graph": true it is back. It runs with nothing set on purpose - the rows
# below switch the feature on in their own home (scripts/lib/test-graph-on.lua) because they exercise it.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-dormant.lua" "$BIN" --db "$DB.graph-dormant" | grep 'graph dormant ok'
# The deploy's component proof (Fable's steer, 24/11), held against every way it can lie: it passes with the
# graph dormant AND with it enabled (it depends on no optional feature), it fails when the staged component's
# bytes are not its pin, and the dormant graph's refusal is BY NAME. Also proves graph.wasm's own answers when
# a node uses it, which is the coverage that left the deploy with the steer.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-deploy-component-proof.lua" "$BIN" --db "$DB.deploy-component-proof" | grep 'deploy component proof ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-tool.lua" "$BIN" --db "$DB.graph-tool" | grep 'graph tool ok'
# TWO ROOTS NEVER SHARE ONE GRAPH STORE (_queue/graph-one-store-per-root.md, closed 28/11): the property
# is two library tests, and this row fails if either is renamed, deleted or goes red - the cargo gate
# alone would stay green through a deletion, which is the hole this names.
gate_run bash scripts/test-graph-one-store-per-root.sh 2>&1 | grep 'graph one-store-per-root ok'

WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-freshness.lua" "$BIN" --db "$DB.graph-freshness" | grep 'graph freshness ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-workspace.lua" "$BIN" --db "$DB.graph-workspace" | grep 'graph workspace ok'
# Focused automatic indexing / explicit projection contracts; no inference or Engine jobs.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-tool-call-projection.lua" "$BIN" --db "$DB.tool-call-projection" | grep 'tool-call projection ok'
WA_GRAPH_WATCH=0 WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-automatic.lua" "$BIN" --db "$DB.graph-automatic" | grep 'graph automatic native ok'
WA_GRAPH_WATCH=1 WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-watch.lua" "$BIN" --db "$DB.graph-watch" | grep 'graph external watch ok'
WA_GRAPH_PARSE_TIMEOUT_MS=invalid WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-graph-index-failure.lua" "$BIN" --db "$DB.graph-index-failure" | grep 'graph failed index ok'
# Offline accounting must run even when UI tests are explicitly skipped.
gate_run node scripts/test-token-audit.cjs
WA_BIN="$BIN" node scripts/test-efficiency.cjs
# Batching now goes through wa:codemode, not the retired *_many tools. The gate's
# binaries may have no embedded QuickJS assets. Scope the prepared bytes and the
# component built from this tree to these three rows, never the other core tests.
BATCH_COMPONENTS="$GATE_HOME/components-batch"
WA_COMPONENTS_DIR="$BATCH_COMPONENTS" bash scripts/build-components.sh codemode >&2 </dev/null
BATCH_ASSETS="$(. scripts/lib/build-requirements.sh; wa_codemode_assets_dir "$PWD")"
if command -v cygpath >/dev/null 2>&1; then
  BATCH_COMPONENTS="$(cygpath -w "$BATCH_COMPONENTS")"
  BATCH_ASSETS="$(cygpath -w "$BATCH_ASSETS")"
fi
BATCH_ENV=(env WA_COMPONENTS_DIR="$BATCH_COMPONENTS" WASM_AGENT_CODEMODE_ASSETS="$BATCH_ASSETS" WA_BATCH_REQUIRE_WIT=1)
"${BATCH_ENV[@]}" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-retire-many.lua" "$BIN" --db "$DB.batch-tools" | grep 'retire-many: WIT batch ok'
MCP_NODE="$(command -v node)"
if command -v cygpath >/dev/null 2>&1; then MCP_NODE="$(cygpath -m "$MCP_NODE")"; fi
MCP_TEST_SOURCE="$WASM_AGENT_LUA_ROOT" WA_NODE="$MCP_NODE" WA_MCP_SCRIPT_DIR="$WASM_AGENT_LUA_ROOT/scripts" \
  WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-mcp.lua" "$BIN" --db "$DB.mcp" | grep 'mcp native ok'
MCP_TEST_SOURCE="$WASM_AGENT_LUA_ROOT" WA_NODE="$MCP_NODE" WA_MCP_SCRIPT_DIR="$WASM_AGENT_LUA_ROOT/scripts" \
  WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-mcp-supervisor.lua" "$BIN" --db "$DB.mcp-supervisor" | grep 'test-mcp-supervisor: '
# A connector's stdio child is a process with a life (mission connector-supervisor): killing it mid-chat
# costs ONE call - the session is replaced inside that call and a call that was provably never submitted is
# retried once, in place - and /mcp says which state it went through. Before this row, the first read after
# a kill answered mcp_session_unavailable and so did every later one.
# A connector that names a vault entry is approved by the OPERATOR, and the approval is a digest over
# every file its launch can run (docs/VAULT.md, rounds 5-6): the request file the child reads, the
# interpreter the values are put in, every argument resolved from the connector's own directory, and
# what those files run in turn. Four rows, each in its own scratch home - they WRITE under paths.data()
# (runtime stubs, connector scripts) and each refuses to run outside a scratch WASM_AGENT_HOME rather
# than write into a live node's. They were in the tree and in nobody's gate until round 6.
MCP_VAULT_HOME="$(mktemp -d)"
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-mcp-vault-approval.lua" WASM_AGENT_HOME="$MCP_VAULT_HOME" \
  "$BIN" --db "$MCP_VAULT_HOME/ledger.db" | grep 'mcp vault approval ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-secret-guard.lua" WASM_AGENT_HOME="$MCP_VAULT_HOME" \
  "$BIN" --db "$MCP_VAULT_HOME/guard.db" | grep 'secret guard ok'
# 23/11: the checkout's own scripts/ was a secret root, so on a node whose WASM_AGENT_LUA_ROOT names the
# checkout every agent tool refused the repo's own tests, benches and probes (scripts/main-health.sh,
# scripts/lib/speed-stats.lua, scripts/speed/probe_common.py). It is now the tree the agent works in, and
# what an approval covers there - the connector runtime, lua/core/mcp.lua M.RUNTIME - is refused BY NAME.
# The row runs with the gate's own WASM_AGENT_LUA_ROOT, so it proves the shape a tree node has.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-secret-guard-tree.lua" WASM_AGENT_HOME="$MCP_VAULT_HOME" \
  "$BIN" --db "$MCP_VAULT_HOME/guard-tree.db" | grep 'secret guard tree ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-mcp-request-shape.lua" WASM_AGENT_HOME="$MCP_VAULT_HOME" \
  "$BIN" --db "$MCP_VAULT_HOME/shape.db" | grep 'mcp request shape ok'
# The Rust half of the same contract (round 8): the allow-list, the --native voucher and the file-kind
# classifier were only ever run by hand, so 483 lines of the kernel's judgement were in NO gate row - the
# Lua row above proves the console's answer, never the bytes the launch is judged by. Both modules named.
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities vault_approval_tests
gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities classify_magic_tests
# A peer's share writes scripts, so the row makes its own scratch script directory under that home:
# pointed at the checkout, it wrote mcp-shared-fixture.mjs into scripts/ and approved a file it did not
# own (measured 20/11, which is why it was not a gate row before).
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-mcp-share.lua" WASM_AGENT_HOME="$MCP_VAULT_HOME" \
  "$BIN" --db "$MCP_VAULT_HOME/share.db" | grep 'mcp share ok'
rm -rf "$MCP_VAULT_HOME"
# Component MCP transport (docs/COMPONENTS.md): the mcp-echo fixture when a wasm32-wasip2 toolchain is
# here; without one the definition/refusal checks still run and the script says what it skipped.
COMPONENTS_PROOF="$WASM_AGENT_HOME/components-proof"
# Same reason as above: the component workspaces build into their own `target/`, which is what
# `build-components.sh` reads.
# `svc-echo` (wa:kernel@0.2) and `svc-echo-v1` (wa:kernel@0.1) are what the service registry block
# below drives, so both are installed here beside the MCP components.
env -u CARGO_TARGET_DIR WA_COMPONENTS_DIR="$COMPONENTS_PROOF" bash scripts/build-components.sh mcp-echo mcp-whatsapp svc-echo svc-echo-v1 >/dev/null 2>&1 \
  || echo "note: mcp-echo component not built (no wasm32-wasip2 toolchain?); component runtime checks skipped"
WA_COMPONENTS_DIR="$COMPONENTS_PROOF" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-mcp-component.lua" "$BIN" --db "$DB.component" | grep 'component checks:'
WA_COMPONENTS_DIR="$COMPONENTS_PROOF" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-service-component.lua" "$BIN" --db "$DB.service" | grep 'service checks:'
# The same governance at the runner (docs/GRANT-POLICY.md, "How the host wires it"): with a policy
# file that rules net.dial/http.request and says nothing about kv.write, a running service's write is
# refused `no_policy` - on wa:kernel@0.1 and on @0.2 - while the manifest grant still refuses an
# ungranted address first, and the refusal shows up in host.policy_status with no target text. The
# unit tests prove the decision; this proves the wiring in a real service, which is what a deploy
# changes. Its own home: the policy layer loads once per process, so a home that already answered a
# policy question would never see the file this script writes. Its own copy of the two fixtures,
# because the component directory is where `<name>.service.log` lives and the block above already
# wrote one - a log this script has to read from its own start, not from someone else's.
GOVERNANCE_SERVICE_HOME="$WASM_AGENT_HOME/governance-service"
GOVERNANCE_SERVICE_COMPONENTS="$GOVERNANCE_SERVICE_HOME/components"
rm -rf "$GOVERNANCE_SERVICE_HOME"; mkdir -p "$GOVERNANCE_SERVICE_COMPONENTS"
for f in svc-echo svc-echo-v1; do
  for ext in wasm wasm.sha256 json; do
    [ -f "$COMPONENTS_PROOF/$f.$ext" ] && cp "$COMPONENTS_PROOF/$f.$ext" "$GOVERNANCE_SERVICE_COMPONENTS/" || true
  done
done
WASM_AGENT_HOME="$GOVERNANCE_SERVICE_HOME" WA_COMPONENTS_DIR="$GOVERNANCE_SERVICE_COMPONENTS" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-node-governance-service.lua" "$BIN" --db "$DB.governance-service" | grep 'node governance service checks:'
# p2c: what a component gets through its manifest, proven in a running service component.
#   * `wa:queue` over rust/wa-queue: produce -> consume -> done, one dedupe key for two enqueues, the
#     progress stream, the admin counts, and a queue outside the granted namespaces refused;
#   * `wa:bus` over rust/wa-bus: publish -> subscribe on its own topic with the host-set `source`, and
#     a topic outside its grant refused (revocation on stop is `services::stop`, unit-tested);
#   * the transactional state install (docs/STATE.md): a v1 namespace, then a manifest declaring
#     `state_version: 2` migrated on a snapshot copy and swapped in before the guest starts - the
#     guest reads the v2 shape with the old value - and a version with no step in the host's registry
#     refused, with the old state and version intact and nothing started.
# The fixture is built into its own component directory and the block starts from an empty one: the
# log lines and the `.state` directory it reads must come from this run, not from another block's.
QUEUE_BUS_HOME="$WASM_AGENT_HOME/queue-bus-state"
QUEUE_BUS_COMPONENTS="$QUEUE_BUS_HOME/components"
rm -rf "$QUEUE_BUS_HOME"; mkdir -p "$QUEUE_BUS_COMPONENTS"
env -u CARGO_TARGET_DIR WA_COMPONENTS_DIR="$QUEUE_BUS_COMPONENTS" bash scripts/build-components.sh svc-queue-echo >/dev/null 2>&1   || echo "note: svc-queue-echo was not built (no wasm32-wasip2 toolchain?); the queue/bus/state runtime checks are skipped"
WASM_AGENT_HOME="$QUEUE_BUS_HOME" WA_COMPONENTS_DIR="$QUEUE_BUS_COMPONENTS" WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-queue-bus-state.lua" "$BIN" --db "$DB.queue-bus-state" | grep 'queue, bus and state checks:'
# A2.1 (docs/KERNEL.md): the same scripts with the Lua core inside the agent-core component, every
# host.* crossing wa:kernel/host.call. Guarded: building agent-core needs wasi-sdk (WASI_SDK); without
# it this says so and the native runs above stand.
# Own home: the scripts leave fixtures under it that a second run must not find.
if AGENT_CORE="$(env -u CARGO_TARGET_DIR bash scripts/build-agent-core.sh 2>/dev/null)"; then
  CORE_HOME="$WASM_AGENT_HOME/core-component"; rm -rf "$CORE_HOME"; mkdir -p "$CORE_HOME"
  WASM_AGENT_HOME="$CORE_HOME" WA_COMPONENTS_DIR="$COMPONENTS_PROOF" "$BIN" --db "$DB.core-component" --core-component "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-mcp-component.lua" | grep 'component checks:'
  WASM_AGENT_HOME="$CORE_HOME" WA_COMPONENTS_DIR="$COMPONENTS_PROOF" "$BIN" --db "$DB.core-service" --core-component "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-service-component.lua" | grep 'service checks:'
  WASM_AGENT_HOME="$CORE_HOME" "${BATCH_ENV[@]}" "$BIN" --db "$DB.core-batch-tools" --core-component "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-retire-many.lua" | grep 'retire-many: WIT batch ok'
  WASM_AGENT_HOME="$CORE_HOME" "$BIN" --db "$DB.core-tool-cues" --core-component "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-tool-cues.lua" | grep 'tool cues ok'
  # A2.3 (docs/KERNEL.md): the same guest through the *instance pool* - one compiled component on a
  # pooling allocator, one instance per concurrent caller, acquire -> run -> release - answers exactly
  # what the one-shot component run above answered. `wa-core-pool-bench` is the pool's caller outside
  # the binary (rust/wa-core-pool-bench); the workspace build above produces it beside `wa`. Two
  # proofs: the four scripts' own ok-lines, and a byte comparison of the whole output for the fast one
  # (tool cues). The batch row must finish through WIT on each core, not fall back.
  POOL_BIN="rust/target/release/wa-core-pool-bench"
  [ ! -f "$POOL_BIN.exe" ] || POOL_BIN="$POOL_BIN.exe"
  if [ -x "$POOL_BIN" ] || [ -f "$POOL_BIN.exe" ]; then
    WASM_AGENT_HOME="$CORE_HOME" WA_COMPONENTS_DIR="$COMPONENTS_PROOF" WA_AGENT_DB="$DB.core-pool-mcp" "$POOL_BIN" gate "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-mcp-component.lua" 2>/dev/null | grep 'component checks:'
    WASM_AGENT_HOME="$CORE_HOME" WA_COMPONENTS_DIR="$COMPONENTS_PROOF" WA_AGENT_DB="$DB.core-pool-service" "$POOL_BIN" gate "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-service-component.lua" 2>/dev/null | grep 'service checks:'
    WASM_AGENT_HOME="$CORE_HOME" WA_AGENT_DB="$DB.core-pool-batch-tools" "${BATCH_ENV[@]}" "$POOL_BIN" gate "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-retire-many.lua" 2>/dev/null | grep 'retire-many: WIT batch ok'
    WASM_AGENT_HOME="$CORE_HOME" WA_AGENT_DB="$DB.core-pool-tool-cues" "$POOL_BIN" gate "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-tool-cues.lua" 2>/dev/null | grep 'tool cues ok'
    diff <(WASM_AGENT_HOME="$CORE_HOME" "$BIN" --db "$DB.core-pool-component-tool-cues" --core-component "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-tool-cues.lua") \
         <(WASM_AGENT_HOME="$CORE_HOME" WA_AGENT_DB="$DB.core-pool-pooled-tool-cues" "$POOL_BIN" gate "$AGENT_CORE" "$WASM_AGENT_LUA_ROOT/scripts/test-tool-cues.lua" 2>/dev/null)
    # Four callers holding four leases at once: each runs on an instance no other caller has used, which
    # is the promise `serve`, the subagent supervisor and the node threads need from a pool.
    WASM_AGENT_HOME="$CORE_HOME" WA_AGENT_DB="$DB.core-pool-concurrency" "$POOL_BIN" concurrency "$AGENT_CORE" 4 "$WASM_AGENT_LUA_ROOT/benchmarks/agent-core-pool/fixtures/parallel.lua" | grep 'pool concurrency ok'
  else
    echo "note: wa-core-pool-bench not built; the pooled agent-core checks are skipped"
  fi
  # A2.2: the streaming and console capabilities that v1 refused - `host.http_sse` (a Lua callback,
  # now driven by the guest over the kernel's stream handle), table arguments, and the console's
  # output capabilities - give the *same* answers native and inside the component. The harness starts
  # a local SSE stub (no internet), runs scripts/fixtures/core-component-streams.lua both ways and fails
  # when the two outputs differ.
  WA_BIN="$BIN" AGENT_CORE="$AGENT_CORE" gate_run node scripts/test-core-component-streams.mjs
  # A2.4: serve, its node threads and the subagent runtime on the component core (docs/KERNEL.md,
  # "A2.4"). Three proofs, all local (a stub model on loopback, no provider, no internet):
  #   * the *parity* of the Lua test set - every self-contained scripts/test-*.lua the fast path runs,
  #     once natively and once inside the guest, with the two outputs diffed (uuids, timings, the
  #     scratch path and chunk names normalized; everything else byte for byte);
  #   * the serve smoke - three turns, one UserPromptSubmit hook, one subagent and one self-wake on
  #     both cores, with the replies, the subagent's terminal state and result, the hook's payloads and
  #     the [self-wake] turn compared;
  #   * the measurement - turn and read latency and the serve process's resident memory, printed so a
  #     regression is visible in the gate's own log (no threshold: the numbers are the record).
  WA_BIN="$BIN" AGENT_CORE="$AGENT_CORE" gate_run bash scripts/test-core-parity.sh --jobs 4
  WA_BIN="$BIN" AGENT_CORE="$AGENT_CORE" gate_run bash scripts/test-serve-core-component.sh
  WA_BIN="$BIN" AGENT_CORE="$AGENT_CORE" bash scripts/bench-serve-core-component.sh | tail -4
else
  echo "note: agent-core not built (no wasi-sdk); core-component checks skipped"
fi
gate_run node --test --test-reporter=tap scripts/test-mcp.mjs scripts/test-mcp-session.mjs scripts/test-mcp-request-seal.mjs scripts/test-web.mjs scripts/test-mcp-runtime-closure.mjs scripts/test-whatsapp-connector-http.mjs scripts/test-whatsapp-transcript-watchdog.mjs
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-envelope.lua" "$BIN" --db "$DB.envelope" | grep 'envelope ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-search-miss-cli.lua" "$BIN" --db "$DB.search-miss-cli" | grep 'search miss cli ok'
MCP_RECOVERY_BIN="$BIN"
if command -v cygpath >/dev/null 2>&1; then MCP_RECOVERY_BIN="$(cygpath -m "$BIN")"; fi
gate_run node scripts/test-mcp-recovery.cjs "$MCP_RECOVERY_BIN" "$WASM_AGENT_HOME/mcp-recovery-proof"
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-patch-audit.lua" "$BIN" --db "$DB.patch-audit" | grep 'patch audit ok'
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-patch-audit-agent.lua" "$BIN" --db "$DB.patch-audit-agent" | grep 'patch audit agent ok'
# A module is one directory under `modules/`, so the route has to list what is on disk and a node
# with no modules has to be a normal state rather than an error. The harness pins that behaviour -
# off, on, granted, absent, path escapes, 404s - and the removal proof next to it deletes the
# directory and asserts the claim the design exists for: no file outside `modules/<id>/` names the
# module, before or after the deletion, so removing it needs no edit anywhere else.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-modules.lua" \
  WASM_AGENT_MODULES_DIR="$WASM_AGENT_LUA_ROOT/modules" "$BIN" --db "$DB.modules" | grep 'module route ok'
WA_BIN="$BIN" bash scripts/test-modules-removal.sh
# The same route over real HTTP, against scratch nodes. The Lua harness above pins the route's
# behaviour *inside* the interpreter; this is the only check that would notice the route not being
# registered or loaded at all, which is a 500/404 with every other check green.
WA_BIN="$BIN" bash scripts/test-modules-route.sh
# Two real `wa` processes on loopback (a local rendezvous, the producing node, an `stt_worker` node)
# with a fake recognizer: a note decoded by the other node, a node killed mid-job and the producer's
# own worker finishing it, a stale note refused and never decoded. It skips (77) when no node binary
# or python is available, and reports the skip as a skip.
stt_two_nodes=0
WA_BIN="$BIN" bash scripts/test-stt-two-nodes.sh || stt_two_nodes=$?
if [ "$stt_two_nodes" = "77" ]; then
  echo "SKIP: the two-node speech queue proof (no node binary or no python3)"
  SKIPPED=$((SKIPPED + 1))
else
  # 0 is the verdict the script prints; anything else is a failure of the gate, not a skip.
  [ "$stt_two_nodes" = "0" ] || exit "$stt_two_nodes"
fi
# Real projector, isolated home, exact artifact recovery. No paid model or ignored A/B switch.
# A federated connector READ between two real nodes on one machine (24/11). The master runs a peer's
# connector as `peer_<node>__<tool>`; the call crosses the signed peer call, arrives in the peer's outbound
# relay lane, and there the node starts a persistent MCP read session as a supervised operation. Three
# processes (a scratch rendezvous, the caller, an enrolled peer), two scratch homes, its own ports, no
# model, no vault, no live fleet. It exists because the failure lives BETWEEN processes: the relay lane
# makes the request the thread's runtime owner (`relay:<rid>`), Lua names an owner of its own, and the
# operation manager compares them. Measured before 138f621d: every pair (main->main, main->v0.1.1,
# v0.1.1->v0.1.1) answered `mcp_session_startup_failed` / `operation_not_yours` and left a 3600 s read
# session parked on the peer, while the same read on the peer itself answered ok.
gate_run node scripts/test-federated-connector-read.mjs "$BIN"
WA_BIN="$BIN" bash scripts/bench-tool-budget.sh
WA_BIN="$BIN" bash scripts/bench-tool-tail.sh
# Which conversation a turn lands in. The name a client sends is the only thing that
# lets a window start a thread or return to one: before this, `agent_for` always passed
# nil, so every turn from every window landed in the newest open session and that one
# thread grew without end. The *refusal* is asserted here too - the name is obeyed now,
# so a guest naming a master's thread must be refused rather than quietly served it.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-thread-selection.lua" "$BIN" --db "$DB.thread" | grep 'thread selection ok'
# Role gating: a guest must never see master tools, and a session must resolve
# to its own user. A regression here silently runs guests as master, which is
# exactly what happened when the session header stopped reaching dispatch.
cat > "$DB.gating.lua" <<'LUA'
local users = dofile("lua/core/users.lua")
local tools = dofile("lua/core/tools.lua")
local guest, master = tools.all("guest"), tools.all("master")
local seen = {}
for _, tool in ipairs(guest) do seen[tool["function"].name] = true end
for _, forbidden in ipairs({
  "bash", "write", "edit", "client", "shell", "remote",
  "spell_save", "session_debug", "session_fixture", "forget",
}) do
  assert(not seen[forbidden], "guest must not see " .. forbidden)
end
assert(#guest > 0 and #guest < #master, "guest gating looks wrong")
local session, user = users.login("guest")
assert(user and user.role == "guest", "login must return the guest role")
assert(users.current(session).id == "guest", "a valid session must resolve to its own user")

-- Role-scoped instructions. A guest must be given its own file and must never
-- fall back to the operator's: the operator file names internal paths and the
-- deploy shape, and a guest can ask the model to repeat its context.
local agent = dofile("lua/core/agent.lua")
local operator, operator_path = agent.agents_md("master")
local guest_md, guest_path = agent.agents_md("guest")
assert(operator and operator_path:match("AGENTS%.md$"), "master must read AGENTS.md")
assert(guest_md and guest_path:match("AGENTS%.guest%.md$"), "guest must read AGENTS.guest.md")
assert(guest_md ~= operator, "guest must not receive the operator instructions")
for _, leak in ipairs({ "openclaw", "git@github", "WORKSPACE", "cargo" }) do
  assert(not guest_md:lower():find(leak:lower(), 1, true),
    "guest instructions must not mention " .. leak)
end
print("gating ok")
LUA
WA_SCRIPT="$DB.gating.lua" "$BIN" --db "$DB" | grep "gating ok"
rm -f "$DB.gating.lua"
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-model-configuration-preview.lua" "$BIN" --db "$DB.preview" | grep 'model request preview ok'

# Every embedded Lua module must at least compile. Without this a typo in a
# file the test does not exercise (the chat REPL, a spell helper) ships and only
# fails at runtime in front of a user.
cat > "$DB.syntax.lua" <<'LUA'
local bad = 0
for path, source in pairs(EMBEDDED) do
  -- EMBEDDED also carries the SQL schema; only Lua can be compiled.
  if path:sub(-4) == ".lua" then
    local chunk, err = load(source, "@" .. path)
    if not chunk then
      bad = bad + 1
      print("  " .. path .. ": " .. tostring(err))
    end
  end
end
assert(bad == 0, bad .. " lua module(s) failed to compile")
print("lua syntax ok")
LUA
WA_SCRIPT="$DB.syntax.lua" "$BIN" --db "$DB" | grep "lua syntax ok"
rm -f "$DB.syntax.lua"

# A turn killed between recording its tool call and its result would otherwise
# make every later turn in that session fail with a provider 400 - a bricked
# thread. Build such a transcript on purpose and assert the context is repaired.
cat > "$DB.repair.lua" <<'LUA'
local memory = dofile("lua/core/memory.lua")
local agentlib = dofile("lua/core/agent.lua")
memory.setup()
local sid = memory.start_session("test", "repair", { user_id = "master", node_id = "", title = "repair" })
local call = { id = "call_1", type = "function", ["function"] = { name = "bash", arguments = "{}" } }
memory.append_turn(sid, { role = "user", content = "do it" })
memory.append_turn(sid, { role = "assistant", content = "", tool_calls = { call } })
-- no tool result follows: the turn died here
memory.append_turn(sid, { role = "user", content = "are you there?" })

local bot = agentlib.new(sid, function() end, "master", "master", "")
local messages = bot:build_context()
local calls, orphans = 0, 0
for _, m in ipairs(messages) do
  if m.role == "assistant" and m.tool_calls then calls = calls + 1 end
  if m.role == "tool" then orphans = orphans + 1 end
end
assert(calls == 0, "an unanswered tool call must not be sent (found " .. calls .. ")")
assert(orphans == 0, "an orphan tool result must not be sent (found " .. orphans .. ")")
assert(bot.repaired and bot.repaired > 0, "the repair must be recorded, not silent")

-- Positive control: a *complete* exchange must survive intact. Without this the
-- assertions above would also pass if the builder simply dropped every call.
local sid2 = memory.start_session("test", "repair", { user_id = "master", node_id = "", title = "repair" })
local call2 = { id = "call_2", type = "function", ["function"] = { name = "bash", arguments = "{}" } }
memory.append_turn(sid2, { role = "user", content = "do it" })
memory.append_turn(sid2, { role = "assistant", content = "", tool_calls = { call2 } })
memory.append_turn(sid2, { role = "tool", content = '{"stdout":"hi"}', tool_call_id = "call_2", tool_name = "bash" })
memory.append_turn(sid2, { role = "assistant", content = "done" })
local good = agentlib.new(sid2, function() end, "master", "master", "")
local kept_calls, kept_results = 0, 0
for _, m in ipairs(good:build_context()) do
  if m.role == "assistant" and m.tool_calls then kept_calls = kept_calls + 1 end
  if m.role == "tool" then kept_results = kept_results + 1 end
end
assert(kept_calls == 1, "a complete exchange must keep its call (found " .. kept_calls .. ")")
assert(kept_results == 1, "a complete exchange must keep its result (found " .. kept_results .. ")")
assert(not good.repaired, "a complete exchange must not be reported as repaired")
print("repair ok")
LUA
WA_SCRIPT="$DB.repair.lua" "$BIN" --db "$DB" | grep "repair ok"
rm -f "$DB.repair.lua"

# The transcript is ordered by arrival; the provider demands that a tool result follow its
# call immediately. A session whose stored rows were out of order answered every new turn
# with a 400 - "An assistant message with 'tool_calls' must be followed by tool messages
# responding to each 'tool_call_id'" - while the running turn's own rounds kept working,
# because only the round-1 rebuild sends the stored order. Each shape from that incident is
# in the file, with a healthy transcript as the control.
WA_SCRIPT=scripts/test-tool-adjacency.lua "$BIN" --db "$DB" | grep "tool adjacency ok"

# Secret redaction is a security boundary, so it gets a unit test with fake
# secrets: a value that survives redaction must fail the build, not reach a log.
cat > "$DB.redact.lua" <<'LUA'
local redact = dofile("lua/core/redact.lua")
local fake = "sk-FAKEtest1234567890abcdef"
local cases = {
  "OPENAI_API_KEY=" .. fake,
  "ANTHROPIC_API_KEY: " .. fake,
  "OPENROUTER_API_KEY='" .. fake .. "'",
  '{"opencode-go":{"type":"api_key","key":"' .. fake .. '"}}',
  "Authorization: Bearer " .. fake,
  "curl -H 'Authorization: Bearer " .. fake .. "' https://example.invalid",
  "WASM_AGENT_LLM_API_KEY=" .. fake .. " GITHUB_TOKEN=" .. fake,
  "ghp_FAKEgithubtoken1234567890",
  "nothing secret here",
}
for _, case in ipairs(cases) do
  local out = redact.text(case)
  assert(not out:find(fake, 1, true), "redaction leaked a secret: " .. out)
end
-- Masking must stay useful: which key, not what key. Plain find, not a
-- pattern: in Lua patterns '-' after a letter is a quantifier, so 'sk-%.%.%.'
-- silently never matches.
local masked = redact.text("OPENAI_API_KEY=" .. fake)
assert(masked:find("sk-...", 1, true) ~= nil, "expected a sk-...xxxx mask, got " .. masked)
assert(masked:find(fake:sub(-4), 1, true) ~= nil, "the mask should keep the last four")
-- Idempotent: redacting twice changes nothing.
assert(redact.text(masked) == masked, "redaction must be stable")
print("redact ok")
LUA
WA_SCRIPT="$DB.redact.lua" "$BIN" --db "$DB" | grep "redact ok"
rm -f "$DB.redact.lua"
# The node's own secret must not reach the transcript through a tool result. Measured on the
# live ledger: a bash call dumped the config file and its API key was stored and journalled.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-redact-secrets.lua" "$BIN" --db "$DB.redact-secrets" | grep 'redact secrets ok'
# A redaction always leaves its `secret_redacted` record, even when the ledger refuses the write
# (change/secret-event-never-lost: the row above went red on 2104a4d8 because telemetry DROPS a record
# the ledger refuses, and nothing retried it). This row injects the host's own refusal and requires the
# record in the ledger, the refusal reported as not-recorded, and the kept record written on a flush.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-secret-audit.lua" WA_BIN="$BIN" "$BIN" --db "$DB.secret-audit" | grep 'secret audit ok'

# Session selection: a new thread is the default, --continue finds the latest,
# --session must reject an unknown id instead of silently starting a new thread.
cat > "$DB.sessions.lua" <<'LUA'
local memory = dofile("lua/core/memory.lua")
memory.setup()
local first = memory.start_session("", "chat", { user_id = "master", node_id = "", title = "one" })
local second = memory.start_session("", "chat", { user_id = "master", node_id = "", title = "two" })
assert(memory.session(first) and memory.session(second), "sessions must be readable")
local latest = memory.latest_session("master", "")
assert(latest and latest.id == second, "latest_session must return the newest thread")
assert(memory.session(second).id ~= first, "ids must differ")
assert(memory.session("no-such-session") == nil, "an unknown session must resolve to nil")
-- A finished session is still continuable: the process ends a session on exit,
-- so filtering to open ones would mean --continue never finds anything.
memory.finish_session(second)
local after = memory.latest_session("master", "")
assert(after and after.id == second, "a finished session must still be the latest")
-- Memory is independent of conversational history.
memory.remember("session test fact", "global", {})
local sid = memory.start_session("", "chat", { user_id = "master", node_id = "", title = "three" })
assert(#memory.session_messages(sid, {}) == 0, "a new session must start empty")
assert(#memory.recall("session test fact", 5) > 0, "memory must not depend on the session")
print("sessions ok")
LUA
gate_phase_begin sessions
WA_SCRIPT="$DB.sessions.lua" "$BIN" --db "$DB" | grep "sessions ok"
# The ledger's order under concurrent writers: several processes appending to one session at once. A
# single-process test cannot catch a `MAX(seq)+1` race. The check is mutation-tested: removing the
# transaction in `append_turn` makes it fail with a duplicate seq.
WA_BIN="$BIN" bash scripts/test-append-race.sh | grep "append race ok"
rm -f "$DB.sessions.lua"
# The node database has several writers, and telemetry is the one write path that must never be able to
# fail a run: two runs tonight died on `lua/core/telemetry.lua:12: database is locked`, a child's run
# mid-edit and then the coordinator's message to that session. The contention here is real - a second OS
# process holds the database's write lock inside an open transaction before the subject starts - but the
# fixture owns its database and its home, and needs no model, no network, no port and no build, so it
# belongs in this gate rather than on the on-demand suite. Both halves of the retry budget are asserted,
# because either one alone is passable by the wrong code: with one attempt the record is lost *visibly*
# and the run survives, and with the lock released inside the budget the record is stored (a longer wait
# for death would satisfy the first half). Its output is retained rather than piped, so a failure here
# names this file instead of leaving one line with no author - the same reason the concurrency fixture
# below keeps its log.
WA_BIN="$BIN" bash scripts/test-telemetry-lock.sh > "$DB.telemetry-lock.log" 2>&1 || {
  echo "the telemetry lock fixture failed; its output:"; tail -30 "$DB.telemetry-lock.log"; exit 1; }
grep "telemetry lock ok" "$DB.telemetry-lock.log"

# Session recovery. The contract - what an unfinished thread is, what is recorded
# and what the agent is told - lives in scripts/test-recovery.lua, because the
# Windows suite runs the same file and two copies would drift. What is asserted
# here is the surface a user actually touches and the Lua test cannot see: the
# CLI's own words, its exit codes, and that reading a report changes nothing.
WA_SCRIPT=scripts/test-recovery.lua "$BIN" --db "$DB" | grep "recovery ok"
# The turn's file changes: recorded by write/edit, carried by the ledger, and reversible.
# Three files because they fail for three different reasons - the record's own logic, the
# ledger round trip (which was broken: the column existed and the INSERT dropped it), and
# the route the UI's toggle calls.
WA_SCRIPT=scripts/test-changeset.lua "$BIN" --db "$DB" | grep "changeset ok"
WA_SCRIPT=scripts/test-changes-roundtrip.lua "$BIN" --db "$DB" | grep "changes round trip ok"
WA_SCRIPT=scripts/test-diff-route.lua "$BIN" --db "$DB" | grep "diff route ok"
# The window's `/efficiency_report` reads this route; the UI test stubs it, so the route itself
# is proved here against a real session - otherwise the window could render a fixture forever.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-efficiency-route.lua" "$BIN" --db "$DB.efficiency-route" | grep "efficiency route ok"

# An empty assistant message is not an answer. A reasoning model that spends its
# whole output budget thinking returns content "", a reasoning field, and
# finish_reason=length; the loop used to record that as a finished turn. The same
# file runs in the Windows suite, for the same reason the recovery one does.
# The node's name: derived from the worktree it runs in, and validated when someone sets it.
# This deliberately writes nothing - it only exercises the derivation and the refusals - so it
# cannot disturb the name of the node running it.
cat > "$DB.node-name.lua" <<'LUA'
local nodes = dofile("lua/core/nodes.lua")
local dir = nodes.worktree()
assert(type(dir) == "string" and dir ~= "", "the worktree directory must be derivable from the cwd")
assert(nodes.node_name() ~= "", "the node must have a name")
local rejected, why = nodes.set_name("no" .. string.char(10) .. "newlines")
assert(rejected == nil and why == "node_name_invalid",
  "a control character must be refused, got " .. tostring(rejected) .. " / " .. tostring(why))
local long, why2 = nodes.set_name(string.rep("x", 41))
assert(long == nil and why2 == "node_name_too_long",
  "a 41-character name must be refused, got " .. tostring(long) .. " / " .. tostring(why2))
assert(nodes.set_name("") == nil, "an empty name must be refused")
print("node name ok (" .. nodes.node_name() .. " in " .. dir .. ")")
LUA
WA_SCRIPT="$DB.node-name.lua" "$BIN" --db "$DB" | grep "node name ok"
rm -f "$DB.node-name.lua"
WA_SCRIPT=scripts/test-empty-reply.lua "$BIN" --db "$DB" | grep "empty reply ok"
WA_SCRIPT=scripts/test-thinking-block.lua "$BIN" --db "$DB" | grep "thinking block ok"
# The adapter contract (docs/AGENT-SEAT.md, principles 2 and 3): a recorded provider stream becomes one
# normalized message. Two providers' own shapes are replayed; no live call is made.
WA_SCRIPT=scripts/test-adapters.lua "$BIN" --db "$DB" | grep "adapters ok"
# The batching instruction (batch-spec.md): the same sentence in every place the model can read it,
# verbatim, pinned per place because three modules build those texts.
WA_SCRIPT=scripts/test-batching-instruction.lua "$BIN" --db "$DB" | grep "batching instruction ok"
# THE LEAK SAFETY NET (Victor 21/11: the net stays, the path it guarded does not): a call shape or a
# run block written as TEXT gets one named continue, and prose that merely mentions a tag is still an
# answer. One path, so no switch is set for this row - setting one is refused by name.
WA_SCRIPT=scripts/test-leak-net.lua "$BIN" --db "$DB" | grep "leak net ok"
# The run tool's raw blocks reach the script as the variables its description names, INCLUDING the
# object itself (a model wrote raw.patch and died with ReferenceError, 20/11 and 21/11): each row
# runs the code native_run builds in the real sandbox, because the defect is what JavaScript does
# with that code.
WA_SCRIPT=scripts/test-native-raw-vars.lua "$BIN" --db "$DB" | grep "native raw vars ok"
# ONE run path (Victor 21/11). The three things that keep it one: the switch is refused BY NAME for
# every value, an unmeasured provider is refused by name instead of moved to another path, a run block
# written as text is markup that runs nothing, and a thread frozen in a removed mode moves to the run
# tool with ONE note naming the mode - its earlier rows byte-identical and a thread already on this
# path paying no cache miss.
WA_SCRIPT=scripts/test-one-run-path.lua "$BIN" --db "$DB" | grep "one run path ok"
# The same refusal in a REAL process, which is how an operator meets it: a node that still exports the
# removed switch refuses the turn by name, sends no request, and exits non-zero rather than acting.
REFUSE_OUT=$(WASM_AGENT_RAW_CODE=only "$BIN" --db "$DB" chat --once "say ok" 2>&1) && REFUSE_STATUS=0 || REFUSE_STATUS=$?
if [ "$REFUSE_STATUS" = 0 ]; then echo "the removed switch did not refuse the run (exit 0)" >&2; exit 1; fi
case "$REFUSE_OUT" in
  *"run_switch_removed: WASM_AGENT_RAW_CODE=only is gone"*) : ;;
  *) echo "the refusal did not name the switch and its value: $REFUSE_OUT" >&2; exit 1 ;;
esac
# ONE guidance source: the run-tool sentence plus the batching sentence, never the codemode guidance,
# asserted on the prompt build_context really builds.
WA_SCRIPT=scripts/test-native-guidance.lua "$BIN" --db "$DB" | grep "native guidance ok"
# The provider door and the measurement behind it (review r1, item 5, restored): an all-fail profile decides
# nothing, a model id with a separator can be measured, and only a measured tool-call profile opens the door.
WA_SCRIPT=scripts/test-conform-profile.lua "$BIN" --db "$DB" | grep "conform profile ok"
# The FULL built system prompt and declared tool list, checked against goldens RECORDED ON the base:
# a thread that already runs this way keeps its bytes, so it keeps its cache.
WA_SCRIPT=scripts/test-prompt-golden.lua "$BIN" --db "$DB" | grep "prompt golden ok"

# Test the shipping registry, including missing/stale/invalid negative controls.
( export WA_EMBEDDED_SOURCE_ROOT="$WASM_AGENT_LUA_ROOT"; unset WASM_AGENT_LUA_ROOT
  WA_SCRIPT="$WA_EMBEDDED_SOURCE_ROOT/scripts/test-embedded-runtime.lua" "$BIN" --db "$DB" ) \
  | grep "embedded runtime regression ok"
# Which copy of the Lua a script run loaded has to be visible. With no WASM_AGENT_LUA_ROOT the
# `dofile` bootstrap resolves every module from the copy compiled into the binary, so a focused test
# whose subject is an edit under `lua/` can run green while never loading that edit: one worker lost
# a whole green run (28 checks) to the binary's own `update.lua`, and the only tell was a line
# number in a message. Real processes - the same fixture twice, and two unusable roots that must fail
# loudly instead of falling back.
WA_BIN="$BIN" node scripts/test-lua-root-notice.cjs
WA_BIN="$BIN" node scripts/test-json-parsing.cjs --embedded
WA_SCRIPT=scripts/test-recovery.lua "$BIN" --db "$DB" | grep "recovery ok"
cat > "$DB.seed.lua" <<'LUA'
-- Seed a thread cut off the way a killed process leaves it: a question, a decision
-- to run a tool, and no result. `question` seeds the other shape (nothing but an
-- unanswered question) - WA_SCRIPT runs before dispatch, so the extra word is free.
local memory = dofile("lua/core/memory.lua")
memory.setup()
local id = memory.start_session("", "chat", { user_id = "master", node_id = "", title = "seed" })
memory.append_turn(id, { role = "user", content = "count the scripts in scripts/" })
if args[1] ~= "question" then
  memory.append_turn(id, { role = "assistant", content = "Listing them now.", tool_calls = {
    { id = "seed1", type = "function", ["function"] = { name = "bash", arguments = '{"command":"ls scripts"}' } },
  } })
end
print(id)
LUA
SID="$(WA_SCRIPT="$DB.seed.lua" "$BIN" --db "$RDB")"
[ -n "$SID" ] || { echo "FAIL: the seed produced no session id" >&2; exit 1; }
"$BIN" --db "$RDB" sessions | grep -q "unfinished"
# The unfinished call is named: "unfinished" alone would send the reader into the
# transcript to find out what is missing.
"$BIN" --db "$RDB" sessions | grep -q "1 tool call(s) with no recorded result: bash"
"$BIN" --db "$RDB" resume | grep -q "waiting: 1 thread"
"$BIN" --db "$RDB" resume | grep -q "wa resume --session"
"$BIN" --db "$RDB" status | grep -q "unfinished at seq 2"
"$BIN" --db "$RDB" resume --session "$SID" | grep -q "no recorded result"
# An unknown session must be refused, not silently reported as fine.
if "$BIN" --db "$RDB" resume --session no-such-session >/dev/null 2>&1; then
  echo "FAIL: wa resume --session <unknown> must exit non-zero" >&2; exit 1
fi
# Reporting is read-only. A report that repairs what it prints cannot be used to
# check whether anything is wrong, and the repair would destroy the evidence.
"$BIN" --db "$RDB" resume | grep -q "waiting: 1 thread"
# The other shape: asked and never answered.
QSID="$(WA_SCRIPT="$DB.seed.lua" "$BIN" --db "$QDB" question)"
[ -n "$QSID" ] || { echo "FAIL: the question seed produced no session id" >&2; exit 1; }
"$BIN" --db "$QDB" resume | grep -q "unanswered question"
"$BIN" --db "$QDB" resume | grep -q "count the scripts"
"$BIN" --db "$QDB" status | grep -q "unfinished at seq 1"
rm -f "$DB.seed.lua"

# Reading a session is a window, and the window is the newest turns. The old shape
# returned the oldest 200 of a long thread while saying nothing, so a reader looking
# for the end of a run got its opening moves. The tool that shows a session to the
# model must also say what it dropped.
# Its own database: it seeds a few hundred turns, and sharing them would put this
# file's fixtures in front of the recovery assertions above.
WA_SCRIPT=scripts/test-memory-window.lua "$BIN" --db "$DB.window" | grep "memory window ok"

# A thread is named after its first message, once. The name is what makes a list of threads usable,
# and it must not drift as the conversation moves - a name that follows the conversation is a name
# you cannot search for.
WA_SCRIPT=scripts/test-session-title.lua "$BIN" --db "$DB.title" | grep "session title ok"
WASM_AGENT_KEYS_DIR="$DB.keys" WA_SCRIPT=scripts/test-vault-keys.lua "$BIN" --db "$DB.keys.db" | grep "vault keys ok"
# The vault's own upstream TLS (vault/wa_vault.py): Python honours SSL_CERT_FILE through OpenSSL's
# default verify paths but silently skips a file it cannot read, so the vault must say WHICH source it
# could not use. The test runs the real vault against a real TLS upstream presenting the scratch CA
# from rust/wa-tls/fixtures/scratch-tls: an https upstream is reached when the bundle names it, and a
# bundle that is missing, certificate-free or a directory that cannot be listed is a named refusal
# (vault_ca_unreadable / vault_ca_without_certificate) instead of a verify error dressed as an
# unreachable upstream. No binary, no node, no network beyond loopback.
gate_run python scripts/test-vault.py
# The vault's mcp entries (C2a of mission mcp-creation-is-boring): a connector's token stored at
# /login/mcp/<name>, bound to its upstream, and set by the vault on /mcp/<name>/... (GET, POST, DELETE).
# A random canary token, never printed; it must reach the stub upstream and nothing else - no vault
# answer, log or vault.json. Loopback only, random ports, its own temp WA_VAULT_DATA.
gate_run python scripts/test-vault-mcp-route.py
WASM_AGENT_KEYS_DIR="$DB.bash-keys" WA_SCRIPT=scripts/test-cli-bash-restart.lua "$BIN" --db "$DB.bash.db" | grep "cli bash restart ok"
WA_SCRIPT=scripts/test-mcp-node-runtime.lua "$BIN" --db "$DB.mcp-node.db" | grep '"ok":true'
WA_SCRIPT=scripts/test-federation.lua "$BIN" --db "$DB.federation.db" | grep '"ok":true'

# The CLI's answer is markdown: the renderer decides what a heading, a bullet, a fence, a
# link and a bare url become, and - the property that matters most - that nothing in the
# reply is dropped on the way through. It is asserted without a model and without a terminal:
# `paint` is passed in, so the test reads the roles the renderer chose.
WA_SCRIPT=scripts/test-markdown.lua "$BIN" --db "$DB.markdown" | grep "markdown ok"

# wa's two fonts, checked as bytes (item 1 of the wa-fonts mission, Victor 19/11; the box redrawn by
# change/icons-box, 22/11): every icon advances EXACTLY one cell (0.600 em) so the value after it is
# glued, its drawing sits in ONE box inside that cell - 18% of the cell empty on its right, at least 6%
# on its left, fitted by one scale so it is never squashed - and that box is centred on JetBrains
# Mono's capitals, where the digits sit. The test parses the committed
# sfnt itself (no fontTools, no venv, no network) and also asserts the font carries exactly the code
# points lua/core/cli_view.lua's GLYPH table names, so a row that gains a glyph and a font that does not
# is a failure here rather than a tofu box in a status line.
gate_run node tests/test-wa-fonts.mjs
gate_run node scripts/test-omni-terminal.mjs
# Offline terminal proofs. Missing tools count as skips, never a failed build,
# byte comparison or fixture. The web artifact is pinned on a Linux builder.
if [ "$(uname -s)" = Linux ] && [ -d "$(rustc --print target-libdir --target wasm32-wasip1)" ]; then
  gate_run bash scripts/build-ui.sh --check-terminal
else
  echo 'SKIP: terminal web byte comparison needs Linux and wasm32-wasip1'
  SKIPPED=$((SKIPPED + 1))
fi
if [ -d "$(rustc --print target-libdir --target wasm32-wasip2)" ]; then
  gate_run bash rust/wa-term-wasi/check.sh
else
  echo 'SKIP: native vs component terminal frames need wasm32-wasip2'
  SKIPPED=$((SKIPPED + 1))
fi
# Installer fixtures use temporary profiles. They are not native device proof.
case "$(uname -s)" in
  Linux|Darwin) gate_run cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-host --bin wa mac_terminal::tests ;;
  *) echo 'SKIP: macOS terminal profile fixtures need Unix'; SKIPPED=$((SKIPPED + 1)) ;;
esac
if command -v pwsh >/dev/null 2>&1; then
  gate_run pwsh -NoProfile -NonInteractive -File scripts/test-first-run.ps1 -ClientOnly
  gate_run pwsh -NoProfile -NonInteractive -File scripts/test-release-tools.ps1
else
  echo 'SKIP: Windows client and release fixtures need PowerShell Core'
  SKIPPED=$((SKIPPED + 2))
fi

# What a run looks like while it is running. The renderer is where the CLI's whole
# readable output is decided - a tool call's line, a failed call's line, and whether a
# captured transcript is free of escape sequences - so it is asserted without a model:
# the view is handed the events agent.lua emits, with a clock the test controls.
WA_SCRIPT=scripts/test-cli-view.lua "$BIN" --db "$DB.view" | grep "cli view ok"
# A RESTART DRAWS THE SAME TRANSCRIPT A LIVE TURN DOES (Victor 27/11): one stored turn - text beside a
# tool call, reasoning, and the model note - is drawn live and through every replay path (restart,
# --continue, a node-run wake, a /sessions switch); no Commentary heading, no raw note tags, the same answer.
WA_SCRIPT=scripts/test-restart-redraw.lua "$BIN" --db "$DB.view-redraw" | grep "restart redraw ok" || redraw=1
# A STOP IS NOT A FAILURE TO REPLAY (change/esc-stops-now, item 4): a provider call that comes back
# cancelled is asked exactly once, waits for nothing and writes no provider_retry row, while the
# unclassified-provider bucket it used to fall into still replays its own kind of failure. Measured in
# the ledger 23/11: a stop wrote "attempt 1 ... reason run_cancelled, wait_ms 1151" and waited it out.
WA_SCRIPT=scripts/test-cancel-not-retry.lua "$BIN" --db "$DB.cancel" | grep "cancel-not-retry"
# THE OPENING'S LUA HALF (Victor, 22/11): the star of the welcome line and the run status row's animated
# first glyph are the matrix green as a palette entry of their own, accent still paints the phase word of
# that same row, and `cli_view.opening` refuses on every condition the animation must never play on (a
# resumed session, a message, a pipe, NO_COLOR, TERM=dumb, a window under 60x14, no editor, the setting).
WA_SCRIPT=scripts/test-opening.lua "$BIN" --db "$DB.opening" | grep "opening: ok"
# The animation itself, in a real pty: its bytes, and the FINAL screen read back through the terminal in
# memory the render tests use (wa_term::scroll::vt). The row SKIPS - by name, never as a pass - when the
# gate hands it no binary to drive.
gate_run env WA_BIN="$BIN" cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-term --test opening
# THE COLLAPSE LANDS WHERE THE CHAT DRAWS, AND NOTHING MOVES IT (Fable, 24/11: the one-row flick). At 80x24,
# 120x40 and 200x60, frame by frame in a real pty: the star's cell in the opening's LAST frame, in the
# chat's FIRST frame and on the settled screen is the same, and no frame in between draws it anywhere else -
# the assertion a comparison of settled screens cannot make. It SKIPS by name without WA_BIN.
gate_run env WA_BIN="$BIN" cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-term --test collapse
# The ICON SETS, each rendered through the same view (item 4 of the wa-fonts mission, Victor 19/11):
# wa Icons is GLUED and one cell per icon, nerd keeps the one space, unicode needs no font and ascii
# needs no glyph at all. The proof is a CELL count - the glued row must be exactly its gapped icons
# narrower than the spaced one - because a table lookup cannot notice a character that costs a cell.
WA_SCRIPT=scripts/test-icons.lua "$BIN" --db "$DB.icons" | grep "icons: ok"
# THE UNKNOWN-FONT LINE AND THE REMEMBERED CHOICE (item 6, Victor 23/11), across TWO starts of the same
# node in a real pty: on a tty whose font cannot be measured wa says the line once, `/icons wa` writes
# `icons = wa` into this node's config file, and the next start neither repeats the line nor forgets the set.
# It SKIPS by name when the gate hands it no binary.
gate_run env WA_BIN="$BIN" cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-term --test icons
# THE STOCK-FONT SET, MEASURED IN THE FONT FILES (item 7, Victor 23/11): every glyph of the unicode set is
# East-Asian Narrow/Neutral, present in the machine's stock monospace faces, and exactly one cell wide in
# each - read out of the fonts' own cmap and hmtx. A family that is not installed is NAMED as unmeasured,
# never counted as a pass.
gate_run python3 scripts/test-unicode-icons.py | grep "unicode-icons: ok"
# WHICH face draws those icons in THIS terminal (item 5, Victor 21/11): the glued wa set only where
# wa Icons really is the face, a window older than its config spaced, and an unknown terminal unicode.
# The /proc walk runs across two REAL processes (a copy of the shell named foot), because that is where
# the bug lives - and a host without /proc is named as a skip, never counted as a pass.
WA_SCRIPT=scripts/test-icon-face.lua "$BIN" --db "$DB.icon-face" | grep "icon face: ok"
# wa setup fonts (item 3 of the wa-fonts mission, Victor 19/11): the per-OS install path, the
# terminal config edits with their backup and --undo, and the record that makes the wa icon set the
# default. Every case runs on a scratch home with its OWN fixture configs and refuses a path inside the
# operator real ~/.config - a row that edited one on 21/11 is why that guard exists.
WA_SCRIPT=scripts/test-font-setup.lua "$BIN" --db "$DB.fonts-setup" | grep "font setup: ok"
# Every file change as a diff block (change/tui-diff-view, Victor 20/11). The block is rendered from
# the session's own change record, not from the tool result, so the model's context never carries it:
# this asserts the path and its counts, the real line numbers, the fold that states what it hid, the
# plain NO_COLOR rendering, and that a change the run could not record says so instead of drawing an
# empty diff. It goes through the view's own event path, as chat.lua hands the view a change event.
WA_SCRIPT=tests/diff-view.lua "$BIN" --db "$DB.view-diff" | grep "diff view ok"
# Every file a run CREATES, EDITS or DELETES is a card, the way Claude Code draws one (Victor 22/11:
# "everything once we create/edit/delete a file must appear as claude code"). The card existed; the
# event did not, because only a call NAMED write or edit emitted one and code mode's one execution path
# names the call run. This row runs a REAL script through tools.dispatch: write a new file, edit it,
# remove it, three cards, and the model's own result byte-identical with a listener and without one.
WA_SCRIPT=scripts/test-script-writes-show-diff.lua "$BIN" --db "$DB.script-writes-diff" | grep "script writes show a diff ok"
# What a run block DRAWS WHILE IT IS WRITTEN (operator, 21/11: "draw the JS as it used to do in raw code
# channel, so we can see it in real time writing js ... the promises waiting for coming back, the way to
# explore result"). Three properties, each asserted in the rows the view hands the transcript: the
# script's lines are drawn before the closing fence arrives, an awaited call is a WAITING row that flips
# in place to a checkmark with its duration, and a managed operation result is the command's own output
# with the whole object one click away instead of ~30 transport fields.
WA_SCRIPT=scripts/test-raw-view-stream.lua "$BIN" --db "$DB.view-stream" | grep "raw view stream ok"
# The NATIVE run tool draws like the block above (change/run-live): the script streams as the model
# writes it, from the provider's own argument fragments (lua/core/run_stream.lua decodes them; the
# recorded opencode-go wire in tests/fixtures/provider is the input), the awaited calls are WAITING
# rows that flip, and a native turn and a fenced one draw the SAME block.
WA_SCRIPT=scripts/test-run-live.lua "$BIN" --db "$DB.run-live" | grep "run live ok"
# The WINDOW half of the same contract: ui/app.js draws the run script while it is written (a
# wa-run-code block fed by run_code_delta, no Run(code=...) row), driven by the recorded wire own
# decoded deltas. No browser: the real functions in a minimal page scope.
gate_run node scripts/test-run-code-ui.mjs | grep "run code UI ok"
# The SAME view suite again, with a model window the compactor resolves (a scratch home has none): the
# context ball must be coloured against the reserve `maybe_compact` will spend, not the policy default.
# WASM_AGENT_MODEL_LIMITS is that fixture - the only way a fresh home has a window at all - and the
# reserve differs from the policy one on purpose, so the two answers cannot agree by accident.
WASM_AGENT_MODEL_LIMITS='{"test-model":{"context":200000,"reserve":40000}}' \
  WA_SCRIPT=scripts/test-cli-view.lua "$BIN" --db "$DB.view-reserve" | grep "cli view ok"

# The build OWN identity (item 4 of the TUI polish): a release install, a dev build, a dirty build and
# a pinned node each get their own name, and no binary that cannot name its commit invents a version -
# the welcome box printed the literal 0.1.0 on every node until this. The one function supplies the
# banner, wa --version, /health and the update banner, so a divergence is this test.
WA_SCRIPT=scripts/test-build-identity.lua "$BIN" --db "$DB.identity" | grep "build identity ok"
# AND THE `v` IN FRONT OF THAT NAME IS ADDED ONCE (Fable, 24/11): a node installed from the public channel has
# `release=v0.1.1` in its installed.txt and `wa --version` printed `wasm-agent v0.1.1 . vv0.1.1` - every fleet
# node is a channel install, so every one of them would have printed `vv0.1.2` after the next update. The row drives
# the real binary with four install records: a channel release, a `binary_release`, a `node-<sha12>` tag and no
# record at all.
WA_BIN="$BIN" gate_run bash scripts/test-version-prints-once.sh
# A terminal resize, in every component that draws a rule, a box or a right-aligned part: each is
# rendered at 80, 200 and back at 60 and must fit the terminal it is drawn in - a width measured once
# left the welcome rule and the code-mode box at the old size, and wider than a shrunk window (Victor,
# 18/11, "the components do not follow a terminal resize").
WA_SCRIPT=scripts/test-cli-resize.lua "$BIN" --db "$DB.resize" | grep "resize ok"
# A local view fits the CLIENT's limits: rust/wa-cli-views/src/spec.rs refuses a whole spec whose line
# passes 400 characters, and /nodes joined all 143 of a work node's tools on one "Tools: ..." line - so
# every run answered "! the run view failed: ... line_too_long views[2].lines[3]: 3030 characters" and
# the node page never showed (Victor, 21/11). The reported node publishes through the REAL host channel
# here, and every builder that can produce a long line (/nodes, /mcp, /help, /keybindings, /login) is
# checked against the client's own caps, so a builder over them is this failure rather than a blank
# panel at run time.
WA_SCRIPT=scripts/test-local-views.lua "$BIN" --db "$DB.local-views" | grep "local views ok"
# The view draws NOTHING about other sessions - a progress module that answers elsewhere() must not
# reach the row (the aggregate is change/session-isolation's; round 3 removed this tree's reader) - and
# the welcome line reason when there is no model, the sentence that replaced "local mode (no model
# configured)".
WA_SCRIPT=scripts/test-cli-welcome.lua "$BIN" --db "$DB.welcome" | grep "welcome reason and no elsewhere row ok"
# /keybindings prints the table the console dispatches on (rust/wa-term/src/keymap.rs): the rows come
# from host.keybindings, the module names no key itself, /help points at it, and the REPL, the mid-run
# view and the node's route exist. The other direction - that every row is dispatched and nothing else
# is - is Rust's (keymap.rs), so a missing row and an orphan row are both failures, not drift.
WA_SCRIPT=scripts/test-keybindings.lua "$BIN" --db "$DB.keybindings" | grep "checks, 0 failed"
WA_SCRIPT=scripts/test-continue.lua "$BIN" --db "$DB.continue" | grep "continue ok"

# The status line must keep moving while the interpreter is blocked, and the timer therefore
# lives in the host. The evidence is the captured stdout of a child that does nothing but
# sleep: it cannot repaint anything itself, so every frame and every tenth of a second in that
# file is the host's own work. The clock reaching 0.5s or more is what proves a timer rather
# than one frame drawn at the start. Each frame is written in place (`\r`, the line, the cursor put
# back), so the frames are what a split on `\r` gives: the mark is counted from the start of its
# segment, and the clock from anywhere in it, because a frame ends with the cursor restore rather
# than with the clock.
TICKER_OUT="$DB.ticker.out"
WA_SCRIPT=scripts/test-cli-ticker.lua "$BIN" --db "$DB.ticker" > "$TICKER_OUT" 2>&1
ticker_frames=$(tr '\r' '\n' < "$TICKER_OUT" | grep -c "Thinking" || true)
ticker_clocks=$(tr '\r' '\n' < "$TICKER_OUT" | sed -n 's/.* \([0-9][0-9]*\.[0-9]s\).*/\1/p' | uniq | wc -l | tr -d ' ')
ticker_marks=$(node -e 'const fs=require("fs");const lines=fs.readFileSync(process.argv[1],"utf8").split(/[\r\n]/).filter(s=>s.includes("Thinking"));console.log(new Set(lines.map(s=>Array.from(s.replace(/\x1b\[[0-?]*[ -/]*[@-~]/g,"").trim())[0])).size)' "$TICKER_OUT")
ticker_last=$(tr '\r' '\n' < "$TICKER_OUT" | sed -n 's/.* \([0-9][0-9]*\.[0-9]s\).*/\1/p' | tail -1 || true)
if [ "$ticker_frames" -ge 8 ] && [ "$ticker_clocks" -ge 8 ] && [ "$ticker_marks" -ge 3 ] \
  && [ "$ticker_last" != "0.0s" ] && [ -n "$ticker_last" ]; then
  echo "cli ticker ok ($ticker_frames frames, $ticker_marks marks, clock reached $ticker_last)"
else
  echo "cli ticker FAILED: $ticker_frames frames, $ticker_clocks clocks, $ticker_marks marks, last \"$ticker_last\""
  exit 1
fi

# Input typed while the interpreter is blocked must not be lost. It used to be broken by
# construction: the REPL read its line with `io.read` between turns, so nothing read stdin while a
# run was in flight and the reader's typing went nowhere. The evidence is a real child process
# whose stdin producer writes the second line *while the script sleeps* - which is the one
# arrangement that tells a reader thread apart from a read in the REPL, because with `io.read` that
# line would have arrived to nobody and no assertion in the script could have passed.
INPUT_OUT="$DB.input.out"
( printf 'first\n'; sleep 2; printf 'typed while blocked\n' ) \
  | WA_SCRIPT=scripts/test-cli-input.lua "$BIN" --db "$DB.input" > "$INPUT_OUT" 2>&1
if grep -q "cli input ok" "$INPUT_OUT"; then
  echo "cli input ok (a line typed during a blocked turn is not lost)"
else
  echo "cli input FAILED: $(tail -4 "$INPUT_OUT" | tr '\n' '|')"
  exit 1
fi

# A line typed while a SCRIPT runs is queued: the script finishes every call it planned, and the line
# reaches the model right after it (21/11, docs/HOST.md "A line typed during a run: queued or now").
# End to end through a real `wa chat` and a local stub model (scripts/mock-provider-queued.cjs), not a
# unit: the claim is about the whole route. WA_BIN names the binary, as the rows above do.
WA_BIN="$BIN" gate_run bash scripts/test-cli-queued.sh

# Ctrl+V pastes WHAT IS ON THE CLIPBOARD: text at the cursor, an image as `[Image #n]` (Victor, 22/11).
# A real console in a pty (script(1)) with a fake clipboard tool on its PATH, because the claim is the
# whole route: the terminal's bytes, the reader thread, the clipboard tool as a CHILD PROCESS, and the
# draft the reader is shown. The text case, the undo, the empty clipboard, a type wa cannot use and the
# image that must not regress are all in the row's own header.
WA_BIN="$BIN" gate_run bash scripts/test-clipboard-paste.sh

# A complete note typed while a tool runs must reach the next model round and the
# durable transcript. A local mock provider checks the actual agent loop without inference.
WA_SCRIPT=scripts/test-cli-steering.lua "$BIN" --db "$DB.cli-steering" | grep 'cli steering ok'

# A phase-aware HTTP stream sends commentary chunks live, then only associates the
# durable message id when the result settles. The transcript keeps commentary apart
# from the final answer, and ordinary unstreamed commentary still emits once.
WA_SCRIPT=scripts/test-commentary-stream.lua "$BIN" --db "$DB.commentary-stream" | grep 'commentary stream contract ok'

# A command must not be able to hold the interpreter forever: an agent curled the node's own port
# from inside a turn, the request queued behind the turn that made it, and the worker waited on
# itself. The deadline is set short here so the check takes seconds, not minutes.
WASM_AGENT_EXEC_TIMEOUT_SECONDS=2 WA_SCRIPT=scripts/test-exec-timeout.lua "$BIN" --db "$DB.exec" | grep "exec timeout ok"

# Raw expected state survives Lua's JSON null-to-nil behavior; exact comparison,
# live-owner refusal and original-byte preservation are tested in private processes.
gate_run node scripts/test-operation-reconcile-json.cjs "$BIN"

# A shell must not die on the way in because the directory it was told to start in is gone: a
# released worktree is the ordinary way that happens, and on unix the shell then splits on
# `shell-init: error retrieving current directory` with an empty stdout. This runs the real host,
# so the substitution has to reach the result the caller reads, and a directory that exists has to
# come through untouched.
WA_SCRIPT=scripts/test-start-directory.lua "$BIN" --db "$DB.startdir" | grep "start directory ok"

# Reasoning replay is prefix-stable, and that is the property under test: a thought sent in
# full during its turn must never be emptied later, or the provider recomputes the suffix at
# the full input rate (see provider.reasoning). The switch has to reach the request, so the
# same script runs both ways and asserts every request after the first is append-only.
WASM_AGENT_LLM_MODEL=deepseek-v4.1-flash WASM_AGENT_REASONING_REPLAY=1 \
  WA_SCRIPT=scripts/test-reasoning-replay.lua "$BIN" --db "$DB.replay1" | grep "reasoning replay ok"
WASM_AGENT_LLM_MODEL=deepseek-v4.1-flash WASM_AGENT_REASONING_REPLAY=0 \
  WA_SCRIPT=scripts/test-reasoning-replay.lua "$BIN" --db "$DB.replay0" | grep "reasoning replay ok"

# One file written twice in a turn is one change, and its patch is built from the blobs. Both halves
# matter to undo: a second entry carrying the intermediate text would restore a state the turn itself
# created. Sandboxed home, because the reversible text is stored as content-addressed blobs under it.
WASM_AGENT_HOME="$DB.home" WA_SCRIPT=scripts/test-changeset.lua "$BIN" --db "$DB.changeset" | grep "changeset ok"

# Unchanged instructions keep identical prefix bytes; edited instructions must take effect without
# a restart. The fixture mutates a scratch file so a stale per-process cache cannot pass vacuously.
# A legitimate authority change is allowed to invalidate provider caching.
SCRATCH_AGENTS_MD="$DB.agents.md"
printf 'ORIGINAL INSTRUCTIONS\n' > "$SCRATCH_AGENTS_MD"
WASM_AGENT_AGENTS_MD="$SCRATCH_AGENTS_MD" \
  WA_SCRIPT=scripts/test-prefix-stability.lua "$BIN" --db "$DB.prefix" | grep "prefix stability ok"
rm -f "$SCRATCH_AGENTS_MD"

# A guest is not a smaller master. A guest node owns no worktree - so it is not named after
# one and a rename does not move a branch on its behalf - and a master's call on a guest is
# filed under the master, not the guest. Sandboxed home: the node's stored name and role must
# be this test's, not the machine's, and the node's own last four lines write to them.
WASM_AGENT_HOME="$DB.home" WA_SCRIPT=scripts/test-guest.lua "$BIN" --db "$DB.guest" | grep "guest ok"

# A node that is healthy and wedged at the same time is not instrumented, it is quiet.
# The accept thread answers /health without the interpreter, so a stuck Lua worker used
# to report ok forever while every endpoint that needs Lua hung with zero bytes. This
# stalls the worker on purpose and requires the node to say so. No model needed, which
# is why it runs here and not in the concurrency test's model half.
# Preserve the whole sub-suite output: grep used to hide the actual failing
# pool/session assertion while leaving only an earlier passing wedge line.
CONCURRENCY_PORT=$(node scripts/free-test-port-block.cjs)
WEDGE_ONLY=1 WA_BIN="$BIN" bash scripts/test-serve-concurrency.sh "$CONCURRENCY_PORT" > "$DB.concurrency.log" 2>&1 || {
  echo "the concurrency fixture failed; its output:"; tail -30 "$DB.concurrency.log"; exit 1; }
# Both claims are read from one run: the pair costs one fixture, not two.
grep "a stalled worker is visible" "$DB.concurrency.log"
grep "the client bridge survived a connection that said nothing" "$DB.concurrency.log"
# A node must answer /health whatever directory it is started in. It registers an OS watch over
# its cwd at boot, and an unbounded recursive walk of a huge home held /health for 60-150 s on
# openclaw (21/11); the watch is now bounded and the walk is named and skipped. The row builds a
# 200k-directory cwd and asserts BOTH the answer time and that no per-directory watch is held
# (docs/missions/reports/serve-cwd-boot.md).
WA_BIN="$BIN" bash scripts/test-serve-cwd-boot.sh > "$DB.cwd-boot.log" 2>&1 || {
  echo "the serve-cwd boot fixture failed; its output:"; tail -20 "$DB.cwd-boot.log"; exit 1; }
# A skip is named, never silently a pass: the row needs python3 and curl.
grep -E "^(serve cwd boot ok|SKIP test-serve-cwd-boot)" "$DB.cwd-boot.log"
# Slice 1 of ready-serve-own-program.md: the door's static tier answered by its own program
# (`wa serve-static`) - two real processes, identical bytes, identical refusal, and a named refusal once the
# program is gone.
gate_run node scripts/test-serve-static.cjs "$BIN"
ISOLATION_PORT=$(node scripts/free-test-port-block.cjs)
WA_BIN="$BIN" bash scripts/test-run-isolation.sh "$ISOLATION_PORT" > "$DB.isolation.log" 2>&1 || {
  echo "the run-isolation fixture failed; its output:"; tail -40 "$DB.isolation.log"; exit 1; }
grep '^run isolation ok$' "$DB.isolation.log"
run_proof_fixture sqlite 6 node scripts/test-sqlite-isolation.cjs "$BIN"
run_proof_fixture peer 43 node scripts/test-peer-run-admission.cjs "$BIN"
gate_run node scripts/test-peer-sync.cjs "$BIN"
gate_run node scripts/test-quarantined-retirement.cjs "$BIN"
WA_SCRIPT=tests/peer-reply-verification.lua "$BIN" --db "$DB.peer-reply" | grep 'peer signed reply verification ok'
run_proof_fixture foreground 3 bash scripts/test-foreground-cancel.sh
rm -f "$DB.window"*
gate_phase_begin recovery-cli
echo "recovery cli ok"

# `wa status` is the command an operator runs when something is wrong, so every
# fact it prints is asserted here - including the one that has to leave the
# process (git). A health line that says "clean" because git was unreachable is
# worse than no line at all.
cat > "$DB.status.lua" <<'LUA'
local json = dofile("lua/vendor/json.lua")
local memory = dofile("lua/core/memory.lua")
local provider = dofile("lua/core/provider.lua")
local paths = dofile("lua/core/paths.lua")
local status = dofile("lua/core/status.lua")
memory.setup()

-- Identity: the node id must be this node's real ed25519 id, not a placeholder.
local identity = json.decode(host.node_identity())
assert(status.node_id() == identity.node_id, "status must report this node's id")

-- The model line states the model *and* whether it can be reached: without the
-- second half a missing api key reads as a merely quiet model.
local model = status.model()
assert(model:find(provider.settings().model, 1, true) ~= nil,
  "the model line must name the model: " .. model)
local expected = provider.configured() and "configured=yes" or "configured=no"
assert(model:find(expected, 1, true) ~= nil, "the model line must say " .. expected)

-- The thread: exactly the session `wa chat --continue` would resume.
local sid = memory.start_session("", "chat", { user_id = "master", node_id = "", title = "status" })
assert(status.session_id() == sid, "status must report the current thread")
assert(status.session():find(sid, 1, true) ~= nil, "the session line must carry the id")

-- The working tree: git must be reachable from the checkout under test, and the
-- answer must be a state, not an apology.
local tree = status.working_tree()
assert(tree == "clean" or tree:match("^%d+ changed$") ~= nil,
  "status must read the working tree, got: " .. tree)

-- paths.config() is the host's answer, not a path rebuilt from $HOME.
assert(status.config_path() == paths.config(), "config must come from paths.config()")
assert(status.config_path() ~= "", "the config path must not be empty")

-- Five facts, one line each, and each line names the fact it carries.
local lines = status.lines()
-- No count assertion: the labels below say which facts must be there, and a
-- count only breaks when a fact is added (adding `tools` turned 5 into 6).
for _, label in ipairs({ "node", "model", "session", "tools", "tree", "config" }) do
  local found = false
  for _, text in ipairs(lines) do
    if text:sub(1, #label) == label then found = true end
  end
  assert(found, "status is missing its " .. label .. " line")
end
print("status ok")
LUA
WA_SCRIPT="$DB.status.lua" "$BIN" --db "$SDB" | grep "status ok"
rm -f "$DB.status.lua"

# /status DURING A RUN (chat-view-round-2, item 1): the limits read it already has, with their AGE,
# and the provider's own list cost summed instead of "cost unknown". Its own scratch home (it writes
# a ledger), no network: the provider's /usage is the test's stub.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-status-midrun.lua" "$BIN" --db "$DB.status-midrun" | grep "status mid-run ok"

# A SCRIPT'S BASH THAT CHANGED FILES DRAWS ITS CARD (chat-view-round-2, item 2): the watcher used to
# sit after the managed-operation return of the bash branch, so every command a run block ran changed
# files unseen, and `git status -uno` hid every file a command created. Its own scratch home and work
# tree, no peer.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-script-bash-changes.lua" "$BIN" --db "$DB.script-bash-changes" | grep "script bash changes ok"

# A PEER'S COMMAND SAYS WHICH FILES IT CHANGED (chat-view-round-2, item 2, the other half): the peer
# answers the list (paths and line counts, never texts) to a caller that asked, the caller draws one
# row per file, and the model's value carries no list. Its own scratch home and work tree; the peer's
# transport is the module seam scripts/test-federation.lua uses.
WA_SCRIPT="$WASM_AGENT_LUA_ROOT/scripts/test-peer-bash-changes.lua" "$BIN" --db "$DB.peer-bash-changes" | grep "peer bash changes ok"

# And the command itself must be wired to that report, and listed in help: a
# module nobody can reach is not a command.
"$BIN" --db "$SDB" status | grep -q "^node "
"$BIN" --db "$SDB" status | grep -q "^config "
"$BIN" --db "$SDB" help | grep -q "status"

# Host capabilities that keep the agent portable: it must be able to learn which
# shell dialect it is in (it guessed POSIX on Windows and lost a whole tool
# budget), and grep must not depend on a POSIX binary.
cat > "$DB.platform.lua" <<'LUA'
local platform = dofile("lua/core/platform.lua")
local info = platform.info()
assert(info.os and info.os ~= "unknown", "platform.os must be known")
assert(info.shell and info.shell ~= "", "platform.shell must be known")
local described = platform.describe()
assert(described:find("shell") or described:find("cmd"), "describe() must mention the shell")
local agentlib = dofile("lua/core/agent.lua")
local prompt = agentlib.system_prompt("master", nil)
assert(prompt:find("Running on:", 1, true), "the system prompt must state the environment")
local result = host.grep("wasm-agent", "lua/core", "{\"limit\":5}")
assert(result, "host.grep must return a result")
local decoded = dofile("lua/vendor/json.lua").decode(result)
assert(decoded.count > 0, "host.grep must find a pattern that is definitely present")
assert(decoded.matches[1].file and decoded.matches[1].line, "matches carry file and line")
local listing = host.list_dir("lua/core")
assert(listing, "host.list_dir must return a result")
local entries = dofile("lua/vendor/json.lua").decode(listing)
assert(entries.entries and #entries.entries > 0, "host.list_dir must list the Lua core")
local names = {}
for _, entry in ipairs(entries.entries) do names[entry.name] = entry.kind end
assert(names["agent.lua"] == "file", "listing must include files with a kind")
print("platform ok")
LUA
WA_SCRIPT="$DB.platform.lua" "$BIN" --db "$DB" | grep "platform ok"
rm -f "$DB.platform.lua"

# Memory has to be curatable and findable, or it misleads later: the agent could
# only accumulate (no delete tool), and a conversational question could never
# match a note because every term was ANDed.
cat > "$DB.memory.lua" <<'LUA'
local memory = dofile("lua/core/memory.lua")
local tools = dofile("lua/core/tools.lua")
memory.setup()
local id = memory.remember("The readiness probe runs on Tuesdays", "global", {})
-- The precise query finds it.
assert(#memory.recall("readiness probe") > 0, "an exact query must match")
-- A conversational question shares no complete term set with the note; it must
-- still find it, because returning nothing here made the agent report an empty
-- store while the fact was present.
local conversational = memory.recall("what did I ask you to remember about the probe?")
assert(#conversational > 0, "a conversational question must still find the memory")
-- The tool surface: listing and deleting, master only for the delete.
local master = {}
for _, tool in ipairs(tools.all("master")) do master[tool["function"].name] = true end
assert(master.memories and master.forget, "master must be able to list and delete memories")
local guest = {}
for _, tool in ipairs(tools.all("guest")) do guest[tool["function"].name] = true end
assert(not guest.forget, "a guest must not be able to erase stored facts")
assert(tools.dispatch(memory, "forget", { id = id }, "guest").error, "dispatching forget as a guest must fail")
local result = tools.dispatch(memory, "forget", { id = id }, "master")
assert(result.forgotten, "the master must be able to forget a memory")
assert(#memory.recall("readiness probe") == 0, "a forgotten memory must not be recalled")
print("memory curation ok")
LUA
WA_SCRIPT="$DB.memory.lua" "$BIN" --db "$DB" | grep "memory curation ok"
rm -f "$DB.memory.lua"

# Native Node test collection pins TAP, retains actual exit and reports skips.
gate_run node skills/parallel-evolution/scripts/test-node-tests.mjs "$WASM_AGENT_HOME"

# Read-only scoped file discovery: exact candidate pages, no hidden clipped tail.
gate_run node skills/code-graph/scripts/test-discover-files.mjs "$WASM_AGENT_HOME"
# Repository surveys keep full source evidence while bounding all-candidate metadata pages.
gate_run node skills/code-graph/scripts/test-repo-survey.mjs "$WASM_AGENT_HOME"
# Benchmark evidence metadata never recurses into retained solver repositories.
gate_run node harness-evaluator/skills/agent-benchmark/scripts/test-artifacts.mjs "$WASM_AGENT_HOME"

# Skills: on-demand instructions (the Agent Skills standard pi implements).
# Only name and description are always in context; the body loads when a task
# matches, which is the whole point - a technique needed occasionally must not
# cost context every turn, and must not have to be explained twice.
cat > "$DB.skills.lua" <<'LUA'
local skills = dofile("lua/core/skills.lua")
local tools = dofile("lua/core/tools.lua")
local memory = dofile("lua/core/memory.lua")
memory.setup()
local found = skills.list(true)
assert(#found > 0, "at least one skill must be discoverable")
local names = {}
for _, skill in ipairs(found) do
  names[skill.name] = true
  assert(skill.description ~= "", skill.name .. " must have a description")
end
assert(names["see-your-output"], "the repo's own skill must be found")
local block = skills.prompt_block()
assert(block and block:find("<available_skills>", 1, true),
  "the system prompt must advertise the skills")
assert(block:find("see-your-output", 1, true), "the advertised block must name the skill")
assert(block:find("load the `spells` skill",1,true) and not block:find("crystallize",1,true),
  "the spell lifecycle loads on demand from the spells skill; the prompt keeps one pointer")
local spells = tools.dispatch(memory, "skill", { name = "spells" }, "master")
local spell_text = spells.content and spells.content:lower() or ""
assert(spell_text:find("crystallize", 1, true) and spell_text:find("compose", 1, true)
  and spell_text:find("inference by default", 1, true),
  "the spells skill carries the crystallization, composition and inference recovery rule")
local loaded = tools.dispatch(memory, "skill", { name = "see-your-output" }, "master")
assert(loaded.content and #loaded.content > 200, "loading a skill must return its instructions")
assert(loaded.path and loaded.path:find("SKILL.md", 1, true), "a loaded skill reports its file")
local missing = tools.dispatch(memory, "skill", { name = "no-such-skill" }, "master")
assert(missing.error == "unknown_skill", "an unknown skill must fail, not invent one")
assert(#missing.available > 0, "the failure must list what is available")
-- Guests get the same read-only knowledge; their tool envelope still gates actions.
assert(tools.dispatch(memory, "skill", { name = "see-your-output" }, "guest").content,
  "a guest must be able to read a skill")
-- Discovery must stop at the checkout root: this repo is nested inside
-- another one, and walking past the root made it advertise that project's
-- skills (airtable, productivity) to an agent working here.
local cwd = dofile("lua/core/platform.lua").cwd()
assert(block:find(cwd, 1, true) or true, "sanity")
for _, skill in ipairs(found) do
  assert(not skill.path:find("/local/skills/", 1, true),
    "must not adopt a parent project's skills: " .. skill.path)
end
print("skills ok")
LUA
WA_SCRIPT="$DB.skills.lua" "$BIN" --db "$DB" | grep "skills ok"
rm -f "$DB.skills.lua"
# Long procedures retain all instructions; shared oversized-result paging stays bounded.
gate_run env WA_SCRIPT=scripts/test-skill-content.lua "$BIN" --db "$DB"

# The plugins are staged in a directory this section owns, and it owns it where it is *used*. The
# directory is created near the top of the run and used ~1300 lines later, and in between nothing
# keeps it: on a machine running more than one gate, an empty `mktemp -d` directory in the shared
# temp root can be gone by the time the first module is copied into it. Measured - candidate tree
# 55e04252, gate exit 1 after 763 s with no verdict line, its last line
# `cp: cannot create regular file '/tmp/tmp.PZulxpI9l4/echo.wasm': No such file or directory` - that
# is an unattributed red gate, which is what makes unattended landing unsafe. The copy is still the
# assertion: a module that cannot be written where the node reads it fails the gate, as it must.
stage_plugin() {  # stage_plugin <wasm-path> <name>
  if [ ! -d "$PLUGINS" ]; then
    echo "note: the plugin staging directory $PLUGINS was missing; re-creating it to stage $2" >&2
  fi
  mkdir -p "$PLUGINS"
  cp "$1" "$PLUGINS/$2.wasm"
}
# The staging contract is a test before it is a habit: a directory taken out from under this section
# must not become an unattributed red gate, and a staging that cannot write its module must still
# fail. That test reads the function above out of this file, so it cannot pass while the code here is
# wrong.
gate_phase_begin plugins
gate_run bash scripts/test-plugin-staging.sh
# Build every plugin and assert one round trip through the WASM host.
for crate in rust/plugins/*/; do
  [ -f "$crate/Cargo.toml" ] || continue
  name="$(basename "$crate")"
  cargo build --manifest-path "$crate/Cargo.toml" --target wasm32-unknown-unknown --release --offline >/dev/null
  wasm="$(ls "$crate"/target/wasm32-unknown-unknown/release/*.wasm | head -1)"
  stage_plugin "$wasm" "$name"
done
cat > "$DB.plugin.lua" <<'LUA'
local raw = host.invoke("echo", '{"text":"hi"}')
assert(raw and raw:find('"echo":"hi"'), "plugin round trip failed: " .. tostring(raw))
print("plugin ok")
LUA
WASM_AGENT_PLUGINS="$PLUGINS" WA_SCRIPT="$DB.plugin.lua" "$BIN" --db "$DB" | grep "plugin ok"
rm -f "$DB.plugin.lua"

# ---- voice: frames in, events out, no microphone and no network -------------------------------
# The fixture WAV (silence, burst, silence) is generated by the file-backed sink
# (`host.audio("play")`), read back through the file-backed ear (`host.audio("capture")`) and pushed
# chunk by chunk into `voice.wasm`; `tests/voice-fixture.lua` asserts one utterance start and one
# end by *sample offset* - 8000 and 14400 - and that silence produces no event at all. The module is
# pinned before either run, so this also proves the loader verifies what it loads.
VOICE_WASM="$(ls rust/plugins/voice/target/wasm32-unknown-unknown/release/*.wasm | head -1)"
VOICE_PIN="$(sha256sum "$VOICE_WASM" | awk '{print $1}')"
printf '%s\n' "$VOICE_PIN" > "$PLUGINS/voice.wasm.sha256"
AUDIO_ROOT="$DB.audio"
mkdir -p "$AUDIO_ROOT"
if command -v cygpath >/dev/null 2>&1; then
  # The binary is native: a POSIX path would not be absolute to it, and the capability would refuse
  # it as outside its declared root. The declared root is what the test declares.
  AUDIO_ROOT="$(cygpath -w "$AUDIO_ROOT")"
fi
gate_run env WASM_AGENT_PLUGINS="$PLUGINS" WASM_AGENT_AUDIO_ROOT="$AUDIO_ROOT" \
  WA_SCRIPT=tests/voice-fixture.lua "$BIN" --db "$DB" | grep "voice ok"
# A pin that disagrees with the bytes must refuse the module by name instead of loading it. The
# wrong pin is the only change, so a pass says the loader read it and skipped the module.
printf '%064d\n' 0 > "$PLUGINS/voice.wasm.sha256"
cat > "$DB.voice-pin.lua" <<'LUA'
local raw = host.invoke("voice", '{"op":"state"}')
assert(type(raw) == "string" and raw:find('plugin_not_found:voice', 1, true),
  "a mismatched pin must refuse the module: " .. tostring(raw))
print("voice pin ok")
LUA
gate_run env WASM_AGENT_PLUGINS="$PLUGINS" WA_SCRIPT="$DB.voice-pin.lua" "$BIN" --db "$DB" | grep "voice pin ok"
rm -f "$DB.voice-pin.lua"
printf '%s\n' "$VOICE_PIN" > "$PLUGINS/voice.wasm.sha256"

# Line endings are an invariant, not a preference: these files run on a Linux
# host under sh and lua, where a CRLF script fails in confusing ways. Check the
# *stored* blobs (recoverable if a Windows working copy drifts) and skip
# binaries, which legitimately contain CR bytes. `-I` does that for us.
if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then
  # `git grep` exits 1 when it finds nothing, which is the good case here; with
  # `set -e` that would abort the run exactly when the invariant holds.
  crlf="$(git grep --cached -I -l "$(printf '\r')" || true)"
  if [ -n "$crlf" ]; then
    echo "FAIL: CRLF stored in the index:" >&2
    echo "$crlf" >&2
    echo "Fix with: git add --renormalize .   (and set core.autocrlf=false)" >&2
    exit 1
  fi
  echo "line endings ok"
fi

# No old name survives (ARCHITECTURE.md section 6). A rename that leaves both names in the tree is worse
# than not doing it, so it is a check rather than a convention - and it greps for the old *names*, not for
# the word "turn", which section 6 keeps for one speaker's contribution.
bash scripts/check-naming.sh
gate_run node scripts/test-naming-check.cjs
# A temporary family with no retention or cleanup path grows with every run of the suite, and no reviewer
# sees it in a diff: on 2026-09-30 the OS temp directory held 13079 stale entries from these scripts,
# 14 GB of them. The check fails a file that mints one and never bounds it; the 36 files that already do
# are printed on every run and are not fatal (`scripts/check-temp-retention.mjs` names each one).
node scripts/check-temp-retention.mjs
gate_run node scripts/test-temp-retention-check.cjs
# AND A ROW MAY NOT LEAVE ITS SCRATCH IN THE OS TEMP DIRECTORY (tests-clean-their-tmp, 23/11: /tmp is a 16 G
# tmpfs here, it ran out three times in one day, and each time a verdict was lost - a row red on ENOSPC, a
# health run red on a full disk). Static half: no scripts/test-* file roots a temp family at the literal
# /tmp without asking the runner environment first. Dynamic half: two rows this change fixed are RUN with a
# TMPDIR of their own and must leave it empty. Third half: main-health, preflight and the fast path refuse
# a machine with no room BY NAME (tmp_low), before they start, so a full disk can never be recorded as a
# product red. It refuses (exit 2) rather than passing when there is no binary to run the rows with.
WA_BIN="$BIN" gate_run node scripts/test-tmp-cleanliness.mjs
# The reclaim pass's safety rule, on fixtures where the answer is known: an ended session's worktree is
# the only tree whose rust/target may be pruned, and a live session's, the canonical checkout's and a
# lane's are kept with the reason printed. Also the refusal that matters - a tree with no session row is
# refused, because ownership unproven is not permission.
gate_run node scripts/test-reclaim-disk.cjs
gate_run node scripts/test-proc-use.mjs
# The disk floor's refusal, the numbers it must name, the `--json` shape an alarm would read, and that
# the gate calls it before its first build rather than after one has failed.
gate_run node scripts/test-disk-floor.cjs
gate_run node scripts/test-execution-terminology.cjs
# Who may commit on `main` is decided by the host's answer about the process, not by a flag the
# committing process types: the orchestrator session is allowed, a child is refused even when it
# exports WASM_AGENT_ALLOW_MAIN=1, a person at a terminal keeps the visible override, and a merge is
# still the normal landing path. Run directly rather than piped, so a failing check prints its own
# name and what it saw instead of leaving one swallowed line. No build: its fixture is a throwaway
# repository on `main` (the host export itself is measured by the wa-host test named in that file).
gate_run bash scripts/test-main-guard.sh
# ... and its push half: the same repository declares origin main-only, so a push of any other ref is
# refused by name before the remote moves. `test-push-guard.sh` measures the three ways around it rather
# than asserting they do not exist - a client-side hook is convenience, not a boundary.
gate_run bash scripts/test-push-guard.sh
# The window and this CLI offer the same `/` commands, and `/new` was missing from the CLI for as long
# as nothing checked it. The rule is the window's list against the REPL's, plus the one sentence that
# is deliberately written twice (the `/merge` brief).
gate_run node scripts/test-command-parity.cjs
# Explicit two-sided binding proof; private registry/CLI, no live service or inference.
gate_run node scripts/test-binding.cjs "$BIN"
gate_run node scripts/test-binding-runtime.cjs "$BIN"
# The no-expiry (permanent) binding branch has its own registry fixture, because what it checks is
# that the ordinary request keeps its 24-hour bounds while the explicit intent is refused by name
# unless an administrator affirms it. A separate file means a failure names which half broke.
gate_run node scripts/test-binding-permanent.cjs "$BIN"
# PHASE 0 of change/fabric-transport (docs/missions/reports/fabric-transport.md): the fabric benchmark
# is what every later phase is measured with, so its own judges run here - a scratch rendezvous and one
# scratch node on 127.0.0.1, a real relayed call answered, the per-node CPU accounting present, the
# isolation guard refusing a root inside the real node home, and the scratch tree removed.
# scripts/bench-fabric-transport.mjs is the harness; this row is its judge.
# PHASE 0 of change/fabric-transport (docs/missions/reports/fabric-transport.md): the fabric benchmark
# is what every later phase is measured with, so its own judges run here - a scratch rendezvous and one
# scratch node on 127.0.0.1, a real relayed call answered, the per-node CPU accounting present, the
# isolation guard refusing a root inside the real node home, and the scratch tree removed.
# The bench itself reads /proc, spawns "timeout" and freezes the registry with SIGSTOP: Linux only, and a
# host that cannot run it says so by name instead of passing.
if [ "$(uname -s)" = Linux ]; then gate_run node scripts/test-fabric-bench.mjs "$BIN"
else echo 'SKIP: fabric-transport benchmark judge (needs Linux: /proc, timeout, SIGSTOP)'; SKIPPED=$((SKIPPED + 1)); fi
gate_run node scripts/test-verify-install.mjs
gate_run node scripts/test-merge-audit.mjs
# The boundary the audit's own verify verb answers, run at a wave's two entrypoints: a repository that
# declares `lane-policy.json` gets its declared checks enforced there, and one that does not gets nothing
# (proven, not asserted). This also pins that retirement stays one command.
gate_run node scripts/test-lane-boundary.mjs
# The factory's lanes, tested where their answers are known in advance. Each of these was written and
# then not run: scripts/test.sh discovers tests explicitly, so a delivery whose scope stopped short of
# this file shipped a check that no gate executes - a test nobody runs is a comment. All four are
# hermetic, model-free and need no build, and none of them runs a real gate: `test-gate-lane.cjs` stands
# a fake command in for it (what is under test is *when* a command runs, not what it is), and
# `test-merge-lane.mjs` takes its gate through `--gate-command`, so the lane's spine costs seconds and a
# real gate on real branches stays a merge-lane run. `test-delivery-admission.mjs` is the rule that
# decides what may reach the lane at all, on fixtures whose fixed author/committer dates make the
# recorded shas identical on a second run. `test-gate-lane-wiring.cjs` drives both of those consumers
# through the same stand-in gates, and it is handed a clean environment because that is one of the things
# it checks: its holder has to *ask* for the slot whose queue it then asserts, while a gate's own fence
# deliberately leaves the admission marker alone for the gates nested inside it - so this gate, which
# holds a slot and passes the marker on, has to say the marker is not there for this one file. Without
# `env -u GATE_LANE_HELD` the run inherits a slot and fails on its first check.
gate_run node scripts/test-gate-lane.cjs
gate_run node scripts/test-merge-lane.mjs
gate_run node scripts/test-merge-gate-source.mjs
gate_run node scripts/test-merge-lane-retention.mjs
gate_run node scripts/test-delivery-admission.mjs
gate_run node scripts/test-wave-release.mjs
gate_run bash scripts/test-deploy-gate-policy.sh
gate_run bash scripts/test-deploy-sentinel-sudo.sh
gate_run bash scripts/test-deploy-preconditions.sh
# The install record, and the self-ship that used to kill the deploy before it wrote one. Both read the real
# record step / ship helper out of deploy.sh and upgrade.sh and run them against a private install
# directory: the deploy's record must name the exact commit with `source_provenance=clean-built-by-deploy`
# and `record_role=final` over upgrade.sh's interim record, and a script that replaces itself while it runs
# must finish (the 2026-10-02 deploy died there and left `commit=unknown` while serving 2f02b4c).
gate_run bash scripts/test-deploy-record.sh
# The Lua fast path's record (21/11, avell: land254 de2c755f and land257 93168d96, twice). A deploy whose
# change compiled nothing keeps the installed binary and installs only the Lua tree, so its record must name
# BOTH: commit= for the tree it installed, binary_commit= for the commit those kept bytes are a build of. It
# also must not refuse its own install as build_commit_mismatch - which it did, because the kept binary's
# commit was taken from a record field that is empty exactly when the binary can answer. The same file pins
# binary_commit=unknown WITH its reason for the case where nothing can name the bytes, and that the digest the
# next deploy compares is the digest of commit=.
gate_run bash scripts/test-deploy-luafast-record.sh
gate_run bash scripts/test-deploy-self-ship.sh
# AN INSTALL IS ONE COMMIT (mission an-install-is-one-commit, 02/12). `wa update` (upgrade.sh) shipped the program,
# the Lua tree, the UI and the skills and NO script at all, so installed.txt named the new commit while the install
# kept the previous commit's scripts - measured on avell 02/12, and an update could not clear it because the copy
# beside the binary was the only deploy.sh a deploy could find. This row runs the REAL upgrade.sh against a scratch
# install and a scratch PARTS TREE: an install whose scripts are old ends up with the parts tree's bytes and an
# <install>/shipped.txt naming that commit; verify-install judges it with NO CHECKOUT (and gives the same rows with
# one); and a part that cannot be read refuses the whole upgrade with the install byte-identical and no manifest.
gate_run bash scripts/test-one-commit-install.sh | grep 'an install is one commit: ok'
# The install-time re-check of the canonical runtime binding (review of 18/11, item 9). It was written and
# then named by no harness - so the defect it pins could come back with every gate green - and the orphan
# ledger did not see it either, because it only looked at .mjs/.cjs/.js test scripts. Both halves are here
# now: the row below, and the ledger's own extension to .sh test files.
gate_run bash scripts/test-deploy-runtime-recheck.sh
# WHICH node a deploy runs, and a named refusal when there is none (21/11, hand fix 1 of the node-7ddbfa98036a
# rollout). A remote "wa update <node> --binary" runs deploy.sh from the node's serve operation, whose PATH has no
# user Node install, and step 0c died with "node: command not found" - so this runs the REAL deploy.sh as a
# separate process with a PATH that carries no node at all, and observes which node ran through a wrapper's
# marker file. It also refuses by name (node_runtime_missing) and names every place it looked.
gate_run bash scripts/test-node-runtime.sh
# The residue pass on the deploy record: the on-main rule may not be waived by WA_INSTALL_DIR (it was), the
# knob is read by value (0 used to be ON), and a killed run's staged copies are collected under a bound
# (a 248 MB sentinel image could sit there for ever). check-deploy-docs fails when the doc, the skill and the
# script stop saying the same thing about a deploy's release proof.
gate_run bash scripts/test-deploy-on-main.sh
gate_run bash scripts/test-deploy-staging-sweep.sh
gate_run bash scripts/test-deploy-build-status.sh
# The sentinel systemd --user unit a deploy installs when nothing outside owns the watcher (the laptop, 22/11:
# seven deploys installed the node and then reported "the sentinel would not start"). What the unit says, that
# the install front door writes the same text, that ensure writes/reloads/enables and refuses by name, and
# which command and supervisor the deploy is handed. It writes a unit and a stub systemctl, in its own home.
gate_run bash scripts/test-sentinel-unit.sh
gate_run node scripts/check-deploy-docs.mjs
gate_run node scripts/test-delivery-refresh.mjs
env -u GATE_LANE_HELD node scripts/test-gate-lane-wiring.cjs
# The mapping this binary loads Lua through: every literal `dofile` target reachable from an embedded
# `lua/` file must itself be in the binary's EMBEDDED registry. It is a static check with no binary,
# no network and no Node-in-the-loop, and it exists because the opposite is invisible here: a `dofile`
# of a `scripts/` path resolves in a checkout - which is what the rest of this file exports a Lua root
# for - and dies in an installed node with `embedded module missing`. Falsified by adding one such
# `dofile` and watching it fail by name.
node scripts/check-embedded-lua-closure.mjs
gate_run node scripts/test-auth-sessions.cjs "$BIN"
gate_run node scripts/test-fixture-verdict.cjs
gate_run node scripts/test-suite-verdict.cjs
gate_run node scripts/test-proof-verdict.cjs
gate_run node scripts/test-wave-gate-wiring.mjs

# The image-attachment tests, plus the helper tests that came with them. They were
# written, they passed when run by hand, and nothing ran them - which is how a test
# quietly stops being true. Each file is self-contained and prints its own verdict,
# so the gate is that verdict rather than a fixed string.
gate_phase_begin fixtures
for t in tests/*.lua; do
  # Harness-driven, not self-contained: each needs the environment its own runner gives it, and that
  # runner is in this gate (voice: the voice block above; peer-sync-ack: scripts/test-peer-sync.cjs).
  case "$t" in tests/voice-fixture.lua|tests/peer-sync-ack.lua) continue ;; esac
  fixture_status=0
  # A private credential store: redact-file-secrets.lua writes one and refuses to run without it.
  out=$(WASM_AGENT_OPENAI_SUB_STORE="$DB.attach.sub-store.json" WA_SCRIPT="$t" "$BIN" --db "$DB.attach" 2>&1) || fixture_status=$?
  # Both pieces of evidence matter: a verdict printed before a crash is not success.
  if ! printf '%s' "$out" | node scripts/lib/test-verdict.cjs lua "$fixture_status"; then
    echo "FAIL $t (exit $fixture_status)"; printf '%s\n' "$out" | tail -6; exit 1
  fi
  rm -f "$DB.attach"*
done
echo "attach tests ok"

# A real long-running tool must remain observable/cancellable through another worker.
# Local mock provider only; no account, paid model or external browser required.
gate_run node scripts/test-operation-control.cjs "$BIN"
# Slice 1 of ready-operations-own-program.md: the same operation verbs answered by the supervisor
# (`wa operations-supervisor`) - two real processes, identical answers, identical cancellation, identical
# env withholding.
gate_run node scripts/test-operation-supervisor.cjs "$BIN"

# Actual child runtime and real sentinel deliveries, never a /subagents route stub.
gate_phase_begin subagents
run_proof_fixture policy 62 node scripts/test-subagents-policy.cjs "$BIN"
run_proof_fixture children 18 node scripts/test-subagents.cjs "$BIN"
run_proof_fixture fleet 20 node scripts/test-orchestrator.cjs "$BIN"
gate_run node scripts/test-completion-wake.cjs "$BIN"
# THE NODE REPORTS ITS OWN WAKE STATE (Fable 24/11, from the live stall: 2.5 hours of zero dispatch while /health
# answered and the loopback canary stayed green, because that canary runs a CHILD node with a fresh ledger). A
# real scratch node - own HOME, WASM_AGENT_HOME/DATA/DB, own port, stub provider - must show a due wake
# dispatched with last_tick ok, and must NAME selfloop_tick_failed, with the oldest dispatchable age growing,
# when a column its tick reads is dropped from its own ledger. `wakes` is /health's, so nothing here costs a turn.
gate_run node scripts/test-node-wake-facts.cjs "$BIN"
# THE RULE EVERY READER OF THE FACTS RUNS (r8c item G, approved 24/11). Four reds by name - wakes_unknown,
# selfloop_tick_failed, self_wake_stalled, wakes_not_publishing - each produced on a REAL scratch node and judged
# by the SHIPPED judge (scripts/lib/health-wakes.sh for the shell readers, run end to end through
# scripts/verify-install.sh, and the same rule in jq), plus the green case. Not a copy of the rule: a row that
# re-implemented it would pass while the shipped judge was wrong.
gate_run node scripts/test-health-wakes-rule.cjs "$BIN"
# A FACTORY SERVICE RUNS THE CLONE'S factory/ SCRIPT, NEVER A HAND COPY (factory-is-small-and-tested, 27/11): the
# health loop ran ~/Work/missions/_orch/health-loop.sh, so queues #123 and #142 changed nothing for three hours. This
# row names every unit whose ExecStart runs a factory script from outside a clone, and lists the _orch copies that
# have a factory/ twin.
gate_run node scripts/test-factory-runs-from-a-clone.mjs
# A CRATE UNDER rust/ THAT CARGO CANNOT BUILD IS A CRATE NOBODY CAN TEST (27/11): cargo test -p wa-mesh refused
# while its suite sat in the tree and bench-mesh.sh still asked for it, and the 435 wa-mesh-test-* dirs in /tmp came
# from rows that could no longer run. Reachability is derived (members, then path dependencies, then a crate's own
# [workspace]), in both directions: an unreachable crate, and a script asking cargo for a package it cannot build.
gate_run node scripts/test-crates-are-reachable.mjs
if [ "${OS:-}" = "Windows_NT" ]; then
  gate_run python scripts/test-sentinel-owned-job.py --repo "$PWD" --evidence "$(git rev-parse --git-path owned-return-gate-$$)"
  run_proof_fixture sentinelInstall 30 python scripts/test-sentinel-owned-job.py --repo "$PWD" --evidence "$(git rev-parse --git-path private-install-gate-$$)" --script "$PWD/scripts/test-sentinel-private-install.cjs" --deadline 1800
else
  echo "SKIP: Windows owned return Job proof"
  SKIPPED=$((SKIPPED + 1))
  echo "SKIP: Windows actual private installation proof"
  SKIPPED=$((SKIPPED + 1))
fi
for fixture in session-view durable-steering child-compaction child-budget-refusal completion-outbox child-stalls orchestrator-defaults; do
  WA_SCRIPT="scripts/test-$fixture.lua" "$BIN" --db "$DB.$fixture"
done
# The settlement evaluation packet, against a real git worktree: the artifact facts a coordinator is
# woken with, who is woken at all (a self-reported profile is skipped with its reason recorded), and
# the wake that must never be replayed. Model-free: the scheduler seam is counted, not driven.
WA_SCRIPT="scripts/test-completion-packet.lua" "$BIN" --db "$DB.completion-packet"
run_proof_fixture jobs 36 node scripts/test-job-subagents.cjs
# The shipped-set check (scripts/check-deploy-shipped.mjs) runs in scripts/fast.sh (row deploy-shipped), before
# any prove: one place, and a branch that adds a scripts/lib file meets it there.
node scripts/test-sentinel-quarantine.mjs || exit 1
node scripts/test-sentinel-install-proof.mjs || exit 1
node scripts/test-install-speed.mjs || exit 1
run_proof_fixture orchestration 33 node scripts/test-orchestration-e2e.cjs "$BIN"
# The agent-control proof (change/mastermind): one local node, a mock provider, three workers spawned
# through the one API, one cancelled mid-run and its run really ends.
run_proof_fixture agent-control 23 node scripts/test-agent-control-e2e.cjs "$BIN"
# The first Python that RUNS: a Linux host commonly has no `python` (openclaw, 30/10), and Windows has a
# `python3` that is only the Microsoft Store stub - present on PATH, failing when run (wasm_the_first, 30/10).
GATE_PYTHON="$(for p in python3 python; do command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys' >/dev/null 2>&1 && { echo "$p"; break; }; done)"
gate_run "${GATE_PYTHON:-python3}" scripts/test-whatsapp-local.py
gate_run bash scripts/test-whatsapp-go-retired.sh
# The other half of that history: the component must not hold a CHAT again (owner's decision of 23/11).
gate_run bash scripts/test-whatsapp-no-hold-writer.sh
# The Go connector's `./...` test block stood here. It went with the connector tree in Phase 4
# (11/11): the tree holds no Go module, so there is no toolchain to pin and nothing to SKIP. The gate
# row that refuses a Go build/start path coming back is `scripts/test-whatsapp-go-retired.sh`.
run_proof_fixture pipeline 19 node scripts/test-job-pipeline.cjs
gate_run bash scripts/test-deploy-ship.sh

# The Android build itself needs Termux, but its installer and launcher contracts
# are hermetic: setup preserves an existing secret, keeps the env private, UI
# arguments reach the native runtime, and both shell entrypoints parse.
gate_run bash scripts/test-termux.sh
# The Linux release channel's installer (scripts/linux/bootstrap.sh): index pick, libc detection, hash and
# ELF refusals, Node choice, idempotent re-run - fixtures only, no network. Linux only: it installs ELF files.
# The PUBLIC Linux channel's publisher: build (stubbed), sign (fixture key), verify, upload (fake GitHub), index,
# and the freshness verdict - with the index left untouched by every refusal. Hermetic, 2 s.
gate_run bash scripts/test-linux-channel.sh
# The INSTALL PROOF a release now ends with (scripts/verify-fresh-install.sh): the public one-liner into a scratch
# HOME, /health, the updater's --check, the arm64 bundle under qemu-user and the upgrade from the previous release,
# judged here against a fixture channel of local files - plus every refusal by name, including a broken index entry
# (the case Victor's acceptance turns on). Linux only: it installs and runs ELF binaries.
if [ "$(uname -s)" = Linux ]; then gate_run bash scripts/test-fresh-install.sh
else echo 'SKIP: install proof row (needs a Linux host)'; SKIPPED=$((SKIPPED + 1)); fi
# `wa <verb> --help` runs nothing (Fable 23/11: `wa update --help` ran a local update). Every acting verb the
# tree declares, driven on this host, its own scratch home and database.
gate_run bash scripts/test-cli-help.sh

# THE MODEL-FACING SURFACE, MEASURED BEFORE THE RELEASE GOES OUT (item model-facing-changes-are-measured, Victor 25/11).
# It runs ONE fixed task set against two commits and prints one table of request, prompt, tool, tool-result, token, round
# and wall-time numbers with a better/same/worse mark per cell; any worse cell outside wall time fails. The release gate
# is where it belongs and not the fast path: three tasks x two trees cost ~4 minutes, which is a release concern, and the
# question it answers ("did this make things worse for the model?") is asked once per release, not once per landing.
gate_run bash scripts/test-model-facing-diff.sh
# The channel STEP, end to end: the real step, the real publisher and the real builder (the build and gh stand
# in) - the join that failed on release F (23/11). Needs a Linux host, the same fixtures, a scratch vault.
if [ "$(uname -s)" = Linux ]; then gate_run bash scripts/test-release-channel-e2e.sh
else echo 'SKIP: release channel step end-to-end row (needs a Linux host)'; SKIPPED=$((SKIPPED + 1)); fi
if [ "$(uname -s)" = Linux ]; then gate_run bash scripts/test-linux-release-fetch.sh
else echo 'SKIP: Linux release channel fixture (needs a Linux host)'; SKIPPED=$((SKIPPED + 1)); fi
# The one-command installer (scripts/install.sh): the platform matrix, the channel per platform, the
# installer pin, and install -> update -> rollback through the front door against file: fixtures.
# Same fixtures as above, so it is Linux-only for the same reason.
if [ "$(uname -s)" = Linux ]; then gate_run bash scripts/test-install.sh
else echo 'SKIP: installer front door fixture (needs a Linux host)'; SKIPPED=$((SKIPPED + 1)); fi
case "$(uname -o 2>/dev/null || true)" in
  Android) ;;
  *) SKIPPED=$((SKIPPED + 1)) ;;
esac

# The UI tests are JS and run outside the embedded interpreter, so they need node
# and they need the repo root as cwd (they read ui/app.js from disk). A test that does
# not run must not look like one that passed, so a skip is counted and asked for: if
# node is missing the suite says so and the verdict counts it.
gate_phase_begin ui-js
if [ "${WASM_AGENT_SKIP_UI_TESTS:-}" = "1" ]; then
  echo "ui tests skipped by request (WASM_AGENT_SKIP_UI_TESTS=1)"
  SKIPPED=$((SKIPPED + 1))
elif command -v node >/dev/null 2>&1; then
  CHECK_OUTPUT="$(git rev-parse --git-path wa-gate-ui-js)"
  command -v cygpath >/dev/null 2>&1 && CHECK_OUTPUT="$(cygpath -w "$CHECK_OUTPUT")"
  node scripts/gate-check.mjs run ui-js --jobs "${WA_CHECK_JOBS:-1}" --output "$CHECK_OUTPUT"
  echo "ui tests ok"
else
  echo "ui tests SKIPPED - node not on PATH"
  SKIPPED=$((SKIPPED + 1))
fi
# The window's own harness drives a real headless browser, so it needs PowerShell and Edge or
# Chrome. It sees the page as rendered and used to sit outside this
# gate, so a green gate could say "ui tests ok" while it was failing. A machine that cannot run
# it says so and counts the skip, rather than reporting a pass it did not earn.
gate_phase_begin ui-browser
# Independent of the PowerShell harness: the terminal fixture uses Node and a
# private Chromium profile. Only the no-browser result is optional.
if [ "${WASM_AGENT_SKIP_UI_BROWSER:-}" != 1 ]; then
  gate_run node tests/test-omni-surface.mjs --if-available || {
    rc=$?
    [ "$rc" = 77 ] || exit "$rc"
    echo 'SKIP: terminal surface needs Chromium'
    SKIPPED=$((SKIPPED + 1))
  }
fi
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    if [ -f scripts/test-recovery-two-window.cjs ]; then
      run_proof_fixture recoveryWindows 13 node scripts/test-recovery-two-window.cjs "$BIN"
      run_proof_fixture recoveryWindows 13 node scripts/test-recovery-two-window.cjs "$BIN" --embedded
      run_proof_fixture nativeChildBrowser 63 node scripts/test-native-child-browser.cjs "$BIN"
      run_proof_fixture nativeChildBrowser 63 node scripts/test-native-child-browser.cjs "$BIN" --embedded
    else
      echo "two-window recovery proof SKIPPED - primary recovery fixture absent from this producer tree"
      SKIPPED=$((SKIPPED + 1))
    fi ;;
  *) echo "two-window recovery proof SKIPPED - Windows Chromium integration fixture"; SKIPPED=$((SKIPPED + 1)) ;;
esac
if [ "${WASM_AGENT_SKIP_UI_BROWSER:-}" = "1" ]; then
  echo "ui browser harness skipped by request (WASM_AGENT_SKIP_UI_BROWSER=1)"
  SKIPPED=$((SKIPPED + 1))
elif command -v powershell >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  if ui_out=$(powershell -NoProfile -ExecutionPolicy Bypass -File scripts/test-ui.ps1 2>&1); then
    printf '%s\n' "$ui_out" | tail -1
    node scripts/test-coordinator-steps.cjs
  elif printf '%s' "$ui_out" | grep -q "no Edge or Chrome found"; then
    echo "ui browser harness SKIPPED - no Edge or Chrome on this machine"
    SKIPPED=$((SKIPPED + 1))
  else
    echo "FAIL scripts/test-ui.ps1"
    printf '%s\n' "$ui_out" | tail -6
    exit 1
  fi
else
  echo "ui browser harness SKIPPED - powershell or node not on PATH"
  SKIPPED=$((SKIPPED + 1))
fi
gate_phase_summary
if [ "$SKIPPED" -gt 0 ]; then
  echo "smoke ok ($SKIPPED skipped)"
else
  echo "smoke ok"
fi

#!/usr/bin/env bash
# The fast path: the day-to-day check before landing a change. Minutes, not the gate's ~50.
#
#   bash scripts/fast.sh [--jobs N] [--all-rust] [--docker] [--binary]
#   WA_FAST_ROWS=<file> bash scripts/fast.sh   # only the Lua rows a planned round's changes touch
#   WA_FAST_ROWS=<check name> bash scripts/fast.sh   # that check alone (names or a file; rows and checks mix)
#                                              # (scripts/lib/fast-rows.sh; the always-on core rows and,
#                                              # of the checks, the named core and every check the diff
#                                              # reaches, an unknown row refuses)
#
# What it runs, in parallel where it can:
#   1. every scripts/test-*.lua not listed in scripts/fast-path.exclude, each with its own scratch home and
#      ledger (hermetic: no node, no network, no shared state);
#   2. Rust unit tests for the crates this change touches (vs the merge base with origin/main, plus the
#      working tree); --all-rust runs every crate. wa-sentinel runs single-threaded (its tests share
#      process-wide environment);
#   3. contract checks: prompt docs in sync with the code; the instruction files; the landing queue; and
#      the two checks the landing baseline rests on (scripts/test-landing-baseline.mjs judges a run by
#      name, scripts/test-fast-environment.mjs proves a fork failure is the machine and not the code),
#      plus the WIT seam's own two (scripts/wit-lint.sh judges wit/, scripts/test-wit-lint.sh judges the
#      judge);
#   4. the build time of every crate and component this run compiled, printed in the summary:
#      measured and reported, never gated (ARCHITECTURE.md, "Modules over the monolith"). A crate's
#      number is its 'cargo test --no-run' in the tests' own profile - the compile the row below then
#      reuses - not a separate release build;
#   5. the module map: per module its size, its build time and the `win` line from its manifest, the
#      co-change pairs that should merge, and the split/merge decision record the cooldown reads -
#      printed in the summary as FLAGS and never gated (scripts/module-report.mjs).
#
# Before any of that it builds the components the Lua rows need (`graph`, `hooks`, `memory`, `selfloop`,
# `mesh`) from this tree, pinned the way a deploy installs them, and gives each row a component directory
# inside its own home. A row gets the artifact it names installed there and switched on, so the seam suites
# RUN; a machine that cannot build one gets `SKIP <test>: <reason>`, and those reasons are printed under the
# counts. Two invariants are enforced, not hoped for: a row that names a component and still reports it
# missing is a FAIL, and so is a `scripts/test-fast-row-environment.lua` that does not confirm - from inside
# the node - that the variables this runner sets arrived. Why each row cannot share one directory is in the
# block itself.
#
# WHICH BINARY. Every run's first line names the `wa` the rows will run, its build commit, this tree's
# commit and the verdict (`fresh`, `stale`, `unknown`), and the tree's own binary wins over anything on
# PATH - three sessions were green against the canonical checkout's binary while their own tree was
# never loaded (scripts/lib/fast-binary.sh has the measurements). A missing or stale tree binary is
# built, stamped with this commit and with the prepared code-mode assets; when it cannot be, the run
# stops with `stale_binary` and the command that builds it. `--binary` prints that resolution and exits.
#
# A check that cannot run here (no node, no cargo) is reported SKIPPED and counted, never passed.
# The full gate (scripts/test.sh) is the nightly job, not a landing requirement (AGENTS.md).
# --docker runs the whole fast path inside the sandbox image (a laptop with no wa binary).
#
# PARALLELISM. Default is `nproc` capped at 4 on Windows/MSYS (8 elsewhere), and WA_FAST_JOBS or
# --jobs overrides it. Measured on wasm_the_first, 2026-11-10: under three or four concurrent sessions
# the suite produced `cannot fork: Input/output error`, `CreateProcessW failed ... errno 5` and exits
# 125/126 - the process spawns, not the code. A landing was rolled back for one of them, and the same
# starvation is the attributed cause of a ten-minute `relay_busy` outage. A row that fails that way is
# classified by scripts/lib/fast-environment.sh and retried ONCE, alone, before it is reported; if it
# still cannot run, the fast path exits 3 ("the machine, not the tree") and the landing queue treats
# that as retry-later rather than as a verdict on the branch.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh" && wa_git_isolate
# ^ EVERY ROW THIS RUNNER STARTS INHERITS A CLEAN GIT ENVIRONMENT (27/11): one owner clears it before the first row.
jobs=${WA_FAST_JOBS:-}; all_rust=0; docker_mode=0; binary_only=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs) jobs=${2:?}; shift 2 ;;
    --all-rust) all_rust=1; shift ;;
    --docker) docker_mode=1; shift ;;
    --binary) binary_only=1; shift ;;
    -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "fast: unknown option $1" >&2; exit 2 ;;
  esac
done
# THE TEMP FLOOR COMES FIRST (item 4 of the tests-clean-their-tmp round, 23/11).
#
# /tmp on this node is a 16 G tmpfs with a per-user quota, and it ran out three times in one day; each time a
# verdict was LOST: main-health red on ENOSPC (22808bc8), and the row 'regenerate' dying on "fatal: unable to
# write loose object file: Disk quota exceeded" (2104a4d8 07:36Z). A run that cannot write its scratch
# reports a red about the MACHINE, and this runner's output is read as a verdict about the TREE - by a
# landing, by a mission and by scripts/main-health.sh, which copies the failed rows into its verdict. So the
# question is asked here, before anything is built and before the first row is spawned, and it is answered by
# a refusal (exit 2) that nothing downstream can count as a failed row. "Unknown is not yes": a machine whose
# free space cannot be measured is refused too, by the same path.
. "$ROOT/scripts/lib/temp-floor.sh"
. "$ROOT/scripts/lib/fast-cargo-lock.sh"
# A ROW RUNS THE INSTALLED TOOL, NEVER THE ONE A SHIM WOULD FETCH (06/12): main was red for a night, and no
# release could be cut, because rows under a scratch HOME reached the node shim and it downloaded a new node
# instead of running the installed one. Resolved once here, before anything starts a row.
. "$ROOT/scripts/lib/tool-pin.sh"
wa_tool_pin node
# On stderr: the FIRST stdout line of this script is the binary resolution, and a row holds it to that.
echo "fast: tool $WA_TOOL_PIN_LINE" >&2
if ! tmp_note=$(wa_tmp_floor_check /tmp "${TMPDIR:-}"); then
  case "$tmp_note" in
    tmp_unknown:*) tmp_code=tmp_unknown ;;
    *) tmp_code=tmp_low ;;
  esac
  echo "fast: refused(${tmp_code:-tmp_low}): $tmp_note. Nothing was run: a red caused by a full disk is a fact about the machine and never about this tree." >&2
  exit 2
fi

if [ -z "$jobs" ]; then
  jobs=$(nproc 2>/dev/null || echo 4)
  # The fork ceiling is per machine, not per process: the cap leaves room for the sessions this node is
  # running for, and a row that hits the wall is retried serially below instead of reporting a code
  # failure nobody can fix.
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) cap=4 ;;
    *) cap=8 ;;
  esac
  [ "$jobs" -gt "$cap" ] 2>/dev/null && jobs=$cap
fi
. "$ROOT/scripts/lib/fast-environment.sh"
# THE NODE'S OWN RECORD OF ITS BUILD ENVIRONMENT (items 3 and 6 of the node-ops round). One file -
# <home>/.wasm-agent/build.env - names the toolchain directories, zig, the target-dir policy and the
# wasi-sdk; scripts/lib/build-requirements.sh is the ONE reader of it, and this run reads it the same way
# deploy.sh, mission.sh and wa land do instead of guessing from the ambient environment. A key no build
# reads is a REFUSAL here (it looks applied and is not, and a machine can spend a day believing it set a
# toolchain directory nothing looked at); a MISSING record is not (the ambient environment is exactly what
# this runner used before it existed).
#
# RE-MEASURED 22/11 on main a8cd5348: this read was ABSENT - looking for build_env or build-requirements in
# scripts/fast.sh answered NOTHING - while scripts/test-build-env.sh (wired at scripts/test.sh:1001) asserts
# it, so the gate failed with "scripts/fast.sh with an unknown record key exited 0, not 2": the runner that
# gates a node applied none of the record the deploy on that same node had applied.
#
# IT IS APPLIED HERE AND *REPORTED* AFTER THE BANNER (measured 22/11): `wa_build_env` must run before
# `fast_binary_plan`, which builds this tree's binary and needs the record's toolchain on PATH - but the run's
# FIRST line is the binary resolution (scripts/test-fast-binary.mjs: the first line of `fast.sh --binary`),
# so the record's own lines are held here and echoed below that banner instead of in front of it.
. "$ROOT/scripts/lib/build-requirements.sh"
if build_env_note="$(wa_build_env_audit 2>&1)"; then
  BUILD_RECORD_NOTE="$(printf '%s\n' "$build_env_note" | head -1)"
else
  printf '%s\n' "$build_env_note" >&2
  echo "fast: refused($(printf '%s\n' "$build_env_note" | sed -n 's/^problem //p' | tail -1)): the build record names a setting no build reads, so a machine could spend a day believing it set a toolchain directory nothing looked at. Remove that line, or add it to WA_BUILD_ENV_KEYS with the face that consumes it. Nothing was run." >&2
  exit 2
fi
# The same function deploy.sh uses: it puts the record's toolchain directories on PATH (appended, so the
# caller's PATH still wins) and is a no-op when the record names none.
if ! wa_build_env; then
  echo "fast: refused(build_env_incomplete): the build record names a directory that is not there; the refusal above names it and the one line that fixes it. Nothing was run." >&2
  exit 2
fi
BUILD_RECORD_KEYS=""
for entry in WA_BUILD_ZIG WASI_SDK_PATH WA_BUILD_CARGO_TARGET; do
  eval "value=\${$entry:-}"
  [ -n "$value" ] && BUILD_RECORD_KEYS="$BUILD_RECORD_KEYS$entry=$value\n"
done
# ---- the environment a row must never inherit --------------------------------------------------------
# Measured, speed.log: a fixture set WASM_AGENT_LLM_BASE_URL to a dead port and was answered by the
# operator's REAL provider, because the child inherited WASM_AGENT_VAULT_URL from the session and
# `provider.providers()` prefers the vault's route over any base-URL variable on purpose (docs/VAULT.md).
# A test made a model call with the operator's credentials and nothing said so.
#
# So this run starts by removing every variable that can point a process at a vault, before any row, any
# cargo test and any node check is spawned. The names travel to each Lua row as `WA_FAST_CLEARED`, and
# `scripts/test-fast-row-environment.lua` fails by name if a row still sees one - the runner's promise,
# checked from inside the node instead of trusted here. `scripts/lib/test-provider.lua` is the other
# half for a fixture reached by hand.
WA_FAST_CLEARED_VARS="WASM_AGENT_VAULT_URL WASM_AGENT_VAULT_DIR WASM_AGENT_VAULT_KEYSTORE WASM_AGENT_VAULT_PASSPHRASE"
for name in $WA_FAST_CLEARED_VARS; do unset "$name"; done
WA_FAST_CLEARED=$(printf '%s' "$WA_FAST_CLEARED_VARS" | tr ' ' ',')
export WA_FAST_CLEARED

# The parallel rows run in `bash -c` workers, so the classifier they use has to travel with them.
export WA_FAST_ENVIRONMENT_SIGNATURES
export -f wa_environment_reason wa_environment_kind last_line_of 2>/dev/null || true
# The per-row watchdog (scripts/lib/fast-watchdog.sh): a row gets its OWN PROCESS GROUP, so a deadline
# that passes kills every child it forked, not just the one process timeout knows about, and the hung row
# is NAMED instead of reporting a bare exit 124 that reads exactly like a failed assertion.
. "$ROOT/scripts/lib/fast-watchdog.sh"
export -f wa_fast_watchdog wa_watchdog_hung 2>/dev/null || true
# The exec of one Lua row, in the only order that works (scripts/lib/fast-row-exec.sh): the watchdog
# OUTERMOST - env cannot exec a shell function, which is exit 127 on every row.
. "$ROOT/scripts/lib/fast-row-exec.sh"
export -f wa_fast_row_exec wa_row_unset_flags 2>/dev/null || true
export -f wa_fast_row_seconds 2>/dev/null || true

# ---- the binary -------------------------------------------------------------------------------------
# Which `wa` the rows run is a fact about the verdicts, not a detail: see scripts/lib/fast-binary.sh for
# the measured failure (three sessions green against the canonical checkout's binary while their own
# tree was never loaded). The FIRST line of every run names the binary, its build commit, this tree's
# commit and the verdict; the tree's own binary wins over anything on PATH, and when it is missing or
# stale it is built, or the run stops by name - it never grades another commit silently.
. "$ROOT/scripts/lib/fast-binary.sh"
fast_binary_plan
if [ "$docker_mode" = 1 ] || [ "${FAST_BIN_ACTION:-}" = docker ]; then
  [ -z "${DOCKER_HOST:-}" ] && [ -S "/run/user/$(id -u)/docker.sock" ] && export DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock"
  image=${WA_FAST_IMAGE:-wasm-agent-sandbox:local}
  if command -v docker >/dev/null 2>&1 && docker image inspect "$image" >/dev/null 2>&1; then
    # Still one named first line: inside the image the rows run that node, so the image is the binary.
    printf 'fast: binary %s (docker: %s)\n' "$image" "${FAST_BIN_WHY:---docker asked for the sandbox image}"
    host_timings=$(git rev-parse --absolute-git-dir)/wa-fast-timings.tsv; touch "$host_timings"
    exec docker run --rm --user 0 -v "$ROOT:/t:ro" -v "$host_timings:/t/.git/wa-fast-timings.tsv" -w /t -e WA_FAST_IN_DOCKER=1 "$image" bash scripts/fast.sh --jobs "$jobs" $([ "$all_rust" = 1 ] && echo --all-rust)
  fi
  if [ "$docker_mode" = 1 ]; then
    echo "fast: --docker asked for the sandbox image and it is not here; cannot run" >&2
    exit 2
  fi
  echo "fast: no wa binary (WA_BIN, PATH, ~/.local/bin, rust/target/release) and no sandbox image; cannot run" >&2
  exit 2
fi
if [ "$binary_only" = 1 ]; then fast_binary_banner; exit 0; fi
# The banner first, then the build it announces: one line that says which binary this run is about,
# and only then the minutes of work.
fast_binary_banner
# NO CARGO FOR A TREE WHOSE COMPILED INPUTS A BINARY ALREADY HAS (07/12). The plan answered `staged`: nothing the
# binary COMPILES differs, only Lua it would otherwise embed. So the tree's Lua is staged beside the binary and the
# binary itself verifies it (scripts/lib/fast-binary.sh, fast_binary_stage_lua); every row inherits WA_LUA_TREE.
# A staging the binary does not accept is not an error of the branch: the run builds, as it always did.
if [ "${FAST_BIN_ACTION:-}" = stage ]; then
  if fast_binary_stage_lua; then
    FAST_BIN_ACTION=use
    echo "fast: staged this tree's Lua beside the binary instead of compiling it in: ${FAST_LUA_TREE_FILES} file(s) in ${FAST_LUA_TREE_SECONDS}s at ${FAST_LUA_TREE} (${FAST_LUA_TREE_CHECK}); 0 cargo invocations for the binary"
  else
    echo "fast: this tree's Lua could not be staged beside $FAST_BIN (${FAST_BIN_STAGE_WHY:-no reason given}); building the tree's binary instead"
    FAST_BIN_ACTION=build; FAST_BIN_VERDICT=stale
  fi
fi
if [ "${FAST_BIN_ACTION:-}" = build ]; then
  if ! fast_binary_build; then
    fast_binary_refuse
  fi
  fast_binary_banner
fi
if [ "${FAST_BIN_ACTION:-}" = refuse ]; then fast_binary_refuse; fi
# THE RECORD'S OWN LINES, AFTER THE BANNER (item 3/6). The run's FIRST line is the binary resolution by
# contract (scripts/test-fast-binary.mjs reads it) and a stale binary prints its banner again after the
# build, so what the record applied is said HERE, once the banner block is done - measured 22/11: printed
# before it, the record line was the run's first line and the contract was broken where no check looks.
echo "fast: build record: $BUILD_RECORD_NOTE"
[ -n "$BUILD_RECORD_KEYS" ] && printf '%b' "$BUILD_RECORD_KEYS"
# ---- the one build root ------------------------------------------------------------------------------
# Every cargo invocation this run makes - the rows' `cargo test`, the components, a build a row does for
# itself - writes into the node's ONE build root, this tree's child of it (`docs/ONEROOT.md`), and the
# sweep runs BEFORE the first of them so nothing new is spent while another layout's target dir is still
# on the disk. The sweep prints what it reclaimed and the cap prints what it holds; both are on the run's
# own output, next to the rest of the environment facts, because "how much build space is this node
# using" was the question nobody could answer on 13/11 (73 folders, ~196 GB).
. "$ROOT/scripts/lib/build-target.sh"
fast_build_target=$(wa_build_target "$ROOT" 2>/dev/null) || fast_build_target=''
if [ -n "$fast_build_target" ]; then
  wa_build_prepare "$ROOT" >/dev/null
  case "$fast_build_target" in
    [A-Za-z]:[\\/]*) : ;;
    *) [ "$(command -v cygpath 2>/dev/null)" ] && fast_build_target=$(cygpath -w "$fast_build_target") ;;
  esac
  echo "fast: build root $fast_build_target ($(du -sh "$fast_build_target" 2>/dev/null | cut -f1 || echo unmeasured) of a $(wa_build_human "$(wa_build_cap_bytes)") cap)"
  # A SUITE RUN HOLDS ITS BUILD DIR FOR AS LONG AS IT RUNS (amendment 02/12 12:46Z). This is the same shape as a
  # health run - build at the start, then rows for ten to twenty minutes out of that directory - and another
  # prove's cap evicts it the same way it evicted health's (02/12: 511 of 659 rows, and the next victim would have
  # been a door proof, read as 500 reds of a branch). So every run writes its own hold entry (per pid, with its
  # start time) and clears it on exit; the deleters ask wa_build_held before anything goes.
  # wa-fast-build-hold: begin
  # Run in this shell: command substitution records an already-exited subshell's BASHPID.
  if ! wa_build_hold_write "$fast_build_target" "fast run in $ROOT (pid $$)" >/dev/null; then
    echo "fast: cannot hold build target $fast_build_target; refusing to run unprotected" >&2
    exit 3
  fi
  fast_build_hold=1
  echo "fast: holding $fast_build_target for this run (a deleter skips a held dir)"
  # wa-fast-build-hold: end
  # NOT exported: a row inherits what it is given, and `CARGO_TARGET_DIR` in a row's environment means
  # "the caller named this directory" to `scripts/lib/fast-binary.sh` - the row would then resolve the
  # fast path against this run's build dir instead of its own fixture (measured on this branch: the
  # `fast-binary` check failed exactly there). The cargo rows below get it named explicitly instead.
fi
case "${FAST_BIN_CODEMODE:-unknown}" in
  no) echo "fast: this binary has no code-mode assets; the rows that need them: $(fast_binary_rows_needing_assets)" ;;
  unknown) echo "fast: this binary does not report code-mode assets; a row that needs them says so by name" ;;
esac
bin="$FAST_BIN"
# THE BINARY THIS RUN RESOLVED, KEPT APART FROM THE COPY IT PINS (2026-12-03). `bin` is reassigned below to
# the pinned copy inside this run's own scratch ($work/bin/wa, scripts/lib/fast-pin.sh) so no row can execute
# anything else - and that scratch is deleted on exit (the trap at the end of this file). Recording THAT path
# as the run's binary made the reader of the record judge a file that is always gone by then: MEASURED 02/12
# and 03/12, main-health wrote "not judged: the binary this run measured (...) went away while it ran" for a
# run with a red row, twice, while nothing had touched the run. `bin_resolved` outlives the run, and it is
# what the record names.
bin_resolved="$bin"
# THE TERMINAL PROGRAM (mission wa-term-own-program, the last slice). The node DRAWS THROUGH IT: since
# the in-process transcript was deleted, every `wa chat` in every row below attaches to `wa-term`, and a
# row that cannot find it refuses by name instead of drawing. So it is built here, unconditionally,
# beside the binary under test - the pair an install ships - and BEFORE any row runs: the Rust section
# below builds it too, but that section is skipped when a change touches no Rust file, which would leave
# every chat row on a stale or missing program.
if [ "${WA_FAST_IN_DOCKER:-}" != 1 ] && command -v cargo >/dev/null 2>&1; then
  program_dir=$(dirname "$bin")
  if [ ! -x "$program_dir/wa-term" ] || [ "$program_dir/wa-term" -ot "$ROOT/rust/wa-term/src/transcript.rs" ]; then
    echo "fast: building the terminal program (wa-term) beside $bin"
    ( cd "$ROOT/rust" && WA_CODEMODE_ALLOW_EMPTY=1 CARGO_TARGET_DIR="$(dirname "$program_dir")" cargo build --release --offline -p wa-term --bin wa-term ) >"${work:-${TMPDIR:-/tmp}}/build-wa-term-early.log" 2>&1 \
      || echo "fast: the terminal program did not build; the rows that need it say so by name (${work:-${TMPDIR:-/tmp}}/build-wa-term-early.log)"
  fi
fi
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
# Milliseconds, portably. `date +%s%N` is a GNU extension: on BSD/macOS it prints a literal 'N', and
# inside $(( )) that is a shell error rather than a duration, so every row time in this file was wrong
# there. scripts/lib/build-target.sh:wa_build_now_ms answers the same question for the build scripts;
# the fast path keeps its own copy (it does not source that file's build machinery) and EXPORTS it,
# because the Lua rows run in an xargs child.
fast_now_ms() {
  local ns
  ns=$(date +%s%N 2>/dev/null)
  case "$ns" in ''|*[!0-9]*) printf '%s' "$(( $(date +%s) * 1000 ))" ;; *) printf '%s' "$(( ns / 1000000 ))" ;; esac
}
export -f fast_now_ms
started=$(date +%s)
# THE RUN'S OWN SCRATCH ROOT MUST BE OUTSIDE THE OPERATOR STORE (item 0, measured on this node).
#
# This node sets TMPDIR=/home/<user>/.wasm-agent/tmp (measured 19/11), so a plain mktemp under TMPDIR made
# every row's home a directory INSIDE the operator's own store, and the four rows that check their home with
# scripts/lib/scratch-home.sh refused it - correctly, and by name:
#   REFUSED test-backup-restore: WASM_AGENT_HOME (.../tmp/wa-fast-XXXX/h.YYY) is inside the operator store
# They were the only 4 failures in a 254-row run whose cause was the RUNNER, not the rows.
. scripts/lib/scratch-home.sh
if ! scratch_root=$(wa_scratch_root wa-fast); then
  echo "fast: no scratch root outside the operator store; set WA_TEST_ROOT=<a directory outside it>" >&2
  exit 2
fi
# AN INTERRUPTED RUN CLEANS ITS SCRATCH ON THE NEXT START (review item 4). The trap below only runs when
# THIS process exits; a run that was OOM-killed or cancelled left its work dir behind, and this session
# own leftovers were 1.4 GB of them.
#
# A LIVE RUN IS NEVER RECLAIMED (review SHOULD, and it is a real race). The first shape asked
# "kill -0 <pid>", and kill -0 is not the same question: a pid in ANOTHER PID NAMESPACE answers EPERM,
# which this code read as "gone" - it would have deleted the work dir of a run that was still working.
# Nor can a pid be trusted on its own: pids are reused. So the owner holds an EXCLUSIVE flock on
# <workdir>/lock for its whole life, and a start reclaims a directory only when it can TAKE that lock
# (flock -n). A running owner holds it, so the lock cannot be taken; a killed owner's lock is released by
# the kernel, so the next start takes it and removes the directory. No pid, no EPERM, no reuse window.
for stale in "$scratch_root"/wa-fast-*; do
  [ -d "$stale" ] || continue
  [ -f "$stale/pid" ] || continue
  # ONE QUESTION, ONE FUNCTION (2026-12-03): scripts/lib/scratch-home.sh, wa_scratch_live - the SAME held-flock
  # test this loop used to spell inline, -n and never a wait. Every sweeper asks it, so a directory a live run
  # measures from cannot be deleted by a sweeper that answered the question its own way.
  if wa_scratch_live "$stale"; then
    echo "fast: left $stale alone (a live run holds its lock)"
    continue
  fi
  stale_pid=$(cat "$stale/pid" 2>/dev/null)
  rm -rf "$stale" 2>/dev/null && echo "fast: reclaimed $stale (pid ${stale_pid:-unknown} released its lock: an interrupted run)"
done
work=$(mktemp -d "$scratch_root/wa-fast-XXXXXX")
# THE OWNER'S LOCK COMES BEFORE THE PID (review r2, A3 - a real race in the shape I wrote first).
#
# The order was: write pid, then open+flock lock. Between those two lines the directory has a pid and NO
# holder, so a concurrent start's reclaim loop saw a pid, took the lock, and rm -rf'd a directory whose
# owner was alive and about to lock it. The pid is not what protects a run - the LOCK is - so the lock is
# taken first and the pid is written only once this process provably holds it. A reclaim therefore can
# never see "pid exists, nobody holds the lock" for a live run: if the pid file is there, the lock was
# already held when it was written.
# NO `2>/dev/null` ON THIS LINE (Fable, 24/11). `exec` with only redirections applies them to the shell
# for the rest of its life, so the `2>/dev/null` that used to sit here silenced EVERY later message of the
# run - including the runner's own "fast: narrowed run REFUSED by <file>: ... is not a row this run can
# execute", which left a plan that named one bad row looking like a silent exit 2 in eight seconds.
# MEASURED 24/11: three runs of a narrowed plan naming scripts/test-update-treeless.lua (excluded by
# scripts/fast-path.exclude) printed nothing on either stream and returned 2. If the lock cannot be
# opened, bash says so and the flock below refuses by name; a run that cannot say why it stopped is the
# defect this line was part of.
exec 8>>"$work/lock" || true
if flock -n 8 2>/dev/null; then
  printf '%s\n' "$$" > "$work/pid" 2>/dev/null || true
else
  # Cannot lock a directory we just made: say so rather than run unprotected. A run whose scratch cannot
  # be claimed is a machine problem, and it must not look like a normal start.
  echo "fast: refused(scratch_unlocked): cannot take the owner lock in $work; a concurrent run could reclaim this directory. Nothing was run." >&2
  rm -rf "$work" 2>/dev/null
  exit 2
fi

# EVERY ROW EXECUTES A PINNED COPY OF WHAT THIS RUN BUILT (mission three-flakies-at-the-source, second commit: the
# mcp suite lost its own fresh binary mid-run at 15:00:41Z and 76 Lua rows answered `env: .../release/wa: No such
# file or directory`). The build has just happened - the tree's binary above and its wa-term companion beside it -
# so they are copied ONCE into this run's own scratch ($work/bin, cp --reflink=auto: free on btrfs, a real copy
# elsewhere) and every row's path from here on points there. A cap eviction, a cargo relink, another run's build in
# the same (per-worktree) build root, or a hand can then no longer take a binary from a running suite.
# scripts/lib/fast-pin.sh carries the measurement and the list.
. "$ROOT/scripts/lib/fast-pin.sh"
# NOT IN $( ): the function sets this shell's WA_FAST_PINNED (a command substitution is a subshell and would hand
# back an empty path - measured, the first run of this block died on `WA_FAST_PINNED_FILES: unbound variable`).
if wa_fast_pin_run "$work" "$bin" "$(dirname -- "$bin")" && [ -n "${WA_FAST_PINNED:-}" ]; then
  bin=$WA_FAST_PINNED
  echo "fast: rows execute a pinned copy of what this run built: $bin ($WA_FAST_PINNED_FILES file(s), $((WA_FAST_PINNED_BYTES / 1024))k - nothing outside this run can take one from it)"
else
  echo "fast: refused(pin_failed): this run could not pin the binary it built, so no row will execute an unpinned path" >&2
  exit 2
fi
# A FAILED ROW'S EVIDENCE OUTLIVES THE RUN (item 3 of the harness-fixes-2 round, extended 23/11).
#
# The scratch work dir is deleted on exit - that is why the reclaim above exists - so a failed row's own
# output died with it, and the landing gate (lua/core/land.lua) could only report the one line it had
# already copied. Three gaps were measured on 23/11, when two /undo pty rows failed in every fast.sh run
# and passed when run by hand:
#   * only `$work/logs/*.log` was kept, and a `check` row logs to `$work/check-<name>.log` - so a pty
#     row's log was never kept at all, however the caller named a directory;
#   * the directory a row KEEPS ITSELF ("scratch kept for diagnosis: <dir>") lived under `$work/tmp` and
#     was deleted with it, so the evidence the row pointed at was already gone when anyone read it;
#   * with no `WA_FAST_KEEP_LOGS` (a hand run, a health run that forgot it) nothing was kept at all.
#
# So: every failed row's log, the first line the row itself marked as a failure, and every directory a row
# kept for diagnosis are copied BEFORE the cleanup, into the caller's directory when it named one and into
# the worktree's own git dir otherwise. The default footprint is bounded (the last five runs), and a live
# run's scratch is never reclaimed by another (the owner lock above).
wa_fast_evidence_dir() {
  if [ -n "${WA_FAST_KEEP_LOGS:-}" ]; then printf '%s' "$WA_FAST_KEEP_LOGS"; return 0; fi
  local gd
  gd=$(cd "$ROOT" && git rev-parse --absolute-git-dir 2>/dev/null) || gd=''
  [ -n "$gd" ] || return 1
  printf '%s' "$gd/wa-fast-evidence/$(date +%Y%m%dT%H%M%SZ)-$$"
}
# The log a row writes, of either kind: a `check` row (a pty row) writes check-<name>.log, a Lua row writes
# logs/<its file>.log. Only the FAILED rows are asked for: a green row's log is not evidence, and copying
# every row's log made 85 files for 6 failures (measured on this change's own first fast.sh run).
wa_fast_row_logs() { # <row name>... plus every Lua row that failed in this run
  local name log
  for name in "$@"; do
    [ -n "$name" ] || continue
    for log in "$work/check-$name.log" "$work/logs/$(basename "$name").log"; do
      [ -f "$log" ] || continue
      printf '%s\n' "$log"
    done
  done
  # A FAILED LUA ROW IS EVIDENCE TOO (mission speed-board-landing-kinds, 23/11). The list this function is
  # handed is built by check(), the SHELL row recorder, so a Lua row that failed was never on it and its
  # log - the only record of WHICH checks failed - died with the scratch directory: main-health could
  # report 'speed-board: 5 FAIL of 30' and nothing about the five. The runner own table ($work/lua.tsv:
  # exit, ms, script, verdict line, kind) is written by run_lua and outlives the rows, so the failed
  # scripts are read from it. The caller de-duplicates: a row named by both lists is copied once.
  [ -n "${work:-}" ] && [ -s "$work/lua.tsv" ] || return 0
  awk -F'\t' '$1 != 0 { print $3 }' "$work/lua.tsv" 2>/dev/null | while IFS= read -r name; do
    [ -n "$name" ] || continue
    log="$work/logs/$(basename "$name").log"
    [ -f "$log" ] && printf '%s\n' "$log"
  done
}
wa_fast_keep_failed_logs() {
  [ "${fails:-0}" -gt 0 ] || return 0
  # One declaration per counter, and each with its =0 on the same statement: scripts/test-fast-counters.sh
  # reads the shipped file for `(^|; |local )<name>=[0-9]`, and a counter packed into a shared `local`
  # list ("local a b kept=0") is invisible to it - it read this one as never initialised.
  local kept=0
  local dirs=0
  local dir log named
  dir=$(wa_fast_evidence_dir) || { echo "fast: refused(keep_evidence_nowhere): no git dir to keep the failed rows' evidence in" >&2; return 0; }
  mkdir -p "$dir" 2>/dev/null || { echo "fast: refused(keep_evidence_unwritable): cannot keep the failed rows' evidence in $dir" >&2; return 0; }
  while IFS= read -r log; do
    cp "$log" "$dir/$(basename "$log")" 2>/dev/null && kept=$((kept + 1))
    # The directory the row kept for diagnosis, copied while it still exists.
    while IFS= read -r named; do
      named=${named#*kept for diagnosis: }; named=${named%% *}
      [ -n "$named" ] && [ -d "$named" ] || continue
      cp -a "$named" "$dir/$(basename "$named")" 2>/dev/null && dirs=$((dirs + 1))
    done < <(grep -o 'kept for diagnosis: [^ ]*' "$log" 2>/dev/null)
  done < <(wa_fast_row_logs ${failed_rows:-} | awk '!seen[$0]++')
  # One file that answers "what failed" without opening a log per row.
  : > "$dir/failures.txt" 2>/dev/null || true
  while IFS= read -r log; do
    { wa_fast_row_failure_lines "$log"; last_line_of "$log"; } | while IFS= read -r named; do
      [ -n "$named" ] && printf '%s: %s\n' "$(basename "$log")" "$named"
    done >> "$dir/failures.txt" 2>/dev/null || true
  done < <(wa_fast_row_logs ${failed_rows:-} | awk '!seen[$0]++')
  echo "fast: kept $kept failed row log(s) and $dirs scratch dir(s) in $dir (what failed: $dir/failures.txt)"
  # The default location is bounded: keep the five newest runs, so a broken main cannot fill the disk.
  if [ -z "${WA_FAST_KEEP_LOGS:-}" ]; then
    local root; root=$(dirname "$dir")
    ls -1dt "$root"/*/ 2>/dev/null | tail -n +6 | while IFS= read -r named; do rm -rf "$named" 2>/dev/null; done
  fi
  # The keeper's own status is not the run's verdict: it runs from the EXIT trap, and a prune that found
  # nothing to delete must not make a kept-evidence run look like a failure (`[ -z ... ]` returns 1).
  return 0
}
# A FAILED ROW KEEPS ITS EVIDENCE, BY ROW (Fable 30/11, from the esc hunt: the record that named the race was in a
# scratch home fast.sh deleted, and it took six runs to catch one kept). At the moment a row fails - not at exit -
# its log, its scratch home's records (components links excluded), every directory the row kept for diagnosis and
# the binary it ran (path and sha256) are copied to <git common dir>/wa-factory/failed/<row>-<sha12>-<n>, and the
# FAIL line names that path. Bounded: the newest WA_FAST_FAILED_KEEP (20) are kept. WA_FAST_FAILED_DIR overrides
# the root (tests).
wa_fast_failed_root() {
  if [ -n "${WA_FAST_FAILED_DIR:-}" ]; then printf '%s' "$WA_FAST_FAILED_DIR"; return 0; fi
  local cd_; cd_=$(cd "$ROOT" && cd "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" 2>/dev/null && pwd) || return 1
  [ -n "$cd_" ] || return 1
  printf '%s' "$cd_/wa-factory/failed"
}
wa_fast_keep_row() { # <row name> <log> [scratch home] -> prints the evidence directory
  local name=$1 log=$2 home=${3:-} root slug sha12 dir named
  local seq=1
  root=$(wa_fast_failed_root) || return 1
  slug=$(printf '%s' "$name" | sed 's#^scripts/##; s#[^A-Za-z0-9_.-]#_#g')
  sha12=$(cd "$ROOT" && git rev-parse HEAD 2>/dev/null | cut -c1-12); [ -n "$sha12" ] || sha12=nosha
  mkdir -p "$root" 2>/dev/null || return 1
  # The claim is mkdir itself (atomic): pool rows fail in parallel, and two that both saw <n> free must not share it.
  until mkdir "$root/$slug-$sha12-$seq" 2>/dev/null; do seq=$((seq + 1)); [ "$seq" -le 1000 ] || return 1; done
  dir="$root/$slug-$sha12-$seq"
  [ -f "$log" ] && cp "$log" "$dir/row.log" 2>/dev/null
  # ONLY THE ROW'S OWN SCRATCH HOME (golden path 12/12): a caller that exports WASM_AGENT_HOME hands every row that
  # home, and the keeper copied it whole per failing row - the operator's own ~/.wasm-agent with its build targets,
  # 8 GB a row, 32 GB before the disk ran out. A home outside this run's scratch is named, never copied.
  case "$home" in "$work"/*) ;; '') ;; *) printf 'home not copied (not this run'"'"'s scratch): %s\n' "$home" > "$dir/home.txt" 2>/dev/null; home='' ;; esac
  if [ -n "$home" ] && [ -d "$home" ]; then
    # TOOLCHAINS AND CACHES ARE NOT EVIDENCE (golden path 12/12): a check row's scratch home can hold a seeded copy of
    # the toolchain, and each failing row kept 6.8 GB of it - four reds filled a 68 GB box and every later row failed
    # on disk_cap, read as the branch's reds.
    mkdir -p "$dir/home" && ( cd "$home" && tar --exclude='.wa-test-vault-passphrase' --exclude='./.wasm-agent/components' --exclude='*.wasm' --exclude='*.cwasm' \
        --exclude='./.rustup' --exclude='./.cargo' --exclude='./.cache' --exclude='./.npm' --exclude='./.bun' --exclude='./.gradle' \
        --exclude='./wa-seed-*' -cf - . 2>/dev/null ) \
      | ( cd "$dir/home" && tar -xf - 2>/dev/null )
  fi
  if [ -f "$log" ]; then
    while IFS= read -r named; do
      named=${named#*kept*: }; named=${named%% *}
      [ -n "$named" ] && [ -d "$named" ] || continue
      [ ! -L "$named" ] || continue
      # Immediate evidence precedes EXIT: other rows still need the run secret.
      mkdir -p "$dir/kept-$(basename "$named")" &&
        tar -C "$named" --exclude='.wa-test-vault-passphrase' -cf - . 2>/dev/null |
        tar -C "$dir/kept-$(basename "$named")" -xf - 2>/dev/null
    done < <(grep -oE '(kept for diagnosis|scratch kept[^:]*): [^ ]+' "$log" 2>/dev/null)
  fi
  printf 'row\t%s\ncommit\t%s\nbin\t%s\nbin_sha256\t%s\nat\t%s\n' "$name" "$(cd "$ROOT" && git rev-parse HEAD 2>/dev/null)" \
    "${bin:-}" "${bin_sha:-unknown}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$dir/binary.tsv"
  ls -1dt "$root"/*/ 2>/dev/null | tail -n +$(( ${WA_FAST_FAILED_KEEP:-20} + 1 )) | while IFS= read -r named; do rm -rf "$named"; done
  printf '%s' "$dir"
}
# The first line the row ITSELF marked as a failure - the assertion, not the summary under it.
wa_fast_row_failure_line() { # <log>
  local log=$1 line
  [ -s "$log" ] || return 0
  line=$(grep -m1 -E '^(FAIL|FAILED|not ok)( |:|$)|^[A-Za-z0-9_.-]+: FAILED' "$log" 2>/dev/null | tr '\t' ' ')
  [ -n "$line" ] || line=$(first_error_of "$log")
  printf '%s' "$line" | cut -c1-300
}
# EVERY line the row marked as a failure, not the first one (refusals-that-help (g)): a row stops at its
# first assertion, so `-m1` names the first assertion in the file rather than the one the test was written
# for, and a suite that prints one line per case is reduced to one of them. Deduplicated, and bounded so a
# looping row cannot flood the report.
wa_fast_row_failure_lines() { # <log> [max]
  local log=$1 max=${2:-8}
  [ -s "$log" ] || return 0
  grep -aE '^(FAIL|FAILED|not ok)( |:|$)|^[A-Za-z0-9_.-]+: FAILED|assertion failed|lua error:|AssertionError|panicked at' "$log" 2>/dev/null \
    | tr '\t' ' ' | awk '!seen[$0]++' | head -n "$max" | cut -c1-300
}
export -f wa_fast_row_failure_line wa_fast_row_failure_lines wa_fast_row_logs 2>/dev/null || true
trap '[ -n "${fast_build_hold:-}" ] && [ -n "${fast_build_target:-}" ] && wa_build_hold_clear "$fast_build_target" 2>/dev/null; rm -f -- "$work/.wa-test-vault-passphrase" && wa_fast_keep_failed_logs; [ -n "${FAST_LUA_TREE_DIR:-}" ] && chmod -R u+w "$FAST_LUA_TREE_DIR" 2>/dev/null; rm -rf "$work" "${FAST_LUA_TREE_DIR:-$work}"' EXIT
# THE LIVE HOME GUARD (wa-always-opens item 5, 30/11): beside the whole run, a watch that names any row process
# opening the operator's live stores; after it, the report fails the run by name for one and reaps what outlived its
# row. Measured 30/11: Victor could not open wa during a suite, and 12 test workers outlived their runs by hours.
# WA_LIVE_GUARD=0 turns it off.
if [ "${WA_LIVE_GUARD:-1}" != 0 ] && [ -f "$ROOT/scripts/live-home-guard.sh" ]; then
  # In a subshell, so it is NOT one of this script's jobs: a bare `wait` below (after the Rust crates) waits for
  # every job, and the watch only ends with the run - measured 30/11, the first full run under the guard hung at that
  # `wait` for 50 min. The report stops it by the pid it records.
  ( WA_LIVE_GUARD_RUNNER=1 bash "$ROOT/scripts/live-home-guard.sh" watch "$work" "$work/live-guard" >/dev/null 2>&1 & )
fi

# The build-time ledger: one line per build this run performs, printed in the summary
# below, because "a module compiles faster" is a claim about a number (scripts/lib/build-times.sh).
. "$ROOT/scripts/lib/build-times.sh"
wa_build_times_init "$work/build-times.tsv"
fails=0; envfails=0; skipped=0; ran=0; failed_rows=''

# ---- the environment this verdict belongs to ---------------------------------------------------------
# A red row is a fact about the TREE only if the machine is named with it. Measured 11/12 on wa-desktop:
# main was red there, four sessions each paid an extra full run to prove the failure was main's own, and
# nothing in the output could have told them - no node version, no cargo, no wasi-sdk, and no
# machine-readable list of WHICH checks failed. Both are stated here, before the first check runs, and
# both travel in the JSON result (scripts/fast-result.mjs), so a reader never has to re-run the suite to
# attribute a failure to a machine.
version_of() { local out; out=$("$@" 2>&1 | head -1) || true; printf '%s' "${out:-absent}"; }
component_sdk=$(wa_component_sdk) || exit 3
wasi_sdk_version() {
  local sdk="$component_sdk"
  [ -n "$sdk" ] || { printf 'absent'; return; }
  if [ -f "$sdk/VERSION" ]; then head -1 "$sdk/VERSION" | tr -d '[:space:]'
  else basename "$sdk" | sed 's/^wasi-sdk-//'; fi
}
node_version=absent; node_sqlite=absent
if command -v node >/dev/null 2>&1; then
  node_version=$(version_of node --version)
  # `require("node:sqlite")` is the real question: a Node without it turns the ledger rows into skips,
  # and a reader must be able to see that here instead of inferring it from a row's absence later.
  if node -e 'require("node:sqlite")' >/dev/null 2>&1; then node_sqlite=yes; else node_sqlite=no; fi
fi
cargo_version=$(command -v cargo >/dev/null 2>&1 && version_of cargo --version || printf 'absent')
if command -v lua5.4 >/dev/null 2>&1; then lua_version=$(version_of lua5.4 -v)
elif command -v lua >/dev/null 2>&1; then lua_version=$(version_of lua -v)
else lua_version=absent; fi
wasi_sdk=$(wasi_sdk_version)
commit=$(git rev-parse --short HEAD 2>/dev/null || printf 'unknown')
branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'unknown')
if command -v sha256sum >/dev/null 2>&1; then bin_sha=$(sha256sum "$bin" 2>/dev/null | cut -d' ' -f1)
elif command -v shasum >/dev/null 2>&1; then bin_sha=$(shasum -a 256 "$bin" 2>/dev/null | cut -d' ' -f1)
else bin_sha=unknown; fi
echo "fast: env: node $node_version (node:sqlite $node_sqlite), cargo $cargo_version, wasi-sdk $wasi_sdk, lua $lua_version"
echo "fast: env: root $ROOT at $commit on $branch; binary $bin (sha256 ${bin_sha:-unknown})"
# What a row is promised, so a green row that could not check something is read against the contract it
# was run under rather than against what the reader assumed. A row sets its own variables for anything
# this line does not name.
echo "fast: env contract: every row gets its own scratch WASM_AGENT_HOME, WA_COMPONENTS_DIR inside it, WASM_AGENT_LUA_ROOT=$ROOT, no rendezvous or relay, WASM_AGENT_MANAGED=0"

# ---- the machine-readable result ---------------------------------------------------------------------
# One row per check, written as the check finishes (parallel workers write their own file, so no two
# rows can interleave), plus the named skips a passing row reports and the environment above. The
# assembly is scripts/fast-result.mjs; the file lives in the worktree's own git dir unless WA_FAST_RESULT
# names another path, so a run never writes into the tree it is judging.
result_rows="$work/result"; mkdir -p "$result_rows" 2>/dev/null || true
export RESULT_ROWS="$result_rows"
named_skips="$work/named-skips.tsv"; : > "$named_skips" 2>/dev/null || true
printf 'node\t%s\nnode_sqlite\t%s\ncargo\t%s\nwasi_sdk\t%s\nlua\t%s\nroot\t%s\ncommit\t%s\nbranch\t%s\nbin\t%s\nbin_pinned\t%s\nbin_sha256\t%s\n' \
  "$node_version" "$node_sqlite" "$cargo_version" "$wasi_sdk" "$lua_version" "$ROOT" "$commit" "$branch" "${bin_resolved:-$bin}" "$bin" "${bin_sha:-unknown}" \
  > "$work/env.tsv" 2>/dev/null || true
unset WA_REDS WA_RETRY
record_row() { # <status> <section> <name> <exit> <ms> <environment 0|1> <first error or reason> [started_ms]
  # THE START, BESIDE THE DURATION (11/12). Without it a run's rows cannot be ordered by time, so "what did the run spend
  # AFTER the first red" - the number the stop-at-first-red change is worth - cannot be read from the record at all:
  # measured today, the result file carries every row's ms and none of its start, and its order is alphabetical.
  local file
  # `run_lua` runs in a `bash -c` worker, so the directory travels as an exported variable: a variable
  # that is merely set here is absent there, and every row would be written to `/` and lost.
  file="${RESULT_ROWS:-/nonexistent}/$(printf '%s' "$3" | sed 's#[^A-Za-z0-9._-]#_#g').row"
  if [ "$1" = fail ] && [ -n "${WA_REDS:-}" ]; then
    case "$2" in
      lua) wa_retry_red "lua:$3" ;;
      checks) wa_retry_red "check:$3" ;;
    esac || echo "fast: cannot remember failure of $3" >&2
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$(printf '%s' "$7" | tr '\t\n' '  ' | cut -c1-300)" "${8:-}" "${9:-}${10:+$'\t'${10}}" \
    > "$file" 2>/dev/null || true
}
# The FIRST line that looks like the failure, not the last line of the log: a suite's last line is often
# its own summary of the failure (measured on this very suite: "the fence is not in the guest tool
# table" came first and the whole comparison came after). Falls back to the last line.
first_error_of() { # <log>
  local strong
  [ -s "$1" ] || return 0
  strong=$(grep -m1 -iE 'lua error|panicked at|(^|: )error|assertion|assert failed|refus' "$1" 2>/dev/null | tr '\t' ' ')
  [ -n "$strong" ] || strong=$(last_line_of "$1")
  printf '%s' "$strong" | cut -c1-300
}
export -f record_row first_error_of

# ---- the components the Lua rows need ---------------------------------------------------------------
# A test's node reads its components from `WA_COMPONENTS_DIR`, else `$HOME/.wasm-agent/components`
# (rust/wa-host-support/src/paths.rs), and a row's HOME is its own scratch home - so the graph tests found
# `component_not_installed:graph` on a tree whose graph was perfect, while the nightly gate never saw it:
# the gate builds `graph` once and exports WA_COMPONENTS_DIR for the whole run (scripts/test.sh, "host.graph_*
# is served by the graph component"). The fast path does the same one level down.
#
#  * The set is built from THIS tree by `scripts/build-components.sh`, so it carries its pin, its manifest
#    and its manifest's wasi-sdk requirement exactly as a deploy would install it - not whatever happens to
#    be in the node's own directory, whose graph may be another commit's.
#  * It is cached under the worktree's own git dir and rebuilt by cargo's own fingerprinting: 53 s cold on
#    wasm_the_first, 1.4 s when nothing changed. Per worktree, so two branches never overwrite each other.
#  * Each row gets WA_COMPONENTS_DIR inside its OWN home plus WA_FAST_COMPONENT_SOURCE, and gets the
#    component it names: a row whose own text names `WA_<NAME>_COMPONENT_WASM` - the variable its skip
#    message used to print - has that artifact installed, pinned, in its own directory and handed to the
#    host, so the seam suites RUN instead of skipping. Every other row pays an empty directory and keeps
#    whatever it asserted about an absent component.
#  * The directory being inside the test's home is not decoration: `scripts/test-features-gate.lua` writes
#    its own stubs into the component directory and refuses one outside its home, "never a node's component
#    directory", so a shared directory would either be polluted by that test or wrongly skipped by it.
#  * When the machine cannot build one (no cargo or the docker fast path) the rows that need it
#    print `SKIP <test>: <reason>` and the reason names the command that would build it. A skip is counted
#    as a skip, never as a pass.
#
# `codemode` is in the set, and its parity suite is the one row that can still be held back by the
# BINARY rather than the tree: the two loops are compared field for field, including a failed script's
# reason, which crosses the seam in `done-event.error` - a host-side record field. A node whose binary
# predates it answers the suite with one named SKIP and returns in full once that node is installed;
# nothing about the comparison is narrowed while it waits (scripts/test-codemode-component.lua).
FAST_COMPONENT_NAMES=${WA_FAST_COMPONENTS:-graph hooks memory selfloop mesh codemode svc-echo tz outbox whatsapp-index email-outbox email-index wa-whatsapp}
# `tz` and `outbox` (28/11, everything-is-a-component) are the two components whose ROWS fail when the
# artifact is absent - scripts/test-tz-component.sh and scripts/test-outbox-component.sh assert that a node
# with no such component answers "absent" rather than answering in-process, which is the whole point of the
# move. Without them in this list those rows have nothing to build and would report the failure as a red.
# `svc-echo` (11/11) is the service-component fixture: `scripts/test-services-cli.lua` runs the whole
# start/status/stop/enable/disable lifecycle through the operator's `wa services` door, and it used to be
# a row whose lifecycle half silently skipped because no service artifact was ever built for it. The
# fixture is a wa:kernel@0.2 component, so it builds where the others do and caches the same way.
# The rows read this list from their own process (see `lua_run`): a shell variable that is not exported is
# simply absent in the `bash -c` worker each row runs in, and the install loop then finds nothing to do
# while every check still passes - a run that promises components and delivers none. Exported here, once.
export FAST_COMPONENT_NAMES
fast_components_prepare() {
  [ -n "$FAST_COMPONENT_NAMES" ] || return 0
  local gitdir cache log reason
  if [ "${WA_FAST_IN_DOCKER:-}" = 1 ] || ! command -v cargo >/dev/null 2>&1; then
    reason="no cargo on PATH here ($([ "${WA_FAST_IN_DOCKER:-}" = 1 ] && echo 'the sandbox image' || echo 'this machine')), so a component built from this tree is out of reach"
    echo "fast: components SKIPPED ($FAST_COMPONENT_NAMES): $reason"
    echo "fast: rows that need one print SKIP with that reason; a skip is counted as a skip, not a pass"
    return 0
  fi
  gitdir=$(git rev-parse --absolute-git-dir 2>/dev/null) \
    || { echo "fast: components SKIPPED ($FAST_COMPONENT_NAMES): not a git checkout, so there is nowhere to cache a build"; return 0; }
  cache="${WA_FAST_COMPONENTS_DIR:-$gitdir/wa-fast-components}"
  if ! mkdir -p "$cache/set" 2>/dev/null; then
    echo "fast: components SKIPPED ($FAST_COMPONENT_NAMES): cannot create $cache"
    return 0
  fi
  log="$work/components.log"
  # Cargo writes into the node's ONE build root, this tree's child of it (the same dir the
  # rows' cargo tests use): a second target dir per worktree is what 13/11 left behind 73 of.
  # A timing file beside the build, so the summary can say what each component cost to compile.
  component_times="$work/component-times.tsv"; : > "$component_times" 2>/dev/null || true
  # ONE BUILD PER COMPILED-INPUT DIGEST (07/12; scripts/lib/build-target.sh, "the store"). The per-worktree cache
  # above is warm only for a tree that ran before, and every change is a new worktree: 140 s of this step on a branch
  # that touched no component. A tree whose compiled inputs were already built reads that set; a tree that builds
  # leaves its set for the next one. No key (an uncommitted compiled input) means: build, exactly as before.
  local store_key='' store_dir='' from_store=0
  store_key=$(wa_build_store_key "$ROOT" components "$FAST_COMPONENT_NAMES" "sdk-v2:$component_sdk" 2>/dev/null) || store_key=''
  if [ -n "$store_key" ] && store_dir=$(wa_build_store_get "$store_key" components); then
    from_store=1; comp_rc=0
  elif WASI_SDK="$component_sdk" WA_COMPONENTS_DIR="$(native "$cache/set")" WA_COMPONENT_BUILD_TIMINGS="$component_times" \
       bash scripts/build-components.sh $FAST_COMPONENT_NAMES >"$log" 2>&1; then comp_rc=0; else comp_rc=$?; fi
  if [ "$comp_rc" = 0 ]; then
    if [ "$from_store" = 1 ]; then
      FAST_COMPONENT_SOURCE="$(native "$store_dir/set")"
      echo "fast: components read from the store, 0 compiled: this tree's compiled inputs (key $store_key) were built before, at $store_dir"
    else
      FAST_COMPONENT_SOURCE="$(native "$cache/set")"
      if [ -n "$store_key" ] && wa_build_store_put "$store_key" components "$cache/set" "built by a fast run in $ROOT at $(git rev-parse --short HEAD 2>/dev/null)"; then
        echo "fast: components stored under this tree's compiled inputs (key $store_key): the next tree with the same inputs compiles none"
      fi
    fi
    # THE COMPONENTS ARE PINNED TOO (mission three-flakies-at-the-source, second commit): a row loads the ones
    # this run built, from a copy in this run's own scratch, so a rebuild or a pruned cache cannot change what a
    # suite that is already running loads.
    if pinned_components=$(wa_fast_pin_components "$FAST_COMPONENT_SOURCE" "$work"); then
      [ "$pinned_components" = "$FAST_COMPONENT_SOURCE" ] || echo "fast: rows load the pinned components: $pinned_components"
      FAST_COMPONENT_SOURCE="$pinned_components"
    fi
    export FAST_COMPONENT_SOURCE
    if [ "$from_store" = 1 ]; then echo "fast: components $(printf '%s' "$FAST_COMPONENT_NAMES") are the set built from these compiled inputs"
    else echo "fast: components $(printf '%s' "$FAST_COMPONENT_NAMES") built from this tree and pinned in $cache/set"; fi
    # What each of those builds cost, from build-components.sh own measurement: the units it
    # compiled say whether the row is a rebuild or a warm cache hit.
    if [ -s "$component_times" ]; then
      while IFS="$(printf '\t')" read -r cname cms cunits; do
        [ -n "${cname:-}" ] || continue
        if [ "${cunits:-0}" = 0 ]; then cnote="warm, nothing to compile"; else cnote="${cunits} unit(s) compiled"; fi
        wa_build_time_record component "$cname" "${cms:-0}" "$cnote"
      done < "$component_times"
    fi
  else
    # An attempted build failed. Running rows against an empty set turns
    # one missing prerequisite into unrelated reds and expensive base replays.
    # The exit trap removes the work directory, so include the diagnostic here.
    echo "fast: component build failed (exit $comp_rc, $FAST_COMPONENT_NAMES); no rows started" >&2
    tail -n 12 "$log" >&2
    [ "$comp_rc" = 3 ] && return 3
    return 1
  fi
}
fast_components_prepare || exit $?

# ---- 1. Lua -----------------------------------------------------------------------------------------
# The candidate rows come from the ONE inventory (scripts/lib/fast-rows.sh, wa_fast_row_candidates): the same
# function the landing planner (lua/core/land.lua, M.row_inventory) draws the rows it requests from, so a plan
# can only name a row this run lists - and a row scripts/fast-path.exclude declares not run is reported by the
# plan, not requested here.
. "$ROOT/scripts/lib/fast-rows.sh"
wa_fast_row_candidates > "$work/lua.list"
# WA_FAST_ROWS narrows the run to the rows a planned round's changed paths touch (scripts/lib/fast-rows.sh,
# the caller is `wa land`). It is a REQUEST, not an authority: the always-on core rows are added here, an
# unknown row is a refusal by name (exit 2, nothing runs), and the contract `check` lines below are not
# narrowable at all. The count and the reason are printed, so a narrowed run never reads like a full one.
if [ -n "${WA_FAST_ROWS:-}" ]; then
  lua_before=$(wc -l < "$work/lua.list")
  # A CHECK NAME IN THE REQUEST RUNS THAT CHECK (factory-boring item 15): the request is split into Lua rows and
  # checks (scripts/lib/fast-rows.sh, wa_fast_request_split). Checks and no row is a question about those checks
  # ALONE - no Lua row, no rust crate, no other check - which is what health's row_at spells by hand.
  wa_fast_request_split "$WA_FAST_ROWS" "$ROOT/scripts/fast.sh" "$work/request.rows" "$work/request.checks" \
    || { echo "fast: WA_FAST_ROWS=$WA_FAST_ROWS could not be read; nothing ran" >&2; exit 2; }
  if [ -s "$work/request.checks" ]; then
    [ -n "${WA_FAST_CHECKS:-}" ] && [ -f "$WA_FAST_CHECKS" ] && cat "$WA_FAST_CHECKS" >> "$work/request.checks"
    export WA_FAST_CHECKS="$work/request.checks"
    if ! grep -qvx none "$work/request.rows"; then
      echo none > "$work/request.rows"
      export WA_FAST_ALONE=1; fast_checks_alone=1
      echo "fast: check(s) alone, named by WA_FAST_ROWS: $(tr '\n' ' ' < "$work/request.checks")- no Lua row, no rust crate and no other check runs"
    else
      echo "fast: WA_FAST_ROWS names check(s) beside its rows: $(tr '\n' ' ' < "$work/request.checks")- only those checks run"
    fi
  fi
  request="$work/request.rows"
  # THE BRANCH'S OWN CHANGE DECIDES WHAT A NARROWED RUN MAY NOT OMIT. The request above is a FLOOR, not the
  # authority: `scripts/required-rows.sh` reads the changed paths (the merge base with main, committed and
  # uncommitted) and answers with the rows that exercise or render them (scripts/lib/fast-rows.sh, the map).
  # Three outcomes, all printed: a required row the request left out is ADDED AND NAMED; a changed path no
  # rule accounts for makes the run the WHOLE suite and names the path; an unreadable diff never narrows
  # silently. The failure this closes was silent: 23/11, change/chat-view-round-2 changed the transcript, its
  # narrowed run had no transcript row in it, and main was red from b79da519 for hours (observed: the rows
  # that draw it were not among the rows that name it).
  required_status=0
  narrow=1
  # NAMED ROWS RUN EXACTLY THEIR NAMES (Fable 01/12 20:49Z): a run that asks about named rows ALONE (WA_FAST_ALONE=1:
  # ship-check's confirmation, health's row_at, the queue's rejudge) is a question about THOSE rows, never a ship of
  # the branch, so the branch's diff does not widen it. Measured 01/12: the union's 5-name confirmation read "NOT
  # NARROWED" off rust/wa-operations-runner and ran the whole suite serially (30-60 min at load 1), and health_row_at
  # of one row ran 460 Lua rows in 1533 s. The first run of a ship is where required-rows decides, as before.
  wa_fast_required_or_alone "$ROOT" "$work/required.rows" "$work/required.why" || required_status=$?
  [ "${WA_FAST_ALONE:-0}" = 1 ] && echo "fast: named rows alone (WA_FAST_ALONE=1): exactly the rows in $request - the branch's diff does not widen a question about named rows"
  case "$required_status" in
    0) ;;
    3)
      echo "fast: NOT NARROWED - the whole suite runs: a changed path has no row list that covers it" >&2
      sed -n 's/^# WHOLE SUITE: /fast:   /p' "$work/required.why" >&2
      narrow=0 ;;
    *)
      echo "fast: NOT NARROWED - the whole suite runs: the branch's changed paths could not be read ($(tr '\n' ' ' < "$work/required.why"))" >&2
      narrow=0 ;;
  esac
  if [ "$narrow" = 1 ]; then
    if wa_fast_row_merge "$request" "$work/required.rows" > "$work/lua.request" 2> "$work/required.added"; then
      while IFS="$(printf '\t')" read -r kind row why; do
        case "${kind:-}" in
          added) echo "fast: $row was not in $request; this branch's change requires it ($why) - it runs" ;;
          skipped) echo "fast: required row $row cannot run in this fast path: $why" >&2 ;;
        esac
      done < "$work/required.added"
      request="$work/lua.request"
    else
      echo "fast: NOT NARROWED - the whole suite runs: $(tr '\n' ' ' < "$work/required.added")" >&2
      narrow=0
    fi
  fi
  if [ "$narrow" = 1 ]; then
    if ! wa_fast_row_filter "$work/lua.list" "$request" > "$work/lua.narrow" 2> "$work/lua.narrow.err"; then
      echo "fast: narrowed run REFUSED by $request: $(tr '\n' ' ' < "$work/lua.narrow.err")" >&2
      echo "fast: nothing ran; a plan that names a row this runner cannot execute has to be fixed, not obeyed" >&2
      exit 2
    fi
    mv "$work/lua.narrow" "$work/lua.list"
    echo "fast: narrowed by the landing plan ($request): $(wc -l < "$work/lua.list") of $lua_before Lua rows; the never-dropped core rows are included, and the checks are narrowed separately, by the files this change reaches (scripts/lib/fast-rows.sh, wa_fast_checks_for)"
  fi
  # THE CHECKS THIS CHANGE REACHES (mission contract-checks-are-rows, 02/12): a check is a ROW now. Its path rule
  # lives beside the row map (scripts/lib/fast-rows.sh: wa_fast_check_map, wa_fast_core_checks) and this is the
  # one place the runner asks it. `landing-queue` - a check that drives a whole landing, 530-657 s in 13 of the
  # 15 door proofs of 01/12 - ran for a ship that changed ONE Lua path only because its test file MENTIONS that
  # path; a ruled check the diff does not reach is NOT RUN here. It is printed by name, and it is not counted as
  # ran, passed or skipped, exactly as a check WA_FAST_CHECKS does not name is not: it runs beside the train,
  # where main-health runs the whole suite on every landing (a guard, not a gate). An unreadable diff narrows NO
  # check - every one of them runs, which is what a full run does.
  if [ "${WA_FAST_ALONE:-0}" = 1 ]; then
    echo "fast: named rows alone (WA_FAST_ALONE=1): the caller names the checks it asks about, so this branch's diff narrows none of the checks away"
  elif wa_fast_changed_paths > "$work/changed.paths" 2> "$work/changed.why"; then
    changed_list="$(grep -v '^#' "$work/changed.paths" || true)"
    if [ -n "$changed_list" ]; then
      mapfile -t changed_paths <<< "$changed_list"
      if wa_fast_checks_for "${changed_paths[@]}" > "$work/checks.selected" 2> "$work/checks.selected.why"; then
        export WA_FAST_CHECK_SELECTION="$work/checks.selected"
        dropped=$(awk -F'\t' '$1 == "skip" { printf "%s ", $2 }' "$work/checks.selected")
        echo "fast: checks narrowed by this change's $(wc -l <<< "$changed_list") path(s): $(awk -F'\t' '$1 == "run"' "$work/checks.selected" | wc -l) reached or core, ${dropped:+not reached: $dropped}"
      else
        echo "fast: no narrowing: the selection could not be made ($(tr '\n' ' ' < "$work/checks.selected.why"))" >&2
      fi
    else
      echo "fast: no narrowing: this branch changed no path against its base"
    fi
  else
    echo "fast: no narrowing: this branch's changed paths could not be read ($(tr '\n' ' ' < "$work/changed.why"))" >&2
  fi
fi
timings=$(git rev-parse --git-path wa-fast-timings.tsv 2>/dev/null || true)
if [ -n "$timings" ] && [ -s "$timings" ]; then
  awk -F'\t' 'NR==FNR{ms[$3]=$2; next} {print (($0 in ms)?ms[$0]:999999) "\t" $0}' "$timings" "$work/lua.list" | sort -rn | cut -f2 > "$work/lua.sorted" \
    && mv "$work/lua.sorted" "$work/lua.list"
fi
# THE BINARY THE ROWS SPAWN IS THE ONE THIS RUN RESOLVED (item 3 of the node-ops round). A shell row that
# needs a `wa` of its own resolves WA_BIN, then the tree's release path, then PATH - and on this node PATH
# holds ~/.local/bin/wa, another commit build. MEASURED: the four scratch-home rows under the fast path
# ran that older binary, which rewrites HOME from WASM_AGENT_HOME without recording the home it replaced,
# so their guards refused a correct scratch home. WA_BIN is exported here so a row's node is THIS tree.
export WA_BIN="$bin"
# AND THE SAME BINARY FOR A ROW THAT SPELLS `wa` (mission prove-environment-sees-what-health-sees, 02/12).
# The paragraph above fixed the rows that look at WA_BIN; a row that spells `wa` - `env WCT_DAYS=1 ... wa`
# (scripts/test-wct-query.sh), `wa` on a plain line (scripts/test-wct-waiting.sh) - still resolved PATH. MEASURED
# on 73f94e74, the same tree and the same binary: wct-query and wct-waiting are GREEN under main-health's
# environment (the operator PATH, where `wa` is ~/.local/bin/wa) and RED under the prove's (PATH=/usr/local/bin:/usr/bin,
# which holds no `wa` at all: "env: 'wa': No such file or directory"). Neither is an answer about the tree. So the
# run's own directory goes FIRST on PATH: a row's `wa` is the binary this run resolved and proved, in health and in
# a prove alike, and it can no longer reach a build this run did not grade (rule 1 of the fast path's own header).
row_bin="$work/row-bin"
mkdir -p "$row_bin" 2>/dev/null || true
case "$bin" in
  *.exe) ln -sf "$bin" "$row_bin/wa.exe" 2>/dev/null || true ;;
  *) ln -sf "$bin" "$row_bin/wa" 2>/dev/null || true ;;
esac
if [ -x "$row_bin/wa" ] || [ -x "$row_bin/wa.exe" ]; then
  PATH="$row_bin:$PATH"; export PATH
  echo "fast: a row that runs wa runs this run's binary: $row_bin -> $bin"
else
  echo "fast: a row that runs wa resolves the caller's PATH: $row_bin could not be made (no symlink here)" >&2
fi
# THE ROW SCRATCH ROOT, EXPORTED (item 0, measured). scripts/lib/test-home-guard.lua is an
# allow-list: a row home must sit under GATE_ROOT (else TMPDIR). This node TMPDIR is INSIDE the
# operator store, so without this a ledger-writing row refused to run ("this test writes a ledger:
# it refuses to run") - one row of 114 here, and the same cause would refuse all of them on a
# machine whose TMPDIR is the real home. Both names point at THIS run work dir, which the run has
# just proved is outside the operator store and outside the tree under test.
mkdir -p "$work/tmp" 2>/dev/null || true
export TMPDIR="$work/tmp" GATE_ROOT="$work"
# A fresh, per-run sealed-file backend for nested scratch homes, including Rust subprocesses.
if [[ $(uname -s) == Linux ]]; then
  export WA_TEST_VAULT_ROOT="$work"
  (umask 077; od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$WA_TEST_VAULT_ROOT/.wa-test-vault-passphrase") || exit 1
fi
# THE ROW'S FALLBACK SCRATCH ROOT, EXPORTED (measured 01/12, mission main-health-fixture-and-home). Ten rows
# default their scratch to `${WA_TEST_ROOT:-$(dirname "$ROOT")/.wa-test-<name>-$$}` - "beside the tree" -
# and a health node's tree IS inside the operator store (~/.wasm-agent/main-health/tree), so on main-health
# fast-skip-count went red on every sha with its own guard's words:
#   refused(real_node_home): /home/victor/.wasm-agent/main-health/.wa-test-fast-skip-<pid>/home is the
#   operator home or inside the operator store /home/victor/.wasm-agent
# The runner knows a scratch root it has ALREADY proved outside the store (and outside the tree), so it says
# so instead of letting each row guess: every one of those defaults then lands inside this run's own scratch,
# which is reclaimed with the run. It is a DIRECTORY, not the root itself, because those rows `rm -rf` what
# they make under it.
mkdir -p "$work/rows" 2>/dev/null || true
export WA_TEST_ROOT="$work/rows"
# ONE STOP FILE PER RUN, exported so a `bash -c` worker sees the same one.
FAST_STOP_FILE="$work/stop"; export FAST_STOP_FILE WA_FAST_STOP; rm -f "$FAST_STOP_FILE" 2>/dev/null || true
export FAST_BIN="$bin" FAST_ROOT="$(native "$ROOT")" FAST_WORK="$work" NAMED_SKIPS="$named_skips"
# THE LEDGER (06/12, WA_LEDGER=1; scripts/lib/fast-ledger.sh): a row that passed is not run again while everything
# it read is unchanged. Off unless asked for, and then the runner is exactly what it was.
. "$ROOT/scripts/lib/fast-ledger.sh"
if retry_gitdir=$(git rev-parse --absolute-git-dir) && wa_retry_prepare "$retry_gitdir" "$work" "$work/lua.list"; then
  export -f wa_retry_red wa_retry_clear
else
  echo "fast: retry history unavailable, running without ledger reuse" >&2
  unset WA_REDS WA_RETRY
  WA_LEDGER=0
fi
wa_ledger_prepare "$bin" "$work" "$scratch_root"
export -f wa_ledger_flight wa_ledger_release wa_ledger_on wa_ledger_never_lua wa_ledger_check wa_ledger_trace_file wa_ledger_store wa_ledger_row_key
mkdir -p "$FAST_WORK/logs"
# The definition of "run this test hermetically" lives in scripts/lib/fast-row-exec.sh, so the
# watchdog test can RUN it instead of grepping for it.
# STOP AT THE FIRST RED (11/12). A red is paid twice: the run that finds it, and the run that proves the fix -
# measured today that was 3499 s of 9770 s of proof time (plan section 18). A landing proof therefore stops its row
# batch at the first red instead of paying for the rows behind it. WA_FAST_STOP=first-red arms it and only the prove
# door sets that: a health run and a full run keep judging everything, because their job is the whole tree.
wa_fast_stop_armed() { [ "${WA_FAST_STOP:-}" = first-red ]; }
wa_fast_stopped() { wa_fast_stop_armed && [ -e "${FAST_STOP_FILE:-/nonexistent}" ]; }
wa_fast_stop() { wa_fast_stop_armed && : > "${FAST_STOP_FILE:-/nonexistent}" 2>/dev/null; return 0; }
export -f wa_fast_stop_armed wa_fast_stopped wa_fast_stop
run_lua() { # <script> -> one TSV row: exit, ms, script, verdict line, verdict kind
  f=$1; s=$(fast_now_ms); code=0; kind=ok
  # BEFORE THE WORK: a row that will not run is a named skip, never a pass, so a run that stopped early cannot read
  # as a complete one.
  if wa_fast_stopped; then
    record_row skip lua "$f" 0 0 0 "not run: the run stopped at the first red (${FAST_STOP_ROW:-a row})"
    printf '0\t0\t%s\tnot run: the run stopped at the first red\tnotrun\n' "$f"
    return
  fi
  # THE LEDGER FIRST: a row whose recorded inputs are all unchanged passed already, and is not started.
  local ledger_attempt=$BASHPID.$RANDOM$RANDOM ledger_trace='' ledger_line='' flight_fd=''
  if wa_ledger_on && ! wa_ledger_never_lua "$f"; then
    if ledger_line=$(wa_ledger_check "lua:$f") || wa_ledger_flight "lua:$f"; then
      printf '%s\n' "$ledger_line" > "$FAST_WORK/logs/$(basename "$f").out" 2>/dev/null
      record_row pass lua "$f" 0 0 0 '' '' hit
      printf '0\t0\t%s\t%s\tok\n' "$f" "$(printf '%s' "$ledger_line" | tr '\t' ' ' | cut -c1-160)"
      return
    fi
    ledger_trace=$(wa_ledger_trace_file "lua:$f")
  fi
  # A scratch home that cannot be made is the machine (the same signature the classifier reads in a
  # test's output: `mkdir ... -> nil`), never the tree. Reported as a row so it is counted, retried and
  # named rather than vanishing into a failed redirection.
  if ! h=$(mktemp -d "$FAST_WORK/h.XXXXXX" 2>/dev/null); then
    if [ -n "$flight_fd" ]; then wa_ledger_release; fi
    printf '1\t0\t%s\t%s\tenvironment\n' "$f" 'a scratch home could not be made (mkdir -> nil)'
    record_row fail lua "$f" 1 0 1 'a scratch home could not be made (mkdir -> nil)'
    return
  fi
  # The row's output is kept OUTSIDE its home: a home is scratch, and one row in five deleted its own
  # `out` before the verdict was read (a stray `environment: .../out: No such file or directory` in the
  # runner's output, and the row's skip lines with it). `logs/` is the run's, so the verdict and the skip
  # lines are always readable, and a failing row's log is already where the FAIL line points.
  out="$FAST_WORK/logs/$(basename "$f").out"
  if [ -n "$ledger_trace" ]; then
    WA_TRACE_FILE="$ledger_trace" LD_PRELOAD="$WA_LEDGER_TRACER" lua_run "$f" "$h" > "$out" 2>&1; c=$?; code=$c
  else
    lua_run "$f" "$h" > "$out" 2>&1; c=$?; code=$c
  fi
  last=$(last_line_of "$out")
  # A row can pass while naming something it could not check (`SKIP <test>: <reason>`, a fixture that is
  # not installed, a component this machine cannot build). A skip inside a green row is invisible in this
  # runner's own output - the log is only kept for a failure - so the lines are collected here and printed
  # under the counts. A skip is never a pass; it is a pass with a named hole, and the hole is spoken.
  grep -h '^SKIP ' "$out" 2>/dev/null | sed "s|^SKIP |$f: |" >> "$FAST_WORK/skips" 2>/dev/null || true
  # The same holes, as a table the JSON result can carry (check<TAB>reason): the printed summary above
  # groups them per suite and keeps only the first reason, which is right for a reader and not enough
  # for a consumer that wants every one.
  if grep -q '^SKIP ' "$out" 2>/dev/null; then
    grep -h '^SKIP ' "$out" 2>/dev/null | sed 's/^SKIP //' | while IFS= read -r reason; do
      printf '%s\t%s\n' "$f" "$reason" >> "$NAMED_SKIPS" 2>/dev/null || true
    done
  fi
  if [ "$c" != 0 ]; then
    kind=$(wa_environment_kind "$c" "$last")
    # A hang is only a hang when the watchdog said so in its own line: an exit 124 on its own is also what
    # a fixture that calls timeout returns, and calling that a hang would be a guess (item 8). The predicate
    # is scripts/lib/fast-watchdog.sh's, not a grep here, so there is one answer to "was this the watchdog".
    if wa_watchdog_hung "$c" "$(cat "$out" 2>/dev/null)"; then kind=hung; last=$(grep "$WA_FAST_WATCHDOG_HANG_LINE" "$out" | tail -1); fi
    # A FAILED ROW'S OWN SCRATCH ROOT IS EVIDENCE (planner amendment 2026-12-02T14:55:12Z): lua_run kept it because
    # the row failed, and the keeper copies every directory a failed row names this way - so the row's private root
    # outlives the run as the copy, exactly as its log does.
    [ -n "${ROW_SCRATCH_ROOT:-}" ] && [ -d "$ROW_SCRATCH_ROOT" ] \
      && printf 'row scratch kept for diagnosis: %s\n' "$ROW_SCRATCH_ROOT" >> "$out"
    cp "$out" "$FAST_WORK/logs/$(basename "$f").log" 2>/dev/null || true
  fi
  ms=$(( $(fast_now_ms) - s ))
  if [ "$c" = 0 ]; then
    record_row pass lua "$f" "$c" "$ms" 0 '' "$s" '' "${ledger_trace##*/}"
    # Stored only when the row said nothing it could not check: a pass with a named hole runs again.
    if [ -n "$ledger_trace" ] && ! grep -q '^SKIP ' "$out" 2>/dev/null; then wa_ledger_store "lua:$f" "$ledger_trace" "$ms"; fi
  else
    record_row fail lua "$f" "$c" "$ms" "$( { [ "$kind" = environment ] || [ "$kind" = hung ]; } && echo 1 || echo 0)" "$(first_error_of "$out")" "$s" '' "${ledger_trace##*/}"
    FAST_STOP_ROW=$f; wa_fast_stop "$f"
  fi
  if [ -n "$flight_fd" ]; then wa_ledger_release; fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$c" "$ms" "$f" "$(printf '%s' "$last" | tr '\t' ' ' | cut -c1-160)" "$kind"
}
export -f lua_run run_lua native wa_fast_row_exec wa_fast_row_seconds wa_fast_watchdog
# A worktree-local hint, never a source of rows. Stably partition the already ordered list
# so ties and the no-timings order stay exactly as they were within each group.
wa_fast_lua_prioritize() { # <hint> <ordered list>
  local hint=$1 list=$2 tmp
  [ -f "$hint" ] && [ -s "$hint" ] || return 0
  # Stage beside the list, but never truncate a fixed staging path left by another writer.
  tmp=$(mktemp "$list.priority.XXXXXX") || return 1
  if awk 'FILENAME == ARGV[1] {failed[$0]=1; next}
       ($0 in failed) {print; next}
       {rest[++n]=$0}
       END {for (i=1; i<=n; i++) print rest[i]}' "$hint" "$list" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$list"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}
wa_fast_lua_save_failures() { # <hint> <final Lua TSV>
  local hint=$1 rows=$2 tmp
  [ -s "$rows" ] && [ ! -d "$hint" ] || return 0
  # A same-directory rename lets overlapping readers see either complete snapshot.
  tmp=$(mktemp "$hint.XXXXXX" 2>/dev/null) || return 0
  if ! awk -F'\t' '$1 ~ /^[1-9][0-9]*$/ && $5=="code" {print $3}' "$rows" > "$tmp" ||
     ! mv -f "$tmp" "$hint"; then
    rm -f "$tmp"
  fi
}
lua_failure_hint=''
if lua_gitdir=$(git rev-parse --absolute-git-dir 2>/dev/null); then
  lua_failure_hint="$lua_gitdir/wa-fast-lua-failures"
  wa_fast_lua_prioritize "$lua_failure_hint" "$work/lua.list" || true
fi
lua_batch_complete=0
xargs -P "$jobs" -I{} bash -c 'run_lua "$1"' _ {} < "$work/lua.list" > "$work/lua.tsv" && lua_batch_complete=1
# The rows the machine could not run: retried once, one at a time, AFTER the batch, so the retry is
# genuinely alone on the machine. A row that passes then is a pass (reported as one); a row that still
# cannot run is marked `, environment` in its FAIL line, which is what the landing queue reads.
envrows=$(awk -F'\t' '$1!=0 && $5=="environment"{print $3}' "$work/lua.tsv")
if [ -n "$envrows" ]; then
  echo "fast: $(printf '%s\n' "$envrows" | grep -c .) row(s) could not run (fork/spawn): retrying them once, serially"
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    h=$(mktemp -d "$FAST_WORK/h.XXXXXX"); log="$FAST_WORK/logs/$(basename "$f").retry.log"; s=$(fast_now_ms); c=0
    wa_environment_retry "lua $f" "$log" lua_run "$f" "$h"; c=$?
    # The serial retry keeps no evidence of its own, so whatever root the row's last attempt left goes with it (a
    # passing attempt removed its root itself, and ROW_SCRATCH_ROOT is already empty then).
    [ -n "${ROW_SCRATCH_ROOT:-}" ] && rm -rf "$ROW_SCRATCH_ROOT" 2>/dev/null
    ROW_SCRATCH_ROOT=''
    kind=ok; [ "$c" != 0 ] && kind=environment
    case "$WA_FAST_RETRY" in
      retried) echo "fast: environment retry passed: $f (exit 0 after the machine refused the first attempt)" ;;
      environment) echo "fast: ENVIRONMENT still cannot run after a serial retry: $f (exit $c)" ;;
      *) cp "$log" "$FAST_WORK/logs/$(basename "$f").log" 2>/dev/null || true ;; # a real failure: keep the retry's log
    esac
    awk -F'\t' -v f="$f" -v c="$c" -v k="$kind" -v ms="$(( $(fast_now_ms) - s ))" -v l="$(last_line_of "$log" | tr '\t' ' ' | cut -c1-160)" \
      'BEGIN{OFS="\t"} $3==f {print c,ms,$3,l,k; next} {print}' "$work/lua.tsv" > "$work/lua.new" && mv "$work/lua.new" "$work/lua.tsv"
    # The JSON row follows the retry: a row that passed alone is a pass, and one that still cannot run is
    # the machine refusing, never a verdict on the code.
    if [ "$c" = 0 ]; then record_row pass lua "$f" "$c" "$(( $(fast_now_ms) - s ))" 0 ''
    else record_row fail lua "$f" "$c" "$(( $(fast_now_ms) - s ))" "$([ "$kind" = environment ] && echo 1 || echo 0)" "$(first_error_of "$log")"; fi
  done <<< "$envrows"
fi
# An interrupted batch or a check-only run must not replace the last Lua snapshot.
if [ "$lua_batch_complete" = 1 ] && [ -s "$work/lua.list" ] && [ -n "$lua_failure_hint" ]; then
  wa_fast_lua_save_failures "$lua_failure_hint" "$work/lua.tsv" 2>/dev/null || true
fi
lua_total=$(wc -l < "$work/lua.list"); lua_fail=$(awk -F'\t' '$1!=0' "$work/lua.tsv" | wc -l)
# THE ROWS THE STOP KEPT FROM RUNNING, counted and named: a skip is never a pass.
lua_notrun=$(awk -F'\t' '$5=="notrun"' "$work/lua.tsv" | wc -l)
# A SKIP IS NOT A PASS, and the line says so: the reader sees that the run stopped, which row stopped it, and how many
# rows were never asked. The result file records each of them as a named skip with the reason.
if [ "${lua_notrun:-0}" -gt 0 ]; then
  echo "fast: ${lua_notrun} row(s) NOT RUN: the run stopped at the first red (${FAST_STOP_ROW:-unknown}); they are named in the result as not-run"
  skipped=$((skipped + lua_notrun))
fi
envleft=$(awk -F'\t' '$1!=0 && $5=="environment"' "$work/lua.tsv" | wc -l)
# (gate-stays-fast 1) The per-row cost table needs yesterday's rows too: the git-path file above is
# OVERWRITTEN by every run, and main-health keeps only the latest record, so the trend over twenty runs
# existed nowhere. Each run also archives its own lua.tsv, named by commit and time, and every fifth run
# is kept: cheap, bounded, and enough for a 20-run trend (scripts/rows-cost.sh reads it).
[ -n "$timings" ] && cp "$work/lua.tsv" "$timings" 2>/dev/null || true
if [ -s "$work/lua.tsv" ]; then
  rows_dir=${WA_ROWS_ARCHIVE:-$HOME/.wasm-agent/main-health/rows}
  mkdir -p "$rows_dir" 2>/dev/null && {
    keep="$rows_dir/$(date -u +%Y%m%dT%H%M%SZ)-$(git rev-parse --short HEAD 2>/dev/null || echo nosha).tsv"
    cp "$work/lua.tsv" "$keep" 2>/dev/null || true
    ls -1t "$rows_dir"/*.tsv 2>/dev/null | tail -n +41 | xargs -r rm -f
  }
fi
ran=$((ran + lua_total - lua_notrun)); fails=$((fails + lua_fail));
awk -F'\t' '$1!=0{ if ($5=="hung") printf "FAIL lua %s (hung): %s\n",$3,$4; else if ($5=="environment") printf "FAIL lua %s (exit %s, environment): %s\n",$3,$1,$4; else printf "FAIL lua %s (exit %s): %s\n",$3,$1,$4 }' "$work/lua.tsv"
# refusals-that-help (e): the one line above names the row and its first error. A mission then re-runs the
# row by hand to learn the rest, so each failed row also gets: EVERY assertion the row printed (not the
# first, not the last), the log this run kept for it, and whether the verdict is the first attempt or a
# retry (a row the machine refused once and then ran is a different fact from one that ran and failed).
awk -F'\t' '$1!=0 && $5!="hung" && $5!="environment" {print $3}' "$work/lua.tsv" | while IFS= read -r failed_row; do
  [ -n "$failed_row" ] || continue
  log="$work/logs/$(basename "$failed_row").log"
  retrylog="$work/logs/$(basename "$failed_row").retry.log"
  attempts="1 (first run)"
  [ -f "$retrylog" ] && attempts="2 (the first attempt was refused by the machine: see .retry.log)"
  echo "fast:   $failed_row"
  echo "fast:     attempt: $attempts"
  evidence=$(wa_fast_keep_row "$failed_row" "$log") && echo "fast:     evidence: $evidence"
  if [ -f "$log" ]; then
    echo "fast:     log: $log"
    wa_fast_row_failure_lines "$log" 5 | while IFS= read -r line; do
      echo "fast:     failed: $(printf '%s' "$line" | cut -c1-200)"
    done
    n=$(wa_fast_row_failure_lines "$log" 100 | grep -c . )
    [ "${n:-0}" -gt 5 ] && echo "fast:     ($n matching lines in the log; the five above are the first)"
  else
    echo "fast:     log: (none kept at $log)"
  fi
done

# Which tree and which binary produced the verdicts below: a report that cannot say this is not a report
# (refusals-that-help (e)). The binary is the one every Lua row in this run was given.
echo "fast: tree $(git rev-parse --short HEAD 2>/dev/null || echo unknown) binary ${FAST_LUA_BIN:-${WA_BIN:-unknown}}"
echo "fast: lua $((lua_total - lua_fail - lua_notrun))/$lua_total passed ($(wa_fast_row_skips | grep -c . ) excluded: scripts/fast-path.exclude)"
[ "$envleft" -gt 0 ] && echo "fast: $envleft of them never ran: the machine ran out of processes (fork/spawn), see scripts/lib/fast-environment.sh"
# A hung row is neither a pass nor a verdict on the code, and it is counted apart from both: its process
# group was killed (scripts/lib/fast-watchdog.sh), so the run that follows it is not measuring a tree that
# leaked a writer, a lock or a pipe into it.
hungleft=$(awk -F'\t' '$1!=0 && $5=="hung"' "$work/lua.tsv" | wc -l)
[ "$hungleft" -gt 0 ] && echo "fast: $hungleft row(s) HUNG and were killed with their whole process group: the line names the row, the seconds and the group (see scripts/lib/fast-watchdog.sh)"
# A component this runner PROMISED cannot be missing in the row that asked for it. The row names the
# artifact in its own text (`WA_<NAME>_COMPONENT_WASM`), `lua_run` installs that artifact in the row's own
# directory and hands the host the override - so a row that reports the component missing is the runner
# failing, not the test skipping. Measured once, on wasm_the_first: the component list was a shell variable
# that never reached the row's worker, so every seam suite skipped while the build line above said the set
# was installed. This is the check that would have caught it, from the two facts the run already has.
for promised in $FAST_COMPONENT_NAMES; do
  [ -n "${FAST_COMPONENT_SOURCE:-}" ] && [ -f "$FAST_COMPONENT_SOURCE/$promised.wasm" ] || continue
  upper=$(printf '%s' "$promised" | tr '[:lower:]-' '[:upper:]_')
  grep -q "WA_${upper}_COMPONENT_WASM" scripts/test-*.lua 2>/dev/null || continue
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    grep -q "WA_${upper}_COMPONENT_WASM" "$f" 2>/dev/null || continue
    log="$work/logs/$(basename "$f").out"
    [ -f "$log" ] || continue
    if grep -qE "no ${promised} component|component_not_installed:${promised}|component_unavailable:component_not_installed:${promised}" "$log" 2>/dev/null; then
      fails=$((fails + 1))
      echo "FAIL component-provisioning $f (exit 1): the runner promised $promised (a pinned copy in this row's own home) and the row reports it missing: $(grep -m1 -E "no ${promised} component|component_not_installed:${promised}" "$log" | cut -c1-160)"
    fi
  done <<< "$(awk -F'\t' '{print $3}' "$work/lua.tsv")"
done
# The row-environment probe must have RUN and PASSED, not merely exited 0. It is the one row that can say
# whether the variables this runner sets arrive in the node (`scripts/test-fast-row-environment.lua`), so a
# probe that skipped - the table it reads was dropped, which is exactly the incident - would otherwise let
# the run call itself green by saying nothing. Its own failure is already a FAIL row; this covers the
# silent case. A first-red stop is not an execution: its placeholder exit 0 does not require a marker.
probe_row=scripts/test-fast-row-environment.lua
probe_status=$(awk -F'\t' -v f="$probe_row" '$3==f {print ($5=="notrun" ? $5 : $1); exit}' "$work/lua.tsv" 2>/dev/null)
if [ "${probe_status:-missing}" = "0" ] && ! grep -q '^fast row environment ok' "$work/logs/$(basename "$probe_row").out" 2>/dev/null; then
  fails=$((fails + 1))
  echo "FAIL fast-row-environment (exit 1): the probe row passed without confirming the table it was given: $(last_line_of "$work/logs/$(basename "$probe_row").out")"
elif [ -z "${probe_status:-}" ] && [ "${fast_checks_alone:-0}" = 1 ]; then
  # A request for named checks alone runs no Lua row, so there is no row whose variables the probe could vouch for.
  :
elif [ -z "${probe_status:-}" ]; then
  fails=$((fails + 1))
  echo "FAIL fast-row-environment (exit 1): $probe_row never ran, so nothing checked that this runner's variables reach its rows"
fi
# The holes in those passes, by name: a row that could not check what it is about says so, and this is
# where a reader sees it without opening 150 logs. Grouped per test - one suite can name thirty of them
# (the hooks seam names one per case it cannot run) - with the count and the first reason, so the
# summary stays a table instead of thirty repeats. `sort -u` first: a serial retry appends again.
if [ -s "$work/skips" ]; then
  echo "fast: $(sort -u "$work/skips" | grep -c .) named skip(s) inside passing rows (a skip is not a pass):"
  sort -u "$work/skips" | awk -F': ' '
    { test = $1; if (!(test in seen)) { seen[test] = 1; order[++n] = test; first[test] = $0 }
      count[test]++ }
    END { for (i = 1; i <= n; i++) { t = order[i]; line = first[t]; sub(/^[^:]*: /, "", line)
            printf "fast:   %s: %d skip(s), first: %s\n", t, count[t], substr(line, 1, 150) } }'
fi

# ---- 2. Rust: the crates this change touches ----------------------------------------------------------
if [ "${WA_FAST_IN_DOCKER:-}" = 1 ]; then
  echo "fast: rust SKIPPED (inside the sandbox image: no toolchain; run on a node with cargo)"; skipped=$((skipped + 1))
  record_row skip rust 'rust (all crates)' 0 0 0 'inside the sandbox image: no toolchain; run on a node with cargo'
elif [ "${fast_checks_alone:-0}" = 1 ]; then
  # Not a skip: the request asked about named checks alone, so no crate was asked about (counted nowhere).
  echo "fast: rust NOT RUN: WA_FAST_ROWS names check(s) alone"
elif ! command -v cargo >/dev/null 2>&1; then
  echo "fast: rust SKIPPED (cargo not on PATH)"; skipped=$((skipped + 1))
  record_row skip rust 'rust (all crates)' 0 0 0 'cargo is not on PATH'
else
  # Test builds, not shippable ones - but NOT empty ones when a prepared asset directory is here. The
  # empty switch (WA_CODEMODE_ALLOW_EMPTY=1) is what the gate sets, and it does not only relax the build
  # script: `cargo test --release` rebuilds `target/release/wa` with NO code-mode assets, so a later row
  # - or a later run of this script - finds a node that cannot run code mode at all (measured: 72 598 376
  # B empty vs 73 904 880 B with assets). With the assets, the test build is the same artifact shape as
  # the shipping one, so a test run cannot replace a capable node with an incapable one.
  if [ -n "${FAST_CODEMODE_ASSETS:-}" ] && [ -d "$FAST_CODEMODE_ASSETS" ]; then
    export WA_CODEMODE_BUILD_ASSETS="$FAST_CODEMODE_ASSETS"
    unset WA_CODEMODE_ALLOW_EMPTY
  else
    export WA_CODEMODE_ALLOW_EMPTY=1
  fi
  base=$(git merge-base HEAD origin/main 2>/dev/null || echo HEAD)
  changed=$( { git diff --name-only "$base" -- rust; git diff --name-only -- rust; git diff --name-only --cached -- rust; } | sort -u)
  # THE LOCK AND THE MEMBERS GO TOGETHER (27/11, P0). 26dcbb41 deleted `members = [...]` from rust/Cargo.toml
  # and nothing in this path noticed: with no members cargo wants the lock REWRITTEN, every `--locked` build
  # refuses ("cannot update the lock file ... because --locked was passed"), and it surfaced only when the
  # release publish failed hours later. The check is one `cargo metadata` and it names the cause instead.
  if grep -qE '^rust/(Cargo\.toml|Cargo\.lock|[^/]+/Cargo\.toml)$' <<< "$changed"; then
    s_ms=$(fast_now_ms)
    if locked_out=$(wa_cargo_lock_matches "$PWD"); then
      record_row pass rust 'rust: the lock matches the members' 0 "$(( $(fast_now_ms) - s_ms ))" 0 ''
      ran=$((ran + 1))
    else
      record_row fail rust 'rust: the lock matches the members' 1 "$(( $(fast_now_ms) - s_ms ))" 0 \
        "rust/Cargo.toml (or a member's Cargo.toml) changed and the lock no longer matches it: cargo --locked says \`$(printf '%s' "$locked_out" | tr '\n' ' ' | cut -c1-200)\`. Run \`cargo metadata --offline\` (or \`cargo update --workspace --offline\`) in rust/ and commit rust/Cargo.lock with this change."
      # THE FAILURE IS PRINTED BY NAME (29/11): this row was recorded and counted but never echoed, so a landing saw
      # "1 failed" with no FAIL line and refused as unproven ("names no failing test"). The cause it met then was not
      # the lock at all - a locked crate cargo had evicted from its cache (`failed to download hermit-abi`, offline);
      # `cargo fetch --locked` in rust/ restores it.
      echo "FAIL rust: the lock matches the members (exit 1): $(printf '%s' "$locked_out" | tr '\n' ' ' | cut -c1-200)"
      ran=$((ran + 1)); fails=$((fails + 1))
    fi
  fi
  crates=""
  # The crates of the host split (docs/KERNEL.md) are listed by their directory, so a change under
  # rust/wa-term/ tests wa-term instead of rebuilding and testing the whole binary.
  # wa-whatsapp-outbox is the explicit-send payload/JID/dedupe crate and wa-whatsapp-index the query
  # request/answer seam; both are shared by the node and the wa-whatsapp component, and both are
  # workspace members with no host dependency, so they are cheap here. The component itself is its own
  # workspace and is built and tested from its directory (docs/SERVICE-COMPONENTS.md).
  # wa-model-gateway is the model gateway's rules (`docs/MODEL-GATEWAY.md`): a leaf crate with no host
  # dependency, so its 79 native tests are seconds, and they are the only place the seam's decisions are
  # exercised (the component itself is its own workspace, like every other component).
  # wa-tool-progress is the long-call row's decision (`docs/TOOL-PROGRESS.md`): a leaf with one
  # dependency, and the only place the parsers, the clocks and the stall rule are exercised.
  # wa-model-router is the routing-policy modules (`wit/model/router.wit`, docs/MODEL-GATEWAY.md) and
  # wa-fleetview the fleet-view record contract (docs/FLEET-OPS.md); both are leaves with one dependency,
  # so their tests are seconds and there is no reason to leave them out.
  # wa-tls is the one answer to "whose certificates do we trust" (SSL_CERT_FILE / SSL_CERT_DIR, review
  # r1 item 5): a change there decides the anchors of every other rust row, and until now the fast path
  # never ran its own tests at all - the row list is explicit, so a crate left out of it is a crate
  # whose tests do not run however it changed.
  # wa-grant-policy decides what every other component may do, and its tests ran in no row at all until
  # 23/11: that is how policies/default.json came to refuse queue and holds, the two keys the
  # wa-whatsapp component writes on every settle, with nothing red anywhere. One of its tests now holds
  # the shipped policy against that component's own write sites.
  # wa-keystore is the crate every other vault row depends on and the one whose decisions are invisible
  # from above it: which protection wraps the root key, what a wrapped-root file is read as, and what a
  # kernel-keyring refusal means. Its tests are seconds (a leaf with ring/chacha20/argon2), and until now
  # they ran nowhere in the fast path - which is how two defects in it reached a landing (13/11: the key
  # quota leak behind `keystore_keyring_unavailable`, and a wrapped root read with the wrong cipher behind
  # `sealed_blob_version_unknown`).
  for crate in wa-sqlite wa-host wa-host-support wa-governance wa-term wa-rendezvous wa-kernel-runtime wa-capabilities wa-operation wa-jobs wa-graph wa-sentinel wa-whatsapp-outbox wa-email-outbox wa-whatsapp-index wa-mesh wa-stt-remote wa-model-gateway wa-tool-progress wa-model-router wa-fleetview wa-keystore wa-tls wa-grant-policy; do
    # A HERE-STRING, NOT A PIPE (measured 19/11: under \`set -o pipefail\`, \`printf | grep -q\` fails about 0.15% of the
    # time - grep exits at the first match and printf dies of SIGPIPE - and here that silently DROPS a crate from the
    # run, so the fast path tested less than it said. Measured: 3 false failures in 2000 calls.)
    if [ "$all_rust" = 1 ] || grep -q "^rust/$crate/" <<< "$changed"; then crates="$crates $crate"; fi
  done
  grep -qE '^rust/(Cargo\.(toml|lock))$' <<< "$changed" && [ "$all_rust" = 0 ] && crates=" wa-sqlite wa-host wa-host-support wa-governance wa-term wa-rendezvous wa-kernel-runtime wa-capabilities wa-operation wa-jobs wa-graph wa-mesh wa-tls"
  # ANY CHANGED WORKSPACE CRATE IS TESTED (10/12). The list above is explicit, and a crate left out of it is a crate
  # whose tests never run however it changed: measured 10/12, change/clean-guards changed rust/wa-disk and its proof
  # ran the whole Lua suite (2178 s) but not one wa-disk test. A changed rust/<crate>/ that has a Cargo.toml and is a
  # workspace member is added here; one that is not a member is left to the members check above (cargo would refuse
  # `-p` for it). Unknown membership (the members line cannot be read) adds the crate anyway: a red that names it is
  # better than a test that silently did not run.
  if [ "$all_rust" = 0 ]; then
    fast_members=$(sed -n 's/^members *= *\[\(.*\)\]/\1/p' rust/Cargo.toml 2>/dev/null | tr -d ' "' | tr ',' '\n')
    while IFS= read -r one; do
      [ -n "$one" ] && [ -f "rust/$one/Cargo.toml" ] || continue
      case " $crates " in *" $one "*) continue ;; esac
      if [ -n "$fast_members" ] && ! grep -qx -- "$one" <<< "$fast_members"; then continue; fi
      crates="$crates $one"
      echo "fast: rust - $one changed and is a workspace member: its tests run (not in the explicit list)"
    done <<< "$(sed -n 's#^rust/\([^/]*\)/.*#\1#p' <<< "$changed" | sort -u)"
  fi
  if [ -z "$crates" ]; then echo "fast: rust - no crate touched"; fi
  # A RUST ROW GETS ITS OWN HOME (review r2, item 3). Two wa-capabilities tests (operations::
  # adoption_survives_the_relay_deadline and operations::await_returns_at_its_own_wait) START REAL
  # OPERATIONS and refuse to run outside a scratch HOME - they were red on origin/main for exactly that
  # reason, on any machine whose HOME is the operator's. The gate runs them with HOME=$GATE_HOME; this
  # runner gave Rust rows no home at all. Each row now gets a scratch HOME of its own, and CARGO_HOME and
  # the target dir still point where they did, so `--offline` keeps resolving the same registry cache.
  # CARGO_HOME and RUSTUP_HOME are captured from the REAL environment before HOME changes, so --offline
  # keeps resolving the same registry and toolchain (review r3: the earlier comment claimed this and the
  # code did not do it).
  real_cargo_home="${CARGO_HOME:-$HOME/.cargo}"
  real_rustup_home="${RUSTUP_HOME:-$HOME/.rustup}"
  rust_home=''
  if command -v mktemp >/dev/null 2>&1; then rust_home=$(mktemp -d "$work/home.XXXXXX" 2>/dev/null || true); fi
  if [ -z "$rust_home" ]; then
    # A SKIP that is recorded, never a silent success. The old line ran `return 0 2>/dev/null || exit 0`
    # at top level: the whole fast path ended with success and every later row was skipped unannounced
    # (review r3, B-fast).
    echo "SKIP: the Rust rows need a scratch HOME and mktemp failed"
    record_row skip rust 'rust rows' 0 0 0 'mktemp failed: the Rust rows need a scratch HOME and the operator own is refused'
    skipped=$((skipped + 1))
  fi
  # THE TERMINAL PROGRAM the wire rows attach to (mission wa-term-own-program, slice 1). It is a binary
  # of its own - that is what the move buys - so nothing here builds it by accident: wasm-agent's
  # rust/wa-capabilities tests/term_remote.rs and scripts/test-term-remote-pty.mjs both drive the REAL
  # `wa-term`, and both FAIL by name when it is missing rather than comparing nothing. Built into the
  # same target dir the crate loop and the pty rows use, so the pair (`wa` and `wa-term`) is the one
  # this tree makes.
  if [ -n "$rust_home" ]; then
    pstart=$(fast_now_ms); program_rc=0
    HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(wa_build_jobs)}" fast_binary_stamped wa_build_host_lock cargo build --release --offline --manifest-path rust/Cargo.toml -p wa-term --bin wa-term > "$work/build-wa-term-program.log" 2>&1 || program_rc=$?
    wa_build_time_record crate 'wa-term (program)' "$(( $(fast_now_ms) - pstart ))" "$(wa_build_time_note "$work/build-wa-term-program.log" "$program_rc")"
  fi
  # THE COMPANIONS ARE THIS TREE'S (29/11): a test that starts an operation reaches wa-operations-supervisor,
  # found beside the executable or on PATH - and a test binary runs from target/release/build/<crate>/out, beside
  # neither. Measured: three host heartbeat_tests failed with operations_supervisor_missing on every fast run.
  # This tree's own target/release goes first on PATH for the Rust rows, so they find the programs this run
  # built, never an installed copy.
  # THE PINNED COMPANIONS FIRST (mission three-flakies-at-the-source, second commit): wa-term, wa-sentinel and
  # wa-operations-supervisor are found here, beside the pinned node, before the build root this run shares with
  # every other run in this worktree.
  rust_path="$work/bin:${fast_build_target:-$ROOT/rust/target}/release:$PATH"
  # AND THIS RUN'S COMPONENTS (29/11): since everything-is-a-component (5cad68936, 87b1f7486, 28/11) the WhatsApp
  # query, outbox and email-send rules are components, and a node test with none installed answers
  # *_component_absent before the rule it asserts - nine wa-capabilities tests read that word instead of their own.
  # They get the set the Lua rows get (built from this tree above), copied so no test writes into the cache - and
  # the same directory is the one the service tests copy a component from (WA_TEST_SERVICE_DIR): registry_row
  # boots the real wa-whatsapp and read it from ~/.wasm-agent/components, which a scratch HOME never has.
  rust_components=""
  if [ -n "${FAST_COMPONENT_SOURCE:-}" ] && mkdir -p "$work/rust-components" 2>/dev/null \
     && cp "$FAST_COMPONENT_SOURCE"/*.wasm "$FAST_COMPONENT_SOURCE"/*.wasm.sha256 "$FAST_COMPONENT_SOURCE"/*.json "$work/rust-components/" 2>/dev/null; then
    # The artifacts only: the cache also holds a component's own state directories (wa-whatsapp.state), and
    # a plain copy of those failed the whole step - measured, the rows then got no components at all.
    rust_components="$(native "$work/rust-components")"
  else
    echo "fast: rust rows get NO components (the component build above was skipped): tests that ask one answer *_component_absent"
  fi
  # THE CRATE TESTS DRAW THROUGH wa-term TOO (root cause, 12/12). host.rs program_screen() finds the
  # program BESIDE THE TEST BINARY - the cargo target dir - and not the run's scratch bin dir where the
  # early build above puts it. A tree whose target dir has no release/wa-term therefore panicked seven
  # mouse and terminal tests with "no wa-term program beside the test binary" (wa-capabilities charged,
  # three proof rounds spent). Built here, in the tests' own target dir, before any crate runs; a build
  # that fails is named by its exit code, never swallowed.
  if [ -n "$rust_home" ]; then
    t_rc=0
    HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(wa_build_jobs)}" WA_CODEMODE_ALLOW_EMPTY=1 fast_binary_stamped wa_build_host_lock cargo build --release --offline --manifest-path rust/Cargo.toml -p wa-term --bin wa-term > "$work/build-wa-term-tests.log" 2>&1 || t_rc=$?
    [ "$t_rc" = 0 ] || echo "fast: the terminal program the crate tests draw through did not build (exit $t_rc): $work/build-wa-term-tests.log"
  fi
  for crate in $( [ -n "$rust_home" ] && printf '%s' "$crates" ); do
    # THE BUILD, measured as the build the tests themselves need - never a second one. 'cargo test
    # --no-run' in the tests' own profile compiles exactly what the row below runs, and the row then
    # reuses that compile, so the number the module claim rests on is the cost of the crate's test build
    # and is paid once (ARCHITECTURE.md, "Modules over the monolith"). The seconds the tests then take
    # are the row's own measurement.
    if [ "$crate" = wa-sentinel ]; then test_args="--manifest-path rust/wa-sentinel/Cargo.toml"
    else test_args="--release --manifest-path rust/Cargo.toml -p $crate"; fi
    bstart=$(fast_now_ms); build_rc=0
    # The exit code is KEPT, not discarded: a build that failed compiled nothing, and the note must say
    # so rather than print the warm row's sentence under a red one (scripts/lib/build-times.sh).
    HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$(wa_build_jobs)}" fast_binary_stamped wa_build_host_lock cargo test --no-run --offline $test_args > "$work/build-$crate.log" 2>&1 || build_rc=$?
    wa_build_time_record crate "$crate" "$(( $(fast_now_ms) - bstart ))" "$(wa_build_time_note "$work/build-$crate.log" "$build_rc")"
    s=$(date +%s)
    if [ "$crate" = wa-sentinel ]; then
      PATH="$rust_path" WA_COMPONENTS_DIR="$rust_components" WA_TEST_SERVICE_DIR="$rust_components" HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" fast_binary_stamped cargo test --offline --manifest-path rust/wa-sentinel/Cargo.toml -- --test-threads=1 > "$work/rust-$crate.log" 2>&1
    elif [ "$crate" = wa-capabilities ]; then
      # wa-capabilities holds the streaming timeout tests (http_transport's phase budgets: 250 ms for
      # response headers, 500 ms of body silence) next to the agent-core pool's heavy ones. Those
      # budgets are wall-clock facts about a *quiet* process, so they get their own process: the rest
      # of the crate first (the pool's engines, compiles and wasm instances cannot starve them), then
      # the streaming tests alone. Neither run skips anything - the split is the isolation, not a
      # filter on what is proved (docs/KERNEL.md, "A2.3").
      PATH="$rust_path" WA_COMPONENTS_DIR="$rust_components" WA_TEST_SERVICE_DIR="$rust_components" HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" fast_binary_stamped cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities \
        -- --skip http_transport::streaming_timeout_tests > "$work/rust-$crate.log" 2>&1 \
      && PATH="$rust_path" WA_COMPONENTS_DIR="$rust_components" WA_TEST_SERVICE_DIR="$rust_components" HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" fast_binary_stamped cargo test --release --offline --manifest-path rust/Cargo.toml -p wa-capabilities \
        -- http_transport::streaming_timeout_tests >> "$work/rust-$crate.log" 2>&1
    else
      PATH="$rust_path" WA_COMPONENTS_DIR="$rust_components" WA_TEST_SERVICE_DIR="$rust_components" HOME="$rust_home" CARGO_HOME="$real_cargo_home" RUSTUP_HOME="$real_rustup_home" CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}" fast_binary_stamped cargo test --release --offline --manifest-path rust/Cargo.toml -p "$crate" > "$work/rust-$crate.log" 2>&1
    fi
    c=$?; ran=$((ran + 1)); ms=$(( ($(date +%s) - s) * 1000 ))
    if [ "$c" = 0 ]; then echo "fast: rust $crate ok ($(( $(date +%s) - s ))s)"; record_row pass rust "rust $crate" "$c" "$ms" 0 ''
    else fails=$((fails + 1)); echo "FAIL rust $crate (exit $c):"; { grep -E -A2 "panicked at|^error" "$work/rust-$crate.log" || tail -5 "$work/rust-$crate.log"; } | head -24
      record_row fail rust "rust $crate" "$c" "$ms" 0 "$(first_error_of "$work/rust-$crate.log")"; fi
  done
  # (A failing row prints each panic WITH the two lines under it - the assertion and its values, 29/11: the
  # panic line alone named a test and a line number, and the reason was only in a log fast does not keep.)
  # A COMPONENT IS ITS OWN CARGO WORKSPACE, so the `-p` loop above cannot reach its tests: they are run
  # from its own directory. Until now nothing ran them automatically anywhere - the component suite was
  # green only when someone ran it by hand, which is how the 13/11 `contacts` defect (every name query
  # answering `count: 0` on a full index) reached a deploy beside component tests that passed. Same rule
  # as the crates above: a component this change touches has its tests run here, into this tree's child
  # of the one build root (docs/ONEROOT.md) so no build lands inside the checkout.
  for component in $(printf '%s\n' "$changed" | sed -n 's|^rust/components/\([^/]*\)/.*|\1|p' | sort -u); do
    [ -f "rust/components/$component/Cargo.toml" ] || continue
    s=$(date +%s)
    CARGO_TARGET_DIR="${fast_build_target:-$ROOT/rust/target}/components/$component" \
      cargo test --offline --manifest-path "rust/components/$component/Cargo.toml" > "$work/rust-component-$component.log" 2>&1
    c=$?; ran=$((ran + 1)); ms=$(( ($(date +%s) - s) * 1000 ))
    if [ "$c" = 0 ]; then echo "fast: rust component $component ok ($(( $(date +%s) - s ))s)"; record_row pass rust "rust component $component" "$c" "$ms" 0 ''
    else fails=$((fails + 1)); echo "FAIL rust component $component (exit $c):"; { grep -E -A2 "panicked at|^error" "$work/rust-component-$component.log" || tail -5 "$work/rust-component-$component.log"; } | head -24
      record_row fail rust "rust component $component" "$c" "$ms" 0 "$(first_error_of "$work/rust-component-$component.log")"; fi
  done
fi

# ---- 3. contract checks -------------------------------------------------------------------------------
# THE CHECK ROWS RUN IN A POOL (29/11). Measured on ca826d388: the Lua rows took 3 min of wall clock 8-wide, and
# then these rows took 17 min ONE AT A TIME (1041 s of 1245 s) - the suite's whole cost past Victor's ten minutes.
# Each row already owns its scratch home, its port and its private tmux server (scripts/lib/tmux-session.mjs), so
# up to WA_FAST_CHECK_JOBS (default 4; 1 = the old serial order) run at once. A row's output is buffered and printed
# in the order the rows are listed, and its verdict counts exactly as before. A row that measures the MACHINE
# rather than itself (what /tmp holds, which processes are orphaned) cannot share it, so check_alone drains the
# pool first and runs it by itself.
check_jobs=${WA_FAST_CHECK_JOBS:-4}
case "$check_jobs" in ''|*[!0-9]*) check_jobs=4 ;; esac
# wait -n is bash 4.3+; an older bash runs the rows in order. Asked of the VERSION: probing `wait -n` with no
# child answers 127 on every bash, which silently ran the whole pool serially (measured 29/11: 850 s of rows in 857 s).
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 3 ]; }; then check_jobs=1; fi
check_seq=0; check_pending=""
mkdir -p "$work/checks" 2>/dev/null || check_jobs=1
check() {
  if [ "$check_jobs" -le 1 ]; then check_now "$@"; return; fi
  check_seq=$((check_seq + 1)); local tag; tag=$(printf '%04d' "$check_seq")
  while [ "$(jobs -rp | wc -l)" -ge "$check_jobs" ]; do wait -n 2>/dev/null || break; done
  ( ran=0 fails=0 skipped=0 envfails=0 failed_rows=""
    check_now "$@" > "$work/checks/$tag.out" 2>&1
    printf '%s\t%s\t%s\t%s\t%s\n' "$ran" "$fails" "$skipped" "$envfails" "$failed_rows" > "$work/checks/$tag.tally" ) &
  check_pending="$check_pending $tag"
}
check_drain() { # wait for the pool, then print each row's lines and add its counts, in listed order
  local tag r f s e rows
  wait
  for tag in $check_pending; do
    cat "$work/checks/$tag.out" 2>/dev/null
    if IFS="$(printf '\t')" read -r r f s e rows < "$work/checks/$tag.tally" 2>/dev/null; then
      ran=$((ran + r)); fails=$((fails + f)); skipped=$((skipped + s)); envfails=$((${envfails:-0} + e))
      [ -n "$rows" ] && failed_rows="$failed_rows $rows"
    else
      fails=$((fails + 1)); failed_rows="$failed_rows pool-row-$tag"
      echo "FAIL pool-row-$tag: the row left no tally (its output: $work/checks/$tag.out)"
    fi
  done
  check_pending=""
}
check_alone() { check_drain; WA_LEDGER_NEVER=1 check_now "$@"; }
# A STRAY LINE OF PROSE IS A RED ROW, NOT A WARNING (Fable 02/12 16:42Z). MEASURED: two comment lines of
# scripts/ship-check.sh lost their "# " and bash ran them as commands on every proof; the row exited 0, so its log
# carried "scripts/ship-check.sh: line 39: is: command not found" and nothing went red. bash -n cannot see it (it is
# valid syntax) and the exit code hides it, so a script of ours that ran a command it does not have is recorded RED
# when its output carries one of these lines naming a file under THIS repository's scripts/ tree:
#   <file>: line <N>: <word>: command not found
# The file must be ours AND exist: a row that provokes a missing command inside a captured sub-shell prints its own
# /tmp path (and that output never reaches the row's stream), and a Lua row's message is not this shape. The pattern
# is anchored - do not widen it.
wa_fast_stray_command_line() { # <log> [root] -> file:line for each stray line of ours, nothing when clean
  local log=${1:-} root=${2:-${ROOT:-$(pwd)}} hit f line_no out=''
  [ -r "$log" ] || return 0
  root=$(realpath -m -- "$root" 2>/dev/null || printf '%s' "$root")
  while IFS= read -r hit; do
    [ -n "$hit" ] || continue
    f=${hit%: line *}
    line_no=${hit#*: line }; line_no=${line_no%%:*}
    case "$f" in /*) ;; *) f="$root/$f" ;; esac
    f=$(realpath -m -- "$f" 2>/dev/null || printf '%s' "$f")
    case "$f" in
      "$root"/scripts/*) [ -f "$f" ] && out="${out}${out:+, }${f#"$root"/}:$line_no" ;;
    esac
  done < <(grep -E '^.*: line [0-9]+: .*: command not found$' "$log" 2>/dev/null)
  printf '%s' "$out"
}

check_now() { name=$1; shift
  # A SHIP RUNS THE CHECKS ITS DIFF REACHES (five-lanes step 1, 30/11): WA_FAST_CHECKS names them, one per line
  # (scripts/lib/ship-select.mjs derives the list; scripts/ship-check.sh passes it). A check it does not name is
  # not run here - it runs beside the train, in main-health - and is not counted as ran, passed or skipped.
  if [ -n "${WA_FAST_CHECKS:-}" ] && ! grep -qxF -- "$name" "$WA_FAST_CHECKS" 2>/dev/null; then return 0; fi
  # A CHECK HAS A ROW TOO (mission contract-checks-are-rows, 02/12). WA_FAST_CHECKS above is the ship's REQUEST;
  # this is the runner's own answer to "does this change reach what the check tests" (scripts/lib/fast-rows.sh,
  # wa_fast_checks_for): `skip` for a ruled check the diff does not reach, and no line at all for a check that is
  # not a row yet, which runs. Read here rather than in a helper so the row's own read-out test
  # (scripts/test-fast-skip-count.sh) can eval this function with nothing but fast.sh: with no selection file in
  # the environment the guard is inert, which is exactly a full run.
  if [ -n "${WA_FAST_CHECK_SELECTION:-}" ]; then
    case "$(awk -F'\t' -v n="$name" '$2 == n { print $1; exit }' "$WA_FAST_CHECK_SELECTION" 2>/dev/null)" in
      skip) echo "fast: $name NOT RUN: $(awk -F'\t' -v n="$name" '$2 == n { print $3; exit }' "$WA_FAST_CHECK_SELECTION" 2>/dev/null)"; return 0 ;;
    esac
  fi
  # THE LEDGER FIRST (06/12): a check whose recorded inputs are all unchanged passed already, and is not started.
  # Never for a row that measures the machine (check_alone sets WA_LEDGER_NEVER): its input is not the tree.
  local ledger_attempt=$BASHPID.$RANDOM$RANDOM ledger_trace='' ledger_line='' flight_fd=''
  if wa_ledger_on && [ -z "${WA_LEDGER_NEVER:-}" ]; then
    if ledger_line=$(wa_ledger_check "check:$name") || wa_ledger_flight "check:$name"; then
      ran=$((ran + 1))
      echo "fast: $name ok (0ms)"; echo "fast:   $ledger_line"
      record_row pass checks "$name" 0 0 0 '' '' hit
      return 0
    fi
    ledger_trace=$(wa_ledger_trace_file "check:$name")
  fi
  s=$(fast_now_ms)
  # EVERY ROW HAS ITS OWN NODE HOME (29/11). WASM_AGENT_HOME is where the product keeps its state
  # (rust/wa-host-support/src/paths.rs resolve_home); a row that did not set one read and wrote the operator's live
  # ~/.wasm-agent. MEASURED: run-logged-once refused landings #124 and #129 with "turn not started: deploy_waiting" -
  # the laptop's own deploy, read from the real sentinel box. The default is a private home per row; the installed
  # components are linked in read-only use, since the node loads them from <home>/.wasm-agent/components. A row that
  # names its own WASM_AGENT_HOME keeps it.
  local row_home="$work/homes/$name"
  if [ -z "${WASM_AGENT_HOME:-}" ]; then
    mkdir -p "$row_home/.wasm-agent"
    [ -d "${WA_FAST_REAL_STATE:-$HOME/.wasm-agent}/components" ] && [ ! -e "$row_home/.wasm-agent/components" ] \
      && ln -s "${WA_FAST_REAL_STATE:-$HOME/.wasm-agent}/components" "$row_home/.wasm-agent/components"
  fi
  # A CHECK ROW'S SCRATCH ROOT IS ITS OWN (measured 02/12, mission three-flakies-at-the-source). WA_TEST_ROOT is
  # ONE directory for the whole run ("mkdir -p $work/rows", exported below), so a row that treats the root it
  # was handed as its own scratch deletes the scratch of every row it runs beside - and the deletion never
  # appears in the victim's own line: nodes-probe-real answered "lua/core/memory.lua:440: disk I/O error" from a
  # ledger whose directory was gone, nodes-probe-not-attached lost its stub between cp and node, mission-amend
  # answered ENOENT from mkdtemp on the root itself. Three rows were red in proof after proof for that alone.
  # Each row gets a directory of its own under the run's root, so no row can reach another's however it cleans up.
  local row_rows="${WA_TEST_ROOT:-$work/rows}/$name" row_why=''
  mkdir -p "$row_rows" 2>/dev/null || row_why="mkdir -p $row_rows -> nil"
  # IT FAILS CLOSED (planner amendment 2026-12-02T14:55:12Z): never the shared root - that is the state this runner
  # just removed. A check whose own root cannot be made is NOT RUN, and says so in the machine's own words
  # (`mkdir -p ... -> nil` is wa_environment_reason's signature): a named environment row, retried once serially,
  # never a verdict about the code. Its root is removed when the row ends (see the end of this function).
  # THE ROW'S ENVIRONMENT IS THE RUNNER'S, NOT THE CALLER'S (wa_row_unset_flags, scripts/lib/fast-row-exec.sh: the
  # same allow-list every Lua row has had since the node-ops round). MEASURED (mission
  # prove-environment-sees-what-health-sees, 02/12): a prove runs ship-check from an orchestrator turn, so every
  # contract check inherited WASM_AGENT_IN_TURN=1, WASM_AGENT_PROVENANCE=orchestrator, the TURN's WASM_AGENT_DB and
  # WA_MESH=1, and rows that read the machine went red for it - landing-queue, landing-baseline and mission-verb
  # ("landing is the orchestrator's ... land from a worker is refused") were red in the prove and green in
  # main-health on the same commit. A row that tests one of these variables sets it itself.
  # NOT EXEC'ED THROUGH `env` (measured 02/12 by this change's own prove, and it is the lesson
  # scripts/lib/fast-row-exec.sh already carries for the Lua rows): `env` cannot run a shell FUNCTION. check_now is
  # driven directly by scripts/test-fast-failed-evidence.sh and scripts/test-fast-skip-count.sh, whose rows ARE
  # functions, so the wrapper turned them into `env failing_row` - exit 127, "No such file or directory", an empty
  # row log and a red "the row's log was not kept". So the runner takes the caller's variables away around the row
  # and puts them back: the row and every child it forks see none of them, a function is still a function, and the
  # rows after this one see exactly the environment the runner had (check_now also runs in the pool's subshell, but
  # WA_FAST_JOBS=1 runs it in fast.sh's own shell, so the restore is not decoration).
  local -a row_env_saved=()
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    row_env_saved+=("$v=${!v-}")
    unset "$v"
  done < <(wa_row_unset_flags)
  if [ -n "$row_why" ]; then
    printf 'the check was not run: %s, and a row is never given the root the whole run shares\n' "$row_why" \
      > "$work/check-$name.log" 2>/dev/null
    c=1; WA_FAST_RETRY=environment
  else
    if [ -n "$ledger_trace" ]; then
      WA_TRACE_FILE="$ledger_trace" LD_PRELOAD="$WA_LEDGER_TRACER" \
      WA_TEST_ROOT="$row_rows" WASM_AGENT_HOME="${WASM_AGENT_HOME:-$row_home}" WA_LOADED_SOURCES_OUT="$row_rows/loaded-sources.txt" \
        wa_environment_retry "$name" "$work/check-$name.log" "$@"; c=$?
    else
      WA_TEST_ROOT="$row_rows" WASM_AGENT_HOME="${WASM_AGENT_HOME:-$row_home}" WA_LOADED_SOURCES_OUT="$row_rows/loaded-sources.txt" \
        wa_environment_retry "$name" "$work/check-$name.log" "$@"; c=$?
    fi
  fi
  for v in ${row_env_saved[@]+"${row_env_saved[@]}"}; do export "${v?}"; done
  ran=$((ran + 1)); ms=$(( $(fast_now_ms) - s ))
  if [ "$c" = 0 ]; then
    # A STRAY LINE OF PROSE IS A RED ROW, NOT A WARNING (Fable 02/12 16:42Z). Two comment lines of scripts/ship-check.sh
    # lost their "# " and every proof printed "line 39: is: command not found"; the row exited 0, so nothing was red. A
    # script of ours that ran a command it does not have has a defect even when its exit code is 0, so this row is RED
    # and its first error names the file and the line (wa_fast_stray_command_line above, anchored, ours only).
    local stray
    stray="$(wa_fast_stray_command_line "$work/check-$name.log" "$ROOT")"
    if [ -n "$stray" ]; then
      fails=$((fails + 1)); failed_rows="$failed_rows $name"
      if [ -n "$flight_fd" ]; then wa_ledger_release; fi
      echo "FAIL $name (exit 0, a stray command): $stray: command not found"
      echo "fast:   $name ran a line it cannot execute, so it is red; its whole log: $work/check-$name.log"
      record_row fail checks "$name" 0 "$ms" 0 "$stray: command not found (exit 0: a line of this row's own script ran a command it does not have)" '' '' "${ledger_trace##*/}"
      return 0
    fi
    # THE CHECK'S OWN ROOT IS REMOVED WHEN THE ROW ENDS (planner amendment 2026-12-02T14:55:12Z): it was this row's
    # alone, and it has no reason to wait for the run's cleanup. A FAILING row's root is kept as evidence instead -
    # named in its log where the keeper below reads it, which is how this runner already keeps a row's
    # kept-for-diagnosis directory.
    # WHAT THE NODE REALLY LOADED (factory-steps-1-3 item C2, 09/12): a row that drives a node through tmux runs it
    # under the tmux server, out of the ledger tracer's reach, so its record named 0 lua/core files. The node itself
    # appends each Lua file it loads to WA_LOADED_SOURCES_OUT (the dofile bootstrap); a passing check keeps that list,
    # with the tree it was measured on, for scripts/records-from-ledger.mjs.
    if [ -s "$row_rows/loaded-sources.txt" ]; then
      local loaded_dir
      loaded_dir="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/wa-factory/loaded"
      mkdir -p "$loaded_dir" 2>/dev/null && { printf '# tree %s\n' "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)"; sort -u "$row_rows/loaded-sources.txt"; } > "$loaded_dir/$name.txt" 2>/dev/null || true
    fi
    rm -rf "$row_rows" 2>/dev/null || true
    # A GREEN ROW THAT PRINTED SKIP IS A SKIP, NOT A PASS (item 10 of the node-ops round). Measured 19/11:
    # 52 test files print "SKIP <test>: <reason>" and exit 0 - a component this machine cannot build, a
    # fixture that is not installed. This runner collected those lines into the skips table and then recorded
    # the row as "pass", so "fast path ok (N checks, 0 skipped)" was true of the count and false of the run:
    # a consumer reading the row status saw a proof where there was a named hole. The row is now recorded
    # "skip" with that reason and counted in $skipped, which is what its own line said.
    #
    # RE-MEASURED 22/11 on main a8cd5348: this branch was GONE - check() went straight from a zero exit to
    # record_row pass - so scripts/test-fast-skip-count.sh (wired at scripts/test.sh:1008) failed with "the
    # shipped check() does not look for a SKIP line". It was dropped by 2975b6c5 ("they come back with
    # their own test") and never came back.
    local skip_reason
    skip_reason="$(grep -h '^SKIP ' "$work/check-$name.log" 2>/dev/null | sed 's/^SKIP //' | head -1)"
    if [ -n "$skip_reason" ]; then
      skipped=$((skipped + 1))
      if [ -n "$flight_fd" ]; then wa_ledger_release; fi
      echo "fast: $name SKIPPED (${ms}ms): $skip_reason"
      record_row skip checks "$name" "$c" "$ms" 0 "$skip_reason"
      return 0
    fi
    wa_ledger_store "check:$name" "$ledger_trace" "$ms"
    if [ -n "$flight_fd" ]; then wa_ledger_release; fi
    echo "fast: $name ok (${ms}ms)"; record_row pass checks "$name" "$c" "$ms" 0 '' '' '' "${ledger_trace##*/}"; return 0
  fi
  if [ -n "$flight_fd" ]; then wa_ledger_release; fi
  fails=$((fails + 1))
  failed_rows="$failed_rows $name"
  # WHAT FAILED, IN THE ROW'S OWN WORDS (23/11). This reported `tail -3`, and a row whose failing
  # assertion is followed by two more lines reported only green ones: twice per fast.sh run the two /undo
  # pty rows read "ok - /help lists /undo ... 16 ok, 1 failed", with the failing check three lines up and
  # its scratch directory already deleted. The row's own failure line and the path of its whole log are
  # printed BEFORE the tail, so the next reader does not have to reproduce the run to learn what broke.
  local why log="$work/check-$name.log"
  why=$(wa_fast_row_failure_line "$log")
  case "$WA_FAST_RETRY" in environment) envfails=$((envfails + 1)); echo "FAIL $name (exit $c, environment): $(last_line_of "$log")"
      # Nothing is kept as evidence for a row the machine could not run, so its own root goes with it.
      rm -rf "$row_rows" 2>/dev/null || true
      record_row fail checks "$name" "$c" "$ms" 1 "$(first_error_of "$log")" ;;
    *) mkdir -p "$work/rerun" 2>/dev/null && { printf 'WA_BIN=%q WA_TEST_SCRATCH_HOME=%q ' "${WA_BIN:-}" "${WA_TEST_SCRATCH_HOME:-}"; printf '%q ' "$@"; } > "$work/rerun/$name" 2>/dev/null
      # A FAILED CHECK'S OWN ROOT IS EVIDENCE (planner amendment 2026-12-02T14:55:12Z): named here, read by
      # wa_fast_keep_row just below, and copied out of the run's scratch with the row's log.
      [ -d "$row_rows" ] && printf 'scratch kept for diagnosis: %s\n' "$row_rows" >> "$log" 2>/dev/null
      local evidence; evidence=$(wa_fast_keep_row "$name" "$log" "${WASM_AGENT_HOME:-$row_home}") || evidence=''
      echo "FAIL $name (exit $c): ${why:-$(tail -3 "$log" | tr '\n' ' ')}${evidence:+ (evidence: $evidence)}"
      echo "fast:   $name failed on that line; its whole log: $log"
      record_row fail checks "$name" "$c" "$ms" 0 "$(first_error_of "$log")" '' '' "${ledger_trace##*/}" ;; esac
}
WA_BIN="$bin" check prompt-docs bash scripts/sync-prompt-docs.sh --check
# THE ONE LIST OF USER-FACING FEATURES (config/features/features.json, docs/FEATURES-HEALTH.md): every row
# must exist with its canary and its last-success source. Seconds, no node - so a feature that ships
# without a line in the list, or a canary that is named but not written, fails HERE rather than at the
# release step that collects the canaries.
WA_BIN="$bin" check features-registry node scripts/check-features-registry.mjs
# THE CANARY VERB, FROM AN INSTALLED-STYLE BINARY (Fable 24/11, G): the release step asks every node
# `wa features canary json`, and on the installed build 53bb69b1 that command printed the feature
# table - no verdict - so the fleet's canary collect could never be answered. This row runs the
# verb with NO `--db` and NO lua root, from a directory that is not a checkout, against the same
# binary every other check row here uses.
WA_BIN="$bin" check features-canary-installed bash scripts/test-features-canary-installed.sh
# THE DATA FILES THE BINARY DOES NOT EMBED (mission paid-route-works-from-an-installed-binary): every one of
# them asked for by a node with no lua root and cwd=/, and then the paid route END TO END from the same binary.
# FOUND 02/12: lua/core/spend.lua read the prices from a path relative to the working directory, so the paid
# route refused every request before the model on every binary install - and no row noticed, because every row
# ran from a checkout.
WA_BIN="$bin" check binary-data-files bash scripts/test-binary-data-files.sh

# A LIVE RUN HOLDS ITS SCRATCH (mission a-live-run-holds-its-scratch): the one "is this scratch live"
# question, the sweeper asking it, and the record naming a binary that outlives the run.
check scratch-live bash scripts/test-fast-scratch-live.sh
check vault-scratch bash scripts/test-vault-scratch.sh
check vault-composer node scripts/test-vault-composer.cjs
check health-judges bash scripts/test-health-judges-a-finished-run.sh
# ONE KEY DECIDES COVER, SKIP AND INSTALL (mission embedded-key-is-one-set).
check embedded-key bash scripts/test-embedded-key-is-one-set.sh
WA_BIN="$bin" check tz-component bash scripts/test-tz-component.sh
WA_BIN="$bin" check outbox-component bash scripts/test-outbox-component.sh
# The console's hold on its session's wakes, through the selfloop COMPONENT too (console-stream, second reader 13/12):
# the Lua row alone SKIPs that half here, because no row sets WA_SELFLOOP_COMPONENT_WASM; its wrapper does.
WA_BIN="$bin" check wake-console-holds-component bash scripts/test-wake-console-holds-component.sh
if command -v node >/dev/null 2>&1; then
  # Which binary the rows run (11/11): the tree's own and named in the first line, or a named refusal.
  # A lane whose rows graded the canonical checkout's node instead of its own tree was green and wrong.
  check fast-binary node scripts/test-fast-binary.mjs
  # WHICH ENVIRONMENT THE ROWS RUN IN (mission prove-environment-sees-what-health-sees, 02/12): a prove's rows must
  # get the runner's environment, not the caller's, and a row health calls green on a commit is never filed as that
  # commit's red by a prove. Two runs of the same rows, same tree, same binary, differing only in the environment.
  check prove-environment bash scripts/test-prove-environment.sh
  # THE OWN-ROWS SPLIT (amendment 2026-12-02T11:22:19Z): a differing row the branch's diff reached is not judged
  # (exit 3); one to three that are not the branch's are recorded as environment and the prove goes on; more than
  # three is the environment itself. A row for each of the three.
  check prove-own-row bash scripts/test-prove-own-row.sh
  check prove-tolerates-others bash scripts/test-prove-tolerates-others.sh
  check prove-environment-broken bash scripts/test-prove-environment-broken.sh
  check instructions node scripts/check-instructions.mjs
  # Windows is a shipped platform (the paste-once guest installer): a change that stops main compiling for it is red
  # here, not at a customer's install (15/12: two such changes reached main unseen). SKIP where Docker is absent.
  check windows-compile bash scripts/test-windows-compile.sh
  check direct-workflow node scripts/test-direct-workflow-instructions.mjs
  # The mail wrapper's repairs of mail-mcp's API (cursor, account_id, limit range), through the real wrapper.
  check mcp-mail-repairs node scripts/test-mcp-mail-repairs.mjs
  # Does this branch's own test catch this branch's own change? A test that still passes with the
  # branch's non-test changes reverted would not have caught the bug it was written for, and it is
  # named here by its path (19-20/11: three of ten hidden tests did not discriminate, and every
  # review of that round carried a test MUST). Self-contained: a fixture repository, no binary.
  check discrimination node scripts/test-discriminates-test.mjs
  # The landing queue's own evidence: one lander at a time, FIFO, reclaim of a dead holder, the dirty-canonical
  # refusal, and the upstream-delta classification that decides what is retested.
  # THE LANDING QUEUE ITSELF (hunk 1, 27/11): its journal is append-only and its submit is idempotent, and
  # both facts are cheap shelf rows on a temp file - no node, no tree, no push. THE ROW `landing-queue` BELOW IS
  # NOT CHEAP: it drives a whole landing, and it was 530-657 s in 13 of the 15 door proofs of 01/12 - which is
  # why these eleven checks are ROWS with a path rule now (scripts/lib/fast-rows.sh, wa_fast_check_map) and a
  # narrowed run executes them only when the diff reaches the queue's own code.
  check queue-journal node scripts/test-queue-journal.mjs
  check queue-submit node scripts/test-queue-submit.mjs
  # THE QUEUE TWO DECISIONS ABOUT A PERSON (hunk 2): what the path policy stops, and that an approval is
  # for exactly (branch, sha, policy-hash) - a new sha voids it, and only the review lane may write one.
  check queue-policy node scripts/test-queue-policy.mjs
  check queue-approval node scripts/test-queue-approval.mjs
  # THE RUNNER STATE MACHINE (hunk 3): a crash mid-landing resumes from main, and the order is priority then
  # the id. Neither row pushes anything - the steps are injected - so both are shelf rows.
  check queue-resume node scripts/test-queue-resume.mjs
  check lane-verdict node scripts/test-lane-verdict.mjs
  check lane-owner node scripts/test-lane-owner.mjs
  # LAND-FREE (15/12): two top-level sessions land in parallel, no lease, no operator verb (a stub remote).
  check land-free-parallel node scripts/test-land-free-parallel.mjs
  # LAND-FREE (15/12): an admitted request is the lane's to the end - an ended owner still lands, and is told.
  check land-free-owner-ended node scripts/test-land-free-owner-ended.mjs
  # LAND-FREE (15/12): a rejection has a class; an environment one re-queues the same sha with backoff.
  check land-free-requeue node scripts/test-land-free-requeue.mjs
  # LAND-FREE-FLEET (15/12): ordinary branches ride one train (a check-selection change too); only the lane's runner, admission, deploy.sh and the sentinel ride alone.
  check land-free-fleet-train node scripts/test-land-free-fleet-train.mjs
  # LAND-FREE-FLEET (15/12): a peer proves the exact tip and signs it with its node key; the lane admits it only on the
  # signature against the SIGNED mesh roster (wa vault fleet verify-proof) and lands by compare-and-swap on main.
  WA_BIN="$bin" check land-free-fleet-remote node scripts/test-land-free-fleet-remote.mjs
  # LAND-FREE-FLEET (15/12): the land cap comes from the ledger (p90 of the plan x a margin), a fallback by name, never a repeated cap.
  check land-free-fleet-cap node scripts/test-land-free-fleet-cap.mjs
  # LAND-FREE (15/12): a size-gated diff lands on an independent machine APPROVE; the lane-policy guard needs the operator or a top-level self-review.
  check land-free-machine-review node scripts/test-land-free-machine-review.mjs
  # LAND-FREE (15/12): a flaky-listed row red in a proof is re-run alone and forgiven by name when the branch does not touch its module.
  check land-free-flaky node scripts/test-land-free-flaky.mjs
  check queue-order node scripts/test-queue-order.mjs
  check queue-status node scripts/test-queue-status-says-state.mjs
  # THE DOOR IN THE FILE EVERY CALLER ALREADY KNOWS (hunk 4): submit queues and lands nothing, the policy
  # applies at the door, and `land` is still there until hunk 5 retires it on purpose.
  check queue-door node scripts/test-queue-door.mjs
  # THE REJECTION REACHES ITS WORKER (hunk 5): the rework file, the wake through the carrier decision 4
  # keeps (injected here), and the third rejection for a mission escalating in one line.
  check queue-rework node scripts/test-queue-rework.mjs
  # THE SHA THAT WAS READ IS THE SHA THAT LANDS: the queue pins a ref at the request s sha and hands the
  # lander THAT, so a branch rewritten after submit is rejected stale_sha instead of landing a moved tip.
  check queue-pin node scripts/test-queue-pin.mjs
  # THE LANDING QUEUE IN EIGHT ROWS BY SUBJECT (mission landing-queue-test-under-a-minute, 01/12; the eighth carries the
  # worker-is-the-prover contract that landed on main while this split was in review). MEASURED 01/12: one
  # file of 202 checks took 535 s alone, and every landing-path ship pays it at the door and on the lease. No check was
  # dropped, weakened or merged away - 202 before, 202 after - and each row builds its OWN fixture repository and ledger
  # (scripts/lib/landing-queue-fixture.mjs), so the pool above runs them in parallel and they share nothing: the slowest
  # row is landing-queue-ship at 18 s and the eight together are ~25 s of wall clock at load < 8.
  # Start the long independent fixtures early so narrow four-worker plans can overlap
  # lane with recovery and ship. Preserve the same rows, isolation and final drain.
  check landing-queue-lane node scripts/test-landing-queue-lane.mjs
  check landing-queue-recovery node scripts/test-landing-queue-recovery.mjs
  check landing-queue-ship node scripts/test-landing-queue-ship.mjs
  check landing-queue node scripts/test-landing-queue.mjs
  check landing-queue-train node scripts/test-landing-queue-train.mjs
  check landing-queue-delta node scripts/test-landing-queue-delta.mjs
  check landing-queue-deploy node scripts/test-landing-queue-deploy.mjs
  # THE QUEUE'S RE-EXEC SNAPSHOT CAN START (15/12): every local import the queue reaches is in `landing-paths --code`.
  # Unwired until 15/12, so three missed imports (02/12, 11/12, 15/12) were each found by a 45-minute proof instead.
  check prove-budget node scripts/test-prove-budget.mjs
  # THE SNAPSHOT'S FILE SET IS DERIVED (law 22, 15/12): every file the queue imports or reads from its own location
  # is in the set its re-exec snapshot carries, and a new import joins it with no list edit. Ruled on the queue's own
  # paths (fast-rows.sh): a new import or read is a change to a file of that set, so the change that adds one runs it.
  check queue-code-closure node scripts/test-queue-code-closure.mjs
  # EVERY CHECK THE MODULE MAP NAMES IS ONE THIS FILE RUNS (15/12): a name with no line here is skipped in silence.
  check module-map-check-names node scripts/test-module-map-check-names.mjs
  # THE PARTITION HOLDS (15/12): every tracked path belongs to exactly one module. Only scripts/test.sh ran it, so 22
  # unmapped paths reached main and every later branch's narrowing missed them; it is a core check now (fast-rows.sh).
  # Law 13 (15/12 door-proof-6a9f389fb9d8): the proof charges a branch only for paths IT adds with no module; main's
  # own unmapped paths are reported (the check below). The whole partition runs in scripts/test.sh.
  # NO SCRIPT PATH IN A COMMENT HERE (health 15/12, revert of e22c1d764): required-rows reads a path this file names
  # as one the runner USES, and a helper reached that way demanded the whole suite.
  check module-map node scripts/test-module-map-own.mjs
  check module-map-own bash scripts/test-module-map-own-fixture.sh
  # NO LOCAL HIDES AN IMPORT (factory-root 15/12): `const held` over an imported held() crashed lane-owner status on
  # main with every row green; a lint over every scripts/ .mjs, in under a second, in every proof.
  check import-shadow node scripts/test-import-shadow.mjs
  check trap-guards node scripts/test-trap-guards.mjs
  check module-map-merge bash scripts/test-module-map-merge.sh
  # THE WORKER IS THE PROVER (Fable 01/12, moved out of the one file with the rest of the split when it landed):
  # prove merges the main a branch would land on into the branch, runs the ship check in the WORKER tree, records
  # the proof for that tree or hands a red back with its rounds; the landing then merges and pushes only.
  check landing-queue-prove node scripts/test-landing-queue-prove.mjs
  # A MODEL-FREE OWNER SEAT (mission model-free-seat, 03/12): `landing-queue.mjs seat --owner orchestrator:<uuid>` holds
  # the seat as a plain process; land and prove accept it while it lives, and refuse it by name once it is killed,
  # stale, or claimed twice.
  check landing-queue-seat node scripts/test-landing-queue-seat.mjs
  # EVERY PROOF LEAVES A RECORD (mission every-proof-leaves-a-record, 02/12): the one line a prove writes when it ends -
  # green, red, or died (written by the next reader that finds the started record with no end) - the unwritable record
  # path that changes no verdict, Fable's rule that a row this branch's own diff touches is never "already red on main",
  # and the status line's two windows. A real repository, real processes and a stub ship-check.
  check proof-records node scripts/test-proof-records.mjs
  # WHO ANSWERS "IS THIS ROW RED ON THE BASE" (mission every-proof-leaves-a-record, amendment 02/12 15:31Z): health
  # answers once when it has a verdict for the base sha and nothing is re-run (scripts/lib/base-verdict.sh); a row it
  # called green there and that is red here is the BRANCH's, never main's. The row that a probe of a RED branch was
  # PROVEN GREEN for. Real ship-check.sh, a fixture repo whose check trips over a file the branch adds.
  check base-verdict bash scripts/test-base-verdict.sh
  # The lease a lander takes waits out another process's probe (01/12: #237's lander died on "database is locked").
  check sqlite-lease node scripts/test-sqlite-lease.mjs
check ship-check node scripts/test-ship-check.mjs
# WHAT A DEPLOY SHIPS, against the installers (~1.2 s, no build): fails when deploy.sh or upgrade.sh copies something
# scripts/deploy-shipped.json does not declare, when a file they copy beside the binary is not a declared part, when
# a part loads a lib from beside itself (rollback-node.sh -> lib/rollback-verify.sh) that is not a part - the install
# that exited 4 on a rollback - or when Lua, Rust or an installed job names <install>/scripts/<x> that is not a part. Here, not in test.sh, so a branch adding a scripts/lib file meets it before a prove.
check deploy-shipped node scripts/check-deploy-shipped.mjs
check live-home-guard-test bash scripts/test-live-home-guard.sh
# factory/release-tree.sh arrived on main (4d6fc383f) after this branch was cut: a precondition of the cut, not
# a second release path, so its row stays. The release-lane row is gone with the lane itself.
check release-tree bash factory/test-release-tree.sh
check factory-health bash scripts/test-factory-health.sh
check factory-speed python3 -B scripts/test-factory-speed.py
check speed-journal python3 -B scripts/test-speed-journal.py
# The record equals the last logged verdict (factory-boring item 5): a flaky-only tip turns the record green in
# the step health.log says green; a broken tip stays red; a verdict about another commit is refused.
check health-record-final bash scripts/test-health-record-final.sh
check health-end-to-end bash scripts/test-health-end-to-end.sh
# ONE RECORD, ONE WRITER, AND A VERDICT THAT CANNOT BE SILENT (mission health-verdict-has-one-owner, 02/12):
# the run beside a landing writes the shared main-health.json; a confirmation whose alone run selected 0 rows is
# "not judged" and never flaky; more reds than a landing can make is "not judged: environment" with no per-row
# loop; a stopped run says so in the same record; and the status line says how old the last real verdict is.
check health-shares-its-record bash scripts/test-health-shares-its-record.sh
check health-alone-row bash scripts/test-health-alone-row.sh
check health-environment-broken bash scripts/test-health-environment-broken.sh
check health-mass-red bash scripts/test-health-mass-red.sh
check health-stopped-says-so bash scripts/test-health-stopped-says-so.sh
check health-line bash scripts/test-health-line.sh
# A CONFIRM RUNS THE ROW AND SAYS SO IN COUNTS (mission health-confirm-runs-rows, 14/12): green alone only when fast's
# own verdict is ok, "green alone g/r" in the log, a 0-row confirm blocks, and only main-health.sh turns the record green.
check health-confirm-runs-rows bash scripts/test-health-confirm-runs-rows.sh
check store-lock-watch bash scripts/test-store-lock-watch.sh
WA_BIN="$bin" check memory-setup-once bash scripts/test-memory-setup-once.sh
check factory-artifact bash scripts/test-factory-artifact.sh
check one-release-path bash scripts/test-one-release-path.sh
check no-progress-watchdog bash scripts/test-no-progress-watchdog.sh
  # The deploy's pin directory (22/11): a pinned worktree is a whole checkout (128 MB measured) and nothing
  # removed one, so 19 of them filled the 16 G /tmp and the next install refused with `deploy_pin_failed ...
  # No space left on device`. Four real deploys on a fixture repository must leave exactly the commit the
  # node runs and the one before it; a pin a live process is inside is never removed; a machine whose
  # /proc cannot be read removes nothing. Seconds, self-contained: a fixture repository and a fixture
  # install record, no binary.
  check deploy-pin-prune node scripts/test-deploy-pin-prune.mjs
  # The one build root (13/11: 73 build folders, ~196 GB, none ever deleted): one directory every build
  # kind resolves through, one child per tree inside it, a sweep that deletes what older layouts left,
  # the build cap that evicts the oldest, and the measurement that keeps the per-tree child honest.
  check onebuild node scripts/test-onebuild.mjs
  check build-store bash scripts/test-build-store.sh
  # ONE OWNER OF DELETION: the sweep, the cap and the hand`s --path all skip a dir a live process holds.
  check onebuild-hold bash scripts/test-onebuild-hold.sh
  # The cap and the sweep never evict a PROTECTED build dir (03/12: main's tree and a live worktree's tree, both
  # evicted as "the oldest"): held, health's tree, origin/main's build, a live worktree used recently.
  check build-cap-protects bash scripts/test-build-cap-protects.sh
  # Every queue/factory sqlite handle opens through one helper with a busy timeout (Fable 01/12, two lander deaths).
  check sqlite-open node scripts/test-sqlite-open.mjs
  # A build is not a stall: the build lock and the compile say so while they run (01/12, a door proof refused as stalled).
  check build-heartbeat bash scripts/test-build-heartbeat.sh
  # Everything beside the lease runs low: nice 19, idle IO, 4 jobs (Fable 01/12, load 28 on 16 cores).
  check low-priority bash scripts/test-low-priority.sh
  # Every lock the factory takes is in scripts/factory-locks.tsv, with its rule (Fable 01/12: find them by reading).
  check factory-locks node scripts/test-factory-locks.mjs
  check door-slots node scripts/test-door-slots.mjs
  # The gate's own cost, kept honest (change/gate-speed, 21/11): a NEW target dir is seeded from the
  # newest sibling for the same toolchain (a cold wa-host build measured 144 s, the same build seeded 61 s
  # / 64 s), and one heavy build runs at a time with a job cap. Both rows are seconds and self-contained:
  # they build two tiny two-member workspaces in their own scratch home.
  check build-heat node scripts/test-build-heat.mjs
  check build-seed node scripts/test-build-seed.mjs
  check build-seed-deps bash scripts/test-build-seed-deps.sh
  # Session liveness comes from the running process, never from a ledger row another process can
  # close: the 10/11 `owner_ended` refusal of a live session, pinned against a real ledger and a
  # real pid.
  check session-liveness node scripts/test-session-liveness.mjs
  # The automatic disk reclaim (weakness #81): each safe category's rule, the keep-newest counts, the
  # never-touch list (both as a predicate and as what survives a real run), the deploy guard, and that
  # the dry run removes nothing while the active run frees exactly the plan it printed.
  check reclaim-disk node scripts/test-reclaim-disk.mjs
  # The known-failures baseline the landing queue judges a candidate against: same failures pass, a new
  # failure refuses, a fixed failure is tolerated, an environment-only failure is a retry (not a
  # verdict), and a recorded baseline is reused instead of a pristine run when the tree's check inputs
  # are unchanged.
  check landing-baseline node scripts/test-landing-baseline.mjs
  # The machine-readable result a red run leaves behind (scripts/fast-result.mjs): every check by name,
  # its verdict, the FIRST error line it printed, and the environment (node/cargo/wasi-sdk/lua,
  # node:sqlite, the binary and its hash) the verdict belongs to. Measured 11/12: four sessions paid an
  # extra full run each to establish facts this file states.
  check fast-result node scripts/test-fast-result.mjs
  # The front door (scripts/install.sh): the platform matrix, which channel each OS gets, the exact
  # arguments the core is handed, the installer pin, and install -> re-run -> update -> rollback against
  # file: fixtures. No network, no systemd, no built binary - seconds.
  # Both halves of the tool-environment rule (session isolation, finding 5 round 2): a secret is withheld by
# shape, and the node policy hands a NAME over. One script, two invocations - which is why it is a .sh
# check here and its .lua half is declared not-a-row in scripts/fast-path.exclude.
# The session-isolation suite holds the canaries its own environment sections withhold
WA_BIN="$bin" check session-isolation bash scripts/test-session-isolation.sh
# A session's git never inherits another repository: two real nodes, each with its own home and
# database, started from a parent that carries GIT_DIR/GIT_INDEX_FILE/GIT_WORK_TREE the way a hook does,
# committing 50 times each into its own worktree of ONE repository at the same moment (24/11: a deploy
# worker's commit landed in another live session's worktree). Seconds to a minute, no ports, no provider.
WA_BIN="$bin" check git-env-isolation bash scripts/test-git-env-isolation.sh
WA_BIN="$bin" check tool-env-allow bash scripts/test-tool-env-allow.sh
# The node's local token (rust/wa-capabilities/src/local_token.rs), on a real scratch node: the file's mode, shape
# and rotation, the token resolving as the master and a wrong one not, /node/name refusing a guest and an invalid
# session, /sync/tick gone from HTTP, and the token absent from the node's and a tool child's environment.
check local-token node scripts/test-local-token.cjs "$bin"
# A session whose mission was stopped must STAY stopped (22/11): the verb a stop recipe runs parks it,
# its due wake is held rather than dropped or dispatched, `wa chat --resume`/`--continue` refuse it by name,
# and the release runs that same wake exactly once. Cross-process by construction - the park is written by
# one `wa`, read by a second, and performed by the tick in a third. Its Lua half
# (scripts/test-session-park.lua) is a fast-path row by name.
check session-park bash scripts/test-session-park.sh
# A DEPLOY THAT IS ONLY WAITING ALREADY STOPS THIS NODE FROM STARVING IT (22/11, mission deploy-never-starved).
# Measured twice: a deploy request held 34 and 30 minutes behind worker turns, and the pause signal that existed
# (the installer's marker) covers the swap, never the wait. Two cross-process rows, because the fix crosses
# processes: a real node and a real `wa chat --once` worker, and the real sentinel binary against a stub /health.
# Their Lua halves (scripts/test-deploy-wait.lua) are fast-path rows by name.
WA_BIN="$bin" check deploy-wait bash scripts/test-deploy-wait.sh
# WHAT A REQUEST RECORDS WHEN A NAMED MAIN IS BEHIND ORIGIN (24/11): the real sentinel writes the request in a
# fixture repository whose bundle main is behind origin/main, and the node's own Lua prints the pause,
# 'did not happen' and release lines - each must name the commit a deploy would install.
WA_BIN="$bin" check deploy-target bash scripts/test-deploy-target.sh
# One owner for how a release file is fetched (Fable 30/11, (c)): a tokenless home takes the public URL and never the API.
check release-fetch bash scripts/test-release-fetch.sh
# Deploy deploys a proven artifact (Fable 30/11): --commit, refusal naming the newest proven, forward only, ancestry
# before source_pin_stale.
check deploy-proven-target bash scripts/test-deploy-proven-target.sh
# A deploy installs main commits only - origin/main or a wa.deployRemote main - and a detached tree off every main is
# refused by name before anything is built (30/11: red since 62c3c064b/06499e5f6 moved what the control stops at).
check deploy-on-main bash scripts/test-deploy-on-main.sh
# A DEPLOY WITH NO CARGO DOWNLOADS ITS TIP'S COVERING RELEASE (avell rehearsal 03/12, regression from 868e698f5):
# the real deploy.sh, a local signed stub channel, no cargo on PATH; red when the release lookup cannot read the
# Lua-tree digest and falls back to a build. ~12 s.
check deploy-finds-release bash scripts/test-deploy-finds-release-without-cargo.sh
# THE UPGRADE FROM THE LAST RELEASE (Fable 24/11): a ledger created by v0.1.1's own setup, upgraded by THIS
# tree, must have a fresh ledger's columns and must dispatch a wake. RED on main: self_wakes missing run_id.
WA_BIN="$bin" check ledger-upgrade bash scripts/test-ledger-upgrade.sh
check mission-clean-ends-sessions bash scripts/test-mission-clean-ends-sessions.sh
# "DONE" MEANS ON MAIN (law 21b, factory-boring item 1): a queue row that reads done names commits on main.
check mission-queue-done bash scripts/test-mission-queue-done.sh
WA_BIN="$bin" check deploy-bound bash scripts/test-deploy-bound.sh
# A REAL SCRATCH NODE RELEASES A PAUSE THAT NEVER HAPPENED (r8c 1): its own HOME, port and ledger; a live
# marker mid-turn pauses the turn; the marker then goes with nothing installed and the node's own tick runs
# exactly ONE resume turn whose ledger row carries '[deploy] the update did not happen'.
WA_BIN="$bin" check deploy-release-node bash scripts/test-deploy-release-node.sh
# AN INSTALL HOLDS A SESSION ONCE, FROM ITS FIRST PAUSE UNTIL THE NODE IS BACK (r8c G blocker): a real scratch node
# where the deploy is CLAIMED and moved to done/ at once (the sentinel detaches it) and then compiles for 60 s with no
# request, no claimed request and no marker - the 21:15Z hole - with three sessions mid-turn, then a killed deploy, a
# scripts-only install and two requests back to back, every resume counted at the loopback model.
WA_BIN="$bin" check deploy-alive-hold bash scripts/test-deploy-alive-hold.sh
# ONE TURN, ONE PROVIDER REQUEST (r8a/4, 8ef62fea): the instrument every later paid-turn assertion needs - a
# turn against a stub provider this row owns, asserting exactly ONE request for one turn. It needs no live
# node and no real provider: its own `wa chat --once --offline` in a scratch home, a loopback stub on an
# ephemeral port, and the vault variables UNSET (the row's header says why: lua/core/vault.lua reads them from
# the environment, so a scratch home alone did not stop a paid turn). It was an orphan until main-health said so
# (one commit, change/one-turn-wired): a row that nothing runs is a proof nobody uses.
WA_BIN="$bin" check one-turn bash scripts/test-one-turn.sh
# A TURN WAITING ON ITS OWN OPERATION IS NOT A DEAD LANE (r8b item 5): a real node, a real turn that starts a
# backgrounded operation and polls it, and /health that must name the operation and never call the lane stalled
# while it runs. The stall bound is dropped to 2 s so the mechanism is measured in seconds.
WA_BIN="$bin" check health-waiting-on-op bash scripts/test-health-waiting-on-op.sh
# RECOVER A NODE THE OS OWNS (r8b (i)): a scratch USER unit runs this tree's node on its own port, HOME
# and ledger; it is wedged with SIGSTOP, and the watcher must bring it back through the unit with no human
# step and no pid proof. wa-serve.service and the real node are never named or touched. The row needs
# `wa-sentinel` beside the binary, and says so by name (a skip) when the gate did not build it.
WA_BIN="$bin" check sentinel-recover-unit bash scripts/test-sentinel-recover-unit.sh
# THE RUNNING SUBAGENT CHILD (24/11) - the bound's named limit: a child in flight used to hold the deploy until it
# ended, unnamed. A real node, a REAL child on the runtime's own thread, the real sentinel binary, and the node's
# own tick giving the paused run back. ~35 s, most of it the stub model's deliberate delay.
WA_BIN="$bin" check deploy-child bash scripts/test-deploy-child.sh
# fast.sh runs under set -u: every incremented counter is initialised (test-fast-counters.sh).
check fast-counters bash scripts/test-fast-counters.sh
# A RUN EXECUTES A PINNED COPY OF WHAT IT BUILT (mission three-flakies-at-the-source, second commit): after the
# build, scripts/fast.sh copies wa and its companions into the run's own scratch and every row's path points
# there; this row judges the shipping pin by deleting the build root and running the pinned copy.
check fast-pin bash scripts/test-fast-pin.sh
check install-front-door bash scripts/test-install.sh
# THE PUBLIC LINUX CHANNEL (Fable 22/11): `wa factory release` publishes `releases/index-linux.json` too, and the
# publisher, its refusals and the freshness verdict are judged here against a fake GitHub - no build, no
# upload, no vault. 2 s.
check linux-channel bash scripts/test-linux-channel.sh
# ONE `v` IN THE VERSION LINE (Fable, 24/11): `wa --version` on a node installed from the public channel printed
# `vv0.1.1` (the label IS the published release tag). Four install records through the real binary, no network.
check version-once bash scripts/test-version-prints-once.sh
# THE INSTALL PROOF (Fable 22/11): the prover every release now ends with, judged against a whole fixture channel
# built out of local files - the three proofs, the five lines, the signature path and every refusal by name.
# No network, no build, no gh; it installs this node's own binary into a scratch HOME (~15 s).
check fresh-install bash scripts/test-fresh-install.sh
# `wa <verb> --help` IS A QUESTION AND RUNS NOTHING (Fable 23/11): every acting verb the tree declares, held to a
# usage line, exit 0 and no other output - measured 09:30Z, `wa update --help` ran a local update. Hermetic, ~10 s.
check cli-help bash scripts/test-cli-help.sh
WA_BIN="$bin" check call-exit bash scripts/test-call-exit.sh
# THE CHANNEL STEP END TO END (Fable 23/11): the real `wa factory release` linux step over the real
# scripts/publish-linux-channel.sh AND the real scripts/release-linux.sh - the join no row had ever run, which is
# why release F published nothing on its first real cut ("no built binary at .../rust/target/...", while the
# build's receipt named the binary it had made). The build itself and gh stand in (scripts/test-release-channel-e2e.sh
# says where); the signature is a scratch vault and the commit is pushed onto a fixture main. Linux only.
check release-channel bash scripts/test-release-channel-e2e.sh
  # The canonical runtime binding is decided in PREFLIGHT, before anything is built, and a refusal names
  # every worktree that is on branch main (measured 18/11: a deploy refused after ~4 minutes of build with
  # "exactly one canonical main checkout is required" and named neither path the operator had to choose
  # between). The row arrived with that fix and no harness named it, so the preflight the deploy depends
  # on was itself unchecked by every gate: the orphan ledger said so and nothing else ran it.
  check runtime-binding-preflight node scripts/test-runtime-binding-preflight.mjs
  # A scripted `wa chat` (`wa chat "<prompt>"` from a script, `x | wa chat`, or `--once`) must run its
  # turn(s), release the session and EXIT with the run's status - and a session whose run is in flight
  # must be steerable with `wa steer` instead of killed (docs/SCRIPTED-RUNS.md). It drives the real
  # binary, because the failure it covers is a process that never exits: a Lua-only test cannot see it.
  WA_BIN="$bin" check cli-scripted node scripts/test-cli-scripted.mjs
  # A PIPED `wa chat` SPEAKS ITS FIRST LINE WITHOUT READING ITS OWN BINARY FIRST (change/piped-chat-starts-fast,
  # 23/11). On the base, `printf 'hi\n' | wa chat --once` answered `> hi` after 351 ms having read 74.4 MiB,
  # and that reading was ONE call: the run's presence row asked `host.runtime_info` for its pid and boot tag,
  # and that function fills its `binary_sha256` by reading and hashing the whole binary (66 ms of a release
  # start, 730 ms of a debug one). `host.process_identity` answers the pair alone - same start: 0.54 MiB, 274
  # ms. The row asserts both halves: the BYTES read before the first line (the discriminating one - 74 MiB on
  # the base against 0.5 MiB fixed) and the TIME to that line, a median of five runs under a load guard,
  # because a bound alone cannot see 66 ms inside a 250 ms start.
  WA_BIN="$bin" check piped-start node scripts/test-piped-start.mjs
  # A fenced code card keeps its border when the screen is narrower than the width it was rendered at
  # (a focused block is boxed two columns in; a resize redraws at the new width). It drives the REAL
  # binary in a private tmux pty and REFUSES to run unless its fixture served the request, so a run
  # that reached any other endpoint fails instead of passing.
  WA_BIN="$bin" check fence-card-pty node scripts/test-fence-card-pty.mjs
  # THE DIFF CARD READS LIKE CLAUDE CODE'S (Victor 23/11, two screenshots): open by default, ONE
  # blank row above and below it, a readable band, `● Create(path)` with the shortest name, one
  # number column, `… +N lines (ctrl+o to expand)` past 40 lines and Ctrl+O drawing the rest.
  # Same shape as the fence card above it: the REAL binary in a private tmux pty against a local
  # SSE fixture that plays the model, and a failure (never a pass) when the fixture served nothing.
  WA_BIN="$bin" check diff-card-pty node scripts/test-diff-card-pty.mjs
  # A CHANGED LINE IS READABLE ON ITS BAND (item 3 of the same brief): reads the escape sequences a real
  # terminal received and measures every glyph of a changed row against the band under it - 4.5:1 for
  # text, 3:1 for the frame glyph - including a comment, the darkest colour a body row can carry, and it
  # re-measures once the card is no longer the newest block.
  WA_BIN="$bin" check diff-card-contrast-pty node scripts/test-diff-card-contrast-pty.mjs
  # `/sessions` OPENS WHILE A TURN RUNS (Victor, 28/11): the list is published through host.local_view, so the
  # reader thread draws it mid-run; this row measures the open, the close, the reopen and that the held turn
  # keeps running across all of it.
  WA_BIN="$bin" check sessions-midrun-pty node scripts/test-sessions-midrun-pty.mjs
  # A COMMAND'S MENU OPENS AT ONCE, AND ONLY THE CHOICE THAT CHANGES THE RUNNING TURN WAITS (mission
  # menus-open-mid-run, Victor 30/11): `/reasoning` typed into a held turn puts its levels on screen
  # before the turn ends, Esc queues nothing, a different level picked there is recorded for the NEXT
  # request while the one in flight keeps the level it was pinned to, and a command whose effect must
  # wait (`/reload`) still runs after the turn. The fixture HOLDS the completion until the row releases
  # it, so "mid-run" is a fact and not a duration.
  WA_BIN="$bin" check reasoning-midrun-pty node scripts/test-reasoning-midrun-pty.mjs
  # THE COPY NOTICE IS A BALLOON (q99, Victor 23/11): the notice reserves rows at the top, pushes the
  # chat down and gives the space back. A mouse press on a fence icon opens it, which only a real pty
  # with SGR 1006 can exercise - wired here 27/11, it landed declared nowhere.
  WA_BIN="$bin" check copied-notice-pty node scripts/test-copied-notice-pty.mjs
  # The TWO BLOCKS OF change/tui-reflow-blocks FOLLOW THE WINDOW (Victor 22/11): a ```bash card and a
  # ```js run block, drawn at 120, 60, 120 and 60 columns in a real pty. Each is whole and unmarked where
  # it fits, cut with ONE mark in the left gutter of the row the line goes on where it does not (the run
  # box used to put it in the last cell of the cut row), and the second visit to a width draws the rows
  # the first one did. A view change cannot be judged by a Lua double alone, hence a real pty here too.
  WA_BIN="$bin" check reflow-blocks-pty node scripts/test-reflow-blocks-pty.mjs
  # EVERY BLOCK FOLLOWS THE WIDTH (mission every-block-follows-the-width, Victor 23/11: "the create
  # fence does not resize like all other components in the TUI once the TUI gets more width ... fix it
  # in such a way that the next added components naturally fit TUI resize"). The list of blocks is not
  # here: it is scripts/fixtures/block-kinds.json, which rust/wa-term/tests/block_registry.rs keeps
  # EQUAL to the registry in rust/wa-term/src/blocks.rs - so a kind added later is measured without
  # anyone remembering this row, and a kind missing from the registry fails that test by name. The real
  # binary in a private tmux pty, one of every kind on screen, resized 80 -> 140 -> 60 -> 80.
  WA_BIN="$bin" check block-resize-pty node scripts/test-block-resize-pty.mjs
  # THE TURN'S ROW IS ON SCREEN IN UNDER A SECOND OF THE ENTER (change/chat-start-guard, Victor 22/11):
  # wa chat, "hi", and the status row at once - with a roster holding a peer that never answers and a
  # provider-limits stub that takes 5 s, both of which used to be read on the path of the Enter. Measured
  # 20.6 s of silence after Enter on d7597689, and 4.8 s on a9d4617d, where the same two reads ran at the
  # idle prompt in THIS interpreter and an Enter pressed meanwhile waited for them. The prefetch's own
  # operation row is read back too, so a fast row drawn without the fresh views is not a pass. The real
  # binary in a private tmux pty, as the rows above.
  WA_BIN="$bin" check chat-start-pty node scripts/test-chat-start-pty.mjs
  # /mcp and `wa mcp list` in a real chat, against four peers that accept and never answer: the chat may not
  # pay a peer deadline before the list draws, and the pipe may not ask one at all (mission mcp-list-is-fast,
  # 25/11). Its own wrapper (scripts/test-mcp-list-pty.sh) is the same measurement for a row runner that takes
  # .sh rows; this line is where the fast path runs it.
  WA_BIN="$bin" check mcp-list-pty node scripts/test-mcp-list-pty.mjs
  # THE TERMINAL PROGRAM DRAWS THE SAME SCREEN (mission wa-term-own-program, slice 1): the same fixture
  # chat twice in a private tmux pty, once on the in-process path and once across `WA_TERM_REMOTE=1` to
  # `wa-term`, with the transcript rows compared byte for byte and the program's own spawn mark proving
  # which path ran - plus the two named refusals (`term_switch_invalid`, `term_program_missing`) on
  # screen instead of a silent fall back. It SKIPs by name when the program is not beside `$bin`.
  WA_BIN="$bin" check term-remote-pty node scripts/test-term-remote-pty.mjs
  # A NODE BESIDE A TERMINAL PROGRAM OF ANOTHER PROTOCOL (console-stream-2, phase A): the real binary in a pty,
  # beside a stand-in wa-term of protocol 999. The refusal is named exactly once with both numbers, one line says
  # what to do (install the pair from one build), the plain console still draws its prompt, and the binary's
  # `term_protocol=` (--build-info) equals what the real wa-term beside it answers. On the base: printed twice,
  # no advice, no term_protocol= (3 of 6 failed).
  WA_BIN="$bin" check term-pair-mismatch python3 scripts/test-term-pair-mismatch.py "$bin"
  # ONE TERMINAL PROGRAM PER CONSOLE (console-stream-2, phase B): `wa:terminal` started a second wa-term through its
  # own client (`screen::document`) and was removed. The row counts the wa-term processes under a real console
  # (1, before and after keys and a resize) and holds the tree to two builds of the wire client and no terminal
  # world. On the base the tree half fails (5 of 8).
  WA_BIN="$bin" check one-wa-term python3 scripts/test-one-wa-term.py "$bin"
  # ESC ENDS A RUN AT ONCE (change/esc-stops-now, items 1-4): the real binary in a private tmux pty against
  # a fixture that is both the rendezvous and the provider, pressing Esc in each of the five ways a run can
  # wait - before response headers (30 s hold), mid-stream after a 10 s silence, during a local shell, during
  # a tools.remote call to a peer that never answers, and during a supervised child - and measuring
  # Esc-to-prompt for each. Measured before the change: never (20 s give-up), 9775 ms, 326 ms, never,
  # 259 ms - and after it: 165, 164, 259, 187, 234 ms. The ledger is read back by a second process for the
  # interrupt row and for the absence of a provider_retry row.
  # /UNDO IN A CHAT PUTS THE FILE BACK (mission remote-undo-works, 23/11): the `remote` tool's own
  # description tells the model "the change is recorded here, so /undo restores that file there", and a
  # chat had no /undo at all - typing it answered "unknown or incomplete command". This drives the REAL
  # binary in a private tmux pty against a local SSE fixture: two turns write and then change a file,
  # /undo prints the file, the machine and the version it restored, the file on disk is byte-for-byte
  # what it was before the change with that version, the fixture's request count does NOT move (a slash
  # command is the reader's, never the model's), and a second /undo refuses by name. A Lua double cannot
  # see any of that: the door is in the REPL, so the row is a pty one.
  WA_BIN="$bin" check undo-pty node scripts/test-undo-pty.mjs
  # /UNDO RESTORES A PEER'S FILE, ON THE PEER (mission remote-undo-works): the `remote` description
  # promises "the change is recorded here, so /undo restores that file there", so the chat's /undo has
  # to reach the node the change was made on. This row starts a SECOND wasm-agent node on this machine
  # with its own HOME, a private rendezvous on loopback and both nodes registered there; the model reads
  # a page on it, edits a line there, and /undo puts it back - and the peer's own log names the call it
  # ran, because on one machine the bytes cannot tell a local write from a remote one. Nothing of the
  # operator's fleet is configured or reachable in it.
  WA_BIN="$bin" check undo-remote-pty node scripts/test-undo-remote-pty.mjs
  # THE RUN BLOCK, AS THE OPERATOR READS IT (Victor 21/11): a script the model writes inside run,
  # then only bash x2 and a four-kilobyte JSON blob where the two commands own output belonged. It
  # drives the REAL binary twice - wa chat --once and the interactive window in a private tmux pty -
  # against a local SSE fixture, and reads the rows back. A row of this run for the same reason
  # fence-card-pty is one: a view change cannot be judged by a Lua double alone.
  WA_BIN="$bin" check run-live-pty node scripts/test-run-live-pty.mjs
  # THE READER DOES NOT GET THE SAME ANSWER TWICE (mission body-timeout-never-ends-a-run, item 3a). The same
  # private-tmux shape: a local SSE fixture streams part of an answer and then goes quiet (the transport's idle
  # bound is set to 2 s for the child), the run re-asks the same question, and the pane must show the cut text
  # ONCE, one muted line saying it was cut off, the real answer after it - and the code block of the step that
  # already ran, untouched. A Lua double cannot read a wrapped mark off a screen; this row does.
  WA_BIN="$bin" check body-stall-replay-pty node scripts/test-body-stall-replay-pty.mjs
  # A FOLLOWED NODE RUN'S ANSWER IS ON THE CONSOLE, LIVE AND ONCE (mission console-follow-answer): `wa serve` and `wa chat`
  # on one scratch ledger, the console in a private tmux pty, a local SSE fixture, then `POST /chat` with the console's
  # session as thread. The answer's first line must be on the pane before the last delta, its last line (no newline)
  # exactly once after the run and after a later catch_up. On the base the last line is never drawn (4 of 10 failed).
  WA_BIN="$bin" check follow-answer-pty node scripts/test-follow-answer-pty.mjs
  if [[ $(uname -s) == Linux ]]; then
    WA_BIN="$bin" check journal-push-pty node scripts/test-follow-answer-pty.mjs --push
  fi
  WA_BIN="$bin" check table-submit-pty node scripts/test-table-submit-pty.mjs
  # A RUN BLOCK'S RESULT IS ONE ROW THE READER OPENS (chat-view-round-2, item 4, Victor 23/11: "script
  # output should show 'script output · <n> chars' so we can expand"): the real binary in a private tmux
  # pty against a local SSE fixture - one row with the count, Ctrl+O opens it in place and folds it back,
  # and a script that threw is drawn OPEN with its error first. On the base this row fails: the result
  # printed six preview rows and "the whole result is in /console".
  WA_BIN="$bin" check script-output-pty node scripts/test-script-output-pty.mjs
  # /STATUS DURING A RUN, WITH THE READING'S AGE AND THE PROVIDER'S OWN LIST COST (chat-view-round-2,
  # item 1): the same binary and shape - `/usage` answers 37 %, the second completion holds 9 s while
  # `/status` is typed into it, and the screen must show the bar with its age and never "limits
  # unavailable", while the mid-run snapshot asks the provider nothing. On the base the age row and the
  # cost row both fail.
  # THE LIMITS DOOR SECURITY (26/11): the wrapper owns two listeners (a provider and a redirect
  # origin), the scratch HOME and the key; its Lua half is excluded from the bare loop for that reason.
  WA_BIN="$bin" check status-limits-security node scripts/test-status-limits-security.mjs
# A row FLAKY in fast.sh (red in the pool, green alone) is not a failure the landing judge counts (29/11).
check landing-flaky node scripts/test-landing-flaky.mjs
  WA_BIN="$bin" check status-midrun-pty node scripts/test-status-midrun-pty.mjs
# A TIP THAT IS ONLY PUBLISHED MUST STILL BE GRADED (28/11): the health loop read "no release" because its digest
# scan ran at the 20 s default on a cold stage, and the bundle it would have used carries no wa-term and no
# wa-operations-supervisor. This row is the guard on the bound, the named step and the built sidecars.
check health-graded bash scripts/test-health-graded.sh
# A TIP YOUNGER THAN ITS OWN PUBLISH MUST BE GRADED (28/11): the loop waits for the publish and names the bundle.
check health-settles bash scripts/test-health-settles.sh
# EVERY TIP ENDS IN ONE LINE (28/11): green, red, or NO VERDICT with SIGTERM, budget or LOCK HOLDER named.
check health-verdict bash scripts/test-health-verdict.sh
# MAIN-HEALTH GRADES THE TIP IT IS TOLD (28/11): the loop said "grading 12379703" while the suite graded the
# checkout's stale local main (9eaa1dbc). Fixture repo with a stale main and a newer origin/main, fake fast path.
check main-health-grades-the-tip bash scripts/test-main-health-grades-the-tip.sh
# A FORGOTTEN SWAP IS A LINE, NOT AN AFTERNOON (28/11): the loop runs a copy under _orch that a human swaps, and a
# stale lib made every tip print NOT GRADED while the fix sat landed in main. This row exercises the self-check.
check health-swap-visible bash scripts/test-health-swap-visible.sh
# A STATUS OF A RUNNING OPERATION WAITS (28/11, waiting-costs-no-turns): measured 30 ms before, so a session spent a whole
# model turn per poll; the ledger says 131 of 35,172 rounds over 7 days were exactly that.
check operation-status-waits env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-operation-status-waits.lua" "$bin" --db "$work/operation-status-waits.db"
# A SENTINEL TOLD WHERE ITS HOME IS MUST NEVER OPEN THE OPERATOR ONE (28/11, P0): with WASM_AGENT_HOME set it
# reports that home, writes its tree there, and leaves HOME alone.
check sentinel-home bash scripts/test-sentinel-home.sh
check sentinel-foreign-home bash scripts/test-sentinel-foreign-home.sh
# TURNING THE INSTANCE ON MUST MAKE IT REACHABLE (29/11, Victor): on work a stale sentinel.pid said 16, pid 16 was
# alive again in the new container namespace, and the watcher refused to start until a person typed `wa`.
check sentinel-boot-reachable bash scripts/test-sentinel-boot-reachable.sh
check sentinel-install-proof bash scripts/test-sentinel-install-proof.sh
# EVERY INSTALL SHAPE STARTS THE NODE AT BOOT (29/11, Victor): the shapes are listed in docs/BOOT-REACHABLE.md and
# each one is either brought up here from a scratch home or named as the gap it is (--no-service, windows, macos).
check sentinel-boot-shapes bash scripts/test-sentinel-boot-shapes.sh
# THE WATCHER LINE ASKS THE SENTINEL (28/11): `wa status` said "not running" while `wa-sentinel status` said up
# with a pid - two answers to one question. This row needs no real sentinel: a fixture executable answers.
# ITS OWN HOME (29/11): the line asks the sentinel that owns the fact (28/11), and on a laptop whose real sentinel
# is up the row read "running (pid 1145)" - it graded the machine. A scratch home has no watcher, by construction.
mkdir -p "$work/status-watcher-home"
check status-watcher-line env HOME="$work/status-watcher-home" WASM_AGENT_HOME="$work/status-watcher-home" WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-status-watcher-line.lua" "$bin" --db "$work/status-watcher-line.db"
# THE REPORT CITED A QUERY THAT DID NOT EXIST (27/11): docs/missions/reports/waiting-costs-no-turns.md names
# wct-query.sql as its after-measurement, and the file was never in the tree. The row checks the query exists,
# parses, still counts the four numbers the before was taken with, and answers a real 1-day window.
check wct-query bash scripts/test-wct-query.sh
# THE WAITING QUERY ANSWERS A SHORT WINDOW TOO (28/11): the mission after is a question about hours, and two defects
# were found by asking it (a repeated cursor is the end of the ledger; a fractional day broke the header).
check wct-waiting bash scripts/test-wct-waiting.sh
# THE RESET TIME HAS TO SURVIVE THE PANEL (/status, Victor 27/11): a limits row is measured at the room a console
# panel really gives (PANEL_ROOM cells after the box chrome) and must still say when it resets - the text is the LAST
# field on the row, so it is the first thing a narrow panel cuts.
check status-resets env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-status-resets.lua" "$bin" --db "$work/status-resets.db"
  WA_BIN="$bin" check status-limits-pty node scripts/test-status-limits-pty.mjs
  # A COMMAND A RUN BLOCK RAN SAYS WHICH FILES IT CHANGED (chat-view-round-2, item 2): a scratch git
  # work tree, a run block whose `tools.bash` CREATES a file, and the card that names it - the base
  # emitted nothing for a script's command (the watcher sat after the managed-operation return) and
  # `git status -uno` hid every created file even on the direct path.
  WA_BIN="$bin" check bash-changes-pty node scripts/test-bash-changes-pty.mjs
  # `!` MODE HANDS THE TERMINAL OVER (14/12: `!sudo ...` froze the TUI): the real binary in a private tmux pty,
  # a `!` command that reads a password from /dev/tty the way sudo does, answered, and the chat usable after.
  # The base stopped the command (SIGTTIN, a background group of the same tty) and the chat with it.
  WA_BIN="$bin" check bang-terminal-pty node scripts/test-bang-terminal-pty.mjs
  # /sessions SWITCHES THREADS IN ONE PROCESS (sessions-is-a-balloon, Victor + Fable 26/11): the real
  # binary in a private tmux pty, two seeded sessions and a fixture provider, and the ledger read by a
  # SECOND process - the turn after the switch lands in the new session and not the old one, going back
  # reverses it, and the provider key is in no file.
  WA_BIN="$bin" check sessions-switch-pty node scripts/test-sessions-switch-pty.mjs
  # THE LINKS PLUGIN (Victor 29/11, /plugins): the real binary in a private tmux pty with the desktop opener
  # stubbed on PATH - turned on from its page, links and paths glow neon, a hover names the destination, a
  # click opens the URL or the file, and turned off a click copies as before.
  WA_BIN="$bin" check links-plugin-pty node scripts/test-links-plugin-pty.mjs
  # THE WINDOW'S CHROME (change/tui-chrome, Victor 21/11): the input box grows to max(3, 30% of the
  # window), scrolls with the transcript's scrollbar and takes the wheel when the pointer is over it.
  # And a fenced card's copy icon sits after its corner, where a click on it still copies the content.
  # The real binary in a private tmux pty, as the two rows above.
  WA_BIN="$bin" check tui-chrome-pty node scripts/test-tui-chrome-pty.mjs
  # THE WHEEL MOVES LINE BY LINE (change/wheel-scrolls-lines, Victor 22/11 20:30Z: "the mouse scroll on
  # TUI chat content is jumping way further than the pg up/down which ticks 1/3 of the content by each
  # tick" ... "scroll from mouse should scroll line by line"): one mouse report is one row, a foot notch
  # (multiplier=7.0, so seven reports) is seven rows, PageUp is still a third of the chat, and as many
  # reports down as up come home. It replaces the previous round's "one notch = one PageUp" row, which
  # is the behaviour the operator rejected. The real binary in a private tmux pty, as the rows above.
  WA_BIN="$bin" check wheel-lines-pty node scripts/test-wheel-lines-pty.mjs
  # CLICK-AND-DRAG SELECTS TEXT IN THE INPUT BOX (drag-selects-in-the-input, Victor 30/11: "we cannot
  # click and drag and select text inside the text-area. we can with shift and the keyboard but we
  # cannot with mouse"): real SGR press/motion/release reports over the draft box - one line, a
  # multi-line draft, wide characters, after a resize, mid-run - with the crossed cells highlighted and
  # Ctrl+C saying "Copied N characters", typing replacing the selection, a click clearing it, and a
  # drag that leaves the box keeping the selection the region the PRESS was in. On the base every one
  # of those failed: the box got no press at all. The real binary in a private tmux pty, as above.
  WA_BIN="$bin" check drag-selects-pty node scripts/test-drag-selects-pty.mjs
  # THE LAST REQUEST STAYS ON THE TOP ROW, AND A MESSAGE HAS ONE OF ITS OWN ABOVE IT (pinned-prompt-
  # and-notice-row, Victor 23/11 11:20Z): during a streaming run the request is the first row of the
  # window; a copy is announced on the notice row ABOVE it and never on the session status bar; the
  # message goes after about two seconds and an error waits for the next key. The real binary in a
  # private tmux pty against a slow local SSE fixture, as the rows above. On the base row 3 does not
  # exist at all (the message is drawn in the footer's place, over the status bar).
  WA_BIN="$bin" check pinned-request-pty node scripts/test-pinned-request-pty.mjs
  # JUMP TO BOTTOM (the same brief, item 7): scrolled away from the newest output, a pill sits on the
  # transcript's last row and names the key the KEYMAP binds to Bottom (read from the table); the key
  # and a click on the pill both go back and follow the output again. Same shape: a real pty.
  WA_BIN="$bin" check jump-to-bottom-pty node scripts/test-jump-to-bottom-pty.mjs
  # THE STATUS ROWS' ICONS, MEASURED IN THE FONT FILES (tui-chrome item 2, drawn by change/icons-box):
  # advance, bearings and centre of every glyph the two rows draw, against the box
  # scripts/build-wa-icons.py builds (right bearing 18% of the cell, left >= 6%, one centre on the
  # digits' line), plus the face that draws each of them. It ended with a named SKIP while the glyphs
  # were still A2's; they are redrawn (commit change/icons-box), so it is an ordinary check now and a
  # violation FAILS this row. python3 is required by the row itself: absent, the check fails with
  # "python3: command not found" instead of being counted as a skip nobody reads.
  check status-icon-metrics python3 scripts/test-status-icon-metrics.py
  # THE CLAUDE SUBSCRIPTION ROUTE (change/anthropic-subscription): the real vault/wa_vault.py in-process
  # against one local stub (OAuth token endpoint + Messages API + an OpenAI endpoint for comparison), the
  # pi OAuth flow, refresh, a refused refresh, two accounts and a switch, then /login + /model
  # (scripts/lib/anthropic-subscription-login.lua) and one turn whose request carries the Bearer, the
  # OAuth betas, wa's own prompt and the run tool alone - identical to the opencode-go turn's - and the
  # cache breakpoints moving forward with a byte-stable prefix. Scratch homes, nothing leaves the machine.
  WA_BIN="$bin" check anthropic-subscription python3 scripts/test-anthropic-subscription.py
  # THE ANTHROPIC API-KEY ROUTE (mission anthropic-api-is-a-provider): the real vault/wa_vault.py in-process with
  # its Anthropic base at one local stub, and the route the $100 balance is spent through. It pins the vault's
  # side (a pasted key stored trimmed and 0600, x-api-key and the version set by the vault, every inbound auth
  # header dropped, an anthropic-beta on this route refused by name, a route with no key answering 401 with
  # nothing sent), then a real turn (claude-haiku-5-5 streamed, wa's own system prompt with no Claude Code
  # prefix, one tool, the cache breakpoints, round 2 replaying the tool result) whose every request carries NOT
  # ONE subscription header, then the two named refusals answered in ONE request each, then the day book's
  # cache tokens and dollars and a daily ceiling that refuses the next turn while the running one finished.
  # Scratch homes and a local stub: nothing leaves the machine and no key is real.
  WA_BIN="$bin" check anthropic-api-key python3 scripts/test-anthropic-api-key.py
  # THE VAULT'S MCP ENTRIES (C2a, mission mcp-creation-is-boring): the real vault/wa_vault.py against stub
  # upstreams on 127.0.0.1, a random canary token never printed. The door refuses a browser's shape, the
  # route needs the generation, sets the header toward the bound upstream only, asks identity and redacts an
  # echo; a failed store write leaves the old token serving; the token is in no answer, log or vault.json.
  # No binary, no node; ~1.5 s.
  check vault-mcp-route python3 scripts/test-vault-mcp-route.py
  # THE VAULT ITSELF (15/12): scripts/test-vault.py ran only in the full gate, so a vault change was proven by
  # nothing a proof runs - the 8 MiB refusal that left session 3378fedb retrying 36 times shipped that way. ~5 s.
  check vault-proxy python3 scripts/test-vault.py
  # THE RUN BLOCK AS THE OPERATOR READS IT (change/tui-run-block): the script streams while the
  # fixture sends the code argument in paced deltas, the output is shown once (one compact result
  # row that a click opens and folds, one row per call), and the scrollbar is one bar while a call
  # waits. Its own row, its own fixture: about twenty seconds.
  WA_BIN="$bin" check run-block-pty node scripts/test-run-block-pty.mjs
  # The cutover exporter (docs/WHATSAPP-CUTOVER.md): a synthetic whatsmeow store in, the wacore
  # device record out, plus the guard rails around a live state directory. Seconds, no phone.
  check whatsapp-adopt node --test scripts/test-whatsapp-adopt.mjs
  # The JavaScript tests no harness named (measured 2026-11-11: 45 of 237) were audited: the ones that are
  # self-contained and test live code run here, and scripts/test-orphans.json carries the reason for every
  # one that cannot. The ledger check fails on a new orphan, a stale entry or a declared one gone wired.
  check_alone orphan-tests node scripts/test-orphan-tests.mjs
  # ALONE, NOT IN THE POOL (29/11): its verdict is a latency against the machine's load, which makes it a row that
  # measures the machine. In the pool it went red three runs of four on a full suite (stop 781/905 ms against a
  # 330 ms budget at load 2.8), while the same tree under six busy loops passed 32/32 twice, as did main's binary.
  # The loadavg its budget scales with does not see the disk the pool's neighbours are writing; running it alone does.
  # PLACED BESIDE orphan-tests, whose drain the suite already pays: at its old place (after the term rows) its own
  # drain waited out deploy-alive-hold (151 s) with three slots idle, and the full suite went 600 -> 646 s.
  WA_BIN="$bin" check_alone esc-stops-pty node scripts/test-esc-stops-pty.mjs
  # THE ANSWER CAME BACK BEFORE THE GROUP WAS CONFIRMED GONE (30/11: red under fast's load, 3 of 6 runs, "not confirmed
  # within 120 ms"): forced here with a confirm window of 0, so the owner's facts must complete the record.
  WA_BIN="$bin" ESC_ONLY=bash WASM_AGENT_STOP_CONFIRM_MS=0 check_alone esc-stop-confirmed-late node scripts/test-esc-stops-pty.mjs
# THE NODE-BINARIES LIB HANDS A CALLER ITS WHOLE API (21/11): a stray double quote turned six function definitions into
# plain words; `bash -n` still passed and sourcing was silent with rc=0, so it surfaced only at the first call site as
# "wa_node_binary_download: command not found". The row existed and nothing ran it (orphan ledger, 28/11).
  check node-binaries-lib-api bash scripts/test-node-binaries-lib-api.sh
# A SLOW ROW STATES WHY (gate-stays-fast item 2): a row over 20 s needs a one-line reason in its header; the first real
# table showed ten such rows, six silent about their cost. Reported, not failed, unless WA_SLOW_ROWS_STRICT=1. The row
# existed and nothing ran it (orphan ledger, 28/11).
  check slow-rows-state-a-reason bash scripts/test-slow-rows-state-a-reason.sh
  check run-key-ui node scripts/test-run-key-ui.mjs
  check wave-current-user-record node scripts/test-wave-current-user-record.mjs
  check whatsapp-lifecycle node scripts/test-whatsapp-lifecycle.mjs
  # The acceptance table's own contracts (scripts/whatsapp-acceptance.mjs): every verb of the one surface is
  # a row, a live run refuses a missing or malformed own-chat target, the own-chat guard is in the driver
  # BEFORE the dispatch, and the driver redacts before it prints. No node is started here - the table itself
  # is a G run (--mode live, the operator's own chat).
  check whatsapp-acceptance node scripts/test-whatsapp-acceptance.mjs
  check agent-benchmark-forced node scripts/test-agent-benchmark-forced.mjs
  check agent-benchmark-proxy node scripts/test-agent-benchmark-proxy.mjs
  check delivery-intent-race node scripts/test-delivery-intent-race.mjs
  check wave-no-third-party node scripts/test-wave-no-orca.mjs
  check wave-ship-mutation node scripts/test-wave-ship-mutation.mjs
else
  echo "fast: instructions, direct-workflow, landing-queue, session-liveness, landing-baseline, orphan-tests and the JS test rows SKIPPED (node not on PATH)"; skipped=$((skipped + 5))
  record_row skip checks 'node checks' 0 0 0 'node is not on PATH: instructions, direct-workflow, landing-queue, session-liveness, landing-baseline, orphan-tests and the JS rows could not run'
fi
# The deploy's retirement rule: a shipped script main deleted must not survive in the install (measured
# 2026-11-11: the removed Node WhatsApp bridge stayed installed beside the new set).
check deploy-prune bash scripts/test-deploy-prune.sh
# The update-is-as-plain-as-mise-upgrade rows (03/12): the label a local source is called, one owner of the Lua tree
# manifest, the installed rollback copy with no checkout, a tree deploy's rollback, and the header's claim.
WA_BIN="$bin" check deploy-label bash scripts/test-deploy-label.sh
check lua-tree-manifest bash scripts/test-lua-tree-manifest.sh
WA_BIN="$bin" check rollback-installed bash scripts/test-rollback-installed.sh
WA_BIN="$bin" check rollback-tree bash scripts/test-rollback-tree.sh
# The rollback reaches the install it kept (03/12, Fable 19:42Z): an old-format kept tree proven by the keeper's
# stamp, a stale pair replaced by the install, and every program of WA_SHIPPED_PROGRAMS in the pair. Stand-ins only.
check rollback-kept-tree bash scripts/test-rollback-kept-tree.sh
# The kept pair survives a redeploy of the running commit (R7 ruling 2, avell rehearsal 3 run C1), and a rollback puts
# back everything verify-install judges (R8). Stand-ins only.
check rollback-keeps-its-pair bash scripts/test-rollback-keeps-its-pair.sh
# The first update from an install older than these fixes: its pre-flight refuses a box the installed sentinel could
# turn into a redeploy, and catches a kept pair that is not the install the update replaced (R7, 03/12).
check first-update-preflight bash scripts/test-first-update-preflight.sh
check update-header-truth bash scripts/test-update-header-truth.sh
# C2 a/c (03/12): both drive the built wa itself (`wa update`, `wa update --check`) against a scratch node and a local bare
# origin; measured 2.1 s and 0.6 s alone, so they run here, not only in the full suite (Fable 17:20Z: no "exists, never run").
WA_BIN="$bin" check update-from-to bash scripts/test-update-from-to.sh
WA_BIN="$bin" check update-check-reaps bash scripts/test-update-check-reaps.sh
check prune-kept-binaries bash scripts/test-prune-kept-binaries.sh
# THE COVER: a docs-only tip past a published release is installed from that release, not built (03/12). The row
# was full-gate only, and it sat red on main from 868e698f5 to ff3251519 ("a docs-only commit with only an older
# commit's release published: expected status 0, got 8") with nobody's fast path seeing it - the avell case for
# its first update. Stub channel, fixture repository, no network, no cargo: 235 checks, ~10 s measured (03/12).
check deploy-node-binaries bash scripts/test-deploy-node-binaries.sh
# Local Git and file assets: release bookkeeping resolves without hiding drift, and clean installs verify component pins.
check linux-release-index-gate bash scripts/test-linux-release-index-gate.sh
# Stub Docker and transport; exercise the actual Windows publisher and its remote transaction offline.
check publish-windows bash scripts/test-publish-windows.sh
# The per-row watchdog (item 6 of the node-ops round): a hung row is NAMED and its whole process group
# dies with it. Measured 18/11 on avell: a row whose fixture forked a long sleep child outlived the row
# every time, because the bare timeout ends only the process it was given. Seconds, scratch home, no node.
check fast-watchdog bash scripts/test-fast-watchdog.sh
# The gate's cargo-codemode check builds into this tree's ONE named build dir, the one this run's own
# Rust rows just filled, and never a second cold copy under rust/target (138 s of every landing, measured
# 21/11). A stub cargo, a scratch build root: seconds, no compile.
check gate-cargo-codemode bash scripts/test-gate-cargo-codemode.sh
# A row that exits 0 still owns its process group: the children it forked are reclaimed and the sweep
# says how many, so the accumulation that reached 1,234 processes cannot build up (test-fast-watchdog-reap.sh).
check fast-watchdog-reap bash scripts/test-fast-watchdog-reap.sh
# The reclaim of an interrupted run never removes a live run's directory (test-fast-reclaim-race.sh).
check fast-reclaim-race bash scripts/test-fast-reclaim-race.sh
# The rule those guards rest on, judged: WASM_AGENT_HOME is the USER home, so the operator home, its
# store, anything inside it and anything above it are refused (item 4 of the node-ops round).
check scratch-home bash scripts/test-scratch-home.sh
# A ROW MUST NOT LEAVE ITS SCRATCH IN /tmp (tests-clean-their-tmp, 23/11). Measured on this node, one row at
# a time with /tmp diffed afterwards: scripts/test-changeset.lua left a directory there on EVERY run (70 on
# disk when the round started), scripts/test-agent-control-e2e.cjs one per run even when green, and the two
# mission-amend rows one per failing run. The check is a test: the static half fails a scripts/test-* file
# that roots a temp family at the literal /tmp, the dynamic half RUNS two of the fixed rows with a TMPDIR of
# their own and requires it empty afterwards, and the third half requires main-health, preflight and this
# runner to refuse a machine with no room by name (tmp_low). 0.6 s measured.
WA_BIN="$bin" check_alone tmp-cleanliness node scripts/test-tmp-cleanliness.mjs
# A probe child never probes again, across module instances and across a fresh Lua state: two real
# dofiles, the unmarked one fans out, the marked one starts nothing, and a joiner gets the ANSWER
# (test-nodes-probe-instances.lua; the 19/11 recursion and the 554-process crowd).
check nodes-probe-instances bash scripts/test-nodes-probe-instances.sh
# A REAL node probes a stub peer over HTTP and gets its capabilities back - asked, not
# probe_leaseholder_pending - which is the only row that can see an ownerless await
# (test-nodes-probe-real.sh).
check nodes-probe-real bash scripts/test-nodes-probe-real.sh
# The other half of that row: a peer the rendezvous says is NOT attached is answered by name, with the
# relay never asked - the 20 s hold a probe child used to die inside of (test-nodes-probe-not-attached.sh).
check nodes-probe-not-attached bash scripts/test-nodes-probe-not-attached.sh
# lua_run hands every row fast.sh's WA_FAST_CLEARED unchanged and clears the vault/node variables (test-fast-row-cleared.sh).
check fast-row-cleared bash scripts/test-fast-row-cleared.sh
# Only scripts/test.sh ran it, so it read the pool wrapper for a week after 4523d264b and nobody saw (30/11).
check fast-skip-count bash scripts/test-fast-skip-count.sh
# A STRAY LINE OF PROSE IS A RED ROW (Fable 02/12 16:42Z): two comment lines in scripts/ship-check.sh lost their "# "
# and every proof printed "line 39: is: command not found" while nothing went red. The guard is read out of fast.sh and
# run here, so a drift between the shipped runner and this row fails here.
check fast-stray-command bash scripts/test-fast-stray-command.sh
check fast-failed-evidence bash scripts/test-fast-failed-evidence.sh
# ROWS THIS BRANCH CANNOT RUN ARE NOT WIRED HERE (review r2, A1). Eleven `check` lines named scripts that
# only exist on change/node-ops (the probe rows, the build-record rows, the rollback row, the restore row,
# row-at-sha): on this branch each was an exit-127 FAIL, so the split reported eleven failures that were
# only files that were never here. A row is wired where its script lives.
check publish-artifacts bash scripts/test-publish-artifacts.sh
check manifest-header bash scripts/test-manifest-header.sh
# THE DEPLOY'S ANCESTRY AND ITS RECORD (round 4 of the deploy-ancestry review). Seven files were written with
# that fix and named by no harness, so every gate here was green without running one of them; the full gate now
# runs all seven (scripts/test.sh) and these are the ones measured at seconds - a landing round that touches the
# install path should not need the hour-long gate to learn whether the machine can still tell what is running.
# test-deploy-ancestry.sh is NOT here: it runs a real deploy.sh detached (setsid --fork) per case, 28 s measured,
# and the guard it proves is in the full gate. The measurement and the reason are in
# docs/missions/reports/deploy-ancestry.md.
WA_BIN="$bin" check install-record bash scripts/test-install-record.sh
check install-guards bash scripts/test-install-guards.sh
# AN UPDATE TELLS BOTH TRUTHS (GATE 1, Fable 03/12): a staged-tree install given a release binary of an earlier commit
# (same compiled inputs) is verify-install green - the parts list names the tree (commit) and the programs
# (programs_commit), the record names commit= and binary_commit=, and the sentinel deploy.sh swaps in after upgrade.sh is
# re-read into the parts list. A flipped program is red by name; a split the record does not name is red. ~5 s.
check update-two-truths bash scripts/test-update-two-truths.sh
WA_BIN="$bin" check node-pins bash scripts/test-node-pins.sh
# One composer for the build name (rust/wa-host/src/build_info.rs): a fleet-wide pin ledger marks
# the node a record NAMES, and a cleared record releases it in either line order. Driven through
# `wa --version`, because the composer runs before any Lua.
WA_BIN="$bin" check pin-label bash scripts/test-pin-label.sh
check publish-shared-commit bash scripts/test-publish-shared-commit.sh
check bootstrap-gate bash scripts/test-bootstrap-gate.sh
WA_BIN="$bin" check build-info bash scripts/test-build-info.sh
WA_BIN="$bin" WA_TEST_SCRATCH_HOME=1 check ancestry-window bash scripts/test-ancestry-window.sh
# The mission loop's mechanism (docs/MISSIONS.md): stage, start, status, verify and clean against a scratch
# repository and a stub wa. Seconds, and no node, no cargo, no model - it proves the runner's environment,
# the done marker with its rc and the failure count without launching a session.
check mission bash scripts/test-mission.sh
# The mission verb in the CLI: launch -> start -> status -> stop against a
# scratch root and a stub CLI, and the refusals that keep a second writer out of one worktree.
check mission-verb bash scripts/test-mission-verb.sh
# A CHANGE THAT REACHES A RUNNING WORKER (Victor 22/11, steer-running-worker): `mission.sh amend` appends the
# note to brief.md with its UTC stamp and delivers it through the product's own steering, so a real worker's
# NEXT model request sees it - once - and a finished worker is resumed with it. It drives the real scripts
# and a real `wa chat --once` against this file's own node store and a local SSE fixture (no model, no
# network), because a stub steer would accept notes the real door refuses.
WA_BIN="$bin" check mission-amend node scripts/test-mission-amend.mjs
# AMEND AND RESUME ON A MISSION STARTED THE FACTORY'S WAY (23/11, mission-resume-keeps-provider): serve.env only,
# no `env` file. Measured twice on 23/11: the resume runner died on `. "$M/env"` while amend.log already said
# "resumed", and `wa mission resume` answered "No provider is configured". So a note reaches a run in flight by
# steering, a settled worker is resumed and the resumed turn's model request really arrives, a resume that never
# runs a turn is resume_failed with a non-zero exit, and both the script and `wa mission amend` (the same code)
# do it. Same fixtures as the row above: a real `wa chat --once`, a real scripts/mission.sh, a local SSE provider.
WA_BIN="$bin" check mission-amend-resume node scripts/test-mission-amend-resume.mjs
# The preflight (item 2 of the factory round): the script that runs a mission's gate BEFORE anybody lands
# it, judged on a scratch missions root and a stub landing - exit 0 green, 1 red with the failed rows by
# name, 2 refused when it judged nothing, and the suite lock held while the landing ran.
check preflight bash scripts/test-preflight.sh
# THE CHANGES ROUND'S OWN ROWS (factory-3, 21/11): a derived file cannot go stale in a merge; "main is green"
# is a recorded fact; and a finished mission lands itself. Each is seconds and self-contained (a fixture
# repository, a stub landing, a stub fast path), so they belong on the fast path and not only in the nightly.
check regenerate bash scripts/test-regenerate.sh
# A FEDERATED CONNECTOR READ BETWEEN TWO REAL SCRATCH NODES (24/11, G blocker). The master runs a peer's
# connector as peer_<node>__<tool>; the call crosses the signed peer call, arrives in the peer's outbound relay
# lane, and there the node starts a persistent MCP read session as a supervised operation - three things that
# meet only between processes (the relay lane's runtime owner `relay:<rid>`, the owner Lua names, and the
# manager's comparison of the two). Measured before the fix: every pair (main->main, main->v0.1.1,
# v0.1.1->v0.1.1) answered mcp_session_startup_failed / operation_not_yours and left a 3600 s session parked on
# the peer, while the same read on the peer itself answered ok. It is here and not only in the full gate
# because "main is green" is a recorded fact about the fast path (scripts/main-health.sh runs this file), and
# a cross-node connector read is a row nobody had: the bug was green in every single-process test for six days.
# Three processes, its own homes and ports, no model, no vault, no live fleet; `WA_BIN="$bin"` is what it runs.
WA_BIN="$bin" check federated-connector-read node scripts/test-federated-connector-read.mjs
check main-health bash scripts/test-main-health.sh
check drive bash scripts/test-drive.sh
# The worker's own gate loop (item 3): a red preflight resumes the SAME session with the failed rows up to
# three rounds, and <mission>/done carries rc=<rc> preflight=<verdict> rounds=<n>. Judged on a scratch
# mission, a stub preflight and a stub CLI.
check worker-gate bash scripts/test-worker-gate.sh
# The fastlane's two halves, both seconds and self-contained. The row list a narrowed run executes: the core
# rows are never dropped, an unknown row is a refusal and an empty request runs nothing (scripts/lib/fast-rows.sh,
# the one place a plan could make a green run mean less). And the signing chain a round depends on: the
# manifest and SHA256SUMS are produced once, so a re-run of the publisher after the vault host signed them does
# not invalidate the signature - the 13/11 failure that needed a hand-frozen build (the lua-tree record is
# covered by the same row).
check fast-rows bash scripts/test-fast-rows.sh
# THE MODULE MAP STAYS A PARTITION (14/12): every tracked path in exactly one module, every kind one the check knows.
# It ran only in the nightly gate (scripts/test.sh), and main drifted to 19 unassigned paths and an unknown kind
# between 11/12 and 14/12 - each one a path that silently made every proof a whole-suite run. Seconds; a core check.
check module-map node scripts/test-module-map.mjs
# Run the browser adapter and the shipped reactor without Chromium, Rust or a live WA node.
check omni-terminal node scripts/test-omni-terminal.mjs
# THE STOP AT THE FIRST RED (plan step 5): the switch's three helpers, read out of this file, plus the wiring that puts
# them in run_lua's path and arms them only at the prove door. It does not run a batch - that needs a binary.
check fast-stop-first bash scripts/test-fast-stop-first.sh
# THE MAP FROM A CHANGED FILE TO THE ROWS THAT RENDER IT (scripts/lib/fast-rows.sh), the command a narrowed
# run is built from (scripts/required-rows.sh) and the stated default for a path nothing accounts for: the
# three landings of 23/11 (_orch/bisect-reds.out) were all a narrowed run that drew nothing of what it changed.
check required-rows bash scripts/test-required-rows.sh
# THE ROW RECORD STAYS FRESH AND A LISTING CHANGES ONLY BY NAME (fresh-records 15/12): a docs-only change selected
# 90 rows, 80 of them through a 6-day-old record or a directory listing an edit does not change; now 14.
check recorded-listing bash scripts/test-recorded-listing.sh
check whole-node-rows bash scripts/test-whole-node-rows.sh
# The runner own line about the suite-lock queue (scripts/lib/lock-wait.sh, item 1 of 23/11): a real flock(2)
# holder, a real file, no suite lock and no node.
check lock-wait bash scripts/test-lock-wait.sh
check land-signing bash scripts/test-land-signing.sh
# The Go WhatsApp connector was removed in Phase 4 (11/11) and must not come back: no Go source, no
# build/install entry point, no unit that starts it - while the Rust component, its MCP, the operator
# client and the STT/OCR workers stay. The scan is proved on fixtures, so it is a gate and not a grep
# nobody tests.
check whatsapp-go-retired bash scripts/test-whatsapp-go-retired.sh
# No chat hold exists any more (the owner's decision of 23/11): the component must have no hold writer, no
# hold refusal code and no write of the `holds` key, and must carry the per-message deletion path. The scan
# is proved on a fixture and it fails on the tree before the change (holds.rs, `posting_held_chat`,
# `Gate::Held`), so it is a gate and not a grep nobody tested.
check whatsapp-no-hold-writer bash scripts/test-whatsapp-no-hold-writer.sh
# The runner's half of "the machine, not the code": the classifier and the serial retry, against fixture
# commands that fail the way a starved machine fails (and a real failure that must NOT be excused).
check fast-environment bash scripts/test-fast-environment.sh
# A pinned component's bytes are the build of the source this tree ships (13/11: `change/waroute` added
# the `contacts` op to `rust/components/wa-whatsapp` and to the seam crate it shares with the node, and
# `components.lock` kept pinning the artifact built before it - every deploy installed those bytes and
# the tool answered `whatsapp_contacts_bad_op`; the component's tests were green because they ran
# against the source). Two halves, both for EVERY pinned component: the pin must move when anything under
# a pinned component's tree or a crate it path-depends on moves (git only - it never skips, no toolchain,
# no network), and every pinned `<name>.wasm` must be the bytes its line names (sha256 and size) - with
# `wa-whatsapp`'s own seam scan on top, because its op list is a crate of this tree. Half 2 says
# `SKIP <name>-pin: <why>` per component when no copy of the pinned bytes is reachable;
# `WA_PIN_CHECK_REQUIRE=1` (a release gate) makes every skip a failure instead.
check component-pins bash scripts/test-component-pins.sh
# The row above judges THIS tree; this one judges the CHECK, because a gate nobody proves is a gate that
# can quietly judge less. Its fixtures are the shapes that shipped: a component changed without a repin -
# including a non-whatsapp one, while another pinned component was repinned in the same commit - a copy
# that is not its pin failing by name, a per-component SKIP, and eight parallel rows fetching two pinned
# names from one cache at once (the 13/11 race). Seconds: no toolchain, no network, no build.
check component-pins-selftest bash scripts/test-component-pins.sh --self-test
# The WIT seam is two shapes and a check (ARCHITECTURE.md, "Seams are WIT, and async by default"):
# a string that carries JSON says so in its name, and nothing new exposes a status to poll. The
# baseline file is what lets the rule bind new code without breaking the tree - and its own stale
# lines fail, so a hole that is closed has to leave the file.
check wit-lint bash scripts/wit-lint.sh
# The check judged by fixtures: both rules fail where they must and NOT where they must not (a doc
# naming hooks.json, a doc describing a RETURN value), the baseline accepts the recorded holes, and
# the marker alone turns a polling func green. Seconds, no toolchain.
check wit-lint-selftest bash scripts/test-wit-lint.sh
# ASYNC-BORN INTERFACES (Victor 26/11): every NEW or MOVED wit interface is async - a future per result, a stream
# for progress, cancellation and backpressure declared - and a sync export passes only with a reason line in the
# file. Existing worlds are grandfathered by an explicit list (wit/async-grandfather.txt), never by a pattern.
# The land path needs no separate hook: scripts/landing-queue.mjs defaults to `bash scripts/fast.sh` (its line 227),
# so these two are what the landing gate runs. Proved by running them with the same argv fast.sh uses.
check wit-async node scripts/lint-wit-async.mjs
check wit-async-selftest bash scripts/test-wit-async-lint.sh
# ONE MODEL CALL IS ONE 'run' EVENT (27/11): the row counts the ledger for a single run call and refuses a second
# nested row. It caught a real duplicate (two starts, same arguments_hash) that the structural reading had argued away.
check run-logged-once env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-run-logged-once.lua" "$bin" --db "$work/run-logged-once.db"
# THE SUBSCRIPTION'S WINDOWS AND THE SIDE-BY-SIDE STATUS (29/11): the measured header / CLI shapes, and the layout.
check subscription-limits env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-subscription-limits.lua" "$bin" --db "$work/subscription-limits.db"
check status-side-by-side env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-status-side-by-side.lua" "$bin" --db "$work/status-side-by-side.db"
# ONE OWNER FOR HOW AN UPDATE IS SHOWN (law 17, 27/11): the four verdict sentences verbatim, both surfaces calling the
# owner, and NO second author anywhere in lua/core. It caught a real defect on the way in - `gsub("^node-", "")` in Lua
# strips only "nod" ( `-` is a lazy quantifier), so the last line said `updated to v0.1.2 (e-82f578)`.
check update-one-owner env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-update-one-owner.lua" "$bin" --db "$work/update-one-owner.db"
# THE TURN NOTE READS BOTH SHAPES (27/11, turn-note-is-lean): old notes (what hurt/what it buys/focus) and the lean ones
# (tool/cost/hurt), plus the silent case - no block, no note.
check turn-note-shapes env WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-turn-note-shapes.lua" "$bin" --db "$work/turn-note-shapes.db"
# SIGNED RELEASES ON THE FAST PATH (27/11): scripts/test-release-sign.lua shipped from 5185436b and was wired into no
# runner, so nothing judged it and it rotted - by the time this line existed the fixture signed a set the publisher
# then rewrote (release_signature_invalid ... signature_stale). It is wired here, and green, so the next drift is a
# red row instead of a surprise at a release.
check release-sign env WASM_AGENT_LUA_ROOT="$PWD" WA_FAST_BIN="$bin" WA_SCRIPT="$PWD/scripts/test-release-sign.lua" "$bin" --db "$work/release-sign.db"
# factory-boring 22: the cut warns when the installed wa is older than main's lua/core it would run.
mkdir -p "$work/release-runner-home"
check release-runner-stale env HOME="$work/release-runner-home" WASM_AGENT_HOME="$work/release-runner-home/node" WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-release-runner-stale.lua" "$bin" --db "$work/release-runner-stale.db"
# factory-boring 24: deploy never removes a tree another process holds.
check held-dir bash scripts/test-held-dir.sh
# factory-boring 23b: upgrade.sh refuses a release candidate whose manifest member is not beside it.
check upgrade-manifest-members bash scripts/test-upgrade-manifest-members.sh
# factory-boring 20: after a restart, a paused child nothing watches is resumed, or settled "resume lost" by name.
mkdir -p "$work/paused-child-home"
check paused-child-restart env -u WASM_AGENT_PROVENANCE HOME="$work/paused-child-home" WASM_AGENT_HOME="$work/paused-child-home/node" WASM_AGENT_LUA_ROOT="$PWD" WA_SCRIPT="$PWD/scripts/test-paused-child-restart.lua" "$bin" --db "$work/paused-child-restart.db"
# A SESSION OWNS ITS SELECTION (06/12): /provider or /model in one session moved every session on the node,
# because the selection was one row per node. This fixture ran only in the full gate (its Lua half is in
# fast-path.exclude: it needs real separate processes), so a landing could bring the shared row back unseen.
check selection-state node scripts/test-selection-state.cjs "$bin"
# The module map's own fixtures: the counts by kind (a component counted once, a modules/ dir without a
# manifest not at all), a win line and the flag for the modules without one, a ledger's seconds, a
# co-change pair over 70% and a decision inside the 30-day / 100-commit cooldown - plus the exit code
# that keeps a report a map and never a gate.
check module-report-selftest bash scripts/test-module-report.sh
# The pin above, proved on a fake shim: a row under a scratch HOME must reach the installed tool, not the shim.
check tool-pin bash scripts/test-tool-pin.sh
# A wa command leaves no process behind when it returns (scripts/test-cli-leaves-no-supervisor.sh): the supervisor
# it started is told and waited for on the way out, so an agent shell tool can run wa factory at all.
WA_BIN="$bin" check cli-leaves-no-supervisor bash scripts/test-cli-leaves-no-supervisor.sh "$bin"
# THE LEDGER'S OWN CONTRACT (scripts/ledger/test.sh): what is a HIT and what is a MISS, case by case - an input that
# moved, a file that appeared, a listing, a red row, git asked rather than read, the Lua inside the binary. It builds
# the two instruments from this tree and uses a scratch store, so it holds the ledger whether or not WA_LEDGER is on.
check ledger-contract bash scripts/ledger/test.sh
# The Rust build row's own shape: the number it records is the compile the test row below reuses (not a
# second release build), and every duration goes through a portable clock. Static by design, so it runs
# where the build rows themselves are skipped for want of a toolchain.
check fast-build-timing bash scripts/test-fast-build-timing.sh
# A short and a long spelling of one commit are one commit (deploy refused bcacbf38 vs bcacbf38eb3b, 21/11).
check commit-id bash scripts/test-commit-id.sh

# The measured build times of everything this run compiled, before the verdict, so the claim
# and the numbers are one screen apart (no gate: scripts/lib/build-times.sh says why).
# Every pooled row has ended and been counted before anything below reads the counts.
check_drain
wa_build_time_summary
# The module map, from the same ledger (ARCHITECTURE.md, "Modules over the monolith"): what the tree is
# made of, what each part cost to build, which parts state a measured win, which pairs moved together in
# >70% of the last 50 commits, and which split/merge is still inside the cooldown. FLAGS, NOT FAILURES:
# it prints and the verdict below never reads it (scripts/module-report.mjs says why), so a module with no
# win is a line to read, never a landing to block. WA_FAST_MODULE_ROWS keeps it to one screen; the whole
# map is `node scripts/module-report.mjs` (its default is every module).
if command -v node >/dev/null 2>&1; then
  node scripts/module-report.mjs --timings "$work/build-times.tsv" --rows "${WA_FAST_MODULE_ROWS:-8}" 2>&1 || echo "fast: module report SKIPPED (scripts/module-report.mjs exited $?)"
else
  echo "fast: module report SKIPPED (node is not on PATH, so scripts/module-report.mjs cannot run)"
fi

elapsed=$(( $(date +%s) - started ))
# The exit code is decided first so the JSON result and the printed verdict can never disagree.
# ---- the time budget (gate-stays-fast 2) --------------------------------------------------------------
# Victor's number: the full suite on a quiet machine finishes inside ten minutes. A budget nobody checks is
# a wish, so passing it FAILS the run - naming the rows that grew, measured against the archived runs this
# runner keeps (scripts/rows-cost.sh). WA_SUITE_BUDGET_S overrides the number; a quiet machine is the only
# place the verdict means anything, which is why the line says the seconds it measured.
BUDGET_S=${WA_SUITE_BUDGET_S:-600}
rows_total_ms=$(awk -F'\t' '$2 ~ /^[0-9]+$/ {s+=$2} END {print s+0}' "$work/lua.tsv" 2>/dev/null)
# A ROW RED IN THE POOL IS RUN ONCE MORE, ALONE (29/11, landing reliability step 3). MEASURED this week: esc-stops-pty
# refused landings #127 #131 #137 #138 #140 #142 - one of them a change with no Lua and no terminal code at all - and
# passed 32/32 alone on the same trees, as did chat-start-pty, run-logged-once and deploy-alive-hold. A timing row
# measures the machine as much as the tree when 4 rows and the landing's own builds share it. Each red row (at most
# three: a tree broken in many places is judged as it is) runs again by itself after the pool has drained. Green
# alone: the row counts as passed and is printed FLAKY with its first log kept, so the noise stays visible and
# attributable. Red again: it is red, once. The assertion itself is never relaxed. WA_FAST_RERUN=0 turns this off.
if [ "${WA_FAST_RERUN:-1}" = 1 ] && [ "$fails" -gt 0 ] && [ "$fails" -le 3 ] && [ "${envfails:-0}" = 0 ]; then
  check_drain
  still_failed=""
  for row in $failed_rows; do
    spec="$work/rerun/$row"
    if [ ! -f "$spec" ]; then still_failed="$still_failed $row"; continue; fi
    cp -f "$work/check-$row.log" "$work/check-$row.first.log" 2>/dev/null || :
    fails_before=$fails
    eval "$(cat "$spec" | sed -E 's/^(WA_BIN=[^ ]* WA_TEST_SCRATCH_HOME=[^ ]* )/\1check_now '"$(printf %q "$row")"' /')"
    if [ "$fails" = "$fails_before" ]; then
      fails=$((fails - 1))
      echo "FLAKY $row: red in the pool, green run alone - counted as passed; the red log: $work/check-$row.first.log"
    else
      fails=$((fails - 1))
      still_failed="$still_failed $row"
      echo "fast: $row is red again alone - it stays red"
    fi
  done
  failed_rows="$still_failed"
fi

# THE NUMBER IS THE SUITE'S WALL CLOCK (29/11), which is what "the full suite finishes inside ten minutes" says. The
# first version (23466f099) compared the Lua rows' SUMMED seconds - rows that run 8 at a time - so a suite that
# finished in 3 minutes of Lua rows read as 1406 s, and no run could pass however fast it was. The summed seconds
# stay on the line, because a row that grows is still the thing to read.
# COMPILING IS NOT THE SUITE (29/11, the first landing of this rule): a tree with a cold build dir - the canonical
# checkout has its own - compiled 305 s of crates and components inside the run (wa-capabilities' test build alone
# 132 s) and read 766 s against 498 s for the same tree warm. The compiles are measured by name above
# (wa_build_time_summary), so the budget is the wall clock less those recorded builds, and the line says both.
build_ms=$(awk -F'\t' '$3 ~ /^[0-9]+$/ {s+=$3} END {print s+0}' "${wa_build_times_file:-/nonexistent}" 2>/dev/null)
suite_s=$(( ${elapsed:-0} - ${build_ms:-0} / 1000 ))
[ "$suite_s" -ge 0 ] || suite_s=0
if [ "$suite_s" -gt "$BUDGET_S" ]; then
  # A REPORT, NOT A REFUSAL (five-lanes, Victor/Fable 30/11): the budget is the suite's health and it is read by
  # `wa factory status`, never a verdict on the branch that happened to run on a busy machine. Measured 30/11:
  # three landings of batch-d refused on this line alone (645-1537 s), with every check green.
  echo "REPORT suite-budget (${suite_s}s of checks = ${elapsed}s wall clock less ${build_ms}ms of recorded compiles; ${rows_total_ms}ms of Lua rows summed): past the ${BUDGET_S}s budget for the full suite (a report, not a failure)"
  factory_items="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/wa-factory"
  mkdir -p "$factory_items" 2>/dev/null && printf '%s\tsuite-budget\t%ss of checks (budget %ss)\t%s\n' "$(date -u +%s)" "$suite_s" "$BUDGET_S" "$(git rev-parse --short HEAD 2>/dev/null)" >> "$factory_items/items.tsv"
  : "FAIL suite-budget (${suite_s}s of checks = ${elapsed}s wall clock less ${build_ms}ms of recorded compiles; ${rows_total_ms}ms of Lua rows summed): past the ${BUDGET_S}s budget for the full suite"
  bash "$ROOT/scripts/rows-cost.sh" --rows 10 2>/dev/null | sed -n '/slowest rows/,/^$/p' | sed 's/^/fast: /'
  bash "$ROOT/scripts/rows-cost.sh" --rows 10 2>/dev/null | sed -n '/got slower/,/^$/p' | sed 's/^/fast: /'
fi

if [ "${WA_LIVE_GUARD:-1}" != 0 ] && [ -f "$ROOT/scripts/live-home-guard.sh" ]; then
  guard_out=$(bash "$ROOT/scripts/live-home-guard.sh" report "$work" "$work/live-guard"); guard_rc=$?
  [ -n "$guard_out" ] && printf '%s\n' "$guard_out"
  if [ -s "$work/live-guard/leaks.tsv" ]; then
    factory_items="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/wa-factory"
    mkdir -p "$factory_items" 2>/dev/null && cat "$work/live-guard/leaks.tsv" >> "$factory_items/items.tsv"
  fi
  if [ "$guard_rc" != 0 ]; then
    fails=$((fails + 1)); failed_rows="$failed_rows live-home-guard"
    record_row fail checks live-home-guard 1 0 0 "$(printf '%s' "$guard_out" | grep -m1 '^FAIL live-home-guard')"
  else ran=$((ran + 1)); record_row pass checks live-home-guard 0 0 0 ''; fi
fi

if [ "$fails" = 0 ] && [ "$lua_notrun" -gt 0 ]; then
  # A stopped batch normally has a recorded red. Without one it still cannot certify the selected rows.
  exit_code=1
  verdict_line="fast path FAILED (Lua rows not run, but no failure recorded, ${elapsed}s)"
elif [ "$fails" = 0 ]; then
  exit_code=0
  verdict_line="fast path ok ($ran checks, $skipped skipped, ${elapsed}s)"
elif [ "${envfails:-0}" -gt 0 ] && [ "${envfails:-0}" = "$fails" ]; then
  # Every failure was the machine refusing to start a process. That is not a verdict on the tree, and
  # the landing queue reads exit 3 as "retry", never as "this branch is worse than main".
  exit_code=3
  verdict_line="fast path could not run: $fails check(s) were the machine (fork/spawn, retried serially once), ${skipped} skipped, ${elapsed}s"
else
  exit_code=1
  verdict_line="fast path FAILED ($fails of $ran checks, $skipped skipped, ${elapsed}s)"
fi

# ---- the machine-readable result ---------------------------------------------------------------------
# The JSON is written even when the run failed: that is the whole point of it (a red run is the one a
# reader has to attribute). It goes into the worktree's own git dir, never into the tree under test.
cat "$result_rows"/*.row > "$work/results.tsv" 2>/dev/null || : > "$work/results.tsv"
printf 'ok\t%s\nexit_code\t%s\nelapsed_seconds\t%s\nverdict\t%s\n' \
  "$([ "$exit_code" = 0 ] && echo 1 || echo 0)" "$exit_code" "$elapsed" "$verdict_line" > "$work/summary.tsv"
result_file="${WA_FAST_RESULT:-$(git rev-parse --git-path wa-fast-result.json 2>/dev/null || printf '%s' "$ROOT/wa-fast-result.json")}"
if command -v node >/dev/null 2>&1; then
  node scripts/fast-result.mjs --results "$work/results.tsv" --env "$work/env.tsv" \
    --skips "$NAMED_SKIPS" --summary "$work/summary.tsv" --out "$result_file" --ledger-lookups "${WA_LEDGER_TRACES:-}" --ledger-shadow "${WA_LEDGER_SHADOW_DIR:-}" \
    || echo "fast: result NOT written (scripts/fast-result.mjs exited $?); the verdict below still stands"
else
  echo "fast: result SKIPPED (node is not on PATH, so scripts/fast-result.mjs cannot write the JSON)"
  skipped=$((skipped + 1))
fi
# Only this run's final row records count. A lookup and its store are one execution.
awk -F'\t' '$2=="lua" || $2=="checks" {
  if ($9=="hit") hits++; else if ($1=="skip") skips++; else fresh++
} END {printf "fast: ledger: %d reused, %d fresh verdicts, %d skipped (Lua and checks)\n",hits,fresh,skips}' "$work/results.tsv"
echo "$verdict_line"
exit "$exit_code"

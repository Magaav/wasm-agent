#!/usr/bin/env bash
# THE LEDGER'S CONTRACT: what is a HIT and what is a MISS, case by case.
#
# Builds the two instruments from this tree (trace/watrace.c, src/main.rs) into a scratch directory, uses a scratch
# store, and holds each rule the ledger's soundness rests on. A case prints `ok` or `FAIL`; the last line is the
# count, and the exit code is the number of failed cases (capped at 1).
#
#   bash scripts/ledger/test.sh
#
# SKIP (exit 0, said by name) where gcc or rustc is not on this machine: the ledger is then OFF there too
# (scripts/lib/fast-ledger.sh says so), so there is nothing to hold.
set -uo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
command -v gcc >/dev/null 2>&1 && command -v rustc >/dev/null 2>&1 || { echo "SKIP ledger-contract: gcc or rustc is not on this machine, so the ledger's instruments cannot be built here"; exit 0; }
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-ledger-test.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
gcc -O2 -fPIC -shared -o "$work/watrace.so" "$here/trace/watrace.c" -ldl 2>"$work/build.log" \
  && rustc -O --edition 2021 -o "$work/wa-ledger" "$here/src/main.rs" 2>>"$work/build.log" \
  || { echo "FAIL ledger-contract: the instruments do not build"; tail -5 "$work/build.log"; exit 1; }
L="$work/wa-ledger"
export WA_LEDGER_STORE="$work/store" WA_LEDGER_TRACER="$work/watrace.so"
# The scratch is under /tmp, which the ledger never records: the trees under test live beside the home instead.
base=$(mktemp -d "$HOME/.wa-ledger-test.XXXXXX") || exit 1
trap 'rm -rf "$work" "$base"' EXIT

checks=0; failed=0
# The fast path's ledger seam, by absolute path: this file changes into scratch trees below.
ledger_lib="$(cd "$(dirname "$0")/../lib" && pwd)/fast-ledger.sh"
# expect <HIT|MISS> <label> <tree> <row name> [ledger flags...] -- <command...>
expect() {
  local want=$1 label=$2 tree=$3 name=$4; shift 4
  local out; out=$("$L" run --tree "$tree" --name "$name" "$@" 2>&1)
  checks=$((checks + 1))
  if printf '%s\n' "$out" | grep -q "^ledger: $want "; then echo "ok   $label"
  else failed=$((failed + 1)); echo "FAIL $label: wanted $want, got: $(printf '%s\n' "$out" | grep '^ledger:' | head -1)"; fi
}

# ---- files, absences, listings --------------------------------------------------------------------------------
T="$base/tree"; mkdir -p "$T/sub"; cd "$T" || exit 1
echo one > a.txt; echo two > sub/b.txt; echo unused > c.txt
row='cat a.txt >/dev/null; ls sub >/dev/null; test -f maybe.txt && cat maybe.txt >/dev/null; exit 0'
expect MISS "a row with no record runs"                         "$T" demo -- bash -c "$row"
expect HIT  "the same inputs: it is not run again"              "$T" demo -- bash -c "$row"
echo x >> c.txt
expect HIT  "a file the row never read changed: still a hit"    "$T" demo -- bash -c "$row"
echo x >> a.txt
expect MISS "a file the row read changed"                       "$T" demo -- bash -c "$row"
echo hi > maybe.txt
expect MISS "a file the row looked for and did not find appears" "$T" demo -- bash -c "$row"
touch sub/new
expect MISS "a directory the row listed gains a file"           "$T" demo -- bash -c "$row"
rm sub/new
expect HIT  "the tree goes back to a state already proven"      "$T" demo -- bash -c "$row"
mkdir -p sub/target sub/node_modules; touch sub/x.tmp
expect HIT  "build output and a temp file in a listed directory are not the tree" "$T" demo -- bash -c "$row"
expect MISS "a red row runs"                                    "$T" red -- bash -c 'cat a.txt >/dev/null; exit 3'
expect MISS "and is never stored: it runs again"                "$T" red -- bash -c 'cat a.txt >/dev/null; exit 3'
cp -r "$T" "$base/tree2"
expect HIT  "the same content in another worktree is a hit"     "$base/tree2" demo -- bash -c "$row"
expect MISS "a named input is part of the record"               "$base/tree2" demo --input bin=aaa -- bash -c "$row"
expect HIT  "and unchanged it is a hit"                         "$base/tree2" demo --input bin=aaa -- bash -c "$row"
expect MISS "and changed it is a miss"                          "$base/tree2" demo --input bin=bbb -- bash -c "$row"

# ---- git is asked, not read ------------------------------------------------------------------------------------
G="$base/gt"; mkdir -p "$G/scripts" "$G/docs"; cd "$G" || exit 1
git init -q . && git config user.email t@t && git config user.name t
echo a > scripts/one.sh; echo d > docs/d.md; git add -A && git commit -q -m first
grow='git ls-files scripts/ | wc -l >/dev/null; git status --porcelain scripts/ >/dev/null; exit 0'
expect MISS "a row that asks git a question"                    "$G" gitrow -- bash -c "$grow"
echo more >> docs/d.md; git commit -q -am "docs only"
expect HIT  "a commit that does not change git's answer: a hit" "$G" gitrow -- bash -c "$grow"
echo b > scripts/two.sh; git add -A && git commit -q -m "a new script"
expect MISS "a commit that changes the answer"                  "$G" gitrow -- bash -c "$grow"
expect MISS "a row that asks for HEAD"                          "$G" headrow -- bash -c 'git rev-parse HEAD >/dev/null'
echo x >> docs/d.md; git commit -q -am "docs again"
expect MISS "runs after every commit: it depends on the commit" "$G" headrow -- bash -c 'git rev-parse HEAD >/dev/null'
wrow='git ls-files >/dev/null; git update-index --refresh >/dev/null'
expect MISS "a row whose git writes"                            "$G" writerow -- bash -c "$wrow"
echo y >> docs/d.md; git commit -q -am "docs third"
expect MISS "falls back to the files git read: any commit is a miss" "$G" writerow -- bash -c "$wrow"
rrow='cat .git/HEAD >/dev/null; git ls-files >/dev/null'
expect MISS "a row that reads .git/HEAD itself"                 "$G" rawrow -- bash -c "$rrow"
git checkout -q -b other
expect MISS "depends on that file, not on git's answer"         "$G" rawrow -- bash -c "$rrow"

# ---- the Lua inside the binary ---------------------------------------------------------------------------------
E="$base/et"; mkdir -p "$E/lua/core" "$E/bin"; cd "$E" || exit 1
echo m > lua/core/m.lua; cp "$(command -v cat)" bin/wa    # a real program that is named wa
expect MISS "a wa that reads the tree's Lua"                    "$E" tree-lua --embedded embedded=B1 -- bin/wa lua/core/m.lua
expect HIT  "is not keyed on the binary's bytes"                "$E" tree-lua --embedded embedded=B2 -- bin/wa lua/core/m.lua
expect MISS "a wa that reads none of the tree's Lua"            "$E" embedded-lua --embedded embedded=B1 -- bin/wa /dev/null
expect HIT  "is a hit while the binary is the same"             "$E" embedded-lua --embedded embedded=B1 -- bin/wa /dev/null
expect MISS "and a miss when the binary changed"                "$E" embedded-lua --embedded embedded=B2 -- bin/wa /dev/null

# ---- the runner key is the runner's code ----------------------------------------------------------------------
# A comment or a new check in fast.sh is not a change to how the other rows run; a line of code is. Each check is
# keyed on its own line, so editing one check reruns that check only.
R="$base/runner"; mkdir -p "$R"
printf '%s\n' '#!/usr/bin/env bash' '# what this runner is' 'go() { echo run; }' \
  'WA_BIN="$bin" check alpha bash a.sh' 'check beta node b.mjs \' '  --flag' "cat <<'X'" '# kept: heredoc text' 'X' > "$R/a.sh"
key_of() { ( . "$ledger_lib" >/dev/null 2>&1; wa_ledger_runner_code "$1" | sha256sum | cut -d' ' -f1 ); }
rows_of() { ( . "$ledger_lib" >/dev/null 2>&1; wa_ledger_row_keys "$1" ); }
same() { checks=$((checks + 1)); if [ "$2" = "$3" ]; then echo "ok   $1"; else failed=$((failed + 1)); echo "FAIL $1"; fi; }

# A popular proof must survive 24 cold branches, but its dependencies still bind.
history="$base/history"; mkdir -p "$history"; echo green > "$history/leaf"
printf 'o\t1\t1\t%s/leaf\n' "$history" > "$work/history.trace"
hist_row() { "$L" "$1" --tree "$history" --name history --input "bin=$2" "${@:3}"; }
for n in {1..24}; do hist_row store "$n" --trace "$work/history.trace" || exit 1; done
same 'oldest variant still available' 0 "$(hist_row check 1 >/dev/null; echo "$?")"
hist_row store 25 --trace "$work/history.trace" || exit 1
same 'hot variant survives branch churn' 0 "$(hist_row check 1 >/dev/null; echo "$?")"
same 'bounded history evicts a cold variant' 1 "$(hist_row check 2 >/dev/null; echo "$?")"
echo red > "$history/leaf"
same 'hot variant still revalidates its files' 1 "$(hist_row check 1 >/dev/null; echo "$?")"
same 'miss names matching variant dependency, not another branch binary' 'leaf changed' "$(hist_row why 1 | grep -o 'leaf changed')"

# Check the fast seam supplies both component keys and the full key.
artifact() (
  . "$ledger_lib"
  WA_LEDGER_TOOL=$L WA_LEDGER_TREE=$history WA_LEDGER_RUNNER_SHA=runner WA_LEDGER_EMBEDDED_SHA=embedded
  WA_LEDGER_BIN_MODE=tree WA_LEDGER_COMPILED=src WA_LEDGER_NOTES=notes WA_LEDGER_BIN_SHA=bin
  WA_LEDGER_LUA_COPY='' WA_LEDGER_IGNORES='' WA_RETRY=''
  cp "$work/history.trace" "$work/artifact.trace"
  wa_ledger_store lua:artifact "$work/artifact.trace" 1
  wa_ledger_check lua:artifact >/dev/null || exit 1
  WA_LEDGER_COMPILED=new WA_LEDGER_BIN_SHA=new wa_ledger_check lua:artifact
  WA_LEDGER_NOTES=new WA_LEDGER_BIN_SHA=new wa_ledger_check lua:artifact
  WA_LEDGER_BIN_MODE=bytes WA_LEDGER_BIN_SHA=new wa_ledger_check lua:artifact
  WA_LEDGER_BIN_SHA=new wa_ledger_check lua:artifact
)
same 'artifact misses distinguish sources, embeds, fallback and full key' \
  $'artifact-sources changed\nartifact-non-lua-embeds changed\nartifact-mode changed\nbin changed' \
  "$(artifact | sed -n 's/^ledger: MISS lua:artifact - \([^ ]* changed\).*/\1/p')"

# A prediction is made on the old green BEFORE the new verdict. Drive the real
# worker seam, not an alternate lookup that could accidentally authorise a hit.
if command -v timeout >/dev/null && command -v node >/dev/null && python3 -IBc 'import tomllib' 2>/dev/null; then
  shadow_fixture() (
    set -e
    . "$ledger_lib"
    ROOT="$base/closure"; mkdir -p "$ROOT"; cd "$ROOT"
    git init -q -b main; git config user.email t@t; git config user.name t
    mkdir -p scripts lua/core rust/{wa-host,bridge,leaf,other}/src
    for crate in wa-host bridge leaf other; do
      printf '[package]\nname="%s"\n' "$crate" > "rust/$crate/Cargo.toml"
      echo one > "rust/$crate/src/lib.rs"
    done
    printf 'version=4\n[[package]]\nname="wa-host"\ndependencies=["bridge"]\n[[package]]\nname="bridge"\ndependencies=["leaf"]\n[[package]]\nname="leaf"\n[[package]]\nname="other"\n' > rust/Cargo.lock
    f=scripts/test-shadow.lua; echo one > "$f"; echo two > scripts/test-helper.lua; echo green > lua/core/child.lua
    git add .; git commit -qm baseline
    export WA_LEDGER_TOOL="$L" WA_LEDGER_TREE="$ROOT" WA_LEDGER_STORE="$work/shadow-store" WA_LEDGER=1
    export WA_LEDGER_TRACES="$work/traces" WA_LEDGER_BIN_MODE=tree WA_LEDGER_RUNNER_SHA="$digest" WA_LEDGER_NOTES="$digest"
    unset FAST_COMPONENT_SOURCE WA_LEDGER_SHADOW_KEY WA_LEDGER_SHADOW WA_LEDGER_SHADOW_PROOF_ID WA_REDS WA_FAST_STOP ROW_SCRATCH_ROOT
    mkdir -p "$WA_LEDGER_TRACES" "$work/retry"; WA_RETRY="$work/retry" WA_LEDGER_LUA_COPY='' WA_LEDGER_IGNORES=''
    printf 'node\tv1\nnode_sqlite\tyes\nlua\tabsent\ncargo\tv1\nwasi_sdk\tabsent\n' > "$work/env.tsv"
    stamp() {
      export WA_LEDGER_COMPILED=$(git rev-parse HEAD | sha256sum | cut -d' ' -f1)
      export WA_LEDGER_BIN_SHA=$(printf 'compiled=%s\nnotes=%s\n' "$WA_LEDGER_COMPILED" "$WA_LEDGER_NOTES" | sha256sum | cut -d' ' -f1)
      WA_LEDGER_EMBEDDED_SHA=$WA_LEDGER_BIN_SHA
      wa_ledger_shadow_prepare "$here" "$work"
    }
    # A different proof scratch must not erase every comparison. Only the
    # exact row-bin prefix inserted by fast.sh is local to this run.
    mkdir -p "$work/row-bin" "$work/next/row-bin"
    cp "$work/env.tsv" "$work/next/env.tsv"
    PATH="$work/row-bin:$PATH" stamp
    first_stamp=${WA_LEDGER_SHADOW_KEY:?}
    PATH="$work/next/row-bin:$PATH" wa_ledger_shadow_prepare "$here" "$work/next"
    [ "${WA_LEDGER_SHADOW_KEY:-}" = "$first_stamp" ] || exit 1
    PATH="$work/row-bin:$PATH" wa_ledger_shadow_prepare "$here" "$work/next"
    [ "${WA_LEDGER_SHADOW_KEY:?}" != "$first_stamp" ] || exit 1
    stamp
    trace=$(wa_ledger_trace_file "lua:$f")
    # Exercise the real preload trace with a small dynamic stand-in for wa.
    # A script read by a helper alone is insufficient on a static host.
    cp "$(command -v cat)" "$work/wa"
    WA_LEDGER_IGNORES=$work
    LC_ALL=C WA_TRACE_FILE="$trace" LD_PRELOAD="$WA_LEDGER_TRACER" "$work/wa" "$f" lua/core/child.lua >/dev/null
    wa_ledger_store "lua:$f" "$trace" 100
    wa_ledger_check "lua:$f" >/dev/null
    trace=$(wa_ledger_trace_file lua:scripts/test-helper.lua)
    LC_ALL=C WA_TRACE_FILE="$trace" LD_PRELOAD="$WA_LEDGER_TRACER" cat scripts/test-helper.lua lua/core/child.lua >/dev/null
    wa_ledger_store lua:scripts/test-helper.lua "$trace" 100
    predict() {
      if wa_ledger_check "lua:$f" >/dev/null; then echo HIT; return; fi
      trace=$(wa_ledger_trace_file "lua:$f")
      cat "$work/ledger-shadow/${trace##*/}"
    }
    echo two > rust/other/src/lib.rs; git commit -qam unrelated; stamp; predict
    LANG=shadow-environment stamp; predict; stamp
    (f=scripts/test-helper.lua; predict)
    touch "$WA_RETRY/lua:scripts%test-shadow.lua"
    trace=$(wa_ledger_trace_file "lua:$f")
    test ! -e "$work/ledger-shadow/${trace##*/}"
    rm "$WA_RETRY/lua:scripts%test-shadow.lua"
    # Deliberate false positive: the actual Lua worker must still execute the
    # payload, preserve its red and report the disagreement, never a hit.
    . "$here/../lib/fast-environment.sh"; . "$here/../lib/fast-watchdog.sh"
    for fn in run_lua record_row fast_now_ms first_error_of; do
      eval "$(sed -n "/^$fn() {/,/^}/p" "$here/../fast.sh")"
    done
    wa_fast_stopped() { return 1; }; wa_fast_stop() { :; }
    FAST_WORK=$work RESULT_ROWS="$work/results" NAMED_SKIPS="$work/holes"
    mkdir -p "$FAST_WORK/logs" "$RESULT_ROWS"
    lua_run() { echo 'FAIL fixture'; return 17; }
    export WA_LEDGER_SHADOW_PROOF_ID=worker
    run_lua "$f" >/dev/null || exit 1
    node "$here/../fast-result.mjs" --results "$RESULT_ROWS/scripts_test-shadow.lua.row" \
      --ledger-shadow "$work/ledger-shadow" --out "$work/worker.json" >/dev/null
    node -e 'const r=require(process.argv[1]); if (r.checks[0].exit !== 17 || r.checks[0].reused ||
      r.ledger_shadow.disagreements !== 1 || r.ledger_shadow.last_prediction !== "reuse") process.exit(1)' "$work/worker.json"
    node "$here/../fast-result.mjs" --shadow-report "$work/worker.json" > "$work/replayed.json"
    node -e 'const s=require(process.argv[1]); if (s.matched !== 1 || s.disagreements !== 1 ||
      s.agreements || s.agreement_tail_ms !== 0) process.exit(1)' "$work/replayed.json"
    node "$here/../../factory/ledger-misses.mjs" worker "$work/worker.json" "$work/worker.json.ledger.jsonl" > "$work/report.json"
    node -e 'const r=require(process.argv[1]); if (r.counts.fresh !== 1 || r.fresh_reasons.changed !== 1 ||
      r.rows[0].changed.join() !== "artifact-sources,bin" || r.rows[0].unknown.length) process.exit(1)' "$work/report.json"
    unset WA_LEDGER_SHADOW_PROOF_ID
    # A missing recorded input is not evidence, even if everything else matches.
    mv lua/core/child.lua child; predict; mv child lua/core/child.lua
    echo red > lua/core/child.lua; predict; git restore lua/core/child.lua
    echo two > rust/leaf/src/lib.rs; git commit -qam linked; stamp; predict
    echo 'dependencies=["missing"]' >> rust/Cargo.lock; git commit -qam unresolved; stamp 2> "$work/unresolved"
    grep -q "shadow unavailable" "$work/unresolved"
    test -z "${WA_LEDGER_SHADOW_KEY:-}"
  )
  digest=$(printf fixture | sha256sum | cut -d' ' -f1)
  measured=$(shadow_fixture); rc=$?
  same 'shadow is still a MISS; trace leaf, transitive crate and unresolved graph rerun' \
    $'reuse\nunknown\nunknown\nunknown\nchanged\nlinked:0' "$measured:$rc"
else echo 'SKIP ledger-shadow: python tomllib, timeout or node unavailable'; fi

# The diagnostic reads explicit snapshots, including legacy records with no environment.
compare_row=lua:scripts/test-example.lua
prior="$work/prior.rec"; current="$work/current.rec"
printf 'name\t%s\ni\tX:runner\told\ni\tX:bin\tbin\ni\tT0:leaf\tf:?\ni\tT0:prior-only\tf:a\n' "$compare_row" > "$prior"
printf 'name\t%s\ni\tX:runner\tnew\ni\tX:bin\tbin\ni\tT0:leaf\tf:?\ni\tT0:current-only\tf:b\n' "$compare_row" > "$current"
comparison() { WA_LEDGER_STORE="$work/comparison-store" "$L" compare-lua "$prior" "$current"; }
out=$(comparison); same 'comparison exit denotes report completion' 0 "$?"
same 'comparison is report-only and missing or unreadable inputs stay unknown' \
  "$(printf 'ledger: input comparison for "%s" (report only; not a reuse verdict)\nunknown\t"T0:current-only"\nunknown\t"T0:leaf"\nunknown\t"T0:prior-only"\nsame\t"X:bin"\nunknown\t"X:env"\nunknown\t"X:row"\nchanged\t"X:runner"' "$compare_row")" "$out"
printf 'i\tX:env\tprior-fingerprint\n' >> "$prior"
printf 'i\tX:env\tcurrent-fingerprint\n' >> "$current"
same 'environment fingerprints differ without printing values' $'changed\t"X:env"' "$(comparison | grep 'X:env')"
same 'comparison does not create a ledger store' 1 "$(test -e "$work/comparison-store"; echo "$?")"
printf 'i\tX:env\tduplicate\n' >> "$current"
same 'comparison refuses duplicate input keys' 2 "$(comparison >/dev/null 2>&1; echo "$?")"
printf 'name\t%s\n' lua:scripts/test-other.lua > "$current"
same 'comparison refuses different Lua rows' 2 "$(comparison >/dev/null 2>&1; echo "$?")"

# Compare a traced retry to a fresh execution. The leaf is read only by a child;
# the mode is a declared input, not something file tracing can discover.
shadow="$base/shadow"; mkdir -p "$shadow"; cd "$shadow" || exit 1
echo 'bash child.sh' > parent.sh
echo 'test "$(cat leaf)" = green || exit 17; test "$ROW_MODE" = normal || exit 18' > child.sh
echo green > leaf
shadow_case() {
  local ROW_MODE=$1 want=$2 status=$3 label=$4 fresh cached out
  export ROW_MODE
  bash parent.sh; fresh=$?
  out=$("$L" run --tree "$shadow" --name shadow --input "mode=$ROW_MODE" -- bash parent.sh 2>&1); cached=$?
  same "$label: fresh / retry / reuse" "$status/$status/ledger: $want shadow" "$fresh/$cached/${out%% - *}"
}
shadow_case normal MISS 0 cold
shadow_case normal HIT 0 warm
expect MISS 'independent row starts cold' "$shadow" control -- cat parent.sh
echo red > leaf
shadow_case normal MISS 17 'transitive leaf changed'
expect HIT 'independent row stays green after leaf changed' "$shadow" control -- cat parent.sh
echo green > leaf
shadow_case normal HIT 0 'restored leaf'
shadow_case strict MISS 18 'declared environment changed'

differ() { checks=$((checks + 1)); if [ "$2" != "$3" ]; then echo "ok   $1"; else failed=$((failed + 1)); echo "FAIL $1"; fi; }
# Failed proof -> fix A, break B, leave C alone. The plan stays intact.
(
  . "$ledger_lib"
  cd "$T" || exit 1
  WA_LEDGER_TOOL=$L WA_LEDGER_TREE=$T WA_LEDGER_BIN_SHA=bin WA_LEDGER_RUNNER_SHA=runner WA_LEDGER_EMBEDDED_SHA=embed
  retry_plan() {
    mkdir -p "$work/$1"
    printf '%s\n' scripts/test-{c,b,a,fast-row-environment}.lua > "$work/$1/list"
    wa_retry_prepare "$base/retry-git" "$work/$1" "$work/$1/list"
  }
  A=lua:scripts/test-a.lua B=lua:scripts/test-b.lua C=lua:scripts/test-c.lua
  fresh() {
    WA_TRACE_FILE="$work/trace-retry" LD_PRELOAD="$WA_LEDGER_TRACER" cat "$2" >/dev/null || exit 1
    wa_ledger_store "$1" "$work/trace-retry" 100
  }
  retry_plan first || exit 1
  echo good > shared.lua; echo good > stable.lua
  fresh "$A" stable.lua; fresh "$B" shared.lua; fresh "$C" stable.lua
  for row in "$A" "$B" "$C"; do wa_ledger_check "$row" || exit 1; done
  wa_retry_red "$A" || exit 1
  wa_retry_red lua:scripts/test-removed.lua || exit 1
  echo bad > shared.lua
  retry_plan second || exit 1
  diff -u <(printf '%s\n' scripts/test-{fast-row-environment,a,c,b}.lua) "$work/second/list" || exit 1
  if wa_ledger_check "$A" || wa_ledger_check "$B"; then exit 1; fi
  wa_ledger_check "$C" || exit 1
  # A second proof fails A while this one is executing it. Do not erase its red.
  wa_retry_red "$A" || exit 1
  fresh "$A" stable.lua
  retry_plan third || exit 1
  if wa_ledger_check "$A"; then exit 1; fi
  fresh "$A" stable.lua
  retry_plan fourth || exit 1
  wa_ledger_check "$A" || exit 1
) > "$work/retry.log" 2>&1
retry_rc=$?
same "resume: retry reds first, invalidate a changed green, reuse independent greens, retain racing failures" 0 "$retry_rc"
if [ "$retry_rc" != 0 ]; then cat "$work/retry.log"; fi
k0=$(key_of "$R/a.sh"); r0=$(rows_of "$R/a.sh")
sed 's/^# what this runner is$/# what this runner is, said again/' "$R/a.sh" > "$R/b.sh"
same   "runner key: a comment is not the runner"                    "$k0" "$(key_of "$R/b.sh")"
printf '%s\n' 'check gamma bash g.sh' >> "$R/b.sh"
same   "runner key: a new check is not the runner"                  "$k0" "$(key_of "$R/b.sh")"
sed 's/^  --flag$/  --other-flag/' "$R/a.sh" > "$R/c.sh"
same   "runner key: a check's continuation line is the check's"     "$k0" "$(key_of "$R/c.sh")"
differ "row key: editing a check changes that check's key"          "$(printf '%s\n' "$r0" | grep '^beta')" "$(rows_of "$R/c.sh" | grep '^beta')"
same   "row key: and no other check's"                              "$(printf '%s\n' "$r0" | grep '^alpha')" "$(rows_of "$R/c.sh" | grep '^alpha')"
sed 's/^WA_BIN="\$bin" check alpha/WA_BIN="$bin" EXTRA=1 check alpha/' "$R/a.sh" > "$R/d.sh"
differ "row key: a variable set for a check is part of its key"     "$(printf '%s\n' "$r0" | grep '^alpha')" "$(rows_of "$R/d.sh" | grep '^alpha')"
sed 's/^go() { echo run; }$/go() { echo run twice; }/' "$R/a.sh" > "$R/e.sh"
differ "runner key: a line of code is the runner"                   "$k0" "$(key_of "$R/e.sh")"
sed 's/^# kept: heredoc text$/# kept: other heredoc text/' "$R/a.sh" > "$R/f.sh"
differ "runner key: a heredoc's body is code, comment-like or not"  "$k0" "$(key_of "$R/f.sh")"

# ---- the journal says why --------------------------------------------------------------------------------------
checks=$((checks + 1))
if "$L" why --tree "$E" --name embedded-lua --embedded embedded=B2 2>&1 | grep -q 'would be a HIT'; then echo "ok   why: an unchanged row is named a hit"
else failed=$((failed + 1)); echo "FAIL why: an unchanged row is named a hit"; fi
checks=$((checks + 1))
# `why` exits 1 for a row that must run, and this script runs under pipefail: read the answer, then judge it.
said=$("$L" why --tree "$G" --name headrow 2>&1 || true)
if printf '%s
' "$said" | grep -q 'would RUN - git rev-parse HEAD answers differently'; then echo "ok   why: a row that must run is told which input moved"
else failed=$((failed + 1)); echo "FAIL why: a row that must run is told which input moved: $("$L" why --tree "$G" --name headrow 2>&1 | head -1)"; fi

# ---- a NULL path does not crash the traced program ------------------------------------------------------------
# Rust's std probes statx(AT_FDCWD, NULL, ...). Built on GCC 13 with glibc 2.39 (Ubuntu 24.04) the tracer lost its
# NULL check and killed every Rust program it traced (11/12: 509 of 510 Lua rows, SIGSEGV).
checks=$((checks + 1))
printf '%s\n' '#define _GNU_SOURCE' '#include <fcntl.h>' '#include <sys/stat.h>' \
  'int main(void) { struct statx b; return statx(AT_FDCWD, (const char *)0, 0, STATX_BASIC_STATS, &b) == -1 ? 0 : 1; }' \
  > "$work/nullpath.c"
if gcc -O2 -w -o "$work/nullpath" "$work/nullpath.c" 2>>"$work/build.log" \
   && WA_TRACE_FILE="$work/nullpath.trace" LD_PRELOAD="$work/watrace.so" "$work/nullpath"; then
  echo "ok   tracer: a NULL path passes through"
else failed=$((failed + 1)); echo "FAIL tracer: a NULL path crashes the traced program"; fi

# A COPY IS ITS ORIGINAL (15/12): fast.sh stages the tree's Lua into a per-run scratch copy and `wa` reads it
# there. Read through --alias, the record names the tracked files: a fresh copy at a new path is the same input, an
# edit to the original is a miss, a file only the copy has is none, and a `wa` that read the copy read the tree's
# Lua - so the embedded binary's digest is not its input (one Lua edit was "bin changed" for every row).
A="$base/alias-tree"; mkdir -p "$A/lua/core"; echo 'return 1' > "$A/lua/core/x.lua"; cd "$A" || exit 1
stage() { local d; d=$(mktemp -d "$base/wa-fast-lua-XXXXXX"); mkdir -p "$d/lua-core/lua/core"; cp "$A/lua/core/x.lua" "$d/lua-core/lua/core/"; echo "commit $RANDOM" > "$d/lua-core/manifest.txt"; printf '%s' "$d/lua-core"; }
mkdir -p "$base/bin"; printf '#!/bin/sh
cat "$1/lua/core/x.lua" "$1/manifest.txt" >/dev/null
' > "$base/bin/wa"; chmod +x "$base/bin/wa"
c1=$(stage)
expect MISS "alias: a row that reads the staged copy runs"            "$A" lrow --alias "$c1=$A" --embedded embedded=e1 -- "$base/bin/wa" "$c1"
c2=$(stage)
expect HIT  "alias: a fresh copy at another path, same bytes: a hit"  "$A" lrow --alias "$c2=$A" --embedded embedded=e1 -- "$base/bin/wa" "$c2"
c3=$(stage)
expect HIT  "alias: a wa that read the copy read the tree's Lua, so a new embedded digest is no miss" "$A" lrow --alias "$c3=$A" --embedded embedded=e2 -- "$base/bin/wa" "$c3"
echo 'return 2' > "$A/lua/core/x.lua"; c4=$(stage)
expect MISS "alias: the original the copy came from changed"          "$A" lrow --alias "$c4=$A" --embedded embedded=e2 -- "$base/bin/wa" "$c4"
checks=$((checks + 1))
if grep -rqs "wa-fast-lua-\|manifest.txt" "$WA_LEDGER_STORE/rows"; then failed=$((failed + 1)); echo "FAIL alias: the record names the copy or a file only the copy has"
else echo "ok   alias: the record names no copy path and no copy-only file"; fi
cd "$base" || exit 1

# A WORKTREE'S .git IS A POINTER (15/12): the same row in a second worktree of the same commit is a hit; its own
# HEAD, read through the pointer, is still an input - a worktree on another branch misses.
R0="$base/wt-repo"; mkdir -p "$R0"; cd "$R0" || exit 1
git init -q -b main . && git config user.email t@t && git config user.name t && echo hi > f.txt && git add f.txt && git commit -qm one
git worktree add -q -b wt1 "$base/wt1" && git worktree add -q -b wt2 "$base/wt2" && git worktree add -q -b wt3 "$base/wt3"
wrow='cat .git f.txt >/dev/null; d=$(sed -n "s/^gitdir: //p" .git); cat "$d/HEAD" >/dev/null'
cd "$base/wt1"
expect MISS "worktree: a row that reads .git and its HEAD runs"              "$base/wt1" wtrow -- bash -c "$wrow"
cd "$base/wt3"; git symbolic-ref HEAD refs/heads/wt1
expect HIT  "worktree: another worktree, same HEAD and files: a hit"         "$base/wt3" wtrow -- bash -c "$wrow"
cd "$base/wt2"
expect MISS "worktree: another worktree's HEAD names another branch: it runs" "$base/wt2" wtrow -- bash -c "$wrow"
cd "$base" || exit 1

# ON BY DEFAULT (06/12): a stored verdict is a pass already measured on exactly these inputs, so the ledger is
# what the runner does and WA_LEDGER=0 is the way out. A default nobody asserts drifts back into a flag.
checks=$((checks + 1))
if ( unset WA_LEDGER; WA_LEDGER_TOOL=/bin/true; . "$ledger_lib" >/dev/null 2>&1; wa_ledger_on ); then
  echo "ok   default: the ledger is ON when nothing is set"
else failed=$((failed + 1)); echo "FAIL default: the ledger is OFF when nothing is set"; fi
checks=$((checks + 1))
if ( WA_LEDGER=0; WA_LEDGER_TOOL=/bin/true; . "$ledger_lib" >/dev/null 2>&1; wa_ledger_on ); then
  failed=$((failed + 1)); echo "FAIL default: WA_LEDGER=0 does not turn the ledger off"
else echo "ok   default: WA_LEDGER=0 turns the ledger off"; fi
# A binary that dies under the tracer turns the ledger OFF for the run, by name (golden path 12/12: Ubuntu 24.04,
# every wa row SIGSEGV under watrace.so). A binary that runs under it keeps the ledger on.
probe_tree="$base/probe-tree"; mkdir -p "$probe_tree/scripts/ledger/src" "$probe_tree/scripts/ledger/trace"
cp "$here/src/main.rs" "$probe_tree/scripts/ledger/src/"; cp "$here/trace/watrace.c" "$probe_tree/scripts/ledger/trace/"
printf '#!/bin/sh\n[ -n "${LD_PRELOAD:-}" ] && kill -SEGV $$\necho wa\n' > "$base/dies"; chmod +x "$base/dies"
printf '#!/bin/sh\necho wa\n' > "$base/lives"; chmod +x "$base/lives"
mkdir -p "$base/probe-run"
probe() { ( unset WA_LEDGER WA_LEDGER_TOOL WA_TRACE_FILE WA_LEDGER_TRACER; ROOT="$probe_tree"; WA_LEDGER_STORE="$base/probe-store"
  . "$ledger_lib" >/dev/null 2>&1; wa_ledger_prepare "$1" "$base/probe-run" 2>&1; echo "on=${WA_LEDGER:-1} tool=${WA_LEDGER_TOOL:-}" ); }
out=$(probe "$base/dies"); checks=$((checks + 1))
case "$out" in *"ledger OFF: the binary dies under its tracer"*"on=0 tool="*) echo "ok   probe: a binary that dies under the tracer turns the ledger off, by name" ;;
  *) failed=$((failed + 1)); echo "FAIL probe: a binary that dies under the tracer kept the ledger on: $out" ;; esac
out=$(probe "$base/lives"); checks=$((checks + 1))
case "$out" in *"on=1 tool=$base/probe-store/"*) echo "ok   probe: a binary that runs under the tracer keeps the ledger on" ;;
  *) failed=$((failed + 1)); echo "FAIL probe: a binary that runs under the tracer lost the ledger: $out" ;; esac
# Exercise the actual fast worker as well as the ledger primitives above.
if command -v node >/dev/null 2>&1; then
  checks=$((checks + 1))
  if ! bash "$here/../test-fast-ledger-retry.sh"; then
    failed=$((failed + 1))
    echo "FAIL ledger contract: fast worker retry fixture"
  fi
else
  echo "SKIP fast-ledger-retry: node not on PATH"
fi
echo "ledger contract: $checks checks, $failed failed"
[ "$failed" = 0 ]

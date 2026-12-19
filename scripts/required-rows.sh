#!/usr/bin/env bash
# WHICH ROWS A BRANCH'S OWN CHANGE REQUIRES: the command a narrowed run is built from.
#
# `scripts/fast.sh` is narrowed by a WA_FAST_ROWS file, and until this script the file was written by hand or
# by the landing plan's naming rule - which misses the rows that RENDER a change or drive the binary that
# carries it (scripts/lib/fast-rows.sh, the map, says how each one is derived). This command answers the same
# question from the tree: given the paths a branch changed, which rows may a narrowed run not leave out.
#
#   scripts/required-rows.sh                 # the diff against the merge base with main, working tree included
#   scripts/required-rows.sh <base>          # the diff against <base>
#   scripts/required-rows.sh --paths <path>...   # exactly these paths (a test, or a hand-made what-if)
#
# STDOUT is one row path per line (comments start with '#'), plus the single line `*` when the whole suite is
# required - the answer for a changed path no rule and no row accounts for.
# EXIT: 0 rows were printed; 3 the whole suite is required (a caller that narrows on 0 is narrowing on an
# unaccounted change); 4 the base could not be resolved (nothing was read, so nothing is proved); 2 usage.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
. scripts/lib/fast-rows.sh

usage() {
  printf 'usage: scripts/required-rows.sh [<base>] [--paths <path>...]\n' >&2
  printf '  no argument: the changed paths of THIS branch (git diff --name-only <merge-base with main> + untracked)\n' >&2
}

paths=()
base=""
diff_mode=1
case "${1:-}" in
  ''|--paths) ;;
  -h|--help) usage; exit 0 ;;
  -*) usage; exit 2 ;;
  *) base="$1"; shift ;;
esac
if [ "${1:-}" = --paths ]; then
  shift
  diff_mode=0
  if [ $# -eq 0 ]; then usage; exit 2; fi
  paths=("$@")
  if [ $# -gt 0 ] && [ -n "${base}" ]; then usage; exit 2; fi
elif [ $# -gt 0 ]; then
  usage; exit 2
fi

if [ "$diff_mode" = 1 ]; then
  # THE DIFF, READ IN ONE PLACE (scripts/lib/fast-rows.sh, wa_fast_changed_paths): scripts/fast.sh asks the same
  # function which CHECKS a change reaches, so the rows and the checks of a narrowed run cannot disagree about
  # what changed. It resolves the base the way this script documents (WA_FAST_BASE, main, origin/main), includes
  # the untracked files, and answers with `# base <sha>` first - exit 4 there means nothing was read.
  listing=$(wa_fast_changed_paths "$base") || exit 4
  base=$(printf '%s\n' "$listing" | sed -n 's/^# base //p' | head -1)
  listing=$(printf '%s\n' "$listing" | grep -v '^#' || true)
  if [ -z "$listing" ]; then
    printf '# required rows: no changed path since %s (%s)\n' "$base" "$(git rev-parse --short "$base" 2>/dev/null)"
    exit 0
  fi
  while IFS= read -r path; do [ -n "$path" ] && paths+=("$path"); done <<< "$listing"
  printf '# required rows for %d changed path(s) since %s (%s)\n' "${#paths[@]}" "$base" "$(git rev-parse --short "$base" 2>/dev/null)"
else
  printf '# required rows for %d named path(s)\n' "${#paths[@]}"
fi

# A deletion is read against the base (scripts/lib/fast-rows.sh): only a diff run has one.
# A --paths caller that knows its base (scripts/ship-check.sh) passes it as WA_REQUIRED_BASE; a what-if names none.
if [ "$diff_mode" = 1 ]; then export WA_REQUIRED_BASE="$base"; fi
report=$(wa_fast_required_rows "${paths[@]}")
status=$?
if [ "$status" != 0 ] && [ "$status" != 3 ]; then exit "$status"; fi

# WHY EACH ROW, on stderr, so stdout stays a list a script can take and a reader can still see the reason.
while IFS="$(printf '\t')" read -r kind one why; do
  [ -n "${kind:-}" ] || continue
  case "$kind" in
    skip) printf '# not a row this path can give: %s (%s)\n' "$one" "$why" >&2 ;;
    none) printf '# %s: %s\n' "$one" "$why" >&2 ;;
    full) printf '# WHOLE SUITE: %s: %s\n' "$one" "$why" >&2 ;;
  esac
done <<< "$report"

# THE ENGINE MAY ANSWER FOR A RUST CRATE (10/12). The rules answer the whole suite for any crate with no derived row
# list, and that exit came BEFORE the engine block - so with factory/engine-selects = 1 the engine was never asked
# about a crate: change/clean-guards (rust/wa-disk only) proved in 2178 s while the engine's plan named one module in
# 404 ms. Now, in diff mode with the engine on, a whole-suite answer whose every path is inside a crate directory
# (rust/<crate>/..., never rust/Cargo.toml or rust/Cargo.lock) is handed to the engine below; anything else - and any
# failure of the engine - is still the whole suite. The crate's own tests run regardless: scripts/fast.sh tests every
# changed workspace crate from the diff. Health runs the whole suite beside the train (laws 14, 16).
if [ "$status" = 3 ]; then
  full_paths=$(printf '%s\n' "$report" | awk -F"\t" '$1 == "full" { print $2 }' | sed '/^$/d')
  if [ "${WA_ENGINE_SELECTS:-}" = 1 ] && [ "$diff_mode" = 1 ] && [ -n "$full_paths" ] \
     && ! grep -qvE '^rust/[^/]+/.' <<< "$full_paths"; then
    printf '# the rules asked for the whole suite only for %s Rust crate path(s): the engine decides them\n' "$(printf '%s\n' "$full_paths" | wc -l | tr -d ' ')" >&2
  else
    printf '*\n'
    exit 3
  fi
fi
rows=$(printf '%s\n' "$report" | awk -F"\t" '$1 == "row" { print $2 }' | sort -u)

# ---------------------------------------------------------------------------------------------------
# THE ENGINE DECIDES, WHEN IT IS ASKED TO (phase 4, 08/12): WA_ENGINE_SELECTS=1 means the plan names the modules
# and the modules name the rows. It is OFF by default and every failure below answers the WHOLE SUITE, exactly
# like the rest of this file: a selection that cannot account for a path is not a selection.
if [ "${WA_ENGINE_SELECTS:-}" = 1 ] && [ "$diff_mode" != 1 ]; then
  # THE ENGINE DIFFS TREES, SO IT ANSWERS A BRANCH DIFF AND NOT A --paths WHAT-IF. Saying so is the honest
  # half: a caller that named paths gets the old rules and a line that explains which authority answered.
  printf '# engine selection: not consulted for a --paths call (the engine compares two trees); the old rules answered\n' >&2
elif [ "${WA_ENGINE_SELECTS:-}" = 1 ]; then
  engine_fail_closed() { printf '# engine selection: %s - the whole suite runs\n' "$1" >&2; printf '*\n'; exit 3; }
  command -v cargo >/dev/null 2>&1 || engine_fail_closed "no cargo here to ask the engine"
  # THE BASE IS A TREE, NOT A REV (the engine digests trees): the base commit is materialised once in a
  # detached worktree this call owns and removes, exactly as the plan row does.
  base_ref="${base:-}"
  if [ -z "$base_ref" ]; then base_ref=$(git merge-base origin/main HEAD 2>/dev/null) || engine_fail_closed "no base to compare against"; fi
  base_tree=$(mktemp -d "${TMPDIR:-/tmp}/wa-engine-base.XXXXXX") || engine_fail_closed "no scratch for the base tree"
  base_dir="$base_tree/tree"
  if ! git worktree add -q --detach "$base_dir" "$base_ref" 2>/dev/null; then
    rm -rf "$base_tree"; engine_fail_closed "the base $base_ref could not be materialised"
  fi
  # THE ENGINE IS THE RELEASE BINARY OF THIS TREE, FROM THE ONE BUILD TARGET (09/12): `cargo run` built a debug
  # wa-engine in every new worktree (92 s of a 98 s switched plan). wa_build_run builds it where the proof's own
  # build puts it, so it is a freshness check when that build ran and shared work when it has not.
  . scripts/lib/build-target.sh
  engine_bin="$(wa_build_target "$(pwd)")/release/wa-engine"
  # MAIN'S KEPT ENGINE FIRST (golden path 12/12, scripts/lib/main-build.sh): health keeps the engine it built for each
  # main commit. When nothing the engine compiles differs between that commit and this tree (its crate, the crates it
  # reaches by path, the workspace manifest and lock), it is this tree's engine, and no cargo runs: a fresh worktree
  # paid 200-545 s here per proof (measured 11/12). The engine reads the module map from THIS tree either way.
  kept_engine=''
  if [ -f scripts/lib/main-build.sh ]; then
    kept_dir=$( . scripts/lib/main-build.sh && wa_main_build_dir_for "$(pwd)" wa-engine ) || kept_dir=''
    if [ -n "$kept_dir" ]; then
      engine_inputs() { # crate dir -> it and every crate it names by path, once each
        local crate=$1 dep
        case " $engine_seen " in *" $crate "*) return 0 ;; esac
        engine_seen="$engine_seen $crate"; printf '%s\n' "$crate"
        [ -f "$crate/Cargo.toml" ] || return 0
        for dep in $(sed -n 's/.*path *= *"\([^"]*\)".*/\1/p' "$crate/Cargo.toml"); do
          engine_inputs "$(cd "$crate/$dep" 2>/dev/null && pwd -P | sed "s|^$(pwd -P)/||")"
        done
      }
      engine_seen=''
      mapfile -t engine_paths < <(engine_inputs rust/wa-engine)
      if git diff --quiet "$(basename "$kept_dir")" HEAD -- "${engine_paths[@]}" rust/Cargo.toml rust/Cargo.lock rust/rust-toolchain.toml rust-toolchain.toml 2>/dev/null; then
        kept_engine=$kept_dir/wa-engine
        printf '# engine selection: main'"'"'s kept engine (%s) has this tree'"'"'s engine inputs; no cargo\n' "$(basename "$kept_dir" | cut -c1-12)" >&2
      fi
    fi
  fi
  if [ -n "$kept_engine" ]; then engine_bin=$kept_engine
  else
    wa_build_run "$(pwd)" cargo build --quiet --release --offline --manifest-path rust/Cargo.toml -p wa-engine >&2 \
      || engine_fail_closed "the engine could not be built (cargo build --release -p wa-engine)"
  fi
  [ -x "$engine_bin" ] || engine_fail_closed "no engine binary at $engine_bin after the build"
  plan_json=$( ( cd rust && "$engine_bin" plan --base "$base_dir" --tree .. --map ../factory/module-map.json --toolchain "${WA_COMPONENT_TOOLCHAIN:-node-default}" --json ) 2>/dev/null ) || plan_json=''
  git worktree remove --force "$base_dir" >/dev/null 2>&1 || true
  rm -rf "$base_tree"
  [ -n "$plan_json" ] || engine_fail_closed "the engine could not answer a plan for $base_ref"
  [ -n "$plan_json" ] || engine_fail_closed "the engine answered no plan"
  map_file=factory/module-map.json
  [ -f "$map_file" ] || engine_fail_closed "no module map to read checks from"
  engine_rows=$(printf '%s' "$plan_json" | node -e '
    const fs = require("fs");
    const plan = JSON.parse(fs.readFileSync(0, "utf8"));
    const map = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    const byId = new Map(map.modules.map((m) => [m.id, m]));
    const out = new Set();
    // A NATIVE CRATE WITH NO checks FIELD IS PROVED BY THE WHOLE-NODE ROWS (10/12): its own tests are the crate tests
    // scripts/fast.sh runs from the diff, and what it does inside the node is what the whole-node rows drive. The list
    // is the one factory/whole-node-rows.txt keeps; an unreadable or empty list is the whole suite.
    let wholeNode = null;
    const whole = () => {
      if (wholeNode) return wholeNode;
      let text = "";
      try { text = fs.readFileSync(process.argv[2], "utf8"); } catch (e) { text = ""; }
      wholeNode = text.split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"));
      if (!wholeNode.length) { console.error("engine selection: no whole-node rows in " + process.argv[2]); process.exit(3); }
      return wholeNode;
    };
    for (const entry of plan.prove || []) {
      const module = byId.get(entry.id);
      if (module && module.kind === "native" && !("checks" in module)) { for (const row of whole()) out.add(row); continue; }
      // A MODULE THE PLAN NAMES MUST SAY WHAT PROVES IT: an absent checks field is an authoring gap, and a gap
      // is not a clean bill - it is the whole suite, named.
      if (!module || !Array.isArray(module.checks)) { console.error("engine selection: " + entry.id + " declares no checks field"); process.exit(3); }
      for (const check of module.checks) out.add(check);
    }
    process.stdout.write([...out].join("\n") + (out.size ? "\n" : ""));
  ' "$map_file" "${WA_WHOLE_NODE_ROWS:-factory/whole-node-rows.txt}") || engine_fail_closed "a planned module declares no checks field"
  core=$( . scripts/lib/fast-rows.sh 2>/dev/null; wa_fast_core_checks 2>/dev/null | sort -u ) || core=''
  [ -n "$core" ] || engine_fail_closed "the CORE rows could not be read"
  # WHOLE-NODE ROWS BY WHAT THEY LOAD (C2): scripts/lib/whole-node-rows.sh holds the rule and its row
  # (scripts/test-whole-node-rows.sh); a Lua-only change drops only the whole-node rows whose node did not load it.
  if [ -n "$engine_rows" ] && [ -f scripts/lib/whole-node-rows.sh ]; then
    . scripts/lib/whole-node-rows.sh
    engine_rows=$(wa_whole_node_filter <(printf '%s\n' "$engine_rows") "$base_ref" "${paths[@]}")
  fi
  # THE RULES' LUA ROWS STAY (measured 09/12): a path rule names a Lua row the record cannot see read the path -
  # a row that drives a served or PTY node, whose reads happen in another process (scripts/test-esc-cancel-served.lua
  # for lua/core/chat.lua). The engine replaces the rules' CHECKS with the modules' checks; it never drops a Lua row
  # a rule chose, so its selection is never narrower than the old rules on the rows they were written for.
  rule_lua=$(printf '%s\n' "$rows" | grep -E '^scripts/test-[^/]+\.lua$' || true)
  rows=$(printf '%s\n%s\n%s\n' "$core" "$engine_rows" "$rule_lua" | sed '/^$/d' | sort -u)
  printf '# engine selection: %s Lua row(s) kept from the path rules\n' "$(printf '%s\n' "$rule_lua" | grep -c . || true)" >&2
  printf '# engine selection: %s module(s) planned, %s row(s) after CORE\n' \
    "$(printf '%s' "$plan_json" | node -e 'const p=JSON.parse(require("fs").readFileSync(0,"utf8"));process.stdout.write(String((p.prove||[]).length))')" \
    "$(printf '%s\n' "$rows" | sed '/^$/d' | wc -l)" >&2
fi

# ---------------------------------------------------------------------------------------------------
# THE RECORD MAY ONLY WIDEN (mission rows-record-their-inputs, item 1, Fable 02/12), and it FAILS CLOSED:
# a selection that cannot consult a record which exists is not a selection, so it answers the whole suite and
# says why (amend 1). A diff that changes the record or its reader is a diff that changes what every selection
# can prove, so it answers the whole suite too (amend 2).
. scripts/lib/recorded-readers.sh
record=$(wa_recorded_file)
if [ -f "$record" ]; then
  record_owned=$(wa_recorded_touches_itself "${paths[@]}") || record_owned=''
  if [ -n "$record_owned" ]; then
    printf '# the selection consults the record and this diff changes it (%s): what the rows read cannot be proven from a record the same diff rewrites, so the whole suite runs\n' "$record_owned" >&2
    printf '*\n'
    exit 3
  fi
else
  if git cat-file -e "origin/main:records/rows.tsv" 2>/dev/null || git cat-file -e "HEAD:records/rows.tsv" 2>/dev/null; then
    printf '# no record: rules only - records/rows.tsv is absent from this tree but present on main, so the selection cannot be widened and the whole suite runs\n' >&2
    printf '*\n'
    exit 3
  fi
fi
fail_closed() {
  printf '# %s\n' "$1" >&2
  printf '*\n'
  exit 3
}
if [ -f "$record" ]; then
  selected=$(mktemp "${TMPDIR:-/tmp}/wa-required-selected.XXXXXX") || selected=''
  [ -n "$selected" ] || fail_closed 'the record exists but its selection scratch could not be made (mktemp failed): a selection that cannot consult the record is not a selection, so the whole suite runs'
  printf '%s\n' "$rows" | sed '/^$/d' > "$selected" || true
  # THE ROWS THAT READ EVERYTHING (amend 1/3/4's fail-closed half): an unusable record, a row file changed since
  # the recording, and a runnable row the record has no line for.
  always=$(wa_recorded_always) || { rm -f "$selected"; fail_closed 'the record exists but could not be consulted: the whole suite runs'; }
  rows=$(printf '%s\n%s\n' "$rows" "$(printf '%s\n' "$always" | cut -f1)" | sed '/^$/d' | sort -u)
  printf '%s\n' "$rows" > "$selected"
  while IFS="$(printf '\t')" read -r one why; do
    [ -n "${one:-}" ] || continue
    printf '# recorded row selected whatever the diff is: %s (%s)\n' "$one" "$why" >&2
  done <<< "$always"
  if wa_recorded_stale; then
    printf '# record STALE: measured on %s, this tree is %s - used to ADD rows only, never trusted to narrow\n' \
      "$(wa_recorded_tree | cut -c1-12)" "$(git rev-parse --short HEAD 2>/dev/null)" >&2
  fi
  widen=$(wa_recorded_widen "$selected" "${paths[@]}") || { rm -f "$selected"; fail_closed 'the record exists but could not be consulted (unreadable, or a parser failed): the whole suite runs'; }
  while IFS="$(printf '\t')" read -r kind one why; do
    [ -n "${kind:-}" ] || continue
    case "$kind" in
      add)  printf '# recorded reader added: %s (its record %s)\n' "$one" "$why" >&2
            rows=$(printf '%s\n%s' "$rows" "$one") ;;
      skip) printf '# recorded reader NOT added: %s (%s)\n' "$one" "$why" >&2 ;;
      wide) printf '# wide module %s: %s\n' "$one" "$why" >&2 ;;
    esac
  done <<< "$widen"
  # THE STALE INPUT SET (amends 3 and 4): a changed path no record line mentions - a new or renamed file cannot
  # be in a record written before it - is read by every row whose recorded INPUT moved since the record's tree,
  # because those rows' input sets may have grown to read it. A file A that gains a require of a new file B is
  # the case: the diff touches only B, and the row that reads A must run.
  unknown=$(wa_recorded_unknown_paths "${paths[@]}") || { rm -f "$selected"; fail_closed 'the record exists but its unknown-path check could not be made (unreadable or a parser failed): the whole suite runs'; }
  if [ -n "$unknown" ]; then
    grown=$(wa_recorded_rows_with_changed_inputs) || { rm -f "$selected"; fail_closed 'the record exists but its stale-input check could not be made: the whole suite runs'; }
    grown_rows=$(printf '%s\n' "$grown" | cut -f1 | sed '/^$/d' | sort -u)
    n_grown=$(printf '%s\n' "$grown_rows" | grep -c . || true)
    n_unknown=$(printf '%s\n' "$unknown" | grep -c . || true)
    if [ "$n_grown" -gt 0 ]; then
      printf '# %s changed path(s) no record line mentions (first: %s); %s row(s) whose recorded inputs moved since the record may read them, so they are selected: %s\n' \
        "$n_unknown" "$(printf '%s\n' "$unknown" | head -1)" "$n_grown" "$(printf '%s\n' "$grown_rows" | head -3 | paste -sd, -)" >&2
    fi
    rows=$(printf '%s\n%s\n' "$rows" "$grown_rows" | sed '/^$/d' | sort -u)
  fi
  rm -f "$selected"
  rows=$(printf '%s\n' "$rows" | sed '/^$/d' | sort -u || true)
fi

# ---------------------------------------------------------------------------------------------------
# WHAT A PLAN MAY ASK FOR (measured 11/12, the orchestration-routing pair). Every table above can outlive a file:
# the module map still names a row a change DELETED, and a row scripts/fast-path.exclude declares not run is still
# in the tree - under the engine both came back here as rows, the proof sent them to scripts/fast.sh, and it
# refused with fast_narrow:unknown_row ("nothing ran"). So the DERIVATION drops what the runner cannot execute, by
# name and with the reason (scripts/lib/fast-rows.sh, wa_fast_plan_drop_reason - the ONE rule), and requests
# nothing for it. The refusal itself is untouched: scripts/fast.sh still refuses a request that names an existing
# row it cannot run, or a name in no base at all; what changes is that a plan no longer produces one.
if [ -n "$rows" ]; then
  kept_rows=''
  dropped_any=''
  while IFS= read -r one; do
    [ -n "$one" ] || continue
    if why=$(wa_fast_plan_drop_reason "$one"); then
      printf '# plan: dropped %s (%s): not a request this run can execute, so it is not sent to scripts/fast.sh\n' "$one" "$why" >&2
      dropped_any="$dropped_any$one "
      continue
    fi
    kept_rows="$kept_rows$one"$'\n'
  done <<< "$rows"
  rows=$(printf '%s' "$kept_rows" | sed '/^$/d')
  if [ -n "$dropped_any" ] && [ -z "$rows" ]; then
    printf '# plan: every row it derived is gone from this tree (%s) - the plan asks for no Lua row, so scripts/fast.sh runs its never-dropped core rows\n' \
      "$(printf '%s' "$dropped_any" | sed 's/ *$//')" >&2
  fi
fi

if [ -n "$rows" ]; then printf '%s\n' "$rows"; else printf '# no row is required by these paths\n'; fi
exit 0

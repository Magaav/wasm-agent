#!/usr/bin/env bash
# A SECTION THAT IS NOT RE-RUNNABLE BY NAME GETS ONE SECOND OPINION (11/12).
#
# The rule the health loop already applies to a Lua row, applied to a crate's cargo tests: a failure in a section that
# cannot be re-run by name is charged at once today, so three environment-dependent reds cost three full re-proves
# (~800 s each) on 11/12 - a lock race under two proofs, a ship-check assertion, and a tampered-artifact test whose
# neighbour had overwritten its file. Each passed alone; each charged a branch.
#
#   ship_second_opinion "rust wa-engine"   -> 1  passed alone: FLAKY, do not charge (a debt, recorded)
#                                          -> 0  failed again: charge it
#   ship_second_opinion "anything else"    -> 0  no second opinion exists: charge it, as before
#
# Only a `rust <crate>` section is re-run: it names a crate, and the tree that just failed has its build warm, so the
# second run costs seconds where the re-prove it prevents costs minutes.
ship_second_opinion() {
  local other="${1:-}" crate log
  case "$other" in
    "rust "*) ;;
    *) return 0 ;;
  esac
  crate="${other#rust }"
  [ -n "$crate" ] || return 0
  [ -d rust ] || return 0
  log=$(mktemp) || return 0
  # THE SECOND RUN, ALONE: the same crate, on the same tree, with nothing else running in this process.
  if (
    # fast.sh builds wa-term beside this tree's tests. The terminal tests (including
    # pasted images) look in the same target's release/ even for a debug test. Bare
    # cargo under rust/ loses that companion and can charge a different failure (#441).
    if [ "$crate" = wa-capabilities ]; then
      . scripts/lib/build-target.sh || exit 1
      CARGO_TARGET_DIR=$(wa_build_target "$PWD") || exit 1
      export CARGO_TARGET_DIR
    fi
    cd rust && cargo test -p "$crate" --offline
  ) > "$log" 2>&1; then
    rm -f "$log"
    return 1
  fi
  # Keep the first failing line where a caller can print it, then say the section is charged.
  grep -m1 -E 'panicked|error\[|FAILED|error: test failed' "$log" 2>/dev/null | cut -c1-160 > "${WA_SECOND_OPINION_WHY:-/dev/null}" || true
  rm -f "$log"
  return 0
}

#!/usr/bin/env bash
# THE RECORDED MAP: the rows a tree's own measurement saw READ a file (records/rows.tsv), and the audit that
# lets it WIDEN today's selection, never narrow it.
#
# WHY. The naming rules in scripts/lib/fast-rows.sh guess a row's inputs from its text and its filename. The
# measurement (mission rows-record-their-inputs, step 0: 465 rows, 02/12) showed the guess is not sound in one
# direction that matters: change/verify-install-needs-no-ss plans 0 rows while a row reads one of its files, and a
# landing can then move main without the row that reads the change. So the record is consulted as an ADDITION to
# the rules: a row whose recorded inputs contain a changed path, or whose recorded directories contain a changed
# path, is printed by name and added. It never removes a row the rules asked for.
#
# THE RECORD IS DATA, AND IT SAYS WHAT TREE IT IS FOR AND WHAT WROTE IT. records/rows.tsv starts with
#   # generator recorder/make-records.mjs
#   # run <when and how the recording run went>
#   # tree <sha>
#   # schema 1: <row>\t<digest>\t<inputs (space separated, tree relative)>\t<directories the row listed>
# A record written by hand, or one measured on another line of history, is not trusted at all:
#   * the # tree must be an ancestor of this HEAD, or the record is UNUSABLE: every runnable row is selected
#     and the reason is named ("reads everything"). A hand-edited record usually breaks the ancestry or the
#     header, and a record from a rebased line names a tree this branch does not contain;
#   * a ROW FILE that changed since the record's tree is treated as reading EVERYTHING and selected always: its
#     recorded inputs describe the old text of the row, so the record says nothing about what it reads now;
#   * a row with NO line in the record (added since the recording) is selected always, for the same reason.
#
# Env: WA_RECORDED_ROWS names another record (a test's fixture).
#
#   . scripts/lib/recorded-readers.sh
#   wa_recorded_readers a.lua b.lua        # -> row<TAB>reads|lists<TAB>key, one line per hit
#   wa_recorded_widen <selected-file> ...  # -> add|skip<TAB>row<TAB>how key|why, the misses only
#   wa_recorded_always                     # -> row<TAB>why: rows selected whatever the diff is
#   wa_recorded_stale; wa_recorded_tree; wa_recorded_usable

wa_recorded_file() { printf '%s' "${WA_RECORDED_ROWS:-records/rows.tsv}"; }

wa_recorded_tree() {
  local f; f=$(wa_recorded_file)
  [ -f "$f" ] || return 0
  sed -n 's/^# tree //p' "$f" 2>/dev/null | head -1
}

# The record's row lines only: <row>\t<digest>\t<inputs>\t<dirs>.
wa_recorded_rows_file() {
  local f; f=$(wa_recorded_file)
  [ -f "$f" ] && grep -v '^#' "$f" 2>/dev/null
}

# 0 when the record may be used at all: it exists, names a tree this history contains, and says what wrote it.
# 1 otherwise (the caller names the reason and falls back to "every row reads everything").
wa_recorded_usable() {
  local tree gen
  tree=$(wa_recorded_tree)
  [ -n "$tree" ] || return 1
  git cat-file -e "$tree^{commit}" 2>/dev/null || return 1
  git merge-base --is-ancestor "$tree" HEAD 2>/dev/null || return 1
  gen=$(sed -n 's/^# generator //p' "$(wa_recorded_file)" 2>/dev/null | head -1)
  [ -n "$gen" ] || return 1
  return 0
}

# 0 when the record is older than this tree (stale), 1 when it was measured on it.
# A stale record is still used - only to WIDEN, which the header's own rules allow.
wa_recorded_stale() {
  local tree head
  tree=$(wa_recorded_tree)
  [ -n "$tree" ] || return 1
  head=$(git rev-parse HEAD 2>/dev/null) || return 1
  [ "$tree" = "$head" ] && return 1
  return 0
}

# Every runnable row, one per line (the candidate inventory; falls back to the record's own rows).
wa_recorded_all_rows() {
  local rows
  rows=$(wa_fast_row_candidates 2>/dev/null || true)
  [ -n "$rows" ] || rows=$(wa_recorded_rows_file | cut -f1)
  printf '%s\n' "$rows" | sed '/^$/d' | sort -u
}

# Why an unusable record is unusable, for the line the caller prints.
wa_recorded_tree_reason() {
  local f tree gen; f=$(wa_recorded_file)
  [ -f "$f" ] || { printf 'no %s' "$f"; return; }
  tree=$(wa_recorded_tree)
  [ -n "$tree" ] || { printf 'no "# tree" line'; return; }
  git cat-file -e "$tree^{commit}" 2>/dev/null || { printf 'its tree %s is not a commit here' "${tree:0:12}"; return; }
  git merge-base --is-ancestor "$tree" HEAD 2>/dev/null || { printf 'its tree %s is not an ancestor of HEAD' "${tree:0:12}"; return; }
  gen=$(sed -n 's/^# generator //p' "$f" 2>/dev/null | head -1)
  [ -n "$gen" ] || { printf 'no "# generator" line, so it was not written by the recording run'; return; }
  printf 'unknown'
}

# wa_recorded_always -> `row<TAB>why` for every row selected whatever the diff is:
#   * every runnable row when the record is unusable (absent tree, not an ancestor, no generator line);
#   * a row file that changed since the record's tree;
#   * a runnable row with no line in the record.
wa_recorded_always() {
  local f; f=$(wa_recorded_file)
  [ -f "$f" ] || return 0
  if ! wa_recorded_usable; then
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      printf '%s\tthe record is unusable (%s), so every row reads everything\n' "$row" "$(wa_recorded_tree_reason)"
    done < <(wa_recorded_all_rows)
    return 0
  fi
  local tree; tree=$(wa_recorded_tree)
  # a row file whose bytes moved since the recording: its recorded inputs describe the old text
  local changed row
  changed=$(git diff --name-only "$tree" HEAD -- 'scripts/test-*.lua' 2>/dev/null || true)
  for row in $changed; do
    [ -f "$row" ] || continue
    printf '%s\tthe record is older than this row file (tree %s), so it reads everything\n' "$row" "${tree:0:12}"
  done
  # a runnable row the record has no line for (added since the recording)
  local recorded
  recorded=$(wa_recorded_rows_file | cut -f1 | sort -u)
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    grep -qxF -- "$row" <<< "$recorded" && continue
    printf '%s\tno record line for this row, so it reads everything\n' "$row"
  done < <(wa_recorded_all_rows)
}

# wa_recorded_readers <path>... -> `<row>\treads|lists\t<key>`, one line per hit, sorted. A path under a
# directory a row LISTED is a hit for that row: the row's verdict depends on the set of names in that directory,
# which is exactly what a new file under `skills/` changes (25 rows list skills/, measured 02/12).
wa_recorded_readers() {
  local f; f=$(wa_recorded_file)
  [ $# -gt 0 ] && [ -f "$f" ] || return 0
  wa_recorded_usable || return 0
  WA_RECORD_PATHS="$*" awk -F'\t' '
    BEGIN { n = split(ENVIRON["WA_RECORD_PATHS"], want, " "); for (i = 1; i <= n; i++) if (want[i] != "") want_path[want[i]] = 1 }
    /^#/ { next }
    NF < 4 { next }
    {
      row = $1; n_in = split($3, ins, " "); n_dir = split($4, dirs, " ")
      hit = 0
      for (p in want_path) {
        for (i = 1; i <= n_in; i++) if (ins[i] == p) { print row "\treads\t" p; hit = 1; break }
        if (hit) continue
        for (i = 1; i <= n_dir; i++) {
          if (dirs[i] == "") continue
          if (index(p, dirs[i] "/") == 1) { print row "\tlists\t" dirs[i] "/"; break }
        }
      }
    }' "$f" | sort -u
}

# wa_recorded_widen <selected-rows-file> <path>... -> the hits whose row is not in <selected>:
#   add\trow\t<how key>      the row is added to the selection, with what its record reads
#   skip\trow\t<why>\t<key>  a reader this fast path cannot run, named and not added
wa_recorded_widen() {
  local selected=$1; shift
  local hits row how key
  hits=$(wa_recorded_readers "$@")
  [ -n "$hits" ] || return 0
  local excluded candidates
  excluded=$(sed -n 's/^\(scripts\/test-[^ #]*\.lua\).*/\1/p' scripts/fast-path.exclude 2>/dev/null)
  candidates=$(wa_fast_row_candidates 2>/dev/null || true)
  while IFS="$(printf '\t')" read -r row how key; do
    [ -n "$row" ] || continue
    if [ -f "$selected" ] && grep -qxF -- "$row" "$selected"; then continue; fi
    if ! [ -f "$row" ]; then printf 'skip\t%s\tnot a row file in this tree\t%s\n' "$row" "$key"; continue; fi
    if grep -qxF -- "$row" <<< "$excluded"; then printf 'skip\t%s\tlisted in scripts/fast-path.exclude\t%s\n' "$row" "$key"; continue; fi
    if [ -n "$candidates" ] && ! grep -qxF -- "$row" <<< "$candidates"; then
      printf 'skip\t%s\tnot a row this fast path runs\t%s\n' "$row" "$key"; continue
    fi
    printf 'add\t%s\t%s %s\n' "$row" "$how" "$key"
  done <<< "$hits"
}

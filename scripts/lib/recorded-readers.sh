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
#     and the reason is named ("reads everything");
#   * a ROW FILE that changed since the record's tree is treated as reading EVERYTHING and selected always;
#   * a row with NO line in the record (added since the recording) is selected always;
#   * a row whose recorded INPUT changed since the record's tree may have GROWN to read a file the record does
#     not know: it is selected whenever the diff touches a path no record line mentions (amend 4).
#
# FAIL CLOSED. A record that EXISTS but cannot be consulted (unreadable, a parser that fails) is not an empty
# record: wa_recorded_readers returns 4, and the caller answers the whole suite (Fable 02/12, amend 1).
#
# Env: WA_RECORDED_ROWS names another record (a test's fixture).
#
#   . scripts/lib/recorded-readers.sh
#   wa_recorded_readers a.lua b.lua        # -> row<TAB>reads|lists<TAB>key, one line per hit (4 = unreadable)
#   wa_recorded_widen <selected-file> ...  # -> add|skip<TAB>row<TAB>how key|why, the misses only
#   wa_recorded_always                     # -> row<TAB>why: rows selected whatever the diff is
#   wa_recorded_unknown_paths a.lua        # -> the changed paths no record line mentions
#   wa_recorded_rows_with_changed_inputs   # -> row<TAB>why: rows whose recorded INPUT moved since the record
#   wa_recorded_touches_itself a.lua       # -> the path, when the diff changes the record/reader/generator
#   wa_recorded_stale; wa_recorded_tree; wa_recorded_usable

# THE FRESHEST RECORD THAT FITS (fresh-records 15/12). records/rows.tsv is a snapshot committed on 09/12 and never
# regenerated: by 15/12, 80 of the 90 rows a docs-only change selected were there only because their line was
# stale ("selected whatever the diff is"). scripts/main-health.sh now regenerates the record after every run of
# main (<git common dir>/wa-factory/records/rows.tsv, scripts/records-from-ledger.mjs on the ledger that run
# filled). That one is taken when its tree is in this HEAD's history and is not older than the committed one's;
# otherwise the committed record, as before. WA_RECORDED_ROWS still names another record outright (a fixture).
wa_recorded_file() {
  if [ -n "${WA_RECORDED_ROWS:-}" ]; then printf '%s' "$WA_RECORDED_ROWS"; return; fi
  local fresh committed_tree fresh_tree common
  # Absolute: in a canonical checkout --git-common-dir says ".git", true only from this directory.
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || { printf '%s' records/rows.tsv; return; }
  fresh="$common/wa-factory/records/rows.tsv"
  if [ -f "$fresh" ]; then
    fresh_tree=$(sed -n 's/^# tree //p' "$fresh" 2>/dev/null | head -1)
    committed_tree=$(sed -n 's/^# tree //p' records/rows.tsv 2>/dev/null | head -1)
    if [ -n "$fresh_tree" ] && git merge-base --is-ancestor "$fresh_tree" HEAD 2>/dev/null \
       && { [ -z "$committed_tree" ] || git merge-base --is-ancestor "$committed_tree" "$fresh_tree" 2>/dev/null; }; then
      printf '%s' "$fresh"; return
    fi
  fi
  printf '%s' records/rows.tsv
}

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

# 0 when the record is older than this tree (stale), 1 when it was measured on it. A stale record is still used -
# only to WIDEN, which its own rules allow.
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

# row<TAB>why for every row selected whatever the diff is: every row when the record is unusable, a row file that
# changed since the record's tree, and a runnable row with no line in the record.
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
  # ROW FILES THAT MOVED: the inventory is the OWNER's (wa_fast_row_candidates), and the diff is asked without a
  # glob over scripts/test-* - this file must not carry a second idea of which files are rows.
  local changed row candidates
  changed=$(git diff --name-only "$tree" HEAD 2>/dev/null || true)
  candidates=$(wa_fast_row_candidates 2>/dev/null || true)
  for row in $changed; do
    [ -n "$candidates" ] || break
    grep -qxF -- "$row" <<< "$candidates" || continue
    printf '%s\tthe record is older than this row file (tree %s), so it reads everything\n' "$row" "${tree:0:12}"
  done
  local recorded
  recorded=$(wa_recorded_rows_file | cut -f1 | sort -u)
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    grep -qxF -- "$row" <<< "$recorded" && continue
    printf '%s\tno record line for this row, so it reads everything\n' "$row"
  done < <(wa_recorded_all_rows)
}

# THE RECORD'S OWN INPUTS: a diff that changes the record, its reader or its generator changes what every
# selection can prove, so the whole suite runs (Fable 02/12, amend 2). The generator lives in the mission dir,
# but a branch that carries it in the tree is named too.
wa_recorded_owner_paths() {
  printf '%s\n' records/rows.tsv scripts/lib/recorded-readers.sh recorder/make-records.mjs
}

# Prints the changed path and returns 0 when one of them is the record, its reader or its generator.
wa_recorded_touches_itself() {
  local p owner
  owner=$(wa_recorded_owner_paths)
  for p in "$@"; do
    if grep -qxF -- "${p#./}" <<< "$owner"; then printf '%s' "$p"; return 0; fi
  done
  return 1
}

# The changed paths NO record line mentions: not an input of any row and not under a directory any row listed.
# A new or renamed file is exactly this (Fable 02/12, amend 3). Returns 4 when the record cannot be consulted.
wa_recorded_unknown_paths() {
  local f; f=$(wa_recorded_file)
  [ $# -gt 0 ] && [ -f "$f" ] || return 0
  [ -r "$f" ] || return 4
  wa_recorded_usable || return 0
  local p known
  for p in "$@"; do
    known=$(WA_RECORD_PATHS="$p" awk -F'\t' '
      BEGIN { want = ENVIRON["WA_RECORD_PATHS"] }
      /^#/ { next }
      NF < 4 { next }
      {
        n_in = split($3, ins, " "); n_dir = split($4, dirs, " ")
        for (i = 1; i <= n_in; i++) if (ins[i] == want) { print "yes"; exit }
        for (i = 1; i <= n_dir; i++) if (dirs[i] != "" && index(want, dirs[i] "/") == 1) { print "yes"; exit }
      }' "$f" 2>/dev/null) || return 4
    [ -n "$known" ] || printf '%s\n' "$p"
  done
}

# row<TAB>why for every row whose recorded INPUT (not only its own row file) changed since the record's tree.
# Such a row's input set may have GROWN to read a file the record does not know, so it is selected whenever the
# diff touches a path no record line mentions (amend 4). A file A that gains a require of a new file B is the
# fixture: the diff touches only B, and the row that reads A is the one that must run.
wa_recorded_rows_with_changed_inputs() {
  local f; f=$(wa_recorded_file)
  [ -f "$f" ] || return 0
  [ -r "$f" ] || return 4
  wa_recorded_usable || return 0
  local tree; tree=$(wa_recorded_tree)
  local changed
  changed=$(git diff --name-only "$tree" HEAD 2>/dev/null) || return 4
  [ -n "$changed" ] || return 0
  WA_RECORD_CHANGED="$changed" WA_RECORD_TREE="$tree" awk -F'\t' '
    BEGIN {
      n = split(ENVIRON["WA_RECORD_CHANGED"], moved, "\n")
      for (i = 1; i <= n; i++) if (moved[i] != "") M[moved[i]] = 1
      tree = substr(ENVIRON["WA_RECORD_TREE"], 1, 12)
    }
    /^#/ { next }
    NF < 4 { next }
    {
      n_in = split($3, ins, " ")
      for (i = 1; i <= n_in; i++) if (ins[i] in M) { print $1 "\tits recorded input " ins[i] " changed since the record (tree " tree "), so its reads may have grown"; break }
    }' "$f" | sort -u
}

# <row>\treads|lists\t<key>, one line per hit. A path under a directory a row LISTED is a hit for that row.
# Returns 4 when the record exists but cannot be consulted (the caller must fail closed).
wa_recorded_readers() {
  local f; f=$(wa_recorded_file)
  [ $# -gt 0 ] || return 0
  [ -f "$f" ] || return 0
  [ -r "$f" ] || return 4
  wa_recorded_usable || return 0
  # A LISTING CHANGES ONLY BY NAME (fresh-records 15/12). A row that LISTED a directory saw the names in it; what it
  # READ is in its inputs, by content. So an edit to a file that was there at the record's tree and is still there
  # leaves every listing the same, and selects nobody through one: measured 15/12, 44 of the 59 rows an edit to one
  # test file selected came in as "its record lists scripts/". A path added or removed since the record still does.
  local rec_tree named p
  rec_tree=$(wa_recorded_tree); named=''
  for p in "$@"; do
    if [ -n "$rec_tree" ] && git cat-file -e "$rec_tree:$p" 2>/dev/null && [ -e "$p" ]; then continue; fi
    named="$named $p"
  done
  WA_RECORD_PATHS="$*" WA_RECORD_NAMED="$named" awk -F'\t' '
    BEGIN { n = split(ENVIRON["WA_RECORD_PATHS"], want, " "); for (i = 1; i <= n; i++) if (want[i] != "") want_path[want[i]] = 1
            m = split(ENVIRON["WA_RECORD_NAMED"], nm, " "); for (i = 1; i <= m; i++) if (nm[i] != "") named[nm[i]] = 1 }
    /^#/ { next }
    NF < 4 { next }
    {
      row = $1; n_in = split($3, ins, " "); n_dir = split($4, dirs, " ")
      hit = 0
      for (p in want_path) {
        for (i = 1; i <= n_in; i++) if (ins[i] == p) { print row "\treads\t" p; hit = 1; break }
        if (hit) continue
        if (!(p in named)) continue
        for (i = 1; i <= n_dir; i++) {
          if (dirs[i] == "") continue
          if (index(p, dirs[i] "/") == 1) { print row "\tlists\t" dirs[i] "/"; break }
        }
      }
    }' "$f" | sort -u || return 4
}

# wa_recorded_widen <selected-rows-file> <path>... -> the hits whose row is not in <selected>:
#   add\trow\t<how key>      the row is added to the selection
#   skip\trow\t<why>\t<key>  a reader this fast path cannot run, named and not added
wa_recorded_widen() {
  local selected=$1; shift
  local hits row how key
  hits=$(wa_recorded_readers "$@") || return $?
  [ -n "$hits" ] || return 0
  local excluded candidates
  # THE OWNER ANSWERS, NEVER A SECOND COPY (scripts/test-fast-rows.sh: "a second copy of the row inventory lives
  # in ..."): wa_fast_row_skips reads scripts/fast-path.exclude, wa_fast_row_candidates reads the inventory, and
  # this file asks both instead of parsing either.
  excluded=$(wa_fast_row_skips 2>/dev/null | cut -f1)
  candidates=$(wa_fast_row_candidates 2>/dev/null || true)
  # A WIDE MODULE'S READERS RUN BESIDE THE TRAIN (Law 14, 15/12). lua/core/path_guard.lua is read by 539 rows,
  # paths.lua by 500: an edit to one was the whole suite in every proof, though almost none of those rows is ABOUT
  # it - they load it at start. A path more than WA_WIDE_READERS (default 120) rows read is a wide module: the proof
  # runs the rows that name it (test-path-guard*.lua for path_guard.lua) and every check; the rest run in main-health
  # on the landed commit, where a red is confirmed alone, bisected and reverted (scripts/factory-health.sh - it
  # reverted e22c1d764 on 15/12). One `wide` line per such path says how many were left to health.
  local wide_at="${WA_WIDE_READERS:-120}" wide_keys
  wide_keys=$(printf '%s\n' "$hits" | awk -F'\t' -v at="$wide_at" '$3 != "" { n[$3]++ } END { for (k in n) if (n[k] > at) print k "\t" n[k] }')
  if [ -n "$wide_keys" ]; then
    local wk wn stem kept
    while IFS="$(printf '\t')" read -r wk wn; do
      [ -n "$wk" ] || continue
      stem=$(basename -- "$wk"); stem=${stem%.*}; stem=$(printf '%s' "$stem" | tr '_' '-')
      kept=$(printf '%s\n' "$hits" | awk -F'\t' -v k="$wk" -v s="test-$stem" '$3 == k { n = $1; sub(/.*\//, "", n); if (index(n, s) == 1) print }')
      hits=$(printf '%s\n' "$hits" | awk -F'\t' -v k="$wk" '$3 != k')
      [ -n "$kept" ] && hits=$(printf '%s\n%s\n' "$hits" "$kept")
      printf 'wide\t%s\t%s row(s) read it: the ones named for it run here, the rest in main-health beside the train (Law 14)\n' "$wk" "$wn"
    done <<< "$wide_keys"
  fi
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

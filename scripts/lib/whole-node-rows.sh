#!/usr/bin/env bash
# WHOLE-NODE ROWS BY WHAT THEY LOAD (factory-steps-1-3 item C2, 09/12).
#
# A PTY row drives a whole node, so the module map puts it on every module the node binary carries, and every Lua
# change ran all 28 of them. A passing check keeps the Lua files its node really loaded:
# <git common dir>/wa-factory/loaded/<check>.txt, '# tree <sha>' then one tree-relative path per line, written by
# scripts/fast.sh from the dofile bootstrap (WA_LOADED_SOURCES_OUT). The rows this applies to are listed, by check
# name, in factory/whole-node-rows.txt.
#
# THE RULE, and why it is safe: a whole-node row is left out ONLY when
#   * every changed path is a Lua file under lua/ (nothing compiled, no script, no row file, no data), and
#   * its loaded list exists and was measured on an ancestor of the base, and
#   * none of the changed files is in that list.
# For a node to start loading a new file, a file it already loads has to change - and that file is in the list. So a
# Lua-only change drops only rows whose node did not read any changed file. Anything else keeps the row.
#
#   wa_whole_node_filter <rows-file> <base-ref> <changed path>...   -> the rows to keep, one per line, on stdout;
#                                                                     one '# engine selection: ...' line per row
#                                                                     left out, on stderr
# Env: WA_WHOLE_NODE_ROWS (default factory/whole-node-rows.txt), WA_LOADED_DIR (default <git common dir>/wa-factory/loaded).
wa_whole_node_filter() {
  local rows_file="${1:?rows file}" base="${2:?base}"; shift 2
  local wn_file="${WA_WHOLE_NODE_ROWS:-factory/whole-node-rows.txt}"
  local dir="${WA_LOADED_DIR:-$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/wa-factory/loaded}"
  local lua_only=1 p row list tree
  [ "$#" -gt 0 ] || lua_only=0
  # A Lua test row (scripts/test-*.lua) counts as Lua too: a feature ships its Lua with its row, and a whole-node
  # node that dofiles a row file has it in its loaded list, so the list check below keeps that row. The drivers of
  # the whole-node rows are .mjs/.py/.sh files, never matched here, so a changed driver keeps every row.
  for p in "$@"; do case "$p" in lua/*.lua|scripts/test-*.lua) ;; *) lua_only=0 ;; esac; done
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    if [ "$lua_only" = 1 ] && [ -f "$wn_file" ] && grep -qxF -- "$row" "$wn_file" 2>/dev/null; then
      list="$dir/$row.txt"
      tree=$(sed -n 's/^# tree //p' "$list" 2>/dev/null | head -1)
      if [ -n "$tree" ] && git merge-base --is-ancestor "$tree" "$base" 2>/dev/null \
         && ! printf '%s\n' "$@" | grep -qxF -f <(grep -v '^#' "$list") 2>/dev/null; then
        printf '# engine selection: %s left out: its node loads none of the changed Lua files (%s)\n' "$row" "$list" >&2
        continue
      fi
    fi
    printf '%s\n' "$row"
  done < "$rows_file"
}

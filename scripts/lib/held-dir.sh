# shellcheck shell=bash
# A DIRECTORY ANOTHER PROCESS HOLDS IS NEVER DELETED (factory-boring item 24, 13/12): an install's build dir vanished
# mid-build. The shell side of rust/wa-disk's `held_by` (which `wa clean` uses): deploy.sh asks this before it
# removes a tree it would rebuild.
#
#   wa_dir_held <dir>   -> exit 0 and print "<pid> <path>" for the first other process whose working directory or
#                          an open file is <dir> or under it; exit 1 when none is (or /proc cannot tell: not Linux).
#
# One `find` over /proc/<pid>/cwd and /proc/<pid>/fd/* (-lname, no symlink is followed): a bash loop of readlinks
# took ~4 s per question on a desktop with thousands of open files.
wa_dir_held() {
  local dir="${1%/}" hit pid target
  [ -n "$dir" ] && [ -d /proc/self/fd ] || return 1
  while IFS= read -r hit; do
    pid="${hit#/proc/}"; pid="${pid%%/*}"
    [ "$pid" = "$$" ] && continue
    [ "$pid" = "${BASHPID:-$$}" ] && continue
    target="$(readlink "$hit" 2>/dev/null)" || continue
    printf '%s %s\n' "$pid" "$target"
    return 0
  done < <(find /proc/[0-9]*/cwd /proc/[0-9]*/fd/ -maxdepth 1 \( -lname "$dir" -o -lname "$dir/*" \) 2>/dev/null)
  return 1
}

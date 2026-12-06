#!/usr/bin/env bash
# A ROW RUNS THE TOOL THAT IS INSTALLED, NEVER THE ONE A SHIM WOULD FETCH (06/12).
#
# MEASURED 06/12 on this node: main was judged red for a night - deploy-bound, health-end-to-end and
# test-accept-two-process.lua, "red twice alone" - and no release could be cut, with nothing wrong in the
# tree. The system's tool config asks for node "latest"; node 26.14.0 was published; and a row that starts
# `node` under its scratch HOME reached the version manager's shim, which answered by DOWNLOADING 26.14.0
# ("mise ... node@26.14.0 downloading 11.5/63.9 MB") instead of running the installed 26.13.1 - so the row's
# stub never came up. The prover did not see it: an interactive shell has the real install first on PATH,
# while the lane's unit (and so the health run beside every landing) has only the shims. Same tree, two
# environments, two verdicts.
#
# The rule: the run resolves the tool ONCE, under the real HOME, to the directory of the real executable,
# and puts that directory first on PATH. Every row - whatever HOME it invents - then runs that file. A shim
# can no longer turn "a new upstream version exists" into a red row, and prove and health run the same node.
#
#   . scripts/lib/tool-pin.sh
#   wa_tool_pin node        # exports PATH; sets WA_TOOL_PIN_LINE to one sentence saying what happened
#
# It never installs and never fails the run: a tool it cannot resolve is left as it was, and the line says so.

# Is this path a version manager's shim (a launcher that decides the version at run time)?
wa_tool_pin_is_shim() {
  case "$1" in
    */mise/shims/*|*/asdf/shims/*|*/.asdf/shims/*|*/.local/share/mise/command-wrappers/*) return 0 ;;
  esac
  return 1
}

# The newest version already installed under the manager's own directory, as the path of the executable.
wa_tool_pin_installed() {
  local tool="$1" root candidate best=''
  for root in "${MISE_DATA_DIR:-}" "${XDG_DATA_HOME:-$HOME/.local/share}/mise" "$HOME/.asdf"; do
    [ -n "$root" ] && [ -d "$root/installs/$tool" ] || continue
    # A real version directory, newest by version order; `latest` and the other aliases are symlinks.
    while IFS= read -r candidate; do
      [ -x "$root/installs/$tool/$candidate/bin/$tool" ] && [ ! -L "$root/installs/$tool/$candidate" ] \
        && best="$root/installs/$tool/$candidate/bin/$tool"
    done < <(ls -1 "$root/installs/$tool" 2>/dev/null | sort -V)
    [ -n "$best" ] && { printf '%s\n' "$best"; return 0; }
  done
  return 1
}

wa_tool_pin() {
  local tool="$1" found real='' dir
  WA_TOOL_PIN_LINE="$tool: not on PATH, nothing pinned"
  found=$(command -v "$tool" 2>/dev/null) || return 0
  if ! wa_tool_pin_is_shim "$found"; then
    WA_TOOL_PIN_LINE="$tool: $found is the executable itself, nothing to pin"
    return 0
  fi
  # Installed first: asking the manager can itself be the download this exists to prevent.
  real=$(wa_tool_pin_installed "$tool") || real=''
  if [ -z "$real" ] && command -v mise >/dev/null 2>&1; then
    real=$(MISE_OFFLINE=1 timeout 10 mise which "$tool" 2>/dev/null) || real=''
    [ -x "$real" ] && ! wa_tool_pin_is_shim "$real" || real=''
  fi
  if [ -z "$real" ]; then
    WA_TOOL_PIN_LINE="$tool: $found is a shim and no installed version was found - NOT pinned, a row under a scratch HOME may make it download one"
    return 0
  fi
  dir=$(dirname "$real")
  case ":$PATH:" in "$dir:"*) ;; *) PATH="$dir:$PATH"; export PATH ;; esac
  WA_TOOL_PIN_LINE="$tool: pinned to $real (a shim was first on PATH; every row now runs this file, whatever HOME it sets)"
  return 0
}

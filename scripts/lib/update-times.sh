#!/usr/bin/env bash
# WHERE AN UPDATE'S SECONDS WENT, FOR THE ONE RESULT LINE (C3, Fable 03/12).
#
# `wa update` and /update end on ONE line - "updated from v0.1.3 (..) to v0.1.4 (..) in 1:23, of which 0:40 waiting
# for a running turn" - counted from the person's command to the node ANSWERING on the new build. Two of those
# facts are only known inside scripts/upgrade.sh: how long it waited for the node to be idle (a running turn), and
# the moment the new build answered its health check. Before this file neither was kept: deploy-state.json keeps
# only the latest phase, upgrade-wait.log is keyed by no request, and deploy.sh's `installing` phase covers the
# wait, the swap and the verify as one number.
#
# The facts go in <install>/upgrade-times.txt (key=value, one per line), which scripts/deploy.sh clears before it
# runs upgrade.sh and folds into deploy-result.json (and the request's own deploy-protocol/<id>/result.json) when it
# writes the result. A reader (lua/core/update_result.lua) reads the RESULT, never this file.
# Pinned by scripts/test-update-times.sh.

wa_update_times_file() { printf '%s/upgrade-times.txt' "${1:-.}"; }

# Before upgrade.sh runs: a number from the previous deploy must never be read as this one's.
wa_update_times_reset() { # <install dir>
  rm -f "$(wa_update_times_file "$1")" 2>/dev/null || true
}

# upgrade.sh, when the wait for idle ends (whatever ended it): the whole seconds it waited.
wa_update_times_idle() { # <install dir> <seconds>
  case "${2:-}" in ''|*[!0-9]*) return 1 ;; esac
  printf 'idle_wait_s=%s\n' "$2" >> "$(wa_update_times_file "$1")" 2>/dev/null || true
}

# upgrade.sh, the moment the new build answered its health check with the pid that was started.
wa_update_times_healthy() { # <install dir> [epoch]
  printf 'healthy_epoch=%s\n' "${2:-$(date +%s)}" >> "$(wa_update_times_file "$1")" 2>/dev/null || true
}

# deploy.sh's write_result: the JSON members to add, each a whole number or null - never a number this
# script invented. at_epoch is the moment the result is written (the `at` field in seconds).
wa_update_times_json() { # <install dir>
  local file idle="" healthy=""
  file="$(wa_update_times_file "$1")"
  if [ -f "$file" ]; then
    idle="$(sed -n 's/^idle_wait_s=//p' "$file" | tail -1)"
    healthy="$(sed -n 's/^healthy_epoch=//p' "$file" | tail -1)"
  fi
  case "$idle" in ''|*[!0-9]*) idle=null ;; esac
  case "$healthy" in ''|*[!0-9]*) healthy=null ;; esac
  printf '"at_epoch":%s,"idle_wait_s":%s,"healthy_epoch":%s' "$(date +%s)" "$idle" "$healthy"
}

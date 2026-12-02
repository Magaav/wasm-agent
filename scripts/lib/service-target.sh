#!/usr/bin/env bash
# One machine, one answer to "where does the deployed node live".
#
# Sourced, never executed, and side-effect free: it defines functions only, so a caller that sets `-e` is
# not disturbed and nothing runs just because this file was read.
#
# Why it exists. On 2026-09-29 a cloud node looped 61,117 times. The systemd unit ran
# `/home/ubuntu/.local/share/wasm-agent/wa` - a ten-day-old install - while the deploy, and the process
# actually serving, were at `/home/ubuntu/.local/bin/wa`. The unit's process started, failed to bind
# (`Address already in use (os error 98)`), exited 0, and systemd restarted it three seconds later,
# forever; the deploy in the meantime reported success. Nothing was broken in either script: there were
# simply *two* answers to "where does the node live" - `deploy.sh` defaulted to `~/.local/share/wasm-agent`,
# `upgrade.sh` defaults to `~/.local/bin` on Linux, and the unit named a third of its own - and no one was
# asked which one the machine runs.
#
# So this file holds the one expression for that question, and it answers with what the machine *does*,
# in this order:
#
#   1. `WA_INSTALL_DIR`, when the caller has said where - an override, not a discovery (see below);
#   2. the service definition's `ExecStart`: the binary the service actually executes. On Linux that is
#      systemd's own effective value (`systemctl show -p ExecStart`), which is the only thing that knows
#      about drop-ins, and the unit file plus its `.d/*.conf` when systemd cannot be asked;
#   3. the node process holding the node's port: on a machine with no unit (Windows runs the node as a
#      detached child, not a service) the running process is the only witness that exists;
#   4. the historical default, unchanged, for a first install on a machine that has neither.
#
# Steps 2 and 3 are *claims the machine makes*, and `wa_service_install_dir` hands them to the caller with
# the sentence that says where the answer came from, so a refusal can name both paths and their source
# instead of saying "mismatch". `wa_install_target` is the target for a deploy; a caller that passed
# `WA_INSTALL_DIR` and gets back a different `wa_service_install_dir` has a disagreement to refuse, not to
# resolve on the operator's behalf.
#
# Every probe is read-only. Nothing here writes, starts, stops or deploys anything.

# --- the node's port ---------------------------------------------------------------------------
# ONE ANSWER TO "WHICH PORT IS THE NODE" (25/11). The node itself reads `WASM_AGENT_PORT`
# (rust/wa-sentinel/src/main.rs; scripts/lib/sentinel-unit.sh writes it into the service), while these scripts
# have always read `WA_PORT`. A runner that exports only the node's spelling therefore pointed a scratch deploy
# at the LIVE node on 8799 - two names for one fact, and the one the machine listens on was not the one read
# here. Both spellings are honoured and the node's own is the fallback: a caller that names neither gets the
# historical default.
wa_node_port() { printf '%s' "${WA_PORT:-${WASM_AGENT_PORT:-8799}}"; }

# The node's second port, the one its UI and stream calls answer on. Named explicitly by either spelling it is
# used as given; otherwise it follows the node port, which is the pairing every launcher in this tree writes.
wa_node_client_port() {
  if [ -n "${WA_CLIENT_PORT:-}" ]; then printf '%s' "$WA_CLIENT_PORT"; return 0; fi
  if [ -n "${WASM_AGENT_CLIENT_PORT:-}" ]; then printf '%s' "$WASM_AGENT_CLIENT_PORT"; return 0; fi
  printf '%s' "$(( $(wa_node_port) + 1 ))"
}

# --- the node's own directories ----------------------------------------------------------------
# `WASM_AGENT_HOME` is the *home*, and the config lives under it - this is what the node itself uses
# (rust/wa-host/src/main.rs resolve_home, lua/core/paths.lua paths.config()). `upgrade.sh` reads the same
# variable as if it were the config directory itself (the former `HOME_DIR="${WASM_AGENT_HOME:-$HOME/.wasm-agent}"`),
# which is the other half of this class: two expressions, one place. This function is the one expression.
wa_home_dir() {
  if [ -n "${WASM_AGENT_HOME:-}" ]; then printf '%s' "$WASM_AGENT_HOME"; return 0; fi
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) if [ -n "${USERPROFILE:-}" ]; then wa_posix_path "$USERPROFILE"; return 0; fi ;;
  esac
  printf '%s' "${HOME:-.}"
}

wa_config_dir() { printf '%s/.wasm-agent' "$(wa_home_dir)"; }

# A native path (`C:\Users\x`) and a shell path (`/c/Users/x`) are the same directory and different strings,
# which is exactly how a string comparison of two paths becomes a false verdict. Everything this file returns
# is in the shell's own form.
wa_posix_path() {
  local value="$1"
  case "$value" in
    [A-Za-z]:[\\/]*|*\\*)
      if command -v cygpath >/dev/null 2>&1; then cygpath -u "$value" 2>/dev/null || printf '%s' "$value"; return 0; fi ;;
  esac
  printf '%s' "$value"
}

# Same directory? A trailing slash, a `..`, a symlinked directory or a native-vs-POSIX spelling are not
# disagreements, and `pwd -P` is the only cheap way to say so.
wa_same_dir() {
  local a b
  a="$(wa_posix_path "$1")"; b="$(wa_posix_path "$2")"
  a="${a%/}"; b="${b%/}"
  if [ -d "$a" ] && [ -d "$b" ]; then
    a="$(cd "$a" 2>/dev/null && pwd -P)" || true
    b="$(cd "$b" 2>/dev/null && pwd -P)" || true
  fi
  [ "$a" = "$b" ]
}

# --- the service definition ---------------------------------------------------------------------
wa_service_unit() { printf '%s' "${1:-${WA_SERVICE_UNIT:-wa-serve.service}}"; }

# Where the unit lives on this machine, or empty. `WA_SERVICE_UNIT_FILE` is the seam a fixture uses (and an
# operator on a machine whose units live somewhere else): one file, read the same way as a real one.
wa_service_unit_file() {
  local unit file
  if [ -n "${WA_SERVICE_UNIT_FILE:-}" ]; then printf '%s' "$WA_SERVICE_UNIT_FILE"; return 0; fi
  unit="$(wa_service_unit "${1:-}")"
  case "$unit" in /*) [ -f "$unit" ] && printf '%s' "$unit"; return 0 ;; esac
  for file in /etc/systemd/system /run/systemd/system /usr/local/lib/systemd/system \
              /lib/systemd/system /usr/lib/systemd/system; do
    if [ -f "$file/$unit" ]; then printf '%s' "$file/$unit"; return 0; fi
  done
  printf ''
}

# The effective `ExecStart`, drop-ins applied, from a unit file.
#
# systemd's rule: an empty assignment resets the list, and a later one replaces what came before. So the last
# non-empty assignment wins - which is what an operator who wrote `ExecStart=` then `ExecStart=/new/path`
# meant, and what a drop-in that only appends would still be read as. Where systemd itself can be asked,
# `wa_service_exec_start` asks it instead and this parser is only the fallback.
wa_service_exec_line() {
  local file="$1" line="" drop value
  [ -f "$file" ] || { printf ''; return 0; }
  line="$(sed -n 's/^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*//p' "$file" 2>/dev/null | tail -1)"
  for drop in "$file".d/*.conf; do
    [ -f "$drop" ] || continue
    if grep -qE '^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*$' "$drop" 2>/dev/null; then line=""; fi
    value="$(sed -n 's/^[[:space:]]*ExecStart[[:space:]]*=[[:space:]]*//p' "$drop" 2>/dev/null | tail -1)"
    [ -n "$value" ] && line="$value"
  done
  printf '%s' "$line"
}

wa_service_exec_start() {
  local unit value file scope
  if [ -n "${WA_SERVICE_UNIT_FILE:-}" ]; then wa_service_exec_line "${WA_SERVICE_UNIT_FILE}"; return 0; fi
  unit="$(wa_service_unit "${1:-}")"
  # THE SYSTEMCTL A ROW GAVE THIS RUN (25/11). `WA_SENTINEL_UNIT_SYSTEMCTL` is the variable every other
  # caller in this tree honours (scripts/lib/sentinel-unit.sh, scripts/lib/install-isolation.sh), and this
  # probe was the one door that ignored it - so a scratch deploy asked the LIVE systemctl about the LIVE unit
  # and read the operator's install as its own. A plain `systemctl` here is the operator's service.
  local systemctl_bin="${WA_SENTINEL_UNIT_SYSTEMCTL:-systemctl}"
  # ...and in the scope the unit lives in (02/12): a bare `systemctl show` cannot see a `systemd --user` unit,
  # which is what this laptop's node is, so the question went unanswered on the machine that needed it.
  if command -v "$systemctl_bin" >/dev/null 2>&1 && scope="$(wa_service_scope "$unit")"; then
    # systemd's own answer, drop-ins and all: `{ path=/home/ubuntu/.local/bin/wa ; argv[]=... ; ... }`.
    if [ -n "$scope" ]; then
      value="$("$systemctl_bin" --user show "$unit" -p ExecStart --value 2>/dev/null | tr -d '\r')"
    else
      value="$("$systemctl_bin" show "$unit" -p ExecStart --value 2>/dev/null | tr -d '\r')"
    fi
    case "$value" in *path=*) printf '%s' "$value"; return 0 ;; esac
  fi
  file="$(wa_service_unit_file "$unit")"
  [ -n "$file" ] && wa_service_exec_line "$file"
}

# The binary out of an ExecStart line, whether it is a systemd property dump or a plain command line.
#
# One rule for both shapes: turning `=` and brackets into spaces makes the tokens uniform, and the first
# absolute path that is not an interpreter is the binary. Flags, `path=`, `argv[]=` and relative tokens are
# skipped rather than guessed at; a line with nothing absolute in it returns empty on purpose, because a
# check that invents a directory is worse than one that says it cannot tell. `bash -lc '/opt/wa serve'` is
# read as /opt/wa, which is what it runs.
wa_exec_binary() {
  local line="$1" token bin=""
  for token in $(printf '%s' "$line" | tr '[]=' '   ' | tr '\042\047\015' ' '); do
    case "$token" in /*|[A-Za-z]:[\\/]*) ;; *) continue ;; esac
    case "${token##*/}" in
      env|nice|nohup|setsid|stdbuf|sh|bash|dash|zsh|python|python3) continue ;;
    esac
    bin="$token"
    break
  done
  printf '%s' "$bin"
}

# THE SCOPE A UNIT LIVES IN (02/12). `systemctl show` without a scope cannot see a `systemd --user` unit,
# and this machine's node is one: on avell the system manager answered an empty FragmentPath, MainPID=0 and
# no ExecStart for `wa-serve.service` while the user manager named pid 1133 and the binary. Asking only the
# system manager is how "which pid is the node" answered "nothing" on the very node that had a node.
#
# Prints "--user" or "" (the system manager) and returns 0 when a manager knows the unit; returns 1 when
# neither does. A fixture that has already answered the question with WA_SERVICE_UNIT_FILE or WA_SERVICE_PID
# is never asked of the host's own managers - the verify-install fixture on this laptop asked the real user
# unit for its MainPID before this seam existed.
wa_service_scope() {
  local unit="${1:-$(wa_service_unit)}" systemctl_bin scope
  if [ -n "${WA_SERVICE_SCOPE:-}" ]; then printf '%s' "$WA_SERVICE_SCOPE"; return 0; fi
  case "${WA_SERVICE_UNIT_FILE:-}${WA_SERVICE_PID:-}" in ?*) return 1 ;; esac
  systemctl_bin="${WA_SENTINEL_UNIT_SYSTEMCTL:-systemctl}"
  command -v "$systemctl_bin" >/dev/null 2>&1 || return 1
  # The user manager first: a unit that a desktop session owns is the shape this rule was measured on.
  for scope in --user ''; do
    if [ -n "$scope" ] && ! "$systemctl_bin" --user show-environment >/dev/null 2>&1; then continue; fi
    if [ -n "$scope" ]; then
      [ "$("$systemctl_bin" --user show "$unit" -p LoadState --value 2>/dev/null | tr -d '\r')" = loaded ] || continue
    else
      [ "$("$systemctl_bin" show "$unit" -p LoadState --value 2>/dev/null | tr -d '\r')" = loaded ] || continue
    fi
    printf '%s' "$scope"
    return 0
  done
  return 1
}

# The pid systemd says the unit is running, empty when it is not (0 means "not running"), asked in the scope
# the unit lives in.
wa_service_pid() {
  local unit value scope
  if [ -n "${WA_SERVICE_PID:-}" ]; then case "$WA_SERVICE_PID" in 0) ;; *) printf '%s' "$WA_SERVICE_PID" ;; esac; return 0; fi
  # The same one variable as the ExecStart probe above: a row's systemctl answers both questions or neither.
  local systemctl_bin="${WA_SENTINEL_UNIT_SYSTEMCTL:-systemctl}"
  command -v "$systemctl_bin" >/dev/null 2>&1 || return 0
  unit="$(wa_service_unit "${1:-}")"
  scope="$(wa_service_scope "$unit")" || return 0
  if [ -n "$scope" ]; then
    value="$("$systemctl_bin" --user show "$unit" -p MainPID --value 2>/dev/null | tr -d '\r')"
  else
    value="$("$systemctl_bin" show "$unit" -p MainPID --value 2>/dev/null | tr -d '\r')"
  fi
  case "$value" in ''|0) printf '' ;; *) printf '%s' "$value" ;; esac
}

# --- which pid is the node: ONE ANSWER (02/12, Fable) -------------------------------------------
#
# When a systemd unit runs the node, systemd's MainPID *is* the node: the unit owns the process, and a
# `serve.pid` beside a unit is a second copy of that fact, which goes stale the moment systemd restarts the
# node without a script watching. MEASURED on avell (02/12): the file named 2335382 - the pid the upgrade of
# 01/12 11:24 had restarted the unit onto - while the unit's MainPID was 1133, started by systemd at the next
# boot with nothing to rewrite the file. The node was fine; the RECORD was stale.
#
# So the answer is asked in this order, and nothing else answers:
#   1. the unit, in the scope the unit lives in (wa_service_scope: the user manager first, then the system
#      manager - never a bare `systemctl`). A source of `unit` means the pid file was NOT read: no caller of
#      this function reads it, and no caller may read it on its own.
#   2. without a unit, the install's serve.pid counts only when it names the process holding the node's port.
#      A file that names anything else is a stale copy, and it is SAID (WA_NODE_PID_CLAIM), never trusted:
#      the port holder is the answer, with the disagreement in the sentence.
#   3. with no unit and nothing listening, the file is all there is and the claim says so.
#
# Callers use wa_read_node_pid (fill WA_NODE_PID / WA_NODE_PID_SOURCE / WA_NODE_PID_CLAIM / WA_NODE_UNIT in
# their own shell) or wa_node_pid for the pid alone.
wa_read_node_pid() { # [unit] -> WA_NODE_PID, WA_NODE_PID_SOURCE (unit|file|port|none), WA_NODE_PID_CLAIM, WA_NODE_UNIT
  local unit="${1:-}" pid holder install serve recorded port scope
  WA_NODE_PID=""; WA_NODE_PID_SOURCE=none; WA_NODE_PID_CLAIM=""; WA_NODE_UNIT=""
  port="$(wa_node_port)"
  unit="$(wa_service_unit "$unit")"
  # 1. A unit that runs the node owns its pid, and the file is not read. WA_SERVICE_PID is a fixture answer to
  #    the same question, so a row states the machine without running a unit manager.
  pid="$(wa_service_pid "$unit")"
  if [ -n "$pid" ]; then
    WA_NODE_PID="$pid"; WA_NODE_PID_SOURCE=unit; WA_NODE_UNIT="$unit"
    WA_NODE_PID_CLAIM="the unit $unit runs the node: MainPID $pid, and no serve.pid is read while a unit owns it"
    return 0
  fi
  # 2. No unit: the file counts only when it names the port holder.
  install="$(wa_install_target)"
  serve="$install/serve.pid"
  recorded="$(tr -d '[:space:]' < "$serve" 2>/dev/null)"
  holder="$(wa_port_pid "$port")"
  if [ -n "$holder" ] && [ -n "$recorded" ] && [ "$recorded" = "$holder" ]; then
    WA_NODE_PID="$recorded"; WA_NODE_PID_SOURCE=file
    WA_NODE_PID_CLAIM="serve.pid $serve names $recorded, which is the process on :$port"
    return 0
  fi
  if [ -n "$holder" ]; then
    WA_NODE_PID="$holder"; WA_NODE_PID_SOURCE=port
    WA_NODE_PID_CLAIM="no unit runs this node: :$port is held by pid $holder${recorded:+, and serve.pid $serve names $recorded, which is not that process - the file is stale and is not trusted}"
    return 0
  fi
  # 3. Nothing is listening: the file is a record of a pid, said as such.
  if [ -n "$recorded" ]; then
    WA_NODE_PID="$recorded"; WA_NODE_PID_SOURCE=file
    WA_NODE_PID_CLAIM="nothing listens on :$port; serve.pid $serve names $recorded, and that is said, not trusted"
    return 0
  fi
  WA_NODE_PID_CLAIM="nothing names the node: no unit runs it, serve.pid $serve does not exist, and nothing listens on :$port"
}

# The pid alone, for a caller that wants no sentence.
wa_node_pid() { wa_read_node_pid "${1:-}"; printf '%s' "$WA_NODE_PID"; }

# --- the running node --------------------------------------------------------------------------
# CAN THIS MACHINE BE ASKED WHO HOLDS A PORT AT ALL? `wa_port_pid` answers from `ss`, from `netstat`, or from
# the kernel's /proc - and any of the three can be missing: a slim image ships no `ss`, a container no
# `netstat`, a host without procfs no /proc. An empty pid is then ambiguous, because "nothing is listening" and
# "nothing here can say" are the same empty string, and a caller that reads the second as the first reports a
# healthy node as broken. That is lesson les-f74ed81fd1cd exactly: with `ss` off the PATH, verify-install called
# a healthy install FAILED. This is that distinction as one function - the name of the probe that can answer,
# or empty when none can.
wa_port_probe() {
  if command -v ss >/dev/null 2>&1; then printf 'ss'; return 0; fi
  if command -v netstat >/dev/null 2>&1; then printf 'netstat'; return 0; fi
  if [ -d "${WA_PROC_ROOT:-/proc}/net" ]; then printf 'proc'; return 0; fi
  printf ''
}

# The pid listening on a TCP port, empty when nothing is or when this machine cannot be asked. `ss` first
# because it names the pid directly; `netstat -ano` on Windows, matching the *local* address only; and
# `/proc` last, because a container image often carries none of the tools and answered "nothing is
# listening" about a node that was.
#
# That empty answer was not inert. On 2026-10-28 this node's own deploy read it as "the restart will be
# the only node on :8799", installed over the running binary, started a second node that could not bind
# the port, read health from the *old* process, and rolled back claiming the new build "did not come up" -
# while leaving the live pid unrecorded in serve.pid. The tools were simply absent from the image
# (`ss`, `lsof`, `netstat` and `fuser` all missing), and the kernel had the answer in /proc the whole time.
#
# `/proc/net/tcp{,6}` names the listening socket by inode; the inode is then matched against every
# process's open descriptors. `WA_PROC_ROOT` is the same seam `wa_pid_image` uses, so a fixture tree can
# answer without a real listener. Nothing here needs a program that a minimal image may not ship.
wa_port_pid() {
  local port="$1" pid="" root="${WA_PROC_ROOT:-/proc}" hex inodes inode fd target found
  if command -v ss >/dev/null 2>&1; then
    pid="$(ss -ltnp 2>/dev/null | awk -v p=":$port" '$4 ~ p"$" { if (match($0,/pid=[0-9]+/)) { print substr($0,RSTART+4,RLENGTH-4); exit } }')"
  fi
  if [ -z "$pid" ] && command -v netstat >/dev/null 2>&1; then
    pid="$(netstat -ano -p TCP 2>/dev/null | awk -v p=":$port" '$1=="TCP" && $2 ~ p"$" && $4=="LISTENING" { print $5; exit }' | tr -d '\r')"
  fi
  if [ -z "$pid" ] && [ -d "$root/net" ]; then
    # The local port is the second half of the 8-hex-digit address, uppercase and zero padded.
    hex="$(printf '%04X' "$port" 2>/dev/null)"
    if [ -n "$hex" ]; then
      inodes="$(awk -v want="$hex" 'FNR>1 { split($2, addr, ":"); if (addr[2]==want && $4=="0A") print $10 }' \
        "$root/net/tcp" "$root/net/tcp6" 2>/dev/null | sort -u)"
      for inode in $inodes; do
        [ -n "$inode" ] || continue
        for fd in "$root"/*/fd/*; do
          [ -L "$fd" ] || continue
          target="$(readlink "$fd" 2>/dev/null)" || continue
          [ "$target" = "socket:[$inode]" ] || continue
          found="${fd#"$root"/}"
          pid="${found%%/*}"
          printf '%s' "$pid"
          return 0
        done
      done
    fi
  fi
  printf '%s' "$pid"
}

# The executable a pid is running. `/proc` on Linux (a symlink); `WA_PROC_ROOT` is the seam a fixture on a
# machine without /proc points at a synthetic tree, which holds the same three files the kernel does. On
# Windows there is no /proc at all, so the answer comes from PowerShell (or wmic) - a pid nobody can name is
# still worth reporting, and the caller does that.
wa_pid_image() {
  local pid="$1" root="${WA_PROC_ROOT:-/proc}" link
  if [ -n "$pid" ] && [ -e "$root/$pid" ]; then
    if [ -L "$root/$pid/exe" ]; then link="$(readlink "$root/$pid/exe" 2>/dev/null)"
    elif [ -f "$root/$pid/exe" ]; then link="$(tr -d '\r\n' < "$root/$pid/exe" 2>/dev/null)"
    fi
    [ -n "$link" ] && { printf '%s' "$link"; return 0; }
    link="$(tr '\0' ' ' < "$root/$pid/cmdline" 2>/dev/null | awk '{print $1}')"
    [ -n "$link" ] && { printf '%s' "$link"; return 0; }
  fi
  if command -v powershell.exe >/dev/null 2>&1; then
    link="$(powershell.exe -NoProfile -Command "(Get-Process -Id $pid -ErrorAction SilentlyContinue).Path" 2>/dev/null | tr -d '\r\n')"
  fi
  if [ -z "${link:-}" ] && command -v wmic >/dev/null 2>&1; then
    link="$(wmic process where "processid=$pid" get ExecutablePath 2>/dev/null | tr -d '\r' | sed -n '2p' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  fi
  case "${link:-}" in
    /*|[A-Za-z]:[\\/]*) printf '%s' "$link" ;;
    *) printf '' ;;
  esac
}

# The parent pid, for the sentence that names a stray. The `/proc/<pid>/stat` shape is
# `pid (comm) state ppid ...`, and `comm` may contain spaces and parentheses, so the fields are taken from
# after the last ')' rather than by column.
wa_pid_ppid() {
  local pid="$1" root="${WA_PROC_ROOT:-/proc}" rest ppid=""
  if [ -n "$pid" ] && [ -f "$root/$pid/stat" ]; then
    rest="$(cat "$root/$pid/stat" 2>/dev/null)"
    rest="${rest##*)}"
    ppid="$(printf '%s' "$rest" | awk '{print $2}')"
    [ "$ppid" = "0" ] && ppid=""   # pid 1's parent is the kernel; "0" is not a pid to look up
  fi
  if [ -z "$ppid" ] && command -v powershell.exe >/dev/null 2>&1; then
    ppid="$(powershell.exe -NoProfile -Command "(Get-CimInstance Win32_Process -Filter \"ProcessId=$pid\" -ErrorAction SilentlyContinue).ParentProcessId" 2>/dev/null | tr -d '\r\n')"
  fi
  printf '%s' "$ppid"
}

# A one-line description of a pid for a refusal: `pid 644564 (ppid 1, running /home/ubuntu/.local/bin/wa)`.
wa_pid_label() {
  local pid="$1" image ppid
  [ -n "$pid" ] || { printf 'no process'; return 0; }
  image="$(wa_pid_image "$pid")"
  ppid="$(wa_pid_ppid "$pid")"
  printf 'pid %s (ppid %s%s)' "$pid" "${ppid:-unknown}" "${image:+, running $image}"
}

# --- the machine's claim, and the deploy's target -----------------------------------------------
# Prints two lines: the directory the machine says its node lives in, then the sentence that says which
# source answered. Both can be empty, and empty means the machine made no claim this could read - which is
# a fact the caller must report, not an answer it may assume.
#
# Two lines rather than one plus a variable, because a caller captures this in `$(...)` - a subshell - and
# an assignment made in here would not survive it. `wa_read_service_claim` is the reader callers should use;
# it fills WA_SERVICE_DIR and WA_SERVICE_CLAIM in the caller's own shell.
wa_service_install_dir() {
  local unit="$1" line bin dir pid image
  line="$(wa_service_exec_start "$unit")"
  if [ -n "$line" ]; then
    bin="$(wa_exec_binary "$line")"
    if [ -n "$bin" ]; then
      bin="$(wa_posix_path "$bin")"
      dir="${bin%/*}"
      if [ -n "$dir" ] && [ "$dir" != "$bin" ]; then
        printf '%s\n' "$dir"
        printf '%s\n' "the service $(wa_service_unit "$unit") runs $bin"
        return 0
      fi
    fi
  fi
  # No unit this can read. The process holding the node's port is the other statement the machine makes;
  # a witness is only a claim when the path is absolute and its directory is really there. Nothing is printed
  # when there is no witness: `wa_read_service_claim` reads line one as the directory and line two as the
  # sentence that came with it, so an answer and its source are never emitted apart.
  pid="$(wa_port_pid "$(wa_node_port)")"
  [ -n "$pid" ] && image="$(wa_pid_image "$pid")"
  if [ -z "${image:-}" ]; then
    # No node answering (down, or restarting): the supervisor's own lifecycle record still names the binary
    # it runs. Without this a deploy while the node was down fell through to the historical default
    # (~/.local/share/wasm-agent) and would have installed where nothing runs (28/10).
    local record="${WASM_AGENT_HOME:-$(wa_home_dir)}/.wasm-agent/sentinel/node.json"
    image="$(sed -n 's/.*"binary":"\([^"]*\)".*/\1/p' "$record" 2>/dev/null | head -1)"
    [ -n "$image" ] && [ -f "$image" ] || return 0
    dir="${image%/*}"
    [ -d "$dir" ] || return 0
    printf '%s\n' "$dir"
    printf '%s\n' "the sentinel's node record names $image"
    return 0
  fi
  image="$(wa_posix_path "$image")"
  dir="${image%/*}"
  [ -n "$dir" ] && [ "$dir" != "$image" ] && [ -d "$dir" ] || return 0
  printf '%s\n' "$dir"
  printf '%s\n' "the node on port $(wa_node_port) runs $image"
}

# Where a deploy should install. `WA_INSTALL_DIR` when set - the caller has spoken, and whether it disagrees
# with the machine is the caller's check to make - else the machine's claim, else the historical default.
wa_install_target() {
  local claimed
  if [ -n "${WA_INSTALL_DIR:-}" ]; then printf '%s' "$WA_INSTALL_DIR"; return 0; fi
  claimed="$(wa_service_install_dir "${WA_SERVICE_UNIT:-}" | sed -n 1p)"
  if [ -n "$claimed" ]; then printf '%s' "$claimed"; return 0; fi
  wa_default_install_dir
}

# Fills WA_SERVICE_DIR / WA_SERVICE_CLAIM in the caller's shell, from one probe.
wa_read_service_claim() {
  local out
  out="$(wa_service_install_dir "${1:-}")"
  WA_SERVICE_DIR="$(printf '%s' "$out" | sed -n 1p)"
  WA_SERVICE_CLAIM="$(printf '%s' "$out" | sed -n 2p)"
}

# The same question about the supervisor's unit, for an installer that has just placed a sentinel somewhere.
wa_sentinel_service_dir() { wa_service_install_dir "${WA_SENTINEL_UNIT:-wa-sentinel.service}" | sed -n 1p; }

# The default this project has always used, kept as the last resort rather than the first answer. On Windows
# the same directory was spelled `$HOME/AppData/Local/wasm-agent` and `$LOCALAPPDATA/wasm-agent` in two
# scripts; `LOCALAPPDATA` is the one both mean, and it is returned in shell form.
wa_default_install_dir() {
  local first second
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*)
      first="$(wa_posix_path "${LOCALAPPDATA:-$(wa_home_dir)/AppData/Local}")/wasm-agent" ;;
    *) first="$(wa_home_dir)/AppData/Local/wasm-agent" ;;
  esac
  second="$(wa_home_dir)/.local/share/wasm-agent"
  if [ -d "$second" ] && [ ! -d "$first" ]; then printf '%s' "$second"; else printf '%s' "$first"; fi
}

#!/usr/bin/env bash
# A RELEASE PROVES ITSELF BY INSTALLING ITS OWN PUBLIC BUNDLE (Fable 22/11).
#
#   bash scripts/verify-fresh-install.sh --commit <sha40> [--base URL|file://DIR] [--ref REF] [--index URL]
#        [--root DIR] [--keep] [--with-node] [--no-aarch64] [--no-upgrade] [--no-deploy] [--timeout SECONDS]
#
# WHAT IT PROVES, and why it is a program and not a paragraph in a report: a release is done when a machine that
# has NOTHING can install it. Every 22/11 cut published a bundle nobody had tried on a fresh machine, and the one
# that was tried (v0.1.0-alpha.16, a scratch HOME) was refused - the installer fetched the verifier but not the
# keys it verifies against. This runs the whole public path, after the channel is published:
#
#   fresh    the PUBLIC ONE-LINER (scripts/install.sh, the line a new machine pastes) into a scratch HOME and its
#            default prefix ~/.local/bin: the front door reads the channel index, fetches the core from the commit
#            the entry names and checks it against the entry's installer pin, the core verifies the release's
#            signature against the keys that travelled with it and every member against files.sha256, the binary
#            is asked to name its own build, the node is started once and asked /health, and the updater shipped
#            beside the binary answers --check with "current". No service is installed and no font is touched.
#   aarch64  the same proof for the arm64 bundle under qemu-user, when this machine can execute a foreign ELF:
#            the arch is reported by a fixture "uname" on PATH (the way scripts/test-install.sh proves the
#            platform matrix) and every executed byte of the bundle goes through binfmt_misc's qemu-aarch64. The
#            proof LINE says so, because qemu is not a real arm64 machine. When qemu-user, its binfmt handler or
#            the arm64 entry is missing, this is a NAMED not_proved - never a silent skip and never green.
#   upgrade  the PREVIOUS bundle the channel publishes is installed into its own scratch HOME, and then THAT
#            install's own updater (<prefix>/scripts/install.sh --update, the command `wa update` runs) moves it
#            to this release: the record, the binary's own build and /health must all name the new commit.
#
# WHERE IT READS THE CHANNEL: --base/--ref/--index. The default is the live public channel, which is what a fresh
# machine reads. A fixture points it at a directory (--base file://DIR) holding what scripts/install.sh fetches
# (DIR/REF/releases/index-linux.json, DIR/REF/scripts/linux/bootstrap.sh, the libs it sources and
# config/release-keys.txt) - the shape scripts/test-install.sh builds. A file: channel needs the product's own
# opt-in variables, and this script sets them for exactly those calls and no others (an allow-list).
#
# THE OUTPUT IS A CONTRACT (wa factory release's `fresh` step parses it):
#   stdout  the transcript, and one line per proof, tab separated:
#             proof<TAB>fresh|aarch64|upgrade|macos|windows<TAB><target or -><TAB>proved|not_proved<TAB><detail>
#   stderr  fresh-install: <name>: <detail> for a refusal, which names the step's failure.
#   exit    0 every proof it could attempt is proved (the ones it could not are named not_proved)
#           1 a proof was attempted and FAILED (the refusal names it; the scratch directory is kept)
#           2 nothing could be decided: usage, an unreadable channel, a commit the channel does not publish
#
# The scratch directory is removed on success and KEPT on failure, and its path is printed: a failure here is a
# release-step failure and the evidence has to outlive the run that made it.
set -uo pipefail

# A SCRATCH NODE NEVER ANNOUNCES ITSELF (amendment 01/12 23:45:36Z, job 7). The proofs start real nodes in
# scratch HOMEs (probe_health, the plain verbs, the operation). Each child inherited the CALLER environment, and
# when that caller is the operator, it carries WASM_AGENT_RENDEZVOUS - the operator LIVE registry. So every scratch
# node registered itself there under its proof-home name, and six `wa-fresh-proof.*` peers were left in
# `wa update --all` on the operator machine, offline and unremovable by the proof that made them. A proof of a
# release is not a fleet member: this script says so once, for every child it starts, and the empty value is what
# nothing-here (rust/wa-host reads it non-empty, lua/core/nodes.lua reads it as no registry).
# Fable decides whether the six already registered are forgotten; this script does not touch them.
WASM_AGENT_RENDEZVOUS=; WASM_AGENT_RELAY=; export WASM_AGENT_RENDEZVOUS WASM_AGENT_RELAY

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)" || exit 2
REPO_SLUG="Magaav/wasm-agent"
DEFAULT_BASE="https://raw.githubusercontent.com/$REPO_SLUG"

commit=""; base="$DEFAULT_BASE"; ref="main"; index_url=""; root=""
keep=0; with_node=0; want_aarch64=1; want_upgrade=1; want_deploy=1; install_timeout=900
work=""; node_version=""; EXTRA_KEYS=""

say() { printf 'fresh-install: %s\n' "$*"; }
note() { printf 'fresh-install: note: %s\n' "$*"; }
proved=0; not_proved=0
proof() { # KIND TARGET STATE DETAIL -> one contract line, and the counters the verdict ends with
  case "$3" in proved) proved=$((proved+1)) ;; *) not_proved=$((not_proved+1)) ;; esac
  printf 'proof\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
}
keep_scratch() { [ -n "$work" ] && [ -d "$work" ] && printf 'fresh-install: scratch kept at %s\n' "$work" >&2; }
refuse() { # NAME DETAIL [EXIT] -> names the failure, keeps the scratch (cleanup prints where it is)
  printf 'fresh-install: %s: %s\n' "$1" "$2" >&2
  keep=1
  exit "${3:-1}"
}
usage() { sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --commit) commit="${2:?--commit needs a value}"; shift 2 ;;
    --base) base="${2:?--base needs a value}"; shift 2 ;;
    --ref) ref="${2:?--ref needs a value}"; shift 2 ;;
    --index) index_url="${2:?--index needs a value}"; shift 2 ;;
    --root) root="${2:?--root needs a value}"; shift 2 ;;
    --timeout) install_timeout="${2:?--timeout needs a value}"; shift 2 ;;
    --keep) keep=1; shift ;;
    --with-node) with_node=1; shift ;;
    --no-aarch64) want_aarch64=0; shift ;;
    --no-upgrade) want_upgrade=0; shift ;;
    --no-deploy) want_deploy=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'fresh-install: usage: unknown option %s (see --help)\n' "$1" >&2; exit 2 ;;
  esac
done
base="${base%/}"
[ -n "$index_url" ] || index_url="$base/$ref/releases/index-linux.json"
case "$commit" in
  [0-9a-f]*) ;;
  *) printf 'fresh-install: usage: --commit takes a commit sha (got %s)\n' "${commit:-nothing}" >&2; exit 2 ;;
esac
[ "${#commit}" -eq 40 ] || { printf 'fresh-install: usage: --commit takes the FULL 40-hex commit (got %s)\n' "$commit" >&2; exit 2; }
short="${commit:0:12}"

if [ -n "$root" ]; then
  mkdir -p "$root" || { printf 'fresh-install: scratch_unwritable: %s\n' "$root" >&2; exit 2; }
  work="$(mktemp -d "$root/proof.XXXXXX")" || { printf 'fresh-install: scratch_unwritable: %s\n' "$root" >&2; exit 2; }
else
  work="$(mktemp -d "${TMPDIR:-/tmp}/wa-fresh-proof.XXXXXX")" || { printf 'fresh-install: scratch_unwritable: TMPDIR is not writable\n' >&2; exit 2; }
fi
cleanup() { if [ "$keep" = 1 ] || [ "${failed:-0}" = 1 ]; then keep_scratch; else rm -rf "$work"; fi; }
trap cleanup EXIT

fetch() { # URL DEST -> 0 copied, 1 not
  case "$1" in
    https://*|http://*) curl -fsSL --retry 2 --connect-timeout 20 -o "$2" "$1" 2>>"$work/fetch.err" ;;
    file://*) cp -f -- "${1#file://}" "$2" 2>>"$work/fetch.err" ;;
    *) printf 'url_scheme_refused: %s\n' "$1" >>"$work/fetch.err"; return 1 ;;
  esac
}

say "channel $index_url"
say "release $short: the proofs are this machine's own arch, the same under qemu-user for aarch64, and the upgrade from the previous published bundle"
fetch "$index_url" "$work/index.json" \
  || refuse channel_unreachable "$index_url could not be fetched ($(tail -1 "$work/fetch.err" 2>/dev/null)): no fresh machine can install from a channel this machine cannot read" 2

# THE ENTRIES, read once: `new` is the entry this release published for a target, `prev` is the entry BELOW it
# for the same target - the release a machine that installed earlier is still running. A malformed index is the
# channel's own refusal (schema or entry), never something this script patches over: a broken entry is exactly
# what a real machine would refuse, and the release must stop here rather than publish a channel nobody can use.
selection="$(python3 - "$work/index.json" "$commit" <<'PY'
import json,sys,re
path,commit=sys.argv[1],sys.argv[2]
try: doc=json.load(open(path))
except Exception: print("ERR index_invalid: not JSON"); sys.exit()
if doc.get("schema")!="wasm-agent-linux-release-index" or doc.get("schema_version")!=1:
    print("ERR index_invalid: schema %r v%r is not wasm-agent-linux-release-index v1"%(doc.get("schema"),doc.get("schema_version"))); sys.exit()
rows=[r for r in (doc.get("releases") or []) if isinstance(r,dict)]
def complete(r):
    return all(isinstance(r.get(k),str) and r.get(k) for k in ("tag","commit","target","manifest_sha256","url","node_version")) \
        and isinstance(r.get("size"),int) and re.fullmatch(r"[0-9a-f]{64}",r["manifest_sha256"]) \
        and re.fullmatch(r"[0-9a-f]{40}",r["commit"])
def line(kind,row):
    pin=row.get("installer_sha256") or ""
    pin=pin if re.fullmatch(r"[0-9a-f]{64}",pin) else "absent"
    return "\t".join([kind,row["target"],row["tag"],row["commit"],row["manifest_sha256"],row["url"],str(row["size"]),row["node_version"],pin])
for target in ("x86_64-unknown-linux-musl","aarch64-unknown-linux-musl"):
    for index,row in enumerate(rows):
        if row.get("target")!=target or row.get("commit")!=commit: continue
        if not complete(row): print("ERR index_invalid: malformed entry for %s at %s"%(target,commit[:12])); sys.exit()
        print(line("new",row))
        older=None
        for later in rows[index+1:]:
            if later.get("target")==target: older=later; break
        if older is None:
            for earlier in reversed(rows[:index]):
                if earlier.get("target")==target: older=earlier; break
        if older is not None and complete(older): print(line("prev",older))
        break
PY
)"
case "$selection" in
  ERR*) refuse "${selection#ERR }" "the channel index cannot be used as it is: this release is not proved, and a machine reading the same entry would refuse it too" 2 ;;
esac
while IFS=$'\t' read -r kind target tag entry_commit manifest url size nodever pin; do
  [ -n "${kind:-}" ] || continue
  say "entry $kind $target $tag ($(printf '%.12s' "$entry_commit")) $size bytes"
done <<< "$selection"

host_arch="$(uname -m)"
case "$host_arch" in
  x86_64|amd64) host_target=x86_64-unknown-linux-musl ;;
  aarch64|arm64) host_target=aarch64-unknown-linux-musl ;;
  *) host_target="" ;;
esac
arm_target=aarch64-unknown-linux-musl
entry_of() { printf '%s\n' "$selection" | awk -F'\t' -v k="$1" -v t="$2" '$1==k && $2==t {print; exit}'; }
field() { printf '%s' "$1" | cut -f"$2"; }
new_entry="$(entry_of new "$host_target")"
prev_entry="$(entry_of prev "$host_target")"
new_tag="$(field "$new_entry" 3)"
node_version="$(field "$new_entry" 8)"
[ -n "$node_version" ] || node_version="unknown"
if [ -z "$host_target" ]; then
  proof fresh "-" not_proved "this machine is $host_arch, and the channel publishes only x86_64 and aarch64 bundles, so there is nothing to install and check here"
elif [ -z "$new_entry" ]; then
  refuse not_published "the channel publishes no $host_target bundle for $short: a fresh machine on this arch would install SOME OTHER commit, so this release is not installable from its own channel" 1
fi

# THE REAL HOME IS NOT THIS PROOF OWN (job 3 of mission installer-writes-only-its-own-home, 02/12). On 01/12 a
# scratch install ran in a transient user unit whose HOME was the passwd home and wrote the operator dotfiles, its
# sentinel unit, its env file and its fonts - and the fresh prover, which had the whole transaction in front of it,
# said proved. So the prover now SNAPSHOTS the real home before the first install and asserts it is byte-identical
# after every leg. The home is read from the PASSWD entry, not from $HOME: the proof itself rewrites HOME for its
# children, and the one home that must not move is the one the login names. WA_FRESH_REAL_HOME exists for a row
# that cannot own the operator home; it does not change what the assertion is.
REAL_HOME="${WA_FRESH_REAL_HOME:-}"
[ -n "$REAL_HOME" ] || REAL_HOME="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)"
[ -n "$REAL_HOME" ] || REAL_HOME="$(cd ~ 2>/dev/null && pwd)"
real_home_snapshot() { # -> <sha256|absent>  <path>, one line per writer the installers own
  local f
  for f in "$REAL_HOME/.config/systemd/user/wa-sentinel.service" "$REAL_HOME/.wasm-agent/env" \
           "$REAL_HOME/.profile" "$REAL_HOME/.bashrc" "$REAL_HOME/.zshrc" \
           "$REAL_HOME/.local/share/fonts/waIcons-Regular.ttf" \
           "$REAL_HOME/.local/share/fonts/JetBrainsMono-Regular.ttf" \
           "$REAL_HOME/.local/share/fonts/JetBrainsMono-Bold.ttf"; do
    if [ -f "$f" ]; then printf '%s  %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$f"
    else printf 'absent  %s\n' "$f"; fi
  done
}
assert_real_home_untouched() { # LEG
  local leg="$1" now
  now="$(real_home_snapshot)"
  [ "$now" = "$REAL_HOME_BEFORE" ] && {
    say "$leg: the real home $REAL_HOME is byte-identical - its sentinel unit, env file, dotfiles and fonts were not written by this proof"
    return 0
  }
  printf '%s\n' "$REAL_HOME_BEFORE" > "$work/real-home.before"
  printf '%s\n' "$now" > "$work/real-home.after"
  refuse real_home_written "$leg: this proof WROTE the real home $REAL_HOME ($(diff "$work/real-home.before" "$work/real-home.after" | sed -n 's/^[<>] //p' | tr '\n' ' ')); a scratch install belongs to its own home, and a proof that writes the operator home is not a proof of an install - the before/after pair is $work/real-home.before and $work/real-home.after" 1
}
REAL_HOME_BEFORE="$(real_home_snapshot)"

# ---------------------------------------------------------------- the machinery every proof shares
free_port() { python3 -c 'import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }

# THE MCP NODE RUNTIME IS NOT WHAT THIS PROVES. bootstrap.sh downloads the pinned Node (30-60 MB, SHASUMS256
# verified) for the MCP connectors when it is absent; the proof of the RELEASE is the wa pair, the channel and
# the record. So a stand-in that answers v<node_version> is placed first, the transcript says so, and
# --with-node downloads the real runtime instead.
seed_node() { # PREFIX
  mkdir -p "$1/node/bin" || return 1
  printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo v%s; else echo "stand-in for the pinned Node runtime"; fi\n' "$node_version" > "$1/node/bin/node" || return 1
  chmod +x "$1/node/bin/node"
}

# An empty PATH prefix must not become a leading empty element (which `bash` reads as the current directory):
# the fixture path is either there or the inherited PATH is used unchanged.
with_path() { if [ -n "${1:-}" ]; then RUN_PATH="$1:$PATH"; else RUN_PATH="$PATH"; fi; }

# AN INSTALLED NODE IS JUDGED ON ITS OWN BUNDLE'S LUA (amendment 01/12 17:15:57Z, measured on 644df553). The
# caller may be a runner that exports WASM_AGENT_LUA_ROOT for its rows - scripts/fast.sh does, for every row -
# and a node installed from a release that inherits it loads THIS TREE's Lua instead of the copy in its bundle.
# Measured: green bare, 14-15 checks red with only WASM_AGENT_LUA_ROOT=<tree> added, refused at
#   updater_not_current: the updater beside the binary does not answer 'already runs the newest published
#   bundle' for v0.1.1-fixture
# with WASM_AGENT_HOME or WASM_AGENT_MANAGED=0 alone changing nothing. So every command this prover runs
# against the INSTALLED bytes drops the developer root: it is a statement about the caller's checkout, never
# about the release. scripts/test-fresh-install.sh proves the drop with its own case, and it fails on the base.
drop_developer_lua_root() { unset WASM_AGENT_LUA_ROOT; }

# THE PREVIOUS RELEASE, AS AN INDEX OF ITS OWN: the channel's newest entry is THIS release, so the front door
# would (rightly) install this one; a machine that installed the previous release then ran it. Two legs start
# from that release (the upgrade, and the deploy-era adoption), so the index is written once.
prev_index_ready=""
write_prev_index() { # -> $work/prev-index.json; 0 when there is a previous entry to write
  [ -n "$prev_entry" ] || return 1
  [ -n "$prev_index_ready" ] && return 0
  python3 - "$work/index.json" "$prev_entry" "$work/prev-index.json" <<'PY'
import json,sys
doc=json.load(open(sys.argv[1]))
fields=sys.argv[2].split("\t")
doc["releases"]=[{"tag":fields[2],"commit":fields[3],"target":fields[1],"manifest_sha256":fields[4],"url":fields[5],"size":int(fields[6]),"node_version":fields[7]}]
json.dump(doc,open(sys.argv[3],"w"),indent=1)
PY
  prev_index_ready=1
}

# One install, in its own HOME, with the channel this script read and the prefix under that HOME. '$@' is the
# command and its own arguments (the front door takes --join none, the core --rendezvous none); the common tail
# is appended so no proof can forget --no-service or pick a port this machine already serves.
run_in_scratch() { # HOME PREFIX PATHEXTRA INDEX LOG -- COMMAND...
  local home="$1" prefix="$2" pathextra="$3" idx="$4" log="$5"; shift 6
  local port client
  port="$(free_port)"; client="$(free_port)"
  (
    cd "$work" || exit 99
    drop_developer_lua_root
    export HOME="$home" XDG_CACHE_HOME="$home/.cache" XDG_CONFIG_HOME="$home/.config"
    export WA_NO_FONT_SETUP=1 WA_INSTALL_BASE="$base" WA_INSTALL_REF="$ref" WA_INSTALL_DIR="$prefix"
    export WA_LINUX_RELEASE_INDEX_URL="$idx"
    # A trust root named by ONE proof and no other: see the upgrade section (a core run from this checkout trusts
    # this checkout's keys, while a fresh machine trusts the keys the channel publishes).
    if [ -n "$EXTRA_KEYS" ]; then export WA_RELEASE_KEYS="$EXTRA_KEYS"; fi
    case "$idx$base" in
      *file://*) export WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 ;;
    esac
    with_path "$pathextra"; PATH="$RUN_PATH" timeout "$install_timeout" "$@" \
      --prefix "$prefix" --no-service --port "$port" --client-port "$client"
  ) >"$log" 2>&1
}

record_field() { sed -n "s/^$2=//p" "$1/installed.txt" 2>/dev/null | head -1; }
build_field() { ( cd "$work" && drop_developer_lua_root && HOME="$2" "$1/wa" --build-info 2>/dev/null ) | sed -n "s/^$3=//p" | head -1; }
version_line() { ( cd "$work" && drop_developer_lua_root && HOME="$2" "$1/wa" --version 2>&1 ) | head -1; }

# /health, from the installed node, on a port nothing else serves. The process is one THIS script started, and
# it is stopped by pid: no pattern, no name, nothing else on this machine can be hit by it.
probe_health() { # PREFIX HOME -> body on stdout; 0 when ok:true
  local prefix="$1" home="$2" port client pid body="" i
  port="$(free_port)"; client="$(free_port)"
  (
    cd "$work" || exit 99
    drop_developer_lua_root
    export HOME="$home" XDG_CACHE_HOME="$home/.cache" XDG_CONFIG_HOME="$home/.config" WA_INSTALL_DIR="$prefix"
    export WA_NO_FONT_SETUP=1
    exec "$prefix/wa" serve --port "$port" --client-port "$client" --ui "$prefix/ui"
  ) >"$work/health-$port.log" 2>&1 &
  pid=$!
  for i in $(seq 1 120); do
    body="$(curl -fsS -m 2 "http://127.0.0.1:$port/health" 2>/dev/null)" && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  for i in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; kill -TERM "$pid" 2>/dev/null; sleep 0.1; done
  kill -KILL "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  printf '%s' "$body"
  case "$body" in *'"ok":true'*) return 0 ;; esac
  return 1
}
health_field() { printf '%s' "$1" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("build") or "")
except Exception: print("")' 2>/dev/null; }

# THE UPDATER'S OWN CHECK: 'wa update --check' is the product command, and on a release install it runs the
# updater that came with the bundle (scripts/install.sh --check) and compares the record with the channel.
updater_current() { # PREFIX HOME LOG PATHEXTRA -> 0 when it says current; UPDATER_SAID = its last line
  local prefix="$1" home="$2" log="$3" pathextra="$4" out
  UPDATER_SAID=""
  out="$( cd "$work" || exit 99
    drop_developer_lua_root
    export HOME="$home" XDG_CACHE_HOME="$home/.cache" XDG_CONFIG_HOME="$home/.config" WA_INSTALL_DIR="$prefix"
    export WA_NO_FONT_SETUP=1 WA_INSTALL_BASE="$base" WA_INSTALL_REF="$ref" WA_LINUX_RELEASE_INDEX_URL="$index_url"
    case "$index_url$base" in *file://*) export WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 ;; esac
    with_path "$pathextra"; PATH="$RUN_PATH" "$prefix/wa" update --check 2>&1 )"
  printf '%s\n' "$out" >> "$log"
  # WHAT IT SAID, FOR THE REFUSAL (measured 12/12): the transcript this probe writes is inside the prover's
  # scratch directory, and the red health runs of that day kept only "the transcript is in <a path that was
  # deleted>". The last line the updater printed travels in the refusal, so the next red names its own cause.
  UPDATER_SAID="$(printf '%s\n' "$out" | sed -n '/[^[:space:]]/p' | tail -1 | cut -c1-240)"
  case "$out" in *"already runs the newest published bundle"*) return 0 ;; esac
  return 1
}

# What an install of THIS release must have done, asked of the bytes and of the transcript. Every failure names
# the part that is missing; 'the installer said it was fine' is never the evidence.
verify_installed() { # LABEL PREFIX HOME TAG LOG PATHEXTRA
  local label="$1" prefix="$2" home="$3" tag="$4" log="$5" pathextra="$6" seen version body hbuild pin
  EXTRA_KEYS=""
  seen="$(build_field "$prefix" "$home" commit)"
  [ "$seen" = "$commit" ] \
    || refuse install_wrong_commit "$label: the binary at $prefix/wa reports commit '${seen:-nothing}' and the channel entry names $short, so the bytes installed are not the release" 1
  [ "$(record_field "$prefix" release)" = "$tag" ] \
    || refuse record_release_mismatch "$label: installed.txt says release='$(record_field "$prefix" release)' and the channel entry is $tag" 1
  grep -q 'is signed (release-signing-' "$log" \
    || refuse signature_not_verified "$label: the install transcript carries no 'is signed (release-signing-...)' line, so the release's signature was not the thing that let these bytes in" 1
  grep -q 'verified: .*- every member matches' "$log" \
    || refuse members_not_verified "$label: the install transcript carries no 'every member matches' line, so files.sha256 was not checked against the archive" 1
  pin="$(field "$new_entry" 9)"
  if [ "$pin" != absent ]; then
    grep -q 'pinned by the index entry' "$log" \
      || refuse installer_pin_not_checked "$label: the entry carries installer_sha256 and the transcript does not say the core it fetched was checked against it" 1
  else
    note "$label: the entry predates installer_sha256 (installer_pin=absent), so the front door did not pin the core it fetched; the core still verified the release against the keys it carried"
  fi
  version="$(version_line "$prefix" "$home")"
  say "$label: $prefix/wa --version -> $version"
  if ! body="$(probe_health "$prefix" "$home")"; then
    refuse health_failed "$label: the installed node did not answer /health with ok:true on a free port (log: $(ls "$work"/health-*.log 2>/dev/null | tail -1); last line: $(tail -1 "$(ls "$work"/health-*.log 2>/dev/null | tail -1)" 2>/dev/null))" 1
  fi
  hbuild="$(health_field "$body")"
  [ "$hbuild" = "$tag" ] \
    || refuse health_build_mismatch "$label: /health answered build='$hbuild' and the channel entry is $tag" 1
  say "$label: /health answered ok:true, build $hbuild"
  # THE NODE'S OWN COMMANDS ARE JUDGED BEFORE ITS UPDATE ANSWER (measured 12/12). main-health's fresh-install row
  # went red three times at two commits, refused at updater_not_current for a bundle missing wa-term: a node whose
  # every command prints `wa: term_program_missing` did not answer 'already runs the newest published bundle' on
  # that machine, so the refusal named the updater and the row never reached the plain-verb proof its fixture
  # exists for - the message said "was not refused by plain_verb_error" about a fault it never asked about.
  # A node that prints an error line on `wa status` is the more fundamental fault, and no answer to "am I up to
  # date" makes it acceptable: the plain verbs and the one operation come first, so a member-incomplete bundle is
  # refused by the name its fixture asserts, whatever the updater would have said.
  plain_verbs_clean "$label" "$prefix" "$home" "$log" "$pathextra"
  updater_current "$prefix" "$home" "$log" "$pathextra" \
    || refuse updater_not_current "$label: the updater beside the binary does not answer 'already runs the newest published bundle' for $tag; it answered: ${UPDATER_SAID:-nothing} (the transcript is in $log)" 1
  say "$label: wa update --check -> current"
}

# THE NODE AS A PERSON USES IT (Fable 01/12, measured in the v0.1.3 rehearsal): an upgrade from public v0.1.2 to a
# bundle with no wa-term installed, verified, answered /health and said "already runs the newest published bundle" -
# and then EVERY command printed `wa: term_program_missing: no wa-term beside this node`, exit 0. A grep for one
# success line cannot see that. So every leg runs plain verbs and is red on a non-zero exit OR any
# `wa: <error_code>:` line, wherever it appears in the output.
# THE ORDER IS PART OF THE GUARANTEE (measured 12/12): these run BEFORE the updater (verify_installed), because a
# node that prints an error on its own commands is refused there whatever it would answer about being current -
# the fixture that names a missing program is refused by that program's name, never by the updater's. The row's
# case 5d pins it with a bundle whose updater is broken as well.
PLAIN_VERBS="status paths"
plain_verbs_clean() { # LABEL PREFIX HOME LOG PATHEXTRA
  local label="$1" prefix="$2" home="$3" log="$4" pathextra="$5" verb out code bad
  for verb in $PLAIN_VERBS; do
    out="$( cd "$work" || exit 99
      drop_developer_lua_root
      export HOME="$home" XDG_CACHE_HOME="$home/.cache" XDG_CONFIG_HOME="$home/.config" WA_INSTALL_DIR="$prefix" WA_NO_FONT_SETUP=1
      with_path "$pathextra"; PATH="$RUN_PATH" timeout 120 "$prefix/wa" $verb 2>&1 )"; code=$?
    printf '$ wa %s (exit %s)\n%s\n' "$verb" "$code" "$out" >> "$log"
    [ "$code" = 0 ] \
      || refuse plain_verb_failed "$label: \`wa $verb\` on the installed node exited $code: $(printf '%s' "$out" | tail -1 | cut -c1-200)" 1
    bad="$(printf '%s\n' "$out" | grep -m1 -E '^wa: [a-z][a-z0-9_]*:' || true)"
    [ -z "$bad" ] \
      || refuse plain_verb_error "$label: \`wa $verb\` on the installed node exited 0 but printed: $(printf '%s' "$bad" | cut -c1-240)" 1
  done
  say "$label: wa $(printf '%s' "$PLAIN_VERBS" | sed 's/ /, wa /g') -> clean (exit 0, no wa: <error> line)"
  # ONE OPERATION (a bash call through the operations supervisor). Measured 01/12 on the rehearsal's upgraded node:
  # operations_supervisor_missing: wa-operations-supervisor is neither beside this binary nor on PATH. The PATH here
  # is the install prefix and the system dirs ONLY: an operator's ~/.local/bin carries a supervisor of its own and
  # would hide a bundle that lacks one (measured: the same probe answers ok with it on PATH).
  printf '%s\n' 'local r = host.exec("echo wa-op-ok", "", 30)' \
    'local text = type(r) == "table" and (r.stdout or "") or tostring(r or "")' \
    'local ok = (type(r) == "table" and r.code == 0 or text:find("\"code\":0", 1, true)) and text:find("wa-op-ok", 1, true)' \
    'if ok then print("wa-op-ok") else print("wa: operation_failed: " .. text:sub(1, 300)) end' > "$work/op-probe.lua"
  out="$( cd "$work" || exit 99
    drop_developer_lua_root
    export HOME="$home" XDG_CACHE_HOME="$home/.cache" XDG_CONFIG_HOME="$home/.config" WA_NO_FONT_SETUP=1 WA_SCRIPT="$work/op-probe.lua"
    PATH="$prefix${pathextra:+:$pathextra}:/usr/local/bin:/usr/bin:/bin" timeout 120 "$prefix/wa" --db "$home/op-probe.db" 2>&1 )"; code=$?
  printf '$ WA_SCRIPT=op-probe.lua wa (exit %s)\n%s\n' "$code" "$out" >> "$log"
  printf '%s\n' "$out" | grep -qx 'wa-op-ok' \
    || refuse operation_failed "$label: an operation (host.exec, through wa-operations-supervisor) did not run on the installed node: $(printf '%s\n' "$out" | grep -m1 -E '^wa: ' | cut -c1-240)" 1
  say "$label: an operation through the supervisor -> ran (wa-op-ok)"
}

node_note() { [ "$with_node" = 1 ] && printf '' || printf '; the MCP Node runtime was a stand-in answering v%s (--with-node downloads the real one)' "$node_version"; }

# ---------------------------------------------------------------- 1. the fresh install (this machine)
if [ -n "$host_target" ]; then
  home="$work/home-fresh"; prefix="$home/.local/bin"; log="$work/install-fresh.log"
  say "== fresh: the public one-liner, $new_tag for $host_target, into $prefix (no service, no fonts)"
  [ "$with_node" = 1 ] || seed_node "$prefix"
  if ! run_in_scratch "$home" "$prefix" "" "$index_url" "$log" -- \
        sh "$ROOT/scripts/install.sh" --base "$base" --ref "$ref" --join none; then
    sed 's/^/  | /' "$log" 2>/dev/null
    assert_real_home_untouched fresh
    refuse install_failed "fresh: the public one-liner refused ($(tail -2 "$log" 2>/dev/null | tr '\n' ' '))" 1
  fi
  sed 's/^/  | /' "$log" 2>/dev/null
  assert_real_home_untouched fresh
  verify_installed fresh "$prefix" "$home" "$new_tag" "$log" ""
  proof fresh "$host_target" proved "$new_tag from the public one-liner into a scratch HOME: the core was pinned by the index entry and the release's signature verified, wa --build-info names $short, /health answered ok:true with build $new_tag, wa update --check says current$(node_note)"
fi

# ---------------------------------------------------------------- 2. the same install for aarch64 under qemu-user
REAL_UNAME="$(command -v uname || echo /usr/bin/uname)"
binfmt_ok() { [ -r /proc/sys/fs/binfmt_misc/qemu-aarch64 ] && grep -qx enabled /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null; }
arm_entry="$(entry_of new "$arm_target")"
arm_tag="$(field "$arm_entry" 3)"
if [ "$want_aarch64" != 1 ]; then
  proof aarch64 "$arm_target" not_proved "--no-aarch64 was given: the arm64 bundle of this release was NOT installed or run, here or anywhere"
elif [ -z "$arm_entry" ]; then
  proof aarch64 "$arm_target" not_proved "the channel publishes no $arm_target bundle for $short, so there is no arm64 bundle to install"
else
  qemu="$(command -v qemu-aarch64-static 2>/dev/null || command -v qemu-aarch64 2>/dev/null || true)"
  if [ -z "$qemu" ]; then
    proof aarch64 "$arm_target" not_proved "qemu-user for aarch64 is not installed on this machine (qemu-aarch64-static or qemu-aarch64 on PATH), so the arm64 bundle published for $short cannot be executed here; install qemu-user-static, or run this proof on an arm64 node"
  elif ! binfmt_ok; then
    proof aarch64 "$arm_target" not_proved "qemu-user is installed ($qemu) but /proc/sys/fs/binfmt_misc/qemu-aarch64 is not an enabled handler, so this kernel cannot execute an arm64 ELF; register it (systemctl restart systemd-binfmt) or run this proof on an arm64 node"
  else
    home="$work/home-aarch64"; prefix="$home/.local/bin"; log="$work/install-aarch64.log"
    mkdir -p "$work/fakebin-aarch64"
    printf '#!/bin/sh\ncase "$1" in\n  -m) echo aarch64 ;;\n  *) exec %s "$@" ;;\nesac\n' "$REAL_UNAME" > "$work/fakebin-aarch64/uname"
    chmod +x "$work/fakebin-aarch64/uname"
    say "== aarch64: $arm_tag for $arm_target under $qemu, arch reported by a fixture uname (binfmt handler enabled)"
    [ "$with_node" = 1 ] || seed_node "$prefix"
    if ! run_in_scratch "$home" "$prefix" "$work/fakebin-aarch64" "$index_url" "$log" -- \
          sh "$ROOT/scripts/install.sh" --base "$base" --ref "$ref" --join none; then
      sed 's/^/  | /' "$log" 2>/dev/null
      assert_real_home_untouched aarch64
      refuse install_failed "aarch64: the public one-liner refused the arm64 bundle ($(tail -2 "$log" 2>/dev/null | tr '\n' ' '))" 1
    fi
    sed 's/^/  | /' "$log" 2>/dev/null
    assert_real_home_untouched aarch64
    verify_installed aarch64 "$prefix" "$home" "$arm_tag" "$log" "$work/fakebin-aarch64"
    proof aarch64 "$arm_target" proved "$arm_tag installed and run under qemu-user ($(basename "$qemu"), binfmt handler enabled): the arch this machine reported came from a fixture uname on PATH, and every bundle byte that executed went through qemu, so this proves the bytes and the installer path for arm64 - not real arm64 hardware$(node_note)"
  fi
fi

# ---------------------------------------------------------------- 3. the upgrade from the previous published bundle
if [ "$want_upgrade" != 1 ]; then
  proof upgrade "$host_target" not_proved "--no-upgrade was given: this release did not prove that it can be installed OVER the previous one"
elif [ -z "$prev_entry" ]; then
  proof upgrade "$host_target" not_proved "the channel publishes no earlier $host_target entry, so no machine can be running an older bundle of this channel"
else
  prev_tag="$(field "$prev_entry" 3)"; prev_commit="$(field "$prev_entry" 4)"
  write_prev_index || refuse index_invalid "the previous entry could not be written as an index of its own" 2
  home="$work/home-upgrade"; prefix="$home/.local/bin"
  log="$work/install-upgrade.log"; log2="$work/update-upgrade.log"
  say "== upgrade: $prev_tag ($(printf '%.12s' "$prev_commit")) first, then that install's own updater to $new_tag"
  [ "$with_node" = 1 ] || seed_node "$prefix"
  # THE TRUST ROOT OF THIS ONE INSTALL. The previous bundle is installed by the core from THIS checkout, whose
  # root config/release-keys.txt is what that core trusts - but a machine installing the previous release trusted
  # the keys the channel published beside that core. So they are fetched from where a fresh machine fetches them
  # and named for this install only; without them the core verifies against the release tree's key set and can
  # refuse a bundle the channel itself vouches for (measured: release_signature_invalid for the fixture key).
  CHANNEL_KEYS="$work/channel-release-keys.txt"
  if fetch "$base/$ref/config/release-keys.txt" "$CHANNEL_KEYS"; then
    EXTRA_KEYS="$CHANNEL_KEYS"
    say "trust root for this install: $base/$ref/config/release-keys.txt (the keys the channel publishes)"
  else
    EXTRA_KEYS=""
    note "the channel serves no config/release-keys.txt, so the previous install trusts this tree's keys"
  fi
  # THE PREVIOUS BUNDLE, through the core: the channel's newest entry is THIS release, so the front door would
  # (rightly) install this one; a machine that installed the previous release then ran exactly this core.
  if ! run_in_scratch "$home" "$prefix" "" "file://$work/prev-index.json" "$log" -- \
        bash "$ROOT/scripts/linux/bootstrap.sh" --index "file://$work/prev-index.json" --rendezvous none; then
    sed 's/^/  | /' "$log" 2>/dev/null
    assert_real_home_untouched upgrade-previous
    refuse install_failed "upgrade: the previous bundle $prev_tag refused to install ($(tail -2 "$log" 2>/dev/null | tr '\n' ' '))" 1
  fi
  sed 's/^/  | /' "$log" 2>/dev/null
  assert_real_home_untouched upgrade-previous
  seen="$(build_field "$prefix" "$home" commit)"
  [ "$seen" = "$prev_commit" ] \
    || refuse previous_wrong_commit "upgrade: $prefix/wa reports commit '${seen:-nothing}' and $prev_tag is $prev_commit, so the upgrade would not start from the previous release" 1
  if [ ! -x "$prefix/scripts/install.sh" ]; then
    proof upgrade "$host_target" not_proved "$prev_tag shipped no updater beside its binary (a machine on it updates through the old bootstrap clone), so the update path this release ships is not exercised here"
  else
    say "== upgrade: $prev_tag's own updater ($prefix/scripts/install.sh --update)"
    if ! run_in_scratch "$home" "$prefix" "" "$index_url" "$log2" -- \
          sh "$prefix/scripts/install.sh" --update --base "$base" --ref "$ref" --join none; then
      sed 's/^/  | /' "$log2" 2>/dev/null
      assert_real_home_untouched upgrade
      refuse update_failed "upgrade: $prev_tag's own updater refused to install $new_tag ($(tail -2 "$log2" 2>/dev/null | tr '\n' ' '))" 1
    fi
    sed 's/^/  | /' "$log2" 2>/dev/null
    assert_real_home_untouched upgrade
    verify_installed upgrade "$prefix" "$home" "$new_tag" "$log2" ""
    proof upgrade "$host_target" proved "$prev_tag ($(printf '%.12s' "$prev_commit")) installed from the channel, then its own updater --update installed $new_tag: the record, the binary's own build and /health all name $short, and wa update --check says current$(node_note)"
  fi
fi

# ---------------------------------------------------------------- 4. a deploy.sh-era install, taken over
# A NODE INSTALLED BY deploy.sh HAS A DEAD END IN IT (amendment 01/12 23:45:36Z, job 6). It is a TREE install: its
# own update path is its tree deploy (`wa update` -> the sentinel -> scripts/deploy.sh, which builds the checkout
# and runs the gate). The public front door installs PUBLISHED BUNDLES and refuses a prefix it did not make - and
# on 01/12 that refusal told the operator to "Re-run with --adopt" without giving a command a person who arrived
# through `curl ... | sh` could run. So this leg proves the way OFF a tree install, end to end, from the record a
# deploy.sh/upgrade.sh install actually carries at v0.1.2 (commit 82f5785944d6, the v0.1.2 tag): the front door
# refuses it by name, hands back the paste-able --adopt command and says the tree deploy is that node's own path,
# and --adopt then installs this release over it (backing the whole prefix up first) with plain verbs clean.
#
# WHAT IT DOES NOT PROVE, and says so in its own line: the tree deploy itself. A prover has no checkout of that
# node, no build toolchain and no sentinel, so running it here would prove something about this machine instead.
DEPLOY_COMMIT=82f5785944d6069e0697fd055772b6119a130ff1
if [ "$want_deploy" != 1 ]; then
  proof deploy "$host_target" not_proved "--no-deploy was given: this release did not prove that a tree (deploy.sh) install can be taken over onto the published channel"
elif [ -z "$prev_entry" ]; then
  proof deploy "$host_target" not_proved "the channel publishes no earlier $host_target entry, so there is no bundle to stand in for a v0.1.2-era tree install"
else
  write_prev_index || refuse index_invalid "the previous entry could not be written as an index of its own" 2
  home="$work/home-deploy"; prefix="$home/.local/bin"
  log="$work/install-deploy.log"; log2="$work/refuse-deploy.log"; log3="$work/adopt-deploy.log"
  say "== deploy: a tree install record (via=upgrade.sh, commit $(printf '%.12s' "$DEPLOY_COMMIT")) first, then the front door"
  [ "$with_node" = 1 ] || seed_node "$prefix"
  CHANNEL_KEYS="$work/channel-release-keys.txt"
  if fetch "$base/$ref/config/release-keys.txt" "$CHANNEL_KEYS"; then EXTRA_KEYS="$CHANNEL_KEYS"; fi
  # THE BYTES a v0.1.2-era tree install has: the previous published bundle (a real signed wa the core verifies).
  if ! run_in_scratch "$home" "$prefix" "" "file://$work/prev-index.json" "$log" -- \
        bash "$ROOT/scripts/linux/bootstrap.sh" --index "file://$work/prev-index.json" --rendezvous none; then
    sed 's/^/  | /' "$log" 2>/dev/null
    assert_real_home_untouched deploy
    refuse install_failed "deploy: the previous bundle $prev_tag refused to install ($(tail -2 "$log" 2>/dev/null | tr '\n' ' ')), so there is no tree install to take over" 1
  fi
  # THE RECORD scripts/deploy.sh and scripts/upgrade.sh leave: via, its own provenance, and the runtime worktree
  # the node deploys from. The commit is v0.1.2's - the shape the 01/12 node had.
  { printf 'commit=%s\n' "$DEPLOY_COMMIT"
    printf 'branch=main\nvia=upgrade.sh\nsource_provenance=unverified-binary\n'
    printf 'sha256=%s\n' "$(sha256sum "$prefix/wa" | cut -d' ' -f1)"
    printf 'at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } > "$prefix/installed.txt"
  printf '%s\n' "$work/no-tree-for-this-leg" > "$prefix/runtime-worktree.txt"
  # 1. THE REFUSAL: by name, with the tree path it uses and the command that continues.
  if run_in_scratch "$home" "$prefix" "" "$index_url" "$log2" -- \
        sh "$ROOT/scripts/install.sh" --base "$base" --ref "$ref" --join none; then
    assert_real_home_untouched deploy
    refuse deploy_taken_over_unasked "deploy: the front door INSTALLED over a tree install it did not make (installed.txt says via=$(sed -n 's/^via=//p' "$prefix/installed.txt" | head -1)); an install that does not belong to this channel is taken over only when the operator says --adopt" 1
  fi
  assert_real_home_untouched deploy
  sed 's/^/  | /' "$log2" 2>/dev/null
  grep -q 'existing_install_not_ours' "$log2" \
    || refuse deploy_refusal_unnamed "deploy: the front door refused a tree install without naming existing_install_not_ours" 1
  grep -q 'its own update path is its tree deploy' "$log2" \
    || refuse deploy_own_path_unnamed "deploy: the refusal does not say that a tree install updates through its own tree deploy, so an operator cannot tell which of the two update paths that node has" 1
  grep -qF -- "--adopt" "$log2" \
    || refuse deploy_adopt_unnamed "deploy: the refusal names no --adopt command, so a node installed by deploy.sh has no way on from the same door" 1
  say "deploy: the front door refused the tree install by name, named the tree deploy as that node's own path, and handed back the --adopt command"
  # 2. THE WAY ACROSS: --adopt backs the prefix up and installs THIS release over it.
  if ! run_in_scratch "$home" "$prefix" "" "$index_url" "$log3" -- \
        sh "$ROOT/scripts/install.sh" --base "$base" --ref "$ref" --join none --adopt; then
    sed 's/^/  | /' "$log3" 2>/dev/null
    assert_real_home_untouched deploy
    refuse update_failed "deploy: --adopt did not install $new_tag over the tree install ($(tail -2 "$log3" 2>/dev/null | tr '\n' ' '))" 1
  fi
  assert_real_home_untouched deploy
  sed 's/^/  | /' "$log3" 2>/dev/null
  [ ! -e "$prefix/runtime-worktree.txt" ] \
    || refuse deploy_tree_marker_left "deploy: --adopt installed this release but left $prefix/runtime-worktree.txt, the tree marker wa-host reads at startup: the adopted node would refuse to serve (runtime_worktree_unavailable)" 1
  say "deploy: the tree marker is gone - the adopted node is a bundle install"
  backup="$(ls -d "$prefix".pre-bootstrap-* 2>/dev/null | head -1)"
  [ -n "$backup" ] \
    || refuse deploy_backup_missing "deploy: --adopt installed over the tree install but left no $prefix.pre-bootstrap-<UTC> copy, so the promise of a way back is not kept" 1
  verify_installed deploy "$prefix" "$home" "$new_tag" "$log3" ""
  proof deploy "$host_target" proved "a tree-install record (via=upgrade.sh at $(printf '%.12s' "$DEPLOY_COMMIT"), the v0.1.2 tag) was refused by this release's front door BY NAME with the tree deploy named as that node's own update path and the --adopt command to leave it; --adopt then backed the whole prefix up to $(basename "$backup") and installed $new_tag: the record, the binary's own build, /health and wa status/paths all name $short. The tree deploy itself is NOT run here - a prover has no checkout, no build and no sentinel of that node - and the refusal names it as the path that node already has."
fi

# ---------------------------------------------------------------- the platforms this channel does not cover
proof macos - not_proved "no public bundle channel for macOS: scripts/install.sh refuses by name (no_published_bundle_for_macos), so this release does not prove a Mac install"
proof windows - not_proved "no public bundle channel for Windows: Windows installs through scripts/install.ps1, which this release does not run or prove"

say "proved $proved, not proved $not_proved: a not_proved line names exactly what is missing and is never a pass"
exit 0

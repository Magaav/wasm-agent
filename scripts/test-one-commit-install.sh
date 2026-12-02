#!/usr/bin/env bash
# IS AN INSTALL ONE COMMIT? (mission an-install-is-one-commit, Fable 02/12)
#
# THE FAILURE THIS EXISTS FOR, measured on avell 02/12: `wa update` re-baselined installed.txt onto 81611d2a while the
# install still held the 29/11 deploy's scripts/deploy.sh (blob 990b7749), and `wa update` could not clear it because
# upgrade.sh shipped no script at all. The verifier could only say "differs from the tree", which is the wrong
# question (which tree? main, a candidate, a pin?) and unanswerable on a node with no checkout.
#
# WHAT IT DOES. Each scenario runs the REAL scripts/upgrade.sh and scripts/verify-install.sh against a scratch home,
# a scratch install and a scratch PARTS TREE - the fixtures of scripts/test-upgrade-ui-fonts.sh, whose stubs (a
# candidate that answers --build-info and serves, a watchdog that swaps, a curl that answers /health) are reused
# here verbatim:
#
#   1. an install whose scripts are OLD, upgraded: its scripts become the parts tree's, and <install>/shipped.txt
#      names the candidate's commit - an install is one commit afterwards;
#   2. verify-install on that install with NO CHECKOUT (no WA_DEPLOY_ROOT, no runtime-worktree.txt): the install's
#      own rows are green, and they are the SAME rows as with a checkout present - nothing about "is this install one
#      commit" depends on a tree;
#   3. a parts tree with a part that cannot be read: the upgrade REFUSES by name before it touches anything, and the
#      install still holds the old bytes - a part that could not be shipped is never a half install.
#
# Hermetic: mktemp per run, a scratch HOME, scratch install and parts tree, no sentinel, no real node, and nothing
# outside the temp tree is read or written.
#
# (kept from that row, and still true) THE UI IS PART OF THE SAME COMMIT, faces included.
#
# The failure this exists for, measured on this node: ~/.local/share/wasm-agent/ui was dated 16/11 and held no
# fonts/ directory, although ui/index.html loads ui/fonts.css and ui/fonts.css names ui/fonts/*.ttf. The node
# served a stylesheet 404 for every UI change since, and 'wa setup fonts' - whose whole job is to copy those
# faces into the user's font directory - found no bundle on the machine that had just shipped the page.
#
# WHAT IT DOES. It RUNS scripts/upgrade.sh against a scratch install and a scratch release tree, with the
# node-facing steps stubbed the way scripts/test-upgrade-idle.sh stubs them (a curl that answers /health, a
# candidate proved by hash), and then reads the installed ui/ back off disk:
#
#   1. every file the installer declares is copied, faces and fonts.css included;
#   2. the faces arrive even though they are one directory down (fonts/ did not exist in the install before);
#   3. 'wa setup fonts' would find a COMPLETE bundle in that installed ui/ - the same three files, present;
#   4. a release that carries ui/fonts.css and NOT its faces is refused, naming what is missing, before the
#      node is touched (a release that loads fonts.css cannot ship without the files it names);
#   5. a downgrade to a release from BEFORE the faces existed (one with no ui/fonts.css) still installs: an
#      older release legitimately has no fonts, and the rollback path must keep working.
#
# Hermetic: mktemp per run, a scratch HOME, WA_INSTALL_DIR and WA_HOME_BEFORE_OVERRIDE, no sentinel, no
# watchdog, no real node, and nothing outside the temp tree is read or written.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# THE SCRATCH ROOT IS THE RUNNER'S, NOT A LITERAL /tmp (precheck row tmp-cleanliness, 18:39Z: it was red twice
# here and green on main exactly because of this line). The runner exports TMPDIR (scripts/fast.sh: mkdir -p
# "$work/tmp"; TMPDIR="$work/tmp") and every sibling row roots its work there.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/wa-onecommit-XXXXXX")" || { echo "REFUSED one-commit: no scratch directory under ${TMPDIR:-/tmp}" >&2; exit 2; }
# THE PIDS THIS TEST STARTS, and only those: the stub node is killed by the pid the stub watchdog recorded, never
# by a name pattern (a pkill here once took down a runner's own watcher, 21/11).
PIDS="$WORK/pids"
LAST_PORT=""
: > "$PIDS"
cleanup() {
  while read -r pid; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
  done < "$PIDS"
  rm -rf "$WORK"
}
trap cleanup EXIT

checks=0; failed=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); failed=$((failed + 1)); printf '  FAIL %s\n' "$*"; }

# THE SCRATCH-HOME RULE, in the one place every test that gives a node a home agrees on it
# (scripts/lib/scratch-home.sh). The hand-written comparison that stood here was WRONG: the land gate's own
# discriminator runs every row with HOME and WASM_AGENT_HOME set to the SAME scratch directory (the node rewrites
# HOME from WASM_AGENT_HOME at startup, so inside a node they are equal by construction), and refusing that
# refused the GATE rather than a real node - measured 21/11, the landing blocked with "must be a scratch home".
. "$ROOT/scripts/lib/scratch-home.sh"
# AND THE HOME THIS TEST GIVES ITS NODES IS ONE IT MADE, under a root the shared rule found outside the operator
# store (scripts/test-fast-watchdog.sh does the same). The caller's WASM_AGENT_HOME is never adopted: the land
# gate's discriminator sets HOME and WASM_AGENT_HOME to the same scratch directory, and a test that acted there
# would act in whatever home the caller named.
scratch_root="$(wa_scratch_root test-one-commit)" || exit 2
mkdir -p "$scratch_root"
SCRATCH_HOME="$(mktemp -d "$scratch_root/home.XXXXXX" 2>/dev/null)" || { echo "REFUSED one-commit: a scratch home could not be made under $scratch_root" >&2; exit 2; }
wa_scratch_home_guard "$SCRATCH_HOME" || exit 2


# THE PARTS TREE: a commit's declared parts, the shape scripts/deploy-shipped.json declares and deploy.sh ships. Only
# the files this row needs, declared in the same file the real tree uses, so the rows below exercise the REAL
# declaration reader (scripts/lib/shipped-set.mjs) and not a list written for the test.
make_parts() { # dir id [unreadable-part] [parts-commit|nogit]
  local dir="$1" id="$2" broken="${3:-}" stamp="${4:-1111111111111111111111111111111111111111}"
  mkdir -p "$dir/ui/fonts" "$dir/scripts/lib" "$dir/config" "$dir/skills/one-commit"
  for name in index.html app.js components.js style.css render.wasm manifest.webmanifest service-worker.js icon-192.png icon-512.png; do
    printf '%s %s\n' "$id" "$name" > "$dir/ui/$name"
  done
  printf '/* %s fonts.css */\n@font-face { font-family: "JetBrains Mono"; src: url("fonts/JetBrainsMono-Regular.ttf") format("truetype"); }\n' "$id" > "$dir/ui/fonts.css"
  for face in waIcons-Regular.ttf JetBrainsMono-Regular.ttf JetBrainsMono-Bold.ttf OFL-JetBrainsMono.txt LICENSE-SymbolsNerdFont-MIT.txt; do
    printf '%s %s\n' "$id" "$face" > "$dir/ui/fonts/$face"
  done
  printf '#!/bin/sh\n# %s deploy.sh\necho %s\n' "$id" "$id" > "$dir/scripts/deploy.sh"
  printf '#!/bin/sh\n# %s on-stale\necho %s\n' "$id" "$id" > "$dir/scripts/on-stale.sh"
  chmod +x "$dir/scripts/deploy.sh" "$dir/scripts/on-stale.sh"
  printf '%s components\n' "$id" > "$dir/components.lock"
  printf '%s keys\n' "$id" > "$dir/config/release-keys.txt"
  printf -- '---\nname: one-commit\ndescription: %s\n' "$id" > "$dir/skills/one-commit/SKILL.md"
  for part in scripts/deploy.sh scripts/on-stale.sh scripts/verify-install.sh components.lock config/release-keys.txt; do
    case "$part" in
      scripts/verify-install.sh) cp -f "$ROOT/scripts/verify-install.sh" "$dir/$part" ;;
    esac
  done
  # THE DECLARATION, and the two owners it names: the list of parts and the manifest writer.
  cat > "$dir/scripts/deploy-shipped.json" <<JSON
{
  "schema": 1,
  "files": ["scripts/deploy.sh", "scripts/on-stale.sh", "scripts/verify-install.sh", "components.lock", "config/release-keys.txt"],
  "globs": [],
  "wave_closure_files": []
}
JSON
  cp -f "$ROOT/scripts/upgrade.sh" "$dir/scripts/upgrade.sh"
  cp -f "$ROOT"/scripts/lib/*.sh "$dir/scripts/lib/"
  cp -f "$ROOT/scripts/lib/shipped-set.mjs" "$dir/scripts/lib/shipped-set.mjs"
  # WHICH COMMIT THESE PARTS ARE (amend 1). A release bundle has no .git, so it carries parts-commit.txt; a
  # checkout answers with its HEAD instead (`nogit`), and then the declared parts must also be unmodified.
  [ "$stamp" = "nogit" ] || printf '%s\n' "$stamp" > "$dir/parts-commit.txt"
  # THE PART THAT CANNOT BE READ (scenario 3): present in the declaration, unreadable for this user.
  [ -n "$broken" ] && chmod 000 "$dir/$broken"
  return 0
}

# A CANDIDATE THAT NAMES A GIVEN COMMIT (scenario 5: a real checkout as the parts tree, whose HEAD is what the
# program must be). The bytes are the common stub; only --build-info's commit= differs.
make_candidate() { # path commit
  local path="$1" commit="$2"
  sed "s/commit=[0-9a-f][0-9a-f]*/commit=$commit/" "$CANDIDATE" > "$path"
  chmod +x "$path"
  cp -f "$path" "${path%/*}/wa-term" 2>/dev/null || true
}

# THE INSTALL AS THE OLD COMMIT LEFT IT: scripts from another commit, and a record that names the old commit.
install_with_old_scripts() { # name -> echoes the install dir
  local inst
  inst="$(install_for "$1")"
  mkdir -p "$inst/scripts"
  printf '#!/bin/sh\n# OLD commit deploy.sh\necho OLD\n' > "$inst/scripts/deploy.sh"
  printf '#!/bin/sh\n# OLD commit on-stale\necho OLD\n' > "$inst/scripts/on-stale.sh"
  printf '%s\n' "$inst"
}

verify_json() { # <install> [deploy-root] -> the verifier's checks as "status<TAB>name" lines
  # THE SAME SCRATCH INSTALL AND HOME IN BOTH CALLS. Without WA_INSTALL_DIR the verifier asks the machine where its
  # node lives and reads the REAL install - measured: the second call of this row did exactly that and compared the
  # operator's install with a scratch tree. A row never reads the real install.
  local inst="$1" root="${2:-}"
  if [ -n "$root" ]; then
    env WA_DEPLOY_ROOT="$root" WA_INSTALL_DIR="$inst" WA_PORT="8799" \
      WASM_AGENT_HOME="$SCRATCH_HOME" WA_HOME_BEFORE_OVERRIDE="$SCRATCH_HOME" PATH="$STUB:$PATH" \
      bash "$inst/scripts/verify-install.sh" --json 2>/dev/null \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(r["status"]+"\t"+r["name"]) for r in d["results"]]'
    return 0
  fi
  env -u WA_DEPLOY_ROOT -u WASM_AGENT_LUA_ROOT \
    WA_INSTALL_DIR="$inst" WA_PORT="8799" \
    WASM_AGENT_HOME="$SCRATCH_HOME" WA_HOME_BEFORE_OVERRIDE="$SCRATCH_HOME" \
    PATH="$STUB:$PATH" \
    bash "$inst/scripts/verify-install.sh" --json 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(r["status"]+"\t"+r["name"]) for r in d["results"]]'
}

# THE CANDIDATE: it names its own build (upgrade.sh refuses a candidate that cannot) and answers --version.
# THE CANDIDATE IS ALSO THE NODE: it names its own build (upgrade.sh refuses a candidate that cannot), and
# when upgrade.sh STARTS it ('serve') it listens on the port this script gave it. The listener is not
# decoration: upgrade.sh keeps the install only when the pid on the port is the pid it recorded, so a stub
# that exits would take the release for a failure and roll it back - the UI copy runs before that, but the
# rollback would then restore the .pre-upgrade files and hide what was just installed.
CANDIDATE="$WORK/candidate"
cat > "$CANDIDATE" <<'WASH'
#!/bin/sh
case "$1" in
  --build-info) printf 'version=9.9.9\ncommit=1111111111111111111111111111111111111111\ntree=2222222222222222222222222222222222222222\ndirty=false\nsource=git\nbuilt_epoch=1795000000\nancestors=1\nancestors_complete=true\n' ;;
  --version) echo 'wasm-agent 9.9.9' ;;
  serve)
    port=''
    while [ $# -gt 0 ]; do case "$1" in --port) shift; port="${1:-}" ;; esac; shift; done
    exec python3 -c "
import http.server, sys
port = int(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{\"ok\":true,\"build\":\"9.9.9\"}'
        self.send_response(200); self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
" "$port" ;;
  *) exit 0 ;;
esac
WASH
chmod +x "$CANDIDATE"
HASH="$(sha256sum < "$CANDIDATE" | awk '{print $1}')"
# AND THE TWO PROGRAMS upgrade.sh REFUSES WITHOUT (term_program_missing / operations_supervisor_missing): `wa` runs
# them from beside itself, so a candidate with neither is not an installable candidate - the same pair rule the
# 27/11 and 29/11 failures were about.
for program in wa-term wa-operations-supervisor; do
  cp -f "$CANDIDATE" "$WORK/$program"
  chmod +x "$WORK/$program"
done

# THE NODE-FACING STEPS, stubbed: curl answers /health (what wait_health reads) and the pid/port probes answer
# nothing, so the script reaches its UI copy and its restart without a node, a sentinel or a watchdog.
STUB="$WORK/bin"
mkdir -p "$STUB"
# The idle gate reads the node's own /health: a worker that keeps REPORTING is doing work, so the upgrade
# waits for it (and this test would wait 900 s for a worker it never described). The same fixture
# scripts/test-upgrade-idle.sh uses: an idle node with a live worker.
cat > "$STUB/curl" <<'SH'
#!/bin/sh
printf '%s' '{"ok":true,"build":"9.9.9","node_state":{"busy_threads":0,"queue":0,"state":"idle"},"subagents":{"active":0,"queued":0,"running":0},"runs":[],"queue":0,"worker":"alive"}'
SH
chmod +x "$STUB/curl"

# THE WATCHDOG IS STUBBED, because the switch is its job and a node cannot replace itself: with WA_WATCHDOG=1
# upgrade.sh hands the swap to it and this stub starts the new node on the harness's port, exactly as the real
# one does - the pid recorded in <home>/kernel.pid must be the pid LISTENING, which is what upgrade.sh checks.
make_watchdog() { # install-dir
  cat > "$1/wa-watchdog" <<'WSH'
#!/bin/sh
case "$1" in
  swap)
    binary="$2"
    home=''
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --home) shift; home="${1:-}" ;;
        --sha256|--wait-ms) shift ;;
      esac
      shift
    done
    [ -n "$home" ] || exit 2
    mkdir -p "$home"
    # THE REAL WATCHDOG STOPS THE OLD KERNEL before the new one takes the port (that is what makes the listener
    # check meaningful), so the stub does too: the pid it stops is the one the install recorded, never a pattern.
    old=''
    [ -f "${binary%/*}/serve.pid" ] && old="$(tr -d '[:space:]' < "${binary%/*}/serve.pid")"
    [ -n "$old" ] && kill "$old" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      ss -ltn 2>/dev/null | grep -q ":${WA_TEST_PORT:-1} " || break
      sleep 0.1
    done
    "$binary" serve --port "${WA_TEST_PORT:-1}" >/dev/null 2>&1 &
    echo $! >> "${WA_TEST_PIDS:-/dev/null}"
    echo $! > "$home/kernel.pid"
    # WAIT FOR THE PORT TO LISTEN - not for curl. curl is stubbed in this harness (it answers the idle gate),
    # so asking it would report "up" before the new kernel ever bound, and upgrade.sh would then find no pid on
    # the port and roll back the UI it had just installed. The kernel's own socket table is the answer.
    for _ in $(seq 1 100); do
      if ss -ltn 2>/dev/null | grep -q ":${WA_TEST_PORT:-1} "; then exit 0; fi
      sleep 0.1
    done
    exit 1 ;;
  *) exit 0 ;;
esac
WSH
  chmod +x "$1/wa-watchdog"
}

install_for() { # name -> echoes the scratch install dir, prepared with a record and the proof cache
  local inst="$WORK/$1"
  mkdir -p "$inst/scripts/lib" "$inst/ui"
  make_watchdog "$inst"
  cp -f "$CANDIDATE" "$inst/wa.candidate"
  chmod +x "$inst/wa.candidate"
  cp -f "$ROOT"/scripts/lib/*.sh "$inst/scripts/lib/"
  # an installed node already on disk: the binary, and ONE asset so the .pre-upgrade backup has something
  cp -f "$CANDIDATE" "$inst/wa"
  cp -f "$CANDIDATE" "$inst/wa-sentinel"
  # THE LUA TREE an install always has: its manifest is a part of the commit (`commit` + one digest per file), and a
  # manifest-less install is exactly what cannot say what it runs.
  mkdir -p "$inst/lua-core"
  { printf 'capabilities 0000000000000000000000000000000000000000000000000000000000000000\n'; printf 'commit 1111111111111111111111111111111111111111\n'; } > "$inst/lua-core/manifest.txt"
  printf 'old index\n' > "$inst/ui/index.html"
  printf 'commit=1111111111111111111111111111111111111111\ntree=2222222222222222222222222222222222222222\ndirty=false\nsha256=%s\n' "$HASH" > "$inst/installed.txt"
  printf '%s\n' "$HASH" > "$inst/.upgrade-proof"
  printf '%s\n' "$inst"
}

run_upgrade() { # install parts-tree [candidate]
  local _cand="${3:-$CANDIDATE}"
  WA_TEST_PORT="$(free_port)"
  # the scenario that asks /health needs the port, and run_upgrade is CALLED in $(...): a variable it sets is a
  # variable of a subshell, so the port travels in a file.
  printf '%s\n' "$WA_TEST_PORT" > "$WORK/last-port"
  # A NODE IS ALREADY RUNNING on it, as on every machine an upgrade is asked for: upgrade.sh reads the listener's
  # pid to stop it and to compare against the pid the watchdog records, and an install with nothing listening
  # takes a different path (start_node) that this test is not about.
  "$1/wa" serve --port "$WA_TEST_PORT" >/dev/null 2>&1 &
  STUB_NODE=$!
  echo "$STUB_NODE" >> "$PIDS"
  printf '%s\n' "$STUB_NODE" > "$1/serve.pid"
  for _ in $(seq 1 50); do
    ss -ltn 2>/dev/null | grep -q ":$WA_TEST_PORT " && break
    sleep 0.1
  done
  env -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY \
    WA_INSTALL_DIR="$1" WA_PORT="$WA_TEST_PORT" WA_SENTINEL_SCRIPTS="$WORK/no-sentinel" \
    WA_WATCHDOG=1 WA_TEST_PORT="$WA_TEST_PORT" WA_TEST_PIDS="$PIDS" \
    WA_IDLE_TIMEOUT=5 WA_UPGRADE_IDLE_POLL=1 \
    WASM_AGENT_HOME="${RUN_HOME:-$SCRATCH_HOME}" WA_HOME_BEFORE_OVERRIDE="${RUN_HOME:-$SCRATCH_HOME}" \
    PATH="$STUB:$PATH" \
    bash "$2/scripts/upgrade.sh" "$_cand" 2>&1
}

# $SCRATCH_HOME was made and guarded above; nothing here adopts the caller's home.

# ONE FREE PORT for the whole run, asked of the kernel rather than guessed: every upgrade below starts its
# stub node on it, and upgrade.sh's own listener check reads the pid that ends up there.
# A FRESH FREE PORT PER UPGRADE, asked of the kernel rather than guessed. It has to be fresh: upgrade.sh checks
# that the pid LISTENING is the pid its watchdog recorded, so a stub node left over from an earlier case on a
# shared port made the next switch look like a failure and rolled the UI back.
free_port() {
  local port
  port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  [ -n "$port" ] || { echo "REFUSED uifonts: no free port could be measured" >&2; exit 2; }
  printf '%s' "$port"
}


echo "--- 1. an install whose scripts are OLD, upgraded: the scripts become the parts tree's, and the manifest names its commit ---"
PARTS="$WORK/parts-new"
make_parts "$PARTS" new-commit
INST="$(install_with_old_scripts one-commit)"
OUT="$(run_upgrade "$INST" "$PARTS")"
printf '%s\n' "$OUT" | sed 's/^/    /'
SAME=0
for part in scripts/deploy.sh scripts/on-stale.sh; do
  cmp -s "$PARTS/$part" "$INST/$part" && SAME=$((SAME + 1))
done
if [ "$SAME" = 2 ]; then ok "both shipped scripts in the install are the parts tree's bytes"; else bad "the install still holds another commit's scripts (compare against $PARTS): $OUT"; fi
if [ -f "$INST/shipped.txt" ]; then ok "the install writes a parts manifest (shipped.txt)"; else bad "no $INST/shipped.txt after the upgrade"; fi
MANIFEST_COMMIT="$(sed -n 's/^commit //p' "$INST/shipped.txt" 2>/dev/null | head -1)"
if [ "$MANIFEST_COMMIT" = "1111111111111111111111111111111111111111" ]; then ok "the manifest names the commit the candidate reports"; else bad "the manifest names '${MANIFEST_COMMIT:-nothing}', the candidate reports 1111111111"; fi
want="$(sha256sum < "$PARTS/scripts/deploy.sh" | awk '{print $1}')"
got="$(grep ' install scripts/deploy.sh$' "$INST/shipped.txt" 2>/dev/null | awk '{print $1}')"
if [ "$want" = "$got" ]; then ok "scripts/deploy.sh is recorded with the digest of the bytes that are installed"; else bad "the manifest records '$got' for scripts/deploy.sh, the installed bytes hash to $want"; fi
if grep -q ' install skills/' "$INST/shipped.txt"; then bad "a skill is recorded in the install scope (it lives in the config dir)"; else ok "the skills are recorded in the config scope, where the node reads them"; fi
skill_ok=0
for f in "$PARTS"/skills/one-commit/*; do
  rel="skills/one-commit/${f##*/}"
  want="$(sha256sum < "$f" | awk '{print $1}')"
  got="$(grep " config $rel$" "$INST/shipped.txt" 2>/dev/null | awk '{print $1}')"
  [ "$want" = "$got" ] && skill_ok=$((skill_ok + 1))
done
if [ "$skill_ok" -ge 1 ]; then ok "the skills this commit ships are recorded too"; else bad "no skill part in the manifest"; fi


echo "--- 2. verify-install on that install with NO CHECKOUT: the same install rows as with one ---"
rm -f "$INST/runtime-worktree.txt"
NO_TREE="$(verify_json "$INST")"
printf '%s\n' "$NO_TREE" | grep -E 'the install is one commit|shipped scripts/deploy.sh' | sed 's/^/    /'
if printf '%s\n' "$NO_TREE" | grep -q $'^ok\tthe install is one commit'; then ok "with no checkout, the install is judged one commit"; else bad "with no checkout, 'the install is one commit' is not green: $(printf '%s\n' "$NO_TREE" | grep 'the install is one commit')"; fi
if printf '%s\n' "$NO_TREE" | grep -q $'^ok\tshipped scripts/deploy.sh'; then ok "with no checkout, the shipped script row is green against the install's own record"; else bad "with no checkout, the shipped deploy.sh row is not green against the record"; fi
if printf '%s\n' "$NO_TREE" | grep -q 'the install is one commit'; then ok "the row exists at all, rather than being skipped for want of a tree"; else bad "the row vanished with the checkout"; fi
# The same question asked WITH a checkout must give the same answer about the install: a row that flips with a tree
# present is a row that was asking the tree, not the install.
HAVE_TREE="$(verify_json "$INST" "$PARTS")"
A="$(printf '%s\n' "$NO_TREE" | grep -E 'the install is one commit|shipped ')"
B="$(printf '%s\n' "$HAVE_TREE" | grep -E 'the install is one commit|shipped ')"
if [ "$A" = "$B" ]; then ok "the install rows are identical with and without a checkout"; else bad "the install rows changed when a checkout was named (a row is still asking the tree): $(printf '%s\n' "$A") vs $(printf '%s\n' "$B")"; fi


echo "--- 3. a parts tree with a part that cannot be read: the upgrade REFUSES by name, and the old install stays whole ---"
BROKEN="$WORK/parts-broken"
make_parts "$BROKEN" broken-commit scripts/on-stale.sh
INST3="$(install_with_old_scripts broken)"
BEFORE_WA="$(sha256sum < "$INST3/wa" | awk '{print $1}')"
BEFORE_DEPLOY="$(sha256sum < "$INST3/scripts/deploy.sh" | awk '{print $1}')"
OUT3="$(run_upgrade "$INST3" "$BROKEN")"; RC3=$?
printf '%s\n' "$OUT3" | sed 's/^/    /'
case "$OUT3" in
  *'refused(parts_incomplete)'*) ok "the refusal names the state: parts_incomplete" ;;
  *) bad "expected refused(parts_incomplete), got: $OUT3" ;;
esac
case "$OUT3" in
  *'unreadable: scripts/on-stale.sh'*) ok "and names the part it could not read" ;;
  *) bad "the refusal does not name the unreadable part" ;;
esac
[ "$RC3" != 0 ] && ok "the upgrade exits non-zero (rc $RC3)" || bad "the upgrade exited 0 although a part could not be shipped"
AFTER_WA="$(sha256sum < "$INST3/wa" | awk '{print $1}')"
AFTER_DEPLOY="$(sha256sum < "$INST3/scripts/deploy.sh" | awk '{print $1}')"
if [ "$BEFORE_WA" = "$AFTER_WA" ]; then ok "the installed program is untouched"; else bad "the refused upgrade replaced the program anyway"; fi
if [ "$BEFORE_DEPLOY" = "$AFTER_DEPLOY" ]; then ok "the old scripts are still whole (the install is all of one commit, even if it is the old one)"; else bad "the refused upgrade shipped some scripts anyway"; fi
if [ ! -f "$INST3/shipped.txt" ]; then ok "and no manifest was written for an install that did not happen"; else bad "a manifest was written although the upgrade refused"; fi
chmod 755 "$BROKEN/scripts/on-stale.sh" 2>/dev/null || true

echo "--- 4. parts that are another commit's are REFUSED: refused(parts_other_commit) ---"
OTHER="$WORK/parts-other"
make_parts "$OTHER" other-commit "" 2222222222222222222222222222222222222222
INST4="$(install_with_old_scripts other)"
BEFORE4="$(sha256sum < "$INST4/wa" | awk '{print $1}')"
OUT4="$(run_upgrade "$INST4" "$OTHER")"; RC4=$?
printf '%s\n' "$OUT4" | sed 's/^/    /'
case "$OUT4" in
  *'refused(parts_other_commit: binary 1111111111111111111111111111111111111111, parts 2222222222222222222222222222222222222222)'*)
    ok "the refusal names both commits: refused(parts_other_commit: binary X, parts Y)" ;;
  *) bad "expected refused(parts_other_commit) naming binary and parts, got: $OUT4" ;;
esac
[ "$RC4" != 0 ] && ok "and the upgrade exits non-zero (rc $RC4)" || bad "a parts tree of another commit was installed"
[ "$(sha256sum < "$INST4/wa" | awk '{print $1}')" = "$BEFORE4" ] && ok "the installed program is untouched" || bad "the refused upgrade replaced the program anyway"
[ ! -f "$INST4/shipped.txt" ] && ok "and no manifest was written" || bad "a manifest was written for an install that never happened"

echo "--- 5. a checkout whose DECLARED part is modified is REFUSED: refused(parts_dirty) ---"
DIRTY="$WORK/parts-dirty"
make_parts "$DIRTY" dirty-commit "" nogit
( cd "$DIRTY" && git init -q . && git add -A \
    && git -c user.email=row@example.invalid -c user.name='one commit row' commit -q -m 'the parts of this commit' ) \
  || bad "the dirty scenario could not make its parts checkout"
DHEAD="$(git -C "$DIRTY" rev-parse HEAD)"
make_candidate "$WORK/candidate-dirty" "$DHEAD"
printf 'an operator edit that is not in the commit\n' >> "$DIRTY/scripts/on-stale.sh"
INST5="$(install_with_old_scripts dirty)"
BEFORE5="$(sha256sum < "$INST5/wa" | awk '{print $1}')"
OUT5="$(run_upgrade "$INST5" "$DIRTY" "$WORK/candidate-dirty")"; RC5=$?
printf '%s\n' "$OUT5" | sed 's/^/    /'
case "$OUT5" in
  *'refused(parts_dirty)'*) ok "a modified declared part refuses the upgrade: refused(parts_dirty)" ;;
  *) bad "expected refused(parts_dirty), got: $OUT5" ;;
esac
case "$OUT5" in
  *'scripts/on-stale.sh'*) ok "and names the part that is not the commit's bytes" ;;
  *) bad "the refusal does not name the modified part" ;;
esac
[ "$RC5" != 0 ] && ok "and it exits non-zero (rc $RC5)" || bad "a dirty parts tree was installed"
[ "$(sha256sum < "$INST5/wa" | awk '{print $1}')" = "$BEFORE5" ] && ok "the installed program is untouched in this case too" || bad "the refused upgrade replaced the program"
git -C "$DIRTY" checkout -q -- scripts/on-stale.sh 2>/dev/null || true

echo "--- 6. TWO upgrades in a row: the second must not retire the program, the UI or the Lua tree (amend A) ---"
INST6="$(install_with_old_scripts twice)"
OUT6a="$(run_upgrade "$INST6" "$PARTS")"
OUT6b="$(run_upgrade "$INST6" "$PARTS")"
printf '%s\\n' "$OUT6b" | grep -E 'installed the parts of|removed ' | sed 's/^/    /'
SURVIVED=0; MISSING6=""
for f in wa wa-sentinel wa-term wa-operations-supervisor ui/index.html ui/fonts.css ui/fonts/JetBrainsMono-Regular.ttf lua-core/manifest.txt scripts/deploy.sh shipped.txt; do
  if [ -f "$INST6/$f" ]; then SURVIVED=$((SURVIVED + 1)); else MISSING6="$MISSING6 $f"; fi
done
if [ "$SURVIVED" = 10 ]; then
  ok "after the SECOND upgrade the four programs, the UI, lua-core/manifest.txt, a shipped script and the manifest are all still there (10/10)"
else
  bad "the second upgrade removed install parts ($SURVIVED/10 present; missing:$MISSING6): a removal set built from the declared list alone deletes the program"
fi
HEALTH6="$(python3 -c 'import sys,urllib.request; print(urllib.request.urlopen("http://127.0.0.1:%s/health" % sys.argv[1], timeout=3).read().decode()[:80])' "$(cat "$WORK/last-port" 2>/dev/null)" 2>/dev/null)"
case "$HEALTH6" in *'ok'*) ok "and the node answers on its port after the second upgrade: $HEALTH6" ;; *) bad "the node did not answer after the second upgrade (port $(cat "$WORK/last-port" 2>/dev/null)): $HEALTH6" ;; esac
echo "--- 7. the FIRST upgrade does not litter the home with copies of identical skills (amend B) ---"
RUN_HOME="$(mktemp -d "$scratch_root/home.XXXXXX")"
mkdir -p "$RUN_HOME/.wasm-agent/skills/one-commit"
cp -f "$PARTS/skills/one-commit/SKILL.md" "$RUN_HOME/.wasm-agent/skills/one-commit/SKILL.md"
INST7="$(install_with_old_scripts firstrun)"
OUT7="$(run_upgrade "$INST7" "$PARTS")"
KEPT7="$(find "$RUN_HOME/.wasm-agent" -name '*.kept-*' 2>/dev/null | head -3 | tr '\\n' ' ')"
if [ -z "$KEPT7" ]; then ok "a skill byte-identical to the one being shipped is neither kept nor staged (no *.kept-* in the home)"; else bad "the first upgrade littered the home with copies of identical skills: $KEPT7"; fi
printf 'the operator edited this skill\\n' >> "$RUN_HOME/.wasm-agent/skills/one-commit/SKILL.md"
OUT7b="$(run_upgrade "$INST7" "$PARTS")"
printf '%s\\n' "$OUT7b" | grep 'kept the file' | sed 's/^/    /'
KEPT_DIR="$(find "$RUN_HOME/.wasm-agent/kept" -path '*skills/one-commit/SKILL.md' 2>/dev/null | head -1)"
if [ -n "$KEPT_DIR" ]; then ok "an EDITED skill is kept, outside skills/: ${KEPT_DIR#$RUN_HOME/.wasm-agent/}"; else bad "an edited skill was not kept anywhere"; fi
INSIDE="$(find "$RUN_HOME/.wasm-agent/skills" -name '*.kept-*' 2>/dev/null | head -3 | tr '\\n' ' ')"
if [ -z "$INSIDE" ]; then ok "and nothing named *.kept-* is left inside skills/ (a skill is a directory with a SKILL.md; a copy there is carried forward by every later cp -R)"; else bad "kept copies were left inside skills/: $INSIDE"; fi
echo "--- 8. a part the new commit no longer declares is removed, and said (amend 3) ---"
PARTS2="$WORK/parts-v2"
make_parts "$PARTS2" v2-commit
python3 - "$PARTS2" <<'PYJSON'
import json,sys,os
root=sys.argv[1]
p=os.path.join(root,'scripts','deploy-shipped.json')
info=json.load(open(p))
info['files']=[f for f in info['files'] if f != 'scripts/on-stale.sh']
json.dump(info, open(p,'w'), indent=2)
os.remove(os.path.join(root,'scripts','on-stale.sh'))
PYJSON
OUT8="$(run_upgrade "$INST6" "$PARTS2")"
printf '%s\\n' "$OUT8" | grep -E 'removed |installed the parts of' | sed 's/^/    /'
if [ ! -f "$INST6/scripts/on-stale.sh" ]; then ok "the script this commit no longer declares is gone from the install"; else bad "a part the new commit dropped is still on disk"; fi
case "$OUT8" in *'removed scripts/on-stale.sh'*) ok "and the log names it: removed scripts/on-stale.sh" ;; *) bad "the removal was silent" ;; esac
SURVIVED8=0
for f in wa wa-term ui/index.html lua-core/manifest.txt scripts/deploy.sh; do [ -f "$INST6/$f" ] && SURVIVED8=$((SURVIVED8 + 1)); done
[ "$SURVIVED8" = 5 ] && ok "and the removal pass kept the program, the UI, the Lua tree and the shipped scripts" || bad "the removal pass took more than the dropped script ($SURVIVED8/5)"

rm -rf "$WORK"
trap - EXIT
if [ "$failed" -eq 0 ]; then echo "an install is one commit: ok ($checks checks)"; exit 0; fi
echo "an install is one commit: FAILED ($checks checks, $failed failed)"
exit 1

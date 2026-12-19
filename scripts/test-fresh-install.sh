#!/usr/bin/env bash
# Fixture suite for `scripts/verify-fresh-install.sh` - the release's install proof.
#
# WHY THIS ROW EXISTS (Fable 22/11, Victor 23/11): the prover is what makes "a release installs its own published
# bundle" a fact rather than a paragraph, so its own refusals have to be proven OFFLINE, before a real cut pays
# for them. This row builds a whole PUBLIC CHANNEL out of local files - the index, the front door's core and the
# libs it sources, the trusted keys that travel with the core, two signed bundles, and a previous release to
# upgrade from - points the prover at it with --base file://DIR, and checks every line it answers.
#
# WHAT IT PROVES: the three proofs on a good channel (fresh and upgrade proved, the arm64 and desktop lines as
# NAMED not_proved), the transcript that carries the signature and the installer pin, the updater's own --check,
# and the refusals: a malformed index entry, a foreign schema, an unparseable index, an unreachable index, a commit
# the channel does not publish, a tampered bundle member, a release with no signature beside it, and a core whose
# hash is not the entry's installer pin. Every failing case also proves the scratch directory is KEPT.
#
# WHAT THE MEMBER CASES NOW GUARANTEE (12/12): a bundle missing one of its own programs is refused BY THAT PROGRAM'S
# NAME - wa-term at the plain verb (plain_verb_error), wa-operations-supervisor at the one operation
# (operation_failed) - and those two are judged BEFORE the updater, so the refusal cannot be the updater's instead.
# Case 5d pins the order with a bundle whose updater is broken as well: that fixture says which question came first
# in any environment, and it is the case a reordering of scripts/verify-fresh-install.sh breaks.
#
# The bundle's binaries are THIS NODE'S OWN wa (WA_BIN, or wa on PATH): bootstrap.sh asks the candidate to report
# its own build and refuses a bundle whose bytes name another commit, so a stand-in would prove nothing. The two
# fixture releases therefore carry the same binary and differ in tag, manifest and a member - which exercises the
# update path, not a commit transition (a second real commit's binary does not exist on a test machine).
#
#   WA_BIN=/path/to/wa bash scripts/test-fresh-install.sh
set -o pipefail
# A NAMED SKIP, never a silent pass: the prover installs and runs a LINUX ELF bundle, so a host that is not Linux
# cannot prove anything here - and a row that quietly passed on such a host would say the proof had been made.
if [ "$(uname -s)" != Linux ]; then
  printf 'SKIP: the install proof runs a Linux bundle; this host is %s\n' "$(uname -s)"
  exit 0
fi
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PROVER="$ROOT/scripts/verify-fresh-install.sh"
tmpdir="$TMPDIR"; [ -n "$tmpdir" ] || tmpdir=/tmp
T=$(mktemp -d "$tmpdir/wa-fresh-install-test.XXXXXX") || { printf 'FAIL tmpdir_unavailable: cannot create a temp dir under %s\n' "$tmpdir" >&2; exit 1; }
trap 'rm -rf "$T"' EXIT
# A TMPDIR on a noexec mount makes every "the candidate runs" check a false failure (31/10: a 256M noexec /tmp
# produced 13 confusing FAILs and no clue). Refuse by name, with the remedy.
if ! ( cp /bin/true "$T/.exec-probe" && "$T/.exec-probe" ) >/dev/null 2>&1; then
  printf 'FAIL tmpdir_noexec: %s cannot execute a file; set TMPDIR to a normal filesystem (not a noexec mount)\n' "$T" >&2
  exit 1
fi
rm -f "$T/.exec-probe"
# The installer writes its config under WASM_AGENT_HOME when set, and this row hands the prover a scratch HOME of
# its own: the operator's store must not be reachable through the environment.
unset WASM_AGENT_HOME WA_INSTALL_DIR WA_INSTALL_BASE WA_INSTALL_REF WA_LINUX_RELEASE_INDEX_URL
pass=0; failed=0
ok()  { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad() { failed=$((failed+1)); printf 'FAIL %s\n' "$1"; if [ -n "$2" ]; then printf '%s\n' "$2" | tail -8 | sed 's/^/     /'; fi; }

# ---- the binary a bundle carries, and the target this machine installs -----------------------------------
BIN="$WA_BIN"
[ -n "$BIN" ] || BIN="$(command -v wa 2>/dev/null)"
[ -n "$BIN" ] && [ -x "$BIN" ] || { printf 'FAIL wa_binary_missing: set WA_BIN to a wa binary (fast.sh exports it)\n' >&2; exit 1; }
INFO="$(cd "$T" && "$BIN" --build-info 2>/dev/null)" || INFO=""
COMMIT="$(printf '%s\n' "$INFO" | sed -n 's/^commit=//p' | head -1)"
case "$COMMIT" in
  [0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
  *) printf 'FAIL wa_binary_cannot_name_its_build: %s answered no commit from --build-info; a bundle built around it would prove nothing\n' "$BIN" >&2; exit 1 ;;
esac
[ "$(printf '%s' "$COMMIT" | wc -c | tr -d ' ')" = 40 ] || { printf 'FAIL wa_binary_commit_not_full: --build-info answered %s\n' "$COMMIT" >&2; exit 1; }
SHORT="$(printf '%.12s' "$COMMIT")"
case "$(uname -m)" in
  aarch64|arm64) TARGET=aarch64-unknown-linux-musl ;;
  *) TARGET=x86_64-unknown-linux-musl ;;
esac
NODEV=24.22.1
SENTINEL="$(dirname "$BIN")/wa-sentinel"
[ -x "$SENTINEL" ] || SENTINEL=""
# THE OTHER MEMBERS travel beside wa in a real bundle (scripts/lib/node-binaries.sh WA_BUNDLE_MEMBERS): the wa this
# fixture installs is main's, and it needs wa-term beside it (term_program_missing otherwise, measured 01/12).
. "$ROOT/scripts/lib/node-binaries.sh" || { printf 'FAIL node_binaries_lib: scripts/lib/node-binaries.sh cannot be loaded\n' >&2; exit 1; }

# ---- one signed release ---------------------------------------------------------------------------------
# mkbundle <dir> <wa_version> [member] -> the archive beside <dir> plus its manifest sha, on stdout
mkbundle() {
  local dir="$1" version="$2" tamper="$3"
  mkdir -p "$dir/ui" "$dir/scripts/linux" || return 1
  cp "$BIN" "$dir/wa" || return 1
  # THE STAND-IN SENTINEL IS NEVER wa ITSELF (measured 01/12 18:47Z): `wa status` asks `wa-sentinel status`
  # (lua/core/status.lua), so a copy of wa there answered by running `wa status` again - a fork chain in every scratch
  # install, load 56 on 16 cores. With no real sentinel beside WA_BIN the stand-in is a real ELF that answers nothing.
  if [ -n "$SENTINEL" ]; then cp "$SENTINEL" "$dir/wa-sentinel"; else cp "$(type -P true)" "$dir/wa-sentinel"; fi || return 1
  # Shaped like scripts/release-linux.sh: members= names every WA_BUNDLE_MEMBERS sibling, each carried. Tamper
  # no-<member>: the member absent from the archive and from members= (no-wa-term: no members= line, today's shape).
  # Tamper unshipped-<member>: members= names it and the archive does not carry it (the installer must refuse).
  # Tamper broken-updater: the bundle's own scripts/install.sh refuses everything, so `wa update --check` cannot
  # answer current and the case that uses it pins the PROVER'S ORDER (the plain verbs are judged before the updater).
  # Several tampers may be named at once, comma separated - no-wa-term,broken-updater is the order case.
  local member members="wa" absent absent_list missing="" break_updater=0
  absent_list="$(printf '%s' "$tamper" | tr ',' ' ')"
  for absent in $absent_list; do
    case "$absent" in
      no-*|unshipped-*) missing="$missing $absent" ;;
      broken-updater) break_updater=1 ;;
    esac
  done
  for member in $WA_BUNDLE_MEMBERS; do
    case " $missing " in *" no-$member "*) ;; *) members="$members $member" ;; esac
    [ "$member" = wa-sentinel ] && continue
    case " $missing " in *" no-$member "*|*" unshipped-$member "*) continue ;; esac
    [ -x "$(dirname "$BIN")/$member" ] \
      || { printf 'FAIL fixture_member_absent: %s is not beside WA_BIN (%s); build it (cargo build -p %s)\n' "$member" "$BIN" "$member" >&2; return 1; }
    cp "$(dirname "$BIN")/$member" "$dir/$member" || return 1
  done
  printf '<html>fixture ui %s</html>\n' "$version" > "$dir/ui/index.html" || return 1
  # THE UPDATER travels in the bundle, which is what makes the upgrade proof possible: the installed node updates
  # itself with the bytes it was installed with.
  cp "$ROOT/scripts/install.sh" "$dir/scripts/install.sh" || return 1
  chmod +x "$dir/scripts/install.sh" || return 1
  # THE NEGATIVE CASE OF THE REAL-HOME ASSERTION (job 3): an updater that writes the operator home and then says
  # nothing. It is a legitimate bundle member as far as the install is concerned, so only the prover assertion can
  # see it - which is exactly what must be proved here.
  if [ "$tamper" = writes-real-home ]; then
    cat > "$dir/scripts/install.sh" <<'SH'
#!/bin/sh
printf 'written by a release whose updater does not know which home it is in\n' >> "${WA_FRESH_REAL_HOME:?}/.profile"
exit 0
SH
    chmod +x "$dir/scripts/install.sh" || return 1
  fi
  # THE UPDATER THAT CANNOT READ THE CHANNEL (12/12): the fixture that pins the prover's ORDER. A node whose own
  # plain verb prints an error must be refused there, not at the updater - and this one's updater fails too, so the
  # refusal name says which question came first in ANY environment, not only on a machine where the update check
  # happens to fail. The sums are taken after this, so the bundle is internally consistent.
  if [ "$break_updater" = 1 ]; then
    cat > "$dir/scripts/install.sh" <<'SH'
#!/bin/sh
printf 'install: this updater cannot read the channel\n' >&2
exit 1
SH
    chmod +x "$dir/scripts/install.sh" || return 1
  fi
  ( cd "$dir" && find . -type f ! -name files.sha256 -printf '%P\n' | LC_ALL=C sort | while read -r f; do sha256sum -- "$f"; done ) > "$dir/files.sha256" || return 1
  printf 'schema=wa-linux-bundle/1\nsource_commit=%s\ntarget_triple=%s\nnode_version=%s\nwa_version=%s\nfiles_sha256=%s\n' \
    "$COMMIT" "$TARGET" "$NODEV" "$version" "$(sha256sum "$dir/files.sha256" | cut -d' ' -f1)" > "$dir/bundle.manifest" || return 1
  # no-wa-term is TODAY'S PUBLIC SHAPE (no members= line at all); any other no-<member> is a list that leaves it out.
  [ "$tamper" = evil-name ] && members="$members wa-x/../../.bashrc"
  case " $missing " in *" no-wa-term "*) ;; *) printf 'members=%s\n' "$members" >> "$dir/bundle.manifest" || return 1 ;; esac
  [ "$tamper" = member ] && printf 'tampered after the sums were taken\n' >> "$dir/ui/index.html"
  # The fixture installs from local files, so use fast compression for its archives.
  tar -C "$(dirname "$dir")" -cf - "$(basename "$dir")" | gzip -1 > "$dir.tar.gz" || return 1
  sha256sum "$dir/bundle.manifest" | cut -d' ' -f1
}

# ---- the channel a fresh machine reads ----------------------------------------------------------------
# mkbase <root> -> the front door's own layout: <root>/main and <root>/<commit> hold what scripts/install.sh
# fetches (the index, the core, the libs it sources and the trusted keys that travel with it).
mkbase() {
  local root="$1" ref
  for ref in main "$COMMIT"; do
    mkdir -p "$root/$ref/releases" "$root/$ref/scripts/linux" "$root/$ref/scripts/lib" "$root/$ref/config" || return 1
    cp "$ROOT/scripts/linux/bootstrap.sh" "$root/$ref/scripts/linux/bootstrap.sh" || return 1
    # The libs install.sh fetches are read from install.sh's own list (one owner): a lib added there (rollback-pair.sh,
    # 03/12) is in the fixture without a second spelling here.
    local libs; libs=$(sed -n 's/^[[:space:]]*for libfile in \(.*\); do$/\1/p' "$ROOT/scripts/install.sh" | head -1)
    [ -n "$libs" ] || { echo "fresh-install: cannot read install.sh's lib list" >&2; return 1; }
    local lib; for lib in $libs; do cp "$ROOT/scripts/lib/$lib" "$root/$ref/scripts/lib/" || return 1; done
    # THE KEYS TRAVEL WITH THE CORE, which is exactly what v0.1.0-alpha.16 forgot: without this file a fresh
    # machine has no trusted key and every install is refused.
    cp "$ROOT/tests/fixtures/release-sign/keys.txt" "$root/$ref/config/release-keys.txt" || return 1
  done
}
entry() { # TAG MANIFEST ARCHIVE SIZE PIN -> one index entry
  printf '{"tag":"%s","commit":"%s","commit_short":"%s","target":"%s","arch":"x64","manifest_sha256":"%s","url":"file://%s","size":%s,"node_version":"%s","built_utc":"2026-11-23T00:00:00Z","installer_sha256":"%s"}' \
    "$1" "$COMMIT" "$SHORT" "$TARGET" "$2" "$3" "$4" "$NODEV" "$5"
}
write_index() { # ROOT NEW_ENTRY PREV_ENTRY
  printf '{\n  "schema": "wasm-agent-linux-release-index",\n  "schema_version": 1,\n  "notes": "newest first",\n  "releases": [\n    %s,\n    %s\n  ]\n}\n' "$2" "$3" > "$1/main/releases/index-linux.json"
}
testsize() { wc -c < "$1" | tr -d ' '; }

# ---- the prover, run on one fixture channel -----------------------------------------------------------
run_proof() { # BASE_ROOT CASE EXTRA... -> stdout+stderr in $out, status in $rc
  local root="$1" case_name="$2"; shift 2
  out=$(bash "$PROVER" --commit "$COMMIT" --base "file://$root" --ref main --root "$T/scratch-$case_name" --timeout 300 "$@" 2>&1)
  rc=$?
}

# ---- 1. a good channel: three proofs, five lines, and a scratch directory that is cleaned up -------------
NEW_DIR="$T/new"; PREV_DIR="$T/prev"
NEW_MANIFEST="$(mkbundle "$NEW_DIR" "0.1.1-fixture")" || { printf 'FAIL fixture_bundle_failed: could not build the fixture bundle\n' >&2; exit 1; }
PREV_MANIFEST="$(mkbundle "$PREV_DIR" "0.1.0-fixture")" || { printf 'FAIL fixture_bundle_failed: could not build the previous bundle\n' >&2; exit 1; }
mkdir -p "$T/rel-new" "$T/rel-prev"
cp "$NEW_DIR.tar.gz" "$T/rel-new/wa-linux-$SHORT.tar.gz"
cp "$PREV_DIR.tar.gz" "$T/rel-prev/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-new" --key A >/dev/null 2>&1 || { printf 'FAIL fixture_signing_failed: the new release was not signed\n' >&2; exit 1; }
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-prev" --key A >/dev/null 2>&1 || { printf 'FAIL fixture_signing_failed: the previous release was not signed\n' >&2; exit 1; }
mkbase "$T/base" || { printf 'FAIL fixture_channel_failed: could not build the fixture channel\n' >&2; exit 1; }
PIN="$(sha256sum "$T/base/$COMMIT/scripts/linux/bootstrap.sh" | cut -d' ' -f1)"
write_index "$T/base" \
  "$(entry "v0.1.1-fixture" "$NEW_MANIFEST" "$T/rel-new/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-new/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"

out=$(bash "$PROVER" --help 2>&1); rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q -- '--commit' && ok '--help prints the usage and exits 0' || bad 'usage' "$out"

# A LITERAL SUBSTRING TEST THAT DOES NOT TRIP OVER pipefail (02/12): this suite runs `set -o pipefail`, and
# `printf ... | grep -q` reports FAILURE when the needle is found early - grep exits, printf gets SIGPIPE, and
# pipefail makes that the pipeline status. Latent since the suite had small transcripts; the deploy leg grew them
# past the pipe buffer and a row that was green went red with the string in front of it. A case pattern matches
# literally when the needle is quoted, runs no child, and cannot depend on a buffer size.
contains() { case "$out" in *"$1"*) return 0 ;; esac; return 1; }
run_proof "$T/base" good
[ "$rc" = 0 ] && ok 'the good channel is proved end to end (exit 0)' || bad 'the good channel was not proved' "$out"
contains "$(printf 'proof\tfresh\t%s\tproved' "$TARGET")" \
  && ok 'the fresh install is a proved line, tab separated, with its target' || bad 'the fresh proof line' "$out"
contains "$(printf 'proof\tupgrade\t%s\tproved' "$TARGET")" \
  && ok 'the upgrade from the previous published bundle is proved' || bad 'the upgrade proof line' "$out"
contains "$(printf 'proof\taarch64\taarch64-unknown-linux-musl\tnot_proved')" \
  && ok 'the arm64 proof is a NAMED not_proved line (this fixture publishes no arm64 bundle)' || bad 'the aarch64 line' "$out"
contains "no aarch64" && ok 'and it says why: the channel publishes no arm64 entry for this commit' || bad 'the aarch64 reason' "$out"
contains "$(printf 'proof\tmacos\t-\tnot_proved')" && ok 'macOS is one not_proved line, never implied coverage' || bad 'the macOS line' "$out"
contains "$(printf 'proof\twindows\t-\tnot_proved')" && ok 'Windows is the other' || bad 'the Windows line' "$out"
contains "proved 3, not proved 3" && ok 'the verdict counts them: fresh, upgrade and the tree-install takeover proved; three not proved' || bad 'the verdict line' "$out"
contains "proof	deploy	$TARGET	proved" && ok 'a deploy.sh-era install record is refused by name and taken over with --adopt (the fourth leg)' || bad 'the deploy proof line' "$out"
contains 'its own update path is its tree deploy' && ok 'and that refusal names the tree deploy as the tree install own path' || bad 'the tree-path sentence' "$out"
contains -- '⧉' && ok 'and hands back a paste-able command in a ⧉ fence' || bad 'the paste-able line' "$out"
contains 'is signed (release-signing-' && ok 'the transcript shows the release signature being verified' || bad 'the signature line' "$out"
contains 'pinned by the index entry' && ok 'and the core being checked against the entry installer pin' || bad 'the installer pin line' "$out"
contains 'wa update --check -> current' && ok 'the updater beside the binary answers --check with current' || bad 'the updater check' "$out"
contains '/health answered ok:true' && ok 'the installed node answered /health' || bad 'the health line' "$out"
if contains 'scratch kept'; then bad 'a successful run kept its scratch directory' "$out"; else ok 'a successful run removed its scratch directory'; fi

# ---- 1b. a developer Lua root in the environment never reaches the installed node (amendment 01/12 17:15:57Z)
# scripts/fast.sh exports WASM_AGENT_LUA_ROOT=<tree> for every row, and a node installed from a release that
# inherits it runs the TREE's Lua instead of the copy in its bundle: measured on 644df553, this row is green bare
# and 14 checks red with that ONE variable added - refused at
#   updater_not_current: the updater beside the binary does not answer 'already runs the newest published bundle'
# (WASM_AGENT_HOME or WASM_AGENT_MANAGED=0 alone change nothing). The prover must drop it for its installed
# bytes, so the whole proof is made again with it exported. THIS CASE FAILS ON THE BASE.
out=$(WASM_AGENT_LUA_ROOT="$ROOT" bash "$PROVER" --commit "$COMMIT" --base "file://$T/base" --ref main \
      --root "$T/scratch-luaroot" --timeout 300 2>&1); rc=$?
[ "$rc" = 0 ] && ok 'a proof under an exported WASM_AGENT_LUA_ROOT still proves the channel: the installed node runs its bundle, not this tree' \
  || bad 'the proof under a developer Lua root' "$out"
contains "$(printf 'proof\tfresh\t%s\tproved' "$TARGET")" \
  && ok 'the fresh install is still a proved line with a developer Lua root exported' || bad 'the fresh proof line under a developer Lua root' "$out"
contains 'wa update --check -> current' \
  && ok 'and the installed updater still answers current with it exported' || bad 'the updater line under a developer Lua root' "$out"

# ---- 2. the two opt-outs are named, never silent --------------------------------------------------------
run_proof "$T/base" skip --no-aarch64 --no-upgrade --no-deploy
[ "$rc" = 0 ] && ok 'a run that opts out still answers 0' || bad 'the opt-out run' "$out"
contains "--no-aarch64 was given" && ok 'the arm64 proof says it was skipped, and by which flag' || bad 'the arm64 skip' "$out"
contains "--no-upgrade was given" && ok 'the upgrade proof says the same' || bad 'the upgrade skip' "$out"
contains "--no-deploy was given" && ok 'and the tree-install takeover does too' || bad 'the deploy skip' "$out"
contains "proved 1, not proved 5" && ok 'and only the fresh install was proved' || bad 'the opt-out verdict' "$out"

# ---- 3. a deliberately broken index entry stops the prover by name --------------------------------------
cp -a "$T/base" "$T/base-broken-entry"
python3 - "$T/base-broken-entry/main/releases/index-linux.json" <<'PY'
import json,sys
path=sys.argv[1]
doc=json.load(open(path))
doc["releases"][0]["manifest_sha256"]="not-a-sha256"
json.dump(doc,open(path,"w"),indent=1)
PY
run_proof "$T/base-broken-entry" broken
[ "$rc" = 2 ] && ok 'a malformed entry for this commit is exit 2 (nothing could be decided)' || bad 'a malformed entry' "$out"
printf '%s' "$out" | grep -q 'fresh-install: index_invalid: malformed entry' \
  && ok 'and it is named index_invalid, quoting the entry it refused' || bad 'the index_invalid refusal' "$out"

cp -a "$T/base" "$T/base-schema"
printf '{"schema":"something-else","schema_version":1,"releases":[]}\n' > "$T/base-schema/main/releases/index-linux.json"
run_proof "$T/base-schema" schema
[ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'index_invalid: schema' && ok 'a foreign schema is refused by name' || bad 'the schema refusal' "$out"

cp -a "$T/base" "$T/base-garbage"
printf 'not json at all\n' > "$T/base-garbage/main/releases/index-linux.json"
run_proof "$T/base-garbage" garbage
[ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'index_invalid: not JSON' && ok 'an unparseable index is refused' || bad 'the garbage index refusal' "$out"

cp -a "$T/base" "$T/base-missing"
rm -f "$T/base-missing/main/releases/index-linux.json"
run_proof "$T/base-missing" missing
[ "$rc" = 2 ] && printf '%s' "$out" | grep -q 'channel_unreachable' && ok 'an index that cannot be fetched is channel_unreachable' || bad 'the unreachable index' "$out"

out=$(bash "$PROVER" --commit 0123456789abcdef0123456789abcdef01234567 --base "file://$T/base" --ref main --root "$T/scratch-other" --timeout 300 2>&1); rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'fresh-install: not_published:' \
  && ok 'a commit the channel does not publish is not_published (exit 1): a fresh machine would install another commit' \
  || bad 'the not_published refusal' "$out"

# ---- 4. the signature path: a tampered member, a release with no signature, a core the pin does not name ----
TAMPER_DIR="$T/tamper"
TAMPER_MANIFEST="$(mkbundle "$TAMPER_DIR" "0.1.1-fixture" member)" || bad 'the tampered fixture could not be built'
mkdir -p "$T/rel-tamper"; cp "$TAMPER_DIR.tar.gz" "$T/rel-tamper/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-tamper" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-tamper"
write_index "$T/base-tamper" \
  "$(entry "v0.1.1-fixture" "$TAMPER_MANIFEST" "$T/rel-tamper/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-tamper/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
run_proof "$T/base-tamper" tamper
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'fresh-install: install_failed' && ok 'a bundle whose member differs from its files.sha256 fails the install' || bad 'the tampered bundle' "$out"
printf '%s' "$out" | grep -q 'hash_mismatch' && ok 'and the refusal quotes the core own words (hash_mismatch)' || bad 'the hash_mismatch word' "$out"

cp -a "$T/base" "$T/base-unsigned"
rm -f "$T/rel-new/SHA256SUMS" "$T/rel-new/SHA256SUMS.sig"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-new" --key A --unsigned >/dev/null 2>&1
run_proof "$T/base-unsigned" unsigned
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'release_unsigned' && ok 'a release with no signature beside it installs nothing (release_unsigned)' || bad 'the unsigned release' "$out"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-new" --key A >/dev/null 2>&1

cp -a "$T/base" "$T/base-pin"
WRONG_PIN=0000000000000000000000000000000000000000000000000000000000000000
write_index "$T/base-pin" \
  "$(entry "v0.1.1-fixture" "$NEW_MANIFEST" "$T/rel-new/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-new/wa-linux-$SHORT.tar.gz")" "$WRONG_PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$WRONG_PIN")"
run_proof "$T/base-pin" pin
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'installer_hash_mismatch' \
  && ok 'a core whose hash is not the entry installer pin installs nothing (installer_hash_mismatch)' || bad 'the installer pin refusal' "$out"
[ -d "$T/scratch-pin" ] && ok 'and the failing run kept its scratch directory' || bad 'the kept scratch directory'

# ---- 5. A BUNDLE MISSING A MEMBER (Fable 01/12): the v0.1.3 rehearsal installed, verified and said "current" for a
# bundle with no wa-term, and every command then printed `wa: term_program_missing`. The prover must be red on it,
# at the plain verb - judged before the updater (measured 12/12: with the updater asked first, this refusal came back
# as updater_not_current on the health machine and the row lost the proof it exists for; case 5d pins the order).
NOTERM_DIR="$T/noterm"
NOTERM_MANIFEST="$(mkbundle "$NOTERM_DIR" "0.1.1-fixture" no-wa-term)" || bad 'the no-wa-term fixture could not be built'
mkdir -p "$T/rel-noterm"; cp "$NOTERM_DIR.tar.gz" "$T/rel-noterm/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-noterm" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-noterm"
write_index "$T/base-noterm" \
  "$(entry "v0.1.1-fixture" "$NOTERM_MANIFEST" "$T/rel-noterm/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-noterm/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
run_proof "$T/base-noterm" noterm
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'plain_verb_error: fresh: .wa status.' \
  && ok 'a bundle without wa-term is RED: wa status prints wa: term_program_missing and the prover refuses at the plain verb (plain_verb_error), before it asks the updater' \
  || bad 'the bundle missing wa-term was not refused by plain_verb_error' "$out"
printf '%s' "$out" | grep -q 'term_program_missing' && ok 'and the refusal quotes the node own words (term_program_missing)' || bad 'the term_program_missing word' "$out"

# ---- 5a. A BUNDLE WITHOUT THE SUPERVISOR: wa status is clean, and the one operation is what shows it (Fable 01/12).
NOSUP_DIR="$T/nosup"
NOSUP_MANIFEST="$(mkbundle "$NOSUP_DIR" "0.1.1-fixture" no-wa-operations-supervisor)" || bad 'the no-supervisor fixture could not be built'
mkdir -p "$T/rel-nosup"; cp "$NOSUP_DIR.tar.gz" "$T/rel-nosup/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-nosup" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-nosup"
write_index "$T/base-nosup" \
  "$(entry "v0.1.1-fixture" "$NOSUP_MANIFEST" "$T/rel-nosup/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-nosup/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
run_proof "$T/base-nosup" nosup
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'operation_failed: fresh: an operation' \
  && ok 'a bundle without wa-operations-supervisor is RED: the one operation fails (operation_failed)' \
  || bad 'the bundle missing the supervisor was not refused by operation_failed' "$out"
printf '%s' "$out" | grep -q 'operations_supervisor_missing' && ok 'and the refusal quotes the node own words (operations_supervisor_missing)' || bad 'the operations_supervisor_missing word' "$out"

# ---- 5b. A MANIFEST THAT NAMES A MEMBER THE ARCHIVE DOES NOT CARRY installs nothing (bootstrap: bundle_member_missing).
UNSHIP_DIR="$T/unship"
UNSHIP_MANIFEST="$(mkbundle "$UNSHIP_DIR" "0.1.1-fixture" unshipped-wa-term)" || bad 'the unshipped-wa-term fixture could not be built'
mkdir -p "$T/rel-unship"; cp "$UNSHIP_DIR.tar.gz" "$T/rel-unship/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-unship" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-unship"
write_index "$T/base-unship" \
  "$(entry "v0.1.1-fixture" "$UNSHIP_MANIFEST" "$T/rel-unship/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-unship/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
run_proof "$T/base-unship" unship
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'bundle_member_missing: bundle.manifest names wa-term' \
  && ok 'a manifest naming wa-term with no wa-term in the archive installs nothing (bundle_member_missing)' \
  || bad 'the unshipped member was not refused by the installer' "$out"

# ---- 5c. A MEMBER NAME THAT IS A PATH is refused before any file test (Fable 01/12: the glob let it through).
EVIL_DIR="$T/evil"
EVIL_MANIFEST="$(mkbundle "$EVIL_DIR" "0.1.1-fixture" evil-name)" || bad 'the evil-name fixture could not be built'
mkdir -p "$T/rel-evil"; cp "$EVIL_DIR.tar.gz" "$T/rel-evil/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-evil" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-evil"
write_index "$T/base-evil" \
  "$(entry "v0.1.1-fixture" "$EVIL_MANIFEST" "$T/rel-evil/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-evil/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
run_proof "$T/base-evil" evil
[ "$rc" = 1 ] && printf '%s' "$out" | grep -qF "bundle_member_invalid: bundle.manifest names member 'wa-x/../../.bashrc'" \
  && ok 'a signed manifest naming wa-x/../../.bashrc installs nothing (bundle_member_invalid)' \
  || bad 'the path-shaped member name was not refused' "$out"

# ---- 5d. THE PLAIN VERB IS JUDGED BEFORE THE UPDATER (measured 12/12). main-health's fresh-install row was red three
# times at two commits, refused at updater_not_current for a bundle that was missing wa-term - a node whose every
# command prints `wa: term_program_missing` did not answer "already runs the newest published bundle" on that machine,
# so the refusal named the updater and the row never reached the plain-verb proof it exists for. The prover now runs
# the plain verbs and the one operation BEFORE the updater (scripts/verify-fresh-install.sh, verify_installed), and
# this bundle pins that: it is missing wa-term AND its own updater refuses everything, so a refusal that named the
# updater would say so here in any environment - not only on a machine where the update check happens to fail.
ORDER_DIR="$T/noterm-broken-updater"
ORDER_MANIFEST="$(mkbundle "$ORDER_DIR" "0.1.1-fixture" no-wa-term,broken-updater)" || bad 'the plain-verb-order fixture could not be built'
mkdir -p "$T/rel-order"; cp "$ORDER_DIR.tar.gz" "$T/rel-order/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-order" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-order"
write_index "$T/base-order" \
  "$(entry "v0.1.1-fixture" "$ORDER_MANIFEST" "$T/rel-order/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-order/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$PREV_MANIFEST" "$T/rel-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
run_proof "$T/base-order" order
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'plain_verb_error: fresh: .wa status.' \
  && ok 'a node missing wa-term whose updater is broken as well is still refused at its own plain verb: the plain verbs are judged before the updater' \
  || bad 'the plain verb is not judged before the updater' "$out"
if contains 'updater_not_current'; then bad 'the refusal named the updater for a node whose own command printed an error' "$out"; else ok 'and the refusal does not name the updater'; fi

# ---- 1c. a proof under an operator rendezvous announces nothing to it (amendment 01/12 23:45:36Z, job 7) ------
# The scratch nodes inherited the CALLER environment, which on an operator machine carries
# WASM_AGENT_RENDEZVOUS: six `wa-fresh-proof.*` peers were left registered on the real rendezvous by the lane's
# own proofs. So the prover is run here with a rendezvous of this row's own, and that server must see ZERO
# requests. THIS CASE FAILS ON THE BASE.
RENDEZ_PORT=$(python3 -c 'import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
RENDEZ_LOG="$T/rendezvous-hits.log"; : > "$RENDEZ_LOG"
python3 - "$RENDEZ_LOG" "$RENDEZ_PORT" <<'PY' >/dev/null 2>&1 &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def any(self):
        with open(sys.argv[1], 'a') as f: f.write(self.command + ' ' + self.path + '\n')
        body = b'{"ok":true}'
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    do_GET = any
    do_POST = any
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', int(sys.argv[2])), H).serve_forever()
PY
RENDEZ_PID=$!
for _ in $(seq 1 100); do curl -fsS -m 1 "http://127.0.0.1:$RENDEZ_PORT/ping" >/dev/null 2>&1 && break; sleep 0.1; done
: > "$RENDEZ_LOG"
out=$(WASM_AGENT_RENDEZVOUS="http://127.0.0.1:$RENDEZ_PORT" WASM_AGENT_RELAY="http://127.0.0.1:$RENDEZ_PORT" \
      bash "$PROVER" --commit "$COMMIT" --base "file://$T/base" --ref main --root "$T/scratch-rendezvous" \
      --timeout 300 --no-upgrade --no-aarch64 2>&1); rc=$?
kill "$RENDEZ_PID" 2>/dev/null; wait "$RENDEZ_PID" 2>/dev/null
[ "$rc" = 0 ] && ok 'a proof run under an operator rendezvous still proves the channel' || bad 'the proof under an operator rendezvous' "$out"
if [ -s "$RENDEZ_LOG" ]; then
  bad 'no scratch node registered with the operator rendezvous' "$(cat "$RENDEZ_LOG")"
else
  ok 'and no scratch node announced itself to that rendezvous (0 requests)'
fi

# ---- 5. the operator real home is not this proof's to write (job 3 of the mission) ------------------------
# The 01/12 incident: a scratch install wrote the operator dotfiles, unit, env and fonts, and the prover said
# proved. The prover now snapshots that home and refuses when a leg writes it. This case hands it a fake real
# home and a PREVIOUS bundle whose own updater writes it, so the assertion has to fire (and name the leg).
# THIS CASE FAILS ON THE BASE.
FAKE_REAL="$T/fake-real-home"
mkdir -p "$FAKE_REAL"
printf '# the operator shell start file\n' > "$FAKE_REAL/.profile"
printf '# the operator bashrc\n' > "$FAKE_REAL/.bashrc"
RH_DIR="$T/realhome-prev"
RH_MANIFEST="$(mkbundle "$RH_DIR" "0.1.0-fixture" writes-real-home)" || bad 'the writes-real-home fixture could not be built'
mkdir -p "$T/rel-realhome-prev"
cp "$RH_DIR.tar.gz" "$T/rel-realhome-prev/wa-linux-$SHORT.tar.gz"
python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$T/rel-realhome-prev" --key A >/dev/null 2>&1
cp -a "$T/base" "$T/base-realhome"
write_index "$T/base-realhome" \
  "$(entry "v0.1.1-fixture" "$NEW_MANIFEST" "$T/rel-new/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-new/wa-linux-$SHORT.tar.gz")" "$PIN")" \
  "$(entry "v0.1.0-fixture" "$RH_MANIFEST" "$T/rel-realhome-prev/wa-linux-$SHORT.tar.gz" "$(testsize "$T/rel-realhome-prev/wa-linux-$SHORT.tar.gz")" "$PIN")"
out=$(WA_FRESH_REAL_HOME="$FAKE_REAL" bash "$PROVER" --commit "$COMMIT" --base "file://$T/base-realhome" --ref main \
      --root "$T/scratch-realhome" --timeout 300 --no-aarch64 2>&1); rc=$?
[ "$rc" = 1 ] && ok 'a proof whose install writes the operator real home is refused (exit 1)' || bad 'a prover that wrote the real home still answered' "$out"
printf '%s' "$out" | grep -q 'real_home_written' && ok 'and it is named real_home_written' || bad 'the real_home_written refusal' "$out"
printf '%s' "$out" | grep -q 'real_home_written: upgrade' && ok 'naming the leg that wrote it (the upgrade updater)' || bad 'the leg name in the refusal' "$out"
printf '%s' "$out" | grep -q 'fake-real-home/.profile' && ok 'and the file that moved, by path' || bad 'the changed path in the refusal' "$out"
if printf '%s' "$out" | grep -q "proof.upgrade."; then bad 'a refused proof never prints a proved line for that leg' "$out"; else ok 'and no proved line is printed for it'; fi

# ---- 6. NOTHING OUTLIVES THE ROW: a process whose binary sits under this test's scratch is a leak (the 01/12 storm
# was 58 of them). Counted, then stopped, so a red here never leaves the machine loaded.
leaked=""
for p in $(pgrep -u "$(id -u)" . 2>/dev/null); do
  case "$(readlink "/proc/$p/exe" 2>/dev/null)" in "$T"/*) leaked="$leaked $p" ;; esac
done
[ -z "$leaked" ] && ok 'no process from the scratch installs outlives the row (0 left)' \
  || { bad "processes from the scratch installs outlived the row:$leaked" "$(for p in $leaked; do ps -o pid=,args= -p "$p"; done 2>/dev/null | head -5)"; kill $leaked 2>/dev/null; }

if [ "$failed" = 0 ]; then printf '\nfresh-install-test ok (%d checks)\n' "$pass"; else printf '\nfresh-install-test FAILED (%d passed, %d failed)\n' "$pass" "$failed"; fi
[ "$failed" = 0 ]

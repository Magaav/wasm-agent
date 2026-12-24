#!/usr/bin/env bash
# A tree-less node is updated by the TARGET release's installer, and a -gnu host installs its arch's static -musl row.
#
# THE DEFECT THIS PINS (measured 13/12 on nextcloud: aarch64, glibc 2.31, wa 0.1.1). `wa update nextcloud` ran the
# installer the node's last install had left (scripts/release-install.sh + scripts/lib/node-binaries.sh from 21/11);
# its detection asked for aarch64-unknown-linux-gnu, every release since aa4c7c2a5 (04/12) publishes only static
# -musl rows, and the install refused node_target_unpublished. A fix to installer logic could never reach that node.
#
# WHAT RUNS HERE. The REAL scripts/release-install.sh, installed into a scratch install whose lib is made STALE (its
# detection asks for -gnu, and it predates the musl fallback), against fixture releases served from a local
# directory and signed with the committed TEST key. scripts/upgrade.sh is a stub that records the candidate it was
# handed and refuses, so nothing is ever swapped: the assertion is WHICH installer ran and WHICH row it chose.
# No network, no gh, no peer node.
#
# Rows:
#   1. the stale installer alone (hand-off disabled) refuses a musl-only release - the defect, reproduced;
#   2. the same stale install, the release carrying its kit: the install is handed to the release's own installer,
#      which installs the -musl row;
#   3. a release with no kit (cut before the fix) and an installer whose detection asks for -gnu: the -musl row of
#      the same architecture is installed instead of refusing;
#   4. a release that publishes no row for this host's ARCHITECTURE is refused by name (with and without a kit);
#   5. a kit whose bytes are not the ones the signed SHA256SUMS pins is never run;
#   6. wa_node_triple_for_release, the rule itself; and the kit packs reproducibly.
#
# Usage: bash scripts/test-release-install-target-installer.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/scripts/lib/node-binaries.sh"
KEY="$ROOT/tests/fixtures/release-sign/keys.txt"
SIGNER="$ROOT/scripts/lib/release-fixture-sign.py"
checks=0; failed=0
ok() { checks=$((checks + 1)); if [ "$1" = "1" ]; then printf '  ok   %s\n' "$2"; else failed=$((failed + 1)); printf '  FAIL %s %s\n' "$2" "${3:-}"; fi; }
fail_hard() { echo "test-release-install-target-installer: $*" >&2; exit 1; }

[ -f "$LIB" ] || fail_hard "no $LIB to test"
[ -f "$KEY" ] || fail_hard "no committed test key at $KEY"
command -v python3 >/dev/null 2>&1 || { echo "SKIP test-release-install-target-installer: python3 is needed to sign the fixture releases"; exit 0; }
command -v tar >/dev/null 2>&1 || fail_hard "no tar"

. "$ROOT/scripts/lib/scratch-home.sh" || fail_hard "no scripts/lib/scratch-home.sh"
SCRATCH_ROOT="${TMPDIR:-/tmp}"
case "$SCRATCH_ROOT" in "${HOME:-/nonexistent}"|"${HOME:-/nonexistent}"/*) SCRATCH_ROOT=/tmp ;; esac
W="$(mktemp -d "$SCRATCH_ROOT/wa-release-target-installer-XXXXXX")" || fail_hard "no scratch directory"
trap 'chmod -R u+rwX "$W" 2>/dev/null; rm -rf "$W"' EXIT
HOME_DIR="$W/home"; mkdir -p "$HOME_DIR"
wa_scratch_home_guard "$HOME_DIR" || fail_hard "this test would act on the operator's own node home"

# shellcheck source=/dev/null
. "$LIB" || fail_hard "cannot source $LIB"

HOST_ARCH=x86_64; HOST_MACHINE=3e; OTHER_ARCH=aarch64; OTHER_MACHINE=b7
case "$(uname -m)" in aarch64|arm64) HOST_ARCH=aarch64; HOST_MACHINE=b7; OTHER_ARCH=x86_64; OTHER_MACHINE=3e ;; esac
MUSL="$HOST_ARCH-unknown-linux-musl"; GNU="$HOST_ARCH-unknown-linux-gnu"; FOREIGN="$OTHER_ARCH-unknown-linux-musl"

mkelf() { { printf '\177ELF\002\001\001'; printf '\000\000\000\000\000\000\000\000\000'; printf '\003\000'; printf "\x$2"; printf 'fixture-binary'; } > "$1"; }

# <dir> <commit> <triple> <machine> <with-kit 0|1> -> a signed, musl-only (or foreign-only) release.
make_release() {
  local dir="$1" commit="$2" triple="$3" machine="$4" kit="$5" short="${2:0:12}" xsha xbytes ssha sbytes
  mkdir -p "$dir"
  mkelf "$dir/wa-$triple-$short" "$machine"; mkelf "$dir/wa-sentinel-$triple-$short" "$machine"
  xsha="$(wa_node_sha256 "$dir/wa-$triple-$short")"; xbytes="$(wc -c < "$dir/wa-$triple-$short" | tr -d '[:space:]')"
  ssha="$(wa_node_sha256 "$dir/wa-sentinel-$triple-$short")"; sbytes="$(wc -c < "$dir/wa-sentinel-$triple-$short" | tr -d '[:space:]')"
  cat > "$dir/node-$short.manifest" <<MANIFEST
schema=wasm-agent-node-binaries/1
source_commit=$commit
source_tree=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
codemode=embedded
lua_inputs=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
built_utc=2026-12-13T00:00:00Z
# target wa_sha256 wa_bytes wa-sentinel_sha256 wa-sentinel_bytes
$triple $xsha $xbytes $ssha $sbytes
MANIFEST
  if [ "$kit" = 1 ]; then
    wa_node_installer_pack "$ROOT" "$dir/$(wa_node_installer_asset "$commit")" || fail_hard "could not pack the installer kit"
  fi
  python3 "$SIGNER" "$dir" --key A >/dev/null 2>&1 || fail_hard "could not sign the fixture release $dir"
  [ -f "$dir/SHA256SUMS.sig" ] || fail_hard "the fixture release $dir is not signed"
}

# <install> <mode: stale|gnu> -> a scratch tree-less install whose installer is THIS tree's release-install.sh and
# whose lib is made to ask for -gnu. `stale` also removes the musl fallback, i.e. the lib a node installed before
# this fix carries; `gnu` keeps the fallback and only changes the detection.
make_install() {
  local install="$1" mode="$2" f
  mkdir -p "$install/scripts/lib"
  cp "$ROOT/scripts/release-install.sh" "$install/scripts/release-install.sh"
  for f in node-binaries.sh release-signing.sh download-asset.sh lua-tree.sh service-target.sh; do
    cp "$ROOT/scripts/lib/$f" "$install/scripts/lib/$f"
  done
  {
    printf '\n# FIXTURE: the detection of an installer from before 04/12 - it reads the C library and asks for -gnu.\n'
    printf 'wa_node_target_triple() { printf "%%s\\n" "%s"; }\n' "$GNU"
    if [ "$mode" = stale ]; then
      printf '# FIXTURE: and it predates the musl fallback.\nunset -f wa_node_triple_for_release wa_node_manifest_triples\n'
    fi
  } >> "$install/scripts/lib/node-binaries.sh"
  # upgrade.sh: records the candidate and who ran it, then refuses - nothing is ever swapped.
  cat > "$install/scripts/upgrade.sh" <<'STUB'
#!/usr/bin/env bash
printf 'candidate=%s\nhandoff=%s\nscript=%s\n' "$1" "${WA_RELEASE_INSTALL_HANDOFF:-}" "${WA_UPGRADE_CALLER_SCRIPT:-}" > "$WA_TEST_UPGRADE_RECORD"
if [ -n "${WA_UPGRADE_PARTS_DIR:-}" ]; then
  printf 'stamp=%s\n' "$(cat "$WA_UPGRADE_PARTS_DIR/parts-commit.txt")" >> "$WA_TEST_UPGRADE_RECORD"
  [ "${WA_SOURCE_UI_DIR:-}" = "$WA_UPGRADE_PARTS_DIR/ui" ] && [ -f "$WA_SOURCE_UI_DIR/index.html" ] || exit 2
  cp "$WA_UPGRADE_PARTS_DIR/scripts/upgrade.sh" "$WA_TEST_UPGRADE_RECORD.parts"
fi
echo "upgrade-stub: recorded, refusing on purpose" >&2
exit 1
STUB
  printf 'not a real node\n' > "$install/wa"; chmod +x "$install/wa"
}

# <install> <release base> <commit> [extra env...] -> output in $W/out, exit code echoed, record in $W/upgrade.rec
run_install() {
  local install="$1" base="$2" commit="$3"; shift 3
  rm -f "$W/upgrade.rec"
  env -i HOME="$HOME_DIR" PATH=/usr/local/bin:/usr/bin:/bin WA_INSTALL_DIR="$install" \
    WA_NODE_BINARIES_URL="$base" WA_NODE_RELEASE_REPO=fixture/repo WA_RELEASE_KEYS="$KEY" \
    WA_UPGRADE_PARTS_KEPT=1 WA_TEST_UPGRADE_RECORD="$W/upgrade.rec" "$@" \
    timeout 120 bash "$install/scripts/release-install.sh" "$commit" ${TEST_COVER:+--cover-commit "$TEST_COVER"} > "$W/out" 2>&1
  echo $?
}
recorded() { sed -n "s/^$1=//p" "$W/upgrade.rec" 2>/dev/null; }
has() { grep -qF -- "$1" "$W/out"; }
show() { tr '\n' '|' < "$W/out" | cut -c1-600; }

C1=5555555555555555555555555555555555555555; S1="${C1:0:12}"
make_release "$W/rel-kit" "$C1" "$MUSL" "$HOST_MACHINE" 1
make_release "$W/rel-nokit" "$C1" "$MUSL" "$HOST_MACHINE" 0
make_release "$W/rel-foreign" "$C1" "$FOREIGN" "$OTHER_MACHINE" 0
make_release "$W/rel-foreign-kit" "$C1" "$FOREIGN" "$OTHER_MACHINE" 1

# ---- 1. the defect: a stale installer, on its own, refuses a musl-only release ---------------------------------
make_install "$W/i1" stale
code="$(run_install "$W/i1" "$W/rel-kit" "$C1" WA_RELEASE_INSTALL_OWN=1)"
ok "$([ "$code" != 0 ] && [ ! -f "$W/upgrade.rec" ] && echo 1 || echo 0)" \
  "1. a stale installer (asks for $GNU, no musl fallback) run on its own cannot install the musl-only release" "exit $code: $(show)"
ok "$(has "node_target_unpublished: $GNU" && echo 1 || echo 0)" \
  "   and it refuses node_target_unpublished for $GNU - the refusal measured on nextcloud" "$(show)"

# ---- 2. the same stale install, the release carries its kit: the release's own installer runs ----------------
make_install "$W/i2" stale
code="$(run_install "$W/i2" "$W/rel-kit" "$C1")"
ok "$(has "handing this install to node-$S1's own installer" && echo 1 || echo 0)" \
  "2. the stale installer hands the install to node-$S1's own installer (its kit, from the signed release)" "$(show)"
ok "$([ "$(recorded candidate)" = "$W/i2/node-binaries/$S1/$MUSL/wa-$MUSL-$S1" ] && echo 1 || echo 0)" \
  "   and upgrade.sh is handed the -musl candidate ($MUSL) - a peer whose installer asks for -gnu still updates" \
  "candidate=$(recorded candidate) exit $code: $(show)"
ok "$([ "$(recorded handoff)" = "$W/i2/node-binaries/$S1/installer" ] && echo 1 || echo 0)" \
  "   the process that reached upgrade.sh is the release's installer (WA_RELEASE_INSTALL_HANDOFF names the kit)" "handoff=$(recorded handoff)"
ok "$(cmp -s "$W/i2/node-binaries/$S1/installer/scripts/release-install.sh" "$ROOT/scripts/release-install.sh" \
      && cmp -s "$W/i2/node-binaries/$S1/installer/scripts/lib/node-binaries.sh" "$ROOT/scripts/lib/node-binaries.sh" && echo 1 || echo 0)" \
  "   the kit that ran is the release's bytes, not the stale copy under the install"
ok "$([ "$(grep -c 'handing this install' "$W/out")" = 1 ] && echo 1 || echo 0)" "   the hand-off happens exactly once"
ok "$(has 'upgrade_refused' && [ "$code" = 2 ] && echo 1 || echo 0)" \
  "   the stub upgrade's refusal is the answer (exit 2), so nothing was swapped" "exit $code"

# ---- 3. no kit (a release cut before this fix), installer asks for -gnu: the -musl row is installed -----------
make_install "$W/i3" gnu
code="$(run_install "$W/i3" "$W/rel-nokit" "$C1")"
ok "$(has "carries no installer of its own" && echo 1 || echo 0)" "3. a release without a kit is said to be installed by this node's installer" "$(show)"
ok "$(has "node_target_musl_instead: $GNU is not published; installing $MUSL" && echo 1 || echo 0)" \
  "   the -gnu host is told it gets the static -musl row" "$(show)"
ok "$([ "$(recorded candidate)" = "$W/i3/node-binaries/$S1/$MUSL/wa-$MUSL-$S1" ] && echo 1 || echo 0)" \
  "   and upgrade.sh is handed the -musl candidate instead of a refusal" "candidate=$(recorded candidate) exit $code: $(show)"

# ---- 4. a release with no row for this host's ARCHITECTURE is refused by name -------------------------------
make_install "$W/i4" gnu
code="$(run_install "$W/i4" "$W/rel-foreign" "$C1")"
ok "$([ "$code" = 2 ] && [ ! -f "$W/upgrade.rec" ] && has "release_arch_unpublished" && has "node_arch_unpublished: this host is $HOST_ARCH" && echo 1 || echo 0)" \
  "4. a release publishing only $FOREIGN is refused by name on a $HOST_ARCH host (release_arch_unpublished), nothing installed" "exit $code: $(show)"
ok "$(has "it publishes: $FOREIGN" && echo 1 || echo 0)" "   and the refusal names what the release does publish" "$(show)"
make_install "$W/i4k" stale
code="$(run_install "$W/i4k" "$W/rel-foreign-kit" "$C1")"
ok "$([ "$code" = 2 ] && [ ! -f "$W/upgrade.rec" ] && has "handing this install" && has "release_arch_unpublished" && echo 1 || echo 0)" \
  "   the release's own installer refuses it by the same name after the hand-off" "exit $code: $(show)"

# ---- 5. a kit the signed sums do not pin is never run ----------------------------------------------------------
cp -R "$W/rel-kit" "$W/rel-tampered"
KIT="$(wa_node_installer_asset "$C1")"
printf 'echo pwned\n' > "$W/evil.sh"; mkdir -p "$W/evil/scripts"; cp "$W/evil.sh" "$W/evil/scripts/release-install.sh"
tar -cf "$W/rel-tampered/$KIT" -C "$W/evil" scripts/release-install.sh
make_install "$W/i5" stale
code="$(run_install "$W/i5" "$W/rel-tampered" "$C1")"
ok "$([ "$code" = 2 ] && has "release_installer_mismatch" && ! has pwned && [ ! -f "$W/upgrade.rec" ] && echo 1 || echo 0)" \
  "5. a kit whose bytes are not the signed sums' is refused (release_installer_mismatch) and never executed" "exit $code: $(show)"

# ---- 6. the rule, and a reproducible kit ------------------------------------------------------------------------
ok "$([ "$(wa_node_triple_for_release "$GNU" "$GNU" "$MUSL" 2>/dev/null)" = "$GNU" ] && echo 1 || echo 0)" "6. a published host row is the host's own"
ok "$([ "$(wa_node_triple_for_release "$GNU" "$MUSL" "$FOREIGN" 2>/dev/null)" = "$MUSL" ] && echo 1 || echo 0)" "   -gnu host, musl-only release: the same arch's -musl"
ok "$(! wa_node_triple_for_release "$MUSL" "$GNU" >/dev/null 2>&1 && echo 1 || echo 0)" "   a -musl host is never given a -gnu row"
why="$(wa_node_triple_for_release "$GNU" "$FOREIGN" 2>&1 >/dev/null)"; rc=$?
ok "$([ "$rc" = 3 ] && case "$why" in *"node_arch_unpublished: this host is $HOST_ARCH"*) true ;; *) false ;; esac && echo 1 || echo 0)" \
  "   another architecture is refused by name" "rc=$rc $why"
wa_node_installer_pack "$ROOT" "$W/kit-a.tar" && sleep 1 && touch "$W/kit-a.tar" && wa_node_installer_pack "$ROOT" "$W/kit-b.tar"
ok "$(cmp -s "$W/kit-a.tar" "$W/kit-b.tar" && echo 1 || echo 0)" "   the kit packs to the same bytes twice (a re-run keeps a signature over the sums true)"
mkdir -p "$W/extra/scripts"; cp "$W/evil.sh" "$W/extra/scripts/release-install.sh"; cp "$W/evil.sh" "$W/extra/scripts/evil.sh"
tar -cf "$W/kit-extra.tar" -C "$W/extra" scripts/release-install.sh scripts/evil.sh
ok "$(wa_node_installer_members_ok "$W/kit-a.tar" && echo 1 || echo 0)" "   the packed kit holds only the installer's files"
ok "$(! wa_node_installer_members_ok "$W/kit-extra.tar" 2>/dev/null && echo 1 || echo 0)" "   and a tar with another member is not a kit"

# Real committed declaration, signed fixture, no parts-kept opt-out. Simulate a
# transfer backend that reports progress on stderr on successful downloads.
REV="$(git -C "$ROOT" rev-parse HEAD)"; SHORT="${REV:0:12}"
ASSET="release-parts-$SHORT.tar"; REL="$W/parts-release"; INST="$W/parts-install"
mkdir "$REL"
wa_node_parts_pack "$ROOT" "$REV" "$REL/$ASSET" || fail_hard 'parts packaging failed'
wa_node_parts_pack "$ROOT" "$REV" "$W/again.tar" && cmp "$REL/$ASSET" "$W/again.tar" || fail_hard 'parts not reproducible'
# Exercise the real installed stager, independently of the handoff stub below.
# Read the upgrade lists from Git, not from the archive under test.
. "$ROOT/scripts/lib/shipped-manifest.sh"
mkdir "$W/unpacked"
wa_node_parts_unpack "$W/again.tar" "$REV" "$W/unpacked" "$ROOT/scripts/lib/shipped-set.mjs" || fail_hard unpack
ui="$(git -C "$ROOT" show "$REV:scripts/upgrade.sh" | sed -nE 's/^UI_(FONT_|VIEW_)?FILES="(.*)"$/\2/p' | tr ' ' '\n' | sed 's,^,ui/,')"
stage_release() {
  wa_shipped_stage_parts "$W/unpacked" "$W/stage-install" "$W/stage-config" node "$ui" "$W/staged"
}
stage_release >/dev/null || fail_hard 'real upgrade staging failed'
for rel in ui/index.html ui/render.wasm ui/fonts/waIcons-Regular.ttf scripts/upgrade.sh \
           ui/omni.js ui/terminal/display.wasm ui/terminal/profile.json ui/terminal/WA-Mono-Regular.ttf ui/terminal/LICENSE.txt; do
  git -C "$ROOT" show "$REV:$rel" | cmp - "$W/stage-install/$rel.ship.$$" || fail_hard "wrong staged bytes: $rel"
done
rm "$W/unpacked/ui/index.html"
ok "$(! stage_release > "$W/refusal" 2>&1 && grep -q 'cannot ship ui/index.html' "$W/refusal" && echo 1 || echo 0)" 'real stager refuses missing index (Mail)'
mkdir "$W/wrong-stamp"
ok "$(! wa_node_parts_unpack "$W/again.tar" "$C1" "$W/wrong-stamp" 2>/dev/null && echo 1 || echo 0)" 'wrong full commit stamp refused'
# A committed declaration missing a required file cannot produce an archive.
mkdir "$W/incomplete"; git -C "$W/incomplete" init -q
cp -R "$W/wrong-stamp/." "$W/incomplete/"
rm -f "$W/incomplete/ui/fonts/waIcons-Regular.ttf" "$W/incomplete/parts-commit.txt"
git -C "$W/incomplete" add -f . || fail_hard 'fixture add failed'
tree="$(git -C "$W/incomplete" write-tree)" || fail_hard 'fixture tree failed'
ok "$(! wa_node_parts_pack "$W/incomplete" "$tree" "$W/bad.tar" > "$W/missing" 2>&1 && grep -q 'ui/fonts/waIcons-Regular.ttf' "$W/missing" && echo 1 || echo 0)" 'publisher refuses missing UI font even when present in checkout'
rm -f "$W/incomplete/scripts/upgrade.sh"
git -C "$W/incomplete" add -f . || fail_hard 'fixture add failed'
tree="$(git -C "$W/incomplete" write-tree)" || fail_hard 'fixture tree failed'
ok "$(! wa_node_parts_pack "$W/incomplete" "$tree" "$W/bad.tar" > "$W/missing" 2>&1 && grep -q 'missing part: scripts/upgrade.sh' "$W/missing" && echo 1 || echo 0)" 'publisher refuses incomplete parts' "$(cat "$W/missing" 2>/dev/null)"
# The target now runs its OWN upgrade.sh, not the stale install's recorder.
# Above we staged the unmodified committed bytes. For the actual handoff, sign
# a fixture tree with the recorder prepended to the target (retaining its UI
# declarations). The stale recorder must not be able to satisfy this assertion.
make_install "$W/recorder" stale
mkdir "$W/fixture" && git -C "$W/fixture" init -q || fail_hard fixture
cp -R "$W/wrong-stamp/." "$W/fixture/" || fail_hard copy
rm -f "$W/fixture/parts-commit.txt"
cat "$W/recorder/scripts/upgrade.sh" "$W/wrong-stamp/scripts/upgrade.sh" > "$W/expected" || fail_hard recorder
cp "$W/expected" "$W/fixture/scripts/upgrade.sh" || fail_hard recorder
git -C "$W/fixture" add -f . || fail_hard 'fixture add failed'
REV="$(git -C "$W/fixture" write-tree)" || fail_hard 'fixture tree failed'
SHORT="${REV:0:12}"; ASSET="release-parts-$SHORT.tar"; REL="$W/recording-release"
mkdir "$REL"
wa_node_parts_pack "$W/fixture" "$REV" "$REL/$ASSET" || fail_hard 'recorder packaging failed'
for f in $WA_NODE_INSTALLER_FILES; do mkdir -p "$W/noisy/$(dirname "$f")"; cp "$ROOT/$f" "$W/noisy/$f"; done
sed -i '/^wa_node_binary_download() {/a\  echo transfer-progress >&2' "$W/noisy/scripts/lib/node-binaries.sh"
wa_node_installer_pack "$W/noisy" "$REL/$(wa_node_installer_asset "$REV")" || fail_hard pack
make_release "$REL" "$REV" "$MUSL" "$HOST_MACHINE" 0
make_install "$INST" stale
printf 'exit 99\n' > "$INST/scripts/upgrade.sh"
for state in cold warm; do
  code="$(run_install "$INST" "$REL" "$REV" WA_UPGRADE_PARTS_KEPT=0)"
  ok "$(has transfer-progress && has upgrade_refused && [ "$(recorded stamp)" = "$REV" ] && cmp -s "$W/expected" "$W/upgrade.rec.parts" && echo 1 || echo 0)" \
    "$state: signed declared parts of the binary reach upgrade despite progress" "$(show)"
  if [ "$state" = cold ]; then mv "$REL/$ASSET" "$W/offline"; fi
done
printf bad >> "$INST/node-binaries/$SHORT/$MUSL/$ASSET"
code="$(run_install "$INST" "$REL" "$REV" WA_UPGRADE_PARTS_KEPT=0)"
ok "$(has release_parts_mismatch && [ ! -f "$W/upgrade.rec" ] && echo 1 || echo 0)" 'warm cache tampering refused' "$(show)"
mv "$W/offline" "$REL/$ASSET"
make_install "$W/cover" gnu
printf 'exit 99\n' > "$W/cover/scripts/upgrade.sh"
cp "$W/noisy/scripts/lib/node-binaries.sh" "$W/cover/scripts/lib/"
code="$(TEST_COVER="$REV" run_install "$W/cover" "$REL" "$C1" WA_UPGRADE_PARTS_KEPT=0)"
ok "$(has transfer-progress && has upgrade_refused && [ "$(recorded stamp)" = "$REV" ] && echo 1 || echo 0)" 'noisy cover uses source parts' "$(show)"
code="$(TEST_COVER="$REV" run_install "$INST" "$W/rel-foreign" "$C1" WA_UPGRADE_PARTS_KEPT=0)"
ok "$(has 'release_download_failed(8)' && has node_target_unpublished && has node_release_unavailable && echo 1 || echo 0)" 'both failed download diagnostics survive' "$(show)"

echo "test-release-install-target-installer: $checks checks, $failed failed"
[ "$failed" = "0" ]

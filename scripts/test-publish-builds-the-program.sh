#!/usr/bin/env bash
# THE PUBLISHER BUILDS AND SHIPS THE PROGRAM FOR EVERY TARGET IT PUBLISHES (wa-term-own-program, re-land).
#
# WHAT WENT WRONG, MEASURED: the first landing added wa-term to the payload and to the manifest, but the
# cross build still ran `cargo zigbuild -p wa-host` alone - so a real publish died on
#   binary_missing: no built wa-term for aarch64-unknown-linux-gnu.2.31   (rc=8, on 97c7a9f6 and 334aeae7)
# and the whole landing was reverted. The payload was right; the BUILD was not.
#
# This row drives the REAL script with STUB tools on PATH (cargo, cargo-zigbuild, zig), so no cross
# toolchain is needed and nothing is published: the stub cargo records its arguments and drops the
# binaries a real build would produce into a scratch target dir.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PUBLISH="$ROOT/scripts/publish-node-binaries.sh"
[ -f "$PUBLISH" ] || { echo "FAIL: no scripts/publish-node-binaries.sh"; exit 1; }
WORK="${WA_TEST_DIR:-$HOME/wa-test-scratch/publish-program}"
rm -rf "$WORK"; mkdir -p "$WORK/bin" "$WORK/target" "$WORK/out" || exit 1
fails=0
pass() { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

# ---- the stub tools -------------------------------------------------------------------------------
{ echo '#!/usr/bin/env bash'; cat <<'STUB'
printf '%s\n' "$*" >> "$CARGO_LOG"
mk() { { printf '\177ELF\002\001\001'; printf '\000\000\000\000\000\000\000\000\000'; printf '\003\000'; printf "\x$machine"; head -c 4096 /dev/zero | tr '\0' ' '; } > "$1"; chmod 0755 "$1"; }
prev=""
for arg in "$@"; do
  if [ "$prev" = "--target" ]; then
    triple="${arg%%.2.*}"
    # A bare zigbuild silently links Zig's retaining allocator. Check the
    # environment seen by Cargo for each target, including the Sentinel build.
    case "$triple" in
      *-linux-musl)
        key="CARGO_TARGET_$(printf '%s' "$triple" | tr '[:lower:]-' '[:upper:]_')_LINKER"
        [ "${!key:-}" = rust-lld ] || { echo "wrong musl linker for $triple" >&2; exit 1; } ;;
    esac
    dir="$CARGO_TARGET_DIR/$triple/release"
    mkdir -p "$dir" || exit 1
    machine=3e; case "$triple" in aarch64-*) machine=b7 ;; esac
    case "$*" in
      *"--manifest-path wa-sentinel/Cargo.toml"*)
        [ "$triple" != "${FAIL_SENTINEL:-}" ] || exit 1
        mk "$dir/wa-sentinel" ;;
      *)
        mk "$dir/wa"
        case "$*" in *"-p wa-term"*) mk "$dir/wa-term" ;; esac
        case "$*" in *"-p wa-operations-supervisor"*) mk "$dir/wa-operations-supervisor" ;; esac
        ;;
    esac
  fi
  prev="$arg"
done
exit 0
STUB
} > "$WORK/bin/cargo"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/cargo-zigbuild"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/zig"
chmod 0755 "$WORK/bin/cargo" "$WORK/bin/cargo-zigbuild" "$WORK/bin/zig"

run_build() { # <script> <out dir> <target dir> <log> [extra args...]
  local script="$1" outdir="$2" targetdir="$3" log="$4"; shift 4
  # Only exercise local preparation: the fake ELF headers need a stub runner, not a signer or network.
  CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=ambient CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=ambient \
  CARGO_LOG="$log" PATH="$WORK/bin:$PATH" \
    ALLOW_UNPUSHED_COMMIT=1 \
    ALLOW_UNPUSHED_REASON="test-publish-builds-the-program: stub tools and fixture bytes, installed nowhere" \
    WA_RELEASE_SIGN_DEFER=1 \
    bash "$script" --repo "$ROOT" --local --allow-empty-codemode --runner true \
      --out "$outdir" --target-dir "$targetdir" "$@" 2>&1
}

# The native publisher's stamp check runs a candidate, not the publisher's installed node.
# Exercise the real check with a conflicting local record, then a genuinely wrong stamp.
cat > "$WORK/stamp-probe" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  --build-info) echo 'commit=0123456789ab' ;;
  --version)
    if [ -e "${WA_INSTALL_DIR:-$HOME/.local/bin}/installed.txt" ]; then
      echo 'wasm-agent v0.1.30 · node-000000000000'
    else
      echo "wasm-agent v0.1.30 · v$PROBE_STAMP"
    fi ;;
  *) exit 2 ;;
esac
STUB
chmod 0755 "$WORK/stamp-probe"
mkdir -p "$WORK/old install"
printf 'commit=000000000000\n' > "$WORK/old install/installed.txt"
sed -n '/^  named=$(wa_build_info /,/^else$/ { /^else$/!p; }' "$PUBLISH" > "$WORK/probe-body"
probe_stamp() (
  set -uo pipefail
  SHORT=0123456789ab TAG=node-0123456789ab triple=fixture wa_bin="$WORK/stamp-probe"
  export WA_INSTALL_DIR="$WORK/old install" PROBE_STAMP="$1"
  fail() { echo "$1"; exit "$2"; }
  say() { echo "$1"; }
  wa_build_info() { "$1" --build-info; }
  . "$WORK/probe-body"
  [ "$said" = "wasm-agent v0.1.30 · v$SHORT" ] && [ "$named" = "$SHORT" ]
)
if probe_stamp 0123456789ab > "$WORK/stamp-ok" 2>&1; then
  pass 'native stamp ignores the publisher node installation'
else
  bad "native stamp borrowed the publisher identity: $(tail -1 "$WORK/stamp-ok")"
fi
if probe_stamp 999999999999 > "$WORK/stamp-bad" 2>&1; then
  bad 'wrong native stamp was accepted'
elif [ "$?" = 8 ] && grep -q 'artifact_names_other_commit:.*999999999999' "$WORK/stamp-bad"; then
  pass 'genuinely wrong native stamp still refuses'
else
  bad "wrong native stamp did not refuse for the candidate: $(tail -1 "$WORK/stamp-bad")"
fi

# 1. THE PLAN FOR BOTH TRIPLES NAMES THE PROGRAM PER TARGET (a dry run: no build, no publish).
out="$(ALLOW_UNPUSHED_COMMIT=1 ALLOW_UNPUSHED_REASON="test-publish-builds-the-program: dry run" \
        bash "$PUBLISH" --local --check --allow-empty-codemode --target-dir "$WORK/target" \
        --target aarch64-unknown-linux-gnu --target x86_64-unknown-linux-gnu 2>&1)"
for triple in aarch64-unknown-linux-gnu x86_64-unknown-linux-gnu; do
  case "$out" in
    *"wa-term-$triple-"*) pass "the plan names wa-term for $triple" ;;
    *) bad "the plan does not name wa-term for $triple" ;;
  esac
done

[[ "$out" == *"--target aarch64-unknown-linux-gnu.2.31 --target x86_64-unknown-linux-gnu.2.31"* ]] \
  && pass "the plan pins the glibc floor on both targets" || bad "the plan lost a target or glibc pin"
out="$(run_build "$PUBLISH" "$WORK/out-empty" "$WORK/target" "$WORK/empty.log" --target '')"; rc=$?
if [ "$rc" = 2 ] && [[ "$out" == *target_value_required* ]] && [ ! -s "$WORK/empty.log" ]; then
  pass "an empty target list cannot fall through to a native build"
else
  bad "an empty target list was not refused before Cargo"
fi

# 2. THE ONE LINE THE FIRST LANDING MISSED. (103ee98cb, 27/11, put -p wa-operations-supervisor after it on the same
#    line, so the line is matched up to the program's flag, not to --target.)
grep -q 'cargo zigbuild --release --offline --locked -p wa-host -p wa-term ' "$PUBLISH" \
  && pass "the cross build command carries -p wa-term" \
  || bad "the cross build command does NOT carry -p wa-term: a real publish cannot ship the program"

# 3. A BUILD WITHOUT THE FLAG IS REFUSED BY NAME - the regression, reproduced on a copy of the script.
NOFLAG="$WORK/publish-noflag.sh"
sed 's/-p wa-host -p wa-term/-p wa-host/' "$PUBLISH" > "$NOFLAG"
out="$(run_build "$NOFLAG" "$WORK/out-none" "$WORK/target-none" "$WORK/noflag.log" --target aarch64-unknown-linux-gnu)"
case "$out" in
  *"binary_missing: no built wa-term"*) pass "a build without the flag is refused by name, as the real publish was" ;;
  *) bad "a build without -p wa-term did not refuse by name: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')" ;;
esac

# 4. AND WITH THE FLAG THE PROGRAM IS BUILT AND REACHES THE PAYLOAD.
out="$(run_build "$PUBLISH" "$WORK/out" "$WORK/target" "$WORK/ok.log" --target aarch64-unknown-linux-gnu)"
case "$out" in
  *"binary_missing: no built wa-term"*) bad "the program was built but the script could not find it" ;;
  *) pass "with -p wa-term the build passes its own program check" ;;
esac
case "$out" in
  *"wa-term-aarch64-unknown-linux-gnu-"*) pass "the payload names the program for the cross target" ;;
  *) bad "the payload was written without wa-term: $(ls "$WORK/out" 2>/dev/null | tr '\n' ' ')" ;;
esac

# 5. THE MANIFEST CLAIMS THE FLOOR ITS BYTES HAVE (04/12, one build per architecture). The gnu build above keeps
#    the pin it was linked for; a release of musl targets only says `none`, because a static binary needs no glibc
#    and a manifest that says 2.31 for it names a requirement the bytes do not have.
floor_of() { cat "$1"/*.manifest 2>/dev/null | grep '^glibc_floor=' | head -1; }
[ "$(floor_of "$WORK/out")" = "glibc_floor=2.31" ] && pass "a gnu release's manifest keeps the glibc pin (2.31)" \
  || bad "the gnu release's manifest says '$(floor_of "$WORK/out")', not glibc_floor=2.31"
# The factory's default pair gets ONE invocation per workspace, not one per triple.
arm=aarch64-unknown-linux-musl; x64=x86_64-unknown-linux-musl
out="$(run_build "$PUBLISH" "$WORK/out-musl" "$WORK/target-musl" "$WORK/musl.log")"; rc=$?
if [ "$rc" = 0 ] && [ "$(wc -l < "$WORK/musl.log")" -eq 2 ] &&
   [ "$(grep -c -- "--target $arm --target $x64$" "$WORK/musl.log")" -eq 2 ]; then
  pass "both Cargo workspaces build both targets in one invocation each"
else
  bad "expected two multi-target builds (rc=$rc): $(cat "$WORK/musl.log"); ${out: -250}"
fi
if [ "$(awk 'NF == 9 && $1 ~ /-unknown-linux-/ {print $1}' "$WORK/out-musl"/*.manifest)" = "$(printf '%s\n' "$arm" "$x64")" ] &&
   ( cd "$WORK/out-musl" && sha256sum -c SHA256SUMS >/dev/null ); then
  pass "the manifest pins all four members per target in order and the payload checksums verify"
else
  bad "the two-target payload is incomplete"
fi
# A failed second architecture must stop the cut even when the target dir holds old binaries.
out="$(FAIL_SENTINEL="$x64" run_build "$PUBLISH" "$WORK/out-fail" "$WORK/target-musl" "$WORK/fail.log")"; rc=$?
if [ "$rc" = 8 ] && [[ "$out" == *"build_failed: wa-sentinel"* ]] && [ ! -e "$WORK/out-fail/SHA256SUMS" ]; then
  pass "a failed workspace stops the whole set before checksumming"
else
  bad "failed workspace was not refused (rc=$rc): ${out: -250}"
fi
[ "$(floor_of "$WORK/out-musl")" = "glibc_floor=none" ] && pass "a musl-only release's manifest says glibc_floor=none" \
  || bad "the musl-only release's manifest says '$(floor_of "$WORK/out-musl")', not glibc_floor=none"

# 6. THE ZIG THE NODE'S BUILD RECORD NAMES (29/11: a landing's publish refused zig_missing on a node whose
#    <home>/.wasm-agent/build.env named WA_BUILD_ZIG). No zig on PATH, none in the caller's env: the record's.
mkdir -p "$WORK/rec-home/.wasm-agent" "$WORK/rec-tool" "$WORK/nozig-bin"
printf '#!/bin/sh\nexit 0\n' > "$WORK/rec-tool/zig"; chmod 0755 "$WORK/rec-tool/zig"
printf 'WA_BUILD_ZIG=%s\n' "$WORK/rec-tool/zig" > "$WORK/rec-home/.wasm-agent/build.env"
for tool in git sha256sum python3 bash sed awk grep cut tr head tail dirname basename uname date mktemp cat ls; do
  found="$(command -v "$tool" 2>/dev/null)" && ln -sf "$found" "$WORK/nozig-bin/$tool"
done
out="$(env -u WA_ZIG -u WA_BUILD_ZIG HOME="$WORK/rec-home" WASM_AGENT_HOME="$WORK/rec-home/.wasm-agent" PATH="$WORK/nozig-bin:/usr/bin:/bin" \
        ALLOW_UNPUSHED_COMMIT=1 ALLOW_UNPUSHED_REASON="test-publish-builds-the-program: zig from the build record" \
        bash "$PUBLISH" --local --check --allow-empty-codemode --target-dir "$WORK/target" --target aarch64-unknown-linux-gnu 2>&1)"
if command -v zig >/dev/null 2>&1 && [ "$(dirname "$(command -v zig)")" = /usr/bin ]; then
  pass "a zig in /usr/bin would be found first; the build record case is not measurable on this host"
else
  case "$out" in
    *"zig: $WORK/rec-tool/zig"*) pass "the zig the node's build record names is the one a publish uses" ;;
    *) bad "the build record's zig was not found: $(printf '%s' "$out" | grep -m1 'zig' || echo 'no zig line')" ;;
  esac
fi

rm -rf "$WORK"
if [ "$fails" -eq 0 ]; then echo "PASS test-publish-builds-the-program (16 checks)"; exit 0; fi
echo "FAIL test-publish-builds-the-program ($fails check(s) failed)"; exit 1

#!/usr/bin/env bash
# The front door (scripts/install.sh): which platform it thinks it is, which channel that maps to, what it
# hands the core, and that install -> update -> rollback is ONE path through it.
#
#   bash scripts/test-install.sh
#
# No network and no systemd. Two kinds of fixture:
#   * a stub core, to read the DECISION (which core path, which arguments, which refusal) without running
#     an installer at all - that is what the platform matrix is, and it must be provable on one host;
#   * the real core, pointed at `file:` indexes and bundles built here, to run the whole chain
#     (verify -> install -> re-run -> update -> rollback) against real bytes. The bundle's `wa` is
#     /bin/true - an ELF of this machine that answers `--version` - so the ELF and "candidate runs" checks
#     are real; a real `wa` binary is exercised by the measured install (docs/INSTALL.md), not here.
#
# The map of what is pinned, one line each:
#   * Linux/macOS/Windows/MSYS/unknown OS and x86_64/aarch64/unknown arch -> the channel or the refusal;
#   * macOS and Windows are refused BY NAME, before a download, and name what to run instead;
#   * --join maps to the core's --rendezvous (a fleet join, never a binding consent);
#   * the core is fetched from the COMMIT THE INDEX ENTRY NAMES, and installer_sha256 is checked when the
#     entry carries it (mismatch installs nothing and the core never runs);
#   * prerequisites are named before anything is downloaded;
#   * the core's own refusal is propagated (exit code and words unchanged);
#   * install -> re-run (idempotent, bytes unchanged) -> update to the next release (bytes change, the
#     replaced pair is kept) -> --rollback (the previous pair is back, and the record says what happened);
#   * a tampered bundle is refused by the core's own name and the installed version does not move;
#   * WA_OFFLINE=1 and a file: base without the opt-in are refusals, not downloads.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
FRONT="$ROOT/scripts/install.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/wa-install-test.XXXXXX") || { printf 'FAIL tmpdir_unavailable: cannot create a temp dir under %s (set TMPDIR)\n' "${TMPDIR:-/tmp}" >&2; exit 1; }
trap 'rm -rf "$T"' EXIT
if ! ( cp /bin/true "$T/.exec-probe" && "$T/.exec-probe" ) >/dev/null 2>&1; then
  printf 'FAIL tmpdir_noexec: %s cannot execute a file; set TMPDIR to a normal filesystem (not a noexec mount)\n' "$T" >&2
  exit 1
fi
rm -f "$T/.exec-probe"
# The front door reads HOME for its default prefix and the core writes <home>/.wasm-agent: the fixture's
# home is the only one this suite may touch.
unset WASM_AGENT_HOME WA_INSTALL_HOME WASM_AGENT_VAULT_DIR WASM_AGENT_VAULT_PASSPHRASE WA_STUB_VAULT
pass=0; failed=0
ok()  { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad() { failed=$((failed+1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | tail -6 | sed 's/^/     /'; }

case "$(uname -m)" in aarch64|arm64) TARGET=aarch64-unknown-linux-gnu ;; *) TARGET=x86_64-unknown-linux-gnu ;; esac
ARCH=${TARGET%%-*}
OTHER_ARCH=$([ "$ARCH" = x86_64 ] && echo aarch64 || echo x86_64)
NODEV=24.22.1
COMMIT=0123456789abcdef0123456789abcdef01234567
COMMIT2=89abcdef0123456789abcdef0123456789abcdef
mkdir -p "$T/home" "$T/cache"

# ---- fixtures --------------------------------------------------------------------------------------
# A `uname` on PATH, because the platform matrix is the one thing the front door cannot be asked to guess
# and a runner cannot fake any other way.
mkdir -p "$T/bin"
cat > "$T/bin/uname" <<'SH'
#!/bin/sh
case "${1:-}" in
  -s) printf '%s\n' "${FAKE_UNAME_S:-Linux}" ;;
  -m) printf '%s\n' "${FAKE_UNAME_M:-x86_64}" ;;
  -o) printf '%s\n' "${FAKE_UNAME_O:-GNU/Linux}" ;;
  *)  printf '%s\n' "${FAKE_UNAME_S:-Linux}" ;;
esac
SH
chmod +x "$T/bin/uname"

# A stub core: records the arguments it was handed and exits with $STUB_EXIT, so a refusal that happened
# BEFORE the core ran is visibly different from one the core produced.
mkstub() { # <dir> <relative path>
  mkdir -p "$(dirname "$1/$2")"
  cat > "$1/$2" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_OUT:-/dev/null}"
exit "${STUB_EXIT:-0}"
SH
  chmod +x "$1/$2"
}

# A bundle of real shape: one top-level dir, files.sha256 over every member, bundle.manifest over that.
# Signed releases: the core the front door runs verifies SHA256SUMS.sig from the release it installs, so every
# fixture bundle is signed with the committed TEST key and the node trusts that key through WA_RELEASE_KEYS.
sign_release() { python3 "$ROOT/scripts/lib/release-fixture-sign.py" "$1" --key A >/dev/null 2>&1; }
export WA_RELEASE_KEYS="$ROOT/tests/fixtures/release-sign/keys.txt"

# A NODE BINARY THAT REPORTS ITS OWN BUILD, compiled here: an ELF of this machine (the core checks the machine
# byte), answering --version, --build-info and --contains. A release install has no checkout, so the binary's own
# identity and its own embedded ancestry are the only witnesses scripts/linux/bootstrap.sh has: a stand-in like
# /bin/true is refused with candidate_names_no_commit, "a release this node cannot identify installs nothing".
# Same shape as the fixture scripts/test-bootstrap-gate.sh builds, and the same price - a host without a C
# compiler skips the real chain below by name instead of passing it.
cat > "$T/wa_stub.c" <<'STUB_C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>
/* serve --port N: the fixture IS a node, so the installer has a real process whose /proc/<pid>/exe it can read.
   Without it "node up" could only ever be tested in the direction where it must refuse. */
static int serve(int argc, char **argv) {
  int port = 0, i, s, c, n, one = 1;
  struct sockaddr_in a;
  char buf[1024], out[256];
  const char *body = "{\"ok\":true,\"build\":\"fixture\"}";
  for (i = 1; i + 1 < argc; i++) if (strcmp(argv[i], "--port") == 0) port = atoi(argv[i + 1]);
  if (port <= 0) return 2;
  s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return 3;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  memset(&a, 0, sizeof a);
  a.sin_family = AF_INET; a.sin_port = htons((unsigned short)port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(s, (struct sockaddr *)&a, sizeof a) != 0) return 4;
  if (listen(s, 16) != 0) return 5;
  for (;;) {
    c = accept(s, 0, 0);
    if (c < 0) continue;
    read(c, buf, sizeof buf);
    n = snprintf(out, sizeof out, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", (int)strlen(body), body);
    write(c, out, (size_t)n);
    close(c);
  }
}
int main(int argc, char **argv) {
  if (argc > 1 && strcmp(argv[1], "serve") == 0) return serve(argc, argv);
  if (argc >= 3 && !strcmp(argv[1], "vault") && strcmp(argv[2], "--help")) {
    const char *mode = getenv("WA_STUB_VAULT"), *home = getenv("WASM_AGENT_HOME");
    char path[4096];
    if (!mode) mode = "";
    if (!home || strcmp(home, getenv("HOME")) || !getenv("WASM_AGENT_VAULT_DIR")) return 2;
    snprintf(path, sizeof(path), "%s/.wasm-agent/vault", home);
    if (strcmp(path, getenv("WASM_AGENT_VAULT_DIR"))) return 3;
    snprintf(path, sizeof(path), "%s/.wasm-agent/fixture-root", home);
    if (!strcmp(argv[2], "ensure")) {
      if (argc != 3 || isatty(0)) return 7;
      if (!strcmp(mode, "native-broken")) { puts("fixture-private-output"); return 1; }
      if (!strcmp(mode, "native-unknown")) { puts("fixture-private-output"); return 0; }
      if (access(path, F_OK)) {
        FILE *f = fopen(path, "a"); if (!f) return 5;
        fputs("init\n", f); fclose(f);
      }
      puts("vault_ensure: ready action=none"); return 0;
    }
    if (!strcmp(argv[2], "status")) {
      if (!strcmp(mode, "broken")) { puts("root: missing"); return 1; }
      if (!strcmp(mode, "unknown")) { puts("root: unknown"); return 0; }
      if (access(path, F_OK) && strcmp(mode, "volatile") && strcmp(mode, "damaged")) puts("root: missing");
      else {
        puts("root: present");
        if (!strcmp(mode, "damaged")) puts("slot a\trecovery\tfile_missing\tcreated 0");
        else puts("slot a\trecovery\tneeds a human (wa vault unlock)\tcreated 0");
        printf("durable slots: %d (automatic: 0)\n", strcmp(mode, "volatile") && strcmp(mode, "incomplete"));
      }
      return 0;
    }
    if (!strcmp(argv[2], "init")) {
      if (argc != 4 || strcmp(argv[3], "--no-recovery") || isatty(0)) return 4;
      FILE *f = fopen(path, "a"); if (!f) return 5;
      fputs("init\n", f); fclose(f);
      puts("fixture-private-output");
      return !strcmp(mode, "refuse");
    }
    return 6;
  }
  if (argc == 3 && !strcmp(argv[1], "vault") && !strcmp(argv[2], "--help")) {
    const char *mode = getenv("WA_STUB_VAULT");
    puts("usage: wa vault <command>\n  status read\n  init create");
    if (!mode || !strncmp(mode, "native-", 7)) puts("  ensure [--check]");
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--build-info") == 0) {
    printf("version=%s\ncommit=%s\ntree=unknown\ndirty=false\nsource=git\nbuilt_epoch=1\nancestors=3\nancestors_complete=true\n",
           STUB_VERSION, STUB_COMMIT);
    return 0;
  }
  if (argc > 1 && strcmp(argv[1], "--contains") == 0) return 0;
  /* The font writer cannot be observed in files by a fixture that has no fonts: it records the HOME it was
     handed instead, and only when the row asks for it (WA_STUB_RECORD), so every other row is unchanged. */
  if (argc > 2 && strcmp(argv[1], "setup") == 0 && strcmp(argv[2], "fonts") == 0) {
    const char *rec = getenv("WA_STUB_RECORD");
    if (rec && rec[0]) {
      FILE *f = fopen(rec, "a");
      if (f) {
        const char *h = getenv("HOME"), *o = getenv("WA_HOME_BEFORE_OVERRIDE");
        fprintf(f, "setup-fonts HOME=%s OVERRIDE=%s\n", h ? h : "", o ? o : "");
        fclose(f);
      }
    }
    return 0;
  }
  printf("wasm-agent %s\n", STUB_VERSION);
  return 0;
}
STUB_C
stub_binary() { # <path> <version-label> <commit>
  { printf '#define STUB_VERSION "%s"\n#define STUB_COMMIT "%s"\n' "$2" "$3"; cat "$T/wa_stub.c"; } > "$T/wa_stub.$$.c"
  cc -O0 -o "$1" "$T/wa_stub.$$.c" || { rm -f "$T/wa_stub.$$.c"; bad 'could not compile the fixture binary' "$1"; return 1; }
  rm -f "$T/wa_stub.$$.c"
  chmod +x "$1"
}
mkbundle() { # NAME TAG COMMIT [append-bytes] -> prints the manifest sha256; archive at $T/rel-NAME/NAME.tar.gz
  local name=$1
  local tag=$2
  local commit=$3
  local extra=${4:-}
  local dir="$T/src/$name"
  rm -rf "$dir"; mkdir -p "$dir/ui" "$dir/scripts/linux"
  # THE BUNDLE'S BINARY ANSWERS FOR ITSELF. A release install has no checkout, so the binary's own build
  # identity and its own embedded ancestry are the only witnesses the core has: an ordinary stand-in (`/bin/true`)
  # is refused with candidate_names_no_commit, "a release this node cannot identify installs nothing", and the
  # ancestry question against what is running is answered from `wa --contains` (scripts/linux/bootstrap.sh).
  # So the fixture says the commit its bundle claims, in the shape rust/wa-host/build.rs writes it, and answers
  # --contains 0 the way a build that contains the running commit would.
  stub_binary "$dir/wa" "$tag" "$commit"
  cp "$dir/wa" "$dir/wa-sentinel"
  # A second release must differ in its BYTES, or "the update happened" could pass without a swap.
  [ -n "$extra" ] && printf '%s' "$extra" >> "$dir/wa"
  printf '<html>\n' > "$dir/ui/index.html"
  printf '//\n' > "$dir/scripts/mcp-web.mjs"
  cp "$FRONT" "$dir/scripts/install.sh"
  ( cd "$dir" && find . -type f ! -name files.sha256 ! -name bundle.manifest -printf '%P\n' | LC_ALL=C sort \
      | while IFS= read -r f; do sha256sum -- "$f"; done ) > "$dir/files.sha256"
  printf 'schema=wa-linux-bundle/1\nsource_commit=%s\ntarget_triple=%s\nnode_version=%s\nwa_version=fixture-%s\nfiles_sha256=%s\n' \
    "$commit" "$TARGET" "$NODEV" "$tag" "$(sha256sum "$dir/files.sha256" | cut -d' ' -f1)" > "$dir/bundle.manifest"
  # One release per bundle: a release is a directory now, and the installer verifies the signature that
  # sits beside the bundle it is installing.
  mkdir -p "$T/rel-$name"
  tar -C "$T/src" -czf "$T/rel-$name/$name.tar.gz" "$name"
  sign_release "$T/rel-$name"
  sha256sum "$dir/bundle.manifest" | cut -d' ' -f1
}
entry() { # NAME TAG COMMIT SHA [target] [pin] -> one JSON object
  local name=$1
  local tag=$2
  local commit=$3
  local sha=$4
  local target=${5:-$TARGET}
  local pin=${6:-}
  printf '{"tag":"%s","commit":"%s","target":"%s","manifest_sha256":"%s","url":"file://%s/rel-%s/%s.tar.gz","size":%s,"node_version":"%s"%s}' \
    "$tag" "$commit" "$target" "$sha" "$T" "$name" "$name" "$(wc -c < "$T/rel-$name/$name.tar.gz" | tr -d ' ')" "$NODEV" \
    "${pin:+,\"installer_sha256\":\"$pin\"}"
}
mkindex() { # FILE ENTRIES...
  local file=$1; shift
  printf '{"schema":"wasm-agent-linux-release-index","schema_version":1,"releases":[%s]}\n' "$(IFS=,; printf '%s' "$*")" > "$file"
}
fakenode() { mkdir -p "$1/node/bin"; printf '#!/bin/sh\nprintf v%s\n' "$NODEV" > "$1/node/bin/node"; chmod +x "$1/node/bin/node"; }

# The network half of the fixtures: a base tree shaped like raw.githubusercontent.com, one directory per
# commit, each holding the REAL core and the index the front door reads. `file:` bases need the explicit
# opt-in the front door documents.
mkbase() { # DIR COMMIT INDEXFILE...
  local dir=$1 commit=$2; shift 2
  mkdir -p "$dir/$commit/scripts/linux" "$dir/$commit/releases" "$dir/main/releases"
  cp "$ROOT/scripts/linux/bootstrap.sh" "$dir/$commit/scripts/linux/bootstrap.sh"
  # The core verifies the release it installs and writes the node's own record, so the tree it is fetched from
  # carries the libs in the repository's own layout - EXACTLY the ones scripts/install.sh downloads beside the
  # core, and no more. A base carrying a superset would pass this row while a real install, asking the front
  # door for two files, died at "bootstrap: install_record_lib_missing" (measured 18/11, the round that made the
  # core need install-record.sh and node-pins.sh). The list is read out of the front door itself, so a second
  # copy of it cannot drift; if that line changes shape this row refuses instead of testing a base nobody serves.
  local core_libs libfile
  core_libs="$(sed -n 's/^ *for libfile in \(.*\); do$/\1/p' "$FRONT" | head -1)"
  [ -n "$core_libs" ] || { echo "test-install: cannot read the core's lib list out of $FRONT" >&2; exit 2; }
  mkdir -p "$dir/$commit/scripts/lib"
  for libfile in $core_libs; do cp "$ROOT/scripts/lib/$libfile" "$dir/$commit/scripts/lib/"; done
  # The tree's trusted keys, where the verifier looks for them (<root>/config/release-keys.txt): the fixture
  # release is signed with the committed TEST key, so the fixture tree trusts that key. The front door has to
  # FETCH this file - real_front below runs with WA_RELEASE_KEYS unset, so a front door that does not is a
  # refused install here, as it was on every fresh machine until 22/11.
  mkdir -p "$dir/$commit/config"
  cp "$ROOT/tests/fixtures/release-sign/keys.txt" "$dir/$commit/config/release-keys.txt"
  cp "$FRONT" "$dir/$commit/scripts/install.sh"
  local f
  for f in "$@"; do
    cp "$f" "$dir/$commit/releases/index-linux.json"
    cp "$f" "$dir/main/releases/index-linux.json"
  done
}

front() { # [env...] -- <args...>   -> $out / $rc
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  out=$(env HOME="$T/home" PATH="$T/bin:$PATH" "${envs[@]}" sh "$FRONT" "$@" 2>&1); rc=$?
}

# ---- 0. the command is the documented command -----------------------------------------------------
# One line in the README, the same line in this file's own header: a front door nobody can find is the
# state this change exists to end.
README_LINE='curl -fsSL https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh | sh'
grep -qF "$README_LINE" "$ROOT/README.md" && ok 'the README documents the one-command install' \
  || bad 'README does not document the one-command install'
grep -qF "$README_LINE" "$FRONT" && ok 'and the installer header documents the same command' \
  || bad 'install.sh header does not carry the documented command line'
grep -qF 'docs/INSTALL.md' "$ROOT/README.md" && ok 'the README points at the design and research notes' \
  || bad 'README does not point at docs/INSTALL.md'

# Prove the short GitHub spelling forwards --check and never runs a partial download.
mkdir -p "$T/bridge"
cat > "$T/bridge/curl" <<'SH'
#!/bin/sh
[ "$4" = https://raw.githubusercontent.com/Magaav/wasm-agent/main/scripts/install.sh ] && [ "$5" = -o ] || exit 2
printf 'echo "forwarded:$*"\n' > "$6"
exit "${DOWNLOAD_RC:-0}"
SH
chmod +x "$T/bridge/curl"
out=$(PATH="$T/bridge:$PATH" sh -s -- --check < "$ROOT/i"); rc=$?
[ "$rc:$out" = '0:forwarded:--check' ] && ok 'short URL forwards --check' || bad 'short URL failed' "$out"
out=$(PATH="$T/bridge:$PATH" DOWNLOAD_RC=22 sh -s < "$ROOT/i"); rc=$?
[ "$rc" != 0 ] && [ -z "$out" ] && ok 'failed transfer never ran' || bad 'short URL ran a partial file' "$out"

# The Node pin: this file stopped downloading Node itself, and two other files read the pin OUT of it
# (release-linux.sh stamps the bundle manifest and the index entry; build-requirements.sh provisions the
# toolchain). Dropping the line with the rewrite broke both - so the line, and its readers, are pinned here.
PIN=$(sed -n 's/^NODE_VERSION="\([0-9.]*\)"/\1/p' "$FRONT" | head -1)
[ -n "$PIN" ] && ok "the Node pin is still in install.sh ($PIN)" || bad 'install.sh lost NODE_VERSION'
grep -q 'NODE_VERSION=' "$ROOT/scripts/release-linux.sh" && grep -q 'NODE_VERSION=' "$ROOT/scripts/lib/build-requirements.sh" \
  && ok 'and both readers still name it' || bad 'the Node pin readers are not both present'

# ====================================================================================================
# 1. the platform matrix: which channel, or which named refusal
# ====================================================================================================
say_matrix() { # label uname_s uname_m prefix -> sets $out/$rc
  local label=$1 s=$2 m=$3 prefix=${4:-}
  out=$(env HOME="$T/home" PATH="$T/bin:$PATH" FAKE_UNAME_S="$s" FAKE_UNAME_M="$m" PREFIX="$prefix" \
        WA_INSTALL_BASE="file://$T/empty-base" WA_INSTALL_ALLOW_LOCAL=1 \
        sh "$FRONT" --check --no-service 2>&1); rc=$?
}

say_matrix 'linux x86_64' Linux x86_64
if printf '%s' "$out" | grep -q 'channel: linux bundle'; then
  ok 'linux/x86_64 -> the Linux bundle channel'
else bad 'linux/x86_64 chooses the Linux channel' "$out"; fi
# The channel is chosen before any network use: with an empty base the failure is about the index, not the OS.
if printf '%s' "$out" | grep -q 'index_unreachable'; then ok 'the Linux channel is chosen before any download'
else bad 'linux/x86_64 fails at the index, not at the platform' "$out"; fi

say_matrix 'linux aarch64' Linux aarch64
if printf '%s' "$out" | grep -q 'channel: linux bundle'; then ok 'linux/aarch64 -> the Linux bundle channel'
else bad 'linux/aarch64' "$out"; fi

say_matrix 'android via PREFIX' Linux aarch64 /data/data/com.termux/files/usr
if printf '%s' "$out" | grep -q 'channel: Termux preview' && printf '%s' "$out" | grep -q 'scripts/termux/bootstrap.sh'; then
  ok 'Termux (PREFIX=com.termux) -> the phone channel and its core'
else bad 'android detection' "$out"; fi

say_matrix 'android via uname -s' Linux aarch64 ''
out=$(env HOME="$T/home" PATH="$T/bin:$PATH" FAKE_UNAME_S=Android FAKE_UNAME_M=aarch64 \
      WA_INSTALL_BASE="file://$T/empty-base" WA_INSTALL_ALLOW_LOCAL=1 sh "$FRONT" --check 2>&1); rc=$?
if printf '%s' "$out" | grep -q 'channel: Termux preview'; then ok 'uname -s Android -> the phone channel'
else bad 'android via uname' "$out"; fi

say_matrix 'macos' Darwin arm64
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'no_published_bundle_for_macos'; then
  ok 'macOS is refused by name (no published bundle)'
else bad 'macOS refusal' "$out"; fi
if printf '%s' "$out" | grep -q 'scripts/deploy.sh'; then ok 'and names what to run instead'
else bad 'macOS refusal names the alternative' "$out"; fi

out=$(env HOME="$T/home" PATH="$T/bin:$PATH" FAKE_UNAME_S=Darwin FAKE_UNAME_M=arm64 sh "$FRONT" --check 2>&1); rc=$?
if [ "$rc" != 0 ] && ! printf '%s' "$out" | grep -q 'index_unreachable'; then ok 'macOS is refused before any download'
else bad 'macOS refused without touching the network' "$out"; fi

say_matrix 'windows (msys)' MINGW64_NT-10.0 x86_64
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'windows_option_unsupported'; then
  ok 'Windows never turns --check into a real install'
else bad 'Windows refusal' "$out"; fi
printf '#!/bin/sh\necho "powershell:$*"\n' > "$T/bin/powershell.exe"
chmod +x "$T/bin/powershell.exe"
out=$(env HOME="$T/home" PATH="$T/bin:$PATH" FAKE_UNAME_S=MINGW64_NT FAKE_UNAME_M=x86_64 sh "$FRONT" 2>&1); rc=$?
case "$rc:$out" in
  0:powershell:*raw.githubusercontent.com/Magaav/wasm-agent/main/w*) ok 'MSYS uses the native Windows bridge' ;;
  *) bad 'Windows dispatch' "$out" ;;
esac
# Windows releases are staged with CRLF even when the test runs in a Linux checkout.
win_sha=$(sed 's/\r$//;s/$/\r/' "$ROOT/scripts/install-windows.ps1" | sha256sum | cut -d' ' -f1)
if grep -qF "$win_sha" "$ROOT/w" && grep -qF "$win_sha" "$ROOT/docs/INSTALL.md"; then
  ok 'Windows short and long commands pin the same reviewed installer'
else bad 'Windows installer pin drift' "$win_sha"; fi

say_matrix 'unknown os' Plan9 x86_64
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'os_unsupported'; then ok 'an unknown OS is os_unsupported'
else bad 'unknown OS refusal' "$out"; fi

say_matrix 'unknown arch' Linux riscv64
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'arch_unsupported'; then ok 'an unknown architecture is arch_unsupported'
else bad 'unknown arch refusal' "$out"; fi

# ====================================================================================================
# 2. what the core is handed, and what happens when the pin does not match
# ====================================================================================================
STUB="$T/stub"
mkstub "$STUB" scripts/linux/bootstrap.sh
mkstub "$STUB" scripts/termux/bootstrap.sh
STUB_SHA=$(sha256sum "$STUB/scripts/linux/bootstrap.sh" | cut -d' ' -f1)
: > "$T/stub.log"
mkdir -p "$T/stub-index"
# The front door reads the index to learn WHICH commit to take the core from, so the stub base needs one.
good=$(mkbundle good v0.0.0-test "$COMMIT")
mkindex "$T/stub-index/index.json" "$(entry good v0.0.0-test "$COMMIT" "$good" "$TARGET" "$STUB_SHA")"
mkbase "$T/stubbase" "$COMMIT" "$T/stub-index/index.json" 2>/dev/null || true
# …but the stub core, not the real one, is what must run: overwrite the copy mkbase placed.
mkstub "$T/stubbase/$COMMIT" scripts/linux/bootstrap.sh

front STUB_OUT="$T/stub.log" WA_INSTALL_BASE="file://$T/stubbase" WA_INSTALL_ALLOW_LOCAL=1 \
  -- --check --join https://rendezvous.example.invalid --prefix "$T/p0" --port 59997 --client-port 59998 --no-service >/dev/null 2>&1
args=$(cat "$T/stub.log")
eq() { [ "$2" = "$3" ] && ok "$1" || bad "$1 (got '$2', wanted '$3')"; }
eq 'the stub core ran and the front door exited 0' "$rc" 0
case "$args" in *"--rendezvous https://rendezvous.example.invalid"*) ok '--join becomes the core --rendezvous (a fleet join, not a consent)' ;;
  *) bad '--join mapping' "$args" ;; esac
case "$args" in *"--check"*) ok '--check is passed to the core' ;; *) bad '--check forwarding' "$args" ;; esac
case "$args" in *"--prefix $T/p0"*) ok 'the prefix the operator named is the prefix the core installs to' ;; *) bad 'prefix forwarding' "$args" ;; esac
case "$args" in *"--no-service"*) ok '--no-service is passed through' ;; *) bad '--no-service forwarding' "$args" ;; esac
case "$args" in *"--port 59997 --client-port 59998"*) ok 'ports are passed through in order' ;; *) bad 'port forwarding' "$args" ;; esac

: > "$T/stub.log"
front STUB_OUT="$T/stub.log" WA_INSTALL_BASE="file://$T/stubbase" WA_INSTALL_ALLOW_LOCAL=1 -- --port 59997 >/dev/null 2>&1
args=$(cat "$T/stub.log")
case "$args" in *"--rendezvous"*) bad 'no --join means no rendezvous argument' "$args" ;; *) ok 'no --join means no rendezvous argument' ;; esac

# A wrong pin installs nothing and does not run the core at all.
: > "$T/stub.log"
mkindex "$T/stub-index/badpin.json" "$(entry good v0.0.0-test "$COMMIT" "$good" "$TARGET" "0000000000000000000000000000000000000000000000000000000000000000")"
mkbase "$T/badpinbase" "$COMMIT" "$T/stub-index/badpin.json"
mkstub "$T/badpinbase/$COMMIT" scripts/linux/bootstrap.sh
front STUB_OUT="$T/stub.log" WA_INSTALL_BASE="file://$T/badpinbase" WA_INSTALL_ALLOW_LOCAL=1 -- --check >/dev/null 2>&1
[ "$rc" != 0 ] && ok 'a wrong installer pin exits non-zero' || bad 'wrong pin exit'
if printf '%s' "$out" | grep -q 'installer_hash_mismatch'; then ok 'and names installer_hash_mismatch'; else bad 'wrong pin refusal name' "$out"; fi
[ -s "$T/stub.log" ] && bad 'the core must not run when the pin does not match' "$(cat "$T/stub.log")" || ok 'the core never ran under a wrong pin'

# No entry for this machine's architecture: the index's own word, before anything is downloaded.
mkindex "$T/stub-index/otherarch.json" "$(entry good v0.0.0-test "$COMMIT" "$good" "$OTHER_ARCH-unknown-linux-gnu")"
mkdir -p "$T/otherarchbase/main/releases"; cp "$T/stub-index/otherarch.json" "$T/otherarchbase/main/releases/index-linux.json"
front WA_INSTALL_BASE="file://$T/otherarchbase" WA_INSTALL_ALLOW_LOCAL=1 -- --check >/dev/null 2>&1
[ "$rc" != 0 ] && ok 'only another architecture published -> non-zero' || bad 'other-arch exit'
if printf '%s' "$out" | grep -q 'no_release_for_target'; then ok 'and the index names no_release_for_target'; else bad 'other-arch refusal' "$out"; fi

# Unparseable index: refused by name, not by a crash.
mkdir -p "$T/garbagebase/main/releases"; printf 'not json\n' > "$T/garbagebase/main/releases/index-linux.json"
front WA_INSTALL_BASE="file://$T/garbagebase" WA_INSTALL_ALLOW_LOCAL=1 -- --check >/dev/null 2>&1
if printf '%s' "$out" | grep -q 'index_invalid'; then ok 'an unparseable index is index_invalid'; else bad 'garbage index refusal' "$out"; fi

# The network is never touched without being asked, and file: is never read without the opt-in.
front WA_OFFLINE=1 -- --check >/dev/null 2>&1
if printf '%s' "$out" | grep -q '^install: offline:'; then ok 'WA_OFFLINE=1 refuses before any request'; else bad 'offline refusal' "$out"; fi
out=$(env HOME="$T/home" PATH="$T/bin:$PATH" sh "$FRONT" --base "file://$T/stub-index" --check 2>&1); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'local_url_refused'; then ok 'a file: base needs WA_INSTALL_ALLOW_LOCAL=1'
else bad 'file: opt-in refusal' "$out"; fi
front WA_INSTALL_BASE="file://$T/no-such-base" WA_INSTALL_ALLOW_LOCAL=1 -- --check >/dev/null 2>&1
if printf '%s' "$out" | grep -q 'index_unreachable'; then ok 'a base with no index is index_unreachable'; else bad 'unreachable index' "$out"; fi

# A core's refusal is propagated unchanged - exit code and words.
front WA_INSTALL_BASE="file://$T/stubbase" WA_INSTALL_ALLOW_LOCAL=1 STUB_EXIT=7 -- --check >/dev/null 2>&1
if [ "$rc" = 7 ] && printf '%s' "$out" | grep -q 'refused (exit 7)'; then ok "the core's exit code and refusal are propagated"
else bad 'core refusal propagation' "$out"; fi

# An option a channel cannot honour is refused, not dropped.
out=$(env HOME="$T/home" PATH="$T/bin:$PATH" FAKE_UNAME_S=Android FAKE_UNAME_M=aarch64 sh "$FRONT" --join https://x.invalid 2>&1); rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -q 'join_unsupported_on_android'; then ok '--join on the phone channel is a named refusal'
else bad 'android join refusal' "$out"; fi

# ====================================================================================================
# 3. one path: install -> re-run -> update -> rollback, against the REAL core
# ====================================================================================================
# ...which needs a C compiler for the payload (see stub_binary). Named, not assumed: the matrix above has run,
# and a host without one reports the chain as SKIPPED - a skip is a pass with a hole in it, never a pass.
if ! command -v cc >/dev/null 2>&1; then
  printf 'SKIP test-install: no C compiler on this host, so the real install chain was not run (its payload has to be an ELF of this machine that reports its own build)\n'
  if [ "$failed" -gt 0 ]; then
    printf 'install front door: %s failed of %s checks\n' "$failed" "$((pass+failed))"
    exit 1
  fi
  printf 'install front door ok (%s checks), the real chain SKIPPED (no C compiler)\n' "$pass"
  exit 0
fi
# The real core is run with file: bundles. `--no-service` keeps systemd out of it, `WA_LINUX_RELEASE_INDEX_URL`
# points the core at the fixture index the front door's base names, and a fake Node keeps the MCP runtime
# step from downloading one.
P="$T/prefix"; fakenode "$P"
sha_of() { sha256sum "$1" | cut -d' ' -f1; }
rec() { sed -n "s/^$1=//p" "$P/installed.txt" 2>/dev/null | head -1; }
real_front() { # base-index-url args...
  local index=$1; shift
  # WA_RELEASE_KEYS is UNSET on purpose: a new machine has no such variable, and with it exported this row
  # passed for a front door that never fetched a trusted key (22/11: release_signature_invalid, "no trusted key
  # is configured", on the first real fresh install).
  out=$(env -u WA_RELEASE_KEYS HOME="$T/home" PATH="$T/bin:$PATH" WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 \
        WA_LINUX_RELEASE_INDEX_URL="file://$index" \
        sh "$FRONT" --base "file://$T/realbase" --prefix "$P" --no-service --rendezvous none \
        --port 59997 --client-port 59998 "$@" 2>&1); rc=$?
}
r1=$(mkbundle rel1 v0.0.0-test "$COMMIT")
mkindex "$T/i1.json" "$(entry rel1 v0.0.0-test "$COMMIT" "$r1")"
mkbase "$T/realbase" "$COMMIT" "$T/i1.json"

real_front "$T/i1.json"
[ "$rc" = 0 ] && ok "fresh install through the front door (exit $rc)" || bad 'fresh install' "$out"
[ -x "$P/wa" ] && ok 'the bundle binary is installed' || bad 'binary missing' "$out"
eq 'installed.txt names the release' "$(rec release)" v0.0.0-test
eq 'installed.txt says how it arrived' "$(rec via)" linux-bootstrap
eq 'and records the updater that came with it' "$(rec updater)" scripts/install.sh
[ -f "$P/scripts/install.sh" ] && ok 'the updater is installed beside the binary (a bundle member, verified with it)' \
  || bad 'updater not installed' "$(ls "$P/scripts" 2>/dev/null)"
# THE UPDATER TELLS THE CORE WHICH INDEX IT READ (mission release-node-updates, cut condition 1). bootstrap.sh
# defaults to the PUBLIC index, so without this line an updater pointed at a self-hosted or test channel fetched
# its core from that channel and then compared the node against GitHub: a v0.1.1 node answered "already runs the
# newest published bundle" from the public index while its own updater had read a file:// one, and the local
# door could not be used (or tested) off the public channel.
grep -Fq 'push "--index"; push "$index_url"' "$ROOT/scripts/install.sh"   && ok 'the installed updater hands the core the index it read (the local door can leave the public channel)'   || bad 'install.sh runs the core without --index: a local or self-hosted channel would still be compared against the public index'
grep -Fq 'WA_INSTALL_INDEX' "$ROOT/scripts/install.sh"   && ok 'and an operator can name that index explicitly (WA_INSTALL_INDEX)'   || bad 'WA_INSTALL_INDEX is not read' 
wa_before=$(sha_of "$P/wa")

real_front "$T/i1.json"
[ "$rc" = 0 ] && ok 'a re-run is not an error (idempotent)' || bad 'idempotent re-run' "$out"
if printf '%s' "$out" | grep -q 'bootstrap: install .*: current'; then ok 'and says current rather than reinstalling'
else bad 're-run reports current' "$out"; fi
eq 'the binary was not rewritten' "$(sha_of "$P/wa")" "$wa_before"

# Release 2: same target, next commit, different bytes.
r2=$(mkbundle rel2 v0.0.0-test2 "$COMMIT2" '-second-release')
mkindex "$T/i2.json" "$(entry rel2 v0.0.0-test2 "$COMMIT2" "$r2")" "$(entry rel1 v0.0.0-test "$COMMIT" "$r1")"
mkbase "$T/realbase" "$COMMIT2" "$T/i2.json"
real_front "$T/i2.json"
[ "$rc" = 0 ] && ok 'update through the same command (exit 0)' || bad 'update' "$out"
eq 'the record moved to the new release' "$(rec release)" v0.0.0-test2
[ "$(sha_of "$P/wa")" != "$wa_before" ] && ok 'the installed bytes changed (the update really swapped them)' \
  || bad 'the binary did not change'
eq 'the replaced release is kept for rollback' "$(sed -n 's/^release=//p' "$P/.prev/installed.txt" 2>/dev/null | head -1)" v0.0.0-test
[ -f "$P/.prev/wa" ] && ok 'and its binary with it' || bad 'previous binary not kept'

# A name in .prev that is not a member name is refused before anything is restored (Fable 01/12): it would be a path.
wa_now=$(sha_of "$P/wa"); printf 'x\n' > "$P/.prev/wa-x.y"
real_front "$T/i1.json" --rollback
[ "$rc" != 0 ] && printf '%s' "$out" | grep -q "bundle_member_invalid: .* holds 'wa-x.y'" \
  && ok 'a .prev entry that is no member name refuses the rollback (bundle_member_invalid)' || bad 'rollback name check' "$out"
eq 'and nothing was restored' "$(sha_of "$P/wa")" "$wa_now"
rm -f "$P/.prev/wa-x.y"

real_front "$T/i1.json" --rollback
[ "$rc" = 0 ] && ok 'rollback (exit 0)' || bad 'rollback' "$out"
eq 'rollback put the previous bytes back' "$(sha_of "$P/wa")" "$wa_before"
eq 'and the record says so' "$(rec rollback_of)" v0.0.0-test2

# A tampered bundle is refused by the core's own name, and the installed version does not move.
r3=$(mkbundle rel3 v0.0.0-test3 "$COMMIT2")
bad_index=$(entry rel3 v0.0.0-test3 "$COMMIT2" "0000000000000000000000000000000000000000000000000000000000000000")
mkindex "$T/i3.json" "$bad_index"
mkbase "$T/realbase" "$COMMIT2" "$T/i3.json"
real_front "$T/i3.json" >/dev/null 2>&1
[ "$rc" != 0 ] && ok 'a bundle that does not match the index is refused (non-zero)' || bad 'checksum refusal exit'
if printf '%s' "$out" | grep -q 'hash_mismatch'; then ok 'and the core names hash_mismatch'; else bad 'checksum refusal name' "$out"; fi
eq 'nothing was installed by the refused update' "$(rec release)" v0.0.0-test

# Offline: the front door refuses by name instead of half-installing.
out=$(env HOME="$T/home" PATH="$T/bin:$PATH" WA_OFFLINE=1 sh "$FRONT" --update --prefix "$P" 2>&1); rc=$?
[ "$rc" != 0 ] && printf '%s' "$out" | grep -q '^install: offline:' && ok 'an offline update refuses cleanly, by name' \
  || bad 'offline update refusal' "$out"
eq 'and leaves the install exactly as it was' "$(rec release)" v0.0.0-test

# ====================================================================================================
# 4. ONE HOME, AND A NODE THAT IS THIS INSTALL (mission installer-writes-only-its-own-home, 02/12)
# ====================================================================================================
# On 01/12 a scratch install ran in a transient user unit whose HOME was the passwd home and wrote the
# operator's dotfiles, sentinel unit, env file and fonts; and the installer told that scratch run "node up on
# 127.0.0.1:8799" because SOMEBODY'S node answered on the default port. Both are proved here, end to end,
# against the real core and a fixture node whose resumexe is the file the installer installed.
freeport() { python3 -c 'import socket
s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }
# The manager is stubbed: this row may start a unit of its own, never the operator's. --no-service is not used
# where the UNIT WRITER is what is under test, so the stub is what that writer talks to.
mkdir -p "$T/stubbin"
for tool in systemctl loginctl systemd-run; do
  cat > "$T/stubbin/$tool" <<'SH'
#!/bin/sh
# Written by scripts/test-install.sh: a scratch installer may not reach a real user manager.
case "$0" in *loginctl) [ "$1" = show-user ] && { printf 'no\n'; exit 0; } ;; esac
case "$0" in *systemctl) [ "$2" = show-environment ] && exit 0 ;; esac
exit 0
SH
  chmod +x "$T/stubbin/$tool"
done
home_run() { # HOME PREFIX PORT [env...] -- [args...]
  local home=$1 prefix=$2 port=$3; shift 3
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  # WA_HOME_BEFORE_OVERRIDE and the rendezvous are UNSET, not inherited: a shell this node spawned carries the
  # operator's real home under the override, and inheriting it would make every row judge fonts against the
  # operator's home (and announce scratch nodes to a real registry, the 01/12 wa-fresh-proof.* leak). Row 4f sets
  # the override itself, after these -u flags, so the one row that is about it still is.
  out=$(env -u WA_RELEASE_KEYS -u WA_HOME_BEFORE_OVERRIDE -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY \
        -u XDG_CONFIG_HOME -u XDG_CACHE_HOME -u XDG_DATA_HOME -u WASM_AGENT_HOME \
        HOME="$home" PATH="$T/stubbin:$T/bin:$PATH" \
        WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 WA_LINUX_RELEASE_INDEX_URL="file://$T/i4.json" \
        "${envs[@]}" sh "$FRONT" --base "file://$T/homebase" --prefix "$prefix" --rendezvous none \
        --port "$port" --client-port "$((port + 1))" "$@" 2>&1); rc=$?
}
r4=$(mkbundle rel4 v0.0.0-test4 "$COMMIT")
mkindex "$T/i4.json" "$(entry rel4 v0.0.0-test4 "$COMMIT" "$r4")"
mkbase "$T/homebase" "$COMMIT" "$T/i4.json"

# 4a. THE PREFIX IS UNDER THE HOME: every writer writes THAT home, and the node answering the port is this
# install's own process (started by this row, from the prefix just installed).
H3="$T/home3"; P3="$H3/.local/bin"; PORT3=$(freeport)
mkdir -p "$H3"
home_run "$H3" "$P3" "$PORT3" WASM_AGENT_VAULT_DIR="$T/other-vault" -- --no-service >/dev/null 2>&1
eq 'unattended install initializes only its own vault' "$(cat "$H3/.wasm-agent/fixture-root")" init
case "$rc:$out" in *fixture-private-output*) bad 'init output leaked' ;; 0:*'durable slot verified'*) ok 'vault verified without init output' ;; *) bad 'vault init' "$out" ;; esac
[ -x "$P3/wa" ] && ok 'a prefix under its own home installs' || bad 'the under-home install did not land' "$out"
"$P3/wa" serve --port "$PORT3" --client-port "$((PORT3 + 1))" >/dev/null 2>&1 &
NODE_PID=$!
for _ in $(seq 1 100); do curl -fsS -m 1 "http://127.0.0.1:$PORT3/health" >/dev/null 2>&1 && break; sleep 0.1; done
home_run "$H3" "$P3" "$PORT3" -- >/dev/null 2>&1
eq 'rerun keeps the existing vault (one init)' "$(cat "$H3/.wasm-agent/fixture-root")" init
[ "$rc" = 0 ] && ok "an install whose prefix is under its home completes (exit $rc)" || bad 'the under-home install (service)' "$out"
case "$out" in *foreign_prefix*) bad 'a prefix under the home writes it: no foreign_prefix' "$out" ;; *) ok 'a prefix under the home is never foreign_prefix' ;; esac
[ -f "$H3/.wasm-agent/env" ] && ok 'the env file was written in that home' || bad 'the env file was not written in the home the prefix belongs to' "$out"
if grep -q '^WA_NODE=' "$H3/.wasm-agent/env" 2>/dev/null; then ok 'and it carries the keys the script owns (WA_NODE)'; else bad 'the env file carries no WA_NODE'; fi
if grep -qF "$P3" "$H3/.profile" 2>/dev/null; then ok 'the PATH block was written in that home .profile'; else bad 'the PATH block is missing from the home .profile'; fi
if grep -qF "$P3" "$H3/.config/systemd/user/wa-sentinel.service" 2>/dev/null; then ok 'and the sentinel unit names that prefix, in that home'; else bad 'the unit was not written into the home it belongs to' "$(ls -la "$H3/.config/systemd/user" 2>&1)"; fi
case "$out" in *"node up on 127.0.0.1:$PORT3"*) ok 'the node answering the port is this install own process, and \"node up\" is said about it (pid/exe under the prefix)' ;; *) bad 'a fixture node started from the installed prefix was not recognised' "$out" ;; esac
kill "$NODE_PID" 2>/dev/null; wait "$NODE_PID" 2>/dev/null

# 4b. THE PREFIX IS NOT UNDER THE HOME: no writer touches that home, by name - and a FOREIGN node on the port
# is never reported as this install's (the 01/12 false positive, exactly: a health answer on a port this
# install does not serve).
H4="$T/home4"; P4="$T/outside4"; PORT4=$(freeport)
mkdir -p "$H4" "$P4"
python3 -c "import http.server,sys
http.server.HTTPServer(('127.0.0.1',int(sys.argv[1])),http.server.SimpleHTTPRequestHandler).serve_forever()" "$PORT4" >/dev/null 2>&1 &
FOREIGN_PID=$!
for _ in $(seq 1 100); do curl -fsS -m 1 "http://127.0.0.1:$PORT4/health" >/dev/null 2>&1 && break; sleep 0.1; done
home_run "$H4" "$P4" "$PORT4" -- >/dev/null 2>&1
[ "$rc" = 0 ] && ok "an install whose prefix is outside the home still installs the bytes (exit $rc)" || bad 'the outside-home install' "$out"
for what in env dotfiles unit fonts; do
  case "$out" in *"foreign_prefix: $what"*) ok "the $what writer refuses by name (foreign_prefix)" ;; *) bad "the $what writer did not refuse a prefix outside the home" "$out" ;; esac
done
[ -e "$H4/.wasm-agent/env" ] && bad 'the env file was written into a home the install does not live in' "$(cat "$H4/.wasm-agent/env" 2>/dev/null | sed 's/=.*/=.../')" || ok 'nothing was written to the home env file'
if [ -e "$H4/.profile" ]; then bad 'a PATH block was written into a home the install does not live in'; else ok 'no dotfile in that home was created'; fi
if grep -qF "$P4" "$H4/.config/systemd/user/wa-sentinel.service" 2>/dev/null; then bad 'a sentinel unit naming the foreign prefix was written into a home the install does not live in' "$(grep -E 'ExecStart|WA_INSTALL_DIR' "$H4/.config/systemd/user/wa-sentinel.service" 2>&1)"; elif [ -e "$H4/.config/systemd/user/wa-sentinel.service" ]; then bad 'a sentinel unit was written into a home the install does not live in'; else ok 'no sentinel unit was written into that home'; fi
case "$out" in *node_not_ours*) ok 'a foreign process on the port is named (node_not_ours), not read as this install' ;; *) bad 'a foreign listener on the port was not refused by name' "$out" ;; esac
case "$out" in *"node up on 127.0.0.1:$PORT4"*) bad 'the installer claimed \"node up\" for somebody else node' "$out" ;; *) ok 'and \"node up\" is not claimed for somebody else node' ;; esac
kill "$FOREIGN_PID" 2>/dev/null; wait "$FOREIGN_PID" 2>/dev/null

# 4c. AN INSTALL THIS DOOR DID NOT MAKE: a dead end is a refusal that does not say what to do (amendment
# 01/12 23:45:36Z, job 5). A v0.1.2-era deploy install was told "Re-run with --adopt" and given no command to
# run. The refusal now names both update paths and hands back the exact command for the way it was invoked.
FOREIGN="$T/foreign-prefix"; mkdir -p "$FOREIGN"
cp /bin/true "$FOREIGN/wa"; chmod +x "$FOREIGN/wa"
# THE RECORD A TREE INSTALL CARRIES, tied to its own bytes with sha256= - the adopt path refuses a record that
# cannot show what binary its commit is (running_commit_unprovable), which is a guard, not an obstacle.
printf 'commit=82f5785944d6069e0697fd055772b6119a130ff1\nbranch=main\nvia=upgrade.sh\nsource_provenance=unverified-binary\nsha256=%s\n' \
  "$(sha256sum "$FOREIGN/wa" | cut -d' ' -f1)" > "$FOREIGN/installed.txt"
home_run "$T/home5" "$FOREIGN" "$(freeport)" -- --no-service >/dev/null 2>&1
[ "$rc" != 0 ] && ok 'a prefix this door did not install is refused (non-zero)' || bad 'a foreign prefix was installed over' "$out"
case "$out" in *existing_install_not_ours*) ok 'and named existing_install_not_ours' ;; *) bad 'the refusal name' "$out" ;; esac
case "$out" in *'its own update path is its tree deploy'*) ok 'it says which path that node already has (its tree deploy)' ;; *) bad 'the tree-path sentence' "$out" ;; esac
adopt_line="⧉ WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 curl -fsSL file://$T/homebase/main/scripts/install.sh | sh -s -- --adopt"
case "$out" in *"$adopt_line"*) ok 'and hands back the exact --adopt command for the way it was invoked (⧉ fence)' ;; *) bad 'the paste-able --adopt command' "$out" ;; esac
case "$out" in *'cp -a'*'.pre-bootstrap-<UTC>'*) ok 'it says what --adopt backs up and where' ;; *) bad 'the backup sentence' "$out" ;; esac
case "$out" in *'--rollback'*'.prev'*) ok 'and how to roll back the pair it replaces' ;; *) bad 'the rollback sentence' "$out" ;; esac
undo_line="⧉ mv $FOREIGN.pre-bootstrap-<UTC> $FOREIGN"
case "$out" in *"$undo_line"*) ok 'and how to undo the adoption itself' ;; *) bad 'the undo sentence' "$out" ;; esac
case "$out" in *'--prefix <a directory of its own>'*) ok 'and the third way: install beside it' ;; *) bad 'the beside-it sentence' "$out" ;; esac
# …AND IT WORKS: --adopt takes the prefix over, keeps the way back, and the record becomes this channel.
home_run "$T/home5" "$FOREIGN" "$(freeport)" -- --no-service --adopt >/dev/null 2>&1
[ "$rc" = 0 ] && ok 'the command it printed is the command that works (--adopt exits 0)' || bad 'the adoption it printed' "$out"
[ "$(sed -n 's/^via=//p' "$FOREIGN/installed.txt" 2>/dev/null | head -1)" = linux-bootstrap ] && ok 'and the record is this channel now' || bad 'the adopted record' "$(cat "$FOREIGN/installed.txt" 2>/dev/null)"
backupdir="$(ls -d "$FOREIGN".pre-bootstrap-* 2>/dev/null | head -1)"
[ -n "$backupdir" ] && [ -f "$backupdir/installed.txt" ] && ok 'the whole prefix was backed up first (the copy the refusal promised)' || bad 'the adoption backup' "$(ls -d "$FOREIGN".* 2>/dev/null)"

# 4d. A CONTAINER: NO systemd --user, AND NO HALF INSTALL (amendment 02/12 00:00:31Z, jobs 8 and 9). The measured
# failure: the bootstrap verified and backed up the install, installed v0.1.3, Node and config, THEN failed on
# systemd_user_unavailable - and the front door said "nothing was installed" about a prefix it had just replaced.
# Here systemctl exists and answers NO (a container shape, without needing a container), --no-service is NOT
# passed, and the whole thing must complete with the state said out loud.
mkdir -p "$T/containerd/bin"
cat > "$T/containerd/bin/systemctl" <<'SH'
#!/bin/sh
# A container: systemctl is present and the user manager is not.
exit 1
SH
chmod +x "$T/containerd/bin/systemctl"
H6="$T/home6"; P6="$H6/.local/bin"; PORT6=$(freeport)
mkdir -p "$H6"
out=$(env -u WA_RELEASE_KEYS -u XDG_CONFIG_HOME -u XDG_CACHE_HOME -u XDG_DATA_HOME -u WASM_AGENT_HOME \
      HOME="$H6" PATH="$T/containerd/bin:$T/bin:$PATH" \
      WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 WA_LINUX_RELEASE_INDEX_URL="file://$T/i4.json" \
      sh "$FRONT" --base "file://$T/homebase" --prefix "$P6" --rendezvous none \
      --port "$PORT6" --client-port "$((PORT6 + 1))" 2>&1); rc=$?
[ "$rc" = 0 ] && ok 'a machine with no systemd --user installs completely instead of half installing (jobs 8 and 9)' || bad 'the container install' "$out"
if printf '%s\n' "$out" | grep -q 'nothing was installed'; then bad 'no line claims "nothing was installed" when the prefix was written' "$out"; else ok 'and nothing claims "nothing was installed" about a prefix that was'; fi
prefix_line=$(printf '%s\n' "$out" | grep -n '^bootstrap: preflight: no service will be installed' | head -1 | cut -d: -f1)
install_line=$(printf '%s\n' "$out" | grep -n '^bootstrap: install ' | head -1 | cut -d: -f1)
if [ -n "$prefix_line" ] && [ -n "$install_line" ] && [ "$prefix_line" -lt "$install_line" ]; then
  ok 'the service decision is made BEFORE the first write (the preflight precedes the install line)'
else
  bad 'the no-service decision is not a preflight' "$out"
fi
case "$out" in *'service=not-configured:'*) ok 'the transcript names the state: service=not-configured' ;; *) bad 'the service=not-configured line' "$out" ;; esac
case "$out" in *'⧉ WA_SENTINEL_AUTOSTART=1 WA_INSTALL_DIR='*) ok 'and prints the command that finishes it, in a fence' ;; *) bad 'the fenced start command' "$out" ;; esac
[ -x "$P6/wa" ] && [ -f "$P6/installed.txt" ] && ok 'the binaries and the record are in place' || bad 'the container install left no install' "$out"
[ -e "$H6/.config/systemd/user/wa-sentinel.service" ] && bad 'a unit was written on a machine with no user manager' || ok 'and no unit was written on a machine that cannot run one'
case "$out" in *'the service is NOT configured'*) ok 'the last lines say the node is installed and NOT supervised' ;; *) bad 'the final state line' "$out" ;; esac
case "$out" in *'finish it:'*'⧉'*'wa-sentinel start'*) ok 'with the one command that finishes it' ;; *) bad 'the finish line' "$out" ;; esac
case "$out" in *'roll it back:'*'⧉'*'--rollback'*) ok 'and the one that rolls it back' ;; *) bad 'the rollback line' "$out" ;; esac

# 4e. …AND WHEN A CORE REFUSES AFTER WRITING, THE FRONT DOOR REPORTS THE PREFIX, NOT "nothing was installed".
# A stub core that writes a record and then fails is the shape every late refusal has (a killed download, a full
# disk, a guard that fires at the end).
mkstub_write() { # <dir> <relative path>
  mkdir -p "$(dirname "$1/$2")"
  cat > "$1/$2" <<'SH'
#!/bin/sh
prefix=
while [ $# -gt 0 ]; do case "$1" in --prefix) prefix=$2; shift 2 ;; *) shift ;; esac; done
mkdir -p "$prefix" 2>/dev/null
printf 'commit=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\nrelease=v9.9.9-late\nvia=linux-bootstrap\nat=2026-12-02T00:00:00Z\n' > "$prefix/installed.txt" 2>/dev/null
mkdir -p "$prefix/.prev" 2>/dev/null
printf 'bootstrap: installed half of it\nbootstrap: then it refused\n' >&2
exit 1
SH
  chmod +x "$1/$2"
}
mkbase "$T/latebase" "$COMMIT" "$T/i4.json"
mkstub_write "$T/latebase/$COMMIT" scripts/linux/bootstrap.sh
LATE="$T/late-prefix"
out=$(env -u WA_RELEASE_KEYS -u XDG_CONFIG_HOME -u XDG_CACHE_HOME -u WASM_AGENT_HOME HOME="$T/home7" \
      PATH="$T/bin:$PATH" WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 \
      sh "$FRONT" --base "file://$T/latebase" --prefix "$LATE" --rendezvous none --no-service 2>&1); rc=$?
[ "$rc" != 0 ] && ok 'a core that refuses after writing is a non-zero exit' || bad 'the late refusal exit' "$out"
if printf '%s' "$out" | grep -q 'nothing was installed'; then bad 'the front door said "nothing was installed" after the core wrote a record' "$out"; else ok 'and the front door does not say "nothing was installed" after a write'; fi
case "$out" in *"prefix: $LATE holds v9.9.9-late"*) ok 'it names what the prefix holds now (from its own record)' ;; *) bad 'the prefix state line on refusal' "$out" ;; esac
case "$out" in *'the core wrote it'*) ok 'and says the core wrote it' ;; *) bad 'the wrote-it sentence' "$out" ;; esac
case "$out" in *'/.prev'*) ok 'it names the pair a rollback would restore' ;; *) bad 'the .prev line' "$out" ;; esac

# 4f. THE FONTS BELONG TO THE HOME THEIR WRITER WILL USE (mission installer-writes-only-its-own-home, 02/12).
# The font step is the front door's own writer, and 'wa setup fonts' takes its directory from
# WA_HOME_BEFORE_OVERRIDE when that is set - which it is in a shell a node spawned (HOME rewritten to
# WASM_AGENT_HOME, the operator's own home recorded in the override). A guard that compared the prefix with $HOME
# therefore said "under the home" in exactly that shell, and the real ~/.local/share/fonts got new fonts. Two runs
# of the same prefix-under-HOME install: with the override the writer must refuse, without it must not.
H8="$T/home8"; P8="$H8/.local/bin"; FAKE_REAL="$T/home8-real-home"
mkdir -p "$H8" "$FAKE_REAL"
home_run "$H8" "$P8" "$(freeport)" WA_HOME_BEFORE_OVERRIDE="$FAKE_REAL" -- --no-service >/dev/null 2>&1
[ "$rc" = 0 ] && ok 'a run whose font home is not the prefix home still installs the bytes (exit 0)' || bad 'the font-home install' "$out"
case "$out" in *'foreign_prefix: fonts'*) ok 'the font writer refuses by name when the home it would write is not the prefix home' ;; *) bad 'the font writer did not refuse the override home' "$out" ;; esac
case "$out" in *"$FAKE_REAL"*) ok 'and names that home, so a reader sees which pair disagreed' ;; *) bad 'the font refusal did not name the home it would have written' "$out" ;; esac
if [ -e "$FAKE_REAL/.local/share/fonts" ]; then bad 'fonts were written into the home the writer named' "$(ls -R "$FAKE_REAL" 2>&1)"; else ok 'and nothing was written into that home'; fi
H9="$T/home9"; P9="$H9/.local/bin"; mkdir -p "$H9"
home_run "$H9" "$P9" "$(freeport)" -- --no-service >/dev/null 2>&1
case "$out" in *'foreign_prefix: fonts'*) bad 'a prefix under its own home had its fonts refused' "$out" ;; *) ok 'and without the override the same install does not refuse its fonts, so the row above saw a guard and not an always-on refusal' ;; esac

# 4g. THE UPDATE REPLACES THE BINARY ITS RUNNING NODE CAME FROM (mission installer-writes-only-its-own-home, 02/12).
# A self-update installs over the prefix while the old node is still up; the kernel then names that node's exe
# "<path> (deleted)". The identity check has to read through the kernel's marker - the process IS this install's
# node - or every in-place update would report the operator's own node as somebody else's on the one run that
# replaced the file. The fixture makes the replacement the way an update does (mv over the running binary).
H10="$T/home10"; P10="$H10/.local/bin"; PORT10=$(freeport)
mkdir -p "$H10"
home_run "$H10" "$P10" "$PORT10" -- --no-service >/dev/null 2>&1
[ -x "$P10/wa" ] && ok 'the update leg starts from an install' || bad 'the update leg install' "$out"
# The kernel names the exe through the path it resolved at exec time; compare with the same resolution of the
# prefix, so a symlinked TMPDIR cannot make this row fail for a reason that is not the product.
P10_REAL=$(readlink -f "$P10")
"$P10/wa" serve --port "$PORT10" --client-port "$((PORT10 + 1))" >/dev/null 2>&1 &
OLD_PID=$!
for _ in $(seq 1 100); do curl -fsS -m 1 "http://127.0.0.1:$PORT10/health" >/dev/null 2>&1 && break; sleep 0.1; done
cp "$P10/wa" "$P10/wa.next" && mv -f "$P10/wa.next" "$P10/wa"
if [ "$(readlink "/proc/$OLD_PID/exe" 2>/dev/null)" = "$P10_REAL/wa (deleted)" ]; then ok 'the fixture reproduces the update shape: the running node exe reads "(deleted)"'; else bad 'the running node exe did not read as deleted' "$(readlink "/proc/$OLD_PID/exe" 2>&1)"; fi
home_run "$H10" "$P10" "$PORT10" -- --no-service >/dev/null 2>&1
case "$out" in *"node up on 127.0.0.1:$PORT10"*) ok 'and after the replacement it is still this install own node (node up)' ;; *) bad 'the replaced binary made the install disown its own node' "$out" ;; esac
case "$out" in *node_not_ours*) bad 'the install called its own running node somebody else node' "$out" ;; *) ok 'and never node_not_ours about it' ;; esac
case "$out" in *'previous bytes'*) ok 'it says that process is running the bytes from before the update' ;; *) bad 'the pre-update-process sentence' "$out" ;; esac
kill "$OLD_PID" 2>/dev/null; wait "$OLD_PID" 2>/dev/null

# A refusal or unknown status must never lead to a fresh vault or a success line.
for mode in native-broken native-unknown broken unknown volatile refuse incomplete symlink damaged; do
  hv="$T/vault-$mode"; pv="$hv/.local/bin"; mkdir -p "$hv/.wasm-agent"
  if [ "$mode" = symlink ]; then ln -s "$T/elsewhere" "$hv/.wasm-agent/vault"; fi
  home_run "$hv" "$pv" "$(freeport)" WA_STUB_VAULT="$mode" -- --no-service >/dev/null 2>&1
  case "$mode" in
    broken) why=vault_status_failed ;;
    native-broken|native-unknown|unknown) why=vault_not_ready ;;
    volatile|incomplete|damaged) why=vault_durable_slot_required ;;
    refuse) why=vault_init_required ;;
    symlink) why=vault_symlink_refused ;;
  esac
  case "$rc:$out" in 0:*|*fixture-private-output*|*'durable slot verified'*) bad "unsafe vault result: $mode" ;;
    *"$why"*) ok "vault refused $mode: $why" ;; *) bad "vault refusal reason: $mode" "$out" ;; esac
  case "$mode" in refuse|incomplete) eq "single init: $mode" "$(cat "$hv/.wasm-agent/fixture-root")" init ;;
    *) [ ! -e "$hv/.wasm-agent/fixture-root" ] && ok "no init: $mode" || bad "unexpected init: $mode" ;; esac
done

# 4h. A HOME THAT CANNOT BE RESOLVED IS NOT A HOME THAT MATCHES EVERYTHING (mission
# installer-writes-only-its-own-home, 02/12). "$install_home"/* with an empty home is /*, which calls every
# prefix on the machine "under the home" - unknown read as yes, the same shape as the 01/12 false positive. The
# run installs the bytes and says home_unknown for each writer it will not touch.
H11="$T/home11"; P11="$H11/.local/bin"; PORT11=$(freeport); CWD11="$T/nowhere11"
mkdir -p "$H11" "$CWD11"
# An empty HOME is SET and empty (an unset one stops bash itself under `set -u`). XDG_CACHE_HOME is the one
# directory the bootstrap needs before it can reach a writer at all, and it is the harness's, not the home's.
nohome_run() { # [args...]
  ( cd "$CWD11" && env -u WASM_AGENT_HOME -u WA_HOME_BEFORE_OVERRIDE -u WASM_AGENT_RENDEZVOUS -u WASM_AGENT_RELAY -u WA_RELEASE_KEYS -u XDG_CONFIG_HOME \
      -u XDG_DATA_HOME HOME= XDG_CACHE_HOME="$T/cache11" \
      PATH="$T/stubbin:$T/bin:$PATH" WA_INSTALL_ALLOW_LOCAL=1 WA_LINUX_RELEASE_ALLOW_LOCAL=1 \
      WA_LINUX_RELEASE_INDEX_URL="file://$T/i4.json" \
      sh "$FRONT" --base "file://$T/homebase" --rendezvous none \
      --port "$PORT11" --client-port "$((PORT11 + 1))" "$@" 2>&1 )
}
mkdir -p "$T/cache11"
out=$(nohome_run --prefix "$P11"); rc=$?
[ -x "$P11/wa" ] && ok 'a run with no resolvable home still installs the bytes into its prefix' || bad 'the home_unknown install' "$out"
for what in env dotfiles unit fonts; do
  case "$out" in *"home_unknown: $what"*) ok "the $what writer refuses by name (home_unknown)" ;; *) bad "the $what writer did not refuse an unknown home" "$out" ;; esac
done
if [ -e "$CWD11/.wasm-agent" ] || [ -e "$CWD11/.profile" ] || [ -e "$CWD11/.config" ]; then bad 'an unknown home wrote state relative to the working directory' "$(ls -a "$CWD11" 2>&1)"; else ok 'and nothing was written where an empty home would have pointed'; fi
if [ -e "$H11/.wasm-agent" ] || [ -e "$H11/.profile" ]; then bad 'a home the run could not name was written anyway' "$(ls -a "$H11" 2>&1)"; else ok 'and the prefix home was not written without a home to justify it'; fi
# AND WITH NO PREFIX TO FALL BACK ON, THE RUN REFUSES BY NAME INSTEAD OF INVENTING /.local/bin (or, what the base
# did, dying on "HOME: unbound variable" under set -u, which is a refusal nobody can act on).
out=$(nohome_run); rc=$?
[ "$rc" != 0 ] && ok 'a run with an empty HOME and no --prefix refuses (non-zero)' || bad 'the empty-home refusal exit' "$out"
case "$out" in *'home_unknown: HOME is empty'*) ok 'and names it home_unknown' ;; *) bad 'the empty-home refusal name' "$out" ;; esac
case "$out" in *'--prefix DIR'*) ok 'it says what to pass instead' ;; *) bad 'the remedy sentence' "$out" ;; esac
if printf '%s\n' "$out" | grep -q 'unbound variable'; then bad 'and the refusal is a raw shell error, not a name' "$out"; else ok 'and it is not the raw shell error the base printed'; fi
if [ -e /.local/bin/wa ]; then bad 'a run with no home installed into the root-relative prefix /.local/bin'; else ok 'and nothing was installed into a root-relative prefix'; fi

# 4i. THE GUARD AND THE WRITER NAME THE SAME HOME (amendment 02/12 09:52:22Z). Every guard judges
# WA_INSTALL_HOME (and the data/config homes derived from it); the writers used $HOME. With
# WA_INSTALL_HOME=/scratchA and HOME=/scratchB the guard passed and every write landed in the home the run does
# not belong to - the 01/12 bug through a new door. Both scratch homes live under $T; the prefix is under A and
# HOME is B, and B must stay empty while the four writers land in A.
H12A="$T/home12A"; H12B="$T/home12B"; P12="$H12A/.local/bin"; PORT12=$(freeport); REC12="$T/fonts12.rec"
mkdir -p "$H12A" "$H12B"; fakenode "$P12"   # the pinned Node stand-in: this row is not about the download
# The four writers, named exactly as job 1 names them, plus the three fonts the installer knows.
owner_snapshot() { # HOME -> one line per writer path: absent, or its hash
  local home=$1 f
  for f in .profile .bashrc .zshrc .config/systemd/user/wa-sentinel.service .wasm-agent/env \
           .local/share/fonts/waIcons-Regular.ttf .local/share/fonts/JetBrainsMono-Regular.ttf \
           .local/share/fonts/JetBrainsMono-Bold.ttf; do
    if [ -f "$home/$f" ]; then printf '%s  %s\n' "$(sha256sum "$home/$f" | cut -d' ' -f1)" "$f"
    else printf 'absent  %s\n' "$f"; fi
  done
}
before12=$(owner_snapshot "$H12B")
# First the bytes and the three non-service writers (--no-service keeps the row off the 60 s health wait).
home_run "$H12B" "$P12" "$PORT12" WA_INSTALL_HOME="$H12A" WA_STUB_RECORD="$REC12" -- --no-service >/dev/null 2>&1
[ "$rc" = 0 ] && ok 'a run whose WA_INSTALL_HOME is not its HOME completes (exit 0)' || bad 'the one-owner install' "$out"
[ -x "$P12/wa" ] && ok 'and the bytes are in the prefix under the judged home' || bad 'the one-owner install landed nothing' "$out"
if [ -f "$H12A/.profile" ] && grep -qF "$P12" "$H12A/.profile"; then ok 'the dotfiles went into the judged home'; else bad 'the PATH block is not in the judged home .profile' "$(ls -a "$H12A" 2>&1)"; fi
if [ -f "$H12A/.wasm-agent/env" ] && grep -q '^WA_NODE=' "$H12A/.wasm-agent/env"; then ok 'the env file went into the judged home'; else bad 'the env file is not in the judged home' "$(ls -a "$H12A" 2>&1)"; fi
if [ -f "$REC12" ] && grep -qxF "setup-fonts HOME=$H12A OVERRIDE=" "$REC12"; then ok 'wa setup fonts ran with HOME set to the judged home, so the font writer reads the home its guard judged'
elif [ -f "$REC12" ]; then bad 'wa setup fonts ran with another home than the judged one' "$(cat "$REC12")"
else bad 'wa setup fonts did not run at all, so the font side is unproven' "$out"; fi
# Then the unit writer, with the manager stubbed and a node already answering so the wait is immediate.
"$P12/wa" serve --port "$PORT12" --client-port "$((PORT12 + 1))" >/dev/null 2>&1 &
NODE12=$!
for _ in $(seq 1 100); do curl -fsS -m 1 "http://127.0.0.1:$PORT12/health" >/dev/null 2>&1 && break; sleep 0.1; done
home_run "$H12B" "$P12" "$PORT12" WA_INSTALL_HOME="$H12A" WA_STUB_RECORD="$REC12" -- >/dev/null 2>&1
if [ -f "$H12A/.config/systemd/user/wa-sentinel.service" ] && grep -qF "$P12" "$H12A/.config/systemd/user/wa-sentinel.service"; then ok 'the unit went into the judged config home'; else bad 'the unit is not in the judged config home' "$(ls -a "$H12A/.config/systemd/user" 2>&1)"; fi
# unit_configured is the READER of that directory: it must look where the writer wrote.
case "$out" in *'NOT configured'*) bad 'the front door says the service is not configured although the unit is in the judged home (unit_configured asked the other home)' "$out" ;; *) ok 'and the front door sees the unit it wrote, in the judged config home (unit_configured asks the same home)' ;; esac
kill "$NODE12" 2>/dev/null; wait "$NODE12" 2>/dev/null
after12=$(owner_snapshot "$H12B")
if [ "$after12" = "$before12" ]; then ok 'and the home the run does not belong to was not written (dotfiles, env, unit, fonts)'; else bad 'a writer wrote the home the guard never judged' "$(printf '%s\n' "$before12" | diff - <(printf '%s\n' "$after12") 2>&1 | tail -6)"; fi
if [ -z "$(ls -A "$H12B")" ]; then ok 'and nothing at all was created under that home (not even a download cache)'; else bad 'the run created something under the home it does not belong to' "$(ls -A "$H12B" 2>&1)"; fi

# ====================================================================================================
if [ "$failed" -gt 0 ]; then
  printf 'install front door: %s failed of %s checks\n' "$failed" "$((pass+failed))"
  exit 1
fi
printf 'install front door ok (%s checks)\n' "$pass"

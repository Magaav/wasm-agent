#!/usr/bin/env bash
# Fixture suite for the PUBLIC Linux bundle channel's publisher and its freshness check:
# `scripts/publish-linux-channel.sh` and `scripts/check-linux-channel-fresh.sh`.
#
# WHAT IT COVERS, and why each row exists:
#   * the freshness check's THREE answers - fresh, stale, unknown - over a real git history with real
#     node-<sha12> tags, because the defect it guards was a silent lag (23 days, 22/11) and a check that can
#     only say "ok" or "not ok" cannot tell a stale channel from an unreadable one;
#   * the publisher's refusals, each by NAME and each with the index left untouched: build_failed,
#     release_not_signed, release_key_not_trusted, publish_failed, publish_not_readback, source_dirty,
#     target_unsupported, tag_invalid;
#   * a SUCCESSFUL cut over a fake GitHub: two bundles, one signed SHA256SUMS naming both archives, one index
#     entry per target whose fields are the ones scripts/linux/bootstrap.sh accepts, and the older entries
#     kept below the new ones;
#   * the case the mission exists for: a channel published for a commit OLDER than the newest node release is
#     refused as index_stale - the cut that skipped the channel cannot report a published channel;
#   * --no-publish: real bundles and a real signature, and nothing uploaded, no index written.
#
# WHAT IT DOES NOT COVER: the bundle itself. `scripts/release-linux.sh` is the fixture's own stand-in here (it
# would otherwise compile the whole node twice), so the cargo/zig build is not exercised by this suite - it is
# exercised by the next real `wa factory release`, and by `scripts/release-linux.sh --local` by hand. The signing
# key is the committed fixture key (tests/fixtures/release-sign/keys.txt), never the vault's.
#
# Hermetic by construction: its own HOME, its own git repository, its own gh. No network, no vault, no cargo,
# and it refuses to run when the home it was given is the operator's own.
# ONE OWNER for "run git where this row means, not where the caller redirects git" (27/11): a suite started from a git
# hook exports GIT_DIR/GIT_INDEX_FILE/GIT_WORK_TREE, and a bare `git init`/`git config` then writes into the shared
# repository instead of this row’s fixture. scripts/lib/git-env.sh is the one place that clears them.
. "$(cd "$(dirname "$0")/.." && pwd)/scripts/lib/git-env.sh"
git() { wa_git "$@"; }
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/wa-linux-channel-test.XXXXXX") || { printf 'FAIL tmpdir_unavailable: cannot create a temp dir under %s (set TMPDIR)\n' "${TMPDIR:-/tmp}" >&2; exit 1; }
trap 'rm -rf "$T"' EXIT
# THE HOME THIS TEST WRITES IS ITS OWN, and it says so before it writes anything: the publisher signs, commits
# and rewrites an index, and every one of those would touch the operator's real state by default.
case "${HOME:-}" in ""|/|/root|"$T"*) : ;; *) : ;; esac
unset WASM_AGENT_HOME
export HOME="$T/home"
mkdir -p "$HOME"
if [ "$HOME" = "${REAL_HOME:-/home/$(id -un)}" ]; then printf 'REFUSED scratch_home_is_real: refusing to run in %s\n' "$HOME" >&2; exit 2; fi
export XDG_CACHE_HOME="$T/cache"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email fixture@example.invalid
git config --global user.name "Linux channel fixture"
git config --global init.defaultBranch main
export WA_RELEASE_KEYS="$ROOT/tests/fixtures/release-sign/keys.txt"
export PATH="$T/bin:$PATH"

pass=0; failed=0
ok()  { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad() { failed=$((failed+1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | tail -8 | sed 's/^/     /'; }

# Keep manifest and checksum valid: only the client layout is incomplete.
if python3 - "$ROOT/scripts/stage-windows-client.py" "$T" <<'WINDOWSVIEW'
import hashlib, json, pathlib, runpy, sys, zipfile
api = runpy.run_path(sys.argv[1])
commit, version = 'a' * 40, '0.1.0-aaaaaaaaaaaa'
view = ['ui/omni.js', 'ui/terminal/display.wasm', 'ui/terminal/profile.json',
        'ui/terminal/WA-Mono-Regular.ttf', 'ui/terminal/LICENSE.txt']
for i, missing in enumerate(['legacy', 'complete', 'import-only', *view]):
    out = pathlib.Path(sys.argv[2]) / ('view-' + str(i))
    out.mkdir()
    files = dict.fromkeys(api['REQUIRED'], b'fixture')
    files['ui/app.js'] = b'old page' if missing == 'legacy' else b'import("./omni.js")'
    if missing not in ('legacy', 'import-only'):
        files.update({p: b'asset' for p in view if p != missing})
    records = [dict(path=p, bytes=len(b), sha256=hashlib.sha256(b).hexdigest()) for p, b in files.items()]
    manifest = dict(schema=1, source_commit=commit, version=version, target='x86_64-pc-windows-gnu', files=records)
    for phase in ('stage', 'check_client'):
        archive = out / api['ASSET']
        with zipfile.ZipFile(archive, 'w') as z:
            z.comment = api['binding'](commit, version)
            for p, data in files.items():
                z.writestr(p, data)
            if phase == 'stage':
                z.writestr('manifest.json', json.dumps(manifest))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        pathlib.Path(str(archive) + '.sha256').write_bytes(f'{digest}  {archive.name}\n'.encode())
        try:
            if phase == 'stage':
                api['stage'](archive, commit, out / 'client', version, digest)
            else:
                api['check_client'](out, commit, version)
        except ValueError as exc:
            if missing in ('legacy', 'complete') or 'incomplete Windows terminal view' not in str(exc):
                raise
        else:
            if missing not in ('legacy', 'complete'):
                raise AssertionError(f'{phase} accepted {missing}')
WINDOWSVIEW
then ok 'Windows terminal view: complete or legacy only, before and after staging'
else bad 'Windows terminal view archive validation'; fi

# ---------------------------------------------------------------- the fake GitHub
#
# It reads and writes files, and that is the point: the publisher is held to the effect (the asset is ON the
# release, with the size it measured), never to the command it ran. The state is one directory per tag. The fake
# itself is SHARED with the channel step's end-to-end row (scripts/lib/fake-gh.sh): two copies would drift, and a
# row would then be green against a GitHub that does not exist.
mkdir -p "$T/bin" "$T/gh"
# shellcheck source=lib/fake-gh.sh
. "$ROOT/scripts/lib/fake-gh.sh"
wa_fake_gh_install "$T/bin" || { printf 'FAIL fake_gh_unavailable
' >&2; exit 1; }
export FAKE_GH_STATE="$T/gh"

# The fixture stand-in must sign the supplied bytes, not regenerate the rows.
export WA_TEST_FIXTURE_SIGNER="$ROOT/scripts/lib/release-fixture-sign.py"

# ---------------------------------------------------------------- the fixture repository
#
# A real git repository with a real history and real node-<sha12> tags: the freshness check is a comparison of
# two COMMITS' times, so a fixture that faked those would prove nothing.
repo="$T/repo"
mkdir -p "$repo"
git -C "$repo" init -q .
mkdir -p "$repo/scripts/lib" "$repo/releases"
# The channel index is IGNORED in this fixture and not tracked: the cases rewrite it between runs, and a
# tracked copy would make every case after the first one `source_dirty` (the publisher's own refusal) - which is
# exactly what happened on the first run of this suite.
printf 'releases/index-linux.json\n' > "$repo/.gitignore"
# THE VERSION, the one owner of the number the channel publishes under (v<version>): the constant in
# lua/core/build_identity.lua, which the release writes.
mkdir -p "$repo/lua/core"
printf 'local M = {}\nM.PRODUCT_VERSION = "0.1.0"\nreturn M\n' > "$repo/lua/core/build_identity.lua"
cp "$ROOT/scripts/publish-linux-channel.sh" "$ROOT/scripts/check-linux-channel-fresh.sh" "$repo/scripts/"
# The verifier is the REAL one: a signature is worth what the verifier says it is, so the fixture judges the
# publisher's chain with the same code a node installs with.
cp "$ROOT/scripts/lib/release-signing.sh" "$ROOT/scripts/lib/release-completeness.sh" "$repo/scripts/lib/"
cp "$ROOT/scripts/stage-windows-client.py" "$ROOT/scripts/install-windows.ps1" "$repo/scripts/"
cp "$ROOT/scripts/lib/release-latest.sh" "$repo/scripts/lib/"
cat > "$repo/scripts/publish-windows.sh" <<'WINDOWS'
set -eu
[ "$1" = --tree ] && [ "$3" = --commit ] && [ "$5" = --version ] && [ "$7" = --build-only ] && [ "$#" = 7 ]
[ "$6" = "${EXPECTED_TAG#v}-${4:0:12}" ]
echo build >> "$HOME/windows-builds"
path="$HOME/wasm-agent-$6-windows-x64.zip"
digest=$(python3 - "$path" "${WINDOWS_COMMIT_OVERRIDE:-$4}" "$6" "${FAKE_GH_FAIL:-}" <<'PYZIP'
import hashlib, json, pathlib, sys, zipfile
path, commit, version, fault = pathlib.Path(sys.argv[1]), *sys.argv[2:]
names = ['wa.exe', 'wa-term.exe', 'wa-operations-supervisor.exe', 'wa-window.exe',
         'WebView2Loader.dll', 'ui/index.html', 'scripts/lib/windows-bash.ps1', 'LICENSE',
         'assets/terminal/WA-Mono-Regular.ttf', 'assets/terminal/profile.json', 'assets/terminal/LICENSE.txt', 'scripts/terminal-profile.ps1']
if fault == 'missing_terminal_face': names.remove('assets/terminal/WA-Mono-Regular.ttf')
with zipfile.ZipFile(path, 'w') as package:
    records = []
    for name in names:
        data = (name + commit).encode()
        package.writestr(name, data)
        records.append(dict(path=name, bytes=len(data), sha256=hashlib.sha256(data).hexdigest()))
    if fault == 'duplicate_record': records.append(records[0])
    if fault == 'duplicate_member': package.writestr('WA.EXE', b'other')
    if fault == 'bad_member': records[0]['bytes'] += 1
    target = 'aarch64-pc-windows-msvc' if fault == 'wrong_target' else 'x86_64-pc-windows-gnu'
    package.writestr('manifest.json', json.dumps(dict(schema=1, source_commit=commit, version=version,
                     target=target, files=records)))
digest = hashlib.sha256(path.read_bytes()).hexdigest()
path.with_suffix('.zip.sha256').write_text(f'{digest}  {path.name}\n')
print(digest)
PYZIP
)
case "${FAKE_GH_FAIL:-}" in
  receipt_swap) digest=$(printf '%064d' 0) ;;
  duplicate_receipt) printf 'windows-channel\tbuilt\t%s\t%s\t%s\n' "$6" "$digest" "$path" ;;
esac
printf 'windows-channel\tbuilt\t%s\t%s\t%s\n' "$6" "$digest" "$path"
WINDOWS
wa_fake_gh_seed_components "$repo" "$FAKE_GH_STATE" || exit 1
component_dir=$(printf '%s\n' "$FAKE_GH_STATE"/components-*)
chmod +x "$repo/scripts/publish-linux-channel.sh" "$repo/scripts/check-linux-channel-fresh.sh"
# The builder stand-in: the real script's contract (one bundle directory + one archive + a bundle.manifest that
# names the commit, the triple and local_only=0), and the failure modes the publisher must survive by name.
cat > "$repo/scripts/release-linux.sh" <<'BUILD'
#!/usr/bin/env bash
set -uo pipefail
commit=; out=; triple=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --commit) commit=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --target) triple=$2; shift 2 ;;
    *) shift ;;
  esac
done
[ "${WA_TEST_BUILD_FAIL:-0}" = 1 ] && { echo 'release-linux: build_failed: fixture' >&2; exit 1; }
name_triple=$triple; name_commit=$commit
recorded_triple=${WA_TEST_BUILD_TARGET:-$triple}
recorded_commit=${WA_TEST_BUILD_COMMIT:-$commit}
short=${name_commit:0:12}
case "$name_triple" in x86_64-*) arch=x64 ;; *) arch=arm64 ;; esac
name="wa-linux-$arch-musl-$short"
stage="$out/$name"
rm -rf "$stage" "$out/$name.tar.gz"; mkdir -p "$stage/ui" "$stage/scripts/linux"
printf 'fake wa %s\n' "$commit" > "$stage/wa"
printf 'fake sentinel %s\n' "$commit" > "$stage/wa-sentinel"
printf '<html>\n' > "$stage/ui/index.html"
printf '#!/bin/sh\n# the installer core this bundle ships\n' > "$stage/scripts/linux/bootstrap.sh"
chmod +x "$stage/scripts/linux/bootstrap.sh"
( cd "$stage" && find . -type f ! -name files.sha256 -printf '%P\n' | LC_ALL=C sort | while IFS= read -r f; do sha256sum -- "$f"; done ) > "$stage/files.sha256"
printf 'schema=wa-linux-bundle/1\nsource_commit=%s\ntarget_triple=%s\narch=%s\nnode_version=24.22.1\nlocal_only=%s\nbuilt_utc=%s\nfiles_sha256=%s\n' \
  "$recorded_commit" "$recorded_triple" "$arch" "${WA_TEST_BUILD_LOCAL:-0}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  "$(sha256sum "$stage/files.sha256" | cut -d' ' -f1)" > "$stage/bundle.manifest"
tar -C "$out" -czf "$out/$name.tar.gz" "$name" || exit 1
# Gzip permits zero padding; ensure the two lengths differ for the swap case.
[ "$arch" != arm64 ] || dd if=/dev/zero bs=1024 count=1 status=none >> "$out/$name.tar.gz" || exit 1
echo "release-linux: bundle $out/$name.tar.gz"
BUILD
chmod +x "$repo/scripts/release-linux.sh"
# The signer stand-in: the committed fixture key, and the two ways a signature is wrong (made by nobody, made
# by a key this project does not trust).
cat > "$repo/scripts/sign-release.sh" <<'SIGN'
#!/usr/bin/env bash
set -uo pipefail
sums=$1; out=${2:-$1.sig}
case "${WA_TEST_SIGN:-ok}" in
  fail) echo 'sign-release: release_signing_unavailable: fixture' >&2; exit 3 ;;
esac
# Same public test seeds and fixture implementation as release-fixture-sign.py.
python3 - "$WA_TEST_FIXTURE_SIGNER" "$sums" "$out" "${WA_TEST_SIGN:-ok}" <<'PY'
import hashlib, pathlib, runpy, sys
fixture = runpy.run_path(sys.argv[1])
vault = fixture['load']('fixture', fixture['ROOT'] + '/vault/wa_vault.py')
seed = fixture['fixture_seed']('X' if sys.argv[4] == 'untrusted' else 'A')
key = hashlib.sha256(vault.ed25519_public(seed)).hexdigest()[:16]
digest = hashlib.sha256(pathlib.Path(sys.argv[2]).read_bytes()).digest()
sig = vault.ed25519_sign(seed, digest).hex()
pathlib.Path(sys.argv[3]).write_text(f'wa-release-signature v1\nkey release-signing-{key}\n'
                                    f'alg ed25519\nsha256 {digest.hex()}\nsig {sig}\n')
PY
SIGN
chmod +x "$repo/scripts/sign-release.sh"
printf '{\n  "schema": "wasm-agent-linux-release-index",\n  "schema_version": 1,\n  "notes": "newest first",\n  "releases": []\n}\n' > "$repo/releases/index-linux.json"
git -C "$repo" add -A >/dev/null 2>&1
git -C "$repo" -c commit.gpgsign=false commit -q -m 'fixture: the channel publisher and its builder stand-in'

index_entry() { # COMMIT TARGET [TAG] -> one index entry (newest-first order is the caller's job)
  printf '{"tag":"%s","commit":"%s","commit_short":"%s","target":"%s","arch":"x64","manifest_sha256":"%064d","url":"https://github.com/Magaav/wasm-agent/releases/download/%s/wa-linux-x64-musl-%s.tar.gz","size":10,"node_version":"24.22.1","built_utc":"2026-10-01T00:00:00Z"}' \
    "${3:-v0.0.0-old}" "$1" "${1:0:12}" "$2" 0 "${3:-v0.0.0-old}" "${1:0:12}"
}
write_index() { # COMMIT_OF_NEWEST_ENTRY [TARGET]
  printf '{\n  "schema": "wasm-agent-linux-release-index",\n  "schema_version": 1,\n  "notes": "newest first",\n  "generated_utc": "2026-10-01T00:00:00Z",\n  "releases": [\n    %s\n  ]\n}\n' \
    "$(index_entry "$1" "${2:-x86_64-unknown-linux-musl}")" > "$repo/releases/index-linux.json"
}

# Three commits with three real dates: OLD (1/10), MID (20/11), NEW (22/11). The dates are what the freshness
# check compares, so they are set on the commits and not on the tags.
commit_at() { # MESSAGE DATE -> sha
  local message=$1 date=$2
  printf '%s\n' "$message" >> "$repo/HISTORY"
  git -C "$repo" add -A >/dev/null 2>&1
  GIT_AUTHOR_DATE="$date" GIT_COMMITTER_DATE="$date" git -C "$repo" -c commit.gpgsign=false commit -q -m "$message" >/dev/null
  git -C "$repo" rev-parse HEAD
}
OLD=$(commit_at 'fixture: the oldest commit' '2026-10-01T00:00:00Z')
MID=$(commit_at 'fixture: a middle commit' '2026-11-20T00:00:00Z')
NEW=$(commit_at 'fixture: the newest commit' '2026-11-22T00:00:00Z')
git -C "$repo" tag "node-${MID:0:12}" "$MID"
git -C "$repo" tag "node-${NEW:0:12}" "$NEW"

fresh_check() { out=$(bash "$repo/scripts/check-linux-channel-fresh.sh" --index "$repo/releases/index-linux.json" --repo "$repo" 2>&1); rc=$?; }

# ---------------------------------------------------------------- the freshness check's answers
write_index "$NEW"
fresh_check
[ "$rc" = 0 ] && grep -q '^fresh:' <<<"$out" && ok 'the index naming the newest node release is fresh (exit 0)' || bad 'fresh verdict' "$out"
write_index "$MID"
fresh_check
[ "$rc" = 1 ] && grep -q '^stale:' <<<"$out" && grep -q 'node-' <<<"$out" && ok 'an index older than the newest node release is STALE (exit 1), and it names both commits' || bad 'stale verdict' "$out"
write_index "$OLD"
fresh_check
[ "$rc" = 1 ] && grep -q '^stale:' <<<"$out" && ok 'the 22/11 shape - a channel 23 days behind the releases - is stale' || bad 'stale verdict (old)' "$out"
cp "$repo/releases/index-linux.json" "$T/index.keep"
rm -f "$repo/releases/index-linux.json"
fresh_check
[ "$rc" = 2 ] && grep -q '^unknown: index_missing' <<<"$out" && ok 'a missing index is UNKNOWN (exit 2), never fresh' || bad 'missing index' "$out"
printf 'not json\n' > "$repo/releases/index-linux.json"
fresh_check
[ "$rc" = 2 ] && grep -q '^unknown: unparseable' <<<"$out" && ok 'an unparseable index is unknown' || bad 'unparseable index' "$out"
printf '{"schema":"something-else","schema_version":1,"releases":[]}\n' > "$repo/releases/index-linux.json"
fresh_check
[ "$rc" = 2 ] && grep -q '^unknown: foreign_schema' <<<"$out" && ok 'a foreign schema is unknown (not an empty channel)' || bad 'foreign schema' "$out"
printf '{"schema":"wasm-agent-linux-release-index","schema_version":1,"releases":[]}\n' > "$repo/releases/index-linux.json"
fresh_check
[ "$rc" = 1 ] && grep -q '^stale: index_empty' <<<"$out" && ok 'an empty channel is stale: a fresh machine has nothing to install' || bad 'empty index' "$out"
write_index "$(printf 'deadbeef%.32d' 0)"
fresh_check
[ "$rc" = 2 ] && grep -q '^unknown: commit_unknown' <<<"$out" && ok 'an entry naming a commit this repository does not have is unknown' || bad 'unknown commit' "$out"
cp "$T/index.keep" "$repo/releases/index-linux.json"
# and a repository that never cut a release: nothing for the channel to keep up with
moved=$(git -C "$repo" for-each-ref --format='%(refname:short)' refs/tags/node-*)
for t in $moved; do git -C "$repo" tag -d "$t" >/dev/null 2>&1; done
fresh_check
[ "$rc" = 0 ] && grep -q 'no node-' <<<"$out" && ok 'with no node release yet the channel cannot be behind: fresh, and the line says why' || bad 'no node release' "$out"
git -C "$repo" tag "node-${MID:0:12}" "$MID"; git -C "$repo" tag "node-${NEW:0:12}" "$NEW"

# ---------------------------------------------------------------- the publisher
index_now() { sha256sum "$repo/releases/index-linux.json" | cut -d' ' -f1; }

write_index "$OLD"
before=$(index_now)
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --check 2>&1); rc=$?
[ "$rc" = 0 ] && grep -q 'would build' <<<"$out" && grep -q 'wa-linux-.*-musl-' <<<"$out" && [ "$(index_now)" = "$before" ] && ok '--check prints the plan and writes neither an entry nor a bundle' || bad '--check' "$out"

out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --targets aarch64-unknown-linux-gnu 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'target_unsupported' <<<"$out" && ok 'a triple this channel does not publish is refused by name (allow-list)' || bad 'target allow-list' "$out"
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --tag 'not a tag' 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'tag_invalid' <<<"$out" && ok 'an invalid tag is refused by name' || bad 'tag_invalid' "$out"
printf 'dirty\n' >> "$repo/HISTORY"
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'source_dirty' <<<"$out" && [ "$(index_now)" = "$before" ] && ok 'a dirty tree is refused before anything is built (source_dirty)' || bad 'source_dirty' "$out"
git -C "$repo" checkout -- HISTORY >/dev/null 2>&1

# Missing descriptor: fake gh reports a successful partial download. None of
# the publish, deferred-upload or existing-index paths may accept it.
mv "$component_dir/fixture.json" "$T/descriptor" || exit 1
for mode in normal deferred reuse; do
  args=()
  case "$mode" in
    deferred)
      out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --no-publish 2>&1) \
        || bad 'offline preparation with incomplete components' "$out"
      args=(--upload-only) ;;
    reuse) args=(--verify-components-only) ;;
  esac
  out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" "${args[@]}" 2>&1); rc=$?
  [ "$rc" = 1 ] && grep -q 'component_release_missing: .*fixture.json' <<<"$out" \
    && grep -q 'component_release_incomplete' <<<"$out" && [ "$(index_now)" = "$before" ] \
    && [ ! -e "$FAKE_GH_STATE/v0.1.0" ] \
    && ok "$mode: incomplete components refuse without upload or index write" || bad "$mode component gate" "$out"
done
mv "$T/descriptor" "$component_dir/fixture.json" || exit 1
for fault in wrong_size prefix_size swapped_sizes; do
  out=$(FAKE_GH_FAIL=$fault bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --tag v0.1.0-$fault 2>&1); rc=$?
  [ "$rc" = 1 ] && grep -q 'publish_not_readback' <<<"$out" && [ "$(index_now)" = "$before" ] \
    && ok "$fault: readback rejected and index unchanged" || bad "$fault readback" "$out"
done

# WA_TEST_BUILD_FAIL: nothing uploaded, index untouched
out=$(WA_TEST_BUILD_FAIL=1 bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'build_failed' <<<"$out" && [ "$(index_now)" = "$before" ] && ok 'a failed build is named (build_failed) and writes no entry' || bad 'build_failed' "$out"
out=$(WA_TEST_BUILD_LOCAL=1 bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'local_bundle' <<<"$out" && ok 'a --local test bundle is not publishable (local_bundle)' || bad 'local_bundle' "$out"
out=$(WA_TEST_BUILD_TARGET=x86_64-unknown-linux-gnu bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --targets x86_64-unknown-linux-musl 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'target_mismatch' <<<"$out" && ok 'a bundle built for another triple than the one asked for is refused (target_mismatch)' || bad 'target_mismatch' "$out"
out=$(WA_TEST_BUILD_COMMIT=$OLD bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'commit_mismatch' <<<"$out" && ok 'a bundle built from another commit is refused (commit_mismatch)' || bad 'commit_mismatch' "$out"
out=$(WA_TEST_SIGN=fail bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'release_not_signed' <<<"$out" && [ "$(index_now)" = "$before" ] && ok 'an unsigned set is never published or indexed (release_not_signed)' || bad 'release_not_signed' "$out"
out=$(WA_TEST_SIGN=untrusted bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'release_key_not_trusted' <<<"$out" && [ "$(index_now)" = "$before" ] && ok 'a signature from a key this tree does not trust is refused here, before an install could refuse it' || bad 'release_key_not_trusted' "$out"
out=$(FAKE_GH_FAIL=auth bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'publish_needs_credentials' <<<"$out" && ! grep -q 'building' <<<"$out" && ok 'a signed-out gh refuses BEFORE the bundle build, and names the fix' || bad 'publish_needs_credentials' "$out"
out=$(FAKE_GH_FAIL=publish bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'publish_failed' <<<"$out" && [ "$(index_now)" = "$before" ] && ok 'a failed upload leaves the index untouched (an entry must never name bytes that are not there)' || bad 'publish_failed' "$out"
out=$(FAKE_GH_FAIL=readback bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'publish_not_readback' <<<"$out" && [ "$(index_now)" = "$before" ] && ok 'an upload that does not read back is not a publish (publish_not_readback)' || bad 'publish_not_readback' "$out"

# --no-publish: the builds and the signature are real, gh is never asked, the index is not written. The proof
# that gh was not asked is the state of the fake release BEFORE and AFTER - an earlier case leaves rows there
# (the readback case publishes and then loses its archives), so "the directory does not exist" was an assertion
# about the wrong thing.
before=$(index_now)
ghstate_before=$(find "$FAKE_GH_STATE" -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum)
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --no-publish 2>&1); rc=$?
ghstate_after=$(find "$FAKE_GH_STATE" -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum)
[ "$rc" = 0 ] && grep -q 'not published (--no-publish)' <<<"$out" && [ "$(index_now)" = "$before" ] \
  && [ "$ghstate_after" = "$ghstate_before" ] \
  && ok '--no-publish builds and signs, uploads nothing and writes no entry' || bad '--no-publish' "$out"

# -------- THE CUT ITSELF: a channel published for a commit older than the newest release is refused as stale
write_index "$OLD"
git -C "$repo" reset -q --hard "$MID" >/dev/null 2>&1
before=$(index_now)
index_mid=$(index_now)
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'index_stale' <<<"$out" && ok 'a channel published for a commit older than the newest node release fails as index_stale: the cut cannot claim a channel it did not bring up to date' || bad 'index_stale' "$out"

# -------- the success: the newest commit, two targets, one signed sums, one entry per target
git -C "$repo" reset -q --hard "$NEW" >/dev/null 2>&1
write_index "$NEW"
old_entries=$(grep -c '"tag"' "$repo/releases/index-linux.json")
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
if [ "$rc" = 0 ]; then
  ok 'a cut of the newest commit publishes both bundles and writes the entries'
else
  bad 'publish two targets' "$out"
fi
short=${NEW:0:12}
[ -f "$FAKE_GH_STATE/v0.1.0/wa-linux-x64-musl-$short.tar.gz" ] && [ -f "$FAKE_GH_STATE/v0.1.0/wa-linux-arm64-musl-$short.tar.gz" ] \
  && ok 'the release carries both archives' || bad 'both archives on the release' "$(ls -R "$FAKE_GH_STATE" 2>&1)"
[ -f "$FAKE_GH_STATE/v0.1.0/SHA256SUMS.sig" ] && ok 'and the signed SHA256SUMS beside them (the installer refuses a release without it)' || bad 'signature uploaded'
grep -q "wa-linux-x64-musl-$short.tar.gz" "$FAKE_GH_STATE/v0.1.0/SHA256SUMS" 2>/dev/null   && grep -q "wa-linux-arm64-musl-$short.tar.gz" "$FAKE_GH_STATE/v0.1.0/SHA256SUMS" 2>/dev/null   && ok 'one SHA256SUMS naming both archives (accumulated, not the last one winning)' || bad 'sums rows' "$(cat "$FAKE_GH_STATE/v0.1.0/SHA256SUMS" 2>&1)"
out=$(python3 - "$repo/releases/index-linux.json" "$NEW" <<'PY'
import json, re, sys
doc = json.load(open(sys.argv[1])); commit = sys.argv[2]
rows = [r for r in doc.get("releases", []) if r.get("commit") == commit]
problems = []
if len(rows) != 2: problems.append("expected 2 entries for the commit, found %d" % len(rows))
if [r.get("target") for r in rows] != ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"]:
    problems.append("targets: %r" % [r.get("target") for r in rows])
for r in rows:
    # the contract scripts/linux/bootstrap.sh accepts, field by field
    if not re.fullmatch(r"[0-9a-f]{40}", str(r.get("commit"))): problems.append("commit")
    if not re.fullmatch(r"[0-9a-f]{64}", str(r.get("manifest_sha256"))): problems.append("manifest_sha256")
    if not str(r.get("url", "")).startswith("https://github.com/"): problems.append("url")
    if not isinstance(r.get("size"), int) or r["size"] <= 0: problems.append("size")
    if not r.get("node_version") or not r.get("tag"): problems.append("tag/node_version")
    if not re.fullmatch(r"[0-9a-f]{64}", str(r.get("installer_sha256", ""))): problems.append("installer_sha256")
    if r.get("commit_short") != commit[:12]: problems.append("commit_short")
if doc["releases"][0]["commit"] != commit: problems.append("the new entries are not first (the index is newest-first)")
print("\n".join(problems) if problems else "OK")
PY
)
[ "$out" = OK ] && ok 'each entry carries every field scripts/linux/bootstrap.sh validates, and they are newest-first' || bad 'entry contract' "$out"
# THE TAG IS THE PRODUCT VERSION (Victor, 22/11): v0.1.0 from the tree's VERSION, not a per-commit tag.
python3 - "$repo/releases/index-linux.json" <<'PY' > "$T/tagcheck" 2>&1
import json, sys
doc = json.load(open(sys.argv[1]))
print(chr(10).join(sorted({str(r.get("tag")) for r in doc.get("releases", [])})))
PY
tag_seen=$(cat "$T/tagcheck")
if [ "$tag_seen" = "v0.1.0" ]; then ok "every entry names the release v0.1.0 (the tree VERSION file)"; else bad "entry tag" "$tag_seen"; fi
kept=$(grep -c '"tag"' "$repo/releases/index-linux.json")
[ "$kept" -gt "$old_entries" ] && ok 'the older entries are kept below the new ones (the channel keeps its history)' || bad 'history kept' "$kept vs $old_entries"
# Re-running is idempotent by EFFECT: the same two entries, not four.
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
after=$(grep -c '"tag"' "$repo/releases/index-linux.json")
[ "$rc" = 0 ] && [ "$after" = "$kept" ] && ok 'a second cut of the same commit replaces its entries instead of duplicating them' || bad 'idempotent rerun' "$out"

# An existing version tag cannot bypass the gate or clobber signed assets.
release_before=$(sha256sum "$FAKE_GH_STATE/v0.1.0/"*)
before=$(index_now)
mv "$component_dir/fixture.json" "$T/descriptor" || exit 1
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q 'component_release_incomplete' <<<"$out" \
  && [ "$(index_now)" = "$before" ] && [ "$(sha256sum "$FAKE_GH_STATE/v0.1.0/"*)" = "$release_before" ] \
  && ok 'resume: incomplete components leave the existing release and index untouched' || bad 'resume component gate' "$out"
mv "$T/descriptor" "$component_dir/fixture.json" || exit 1
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --verify-components-only 2>&1); rc=$?
[ "$rc" = 0 ] && grep -q '^verified components-' <<<"$out" && [ "$(index_now)" = "$before" ] \
  && ok 'reuse: complete components verify without rewriting the index' || bad 'reuse success' "$out"

# The real Windows stager and actual publication order, with no network or cross-build.
cut="$T/signed cut"; mutations="$FAKE_GH_STATE/mutations"
export EXPECTED_TAG=v0.2.0
latest() { bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --tag "$EXPECTED_TAG" --latest-client --out "$cut" "$@"; }
client_files=(install-windows.ps1 wa-windows-x64.zip wa-windows-x64.zip.sha256)
archives=("wa-linux-arm64-musl-$short.tar.gz" "wa-linux-x64-musl-$short.tar.gz")
check_cut() (
  cd "$1" || exit 1
  . "$repo/scripts/lib/release-signing.sh"
  wa_release_verify_sums "$PWD" && cmp install-windows.ps1 "$repo/scripts/install-windows.ps1" \
    && sha256sum "${client_files[@]}" "${archives[@]}" | LC_ALL=C sort -k2 | cmp - SHA256SUMS \
    && sha256sum -c wa-windows-x64.zip.sha256 >/dev/null
)
for fault in candidate wrong_target missing_terminal_face bad_member duplicate_record duplicate_member receipt_swap duplicate_receipt \
             tag orphan_tag unknown_release missing_client corrupt_client partial_api duplicate_api moved_tag ok; do
  release="$FAKE_GH_STATE/$EXPECTED_TAG"
  rm -rf "$release" "$release.commit" "$FAKE_GH_STATE/latest" "$mutations"
  before=$(index_now); expected=windows_client_stage_failed; changes=0
  case "$fault" in
    candidate) export WINDOWS_COMMIT_OVERRIDE=$OLD ;;
    tag|orphan_tag)
      [ "$fault" != tag ] || mkdir "$release"
      echo "$OLD" > "$release.commit"; expected=release_commit_mismatch ;;
    unknown_release) expected=release_unknown ;;
    moved_tag) changes=1; expected=release_commit_mismatch ;;
    missing_client|corrupt_client|partial_api|duplicate_api) changes=1; expected=publish_not_readback ;;
  esac
  out=$(FAKE_GH_FAIL=$fault latest 2>&1); rc=$?
  unset WINDOWS_COMMIT_OVERRIDE
  if [ "$fault" = ok ]; then
    [ "$rc" = 0 ] && [ "$(cat "$FAKE_GH_STATE/latest")" = "$EXPECTED_TAG" ] \
      && [ "$(cat "$release.commit")" = "$NEW" ] && check_cut "$release" \
      && ok 'same-commit Windows and Linux assets signed together, verified before promotion' || bad 'combined publication' "$out"
  else
    [ "$rc" = 1 ] && grep -q "$expected" <<<"$out" && [ ! -e "$FAKE_GH_STATE/latest" ] \
      && [ "$(index_now)" = "$before" ] && { [ "$changes" = 1 ] || [ ! -e "$mutations" ]; } \
      && ok "combined publication refuses $fault before promotion" || bad "combined refusal: $fault" "$out"
  fi
done

# Optional offline cross-platform check. Supply the pinned local .nupkg; no
# package download or installed Windows programs are needed by the fixture.
if [ -n "${WA_TEST_WINDOWS_VERIFIER:-}" ]; then
  if "${PWSH:-pwsh}" -NoProfile -NonInteractive -File "$ROOT/scripts/test-first-run.ps1" -ClientOnly \
    -VerifierPackage "$WA_TEST_WINDOWS_VERIFIER" -SignedCut "$release" -CutTag "$EXPECTED_TAG" -CutCommit "$NEW"; then
    ok 'Windows installer verifies signed assets read back from the fake release'
  else
    bad 'Windows installer and publisher disagree'
  fi
fi

rm -f "$mutations"
before=$(index_now)
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --tag "$EXPECTED_TAG" --out "$cut" --upload-only 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q client_mode_required <<<"$out" && [ ! -e "$mutations" ] && [ "$(index_now)" = "$before" ] \
  && ok 'omitting --latest-client cannot bypass a combined upload gate' || bad 'combined mode omission' "$out"
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --tag "$EXPECTED_TAG" 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q client_mode_required <<<"$out" && [ ! -e "$mutations" ] && [ "$(index_now)" = "$before" ] \
  && ok 'Linux-only retry cannot inherit unmeasured Windows rows' || bad 'combined carry-over' "$out"
out=$(latest --no-publish 2>&1); rc=$?
[ "$rc" = 0 ] && check_cut "$cut" && [ ! -e "$mutations" ] && [ "$(index_now)" = "$before" ] \
  && ok 'offline Latest signs the exact complete set without publishing' || bad 'offline combined cut' "$out"
out=$(bash "$repo/scripts/publish-linux-channel.sh" --tree "$repo" --targets x86_64-unknown-linux-musl 2>&1); rc=$?
[ "$rc" = 0 ] && (cd "$FAKE_GH_STATE/v0.1.0" && sha256sum "${archives[@]}" wa-linux-{arm64,x64}-musl-"${MID:0:12}".tar.gz | LC_ALL=C sort -k2 | cmp - SHA256SUMS) \
  && ok 'Linux-only retry still accumulates Linux targets' || bad 'Linux-only carry-over' "$out"

# Only the sums travel to the routed signer. Remove the source archive before
# upload; any cache hit, rebuild or attempt to sign different bytes is a bug.
export EXPECTED_TAG=v0.2.1
release="$FAKE_GH_STATE/$EXPECTED_TAG"
rm -f "$mutations" "$HOME/windows-builds"
before=$(index_now)
out=$(latest --build-only 2>&1); rc=$?
[ "$rc" = 0 ] && [ ! -e "$cut/SHA256SUMS.sig" ] && [ ! -e "$mutations" ] && [ "$(index_now)" = "$before" ] \
  && (cd "$cut" && sha256sum "${client_files[@]}" "${archives[@]}" | LC_ALL=C sort -k2 | cmp - SHA256SUMS) \
  && ok 'routed build writes the complete unsigned set and clears stale signature' || bad 'deferred build' "$out"
rm -f "$HOME"/wasm-agent-*-windows-x64.zip*
sign_cut() { bash "$repo/scripts/sign-release.sh" "$cut/SHA256SUMS"; }
sign_cut && check_cut "$cut" && cp -a "$cut" "$T/saved" || exit 1
for fault in unsigned untrusted duplicate_key missing_row duplicate_row swapped_rows installer zip sidecar missing_file missing_checksum archive \
             wrong_tag target_subset duplicate_target signed_installer wrong_checksum; do
  args=()
  case "$fault" in
    unsigned) rm "$cut/SHA256SUMS.sig" ;;
    untrusted) WA_TEST_SIGN=untrusted sign_cut || exit 1 ;;
    duplicate_key) sed -i '1a key other' "$cut/SHA256SUMS.sig" ;;
    missing_row) sed -i '/  wa-windows-x64.zip$/d' "$cut/SHA256SUMS"; sign_cut || exit 1 ;;
    duplicate_row) head -1 "$T/saved/SHA256SUMS" >> "$cut/SHA256SUMS"; sign_cut || exit 1 ;;
    swapped_rows) sed -i 's/  install-windows.ps1$/  TMP/;s/  wa-windows-x64.zip$/  install-windows.ps1/;s/  TMP$/  wa-windows-x64.zip/' "$cut/SHA256SUMS"; sign_cut || exit 1 ;;
    installer) echo tamper >> "$cut/install-windows.ps1" ;;
    zip) (cd "$cut" && echo tamper >> wa-windows-x64.zip && sha256sum wa-windows-x64.zip > wa-windows-x64.zip.sha256) ;;
    sidecar) echo tamper >> "$cut/wa-windows-x64.zip.sha256" ;;
    missing_file) rm "$cut/wa-windows-x64.zip" ;;
    missing_checksum) rm "$cut/wa-windows-x64.zip.sha256" ;;
    archive) cp "$cut/${archives[0]}" "$cut/${archives[1]}" ;;
    wrong_tag) args=(--tag v0.3.0) ;;
    target_subset) args=(--targets x86_64-unknown-linux-musl) ;;
    duplicate_target) args=(--targets 'x86_64-unknown-linux-musl x86_64-unknown-linux-musl') ;;
    signed_installer|wrong_checksum)
      if [ "$fault" = signed_installer ]; then echo wrong >> "$cut/install-windows.ps1"; else echo wrong > "$cut/wa-windows-x64.zip.sha256"; fi
      (cd "$cut" && sha256sum "${client_files[@]}" "${archives[@]}" | LC_ALL=C sort -k2 > SHA256SUMS) || exit 1
      sign_cut || exit 1 ;;
  esac
  out=$(latest --upload-only "${args[@]}" 2>&1); rc=$?
  [ "$rc" = 1 ] && [ ! -e "$mutations" ] && [ "$(index_now)" = "$before" ] \
    && ok "routed $fault rejected before any mutation" || bad "routed refusal: $fault" "$out"
  rm -rf "$cut" && cp -a "$T/saved" "$cut" || exit 1
done
out=$(latest --upload-only 2>&1); rc=$?
[ "$rc" = 0 ] && check_cut "$release" && cmp "$T/saved/SHA256SUMS" "$release/SHA256SUMS" \
  && cmp "$T/saved/SHA256SUMS.sig" "$release/SHA256SUMS.sig" && [ "$(cat "$HOME/windows-builds")" = build ] \
  && [ "$(cat "$FAKE_GH_STATE/latest")" = "$EXPECTED_TAG" ] \
  && ok 'routed upload reuses exact verified bytes without a second build' || bad 'routed publication' "$out"
rm -f "$mutations"
out=$(latest --upload-only 2>&1); rc=$?
[ "$rc" = 0 ] && [ ! -e "$mutations" ] && ok 'Latest retry verifies without clobber' || bad 'Latest retry' "$out"
printf X | dd of="$release/SHA256SUMS.sig" conv=notrunc status=none
out=$(latest --upload-only 2>&1); rc=$?
[ "$rc" = 1 ] && grep -q publish_not_readback <<<"$out" && [ ! -e "$mutations" ] \
  && ok 'Latest retry rejects corrupt signature readback without repair' || bad 'Latest corrupt retry' "$out"

[ "${failed:-0}" = 0 ] && printf '\nlinux-channel: %d checks passed\n' "$pass" && exit 0
printf '\nlinux-channel: %d passed, %d FAILED\n' "$pass" "$failed" >&2
exit 1

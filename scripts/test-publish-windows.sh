#!/usr/bin/env bash
# Run the actual publisher and remote script against a filesystem-only release channel.
set -euo pipefail
source_tree=$(cd "$(dirname "$0")/.." && pwd)
fixture=$(mktemp -d)
export fixture HOME="$fixture/home"
mkdir -p "$HOME" "$fixture"/{bin,tree/scripts,remote}
export PATH="$fixture/bin:$PATH"
cp "$source_tree/scripts/publish-windows.sh" "$fixture/tree/scripts/"
cd "$fixture/tree"
git init -q
cat > scripts/release-windows.sh <<'SH'
set -eu
printf 'build\n' >> "$fixture/builds"
name=wasm-agent-$1-windows-x64.zip
cd "$3"
printf 'fixture archive bytes\n' > "$name"
sha256sum "$name" > "$name.sha256"
SH
git add scripts
git -c user.name=fixture -c user.email=fixture@invalid commit -qm fixture
commit=$(git rev-parse HEAD)
cat > "$fixture/bin/docker" <<'SH'
#!/usr/bin/env bash
exit 99
SH
cat > "$fixture/bin/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$1 $2 $3" == '-o BatchMode=yes fixture' ]]
shift 3
case "$1" in
  true) exit 0 ;;
  mktemp) printf '/tmp/wa-windows.FIXTURE0\n' ;;
  bash) [[ "$#" == 9 && "${!#}" == /tmp/wa-windows.FIXTURE0 ]]; exec bash "${@:2:7}" "$fixture/upload" ;;
  *) exit 99 ;;
esac
SH
cat > "$fixture/bin/scp" <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$1" == -q && "$3" == fixture:/tmp/wa-windows.FIXTURE0 ]]
cp "$2" "$fixture/upload"
if [[ ${mode:-} == upload-corrupt ]]; then echo corrupt >> "$fixture/upload"; fi
SH
cat > "$fixture/bin/sudo" <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$1" == -n ]]
shift
if [[ "$1" == install ]]; then
  [[ "$2 $3 $4 $5 $6 $7" == '-m 644 -o root -g root' ]]
  exec install -m 644 "$8" "$9"
fi
if [[ ${mode:-} == rollback-failed && "$1" == mv && "$3" == ./windows-service.json.bak.* ]]; then exit 1; fi
exec "$@"
SH
cat > "$fixture/bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu
url=${!#}
[[ "$url" == https://fixture.invalid/* ]]
file=${url##*/}
case "${mode:-}:$file" in
  download-failed:*.zip) exit 22 ;;
  download-corrupt:*.zip) echo wrong; exit 0 ;;
  rollback-conflict:windows-service.json) cp "$fixture/concurrent" "$fixture/remote/$file"; exit 22 ;;
  descriptor-failed:windows-service.json|rollback-failed:windows-service.json) exit 22 ;;
esac
cat "$fixture/remote/$file"
SH
chmod +x "$fixture/bin/"*
version=1.2.3-fixture
name=wasm-agent-$version-windows-x64.zip
cache="$HOME/.wasm-agent/build/windows-publish/$commit/$version/$name"
descriptor="$fixture/remote/windows-service.json"
printf '{"available":true,"version":"old","keep":"preserved"}\n' > "$fixture/original"
printf '{"available":true,"version":"concurrent"}\n' > "$fixture/concurrent"
cp "$fixture/original" "$descriptor"
publish() { bash scripts/publish-windows.sh --tree "$PWD" --commit "$commit" --version "$version" --host fixture --dir "$fixture/remote" --url https://fixture.invalid "$@" > "$fixture/out" 2> "$fixture/err"; }
refuses() {
  if publish; then echo "unexpected publication: $1" >&2; exit 1; fi
  grep -Fq "windows-channel: $1:" "$fixture/err" || { cat "$fixture/err" >&2; exit 1; }
  test ! -s "$fixture/out"
  echo "PASS $1"
}
mode=upload-corrupt refuses upload_corrupt
cmp "$descriptor" "$fixture/original"
test ! -e "$fixture/remote/$name"
mode=download-failed refuses download_failed
cmp "$descriptor" "$fixture/original"
mode=download-corrupt refuses download_mismatch
cmp "$descriptor" "$fixture/original"
cmp "$cache" "$fixture/remote/$name"
mode=descriptor-failed refuses descriptor_not_updated
cmp "$descriptor" "$fixture/original"
mode=rollback-conflict refuses rollback_conflict
cmp "$descriptor" "$fixture/concurrent"
cp "$fixture/original" "$descriptor"
mode=rollback-failed refuses rollback_failed
! cmp -s "$descriptor" "$fixture/original"
cp "$fixture/original" "$descriptor"
publish
sha=$(sha256sum "$cache" | cut -d' ' -f1)
printf 'windows-channel\tpublished\t%s\t%s\thttps://fixture.invalid/%s\n' "$version" "$sha" "$name" | cmp - "$fixture/out"
python3 - "$descriptor" "$version" "$sha" "$name" <<'PY'
import json, sys
p, version, sha, name = sys.argv[1:]
assert json.load(open(p)) == dict(available=True, version=version, sha256=sha,
    package_url='https://fixture.invalid/' + name, keep='preserved')
PY
cp "$descriptor" "$fixture/published"
publish
cmp "$fixture/published" "$descriptor"
[[ $(wc -l < "$fixture/builds") == 1 ]]
publish --build-only
printf 'windows-channel\tbuilt\t%s\t%s\t%s\n' "$version" "$sha" "$cache" | cmp - "$fixture/out"
cmp "$fixture/published" "$descriptor"
echo 'PASS publication, build-only receipt and retry reuse one build'
printf other > "$fixture/remote/$name"
refuses version_already_published
[[ $(cat "$fixture/remote/$name") == other ]]
cmp "$fixture/published" "$descriptor"
printf damaged >> "$cache"
refuses archive_corrupt
cmp "$fixture/published" "$descriptor"
# Exercise the real packager too: fake only the compiler/container and the asset verifier.
cp "$source_tree/scripts/release-windows.sh" scripts/
mkdir -p scripts/lib target/windows-x64-release "$fixture/assets"
touch target/windows-x64-release/neighbor
printf 'target/\n' > .gitignore
printf 'export function verifyAssets() {}\n' > scripts/codemode-build.mjs
printf "function Get-WaReleaseFiles {\n  'wa.exe','wa-term.exe','wa-operations-supervisor.exe','wa-sentinel.exe','wa-window.exe','one','two','three','four','five','six'\n}\n" > scripts/lib/release-package.ps1
touch one two three four five six
git add . && git -c user.name=fixture -c user.email=fixture@invalid commit -qm packaging
cat > "$fixture/bin/docker" <<'SH'
#!/usr/bin/env bash
set -eu
for arg; do
  case $arg in CARGO_TARGET_DIR=/source/target/*)
    dir=${arg#CARGO_TARGET_DIR=/source/}
    echo "$dir" >> "$fixture/targets"
    out=$dir/x86_64-pc-windows-gnu/release
    mkdir -p "$out"
    [ "${FAIL_BUILD:-0}" = 0 ] || exit 1
    for exe in wa wa-term wa-operations-supervisor wa-sentinel wa-window; do echo 'v2|' > "$out/$exe.exe"; done
    if [[ ${NO_VAULT:-0} == 0 ]]; then echo 'usage: wa vault <command>' >> "$out/wa.exe"; fi
    exit 0 ;;
  esac
done
SH
package() { bash scripts/release-windows.sh "$version" --assets "$fixture/assets" --out "$fixture/package"; }
if FAIL_BUILD=1 package; then echo 'failed build returned success'; exit 1; fi
failed=$(head -1 "$fixture/targets")
if NO_VAULT=1 package 2>"$fixture/no-vault"; then echo 'missing vault CLI accepted'; exit 1; fi
grep -Fq 'candidate_vault_missing:' "$fixture/no-vault"
[[ ! -e $fixture/package/$name ]]
: > "$fixture/targets"
package
(cd "$fixture/package" && sha256sum -c "$name.sha256")
[[ -d $failed && -f target/windows-x64-release/neighbor ]]
[[ $(wc -l < "$fixture/targets") == 3 ]]
while read -r target; do [[ ! -e ${target%/*} ]]; done < <(tail -3 "$fixture/targets")
cd "$source_tree"
rm -rf -- "$fixture"
echo 'test-publish-windows: passed (archive retained, only successful build scratch retired)'

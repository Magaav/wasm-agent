#!/usr/bin/env bash
# Build this commit's Windows package and publish it where the paste-once installer reads it.
#
#   bash scripts/publish-windows.sh --tree <checkout> --commit <sha> --version <x.y.z-suffix>
#        [--host openclaw] [--dir /srv/wasm-agent-releases] [--url https://rendezvous.colmeio.com/releases]
#        [--build-only]
#
# The Windows guest installer (scripts/bootstrap-windows.ps1, served as <url>/install.ps1) installs the package
# <url>/windows-service.json names. This builds it (scripts/release-windows.sh, cross-built on Linux), uploads it
# beside the descriptor, rewrites the descriptor's version/package_url/sha256 after a dated backup, and then READS
# BOTH BACK over HTTPS - the bytes a Windows machine would get - before it answers. `wa factory release`'s
# `windows` step runs it; by hand it is the same command.
#
# Answer: one line on stdout, tab separated:
#   windows-channel  published  <version>  <sha256>  <package url>      (built, with --build-only)
# A refusal is `windows-channel: <name>: <detail>` on stderr and exit 1.
set -euo pipefail

refuse() { echo "windows-channel: $1: $2" >&2; exit 1; }
TREE=""; COMMIT=""; VERSION=""; BUILD_ONLY=0
HOST=openclaw; DIR=/srv/wasm-agent-releases; URL=https://rendezvous.colmeio.com/releases
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) TREE=$2; shift 2 ;;
    --commit) COMMIT=$2; shift 2 ;;
    --version) VERSION=$2; shift 2 ;;
    --host) HOST=$2; shift 2 ;;
    --dir) DIR=$2; shift 2 ;;
    --url) URL=${2%/}; shift 2 ;;
    --build-only) BUILD_ONLY=1; shift ;;
    *) refuse usage "unknown argument $1" ;;
  esac
done
[ -n "$TREE" ] && [ -n "$COMMIT" ] && [ -n "$VERSION" ] || refuse usage "--tree, --commit and --version are required"
[ -d "$TREE" ] || refuse no_tree "$TREE is not a directory"
cd "$TREE"
head=$(git rev-parse HEAD 2>/dev/null) || refuse no_tree "$TREE is not a git checkout"
case "$head" in "$COMMIT"*) ;; *) refuse tree_not_at_commit "$TREE is at ${head:0:12}, the release is ${COMMIT:0:12}" ;; esac

[[ "$VERSION" =~ ^[0-9]+[.][0-9]+[.][0-9]+-[a-z0-9][a-z0-9.-]*$ ]] || refuse invalid_version "$VERSION"
NAME="wasm-agent-$VERSION-windows-x64.zip"
# Retain the original bytes across retries, including a failure after remote installation.
CACHE="$HOME/.wasm-agent/build/windows-publish/$head"
mkdir -p "$CACHE"
exec 9>"$CACHE/$VERSION.lock"
flock -x 9
OUT="$CACHE/$VERSION"
if [ ! -d "$OUT" ]; then
  command -v docker >/dev/null 2>&1 || refuse docker_missing "the package is cross-built in Docker (rust/wa-window/Dockerfile.windows)"
  stage=$(mktemp -d "$CACHE/.build.XXXXXXXX")
  bash scripts/release-windows.sh "$VERSION" --out "$stage" >&2 || refuse build_failed "builder failed in $stage"
  (cd "$stage" && sha256sum -c "$NAME.sha256" >&2) || refuse build_invalid "$NAME"
  mv -T "$stage" "$OUT"
fi
ZIP="$OUT/$NAME"
[ -f "$ZIP" ] && [ -f "$ZIP.sha256" ] || refuse archive_missing "$ZIP"
SHA=$(sha256sum "$ZIP" | cut -d' ' -f1)
[ "$(cat "$ZIP.sha256")" = "$SHA  $NAME" ] || refuse archive_corrupt "$ZIP"
if [ "$BUILD_ONLY" = 1 ]; then
  printf 'windows-channel\tbuilt\t%s\t%s\t%s\n' "$VERSION" "$SHA" "$ZIP"
  exit 0
fi

ssh -o BatchMode=yes "$HOST" true 2>/dev/null || refuse host_unreachable "ssh $HOST does not answer"
upload=$(ssh -o BatchMode=yes "$HOST" mktemp /tmp/wa-windows.XXXXXXXX) || refuse upload_failed "could not reserve upload on $HOST"
[[ "$upload" =~ ^/tmp/wa-windows[.][a-zA-Z0-9]{8}$ ]] || refuse upload_failed "unexpected upload path"
scp -q "$ZIP" "$HOST:$upload" || refuse upload_failed "scp to $HOST:$upload"
ssh -o BatchMode=yes "$HOST" bash -s -- "$DIR" "$NAME" "$SHA" "$VERSION" "$URL" "$upload" <<'REMOTE' || refuse publish_failed "the publish on $HOST refused; its words are above"
set -euo pipefail
dir=$1 name=$2 sha=$3 version=$4 url=$5 upload=$6
trap 'rm -f "$upload"' EXIT
cd "$dir"
exec 8< .
flock -x 8
echo "$sha  $upload" | sha256sum -c - >/dev/null 2>&1 || { echo "windows-channel: upload_corrupt: $upload on this host is not $sha" >&2; exit 1; }
if [ -e "$name" ]; then
  # A resume re-publishes the same bytes; other bytes under a published name are never replaced.
  [ "$(sha256sum "$name" | cut -d' ' -f1)" = "$sha" ] || { echo "windows-channel: version_already_published: $dir/$name holds other bytes" >&2; exit 1; }
else
  archive_stage=$(sudo -n mktemp "./$name.new.XXXXXXXX")
  sudo -n install -m 644 -o root -g root "$upload" "$archive_stage"
  sudo -n mv -T "$archive_stage" "$name"
fi
rm -f "$upload"
# Verify the public package before changing the descriptor clients consume.
got=$(curl -fsS --max-time 600 "$url/$name" | sha256sum | cut -d' ' -f1) \
  || { echo 'windows-channel: download_failed: descriptor unchanged' >&2; exit 1; }
[ "$got" = "$sha" ] || { echo 'windows-channel: download_mismatch: descriptor unchanged' >&2; exit 1; }
backup=$(sudo -n mktemp ./windows-service.json.bak.XXXXXXXX)
sudo -n cp -p windows-service.json "$backup"
staged=$(mktemp)
trap 'rm -f "$upload" "$staged"' EXIT
python3 - "$version" "$url/$name" "$sha" > "$staged" <<'PY'
import json, sys
d = json.load(open('windows-service.json'))
d['version'], d['package_url'], d['sha256'] = sys.argv[1:4]
print(json.dumps(d, indent=2))
PY
candidate=$(sudo -n mktemp ./windows-service.json.new.XXXXXXXX)
sudo -n install -m 644 -o root -g root "$staged" "$candidate"
sudo -n mv -T "$candidate" windows-service.json
if ! curl -fsS --max-time 60 "$url/windows-service.json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
ok = d.get("available") is True and d.get("version") == sys.argv[1] and d.get("sha256") == sys.argv[2] and d.get("package_url") == sys.argv[3]
sys.exit(0 if ok else 1)' "$version" "$sha" "$url/$name"; then
  cmp -s "$staged" windows-service.json || { echo 'windows-channel: rollback_conflict: descriptor changed concurrently' >&2; exit 1; }
  sudo -n mv -T "$backup" windows-service.json || { echo 'windows-channel: rollback_failed: inspect live descriptor' >&2; exit 1; }
  echo 'windows-channel: descriptor_not_updated: restored previous descriptor on disk' >&2
  exit 1
fi
REMOTE
printf 'windows-channel\tpublished\t%s\t%s\t%s\n' "$VERSION" "$SHA" "$URL/$NAME"

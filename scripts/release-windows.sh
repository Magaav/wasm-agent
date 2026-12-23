#!/usr/bin/env bash
# Cross-build the Windows x64 candidate archive from Linux: x86_64-pc-windows-gnu with a static C
# runtime, the same inventory scripts/lib/release-package.ps1 checks and scripts/package-windows.ps1
# builds on Windows. Builds and packages only: it never installs, enrolls or publishes anything.
#
#   scripts/release-windows.sh <version> [--assets <codemode-assets-dir>] [--out <dir>]
#
# Needs Docker (rust/wa-window/Dockerfile.windows: rust + mingw-w64) and node (code-mode asset check).
# The packaged host is NOT executed here (no Windows); the first Windows install is its first run.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "release-windows: $*" >&2; exit 1; }

VERSION="${1:-}"; [ $# -gt 0 ] && shift
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[a-z0-9][a-z0-9.-]*$ ]] || die "usage: $0 <version like 0.1.0-alpha.11> [--assets DIR] [--out DIR]"
ASSETS=""; OUT="$ROOT/dist"
while [ $# -gt 0 ]; do
  case "$1" in
    --assets) ASSETS="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

cd "$ROOT"
[ -z "$(git status --porcelain --untracked-files=normal)" ] || die "dirty_source: commit the candidate source before packaging"
COMMIT="$(git rev-parse HEAD)"
TARGET=x86_64-pc-windows-gnu
NAME="wasm-agent-$VERSION-windows-x64"
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
for p in "$OUT/$NAME" "$OUT/$NAME.zip" "$OUT/$NAME.zip.sha256"; do [ ! -e "$p" ] || die "output_exists: $p"; done

# The host embeds the verified code-mode assets; a host without them fails every run (codemode_not_ready).
[ -n "$ASSETS" ] || ASSETS="$(node scripts/codemode-build.mjs assets-path "$ROOT" | tail -1)"
[ -d "$ASSETS" ] || die "codemode_assets_unavailable: $ASSETS (pass --assets <prepared dir>)"
ASSETS="$(cd "$ASSETS" && pwd)"
node --input-type=module -e "import {verifyAssets} from '$ROOT/scripts/codemode-build.mjs'; verifyAssets('$ROOT', '$ASSETS')" \
  || die "codemode_assets_unverified: $ASSETS"

IMAGE=wa-window-build
docker build -q -t "$IMAGE" -f rust/wa-window/Dockerfile.windows rust/wa-window >/dev/null
# Private to this packaging attempt. The release checkout (and its evidence)
# can live indefinitely; the cross-compiler intermediates should not.
[ ! -L target ] || die 'symlinked target directory'
mkdir -p target
BUILD=$(mktemp -d target/windows-x64-release.XXXXXXXX)
echo "release-windows: build scratch $ROOT/$BUILD" >&2
build() { # <name> <manifest>
  docker run --rm -v "$ROOT:/source" -v "$ASSETS:/assets:ro" -w /source \
    -v wa-cargo-registry:/usr/local/cargo/registry \
    -e WA_CODEMODE_BUILD_ASSETS=/assets -e RUSTFLAGS='-C target-feature=+crt-static' \
    -e CARGO_TARGET_DIR="/source/$BUILD/$1" -e HOSTUID="$(id -u):$(id -g)" \
    "$IMAGE" bash -c 'cargo build --release --locked --target '"$TARGET"' --manifest-path '"$2"'; rc=$?; chown -R $HOSTUID "$CARGO_TARGET_DIR"; exit $rc' \
    || die "build_failed: $1"
}
build host rust/Cargo.toml
build sentinel rust/wa-sentinel/Cargo.toml
build window rust/wa-window/Cargo.toml
CARGO_VERSION="$(docker run --rm "$IMAGE" cargo --version)"

STAGE="$OUT/.stage-$$"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE"
REL="$TARGET/release"
source_of() { # package path -> source file
  case "$1" in
    wa.exe|wa-operations-supervisor.exe|wa-term.exe) echo "$BUILD/host/$REL/$1" ;;
    wa-sentinel.exe) echo "$BUILD/sentinel/$REL/$1" ;;
    wa-window.exe) echo "$BUILD/window/$REL/$1" ;;
    WebView2Loader.dll) ls "$BUILD"/window/$REL/build/webview2-com-sys-*/out/x64/WebView2Loader.dll | head -1 ;;
    README.md) echo docs/release/RUNTIME.md ;;
    bin/wa.cmd) echo scripts/release/wa.cmd ;;
    scripts/first-run.ps1) echo scripts/release/first-run.ps1 ;;
    install.ps1|AGENTS.runtime.md) echo "scripts/release/$1" ;;
    *) echo "$1" ;;
  esac
}
# ONE inventory: the list the Windows integrity check enforces (Get-WaReleaseFiles).
mapfile -t FILES < <(sed -n '/^function Get-WaReleaseFiles/,/^}/p' scripts/lib/release-package.ps1 | tr -d '\r' | grep -o "'[^']*'" | tr -d "'")
[ "${#FILES[@]}" -gt 10 ] || die "inventory_unreadable"
for f in "${FILES[@]}"; do
  src="$(source_of "$f")"
  [ -f "$src" ] || die "missing_build_asset: $f ($src)"
  mkdir -p "$STAGE/$(dirname "$f")"
  cp "$src" "$STAGE/$f"
done
# Debug symbols only; the embedded assets live in data sections and are kept.
for exe in wa.exe wa-operations-supervisor.exe wa-term.exe wa-sentinel.exe wa-window.exe; do
  docker run --rm -v "$STAGE:/stage" -e HOSTUID="$(id -u):$(id -g)" "$IMAGE" \
    bash -c "x86_64-w64-mingw32-strip --strip-debug /stage/$exe && chown \$HOSTUID /stage/$exe"
done
# The Linux packager cannot run a PE file. Check the native vault CLI marker in
# the host being shipped, without changing the pinned Windows bootstrap.
grep -aFq 'usage: wa vault <command>' "$STAGE/wa.exe" || die 'candidate_vault_missing: Windows host has no vault CLI'
grep -a -q 'v2|' "$STAGE/wa.exe" || die "host_lacks_v2_announcement: this wa.exe cannot register with the current rendezvous"
[ "$(git rev-parse HEAD)" = "$COMMIT" ] && [ -z "$(git status --porcelain --untracked-files=normal)" ] || die "source_changed_during_build"

python3 - "$STAGE" "$VERSION" "$COMMIT" "$TARGET" "$CARGO_VERSION" "$OUT/$NAME.zip" "${FILES[@]}" <<'PY'
import datetime, hashlib, json, os, sys, zipfile
stage, version, commit, target, cargo, archive, *files = sys.argv[1:]
def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for b in iter(lambda: f.read(1 << 20), b''): h.update(b)
    return h.hexdigest()
records = [{"path": f, "bytes": os.path.getsize(os.path.join(stage, f)), "sha256": sha(os.path.join(stage, f))} for f in files]
manifest = {"schema": 1, "version": version, "status": "candidate-unverified", "source_commit": commit,
            "target": target, "cargo": cargo,
            "created_utc": datetime.datetime.now(datetime.timezone.utc).isoformat().replace('+00:00', 'Z'),
            "files": records}
with open(os.path.join(stage, 'manifest.json'), 'w', encoding='utf-8') as f:
    f.write(json.dumps(manifest, indent=4) + "\n")
part = archive + '.partial'
with zipfile.ZipFile(part, 'w', zipfile.ZIP_DEFLATED) as z:
    for f in files + ['manifest.json']:
        z.write(os.path.join(stage, f), f)
os.replace(part, archive)
PY
(cd "$OUT" && sha256sum "$NAME.zip" > "$NAME.zip.sha256")
# Only after packaging and the checksum succeeded, never a sibling or a failed run.
rm -rf -- "$BUILD"
echo "built: $OUT/$NAME.zip"
cat "$OUT/$NAME.zip.sha256"

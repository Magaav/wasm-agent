#!/usr/bin/env bash
# A fake GitHub CLI, for the rows that publish into a release: one directory per tag, and every verb answers
# from the files there. It is what lets a row hold a publisher to the EFFECT (the archive is ON the release,
# with the size it measured) instead of to the command it typed, with no token and no network on the machine
# that runs it.
#
# WHY A SHARED FILE (Fable, 23/11). Two rows now drive the release upload - the channel publisher's own row
# (scripts/test-linux-channel.sh) and the channel STEP's end-to-end row (scripts/test-release-channel-e2e.sh) -
# and a fake copied into each of them drifts: the second copy would answer a verb the first one refuses, and a
# row would then be green against a GitHub that does not exist. One implementation, judged by both.
#
#   . scripts/lib/fake-gh.sh
#   wa_fake_gh_install "$T/bin"          # writes $T/bin/gh
#   export FAKE_GH_STATE="$T/gh"        # one directory per tag, holding the uploaded assets
#
# FAKE_GH_FAIL picks the way it misbehaves: `auth` (signed out), `publish`/`create`/`upload` (the upload is
# refused), `readback` (archive dropped), or a listing fault (`wrong_size`, `prefix_size`, `swapped_sizes`).
wa_fake_gh_install() { # <bin-dir>
  local bin=${1:?wa_fake_gh_install needs the directory to write the fake into}
  mkdir -p "$bin" || return 1
  cat > "$bin/gh" <<'GH'
#!/usr/bin/env bash
set -uo pipefail
STATE="${FAKE_GH_STATE:?}"
FAIL="${FAKE_GH_FAIL:-}"
verb=$1; shift || exit 1
if [ "$verb" = auth ]; then [ "$FAIL" = auth ] && exit 1; exit 0; fi
if [ "$verb" = api ]; then
  case "$1" in
    */releases/latest)
      [ -f "$STATE/latest" ] && cat "$STATE/latest" && exit 0
      echo 'HTTP 404' >&2; exit 1 ;;
    */git/ref/tags/*)
      [ -f "$STATE/${1##*/}.commit" ] && exit 0
      echo 'HTTP 404' >&2; exit 1 ;;
    */commits/*) cat "$STATE/${1##*/}.commit"; exit $? ;;
    */releases/tags/*)
      [ "$FAIL" != unknown_release ] || { echo 'HTTP 503' >&2; exit 1; }
      [ -d "$STATE/${1##*/}" ] || { echo 'HTTP 404' >&2; exit 1; }
      python3 - "$STATE/${1##*/}" "$FAIL" <<'PYAPI'
import hashlib, json, pathlib, sys
release, fault = pathlib.Path(sys.argv[1]), sys.argv[2]
assets = [{'name': p.name, 'size': p.stat().st_size, 'state': 'uploaded',
           'digest': 'sha256:' + hashlib.sha256(p.read_bytes()).hexdigest()}
          for p in release.iterdir() if p.is_file()]
if fault == 'partial_api':
    assets = [a for a in assets if a['name'] != 'SHA256SUMS.sig']
if fault == 'duplicate_api':
    assets.append(assets[0])
print(json.dumps({'tag_name': release.name, 'assets': assets}))
PYAPI
      exit $? ;;
  esac
fi
[ "$verb" = release ] || exit 1
sub=$1; shift || exit 1
tag=$1; shift || exit 1
case "$sub" in create|upload|edit) printf '%s %s\n' "$sub" "$tag" >> "$STATE/mutations" ;; esac
case "$sub" in
  view)
    [ -d "$STATE/$tag" ] || exit 1
    case " $* " in
      *" --json "*)
        printf '{"assets":['
        first=1
        archives=("$STATE/$tag"/*.tar.gz)
        for f in "$STATE/$tag"/*; do
          [ -f "$f" ] || continue
          [ "$first" = 1 ] || printf ','
          first=0
          size=$(wc -c < "$f" | tr -d ' ')
          if [[ "$f" = *.tar.gz ]]; then
            case "$FAIL" in
              wrong_size) size=$((size + 1)) ;;
              prefix_size) size="${size}0" ;;
              swapped_sizes)
                if [ "${#archives[@]}" = 2 ]; then
                  other=${archives[0]}
                  [ "$f" != "$other" ] || other=${archives[1]}
                  size=$(wc -c < "$other" | tr -d ' ')
                fi ;;
            esac
          fi
          printf '{"name":"%s","size":%s}' "$(basename "$f")" "$size"
        done
        printf ']}\n' ;;
      *) printf 'title:\t%s\ntag:\t%s\n' "$tag" "$tag" ;;
    esac
    exit 0 ;;
  create|upload)
    if [ "$FAIL" = publish ] || [ "$FAIL" = "$sub" ]; then printf 'gh: %s refused\n' "$sub" >&2; exit 1; fi
    mkdir -p "$STATE/$tag"
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --target) printf "%s\n" "$2" > "$STATE/$tag.commit"; shift 2 ;;
        --repo|--title|--notes) shift 2 ;;
        --*) shift ;;
        *) if [ -f "$1" ]; then cp -f "$1" "$STATE/$tag/$(basename "$1")"; fi; shift ;;
      esac
    done
    case "$FAIL" in
      missing_client) rm -f "$STATE/$tag/install-windows.ps1" ;;
      moved_tag) echo moved > "$STATE/$tag.commit" ;;
      corrupt_client) printf X | dd of="$STATE/$tag/wa-windows-x64.zip" conv=notrunc status=none ;;
    esac
    [ "$FAIL" = readback ] && rm -f "$STATE/$tag"/*.tar.gz
    exit 0 ;;
  edit)
    [[ " $* " == *" --latest "* && " $* " == *" --prerelease=false "* ]] || exit 1
    for name in install-windows.ps1 wa-windows-x64.zip wa-windows-x64.zip.sha256 SHA256SUMS SHA256SUMS.sig; do
      [ -f "$STATE/$tag/$name" ] || exit 1
    done
    [ "$(find "$STATE/$tag" -name '*.tar.gz' | wc -l)" = 2 ] || exit 1
    printf '%s\n' "$tag" > "$STATE/latest" ;;
  download)
    [ -d "$STATE/$tag" ] || exit 1
    patterns=(); dir=.
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --pattern) patterns+=("$2"); shift 2 ;;
        --dir) dir=$2; shift 2 ;;
        --repo) shift 2 ;;
        *) shift ;;
      esac
    done
    mkdir -p "$dir"; found=1
    for f in "$STATE/$tag"/*; do
      [ -e "$f" ] || continue
      for pattern in "${patterns[@]}"; do
        case "${f##*/}" in $pattern) cp -f "$f" "$dir/" || exit 1; found=0; break ;; esac
      done
    done
    exit $found ;;
  *) exit 1 ;;
esac
GH
  chmod +x "$bin/gh"
}

# Seed a release and the matching lock in a fixture tree before it commits.
wa_fake_gh_seed_components() {
  local tree=$1 state=$2 scratch sha release
  scratch=$(mktemp -d "$state/components.XXXXXX") || return 1
  printf 'fixture wasm\n' > "$scratch/fixture.wasm" || return 1
  printf '{}\n' > "$scratch/fixture.json" || return 1
  sha=$(sha256sum "$scratch/fixture.wasm") || return 1
  printf 'fixture %s %s\n' "${sha%% *}" "$(wc -c < "$scratch/fixture.wasm")" > "$scratch/components.lock" || return 1
  cp "$scratch/components.lock" "$tree/components.lock" || return 1
  sha=$(sha256sum "$tree/components.lock") || return 1
  release="$state/components-${sha:0:12}"
  mkdir -p "$release" && mv "$scratch"/* "$release/" && rmdir "$scratch"
}

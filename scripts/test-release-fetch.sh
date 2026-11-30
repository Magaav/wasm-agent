#!/usr/bin/env bash
# ONE OWNER FOR "HOW A RELEASE FILE IS FETCHED" (Fable 30/11): a tokenless home goes to the public download URL
# FIRST and never touches the GitHub API; a home with a token uses gh and falls back to the URL. Measured 30/11
# on the release proof: from a tokenless scratch home every one of 22 files was first asked of the API (403, rate
# limit) and only then of the URL. Runs the shipped wa_release_fetch and both deploy fetchers, with a gh stub that
# records calls and a downloader stub that records URLs - no network.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
W="$(mktemp -d "${TMPDIR:-/tmp}/wa-test-release-fetch.XXXXXX")" || exit 2
trap 'rm -rf "$W"' EXIT
n=0; fail() { echo "FAIL test-release-fetch: $*" >&2; exit 1; }; ok() { n=$((n + 1)); }
mkdir -p "$W/bin" "$W/home"
cat > "$W/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$1 $2" in
  "auth token") [ "${STUB_GH_LOGGED_IN:-0}" = 1 ] && { echo tok; exit 0; }; exit 1 ;;
  "release download") [ "${STUB_GH_OK:-0}" = 1 ] || { echo "HTTP 403: API rate limit exceeded" >&2; exit 1; }
    while [ $# -gt 0 ]; do case "$1" in -D) d=$2; shift 2 ;; -p) p=$2; shift 2 ;; *) shift ;; esac; done
    echo from-gh > "$d/$p"; exit 0 ;;
esac
exit 1
GH
chmod +x "$W/bin/gh"
export PATH="$W/bin:$PATH" HOME="$W/home" GH_LOG="$W/gh.log"
unset GH_TOKEN GITHUB_TOKEN
. "$ROOT/scripts/lib/download-asset.sh"
command -v wa_release_fetch >/dev/null || fail "scripts/lib/download-asset.sh has no wa_release_fetch: no one owner"
ok
# The downloader stub: records the URL and writes the file (the real one is proven by scripts/test-node-download.sh).
wa_download_asset() { echo "$1" >> "$W/url.log"; echo from-url > "$2"; }
reset() { : > "$W/gh.log"; : > "$W/url.log"; rm -rf "$W/dest"; }

reset
wa_release_fetch Magaav/wasm-agent node-abc wa-x86 "$W/dest" >/dev/null || fail "a tokenless fetch failed"
grep -q 'release download' "$W/gh.log" && fail "a tokenless home asked the GitHub API: $(cat "$W/gh.log")"
grep -qx 'https://github.com/Magaav/wasm-agent/releases/download/node-abc/wa-x86' "$W/url.log" || fail "the public URL was not used: $(cat "$W/url.log")"
ok
reset
GH_TOKEN=t STUB_GH_OK=1 wa_release_fetch Magaav/wasm-agent node-abc wa-x86 "$W/dest" >/dev/null || fail "a token fetch failed"
grep -q 'release download node-abc' "$W/gh.log" || fail "a home with a token did not use gh"
[ -s "$W/url.log" ] && fail "gh succeeded and the URL was fetched as well"
ok
reset
out="$(STUB_GH_LOGGED_IN=1 wa_release_fetch Magaav/wasm-agent node-abc wa-x86 "$W/dest")" || fail "a gh failure did not fall back"
case "$out" in *release_gh_failed*"API rate limit"*) ;; *) fail "the gh failure is not named with gh's own line: $out" ;; esac
[ -s "$W/url.log" ] || fail "after gh failed, the public URL was not tried"
ok

# Both deploy fetchers go through it (one owner): a tokenless home asks no API for a node binary or a component.
. "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null
wa_download_asset() { echo "$1" >> "$W/url.log"; echo from-url > "$2"; }
reset
wa_node_fetch_asset Magaav/wasm-agent node-abc wa-x86_64-unknown-linux-gnu-abc "$W/dest" >/dev/null 2>&1 || fail "wa_node_fetch_asset failed tokenless"
grep -q 'release download' "$W/gh.log" && fail "wa_node_fetch_asset asked the API from a tokenless home"
grep -q 'releases/download/node-abc/wa-x86_64' "$W/url.log" || fail "wa_node_fetch_asset did not use the public URL"
ok
. "$ROOT/scripts/lib/deploy-components.sh" 2>/dev/null
wa_download_asset() { echo "$1" >> "$W/url.log"; echo from-url > "$2"; }
reset; mkdir -p "$W/dest"
wa_component_fetch_assets Magaav/wasm-agent components-abc graph "$W/dest" >/dev/null 2>&1 || fail "wa_component_fetch_assets failed tokenless"
grep -q 'release download' "$W/gh.log" && fail "wa_component_fetch_assets asked the API from a tokenless home"
[ "$(grep -c 'releases/download/components-abc/' "$W/url.log")" = 3 ] || fail "the component bundle's three files were not fetched by URL: $(cat "$W/url.log")"
ok
echo "release fetch ok ($n checks)"

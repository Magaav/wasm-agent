#!/data/data/com.termux/files/usr/bin/bash
# wa-omni-installer: no checkout or compiler for an install or update.
# The explicit --checkout/--repo/--upstream developer path below is kept for source work.
. "$(cd "$(dirname "$0")/../.." && pwd)/scripts/lib/git-env.sh" && wa_git_isolate  # an inherited GIT_DIR is not this install (installer row, item 7)
set -euo pipefail

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
self_root=$(CDPATH= cd -- "$here/../.." && pwd)
. "$self_root/scripts/termux/release-lib.sh"
rl_paths

fail() { printf 'termux-bootstrap: %s\n' "$*" >&2; exit 1; }
note() { printf 'termux-bootstrap: %s\n' "$*"; }

# Earlier published launchers turn an empty argument list into `help`. Keep
# their verified release trees byte-identical. Only replace our own symlink,
# and return it to the bundle when the new launcher reaches the channel.
install_terminal_entry() {
  local link=$RL_PREFIX/bin/wa bundled=$RL_INSTALL/bin/wa compat=$RL_UPDATE/wa-tui
  local current target=$bundled
  [ -L "$link" ] || return 0
  current=$(readlink "$link")
  case "$current" in "$bundled"|"$compat") ;; *) return 0 ;; esac
  if grep -Fxq 'command=${1:-help}' "$bundled"; then
    target=$compat
    cat > "$work/wa-tui" <<'SH'
#!/data/data/com.termux/files/usr/bin/sh
set -eu
root=${WA_TERMUX_INSTALL:-"$PREFIX/opt/wasm-agent-preview"}
if [ "$#" -eq 0 ]; then exec "$root/wa"; fi
exec "$root/bin/wa" "$@"
SH
    if ! cmp -s "$work/wa-tui" "$compat"; then
      chmod 755 "$work/wa-tui"
      mv -fT "$work/wa-tui" "$compat"
    fi
  fi
  if [ "$current" != "$target" ]; then
    ln -s "$target" "$work/entry"
    mv -fT "$work/entry" "$link"
    note 'wa opens terminal chat; wa ui opens the web interface'
  fi
}

# A published bundle is the ONLY implicit channel, including on pre-updater
# previews. Never execute the installed updater to bootstrap its replacement.
install_published() {
  if [ "${WA_TERMUX_TEST:-0}" != 1 ]; then
    [ "${PREFIX:-}" = /data/data/com.termux/files/usr ] && [ "$(uname -o)" = Android ] || fail termux_required
    case "$(uname -m)" in aarch64|arm64) ;; *) fail android_arm64_required ;; esac
  fi
  work=$(mktemp -d) || fail scratch_unwritable
  trap 'rm -rf -- "$work"' EXIT
  rl_release_index_fetch "$work/index" || fail "index_unreachable: $RL_FETCH_DETAIL"
  rl_release_index_parse "$work/index" "$work/entries" || fail "$RL_INDEX_ERROR: $RL_INDEX_DETAIL"
  commit=$(rl_release_latest_commit "$work/entries") || fail no_published_android_release
  note "Android arm64 release $commit from $(rl_release_index_url)"
  rl_release_fetch "$work/entries" "$commit" "$work"
  if [ "${1:-}" = --check ]; then
    RL_MANIFEST_EXCLUDE=bundle.manifest
    rl_bundle_verify "$RL_RELEASE_BUNDLE" || fail bundle_refused
    note "verified $commit; nothing installed"
    return
  fi
  # Share wa update's lock and switch journal. Never remove another writer's lock.
  mkdir -p -- "$RL_UPDATE"
  mkdir "$RL_UPDATE/lock" 2>/dev/null || fail update_in_progress
  trap 'rmdir "$RL_UPDATE/lock"; rm -rf -- "$work"' EXIT
  rl_recover
  rl_bundle_install "$RL_RELEASE_BUNDLE" "$RL_RELEASE_MANIFEST_SHA" "$work/stage"
  install_terminal_entry
}

if [ "$#" -eq 0 ] || { [ "$#" -eq 1 ] && [ "$1" = --check ]; }; then
  install_published "$@"
  exit 0
fi

checkout_dir=$self_root
repo_url=
upstream_url=
check_only=

while [ "$#" -gt 0 ]; do
  case "$1" in
    --checkout) [ "$#" -ge 2 ] || fail 'checkout_value_required'; checkout_dir=$2; shift 2 ;;
    --repo) [ "$#" -ge 2 ] || fail 'repo_value_required'; repo_url=$2; shift 2 ;;
    --upstream) [ "$#" -ge 2 ] || fail 'upstream_value_required'; upstream_url=$2; shift 2 ;;
    --check) check_only=1; shift ;;
    *)
      fail "unknown_bootstrap_option: $1 (the options are --checkout DIR, --repo URL, --upstream URL and --check)"
      ;;
  esac
done

command -v git >/dev/null 2>&1 || fail 'git_required: install git (pkg install git)'

# ---- the checkout: clone only if it is not there ----------------------------

if [ ! -d "$checkout_dir/.git" ]; then
  if [ -z "$repo_url" ]; then
    repo_url=$(git -C "$self_root" remote get-url origin 2>/dev/null || true)
  fi
  [ -n "$repo_url" ] ||
    fail "repo_url_unknown: '$checkout_dir' is not a checkout and no --repo was given (the options are --checkout DIR, --repo URL, --upstream URL and --check)"
  mkdir -p -- "$(dirname -- "$checkout_dir")" || fail "cannot create $(dirname -- "$checkout_dir")"
  note "cloning $repo_url into $checkout_dir"
  git clone --quiet --depth 1 "$repo_url" "$checkout_dir" ||
    fail "clone_failed: git clone $repo_url $checkout_dir"
else
  note "reusing the checkout at $checkout_dir"
fi
[ -f "$checkout_dir/scripts/termux/release-lib.sh" ] ||
  fail "not_a_wasm_agent_checkout: $checkout_dir/scripts/termux/release-lib.sh is missing"

# ---- the upstream to record, defaulted from the checkout --------------------

# The checkout's own remote, never a hardcoded URL: whatever the operator cloned from is
# what this node updates from. Any remote is tried if `origin` is somehow absent, and an
# explicit --upstream or WA_TERMUX_UPSTREAM_URL still wins.
if [ -z "$upstream_url" ]; then
  upstream_url=${WA_TERMUX_UPSTREAM_URL:-}
fi
if [ -z "$upstream_url" ]; then
  upstream_url=$(git -C "$checkout_dir" remote get-url origin 2>/dev/null || true)
fi
if [ -z "$upstream_url" ]; then
  first_remote=$(git -C "$checkout_dir" remote 2>/dev/null | head -n 1)
  if [ -n "$first_remote" ]; then
    upstream_url=$(git -C "$checkout_dir" remote get-url "$first_remote" 2>/dev/null || true)
  fi
fi

installed_commit=$(rl_get "$RL_INSTALL/installed.txt" source_commit)
recorded_remote=$(rl_get "$RL_INSTALL/installed.txt" source_remote)

path_present() { [ -e "$1" ] || [ -L "$1" ]; }

# ---- 3. already on the update track: hand over to the installed updater -----

# The test is exactly what an update needs (a recorded revision and an updater), not a
# guess about the layout, so a node that can update is updated rather than re-adopted.
if [ -n "$installed_commit" ] && [ -f "$RL_INSTALL/bin/wa-update" ]; then
  wa_bin=
  for candidate in "$RL_PREFIX/bin/wa" "$RL_INSTALL/bin/wa"; do
    if [ -f "$candidate" ]; then wa_bin=$candidate; break; fi
  done
  [ -n "$wa_bin" ] || fail "launcher_missing: $RL_INSTALL/bin/wa"
  note "this node is on the update track ($(printf '%.12s' "$installed_commit")); running 'wa update'"
  if [ -n "$recorded_remote" ]; then
    if [ -n "$check_only" ]; then exec sh "$wa_bin" update --check; fi
    exec sh "$wa_bin" update
  fi
  # No upstream recorded (a preview from before the updater) - pass the checkout's own.
  [ -n "$upstream_url" ] ||
    fail "upstream_url_unknown: $RL_INSTALL/installed.txt records no source_remote and $checkout_dir has no remote; pass --upstream <git-url>"
  if [ -n "$check_only" ]; then exec sh "$wa_bin" update --check --upstream "$upstream_url"; fi
  exec sh "$wa_bin" update --upstream "$upstream_url"
fi

# ---- 2. an older preview: the one-time bootstrap ----------------------------

if path_present "$RL_INSTALL"; then
  note "adopting the existing installation at $RL_INSTALL"
  if [ -n "$upstream_url" ]; then
    exec bash "$checkout_dir/scripts/termux/adopt-existing.sh" --upstream "$upstream_url"
  fi
  exec bash "$checkout_dir/scripts/termux/adopt-existing.sh"
fi

# ---- 1. nothing installed: a fresh install ----------------------------------

note 'no existing installation: installing fresh'
exec bash "$checkout_dir/scripts/install-termux.sh"

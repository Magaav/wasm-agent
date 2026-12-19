#!/usr/bin/env bash
# MAKE A TREE READY TO CUT A RELEASE IN (04/12), dry by default.
#
#   factory/release-tree.sh [--apply] [--repo <tree>] [--from <checkout>]
#
# WHY. `wa factory release` works in `M.repo()` (lua/core/land.lua): WA_LAND_REPO, else the node's runtime tree named by
# <install dir>/runtime-worktree.txt - not the directory it was started from, and not the canonical checkout the
# factory's release lane uses. Measured 04/12: one cut in the runtime tree stopped three times, after paying for the
# steps before each stop, on facts that were true before it began - and each was fixed by hand:
#   collect  `git fetch oc-in`: 'oc-in' does not appear to be a git repository   -> the tree had no incoming remote
#   gate     cargo-codemode: no code-mode assets                                -> none under its common git dir
#   ship     Author identity unknown                                            -> no user.name/user.email there
# The release's own preflight now refuses each by name (release_checks incoming/assets/identity) and names this
# command; this command makes them true, the same way every time, from the canonical checkout:
#   incoming  the remote's URL copied from <checkout> (never typed), its objects seeded from <checkout> (local and
#             fast - a cold fetch of every branch timed out at 60 s on 04/12), then fetched from the remote itself
#   assets    prepared by scripts/provision-codemode-assets.mjs (pinned, checksum-verified) into the tree's
#             <git-common-dir>/codemode-assets, the directory the gate reads (scripts/lib/fast-binary.sh)
#   identity  user.name/user.email copied from <checkout>'s effective git identity into the tree's LOCAL config
#             (never --global: other repositories on this machine are not this command's to change)
#
# EXIT 0 every item is ready (after --apply, every item it fixed); 1 an item is not ready (dry) or could not be
# fixed; 2 a refusal by name (bad argument, no tree, no checkout to copy from).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
apply=0; repo=${WA_LAND_REPO:-}; from=${WA_RELEASE_REPO:-$HOME/wasm-agent/checkout}
incoming=${WA_LAND_INCOMING:-oc-in}
while [ $# -gt 0 ]; do case $1 in
  --apply) apply=1; shift ;;
  --repo) repo=${2:-}; shift 2 ;;
  --from) from=${2:-}; shift 2 ;;
  -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
  *) echo "release-tree: refused(unknown_argument): $1" >&2; exit 2 ;; esac; done
if [ -z "$repo" ]; then
  record="${WA_INSTALL_DIR:-$HOME/.local/bin}/runtime-worktree.txt"
  [ -r "$record" ] && repo=$(head -1 "$record" | tr -d '\r')
fi
[ -n "$repo" ] && git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 \
  || { echo "release-tree: refused(no_tree): '${repo}' is not a git tree (give --repo, or set WA_LAND_REPO)" >&2; exit 2; }
git -C "$from" rev-parse --git-dir >/dev/null 2>&1 \
  || { echo "release-tree: refused(no_checkout): '${from}' is not a git checkout to copy the remote and identity from (--from)" >&2; exit 2; }
. "$TOP/scripts/lib/build-requirements.sh"
mode=$([ $apply = 1 ] && echo apply || echo dry)
echo "release-tree: tree $repo, copied from $from ($mode)"
bad=0
say() { echo "release-tree: $1"; }

# ---- incoming: the remote collect fetches
case "$incoming" in */*) say "incoming: ok ($incoming is a path, not a remote name: nothing to add)"; incoming_named=0 ;; *) incoming_named=1 ;; esac
if [ $incoming_named = 1 ]; then
  have=$(git -C "$repo" remote get-url "$incoming" 2>/dev/null)
  if [ -n "$have" ]; then say "incoming: ok ($incoming = $have)"
  else
    url=$(git -C "$from" remote get-url "$incoming" 2>/dev/null)
    if [ -z "$url" ]; then say "incoming: missing, and $from has no remote $incoming to copy either - refused(no_incoming_url)"; bad=1
    elif [ $apply = 0 ]; then say "incoming: missing (would add $incoming = $url, seed from $from, fetch)"; bad=1
    elif git -C "$repo" remote add "$incoming" "$url" \
      && git -C "$repo" fetch --quiet "$from" "+refs/remotes/$incoming/*:refs/remotes/$incoming/*" 2>/dev/null; [ "$(git -C "$repo" remote get-url "$incoming" 2>/dev/null)" = "$url" ] \
      && timeout 300 git -C "$repo" fetch --quiet --prune "$incoming" "+refs/heads/*:refs/remotes/$incoming/*"; then
      say "incoming: fixed ($incoming = $url, $(git -C "$repo" for-each-ref --format=x "refs/remotes/$incoming/" | wc -l) branches fetched)"
    else say "incoming: failed (added $incoming = $url, but the fetch did not finish: git -C $repo fetch $incoming)"; bad=1; fi
  fi
fi

# ---- assets: what the gate's cargo-codemode builds with
dir=$(wa_codemode_assets_dir "$repo")
if [ -f "$dir/receipt.json" ]; then say "assets: ok ($dir)"
elif [ $apply = 0 ]; then say "assets: missing (would run scripts/provision-codemode-assets.mjs $dir)"; bad=1
elif mkdir -p "$(dirname "$dir")" && node "$TOP/scripts/provision-codemode-assets.mjs" "$dir" >/dev/null && [ -f "$dir/receipt.json" ]; then
  say "assets: fixed ($dir, pinned and checksum-verified)"
else say "assets: failed (scripts/provision-codemode-assets.mjs $dir did not leave a receipt; network to the npm registry?)"; bad=1; fi

# ---- identity: who the ship step's commit is by
if ident=$(git -C "$repo" var GIT_AUTHOR_IDENT 2>/dev/null) && git -C "$repo" var GIT_COMMITTER_IDENT >/dev/null 2>&1; then
  say "identity: ok (${ident%%>*}>)"
else
  name=$(git -C "$from" config user.name 2>/dev/null); email=$(git -C "$from" config user.email 2>/dev/null)
  if [ -z "$name" ] || [ -z "$email" ]; then say "identity: missing, and $from has no user.name/user.email to copy either - refused(no_identity)"; bad=1
  elif [ $apply = 0 ]; then say "identity: missing (would set $name <$email> in $repo's local config)"; bad=1
  elif git -C "$repo" config --local user.name "$name" && git -C "$repo" config --local user.email "$email"; then
    say "identity: fixed ($name <$email>, local to $repo)"
  else say "identity: failed (git config --local in $repo)"; bad=1; fi
fi

[ $bad = 0 ] && say "ready" || say "not ready$([ $apply = 0 ] && echo ': run again with --apply')"
exit $bad

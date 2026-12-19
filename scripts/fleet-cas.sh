#!/usr/bin/env bash
# THE FLEET BUILD STORE: a binary is built once, by one node, for every node.
#
#   bash scripts/fleet-cas.sh key   <repo> <commit>                 -> the compiled-inputs digest (the store key)
#   bash scripts/fleet-cas.sh get   <store> <key> <dest dir>        -> 0 unpacked, 1 not in the store
#   bash scripts/fleet-cas.sh put   <store> <key> <dir with binaries>
#   bash scripts/fleet-cas.sh claim <store> <key> <node>            -> 0 this node builds it, 1 another node is building it
#   bash scripts/fleet-cas.sh refresh <store> <key>                 -> the builder says it is still building (every minute)
#   bash scripts/fleet-cas.sh wait  <store> <key> [seconds]         -> 0 it arrived, 1 the builder went quiet (build it yourself)
#
# The key is scripts/lib/node-binaries.sh's own wa_compiled_inputs_digest: two commits with the same compiled inputs
# are the same binary whatever else differs, so a Lua-only candidate never builds, and main+A+B reuses the build of
# main+A when B changed no compiled input. Lua changes ride on top the way one-build-per-main already does it (the
# runner stages the tree's Lua beside the kept binary). Measured 14/12 on a 4-core box: cold build 643-646 s, warm
# incremental 219 s; the four binaries a row needs are ~128 MB,
# packed 33 MB in 4.3 s and unpacked in 0.8 s, so fetching a build costs seconds where building it costs minutes.
#
# <store> is any directory every node can read and write (NFS, SMB, a synced folder). A claim is a mkdir (atomic on one
# filesystem and on NFS); the claimer runs `refresh` while it builds, and a claim nobody refreshed for
# WA_FLEET_CAS_STALE_S (default 900) is taken over, so a node that dies mid-build costs one build, not a hang.
set -u
WA_FLEET_CAS_FILES=${WA_FLEET_CAS_FILES:-"wa wa-term wa-engine wa-operations-supervisor"}
stale=${WA_FLEET_CAS_STALE_S:-900}
cmd=${1:-}; shift || true
case "$cmd" in
  key)
    repo=$1 commit=$2
    ROOT=$repo . "$repo/scripts/lib/node-binaries.sh" >/dev/null 2>&1 || { echo "fleet-cas: cannot load node-binaries.sh from $repo" >&2; exit 2; }
    # The same inputs make a different binary on another machine kind (openclaw is arm64, avell x86_64), so the
    # key names the target too: an arm64 node never unpacks an x86_64 build.
    d=$(wa_compiled_inputs_digest "$repo" "$commit") || exit 2
    echo "$d-$(uname -s | tr 'A-Z' 'a-z')-$(uname -m)" ;;
  get)
    store=$1 key=$2 dest=$3
    [ -f "$store/$key.tgz" ] || exit 1
    mkdir -p "$dest" && tar -xzf "$store/$key.tgz" -C "$dest" ;;
  put)
    store=$1 key=$2 src=$3
    mkdir -p "$store"
    tmp="$store/.$key.tgz.$$"
    files=''
    for f in $WA_FLEET_CAS_FILES; do [ -f "$src/$f" ] && files="$files $f"; done
    [ -n "$files" ] || { echo "fleet-cas: none of $WA_FLEET_CAS_FILES in $src" >&2; exit 2; }
    # shellcheck disable=SC2086
    tar -C "$src" -czf "$tmp" $files && mv -f "$tmp" "$store/$key.tgz" || exit 1
    rm -rf "$store/$key.building" ;;
  claim)
    store=$1 key=$2 node=$3
    mkdir -p "$store"
    [ -f "$store/$key.tgz" ] && exit 1
    if mkdir "$store/$key.building" 2>/dev/null; then echo "$node" > "$store/$key.building/owner"; exit 0; fi
    age=$(( $(date +%s) - $(stat -c %Y "$store/$key.building/owner" 2>/dev/null || echo 0) ))
    if [ "$age" -gt "$stale" ]; then echo "$node" > "$store/$key.building/owner"; echo "fleet-cas: took over a build nobody refreshed for ${age}s" >&2; exit 0; fi
    exit 1 ;;
  refresh)
    store=$1 key=$2
    touch "$store/$key.building/owner" 2>/dev/null ;;
  wait)
    store=$1 key=$2 limit=${3:-3600} start=$(date +%s)
    while [ ! -f "$store/$key.tgz" ]; do
      age=$(( $(date +%s) - $(stat -c %Y "$store/$key.building/owner" 2>/dev/null || echo 0) ))
      [ -d "$store/$key.building" ] && [ "$age" -le "$stale" ] || exit 1
      [ $(( $(date +%s) - start )) -lt "$limit" ] || exit 1
      sleep 2
    done ;;
  *) sed -n '2,20p' "$0"; exit 2 ;;
esac

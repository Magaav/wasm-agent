#!/usr/bin/env bash
# Build a prebuilt Linux (glibc) release bundle of the node and, with --publish, record it in
# `releases/index-linux.json` - the channel `scripts/linux/bootstrap.sh` installs from.
#
# WHY. A fresh Linux machine should become a node in one command without a Rust toolchain, the
# code-mode asset fetch and a cold release build (minutes to tens of minutes on a 2-core arm64
# instance). The bundle is what the sandbox image ships in /opt/wasm-agent: `wa`, `wa-sentinel`,
# `ui/` and the MCP runtime scripts (lua/core/mcp.lua M.RUNTIME) - built here, natively, on a host of
# the bundle's architecture, with the same shipping build a deploy uses (scripts/codemode-build.mjs,
# so code mode is embedded and proven on these bytes).
#
# TRUST. Same chain as the Android channel (docs/release/RELEASE_INDEX.md): the committed index pins
# sha256(bundle.manifest); the manifest pins sha256(files.sha256); files.sha256 pins every member.
# This script does NOT commit the index - the entry is the trust root and is reviewed like code.
# Its own index is a sibling of releases/index.json on purpose: the phone's reader selects entries
# without a target filter, and a glibc bundle must never be offered to it.
#
# Usage: bash scripts/release-linux.sh [--commit SHA] [--out DIR] [--publish TAG] [--reason TEXT]
#                                      [--local] [--check] [--target TRIPLE] [--publish-bundle TARBALL]
#   --commit SHA   source commit (default HEAD; must be the checked-out, clean HEAD, on origin/main)
#   --out DIR      build directory (default: <repo>/build/linux-release, not versioned)
#   --publish TAG  upload the archive as an asset of GitHub release TAG (created as a pre-release when
#                  absent) and write its entry into releases/index-linux.json (not committed)
#   --reason TEXT  recorded in the release notes
#   --local        a test bundle from any clean commit (not required on main); refuses --publish
#   --check        print what would be built and published; build nothing
#   --binaries DIR   package the node release's binaries from DIR (node-<sha12>.manifest + <bin>-<triple>-<sha12>)
#                    instead of building them: each file is checked against the manifest, nothing is compiled
#   --target TRIPLE  cross-build for TRIPLE with cargo-zigbuild (aarch64|x86_64-unknown-linux-musl: a static
#                  bundle that runs on any Linux libc); the candidate is still executed - natively, or through
#                  the host's binfmt emulation - before it is bundled. Default: this host's gnu triple, natively.
#   --publish-bundle TARBALL  publish a bundle this script already built (any host with gh, e.g. the
#                  Windows tree whose gh is signed in): re-verify it, then do only the --publish step
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
INDEX="$ROOT/releases/index-linux.json"
REPO="Magaav/wasm-agent"
commit=; out="$ROOT/build/linux-release"; tag=; reason=; local_only=0; check=0; cross=; prebuilt=; binaries=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --commit)  [ "$#" -ge 2 ] || { echo 'release-linux: commit_value_required' >&2; exit 1; }; commit=$2; shift 2 ;;
    --out)     [ "$#" -ge 2 ] || { echo 'release-linux: out_value_required' >&2; exit 1; }; out=$2; shift 2 ;;
    --publish) [ "$#" -ge 2 ] || { echo 'release-linux: publish_tag_required' >&2; exit 1; }; tag=$2; shift 2 ;;
    --reason)  [ "$#" -ge 2 ] || { echo 'release-linux: reason_value_required' >&2; exit 1; }; reason=$2; shift 2 ;;
    --local)   local_only=1; shift ;;
    --check)   check=1; shift ;;
    --target)  [ "$#" -ge 2 ] || { echo 'release-linux: target_value_required' >&2; exit 1; }; cross=$2; shift 2 ;;
    --publish-bundle) [ "$#" -ge 2 ] || { echo 'release-linux: bundle_value_required' >&2; exit 1; }; prebuilt=$2; shift 2 ;;
    --binaries) [ "$#" -ge 2 ] || { echo 'release-linux: binaries_value_required' >&2; exit 1; }; binaries=$2; shift 2 ;;
    -h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "release-linux: unknown_option: $1" >&2; exit 1 ;;
  esac
done

say()  { printf 'release-linux: %s\n' "$*"; }
fail() { printf 'release-linux: %s\n' "$*" >&2; exit 1; }
# THE MEMBERS ARE THE ONE LIST (law 17; Fable 01/12): the public bundle carries every sibling the node bundle carries
# (scripts/lib/node-binaries.sh WA_BUNDLE_MEMBERS). Measured 01/12 in the v0.1.3 rehearsal: this bundle shipped wa +
# wa-sentinel only, and an upgraded node printed term_program_missing on every command and could run no operation.
. "$ROOT/scripts/lib/node-binaries.sh" || fail 'node_binaries_lib_unloadable: scripts/lib/node-binaries.sh'
[ -n "${WA_BUNDLE_MEMBERS:-}" ] || fail 'bundle_members_unknown: WA_BUNDLE_MEMBERS is empty in scripts/lib/node-binaries.sh'

if [ -n "$prebuilt" ]; then
  [ -n "$tag" ] || fail 'publish_tag_required: --publish-bundle publishes; give --publish TAG'
  [ -f "$prebuilt" ] || fail "bundle_missing: $prebuilt"
else
[ "$(uname -s)" = Linux ] || fail "not_linux: $(uname -s); a bundle is built on Linux (natively, or --target with cargo-zigbuild)"
case "$(uname -m)" in
  aarch64|arm64) arch=arm64; triple=aarch64-unknown-linux-gnu ;;
  x86_64|amd64)  arch=x64;   triple=x86_64-unknown-linux-gnu ;;
  *) fail "arch_unsupported: $(uname -m)" ;;
esac
if [ -n "$cross" ]; then
  case "$cross" in
    aarch64-unknown-linux-musl|aarch64-unknown-linux-gnu) arch=arm64 ;;
    x86_64-unknown-linux-musl|x86_64-unknown-linux-gnu)   arch=x64 ;;
    *) fail "target_unsupported: $cross (aarch64|x86_64-unknown-linux-musl|gnu)" ;;
  esac
  triple=$cross
  cargo-zigbuild --version >/dev/null 2>&1 || fail 'cargo_zigbuild_missing: --target builds with cargo-zigbuild (cargo install cargo-zigbuild, and zig on PATH)'
fi
fi
[ "$local_only" = 1 ] && [ -n "$tag" ] && fail 'local_not_publishable: a --local bundle is a test artefact; drop --local to publish'
case "$tag" in ''|v[0-9]*) ;; *) fail "tag_invalid: '$tag' (a release tag is v<semver>, e.g. v0.1.0-alpha.12)" ;; esac

if [ -n "$prebuilt" ]; then
  # Re-verify what is about to be published, from its own bytes: one directory, files.sha256 matches the
  # manifest, every member matches files.sha256. The commit it names must be this checkout's HEAD.
  pre_tmp=$(mktemp -d); trap 'rm -rf "$pre_tmp"' EXIT
  tar -xzf "$prebuilt" -C "$pre_tmp" || fail 'bundle_unreadable'
  name=$(cd "$pre_tmp" && ls); [ "$(printf '%s\n' "$name" | wc -l)" = 1 ] && [ -d "$pre_tmp/$name" ] || fail 'bundle_layout_invalid'
  stage="$pre_tmp/$name"
  mval() { sed -n "s/^$1=//p" "$stage/bundle.manifest" | head -1; }
  [ "$(sha256sum "$stage/files.sha256" | cut -d' ' -f1)" = "$(mval files_sha256)" ] || fail 'bundle_hash_mismatch: files.sha256'
  ( cd "$stage" && sha256sum --quiet --strict -c files.sha256 ) >/dev/null 2>&1 || fail 'bundle_hash_mismatch: a member'
  [ -z "$commit" ] || [ "$(git -C "$ROOT" rev-parse "$commit")" = "$(mval source_commit)" ] || fail 'commit_mismatch: --commit is not the bundle source_commit'
  commit=$(mval source_commit); triple=$(mval target_triple); arch=$(mval arch); built_utc=$(mval built_utc); pre_node=$(mval node_version)
  [ -n "$commit" ] && [ -n "$triple" ] && [ -n "$arch" ] && [ -n "$built_utc" ] || fail 'bundle_manifest_incomplete'
  [ "$(mval local_only)" = 0 ] || fail 'local_not_publishable: the bundle was built with --local'
  out=$(cd "$(dirname "$prebuilt")" && pwd); asset=$(basename "$prebuilt")
  [ "$asset" = "$name.tar.gz" ] || fail "bundle_name_mismatch: $asset holds $name/"
fi
head_sha=$(git -C "$ROOT" rev-parse HEAD)
commit=${commit:-$head_sha}
commit=$(git -C "$ROOT" rev-parse --verify -q "$commit^{commit}") || fail "commit_unknown: $commit"
[ "$commit" = "$head_sha" ] || fail "commit_not_checked_out: build from a checkout of $commit (HEAD is $head_sha)"
[ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] || fail 'source_dirty: commit or stash before cutting a release'
if [ "$local_only" = 0 ]; then
  git -C "$ROOT" fetch -q origin 2>/dev/null || say 'fetch of origin failed; checking against the origin/main this clone has'
  git -C "$ROOT" merge-base --is-ancestor "$commit" origin/main \
    || fail "not_on_main: $commit is not on origin/main; releases are cut from main only (--local for a test bundle)"
fi
short=$(printf '%.12s' "$commit")
node_version=$(sed -n 's/^NODE_VERSION="\([0-9.]*\)"/\1/p' "$ROOT/scripts/install.sh" | head -n 1)
[ -n "$node_version" ] || fail 'node_pin_missing: scripts/install.sh has no NODE_VERSION'
[ -z "$prebuilt" ] || node_version=${pre_node:-$node_version}
if [ -z "$prebuilt" ]; then
# A musl bundle names its libc: it sits beside the glibc-linked one in the same release.
case "$triple" in *-musl) name="wa-linux-$arch-musl-$short" ;; *) name="wa-linux-$arch-$short" ;; esac
asset="$name.tar.gz"

if [ "$check" = 1 ]; then
  say "would build   $commit ($triple) ${cross:+cross (cargo-zigbuild)}${cross:-natively}"
  say "would write   $out/$asset (bundle $name/: wa $WA_BUNDLE_MEMBERS, ui/, scripts/ MCP runtime, bundle.manifest, files.sha256)"
  [ -n "$tag" ] && say "would publish asset to $REPO release $tag (pre-release when created) and add an entry to releases/index-linux.json (not committed)"
  exit 0
fi

# ---- ONE BUILD PER ARCHITECTURE (04/12): --binaries <dir> packages the NODE RELEASE's own bytes ------------------
# A release used to compile every binary twice per architecture - once for the node release
# (publish-node-binaries.sh) and again here for the public channel - in cold trees: measured on v0.1.4, 327 s + ~600 s
# of a 27 min cut. Both are now the same static musl build (measured 04/12: no speed difference against glibc on the
# same rows), so the channel takes the node release's files instead of building them again. They are held to THIS
# release before a byte is staged: the manifest's source_commit is this commit, it has a row for this triple, and
# every file's sha256 is the one that row pins. Any mismatch is a refusal by name, never a fallback to a build.
if [ -n "$binaries" ]; then
  [ -n "$cross" ] || fail 'binaries_need_target: --binaries packages one triple; give --target TRIPLE'
  bmanifest="$binaries/node-$short.manifest"
  [ -f "$bmanifest" ] || fail "binaries_manifest_missing: $bmanifest (the node release of $short builds these files)"
  [ "$(sed -n 's/^source_commit=//p' "$bmanifest" | head -1)" = "$commit" ] \
    || fail "binaries_wrong_commit: $bmanifest names $(sed -n 's/^source_commit=//p' "$bmanifest" | head -1), not $commit"
  bheader=$(grep '^# target ' "$bmanifest" | head -1)
  brow=$(awk -v t="$triple" '$1 == t' "$bmanifest" | head -1)
  [ -n "$bheader" ] && [ -n "$brow" ] || fail "binaries_no_row: $bmanifest pins nothing for $triple"
  member_bins=""
  for bin in wa $WA_BUNDLE_MEMBERS; do
    file="$binaries/$bin-$triple-$short"
    [ -f "$file" ] || fail "binaries_missing: $file"
    want=$(awk -v h="$bheader" -v r="$brow" -v k="${bin}_sha256" 'BEGIN { n = split(h, H, " "); split(r, R, " "); for (i = 3; i <= n; i++) if (H[i] == k) { print R[i - 1]; exit } }')
    [ -n "$want" ] || fail "binaries_unpinned: $bmanifest has no ${bin}_sha256 column for $triple"
    [ "$(sha256sum "$file" | cut -d' ' -f1)" = "$want" ] || fail "binaries_hash_mismatch: $file is not the bytes $bmanifest pins for $triple"
    chmod +x "$file" 2>/dev/null || true
    case "$bin" in
      wa) wa_bin=$file ;;
      wa-sentinel) sentinel_bin=$file ;;
      *) member_bins="$member_bins $bin=$file" ;;
    esac
    say "$(printf '%-9s' "${bin#wa-}") $file (the node release's, sha256 ${want:0:12})"
  done
  mkdir -p "$out"
else
# ---- build: the deploy's own shipping build, on this tree --------------------------------------
. "$ROOT/scripts/lib/build-requirements.sh"
wa_build_env
if ! check_out=$(wa_build_check "$ROOT"); then
  missing=$(printf '%s\n' "$check_out" | awk '$1 == "missing" { print $2 }')
  for id in $missing; do
    case "$id" in
      assets) say 'provisioning the pinned code-mode assets'; wa_build_provision "$ROOT" assets || fail 'codemode_assets_unprovisioned' ;;
      *) fail "requirement_missing: $(printf '%s\n' "$check_out" | grep "^missing $id" | head -1)" ;;
    esac
  done
fi
for manifest in rust/Cargo.toml rust/wa-sentinel/Cargo.toml; do
  ( cd "$ROOT" && cargo fetch --locked --manifest-path "$manifest" >/dev/null 2>&1 ) \
    || say "cargo fetch for $manifest did not complete; the offline build uses the cache"
done
mkdir -p "$out"
wa_musl_linkers || fail 'musl_linker_setup_failed'
say "building wa ($triple) - ${cross:+cross }code-mode shipping build"
receipt="$out/wa-host.receipt.json"
node "$ROOT/scripts/codemode-build.mjs" build "$ROOT" ${cross:+--target "$cross"} > "$receipt" 2> "$out/wa-host.log" \
  || { tail -25 "$out/wa-host.log" >&2; fail 'build_failed: wa (codemode-build.mjs)'; }

# ---- WHICH BYTES DID THE BUILD MAKE? Its own receipt says so, and nothing here guesses a directory ----------
# The onebuild shipping build writes into the node's ONE build root (scripts/lib/build-target.sh, docs/ONEROOT.md),
# not into rust/target - and until 23/11 this script staged the bundle from `rust/target/<triple>/release/wa` and
# refused "no built binary" for bytes it had just built correctly. Measured on release F
# (release-20261123T082627Z-3fc25b76): wa-host.receipt.json named
# <home>/.wasm-agent/build/target/<tree>/x86_64-unknown-linux-musl/release/wa and the step looked in the tree.
# So: the receipt is READ (scripts/lib/build-receipt.mjs) and held to THIS release - its commit, its tree, the
# triple asked for, the checkout that built it - and a receipt that cannot say so is a NAMED refusal, never a
# fallback to a guessed path. The bytes themselves are measured against the sha256 the receipt recorded.
wa_tree=$(git -C "$ROOT" rev-parse "$commit^{tree}") || fail "commit_unknown: $commit"
if ! node "$ROOT/scripts/lib/build-receipt.mjs" "$receipt" --commit "$commit" --tree "$wa_tree" \
     ${cross:+--target "$cross"} --root "$ROOT" > "$out/wa-host.fields" 2> "$out/wa-host.refusal"; then
  fail "$(head -1 "$out/wa-host.refusal")"
fi
wa_bin=$(sed -n 's/^binary=//p' "$out/wa-host.fields")
wa_bin_sha=$(sed -n 's/^binary_sha256=//p' "$out/wa-host.fields")
[ -n "$wa_bin" ] || fail "build_receipt_no_binary: $receipt names no binary"
[ -x "$wa_bin" ] || fail "build_receipt_binary_absent: the receipt names $wa_bin, which is not an executable file"
[ "$(sha256sum "$wa_bin" | cut -d' ' -f1)" = "$wa_bin_sha" ] \
  || fail "build_binary_changed: $wa_bin is not the bytes the build measured ($wa_bin_sha)"
say "wa        $wa_bin (sha256 ${wa_bin_sha:0:12})"

say 'building wa-sentinel'
# THE SENTINEL COMES FROM CARGO'S OWN ANSWER TOO (onebuild builds wa-host only, so this build is this script's).
# `--message-format=json` makes cargo name the executable it produced, which is the same fact whatever
# CARGO_TARGET_DIR the caller's environment happens to carry; the compiler's own words still go to the log.
if [ -n "$cross" ]; then
  ( cd "$ROOT/rust" && cargo zigbuild --release --offline --locked --manifest-path wa-sentinel/Cargo.toml --target "$cross" --message-format=json ) > "$out/wa-sentinel.artifacts.json" 2> "$out/wa-sentinel.log" \
    || { tail -25 "$out/wa-sentinel.log" >&2; fail 'build_failed: wa-sentinel'; }
else
  ( cd "$ROOT/rust" && cargo build --release --offline --locked --manifest-path wa-sentinel/Cargo.toml --message-format=json ) > "$out/wa-sentinel.artifacts.json" 2> "$out/wa-sentinel.log" \
    || { tail -25 "$out/wa-sentinel.log" >&2; fail 'build_failed: wa-sentinel'; }
fi
sentinel_bin=$(node "$ROOT/scripts/lib/cargo-executable.mjs" "$out/wa-sentinel.artifacts.json" wa-sentinel) \
  || fail "no built wa-sentinel: $(tail -1 "$out/wa-sentinel.log")"
[ -n "$sentinel_bin" ] || fail 'no built wa-sentinel: cargo reported no executable for it (see wa-sentinel.log)'
[ -x "$sentinel_bin" ] || fail "build_artifact_absent: cargo named $sentinel_bin, which is not an executable file"
say "sentinel  $sentinel_bin"

# ---- THE OTHER MEMBERS (wa-term, wa-operations-supervisor, ...): one workspace build, cargo names each executable ----
workspace_members=""
for member in $WA_BUNDLE_MEMBERS; do [ "$member" = wa-sentinel ] || workspace_members="$workspace_members $member"; done
member_bins=""
if [ -n "$workspace_members" ]; then
  say "building$workspace_members"
  pkgs=""; for member in $workspace_members; do pkgs="$pkgs -p $member"; done
  if [ -n "$cross" ]; then
    # shellcheck disable=SC2086
    ( cd "$ROOT/rust" && cargo zigbuild --release --offline --locked $pkgs --target "$cross" --message-format=json ) > "$out/members.artifacts.json" 2> "$out/members.log" \
      || { tail -25 "$out/members.log" >&2; fail "build_failed:$workspace_members"; }
  else
    # shellcheck disable=SC2086
    ( cd "$ROOT/rust" && cargo build --release --offline --locked $pkgs --message-format=json ) > "$out/members.artifacts.json" 2> "$out/members.log" \
      || { tail -25 "$out/members.log" >&2; fail "build_failed:$workspace_members"; }
  fi
  for member in $workspace_members; do
    bin=$(node "$ROOT/scripts/lib/cargo-executable.mjs" "$out/members.artifacts.json" "$member") \
      || fail "no built $member: $(tail -1 "$out/members.log")"
    [ -n "$bin" ] && [ -x "$bin" ] || fail "build_artifact_absent: cargo named '$bin' for $member, which is not an executable file"
    say "$(printf '%-9s' "${member#wa-}") $bin"
    member_bins="$member_bins $member=$bin"
  done
fi

fi

# ---- stage: exactly the shipped closure ---------------------------------------------------------
stage="$out/$name"
rm -rf -- "$stage" "$out/$asset"
mkdir -p "$stage/ui" "$stage/scripts"
install -m755 "$wa_bin" "$stage/wa"
install -m755 "$sentinel_bin" "$stage/wa-sentinel"
for pair in $member_bins; do install -m755 "${pair#*=}" "$stage/${pair%%=*}"; done
cp -r "$ROOT/ui/." "$stage/ui/"
# The MCP runtime the node spawns with Node: the list the node itself checks (lua/core/mcp.lua M.RUNTIME).
runtime=$(sed -n "/^M.RUNTIME={/,/}/p" "$ROOT/lua/core/mcp.lua" | grep -o "'[^']*\.mjs'" | tr -d "'")
[ -n "$runtime" ] || fail 'runtime_list_unreadable: lua/core/mcp.lua M.RUNTIME'
for file in $runtime; do
  [ -f "$ROOT/scripts/$file" ] || fail "runtime_file_missing: scripts/$file"
  install -m644 "$ROOT/scripts/$file" "$stage/scripts/$file"
done
# THE UPDATER SHIPS WITH THE RELEASE. `scripts/install.sh` is the one-command front door, and
# `scripts/linux/bootstrap.sh` is the core it runs; both go into the bundle, so the command that updates
# this node travels WITH the bytes it installs, pinned by files.sha256 and by the index entry that names
# this bundle - never fetched from `main` at update time. Without them a node installed from a bundle can
# only be updated by a person re-pasting a line (docs/RELEASE-UPDATE.md, "a node installed from a
# published bundle").
mkdir -p "$stage/scripts/linux"
for file in install.sh; do
  [ -f "$ROOT/scripts/$file" ] || fail "installer_missing: scripts/$file"
  install -m755 "$ROOT/scripts/$file" "$stage/scripts/$file"
done
install -m755 "$ROOT/scripts/linux/bootstrap.sh" "$stage/scripts/linux/bootstrap.sh"
# ...AND EVERY SCRIPT THE NODE EXECS FROM ITS INSTALL (Fable 25/11; D2 of the mission release-node-updates).
# Measured on a peer installed from the published v0.1.1 bundle: `wa update <node> --release` was accepted,
# the request was queued, and it then died one layer down with
#   bash: <install>/scripts/release-install.sh: No such file or directory    (code 127)
# because this block shipped install.sh, linux/bootstrap.sh and the MCP runtime and nothing else, while
# lua/core/remote_update.lua:449 execs <install>/scripts/release-install.sh - and the rollback door at :475
# execs <install>/scripts/rollback-node.sh. The list is DERIVED from the code by
# scripts/lib/install-script-doors.mjs (every "<install>/scripts/..." a Lua or Rust path execs, plus every
# lib those scripts source, to a fixpoint), so a door the code grows is a red gate HERE - before the bundle
# is tarred, let alone published - instead of a 127 on somebody's node.
# AN EMPTY LIST IS ACCEPTED ONLY WHEN THE DERIVATION SAYS THIS IS NOT THE PRODUCT TREE (it names that on stderr:
# door_list_fixture_tree, for a tree that carries no lua/core/update.lua and no lua/core/remote_update.lua - the
# release-channel e2e's fixture repo, measured 25/11). A tree that carries them and names no door is refused.
door_err="$out/door-list.err"
door_list="$(node "$ROOT/scripts/lib/install-script-doors.mjs" --root "$ROOT" --list 2> "$door_err")" \
  || fail "door_list_refused: $(tail -3 "$door_err")"
doors=()
while IFS= read -r member; do [ -n "$member" ] && doors+=("$member"); done <<< "$door_list"
# AN EMPTY LIST IS A FIXTURE ONLY. A tree with no Lua/Rust sources cannot name a door (the e2e's fixture repo:
# measured 25/11), so it may pack a --local bundle and nothing else: a PUBLISHED bundle that ships no door is
# the defect this block exists for, and it stays refused.
if [ "${#doors[@]}" -eq 0 ]; then
  grep -q 'door_list_fixture_tree' "$door_err" 2>/dev/null \
    || fail 'door_list_empty: this tree says nothing about the scripts a node execs from its install, and the derivation did not name it as a fixture tree, so a published bundle could ship none of them'
  say 'doors     0 install-side script(s): this tree is not the product tree (no lua/core/update.lua or remote_update.lua), so it names no door'
fi
for member in "${doors[@]}"; do
  [ -f "$ROOT/$member" ] || fail "door_missing: $member (the code execs it from the install; this tree does not have it)"
  mkdir -p "$stage/$(dirname "$member")"
  case "$member" in
    *.sh) install -m755 "$ROOT/$member" "$stage/$member" ;;
    *)    install -m644 "$ROOT/$member" "$stage/$member" ;;
  esac
done
say "doors     ${#doors[@]} install-side script(s) staged: $(printf '%s' "${doors[*]##*/}" | tr ' ' ' ')"
# Nothing that could carry a secret or a machine's state belongs in a public bundle.
if find "$stage" \( -name 'env' -o -name '*.env' -o -name '*.db' -o -name '*.db-*' -o -name '*.key' -o -name '*.pem' \
     -o -name 'node.key' -o -name '.git' \) | grep -q .; then
  fail 'bundle_contains_state: env/db/key files in the staged bundle; refusing'
fi
ran=$("$stage/wa" --version 2>&1) || fail "candidate_does_not_run: the built wa did not answer --version: $(printf '%s' "$ran" | head -2 | tr '\n' ' ')"
"$stage/wa-sentinel" --help >/dev/null 2>&1 || "$stage/wa-sentinel" status >/dev/null 2>&1 || true
case "$triple" in *-musl)
  # A musl bundle is static or it is not omni: no program interpreter, no shared libraries.
  for f in wa wa-sentinel; do
    ! readelf -lW "$stage/$f" 2>/dev/null | grep -q 'Requesting program interpreter' && ! readelf -dW "$stage/$f" 2>/dev/null | grep -q '(NEEDED)' \
      || fail "not_static: $f has an interpreter or NEEDED libraries; a musl bundle must be fully static"
  done ;;
esac

( cd "$stage" && find . -type f ! -name bundle.manifest ! -name files.sha256 -printf '%P\n' | LC_ALL=C sort \
    | while IFS= read -r f; do sha256sum -- "$f"; done ) > "$stage/files.sha256"
# THE BUNDLE IS COMPLETE OR IT IS NOT A RELEASE: every script the code execs from the install is a
# member of files.sha256, not merely a file that happens to sit in the directory.
node "$ROOT/scripts/lib/install-script-doors.mjs" --root "$ROOT" --check "$stage" 2>> "$door_err" \
  || fail "bundle_incomplete: a script a node execs from its install is missing from this bundle (named above); nothing was tarred"
built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
{
  echo 'schema=wa-linux-bundle/1'
  # The installer installs exactly these (scripts/linux/bootstrap.sh); a manifest without the line is an older
  # bundle and means "wa wa-sentinel".
  echo "members=wa $WA_BUNDLE_MEMBERS"
  echo "source_commit=$commit"
  echo "source_tree=$(git -C "$ROOT" rev-parse "$commit^{tree}")"
  echo "target_triple=$triple"
  echo "arch=$arch"
  echo "rustc_version=$(rustc --version 2>/dev/null | sed 's/^rustc //')"
  case "$triple" in *-musl) echo 'libc=musl-static' ;; *) echo "glibc=$(ldd --version 2>/dev/null | head -1 | awk '{print $NF}')" ;; esac
  echo "node_version=$node_version"
  echo "wa_version=$("$stage/wa" --version 2>/dev/null | head -1)"
  echo "release_tag=$tag"
  echo "local_only=$local_only"
  echo "built_utc=$built_utc"
  echo "files_sha256=$(sha256sum "$stage/files.sha256" | cut -d' ' -f1)"
  # HOW MANY INSTALL-SIDE SCRIPTS THIS BUNDLE CARRIES (mission release-node-updates, Fable 25/11). A
  # published bundle with ZERO of them cannot be updated from another node at all - the release door execs
  # <install>/scripts/release-install.sh - so the count is written where the cut gate can read it without
  # downloading the tarball. It is a count, not a promise: what it counts is derived from the tree code
  # above, and scripts/check-release-complete.sh refuses a published entry whose count is 0 whatever this
  # tree said about itself.
  echo "install_doors=${#doors[@]}"
} > "$stage/bundle.manifest"
tar -C "$out" -czf "$out/$asset" "$name"
manifest_sha=$(sha256sum "$stage/bundle.manifest" | cut -d' ' -f1)
size=$(wc -c < "$out/$asset" | tr -d ' ')
say "bundle  $out/$asset ($size bytes)"
say "manifest sha256 $manifest_sha"

[ -n "$tag" ] || { say 'not published (no --publish TAG)'; exit 0; }
else
  manifest_sha=$(sha256sum "$stage/bundle.manifest" | cut -d' ' -f1)
  size=$(wc -c < "$out/$asset" | tr -d ' ')
  say "publishing prebuilt $out/$asset ($size bytes, $triple, manifest sha256 $manifest_sha)"
fi

# ---- publish ------------------------------------------------------------------------------------
command -v gh >/dev/null || fail 'gh_missing: install the GitHub CLI to publish'
# Do not upload, promote or write an index entry for a commit whose separately
# distributed component set cannot be installed from a cold cache.
. "$ROOT/scripts/lib/release-completeness.sh"
wa_release_verify_components "$ROOT" "$commit" "$REPO" \
  || fail 'component_release_incomplete: refusing Linux publication and index update'


# SHA256SUMS: one file a human (and any script that is not this one) can check the release with -
# `sha256sum -c SHA256SUMS`. It is built here, from the bytes about to be uploaded, and it ACCUMULATES
# across targets: publishing x86_64 after aarch64 into the same tag keeps both rows instead of the last
# one winning. The bundle's own chain (index -> bundle.manifest -> files.sha256 -> every member) stays the
# trust root the installer verifies; this file is the flat, conventional view of the same bytes.
sums="$out/SHA256SUMS"
sums_new="$out/.SHA256SUMS.$$"
: > "$sums_new"
if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
  mkdir -p "$out/sums-prev"
  if gh release download "$tag" --repo "$REPO" --pattern SHA256SUMS --dir "$out/sums-prev" >/dev/null 2>&1 \
     && [ -f "$out/sums-prev/SHA256SUMS" ]; then
    grep -v "[ *]$asset\$" "$out/sums-prev/SHA256SUMS" >> "$sums_new" 2>/dev/null || true
  fi
  rm -rf "$out/sums-prev"
fi
( cd "$out" && sha256sum "$asset" ) >> "$sums_new" || { rm -f "$sums_new"; fail 'checksums_failed: sha256sum'; }
LC_ALL=C sort -k2 "$sums_new" > "$sums" && rm -f "$sums_new" || fail 'checksums_failed: could not write SHA256SUMS'
say "checksums $sums ($(wc -l < "$sums" | tr -d ' ') asset(s))"
# SIGNED. The installer used by `wa update` verifies SHA256SUMS.sig before it installs anything, so a
# bundle release without a signature is not installable and must not be published: this is a refusal.
[ -f "$ROOT/scripts/lib/release-signing.sh" ] || fail "release_signing_lib_missing: $ROOT/scripts/lib/release-signing.sh"
. "$ROOT/scripts/lib/release-signing.sh"
[ -f "$ROOT/scripts/lib/release-latest.sh" ] || fail "release_latest_lib_missing: $ROOT/scripts/lib/release-latest.sh"
. "$ROOT/scripts/lib/release-latest.sh"
wa_release_sign_sums "$sums" "$out/SHA256SUMS.sig" \
  || fail 'release_not_signed: the sums were not signed by wa-vault, so this bundle release is not published (WA_VAULT_ADMIN_URL/WA_VAULT_ADMIN_TOKEN where the vault reads them; the release-signing key is created on its admin page)'
say "signature $out/SHA256SUMS.sig ($(sed -n 's/^key //p' "$out/SHA256SUMS.sig"))"

if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
  gh release upload "$tag" "$out/$asset" "$sums" "$out/SHA256SUMS.sig" --repo "$REPO" --clobber || fail 'publish_failed: gh release upload'
else
  notes="Linux prebuilt node bundle(s) for $commit.
Install a node on a fresh Linux machine - one command, no checkout and no toolchain:
  curl -fsSL https://raw.githubusercontent.com/$REPO/main/scripts/install.sh | sh
The same command updates it. Verification: ./SHA256SUMS, and inside the bundle bundle.manifest ->
files.sha256 -> every member (the installer checks all of it before anything is installed).
reason: ${reason:-none stated}"
  # CREATED WITHOUT THE BADGE (Fable 26/11, correction to my first hunk). `gh release create --latest` marks the
  # release Latest at CREATE time, and a release has two or more targets: a node of the other target would see a
  # Latest with no asset for it, and a failed later upload would leave a half release wearing the badge. So this
  # creates it as a PRERELEASE (never Latest), uploads, then promotes at the END, under the rule in
  # scripts/lib/release-latest.sh - only a full version, only with every expected target present, only when it is
  # newer than the release that currently holds Latest.
  gh release create "$tag" "$out/$asset" "$sums" "$out/SHA256SUMS.sig" --repo "$REPO" --target "$commit" --title "$tag" --prerelease --notes "$notes" \
    || fail 'publish_failed: gh release create'
fi
# ---- the badge, LAST ----------------------------------------------------------------------------------
# Every target is uploaded before this runs, so the asset list is checked against the targets THIS CUT BUILT - read
# from releases/index-linux.json plus the triple of this invocation, never from an environment variable. A missing
# target, an older version, an unanswered question about the current Latest or a suffixed tag each SKIP the promotion
# by name; the release simply stays a prerelease.
EXPECTED_TARGETS=$(wa_release_built_targets "$INDEX" "$tag" "$triple")
[ -n "$EXPECTED_TARGETS" ] || fail "no_built_targets: nothing in $INDEX names $tag, and this run built no triple"
say "targets this cut built: $EXPECTED_TARGETS"
assets=$(gh release view "$tag" --repo "$REPO" --json assets --jq '.assets[].name' 2>/dev/null) || assets=
# WHICH RELEASE HOLDS THE BADGE, AND WHETHER WE COULD ASK: a 404 means no Latest exists (a first release); any other
# failure means the question went unanswered, and an unanswered question must not hand out the badge.
latest_err="$out/latest-api.err"
if current_latest=$(gh api "repos/$REPO/releases/latest" --jq '.tag_name' 2>"$latest_err"); then
  [ -n "$current_latest" ] || current_latest=none
elif grep -q '404' "$latest_err" 2>/dev/null; then
  current_latest=none
  say "latest: no release holds the badge (API 404)"
else
  current_latest=unknown
  say "latest: could not ask GitHub which release is Latest ($(head -1 "$latest_err" 2>/dev/null))"
fi
decision=$(wa_release_latest_decision "$tag" "$current_latest" "$EXPECTED_TARGETS" "$assets")
case "$decision" in
  take*|skip:latest_unknown*)
    missing_windows=$(wa_release_missing_windows_client "$assets")
    if [ -n "$missing_windows" ]; then
      decision="skip:missing_windows_client attach these assets to $tag before promotion: $(echo "$missing_windows" | paste -sd ' ' -) (docs/INSTALL.md)"
    fi
    ;;
esac
case "$decision" in
  take*)
    say "latest: $decision"
    gh release edit "$tag" --repo "$REPO" --prerelease=false --latest \
      || fail 'latest_failed: gh release edit did not take the badge'
    say "release $tag is now the Latest release"
    ;;
  skip:latest_unknown*)
    # THE BY-HAND LINE IS CONCRETE (Fable 26/11 asked the report to say how): the lib cannot know the repo, this
    # script does, so the operator gets a command they can paste - not a placeholder to fill in.
    say "latest: ${decision#skip:} (the release stays a prerelease)"
    say "latest: to take the badge by hand once GitHub answers again: gh release edit $tag --repo $REPO --prerelease=false --latest"
    ;;
  skip:*)
    say "latest: ${decision#skip:} (the release stays a prerelease)"
    ;;
  *)
    say "latest: no decision ('$decision'); the release stays a prerelease"
    ;;
esac
url="https://github.com/$REPO/releases/download/$tag/$asset"
say "published $url"

[ -f "$INDEX" ] || cat > "$INDEX" <<'JSON'
{
  "schema": "wasm-agent-linux-release-index",
  "schema_version": 1,
  "doc": "README.md#linux-node",
  "notes": "newest first; one entry per published Linux bundle and target; read by scripts/linux/bootstrap.sh",
  "releases": []
}
JSON
# The installer pin: `scripts/install.sh` fetches its core (`scripts/linux/bootstrap.sh`) from the commit
# this entry names and refuses bytes that are not this - so the installer a node runs is the installer of
# the release it is installing. Read from the BUNDLE when the bundle carries it (that is the copy a node
# will install), else from this tree; a prebuilt bundle published before the updater existed records none,
# and the front door then says installer_pin=absent rather than pretending to a check it did not make.
installer_sha=
for candidate in "$stage/scripts/linux/bootstrap.sh" "$ROOT/scripts/linux/bootstrap.sh"; do
  if [ -f "$candidate" ]; then installer_sha=$(sha256sum "$candidate" | cut -d' ' -f1); break; fi
done
[ -n "$installer_sha" ] || say 'installer_sha256: none (no scripts/linux/bootstrap.sh in the bundle or the tree)'
# Node, not python3: the index is also written from the Windows tree (--publish-bundle), where python3 is
# not a given and Node is (the repository already needs it).
index_file=$INDEX; command -v cygpath >/dev/null 2>&1 && index_file=$(cygpath -m "$INDEX")
node - "$index_file" "$commit" "$short" "$manifest_sha" "$url" "$size" "$triple" "$arch" "$tag" "$built_utc" "$node_version" "$installer_sha" "${#doors[@]}" <<'JS' || fail 'index_update_failed'
const fs=require('fs');
const [file,commit,short,sha,url,size,triple,arch,tag,built,node,installer,doors]=process.argv.slice(2);
const doc=JSON.parse(fs.readFileSync(file,'utf8'));
const entry={tag,commit,commit_short:short,target:triple,arch,manifest_sha256:sha,url,size:Number(size),node_version:node,built_utc:built};
if(installer) entry.installer_sha256=installer;
// the install-side script count: what the cut gate reads instead of downloading the tarball. entry_version
// names the SHAPE of this entry, so the gate can refuse a new entry that does not state a count while still
// answering unknown for one published before the field existed - the shape is read from the entry, not a flag.
entry.entry_version=1;
if(doors!==undefined) entry.install_doors=Number(doors);
doc.releases=[entry,...(doc.releases||[]).filter(r=>!(r.commit===commit&&r.target===triple))];
doc.generated_utc=built;
fs.writeFileSync(file,JSON.stringify(doc,null,2)+'\n');
console.log('release-linux: index updated: '+doc.releases.length+' entries');
JS
say 'this script does NOT commit the index; the entry is the trust root and is reviewed like code:'
say "  git add releases/index-linux.json && git commit -m 'releases: linux $arch $tag' && git push origin main"

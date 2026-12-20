#!/usr/bin/env bash
# Publish the node binaries for a commit, so a node that cannot afford a rebuild can deploy it
# (docs/COMPONENTS.md, "The node binary itself").
#
# WHY. A deploy ends in `cargo build` of `wa` and `wa-sentinel`. The components solved "build once,
# install everywhere" by publishing portable wasm; a binary is not portable, so the same idea needs one
# row per target triple and a release per commit:
#
#   release tag   node-<first 12 hex of the source commit>
#   pins          node-<sha12>.manifest - source_commit, the build's identity, one row per triple:
#                 <triple> <wa sha256> <wa bytes> <wa-sentinel sha256> <wa-sentinel bytes>
#                 plus compiled_inputs=<sha256>: the digest of the paths this binary is compiled from
#                 (rust/, wit/, Cargo files, code-mode build inputs; the ONE classification lives in
#                 scripts/lib/node-binaries.sh's wa_compiled_input). A deploy of a later commit whose
#                 compiled inputs hash to the same digest installs THIS release instead of compiling -
#                 a docs-only commit needs no binary of its own.
#   payload       wa-<triple>-<sha12>, wa-sentinel-<triple>-<sha12>
#
# The node asks for the release its OWN commit names, checks the manifest's source_commit against its
# 40-hex HEAD and every byte against the row, and only then caches or installs it
# (scripts/lib/node-binaries.sh). This script does the publishing half and never publishes: it prints
# the exact `gh release create` / `gh release upload` command, so publishing stays a reviewed action.
#
# HOW IT BUILDS, and why that is not `cargo build`. A Linux binary from a Windows or macOS box is a cross
# build: `cargo zigbuild` uses Zig to compile C dependencies (ring, SQLite, zstd, Lua). Static musl
# targets link with rust-lld (wa_musl_linkers); GNU targets use Zig as linker. Their `.2.31` suffix is
# zig's glibc-version floor: it links against symbols no newer than glibc 2.31, so the binary runs on
# Ubuntu 20.04 and everything newer (openclaw is 22.04/glibc 2.35), instead of inheriting the build
# host's. Measured on wasm_the_first (Windows x86_64, 16 threads) - the numbers are in the header of
# docs/COMPONENTS.md's distribution section.
#
# A cross build is exempt from wa-host's "a release build must embed the code-mode assets" rule
# (rust/wa-host/build.rs), because a cross build is not the artifact the BUILD host serves. It is,
# however, exactly the artifact the node serves - so this script embeds the assets itself when they are
# prepared (`scripts/lib/build-requirements.sh` names the directory), and refuses by name when they are
# not, unless --allow-empty-codemode says the artifact is a development one.
#
#   bash scripts/publish-node-binaries.sh                     # build both Linux targets, verify, print gh
#   bash scripts/publish-node-binaries.sh --check             # what would be built and uploaded; nothing built
#   bash scripts/publish-node-binaries.sh --from DIR          # verify artifacts built elsewhere, pin them
#   bash scripts/publish-node-binaries.sh --target aarch64-unknown-linux-gnu --commit <sha>
#   bash scripts/publish-node-binaries.sh --local             # any clean commit; refuses --publish
#   bash scripts/publish-node-binaries.sh --ensure            # exit 0 when a published release already covers
#                                                              # this commit's compiled inputs; build only otherwise
#   bash scripts/publish-node-binaries.sh --publish            # create/update the GitHub release itself
#   bash scripts/publish-node-binaries.sh --target-dir DIR     # the one cargo target directory (default rust/target)
#
# The toolchain is the script's own, never the caller's: it finds `zig` (PATH, then the pip `ziglang`
# package, then ~/.local/bin, /usr/local/bin, /opt/homebrew/bin, build/zig - `WA_ZIG` names one), puts
# its directory on PATH for the build, and exports ONE `CARGO_TARGET_DIR` so `wa-host`'s workspace and
# `wa-sentinel`'s own workspace land in the same tree. Measured 2026-11-10: a publisher that needed a
# human to recreate that environment worked only for the human, and `wa-sentinel`'s binary landed in
# rust/wa-sentinel/target where this script did not look.
#
# THE NORMAL PATH (docs/COMPONENTS.md, "How a landed commit gets its binary"): a landing ends with
# `--ensure --publish --target aarch64-unknown-linux-gnu`, so a commit that changed no compiled input
# costs a few release-list reads and a commit that did is built once, here, and published before any
# node deploys it. Without --publish nothing here runs gh, exactly as before.
#
# Exit codes: 0 ok; 2 missing tool/target/manifest/asset; 5 a binary is not the pinned one (hash or ELF
# machine); 6 a size differs from the pin; 7 no sha256 tool; 8 the build or the run failed.
set -uo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT="$ROOT/build/node-binaries"
FROM=""
CHECK=0
LOCAL=0
ENSURE=0
PUBLISH=0
COMMIT=""
GLIBC_FLOOR="2.31"
TARGETS=""
ALLOW_EMPTY=0
RUNNER="${WA_PUBLISH_RUNNER:-}"
TARGET_DIR_FLAG=""
say() { printf 'publish-node-binaries: %s\n' "$*"; }
fail() { printf 'publish-node-binaries: %s\n' "$*" >&2; exit "${2:-2}"; }
# WHERE THIS SCRIPT'S OWN LIBS ARE: beside it, not beside --repo. A copy of this publisher into a fixture tree
# (scripts/test-land-signing.sh does exactly that) must keep building and publishing binaries, so the two steps
# this file learned on 24/11 are sourced when they are there and REFUSED BY NAME when they are not - a
# --publish run then says it cannot answer the components question instead of guessing at it.
SELF="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)"
_STEPS_OK=1
for _lib in release-completeness.sh landing-components-publish.sh; do
  if [ -f "$SELF/scripts/lib/$_lib" ]; then . "$SELF/scripts/lib/$_lib"; else _STEPS_OK=0; fi
done
if [ "$_STEPS_OK" != 1 ]; then
  components_step() { say "components: scripts/lib/landing-components-publish.sh is not beside this publisher, so this run cannot publish the components bundle or say whether the landing is installable by download"; return 2; }
  publish_report() { say "installable-by-download: unknown (scripts/lib/release-completeness.sh is not beside this publisher)"; return 2; }
fi
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo) [ "$#" -ge 2 ] || fail 'repo_value_required'; ROOT="$2"; shift 2 ;;
    --out) [ "$#" -ge 2 ] || fail 'out_value_required'; OUT="$2"; shift 2 ;;
    --from) [ "$#" -ge 2 ] || fail 'from_value_required'; FROM="$2"; shift 2 ;;
    --commit) [ "$#" -ge 2 ] || fail 'commit_value_required'; COMMIT="$2"; shift 2 ;;
    --target) [ "$#" -ge 2 ] || fail 'target_value_required'; TARGETS="$TARGETS $2"; shift 2 ;;
    --glibc) [ "$#" -ge 2 ] || fail 'glibc_value_required'; GLIBC_FLOOR="$2"; shift 2 ;;
    --runner) [ "$#" -ge 2 ] || fail 'runner_value_required'; RUNNER="$2"; shift 2 ;;
    --target-dir) [ "$#" -ge 2 ] || fail 'target_dir_value_required'; TARGET_DIR_FLAG="$2"; shift 2 ;;
    --check) CHECK=1; shift ;;
    --local) LOCAL=1; shift ;;
    --ensure) ENSURE=1; shift ;;
    --publish) PUBLISH=1; shift ;;
    --allow-empty-codemode) ALLOW_EMPTY=1; shift ;;
    -h|--help) sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) fail "unknown_option: $1" ;;
  esac
done
# The floor is a version, and it is spelled into a cargo-zigbuild target (`<triple>.$GLIBC_FLOOR`) and read
# back out of the artifact below: a typo would build for a target name zig does not know, or claim a pin the
# read-back refuses. Both are refusals, but this one names the typo.
glibc_floor_ok=0
case "$GLIBC_FLOOR" in
  # digits, exactly one dot, digits on both sides - and nothing else ("2.3l" and "2.3.1" both look like a
  # version to a loose glob, and both are wrong in different ways). Two patterns, because one glob cannot
  # say "one dot and no other character" without also accepting "2.3.4".
  *[!0-9.]*|*.*.*|.*|*.) glibc_floor_ok=0 ;;
  *.*) glibc_floor_ok=1 ;;
esac
[ "$glibc_floor_ok" = 1 ] \
  || fail "glibc_floor_malformed: --glibc '$GLIBC_FLOOR' is not <major>.<minor> (the build and the read-back both use it as a version)"
# `--repo` is how the tests point this at a fixture tree; the real tree is the default.
# `git rev-parse`, not `[ -d .git ]`: in a linked worktree (this project's topology,
# skills/git-orchestrator) `.git` is a FILE holding `gitdir: ...`, so a directory test refuses every lane
# tree and every node worktree.
git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || fail "not_a_checkout: $ROOT"
. "$ROOT/scripts/lib/node-binaries.sh"
# THE LUA TREE THE BINARY EMBEDS (rust/wa-host/build.rs collects lua/core, lua/vendor and the four
# AGENTS documents with include_str!). It is deliberately NOT a compiled input - a node WITH a tree stages
# its own lua-core beside the binary and never reads the embedded copy - but a TREE-LESS node runs exactly
# this, so a release records its digest (lua_inputs=) and a cover is verified against it
# (scripts/upgrade.sh). One definition, the same file list the deploy already stages
# (scripts/lib/lua-tree.sh).
[ -f "$ROOT/scripts/lib/lua-tree.sh" ] \
  || fail "lua_tree_lib_missing: $ROOT/scripts/lib/lua-tree.sh (the digest of the Lua a binary embeds is what makes a cover checkable)"
. "$ROOT/scripts/lib/lua-tree.sh"
. "$ROOT/scripts/lib/build-requirements.sh"
# The glibc floor measurement, shared with the three installers (scripts/lib/glibc-floor.sh): the number this
# script refuses to publish above and the number an installer refuses to run are the same measurement of the
# same bytes, or the pin is a promise nobody checks.
[ -f "$ROOT/scripts/lib/glibc-floor.sh" ] || fail "glibc_floor_lib_missing: $ROOT/scripts/lib/glibc-floor.sh (the floor a manifest claims is read back out of the artifact with it)"
. "$ROOT/scripts/lib/glibc-floor.sh"

# ---- the toolchain this script owns, not the caller's shell --------------------------------------
#
# Measured 2026-11-10 (the aarch64 publisher that had to be recreated by hand): `zig` was installed
# but not on PATH - it ships inside the pip package `ziglang` - and `CARGO_TARGET_DIR` was whatever
# the caller's shell happened to export. Two consequences, both silent: the publisher only worked
# after a human rebuilt the hidden environment, and `wa-sentinel` (its own workspace,
# rust/wa-sentinel/Cargo.toml) wrote its binary under rust/wa-sentinel/target while this script read
# rust/target, so a landing that published would have failed at "binary_missing". Both are this
# script's business: it finds zig, and it names ONE target directory for both crates. A caller needs
# no environment at all; `--target-dir` and `WA_ZIG` are the supported overrides.
find_zig() {
  local candidate
  if candidate="$(command -v zig 2>/dev/null)" && [ -n "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  local python_zig
  python_zig="$(python3 -c 'import ziglang,os;print(os.path.join(os.path.dirname(ziglang.__file__),"zig.exe" if os.name=="nt" else "zig").replace(chr(92),"/"))' 2>/dev/null)" \
    || python_zig="$(python -c 'import ziglang,os;print(os.path.join(os.path.dirname(ziglang.__file__),"zig.exe" if os.name=="nt" else "zig").replace(chr(92),"/"))' 2>/dev/null)" \
    || python_zig=""
  # THE NODE'S OWN BUILD RECORD (29/11): <home>/.wasm-agent/build.env names WA_BUILD_ZIG, the zig every other
  # build on this node links with (scripts/lib/build-requirements.sh). The landing's publish refused
  # zig_missing on a node whose record named /home/.../toolchain/zig/zig - the one place it did not look.
  local record recorded=""
  record="${WASM_AGENT_HOME:-$HOME/.wasm-agent}/build.env"
  [ -f "$record" ] && recorded="$(sed -n 's/^WA_BUILD_ZIG=//p' "$record" 2>/dev/null | tail -1)"
  for candidate in \
    "${WA_ZIG:-}" \
    "${WA_BUILD_ZIG:-}" \
    "$recorded" \
    "$HOME/.local/bin/zig" \
    "$HOME/.local/bin/zig.exe" \
    "$HOME/.cargo/bin/zig" \
    "/usr/local/bin/zig" \
    "/opt/homebrew/bin/zig" \
    "$ROOT/build/zig/zig" \
    "$python_zig" ; do
    if [ -n "$candidate" ] && [ -f "$candidate" ] && [ -x "$candidate" ]; then printf '%s\n' "$candidate"; return 0; fi
  done
  return 1
}
ZIG_BIN="$(find_zig || true)"
if [ -n "$ZIG_BIN" ]; then
  ZIG_DIR="$(dirname "$ZIG_BIN")"
  case ":$PATH:" in
    *":$ZIG_DIR:"*) ;;
    *) PATH="$ZIG_DIR:$PATH"; export PATH
       say "zig: $ZIG_BIN (found outside PATH; its directory is on PATH for this build)" ;;
  esac
  # PATH is not enough, and that is measured, not guessed: `cargo-zigbuild` (0.24.1) resolves zig with
  # `which -a zig`, which on this host found nothing for a real `zig.exe` on a PATH that demonstrably
  # contained its directory - the landing of a33e57c7f579 failed with exactly
  # `Error: Failed to find zig / cannot find binary path` while this script had just printed the zig
  # it had found. The crate's own supported answer is `CARGO_ZIGBUILD_ZIG_COMMAND`: it names the
  # binary, is used verbatim, and skips the search entirely (src/zig/locate.rs::find_zig).
  CARGO_ZIGBUILD_ZIG_COMMAND="$ZIG_BIN"; export CARGO_ZIGBUILD_ZIG_COMMAND
fi
# One target directory for both crates: `wa-host` (workspace rust/Cargo.toml) and `wa-sentinel`
# (its own workspace) otherwise resolve different `target/` roots, and the second one is invisible to
# the lookup below. Named here, exported, and used by the build loop - never read from the caller.
# The one build root (docs/ONEROOT.md): a cross build is still build output, so it goes where every
# other build on this node goes - this tree's child of `<root>/build/target`, with cargo nesting the
# per-triple directories inside it exactly as it already does (`<target>/<triple>/release`). A caller
# that names `--target-dir` keeps it and is told which one ran.
if [ -n "$TARGET_DIR_FLAG" ]; then
  TARGET_DIR="$TARGET_DIR_FLAG"
else
  . "$ROOT/scripts/lib/build-target.sh"
  TARGET_DIR="$(wa_build_prepare "$ROOT" 2>/dev/null)" || TARGET_DIR=''
  [ -n "$TARGET_DIR" ] || TARGET_DIR="$ROOT/rust/target"
fi
# A NAMED TARGET DIR IS STILL PROTECTED (06/12, measured): the release cut names its own dir, so the branch above
# skipped wa_build_prepare - and with no hold the build cap deleted that very directory mid-compile ("could not
# write output to .../release-cut/.../out/...wa_", 158 G free). Every deleter asks wa_build_held, so the hold is
# taken for the dir that actually runs, named or not, and cleared on the way out by this process only.
export CARGO_TARGET_DIR="$TARGET_DIR"
if [ -f "$ROOT/scripts/lib/build-target.sh" ]; then
  . "$ROOT/scripts/lib/build-target.sh"
  wa_build_hold_write "$TARGET_DIR" "publish-node-binaries" >/dev/null 2>&1 || true
  trap 'wa_build_hold_clear "$TARGET_DIR"' EXIT
fi

# The channel's published targets, and a landing publishes BOTH of them in one run: `work` is x86_64 Linux
# and compiles every update on 2 cores otherwise (measured 2026-11-11: ~100 s incremental, 19 min bootstrap).
# `wa_node_target_triple` (scripts/lib/node-binaries.sh) maps a node's uname to exactly one of these, and a
# deploy that finds no row for its triple falls back to building - the cost this pair exists to remove.
# ONE BUILD PER ARCHITECTURE (04/12): the node release is the static musl build the public channel ships too
# (scripts/release-linux.sh --binaries packages these files), so a release compiles each architecture once.
# Measured 04/12 on the same rows: musl and glibc binaries within 1% (land-until 13.0 s both, codemode-pending
# 23.3 s both). A static binary runs on glibc and musl hosts alike, so one row per architecture serves every node.
DEFAULT_RELEASE_TARGETS=" aarch64-unknown-linux-musl x86_64-unknown-linux-musl"
[ -n "$TARGETS" ] || TARGETS="$DEFAULT_RELEASE_TARGETS"
TARGETS="${TARGETS# }"
# The tag suffix carries the glibc floor: `<triple>.2.31` is cargo-zigbuild's spelling, and the plain
# triple is what the manifest rows and the node's own detection use.
ZIG_TARGETS=""
ZIG_TARGET_ARGS=()
MANIFEST_TRIPLES=""
for target in $TARGETS; do
  case "$target" in
    aarch64-unknown-linux-gnu|x86_64-unknown-linux-gnu|aarch64-unknown-linux-musl|x86_64-unknown-linux-musl) ;;
    *) fail "target_unsupported: $target (aarch64|x86_64-unknown-linux-gnu|musl)" ;;
  esac
  case "$target" in
    *-musl) zig_target="$target" ;;
    *) zig_target="$target.$GLIBC_FLOOR" ;;
  esac
  ZIG_TARGETS="$ZIG_TARGETS $zig_target"
  ZIG_TARGET_ARGS+=(--target "$zig_target")
  MANIFEST_TRIPLES="$MANIFEST_TRIPLES $target"
done
ZIG_TARGETS="${ZIG_TARGETS# }"
[ -n "$ZIG_TARGETS" ] || fail target_value_required
MANIFEST_TRIPLES="${MANIFEST_TRIPLES# }"
# THE FLOOR A MANIFEST CLAIMS IS THE FLOOR ITS BYTES HAVE (04/12, after "one build per architecture"). A static
# musl binary needs no glibc at all, so a release made only of musl targets says `glibc_floor=none`. It used to
# say 2.31 - the pin of a gnu build that was never made - and a reader of that line was told a requirement the
# bytes do not have. A release with any gnu target keeps the pin: that is what its gnu binaries were linked for,
# and what the read-back below holds them to. FLOOR_WORDS is the same fact for the lines a person reads.
MANIFEST_FLOOR=none
FLOOR_WORDS="static musl, no glibc floor"
for target in $MANIFEST_TRIPLES; do
  case "$target" in *-gnu) MANIFEST_FLOOR="$GLIBC_FLOOR"; FLOOR_WORDS="glibc <= $GLIBC_FLOOR" ;; esac
done

HEAD_SHA="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)" || fail "not_a_checkout: $ROOT"
COMMIT="${COMMIT:-$HEAD_SHA}"
COMMIT="$(git -C "$ROOT" rev-parse --verify -q "$COMMIT^{commit}" 2>/dev/null)" || fail "commit_unknown: ${COMMIT:-$HEAD_SHA}"
if [ -z "$FROM" ]; then
  [ "$COMMIT" = "$HEAD_SHA" ] || fail "commit_not_checked_out: build from a checkout of $COMMIT (HEAD is $HEAD_SHA)"
  [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ] || fail 'source_dirty: commit or stash before publishing a build'
fi

# ---- what may be published: a SHARED commit ------------------------------------------------------
#
# MEASURED 18/11. A node ran a binary built from 8 commits that were on no landed branch. It had been shipped
# by a helper that fetched a ref into a DETACHED HEAD and published the build; the artifact then looked exactly
# like a landed one, and the next ordinary deploy of main removed the features it carried. Nothing in the
# publishing path had ever asked whether the commit it built was one anybody else could see.
#
# The rule is the cheap one that would have caught it: the commit must be reachable from a branch on the
# INCOMING repository. A detached HEAD is not refused as such (a `fetch` into FETCH_HEAD is one, and it is how
# a publisher with no checkout works) - but the commit it points at must be on a pushed branch, so an
# unreviewed local build cannot be published at all.
#
# AND THE QUESTION IS ASKED OF THE REMOTE, NOT OF THIS CLONE. This check used to be
# `git for-each-ref --contains ... refs/remotes/`, which accepts any local remote-tracking ref: one left
# behind by a fetch, one naming a branch the remote has since deleted, one created by hand. scripts/lib/
# shared-commit.sh asks `git ls-remote` instead and answers shared (0), not shared (1) or cannot tell (2); both
# of the last two refuse here.
#
# ALLOW_UNPUSHED_COMMIT=1 exists for a development artifact that is installed nowhere. It is named here, it is
# printed when it is used, and the manifest records it as unpushed=yes so a node can refuse it by reading.
#
# AND IT CARRIES A REASON. Every other override in this tree is "--force --reason": an override nobody can read
# later is not a decision anyone can review, and this one ships an artifact no landed branch can reproduce. So
# ALLOW_UNPUSHED_COMMIT=1 without ALLOW_UNPUSHED_REASON=<text> is refused by name, and the reason is written into
# the manifest beside unpushed=yes (round-3 item 8).
# The one shared answer about "does the remote have this commit?" (scripts/lib/shared-commit.sh). Sourced from
# THIS script's own tree, not from --repo: the tree being published may be a fixture or another checkout, and a
# missing lib there would silently leave the question unasked (a "command not found" that went on to publish).
if [ "${ALLOW_UNPUSHED_COMMIT:-}" = 1 ] && [ -z "${ALLOW_UNPUSHED_REASON:-}" ]; then
  fail "override_reason_required(allow_unpushed_commit): ALLOW_UNPUSHED_COMMIT=1 publishes a commit no branch on the remote has, and an override nobody can read later is not a decision anyone can review. Say why: ALLOW_UNPUSHED_REASON=<text> (it is recorded in the manifest as unpushed_reason=, beside unpushed=yes). Nothing was published."
fi
SHARED_COMMIT_LIB=""
for shared_lib in "$(dirname "$0")/lib/shared-commit.sh" "$ROOT/scripts/lib/shared-commit.sh"; do
  [ -f "$shared_lib" ] && { SHARED_COMMIT_LIB="$shared_lib"; break; }
done
[ -n "$SHARED_COMMIT_LIB" ] || fail "shared_commit_lib_missing: scripts/lib/shared-commit.sh is not beside this script, and it is what asks the remote whether a commit may be published; nothing was published"
. "$SHARED_COMMIT_LIB"
PUSHED_BRANCHES=""
if [ "${ALLOW_UNPUSHED_COMMIT:-}" != 1 ] && [ "$LOCAL" = 1 ]; then
  # A --local artifact is a test build that can never be published (publish_local_refused below), so the
  # remote question is not asked of it - and it is said out loud rather than skipped quietly.
  say "--local: ${COMMIT:0:12} is a test artifact, so the remote reachability check is not asked (it is never published)"
  PUSHED_BRANCHES="local-only"
elif [ "${ALLOW_UNPUSHED_COMMIT:-}" != 1 ]; then
  PUSHED_BRANCHES="$(wa_commit_shared "$ROOT" "$COMMIT" origin)"
  shared_rc=$?
  case "$shared_rc" in
    0) say "commit ${COMMIT:0:12} is on a pushed branch: $(printf '%s' "$PUSHED_BRANCHES" | head -1)" ;;
    1) local_branches="$(git -C "$ROOT" for-each-ref --contains "$COMMIT" --format='%(refname:short)' refs/heads/ 2>/dev/null | head -5 | tr '\n' ' ')"
       detail=""
       [ -n "$local_branches" ] && detail=" (local branches that contain it: $local_branches)"
       fail "commit_not_on_pushed_branch: ${COMMIT:0:12} is reachable from no branch the REMOTE has ('git ls-remote --heads origin' in $ROOT)$detail. A build of a commit nobody else has cannot be published: it would carry work no landed branch contains, and the next deploy of main would silently remove it (18/11). Push the branch (git push origin <branch>), or set ALLOW_UNPUSHED_COMMIT=1 for a development artifact that is installed nowhere." ;;
    *) fail "commit_not_on_pushed_branch: could not ask the remote whether ${COMMIT:0:12} is on a branch it has (git ls-remote --heads origin failed, or this clone has not fetched a head it reported). An unanswerable question is a refusal, not a pass: an artifact that cannot be shown to be shared is the 18/11 failure. Fix the remote (git remote -v; git fetch origin), or set ALLOW_UNPUSHED_COMMIT=1 for a development artifact that is installed nowhere." ;;
  esac
  PUSHED_BRANCHES="$(printf '%s' "$PUSHED_BRANCHES" | tr ' ' '\n' | grep -v '^$' | head -5 | tr '\n' ' ')"
else
  say "ALLOW_UNPUSHED_COMMIT=1: publishing ${COMMIT:0:12} without proof that it is on a pushed branch (a development artifact; the manifest records unpushed=yes and why: ${ALLOW_UNPUSHED_REASON})"
  PUSHED_BRANCHES="unpushed"
fi
if [ -z "$(git -C "$ROOT" branch --show-current 2>/dev/null)" ]; then
  say "HEAD is detached at $(git -C "$ROOT" rev-parse --short HEAD); ${COMMIT:0:12} is being published because a pushed branch contains it"
fi
TAG="$(wa_node_release_tag "$COMMIT")" || fail "commit_invalid: $COMMIT is not a 40-hex commit id"
SHORT="${TAG#node-}"
REPO_SLUG="$(wa_node_release_repo "$ROOT")"
if [ "$LOCAL" = 0 ] && [ -z "$FROM" ]; then
  git -C "$ROOT" fetch -q origin 2>/dev/null || say 'fetch of origin failed; checking against the origin/main this clone has'
  git -C "$ROOT" merge-base --is-ancestor "$COMMIT" origin/main 2>/dev/null \
    || fail "not_on_main: $COMMIT is not on origin/main; a node installs main (--local for a test artifact)"
fi
if [ "$PUBLISH" = 1 ]; then
  # Publishing is the landing's job now, but never for a test artifact and never for a run that built
  # nothing: both would put a tag on the channel that names something no node should install.
  [ "$LOCAL" = 0 ] || fail 'publish_local_refused: --local artifacts are test builds; they are never published'
  [ "$CHECK" = 0 ] || fail 'publish_check_refused: --check builds nothing, so there is nothing to publish'
fi

# ---- the round's identity is FROZEN once: built_utc, build_seconds ----------------------------------
#
# WHY. A landing builds a release set, the SIGNING HOST signs its `SHA256SUMS`, and only then is the set
# shipped and published - and the ship step runs this script again (through
# scripts/publish-artifacts-branch.sh). Every re-run used to write the manifest with a fresh `built_utc`,
# which changed the manifest's own sha256, which changed `SHA256SUMS`, which invalidated the signature made
# over the first `SHA256SUMS`. Measured 13/11: publishing a signed release needed a hand-run "freeze the
# build and publish with --from", and the operator had to do it. The identity of a build is therefore
# recorded ONCE per (commit, target set) in `$OUT/build-stamp.txt` and reused by every later run over the
# same artifacts, so the manifest and its sums are byte-identical and a signature over them stays true.
# `--from` takes the stamp from the incoming manifest, so the BUILD host's identity travels with the bytes
# and a signing host - which has no cargo - never invents one.
BUILD_STAMP="$OUT/build-stamp.txt"
BUILT_UTC=""
STAMP_SECONDS=""
stamp_read() { # -> 0 when the stamp names THIS commit and THESE targets
  local stamp_commit stamp_targets want_targets
  [ -f "$BUILD_STAMP" ] || return 1
  stamp_commit="$(sed -n 's/^source_commit=//p' "$BUILD_STAMP" 2>/dev/null | head -1 | tr -d '[:space:]')"
  stamp_targets="$(sed -n 's/^targets=//p' "$BUILD_STAMP" 2>/dev/null | head -1 | tr -d '[:space:]')"
  want_targets="$(printf '%s' "$MANIFEST_TRIPLES" | tr -d '[:space:]')"
  [ "$stamp_commit" = "$COMMIT" ] && [ "$stamp_targets" = "$want_targets" ] || return 1
  BUILT_UTC="$(sed -n 's/^built_utc=//p' "$BUILD_STAMP" 2>/dev/null | head -1 | tr -d '[:space:]')"
  STAMP_SECONDS="$(sed -n 's/^build_seconds=//p' "$BUILD_STAMP" 2>/dev/null | head -1 | tr -d '[:space:]')"
  [ -n "$BUILT_UTC" ] || return 1
  return 0
}
stamp_write() { # <built_utc> [build_seconds]
  mkdir -p "$OUT" 2>/dev/null || return 1
  {
    printf 'source_commit=%s\n' "$COMMIT"
    printf 'targets=%s\n' "$(printf '%s' "$MANIFEST_TRIPLES" | tr -d '[:space:]')"
    printf 'built_utc=%s\n' "$1"
    printf 'build_seconds=%s\n' "${2:-}"
  } > "$BUILD_STAMP.tmp.$$" 2>/dev/null && mv -f "$BUILD_STAMP.tmp.$$" "$BUILD_STAMP" 2>/dev/null
}
if [ -z "$FROM" ] && [ "$CHECK" = 0 ]; then
  if stamp_read; then
    say "identity frozen: built_utc=$BUILT_UTC${STAMP_SECONDS:+ build_seconds=$STAMP_SECONDS} (recorded once for $SHORT in $BUILD_STAMP, so a re-run rewrites neither the manifest nor SHA256SUMS)"
  else
    BUILT_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    stamp_write "$BUILT_UTC" "" || say "warning: the build stamp $BUILD_STAMP could not be written; a re-run of this commit will rewrite built_utc and invalidate a signature made over its sums"
    say "identity recorded: built_utc=$BUILT_UTC for $SHORT (kept for every later run over these artifacts)"
  fi
fi

# ---- --ensure: is this commit already covered? ------------------------------------------------------
# A landing runs this before paying for a build. The question is not "does a release name this commit"
# but "does a published release have this commit's compiled inputs" - the same digest rule the deploy's
# fallback uses (scripts/lib/node-binaries.sh, wa_node_release_digest_search), so a Lua-only or docs-only
# landing answers in seconds and a rust change builds once. A matching-but-broken release is a refusal
# here exactly as it is in a deploy, never a reason to build around it.
if [ "$ENSURE" = 1 ]; then
  ensure_cache="$OUT/cache"
  ensure_tag=""
  ensure_commit=""
  ensure_missing=""
  for triple in $MANIFEST_TRIPLES; do
    out="$(wa_node_release_digest_search "$ROOT" "$COMMIT" "$triple" "$ensure_cache" 2>&1)"; rc=$?
    case "$rc" in
      0)
        found_tag="$(printf '%s\n' "$out" | sed -n 's/^release_tag=//p' | head -1)"
        found_commit="$(printf '%s\n' "$out" | sed -n 's/^release_commit=//p' | head -1)"
        ensure_tag="${ensure_tag:-$found_tag}"
        ensure_commit="${ensure_commit:-$found_commit}"
        ;;
      8) ensure_missing="$ensure_missing $triple" ;;
      *) printf '%s\n' "$out" >&2; fail "ensure_refused: the release that covers $COMMIT for $triple could not be verified" "$rc" ;;
    esac
  done
  if [ -z "$ensure_missing" ]; then
    say "covered: $ensure_tag covers the binary inputs of $COMMIT for $MANIFEST_TRIPLES (source_commit $ensure_commit); nothing to build or publish"
    # ...except the components bundle, which no release of any commit covers: it is keyed by the sha256 of
    # THIS commit's components.lock. A landing that only moves the lock lands here, and it is exactly the
    # landing whose nodes could not update at all (24/11).
    if [ "$PUBLISH" = 1 ]; then
      ( components_step ) || say "components: the bundle step ended rc=$? - the node release above stands, and the lines above name why the bundle did not complete"
      publish_report
    fi
    exit 0
  fi
  say "not covered for$ensure_missing; building $MANIFEST_TRIPLES (a deploy of $COMMIT needs this release)"
fi

# ---- the code-mode assets: what makes this binary the node's binary ---------------------------------
ASSETS=""
ASSETS_WHY=""
if dir="$(wa_codemode_assets_dir "$ROOT")" && [ -f "$dir/receipt.json" ] && [ -f "$dir/quickjs.wasm" ] && [ -f "$dir/prelude.js" ]; then
  ASSETS="$dir"
else
  ASSETS_WHY="no prepared code-mode assets at $(wa_codemode_assets_dir "$ROOT") (a shipping build must embed them; run scripts/provision-codemode-assets.mjs)"
fi
CODEMODE=embedded
[ -n "$ASSETS" ] || CODEMODE=empty
if [ "$CODEMODE" = empty ] && [ "$ALLOW_EMPTY" = 0 ] && [ -z "$FROM" ]; then
  fail "codemode_assets_unprovisioned: $ASSETS_WHY; a node built this way starts every run with codemode_not_ready. Provision the pinned assets, or pass --allow-empty-codemode for a development artifact"
fi

# ---- what the pytest half prints and the deploy half reads -------------------------------------------
asset_list() {
  local triple
  for triple in $MANIFEST_TRIPLES; do
    # THE MEMBER LIST IS ONE PLACE (law 17). A member added here is published, verified, staged and installed by
    # every loop that reads WA_BUNDLE_MEMBERS, instead of a new hand-written pair in each of them.
    # the ONE list (scripts/lib/node-binaries.sh): full names, so nothing is prefixed twice
    members=""; for m in $WA_BUNDLE_MEMBERS; do members="$members $m-$triple-$SHORT"; done
    printf 'wa-%s-%s%s\n' "$triple" "$SHORT" "$members"
  done
}

if [ "$CHECK" = 1 ] && [ -z "$FROM" ]; then
  say "would build $COMMIT for: $MANIFEST_TRIPLES"
  say "with: cargo zigbuild --release --offline --locked -p wa-host -p wa-term -p wa-operations-supervisor ${ZIG_TARGET_ARGS[*]} (and wa-sentinel likewise)"
  say "zig: ${ZIG_BIN:-none found (a build would refuse with zig_missing; pass WA_ZIG or install pip ziglang)}"
  [ -n "$ZIG_BIN" ] && say "cargo zigbuild uses: CARGO_ZIGBUILD_ZIG_COMMAND=$CARGO_ZIGBUILD_ZIG_COMMAND"
  say "cargo target dir: $TARGET_DIR (one directory for wa-host and wa-sentinel; --target-dir overrides)"
  say "code-mode assets: $CODEMODE${ASSETS:+ ($ASSETS)}${ASSETS_WHY:+ - $ASSETS_WHY}"
  say "compiled inputs: $(wa_compiled_inputs_digest "$ROOT" "$COMMIT" 2>&1) (a later commit with this digest installs this release)"
  say "lua inputs: $(wa_lua_tree_digest "$ROOT" "$COMMIT" 2>&1) (the Lua tree this binary EMBEDS: a tree-less node runs it, so a cover must match it)"
  say "release tag: $TAG   (repo $REPO_SLUG)${LOCAL:+ [--local: not publishable]}"
  say "would write $OUT/node-$SHORT.manifest and: $(asset_list)"
  say "would print (not run) the gh release command; nothing was built"
  exit 0
fi

mkdir -p "$OUT" || fail "bundle_unwritable: $OUT"
# The font rides beside the binaries: one page of glyphs, the same bytes the tree commits, in this release's
# assets and in its signed SHA256SUMS (see asset_list).
cp "$ROOT/assets/fonts/waIcons-Regular.ttf" "$OUT/waIcons-Regular.ttf" \
  || fail "font_missing: $ROOT/assets/fonts/waIcons-Regular.ttf" 2
# THE RELEASE CARRIES ITS OWN INSTALLER (13/12). A tree-less node runs scripts/release-install.sh to install a release,
# and it used to run the copy its LAST install left - so an installer fix could never reach a node whose old
# installer refused the update that carried the fix (nextcloud: a 21/11 installer asked for a -gnu row that no release
# publishes since 04/12). The kit is THIS COMMIT's installer files (git archive of $COMMIT, never the working copy),
# packed reproducibly (wa_node_installer_pack) so a re-run writes the same bytes and a signature over the sums stays
# true; it is listed in the signed SHA256SUMS below, and release-install.sh hands the install to it.
KIT_ASSET="$(wa_node_installer_asset "$COMMIT")" || fail "installer_kit_name: no asset name for $COMMIT" 2
git -C "$ROOT" cat-file -e "$COMMIT^{commit}" 2>/dev/null \
  || fail "installer_kit_failed: $COMMIT is not a commit in $ROOT, so its installer files cannot be read" 2
# A COMMIT WITHOUT AN INSTALLER SHIPS NO KIT (measured 13/12, land-signing red on 03f085228): a set built elsewhere from
# a tree that has no scripts/release-install.sh - a commit cut before the installer existed, or a fixture tree - was
# refused installer_kit_failed, so the artifacts step stopped accepting sets it had always accepted. Such a release is
# installed by the installer a node already has (release-install.sh says so when the signed sums name no kit), so it
# is published without one, by name. A tree that HAS the installer and cannot be packed still fails below.
if ! git -C "$ROOT" cat-file -e "$COMMIT:scripts/release-install.sh" 2>/dev/null; then
  say "installer_kit_absent: ${COMMIT:0:12} has no scripts/release-install.sh, so this release carries no installer of its own and its SHA256SUMS name none (a node installs it with the installer it already has)"
  KIT_ASSET=""
fi
if [ -n "$KIT_ASSET" ]; then
KIT_SRC="$(mktemp -d "${TMPDIR:-/tmp}/wa-installer-kit.XXXXXX")" || fail "installer_kit_unwritable: no scratch directory for the installer kit" 2
# shellcheck disable=SC2086
if git -C "$ROOT" archive --format=tar "$COMMIT" -- $WA_NODE_INSTALLER_FILES 2>"$KIT_SRC.err" | tar -x -C "$KIT_SRC" 2>>"$KIT_SRC.err" \
   && wa_node_installer_pack "$KIT_SRC" "$OUT/.$KIT_ASSET.$$" 2>>"$KIT_SRC.err" \
   && mv -f "$OUT/.$KIT_ASSET.$$" "$OUT/$KIT_ASSET"; then
  say "installer kit: $OUT/$KIT_ASSET (the installer files of ${COMMIT:0:12}, handed every install of this release)"
else
  fail "installer_kit_failed: the installer files of $COMMIT ($WA_NODE_INSTALLER_FILES) could not be packed into $KIT_ASSET: $(tr '\n' ' ' < "$KIT_SRC.err" 2>/dev/null)- a release without its own installer is installed by whatever installer a node last received, the defect this kit exists to end" 2
fi
rm -rf "$KIT_SRC" "$KIT_SRC.err" "$OUT/.$KIT_ASSET.$$" 2>/dev/null
fi

PARTS_ASSET=""
if [ -n "$KIT_ASSET" ] || git -C "$ROOT" cat-file -e "$COMMIT:scripts/deploy-shipped.json" 2>/dev/null; then
  PARTS_ASSET="release-parts-$SHORT.tar"
  wa_node_parts_pack "$ROOT" "$COMMIT" "$OUT/.$PARTS_ASSET.$$" || fail "release_parts_incomplete: cannot pack the declared parts of $COMMIT" 2
  if [ -n "$FROM" ] && [ -f "$FROM/$PARTS_ASSET" ] && ! cmp -s "$FROM/$PARTS_ASSET" "$OUT/.$PARTS_ASSET.$$"; then
    fail "release_parts_mismatch: $FROM/$PARTS_ASSET differs from $COMMIT" 2
  fi
  mv -f "$OUT/.$PARTS_ASSET.$$" "$OUT/$PARTS_ASSET" || fail "release_parts_unwritable: $OUT/$PARTS_ASSET" 2
fi

# ---- the artifact set, from a build here or from --from --------------------------------------------
emit_manifest() { # <out dir> -> manifest path, after every member is checked
  local dir="$1" triple manifest tmp digest lua_digest
  manifest="$dir/node-$SHORT.manifest"
  tmp="$dir/.node-$SHORT.manifest.$$"
  # The compiled-inputs digest is a fact about the COMMIT, not about this machine's build, so it is read
  # out of the commit's tree here and refused by name when it cannot be: a release with no digest is a
  # release a docs-only descendant cannot use, which is the whole reason the row exists.
  digest="$(wa_compiled_inputs_digest "$ROOT" "$COMMIT")" || fail "compiled_inputs_unavailable: cannot digest the compiled inputs of $COMMIT" 2
  [ -n "$digest" ] || fail "compiled_inputs_unavailable: no sha256 tool for the compiled-inputs digest" 7
  # A release with no lua_inputs row cannot serve a cover on a tree-less node, so it is refused HERE rather
  # than discovered there: the row is a fact about $COMMIT that its tree answers, exactly like the digest above.
  binary_digest="$(wa_binary_inputs_digest "$ROOT" "$COMMIT")" || fail "binary_inputs_unavailable: cannot digest what the binary of $COMMIT would consume" 2
  [ -n "$binary_digest" ] || fail "binary_inputs_unavailable: no sha256 tool for the binary-inputs digest" 7
  lua_digest="$(wa_lua_tree_digest "$ROOT" "$COMMIT")" || fail "lua_inputs_unavailable: cannot digest the Lua tree the binary of $COMMIT embeds" 2
  [ -n "$lua_digest" ] || fail "lua_inputs_unavailable: no sha256 tool for the Lua-tree digest" 7
  {
    echo 'schema=wasm-agent-node-binaries/1'
    echo "source_commit=$COMMIT"
    echo "source_tree=$(git -C "$ROOT" rev-parse "$COMMIT^{tree}" 2>/dev/null || echo unknown)"
    # Where this commit lives, so a node can tell a landed build from a development one with no checkout: the
    # branches THE REMOTE reported as containing it (scripts/lib/shared-commit.sh asked git ls-remote; a local
    # refs/remotes/* ref is a memory of a fetch, not an answer from the repository that holds the artifact).
    echo "pushed_branches=$PUSHED_BRANCHES"
    echo "unpushed=${ALLOW_UNPUSHED_COMMIT:+yes}"
    [ -n "${ALLOW_UNPUSHED_REASON:-}" ] && echo "unpushed_reason=${ALLOW_UNPUSHED_REASON}"
    echo "compiled_inputs=$digest"
    echo "lua_inputs=$lua_digest"
    # THE ONE KEY THIS RELEASE IS JUDGED BY (2026-12-03): the compiled inputs AND the files the binary
    # EMBEDS (lua/ and the AGENTS notes). A cover, a skip and an update compare THIS row; the two above
    # stay because they name the halves (a tree-less door and lua/core/land.lua read lua_inputs=).
    echo "binary_inputs=$binary_digest"
    echo "rustc_version=$(rustc --version 2>/dev/null | sed 's/^rustc //')"
    echo "zig_version=$(zig version 2>/dev/null || echo unknown)"
    [ -n "${BUILD_SECONDS:-}" ] && echo "build_seconds=$BUILD_SECONDS"
    echo "glibc_floor=$MANIFEST_FLOOR"
    echo "codemode=$CODEMODE"
    # The frozen identity, never `date` at the moment of writing: see the stamp block above. The fallback
    # only fires on a run that could not write its stamp, and it says so there.
    echo "built_utc=${BUILT_UTC:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
    # THE HEADER NAMES EVERY COLUMN THE ROWS WRITE (measured 01/12, the v0.1.3 cut's ship): the supervisor's pair was
    # written into each row with no name here, and publish-artifacts-branch.sh finds a member's columns BY NAME -
    # manifest_incomplete: the row for aarch64-unknown-linux-gnu names no wa-operations-supervisor_sha256/_bytes column.
    echo '# target wa_sha256 wa_bytes wa-sentinel_sha256 wa-sentinel_bytes wa-term_sha256 wa-term_bytes wa-operations-supervisor_sha256 wa-operations-supervisor_bytes'
    for triple in $MANIFEST_TRIPLES; do
      local wa="$dir/wa-$triple-$SHORT" sentinel="$dir/wa-sentinel-$triple-$SHORT" program="$dir/wa-term-$triple-$SHORT"
      local supervisor="$dir/wa-operations-supervisor-$triple-$SHORT"
      [ -f "$wa" ] || fail "binary_missing: $wa" 2
      [ -f "$sentinel" ] || fail "binary_missing: $sentinel" 2
      [ -f "$program" ] || fail "binary_missing: $program" 2
      # A BUNDLE WITHOUT THE SUPERVISOR IS REFUSED HERE (P0, 27/11): since 03579b19 `wa` needs its sibling and
      # nothing shipped it, so every node installing such a build lost every command. Refusing at PUBLISH is the
      # only place that stops one existing.
      [ -f "$supervisor" ] || fail "binary_missing: $supervisor (wa-operations-supervisor: a node that installs without it loses every bash/operations call)" 2
      # THE SUPERVISOR IS TWO TRAILING COLUMNS, NEVER INSERTED: a reader that predates them still parses the first seven
      # fields, which is how wa-term became a column and how this stays a format old nodes can read.
      printf '%s %s %s %s %s %s %s %s %s\n' "$triple" \
        "$(wa_node_sha256 "$wa")" "$(wc -c < "$wa" | tr -d '[:space:]')" \
        "$(wa_node_sha256 "$sentinel")" "$(wc -c < "$sentinel" | tr -d '[:space:]')" \
        "$(wa_node_sha256 "$program")" "$(wc -c < "$program" | tr -d '[:space:]')" \
        "$(wa_node_sha256 "$supervisor")" "$(wc -c < "$supervisor" | tr -d '[:space:]')"
    done
  } > "$tmp" || fail "manifest_unwritable: $tmp"
  mv -f "$tmp" "$manifest" || fail "manifest_unwritable: $manifest"
  printf '%s\n' "$manifest"
}

if [ -n "$FROM" ]; then
  # Verify what another machine built, before anything is printed for upload: the manifest it wrote must
  # be this commit's, and every binary must be the one its own manifest pins.
  [ -f "$FROM/node-$SHORT.manifest" ] || fail "manifest_missing: $FROM/node-$SHORT.manifest (--from needs the manifest the build wrote)" 2
  if [ "$(wa_node_manifest_value "$FROM/node-$SHORT.manifest" source_commit)" != "$COMMIT" ]; then
    fail "manifest_commit_mismatch: $FROM names source_commit=$(wa_node_manifest_value "$FROM/node-$SHORT.manifest" source_commit), asked for $COMMIT" 2
  fi
  # With --from the artifact's own manifest is the truth about code mode, not this host's asset directory:
  # the machine that built it is the one that had to embed them.
  CODEMODE="$(wa_node_manifest_value "$FROM/node-$SHORT.manifest" codemode)"
  [ -n "$CODEMODE" ] || CODEMODE=unknown
  if [ "$CODEMODE" != embedded ] && [ "$ALLOW_EMPTY" = 0 ]; then
    fail "codemode_assets_absent: $FROM's manifest records codemode=$CODEMODE; a node built this way starts every run with codemode_not_ready (--allow-empty-codemode to publish it anyway)" 2
  fi
  cp -f "$FROM/node-$SHORT.manifest" "$OUT/.node-$SHORT.manifest.$$" && mv -f "$OUT/.node-$SHORT.manifest.$$" "$OUT/node-$SHORT.manifest" \
    || fail "bundle_unwritable: $OUT" 2
  # The compiled-inputs row is a fact about $COMMIT, so it is RECOMPUTED here rather than trusted: the
  # machine that built the artifact had the same commit, so the answer must be the same, and a manifest
  # that disagrees is refused - a release whose digest is another tree's would be installed by every
  # docs-only descendant of a commit it is not the build of. An artifact published before this row
  # existed is given one here; nothing else about it changes.
  DIGEST="$(wa_compiled_inputs_digest "$ROOT" "$COMMIT")" || fail "compiled_inputs_unavailable: cannot digest the compiled inputs of $COMMIT" 2
  INCOMING="$(wa_node_manifest_value "$OUT/node-$SHORT.manifest" compiled_inputs)"
  if [ -n "$INCOMING" ] && [ "$INCOMING" != "$DIGEST" ]; then
    fail "compiled_inputs_mismatch: $FROM's manifest records compiled_inputs=$INCOMING and $COMMIT's tree is $DIGEST, so that manifest is not this commit's" 5
  fi
  # The Lua row is recomputed for the same reason, and it is the row a TREE-LESS node is judged by: a
  # manifest naming another Lua tree than $COMMIT's is a build of another PROGRAM, whatever its compiled
  # inputs hash to (25/11: node-3589b5ca9690 carried node-a1857d15887c's bytes because the digests were equal).
  LUA_DIGEST="$(wa_lua_tree_digest "$ROOT" "$COMMIT")" || fail "lua_inputs_unavailable: cannot digest the Lua tree the binary of $COMMIT embeds" 2
  [ -n "$LUA_DIGEST" ] || fail "lua_inputs_unavailable: no sha256 tool for the Lua-tree digest" 7
  LUA_INCOMING="$(wa_node_manifest_value "$OUT/node-$SHORT.manifest" lua_inputs)"
  if [ -n "$LUA_INCOMING" ] && [ "$LUA_INCOMING" != "$LUA_DIGEST" ]; then
    fail "lua_inputs_mismatch: $FROM's manifest records lua_inputs=$LUA_INCOMING and $COMMIT's Lua tree is $LUA_DIGEST, so those bytes embed another program than this commit's" 5
  fi
  # The identity travels with the bytes, and it is never re-invented here: `--from` runs on a host that may
  # not be able to build, and a fresh built_utc is exactly what invalidates the signature made over the sums
  # the signing host saw.
  FROM_UTC="$(wa_node_manifest_value "$OUT/node-$SHORT.manifest" built_utc)"
  FROM_SECONDS="$(wa_node_manifest_value "$OUT/node-$SHORT.manifest" build_seconds)"
  if [ -n "$FROM_UTC" ]; then
    BUILT_UTC="$FROM_UTC"; STAMP_SECONDS="$FROM_SECONDS"
    stamp_write "$FROM_UTC" "$FROM_SECONDS" || say "warning: the build stamp $BUILD_STAMP could not be written"
    say "identity taken from $FROM: built_utc=$FROM_UTC${FROM_SECONDS:+ build_seconds=$FROM_SECONDS}"
  fi
  if [ "$INCOMING" = "$DIGEST" ] && [ "$LUA_INCOMING" = "$LUA_DIGEST" ]; then
    # Already this commit's: NOT rewritten. A manifest rewritten byte-for-byte is still a different file to
    # anything that hashed it (mtime, inode, a concurrent reader), and the sums that name it must stay
    # exactly the bytes the signing host signed.
    say "manifest kept byte-for-byte (compiled_inputs=$DIGEST, lua_inputs=$LUA_DIGEST already recorded)"
  else
    awk -v d="$DIGEST" -v l="$LUA_DIGEST" '
      /^compiled_inputs=/ {next}
      /^lua_inputs=/ {next}
      {print}
      /^source_tree=/ {print "compiled_inputs=" d; print "lua_inputs=" l; done = 1}
      END {if (!done) {print "compiled_inputs=" d; print "lua_inputs=" l}}
    ' "$OUT/node-$SHORT.manifest" > "$OUT/.node-$SHORT.manifest.$$.tmp" \
      && mv -f "$OUT/.node-$SHORT.manifest.$$.tmp" "$OUT/node-$SHORT.manifest" \
      || fail "manifest_unwritable: $OUT/node-$SHORT.manifest" 2
  fi
  # THE ONE MEMBER LIST (law 17), not a hand-written trio: this loop named wa-, wa-sentinel- and wa-term- and
  # left the supervisor behind, so a --from publish of a COMPLETE set could never succeed - the bundle step
  # below requires wa-operations-supervisor and refused the copy this loop had just skipped (measured: a set
  # with all four members in --from gave binary_missing for the supervisor in the bundle, exit 2).
  while read -r line; do
    for name in $line; do
      [ -f "$FROM/$name" ] || fail "binary_missing: $FROM/$name" 2
      cp -f "$FROM/$name" "$OUT/.$name.$$" && mv -f "$OUT/.$name.$$" "$OUT/$name" || fail "bundle_unwritable: $OUT/$name" 2
    done
  done <<< "$(asset_list)"
  # The manifest travels with the binaries, so the pin checked below is the pin that ships.
  for triple in $MANIFEST_TRIPLES; do
    pin="$(wa_node_manifest_pin "$OUT/node-$SHORT.manifest" "$triple")" || fail "manifest_incomplete: no row for $triple" 2
    set -- $pin
    # THE PROGRAM IS VERIFIED TOO (wa-term-own-program): a release whose node is pinned and whose
    # program is not is exactly the install this whole change exists to prevent, and it would be
    # refused on every node instead of here.
    [ "$#" -ge 4 ] || fail "manifest_incomplete: no row for $triple" 2
    if ! term_pin="$(wa_node_manifest_program "$OUT/node-$SHORT.manifest" "$triple")"; then
      fail "manifest_incomplete: the row for $triple does not pin wa-term - this release would install a node that cannot draw a prompt; republish with this script" 2
    fi
    set -- "$1" "$2" "$3" "$4" "${term_pin% *}" "${term_pin#* }"
    for pair in "wa-$triple-$SHORT:$1:$2" "wa-sentinel-$triple-$SHORT:$3:$4" "wa-term-$triple-$SHORT:$5:$6"; do
      name="${pair%%:*}"; rest="${pair#*:}"; want_sha="${rest%%:*}"; want_bytes="${rest##*:}"
      actual="$(wa_node_sha256 "$OUT/$name")" || fail 'sha256_tool_missing: no sha256sum or shasum' 7
      [ "$actual" = "$want_sha" ] || fail "artifact_not_pinned: $name is $actual, the manifest pins $want_sha" 5
      [ "$(wc -c < "$OUT/$name" | tr -d '[:space:]')" = "$want_bytes" ] || fail "artifact_not_pinned: $name is not $want_bytes bytes" 6
    done
  done
  ANCESTRY_FLOOR="$(wa_ancestry_window_floor "$ROOT" "$COMMIT" 2>/dev/null)"
  [ -n "$ANCESTRY_FLOOR" ] || fail "ancestry_window_unknown: this checkout cannot name the release below $COMMIT, so the artifacts in $FROM cannot be shown to contain it"
  say "ancestry window floor: $ANCESTRY_FLOOR (the oldest commit these artifacts must be able to contain)"
  say "verified $FROM against its own manifest (source_commit $COMMIT, compiled_inputs $DIGEST)"
else
  # ---- build ---------------------------------------------------------------------------------------
  command -v cargo >/dev/null 2>&1 || fail 'cargo_missing: the build half needs cargo'
  command -v cargo-zigbuild >/dev/null 2>&1 || fail 'cargo_zigbuild_missing: cargo install cargo-zigbuild (and put zig on PATH: pip install ziglang)'
  [ -n "$ZIG_BIN" ] || fail 'zig_missing: no zig was found in WA_ZIG, WA_BUILD_ZIG or the build record (<home>/.wasm-agent/build.env), on PATH, in the pip package `ziglang`, in ~/.local/bin or in build/zig; install it (pip install ziglang) or name it with WA_ZIG=/path/to/zig'
  # Windows spawns a `zig cc` process per C file, and 16 at once runs the desktop heap out: measured on
  # wasm_the_first, `cargo zigbuild` at the default 16 jobs failed with `Not enough quota is available to
  # process this command. (os error 1816)` inside cc-rs, on zstd/lua, not on anything this tree wrote.
  # 6 jobs built the same target in 4m44s. Unix hosts keep cargo's own default.
  if [ -z "${CARGO_BUILD_JOBS:-}" ] && command -v cygpath >/dev/null 2>&1; then
    export CARGO_BUILD_JOBS=6
    say "CARGO_BUILD_JOBS=6 (a Windows host runs out of desktop heap above that: os error 1816)"
  fi
  # ---- the ancestry window must reach the previous release ----------------------------------------
  #
  # A node's install guard asks the CANDIDATE "do you contain what is running?" (wa --contains). The
  # binary answers from the ancestor list build.rs embedded, which is 'git rev-list HEAD' at build time -
  # so a build from a SHALLOW clone carries only what is above the cut, and every node updating from the
  # previous release asks about a commit below it and is refused with 'unknown'. MEASURED 21/11: the
  # release of bfad4f8f refused 7ddbfa98, a commit 42 back, and a hand override was the only way through.
  #
  # So the window is a property of the ARTIFACT, and it is decided here, before the build: the checkout
  # must carry history back to the previous release tag. A shallow one is deepened ONCE and asked again;
  # one that still cannot answer is refused by name rather than published with a window nobody checked.
  WINDOW_FLOOR="$(wa_ancestry_window_floor "$ROOT" "$COMMIT" 2>/dev/null)" || WINDOW_FLOOR=""
  if [ -z "$WINDOW_FLOOR" ]; then
    say "this clone cannot say where the ancestry window should begin ($(wa_ancestry_window_floor "$ROOT" "$COMMIT" 2>&1 >/dev/null | head -1)); deepening it once (git fetch --unshallow --tags origin)"
    wa_ancestry_deepen "$ROOT" || fail "ancestry_window_unknown: $(wa_ancestry_window_floor "$ROOT" "$COMMIT" 2>&1 >/dev/null | head -1). A release built from this checkout would carry a window that stops at the cut, so a node updating from an older release would be refused with 'the target binary cannot answer whether it contains <commit>'. Deepen the checkout (git fetch --unshallow --tags origin), or build from a full clone"
    WINDOW_FLOOR="$(wa_ancestry_window_floor "$ROOT" "$COMMIT" 2>/dev/null)" || WINDOW_FLOOR=""
    [ -n "$WINDOW_FLOOR" ] || fail "ancestry_window_unknown: after deepening, this clone still cannot name the previous release below $COMMIT"
  fi
  say "ancestry window floor: $WINDOW_FLOOR (the oldest commit this build must be able to contain)"
  # The verify loop below is ONE loop for both halves, so the floor it reads must be set by both: the build
  # half computes it here, and the --from half does it just before that loop. (It used to read the
  # build-only WINDOW_FLOOR, so a --from publish died with "WINDOW_FLOOR: unbound variable" under set -u -
  # measured 21/11 on land250's ship step, after every artifact had already been verified.)
  ANCESTRY_FLOOR="$WINDOW_FLOOR"
  say "building $COMMIT for $MANIFEST_TRIPLES ($FLOOR_WORDS, code-mode $CODEMODE${ASSETS:+ from $ASSETS})"
  BUILD_SECONDS=""
  build_started=$(date +%s)
  # The pin this build claims must be the pin it produces: the target's own glibc floor is read back
  # from the bytes below, so a `--glibc` this toolchain cannot honour is a refusal, not a quiet lie.
  export WA_CODEMODE_BUILD_ASSETS="${ASSETS:-}"
  [ -n "$ASSETS" ] || unset WA_CODEMODE_BUILD_ASSETS
  [ -n "$ASSETS" ] || export WA_CODEMODE_ALLOW_EMPTY=1
  WA_BUILD_SOURCE_COMMIT="$COMMIT" WA_BUILD_SOURCE_TREE="$(git -C "$ROOT" rev-parse "$COMMIT^{tree}")"
  export WA_BUILD_SOURCE_COMMIT WA_BUILD_SOURCE_TREE
  wa_musl_linkers || fail 'musl_linker_setup_failed'
  # One Cargo scheduler per workspace: repeated --target lets the two architectures
  # overlap under the same job limit. Separate concurrent commands would contend
  # for the warm target directory's lock. Copy no binaries until both builds succeed.
  ( cd "$ROOT/rust" && cargo zigbuild --release --offline --locked -p wa-host -p wa-term -p wa-operations-supervisor "${ZIG_TARGET_ARGS[@]}" ) > "$OUT/build-wa.log" 2>&1 \
    || { tail -20 "$OUT/build-wa.log" >&2; fail "build_failed: wa for $ZIG_TARGETS (log $OUT/build-wa.log)" 8; }
  ( cd "$ROOT/rust" && cargo zigbuild --release --offline --locked --manifest-path wa-sentinel/Cargo.toml "${ZIG_TARGET_ARGS[@]}" ) > "$OUT/build-sentinel.log" 2>&1 \
    || { tail -20 "$OUT/build-sentinel.log" >&2; fail "build_failed: wa-sentinel for $ZIG_TARGETS (log $OUT/build-sentinel.log)" 8; }
  for zig_target in $ZIG_TARGETS; do
    triple="${zig_target%%.2.*}"
    target_dir="$TARGET_DIR"
    wa_bin="$target_dir/$zig_target/release/wa"
    sentinel_bin="$target_dir/$zig_target/release/wa-sentinel"
    # cargo names the directory after the triple WITHOUT the glibc suffix.
    [ -f "$wa_bin" ] || wa_bin="$target_dir/$triple/release/wa"
    [ -f "$sentinel_bin" ] || sentinel_bin="$target_dir/$triple/release/wa-sentinel"
    [ -f "$wa_bin" ] || fail "binary_missing: no built wa for $zig_target under $target_dir" 8
    [ -f "$sentinel_bin" ] || fail "binary_missing: no built wa-sentinel for $zig_target under $target_dir" 8
# THE PROGRAM THAT DRAWS THE TERMINAL ships in the same payload (wa-term-own-program): a node
# installed without it starts and cannot open a prompt, which is why this work was once reverted.
    term_bin="$target_dir/$zig_target/release/wa-term"
    [ -f "$term_bin" ] || term_bin="$target_dir/$triple/release/wa-term"
    [ -f "$term_bin" ] || fail "binary_missing: no built wa-term for $zig_target under $target_dir" 8
    # AND THE SUPERVISOR `wa` RUNS FOR EVERY BASH/OPERATIONS CALL (P0, 27/11). It is built above (the zigbuild line names
    # its crate) and the manifest demands it - but the copy into out/ still took only three binaries, so a publish that
    # built for 170 s per target died on the asset it never placed: `binary_missing: .../out/wa-operations-supervisor-...`.
    supervisor_bin="$target_dir/$zig_target/release/wa-operations-supervisor"
    [ -f "$supervisor_bin" ] || supervisor_bin="$target_dir/$triple/release/wa-operations-supervisor"
    [ -f "$supervisor_bin" ] || fail "binary_missing: no built wa-operations-supervisor for $zig_target under $target_dir" 8
# NEVER PUBLISH A BINARY THAT NAMES ANOTHER COMMIT (D-35, measured 07/12): the release for ec9bbd05a5e5 uploaded the
# binary built at 45738c11c60d - cargo had nothing new to compile, so the file in the target directory still carried the
# older commit - published under the new name. The installer refused it ('parts_other_commit'), correctly: a release that
# cannot be installed is worse than one never cut. The check is made HERE, before anything is uploaded, and it asks the
# binary itself (wa_build_info runs --build-info). A CROSS build cannot run on this host, so for it the check is SAID,
# not silently skipped: the line below prints 'unchecked' and the manifest still carries the source it was asked for.
host_triple=$( . "$ROOT/scripts/lib/node-binaries.sh" 2>/dev/null; command -v wa_node_target_triple >/dev/null && wa_node_target_triple || true )
if [ "$triple" = "$host_triple" ]; then
  . "$ROOT/scripts/lib/install-record.sh" 2>/dev/null || true
  named=$(wa_build_info "$wa_bin" 2>/dev/null | sed -n 's/^commit=//p' | head -1 | tr -d '[:space:]')
  # AND THE STAMP A PERSON READS (measured: the same file answered build-info with the right commit and --version with
  # the previous one). A version string that names another commit is the one an operator will quote in a report.
  # --version consults installed.txt in WA_INSTALL_DIR or the builder's ~/.local/bin. A previous
  # installation is not evidence about a newly built executable. Ask for its bare stamp; never
  # supply the expected commit to the probe or change the independent --build-info check.
  stamp_dir=$(mktemp -d "${TMPDIR:-/tmp}/wa-publish-stamp.XXXXXXXX") || fail "stamp_dir_unavailable: $triple" 8
  said=$(WA_INSTALL_DIR="$stamp_dir" "$wa_bin" --version 2>/dev/null | head -1)
  rmdir "$stamp_dir" || fail "stamp_dir_cleanup_failed: $triple" 8
  case "$said" in *"$SHORT"*|"" ) : ;; *) fail "artifact_names_other_commit: the $triple wa binary answers --version with '$said', and this release is $SHORT. Nothing was published" 8 ;; esac
  case "$named" in "$TAG"|"$SHORT"|"$SHORT"*) : ;; '')
    say "artifact check UNCHECKED for $triple: the binary cannot name itself (build-info gave nothing)" ;;
  *) fail "artifact_names_other_commit: the $triple wa binary names ${named:0:12}, and this release is $SHORT (cargo reused a warm build, so the artifact was not rebuilt for this commit). Nothing was published" 8 ;;
  esac
else
  say "artifact check UNCHECKED for $triple: a cross build cannot run on this host ($host_triple)"
fi
    cp -f "$wa_bin" "$OUT/.wa-$triple-$SHORT.$$" && mv -f "$OUT/.wa-$triple-$SHORT.$$" "$OUT/wa-$triple-$SHORT" || fail "bundle_unwritable: $OUT" 2
    cp -f "$sentinel_bin" "$OUT/.wa-sentinel-$triple-$SHORT.$$" && mv -f "$OUT/.wa-sentinel-$triple-$SHORT.$$" "$OUT/wa-sentinel-$triple-$SHORT" || fail "bundle_unwritable: $OUT" 2
    cp -f "$term_bin" "$OUT/.wa-term-$triple-$SHORT.$$" && mv -f "$OUT/.wa-term-$triple-$SHORT.$$" "$OUT/wa-term-$triple-$SHORT" || fail "bundle_unwritable: $OUT" 2
    cp -f "$supervisor_bin" "$OUT/.wa-operations-supervisor-$triple-$SHORT.$$" \
      && mv -f "$OUT/.wa-operations-supervisor-$triple-$SHORT.$$" "$OUT/wa-operations-supervisor-$triple-$SHORT" \
      || fail "bundle_unwritable: $OUT" 2
    chmod +x "$OUT/wa-$triple-$SHORT" "$OUT/wa-sentinel-$triple-$SHORT" "$OUT/wa-term-$triple-$SHORT" \
      "$OUT/wa-operations-supervisor-$triple-$SHORT" 2>/dev/null || true
  done
  BUILD_SECONDS=$(( $(date +%s) - build_started ))
  emit_manifest "$OUT" >/dev/null || fail "manifest_unwritable: $OUT" 2
  say "total build: ${BUILD_SECONDS}s for $MANIFEST_TRIPLES"
fi

# ---- verify every member BEFORE anything is printed for upload --------------------------------------
# A bundle that is not the one its manifest pins must never reach a release: every node would then be
# asked to install bytes its own check refuses, and the failure would land on each node instead of here.
for triple in $MANIFEST_TRIPLES; do
  pin="$(wa_node_manifest_pin "$OUT/node-$SHORT.manifest" "$triple")" || fail "manifest_incomplete: no row for $triple" 2
  set -- $pin
    # THE PROGRAM IS VERIFIED TOO (wa-term-own-program): a release whose node is pinned and whose
    # program is not is exactly the install this whole change exists to prevent, and it would be
    # refused on every node instead of here.
    [ "$#" -ge 4 ] || fail "manifest_incomplete: no row for $triple" 2
    if ! term_pin="$(wa_node_manifest_program "$OUT/node-$SHORT.manifest" "$triple")"; then
      fail "manifest_incomplete: the row for $triple does not pin wa-term - this release would install a node that cannot draw a prompt; republish with this script" 2
    fi
    set -- "$1" "$2" "$3" "$4" "${term_pin% *}" "${term_pin#* }"
    for pair in "wa-$triple-$SHORT:$1:$2" "wa-sentinel-$triple-$SHORT:$3:$4" "wa-term-$triple-$SHORT:$5:$6"; do
    name="${pair%%:*}"; rest="${pair#*:}"; want_sha="${rest%%:*}"; want_bytes="${rest##*:}"
    file="$OUT/$name"
    [ -f "$file" ] || fail "binary_missing: $file" 2
    actual="$(wa_node_sha256 "$file")" || fail 'sha256_tool_missing: no sha256sum or shasum' 7
    bytes="$(wc -c < "$file" | tr -d '[:space:]')"
    [ "$actual" = "$want_sha" ] || fail "artifact_not_pinned: $name is $actual, the manifest pins $want_sha" 5
    [ "$bytes" = "$want_bytes" ] || fail "artifact_not_pinned: $name is $bytes bytes, the manifest pins $want_bytes" 6
    shape="$(wa_node_binary_shape "$file")"
    want_machine="$(wa_node_triple_machine "$triple")"
    [ -z "$want_machine" ] || [ "$shape" = "elf:$want_machine" ] \
      || fail "machine_mismatch: $name is $shape, $triple needs elf:$want_machine" 5
    # The floor the manifest claims, read back from the symbol versions the linker actually left: a
    # binary that needs a newer glibc than the pin says installs on a node that cannot run it (18/11: a
    # published binary needed GLIBC_2.39, was installed on a 2.35 node, and the node was down for two days).
    # The measurement is `wa_glibc_max_symbol` and not a second copy of it, so the publisher and the
    # installers cannot disagree about the same bytes.
    newest="$(wa_glibc_max_symbol "$file")"
    if [ -n "$newest" ] && ! wa_glibc_covers "$GLIBC_FLOOR" "$newest"; then
      fail "glibc_floor_exceeded: $name needs GLIBC_$newest, the pin says $GLIBC_FLOOR" 5
    fi
    say "verified $name: $actual ($bytes bytes, $shape${newest:+, glibc <= $newest})"
    # THE WINDOW IS IN THESE BYTES, or this release cannot install over its predecessor. Asked of the
    # artifact itself, because that is what a node asks it. A binary this host cannot execute (a cross
    # build for another machine) is named as not proved here - never claimed as checked.
    case "$name" in
      wa-*)
        if "$file" --build-info >/dev/null 2>&1; then
          if "$file" --contains "$ANCESTRY_FLOOR" >/dev/null 2>&1; then
            say "ancestry window: $name contains $ANCESTRY_FLOOR"
          else
            floor_rc=$?
            fail "ancestry_window_short: $name answers $floor_rc for $ANCESTRY_FLOOR, the previous release it must contain, so a node on that release could not install this one without an override. Build from a checkout whose history reaches it (git fetch --unshallow --tags origin)" 5
          fi
        else
          say "ancestry window: $name cannot be executed on this host ($triple), so it is not proved here"
        fi ;;
    esac
  done
done

# ---- the run: a binary that cannot start is not a release -------------------------------------------
# Proven by execution, or reported as skipped - never assumed. A Linux host that cannot execute the
# release's architecture (Windows, macOS, an arm64 laptop asked for x86_64) can still publish, but it
# says so here and the deploy's own prove gate runs the binary on the node before installing it.
RUN_DONE=""
# A runner prefix is used from THIS host, so it may need this host's path rewritten into its own world:
# `wsl -d Ubuntu -- <path>` runs a Linux binary, and the path it needs is /mnt/<drive>/... - the /c/...
# form this shell prints does not exist inside that VM (measured: "No such file or directory").
runner_path() {
  local path="$1" p
  case "$RUNNER" in
    *wsl*)
      p="$(cygpath -u "$path" 2>/dev/null || printf '%s' "$path")"
      printf '/mnt/%s\n' "${p#/}" ;;
    *) printf '%s\n' "$path" ;;
  esac
}
# Git Bash rewrites an argument that looks like a POSIX path into C:/Program Files/Git/... before wsl.exe
# sees it (measured: "C:/Program Files/Git/mnt/c/...: No such file or directory"), so the one variable
# MSYS honours is set for exactly this call.
run_through_runner() {
  case "$RUNNER" in
    *wsl*) MSYS2_ARG_CONV_EXCL='*' $RUNNER "$@" ;;
    *) $RUNNER "$@" ;;
  esac
}
native_arch=""
if [ "$(uname -s 2>/dev/null)" = Linux ]; then
  case "$(uname -m)" in aarch64|arm64) native_arch=aarch64- ;; x86_64|amd64) native_arch=x86_64- ;; esac
fi
for triple in $MANIFEST_TRIPLES; do
  if [ -n "$RUNNER" ]; then
    if run_through_runner "$(runner_path "$OUT/wa-$triple-$SHORT")" --version >/dev/null 2>&1 \
      && run_through_runner "$(runner_path "$OUT/wa-sentinel-$triple-$SHORT")" --help >/dev/null 2>&1; then
      say "ran $triple through --runner: wa --version and wa-sentinel --help answered"
      RUN_DONE="$RUN_DONE $triple"
    else
      fail "run_failed: $RUNNER could not execute wa-$triple-$SHORT --version (or wa-sentinel --help)" 8
    fi
  # The question is per TRIPLE: can THIS host execute THIS row? Asking it about the SET of targets is a
  # different question, and a wrong one - measured 2026-11-11 on wa-desktop (Ubuntu x86_64), the first
  # Linux host to publish both rows: `$TARGETS` holds x86_64 somewhere, so the aarch64 row was executed
  # too and a 481s verified build ended in `run_failed: wa-aarch64-... --version did not answer on this
  # host`. A host that can run one row must still report SKIPPED for the other.
  elif [ -n "$native_arch" ] && printf '%s\n' "$triple" | grep -q "^$native_arch"; then
    if "$OUT/wa-$triple-$SHORT" --version >/dev/null 2>&1; then
      say "ran $triple natively: wa --version answered"
      RUN_DONE="$RUN_DONE $triple"
    else
      fail "run_failed: wa-$triple-$SHORT --version did not answer on this host" 8
    fi
  else
    say "run: SKIPPED for $triple (this host ($(uname -s)/$(uname -m)) cannot execute it; the deploy proves it on the node before installing)"
  fi
done

# ---- print the publish command (never run it) --------------------------------------------------------
say "bundle: $OUT"
say "release tag: $TAG (source_commit $COMMIT)"
say "pins: $OUT/node-$SHORT.manifest"
# THE ICONS THE DRAWING MACHINE NEEDS (item 7, Victor 23/11) ride beside the binaries and inside this
# release's SHA256SUMS - the list the vault's release-signing key signs - so `/icons` can print a curl of a
# SIGNED asset (lua/core/icons.lua M.fetch_line names the URL). NOT in asset_list(): that list is the
# manifest's binary set, which a set built on another host is verified against, and a font is not a binary.
assets="$(asset_list) node-$SHORT.manifest waIcons-Regular.ttf $KIT_ASSET $PARTS_ASSET"
# SHA256SUMS for the node release, built from the bytes about to be uploaded: the manifest is the pin a
# deploy verifies (source_commit + sha256/size per triple), and this is the same set in the flat form every
# other release of this project publishes, so a mirror, an audit or a human with `sha256sum -c` needs no
# knowledge of the manifest's shape. It lies beside the manifest, never instead of it.
#
# PRODUCED ONCE PER ROUND. This file is what the signing host signs, and it is the only thing that makes a
# release installable at all, so a re-run over the same artifacts must not rewrite it: `sums_match` answers
# "is what is on disk already exactly these bytes' manifest", and when it is, the file is left alone
# (byte for byte, inode and all). Without this, the ship step's re-run of this publisher invalidated a
# signature the operator had just made - measured 13/11, worked around by hand-freezing the build and
# publishing with `--from`.
sums_match() { # <sums-file> -> 0 when it lists exactly `$assets` with these hashes
  local sums="${1:-}" want actual count=0 rows
  [ -f "$sums" ] || return 1
  rows="$(grep -c . "$sums" 2>/dev/null || true)"
  for want in $assets; do
    count=$((count + 1))
    [ -f "$OUT/$want" ] || return 1
    actual="$(wa_node_sha256 "$OUT/$want" 2>/dev/null)" || return 1
    [ -n "$actual" ] || return 1
    grep -qx "$actual  $want" "$sums" || return 1
  done
  [ "$rows" = "$count" ] || return 1
  return 0
}
if sums_match "$OUT/SHA256SUMS"; then
  say "checksums reused $OUT/SHA256SUMS ($(grep -c . "$OUT/SHA256SUMS") asset(s), the same bytes a signature was made over)"
else
  {
    for asset in $assets; do
      [ -f "$OUT/$asset" ] || fail "binary_missing: $OUT/$asset" 2
      ( cd "$OUT" && sha256sum "$asset" ) || fail 'sha256_tool_missing: no sha256sum or shasum' 7
    done
  } > "$OUT/.SHA256SUMS.$$" && mv -f "$OUT/.SHA256SUMS.$$" "$OUT/SHA256SUMS" || fail "bundle_unwritable: $OUT/SHA256SUMS" 2
  # A signature left over from another set is now about other bytes, and shipping it would be a release no
  # node can install. Named here, before anything is printed for upload, instead of being discovered on four
  # nodes.
  # Under deferral the signature comes afterwards from the vault's host, so one left from ANOTHER build is moved
  # aside, said, and the build goes on (17/11: the next release refused with exit 6 over the previous commit's
  # signature). Without deferral it stays a refusal: this run was meant to sign.
  # NOT under --publish (review of 18/11, item 1): a publishing run ships these exact bytes, so a signature over
  # other sums is a refusal at the check below - named signature_stale, exit 6, with the directory left exactly as
  # it was found. Moving it aside first took the signature away and then refused for its absence
  # (release_not_signed), which named the wrong cause and made a --publish run take a set apart it had no
  # business touching. Moving it aside is what a build host does to get on with the build; a publisher has no
  # build to get on with.
  if [ -f "$OUT/SHA256SUMS.sig" ] && [ "${WA_RELEASE_SIGN_DEFER:-0}" = 1 ] && [ "${PUBLISH:-0}" != 1 ] && ! wa_release_verify_sums "$OUT" >/dev/null 2>&1; then
    mv -f "$OUT/SHA256SUMS.sig" "$OUT/SHA256SUMS.sig.stale" && say "signature_stale: $OUT/SHA256SUMS.sig is not a signature over the sums just written (they changed after it was made); moved aside as $OUT/SHA256SUMS.sig.stale - sign the new $OUT/SHA256SUMS where the vault is (bash scripts/sign-release.sh $OUT/SHA256SUMS) and run this again (WA_RELEASE_SIGN_DEFER=1: the new sums are signed on the vault's host)"
  fi
  # A RUN THAT SIGNS ITSELF (no deferral) replaces a signature over other sums (30/11: the release lane's bundle
  # directory is reused; the first BUILD after a run of "covered" commits found 8dd2e0b's signature from 15:52 and
  # refused with exit 6, although line "signing $OUT/SHA256SUMS" below was about to sign the new sums with the vault).
  # The old signature is moved aside by name; this run's own signature, made from the vault over these exact sums, is
  # what ships, and nothing is published if that signing fails (release_not_signed). Under deferral the signature
  # comes from elsewhere, so a stale one stays a refusal there (above, and the check below).
  if [ -f "$OUT/SHA256SUMS.sig" ] && [ "${WA_RELEASE_SIGN_DEFER:-0}" != 1 ] && ! wa_release_verify_sums "$OUT" >/dev/null 2>&1; then
    mv -f "$OUT/SHA256SUMS.sig" "$OUT/SHA256SUMS.sig.stale" && say "signature_replaced: $OUT/SHA256SUMS.sig was over other sums (another build); moved aside as $OUT/SHA256SUMS.sig.stale, and this run signs the new sums with the vault"
  fi
  if [ -f "$OUT/SHA256SUMS.sig" ]; then
    wa_release_verify_sums "$OUT" || fail \
      "signature_stale: $OUT/SHA256SUMS.sig is not a signature over the sums just written (they changed after it was made), so nothing is published; sign the new $OUT/SHA256SUMS where the vault is (bash scripts/sign-release.sh $OUT/SHA256SUMS) and run this again" 6
  fi
fi
assets="$assets SHA256SUMS"
say "checksums $OUT/SHA256SUMS ($(wc -l < "$OUT/SHA256SUMS" | tr -d '[:space:]') asset(s))"
# SIGNED. `SHA256SUMS` on its own is worth nothing: it ships in the same release as the binaries it names,
# so whoever can publish one can publish the other and every check still passes. The sums are signed by
# wa-vault's `release-signing` key - which never leaves the vault - and the signature ships beside them.
# A release WITHOUT a valid signature is not published: this is a refusal here, not a note.
if [ "${WA_RELEASE_SIGN_DEFER:-0}" = 1 ]; then
  # THE SIGNING HOST IS NOT ALWAYS THE BUILD HOST. The vault's admin listener answers on the machine that runs
  # the vault (measured 13/11: 127.0.0.1:8801 on the operator's laptop, loopback only), so `wa land` builds
  # here with deferral, signs on the node whose WA_VAULT_ADMIN_URL is set (scripts/sign-release.sh) and brings
  # the signature back. Deferral never weakens the rule, it moves the signer: a signature that arrived is
  # VERIFIED here with the same trusted keys a node uses, a missing one is named, and `--publish` refuses -
  # this script cannot publish an unsigned set even when asked.
  if [ -f "$OUT/SHA256SUMS.sig" ]; then
    wa_release_verify_sums "$OUT" || fail \
      "release_signature_invalid: $OUT/SHA256SUMS.sig is not a trusted signature over $OUT/SHA256SUMS, so this release is not published (WA_RELEASE_SIGN_DEFER=1: the signature came from the signing host)" 6
    assets="$assets SHA256SUMS.sig"
    say "signature verified $OUT/SHA256SUMS.sig ($(sed -n 's/^key //p' "$OUT/SHA256SUMS.sig"); signed on the vault's host: WA_RELEASE_SIGN_DEFER=1)"
  else
    [ "${PUBLISH:-0}" != 1 ] || fail \
      "release_not_signed: WA_RELEASE_SIGN_DEFER=1 and $OUT/SHA256SUMS.sig does not exist, so there is nothing to publish - sign $OUT/SHA256SUMS where the vault is (bash scripts/sign-release.sh $OUT/SHA256SUMS) and run this again" 6
    say "signature deferred: WA_RELEASE_SIGN_DEFER=1, so $OUT/SHA256SUMS is not signed yet (scripts/sign-release.sh signs it on the vault's host; nothing publishes it unsigned)"
  fi
else
  say "signing $OUT/SHA256SUMS (wa-vault release-signing; nothing is published unsigned)"
  wa_release_sign_sums "$OUT/SHA256SUMS" "$OUT/SHA256SUMS.sig" || fail \
    "release_not_signed: the sums were not signed by wa-vault, so this release is not published (set WA_VAULT_ADMIN_URL/WA_VAULT_ADMIN_TOKEN where the vault's operator tooling reads them, and create the release-signing key on its admin page)" 6
  # VERIFIED AFTER SIGNING (Fable 30/11, with signature_replaced): the signature this run uploads is checked over these
  # sums with the trusted keys a node uses, before anything is published - a vault that signed with a key nodes do not
  # trust, or over other bytes, is a refusal here and not a release no node can install.
  wa_release_verify_sums "$OUT" || fail \
    "release_signature_invalid: the vault's signature over $OUT/SHA256SUMS does not verify with this tree's trusted keys, so nothing is published" 6
  assets="$assets SHA256SUMS.sig"
  say "signature $OUT/SHA256SUMS.sig ($(sed -n 's/^key //p' "$OUT/SHA256SUMS.sig"); verified with the trusted keys)"
fi
# gh is a native process: a /c/... path is not one it can open (AGENTS.md's oldest trap). Converted here,
# in the line a human pastes, so the printed command works from this shell.
asset_paths=""
for asset in $assets; do
  p="$OUT/$asset"
  if command -v cygpath >/dev/null 2>&1; then p="$(cygpath -m "$p")"; fi
  asset_paths="$asset_paths $p"
done
notes="Prebuilt node binaries for $COMMIT (${MANIFEST_TRIPLES// /, }, $FLOOR_WORDS, code-mode $CODEMODE)"
# A NODE RELEASE IS NEVER GITHUB'S LATEST (item 28). gh release create marks a new release as the
# repository's Latest unless told otherwise, so the newest node-<sha12> build - an artifact row
# keyed by commit, not a product release - took the badge a human is meant to find, and
# /releases/latest answered a tag whose notes are a triple list. The flag is on the line that is
# PRINTED and on the one that is RUN, so a coordinator that re-executes the printed command
# cannot put it back.
if [ "$PUBLISH" = 1 ]; then
  say 'the release is published by --publish (idempotent: a tag that exists is uploaded over, never recreated)'
else
  say 'publishing is a human/coordinator action unless --publish is passed; this script never runs gh otherwise. The exact command:'
fi
printf '\ngh release create %s -R %s --target %s --title %s --notes %s --latest=false%s\n\n' \
  "$TAG" "$REPO_SLUG" "$COMMIT" "$TAG" "'$notes'" "$asset_paths"
say 'If the tag already exists (a re-publish of the same commit), upload over it instead:'
printf '\ngh release upload %s -R %s --clobber%s\n\n' "$TAG" "$REPO_SLUG" "$asset_paths"
if [ "$PUBLISH" = 1 ]; then
  command -v gh >/dev/null 2>&1 \
    || fail 'publish_tool_missing: --publish needs gh on PATH and an authenticated account (gh auth status)' 2
  if gh release view "$TAG" -R "$REPO_SLUG" >/dev/null 2>&1; then
    gh release upload "$TAG" -R "$REPO_SLUG" --clobber $asset_paths \
      || fail "publish_failed: gh release upload $TAG" 8
    say "published $TAG (uploaded over the existing release): https://github.com/$REPO_SLUG/releases/tag/$TAG"
  else
    gh release create "$TAG" -R "$REPO_SLUG" --target "$COMMIT" --title "$TAG" --notes "$notes" --latest=false $asset_paths \
      || fail "publish_failed: gh release create $TAG" 8
    say "published $TAG: https://github.com/$REPO_SLUG/releases/tag/$TAG"
  fi
  # A SUBSHELL: the step's fail() exits, and the node release is already published by now - a components failure
  # must not skip publish_report (publishing is on by default since 14/12, so it runs on every landing).
  ( components_step ) || say "components: the bundle step ended rc=$? - the node release above stands, and the lines above name why the bundle did not complete"
  publish_report
fi
say "A node then needs nothing but this: bash scripts/deploy.sh (it fetches $TAG for its own triple,"
say "checks source_commit and every sha256/size, caches it under <install>/node-binaries/$SHORT)${RUN_DONE:+; ran: $RUN_DONE}"
say "publish-node-binaries ok: $TAG"

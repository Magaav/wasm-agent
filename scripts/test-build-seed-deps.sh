#!/usr/bin/env bash
# A NEW tree at ANOTHER commit is seeded with the FETCHED crates of a sibling, never with its LOCAL crates
# (scripts/lib/build-target.sh, rule 1b). The day it answers for (11/12): on ext4, with no reflink and no
# sibling of the same source, every new lane compiled all 389 crates cold; 333 of them are registry crates
# whose bytes are the same in every tree. The danger it guards against is rule 1's: a local crate's artifact
# handed to another tree can make that tree run the other tree's code, so (2) builds two trees with different
# code for one local crate and asks each binary what it prints.
set -uo pipefail
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
command -v cargo >/dev/null 2>&1 && command -v node >/dev/null 2>&1 || { echo "SKIP build-seed-deps: cargo or node is not on this machine"; exit 0; }
work=$(mktemp -d "${TMPDIR:-/tmp}/wa-seed-deps.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
export WASM_AGENT_HOME="$work/home" WA_BUILD_SWEEP=0; unset CARGO_TARGET_DIR WA_BUILD_SEED
. "$here/lib/build-target.sh"
checks=0; failed=0
ok() { checks=$((checks + 1)); echo "ok   $1"; }
no() { checks=$((checks + 1)); failed=$((failed + 1)); echo "FAIL $1${2:+: $2}"; }

tree() { # <dir> <value>: a two-crate workspace under rust/, app prints base::v()
  mkdir -p "$1/rust/base/src" "$1/rust/app/src"
  printf '[workspace]\nmembers = ["base", "app"]\nresolver = "2"\n' > "$1/rust/Cargo.toml"
  printf '[package]\nname = "base"\nversion = "0.1.0"\nedition = "2021"\n' > "$1/rust/base/Cargo.toml"
  printf 'pub fn v() -> i32 { %s }\n' "$2" > "$1/rust/base/src/lib.rs"
  printf '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nbase = { path = "../base" }\n' > "$1/rust/app/Cargo.toml"
  printf 'fn main() { println!("base={}", base::v()); }\n' > "$1/rust/app/src/main.rs"
  git -C "$1" init -q && git -C "$1" add -A && git -C "$1" -c user.email=t@t -c user.name=t commit -qm "v$2"
}

# ---- 1. what is copied: the fetched crates, by name, and nothing local -----------------------------------
A="$work/wt-alpha"; tree "$A" 1
root=$(wa_build_target_root); donor="$root/donor-000000000000"
mkdir -p "$donor/release/deps" "$donor/release/.fingerprint" "$donor/release/build"
for f in deps/libserde-1a.rlib deps/serde-1a.d deps/liblibc-2b.rlib deps/libbase-3c.rlib deps/base-3c.d deps/app-4d \
         .fingerprint/serde-1a .fingerprint/libc-2b .fingerprint/base-3c .fingerprint/app-4d build/serde_derive-5e; do
  touch "$donor/release/$f"
done
wa_build_toolchain > "$donor/toolchain"
dest="$root/wt-alpha-test"
wa_build_seed_deps "$dest" "$A" --quiet
have() { [ -e "$dest/release/$1" ]; }
if have deps/libserde-1a.rlib && have deps/liblibc-2b.rlib && have .fingerprint/libc-2b && have build/serde_derive-5e; then ok "fetched crates are copied"
else no "fetched crates are copied" "$(cd "$dest/release" 2>/dev/null && find . -type f | tr '\n' ' ')"; fi
if have deps/libbase-3c.rlib || have deps/base-3c.d || have deps/app-4d || have .fingerprint/base-3c || have .fingerprint/app-4d; then
  no "no local crate is copied" "$(cd "$dest/release" && find . -name '*base*' -o -name '*app*' | tr '\n' ' ')"
else ok "no local crate is copied"; fi
rm -rf "$donor" "$dest"

# ---- 2. a tree at another commit, seeded from a sibling, runs ITS OWN code --------------------------------
build() { wa_build_run "$1" cargo build --offline -q --manifest-path rust/Cargo.toml 2>"$work/build.log"; }
B="$work/wt-beta"; git clone -q "$A" "$B"; printf 'pub fn v() -> i32 { 2 }\n' > "$B/rust/base/src/lib.rs"
git -C "$B" -c user.email=t@t -c user.name=t commit -qam v2
build "$A" || no "tree A builds" "$(tail -3 "$work/build.log")"
# Tree B's source is written AFTER A's build: rule 1's mtime trap, had A's local artifacts been copied.
touch -d '2000-01-01' "$B/rust/base/src/lib.rs"
build "$B" || no "tree B builds" "$(tail -3 "$work/build.log")"
a=$("$(wa_build_target "$A")/debug/app"); b=$("$(wa_build_target "$B")/debug/app")
if [ "$a" = base=1 ] && [ "$b" = base=2 ]; then ok "each tree runs its own code ($a, $b)"
else no "each tree runs its own code" "A says $a, B says $b"; fi
echo "build-seed-deps: $checks checks, $failed failed"
[ "$failed" = 0 ]

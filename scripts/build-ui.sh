#!/usr/bin/env bash
# Build the WASM UI renderer into ui/render.wasm.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

# The optional terminal view is a separate target. A Markdown build must
# neither require WASI nor silently replace the checked-in terminal assets.
case ${1:-} in
  --terminal|--check-terminal)
    target=${CARGO_TARGET_DIR:-rust/wa-term-wasi/target}
    # Do not ship Rust panic locations containing this builder's checkout.
    # Reuse the component build's wrapper, not per-tree RUSTFLAGS (Cargo hashes them).
    . scripts/lib/component-remap-wrapper.sh
    wrapper=$(wa_remap_wrapper_dir "$PWD")
    export PATH="$wrapper:$PATH" RUSTC_WRAPPER=wa-remap-rustc
    # A wrapper alone cannot normalize Cargo's metadata for a path dependency.
    # Give identical sources the same path, in a namespace that never replaces
    # another build's sources. Include every local crate pinned by this lock.
    . scripts/lib/component-build-root.sh
    root=$(wa_component_build_root)
    wa_component_build_root_prepare "$root"
    stage=$(mktemp -d "$root/.term-XXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    inputs="$stage/renderer"
    mkdir -p "$inputs/rust" "$inputs/wit"
    cp -R wit/term-view "$inputs/wit/"
    while read -r crate; do
      mkdir "$inputs/rust/$crate"
      cp -R "rust/$crate/Cargo.toml" "rust/$crate/src" "$inputs/rust/$crate/"
      if [[ -f rust/$crate/build.rs ]]; then cp "rust/$crate/build.rs" "$inputs/rust/$crate/"; fi
    done < <(sed -n 's/^name = "\(wa-[a-z0-9-]*\)"$/\1/p' rust/wa-term-wasi/Cargo.lock)
    cp rust/wa-term-wasi/Cargo.lock "$inputs/rust/wa-term-wasi/"
    digest=$(wa_component_tree_hash "$inputs")
    source_dir="$root/terminal-v2-$digest"
    # The remapper validates a real component checkout. Include its component
    # tree, but keep unrelated service changes out of this leaf's source key.
    if [[ ! -e $source_dir ]]; then
      tar --exclude=target -cf - rust/components | tar -C "$stage" -xf -
    fi
    if [[ ! -e $source_dir ]]; then mv -T "$stage" "$source_dir" || test -d "$source_dir"; fi
    wa_component_build_root_prepare "$source_dir"
    [[ $(wa_component_tree_hash "$source_dir/renderer") == "$digest" ]] || { echo 'terminal source drift' >&2; exit 1; }
    export WA_REMAP_CHECKOUT="$source_dir" WA_REMAP_CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
    cargo build --offline --locked --manifest-path "$source_dir/renderer/rust/wa-term-wasi/Cargo.toml" \
      --target-dir "$target" --target wasm32-wasip1 --release -j 2
    asset() {
      if [[ $mode == --check-terminal ]]; then
        cmp "$1" "ui/terminal/$2"
      else
        install -m 644 "$1" "ui/terminal/$2"
      fi
    }
    mode=$1
    if [[ $mode == --terminal ]]; then mkdir -p ui/terminal; fi
    for name in WA-Mono-Regular.ttf profile.json LICENSE.txt; do
      asset "assets/terminal/$name" "$name"
    done
    asset "$target/wasm32-wasip1/release/wa_term_wasi.wasm" display.wasm
    echo "terminal UI: $mode ok"
    exit 0
    ;;
esac

cargo build --manifest-path rust/ui-wasm/Cargo.toml --target wasm32-unknown-unknown --release --offline >/dev/null
cp rust/ui-wasm/target/wasm32-unknown-unknown/release/wa_ui.wasm ui/render.wasm
echo "built ui/render.wasm ($(wc -c < ui/render.wasm) bytes)"

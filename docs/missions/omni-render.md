# Omni renderer — use the actual wa-term engine from WASI

Keep the native terminal and wa-term protocol v3 intact. Build the existing wa-term renderer for wasm32-wasip2 without Unix raw mode or host Lua. Add a narrow, bounded WIT adapter using its real opening, layout, editor and transcript, not a replay. Compare the outputs against real native frames, sizes and delays with identical inputs and exercise invalid requests. No UI or desktop changes in this landing. Build through mission.sh; record the limits of the proof. The WA-controlled surface and release gate are separate follow-ups.

## Factory recheck

Request #513 failed the unchanged `scripts/test-codemode-globals.lua:149` wall-time check on merge `6dfd24cba5a6`. Both runs charged 1,000 ms; elapsed time was 1,652 and 1,391 ms against a 1,300 ms limit. The Lua and host sources matched base `2fb78696de8d`. In isolated homes, all 46 checks passed on both source trees using the same verified base binary. The rejected binary was no longer available. This comparison does not replace a fresh factory proof; no timing limit was changed.

## Proof and boundary

Run `bash rust/wa-term-wasi/check.sh` with the `wasm32-wasip2` target and the locked dependencies cached. It builds the guest and calls its WIT exports from a fresh Wasmtime store with no inherited terminal, directories or environment. On Linux, 304 opening frames and their requested delays matched native `wa-term` byte for byte, including a shrink and a grow. Four snapshots matched, from 34×14 to 240×100. Cancellation and invalid sizes, text and escape sequences were exercised. During shrink and grow, a rejected undersized tick and oversized restart leave the next frame and delay unchanged. A step after completion returns `no-opening`. The native `cargo test --offline --locked --manifest-path rust/Cargo.toml -p wa-term` run passed 286 tests. These are renderer checks, not a test of OS fonts, real-time playback or native installation.

A surface owns the clock, resize events, input and a separate instance. It passes at most 16 header lines of 512 bytes each, 32 KiB of transcript, 4 KiB of draft and a 512-byte footer. Bound inputs before lowering across WIT as well as inside the guest. Only transcript/header strings accept SGR. Use the output as VT, not as markup. The export-only `wa:term-view` leaf does not provide the retired `wa:terminal` host world, start a wire client or install a service; native `wa-term` still owns its PTY and v3 wire.

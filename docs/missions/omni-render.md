# Omni renderer — use the actual wa-term engine from WASI

Keep the native terminal and wa-term protocol v3 intact. Build the existing wa-term renderer for wasm32-wasip2 without Unix raw mode or host Lua. Add a narrow, bounded WIT adapter using its real opening, layout, editor and transcript, not a replay. Compare the outputs against real native frames, sizes and delays with identical inputs and exercise invalid requests. No UI or desktop changes in this landing. Build through mission.sh; record the limits of the proof. The WA-controlled surface and release gate are separate follow-ups.

## Proof and boundary

Run `bash rust/wa-term-wasi/check.sh` with the `wasm32-wasip2` target and the locked dependencies cached. It builds the guest and calls its WIT exports from a fresh Wasmtime store with no inherited terminal, directories or environment. On Linux, 304 opening frames and their requested delays matched native `wa-term` byte for byte, including a shrink and a grow. Four snapshots matched, from 34×14 to 240×100. Cancellation and invalid sizes, text and escape sequences were exercised. The native `cargo test --offline --locked --manifest-path rust/Cargo.toml -p wa-term` run passed 286 tests. These are renderer checks, not a test of OS fonts, real-time playback or native installation.

A surface owns the clock, resize events, input and a separate instance. It passes at most 16 header lines of 512 bytes each, 32 KiB of transcript, 4 KiB of draft and a 512-byte footer. Bound inputs before lowering across WIT as well as inside the guest. Only transcript/header strings accept SGR. Use the output as VT, not as markup. This leaf is not a service to install; native `wa-term` still owns its PTY and v3 wire.

# Offline TUI acceptance

Use one sheet per revision, attached to that revision's review. Use only disposable
local fixture content, never live sessions. Record only these tokens, no identifiers,
logs, screenshots or free text. Replace each `skip` independently with `pass` or
`fail` after observing the result. Leave unavailable checks skipped.

```text
auto wa-term skip
auto omni_reference skip
auto streaming_paste skip
auto omni-terminal skip
auto chromium skip
physical windows-terminal skip skip skip
physical android-termux skip skip skip
physical macos-terminal skip skip skip
physical ios-safari skip skip skip
physical web-browser skip skip skip
physical linux-foot skip skip skip
```

Pipe just the rows to `node scripts/tui-evidence.mjs` (one space between fields).
Zero means complete self-report only. Missing, failed, skipped, duplicate or unknown
rows block acceptance. This cannot authenticate observations or detect a lie.
An older sheet with only a combined Rust result is incomplete: check both named
fixtures separately. Never copy an automated result into a physical row.

## Automated only

Run from the checkout root, using a prepared offline Cargo cache:

```sh
cargo test --offline --manifest-path rust/Cargo.toml -p wa-term --test omni_reference --test streaming_paste
node scripts/test-omni-terminal.mjs
node tests/test-omni-surface.mjs --if-available
```

- `omni_reference`: the virtual screen at 120×32 → 42×20 → 120×32 must match a
  fresh paint at each size. Check Unicode, table, long code and build status.
- `streaming_paste`: a 40×12 virtual screen keeps the cursor and two-line draft
  stable through streaming redraws. Ending bracketed paste and undoing it must
  restore `ask ` without losing output.
- `omni-terminal`: shipped WASM with simulated viewport and clock. The same
  fast and release row runs `node tests/tui-evidence.mjs` controls in-process.
  Those synthetic checks test the checklist, **not** any device or acceptance.
- `chromium`: automated Chromium on loopback. Exit 77 means browser unavailable
  (`skip`); a launch or assertion failure is a `fail`, not a skip.
- `wa-term`: on a prepared checkout with `WA_BIN` pointing to that revision's
  binary, run `cargo test --offline --manifest-path rust/Cargo.toml -p wa-term -- --nocapture`.
  Confirm `opening`, `live_region`, `resize_state` and `reflow_blocks` actually ran.
  `opening` can print SKIP and return success without a binary. Ignored, skipped
  or zero-test runs do not count for any Rust row.

`scripts/fast.sh` tests the crate without name filters when `wa-term` is selected;
`scripts/test.sh` also names both virtual-screen targets explicitly. Keep the PTY,
profile and native/WASI checks in their existing runners; see [Omni gate](missions/omni-gate.md).
None establishes device results.

## Hands-on only

Use physical hardware, not a VM, emulator, remote PTY, automation or responsive
mode. In order record **opening**, **resize**, **input**: check final header and
status glyphs against the Linux reference without clipping; narrow then widen or
rotate twice and verify reflow and visible prompt; paste `first` and `second` as
two lines during fixture output, verify exact text once without auto-submit, then
edit and cancel. If a fixture cannot exercise a step, skip it.

- Windows Terminal on Windows: check native paste and wheel scrollback.
- Android Termux: check compact portrait opening and soft keyboard show/hide.
- macOS Terminal.app: check Command-V and font fallback.
- iPhone Safari: touch focus, rotation and keyboard dismissal on the local web UI.
- Separate desktop web browser: visible local UI, zoom and refocus, no driver.
- Linux Omarchy foot: preserve desktop banner and refusal at 59 columns.

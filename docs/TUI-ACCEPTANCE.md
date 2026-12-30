# Offline TUI acceptance

Use one sheet per revision, attached to that revision's review. Use only disposable
local fixture content, never live sessions. Record only these tokens, no identifiers,
logs, screenshots or free text. Replace each `skip` independently with `pass` or
`fail` after observing the result. Leave unavailable checks skipped.

```text
auto wa-term skip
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
Run `node tests/tui-evidence.mjs` for synthetic parser controls, not evidence.

## Automated only

- `cargo test --offline --manifest-path rust/Cargo.toml -p wa-term` on a prepared
  checkout. Confirm opening, live_region, resize_state and reflow_blocks actually
  ran. The crate selection in scripts/fast.sh covers integration targets without
  a name filter. Check for pending `omni_reference` and `streaming_paste` in the
  test output once merged; absent today, not prerequisites or claimed passes.
- `node scripts/test-omni-terminal.mjs`: shipped WASM, simulated viewport.
- `node tests/test-omni-surface.mjs`: automated Chromium on loopback. The release
  selector in scripts/test.sh allows missing Chromium (77); that is a skip here.

The factory module map also selects PTY checks such as block-resize-pty for
rust/wa-term changes. Keep those and profile/parity checks in their existing
runners; see [Omni gate](missions/omni-gate.md). None establishes device results.

## Hands-on only

Use physical hardware, not a VM, emulator, remote PTY, automation or responsive
mode. In order record **opening**, **resize**, **input**: check final header and
status glyphs against the Linux reference without clipping; narrow then widen or
rotate twice and verify reflow and visible prompt; paste two synthetic lines during
fixture output, verify exact text once without auto-submit, then edit and cancel.
If a fixture cannot exercise a step, skip it.

- Windows Terminal on Windows: check native paste and wheel scrollback.
- Android Termux: check compact portrait opening and soft keyboard show/hide.
- macOS Terminal.app: check Command-V and font fallback.
- iPhone Safari: touch focus, rotation and keyboard dismissal on the local web UI.
- Separate desktop web browser: visible local UI, zoom and refocus, no driver.
- Linux Omarchy foot: preserve desktop banner and refusal at 59 columns.

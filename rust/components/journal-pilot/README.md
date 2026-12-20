# Journal: first WASI slice

An unshipped component and a pinned Wasmtime 50.0.1 proof host, based on the
Journal WIT pilot at b60515677. No component pins, service grants, production
callers, event sources or Fleetview changes are included.

- Report accepts only WhatsApp media-storage-stalled, at warning only.
  The pilot ABI retains error, but even a granted reporter cannot use it.
  No text, identifiers, media, or generic event ingestion. The host controls
  the report grant; the proof starts denied. Healthy producers don't call
  report, and resolving an empty state performs no write.
- Read returns a bounded snapshot. Empty is distinct from storage failure and
  says nothing about source availability.
- The state capability owns persistence. The Linux proof host is a single
  writer with a private directory: one fixed-size revision/count record,
  staged, synced, renamed and directory-synced before acknowledgement. An I/O
  failure after rename may leave the new record visible; do not blindly replay.
  A resolved row retains only its revision to reject stale evidence.
- Recovery requires trusted host evidence for the exact current revision;
  neither a heartbeat nor a reporter argument can clear the incident. The
  original contract test supplies the verifier's attestation. The separate
  attachment scenario below verifies real files, not WhatsApp network storage. Restart here means dropping and re-creating
  the Wasm instance and host store, reusing only the state directory.

## Focused proof (from this directory)

    cargo build --offline --locked --release --target wasm32-wasip2
    scratch=$(mktemp -d "$PWD/target/journal-proof.XXXXXX")
    CARGO_TARGET_DIR="$PWD/target" cargo run --offline --locked --release \
      --manifest-path runtime-proof/Cargo.toml -- \
      target/wasm32-wasip2/release/journal_pilot.wasm "$scratch/state"
    rm -r -- "$scratch"

## Producer blocker

In wa-whatsapp/src/guest.rs, download is an on-demand query job.
store_at_downloads collapses missing permission and write errors to None;
small downloads fall back to job progress chunks. In
wa-capabilities/src/whatsapp_query.rs, ask_download_in either verifies the
component file (path, size and available digest) or reconstructs and stores
those chunks. This is per-request delivery with bounded download retention,
not a durable background media-storage pipeline with a stall signal or a
recovery predicate. One successful download does not establish recovery.

## Unwired attachment spool proof

The native Linux proof host consumes a synthetic KV adapter for the actual
`ix/id` → `ix/m` key layout and `Record`/`Media` JSON projection. In production,
`index_inbox` calls `index::put` (which applies pending mutations before writing),
with a separate outbox path for sent records. Re-read the committed record, not
the pre-index envelope. No hook is installed in either path.

The spool admits only eligible, downloadable, digest-bearing media, at most
1 MiB each. It stores 16 lifetime tickets (explicit full refusal, no eviction),
with two attempts per tick and a durable round-robin cursor. The index link is
chat, id, timestamp, size and digest; neither CDN path nor media key is copied.
A trusted fetch adapter must enforce the input byte cap before allocating; this
fixture uses only constant synthetic bytes. Changed or ineligible indexed rows
do not authorize fetch or retrieval. Fetch/validation failures do not report a
storage stall. Stored bytes are file-synced, renamed and directory-synced before
the ready receipt is published via the same protocol. A crash between blob and
receipt publication leaves pending work, which can write the same verified
bytes again. Reopening confirms directory sync or refuses; the proof does not
simulate power loss. The directory is private and single-writer.

The proof forces a real blob rename refusal, reads the open incident through
Journal WASI, reopens the spool and re-instantiates Journal, and verifies that
an identical payload for another receipt does not recover the incident. The
host stores the stalled receipt number and ticket fingerprint atomically with
the incident revision. It rejects rebinding while open and requires the exact
indexed ticket and a verified ready blob to resolve; corrupt bytes fail closed.
This host models one bound incident, not aggregation across stalled receipts.
No internal link or attachment data crosses the Journal WIT interface.

Remaining before production: permissioned KV/fetch adapters and hard download
limits, index-to-queue reconciliation across crashes, bounded retention and
revocation cleanup, retry/cooldown and durable incident delivery across the
queue/Journal transaction gap, real host grant/verifier binding and Fleetview
read integration. The proof reads Journal directly, not through Fleetview;
an unwired source remains unknown. No production capture, grants, component
pins, or wiring changed.

### Production handoff from WhatsApp intake

`wa-whatsapp/src/index/intake.rs::tick` is the producer seam: classify a refused
verified-slot `Store::set` separately from network, validation and eligibility
failures. Persist a bounded warning-only transition keyed to a specific
chat/message generation (size and digest), with retry and idempotent delivery to
Journal. The current log is not a durable outbox; a KV outage can refuse that
outbox too, so the production host must provide an independent persistence path.
Do not make a cache miss or an evicted slot a recovery signal. Verify the same
bound generation using `intake::retrieve` (or an equivalent permissioned host
adapter) before resolving; don't grant Journal general access to WhatsApp KV,
media keys, or download bytes. The production host still needs the grant and
receipt verifier modeled in `runtime-proof/src/main.rs`. Fleetview needs a
read-only Journal status adapter for the warning, with absence/unavailability
reported as unknown, not healthy. Neither adapter is wired by intake.

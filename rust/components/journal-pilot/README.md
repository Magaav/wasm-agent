# Journal: first WASI slice

An unshipped component and a pinned Wasmtime 50.0.1 proof host, based on the
Journal WIT pilot at b60515677. No component pins, service grants, production
callers, event sources or Fleetview changes are included.

- Report accepts only WhatsApp media-storage-stalled, at warning or error.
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
  test explicitly supplies the verifier's attestation. It does not verify
  recovery of WhatsApp storage. Restart here means dropping and re-creating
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

Before wiring the producer, identify or build that authoritative durability
boundary, define stall and recovery evidence there, and bind the grant and
verifier to the real host identity and state. Only then should Fleetview read
this interface; a disconnected or unwired source must remain unknown.

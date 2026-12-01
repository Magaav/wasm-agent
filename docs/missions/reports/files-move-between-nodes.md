# files-move-between-nodes — one streamed, checked, resumable transfer for any file

Mission: make ONE transfer move any file between nodes, either direction, as one tool call, over the
existing signed mesh — checked, resumable, bounded, guarded, and measured.

Branch `change/files-move-between-nodes` (base `9e22fbe1`), worktree
`/home/victor/Work/missions/files-move-between-nodes/wt`.

## 1. Premises, re-measured before writing code

| the brief said | what the tree says | verdict |
| --- | --- | --- |
| a picture crosses in one signed answer, capped at 1,000,000 bytes | `lua/core/remote_image.lua` `M.MAX_BYTES = 1000000`; the reason it was that number is `rust/wa-mesh/src/http.rs:24` `MAX_BODY = 4 * 1024 * 1024` | right |
| "large bodies as streams" is `docs/WASI-PLAN.md`'s item | the row is item **(d) "pass large bodies as handles/streams"** (line 444 of 607) — the wording differs, the item exists | right, mis-quoted |
| anything else goes as chunked base64 through remote bash, 13 calls for one 120 KB image | taken from `run-block-images-reach-model`'s report; **not re-measured here** — that log is not in this worktree | unverified |
| define the interface in the mesh world | **wrong in one decisive way**: adding a second world to the `wa:mesh` package breaks the mesh COMPONENT's bindgen — `rust/wa-kernel-runtime/src/mesh_host.rs` (`path: "../../wit/mesh"`, `world: "mesh-component"`) stopped compiling ("cannot find module or crate `wa`"), measured here. The rules went into their OWN package, `wit/mesh-transfer/transfer.wit`: `wit/mesh` is byte-identical to the base, so **no pin moves** | corrected |

Two more facts were measured while building, and each changed the design:

* `host.append_file` and `host.sha256` read their argument through `String::from_utf8_lossy`
  (`rust/wa-host-support/src/lua.rs`, `arg_string`): three bytes that are not UTF-8 (0xC8 0xC9 0xCA)
  became **nine** bytes in the file and a different digest. A transfer cannot be built on it.
* two nodes of a scratch pair both answer the machine's own name; a peer addressed by NAME resolved
  back to this node and the mount refused `self_call` (the two-node row caught it). A transfer
  addresses a node by its **id**.

## 2. What was built

### 2.1 The transfer (commit `87f40227`, byte-exact in `b2ee8b42`)

* `lua/core/remote_transfer.lua` — the engine. `fetch(node, path, to)` and `put(node, path, to)`; the
  peer halves `serve_fetch`/`serve_put` are the same module, so both ends share one protocol. A probe
  call names the whole-file `sha256` and the size; then one signed call per piece; the destination
  assembles `<to>.wa-part` with a sidecar naming the source's digest, and the file appears only after
  the whole-file digest is recomputed and `host.rename_file` places it (that capability refuses an
  existing target, so a transfer never silently overwrites).
* Piece size, size ceiling and rate come from the node's own `policy.json`
  `mesh.transfer {max_bytes, chunk_bytes, rate_bytes_per_s}` (defaults 512 MiB / 256 KiB / no
  throttle; `chunk_bytes` is clamped to 1 MiB so one answer stays far under the 4 MiB body).
* Resume is the destination's own partial file: the caller starts at the byte that is on disk, never
  past it, never at zero. Esc is `host.run_cancelled` before every piece; a stopped transfer keeps its
  partial and resumes.
* Two host primitives were added for it (they did not exist): `read_range(path, offset, length)` (at
  most 8 MiB at an offset, raw bytes, named refusals; `rust/wa-capabilities/src/host.rs`) and
  `append_bytes(path, bytes)` (byte-exact append). `sha256` now hashes **bytes** rather than a lossily
  decoded string. Registry rows in `rust/wa-capabilities/src/capabilities.rs`, documented in
  `docs/HOST.md` (inventory rows) and mirrored in the shared contract fake
  `scripts/lib/contract-host.lua` (`scripts/test-contract-host.lua`: 100 checks ok).

### 2.2 The peer capabilities and their permission (commit `87f40227`, `da3e2220`)

`lua/core/server.lua`: `fetch_chunk` and `put_chunk` are peer capabilities, both in
`MANAGED_CAPABILITIES` (masters only, like every name there). Graded by the mesh as **`read`** and
**`control`** respectively (`MESH_VERBS`), so a read-only grant covers taking a file and a write is
priced as a write. Each runs the guard of the tool it stands for:
`secret_guard.check("read"|"write", {path})` — the same call `tools.dispatch` makes for `read` and
`write` — plus an absolute-path rule (a relative path means a different file on the other machine),
the node's own size/piece ceilings, and the destination-exists refusal. A transfer reaches nothing a
read or a write on that node could not.

### 2.3 The model's call (commits `87f40227`, `da3e2220`)

`tools.remote({node, capability:"fetch", path:"/there/x", to:"x"})` brings the file here;
`{capability:"put", path:"local", to:"/there/x"}` sends it there; the answer is
`{ok, path, bytes, sha256, ms, chunks, calls, resumed_from}`. A call addressed to this node runs the
same two capabilities in process (identical rules, no wire). The tool description gained ONE sentence
(§6); nothing else the model reads changed.

### 2.4 The interface, defined once (commit `87f40227`)

`wit/mesh-transfer/transfer.wit` (`package wa:mesh-transfer@0.1.0`): records `piece`/`plan`, the
refusal variant, and `plan-of`, `piece-at`, `resume-at`, `verify-piece` — pure rules, no socket, no
key, no clock. The native twin is `remote_transfer.plan/piece_at/resume_at/verify_piece`, and
`scripts/test-remote-transfer.lua` runs ONE table of examples through both and also asserts the WIT
text names those four functions and those refusal names, so the definition and the twin cannot drift
apart silently. `scripts/wit-lint.sh`: 28 files, 0 new violations. **Pins: none move** — no component
exports this world; a future component built against it adds its own `components.lock` row.

### 2.5 remote_image becomes a caller (commit `d1544716`)

`offer` no longer refuses a picture above the inline cap: it answers the reference with an
`image_transfer` descriptor (path, sha256, mime, bytes). `adopt_transferred` brings the file with the
transfer, checks the content address the peer named, and stores it here; the model then gets this
node's own reference. The 1 MB answer cap is gone; the **model boundary** (8 MiB) is a named refusal
taken before a byte moves. Measured end to end on a scratch pair: a **1,471,213-byte** picture arrives
(`scripts/test-two-node-images.lua`, 52 checks) where the base refused it.

### 2.6 A consumer moved

`mcp_whatsapp_download` on a peer writes the media on THAT node and answers a path on the wrong
machine. `lua/core/tools.lua` now brings that file with the transfer, answers this node's copy as
`path` and keeps the peer's as `remote_path`, with `fetched = {calls, ms, resumed_from}`. Not moved,
and why: a large TEXT read is already paged by `read`'s `offset`/`limit` (a page is one small signed
answer, and the transfer is for whole files); the release/update path copies artifacts through
`remote_update`'s own verb, not by a file copy, so there is nothing to move there (report only).

## 3. Measurements (one scratch pair on this machine, direct transport)

`measure/files-move-between-nodes.lua` (not a gate row): a scratch rendezvous, this node served once,
the peer served, a signed roster, real mesh calls (`levels=0->1 verb=call decision=allow
transport=direct:private`).

```
size,calls,chunks,ms,MB_per_s,rss_this_mb,rss_peer_mb,resumed_from
122880,2,1,119,0.12,40,40,0            <- 120 KB fetch
5242880,21,20,3758,1.33,61,61,0         <- 5 MB fetch
209715200,801,800,316351,0.63,61,61,0   <- 200 MB fetch (5.3 min)
5242880,21,20,3810,1.31,65,65,0         <- 5 MB put
5242880,21,20,3910,1.28,59,59,0         <- 5 MB fetch, second run
5242880,12,11,2586,1.93,60,60,2359296   <- 5 MB cut at 2,359,296 bytes, then resumed; digest ok
```

* **Calls** = 1 probe + 1 per 256 KiB piece: a 5 MB file is 21 calls.
* **Peak RSS is flat**: 40 MB for 120 KB, 61 MB for 200 MB — 1,600x the bytes, +21 MB, because no
  piece is ever bigger than the policy says (`host.read_range`, `host.append_bytes`).
* **The cut resumes** at exactly the byte the destination held and costs 12 calls instead of 21.
* Throughput is ~1.3 MB/s for 5 MB and 0.63 MB/s for 200 MB, dominated by the per-piece round trip
  (~180-380 ms: mesh call + base64 in Lua on both ends + an fsync per piece).

NOT measured, and named here rather than implied: the **relay** path (no relay was started; every
number above is `transport=direct:private`), and a failover with the link really cut mid-piece (the
row cuts the transport seam, not the socket).

## 4. Tests, and where they are wired

| row | what it pins | wired |
| --- | --- | --- |
| `scripts/test-remote-transfer.lua` (466 checks) | the WIT/twin table, pieces, digests, bounded pieces, a cut at half that resumes, overwrite, the policy ceiling on both halves, the guards (absolute path, missing source, secret root), put, empty file | a `scripts/test-*.lua` row, so the fast path discovers it (`scripts/lib/fast-rows.sh`, `wa_fast_row_candidates`) |
| `scripts/test-two-node-transfer.lua` (1865 checks) | TWO real processes: 120 KB and 5 MB fetched, 2 MB sent, a cut at half resumed, the peer's mount admitting the calls, the tool description | same |
| `scripts/test-two-node-images.lua` (52 checks) | a 1,471,213-byte picture arriving past the old cap | same |
| `scripts/test-remote-image.lua` (60 checks) | offer hands over a reference, adopt_transferred checks and stores, the model limit refused before a byte moves | same |
| `rust/wa-capabilities`: `read_range_tests`, `append_bytes_tests` | the bounded range read and the byte-exact append (the non-UTF-8 case is the regression) | `cargo test -p wa-capabilities` |

Run singly and green here: `scripts/test-contract-host.lua` (100 checks), the Rust unit rows (3
passed), `scripts/sync-prompt-docs.sh --check` (4 blocks current),
`scripts/test-host-return-docs.lua` (10 checks), `scripts/wit-lint.sh`, and `lua5.4
scripts/gen-refusal-codes.lua --check` (618 codes, up to date; 5 new codes came from modules the
generator finds by literal `error = '...'` — the `refuse("transfer_...")` sites are not in that map,
which is a limit of the generator, not of the refusal).

## 5. Honest gaps

* The relay path and a real socket cut were not measured (§3).
* The 200 MB case is slow (0.63 MB/s). The cost is per piece: the mesh round trip plus base64 in Lua
  on both ends. A 1 MiB piece size (the ceiling the policy allows) is the knob; nobody has measured
  whether the 4 MiB body still fits a full answer at that size.
* `host.read_range` and the transfer both refuse a file over the node's `max_bytes` (default 512 MiB,
  the same ceiling `host.file_sha256` reads under): a bigger file still needs a human-chosen path, and
  the refusal names both numbers.
* The refusal map (`lua/core/refusal_codes.lua`) does not contain the `refuse("…")`-style codes (§4),
  so a model reading one gets "this node" rather than "remote_transfer.lua" as its origin.

## 6. Texts to approve (verbatim, model- or operator-facing)

1. The `remote` tool description, one sentence added: "A whole file moves in one call: capability
   `fetch` brings {path} on that node to {to} here, and `put` sends a local {path} to {to} there,
   answered with the path, bytes and sha256; not inside a calls batch."
2. `transfer_path_not_absolute`: "a transfer names a path on the OTHER machine, so it must be
   absolute: a relative path there means a different file, and nothing was sent."
3. `transfer_destination_required`: "name where the file lands on THIS node (`to`), relative to this
   session's working directory or absolute."
4. `transfer_too_large`: "that file is larger than this node's mesh.transfer.max_bytes (N bytes);
   nothing was sent. Move it in pieces you name, or raise the policy on the node that will receive it."
5. `transfer_destination_exists`: "a file is already at PATH: pass overwrite:true to replace it, or
   name another `to`. Nothing was transferred."
6. `transfer_cancelled`: "this run was stopped, so the transfer stopped where it was: N of M bytes are
   in <part> and the same call resumes there."
7. `transfer_chunk_digest_mismatch`: "the piece the peer sent is not the piece it named, so it was not
   written; nothing past N bytes is on disk."
8. `transfer_digest_mismatch`: "the bytes assembled here are not the file the peer named, so the
   partial file was discarded and nothing appeared at DEST."
9. `transfer_rename_refused`: "the bytes are complete in <part> but could not be renamed onto DEST (a
   file appeared there meanwhile): nothing was overwritten."
10. `transfer_offset_mismatch`: "this node holds N bytes of that file and the caller sent the piece at
    M: resume from the offset an answer confirms, and nothing past it is written."
11. `transfer_not_started`: "this node holds no partial file for this exact file: ask with probe:true
    first, then send the pieces from the offset it confirms."
12. `transfer_not_confirmed` / `transfer_not_finished`: "the peer did not confirm the bytes this call
    sent, so the transfer stops here rather than assume they arrived."
13. `transfer_source_missing`: "there is no file at PATH on this node, so there is nothing to send."
14. `remote_image_model_limit`: "the picture is N bytes and the model boundary here accepts 8388608:
    nothing was stored, and no bytes were moved for the model."
15. `remote_image_no_node`: "the picture is on a peer and this call did not say which one: nothing was
    fetched."
16. `remote_image_transfer_unavailable`: "lua/core/remote_transfer.lua is not available here, so the
    picture could not be brought over."
17. The WhatsApp download note: "the media was written on that node and brought here by one transfer:
    this path is the copy on THIS node".

## 7. Proposed factory text (for the orchestrator to apply — not written by me)

`FACTORY.md`, under the landing rules:

> A capability that crosses a node boundary is shown with TWO real processes on one machine: a scratch
> rendezvous, two homes, a signed roster, and the peer's own mount admitting the call. A row that stubs
> the wire proves the caller half only and says so in its header (see
> `scripts/test-two-node-transfer.lua` beside `scripts/test-remote-transfer.lua`).

`HANDOVER.md`, under "what the next session should know":

> Files now move between nodes with ONE call: `tools.remote({node, capability:"fetch"|"put", path,
> to})`. It is chunked over the signed mesh, resumable, and checks the whole-file sha256 before the
> file appears. `lua/core/remote_transfer.lua` is the engine and both peer halves; the policy knob is
> `policy.json` `mesh.transfer`. Do not add a second world to `wit/mesh`: the mesh component's bindgen
> reads that directory, and a new world there stops the kernel crate compiling (measured).

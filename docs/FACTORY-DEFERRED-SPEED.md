# Deferred factory speed: operation and rollback

Correctness remains synchronous. `WA_HEALTH_SPEED_MODE=deferred` admits speed work only after a green fast proof. The health record's pending marker is an admission receipt, not a current performance verdict. Resolve its job ID in the SQLite status output.

Use the active checkout's `scripts/factory-speed.py` with Python 3.12+ and `<missions>/speed-jobs.sqlite3`:

- `status` lists pending and final jobs, with enqueue/publication times and immutable verdicts.
- `alerts` (also `scripts/speed-board.sh --alerts` with the same `WA_MISSIONS_ROOT`) emits JSONL for all deferred alerts, including late reds and worker failures. Consumers must deduplicate by `id`, **not** by SHA, or by a cursor on enqueue order (an older job can publish late). This is a pull feed, not a push notification or acknowledgment.
- `speed-board.sh --print` reads the merged comparison history. `--check` remains the legacy inline check; it is not a deferred alert consumer. The merged comparison view is not the immutable alert record.
- `serve` drains on startup and then checks periodically, independently of landing traffic and admission mode. Run it as a foreground command under a supervisor with restart-on-failure and whole-process-group cleanup (e.g. a systemd service with `Restart=on-failure` and `KillMode=control-group`). Use absolute paths to the interpreter, script and database. Verify recovery before enabling deferred admission. No service is installed by this change.
- Roll back by unsetting `WA_HEALTH_SPEED_MODE` (or setting it to `inline`). Keep the DB and supervisor; `drain` also blocks until the pending queue is empty. Do not delete the DB after drain: it holds the verdict and alert history. Inline results continue to use the inline files.

The board keeps inline files separate and joins completed measurements by admission time (inline wins a same-second tie). The deferred job's own baseline is immutable. A late publication cannot replace the shared health receipt or inline speed tip.

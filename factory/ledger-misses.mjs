#!/usr/bin/env node
import {readFileSync} from 'node:fs';
import {ledgerReport, ReportError} from './lib/ledger-misses.mjs';

const help = `Usage: node factory/ledger-misses.mjs PROOF_ID FAST_RESULT.json [COMPARISONS.jsonl]
Read a single saved WA_SHIP_RESULT (or WA_FAST_RESULT); print JSON, never write the ledger.
Ship preserves RESULT.ledger.jsonl when lookup diagnostics are available. Pass it as the
third argument with the proof_id from RESULT (WA_LEDGER_SHADOW_PROOF_ID or a per-run ID).
Save both files before retrying. For Lua and check misses, compare declared inputs plus
what lookup actually read, against its first identity-compatible record or otherwise the
newest rejected record. Only same-baseline Lua shadow facts can supplement that evidence.
Absent or unsupported comparisons, including an unconfirmed cold start, remain unknown.
Legacy results have no proof ID: the caller supplies the binding, not the missing history.
Counts and worker_ms cover final Lua + checks rows (including skips); named_skips are separate.
wall_ms is the whole fast run's elapsed time, not the sum of concurrent work or a saving.

Optional JSONL: one comparison per final fresh row. Use the exact result_sha256 printed without
comparisons. Other (proof_id, result_sha256) pairs are ignored, even for the same row.
  {"proof_id":"p1","result_sha256":"...","row":"check:example","baseline":"record-id","prior":{"X:runner":"old"},"current":{"X:runner":"new"}}
Instead of baseline/prior/current use "no_prior":true only for confirmed absence.
Use lua:scripts/NAME.lua or check:NAME and complete ledger input maps for the same row at lookup.
Baseline is the producer's comparison record ID, not a guessed latest record. Differences may
coexist; category counts overlap. No evidence or no known difference means unknown, not a hit.`;

const args = process.argv.slice(2);
if (args.length === 1 && args[0] === '--help') console.log(help);
else if (args.length < 2 || args.length > 3) {
  console.error(help);
  process.exitCode = 2;
} else {
  try {
    const [id, result, evidence] = args;
    const report = ledgerReport(id, readFileSync(result), evidence === undefined ? '' : readFileSync(evidence, 'utf8'));
    console.log(JSON.stringify(report, null, 2));
  } catch (error) {
    // JSON parser and filesystem messages may quote sensitive input.
    console.error('ledger-misses:', error instanceof ReportError ? error.message : 'unreadable or malformed input');
    process.exitCode = 2;
  }
}

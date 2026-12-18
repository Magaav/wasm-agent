// Read the request queue, not just the much shorter final lease. A status query must
// never create or migrate the journal, nor reconcile any other session's request.
import {DatabaseSync} from 'node:sqlite';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {proofRecords, WINDOW_S} from '../proof-records.mjs';

export function delivery(file, items, now) {
  const db = new DatabaseSync(file, {readOnly: true});
  let requests;
  try {
    requests = db.prepare(`SELECT r.id, r.branch, r.sha, unixepoch(r.submitted_at) AS submitted,
      unixepoch(v.at) AS landed, v.verdict,
      (SELECT state FROM transitions t WHERE t.req=r.id ORDER BY t.id DESC LIMIT 1) AS state
      FROM requests r LEFT JOIN verdicts v ON v.req=r.id
      WHERE v.req IS NULL OR (v.verdict='landed' AND unixepoch(v.at) BETWEEN ? AND ?)
      ORDER BY r.id`).all(now - WINDOW_S, now);
  } finally { db.close(); }
  const out = {active: 0, queued: 0, review: 0, unknown: 0, landed: 0, matched: 0};
  const proofs = new Map();
  let records;
  try { records = proofRecords(fs.readFileSync(items, 'utf8')); }
  catch { records = []; out.proofs_unavailable = true; }
  for (const p of records) {
    if (p.verdict !== 'green' || !Number.isFinite(p.started_at) || !Number.isFinite(p.ended_at)
        || p.started_at <= 0 || p.started_at > p.ended_at || !/^[0-9a-f]{40}$/.test(p.sha)) continue;
    const key = `${p.branch}:${p.sha}`;
    if (!proofs.has(key)) proofs.set(key, []);
    proofs.get(key).push(p);
  }
  const elapsed = [];
  for (const r of requests) {
    if (r.verdict == null) {
      if (r.state === 'needs_review') out.review++;
      else if (r.state === 'queued') out.queued++;
      else if (['merging', 'rows', 'pushing'].includes(r.state)) {
        out.active++;
        out.running_id ??= r.id;
      } else out.unknown++;
      continue;
    }
    out.landed++;
    if (!r.submitted || r.submitted > r.landed) continue;
    // A later proof on a synthetic merge commit is not the one that led to submission.
    let best;
    for (const p of proofs.get(`${r.branch}:${r.sha}`) || []) {
      if (p.ended_at <= r.submitted && (!best || p.ended_at > best.ended_at)) best = p;
    }
    if (best) elapsed.push(r.landed - best.started_at);
  }
  const n = out.matched = elapsed.length;
  if (n) {
    elapsed.sort((a, b) => a - b);
    out.median_s = (elapsed[Math.floor((n - 1) / 2)] + elapsed[Math.floor(n / 2)]) / 2;
    out.p90_s = elapsed[Math.ceil(n * 0.9) - 1];
  }
  return out;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , data, repo, now] = process.argv;
  console.log(JSON.stringify(delivery(path.join(data, 'lane', 'landing-queue.db'),
    path.join(repo, '.git', 'wa-factory', 'items.tsv'), Number(now))));
}

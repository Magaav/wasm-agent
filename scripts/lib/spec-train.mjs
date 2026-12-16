// SPECULATIVE TRAINS FOR MANY NODES: one landing order on main, many proofs at once.
//
// The lane is the only writer of main (FACTORY.md rule 10). Today it proves a train once, on one node, and a red
// costs the whole train a re-run. With N nodes the lane can instead prove the CANDIDATES it will need next, all at
// once: main+B1, main+B1+B2, main+B1+B2+B3 ... and, where a branch is likely to fail, the skip variants too
// (main+B2 when B1 may be red). Each candidate is a real merge commit the lane would push, so a green candidate is
// landed by moving main to it - no second proof, no re-run on red, and the red branch is named by the first prefix
// that turns red (prefix k green, prefix k+1 red: B(k+1) broke it, on exactly the tree it would have landed on).
//
// This file is the pure part: which candidates to prove, what the results mean, and how one candidate's rows are
// split across nodes. No git, no processes, no clock: scripts/fleet-lane.mjs and scripts/fleet-sim.mjs both call it,
// so the simulation and the prototype run the same decisions.
//
// Words: a QUEUE is the branches in landing order. A PATH is a decision (include or skip) for each of the first j
// branches. A CANDIDATE is a path plus "include branch j": the tree main + the included branches + branch j, merged
// in queue order. Its VALUE is the chance that the path is the truth, i.e. that this candidate's result will be the
// one that decides branch j.

// key of a candidate: the included branch ids, in order (main is implied: candidates are always planned on one main).
export function candidateKey(included) { return included.join('+') || '(main)'; }

// The chance a branch is green on the train. A branch proven green on its own on a recent main is a much better bet
// than one nobody proved: the factory measured 26 refusals in 82 landing attempts on 13/12 (about 32%), most of
// them caught by the branch's own proof. Callers pass their own estimate per branch; these are only defaults.
export const P_GREEN_UNPROVEN = 0.68;
export const P_GREEN_PREPROVEN = 0.95;

// plan({queue, known, inflight, width}) -> [{included, branch, value}]
//   queue:    [{id, p}]  branches in landing order, p = chance it is green on the train
//   known:    Map candidateKey -> 'green' | 'red'   results already in (a conflict is 'red')
//   inflight: Set of candidateKey already being proved (they cost nothing more)
//   width:    how many NEW candidates to start (free prover capacity)
// Best first: the candidate whose path is most likely the truth goes first. A known result collapses its branch's
// probability to 1 or 0 on that path, so the plan always grows from what is already decided.
export function plan({queue, known = new Map(), inflight = new Set(), width = 1, maxDepth = 12}) {
  const out = [];
  if (!queue.length || width <= 0) return out;
  // frontier of paths: {j, included, value}; a path decides branches 0..j-1.
  const frontier = [{j: 0, included: [], value: 1}];
  const seen = new Set();
  while (frontier.length && out.length < width) {
    frontier.sort((a, b) => b.value - a.value || a.j - b.j);
    const path = frontier.shift();
    if (path.j >= queue.length || path.j >= maxDepth || path.value < 1e-6) continue;
    const branch = queue[path.j];
    const inc = [...path.included, branch.id];
    const key = candidateKey(inc);
    if (seen.has(key)) continue;
    seen.add(key);
    const result = known.get(key);
    const pGreen = result === 'green' ? 1 : result === 'red' ? 0 : branch.p;
    if (!result && !inflight.has(key)) out.push({included: inc, branch: branch.id, value: path.value});
    // children: branch j green (included) or red (skipped)
    if (pGreen > 0) frontier.push({j: path.j + 1, included: inc, value: path.value * pGreen});
    if (pGreen < 1) frontier.push({j: path.j + 1, included: path.included, value: path.value * (1 - pGreen)});
  }
  return out;
}

// The plan today's lane makes, for comparison: one train of up to `size` riders, all-or-nothing, proved once.
export function linearPlan({queue, known = new Map(), inflight = new Set(), width = 1}) {
  const out = []; const inc = [];
  for (const b of queue) {
    inc.push(b.id);
    const key = candidateKey(inc);
    const r = known.get(key);
    if (r === 'red') { inc.pop(); continue; } // skip a branch already known red on this path
    if (!r && !inflight.has(key)) { out.push({included: [...inc], branch: b.id, value: 1}); if (out.length >= width) break; }
  }
  return out;
}

// resolve({queue, known}) -> {landed: [ids], red: [ids], commitKey, decided}
// Walks the queue in order along the TRUE path: a branch is decided when the candidate "true prefix + this branch"
// has a result. Green: it lands (the true prefix grows). Red: it is ejected, named, and the walk goes on without it.
// The first undecided branch stops the walk - nothing after it may land before it (one order).
export function resolve({queue, known}) {
  const included = []; const red = []; let decided = 0;
  for (const b of queue) {
    const key = candidateKey([...included, b.id]);
    const r = known.get(key);
    if (r === 'green') { included.push(b.id); decided++; continue; }
    if (r === 'red') { red.push(b.id); decided++; continue; }
    break;
  }
  return {landed: included, red, decided, commitKey: included.length ? candidateKey(included) : null};
}

// LPT (longest processing time first) split of one proof's items across shards.
// items: [{name, seconds}] (a row or check and its measured time); shards: how many nodes prove this candidate.
// Each shard also pays `overhead` seconds once (fetch the candidate, check out, unpack the binary, start the runner).
// Returns {shards: [{items, seconds}], makespan}. LPT is within 4/3 of the optimum and is what you want when the
// longest item (a pty check of ~200 s) bounds the whole proof anyway.
export function shardLPT(items, shards, overhead = 0) {
  const n = Math.max(1, shards | 0);
  const bins = Array.from({length: n}, () => ({items: [], seconds: overhead}));
  for (const it of [...items].sort((a, b) => b.seconds - a.seconds)) {
    let best = bins[0];
    for (const b of bins) if (b.seconds < best.seconds) best = b;
    best.items.push(it.name); best.seconds += it.seconds;
  }
  return {shards: bins, makespan: Math.max(...bins.map(b => b.seconds))};
}

// After a landing, the queue and the known results are re-based on the new main: the landed prefix is gone, the red
// branches are gone (handed back to their owners), and every known result whose key starts with the landed prefix
// is kept under its shortened key - it was proved on exactly the tree that is now main + the rest.
export function rebase({queue, known, inflight}, landed, red) {
  const prefix = candidateKey(landed);
  const drop = new Set([...landed, ...red]);
  const nextQueue = queue.filter(b => !drop.has(b.id));
  const shorten = key => {
    if (!landed.length) return key;
    if (key === prefix) return null;
    if (!key.startsWith(prefix + '+')) return null;
    return key.slice(prefix.length + 1);
  };
  const nextKnown = new Map();
  for (const [k, v] of known) { const s = shorten(k); if (s) nextKnown.set(s, v); }
  const nextInflight = new Set();
  for (const k of inflight || []) { const s = shorten(k); if (s) nextInflight.add(s); }
  return {queue: nextQueue, known: nextKnown, inflight: nextInflight};
}

// ---- trains as candidates: batch speculation with parallel bisection ---------------------------------------------
// A proof costs about the same whatever it holds (the whole suite runs anyway: 5 of the 6 real patches on 12/12 fell
// back to it), so the cheapest proof per branch is a BIG train - as long as it is green. With N nodes the lane proves
// several trains at once, each one the previous plus the next group: Q[0..g), Q[0..2g), Q[0..3g) ... The longest green
// one lands. When one is red, the nodes prove EVERY prefix inside the red group at once (one round, not log2(g)
// rounds of halving), and the first red prefix names the branch.
//
// Every candidate is a prefix of the queue (branches already known red are out of the queue), so a result is keyed by
// the prefix's branch ids and stays true until main moves (rebase() shortens it when it does).

// The group size that makes a train about a coin flip: the chance all g are green is prod(p), and past about one half
// most trains would be re-proved. Capped by the lane's TRAIN_MAX (6 today) unless the caller raises it.
export function groupSize(queue, {target = 0.5, max = 6} = {}) {
  let prob = 1; let g = 0;
  for (const b of queue) { if (g >= max) break; if (g > 0 && prob * b.p < target) break; prob *= b.p; g++; }
  return Math.max(1, g);
}

// prefixPlan({queue, known, inflight, width, group}) -> [{included, length, why}]
export function prefixPlan({queue, known = new Map(), inflight = new Set(), width = 1, group = null, maxLength = 64}) {
  const out = [];
  if (!queue.length || width <= 0) return out;
  const ids = queue.map(b => b.id);
  const keyAt = L => candidateKey(ids.slice(0, L));
  const status = L => known.get(keyAt(L)) || (inflight.has(keyAt(L)) ? 'inflight' : null);
  const n = Math.min(ids.length, maxLength);
  let green = 0; let red = Infinity;
  for (let L = 1; L <= n; L++) { const s = status(L); if (s === 'green') green = L; if (s === 'red' && L < red) red = L; }
  if (red <= green) red = Infinity; // a red past a longer green cannot happen on one main; ignore a stale one
  const add = (L, why) => { if (out.length < width && L >= 1 && L <= n && !status(L) && !out.some(o => o.length === L)) out.push({included: ids.slice(0, L), length: L, why}); };
  // 1. a red train: bisect it now, every prefix between the longest green and the red one, shortest first
  if (red !== Infinity) for (let L = green + 1; L < red; L++) add(L, 'bisect');
  // 2. grow: the next trains past everything known or in flight
  const g = group || groupSize(queue.slice(green));
  let top = green;
  for (let L = 1; L <= n; L++) if (status(L) === 'inflight' && L > top && L < red) top = L;
  if (red === Infinity) for (let L = top + g; out.length < width && L <= n + g - 1; L += g) add(Math.min(L, n), 'grow');
  return out;
}

// resolvePrefix({queue, known}) -> {landed, red, decided}
// The longest known-green prefix lands. If the prefix one longer is known red, that one branch is the red one.
export function resolvePrefix({queue, known, maxLength = 64}) {
  const ids = queue.map(b => b.id);
  let green = 0;
  for (let L = 1; L <= Math.min(ids.length, maxLength); L++) if (known.get(candidateKey(ids.slice(0, L))) === 'green') green = L;
  const red = known.get(candidateKey(ids.slice(0, green + 1))) === 'red' ? [ids[green]] : [];
  const landed = ids.slice(0, green);
  return {landed, red, decided: landed.length + red.length, commitKey: landed.length ? candidateKey(landed) : null};
}

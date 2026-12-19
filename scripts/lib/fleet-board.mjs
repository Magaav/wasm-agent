// THE FLEET BOARD: proof jobs that any node may take, on storage every node can see.
//
// The lane (scripts/fleet-lane.mjs) posts jobs; provers (scripts/fleet-prove.mjs) on any node take one at a time,
// prove it and post a result. The board is a directory, so the prototype runs on one machine and on a shared folder
// (NFS, SMB, a synced folder) with no daemon. On the fleet it is meant to be the fabric's queue instead
// (docs/FABRIC.md: a job kind is a word plus a queue, `fabric.prove`, with wa-queue's leases); the rules below are the
// same rules that queue keeps, so the swap changes the transport and not the contract.
//
// Rules:
//   - TAKE is one rename(2): jobs/<id>.json -> claimed/<id>@<node>.json. Two nodes cannot both win it.
//   - A taker HEARTBEATS its claim (touches it). A claim nobody touched for ttl ms is put back (sweep), so a node that
//     dies or loses the network costs one lease, not the job.
//   - A RESULT is written once: results/<id>.json is created with O_EXCL. A node that was declared dead and wakes up
//     late cannot write a second verdict (the same exactly-once rule wa-queue keeps for a stale lease holder).
//   - Nodes announce themselves in nodes/<node>.json (heartbeat with a TTL); the lane sizes its plan by the live ones.
import fs from 'node:fs';
import path from 'node:path';

export function board(dir) {
  for (const d of ['jobs', 'claimed', 'results', 'nodes', 'cancel']) fs.mkdirSync(path.join(dir, d), {recursive: true});
  const p = (...a) => path.join(dir, ...a);
  const readJson = f => { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } };
  const writeAtomic = (f, obj) => { const t = `${f}.tmp-${process.pid}-${Math.random().toString(36).slice(2)}`; fs.writeFileSync(t, JSON.stringify(obj)); fs.renameSync(t, f); };
  return {
    dir,
    post(job) { writeAtomic(p('jobs', `${job.id}.json`), {...job, posted: Date.now()}); },
    // take the oldest job this node can run (`accepts(job)` lets a node refuse kinds or environments it cannot prove)
    take(node, accepts = () => true) {
      let names = [];
      try { names = fs.readdirSync(p('jobs')).filter(n => n.endsWith('.json')); } catch { return null; }
      const jobs = names.map(n => ({n, j: readJson(p('jobs', n))})).filter(x => x.j).sort((a, b) => (a.j.priority || 0) - (b.j.priority || 0) || a.j.posted - b.j.posted);
      for (const {n, j} of jobs) {
        if (!accepts(j)) continue;
        if (fs.existsSync(p('cancel', `${j.id}`))) { try { fs.rmSync(p('jobs', n)); } catch {} continue; }
        const claim = p('claimed', `${j.id}@${node}.json`);
        try { fs.renameSync(p('jobs', n), claim); } catch { continue; } // someone else won it
        return {job: j, claim};
      }
      return null;
    },
    heartbeat(claim) { const t = new Date(); try { fs.utimesSync(claim, t, t); return true; } catch { return false; } },
    cancelled(id) { return fs.existsSync(p('cancel', `${id}`)); },
    cancel(id) { try { fs.writeFileSync(p('cancel', `${id}`), ''); } catch {} try { fs.rmSync(p('jobs', `${id}.json`), {force: true}); } catch {} },
    // exactly once: the first result wins, a late one is refused (returns false)
    result(claim, res) {
      const f = p('results', `${res.id}.json`);
      try { const fd = fs.openSync(f, 'wx'); fs.writeSync(fd, JSON.stringify({...res, at: Date.now()})); fs.closeSync(fd); }
      catch { try { fs.rmSync(claim, {force: true}); } catch {} return false; }
      try { fs.rmSync(claim, {force: true}); } catch {}
      return true;
    },
    readResult(id) { return readJson(p('results', `${id}.json`)); },
    // put back claims nobody heartbeated for ttl ms; returns the ids put back
    sweep(ttl) {
      const back = [];
      let names = [];
      try { names = fs.readdirSync(p('claimed')); } catch { return back; }
      for (const n of names) {
        const f = p('claimed', n);
        let st; try { st = fs.statSync(f); } catch { continue; }
        if (Date.now() - st.mtimeMs < ttl) continue;
        const id = n.replace(/@[^@]*\.json$/, '');
        if (fs.existsSync(p('results', `${id}.json`))) { try { fs.rmSync(f); } catch {} continue; }
        try { fs.renameSync(f, p('jobs', `${id}.json`)); back.push({id, from: n.slice(id.length + 1, -5)}); } catch {}
      }
      return back;
    },
    announce(node, facts) { writeAtomic(p('nodes', `${node}.json`), {node, ...facts, beat: Date.now()}); },
    liveNodes(ttl) {
      let names = []; try { names = fs.readdirSync(p('nodes')).filter(n => n.endsWith('.json')); } catch {}
      return names.map(n => readJson(p('nodes', n))).filter(x => x && Date.now() - x.beat < ttl);
    },
    pending() { try { return fs.readdirSync(p('jobs')).filter(n => n.endsWith('.json')).length; } catch { return 0; } },
    claimedCount() { try { return fs.readdirSync(p('claimed')).length; } catch { return 0; } },
  };
}

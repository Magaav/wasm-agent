// The rendezvous and relay of a peer that is NOT polling: for scripts/test-nodes-probe-not-attached.sh.
//
// WHAT IT REPRODUCES, from the real relay (rust/wa-rendezvous/src/rendezvous.rs): /lookup carries
// relay_attached, and /relay/send to a node that is not attached is HELD for ATTACH_HOLD = 20 s before it
// answers 504 node_not_attached. Both numbers are the ones the node runs against, so a fix that only works
// against a fast stub fails here: the hold is real, and the row asserts the relay was never asked at all.
//
// The peer advertises NO endpoint, so the direct path is not in play and the relay attach is the whole
// question - the case measured on 22/11.
import http from 'node:http';
import fs from 'node:fs';

const portFile = process.argv[2];
const logFile = process.argv[3];
const peerId = 'ab'.repeat(32);
const HOLD_MS = 20000; // ATTACH_HOLD, rendezvous.rs
const t0 = Date.now();
const log = (line) => fs.appendFileSync(logFile, (Date.now() - t0) + 'ms ' + line + '\n');
const CAPS = JSON.stringify({ capabilities: ['bash', 'read'], reason: 'asked' });

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  log('REQ ' + req.method + ' ' + url.pathname);
  let body = '';
  req.on('data', (c) => { body += c; });
  req.on('end', () => {
    if (url.pathname === '/nodes') {
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ nodes: [{ node_id: peerId, public_key: '11'.repeat(32), name: 'far-peer',
        role: 'master', online: true, endpoints: [] }] }));
      return;
    }
    if (url.pathname === '/lookup') {
      // THE FACT THE NODE MUST USE INSTEAD OF PAXING THE HOLD: this node is registered and NOT attached.
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ node_id: peerId, public_key: '11'.repeat(32), name: 'far-peer',
        role: 'master', relay_attached: false }));
      return;
    }
    if (url.pathname === '/relay/send') {
      // The real hold, then the real refusal. A caller that lands here loses 20 s (three attempts: 60 s).
      setTimeout(() => {
        res.statusCode = 504;
        res.setHeader('content-type', 'application/json');
        res.end(JSON.stringify({ error: 'node_not_attached', retry_after_ms: 750, waited_ms: HOLD_MS }));
        log('504 node_not_attached');
      }, HOLD_MS);
      return;
    }
    if (url.pathname === '/node/call') {
      // Reachable only if the node ignores the roster and dials an address no peer advertised.
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify({ reply: CAPS }));
      return;
    }
    res.statusCode = 404;
    res.end('{}');
  });
});
server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(portFile, String(server.address().port));
  log('LISTEN ' + server.address().port);
});

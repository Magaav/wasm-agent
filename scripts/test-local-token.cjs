// The node's local token (C1 of the local-token series): a real scratch node writes it, presenting it is the master,
// and nothing hands it to a child.
//
//   node scripts/test-local-token.cjs [path/to/wa]
//
// Rows, each printed as one line:
//   file      <home>/.wasm-agent/run/local-token-<port> is 0600 in a 0700 directory and holds 64 lowercase hex;
//   rotates   a restart on the same port writes a different token, and a clean exit (SIGTERM) removes the file;
//   master    X-WA-Session: <token> resolves as the master on /me; a wrong 64-hex value does not;
//   node-name /node/name refuses a guest session and an invalid one, and renames nothing; the token gets past the check;
//   sync-tick POST /sync/tick answers 404 (the tick runs in-process only);
//   env       the token is in neither the node's environment nor a tool child's (a bash call running env), nor its log;
//   hup-ignored a node started with SIGHUP ignored (nohup) survives a HUP and keeps its file: the cleanup handler is
//             installed only over a default disposition.
//
// The token is never printed: a failure names the row and the shape, not the value. The home is scratch
// (scripts/lib/scratch-node.cjs refuses the operator's), the provider is a local stub, nothing leaves the machine.
const fs = require('fs'), path = require('path'), crypto = require('crypto'), assert = require('assert/strict');
const { spawn } = require('child_process');
const H = require('./lib/scratch-node.cjs');

const BIN = H.resolveBinary();
const home = fs.mkdtempSync(path.join(H.scratchRoot(), 'wa-local-token-'));
H.guardHome(home);
const db = path.join(home, 'node.db');
const runDir = path.join(home, '.wasm-agent', 'run');
const line = (row, text) => console.log('ok ' + row + ': ' + text);

let mock = null, node = null, toolCommand = null, toolCalls = 0;

// The stub model: while a tool command is armed, its first answer in a conversation is one bash call; then it ends.
function answer(body) {
  const fromTool = (body.messages || []).some((m) => m.role === 'tool');
  if (toolCommand && !fromTool) {
    toolCalls++;
    return { message: { role: 'assistant', content: null, tool_calls: [{ index: 0, id: 'local-token-call-' + toolCalls, type: 'function',
      function: { name: 'run', arguments: JSON.stringify({ code: 'return await tools.bash(' + JSON.stringify({ command: toolCommand }) + ');' }) } }] }, finish: 'tool_calls' };
  }
  return { message: { role: 'assistant', content: 'finished' }, finish: 'stop' };
}

async function boot(port, providerPort, { ignoreHup } = {}) {
  const clientPort = await H.freePort();
  const log = fs.openSync(path.join(home, 'node.log'), 'a');
  const args = ['serve', '--port', String(port), '--client-port', String(clientPort),
    '--ui', path.join(H.repoRoot(), 'ui'), '--db', db];
  // `ignoreHup` starts the node the way nohup does: SIGHUP inherited as SIG_IGN (bash's `trap ''` survives exec).
  const child = ignoreHup ? spawn('bash', ['-c', 'trap "" HUP; exec "$0" "$@"', BIN, ...args], {
    cwd: home, env: H.nodeEnv(home, providerPort), stdio: ['ignore', log, log], windowsHide: true,
  }) : spawn(BIN, args, {
    cwd: home, env: H.nodeEnv(home, providerPort), stdio: ['ignore', log, log], windowsHide: true,
  });
  const exited = new Promise((r) => child.once('exit', (code, signal) => r({ code, signal })));
  const base = 'http://127.0.0.1:' + port;
  await H.until(async () => {
    try { const r = await fetch(base + '/health', { signal: AbortSignal.timeout(5000) }); return r.ok; } catch { return false; }
  }, 'the scratch node answered /health in 60 s (log: ' + path.join(home, 'node.log') + ')');
  const call = async (route, { session, body, method } = {}) => {
    const headers = {};
    if (session !== undefined) headers['X-WA-Session'] = session;
    const response = await fetch(base + route, { method: method || (body !== undefined ? 'POST' : 'GET'), headers,
      ...(body !== undefined ? { body } : {}), signal: AbortSignal.timeout(30000) });
    const text = await response.text();
    let json = null; try { json = JSON.parse(text); } catch {}
    return { status: response.status, text, json };
  };
  // A clean stop is SIGTERM to the node; the helpers it started (the operations supervisor) follow their owner, and
  // the row waits for them so nothing outlives it.
  const stop = async () => {
    const kids = descendants(child.pid);
    child.kill('SIGTERM');
    const result = await exited;
    const deadline = Date.now() + 15000;
    while (kids.some(alive) && Date.now() < deadline) await H.sleep(100);
    for (const pid of kids.filter(alive)) { try { process.kill(pid, 'SIGKILL'); } catch {} }
    return result;
  };
  return { child, exited, call, stop };
}

function descendants(pid) {
  if (process.platform !== 'linux') return [];
  const parent = new Map();
  for (const entry of fs.readdirSync('/proc')) {
    if (!/^\d+$/.test(entry)) continue;
    try { const stat = fs.readFileSync('/proc/' + entry + '/stat', 'utf8'); parent.set(Number(entry), Number(stat.slice(stat.lastIndexOf(')') + 2).split(' ')[1])); } catch {}
  }
  const out = [], queue = [pid];
  while (queue.length) { const p = queue.shift(); for (const [c, pp] of parent) if (pp === p) { out.push(c); queue.push(c); } }
  return out;
}
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };

function readToken(port) {
  const file = path.join(runDir, 'local-token-' + port);
  const text = fs.readFileSync(file, 'utf8');
  return { file, text, token: text.trim() };
}

(async () => {
  mock = await H.startMock(answer);
  const providerPort = mock.address().port;
  const port = await H.freePort();
  node = await boot(port, providerPort);

  // file
  const first = readToken(port);
  assert.match(first.text, /^[0-9a-f]{64}\n$/, 'the token file holds one line of 64 lowercase hex');
  if (process.platform !== 'win32') {
    assert.equal(fs.statSync(first.file).mode & 0o777, 0o600, 'the token file is 0600');
    assert.equal(fs.statSync(runDir).mode & 0o777, 0o700, 'its directory is 0700');
  }
  line('file', 'run/local-token-' + port + ' mode ' + (fs.statSync(first.file).mode & 0o777).toString(8)
    + ', dir ' + (fs.statSync(runDir).mode & 0o777).toString(8) + ', 64 lowercase hex');

  // master
  const me = await node.call('/me', { session: first.token });
  assert.equal(me.status, 200, 'the token is admitted on /me');
  assert.equal(me.json && me.json.role, 'master', 'the token resolves as the master');
  let wrong = crypto.randomBytes(32).toString('hex');
  while (wrong === first.token) wrong = crypto.randomBytes(32).toString('hex');
  const notMe = await node.call('/me', { session: wrong });
  assert.ok(!(notMe.json && notMe.json.role === 'master'), 'a wrong token does not resolve as the master');
  line('master', 'token -> /me ' + me.status + ' role=master; wrong 64-hex -> /me ' + notMe.status + ' ' + ((notMe.json && (notMe.json.error || notMe.json.role)) || 'refused'));

  // node-name
  const nameOf = async () => {
    const nodes = await node.call('/nodes', { session: first.token });
    const host = (nodes.json && (nodes.json.nodes || nodes.json) || []).find?.((n) => n.kind === 'host');
    return host ? host.name : (nodes.json && JSON.stringify(nodes.json).match(/"name":"([^"]*)","kind":"host"/)?.[1]);
  };
  const before = await nameOf();
  const login = await node.call('/login', { body: 'guest' });
  const guest = login.json && login.json.session;
  assert.ok(guest, 'a guest session was issued (' + login.status + ')');
  const asGuest = await node.call('/node/name', { session: guest, body: JSON.stringify({ name: 'renamed-by-guest' }) });
  assert.equal(asGuest.json && asGuest.json.error, 'forbidden', 'a guest is refused: ' + asGuest.status + ' ' + asGuest.text.slice(0, 120));
  const asInvalid = await node.call('/node/name', { session: 'not-a-session-' + crypto.randomBytes(8).toString('hex'), body: JSON.stringify({ name: 'renamed-by-invalid' }) });
  assert.ok(asInvalid.status !== 200 || (asInvalid.json && asInvalid.json.error), 'an invalid session is refused: ' + asInvalid.status);
  const afterRefusals = await nameOf();
  assert.equal(afterRefusals, before, 'nothing was renamed by the refused callers');
  // The control: the token gets PAST the caller check. A master's rename then moves the checkout's branch, and a
  // scratch home is no checkout, so it stops there by name - which is what proves "forbidden" above is the caller
  // check and not the rename failing on its own. (A real rename is not done here: it would move a git branch.)
  const asMaster = await node.call('/node/name', { session: first.token, body: JSON.stringify({ name: 'renamed-by-token' }) });
  assert.ok(asMaster.json && asMaster.json.error !== 'forbidden', 'the token passes the caller check: ' + asMaster.text.slice(0, 120));
  line('node-name', 'guest -> ' + asGuest.status + ' forbidden; invalid -> ' + asInvalid.status + ' ' + ((asInvalid.json && asInvalid.json.error) || '')
    + '; name unchanged (' + before + '); token -> past the check (' + ((asMaster.json && asMaster.json.error) || 'ok') + ')');

  // sync-tick
  const tick = await node.call('/sync/tick', { method: 'POST', session: first.token, body: '' });
  assert.equal(tick.status, 404, 'POST /sync/tick has no HTTP route: ' + tick.status + ' ' + tick.text.slice(0, 80));
  line('sync-tick', 'POST /sync/tick -> ' + tick.status);

  // env
  if (process.platform === 'linux') {
    const environ = fs.readFileSync('/proc/' + node.child.pid + '/environ', 'utf8');
    assert.ok(environ.length > 0, 'the node environment was read');
    assert.ok(!environ.includes(first.token), 'the token is not in the node environment');
  }
  // A real tool child: one turn whose (stub) model calls bash, which writes its own environment to a file.
  const childEnv = path.join(home, 'tool-child.env');
  toolCommand = 'env > ' + JSON.stringify(childEnv);
  const turn = await node.call('/chat', { session: first.token, body: JSON.stringify({ text: 'fixture: print the environment', thread: 'local-token-env' }) });
  await H.until(() => fs.existsSync(childEnv) && fs.statSync(childEnv).size > 0, 'the tool child wrote its environment (chat ' + turn.status + ' ' + turn.text.slice(0, 120) + ')');
  await H.sleep(200);
  const shellEnv = fs.readFileSync(childEnv, 'utf8');
  assert.ok(/(^|\n)PATH=/.test(shellEnv), 'the tool child printed its environment');
  assert.ok(!shellEnv.includes(first.token), 'the token is not in a tool child environment');
  const shell = { text: shellEnv };
  assert.ok(!fs.readFileSync(path.join(home, 'node.log'), 'utf8').includes(first.token), 'the token is not in the node log');
  line('env', 'absent from /proc/<node>/environ, from a tool child running env (' + shell.text.split('\n').filter(Boolean).length + ' variables), and from node.log');

  // rotates
  const stopped = await node.stop();
  node = null;
  assert.ok(!fs.existsSync(first.file), 'a clean exit (SIGTERM) removed the token file');
  node = await boot(port, providerPort);
  const second = readToken(port);
  assert.match(second.text, /^[0-9a-f]{64}\n$/);
  assert.notEqual(second.token, first.token, 'a restart writes a new token');
  const stale = await node.call('/me', { session: first.token });
  assert.ok(!(stale.json && stale.json.role === 'master'), 'the previous boot token is no longer the master');
  const fresh = await node.call('/me', { session: second.token });
  assert.equal(fresh.json && fresh.json.role, 'master', 'the new token is the master');
  const stoppedAgain = await node.stop();
  node = null;
  assert.ok(!fs.existsSync(second.file), 'the second clean exit removed the file too');
  line('rotates', 'exit ' + (stopped.signal || stopped.code) + ' removed the file; restart on :' + port
    + ' wrote a different token; the old one -> ' + stale.status + '; exit ' + (stoppedAgain.signal || stoppedAgain.code) + ' removed it again');

  // hup-ignored: a node that inherited SIGHUP as ignored keeps ignoring it - it does not die, and its file stays.
  if (process.platform !== 'win32') {
    node = await boot(port, providerPort, { ignoreHup: true });
    const third = readToken(port);
    process.kill(node.child.pid, 'SIGHUP');
    await H.sleep(1500);
    assert.equal(node.child.exitCode, null, 'the node is still running after a SIGHUP it inherited as ignored');
    assert.equal(node.child.signalCode, null, 'the node was not killed by the SIGHUP');
    const after = await node.call('/me', { session: third.token });
    assert.equal(after.json && after.json.role, 'master', 'the node still answers, and its token is still the master');
    assert.ok(fs.existsSync(third.file), 'the token file is still there after the ignored SIGHUP');
    const stoppedHup = await node.stop();
    node = null;
    assert.ok(!fs.existsSync(third.file), 'SIGTERM (still the default) removed it');
    line('hup-ignored', 'SIGHUP to a node started with HUP ignored: still running, /me ' + after.status + ' master, file present; exit '
      + (stoppedHup.signal || stoppedHup.code) + ' removed it');
  }
  console.log('PASS test-local-token');
})().catch((error) => {
  console.error('FAIL test-local-token: ' + (error && error.message || error));
  process.exitCode = 1;
}).finally(async () => {
  if (node) { try { await node.stop(); } catch {} }
  if (mock) mock.close();
  if (process.exitCode) console.error('  kept: ' + home);
  else fs.rmSync(home, { recursive: true, force: true });
});

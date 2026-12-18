// WA_BIN=/absolute/path/to/wa node scripts/test-table-submit-pty.mjs
import assert from 'node:assert/strict';
import os from 'node:os';
import path from 'node:path';
import fs from 'node:fs';
import http from 'node:http';
import {fileURLToPath} from 'node:url';
import {setTimeout as sleep} from 'node:timers/promises';
import {tmuxSession} from './lib/tmux-session.mjs';

const bin = process.env.WA_BIN || process.env.FAST_BIN;
assert(bin?.startsWith('/'), 'set WA_BIN to an absolute path');
const home = fs.mkdtempSync(path.join(os.tmpdir(), 'wa-table-'));
const table = ['| Key | Description |', '| --- | --- |',
  ...Array.from({length: 90}, (_, i) => `| item${i} | Example setting number ${i} |`), '', 'tablecomplete'].join('\n');
const prompt = ['alphaquery', 'betaquery', 'gammaquery', 'deltaquery', 'epsilonquery'];
const requests = [];
const server = http.createServer(async (req, res) => {
  if (req.method !== 'POST') return res.end('{}');
  let body = '';
  for await (const chunk of req) body += chunk;
  requests.push(body);
  const turn = requests.length;
  res.writeHead(200, {'content-type': 'text/event-stream'});
  res.flushHeaders();
  if (turn === 2) await sleep(3200);
  const send = choice => res.write(`data: ${JSON.stringify({id:`test-${turn}`, choices:[{index:0, ...choice}]})}\n\n`);
  send({delta:{role:'assistant', content:turn === 1 ? table : 'firstreply\n'}});
  send({delta:{}, finish_reason:'stop'});
  res.end('data: [DONE]\n\n');
});
await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
const env = {
  HOME:home, PATH:'/usr/bin:/bin', TERM:'xterm-256color', LANG:'C.UTF-8', TMPDIR:home,
  WASM_AGENT_HOME:home, WASM_AGENT_LUA_ROOT:fileURLToPath(new URL('../', import.meta.url)),
  WASM_AGENT_ORCHESTRATION_DEFAULT:'off', WASM_AGENT_PROVIDER:'opencode-go',
  WASM_AGENT_LLM_BASE_URL:`http://127.0.0.1:${server.address().port}`,
  WASM_AGENT_LLM_API_KEY:'test-only', WASM_AGENT_LLM_MODEL:'deepseek-v4.1-flash',
  WASM_AGENT_PI_MODELS_STORE:home+'/none', WASM_AGENT_MANAGED:'0', WASM_AGENT_PROVIDER_RETRIES:'0',
  WA_SKIP_UPDATE_CHECK:'1', WASM_AGENT_CLI_OPENING:'off', NO_PROXY:'127.0.0.1,localhost',
};
const {tmux, killServer} = tmuxSession('wa-table-submit');
function run(...args) {
  const result = tmux(args);
  assert.equal(result.status, 0, result.stderr);
  return result.stdout;
}
let pane = '';
async function until(test) {
  const deadline = Date.now()+15000;
  do {
    pane = run('capture-pane','-p');
    if (test()) return;
    await sleep(40);
  } while (Date.now()<deadline);
  throw Error('timeout: '+test);
}
try {
  run('-f','/dev/null','new-session','-d','-x','120','-y','40','-c',home,
    '/usr/bin/env','-i',...Object.entries(env).map(([k,v])=>`${k}=${v}`),bin,'--db',home+'/ledger.db','chat');
  await until(()=>pane.includes('Type a message'));
  run('send-keys','show table','Enter');
  await until(()=>pane.includes('tablecomplete'));
  await sleep(500);
  run('send-keys', ...prompt.flatMap((line,i)=>i ? ['C-j',line] : [line]));
  await until(()=>pane.includes('epsilonquery'));
  run('send-keys','Enter');
  const start = Date.now();
  let frames = 0, twoSeconds = 0, last = 0, maxGap = 0;
  const ticks = new Set();
  await until(() => {
    const elapsed = Date.now() - start;
    maxGap = Math.max(maxGap, elapsed - last);
    last = elapsed;
    frames++;
    const rows = pane.split('\n');
    // Physical rows, not joined scrollback: neither a blank strip nor a
    // surviving scrollbar alone should hide a break in the table.
    const end = rows.findIndex(row => row.startsWith('└─'));
    const first = rows.findIndex(row => row.startsWith('│ item'));
    assert(first >= 0 && first <= 1 && end - first >= 12, 'missing table tail');
    for (let i = first; i < end; i++) {
      assert(rows[i].startsWith(`│ item${90 - end + i} `), `broken table row ${i}`);
    }
    const bottom = rows.findIndex(row => row.includes('epsilonquery'));
    for (let i = 0; i <= bottom; i++) {
      assert.match(rows[i], /^.{119}[│┃]$/u, `broken scrollbar row ${i}`);
    }
    for (const line of prompt) assert.equal(pane.split(line).length, 2, line);
    assert(bottom > end, 'prompt below previous table');
    const tick = rows.at(-6)?.match(/·(\d+)s Δ↑/u);
    if (tick) ticks.add(tick[1]);
    if (elapsed >= 2000) assert(pane.includes('Type a message'), 'draft cleared');
    if (!twoSeconds && elapsed >= 2000) twoSeconds = elapsed;
    return pane.includes('firstreply');
  });
  assert.equal(requests.length, 2);
  assert(requests[1].includes(JSON.stringify(prompt.join('\n')).slice(1,-1)), 'one multiline request');
  assert(ticks.size >= 2, 'ticker advanced');
  assert(maxGap < 250, 'sampling stalled');
  assert(twoSeconds && twoSeconds < 2250, 'sample near 2s');
  console.log(`table-submit: ${frames} frames, ${ticks.size} ticks, sampled ${twoSeconds}ms, reply ${last}ms, max gap ${maxGap}ms`);
} catch (error) {
  console.error(pane, requests.length);
  throw error;
} finally {
  killServer();
  server.close();
  fs.rmSync(home,{recursive:true,force:true});
}

// Disposable profile, loopback static files, fixture chat. Never run a node.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {once} from 'node:events';
import {existsSync, mkdtempSync, readFileSync, rmSync, statSync} from 'node:fs';
import {createServer} from 'node:http';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {fileURLToPath} from 'node:url';

const root = fileURLToPath(new URL('../ui/', import.meta.url));
const chrome = process.env.WA_CHROMIUM || ['/usr/bin/chromium', '/usr/bin/google-chrome',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  ...[process.env.ProgramFiles, process.env['ProgramFiles(x86)']].filter(Boolean)
    .flatMap(dir => [join(dir,'Microsoft/Edge/Application/msedge.exe'), join(dir,'Google/Chrome/Application/chrome.exe')])
].find(p => existsSync(p));
// A release runner can count the absence of a browser separately. An invalid
// override, launch error or assertion must still fail, as must a direct run.
if (!chrome && process.argv.includes('--if-available')) process.exit(77);
assert(chrome, 'Set WA_CHROMIUM to a Chromium executable');
const requests = [];
let fault = '', releaseGuest;
const types = {js:'text/javascript', css:'text/css', html:'text/html', wasm:'application/wasm',
  ttf:'font/ttf', png:'image/png', json:'application/json', webmanifest:'application/manifest+json'};
const server = createServer((req,res) => {
  const path = new URL(req.url, 'http://localhost').pathname.slice(1) || 'index.html';
  requests.push(path);
  res.setHeader('Cache-Control','no-store');
  if (path === 'terminal/display.wasm') {
    if (fault === 'missing') { res.writeHead(404); res.end(); return; }
    if (fault === 'slow') {
      releaseGuest = () => res.end(readFileSync(join(root,path)));
      return;
    }
  }
  const file = join(root, path);
  if (!/^(?:fonts\/|terminal\/)?[\w.-]+$/.test(path) || !existsSync(file) || !statSync(file).isFile()) {
    res.writeHead(404); res.end(); return;
  }
  let data = readFileSync(file);
  if (path === 'index.html') {
    data = data.toString().replace('<script src="app.js">', '<script src="test-fixtures.js"></script><script src="app.js">');
  }
  if (path === 'test-fixtures.js' && fault === 'phone') {
    // Give the real renderer enough history to scroll. On desktop, discovery
    // would pick a different thread if the phone's saved selection were lost.
    data += `
      window.__fixtures.session.messages.at(-1).content += '\\n\\nScroll this reply.'.repeat(30);
      if (location.search === '?probe=handoff') window.__fixtures.sessions.sessions.reverse();`;
  }
  res.setHeader('Content-Type', types[path.split('.').pop()] || 'application/octet-stream');
  res.end(data);
});
await new Promise(resolve => server.listen(0,'127.0.0.1',resolve));
const base = `http://127.0.0.1:${server.address().port}/`;
const home = mkdtempSync(join(tmpdir(),'wa-surface-'));
const child = spawn(chrome, ['--remote-debugging-pipe','--headless','--disable-background-networking',
  '--disable-default-apps','--no-first-run','--no-default-browser-check','--user-data-dir='+home,'about:blank'],
  {stdio:['ignore','ignore','inherit','pipe','pipe']});
let sessionId, serial = 0, buffer = '';
const calls = new Map(), errors = [];
const stopped = new Promise(resolve => child.on('close', resolve));
function terminate(error) {
  for (const call of calls.values()) call.reject(error);
  calls.clear();
}
child.on('error', terminate);
// A browser which exits mid-command can close either CDP pipe. Reject the
// outstanding call through the same finally block that removes the profile.
child.stdio[3].on('error', terminate);
child.stdio[4].on('error', terminate);
child.on('exit', () => terminate(Error('browser exited')));
function ask(method, params = {}) {
  if (child.exitCode !== null || child.signalCode) throw Error('browser closed');
  return new Promise((resolve,reject) => {
    const id = ++serial;
    calls.set(id,{resolve,reject});
    child.stdio[3].write(JSON.stringify({id,method,params,sessionId})+'\0');
  });
}
child.stdio[4].setEncoding('utf8');
child.stdio[4].on('data', chunk => {
  buffer += chunk;
  let end;
  while ((end = buffer.indexOf('\0')) !== -1) {
    const msg = JSON.parse(buffer.slice(0,end));
    buffer = buffer.slice(end+1);
    if (msg.method === 'Runtime.exceptionThrown') errors.push(msg.params.exceptionDetails.text);
    const call = calls.get(msg.id);
    if (!call) continue;
    calls.delete(msg.id);
    if (msg.error) call.reject(Error(msg.error.message)); else call.resolve(msg.result);
  }
});
async function evaluate(expression) {
  const reply = await ask('Runtime.evaluate', {expression,returnByValue:true,awaitPromise:true});
  assert(!reply.exceptionDetails, reply.exceptionDetails?.exception?.description);
  return reply.result.value;
}
const pause = ms => new Promise(resolve => setTimeout(resolve,ms));
async function until(expr) {
  const end = Date.now()+7000;
  do {
    if (await evaluate(expr)) return;
    await pause(35);
  } while (Date.now() < end);
  assert.fail(`timeout: ${expr}`);
}
const timer = setTimeout(() => { terminate(Error('browser timeout')); child.kill(); },45000);
try {
  // Do not send CDP commands until the executable has actually started.
  await once(child, 'spawn');
  const {targetId} = await ask('Target.createTarget',{url:'about:blank'});
  ({sessionId} = await ask('Target.attachToTarget',{targetId,flatten:true}));
  await ask('Page.enable'); await ask('Runtime.enable');
  await ask('Page.addScriptToEvaluateOnNewDocument',{source:`
    window.ink = 0;
    window.fallback = false;
    const warn = console.warn;
    console.warn = (...args) => {
      if (String(args[0]).includes('Terminal presentation unavailable')) fallback = true;
      warn(...args);
    };
    const put = CanvasRenderingContext2D.prototype.fillText;
    CanvasRenderingContext2D.prototype.fillText = function(...args) {
      if (this.canvas.closest('#chat')) ink++;
      return put.apply(this,args);
    };
    window.shell = () => document.querySelector('#chat');
    window.opening = () => shell()?.region?.querySelector('canvas');
    window.checkComposer = () => {
      const v = visualViewport;
      for (const el of [shell().form, shell().input, shell().send]) {
        const r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0 || r.left < v.offsetLeft || r.top < v.offsetTop ||
            r.right > v.offsetLeft + v.width || r.bottom > v.offsetTop + v.height)
          throw Error(el.tagName + ' outside visual viewport: ' + JSON.stringify(r));
      }
    };
  `});
  const viewport = (width,height,mobile) => ask('Emulation.setDeviceMetricsOverride',
    {width,height,deviceScaleFactor:1,mobile});
  for (const mode of ['stock','desktop','wide','phone','reduced','missing','slow']) {
    fault = mode;
    if (mode === 'phone') await evaluate('localStorage.clear()');
    const reduced = mode === 'reduced', phone = mode === 'phone' || reduced;
    await viewport(phone ? 390 : mode === 'wide' ? 2560 : 1120,phone ? 844 : 870,phone);
    await ask('Emulation.setEmulatedMedia',{features:[{name:'prefers-reduced-motion',value:reduced?'reduce':'no-preference'}]});
    const url = base + (mode === 'stock' ? '' : '?surface=terminal&probe='+mode);
    await ask('Page.navigate',{url});
    await until(`location.href === ${JSON.stringify(url)} && document.readyState === 'complete' && !!shell()?.input`);
    await until(`shell().content.textContent.includes('Which config file')`);
    if (mode === 'stock') {
      assert(!requests.some(x => x.startsWith('terminal/') || x === 'omni.js'));
      assert(!await evaluate('shell().dataset.surface'));
      continue;
    }
    await until(`shell().dataset.surface === 'terminal'`);
    assert.equal(await evaluate('getComputedStyle(shell()).backgroundColor'),'rgb(26, 27, 38)');
    assert.match(await evaluate('getComputedStyle(shell().input).fontFamily'),/WA Mono/);
    if (mode === 'missing' || mode === 'slow') {
      if (mode === 'missing') await until('fallback');
      else {
        const end = Date.now()+5000;
        while (!releaseGuest && Date.now()<end) await pause(25);
        assert(releaseGuest, 'expected a pending guest request');
      }
      await evaluate('shell().input.focus()');
      await ask('Input.insertText',{text:'still typing'});
      if (mode === 'slow') releaseGuest();
      await pause(350);
      assert.equal(await evaluate('shell().input.value'),'still typing');
      assert.equal(await evaluate('ink'),0);
      assert(!await evaluate('!!opening()'));
      await evaluate('localStorage.clear()');
      continue;
    }
    if (reduced) {
      await pause(250);
      assert.equal(await evaluate('ink'),0);
      assert(!await evaluate('!!opening()'));
      continue;
    }
    if (mode === 'wide') assert(await evaluate('shell().region.clientWidth >= 2188'));
    await until('ink > 0 && !!opening()');
    await until(`(() => {const c=opening(); if(!c)return false;
      const bytes=c.getContext('2d').getImageData(0,0,c.width,c.height).data;
      for(let i=3;i<bytes.length;i+=4)if(bytes[i])return true;return false;})()`);
    if (phone) {
      await ask('Emulation.setTouchEmulationEnabled',{enabled:true});
      const touch = (type,point) => ask('Input.dispatchTouchEvent',{type,touchPoints:point ? [point] : []});
      const tapComposer = async () => {
        const point = await evaluate(`(() => {
          checkComposer();
          // Boot already focuses the input. Make the tap earn focus again.
          shell().input.blur();
          window.tapped = false;
          shell().input.addEventListener('touchend', () => { window.tapped = true; }, {once:true});
          const r = shell().input.getBoundingClientRect();
          return {x:r.left+r.width/2, y:r.top+r.height/2};
        })()`);
        await touch('touchStart',point);
        await touch('touchEnd');
        await until('window.tapped && document.activeElement === shell().input');
      };
      await tapComposer();
      await ask('Input.insertText',{text:'first key'});
      await until('!opening()');
      // Drag toward older messages through the browser's input path, not scrollTop.
      await until('shell().content.scrollTop > 120');
      const [x,y,before] = await evaluate(`(() => {
        const list = shell().content, r = list.getBoundingClientRect();
        return [r.left+r.width/2, r.top+r.height/3, list.scrollTop];
      })()`);
      await touch('touchStart',{x,y});
      for (const dy of [30,60,90,120]) await touch('touchMove',{x,y:y+dy});
      await until(`shell().content.scrollTop < ${before - 32}`);
      // End the drag without a fling that could consume the next tap.
      await touch('touchCancel');
      assert(await evaluate('document.activeElement === shell().input'), 'focus lost during touch scroll');
      // Smaller viewport, landscape, portrait and a narrower phone. No OS keyboard here.
      for (const [width,height] of [[390,480],[844,390],[390,844],[360,800]]) {
        await viewport(width,height,true);
        await until(`innerWidth === ${width} && innerHeight === ${height}`);
        await evaluate('new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => done(true))))');
        assert(await evaluate('document.activeElement === shell().input'), 'focus lost at '+width+'x'+height);
        await tapComposer();
        assert.deepEqual(await evaluate(`[shell().input.value, localStorage.getItem('wa-chat-session'),
          shell().content.textContent.includes('Which config file')]`),
          ['first key','aaaaaaaa-0000-0000-0000-000000000001',true], `${width}x${height}`);
      }
      await ask('Emulation.setTouchEmulationEnabled',{enabled:false});
      // Cross a document boundary into the stock UI with only the shared profile.
      await viewport(1120,870,false);
      await ask('Page.navigate',{url:base+'?probe=handoff'});
      await until(`location.search === '?probe=handoff' && shell()?.content?.textContent.includes('Which config file')`);
      assert(!await evaluate('shell().dataset.surface'));
      await evaluate('checkComposer()');
      assert.equal(await evaluate('shell().input.value'),'first key');
      // The fixture returns the same transcript for any ID: check the request too.
      assert.equal(await evaluate(`(() => {
        const request = __calls.map(c => new URL(c.url, location.href)).find(u => u.pathname === '/session');
        return request?.searchParams.get('id');
      })()`), 'aaaaaaaa-0000-0000-0000-000000000001');
      await evaluate('localStorage.clear()');
    } else {
      const [width,ink] = await evaluate('[opening().width,window.ink]');
      await viewport(850,700,false);
      await until(`opening()?.width < ${width} && ink > ${ink}`);
      await until('!opening()');
    }
    assert(await evaluate(`shell().content.textContent.includes('Which config file')`));
  }
  assert(requests.includes('terminal/display.wasm'));
  assert.deepEqual(errors,[]);
  console.log('omni surface: stock unchanged, guest pixels, desktop and wide resize, emulated touch scroll, focus, composer, draft and desktop session restore, reduced motion, missing guest and early input passed');
} finally {
  clearTimeout(timer);
  server.close(); server.closeAllConnections();
  if (child.exitCode === null && !child.signalCode) child.kill();
  await stopped;
  rmSync(home, {recursive:true,force:true,maxRetries:5});
}

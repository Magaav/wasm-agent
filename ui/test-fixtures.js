// Fixture data for scripts/test-ui.ps1, loaded before app.js.
//
// This is what makes the data-driven half of the UI testable: without it every
// panel renders its error path, and any assertion about it is an assertion about
// failure. With it, opening a view and asserting its contents is deterministic.
// A shell that records what the page asks it to do, for the checks that need one. Deliberately *not*
// installed here: the page must be loaded without a shell first, because a page that assumes one is a page
// that breaks in a browser, and that degradation is itself checked. The harness installs this with
// `__setShell` only for the window path.
window.__makeShell = () => ({
  calls: [],
  openView(view, url) { window.__shellCalls.push({ call: "openView", view: view, url: url }); },
  closeView() { window.__shellCalls.push({ call: "closeView" }); },
  setMode(mode, w, h) { window.__shellCalls.push({ call: "setMode", mode: mode, w: w, h: h }); },
  expand() { window.__shellCalls.push({ call: "expand" }); },
  compact() { window.__shellCalls.push({ call: "compact" }); },
  maximize() { window.__shellCalls.push({ call: "maximize" }); },
  // The shell is the only thing that can raise a Windows notification, so the fake one answers like the
  // real one: a result object, recorded so a check can assert an *absent* call instead of a rendered
  // effect. `__notifyDenied` models the shell that is present but cannot raise (see rust/wa-window).
  notify(options) {
    window.__shellCalls.push({ call: "notify", title: options?.title, body: options?.body, diagnostic: options?.diagnostic === true });
    return Promise.resolve(window.__notifyDenied
      ? { supported: false, delivered: false, reason: "fixture: the platform refused the identity" }
      : { supported: true, delivered: true, identity: "WasmAgent.Window", app_name: "wasm-agent",
          reason: "accepted by the Windows notification platform" });
  },
  notifySupport() {
    window.__shellCalls.push({ call: "notifySupport" });
    return Promise.resolve({ supported: true, delivered: false, identity: "WasmAgent.Window", app_name: "wasm-agent",
      reason: "ready: notifications are enabled for WasmAgent.Window" });
  },
});
window.__shellCalls = [];

window.__fixtures = {
  version: { version: "test" },
  jobs: {jobs: [{id:'fixture-job', name:'<img src=x onerror=alert(1)>', enabled:false, revision:1,
    trigger:{kind:'event',topic:'fixture.message'}, action:{kind:'wake',session:'fixture',prompt:'review only'},
    queued:0, source_status:'waiting for explicit event ingress'},
  // A deterministic job that carries controls: the shape the Engine shows as fields. It is enabled and
  // revision 4 so a control change has something visibly to move.
  {id:'fixture-copilot', name:'Fixture copilot', enabled:true, revision:4,
    controls:{grace_seconds:300, max_age_seconds:600},
    trigger:{kind:'schedule',every_seconds:30}, action:{kind:'run',script:'fixture-read.sh',timeout_seconds:60},
    queued:0, source_status:'scheduled'}]},
  // The `/update` report. Shaped like the node's answer (lua/core/update.lua), because the window
  // shows the node's own sentence rather than inventing one: a fixture that invents its own wording
  // would let the two drift and still pass.
  update: {
    ok: true, queued: true, status: "queued", commit: "abc1234", dirty: 0,
    tree: "C:/work/foundation", candidate: "C:/work/foundation/rust/target/release/wa.exe",
    request: "C:/Users/test/.wasm-agent/sentinel/requests/1789987058-5708.json",
    reason: "/update: install the build in C:/work/foundation",
    message: "queued: the sentinel will install abc1234 once this node is idle. This is not done yet.",
    next: "the sentinel performs it when this node is idle.",
  },
  // The `/efficiency` read behind the window's `/efficiency_report`. Preformatted text, shaped
  // like the node's answer (lua/core/efficiency.lua) - the window shows the node's own report
  // rather than building one, so a fixture with its own wording would let the two drift.
  efficiency: {
    session_id: "session-fixture-1",
    text: "efficiency report - session fixture\n  last call\n    prompt 1,000 tok   cache read 900 (90.0%)   uncached input 100   cache write 0   prefix append_only (12 appended, 40 shared)\n  session totals (3 inference calls)\n",
  },
  models: {
    model: "fixture-model", provider: "fixture", configured: true,
    context_limit: 128000, database: "/tmp/fixture.db",
    node_name: "foundation", node_worktree: "foundation",
    base_url: "http://fixture.invalid", usage: {},
    reasoning:{supported:true,levels:['low','high'],selected:'high',source:'fixture'},
    observability:{available:true,scope:'session',session_id:'fixture-session',since:1,
      total:{calls:3,failed:1,prompt:12000,input:2000,cacheRead:10000,cacheWrite:0,output:400,
        reasoning:200,reasoning_unknown:0,missing_usage:0,missing_cache:0,unpriced:3,cost_known:false,cache_known:true},
      inference:{calls:2,ms:2000},compaction:{calls:1,prompt:3000,output:200,ms:1000},
      last:{normalized:{prompt:6000,reasoning:100},finish_reason:'stop'},
      last_request:{model:'previous-model',provider:'fixture',settings:{reasoning:{selected:'low'},output_limit:16000},
        prompt_shape:{system_bytes:1200,schema_bytes:800,user_bytes:300,assistant_bytes:900,
          tool_result_bytes:400,reasoning_source_bytes:200,tool_arguments_source_bytes:100,
          tool_calls:3,tool_results:3}},
      context:{unsummarized_rows:620,summary_watermark:10},pending:1,tool_calls:2,tool_failures:1,
      runs:1,incomplete_runs:0,compaction_failures:1,errors:[]},
  },
  reasoning:{error:'unsupported_reasoning_level'},
  'observability/events':{error:'fixture_export_failure'},
  sessions: {
    sessions: [
      {
        id: "aaaaaaaa-0000-0000-0000-000000000001", title: "unfinished thread",
        mode: "chat", message_count: 61, updated_at: Math.floor(Date.now() / 1000) - 3600,
        state: "unfinished", state_detail: "stopped after a tool result with no next step",
      },
      {
        id: "bbbbbbbb-0000-0000-0000-000000000002", title: "settled thread",
        mode: "chat", message_count: 12, updated_at: Math.floor(Date.now() / 1000) - 120,
        state: "answered", state_detail: "the last message is a reply",
      },
    ],
  },
  // The transcript the standalone page restores at boot: this is what the observed page shows, so a
  // screenshot of `ui/` is a chat rather than a "no fixture for session" retry banner - a banner a
  // a worker (a subagent) reads as a broken layout and has no way to tell from one. The rows use every shape a
  // bubble can take (a turn with reasoning and one call whose result is shown, an answer with its run
  // duration, and a change with its diff topic), because that is what the layout has to be judged on.
  //
  // `scripts/test-ui.ps1` needs boot to see *no* transcript (it installs its own `session` fixture
  // after boot, so its early checks are about an untouched page), so it sets `__waNoDefaultSession`
  // before this file loads; the key is then deleted below, because a neutralised route must be
  // *absent* - the stub would otherwise find the key and answer 200 with nothing, which is not the
  // "no fixture" path a harness that installs its own transcript after boot is testing.
  session: {
    session: { id: "aaaaaaaa-0000-0000-0000-000000000001", title: "config module audit" },
    state: { state: "answered", detail: "the last message is a reply" },
    messages: [
      { seq: 1, role: "user", created_at: Math.floor(Date.now() / 1000) - 600, tool_calls: [],
        content: "Which config file does the node read, and did it change yesterday?" },
      { seq: 2, role: "assistant", created_at: Math.floor(Date.now() / 1000) - 598, ok: 1,
        content: "", reasoning: "The module names CONFIG_FILE; check it and yesterday's change.",
        tool_calls: [{ id: "c1", type: "function", function: { name: "read", arguments: "{\"path\":\"lua/core/paths.lua\"}" } }] },
      { seq: 3, role: "tool", tool_call_id: "c1", tool_name: "read", ok: 1, created_at: Math.floor(Date.now() / 1000) - 596,
        content: "CONFIG_FILE = ~/.wasm-agent/config\nLEGACY_CONFIG = ~/.wasm-agent.json", tool_calls: [] },
      { seq: 4, role: "assistant", created_at: Math.floor(Date.now() / 1000) - 590, ok: 1, ms: 5200,
        content: "It reads `CONFIG_FILE` (`~/.wasm-agent/config`), with `LEGACY_CONFIG` still honoured as a fallback.\n\nYesterday's change added the legacy fallback and documented it. Two files moved:",
        tool_calls: [],
        changes: { added: 3, removed: 1, files: [
          { path: "lua/core/paths.lua", added: 3, removed: 1, created: false, recorded: true },
          { path: "docs/CONFIG.md", added: 4, removed: 0, created: true, recorded: true },
        ] } },
    ],
  },
  me: { user: { id: "master", name: "master" }, role: "master" },
  // What the node says about right now. The window asks this before believing a run is over, so a
  // notice can be taken down when the thread is settled - and a run that completed is not "unfinished".
  health: { current: null, operations: [], ok: true, queue: 0, stalled_ms: 0, worker: "alive",
    // The node's own subagent view, which the orchestrator shows verbatim beside the rows: the local
    // runtime's live counts and what it has settled. Shaped like /health (rust/wa-host/src/serve.rs).
    subagents: { running: 2, queued: 1, active: 3 },
    subagents_detail: { running: 2, queued: 1, active: 3, recovery_error: null,
      settled: { cancelled: 1, completed: 4, failed: 1, unknown: 0 } } },
  // `POST /runs` is the node-side cancel/status route. Keep an explicit acknowledgment in the
  // fixture so Stop must prove the node accepted cancellation before changing its UI state.
  runs: { ok: true, conversation: "fixture", runs: [], cancelled: false },
  runsCancelRefuse: false,
  subagents: {subagents:[{subagent_id:'child-a',session_id:'child-session-a',parent_session_id:'aaaaaaaa-0000-0000-0000-000000000001',
    profile:'explore',execution_node:'local',title:'investigate A',prompt:'<img src=x onerror=alert(1)> investigate A',state:'running',settled:false},
    {subagent_id:'child-b',session_id:'child-session-b',parent_session_id:'aaaaaaaa-0000-0000-0000-000000000001',
    profile:'explore',title:'investigate B',prompt:'investigate B',state:'cancelled',settled:true}]},
  // The dispatcher's own view of the fleet: the placement policy plus one row per machine, so a
  // child's `execution_node` can be shown as the peer's *name* rather than its 32-hex id.
  fleet: {policy:{enabled:false,nodes:[]},nodes:[
    {id:'aaaaaaaa-1111-2222-3333-444444444444',node_id:'aaaaaaaa-1111-2222-3333-444444444444',name:'foundation',kind:'host',local_node:true,online:true},
    {id:'bbbbbbbb-5555-6666-7777-888888888888',node_id:'bbbbbbbb-5555-6666-7777-888888888888',name:'openclaw',kind:'peer',local_node:false,online:true}]},
  taskProfiles:{profiles:[{id:'explore',description:'Read-only investigation',available:true}]},
  'session/fork':{ok:true,session_id:'fork-fixture',workspace:{state:'allocated'}},
  // `POST /operation` with `action:'read'`: the running operation's output page. The progress
  // check overwrites this with the line it wants to see.
  operation: { content: "", offset: 0, next_offset: 0, bytes: 0, eof: true },
  // The resume path posts a run. It must be answered *here*: the fallback below used to forward an
  // unstubbed route to the real node, and since the app now auto-resumes a failed session, a run of this
  // harness queued 33 real runs on a live node before anyone noticed. A test that spends runs is not a
  // test. The body is deliberately not a stream: `send` fails to read it, catches, and the checks that
  // matter are about what the UI said, not what the model replied.
  chat: { ok: true, reply: "(the harness does not run a model)" },
  users: { users: [] },
  nodes: {
    nodes: [
      {
        id: "aaaaaaaa-1111-2222-3333-444444444444", node_id: "aaaaaaaa-1111-2222-3333-444444444444",
        name: "foundation", kind: "host", role: "master", online: true, local_node: true,
        worktree: "foundation", endpoints: {},
        resources: { cpu: { used_percent: 12.6, logical_cores: 8 },
          memory: { used_percent: 41.2, total_bytes: 34359738368 },
          disk: { used_percent: 30.4, total_bytes: 2199023255552 } },
      },
      // The desktop running this window: local, but not the node. Both are local and they
      // must not both claim to be "this node".
      {
        id: "client", node_id: "client", name: "client", kind: "client", online: true,
        local_node: true, capabilities: ["screenshot", "frame", "click", "move", "type", "key", "shell", "cdp"],
      },
      {
        id: "bbbbbbbb-5555-6666-7777-888888888888", node_id: "bbbbbbbb-5555-6666-7777-888888888888",
        name: "openclaw", kind: "peer", online: true, local_node: false, endpoints: {},
        resources: { cpu: { used_percent: 55.1, logical_cores: 16 },
          memory: { used_percent: 63.7, total_bytes: 68719476736 },
          disk: { used_percent: 18.2, total_bytes: 4398046511104 } },
      },
    ],
  },
  frame: { ok: true, full: true, width: 2, height: 2, screen_width: 20,
    screen_height: 20, origin_x: -10, origin_y: 0, tiles: [] },
  client: { ok: true },
  // There is deliberately no "node/name" fixture: a static stub for it would shadow the
  // handler below, and the point of the test is that the rename is a write with a
  // consequence. The write is modelled where the write is handled.
  // GET /sync: what wa_sync_status returns. Three peers on purpose, so the panel's three
  // states are all exercised by one fixture: behind (two + rows), ahead (one - row) and
  // level (the = row).
  sync: {
    node_id: "aaaaaaaa-1111-2222-3333-444444444444",
    head: 42,
    pushing_to: "openclaw.ohana",
    peers: [
      { peer_id: "bbbbbbbb-5555-6666-7777-888888888888", cursor: 40 },
      { peer_id: "cccccccc-8888-9999-aaaa-bbbbbbbbbbbb", cursor: 45 },
      { peer_id: "dddddddd-cccc-dddd-eeee-ffffffffffff", cursor: 42 },
    ],
  },
  tools: { tiers: [{ tier: "environment", tools: [{ name: "read", description: "Read a file" }] }] },
  "model-configuration-preview": { role: "master", tool_count: 1, request: {
    model: "fixture-model", provider: "fixture", base_url: "https://example.test/v1",
    tools: [{ type: "function", function: { name: "read", description: "Read a file", parameters: {} } }],
  } },
  spells: { spells: [] },
  // Two skills, one of them hidden from the model: the topic must show that difference, because
  // "the agent has this skill" and "the agent is told about this skill" are not the same claim.
  skills: {
    count: 2, loadable: 2, described: 1, role: "master",
    skills: [
      { name: "handoff-gate", description: "How to hand work off so a reviewer can verify it.",
        source: "repo", hidden: false, loadable: true, body_chars: 4200 },
      { name: "quiet-internals", description: "Notes that are never advertised to the model.",
        source: "user", hidden: true, loadable: true, body_chars: 900 },
    ],
  },
  env: {},
  usage: {},
};

if (window.__waNoDefaultSession) delete window.__fixtures.session;

// The UI test reloads the actual browser page halfway through a recorded tool call.
// Install the second-load fixture before app.js starts its boot requests.
if (sessionStorage.getItem("wa-ui-reload-stage") === "active" ||
    sessionStorage.getItem("wa-ui-startup-stage") === "active") {
  // A model-catalogue failure must not keep a reload from restoring its chat.
  window.__failModels = true;
  const id = "eeeeeeee-0000-0000-0000-000000000005";
  window.__fixtures.sessions = { sessions: [{
    id, title: "running reload proof", user_id: "master", mode: "chat", message_count: 2,
    updated_at: Math.floor(Date.now() / 1000), state: "unfinished",
    state_detail: "1 tool call(s) with no recorded result: bash",
  }] };
  window.__fixtures.session = {
    session: { id, title: "running reload proof" },
    state: { state: "unfinished", detail: "1 tool call(s) with no recorded result: bash" },
    messages: [
      { seq: -1, role: "user", content: "EARLIER-FINISHED-QUESTION", created_at: 1789999980, tool_calls: [] },
      { seq: 0, role: "assistant", content: "EARLIER-FINISHED-ANSWER", created_at: 1789999985, tool_calls: [] },
      { seq: 1, role: "user", content: "EARLIER-INTERRUPTED-QUESTION", created_at: 1789999990, tool_calls: [] },
      { seq: 2, role: "assistant", content: "", created_at: 1789999993, reasoning: "EARLIER-REASONING",
        tool_calls: [
        { id: "earlier-lost", type: "function", function: { name: "bash", arguments: "{\"command\":\"earlier check\"}" } },
      ] },
      { seq: 3, role: "user", content: "FINISHED-QUESTION", created_at: 1790000000, tool_calls: [] },
      { seq: 4, role: "assistant", content: "FINISHED-ANSWER", created_at: 1790000004, tool_calls: [] },
      { seq: 5, role: "user", content: "RELOAD-MID-RUN-QUESTION", created_at: 1790000010, tool_calls: [] },
      { seq: 6, role: "assistant", content: "", created_at: 1790000012, tool_calls: [
        { id: "reload-tool", type: "function", function: { name: "bash", arguments: "{\"command\":\"slow check\"}" } },
      ] },
    ],
  };
  window.__fixtures.health = {
    // A UI read can occupy node-thread 0 while a chat turn runs on another node-thread.
    current: { label: "GET /models", ms: 30 },
    // The run belongs to *this* window's conversation. `activeRun` matches the conversation, so a
    // node-thread with no `session` would (correctly) not be claimed as this window's run - and this
    // fixture exists to prove the reload sees its own run, so it must name it.
    node_threads: [{ label: "POST /chat", busy_ms: 15000, session: id }], ok: true, queue: 0,
    stalled_ms: 20, worker: "alive", exec_timeout_seconds: 300,
  };
  if (sessionStorage.getItem("wa-ui-startup-stage") === "active") {
    window.__fixtures.health.current = null;
    window.__fixtures.health.node_threads = [];
    window.__failSessionReads = 1;
    window.__stallRenderer = true;
    window.__failVersion = true;
  }
}

const realFetch = window.fetch ? window.fetch.bind(window) : null;
window.fetch = function (input, init) {
  const url = String(typeof input === "string" ? input : (input && input.url) || "");
  // Record what the UI asked for: some properties are about the request, not the render.
  (window.__calls = window.__calls || []).push({
    url,
    method: (init && init.method) || "GET",
    body: (init && init.body) || "",
    headers: (init && init.headers) || {},
  });
  // Match the path, not a substring of it: url.includes("me") matched "node/name", so a
  // rename POST was answered with the account payload and the write never reached its
  // handler. A stub that answers the wrong request is worse than one that answers none.
  // Preserve all segments of relative routes such as session/worktree.
  const path = new URL(url,location.href).pathname.replace(/^\/+|\/+$/g,'');
  if(path==='run-events' && init?.method==='POST' && JSON.parse(init.body).archive) {
    const after=JSON.parse(init.body).after || 0;
    return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({archive:true,next_seq:after ? 2 : 1,
      has_more:!after,events:[{seq:after ? 2 : 1,event:{type:'delta',text:after ? 'ARCHIVE-SECOND-PAGE' : 'ARCHIVE-BEFORE-CHECKPOINT'}}]})});
  }

  if (path === 'subagents' && init?.method === 'POST') {
    const request=JSON.parse(init.body);
    if (window.__taskFailure) return Promise.resolve({ok:false,status:503,json:()=>Promise.resolve({error:'fixture task service unavailable'})});
    if (request.action==='start' && window.__holdTaskStart) return new Promise(resolve=>{window.__releaseTaskStart=()=>resolve({ok:true,status:200,json:()=>Promise.resolve({subagent_id:'new-child',state:'queued'})});});
    const value=request.action==='steer_session' || request.action==='steer' ? {id:'steering-fixture',state:'queued'} : request.action==='profiles' ? window.__fixtures.taskProfiles :
      request.action==='lookup_session' ? (()=>{const task=(window.__fixtures.subagents.subagents||[]).filter(task=>task.session_id===request.conversation_id && task.transport==='native').at(-1);return task?{found:true,task}:{found:false};})() :
      request.action==='list' ? window.__fixtures.subagents :
      request.action==='fleet' ? window.__fixtures.fleet :
      request.action==='result' ? {subagent_id:request.subagent_id,state:'completed',settled:true,result:{text:'verified fixture result'}} :
      {subagent_id:request.subagent_id || 'new-child',state:'accepted',settled:false};
    return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve(value)});
  }
  if ((path === "runs" || path.endsWith("/runs")) && init?.method === "POST") {
    if(JSON.parse(init.body).action==='status') return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve(window.__fixtures.runs)});
    if(JSON.parse(init.body).action==='inspect') return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve({request:{prompt:'interrupted request'},state:'unknown'})});
    if (window.__fixtures.runsCancelRefuse) {
      return Promise.resolve({ ok: false, status: 404,
        json: () => Promise.resolve({ error: "run_not_found" }) });
    }
    return Promise.resolve({ ok: true, status: 200,
      json: () => Promise.resolve({ ok: true, run_id: 3, cancel_requested: true, state: "running" }) });
  }
  if (path === 'jobs' && init?.method === 'POST') {
    const request = JSON.parse(init.body);
    if (request.action === 'hooks') return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve(window.__fixtures.hooks || {schema:1,read_only:true,note:'Fixture inventory, not execution authority.',events:[
      {id:'sentinel.return',name:'Sentinel return',kind:'native event + jobs',producer:'native watcher',boundary:'request outcome',state:'source available',reliability:'Unknown delivery is never replayed.',handlers:[{id:'onSentinelReturn',name:'onSentinelReturn',enabled:true,revision:2,action:'wake',queued:0,last_delivery:{state:'unknown',detail:'completion unconfirmed'}}]},
      {id:'beforeFinalAnswer',name:'beforeFinalAnswer',kind:'evaluated / not implemented',producer:'none',boundary:'proposed candidate barrier',state:'not implemented; no event is emitted',reliability:'Not a pre-stream execution barrier.',handlers:[]}
    ]})});
    if (window.__fixtures.jobsRefuse) return Promise.resolve({ok:false,status:403,json:()=>Promise.resolve({error:'fixture_job_refused'})});
    const job = window.__fixtures.jobs.jobs.find(j=>j.id===request.id);
    // A control change is an edit, and the fixture answers like the store does - revision moves, the job is
    // left disabled - because a window asserted against a fixture that keeps the job enabled would be
    // asserting something the real store never does.
    if (job && request.action === 'controls') {
      if (window.__fixtures.controlsRefuse) return Promise.resolve({ok:false,status:400,json:()=>Promise.resolve({error:'job_control_grace_exceeds_max_age_seconds'})});
      job.controls = request.controls; job.revision = (job.revision || 1) + 1; job.enabled = false;
      return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve(job)});
    }
    if (job) job.enabled = request.action === 'enable';
    return Promise.resolve({ok:true,status:200,json:()=>Promise.resolve(job || {error:'not_found'})});
  }
  // A settings write has three outcomes the window must tell apart, and each is a different code
  // path in it: a success payload, an error payload, and a fetch that throws. The stub offers a hook
  // for the last two. `settingsAbort` rejects with the very DOMException the window's own 8-second
  // deadline raises (`apiFetch`, ui/app.js): headless virtual time does not advance timers, so a
  // case that waited for the real deadline would hang the whole harness instead of failing it.
  if ((init && init.method) === 'POST' && (path === 'provider' || path === 'model' || path === 'reasoning')) {
    if (window.__fixtures.settingsRefuse) {
      return Promise.resolve({ ok: false, status: 500,
        json: () => Promise.resolve({ error: 'settings_refused_by_fixture' }) });
    }
    if (window.__fixtures.settingsAbort) {
      return Promise.reject(new DOMException('signal is aborted without reason', 'AbortError'));
    }
    const accepted = window.__fixtures[path];
    if (accepted) return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(accepted) });
    return Promise.reject(new Error('no fixture for ' + url + ' - the harness does not reach the real node'));
  }
  // `/version` is the page's once-a-second liveness loop. `__failVersion` makes it fail so a test can
  // prove the shell heartbeat does not depend on the node answering.
  if (path === 'version') {
    if (window.__failVersion) return Promise.reject(new Error('fixture: version unavailable'));
    return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve({ version: 'fixture' }) });
  }
  if (path === 'models' && window.__failModels) {
    window.__modelsRejected = (window.__modelsRejected || 0) + 1;
    return Promise.reject(new Error('fixture: model catalogue unavailable'));
  }
  if (path === 'render.wasm' && window.__stallRenderer) {
    return new Promise(() => {});
  }
  // The transcript read can be made to hang, not just fail: a node restart can leave a fetch
  // unsettled forever. The recovery probe uses this to prove one pending restore cannot block
  // every later retry, and that the stalled attempt is abandoned by generation/deadline.
  if (path === 'session' && window.__stallSession) {
    window.__stalledSessionReads = (window.__stalledSessionReads || 0) + 1;
    return new Promise(() => {});
  }
  // A transcript read can fail after `/sessions` has already advertised its new sequence. The
  // follower must retry that same sequence rather than marking it seen and waiting for another row.
  if (path === 'session' && Number(window.__failSessionReads) > 0) {
    window.__failSessionReads -= 1;
    return Promise.reject(new Error('fixture: transient session read failure'));
  }
  const key = Object.keys(window.__fixtures).find((name) => path === name);
  if (key) {
    const payload = window.__fixtures[key];
    return Promise.resolve({
      ok: true, status: 200,
      json: () => Promise.resolve(payload),
      text: () => Promise.resolve(JSON.stringify(payload)),
    });
  }
  // A rename is a write, so the stub models its consequence: the node's name changes and
  // every later read of the list shows it.
  if (url.indexOf("node/name") >= 0 && (init && init.method) === "POST") {
    let wanted = "";
    try { wanted = String(JSON.parse((init && init.body) || "{}").name || ""); } catch (error) { /* keep "" */ }
    // A name the node refuses: the branch on GitHub could not be renamed, so the node keeps
    // what it had. The UI must not have moved on.
    if (wanted === "refused") {
      return Promise.resolve({
        ok: true, status: 200,
        json: () => Promise.resolve({ error: "github_push_failed" }),
        text: () => Promise.resolve(JSON.stringify({ error: "github_push_failed" })),
      });
    }
    const local = window.__fixtures.nodes.nodes.find((entry) => entry.local_node);
    if (local && wanted) local.name = wanted;
    return Promise.resolve({
      ok: true, status: 200,
      json: () => Promise.resolve(window.__fixtures.nodes),
      text: () => Promise.resolve(JSON.stringify(window.__fixtures.nodes)),
    });
  }
  // A diff request is answered by its action rather than by one fixed body: the topic asks whether the
  // change can still be undone, and when a changed file is clicked it asks for that file's patch.
  if (path === "diff" && (init && init.method) === "POST") {
    let request = {};
    try { request = JSON.parse((init && init.body) || "{}"); } catch (error) { /* keep {} */ }
    if (request.action === "patch") {
      return Promise.resolve({
        ok: true, status: 200,
        json: () => Promise.resolve({
          path: request.path, truncated: false, added: 1, removed: 1, created: false,
          patch: "--- before/" + request.path + "\n+++ after/" + request.path +
                 "\n@@ -1,2 +1,2 @@\n same line\n-old line\n+new line",
        }),
        text: () => Promise.resolve("{}"),
      });
    }
    return Promise.resolve({
      ok: true, status: 200,
      json: () => Promise.resolve({ can_undo: true, reason: "undoable" }),
      text: () => Promise.resolve("{}"),
    });
  }
  // Refused, not forwarded - with one exception. See the note on the `chat` fixture: reaching the real
  // node by accident is how this harness queued real runs. API routes are where a run is spent, so they
  // must be stubbed. Static assets cost nothing and one of them is a real file the checks need (the wasm
  // markdown renderer), so those may be fetched. A route that genuinely needs the live node asks by name.
  const isStaticAsset = path === 'terminal/profile.json' || /\.(wasm|css|js|png|jpg|svg|woff2?|ico)$/.test(path);
  if ((window.__fixtures.__allowReal || isStaticAsset) && realFetch) return realFetch(input, init);
  return Promise.reject(new Error("no fixture for " + url + " - the harness does not reach the real node"));
};

// A connection loss must be recognisable: the UI classifies it so it can say
// something actionable instead of printing "TypeError: network error".
window.__classifyProbe = function () {
  const results = [];
  if (typeof window.isConnectionLoss !== "function") return ["isConnectionLoss is not exposed"];
  if (!window.isConnectionLoss(new TypeError("network error"))) results.push("a TypeError must classify as a lost connection");
  if (window.isConnectionLoss({ name: "AbortError" })) results.push("an abort must not classify as a lost connection");
  if (!/wa ui/.test(window.connectionMessage())) results.push("the message must say how to start the node");
  if (!/resume/.test(window.connectionMessage())) results.push("the message must say the run is recoverable");
  return results;
};

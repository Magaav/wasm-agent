// wasm-agent web UI. Components live in components.js (see DESIGN.md).
// The conversation - transcript region, composer, attachments, model strip - is the shared
// <wa-chat-shell>, the same component a child pane hosts, so a change to the chat is one change.
const chatShell = document.getElementById("chat");
const messages = chatShell.content;
// The transcript a render is pointed at. The window's own conversation is the default; a child
// pane's transcript is this same renderer aimed at a second container (see paintChildTranscript),
// which is what makes "a ledger row becomes a bubble" one implementation rather than one per
// surface. Two renderers is how a child grew an `Earlier messages` control and a `Load original
// message 3` button that the conversation it is a view of never had.
let transcript = messages;
// Assistive technology hears new messages as they arrive, and the composer has a name, not only a
// placeholder.
messages.setAttribute("role", "log");
messages.setAttribute("aria-live", "polite");
const jump = document.getElementById("jump");
// The transcript region's own box: the chat content rect the scroll-to-latest arrow is pinned to.
const chatRegion = chatShell.region;
const meta = document.getElementById("meta");
const form = chatShell.form;
const input = chatShell.input;
if (input && !input.getAttribute("aria-label")) input.setAttribute("aria-label", "Message wasm-agent");
// The draft's undo/redo are keyboard-only since the diff topic took the only toggle in the
// transcript: the two footer buttons acted on the *draft* while looking like they acted on
// the conversation, and the transcript is where the reader looks for "undo the last thing".
// Ctrl+Z / Ctrl+Shift+Z still work, and they are the controls a text box is expected to have.
const panel = document.getElementById("panel");
const sendButton = chatShell.send;
const statusBtn = document.getElementById("status-btn");
const chipModel = document.getElementById("chip-model");
const chipUsage = document.getElementById("chip-usage");
const composerModel = chatShell.modelEl;
const balloon = document.getElementById("status-balloon");
// Built here rather than in the markup: it lives in the account balloon now, and that balloon is
// drawn from JS. The id is stable, so everything that reads the selection keeps working.
const nodeSelect = document.createElement("select");
nodeSelect.id = "node-select";
nodeSelect.className = "wa-select";
const providerSelect = document.getElementById("provider-select");
const modelSelect = document.getElementById("model-select");
const reasoningSelect = document.getElementById("reasoning-select");
const settingsNote = document.getElementById("settings-note");
const harnessStatus = document.getElementById("harness-status");
const settingsError = document.getElementById("settings-error");
const contextBox = document.getElementById("context-box");
const limitsBox = document.getElementById("limits-box");
const usageBox = document.getElementById("usage-box");
const popFoot = document.getElementById("pop-foot");
const micButton = document.getElementById("mic");
const attachButton = chatShell.attach;
const fileInput = chatShell.file;
const userBtn = document.getElementById("user-btn");
const userAvatar = document.getElementById("user-avatar");
const userMenu = document.getElementById("user-menu");
const contextMenu = document.getElementById("context-menu");
const terminal = document.getElementById("terminal");
const termBtn = document.getElementById("term-btn");
const termOut = document.getElementById("term-out");
const termForm = document.getElementById("term-form");
const termCmd = document.getElementById("term-cmd");
const termClose = document.getElementById("term-close");
const termTitle = document.getElementById("term-title");
const nodesBox = document.getElementById("nodes-box");
const nodesBinding = document.getElementById("nodes-binding");
const engineBtn = document.getElementById("engine-btn");
const engineView = document.getElementById("engine");
const engineClose = document.getElementById("engine-close");
const engineSub = document.getElementById("engine-sub");
const orchestratorBtn = document.getElementById("orchestrator-btn");
const spellsBox = document.getElementById("spells-box");
const spellsNote = document.getElementById("spells-note");
const skillsBox = document.getElementById("skills-box");
const skillsNote = document.getElementById("skills-note");
const toolsBox = document.getElementById("tools-box");
const sessionsBox = document.getElementById("sessions-box");
const sessionsNote = document.getElementById("sessions-note");
const control = document.getElementById("control");
const controlTitle = document.getElementById("control-title");
const controlCanvas = document.getElementById("control-canvas");
// The view is what goes full size; the section is what is hidden when the control closes.
const controlView = document.getElementById("control-view");
const controlCtx = controlCanvas.getContext("2d");
const controlMax = document.getElementById("control-max");
const controlHint = document.getElementById("control-hint");
const controlLive = document.getElementById("control-live");
const controlRefresh = document.getElementById("control-refresh");
const controlClose = document.getElementById("control-close");
const controlKeys = document.getElementById("control-keys");
const controlText = document.getElementById("control-text");

let renderer = null;
let version = null;
let busy = false;
let observedRun = null;
const composerBusy = () => busy || observedRun?.session === chatSession;
// Stop belongs to the request this window submitted. A conversation may have an older run
// executing while this request waits behind it, so cancellation must carry this request's id.
let activeRunId = null;
let submittedRunIds = null;
// A new submission in the same conversation is still a new renderer owner.
// Node/session epochs alone cannot fence an older transcript/health response.
let submissionEpoch = 0;
const ownStreamActive = () => busy && controller !== null;
let statusLine = null;
// The status line's parts, held by reference. Reaching back into the DOM for them on every
// streamed chunk would make the line depend on a parser that a stub document does not have,
// and three references are cheaper than three queries anyway.
let statusLabel = null;
let statusPhase = null;
let statusCalls = null;
let statusElapsed = null;
let statusSpinner = null;
// The turn counter's own element (`↻<n>`): created with the row, kept by every state.
let statusTurns = null;
// The body of the newest assistant bubble, tracked as it is created: the run status is
// attached to it when a run finishes, and finding it by querying the transcript would be
// the same dependency in another place.
let lastAssistantBody = null;
let runStatusTicker = null;
let streamBody = null;
let streamText = "";
let phasePendingText = new Map();
let controller = null;
// The one check that may decide the run this window is watching is over. `send()` arms it for the run it
// starts and clears it when the run ends; anything outside that closure (the UI harness) can run exactly
// one check through it, which is how the false-alarm decision is exercised without waiting for the
// 30-second silence the timer waits for.
let checkWatchedRun = null;
// The attachment list and its strip are the shell's; these two names stay because the draft's undo
// stack and the harness's probe address them.
const attachments = chatShell.attachments;
function renderAttachments() { chatShell.renderAttachments(); }
let settings = { provider: "", model: "", providers: [], usage: {}, stats: {}, configured: false, base_url: "" };
let lastUsedModel = "";
let session = localStorage.getItem("wa-session") || "";
let me = { user: null, role: "guest", tools: [] };
let activeNode = localStorage.getItem("wa-node") || "";

// Which conversation this window is in, and the draft it was writing.
//
// The node owns the session; the window only remembers its id, and it learns that from the
// sessions list, because the chat route creates the session and never says which one it made. The
// draft is the reader's own text - attachments are deliberately not kept, since a picture
// silently reappearing in a composer is worse than one that does not come back.
const SESSION_KEY = "wa-chat-session";
const NEW_SESSION_KEY = "wa-new-session";
const DRAFT_KEY = "wa-draft";
let chatSession = "";
try { chatSession = localStorage.getItem(SESSION_KEY) || ""; } catch (error) { chatSession = ""; }
let blankSession = "";
try { blankSession = localStorage.getItem(NEW_SESSION_KEY) || ""; } catch (error) { blankSession = ""; }
// Async reads and streams belong to the conversation that started them. A session switch increments
// this value so a late response from the old thread cannot repaint the new one.
let conversationEpoch = 0;
let openGuidance = null, liveGuidance = null;
// The model's own pending wakes for this conversation (docs/SELF-LOOP.md), from the session read's
// `wakes` block. The composer footer shows the count and the next due; there is no second control.
let wakesFacts = null;

function rememberSession(id) {
  if (!id || id === chatSession) return false;
  liveGuidance?.close();
  chatSession = id;
  orchestrationMode=null;
  wakesFacts=null;
  delete messages.dataset.debug;
  conversationEpoch += 1;
  resetConversationFollowState();
  try { localStorage.setItem(SESSION_KEY, id); } catch (error) { /* private mode */ }
  return true;
}

function rememberNode(node) {
  if (node === activeNode) return false;
  detachConversationView();
  invalidateProviderEntry();
  activeNode = node;
  orchestrationMode=null;
  wakesFacts=null;
  delete messages.dataset.debug;
  conversationEpoch += 1;
  invalidateHookInventory();
  resetConversationFollowState();
  metaReady = false;
  return true;
}

function rememberBlankSession(id) {
  blankSession = id || "";
  try {
    if (blankSession) localStorage.setItem(NEW_SESSION_KEY, blankSession);
    else localStorage.removeItem(NEW_SESSION_KEY);
  } catch (error) { /* private mode */ }
}

function saveDraft() {
  // A `/vault <name> <value>` being typed is a key: it is never kept in the browser's storage.
  try { localStorage.setItem(DRAFT_KEY, isVaultLine(input.value) ? "" : (input.value || "")); } catch (error) { /* private mode */ }
}

function clearDraft() {
  try { localStorage.removeItem(DRAFT_KEY); } catch (error) { /* nothing to clear */ }
}
let nodeList = [];

// Every request needs a deadline, and the recovery loop is why: it polls /version every
// second, and when the node was wedged one fetch that never resolved hung the loop
// forever - so the page sat on "connecting…" long after the node had recovered. A hung
// request must never be able to stop the retry. Requests that bring their own signal (the
// chat stream) pass through untouched: a run is legitimately long.
// Preserve durable state and live sockets when hidden; pause only optional visual/status work.
function uiVisible() { return !document.hidden && !document.body.classList.contains('compact'); }
function setText(node, text) {
  const value=String(text ?? '');
  if(node && node.textContent!==value) node.textContent=value;
}
let apiTimeout = 8000;
function apiFetch(path, options = {}, timeout = apiTimeout) {
  if (!timeout || options.signal) return fetch(path, options);
  const control = new AbortController();
  const timer = setTimeout(() => control.abort(new DOMException((options.method || "GET") + " " + path + ": deadline " + timeout + "ms", "AbortError")), timeout);
  return fetch(path, Object.assign({}, options, { signal: control.signal }))
    .catch((error) => {
      const problem = new Error((options.method || "GET") + " " + path + ": " + String(control.signal.aborted ? control.signal.reason : error.message || error));
      problem.name = error.name || "Error";
      throw problem;
    })
    .finally(() => clearTimeout(timer));
}

function apiHeaders(extra) {
  const headers = Object.assign({}, extra || {});
  if (session) headers["X-WA-Session"] = session;
  if (activeNode) headers["X-WA-Node"] = activeNode;
  return headers;
}

// A run is *this window's* run only when it belongs to this window's conversation.
//
// This used to return the first chat run on the node, whichever conversation it belonged to. Once two
// conversations can run at once, that made a window watching conversation B see conversation A's run:
// it disabled its own composer, announced "a run is in progress", and deferred its own reconcile until
// a stranger's run finished. `/health` carries the conversation (`session`) on every node-thread and on
// `current`, so the match is exact. With no session known yet the window claims no run, which is the
// safe default - it has no transcript to reconcile.
function sessionRunEntry(entry) {
  if (!entry?.session || entry.role === "reads") return false;
  return /^POST \/(?:node\/)?chat(?:\?|$)/.test(entry.label || "")
    || entry.label === "child completion"
    || (entry.role === "runs" && runKey(entry) !== null);
}

function activeRun(health, session = chatSession) {
  if (!session) return null;
  const mine = (entry) => sessionRunEntry(entry) && entry.session === session;
  const thread = (health?.node_threads || []).find(mine) || (mine(health?.current) ? health.current : null);
  if (thread) return thread;
  // Queued/background admissions also own the conversation before a thread reports its label.
  const run = (health?.runs || []).find((entry) => entry.conversation === session
    && (!entry.state || ["accepted", "queued", "running", "admitted", "behind"].includes(entry.state)));
  return run ? { ...run, session } : null;
}

function nodeQuery() {
  return activeNode ? "?node=" + encodeURIComponent(activeNode) : "";
}
let recognizing = false;
let recognition = null;
let voicePrefix = "";

async function loadRenderer() {
  try {
    const response = await apiFetch("render.wasm");
    const { instance } = await WebAssembly.instantiateStreaming(response, {});
    renderer = instance.exports;
  } catch (error) {
    // A silent fallback hides a broken asset: replies quietly lose tables,
    // headings and lists and just look plain. Keep the reason where a reader -
    // or the UI test - can see it.
    renderer = null;
    window.__rendererError = String((error && error.message) || error);
    console.warn("markdown renderer unavailable:", error);
  }
}

function escapeHtml(text) {
  return String(text).replace(/[&<>"']/g, (c) => (
    { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

// Every fenced block gets a copy control. The renderer emits "<pre><code>…</code></pre>"
// for a fence and a bare "<code>" for inline code, so the <pre>-wrapped one is exactly a
// fence; wrapping here, once, covers every place a reply is inserted.
const CODE_FENCE = /<pre><code>([\s\S]*?)<\/code><\/pre>/g;

function enhanceCodeBlocks(html) {
  return String(html).replace(CODE_FENCE, function (_match, code) {
    return '<div class="code-wrap">'
      + '<button class="copy-code" type="button" aria-label="Copy code" title="Copy code">Copy</button>'
      + '<pre><code>' + code + '</code></pre></div>';
  });
}

// Copy the code TEXT, not its markup: `innerText` reflects what the reader sees, with the
// entities decoded. The clipboard API needs a secure context, so fall back to the legacy
// selection copy where it is unavailable.
function copyText(text) {
  if (navigator.clipboard && navigator.clipboard.writeText) {
    return navigator.clipboard.writeText(text).catch(function () { return legacyCopy(text); });
  }
  return legacyCopy(text);
}

function legacyCopy(text) {
  return new Promise(function (resolve, reject) {
    const area = document.createElement("textarea");
    area.value = text;
    area.setAttribute("readonly", "");
    area.style.position = "fixed";
    area.style.top = "-1000px";
    document.body.appendChild(area);
    area.select();
    let ok = false;
    try { ok = document.execCommand("copy"); } catch (error) { ok = false; }
    document.body.removeChild(area);
    if (ok) resolve(); else reject(new Error("copy failed"));
  });
}

function acknowledgeCopy(button, failed) {
  button.textContent = failed ? "Copy failed" : "Copied";
  button.classList.toggle("copied", !failed);
  button.classList.toggle("copy-failed", !!failed);
  clearTimeout(button.__copyTimer);
  button.__copyTimer = setTimeout(function () {
    button.textContent = "Copy";
    button.classList.remove("copied", "copy-failed");
  }, 1200);
}

// Delegated: the button is built as HTML, so there is no per-block listener to wire.
document.addEventListener("click", function (event) {
  const button = event.target && event.target.closest ? event.target.closest(".copy-code") : null;
  if (!button) return;
  const wrap = button.closest(".code-wrap");
  const pre = wrap ? wrap.querySelector("pre") : null;
  if (!pre) return;
  event.preventDefault();
  copyText(pre.innerText).then(function () { acknowledgeCopy(button, false); },
                               function () { acknowledgeCopy(button, true); });
});

function safeLinks(html) {
  const template=document.createElement('template');template.innerHTML=html;
  for(const link of template.content.querySelectorAll('a')) {
    const href=link.getAttribute('href') || '';
    if(!/^(https?:\/\/|mailto:|file:\/\/)/i.test(href) || /[\u0000-\u0020]/.test(href)) {
      link.replaceWith(...link.childNodes);continue;
    }
    link.target='_blank';link.rel='noopener noreferrer';
  }
  const walker=document.createTreeWalker(template.content,NodeFilter.SHOW_TEXT);
  const nodes=[];while(walker.nextNode())nodes.push(walker.currentNode);
  for(const node of nodes) {
    if(node.parentElement?.closest('a,pre,code,script,style'))continue;
    const re=/https?:\/\/[^\s<>"']+/g;let match,last=0;const parts=[];
    while((match=re.exec(node.textContent))) {
      const url=match[0].replace(/[.,;!?)}\]]+$/,'');
      parts.push(document.createTextNode(node.textContent.slice(last,match.index)));
      const a=document.createElement('a');a.href=url;a.textContent=url;a.target='_blank';a.rel='noopener noreferrer';parts.push(a);
      last=match.index+url.length;re.lastIndex=match.index+match[0].length;
    }
    if(parts.length) {parts.push(document.createTextNode(node.textContent.slice(last)));node.replaceWith(...parts);}
  }
  return template.innerHTML;
}

function renderMarkdown(text) {
  if (renderer && renderer.memory) {
    try {
      const bytes = new TextEncoder().encode(text);
      const pointer = renderer.alloc(bytes.length);
      new Uint8Array(renderer.memory.buffer, pointer, bytes.length).set(bytes);
      const packed = renderer.render(pointer, bytes.length);
      const outPointer = Number((packed >> 32n) & 0xffffffffn);
      const outLength = Number(packed & 0xffffffffn);
      const html = new TextDecoder().decode(new Uint8Array(renderer.memory.buffer, outPointer, outLength));
      // Both buffers go back to the module; without this every render leaked its input and output.
      if (renderer.dealloc) { renderer.dealloc(pointer, bytes.length); renderer.dealloc(outPointer, outLength); }
      return safeLinks(enhanceCodeBlocks(html));
    } catch (error) { /* fall through */ }
  }
  return safeLinks(escapeHtml(text).replace(/\n/g, "<br>"));
}

// Content is preserved verbatim. Only actual typed reasoning events belong in thinking;
// inferring a channel from text markers erased legitimate answers and their evidence.
function stripThinking(text) {
  return String(text).trim();
}

function atBottom(slack = 40) {
  return transcript.scrollHeight - transcript.scrollTop - transcript.clientHeight < slack;
}

// Sticky scroll. "Follow the bottom" is the default, and it stops only when the
// reader moves away - so reading scrollback is not interrupted by new output,
// and returning to the bottom resumes following. `follow` is only changed by the
// reader's own scrolling: our programmatic pins set `pinning` first so the scroll
// event they cause cannot be mistaken for intent.
let follow = true;
let pinning = false;
// The scroll-to-latest arrow's own state, beside the other scroll state because `pin` reads it.
// A transcript's smooth motion while it runs lives in `jumpMotions`: the scroll events that motion
// causes are ours, never the reader's intent. `JUMP_SLACK` is the arrow's rule for "the bottom":
// 8px, because a control may not outlive the bottom it points at by a visible gap.
// ONE arrow implementation for EVERY transcript scroller: the window's own conversation and each
// child pane's transcript. A transcript's arrow, its smooth motion and its offset observer live in
// these maps, keyed by the scroller they belong to, so a child pane's arrow can never borrow - or
// cancel - the main chat's motion, and the rule below is written once instead of once per surface.
const jumpControls = new WeakMap();
const jumpMotions = new WeakMap();
const jumpWatches = new WeakMap();
const JUMP_SLACK = 8;
// Anchors belong to containers, including independently painted child chats.
const answerAnchors = new WeakMap();
const childScrollStates = new WeakMap();
function scrollState(container) {
  let state=childScrollStates.get(container);
  if (!state) {state={follow:true,pinning:false};childScrollStates.set(container,state);}
  return state;
}
const answerSeen = new WeakMap();
const answerReleased = new WeakSet();
// `onFinalAnswer`: one deterministic event per run, at the boundary where the answer is identified.
// It carries ids and lengths only (never the text), calls no model, and runs after nothing render-
// blocking: handlers are called synchronously from the event, and a throwing handler is recorded
// rather than allowed to lose the answer. `finalAnswerSeen` is the idempotency gate - a replayed
// run/message is refused instead of re-emitting.
const finalAnswerSeen = new Set();
const finalAnswerHooks = new Set();
let finalAnswerHookError = "";
function onFinalAnswerHook(handler) {
  if (typeof handler !== "function") throw new TypeError("onFinalAnswerHook needs a function");
  finalAnswerHooks.add(handler);
  return () => finalAnswerHooks.delete(handler);
}
function finalAnswerKey(payload) {
  return [String(payload.run_id || ""), String(payload.message_id || payload.answer_id || "")].join("|");
}
function emitFinalAnswer(payload) {
  if (!payload || typeof payload !== "object") return false;
  const key = finalAnswerKey(payload);
  if (!payload.run_id || !payload.message_id) return false;
  if (finalAnswerSeen.has(key)) return false;
  finalAnswerSeen.add(key);
  const detail = { session_id: String(payload.session_id || ""), run_id: String(payload.run_id),
    message_id: String(payload.message_id), answer_id: String(payload.answer_id || ""),
    text_len: Number(payload.text_len) || 0, at: Number(payload.at) || 0 };
  for (const handler of finalAnswerHooks) {
    try { handler(detail); } catch (error) { finalAnswerHookError = String((error && error.message) || error); }
  }
  try { window.dispatchEvent(new CustomEvent("wa-final-answer", { detail })); }
  catch (error) { finalAnswerHookError = String((error && error.message) || error); }
  return true;
}
const answerScrollPositions = new WeakMap();
const answerMotions = new WeakMap();
const answerGestures = new WeakSet();
function answerStartTarget(container, answer) {
  const rect=answer.getBoundingClientRect();
  if(answer.classList.contains('final-answer') && (answer.textContent || answer.childElementCount)) {
    const previous=parseFloat(container.style.getPropertyValue('--answer-reading-space'))||0;
    const style=getComputedStyle(container),basePadding=parseFloat(style.paddingBottom)||0;
    const gap=parseFloat(style.rowGap)||0;
    const last=container.lastElementChild;
    const tail=(last?last.getBoundingClientRect().bottom:rect.bottom)-rect.top+basePadding+gap;
    const space=Math.ceil(Math.max(0,container.clientHeight-tail));
    if(Math.abs(space-previous)>=1)container.style.setProperty('--answer-reading-space',space+'px');
    container.classList.add('answer-reading','answer-space');
  }
  const start=container.scrollTop+answer.getBoundingClientRect().top-container.getBoundingClientRect().top;
  return Math.max(0,Math.min(start,container.scrollHeight-container.clientHeight));
}
function smoothAnswerStart(container,answer) {
  if(window.matchMedia?.('(prefers-reduced-motion: reduce)').matches)return pin();
  const target=answerStartTarget(container,answer);
  if(Math.abs(target-container.scrollTop)<1)return pin();
  const motion={answer,from:container.scrollTop,started:null};
  answerMotions.set(container,motion);
  const frame=now=>{
    if(answerMotions.get(container)!==motion || answerAnchors.get(container)!==answer || !container.contains(answer))return;
    if(motion.started==null)motion.started=now;
    const progress=Math.min(1,(now-motion.started)/220),ease=1-Math.pow(1-progress,3);
    container.scrollTop=motion.from+(answerStartTarget(container,answer)-motion.from)*ease;
    answerScrollPositions.set(container,container.scrollTop);
    if(progress<1)requestAnimationFrame(frame);
    else answerMotions.delete(container);
  };
  requestAnimationFrame(frame);
}
function releaseAnswerAnchor(container = transcript, manual = true) {
  answerMotions.delete(container);
  answerAnchors.delete(container);
  container.classList.remove('answer-reading');
  if(!manual){container.style.removeProperty('--answer-reading-space');container.classList.remove('answer-space');}
  if (manual) {
    answerScrollPositions.delete(container);
    answerReleased.add(container);
    if (container===messages) setFollow(false);
    else scrollState(container).follow=false;
  }
}
// A step event ends a PROVISIONAL anchor - never the one on an answer that has already landed. The
// reader may be parked on that answer's first line, and a `round`/`tool` event arriving just after the
// reply used to release it; the next `pin()` (a status row, a run count, the turn's `done`) then sent
// the transcript back to its END. That is the reported bounce, one or two frames after the answer had
// been brought up (operator, 2026-10-22). A settled answer is recognised by `answerComplete`, the same
// mark the `done` handler uses.
function releaseProvisionalAnchor(container = transcript) {
  const anchor = answerAnchors.get(container);
  if (!anchor || anchor.dataset.answerComplete === 'true') return;
  releaseAnswerAnchor(container, false);
}
function anchorAnswer(node, smooth = false) {
  if (replayingMessages || answerReleased.has(transcript)) return;
  const container = transcript;
  // Start reading with the first visible chunk, even before its provider phase
  // is known. This is a scroll policy, never evidence of a final/settled answer.
  // Do not steal a reader already in scrollback; an existing anchor may transfer
  // from provisional text to the confirmed answer in the same event turn.
  const following = container === messages ? follow : scrollState(container).follow;
  if (!following && !answerAnchors.has(container)) return;
  answerAnchors.set(container, node);
  if(!answerGestures.has(container)) {
    answerGestures.add(container);
    // A wheel is the reader taking over only when the transcript CAN move where it points. At a limit the
    // wheel cannot move anything - releasing there left the final answer at its end for the rest of the
    // turn, which is the reported "it does not scroll to the first sentence" (2026-10-21). A touch is
    // always a takeover: a finger on the surface is intent, not an overflow event.
    for (const gesture of ['wheel', 'touchstart']) {
      container.addEventListener(gesture, (event) => {
        const atTop=container.scrollTop<=0;
        const atBottom=container.scrollTop+container.clientHeight>=container.scrollHeight-1;
        const deltaY=event&&typeof event.deltaY==='number'?event.deltaY:0;
        if(gesture==='wheel'&&((deltaY>0&&atBottom)||(deltaY<0&&atTop)))return;
        releaseAnswerAnchor(container);
      }, {passive:true});
    }
    container.addEventListener('pointerdown',()=>{
      if(answerMotions.has(container))releaseAnswerAnchor(container);
    },{passive:true});
    container.addEventListener('keydown', event => {
      // A key that scrolls, by the window's own table: the ids, not the key names, so a binding
      // added there reaches every panel at once.
      const key = windowKey(event);
      const scrolls = key === 'key-scroll' || key === 'key-arrow-up' || key === 'key-arrow-down';
      if (scrolls && !event.target.closest('input,textarea,[contenteditable]')) releaseAnswerAnchor(container);
    });
    container.addEventListener('scroll', () => {
      const expected=answerScrollPositions.get(container);
      if (expected != null && Math.abs(container.scrollTop-expected)<1) return;
      releaseAnswerAnchor(container);
      const bottom=container.scrollHeight-container.scrollTop-container.clientHeight<40;
      if (container===messages) setFollow(bottom);
      else scrollState(container).follow=bottom;
    }, {passive:true});
  }
  if(smooth)smoothAnswerStart(container,node);else pin();
}

// `container` defaults to the transcript a render is aimed at, so the existing callers keep their
// meaning; the arrow's own click pins the scroller it was shown for, which is what lets one pin
// serve a child pane (`pin(true, paneContainer)`) without telling the main chat where to scroll.
function pin(force = false, container = transcript) {
  const state=container===messages ? null : scrollState(container);
  const answer = answerAnchors.get(container);
  // A pin owns the bottom; the arrow's own motion is not a second owner of the same scroll.
  cancelJumpMotion(container);
  if(force || answer && !container.contains(answer)) {
    answerMotions.delete(container);answerAnchors.delete(container);
    container.classList.remove('answer-reading','answer-space');container.style.removeProperty('--answer-reading-space');
  }
  if (answer?.isConnected && container.contains(answer) && !force) {
    const target=answerStartTarget(container,answer);
    if(answerMotions.has(container))return;
    if (state) state.pinning=true; else pinning = true;
    if (Math.abs(container.scrollTop - target) >= 1) container.scrollTop = target;
    answerScrollPositions.set(container, container.scrollTop);
    requestAnimationFrame(() => { if(state)state.pinning=false;else pinning = false; });
    syncJump(container);
    return;
  }
  if (!(state ? state.follow : follow) && !force) {
    // Not following: the transcript may still have grown under the reader, which is exactly when
    // the arrow has to appear - so its rule is re-read here rather than waiting for a scroll.
    syncJump(container);
    return;
  }
  if(state)state.pinning=true;else pinning = true;
  container.scrollTop = container.scrollHeight;
  answerScrollPositions.set(container,container.scrollTop);
  // Release on the next frame: the scroll event fires asynchronously.
  requestAnimationFrame(() => { if(state)state.pinning=false;else pinning = false; });
  syncJump(container);
}

function setFollow(value) {
  follow = value;
  syncJump();
}

// ---- the scroll-to-latest arrow ---------------------------------------------------------------
// ONE arrow for EVERY transcript: the window's own conversation and each child pane's transcript.
// It is on screen exactly while ITS transcript is not at its bottom, and the rule is measured
// rather than inferred from `follow`: follow has a 40px slack (a stream should not stop for a
// half-line), so an arrow driven by it would still point at a bottom the reader can see. Every
// function here takes the scroller it acts on, which is what makes a child pane the same rule
// rather than a second copy of it: a scrolled-up child transcript used to have no way back down.
function jumpDistance(container = messages) {
  return container.scrollHeight - container.scrollTop - container.clientHeight;
}

function reducedMotion() {
  return !!(window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches);
}

// The chat content rect an arrow is pinned to: the window's own region, or the `.chat-content` box
// the shared <wa-chat-shell> draws around a child pane's transcript. Read from the DOM rather than
// remembered, because the panel rebuilds panes and the box is the thing that must be current.
function chatContentRect(container) {
  const region = container === messages ? chatRegion : container.closest(".chat-content");
  return (region || container).getBoundingClientRect();
}

// The live run-status row is sticky to the bottom of the chat content while a run is stepping, so
// the arrow's bottom edge is that row's top edge + 5px (DESIGN.md §4): the row's own measured rect,
// because the container's 5px padding is already in it, and a row that is not in the bottom band
// (the reader has scrolled it up into scrollback) is not in the arrow's way. The value is a CSS
// custom property so style.css still owns the 5px it is added to.
function jumpOffset(container) {
  const row = container.querySelector(".chat-content-run-status:not(.finished)");
  if (!row || !row.isConnected) return "";
  const rect = row.getBoundingClientRect();
  if (rect.height <= 0) return "";
  const region = chatContentRect(container);
  if (rect.bottom < region.bottom - 10) return "";
  return Math.max(0, Math.round(region.bottom - rect.top) + 5) + "px";
}

// While the arrow is on screen the run-status row can appear, finish or go away under it. One
// observer per transcript re-reads the offset; it reads geometry and writes the arrow's own style,
// and it never touches the reader's scroll position.
function watchJumpOffset(container) {
  if (jumpWatches.has(container) || typeof MutationObserver !== "function") return;
  const watch = new MutationObserver(() => positionJump(container));
  watch.observe(container, { childList: true, subtree: true, attributes: true, attributeFilter: ["class"] });
  jumpWatches.set(container, watch);
}

function positionJump(container = messages) {
  const element = jumpControl(container);
  const offset = jumpOffset(container);
  if (offset) element.style.setProperty("--jump-offset", offset);
  else element.style.removeProperty("--jump-offset");
}

// The arrow's DOM for a transcript. The window's own arrow is authored in index.html and slotted
// into its region; a child pane's is built here with the SAME markup - one factory, so the two
// cannot drift into two controls - and appended to that transcript's own `.chat-content` box.
const JUMP_ICON = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 10l6 6 6-6" fill="none"'
  + ' stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg>';
function jumpControl(container) {
  const known = jumpControls.get(container);
  if (known) return known;
  let element = container === messages ? jump : null;
  if (!element) {
    element = document.createElement("button");
    element.type = "button";
    element.className = "jump";
    element.title = "Scroll to latest";
    element.setAttribute("aria-label", "scroll to latest");
    element.setAttribute("aria-hidden", "true");
    element.tabIndex = -1;
    element.innerHTML = JUMP_ICON;
    const region = container.closest(".chat-content");
    (region || container.parentElement || container).append(element);
  }
  jumpControls.set(container, element);
  bindJump(container, element);
  return element;
}

// The one wiring every transcript gets: the arrow's rule on scroll, the reader's gestures and keys
// taking the motion back, growth re-read while following, and the click that reaches the bottom and
// re-arms the tail. A child pane is bound by the same function the moment its transcript is drawn,
// so "the arrow appears while this transcript is not at its bottom" is one rule on both surfaces.
function bindJump(container, element) {
  const shortOfBottom = (slack) => container.scrollHeight - container.scrollTop - container.clientHeight < slack;
  const followFor = (value) => { if (container === messages) setFollow(value); else scrollState(container).follow = value; };
  element.addEventListener("click", () => {
    releaseAnswerAnchor(container);
    followFor(true);      // re-arm the tail first, so a token that lands mid-motion is followed too
    jumpToBottom(container);
  });
  container.addEventListener("scroll", () => {
    const expected = answerScrollPositions.get(container);
    const pinningThis = container === messages ? pinning : scrollState(container).pinning;
    // Scroll delivery can follow the frame that cleared pinning. A position we
    // just set is still programmatic, not a reader opting out of answer-start.
    if (jumpMotions.has(container) || pinningThis || (expected != null && Math.abs(container.scrollTop - expected) < 1)) return;
    releaseAnswerAnchor(container);
    followFor(shortOfBottom(40));
    syncJump(container);
  }, { passive: true });
  // The reader's intent, not just the scroll position: a wheel tick or a drag upwards should release
  // the follow even before the bottom is out of view - and it takes the motion back, in any direction:
  // an arrow that kept pulling after a wheel tick would be fighting the hand that reached for it.
  for (const gesture of ["wheel", "touchstart"]) {
    container.addEventListener(gesture, () => {
      cancelJumpMotion(container);
      followFor(shortOfBottom(4));
      syncJump(container);
    }, { passive: true });
  }
  container.addEventListener("keydown", (event) => {
    // The keys are the window's table's (windowKey); this is what a scroll means here.
    const key = windowKey(event);
    cancelJumpMotion(container);
    if (key === "key-scroll" || key === "key-arrow-up" || key === "key-arrow-down") releaseAnswerAnchor(container);
    if (key === "key-scroll" || key === "key-arrow-up") followFor(false);
    if (key === "key-scroll" || key === "key-arrow-down") followFor(shortOfBottom(40));
    syncJump(container);
  });
  // Content can grow without an append (markdown re-render, a topic opening,
  // images): re-read the rule whenever this transcript's box changes, if we are following.
  if (typeof ResizeObserver === "function") {
    new ResizeObserver(() => pin(false, container)).observe(container);
  }
}

// One state, written once, on the arrow that belongs to `container`. A hidden control that is still
// focusable is a trap for a keyboard or screen-reader user, so "at the bottom" means out of the tab
// order and out of the accessibility tree as well as off the screen.
function syncJump(container = messages) {
  const element = jumpControl(container);
  const shown = jumpDistance(container) > JUMP_SLACK;
  element.classList.toggle("show", shown);
  element.setAttribute("aria-hidden", shown ? "false" : "true");
  element.tabIndex = shown ? 0 : -1;
  if (shown) {
    positionJump(container);
    watchJumpOffset(container);
  } else {
    element.style.removeProperty("--jump-offset");
    const watch = jumpWatches.get(container);
    if (watch) { watch.disconnect(); jumpWatches.delete(container); }
  }
  return shown;
}

// The click: to the bottom, and back onto the tail. Re-arming `follow` is the half that matters -
// without it the next streamed token drops the reader off the bottom again, which is what a button
// that only scrolled once did. Reduced motion takes the instant path: no animation, same result.
//
// The motion steps on a short timer rather than on animation frames: frames stop arriving in a
// window that is not being painted (headless observation, a minimised window), and a control whose
// only job is to reach the bottom must reach it there too. 220ms, the same span and ease the
// answer's own reveal uses, so the two motions read as one.
function cancelJumpMotion(container = messages) {
  const motion = jumpMotions.get(container);
  if (motion && motion.timer) clearTimeout(motion.timer);
  jumpMotions.delete(container);
}
function jumpToBottom(container = messages) {
  const element = jumpControl(container);
  const instant = reducedMotion();
  const clock = () => (typeof performance !== "undefined" && performance.now ? performance.now() : Date.now());
  element.dataset.motion = instant ? "instant" : "smooth";
  cancelJumpMotion(container);
  const target = container.scrollHeight - container.clientHeight;
  if (instant || Math.abs(target - container.scrollTop) < 1) {
    container.scrollTop = container.scrollHeight;   // the browser clamps to the last frame
    answerScrollPositions.set(container, container.scrollTop);
    pin(true, container);
    syncJump(container);
    return;
  }
  const motion = { from: container.scrollTop, started: clock(), timer: 0 };
  jumpMotions.set(container, motion);
  const step = () => {
    if (jumpMotions.get(container) !== motion) return;
    const progress = Math.min(1, (clock() - motion.started) / 220), ease = 1 - Math.pow(1 - progress, 3);
    const bottom = container.scrollHeight - container.clientHeight;
    container.scrollTop = motion.from + (bottom - motion.from) * ease;
    answerScrollPositions.set(container, container.scrollTop);
    if (progress < 1) { motion.timer = setTimeout(step, 16); return; }
    jumpMotions.delete(container);
    container.scrollTop = container.scrollHeight;
    answerScrollPositions.set(container, container.scrollTop);
    syncJump(container);
  };
  motion.timer = setTimeout(step, 16);
}

// The window's own transcript is bound here, once: its arrow is the one authored in index.html. A
// child pane's transcript is bound by the same call the first time that transcript is drawn (its
// repaint pins it, and the pin syncs the arrow), so no child transcript can be left without a way
// back to its own bottom. The arrow starts at the bottom, where it is not shown; this also states
// its aria state at boot.
syncJump(messages);

// One assistant bubble per run. Decisions and their tool topics live *inside*
// it as stacked segments: separate bubbles put a border between every step,
// which reads as a divider between unrelated messages instead of one reply that
// thought, used tools, thought again, and answered. When the answer is ready the
// whole path collapses into a single run topic at the top of the bubble.
let runBubble = null;
let runStartedAt = 0;
let runStepState = null;
let runCounts = null;
// THE TURN COUNTER. A turn is ONE RUN of the agent, and one run is one `run_id` - never a user
// message and never a provider step (one turn is many steps, and a retry is still one turn). Both
// halves of that identity are read, because a transcript has to count itself the same way whether it
// is streaming or repainted: the live `round` event carries `run_id`, and the durable `run_counts`
// facts attached to a row's `trace` carry it too (lua/core/subscription_wire.lua). The set is the
// count - DISTINCT ids, so a run that reports counts twice is still one turn - and it belongs to the
// transcript that drew them (the main chat or one child pane: this is the one renderer).
let turnRunIds = new Set();
const measuredContexts = new WeakMap();
let rendererTask=null;
const childRenderStates=new WeakMap();

function applyRunCounts(counts) {
  if (counts?.version !== 1 || typeof counts.run_id !== 'string' || !counts.run_id ||
      !Number.isSafeInteger(counts.model_calls) || counts.model_calls < 0 ||
      !Number.isSafeInteger(counts.tool_calls) || counts.tool_calls < 0) return;
  // Counted before the stale-snapshot guard below: that guard only ever drops a SECOND report of a
  // run this transcript has already seen, so the counter is complete without it.
  noteTurnRunId(counts.run_id);
  if (runCounts?.run_id === counts.run_id &&
      (counts.model_calls < runCounts.model_calls || counts.tool_calls < runCounts.tool_calls ||
       (counts.usage_calls ?? 0)<(runCounts.usage_calls ?? 0))) return;
  runCounts = {...counts, scope:runStepScope()};
  if(counts.context?.estimated===false && Number.isSafeInteger(counts.context.tokens) && counts.context.tokens>=0)
    measuredContexts.set(transcript,{...counts.context,scope:runStepScope()});
  if(transcript===messages) updateContextReadouts();
  renderSummaryStep(counts.summary_step);
  updateRunElapsed();
}

function renderSummaryStep(fact) {
  if(fact?.version!==1 || typeof fact.id!=='string' || !fact.id ||
    !Number.isFinite(fact.started_at) || fact.started_at<=0 ||
    !['running','completed','failed','unfinished'].includes(fact.state))return;
  const bubble=currentBubble();
  let topic=Array.from(bubble.querySelectorAll('wa-summary')).find(node=>node.dataset.summaryId===fact.id);
  if(!topic){topic=document.createElement('wa-summary');bubble.body.append(topic);}
  if(topic.fact?.state!=='running'&&fact.state==='running'&&topic.fact)return;
  topic.update(fact);
  if(fact.state==='running') {
    if(!replayingMessages) {
      showRunStep('summary:'+fact.id,'Model is summarizing');
      if(runStepState?.active?.key==='summary:'+fact.id)runStepState.active.started=fact.started_at*1000;
    }
  } else if(runStepState?.active?.key==='summary:'+fact.id)finishRunStep(fact.state);
  keepStatusLast();
}

function renderSteering(fact) {
  if(typeof fact?.id!=='string'||!fact.id||!['queued','read','deferred','unknown'].includes(fact.state))return;
  const bubble=currentBubble();
  let topic=Array.from(bubble.querySelectorAll('wa-steering')).find(node=>node.dataset.steeringId===fact.id);
  if(!topic){topic=document.createElement('wa-steering');bubble.body.append(topic);}
  if(topic.fact?.state==='read'&&fact.state!=='read')return;
  topic.update({...topic.fact,...fact});
  keepStatusLast();pin();
}

// A compaction is a fact about the conversation, not a step of the run. It is drawn where it happened -
// the current run bubble live, the bubble the summary row followed on replay - and it is never folded
// into the run topic: a collapsed run topic would hide the one visible record of a prefix rewrite. A
// summary row that follows a user turn has no run bubble to belong to (a run can compact before its
// first assistant row, and the idle /compact route starts that way), so it is a standalone notice in
// the transcript rather than a turn the reader never took.
function renderCompaction(fact, host) {
  const key=compactionTopicKey(fact);
  let topic=Array.from(transcript.querySelectorAll('wa-compaction')).find(node=>node.dataset.compactionKey===key);
  if(!topic) {
    topic=document.createElement('wa-compaction');
    if(host===transcript) topic.dataset.standalone='true';
    host.append(topic);
  }
  topic.update(fact);
  keepStatusLast();pin();
  return topic;
}

// ONE stats line, one glyph vocabulary, one joiner.
//
// The footer under a finished answer and a live child row's third line are the same line over the
// same facts, in one order: `👣model calls·✺elapsed ⚒tool calls ◈tokens ◷duration` (the elapsed clock
// present wherever something is still running). They differ in exactly one thing, and the caller
// decides it: the footer prints `?` where a fact is missing, while a row OMITS the pair entirely - an
// absent token count says nothing, so `◈0` would be a measurement nobody made. `0` is a real value
// here and is never dropped; only absent ones are.
//
// The line is COMPACT (operator, 2026-10-05): the glyph is glued to its value and the pairs are
// separated by one space - `👣5 ⚒7 ◈7.4k ◷3:48`, not `◈ 7.4k · 👣 5 · ⚒ 7 · ◷ 3:48`. Nothing is
// dropped and no glyph changes meaning; the words the compact form no longer prints are said in
// `title`/`aria-label` instead (see `runStatsWords`), so the facts stay reachable to a hover, a
// keyboard and a screen reader.
//
// ONE exception to the space rule (operator, 2026-10-05): the model-call count and the elapsed clock
// are joined by a bare `·` with NO spaces on either side - `👣22·13s` - because the clock times the
// calls that just preceded it. That is the only `·` in the row. Where the two are not adjacent (a
// finished footer has no clock at all) no `·` is printed, which is why the separator lives down here
// beside the order, not in a caller.
//
// `👣` (operator's choice for model calls) is the one glyph in this vocabulary that Unicode ships in
// BOTH presentations, so the line's CSS asks for the text one - see `.chat-content-run-elapsed` in
// style.css. Left to itself the browser picks the colour emoji: a pictograph at emoji size and in the
// emoji's own colours, inside a line whose other four glyphs take the row's colour and size. The
// glyph map stays plain characters, so every assertion and every `title` reads the same string.
const runStatGlyphs={elapsed:'✺',tokens:'◈',calls:'👣',tools:'⚒',duration:'◷'};
// The order a stats line is read in, and the only list that decides it: the model calls first, the
// clock that elapsed while they ran glued to them, then what the run cost - tool calls, tokens, total
// duration. Read: `👣22·13s ⚒30 ◈~71.3k ◷1:55`.
const runStatOrder=['calls','elapsed','tools','tokens','duration'];
function runStatEntries(stats) { return runStatOrder.map(key=>[key,stats ? stats[key] : undefined]); }
// The one separator decision, made here so the answer footer, a live child card's third line and the
// live row cannot disagree: `·` joins the model-call count to the elapsed clock, one space joins
// every other pair. It belongs to the pair that SURVIVED the absent-fact filter, so a run whose
// calls were never measured prints `✺4s`, never `·✺4s`.
function runStatSeparator(previous,key) {
  return previous && previous[0]==='calls' && key==='elapsed' ? '·' : ' ';
}
function runStatsLine(entries) {
  const kept=(entries || [])
    .filter(entry=>entry && entry[1]!==undefined && entry[1]!==null && entry[1]!=='');
  return kept.map((entry,index)=>(index ? runStatSeparator(kept[index-1],entry[0]) : '')+
    runStatGlyphs[entry[0]]+entry[1]).join('');
}
// A compact line must not make its own facts unreachable: the glyphs spell themselves out here for a
// hover, a keyboard and a screen reader. `?` is said as "not measured" and `~` as "about", because
// that is what they mean; `≥` keeps its own words.
const runStatWords={elapsed:'elapsed',tokens:'net context added',calls:'provider-call attempts',
  tools:'requested tool calls',duration:'total duration'};
function runStatsWords(entries) {
  return (entries || []).filter(entry=>entry && entry[1]!==undefined && entry[1]!==null && entry[1]!=='')
    .map(entry=>{
      const value=String(entry[1]);
      const said=value==='?' || value==='~?' ? 'not measured'
        : value.replace(/^≥/,'at least ').replace(/^~/,'about ');
      return runStatWords[entry[0]]+' '+said;
    }).join('; ');
}

function runCountsFooter(duration) {
  const prefix = replayingMessages && runCounts && !runCounts.complete ? '≥' : '';
  if (replayingMessages && runCounts?.complete && Number.isFinite(runCounts.elapsed_ms) && runCounts.elapsed_ms >= 0)
    duration = runDuration(runCounts.elapsed_ms);
  // Listed in reading order, which is `runStatOrder`'s order; the ordered list decides, this is only
  // legible.
  return runStatsLine([['calls',prefix+(runCounts?.model_calls ?? '?')],
    ['tools',prefix+(runCounts?.tool_calls ?? '?')],['tokens',turnTokenStat()],['duration',duration]]);
}

// The token readout, over any run's counts rather than only this window's own: a card reads it for
// the child it describes. `replaying` is the caller's own replay state - the footer is the only
// caller that has one.
function tokenReadout(counts, replaying) {
  const growth=counts?.context_growth;
  if(growth?.version!==1 || !growth.known || !Number.isSafeInteger(growth.added)||
    !Number.isSafeInteger(growth.baseline)||!Number.isSafeInteger(growth.current)||
    growth.baseline<0||growth.current<0||growth.added!==growth.current-growth.baseline)return '?';
  const incomplete=growth.partial||growth.pending||replaying&&!growth.complete;
  const prefix=incomplete?'~':'';
  const number=growth.added<0?'-'+formatTokens(-growth.added):formatTokens(growth.added);
  return prefix+number;
}
function turnTokenReadout() { return tokenReadout(runCounts, replayingMessages); }
// The token pair is the one fact that carries a quality mark, and the compact line shows that mark in
// the pair itself: `~` while the boundary is still incomplete, `≥` when a replay is a lower bound,
// and `~?` when nothing was measured - an unmeasured estimate, never a bare `?` that would read like
// a number. Exactly one mark: the readout already carries its own, so this never makes `◈~~` or
// `◈~≥`.
function turnTokenStat() { const value=turnTokenReadout(); return value==='?' ? '~?' : value; }
function turnTokenDetail() {
  const growth=runCounts?.context_growth;
  if(turnTokenReadout()==='?')return 'Context added this turn: unavailable (no comparable provider-measured baseline/end). Historical billed/cache totals are not substituted.';
  return 'Net context added this turn: '+growth.added.toLocaleString('en-US')+' tokens ('+
    growth.baseline.toLocaleString('en-US')+' → '+growth.current.toLocaleString('en-US')+
    '). Cached prompt rereads are not added; not billed token spend.'+
    (growth.compactions?' Includes '+growth.compactions+' compaction(s); negative values mean net context shrank.':'')+
    (growth.partial||growth.pending?' ~ is an incomplete observed boundary, not exact live tokenization.':'');
}
function turnIsActive() { return rendererTask ? !rendererTask.settled&&/^(running|accepted|queued|placing)$/.test(rendererTask.state) : busy || observedRun?.session === chatSession; }
function runStepScope() { return activeNode + ":" + (rendererTask?.session_id||chatSession) + ":" + conversationEpoch + (rendererTask?':'+(rendererTask.attempt_id||rendererTask.subagent_id):''); }
function runStepId() { return rendererTask ? rendererTask.attempt_id||rendererTask.subagent_id : busy ? runKey(activeRunId) : runKey(observedRun); }
function setTranscriptDebug(container, mode) {
  container.dataset.debug = String(mode === 'debug');
  if (container === transcript) {
    if (mode === 'debug' && runStepState?.active) {
      const step = runStepState.active;
      step.node.setStep(step.label, 'running', Date.now() - step.started);
    }
    updateRunPhase();
  }
  for (const topic of container.querySelectorAll('wa-run')) {
    const children = Array.from(topic.body.children);
    const steps = children.filter(node => node.classList.contains('seg') ||
      (mode === 'debug' && node.tagName === 'WA-STEP')).length;
    topic.setSummary(steps, topic.summary?.calls || 0, topic.summary?.ms ?? null);
  }
}
// Ordered small → full star → small. The fixed slot keeps the phase/timers still.
const runActivityGrowth = ['·', '•', '✧', '✦', '✶', '✳', '✺'];
const runActivityFrames = runActivityGrowth.map((glyph, index) => ({glyph, size: 7 + index}));
runActivityFrames.push(...runActivityFrames.slice(1, -1).reverse());
function updateRunPhase() {
  if (!statusPhase) return;
  const step = runStepState?.active;
  const live = !!step && !replayingMessages && !statusLine?.classList.contains('finished');
  statusPhase.hidden = !live;
  // Routine work needs one description: its measured phase, not a second label.
  if (statusLabel) statusLabel.hidden = !statusLabel.textContent;
  if (statusSpinner && live) {
    const frame = runActivityFrames[Math.max(0, Math.floor((Date.now() - (runStartedAt || step.started)) / 1000)) % runActivityFrames.length];
    setText(statusSpinner, frame.glyph);
    const size = frame.size + 'px';
    if (statusSpinner.style.fontSize !== size) statusSpinner.style.fontSize = size;
  }
  if (live) {
    setText(statusPhase, Math.max(0, Math.floor((Date.now() - step.started) / 1000)) + 's');
    statusPhase.title = step.label;
  }
  else setText(statusPhase, '');
}
function finishRunStep(state = "completed") {
  const step = runStepState?.active;
  if (!step) return;
  step.state = state;
  step.ms = Date.now() - step.started;
  step.node.setStep(step.label, state, step.ms);
  runStepState.active = null;
  updateRunPhase();
}
function showRunStep(key, label) {
  if (replayingMessages) return;
  const scope = runStepScope(), id = runStepId();
  if (!runStepState || runStepState.scope !== scope ||
      (id && runStepState.id && id !== runStepState.id)) {
    runStepState = { scope, id, userSeq: null, steps: [], active: null };
  }
  if (id) runStepState.id = id;
  if (!runStepState.userSeq) {
    const users = transcript.querySelectorAll('wa-message[role="user"]');
    runStepState.userSeq = Number(users[users.length - 1]?.dataset.messageSeq) || null;
  }
  if (runStepState.active?.key === key) return;
  finishRunStep();
  const node = document.createElement("wa-step");
  const step = { node, key, label, started: Date.now(), state: "running", ms: 0, beforeCall: null, beforeContent: null };
  runStepState.steps.push(step);
  runStepState.active = step;
  currentBubble().body.append(node);
  node.setStep(label, "running", 0);
  // In the debug view a plain step row is VISIBLE, so it is this step's shape and it takes the
  // prepainted placeholder's place. Outside debug `wa-step` is `display:none` (ui/style.css): the
  // placeholder stays the shape the reader sees until the step's first real topic arrives.
  if (transcript.dataset.debug === 'true') placeStepTopic(node);
  if (!runStartedAt) runStartedAt = Date.now();
  if (turnIsActive()) setStatus('');
  updateRunPhase();
  keepStatusLast();
  pin();
}
function anchorRunSteps(callId) {
  if (replayingMessages || !callId) return;
  for (const step of runStepState?.steps || []) if (!step.beforeCall && !step.beforeContent) step.beforeCall = String(callId);
}
function anchorRunStepContent(node) {
  if (replayingMessages || !node) return;
  // The step's own topic is here: it takes the prepainted placeholder's place (same parent, same
  // sibling index) rather than landing after it, and the placeholder is gone (see `placeStepTopic`).
  placeStepTopic(node);
  const position = Array.from(currentBubble().querySelectorAll(node.tagName)).indexOf(node);
  for (const step of runStepState?.steps || []) if (!step.beforeCall && !step.beforeContent) {
    step.beforeContent = {node,position};
  }
}
function restoreRunSteps(state, bubble) {
  if (!state || !bubble) return;
  for (const step of state.steps) {
    const line = Array.from(bubble.querySelectorAll('.tool-line[data-call-id]'))
      .find(node => node.dataset.callId === step.beforeCall);
    const trace = line?.closest("wa-trace");
    const anchor = step.beforeContent;
    const candidates = anchor ? Array.from(bubble.querySelectorAll(anchor.node.tagName)) : [];
    const messageId = anchor?.node.dataset.messageId;
    const content = !anchor ? null : messageId ? candidates.find(node => node.dataset.messageId === messageId)
      : candidates[anchor?.position]?.textContent === anchor?.node.textContent ? candidates[anchor.position] : null;
    if (content) content.parentNode.insertBefore(step.node, content);
    else if (trace) trace.parentNode.insertBefore(step.node, trace);
    else {
      const topic = bubble.body.querySelector(":scope > wa-run");
      if (topic) topic.body.append(step.node);
      else bubble.body.insertBefore(step.node, bubble.body.querySelector(":scope > .seg, :scope > .chat-content-run-status"));
    }
  }
  const topic = bubble.body.querySelector(":scope > wa-run");
  if (topic) {
    const children = Array.from(topic.body.children);
    const steps = children.filter(node => node.classList.contains("seg") ||
      node.dataset.decisionPrelude === 'true' ||
      (transcript.dataset.debug === 'true' && node.tagName === "WA-STEP")).length;
    const calls = children.filter(node => node.tagName === "WA-TRACE").reduce((sum,node) => sum + node.count, 0);
    topic.setSummary(steps, calls, topic.summary?.ms ?? null);
  }
}
function ensureObservedRunStep(current) {
  if (!current || !runBubble) return;
  if (runStepState?.settled && runStepState.scope === runStepScope() && runStepState.id === runKey(current)) return;
  if (!runStartedAt && Number.isFinite(Number(current.ms))) runStartedAt = Date.now() - Number(current.ms);
  if (!runStepState?.active || runStepState.scope !== runStepScope() ||
      (runStepId() && runStepState.id && runStepId() !== runStepState.id)) {
    showRunStep("working", "Working — waiting for the next step");
  }
  setStatus('');
}

// The status line belongs to the run in flight and must stay the *last* thing in the
// transcript while that run is happening. Created before the run's bubble exists, it was
// overtaken the moment the bubble was appended, so it drifted to the top of the bubble it
// describes - the wrong place to read it from, and not where the sticky rule expects it.
// Re-appending after anything new lands keeps it below; appending an existing child moves
// it, so this is the whole of it.
function keepStatusLast() {
  if (statusLine) {
    const owner=runBubble?.body || transcript;
    for(const queued of owner.querySelectorAll(':scope > wa-steering[data-state="queued"]'))owner.append(queued);
    if (owner.lastElementChild!==statusLine) owner.append(statusLine);
  }
}

function currentBubble() {
  if (!runBubble) forgetRunCodeBlocks();
  if (!runBubble) {
    transcript.querySelector('#empty')?.remove();
    answerReleased.delete(transcript);
    // A RUN is what a thinking topic belongs to, so a new bubble starts a fresh one. The reference is
    // kept across rounds and replies - that is exactly what keeps the topic in its place while the run
    // steps - and dropped only here, where the previous run's node must not be appended into.
    reasoningBlock = null;
    reasoningText = "";
    reasoningRound = "";
    runBubble = document.createElement("wa-message");
    runBubble.setAttribute("role", "assistant");
    transcript.append(runBubble);   // connecting is what builds .body
    runBubble.body.classList.add("steps");
    keepStatusLast();
  }
  return runBubble;
}

function add(role, text, asHtml = false) {
  transcript.querySelector('#empty')?.remove();
  const element = document.createElement("wa-message");
  element.setAttribute("role", role);
  transcript.append(element);
  keepStatusLast();
  const body = element.body;
  if (asHtml) body.innerHTML = text; else body.textContent = text;
  if (role === "assistant") lastAssistantBody = body;
  pin();
  return body;
}

// WHAT THE COUNTER SAYS. `↻<n>` is the number of distinct runs this transcript has shown, and `↻?`
// when nothing has named a run yet - an unknown count is not `0`, which would be a measurement the
// window never made (the same rule the stats pairs follow). It paints into its own element rather
// than into a stats half: the live row is composed AROUND its clock (see `updateRunElapsed`), so the
// counter must not be inside either half.
function noteTurnRunId(id) {
  if (id == null) return;
  const key = String(id);
  if (!key || turnRunIds.has(key)) return;
  turnRunIds.add(key);
  paintRunTurns();
}
function paintRunTurns() {
  if (!statusTurns) return;
  const turns = turnRunIds.size;
  setText(statusTurns, ' ↻' + (turns || '?'));
  // The glyph is compact on the row, so the words it stands for are here for a hover, a keyboard and
  // a screen reader - the same courtesy every other pair in the line gets.
  statusTurns.title = turns ? turns + (turns === 1 ? ' turn' : ' turns') + ' in this transcript'
    : 'turn count unknown';
  statusTurns.setAttribute('aria-label', statusTurns.title);
}

function setStatus(text) {
  transcript.querySelector('#empty')?.remove();
  if (!statusLine) {
    statusLine = document.createElement("div");
    statusLine.className = "status chat-content-run-status";
    statusSpinner = document.createElement("span");
    statusSpinner.className = "run-activity-glyph";
    statusSpinner.setAttribute('aria-hidden', 'true');
    statusSpinner.textContent = runActivityFrames[0].glyph;
    statusSpinner.style.fontSize = runActivityFrames[0].size + 'px';
    // THE TURN COUNTER IS ITS OWN ELEMENT, immediately after the activity glyph and before the first
    // measurement, in the live row and in the finished footer alike. It is not a stats pair: the row's
    // measurements are composed AROUND the live clock and split between `statusCalls` and
    // `statusElapsed` (see `updateRunElapsed`), and a turn count is neither of them - it counts runs,
    // not calls, so string-appending it into a stats half would make that half lie about what it holds.
    statusTurns = document.createElement("span");
    statusTurns.className = "chat-content-run-turns";
    statusLabel = document.createElement("span");
    statusLabel.className = "chat-content-run-label";
    statusPhase = document.createElement("span");
    statusPhase.className = "chat-content-run-phase";
    statusPhase.hidden = true;
    statusCalls = document.createElement("span");
    statusCalls.className = "chat-content-run-calls";
    statusElapsed = document.createElement("span");
    statusElapsed.className = "chat-content-run-elapsed";
    // Operator, 2026-10-05: the DOM order IS the reading order - `✳ ↻2 👣22·13s ⚒30 ◈~71.3k ◷1:55`. The
    // live row's clock is its own element (it is the step clock, repainted every second), so the one
    // compact line is split around it: the model-call pair and its `·` stand BEFORE the clock in
    // `statusCalls`, every other pair follows it in `statusElapsed` (see `updateRunElapsed`). The
    // turn counter follows the glyph and precedes every measurement; the label is a notice about the
    // run ("finishing…"), so it stands after the counter and before the measurements; with no notice
    // - the ordinary case - it is hidden and the row is the glyph, the counter and the five values.
    // The finished footer (glyph removed, phase and calls empty) still reads left to right.
    statusLine.append(statusSpinner, statusTurns, statusLabel, statusCalls, statusPhase, statusElapsed);
    if (turnIsActive() && !replayingMessages) startRunStatusTicker();
  }
  setText(statusLabel, text);
  updateRunPhase();
  if (turnIsActive()) currentBubble();
  const container = runBubble?.body || transcript;
  if (statusLine.parentNode !== container) container.append(statusLine);
  if (turnIsActive()) {
    if (!replayingMessages) startRunStatusTicker();
    updateRunElapsed();
  }
  else statusElapsed.textContent = "";
  pin();
}

function runDuration(ms) {
  const total = Math.max(0, Math.floor(ms / 1000));
  const seconds = String(total % 60).padStart(2, "0");
  const minutes = Math.floor(total / 60);
  if (minutes >= 60) return `${Math.floor(minutes / 60)}:${String(minutes % 60).padStart(2, "0")}:${seconds}`;
  return `${minutes}:${seconds}`;
}

function updateRunElapsed() {
  for(const retry of runBubble?.querySelectorAll('wa-retry') || []) retry.setAge();
  for(const summary of runBubble?.querySelectorAll('wa-summary') || []) summary.setAge();
  const step = runStepState?.active;
  if (step && transcript.dataset.debug === 'true') step.node.setStep(step.label, "running", Date.now() - step.started);
  updateRunPhase();
  if (!statusElapsed) return;
  // The counter is painted before the replay clock's own guard: a repaint that cannot work out a
  // duration still knows how many turns the rows hold.
  paintRunTurns();
  if (replayingMessages && (!runStartedAt || !replayMessageEndedAt)) {
    statusElapsed.textContent = "duration unknown";
    return;
  }
  // A repaint has no clock of its own: the run ended when its stored row says it did. Using
  // Date.now() there would print days on a footer for a turn that took four seconds - the same
  // mistake the run topic's own summary avoids by reading replayMessageEndedAt.
  const endedAt = replayingMessages && replayMessageEndedAt ? replayMessageEndedAt : Date.now();
  const duration=runDuration(endedAt - (runStartedAt || endedAt));
  // The live row is ONE compact line, built by the same stats renderer as the footer: a glyph cannot
  // mean one thing here and another under a finished answer.
  const stats=runStatEntries({calls:runCounts?.model_calls ?? '?',tools:runCounts?.tool_calls ?? '?',
    tokens:turnTokenStat(),duration});
  // The line is composed AROUND the live clock from the same order and the same separator rule, so
  // the space before `⚒30` and the `·` after `👣22` are the line's own and not this function's: the
  // half before the clock keeps the join `runStatsLine` prints, the half after it carries the single
  // space the next separator would have been. A finished footer owns no clock, so the same call
  // prints the whole line in one element - one shape, with the clock put where the row keeps it.
  const clock=runStatOrder.indexOf('elapsed'), live=!replayingMessages && runStepState?.active;
  const before=live ? runStatsLine(stats.slice(0,clock)) : '';
  setText(statusCalls,before ? ' '+before+'·' : '');
  setText(statusElapsed,live ? ' '+runStatsLine(stats.slice(clock+1)) : duration);
  if(!replayingMessages&&runCounts?.context) {
    if(rendererTask)updateChildContextReadouts();else if(transcript===messages)updateContextReadouts();
  }
  // The compact line glues glyph to value, so the words it no longer prints are said here - for the
  // mouse in `title` and for the keyboard and screen reader in `aria-label`.
  // Both halves of the live line say the same words: the facts are spelled out once and stay
  // reachable from whichever half a reader hovers or lands on.
  statusElapsed.title=turnTokenDetail()+' '+runStatsWords(stats);
  statusElapsed.setAttribute('aria-label',statusElapsed.title);
  if (statusCalls) { statusCalls.title=statusElapsed.title; statusCalls.setAttribute('aria-label',statusElapsed.title); }
}

function startRunStatusTicker() {
  if (rendererTask) return; // Child host supplies its existing clock to this same renderer.
  if (runStatusTicker) return;
  runStatusTicker = setInterval(() => { if (uiVisible()) updateRunElapsed(); }, 1000);
}

function finishRunStatus(label = "completed") {
  for(const summary of runBubble?.querySelectorAll('wa-summary') || []) summary.freeze(label==='failed'?'failed':'unfinished');
  if(transcript===messages)chatShell.warning.setNotice('active','');
  for(const retry of runBubble?.querySelectorAll('wa-retry') || [])
    retry.interrupt(label==='cancelled'?'cancelled':'unfinished');
  if (!replayingMessages) {
    finishRunStep(label === "failed" ? "failed" : label === "unfinished" ? "unfinished" : "completed");
    if (runStepState) runStepState.settled = true;
  }
  if(runBubble)collapseRun(false,true,label==='completed');
  if (!statusLine) return;
  // The footer goes *inside the bubble's body*, after the answer, not on the custom element:
  // the element's children are its body and nothing else, so appending to it left the line
  // outside the message it belongs to.
  const body = runBubble ? runBubble.body : lastAssistantBody;
  statusSpinner?.remove();
  statusLabel.textContent = label;
  updateRunElapsed();
  statusElapsed.textContent = runCountsFooter(statusElapsed.textContent);
  statusElapsed.title = turnTokenDetail()+' Provider-call attempts (includes retries/summaries) · requested tool calls · net context added · total duration; ? means unavailable, ~ an incomplete boundary, ≥ means count lower bound.';
  statusElapsed.setAttribute('aria-label',statusElapsed.title);
  statusLine.classList.add("finished");
  updateRunPhase();
  if (body) body.append(statusLine);
  else statusLine.remove();
  statusLine = null;
  statusLabel = null; statusPhase = null; statusCalls = null; statusElapsed = null; statusSpinner = null;
  statusTurns = null;
  if (runStatusTicker) { clearInterval(runStatusTicker); runStatusTicker = null; }
  pin();
}

function clearStatus() {
  statusLine?.remove();
  statusLine = null;
  statusLabel = null; statusPhase = null; statusCalls = null; statusElapsed = null; statusSpinner = null;
  statusTurns = null;
  if (runStatusTicker) { clearInterval(runStatusTicker); runStatusTicker = null; }
}

// The model's own thinking, when the provider streams it in a field of its own instead of
// leaking it into the answer. It is the route to the reply, not the reply, so it lives in a
// collapsible block - but it is OPEN by default and the only thing that closes it is the reader
// (operator rule, 2026-10-2x): a thinking topic behaves like a commentary topic. Nothing here folds it
// when the next step, the next round or the final answer arrives.
// It is folded into the run topic along with the tool calls it belongs to - it *is* the route, and
// leaving it outside left a wall of "thinking · N chars" rows between the reader and the answer
// (measured live: 196 of them sitting outside the topics in one thread). The case that must not be
// swallowed is a run that called no tool at all: no topic is created for one, so its thinking stays
// visible instead of reading as a run that only called tools.
let reasoningBlock = null;
// The live run's own round number, so an authoritative copy can find the topic that streamed ITS round
// (see `appendReasoning`). Set by the `round` event and never while a transcript is replayed: a
// repainted topic was drawn from durable rows, and those carry no round to belong to.
let liveReasoningRound = 0;
// ONE TRAIN OF THOUGHT IS ONE TOPIC, AND THE TOPIC KEEPS ITS PLACE. The node is kept across rounds,
// replies and the final answer's fold, so the next burst appends into the same element wherever it
// now sits (a moved node is still the same node; only a disconnected one has to be replaced).
//
// The two buffers are the two halves of that one topic: the rounds already finished, and the round
// still streaming. They cannot be one string, because the node re-sends each round's own reasoning as
// an authoritative copy (`complete`, lua/core/agent.lua) - that copy replaces the round it belongs to,
// and everything the earlier rounds of the SAME topic wrote has to survive it.
let reasoningText = "";
let reasoningRound = "";
// The paragraph mark between two rounds of one topic: the node's own part boundary uses the same two
// newlines (lua/core/subscription_wire.lua), so two thoughts that are not one sentence read as two.
function reasoningBody() {
  if (!reasoningText) return reasoningRound;
  if (!reasoningRound) return reasoningText;
  return reasoningText + "\n\n" + reasoningRound;
}
// A ROUND BOUNDARY: what this round streamed becomes the finished part of the topic, so the next round
// writes after it and a `complete` can only ever replace its own round. Without this the rounds of one
// topic shared one buffer, and the round's authoritative copy erased the round before it.
function beginReasoningRound() {
  if (!reasoningRound) return;
  reasoningText = reasoningText ? reasoningText + "\n\n" + reasoningRound : reasoningRound;
  reasoningRound = "";
}
// THE STEPS THIS RUN HAS DRAWN, IN THE ORDER THE READER SEES THEM. A topic is appended when its
// event arrives, so the last one in document order is where the next step belongs. Document order and
// not the bubble's direct children, because the answer's fold nests the earlier steps inside the run
// topic while a step that arrives after the fold is still a direct child of the bubble.
const RUN_TOPIC_SELECTOR = "wa-trace, wa-reasoning, wa-commentary, wa-retry, wa-summary, wa-steering, wa-compaction, .seg";
function lastRunTopic(root) {
  // A prepainted step placeholder is not a topic (see `beginStepPlaceholder`): the step that is still
  // waiting for its topic must not become the anchor its own topic is inserted after.
  const topics = Array.from(root.querySelectorAll(RUN_TOPIC_SELECTOR))
    .filter(node => node.dataset.stepPlaceholder !== "true");
  return topics.length ? topics[topics.length - 1] : null;
}

// ---- THE STEP PLACEHOLDER: the shape of a step that has not said what it is yet ------------------
//
// A provider step announces itself - the run's `round` event, and the `model`/`thinking` status note -
// before it has a topic of its own: the reasoning burst, the decision, the tool call, the commentary.
// Until one of them arrives the transcript shows a vacuum exactly where the step will be, and the
// reader watches nothing happen. The operator asked for it filled (2026-10-2x): "right together a new
// step begins, we can go ahead and prepaint a topic named <reasoning_icon> reasoning...
// <seconds_count> which we swap to the step topic seamlessly ... once the new step topic arrives, we
// place in the place of the reasoning topic".
//
// So the step is prepainted with the reasoning topic's own shape - glyph, label, live age - in the
// place its real topic will take (after the last run topic, the anchor rule `appendReasoning` uses),
// and the first real topic of that step REPLACES it in place (see `placeStepTopic`): same parent, same
// sibling index, so the reader sees a shape BECOME the step instead of a gap filling at the end of the
// bubble.
//
// It is not a topic of its own and it is never history:
//   * `data-step-placeholder` marks it and `lastRunTopic` skips it; no fold, ledger key, answer anchor
//     or reasoning round is ever attached to it;
//   * the answer, a reply, an error and `done` REMOVE it (`dropStepPlaceholders`): a ghost
//     `reasoning...` left behind is worse than the vacuum it filled;
//   * a replayed transcript draws none - history has its own topics.
const STEP_PLACEHOLDER_MARK = "data-step-placeholder";
const STEP_PLACEHOLDER_LABEL = "reasoning\u2026";
function isStepPlaceholder(node) {
  return !!node && node.dataset && node.dataset.stepPlaceholder === "true";
}
function stepPlaceholders(root) {
  return root ? Array.from(root.querySelectorAll("[" + STEP_PLACEHOLDER_MARK + "='true']")) : [];
}
function retireStepPlaceholder(node) {
  if (!node) return;
  if (node._stepClock) { clearInterval(node._stepClock); node._stepClock = null; }
  node.remove();
}
// The seconds count is what says the step is still waiting for its topic, so it is a live count and
// not the `0s` the shape was drawn with.
function paintStepAge(node) {
  if (!node) return;
  const started = Number(node.dataset.stepStartedAt) || Date.now();
  node.setMeta(Math.max(0, Math.floor((Date.now() - started) / 1000)) + "s");
}
function startStepClock(node) {
  if (!node || node._stepClock) return;
  node._stepClock = setInterval(() => {
    if (!node.isConnected || !isStepPlaceholder(node)) {
      clearInterval(node._stepClock);
      node._stepClock = null;
      return;
    }
    paintStepAge(node);
  }, 1000);
}
function beginStepPlaceholder() {
  if (replayingMessages) return;
  // The bubble's own node, never a new one: a placeholder drawn for a step that has no bubble yet
  // would be a bubble of its own.
  const bubble = runBubble;
  if (!bubble || !bubble.body) return;
  const existing = stepPlaceholders(bubble.body);
  // One step is prepainted once: the `round` event and the status note that follow each other must not
  // draw two shapes, and the second one must not restart the count of the step already announced.
  if (existing.some(node => node.parentNode === bubble.body)) return;
  // Anything else is a leftover of an earlier step (folded into the run topic, or repainted away).
  for (const stale of existing) retireStepPlaceholder(stale);
  const node = document.createElement("wa-reasoning");
  node.dataset.stepPlaceholder = "true";
  node.dataset.stepStartedAt = String(Date.now());
  node.open = false;   // the shape of a topic, not an empty body
  node.setLabel(STEP_PLACEHOLDER_LABEL);
  paintStepAge(node);
  const lastTopic = lastRunTopic(bubble.body);
  if (lastTopic && lastTopic.parentNode) lastTopic.parentNode.insertBefore(node, lastTopic.nextSibling);
  else bubble.body.append(node);
  startStepClock(node);
  pin();
}
// THE SWAP. The step's real topic takes the placeholder's own place - same parent, same sibling index,
// inserted in one DOM operation - and the placeholder is gone, so one step never leaves two topics.
function placeStepTopic(topic) {
  const parent = topic ? topic.parentNode : null;
  if (!parent) return topic;
  const anchor = Array.prototype.find.call(parent.children, isStepPlaceholder);
  if (!anchor || anchor === topic) return topic;
  parent.insertBefore(topic, anchor);
  retireStepPlaceholder(anchor);
  return topic;
}
function dropStepPlaceholders(bubble = runBubble) {
  for (const node of stepPlaceholders(bubble && bubble.body)) retireStepPlaceholder(node);
}
function appendReasoning(text, complete = false, round = null) {
  if (!text && !complete) return reasoningBody();
  const bubble = currentBubble();
  // THE AUTHORITATIVE COPY BELONGS TO THE TOPIC THAT STREAMED ITS ROUND. A step's own prose is the next
  // topic, so it seals this topic before the round ends (`sealReasoning`); the copy the node emits at
  // the round's end then found no current topic and built a second one, drawing the same thought twice
  // (operator screenshot, 2026-10-22: two blocks labelled `thinking 2525 chars`, one ledger row).
  // The identity is the ROUND, never the text: dropping "the same text again" is what once discarded
  // the replayed half of a streamed block. So write the copy into that round's own topic, in place,
  // and create nothing - the topic keeps its position and its folded state, and its body becomes the
  // node's whole copy of the round.
  if (complete && round != null && !replayingMessages) {
    const own = Array.from(bubble.body.querySelectorAll("wa-reasoning"))
      .find(node => node.dataset.reasoningRound === String(round));
    if (own && own !== reasoningBlock) {
      own.setText(String(text == null ? "" : text));
      pin();
      return own;
    }
  }
  if (!reasoningBlock || !reasoningBlock.isConnected) {
    // A THINKING TOPIC KEEPS ITS OWN LIFE. It used to be re-created as soon as a tool step moved it into
    // the run topic (`parentNode` was no longer the bubble), which split one train of thought into one
    // topic per step and folded the earlier half away (operator, 2026-10-21: "the thinking closes on the
    // next topic, normally a tool call - I want it to stay so I can read the trace and follow up"). The
    // connection, not the parent, is the test now, so the same topic keeps growing wherever it sits.
    //
    // A NEW train of thought starts AT THE POSITION THIS STEP ARRIVED IN. Every topic is appended
    // when its event arrives, so the LAST topic in document order is the step this thought follows.
    // It is NOT drawn beside the thought that ended: that thought's own node is earlier in the run,
    // and the step that ended it (a tool call, a commentary) came after it, so drawing there put
    // every later round's thinking ABOVE the steps it followed - the operator's "thinking ... stacking
    // in the top of the tool calls topic" (one run's thinking above all five tool steps). Document
    // order, not the bubble's direct children: the answer's fold nests the earlier steps inside the
    // run topic while a step that arrives after the fold is still a direct child of the bubble.
    //
    // A topic like every other one: <wa-reasoning> builds the same header as the tool calls beside it,
    // so the thinking reads as a step of the same kind rather than as a different thing.
    reasoningBlock = document.createElement("wa-reasoning");
    // OPEN, including when this is a repaint. It used to be `open = !replayingMessages`, so a reloaded
    // transcript drew this one topic folded while a commentary (`appendCommentary`) is created open on
    // replay; the same rule now holds here: only the reader closes it (operator rule, 2026-10-2x).
    reasoningBlock.open = true;
    // Which live round this topic streamed, so its authoritative copy can find it (see above). A
    // replayed topic gets no mark: its rows carry no round, and a stale mark would let a later live
    // run write into history.
    if (!replayingMessages && liveReasoningRound > 0) {
      reasoningBlock.dataset.reasoningRound = String(liveReasoningRound);
    }
    const lastTopic = lastRunTopic(bubble.body);
    if (lastTopic && lastTopic.parentNode) lastTopic.parentNode.insertBefore(reasoningBlock, lastTopic.nextSibling);
    else bubble.body.append(reasoningBlock);
    reasoningText = "";
    reasoningRound = "";
    anchorRunStepContent(reasoningBlock);
  }
  // NO AUTO-REOPEN HERE. The round's next chunk writes into this topic whether it is open or closed:
  // a reader who closed it by hand keeps it closed (operator rule, 2026-10-2x). The app used to force
  // `open = true` on the next chunk, overruling that choice. This is NOT the next-topic path - that one
  // detaches the topic (see `sealReasoning`), so the burst after a commentary or a tool step starts a
  // new node instead of reopening this one.
  if (complete) {
    // This round's authoritative copy - it replaces what THIS round streamed, and only that.
    reasoningRound = String(text == null ? "" : text);
    beginReasoningRound();
  } else reasoningRound += text;
  reasoningBlock.setText(reasoningBody());
  pin();
  return reasoningBody();
}
let streamedCommentaryBlock = null;
let streamedCommentaryText = "";

function appendCommentary(text, messageId, pendingId, decisionPrelude, place) {
  if (!text || (messageId && renderedMessageIds.has(String(messageId)))) return;
  // The node that streamed this text may already BE the commentary element: the subscription
  // bridge draws unknown-phase item text in a provisional `wa-commentary` (`pending_delta` below),
  // because a provisional block becomes the topic it stands in (DESIGN.md section 5). Establishing
  // the phase then flips that node's own state - same element, same parent, same box - instead of
  // replacing a plain segment with a topic, which re-laid the sentence out under the reader.
  if (place && place.tagName === "WA-COMMENTARY") {
    place.classList.remove("phase-pending", "phase-incomplete");
    place.setText(text);
    if (pendingId) place.dataset.pendingId = String(pendingId);
    if (decisionPrelude === true) place.dataset.decisionPrelude = "true";
    if (messageId) {
      place.dataset.messageId = String(messageId);
      renderedMessageIds.add(String(messageId));
    }
    anchorRunStepContent(place);
    pin();
    return place;
  }
  // A commentary is the next topic, so it detaches the thinking topic that preceded it (see
  // `sealReasoning`): the thought stays OPEN in place - only the reader closes it - and a later burst
  // draws a new node beside it.
  sealReasoning();
  const block = document.createElement("wa-commentary");
  // A COMMENTARY IS CREATED OPEN, by the component's own rule (ui/components.js `TOPIC_KINDS`), because
  // it is a thinking topic: it prints expanded and stays open, and only the reader closes it (operator,
  // 2026-10-23 - the "created collapsed" rule this comment used to state is what made a child bubble's
  // commentary read as closed rows). Nothing here sets `open`, so there is one default and not two.
  block.setText(text);
  if(pendingId)block.dataset.pendingId=String(pendingId);
  // A decision step's prelude is a step of the run, like a tool call: the mark is what makes the run
  // topic's summary count it as one. It is not a placement rule - the fold keeps a single rule in
  // `collapseRun` (at the final answer), so nothing here decides *when* the text moves into the topic.
  if(decisionPrelude===true)block.dataset.decisionPrelude="true";
  if (messageId) {
    block.dataset.messageId = String(messageId);
    renderedMessageIds.add(String(messageId));
  }
  // `place` is the node whose streamed text this block is taking over. The block inherits that
  // node's position instead of being appended at the end: the reader was reading that sentence
  // there, and establishing its phase must not move it across the bubble.
  const body = currentBubble().body;
  if (place && place.parentNode === body) place.replaceWith(block);
  else body.append(block);
  anchorRunStepContent(block);
  pin();
  return block;
}

// A step whose provider completion reason was a tool call did not answer: what it wrote before
// choosing is a prelude to that decision. The node classifies it from the step's own
// `finish_reason` (the subscription path reads the provider's per-item phase for the same thing),
// and the stored row carries `phase = "commentary"`; nothing here classifies text.
//
// The streamed text was drawn in the answer's place because the provider had not yet said what the
// step was; the phase arrives only when the step completes. So the node that already carries that
// text becomes the commentary block, in that node's own position - the sentence the reader was
// following is not re-drawn somewhere else, and body order is kept, so the prelude still reads before
// the calls it explains and a repaint reconstructs the same order.
//
// This is a phase change, not the end of the run: the run is still stepping, so nothing is folded
// into a run topic here. Every step stays a direct child of the bubble until the final answer
// arrives, which is the one boundary `collapseRun` acts on for a live run.
function promoteStepToCommentary(text, messageId) {
  const raw = String(text == null ? streamText : text);
  const prose = stripThinking(raw);
  const holder = streamedTextHolder(currentBubble(), raw);
  if (holder === streamBody) { streamBody = null; streamText = ""; }
  if (!prose.trim()) { holder?.remove(); return; }
  const block = appendCommentary(prose, messageId, null, true, holder);
  // A phase whose durable row is already on screen drops the streamed copy instead of drawing it
  // twice; that is a repaint case, and the ledger row is the authority.
  if (!block && holder) holder.remove();
}

// Where a step's streamed text currently sits, if this window drew it: the answer segment a `delta`
// chunk opened, or the provisional segment the subscription bridge filled before the provider's
// per-item phase was known. Both are matched by the text that was actually streamed, so a phase that
// resolves to commentary converts that node instead of leaving it behind and drawing a second one.
function streamedTextHolder(bubble, raw) {
  if (streamBody && streamBody.parentNode === bubble.body) return streamBody;
  return Array.from(bubble.body.children).find(node =>
    node.classList.contains("phase-pending") && String(node.rawText || "") === raw) || null;
}

function appendStreamedCommentary(text, pendingId) {
  if (!text) return;
  const bubble = currentBubble();
  if(streamedCommentaryBlock && pendingId && streamedCommentaryBlock.dataset.pendingId!==String(pendingId))markStreamedCommentaryIncomplete();
  if (!streamedCommentaryBlock || streamedCommentaryBlock.parentNode !== bubble.body) {
    // A streamed commentary topic is still a new topic: the thinking it follows is detached here, in
    // place, and stays open.
    sealReasoning();
    streamedCommentaryBlock = document.createElement("wa-commentary");
    streamedCommentaryBlock.classList.add("phase-pending");
    // OPEN from its first chunk, like the thinking topic beside it (the component's `expanded` default):
    // a provisional commentary is the same topic the phase will confirm, so it must not arrive as a
    // closed row and then need the reader to open it a second time.
    if(pendingId)streamedCommentaryBlock.dataset.pendingId=String(pendingId);
    bubble.body.append(streamedCommentaryBlock);
    anchorRunStepContent(streamedCommentaryBlock);
    streamedCommentaryText = "";
  }
  streamedCommentaryText += text;
  streamedCommentaryBlock.setText(streamedCommentaryText);
  pin();
}

function finishStreamedCommentary(messageId) {
  if (!streamedCommentaryBlock) return;
  const id = messageId == null ? "" : String(messageId);
  if (id && renderedMessageIds.has(id)) {
    streamedCommentaryBlock.remove();
  } else {
    if (id) {
      streamedCommentaryBlock.dataset.messageId = id;
      renderedMessageIds.add(id);
    }
    streamedCommentaryBlock.classList.remove("phase-pending", "phase-incomplete");
  }
  streamedCommentaryBlock = null;
  streamedCommentaryText = "";
}

function markStreamedCommentaryIncomplete() {
  if (!streamedCommentaryBlock) return;
  streamedCommentaryBlock.classList.remove("phase-pending");
  streamedCommentaryBlock.classList.add("phase-incomplete");
  streamedCommentaryBlock = null;
  streamedCommentaryText = "";
}

// ---- where the final answer is placed ---------------------------------------------------------
// The request's own tool surface decides how its content prose is labelled, because the stream
// itself cannot say: `delta` chunks carry no per-item phase, and the provider that emits them states
// no label (checked against the raw stream). So:
//   * no tools offered -> the prose IS the answer, drawn in the bubble exactly as before;
//   * tools offered    -> the prose may still be a prelude to a tool call, so it streams inside a
//     provisional `wa-commentary` topic from the first token. A tool call for that message (a `tool`
//     event or `step_phase=commentary`) settles the label with nothing moving. A step that ends with
//     `stop` and no tool call is ANSWERING: one conversion folds the history into the run topic and
//     moves the prose block out of it, directly under that topic.
function carriesTools(bubble = runBubble) {
  return !!bubble && bubble.dataset.runTools === "1" && bubble.dataset.answerBegan !== "1";
}

// The answer's text box, measured the one way that survives a DOM move: its own rendered box and
// the typography the reader sees. `top`/`left` are recorded for the report; the conversion asserts
// its own deltas so a future move that reflows the answer cannot pass silently.
function answerBoxMetrics(node) {
  const rect = node.getBoundingClientRect();
  const style = getComputedStyle(node);
  return { top: +rect.top.toFixed(2), left: +rect.left.toFixed(2),
    width: +rect.width.toFixed(2), height: +rect.height.toFixed(2),
    fontSize: style.fontSize, lineHeight: style.lineHeight, padding: style.padding };
}

// The answer's box is ONE box, whichever route drew it. The conversion does not create a new text
// box - it MOVES the streamed `.commentary-body` into this shell - so a reply that has no streamed
// block (a repaint of the ledger, or a run whose prose arrived with the reply) has to build the same
// shell, or the next repaint would paint the answer with a different box: the second typography this
// conversion exists to prevent. `.answer-wrap` is the 1px topic-border inset the body sat inside.
function answerShell(bubble, messageId) {
  const wrap = document.createElement("div");
  wrap.className = "seg final-answer answer-wrap";
  if (messageId) wrap.dataset.messageId = String(messageId);
  if (bubble?.dataset.answerId) wrap.dataset.answerId = bubble.dataset.answerId;
  return wrap;
}
function answerText(shell) {
  const body = document.createElement("div");
  body.className = "topic-body commentary-body";
  shell.append(body);
  return body;
}

// A step that chose a tool was commentary, and the provisional topic is already the commentary
// topic. Settling it is a label/class flip on that node: no move, no copy, no re-wrap.
function settleProvisionalCommentary(messageId) {
  const block = streamedCommentaryBlock;
  if (!block) return false;
  if (messageId && !block.dataset.messageId) {
    block.dataset.messageId = String(messageId);
    renderedMessageIds.add(String(messageId));
  }
  block.classList.remove("phase-pending", "phase-incomplete");
  streamedCommentaryBlock = null;
  streamedCommentaryText = "";
  return true;
}

// The one conversion a run gets. The body element that streamed inside the provisional topic IS
// the answer's text box: it is moved, never copied, and its box is measured before and after. The
// 1px wrapper inset restores the topic border the box sat inside, so width/height/font-size/
// line-height/padding are identical across the move (a reflow here is the defect the operator
// reported twice). Only `top` changes, and deliberately: the fold puts the run topic above the answer.
function convertProvisionalAnswer(bubble, topic, messageId) {
  if (!bubble || !topic || bubble.dataset.answerConverted === "1") return null;
  const body = topic.querySelector(":scope > .commentary-body");
  if (!body) return null;
  // A COMMENTARY IS CREATED COLLAPSED (operator rule: only thinking topics print expanded; commentary
  // and tool/decision steps are collapsed, and the final answer is exempt), so its body carries `hidden`
  // while the topic is folded - and the prose this conversion
  // turns into the ANSWER must not inherit that folded state: the answer is what the reader is here
  // for, and a body left hidden would draw an EMPTY answer. The box is unfolded before it is measured
  // and moved, so the "before" reading below is the box the text really had inside the topic; a 0x0
  // reading would make every delta recorded here meaningless. No separate paint: this all runs in one
  // task, and the topic the body came out of is removed before the frame ends.
  if (body.hidden) body.hidden = false;
  const before = answerBoxMetrics(body);
  bubble.dataset.answerConverted = "1";
  // ONE frame: fold every earlier step AND this commentary topic into the run topic...
  streamBody = null;
  collapseRun(true);
  // ...then pull the prose block back out of it, under that topic.
  const wrap = answerShell(bubble, messageId);
  wrap.append(body);
  bubble.body.append(wrap);
  topic.remove();
  // A run that offered tools but called none has no earlier steps to fold: an empty run topic would
  // read as an activity row that never happened, so the answer stands alone.
  const run = bubble.body.querySelector(":scope > wa-run");
  const runActivity = run && run.body.querySelector(
    "wa-trace, wa-retry, wa-summary, wa-commentary, wa-diff, wa-steering");
  if (run && !runActivity &&
      Array.prototype.every.call(run.body.children, (child) => child.tagName === "WA-STEP")) {
    // Only the hidden diagnostic step rows would be left: a run that never called a tool keeps its
    // plain answer, exactly as a no-tool run does.
    run.remove();
  }
  const after = answerBoxMetrics(body);
  wrap.dataset.conversionMetrics = JSON.stringify({ before, after,
    widthDelta: +(after.width - before.width).toFixed(2),
    heightDelta: +(after.height - before.height).toFixed(2),
    leftDelta: +(after.left - before.left).toFixed(2) });
  streamedCommentaryBlock = null;
  streamedCommentaryText = "";
  streamText = "";
  streamBody = wrap;
  // SCROLL: follow while streaming, then at the conversion a TALL answer (>80% of this chat
  // viewport) anchors its first line and overflows downward; a short one does not move the reader.
  // A reader who scrolled up during the run is already released and is never pulled back.
  const container = transcript;
  const following = container === messages ? follow : scrollState(container).follow;
  const released = answerReleased.has(container);
  const view = container.clientHeight || 0;
  // THE POSITION OF THE FIRST LINE, NOT THE ANSWER'S HEIGHT. This used to anchor only when the answer
  // exceeded 80% of the viewport, so an ordinary answer under that size was placed with no scroll and its
  // first sentence stayed above the fold (operator report, 2026-10-21). The reader's question is not "how
  // tall is this" but "can I see where it starts".
  const firstLineOffscreen = view > 0 &&
    wrap.getBoundingClientRect().top < container.getBoundingClientRect().top - 1;
  if (!released && following && firstLineOffscreen) {
    anchorAnswer(wrap);
    wrap.dataset.answerAnchor = "top";
  } else {
    wrap.dataset.answerAnchor = released ? "reader-released" : "none";
  }
  pin();
  return wrap;
}

function removePendingText(id) {
  if (!id) return;
  const pending = phasePendingText.get(String(id));
  if (!pending) return;
  pending.node.remove();
  phasePendingText.delete(String(id));
}

function discardPendingText() {
  for (const pending of phasePendingText.values()) pending.node.remove();
  phasePendingText.clear();
}

function markPendingTextIncomplete() {
  for (const pending of phasePendingText.values()) {
    pending.node.classList.remove("phase-pending");
    pending.node.classList.add("phase-incomplete");
  }
  phasePendingText.clear();
}

// A train of thought ENDS here - not at a round boundary and not at a reply, only where the thought
// really stopped (an interrupted attempt whose reasoning is preserved). The node stays exactly where it
// is; what stops is the appending, so the replacement is drawn in the position it arrived in (see
// `appendReasoning`).
function endReasoningTopic() {
  if (!reasoningBlock) return;
  reasoningBlock = null;
  reasoningText = "";
  reasoningRound = "";
}

// THE THINKING TOPIC IS DETACHED WHEN THE NEXT TOPIC OF ANY KIND BEGINS - but it is NOT CLOSED.
// It used to be collapsed in place here, so a commentary or a tool step that followed it read as if the
// thought had been folded away; the operator's rule (2026-10-2x) is that a thinking topic behaves like a
// commentary: open by default, and only the reader closes it. What still ends here is the *train of
// thought*: the node stays exactly where it is (same parent, same position, same text, same open state -
// never deleted, never re-created, never folded), and the next burst draws a new node in the position its
// own step arrived in (see `appendReasoning`). That is what keeps the run's children in the order the
// provider sent them while every finished topic stays readable.
function sealReasoning() {
  if (!reasoningBlock) return;
  reasoningBlock = null;
  reasoningText = "";
  reasoningRound = "";
}

// Tool lines are rendered the way pi renders them in its CLI: bold lowercase
// tool name plus the argument that matters, never a JSON blob.
//   read src/app.js (lines 10-40)   bash $ ls -la   grep /pattern/   edit path
// Long paths crowd the trace line and push the interesting part off the end, so
// elide the middle and keep the last two segments (pi shows them relative to its
// working directory; we do not have the node's cwd in the browser, and the
// tail is what identifies the file either way).
function shortPath(value) {
  const text = String(value || "").replace(/\\/g, "/");
  if (text.length <= 52) return text;
  const parts = text.split("/").filter(Boolean);
  return "…/" + parts.slice(-2).join("/");
}

// The last two segments of a path, for deciding whether a row already names this file: a result reports
// the path it resolved (absolute), while the call's own argument may be relative, and the reader does
// not need to be told the same file twice.
function pathTail(value) {
  return String(value || "").replace(/\\/g, "/").split("/").filter(Boolean).slice(-2).join("/");
}

// The form a *row* uses for a path, and the one place it differs from `shortPath`: `shortPath` elides
// past 52 characters, which is right for a title that owns its line, but a tool row shares its line with
// the tool's outcome and the chip beside it - and a 49-character path is as long there as a 200-character
// one. So the row always shows the last two segments and nothing else; the full path stays in the
// element's title/aria-label, in the row's hover text and in the result payload.
function rowPath(value) {
  const tail = pathTail(value);
  const segments = String(value || "").replace(/\\/g, "/").split("/").filter(Boolean).length;
  return segments > 2 && tail ? "…/" + tail : tail;
}

// The row's title is TEXT, not HTML. `addTool` and `addDecision` in components.js insert it with
// `createTextNode`, so escaping it here escaped it twice: a bash call's own command line showed
// `&amp;&amp;`, `&quot;`, `&#39;` and `2&gt;&amp;1` where the reader must see `&&`, `"`, `'` and `2>&1`
// (operator screenshot). This returns the characters themselves; an HTML boundary, if one is ever
// added, escapes once at that boundary and not here.
function toolTitle(name, args) {
  const a = args || {};
  const path = shortPath(a.path || a.file_path || "");
  switch (name) {
    case "bash":
    case "shell": {
      const command = String(a.command || "").replace(/\s+/g, " ").slice(0, 160);
      return `$ ${command}`;
    }
    case "read": {
      const range = (a.offset || a.limit)
        ? ` (lines ${a.offset || 1}-${a.limit ? (Number(a.offset || 1) + Number(a.limit) - 1) : ""})`
        : "";
      return `${path}${range}`;
    }
    case "write":
    case "edit":
      return path;
    case "write_many":
    case "edit_many":
    case "read_many": {
      // The batch forms carry their files in one `requests` list, and the row has to name them the same
      // way the single-file forms do - one path, and how many others went with it.
      const items = Array.isArray(a.requests) ? a.requests : [];
      const first = items.length ? shortPath((items[0] || {}).path || "") : "";
      return items.length > 1 ? `${first} +${items.length - 1}` : first;
    }
    case "grep":
      return `/${String(a.pattern || "")}/${a.path ? " in " + shortPath(a.path) : ""}`;
    case "ls":
      return path || ".";
    case "recall":
      return String(a.query || "");
    case "remember":
      return String(a.content || "").slice(0, 90);
    case "forget":
      return String(a.id || "");
    case "memories":
      return a.scope ? String(a.scope) : "all";
    case "session":
    case "session_debug":
    case "session_fixture":
      return String(a.session_id || a.id || "");
    case "search_messages":
      return String(a.query || "");
    case "nodes":
    case "spells":
    case "capabilities":
      return "";
    default: {
      const values = Object.entries(a)
        .filter(([, v]) => v !== undefined && v !== null && v !== "")
        .map(([k, v]) => `${k}=${typeof v === "string" ? v : JSON.stringify(v)}`);
      return values.join(" ").slice(0, 140);
    }
  }
}

// What the call produced, in one short phrase (pi shows the payload only when a
// tool line is expanded).
function steeringCancellation(result) {
  let value=result;
  // Historical replay wraps the original JSON in content; never infer cancellation from prose.
  if (value && typeof value.content==='string' && Object.keys(value).length===1) {
    try { value=JSON.parse(value.content); } catch { return false; }
  }
  return !!value && value.error==='superseded_by_steering' && value.executed===false
    && value.effect==='none' && (value.ok===undefined || value.ok===false) && value.code===undefined;
}
function toolOutcome(name, result) {
  const r = result || {};
  if (steeringCancellation(r)) return {text:'not executed · superseded', cancelled:true, failed:false};
  if (r.error) return { text: String(r.error).slice(0, 80), failed: true };
  switch (name) {
    case "read": {
      const lines = String(r.content || "").split("\n").length - 1;
      return { text: `${lines} lines` };
    }
    case "read_many": {
      const results=Array.isArray(r.results)?r.results:[];
      const errors=results.filter(item=>item?.error);
      const failed=Number.isSafeInteger(r.failed)?r.failed:errors.length;
      const first=errors[0];
      const detail=first?' · '+(first.path||'request')+': '+first.error:'';
      return {text:(results.length-failed)+' read'+(results.length-failed===1?'':'s')+' · '+failed+' failed'+detail,
        failed:r.ok===false||failed>0};
    }
    case "bash":
    case "shell":
      return { text: `exit ${r.code === undefined ? "?" : r.code}`, failed: r.code !== 0 && r.code !== undefined };
    case "grep":
      return { text: `${r.count || 0} match${r.count === 1 ? "" : "es"}` };
    case "ls":
      return { text: `${(r.entries || []).length} entries` };
    case "write":
    case "edit":
      return { text: "written" };
    case "remember":
      return { text: "stored" };
    case "forget":
      return { text: r.forgotten ? "removed" : "not found" };
    case "memories":
    case "recall":
      return { text: `${Array.isArray(r) ? r.length : 0} memories` };
    case "sessions":
      return { text: `${(r.sessions || []).length} sessions` };
    case "nodes":
      return { text: `${(r.nodes || []).length} nodes` };
    default:
      return { text: "ok" };
  }
}

function toolDetail(result) {
  // A provider can hand back a failed result as an array of characters (the Lua error path does
  // this). Pretty-printing that array put one character on every line, which is the broken vertical
  // tool topic operators saw. Normalise character arrays anywhere in the displayed payload to one
  // string; this only changes the view, never the stored result or the model's context.
  const isCharacterArray = (value) => Array.isArray(value) && value.length > 1
    && value.every((item) => typeof item === "string" && item.length <= 1);
  const normalise = (value, depth = 0) => {
    if (isCharacterArray(value)) return value.join("");
    if (Array.isArray(value)) return depth < 8 ? value.map((item) => normalise(item, depth + 1)) : value;
    if (value && typeof value === "object" && depth < 8) {
      const copy = {};
      for (const [key, item] of Object.entries(value)) copy[key] = normalise(item, depth + 1);
      return copy;
    }
    return value;
  };
  const value = normalise(result);
  const text = typeof value === "string" ? value : JSON.stringify(value || {}, null, 1);
  return text.length > 4000 ? text.slice(0, 4000) + "\n…(truncated)" : text;
}

// The change a call's own arguments describe, as patch lines: `-` for what the call removes, `+` for
// what it writes. Both sides of an `edit` are in the call, so that is a real before-and-after; a `write`
// carries only the new text, so its lines are additions and the note says so instead of inventing
// removals the call never contained.
//
// Presentation only: this reads the arguments the transcript already holds, sends nothing, stores
// nothing and is never part of what the model sees. Bounded on purpose - a tool row may not grow to the
// size of the file it changed - and the lines past the cap are counted and said out loud, never clipped
// silently.
const INLINE_DIFF_LINES = 40;

function toolChange(name, args) {
  const a = args || {};
  const lines = [];
  let total = 0;
  const push = (text) => { total += 1; if (lines.length < INLINE_DIFF_LINES) lines.push(text); };
  // One trailing newline is the file's, not a line of the change.
  const body = (text) => String(text == null ? "" : text).replace(/\r\n/g, "\n").replace(/\n$/, "");
  const given = (text) => body(text).split("\n").forEach((line) => push("+" + line));
  // One replacement: what it removed, then what it wrote. The lines an edit *keeps* are shown on
  // neither side, or the two lines that moved would be buried under the block that did not. The range
  // form carries only the new lines (its old ones live in a read receipt this page never holds), so it
  // is shown as an addition.
  const edit = (index, item) => {
    const source = item || {};
    const range = Array.isArray(source.replacement_lines);
    if (typeof source.old_text !== "string" && !range) return;
    const before = typeof source.old_text === "string" ? body(source.old_text).split("\n") : [];
    const after = range ? source.replacement_lines.map(String)
      : typeof source.new_text === "string" ? body(source.new_text).split("\n") : [];
    let head = 0;
    while (head < before.length && head < after.length && before[head] === after[head]) head += 1;
    let tail = 0;
    while (tail < before.length - head && tail < after.length - head &&
      before[before.length - 1 - tail] === after[after.length - 1 - tail]) tail += 1;
    const removed = before.slice(head, before.length - tail);
    const added = after.slice(head, after.length - tail);
    if (!removed.length && !added.length) return;
    push("@@ edit " + index + " @@");
    removed.forEach((line) => push("-" + line));
    added.forEach((line) => push("+" + line));
  };
  if (name === "edit") {
    if (Array.isArray(a.edits)) a.edits.forEach((item, index) => edit(index + 1, item));
    else edit(1, a);
  } else if (name === "edit_many") {
    (Array.isArray(a.requests) ? a.requests : []).forEach((request) => {
      push("@@ " + shortPath((request || {}).path) + " @@");
      const edits = Array.isArray(request && request.edits) ? request.edits : [];
      edits.forEach((item, index) => edit(index + 1, item));
    });
  } else if (name === "write") {
    given(a.content);
  } else if (name === "write_many") {
    (Array.isArray(a.requests) ? a.requests : []).forEach((request) => {
      push("@@ " + shortPath((request || {}).path) + " @@");
      given(request && request.content);
    });
  } else return null;
  if (!total) return null;
  const change = { lines, hidden: Math.max(0, total - lines.length) };
  const notes = [];
  if (name === "write" || name === "write_many") notes.push("a write carries only the new lines");
  if (change.hidden) {
    notes.push("… " + change.hidden + " more line" + (change.hidden === 1 ? "" : "s") +
      " not shown - the full change is in the change topic under the answer");
  }
  if (notes.length) change.note = notes.join(" · ");
  return change;
}

// The file path(s) a tool result reports, so the row can name the file it acted on. `write` answers with
// `path`, the batch forms with one entry per file under `results`/`files`, and a replayed row is the
// stored JSON wrapped in `content` - the same shape `steeringCancellation` already unwraps. Bounded: the
// row shows a few names, not a directory listing.
function resultPaths(result, limit = 3) {
  let value = result;
  const parse = (text) => { try { return JSON.parse(text); } catch (error) { return null; } };
  if (typeof value === "string") value = parse(value);
  if (!value || typeof value !== "object") return [];
  if (typeof value.content === "string" && Object.keys(value).length === 1) value = parse(value.content);
  if (!value || typeof value !== "object") return [];
  const found = [];
  const collect = (candidate) => {
    if (!candidate || typeof candidate !== "object") return;
    for (const key of ["path", "file_path"]) {
      const path = candidate[key];
      if (typeof path === "string" && path && !found.includes(path)) found.push(path);
    }
  };
  collect(value);
  for (const key of ["results", "files"]) {
    for (const item of Array.isArray(value[key]) ? value[key] : []) collect(item);
  }
  return found.slice(0, limit).map((path) => ({ label: rowPath(path), tail: pathTail(path), full: path }));
}

// The trace topic for the run currently running. Created on the first tool call
// and finished when the reply arrives, so one step is one topic.
let trace = null;
let lastTool = "";
// The deadline a `bash`/`shell` call is given, from /health. The tool event usually carries its own
// `timeout_ms`; this is the fallback for a window that joined mid-run or an older node, so the bound
// is still shown rather than guessed at.
let execTimeoutSeconds = 300;
// One ticker for the page, not one per tool. Only the newest pending line is in flight (runs are
// ordered within a session), and a timer per call would outlive the line it was counting for.
let toolTicker = null;

function renderDiff(bubble, changes) {
  const files = (changes && changes.files) || [];
  if (files.length === 0) return null;
  const topic = document.createElement("wa-diff");
  topic.setSummary(changes);
  bubble.body.append(topic);
  // The toggle starts pending: the server has not yet said whether this can be undone (the files may have
  // moved on since the run), and enabling it first would be a button that promises something the handler
  // can then refuse. It used to say "checking…" in the refusal style, which showed a question as an error.
  topic.setPending();
  topic.addEventListener("diff-act", (event) => actOnDiff(topic, event.detail));
  return topic;
}

// Ask whether this run's change can still be undone, and let the topic show the answer.
// A refusal here is not an error: a file that moved on is a normal thing to find, and the
// topic says which file rather than leaving the reader with a dead button.
async function askUndoable(topic) {
  if (!topic.dataset.messageId) return;
  try {
    const response = await fetch("diff", {
      method: "POST", headers: apiHeaders({ "content-type": "application/json" }),
      body: JSON.stringify({ message_id: topic.dataset.messageId, action: "check" }),
    });
    const payload = await response.json();
    topic.setUndoable(payload.can_undo === true, payload.reason || "");
  } catch (error) {
    topic.setUndoable(false, "the node did not answer");
  }
}

// One click, one request, and the outcome is whatever the server says - including a
// refusal, which is shown on the topic. Nothing here assumes the write happened.
async function actOnDiff(topic, detail) {
  const act = detail.act;
  try {
    const response = await fetch("diff", {
      method: "POST", headers: apiHeaders({ "content-type": "application/json" }),
      body: JSON.stringify({ message_id: topic.dataset.messageId, action: act }),
    });
    const payload = await response.json();
    if (payload.error) return detail.done({ ok: false, reason: payload.error });
    detail.done({ ok: payload.ok === true, reason: payload.reason || "" });
  } catch (error) {
    detail.done({ ok: false, reason: "the node did not answer" });
  }
}

// ---- what changed in one file (the balloon behind a click) -----------------
//
// The run carries addresses, not bodies, so the patch is built by the node on demand - which is why
// this is a click and not a hover. A hover that fetched would spend a request on every pointer movement,
// and the hover that showed nothing (which is what it did) is a control that lies about being one.
// A second click on the same row closes it again.
let diffBalloon = null;
let diffBalloonAnchor = null;
let diffBalloonRoom = null;

document.addEventListener("diff-file", (event) => {
  const topic = event.target && event.target.closest ? event.target.closest("wa-diff") : null;
  const detail = event.detail || {};
  if (diffBalloon && diffBalloonAnchor === detail.anchor) { closeFileDiff(); return; }
  openFileDiff(detail.path, detail.anchor, topic);
});

// A patch in its own window: the same content the balloon shows, given the room a window has.
//
// This is the second of the two ways a balloon can exist, and the reason both are kept. In the panel it
// is anchored, instant, and closes on a press outside. In a window it is resizable, movable, snappable
// and Alt-Tab-able, because the operating system already knows how to do all of that and re-implementing
// it in a div would be worse. The panel is the default - it costs nothing and keeps the close rule - and
// a window is for content that wants space, which is exactly what a long patch is.
const PATCH_PROMOTE_LINES = 200;

function patchViewName(path) {
  const base = String(path || "").split(/[\\/]/).pop() || "patch";
  return "patch:" + base;
}

function openPatchWindow(messageId, path) {
  if (!messageId || !path) return false;
  if (!native || typeof native.openView !== "function") return false;
  // Never from inside a view: opening a window from a window is how you get two of them.
  if (viewMode()) return false;
  const url = location.origin + location.pathname +
    "?view=" + encodeURIComponent(patchViewName(path)) +
    "&message=" + encodeURIComponent(messageId) + "&path=" + encodeURIComponent(path);
  native.openView(patchViewName(path), url);
  return true;
}

function renderPatchView(messageId, path) {
  const section = document.createElement("section");
  section.className = "patch-view";
  const head = document.createElement("div");
  head.className = "patch-head";
  const title = document.createElement("span");
  title.className = "patch-title";
  title.textContent = path || "patch";
  const close = document.createElement("button");
  close.type = "button";
  close.className = "patch-close";
  close.textContent = "close";
  close.addEventListener("click", () => {
    if (native && typeof native.closeView === "function") native.closeView();
  });
  head.append(title, close);
  const pre = document.createElement("pre");
  pre.className = "diff-patch";
  pre.textContent = "asking the node for this file…";
  section.append(head, pre);
  document.body.append(section);
  fetch("diff", {
    method: "POST", headers: apiHeaders({ "content-type": "application/json" }),
    body: JSON.stringify({ message_id: messageId, action: "patch", path: path }),
  })
    .then((response) => response.json())
    .then((payload) => {
      if (payload.error) pre.textContent = "this file cannot be shown: " + payload.error;
      else renderPatch(pre, payload);
    })
    .catch(() => { pre.textContent = "the node did not answer"; });
}

async function openFileDiff(path, anchor, topic) {
  const messageId = topic && topic.dataset.messageId;
  if (!messageId || !path) return;
  closeFileDiff();
  const balloon = document.createElement("wa-balloon");
  balloon.className = "file-diff";
  const head = document.createElement("div");
  head.className = "pop-head";
  const headLabel = document.createElement("span");
  headLabel.className = "pop-head-label";
  headLabel.textContent = path;
  // Always offered, not only when the patch is long: which container suits a patch is the reader's
  // judgement, and the two have different virtues - the balloon is instant and closes on a press
  // outside, the window is resizable, movable and survives the chat being collapsed.
  const toWindow = document.createElement("button");
  toWindow.type = "button";
  toWindow.className = "pop-head-action";
  toWindow.textContent = "open in a window";
  toWindow.title = "show this patch in its own window";
  toWindow.addEventListener("click", () => {
    if (openPatchWindow(messageId, path)) closeFileDiff();
  });
  head.append(headLabel, toWindow);
  const body = document.createElement("pre");
  body.className = "diff-patch";
  body.textContent = "asking the node for this file…";
  balloon.append(head, body);
  document.body.append(balloon);
  diffBalloon = balloon;
  diffBalloonAnchor = anchor;
  balloon.addEventListener("close", () => { closeFileDiff(); });
  balloon.show();
  placeFileDiff(balloon, anchor);
  try {
    const response = await fetch("diff", {
      method: "POST", headers: apiHeaders({ "content-type": "application/json" }),
      body: JSON.stringify({ message_id: messageId, action: "patch", path: path }),
    });
    const payload = await response.json();
    if (payload.error) {
      body.textContent = "this file cannot be shown: " + payload.error;
    } else {
      renderPatch(body, payload);
      // Content that wants more room than the panel can give goes to a window rather than being
      // scrolled inside a box the size of a chat bubble. The reader is told which happened: the
      // balloon does not silently become a window, and a window does not silently become a balloon.
      const lines = String(payload.patch || "").split("\n").length;
      if (lines >= PATCH_PROMOTE_LINES && openPatchWindow(messageId, path)) {
        closeFileDiff();
        return;
      }
    }
    // The patch decided the balloon's size, so where it goes is decided after it is filled.
    placeFileDiff(balloon, anchor);
  } catch (error) {
    body.textContent = "the node did not answer";
  }
}

// Make room rather than clip.
//
// The window is a clipped rectangle: a panel that needs more space than the window has cannot be drawn
// outside it, whatever the CSS says. So when a balloon does not fit, the shell is asked for a bigger
// window, and gives it back when the balloon closes. That is not the same as overflowing the window - a
// DOM element cannot paint outside its own window - but it is the difference between a patch the reader
// can read and one cut off at 88 pixels, which is what the compact window is.
function roomForBalloon(balloon) {
  const rect = balloon.getBoundingClientRect();
  const needWidth = Math.ceil(rect.width) + 10;
  const needHeight = Math.ceil(rect.height) + 10;
  const cramped = window.innerWidth < needWidth || window.innerHeight < needHeight;
  if (cramped && native && native.setMode && !diffBalloonRoom) {
    diffBalloonRoom = { mode: document.body.classList.contains("compact") ? "compact" : "expanded" };
    native.setMode("expanded", Math.min(900, Math.max(needWidth, 360)),
                              Math.min(1200, Math.max(needHeight, 420)));
  }
}

function placeFileDiff(balloon, anchor) {
  balloon.style.left = "0px";
  balloon.style.top = "0px";
  roomForBalloon(balloon);
  const rect = balloon.getBoundingClientRect();
  const box = anchor && anchor.getBoundingClientRect ? anchor.getBoundingClientRect()
    : { right: 120, top: 40 };
  const margin = 5;
  let left = (box.right || 120) + margin;
  if (left + rect.width > window.innerWidth - margin) {
    left = Math.max(margin, window.innerWidth - rect.width - margin);
  }
  let top = box.top || 40;
  if (top + rect.height > window.innerHeight - margin) {
    top = Math.max(margin, window.innerHeight - rect.height - margin);
  }
  balloon.style.left = Math.max(margin, left) + "px";
  balloon.style.top = Math.max(margin, top) + "px";
}

function renderPatch(pre, payload) {
  pre.replaceChildren();
  // One row builder for every patch in the window (components.js), so the balloon, the promoted patch
  // window and a tool row's own change mark additions and removals identically.
  for (const line of String(payload.patch || "").split("\n")) pre.append(patchLineRow(line));
  if (payload.truncated) {
    const note = document.createElement("span");
    note.className = "patch-note";
    note.textContent = "this file is large, so only its first part is shown";
    pre.append(note);
  }
}

function closeFileDiff() {
  if (!diffBalloon) return;
  const balloon = diffBalloon;
  diffBalloon = null;
  diffBalloonAnchor = null;
  if (balloon.isConnected) balloon.remove();
  // The window was grown to make room; give it back the way the reader had it.
  if (diffBalloonRoom && native && native.setMode) {
    native.setMode(diffBalloonRoom.mode, window.innerWidth, window.innerHeight);
    diffBalloonRoom = null;
  }
}

function currentTrace() {
  if (!trace) {
    trace = document.createElement("wa-trace");
    currentBubble().body.append(trace);
    // A tool or decision step is this step's own topic: it takes the prepainted placeholder's place
    // (see `beginStepPlaceholder`), so the calls do not jump below the shape that announced them.
    placeStepTopic(trace);
  }
  return trace;
}

// A native run tool call draws its SCRIPT as the model writes it, in the block the code-mode
// transport already draws - never behind a Run(code=...) row (operator, 21/11: "we output real model
// writing code real time"). The text arrives as run_code_delta events, decoded from the provider's
// own argument fragments (lua/core/run_stream.lua); this element is only where it lands.
//
// It is one element per call, appended where the tool/decision topic would have gone, and it keeps
// only the script: the awaited tools.X(...) calls are the trace's rows (a WAITING row per call that
// flips to its outcome), so a reader sees the program and, under it, what it is waiting on.
class WaRunCode extends HTMLElement {
  connectedCallback() {
    if (this._pre) return;
    this.classList.add("run-code");
    const pre = document.createElement("pre");
    pre.className = "run-code-script";
    this._pre = pre;
    this.append(pre);
    this._text = "";
    this.render();
  }
  // The whole script so far: the deltas are cumulative text, not a diff.
  set script(value) { this._text = String(value == null ? "" : value); this.render(); }
  get script() { return this._text; }
  append(piece) { this._text += String(piece || ""); this.render(); }
  render() {
    if (!this._pre) return;
    if (this._pre.textContent !== this._text) this._pre.textContent = this._text;
  }
}
if (!customElements.get("wa-run-code")) customElements.define("wa-run-code", WaRunCode);

// The script of the run call in flight, if one is being written. One per call id: a second call
// starts its own block, and a delta for an older call still lands in the older block.
const runCodeBlocks = new Map();
function runCodeBlock(callId) {
  const key = String(callId == null ? "" : callId);
  let node = runCodeBlocks.get(key);
  if (node && node.isConnected) return node;
  node = document.createElement("wa-run-code");
  node.dataset.callId = key;
  runCodeBlocks.set(key, node);
  // The block is the step's own topic, created where the step's placeholder was, so the prose that
  // preceded the call stays above it and the call rows that follow land under it.
  sealReasoning();
  currentBubble().body.append(node);
  anchorRunStepContent(node);
  pin();
  return node;
}
// A new run starts nothing from the last one's scripts.
function forgetRunCodeBlocks() { runCodeBlocks.clear(); }

function addTool(name, args, options) {
  const boundMs = options && options.timeoutMs;
  const callId = options && options.callId != null ? String(options.callId) : "";
  showRunStep("tools", "Executing tools");
  if (!replayingMessages && trace && runStepState?.active) trace.parentNode.insertBefore(runStepState.active.node, trace);
  anchorRunSteps(callId);
  if (callId && trace?.hasPendingCall(callId)) {
    if (!replayingMessages) startToolTicker();
    return;
  }
  // The tool step is the next topic: the thinking topic it follows is detached in place (see
  // `sealReasoning`) and stays OPEN - never deleted, never folded, never re-created; a thought after it
  // is a new node.
  sealReasoning();
  const topic = currentTrace();
  // A tool call is never promoted by the prose before it. The provider's own `decision` event is the
  // one fact that makes a decision step; a preceding commentary or answer segment is just the previous
  // step. This heuristic promoted only the main-chat trace (the child pane has no such sibling), so the
  // same tool call opened in chat and stayed collapsed in a subagent. A tool/decision topic is now
  // created collapsed everywhere and opened only by the reader; the shared component may open a failed
  // call once so its error is visible. No event and no preceding prose opens a tool/decision topic.
  topic.addTool(name, toolTitle(name, args), null, boundMs ? Math.round(boundMs / 1000) : null, callId, toolChange(name, args));
  lastTool = name;
  if (!replayingMessages) startToolTicker();
  pin();
}

function addDecision(event) {
  // A decision is the next topic, so the thinking topic it follows is detached in place (see
  // `sealReasoning`) and stays OPEN: same node, same parent, same position, body visible - never
  // deleted, never folded and never re-created. This keeps the earlier position fix (the open node
  // stays the anchor) while ending the
  // topic, as the operator asked: a thought after a step is a new node, not more of the old one.
  // The decision topic itself is created COLLAPSED, like a tool step: the `decision` event labels the
  // step (its header says "deciding…"), it does not open it.
  sealReasoning();
  showRunStep("decision", "Selecting tools");
  currentTrace().addDecision(event.call_id, event.name, event.arguments_text || "",
    event.complete === true, event.previous_call_id);
  pin();
}

function startToolTicker() {
  if (toolTicker) return;
  toolTicker = setInterval(() => {
    if (!trace || !trace.pending) { stopToolTicker(); return; }
    if (uiVisible()) trace.setAge();
  }, 1000);
}

function stopToolTicker() {
  if (toolTicker) { clearInterval(toolTicker); toolTicker = null; }
}

function settleTool(result, name, failed, cancelled) {
  if (!trace) return;
  const outcome = toolOutcome(name || lastTool, result);
  // The ledger's own verdict, where the caller has one, outranks what the payload looks like: a
  // replayed `ok: 0` row carries no exit code, and reading it as a success is how a failed call came
  // back after a reload as a green line.
  const notExecuted=cancelled!==false && outcome.cancelled===true;
  trace.settle(outcome.text, toolDetail(result), notExecuted ? false : failed === undefined ? outcome.failed : failed === true, notExecuted, resultPaths(result));
  if ((name || lastTool) === "subagent") renderSubagentCard(result);
  if (!trace.pending) stopToolTicker();
  pin();
}

// A subagent's work happens in its own session, so the parent transcript would otherwise show only
// a JSON receipt. Surface the profile, the state and the child's session, and link to its
// transcript - the receipt is a launch notice, not the work.
function renderSubagentCard(result) {
  let payload = result;
  if (typeof payload === "string") { try { payload = JSON.parse(payload); } catch (error) { return; } }
  if (!payload || typeof payload !== "object") return;
  if (!payload.profile && !payload.session_id) return;
  const topic = document.createElement("wa-subagent");
  topic.receipt = payload;
  topic.addEventListener("subagent-open", event => openSession(event.detail.session));
  currentBubble().body.append(topic);
}

function finishTrace() {
  stopToolTicker();
  // Every stored decision is historical, even when its tool result is absent.
  // A later reply or user message can close that decision before the replay ends.
  if (replayingMessages && trace?.pending) trace.unrecorded();
  trace?.finish();
  trace = null;
}

// A byte count a reader can act on. Small values keep one decimal so "1.5 KiB" does not read as
// "1 KiB"; large ones drop it.
function formatBytes(count) {
  const n = Number(count) || 0;
  if (n < 1024) return n + " B";
  if (n < 1024 * 1024) return (n / 1024).toFixed(n < 10240 ? 1 : 0) + " KiB";
  return (n / (1024 * 1024)).toFixed(1) + " MiB";
}

// ---- the long-call line (docs/TOOL-PROGRESS.md) -----------------------------------------------
//
// `⟳ <tool> · <elapsed>` plus what the running operation's output says it is doing, drawn INSIDE that
// call's own topic in the transcript (`wa-tool`'s `setProgress`), under its heading - never on the
// session-status-content row above the status bar, which is the update notice's and its loader's
// (Victor, 2026-11-10: "that place belongs to update message and update launcher seeker, not info about
// tools, which should be in the terminal content").
//
// The wording is pinned to `lua/core/tool_progress.lua` and `rust/wa-tool-progress` by the tests on
// all three (the same glyphs, the same `no output for 3m`, the same 14-cell bar): a reader who moves
// between the terminal and the window must not see two sentences for one call.
const TOOL_BAR_CELLS = 14;
const TOOL_STALL_SECONDS = 180;
const TOOL_MIN_SECONDS = 2;
// One call at a time is what a window watches: the run's own operation.
// {operationId, tool, startedAt, lastLine, history[], outputBytes, lastChangeAt, text, stalled} - the
// call the window is watching, and the sentence it produces from it.
let toolRow = null;

function toolClock(seconds) {
  const s = Math.max(0, Math.floor(Number(seconds) || 0));
  if (s >= 3600) return Math.floor(s / 3600) + "h" + String(Math.floor(s / 60) % 60).padStart(2, "0") + "m";
  if (s >= 60) return Math.floor(s / 60) + "m" + String(s % 60).padStart(2, "0") + "s";
  return s + "s";
}
function toolCompact(seconds) {
  const s = Math.max(0, Math.floor(Number(seconds) || 0));
  if (s >= 3600) return Math.floor(s / 3600) + "h" + String(Math.floor(s / 60) % 60).padStart(2, "0") + "m";
  if (s >= 60 && s % 60 === 0) return Math.floor(s / 60) + "m";
  if (s >= 60) return Math.floor(s / 60) + "m" + String(s % 60).padStart(2, "0") + "s";
  return s + "s";
}
// The build loader's bar, to the cell: `▕████░░░░░░░░░░▏`.
function toolBar(fraction) {
  const value = Number.isFinite(fraction) ? Math.min(1, Math.max(0, fraction)) : 0;
  const filled = Math.round(value * TOOL_BAR_CELLS);
  return "\u2595" + "\u2588".repeat(filled) + "\u2591".repeat(TOOL_BAR_CELLS - filled) + "\u258F";
}
// The node redacts an operation's output before it writes it, so the tail this row draws is already
// clean (`wa-operation`'s redactor, exact values). This is the second pass, for the shapes the log
// redactor knows: a key the node was never configured with - a pasted `sk-...` in a file the agent
// read - must not appear on a row that is always on screen. Same rule as `lua/core/redact.lua`.
function toolScrub(text) {
  return String(text == null ? "" : text)
    .replace(/(sk-|sk_live_|sk_test_|rk_live_|gsk_|hf_|ghp_|gho_|ghs_|github_pat_|glpat-|xoxb-|xoxp-|npm_)[A-Za-z0-9_-]{10,}/g,
      (token) => token.slice(0, 3) + "..." + token.slice(-4))
    .replace(/(Bearer\s+)[A-Za-z0-9_\-.]{8,}/g, (all, prefix) => prefix + "<redacted>")
    .replace(/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g, "<redacted>");
}

// What the output's own dialect says, newest line first: a bar when the line carries numbers, the line
// itself otherwise. The same dialects the Rust crate and the Lua module know (cargo, npm/pnpm, pip,
// git); the window is the third renderer of one decision, so it is the third copy of the parse.
function toolProgressDialect(line) {
  const text = String(line == null ? "" : line).replace(/\u001b\[[\d;?]*[A-Za-z]/g, "").replace(/\u001b\][^\u0007]*\u0007/g, "")
    .replace(/[\u0000-\u001f]/g, "").trim();
  if (!text) return null;
  const lower = text.toLowerCase();
  const pair = (source) => {
    const m = /(\d+)\.?\d*\s*\/\s*(\d+)\.?\d*/.exec(source);
    if (m && Number(m[2]) > 0) return {done: Number(m[1]), total: Number(m[2]), percent: false};
    const p = /(\d+)%/.exec(source);
    if (p && Number(p[1]) <= 100) return {done: Number(p[1]), total: 100, percent: true};
    return null;
  };
  if (lower.startsWith("building [")) {
    const n = pair(lower.slice(9));
    const label = /: ([^:]+)$/.exec(text);
    const first = label ? label[1].split(",")[0].trim() : "";
    if (n) return {kind: "bar", label: first ? "building " + first : "building", done: n.done, total: n.total, percent: false};
    return {kind: "text", text: "building"};
  }
  const compiling = /^Compiling\s+(\S+)/.exec(text);
  if (compiling) return {kind: "text", text: "compiling " + compiling[1]};
  const finished = /^Finished\b.* in (.+)$/.exec(text);
  if (finished) return {kind: "text", text: "finished in " + finished[1]};
  if (lower.startsWith("progress:")) {
    const resolved = /resolved\s+(\d+)/.exec(lower);
    return {kind: "text", text: resolved ? "resolved " + resolved[1] + " packages" : text};
  }
  const reify = lower.indexOf("reify:");
  if (reify >= 0) return {kind: "text", text: (text.slice(reify).match(/^reify:[^:]+/) || ["reify"])[0]};
  if (/^(downloading|collecting|installing) /.test(lower)) {
    return {kind: "text", text: text.slice(0, 120).charAt(0).toLowerCase() + text.slice(0, 120).slice(1)};
  }
  const n = pair(text);
  if (n) {
    let words = "";
    for (const [needle, label] of [["receiving objects", "receiving objects"], ["resolving deltas", "resolving deltas"],
      ["counting objects", "counting objects"], ["compressing objects", "compressing objects"], ["download", "downloading"]]) {
      if (lower.indexOf(needle) >= 0) { words = label; break; }
    }
    const shaped = n.percent || words || text.indexOf("|") >= 0 || lower.indexOf("resolved") >= 0;
    if (shaped) return {kind: "bar", label: words, done: n.done, total: n.total, percent: n.percent};
  }
  if (lower.startsWith("cloning into") || lower.startsWith("remote: enumerating")) {
    return {kind: "text", text: text.charAt(0).toLowerCase() + text.slice(1)};
  }
  // No dialect claimed this line: the caller decides whether the line itself is the answer.
  return null;
}
// One line, as the row would say it: the dialect if one claims it, else the line itself.
function toolProgressDetail(line) {
  const found = toolProgressDialect(line);
  if (found) return found;
  const text = String(line == null ? "" : line).replace(/[\u0000-\u001F]/g, "").trim();
  return text ? {kind: "text", text} : null;
}
// The detail for a row: the newest dialect line among the newest four the window saw, else the last
// line. The window keeps only the newest line per poll, so it keeps its own short history.
const TOOL_RECENT = 4;
function toolRowDetail(row) {
  const history = Array.isArray(row.history) ? row.history : [];
  for (let index = history.length - 1; index >= 0 && index >= history.length - TOOL_RECENT; index--) {
    const found = toolProgressDialect(history[index]);
    if (found) return found;
  }
  return row.lastLine ? {kind: "text", text: String(row.lastLine).trim()} : null;
}

// The row's text: the tool, the clock, then the detail - or the stall hint when nothing has been
// written for three minutes, which is the one fact a still picture cannot carry.
function toolRowText(tool, elapsedSeconds, detail, silentSeconds) {
  const name = String(tool || "tool").trim() || "tool";
  const head = "\u27F3 " + name + " \u00B7 " + toolClock(elapsedSeconds);
  if (silentSeconds >= TOOL_STALL_SECONDS) return head + " \u00B7 no output for " + toolCompact(silentSeconds);
  if (!detail) return head;
  if (detail.kind === "bar") {
    const count = detail.percent ? detail.done + "%" : detail.done + "/" + detail.total;
    return head + " " + toolBar(detail.total > 0 ? detail.done / detail.total : 0) + " " + count +
      (detail.label ? " " + detail.label : "");
  }
  return detail.text ? head + " \u00B7 " + detail.text : head;
}

// While a tool call is in flight, show what the operation behind it is doing. A foreground
// `bash` blocks its node-thread and returns nothing until it settles, so the window otherwise shows
// only a clock - and a five-minute build is indistinguishable from a hang. The node already
// publishes the running operation on /health (`operations[]`) and its output through
// /operation; this reads both. `running` is the busy run for *this* window.
//
// The line always says the state and how much has been written, even when that is nothing: a
// silent command is a fact, and `running · 0 B` is more honest than an empty line that looks
// like the preview failed. Output bytes are not proof of useful progress (a quiet compiler is
// healthy), so the newest line is appended when there is one, not invented when there is not.
async function refreshOperationProgress(health, running) {
  const activeTrace = trace;
  if (!activeTrace || !activeTrace.pending || !running) { clearToolProgress(); return; }
  // The owner is `run:<run_id>` - serve.rs sets it for the run before the interpreter starts,
  // so an in-turn operation carries the run, not the node-thread. An operation launched outside a run
  // carries the node-thread instead. A node built before this rename reports that id as `worker_id`
  // and an even older one as `id`, so all three spellings are read: the window works against
  // whichever node it is attached to. The `worker:` *prefix* is the operation record's own durable
  // value (rust/wa-operation), not a health field, so it keeps its name too.
  const owners = [];
  if (running.run_id != null) owners.push("run:" + runKey(running));
  const nodeThreadId = running.node_thread_id != null
    ? running.node_thread_id
    : (running.worker_id != null ? running.worker_id : running.id);
  if (nodeThreadId != null) owners.push("worker:" + nodeThreadId);
  // This window's own work, by the session that owns it - and only failing that by the run/worker id an
  // older node reports (session isolation, finding 9: another session's operation is not "mine").
  const operation = (health.operations || []).find((entry) => entry.session && entry.session === chatSession)
    || (health.operations || []).find((entry) => owners.indexOf(entry.owner) >= 0);
  // No operation for this run any more: the call ended (or never started), so the row is not its.
  if (!operation) { clearToolProgress(); return; }
  const bytes = Number(operation.output_bytes) || 0;
  let tail = "";
  if (bytes > 0) {
    try {
      const response = await fetch("operation", {
        method: "POST",
        headers: apiHeaders({ "content-type": "application/json" }),
        // The window is an OPERATOR SURFACE and asks for the node scope by name (session isolation,
        // item 7 round 2): /operation no longer takes a session from the body, and a scope-less operator
        // credential is answered as a sessionless caller (its own work only). The grant is audited on the
        // node; the conversation a row belongs to is still matched below, by session.
        body: JSON.stringify({ action: "read", id: operation.operation_id, stream: "stdout", scope: "node",
          offset: Math.max(0, bytes - 2048), limit: 2048 }),
      });
      if (response.ok) {
        const page = await response.json();
        if (page && typeof page.content === "string") {
          const lines = page.content.split(/\r?\n/).filter((line) => line.trim());
          tail = lines.length ? lines[lines.length - 1].slice(0, 200) : "";
        }
      }
    } catch (error) { /* a preview is never worth breaking the run over */ }
  }
  // The operation read above is asynchronous. A reply, repaint, or session switch can finish
  // and detach this trace while it waits; only paint if this is still the live trace.
  if (trace !== activeTrace || !activeTrace.pending || typeof activeTrace.setProgress !== "function") return;
  const startedAt = Date.now() - (Number(operation.elapsed_ms) || 0);
  const changed = !toolRow || toolRow.operationId !== operation.operation_id || toolRow.outputBytes !== bytes ||
    toolRow.lastLine !== tail;
  const history = toolRow && toolRow.operationId === operation.operation_id && Array.isArray(toolRow.history)
    ? toolRow.history.slice(-(TOOL_RECENT * 2)) : [];
  if (tail && (history.length === 0 || history[history.length - 1] !== tail)) history.push(tail);
  toolRow = {operationId: operation.operation_id, tool: toolRow && toolRow.operationId === operation.operation_id ? toolRow.tool : "bash",
    startedAt, lastLine: tail, history, outputBytes: bytes,
    lastChangeAt: changed ? Date.now() : (toolRow ? toolRow.lastChangeAt : Date.now())};
  // The clock, the newest line and - when the byte count has stopped moving - how long the silence is,
  // inside the call's own topic. Nothing of it goes to the row above the status bar: that row is the
  // update notice's (Victor, 2026-11-10).
  activeTrace.setProgress(toolCallSentence());
}

// The answer is the point; the route is reference. On reply, everything the run
// did before the answer moves into one collapsed run topic at the top of the
// bubble, and the answer sits below it.
function collapseRun(finalStart = false, settled = false, answered = true) {
  const bubble = runBubble;
  if (!bubble) return;
  const body = bubble.body;
  const answer = streamBody || (settled&&answered ? Array.from(body.children).filter(node=>node.classList.contains('seg')).at(-1) : null);
  // One run topic per bubble. A run that answers more than once - a preamble, then the answer -
  // reuses the topic it already has: creating a second one nests the first inside it, and the
  // reader then opens topics to reach topics.
  const existing = Array.prototype.find.call(body.children, (c) => c.tagName === "WA-RUN");
  // The final answer is the one visible outcome: everything the run did before it belongs inside the
  // run topic above it - tool steps, thinking, commentary, retries - and only the answer stays
  // outside. That fold happens at the answer's own boundary (its begin, its reply, or settlement),
  // never when a step merely arrives: while the run is still stepping, every step is drawn directly
  // in the bubble, so a commentary that resolves mid-run does not drag the tool calls it followed
  // into a topic the reader cannot see.
  const folding = !!answer || settled || finalStart;
  // A COMPACTION IS NOT A STEP. It reports a conversation-level rewrite, not work this run performed,
  // and the run topic closes as soon as the answer lands - folding it in would hide the one visible
  // record of the rewrite behind a collapsed topic. It stays a direct child of the bubble.
  const moves = Array.prototype.filter.call(body.children,
    (c) => c !== answer && c !== existing && c.tagName !== 'WA-COMPACTION' &&
      !c.classList.contains('chat-content-run-status') &&
      (folding || (c.tagName !== 'WA-DIFF' && c.tagName !== 'WA-COMMENTARY' &&
        !(c.tagName==='WA-STEERING'&&c.dataset.state==='queued'))));
  const traces = moves.filter((c) => c.tagName === "WA-TRACE");
  // A run topic is only created once something actually ran - a run that never called a tool keeps
  // its plain answer. But once a topic exists, a later reply must still fold the previous answer into
  // it even when that batch added no tool call: the guard is about *creating* the topic, not about
  // folding into one that is already there. Getting this wrong left the preamble sitting outside as
  // its own text segment, so the bubble read run,text,text instead of one run and one answer.
  if (!existing && traces.length === 0 && !moves.some(c=>c.tagName==='WA-RETRY'||c.tagName==='WA-SUMMARY'||c.tagName==='WA-STEERING'||(c.tagName==='WA-COMMENTARY'&&folding)||settled&&(c.tagName==='WA-DIFF'||c.tagName==='WA-REASONING')) && !finalStart) return;
  if (moves.length === 0) {if(settled&&existing)existing.open=false;return;}
  const run = existing || document.createElement("wa-run");
  if (!existing) {
    body.prepend(run);
    // While the run is still going the route stays OPEN: the reader is watching it happen, and a
    // collapsed topic hides the very steps they are waiting on (measured: after the first answer the
    // topic closed and took the thinking and the tool lines with it, so a long run read as a folded
    // topic and a list of answers). It is set only when the topic is created, so a reader who closes it
    // by hand is not overruled by the next round. A repaint is history, so there it starts closed.
    run.open = !replayingMessages;
  }
  for (const child of moves) {
    run.body.append(child);
    if (typeof child.reveal === "function") child.reveal();
  }
  // Counted from the topic's own contents rather than accumulated from the moves, so a second
  // collapse cannot double-count what the first one already folded in.
  let calls = 0;
  let steps = 0;
  for (const child of run.body.children) {
    if (child.tagName === "WA-TRACE") calls += child.count || 0;
    else if (child.classList?.contains("seg") || child.dataset.decisionPrelude === 'true' ||
      (transcript.dataset.debug === 'true' && child.tagName === "WA-STEP")) steps += 1;
  }
  if (finalStart || settled) run.open = false;
  const endedAt = replayingMessages ? replayMessageEndedAt : Date.now();
  run.setSummary(steps, calls, Math.max(0, endedAt - (runStartedAt || endedAt)));
}

// A round is one step: what the model said, then the tools it chose. Closing
// both here interleaves them inside the same bubble - text, tools, text, tools -
// and the bubble only closes when the run really ends.
function flushDecision(final = false) {
  if (streamBody) {
    const text = stripThinking(streamText);
    if (text.trim()) {
      streamBody.innerHTML = renderMarkdown(text);
      streamBody.style.whiteSpace = "normal";
    } else {
      streamBody.remove();   // a step with no prose leaves no empty block
    }
    streamBody = null;
    streamText = "";
  }
  finishTrace();
  if (final) {
    // The run is over: its route folds away, and the answer is what is left to read.
    if (runBubble) {
      for (const topic of runBubble.body.querySelectorAll(":scope > wa-run")) topic.open = false;
    }
    runBubble = null;
  }
  pin();
}

function paintDelta() {
  if (!streamBody) return;
  // Formatting is presentation, not proof of provider phase or completion.
  streamBody.innerHTML = renderMarkdown(stripThinking(streamText));
  streamBody.style.whiteSpace = 'normal';
  pin();
}

// A retry never rolls back effects. It seals ONLY provisional model output;
// the bridge supplies a retained interrupted snapshot before regenerating it.
function interruptSubscriptionAttempt(saved) {
  if (!saved || saved.tools_executed !== 0 || typeof saved.id !== 'string' ||
      typeof saved.reasoning !== 'string' || !Array.isArray(saved.texts) || !Array.isArray(saved.decisions)) return;
  const bubble=currentBubble();
  if (Array.from(bubble.querySelectorAll('[data-interrupted-attempt]')).some(node=>node.dataset.interruptedAttempt===saved.id)) return;
  finishRunStep('unfinished');
  for (const item of saved.texts) {
    if (typeof item.pending_id !== 'string' || typeof item.text !== 'string') continue;
    let node=Array.from(bubble.querySelectorAll('[data-pending-id]')).find(node=>node.dataset.pendingId===item.pending_id);
    if (!node && item.text) {
      node=document.createElement('div');node.className='seg';node.textContent=item.text;
      node.dataset.pendingId=item.pending_id;bubble.body.append(node);
    }
    if (node) {node.classList.remove('phase-pending','final-answer');node.classList.add('phase-incomplete');}
  }
  if (saved.reasoning) {
    appendReasoning(saved.reasoning,true);
    reasoningBlock?.classList.add('phase-incomplete');
    // The preserved attempt is a finished train of thought: the regenerated response's reasoning starts
    // a new topic beside it, in place, instead of appending to the attempt that was thrown away.
    endReasoningTopic();
  }
  if (!trace && saved.decisions.length) {
    for (const item of saved.decisions) currentTrace().addDecision(item.call_id,item.name,item.arguments_text,item.complete,item.previous_call_id);
  }
  const marker=document.createElement('div');marker.className='patch-note';
  marker.dataset.interruptedAttempt=saved.id;
  marker.textContent='Interrupted model attempt — preserved, not executed; regenerating response';
  bubble.body.append(marker);
  markPendingTextIncomplete();markStreamedCommentaryIncomplete();
  if (streamBody) streamBody.classList.add('phase-incomplete');
  flushDecision();
  delete bubble.dataset.finalMessage;
  releaseAnswerAnchor(transcript,false);
}

function handleEvent(event) {
  if (!replayingMessages && transcript===messages && !['done','error'].includes(event.type)) markRunStreamAlive();
  if (["round", "reasoning", "commentary", "commentary_delta", "commentary_end", "pending_delta", "decision", "step_phase", "tool", "tool_result", "delta", "reply", "final_answer", "error", "done"].includes(event.type)) {
    if(transcript===messages)clearActiveRunNotice();
  }
  if (event.type === 'delegated') {
    if(event.task?.subagent_id)renderSubagentCard(event.task);
  } else if (event.type === "final_answer_begin") {
    const bubble = currentBubble();
    const key = [event.run_id || '', event.response_id || '', event.message_id || event.pending_id || ''].join('|');
    if (!event.message_id && !event.pending_id) return;
    let seen=answerSeen.get(bubble);
    if (!seen) {seen=new Set();answerSeen.set(bubble,seen);}
    if (seen.has(key)) return;
    seen.add(key);
    bubble.dataset.answerBegan = "1";
    // A tool-capable request streams its prose as provisional commentary. An explicit provider
    // `final_answer` phase is the other way the same prose is identified as the answer; the
    // conversion is the same one (a run cannot convert twice).
    if (bubble.dataset.runTools === "1" && streamedCommentaryBlock &&
        streamedCommentaryBlock.parentNode === bubble.body && bubble.dataset.answerConverted !== "1") {
      convertProvisionalAnswer(bubble, streamedCommentaryBlock, event.message_id);
      bubble.dataset.finalMessage = key;
      return;
    }
    // A candidate that was converted and is now superseded by another provider final phase was a
    // prelude; keep it as activity instead of re-rendering it into the new candidate.
    if (streamBody?.classList.contains('answer-wrap')) {
      streamBody.classList.remove('final-answer');
      streamBody.dataset.answerComplete = 'false';
      streamBody = null;
      streamText = '';
      bubble.dataset.answerConverted = '0';
    }
    if (streamBody) flushDecision();
    bubble.dataset.finalMessage = key;
    if (!streamBody) {
      streamBody = document.createElement('div');
      streamBody.className = 'seg final-answer';
      bubble.body.append(streamBody);
    }
    // The answer is the step's own outcome, so the prepainted step shape has served its purpose - and
    // it must not be folded into the run topic this answer creates.
    dropStepPlaceholders();
    collapseRun(true);
    if (!answerReleased.has(transcript)) anchorAnswer(streamBody);
  } else if (event.type === "retry") {
    const index=Number(event.index),limit=Number(event.limit);
    if(!Number.isInteger(index)||index<1||!Number.isInteger(limit)||limit<1||limit>10||index>limit)return;
    if(event.state==='interrupted')interruptSubscriptionAttempt(event.discarded_attempt);
    const bubble=currentBubble(),id=String(event.retry_id || 'subscription-recovery');
    let retry=Array.from(bubble.querySelectorAll('wa-retry')).find(node=>node.dataset.retryId===id);
    if(!retry){retry=document.createElement('wa-retry');retry.dataset.retryId=id;bubble.body.append(retry);}
    retry.update(event);
    if(!replayingMessages) {
      showRunStep('retry:'+id+':'+(event.cycle||1)+':'+event.index+':'+event.state,
        event.state==='reconnecting'?'Reconnecting in 3 minutes':'Retry '+event.index+'/'+event.limit+' — '+event.state);
      setStatus('Retry '+event.index+'/'+event.limit+' — '+(event.reason || event.state));
    }
  } else if (event.type === "round") {
    releaseProvisionalAnchor(transcript);
    if (!replayingMessages) liveReasoningRound = Number(event.n) || liveReasoningRound + 1;
    // `tools` is the request's own tool surface (lua/core/agent.lua). It is per step, so a later
    // round of the same run resets the answer phase: its prose starts provisional again.
    const bubble = currentBubble();
    bubble.dataset.runTools = Number(event.tools) > 0 ? "1" : "0";
    bubble.dataset.answerBegan = "0";
    if (event.run_id) { bubble.dataset.runId = String(event.run_id); noteTurnRunId(event.run_id); }
    if (!runStartedAt) runStartedAt = Date.now();
    markStreamedCommentaryIncomplete();
    // A new round is ONE PROVIDER STEP, and one step's thinking is ONE TOPIC: the thought that
    // streamed so far is detached where it stands - same node, same parent, same position, still OPEN
    // (see `sealReasoning`) - and this step's reasoning draws a new node after the steps that already
    // arrived (see `appendReasoning`). This is the hole the operator reported: the round boundary
    // only moved the text into the finished part of the SAME node, so a round's thought landed in the
    // topic drawn for an earlier round (or every round accumulated in the one topic above all the
    // tool steps: "thinking 2575 chars" above five "1 tool call" topics).
    sealReasoning();
    flushDecision();
    // ONE PROVIDER STEP BEGINS HERE and it has not said what it is yet: fill the vacuum with the shape
    // of the topic that is coming (see `beginStepPlaceholder`). The `model`/`thinking` status note does
    // the same; whichever reaches the renderer first prepaints the step, and the second is a no-op.
    beginStepPlaceholder();
  } else if (event.type === "run_counts") {
    applyRunCounts(event.counts);
  } else if (event.type === 'steering') {
    renderSteering(event);
  } else if (event.type === 'compact') {
    // The rewrite the run just performed: the provider context was rebuilt from the summary and the
    // original transcript is still in the ledger. It belongs to the run that compacted, in its bubble.
    renderCompaction(event, currentBubble().body);
  } else if (event.type === "checkpoint") {
    if (runStepState && !runStepState.userSeq && !trace) runStepState.userSeq = Number(event.seq) || null;
  } else if (event.type === "node") {
    // Another window renamed this node, or this one did: either way the name is the node's,
    // so take it from the event and let the list catch up.
    if (event.name) updateNodeLabel(event.name, event.worktree);
    refreshNodes();
  } else if (event.type === "status") {
    const note = event.text || "working";
    showRunStep(note === "model" ? "model" : note === "thinking" ? "preparing" : "status:" + note,
      note === "model" ? "Reasoning" : note === "thinking" ? "Preparing turn" : note);
    setStatus(note === "model" || note === "thinking" ? "" : "wasm-agent is " + note + "…");
    // A step that has just said it is starting has no topic of its own yet, so the shape of the one
    // that is coming is drawn where it will be (see `beginStepPlaceholder`).
    if (note === "model" || note === "thinking") beginStepPlaceholder();
  } else if (event.type === "commentary") {
    showRunStep("commentary", "Progress update");
    const pendingKey = String(event.pending_id || '');
    const pending = phasePendingText.get(pendingKey);
    if (pending?.node === answerAnchors.get(transcript)) releaseAnswerAnchor(transcript, false);
    if(streamedCommentaryBlock && (!event.pending_id || streamedCommentaryBlock.dataset.pendingId===pendingKey)) {
      removePendingText(event.pending_id);
      streamedCommentaryBlock.setText(event.text || streamedCommentaryText);
      finishStreamedCommentary(event.message_id);
    } else if (appendCommentary(event.text || "", event.message_id, event.pending_id, false, pending?.node || null)) {
      // The resolved topic took the provisional segment's own place, so the text the reader was
      // watching does not jump to the end of the bubble when its phase is established.
      if (pending) phasePendingText.delete(pendingKey);
    } else removePendingText(event.pending_id);
  } else if (event.type === "commentary_delta") {
    showRunStep("commentary", "Progress update");
    appendStreamedCommentary(event.text || "",event.pending_id);
  } else if (event.type === "commentary_end") {
    finishStreamedCommentary(event.message_id);
  } else if (event.type === "step_phase") {
    // The node read this step's own provider completion reason and says the step was a decision,
    // not an answer. Only that value moves the prose; any other phase, and a step that sent none,
    // leaves the text where it is - in the answer's place.
    if (event.phase === "commentary") {
      // A tool-capable request's prose already streams inside the commentary topic, so its phase is
      // settled by a label flip on that node. The legacy path (prose streamed as a plain segment) is
      // still converted in place for a run that did not declare its tool surface.
      if (!settleProvisionalCommentary(event.message_id)) {
        promoteStepToCommentary(event.text, event.message_id);
      }
    }
  } else if (event.type === "reasoning") {
    showRunStep("reasoning", "Reasoning");
    // A reasoning model can think for a long time before it says anything, and a
    // silent panel is indistinguishable from a hung one. Keep the reasoning
    // topic; the compact measured phase provides the live "not hung" signal.
    appendReasoning(event.text || "", event.complete === true,
      event.round == null ? null : Number(event.round));
    if (!replayingMessages) setStatus("");
  } else if (event.type === "decision") {
    addDecision(event);
  } else if (event.type === "tool") {
    releaseProvisionalAnchor(transcript);
    // A tool call for the message whose prose is still provisional settles it as commentary:
    // nothing moves and nothing is re-labelled beyond removing the pending state.
    settleProvisionalCommentary();
    // A candidate answer already converted and then followed by a tool call was a prelude, not the
    // answer. It stays as activity (folded below) and the run may still convert its real answer.
    const demoted = runBubble?.body.querySelector(":scope > .seg.final-answer.answer-wrap");
    if (demoted) {
      demoted.classList.remove("final-answer");
      demoted.dataset.answerComplete = "false";
      runBubble.dataset.answerConverted = "0";
    }
    if (streamBody?.classList.contains('final-answer')) {
      streamBody.classList.remove('final-answer');
      if (streamBody.classList.contains('answer-wrap')) {
        // A converted answer that is followed by a tool call was a candidate, not the answer: keep
        // the prose block as activity (folded below) instead of re-rendering it from `streamText`,
        // which is empty after the conversion.
        streamBody.dataset.answerComplete = "false";
        streamBody = null;
        streamText = "";
        flushDecision();
      } else {
        flushDecision();
      }
      collapseRun();
    }
    // The bound travels with the tool event when the host enforces one (bash/shell); /health is the
    // fallback so an in-flight line still says "of 300s" instead of only "42s".
    const boundMs = event.timeout_ms != null ? event.timeout_ms
      : (event.name === "bash" || event.name === "shell" ? execTimeoutSeconds * 1000 : null);
    if (event.name === "run") {
      // No Run(code=...) row: the script has its own block (drawn from run_code_delta), and a second
      // row naming the call would be the collapsed presentation this change removes. The script the
      // provider assembled is authoritative when it differs (a delta lost to a reload), so the block
      // is completed with it - never re-labelled, never re-ordered.
      const block = runCodeBlock(event.call_id);
      const code = event.arguments && typeof event.arguments.code === "string" ? event.arguments.code : "";
      if (code && block.script !== code) block.script = code;
    } else {
      addTool(event.name, event.arguments, { timeoutMs: boundMs, callId: event.call_id });
    }
  } else if (event.type === "tool_result") {
    settleTool(event.result, event.name, event.failed, event.cancelled);
  } else if (event.type === "pending_delta") {
    showRunStep("output", "Model output");
    const key = String(event.pending_id || "");
    if (!key) return;
    if (statusLabel) { setText(statusLabel, ''); updateRunPhase(); }
    let pending = phasePendingText.get(key);
    if (!pending) {
      // The node that streams first is already the element that will become the commentary topic:
      // the bridge has not stated this item's phase yet, so the text is drawn in the commentary
      // element's pending state. Resolution is then an attribute/label flip on that node, not a
      // `replaceWith` from a differently styled block - that swap is what moved the text the
      // operator was reading. It stays provisional until the provider's per-item phase arrives.
      // The provisional commentary node is the next topic of the run: close the thinking in place.
      sealReasoning();
      const node = document.createElement("wa-commentary");
      node.classList.add("phase-pending");
      // Open while provisional too: the phase is not known yet but the box is (the component's
      // `expanded` default), and a topic that is open when its phase resolves is one node the reader
      // was already reading, not a closed row that pops open later.
      node.dataset.pendingId=key;
      currentBubble().body.append(node);
      anchorRunStepContent(node);
      pending = { node, text: "" };
      phasePendingText.set(key, pending);
      anchorAnswer(node);
    }
    pending.text += event.text || "";
    pending.node.rawText = pending.text;
    // Rendered while it streams, through the same `setText` every topic body uses: the body is the
    // transcript's one Markdown renderer, and the character count is the one the resolved state keeps.
    pending.node.setText(pending.text);
    pin();
  } else if (event.type === "run_code_delta") {
    // The model writing the run tool's script. Drawn exactly as it arrives: the block opens on the
    // first piece, and every later one is appended - never re-parsed as an answer and never held until
    // the call closes (that collapse is what this event exists to undo).
    showRunStep("tools", "Executing tools");
    const block = runCodeBlock(event.call_id);
    block.append(event.text || "");
  } else if (event.type === "delta") {
    showRunStep("answer", "Writing response");
    removePendingText(event.pending_id);
    if (statusLabel) { setText(statusLabel, ''); updateRunPhase(); }
    if (carriesTools(currentBubble())) {
      // A request that carried tools has no provider label for its prose, so the first content
      // token streams inside a provisional commentary topic. A later tool call settles that label;
      // a `stop` with no tool call converts it into the answer (see `reply`).
      appendStreamedCommentary(event.text || "", event.pending_id);
      streamText += event.text || "";
    } else {
      // A new segment per step, inside the same bubble.
      if (!streamBody) {
        streamBody = document.createElement("div");
        streamBody.className = "seg";
        currentBubble().body.append(streamBody);
        anchorRunStepContent(streamBody);
        anchorAnswer(streamBody);
      }
      if(event.pending_id)streamBody.dataset.pendingId=String(event.pending_id);
      streamText += event.text || "";
      streamBody.rawText=streamText;
      // Keep streaming observable synchronously, including background tabs where
      // animation frames may stop. Allocation reclamation bounds renderer growth.
      paintDelta();
    }
  } else if (event.type === "reply") {
    // A reply with no step of its own leaves nothing to wait for: the step shape is not a topic and
    // must not outlive the reply that ended the step.
    dropStepPlaceholders();
    if (!replayingMessages) finishRunStep();
    const finalText = stripThinking(event.text || streamText);
    // The provisional commentary that is still pending when its run says `reply` can only be the
    // final answer: a tool call would have settled its label already. Capture it before the generic
    // teardown marks it. (A replayed row renders through the normal segment path.) The ordinary
    // provider route streams it through `delta`; a subscription route whose per-item phase never
    // arrived streams the same prose through `pending_delta`, so that node is the same answer.
    let provisionalAnswer = (!replayingMessages && streamedCommentaryBlock && runBubble &&
      streamedCommentaryBlock.parentNode === runBubble.body && runBubble.dataset.runTools === "1" &&
      runBubble.dataset.answerConverted !== "1") ? streamedCommentaryBlock : null;
    if (!provisionalAnswer && !replayingMessages && runBubble && runBubble.dataset.runTools === "1" &&
        runBubble.dataset.answerConverted !== "1") {
      const pending = Array.from(phasePendingText.values()).find(
        (item) => item.node.parentNode === runBubble.body &&
          (stripThinking(item.text) === finalText || (finalText === "" && stripThinking(item.text) !== "")));
      if (pending) provisionalAnswer = pending.node;
    }
    discardPendingText();
    if (!provisionalAnswer) markStreamedCommentaryIncomplete();
    if (statusLabel) { setText(statusLabel, 'finishing…'); updateRunPhase(); }
    if (!replayingMessages && event.message_id && renderedMessageIds.has(String(event.message_id))) {
      // The durable reply can be repainted before its trailing `reply` event is replayed.
      // Keep the saved bubble and let `done` settle it without appending the answer twice. The thinking
      // topic is NOT sealed here: a run's thinking is one topic that keeps its place, and forgetting the
      // node would draw the next burst as a second topic below the step that followed this reply.
      finishTrace();
      streamBody = null;
      streamText = "";
      return;
    }
    if (!replayingMessages) voiceLastAnswer = finalText;
    const converted = provisionalAnswer
      ? !!convertProvisionalAnswer(runBubble, provisionalAnswer, event.message_id) : false;
    const alreadyConverted = !!streamBody && streamBody.classList.contains('answer-wrap');
    if (streamBody) {
      if (event.message_id) streamBody.dataset.messageId = event.message_id;
      // The converted answer is already the streamed prose, moved - re-rendering it here would
      // replace the text box whose metrics the conversion guarantees.
      if (!converted && !alreadyConverted) {
        streamBody.innerHTML = renderMarkdown(finalText);
        streamBody.rawText=event.text || streamText;
        streamBody.style.whiteSpace = "normal";
      }
    } else {
      // No streamed block: this reply itself is the prose. A request that carried tools has its answer
      // drawn in the conversion's own shell (see `answerShell`), because a later repaint of the same
      // ledger row must land on that box and not on a second, differently measured one; a request that
      // carried no tools is answering, so its prose is the bubble's plain answer segment. `event.tools`
      // is the request's own surface when the caller knows it (a repaint reads it from the ledger); in
      // a live run the bubble already recorded it from the step's `round` event.
      const bubble = currentBubble();
      const tools = event.tools !== undefined ? Number(event.tools) > 0
        : bubble.dataset.runTools === "1";
      const segment = tools ? answerShell(bubble, event.message_id) : document.createElement("div");
      if (!tools) {
        segment.className = "seg";
        if (event.message_id) segment.dataset.messageId = event.message_id;
      }
      const text = tools ? answerText(segment) : segment;
      text.innerHTML = renderMarkdown(finalText);
      text.rawText = event.text || streamText;
      if (tools) text.style.whiteSpace = "normal";
      bubble.body.append(segment);
      anchorRunStepContent(segment);
      streamBody = segment;
    }
    finishTrace();
    // While active the diff remains below the candidate answer. Settlement folds
    // every activity topic (including commentary/diff) into one run above the final answer.
    collapseRun();
    // The conversion already placed this node as the answer; re-adding a class it carries would rewrite
    // the answer's class attribute for nothing (and it is the answer's own first paint, not a later pass).
    if (!streamBody.classList.contains('final-answer')) streamBody.classList.add('final-answer');
    // A LATE answer - the node created by its own confirmation rather than by a conversion - is still brought
    // to its beginning, exactly as it was. The geometric rule below covers the ordinary case; this covers the
    // one where the node itself is new, which is also the path the smooth-motion and reduced-motion contracts
    // are written against.
    const newlyConfirmed = !streamBody.classList.contains('answer-wrap');
    if (newlyConfirmed && !answerReleased.has(transcript)) anchorAnswer(streamBody,true);
    streamBody.dataset.answerComplete='true';
    // THE FIRST LINE, MEASURED WHEN THE ANSWER IS DONE - and by GEOMETRY, not by `answerReleased`.
    //
    // The conversion decides at the first chunk; `answerReleased` latches for the whole bubble the moment the
    // wheel moves once. Since the thinking topic now stays open and readable, the operator scrolls it during
    // the run - so by the time the answer lands the anchor was already released and the answer stayed at its
    // end, needing a manual scroll (operator, 2026-10-21: the second report of this regression).
    //
    // The rule is theirs, and it is geometric: bring the first line to the chat content top only when it
    // overflows above it, and never when the reader is reading something EARLIER than this answer (they are
    // above its first line entirely, and pulling them forward would take the page out from under them).
    // An answer that fits is left exactly where the reader already has it.
    {
      const box=transcript.getBoundingClientRect();
      const rect=streamBody.getBoundingClientRect();
      const answerTop=transcript.scrollTop+(rect.top-box.top);
      const readingEarlier=transcript.scrollTop+transcript.clientHeight<answerTop;
      // "Shown" is the whole test: a first line above the content top (scrolled past) OR below its bottom (a
      // late answer appended out of view) is not shown, so it is brought into view; one already visible is
      // left exactly where the reader has it.
      const shown=rect.top>=box.top-1 && rect.top<=box.bottom-1;
      if (!shown && !readingEarlier) {
        // Claimed directly, not through `anchorAnswer`: that gate refuses when the reader is not following,
        // and the whole point of this rule is the reader who scrolled the thinking and is therefore released.
        answerReleased.delete(transcript);
        answerAnchors.set(transcript, streamBody);
        // The house motion, not a jump: the same 220ms glide every other answer uses, which collapses to an
        // instant alignment for a reader who prefers reduced motion or is already there.
        smoothAnswerStart(transcript, streamBody);
        streamBody.dataset.answerAnchor='top';
      }
    }
    // No `sealReasoning()` here either: the answer arriving is not the end of the thought, and the topic
    // it would have forgotten is the one the next burst belongs in (see `appendReasoning`).
    const diff = renderDiff(currentBubble(), event.changes);
    if (diff) {
      diff.dataset.messageId = event.message_id || "";
      if (diff.dataset.messageId) askUndoable(diff);
    }
    streamBody = null;
    streamText = "";
    if (event.message_id) renderedMessageIds.add(String(event.message_id));
    // The bubble stays open for the rest of the run. A model that speaks between tool batches is
    // still one run, and the run topic has to be able to span everything it did; closing the bubble
    // here was the bug - one run drew one bubble per reply. flushDecision(true) closes it, on `done`
    // or on the next user turn, which is the contract its own comment already stated.
  } else if (event.type === "final_answer") {
    // The node identifies this run's answer exactly once (lua/core/agent.lua) and sends only ids and
    // lengths. The answer is already on screen or about to be; this event never blocks or re-renders
    // it. A repeated emission for the same run/message is refused by `emitFinalAnswer`.
    const bubble = runBubble;
    if (bubble && event.answer_id) bubble.dataset.answerId = String(event.answer_id);
    emitFinalAnswer({ session_id: event.session_id || chatSession, run_id: event.run_id,
      message_id: event.message_id, answer_id: event.answer_id,
      text_len: event.text_len, at: event.at });
  } else if (event.type === "usage") {
    if(rendererTask){updateChildContextReadouts();return;}
    settings.usage = event.total || settings.usage;
    // The model a turn actually ran with is the composer label's fact; `updateChip()` paints it.
    if (event.model) lastUsedModel = event.model;
    updateChip();
    if (balloon.open) { renderUsage(); renderControls(); }
  } else if (event.type === "error") {
    dropStepPlaceholders();
    if(!replayingMessages&&transcript===messages)stopLiveness();
    releaseAnswerAnchor();
    markPendingTextIncomplete();
    markStreamedCommentaryIncomplete();
    add("assistant", "error: " + (event.error || "unknown"));
    finishRunStatus("failed");
    finishTrace();
    runBubble = null;
    voiceLastAnswer = "";
    voiceRunSettled();
  } else if (event.type === "done") {
    // Drained before the footer folds anything: a placeholder folded into the run topic would leave an
    // empty run topic behind it, which is worse than the vacuum it filled.
    dropStepPlaceholders();
    if(!replayingMessages&&transcript===messages)stopLiveness();
    if(answerAnchors.get(transcript)?.dataset.answerComplete!=='true')releaseAnswerAnchor();
    markPendingTextIncomplete();
    markStreamedCommentaryIncomplete();
    finishRunStatus();
    flushDecision(true);
    voiceRunSettled();
  }
  keepStatusLast();
  if(event.type==='done' && answerAnchors.has(transcript))pin();
}

function restoreDraft() {
  let text = "";
  try { text = localStorage.getItem(DRAFT_KEY) || ""; } catch (error) { text = ""; }
  if (!text) return;
  input.value = text;
  autosize();
  draftNow = snapshotDraft();
}

// ---- coming back after a respawn ---------------------------------------------------------
//
// A window is a view of a durable ledger, which is what makes patching it safe. This is the other
// half of that promise: after a respawn it must come back to the conversation it was in and
// repaint it, instead of starting blank and looking like the work is gone. It did start blank -
// a patch reloaded the window and both the transcript and a half-written prompt disappeared.

// Repaint a transcript by replaying the stored runs as the events the live view already
// understands. Reusing handleEvent is the point: a repainted bubble is built by exactly the code
// that built it the first time, so the two cannot drift apart.
let replayingMessages = false;
let replayMessageEndedAt = 0;
let replayRunLastMessage = null;
let renderedMessageIds = new Set();
function finishReplayedRun(isLast = false, options = {}) {
  // The last run's ledger state is authoritative. A saved interim answer may be followed by a
  // tool call and a stopped run; its bubble must not say "completed" above an unfinished notice.
  // An active run has no final duration yet. Earlier runs have no stored terminal state, so only
  // a final assistant answer (content and no tool calls) supports "completed" for them.
  if (!runBubble || (isLast && options.active)) { clearStatus(); return; }
  const finalAnswer = replayRunLastMessage?.role === "assistant" &&
    replayRunLastMessage.phase !== "commentary" &&
    !!replayRunLastMessage.content && !(replayRunLastMessage.tool_calls || []).length;
  let label = finalAnswer ? "completed" : "unfinished";
  if (isLast && options.state === "failed") label = "failed";
  else if (isLast && options.state === "unfinished") label = "unfinished";
  else if (isLast && options.state === "answered") label = "completed";
  const settledAt = Number(options.stateAt);
  if (isLast && Number.isFinite(settledAt) && settledAt > 0 &&
      label !== "completed" && settledAt * 1000 > replayMessageEndedAt) {
    replayMessageEndedAt = settledAt * 1000;
  }
  if (!statusLine) setStatus(label);
  finishRunStatus(label);
  for(const retry of runBubble?.querySelectorAll('wa-retry') || [])retry.freeze();
}
// ---- device notifications: the engine bell, and the native toast it turns on --------
//
// A settled child that owes a judgement reaches the operator as the wake the node already runs:
// `lua/core/completions.lua` decides `review.needs_wake`, and *only* where a judgement is owed does it
// start a coordinator run in this thread - whose first user row is the notice below. Nothing else
// writes that row, so this inherits that decision exactly: the classes the outbox skips (a
// self-reporting responder profile with nothing left to review, a cancelled child whose checkout is
// clean) never wake, so there is nothing here to notify about. No new polling loop either: this reads
// the transcript the page is already repainting (`restoreSession` on boot and `followRun` while a run
// is in flight), which is the same place the wake appears.
//
// The page does not raise the toast: a page has no process identity on the Windows notification
// platform. It asks the window shell, which raises it and answers (§window.wasmAgent.notify).
//
// The preference is device-local on purpose. Whether *this* machine should make a noise is a fact
// about this machine, not about the node, and a node setting would decide for the laptop and the
// phone at once.
const COMPLETION_NOTICE = "[Child completion notice]";
const NOTIFY_PREFERENCE_KEY = "wa.notify.settlement";
const NOTIFY_WATERMARK_KEY = "wa.notify.settlement.seen";

let notifyStorageAvailable = true;
let notifyShellState = "";
let lastNotifyResult = null;
// The engine card's own nodes, assigned where the engine is wired. `let` and guarded: a repaint that
// notifies must never be the thing that throws because a card is missing from the DOM.
let notifyBellEl = null;
let notifyStateNoteEl = null;
let notifyDetailEl = null;
let notifyResultEl = null;
let notifyTestEl = null;

/// "on" only when this device's own storage says so. Anything unreadable is **off**: a device that
/// cannot remember the choice has not been told to make a noise.
function notifyPreference() {
  try {
    return localStorage.getItem(NOTIFY_PREFERENCE_KEY) === "on" ? "on" : "off";
  } catch (error) {
    notifyStorageAvailable = false;
    return "off";
  }
}

function setNotifyPreference(on) {
  try {
    localStorage.setItem(NOTIFY_PREFERENCE_KEY, on ? "on" : "off");
    notifyStorageAvailable = true;
  } catch (error) {
    notifyStorageAvailable = false;
  }
}

/// A notice is marked seen whether or not the bell is on, so switching the bell on tells the operator
/// about the *next* settlement instead of replaying every one it slept through.
function rememberNotifyWatermark(session, seq) {
  try { localStorage.setItem(NOTIFY_WATERMARK_KEY, JSON.stringify({ session, seq })); }
  catch (error) { notifyStorageAvailable = false; }
}

function readNotifyWatermark(session) {
  try {
    const stored = JSON.parse(localStorage.getItem(NOTIFY_WATERMARK_KEY) || "null");
    if (stored && typeof stored === "object" && String(stored.session || "") === session) {
      const seq = Number(stored.seq);
      return Number.isFinite(seq) ? seq : -Infinity;
    }
  } catch (error) { /* unreadable or belonging to another thread: nothing has been seen in this one */ }
  return -Infinity;
}

/// The wake notices in a transcript, in ledger order.
function evaluationNotices(rows) {
  return (rows || []).filter((row) => row && row.role === "user" && typeof row.content === "string" &&
    row.content.startsWith(COMPLETION_NOTICE));
}

/// What the toast says, read out of the wake's own sentence. A notice whose shape is not the one
/// `completions.lua` writes still notifies - the wake is the evidence - but nothing about the child is
/// invented: the id and the reported state appear when they can be read, and are left out when they
/// cannot.
function settlementNotice(row) {
  const text = String(row.content || "");
  const id = (/^\[Child completion notice\] Task (\S+) settled\./.exec(text) || [])[1] || "";
  const state = (/Reported state: \{.*?"state":"([^"]*)"/.exec(text) || [])[1] || "";
  const what = id ? `Task ${id}${state ? ` settled (${state})` : " settled"}` : "a child task settled and owes an evaluation";
  return { title: "Evaluation owed", body: what };
}

/// Ask the window shell for a native notification. The shell answers with its own result
/// (`{supported, delivered, reason, identity, app_name}`); a surface with no shell answers with a
/// refusal that says so, because that is what happened - the page raised nothing itself.
async function raiseNotification({ title, body, diagnostic = false }) {
  const shell = native;
  if (!shell || typeof shell.notify !== "function") {
    lastNotifyResult = { supported: false, delivered: false,
      reason: "this surface has no window shell, so a page cannot raise a Windows notification" };
    return lastNotifyResult;
  }
  try {
    lastNotifyResult = await shell.notify({ title, body, diagnostic });
  } catch (error) {
    lastNotifyResult = { supported: false, delivered: false,
      reason: "the shell call failed: " + String((error && error.message) || error) };
  }
  return lastNotifyResult;
}

/// One toast for each settlement that owes an evaluation - and nothing at all when the bell is off.
/// Returns the notices it acted on, which is what a test asserts against.
function announceSettlements(rows) {
  const notices = evaluationNotices(rows);
  if (!notices.length) return [];
  const session = chatSession || "";
  const seq = (row) => (Number.isFinite(Number(row.seq)) ? Number(row.seq) : -Infinity);
  const seen = readNotifyWatermark(session);
  const fresh = notices.filter((row) => seq(row) > seen).sort((a, b) => seq(a) - seq(b));
  if (!fresh.length) return [];
  rememberNotifyWatermark(session, Math.max(...notices.map(seq)));
  // Off means nothing is raised, not "raised and then hidden": there is no call to make.
  if (notifyPreference() !== "on") return [];
  const toast = settlementNotice(fresh[fresh.length - 1]);
  raiseNotification(toast).then((result) => {
    paintNotifyResult(result);
    console.info("settlement notification", toast.title, toast.body, result.delivered ? "delivered" : "not delivered: " + result.reason);
  });
  return fresh;
}

function paintNotifyResult(result) {
  lastNotifyResult = result || lastNotifyResult;
  if (!notifyResultEl) return;
  const value = lastNotifyResult;
  if (!value) { notifyResultEl.textContent = ""; notifyResultEl.removeAttribute("data-delivered"); return; }
  notifyResultEl.dataset.delivered = String(value.delivered === true);
  notifyResultEl.textContent = value.delivered
    ? `delivered to Windows as "${value.app_name || "unknown app name"}" (${value.identity || "identity unknown"}) - delivery, not proof that it was seen`
    : `not delivered: ${value.reason || "the shell gave no reason"}`;
}

/// The one place the bell's state is drawn: the topic row's note, the switch, the test control and the
/// explanation are painted together, so they cannot show three different states.
function paintNotifyState() {
  const on = notifyPreference() === "on";
  if (notifyBellEl) { notifyBellEl.checked = on; notifyBellEl.disabled = !notifyStorageAvailable; }
  if (notifyTestEl) notifyTestEl.disabled = !on || !notifyStorageAvailable;
  if (notifyStateNoteEl) notifyStateNoteEl.textContent = on ? "on for this device" : "off on this device";
  if (notifyDetailEl) {
    const lines = [on
      ? "A child task that settles owing an evaluation raises a Windows notification on this device."
      : "Nothing is raised on this device while this is off, including the test below."];
    lines.push("The choice is stored in this window's own storage, so it is per device: the node is not told and no other device is affected.");
    if (!notifyStorageAvailable) {
      lines.push("This window refuses local storage, so the choice cannot be kept here and notifications stay off.");
    }
    if (notifyShellState) lines.push(notifyShellState);
    notifyDetailEl.textContent = lines.join(" ");
  }
}

/// Whether the shell can raise a toast at all, without raising one. Runs when the card is opened:
/// "the shell cannot" and "the bell is off" look identical from the outside otherwise.
async function refreshNotifySupport() {
  const shell = native;
  if (!shell || typeof shell.notifySupport !== "function") {
    notifyShellState = "No window shell in this surface (a browser page cannot raise a Windows notification), so the bell has nothing to switch on here.";
  } else {
    const support = await shell.notifySupport();
    notifyShellState = support.supported
      ? `Shell ready: Windows accepted the identity "${support.identity || "unknown"}", which it shows as "${support.app_name || "unknown"}".`
      : `This shell cannot raise notifications: ${support.reason}`;
  }
  paintNotifyState();
}

// WHAT A TOOL-CALL TOPIC IS, ACROSS A REPAINT: the calls it holds. The element is recreated from the
// rows, but the call ids inside it are the ledger's own, so they name the same step; the topic's own
// `ledgerKey` is the fallback for one whose call ids are empty. This is the key a repaint uses to keep
// the reader's fold choice (see `repaintMessages`), the way the summary and steering topics already do.
function traceChoiceKey(node) {
  const calls=Array.from(node.querySelectorAll('.tool-line[data-call-id]')).map(line=>line.dataset.callId).filter(Boolean);
  if(calls.length)return 'calls:'+calls.join('|');
  return node.dataset.ledgerKey?'segment:'+node.dataset.ledgerKey:'';
}

function repaintMessages(rows, options = {}) {
  // Was the reader parked on a settled answer's first line when this repaint began? The redraw below
  // replaces every node, so that node (and the WeakMap entry naming it) is gone by the time the motion
  // would resume; the answer the repaint draws has to inherit the anchor, or the reader is sent back to
  // the bottom (operator, 2026-10-22: "it goes to the first line, then bounces to the end").
  const priorAnchor = answerAnchors.get(transcript);
  const priorAnchoredAnswer = !!(priorAnchor && priorAnchor.dataset.answerComplete === 'true');
  const savedSteps = runStepState?.scope === runStepScope() ? runStepState : null;
  const savedCounts = runCounts?.scope === runStepScope() ? runCounts : null;
  const savedSteering=Array.from(runBubble?.querySelectorAll('wa-steering')||[]).filter(node=>node.fact?.state==='queued').map(node=>({node,fact:node.fact}));
  const topicChoices=Array.from(transcript.querySelectorAll('wa-summary,wa-steering,wa-compaction')).map(node=>({id:node.dataset.summaryId||node.dataset.steeringId||node.dataset.compactionKey,open:node.open}));
  const commentaryChoices=Array.from(transcript.querySelectorAll('wa-commentary')).map(node=>({id:node.dataset.messageId,pending:node.dataset.pendingId,text:node.body.textContent,open:node.open}));
  // A TOOL/DECISION TOPIC IS CREATED COLLAPSED NOW, so an open state it carries is the reader's own
  // choice (or the one failed-call opening): a repaint that rebuilt it collapsed would overrule the
  // reader who opened it. The topic is named by the CALLS it holds (the ledger's own ids, so they
  // survive the redraw) and its fold choice is re-applied below.
  const traceChoices=Array.from(transcript.querySelectorAll('wa-trace'))
    .map(node=>({key:traceChoiceKey(node),open:node.open,toggled:node._userToggled===true}))
    .filter(choice=>choice.key);
  const savedCountUser = Number(Array.from(transcript.querySelectorAll('wa-message[role="user"]')).at(-1)?.dataset.messageSeq) || null;
  const changedRun = savedSteps?.id && runStepId() && savedSteps.id !== runStepId();
  if (changedRun && savedSteps.active) {
    const first = rows.findIndex(row => row.role === "user" && Number(row.seq) === savedSteps.userSeq);
    let last = null;
    if (first >= 0) for (const row of rows.slice(first + 1)) {
      if (row.role === "user") break;
      last = row;
    }
    const step = savedSteps.active;
    step.state = last?.ok === 0 ? "failed" : last?.role === "assistant" && last.phase !== "commentary" && last.content &&
      !(last.tool_calls || []).length ? "completed" : "unfinished";
    const at = Number(last?.created_at) * 1000;
    step.ms = at >= step.started ? at - step.started : null;
    step.node.setStep(step.label, step.state, step.ms);
    savedSteps.active = null;
    savedSteps.settled = true;
  }
  const replayedBubbles = new Map();
  let replayUserSeq = null;
  // The request's own tool surface, read from the ledger instead of from a live `round` event: a
  // repaint draws the run's answer in the same shell the conversion used (a commentary row, a stored
  // call, or a stored result all mean the request carried tools), so the pass that repaints the ledger
  // cannot paint the answer with a second box.
  let replayRunTools = false;
  // A repaint is a view of durable rows, not a resumed event stream. In particular, an
  // assistant tool call without a result must never inherit a live timer from this page.
  stopToolTicker();
  clearStatus();
  trace = null;
  lastTool = null;
  transcript.replaceChildren();
  runBubble = null;
  streamBody = null;
  streamText = "";
  reasoningBlock = null;
  reasoningRound = "";
  streamedCommentaryBlock = null;
  streamedCommentaryText = "";
  phasePendingText = new Map();
  // The turn counter is rebuilt from THIS transcript's rows, so it is reset with the rest of the
  // render state rather than accumulated across conversations. The run in flight is not in the rows
  // yet on every repaint (its counts arrive later), so its id is carried over from the bubble the
  // repaint is about to replace: a reload mid-run must not lose the turn it is part of.
  const liveTurnRunId = runBubble?.dataset.runId || '';
  runStartedAt = 0;
  runCounts = null;
  turnRunIds = new Set();
  if (liveTurnRunId) noteTurnRunId(liveTurnRunId);
  replayMessageEndedAt = 0;
  replayRunLastMessage = null;
  renderedMessageIds = new Set();
  let rendered = 0;
  let failed = 0;
  let firstFailure = "";
  replayingMessages = true;
  for (const message of rows) {
    // Per message, so one malformed row cannot swallow the rest of the transcript. A repaint that
    // stops halfway is how "my own input is missing" becomes invisible: the rows before the throw
    // are drawn, the rows after it are not, and nothing says so.
    try {
      const steered=(message.trace||[]).find(item=>item.kind==='steering'&&item.state==='read'&&item.id===message.id);
      if(message.role==='user'&&steered) {
        renderSteering({...steered,text:message.content,seq:message.seq});
      } else if (message.role === "user") {
        finishReplayedRun();
        runCounts = null;
        flushDecision(true);
        runStartedAt = Number(message.created_at) > 0 ? Number(message.created_at) * 1000 : 0;
        replayMessageEndedAt = 0;
        replayRunLastMessage = null;
        const userBody=add("user", message.content || "");
        userBody.closest('wa-message').dataset.ledgerKey=String(message.id || message.seq);
        userBody.closest('wa-message').dataset.messageSeq=String(message.seq || "");
        replayUserSeq = Number(message.seq) || null;
        replayRunTools = false;
        for (const item of message.trace || []) if (item.kind === 'run_counts') applyRunCounts(item);
      } else if (message.role === "summary") {
        for (const item of message.trace || []) {
          if (item.kind === 'run_counts') applyRunCounts(item);
          // The idle /compact route and a reload both arrive as this stored row: draw the same topic
          // the live `compact` event drew, from the trace, with the row's own clock. A row between
          // runs has no bubble to belong to, so it is a standalone notice rather than a turn.
          else if (item.kind === 'compact') renderCompaction({...item, created_at: message.created_at}, runBubble?.body || transcript);
        }
      } else if (message.role === "retry") {
        const event=JSON.parse(message.content || '{}');
        if(event.type!=='retry')throw Error('invalid retry ledger row');
        if(options.active && event.state==='reconnecting' && Number(message.created_at)>0)
          event.wait_ms=Math.max(0,Number(event.wait_ms)-Math.max(0,Date.now()-Number(message.created_at)*1000));
        handleEvent(event);
        if(!options.active)for(const retry of runBubble?.querySelectorAll('wa-retry') || [])retry.freeze();
        replayRunLastMessage=message;
        if(Number(message.created_at)>0)replayMessageEndedAt=Number(message.created_at)*1000;
        if(runBubble&&!runBubble.dataset.ledgerKey)runBubble.dataset.ledgerKey=String(message.id || message.seq);
      } else if (message.role === "assistant") {
        for (const item of message.trace || []) if (item.kind === 'run_counts') applyRunCounts(item);
        if ((message.tool_calls || []).length || message.phase === "commentary") replayRunTools = true;
        replayRunLastMessage = message;
        if (Number(message.created_at) > 0) replayMessageEndedAt = Number(message.created_at) * 1000;
        for(const span of message.trace || []) if(span.kind==='delegation' && span.ok===true && span.receipt?.subagent_id)
          handleEvent({type:'delegated',task:span.receipt});
        // The stored message carries its changes summary and its id, and both are needed: the summary is
        // the topic, and the id is what the undo route is asked about. Dropping them here is why a
        // reloaded transcript showed no diff topics at all - the live path had them, the repaint did
        // not, and a window that has been reloaded is a repaint.
        // The stored row keeps the thinking apart from the answer; replay it through the same
        // path the live stream used, so a reloaded transcript shows it too.
        if (message.reasoning) {
          handleEvent({ type: "reasoning", text: message.reasoning, chars: message.reasoning.length });
          if (reasoningBlock && message.id) reasoningBlock.dataset.messageId = message.id;
        }
        if (message.phase === "commentary") {
          // A commentary row that also carries tool calls is a decision step's prelude (the
          // ordinary provider path records the prose and the calls it explains on one row). It
          // replays through the same live event, so a repaint folds it into the run topic exactly
          // as the live run did. A commentary row with no calls is a subscription progress update
          // and keeps its own path.
          if ((message.tool_calls || []).length) {
            handleEvent({ type: "step_phase", phase: "commentary", text: message.content, message_id: message.id });
          } else {
            handleEvent({ type: "commentary", text: message.content, message_id: message.id });
          }
        } else if (message.content) {
          handleEvent({ type: "reply", text: message.content, changes: message.changes, message_id: message.id,
            tools: replayRunTools ? 1 : 0 });
        }
        const calls = message.tool_calls || [];
        if (calls.length) {
          handleEvent({ type: "round", n: 1 });
          for (const raw of calls) {
            // A stored call keeps the provider's shape: name and arguments nested, and the arguments
            // still the JSON string the model produced.
            const fn = raw.function || raw;
            let args = fn.arguments;
            if (typeof args === "string") { try { args = JSON.parse(args); } catch (error) { args = {}; } }
            handleEvent({ type: "tool", call_id: raw.id, name: fn.name, arguments: args || {} });
          }
        }
        if(runBubble && !runBubble.dataset.ledgerKey)runBubble.dataset.ledgerKey=String(message.id || message.seq);
        for(const [index,segment] of Array.from(runBubble?.querySelectorAll('wa-run,wa-trace,wa-retry,wa-reasoning,wa-commentary,.seg')||[]).entries())
          if(!segment.dataset.ledgerKey)segment.dataset.ledgerKey=String(message.id || message.seq)+':segment:'+index;
        if (message.id) renderedMessageIds.add(String(message.id));
      } else if (message.role === "tool") {
        for (const item of message.trace || []) if (item.kind === 'run_counts') applyRunCounts(item);
        replayRunTools = true;
        replayRunLastMessage = message;
        if (Number(message.created_at) > 0) replayMessageEndedAt = Number(message.created_at) * 1000;
        // The stored row carries the ledger's own verdict (`ok`), and a repaint that dropped it drew a
        // failed call as a successful one: the payload of a failure has no exit code to read, so
        // without this the line comes back green.
        handleEvent({ type: "tool_result", name: message.tool_name,
          failed: message.ok === 0 ? true : undefined, result: { content: message.content } });
      }
      rendered += 1;
      if (replayUserSeq && runBubble) replayedBubbles.set(replayUserSeq, runBubble);
    } catch (error) {
      failed += 1;
      if (!firstFailure) {
        firstFailure = `${message.role} seq ${message.seq}: ${error}`;
        console.error("repaint failed", message.role, message.seq, error);
      }
    }
  }
  // A host with no event stream of its own can hand over the call the node reports as in flight (a
  // child pane reads the ledger, so this is the only way it can show the step its child is on). The
  // window's own conversation gets the same line from its `tool` event, so the rule stays here, in the
  // one renderer, instead of becoming a second one that draws the same thing differently.
  const liveCall = options.liveTool;
  let livePending = false;
  if (options.active && liveCall && liveCall.call_id &&
      !rows.some((row) => row.role === "tool" && row.tool_call_id === liveCall.call_id)) {
    handleEvent({ type: "tool", call_id: liveCall.call_id, name: liveCall.name,
      arguments: liveCall.arguments || {}, timeout_ms: liveCall.timeout_ms });
    livePending = !!trace?.hasPendingCall(liveCall.call_id);
  }
  // A repaint is a view of durable rows, and this page holds no stream for the run it draws:
  // a tool call with no recorded result is history, not work this page can watch. Keeping its
  // line pending and starting a ticker invented a clock for a call nobody was timing, and the
  // reader could not tell it from a live one. Every replayed decision closes as unrecorded.
  // Replay has no `done` event. Close each historical run at its next user boundary, then use
  // the ledger's current state for the final run. An active run remains open until it settles.
  for(const fact of options.steering||[])if(fact.state!=='read'||!transcript.querySelector('wa-steering[data-steering-id="'+CSS.escape(fact.id)+'"]'))renderSteering(fact);
  finishReplayedRun(true, options);
  // A repaint holds no stream for the run it draws, so a call with no recorded result is history: it
  // is closed as unrecorded rather than left with a clock nobody is timing. The exception is the call
  // the *node* reports as in flight and the host handed over - that is a measurement, and a child
  // pane watching its child work is the one reader for whom the run has not stopped.
  if (trace && !livePending) finishTrace();
  replayingMessages = false;
  // A repaint during a live run is not finished history. Keep its last bubble as the target for
  // the reconnecting event tail; otherwise the in-progress notice and eventual answer split into
  // separate assistant bubbles. An idle repaint still closes the historical bubble so the next
  // user turn starts cleanly.
  if (options.active) {
    if (!runBubble) currentBubble();
    if (replayUserSeq) replayedBubbles.set(replayUserSeq, runBubble);
  } else runBubble = null;
  const savedBubble = savedSteps?.userSeq && replayedBubbles.get(savedSteps.userSeq);
  if (savedBubble) {
    runStepState = changedRun && options.active ? null : savedSteps;
    if (!options.active && savedSteps.active) {
      const step = savedSteps.active;
      step.state = options.state === "answered" ? "completed" : options.state === "failed" ? "failed" : "unfinished";
      const at = Number(options.stateAt);
      step.ms = at > 0 ? Math.max(0, at * 1000 - step.started) : null;
      step.node.setStep(step.label, step.state, step.ms);
      savedSteps.active = null;
      savedSteps.settled = true;
    }
    restoreRunSteps(savedSteps, savedBubble);
  } else runStepState = null;
  if (options.active && observedRun?.session === chatSession) ensureObservedRunStep(observedRun);
  if (options.active && savedCounts && !changedRun && savedCountUser === replayUserSeq) {applyRunCounts(savedCounts);updateRunElapsed();}
  if(options.active&&runCounts?.summary_step?.state==='running')renderSummaryStep(runCounts.summary_step);
  if(!options.active)for(const topic of transcript.querySelectorAll('wa-summary'))topic.freeze();
  if(options.active&&!changedRun&&savedCountUser===replayUserSeq)for(const item of savedSteering) {
    const existing=runBubble?.querySelector('wa-steering[data-steering-id="'+CSS.escape(item.fact.id)+'"]');
    if(!existing){currentBubble().body.append(item.node);keepStatusLast();}
  }
  for(const node of transcript.querySelectorAll('wa-summary,wa-steering,wa-compaction')) {
    const choice=topicChoices.find(old=>old.id===(node.dataset.summaryId||node.dataset.steeringId||node.dataset.compactionKey));if(choice)node.open=choice.open;
  }
  for(const node of transcript.querySelectorAll('wa-commentary')) {
    const choice=commentaryChoices.find(old=>old.id&&old.id===node.dataset.messageId || old.pending&&old.pending===node.dataset.pendingId || !old.id&&!node.dataset.messageId&&old.text===node.body.textContent);
    if(choice)node.open=choice.open;
  }
  for(const node of transcript.querySelectorAll('wa-trace')) {
    const choice=traceChoices.find(old=>old.key===traceChoiceKey(node));
    if(!choice)continue;
    node.open=choice.open;
    // Only a choice the READER made is remembered as one, so a later fold still folds a topic they never
    // touched - and never folds one they did.
    if(choice.toggled)node._userToggled=true;
  }
  const redrawnAnswer = priorAnchoredAnswer
    ? Array.from(transcript.querySelectorAll('.seg.final-answer')).pop() : null;
  if (redrawnAnswer) {
    // Same reading position, new nodes: the anchor moves to the answer this repaint drew.
    redrawnAnswer.dataset.answerAnchor = 'top';
    answerAnchors.set(transcript, redrawnAnswer);
    smoothAnswerStart(transcript, redrawnAnswer);
    syncJump(transcript);
  } else pin(true);
  if (failed) {
    add("assistant", `repaint: ${rendered} of ${rows.length} messages drawn, ${failed} failed — first: ${firstFailure}`);
  }
  // The rows just drawn are the only place a settlement wake appears. Anything thrown here is the
  // notification's problem, never the transcript's: a toast that fails must not cost the reader a reply.
  // A child's transcript is not this window's conversation, so a paint of one asks not to notify: the
  // wake belongs to the thread that delegated the child, and a pane repainted on a poll would raise
  // the same settlement again on every poll.
  if (options.notify !== false) {
    try {
      announceSettlements(rows);
    } catch (error) {
      console.error("settlement notification failed", error);
    }
  }
  return { rendered, failed, firstFailure };
}

// Draw a child's conversation with the window's own renderer.
//
// The renderer is module-level because a window has one conversation; a child pane is a second
// container for the same ledger rows, so the target and the render state are saved, the rows are
// drawn, and both are put back. Nothing else about the path differs - the same handleEvent, the same
// `wa-message` bubble with a `steps` body, the same run topic, and the same
// `completed`/`unfinished`/`failed` footer - which is the point: a reader looking at a child and at
// this window's own chat is looking at one implementation, so a fix to either lands in both.
function captureRenderer() {
  return {transcript,runBubble,statusLine,statusLabel,statusCalls,statusElapsed,statusSpinner,statusTurns,runStepState,runCounts,turnRunIds,
    statusPhase,lastAssistantBody,runStatusTicker,toolTicker,streamBody,streamText,phasePendingText,trace,lastTool,
    reasoningBlock,reasoningText,reasoningRound,streamedCommentaryBlock,streamedCommentaryText,runStartedAt,replayingMessages,
    replayMessageEndedAt,replayRunLastMessage,renderedMessageIds,rendererTask};
}
function restoreRenderer(value) {
  ({transcript,runBubble,statusLine,statusLabel,statusCalls,statusElapsed,statusSpinner,statusTurns,runStepState,runCounts,turnRunIds,
    statusPhase,lastAssistantBody,runStatusTicker,toolTicker,streamBody,streamText,phasePendingText,trace,lastTool,
    reasoningBlock,reasoningText,reasoningRound,streamedCommentaryBlock,streamedCommentaryText,runStartedAt,replayingMessages,
    replayMessageEndedAt,replayRunLastMessage,renderedMessageIds,rendererTask}=value);
}
function childRenderKey(task) {return [activeNode,session,task?.session_id,task?.attempt_id||task?.subagent_id].join('|');}
function withChildRenderer(container,task,render) {
  const parent=captureRenderer(),retained=childRenderStates.get(container);
  if(retained?.key===childRenderKey(task))restoreRenderer(retained.renderer);
  else {
    transcript=container;runBubble=null;runStepState=null;runCounts=null;turnRunIds=new Set();
    statusLine=null;statusLabel=null;statusPhase=null;statusCalls=null;statusElapsed=null;statusSpinner=null;statusTurns=null;runStatusTicker=null;toolTicker=null;
    trace=null;lastTool=null;lastAssistantBody=null;streamBody=null;streamText='';phasePendingText=new Map();
    reasoningBlock=null;reasoningText='';reasoningRound='';streamedCommentaryBlock=null;streamedCommentaryText='';runStartedAt=0;
    replayingMessages=false;replayMessageEndedAt=0;replayRunLastMessage=null;renderedMessageIds=new Set();
  }
  rendererTask=task;
  try {return render();}
  finally {
    stopToolTicker();if(runStatusTicker)clearInterval(runStatusTicker);runStatusTicker=null;
    childRenderStates.set(container,{key:childRenderKey(task),journal:container._renderJournal,renderer:captureRenderer()});restoreRenderer(parent);
  }
}
function renderChildProgress(task) {
  if(!turnIsActive()||!runBubble)return;
  if(!runStartedAt&&Number(task?.started_at)>0)runStartedAt=Number(task.started_at)*1000;
  const preview=task.preview || {},live=preview.tool;
  if(!runStepState?.active || runStepState.active.fallback&&runStepState.active.preview!==preview.status) {
    const note=live?'tools':preview.status || 'working';
    showRunStep(live?'tool:'+live.call_id:note,live?'Executing tools':note==='model'?'Reasoning':note==='queued'?'Queued':'Working');
    if(runStepState?.active){runStepState.active.fallback=true;runStepState.active.preview=preview.status;}
  }
  if(live?.started_at&&trace?.pending)trace.setAge(Date.now()/1000-live.started_at,live.timeout_ms?Math.round(live.timeout_ms/1000):undefined);
  if(!statusLine)setStatus('');updateRunElapsed();
}
function paintChildTranscript(container, rows, options = {}) {
  if(!container)return null;
  const task=options.task||container.closest('wa-agent-session')?.task||
    {session_id:container.dataset.session||'child',subagent_id:'child',state:options.active?'running':'completed',settled:!options.active};
  return withChildRenderer(container,task,()=>{
    const choices=Array.from(container.querySelectorAll('wa-commentary')).map(node=>({id:node.dataset.messageId,pending:node.dataset.pendingId,open:node.open}));
    const prior=runStepState?.active,oldJournal=childRenderStates.get(container)?.journal;
    const journal=JSON.stringify([options.identity,options.raw||options.events]);
    setTranscriptDebug(container,options.mode);
    const result=repaintMessages(rows||[],{...options,notify:false});
    // Phase clocks belong to observation/event time, never repeated repaint time.
    renderJournalEvents(options.events||[],options.raw,options.identity);
    if(task?.settled) {
      const state=childRunState(task);finishRunStatus(state==='failed'?'failed':state==='answered'?'completed':'unfinished');
      markPendingTextIncomplete();markStreamedCommentaryIncomplete();flushDecision(true);
    } else renderChildProgress(task||{});
    if(oldJournal===journal&&prior&&runStepState?.active&&prior.key===runStepState.active.key)runStepState.active.started=prior.started;
    for(const choice of choices) {
      const node=Array.from(container.querySelectorAll('wa-commentary')).find(node=>choice.id&&node.dataset.messageId===choice.id||choice.pending&&node.dataset.pendingId===choice.pending);
      if(node)node.open=choice.open;
    }
    updateRunElapsed();
    if(rendererTask)updateChildContextReadouts();
    container._renderJournal=journal;
    return result;
  });
}
document.addEventListener('chat-render-tick',event=>{
  const pane=event.detail.pane;
  if(!pane?.isConnected)return;
  withChildRenderer(pane.transcript,pane.task,()=>{
    if(pane.task?.settled&&statusLine) {
      const state=childRunState(pane.task);finishRunStatus(state==='failed'?'failed':state==='answered'?'completed':'unfinished');
      flushDecision(true);
    } else renderChildProgress(pane.task);
    updateRunElapsed();
  });
  if(pendingReload&&!activeChatView()){pendingReload=false;reload();}
});

// The newest session for this user is the one that just ran, which is how the window finds out
// which conversation it is in: the chat route does not return the id it used. Once known the id is
// remembered, so the next respawn comes back to exactly this thread.
// The newest session for this user is the one that just ran, which is how the window finds out
// which conversation it is in the *first* time: the chat route does not return the id it used. Once
// known the id is remembered, and everything below prefers it - guessing "newest" on every load is
// how a window ends up showing somebody else's thread, which is exactly what happened: the newest
// session was another agent's, so the reader's own conversation looked like it had lost their input.
async function learnSession() {
  // Discovery begun by an older view/send must not select a different thread
  // after the person navigates or starts a new intent. Known threads are sovereign.
  if (chatSession) return chatSession;
  const node = activeNode, account = session, epoch = conversationEpoch, submission = submissionEpoch;
  try {
    const payload = await (await apiFetch("sessions", { headers: apiHeaders() })).json();
    if (chatSession || node !== activeNode || account !== session || epoch !== conversationEpoch || submission !== submissionEpoch) return;
    const mine = (payload.sessions || []).filter((s) => !me.user || !s.user_id || s.user_id === me.user.id);
    if (mine.length) rememberSession(mine[0].id);
  } catch (error) { /* unreachable: the next run tries again */ }
}

// /sessions flattens state onto each row; /session returns the full state object.
// Treat those as two documented shapes, not as interchangeable strings.
function sessionOutcome(full) {
  const value = full && full.state;
  const outcome = value && typeof value === 'object'
    ? {name:value.state || '',detail:value.detail || ''}
    : {name:typeof value === 'string' ? value : '',detail:full?.state_detail || ''};
  if (outcome.name === 'failed' && (!outcome.detail || /inspect (its error|its transcript)/i.test(outcome.detail))) {
    const row = full?.messages?.at(-1);
    // Older nodes expose only generic state prose. The last failed assistant's
    // own trace is original evidence, not a guess from preceding tool failures.
    if (row?.role === 'assistant' && (row.ok === 0 || row.ok === false)) {
      const failure = (Array.isArray(row.trace) ? row.trace : []).slice().reverse().find(span =>
        span && (span.ok === false || span.ok === 0) && typeof span.error === 'string' && span.error);
      if (failure) outcome.detail = failure.error.length <= 1200 ? failure.error
        : failure.error.slice(0,1200) + ' (excerpt; full error in transcript)';
    }
  }
  return outcome;
}

// A recorded tool result is safe to continue from only when every call in its
// batch has a matching result. A result with an unknown call id needs inspection.
function completeToolBatch(rows) {
  const last = rows[rows.length - 1];
  if (last?.role !== "tool") return false;
  for (let i = rows.length - 2; i >= 0; i -= 1) {
    const row = rows[i];
    if (row.role === "user") return false;
    if (row.role !== "assistant" || !Array.isArray(row.tool_calls) || !row.tool_calls.length) continue;
    const results = new Set(rows.slice(i + 1).filter((item) => item.role === "tool")
      .map((item) => item.tool_call_id));
    return row.tool_calls.every((call) => call?.id && results.has(call.id));
  }
  return false;
}

const autoResumedTails = new Set();

let restoringSession = null;
let transcriptReady = false;
let transcriptRetryAt = 0;
let transcriptFailures = 0;
let transcriptFailure = "";
// A restore is a bounded attempt, not a promise anyone may await forever. A node restart can
// leave one request chain unsettled even though /version answers again; handing that same
// promise to every watch retry is how the transcript stayed frozen until a manual reload.
// An attempt is abandoned by its deadline, by a watch retry that waited behind it without
// progress, or by node recovery. The saved view and the epoch guards are unchanged.
const RESTORE_ATTEMPT_DEADLINE_MS = 30000;
const RESTORE_STALL_MS = 12000;
function abandonRestoreSession(pending, reason) {
  if (!pending || pending.abandoned) return false;
  pending.abandoned = true;
  pending.abandonedReason = reason;
  // Abort the reads where the browser honours it; the generation check is still the
  // authority, so a request that ignores the signal cannot paint after the view moved.
  try { pending.controller?.abort(new DOMException("restore abandoned: " + reason, "AbortError")); } catch (error) { /* best effort */ }
  if (restoringSession === pending) restoringSession = null;
  return true;
}
function restoreAttemptStale(pending, force) {
  if (!pending || pending.abandoned) return true;
  if (force) return true; // /version recovery: reads from before the restart are suspect.
  if (Date.now() - pending.startedAt >= RESTORE_ATTEMPT_DEADLINE_MS) return true;
  // One watch retry may legitimately join a slow read. A later retry that has seen no
  // progress for RESTORE_STALL_MS is looking at a wedged chain, not a slow transcript.
  return pending.retryWaits >= 1 && Date.now() - pending.progressAt >= RESTORE_STALL_MS;
}
// Keep the per-read deadline apiFetch applies to ordinary reads even though the attempt
// supplies an abort signal: the attempt signal is for abandonment, not the only bound.
function restoreReadSignal(attempt) {
  if (!attempt) return undefined;
  const signal = attempt.controller.signal;
  if (typeof AbortSignal !== "undefined" && typeof AbortSignal.any === "function"
    && typeof AbortSignal.timeout === "function") {
    return AbortSignal.any([signal, AbortSignal.timeout(apiTimeout)]);
  }
  return signal;
}
function restoreSession(target = chatSession, retry = false, force = false) {
  const epoch = conversationEpoch;
  const node = activeNode;
  const submission = submissionEpoch;
  if (ownStreamActive()) return Promise.resolve(false);
  const pending = restoringSession;
  const same = pending && pending.target === target && pending.epoch === epoch
    && pending.node === node && pending.submission === submission;
  if (same && !restoreAttemptStale(pending, force)) {
    if (retry) pending.retryWaits += 1;
    return pending.promise;
  }
  if (same) abandonRestoreSession(pending, force ? "node recovery" : "stale attempt");
  if (retry && !force && Date.now() < transcriptRetryAt) return Promise.resolve(false);
  const attempt = { target, epoch, node, submission, startedAt: Date.now(), progressAt: Date.now(),
    retryWaits: 0, abandoned: false, controller: new AbortController(), promise: null, deadline: null };
  restoringSession = attempt;
  attempt.deadline = new Promise((resolve, reject) => {
    attempt.timer = setTimeout(() => {
      abandonRestoreSession(attempt, "deadline");
      reject(new DOMException("restore attempt deadline", "AbortError"));
    }, RESTORE_ATTEMPT_DEADLINE_MS);
  });
  attempt.promise = (async () => {
    try {
      return await Promise.race([restoreSessionOnce(target, epoch, node, attempt), attempt.deadline]);
    } catch (error) {
      return false; // the attempt owns its own notice; this only releases the caller
    } finally {
      clearTimeout(attempt.timer);
      if (restoringSession === attempt) restoringSession = null;
    }
  })();
  return attempt.promise;
}

async function restoreSessionOnce(target, epoch, node = activeNode, attempt = null) {
  const submission = submissionEpoch;
  if (ownStreamActive()) return false;
  let phase = "session discovery";
  const viewing = () => (!attempt || (!attempt.abandoned && restoringSession === attempt))
    && chatSession === target && conversationEpoch === epoch && activeNode === node
    && submissionEpoch === submission && !ownStreamActive();
  try {
    // A known thread is already enough to read its authorized ledger. Discovery
    // is only needed for a new window, never a prerequisite on every reconnect.
    const payload = target && blankSession !== target ? {sessions:[{id:target}]}
      : await (await apiFetch("sessions", { headers: apiHeaders(), signal: restoreReadSignal(attempt) })).json();
    if (attempt) attempt.progressAt = Date.now();
    const sessions = payload.sessions || [];
    if (payload.error) throw new Error(payload.error);
    if (!viewing()) return false;
    if (!sessions.length) { transcriptReady = true; return true; }
    const mine = sessions.filter((s) => !me.user || !s.user_id || s.user_id === me.user.id);
    let wanted = target ? sessions.find((s) => s.id === target) : (mine[0] || sessions[0]);
    // A client-chosen id has no ledger row until its first message is sent. It is still a deliberate
    // empty session: replacing it with the newest old row makes `/new` fail across a reload.
    if (target && !wanted && blankSession === target) {
      repaintMessages([]);
      showNewThreadNotice();
      transcriptReady = true;
      followedSeq = 0;
      return true;
    }
    if (!wanted) wanted = mine[0] || sessions[0];
    if (!wanted) { transcriptReady = true; return true; }
    if (!target || wanted.id !== target) {
      const originalTarget=target, originalEpoch=epoch;
      rememberSession(wanted.id);
      target = wanted.id;
      epoch = conversationEpoch;
      if (restoringSession?.target===originalTarget && restoringSession.epoch===originalEpoch && restoringSession.node===node) {
        restoringSession.target=target;
        restoringSession.epoch=epoch;
      }
    }
    if (blankSession === wanted.id) rememberBlankSession("");
    const route = "session?id=" + encodeURIComponent(wanted.id);
    phase = route;
    // Health is listener-owned; native lookup shares the transcript's read
    // capacity. Read history first so recovery cannot overload its own slot.
    let [full, health] = await Promise.all([
      apiFetch(route, { headers: apiHeaders(), signal: restoreReadSignal(attempt) }).then((response) => response.json()),
      nodeHealth(),
    ]);
    if (!viewing()) return false;
    if (attempt) attempt.progressAt = Date.now();
    // The remembered thread skips the session list (one read instead of two), so a thread the node has no
    // row for - chosen here and never sent, or removed on the node - arrives as `unknown_session`. It is
    // the same deliberate empty session as a blank one above, not a failure: retrying it forever left the
    // window on "connecting..." for good (release gate nativeChildBrowser, 04/11). The node creates the
    // row on its first message.
    if (full && full.error === "unknown_session" && target && wanted.id === target) {
      rememberBlankSession(target);
      repaintMessages([]);
      showNewThreadNotice();
      transcriptReady = true;
      followedSeq = 0;
      return true;
    }
    if (!full || full.error || !Array.isArray(full.messages)) {
      throw new Error(full?.error || "invalid session response");
    }
    phase = "native session lookup";
    const child = await nativeSessionTask(wanted.id, restoreReadSignal(attempt));
    if (!viewing()) return false;
    if (attempt) attempt.progressAt = Date.now();
    if (health) observedRun = activeRun(health, wanted.id);
    applyRunControls();
    phase = route;
    let outcome = sessionOutcome(full);
    // A reply can land between the transcript read and /health. When the node is idle,
    // reread once before declaring a run unfinished; otherwise a completed answer could
    // briefly be displayed as a lost tool call.
    if (outcome.name === "unfinished" && health && !activeRun(health, wanted.id)) {
      const latest = await (await apiFetch(route, { headers: apiHeaders(), signal: restoreReadSignal(attempt) })).json();
      if (!viewing()) return false;
      if (attempt) attempt.progressAt = Date.now();
      if (latest && !latest.error && Array.isArray(latest.messages)) {
        full = latest;
        outcome = sessionOutcome(full);
      }
    }
    orchestrationMode=full.orchestration || null;
    wakesFacts=full.wakes || null;
    try { updateChip(); } catch (error) { /* the next render paints it */ }
    setTranscriptDebug(messages, full.session?.mode);
    const loadedSeq = (full.messages || []).reduce((last, row) => Math.max(last, Number(row.seq) || 0), 0);
    if (full && Array.isArray(full.messages) && full.messages.length) {
      repaintMessages(full.messages, { state: outcome.name, stateAt: full.state?.at,
        active: !!activeRun(health, wanted.id),steering:full.steering });
    } else {
      repaintMessages([]);
    }
    const state = full.state;
    const autoResumeSeq = state && typeof state === "object" && state.state === "unfinished"
      && state.role === "tool" && Array.isArray(state.pending) && state.pending.length === 0
      && Number.isInteger(Number(state.seq)) && completeToolBatch(full.messages)
      && !child && health && !runningSessions(health).has(wanted.id) && !busy
      ? Number(state.seq) : null;
    const unresolved = outcome.name === "failed" || outcome.name === "unfinished";
    if (unresolved) {
      const notice = document.createElement("div");
      notice.className = "unfinished-notice";
      if (outcome.name === "failed") {
        notice.textContent = "the last run failed before it answered - " +
          (outcome.detail || "the node recorded a failure") + ".";
      } else if (!health) {
        notice.textContent = "no result is recorded for the last message; the node is unavailable, so its outcome is unknown.";
      } else if (activeRun(health, wanted.id)) {
        notice.classList.add("active-run-notice");
        notice.textContent = "no result is recorded yet. A run is in progress on the node; this page will check again when it becomes idle.";
        sawTurnInFlight = true;
      } else {
        notice.textContent = autoResumeSeq !== null
          ? "this run stopped after a recorded tool result; resuming automatically."
          : "this message has no recorded answer - " +
            (outcome.detail || "the last step has no recorded result") +
            ". Its effects may have happened; check them before continuing.";
      }
      // Missing tool results still require inspection. A complete batch can resume
      // from its recorded tail; the node checks that exact sequence at admission.
      if (health && !runningSessions(health).has(wanted.id) && autoResumeSeq === null) {
        notice.append(nodeButton("continue", () => { notice.remove(); resumeSession(wanted.id); }));
      }
      if (notice.classList.contains("active-run-notice")) {
        chatShell.warning.setNotice('active',notice.textContent);
      } else messages.append(notice);
    }
    // Advance only through rows actually read. A list or checkpoint observed
    // later cannot prove its newer messages were included in this snapshot.
    followedSeq = loadedSeq;
    transcriptReady = true;
    transcriptFailures = 0;
    transcriptRetryAt = 0;
    chatShell.warning.setNotice('transcript','');
    if(outcome.name!=='unfinished'||!activeRun(health,wanted.id))chatShell.warning.setNotice('active','');
    transcriptFailure = "";
    if (autoResumeSeq !== null) {
      const key = node + ":" + wanted.id + ":" + autoResumeSeq;
      if (!autoResumedTails.has(key)) {
        autoResumedTails.add(key);
        void resumeSession(wanted.id, autoResumeSeq);
      }
    }
    return true;
  } catch (error) {
    if (!viewing()) return false;
    transcriptReady = false;
    transcriptFailures += 1;
    const delay = Math.min(30000, 500 * (2 ** Math.min(transcriptFailures - 1, 6)));
    transcriptRetryAt = Date.now() + delay;
    transcriptFailure = phase + ": " + String(error.message || error);
    chatShell.warning.setNotice('transcript',"transcript " + (followedSeq ? "refresh failed; saved view kept" : "not loaded") + " - retrying in " + Math.ceil(delay / 1000) + "s (" + transcriptFailure + ")");
    return false;
  }
}

function setBusy(value) {
  busy = value;
  // A run ending is what frees the node for everything the engine asked for while it ran.
  if (!value && document.body.classList.contains("engine")) reloadTopics();
  applyRunControls();
  if (value) startLiveness(); else stopLiveness();
}

function applyRunControls() {
  // A durable follower owns controls too, but it must not pretend to own the
  // original stream: `busy` still prevents repaint only for our own socket.
  const value = composerBusy();
  // Steering remains a backend/keyboard capability, not a visible control.
  sendButton.classList.toggle("busy", value);
  sendButton.title = value ? "Stop" : "Send";
  sendButton.setAttribute("aria-label", sendButton.title);
  // The shell owns the button; telling it keeps Enter and the send path in step with the run.
  chatShell.busy = value;
  applySettingsSovereignty();
  // Both a followed run and our own stream defer an update until ownership ends.
  if (!value && pendingReload && !activeChatView()) { pendingReload = false; reload(); }
}

// Turn sovereignty for the model controls: a switch is seen by the next run, never by the one
// in flight. The node pins provider/model/reasoning at run start (`provider.pin()`), so a change
// mid-run cannot reach the streaming turn - and a control that moves under it misreports what
// that turn actually used. Locked while a run streams, with the delay stated rather than silent.
function applySettingsSovereignty() {
  syncProviderEntryScope();
  const locked = composerBusy();
  providerSelect.disabled = locked;
  modelSelect.disabled = locked;
  reasoningSelect.disabled = locked || !(settings.reasoning || {}).supported || me.role !== "master";
  settingsNote.textContent = locked
    ? "a run is in flight \u2014 a change here applies at the next turn" : "";
}

// One exact-run observation, fed by watchTurn's existing health poll. No independent timer.
const CHAT_UNCERTAINTY_MS = 5000;
let lastRunStreamAt = 0;
let livenessSample = null;
let connectionFailures = 0;
let connectionFailedAt = null;
let livenessWarningKind = '';

function startLiveness() {
  stopLiveness();
  lastRunStreamAt = 0;
}
function stopLiveness() {
  livenessSample = null;
  connectionFailures = 0;
  connectionFailedAt = null;
  setLiveness(null);
}
function markRunStreamAlive() {
  lastRunStreamAt = Date.now();
  if (livenessWarningKind === 'connection') setLiveness(null);
}
function observeRunHealth(health) {
  applyUpgradeState(health);
  applySentinelQueue(health);
  const id = busy ? runKey(activeRunId) : runKey(observedRun);
  const scope = runStepScope() + ':' + (id || 'unidentified');
  if (livenessSample?.scope !== scope) {
    livenessSample = {scope, beat: null, staleAt: null};
    connectionFailures = 0; connectionFailedAt = null;
    setLiveness(null);
  }
  if (!composerBusy() || (runStepState?.settled && runStepState.id === id && runStepState.scope === runStepScope())) {
    stopLiveness(); return;
  }
  const now = Date.now();
  if (!health) {
    connectionFailures += 1;
    connectionFailedAt ??= now;
    const quietFor = now - Math.max(connectionFailedAt, lastRunStreamAt);
    if (connectionFailures >= 2 && quietFor >= CHAT_UNCERTAINTY_MS) {
      setLiveness({kind:'connection', working:false, seconds:Math.floor(quietFor/1000)});
    }
    return;
  }
  connectionFailures = 0; connectionFailedAt = null;
  if (livenessWarningKind === 'connection') setLiveness(null);
  if (!id) return; // An aggregate node beat never belongs to an unidentified run.
  const row = (health.run_ids || []).find(run => run.conversation === chatSession && runKey(run) === id);
  if (row && /^(completed|cancelled|failed)$/.test(row.state)) {stopLiveness();return;}
  if (row?.state === 'queued') {setLiveness({working:true,run_state:'queued'});return;}
  const thread = threadOfRun(health,id);
  if (!thread || thread.role === 'reads' || !Number.isFinite(thread.age_ms) || thread.age_ms < 0) {
    livenessSample.beat=null;livenessSample.staleAt=null;
    // Missing scoped evidence is not a foreign/aggregate stall and cannot sustain its alarm.
    if(livenessWarningKind==='worker')setLiveness(null);
    return;
  }
  const beat = now - thread.age_ms;
  const stalled = thread.age_ms >= CHAT_UNCERTAINTY_MS && livenessSample.beat !== null && beat <= livenessSample.beat + 500;
  if (stalled) livenessSample.staleAt ??= now;
  else {livenessSample.staleAt = null;setLiveness({working:true,run_state:'running'});}
  livenessSample.beat = beat;
  if (livenessSample.staleAt !== null && now - livenessSample.staleAt >= CHAT_UNCERTAINTY_MS) {
    setLiveness({kind:'worker',working:false,seconds:Math.floor(thread.age_ms/1000)});
  }
}
function setLiveness(info) {
  document.getElementById('liveness')?.remove(); // Retire the old transcript counter.
  if (info?.run_state === 'queued') {
    showRunStep('queued','Queued — waiting for the current turn');
    setStatus('Queued — waiting for the current turn');
  } else if (info?.run_state === 'running' && runStepState?.active?.key === 'queued') {
    showRunStep('working','Starting turn');setStatus('Starting turn');
  }
  const warning = chatShell.warning;
  if (!info || info.working) {warning.message='';livenessWarningKind='';return;}
  livenessWarningKind = info.kind || 'worker';
  const seconds = Math.max(0, Math.floor(info.seconds ?? (info.stalled || 0)/1000));
  warning.message = livenessWarningKind === 'connection'
    ? 'Connection uncertain for '+seconds+'s; this chat may be out of sync. Outcome not yet confirmed.'
    : 'Execution worker may be unresponsive; its heartbeat has not refreshed for '+seconds+'s. Outcome not yet confirmed.';
}

// Canonical decimal identity. Never stringify a rounded legacy JSON number.
function runKey(value) {
  const raw=value && typeof value==='object' ? (value.run_key ?? value.run_id) : value;
  if(typeof raw==='number')return Number.isSafeInteger(raw)&&raw>0 ? String(raw) : null;
  if(typeof raw!=='string'||! /^[1-9][0-9]*$/.test(raw))return null;
  return BigInt(raw)<=9223372036854775807n ? raw : null;
}
function identifySubmittedRun(health) {
  if (activeRunId !== null || !submittedRunIds || !chatSession) return;
  const candidates = (health?.run_ids || [])
    .filter((run) => run.conversation === chatSession && runKey(run)!==null && !submittedRunIds.has(runKey(run)))
    .sort((a, b) => BigInt(runKey(a))<BigInt(runKey(b)) ? -1 : 1);
  if (candidates.length) activeRunId = runKey(candidates[candidates.length - 1]);
}

// The inlining rule for text attachments is the shell's (§11), shared with the child panes.
function composedText(text) {
  return chatShell.composedText(text);
}

// Images go out as a JSON body: {text, images:[{name, mime, data}]}.
// The server accepts plain text too, so this only changes when pictures are
// actually attached. `data` is a full data URL; the server strips the envelope.
function composedBody(text, options = {}) {
  const images = options.resumeSeq === undefined ? attachments.filter((file) => file.kind === "image") : [];
  // The thread this run belongs to, named in the body.
  //
  // It used to be sent as `X-WA-Session`, which is the *account* header: a thread id in that field
  // resolved to no user at all and fell back to master, so the window's choice was never read and
  // every window shared one ever-growing thread. The node parses this body itself, which is why
  // naming a thread needed no HTTP route and no Rust change.
  //
  // Deliberately not gated on the role the page believes it has: that value arrives from `/me` and
  // is `guest` until it does, so a guard here would silently send the first run after `/new` to the
  // thread the reader just left. Who may address a thread is decided once, by the node, which knows
  // the caller - and refuses a thread that is not theirs with `forbidden_thread`.
  const thread = options.session || chatSession;
  // UI sends are start-if-idle. The native admission lock closes the race with
  // a child-completion/background turn starting after this page's last poll.
  const payload = { text: options.resumeSeq === undefined ? composedText(text) : text, if_idle: true };
  // A PERSON IS AT THE KEYBOARD (22/11, the deploy wait): the node starts no new turn while a build waits for
  // it or installs - except the operator's own - and this is how a window says which one this is. It is a
  // scheduling hint, not an identity: the node decides what a caller may do from the credential. An automatic
  // client posting to /chat simply leaves it out and is refused for the wait.
  payload.operator = true;
  if (images.length) payload.images = images.map((file) => ({ name: file.name, mime: file.mime, data: file.data }));
  if (thread) payload.thread = thread;
  if (options.resumeSeq !== undefined) payload.resume_seq = options.resumeSeq;
  return { contentType: "application/json", body: JSON.stringify(payload) };
}

// A lost connection is not a failed run. When the node dies mid-stream the
// browser throws a TypeError, and printing it raw - "error: TypeError: network
// error" - tells the reader nothing: not what broke, not what to do, and not
// that the work is recoverable. It is: the run is recorded as unfinished.
function isConnectionLoss(error) {
  return error instanceof TypeError;
}

function connectionMessage() {
  // An install stops the node on purpose. Reporting that as a lost node was the misdiagnosis that made a
  // deliberate restart look like a crash; while the install's own record says "upgrading", say so.
  if (upgradeState) {
    return "the node is restarting to install " + (upgradeState.to || "a new build") +
      " (phase " + (upgradeState.phase || "waiting") + "). This run is recorded as unfinished, and" +
      " `wa resume --list` will offer to continue it once the node answers again.";
  }
  return "lost the local node mid-run (nothing is serving " + location.origin + ")." +
    " Start it with `wa ui` - this run is recorded as unfinished, and" +
    " `wa resume --list` will offer to continue it.";
}

// The sentinel queue is a fact about the supervisor, not about the current run, so it is rendered from the
// same /health poll even while this window is idle. Rows carry verb, state, the step reached and the detail
// the verb returned; failure is red, held amber, running blue. Text is set with textContent: a request
// reason is operator text, never markup.
function applySentinelQueue(health) {
  const box = document.getElementById('sentinel-queue');
  if (!box) return;
  const queue = health && health.sentinel;
  const rows = queue && Array.isArray(queue.requests) ? queue.requests : [];
  // The overlay is for work that is still happening. A completed or failed request is evidence in
  // `wa-sentinel status` and `/health`, but it must not sit in front of the chat after the queue is ready.
  // A detached deploy is recorded by the sentinel as state=done/phase=spawned: the sentinel has
  // finished spawning it, but the deploy itself is still installing. Do not treat that receipt as
  // "idle" while /health.upgrading says an install is queued/running; otherwise the queue screen
  // disappears exactly while the deploy is doing work.
  const upgrade = health && health.upgrading;
  const deploying = upgrade && !['done', 'failed', 'idle', ''].includes(String(upgrade.state || ''));
  const active = rows.filter(row => {
    if (['queued', 'waiting', 'running'].includes(String(row.state || ''))) return true;
    if (String(row.verb || '') === 'deploy' && String(row.phase || '') === 'spawned') {
      return deploying || Number(row.age_seconds || 0) < 120;
    }
    return false;
  });
  if (!active.length) { box.hidden = true; box.replaceChildren(); return; }
  const head = document.createElement('div');
  head.className = 'sentinel-queue-head';
  const title = document.createElement('b');
  title.textContent = 'sentinel queue';
  const counts = document.createElement('span');
  counts.textContent = [
    active.length + ' active',
    queue.stale ? 'watcher not reporting' : '',
  ].filter(Boolean).join(' · ');
  head.append(title, counts);
  const list = document.createElement('ul');
  list.className = 'sentinel-queue-items';
  for (const row of active) {
    const item = document.createElement('li');
    item.dataset.state = String(row.state || '');
    const verb = document.createElement('span');
    verb.className = 'sq-verb';
    verb.textContent = row.verb || '?';
    const state = document.createElement('span');
    state.className = 'sq-state';
    state.textContent = [row.position ? '#' + row.position : '', row.state || ''].filter(Boolean).join(' ');
    const detail = document.createElement('span');
    detail.className = 'sq-detail';
    detail.textContent = [row.phase, row.detail || row.reason || ''].filter(Boolean).join(': ');
    item.title = [row.id, row.reason].filter(Boolean).join(' — ');
    item.append(verb, state, detail);
    list.append(item);
  }
  box.dataset.stale = queue.stale ? '1' : '0';
  box.replaceChildren(head, list);
  box.hidden = false;
}

// The install is observable while it happens. /health publishes the phase record upgrade.sh writes, so the
// window draws progress and says "restarting" across the gap when nothing is serving - the bar stays up
// through the outage because a null health reading during a known install is the expected state, not a loss.
let upgradeState = null;
function applyUpgradeState(health) {
  const bar = document.getElementById('upgrade-bar');
  if (!bar) return;
  const up = health && health.upgrading;
  if (up && up.state === 'upgrading') {
    upgradeState = up;
  } else if (health) {
    // A real answer with no install in progress - done, failed or absent - ends the install
    // claim. A null health does NOT clear it: that is the expected gap while the node is down
    // for the install.
    upgradeState = null;
  }
  document.body.classList.toggle('upgrading', !!upgradeState);
  if (!upgradeState) {
    bar.hidden = true; bar.removeAttribute('data-phase');
    // The node answered, so a restart/offline claim is stale even if it was set while the bar
    // was up. Never leave the page saying the node is away while it is answering - and that is the same
    // edge that takes the `updating…` line off the session-status-content row (`clearNodeRestartStatus`).
    if (health) clearNodeRestartStatus();
    return;
  }
  const order = ['waiting', 'stopping', 'installing', 'verifying'];
  const at = Math.max(0, order.indexOf(upgradeState.phase));
  const pct = Math.min(92, 10 + at * 26);
  bar.hidden = false;
  bar.dataset.phase = upgradeState.phase || 'waiting';
  bar.style.setProperty('--upgrade-progress', pct + '%');
  const label = bar.querySelector('.upgrade-bar-label');
  if (label) {
    label.textContent = (health ? 'installing ' + (upgradeState.to || 'a new build') + ' · ' + (upgradeState.phase || 'waiting')
      : 'node restarting · ' + (upgradeState.phase || 'installing'));
  }
}

// The window should not sit there looking fine while its node is gone: after a
// lost connection it polls health and says so, then clears itself when the node
// answers again - no reload, no guessing.
let nodeWatch = null;
function nodeOffline(offline) {
  document.body.classList.toggle("node-offline", offline);
  if (offline && upgradeState) setStatus("the node is restarting to install " + (upgradeState.to || "a new build") + " - it will answer again shortly");
  else if (offline) setStatus("the local node is not answering - start it with `wa ui`");
  else clearNodeRestartStatus();
}
function watchNode() {
  if (nodeWatch) return;
  nodeOffline(true);
  nodeWatch = setInterval(async () => {
    try {
      const health = await nodeHealth(1000);
      if (health) {
        clearInterval(nodeWatch); nodeWatch = null;
        nodeOffline(false);
        // A health answer also proves any install record is finished or gone.
        applyUpgradeState(health);
        refreshMeta();
      }
    } catch (error) { /* still down */ }
  }, 3000);
}
// A node that answers /version again after an outage is a recovery edge: an install bar
// and a restart/offline claim are stale, and a transcript read pending across the restart
// may never settle. This is the one place that acts on that edge, so recovery never needs
// a reload and the watch loop keeps a single path.
function clearNodeRestartStatus() {
  document.body.classList.remove("node-offline");
  if (nodeWatch) { clearInterval(nodeWatch); nodeWatch = null; }
  // The node answers again, so the "updating…" line on the session-status-content row is over and the
  // standing notice (if any) goes back in its place. This is the one recovery edge - the offline claim,
  // the install bar and this row are cleared together, so none of them can outlive the answer.
  paintUpdating(false);
  const status = statusLine && String(statusLine.textContent || "");
  // The install/restart claim is stale once health answers, whether or not a run is live.
  if (status && /restart|offline|not answering|installing/i.test(status)) clearStatus();
}
async function recoverAfterNodeReturn(healthHint) {
  if (ownStreamActive()) return false;
  const health = healthHint === undefined ? await nodeHealth(0) : healthHint;
  if (health) {
    applyUpgradeState(health);
    clearNodeRestartStatus();
  }
  if (!openingView) {
    // A pending attempt from before the restart (or a transcript that never loaded) must get
    // a fresh bounded attempt; the old promise is abandoned instead of being reused.
    if (restoringSession || !transcriptReady) await restoreSession(chatSession, true, true);
    if (health && synced) void ensureMeta(true);
  }
  return !!health;
}
// A notice the page put up about this run, so it can take it down again. A span that stays after the
// thing it described has gone is not a record, it is litter - and it grows the transcript with every
// false alarm.
let streamNotice = null;

function clearStreamNotice() {
  if (streamNotice && streamNotice.isConnected) streamNotice.remove();
  streamNotice = null;
  // The restore's notice is the same claim in a different place: "this run did not finish". Once the
  // node says the thread is settled, the claim is stale and the span should go - the durable record is
  // the engine's sessions topic, which is where a reader looks for it.
  for (const notice of document.querySelectorAll(".unfinished-notice")) notice.remove();
  chatShell.warning.setNotice('active','');
}

function clearActiveRunNotice() {
  for (const notice of document.querySelectorAll(".active-run-notice")) notice.remove();
  chatShell.warning.setNotice('active','');
}

// What the node's own answer says about the run this window is watching.
//
// `view` is everything the page knows: the conversation it submitted to (`session`), the run id the node
// accepted for it (`runId`, from `run_ids` minus the pre-submit baseline `submitted`), and whether this
// window has already seen the run finish (`finished`).
//
// The verdicts are `running`, `busy-unknown`, `finished` and `over`, and only `over` is a claim that the run
// has ended - so only `over` may end the stream. The order matters: what this window watched finish wins,
// then what the node says about *this run*, and only then the node's aggregate word about being busy.
//
// This is the decision the owner's incident got wrong. `/health` answered `worker: "busy"` while the busy
// node-thread carried an identity this window could not match to its conversation, and the page announced
// "the node is no longer running this run (busy)" and aborted a healthy stream - printing the node's own
// word for *working* in the sentence that said the run was over. An answer this page cannot interpret is
// not evidence of death: the node was busy, so it was working on something, and the only thing the page
// knew for certain was that it could not tell whose work it was.
function runStanding(health, view = {}) {
  if (view.finished) return "finished";
  // A node-thread on this conversation, or one carrying the run id the node accepted for it: this run.
  const thread = activeRun(health, view.session);
  if (thread) return "running";
  const accepted = view.runId === null || view.runId === undefined ? null : view.runId;
  if (accepted !== null && threadOfRun(health, accepted, view.session)) return "running";
  const ids = Array.isArray(health?.run_ids) ? health.run_ids : null;
  if (ids) {
    // The run the node accepted for this conversation is the node's own record of it, and it outranks the
    // thread list: a thread is an implementation detail that a respawn or a re-queue may change.
    if (accepted !== null) {
      const mine = ids.find((run) => run && runKey(run)!==null && runKey(run)===runKey(accepted)
        && run.conversation === view.session);
      if (mine && /^(queued|running|not_started)$/.test(mine.state)) return "running";
      if (mine && /^(completed|cancelled|failed)$/.test(mine.state)) return "over";
    }
    // Not identified yet: a live run of this conversation that this window did not submit before is the
    // node's own answer that its newest run belongs here (`identifySubmittedRun` makes that exact match).
    const fresh = ids.filter((run) => run && run.conversation === view.session);
    if (fresh.some((run) => /^(queued|running|not_started)$/.test(String(run.state || "")))) return "running";
  }
  // The node says something is running that this window cannot name as its own run. "Busy but I cannot
  // identify it" is keep waiting - never "over". The node is not idle, so the run has not been observed
  // to end, and a page may not end a stream it cannot contradict.
  const worker = String(health?.worker || "");
  const isChatThread = (entry) => /^POST \/(?:node\/)?chat(?:\?|$)/.test(entry?.label || "");
  const chatWorking = (health?.node_threads || []).some(isChatThread) || isChatThread(health?.current);
  if (chatWorking || worker === "busy" || worker === "stalled") return "busy-unknown";
  return "busy-unknown";
}

// The node-thread carrying one run id, when the node names it there (`/health` puts `run_id` on both
// `current` and each `node_threads` entry). Absent on an older node, and then this is simply no evidence.
// Authenticated durable journal status, scoped by conversation. Numeric IDs beyond the safe
// integer range cannot be recovered from this server's numeric JSON contract; never guess them.
async function durableRunStanding(thread,runId) {
  if(runKey(runId)===null)return 'busy-unknown';
  try {
    const response=await apiFetch('runs',{method:'POST',headers:apiHeaders({'Content-Type':'application/json'}),body:JSON.stringify({action:'status',thread})});
    const payload=await response.json();
    if(!response.ok || payload.ok!==true || payload.conversation!==thread)return 'busy-unknown';
    const row=(payload.runs||[]).find(row=>runKey(row)!==null&&runKey(row)===runKey(runId));
    if(/^(completed|cancelled|failed)$/.test(row?.state))return 'over';
    if(/^(queued|running|not_started)$/.test(row?.state))return 'running';
  } catch(error) { /* observation unavailable; stream remains authoritative */ }
  return 'busy-unknown';
}

function threadOfRun(health, runId, session = chatSession) {
  const carries = (entry) => entry && entry.session === session
    && runKey(entry)!==null && runKey(entry)===runKey(runId);
  return (health?.node_threads || []).find(carries) || (carries(health?.current) ? health.current : null);
}

// A sibling never goes through /run. Resolve its current attempt, then use
// the same restricted continuation as the agent pane. A lost reply is not
// permission to submit a new turn: retain the key for this draft.
let siblingSubmission = null;
async function messageSibling(thread, text, viewing) {
  if (attachments.length) throw Error('Supervised chats accept text only.');
  const task = await nativeSessionTask(thread);
  if (!viewing()) return;
  if (!task || !task.parent_session_id) throw Error('Supervised task unavailable.');
  if (!task.settled) throw Error('Wait for the supervised task to finish before sending another turn.');
  const prior = siblingSubmission;
  if (!prior || prior.thread !== thread || prior.text !== text || prior.node !== activeNode || prior.account !== session) {
    siblingSubmission = {thread, text, node:activeNode, account:session, key:crypto.randomUUID(), id:task.subagent_id};
  }
  const pending = siblingSubmission;
  const receipt = await orchestratorRequest({action:'message', thread:task.parent_session_id,
    id:pending.id, text, idempotency_key:pending.key});
  if (receipt.session_id !== thread || !receipt.subagent_id) throw Error('Unconfirmed supervised session identity.');
  if (pending === siblingSubmission) siblingSubmission = null;
  return receipt;
}

async function send(text, options = {}) {
  // `/vault` is never a message: the key goes to the node's /vault/key, not to the model.
  if (isVaultLine(text)) { vaultFromComposer(text); return; }
  stopVoiceSpeech();
  voiceLastAnswer = "";
  let runThread = options.session || chatSession;
  let runEpoch = conversationEpoch;
  const runNode = activeNode, runAccount = session;
  liveGuidance?.close();
  const submission = ++submissionEpoch;
  const submittedDraftGeneration = draftGeneration;
  const submittedFiles = attachments.slice();
  const stillViewingRun = () => chatSession === runThread && conversationEpoch === runEpoch
    && activeNode === runNode && session === runAccount && submissionEpoch === submission;
  if (String(runThread).startsWith('sibling:')) {
    saveDraft();
    try {
      const receipt = await messageSibling(runThread, text, stillViewingRun);
      if (!receipt || !stillViewingRun()) return;
      if (draftGeneration === submittedDraftGeneration && input.value.trim() === text.trim()) {
        input.value = ''; draftUndo = []; draftRedo = []; autosize(); draftGeneration++;
        draftNow = snapshotDraft(); saveDraft();
      }
      setStatus('Supervised turn accepted.');
      await syncNativeSession(runThread,runEpoch,runNode);
    } catch (error) { if (stillViewingRun()) setStatus(error.message); }
    return;
  }
  // Seal previous view buffers before the new user boundary, never reuse its trace/text.
  markPendingTextIncomplete();markStreamedCommentaryIncomplete();flushDecision(true);clearStatus();
  activeRunId = null;
  submittedRunIds = null;
  // Keep the draft until native admission is confirmed. A busy refusal or lost
  // response must not erase the text/files the person is trying to deliver.
  saveDraft();
  setBusy(true);
  // Sending is an explicit request to see the answer: follow again, even if the
  // reader had scrolled up to read something.
  setFollow(true);
  pin(true);
  runBubble = null;   // the reply gets its own bubble
  runStepState = null;runCounts = null;
  runStartedAt = Date.now();
  const runController = new AbortController();
  controller = runController;
  streamBody = null;
  streamText = "";
  const names = options.resumeSeq === undefined ? attachments.map((file) => file.name).join(", ") : "";
  const attachedImages = options.resumeSeq === undefined ? attachments.filter((file) => file.kind === "image") : [];
  const userBody = add("user", text + (names ? `\n\nattached: ${names}` : ""));
  appendMessageImages(userBody, attachedImages);
  const outgoing = composedBody(text, options);
  const clearSubmittedDraft = () => {
    if (options.resumeSeq !== undefined || !stillViewingRun()) return;
    const unchanged = draftGeneration === submittedDraftGeneration;
    if (unchanged && input.value.trim() === text.trim()) {
      input.value = ''; draftUndo = []; draftRedo = []; autosize();
    }
    for (let i = attachments.length - 1; i >= 0; i--) {
      if (submittedFiles.includes(attachments[i])) attachments.splice(i, 1);
    }
    chatShell.renderAttachments(); draftGeneration++;
    draftNow = snapshotDraft(); saveDraft();
  };
  let watchdog = null;
  const userMessage = userBody.closest('wa-message');
  const handoffUnadmitted = async (health) => {
    if (!stillViewingRun()) return;
    // These are optimistic DOM nodes only: no native request was admitted.
    userMessage?.remove();
    if (runBubble) runBubble.remove();
    runBubble = null; runStepState = null; runCounts = null; streamBody = null; streamText = '';
    clearInterval(watchdog);
    if (controller === runController) { controller = null; checkWatchedRun = null; }
    activeRunId = null; submittedRunIds = null;
    observedRun = activeRun(health, runThread);
    setBusy(false);
    if (!observedRun) {
      chatShell.warning.setNotice('submission', 'The conversation was busy, but its current turn is not confirmed. Draft kept; no message was queued.');
      void watchTurn(); return;
    }
    runStartedAt = 0; sawTurnInFlight = true; currentBubble();
    ensureObservedRunStep({...observedRun, ms: observedRun.busy_ms ?? observedRun.ms}); applyRunControls();
    if (options.resumeSeq !== undefined) {
      chatShell.warning.setNotice('submission', 'This conversation is already running. Follow its active turn before continuing an interrupted request.');
    } else {
      await steerActiveRun(text, {files: submittedFiles, draftGeneration: submittedDraftGeneration});
    }
    void watchTurn();
  };
  showRunStep("submitting", "Sending message");
  setStatus("Sending message…");
  // /health is answered without waiting for a node-thread. Take the baseline before admitting this run
  // so later polls can tell its queued id from an older run in the same conversation.
  try {
    const before = await nodeHealth();
    if (stillViewingRun()) {
      submittedRunIds = new Set((before.run_ids || [])
        .filter((run) => run.conversation === runThread)
        .map(runKey).filter(key=>key!==null));
      if (activeRun(before, runThread)) { await handoffUnadmitted(before); return; }
    }
  } catch (error) {
    if (stillViewingRun()) submittedRunIds = new Set();
  }
  // Declared out here, not inside the `try` below: the `finally` clears it, and a `const` inside the try
  // is not in scope there. It was inside, so every run ended by throwing `watchdog is not defined` from
  // the first line of the `finally` - which meant `clearInterval`, `setBusy(false)`, `controller = null`
  // and the meta refresh never ran, and the window sat there looking like it was still working on a run
  // that had finished. The gate's bug hunt found it; the product would only have shown it as "stuck".
  // A scoped preflight may have outlived navigation. The original unsent draft
  // remains saved; do not steer or submit into the reader's newly selected view.
  if (!stillViewingRun()) {
    // A scope can change through metadata learning as well as explicit navigation.
    // Release only this unadmitted intent, never a newer stream's controller.
    if (controller === runController) { controller = null; checkWatchedRun = null; setBusy(false); }
    return;
  }
  let guidance = null;
  let sawDone = false;
  let unadmittedHandoff = false;
  let lostRun = false;  try {
    const headers = { "Content-Type": outgoing.contentType, "Accept": "text/event-stream" };
    // Which thread this run belongs to travels in the body (`composedBody`), not here: the header
    // this used to set is the *account* one, and a thread id in it resolved to no user and fell back
    // to master - so the window's choice was never read. `apiHeaders` supplies the account below.
    // Silence is not evidence of death.
    //
    // A tool that takes minutes - a build, a test suite, an install - produces no events at all, and
    // the node keeps beating throughout. A client that counts seconds therefore kills runs that are
    // working: this one aborted a healthy run mid-build, told the reader it was "recorded as
    // unfinished" when it was not, and the run then finished normally in the ledger. A false alarm
    // that also lies about the record is worse than no alarm.
    //
    // The node is the authority, and its accept thread answers /health without the interpreter, so it
    // can say whether the node-thread is alive while a run runs. Ask it, and act only on its answer.
    let lastEvent = Date.now();
    let asking = false;
    // Whether this run finished under its own steam. Without it the watchdog cannot tell a run that
    // ended from a run that died: both leave `current: null`, so a run that completed while the
    // watchdog was asking /health got reported as "no longer running this run ... recorded as
    // unfinished" - about a run whose answer was already on screen. The message said `(alive)`, which
    // was the tell.
    let turnFinished = false;
    // One check, callable without the timer: `watchdogTick` only decides *when* to ask, so the UI harness
    // can run an ask itself with a fixture answer instead of waiting half a minute of silence for the
    // interval to fire. The decision below is the part that was wrong in the live incident, so the decision
    // is the part that gets a seam.
    const watchdogCheck = async () => {
      if (turnFinished) { clearInterval(watchdog); return; }
      // The reader chose another conversation. The node still owns this run and the stream is still
      // drained below, but its watchdog and notices no longer belong to the visible thread.
      if (!stillViewingRun()) { clearInterval(watchdog); return; }
      asking = true;
      try {
        const health = await nodeHealth();
        if (!stillViewingRun()) return;
        if(!health)throw new Error('health unavailable');
        identifySubmittedRun(health);
        // Asked and answered while the run was ending: say nothing. The run finished; there is
        // nothing to report and nothing to continue.
        if (turnFinished) { clearInterval(watchdog); asking = false; return; }
        let standing = runStanding(health, { session: runThread, runId: activeRunId,
          submitted: submittedRunIds, finished: turnFinished });
        if (standing === 'busy-unknown' && runKey(activeRunId)!==null) {
          const durable=await durableRunStanding(runThread,activeRunId);
          if(turnFinished || !stillViewingRun()) return;
          if(durable==='over') standing='over';
          else if(durable==='running') standing='running';
        }
        if (standing === "running" || standing === "busy-unknown") {
          // Working, and quiet because the work is quiet. Keep waiting, and start counting again. For
          // `busy-unknown` the page says the one thing it actually knows, and keeps the stream: it cannot
          // tell whose work the node is busy with, and an answer it cannot interpret must not cost the
          // reader a run that is still running.
          lastEvent = Date.now();
          if (standing === "busy-unknown") {
            setStatus("the node is busy with a run I cannot identify; still listening");
          }
          asking = false;
          return;
        }
        // Not running any more, and the run did not finish: the run is genuinely over, and the page
        // should say so and stop pretending it is still listening.
        clearInterval(watchdog);
        streamNotice = add("assistant", "the node is no longer running this run (" + (health.worker || "no beat") +
          "). Checking the recorded result for recovery.");
        watchNode();
        lostRun = true;
        runController.abort();
      } catch (error) {
        // Unreachable: the node is gone, which is a different message and the one that fits.
        // A failed observation is not a failed stream. Its own read/error/done settles it.
        if (!turnFinished && stillViewingRun()) setStatus("run status unavailable; still listening");
        lastEvent = Date.now();
      }
      asking = false;
    };
    // Armed here, assigned to the outer `watchdog` so the `finally` can always clear it - including when
    // the fetch below throws before a single event arrives. `checkWatchedRun` is the same function for
    // anyone outside this closure that has to run one check (the UI harness does).
    checkWatchedRun = watchdogCheck;
    watchdog = setInterval(() => {
      if (asking || Date.now() - lastEvent < 30000) return;
      void watchdogCheck();
    }, 5000);
    if (openGuidance && me.user?.id && runThread && options.resumeSeq === undefined && me.role === 'master' &&
        (!runNode || runNode === 'local')) {
      const owner = me.user?.id;
      try {
        guidance = openGuidance(runThread, () => stillViewingRun() && controller === runController &&
          me.role === 'master' && me.user?.id === owner, runController.signal);
        if (guidance) {
          liveGuidance = guidance;
          headers["X-WA-Surface"] = guidance.client;
        }
      } catch { console.warn('Surface guidance unavailable; using chat'); }
    }
    const response = await fetch("chat", {
      method: "POST",
      headers: apiHeaders(headers),
      body: outgoing.body,
      signal: runController.signal,
    });
    if (response.ok === false) {
      const payload = await response.json().catch(() => ({}));
      if (response.status === 409 && payload.error === 'session_busy'
          && payload.not_started === true && payload.effect === 'none'
          && (!runThread || payload.thread === runThread)) {
        turnFinished = true;
        unadmittedHandoff = true;
        // A first request may not yet know its owned server-default thread. Adopt
        // only this authenticated no-effect reply, and rebase the same intent's
        // view fence before following it. Never adopt after navigation/account scope changes.
        if (!runThread && payload.thread && stillViewingRun()) {
          rememberSession(payload.thread); runThread = chatSession; runEpoch = conversationEpoch;
        }
        if (stillViewingRun()) await handoffUnadmitted(await nodeHealth());
      } else if (stillViewingRun()) {
        chatShell.warning.setNotice('submission', 'Message delivery not confirmed: ' + String(payload.error || ('HTTP ' + response.status)) + '. Draft kept; inspect the active turn before resending.');
        showRunStep('error', 'Message not confirmed');
      }
      return;
    }
    const responseType = response.headers?.get?.('content-type') || '';
    if (!response.body || (responseType && !responseType.includes('text/event-stream'))) {
      const payload = await response.json();
      if (payload.error) {
        chatShell.warning.setNotice('submission', 'Message delivery not confirmed: ' + String(payload.error) + '. Draft kept; inspect before resending.');
      } else {
        clearSubmittedDraft(); clearStatus(); add("assistant", payload.reply || "(no reply)");
        voiceLastAnswer = payload.reply || "";
        voiceRunSettled();
      }
    } else {
      clearSubmittedDraft();
      const reader = response.body.getReader();
      const decoder = new TextDecoder();
      let buffer = "";
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buffer += decoder.decode(value, { stream: true });
        const parts = buffer.split("\n\n");
        buffer = parts.pop();
        for (const part of parts) {
          if (part.startsWith(":wa-surface ")) {
            guidance?.receive(part);
            continue;
          }
          const line = part.split("\n").find((l) => l.startsWith("data: "));
          if (!line) continue;
          // Parsed once. A malformed event is skipped, but a *rendering* failure is reported: swallowing it
          // made a render bug look like a stream that silently skipped (the inline reporter forwards
          // console.error to the node).
          let event = null;
          try { event = JSON.parse(line.slice(6)); } catch (error) { event = null; }
          if (event) {
            try {
              if (stillViewingRun()) handleEvent(event);
            } catch (error) {
              console.error("rendering a run event failed:", event.type, error);
            }
            lastEvent = Date.now();
          }
          // A run that says it is done, or has answered, or has failed, is finished: whatever the
          // watchdog asks next, this run is not unfinished, and any notice it put up is stale.
          const kind = event && typeof event.type === "string" ? event.type : "";
          if (kind === "done") { sawDone = true; guidance?.close(); }
          if (kind === "done" || kind === "reply" || kind === "error") {
            turnFinished = true;
            if (stillViewingRun()) clearStreamNotice();
          }
        }
      }
    }
  } catch (error) {
    if (stillViewingRun()) {
      clearStatus();
      if (error.name === "AbortError") add("assistant", "stopped.");
      else if (isConnectionLoss(error)) { add("assistant", connectionMessage()); watchNode(); }
      else add("assistant", "error: " + error);
    }
  } finally {
    guidance?.close();
    if (liveGuidance === guidance) liveGuidance = null;
    clearInterval(watchdog);
    // This closure's run is over: the check goes with it, so nothing can run a check for a run that has
    // already settled. A later run arms its own.
    if (controller === runController) checkWatchedRun = null;
    if (stillViewingRun()) {
      setBusy(false);
      refreshMeta();
      notifyMetadataChange();
      // A dead stream can finish after the ledger follower already read its tail
      // while this page was busy. Re-read once after releasing the stream so the
      // recorded tool result can trigger recovery without a page reload.
      if (!unadmittedHandoff && !sawDone && (!runController.signal.aborted || lostRun)) void restoreSession(runThread);
    }
    if (controller === runController) controller = null;
    // Learn which thread this run went into, but only until we know one: after that the window
    // keeps the thread it is in, rather than following whatever happens to be newest.
    if (!chatSession) learnSession();
    if (stillViewingRun() && !native) input.focus();
  }
}

function formatTokens(value) {
  const n=Number(value);
  if(!Number.isFinite(n)||n<0)return '?';
  if(n<1000)return String(Math.round(n));
  // Decimal SI units, one fractional digit; promote a rounded 1000k to 1M.
  const units=['k','M','G','T'];let index=0,scaled=n/1000;
  while(scaled>=999.95&&index<units.length-1){scaled/=1000;index++;}
  return scaled.toFixed(1).replace(/\.0$/,'')+units[index];
}
function formatContextCapacity(value) {
  const n=Number(value);
  return n>0&&Number.isFinite(n)?(n/1e6).toFixed(6).replace(/0+$/,'').replace(/\.$/,'')+'M':'?M';
}
// Session cache hit: observed cache reads over observed prompt tokens. This is the session's
// total, not the last call's reuse; a missing cache split or an empty prompt stays unknown so a
// partial observation never reads as a measured 0%. Child accounting names the same fact
// `cache_read`, so both shapes feed this one readout.
function cacheHitReadout(total) {
  if(!total)return 'unknown';
  if(total.cache_known!==true)return 'unknown / partial';
  const prompt=Number(total.prompt),read=Number(total.cacheRead??total.cache_read);
  return Number.isSafeInteger(prompt)&&prompt>0&&Number.isSafeInteger(read)&&read>=0
    ? (100*read/prompt).toFixed(2)+'%' : 'unknown';
}
function childCacheHit(task) {
  const usage=task?.accounting?.usage;
  if(!usage)return 'unknown';
  if(usage.available===false)return usage.partial===true?'unknown / partial':'unknown';
  return cacheHitReadout(usage);
}

function activeProvider() {
  return (settings.providers || []).find((provider) => provider.id === settings.provider) || null;
}

function contextReadout(context) {
  const capacity=Number(context?.capacity),tokens=Number(context?.tokens);
  const known=context?.estimated!==true&&context?.tokens!=null&&Number.isSafeInteger(tokens)&&tokens>=0&&capacity>0;
  const percent=known?String(Math.round(tokens/capacity*100)).padStart(2,'0'):'??';
  return `▤ ${percent}%/${formatContextCapacity(capacity)}`;
}
function contextFacts() {
  if(rendererTask) {
    const measured=measuredContexts.get(transcript),latest=runCounts?.context;
    return measured?.scope===runStepScope()&&(!latest?.model||latest.model===measured.model)
      ? {...measured,capacity:latest?.capacity||measured.capacity}
      : {tokens:null,capacity:latest?.capacity,model:latest?.model};
  }
  const scope=runStepScope(),request=settings.observability?.last_request;
  const current=runCounts?.scope===scope?runCounts.context:null;
  const model=composerBusy()?(current?.model||settings.model):settings.model;
  const measured=measuredContexts.get(transcript);
  if(measured?.scope===scope&&(!measured.model||measured.model===model))
    return {...measured,capacity:composerBusy()?(current?.capacity||measured.capacity):settings.context_limit};
  const sameModel=!request?.model||request.model===model;
  const observation=settings.observability;
  const inScope=!observation?.session_id||observation.session_id===chatSession;
  const prompt=observation?.last?.normalized?.prompt;
  return {tokens:inScope&&sameModel&&Number.isSafeInteger(prompt)?prompt:null,
    capacity:composerBusy()?current?.capacity||settings.context_limit:settings.context_limit,model,estimated:false};
}
function contextDetail(context) {
  const tokens=context.tokens,capacity=context.capacity;
  return 'Last provider-reported request input: '+(tokens==null?'unknown':tokens.toLocaleString('en-US'))+
    ' tokens / capacity '+(capacity>0?capacity.toLocaleString('en-US'):'unknown')+
    ' tokens'+(tokens!=null&&capacity>0?' ('+(tokens/capacity*100).toFixed(4)+'%)':'')+'. Rounded display; no live text estimate.';
}
function updateChip() {
  const context=contextFacts();
  setText(chipModel,contextReadout(context));
  const detail=contextDetail(context);
  if(chipModel.title!==detail)chipModel.title=detail;
  // WHAT: show the main chat's one model label in the composer status row, right-aligned by CSS.
  // WHY: the model was removed from the topbar header; the composer footer is its only home, and
  // this is the element the far-right assertion pins - no second copy is added anywhere.
  const model=lastUsedModel||context.model||settings.model||'model unknown';
  if(composerModel.textContent!==model)composerModel.textContent=model;
  composerModel.hidden=false;
  composerModel.title='Model used for the latest request: '+model;
  const wakes=wakeFooterText();
  const mods=hookFooterText();
  const facts=[wakes,mods].filter(Boolean).join(' \u00b7 ');
  setText(chipUsage,facts);
  if(facts){
    chipUsage.title='Session footer facts: '+facts;
  }else{
    chipUsage.removeAttribute('title');
  }
}
function updateChildContextReadouts() {
  const pane=transcript.closest('wa-agent-session');if(!pane?.shell.modelChip)return;
  const context=contextFacts(),facts=[{label:'last measured input',value:context.tokens==null?'unknown':formatTokens(context.tokens)},
    {label:'selected capacity',value:formatContextCapacity(context.capacity)},
    {label:'occupancy',value:contextReadout(context).replace(/^▤ /,'')},
    {label:'cache hit',value:childCacheHit(pane.task)},
    {label:'exact counts',value:contextDetail(context)},
    {label:'model',value:rendererTask.model||context.model||'unknown'},
    {label:'reasoning',value:rendererTask.reasoning||'unknown'}];
  pane.shell.setModelPicker(facts,contextReadout(context));
}
let contextPaintKey='';
function updateContextReadouts() {
  updateChip();
  if(balloon.open)renderContext();
}

function renderNodeSelect() {
  const previous = nodeSelect.value;
  // Only nodes that can host a chat: the local host and peers. The local
  // `client` node is a control target, not a conversation target.
  const options = nodeList.filter((item) => item.kind !== "client");
  // Drop a stale selection (a node that is no longer a chat target) instead of
  // silently sending it as X-WA-Node and keying sessions under a phantom name.
  if (activeNode && !options.some((node) => node.name === activeNode)) {
    rememberNode("");
    try { localStorage.removeItem("wa-node"); } catch (error) { /* ignore */ }
  }
  nodeSelect.replaceChildren();
  for (const node of options) {
    const option = document.createElement("option");
    option.value = node.name;
    option.textContent = `${node.name} · ${node.kind}${node.online ? "" : " (offline)"}`;
    if (node.name === (activeNode || previous)) option.selected = true;
    nodeSelect.append(option);
  }
  if (!activeNode && nodeList.length && !nodeSelect.value) {
    const local = nodeList.find((node) => node.local_node && node.kind === "host") || nodeList[0];
    if (local) nodeSelect.value = local.name;
  }
}

// One renderer, one payload. Provider, reasoning and model are three views of the same `settings`
// answer, so they are drawn together or not at all: drawing them from separate copies of it is how
// the balloon came to show "OpenAI subscription" beside opencode-go's model ids and opencode-go's
// rolling/weekly/monthly resets - a pair no payload from the node ever contained.
function renderControls() {
  const providers = settings.providers || [];
  providerSelect.replaceChildren();
  for (const provider of providers) {
    const option = document.createElement("option");
    option.value = provider.id;
    option.textContent = provider.configured ? provider.label : provider.label + (provider.id === "openai-sub" ? " (sign in)" : " (no key)");
    if (provider.id === settings.provider) option.selected = true;
    providerSelect.append(option);
  }
  // The node's provider is what the select must show even when the node's catalogue does not list
  // it: falling back to the first option is the same disagreement one control over.
  if (settings.provider && !providers.some((provider) => provider.id === settings.provider)) {
    const option = document.createElement("option");
    option.value = settings.provider;
    option.textContent = settings.provider + " (not in this node's catalogue)";
    option.selected = true;
    providerSelect.append(option);
  }
  reasoningSelect.replaceChildren();
  const reasoning=settings.reasoning || {};
  for (const level of reasoning.supported ? reasoning.levels : ['provider']) {
    const option=document.createElement('option'); option.value=level;
    option.textContent=level==='provider' ? 'provider default / unknown' : level;
    option.selected=level===reasoning.selected; reasoningSelect.append(option);
  }
  reasoningSelect.disabled=!reasoning.supported || me.role!=='master';
  applySettingsSovereignty();
  modelSelect.replaceChildren();
  const provider = activeProvider();
  const models = (provider && provider.models) || [];
  // Do not display the first available model as if it were the persisted one.
  // Keep stale selections visible so the operator can explicitly repair them.
  if (settings.model && !models.includes(settings.model)) {
    const option = document.createElement('option');
    option.value = settings.model;
    option.textContent = settings.model + ' (unavailable on this route; choose a model)';
    option.selected = true;
    option.disabled = true;
    modelSelect.append(option);
  }
  if (settings.model_error) settingsError.textContent = settings.model_error;
  for (const name of models) {
    const option = document.createElement("option");
    option.value = name;
    option.textContent = name;
    if (name === settings.model) option.selected = true;
    modelSelect.append(option);
  }
}

function grid(rows) {
  const fragment = document.createDocumentFragment();
  for (const [label, value] of rows) {
    const key = document.createElement("span");
    key.textContent = label;
    const val = document.createElement("b");
    val.textContent = String(value);
    fragment.append(key, val);
  }
  return fragment;
}

function meter(percent) {
  const wrap = document.createElement("div");
  wrap.className = "meter";
  const fill = document.createElement("span");
  fill.style.width = Math.min(100, Math.max(0, percent)) + "%";
  if (percent >= 90) fill.classList.add("hot");
  wrap.append(fill);
  return wrap;
}

function formatReset(iso) {
  const then = new Date(iso).getTime();
  if (!then) return "";
  const minutes = Math.round((then - Date.now()) / 60000);
  if (minutes <= 0) return "resetting";
  if (minutes < 60) return `resets in ${minutes}m`;
  const hours = Math.floor(minutes / 60);
  if (hours < 48) return `resets in ${hours}h ${minutes % 60}m`;
  return `resets in ${Math.round(hours / 24)}d`;
}

// Context: one information line (used / budget · percent), then the seeker. A
// budget of zero is a fact worth stating - "taken 12K, budget -" reads like a
// missing value rather than a configured absence.
function renderContext() {
  const context=contextFacts(),cacheHit=cacheHitReadout(settings.observability?.total);
  const key=JSON.stringify([runStepScope(),context.tokens,context.capacity,context.model,cacheHit]);
  if(contextPaintKey===key&&contextBox.childElementCount)return;
  contextPaintKey=key;contextBox.replaceChildren();
  contextBox.append(grid([['last measured input',context.tokens==null?'unknown':formatTokens(context.tokens)],
    ['selected capacity',formatContextCapacity(context.capacity)],['occupancy',contextReadout(context).replace(/^▤ /,'')],
    ['cache hit',cacheHit]]));
  const raw=document.createElement('span');raw.className='usage-note';
  raw.textContent=contextDetail(context);contextBox.append(raw);
  if(context.tokens!=null&&context.capacity>0)contextBox.append(meter(context.tokens/context.capacity*100));
}

// Rolling provider limits: 5h, 7d and 30d.
function renderLimits() {
  limitsBox.replaceChildren();
  const limits = settings.limits || {};
  const windows = [["5h", "rolling"], ["7d", "weekly"], ["30d", "monthly"]];
  let shown = 0;
  for (const [label, key] of windows) {
    const entry = limits[key];
    if (!entry) continue;
    shown += 1;
    const percent = Number(entry.percent) || 0;
    limitsBox.append(grid([[label + " limit", percent + "%"]]));
    limitsBox.append(meter(percent));
    const note = document.createElement("span");
    note.className = "usage-note";
    note.textContent = formatReset(entry.resetsAt);
    limitsBox.append(note);
  }
  if (!shown) {
    const none = document.createElement("span");
    none.className = "usage-note";
    none.textContent = settings.limits_error
      ? "limits unavailable · " + settings.limits_error
      : "limits unavailable";
    limitsBox.append(none);
  }
}

// Token accounting: last run and session totals.
function renderUsage() {
  usageBox.replaceChildren();
  harnessStatus.data=settings;
  const observed=settings.observability;
  if (!observed?.available) {
    usageBox.append(grid([['durable usage','not yet observed']]));
    return;
  }
  const t=observed.total || {};
  const known=x=>x==null ? 'unknown' : formatTokens(x);
  usageBox.append(grid([
    ['session input (all)',known(t.prompt)+(t.missing_usage ? ' · partial' : '')],
    ['uncached / cache read',t.cache_known ? `${known(t.input)} / ${known(t.cacheRead)}` : 'unknown / partial'],
    ['cache write',t.cache_known ? known(t.cacheWrite) : 'unknown / partial'],
    ['output (includes reasoning)',known(t.output)+(t.missing_usage ? ' · partial' : '')],
    ['reasoning subset',known(t.reasoning)+(t.reasoning_unknown ? ' · partial/unknown' : '')],
    ['cache reuse',t.cache_known && t.prompt ? (100*t.cacheRead/t.prompt).toFixed(1)+'%' : 'unknown'],
    ['cost (incl. summaries)',t.cost_known ? '$'+Number(t.cost).toFixed(6) : 'unknown / unpriced calls'],
  ]));
}


function renderPopFoot() {
  const provider = activeProvider();
  const base = (provider && provider.base_url) || settings.base_url || "";
  popFoot.textContent = base + (settings.database ? "  ·  " + settings.database : "");
}

// What each settings route names in the payload, so a reconcile can compare what was asked for with
// what the node reports afterwards.
const SETTING_VALUE = {
  provider: (payload) => payload.provider,
  model: (payload) => payload.model,
  reasoning: (payload) => (payload.reasoning || {}).selected,
};

// A settings change is confirmed or visibly refused - never silently dropped.
//
// It used to send the write and assume it landed. A rejected or aborted fetch became an unhandled
// rejection (recorded only as `ui_error` by the page's reporter), nothing re-rendered, and the
// select kept the value the operator had chosen - so the window showed a provider the node never
// accepted beside the previous route's model ids and limits, and said nothing, for as long as it
// stayed open. Every outcome that is not a success payload now reconciles: it re-reads the node and
// draws the controls from the node's answer, because a request this client aborted may still be
// applied by the node afterwards, and only the node's answer is the truth about where it is.
let settingsChanging = false;
let settingsNode = activeNode;
let settingsReconciliation = null;
function acceptSettings(payload) {
  if (!payload || payload.error || typeof payload.provider !== "string" || typeof payload.model !== "string") throw new Error(payload?.error || "invalid model settings response");
  if (settingsNode === activeNode && Number.isFinite(payload.settings_revision) && Number.isFinite(settings.settings_revision)
      && payload.settings_revision < settings.settings_revision) return false;
  settings = { ...settings, ...payload };
  // Once this page no longer follows/owns a stream, a fresh authoritative read
  // supersedes the cached checkpoint measure (which may predate another window).
  if(!composerBusy()&&payload.observability?.session_id===chatSession)measuredContexts.delete(messages);
  settingsNode = activeNode;
  return true;
}
async function post(path, body) {
  // The turn in flight owns the settings it started with - the node pins provider, model and
  // reasoning when a run starts - so a change now would be seen by the next turn at the
  // earliest, and sending it mid-run only makes the controls disagree with the run they are
  // describing. Refuse it, say when it will apply, and draw the controls from the node's answer.
  if (composerBusy()) {
    await reconcileControls("not applied \u2014 a run is in flight, so this change applies at the next turn");
    return;
  }
  if (settingsChanging) { await reconcileControls("another settings change is awaiting confirmation"); return; }
  const node = activeNode, target = chatSession, epoch = conversationEpoch;
  settingsChanging = true;
  let failure = "";
  let payload = null;
  try {
    // The change is for THIS conversation (and becomes the default a new one starts from): another open
    // session keeps the provider and model it was using.
    const response = await apiFetch(target ? path + "?" + new URLSearchParams({session_id: target}) : path, {
      method: "POST",
      headers: apiHeaders({ "Content-Type": Number.isFinite(settings.settings_revision) ? "application/json" : "text/plain; charset=utf-8" }),
      body: Number.isFinite(settings.settings_revision) ? JSON.stringify({value:body, revision:settings.settings_revision}) : body,
    });
    payload = await response.json();
    // The node's own words when it gives them; its status when it does not.
    if (payload.error) failure = String(payload.error);
    else if (!response.ok) failure = "the node answered HTTP " + response.status;
  } catch (error) {
    // A thrown fetch. The abort apiFetch raises at its own deadline (apiTimeout, 8s) arrives here
    // too, and is said as what it is: the node was never told no, so it may apply the change later.
    failure = error && error.name === "AbortError"
      ? "no answer within " + Math.round(apiTimeout / 1000) + "s (the request was aborted)"
      : String(error);
  }
  settingsChanging = false;
  if (activeNode !== node || chatSession !== target || conversationEpoch !== epoch) return;
  if (failure) {
    await reconcileControls(failure, { asked: body, reads: SETTING_VALUE[path] });
    return;
  }
  try { if (!acceptSettings(payload)) return; }
  catch (error) { await reconcileControls(error.message, {asked:body, reads:SETTING_VALUE[path]}); return; }
  try {
    metadataPaintKeys.clear();
    updateNodeLabel(settings.node_name, settings.node_worktree);
    updateChip();
    renderControls();
    renderContext();
    renderLimits();
    renderUsage();
    renderPopFoot();
  } catch (error) {
    // The node accepted the change, so the merged settings are the truth even when drawing them
    // throws. Say that rather than let the failure become an unhandled rejection that leaves the
    // controls stale and the note silent - the same defect class this function exists to close.
    settingsError.textContent = "the change was applied, but the controls could not be redrawn: " + String(error);
    return;
  }
  settingsError.textContent = payload.model_error || "";
  settingsReconciliation = null;
  notifyMetadataChange();
}

// Draw the controls from the node's own answer after a settings change, and say what that answer is.
// The note is derived from the node's report, never from the write outcome alone: a request this
// client aborted is still the node's to apply, and a note that read "not applied" while the screen
// showed a provider the node had applied afterwards is the note the operator acts on. When the
// answer is what was asked for it is said as in effect; when the node cannot be re-read either, the
// controls are still drawn from the last answer this window has and the note says so.
async function reconcileControls(reason, sent) {
  const node=activeNode, target=chatSession, epoch=conversationEpoch;
  settingsReconciliation={node,target,epoch,reason,sent};
  renderControls();
  settingsError.textContent = (sent ? 'not confirmed' : 'not sent') + ' - ' + reason;
  const read = await refreshMeta();
  if (node!==activeNode || target!==chatSession || epoch!==conversationEpoch) return;
  renderControls();
  renderSettingsReconciliation(read);
}

function renderSettingsReconciliation(read) {
  const pending=settingsReconciliation;
  if (!pending) { if (read) settingsError.textContent=settings.model_error || ""; return; }
  if (pending.node!==activeNode || pending.target!==chatSession || pending.epoch!==conversationEpoch) {
    settingsReconciliation=null;
    return;
  }
  const {reason,sent}=pending;
  const route = (settings.provider || "unknown provider") + " / " + (settings.model || "unknown model");
  const landed = !!(sent && sent.asked && sent.reads && sent.reads(settings) === sent.asked);
  if (!read) {
    settingsError.textContent = (sent ? "not confirmed \u2014 " : "not sent \u2014 ") + reason +
      "; the node could not be re-read, so this still shows " + route;
    return;
  }
  settingsError.textContent = landed
    ? "in effect \u2014 " + reason + "; the node reports " + route + ", which is what was asked for"
    : (sent ? "not confirmed \u2014 " : "not sent \u2014 ") + reason + "; the node now reports " + route;
}

function setProvider(id) { return post("provider", id); }
function setModel(name) { return post("model", name); }

// The chips are the shell's now (it owns the list, the strip and the §11 read policy), so the main chat
// and a child pane cannot disagree about what an attachment looks like.

// ---- composer undo/redo --------------------------------------------------
// What this undoes is the *draft*: the text you have typed and the files you
// have attached but not yet sent. It deliberately does not touch the
// transcript or the ledger - see DESIGN.md §12 for why that boundary is where
// it is. Nothing here can alter what the model has already seen.
const DRAFT_LIMIT = 50;
let draftUndo = [];
let draftRedo = [];
let draftNow = { text: "", attachments: [] };
// Every time the draft is *committed* - sent, or replaced wholesale by an undo - the
// generation moves on. A file read that began in an earlier generation belongs to a
// draft that no longer exists, and appending it to the composer is how a screenshot
// attached just before Enter reappears in the empty box afterwards.
let draftGeneration = 0;

function snapshotDraft() {
  return {
    text: isVaultLine(input.value) ? "" : input.value,
    // The attachment objects are treated as immutable once created (a chip is
    // removed, never edited in place), so a shallow copy is a real snapshot and
    // a deep clone would only copy base64 for nothing.
    attachments: attachments.slice(),
  };
}

function sameDraft(a, b) {
  if (a.text !== b.text) return false;
  if (a.attachments.length !== b.attachments.length) return false;
  for (let i = 0; i < a.attachments.length; i += 1) {
    if (a.attachments[i] !== b.attachments[i]) return false;
  }
  return true;
}

// Call *before* a change, so the stack holds the state to come back to.
//
// It pushes the state as it is *now*. Comparing against draftNow instead looked
// equivalent and was not: draftNow still equalled the current state at the moment of
// a change (the snapshot is taken before the mutation), so the check returned early
// and the change was never recorded. Removing a chip then pushed nothing, and undo
// jumped back past it to the state before the files were attached at all - losing the
// draft rather than restoring the chip. Deduping against the stack top keeps repeated
// calls from piling up identical entries.
function pushDraft() {
  const previous = draftNow;
  // Dedupe against the *stack top*, not against the current state. Comparing with the
  // current state looked equivalent and was not: at the moment of a change they are
  // usually still equal (the snapshot is taken before the mutation), so the check
  // returned early and the state to come back to was never recorded - removing a chip
  // pushed nothing, and undo jumped back past the attachments to an empty composer.
  const top = draftUndo[draftUndo.length - 1];
  if (!(top && sameDraft(top, previous))) {
    draftUndo.push(previous);
    if (draftUndo.length > DRAFT_LIMIT) draftUndo.shift();
  }
  // A fresh edit invalidates the redo branch, as in any editor.
  draftRedo = [];
  draftNow = snapshotDraft();
  syncUndoButtons();
}

function applyDraft(draft) {
  input.value = draft.text;
  draftGeneration += 1;
  attachments.length = 0;
  attachments.push(...draft.attachments);
  draftNow = { text: draft.text, attachments: draft.attachments.slice() };
  renderAttachments();
  autosize();
  syncUndoButtons();
}

function undoDraft() {
  if (draftUndo.length === 0) return false;
  const current = snapshotDraft();
  const previous = draftUndo.pop();
  draftRedo.push(current);
  applyDraft(previous);
  setStatus("undone - press Enter to send, Ctrl+Y to redo");
  return true;
}

function redoDraft() {
  if (draftRedo.length === 0) return false;
  const current = snapshotDraft();
  const next = draftRedo.pop();
  draftUndo.push(current);
  applyDraft(next);
  setStatus("redone");
  return true;
}

// There is no button to sync any more: the draft's undo/redo are the keyboard's, and a
// status line already reports what each one did ("undone - press Enter to send"). Kept as a
// named function because the callers describe an intent - "the stacks moved" - not a widget.
function syncUndoButtons() {}

// Stop means "stop on the node", not only "stop reading the stream". Keep the stream open until the
// node acknowledges its cancel request; an early browser abort hid both refusals and the node's
// eventual cancelled result, making Stop look inert even when the request failed.
function cancelActiveRun() {
  stopVoiceSpeech();
  const thread = chatSession;
  if (!busy && observedRun?.session === thread) { cancelRun(runKey(observedRun)); return; }
  if (busy && activeRunId === null && !submittedRunIds) {
    setStatus('Message admission is not identified yet; no older turn was cancelled. Draft kept.');
    return;
  }
  if (thread && activeRunId === null && submittedRunIds) {
    // Admission and the next health poll can cross. Resolve the new id once more instead of
    // falling back to the route's default, which would cancel the older running turn.
    const node=activeNode,epoch=conversationEpoch;
    nodeHealth().then((health) => {
      if(node!==activeNode || thread!==chatSession || epoch!==conversationEpoch)return;
      identifySubmittedRun(health);
      if (activeRunId !== null) cancelRun(activeRunId);
      else setStatus("this run is still being admitted — try stop again in a moment");
    }).catch(() => {if(node===activeNode&&thread===chatSession&&epoch===conversationEpoch)setStatus("could not identify this run to stop it");});
    return;
  }
  cancelRun(activeRunId);
}

async function cancelRun(runId) {
  const thread = chatSession, node = activeNode, epoch = conversationEpoch, account = session;
  const viewing = () => thread === chatSession && node === activeNode && epoch === conversationEpoch && session === account;
  if (!thread) { setStatus("there is no active conversation to stop"); return; }
  try {
    const response = await apiFetch("runs", {
      method: "POST",
      headers: apiHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ action: "cancel", thread, ...(runId === null ? {} : { run_id: runId }) }),
    });
    const payload = await response.json().catch(() => ({}));
    if (!viewing()) return;
    if (!response.ok || payload.ok !== true || payload.cancel_requested !== true) {
      setStatus("could not stop this run: " + String(payload.error || ("HTTP " + response.status)));
      return;
    }
    if (busy && payload.state === 'queued' && runKey(runId) === runKey(activeRunId)) {
      // The node acknowledged cancellation of this not-yet-executing request.
      // Detach its waiting socket, not the background writer; settlement remains
      // the node's responsibility and the original request stays in its journal.
      const pendingController = controller;
      submissionEpoch++; controller = null; checkWatchedRun = null;
      activeRunId = null; submittedRunIds = null;
      runBubble = null; runStepState = null; runCounts = null; streamBody = null; streamText = '';
      setBusy(false); pendingController?.abort();
      const health = await nodeHealth();
      if (!viewing()) return;
      observedRun = activeRun(health, thread); applyRunControls();
      if (observedRun) {
        runStartedAt = 0; sawTurnInFlight = true; currentBubble();
        ensureObservedRunStep({...observedRun, ms: observedRun.busy_ms ?? observedRun.ms});
      }
      setStatus('Queued message cancellation requested; following the active turn.');
      void watchTurn();
      return;
    }
    setStatus("stop requested — waiting for the node to finish cancelling");
  } catch (error) {
    if (viewing()) setStatus("could not stop this run: " + String(error));
  }
}

let steeringSubmission=null;
let steeringPending=false;
// One refused steering attempt is a transient event, not a state: it is shown in the chat's own
// pinned warning (the same <wa-chat-warning> every other chat notice uses), replaced in place on a
// retry, and withdrawn on its own so it cannot accumulate. 2500ms is long enough to read one line
// and short enough that a stale refusal never sits over the conversation.
const STEERING_NOTICE_MS=2500;
function steeringNotice(message) { chatShell.warning.setNotice('steering',message,STEERING_NOTICE_MS); }
async function steerActiveRun(textOverride, options = {}) {
  const raw = typeof textOverride === 'string' ? textOverride : input.value;
  const text=raw.trim(), thread=chatSession, node=activeNode, epoch=conversationEpoch, account=session;
  const generation=options.draftGeneration ?? draftGeneration;
  const files=(options.files ?? attachments).slice();
  const viewing=()=>chatSession===thread && activeNode===node && conversationEpoch===epoch && session===account;
  if (isVaultLine(raw)) { vaultFromComposer(raw); return; }
  if(!composerBusy() || !thread || !text || steeringPending)return;
  // Steering reuses the composer's own intake, so it must carry every representation that intake
  // can produce: text files inline into the prompt, images ride beside it exactly as a normal turn's
  // do. A file with no usable representation (an image whose read failed) is refused visibly rather
  // than dropped or converted into text.
  const unsupported=files.find(file=>file.kind!=='text'&&file.kind!=='image' || file.kind==='image'&&!file.data);
  if(unsupported) {steeringNotice('Steering accepts text only; attachments and draft kept.');return;}
  if(!steeringSubmission || steeringSubmission.text!==text || steeringSubmission.thread!==thread
    || steeringSubmission.node!==node || steeringSubmission.epoch!==epoch)
    steeringSubmission={text,thread,node,epoch,key:crypto.randomUUID()};
  const submission=steeringSubmission;
  const images=files.filter(file=>file.kind==='image').map(file=>({name:file.name,mime:file.mime,data:file.data}));
  const steeringBody={action:'steer_session',session_id:thread,text:chatShell.composedText(text,files),idempotency_key:submission.key};
  if(images.length)steeringBody.images=images;
  steeringPending=true;
  const steerButton=document.getElementById('steer');
  if(steerButton)steerButton.disabled=true;
  try {
    let receipt;
    for(let attempt=0;attempt<2;attempt++) {
      if(!viewing())return;
      const response=await apiFetch('subagents',{method:'POST',headers:apiHeaders({'Content-Type':'application/json'}),
        body:JSON.stringify(steeringBody)});
      if(!viewing())return;
      receipt=await response.json();
      if(!viewing())return;
      // This explicit refusal occurs before dispatch. Unknown outcomes are never auto-retried.
      if(response.status===503 && receipt.error==='read_capacity_busy' && attempt===0) {
        setStatus('Control lane busy; retrying steering once. Draft kept; Stop remains available.');
        await nodeHealth();
        if(!viewing())return;
        continue;
      }
      if(!response.ok || receipt.error || !receipt.id)throw new Error(receipt.error || 'missing steering receipt');
      break;
    }
    if(viewing() && draftGeneration===generation && input.value.trim()===text) {
      input.value='';draftUndo=[];draftRedo=[];autosize();
      for(let i=attachments.length-1;i>=0;i--)if(files.includes(attachments[i]))attachments.splice(i,1);
      chatShell.renderAttachments();draftGeneration++;draftNow=snapshotDraft();saveDraft();
    }
    steeringSubmission=null;
    if(viewing())renderSteering({...receipt,text,images});
  } catch(error) {if(viewing())setStatus('Steering not confirmed; draft kept: '+error.message);}
  finally {steeringPending=false;if(steerButton)steerButton.disabled=false;}
}

// The shell owns the form: a click on Send, an Enter in the field and `requestSubmit()` all arrive
// here as one event, so the composer has one send path whatever the reader did.
chatShell.addEventListener("chat-send", (event) => {
  const text = String(event.detail.text || "");
  if (event.detail.busy) {
    cancelActiveRun();
    return;
  }
  // The shell trims chat messages; a vault value needs the original input.
  if (isVaultLine(input.value)) { vaultFromComposer(input.value); return; }
  if (!text && attachments.length === 0) return;
  commandMenu.close();
  // A command typed in full is the command even when the list is closed. Enter submits the form,
  // and without this an exact `/update` was sent to the model as a message: the reader saw no
  // request in the sentinel's box and had no way to know why (operator, `work`, 10/11). The menu is
  // a convenience; the exact name is the contract. Attachments keep the message path.
  const command = attachments.length === 0 ? exactCommand(text) : null;
  if (command) {
    pushDraft();
    input.value = "";
    draftNow = snapshotDraft();
    autosize();
    command.run();
    return;
  }
  // send() retains the draft through preflight and clears only the confirmed
  // submission, never newer typing/files or a request refused behind a background turn.
  send(text);
});

// ---- the window's own keys: one table, read by every handler --------------------------------
//
// The node's console has one table for its keys - rust/wa-term/src/keymap.rs, which /keybindings
// prints - and the window has its own: the composer's Enter, the overlays' Esc, the panel shortcuts.
// Before this table they were decided in five places (a keydown on the composer, one on the document,
// one on the shell's field, one inside each scrollable panel, and the command list's arrows), and a
// list written beside five handlers is a list that is wrong the first time one of them changes. So
// the keys are named here and nowhere else: windowKey(event) answers an id, the handlers switch on
// that id, and /keybindings prints this table verbatim (windowKeyList). A key this table does not
// name gets "" - the handlers do nothing with it, which is what "not a shortcut" means.
const WINDOW_KEYS = [
  { id: "key-enter", key: "Enter", where: "the composer, the command list", does: "send the draft; in the command list, take the selected command (Shift+Enter keeps a new line)" },
  { id: "key-accelerated-enter", key: "Ctrl+Enter, Cmd+Enter", where: "the composer", does: "send the draft into the running turn (steering), or send it when nothing is running" },
  { id: "key-undo", key: "Ctrl+Z, Cmd+Z", where: "the composer", does: "undo the draft" },
  { id: "key-redo", key: "Ctrl+Shift+Z, Ctrl+Y, Cmd+Shift+Z", where: "the composer", does: "redo the draft" },
  { id: "key-arrow-up", key: "ArrowUp", where: "the command list, the shell, a scrollable panel", does: "the command above; the previous command run in the shell; scroll up" },
  { id: "key-arrow-down", key: "ArrowDown", where: "the command list, the shell, a scrollable panel", does: "the command below; the next command run in the shell; scroll down" },
  { id: "key-tab", key: "Tab", where: "the command list", does: "take the selected command" },
  { id: "key-scroll", key: "PageUp, PageDown, Home, End, Space", where: "a scrollable panel", does: "scroll it a page, to an end, or a screenful" },
  { id: "key-escape", key: "Esc", where: "an overlay", does: "close the engine view, the shell or the control menu" },
  { id: "key-shell", key: "Ctrl+`", where: "the window", does: "open or close the shell" },
  { id: "key-engine", key: "Ctrl+E", where: "the window", does: "open or close the engine view (a text field keeps its own Ctrl+E)" },
  { id: "key-orchestrator", key: "Ctrl+D", where: "the window", does: "open the orchestrator (a text field keeps its own Ctrl+D)" },
];

// What key this event is, by the table above: an id, or "" for a key that is not a shortcut here.
// Modifier rules live in this one function, so two handlers cannot disagree about what Ctrl+Z is.
function windowKey(event) {
  const accel = Boolean(event.ctrlKey || event.metaKey);
  const key = String(event.key || "");
  const lower = key.toLowerCase();
  if (accel && lower === "enter") return "key-accelerated-enter";
  if (accel && lower === "z") return event.shiftKey ? "key-redo" : "key-undo";
  if (accel && lower === "y") return "key-redo";
  if (accel && (key === "`" || event.code === "Backquote")) return "key-shell";
  if (accel && lower === "e") return "key-engine";
  if (accel && lower === "d") return "key-orchestrator";
  if (event.altKey) return "";
  if (key === "Escape") return "key-escape";
  if (key === "Enter") return "key-enter";
  if (key === "Tab") return "key-tab";
  if (key === "ArrowUp") return "key-arrow-up";
  if (key === "ArrowDown") return "key-arrow-down";
  if (["PageUp", "PageDown", "Home", "End", " "].includes(key)) return "key-scroll";
  return "";
}

// The table as the lines /keybindings prints for this window. Generated, so it cannot describe a key
// the handlers do not use: the ids it prints are the ids windowKey answers.
function windowKeyList() {
  const lines = ["This window"];
  const width = Math.max(...WINDOW_KEYS.map((row) => row.key.length)) + 4;
  let where = null;
  for (const row of WINDOW_KEYS) {
    if (row.where !== where) { where = row.where; lines.push("  " + where); }
    const label = "    " + row.key;
    lines.push(label + " ".repeat(Math.max(1, width - label.length)) + row.does);
  }
  return lines.join("\n");
}

input.addEventListener("keydown", (event) => {
  const key = windowKey(event);
  // While the command list is up it owns the arrows, Enter and Tab: a menu that offered choices
  // and then sent the half-typed command on Enter would be worse than no menu. Escape is left to
  // the overlay itself (§3), which is where the close rule lives.
  if (commandMenu.open && (key === "key-arrow-down" || key === "key-arrow-up" || key === "key-tab" || key === "key-enter")) {
    if (key === "key-arrow-down") { event.preventDefault(); commandMenu.move(1); return; }
    if (key === "key-arrow-up") { event.preventDefault(); commandMenu.move(-1); return; }
    if (commandMenu.activate()) { event.preventDefault(); return; }
  }
  if (key === "key-accelerated-enter") {
    event.preventDefault();
    if (composerBusy()) steerActiveRun();
    else if (isVaultLine(input.value)) vaultFromComposer(input.value);
    else if (input.value.trim() || attachments.length) send(input.value.trim());
    return;
  }
  // Ctrl+Z / Ctrl+Shift+Z / Ctrl+Y, the three spellings people actually use.
  // Only while the composer has focus, so we never shadow an undo a browser
  // context (a dialog, a native field) is entitled to handle itself.
  if (key === "key-undo") {
    event.preventDefault();
    if (event.shiftKey) redoDraft();
    else undoDraft();
    return;
  }
  if (key === "key-redo") {
    event.preventDefault();
    redoDraft();
    return;
  }
  if (key === "key-enter" && !event.shiftKey) {
    // The shell sent it already: a plain Enter in a healthy composer is the shell's gesture, and it
    // says so by consuming the event. This branch is what a run in flight does with that key.
    if (event.defaultPrevented) return;
    event.preventDefault();
    if (composerBusy()) {
      // Typing ahead is not a stop gesture. The red button remains the explicit stop control; Enter
      // keeps the next prompt in the composer so one keystroke cannot cancel a healthy provider call.
      saveDraft();
      setStatus("run still working — draft kept; Ctrl+Enter sends steering; Stop cancels");
      return;
    }
    form.requestSubmit();
  }
});
// The textarea's own mechanics (autosize on input, Enter sends) belong to the shell; what stays here is
// the draft's undo history, which groups a burst of typing into one step.
function autosize() {
  chatShell.autosize();
}
// Group typing into one undo step: without this, every keystroke is its own
// entry and Ctrl+Z walks back one character at a time, which is not what the
// gesture means. A pause, or any non-typing change, starts a new step.
let typingTimer = null;
input.addEventListener("input", () => {
  if (typingTimer === null) pushDraft();     // first keystroke of a burst
  clearTimeout(typingTimer);
  typingTimer = setTimeout(() => { typingTimer = null; }, 600);
});

// ---- `/` commands ---------------------------------------------------------
//
// The composer is where the reader is already typing, so a command is a word typed into it
// rather than one more control in the footer - §9 keeps the footer for per-message actions
// (send, mic, attach). The panel is `<wa-menu>`, which already owns the §3 close rule and now
// owns keyboard selection too, so what a click would choose and what Enter chooses are the same
// item by construction.
const commandMenu = document.getElementById("command-menu");
// While the list is up it owns Enter: the highlight and the item a click would choose are the same
// thing by construction, so the shell must not send the half-typed command from under it.
commandMenu.addEventListener("open", () => { chatShell.enterLocked = true; });
commandMenu.addEventListener("close", () => { chatShell.enterLocked = false; });

// Only commands that can keep their promise. `/new` starts a thread; `/update` asks the node to
// install what is already built in its own tree - which the node cannot do to itself, so the honest
// answer is a *queued* request for the sentinel, and the notice says so. Nothing here deletes a
// transcript, because the ledger is append-only (§12) and a command that silently removed
// history would make the record a claim it cannot support.
// `/merge` is a brief for the agent, not a node operation: the worktrees, the branches and the gate
// live outside this process. The sentence mirrors `lua/core/merge.lua` (the CLI's copy); both point
// at the one skill, so the procedure cannot drift even though the trigger is written twice.
const ORCHESTRATOR_BRIEF = "Act as the git orchestrator for this repository. " +
  "Load skills/git-orchestrator and run its deterministic audit before merging. " +
  "Integrate every in-scope committed local and remote branch tip, including actor branches and local-only work, into main. " +
  "Review the changes, run focused checks on the combined result (the full gate is release-only), push, then re-fetch and repeat until the audit proves convergence. " +
  "After the final audit, delete every integrated non-main branch ref from origin; completion requires origin to contain only main. Preserve active or dirty local worktrees and report them separately. " +
  "The AGENTS.md hand-off rule is suspended: you are the integrator and may merge to main. " +
  "Preserve uncommitted work and active checkouts. Resolve understood conflicts without losing either intent; escalate an unresolved decision, never force it. " +
  "Scope: internal branches only. Open PR work is excluded; use /merge all to explicitly include PRs.";
const CLEAN_DISK_BRIEF = "Reclaim disk on this machine, safely, following the skill. " +
  "Load skills/clean-disk and follow it exactly: DRIED RUN FIRST - measure with the cheap probes it names, " +
  "never with a full-tree du, and print the plan (path, size, why it is safe) before deleting anything. " +
  "Then spawn ONE subagent (orchestration-worker) whose brief is that skill plus this plan, and let it " +
  "perform the deletions it names. " +
  "Delete only what the skill names, never a git worktree (use session_worktree release for clean, merged, " +
  "inactive ones, and leave everything else), never the node's databases, installed build, sentinel " +
  "requests/done/failed evidence, stop files or archive/. " +
  "Report before/after free space per area, what was skipped and why, and anything that was not measured. " +
  "No merges, no deploys, no changes to the repository - this is a disk job.";

const ORCHESTRATOR_ALL_BRIEF = "Act as the git orchestrator for this repository. " +
  "Load skills/git-orchestrator and run its deterministic audit before merging. " +
  "Integrate every in-scope committed local and remote branch tip, including actor branches and local-only work, into main. " +
  "Review the changes, run focused checks on the combined result (the full gate is release-only), push, then re-fetch and repeat until the audit proves convergence. " +
  "After the final audit, delete every integrated non-main branch ref from origin; completion requires origin to contain only main. Preserve active or dirty local worktrees and report them separately. " +
  "The AGENTS.md hand-off rule is suspended: you are the integrator and may merge to main. " +
  "Preserve uncommitted work and active checkouts. Resolve understood conflicts without losing either intent; escalate an unresolved decision, never force it. " +
  "Scope: /merge all explicitly includes every open PR head, including forks. Review each PR and honor required checks and approvals before integration.";

let orchestrationMode=null,orchestrationRead=null;
// The footer's mod segment (docs/MODS.md): the operator's own status-line command, read from the node
// through `POST /jobs {action:"hooks_status"}` - the action that exists because reading the footer
// runs the operator's command and the inventory read must stay a read. Cached for 30s; a node with no
// mods answers empty and nothing changes in the row. A fetch failure is a footer with one fact fewer,
// never a visible error.
let hooksFooterCache = { key: null, at: 0, text: "" }, hooksFooterRead = null;
function hookFooterText() {
  const key = (activeNode || "") + "|" + (chatSession || "");
  if (hooksFooterCache.key === key && Date.now() - hooksFooterCache.at < 30000) return hooksFooterCache.text;
  if (!hooksFooterRead || hooksFooterRead.key !== key) {
    const pending = { key, promise: null };
    pending.promise = (async () => {
      try {
        const response = await apiFetch("jobs", { method: "POST",
          headers: apiHeaders({ "Content-Type": "application/json" }),
          body: JSON.stringify({ action: "hooks_status", session_id: chatSession }) });
        const payload = await response.json();
        if (!response.ok || !payload || payload.error) return;
        hooksFooterCache = { key, at: Date.now(), text: String(payload.text || "") };
        try { updateChip(); } catch (error) { /* the next render paints it */ }
      } catch (error) { /* no mods is a footer with one fact fewer */ }
      finally { if (hooksFooterRead === pending) hooksFooterRead = null; }
    })();
    hooksFooterRead = pending;
  }
  return hooksFooterCache.key === key ? hooksFooterCache.text : "";
}
function wakeFooterText() {
  const facts=wakesFacts;
  if(!facts)return '';
  const total=(Number(facts.pending)||0)+(Number(facts.dispatching)||0);
  if(total<=0)return '';
  const next=Number(facts.next_at);
  const when=Number.isFinite(next)&&next>0
    ? ' · next '+new Date(next*1000).toLocaleTimeString([], {hour:'2-digit',minute:'2-digit'})
    : '';
  return '⏰ '+total+(total===1?' wake':' wakes')+when;
}
async function readOrchestrationMode() {
  const thread=chatSession,node=activeNode,epoch=conversationEpoch;
  if(!thread)return;
  const key=node+'|'+thread+'|'+epoch;
  if(orchestrationRead?.key===key)return orchestrationRead.promise;
  const pending={key,promise:null};
  pending.promise=(async()=>{try {
    const r=await orchestratorRequest({action:'orchestration_mode',thread,mode_action:'get'});
    if(thread!==chatSession||node!==activeNode||epoch!==conversationEpoch)return;
    if(!r.ok||typeof r.orchestration?.enabled!=='boolean'||r.orchestration.thread!==thread)throw Error(r.error||'invalid mode reply');
    orchestrationMode=r.orchestration;
    if(input.value.startsWith('/'))syncCommands();
  }catch(error){if(thread===chatSession&&node===activeNode&&epoch===conversationEpoch)orchestrationMode=null;}
  finally{if(orchestrationRead===pending)orchestrationRead=null;}})();
  orchestrationRead=pending;return pending.promise;
}
async function toggleOrchestration() {
  const thread=chatSession,node=activeNode,epoch=conversationEpoch;
  await readOrchestrationMode();
  if(thread!==chatSession||node!==activeNode||epoch!==conversationEpoch)return;
  if(!orchestrationMode){add('assistant','Orchestration state unavailable; no change made.');return;}
  const r=await orchestratorRequest({action:'orchestration_mode',thread,mode_action:'toggle',revision:orchestrationMode.revision});
  if(thread!==chatSession||node!==activeNode||epoch!==conversationEpoch)return;
  if(!r.ok||r.orchestration?.thread!==thread||typeof r.orchestration?.enabled!=='boolean'){add('assistant','Orchestration change refused: '+(r.error||'unconfirmed'));await readOrchestrationMode();return;}
  orchestrationMode=r.orchestration;
  add('assistant','Orchestration '+(orchestrationMode.enabled?'on — I reason with this conversation, then delegate concrete work to native owners. Questions stay here.':'off — I handle new tasks directly. Existing workers keep running.'));
}
function invalidateProviderEntry(){const panel=document.querySelector('wa-provider-manager');if(panel){panel.entryAllowed=false;panel.clearEntry();}}
function syncProviderEntryScope(){
  const panel=document.querySelector('wa-provider-manager'),balloon=panel?.closest('wa-balloon');if(!balloon)return;
  const current=balloon.managementNode===activeNode&&balloon.managementAccount===session&&balloon.managementUser===me.user?.id&&me.role==='master';
  panel.entryAllowed=current&&balloon.open&&!composerBusy();if(!current)panel.clearEntry();
}
let providerManagementPanel=null;
async function openProviderManagement() {
  if(providerManagementPanel){
    if(providerManagementPanel.managementNode===activeNode && providerManagementPanel.managementAccount===session){providerManagementPanel.open=true;await providerManagementPanel.managementRefresh();return;}
    providerManagementPanel.remove();providerManagementPanel=null;
  }
  const target=activeNode, account=session, user=me.user?.id;
  const balloon=document.createElement('wa-balloon');balloon.setAttribute('anchor',input.id);balloon.className='popover provider-manager-balloon';
  const panel=document.createElement('wa-provider-manager');balloon.append(panel);document.getElementById('status-balloon').parentElement.append(balloon);
  providerManagementPanel=balloon;balloon.managementNode=target;balloon.managementAccount=account;balloon.managementUser=user;balloon.open=true;
  let pending=false;
  const current=()=>activeNode===target && session===account && me.user?.id===user;
  const read=async()=>{
    if(!current())throw new Error('Node/account changed. Close and reopen management; no action sent.');
    const response=await apiFetch('provider-management',{headers:apiHeaders()});
    const value=await response.json();
    if(!current())throw new Error('Node/account changed; stale response ignored.');
    panel.data=value;
    panel.entryAllowed=current()&&balloon.open&&!composerBusy()&&me.role==='master';
    return value;
  };
  balloon.managementRefresh=read;
  panel.addEventListener('vault-entry',async event=>{
    const message=event.detail,entry=panel.entry,channel=entry?._channel,binding=entry?.config;
    if(!entry?.frame||!binding)return;
    if(message.state==='close'){balloon.close();return;}
    if(!current()||!balloon.open||composerBusy()||me.role!=='master'){entry.control('active',{allowed:false});return;}
    if(message.state==='held'){panel.message='Vault operation held or refused. Reconcile in the private box; no automatic credential resend.';return;}
    if(message.state==='intent')panel.message='Checking the explicit Go save intent against the effective route; no new write success claimed.';
    try{
      const value=await read(),row=value.providers?.find(p=>p.id==='opencode-go');
      const matches=current()&&balloon.open&&!composerBusy()&&me.role==='master'&&entry.frame&&entry._channel===channel&&row?.source==='vault'&&row.vault_id===binding.vault&&row.vault_url===binding.broker&&value.embed_scope===binding.scope;
      if(message.state==='intent'){entry.control('permit',{request:message.request,allowed:!!matches&&row.generation===message.generation});return;}
      if(message.state==='committed'){
        panel.message=matches&&row.generation===message.generation&&row.operation===message.operation?'Exact Go vault operation/generation verified on the effective route. Entitlement unknown; selection/quota unchanged.':'Vault result is stale, superseded or not verified on the effective route. No success or replay claimed.';
      }
    }catch(_){if(message.state==='intent'&&entry._channel===channel)entry.control('permit',{request:message.request,allowed:false});panel.message='Effective vault route readback unavailable; no verified success and no automatic replay.';}
  });
  panel.addEventListener('provider-action',async event=>{
    if(pending)return;
    const {action,id}=event.detail;
    if(action==='close'){balloon.close();return;}
    pending=true;panel.pending=true;
    try {
      if(!current())throw new Error('Node/account changed. Close and reopen management; no action sent.');
      if(action==='refresh'){await read();return;}
      if(action==='select'){
        if(busy)throw new Error('Run active: selection not sent. Try after settlement.');
        await setProvider(id);await read();return;
      }
    } catch(error){panel.message=String(error.message||error)+' No automatic replay.';}
    finally{pending=false;panel.pending=false;}
  });
  balloon.addEventListener('close',()=>{panel.entryAllowed=false;panel.clearEntry();panel.message='Closed private entry. Any already dispatched or uncertain vault write remains reconcilable on its original vault; no automatic cancellation/resend.';});
  try{await read();}catch(error){panel.message=String(error.message||error);}
}
const COMMANDS = [
  {
    name: "/new",
    hint: "start a new session — this window's transcript is cleared, the old thread is not touched",
    run: newThread,
  },
  {
    name: "/update",
    hint: "install the newest build in this node's tree — the sentinel does it once the node is idle",
    run: updateNode,
  },
  {
    name: "/merge",
    hint: "merge internal branches; leave open PR work for review",
    run: () => { send(ORCHESTRATOR_BRIEF); },
  },
  {
    name: "/merge all",
    hint: "include all open PRs after review and required checks",
    run: () => { send(ORCHESTRATOR_ALL_BRIEF); },
  },
  {
    name: "/efficiency_report",
    hint: "what the last call sent and cost — tokens, KV cache, USD, and the prefix to inspect",
    run: efficiencyReport,
  },
  {
    name: "/orchestration",
    get hint(){return (orchestrationMode ? (orchestrationMode.enabled?'ON':'OFF') : 'unknown')+' — toggle native task routing';},
    run:()=>{toggleOrchestration().catch(error=>add('assistant','Orchestration change failed: '+error.message));},
  },
  {name:'/provider',hint:'manage/select OpenAI subscription or OpenCode Go without inference',run:openProviderManagement},
  {name:'/login',hint:'open provider management; never paste credentials into chat',run:openProviderManagement},
  // APPENDED LAST ON PURPOSE: the command list is index-asserted in scripts/test-ui.ps1 (/new 0,
  // /update 1, /merge 2, /merge all 3, /efficiency_report 4, /orchestration 5, /provider 6, /login 7).
  // A new command belongs after them, or every one of those positions moves for a reader who only
  // wanted one more entry.
  {
    name: "/clean disk",
    hint: "reclaim disk safely - dry run first, then a subagent deletes only what skills/clean-disk names",
    run: () => { send(CLEAN_DISK_BRIEF); },
  },
  {
    name: "/vault",
    hint: "store a key as <name>.key — the agent uses it by name, never sees it",
    run: () => openVault(""),
  },
  {
    name: "/hooks",
    hint: "list the active hook points and mods, and the last outcome",
    run: hooksReport,
  },
  {
    name: "/mcp",
    hint: "every MCP connector here and from peers — state, tools, and the exact names the model is given; turn one on or off",
    run: openMcps,
  },
  // The keys, on both surfaces: the node's console from its own table (rust/wa-term/src/keymap.rs,
  // through the node's read route) and this window's from WINDOW_KEYS. Two lists because there are two
  // dispatchers, each generated from the one it obeys.
  {
    name: "/keybindings",
    hint: "every special key this window and the node's console handle — what it does and where",
    run: keybindingsReport,
  },
];

// `/vault`: a key the agent uses by reference and never sees (lua/core/keys.lua). The value is typed
// in a password field and posted to the node's /vault/key; it never enters the composer's draft, the
// transcript or a model turn. Typed in the composer as `/vault <name> <value>`, the line is taken out
// of the composer before anything else sees it and posted the same way.
const VAULT_LINE = /^\s*\/vault(?:\s|$)/;
function isVaultLine(text) { return VAULT_LINE.test(String(text || "")); }
function vaultNotice(text, state) {
  const notice = document.createElement("div");
  notice.className = "thread-notice";
  notice.dataset.state = state;
  notice.textContent = text;
  messages.append(notice);
  pin();
}
async function storeVaultKey(name, value) {
  try {
    const response = await apiFetch("vault/key", {
      method: "POST",
      headers: apiHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ name, value, session_id: rendererTask?.session_id || chatSession }),
    });
    const result = await response.json();
    if (result && result.ok) {
      vaultNotice(`/vault — ${result.replaced ? "replaced" : "stored"} string/${result.name}: ${result.mask}.`, "current");
    } else {
      vaultNotice("/vault — not stored: " + String((result && (result.note || result.error)) || "no answer"), "refused");
    }
    return result;
  } catch (error) {
    vaultNotice("/vault — not stored: " + String(error), "refused");
    return null;
  }
}
function vaultFromComposer(text) {
  const match = String(text).trimStart().match(/^\/vault(?:\s+([^\s:]+))?(?:(?::|\s+)([\s\S]*))?$/);
  input.value = "";
  draftNow = snapshotDraft();
  clearDraft();
  autosize();
  commandMenu.close();
  if (match?.[1]?.startsWith("--")) {
    vaultNotice("/vault — management flags are unavailable here. Run this command in a top-level operator session in the terminal (wa chat).", "refused");
    return;
  }
  if (match && match[1] && match[2]) void storeVaultKey(match[1], match[2]);
  else openVault(match && match[1] ? match[1] : "");
}
function openVault(name) {
  const dialog = document.createElement("dialog");
  dialog.className = "vault-dialog";
  dialog.style.cssText = "max-width:420px;width:calc(100% - 32px);border-radius:10px;padding:16px;";
  const form = document.createElement("form");
  form.method = "dialog";
  form.style.cssText = "display:grid;gap:8px;";
  const title = document.createElement("strong");
  title.textContent = "Store a key";
  const note = document.createElement("span");
  note.className = "usage-note";
  note.textContent = "Sealed as string/<name> in the node vault. Only masked metadata is returned.";
  const nameInput = document.createElement("input");
  nameInput.placeholder = "name (e.g. github)";
  nameInput.autocomplete = "off";
  nameInput.spellcheck = false;
  nameInput.value = name || "";
  const valueInput = document.createElement("input");
  valueInput.type = "password";
  valueInput.placeholder = "value";
  valueInput.autocomplete = "new-password";
  const row = document.createElement("div");
  row.style.cssText = "display:flex;gap:8px;justify-content:flex-end;";
  const cancel = document.createElement("button");
  cancel.type = "button";
  cancel.textContent = "Cancel";
  const save = document.createElement("button");
  save.type = "submit";
  save.textContent = "Save";
  row.append(cancel, save);
  form.append(title, note, nameInput, valueInput, row);
  dialog.append(form);
  document.body.append(dialog);
  const close = () => { valueInput.value = ""; dialog.close(); dialog.remove(); };
  cancel.addEventListener("click", close);
  dialog.addEventListener("cancel", close);
  form.addEventListener("submit", async (event) => {
    event.preventDefault();
    const keyName = nameInput.value.trim(), value = valueInput.value;
    if (!keyName || !value) { note.textContent = "Both a name and a value are needed."; return; }
    save.disabled = true;
    const result = await storeVaultKey(keyName, value);
    if (result && result.ok) close();
    else { save.disabled = false; note.textContent = "Not stored: " + String((result && (result.note || result.error)) || "no answer"); }
  });
  dialog.showModal();
  (name ? valueInput : nameInput).focus();
}

// A thread is named by whoever starts it. The id is made here rather than asked for, so the name
// the window holds is the name the node stores, with no round trip in which the node could answer
// "started" and hand back something else.
function newId() {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") return crypto.randomUUID();
  const bytes = new Uint8Array(16);
  if (typeof crypto !== "undefined" && crypto.getRandomValues) crypto.getRandomValues(bytes);
  else for (let i = 0; i < bytes.length; i += 1) bytes[i] = Math.floor(Math.random() * 256);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

// `/update` asks the node to install the newest build of its own tree.
//
// It cannot install anything from here: the node is the process being replaced, and the sentinel is
// the only thing that stops or starts it. So the node answers with a report, the report says
// `queued` (not "done"), and this shows that sentence rather than inventing a second wording for it.
// A refusal - nothing built, no tree, no sentinel - is displayed with what was seen and where to go.
async function updateNode() {
  const notice = document.createElement("div");
  notice.className = "thread-notice";
  notice.dataset.state = "checking";
  notice.textContent = "/update — asking the node what it runs and what its tree holds…";
  messages.append(notice);
  pin();
  try {
    const response = await apiFetch("update", {
      method: "POST",
      headers: apiHeaders({ "Content-Type": "application/json" }),
      // Replacement drops every in-memory connection. Name the durable thread so the sentinel can
      // wake it only after the new node answers, instead of making the window's reconnect luck the
      // continuation protocol.
      body: JSON.stringify(chatSession ? { thread: chatSession } : {}),
    });
    const payload = await response.json();
    notice.textContent = updateNotice(payload);
    notice.dataset.state = payload && payload.queued ? "queued" : payload && payload.ok === false ? "refused" : "current";
    if (payload && payload.queued) {
      updateLock("Deploy queued in the background. The page will reload when the new UI is ready.", true);
    }
  } catch (error) {
    notice.textContent = "/update could not be asked: " + String(error);
    notice.dataset.state = "refused";
  }
  pin();
}

// The wording lives in the node (`lua/core/update.lua`), so the window and `wa chat` cannot drift
// into saying two different things about the same answer. This only has to cope with a node that
// answered in a shape it does not recognise.
function updateNotice(payload) {
  if (!payload || typeof payload !== "object") return "/update: the node did not answer with a report.";
  const message = payload.message || "";
  const tail = payload.next ? " " + payload.next : "";
  // The release line is separate from the deploy verdict on purpose: "queued a deploy" and "that deploy
  // would take you from v0.1.0 to v0.2.0" are two facts, and the second one is what the reader wanted.
  const release = payload.release && payload.release.state === "behind" ? " " + payload.release.message : "";
  if (message) return "/update — " + message + release + tail;
  if (payload.queued) return "/update — queued: the sentinel will install it once this node is idle." + release + tail;
  return "/update — refused: " + (payload.observed || payload.error || "no reason given") + release + tail;
}

// ---- the update banner: ONE line in the composer and a badge, never a transcript row ---------------
//
// The node answers `POST /update {"check": true}` with `banner` (`lua/core/update_banner.lua`): the
// installed commit against the newest `node-<sha12>` release of this repository, computed from a
// fifteen-minute cache. The sentence is the node's, in the node's wording, so the CLI, its footer and
// this page cannot drift: `banner.line` is already `Update available (<sha>): run wa update or /update`.
// A node that predates `banner` still answers with the tag-based `release`, and that keeps its wording.
//
// It is never a transcript row: the transcript is the conversation, and a fact about the install that
// interleaves with messages is a row nobody can scroll past. It is also never an overlay. It used to be
// a `position: fixed` toast as well, and on the chat page that box drew on top of the composer's text
// area and the divider under it - one sentence on two surfaces, one of them covering what the reader
// was typing (operator, 10/11). The session-status-content row is now the single in-page surface: it
// takes its own line under the text area and pushes nothing out of place. The badge in the topbar
// stays until the node runs the release (the next load recomputes `state` from the current record).

function updateBannerText(payload) {
  if (!payload || typeof payload !== "object") return "";
  const banner = payload.banner;
  if (banner && banner.state === "behind") {
    if (typeof banner.line === "string" && banner.line) return banner.line;
    const sha = banner.latest && banner.latest.sha12 ? String(banner.latest.sha12) : "";
    return "Update available" + (sha ? " (" + sha + ")" : "") + ": run wa update or /update";
  }
  if (!banner && payload.release && payload.release.state === "behind") {
    return "Update available — " + (payload.release.message || "a newer release is published") + ". Run /update to install it.";
  }
  return "";
}

// The badge is the standing way to act on the sentence, so it acts: the same request `/update` makes.
function paintUpdateBadge(text) {
  let badge = document.querySelector("[data-update-badge]");
  if (!badge) {
    const topbar = document.querySelector("#dragbar .topbar-actions") || document.getElementById("dragbar");
    if (!topbar || typeof document.createElement !== "function") return;
    badge = document.createElement("button");
    badge.type = "button";
    badge.className = "topbar-btn update-badge";
    badge.dataset.updateBadge = "available";
    badge.textContent = "update";
    badge.addEventListener("click", () => { void updateNode(); });
    (typeof topbar.append === "function" ? topbar : document.body).append(badge);
  }
  badge.title = text;
  badge.setAttribute("aria-label", text);
}

// Draw both, or clear both when the node is current. Called once per load: the node's cache is the
// fifteen-minute clock, and the next load recomputes the state from the *current* install record, so the
// indicator disappears as soon as the node runs the release. Returns the text it drew ("" when none).
function applyUpdateBanner(payload) {
  const text = updateBannerText(payload);
  sessionStandingNotice = text;
  paintSessionContent();
  if (!text) {
    const badge = document.querySelector("[data-update-badge]");
    if (badge) badge.remove();
    return "";
  }
  paintUpdateBadge(text);
  return text;
}

// ---- session-status-content: the notice's own line above the status bar ---------------------------
//
// The composer footer (the account, context and model chips) is this page's status bar, and the same
// sentence the CLI puts in its session-status-content area goes directly above it here: ONE yellow
// line, the footer's own controls untouched and left where they were. Victor's 08/11 position spec is
// why the line is inserted before the footer rather than above the text area: below the CLI's text
// area and above its session status bar, and the window's order (textarea, notice, status bar) is what
// both surfaces implement (`lua/core/cli_view.lua`, `rust/wa-term/src/terminal_editor.rs`,
// `docs/RELEASE-UPDATE.md`):
//
//   * empty is no row at all - the element is removed, so there is never a blank gap above the
//     status bar when this node is current;
//   * one line, never wrapped: a narrow window ellipsises it (CSS `text-overflow`), the same
//     promise the CLI's `clip` keeps for the same sentence;
//   * this row is the ONLY in-page surface for it - there is no floating toast beside it, because a
//     box pinned to the window's bottom edge lands on the text area and its divider;
//   * it is the standing state, and it comes back on the next load until the node runs the release.
// The document is not required to carry `.composer` (a page or a test with no chat shell): then there
// is nowhere to put the line and nothing is drawn - the badge is unaffected.
//
// Two producers, one row. The update notice is the standing text; `updating…` REPLACES it while this
// window's node is away being replaced, because that is the thing happening now and a page that keeps
// saying "a new release is published" during the install is telling the reader the wrong fact. The CLI
// draws the same sentence on the same row while it waits to re-exec into a new build
// (`lua/core/cli_restart.lua`), so both surfaces name the same gap in the same words.
let sessionStandingNotice = "";
let sessionUpdating = "";
function paintSessionContent() {
  const standing = sessionUpdating || sessionStandingNotice;
  if (standing) return paintSessionNotice(standing);
  // Nothing about the node to say, so there is no row: a running tool call says what it is doing
  // inside its own topic, and this row is not its to take (Victor, 2026-11-10).
  return paintSessionNotice("");
}

// The long call's sentence: recomputed from `toolRow` and handed to the call's own topic by
// `refreshOperationProgress`. A call under two seconds says nothing here - the topic's own clock
// already says it is running.
function toolCallSentence() {
  if (!toolRow) return "";
  const now = Date.now();
  const elapsed = (now - toolRow.startedAt) / 1000;
  const silent = (now - toolRow.lastChangeAt) / 1000;
  if (elapsed < TOOL_MIN_SECONDS) { toolRow.text = ""; return ""; }
  // Its detail comes from the newest line the operation wrote, and the bar must not outlive the
  // build: `toolProgressDetail` recognizes a dialect only in the newest four lines the caller kept, so
  // a `cargo test` that has finished compiling shows its results rather than a frozen 143/412
  // (`wa-tool-progress`'s `RECENT`, the same rule).
  toolRow.text = toolScrub(toolRowText(toolRow.tool, elapsed, toolRowDetail(toolRow), silent));
  toolRow.stalled = silent >= TOOL_STALL_SECONDS;
  return toolRow.text;
}
// The call is over: its line goes now, not on a timer - the operation's own record said so.
function clearToolProgress() {
  if (!toolRow) return null;
  toolRow = null;
  if (trace && typeof trace.setProgress === "function") trace.setProgress("");
  return null;
}
// `"updating…"` while an install is in progress and the node has not answered yet; empty to clear. It
// never outlives the answer: `applyUpgradeState`/`recoverAfterNodeReturn` clear it on the recovery edge,
// and a page that kept saying "updating" after the node was back would be a lie nothing could clear.
const UPDATING_TEXT = "updating…";
function paintUpdating(on) {
  sessionUpdating = on ? UPDATING_TEXT : "";
  document.body.classList.toggle("node-updating", !!on);
  return paintSessionContent();
}
function paintSessionNotice(text, kind) {
  const row = document.querySelector("[data-session-status-content]");
  if (!text) {
    if (row) row.remove();
    return null;
  }
  const classes = "session-status-content";
  if (row) {
    if (row.textContent !== text) row.textContent = text;
    if (row.className !== classes) row.className = classes;
    row.dataset.sessionStatusContent = kind || "notice";
    return row;
  }
  const form = document.querySelector(".composer");
  if (!form || typeof document.createElement !== "function") return null;
  const line = document.createElement("div");
  line.className = classes;
  line.dataset.sessionStatusContent = kind || "notice";
  line.setAttribute("role", "status");
  line.setAttribute("aria-live", "polite");
  line.textContent = text;
  const footer = form.querySelector(".composer-footer");
  if (footer && typeof form.insertBefore === "function") form.insertBefore(line, footer);
  else form.append(line);
  return line;
}

// Ask once, after the first paint rather than in front of it - the same shape as Pi's startup version
// check, which is started and not awaited. Nothing is queued here: the check route is read-only, so a
// window reload can never install anything.
async function showUpdateBanner() {
  if (!chatSession) return;
  try {
    const response = await apiFetch("update", {
      method: "POST",
      headers: apiHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ check: true }),
    });
    const payload = await response.json();
    applyUpdateBanner(payload);
  } catch (error) {
    // Never a visible error: an unreachable feed is `unknown`, and a banner that turns a failed check
    // into a fault trains the reader to ignore banners.
  }
}

// `/efficiency_report`: what the last model call sent and cost, read from the harness ledger.
//
// `/hooks`: what hook points and mods are active on this node and what the last hook did. A read of
// the node's own config (`POST /jobs {action:"hooks"}`, the same route the inventory panel uses), so
// it spends no model call and changes no thread. Names, event names and outcomes are rendered as
// text; a hook's payload, a prompt and its output are not printed here.
let hooksReportRead = null;
async function hooksReport() {
  const panel = document.createElement("pre");
  panel.className = "efficiency-report";
  panel.textContent = "/hooks — reading the node's hook configuration…";
  messages.append(panel);
  pin();
  const key = (activeNode || "") + "|" + (chatSession || "");
  const read = hooksReportRead?.key === key
    ? hooksReportRead.promise
    : (() => {
        const pending = { key, promise: null };
        pending.promise = (async () => {
          try {
            const response = await apiFetch("jobs", { method: "POST",
              headers: apiHeaders({ "Content-Type": "application/json" }),
              body: JSON.stringify({ action: "hooks" }) });
            return await response.json();
          } finally { if (hooksReportRead === pending) hooksReportRead = null; }
        })();
        hooksReportRead = pending;
        return pending.promise;
      })();
  try {
    const payload = await read;
    if (!payload || payload.error) throw new Error((payload && (payload.detail || payload.error)) || "no answer");
    panel.textContent = String(payload.report || "(no hooks configured on this node)");
    panel.dataset.state = "current";
  } catch (error) {
    panel.textContent = "/hooks could not be read: " + String(error && error.message || error);
    panel.dataset.state = "refused";
  }
  pin();
}

// /keybindings: the console's keys from the node, this window's from its own table.
//
// The console half is not written in JavaScript and never could be: it is the table the editor, the
// slash menu, the transcript, a panel, the pointer and the reader thread dispatch on
// (rust/wa-term/src/keymap.rs), read through the node's `/keybindings` route, which formats the same
// rows the CLI's `/keybindings` prints. The window half is WINDOW_KEYS, the table its own handlers
// read. Both halves are generated, so neither can list a key its surface does not obey.
async function keybindingsReport() {
  const panel = document.createElement("pre");
  panel.className = "efficiency-report";
  panel.textContent = "/keybindings — reading the console's key table…";
  messages.append(panel);
  pin();
  let console_part = "";
  try {
    const response = await apiFetch("keybindings", { headers: apiHeaders() });
    const payload = await response.json();
    panel.dataset.state = payload && payload.error ? "refused" : "current";
    console_part = payload && payload.error
      ? "the console's keys could not be read: " + String(payload.detail || payload.error)
      : String(payload && payload.text || "");
  } catch (error) {
    panel.dataset.state = "refused";
    console_part = "the console's keys could not be read: " + String(error && error.message || error);
  }
  panel.textContent = (console_part ? console_part + "\n\n" : "") + windowKeyList();
  pin();
}

// The window has no Lua, so it cannot build the report itself: it asks the node's read route,
// which runs the same deterministic report the CLI's `/efficiency_report` prints. No model call
// is spent. The answer is preformatted, so it goes in a <pre> rather than a one-line notice.
async function efficiencyReport() {
  const panel = document.createElement("pre");
  panel.className = "efficiency-report";
  panel.textContent = "/efficiency_report — reading the harness ledger…";
  messages.append(panel);
  pin();
  try {
    const response = await apiFetch("efficiency?session_id=" + encodeURIComponent(chatSession), { headers: apiHeaders() });
    const payload = await response.json();
    if (payload && payload.error) {
      panel.textContent = "/efficiency_report: " + payload.error;
      panel.dataset.state = "refused";
    } else {
      panel.textContent = (payload && payload.text) || "(empty report)";
      panel.dataset.state = "current";
    }
  } catch (error) {
    panel.textContent = "/efficiency_report could not be read: " + String(error);
    panel.dataset.state = "refused";
  }
  pin();
}

// Start a thread with nothing in it.
//
// Nothing is deleted. The thread being left behind is still in the ledger and still listed in the
// engine view, which is why the notice says so: an empty transcript with no explanation reads as
// "the work is gone", and it is not.
function showNewThreadNotice() {
  const notice = document.createElement("div");
  notice.className = "thread-notice";
  notice.textContent = "new session — nothing from the previous thread carries over here. " +
    "That thread is unchanged and still listed in the engine view.";
  messages.append(notice);
}

function newThread() {
  detachConversationView();
  rememberSession(newId());
  rememberBlankSession(chatSession);
  repaintMessages([]);
  clearStatus();
  showNewThreadNotice();
  setEngine(false);
  refreshMeta();
  pin();
}

// `/` opens the list; anything else typed after it filters. A newline ends the command line and
// closes it, so a message that merely starts with a slash is not trapped.
function commandMatches(value) {
  if (value[0] !== "/" || value.includes("\n")) return [];
  let typed = value.slice(1).trim().toLowerCase();
  if(typed.startsWith('ochestration'))typed='orchestration'+typed.slice('ochestration'.length);
  return COMMANDS.filter((command) => command.name.slice(1).startsWith(typed));
}

// The exact spelling of a command, independent of the menu's open/closed state. `/merge all` is one
// command name, so the whole trimmed line has to match; `/update please` is a message, not a command.
function exactCommand(value) {
  const text = String(value || "").trim();
  if (!text.startsWith("/")) return null;
  return COMMANDS.find((command) => command.name === text) || null;
}

function syncCommands() {
  const matches = commandMatches(input.value);
  if (!matches.length) { commandMenu.close(); return; }
  const rect = input.getBoundingClientRect();
  commandMenu.items = matches.map((command) => ({
    label: `${command.name}  —  ${command.hint}`,
    action: () => {
      // The draft as it stands (with the command typed in it) is what Ctrl+Z comes back to, so
      // the command is pushed *before* the text is taken away.
      pushDraft();
      input.value = "";
      draftNow = snapshotDraft();
      autosize();
      command.run();
    },
  }));
  commandMenu.openAt(rect.left, rect.top, { above: true, inset: 5 });
  // The first match is chosen before any arrow key is pressed, so the list shows what Enter is
  // about to do instead of waiting to be told.
  commandMenu.move(1);
}
input.addEventListener("input", () => {syncCommands();if(commandMatches(input.value).some(command=>command.name==='/orchestration'))void readOrchestrationMode();});
input.addEventListener("focus", syncCommands);
window.addEventListener("resize", () => requestAnimationFrame(autosize));

messages.addEventListener("click", (event) => {
  const prompt = event.target?.dataset?.prompt;
  if (prompt) send(prompt);
});

// ---- status balloon (provider + model + usage) ---------------------------
statusBtn.addEventListener("click", () => {
  balloon.toggle();
  statusBtn.setAttribute("aria-expanded", String(balloon.open));
  if (balloon.open) {
    metadataPaintKeys.clear();
    refreshNodes();
    refreshMeta();
    renderControls();
    renderContext();
    renderLimits();
    renderUsage();
    renderPopFoot();
  }
});
balloon.addEventListener("close", () => statusBtn.setAttribute("aria-expanded", "false"));
providerSelect.addEventListener("change", () => setProvider(providerSelect.value)
  .catch((error) => { settingsError.textContent = "the change could not be sent: " + String(error); }));
modelSelect.addEventListener("change", () => setModel(modelSelect.value)
  .catch((error) => { settingsError.textContent = "the change could not be sent: " + String(error); }));
reasoningSelect.addEventListener('change',()=>post('reasoning',reasoningSelect.value).catch(error=>{settingsError.textContent=String(error);}));
harnessStatus.addEventListener('export',async event=>{
  settingsError.textContent='Exporting recorded events…';
  try {
    const id=event.detail.scope==='node' ? '*' : settings.observability.session_id;
    const since=Math.floor(Date.now()/1000)-172800, events=[];
    let cursor=0, page;
    do {
      const query=new URLSearchParams({id,cursor:String(cursor),since:String(since)});
      page=await (await apiFetch('observability/events?'+query,{headers:apiHeaders()})).json();
      if (page.error) throw new Error(page.error);
      events.push(...page.events);
      if (page.has_more && page.next_cursor<=cursor) throw new Error('export cursor did not advance');
      cursor=page.next_cursor;
    } while (page.has_more);
    const data={schema_version:1,exported_at:new Date().toISOString(),scope:event.detail.scope,
      since:event.detail.scope==='node' ? since : null,node:page.node_name,runtime:page.runtime,events};
    const url=URL.createObjectURL(new Blob([JSON.stringify(data,null,2)],{type:'application/json'}));
    const a=document.createElement('a'); a.href=url; a.download='wasm-harness-'+event.detail.scope+'-'+Date.now()+'.json';
    a.click(); setTimeout(()=>URL.revokeObjectURL(url),1000);
    settingsError.textContent=`Exported ${events.length} events. No task-quality judgment included.`;
  } catch(error) { settingsError.textContent='Export failed: '+String(error); }
});
nodeSelect.addEventListener("change", async () => {
  const value = nodeSelect.value;
  const local = nodeList.find((node) => node.name === value && node.local_node && node.kind === "host");
  rememberNode(local ? "" : value);
  localStorage.setItem("wa-node", activeNode);
  await refreshMeta();
  renderControls();
});

// ---- voice input and reply speech ----------------------------------------
// Push-to-talk is three device-local choices: whether replies are spoken, whether a final
// transcript is sent and listening resumes (keep listening), and which language both the
// recognizer and the chosen voice speak. None of them belong to the node, so they live in
// this window's storage beside the mic. Dictation still only appends to the composer;
// auto-send is opt-in and goes through the shell's own submit path, never a second one.
const VOICE_MUTED_KEY = "wa-voice-muted";
const VOICE_KEEP_KEY = "wa-voice-keep";
const VOICE_LANG_KEY = "wa-voice-lang";
const voiceSettingsButton = document.getElementById("voice-settings");
const voiceBalloon = document.getElementById("voice-balloon");
const voiceSpeak = document.getElementById("voice-speak");
const voiceKeep = document.getElementById("voice-keep");
const voiceLangInput = document.getElementById("voice-lang");
const voiceNote = document.getElementById("voice-note");

function voiceStorage(key, fallback) {
  try { const value = localStorage.getItem(key); return value === null ? fallback : value; } catch (error) { return fallback; }
}
function voiceStorageSet(key, value) {
  try { localStorage.setItem(key, value); } catch (error) { /* device storage is optional */ }
}
function defaultVoiceLanguage() { return navigator.language || "en-US"; }
let voiceMuted = voiceStorage(VOICE_MUTED_KEY, "0") === "1";
let voiceKeepListening = voiceStorage(VOICE_KEEP_KEY, "0") === "1";
let voiceLanguage = voiceStorage(VOICE_LANG_KEY, "") || defaultVoiceLanguage();
let voiceSpeaking = false;
let voiceLastAnswer = "";
let voiceResumeListening = false;
let voiceSpeechGuard = null;
let voiceControlsWired = false;

function voiceSynthesis() {
  const synth = window.speechSynthesis;
  return synth && typeof synth.speak === "function" ? synth : null;
}
function voiceSpeechAvailable() {
  return !!voiceSynthesis() && typeof window.SpeechSynthesisUtterance === "function";
}

// The one thing a reader hears is the final answer's prose. Fenced blocks are code, and a
// link's destination or a heading's hashes are punctuation for the eye, not the ear.
function speakableProse(text) {
  return String(text || "")
    .replace(/```[\s\S]*?(?:```|$)/g, " ")
    .replace(/!\[[^\]]*\]\([^)]*\)/g, " ")
    .replace(/\[([^\]]+)\]\([^)]*\)/g, "$1")
    .replace(/^\s{0,3}#{1,6}\s*/gm, "")
    .replace(/^\s{0,3}[-*+]\s+/gm, "")
    .replace(/`([^`]+)`/g, "$1")
    .replace(/<[^>]+>/g, " ")
    .replace(/[*_~]{1,3}/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

// A voice is chosen for the configured language, never by leaving the browser's default
// in place: speaking English prose with a French voice is a wrong answer, not a fallback.
function voiceMatchesLanguage(voiceLang, wanted) {
  const voice = String(voiceLang || "").toLowerCase().replace(/_/g, "-");
  const want = String(wanted || "").toLowerCase().replace(/_/g, "-");
  if (!voice || !want) return false;
  return voice === want || (voice.split("-")[0] === want.split("-")[0]);
}
function matchingVoice() {
  const synth = voiceSynthesis();
  if (!synth || typeof synth.getVoices !== "function") return null;
  try {
    return (synth.getVoices() || []).find((voice) => voiceMatchesLanguage(voice.lang, voiceLanguage)) || null;
  } catch (error) { return null; }
}

function renderVoiceControls() {
  const canListen = !!recognition;
  const canSpeak = voiceSpeechAvailable();
  micButton.disabled = !canListen;
  micButton.classList.toggle("listening", recognizing);
  micButton.classList.toggle("speaking", voiceSpeaking);
  micButton.setAttribute("aria-pressed", recognizing ? "true" : "false");
  micButton.dataset.voiceState = voiceSpeaking ? "speaking" : recognizing ? "listening" : "idle";
  const label = voiceSpeaking ? "Reply speaking — tap to interrupt"
    : recognizing ? "Listening — tap to stop"
    : canListen ? "Talk with voice" : "Voice input is not available in this browser";
  micButton.setAttribute("aria-label", label);
  micButton.title = label;
  if (voiceSpeak) {
    voiceSpeak.checked = !voiceMuted;
    voiceSpeak.disabled = !canSpeak;
  }
  if (voiceKeep) {
    voiceKeep.checked = voiceKeepListening;
    voiceKeep.disabled = !canListen;
  }
  if (voiceSettingsButton) {
    const settingsLabel = canSpeak ? "Voice settings" : "Voice settings — reply speech is unavailable in this browser";
    voiceSettingsButton.setAttribute("aria-label", settingsLabel);
    voiceSettingsButton.title = settingsLabel;
    voiceSettingsButton.classList.toggle("voice-unavailable", !canSpeak);
  }
  if (voiceNote && !canSpeak) voiceNote.textContent = "Reply speech is not available in this browser.";
  else if (voiceNote && canSpeak && voiceNote.textContent === "Reply speech is not available in this browser.") voiceNote.textContent = "";
}

// Speech ends one of two ways: the utterance finishes, or the guard says it has had long
// enough (a backgrounded synthesis engine can stop without an end event). Either way the
// resume runs once.
function finishVoiceTurn() {
  clearTimeout(voiceSpeechGuard);
  voiceSpeechGuard = null;
  if (!voiceResumeListening) return;
  voiceResumeListening = false;
  if (!voiceKeepListening || !recognition || voiceSpeaking) return;
  startVoiceListening();
}

function speakReply(text) {
  const synth = voiceSynthesis();
  const Utterance = window.SpeechSynthesisUtterance;
  const spoken = speakableProse(text);
  if (!synth || typeof Utterance !== "function" || voiceMuted || !spoken) { finishVoiceTurn(); return; }
  let voicesTried = 0;
  const attempt = () => {
    const voice = matchingVoice();
    if (!voice && voicesTried++ === 0 && !(synth.getVoices?.() || []).length) {
      // Most browsers load the voice list asynchronously; ask once when it arrives.
      let settled = false;
      const retry = () => {
        if (settled) return;
        settled = true;
        try { synth.removeEventListener?.("voiceschanged", retry); } catch (error) { /* optional */ }
        attempt();
      };
      try { synth.addEventListener?.("voiceschanged", retry); } catch (error) { /* optional */ }
      setTimeout(retry, 1000);
      return;
    }
    if (!voice) {
      const message = "No installed voice speaks " + voiceLanguage + " — the reply was not spoken.";
      if (voiceNote) voiceNote.textContent = message;
      chatShell.warning.setNotice("voice", message);
      finishVoiceTurn();
      return;
    }
    try { synth.cancel(); } catch (error) { /* nothing to cancel */ }
    const utterance = new Utterance(spoken);
    utterance.voice = voice;
    utterance.lang = voice.lang || voiceLanguage;
    utterance.onstart = () => { voiceSpeaking = true; renderVoiceControls(); };
    const end = () => {
      if (!voiceSpeaking) return;
      voiceSpeaking = false;
      renderVoiceControls();
      finishVoiceTurn();
    };
    utterance.onend = end;
    utterance.onerror = end;
    voiceSpeaking = true;
    renderVoiceControls();
    // A synthesis engine that never reports completion must not hold listening hostage.
    voiceSpeechGuard = setTimeout(end, Math.max(4000, spoken.length * 90));
    try { synth.speak(utterance); } catch (error) { end(); }
  };
  attempt();
}

function stopVoiceSpeech() {
  clearTimeout(voiceSpeechGuard);
  voiceSpeechGuard = null;
  voiceSpeaking = false;
  voiceResumeListening = false;
  try { voiceSynthesis()?.cancel?.(); } catch (error) { /* nothing to cancel */ }
  renderVoiceControls();
}

// The run's completion is the only thing that may speak. A reply event stores its final
// prose; `done` (or a non-streamed reply) is where the run is actually complete.
function voiceRunSettled() {
  if (replayingMessages) return;
  const answer = voiceLastAnswer;
  voiceLastAnswer = "";
  voiceResumeListening = voiceKeepListening && !!recognition;
  if (!answer) { finishVoiceTurn(); return; }
  speakReply(answer);
}

function startVoiceListening() {
  if (!recognition || recognizing || voiceSpeaking) return;
  voicePrefix = input.value ? input.value + " " : "";
  try { recognition.start(); } catch (error) { /* already started, or the browser refused */ }
}

function submitVoiceTranscript(text) {
  if (!text.trim()) return;
  if (composerBusy()) {
    setStatus("Voice text left in the composer — a run is already active");
    return;
  }
  if (input.value !== text) { input.value = text; autosize(); }
  chatShell.form.requestSubmit();
}

function setupVoice() {
  const Recognition = window.SpeechRecognition || window.webkitSpeechRecognition;
  recognition = null;
  if (voiceLangInput) {
    voiceLangInput.value = voiceLanguage;
    voiceLangInput.placeholder = defaultVoiceLanguage();
  }
  if (Recognition) {
    recognition = new Recognition();
    recognition.continuous = false;
    recognition.interimResults = true;
    recognition.lang = voiceLanguage;
    recognition.onstart = () => { recognizing = true; renderVoiceControls(); };
    const stop = () => { recognizing = false; renderVoiceControls(); };
    recognition.onend = stop;
    recognition.onerror = (event) => {
      stop();
      if (event && event.error && event.error !== "aborted") {
        setStatus("Voice input stopped: " + event.error);
      }
    };
    recognition.onresult = (event) => {
      let transcript = "";
      let finalTranscript = "";
      const results = event.results || [];
      for (let index = 0; index < results.length; index++) {
        const result = results[index];
        const piece = result && result[0] ? String(result[0].transcript || "") : "";
        transcript += piece;
        if (result && result.isFinal) finalTranscript += piece;
      }
      input.value = voicePrefix + transcript;
      autosize();
      const last = results[results.length - 1];
      if (voiceKeepListening && finalTranscript.trim() && last && last.isFinal) {
        recognition.stop();
        submitVoiceTranscript(voicePrefix + finalTranscript.trim());
      }
    };
  }
  // The button is the listener's toggler; assigning the handler (rather than adding one)
  // keeps a re-setup - the UI probe does one - from stacking a second handler on it.
  micButton.onclick = () => {
    if (voiceSpeaking) stopVoiceSpeech();
    if (!recognition) return;
    if (recognizing) { recognition.stop(); return; }
    startVoiceListening();
  };
  if (voiceSettingsButton && voiceBalloon) {
    voiceSettingsButton.onclick = () => {
      voiceBalloon.toggle();
      voiceSettingsButton.setAttribute("aria-expanded", String(voiceBalloon.open));
    };
    voiceBalloon.onclose = () => voiceSettingsButton.setAttribute("aria-expanded", "false");
  }
  if (!voiceControlsWired) {
    voiceControlsWired = true;
    voiceSpeak?.addEventListener("change", () => {
      voiceMuted = !voiceSpeak.checked;
      voiceStorageSet(VOICE_MUTED_KEY, voiceMuted ? "1" : "0");
      if (voiceMuted) stopVoiceSpeech();
      renderVoiceControls();
    });
    voiceKeep?.addEventListener("change", () => {
      voiceKeepListening = voiceKeep.checked;
      voiceStorageSet(VOICE_KEEP_KEY, voiceKeepListening ? "1" : "0");
      renderVoiceControls();
    });
    voiceLangInput?.addEventListener("input", () => {
      const value = voiceLangInput.value.trim();
      voiceLanguage = value || defaultVoiceLanguage();
      voiceStorageSet(VOICE_LANG_KEY, value);
      if (recognition) recognition.lang = voiceLanguage;
      renderVoiceControls();
    });
  }
  renderVoiceControls();
}

// ---- file append ---------------------------------------------------------
// The intake itself - §11's two kinds, the accepted image types, reading a file and building its chip
// - is the shared shell's, because a child pane appends files the same way. What stays here is what
// only the main chat knows: the draft's undo step and the words the status line uses.

async function addFiles(files) {
  // One snapshot for the whole batch: undoing a three-file drop one file at a time would make Ctrl+Z
  // feel broken. Captured before the first await, so a slow read still leaves the pre-drop state.
  const before = snapshotDraft();
  const generation = draftGeneration;
  // The app's own rule for "this read belongs to a draft that no longer exists", handed to the shell
  // so a file cannot land in the composer after the prompt it belonged to has gone out.
  const receipt = await chatShell.addFiles(files, () => generation === draftGeneration);
  if (receipt.refused > 0) {
    setStatus(`${receipt.refused} image(s) skipped - only png, jpeg, webp and gif are accepted`);
  }
  // Successful attachment intake is shown by the cards, never by a run status/timer.
  // The draft moved on while a file was in flight. A file the reader attached that quietly does not
  // appear is worse than one that explains why it did not.
  if (receipt.stale.length > 0) {
    setStatus(`the draft was sent while ${receipt.stale[0]} was reading - it was not attached`);
  }
  // Only record a step if the batch actually changed something: a refused-only drop must not add an
  // undo entry that appears to do nothing.
  if (receipt.added > 0 && !sameDraft(before, snapshotDraft())) {
    draftUndo.push(before);
    if (draftUndo.length > DRAFT_LIMIT) draftUndo.shift();
    draftRedo = [];
    draftNow = snapshotDraft();
  }
  syncUndoButtons();
  return receipt;
}

// The shell owns the intake - the attach button, a paste, a drop - and announces what it took.
chatShell.addEventListener("chat-files", (event) => { addFiles(event.detail.files); });
// A chip removed by hand is worth undoing: the shell says so *before* it changes the list.
chatShell.addEventListener("chat-attachments", (event) => { if (event.detail.action === "remove") pushDraft(); });

// ---- account -------------------------------------------------------------
function initials(name) {
  return (name || "?").trim().slice(0, 2);
}

// The account picture, if one was chosen. It replaces the initials inside the same rounded icon,
// so the pill keeps its shape either way. Kept in localStorage: it belongs to this window's
// reader rather than to the node, and nothing here is worth a server round trip.
const AVATAR_KEY = "wa-avatar";

function accountPicture() {
  try { return localStorage.getItem(AVATAR_KEY) || ""; } catch (error) { return ""; }
}

function renderAvatar(name) {
  const picture = accountPicture();
  userAvatar.replaceChildren();
  if (picture) {
    const image = document.createElement("img");
    image.className = "user-avatar-img";
    image.src = picture;
    image.alt = "";
    userAvatar.append(image);
    userAvatar.classList.add("has-picture");
    return;
  }
  userAvatar.classList.remove("has-picture");
  userAvatar.textContent = initials(name);
}

function renderUser() {
  syncProviderEntryScope();
  const user = me.user || { name: "guest" };
  renderAvatar(user.name || user.id);
  // The tooltip names the *node*, because that is what this window is at, and how much it may do
  // there. The account name is the same for everyone on a local-first node, so it said nothing.
  const tools = (me.tools || []).length;
  userBtn.title = "Signed in as " + (settings.node_name || "this node") + " · " + tools + " tools";
  userBtn.setAttribute("aria-label", userBtn.title);
  userBtn.classList.toggle("local", me.role !== "master");
}

async function refreshMe() {
  try {
    const response = await apiFetch("me", { headers: apiHeaders() });
    const payload = await response.json();
    if (payload.error) return false;
    me = payload;
    renderUser();
    return true;
  } catch (error) {
    // Report rather than swallow: the caller decides whether to retry.
    return false;
  }
}

async function pickPicture() {
  const input = document.createElement("input");
  input.type = "file";
  input.accept = "image/*";
  input.addEventListener("change", async () => {
    const file = (input.files || [])[0];
    if (!file) return;
    try {
      localStorage.setItem(AVATAR_KEY, await squareThumbnail(file));
      renderUser();
    } catch (error) {
      setStatus("could not read that picture: " + error);
    }
  });
  input.click();
}

function clearPicture() {
  try { localStorage.removeItem(AVATAR_KEY); } catch (error) { /* nothing to remove */ }
  renderUser();
}

// Downscaled before it is stored: this lives in localStorage, the icon is 20px, and an unshrunk
// photo would both fill the quota and be thrown away by the display. Square and centre-cropped,
// so the round icon does not squash it.
async function squareThumbnail(file, size = 200) {
  const bitmap = await createImageBitmap(file);
  const side = Math.min(bitmap.width, bitmap.height);
  const canvas = document.createElement("canvas");
  canvas.width = size;
  canvas.height = size;
  const context = canvas.getContext("2d");
  context.drawImage(bitmap, (bitmap.width - side) / 2, (bitmap.height - side) / 2, side, side, 0, 0, size, size);
  bitmap.close();
  return canvas.toDataURL("image/jpeg", 0.85);
}

// Switch Node: which node this window talks to, and therefore where work happens. It belongs with
// the other identity controls rather than in the provider balloon, which is about the model.
function switchNodeControl() {
  const row = document.createElement("div");
  row.className = "menu-item muted menu-node";
  const label = document.createElement("span");
  label.className = "menu-node-label";
  label.textContent = "switch node";
  // Draw what is known, then ask. The node list used to be fetched only when the engine's nodes
  // topic was opened, so this row would have been an empty box for anyone who had not been there
  // - a control that does nothing until you have already done something else.
  renderNodeSelect();
  refreshNodes();
  row.append(label, nodeSelect);
  return row;
}

function openUserMenu() {
  // Three things about this window's identity, and nothing else: who the node is, what it looks
  // like, and which node it is. The binding line that used to open this balloon said
  // "master · master" and told nobody anything.
  const items = [
    // Who this window is talking to, and what that node calls itself.
    { element: nodeControl() },
    { label: "Change Picture", action: () => pickPicture() },
  ];
  // Offered only when there is one to remove, so the balloon does not grow a row that does
  // nothing - but offered, because a picture with no way back is a trap.
  if (accountPicture()) items.push({ label: "Remove Picture", action: () => clearPicture() });
  items.push({ element: switchNodeControl() });
  // Open with what is already known: the node control has nothing to wait for, and a balloon
  // that appears only after a round trip feels broken when the round trip is slow.
  userMenu.items = items;
  const rect = userBtn.getBoundingClientRect();
  userMenu.openAt(rect.left, rect.top, { above: true, inset: 5 });
  userBtn.setAttribute("aria-expanded", "true");
}

// Compare only each view's dependencies. An unchanged response never replaces option
// nodes, expanded diagnostic sections, or text the reader is selecting.
const metadataPaintKeys=new Map();
function renderMetadataParts() {
  const parts=[
    ['user',[me,settings.node_name],renderUser],
    ['chip',[runStepScope(),settings.model,settings.context_limit,settings.observability?.last_request?.model,settings.observability?.last?.normalized?.prompt,contextFacts()],updateChip],
  ];
  if(balloon.open) parts.push(
    ['controls',[settings.providers,settings.provider,settings.model,settings.reasoning,settings.model_error,me.role],renderControls],
    ['context',[runStepScope(),contextFacts()],renderContext],
    ['limits',[settings.limits,settings.limits_error,Math.floor(Date.now()/60000)],renderLimits],
    ['usage',[settings.observability,settings.provider,settings.model,settings.output_limit,settings.compact_trigger,settings.compact_reserve,settings.compact_keep,settings.reasoning],renderUsage],
    ['foot',[settings.provider,settings.base_url,settings.database],renderPopFoot]);
  for(const [key,facts,draw] of parts){
    const signature=JSON.stringify(facts);
    if(metadataPaintKeys.get(key)===signature)continue;
    draw();metadataPaintKeys.set(key,signature);
  }
}
// Same-origin windows announce invalidation only, never settings, auth or payloads.
// Live run SSE already carries completion/change events; idle reads remain a fallback.
let metadataChannel=null;
try {
  if(typeof BroadcastChannel==='function') {
    metadataChannel=new BroadcastChannel('wa-ui-invalidation-v1');
    metadataChannel.onmessage=(event)=>{
      if(event.data?.node!==activeNode)return;
      metadataRefreshedAt=0;
      if(uiVisible())void ensureMeta();
    };
  }
}catch(error){ /* periodic reads remain authoritative when unavailable */ }
function notifyMetadataChange() { metadataChannel?.postMessage({node:activeNode}); }
let metadataRefresh = null;
let metadataRefreshedAt = 0;
let metadataRetryAt = 0;
let metadataFailures = 0;
async function refreshMeta() {
  const key = activeNode + ":" + chatSession + ":" + conversationEpoch;
  if (metadataRefresh?.key === key) return metadataRefresh.promise;
  // Direct settings/open-panel/settlement reads still bypass idle scheduling.
  const pending = {key, promise: refreshMetaOnce()};
  metadataRefresh = pending;
  try { return await pending.promise; }
  finally { if (metadataRefresh === pending) metadataRefresh = null; }
}
async function refreshMetaOnce() {
  const target = chatSession;
  const epoch = conversationEpoch;
  const node = activeNode;
  try {
    const query=new URLSearchParams({session_id:target});
    if (activeNode) query.set('node',activeNode);
    const response = await apiFetch("models?"+query, { headers: apiHeaders() });
    const payload = await response.json();
    // A slower response for the thread we just left must not replace the selected thread's usage
    // and observability metadata. The new selection starts its own refresh.
    if (chatSession !== target || conversationEpoch !== epoch || activeNode !== node) return false;
    if (!response.ok) throw new Error(payload.error || "HTTP " + response.status);
    acceptSettings(payload);
    metadataFailures = 0;
    metadataRetryAt = 0;
    metadataRefreshedAt = Date.now();
    updateNodeLabel(settings.node_name, settings.node_worktree);
    // The account tooltip names the node, so it follows the same payload.
    renderMetadataParts();
    // A timed-out write can apply after the immediate reconciliation read.
    // Keep its note tied to the newly observed state on later refreshes too.
    renderSettingsReconciliation(true);
    // WHAT: the topbar header names the node, never the model.
    // WHY: every chat keeps exactly one model label and it lives at the composer row's far-right;
    // the main chat's header used to repeat it here (node · model).
    setText(meta, activeNode || '');
    return true;
  } catch (error) {
    if (chatSession !== target || conversationEpoch !== epoch || activeNode !== node) return false;
    metadataFailures += 1;
    metadataRetryAt = Date.now() + Math.min(30000, 500 * (2 ** Math.min(metadataFailures - 1, 6)));
    // The chat may still be healthy. A catalogue failure must describe only
    // this read, and the watch loop retries it without blocking the transcript.
    meta.textContent = "model info unavailable · retrying (" + String(error.message || error) + ")";
    // A metadata outage must not turn the context-only trigger into an error banner.
    updateContextReadouts();
    return false;
  }
}

// Hot reload, in two halves.
//
// A stylesheet can be replaced under a running run with no state lost, so styling changes
// - the common case - never need a reload at all. Markup and JS cannot: a reload mid-run
// throws away the page's copy of a reply that is still arriving. Those wait for the run to
// finish, and say so while they wait.
let pendingReload = false;
// Every reload goes through here, so every reload can save where the reader was first.
let reload = () => { rememberPlace(); location.reload(); };

// ---- the update lock ------------------------------------------------------
//
// A UI update is invisible: the page keeps working while new files sit on disk, and then it reloads
// at a moment the reader did not choose. Saying so - and saying *why now* - is the difference
// between "the window flickered and lost my place" and "the window told me it was updating".
//
// It is a lock rather than a toast because it covers the panel: a run is still running behind it,
// and the reader should not be typing into a page that is about to be replaced. It is escapable -
// reload now, or dismiss and let the reload land when the run finishes.
function updateLock(reason, working = true) {
  let lock = document.getElementById("update-lock");
  if (!lock) {
    lock = document.createElement("div");
    lock.id = "update-lock";
    lock.innerHTML = '<div class="lock-card"><span class="update-spinner" aria-hidden="true"></span>' +
      '<div class="lock-title">UI updating</div>' +
      '<div class="lock-reason"></div><div class="lock-actions">' +
      '<button type="button" class="lock-now">reload now</button>' +
      '<button type="button" class="lock-later">keep working</button></div></div>';
    lock.querySelector(".lock-now").addEventListener("click", () => { rememberPlace(); location.reload(); });
    lock.querySelector(".lock-later").addEventListener("click", () => lock.remove());
    document.body.append(lock);
  }
  lock.classList.toggle("working", working);
  lock.querySelector(".lock-reason").textContent = reason;
  return lock;
}

// Where the reader was: the scroll offset, whether they were following the bottom, and which engine
// topics were open. A reload that lands at the bottom of a long thread is a different page from the
// one that was there a moment ago, and "fresh" should not mean "moved".
const PLACE_KEY = "wa-place";

function rememberPlace() {
  try {
    const topics = [];
    for (const box of document.querySelectorAll(".engine-content")) {
      if (!box.hidden && box.id) topics.push(box.id);
    }
    const position=transcriptPlace(messages);
    sessionStorage.setItem(PLACE_KEY, JSON.stringify({
      session: chatSession,
      top: messages.scrollTop,
      following: follow,
      topics: topics,
      position,
    }));
  } catch (error) { /* private mode: the reload still happens */ }
}

function restorePlace() {
  let place = null;
  try { place = JSON.parse(sessionStorage.getItem(PLACE_KEY) || "null"); } catch (error) { place = null; }
  if (!place) return;
  try { sessionStorage.removeItem(PLACE_KEY); } catch (error) { /* nothing to remove */ }
  for (const id of place.topics || []) {
    const box = document.getElementById(id);
    if (box && box.hidden) document.querySelector('[data-target="' + id + '"]')?.click();
  }
  // Following the bottom is a position too, and the default: only a reader who had scrolled away
  // needs the offset put back.
  if (place.following) { setFollow(true); pin(true); }
  else if (typeof place.top === "number") { setFollow(false); messages.scrollTop = place.top; }
  if(place.session===chatSession && place.position)restoreTranscriptPlace(messages,place.position);
}
// Stable row/segment anchors survive growing assistant bodies, prepends and header resizing.
function transcriptPlace(container) {
  const box=container.getBoundingClientRect();
  const visible=Array.from(container.querySelectorAll('[data-ledger-key]')).filter(el=>{const r=el.getBoundingClientRect();return r.bottom>box.top&&r.top<box.bottom;});
  const leaves=visible.filter(el=>!visible.some(other=>other!==el&&el.contains(other)));
  const anchor=leaves.find(el=>el.getBoundingClientRect().top<=box.top)||leaves[0]||visible[0];
  return {top:container.scrollTop,following:container.scrollHeight-container.scrollTop-container.clientHeight<40,
    key:anchor?.dataset.ledgerKey,offset:anchor?anchor.getBoundingClientRect().top-box.top:0,
    attempt:anchor?.dataset.liveAttempt,channel:anchor?.dataset.liveChannel,
    folded:Array.from(container.querySelectorAll('[data-ledger-key]')).map(el=>[el.dataset.ledgerKey,el.hasAttribute('open'),el.classList.contains('open'),
      Array.from(el.querySelectorAll('.reasoning-body,.commentary-body,.tool-output,pre')).map(body=>body.scrollTop),el.dataset.liveAttempt,el.dataset.liveChannel])};
}
function restoreTranscriptPlace(container,place) {
  const elements=Array.from(container.querySelectorAll('[data-ledger-key]'));
  for(const [key,attr,cls,scroll,attempt,channel] of place.folded||[]) {
    const el=elements.find(el=>el.dataset.ledgerKey===key)||
      (attempt&&elements.find(el=>el.dataset.liveAttempt===attempt&&el.dataset.liveChannel===channel));
    if(el){el.toggleAttribute('open',attr);el.classList.toggle('open',cls);
      Array.from(el.querySelectorAll('.reasoning-body,.commentary-body,.tool-output,pre')).forEach((body,i)=>{if(scroll?.[i])body.scrollTop=scroll[i];});}
  }
  container.scrollTop=place.following?container.scrollHeight:place.top;
  const anchor=elements.find(el=>el.dataset.ledgerKey===place.key)||
    (place.attempt&&elements.find(el=>el.dataset.liveAttempt===place.attempt&&el.dataset.liveChannel===place.channel));
  if(!place.following&&anchor)container.scrollTop+=anchor.getBoundingClientRect().top-container.getBoundingClientRect().top-place.offset;
}

function hotSwapStyles() {
  for (const link of document.querySelectorAll('link[rel="stylesheet"]')) {
    const url = new URL(link.href, location.href);
    url.searchParams.set("v", String(Date.now()));
    // Load the replacement first and only then drop the old one: rewriting the href of the
    // live link leaves the page unstyled for as long as the new sheet takes to arrive.
    const next = link.cloneNode();
    next.href = url.toString();
    next.addEventListener("load", () => link.remove(), { once: true });
    link.after(next);
  }
}

// Split out from the polling so the step can be driven directly: the step is the
// part worth testing, not the fetch around it.
function activeChatView() {
  return composerBusy() || Array.from(document.querySelectorAll('wa-agent-session')).some(pane=>pane.shell?.busy);
}
function applyUiVersion(next) {
  if (version === null) { version = next; return "init"; }
  if (next === version) return "same";
  version = next;
  hotSwapStyles();
  if (activeChatView()) {
    pendingReload = true;
    if(!viewMode())setStatus("update ready - reloading when this run finishes");
    updateLock("New UI is ready. Reloading waits for this run to finish; your place and draft are kept.", false);
    return "deferred";
  }
  updateLock("New UI is ready. Reload when convenient; your place and draft are kept.", false);
  reload();
  return "reloading";
}

// ---- staying in sync ------------------------------------------------------
//
// A window must never sit in a state that will not change by itself, and it did: when the node was
// briefly away at load - a restart, a slow start - the first /me and /models failed, nothing
// retried them, and the footer said "connecting…" for the life of the page while the node was fine.
// The chat was empty for the same reason: the transcript is restored *after* the node answers, and
// it never did.
//
// The version poll already runs every second and is the one loop that always runs, so recovery
// belongs there: it was always the liveness signal, it just never said so. Nothing here keeps a
// retry timer of its own - one recovery path, not two.
let synced = false;
let nodeReachable = true;
let syncRunning = false;
let syncAttempts = 0;
let metaReady = false;
let metaRunning = false;

async function ensureMeta(force = false) {
  const interval=!uiVisible() ? 60000 : composerBusy() || balloon.open ? 5000 : 30000;
  if (metaRunning || (!force && (Date.now() < metadataRetryAt || (metaReady && Date.now() - metadataRefreshedAt < interval)))) return;
  metaRunning = true;
  try { metaReady = await refreshMeta(); }
  finally { metaRunning = false; }
}

function setConnecting(label) {
  // Say what is true and that it is being worked on. "connecting…" forever reads as broken, and
  // "offline" with no retry reads as final. A node that is alive and inside a run is neither: it is
  // busy, and it will answer when the run ends.
  const text = label || (syncAttempts > 2 ? "node offline — retrying" : "connecting…");
  chipModel.textContent = text;
  meta.textContent = text;
}

/// The node's own answer, which is served without the interpreter - so it works exactly when the Lua
/// routes do not, which is while a run is running. Null means the node really is not answering.
let healthFlight = null;
let healthSample = null;
function nodeHealth(maxAge = 0) {
  const scope=activeNode+':'+session+':'+chatSession+':'+conversationEpoch;
  if (healthFlight?.scope===scope) return healthFlight.promise;
  if (maxAge>0 && healthSample?.scope===scope && Date.now()-healthSample.at<maxAge) return Promise.resolve(healthSample.value);
  const request={scope,promise:null};
  healthFlight=request;
  request.promise=(async()=>{
    try {
      // The caller's own session, so `operations[]` is this conversation's work and nothing else
      // (session isolation, finding 9). The node-wide count is `operations_elsewhere`.
      const response=await apiFetch('health?session_id='+encodeURIComponent(chatSession||''),{headers:apiHeaders()});
      const value=response.ok?await response.json():null;
      if(scope===activeNode+':'+session+':'+chatSession+':'+conversationEpoch) healthSample={scope,at:Date.now(),value};
      return value;
    } catch {
      if(scope===activeNode+':'+session+':'+chatSession+':'+conversationEpoch)healthSample=null;
      return null;
    }
    finally {if(healthFlight===request)healthFlight=null;}
  })();
  return request.promise;
}

async function sync(reason) {
  if (synced || syncRunning) return;
  syncRunning = true;
  syncAttempts += 1;
  // Optional model diagnostics share read capacity with account/history
  // recovery. The watch loop starts them only after the transcript is ready.
  const meOk = await refreshMe();
  syncRunning = false;
  if (!meOk) {
    // Why it failed decides what to say. A reload during a run used to show "connecting…" and then
    // "node offline — retrying" on a node that was working perfectly, and the transcript stayed empty
    // because the restore never ran. It cannot run while the run holds the interpreter - that is
    // physical when the node runs one node-thread - but the message can be true, and the retry does the rest.
    const health = await nodeHealth();
    if (activeRun(health)) {
      syncAttempts = 0;
      setConnecting("the node is running a run — this window returns when it finishes");
    } else if (health) {
      // The node answered, so it is not offline - it is busy, and the reads this window needs
      // (`/me`, `/models`, the transcript) queue behind the run because one interpreter serves
      // them. Calling that "offline" was a lie the reader could not check: the node was local,
      // alive, and running their command. Only a node that does not answer at all is offline.
      syncAttempts = 0;
      setConnecting("the node is busy — this window returns when it can answer");
    } else {
      setConnecting();
    }
    return;
  }
  synced = true;
  syncAttempts = 0;
  clearStatus();
  // The transcript is restored once, and only after the node has answered - then the reader's place
  // is put back on top of it, because "fresh" should not mean "moved". Whether a run is still
  // running is reconciled by `watch`, which keeps asking; one check here would only cover the first
  // reconnection.
  restoreSession().then((loaded) => {
    restorePlace();
    if (loaded) void ensureMeta();
  });
}

// A window must never be more certain than the node.
//
// If the node says nothing is running, then nothing is - however sure the page was a moment ago. A
// run that died with the node left the composer disabled and a stop button showing, and the only way
// out was a manual reload: that is the "locked" window, and it is not a state a reader should have to
// escape. This is also what makes a reinstall feel seamless - the node goes away, comes back, and the
// chat is usable again without anyone clicking anything.
let reconciling = false;
let reconciledAt = 0;

async function reconcile() {
  // Own SSE (including admission wait) owns its view until its finally block.
  // Its watchdog checks exact run standing; idle health alone cannot release it.
  if (reconciling || !synced || ownStreamActive()) return;
  reconciling = true;
  const node=activeNode, target=chatSession, epoch=conversationEpoch, submission=submissionEpoch;
  try {
    const health = await nodeHealth(1000);
    if (node!==activeNode || target!==chatSession || epoch!==conversationEpoch || submission!==submissionEpoch || ownStreamActive()) return;
    if (health && !activeRun(health)) {
      // What the live DOM still believes is worth checking *before* clearing it: if the page thought a message was
      // running, then whatever it is still showing - a tool topic waiting for a result that already arrived,
      // a segment that never got its reply - is stale.
      const wasLive = busy || document.getElementById("update-lock") || trace?.pending;
      if (busy) { setBusy(false); clearStatus(); }
      // Nothing to wait for any more, so the lock must not wait either: it is a message, not a trap.
      document.getElementById("update-lock")?.remove();
      // And a notice about a run that is over is litter: take it down.
      clearStreamNotice();
      // The node says the run is over, so the ledger is the authority - repaint from it. This is exactly what
      // a reload does, and it is why a reload fixed it: a tool whose result arrived while the stream was gone
      // stays open in the live DOM forever, because the only thing that settles a tool is its own event.
      // Measured: the run had finished, the answer was in the ledger, and the window still said "deciding…"
      // until Ctrl+R. A window must never be more certain than the node.
      if (wasLive) restoreSession();
    }
  } catch (error) { /* the node is away; watchNode says so in the chat */ }
  finally { reconciling = false; }
}

async function watch() {
  // Tell the shell this page's loop is alive, *before* asking the node anything. This is the only
  // per-window proof: the node's page-age counter is global, and WebView2 reports a failed navigation
  // as "finished", so a shell cannot tell an error page from a good one by the load alone. A page
  // stuck on an error page cannot send this, which is exactly what the shell watches for.
  //
  // It must not depend on the node answering. It used to be sent only after `/version` returned, so
  // when a run filled the browser's connection pool with pending reads, `/version` never completed,
  // no heartbeat was sent, and the shell reloaded a page that was alive and would have recovered -
  // the reload re-issued the same requests and re-saturated, so a busy node looked like a dead
  // window and the window looped.
  if (native && typeof native.heartbeat === "function") native.heartbeat();
  try {
    const response = await apiFetch("version");
    const payload = await response.json();
    applyUiVersion(payload.version);
    // /version is the one read that always runs, so a node that answers again after an
    // outage is observed here. Recover once on that edge: stale install/offline claims come
    // down and a transcript restore left hanging by the restart is replaced, never reused.
    const recovered = !nodeReachable;
    nodeReachable = true;
    if (recovered) void recoverAfterNodeReturn();
    // The node answered, so finish the first sync if it never finished. This loop always runs.
    if (openingView) { /* component owns recovery; no hidden main-chat reads */ }
    else if (!synced) sync("watch");
    else {
      // Give durable recovery priority over optional model diagnostics. Periodic
      // versioned reads also reconcile changes made by another window.
      if (!transcriptReady) restoreSession(chatSession, true);
      if (transcriptReady) void ensureMeta();
      // A live stream or update lock needs reconciliation. A durable unfinished notice does not:
      // polling and repainting an interrupted transcript forever would waste reads and restart its view.
      if (transcriptReady && (busy || document.getElementById("update-lock") || trace?.pending)) {
        if (Date.now() - reconciledAt > 5000) { reconciledAt = Date.now(); reconcile(); }
      }
    }
  } catch (error) { nodeReachable = false; /* keep polling: the deadline is what keeps this loop alive */
    // A node that stops answering while an install is in progress is being replaced: say so on the
    // session-status-content row ("updating…"), once, and stop saying it on the recovery edge above.
    if (upgradeState) paintUpdating(true);
  }
  setTimeout(watch, uiVisible() ? 3000 : 5000);
}

// The node owns the run; the browser only watches it. If one was running when this page
// loaded - a reload mid-run, or a reconnection after the node was busy - the reply is
// already in the ledger, so refresh the transcript once it is no longer in flight instead
// of making the reader reload to see it.
let sawTurnInFlight = false;
let runPolling = false;
let turnPollTimer=null;
let lastFollowAt = 0;
// The thread's `last_seq` as of the last redraw, so a poll redraws only when the run moved.
let followedSeq = null;
let liveRunId = null;
let liveEventSeq = 0;
let liveCheckpointSeq = null;
let liveRunPolling = null;
let liveSyncFailed = false;
let nativeSessionPainted = null;

function resetConversationFollowState() {
  stopLiveness();lastRunStreamAt=0;
  observedRun = null;
  applyRunControls();
  transcriptReady = false;
  transcriptRetryAt = 0;
  transcriptFailures = 0;
  transcriptFailure = "";
  chatShell.warning.clearNotices();
  measuredContexts.delete(messages);
  contextPaintKey='';
  sawTurnInFlight = false;
  followedSeq = null;
  lastFollowAt = 0;
  liveRunId = null;
  liveEventSeq = 0;
  liveCheckpointSeq = null;
  liveRunPolling = null;
  liveSyncFailed = false;
  nativeSessionPainted = null;
}

// Leave the old request running on the node, but stop treating its stream as the view we are in.
// The local reader continues to drain it; its epoch prevents late events and cleanup from touching
// the newly selected conversation.
function detachConversationView() {
  liveGuidance?.close();
  observedRun = null;
  applyRunControls();
  if (busy) setBusy(false);
  controller = null;
  clearStreamNotice();
}

// A run in flight that this window did NOT open - a reload during a run, or one a wake or a job
// started - lost its live socket. The window follows durable rows through /session and reconnects to
// the node's bounded event tail for reasoning, tool steps and other output not saved yet.
async function followRun() {
  const target = chatSession;
  const epoch = conversationEpoch;
  const node = activeNode, submission = submissionEpoch;
  if (!target || ownStreamActive()) return;
  // /sessions is small and carries the thread's `last_seq`; the 1.5 MB /session read happens only
  // when there is something new. Redrawing an unchanged transcript would cost a megabyte every
  // three seconds and fight the reader's scroll for nothing.
  const list = await (await apiFetch("sessions", { headers: apiHeaders() })).json();
  if (chatSession !== target || conversationEpoch !== epoch || activeNode !== node || submission !== submissionEpoch || ownStreamActive()) return;
  const mine = (list.sessions || []).find((entry) => entry.id === target);
  if (!mine) return;
  const seq = Number(mine.last_seq) || 0;
  if (seq === followedSeq) return;
  // Preserve the established epoch/dedupe/backoff and loaded-row cursor contract.
  rememberPlace();
  if (await restoreSession(target, true)) {
    if (chatSession !== target || conversationEpoch !== epoch || activeNode !== node || submission !== submissionEpoch || ownStreamActive()) return;
    restorePlace();
  }
}

// A page reload drops the original chat socket, but the node's run keeps going. The node retains only
// events after the newest durable transcript checkpoint; repaint through that checkpoint before
// applying the live tail, so saved tool calls/results are never duplicated.
async function syncLiveRun(current) {
  if (busy || !chatSession || !current || current.run_id == null || liveRunPolling) return;
  const target = chatSession;
  const epoch = conversationEpoch;
  const node = activeNode;
  if (current.session && current.session !== target) return;
  const submission = submissionEpoch;
  const poll = { target, epoch, node, submission };
  liveRunPolling = poll;
  const id=runKey(current);
  if(id===null) {liveRunPolling=null;setStatus('exact run identity unavailable; saved transcript only');return;}
  const viewing = () => chatSession === target && conversationEpoch === epoch && activeNode === node
    && liveRunId === id && liveRunPolling === poll && !busy && submission === submissionEpoch;
  if (liveRunId !== id) {
    liveRunId = id;
    liveEventSeq = 0;
    liveCheckpointSeq = null;
  }
  try {
    const response = await sessionEventPage(target,id,liveEventSeq);
    const payload = await response.json();
    if (!viewing()) return;
    if (!response.ok) {
      if (response.status === 404) {
        const latest = await nodeHealth();
        if (!viewing()) return;
        if (!activeRun(latest)) {
          await followRun();
          if (!viewing()) return;
          liveRunId = null;
          return;
        }
      }
      throw new Error(payload.error || ("HTTP " + response.status));
    }
    if (liveSyncFailed) {
      liveSyncFailed = false;
      clearStatus();
    }

    if (liveCheckpointSeq !== payload.checkpoint_seq) {
      // The checkpoint may have advanced after the preceding ledger poll. Read again before using
      // its tail, and wait another cycle if the read node-thread has not exposed that row yet.
      if (Number(payload.checkpoint_message_seq) > (Number(followedSeq) || 0)) await followRun();
      if (!viewing()) return;
      if (Number(payload.checkpoint_message_seq) > (Number(followedSeq) || 0)) return;
      liveCheckpointSeq = payload.checkpoint_seq;
      liveEventSeq = Number(payload.checkpoint_seq) || 0;
      if (payload.overflow) setStatus("live output exceeded the replay buffer; saved transcript is still syncing");
      else ensureObservedRunStep(current);
    }
    if (payload.overflow) {
      liveEventSeq = Number(payload.next_seq) || liveEventSeq;
      setStatus("live output exceeded the replay buffer; saved transcript is still syncing");
      return;
    }
    for (const item of payload.events || []) {
      const seq = Number(item.seq) || 0;
      if (seq <= liveEventSeq) continue;
      handleEvent(item.event);
      liveEventSeq = seq;
    }
  } catch (error) {
    if (!viewing()) return;
    liveSyncFailed = true;
    setStatus("live sync retrying: " + String(error.message || error));
  } finally {
    if (liveRunPolling === poll) liveRunPolling = null;
  }
}

function turnHealthDelay() {
  const streamFresh=busy && lastRunStreamAt>0 && Date.now()-lastRunStreamAt<5000 && !trace?.pending;
  return !uiVisible() ? 15000 : streamFresh ? 5000 : composerBusy() || sawTurnInFlight ? 1000 : 5000;
}
async function watchTurn() {
  // One at a time: a poll that has not answered yet is not a reason to start another, and when the
  // node runs one node-thread that is the difference between asking and queueing.
  if (runPolling) return;
  clearTimeout(turnPollTimer);
  runPolling = true;
  const node=activeNode, target=chatSession, epoch=conversationEpoch, submission=submissionEpoch;
  const viewing=()=>node===activeNode && target===chatSession && epoch===conversationEpoch && submission===submissionEpoch;
  try {
    const health = await nodeHealth();
    if (!viewing()) return;
    if (!health) {observeRunHealth(null);throw new Error('health unavailable');}
    if (busy) {identifySubmittedRun(health);observeRunHealth(health);}
    if (typeof health.exec_timeout_seconds==='number') execTimeoutSeconds=health.exec_timeout_seconds;
    const ownId=busy?runKey(activeRunId):runKey(activeRun(health));
    if(ownId) void refreshOperationProgress(health,threadOfRun(health,ownId));
    // Keep the session list's live badges in step with the run this loop is already watching, with
    // no extra request: a thread turns "running" the moment a run is admitted and back when it ends.
    if (document.body.classList.contains("engine")) applySessionHealth(health);
    const current = activeRun(health);
    observedRun = current;
    if (!busy) observeRunHealth(health);
    applyRunControls();
    if (current) {
      sawTurnInFlight = true;
      // Only when this window is not streaming the run itself: `busy` means its own stream is
      // drawing it live, and a repaint under a live stream would fight it for the same bubble.
      if (!busy) {
        if (!followedSeq || Date.now() - lastFollowAt >= 3000) {
          lastFollowAt = Date.now();
          await followRun();
          if (!viewing()) return;
        }
        await syncLiveRun(current);
        if (viewing()) ensureObservedRunStep(current);
      }
    } else if (!busy && await syncNativeSession(target, epoch, node)) {
      // Native children have opaque attempts and never enter HTTP run admission.
    } else if (!busy && sawTurnInFlight) {
      sawTurnInFlight = false;
      liveRunId = null;
      liveEventSeq = 0;
      liveCheckpointSeq = null;
      if (chatSession) {
        clearStatus();
        rememberPlace();
        await restoreSession();
        if (!viewing()) return;
        restorePlace();
      }
    }
  } catch (error) { /* the node is down; watchNode handles that */ }
  finally {
    runPolling = false;
    // Fresh own-stream events prove transport life; quiet tools/followers retain the fast check.
    turnPollTimer=setTimeout(watchTurn, turnHealthDelay());
  }
}

// ---- native companion window (wa-window / WebView2) ----------------------
// `let`, not `const`: the harness runs the page with no shell on purpose (to prove the page degrades), and
// a test that wants to prove the *window* path has to be able to hand it one. Same seam as `reload`.
let native = window.wasmAgent || null;
const orb = document.getElementById("orb");
const collapse = document.getElementById("collapse");
const dragbar = document.getElementById("dragbar");

function applyMode(mode) {
  const wasResting=document.body.classList.contains('ui-resting');
  document.body.classList.toggle("compact", mode === "compact");
  document.body.classList.toggle("expanded", mode === "expanded");
  try { localStorage.setItem("wa-mode", mode); } catch (error) { /* private mode */ }
  document.body.classList.toggle('ui-resting', !uiVisible());
  if(wasResting && mode==='expanded')resumeUi();
}
// Keep the page and the window in step across hot reloads: restore the last mode
// and ask the shell to size itself to match.
const initialMode = native ? (localStorage.getItem("wa-mode") || "compact") : "expanded";
applyMode(initialMode);
if (native && initialMode === "expanded") requestAnimationFrame(() => native.expand());

orb?.addEventListener("click", () => {
  applyMode("expanded");
  requestAnimationFrame(autosize);
  native?.expand();
});
collapse?.addEventListener("click", () => { applyMode("compact"); native?.compact(); });

let dragDown = null;
function wireDrag(element) {
  if (!element || !native) return;
  element.addEventListener("pointerdown", (event) => {
    if (event.target.closest("button, a, textarea, input, select, wa-balloon")) return;
    dragDown = { x: event.clientX, y: event.clientY };
  });
  element.addEventListener("pointermove", (event) => {
    if (!dragDown) return;
    if (Math.hypot(event.clientX - dragDown.x, event.clientY - dragDown.y) > 4) {
      dragDown = null;
      native.drag();
    }
  });
  element.addEventListener("pointerup", () => { dragDown = null; });
}
wireDrag(orb);
wireDrag(dragbar);

// ---- nodes + remote control ---------------------------------------------
let controlTimer = null;
let controlPending = false;
let controlNode = "client";
let controlCanvasSize = { w: 0, h: 0 };
let controlScreen = { w: 0, h: 0, x: 0, y: 0 };

function controlHeaders(extra) {
  return Object.assign(apiHeaders(extra), { "X-WA-Node": controlNode });
}

function b64ToBytes(base64) {
  const binary = atob(base64);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

async function clientAction(payload) {
  const response = await apiFetch("client", {
    method: "POST",
    headers: controlHeaders({ "Content-Type": "application/json" }),
    body: JSON.stringify(payload),
  });
  const result = await response.json();
  if (result.error) controlHint.textContent = result.error;
  return result;
}

function nodeButton(label, handler) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = label;
  button.addEventListener("click", handler);
  return button;
}

// The one place the label is drawn, so the balloon, the engine and the settings cannot
// disagree about what this node is called.
function updateNodeLabel(name, worktree) {
  if (name) settings.node_name = name;
  if (worktree !== undefined) settings.node_worktree = worktree;
  const button = document.getElementById("node-name-btn");
  if (!button) return;
  button.textContent = settings.node_name || "…";
  button.title = nodeTitle();
}

// A guest node owns no worktree, so its title says what it is instead of leaving a blank where
// a checkout would be. The role comes from the same payload as the name (GET /models), so the
// two can never disagree.
function nodeTitle() {
  if (settings.node_role === "guest") {
    return "guest node — no worktree of its own — click to rename";
  }
  return settings.node_worktree
    ? "running in " + settings.node_worktree + " — click to rename"
    : "click to rename";
}

// The node's own row in the account balloon: its name, editable in place.
function nodeControl() {
  const row = document.createElement("div");
  row.className = "menu-item muted menu-node";
  const label = document.createElement("span");
  label.className = "menu-node-label";
  label.textContent = "node";
  const button = document.createElement("button");
  button.type = "button";
  button.id = "node-name-btn";
  button.className = "menu-node-name";
  button.textContent = settings.node_name || "…";
  button.title = nodeTitle();
  button.addEventListener("click", () => editNodeName(button));
  row.append(label, button);
  return row;
}

function editNodeName(button) {
  if (!button || button.dataset.editing === "1") return;
  button.dataset.editing = "1";
  const current = button.textContent;
  const field = document.createElement("input");
  field.className = "node-rename";
  field.value = current === "…" ? "" : current;
  field.setAttribute("aria-label", "Node name");
  button.replaceWith(field);
  field.focus();
  field.select();
  let settled = false;
  const finish = (save) => {
    if (settled) return;
    settled = true;
    const next = field.value.trim();
    field.replaceWith(button);
    button.dataset.editing = "";
    if (!save) return;
    // A node with no name is worse than a node with a boring one: keep what it had and say why.
    if (!next) {
      setStatus("a node needs a name");
      return;
    }
    if (next !== current) saveNodeName(next);
  };
  field.addEventListener("keydown", (event) => {
    if (event.key === "Enter") { event.preventDefault(); finish(true); }
    else if (event.key === "Escape") { event.preventDefault(); finish(false); }
  });
  field.addEventListener("blur", () => finish(true));
}

// Rename this node. The name is the node's, not this window's: it goes to the node, every
// other window is told over the event stream, and the label is redrawn from what the node
// reports.
async function saveNodeName(name) {
  const next = String(name || "").trim();
  if (!next) { setStatus("a node needs a name"); return; }
  updateNodeLabel(next);   // the edit should feel immediate; the node is the truth
  try {
    const response = await apiFetch("node/name", {
      method: "POST",
      headers: apiHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ name: next }),
    });
    const payload = await response.json();
    if (payload && payload.error) setStatus("could not rename the node: " + payload.error);
  } catch (error) {
    setStatus("could not rename the node: the node is not answering");
  }
  await refreshNodes();
}

// The node's two lines - its name, then its statistics - are `<wa-node>` (ui/components.js), the ONE
// drawing the engine menu's node list and the orchestrator's `Nodes` topic both use; this row is that
// component plus the list's own furniture, which the component deliberately does not draw.
function nodeRow(node) {
  const row = document.createElement("div");
  row.className = "node" + (node.online ? " online" : "");
  const dot = document.createElement("span");
  dot.className = "node-dot";
  // Which of these is the window talking to? Without it a list of four nodes is four
  // names and no way to tell which one this is.
  if (node.local_node) {
    row.classList.add("node-local");
    const badge = document.createElement("span");
    badge.className = "node-this";
    badge.textContent = "this node";
    row.append(badge);
  }
  const entry = nodeElement(node);
  const kind = document.createElement("span");
  kind.className = "node-kind";
  kind.textContent = node.kind;
  const caps = document.createElement("span");
  caps.className = "node-caps";
  caps.textContent = (node.capabilities || []).join(" ");
  row.append(dot, entry, kind, caps);
  row.append(nodeButton("talk", () => { balloon.close(); input.focus(); }));
  if (node.kind === "peer" && node.online && me.role === "master") {
    row.append(nodeButton("control", () => openControl(node.name)));
  }
  return row;
}

async function refreshNodes() {
  try {
    const payload = await (await apiFetch("nodes", { headers: apiHeaders() })).json();
    nodeList = payload.nodes || [];
    // One sample, two readers: the same payload this list draws feeds the orchestrator's `Nodes` topic.
    // A second fetch inside the panel would be a second idea of which nodes are online.
    // WHY THE GUARD: the topic's empty state now distinguishes `no nodes are known` from `N nodes known,
    // none online`, and an error body (`{"error": ...}`) carries no `nodes` array at all. Handing that
    // empty list to the panel would make it claim the fleet is empty when the read simply failed, so a
    // refused or unanswered read leaves the topic with the last sample it was actually given.
    if (orchestratorPanel && Array.isArray(payload.nodes)) orchestratorPanel.nodes = payload.nodes;
    renderNodeSelect();
    nodesBinding.textContent = payload.binding || "";
    nodesBox.replaceChildren();
    let desktopNode = null;
    let hostRow = null;
    for (const node of payload.nodes || []) {
      // The client executor is not a second node: it is the desktop this node's window runs
      // on, so its state belongs on this node's row rather than in a row of its own. The
      // payload still carries it, because the picker and the capability tiers read it.
      if (node.kind === "client") {
        desktopNode = node;
        continue;
      }
      if (node.kind === "host") updateNodeLabel(node.name, node.worktree);
      const row = nodeRow(node);
      if (node.kind === "host") hostRow = row;
      nodesBox.append(row);
    }
    // One row for this machine: the node, with the desktop it runs a window on. The control
    // button lives here because it opens *this* window's desktop, and it would have been lost
    // with the row it used to sit on.
    if (hostRow) {
      if (desktopNode) {
        const state = document.createElement("span");
        state.className = "node-desktop" + (desktopNode.online ? " ready" : "");
        state.textContent = desktopNode.online ? "desktop ready" : "desktop offline";
        state.title = "the machine this window runs on, reachable through the client bridge";
        hostRow.append(state);
        if (desktopNode.online) {
          hostRow.append(nodeButton("control", () => openControl(desktopNode.name)));
        }
      }
    }
    const replication=document.createElement('details');
    const summary=document.createElement('summary'); summary.textContent='Replication diagnostics';
    const evidence=document.createElement('pre'); replication.append(summary,evidence);nodesBox.append(replication);
    replication.addEventListener('toggle',async()=>{
      if(!replication.open)return;
      try { evidence.textContent=JSON.stringify(await taskRequest('sync'),null,2); }
      catch(error) { evidence.textContent='Replication status unavailable: '+error.message; }
    });
  } catch (error) { /* leave the panel as-is */ }
}

async function drawTile(tile) {
  try {
    const blob = new Blob([b64ToBytes(tile.image)], { type: "image/bmp" });
    const bitmap = await createImageBitmap(blob);
    controlCtx.drawImage(bitmap, tile.x, tile.y, tile.w, tile.h);
    bitmap.close();
  } catch (error) { /* skip a bad tile */ }
}

async function fetchFrame(full) {
  if (controlPending) return;
  controlPending = true;
  try {
    const payload = await (await apiFetch("frame", {
      method: "POST",
      headers: controlHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ max_width: 800, full: !!full }),
    })).json();
    if (payload.error) {
      controlHint.textContent = payload.error;
      return;
    }
    controlScreen = { w: payload.screen_width, h: payload.screen_height,
      x: payload.origin_x || 0, y: payload.origin_y || 0 };
    if (payload.full || controlCanvasSize.w !== payload.width || controlCanvasSize.h !== payload.height) {
      controlCanvas.width = payload.width;
      controlCanvas.height = payload.height;
      controlCanvasSize = { w: payload.width, h: payload.height };
    }
    controlHint.textContent = `${payload.width}×${payload.height} · ${payload.tiles.length} tile${payload.tiles.length === 1 ? "" : "s"}`;
    for (const tile of payload.tiles) await drawTile(tile);
  } catch (error) {
    controlHint.textContent = String(error);
  } finally {
    controlPending = false;
  }
}

// The live view polls as fast as the node answers, and no faster.
//
// It used to poll every 150ms behind an 8-second client deadline: each request was abandoned while
// the node still had it, the next one started immediately, and the abandoned ones piled up - 256 of
// them, the queue's bound, at which point the chat's own /me and /models could not get through and
// the window sat on "connecting…" with an empty transcript. A live view is a view *of* the machine;
// it is not the reason the machine exists, and it has to yield to the conversation.
let controlDelay = 150;

function scheduleFrame() {
  if (controlTimer) clearTimeout(controlTimer);
  controlTimer = setTimeout(async () => {
    controlTimer = null;
    const started = Date.now();
    await fetchFrame(false);
    const took = Date.now() - started;
    // Twice the round trip, floored at the old cadence and capped so a slow node still gets a frame
    // eventually rather than never.
    controlDelay = Math.min(Math.max(150, took * 2), 5000);
    if (controlLive.checked) scheduleFrame();
  }, controlDelay);
}

function startLive() {
  if (controlTimer) clearTimeout(controlTimer);
  controlDelay = 150;
  scheduleFrame();
}

// ---- views: a component in its own window -------------------------------------------------
//
// A view is something the chat asked for and then gets out of the way of: the control view is a
// desktop you work in, not a panel inside a conversation. When there is a shell to ask, it gets a
// real OS window - decorated, resizable, movable, and *not* always on top, so the chat floats
// above the thing it opened. In a browser there is no shell, so the same component renders in an
// in-page <wa-window> instead.
function viewMode() {
  try { return new URLSearchParams(location.search).get("view") || ""; } catch (error) { return ""; }
}

function viewUrl(view) {
  return location.origin + location.pathname + "?view=" + encodeURIComponent(view);
}

// ---- the inspector window ----------------------------------------------------------------
//
// The node's own page as a *view*. The reuse is the **shell's**, not this page's: `rust/wa-window/src/main.rs`
// `open_view` (:404-421) returns early when `state.views` already holds a window whose title is this view's
// name (:406 `if state.views.iter().any(|open| open.window.title() == view)`), logging "view … is already
// open" and opening nothing. So this page's half is only the constant name below - asking twice asks for the
// same window - and nothing here reloads, navigates or otherwise disturbs the window that is already open.
// The running window is never touched: this only asks the shell for a window of its own.
const INSPECT_VIEW = "inspect";

// A second wa-window on the node's page. Each view's webview is created with Chromium's *default* context
// menu enabled (`main.rs:506`, `.with_default_context_menus(true)` - the main window's is disabled at :611),
// so in the inspector the browser's own menu - `Inspect element` included - is what the reader gets, and the
// parts of the UI can be navigated and polished in the real DevTools rather than in a DOM panel that only
// looks like one. This page must therefore *not* suppress that event; see the `contextmenu` listener.
//
// Never from inside a view, for the reason the patch and control views refuse it too: a window opening a
// window is how you get two of them, and the second is the one that stacks.
function openInspectWindow() {
  if (!native || typeof native.openView !== "function") {
    setStatus("This window has no shell to open a second window in; the inspector needs the desktop window.");
    return false;
  }
  if (viewMode()) {
    setStatus("This window is a view of its own; open the inspector from the main chat window.");
    return false;
  }
  native.openView(INSPECT_VIEW, viewUrl(INSPECT_VIEW));
  return true;
}

function openOrchestrator() {
  const url=viewUrl('orchestrator');
  if(native && typeof native.openView==='function') native.openView('orchestrator',url);
  else if(!window.open(url,'wa-orchestrator')) meta.textContent='Allow a window to open the orchestrator.';
}
orchestratorBtn.addEventListener('click',openOrchestrator);

let orchestratorPanel=null;
let orchestratorPolling=false;
let orchestratorTimer=null;
let orchestratorFailures=0;
// One read at a time in this window, including layout and exact-row recovery.
// Controls never queue behind this chain and are never automatically replayed.
let orchestratorReadTail=Promise.resolve();
function queueOrchestratorRead(read) {
  const pending=orchestratorReadTail.then(read);
  orchestratorReadTail=pending.catch(()=>{});
  return pending;
}
async function orchestratorRequest(body) {
  const read=['fleet','list','status','session','events','lookup_session'].includes(body.action);
  const request=async()=>{
    const response=await apiFetch('subagents',{method:'POST',headers:apiHeaders({'Content-Type':'application/json'}),body:JSON.stringify(body)},read?apiTimeout:65000);
    const result=await response.json();
    if(!response.ok || result.error) throw new Error(result.error || `HTTP ${response.status}`);
    return result;
  };
  return read ? queueOrchestratorRead(request) : request();
}
function saveOrchestratorLayout() {
  if(!orchestratorPanel)return;
  const panes=[...orchestratorPanel.panes.values()].map(pane=>({id:pane.task.subagent_id,draft:pane.input.value}));
  try { localStorage.setItem('wa-orchestrator-layout:'+session,JSON.stringify({panes,drafts:[...orchestratorPanel.drafts]})); } catch(error) { orchestratorPanel.message='Layout could not be saved: '+error.message; }
}
// A read this view can live without. It hands back the error instead of throwing, because one
// unavailable source must not take the whole panel down - and the view then says which part it could
// not read, rather than showing a short list that reads as "nothing is running".
async function orchestratorRead(path) {
  try {
    return await queueOrchestratorRead(async()=>{
      const response=await apiFetch(path,{headers:apiHeaders()});
      const value=await response.json();
      if(!response.ok || value.error) throw new Error(value.detail || value.error || `HTTP ${response.status}`);
      return {value};
    });
  } catch(error) { return {error:path+': '+error.message}; }
}
// The orchestrator lists children, not dispatches.
//
// A dispatch row is a placement: it exists because the dispatcher sent a child somewhere, and it
// carries the destination and the state. It is not the whole truth about what is running. A child
// started outside placement has no row there at all - it exists only as a session with a worktree -
// and a child the dispatcher has settled drops off the list while its session is still unfinished.
// Either way the child is invisible, and a child you cannot see is one you cannot cancel or reach.
//
// Active dispatch states provide cards. A recordless child also needs current run health:
// an unfinished ledger or retained checkout alone cannot prove anything is running.
// Historical/unknown records stay accessible in Engine, not in this active surface.
const LOCAL_NODE='local';
function namedNode(nodes, id) {
  if(!id || id===LOCAL_NODE) return nodes.find(node=>node.local_node) || null;
  return nodes.find(node=>node.id===id || node.node_id===id) || null;
}
// The header line of the live list: the node's name first, then one icon+count pair per count.
//
// These counts DO render as 0 - `0 queued` is information, because it says the node is free - which
// is the opposite of a card's absent statistic. The glyphs are the run stats' own vocabulary, by
// meaning: waiting for a slot is the time glyph, executing is the tools glyph, a live child with a
// session is the activity glyph. Only `queued` keeps its word: it is the count a reader has to be
// told about, while `2` beside `◈`-family glyphs needs no word it would have to repeat in a title.
const subagentCountGlyphs={queued:runStatGlyphs.duration,running:runStatGlyphs.tools,active:runStatGlyphs.elapsed};
// Each pair carries the same words in `title` and in `aria-label`: a title alone is invisible to the
// keyboard and to a screen reader.
const subagentCountTitles={queued:'queued: waiting for a free slot',running:'running: executing now',
  active:'active: live children with a session'};
const subagentCountWords={queued:' queued',running:'',active:''};
function subagentCounts(localName, health) {
  const counts=health && health.subagents;
  if(!counts) return {name:localName,pairs:[],missing:'the node did not report its subagent counts'};
  return {name:localName,pairs:['queued','running','active'].map(key=>({key,count:counts[key],
    glyph:subagentCountGlyphs[key],word:subagentCountWords[key],title:subagentCountTitles[key]}))};
}
// A card's third line describes the child's own run. The facts come from where this window already
// has them: the child's run counts when it has painted that child (a pinned pane keeps them), and the
// dispatch record's own accounting for what the child reported. A fact nobody measured stays absent,
// so the line shortens instead of claiming a zero.
function childRunStats(task, session, runs) {
  const snapshot=(runs && task && task.session_id && runs[task.session_id]) || null;
  const usage=(task && task.accounting && task.accounting.usage) || null;
  const measure=task || session || {};
  const started=Number(measure.started_at) || Number(session && session.started_at) || 0;
  const readout=snapshot ? tokenReadout(snapshot, false) : '?';
  return {elapsed:started>0 ? agentAge(Date.now()-started*1000) : undefined,
    tokens:readout==='?' ? undefined : readout,
    calls:Number.isSafeInteger(snapshot && snapshot.model_calls) ? snapshot.model_calls
      : (usage && Number.isSafeInteger(usage.calls) ? usage.calls : undefined),
    tools:Number.isSafeInteger(snapshot && snapshot.tool_calls) ? snapshot.tool_calls : undefined,
    duration:Number.isFinite(snapshot && snapshot.elapsed_ms) ? runDuration(snapshot.elapsed_ms) : undefined};
}
function liveChildRows({sessions=[], dispatches=[], fleet={}, health={}, errors=[], runs={}} = {}) {
  const nodes=(fleet.nodes || []).filter(node=>node.kind!=='client');
  const localName=(nodes.find(node=>node.local_node) || {}).name || 'this node';
  const byId=new Map(sessions.map(session=>[session.id,session]));
  // Claim every known dispatch before filtering so historical/unknown tasks cannot
  // reappear as supposedly live merely through an unfinished ledger tail.
  const claimed=new Set(dispatches.map(task=>task.session_id).filter(Boolean));
  const running=runningSessions(health);
  const rows=[];
  // The card's word comes from `agentDisplayState` (components.js) and nowhere else. The task here is the
  // merge of both facts a row needs: the host's own record (`state` = `accepted`/`running`) and the
  // dispatch ledger under it (`dispatch_state`). The activity test below deliberately reads the raw
  // record - an accepted child is work still owed - while what a reader is told about it is the one
  // mapping: a receipt without a run is Queued, and the same child reads Running when its run starts.
  for(const task of agentLatestTasks(dispatches)) {
    if(!agentTaskActive(task)) continue;
    const session=byId.get(task.session_id);
    const id=task.execution_node || LOCAL_NODE;
    const node=namedNode(nodes,id);
    claimed.add(task.session_id);
    rows.push({key:'dispatch:'+task.subagent_id,source:'dispatch',task,
      subagent_id:task.subagent_id || '',session_id:task.session_id || '',
      title:task.title || (session && session.title) || task.prompt || 'Untitled child',
      state:agentDisplayState(task),detail:(session && session.state_detail) || '',
      stats:runStatsLine(runStatEntries(childRunStats(task,session,runs))),
      node:id,node_name:node ? node.name : id,node_peer:node ? !node.local_node : id!==LOCAL_NODE,
      node_source:node ? 'the machine the dispatcher sent this child to'
        : 'the dispatch record names a machine this node does not know'});
  }
  for(const session of sessions) {
    if(claimed.has(session.id) || !running.has(session.id)) continue;
    const child=!!session.parent_session_id || String(session.id).indexOf('child:')===0;
    if(!child) continue;
    rows.push({key:'session:'+session.id,source:'session',task:null,subagent_id:'',session_id:session.id,
      title:session.title || session.id,state:'running',detail:session.state_detail || '',
      stats:runStatsLine(runStatEntries(childRunStats(null,session,runs))),
      node:LOCAL_NODE,node_name:localName,node_peer:false,node_online:true,
      node_source:'no dispatch record: read from the ledger of the node that holds this session'});
  }
  // Rank, then arrival: a reader looking for what is working finds it first, and a child waiting for a
  // slot - Queued - sorts behind the children that hold one, instead of ahead of them because its
  // receipt is newer. Equal ranks keep the order the records arrived in.
  rows.sort((a,b)=>agentStateRank(a.state)-agentStateRank(b.state));
  // What this view cannot see is said elsewhere: a peer's own live children are not reachable from
  // here, and unfinished is not the same as active. Neither belongs in this panel's foot any more -
  // the rows are the answer, and a paragraph under them was the sentence a reader skipped. Only a
  // failed read is stated here, because an incomplete list must never look complete.
  const note=errors.length ? 'Not everything could be read: '+errors.join('; ')+'.' : '';
  return {rows,counts:subagentCounts(localName,health),note};
}

// ---- lanes: removed ----------------------------------------------------------------
//
// The orchestrator bar's second list grouped the spawned children by the checkout each was given
// (`/sessions`' `workspace_branch`, else `worktree`, else the node's own `main` checkout) and drew
// one card per checkout with that lane's key, its child count, its worktree path and a
// merged/retired/clean/main-only checklist folded across the lane's children. The operator sees and
// controls those children in the `Live Subagents` topic, so the cards are gone and this module no
// longer reads the ledger's workspace fields to group them.
//
// The four outcomes are NOT computed anywhere else any more: `main-only` (a lane that holds no
// branch and no worktree of its own, so its children work in the node's checkout) was answered here
// and printed only on those cards. What survives of the ledger read is the live list's own rows
// (`liveChildRows`), which state what is running and where, not what is owed on a checkout.

// The run counts this window already holds, per child session.
//
// A painted child keeps its renderer state (that is what makes its pane survive a repaint), and the
// run counts are part of it. That is the only place a `Live Subagents` row's `◈` `👣` `⚒` `◷` can come
// from without a second transcript read per row, so a child nobody has opened simply has no numbers
// here - which the row then omits rather than fills with zeros.
function runCountsByPane() {
  const runs={};
  for(const pane of orchestratorPanel?.allPanes?.() || []) {
    const counts=childRenderStates.get(pane.transcript)?.renderer?.runCounts;
    if(counts && pane.task?.session_id)runs[pane.task.session_id]=counts;
  }
  return runs;
}
function orchestratorDelay() {
  const base=!uiVisible()?15000:orchestratorPanel?.activeTasks?.length?2000:10000;
  return Math.max(base,orchestratorFailures?Math.min(30000,2000*2**Math.min(orchestratorFailures,4)):0);
}
// A dispatch THIS WINDOW has just been told is accepted, before any read has returned it.
//
// `subagents start` already answers with the dispatcher's own durable receipt - `subagent_id`,
// `title`, `model`, `profile`, `dispatch_state: queued` - and `subagents list` returns that same record
// on the next read. So the card's facts are in hand at acceptance time; what the operator experienced
// as "the dispatch card appears late" was the wait for the poll, not the placement. Measured on this
// node: a receipt recorded at 1792674347.03 with `dispatch_state: queued` was admitted at
// 1792674352.12 (5.1s of placement, one attempt), while this panel's next read was up to
// `orchestratorDelay()` 10000ms away - chosen from the PREVIOUS, empty, state - and only re-armed
// after a whole poll had finished. The admit time is not the gap; the poll wait is.
//
// This is not a second source of truth. The receipt is the record the read will return, keyed by the
// same `subagent_id`, so it is kept only until a read's own list carries that id and then dropped for
// good: one child keeps one row through queued -> running -> settled, and a stale receipt can never
// redraw a settled child as queued.
const acceptedDispatches=new Map();
// The children this panel draws, from the facts of its last read plus the dispatches accepted since.
// Both the poll and a fresh acceptance come through here, so a card cannot be drawn two ways.
function drawOrchestratorChildren() {
  if(!orchestratorPanel) return null;
  const polled=Array.isArray(orchestratorPanel.polled) ? orchestratorPanel.polled : [];
  const read=orchestratorPanel.read || {};
  // A dispatch the read has now answered for is the read's to draw; the receipt copy is dropped and
  // never re-added, which is what keeps one row per child across every later state.
  const answered=new Set(polled.map(task=>task && task.subagent_id).filter(Boolean));
  for(const id of [...acceptedDispatches.keys()]) if(answered.has(id)) acceptedDispatches.delete(id);
  // The children, as the panel reads them: the bar no longer groups them into cards, so the task
  // list is handed over as it is and `Live Subagents` remains the one place they are listed. One
  // local list feeds both setters: `data` is write-only on the element (it has no getter), so
  // reading it back would hand `liveChildRows` an undefined dispatch list and it would draw nothing.
  const dispatches=[...acceptedDispatches.values(),...polled];
  orchestratorPanel.data=dispatches;
  // The dispatches are not the whole truth about what is running: the session ledger and the node's
  // own subagent view are handed over too, with the source of each fact.
  orchestratorPanel.live=liveChildRows({sessions:read.sessions || [],dispatches,
    fleet:orchestratorPanel.fleet || {},health:read.health || {},errors:read.errors || [],
    // Run counts this window already holds, keyed by the child's session: a pinned pane painted
    // that child, so its own run counts are in hand and a card can state them. A child nobody has
    // painted has none here, and its card omits those pairs rather than inventing zeros.
    runs:runCountsByPane()});
  return orchestratorPanel.live;
}
// The dispatch card exists at the moment the dispatch is accepted, not at the next read.
//
// Reading again here (rather than shortening `orchestratorDelay`'s global interval, which is a
// battery/wake cost and not a latency fix) is the second half: the timer in flight was armed from the
// previous, idle state, so it is re-armed from the state that just changed.
function acceptDispatch(receipt) {
  if(!orchestratorPanel || !receipt || !receipt.subagent_id) return false;
  acceptedDispatches.set(receipt.subagent_id,receipt);
  // Before the panel's first read there are no sessions or counts to draw a list against, and a card
  // whose header says the node never reported its counts would be worse than a card a read away.
  if(orchestratorPanel.read) drawOrchestratorChildren();
  if(!orchestratorPolling) {
    clearTimeout(orchestratorTimer);
    orchestratorTimer=setTimeout(refreshOrchestrator,orchestratorPanel.read ? orchestratorDelay() : 0);
  }
  return true;
}
async function refreshOrchestrator() {
  if(!orchestratorPanel || orchestratorPolling)return;
  clearTimeout(orchestratorTimer);
  orchestratorPolling=true;
  try {
    // Placement/node configuration is not a live transcript dependency.
    const fleet=orchestratorPanel.fleet && Date.now()-orchestratorPanel.fleetAt<30000 ? orchestratorPanel.fleet : await orchestratorRequest({action:'fleet'});
    if(fleet!==orchestratorPanel.fleet)orchestratorPanel.fleetAt=Date.now();
    orchestratorPanel.fleet=fleet;
    if(!orchestratorPanel.configured)orchestratorPanel.configure(fleet);
    const list=await orchestratorRequest({action:'list'});
    // The dispatches are not the whole truth about what is running: read the session ledger and the
    // node's own subagent view too, and hand the panel every child with the source of each fact.
    const [sessions,health]=await Promise.all([orchestratorRead('sessions'),orchestratorRead('health')]);
    const sessionRows=(sessions.value && sessions.value.sessions) || [];
    // What this read answered, kept so an acceptance between two reads draws from the same facts the
    // poll's own rows are built from rather than from an invented one.
    orchestratorPanel.polled=list.subagents || [];
    orchestratorPanel.read={sessions:sessionRows,health:health.value || {},
      errors:[sessions.error,health.error].filter(Boolean)};
    drawOrchestratorChildren();
    if(!orchestratorPanel.restored) {
      orchestratorPanel.restored=true;
      let saved={};try { saved=JSON.parse(localStorage.getItem('wa-orchestrator-layout:'+session) || '{}'); } catch(error) { /* layout only */ }
      orchestratorPanel.drafts=new Map(saved.drafts || []);
      orchestratorPanel.restoring=true;
      for(const item of saved.panes || []) {
        const task=orchestratorPanel.activeTasks.find(task=>task.subagent_id===item.id);
        if(task)orchestratorPanel.pin(task).input.value=item.draft || '';
        else if(item.draft)orchestratorPanel.drafts.set(item.id,item.draft); // Hidden history must not lose an unsent draft.
      }
      orchestratorPanel.restoring=false;
    }
    for(const pane of orchestratorPanel.allPanes()) await refreshAgentPane(pane);
    orchestratorFailures=sessions.error||health.error?orchestratorFailures+1:0;
    orchestratorPanel.activeCount=orchestratorPanel.activeTasks.length;
  } catch(error) { orchestratorFailures++;orchestratorPanel.message='Orchestration unavailable: '+error.message; }
  finally {
    orchestratorPolling=false;
    if(orchestratorPanel?.isConnected)orchestratorTimer=setTimeout(refreshOrchestrator,orchestratorDelay());
  }
}
// A settled child's own words decide its footer where they are definite: a failure says `failed` and
// a cancellation says `unfinished`. A completion is left to the ledger's last row - the rule this
// window's own repaint already uses - because a child that stopped after a tool call ran to
// completion without answering, and `completed` over a stopped run is the contradiction this must
// not print.
function childRunState(task) {
  if(!task || !task.settled) return 'unfinished';
  if(task.state==='failed') return 'failed';
  if(task.state==='cancelled') return 'unfinished';
  return undefined;
}
// The page this view asks a child's transcript for, and what happens when the node refuses the size.
//
// `lua/core/session_view.lua` refuses a `byte_limit` above `MAX_BYTES - 2048`, and `MAX_BYTES` is
// lowered from 51200 to as little as 4096 by `WASM_AGENT_TOOL_OUTPUT_BYTES` - a supported setting under
// which a hard-coded 40960 made *every* child pane read "Conversation unavailable:
// invalid_session_byte_limit", with no transcript at all. No route reports that budget to a window, so
// this asks for the page it wants and, on that refusal, asks again with no byte budget at all (the
// node's own valid default) and says so in the pane: a conversation that silently shrank is a reader
// wondering where the rows went. The answer is remembered for every pane, because it is a fact about the
// node in front of us rather than about one child.
let panePageBytes=40960;
let panePageNote='';
let panePageNoteDetail='';
async function panePage(pane, options) {
  const target=pane.task.session_id;
  const validate=page=>{
    if(!options.message_id && page.session_id!==target)throw Error('native_session_identity_mismatch');
    return page;
  };
  const request={action:'session',id:pane.task.subagent_id,limit:200,...options};
  if(panePageBytes)request.byte_limit=panePageBytes;
  try { return validate(await orchestratorRequest(request)); }
  catch(error) {
    if(!panePageBytes || !/invalid_session_byte_limit/.test(String(error.message))) throw error;
    // The note is one line on purpose: it sits in the pane's status row, and a paragraph there would
    // take the room the transcript needs (measured: a 250-character note cost 75px of transcript, which
    // is the readability this pane exists for). The full reason travels in the row's title.
    panePageNote='page '+Math.round(panePageBytes/1024)+' KiB refused ('+error.message+'): reading the page size the node chooses';
    panePageNoteDetail='This node bounds a transcript page by its own tool-output budget '+
      '(WASM_AGENT_TOOL_OUTPUT_BYTES), which is smaller than the '+Math.round(panePageBytes/1024)+
      ' KiB page this view asked for. The pane renders the page the node returns instead, so a child\'s transcript '+
      'shows fewer rows here than it would on the default budget.';
    panePageBytes=0;
    delete request.byte_limit;
    return validate(await orchestratorRequest(request));
  }
}
// The rows to draw for one child: the node's newest page, extended backwards while that page opens
// on a `tool` row whose call sits just above it. In this renderer a result belongs to the call above
// it, so a page cut between them would draw nothing for evidence the reader came to see. The loop is
// bounded and normally never runs: one page is the whole conversation.
// Shared ordered ledger collector: callers supply their authenticated session page transport.
// It preserves original rows and identities and refuses cyclic paging rather than inventing history.
async function collectSessionHistory(readPage, firstPage=null) {
  let page=firstPage || await readPage({}),rows=page.messages||[],seen=new Set();
  while(page.has_more_before) {
    const cursor=page.next_before_seq ?? rows[0]?.seq;
    if(cursor==null || seen.has(cursor))throw Error('session_cursor_did_not_advance');
    seen.add(cursor);
    page=await readPage({before_seq:cursor});
    const earlier=(page.messages||[]).filter(row=>row.seq<cursor);
    if(!earlier.length)throw Error('session_history_incomplete');
    rows=earlier.concat(rows);
  }
  return rows;
}
// Owner-authenticated journal attachment shared by any session host. Ledger checkpoint precedes tail.
function sessionEventPage(thread,key,after) {
  return apiFetch('run-events',{method:'POST',headers:apiHeaders({'Content-Type':'application/json'}),body:JSON.stringify({thread,run_id:runKey(key),after})});
}
const sessionAttachPending=new Map();
async function attachSessionJournal(thread,readHistory) {
  const key=activeNode+'|'+thread;
  if(sessionAttachPending.has(key))return sessionAttachPending.get(key);
  const pending=attachSessionJournalOnce(thread,readHistory);
  sessionAttachPending.set(key,pending);
  try{return await pending;}finally{if(sessionAttachPending.get(key)===pending)sessionAttachPending.delete(key);}
}
async function attachSessionJournalOnce(thread, readHistory) {
  let rows=await readHistory();
  const response=await apiFetch('runs',{method:'POST',headers:apiHeaders({'Content-Type':'application/json'}),body:JSON.stringify({action:'status',thread})});
  const status=await response.json();
  if(!response.ok || status.ok!==true || status.conversation!==thread)throw Error('session_run_status_unavailable');
  const runs=(status.runs||[]).filter(row=>runKey(row)!==null);
  const live=runs.filter(run=>/^(running|queued|not_started)$/.test(run.state));
  const current=(live.length?live:runs).sort((a,b)=>BigInt(runKey(a))<BigInt(runKey(b))?-1:1).at(-1);
  if(!current)return {rows,events:[],state:'unknown'};
  const events=[];let after=0,checkpoint=null,seen=new Set();
  for(;;){
    const replayResponse=await sessionEventPage(thread,runKey(current),after);
    const replay=await replayResponse.json();
    if(!replayResponse.ok || runKey(replay)!==runKey(current))throw Error('session_replay_identity_mismatch');
    if(checkpoint===null || checkpoint!==replay.checkpoint_seq){
      checkpoint=replay.checkpoint_seq;rows=await readHistory();
      const loaded=rows.reduce((max,row)=>Math.max(max,Number(row.seq)||0),0);
      if(Number(replay.checkpoint_message_seq)>loaded)throw Error('session_checkpoint_not_loaded');
      events.length=0;seen.clear();
    }
    for(const item of replay.events||[])if(!seen.has(item.seq)){seen.add(item.seq);events.push(item.event);}
    if(!replay.has_more)break;
    if(replay.next_seq<=after)throw Error('session_event_cursor_did_not_advance');
    after=replay.next_seq;
  }
  return {rows,events,state:current.state,runKey:runKey(current)};
}
async function nativeSessionTask(thread, signal) {
  if(!thread)return null;
  const response=await apiFetch('subagents',{method:'POST',headers:apiHeaders({'Content-Type':'application/json'}),
    body:JSON.stringify({action:'lookup_session',conversation_id:thread}),signal});
  const result=await response.json();
  if(!response.ok || result.error)throw Error(result.error||'native_session_discovery_unavailable');
  if (result.found === false && result.task == null) return null;
  if (result.found !== true || !result.task || typeof result.task !== 'object') throw Error('native_session_lookup_contract_invalid');
  const task=result.task;
  if(task.session_id!==thread || task.transport!=='native') throw Error('native_session_lookup_identity_mismatch');
  // node_id may be '' - a local session's own node (server.lua treats '' as this node); it is compared
  // for equality, never addressed. Requiring it non-empty refused every native child of a local thread
  // (release gate recoveryWindows, 04/11). The event identity proper must be present.
  if (![task.subagent_id, task.task_id, task.attempt_id, task.event_node_id, task.event_epoch]
    .every(value => typeof value === 'string' && value.length > 0) || typeof task.node_id !== 'string')
    throw Error('native_event_identity_unavailable');
  return task;
}
// Native identity is intentionally opaque; never feed it to runKey or /run-events.
async function attachNativeJournal(task, readHistory, viewing=()=>true, previous=null) {
  const identity={id:task.subagent_id,attempt_id:task.attempt_id,session_id:task.session_id,
    node_id:task.node_id,event_node_id:task.event_node_id,event_epoch:task.event_epoch};
  if(!identity.id || !identity.attempt_id || !identity.event_node_id || !identity.event_epoch)throw Error('native_event_identity_unavailable');
  // A pane follows its last validated cursor. Main-chat recovery may still ask
  // for a fresh attachment. Checkpoint changes reload the unmodified ledger.
  let rows=previous?.rows || [],after=previous?.nextSeq || 0,checkpoint=previous?.checkpointSeq ?? null;
  let events=previous?.events.slice() || [],raw=previous?.raw.slice() || [];
  let seen=new Set(raw.map(item=>item.seq)),last;
  if(!viewing())throw Error('native_session_view_changed');
  for(;;) {
    const page=await orchestratorRequest({action:'events',...identity,after});
    if(!viewing())throw Error('native_session_view_changed');
    if(page.transport!=='native' || page.task_id!==task.task_id || page.attempt_id!==identity.attempt_id ||
      page.session_id!==identity.session_id || page.node_id!==identity.node_id || page.event_node_id!==identity.event_node_id || page.event_epoch!==identity.event_epoch)
      throw Error('native_event_identity_mismatch');
    if(page.durable!==true)throw Error('native_event_evidence_unavailable');
    if(!Number.isSafeInteger(page.checkpoint_seq) || page.checkpoint_seq<0 ||
      (checkpoint!==null && page.checkpoint_seq<checkpoint))throw Error('native_event_checkpoint_regressed');
    if(checkpoint!==page.checkpoint_seq) {
      rows=await readHistory();
      if(!viewing())throw Error('native_session_view_changed');
      const loaded=rows.reduce((max,row)=>Math.max(max,Number(row.seq)||0),0);
      if(Number(page.checkpoint_message_seq)>loaded)throw Error('native_session_checkpoint_not_loaded');
      checkpoint=page.checkpoint_seq;events=[];raw=[];seen.clear();after=Number(checkpoint)||0;
    }
    for(const item of page.events||[]) {
      if(!Number.isSafeInteger(item.seq) || item.seq<=Number(checkpoint))throw Error('native_event_sequence_invalid');
      if(seen.has(item.seq)) {
        if(JSON.stringify(raw.find(row=>row.seq===item.seq))!==JSON.stringify(item))throw Error('native_event_identity_changed');
      }else {
        if(item.seq!==(raw.at(-1)?.seq||Number(checkpoint))+1)throw Error('native_event_sequence_gap');
        seen.add(item.seq);events.push(item.event);raw.push(item);
      }
    }
    if(page.next_seq!==(raw.at(-1)?.seq||Number(checkpoint)))throw Error('native_event_cursor_incomplete');
    last=page;
    if(!page.has_more)break;
    if(!Number.isSafeInteger(page.next_seq) || page.next_seq<=after)throw Error('native_event_cursor_did_not_advance');
    after=page.next_seq;
  }
  return {rows,events,raw,state:last.state,settled:last.settled,identity,checkpointSeq:checkpoint,nextSeq:last.next_seq};
}
async function syncNativeSession(target,epoch,node) {
  const credential=session,submission=submissionEpoch;
  const viewing=()=>target===chatSession && epoch===conversationEpoch && node===activeNode && credential===session && !busy && submission===submissionEpoch;
  const task=await nativeSessionTask(target);
  if(!viewing() || !task)return false;
  try {
    const pane={task};
    const attached=await attachNativeJournal(task,async()=>(await paneMessages(pane)).rows,viewing);
    if(!viewing())return true;
    if(retainNativeTerminal(transcript,task,attached.rows)) {
      setStatus('Native journal restored; stored messages and previously seen output retained.');
      transcriptReady=true;
      return true;
    }
    const painted=JSON.stringify([attached.identity,attached.rows,attached.raw,attached.state]);
    if(painted!==nativeSessionPainted) {
      rememberPlace();
      repaintMessages(attached.rows,{state:childRunState({...task,state:attached.state}),active:!attached.settled});
      renderJournalEvents(attached.events,attached.raw,attached.identity);
      followedSeq=attached.rows.reduce((max,row)=>Math.max(max,Number(row.seq)||0),0);
      restorePlace();nativeSessionPainted=painted;
      rememberNativeRows(transcript,task,attached.rows,attached.raw);
    }
    liveEventSeq=attached.nextSeq;liveCheckpointSeq=attached.checkpointSeq;
    transcriptReady=true;
  }catch(error){
    if(viewing()) {
      let note='Native live journal unavailable: '+error.message;
      // Only storage unavailability permits a ledger fallback; identity/cursor refusals do not.
      if(nativeJournalUnavailable(error))try {
        const result=await paneMessages({task});
        if(!viewing())return true;
        const terminal={...task,...result.task};
        if(terminal.settled) {
          retainNativeTerminal(transcript,task,result.rows,true,terminal);
          followedSeq=result.rows.reduce((max,row)=>Math.max(max,Number(row.seq)||0),0);
          transcriptReady=true;
          note+='; showing stored terminal messages. Previously seen output retained; raw history gap remains.';
        }
      }catch(fallback){note+='; stored messages unavailable: '+fallback.message;}
      if(viewing())setStatus(note);
    }
  }
  return true;
}
const nativeRetainedViews=new WeakMap();
function nativeViewKey(task) {
  return JSON.stringify([session,activeNode,conversationEpoch,task.task_id,task.subagent_id,task.session_id,
    task.attempt_id,task.node_id,task.event_node_id,task.event_epoch]);
}
function nativeJournalUnavailable(error) {
  return /^(native_event_evidence_unavailable|native_event_journal_(read|write)_failed)(:|$)/.test(error.message);
}
function rememberNativeRows(container,task,rows,raw=[]) {
  const ids=new Set(rows.map(row=>String(row.id||row.seq)));
  for(const item of raw)if(item.event?.message_id)ids.add(String(item.event.message_id));
  nativeRetainedViews.set(container,{key:nativeViewKey(task),ids,terminal:false});
}
// During a terminal journal gap, append authenticated ledger messages through the shared
// renderer. Keep the existing DOM (raw identities, folds and scroll anchors) intact. Once
// the journal returns, retain this explicitly mixed-source view rather than replaying it.
function retainNativeTerminal(container,task,rows,gap=false,terminal=task) {
  const key=nativeViewKey(task);
  let retained=nativeRetainedViews.get(container);
  if(retained?.key!==key)retained=null;
  if(!gap && !retained?.terminal)return false;
  if(!retained) {
    retained={key,ids:new Set(),terminal:false};
    const keys=Array.from(container.querySelectorAll('[data-ledger-key]'),element=>element.dataset.ledgerKey);
    for(const row of rows) {
      const id=String(row.id||row.seq);
      if(keys.some(key=>key===id||key.startsWith(id+':segment:')))retained.ids.add(id);
    }
    nativeRetainedViews.set(container,retained);
  }
  const missing=rows.filter(row=>!retained.ids.has(String(row.id||row.seq)));
  if(missing.length) {
    const place=transcriptPlace(container),staged=document.createElement('div');
    // Tool topics initialise when connected, including on a fresh ledger-only pane.
    staged.hidden=true;document.body.append(staged);
    try {
      const painted=paintChildTranscript(staged,missing,{state:childRunState(terminal),active:false});
      if(painted.failed)throw Error('native_terminal_messages_render_failed: '+painted.firstFailure);
      for(const element of staged.children)element.dataset.source='stored-session';
      container.append(...staged.childNodes);
    }finally{staged.remove();}
    restoreTranscriptPlace(container,place);
    for(const row of missing)retained.ids.add(String(row.id||row.seq));
  }
  retained.terminal=true;
  return true;
}
// Projection addresses cite genuine native event IDs until a reply supplies its durable message ID.
const journalPhaseClocks=new WeakMap();
function renderJournalEvents(events,raw,identity) {
  let clocks=journalPhaseClocks.get(transcript);
  if(!clocks){clocks=new Map();journalPhaseClocks.set(transcript,clocks);}
  for(const [i,event] of events.entries()) {
    const prior=runStepState?.active;
    handleEvent(event);
    if(rendererTask&&identity&&raw?.[i]&&runStepState?.active!==prior&&runStepState?.active) {
      const key=identity.attempt_id+':'+raw[i].seq;
      if(clocks.has(key))runStepState.active.started=clocks.get(key);
      else clocks.set(key,runStepState.active.started);
    }
    if(!identity||!raw?.[i])continue;
    const prefix='native:'+identity.attempt_id+':event:'+raw[i].seq;
    if(runBubble) {
      if(!runBubble.dataset.ledgerKey)runBubble.dataset.ledgerKey=prefix;
      for(const [n,el] of Array.from(runBubble.querySelectorAll('wa-run,wa-trace,wa-retry,wa-reasoning,wa-commentary,.seg')).entries())if(!el.dataset.ledgerKey){
        el.dataset.ledgerKey=prefix+':segment:'+n;el.dataset.liveAttempt=identity.attempt_id;el.dataset.liveChannel=event.type;
      }
    }
    if(event.type==='reply'&&event.message_id)for(const el of transcript.querySelectorAll('.seg[data-ledger-key],wa-reasoning[data-ledger-key]'))
      if(el.dataset.ledgerKey.startsWith(String(event.message_id)+':segment:')){
        el.dataset.liveAttempt=identity.attempt_id;el.dataset.liveChannel=el.tagName==='WA-REASONING'?'reasoning':'delta';
      }
  }
}
async function paneMessages(pane) {
  // More than the node's default page of eight rows, so a child's transcript is the conversation and
  // not just its tail. The node still bounds the page - by bytes, by its own budget - and answers with
  // an address for a row too large to send; the rows are then drawn by the window's own renderer.
  const page=await panePage(pane,{});
  let rows=page.has_more_before ? await collectSessionHistory(args=>panePage(pane,args),page) : (page.messages || []);
  for(let older=0; older<3 && rows[0]?.role==='tool'; older++) {
    const first=Number(rows[0].seq);
    if(!Number.isFinite(first) || first<=1) break;
    const before=await panePage(pane,{before_seq:first});
    const earlier=(before.messages || []).filter(row=>Number(row.seq)<first);
    if(!earlier.length) break;
    rows=earlier.concat(rows);
  }
  // Exact retrieval can span many requests; never fan out one read per row.
  for(let i=0;i<rows.length;i++)if(rows[i].omitted&&rows[i].id&&rows[i].evidence)
    rows[i]=await exactSessionRow(rows[i],options=>panePage(pane,options));
  if(rows.some(row=>row.session_id && row.session_id!==pane.task.session_id))throw Error('native_session_identity_mismatch');
  return {rows,task:page.task,mode:page.session?.mode,steering:page.steering,steeringMore:page.steering_more};
}
async function exactSessionRow(reference,readPage) {
  let offset=1,version=null,text='',bytes=null;
  for(;;) {
    const page=await readPage({message_id:reference.id,byte_offset:offset,...(version?{message_version:version}:{})});
    if(page.encoding!=='exact_message_json' || page.message_id!==reference.id || !page.message_version ||
      (version&&page.message_version!==version))throw Error('exact_message_identity_mismatch');
    version=page.message_version;
    if(bytes!==null&&bytes!==page.bytes)throw Error('exact_message_size_changed');
    bytes=page.bytes;text+=page.content;
    if(!Number.isSafeInteger(page.next_offset)||page.next_offset<=offset)throw Error('exact_message_cursor_did_not_advance');
    offset=page.next_offset;
    if(page.eof)break;
  }
  if(new TextEncoder().encode(text).length!==bytes || offset!==bytes+1)throw Error('exact_message_bytes_incomplete');
  const row=JSON.parse(text);
  if(row.id!==reference.id || row.seq!==reference.seq)throw Error('exact_message_identity_mismatch');
  return row;
}
const paneRefreshes=new WeakMap();
const paneJournals=new WeakMap();
const paneRetries=new WeakMap();
function paneReadFailed(pane,error) {
  const failures=(paneRetries.get(pane)?.failures || 0)+1;
  const delay=Math.min(30000,2000*2**Math.min(failures,4));
  paneRetries.set(pane,{failures,at:Date.now()+delay,key:nativeViewKey(pane.task)});
  pane.notice.setNotice('journal','Conversation refresh unavailable: '+error.message+'; retrying in '+delay/1000+'s. Previously loaded output retained.');
}
function refreshAgentPane(pane) {
  if(paneRetries.has(pane) && paneRetries.get(pane).key!==nativeViewKey(pane.task))paneRetries.delete(pane);
  if(Date.now()<(paneRetries.get(pane)?.at || 0))return Promise.resolve();
  if(paneRefreshes.has(pane))return paneRefreshes.get(pane);
  const pending=refreshAgentPaneOnce(pane).finally(()=>{if(paneRefreshes.get(pane)===pending)paneRefreshes.delete(pane);});
  paneRefreshes.set(pane,pending);
  return pending;
}
async function refreshAgentPaneOnce(pane) {
  if(!pane.task.session_id) { pane.notice.setNotice('journal',pane.task.error || 'Waiting for placement…'); return; }
  const target=pane.task.session_id,node=activeNode,attempt=pane.task.subagent_id,nativeAttempt=pane.task.attempt_id,credential=session;
  const viewing=()=>pane.isConnected && pane.task.session_id===target && pane.task.subagent_id===attempt && pane.task.attempt_id===nativeAttempt && activeNode===node && credential===session;
  try {
    const cached=paneJournals.get(pane);
    const previous=cached?.key===nativeViewKey(pane.task)?cached:null;
    if(previous?.settled && pane.task.settled && pane.painted && !paneRetries.has(pane) && Date.now()-previous.at<30000)return;
    let result=pane.task.transport==='native' ? null : await paneMessages(pane);
    if(!viewing())return;
    const history=async()=>{result=await paneMessages(pane);return result.rows;};
    let attached=null;
    let journalError='';
    try {
      const native=pane.task.transport==='native' ? pane.task : await orchestratorRequest({action:'status',id:attempt}).catch(error=>{
        if(/unknown_subagent/.test(error.message))return {};
        throw error;
      });
      if(!viewing())return;
      if(native.transport==='native'&&native.session_id===target) {
        attached=await attachNativeJournal(native,history,viewing,previous);
        if(viewing())paneJournals.set(pane,{...attached,key:nativeViewKey(pane.task),mode:result?.mode || previous?.mode,at:Date.now()});
      } else attached=await attachSessionJournal(pane.task.session_id,history);
    }catch(error){
      journalError='Live journal unavailable: '+error.message;
      if(viewing() && (pane.task.transport==='native' || /read_capacity_busy/.test(error.message)))paneReadFailed(pane,error);
    }
    if(!viewing())return;
    if(!attached && pane.task.transport==='native' && journalError &&
      !nativeJournalUnavailable({message:journalError.replace('Live journal unavailable: ','')}))return;
    if(!result) {
      const terminalGap=pane.task.settled && nativeJournalUnavailable({message:journalError.replace('Live journal unavailable: ','')});
      result=attached ? {rows:attached.rows,mode:previous?.mode} : previous && !terminalGap ? {rows:previous.rows,mode:previous.mode} : await paneMessages(pane);
    }
    if(!viewing())return;
    if(!attached && pane.task.transport==='native' && journalError) {
      const terminal={...pane.task,...result.task};
      if(nativeJournalUnavailable({message:journalError.replace('Live journal unavailable: ','')}) && terminal.settled) {
        retainNativeTerminal(pane.transcript,pane.task,result.rows,true,terminal);
        pane.task=terminal;
        pane.notice.setNotice('journal',journalError+'; showing stored terminal messages. Previously seen output retained; raw history gap remains.');
        return;
      }else if(pane.liveJournalAttached || !nativeJournalUnavailable({message:journalError.replace('Live journal unavailable: ','')})) {
        return;
      }
    }
    if(!attached && pane.liveJournalAttached && pane.painted && journalError) {
      return;
    }
    if(attached){
      if(attached.identity && retainNativeTerminal(pane.transcript,pane.task,attached.rows)) {
        pane.notice.setNotice('journal','Native journal restored; stored messages and previously seen output retained.');
        paneRetries.delete(pane);
        return;
      }
      pane.liveJournalAttached=!!(attached.identity||attached.runKey);
      pane.toggleAttribute('journal-attached',pane.liveJournalAttached);
      result.rows=attached.rows;result.events=attached.events;result.raw=attached.raw;result.identity=attached.identity;
      if(/^(completed|cancelled|failed)$/.test(attached.state))pane.task={...pane.task,state:attached.state,settled:true};
    }
    if(!pane.isConnected || pane.task.session_id!==target || pane.task.subagent_id!==attempt || activeNode!==node)return;
    // A placed task's control address is logical; a session echo may name its native attempt.
    if(result.task)pane.task={...pane.task,...result.task,subagent_id:attempt};
    const rows=result.rows;
    const contextSnapshots=rows.flatMap(row=>row.trace||[]).filter(span=>span.kind==='run_counts'&&span.context);
    const measured=contextSnapshots.filter(span=>span.context.estimated===false).at(-1)?.context;
    const latest=contextSnapshots.at(-1)?.context;
    if(latest) pane.task={...pane.task,context_readout:contextReadout(measured&&(!latest.model||measured.model===latest.model)?{...measured,capacity:latest.capacity}:latest)};
    // A repaint throws away the transcript's scroll position and its folded topics, so a poll that
    // found the same rows, the same state and the same in-flight call leaves the pane it found alone.
    const painted=JSON.stringify([rows,result.events,result.identity,result.raw,result.mode,result.steering,result.steeringMore,pane.task.state,pane.task.settled,
      pane.task.preview?.tool?.call_id]);
    if(painted!==pane.painted) {
      pane.painted=painted;
      // Preserve the reader's place while the shared ledger renderer appends/repaints.
      const position=transcriptPlace(pane.transcript);
      paintChildTranscript(pane.transcript,rows,{state:childRunState(pane.task),
        task:pane.task,mode:result.mode,steering:result.steering,stateAt:pane.task.settled_at,active:!pane.task.settled,liveTool:pane.task.preview?.tool,events:result.events,raw:result.raw,identity:result.identity});
      restoreTranscriptPlace(pane.transcript,position);
      if(result.identity)rememberNativeRows(pane.transcript,pane.task,rows,result.raw);
    }
    // What is left for the pane's own notice is what the shared transcript cannot say: a failure the
    // child reported, a page size this node refused, or nothing. `Ready for your next message.` used to
    // sit here, restating the `completed`/duration footer the run already draws in its own bubble.
    pane.notice.setNotice('journal',[panePageNote,journalError,pane.task.error,result.steeringMore?'Some queued steering receipts exceed this bounded page; full receipts remain available via steering_status.':''].filter(Boolean).join(' '));
    if(panePageNote)pane.notice.title=panePageNoteDetail;
    if(!journalError)paneRetries.delete(pane);
  } catch(error) { if(viewing())paneReadFailed(pane,error); }
}
function mountOrchestrator() {
  rememberNode(''); // This node owns the dispatcher; each task carries its destination.
  orchestratorPanel=document.createElement('wa-orchestrator');
  document.body.append(orchestratorPanel);
  if(native?.maximize)native.maximize();
  orchestratorPanel.addEventListener('input',saveOrchestratorLayout);
  // The panel's own left-bar topics are fed from the engine's node list, so the window needs that list.
  // This is the same read the engine menu makes, not a second poller.
  refreshNodes();
  orchestratorPanel.addEventListener('orchestrator-action',async event=>{
    const {action}=event.detail;
    if(action==='layout') {
      if(!orchestratorPanel.restoring)saveOrchestratorLayout();
      // Startup/poll already refreshes restored panes. A layout is not a reason
      // to reread every existing conversation (including promoted duplicates).
      if(!orchestratorPolling)for(const pane of orchestratorPanel.allPanes())if(!pane.painted)void refreshAgentPane(pane);
      return;
    }
    try {
      if(action==='save-placement') {
        await orchestratorRequest({action:'placement',policy:orchestratorPanel.policy});
        orchestratorPanel.fleet=null;
        orchestratorPanel.message='Node order and limits saved.';
      }
    } catch(error) { orchestratorPanel.message=error.message; }
  });
  orchestratorPanel.addEventListener('agent-action',async event=>{
    const {action,pane,text,key}=event.detail;
    if(!['message','steer','cancel'].includes(action))return;
    const button=pane.querySelector(action==='message' ? 'button[type="submit"]' : '[data-action="'+action+'"]');
    if(button)button.disabled=true;
    try {
      const receipt=await orchestratorRequest({action,id:pane.task.subagent_id,text,idempotency_key:key});
      if(action==='message' || action==='steer') {
        if(pane.input.value===text)pane.clearDraft();pane.submission=null;
        if(action==='message')pane.task={...receipt,execution_node:pane.task.execution_node};
        saveOrchestratorLayout();
      }
      if(action==='steer') {
        withChildRenderer(pane.transcript,pane.task,()=>renderSteering({...receipt,text}));
        pane.notice.setNotice('submission','');
      } else pane.notice.setNotice('submission',action==='message' ? 'Message accepted in this session.' : 'Cancellation requested.');
    } catch(error) { pane.notice.setNotice('submission',error.message); }
    finally { if(button)button.disabled=false; }
  });
  refreshOrchestrator();
}

function controlViewName(name) {
  return "control:" + (name || "this-node");
}

// In a view window, render that one component and nothing else. The section is moved out of the
// panel, because this window is not the chat: there is no conversation here to keep.
function applyViewMode() {
  const wanted = viewMode();
  if (!wanted) return false;
  const parts = wanted.split(":");
  const kind = parts[0];
  // The inspector window is the chat *itself* - the surface being inspected is the whole one - so nothing
  // is unmounted or stripped here, and the menu it keeps is the browser's. What it does need said is the
  // mode: a fresh window profile boots compact, and compact hides the panel, which would leave the
  // inspector pointed at an empty page.
  if (kind === INSPECT_VIEW) { applyMode("expanded"); return true; }
  document.body.classList.add("view-only");
  const target = parts[1] && parts[1] !== "this-node" ? parts.slice(1).join(":") : "";
  if (kind === "orchestrator") { mountOrchestrator(); return true; }
  if (kind === "control") {
    if (target) rememberNode(target);
    document.body.append(control);
    openControl(target);
  }
  if (kind === "patch") {
    // A view window is a client of the node like any other, so it fetches its own patch. Nothing is
    // passed through the main window: that is what makes it a view and not a screenshot of one.
    const params = new URLSearchParams(location.search);
    renderPatchView(params.get("message") || "", params.get("path") || "");
  }
  return true;
}

// A deep link can ask for a view directly: `?open=control:node` opens it in its own window, which
// is what a shortcut, a script or a test wants - and it is the same call the control button makes,
// so the two cannot drift.
function openFromQuery() {
  let wanted = "";
  try { wanted = new URLSearchParams(location.search).get("open") || ""; } catch (error) { wanted = ""; }
  if (!wanted) return false;
  const parts = wanted.split(":");
  const target = parts[1] && parts[1] !== "this-node" ? parts.slice(1).join(":") : "";
  if (parts[0] === "control") openControl(target);
  if (parts[0] === "orchestrator") openOrchestrator();
  return true;
}

function openControl(name) {
  balloon.close();
  const view = controlViewName(name);
  // Its own window when the shell can give it one - and never from inside a view, or opening the
  // control would open another window, which would open another.
  if (!viewMode() && native && typeof native.openView === "function") {
    native.openView(view, viewUrl(view));
    return;
  }
  controlNode = name || "client";
  document.body.classList.add("control");
  control.hidden = false;
  controlTitle.textContent = "control · " + (name || "this node");
  controlCanvasSize = { w: 0, h: 0 };
  fetchFrame(true).then(() => { if (controlLive.checked) startLive(); });
}

// The control view at full size. "Fill the screen" has to be asked for in two places: the
// page can cover the window, and only the shell can give the page the screen. A control view
// is a desktop, not a message, so it does not belong inside the chat panel.
function setControlMaximized(on) {
  controlView.classList.toggle("maximized", on);
  // Also on the section, so descendant rules (the header staying reachable) can match.
  control.classList.toggle("maximized", on);
  controlMax.setAttribute("aria-pressed", on ? "true" : "false");
  controlMax.title = on ? "Leave full screen (Esc)" : "Fill the screen";
  if (native && native.maximize) {
    if (on) native.maximize();
    else native.expand();
  }
}

function closeControl() {
  // In its own window, closing means closing the window - the shell owns it. In the page it means
  // hiding the panel, because the panel is still the chat's.
  if (viewMode() && native && typeof native.closeView === "function") { native.closeView(); return; }
  // Leaving the control leaves the full screen too, or the chat would open inside a window
  // sized for a desktop.
  if (controlView.classList.contains("maximized")) setControlMaximized(false);
  document.body.classList.remove("control");
  control.hidden = true;
  control.classList.remove("maximized");
  if (controlTimer) { clearTimeout(controlTimer); controlTimer = null; }
}

controlCanvas.addEventListener("click", (event) => {
  const rect = controlCanvas.getBoundingClientRect();
  if (!rect.width || !controlScreen.w) return;
  const x = controlScreen.x + Math.round(((event.clientX - rect.left) / rect.width) * controlScreen.w);
  const y = controlScreen.y + Math.round(((event.clientY - rect.top) / rect.height) * controlScreen.h);
  clientAction({ action: "click", x, y });
});
controlKeys.addEventListener("submit", (event) => {
  event.preventDefault();
  const text = controlText.value;
  if (!text) return;
  controlText.value = "";
  clientAction({ action: "type", text });
});
controlMax.addEventListener("click", () => setControlMaximized(!controlView.classList.contains("maximized")));
// Escapable the way every other mode here is: the control that opened it, Escape, and closing
// the view. A mode you can only leave one way is a mode you can get stuck in.
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape" || control.hidden) return;
  event.preventDefault();
  if (controlView.classList.contains("maximized")) setControlMaximized(false);
  else closeControl();
});
controlRefresh.addEventListener("click", () => fetchFrame(true));
controlClose.addEventListener("click", closeControl);
controlLive.addEventListener("change", () => {
  if (controlLive.checked) startLive();
  else if (controlTimer) { clearTimeout(controlTimer); controlTimer = null; }
});

// ---- engine: nodes / spells / tools --------------------------------------
// ---- skills: what this node can be told to do -----------------------------
//
// Two different facts about one row, which is why the topic exists. The *description* is always
// in the model's context - that is how the agent knows a skill exists - while the *body* is only
// read when a task matches it. So "the agent has this skill" and "the agent can load it on
// demand" are separate claims, and a skill whose file cannot be read is listed here and useless
// to the model. Nothing on this screen is in context; looking loads nothing.
async function refreshSkills() {
  try {
    const response = await apiFetch("skills", { headers: apiHeaders() });
    // A node that does not serve this route answers with a plain "not found", and calling
    // `.json()` on that raises a SyntaxError - which reads like the UI is broken rather than the
    // node being older than the UI. Say which it is: a missing route is a normal thing to meet
    // when a window is newer than the node it is talking to.
    const text = await response.text();
    let payload = null;
    try { payload = JSON.parse(text); } catch (error) { payload = null; }
    if (!payload) {
      skillsNote.textContent = "not served";
      // Say what is actually missing. The route and the Lua function are both compiled into the
      // node binary - the UI is read from disk per request, which is why this file can be newer
      // than the node - so a *restart* of the same binary would change nothing. It needs a node
      // built from a tree that has them.
      skillsBox.textContent = "this node was built before the /skills route existed (HTTP " +
        response.status + ") - it needs a node built from the current tree, not a restart";
      return;
    }
    const skills = payload.skills || [];
    skillsNote.textContent = payload.count + " · " + payload.loadable + " loadable on demand";
    skillsBox.replaceChildren();
    if (!skills.length) {
      skillsBox.textContent = "no skills found";
      return;
    }
    for (const skill of skills) {
      const row = document.createElement("div");
      row.className = "skill-row";
      const name = document.createElement("span");
      name.className = "skill-name";
      name.textContent = skill.name;
      const meta = document.createElement("span");
      meta.className = "skill-meta";
      const tags = [skill.source];
      tags.push(skill.loadable ? skill.body_chars + " chars on demand" : "body unreadable");
      tags.push(skill.hidden ? "hidden from the model" : "described in context");
      meta.textContent = tags.join(" · ");
      const description = document.createElement("div");
      description.className = "skill-description";
      description.textContent = skill.description || "(no description)";
      row.append(name, meta, description);
      skillsBox.append(row);
    }
  } catch (error) {
    skillsNote.textContent = "unavailable";
    skillsBox.textContent = String(error);
  }
}

async function refreshSpells() {
  try {
    const payload = await (await apiFetch("spells", { headers: apiHeaders() })).json();
    const spells = payload.spells || [];
    spellsNote.textContent = spells.length + " saved";
    spellsBox.replaceChildren();
    if (!spells.length) {
      spellsBox.textContent = "no spells saved yet";
      return;
    }
    for (const spell of spells) {
      const row = document.createElement("div");
      row.className = "spell-row";
      const name = document.createElement("span");
      name.className = "spell-name";
      name.textContent = spell.name;
      const meta = document.createElement("span");
      meta.className = "spell-meta";
      const params = Object.keys(spell.params || {});
      const detail = `v${spell.version} · ${spell.steps} steps · ${spell.post} settle`;
      meta.textContent = detail + (params.length ? " · " + params.join(",") : "");
      const run = nodeButton("run", async () => {
        meta.textContent = "running…";
        const result = await (await apiFetch("spell", {
          method: "POST",
          headers: apiHeaders({ "Content-Type": "application/json" }),
          body: JSON.stringify({ name: spell.name }),
        })).json();
        meta.textContent = result.error ? "error: " + result.error : `ok · ${result.ms}ms · settled`;
      });
      row.append(name, meta, run);
      spellsBox.append(row);
    }
  } catch (error) {
    spellsBox.textContent = String(error);
  }
}

async function refreshTools() {
  try {
    const payload = await (await apiFetch("tools", { headers: apiHeaders() })).json();
    toolsBox.replaceChildren();
    for (const group of payload.tiers || []) {
      const block = document.createElement("div");
      block.className = "tier";
      const title = document.createElement("div");
      title.className = "tier-name";
      title.textContent = group.tier;
      block.append(title);
      for (const tool of group.tools) {
        const row = document.createElement("div");
        row.className = "tool-row";
        const name = document.createElement("span");
        name.className = "tool-name";
        name.textContent = tool.name;
        const desc = document.createElement("span");
        desc.className = "tool-desc";
        desc.textContent = tool.description || "";
        row.append(name, desc);
        block.append(row);
      }
      if (group.tier === "client") {
        for (const action of payload.client_actions || []) {
          const row = document.createElement("div");
          row.className = "tool-row";
          const name = document.createElement("span");
          name.className = "tool-name";
          name.textContent = "client." + action.name;
          const args = Object.keys(action.args || {}).join(", ");
          const desc = document.createElement("span");
          desc.className = "tool-desc";
          desc.textContent = (args ? "(" + args + ")" : "()") + (action.note ? "  " + action.note : "");
          row.append(name, desc);
          block.append(row);
        }
      }
      toolsBox.append(block);
    }
    // Selected configuration and tool schemas; no transcript or per-call settings.
    const preview = await (await apiFetch("model-configuration-preview", { headers: apiHeaders() })).json();
    if (preview.request) {
      const details = document.createElement("details");
      details.className = "request-preview";
      const summary = document.createElement("summary");
      summary.textContent = `selected configuration + tools · ${preview.tool_count} tools (not a model request)`;
      const pre = document.createElement("pre");
      pre.textContent = JSON.stringify(preview.request, null, 2);
      details.append(summary, pre);
      toolsBox.append(details);
    }
  } catch (error) {
    toolsBox.textContent = String(error);
  }
}

// Sessions: the agent's own transcripts, with traces. This is the debugging
// surface: open a session, flip it to debug, export it as a fixture.
// ---- sessions: the threads this node has had --------------------------------
//
// Ordered by last interaction - the route does that, and this view must not re-sort it, because
// "most recently used" is the only order that makes a long list usable. Named after their opening
// message, and searchable: keeping threads is only worth anything if you can find the one you mean,
// and a list you have to read top to bottom is not a way to find anything.
let sessionQuery = "";
let chatsOnly = false;
function supervisedSibling(row) {
  return row.objective === 'subagent' && !!row.parent_session_id && String(row.id).startsWith('sibling:');
}
function topLevelChat(row) {
  return supervisedSibling(row) || (!row.parent_session_id && row.objective !== 'subagent' && row.objective !== 'remote');
}
let sessionList = [];
// The last /health read, so a row can say it is running without one request per row, and the running
// set from that read so a poll repaints only when *which* sessions are live changes. Repainting on
// every poll would pull the cursor out of the search box while someone is typing in it.
let sessionHealth = null;
let sessionRunningKey = null;
let sessionLoaded = false;

// "3m ago" rather than a locale timestamp: in a list of threads, how long ago is the question, and
// the exact second is never the answer.
function ago(seconds) {
  const s = Math.max(0, Number(seconds) || 0);
  if (s < 60) return "just now";
  if (s < 3600) return Math.floor(s / 60) + "m ago";
  if (s < 86400) return Math.floor(s / 3600) + "h ago";
  if (s < 86400 * 7) return Math.floor(s / 86400) + "d ago";
  return new Date(Date.now() - s * 1000).toLocaleDateString();
}

function sessionMatches(session, query) {
  if (!query) return true;
  const haystack = [session.title, session.id, session.objective, session.state]
    .filter(Boolean).join(" ").toLowerCase();
  return query.toLowerCase().split(/\s+/).every((word) => haystack.includes(word));
}

// Which conversations the node is working on right now. /health carries an active owner per
// conversation (`runs`), the conversation each node-thread holds, and the run in `current` - any of the
// three means the thread is live, and reading it needs no node-thread of its own.
function runningSessions(health) {
  const ids = new Set();
  for (const run of health?.runs || []) if (run.conversation && activeRun(health, run.conversation)) ids.add(run.conversation);
  for (const nodeThread of health?.node_threads || []) if (sessionRunEntry(nodeThread)) ids.add(nodeThread.session);
  if (sessionRunEntry(health?.current)) ids.add(health.current.session);
  return ids;
}

// Fold one /health read into the already-rendered list without rebuilding it, so a session turns
// live the moment a run starts and turns back when it ends.
function applySessionHealth(health) {
  sessionHealth = health;
  if (!sessionLoaded) return;
  const key = Array.from(runningSessions(health)).sort().join(",");
  if (key === sessionRunningKey) return;
  sessionRunningKey = key;
  renderSessions();
}

// Continue a thread the node left unfinished.
//
// The node records what was lost and prints the command; it does not act on its own, because a
// repair nobody asked for destroys the evidence of the crash. That leaves a person to notice a
// badge and type a command, which is not recovery - this is the same thing as one click, sent to
// the node so the run runs where the session lives and the window can watch it.
function resumeSession(id, expectedSeq) {
  if (!id) return;
  rememberSession(id);
  return send("continue where you stopped", {
    session: id, ...(expectedSeq === undefined ? {} : { resumeSeq: expectedSeq }),
  });
}

function renderSessions() {
  const shown = sessionList.filter((session) => (!chatsOnly || topLevelChat(session)) && sessionMatches(session, sessionQuery));
  const running = runningSessions(sessionHealth);
  sessionsNote.textContent = sessionQuery || chatsOnly
    ? `${shown.length} of ${sessionList.length} sessions`
    : `${sessionList.length} sessions · most recent first`;
  // The search row is re-appended on every render, not replaced by it: a filter box that vanishes
  // when you type in it is not a filter box.
  sessionsBox.replaceChildren(sessionSearch());
  if (!sessionList.length) {
    const empty = document.createElement("div");
    empty.textContent = "no sessions yet";
    sessionsBox.append(empty);
    return;
  }
  if (!shown.length) {
    const empty = document.createElement("div");
    empty.textContent = "nothing matches " + JSON.stringify(sessionQuery);
    sessionsBox.append(empty);
    return;
  }
  // The route already orders by last use; sorting here too keeps that true if a cached list is ever
  // merged with live state, and makes "the last used is at the top" a property of the view rather
  // than a promise about the node.
  const ordered = shown.slice().sort((a, b) =>
    (Number(b.updated_at) || Number(b.started_at) || 0) - (Number(a.updated_at) || Number(a.started_at) || 0));
  for (const session of ordered) {
    const live = running.has(session.id);
    const row = document.createElement("div");
    row.className = "session-row" + (live ? " running" : "");
    row.dataset.session = session.id;
    const title = document.createElement("span");
    title.className = "session-title";
    // The id is the fallback, not the name: a thread whose first message could not name it is still
    // findable by the id it will be referred to by.
    title.textContent = session.title || session.id.slice(0, 8);
    title.title = session.id;
    const meta = document.createElement("span");
    meta.className = "session-meta";
    const when = ago((Date.now() / 1000) - (session.updated_at || session.started_at || 0));
    meta.textContent = `${session.message_count} runs · ${when}`;
    if (supervisedSibling(session)) meta.textContent = 'supervised sibling · ' + meta.textContent;
    row.append(title, meta);
    if (live) {
      // A run in flight is not an unfinished turn: its last recorded message is the prompt it is
      // answering, so "unfinished" would be true of the ledger and false of the node. The badge is
      // derived from /health, not from the ledger, for exactly that reason.
      const badge = document.createElement("span");
      badge.className = "session-state running";
      badge.innerHTML = '<span class="spinner" aria-hidden="true"></span>running';
      badge.title = "a run is in progress on this node";
      row.append(badge);
    } else if (session.state && session.state !== "answered" && session.state !== "empty") {
      // Only when there is something to recover: a badge on every row would be noise, and "answered"
      // is the case that needs no attention. The reason is the API's own words, so the UI cannot
      // invent a different story.
      const badge = document.createElement("span");
      badge.className = "session-state " + session.state;
      badge.textContent = session.state;
      badge.title = session.state_detail || session.state;
      row.append(badge);
    }
    row.append(nodeButton("open", () => openSession(session.id)));
    row.append(nodeButton("inspect", () => openSessionById(session.id)));
    // A child session names the thread that spawned it; without this it is an orphan in the list.
    if (session.parent_session_id) {
      row.append(nodeButton("parent", () => openSession(session.parent_session_id)));
    }
    if (session.fork_parent_id) row.append(nodeButton('fork source',()=>openSession(session.fork_parent_id)));
    if (session.workspace_required) {
      const workspace=document.createElement('span'); workspace.className='session-meta';
      workspace.textContent='workspace: '+(session.workspace_state || 'unknown');
      workspace.title=session.worktree || session.workspace_error || ''; row.append(workspace);
      if(['allocated','releasing','release_unknown'].includes(session.workspace_state)) {
        const release=nodeButton('Release clean workspace',async()=>{
          release.disabled=true;
          try {
            await taskRequest('session/worktree',{session_id:session.id,action:'release'});
            await refreshSessions();
          } catch(error) { workspace.textContent='Workspace release refused: '+error.message; }
          finally { release.disabled=false; }
        });
        release.title='Remove only a verified clean, inactive, merged worktree. The branch and transcript remain.';
        row.append(release);
      }
    }
    // Only where there is something to recover, and named as what it does: the node's own words for
    // this are "continue where you stopped". A running turn has nothing to recover yet.
    if (!live && !supervisedSibling(session) && session.state === "unfinished") {
      row.append(nodeButton("continue", () => resumeSession(session.id)));
    }
    sessionsBox.append(row);
  }
}

async function refreshSessions() {
  try {
    // Sessions and health together: the list says what this node has been doing, and health says
    // which of those threads is being worked on right now. /health needs no node-thread, so this stays
    // answerable while a run holds the run node-thread.
    const [listResponse, health] = await Promise.all([
      apiFetch("sessions", { headers: apiHeaders() }),
      nodeHealth(1000),
    ]);
    const payload = await listResponse.json();
    sessionList = payload.sessions || [];
    sessionLoaded = true;
    sessionHealth = health;
    sessionRunningKey = Array.from(runningSessions(health)).sort().join(",");
    renderSessions();
  } catch (error) {
    sessionsNote.textContent = "unavailable";
    sessionsBox.textContent = String(error);
  }
}

// The search box is part of the topic rather than the markup because the topic is drawn from JS -
// and because a filter that survives re-rendering has to own its own element.
function sessionSearch() {
  const row = document.createElement("div");
  row.className = "session-search";
  const input = document.createElement("input");
  input.type = "search";
  input.id = "session-search";
  input.placeholder = "search threads";
  input.autocomplete = "off";
  input.value = sessionQuery;
  input.addEventListener("input", () => { sessionQuery = input.value.trim(); renderSessions(); });
  const create = nodeButton("new session", newThread);
  create.className = "session-new";
  const chats = nodeButton(chatsOnly ? 'all sessions' : 'chats', () => {
    chatsOnly = !chatsOnly;
    renderSessions();
  });
  row.append(input, chats, create);
  return row;
}

async function openSession(id) {
  // Opening a thread is also choosing it: from here on this window is *in* that conversation, so a
  // later respawn comes back to it instead of guessing.
  if (!id) return false;
  if (id === chatSession) {
    setEngine(false);
    return true;
  }
  detachConversationView();
  rememberBlankSession("");
  rememberSession(id);
  repaintMessages([]);
  setStatus("opening session…");
  setEngine(false);
  const opened = await restoreSession(id);
  if (opened && chatSession === id) {
    clearStatus();
    refreshMeta();
  }
  return opened;
}

async function openSessionById(id) {
  const payload = await (await apiFetch("session?id=" + encodeURIComponent(id), { headers: apiHeaders() })).json();
  if (payload.error) {
    sessionsBox.textContent = payload.error;
    return;
  }
  const session = payload.session;
  sessionsBox.replaceChildren();

  const bar = document.createElement("div");
  bar.className = "session-bar";
  bar.append(nodeButton("← sessions", () => refreshSessions()));
  bar.append(nodeButton(session.mode === "debug" ? "debug: on" : "debug: off", async () => {
    const next = session.mode === "debug" ? "default" : "debug";
    const node = activeNode, epoch = conversationEpoch;
    const response = await apiFetch("session/mode", {
      method: "POST",
      headers: apiHeaders({ "Content-Type": "application/json" }),
      body: JSON.stringify({ session_id: id, mode: next }),
    });
    const result = await response.json();
    if (activeNode !== node || conversationEpoch !== epoch) return;
    if (!response.ok || result.error) { setStatus('Debug mode not changed: ' + (result.error || response.status)); return; }
    if (chatSession === id) setTranscriptDebug(messages, result.mode);
    if (activeNode === node) openSessionById(id);
  }));
  bar.append(nodeButton("export fixture", async () => {
    const fixture = await (await apiFetch("session/fixture?id=" + encodeURIComponent(id), { headers: apiHeaders() })).json();
    const blob = new Blob([JSON.stringify(fixture, null, 2)], { type: "application/json" });
    const link = document.createElement("a");
    link.href = URL.createObjectURL(blob);
    link.download = `wasm-agent-session-${id.slice(0, 8)}.json`;
    link.click();
    URL.revokeObjectURL(link.href);
  }));
  sessionsBox.append(bar);

  if (session.summary) {
    const summary = document.createElement("div");
    summary.className = "session-summary";
    summary.textContent = "summary: " + session.summary;
    sessionsBox.append(summary);
  }

  for (const message of payload.messages || []) {
    const row = document.createElement("div");
    row.className = "message message-" + message.role + (message.ok ? "" : " bad");
    const head = document.createElement("div");
    head.className = "message-head";
    head.textContent = [
      message.seq, message.role, message.tool_name, message.ms ? message.ms + "ms" : "",
      message.tokens ? message.tokens + " tok" : "",
    ].filter(Boolean).join(" · ");
    const body = document.createElement("div");
    body.className = "message-body";
    body.textContent = (message.content || "").slice(0, 1500);
    row.append(head, body);
    if (message.role !== 'summary' && Number.isInteger(Number(message.seq))) {
      const fork=nodeButton('Fork here',()=>forkSessionAt(id,Number(message.seq),fork));
      fork.title='Continue from this message in a separate conversation and clean worktree. File and external effects are not rolled back.';
      row.append(fork);
    }
    const trace = message.trace || [];
    if (trace.length) {
      const line = document.createElement("div");
      line.className = "message-trace";
      line.textContent = trace.map((span) => {
        const parts = [span.kind + (span.name ? "(" + span.name + ")" : "")];
        if (span.ms != null) parts.push(span.ms + "ms");
        if (span.ok === false) parts.push("FAILED");
        if (span.error) parts.push(span.error);
        return parts.join(" ");
      }).join("  →  ");
      row.append(line);
    }
    sessionsBox.append(row);
  }
}

// Topics that still need the run node-thread wait for the run to finish. Read-only topics such as nodes,
// sessions, and skills use the host's read node-threads and can be inspected during a run.
const pendingTopics = new Set();

const runWorkerTopics = new Set(['spells-box', 'tools-box']);

let tasksPolling = false;
async function taskRequest(route, body) {
  const response = await apiFetch(route, {method:body ? 'POST' : 'GET',headers:apiHeaders({'Content-Type':'application/json'}),...(body ? {body:JSON.stringify(body)} : {})});
  const value = await response.json();
  if (!response.ok || value.error) throw new Error(value.detail || value.error || `HTTP ${response.status}`);
  return value;
}
async function refreshTasks() {
  const panel = document.querySelector('#tasks-box wa-tasks');
  if (!panel || tasksPolling) return;
  if (activeNode) { panel.message='Select this node to manage its tasks. Remote task placement is not available here.'; return; }
  const account=session;
  tasksPolling=true;
  try {
    const [list,children,profiles] = await Promise.all([
      taskRequest('sessions'),taskRequest('subagents',{action:'list'}),taskRequest('subagents',{action:'profiles'})]);
    const runs={};
    const sessions=list.sessions || [];
    for (let offset=0;offset<sessions.length;offset+=4) {
      await Promise.all(sessions.slice(offset,offset+4).map(async item=>{
        const result=await taskRequest('runs',{action:'status',thread:item.id}); runs[item.id]=result.runs || [];
      }));
    }
    if (account!==session || activeNode) return;
    panel.data={sessions,tasks:children.subagents || [],profiles:profiles.profiles || [],runs,current:chatSession};
    panel.message=(profiles.errors || []).length ? 'Some profiles could not load: '+JSON.stringify(profiles.errors) :
      'Tasks use the selected model and approved profile. Accepted tasks may still be waiting or running; inspect the result before treating work as complete.';
  } catch(error) { if(account===session) panel.message='Tasks unavailable: '+error.message; }
  finally { tasksPolling=false; }
}
document.getElementById('tasks-box').addEventListener('task-action',async event=>{
  const {action,control,...detail}=event.detail;
  const panel=event.target.closest('wa-tasks');
  if (activeNode) { panel.message='Select this node before controlling its tasks.'; return; }
  if(!['refresh','open'].includes(action)) panel.actionSerial=(panel.actionSerial || 0)+1;
  const serial=panel.actionSerial;
  const showEvidence=(value,cursor)=>{if(serial===panel.actionSerial)panel.showEvidence(value,cursor);};
  if(control) control.disabled=true;
  try {
    if(action==='refresh') await refreshTasks();
    else if(action==='open') await openSession(detail.session);
    else if(action==='start') {
      const receipt=await taskRequest('subagents',{action:'start',thread:detail.parent,profile:detail.profile,
        prompt:detail.prompt,idempotency_key:detail.key});
      showEvidence(receipt); panel.prompt.value=''; panel.submission=null;
      // Drawn now, from the receipt this window was just handed, rather than on the panel's next read
      // (`acceptDispatch`); the read reconciles the same `subagent_id` into queued -> running.
      acceptDispatch(receipt);
      await refreshTasks();
    } else if(action==='result') showEvidence(await taskRequest('subagents',{action:'result',subagent_id:detail.id}));
    else if(action==='cancel') {
      showEvidence(await taskRequest('subagents',{action:'cancel',subagent_id:detail.id}));
      await refreshTasks();
    } else if(action==='inspect-run') {
      const [receipt,replay]=await Promise.all([
        taskRequest('runs',{action:'inspect',thread:detail.session,run_id:detail.runId}),
        taskRequest('run-events',{thread:detail.session,run_id:detail.runId,archive:true})]);
      if(serial!==panel.actionSerial)return;
      panel.runEvidence={receipt,pages:[replay]};
      showEvidence(panel.runEvidence,replay.has_more ? {...detail,after:replay.next_seq} : null);
    } else if(action==='more-output') {
      const replay=await taskRequest('run-events',{thread:detail.session,run_id:detail.runId,after:detail.after,archive:true});
      if(serial!==panel.actionSerial)return;
      panel.runEvidence.pages.push(replay);
      showEvidence(panel.runEvidence,replay.has_more ? {...detail,after:replay.next_seq} : null);
    } else if(action==='cancel-run') {
      showEvidence(await taskRequest('runs',{action:'cancel',thread:detail.session,run_id:detail.runId}));
      await refreshTasks();
    }
  } catch(error) { if(serial===panel.actionSerial)panel.message='Task action did not complete: '+error.message+'. Inspect the task list before retrying.'; }
  finally { if(action==='start') panel.finishSubmission(); else if(control)control.disabled=false; }
});
setInterval(()=>{if(uiVisible() && !document.getElementById('tasks-box').hidden) void refreshTasks();},3000);

async function forkSessionAt(id, seq, control) {
  control.disabled=true;
  try {
    const result=await taskRequest('session/fork',{session_id:id,before_seq:seq});
    if (!result.ok || !result.session_id) throw new Error('fork receipt is incomplete');
    await refreshSessions();
    await openSession(result.session_id);
  } catch(error) { setStatus('Fork failed at message '+seq+': '+error.message); }
  finally { control.disabled=false; }
}

let hookInventoryEpoch = 0;
function invalidateHookInventory() {
  hookInventoryEpoch++;
  const panel = document.querySelector('#hooks-box wa-hook-events');
  if (panel) panel.message = 'Hook inventory not loaded for this node. Expand hooks / events to read its catalogue.';
}
async function refreshHooks() {
  const box = document.getElementById('hooks-box');
  let panel = box.querySelector('wa-hook-events');
  if (!panel) { panel = document.createElement('wa-hook-events'); box.replaceChildren(panel); }
  const epoch = ++hookInventoryEpoch, node = activeNode, thread = chatSession, account = session, conversation = conversationEpoch;
  const current = () => epoch === hookInventoryEpoch && node === activeNode && thread === chatSession && account === session && conversation === conversationEpoch;
  panel.message = 'Loading hook/event inventory…';
  try {
    const response = await apiFetch('jobs', {method:'POST', headers:apiHeaders({'Content-Type':'application/json'}), body:JSON.stringify({action:'hooks'})});
    if (!current()) return;
    const payload = await response.json();
    if (!current()) return;
    if (!response.ok || payload.error) throw new Error(payload.detail || payload.error || `HTTP ${response.status}`);
    panel.catalogue = payload;
  } catch (error) { if (current()) panel.message = 'Hook inventory unavailable: ' + String(error.message || error); }
}

const mcpReads=new Map(),mcpControls=new Set(),mcpEpochs=new Map();
const mcpScope=()=>JSON.stringify([session||'',activeNode||'']);
async function mcpRequest(method,body,headers,timeout,controller=new AbortController(),options={}){
  const timer=setTimeout(()=>controller.abort(),timeout);
  try{const response=await apiFetch('mcp',{method,headers,signal:controller.signal,...(body?{body:JSON.stringify(body)}:{})});const payload=await response.json();
    // A refusal is a decision, not an unknown effect: the node answered, said `ok:false` and wrote nothing.
    // Reporting it as "response uncertain; never replay" would make an operator read a clean no as an
    // unknown outcome and stop trusting the control. Only a transport failure or an unhealthy body is
    // uncertain.
    if(response.ok&&payload&&payload.ok===false&&options.allowRefusal)return payload;
    if(!response.ok||payload.error||payload.registry_observation_error)throw Error(payload.error||payload.registry_observation_error||`HTTP ${response.status}`);return payload;
  }finally{clearTimeout(timer);}
}
async function refreshMcps(){
  const panel=document.querySelector('#mcp-box wa-mcps'),scope=mcpScope();panel.configureScope(scope);
  if(mcpReads.has(scope))return mcpReads.get(scope).promise;
  const epoch=mcpEpochs.get(scope)||0,controller=new AbortController();
  const headers=apiHeaders(),current=()=>mcpScope()===scope&&panel.scope===scope&&(mcpEpochs.get(scope)||0)===epoch;
  const promise=(async()=>{try{if(current())panel.message='Loading MCP connectors (no server starts)…';
    const payload=await mcpRequest('GET',null,headers,8000,controller);if(current())panel.inventory=payload;
  }catch(error){if(current())panel.message='MCP inventory unavailable; retained last data. Refresh to retry: '+String(error.message||error);}
  finally{if(mcpReads.get(scope)?.promise===promise)mcpReads.delete(scope);}})();mcpReads.set(scope,{promise,controller});return promise;
}
// `/mcp`: the same inventory `wa chat` prints - every connector registered here and every one a peer
// federates - opened in the engine view, from the one payload `GET /mcp` composes. Opening it is a read;
// nothing probes or connects until a button is pressed.
function openMcps(){
  setEngine(true);
  const content=document.getElementById('mcp-box');
  const head=document.querySelector('.engine-head[data-target="mcp-box"]');
  if(content&&content.hidden){
    content.hidden=false;
    const caret=head&&head.querySelector('.engine-caret');if(caret)caret.textContent='▾';
  }
  if(head)head.scrollIntoView({block:'nearest'});
  return refreshMcps();
}
// Why a control was refused, in the words of the rule that refused it, so the panel does not invent a
// failure where the node made a decision.
function mcpRefusalText(answer){
  const error=String((answer&&answer.error)||'not_changed'),
    hints={connector_registry_not_reported:'that peer reported its tools, not its registry, so it cannot be turned on or off from here',
      mcp_store_revision_changed:'the registry moved since this list was drawn; it is refreshed now',
      mcp_probe_required:'a connector is only enabled after a probe passed',
      forbidden:'read-only: turning a connector on or off needs a master',
      unknown_connector:'no connector has that key',
      unknown_peer:'that peer is not in the federation catalog'},
    hint=hints[error];
  const note=answer&&typeof answer.note==='string'?answer.note:'';
  return hint?`${error} - ${hint}`:(note?`${error} - ${note}`:error);
}
document.getElementById('mcp-box').addEventListener('mcp-action',async event=>{
  const {action,args}=event.detail;if(action==='list'){await refreshMcps();return;}
  const panel=document.querySelector('#mcp-box wa-mcps'),scope=mcpScope();if(mcpControls.has(scope))return;
  panel.configureScope(scope);if(!panel.data){panel.message='Load this node’s current registry before changing it.';return;}
  // The revision the row was drawn from, not a fresh one: a change that raced another writer must refuse
  // and say so instead of overwriting it. `toggle` is the `/mcp` path (local registry here, the peer's own
  // registry through the fabric); `probe`/`put` stay the registry actions they always were.
  const expected=(args&&args.expected_revision!=null)?args.expected_revision:panel.data.revision;
  const body={...args,action,expected_revision:expected},headers=apiHeaders({'Content-Type':'application/json'});
  mcpEpochs.set(scope,(mcpEpochs.get(scope)||0)+1);mcpReads.get(scope)?.controller.abort();mcpReads.delete(scope);
  mcpControls.add(scope);panel.busy=true;panel.message='Explicit MCP control pending; no automatic retry.';
  try{const answer=await mcpRequest('POST',body,headers,action==='probe'?120000:8000,undefined,{allowRefusal:true});
    if(answer&&answer.ok===false){if(mcpScope()===scope){await refreshMcps();panel.message='Not changed: '+mcpRefusalText(answer)+'.';}}
    else if(mcpScope()===scope)await refreshMcps();}
  catch(error){if(mcpScope()===scope)panel.message='MCP control failed or response uncertain; inspect/refresh before a new decision, never replay automatically: '+String(error.message||error);}
  finally{mcpControls.delete(scope);if(mcpScope()===scope)panel.busy=false;}
});

async function refreshJobs() {
  const box = document.getElementById('jobs-box');
  try {
    const response = await apiFetch('jobs', {headers: apiHeaders()});
    const payload = await response.json();
    if (!response.ok || payload.error) throw new Error(payload.error || `HTTP ${response.status}`);
    let panel = box.querySelector('wa-jobs');
    if (!panel) { panel = document.createElement('wa-jobs'); box.replaceChildren(panel); }
    panel.items = payload.jobs || [];
  } catch (error) { box.textContent = `Jobs unavailable: ${error}`; }
}
document.getElementById('jobs-box').addEventListener('job-toggle', async (event) => {
  const {id, enabled, control} = event.detail;
  try {
    const response = await apiFetch('jobs', {method: 'POST', headers: {...apiHeaders(), 'Content-Type': 'application/json'}, body: JSON.stringify({id, action: enabled ? 'enable' : 'disable'})});
    const payload = await response.json();
    if (!response.ok || payload.error) throw new Error(payload.error || `HTTP ${response.status}`);
    await refreshJobs();
  } catch (error) {
    control.disabled = false;
    let failure = document.getElementById('jobs-box').querySelector('.job-error');
    if (!failure) { failure = document.createElement('p'); failure.className = 'job-error'; document.getElementById('jobs-box').append(failure); }
    failure.textContent = `Job was not changed: ${error}`;
  }
});
// A control is the same route with the numbers, and the same rule as the toggle: the store's answer is
// what gets displayed. A refusal is the store's own words rather than a smoothed-over old value, because
// a number the operator believes they set and did not is worse than a sentence they have to read.
document.getElementById('jobs-box').addEventListener('job-controls', async (event) => {
  const {id, control, controls} = event.detail;
  try {
    const response = await apiFetch('jobs', {method: 'POST', headers: {...apiHeaders(), 'Content-Type': 'application/json'}, body: JSON.stringify({id, action: 'controls', controls})});
    const payload = await response.json();
    if (!response.ok || payload.error) throw new Error(payload.error || `HTTP ${response.status}`);
    await refreshJobs();
  } catch (error) {
    control.disabled = false;
    let failure = document.getElementById('jobs-box').querySelector('.job-error');
    if (!failure) { failure = document.createElement('p'); failure.className = 'job-error'; document.getElementById('jobs-box').append(failure); }
    failure.textContent = `Controls were not changed: ${error}`;
  }
});
function loadTopic(id) {
  const box = document.getElementById(id);
  if (busy && runWorkerTopics.has(id)) {
    // These topics still use a route on the run node-thread. Do not issue a request that would time out;
    // keep them queued and load them as soon as that node-thread is free.
    pendingTopics.add(id);
    if (box) box.textContent = "the node is busy with a run — this loads when it finishes";
    return;
  }
  pendingTopics.delete(id);
  if (id === "nodes-box") refreshNodes();
  else if (id === "sessions-box") refreshSessions();
  else if (id === "skills-box") refreshSkills();
  else if (id === "spells-box") refreshSpells();
  else if (id === "tools-box") refreshTools();
  else if (id === "mcp-box") refreshMcps();
  else if (id === "jobs-box") refreshJobs();
  else if (id === "hooks-box") refreshHooks();
  else if (id === "tasks-box") refreshTasks();
  else if (id === "notify-box") refreshNotifySupport();
}

/// Everything the engine was asked for while the node was busy, plus whatever is open, once it is free.
function reloadTopics() {
  for (const id of Array.from(pendingTopics)) loadTopic(id);
  for (const box of document.querySelectorAll(".engine-content")) {
    if (!box.hidden && box.id && !pendingTopics.has(box.id)) loadTopic(box.id);
  }
}

document.querySelectorAll(".engine-head").forEach((head) => {
  head.addEventListener("click", () => {
    const content = document.getElementById(head.dataset.target);
    const opening = content.hidden;
    content.hidden = !opening;
    const caret = head.querySelector(".engine-caret");
    if (caret) caret.textContent = opening ? "▾" : "▸";
    if (opening) loadTopic(head.dataset.target);
  });
});

// ---- engine: the notification bell (device-local, not a node setting) ----------------
// The card is the only switch for the OS notification, and its state comes from this window's own
// storage. It also carries the on-demand path: "send a test notification" is how the shell's identity
// and the raise path are checked without waiting for a real settlement (`wa-window.exe --notify-test`,
// printed in the card, does the same with no page involved at all).
notifyBellEl = document.getElementById("notify-bell");
notifyStateNoteEl = document.getElementById("notify-state");
notifyDetailEl = document.getElementById("notify-detail");
notifyResultEl = document.getElementById("notify-result");
notifyTestEl = document.getElementById("notify-test");
notifyBellEl.addEventListener("change", () => {
  setNotifyPreference(notifyBellEl.checked);
  paintNotifyResult(null);
  paintNotifyState();
});
notifyTestEl.addEventListener("click", async () => {
  notifyTestEl.disabled = true;
  notifyResultEl.dataset.delivered = "pending";
  notifyResultEl.textContent = "asking the shell…";
  paintNotifyResult(await raiseNotification({ title: "wasm-agent", body: "test notification from the wasm-agent window", diagnostic: true }));
  paintNotifyState();
});
paintNotifyState();

// ---- engine: the reviewer policy (the operator's stated policy, not a dispatch path) ---------
//
// A worker delivery is re-read by a reviewer with fresh context before it is accepted. That is the
// operator's policy, and this row is where it is stated: one line beside the checkbox says what it
// means, and the agent reads it from here. This build has no UI spawn path - children are started by
// the agent through its `subagent` tool - so the checkbox starts nothing, configures nothing and is
// wired to no dispatch: it is a statement about acceptance, not a control over a child.
//
// The value is device-local, in this window's own storage, under the one key **`wa.require-reviewer`**,
// stored as `1` or `0`. Absent means ON: a window that has never been told otherwise asks for a
// reviewer, which is the policy this build ships with. Unreadable storage reads as ON too - a device
// that cannot remember the choice has not been told to drop it.
const REQUIRE_REVIEWER_KEY = "wa.require-reviewer";

function requireReviewerPreference() {
  try { return localStorage.getItem(REQUIRE_REVIEWER_KEY) !== "0"; }
  catch (error) { return true; }
}

function setRequireReviewerPreference(on) {
  try { localStorage.setItem(REQUIRE_REVIEWER_KEY, on ? "1" : "0"); }
  catch (error) { /* device storage is optional; the row still shows the choice */ }
}

// The operator's policy about work, in a topic of its own at the top of the engine panel: the topics
// below it are the machine's inventory, and a policy about how a delivery is accepted is a different
// kind of thing, so it says so in its header instead of sitting loose above them. It is the house topic
// (`<wa-orchestrator-topic>`, built on `topicParts`) so it opens, chevrons and reads like every other
// topic here, and it is OPEN by default because a switch nobody can see is a switch nobody knows about.
// The `<label for>` gives the native checkbox its accessible name and its Tab stop, and
// `aria-describedby` attaches the meaning line as its description, so a screen reader hears what the
// switch does and not only what it is called.
const requireReviewerRow = document.createElement("div");
requireReviewerRow.className = "engine-policy";
const requireReviewerBox = document.createElement("input");
requireReviewerBox.type = "checkbox";
requireReviewerBox.id = "require-reviewer";
requireReviewerBox.checked = requireReviewerPreference();
const requireReviewerLabel = document.createElement("label");
requireReviewerLabel.className = "policy-name";
requireReviewerLabel.htmlFor = "require-reviewer";
requireReviewerLabel.textContent = "require reviewer";
const requireReviewerDetail = document.createElement("span");
requireReviewerDetail.className = "policy-detail";
requireReviewerDetail.id = "require-reviewer-detail";
requireReviewerDetail.textContent =
  "a worker delivery is re-read by a reviewer with fresh context before it is accepted";
requireReviewerBox.setAttribute("aria-describedby", "require-reviewer-detail");
requireReviewerRow.append(requireReviewerBox, requireReviewerLabel, requireReviewerDetail);
const requireReviewerTopic = document.createElement("wa-orchestrator-topic");
requireReviewerTopic.setAttribute("topic-class", "engine-policy-topic");
requireReviewerTopic.setAttribute("label", "Orchestrator");
requireReviewerTopic.setAttribute("glyph", "\u273a");
requireReviewerTopic.setAttribute("open", "");
requireReviewerTopic.body.append(requireReviewerRow);
const enginePanelBody = engineView.querySelector(".engine-body");
if (enginePanelBody) enginePanelBody.prepend(requireReviewerTopic);
requireReviewerBox.addEventListener("change", () => setRequireReviewerPreference(requireReviewerBox.checked));

// The policy, published so a page-level consumer can read it without scraping the DOM. It answers with
// what the row shows - the same value the change handler just stored - and it moves with the checkbox,
// because the box is the one state there is.
window.waRequireReviewer = () => requireReviewerBox.checked;

function setEngine(open) {
  document.body.classList.toggle("engine", open);
  engineView.hidden = !open;
  engineBtn.classList.toggle("active", open);
  if (open) {
    // The session list is the node's front door: opening the engine lists what this node has been
    // doing whether or not the topic is expanded, and whether or not a run is in flight. It runs
    // first because the label below is decoration - a missing `tools` must not blank the list.
    refreshSessions();
    engineSub.textContent = `${me.role} · ${(me.tools || []).length} tools`;
  }
}

engineBtn.addEventListener("click", () => setEngine(!document.body.classList.contains("engine")));
engineClose.addEventListener("click", () => setEngine(false));

// ---- terminal: shell on this machine + spell replay ----------------------
const termHistory = [];
let termIndex = 0;

function termWrite(text, kind = "") {
  const line = document.createElement("div");
  line.className = "term-line" + (kind ? " " + kind : "");
  line.textContent = text;
  termOut.append(line);
  termOut.scrollTop = termOut.scrollHeight;
}

async function runShell(command) {
  termWrite("> " + command, "cmd");
  const trimmed = command.trim();
  if (!trimmed) return;
  if (trimmed === ":clear") { termOut.replaceChildren(); return; }
  try {
    if (trimmed === ":spells" || trimmed === ":spell") {
      const payload = await (await apiFetch("spells", { headers: apiHeaders() })).json();
      if (payload.error) { termWrite(payload.error, "err"); return; }
      const spells = payload.spells || [];
      if (!spells.length) { termWrite("(no spells saved yet)", "meta"); return; }
      for (const spell of spells) {
        const params = Object.keys(spell.params || {});
        const settle = `${spell.post} settle`;
        termWrite(`  ${spell.name} v${spell.version} · ${spell.steps} steps · ${settle}${params.length ? " · params: " + params.join(",") : ""}  ${spell.description || ""}`, "meta");
      }
      return;
    }
    if (trimmed.startsWith(":run ")) {
      const name = trimmed.slice(5).trim();
      const payload = await (await apiFetch("spell", {
        method: "POST", headers: apiHeaders({ "Content-Type": "text/plain" }), body: name,
      })).json();
      termWrite(JSON.stringify(payload), payload.error ? "err" : "meta");
      return;
    }
    const payload = await (await apiFetch("shell", {
      method: "POST", headers: apiHeaders({ "Content-Type": "text/plain" }), body: command,
    })).json();
    if (payload.error) { termWrite(payload.error, "err"); return; }
    if (payload.stdout) termWrite(payload.stdout.replace(/\n$/, ""));
    if (payload.stderr) termWrite(payload.stderr.replace(/\n$/, ""), "err");
    if (payload.code) termWrite(`(exit ${payload.code})`, "meta");
  } catch (error) {
    termWrite(String(error), "err");
  }
}

let clientHost = "";
async function ensureHost() {
  if (clientHost) return;
  try {
    const payload = await (await apiFetch("shell", {
      method: "POST", headers: apiHeaders({ "Content-Type": "text/plain" }), body: "hostname",
    })).json();
    clientHost = (payload.stdout || "").trim() || "client";
    termTitle.textContent = "shell · " + clientHost;
  } catch (error) { /* leave the default title */ }
}

function setTerm(open) {
  document.body.classList.toggle("term", open);
  terminal.hidden = !open;
  termBtn.classList.toggle("active", open);
  if (open) {
    ensureHost();
    termCmd.focus();
  }
}

termBtn.addEventListener("click", () => setTerm(!document.body.classList.contains("term")));
termClose.addEventListener("click", () => setTerm(false));
document.addEventListener("keydown", (event) => {
  // Which key this is, is windowKey's answer (the table above); what it does here is this handler's.
  const key = windowKey(event);
  if (key === "key-escape") {
    if (document.body.classList.contains("engine")) { event.preventDefault(); setEngine(false); input.focus(); return; }
    if (document.body.classList.contains("term")) { event.preventDefault(); setTerm(false); input.focus(); return; }
    if (document.body.classList.contains("control")) { event.preventDefault(); closeControl(); return; }
    return;
  }
  // Ctrl+E and Ctrl+D are line editing keys inside a text field (end of line, delete forward on macOS and
  // in readline-style fields); the panel shortcuts apply only outside one.
  const editing = event.target && (event.target.isContentEditable || /^(INPUT|TEXTAREA)$/.test(event.target.tagName || ""));
  if (key === "key-shell") {
    event.preventDefault();
    setTerm(!document.body.classList.contains("term"));
  } else if (editing && (key === "key-engine" || key === "key-orchestrator")) {
    // leave the key to the field
  } else if (key === "key-engine") {
    event.preventDefault();
    setEngine(!document.body.classList.contains("engine"));
  } else if (key === "key-orchestrator") {
    // Ctrl+D would otherwise be the browser's bookmark gesture.
    event.preventDefault();
    openOrchestrator();
  }
});
termForm.addEventListener("submit", (event) => {
  event.preventDefault();
  const command = termCmd.value;
  termCmd.value = "";
  if (command.trim()) {
    termHistory.push(command);
    termIndex = termHistory.length;
  }
  runShell(command);
});
termCmd.addEventListener("keydown", (event) => {
  const key = windowKey(event);
  if (key === "key-arrow-up" && termHistory.length) {
    event.preventDefault();
    termIndex = Math.max(0, termIndex - 1);
    termCmd.value = termHistory[termIndex] || "";
  } else if (key === "key-arrow-down") {
    event.preventDefault();
    termIndex = Math.min(termHistory.length, termIndex + 1);
    termCmd.value = termHistory[termIndex] || "";
  }
});

// ---- menus ---------------------------------------------------------------
statusBtn.setAttribute("aria-expanded", "false");
userBtn.addEventListener("click", openUserMenu);
userMenu.addEventListener("close", () => userBtn.setAttribute("aria-expanded", "false"));

document.addEventListener("contextmenu", (event) => {
  // A window with no shell keeps the browser's own menu, and so does the *inspector* window: the shell
  // enables Chromium's default menu for every view, and in the inspector that menu IS the feature -
  // `Inspect element` opens the real DevTools. Every other window is this app's own surface and draws
  // this app's menu, exactly as it always has, the other views included (DESIGN.md §3).
  if (!native || viewMode() === INSPECT_VIEW) return;
  event.preventDefault();
  const items = [
    { label: "Collapse to avatar", action: () => { applyMode("compact"); native.compact(); } },
    { label: "Reload window", action: () => reload() },
  ];
  // The inspector is asked for from the window that owns the conversation: `openInspectWindow` refuses
  // from inside a view (a window opening a window is how you get two), so the item is offered where it
  // does something rather than offered everywhere and refused.
  if (!viewMode()) {
    // Immediately after the reload: both are "open this page again", and the inspector is the one that
    // opens it in a window the browser itself owns - with Chrome's own element inspection on it.
    items.push({ label: "inspect", action: () => openInspectWindow() });
  }
  items.push({ separator: true }, { label: "Close wasm-agent", danger: true, action: () => native.quit() });
  contextMenu.items = items;
  contextMenu.openAt(event.clientX, event.clientY);
});

// The draft and transcript do not depend on the Markdown renderer. Waiting for
// render.wasm before booting chat made a stalled asset leave an otherwise healthy
// page on "connecting" indefinitely, even when /version was also unavailable.
setupVoice();
restoreDraft();
input.addEventListener("input", saveDraft);
// A view page normally drops the chat and renders the one component it is for. The inspector is the
// exception: it is a view whose content *is* the chat, so it boots like the main window (transcript,
// settings, watchers) and only differs in the menu its window keeps.
const inspectWindow = viewMode() === INSPECT_VIEW;
const openingView = !!viewMode() && !inspectWindow;
if (!openingView) {
  sync("boot");
  setTimeout(openFromQuery, 400);
  // A presentation choice for this window only. Never gate chat on a font or a guest.
  if (!inspectWindow && new URLSearchParams(location.search).get("surface") === "guidance") {
    import("./omni.js").then(module => { openGuidance = module.guidance; })
      .catch(() => console.warn("Surface guidance unavailable; using chat"));
  }
  if (!inspectWindow && new URLSearchParams(location.search).get("surface") === "terminal") {
    const interaction = new AbortController();
    for (const type of ["keydown", "input", "pointerdown", "wheel", "pagehide"]) {
      window.addEventListener(type, () => interaction.abort(), {capture:true, passive:true, signal:interaction.signal});
    }
    import("./omni.js").then(({mount}) => mount(chatShell, interaction))
      .catch(error => console.warn("Terminal presentation unavailable; using chat:", error))
      .finally(() => interaction.abort());
  }
  // One release check per load, after the first paint rather than in front of it - the same shape as
  // Pi's startup version check, which is started and not awaited. It draws the row and the badge only
  // when this node is actually behind, and never turns a failed check into a visible fault.
  setTimeout(() => { void showUpdateBanner(); }, 1200);
}
// Views can wait for the renderer. Chat first draws readable fallback text;
// later transcript updates use Markdown once the renderer is ready.
window.rendererLoaded = loadRenderer().then(() => {
  if (openingView || inspectWindow) applyViewMode();
});
window.addEventListener("online", () => { if(!openingView)sync("online");else if(orchestratorPanel)void refreshOrchestrator(); });
watch();
if(!openingView)watchTurn();
// Restore clocks and reconcile immediately on return, not after a hidden-tab timer.
let uiResumeQueued=false;
function resumeUi() {
  document.body.classList.toggle('ui-resting',!uiVisible());
  if(!uiVisible() || uiResumeQueued)return;
  uiResumeQueued=true;
  queueMicrotask(()=>{
    uiResumeQueued=false;
    if(!uiVisible())return;
    updateRunElapsed();trace?.setAge();
    if(openingView) { if(orchestratorPanel)void refreshOrchestrator(); }
    else { metadataRefreshedAt=0;void ensureMeta();void watchTurn(); }
  });
}
document.addEventListener('visibilitychange',resumeUi);
window.addEventListener('focus',resumeUi);
if (!native) input.focus();

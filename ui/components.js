// Reusable UI components. See DESIGN.md.
//
// Extend these before creating new markup in app.js. Each component is a custom
// element, exposes state through attributes/properties, and emits CustomEvents.

// <wa-overlay> — base for anything that floats and closes on an outside press.
// Implements the close rule from DESIGN.md §3: it closes only when the pointer
// *press* originates outside the overlay and its anchor. A press that starts
// inside and is released outside keeps it open.
class WaVaultEntry extends HTMLElement {
  connectedCallback(){if(this._connected)return;this._connected=true;this._onMessage=event=>this.receive(event);window.addEventListener('message',this._onMessage);}
  disconnectedCallback(){window.removeEventListener('message',this._onMessage);this.clear();this._connected=false;}
  configure(config){
    const key=JSON.stringify(config||{});if(key===this._key)return;this.clear();this._key=key;this._config=config;
    const note=document.createElement('p');note.setAttribute('role','status');this.append(note);this.note=note;
    try{
      const url=new URL(config.url),parentOrigin=location.origin;
      if(url.origin===parentOrigin||url.pathname!=='/embed/go'||url.search||url.hash||url.username||url.password||!(url.protocol==='https:'||(url.protocol==='http:'&&['127.0.0.1','localhost','[::1]'].includes(url.hostname)))||!config.vault?.match(/^[a-f0-9-]{36}$/)||!config.scope?.match(/^[a-f0-9]{64}$/))throw Error('unsafe destination');
      this._origin=url.origin;this._channel=crypto.randomUUID();
      url.hash=new URLSearchParams({vault:config.vault,scope:config.scope,channel:this._channel,parent:parentOrigin});
      const frame=document.createElement('iframe');frame.title='Private OpenCode Go API-key entry — '+url.origin;frame.setAttribute('sandbox','allow-scripts allow-same-origin allow-forms');frame.referrerPolicy='no-referrer';frame.src=url.href;
      this.frame=frame;this.append(frame);note.textContent='Loading vault-owned private enrollment/key box…';
      this._timer=setTimeout(()=>{if(!this._ready&&this.note)this.note.textContent='Vault box unavailable: verify isolated service, TLS, identity and exact frame-ancestor origin. No credentials were sent by the parent.';},8000);
    }catch(_){note.textContent='Secure inline key entry requires a different HTTPS (or operator loopback) vault origin, exact identity and node/account scope. No local secret input is substituted.';}
  }
  set allowed(value){this._allowed=value===true;this.control('active',{allowed:this._allowed});}
  get config(){return this._config;}
  control(action,extra={}){if(this.frame&&this._origin&&this._ready)this.frame.contentWindow?.postMessage({type:'wa-vault-go-control',action,channel:this._channel,scope:this._config.scope,vault_id:this._config.vault,...extra},this._origin);}
  receive(event){
    const value=event.data;
    if(!this.frame||event.source!==this.frame.contentWindow||event.origin!==this._origin||!value||value.type!=='wa-vault-go'||value.channel!==this._channel||value.scope!==this._config.scope||value.vault_id!==this._config.vault)return;
    if(value.state==='ready'){this._ready=true;clearTimeout(this._timer);this.note.textContent='Private vault form loaded. Inputs belong to '+this._origin+'.';this.control('active',{allowed:!!this._allowed});return;}
    // Whitelist public receipt fields. No key/token, arbitrary payload, or parent auth header is relayed.
    if(!['intent','committed','held','close'].includes(value.state))return;
    const uuid=v=>typeof v==='string'&&/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(v);
    if(value.state==='intent'&&(!uuid(value.request)||!uuid(value.operation)||!(uuid(value.generation)||['absent','legacy'].includes(value.generation))))return;
    if(value.state==='committed'&&(!uuid(value.operation)||!uuid(value.generation)))return;
    this.dispatchEvent(new CustomEvent('vault-entry',{detail:{state:value.state,request:value.request,operation:value.operation,generation:value.generation},bubbles:true}));
  }
  clear(){clearTimeout(this._timer);this.control('close');this.frame?.remove();this.frame=null;this._ready=false;this._key=null;this.replaceChildren();}
}
customElements.define('wa-vault-entry',WaVaultEntry);

class WaProviderManager extends HTMLElement {
  connectedCallback(){this.render();}
  disconnectedCallback(){this.clearEntry();}
  set data(value){this._data=value;this.render();}
  set message(value){this._message=value;this.render();}
  set pending(value){this._pending=value;this.render();}
  set entryAllowed(value){const changed=this._entryAllowed!==value;this._entryAllowed=value;this.entry&&(this.entry.allowed=!!value&&!this._pending);if(changed&&value)this.render();}
  clearEntry(){this.entry?.clear();}
  render(){
    if(!this._body){
      this.className='provider-management';
      this.innerHTML='<h3>Provider management</h3><p>Opening changes no account or provider and never replays a failed request. Go secrets stay inside a separate-origin vault-owned box, never chat or the node.</p><div class="provider-rows"></div><p class="provider-quota"></p><p class="provider-message" role="status"></p><div class="provider-actions"></div>';
      this._body=this.querySelector('.provider-rows');this._rows=new Map();
    }
    const button=(parent,label,action,id)=>{const el=document.createElement('button');el.type='button';el.textContent=label;el.disabled=!!this._pending;el.addEventListener('click',()=>this.dispatchEvent(new CustomEvent('provider-action',{detail:{action,id}})));parent.append(el);};
    for(const row of this._data?.providers||[]){
      let section=this._rows.get(row.id);
      if(!section){section=document.createElement('section');section.innerHTML='<strong></strong><p class="provider-state"></p><p class="provider-route"></p><div class="provider-controls"></div><p class="provider-setup"></p>';this._rows.set(row.id,section);this._body.append(section);}
      section.querySelector('strong').textContent=row.label+' ('+row.id+')';
      section.querySelector('.provider-state').textContent='Configured: '+(row.configured??'unknown')+' · Enabled: '+(row.enabled??'unknown')+' · Source: '+row.source+' · Entitlement: unknown'+(row.error?' · Error present':'');
      section.querySelector('.provider-route').textContent=row.vault_url?'Broker: '+row.vault_url+' · Vault identity: '+(row.vault_id||'unknown'):'';
      const controls=section.querySelector('.provider-controls');controls.replaceChildren();button(controls,'Select for subsequent turns','select',row.id);
      const setup=section.querySelector('.provider-setup');setup.textContent='';
      if(row.id==='opencode-go'){
        if(!this.entry){this.entry=document.createElement('wa-vault-entry');section.append(this.entry);}
        if(row.source==='vault'&&row.embed_url&&this._data.embed_scope){if(this._entryAllowed||this.entry.frame)this.entry.configure({url:row.embed_url,vault:row.vault_id,scope:this._data.embed_scope,broker:row.vault_url});this.entry.allowed=!!this._entryAllowed&&!this._pending;}
        else{this.entry.clear();setup.textContent='Inline key box setup required: durable isolated Go vault, verified same proxy/admin identity, exact parent origin and nonsecret operator URL. No plaintext/native secret fallback.';}
      }else if(row.id==='openai-sub'){
        setup.textContent=row.configured?'Signed in with ChatGPT on this node.':'On this node open wa chat, choose /login → OpenAI and finish device sign-in. Then refresh here.';
      }else setup.textContent='Operator vault setup required. See docs/VAULT.md.';
    }
    if(this._data?.error){this.clearEntry();this._message='Management refused: '+this._data.error;}
    this.querySelector('.provider-quota').textContent=this._data?.quota||'';
    this.querySelector('.provider-message').textContent=this._message||'';
    const actions=this.querySelector('.provider-actions');actions.replaceChildren();button(actions,'Read status','refresh');button(actions,'Close','close');
  }
}
customElements.define('wa-provider-manager',WaProviderManager);

class WaOverlay extends HTMLElement {
  static get observedAttributes() { return ["open"]; }

  constructor() {
    super();
    this._pressInside = false;
    this._pressTracked = false;
    this._onDown = this._onDown.bind(this);
    this._onUp = this._onUp.bind(this);
    this._onKey = this._onKey.bind(this);
  }

  connectedCallback() {
    this.hidden = !this.open;
    document.addEventListener("pointerdown", this._onDown, true);
    document.addEventListener("pointerup", this._onUp, true);
    document.addEventListener("keydown", this._onKey);
  }

  disconnectedCallback() {
    document.removeEventListener("pointerdown", this._onDown, true);
    document.removeEventListener("pointerup", this._onUp, true);
    document.removeEventListener("keydown", this._onKey);
  }

  attributeChangedCallback() { this.hidden = !this.open; }

  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  get anchor() {
    const id = this.getAttribute("anchor");
    return id ? document.getElementById(id) : null;
  }

  static _within(node, target) {
    return Boolean(node) && target instanceof Node && node.contains(target);
  }

  _onDown(event) {
    if (!this.open) return;
    this._pressTracked = true;
    this._pressInside = WaOverlay._within(this, event.target)
      || WaOverlay._within(this.anchor, event.target);
  }

  _onUp() {
    if (!this.open || !this._pressTracked) return;
    this._pressTracked = false;
    if (!this._pressInside) this.close();
    this._pressInside = false;
  }

  _onKey(event) {
    if (event.key === "Escape" && this.open) this.close();
  }

  show() {
    if (this.open) return;
    this.open = true;
    this.dispatchEvent(new CustomEvent("open"));
  }

  close() {
    if (!this.open) return;
    this._pressTracked = false;
    this._pressInside = false;
    this.open = false;
    this.dispatchEvent(new CustomEvent("close"));
  }

  toggle() { this.open ? this.close() : this.show(); }
}
customElements.define("wa-overlay", WaOverlay);

// <wa-balloon> — an overlay anchored to a trigger element (`anchor` attribute).
class WaBalloon extends WaOverlay {}
customElements.define("wa-balloon", WaBalloon);

// <wa-menu> — an overlay positioned at a point, rendering `items`.
// Item shape: { label, action, danger?, separator? } for an action, or { element } for a
// control that belongs in the menu but is not a menu action - a field to edit, say. An
// element item is appended as it is: the menu does not wrap it in a button, because a
// click inside it must not be read as choosing the item.
class WaMenu extends WaOverlay {
  constructor() {
    super();
    this.items = [];
    this.selected = -1;
    this._buttons = [];
    this.classList.add("menu");
  }

  // `above: true` puts the menu's bottom edge at `y` instead of its top. A menu opened from
  // the footer has nowhere to go downward, and clamping it to the viewport bottom leaves it
  // covering the control that opened it.
  openAt(x, y, options = {}) {
    this.render();
    this.style.left = "0px";
    this.style.top = "0px";
    this.show();
    const rect = this.getBoundingClientRect();
    const maxX = window.innerWidth - rect.width - 5;
    const top = options.above ? y - rect.height - (options.inset || 0) : y;
    const maxY = window.innerHeight - rect.height - 5;
    this.style.left = Math.max(5, Math.min(x, maxX)) + "px";
    this.style.top = Math.max(5, Math.min(top, maxY)) + "px";
  }

  // The items a keyboard can land on: an item with no action is a heading, and a separator is
  // not a choice. Moving onto one would make Enter do nothing while the highlight said it would.
  _actionable() {
    const indexes = [];
    this.items.forEach((item, index) => {
      if (typeof item.action === "function") indexes.push(index);
    });
    return indexes;
  }

  // Keyboard selection lives here, not in the caller, because the highlight and the click
  // target must be the same thing: a menu whose arrow keys move something other than the item
  // a click would choose is a menu that lies about what Enter is about to do.
  move(delta) {
    const indexes = this._actionable();
    if (!indexes.length) return;
    const at = indexes.indexOf(this.selected);
    const next = at === -1
      ? (delta > 0 ? 0 : indexes.length - 1)
      : (at + delta + indexes.length) % indexes.length;
    this.selected = indexes[next];
    this._paint();
  }

  // Returns whether it chose anything, so a caller can decide what an Enter with no choice
  // means instead of guessing that it was handled.
  activate() {
    const item = this.items[this.selected];
    if (!item || typeof item.action !== "function") return false;
    this.close();
    item.action();
    return true;
  }

  _paint() {
    this.items.forEach((item, index) => {
      const button = this._buttons[index];
      if (button) button.classList.toggle("selected", index === this.selected);
    });
  }

  render() {
    this.replaceChildren();
    this.selected = -1;
    this._buttons = [];
    for (const item of this.items) {
      if (item.element) {
        this.append(item.element);
        this._buttons.push(null);
        continue;
      }
      if (item.separator) {
        const line = document.createElement("div");
        line.className = "menu-sep";
        this.append(line);
        this._buttons.push(null);
        continue;
      }
      const button = document.createElement("button");
      button.type = "button";
      button.className = "menu-item" + (item.danger ? " danger" : "") + (item.action ? "" : " muted");
      button.textContent = item.label;
      if (typeof item.action === "function") {
        button.addEventListener("click", () => {
          this.close();
          item.action();
        });
      } else {
        button.disabled = true;
      }
      this._buttons.push(button);
      this.append(button);
    }
  }
}
customElements.define("wa-menu", WaMenu);

// Measure once before permitting skipped rendering; never insert guessed heights into
// short/live transcripts. ResizeObserver is event-driven, not a scan or frame loop.
const messageRenderObserver=typeof ResizeObserver==='function' ? new ResizeObserver(entries=>{
  for(const entry of entries){
    const node=entry.target,owner=node.parentElement;
    if(!owner?.matches('.messages,.agent-transcript') || owner.children.length<60 || !node.nextElementSibling)continue;
    // Intrinsic size describes the content box, not border+padding; rounding
    // each bubble would accumulate scroll drift in long histories.
    const height=entry.contentRect.height;
    if(height<=0)continue;
    const size='auto '+height+'px';
    if(node.style.containIntrinsicSize!==size)node.style.containIntrinsicSize=size;
    node.classList.add('render-contained');
  }
}) : null;
// <wa-message> — a chat bubble. `role` is user|assistant; `.body` is writable.
class WaMessage extends HTMLElement {
  connectedCallback() { this._build();messageRenderObserver?.observe(this); }
  disconnectedCallback() { messageRenderObserver?.unobserve(this); }

  // Building is lazy so `element.body` works even before the element is in the
  // document. Reaching for `.body` right after createElement is the obvious
  // thing to do, and it used to throw ("Cannot read properties of undefined")
  // until the element happened to be connected.
  _build() {
    if (this._body) return;
    const role = this.getAttribute("role") === "user" ? "user" : "assistant";
    this.classList.add("msg", role);
    const who = document.createElement("div");
    who.className = "who";
    who.textContent = role === "user" ? "you" : "wasm-agent";
    this._body = document.createElement("div");
    this._body.className = "body";
    this.append(who, this._body);
  }

  get body() {
    this._build();
    return this._body;
  }
}
customElements.define("wa-message", WaMessage);

// A measured phase of a turn, alongside its existing tool and commentary topics.
class WaStep extends HTMLElement {
  connectedCallback() {
    if (this._label) return;
    this.classList.add("run-step");
    this._glyph = document.createElement("span");
    this._label = document.createElement("span");
    this._label.className = "run-step-label";
    this._age = document.createElement("span");
    this._age.className = "run-step-age";
    this.append(this._glyph, this._label, this._age);
  }
  setStep(label, state, ms) {
    this.connectedCallback();
    if(this.dataset.state!==state)this.dataset.state=state;
    const values=[[this._label,label],[this._glyph,state==='running'?'':state==='failed'?'!':state==='unfinished'?'?':'✓'],
      [this._age,ms==null?'duration unknown':Math.max(0,Math.floor(ms/1000))+'s']];
    for(const [node,text] of values)if(node.textContent!==text)node.textContent=text;
    const glyph=state==='running'?'spinner':'run-step-glyph';
    if(this._glyph.className!==glyph)this._glyph.className=glyph;
  }
}
customElements.define("wa-step", WaStep);

// <wa-trace> — one step's tool activity, collapsed into a topic.
//
// The transcript should read as steps, not as a wall of tool payloads: the
// header says what happened (how many calls, which tools, how long) and the body
// holds the sequential tool lines, hidden until the reader opens it. Failures are
// the exception - an error opens the topic, because a silent failure is worse
// than a noisy transcript (DESIGN.md).
// One topic header, in one place.
//
// <wa-trace>, <wa-run>, <wa-diff> and <wa-reasoning> are the same thing: a glyph, a label, a meta, a
// chevron that says it opens, and a body that starts hidden. Three of them built that by hand and the
// fourth - the thinking block - built a different one: taller, with its own padding, no chevron and no
// glyph, so it read as a different kind of thing rather than as another topic. The header *is* the
// standard, so it lives here and every topic asks for it.
// A topic's header may carry no glyph at all - `noGlyph` omits the glyph element rather than leaving an
// empty one in the row. That is a supported shape, not a trick: a node entry's header is the shared
// <wa-node> and its name is the whole header width, so a glyph in front of it would be a column of empty
// space between the chevron and the name it was supposed to label.
function topicParts(host, options) {
  const { className, glyph, label, bodyTag = "div", bodyClass, noGlyph = false } = options;
  host.classList.add("topic", className);
  const header = document.createElement("button");
  header.type = "button";
  header.className = "trace-head";
  header.setAttribute("aria-expanded", "false");
  const glyphEl = document.createElement("span");
  glyphEl.className = "trace-glyph";
  glyphEl.textContent = glyph;
  const labelEl = document.createElement("span");
  labelEl.className = "trace-label";
  labelEl.textContent = label;
  const metaEl = document.createElement("span");
  metaEl.className = "trace-meta";
  const chevron = document.createElement("span");
  chevron.className = "trace-chevron";
  chevron.textContent = "\u203a";
  if (noGlyph) header.append(labelEl, metaEl, chevron);
  else header.append(glyphEl, labelEl, metaEl, chevron);
  const body = document.createElement(bodyTag);
  body.className = "topic-body " + bodyClass;
  body.hidden = true;
  header.addEventListener("click", () => host.toggle());
  return { header, glyph: noGlyph ? null : glyphEl, label: labelEl, meta: metaEl, chevron, body };
}

// The chevron is the whole of "this opens": it points right when closed and down when open.
function topicChevron(chevron, open) {
  if (chevron) chevron.textContent = open ? "\u2304" : "\u203a";
}

// The pictures a turn carried. One renderer for every turn that can carry them - an ordinary sent
// message, and the steered turn that arrives mid-run - because two renderers would be two shapes a
// reader has to learn. `images` are the shell's own intake objects ({name, mime, data}): a file with
// no data URL was never read as a picture, so nothing is drawn for it.
function appendMessageImages(body, images) {
  const visible = (Array.isArray(images) ? images : []).filter((image) =>
    image && typeof image.data === "string" && image.data.startsWith("data:image/"));
  if (!visible.length) return null;
  const gallery = document.createElement("div");
  gallery.className = "message-images";
  for (const attachment of visible) {
    const image = document.createElement("img");
    image.className = "message-image";
    image.src = attachment.data;
    image.alt = attachment.name || "attached image";
    if (attachment.name) image.title = attachment.name;
    gallery.append(image);
  }
  body.append(gallery);
  return gallery;
}

// One renderer for one patch line, wherever a patch is drawn: the file balloon, the promoted patch
// window, and the change a tool row reports. The sign is in the text and the class carries the colour,
// so a reader can tell an addition from a removal at a glance and the same reading survives without
// colour. `+`/`-` are the two classes that matter; everything else is the section's own furniture.
function patchLineRow(line) {
  const row = document.createElement("span");
  row.className = "patch-line";
  if (line.startsWith("+++") || line.startsWith("---")) row.classList.add("patch-file");
  else if (line.startsWith("@@")) row.classList.add("patch-hunk");
  else if (line.startsWith("+")) row.classList.add("patch-add");
  else if (line.startsWith("-")) row.classList.add("patch-del");
  row.textContent = line === "" ? " " : line;
  return row;
}

class WaTrace extends HTMLElement {
  static get observedAttributes() { return ["open"]; }

  constructor() {
    super();
    this._lines = new Map();
    this._pending = [];
    this._decisions = new Map();
    this._count = 0;
    this._errors = 0;
    this._started = Date.now();
  }

  connectedCallback() {
    if (this._built) return;
    this._built = true;
    const parts = topicParts(this, {
      className: "trace", glyph: "\u2699", label: "working\u2026", bodyTag: "ol", bodyClass: "trace-body",
    });
    this._header = parts.header;
    this._glyph = parts.glyph;
    this._label = parts.label;
    this._meta = parts.meta;
    this._chevron = parts.chevron;
    this._body = parts.body;
    this.append(this._header, this._body);
  }

  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  attributeChangedCallback() {
    if (!this._body) return;
    this._body.hidden = !this.open;
    this._header.setAttribute("aria-expanded", String(this.open));
    this._chevron.textContent = this.open ? "\u2304" : "\u203a";
  }

  toggle() {
    // Remember the reader's choice: automatic collapsing must not fight it.
    this._userToggled = true;
    this.open = !this.open;
    this.dispatchEvent(new CustomEvent("toggle", { bubbles: true }));
  }

  // One click on a finished run used to call this to open every topic it swallowed ("show the
  // sequence, not another row of collapsed headers"). The operator's rule is the opposite now: only
  // THINKING topics print expanded; a tool/decision step is collapsed, and every other topic stays
  // collapsed until the reader opens it. So a fold is not an opening, and this must not touch `open`
  // either - it also used to clear `_userToggled`, which let a later fold overrule a reader who had
  // closed the topic by hand. The method stays because `collapseRun` asks each child for it (and
  // <wa-reasoning> has no such hook).
  reveal() {}

  // A streamed model decision is provisional until the matching `tool` event. Keep one row by
  // call id, then promote it in addTool() so selection appears before execution without duplication.
  // A DECISION/TOOL TOPIC IS COLLAPSED LIKE EVERY OTHER STEP (operator rule: only THINKING topics print
  // expanded; commentary is collapsed too, and the final answer is exempt). The page is what knows
  // whether this element took a decision - the provider's `decision` event - so that knowledge arrives
  // through this call and the fact lives on the ELEMENT (`data-decision`), never in the tag name: the
  // same <wa-trace> also holds a step that only called a tool. The fact is used for the header label
  // ("deciding…" while a call is still being selected), never to open the topic; `markDecision` is
  // idempotent because a call is promoted from "forming" to "running" in the same element. Nothing
  // here may overrule `_userToggled`.
  markDecision() {
    this.dataset.decision = 'true';
  }

  addDecision(callId, name, argumentsText, complete, previousCallId) {
    const id = String(callId || "");
    const oldId = String(previousCallId || "");
    this.markDecision();
    let decision = (oldId && this._decisions.get(oldId)) || this._decisions.get(id);
    if (!decision) {
      const line = document.createElement("li");
      line.className = "tool-line decision";
      const head = document.createElement("div");
      head.className = "tool-head";
      const label = document.createElement("span");
      label.className = "tool-title";
      const outcome = document.createElement("span");
      outcome.className = "tool-outcome";
      head.append(label, outcome);
      line.append(head);
      const output = document.createElement("div");
      output.className = "tool-output";
      line.append(output);
      const progress = document.createElement("div");
      progress.className = "tool-progress";
      progress.hidden = true;
      line.append(progress);
      decision = { line, label, output, progress, outcome, head };
      this._count += 1;
      this._body.append(line);
      this._header.classList.add("running");
    } else if (oldId && oldId !== id) {
      this._decisions.delete(oldId);
    }
    const strong = document.createElement("b");
    strong.textContent = name || "tool";
    decision.label.replaceChildren(strong);
    decision.output.textContent = argumentsText || "";
    decision.output.hidden = !argumentsText;
    decision.outcome.textContent = complete ? "selected" : "forming call";
    decision.line.classList.toggle("decision-complete", complete === true);
    this._decisions.set(id, decision);
    decision.line.dataset.callId = id;
    this._lines.set(name || "tool", decision.line);
    this._refresh();
  }

  // addTool(name, title, detail, bound) -> the line element, so the caller can fill the outcome.
  // `bound` is the call's deadline in seconds, when it has one: the line can then say how long it has
  // run *of* how long it may take, which is the question "bash" alone cannot answer.
  // `change` is what the call says it is about to do to a file, as patch lines (see `settle`).
  addTool(name, title, detail, bound, callId, change) {
    const decision = callId && this._decisions.get(String(callId));
    if (decision) {
      this._decisions.delete(String(callId));
      const strong = document.createElement("b");
      strong.textContent = name;
      decision.label.replaceChildren(strong, document.createTextNode(" " + (title || "")));
      decision.output.hidden = true;
      decision.output.textContent = "";
      decision.line.classList.remove("decision", "decision-complete");
      decision.line.classList.add("pending");
      decision.line.dataset.callId = String(callId);
      decision.outcome.textContent = "";
      this._lines.set(name, decision.line);
      this._pending.push({ line: decision.line, output: decision.output, progress: decision.progress,
        outcome: decision.outcome, head: decision.head, label: decision.label, change: change || null,
        started: Date.now(), bound: bound || null, callId: String(callId) });
      // The chosen call RUNS in the topic that chose it, so the element is still the same decision
      // topic. It keeps the state it already has: created collapsed, and opened only by the reader.
      // This promotion used to force it open, which is the expand-after-spawning the operator saw.
      this._refresh();
      this.setAge(0);
      return decision.line;
    }
    // NOT opened: a tool/decision topic is CREATED COLLAPSED and stays that way until the reader opens
    // it (operator rule: only THINKING topics print expanded; commentary is collapsed too, and the final
    // answer is exempt). This used to say `live: show the lines, not a count`, which opened the topic on
    // every step and then folded it when the step ended - the expand-then-collapse the operator saw.
    this._count += 1;
    const line = document.createElement("li");
    line.className = "tool-line pending";
    if (callId) line.dataset.callId = String(callId);
    const head = document.createElement("div");
    head.className = "tool-head";
    const label = document.createElement("span");
    label.className = "tool-title";
    const strong = document.createElement("b"); strong.textContent = name;
    label.append(strong, document.createTextNode(" " + (title || "")));
    const outcome = document.createElement("span");
    outcome.className = "tool-outcome";
    head.append(label, outcome);
    line.append(head);
    const output = document.createElement("div");
    output.className = "tool-output";
    output.hidden = true;
    if (detail) output.textContent = detail;
    line.append(output);
    // The running operation's newest line, while the call is in flight. A clock alone cannot
    // tell a build that is compiling from one that has hung, and the node already has the line.
    const progress = document.createElement("div");
    progress.className = "tool-progress";
    progress.hidden = true;
    line.append(progress);
    this._lines.set(name, line);
    this._pending.push({ line, output, progress, outcome, head, label, change: change || null,
      started: Date.now(), bound: bound || null, callId: callId || "" });
    this._body.append(line);
    this._header.classList.add("running");
    this._refresh();
    this.setAge(0);
    return line;
  }

  // setAge(seconds, bound) paints how long the pending call has been running, and against what limit.
  // Called by the page's one shared ticker with no arguments (it reads the pending line's own clock),
  // and by the UI test with an explicit age so the text can be checked without waiting a real second.
  setAge(seconds, bound) {
    const target = this._pending[0];
    if (!target) return;
    const elapsed = seconds === undefined ? (Date.now() - target.started) / 1000 : seconds;
    const text = `${Math.max(0, Math.floor(elapsed))}s`;
    const limit = bound === undefined ? target.bound : bound;
    const value=limit ? `${text} of ${Math.floor(limit)}s` : text;
    if(target.outcome.textContent!==value)target.outcome.textContent=value;
  }

  // setProgress(text) paints the running operation's newest output line under the oldest
  // pending tool call. The settled result clears it, because that is the fuller answer.
  setProgress(text) {
    const target = this._pending[0];
    if (!target) return;
    target.progress.textContent = text || "";
    target.progress.hidden = !text;
  }

  get pending() { return this._pending.length > 0; }

  hasPendingCall(callId) {
    return this._pending.some((target) => target.callId === callId);
  }

  // Tool calls in one decision execute in order; replay adds them all before their
  // result rows, so settle the oldest pending line, not the most recently added one.
  //
  // `paths` and the `change` the line was created with are what the row can show beyond the tool's
  // name: which file this call touched, and what it did to it. Both are optional, so a caller that has
  // neither renders exactly what it rendered before.
  settle(outcome, detail, failed, cancelled = false, paths = null) {
    const target = this._pending.shift();
    if (!target) return;
    target.progress.hidden = true;
    target.outcome.textContent = outcome || "";
    target.line.classList.remove("pending");
    target.line.classList.add(cancelled ? "cancelled" : failed ? "err" : "ok");
    if (detail) target.output.textContent = detail;
    // A change is shown only for a call that applied: drawing the edit a refused call asked for would
    // be the transcript claiming a change that is not on disk. The path is shown either way - a failed
    // write still names the file the reader has to look at.
    if (!failed && !cancelled) this._paintChange(target, target.change);
    this._paintPaths(target, paths);
    if (failed && !cancelled) {
      this._errors += 1;
      // An error is never hidden inside a collapsed topic: a failed call the reader never sees is a
      // run that looks fine. So the failing row's own output is shown when the topic is opened, the
      // topic opens itself once - and even that yields to the reader, because a topic they closed by
      // hand stays closed (its header carries the warning glyph and the outcome). This is the only
      // automatic opening the component still does, and both the main chat and a child pane arrive
      // here through this same shared method.
      target.output.hidden = false;
      if (!this._userToggled) this.open = true;
    }
    this._refresh();
  }

  // What this call changed, on the row itself, with the same lines and colours every other patch in the
  // window uses. Bounded by the caller: a tool row may not grow to the size of the file it changed, and
  // the lines that were left out are counted in the note rather than dropped silently.
  _paintChange(target, change) {
    const lines = (change && change.lines) || [];
    if (!lines.length || target.changeDrawn) return;
    target.changeDrawn = true;
    const block = document.createElement("div");
    block.className = "tool-diff";
    for (const line of lines) block.append(patchLineRow(line));
    if (change.note) {
      const note = document.createElement("span");
      note.className = "patch-note";
      note.textContent = change.note;
      block.append(note);
    }
    target.line.insertBefore(block, target.output);
  }

  // Which file(s) this call acted on, on the row itself. The row already shows a path for the tools
  // whose arguments carry one (the caller puts it in the title); this is for the paths only the
  // *result* knows, and for the names of the rest of a batch. What is drawn is elided to the tail the
  // window can afford; the full path stays in `title` (hover) and on the element's accessibility label,
  // and in the result payload the row carries either way.
  _paintPaths(target, paths) {
    const list = (paths || []).filter((entry) => entry && entry.label);
    if (!list.length) return;
    const shown = target.label.textContent || "";
    target.line.title = list.map((entry) => entry.full || entry.label).join("\n");
    const missing = list.filter((entry) => !shown.includes(entry.tail || entry.label));
    if (!missing.length) return;
    // Three names is as many as a row can carry before the outcome it is there to qualify is pushed
    // off a narrow window; the rest are counted.
    const element = document.createElement("span");
    element.className = "tool-path";
    element.textContent = missing.slice(0, 3).map((entry) => entry.label).join(" · ") +
      (missing.length > 3 ? " +" + (missing.length - 3) : "");
    element.title = missing.map((entry) => entry.full || entry.label).join("\n");
    element.setAttribute("aria-label", element.title);
    target.head.insertBefore(element, target.outcome);
  }

  // A replayed decision with no tool row is evidence of a missing result, not a live call.
  // Do not leave its clock running or claim that the tool succeeded/failed.
  unrecorded() {
    for (const target of this._pending) {
      target.progress.hidden = true;
      target.outcome.textContent = "result not recorded";
      target.line.classList.remove("pending");
      target.line.classList.add("unrecorded");
    }
    this._pending = [];
    this._refresh();
  }

  finish() {
    for (const decision of this._decisions.values()) {
      decision.outcome.textContent = "not executed";
      decision.line.classList.remove("decision", "decision-complete");
      decision.line.classList.add("unrecorded");
    }
    this._decisions.clear();
    this._header.classList.remove("running");
    this._done = true;
    // The step is over. A tool/decision topic was collapsed all along and stays collapsed; only a topic
    // with a failed call stays open after settle() opened it once (the reader's own choice still wins
    // both ways). A decision fact no longer exempts the topic from this fold: the rule is the same for
    // a step that only called a tool and one the provider announced as a decision.
    if (!this._userToggled && this._errors === 0) this.open = false;
    this._elapsed = Date.now() - this._started;
    this._refresh();
  }

  _refresh() {
    const names = [...this._lines.keys()];
    if (this._done) {
      const seconds = this._elapsed >= 1000 ? `${(this._elapsed / 1000).toFixed(1)}s` : `${this._elapsed}ms`;
      this._label.textContent = `${this._count} tool ${this._count === 1 ? "call" : "calls"}`;
      this._meta.textContent = `${names.join(", ")} · ${seconds}`;
      this._glyph.textContent = this._errors ? "\u26a0" : "\u2699";
    } else {
      const last = names[names.length - 1] || "starting";
      this._label.textContent = this.dataset.decision === "true" ? "deciding…" : "running…";
      this._meta.textContent = `${this._count} call${this._count === 1 ? "" : "s"} · ${last}`;
    }
    this.classList.toggle("has-error", this._errors > 0);
  }
  get count() { return this._count; }
}
customElements.define("wa-trace", WaTrace);

// <wa-run> — the whole run's path, collapsed to one line at the top of the
// reply. A finished reply should read as an answer; how it got there (which
// steps, which tools) is one click away instead of pushing the answer off
// the screen.
class WaRun extends HTMLElement {
  static get observedAttributes() { return ["open"]; }

  connectedCallback() { this._build(); }

  _build() {
    if (this._body) return;
    const parts = topicParts(this, {
      className: "run", glyph: "\u2699", label: "run", bodyClass: "run-body",
    });
    this._header = parts.header;
    this._glyph = parts.glyph;
    this._label = parts.label;
    this._meta = parts.meta;
    this._chevron = parts.chevron;
    this._body = parts.body;
    this.append(this._header, this._body);
  }

  get body() { this._build(); return this._body; }
  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  attributeChangedCallback() {
    this._build();
    this._body.hidden = !this.open;
    this._header.setAttribute("aria-expanded", String(this.open));
    topicChevron(this._chevron, this.open);
  }

  toggle() { this.open = !this.open; }

  get summary() { return this._summary; }

  setSummary(steps, calls, ms) {
    this._summary = {steps,calls,ms};
    this._build();
    const seconds = ms == null ? null : (ms >= 1000 ? (ms / 1000).toFixed(1) + "s" : ms + "ms");
    const parts = [];
    if (steps > 0) parts.push(steps + (steps === 1 ? " step" : " steps"));
    parts.push(calls + (calls === 1 ? " tool call" : " tool calls"));
    this._label.textContent = "run";
    this._meta.textContent = parts.join(" · ") + (seconds == null ? "" : " · " + seconds);
  }
}
customElements.define("wa-run", WaRun);

// Delegation is a topic, not a separate card pattern. The receipt is launch evidence;
// opening the conversation is a host action, never a claim that the child finished.
// The NAME the reader sees is `orchestration` - it says what the run is *for*, not which tool
// started it. The element, glyph, class hooks (`wa-subagent`, `.subagent`) and the
// `subagent-open` event keep their names: this is a rename of the visible word, not a new
// component, so a selector that addresses the topic still addresses the same thing.
class WaSubagent extends HTMLElement {
  static get observedAttributes() { return ["open"]; }
  connectedCallback() { this._build(); }
  _build() {
    if (this._parts) return;
    this._parts = topicParts(this, {
      className: "subagent", glyph: "⑂", label: "orchestration", bodyClass: "reasoning-body",
    });
    this.append(this._parts.header, this._parts.body);
    this._sync();
  }
  get body() { this._build(); return this._parts.body; }
  get open() { return this.hasAttribute("open"); }
  set open(value) { this.toggleAttribute("open", Boolean(value)); }
  toggle() { this.open = !this.open; }
  attributeChangedCallback() { this._build(); this._sync(); }
  _sync() {
    this._parts.body.hidden = !this.open;
    this._parts.header.setAttribute("aria-expanded", String(this.open));
    topicChevron(this._parts.chevron, this.open);
  }
  set receipt(payload) {
    this._build();
    const profile = String(payload.profile || "unknown");
    const session = payload.session_id ? String(payload.session_id) : "";
    const facts = [];
    if (payload.state) facts.push(String(payload.state));
    if (payload.settled === true) facts.push("settled");
    this._parts.label.textContent = "orchestration · " + profile;
    this._parts.label.title = this._parts.label.textContent;
    this._parts.meta.textContent = [...facts, ...(session ? [session.slice(0, 8)] : [])].join(" · ");
    const details = document.createElement("div");
    details.textContent = ["profile: " + profile, ...facts, ...(session ? ["session: " + session] : [])].join(" · ");
    this.body.replaceChildren(details);
    if (session) {
      const control = chatControl({text: "Open conversation"});
      control.addEventListener("click", () => this.dispatchEvent(new CustomEvent("subagent-open", {
        bubbles: true, detail: {session},
      })));
      this.body.append(control);
    }
  }
}
customElements.define("wa-subagent", WaSubagent);

// Real summary-request activity: visible in quiet chat too, using the shared topic.
class WaSummary extends HTMLElement {
  static get observedAttributes() {return ['open'];}
  connectedCallback() {this._build();}
  _build() {
    if(this._parts)return;
    this._parts=topicParts(this,{className:'summarizing',glyph:'▤',label:'Model is summarizing',bodyClass:'reasoning-body'});
    this.append(this._parts.header,this._parts.body);this._sync();
  }
  get body() {this._build();return this._parts.body;}
  get open() {return this.hasAttribute('open');}
  set open(value) {this.toggleAttribute('open',Boolean(value));}
  toggle() {this.open=!this.open;}
  attributeChangedCallback() {this._build();this._sync();}
  _sync() {
    this._parts.body.hidden=!this.open;
    this._parts.header.setAttribute('aria-expanded',String(this.open));
    topicChevron(this._parts.chevron,this.open);
  }
  update(fact) {
    this._build();this.fact={...fact};this.dataset.summaryId=fact.id;this.setAge();
  }
  setAge() {
    if(!this.fact)return;
    const fact=this.fact,state=fact.state;
    const ms=state==='running'?Math.max(0,Date.now()-fact.started_at*1000):fact.ms;
    const seconds=Number.isFinite(ms)?Math.floor(ms/1000)+'s':'duration unknown';
    const paint=JSON.stringify([state,seconds,fact.model]);if(this._paint===paint)return;this._paint=paint;
    this.dataset.state=state;
    this._parts.label.textContent=state==='running'?'Model is summarizing':'Model summary';
    this._parts.meta.textContent=(state==='running'?'':state+' · ')+seconds;
    this._parts.body.textContent='Model: '+(fact.model||'unknown')+'. '+
      (state==='running'?'Summarizing session context; original transcript is retained.':
      state==='completed'?'Summary request completed; original transcript is retained.':
      'Summary '+state+'; no successful compaction is inferred. Original transcript is retained.');
  }
  freeze(state='unfinished') {
    if(this.fact?.state!=='running')return;
    this.update({...this.fact,state,ms:null});
  }
}
customElements.define('wa-summary',WaSummary);

// A COMPACTION IS A CONVERSATION FACT, NOT A MODEL REQUEST. `wa-summary` above reports the summary
// request while it runs; this topic reports the rewrite it produced: the provider context was rebuilt
// from a summary, the summarized prefix no longer travels in the request, and every original row is
// still in the ledger. The facts are the stored row's own `compact` trace, so the idle `/compact`
// route and a reload draw the same topic as the live event - and a value the trace does not carry is
// said to be unknown rather than filled with a zero nobody measured.
function compactionTopicKey(fact) {
  const through = fact && (fact.summarized_until ?? fact.through);
  if (through != null && through !== '') return 'through:' + through;
  return 'tokens:' + String(fact?.tokens_before ?? '?') + ':' + String(fact?.tokens_after ?? '?');
}
class WaCompaction extends HTMLElement {
  static get observedAttributes() {return ['open'];}
  connectedCallback() {this._build();}
  _build() {
    if(this._parts)return;
    this._parts=topicParts(this,{className:'compaction',glyph:'⇥',label:'Context compacted',bodyClass:'reasoning-body'});
    this.append(this._parts.header,this._parts.body);
    this._sync();
    // The fact is the point, so the topic opens where it lands; a reader who closes it keeps that
    // choice across a repaint (repaintMessages restores topic fold choices by key).
    this.open=true;
  }
  get body() {this._build();return this._parts.body;}
  get open() {return this.hasAttribute('open');}
  set open(value) {this.toggleAttribute('open',Boolean(value));}
  toggle() {this.open=!this.open;}
  attributeChangedCallback() {this._build();this._sync();}
  _sync() {
    if(!this._parts)return;
    this._parts.body.hidden=!this.open;
    this._parts.header.setAttribute('aria-expanded',String(this.open));
    topicChevron(this._parts.chevron,this.open);
  }
  update(fact) {
    this._build();
    this.fact={...fact};
    this.dataset.compactionKey=compactionTopicKey(fact);
    const count=(value)=>value==null||value===''||!Number.isFinite(Number(value))?null:Number(value);
    const shown=(value)=>count(value)==null?'unknown':count(value).toLocaleString('en-US');
    const before=shown(fact.tokens_before),after=shown(fact.tokens_after);
    this._parts.meta.textContent=before==='unknown'&&after==='unknown'?'tokens unknown':before+' → '+after+' tokens';
    const messages=count(fact.messages),through=count(fact.summarized_until ?? fact.through);
    // A seq is an identifier, not a quantity: thousands separators would make `1,676` read as a
    // different number than the ledger row it names. Counts are quantities and are grouped.
    const summarized=messages!=null&&through!=null
      ? shown(messages)+' messages summarized through seq '+through+'.'
      : messages!=null
        ? shown(messages)+' messages summarized; the through-seq is unknown.'
        : through!=null
          ? 'The summarized message count is unknown; summarized through seq '+through+'.'
          : 'The summarized message count and through-seq are unknown.';
    const createdAt=count(fact.created_at);
    const recorded=createdAt!=null&&createdAt>0
      ? 'Recorded '+new Date(createdAt*1000).toLocaleString()+'.'
      : 'Recorded at unknown time.';
    this._parts.body.textContent=summarized+
      ' The original transcript is retained; the provider context was rebuilt from the summary.'+
      ' Summary model: '+(fact.summary_model?String(fact.summary_model):'unknown')+'. '+recorded;
  }
}
customElements.define('wa-compaction',WaCompaction);

class WaSteering extends HTMLElement {
  static get observedAttributes() {return ['open'];}
  connectedCallback() {this._build();}
  _build() {
    if(this._parts)return;
    this._parts=topicParts(this,{className:'steering',glyph:'↪',label:'Steering queued',bodyClass:'reasoning-body'});
    this.append(this._parts.header,this._parts.body);this._sync();
  }
  get body() {this._build();return this._parts.body;}
  get open() {return this.hasAttribute('open');}
  set open(value) {this.toggleAttribute('open',Boolean(value));}
  toggle() {this.open=!this.open;}
  attributeChangedCallback() {this._build();this._sync();}
  _sync() {
    this._parts.body.hidden=!this.open;
    this._parts.header.setAttribute('aria-expanded',String(this.open));
    topicChevron(this._parts.chevron,this.open);
  }
  update(fact) {
    this._build();
    // The pictures ride with the steer that carried them. A later state event (`queued` -> `read`)
    // carries none, so what is already drawn is kept rather than replaced by nothing.
    const images=Array.isArray(fact.images)?fact.images:(this.fact?.images || []);
    this.fact={...fact,images};this.dataset.steeringId=fact.id;this.dataset.state=fact.state;
    this._parts.label.textContent=fact.state==='read'?'Steered':fact.state==='queued'?'Steering queued':'Steering not placed';
    this._parts.meta.textContent=fact.state==='read'?'entered context':fact.state==='queued'?'next safe boundary':fact.state;
    this._parts.body.textContent=(fact.text||'Accepted steering text is retained in the durable inbox; this receipt view contains identity and state only.')+(fact.state==='read'?' — Read into model context; not proof of compliance.':' — Not yet entered model context; in-flight effects are not undone.');
    // After the text, and through the renderer an ordinary sent turn uses.
    appendMessageImages(this._parts.body,images);
  }
}
customElements.define('wa-steering',WaSteering);

// A transport recovery is activity, not assistant prose or a model control.
class WaRetry extends HTMLElement {
  constructor() {super();this._attempts=new Map();}
  static get observedAttributes() {return ['open'];}
  connectedCallback() {
    if(this._parts)return;
    this._parts=topicParts(this,{className:'trace',glyph:'↻',label:'Retry',bodyTag:'ol',bodyClass:'trace-body retry-body'});
    this.classList.add('retry');
    this.append(this._parts.header,this._parts.body);this._sync();
  }
  get open(){return this.hasAttribute('open');}
  set open(value){this.toggleAttribute('open',!!value);}
  toggle(){this.open=!this.open;}
  attributeChangedCallback(){if(this._parts)this._sync();}
  _sync(){this._parts.body.hidden=!this.open;this._parts.header.setAttribute('aria-expanded',String(this.open));topicChevron(this._parts.chevron,this.open);}
  update(event) {
    this.connectedCallback();
    const index=Number(event.index),limit=Number(event.limit);
    if(!Number.isInteger(index)||index<1||!Number.isInteger(limit)||limit<1||limit>10||index>limit)return;
    const terminal=['recovered','exhausted','suppressed','cancelled','unfinished'].includes(event.state);
    const cycle=Number(event.cycle)||1,key=cycle+':'+index;
    let item=this._attempts.get(key);
    if(!item){
      const line=document.createElement('li'),title=document.createElement('b'),reason=document.createElement('div');
      line.className='retry-line';reason.className='retry-reason';line.append(title,reason);this._parts.body.append(line);
      item={line,title,reason,reasons:new Set()};this._attempts.set(key,item);
    }
    item.title.textContent=index+'/'+limit+' · cycle '+cycle+' · '+String(event.state || 'waiting');
    const text=String(event.reason || 'Reason unavailable');
    if(!item.reasons.has(text)){item.reasons.add(text);item.reason.textContent=Array.from(item.reasons).join(' · ');}
    item.line.dataset.state=event.state;this.dataset.state=event.state;
    this._historical=false;
    this._event={...event,index,limit};this._updated=Date.now();
    this._parts.label.textContent=event.state==='reconnecting'?'Reconnecting in 3 minutes':'Retry '+index+'/'+limit;
    if(cycle>1)this._parts.label.textContent+=' · cycle '+cycle;
    this._parts.glyph.textContent=event.state==='recovered'?'✓':terminal?'!':'↻';
    this._parts.header.classList.toggle('running',!terminal);
    this.classList.toggle('has-error',terminal&&event.state!=='recovered');
    this.open=event.state==='recovered'?false:true;
    this.setAge();
  }
  setAge(){
    if(!this._event)return;
    if(this._historical)return;
    const e=this._event,active=['waiting','attempting','failed','connected'].includes(e.state);
    if(e.state==='reconnecting') {
      const left=Math.max(0,(Number.isFinite(Number(e.wait_ms))?Number(e.wait_ms):180000)-(Date.now()-this._updated));
      this._parts.meta.textContent='next check in '+Math.ceil(left/1000)+'s · '+e.index+'/'+e.limit;
      return;
    }
    const elapsed=Math.min(Number(e.window_ms)||60000,(Number(e.elapsed_ms)||0)+(active?Date.now()-this._updated:0));
    this._parts.meta.textContent=String(e.state)+' · '+Math.floor(elapsed/1000)+'s / '+Math.floor((Number(e.window_ms)||60000)/1000)+'s';
  }
  freeze(){this._historical=true;}
  interrupt(state='unfinished'){
    if(this._event&&['waiting','attempting','failed','connected','reconnecting'].includes(this._event.state))
      this.update({...this._event,state,reason:state==='cancelled'?'Recovery cancelled':'Recovery outcome not recorded'});
  }
}
customElements.define('wa-retry',WaRetry);

// <wa-reasoning> / <wa-commentary> — the model's thinking and its commentary, as ONE topic.
//
// Both are the route to the reply, not the reply, so they fold away once the run moves on - but they
// stay visible steps, because a turn whose content was all reasoning must not read as a turn that only
// called tools. They used to be two implementations: the thinking block was a bespoke <details> with
// its own header (taller, no chevron, no glyph), and the commentary was a second copy that appended
// its marker row *after* its body, so its prose did not sit inside a topic body the way thinking's
// did. One component now builds both - same `topicParts` header (glyph, label, meta, chevron), same
// body, same toggle, same character count, same Markdown - and only the glyph, the label and the
// body's class name differ. A copy that has to be taught to behave like the original is the defect;
// there is one class to change.
const TOPIC_KINDS = {
  "wa-reasoning": { className: "reasoning", glyph: "\u2733", label: "thinking", bodyClass: "reasoning-body" },
  "wa-commentary": { className: "commentary", glyph: "\u2726", label: "commentary", bodyClass: "commentary-body", expanded: true },
};

// One Markdown path per string: the transcript's own renderer, which app.js installs as
// `window.renderMarkdown` (it owns the wasm module, escapes raw HTML before adding markup, and wraps
// code fences with their copy control). This file loads before app.js, so the lookup happens when a
// body is rendered, not when this file runs. Before that renderer exists the text stays text - a
// fallback Markdown implementation here is exactly the second path a topic must not have.
function topicMarkdown(text) {
  if (typeof window.renderMarkdown === "function") return window.renderMarkdown(text);
  const escaped = document.createElement("div");
  escaped.textContent = text;
  return escaped.innerHTML;
}

class WaTopic extends HTMLElement {
  static get observedAttributes() { return ["open"]; }
  connectedCallback() { this._build(); }

  _build() {
    if (this._body) return;
    const kind = TOPIC_KINDS[this.localName] || TOPIC_KINDS["wa-reasoning"];
    const parts = topicParts(this, {
      className: kind.className, glyph: kind.glyph, label: kind.label, bodyClass: kind.bodyClass,
    });
    this._header = parts.header;
    this._label = parts.label;
    this._meta = parts.meta;
    this._chevron = parts.chevron;
    this._body = parts.body;
    this.append(this._header, this._body);
    // A COMMENTARY IS A THINKING TOPIC: it prints expanded from its first chunk and stays open - only
    // the reader closes it (operator, 2026-10-23: "commentaries are appearing closed in the subagent
    // chat bubble, they are just like thinking topics, must display opened and stay opened"). The
    // default lives HERE, once, because it used to be re-decided at each creation site
    // (`appendCommentary`, `appendStreamedCommentary`, `pending_delta`) and every one of them created
    // it collapsed: a fourth call site could reintroduce the same defect. `_defaultedOpen` keeps the
    // default to the first build, so an explicit `open = false` (a repaint restoring a topic the reader
    // closed) is never overruled by a later attribute change.
    if (kind.expanded && !this._defaultedOpen) { this._defaultedOpen = true; this.open = true; }
    this._sync();
  }

  get body() { this._build(); return this._body; }
  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  attributeChangedCallback() { this._build(); this._sync(); }

  _sync() {
    if (!this._body) return;
    this._body.hidden = !this.open;
    this._header.setAttribute("aria-expanded", String(this.open));
    topicChevron(this._chevron, this.open);
  }

  toggle() { this.open = !this.open; }

  // The body renders Markdown, so a provider's trailing newline would draw an extra line; the meta
  // counts what the model produced, not what survives the trim.
  setText(text) {
    this._build();
    const raw = String(text == null ? "" : text);
    this._body.innerHTML = topicMarkdown(raw.replace(/\s+$/, ""));
    this._meta.textContent = raw.length + " chars";
  }

  // The header's own two words, settable through the component that built them. A topic can be drawn
  // before it has any text to count - the step placeholder in app.js says what the coming topic will
  // be (`reasoning…`) and how long the step has been waiting (`4s`) - and reaching into the header's
  // parts from outside is how a second, half-taught copy of this component starts.
  setLabel(text) {
    this._build();
    const label = String(text == null ? "" : text);
    if (this._label.textContent !== label) this._label.textContent = label;
  }

  setMeta(text) {
    this._build();
    const meta = String(text == null ? "" : text);
    if (this._meta.textContent !== meta) this._meta.textContent = meta;
  }
}
// One implementation, two names: the registry allows a constructor to be used once, so each tag gets a
// name-only subclass of the same [WaTopic]. Neither adds a line of behaviour - a change to a topic is a
// change to one class.
class WaReasoning extends WaTopic {}
class WaCommentary extends WaTopic {}
customElements.define("wa-reasoning", WaReasoning);
customElements.define("wa-commentary", WaCommentary);

// <wa-tool> — a tool-activity chip. `name` sets the label; `.detail` is writable.
class WaTool extends HTMLElement {
  connectedCallback() {
    if (this._detail) return;
    this.classList.add("tool");
    const title = document.createElement("div");
    title.className = "tool-name";
    title.textContent = "tool · " + (this.getAttribute("name") || "");
    this._detail = document.createElement("div");
    this._detail.className = "tool-detail";
    this.append(title, this._detail);
  }

  get detail() { return this._detail; }
}
customElements.define("wa-tool", WaTool);

// <wa-diff> — what the run changed on disk, collapsed to one line after the answer.
//
// The answer is what the reader wants; the change to their files is the thing they may need
// to *act* on, so the topic sits at the end of the bubble rather than the top. The header
// carries the totals GitHub-style (+N -M) and, at its right edge, the only control the
// topic has: one button that toggles between undoing the change and redoing it.
//
// One button, not two, and the glyph always says what the *next* click does. That is why
// there is no disabled state to guess at: when the patch is applied the button offers undo,
// when it is undone it offers redo, and it is disabled only when neither is possible -
// which the label states in words rather than leaving the reader clicking a dead control.
// <wa-diff> — what the run changed on disk, collapsed *below* the answer.
//
// This is the same topic as <wa-run> on purpose, down to the markup: a `trace-head` button
// holding glyph · label · meta · chevron, the same `attributeChangedCallback`, the same
// chevron swap, `open` as the attribute rather than a private flag. A topic is a topic; a
// second header style reads as a different kind of thing, which is what the first version of
// this component was - `diff-head`/`diff-expand` were its own invention and looked it.
//
// The one addition is the control at the right edge: a single button that toggles between
// undoing this change and redoing it. It is a *sibling* of the header button, never a child,
// because a button inside a button is invalid and swallows its own clicks - so `trace-head`
// keeps `flex: 1` and the toggle sits beside it, which is the only structural difference from
// <wa-run> and is why the header is wrapped in a row.
class WaDiff extends HTMLElement {
  static get observedAttributes() { return ["open"]; }

  constructor() {
    super();
    this._state = "applied";      // "applied" | "undone" | "locked"
    this._files = [];
    this._reason = "";
  }

  connectedCallback() { this._build(); }

  _build() {
    if (this._body) return;

    this._row = document.createElement("div");
    this._row.className = "diff-row";

    // The header is the real topic header, from the one place that builds them.
    const parts = topicParts(this, {
      className: "diff", glyph: "\u0394", label: "changes", bodyTag: "ul", bodyClass: "diff-body",
    });
    this._header = parts.header;
    this._glyph = parts.glyph;
    this._label = parts.label;
    this._meta = parts.meta;
    this._chevron = parts.chevron;
    this._body = parts.body;

    this._toggle = document.createElement("button");
    this._toggle.type = "button";
    this._toggle.className = "diff-toggle";
    this._toggle.disabled = true;

    this._row.append(this._header, this._toggle);

    this._toggle.addEventListener("click", () => this._act());

    this.append(this._row, this._body);
    this._paintToggle();
  }

  get body() { this._build(); return this._body; }
  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  // Verbatim the <wa-run>/<wa-trace> behaviour, so the three topics open and close alike.
  attributeChangedCallback() {
    if (!this._body) return;
    this._body.hidden = !this.open;
    this._header.setAttribute("aria-expanded", String(this.open));
    topicChevron(this._chevron, this.open);
  }

  toggle() { this.open = !this.open; }

  // The glyph is the whole contract: undo when the change is applied, redo when it is not.
  _paintToggle() {
    if (!this._toggle) return;
    // "pending" is disabled too, but it is not locked: the difference is whether the reader is being
    // told no, or only told to wait. A disabled control with no explanation and a disabled control that
    // says why are different things.
    const can = this._state !== "locked" && this._state !== "pending";
    this._toggle.disabled = !can;
    this._toggle.dataset.act = this._state === "undone" ? "redo" : "undo";
    // Inline SVG rather than a font glyph: the two arrows are the only way the reader
    // knows which direction the next click goes, and a missing font must not take that away.
    this._toggle.innerHTML = this._state === "undone"
      ? '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M15 7H9.5a5.5 5.5 0 0 0 0 11H16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M12 4l3.5 3L12 10" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>'
      : '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 7H14.5a5.5 5.5 0 0 1 0 11H8" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/><path d="M12 4 8.5 7 12 10" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>';
    const act = this._state === "undone" ? "Redo this change" : "Undo this change";
    this._toggle.title = can ? act : this._reason;
    this._toggle.setAttribute("aria-label", can ? act : this._reason);
  }

  // What the toggle does is ask, not assume: the server owns the files, so the click
  // sends the intent and this waits to be told what happened.
  _act() {
    if (this._state === "locked") return;
    const act = this._state === "undone" ? "redo" : "undo";
    this._toggle.disabled = true;
    this.dispatchEvent(new CustomEvent("diff-act", {
      bubbles: true, detail: { act, done: (result) => this._settle(act, result) },
    }));
  }

  // The outcome is the server's answer, and it is rendered either way. A refusal is shown
  // on the topic rather than swallowed: "undo did nothing and said nothing" is the failure
  // this whole component exists to avoid.
  _settle(act, result) {
    if (result && result.ok) {
      this._state = act === "undo" ? "undone" : "applied";
      this._reason = "";
      this.classList.toggle("undone", this._state === "undone");
      this.setMessage(act === "undo" ? "undone - the files are back" : "redone - the change is applied");
    } else {
      // A refusal that cannot be retried (the file moved on) locks the control and says
      // why; the change is still on disk and the reader needs to know that, not a spinner.
      const why = (result && result.reason) || "failed";
      this._state = "locked";
      this.setMessage(act + " refused: " + why, true);
    }
    this._paintToggle();
  }

  // The files this topic is about. `_files` is the component's own; the app needs to name them in
  // an undo request, and reaching into a private field from outside is how a component stops being
  // one.
  get files() { return this._files; }

  // `summary` is the server's summary: {files:[{path,added,removed,created}], added, removed}.
  setSummary(summary) {
    this._build();
    this._files = (summary && summary.files) || [];
    const added = (summary && summary.added) || 0;
    const removed = (summary && summary.removed) || 0;
    // One row per path, even when the ledger holds the file twice.
    //
    // Turns recorded before the recorder merged repeats hold one entry per write, and those runs are
    // still in the ledger - the ledger is append-only and is never rewritten to make a view prettier. So
    // the view merges them and says so ("\u00d72"), instead of showing the same file twice and leaving the
    // reader to work out that it is one change. The counts are summed the same way, so the rows and the
    // header agree with each other.
    const byPath = new Map();
    for (const file of this._files) {
      const seen = byPath.get(file.path);
      if (seen) {
        seen.added += file.added || 0;
        seen.removed += file.removed || 0;
        seen.writes += 1;
        seen.created = seen.created && file.created === true;
      } else {
        byPath.set(file.path, {
          path: file.path, added: file.added || 0, removed: file.removed || 0,
          created: file.created === true, writes: 1,
        });
      }
    }
    const rows = Array.from(byPath.values());
    const totalAdded = rows.reduce((sum, file) => sum + file.added, 0);
    const totalRemoved = rows.reduce((sum, file) => sum + file.removed, 0);
    const count = rows.length;
    this._label.textContent = count === 1 ? "1 file changed" : count + " files changed";
    this._meta.textContent = "+" + totalAdded + " \u2212" + totalRemoved;
    this._meta.classList.toggle("no-change", totalAdded === 0 && totalRemoved === 0);

    this._body.replaceChildren();
    for (const file of rows) {
      // A button, not a list item: clicking a changed file is how you find out what changed in it. The
      // diff itself is not in the transcript (the run carries addresses, not bodies), so this click is
      // what asks the node to build it - which is why it is a real control and not a decoration.
      const row = document.createElement("button");
      row.type = "button";
      row.className = "diff-file";
      row.title = "what changed in " + file.path;
      const name = document.createElement("span");
      name.className = "diff-path";
      name.textContent = file.path;
      const stat = document.createElement("span");
      stat.className = "diff-stat";
      const plus = document.createElement("span");
      plus.className = "plus";
      plus.textContent = "+" + (file.added || 0);
      const minus = document.createElement("span");
      minus.className = "minus";
      minus.textContent = "\u2212" + (file.removed || 0);
      stat.append(plus, minus);
      row.append(name, stat);
      // "created" is shown because undo cannot remove a file: the host has no remove_file,
      // so a created file goes back to empty and the reader is told that up front.
      if (file.created) {
        const tag = document.createElement("span");
        tag.className = "diff-tag";
        tag.textContent = "new";
        row.append(tag);
      }
      // More than one write to the same file in one run: one change, and the reader is told how it was
      // recorded rather than being shown the same path twice.
      if (file.writes > 1) {
        const tag = document.createElement("span");
        tag.className = "diff-tag";
        tag.textContent = "\u00d7" + file.writes;
        tag.title = "this file was written " + file.writes + " times in this run";
        row.append(tag);
      }
      row.addEventListener("click", (event) => {
        event.stopPropagation();
        this.dispatchEvent(new CustomEvent("diff-file", {
          bubbles: true,
          detail: { path: file.path, anchor: row, file },
        }));
      });
      const item = document.createElement("li");
      item.append(row);
      this._body.append(item);
    }
    this._paintToggle();
  }

  // A line of what happened, under the files. Also how a refusal reaches the reader.
  setMessage(text, failed = false) {
    this._build();
    if (!this._message) {
      this._message = document.createElement("div");
      this._message.className = "diff-note";
      this.append(this._message);
    }
    this._message.textContent = text || "";
    this._message.classList.toggle("failed", !!failed);
    this._message.hidden = !text;
  }

  // The server says whether this change can still be undone (the file may have moved on
  // since the run). Until it says so the toggle stays disabled, so a click can never
  // promise something that will be refused.
  // "I do not know yet" is its own state, not a refusal.
  //
  // The first version passed `can = false, reason = "checking…"` and the refusal path rendered it as a
  // red failed note - a transient question displayed as an error, which is what it looked like. A state
  // that is neither yes nor no deserves neither styling nor a sentence.
  setPending() {
    this._build();
    if (this._state === "locked") return;
    this._state = "pending";
    this._reason = "";
    this.setMessage("");
    this._paintToggle();
  }

  setUndoable(can, reason) {
    this._build();
    if (this._state === "locked") return;
    if (can) {
      this._state = this._state === "undone" ? "undone" : "applied";
      this._reason = "";
      this.setMessage("");
    } else {
      this._state = "locked";
      this._reason = reason || "cannot be undone";
      this.setMessage(this._reason, true);
    }
    this._paintToggle();
  }
}
customElements.define("wa-diff", WaDiff);


// <wa-window> - a floating panel that moves, resizes and closes like a real window.
//
// The shell can spawn an actual second OS window (`native.openView`), and this is what the page
// uses when there is no shell to ask: a browser tab, or the harness. It is a component rather than
// markup in app.js because every view that wants to be its own window should behave the same -
// drag by its title bar, resize from any edge, close from its own button, and come back where you
// left it.
//
// Geometry is remembered per `name`, so a view that is reopened is where the reader put it. The
// handles are eight invisible strips (four edges, four corners) rather than the browser's single
// bottom-right grip, because a window that can only be resized from one corner is not a window.
class WaWindow extends HTMLElement {
  static get observedAttributes() { return ["open", "name"]; }

  constructor() {
    super();
    this._drag = null;
    this._resize = null;
    this._onMove = this._onMove.bind(this);
    this._onUp = this._onUp.bind(this);
  }

  connectedCallback() {
    if (this._built) return;
    this._built = true;
    const root = this.attachShadow({ mode: "open" });
    root.innerHTML = `
      <style>
        :host { position: fixed; inset: 0; pointer-events: none; z-index: 70; display: block; }
        :host([hidden]) { display: none; }
        .frame {
          position: absolute; pointer-events: auto; display: flex; flex-direction: column;
          box-sizing: border-box;
          min-width: 320px; min-height: 220px; overflow: hidden;
          background: var(--panel, #10131a); color: var(--text, #e6e9f0);
          border: 1px solid var(--line, #232936); border-radius: var(--radius);
          box-shadow: 0 24px 60px rgba(0,0,0,.6);
        }
        .bar {
          display: flex; align-items: center; gap: var(--gap, 5px); padding: var(--space, 5px) var(--pad, 5px);
          background: var(--panel-2, #161a23); border-bottom: 1px solid var(--line, #232936);
          cursor: grab; user-select: none; flex: none;
        }
        .bar:active { cursor: grabbing; }
        .title { font-size: 12px; color: var(--muted, #8b93a7); flex: 1; text-transform: lowercase; letter-spacing: .04em; }
        button {
          background: none; border: none; color: var(--muted, #8b93a7); cursor: pointer;
          font: inherit; font-size: 14px; line-height: 1; padding: 0 var(--space, 5px);
        }
        button:hover { color: var(--text, #e6e9f0); }
        .body { flex: 1; min-height: 0; overflow: auto; }
        .grip { position: absolute; pointer-events: auto; }
        .grip.n { top: 0; left: 8px; right: 8px; height: 4px; cursor: ns-resize; }
        .grip.s { bottom: 0; left: 8px; right: 8px; height: 4px; cursor: ns-resize; }
        .grip.w { left: 0; top: 8px; bottom: 8px; width: 4px; cursor: ew-resize; }
        .grip.e { right: 0; top: 8px; bottom: 8px; width: 4px; cursor: ew-resize; }
        .grip.nw { top: 0; left: 0; width: 8px; height: 8px; cursor: nwse-resize; }
        .grip.ne { top: 0; right: 0; width: 8px; height: 8px; cursor: nesw-resize; }
        .grip.sw { bottom: 0; left: 0; width: 8px; height: 8px; cursor: nesw-resize; }
        .grip.se { bottom: 0; right: 0; width: 8px; height: 8px; cursor: nwse-resize; }
      </style>
      <div class="frame">
        <div class="bar"><span class="title"></span><button class="close" title="Close">\u00d7</button></div>
        <div class="body"><slot></slot></div>
        <div class="grip n"></div><div class="grip s"></div><div class="grip w"></div><div class="grip e"></div>
        <div class="grip nw"></div><div class="grip ne"></div><div class="grip sw"></div><div class="grip se"></div>
      </div>`;
    this._frame = root.querySelector(".frame");
    this._title = root.querySelector(".title");
    root.querySelector(".close").addEventListener("click", () => this.close());
    root.querySelector(".bar").addEventListener("pointerdown", (event) => this._startDrag(event));
    for (const grip of root.querySelectorAll(".grip")) {
      grip.addEventListener("pointerdown", (event) => this._startResize(event, grip.className.replace("grip ", "")));
    }
    this._place();
    this.hidden = !this.open;
  }

  disconnectedCallback() { this._onUp(); }

  attributeChangedCallback(name) {
    if (name === "open") this.hidden = !this.open;
    if (name === "name" && this._built) this._place();
  }

  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  get viewName() { return this.getAttribute("name") || "window"; }

  close() {
    this.removeAttribute("open");
    this.dispatchEvent(new CustomEvent("close", { bubbles: true }));
  }

  set title(value) { this._title.textContent = value || this.viewName; }

  // Where this view was left, or a sensible first place: a little in from the top left, so it is
  // visibly not the panel and does not sit under the pointer.
  _place() {
    const key = "wa-window-" + this.viewName;
    let saved = null;
    try { saved = JSON.parse(localStorage.getItem(key) || "null"); } catch (error) { saved = null; }
    const geometry = saved || { x: 60, y: 60, w: 720, h: 520 };
    this._apply(geometry);
    this._title.textContent = this.viewName;
  }

  _geometry() {
    return {
      x: this._frame.offsetLeft, y: this._frame.offsetTop,
      w: this._frame.offsetWidth, h: this._frame.offsetHeight,
    };
  }

  _apply(geometry) {
    const maxW = Math.max(320, window.innerWidth - 20);
    const maxH = Math.max(220, window.innerHeight - 20);
    const w = Math.min(Math.max(320, geometry.w), maxW);
    const h = Math.min(Math.max(220, geometry.h), maxH);
    const x = Math.min(Math.max(0, geometry.x), Math.max(0, window.innerWidth - w));
    const y = Math.min(Math.max(0, geometry.y), Math.max(0, window.innerHeight - h));
    Object.assign(this._frame.style, { left: x + "px", top: y + "px", width: w + "px", height: h + "px" });
    return { x, y, w, h };
  }

  _remember() {
    try { localStorage.setItem("wa-window-" + this.viewName, JSON.stringify(this._geometry())); }
    catch (error) { /* private mode */ }
  }

  _startDrag(event) {
    if (event.button !== 0) return;
    // The title bar is the handle; a press on the close button is not a drag.
    if (event.target.closest("button")) return;
    const geometry = this._geometry();
    this._drag = { pointerId: event.pointerId, dx: event.clientX - geometry.x, dy: event.clientY - geometry.y };
    this._capture(event);
    document.addEventListener("pointermove", this._onMove);
    document.addEventListener("pointerup", this._onUp);
  }

  _startResize(event, edge) {
    if (event.button !== 0) return;
    event.preventDefault();
    this._resize = { pointerId: event.pointerId, edge, geometry: this._geometry(), x: event.clientX, y: event.clientY };
    this._capture(event);
    document.addEventListener("pointermove", this._onMove);
    document.addEventListener("pointerup", this._onUp);
  }

  // Pointer capture keeps a drag alive when the pointer leaves the window. It throws on a
  // synthetic event (a harness dispatching pointer events has no real pointer to capture), and a
  // throw here would abort the drag before it started - so a failed capture is not a failed drag.
  _capture(event) {
    try { event.target.setPointerCapture?.(event.pointerId); } catch (error) { /* synthetic pointer */ }
  }

  _onMove(event) {
    if (this._drag) {
      this._apply({
        x: event.clientX - this._drag.dx, y: event.clientY - this._drag.dy,
        w: this._frame.offsetWidth, h: this._frame.offsetHeight,
      });
      return;
    }
    if (this._resize) {
      const start = this._resize.geometry;
      const dx = event.clientX - this._resize.x;
      const dy = event.clientY - this._resize.y;
      const edge = this._resize.edge;
      let { x, y, w, h } = start;
      if (edge.includes("e")) w = start.w + dx;
      if (edge.includes("s")) h = start.h + dy;
      if (edge.includes("w")) { w = start.w - dx; x = start.x + dx; }
      if (edge.includes("n")) { h = start.h - dy; y = start.y + dy; }
      // A window cannot be dragged past its own minimum: the far edge stays put, which is what a
      // real window does, instead of flipping inside out.
      if (w < 320) { w = 320; if (edge.includes("w")) x = start.x + start.w - 320; }
      if (h < 220) { h = 220; if (edge.includes("n")) y = start.y + start.h - 220; }
      this._apply({ x, y, w, h });
    }
  }

  _onUp() {
    if (this._drag || this._resize) this._remember();
    this._drag = null;
    this._resize = null;
    document.removeEventListener("pointermove", this._onMove);
    document.removeEventListener("pointerup", this._onUp);
  }
}
customElements.define("wa-window", WaWindow);

// A diagnostic surface, not an agent-quality score. Every number has a scope;
// estimates, unreported provider fields and incomplete traces stay distinguishable.
class WaHarnessStatus extends HTMLElement {
  set data(settings) {
    const opened = new Set([...this.querySelectorAll('details[open]')].map(x => x.dataset.section));
    this.replaceChildren();
    const report = settings.observability || {};
    const note = text => { const el=document.createElement('p'); el.className='usage-note'; el.textContent=text; this.append(el); };
    const n = x => x == null ? 'unknown' : Number(x).toLocaleString();
    const ms = x => x == null ? 'unknown' : (Number(x)/1000).toFixed(2)+'s';
    const hash = x => x ? String(x).slice(0,16) : 'unknown';
    const section = (title,rows) => {
      const d=document.createElement('details'); d.dataset.section=title; d.open=opened.has(title);
      const heading=document.createElement('summary'); heading.textContent=title; d.append(heading);
      const dl=document.createElement('dl'); dl.className='harness-grid';
      for (const [label,value] of rows) {
        const dt=document.createElement('dt'),dd=document.createElement('dd');
        dt.textContent=label; dd.textContent=String(value ?? 'unknown'); dl.append(dt,dd);
      }
      d.append(dl); this.append(d);
    };
    note(report.available ? `Observed session ${report.session_id}. Since ${new Date(report.since*1000).toLocaleString()}. Historical usage before instrumentation is not backfilled.`
      : 'No durable observations for this session yet. Missing records do not mean zero usage.');
    const request=report.last_request || {}, last=report.last || {}, effective=request.settings || {};
    section('Configuration actually sent',[
      ['last request', `${request.provider || '?'} / ${request.model || '?'}`],
      ['reasoning sent',effective.reasoning?.selected || 'unknown'],
      ['output cap sent',n(effective.output_limit)],
      ['selected output ceiling',n(settings.output_limit)],
      ['compatibility metadata',settings.reasoning?.source || 'unknown'],
      ['finish / request id',`${last.finish_reason || '?'} / ${last.request_id || 'not reported'}`],
      ['reported reasoning tokens',n(last.normalized?.reasoning)],
      ['first content/tool delta',ms(last.ttft_ms)],
    ]);
    if (request.model && (request.model!==settings.model || request.provider!==settings.provider))
      note('The last measured request used a different configuration from the current selection.');
    const t=report.total || {}, c=report.compaction || {}, i=report.inference || {};
    section('Latency, calls and failures',[
      ['model calls / failed',`${n(t.calls)} / ${n(t.failed)}`],
      ['inference / summaries',`${n(i.calls)} / ${n(c.calls)}`],
      ['model latency p50 / p95',`${ms(report.request_p50_ms)} / ${ms(report.request_p95_ms)}`],
      ['run wall time p50 / p95',`${ms(report.run_p50_ms)} / ${ms(report.run_p95_ms)}`],
      ['inference / summary time',`${ms(i.ms)} / ${ms(c.ms)}`],
      ['tools / failed',`${n(report.tool_calls)} / ${n(report.tool_failures)}`],
      ['cancelled before execution',n(report.tool_cancelled)],
      ['tool time',ms(report.tool_ms)],
      ['repeated tool arguments',`${n(report.repeated_tools)} (signal, not proof of waste)`],
      ['recorded runs / incomplete',`${n(report.runs)} / ${n(report.incomplete_runs)}`],
      ['starts without ends',`${n(report.pending)} (running or interrupted)`],
    ]);
    const ctx=report.context || {}, compact=report.last_compaction || {};
    const shape=request.prompt_shape || {};
    section('Context and compaction',[
      ['capacity / source',`${n(settings.context_limit)} / ${settings.context_source || '?'}`],
      ['compact at / keep recent',`${n(settings.compact_trigger)} / ${n(settings.compact_keep)} tokens`],
      ['unsummarized rows',n(ctx.unsummarized_rows)],
      ['summary watermark / bytes',`${n(ctx.summary_watermark)} / ${n(ctx.summary_bytes)}`],
      ['last request estimate',`${n(request.context_tokens_estimate)} (${request.context?.estimate_source || 'bytes/4'})`],
      ['last compaction before / after',`${n(compact.before)} / ${n(compact.after_estimate)} (estimate)`],
      ['summary tokens billed',n((c.prompt || 0)+(c.output || 0))],
      ['failed compactions',n(report.compaction_failures)],
      ['system / schema estimates',`${n(request.system_tokens_estimate)} / ${n(request.schema_tokens_estimate)}`],
      ['request system / schema bytes',`${n(shape.system_bytes)} / ${n(shape.schema_bytes)}`],
      ['request user / assistant bytes',`${n(shape.user_bytes)} / ${n(shape.assistant_bytes)}`],
      ['request tool-result bytes',n(shape.tool_result_bytes)],
      ['assistant reasoning / tool-argument source bytes',`${n(shape.reasoning_source_bytes)} / ${n(shape.tool_arguments_source_bytes)}`],
      ['tool calls / results in request',`${n(shape.tool_calls)} / ${n(shape.tool_results)}`],
    ]);
    note('Request composition is measured in JSON bytes, not tokens. Reasoning and argument source bytes are subsets of assistant bytes; provider token usage remains authoritative.');
    note('Summaries are lossy model interpretations; the original ledger remains the evidence. Full oversized tool results are stored on the originating node.');
    const runtime=request.runtime || report.runtime || {};
    section('Trace quality and runtime',[
      ['missing usage / cache fields',`${n(t.missing_usage)} / ${n(t.missing_cache)} calls`],
      ['unpriced calls / unknown reasoning',`${n(t.unpriced)} / ${n(t.reasoning_unknown)}`],
      ['request bytes / messages / tools',`${n(request.request_bytes)} / ${n(request.messages)} / ${n(request.tools)}`],
      ['request hash',hash(request.request_hash)],['system / schema hashes',`${hash(request.system_hash)} / ${hash(request.schema_hash)}`],
      ['Lua source / mode',`${hash(runtime.source_hash)} / ${runtime.lua_mode || '?'}`],
      ['binary / process',`${hash(runtime.native?.binary_sha256)} / ${n(runtime.native?.process_id)}`],
      ['recent failures',(report.errors || []).map(e=>`${e.kind}: ${e.error || e.name || e.code || 'unspecified'}`).join('\n') || 'none recorded'],
    ]);
    note('Answer completion is not verified task success. No efficiency score is claimed without judging the actual work. Exports contain metadata and errors; review before sharing.');
    const actions=document.createElement('div'); actions.className='harness-actions';
    for (const [label,scope] of [['Export session','session'],['Export node · 48h','node']]) {
      const button=document.createElement('button'); button.type='button'; button.textContent=label;
      button.disabled=scope==='session' && !report.session_id;
      button.addEventListener('click',()=>this.dispatchEvent(new CustomEvent('export',{detail:{scope},bubbles:true})));
      actions.append(button);
    }
    this.append(actions);
  }
}
customElements.define('wa-harness-status',WaHarnessStatus);

// Read-only lifecycle inventory. Handler controls remain in Jobs; events grant no effects.
class WaHookEvents extends HTMLElement {
  set catalogue(value) {
    this.replaceChildren();
    if (!value || value.schema !== 1 || value.read_only !== true || !Array.isArray(value.events) || value.events.some(event => !event || typeof event !== 'object' || typeof event.id !== 'string' || !Array.isArray(event.handlers) || event.handlers.some(handler => !handler || typeof handler !== 'object'))) {
      this.message = 'Hook inventory unavailable: unsupported catalogue; no events inferred.';
      return;
    }
    const note = document.createElement('p'); note.textContent = value.note || 'Read-only event inventory, not execution authority.';
    this.append(note);
    for (const event of value.events) {
      const row = document.createElement('section'); row.className = 'job-row'; row.dataset.eventId = String(event.id || '');
      const name = document.createElement('strong'); name.textContent = event.name || event.id || 'Unnamed event';
      const status = document.createElement('div'); status.className = 'job-status';
      status.textContent = `${event.id || '?'} · ${event.kind || '?'} · ${event.state || 'state unknown'}`;
      const producer = document.createElement('div'); producer.textContent = 'Producer: ' + (event.producer || 'unknown');
      const boundary = document.createElement('div'); boundary.textContent = 'Boundary: ' + (event.boundary || 'unknown');
      row.append(name, status, producer, boundary);
      if (event.source_job) { const source = document.createElement('div'); source.textContent = 'Source job: ' + event.source_job; row.append(source); }
      const handlers = document.createElement('div'); handlers.className = 'hook-handlers';
      if (!Array.isArray(event.handlers) || !event.handlers.length) handlers.textContent = 'No configured event-job handlers; native callbacks are not job approvals.';
      else for (const handler of event.handlers) {
        const line = document.createElement('div');
        line.textContent = `${handler.name || handler.id} (${handler.id}) · ${handler.enabled ? 'enabled' : 'disabled'} · revision ${handler.revision ?? 'unknown'} · ${handler.action || '?'} · ${handler.queued ?? 'unknown'} queued`;
        if (handler.last_delivery) line.textContent += ` · last ${handler.last_delivery.state || 'unknown'}: ${handler.last_delivery.detail || ''}`;
        handlers.append(line);
      }
      row.append(handlers);
      const details = document.createElement('details');
      const summary = document.createElement('summary'); summary.textContent = 'Reliability / guarantees';
      const explanation = document.createElement('p'); explanation.textContent = event.reliability || 'No reliability claim recorded.';
      details.append(summary, explanation); row.append(details); this.append(row);
    }
    if (!value.events.length) { const empty = document.createElement('p'); empty.textContent = 'Catalogue returned no events. This is not proof that native callbacks do not exist.'; this.append(empty); }
  }
  set message(text) { this.replaceChildren(); const note = document.createElement('p'); note.textContent = String(text); this.append(note); }
}
customElements.define('wa-hook-events', WaHookEvents);

// Jobs are automation rules. They are not the operations used to execute their actions.
// MCP inventory reads no app and never launches a server. Explicit controls emit
// intent; the app retains data/errors and keeps drafts separate from refreshes.
class WaMcps extends HTMLElement {
  connectedCallback(){
    if(this.editor)return;
    this.drafts=new Map();this.notice=document.createElement('p');this.notice.setAttribute('role','status');
    this.retry=document.createElement('button');this.retry.type='button';this.retry.textContent='Refresh MCPs';this.retry.onclick=()=>this.emit('list',{},this.retry);
    this.list=document.createElement('div');this.list.className='mcp-list';
    // One policy control, deliberately separate from the read-only MCP: it toggles the
    // connector's deterministic transcript replies; it cannot send arbitrary text.
    this.posting=document.createElement('section');this.posting.className='job-row';
    const postingLabel=document.createElement('label');postingLabel.className='job-toggle';
    this.postingToggle=document.createElement('input');this.postingToggle.type='checkbox';this.postingToggle.setAttribute('aria-label','Reply to audio with a transcript');
    const postingName=document.createElement('strong');postingName.textContent='WhatsApp audio transcripts';
    postingLabel.append(this.postingToggle,postingName);
    this.postingStatus=document.createElement('p');this.postingStatus.textContent='Reading the posting switch…';
    this.posting.append(postingLabel,this.postingStatus);
    this.postingToggle.addEventListener('change',()=>this.setPosting(this.postingToggle.checked));
    const details=document.createElement('details'),summary=document.createElement('summary');summary.textContent='Add or edit a trusted MCP';
    this.editor=document.createElement('textarea');this.editor.rows=8;this.editor.className='mcp-editor';this.editor.setAttribute('aria-label','Reviewed MCP definition JSON');
    this.template=document.createElement('button');this.template.type='button';this.template.textContent='WhatsApp read-only template';
    this.template.onclick=()=>{if(this.data?.templates?.whatsapp){this.editor.value=JSON.stringify(this.data.templates.whatsapp,null,2);details.open=true;}};
    this.save=document.createElement('button');this.save.type='button';this.save.textContent='Save disabled definition';
    this.save.onclick=()=>{try{const definition=JSON.parse(this.editor.value);this.emit('put',{definition},this.save);}catch(error){this.message='Invalid JSON: '+String(error.message||error);}};
    const warning=document.createElement('p');warning.textContent='Trusted executable code, not a sandbox. Credentials are environment-variable references. Tools need local read/write approval; server hints grant nothing. Saving/probing leaves the connector disabled. Jobs alone own triggers and wakes.';
    details.append(summary,warning,this.template,this.editor,this.save);this.append(this.retry,this.notice,this.list,this.posting,details);
  }
  emit(action,args,control){this.dispatchEvent(new CustomEvent('mcp-action',{bubbles:true,detail:{action,args,control}}));}
  async postingCall(payload){
    const response=await fetch('/whatsapp/posting',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(payload)});
    if(!response.ok)throw Error('HTTP '+response.status);
    const value=await response.json();
    if(!value||value.ok!==true)throw Error(value&&value.error||'posting_unavailable');
    return value;
  }
  async loadPosting(){
    if(!this.postingToggle)return;
    this.postingStatus.textContent='Reading the posting switch…';
    // The switch is the wa-whatsapp component's own configuration: `enabled` is its posting gate and
    // `connection` is what the host says the component is doing, so a stopped component is said to be
    // stopped rather than shown as an unknown connector.
    try{const value=await this.postingCall({action:'status'});this.postingToggle.checked=value.enabled===true;this.postingStatus.textContent=value.connection==='running'?'The component is running; transcripts of the allowed chats are posted.':'Component '+String(value.connection||'unknown')+'.';}
    catch(error){this.postingToggle.disabled=true;this.postingStatus.textContent='Posting control unavailable: '+String(error.message||error);}
  }
  async setPosting(enabled){
    if(!this.postingToggle)return;
    this.postingToggle.disabled=true;const previous=!enabled;
    try{const value=await this.postingCall({action:'set',enabled});this.postingToggle.checked=value.enabled===true;this.postingStatus.textContent=value.enabled?'Transcript replies enabled for the allowed chats.':'Transcript replies disabled.';}
    catch(error){this.postingToggle.checked=previous;this.postingStatus.textContent='Posting change refused: '+String(error.message||error);}
    finally{this.postingToggle.disabled=false;}
  }
  set message(value){this.notice.textContent=String(value||'');}
  set busy(value){this.pending=!!value;this.querySelectorAll('button').forEach(button=>button.disabled=!!value||button.dataset.approvalRequired==='true');}
  configureScope(scope){
    if(this.scope===scope)return;this.connectedCallback();if(this.scope!==undefined)this.drafts.set(this.scope,this.editor.value);
    this.scope=scope;this.editor.value=this.drafts.get(scope)||'';this.data=null;this.list.replaceChildren();this.message='MCP inventory not yet loaded for this node/account';this.postingLoaded=false;this.postingToggle.disabled=false;this.postingStatus.textContent='Reading the posting switch…';this.busy=false;
  }
  set inventory(data){
    this.connectedCallback();this.data=data;this.list.replaceChildren();
    // The template button only appears when the node actually publishes one: the WhatsApp template was
    // the Node bridge, deleted 10/11, so an empty templates map hides it instead of leaving a dead button.
    this.template.hidden=!data?.templates?.whatsapp;
    // One list, from the node's own answer (`GET /mcp` composes this node's registry and every peer's
    // connectors into `connectors`). The rows are the same facts `wa chat` prints: where it runs, its
    // transport, its state, how many tools the model is given now - and, opened, the exact names, their
    // descriptions and their input schemas. Nothing here probes or connects on its own.
    const readOnly=data.read_only===true;
    const connectors=Array.isArray(data.connectors)?data.connectors:null;
    if(!connectors){const note=document.createElement('p');note.textContent='This node did not report a connector list (older build). Refresh after it is updated.';this.list.append(note);}
    if(connectors&&!connectors.length){const empty=document.createElement('p');empty.textContent='No service is registered here and no peer exports one.';this.list.append(empty);}
    for(const connector of connectors||[]){
      const row=document.createElement('section');row.className='job-row';row.dataset.connector=String(connector.key||'');
      const name=document.createElement('strong');name.textContent=`${connector.name||connector.id} · ${connector.key}`;
      const status=document.createElement('div');status.className='job-status';
      // One line per service, the same columns for every kind: what it is, where it runs, how it
      // stands, and how much it carries. The node is a COLUMN here, never a heading over a group - the
      // built-in WhatsApp row and a peer's MCP connector read the same way (operator, 13/11).
      const type=connector.type||'MCP';
      const nodePhrase=connector.node_phrase||`on ${connector.where}`;
      const count=connector.count_phrase||`${connector.tool_count} tool${connector.tool_count===1?'':'s'} callable now`;
      const stateWord=connector.state_label||connector.state;
      status.textContent=`${type} · ${nodePhrase} · ${stateWord} · ${count}${connector.error?` · ${connector.error}`:''}`;
      const policy=document.createElement('p');policy.textContent=`policy: tier ${connector.policy?.tier||'?'} — ${connector.policy?.approval||'no approval recorded'}`;
      const controls=document.createElement('div');controls.className='job-controls';
      const button=(label,action,args)=>{const b=document.createElement('button');b.type='button';b.textContent=label;b.onclick=()=>this.emit(action,{...args,expected_revision:connector.revision},b);return b;};
      if(connector.scope==='local'){
        controls.append(button('Probe (no tool call)','probe',{id:connector.id}));
        const edit=document.createElement('button');edit.type='button';edit.textContent='Edit definition';
        edit.onclick=()=>{const server=(this.data.servers||[]).find(entry=>entry.id===connector.id);if(!server)return;this.editor.value=JSON.stringify(server.definition,null,2);this.editor.closest('details').open=true;};
        controls.append(edit);
      }
      const toggle=button(connector.enabled?'Turn off':'Turn on','toggle',{connector:connector.key,enable:!connector.enabled});
      // A connector whose registry the peer did not report cannot be changed from here: the row says so in
      // its policy line, so the control must not contradict it. Disabled with the reason, not offered and
      // then refused.
      const untoggleable=connector.note==='connector_registry_not_reported';
      toggle.dataset.approvalRequired=String(readOnly||untoggleable);toggle.disabled=readOnly||untoggleable;
      if(untoggleable)toggle.title='That peer reported its tools, not its registry: nothing to toggle here until it runs a build that lists connectors.';
      controls.append(toggle);
      row.append(name,status,policy,controls);
      const details=document.createElement('details'),summary=document.createElement('summary');
      summary.textContent=`Controls it gives the model (${(connector.tools||[]).length})`;
      details.append(summary);
      const list=document.createElement('ul');list.className='mcp-tools';
      for(const tool of connector.tools||[]){
        const item=document.createElement('li');
        const exact=document.createElement('code');exact.textContent=String(tool.name||'');
        const meta=document.createElement('span');meta.textContent=` · ${tool.approval||'unknown'}${tool.published?' · callable now':' · not callable now'}${tool.note?` · ${tool.note}`:''}`;
        item.append(exact,meta);
        if(tool.description){const description=document.createElement('div');description.textContent=String(tool.description);item.append(description);}
        const schema=document.createElement('pre');schema.className='mcp-schema';
        schema.textContent='schema: '+String(tool.schema||JSON.stringify(tool.parameters||{}));
        item.append(schema);list.append(item);
      }
      details.append(list);row.append(details);this.list.append(row);
    }
    const counts=data.counts||{};
    this.message=`${counts.services??(connectors||[]).length} services · ${counts.built_in??0} built-in, ${counts.mcp??0} MCP · ${counts.enabled??0} connected · ${counts.tools??0} tools callable now · registry revision ${data.revision??'?'}${readOnly?' · read-only (a master turns one on or off)':''}. Inventory does not probe or connect.`;
    if(!this.postingLoaded){this.postingLoaded=true;this.loadPosting();}
  }
}
customElements.define('wa-mcps',WaMcps);

class WaJobs extends HTMLElement {
  set items(items) {
    this.replaceChildren();
    if (!items.length) {
      this.textContent = 'No jobs configured. Add a reviewed definition with wa-sentinel job put <file.json>. New or edited jobs are disabled.';
      return;
    }
    for (const job of items) {
      const row = document.createElement('section'); row.className = 'job-row';
      const label = document.createElement('label'); label.className = 'job-toggle';
      const toggle = document.createElement('input'); toggle.type = 'checkbox'; toggle.checked = job.enabled === true;
      toggle.setAttribute('aria-label', `Enable job ${job.name || job.id}`);
      const name = document.createElement('strong'); name.textContent = job.name || job.id;
      label.append(toggle, name);
      toggle.addEventListener('change', () => {
        const enabled = toggle.checked;
        toggle.checked = job.enabled === true; toggle.disabled = true;
        this.dispatchEvent(new CustomEvent('job-toggle', { bubbles: true, detail: { id: job.id, enabled, control: toggle } }));
      });
      const status = document.createElement('div'); status.className = 'job-status';
      status.textContent = `${job.enabled ? 'enabled' : 'disabled'} · ${job.trigger?.kind || '?'} → ${job.action?.kind === 'wake' ? 'agent wake' : 'deterministic execution'} · ${job.queued || 0} queued`;
      const source = document.createElement('div'); source.textContent = job.source_status || 'source not observed';
      const last = document.createElement('div');
      last.textContent = job.last_delivery ? `Last delivery: ${job.last_delivery.state} · ${job.last_delivery.detail || ''}` : 'No deliveries yet';
      const details = document.createElement('details'); const summary = document.createElement('summary'); summary.textContent = 'Review trigger and instruction';
      const config = document.createElement('pre'); config.textContent = JSON.stringify({controls: job.controls, trigger: job.trigger, action: job.action, revision: job.revision}, null, 2);
      details.append(summary, config); row.append(label, status, source, last);
      // A job's controls are the numbers the operator chose for a deterministic step - how old a message may
      // be and still be answered. They are on the surface because a number nobody can see is a number nobody
      // can change, and they are the part of a definition that is meant to be tuned. What a field holds is
      // sent as it is: an empty field sends null rather than a zero nobody typed, and the store is the only
      // thing that judges a range or the relation between two values. A second copy of those rules here
      // would be a second thing to disagree with it, so a refusal is shown in the store's own words.
      const declared = job.controls && typeof job.controls === 'object' && !Array.isArray(job.controls) ? Object.keys(job.controls) : [];
      if (declared.length) {
        const block = document.createElement('div'); block.className = 'job-controls';
        const fields = new Map();
        for (const controlName of declared) {
          const field = document.createElement('label'); field.className = 'job-control';
          const caption = document.createElement('span'); caption.textContent = controlName;
          const input = document.createElement('input'); input.type = 'number'; input.step = '1'; input.value = String(job.controls[controlName]);
          input.setAttribute('aria-label', `Control ${controlName} for job ${job.name || job.id}`);
          field.append(caption, input); fields.set(controlName, input); block.append(field);
        }
        const save = document.createElement('button'); save.type = 'button'; save.textContent = 'Set controls';
        save.addEventListener('click', () => {
          const values = {};
          for (const [controlName, input] of fields) values[controlName] = input.value.trim() === '' ? null : Number(input.value);
          save.disabled = true;
          this.dispatchEvent(new CustomEvent('job-controls', { bubbles: true, detail: { id: job.id, control: save, controls: values } }));
        });
        const warning = document.createElement('div'); warning.className = 'job-control-note';
        warning.textContent = 'Saving a control is an edit: the revision moves, queued deliveries are cancelled, and the job is left disabled until you enable it again.';
        block.append(save, warning); row.append(block);
      }
      row.append(details); this.append(row);
    }
    const note = document.createElement('p'); note.textContent = 'Disabling cancels queued deliveries. An action already admitted may have effects; running scripts receive cancellation. Re-enabling does not replay cancelled deliveries. Browser events are untrusted data.'; this.append(note);
  }
}
customElements.define('wa-jobs', WaJobs);

// Execution is owned by the node. This component emits intent and renders receipts;
// changing conversations or closing the Engine never cancels a task.
class WaTasks extends HTMLElement {
  connectedCallback() {
    if (this.form) return;
    this.form = document.createElement('form'); this.form.className = 'task-form';
    const field = (label, element) => {
      const wrapper = document.createElement('label'); wrapper.textContent = label;
      element.setAttribute('aria-label', label); wrapper.append(element); this.form.append(wrapper); return element;
    };
    this.parent = field('Parent conversation', document.createElement('select'));
    this.profile = field('Approved profile', document.createElement('select'));
    this.prompt = field('Task and completion criteria', document.createElement('textarea'));
    this.prompt.required = true; this.prompt.rows = 3;
    this.start = document.createElement('button'); this.start.type = 'submit'; this.start.textContent = 'Start child task';
    this.form.append(this.start);
    this.form.addEventListener('submit', event => {
      event.preventDefault();
      const prompt = this.prompt.value.trim(), parent = this.parent.value, profile = this.profile.value;
      if (!prompt || !parent || !profile || this.start.disabled) return;
      const fingerprint = JSON.stringify({prompt, parent, profile});
      if (this.submission?.fingerprint !== fingerprint) this.submission = {fingerprint, key: crypto.randomUUID()};
      this.pending = true; this.start.disabled = true;
      this.emit('start', {prompt, parent, profile, key: this.submission.key, control: this.start});
    });
    const refresh = document.createElement('button'); refresh.type = 'button'; refresh.textContent = 'Refresh tasks';
    refresh.addEventListener('click', () => this.emit('refresh'));
    this.notice = document.createElement('p'); this.notice.setAttribute('role','status');
    this.list = document.createElement('div'); this.list.className = 'task-list';
    this.evidence = document.createElement('pre'); this.evidence.className = 'task-evidence'; this.evidence.hidden = true;
    this.more = document.createElement('button'); this.more.type='button'; this.more.hidden=true;
    this.more.textContent='Load more output';
    this.more.addEventListener('click',()=>this.emit('more-output',{...this.outputCursor,control:this.more}));
    const create=document.createElement('details');
    const summary=document.createElement('summary'); summary.textContent='New child task';
    create.append(summary,this.form);
    this.append(create,refresh,this.notice,this.list,this.evidence,this.more);
  }
  emit(action, detail = {}) { this.dispatchEvent(new CustomEvent('task-action',{bubbles:true,detail:{action,...detail}})); }
  set message(text) { this.notice.textContent = text; }
  showEvidence(value, cursor) {
    this.evidence.hidden = false;
    this.evidence.textContent = typeof value === 'string' ? value : JSON.stringify(value,null,2);
    this.outputCursor=cursor; this.more.hidden=!cursor;
  }
  finishSubmission() { this.pending=false; this.start.disabled=!this.parent.value || !this.profile.value; }
  set data({sessions = [], tasks = [], profiles = [], runs = {}, current = ''}) {
    const options = (select, rows, preferred) => {
      const selected = select.value || preferred;
      select.replaceChildren(...rows.map(row => {const option=document.createElement('option'); option.value=row.id; option.textContent=row.title || row.description || row.id; return option;}));
      if (rows.some(row=>row.id===selected)) select.value=selected;
    };
    options(this.parent,sessions.filter(s=>!s.parent_session_id),current);
    options(this.profile,profiles.filter(p=>p.available!==false));
    this.start.disabled = this.pending || !this.parent.value || !this.profile.value;
    const titles = new Map(sessions.map(s=>[s.id,s.title || s.id]));
    const cards = [];
    const add = (title, state, detail, controls) => {
      const card=document.createElement('section'); card.className='task-card'; card.dataset.state=state;
      let heading=document.createElement('strong'); heading.textContent=title;
      if(title.length>160) {
        heading=document.createElement('details'); heading.className='task-objective';
        const summary=document.createElement('summary'); summary.textContent=title.slice(0,120)+'…';
        const full=document.createElement('p'); full.textContent=title;
        heading.append(summary,full);
      }
      const status=document.createElement('span'); status.className='task-state'; status.textContent=state;
      const text=document.createElement('p'); text.textContent=detail;
      const actions=document.createElement('div'); actions.className='task-actions';
      for (const [label,action,data] of controls) {
        const button=document.createElement('button'); button.type='button'; button.textContent=label;
        button.addEventListener('click',()=>this.emit(action,{...data,control:button})); actions.append(button);
      }
      card.append(heading,status,text,actions); cards.push(card);
    };
    for (const task of tasks) {
      const controls=[['Open conversation','open',{session:task.session_id}],['Inspect result','result',{id:task.subagent_id}]];
      if (task.parent_session_id) controls.push(['Open parent','open',{session:task.parent_session_id}]);
      if (!task.settled && task.state!=='unknown') controls.push(['Cancel task','cancel',{id:task.subagent_id}]);
      add(task.prompt || `${task.profile} · ${task.subagent_id}`,agentDisplayState(task),
        `Parent: ${titles.get(task.parent_session_id) || task.parent_session_id || 'none'}${task.error ? ' · '+task.error : ''}`,controls);
    }
    for (const conversation of sessions) {
      const records=runs[conversation.id] || [];
      for (const run of records.filter(r=>['running','queued','unknown','not_started','failed'].includes(r.state))) {
        const detail={session:conversation.id,runId:run.run_key ?? run.run_id};
        const controls=[['Open conversation','open',detail],['Inspect run','inspect-run',detail]];
        if (['running','queued'].includes(run.state)) controls.push(['Cancel run','cancel-run',detail]);
        add(conversation.title || conversation.id,run.state,
          run.state==='unknown' ? 'Execution was interrupted. Inspect effects before continuing.' :
          run.state==='not_started' ? 'This request did not start. Inspect it before submitting again.' : `Run ${run.run_key ?? run.run_id}`,controls);
      }
    }
    // WHY THE RANK OF `accepted` CHANGED: it was ranked with `running`, which is how a child waiting for
    // a slot sorted as if it were at work. `accepted` is the record's word for `queued` (see
    // `agentDisplayState`), and it is ranked and displayed as one, so the old entry stays only as the
    // honest place for a node that still sends that word.
    cards.sort((a,b)=>agentStateRank(a.dataset.state)-agentStateRank(b.dataset.state));
    const history=cards.filter(card=>['completed','cancelled'].includes(card.dataset.state));
    const currentCards=cards.filter(card=>!history.includes(card));
    if (!currentCards.length) { const empty=document.createElement('p'); empty.textContent='No delegated tasks or runs needing attention.'; currentCards.push(empty); }
    if(history.length) {
      const details=document.createElement('details'); details.className='task-history';
      details.open=!!this.list.querySelector('.task-history')?.open;
      const summary=document.createElement('summary'); summary.textContent=`Settled task history (${history.length})`;
      details.append(summary,...history); currentCards.push(details);
    }
    this.list.replaceChildren(...currentCards);
  }
}
customElements.define('wa-tasks', WaTasks);

// <wa-chat-shell> - the one chat surface, shared by the main conversation and every child pane.
//
// The main chat and a subagent's panel are the *same* chat furniture, not two of them: the message
// list, the composer, the attachment strip, the model strip and the notification sound live here
// once, so an improvement to any of them is one edit instead of two (DESIGN.md §1, §10).
//
// The shell owns the furniture and the gestures: the transcript region, the composer and its
// controls, the attach/paste/drop intake, the attachment chips, the draft textarea's mechanics
// (autosize, Enter sends), the send button's busy state, the model readout and picker, and the
// chime. What it deliberately does *not* own is what a send means - thread, transport, streaming -
// and how one ledger row becomes a bubble: those are the host's, and a host hears about the former
// through CustomEvents only (`chat-send`, `chat-files`, `chat-attachments`), never by reaching into
// this element's internals.
//
// A host may author its own children. They are distributed by `data-slot`:
//   (none)        the transcript region - an empty state
//   float         the transcript region's own box, above the scroll (a scroll-to-latest arrow):
//                 pinned to that box's bottom edge, so it cannot drift over the composer
//   footer-left   before the attach control, in authored order
//   footer-right  before the model readout
//   balloon       inside the composer, so an author-provided <wa-balloon> keeps its anchor and its
//                 measured position (`.composer` is the positioning context)
// The primary shell (`primary`) also takes the ids this app and its tests have always addressed
// (`messages`, `composer`, `input`, `send`, `attach`, `file`, `attachments`, `composer-model`).
// A second shell must not duplicate ids in one document, so it carries classes only.

// §11's accepted image set: the types the provider gateway itself takes. Anything else that claims
// to be an image is refused where it can be reported, rather than sent and rejected mid-run.
const CHAT_IMAGE_TYPES = ["image/png", "image/jpeg", "image/webp", "image/gif"];

function chatIsImage(file) { return CHAT_IMAGE_TYPES.includes(String((file && file.type) || "").toLowerCase()); }

function chatHasFiles(event) {
  const types = event.dataTransfer && event.dataTransfer.types;
  return types ? Array.from(types).includes("Files") : false;
}

function chatReadAsDataURL(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result || ""));
    reader.onerror = () => reject(reader.error || new Error("read_failed"));
    reader.readAsDataURL(file);
  });
}

// One control, built in one place.
//
// Every control the composer footer carries - the append-file button the shell ships, and the actions a
// host puts beside it (`<wa-chat-actions>` below) - is built here, and `chat-control` (style.css) is the
// whole box. That is the point: the two cannot be the same height because two rules happen to agree
// today, and a change to the one box moves all of them. `text` is what makes a control a labelled one;
// the box is the same, and only its width follows its own label.
function chatControl({ part = "", action = "", id = "", text = "", name = "", title = "", icon = "" } = {}) {
  const button = document.createElement("button");
  button.type = "button";
  button.className = "chat-control";
  if (part) button.setAttribute("data-part", part);
  if (action) button.dataset.action = action;
  if (id) button.id = id;
  if (text) { button.dataset.label = text; button.textContent = text; }
  // A control that is a glyph and nothing else keeps its name in `title`/`aria-label`, the way the
  // append-file control always has: the reader still knows what the paperclip does.
  const accessible = name || text;
  if (accessible) button.setAttribute("aria-label", accessible);
  button.title = title || accessible || action;
  if (icon) button.innerHTML = icon;
  return button;
}

// The append-file glyph. The button around it is not authored here: `_ensure()` builds it with
// `chatControl()`, so this footer has one control factory rather than one markup path plus one code path.
const CHAT_ATTACH_ICON = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M16.5 6.6 8.7 14.4a1.5 1.5 0 0 0 2.1 2.1l7.8-7.8a3.5 3.5 0 0 0-5-5l-8.1 8.1a5.5 5.5 0 0 0 7.8 7.8l6.7-6.7-1.4-1.4-6.7 6.7a3.5 3.5 0 0 1-5-5l8.1-8.1a1.5 1.5 0 0 1 2.1 2.1z"/></svg>';

class WaChatWarning extends HTMLElement {
  connectedCallback() { this.setAttribute('role','status'); this.setAttribute('aria-live','polite'); }
  set message(value) { this.setNotice('liveness',value); }
  // `expireMs` is for notices that describe one refused action, not a state that is still true:
  // the same kind is replaced in place (never appended) and then withdrawn on its own. A notice
  // with no expiry keeps the existing behaviour - state warnings stay until their state changes.
  setNotice(kind,value,expireMs) {
    this._notices ||= new Map();
    this._noticeTimers ||= new Map();
    const timer=this._noticeTimers.get(kind);
    if(timer!==undefined){clearTimeout(timer);this._noticeTimers.delete(kind);}
    if(value)this._notices.set(kind,String(value));else this._notices.delete(kind);
    const ttl=Number(expireMs);
    if(value && Number.isFinite(ttl) && ttl>0)
      this._noticeTimers.set(kind,setTimeout(()=>{this._noticeTimers.delete(kind);this.setNotice(kind,'');},ttl));
    this._paintNotices();
  }
  _paintNotices() {
    const text=Array.from(this._notices.values()).join('\n');
    if(this.textContent!==text)this.textContent=text;
    if(this.hidden!==!text)this.hidden=!text;
  }
  disconnectedCallback() {
    for(const timer of this._noticeTimers?.values()||[])clearTimeout(timer);
    this._noticeTimers?.clear();
  }
  clearNotices() {
    for(const timer of this._noticeTimers?.values()||[])clearTimeout(timer);
    this._noticeTimers?.clear();
    this._notices?.clear();this.setNotice('liveness','');
  }
}
customElements.define('wa-chat-warning',WaChatWarning);

const CHAT_SHELL_MARKUP = `
  <wa-chat-warning data-part="warning" hidden></wa-chat-warning>
  <div class="chat-content" data-part="region"><div class="messages" data-part="content"></div></div>
  <div class="chat-host" data-part="host"></div>
  <form class="composer" data-part="composer">
    <div class="attachments" data-part="attachments"></div>
    <div class="composer-row">
      <textarea rows="1" data-part="input" placeholder="Message wasm-agent…"></textarea>
      <button class="send" type="submit" data-part="send" title="Send" aria-label="Send">
        <svg class="icon-send" viewBox="0 0 24 24" aria-hidden="true"><path d="M2 21 23 12 2 3v7l15 2-15 2z"/></svg>
        <svg class="icon-stop" viewBox="0 0 24 24" aria-hidden="true"><rect x="6" y="6" width="12" height="12" rx="2"/></svg>
      </button>
    </div>
    <div class="composer-footer">
      <div class="footer-left" data-part="footer-left"></div>
      <div class="footer-right" data-part="footer-right">
        <span class="composer-model" data-part="model" title="Model used for the latest request">connecting…</span>
      </div>
    </div>
  </form>`;

class WaChatShell extends HTMLElement {
  connectedCallback() { this._ensure(); }

  _ensure() {
    if (this._built) return;
    this._built = true;
    // The host's authored children survive the template: they are moved back into the region that
    // `data-slot` names.
    const seed = Array.from(this.childNodes);
    this.innerHTML = CHAT_SHELL_MARKUP;
    const part = (name) => this.querySelector('[data-part="' + name + '"]');
    this._content = part("content");
    // The transcript's own box: the element a control pinned to "the bottom of the chat content"
    // is positioned against. The scroll container is inside it, because an absolutely positioned
    // child of the scroll container would scroll away with the transcript.
    this._region = part("region");
    this._warning = part("warning");
    this._host = part("host");
    this._form = part("composer");
    this._attachmentsEl = part("attachments");
    this._input = part("input");
    this._send = part("send");
    // The two controls this footer always had, built instead of authored: the attach button and the
    // file input it drives (".footer-left" holds a host's own children, then these).
    this._attach = chatControl({ part: "attach", name: "Append a file", title: "Append a file", icon: CHAT_ATTACH_ICON });
    this._file = document.createElement("input");
    this._file.type = "file";
    this._file.multiple = true;
    this._file.hidden = true;
    this._file.setAttribute("data-part", "file");
    this._footerLeft = part("footer-left");
    this._footerRight = part("footer-right");
    this._modelEl = part("model");
    this._attachments = [];
    this._busy = false;
    this._epoch = 0;
    const left = [], right = [], balloons = [];
    for (const node of seed) {
      const slot = node.nodeType === 1 ? node.getAttribute("data-slot") : null;
      if (slot === "float") this._region.append(node);
      else if (slot === "footer-left") left.push(node);
      else if (slot === "footer-right") right.push(node);
      else if (slot === "balloon") balloons.push(node);
      else this._content.append(node);
    }
    this._footerLeft.prepend(...left);
    this._footerLeft.append(this._attach, this._file);
    this._footerRight.prepend(...right);
    this._form.append(...balloons);
    if (this.hasAttribute("placeholder")) this._input.placeholder = this.getAttribute("placeholder");
    if (this.hasAttribute("label")) this._input.setAttribute("aria-label", this.getAttribute("label"));
    if (this.hasAttribute("primary")) this._legacyIds();
    this._wire();
  }

  // The ids the app and its tests address. Deliberately not on every instance: two shells in one
  // document would make `getElementById` a lie about which chat it returned.
  _legacyIds() {
    const ids = { content: "messages", composer: "composer", input: "input", send: "send",
      attach: "attach", file: "file", attachments: "attachments", model: "composer-model" };
    for (const [name, id] of Object.entries(ids)) {
      const node = this.querySelector('[data-part="' + name + '"]');
      if (node && !node.id) node.id = id;
    }
  }

  _wire() {
    // Enter sends, Shift+Enter is a newline. A host whose Enter means something else (the main chat's
    // `/` command list, a run in flight keeping the draft) sets `enterLocked` or leaves `busy` set,
    // and the shell leaves the key alone for the host's own listener.
    this._input.addEventListener("keydown", (event) => {
      if (event.key !== "Enter" || event.shiftKey || event.ctrlKey || event.metaKey || event.altKey) return;
      if (this._busy) {event.preventDefault();return;}
      if (this.enterLocked) return;
      event.preventDefault();
      this._form.requestSubmit();
    });
    this._input.addEventListener("input", () => this.autosize());
    this._input.addEventListener("paste", (event) => this._paste(event));
    this._attach.addEventListener("click", () => this._file.click());
    this._file.addEventListener("change", () => { this._acceptFiles(this._file.files); this._file.value = ""; });
    // The form's own submit is the one path a click, an Enter and a `requestSubmit()` all take, so
    // the host is told once, wherever it came from.
    this._form.addEventListener("submit", (event) => {
      event.preventDefault();
      this.emit("chat-send", { text: this._input.value.trim(), busy: this._busy });
    });
    let depth = 0;
    const clearDrop = () => { depth = 0; this.classList.remove("dropping"); };
    this.addEventListener("dragenter", (event) => {
      if (!chatHasFiles(event)) return;
      event.preventDefault();
      depth += 1;
      this.classList.add("dropping");
    });
    this.addEventListener("dragover", (event) => {
      if (!chatHasFiles(event)) return;
      // Without preventDefault on dragover the browser refuses the drop entirely.
      event.preventDefault();
      event.dataTransfer.dropEffect = "copy";
    });
    this.addEventListener("dragleave", (event) => {
      if (!chatHasFiles(event)) return;
      depth = Math.max(0, depth - 1);
      if (depth === 0) this.classList.remove("dropping");
    });
    this.addEventListener("drop", (event) => {
      if (!chatHasFiles(event)) return;
      event.preventDefault();
      clearDrop();
      this._acceptFiles(event.dataTransfer.files);
    });
  }

  emit(name, detail = {}) { this.dispatchEvent(new CustomEvent(name, { detail })); }

  // ---- the transcript region and the host's own rows ----------------------
  get content() { this._ensure(); return this._content; }
  get region() { this._ensure(); return this._region; }
  get warning() { this._ensure(); return this._warning; }
  get host() { this._ensure(); return this._host; }

  // ---- the composer ------------------------------------------------------
  get form() { this._ensure(); return this._form; }
  get input() { this._ensure(); return this._input; }
  get send() { this._ensure(); return this._send; }
  get attach() { this._ensure(); return this._attach; }
  get file() { this._ensure(); return this._file; }
  get footerLeft() { this._ensure(); return this._footerLeft; }
  get footerRight() { this._ensure(); return this._footerRight; }
  get modelEl() { this._ensure(); return this._modelEl; }

  get busy() { this._ensure(); return this._busy; }
  set busy(value) {
    this._ensure();
    this._busy = value === true;
    // One button, two meanings: the glyph and the name say which send it is, so Stop is never a
    // second control the reader has to find.
    this._send.classList.toggle("busy", this._busy);
    this._send.title = this._busy ? "Stop" : "Send";
    this._send.setAttribute("aria-label", this._send.title);
  }

  autosize() {
    this._ensure();
    this._input.style.height = "auto";
    this._input.style.height = Math.min(this._input.scrollHeight, 180) + "px";
  }

  // ---- attachments (§11) -------------------------------------------------
  get attachments() { this._ensure(); return this._attachments; }
  get attachmentsEl() { this._ensure(); return this._attachmentsEl; }

  // One path for every way a file can arrive - the attach button, a paste, a drop - so the three
  // cannot drift apart in what they accept or how they name it. `stillCurrent` is the host's own
  // notion of "the draft this read belongs to still exists": the shell knows when its *list* was
  // cleared, but only the host knows when its draft was sent (DESIGN.md §12's stacks). Returns what
  // it took, what it refused, and what belonged to a draft that had already gone out.
  async addFiles(files, stillCurrent) {
    this._ensure();
    const epoch = this._epoch;
    const current = () => epoch === this._epoch && (typeof stillCurrent !== "function" || stillCurrent());
    let added = 0, refused = 0;
    const stale = [];
    const before = this._attachments.length;
    for (const file of files || []) {
      if (!current()) { stale.push(file.name); continue; }
      if (chatIsImage(file)) {
        try {
          const data = await chatReadAsDataURL(file);
          if (!current()) { stale.push(file.name); continue; }
          this._attachments.push({ kind: "image", name: file.name, mime: file.type, data });
          added += 1;
        } catch (error) { refused += 1; }
        continue;
      }
      if (String(file.type || "").startsWith("image/")) { refused += 1; continue; }
      try {
        const text = await file.text();
        if (!current()) { stale.push(file.name); continue; }
        this._attachments.push({ kind: "text", name: file.name, text: text.slice(0, 20000) });
      } catch (error) {
        this._attachments.push({ kind: "text", name: file.name, text: "" });
      }
      added += 1;
    }
    if (added > 0) this.emit("chat-attachments", { action: "added", added, attachments: this._attachments });
    this.renderAttachments();
    if (this._attachments.length > before) this._epoch += 1;
    return { added, refused, stale };
  }

  // The chips are the shell's, so a host cannot grow a second strip that agrees with this one only
  // some of the time.
  renderAttachments() {
    this._ensure();
    this._attachmentsEl.replaceChildren();
    this._attachments.forEach((file, index) => {
      const chip = document.createElement("span");
      chip.className = "attachment" + (file.kind === "image" ? " attachment-image" : "");
      chip.title = file.name;
      if (file.kind === "image") {
        const thumb = document.createElement("img");
        thumb.className = "attachment-thumb";
        thumb.src = file.data;
        thumb.alt = file.name;
        chip.append(thumb);
      } else {
        const glyph = document.createElement("span");
        glyph.className = "attachment-file-glyph";
        glyph.textContent = "▧";
        glyph.setAttribute("role", "img");
        glyph.setAttribute("aria-label", file.name);
        chip.append(glyph);
      }
      const remove = document.createElement("button");
      remove.type = "button";
      remove.textContent = "×";
      remove.className = "attachment-remove";
      remove.title = "Remove " + file.name;
      remove.setAttribute("aria-label", remove.title);
      remove.addEventListener("click", () => {
        // Announced *before* the change, so a host that keeps an undo stack can record the state to
        // come back to. A chip removed by hand is the easiest way to lose a pasted screenshot.
        this.emit("chat-attachments", { action: "remove", index, attachments: this._attachments });
        this._attachments.splice(index, 1);
        this.renderAttachments();
      });
      chip.append(remove);
      this._attachmentsEl.append(chip);
    });
  }

  clearAttachments() {
    this._ensure();
    // The epoch moves, so a file still being read for the draft that has just been sent cannot land
    // in the composer afterwards.
    this._epoch += 1;
    this._attachments.length = 0;
    this.renderAttachments();
    this.emit("chat-attachments", { action: "cleared", attachments: this._attachments });
  }

  // Text attachments are inlined into the prompt (DESIGN.md §11). One implementation, so the main
  // conversation and a delegated child message cannot disagree about what `[file: name]` means.
  composedText(text, files) {
    this._ensure();
    const source = Array.isArray(files) ? files : this._attachments;
    const inlined = source.filter((file) => file.kind !== "image");
    if (inlined.length === 0) return text;
    const bodies = inlined.map((file) => "[file: " + file.name + "]\n" + file.text);
    return bodies.join("\n\n") + (text ? "\n\n" + text : "");
  }

  _acceptFiles(list) {
    const files = Array.from(list || []);
    if (files.length === 0) return;
    this.emit("chat-files", { files });
  }

  // A screenshot pasted from the clipboard arrives as a blob with no filename; an unnamed chip would
  // be unreadable, and the name is what the run shows the model.
  _paste(event) {
    const data = event.clipboardData;
    if (!data) return;
    const files = [];
    for (const item of data.items || []) {
      if (item.kind !== "file") continue;
      const file = item.getAsFile();
      if (file) files.push(file);
    }
    if (files.length === 0) return;   // ordinary text paste: let it through
    event.preventDefault();
    const stamped = files.map((file, index) => {
      if (file.name && file.name !== "image.png") return file;
      const extension = String(file.type || "").split("/")[1] || "png";
      const suffix = files.length > 1 ? "-" + (index + 1) : "";
      return new File([file], "pasted" + suffix + "." + extension, { type: file.type });
    });
    this._acceptFiles(stamped);
  }

  // ---- the model strip ---------------------------------------------------
  // A host with a chip of its own (the main chat authors the status chip and its §6 balloon) sets
  // only the readout. A host without one asks for the picker and gives the facts it can show: the
  // chip and balloon are then built here, so a child pane shows the same control without a second
  // copy of this markup. Facts, not controls, because in this app the provider/model store is the
  // node's and a child runs with the model it was delegated.
  setModelPicker(facts, label) {
    this._ensure();
    if (!this._modelChip) {
      const chip = document.createElement("button");
      chip.type = "button";
      chip.className = "chip context-trigger";
      chip.setAttribute("aria-haspopup", "true");
      chip.setAttribute("aria-expanded", "false");
      chip.title = "Model and settings this conversation runs with";
      this._chipLabel = document.createElement("span");
      this._chipLabel.className = "chip-label";
      chip.append(this._chipLabel);
      this._footerLeft.prepend(chip);
      const balloon = document.createElement("wa-balloon");
      balloon.className = "popover";
      const anchor = "wa-chat-model-" + (WaChatShell._instances += 1);
      chip.id = anchor;
      balloon.setAttribute("anchor", anchor);
      this._form.append(balloon);
      chip.addEventListener("click", () => {
        balloon.toggle();
        chip.setAttribute("aria-expanded", String(balloon.open));
      });
      balloon.addEventListener("close", () => chip.setAttribute("aria-expanded", "false"));
      this._modelChip = chip;
      this._modelBalloon = balloon;
    }
    this._chipLabel.textContent = label || "context unknown";
    const signature=JSON.stringify(facts);
    if(this._modelFactsSignature===signature)return this._modelChip;
    this._modelFactsSignature=signature;
    this._modelBalloon.replaceChildren(...(facts || []).map((fact) => {
      const row = document.createElement("div");
      row.className = "pop-row";
      const head = document.createElement("span");
      head.className = "pop-head";
      head.textContent = fact.label;
      const value = document.createElement("span");
      value.className = "pop-value";
      value.textContent = fact.value;
      row.append(head, value);
      return row;
    }));
    return this._modelChip;
  }
  get modelChip() { this._ensure(); return this._modelChip || null; }

  // ---- the notification sound --------------------------------------------
  // The one notification sound, built from the platform's own audio so the shell carries no asset and
  // two surfaces cannot drift into two tones. Silent until a gesture has unlocked audio in this
  // window, and it never throws: a chime that breaks a chat is worse than no chime.
  notify() {
    try {
      const AudioContext = window.AudioContext || window.webkitAudioContext;
      if (!AudioContext) return false;
      if (!this._audio) this._audio = new AudioContext();
      const context = this._audio;
      if (context.state === "suspended") context.resume().catch(() => {});
      const now = context.currentTime;
      for (const [offset, tone] of [[0, 660], [0.16, 880]]) {
        const oscillator = context.createOscillator();
        const gain = context.createGain();
        oscillator.type = "sine";
        oscillator.frequency.value = tone;
        gain.gain.setValueAtTime(0.0001, now + offset);
        gain.gain.exponentialRampToValueAtTime(0.09, now + offset + 0.02);
        gain.gain.exponentialRampToValueAtTime(0.0001, now + offset + 0.14);
        oscillator.connect(gain).connect(context.destination);
        oscillator.start(now + offset);
        oscillator.stop(now + offset + 0.16);
      }
      return true;
    } catch (error) { return false; }
  }
}
WaChatShell._instances = 0;
customElements.define("wa-chat-shell", WaChatShell);

// The row of per-message actions a chat footer carries: the main chat's Steer, and a child pane's Steer
// and Cancel task. It is the *same row* on both surfaces because it is this one element, and its buttons
// are the same control as the append-file button because it builds them with `chatControl()`.
//
// A host authors *declarations*: one child per action, carrying `data-action`, its label as its text, and
// whatever `id`/`title`/`hidden` state the host addresses (`app.js` keeps `#steer`). The row replaces each
// declaration with the built control, so a host never hand-builds a button that has to agree with another.
//
// Built once, on connect: a host wires its own listeners onto the controls it addressed by id, so a
// reconnect - the shell moves its authored children into the footer - must leave them exactly as they are.
class WaChatActions extends HTMLElement {
  connectedCallback() { this._ensure(); }

  _ensure() {
    if (this._built) return;
    this._built = true;
    this.classList.add("chat-actions");
    const declarations = Array.from(this.children).filter((node) => node.dataset && node.dataset.action);
    this.replaceChildren(...declarations.map((node) => {
      const control = chatControl({ action: node.dataset.action, id: node.id || "",
        text: node.textContent.trim(), title: node.getAttribute("title") || "" });
      // A declaration that starts hidden is a control the host reveals later (`#steer`).
      if (node.hidden === true) control.hidden = true;
      return control;
    }));
    // The row hears its own clicks and says *which action* was chosen, so a host is never listening to a
    // particular button: a control may be built later than the host wired itself, and the host is still
    // told. (A host that addresses one control by id - app.js's `#steer` - can still listen to it itself.)
    this.addEventListener("click", (event) => {
      const control = event.target instanceof Element ? event.target.closest("button[data-action]") : null;
      if (!control || control.parentNode !== this) return;
      this.dispatchEvent(new CustomEvent("chat-action",
        { bubbles: true, detail: { action: control.dataset.action, control: control } }));
    });
  }

  // What a host addresses, instead of a class it has to know about.
  get controls() { this._ensure(); return Array.from(this.querySelectorAll("button[data-action]")); }
}
customElements.define("wa-chat-actions", WaChatActions);

// Positive execution evidence only; unfinished/unknown is not proof of activity.
//
// This asks about WORK THE NODE OWES, not about what a card says, so it keeps reading the record's own
// word: `accepted` is a receipt whose run has not started, and it still means a child is coming. The
// displayed word is `agentDisplayState` below - a fix that made the card read right by taking `accepted`
// out of this list would let an accepted child fall out of the active set and the window go idle while
// the node still had work queued.
function agentTaskActive(task) {
  return !!task && task.settled !== true && task.settled !== 1
    && ['running','accepted','queued','placing'].includes(task.state);
}
// The word a card shows for a child, which is not always the record's word.
//
// The native record answers `accepted` for a receipt that is admitted and whose run has not started: the
// child is waiting for a slot on its node (rust/wa-host/src/subagents.rs acquires capacity in the child's
// own thread, after admission) or for the predecessor in its session. That is exactly what the same
// runtime's own summary counts under `queued` (`accepted` -> `queued` there), so a card printing the
// record's word for it disagreed with the node's own counts about one and the same child - the operator
// report: "once the slots are full ... instead of showing queued ... show accepted". One mapping, here,
// and every card surface prints what it returns; no card decides for itself.
function agentDisplayState(task) {
  const state=String((task && task.state) || '').trim();
  if (state==='accepted') return 'queued';
  return state || 'unknown';
}
// Where a state's work stands, for the ordering of both card lists: what is executing, what is only
// waiting for a slot (`queued`, `placing`) or for its run to begin (`accepted`), what cannot be said, what
// failed, and then history. `accepted` ranks with `queued` for the same reason it displays as one: it is
// not evidence of a child at work.
function agentStateRank(state) {
  return ({running:0,queued:1,placing:1,accepted:1,unknown:2,not_started:2,failed:3})[state] ?? 4;
}
function agentLatestTasks(tasks) {
  const sessions=new Map();
  for(const task of tasks || []) {
    if(!task)continue;
    const key=(task.execution_node || 'local')+':'+(task.session_id || task.subagent_id);
    const old=sessions.get(key);
    if(!old || (Number(task.created_at) || 0)>=(Number(old.created_at) || 0))sessions.set(key,task);
  }
  return [...sessions.values()];
}
function agentTaskTitle(task) {
  const text=String(task.title || task.prompt || '').replace(/\s+/g,' ').trim();
  return text ? (text.length>90 ? text.slice(0,87)+'…' : text) : 'Untitled task';
}
function agentElapsed(ms) {
  const seconds=Math.max(0,Math.floor(ms/1000));
  return Math.floor(seconds/60)+':'+String(seconds%60).padStart(2,'0');
}
// How long a child has been running, in the short form a card's first statistic uses (`✺10s`).
// Under a minute there is no minute to show, and `0:10` reads as a duration rather than as "ten
// seconds in"; past that this is the one duration formatter the window already has, not a second one.
function agentAge(ms) {
  const seconds=Math.max(0,Math.floor(ms/1000));
  return seconds<60 ? seconds+'s' : agentElapsed(ms);
}
// A session pane owns its draft and scroll position, never the execution.
//
// The chat inside it is the shared <wa-chat-shell>: the same transcript region, composer, attachment
// strip, model strip, send button and notification sound as the main conversation. What this element
// adds is what belongs to a *child*: its own header (close it, promote it), the live readout of the
// task it is following, and the two child-only actions (Steer, Cancel task) - all of which talk to
// the app through the same `agent-action` event as before.
//
// The transcript is drawn by app.js's own renderer (`paintChildTranscript`), not here: this element
// owns the container, and the window owns what a ledger row looks like. A second renderer in this
// file is what grew the pane an `Earlier messages` control and a `Load original message 3` button
// that the chat it is a view of never had.
class WaAgentSession extends HTMLElement {
  connectedCallback() {
    if (this.shell) { this.startClock(); return; }
    // The header holds the two controls that act on the *panel*: an x closes it, a squared button
    // promotes this conversation into its own window. The topbar's controls - engine, shell,
    // orchestrator window, collapse-to-avatar - belong to the window, not to a conversation inside it.
    // The header is the task name and the pane's two controls. The old meta line (profile · model ·
    // reasoning · node · state) is gone: the task title is free to use the whole width, and the model
    // reads at the pane's bottom-right, where every chat keeps its one model label.
    this.innerHTML = '<header class="agent-pane-head"><strong></strong>'
      + '<button type="button" class="icon-btn" data-action="expand" title="Open this conversation in its own window" aria-label="Open in its own window">'
      + '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 5h14v14H5z" stroke="currentColor" stroke-width="2" stroke-linejoin="round"/></svg></button>'
      + '<button type="button" class="icon-btn" data-action="collapse" title="Close this panel" aria-label="Close this panel">'
      + '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M18 6L6 18" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"/></svg></button>'
      + '</header>';
    this.shell = document.createElement("wa-chat-shell");
    this.shell.setAttribute("placeholder", "Talk to this agent…");
    this.shell.setAttribute("label", "Message this agent");
    // No child-only per-message buttons. The shared Send/Stop is the sole action.
    const actions = document.createElement("wa-chat-actions");
    actions.setAttribute("data-slot", "footer-right");
    this.shell.append(actions);
    this.append(this.shell);
    this.form = this.shell.form;
    this.input = this.shell.input;
    this.transcript = this.shell.content;
    this.transcript.classList.add("agent-transcript"); // Identity only, not a second stylesheet.
    this.notice = this.shell.warning;
    this.startClock();
    // The shell owns Send/Stop and intake; this host only addresses child transport.
    this.shell.addEventListener("chat-send", event => event.detail.busy ? this.emit('cancel') : this.sendDraft());
    this.shell.addEventListener("chat-files", (event) => this.collectFiles(event.detail.files));
    // Future declared actions still use the shell's factory; none are offered now.
    actions.addEventListener("chat-action", (event) => {
      if (event.detail.action === "steer") this.sendDraft("steer");
      else this.emit(event.detail.action);
    });
    // The panel's header is the pane's own two controls (close, expand), not the row's.
    this.querySelectorAll('.agent-pane-head [data-action]').forEach(button =>
      button.addEventListener('click', () => this.emit(button.dataset.action)));
  }
  // The same text reuses the same idempotency key, so a retry after a lost answer cannot arrive twice.
  sendDraft(action = 'message') {
    if(this._task?.profile==='orchestration-worker' && (!this._task.settled || this._task.state==='unknown')) {
      this.notice.setNotice('submission','This worker is completing its task. Followups wait for its report; your draft is kept.');
      return;
    }
    const text = this.input.value.trim();
    if (!text && this.shell.attachments.length === 0) return;
    const pictures = this.shell.attachments.filter(file => file.kind === 'image');
    // A picture has no structured part on the child route; refusing it here is visible, dropping it
    // silently is how a reader sends a screenshot nobody ever sees.
    if (pictures.length) {
      this.notice.setNotice('submission',pictures.length + ' picture(s) cannot ride into a delegated message yet; nothing was sent.');
      return;
    }
    const body = this.shell.composedText(text);
    if (!this.submission || this.submission.text !== body) this.submission = { text: body, key: crypto.randomUUID() };
    this.emit(action, this.submission);
  }
  // Text attachments ride into the delegated message for the same reason they ride into a run (§11):
  // they are inlined, and the shell is where that one rule lives.
  async collectFiles(files) {
    const receipt = await this.shell.addFiles(files);
    const parts = [];
    // Successful intake is already visible in the shared attachment cards.
    if (receipt.refused > 0) parts.push(receipt.refused + ' image(s) skipped - only png, jpeg, webp and gif are accepted');
    if (receipt.stale.length) parts.push('the draft was sent while ' + receipt.stale[0] + ' was reading - it was not attached');
    if (parts.length) this.notice.setNotice('attachments',parts.join('; '));
  }
  // What a host clears when it has accepted the draft. One call, because the draft is not just text.
  clearDraft() {
    this.input.value = '';
    this.submission = null;
    this.shell.autosize();
    this.shell.clearAttachments();
  }
  // A pane that is already its own window has nothing to promote to.
  set promoted(value) {
    this._promoted = value === true;
    this.connectedCallback();
    const expand = this.querySelector('[data-action="expand"]');
    if (expand) expand.hidden = this._promoted;
  }
  get promoted() { return this._promoted === true; }
  startClock() { if(!this.clock)this.clock=setInterval(()=>{if(this._task?.settled){clearInterval(this.clock);this.clock=null;}else this.updateClock();},1000); }
  disconnectedCallback() { clearInterval(this.clock);this.clock=null; }
  updateClock() {
    if(!this._task || document.hidden)return;
    // Reuse the pane's existing clock, but all painting belongs to the shared renderer.
    this.dispatchEvent(new CustomEvent('chat-render-tick',{bubbles:true,detail:{pane:this}}));
  }
  get statusLine() {return this.transcript?.querySelector('.chat-content-run-status:not(.finished)') || Array.from(this.transcript?.querySelectorAll('.chat-content-run-status.finished')||[]).at(-1);}
  emit(action,detail={}) { this.dispatchEvent(new CustomEvent('agent-action',{bubbles:true,detail:{action,pane:this,...detail}})); }
  set task(value) {
    this.connectedCallback();
    const previous=this._task;
    this._task=value;
    this.querySelector('strong').textContent=agentTaskTitle(value);
    // WHAT: the shared shell's model readout shows this child's model, at the pane's bottom-right.
    // WHY: the header no longer carries profile/model/reasoning/node/state, so the model's one home
    // is the composer row's far edge - the same place the main chat shows its model. Nothing else
    // from the old meta line belongs here.
    var childModel=value.model || 'model unknown';
    this.shell.modelEl.hidden=false;
    if(this.shell.modelEl.textContent!==childModel)this.shell.modelEl.textContent=childModel;
    this.shell.modelEl.title='Model this child runs with: '+childModel;
    // The rest of the shared strip is the picker built from facts, because a child runs with the
    // model it was delegated rather than one this panel can choose.
    if(!this.shell.modelChip)this.shell.setModelPicker([{label:'model',value:value.model || 'model unknown'},
      {label:'reasoning',value:value.reasoning || 'reasoning unknown'}],value.context_readout || '▤ ??%/?M');
    this.shell.busy=!value.settled && /^(running|accepted|queued|placing)$/.test(value.state);
    this.shell.enterLocked=this.shell.busy;
    // Live preview is transported to the shared transcript, never rendered as raw extra text.
    // A child that has just finished is the one thing worth hearing while the reader is looking at
    // something else. The shell owns the sound; this is the pane's only call into it.
    if(previous && !previous.settled && value.settled)this.shell.notify();
    this.updateClock();
  }
  get task() { return this._task; }
}
customElements.define('wa-agent-session',WaAgentSession);

// ONE node, drawn once.
//
// The orchestrator's `Nodes` topic and the engine menu's node list are two lists of the same machines,
// and a second drawing of them is how the two could disagree about a name or a number. `<wa-node>` is
// that drawing and it is exactly TWO lines, in this order: the node's name, then what the node last
// measured about itself (`◈ 52%·▤ 29%/12GB·▧ 87%/96GB`). Nothing else - a caller adds whatever
// furniture its own list needs (the engine row's dot, kind, capabilities and buttons) as siblings, so
// the two lines a reader compares across the two lists are the same two lines.
function formatResourceBytes(bytes) {
  const value = Number(bytes);
  if (!Number.isFinite(value) || value <= 0) return "?";
  const units = ["B", "KB", "MB", "GB", "TB", "PB"];
  const power = Math.min(Math.floor(Math.log(value) / Math.log(1024)), units.length - 1);
  const amount = value / Math.pow(1024, power);
  return `${amount >= 10 || power === 0 ? amount.toFixed(0) : amount.toFixed(1)}${units[power]}`;
}

function resourcePercent(value) {
  const number = Number(value);
  return Number.isFinite(number) ? `${Math.round(number)}%` : "?";
}

// ONE GLYPH PER STATISTIC, and a glyph always means the same metric. The three are taken from this
// UI's own vocabulary rather than invented here: `◈` is the dense diamond the run stats use for a
// measured consumption, `▤` is the occupancy box the context footer prints (`▤ 26%/1M`), and `▧`
// is that same box part-filled - a workspace volume holding data. The line is the compact one a reader
// scans down a list, in the same shape every other compact line in this UI uses: the glyph GLUED to its
// value, ONE space between pairs, no separator characters. The words each glyph stands for are in the
// line's tooltip (`nodeStatisticsWords`).
const NODE_CPU_GLYPH = "\u25c8";
const NODE_RAM_GLYPH = "\u25a4";
const NODE_DISK_GLYPH = "\u25a7";

// The three measurements one sample carries, read once so the compact line and its tooltip cannot
// disagree about a number.
function nodeMetrics(resources) {
  const ram = resources.memory || {};
  const disk = resources.disk || {};
  return {
    cpu: resourcePercent(resources.cpu?.used_percent),
    ram: { used: resourcePercent(ram.used_percent), total: formatResourceBytes(ram.total_bytes) },
    disk: { used: resourcePercent(disk.used_percent), total: formatResourceBytes(disk.total_bytes) },
  };
}

// The node's statistics line, in the one place both node lists get it from. `online` is a fact about the
// sample, so a node that is not online says so here instead of printing three unknown numbers.
function nodeStatistics(resources, online) {
  if (!online) return "resources offline";
  if (!resources || typeof resources !== "object") return "resources pending";
  const metrics = nodeMetrics(resources);
  return `${NODE_CPU_GLYPH}${metrics.cpu} ${NODE_RAM_GLYPH}${metrics.ram.used}/${metrics.ram.total}`
    + ` ${NODE_DISK_GLYPH}${metrics.disk.used}/${metrics.disk.total}`;
}

// The same sample spelled out, for the line's tooltip and its `aria-label`: a reader who hovers a
// single-glyph line gets the metric's name and the word the `/` stands for, not a legend about the
// format. A sample that is not there says the same thing in both forms.
function nodeStatisticsWords(resources, online) {
  if (!online) return "resources offline";
  if (!resources || typeof resources !== "object") return "resources pending";
  const metrics = nodeMetrics(resources);
  return `CPU ${metrics.cpu} · RAM ${metrics.ram.used} of ${metrics.ram.total} · DISK ${metrics.disk.used} of ${metrics.disk.total}`;
}

class WaNode extends HTMLElement {
  connectedCallback() { this._build(); }

  _build() {
    if (this._lines) return;
    this._lines = true;
    this.classList.add("node-entry");
    this._name = document.createElement("span");
    this._name.className = "node-name";
    this._stats = document.createElement("span");
    this._stats.className = "node-resources";
    // No legend here: the title is the node's OWN sample, spelled out, and it is set per render.
    this.append(this._name, this._stats);
    if (this._node) this._render();
  }

  set node(value) { this._node = value || null; this._build(); this._render(); }
  get node() { return this._node; }

  _render() {
    const node = this._node || {};
    this._name.textContent = node.name || "node unknown";
    const stats = nodeStatistics(node.resources, node.online);
    this._stats.textContent = stats;
    // The line is one line by contract, so a narrow host ellipsises it. The compact line is unreadable
    // on its own - three glyphs and three numbers - so the words it stands for (`CPU 52% · RAM 29% of
    // 12GB · DISK 87% of 96GB`) are the tooltip and the accessible name of the same element. Those words
    // are the spelled form and keep the `·` separator: this line is `◈52% ▤29%/12GB ▧87%/96GB`.
    const words = nodeStatisticsWords(node.resources, node.online);
    this._stats.title = words;
    this._stats.setAttribute("aria-label", words);
  }
}
customElements.define("wa-node", WaNode);

// The one way a node entry is constructed. The engine menu's row (app.js's `nodeRow`) and the
// orchestrator's `Nodes` topic both ask for it, so there is one drawing path used twice: a change to
// `<wa-node>` shows up in both lists, and neither list can grow its own idea of the two lines.
function nodeElement(node) {
  const entry = document.createElement("wa-node");
  entry.node = node || null;
  return entry;
}

// <wa-orchestrator-topic> — one topic of the orchestrator's left bar, and the SAME topic the transcript
// draws: `topicParts` gives it the `topic` class, the `trace-head` button with `aria-expanded`, the glyph,
// the label, the chevron and a body that stays hidden until it is opened. The bar used to build its topics
// out of <details>/<summary>, which is a second header with its own disclosure rules and its own look - a
// topic that is not a topic reads as a different kind of thing (see the note above `topicParts`).
class WaOrchestratorTopic extends HTMLElement {
  static get observedAttributes() { return ["open"]; }

  connectedCallback() { this._build(); }

  _build() {
    if (this._header) return;
    const parts = topicParts(this, {
      className: this.getAttribute("topic-class") || "sidebar-topic",
      glyph: this.getAttribute("glyph") || "",
      noGlyph: this.hasAttribute("no-glyph"),
      label: this.getAttribute("label") || "",
      bodyClass: "sidebar-topic-body",
    });
    this._header = parts.header;
    this._glyph = parts.glyph;
    this._label = parts.label;
    this._meta = parts.meta;
    this._chevron = parts.chevron;
    this._body = parts.body;
    this.append(this._header, this._body);
    if (this._node) this._adoptNode();
    this._sync();
  }

  // A node entry's header carries the shared <wa-node> in place of a label, because a node is two lines
  // (its name, then its statistics) and both of them belong on the line a reader sees without opening it.
  _adoptNode() {
    const entry = nodeElement(this._node);
    this._label.remove();
    this._meta.remove();
    this._header.insertBefore(entry, this._chevron);
    this._nodeEntry = entry;
  }

  set node(value) {
    this._node = value || null;
    if (!this._header) return;
    if (this._nodeEntry) this._nodeEntry.node = this._node;
    else if (this._node) this._adoptNode();
  }
  get node() { return this._node; }

  get header() { this._build(); return this._header; }
  get body() { this._build(); return this._body; }

  get open() { return this.hasAttribute("open"); }
  set open(value) {
    if (value) this.setAttribute("open", "");
    else this.removeAttribute("open");
  }

  attributeChangedCallback() { if (this._header) this._sync(); }

  _sync() {
    this._body.hidden = !this.open;
    this._header.setAttribute("aria-expanded", String(this.open));
    topicChevron(this._chevron, this.open);
  }

  toggle() { this.open = !this.open; }
}
customElements.define("wa-orchestrator-topic", WaOrchestratorTopic);

// The header's one number: the active-card count as a glyph and the count.
//
// The glyph is the live list's own "active: a live child with a session" glyph, so the header counts the
// same thing the live list's `active` pair counts. The words live in `title` and `aria-label` because a
// sentence here is what the header used to be - and it is what pushed the row's controls off the line.
const ORCHESTRATOR_ACTIVE_GLYPH = "\u273a";

class WaOrchestrator extends HTMLElement {
  connectedCallback() {
    if(this.sidebar)return;
    // The header is the window's name and one number. It used to carry a sentence about closing the
    // window and two buttons (Refresh, Back to main chat); the count is the only thing the header has to
    // say, so the sentence is gone and so are the buttons and the routes that existed only for them.
    this.innerHTML='<header class="orchestrator-head"><strong>Orchestrator</strong><span class="orchestrator-count"></span><span class="orchestrator-status" role="status"></span></header><div class="orchestrator-body"><aside class="orchestrator-sidebar"></aside><main class="orchestrator-canvas"><p class="orchestrator-empty">Select a live child to follow its conversation. History remains in Engine → Sessions.</p></main></div>';
    // The bar is its topics and nothing else. It used to end in a second, flat list of the same
    // children - one card per spawned child (lane, child count, worktree path, mission, model, the
    // merged/retired/clean/main-only rows) - and the `Live Subagents` topic above already answers
    // "what is spawned, where, and how it is doing". The operator controls the children from that
    // topic, so the duplicate list and its `<nav aria-label="Agents">` are gone; the topics are the
    // bar's children now, in the order they are built (machines, then what runs on them).
    this.sidebar=this.querySelector('.orchestrator-sidebar'); this.canvas=this.querySelector('main'); this.panes=new Map(); this.drafts=new Map();
    // Promoted conversations: each is a <wa-window> reading the same task as the pane it came from.
    this.windows=new Map();
    // The left bar is the machines first, then what runs on them: a reader asks where a child could run
    // before it asks what is running. Both topics are the house topic, and the live list follows the
    // nodes because it is the answer to "what is running" - a child with no placement record appears only
    // there (see the note the host writes into it, and app.js's liveChildRows).
    this.nodesTopic=this.sidebarTopic({label:'Nodes',glyph:'\u25a4',className:'nodes-topic'});
    // The topic is the machine list and nothing else: the global placement block that used to sit above
    // it (its explanation, the `Use ordered placement` switch, the duplicated `.placement-nodes` row
    // list and its `Save placement` button) is removed, because each machine's own topic states that
    // machine's configuration and now saves it itself (see `nodeConfigElement` and `limitInput`).
    this.nodesTopic.body.append(this.nodeListElement());
    this.liveTopic=this.sidebarTopic({label:'Live Subagents',glyph:ORCHESTRATOR_ACTIVE_GLYPH,className:'live-children',open:true});
    this.liveTopic.body.append(...this.liveElements());
    this.querySelectorAll('[data-action]').forEach(button=>button.addEventListener('click',()=>{
      this.dispatchEvent(new CustomEvent('orchestrator-action',{bubbles:true,detail:{action:button.dataset.action}}));
    }));
    this.addEventListener('agent-action',event=>{
      const {action,pane}=event.detail;
      if(action==='collapse')this.unpin(pane.dataset.key,pane);
      if(action==='expand')this.promote(pane);
    });
  }
  set message(text) { this.connectedCallback(); this.querySelector('.orchestrator-status').textContent=text; }
  // The header's number: icon and count only. Both `title` and `aria-label` say what the number counts,
  // because a title alone is invisible to the keyboard and to a screen reader.
  set activeCount(value) {
    this.connectedCallback();
    const count=Number.isFinite(value)?Math.max(0,Math.trunc(value)):0;
    const element=this.querySelector('.orchestrator-count');
    // Glyph GLUED to the number: `✺0` is one token, the same shape as every other compact count line
    // here. The words that say what the number counts are `title`/`aria-label`, below.
    element.textContent=ORCHESTRATOR_ACTIVE_GLYPH+count;
    const words=count+' active card'+(count===1?'':'s');
    element.title=words;
    element.setAttribute('aria-label',words);
  }
  // One left-bar topic, built before the agent list so the bar reads top to bottom as machines, then
  // children, then the dispatch cards.
  sidebarTopic(options) {
    const topic=document.createElement('wa-orchestrator-topic');
    topic.setAttribute('topic-class',options.className);
    topic.setAttribute('label',options.label);
    topic.setAttribute('glyph',options.glyph);
    if(options.open)topic.setAttribute('open','');
    this.sidebar.append(topic);
    return topic;
  }
  // The live topic's three elements, with the classes they already had: the host writes the node's count
  // line, the cards and its note into exactly these, so the topic's box changed and its contract did not.
  liveElements() {
    const counts=document.createElement('p');
    counts.className='live-children-counts'; counts.setAttribute('role','status');
    const list=document.createElement('div'); list.className='live-children-list';
    const foot=document.createElement('p'); foot.className='live-children-foot';
    return [counts,list,foot];
  }
  nodeListElement() {
    const list=document.createElement('div'); list.className='node-list';
    return list;
  }
  // Every online node, one entry each, drawn from the SAME sample the engine menu's node list draws (the
  // host pushes `nodeList` here when it repaints that list, so there is one read and no second poller).
  // Each entry is itself a topic; opening it states that machine's own configuration, because the
  // two-line header carries only the name and the statistics.
  set nodes(value) {
    this.connectedCallback();
    // A repaint must not discard what the reader has typed into a limit: the limits are kept on the panel
    // (not read back from the DOM at save time) for exactly this rebuild.
    this._capturePlacement();
    this.nodeRows=Array.isArray(value)?value:[];
    const list=this.querySelector('.node-list');
    const known=this.nodeRows.filter(node=>node);
    const usable=known.filter(node=>node.online===true);
    // WHY TWO SENTENCES: an empty list has two different causes and the reader can only fix one of them.
    // `No node reported itself online.` was printed for both, so a fleet whose machines were all offline was
    // told no machine exists, and a topic that had not been given the list yet said the same thing. The
    // topic now says which of the two it knows, and the offline case says how many machines it does know.
    if(!usable.length) {
      const empty=document.createElement('p'); empty.className='node-list-empty';
      empty.dataset.empty=known.length?'none-online':'none-known';
      empty.textContent=known.length
        ? `${known.length} node${known.length===1?'':'s'} known, none online.`
        : 'No nodes are known.';
      list.replaceChildren(empty);
      this._applyPlacement();
      return;
    }
    list.replaceChildren(...usable.map(node=>this.nodeEntry(node)));
    this._applyPlacement();
  }
  get nodes() { return this.nodeRows || []; }
  // A node entry's header is the shared <wa-node> (the name, then the statistics) and it takes the whole
  // header: `no-glyph` is the supported "this topic has no glyph" shape, because a glyph in front of a
  // node's name would be an empty column between the chevron and the name.
  nodeEntry(node) {
    const topic=document.createElement('wa-orchestrator-topic');
    topic.setAttribute('topic-class','node-topic');
    topic.setAttribute('no-glyph','');
    topic.dataset.placementNode=this.placementId(node);
    topic.node=node;
    // The record rows that used to sit here (kind, the capabilities it advertised, reachability) are
    // gone: they answered a question opening a node is not about, and the statistics line already says
    // whether the machine is online. What opening a node states is that machine's configuration.
    // The desktop this window runs on is not a machine a child can be placed on, so it gets no limits.
    if(node.kind!=='client')topic.body.append(this.nodeConfigElement(node));
    return topic;
  }
  // How the placement policy names a machine: `local` for the node this window's host runs on, otherwise
  // the node id - the same two spellings `fleet.policy.nodes` uses, so a limit edited here is the limit
  // the dispatcher reads back.
  placementId(node) { return node.local_node ? 'local' : (node.node_id || node.id); }
  // ONE machine's configuration, drawn as an inner topic of that machine's topic: the house topic
  // component (`wa-orchestrator-topic`), so it opens and reads like every other topic in this bar rather
  // than as loose rows. Its body is two compact rows - the limit, then the place in the fill order - with
  // each label on the left and its control on the far right.
  nodeConfigElement(node) {
    const block=document.createElement('wa-orchestrator-topic');
    block.setAttribute('topic-class','node-config');
    block.setAttribute('label','Configuration');
    block.setAttribute('no-glyph','');
    // CLOSED to start, and one click away. It used to be created open on the guess that opening a node is
    // asking for its controls; the operator's report is the opposite - an expanded Configuration topic
    // inside every node's topic. A closed topic still opens on its own header (the house component's
    // disclosure), so the two rows are exactly one click from the node, and the node's topic is the only
    // thing this list expands unasked. This is the ONLY per-node inner topic built here: a node's body
    // holds its configuration and nothing else, so no sibling needed the same correction.
    block.body.append(this.nodeLimitRow(node),this.nodePriorityRow());
    return block;
  }
  // Row 1: `max subagents` on the left, the numeric limit pinned to the far right. The input stays inside
  // the row's `<label>` (that is its accessible name) and stays the one `.placement-node input`, so
  // `policy` reads it and the host's `save-placement` handler saves it without knowing where it was edited.
  nodeLimitRow(node) {
    const row=document.createElement('div'); row.className='placement-node node-config-row';
    row.dataset.node=this.placementId(node);
    const label=document.createElement('label'); label.textContent='max subagents';
    label.append(this.limitInput(this.placementId(node),(node.name || 'this node')+' max subagents'));
    row.append(label);
    return row;
  }
  // Row 2: `priority 2/3` on the left, the two arrows pinned to the far right. The arrows are the same
  // two buttons (same titles, same `_movePlacement` call) and they move the node topic they now sit inside.
  nodePriorityRow() {
    const row=document.createElement('div'); row.className='node-config-row node-priority-row';
    const position=document.createElement('span'); position.className='node-priority';
    row.append(position,...this.moveButtons(row));
    return row;
  }
  // The one numeric limit input, drawn in the only place a limit is edited now: the machine's own topic.
  // It saves itself - there is no global Save button any more - on `change`, debounced, through the same
  // `save-placement` action the host already handles (ui/app.js), so the payload sent is the one this
  // panel has always sent.
  limitInput(node,aria) {
    const input=document.createElement('input');input.type='number';input.min='0';input.max='128';input.step='1';
    input.value=String(this.placementLimits?.get(node) ?? 0);
    input.setAttribute('aria-label',aria);
    input.onchange=()=>{ this._capturePlacement(); this._requestPlacementSave(400); };
    return input;
  }
  // The two fill-order arrows, bound to the row they belong to: `_movePlacement` finds the unit to move
  // from that row, so the buttons need not know whether the unit is a topic or a row.
  moveButtons(row) {
    const up=document.createElement('button');up.type='button';up.textContent='↑';up.title='Higher priority';
    const down=document.createElement('button');down.type='button';down.textContent='↓';down.title='Lower priority';
    up.onclick=()=>this._movePlacement(row,-1);
    down.onclick=()=>this._movePlacement(row,1);
    return [up,down];
  }
  // The per-node controls save themselves. The global `Save placement` button is gone, so a limit edit
  // (debounced by 400ms) or an arrow click dispatches the SAME `save-placement` action the host already
  // handles in ui/app.js, which reads `policy` off this panel and sends it unchanged.
  //
  // `enabled` - the ordered-placement flag the removed checkbox used to set - is NOT silently switched
  // off: an edit here IS the operator using ordered placement, so the flag is set true the first time a
  // limit or the order is edited and the saved policy says so. Nothing sets it back to false; a policy
  // saved as disabled stays disabled (and is applied as saved in `configure`) until the operator edits a
  // machine.
  _requestPlacementSave(delay=0) {
    this.placementEnabled=true;
    clearTimeout(this._placementSaveTimer);
    const dispatch=()=>this.dispatchEvent(new CustomEvent('orchestrator-action',{bubbles:true,detail:{action:'save-placement'}}));
    if(delay>0)this._placementSaveTimer=setTimeout(dispatch,delay);
    else dispatch();
  }
  // The reader's edits so far, so a repaint of the list does not discard them.
  _capturePlacement() {
    if(!this.placementLimits)return;
    for(const row of this.querySelectorAll('.placement-node')) {
      if(row.dataset.node)this.placementLimits.set(row.dataset.node,Number(row.querySelector('input')?.value) || 0);
    }
  }
  // The saved policy applied to the list the reader is looking at. Either side can arrive first - the host
  // pushes the node list from the engine read and the fleet from the dispatch read - so both call this.
  _applyPlacement() {
    const list=this.querySelector('.node-list');
    const topics=[...list.querySelectorAll(':scope > wa-orchestrator-topic')];
    for(const topic of topics) {
      const input=topic.querySelector('.placement-node input');
      const id=topic.dataset.placementNode;
      if(input&&this.placementLimits?.has(id))input.value=String(this.placementLimits.get(id));
    }
    // The list order IS the fill order: the saved policy's order first, then anything the policy has never
    // seen, so the numbers and the arrows agree with what the next save sends.
    if(this.placementOrder) {
      const rank=id=>{const index=this.placementOrder.indexOf(id);return index<0?this.placementOrder.length:index;};
      topics.map((topic,index)=>({topic,index}))
        .sort((a,b)=>rank(a.topic.dataset.placementNode)-rank(b.topic.dataset.placementNode)||a.index-b.index)
        .forEach(({topic})=>list.append(topic));
    }
    this.refreshNodePriority();
  }
  // Where each machine sits in the fill order, stated where its limit is edited. The numbers count the
  // list the reader sees; a machine the list does not show keeps the place it had in `placementOrder`
  // and has no number, because it is not in this list to compare against.
  refreshNodePriority() {
    const topics=[...this.querySelectorAll('.node-list > wa-orchestrator-topic')];
    topics.forEach((topic,index)=>{
      const position=topic.querySelector('.node-priority');
      // `priority 2/3`: one slash, no spaces, because the row shares its line with the two arrows and the
      // long spelling pushed them off it.
      if(position)position.textContent=`priority ${index+1}/${topics.length}`;
    });
    // What the reader arranged is what gets saved, so the saved order is read back off the list. A machine
    // the list does not show (offline, or a fleet read that arrived before the node list) keeps the place
    // it had: it is carried over from `placementOrder`, which is all that is left of it now that the
    // duplicated rows under the old placement block are gone. An empty list keeps the order it had: a
    // repaint that happens to show no machine yet must not drop every limit.
    const listed=topics.map(topic=>topic.dataset.placementNode).filter(Boolean);
    const order=[...listed,...(this.placementOrder || []).filter(id=>id&&!listed.includes(id))];
    if(order.length)this.placementOrder=order;
  }
  // The arrows move one machine one place up or down, and that is the whole edit: the unit they arrange is
  // the machine's own topic, because the node's configuration topic sits inside it.
  _movePlacement(row,delta) {
    // The arrows of a node's configuration sit inside that configuration's own topic; the unit they
    // arrange is the NODE topic around it, so the `.node-topic` is asked for first.
    const unit=row.closest('.node-topic') || row.closest('wa-orchestrator-topic') || row;
    const parent=unit.parentElement;
    if(!parent)return;
    const units=[...parent.children].filter(child=>child.localName===unit.localName);
    const target=units.indexOf(unit)+delta;
    if(target<0||target>=units.length)return;
    if(delta<0)parent.insertBefore(unit,units[target]);
    else parent.insertBefore(units[target],unit);
    this._capturePlacement();
    // The move IS the new order: read it off the list before applying anything back to it, or the
    // saved order would sort the topic the reader just moved straight back where it came from.
    this.refreshNodePriority();
    this._applyPlacement();
    // The move is the edit: there is no Save button to press afterwards.
    this._requestPlacementSave();
  }
  // Every child the node reports as not settled, from either source, with the machine it runs on.
  //
  // `payload` is {rows, counts, note} from the host. Each row is drawn as exactly THREE lines, and
  // that is a layout promise rather than a coincidence:
  //
  //   1. `<state> <node>` - what it is doing, and on which machine (the node's name, never a bare id)
  //   2. `<resumed task>` - what it was asked to do, ellipsised when it does not fit
  //   3. the run's stats, from the host's one stats line (`✺10s ◈~62.6k 👣24 ⚒38 ◷2:18`)
  //
  // A card's height must not change as runs start and finish, so lines 2 and 3 are ALWAYS there:
  // an absent task and an absent statistic reserve their line instead of collapsing it. The session
  // id, the recorded detail and (for a ledger-only row) the fact that there is no dispatch record
  // are the handle and the provenance, not a line: they travel in the card's `title` and in its
  // `aria-label`, where a reader still gets them and where a screen reader reads them out. A row
  // that came from a dispatch record is clickable, because that is a child this node can steer and
  // cancel; a row that came from the ledger alone is not, and says so, rather than offering a
  // control that would fail.
  set live(payload) {
    this.connectedCallback();
    const rows=payload?.rows || [], counts=payload?.counts || null, note=payload?.note || '';
    this.liveRows=rows;
    this.liveHeader(counts);
    this.querySelector('.live-children-foot').textContent=note;
    const list=this.querySelector('.live-children-list');
    if(!rows.length) {
      // An empty list is already visible as an empty list: the sentence that said so is gone, and so is
      // the element that existed only to render it.
      list.replaceChildren();
      return;
    }
    list.replaceChildren(...rows.map(row=>{
      const element=document.createElement(row.task ? 'button' : 'div');
      if(row.task) element.type='button';
      element.className='live-child';
      element.dataset.state=row.state || 'unknown';
      element.dataset.session=row.session_id || '';
      element.dataset.node=row.node || '';
      element.dataset.source=row.source || '';
      if(row.subagent_id)element.dataset.subagent=row.subagent_id;
      const head=document.createElement('span');head.className='live-child-head';
      const state=document.createElement('span');state.className='live-child-state';state.textContent=row.state || 'unknown';
      const node=document.createElement('span');node.className='live-child-node';
      node.textContent=row.node_name || row.node || 'node unknown';
      node.title=(row.node_peer ? 'peer' : 'local')+' · '+row.node_source;
      head.append(state,node);
      // Line 2. A row with no task still owns the line, so a card does not change height between a
      // child that has a resumed task and one that does not.
      const mission=document.createElement('span');mission.className='live-child-title';
      mission.textContent=row.title || '\u00a0';
      mission.title=row.title || 'no resumed task recorded';
      // Line 3, from the host's one stats line: absent statistics are already omitted there, so an
      // empty string only means "nothing measured yet" - which still reserves the line.
      const stats=document.createElement('span');stats.className='live-child-stats';
      stats.textContent=row.stats || '\u00a0';
      stats.title=row.stats || 'no run statistics measured for this child yet';
      element.append(head,mission,stats);
      element.title=[row.session_id,row.detail].filter(Boolean).join(' · ');
      element.setAttribute('aria-label',[mission.title,state.textContent+' on '+node.textContent,
        row.stats || 'no run statistics measured',row.session_id || 'no session id',row.detail]
        .filter(Boolean).join(' · '));
      if(row.task) element.addEventListener('click',()=>this.pin(row.task));
      return element;
    }));
  }
  // The header line: the node's name, then one icon+count pair per count.
  //
  // The words for each pair are the host's (`pair.title`) and are applied to BOTH `title` and
  // `aria-label`: a title alone is invisible to the keyboard and to a screen reader, and the same
  // words in both is the only way both readers are told the same thing.
  liveHeader(counts) {
    const line=this.querySelector('.live-children-counts');
    if(!counts || typeof counts!=='object') { line.textContent=String(counts || ''); return; }
    // The name shrinks; the counts never do. A node name that does not fit is ellipsised so the
    // three numbers stay on the one line whose whole job is stating the node's state.
    const name=document.createElement('span');
    name.className='live-children-name';
    name.textContent=counts.name || 'this node';
    const parts=[name];
    for(const pair of counts.pairs || []) {
      const span=document.createElement('span');span.className='live-children-count';
      span.dataset.count=pair.key;
      // Glyph and number only, GLUED (`◷0`). The words live in `title` and `aria-label`: spelled out
      // inline they pushed the line past the panel and wrapped it, which hid the numbers the line exists
      // for. The ONE space before the pair is part of the text and is rendered because the pair is
      // `white-space:pre` (a leading space in a `nowrap` box is collapsed away); a `·` between the pairs
      // was a second separator for a line that already has its spaces.
      span.textContent=' '+pair.glyph+pair.count;
      if(pair.title) { span.title=pair.title;span.setAttribute('aria-label',pair.title); }
      parts.push(span);
    }
    // The absence of a count is still said, in the same shape and for the same reason: one space, not
    // a separator, and its own element so it can keep that space.
    if(counts.missing) {
      const span=document.createElement('span');span.className='live-children-missing';
      span.textContent=' '+counts.missing;
      parts.push(span);
    }
    line.replaceChildren(...parts);
  }
  // The window's agents, as the host hands them over.
  //
  // This setter used to draw the bar's second list: one card per spawned child, grouped by the
  // checkout it was given, each card carrying the lane key, the child count, the worktree path, the
  // mission, `model · reasoning` and a merged/retired/clean/main-only checklist for that checkout.
  // That duplicated the `Live Subagents` topic the operator already uses to see and control the
  // children, so the cards are gone. What remains is the part the panel still owes its panes: the
  // current task object behind each open conversation, which is what keeps a pinned pane reading the
  // newest run of its session.
  set data(tasks) {
    this.connectedCallback();
    // Follow-up tasks share a session: one conversation, newest run.
    this.tasks=agentLatestTasks(tasks);
    // Only positive active states count as active; history stays history.
    this.activeTasks=this.tasks.filter(task=>agentTaskActive(task));
    for(const task of this.tasks) {
      for(const pane of this.panes.values()) {
        if(pane.task.session_id && pane.task.session_id===task.session_id && pane.task.execution_node===task.execution_node) pane.task=task;
        else if(pane.task.subagent_id===task.subagent_id)pane.task=task;
      }
    }
  }
  // A pane must say which machine it is reading, by name. The task travels unchanged apart from that
  // one display field, so nothing downstream (steer, cancel, the model strip) sees a different task.
  named(task) {
    if(!task || !this.nodeNames) return task;
    const name=this.nodeNames.get(task.execution_node || 'local');
    return name ? {...task,node_name:name} : task;
  }
  pin(task) {
    task=this.named(task);
    const existing=[...this.panes.values()].find(pane=>pane.task.subagent_id===task.subagent_id ||
      (task.session_id && pane.task.session_id===task.session_id && pane.task.execution_node===task.execution_node));
    if(existing) { existing.input.focus(); return existing; }
    const pane=document.createElement('wa-agent-session');
    const key=task.subagent_id; pane.dataset.key=key; pane.task=task;
    pane.input.value=this.drafts.get(key) || '';
    this.panes.set(key,pane); this.canvas.append(pane); this.layout();
    this.dispatchEvent(new CustomEvent('orchestrator-action',{bubbles:true,detail:{action:'layout'}}));
    return pane;
  }
  // Every conversation this workspace is following: the tiled panes and the promoted windows. A host
  // refreshes through here, so a promoted window is a reader of the same task rather than a snapshot
  // of what it looked like when it was opened.
  allPanes() { return [...this.panes.values(),...[...this.windows.values()].map(entry=>entry.pane)]; }
  // Expand promotes a conversation into its own <wa-window>: a frame the reader can move, resize and
  // close, with the same task and its own chat shell inside. The workspace pane stays where it was,
  // and says what happened, because nothing moves out from under the pointer unannounced (DESIGN.md §3).
  promote(pane) {
    const key=pane.dataset.key;
    const existing=this.windows.get(key);
    if(existing) { existing.window.open=true; return existing.pane; }
    const frame=document.createElement('wa-window');
    frame.setAttribute('name','agent-'+key);
    document.body.append(frame);
    const promoted=document.createElement('wa-agent-session');
    promoted.dataset.key=key;
    promoted.promoted=true;
    frame.append(promoted);
    if(pane.task)promoted.task=this.named(pane.task);
    frame.title=agentTaskTitle(pane.task);
    frame.open=true;
    frame.addEventListener('close',()=>{
      this.windows.delete(key);
      this.dispatchEvent(new CustomEvent('orchestrator-action',{bubbles:true,detail:{action:'layout'}}));
    });
    this.windows.set(key,{window:frame,pane:promoted});
    if(pane.notice)pane.notice.setNotice('panel','Open in its own window.');
    // The host refreshes panes when the layout changes, which is how the promoted frame gets the
    // conversation without this component ever fetching anything itself.
    this.dispatchEvent(new CustomEvent('orchestrator-action',{bubbles:true,detail:{action:'layout'}}));
    return promoted;
  }
  unpin(key,pane) {
    // Closing a promoted frame closes the frame - the workspace pane it came from is not the panel
    // the reader clicked the x on.
    const promoted=this.windows.get(key);
    if(promoted && pane===promoted.pane) { promoted.window.close(); return; }
    const tiled=this.panes.get(key);
    if(tiled)this.drafts.set(tiled.task.subagent_id,tiled.input.value);
    tiled?.remove(); this.panes.delete(key); this.layout();
    this.dispatchEvent(new CustomEvent('orchestrator-action',{bubbles:true,detail:{action:'layout'}}));
  }
  layout() {
    this.querySelector('.orchestrator-empty').hidden=this.panes.size>0;
    this.canvas.dataset.count=String(this.panes.size);
  }
  // The saved placement policy, read once. What arrives here is the same payload it always was; what the
  // reader edits has moved (each machine's limit and position are in that machine's own topic now), but
  // `policy` still sends the same shape back: the switch, then one `{node, max_tasks}` per machine in
  // fill order.
  configure(fleet) {
    if(this.configured)return;
    // The saved ordered-placement flag, kept on the panel: the switch that used to show it is gone with
    // the global placement block, so the panel holds the value it must send back (`get policy`).
    this.configured=true; this.placementEnabled=!!fleet.policy?.enabled;
    // The machine a child runs on is a name, not an id: a peer's 32-hex id told a reader nothing.
    // Kept here so a pane that this panel opens can name its node too.
    this.nodeNames=new Map([['local',(fleet.nodes||[]).find(node=>node.local_node)?.name || 'local']]);
    for(const node of fleet.nodes || []) { this.nodeNames.set(node.node_id || node.id,node.name); if(node.id)this.nodeNames.set(node.id,node.name); }
    const selected=fleet.policy?.nodes || [];
    this.placementOrder=[]; this.placementLimits=new Map();
    for(const item of selected) {
      this.placementOrder.push(item.node);
      this.placementLimits.set(item.node,Number(item.max_tasks) || 0);
    }
    for(const node of fleet.nodes || []) {
      const id=node.local_node ? 'local' : node.node_id;
      if(!id || this.placementLimits.has(id))continue;
      this.placementOrder.push(id);
      this.placementLimits.set(id,0);
    }
    this._applyPlacement();
  }
  // The policy the host saves: the flag, then every row in fill order. Rows are read where they are - a
  // machine's own topic, the only place a limit is edited now - and a machine the list does not show
  // follows in the order it was saved with the limit last saved for it, so a machine that is merely
  // offline does not lose its entry when another machine is edited. Same shape and same order as before.
  get policy() {
    const nodes=[...this.querySelectorAll('.node-list .placement-node')]
      .map(row=>({node:row.dataset.node,max_tasks:Number(row.querySelector('input').value)}));
    const listed=new Set(nodes.map(item=>item.node));
    for(const id of this.placementOrder || []) {
      if(!id || listed.has(id))continue;
      listed.add(id);
      nodes.push({node:id,max_tasks:Number(this.placementLimits?.get(id)) || 0});
    }
    return {enabled:this.placementEnabled===true,nodes};
  }
}
customElements.define('wa-orchestrator',WaOrchestrator);

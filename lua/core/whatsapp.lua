-- The one WhatsApp surface on every node: `mcp_whatsapp_<verb>` (2026-11-11, issue #118).
--
-- One family of names, the same on every node, and the account stays where it lives. A call on a node
-- that runs no `wa-whatsapp` component is answered by the node that holds the account - named by the
-- deploy in `WASM_AGENT_WHATSAPP_OWNER`, or found in the fleet by asking which node runs the component
-- - instead of queueing a job nothing on this node can ever settle (#99, `docs/WHATSAPP-CUTOVER.md`).
--
-- What this replaces, and why it is one file: the same questions used to exist under three spellings -
-- `whatsapp_*` (this node's tools), `peer_<node>__whatsapp_*` (the same tools, federated) and
-- `peer_<node>__mcp_whatsapp_native_*_<hash8>` / `mcp_whatsapp_*_<hash8>` (the same questions again,
-- through an MCP connector and its namespace hash). A model asked to "send a nice message to Laura"
-- spent six calls guessing those spellings and then guessed a phone number (session 570a0da0,
-- 11/11). One name, one door, one answer shape.
--
-- The names are exact and stable: no namespace hash, no peer prefix. `mcp_whatsapp_contacts`,
-- `mcp_whatsapp_search`, `mcp_whatsapp_read`, `mcp_whatsapp_reactions`, `mcp_whatsapp_media`,
-- `mcp_whatsapp_download`, `mcp_whatsapp_backfill`, `mcp_whatsapp_send` - eight offered to the model -
-- and `mcp_whatsapp_send_status`, a hidden alias kept only for a script written before a send answered
-- its own outcome (no catalogue offers it, no guidance names it, and `mcp_whatsapp_send({id})` is what
-- it became).
--
-- `send` is one call that ANSWERS (operator decision, 11/11): the message is still a job on the account
-- node's durable queue and still sent by the component, but the tool no longer stops at the job id and
-- leaves the outcome to a second call nobody is sure to make. It waits for that job's terminal state
-- and answers it - `done` with the message id WhatsApp gave it, `failed` with the reason, or `pending`
-- with the id and the call that resumes the wait. The wait is bounded by `wait_s`, by the calling
-- script's own remaining time and by stop/steer, and it takes no lock and no queue lease: it only reads
-- what the queue knows, so the worker on the account node keeps sending while it sleeps. Resuming is a
-- READ (below, `M.effect`), so it joins other calls instead of queueing behind an effect; several jobs
-- can be resumed in one call with `ids` (1..20), and `mcp_whatsapp_send({ids:[...]})` answers one entry
-- per id in the order asked.
--
-- Every one of the eight is answered by the node that holds the account, from any node (operator
-- decision, 11/11: a master uses every tool from wherever it runs). A call on a node that runs no
-- `wa-whatsapp` component is forwarded to the account node through the ordinary `remote_call` path,
-- so the effect happens where the worker is and under the owner's own guards: the `whatsapp.send`
-- policy (rate limit, daily cap, audit) still runs on the node that holds the account, a refusal it
-- makes travels back unchanged with `served_by`, and `send` is queued on the owner's durable queue
-- (never this node's, which has no worker to settle it). A wait after a routed send is a loop of short
-- state reads, never one long call: the owner queues and answers at once and this node asks for the
-- state itself. `download` answers the file path ON the owner node and says so with `served_by` - the
-- path is real there, not here.
--
-- What still refuses is what routing cannot answer, and it names the next step: no node known to hold
-- the account, or an ambiguous fleet (two holders are not resolved by picking the first).
local json = dofile('lua/vendor/json.lua')
local M = {}

-- The component whose queue and index answer these questions (`rust/components/wa-whatsapp`).
M.COMPONENT = 'wa-whatsapp'

-- The bounds the component enforces are the bounds the schema states: a model that reads "at most 50"
-- is told the truth, and a caller that passes more is clamped by the same number in Rust
-- (`wa_whatsapp_index::SEARCH_MAX`, `READ_MAX`, `CONTACTS_MAX`).
local function string_of() return { type = 'string' } end
local function bounded(minimum, maximum) return { type = 'integer', minimum = minimum, maximum = maximum } end

-- One schema is also the allowlist for each queued request. No caller-supplied
-- op can change the door, and new projections travel unchanged to the owner.
local kinds = { 'text', 'image', 'video', 'audio', 'voice', 'document', 'sticker', 'location', 'contact',
  'poll', 'reaction', 'edit', 'delete', 'other' }
local function selection(values, description)
  return { type = 'array', minItems = 1, maxItems = #values, uniqueItems = true,
    items = { type = 'string', enum = values }, description = description }
end
local function time_bound()
  return { anyOf = { { type = 'integer' }, { type = 'string', pattern = '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' } },
    description = 'Inclusive. Epoch seconds or milliseconds, or YYYY-MM-DD at UTC midnight.' }
end
local function list_parameters(verb, maximum)
  local read, search = verb == 'read', verb == 'search'
  local fields = { 'chat', 'name', 'type', 'confidence', 'matched', 'matched_source', 'messages', 'last_at', 'at_local', 'at_iso' }
  local p = {
    limit = bounded(1, maximum),
    cursor = { type = 'string', maxLength = 1024, description = 'Pass next_cursor with the same filters and ordering while has_more is true.' },
    view = { type = 'string', enum = { 'count', 'compact', 'full' },
      description = 'count: matched only, no rows. compact: identifiers and essential metadata. full: full public rows with stored text (bounded). Omit for the original response.' },
  }
  if read or search then
    p.chat = { type = 'string', maxLength = read and 80 or 160, description = 'Exact JID or a name. Use contacts to disambiguate names.' }
    p.direction = { type = 'string', enum = { 'incoming', 'outgoing', 'any' }, description = 'Filter on account ownership. Default any.' }
    p['from'] = { type = 'string', maxLength = 160, description = 'Sender: exact JID, person name (best matching people or group member name), or "me" for this account (direction:outgoing). Use a JID for a contact named me.' }
    p.kind = { type = 'string', enum = kinds, description = 'One kind instead of kinds. voice is push-to-talk; audio is a file. Read folds reactions onto messages.' }
    p.kinds = selection(kinds, 'Match any listed kind; do not also pass kind.')
    p.has = selection({ 'media' }, 'Require an attachment with indexed media metadata, not just text, links or locations.')
    p.since, p['until'] = time_bound(), time_bound()
    p.group_by = { type = 'string', enum = { 'kind' }, description = 'Return groups:{kind:count} over all matches, without rows. Counts take no fields or cursor.' }
    fields = { 'id', 'chat', 'at', 'at_local', 'at_iso', 'kind', 'from', 'direction', 'own', 'text', 'media', 'filename', 'size', 'mime', 'edited', 'deleted', 'reply_to' }
    if read then
      fields[#fields+1] = 'reactions'
      p.before = { type = 'string', maxLength = 128, description = 'Legacy next_before message id, instead of cursor.' }
    else
      for _, field in ipairs({ 'chat_name', 'chat_newest_ts', 'score' }) do fields[#fields+1] = field end
      p.q = { type = 'string', maxLength = 200, description = 'All words, accent-folded. Searches text, captions, filenames, OCR and transcripts.' }
      p.order = { type = 'string', enum = { 'newest', 'relevance' }, description = 'Defaults to newest in a chat or without q, otherwise best match first.' }
    end
  else
    p.q = { type = 'string', maxLength = 80, description = 'Saved name, part of a name or formatted phone number. Omit to list chats.' }
  end
  p.fields = selection(fields, 'Only these public fields per row, overriding compact defaults. Missing values omitted. Not for counts.')
  local schema = { type = 'object', properties = p, additionalProperties = false }
  if read then schema.required = { 'chat' } end
  return schema
end
local function list_request(schema)
  return function(args)
    local request = {}
    for key in pairs(schema.properties) do request[key] = args[key] end
    return request
  end
end
local contacts_params = list_parameters('contacts', 20)
local read_params = list_parameters('read', 100)
local search_params = list_parameters('search', 50)
local page_note = ' Filters combine before paging. matched is the total; returned is this page. While has_more, pass next_cursor as cursor. Check as_of and index for freshness.'

-- The verbs, in the order a reader needs them: find the chat, read it, look inside one message, then
-- the three that leave this node. `capability` is the host capability the answer comes from;
-- `parameters` is the schema the model is offered; `request` turns the tool arguments into the one
-- wire shape the capability reads back.
M.TOOLS = {
  {
    verb = 'contacts', capability = 'whatsapp_index', effect = 'read',
    description = 'Which WhatsApp chat a name means. Answers from every name this node knows for a chat, best match first: the name the phone\'s address book saved for the contact (the one you typed when you saved them - case, accents and emoji do not matter, so "laura" finds "Laura ❤️"), the name the contact writes on their own messages, a business account\'s own name, a group subject when one was fetched, and the chat\'s phone number in any formatting ("+55 19 99482-7533", "5519994827533", "(19) 99482-7533"). Each candidate carries its exact JID, whether it is a person or a group, how many messages, when it was last heard from, a confidence (exact, prefix, partial), which name matched (matched) and where that name came from (matched_source: address_book, push_name, profile, contact_card, group_subject, number). One exact match also fills chat; several matches are listed as candidates and marked ambiguous, never resolved, because picking the wrong Laura is the mistake this exists to prevent. When nothing matches, index says how many chats and address-book contacts the node knows - 0 address_book means no address book has synced to it yet, which is a different fact from "nobody by that name". No query lists the chats the index knows, newest first. An older name for this question - whatsapp_contacts, mcp_whatsapp_native_lookup_self_<hash>, mcp_whatsapp_native_list_chats_<hash>, or peer_<node>__whatsapp_contacts - is refused with this one.' .. ' Example: {q:"Laura",view:"compact"}. Pass next_cursor as cursor to continue.',
    parameters = contacts_params, request = list_request(contacts_params),
    returns = '{chat,ambiguous,candidates:[{chat,name,type,confidence,at_local}],matched,returned,has_more,next_cursor}',
  },
  {
    verb = 'search', capability = 'whatsapp_index', effect = 'read',
    description = 'Search indexed WhatsApp messages by words, chat, sender, direction, kind(s) or attachments. Give at least one of these. "acao" finds "Ação". Count sent attachments across chats: {from:"me",has:["media"],group_by:"kind"}. For text: {q:"invoice",kinds:["document","image"],view:"compact"}.' .. page_note,
    parameters = search_params, request = list_request(search_params),
    returns = '{hits:[{id,chat,chat_name,at_local,from:{own,name},text}],matched,returned,has_more,next_cursor,groups}',
  },
  {
    verb = 'read', capability = 'whatsapp_index', effect = 'read',
    description = 'Read one WhatsApp chat, newest first. Exact JID or name; ambiguous names return candidates. Linked phone and @lid share one history. Defaults to a header and messages with text snippets, quotes, reactions, media and edits. For sent attachments only: {chat:"Laura",direction:"outgoing",has:["media"],since:"2026-12-01",fields:["id","at","kind","filename","size"],limit:100}. Legacy next_before still works as before. Replaces mcp_whatsapp_native_inspect_chat and mcp_whatsapp_native_read_newest. Retry if pending is nonempty.' .. page_note,
    parameters = read_params, request = list_request(read_params),
    returns = '{header:{chat,name,type},messages:[{id,at_local,from:{own,name},text}],matched,returned,has_more,next_cursor,groups}',
  },
  {
    verb = 'reactions', capability = 'whatsapp_index', effect = 'read',
    description = 'Who reacted to one WhatsApp message, with which emoji. A reaction that was taken back is not listed; by_emoji counts what is left.',
    parameters = { type = 'object', properties = { chat = { type = 'string', maxLength = 160 }, id = { type = 'string', maxLength = 128 } }, required = { 'chat', 'id' }, additionalProperties = false },
    request = function(args) return { chat = args.chat, id = args.id } end,
  },
  {
    verb = 'media', capability = 'whatsapp_index', effect = 'read',
    description = 'The media metadata of one indexed WhatsApp message: kind, mime, filename, size, sha256, duration, page count - or the location, contact card or poll it carries. No bytes and no media key; use whatsapp_download for the file.',
    parameters = { type = 'object', properties = { chat = { type = 'string', maxLength = 160 }, id = { type = 'string', maxLength = 128 } }, required = { 'chat', 'id' }, additionalProperties = false },
    request = function(args) return { chat = args.chat, id = args.id } end,
  },
  {
    verb = 'download', capability = 'whatsapp_file', effect = 'write',
    description = 'Decrypt the media of one indexed WhatsApp message on the node that holds the account and answer with the file path there (mime, filename, bytes and sha256 included). The decrypted file lands in the bounded download folder of the node that holds the account, and the decrypt is bounded by max_bytes (524288 at most): a video larger than the bound answers download_too_large with its size instead of pretending; view-once and revoked media is never downloadable. On matching nodes cached_only=true requires a verified cache hit, without fetching from the CDN. Feed the path to OCR or transcription tools.',
    parameters = { type = 'object', properties = {
      chat = { type = 'string', maxLength = 160 }, id = { type = 'string', maxLength = 128 }, max_bytes = { type = 'integer', minimum = 1, maximum = 524288 },
      cached_only = { type = 'boolean' },
    }, required = { 'chat', 'id' }, additionalProperties = false },
    request = function(args) return { chat = args.chat, id = args.id, max_bytes = args.max_bytes, cached_only = args.cached_only } end,
  },
  {
    verb = 'backfill', capability = 'whatsapp_request', effect = 'write',
    description = 'Ask the primary phone for older WhatsApp messages, so the index covers the account history and not only the live stream. Name one exact chat JID to reach back into that conversation, or name none to ask for the chats the index already knows (at most 20, newest first). The messages arrive through the normal protocol and are indexed as history, so a later whatsapp_search finds them. This is a request to the phone, not an answer: the result is the ids and counts that were asked for, plus a note when it stopped early.',
    parameters = { type = 'object', properties = {
      chat = { type = 'string', maxLength = 160 }, count = { type = 'integer', minimum = 1, maximum = 500 },
    }, additionalProperties = false },
    request = function(args) return { chat = args.chat, count = args.count } end,
  },
  {
    verb = 'send', capability = 'whatsapp_send', effect = 'write',
    description = 'Send one WhatsApp message yourself, on this account, to one exact chat, and answer what WhatsApp did with it. It is queued on the account node\'s durable queue and sent by the wa-whatsapp component; this call waits for that answer and returns {state:"done", id, message_id, served_by} or {state:"failed", id, reason, served_by}. wait_s is how long it waits: default 60, 0 queues and answers at once, at most 300, and never longer than the script that asked has left. Not finished in time is not an error: it answers {state:\"pending\", id, waited_s} and, in a script, the same {state:\"pending\", op} handle every other call answers - wait(op) resumes it and never sends again (a repeated chat+text+reply_to is one job, so nothing is sent twice), and one wait(...) collects several sends in one call, one entry per op in the order asked. Outside a script the answer\'s resume field names the one call that collects the same job. Governance applies (the node policy whatsapp.send rule: rate limits, daily cap, audit); a refusal comes back as an error word and nothing is sent. chat is an exact JID: <digits>@s.whatsapp.net (phone number), <digits>@lid (the hidden LID identity) or <digits>@g.us (group) - a name is not accepted here, use mcp_whatsapp_contacts to turn a name into a chat first. When operator approval is ON for that chat nothing is queued at all: this call answers {state:\"pending\", draft, approval:\"waiting\"} and the message waits as a draft until the operator sends it, edits it or rejects it. Waiting on it is the same call with {draft:<handle>}, which never sends anything; the settled draft answers {state:\"done\", outcome:\"unchanged\"|\"edited\", message_id, text(when edited)} or {state:\"rejected\", note} or {state:\"cancelled\"}. in_history says whether a read of the chat returns the message yet.',
    parameters = { type = 'object', properties = {
      chat = { type = 'string', maxLength = 160, description = 'Exact chat JID: <digits>@s.whatsapp.net, <digits>@lid or <digits>@g.us. A bare phone number is refused.' },
      text = { type = 'string', maxLength = 65536, description = 'The message body, exactly as it should appear.' },
      reply_to = { type = 'string', maxLength = 128, description = 'Optional message id to quote.' },
      mentions = { type = 'array', maxItems = 64, items = { type = 'string' }, description = 'Optional mention targets as exact user JIDs; meaningful in a group.' },
      id = { type = 'integer', minimum = 1, description = 'Resume waiting on a job an earlier send answered: no chat or text, and nothing is sent again.' },
      draft = { type = 'string', maxLength = 40, description = 'Resume waiting on a DRAFT an earlier send answered under operator approval: no chat or text, and nothing is sent from here.' },
      ids = { type = 'array', minItems = 1, maxItems = 20, items = { type = 'integer', minimum = 1 }, description = 'Resume several jobs in one call: one entry per id, in the order asked. Nothing is sent again.' },
      ['until'] = { type = 'string', enum = { 'all', 'any' }, description = 'With ids: wait until every one is done or failed (default all), or answer as soon as one is.' },
      wait_s = { type = 'integer', minimum = 0, maximum = 300, description = 'How long to wait for the answer (default 60; 0 queues and answers at once).' },
      cancel = { type = 'integer', minimum = 1, description = 'Cancel a send that is still queued, by its id: it will not go out. One already being sent, or done, cannot be cancelled.' },
    }, additionalProperties = false },
    request = function(args) return { chat = args.chat, text = args.text, reply_to = args.reply_to, mentions = args.mentions } end,
  },
  {
    verb = 'send_status', capability = 'whatsapp_send_status', effect = 'read', hidden = true,
    description = 'Kept for a script written before one send answered its own outcome: the same answer as mcp_whatsapp_send({id, wait_s:0}), including in_history for the message id it reports. No catalogue and no guidance offers it - call mcp_whatsapp_send with the id instead.',
    parameters = { type = 'object', properties = { id = { type = 'integer', minimum = 1, description = 'The job id a send answered.' },
      cancel = { type = 'boolean', description = 'Take the job out of the queue if no sender holds it yet.' },
      reason = { type = 'string', maxLength = 160, description = 'Why it was cancelled, kept on the job.' } }, required = { 'id' }, additionalProperties = false },
    request = function(args) return { id = tonumber(args.id) or args.id, cancel = args.cancel == true or nil, reason = args.reason } end,
  },
  {
    -- The operator's door to the approval gate (docs/APPROVE.md). Hidden: the model is never offered
    -- it, because the gate is not a thing the model asks about - it is a thing that happens to its
    -- send. It exists as a routed tool so `/approve` on a node that does not hold the account asks the
    -- node that does, through the same remote call every other WhatsApp question takes.
    verb = 'approve', capability = 'whatsapp_approve', effect = 'write', hidden = true,
    description = 'The operator\'s door to the approval gate on outgoing WhatsApp messages: list the drafts waiting on the account node, read one, and decide it (send as it is, send the operator\'s edit, reject with a note, or cancel). A decision enqueues the send; a rejection queues nothing. No catalogue offers this tool.',
    parameters = { type = 'object', properties = {
      action = { type = 'string', enum = { 'status', 'list', 'policy', 'policy_set', 'decide' } },
      draft = { type = 'string', maxLength = 40, description = 'The draft handle a send answered.' },
      decision = { type = 'string', enum = { 'send', 'edit', 'reject', 'cancel' } },
      text = { type = 'string', maxLength = 65536, description = 'The final text, for an edit.' },
      note = { type = 'string', maxLength = 500, description = 'The operator\'s note, for a rejection.' },
      on = { type = 'boolean', description = 'The approval switch, for policy_set.' },
      mode = { type = 'string', enum = { 'all', 'only', 'except' }, description = 'Which chats the switch gates, for policy_set.' },
      chats = { type = 'array', maxItems = 256, items = { type = 'string' }, description = 'The exact chat JIDs the mode names, for policy_set.' },
    }, additionalProperties = false },
    request = function(args)
      return { action = args.action, draft = args.draft, decision = args.decision, text = args.text,
        note = args.note, on = args.on, mode = args.mode, chats = args.chats }
    end,
  },
}

M.by_verb = {}
for _, tool in ipairs(M.TOOLS) do
  tool.name = 'mcp_whatsapp_' .. tool.verb
  M.by_verb[tool.verb] = tool
end

--- The generic doors: a capability that carries WHICH question in the request (`{op, ...args}`)
--- instead of one row per op. `M.invoke` hands the word from this catalogue row, never from the caller's
--- arguments, so a model cannot reach an op its tool does not name. One per effect class: reads ride the
--- read-only door, the questions that reach the phone ride the network one.
M.GENERIC = { whatsapp_index = true, whatsapp_request = true, whatsapp_file = true }

--- The exact name one verb is offered as (`mcp_whatsapp_read`).
function M.name(verb) local tool = M.by_verb[verb]; return tool and tool.name or nil end

--- The tool a callable name is, or nil. Exact match only: a hashed or peer-prefixed spelling from an
--- older build is not this surface, and `M.renamed` explains where it went.
function M.tool(name)
  if type(name) ~= 'string' or name:sub(1, 12) ~= 'mcp_whatsapp' then return nil end
  for _, tool in ipairs(M.TOOLS) do if tool.name == name then return tool end end
  return nil
end

--- Does `name` change something outside this node? Reads answer questions; the rest do not.
---
--- One tool is two calls (operator decision, 11/11): `mcp_whatsapp_send({chat, text})` queues a message,
--- and `mcp_whatsapp_send({id})`/`({ids})` waits on a job that is already queued. The second form sends
--- nothing and reads what the queue knows, so it is a READ - it must not be serialized behind effects,
--- must not count as "did the agent change something", and may sit beside other calls in a script. The
--- send form keeps `write`, so it stays serialized and under the `whatsapp.send` policy.
function M.effect(name, args)
  local tool = M.tool(name)
  if not tool then return nil end
  if tool.verb == 'send' and M.is_wait(args) then return 'read' end
  return tool.effect
end

--- Is this the resume form of a call: job ids and no message (`lua/core/whatsapp.lua`, `M.send`)?
function M.is_wait(args)
  if type(args) ~= 'table' then return false end
  if args.chat ~= nil or args.text ~= nil then return false end
  return args.id ~= nil or args.ids ~= nil or args.draft ~= nil
end

--- The one sentence a caller of a removed spelling needs: the family, and the name to use instead.
--
-- It covers the three shapes the operator asked to retire (`peer_openclaw_*` for WhatsApp, an MCP
-- namespace hash such as `mcp_whatsapp_native_read_newest_47452e4e`, and the bare `whatsapp_read`),
-- and it names the replacement instead of only refusing.
function M.renamed(name)
  name = tostring(name or '')
  local bare = name:match('^peer_[^_]+__(.+)$') or name
  local verb = bare:match('^mcp_whatsapp_native_([%a_]+)_%x%x%x%x%x%x%x%x$')
    or bare:match('^mcp_whatsapp_([%a_]+)_%x%x%x%x%x%x%x%x$')
    or bare:match('^whatsapp_([%a_]+)$')
  local mapped = verb and ({
    read_snapshot = 'search', read_newest = 'read', inspect_chat = 'read', lookup_self = 'contacts',
    list_chats = 'contacts', search = 'search', read = 'read', contacts = 'contacts',
    reactions = 'reactions', media = 'media', download = 'download', backfill = 'backfill',
    send = 'send',
    -- A retired spelling of the status read recovers to the ONE tool that answers now, never to the
    -- hidden alias: `mcp_whatsapp_send({id})` is the resume, and no guidance names the alias any more.
    send_status = 'send',
  })[verb]
  if not mapped then return nil end
  return 'mcp_whatsapp_' .. mapped
end

--- The names this build RETIRED: one sentence, no alias, no backend.
--
-- `whatsapp_operator` was a SECOND WhatsApp send path - `prepare -> approve -> send -> status` over an
-- installed operator profile, offered to a master as `peer_<node>__whatsapp_operator` - documented in
-- docs/WHATSAPP-OPERATOR-MANAGEMENT.md. Since the `/approve` gate landed on the one surface
-- (`docs/APPROVE.md`), it could only duplicate `mcp_whatsapp_send`; the operator saw it as a stray row in
-- `/mcp` and a 13/11 session used it as a detour. Retired 14/11: its Lua state machine, its Node client,
-- its export and its docs are gone, and this table is what a caller of the old name meets instead.
--
-- A retired name is NOT a rename: `M.renamed` maps a spelling of the same question to the tool that
-- answers it, while these answer one sentence and send nothing.
M.RETIRED = {
  ['whatsapp_operator'] = 'retired: use mcp_whatsapp_send; turn on /approve to review drafts first',
}

--- The one sentence a caller of a retired name needs, or nil. A peer prefix is stripped first, so
--- `peer_openclaw__whatsapp_operator` is the same retired name as `whatsapp_operator`.
function M.retired_name(name)
  name = tostring(name or '')
  local bare = name:match('^peer_[^_]+__(.+)$') or name
  return M.RETIRED[bare]
end

--- Is this name a spelling of the ONE WhatsApp surface?
---
--- True for the exact `mcp_whatsapp_<verb>` names and for every spelling an older build answered - the
-- bare `whatsapp_read`, the MCP-native `mcp_whatsapp_native_<name>_<hash8>`, and a peer-prefixed
-- `peer_<node>__` spelling of either - and for a retired name, which is answered with one sentence. The
-- mapping is `M.renamed`, so "the same question under another name" has exactly one definition and the
-- catalogue, the federation export and the refusal cannot disagree about it (`lua/core/federation.lua`
-- keeps every one of them out of a peer's tool list).
function M.surface(name)
  if type(name) ~= 'string' or name == '' then return false end
  if M.tool(name) then return true end
  return M.renamed(name) ~= nil or M.retired_name(name) ~= nil
end

--- The schemas the model is offered, in catalogue shape (`tools.catalog`).
--
-- A hidden verb (today only `send_status`, the compatibility alias) is callable and is not offered: no
-- catalogue holds it, no guidance names it, and the model gets `mcp_whatsapp_send` instead - one call
-- that answers, and the same tool to resume a wait.
function M.schemas()
  local out = {}
  for _, tool in ipairs(M.TOOLS) do
    if not tool.hidden then
      out[#out + 1] = { type = 'function', ['function'] = {
        name = tool.name, description = tool.description, parameters = tool.parameters,
      } }
    end
  end
  return out
end

--- Is this name a hidden tool of the surface: callable, master-only, never offered?
function M.hidden(name)
  local tool = M.tool(name)
  return (tool ~= nil and tool.hidden == true) or false
end

--- How long the `/mcp` row above is reused, in seconds. One chat count is one read of the account
--- node's index; a `/mcp` opened twice in a minute asks once.
M.SERVICE_ROW_TTL_S = 60
M._service_row = nil
-- Drop the cached /mcp row (here and in the core store): the next service_row reads afresh.
function M.reset_service_row()
  M._service_row = nil
  dofile('lua/core/reload.lua').state('whatsapp_service_row').last = nil
end

--- The built-in service as one `/mcp` row: what it is, where the account lives, how it stands, and how
--- many chats the index knows.
---
--- `/mcp` lists external services, and WhatsApp is one of them: it has been built in since 11/11 (one
--- surface, `mcp_whatsapp_<verb>`, on every node) and it was the only service that list did not show,
--- because `mcp_command` listed a registry of MCP connectors and WhatsApp has no registry row - it is
--- not a connector, it is part of the node. A reader asking "what can this machine reach" got Gmail and
--- the graph but not the account the operator actually uses (operator, 13/11).
---
--- `node` and `node_phrase` are the account's home, not the caller's: a node that runs no component
--- answers the same question for the node that does, which is what the tool does too. `count` is the
--- index's own chat count when it can be read without a guess - one short read locally, or one short
--- read of the account node - and nil when it cannot, which the row says instead of inventing a number.
function M.service_row(opts)
  opts = opts or {}
  local now = tonumber(host.now()) or 0
  -- The cache lives in the core's store, not in this module: every `/mcp` build `dofile`s this file
  -- fresh, so a module-level cache never hit and each build paid a remote contacts call to the account
  -- node (17/11, work: 1.9 s per /mcp build, at turn start and at every model round).
  local store = dofile('lua/core/reload.lua').state('whatsapp_service_row')
  local cached = M._service_row or store.last
  if opts.fresh ~= true and cached and (now - (cached.at or 0)) < M.SERVICE_ROW_TTL_S then
    return cached.row
  end
  -- `cache_only` (a snapshot taken mid-run, or at a turn's start): no network. The count is the last one
  -- read, or unknown - the row says which instead of making the model wait for a number on a panel.
  if opts.cache_only then opts = setmetatable({ counts = false }, { __index = opts }) end
  local holds = M.holds_account()
  local self_name = M.self_name()
  -- CACHE_ONLY MEANS NO NETWORK - INCLUDING THE TWO FLEET QUESTIONS BELOW (change/chat-start-guard, 22/11).
  -- opts.cache_only stopped the contacts count and nothing else: the owner came from
  -- federation.catalog(), which refreshes from every online peer when its cache is old, and the
  -- seen check asked it again. Measured: a 122 s block building this row for a peer that accepts and
  -- never answers (scripts/test-mcp-cache-only.lua), inside a call whose whole promise is that a
  -- snapshot taken mid-run waits for nothing.
  local fleet = opts.owner_catalog
    or (opts.cache_only and function() return dofile('lua/core/federation.lua').cached() end)
    or nil
  local owner = holds and nil or M.owner(fleet)
  local node = holds and (self_name or 'this node') or owner
  local state, detail = 'unknown', nil
  if holds then
    state = 'connected'
  elseif owner then
    -- The owner is in the fleet catalog only if it answered it recently; that is the only "is it up"
    -- this node can honestly report about another machine.
    --
    -- AND AN ANSWER IT STOPPED GIVING IS NOT AN ANSWER (mission peer-tools-say-where-they-live): the cache
    -- now KEEPS a peer that stopped answering, marked offline, so being present is no longer evidence of being
    -- up. `federation.peer_state` is the one owner of that question; without this an account node that went
    -- down would still be drawn as connected.
    local seen = false
    local federation_now = dofile('lua/core/federation.lua')
    -- The same cache the owner came from when this is a cache-only row (see fleet above).
    local ok, catalog = pcall(fleet or function() return federation_now.catalog() end)
    for _, peer in pairs(ok and type(catalog) == 'table' and catalog.peers or {}) do
      if type(peer) == 'table' and peer.name == owner
        and federation_now.peer_state(peer).state == 'online' then seen = true end
    end
    if seen then state = 'connected'
    else
      state, detail = 'offline', 'the account node ' .. tostring(owner) .. ' is not in the fleet catalog this node holds'
    end
  else
    detail = 'no node says it holds the WhatsApp account: set WASM_AGENT_WHATSAPP_OWNER here, or enable '
      .. M.COMPONENT .. ' where the account is'
  end
  local chats = nil
  if state == 'connected' and opts.counts ~= false then
    local answer
    if holds then
      answer = M.invoke(M.by_verb.contacts, { limit = 1 })
    else
      answer = M.forward(owner, M.by_verb.contacts.name, { limit = 1 }, opts.remote_call)
    end
    if type(answer) == 'table' and type(answer.index) == 'table' then chats = tonumber(answer.index.chats) end
  end
  local row = {
    key = 'whatsapp', id = 'whatsapp', name = 'WhatsApp', type = 'built-in',
    where = holds and 'this node' or (owner or 'this node'),
    node = node or 'unknown',
    node_phrase = holds and 'on this node' or (owner and ('account on ' .. owner) or 'account node unknown'),
    scope = 'built-in', transport = 'native',
    state = state, state_label = state, error = detail,
    enabled = state == 'connected',
    tool_count = #M.schemas(), approved = #M.schemas(), discovered = #M.schemas(),
    chats = chats,
    count_phrase = chats and (tostring(chats) .. (chats == 1 and ' chat' or ' chats')) or 'chats unknown',
    note = holds
      and 'Built into this node: the account is here, and every verb answers here.'
      or (owner and ('Built into every node; the account itself is on ' .. owner .. ', and every verb is answered there.')
        or 'Built into every node, but no node in this fleet says it holds the account.'),
    tools = (function()
      local out = {}
      for _, schema in ipairs(M.schemas()) do
        local fn = schema['function']
        out[#out + 1] = { name = fn.name, tool = fn.name:gsub('^mcp_whatsapp_', ''), description = fn.description,
          parameters = fn.parameters, approval = 'read', published = state == 'connected' }
      end
      return out
    end)(),
    policy = { tier = 'built-in', managed_by = 'lua/core/whatsapp.lua',
      approval = 'built in, not a connector: it has no registry row and nothing to turn on or off here',
      note = 'The account lives on one node; every other node asks it. Sends still pass the operator '
        .. 'policy (rate limit, daily cap, audit) on the node that holds the account.' },
  }
  if opts.counts == false and cached and cached.row and cached.row.chats and chats == nil then
    row.chats = cached.row.chats
    row.count_phrase = cached.row.count_phrase
  end
  -- A cache_only row is not stored as fresh: the next full /mcp still reads the real count.
  if opts.counts ~= false then
    M._service_row = { at = now, row = row }
    store.last = M._service_row
  end
  return row
end

--- Does this node run the component that holds the account? The deploy's own registry answers this
--- (`host.service` status), so "who owns the account" is a fact about the fleet, not a name in a file.
function M.holds_account()
  if type(host.service) ~= 'function' then return false end
  local ok, raw = pcall(host.service, json.encode({ action = 'status' }))
  if not ok then return false end
  local decoded_ok, list = pcall(json.decode, tostring(raw or ''))
  if not decoded_ok or type(list) ~= 'table' then return false end
  for _, service in ipairs(list) do
    if type(service) == 'table' and service.name == M.COMPONENT and service.state == 'running' then return true end
  end
  return false
end

--- The node that holds the account, or nil.
--
-- Two sources, in this order, and a guess is not one of them: the owner the deploy declared
-- (`WASM_AGENT_WHATSAPP_OWNER`, the same value the host capability reports), then the fleet - the one
-- online peer whose catalog says it runs the component. Zero peers, or two, answers nil: an ambiguous
-- fleet is not resolved by picking the first, and the refusal then says so instead of queueing.
--- The node the deploy named as the account holder (`WASM_AGENT_WHATSAPP_OWNER`), or nil. This is the
--- one fact no fleet lookup can override: an operator's own statement, not a consensus.
function M.declared_owner()
  local declared = host.getenv('WASM_AGENT_WHATSAPP_OWNER')
  if type(declared) == 'string' and declared:match('%S') then return (declared:gsub('%s', '')) end
  return nil
end

function M.owner(catalog_fn)
  local declared = M.declared_owner()
  if declared then return declared end
  -- `catalog_fn` is the test's door to the fleet (the real one is the federation cache); a caller never
  -- passes it, and a wrong one can only make this answer nil, which is the safe direction.
  local evidence = M.owner_evidence(catalog_fn)
  if #evidence.owners == 1 then return evidence.owners[1].name end
  return nil
end

--- The node id part of a tool name: `mcp_whatsapp_read` -> `read`, and `nil` for anything that is not one
--- of this surface's verbs (`mcp_whatsapp_native_read_newest_662289dd` is a retired connector, not this).
local function surface_verb(tool_name)
  if type(tool_name) ~= 'string' or tool_name:sub(1, 13) ~= 'mcp_whatsapp_' then return nil end
  local verb = tool_name:sub(14)
  if M.by_verb[verb] then return verb end
  return nil
end

--- What the fleet says about who can answer this call, strongest evidence first.
---
--- Two facts, and they are not the same fact:
---   * STRONG - a peer's own connector row says `whatsapp_account = true` (its `/mcp` view, built by
---     `federation.connectors`). Exactly one such peer is the node that runs `wa-whatsapp`.
---   * WEAK - a peer lists `mcp_whatsapp_*`: in a connector row written before that flag existed, or in
---     the capabilities it admits. That is NOT "it holds the account" - every managed master admits the
---     nine verbs (`lua/core/server.lua`, MANAGED_CAPABILITIES) and asks the account node itself. It IS a
---     node that can answer, or can name the node that answers, so one of them is worth the hop when
---     nobody says it holds the account.
--- `catalog_fn` (the federation cache) and `capabilities_fn` (what this node already knows about its
--- peers, `nodes.known_capabilities`) are the tests' doors; a real caller passes neither. Naming a
--- `catalog_fn` also means "this is the whole fleet", so the node's own notes are not added to it.
function M.owner_evidence(catalog_fn, capabilities_fn)
  local owners, candidates, named, name_of_id = {}, {}, {}, {}
  local ok, catalog = pcall(catalog_fn or function() return dofile('lua/core/federation.lua').catalog() end)
  if ok and type(catalog) == 'table' then
    for id, peer in pairs(catalog.peers or {}) do
      local name = type(peer) == 'table' and type(peer.name) == 'string' and peer.name ~= '' and peer.name or nil
      if name then
        name_of_id[tostring(id)] = name
        if type(peer.node_id) == 'string' then name_of_id[peer.node_id] = name end
      end
      if name and not named[name] then
        local holds, lists = false, nil
        for _, connector in ipairs(type(peer.connectors) == 'table' and peer.connectors or {}) do
          if type(connector) == 'table' then
            if connector.whatsapp_account == true then holds = true end
            -- A row that PREDATES the flag says nothing about the account; its tools are the weak fact.
            if connector.whatsapp_account == nil then
              for _, tool in ipairs(type(connector.tools) == 'table' and connector.tools or {}) do
                local listed = type(tool) == 'table' and tool.name or nil
                if not lists and surface_verb(listed) then lists = listed end
              end
            end
          end
        end
        -- The node id travels with the row: a call that ARRIVED from a peer must never be routed back to
        -- it (M.arrived_from), and the id is the only name a peer's session carries.
        local node_id = type(peer) == 'table' and peer.node_id or id
        if holds then
          named[name] = true
          owners[#owners + 1] = { name = name, node_id = node_id, why = 'connector',
            says = 'its connector says it holds the account' }
        elseif lists then
          named[name] = true
          candidates[#candidates + 1] = { name = name, node_id = node_id, why = 'connector_tools', tool = lists,
            says = 'its connector lists ' .. lists }
        end
      end
    end
  end
  -- The node roster, but only what this node ALREADY knows about its peers: no probe is started and
  -- nothing is awaited here (a refusal must never cost a deadline).
  if catalog_fn == nil or capabilities_fn ~= nil then
    local okn, known = pcall(capabilities_fn
      or function() return dofile('lua/core/nodes.lua').known_capabilities() end)
    for _, row in ipairs(okn and type(known) == 'table' and known or {}) do
      local id = type(row) == 'table' and tostring(row.node_id or '') or ''
      local name = type(row) == 'table' and type(row.name) == 'string' and row.name ~= '' and row.name
        or (id ~= '' and (name_of_id[id] or id) or nil)
      if name and not named[name] then
        local listed = nil
        for _, capability in ipairs(type(row.capabilities) == 'table' and row.capabilities or {}) do
          if not listed and surface_verb(tostring(capability)) then listed = tostring(capability) end
        end
        if listed then
          named[name] = true
          candidates[#candidates + 1] = { name = name, node_id = id, why = 'roster', tool = listed,
            at = row.at, age_s = row.age_s, says = 'its roster lists ' .. listed }
        end
      end
    end
  end
  table.sort(owners, function(a, b) return a.name < b.name end)
  table.sort(candidates, function(a, b) return a.name < b.name end)
  return { owners = owners, candidates = candidates }
end

--- The node a call ARRIVED from, or nil: a peer call is marked by `peer_call` and its session is
--- `peer:<node_id>` (`lua/core/server.lua` `wa_peer_dispatch`, the one seam every inbound peer call
--- goes through). `true` when the call says it arrived but names no id - the caller is unknown, which is
--- still an arrival, and the strict side of this must not depend on reading the id.
function M.arrived_from(ctx)
  if type(ctx) ~= 'table' or ctx.peer_call ~= true then return nil end
  local id = type(ctx.session_id) == 'string' and ctx.session_id:match('^peer:([%w%-_]+)$') or nil
  return id or true
end

--- Every row of an evidence table, owners first, as one list (owners are the strongest fact).
function M.evidence_rows(evidence)
  local rows = {}
  for _, row in ipairs(type(evidence) == 'table' and evidence.owners or {}) do rows[#rows + 1] = row end
  for _, row in ipairs(type(evidence) == 'table' and evidence.candidates or {}) do rows[#rows + 1] = row end
  return rows
end

--- The exact call that asks one named node this same question, with this call's own verb and arguments.
function M.remote_call_text(row, tool, args)
  local name = tool and tool.name or 'mcp_whatsapp_read'
  return 'tools.at("' .. tostring(row and row.name or '<node>') .. '").' .. name .. '(' .. json.encode(args or {}) .. ')'
end

--- Take a send back out of THIS node's queue, for real, and say what the queue answered.
---
--- `discarded_job` used to be a name for a job left exactly where it was: if the component were started on
--- this node later, the same message would go out from here as well as from the account node (review 23/11,
--- MUST 3 - a word that is only true when the queue said so). The cancel is the one call that makes it
--- true, the same `{id, cancel: true}` request `mcp_whatsapp_send({cancel})` sends, and the answer is the
--- queue's own: `cancelled = true` when it took the job out, `whatsapp_send_not_cancellable` when a worker
--- already holds it. Returns the id ONLY when the cancel answered.
function M.discard_local(id)
  local tool = M.by_verb.send_status
  local answer = M.invoke(tool, { id = tonumber(id) or id, cancel = true,
    reason = 'discarded: this node runs no ' .. M.COMPONENT .. ' component, so the message was asked of the account node instead' })
  if type(answer) == 'table' and answer.cancelled == true and answer.error == nil then return id, nil end
  local why = type(answer) == 'table' and (answer.error or (answer.cancelled == false and 'whatsapp_send_not_cancelled'))
    or 'answer_unreadable'
  return nil, { id = id, error = tostring(why),
    note = type(answer) == 'table' and answer.note or nil,
    state = type(answer) == 'table' and answer.state or nil }
end

--- The refusal a call that ARRIVED from another node gives when this node cannot answer it.
---
--- Every managed master admits the nine verbs and each asks its own account node, so "the one peer that
--- lists `mcp_whatsapp_*`" can be the very node that just asked US: A forwards to B on that evidence, B
--- would forward back to A on the same evidence, for ever (and each hop is a real relayed call). A call
--- that arrived is therefore answered here or refused here, by name, and it is never handed on to the node
--- it came from - one hop at most, and nothing queued on either side.
function M.arrival_refusal(tool, args, evidence, from, answer)
  local refusal = { ok = false, error = 'whatsapp_no_owner_on_this_node', effect = 'none',
    component = M.COMPONENT, where = 'this node', arrived_from = from,
    state = type(answer) == 'table' and answer.state or nil }
  local others = {}
  for _, row in ipairs(M.evidence_rows(evidence)) do
    if tostring(row.node_id or '') ~= tostring(from) and tostring(row.name) ~= tostring(from) then
      others[#others + 1] = row
    end
  end
  if #others > 0 then
    refusal.candidates = others
    refusal.ask_with = M.remote_call_text(others[1], tool, args)
  end
  refusal.note = 'this call arrived from ' .. tostring(from) .. '; this node runs no ' .. M.COMPONENT
    .. ' component and does not know which node holds the account, so it is answered or refused here - a '
    .. 'call is never forwarded back to the node it came from (that is how two nodes without the component '
    .. 'bounce one call between them for ever). Start the component here (wa services start ' .. M.COMPONENT
    .. '), or set WASM_AGENT_WHATSAPP_OWNER on this node to name the account node.'
  return refusal
end

--- The refusal when routing cannot answer: nobody known in the fleet, or two nodes claiming the account.
---
--- It carries what the roster really knows (`candidates`: who, why, and how old the answer is) and the one
--- call to make (`ask_with`), and it queues nothing here. The sentence "no node in this fleet says it runs
--- wa-whatsapp" is used ONLY when the fleet lists nobody - which is the one case where it is true.
function M.routing_refusal(tool, args, evidence, answer)
  local rows = #evidence.owners > 0 and evidence.owners or evidence.candidates
  local refusal = { ok = false, effect = 'none', component = M.COMPONENT, where = 'this node',
    state = type(answer) == 'table' and answer.state or nil }
  if #rows == 0 then
    refusal.error = 'whatsapp_component_absent'
    refusal.note = 'this node runs no ' .. M.COMPONENT .. ' component; no node in this fleet says it runs '
      .. M.COMPONENT .. ' (set WASM_AGENT_WHATSAPP_OWNER on this node, or enable the component where the account is)'
    return refusal
  end
  local listed = {}
  for _, row in ipairs(rows) do
    listed[#listed + 1] = { name = row.name, why = row.why, tool = row.tool, says = row.says,
      at = row.at, age_s = row.age_s, call = M.remote_call_text(row, tool, args) }
  end
  refusal.candidates = listed
  refusal.ask_with = listed[1].call
  local names = {}
  for _, row in ipairs(rows) do names[#names + 1] = row.name end
  if #evidence.owners > 1 then
    refusal.error = 'whatsapp_account_ambiguous'
    refusal.note = tostring(#names) .. ' nodes say they hold the WhatsApp account (' .. table.concat(names, ', ')
      .. '), so this node will not guess which one answers: ask one of them directly with ' .. listed[1].call
      .. ', or set WASM_AGENT_WHATSAPP_OWNER here to name the one that must answer. Nothing was queued here.'
  else
    refusal.error = 'whatsapp_component_absent'
    refusal.note = 'this node runs no ' .. M.COMPONENT .. ' component and no node in this fleet says it holds '
      .. 'the account; ' .. table.concat(names, ', ')
      .. ' can answer, or can name the node that does: ask it with ' .. listed[1].call
      .. '. Nothing was queued here.'
  end
  return refusal
end

--- This node's own name, or nil when it cannot be read. Used only to refuse routing a question to
-- itself; a guess here can only make this answer nil, which keeps the routing (the safe direction).
function M.self_name()
  local ok, name = pcall(function() return dofile('lua/core/nodes.lua').node_name() end)
  if ok and type(name) == 'string' and name ~= '' then return name end
  return nil
end

--- Ask the account node the same question, under its own guards.
--
-- `call` is `nodes.remote_call` unless a test passes its own; the answer keeps the same shape, gains
-- `served_by` (which node answered) and is never rewritten: a refusal from the owner travels as it
-- was, because it is the owner's decision.
function M.forward(owner, name, args, call)
  call = call or dofile('lua/core/nodes.lua').remote_call
  local ok, served = pcall(call, owner, name, args)
  if not ok then
    return { error = 'whatsapp_owner_unreachable', owner = owner, detail = tostring(served):sub(1, 160), effect = 'none' }
  end
  if type(served) ~= 'table' then
    return { error = 'whatsapp_owner_unreachable', owner = owner, effect = 'none' }
  end
  if served.error == nil then
    served.served_by = owner
    -- The node this answer came from: a caller that only sees the settled answer (`M.settle`) still
    -- learns that the question took a hop, not only who wrote the answer.
    served.asked_owner = owner
  end
  return served
end

--- The refusal a node without the account gives when routing cannot answer: never a queue, always with
-- the next step. Three cases reach it - nobody in the fleet holds the account (or this node was told
-- none does), an ambiguous fleet where two nodes do, and this node being the account node itself while
-- its component is stopped - and each names the fix instead of guessing.
local function absent_answer(answer, owner)
  local where = owner and ('the WhatsApp account is served by ' .. owner)
    or 'no node in this fleet says it runs ' .. M.COMPONENT .. ' (set WASM_AGENT_WHATSAPP_OWNER on this node, or enable the component where the account is)'
  local refusal = {
    ok = false, error = 'whatsapp_component_absent', effect = 'none',
    component = M.COMPONENT, state = answer and answer.state, where = 'this node',
    note = 'this node runs no ' .. M.COMPONENT .. ' component; ' .. where,
  }
  if owner then refusal.owner = owner end
  return refusal
end

--- The refusal a node without the account gives when ROUTING cannot answer: one word, one sentence,
-- and never a queue.
---
-- 13/11, session b393f280 on node `work`: `mcp_whatsapp_contacts` and `mcp_whatsapp_read` were asked
-- on a node that runs no `wa-whatsapp` component, the local capability answered `..._slow` with
-- `state:"queued"` (a durable job on THIS node's queue, where nothing can ever settle it), and the
-- model read the same job id three times in 30 s. A node that cannot answer must not write a job at
-- all (`docs/WHATSAPP-OPERABILITY.md`): the honest answer names the node that holds the account and
-- says that this one queued nothing.
local function unreachable_answer(owner, detail, extra)
  local where = owner and ('the WhatsApp account lives on ' .. owner .. ', which did not answer')
    or ('no node in this fleet says it runs ' .. M.COMPONENT
      .. ' (set WASM_AGENT_WHATSAPP_OWNER on this node, or enable the component where the account is)')
  local refusal = {
    ok = false, error = 'whatsapp_account_unreachable', effect = 'none',
    component = M.COMPONENT, where = 'this node', note = where,
  }
  if owner then refusal.account_lives_on = owner end
  if type(extra) == 'table' then
    -- The local job that was NOT written / NOT kept: named so a reader can see it was discarded rather
    -- than left to be settled by nobody. It is never a handle: no worker here can settle it.
    if extra.id ~= nil then refusal.discarded_job = extra.id end
    if extra.state ~= nil and refusal.queue_state == nil then refusal.queue_state = extra.state end
  end
  if detail ~= nil then refusal.detail = tostring(detail):sub(1, 200) end
  return refusal
end
M.unreachable_answer = unreachable_answer

--- The node that must answer this call: a name, or nil when this node may answer it itself.
---
--- The decision is made BEFORE any local capability call, from facts about the fleet - the deploy's
-- declaration (`WASM_AGENT_WHATSAPP_OWNER`), then this node's own registry - and never from what the
-- local capability happens to answer. That order is the whole fix: a capability that enqueues a local
-- job (because it cannot tell it has no worker, or because its registry still says `running`) can no
-- longer turn a read into an endless `queued` loop, because a node that does not hold the account is
-- never asked locally in the first place.
---
--- nil is the local case: this node holds the account (its component is running), or the deploy named
-- THIS node, in which case the local capability answers what is wrong with it by name.
--- Answers the owner this call must ask, and `nil` when this node may answer it itself.
---
--- The SECOND return value is the fleet's evidence (`M.owner_evidence`) whenever this node may not answer:
--- it is what a caller needs to say "two nodes claim the account, ask one" instead of taking a hop to a
--- guess, and it is `nil` only in the two local cases (this node runs the component, or the deploy named
--- this node). Nothing is written and nothing is queued here: routing is a decision, not a job.
---
--- `strict` is the caller saying "this call must not go anywhere on a guess", and it is true for two
--- callers (review 23/11):
---   * a SEND passes it (`M.send`): a message is forwarded only to a node whose own connector says it holds
---     the account, or to the node the deploy declared. Weak evidence - a peer that merely admits the nine
---     verbs - may route a read and never a send;
---   * a call that ARRIVED from another node is strict whatever the caller asked (`M.arrived_from`), and
---     the node it came from is never a target: that is the ping-pong guard (M.arrival_refusal).
function M.route(ctx, strict)
  local declared = M.declared_owner() or ''
  local mine = M.holds_account()
  if declared ~= '' then
    local self_name = M.self_name()
    if declared == self_name then return nil end
    return declared
  end
  if mine then return nil end
  local evidence = M.owner_evidence(ctx and ctx.owner_catalog or nil, ctx and ctx.owner_capabilities or nil)
  local from = M.arrived_from(ctx)
  evidence.arrived_from = from or nil
  local function routable(row)
    if not from then return true end
    return tostring(row.node_id or '') ~= tostring(from) and tostring(row.name) ~= tostring(from)
  end
  local owners, candidates = {}, {}
  for _, row in ipairs(evidence.owners) do if routable(row) then owners[#owners + 1] = row end end
  for _, row in ipairs(evidence.candidates) do if routable(row) then candidates[#candidates + 1] = row end end
  if #owners == 1 then return owners[1].name, evidence end
  -- A single weak candidate routes a READ on a node that was asked locally; never a send (`strict`), and
  -- never a call that arrived from a peer (its "weak candidate" may be the peer itself).
  if not strict and not from and #owners == 0 and #candidates == 1 then
    return candidates[1].name, evidence
  end
  return nil, evidence
end

-- A rolling upgrade must not turn a small projection into a conversation dump.
-- Older owners silently drop unknown arguments and never report `returned`.
local function checked_page(tool, args, answer)
  if type(answer) ~= 'table' or answer.error or answer.state == 'pending' or answer.returned ~= nil then return answer end
  local list = tool.verb == 'read' or tool.verb == 'search' or tool.verb == 'contacts'
  if list and (args.view or args.fields or args.cursor or args.direction or args.has or args.kinds or args.group_by
      or args['from'] == 'me' or args.order or (tool.verb == 'read' and (args.kind or args['from'] or args.since or args['until']))) then
    return { ok = false, error = 'whatsapp_query_options_unsupported', effect = 'none', served_by = answer.served_by,
      detail = 'The account node did not confirm list options. Update its host and WhatsApp component before using these filters.' }
  end
  return answer
end

--- One capability call of the account surface, decoded and never routed: routing is the caller's step.
function M.invoke(tool, args)
  local capability = host[tool.capability]
  if type(capability) ~= 'function' then
    -- A binary built without the capability cannot answer, and says which one is missing rather than
    -- pretending the account is quiet.
    return { ok = false, error = tool.name .. '_unavailable', capability = tool.capability, effect = 'none' }
  end
  local request = tool.request(args)
  -- A generic row is told WHICH question: the word comes from this catalogue row, never from the
  -- caller's arguments, so `whatsapp_index` (every read-only op a component knows) cannot be talked
  -- into reaching one the tool does not name.
  if M.GENERIC[tool.capability] then request.op = tool.verb end
  -- A CONTINUATION KEEPS ITS JOB (10/12, measured on openclaw: jobs 719..725 were one contacts call asked
  -- seven times). Each row's `request` keeps only its schema fields, so the `__job`/`__wait_ms` a routed
  -- caller (M.routed) or codemode_pending sends were dropped here, and the component queued the question
  -- again instead of reading the job it had already answered (whatsapp_query.rs ask_text_in honours __job).
  if type(args) == 'table' then
    if tonumber(args.__job) then request.__job = math.floor(tonumber(args.__job)) end
    if tonumber(args.__wait_ms) then request.__wait_ms = math.floor(tonumber(args.__wait_ms)) end
  end
  local ok, answer = pcall(capability, json.encode(request))
  if not ok then return { ok = false, error = tool.name .. '_failed', detail = tostring(answer):sub(1, 160), effect = 'none' } end
  local decode_ok, decoded = pcall(json.decode, tostring(answer or ''))
  if not decode_ok or type(decoded) ~= 'table' then
    return { ok = false, error = tool.name .. '_answer_unreadable', effect = 'none' }
  end
  return checked_page(tool, args, decoded)
end

--- The owner a routed call must ask, or the refusal that says why nobody can answer.
---
--- The deploy's word first (`decoded.owner`, which the absent answer carries), the fleet second, and
--- this node's own name is never a route: asking yourself again asks the same unanswered question for
--- ever, so that case says what to start instead of taking a hop.
local function route_owner(decoded, ctx, tool, args, strict)
  -- The deploy's word (in the answer, or in this process's own environment) is asked first: it is the one
  -- fact that can turn "nobody in the fleet answered" into "this very node was told to serve it, and its
  -- component is stopped" - which is a different refusal, naming the command that starts it.
  local declared = type(decoded) == 'table' and type(decoded.owner) == 'string' and decoded.owner ~= ''
    and decoded.owner or M.declared_owner()
  local owner, evidence = nil, nil
  if declared then owner = declared else owner, evidence = M.route(ctx, strict) end
  if not owner then
    -- A call that arrived is refused here (never handed back), two claimants are named, and a fleet that
    -- only shows nodes which can answer is named with the call to make: one refusal, never a local job
    -- (the 22/11 session read the same queued id four times).
    if evidence and evidence.arrived_from then
      return nil, M.arrival_refusal(tool, args, evidence, evidence.arrived_from, decoded)
    end
    local rows = evidence and #M.evidence_rows(evidence) or 0
    if rows > 0 and (rows > 1 or strict) then
      return nil, M.routing_refusal(tool, args, evidence, decoded)
    end
    return nil, absent_answer(decoded, nil)
  end
  if owner == M.self_name() then
    local mine = absent_answer(decoded, owner)
    mine.note = 'this node is the WhatsApp account node (' .. owner .. ') but runs no ' .. M.COMPONENT
      .. ' component: start it here (wa services start ' .. M.COMPONENT .. ')'
    return nil, mine
  end
  return owner
end

-- ---------------------------------------------------------------- the wait: one send that answers
-- Operator decision (11/11): one `mcp_whatsapp_send` is enough. The message is still a job on the
-- account node's durable queue and still sent by the wa-whatsapp component - what changed is that the
-- tool no longer stops at the job id and leaves the outcome to a second call nobody is sure to make.
--
-- Every bound is a different reason and none of them is optional:
--   * `wait_s` (default 60, 0..300) is what the caller asked for; 0 queues and answers at once;
--   * the calling script's own remaining time, minus a margin, is what a wait may spend
--     (`ctx.codemode_deadline`, stamped by `lua/core/codemode.lua` from the same `timeout_ms` the
--     sandbox was given). The sandbox refuses an admission after its deadline, so a wait that spent it
--     would turn a queued message into a dead script - the one outcome worse than `pending`;
--   * stop, steer and turn cancel end the wait at once, and the answer is `pending` with the id: the
--     job is durable, nothing was lost, and nothing is sent twice.
--
-- What the loop does NOT do matters as much. It takes no lock and no queue lease and writes nothing: a
-- state read only asks the queue what it knows, so the worker on the account node keeps taking and
-- settling jobs while this sleeps (a job in `leased` is still the worker's, never ours). Across nodes
-- it is a series of short `mcp_whatsapp_send_status` calls, each far under the relay's ~45 s call
-- limit, with backoff from 0.5 s to 5 s - never one long call that a relay deadline could cut.
M.WAIT = { default_s = 60, max_s = 300, margin_s = 2, first_s = 0.5, cap_s = 5,
  -- How long a routed READ stays on one call while the ACCOUNT NODE's own queue finishes it. A read
  -- that answered would have come back at once; this only covers the owner being busy, and the answer
  -- at the end of it is the owner's own id (the same call reads the same job), never a local queue.
  read_s = 20 }
local FAILED_STATES = { failed = true, dead = true, expired = true }

local function clock_s() return tonumber(host.now()) or 0 end

--- How long this call has been waiting, to a tenth of a second.
local function waited_since(started)
  local seconds = clock_s() - started
  if seconds < 0 then seconds = 0 end
  return math.floor(seconds * 10 + 0.5) / 10
end

--- The seconds this call may wait: `wait_s`, capped at 300 and by the calling script's remaining time.
function M.wait_budget(requested, ctx)
  local wait_s = tonumber(requested)
  if wait_s == nil then wait_s = M.WAIT.default_s end
  if wait_s < 0 then wait_s = 0 end
  if wait_s > M.WAIT.max_s then wait_s = M.WAIT.max_s end
  local deadline = type(ctx) == 'table' and tonumber(ctx.codemode_deadline) or nil
  if deadline then
    local left = deadline - clock_s() - M.WAIT.margin_s
    if left < 0 then left = 0 end
    if left < wait_s then wait_s = left end
  end
  return wait_s
end

--- A routed READ: ask the account node, and answer within one bounded wait.
---
--- Reads follow the same route sends do (operator decision, 11/11; the read half measured missing on
-- 13/11). The answer is the owner's, unchanged, plus `served_by`/`asked_owner` - a refusal it makes
-- travels as it was, because it is the owner's decision. What the loop adds is only this: the owner's
-- OWN queue may legitimately be busy, and its `..._slow` answer names a job. So a slow owner is asked
-- again inside `M.WAIT.read_s` FOR THAT JOB (`__job`: a settled job releases its dedupe claim, so the same
-- arguments alone would queue a new one), and when that budget ends the model gets the owner's own answer
-- with the id and the one call that collects it - never a retry loop, and never a local job.
---
--- `ctx.remote_call`, `ctx.owner_catalog` and `ctx.whatsapp_wait.sleep` are the doors a test drives it
-- through; a real caller passes none of them.
function M.routed(owner, tool, args, ctx)
  local call = ctx and ctx.remote_call or nil
  local doors = type(ctx) == 'table' and type(ctx.whatsapp_wait) == 'table' and ctx.whatsapp_wait or {}
  local sleep = doors.sleep or function(seconds)
    if type(host.sleep) ~= 'function' then return false end
    return (pcall(host.sleep, math.max(0, math.floor(seconds * 1000))))
  end
  local budget = M.WAIT.read_s
  local deadline = type(ctx) == 'table' and tonumber(ctx.codemode_deadline) or nil
  if deadline then
    local left = deadline - clock_s() - M.WAIT.margin_s
    if left < budget then budget = math.max(0, left) end
  end
  local started, pause, asked = clock_s(), M.WAIT.first_s, 0
  local answer
  -- A NAMED JOB IS CONTINUED, NOT RE-ASKED (10/12, measured on openclaw: jobs 707..711 were the same contacts
  -- query, each answered in ~2 s and never read). Since 23/11 a settled job releases its dedupe claim, so
  -- re-sending the same arguments after the owner answered queues a NEW job every round. Once the owner
  -- names its job, the loop asks for that job (`__job`), which the owner's door settles
  -- (rust/wa-capabilities/src/whatsapp_query.rs ask_text_in).
  local ask = args
  while true do
    asked = asked + 1
    answer = M.forward(owner, tool.name, ask, call)
    if type(answer) ~= 'table' then return unreachable_answer(owner) end
    if answer.error == 'whatsapp_owner_unreachable' then
      -- The owner did not answer the call at all: that is a refusal, not a job to keep waiting on.
      return unreachable_answer(owner, answer.detail)
    end
    local slow = type(answer.error) == 'string' and answer.error:find('_slow$') ~= nil
    if not slow then break end
    if tonumber(answer.id) and (type(ask) ~= 'table' or ask.__job == nil) then
      ask = {}
      for key, value in pairs(type(args) == 'table' and args or {}) do ask[key] = value end
      ask.__job = tonumber(answer.id)
    end
    local left = budget - (clock_s() - started)
    if left <= 0 then break end
    local slept = sleep(math.min(pause, left))
    if slept == false then break end
    pause = math.min(pause * 2, M.WAIT.cap_s)
  end
  answer.asked_owner = owner
  answer.served_by = answer.served_by or owner
  if type(answer.error) == 'string' and answer.error:find('_slow$') then
    -- The account node's own queue is busy: its id is the handle, and a call that names it (`__job`) reads
    -- that job instead of asking again. Not an error, and not a local queue.
    answer.ok = true
    answer.state = 'pending'
    answer.waited_s = waited_since(started)
    answer.reads = asked
    answer.resume = tool.name .. ' with __job=' .. tostring(answer.id) .. ' (reads that job; the same arguments alone would ask again)'
    answer.note = 'the account node has not finished this read yet; ask again naming __job=' .. tostring(answer.id)
      .. ' - it reads that job on ' .. owner .. ', and nothing is queued on this node'
  end
  return checked_page(tool, args, answer)
end

--- Did the run ask us to stop? Stop, steer and cancellation are one answer: stop waiting now.
local function stop_reason(ctx, options)
  if options and options.cancelled then
    local ok, value = pcall(options.cancelled)
    if ok and value then return type(value) == 'string' and value or 'run_cancelled' end
  end
  if type(host.run_cancelled) == 'function' then
    local ok, raw = pcall(host.run_cancelled)
    if ok then
      local decoded_ok, decoded = pcall(json.decode, tostring(raw or ''))
      if decoded_ok and type(decoded) == 'table' and decoded.cancelled then return 'run_cancelled' end
    end
  end
  -- A steering message ends this turn, so the wait ends with it: `pending`, the id, and the steered
  -- turn resumes where this one stopped (the same fence `tools.dispatch` checks before a call).
  if type(ctx) == 'table' and type(ctx.steering_admit) == 'function' then
    local ok, admitted = pcall(ctx.steering_admit)
    if ok and admitted == false then return 'steering_waiting' end
  end
  return nil
end

--- The node that answers a job's state, as one function `read(id)`.
---
--- `owner` names that node when the caller already knows it (a routed send knows who queued the job).
--- Without one, this node asks itself first and resolves the account node on the first
--- `whatsapp_component_absent` - once, not once per read - and every answer carries `served_by`, so a
--- caller never has to guess who was asked.
function M.status_reader(owner, ctx)
  local tool = M.by_verb.send_status
  local call = ctx and ctx.remote_call or nil
  local resolved = owner
  return function(id)
    if resolved then
      local answer = M.forward(resolved, tool.name, { id = id }, call)
      -- A job queued on THIS node before sends were routed (job 7, 14/11) is not the owner's: when the
      -- owner holds no such id and this node's own queue does, that is the job asked about.
      if type(answer) == 'table' and answer.error == 'whatsapp_send_unknown_id' then
        local mine = M.invoke(tool, { id = id })
        if type(mine) == 'table' and mine.error == nil and type(mine.state) == 'string' then
          mine.served_by = M.self_name(); return mine
        end
      end
      return answer
    end
    local answer = M.invoke(tool, { id = id })
    if type(answer) ~= 'table' or answer.error ~= 'whatsapp_component_absent' then
      if type(answer) == 'table' and answer.served_by == nil then answer.served_by = M.self_name() end
      return answer
    end
    local discovered = (type(answer.owner) == 'string' and answer.owner ~= '' and answer.owner)
      or M.owner(ctx and ctx.owner_catalog or nil)
    if discovered == nil or discovered == M.self_name() then return answer end
    resolved = discovered
    return M.forward(resolved, tool.name, { id = id }, call)
  end
end

--- Wait for one queued job's terminal state and answer it.
---
--- `ok` is true whenever the call answered: `done` and `pending` and `failed` are all outcomes of a
--- message that was queued, and the model reads `state`/`reason`. `ok = false` is kept for the CALL
--- failing - a bad argument, an id this node never allocated, an owner that cannot be reached - because
--- a sandbox turns `ok:false` into a thrown Error and an outcome that arrived would then be lost in a
--- message string instead of being read as a value.
---
--- `read(id)` asks the node that allocated the job for its state and is the only thing this loop does.
--- `wait_s` is already bounded (`M.wait_budget`). `options` carries what a test needs to drive the loop
--- without a clock or a peer - `sleep`, `cancelled` - plus `ctx` and `served_by`, which a real caller
--- passes and a test may too.
function M.settle(id, wait_s, read, options)
  options = options or {}
  local sleep = options.sleep or function(seconds)
    if type(host.sleep) ~= 'function' then return false end
    return (pcall(host.sleep, math.max(0, math.floor(seconds * 1000))))
  end
  local started, reads, pause = clock_s(), 0, M.WAIT.first_s
  local last, reason = nil, nil
  local function who()
    if type(last) == 'table' and type(last.served_by) == 'string' and last.served_by ~= '' then return last.served_by end
    return options.served_by
  end
  local function pending()
    local answer = { ok = true, status = 202, state = 'pending', id = id, waited_s = waited_since(started), reads = reads,
      resume = 'mcp_whatsapp_send({id:' .. tostring(id) .. ', wait_s:' .. tostring(M.WAIT.default_s) .. '})',
      note = 'queued: the message is not lost - resume with the same tool and the id, which never sends again' }
    if type(last) == 'table' then
      if type(last.state) == 'string' then answer.queue_state = last.state end
      if last.attempts ~= nil then answer.attempts = last.attempts end
    end
    if reason then answer.reason = reason end
    if who() then answer.served_by = who() end
    if type(last) == 'table' and type(last.asked_owner) == 'string' then answer.asked_owner = last.asked_owner end
    -- Still waiting in the queue after the whole wait, never taken by the sender: say so and give the
    -- two honest moves (14/11: a send sat `queued` for ever and every read looked like progress).
    if answer.queue_state == 'queued' and (tonumber(answer.waited_s) or 0) >= 20 then
      answer.stuck = 'the sender has not picked this up in ' .. tostring(answer.waited_s) .. ' s. Wait more with the resume call, or stop it with mcp_whatsapp_send({cancel: ' .. tostring(id) .. '}). Do not send it again while it is queued: it would go out twice.'
    end
    return answer
  end
  while true do
    local stop = stop_reason(options.ctx, options)
    if stop then reason = stop; break end
    reads = reads + 1
    local answer = read(id)
    if type(answer) ~= 'table' then answer = { error = 'whatsapp_send_status_unreadable' } end
    last = answer
    local state = type(answer.state) == 'string' and answer.state or nil
    if answer.error == nil and state == 'done' then
      -- status 200 + message_id is the whole proof (operator 14/11: "success + message_id is enough";
      -- a model that had `done` and a message id still spent eight calls looking for its own message).
      pcall(function() dofile('lua/core/feature_record.lua').real('whatsapp-send', { detail = 'transport_accepted' }) end)
      local done = { ok = true, status = 200, state = 'done', id = id, message_id = answer.message_id,
        waited_s = waited_since(started), reads = reads }
      if answer.attempts ~= nil then done.attempts = answer.attempts end
      -- READ YOUR WRITES (23/11): the component says whether the message it just sent is in the history a
      -- read answers from. Carried through, so nobody confirms a delivery by searching the text back.
      if type(answer.in_history) == 'boolean' then done.in_history = answer.in_history end
      if type(answer.in_history_note) == 'string' then done.in_history_note = answer.in_history_note end
      if who() then done.served_by = who() end
      if type(answer.asked_owner) == 'string' then done.asked_owner = answer.asked_owner end
      return done
    end
    if answer.error == nil and state and FAILED_STATES[state] then
      local failed = { ok = true, status = 500, state = 'failed', id = id, reason = answer.reason or state,
        waited_s = waited_since(started), reads = reads }
      if answer.attempts ~= nil then failed.attempts = answer.attempts end
      if who() then failed.served_by = who() end
      if type(answer.asked_owner) == 'string' then failed.asked_owner = answer.asked_owner end
      return failed
    end
    if answer.error then
      reason = tostring(answer.error)
      -- An id the account node never allocated will not settle by being asked again: that is a refusal,
      -- and it says so instead of pretending this wait is still running.
      if reason == 'whatsapp_send_unknown_id' then
        local failed = { ok = false, state = 'failed', id = id, error = reason, reason = reason,
          waited_s = waited_since(started), reads = reads,
          note = 'the account node holds no job with this id: it was never queued there, or it settled and its record was swept (done jobs are kept 1 h, failed 7 days). Nothing is queued under it now.' }
        if who() then failed.served_by = who() end
        return failed
      end
      break
    end
    if not state then
      -- An answer with no state word is not a state: report it instead of sleeping on a guess.
      reason = 'whatsapp_send_status_unreadable'
      break
    end
    local left = wait_s - (clock_s() - started)
    if left <= 0 then break end
    sleep(math.min(pause, left))
    pause = math.min(pause * 2, M.WAIT.cap_s)
  end
  return pending()
end

--- The reader a wait on a DRAFT uses: one `status` read of the approval record, on the node that
--- holds it. `owner` is the node the send already learned (a routed send knows it); nil asks this node
--- and routes on the first `whatsapp_component_absent`, the way `status_reader` does for a job.
function M.draft_reader(owner, ctx)
  local call = ctx and ctx.remote_call or nil
  local resolved = owner
  return function(handle)
    local asked = { action = 'status', draft = handle }
    if resolved then return M.forward(resolved, 'mcp_whatsapp_approve', asked, call) end
    local answer = M.invoke({ capability = 'whatsapp_approve', request = function(args) return args end }, asked)
    if type(answer) ~= 'table' or answer.error ~= 'whatsapp_component_absent' then return answer end
    local discovered = (type(answer.owner) == 'string' and answer.owner ~= '' and answer.owner)
      or M.owner(ctx and ctx.owner_catalog or nil)
    if discovered == nil or discovered == M.self_name() then return answer end
    resolved = discovered
    return M.forward(resolved, 'mcp_whatsapp_approve', asked, call)
  end
end

--- Wait for one DRAFT's decision and answer it in the send tool's own shape.
---
--- This is `M.settle` over a draft instead of a job, and the difference is the one thing an operator
--- wanted: a draft has three terminal answers, not two - `done` (sent, unchanged or with the
--- operator's text), `rejected` (with the note, and nothing was sent) and `cancelled`. A `sent` draft
--- whose job has not come back yet keeps waiting, exactly as a queued job does, because the message id
--- is what the agent is waiting for. The text of an edited message is in the answer: the operator's
--- correction is the point of the feature, not a secret.
function M.settle_draft(handle, wait_s, read, options)
  options = options or {}
  local sleep = options.sleep or function(seconds)
    if type(host.sleep) ~= 'function' then return false end
    return (pcall(host.sleep, math.max(0, math.floor(seconds * 1000))))
  end
  local started, reads, pause = clock_s(), 0, M.WAIT.first_s
  local last, reason = nil, nil
  local function who()
    if type(last) == 'table' and type(last.served_by) == 'string' and last.served_by ~= '' then return last.served_by end
    return options.served_by
  end
  local function resume_call()
    return 'mcp_whatsapp_send({draft:"' .. tostring(handle) .. '", wait_s:' .. tostring(M.WAIT.default_s) .. '})'
  end
  local function pending()
    local answer = { ok = true, state = 'pending', draft = handle, approval = 'waiting',
      waited_s = waited_since(started), reads = reads, resume = resume_call(),
      note = 'waiting for the operator: nothing was sent. Resume with the same tool and the draft, which never sends anything.' }
    if type(last) == 'table' and type(last.draft) == 'table' then
      answer.chat = last.draft.chat
      if last.draft.state ~= nil then answer.draft_state = last.draft.state end
    end
    if reason then answer.reason = reason end
    if who() then answer.served_by = who() end
    return answer
  end
  while true do
    local stop = stop_reason(options.ctx, options)
    if stop then reason = stop; break end
    reads = reads + 1
    local answer = read(handle)
    if type(answer) ~= 'table' then answer = { error = 'whatsapp_approve_unreadable' } end
    last = answer
    local draft = type(answer.draft) == 'table' and answer.draft or nil
    local state = draft and type(draft.state) == 'string' and draft.state or nil
    if answer.ok == false or draft == nil then
      -- An unknown handle will not settle by being asked again.
      return { ok = false, state = 'failed', draft = handle,
        error = tostring(answer.error or 'whatsapp_approve_unreadable'),
        waited_s = waited_since(started), reads = reads,
        note = 'the node that holds the account has no draft under this handle' }
    end
    if state == 'sent' and type(draft.message_id) == 'string' and draft.message_id ~= '' then
      local done = { ok = true, state = 'done', outcome = draft.outcome or 'unchanged', draft = handle,
        id = draft.job, message_id = draft.message_id, chat = draft.chat,
        waited_s = waited_since(started), reads = reads }
      if draft.outcome == 'edited' then
        done.text = draft.final
        done.note = 'the operator edited this draft before sending it: this is the text that was sent'
      else
        done.note = 'the operator sent this draft unchanged'
      end
      if who() then done.served_by = who() end
      return done
    end
    if state == 'rejected' or state == 'cancelled' or state == 'failed' then
      local settled = { ok = true, state = state, outcome = draft.outcome or state, draft = handle,
        chat = draft.chat, waited_s = waited_since(started), reads = reads }
      if type(draft.note) == 'string' and draft.note ~= '' then settled.note = draft.note end
      if state == 'rejected' then
        settled.note = settled.note or 'the operator rejected this draft: nothing was sent'
      elseif state == 'cancelled' then
        settled.note = settled.note or 'the draft was cancelled: nothing was sent'
      end
      if who() then settled.served_by = who() end
      return settled
    end
    local left = wait_s - (clock_s() - started)
    if left <= 0 then break end
    sleep(math.min(pause, left))
    pause = math.min(pause * 2, M.WAIT.cap_s)
  end
  return pending()
end

--- The options one wait runs with: `ctx` (stop, steer and the script's own deadline are read from it)
--- plus the two doors a test needs to drive the loop without a clock - `ctx.whatsapp_wait.sleep` and
--- `ctx.whatsapp_wait.cancelled`, the same kind of door `ctx.remote_call` and `ctx.owner_catalog` are.
local function wait_options(ctx, served_by, mode)
  local doors = type(ctx) == 'table' and type(ctx.whatsapp_wait) == 'table' and ctx.whatsapp_wait or {}
  return { ctx = ctx, served_by = served_by, sleep = doors.sleep, cancelled = doors.cancelled, ['until'] = mode }
end

--- Wait for several queued jobs in ONE call, and answer one entry per id in the order asked.
---
--- This is `M.settle` over a list: same budget (`wait_s` bounds the whole call, not each id), same
--- backoff, same stop, and the same one-state-read thing to do per round - never a lock, never a lease.
--- `until = 'any'` answers as soon as one job is done or failed and leaves the rest `pending` with their
--- ids; the default (`'all'`) returns when every one is terminal or the wait ends. An id this node never
--- allocated is answered as `failed` for that entry alone: one bad id in a batch must not hide the
--- outcome of the other nine.
function M.settle_many(ids, wait_s, read, options)
  options = options or {}
  local sleep = options.sleep or function(seconds)
    if type(host.sleep) ~= 'function' then return false end
    return (pcall(host.sleep, math.max(0, math.floor(seconds * 1000))))
  end
  local started, reads, pause = clock_s(), 0, M.WAIT.first_s
  local entries, terminal = {}, {}
  for index, id in ipairs(ids) do
    entries[index] = { ok = true, state = 'pending', id = id, waited_s = 0,
      resume = 'mcp_whatsapp_send({id:' .. tostring(id) .. ', wait_s:' .. tostring(M.WAIT.default_s) .. '})' }
  end
  local function count()
    local total = 0
    for index = 1, #ids do if terminal[index] then total = total + 1 end end
    return total
  end
  local function finish(reason)
    local remaining = {}
    for index, id in ipairs(ids) do
      local entry = entries[index]
      entry.waited_s = waited_since(started)
      if not terminal[index] then
        remaining[#remaining + 1] = id
        if reason then entry.reason = reason end
      end
    end
    local all = #remaining == 0
    local answer = { ok = true, state = all and 'settled' or 'pending',
      ['until'] = options['until'] or 'all', ids = ids, results = entries, waited_s = waited_since(started), reads = reads }
    if not all then
      answer.pending_ids = remaining
      answer.resume = 'mcp_whatsapp_send({ids:{' .. table.concat(remaining, ',') .. '}, wait_s:'
        .. tostring(M.WAIT.default_s) .. '})'
      if reason then answer.reason = reason end
    end
    if options.served_by then answer.served_by = options.served_by end
    return answer
  end
  while true do
    local stop = stop_reason(options.ctx, options)
    if stop then return finish(stop) end
    for index, id in ipairs(ids) do
      if not terminal[index] then
        reads = reads + 1
        local answer = read(id)
        if type(answer) ~= 'table' then answer = { error = 'whatsapp_send_status_unreadable' } end
        local entry = entries[index]
        if type(answer.served_by) == 'string' and answer.served_by ~= '' then entry.served_by = answer.served_by end
        if type(answer.asked_owner) == 'string' then entry.asked_owner = answer.asked_owner end
        if answer.attempts ~= nil then entry.attempts = answer.attempts end
        local state = type(answer.state) == 'string' and answer.state or nil
        if answer.error == nil and state == 'done' then
          entry.state, entry.message_id, terminal[index] = 'done', answer.message_id, true
          if type(answer.in_history) == 'boolean' then entry.in_history = answer.in_history end
          if type(answer.in_history_note) == 'string' then entry.in_history_note = answer.in_history_note end
        elseif answer.error == nil and state and FAILED_STATES[state] then
          entry.state, entry.reason, terminal[index] = 'failed', answer.reason or state, true
        elseif answer.error then
          if tostring(answer.error) == 'whatsapp_send_unknown_id' then
            entry.state, entry.ok, entry.error, entry.reason, terminal[index] = 'failed', false,
              'whatsapp_send_unknown_id', 'whatsapp_send_unknown_id', true
            entry.note = 'the account node holds no job with this id: it was never queued there, or it settled and its record was swept (done jobs are kept 1 h, failed 7 days). Nothing is queued under it now.'
          else
            -- One id's unreadable answer does not end the others' wait: it stays pending with its reason.
            entry.reason = tostring(answer.error)
            entry.queue_state = nil
          end
        elseif not state then
          entry.reason = 'whatsapp_send_status_unreadable'
        elseif type(answer.state) == 'string' then
          entry.queue_state = answer.state
        end
      end
    end
    local total = count()
    if total == #ids then return finish(nil) end
    if options['until'] == 'any' and total > 0 then return finish(nil) end
    local left = wait_s - (clock_s() - started)
    if left <= 0 then return finish(nil) end
    sleep(math.min(pause, left))
    pause = math.min(pause * 2, M.WAIT.cap_s)
  end
end

--- `mcp_whatsapp_send`: two shapes, one tool.
---
---   {chat, text, reply_to?, mentions?, wait_s?}  queue the message, then wait for its outcome;
---   {id, wait_s?} or {ids:[...], until?, wait_s?}  wait for jobs an earlier call answered - never sends.
---
--- The id is the handle, and that is what makes this safe to repeat: a resume touches no queue at all,
--- and a repeated chat+text+reply_to is deduped into the job it already queued (`wa-queue` `dedupe`), so
--- a timeout, a retry of it and a dropped connection all end on the same one message.
function M.send(args, ctx)
  args = args or {}
  local wait_s = M.wait_budget(args.wait_s, ctx)
  local mode = args['until']
  if mode ~= nil and mode ~= 'all' and mode ~= 'any' then
    return { ok = false, error = 'whatsapp_send_bad_until', effect = 'none',
      note = 'until is "all" (the default: wait for every id) or "any" (answer as soon as one is done or failed)' }
  end
  if args.ids ~= nil then
    local ids = {}
    if type(args.ids) ~= 'table' then
      return { ok = false, error = 'whatsapp_send_bad_ids', effect = 'none',
        note = 'ids is a list of 1..20 job ids a previous mcp_whatsapp_send answered; a resume sends nothing' }
    end
    for _, item in ipairs(args.ids) do
      local id = tonumber(item)
      if not id or id < 1 then
        return { ok = false, error = 'whatsapp_send_bad_ids', effect = 'none',
          note = 'ids holds job ids (whole numbers >= 1) and nothing else; a resume sends nothing' }
      end
      ids[#ids + 1] = id
    end
    if #ids == 0 or #ids > 20 then
      return { ok = false, error = 'whatsapp_send_bad_ids', effect = 'none',
        note = 'ids holds 1..20 job ids; ask again with the ids a previous send answered' }
    end
    if args.chat ~= nil or args.text ~= nil then
      return { ok = false, error = 'whatsapp_send_id_or_message', effect = 'none',
        note = 'with ids this call only waits: pass chat+text to send a message, or ids alone to resume a wait' }
    end
    -- A resume asks the node that queued the job - the account node, as the send did (14/11: a resume
    -- that asked this node first read ITS queue, where the same number is another job or none).
    return M.settle_many(ids, wait_s, M.status_reader(M.route(ctx), ctx), wait_options(ctx, M.self_name(), mode))
  end
  if args.id ~= nil then
    local id = tonumber(args.id)
    if not id then
      return { ok = false, error = 'whatsapp_send_bad_id', effect = 'none',
        note = 'id is the job id a previous mcp_whatsapp_send answered; a resume sends nothing' }
    end
    if args.chat ~= nil or args.text ~= nil then
      return { ok = false, error = 'whatsapp_send_id_or_message', effect = 'none',
        note = 'with an id this call only waits: pass chat+text to send a message, or id alone to resume a wait' }
    end
    return M.settle(id, wait_s, M.status_reader(M.route(ctx), ctx), wait_options(ctx, M.self_name()))
  end
  if args.cancel ~= nil then
    local id = tonumber(args.cancel)
    if not id or id < 1 or args.chat ~= nil or args.text ~= nil or args.id ~= nil or args.ids ~= nil then
      return { ok = false, error = 'whatsapp_send_bad_cancel', effect = 'none',
        note = 'cancel is the id of a queued send, alone: mcp_whatsapp_send({cancel: <id>})' }
    end
    local request = { id = id, cancel = true, reason = 'cancelled from ' .. tostring(M.self_name()) }
    local owner = M.route(ctx)
    local tool = M.by_verb.send_status
    local answer = owner and M.forward(owner, tool.name, request, ctx and ctx.remote_call or nil) or M.invoke(tool, request)
    -- The same fallback as a resume: a job left in this node's own queue is cancelled here.
    if owner and type(answer) == 'table' and answer.error == 'whatsapp_send_unknown_id' then
      local mine = M.invoke(tool, request)
      if type(mine) == 'table' and mine.error ~= 'whatsapp_send_unknown_id' and mine.error ~= 'whatsapp_component_absent' then
        answer = mine; owner = nil
      end
    end
    if type(answer) == 'table' and answer.served_by == nil then answer.served_by = owner or M.self_name() end
    return answer
  end
  if args.draft ~= nil then
    -- The resume form of a GATED send (docs/APPROVE.md): nothing was queued, a draft is waiting, and
    -- this call only reads what the operator did. It can never send - the decision is theirs.
    local handle = tostring(args.draft)
    if args.chat ~= nil or args.text ~= nil or args.id ~= nil or args.ids ~= nil then
      return { ok = false, error = 'whatsapp_send_id_or_message', effect = 'none',
        note = 'with a draft this call only waits: pass chat+text to send a message, or draft alone to resume a wait' }
    end
    return M.settle_draft(handle, wait_s, M.draft_reader(nil, ctx), wait_options(ctx, M.self_name()))
  end
  if args.chat == nil and args.text == nil then
    return { ok = false, error = 'whatsapp_send_chat_text_required', effect = 'none',
      note = 'send a message with chat+text, or resume a wait with the id a previous send answered' }
  end
  local tool = M.by_verb.send
  -- The same decision every other verb takes first (M.call): the fleet says which node holds the account,
  -- and a node that does not hold it never queues locally. 14/11: node work accepted a send into its own
  -- outbox (job 7, served_by work) because its local call did not answer component_absent - and nothing on
  -- work sends WhatsApp, so the message waited forever.
  -- A SEND IS FORWARDED ONLY TO A NODE THAT SAYS IT HOLDS THE ACCOUNT (review 23/11, MUST 1): the node the
  -- deploy declared, or the one whose own connector answers `whatsapp_account = true`. Weak evidence - a
  -- peer that merely admits the nine verbs, a roster line - may route a read; for a message it is a guess,
  -- and a guess is refused here, with the candidates and the call to make, before anything is queued.
  local owner, evidence = M.route(ctx, true)
  if owner == nil and evidence then
    if evidence.arrived_from then return M.arrival_refusal(tool, args, evidence, evidence.arrived_from, nil) end
    if #M.evidence_rows(evidence) > 0 then return M.routing_refusal(tool, args, evidence, nil) end
  end
  local queued = owner == nil and M.invoke(tool, args) or { error = 'whatsapp_component_absent' }
  local discarded, discard_failed = nil, nil
  if owner == nil and type(queued) == 'table' and not M.holds_account() then
    -- A JOB ON A NODE WHERE NOTHING RUNS THE COMPONENT IS NEVER SENT (reads: 13/11; sends: #99). The
    -- capability can still write one - its registry has not caught up, or this process is not the serving
    -- node - so the decision is taken again here: when the fleet names the account node, the same
    -- chat+text+reply_to is asked there (it is the dedupe key, so it cannot become two messages) and the
    -- local job is named as discarded instead of left for a worker that does not exist.
    local stalled = queued.error == 'whatsapp_component_absent'
      or (type(queued.error) == 'string' and queued.error:find('_slow$') ~= nil)
      or (queued.id ~= nil and queued.state == 'pending')
    if stalled then
      local found, refusal = route_owner(queued, ctx, tool, args, true)
      if found then
        -- The local job is CANCELLED, not merely renamed: a job left in this queue would go out from here
        -- too if the component were started, which is a second message from a second node.
        if queued.id ~= nil then discarded, discard_failed = M.discard_local(queued.id) end
        owner, queued = found, { error = 'whatsapp_component_absent' }
      elseif queued.error ~= 'whatsapp_component_absent' then
        -- Nowhere to route to, and this node queued anyway: that is not a message that was sent, and it is
        -- not a queue to sit on either. Both facts, plus the exact call that reaches the account node.
        queued.effect = queued.effect or 'unknown'
        queued.note = tostring(queued.note or '') .. ' this node runs no ' .. M.COMPONENT
          .. ' component, so nothing here sends that job'
          .. ((type(refusal) == 'table' and type(refusal.candidates) == 'table' and refusal.candidates[1]
            and (': the fleet names ' .. refusal.candidates[1].name .. ' - ask it with '
              .. refusal.candidates[1].call))
            or ': set WASM_AGENT_WHATSAPP_OWNER here, or enable the component where the account is')
        return queued
      end
    end
  end
  if queued.error == 'whatsapp_component_absent' then
    if owner == nil then
      local refusal
      owner, refusal = route_owner(queued, ctx, tool, args)
      if not owner then return refusal end
    end
    -- One short remote call, not one long one: the account node queues and answers at once
    -- (`wait_s = 0`), and the wait itself is this node asking for the state, one short read at a time.
    local request = tool.request(args)
    request.wait_s = 0
    queued = M.forward(owner, tool.name, request, ctx and ctx.remote_call or nil)
    if queued.error == 'whatsapp_owner_unreachable' then
      -- The owner may have queued it: a lost answer is not a lost message. The dedupe key is what makes
      -- the retry safe - the same chat+text+reply_to is the same job, so it cannot become a second send.
      queued.effect = 'unknown'
      queued.note = 'the account node did not answer: the message may be queued on ' .. owner
        .. ' - repeating the same chat+text+reply_to is safe, it is the same job'
      return queued
    end
    queued.asked_owner = owner
  end
  -- `discarded_job` ONLY when the queue said it took the job out (M.discard_local); when the cancel did not
  -- answer the job may still go out from this node, and the answer says that instead of a word that would be
  -- a guess. THE ATTACHMENT IS THE LAST STEP: the answer a caller sees is the one the WAIT produces (or the
  -- owner's own), not the queueing answer three lines above, so a field set there would be lost.
  local function with_discard(answer)
    if type(answer) ~= 'table' then return answer end
    if discarded ~= nil then answer.discarded_job = discarded end
    if discard_failed ~= nil then
      answer.discard_failed = discard_failed
      answer.note = tostring(answer.note or '') .. ' this node had queued the same message as job '
        .. tostring(discard_failed.id) .. ' and the cancel did not answer (' .. tostring(discard_failed.error)
        .. '): if ' .. M.COMPONENT .. ' is started on this node that job may still be sent - cancel it with '
        .. 'mcp_whatsapp_send({cancel=' .. tostring(discard_failed.id) .. '})'
    end
    return answer
  end
  if queued.error then return with_discard(queued) end
  if queued.state == 'pending' and type(queued.draft) == 'string' then
    -- The approval gate stopped it before anything was queued: the handle is the draft, and the wait
    -- follows that instead of a job id. `asked_owner` stays on the answer so a caller on another node
    -- still learns which node holds the draft.
    return with_discard(M.settle_draft(queued.draft, wait_s, M.draft_reader(owner or queued.asked_owner, ctx),
      wait_options(ctx, owner or M.self_name())))
  end
  local id = tonumber(queued.id) or queued.id
  if id == nil then
    return with_discard({ ok = false, error = 'whatsapp_send_no_id', effect = 'unknown',
      detail = tostring(queued.note or 'the account node answered no job id') })
  end
  return with_discard(M.settle(id, wait_s, M.status_reader(owner, ctx), wait_options(ctx, owner or M.self_name())))
end

--- The hidden compatibility alias: `mcp_whatsapp_send({id})` and no wait - one state read, answered with
--- the same `pending`/`done`/`failed` shape the send itself gives. No catalogue or guidance offers it;
--- a script written before a send answered its own outcome keeps working through it.
function M.status(args, ctx)
  args = args or {}
  local id = tonumber(args.id)
  if not id then return { ok = false, error = 'whatsapp_send_id_required', effect = 'none' } end
  return M.settle(id, 0, M.status_reader(nil, ctx), wait_options(ctx, M.self_name()))
end

--- One call. `name` is the exact callable name, or the bare verb (dispatch passes the name).
function M.call(name, args, ctx)
  local tool = M.tool(name) or (type(name) == 'string' and M.by_verb[name]) or nil
  if not tool then
    -- A retired name is answered before any rename: it has no replacement inside this surface, and the
    -- sentence says where the send went (`M.RETIRED`).
    local retired = M.retired_name(name)
    if retired then
      return { ok = false, error = 'whatsapp_tool_retired', use = 'mcp_whatsapp_send', effect = 'none',
        note = retired, retired = retired }
    end
    local renamed = M.renamed(name)
    if renamed then
      return { ok = false, error = 'whatsapp_tool_renamed', use = renamed, effect = 'none',
        note = tostring(name) .. ' is not a WhatsApp tool any more: call ' .. renamed .. ' (one surface, every node)' }
    end
    return { ok = false, error = 'unknown_tool:' .. tostring(name), effect = 'none' }
  end
  args = args or {}
  -- A chat NAME works wherever a read takes a chat (14/11: search refused "Laura - Sumerbol Comercial
  -- Bazar" and the model spent two calls finding the JID). The name is resolved once through contacts -
  -- of equal names the chat talked to last - and the answer says which chat it became. A send stays
  -- exact-JID only: a guessed recipient is the one mistake a read cannot make.
  -- `read` is not here: the component resolves a name itself (one pathway). A bare number is not a
  -- name either - it keeps the exact-JID refusal the schema states.
  local NAMED = { search = true, message = true, reactions = true, media = true, download = true, backfill = true }
  if NAMED[tool.verb] and type(args.chat) == 'string' and args.chat ~= '' and not args.chat:find('@', 1, true)
      and not args.chat:match('^[%d%s%+%-%(%)]+$') then
    local lookup = M.call('contacts', { q = args.chat, limit = 5 }, ctx)
    if type(lookup) ~= 'table' or type(lookup.chat) ~= 'string' or lookup.chat == '' then
      return { ok = false, error = 'whatsapp_chat_not_found', status = 404, effect = 'none', asked = args.chat,
        candidates = type(lookup) == 'table' and lookup.candidates or nil,
        note = 'no chat in the index carries that name: ask mcp_whatsapp_contacts({q}) for what it knows, or pass the exact JID' }
    end
    local resolved = {}
    for key, value in pairs(args) do resolved[key] = value end
    resolved.chat = lookup.chat
    local answer = M.call(name, resolved, ctx)
    if type(answer) == 'table' then
      answer.resolved_chat = { asked = args.chat, chat = lookup.chat, picked = lookup.picked }
    end
    return answer
  end
  -- A SEND to a chat that is a NAME is refused, and the refusal carries the candidates: the tool never
  -- picks a recipient (a read may, a send may not), but a model told only "not an exact JID" guesses a
  -- number - which is the mistake this answers (whatsapp-index-heals-itself P2.4). Nothing is queued, so
  -- the one forbidden thing (a message to the wrong person) cannot happen here either.
  if tool.verb == 'send' and type(args.chat) == 'string' and args.chat ~= '' and not args.chat:find('@', 1, true)
      and not args.chat:match('^[%d%s%+%-%(%)]+$') then
    local lookup = M.call('contacts', { q = args.chat, limit = 5 }, ctx)
    local candidates = type(lookup) == 'table' and lookup.candidates or nil
    local any = type(candidates) == 'table' and #candidates > 0
    return { ok = false, error = any and 'whatsapp_send_chat_ambiguous' or 'whatsapp_send_chat_not_found',
      status = any and 409 or 404, effect = 'none', asked = args.chat, candidates = candidates,
      note = any
        and 'a name is not a recipient: pick the chat you mean from candidates and send to its exact JID'
        or 'no chat in the index carries that name: ask mcp_whatsapp_contacts({q}) for what it knows, or pass the exact JID' }
  end
  -- Two verbs are more than one capability call: a send queues and then waits for its outcome in the
  -- same step, and the hidden alias is that resume with no wait (operator decision, 11/11).
  if tool.verb == 'send' then return M.send(args, ctx) end
  if tool.verb == 'send_status' then return M.status(args, ctx) end
  -- Every verb, read or effect, is the account node's question to answer, and WHICH node that is comes
  -- from the fleet, not from what this node's capability happens to answer (13/11): a read asked here
  -- used to enqueue a durable job on a node with no worker, and the model read the same queued id until
  -- it gave up (session b393f280). The decision is therefore taken first, and a node that does not hold
  -- the account never asks itself at all.
  local owner, evidence = M.route(ctx)
  if owner == nil and evidence then
    -- A call that ARRIVED from a peer is answered or refused HERE: forwarding it again on the strength of
    -- a list is what turns two nodes without the component into a loop (M.arrival_refusal), and it queues
    -- nothing. Two nodes claiming the account, or two that can answer it, are refused BEFORE this node's
    -- own capability is asked, so nothing is written to a queue here (a job nothing can settle was exactly
    -- the 22/11 failure).
    if evidence.arrived_from then
      return M.arrival_refusal(tool, args, evidence, evidence.arrived_from, nil)
    end
    if #M.evidence_rows(evidence) > 1 then return M.routing_refusal(tool, args, evidence, nil) end
  end
  if owner ~= nil then return M.routed(owner, tool, args, ctx) end
  local decoded = M.invoke(tool, args)
  if decoded.error == 'whatsapp_component_absent' then
    -- This node runs no component. Its own refusal already carries the two facts a caller needs (which
    -- component, and whether anybody was told to serve it), so the fleet is asked once and the question
    -- takes a hop when a holder is known; when none is, that refusal travels - and it is NOT a queue:
    -- nothing was written.
    local found, refusal = route_owner(decoded, ctx, tool, args)
    if not found then return refusal end
    return M.routed(found, tool, args, ctx)
  end
  if type(decoded.error) == 'string' and decoded.error:find('_slow$') and not M.holds_account() then
    -- The one case left: the capability queued a local job on a node that runs no component (a stale
    -- registry, a component that died between the check and the call). When the fleet names the account
    -- node, that job is durable and unsettleable here, so it is never the answer: route the same
    -- question, and say which local job was discarded instead of leaving it for nobody. When the fleet
    -- names nobody, this process may simply not be the serving node (a CLI or a `WA_SCRIPT` run has no
    -- registry of its own), so the local answer stands - it names its job, and the same call reads it.
    local found, why = route_owner(decoded, ctx, tool, args)
    -- A READ job cannot be cancelled through the queue's cancel call: that request is the OUTBOX's, and
    -- rust/wa-capabilities/src/whatsapp_send.rs (the `cancel` branch) answers `whatsapp_send_unknown_id`
    -- for any other queue. So it is named as what it is - a job LEFT in this node's queue, which no worker
    -- here settles - and never as "discarded", which would be a claim this node cannot make.
    local function left_job(answer)
      if decoded.id == nil or type(answer) ~= 'table' then return answer end
      answer.left_job = decoded.id
      answer.note = tostring(answer.note or '') .. ' this node queued the same read as job '
        .. tostring(decoded.id) .. '; nothing here settles it, and the account node answers the same call'
      return answer
    end
    if found ~= nil and found ~= M.self_name() then
      return left_job(M.routed(found, tool, args, ctx))
    end
    if type(why) == 'table' and type(why.candidates) == 'table' and #why.candidates > 0 then
      -- The fleet names nodes that can answer (or that claim the account): that refusal is a better
      -- answer than a local job nobody here can settle, and it carries the call to make.
      return left_job(why)
    end
    -- Nobody in this fleet says it holds the account, so there is nowhere to route to - and this
    -- process may not even be the serving node. The local answer stands (it names its job and the same
    -- call reads it), and it says the one thing the model still needs: if this is not the account node,
    -- nothing here will settle that job, so do not sit on it.
    decoded.note = tostring(decoded.note or '') .. ' no node in this fleet says it runs ' .. M.COMPONENT
      .. ': if this is not the node that holds the account, nothing here settles that job (set '
      .. 'WASM_AGENT_WHATSAPP_OWNER on this node, or enable the component where the account is)'
    return decoded
  end
  return decoded
end

return M

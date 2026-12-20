-- File mechanics only. Fresh bytes are read on every call; only their line index is cached.
local json=dofile('lua/vendor/json.lua')
local output=dofile('lua/core/pure.lua')('lua/core/tool_output.lua')
local M={}
local cache,order,weight={}, {},0
local hits,builds,fallbacks=0,0,0
local VERSION='line-index-v1:lf-preserve-cr'
function M.cache_stats() return {entries=#order,index_bytes_estimate=weight,hits=hits,builds=builds,fallbacks=fallbacks,version=VERSION} end
local function index(text,hash)
  local key=VERSION..':'..hash
  if cache[key] then hits=hits+1;return cache[key] end
  builds=builds+1
  local starts={}
  if #text>0 then
    starts[1]=1
    for at in text:gmatch('()\n') do
      if at<#text then
        if #starts>=131072 then return nil end -- Do not build an unbounded index before deciding not to cache it.
        starts[#starts+1]=at+1
      end
    end
  end
  -- Bound both entries and approximate index storage. Never cache file contents or outcomes.
  local size=#starts*16
  if size<=2*1024*1024 then
    while #order>=16 or weight+size>2*1024*1024 do
      local old=table.remove(order,1);weight=weight-#cache[old]*16;cache[old]=nil
    end
    cache[key]=starts;order[#order+1]=key;weight=weight+size
  end
  return starts
end
local function integer(n,default,maximum)
  if n==nil then return default end
  if type(n)~='number' or n<1 or n%1~=0 or n>maximum then return nil end
  return n
end

-- THE OTHER NAMES MODELS ALREADY KNOW (22/11). Every harness spells the same two arguments its own
-- way, so a model that learned one writes that spelling here first: the turn note this change answers
-- is `tools.edit` refusing `old_string`/`new_string` with `unsupported_edit_option` and the round
-- spent on the refusal instead of on the edit. A well-known name is mapped AT THE DOOR, and the mapped
-- call then meets exactly the checks it would have met - one occurrence, the anchor fence, the version -
-- so this is tolerance in what a call may be CALLED, never in what it may DO.
--
-- Why not in the schema: the schema is the prompt prefix. A synonym declared there costs every session
-- its cached context, and it advertises four spellings of one argument to a model that needs one.
--
-- A call that sends BOTH spellings is refused by name (`argument_alias_conflict`): two values for one
-- argument is a question this code must not answer by picking one.
local ALIASES = {
  read  = { { 'file_path', 'path' } },
  write = { { 'file_path', 'path' } },
  edit  = { { 'file_path', 'path' }, { 'old_string', 'old_text' }, { 'new_string', 'new_text' } },
}
-- The fields one replacement inside `edits` accepts, mapped the same way. Kept apart from ALIASES
-- because an item carries no path, and a top-level pair is not an item.
local EDIT_ITEM_ALIASES = { { 'old_string', 'old_text' }, { 'new_string', 'new_text' } }
local function rename_fields(args, pairs_, tool)
  if type(args) ~= 'table' or type(pairs_) ~= 'table' then return args, nil end
  for _, pair in ipairs(pairs_) do
    local alias, argument = pair[1], pair[2]
    if args[alias] ~= nil then
      if args[argument] ~= nil then
        return nil, { error = 'argument_alias_conflict', argument = argument, alias = alias,
          message = '`' .. tool .. '` was sent both `' .. argument .. '` and its synonym `' .. alias
            .. '`, so which value to use is not decidable.',
          fix = 'send `' .. argument .. '` once and drop `' .. alias .. '`; nothing was changed.',
          input = alias .. ' and ' .. argument }
      end
      args[argument] = args[alias]
      args[alias] = nil
    end
  end
  return args, nil
end
-- A well-known spelling for one of this tool's arguments becomes that argument, or the call is refused
-- by name. Idempotent: the mapping leaves no alias key behind, so the dispatcher mapping and then the
-- module mapping are one mapping.
function M.accept_names(tool, args) return rename_fields(args, ALIASES[tool], tool) end
M.EDIT_ITEM_ALIASES = EDIT_ITEM_ALIASES

-- A read selection is a stateless receipt, not a set of coordinates for the model to edit.
-- The binding catches a changed field before it can become a different source range; the file
-- version and selected-content digest are checked again against fresh bytes at edit time.
local RECEIPT_TAG='sel1'
local function selection_receipt(path,version,start_byte,end_byte,start_line,end_line,content_sha)
  local fields=table.concat({RECEIPT_TAG,host.sha256(path),version,tostring(start_byte),
    tostring(end_byte),tostring(start_line),tostring(end_line),content_sha},':')
  return fields..':'..host.sha256(fields..'\0'..path)
end

local function parse_selection_receipt(receipt,path)
  local tag,path_sha,version,start_byte,end_byte,start_line,end_line,content_sha,binding=
    receipt:match('^([^:]+):([^:]+):([^:]+):([^:]+):([^:]+):([^:]+):([^:]+):([^:]+):([^:]+)$')
  local function digest(value) return type(value)=='string' and #value==64 and not value:find('[^0-9a-f]') end
  if tag~=RECEIPT_TAG or not digest(path_sha) or not digest(version) or not digest(content_sha)
      or not digest(binding) then
    return nil,'selection_receipt_invalid'
  end
  if path_sha~=host.sha256(path) then return nil,'selection_path_mismatch' end
  local fields=table.concat({tag,path_sha,version,start_byte,end_byte,start_line,end_line,content_sha},':')
  if binding~=host.sha256(fields..'\0'..path) then return nil,'selection_receipt_modified' end
  start_byte,end_byte,start_line,end_line=tonumber(start_byte),tonumber(end_byte),tonumber(start_line),tonumber(end_line)
  if not start_byte or start_byte%1~=0 or not end_byte or end_byte%1~=0 or
      not start_line or start_line%1~=0 or not end_line or end_line%1~=0 or
      start_byte<1 or end_byte<=start_byte or start_line<1 or end_line<start_line then
    return nil,'selection_receipt_invalid'
  end
  return {path=path,version=version,start_byte=start_byte,end_byte=end_byte,
    start_line=start_line,end_line=end_line,sha256=content_sha}
end

-- The line a byte sits on, counting from 1. `edit` uses it to say which lines it actually replaced:
-- a caller that addressed a range by line number has no other way to see that it hit the lines it
-- meant, and a wrong-but-in-bounds range is otherwise indistinguishable from a right one.
local function line_of(text,byte)
  local line=1
  for _ in text:sub(1,math.max(byte-1,0)):gmatch('\n') do line=line+1 end
  return line
end

-- What this session WAS shown of the file, as a phrase a refusal can read out. The fence below answers
-- "covered_pages said false", which is a fact about a record the caller cannot see: the refusal must hand
-- back the page the caller had, because working out which of its own reads was the partial one is the
-- round the caller is trying not to spend (eight worker notes, 20-23/11: a cheap look then an edit
-- costs a second full read, and the refusal did not say which line the anchor was on).
local function served_lines(page)
  if type(page)~='table' then return 'no lines at this version' end
  if page.whole then return 'no lines at this version' end
  local parts={}
  for _,r in ipairs(page.ranges or {}) do
    local first=tonumber(r.first_line) or 0
    local last=tonumber(r.last_line) or first
    parts[#parts+1]=first==last and tostring(first) or (first..'-'..last)
  end
  if #parts==0 then return 'no lines at this version' end
  return 'lines '..table.concat(parts,', ')
end

-- One recognisable line of what a range held: whitespace collapsed, bounded, never a newline. The
-- echo exists to be *seen*, so it has to survive the tool envelope on one line.
local function snippet(value)
  return (value:gsub('%s+',' '):gsub('^ ','')):sub(1,120)
end

-- Match the node's existing request-body ceiling. This is a refusal boundary, not
-- an excuse to silently resize or recompress an image the model was asked to inspect.
local IMAGE_MAX_BYTES=4*1000*1000

-- `nil` means the path is not a supported image and the caller should continue
-- through the exact-text path. Every other return is a complete read outcome.
local function read_image(args,store_image)
  if not host.read_image_base64 then return nil end
  local called,raw=pcall(host.read_image_base64,args.path,IMAGE_MAX_BYTES)
  if not called then return {error='image_read_failed',path=args.path} end
  local decoded_ok,value=pcall(json.decode,tostring(raw or ''))
  if not decoded_ok or type(value)~='table' then
    return {error='invalid_image_read_response',path=args.path}
  end
  -- A Lua test shim or future virtual filesystem may satisfy `read_file` even
  -- when the native path does not exist, so missing joins not-image on the text
  -- fallback. If that also misses, the caller still returns `not_found`.
  if value.error=='not_image' or value.error=='not_found' then return nil end
  if value.error then
    value.path=value.path or args.path
    return value
  end
  if type(value.base64)~='string' or type(value.mime)~='string' then
    return {error='invalid_image_read_response',path=args.path}
  end
  if type(store_image)~='function' then
    return {error='image_storage_unavailable',path=args.path}
  end
  local name=args.path:match('[^/\\]+$') or args.path
  local stored_ok,reference,problem=pcall(store_image,{
    name=name,mime=value.mime,b64=value.base64,
  })
  if not stored_ok then return {error='image_store_failed',path=args.path} end
  if not reference then return {error=problem or 'image_store_failed',path=args.path} end
  if args.version and args.version~=reference.sha256 then
    return {error='file_changed',path=args.path,version=reference.sha256}
  end
  return {
    path=args.path,type='image',mime=reference.mime,bytes=reference.bytes,
    sha256=reference.sha256,version=reference.sha256,
    note='Image content is attached to this tool result.',
    -- Agent-only transport. It is removed before projection and persisted in the
    -- turn's images column, so base64 never enters the JSON tool result.
    _images={reference},
  }
end

-- The pages this session was actually GIVEN, per scope and path: the one fact an edit cannot
-- reconstruct from the file itself. MEASURED 19-20/11: two missions edited a file after a read that
-- had returned only part of it, so the anchor was taken from a view the model believed was complete.
-- The file cannot say which bytes the caller saw, so the read records it here.
--
-- Bounded, in-process and per scope: a page that is evicted (or a session that outlives the process)
-- leaves no record, and no record means no restriction - this fence only ever refuses an edit whose
-- anchor is provably outside the page the same session was served. It never guesses.
local PAGES,page_order={},{}
local PAGE_LIMIT=64
local RANGES_PER_FILE=16
-- The key names the NODE as well as the session and the path (mission remote-edit-first-class): the
-- bytes a session was served on one node say nothing about the file with the same name on another. A
-- local file names no node and keys as 'local', which is what every record before this one did.
local function page_key(scope,path,node)
  return tostring(scope or '')..'\0'..tostring(node or 'local')..'\0'..tostring(path or '')
end
local function record_page(scope,path,version,truncated,first_byte,last_byte,first_line,last_line,node)
  if not scope then return end
  local key=page_key(scope,path,node)
  local page=PAGES[key]
  if not page then
    page_order[#page_order+1]=key
    if #page_order>PAGE_LIMIT then
      local old=table.remove(page_order,1);PAGES[old]=nil
    end
    page={version=version,whole=false,ranges={}}
    PAGES[key]=page
  end
  -- A read of newer bytes starts the record over: the page a caller is working from belongs to the
  -- version it just saw, and ranges of an older version would allow an anchor this file no longer has.
  if page.version~=version then page.version=version;page.whole=false;page.ranges={} end
  -- One whole-file read settles it: at this version the caller has seen every byte, so no anchor can
  -- be outside what it was given. That is why this is an allow-list of pages, not a denylist of ranges.
  if not truncated then page.whole=true;page.ranges={};return end
  page.ranges[#page.ranges+1]={first_byte=first_byte,last_byte=last_byte,
    first_line=first_line,last_line=last_line}
  while #page.ranges>RANGES_PER_FILE do table.remove(page.ranges,1) end
end
function M.pages_for(scope,path,node) return PAGES[page_key(scope,path,node)] end
function M.forget_pages() PAGES,page_order={},{} end
-- True when every byte the caller was served at this version is one of these ranges; nil when this
-- session has no record of the file at this version, which is not a refusal (nothing was promised).
local function within_pages(page,version,byte)
  if not page or page.version~=version then return nil end
  if page.whole then return true end
  if #page.ranges==0 then return nil end
  for _,r in ipairs(page.ranges) do
    if byte>=r.first_byte and byte<=r.last_byte then return true end
  end
  return false
end
-- True when EVERY byte from a to b is covered by the union of the served ranges; nil when this
-- session has no page for the file at this version. Checking only the two ends let an anchor whose
-- first byte sat in one served page and whose last byte sat in another pass with a gap of bytes the
-- caller never saw in between (review r1 SHOULD 2). The ranges are merged on the fly in byte order,
-- so overlapping or adjacent served pages count as one cover.
local function covered_pages(page,version,a,b)
  if not page or page.version~=version then return nil end
  if page.whole then return true end
  if #page.ranges==0 then return nil end
  local sorted={}
  for i,r in ipairs(page.ranges) do sorted[i]=r end
  table.sort(sorted,function(x,y) return x.first_byte<y.first_byte end)
  local at=a
  for _,r in ipairs(sorted) do
    if r.last_byte<at then
      -- an earlier range, already behind the cursor
    elseif r.first_byte>at then
      return false
    else
      if r.last_byte>=b then return true end
      at=r.last_byte+1
    end
  end
  return false
end
-- The record as a plain table, for the wire: the version, whether the caller was served the whole
-- file, and the byte ranges it was served. This is what travels with an edit to another node, because
-- that node cannot answer the question the fence asks - what did THIS session see? - from anything it
-- holds itself.
function M.page_snapshot(scope,path,node)
  local page=PAGES[page_key(scope,path,node)]
  if not page or type(page.version)~='string' then return nil end
  local ranges={}
  for index,range in ipairs(page.ranges) do
    ranges[index]={first_byte=range.first_byte,last_byte=range.last_byte,
      first_line=range.first_line,last_line=range.last_line}
  end
  return {version=page.version,whole=page.whole==true,ranges=ranges}
end

-- A page ANOTHER NODE served this session, recorded here (mission remote-edit-first-class, item 1).
-- The peer cannot keep this record for the master: its own is keyed by the caller NODE, which every
-- session on that master shares - measured 22/11, a second caller id edited an anchor the first had
-- never been shown and the fence let it through - and it dies with the peer's process. So the session
-- that was served the bytes keeps them, and sends the record with the edit that quotes them.
-- The input is the read answer's own fields and nothing else: `version` (the whole file's digest, even
-- for a page), `truncated`, and `range` (absent on a whole-file page, which is exactly what makes it
-- whole). An answer that does not say what it served records nothing and says why - unknown is not a
-- page, and a page nobody can read must never widen what an anchor may quote.
function M.record_peer_page(scope,node,path,answer)
  if scope==nil or scope=='' then return nil,'scope_required' end
  if node~=nil and (type(node)~='string' or node=='') then return nil,'node_invalid' end
  if type(path)~='string' or path=='' then return nil,'path_required' end
  if type(answer)~='table' then return nil,'answer_required' end
  local version=answer.version
  if type(version)~='string' or version=='' then return nil,'version_missing' end
  local truncated=answer.truncated==true
  local first_byte,last_byte,first_line,last_line
  if truncated then
    local range=answer.range
    if type(range)~='table' or type(range.first_byte)~='number' then return nil,'range_missing' end
    first_byte=range.first_byte
    first_line=tonumber(range.first_line) or 1
    if type(range.last_byte)=='number' then
      last_byte,last_line=range.last_byte,tonumber(range.last_line) or first_line
    else
      -- A page of zero bytes has a start and no last byte: the local read records the same empty range
      -- (first_byte, first_byte-1), so every byte is uncovered rather than a phantom one being covered.
      last_byte,last_line=first_byte-1,first_line-1
    end
  end
  record_page(scope,path,version,truncated,first_byte,last_byte,first_line,last_line,node)
  return M.page_snapshot(scope,path,node)
end

-- A page record that arrived from the caller's node, checked before it is used. `edit` takes one in
-- place of the local record (see the fence below). Every field must be the shape this module writes:
-- a record that cannot be read is refused BY NAME by the edit, never read as "no record", because
-- that is the one answer that turns the fence off.
local function readable_pages(pages)
  if type(pages)~='table' or type(pages.version)~='string' or pages.version=='' then
    return nil,'edit_read_page_invalid'
  end
  if pages.whole~=nil and type(pages.whole)~='boolean' then return nil,'edit_read_page_invalid' end
  local ranges=pages.ranges
  if ranges~=nil and type(ranges)~='table' then return nil,'edit_read_page_invalid' end
  local clean={}
  for index,range in ipairs(ranges or {}) do
    if index>RANGES_PER_FILE then return nil,'edit_read_page_invalid' end
    if type(range)~='table' or type(range.first_byte)~='number' or type(range.last_byte)~='number'
        or range.first_byte%1~=0 or range.last_byte%1~=0
        or range.first_byte<1 or range.last_byte<range.first_byte-1 then
      return nil,'edit_read_page_invalid'
    end
    clean[index]={first_byte=range.first_byte,last_byte=range.last_byte,
      first_line=tonumber(range.first_line) or 0,last_line=tonumber(range.last_line) or 0}
  end
  return {version=pages.version,whole=pages.whole==true,ranges=clean}
end

-- A WHOLE-FILE WRITE WHOSE BODY IS A PAGE THE SESSION WAS ONLY SHOWN PART OF. The read fence refuses an
-- EDIT whose anchor came from a page nobody was given; a `write` was not fenced at all, and the same
-- session could read 24 576 bytes of a 306 000-byte file and write that page back as the file - measured
-- 23/11 on 0d8657e5 through a real run block: `const r = await tools.read({path}); await tools.write({path,
-- content: r.content})` answered `ok:true` and left 24 576 bytes where 306 000 had been. The read said
-- `truncated:true` on its face; the write said nothing, and the two notes about this shape (up to 22/11
-- 16:36) are the reason the read half was fixed first.
-- The rule is the exact case and nothing wider: the file exists, this session was served THIS version, one
-- of the served ranges is a PART of the file, and the body is exactly those bytes. Anything else - a new
-- body, a whole-file read, an edit - passes exactly as before.
-- Is `content` exactly `served` with one contiguous block inserted (or with nothing inserted)? It
-- returns the byte the inserted block starts at and its length, or nil when the shapes do not fit. This is
-- what a served page looks like after a caller edited it in place before writing it back - the shape measured
-- 07/12, when three lines were inserted into a 24 576-byte page of a 258 454-byte file and the write answered
-- ok:true, leaving 350 lines where 3 358 had been.
local function inserted_block(served,content)
  if #content<#served then return nil end
  local limit=math.min(#served,#content)
  local prefix=0
  while prefix<limit and served:byte(prefix+1)==content:byte(prefix+1) do prefix=prefix+1 end
  local most=math.min(#served-prefix,#content-prefix)
  local suffix=0
  while suffix<most and served:byte(#served-suffix)==content:byte(#content-suffix) do suffix=suffix+1 end
  if prefix+suffix~=#served then return nil end
  return prefix+1,#content-#served
end

function M.write_page_problem(scope,path,before,content,truncate)
  if type(scope)~='string' or scope=='' then return nil end
  if type(path)~='string' or type(before)~='string' or type(content)~='string' then return nil end
  local page=PAGES[page_key(scope,path)]
  if type(page)~='table' or page.whole then return nil end
  if page.version~=host.sha256(before) then return nil end
  for _,r in ipairs(page.ranges or {}) do
    local first,last=tonumber(r.first_byte),tonumber(r.last_byte)
    -- The body must be shorter than the file: a body that is longer is not a window onto it.
    if first and last and last<#before and #content<#before then
      local served=before:sub(first,last)
      local at,added=inserted_block(served,content)
      if at then
        -- The drop is possible when the caller says so: `truncate:true` is a statement about the bytes this
        -- session did NOT read, and a body that keeps them is refused by name (see lua/core/refusal.lua).
        if truncate then return nil end
        return {error='write_of_partial_read_page',path=path,effect='none',
          served=served_lines(page),file_bytes=#before,written_bytes=#content,
          served_bytes=#served,inserted_bytes=added,unserved_bytes=#before-last,
          first_line=tonumber(r.first_line),last_line=tonumber(r.last_line),
          next={read={path=path,offset=1,limit=2000}}}
      end
    end
  end
  return nil
end

-- Nil scope (a direct module call, a batch that carries no session) records nothing and is never
-- fenced: the fence is about a page the session was served, and there is no session here.
function M.read(args,store_image,view_bytes,scope)
  local named,conflict=M.accept_names('read',args)
  if conflict then return conflict end
  args=named
  if type(args.path)~='string' or args.path=='' then return {error='path_required'} end
  local line=integer(args.offset,1,2147483647)
  local column=integer(args.column,1,2147483647)
  local limit=integer(args.limit,2000,2000)
  if not line or not column or not limit then return {error='invalid_read_range'} end
  local image=read_image(args,store_image)
  if image then return image end
  local text,why=host.read_file(args.path)
  -- A nil has a reason and the reason is the tool's answer: "not_found" for a missing file, and the
  -- host's own name for a file too large, not text, or a directory (measured 10/11: an 8 MB file
  -- answered a bare nil and every one of those looked identical to the reader).
  if not text then
    if type(why)=='string' and why~='' then
      local code=why:match('^([%w_]+):') or 'read_failed'
      return {error=code,path=args.path,detail=why}
    end
    return {error='not_found',path=args.path}
  end
  local hash=host.sha256(text)
  if args.version and args.version~=hash then return {error='file_changed',path=args.path,version=hash} end
  local starts=index(text,hash)
  local total=starts and #starts or 0
  if not starts then
    fallbacks=fallbacks+1
    starts={}
    if #text>0 then
      total=1;if line==1 then starts[1]=1 end
      for at in text:gmatch('()\n') do
        if at<#text then
          total=total+1
          if total>=line and total<=line+limit then starts[total]=at+1 end
        end
      end
    end
  end
  if line>total+1 or (not starts[line] and column~=1) then return {error='read_range_out_of_bounds',version=hash} end
  local first=starts[line] or (#text+1)
  local finish=(starts[line+1] or (#text+1))-1
  if starts[line] and column>finish-first+1 then return {error='column_out_of_bounds',version=hash} end
  first=first+column-1
  if first<=#text and text:byte(first)>=128 and text:byte(first)<192 then return {error='column_inside_utf8',version=hash} end
  local last=(starts[line+limit] or (#text+1))-1
  -- JSON escaping, not just raw bytes, determines whether the outer tool view can retain the cursor.
  -- One budget for the model view, shared with the projector. The read page has to fit
  -- inside the same envelope `tool_output` enforces; otherwise an oversized page comes
  -- back "omitted" and the model loses the exact-cursor contract that makes pagination
  -- work at all. Deriving it here is what keeps the two from drifting apart again.
  local view_budget=math.min(output.MAX_BYTES,tonumber(view_bytes) or output.MAX_BYTES)
  -- Try the ordinary page first: a complete read with its edit receipt can fit even if
  -- subtracting the outer wrapper from the raw byte allowance would split it.
  local reserve=2048
  local capacity=output.MAX_BYTES-reserve
  local part,next_byte=output.slice(text:sub(1,last),first,capacity)
  -- envelope() writes the byte range it actually produced here, so the page recorded after the shrink
  -- loop is the page that is RETURNED (a whole-file page carries no range{} field).
  local served={}
  local function envelope()
    local next_line=line
    while starts[next_line+1] and starts[next_line+1]<=next_byte do next_line=next_line+1 end
    if next_byte>#text then next_line=total+1 end
    local next_column=next_byte-(starts[next_line] or (#text+1))+1
    local end_line=#part>0 and (next_column==1 and next_line-1 or next_line) or nil
    -- What the caller has of the file, and what it does not. Every page names its byte range, the
    -- file's own size and line count, so "4 KB of 186 KB" is never something the caller has to infer
    -- from a cursor. MEASURED 19-20/11: two sessions edited a file from a page that looked whole - the
    -- envelope carried next_offset and total_lines and never the size of the file behind it.
    -- WHAT A PAGE RETURNS, in three names the caller can compute with: file_size (the file), bytes_read
    -- (this page) and total_lines. The byte range is spelled out only when the page is NOT the whole
    -- file - on a whole-file page it would repeat offset/end_offset and cost every small read bytes to
    -- say "all of it" twice (review r1 SHOULD 1).
    local page_first_byte=first
    local page_last_byte=first+#part-1
    served.first,served.last=page_first_byte,page_last_byte
    local result={path=args.path,content=part,version=hash,offset=line,column=column,
      next_offset=next_line,next_column=next_column,eof=next_byte>#text,range_complete=next_byte>last,
      total_lines=total,bytes=#text,file_size=#text,bytes_read=#part,returned_bytes=#part,
      end_offset=end_line,
      note='Raw text, no synthetic line numbering. Continue with next_offset, next_column and version.'}
    -- Always a boolean, never an absent field: a caller reading the flag must not have to tell
    -- "the whole file" from "a node too old to say". Truncated means one thing - this page is not
    -- the whole file - and says which side is missing, because a page that starts at line 50 and
    -- runs to eof read "less than the whole file" too.
    local missing_after=next_byte<=#text
    local missing_before=first>1
    result.truncated=missing_before or missing_after
    if result.truncated then
      -- A zero-byte page has a start and nothing else: no last_byte/last_line, never a backwards range
      -- (first_byte 18, last_byte 17) - the same rule truncation{} follows (review r2, SHOULD A).
      result.range={first_byte=page_first_byte,first_line=line}
      if #part>0 then result.range.last_byte=page_last_byte; result.range.last_line=end_line end
      local reason=missing_after and (column==1 and next_byte>last
        and 'the requested lines ended before the last line of the file'
        or 'this page reached the per-call byte budget')
        or 'the read started after the first byte of the file'
      local ways={}
      if missing_after then
        ways[#ways+1]='more follows: call read with truncation.next and follow next_offset until eof'
      end
      if missing_before then
        ways[#ways+1]='earlier lines were not returned: start again at offset 1, column 1'
      end
      -- last_byte/last_line are absent when nothing was returned: a page of zero bytes has no last
      -- byte, and printing "18-17" was a range no caller can use (review r1 SHOULD 5).
      result.truncation={reason=reason,bytes_read=#part,file_size=#text,
        first_byte=page_first_byte,first_line=line,lines_in_file=total,
        missing_before=missing_before,missing_after=missing_after}
      if #part>0 then
        result.truncation.last_byte=page_last_byte
        result.truncation.last_line=end_line
      end
      if missing_after then
        result.truncation.next={path=args.path,offset=next_line,column=next_column,version=hash}
      end
      result.how_to_read_rest=(#part>0
          and ('returned bytes '..page_first_byte..'-'..page_last_byte..' of '..#text)
          or ('no bytes returned of '..#text..' bytes'))
        ..' in '..total..' lines; '..table.concat(ways,'; ')..'.'
    end
    -- A complete whole-line read is also a durable edit address. It is opaque so the model
    -- cannot accidentally trim byte coordinates while retaining the digest for the wider page.
    if column==1 and next_byte>last and #part>0 and line<=total then
      result.selection=selection_receipt(args.path,hash,first,last+1,line,result.end_offset,host.sha256(part))
      -- The frame the receipt addresses, in the open. An edit inside a receipt is addressed by these
      -- numbers, the page is deliberately unnumbered, and counting them by eye is how a caller lands
      -- on the wrong lines. These are the same two numbers the receipt carries.
      result.edit_lines={start_line=line,end_line=result.end_offset}
      result.note=result.note..' Copy selection unchanged into edit; start_line/end_line are inclusive lines inside edit_lines.'
    end
    return result
  end
  local result=envelope()
  while #json.encode(result)>view_budget and capacity>4 do
    -- On a routed read, account for the batch wrapper before halving for JSON escaping.
    local reduced=math.max(4,view_budget-reserve)
    capacity=capacity>reduced and reduced or math.floor(capacity/2)
    part,next_byte=output.slice(text:sub(1,last),first,capacity);result=envelope()
  end
  if #json.encode(result)>view_budget or (#part==0 and next_byte<=#text) then return {error='read_envelope_exceeds_budget',version=hash} end
  -- Record the page that is ACTUALLY RETURNED, once, and only here (review r1 MUST 1). This used to
  -- run inside envelope(), which the shrink loop above calls again for every smaller capacity, so a
  -- page the caller never saw was recorded - and the first pass was a whole-file page whenever the
  -- raw bytes fit but their JSON-escaped form did not, which set whole=true and turned the fence off
  -- for the rest of the session. A refused read records nothing: there is no page.
  record_page(scope,args.path,hash,result.truncated,served.first,served.last,line,result.end_offset)
  return result
end
-- `old_text` is quoted from memory, and the measured cause of a miss is *not* whitespace: in
-- 42 of 44 failures over 24h the anchor was in nothing the model had read, and in none of them
-- was it a whitespace difference. A hint keyed on the first line is therefore useless when the
-- first line is what was misremembered. Slide a window the size of the quoted block over the
-- file, score each position by the leading characters it shares line by line, and return the
-- best one with its exact bytes: the model re-quotes what is actually there and the edit lands
-- on the second attempt instead of costing a fresh read of the whole file.
local function nearest_edit_hint(text, needle)
  local target = {}
  for line in needle:gmatch("[^\r\n]+") do
    if line:match("%S") then target[#target + 1] = line end
  end
  -- A miss is not always a misquote. The same bytes with the other line ending do not match, and
  -- the file may be CRLF while the anchor was written with LF. Silently, that reads as "your
  -- anchor is not in the file", which sends the reader off to re-derive anchors that were right
  -- apart from the ending - measured here: four rounds lost to exactly that in one session. So
  -- normalise both sides once and, when that matches, say which ending the file uses. Normalising
  -- the *file* instead would rewrite the endings of every line the edit touched, which is a
  -- different change from the one that was asked for.
  local function as(value, eol) return (value:gsub("\r\n", "\n"):gsub("\n", eol)) end
  if not text:find(needle, 1, true) then
    for _, eol in ipairs({ "\r\n", "\n" }) do
      local alt = as(needle, eol)
      if alt ~= needle then
        local at = text:find(alt, 1, true)
        if at then
          local line = 1
          for _ in text:sub(1, at):gmatch("\n") do line = line + 1 end
          local last = line + select(2, alt:gsub("\n", ""))
          return { line = line, last_line = last, text = alt:sub(1, 400),
            note = "old_text is absent byte-for-byte, but the same text with " ..
              (eol == "\r\n" and "CRLF" or "LF") .. " line endings is present: this file's lines " ..
              "end that way. Re-send the edit with " .. (eol == "\r\n" and "\\r\\n" or "\\n") ..
              " line endings, or copy the bytes from read." }
        end
      end
    end
  end
  if #target == 0 then return nil end
  local function norm(value)
    return (value:gsub("%s+", " ")):gsub("^%s+", ""):gsub("%s+$", "")
  end
  for i = 1, #target do target[i] = norm(target[i]) end
  local have = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    have[#have + 1] = norm(line)
    if #have >= 8000 then break end
  end
  local span, best, best_score = #target, nil, 0
  for start = 1, math.max(1, #have - span + 1) do
    local score = 0
    for i = 1, span do
      local a, b = target[i], have[start + i - 1] or ""
      if a == "" then
        score = score + 1
      elseif a == b then
        score = score + 1000 + #a
      else
        local shared, limit = 0, math.min(#a, #b, 40)
        while shared < limit and a:sub(shared + 1, shared + 1) == b:sub(shared + 1, shared + 1) do
          shared = shared + 1
        end
        score = score + shared
      end
    end
    if score > best_score then best_score, best = score, start end
  end
  -- A blank-only overlap is not a candidate: a wrong hint is worse than silence.
  if not best or best_score <= span then return nil end
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
  local last = math.min(#lines, best + span - 1)
  return { line = best, last_line = last,
    text = table.concat(lines, "\n", best, last):sub(1, 400),
    note = "no region matches old_text; this is the closest. Quote it exactly, or re-read the range with read and copy the bytes." }
end

-- The file's own line ending, and the same text written in it. A worktree form is not always the
-- form a file was written in: .gitattributes gives *.cmd/*.bat/*.ps1 CRLF on disk over an LF blob,
-- so an anchor quoted from the stored bytes misses by one carriage return per line. Reading the
-- file's ending here is what keeps that from being the caller's problem.
local function file_eol(text) return text:find("\r\n",1,true) and "\r\n" or "\n" end
local function in_eol(value, eol) return (value:gsub("\r\n","\n"):gsub("\n",eol)) end

-- Return the one newline representation present in a byte range. A range with both LF and
-- CRLF (or a bare CR) has no safe implicit representation: normalising it would make an edit
-- change bytes the caller did not describe.
local function range_eol(text)
  local without_crlf,crlf=text:gsub("\r\n","")
  local lf=without_crlf:find("\n",1,true)~=nil
  local bare_cr=without_crlf:find("\r",1,true)~=nil
  if bare_cr or (crlf>0 and lf) then return nil,'mixed_line_endings' end
  if crlf>0 then return "\r\n" end
  if lf then return "\n" end
  return nil,'no_line_ending'
end

local function dense_array(value,maximum)
  if type(value)~='table' or #value>maximum then return false end
  for key in pairs(value) do
    if type(key)~='number' or key%1~=0 or key<1 or key>#value then return false end
  end
  for i=1,#value do if value[i]==nil then return false end end
  return true
end

-- The largest body the apply above reads back and compares; above it the read-back is skipped and the
-- answer says so (EDIT_VERIFY_MAX, 23/11: an 8 MB body is not worth a second read per edit).
local EDIT_VERIFY_MAX = 8 * 1024 * 1024

-- Apply only a freshly rechecked text snapshot. Shared by single-file edits
-- and mutation batches; preparation must not write or record anything.
function M.check(plan)
  if host.read_file(plan.path)~=plan.before
      or plan.before==nil and host.path_kind(plan.path)~='missing' then
    return {error='file_changed_before_write',path=plan.path,applied=false}
  end
end

function M.apply(plan,record)
  local refusal=M.check(plan)
  if refusal then return refusal end
  local result=plan.result
  if plan.after==plan.before then result.no_change=true;return result end
  local called,written=pcall(host.write_file,plan.path,plan.after)
  if not called or not written then return {ok=false,error='write_failed',path=plan.path,outcome='unknown',
    note='Inspect the file before retrying; earlier batch effects were not rolled back.'} end
  -- A BODY IS NEVER SILENTLY ALTERED (23/11), the same rule as tools.write and the one place every edit and
  -- mutation batch passes: M.check above proved the file held `before` a moment ago; this proves it holds
  -- `after` now. An edit reported as applied over a file that does not hold the text is a corrupted file
  -- with a success receipt, so a mismatch is a REFUSAL whose outcome is unknown - something did happen to
  -- that path, and this call cannot say what. A body too large to compare is not compared, and the answer
  -- says so instead of implying it was.
  if #plan.after <= EDIT_VERIFY_MAX then
    local held=host.read_file(plan.path)
    if held~=plan.after then
      return {ok=false,error='write_mismatch',path=plan.path,outcome='unknown',applied=false,
        note='the file does not hold the text this edit sent ('
          ..tostring(held and ('it holds '..#held..' bytes, the edit sent '..#plan.after) or 'it could not be read back')
          ..'): nothing here can say what wrote the rest, so this edit is not reported as applied.'}
    end
  else
    result.body_unverified='body_too_large_to_compare'
  end
  result.applied=true
  if record then
    local ok=pcall(record,plan.path,plan.before or '',plan.after)
    if not ok then return {ok=false,error='edit_applied_but_record_failed',path=plan.path,
      applied=true,version=host.sha256(plan.after)} end
  end
  return result
end

function M.prepare_write(args)
  local named,conflict=M.accept_names('write',args)
  if conflict then return conflict end
  args=named
  if type(args.path)~='string' or args.path=='' then return {error='path_required'} end
  if type(args.content)~='string' then return {error='content_required',path=args.path} end
  local before=host.read_file(args.path)
  if before==nil then
    if not host.path_kind then return {error='path_kind_unavailable',path=args.path} end
    local kind=host.path_kind(args.path)
    if kind~='missing' then return {error='target_not_readable_text',path=args.path,kind=kind} end
  end
  local hash=before and host.sha256(before) or nil
  if args.version~=nil and args.version~=hash then return {error='file_changed',path=args.path,version=hash} end
  return {path=args.path,before=before,after=args.content,
    result={ok=true,path=args.path,previous_version=hash,version=host.sha256(args.content)}}
end

function M.edit(args,record,prepare_only,scope,pages,want_change)
  local named,conflict=M.accept_names('edit',args)
  if conflict then return conflict end
  args=named
  if type(args.path)~='string' or args.path=='' then return {error='path_required'} end
  local range_form=args.range_edits~=nil
  local legacy_form=args.edits~=nil or args.old_text~=nil or args.new_text~=nil
  if range_form and legacy_form then return {error='mixed_edit_forms'} end
  if args.edits and (args.old_text~=nil or args.new_text~=nil) then return {error='mixed_edit_forms'} end
  local allowed={path=true,version=true,range_edits=true,edits=true,old_text=true,new_text=true}
  for key in pairs(args) do if not allowed[key] then return {error='unsupported_edit_option',option=key} end end
  local edits=args.range_edits or args.edits or {{old_text=args.old_text,new_text=args.new_text}}
  if not dense_array(edits,64) or #edits<1 then return {error='edits_required_1_to_64'} end
  if range_form then
    for i,item in ipairs(edits) do
      if type(item)~='table' or (type(item.selection)~='string' and type(item.selection)~='table') then
        return {error='selection_required',edit=i}
      end
      if not dense_array(item.replacement_lines,2000) then return {error='replacement_lines_must_be_dense_array',edit=i} end
      if (item.start_line==nil)~=(item.end_line==nil) then return {error='selection_line_range_requires_both',edit=i} end
      if item.start_line~=nil and (not integer(item.start_line,nil,2147483647) or not integer(item.end_line,nil,2147483647)) then
        return {error='invalid_selection_line_range',edit=i}
      end
      for key in pairs(item) do
        if key~='selection' and key~='replacement_lines' and key~='start_line' and key~='end_line' then
          return {error='unsupported_range_edit_field',edit=i}
        end
      end
      for line,value in ipairs(item.replacement_lines) do
        if type(value)~='string' then return {error='replacement_line_must_be_string',edit=i,line=line} end
        if value:find("\r",1,true) or value:find("\n",1,true) then
          return {error='replacement_line_contains_newline',edit=i,line=line}
        end
      end
    end
  else
    for i,item in ipairs(edits) do
      -- The same well-known spellings inside one replacement: a model that writes `old_string` at the
      -- top level writes it here too, and the mapped item meets the checks below unchanged.
      if type(item)=='table' then
        local mapped,item_conflict=rename_fields(item,EDIT_ITEM_ALIASES,'edit')
        if item_conflict then item_conflict.edit=i; return item_conflict end
        item=mapped; edits[i]=item
      end
      if type(item)~='table' or type(item.old_text)~='string' or item.old_text=='' then return {error='old_text_required',edit=i} end
      if type(item.new_text)~='string' then return {error='new_text_required',edit=i} end
      for key in pairs(item) do if key~='old_text' and key~='new_text' then return {error='unsupported_replacement_field',edit=i} end end
    end
  end
  local text=host.read_file(args.path)
  if not text then return {error='not_found'} end
  local hash=host.sha256(text)
  if args.version and args.version~=hash then
    return {error=range_form and 'stale_selection' or 'file_changed',version=hash}
  end
  local ranges={}
  for i,item in ipairs(edits) do
    if range_form then
      local selection
      if type(item.selection)=='string' then
        local problem
        selection,problem=parse_selection_receipt(item.selection,args.path)
        if not selection then
          return {error=problem,edit=i,note='Copy read.selection unchanged. Use start_line/end_line to target a subset; never edit the receipt.'}
        end
      else
        -- Compatibility for calls already present in transcripts and mixed-version peers. New
        -- model schemas expose only opaque string receipts, but a rollout must not strand a live
        -- session merely because it learned the preceding object form.
        selection=item.selection
        local selection_allowed={path=true,version=true,start_byte=true,end_byte=true,sha256=true}
        for key in pairs(selection) do
          if not selection_allowed[key] then return {error='unsupported_selection_field',edit=i,field=key} end
        end
        if selection.path~=args.path then return {error='selection_path_mismatch',edit=i} end
      end
      if type(selection.version)~='string' or selection.version=='' then return {error='selection_version_required',edit=i} end
      if args.version and selection.version~=args.version then return {error='selection_version_mismatch',edit=i} end
      if selection.version~=hash then return {error='stale_selection',edit=i,version=hash} end
      local a,b=selection.start_byte,selection.end_byte
      if type(a)~='number' or a%1~=0 or type(b)~='number' or b%1~=0 or
          a<1 or b<=a or b>#text+1 or type(selection.sha256)~='string' then
        return {error='invalid_selection',edit=i}
      end
      local selected=text:sub(a,b-1)
      if host.sha256(selected)~=selection.sha256 then
        return {error='selection_hash_mismatch',edit=i,
          note='The selection coordinates were changed without a matching receipt. Copy read.selection unchanged and use start_line/end_line for a subset.'}
      end
      if not selection.start_line then
        local first_line=1
        for _ in text:sub(1,a-1):gmatch('\n') do first_line=first_line+1 end
        local count=1
        for at in selected:gmatch('()\n') do if at<#selected then count=count+1 end end
        selection.start_line,selection.end_line=first_line,first_line+count-1
      end
      local target=selected
      if item.start_line~=nil then
        if item.start_line>item.end_line or item.start_line<selection.start_line or item.end_line>selection.end_line then
          return {error='selection_line_range_out_of_bounds',edit=i,
            selection_start_line=selection.start_line,selection_end_line=selection.end_line,
            note='Use start_line/end_line inside the returned selection, or read the needed lines again.'}
        end
        local starts={1}
        for at in selected:gmatch('()\n') do if at<#selected then starts[#starts+1]=at+1 end end
        if #starts~=selection.end_line-selection.start_line+1 then return {error='selection_receipt_invalid',edit=i} end
        local first=item.start_line-selection.start_line+1
        local last=item.end_line-selection.start_line+1
        local relative_a=starts[first]
        local relative_b=starts[last+1] or (#selected+1)
        a=a+relative_a-1;b=selection.start_byte+relative_b-1
        target=text:sub(a,b-1)
      end
      local eol,eol_error=range_eol(target)
      if eol_error=='mixed_line_endings' then return {error='selection_mixed_line_endings',edit=i} end
      if not eol then
        eol,eol_error=range_eol(text)
        if eol_error=='mixed_line_endings' then return {error='selection_eol_ambiguous',edit=i} end
        eol=eol or "\n"
      end
      local replacement=table.concat(item.replacement_lines,eol)
      if target:sub(-1)=="\n" and #item.replacement_lines>0 then replacement=replacement..eol end
      ranges[#ranges+1]={a=a,b=b-1,text=replacement,index=i,target=target}
    else
      local a,b=text:find(item.old_text,1,true)
      if not a then
        -- The same text with the file's own line endings is not a misquote, and refusing it made
        -- every patcher re-derive the ending by hand - which is how one file in this repository
        -- cost four rounds of anchors in a single session. Normalise both sides, and only accept a
        -- match that is unique, so an anchor that is genuinely wrong still fails.
        local eol=file_eol(text)
        local alt=in_eol(item.old_text,eol)
        if alt~=item.old_text then
          a,b=text:find(alt,1,true)
          if a then item={ old_text=alt, new_text=in_eol(item.new_text,eol), } end
        end
      end
      if not a then
        local failure={error='old_text_not_found',edit=i,path=args.path}
        local hint=nearest_edit_hint(text,item.old_text)
        if hint then failure.nearest=hint end
        return failure
      end
      -- Overlapping occurrences are ambiguous too (e.g. 'aa' in 'aaa').
      if text:find(item.old_text,a+1,true) then return {error='old_text_ambiguous',edit=i} end
      ranges[#ranges+1]={a=a,b=b,text=item.new_text,index=i,target=text:sub(a,b)}
    end
  end
  -- An anchor taken from a page the caller believes is the whole file, when the page was not the whole
  -- file, is the failure this fence exists for: the edit is refused BY NAME, with the page's real range
  -- and the way to see the rest, instead of landing on a partial view. Only a page THIS session was
  -- served can refuse: no record, no restriction (see page_key above).
  -- `pages` is the page record of a CALLER ON ANOTHER NODE, taken from the signed body of that call
  -- (server.lua wa_peer_dispatch, tools.lua edit) because the session that was served those bytes
  -- lives there. `false` is the caller's own statement that this session was served nothing for the
  -- file, and nil keeps the previous behaviour for a caller that predates the field. Unknown is not
  -- yes: a record this code cannot read refuses the edit by name instead of passing for "no record".
  local page,page_problem
  if pages==false then
    page=nil
  elseif pages~=nil then
    page,page_problem=readable_pages(pages)
    if not page then return {error=page_problem,path=args.path,effect='none'} end
  elseif scope then
    page=M.pages_for(scope,args.path)
  end
  if page~=nil then
    for _,r in ipairs(ranges) do
      if covered_pages(page,hash,r.a,r.b)==false then
        local anchor_line=line_of(text,r.a)
        local anchor_last_line=line_of(text,r.b)
        -- The call that shows the anchor, built here so the caller does not have to derive it: the line
        -- it is on, plus the lines the anchor itself covers and a little after, so quoting it needs no
        -- second look. It is a call, not a sentence, and it is the shape `read` takes: `offset` is the
        -- LINE (`file_tools.M.read` reads it as one) and `limit` is a count of lines. Spelled this way
        -- because the first draft of this refusal said `line`, which `read` does not accept - the round
        -- it was meant to save went on a `schema_extra` instead.
        local limit=math.min(math.max(anchor_last_line-anchor_line+4,12),200)
        return {error='edit_anchor_outside_read_page',path=args.path,edit=r.index,
          anchor_byte=r.a,anchor_line=anchor_line,
          anchor_last_byte=r.b,anchor_last_line=anchor_last_line,
          pages=page and page.ranges or nil,
          served=served_lines(page),
          next={read={path=args.path,offset=anchor_line,limit=limit}},
          note='this session read only part of this file: some of the bytes the anchor covers were '
            ..'never returned by a read. Read from line '..anchor_line..' (read takes offset for the '
            ..'line and limit for the count) and quote the bytes from that page, or read the whole '
            ..'file; a whole-file read of the same version clears this.'}
      end
    end
  end
  table.sort(ranges,function(a,b)return a.a<b.a end)
  local parts,position={},1
  for _,r in ipairs(ranges) do
    if r.a<position then return {error='overlapping_edits',edit=r.index} end
    parts[#parts+1]=text:sub(position,r.a-1);parts[#parts+1]=r.text;position=r.b+1
  end
  parts[#parts+1]=text:sub(position)
  local updated=table.concat(parts)
  -- What each range actually replaced, so the caller can see the address it hit instead of assuming it.
  -- A slice inside a receipt is in-bounds or refused and never diagnosed: the receipt proves the page,
  -- not the part of it the caller meant. No refusal can catch a wrong-but-in-bounds slice, so this echo
  -- is the evidence, and reading it is part of using the form.
  local replaced={}
  for _,r in ipairs(ranges) do
    local first_line=line_of(text,r.a)
    local last_line=line_of(text,r.b)
    local body=r.target:sub(-1)=='\n' and r.target:sub(1,-2) or r.target
    replaced[#replaced+1]={edit=r.index,first_line=first_line,last_line=last_line,
      lines=last_line-first_line+1,bytes=#r.target,sha256=host.sha256(r.target),
      first=snippet(body:match('^[^\r\n]*') or ''),last=snippet(body:match('[^\r\n]*$') or '')}
  end
  local plan={path=args.path,before=text,after=updated,
    result={ok=true,path=args.path,edits=#ranges,previous_version=hash,version=host.sha256(updated),replaced=replaced}}
  if prepare_only then return plan end
  local result=M.apply(plan,record)
  -- The caller on another node asked for the two texts so it can record the change in its OWN session
  -- (mission remote-edit-first-class, item 2): its change record, its undo, its diff card. Attached
  -- only when the write landed, so a refused or unchanged edit carries no change to record. The bound
  -- (the store's own cap) is applied where the record is written, not here: this module does not own it.
  if want_change and type(result)=='table' and result.applied then
    result.change={path=plan.path,before=plan.before or '',after=plan.after}
  end
  return result
end
return M

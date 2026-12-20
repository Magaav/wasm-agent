-- Whole-result budget packing for a batch of independent reads (the `tool_call` calls form, and a
-- script's tool_call batch). Never refetch a continuation. It outlived the `*_many` tools that first used
-- it: the paging is a property of the batch, not of one tool name.
local json=dofile('lua/vendor/json.lua')
local output=dofile('lua/core/pure.lua')('lua/core/tool_output.lua')
local M={}
local PREFIX='batch.cursor.v2:'
local function decode(raw)local ok,value=pcall(json.decode,tostring(raw or ''));return ok and type(value)=='table' and value or nil end
local function save(record)
 local id=host.uuid();local value=json.encode(record)
 local r=decode(host.sql_exec('INSERT OR IGNORE INTO meta(key,value) VALUES(?,?)',json.encode({PREFIX..id,value})))
 if not r or r.error or r.ok~=true or r.changes~=1 then error('batch_cursor_store_failed') end
 return id
end
local function artifact(ref,owner)
 if type(ref)~='table' or type(ref.sha256)~='string' or not ref.sha256:match('^%x+$') or #ref.sha256~=64 then return nil,'batch_snapshot_invalid' end
 local text=host.read_file(output.artifact_path(ref.sha256:lower()))
 if not text or #text~=ref.bytes or host.sha256(text)~=ref.sha256 then return nil,'batch_snapshot_changed' end
 local value=decode(text);if not value or type(value.results)~='table' then return nil,'batch_snapshot_invalid' end
 if owner=='tool_call' then
  local contract=dofile('lua/core/json_contract.lua');local tree=contract.parse(text);local nodes=contract.at(tree,{'results'})
  if not nodes or nodes.kind~='array' or #nodes.children~=#value.results then return nil,'batch_snapshot_invalid' end
  local function retain(decoded,node)
   if type(decoded)~='table' then return end
   setmetatable(decoded,{__json_raw=contract.raw(text,node)})
   for key,child in pairs(node.children or {})do retain(decoded[key],child) end
  end
  for i,node in ipairs(nodes.children)do
   if type(value.results[i])~='table' then return nil,'batch_snapshot_invalid' end
   -- Lua field access remains; every table serializes its exact retained fragment.
   -- Plain decode loses nested nulls and empty-object distinctions.
   retain(value.results[i],node)
  end
 end
 return value
end
local function envelope(total,first,owner,ref,original)
 local outcomes={}
 for i=1,total do
  local item=original and original.results[i]
  outcomes[i]={index=i,ok=item~=nil and item.error==nil and item.ok~=false}
 end
 return {ok=original and original.ok or false,failed=original and original.failed or total,
  results={},outcomes=outcomes,total=total,first_index=first,last_index=first-1,
  complete=false,has_more=true,full_result=ref,next_cursor=string.rep('0',36),
  note='Whole results packed within the unchanged view budget. Follow next_cursor with '..owner..'; cached originals are not refetched. Item positions start at first_index. Versions, errors, images and edit receipts remain exact.'}
end
-- Reserve the largest one-slot wrapper before file_tools.read creates its byte cursor and
-- edit receipt. All outcomes false, widest byte count, real escaped artifact path. Each slot
-- may fill its own page; dividing by the number of reads would needlessly split small files.
function M.read_budget(total,owner)
 local ref=output.reference(string.rep('0',64),math.maxinteger)
 local view=envelope(total,total,owner,ref)
 return output.MAX_BYTES-#json.encode(view)
end
local function page(original,scope,ref,first,owner)
 owner=owner or 'tool_call'
 local total=#original.results
 if type(first)~='number' or first%1~=0 or first<1 or first>total then return {error='batch_cursor_invalid'} end
 local view=envelope(total,first,owner,ref,original)
 for i=first,total do
  view.results[#view.results+1]=original.results[i];view.last_index=i
  if #json.encode(view)>output.MAX_BYTES then view.results[#view.results]=nil;view.last_index=i-1;break end
 end
 if #view.results==0 then return {error='batch_item_exceeds_budget',index=first,full_result=ref} end
 view.complete=view.last_index==total;view.has_more=not view.complete
 if view.has_more then view.next_cursor=save({scope=scope,ref=ref,first=view.last_index+1,owner=owner}) else view.next_cursor=nil end
 if #json.encode(view)>output.MAX_BYTES then error('batch_page_exceeds_budget') end
 return view
end
function M.start(original,scope,owner)
 local encoded=json.encode(original)
 if #encoded<=output.MAX_BYTES then return original end
 local ref=output.store(encoded)
 return page(original,scope,ref,1,owner)
end
function M.resume(cursor,scope,owner)
 if type(cursor)~='string' or not cursor:match('^[a-f0-9%-]+$') or #cursor~=36 then return {error='batch_cursor_invalid'} end
 local rows=decode(host.sql_query('SELECT value FROM meta WHERE key=?',json.encode({PREFIX..cursor})))
 if not rows or rows.error then return {error='batch_cursor_store_unreadable'} end
 local record=rows[1] and decode(rows[1].value)
 if not record then return {error='batch_cursor_not_found'} end
 if (record.owner or 'tool_call')~=(owner or 'tool_call') then return {error='batch_cursor_tool_changed'} end
 if record.scope~=scope then return {error='batch_cursor_scope_changed'} end
 local original,err=artifact(record.ref,owner);if not original then return {error=err} end
 return page(original,scope,record.ref,record.first,owner)
end
return M

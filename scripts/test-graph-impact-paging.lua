-- Actual native graph facade, oversized diagnostics, private source only.
-- The graph is a WASI component: install the pinned one built from this tree into this test's own home,
-- or skip by name on a machine that cannot build it (scripts/lib/test-components.lua).

-- The graph is OFF by default on every node from G (docs/GRAPH.md, 23/11): this row drives it, so it
-- switches it on in its own home and refuses if the switch did not take.
local graph_on_ok, graph_on_why = dofile('scripts/lib/test-graph-on.lua').enable()
if not graph_on_ok then error('graph-on: ' .. tostring(graph_on_why)) end
local components = dofile('scripts/lib/test-components.lua')
local seeded, why = components.require('graph')
if not seeded then
 if (host.getenv('WA_FAST_COMPONENT_SOURCE') or '')~='' then error(why) end
 components.skip('graph-impact-paging', why); return
end
local json=dofile('lua/vendor/json.lua')
local graph=dofile('lua/core/graph.lua')
local paths=dofile('lua/core/paths.lua')
local root=paths.data()..'/impact-paging'
local source={};local lines={}
for i=1,28 do
 source[#source+1]='local setting_'..i..' = '..i
 source[#source+1]='function changed_'..i..'() unknown_'..i..'(); return '..i..' end'
 lines[#lines+1]=i*2-1;lines[#lines+1]=i*2
end
assert(host.write_file(root..'/source.lua',table.concat(source,'\n')..'\n'))
for i=1,8 do assert(host.write_file(root..'/caller_'..i..'.lua','function caller_'..i..'() return changed_'..i..'() end\n'))end
local indexed,index_error=graph.index({root=root});assert(indexed,index_error)
local patch={root=root,changes={{path='source.lua',lines=lines}}}
local all,err=graph.impact(patch,{direction='inbound',depth=1,limit=200,max_bytes=200000})
assert(all,err);assert(not all.truncated)
local checks=0
local function ok(v,msg)assert(v,msg);checks=checks+1 end
local function streams(p)
 return {p.impact.rows,p.changed_symbols.rows,p.coverage.gaps,p.coverage.unresolved_calls.rows}
end
-- The same omission in the full and paged answers used to pass. Anchor both to the fixture.
ok(type(all.generation)=='string' and all.generation~='' and all.freshness=='verified_snapshot','full verified snapshot')
local expected=streams(all)
local callers,changed,gaps,unknown=table.unpack(expected)
ok(#callers==8 and #changed==28 and #gaps==28 and #unknown==28,'fixture stream sizes')
for i,row in ipairs(callers)do
 ok(row.name=='caller_'..i and row.path==row.name..'.lua' and row.hop==1,'caller '..i)
end
for i,row in ipairs(changed)do
 ok(row.name=='changed_'..i and row.line==2*i and row.path=='source.lua','changed symbol '..i)
 ok(gaps[i].line==2*i-1 and gaps[i].path=='source.lua','gap '..i)
 ok(unknown[i].target=='unknown_'..i and unknown[i].symbol.name==row.name and unknown[i].line==row.line,'unresolved call '..i)
end
for _,budget in ipairs({2048,12000,24000})do
 local cursor;local pages=0;local seen={0,0,0,0}
 repeat
  local page,error=graph.impact(patch,{direction='inbound',depth=1,limit=200,max_bytes=budget,cursor=cursor})
  ok(page~=nil,error);ok(#json.encode(page)<=budget,'whole Lua JSON bound')
  pages=pages+1;ok(pages<200,'nonadvancing cursor')
  ok(page.generation==all.generation and page.freshness=='verified_snapshot','same verified snapshot')
  for i,stream in ipairs(streams(page))do
   for _,row in ipairs(stream)do
    seen[i]=seen[i]+1
    ok(json.encode(row)==json.encode(expected[i][seen[i]]),'exact stream '..i..' row '..seen[i])
   end
  end
  ok(page.next_cursor==page.impact.next_cursor,'compatibility cursor')
  local next=page.next_cursor;ok(next==nil or next~=cursor,'cursor advances');cursor=next
 until not cursor
 for i,stream in ipairs(expected)do ok(seen[i]==#stream,'all rows once, stream '..i) end
end
print(json.encode({ok=true,checks=checks,skipped=0,paid_calls=0,scope='native impact full-response pagination'}))

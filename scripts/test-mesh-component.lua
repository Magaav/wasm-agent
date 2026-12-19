-- Direct wa:mesh WIT calls in the row's scratch home, including tickets and rosters
-- signed by its ephemeral identity. WA_MESH_COMPONENT switches the Rust router,
-- not host.mesh. The wrapper tests that router separately against the native path.
local json = dofile('lua/vendor/json.lua')
local function eq(actual, expected, label)
  if actual ~= expected then
    error(('%s: expected %s, got %s'):format(label, tostring(expected), tostring(actual)), 2)
  end
end

-- The installed loader checks its own pin. The development override bypasses it.
local wasm = host.getenv('WA_MESH_COMPONENT_WASM') or ''
local required = wasm ~= '' or host.getenv('WA_MESH_COMPONENT') == '1'
if wasm ~= '' then
  local pin = (host.read_file(wasm .. '.sha256') or ''):match('^%s*(%x+)%s*$')
  assert(pin and #pin == 64, 'missing mesh pin: ' .. wasm)
  eq(host.file_sha256(wasm), pin:lower(), 'mesh artifact SHA-256')
end
if not required and type(host.mesh) ~= 'function' then
  print('SKIP mesh component: no host.mesh (0 WIT answers)')
  return
end

local answers = 0
local function call(request)
  local reply = json.decode(host.mesh(json.encode(request)))
  eq(reply.op, request.op, 'mesh reply operation')
  return reply
end
local function answer(request, reply, refusal)
  eq(reply.ok, true, request.op .. ': ' .. tostring(reply.error))
  eq(reply.error, nil, request.op .. ' error')
  if refusal then
    eq(reply.result, nil, request.op .. ' unexpected result')
    if refusal ~= true then eq(reply.refused.error, refusal, request.op .. ' refusal') end
  else
    eq(reply.refused, nil, request.op .. ' unexpected refusal')
    assert(reply.result ~= nil, request.op .. ': missing result')
  end
  answers = answers + 1
  if refusal then return reply.refused end
  return reply.result
end
local function ask(request, refusal)
  return answer(request, call(request), refusal)
end

-- Only an absent optional install may skip. A pin, link or execution failure is red.
local read_op = { op = 'verb', capability = 'read' }
local probe = call(read_op)
if not required and probe.ok == false and probe.error == 'component_unavailable:component_not_installed:mesh' then
  print('SKIP mesh component: ' .. probe.error .. ' (0 WIT answers)')
  return
end
eq(answer(read_op, probe), 'read', 'verb for read')

local function node(id, name, level, revoked)
  return { id = id, public_key = id .. id, name = name, level = level, addresses = {}, revoked_at = revoked or 0 }
end
local laptop, oracle = node('aa', 'laptop', 0), node('bb', 'oracle', 1)
local phone, guest = node('cc', 'phone', 1), node('dd', 'guest', 2)
local stolen = node('ee', 'stolen', 0, 1762000050)
local read = { caller = '*', target = laptop.id, verb = 'read', effect = 'allow' }
local allow = { caller = '*', target = laptop.id, verb = 'control', effect = 'allow' }
local deny = { caller = '*', target = laptop.id, verb = 'control', effect = 'deny' }
local function decide(caller, target, verb, allowed, reason, grants)
  local verdict = ask({ op = 'decide', caller = caller, target = target, verb = verb,
    now = 1762000100, grants = grants or {} })
  local label = caller.name .. ' -> ' .. target.name .. ' ' .. verb
  eq(verdict.allow, allowed, label .. ' allow')
  eq(verdict.reason, reason, label .. ' reason')
end

decide(laptop, oracle, 'control', true, 'hierarchy_allowed')
decide(oracle, phone, 'control', true, 'hierarchy_allowed')
decide(oracle, laptop, 'control', false, 'hierarchy_denied')
decide(laptop, guest, 'read', true, 'hierarchy_allowed')
decide(oracle, laptop, 'read', true, 'grant_allowed', { read })
decide(oracle, laptop, 'control', false, 'hierarchy_denied', { read })
decide(oracle, laptop, 'control', false, 'grant_denied', { allow, deny })
decide(oracle, laptop, 'control', false, 'grant_denied', { deny, allow })
decide(stolen, laptop, 'read', false, 'revoked', { read })
decide(laptop, stolen, 'read', false, 'revoked')
decide(laptop, laptop, 'read', false, 'self_call', { read })

for capability, want in pairs({ grep = 'read', bash = 'control', write_file = 'control', something_new = 'call' }) do
  eq(ask({ op = 'verb', capability = capability }), want, 'verb for ' .. capability)
end

-- ---- the audit line, character for character ----------------------------------------------------
-- The ids are the eight characters `Event::new` keeps (`short()`), because that is what the native
-- event carries by the time it is rendered; the renderer prints the fields it is given.
local line = ask({ op = 'render_audit', event = {
  kind = 'call', from = '8c11f0a2', to = '3f2a91cd',
  from_level = 0, to_level = 1, verb = 'control', decision = 'allow', reason = 'hierarchy_allowed',
  transport = 'direct:lan', addr_class = 'private', ok = true, status = 200, ms = 41, attempt = 1,
} })
eq(line,
  'mesh call from=8c11f0a2 to=3f2a91cd levels=0->1 verb=control decision=allow reason=hierarchy_allowed '
    .. 'transport=direct:lan addr_class=private ok=true status=200 ms=41 attempt=1',
  'the audit line is the one the node writes')

-- ---- the dial order: the roster's own list first, cheapest class first, then what was learned -----
local ordered = ask({ op = 'addresses',
  target = { id = 'aa', public_key = 'aaaa', name = 'laptop', level = 0, revoked_at = 0,
             addresses = { '147.15.64.233:8891', '192.168.1.10:8891' } },
  learned = { '8.8.8.8:8891', '10.0.0.4:8891' } })
eq(table.concat(ordered, ','), '192.168.1.10:8891,147.15.64.233:8891,10.0.0.4:8891,8.8.8.8:8891',
  'a private address is tried before a public one, the roster before the cache')

-- ---- the attestation's bytes, which the node signs (no key here) --------------------------------
local composed = ask({ op = 'attest_message', node_id = '3f2a', caller = '8c11', verb = 'read',
  capability = 'sessions', caller_signature = 'ab12', ts = 1762000000 })
-- The same string `wa_mesh_core::attest::message` composes, and the one `lua/core/server.lua`
-- reconstructs for `action = "mesh-allow"`: the domain, this node, the timestamp, and the hash of the
-- caller|verb|capability|request-signature material.
eq(composed, 'mesh-allow|3f2a|1762000000|e9f4625e7b10c0e8da7446218863174bdbca08ffcb272c5e4e1a322f22104cab',
  'the attestation message is the one the node signs')

-- Sign exactly the guest's message. A refusal is a successful WIT answer, not a host error.
local identity = json.decode(host.node_identity())
local id, key, ts = identity.node_id, identity.public_key, 1762000000
eq(#id, 32, 'scratch node id')
local function sign(text) return assert(json.decode(host.sign(text)).signature) end
local message = ask({ op = 'attest_message', node_id = id, caller = '8c11', verb = 'read',
  capability = 'sessions', caller_signature = 'ab12', ts = ts })
local function ticket(signature, binding, age, refusal)
  return ask({ op = 'verify_ticket', node_id = id, node_public_key = key, now = ts + age,
    caller_signature = binding, ticket = { caller = '8c11', verb = 'read', capability = 'sessions',
      ts = ts, signature = signature } }, refusal)
end
local signature = sign(message)
local bound = ticket(signature, 'ab12', 300)
eq(bound.node_id, id, 'ticket node')
eq(bound.caller, '8c11', 'ticket caller')
eq(bound.verb, 'read', 'ticket verb')
eq(bound.capability, 'sessions', 'ticket capability')
eq(bound.ts, ts, 'ticket timestamp')
ticket('', 'ab12', 0, 'attestation_absent')
ticket(signature, 'ef34', 0, 'attestation_bad_signature')
eq(ticket(signature, 'ab12', 301, 'attestation_stale').age, 301, 'ticket age')

-- Roster::canonical signs the fields in declaration order, not Lua table order.
local nodes = string.format(
  '[{"node_id":"%s","public_key":"%s","name":"laptop","level":0,"addresses":["127.0.0.1:8891"],"revoked_at":0}]', id, key)
local function roster(expires, unsigned)
  local bytes = ('mesh-roster-v1|ohana-1|%d|%d|{"nodes":%s}'):format(ts, expires, nodes)
  return string.format(
    '{"version":1,"fleet":"ohana-1","issued_at":%d,"expires_at":%d,"signature":"%s","nodes":%s}',
    ts, expires, unsigned and '' or sign(bytes), nodes)
end
local function verify(document, signer, refusal)
  return ask({ op = 'verify_roster', document = document, key = signer, now = ts + 100 }, refusal)
end
local document = roster(0)
local facts = verify(document, key)
eq(facts.fleet, 'ohana-1', 'roster fleet')
eq(facts.levels[1].id, id, 'roster node')
eq(facts.levels[1].level, 0, 'roster level')
eq(#facts.fingerprint, 16, 'fingerprint length')
verify(document, string.rep('a', 64), 'roster_unverified:bad_signature')
verify(roster(0, true), key, 'roster_unverified:bad_signature')
verify(roster(ts + 50), key, 'roster_expired')
verify(roster(0, true), 'short', 'mesh.roster_key:expected_64_hex_characters')
local malformed = verify('{}', string.rep('a', 64), true)
assert(malformed.error:find('not a valid roster', 1, true), malformed.error)

-- An invalid operation fails at the host, so it does not count as a WIT answer.
local unknown = call({ op = 'delete_everything' })
eq(unknown.ok, false, 'unknown operation')
eq(unknown.error, 'invalid_mesh_request:unknown_op:delete_everything', 'unknown operation error')
print(('mesh-component: ok (%d direct WIT answers)'):format(answers))

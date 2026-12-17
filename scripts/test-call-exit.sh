#!/usr/bin/env bash
# Run the real CLI dispatcher with local replies, without contacting a peer.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "$PWD/.call-exit.XXXXXX")
trap 'rm -r -- "$scratch"' EXIT
cat > "$scratch/reply.lua" <<'LUA'
local load_module = dofile
function dofile(path)
  if path == 'lua/core/nodes.lua' then
    return { remote_call = function(node, capability, payload)
      assert(node == 'fixture' and capability == 'status' and payload.probe == true)
      if host.getenv('CALL_EXIT_FIXTURE') == 'refused' then
        return { error = 'mesh_refused', reason = 'fixture refusal', transport = 'mesh' }
      end
      return { ok = true, result = 'fixture success' }
    end }
  end
  return load_module(path)
end
dofile('lua/core/init.lua')
LUA

check() {
  local mode=$1 expected=$2 reply status=0
  reply=$(WASM_AGENT_LUA_ROOT="$PWD" WASM_AGENT_HOME="$scratch" \
    CALL_EXIT_FIXTURE="$mode" WA_SCRIPT="$scratch/reply.lua" \
    "${WA_BIN:-wa}" --db "$scratch/memory.db" call fixture status '{"probe":true}') || status=$?
  printf '%s: exit=%s stdout=%s\n' "$mode" "$status" "$reply"
  python3 -c 'import json, sys; assert json.loads(sys.argv[1]) == json.loads(sys.argv[2])' "$reply" "$3"
  test "$status" -eq "$expected"
}

check success 0 '{"ok":true,"result":"fixture success"}'
check refused 1 '{"error":"mesh_refused","reason":"fixture refusal","transport":"mesh"}'

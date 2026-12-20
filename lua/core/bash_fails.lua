-- A FAILING COMMAND IN A SCRIPT THROWS (bash contract item D, brief bash-fails-loudly, Victor 30/11).
--
-- Measured before this file: an agent's script ran `curl ... && tar ...`, the chain exited 1, and the script ended
-- with `return r.stdout` - so the model read "" and re-ran the command split in two, twice. The result DID carry
-- code and stderr; the script threw them away. Inside run(code=...) a non-zero exit of tools.bash (here, and on a
-- peer through tools.remote({capability:"bash"})) is now an error the script can catch, and uncaught it is the
-- run's answer: the exit, the stderr tail, the stdout tail.
--
-- The one owner of three questions (Law 17):
--   * which exits are an ANSWER, not a failure - `EXPECTED_NO`, by name, nothing guessed beyond it;
--   * the script-only argument `nothrow` (taken out before the tool's schema sees it, like `wait_s`);
--   * the thrown value: the command's own fields plus a message the run renders in a few lines.
-- The native (non-script) bash call is unchanged: its answer already shows the exit. A timeout, a kill and a
-- refusal keep their own codes (they carry `error`, so they never reach this file's rule).
-- Saved spells are not scripts: their steps run through host.exec (lua/core/spells.lua run_step) and are untouched.
local M = {}

local json = dofile('lua/vendor/json.lua')

-- Exit 1 from these, when one is the LAST command of the line, is "no": no match, a difference, a false test,
-- a path that is missing. scripts/test-bash-fails-loudly.lua has a row per entry.
M.EXPECTED_NO = { grep = true, rg = true, egrep = true, fgrep = true, diff = true, test = true, ['['] = true,
  find = true, ['git diff'] = true, ['git grep'] = true }

-- git options that take a separate value, so `git -C dir diff` is still `git diff`.
local GIT_VALUE = { ['-C'] = true, ['-c'] = true, ['--git-dir'] = true, ['--work-tree'] = true }

-- The name of the last command of a shell line: `grep`, `git diff`, ... or nil. Splits on ; && || | & and
-- newlines outside quotes, drops leading VAR=value words, a leading `!`, `(`/`{`, and a path (`/usr/bin/grep`).
function M.last_command(command)
  if type(command) ~= 'string' then return nil end
  local last, current, quote = '', {}, nil
  local conditional, last_conditional = false, false
  local i, n = 1, #command
  while i <= n do
    local c = command:sub(i, i)
    if quote then
      if c == quote then quote = nil elseif c == '\\' and quote == '"' then current[#current + 1] = c; i = i + 1; c = command:sub(i, i) end
      current[#current + 1] = c
    elseif c == "'" or c == '"' then quote = c; current[#current + 1] = c
    elseif c == '\\' then current[#current + 1] = command:sub(i, i + 1); i = i + 1
    elseif c == ';' or c == '|' or c == '&' or c == '\n' then
      local text = table.concat(current)
      if text:match('%S') then last, last_conditional = text, conditional end
      -- Only an unquoted && in the final AND-list can skip its last pipeline on failure.
      if command:sub(i, i + 1) == '&&' then
        conditional, i = true, i + 1
      elseif command:sub(i, i + 1) == '||' then
        conditional, i = false, i + 1
      elseif c == ';' or (c == '\n' and text:match('%S')) then
        conditional = false
      end
      current = {}
    else current[#current + 1] = c end
    i = i + 1
  end
  local text = table.concat(current)
  if text:match('%S') then last, last_conditional = text, conditional end
  local words = {}
  for word in last:gmatch('%S+') do words[#words + 1] = word end
  local at = 1
  while words[at] and (words[at] == '!' or words[at] == '(' or words[at] == '{' or words[at]:match('^[%a_][%w_]*=')) do at = at + 1 end
  local first = words[at]
  if not first then return nil end
  first = first:gsub('^[({]+', ''):match('([^/]+)$') or first
  if first ~= 'git' then return first, last_conditional end
  local k = at + 1
  while words[k] and words[k]:sub(1, 1) == '-' do
    if GIT_VALUE[words[k]] then k = k + 1 end
    k = k + 1
  end
  return words[k] and ('git ' .. words[k]) or 'git', last_conditional
end

function M.expected_no(command, code, stderr)
  if code ~= 1 then return false end
  local name, conditional = M.last_command(command)
  -- A diagnostic plus a conditional search is ambiguous, not proof of a miss. Preserve the
  -- exit and stderr instead of suppressing the failure on the strength of a command name.
  if conditional and type(stderr) == 'string' and stderr:match('%S') then return false end
  return name ~= nil and M.EXPECTED_NO[name] == true
end

-- Is this call a command (bash here, or bash on a peer: the same tool, with its node - tools.at(node).bash)?
function M.is_command(tool, params)
  return tool == 'bash'
end

-- Takes `nothrow` out of a command call's argument text before its schema sees it. Answers the text, the flag
-- and an error code when the value is not a boolean. Any other tool keeps the name, and its schema refuses it.
function M.strip(tool, raw)
  if type(raw) ~= 'string' or not raw:find('nothrow', 1, true) then return raw, false end
  local ok, decoded = pcall(json.decode, raw)
  if not ok or type(decoded) ~= 'table' or decoded.nothrow == nil or not M.is_command(tool, decoded) then return raw, false end
  local flag = decoded.nothrow
  decoded.nothrow = nil
  if type(flag) ~= 'boolean' then return raw, false, 'invalid_nothrow' end
  return json.encode(decoded), flag
end

local function tail(text, limit)
  text = tostring(text or ''):gsub('%s+$', '')
  if #text <= limit then return text end
  local cut = #text - limit + 1
  while cut <= #text do
    local byte = text:byte(cut)
    if byte < 0x80 or byte >= 0xC0 then break end
    cut = cut + 1
  end
  return '...' .. text:sub(cut)
end

-- The thrown value for a command that RAN and exited non-zero, or nil when the answer returns as it is:
-- exit 0, an expected "no", nothrow, or a shape that is not a finished command (a pending handle, a timeout,
-- a kill and a refusal all carry `error` or no exit). `value` is the script's view of the answer.
function M.thrown(tool, params, value, nothrow)
  if nothrow or not M.is_command(tool, params) or type(value) ~= 'table' then return nil end
  local code = tonumber(value.code or value.process_exit_code)
  if code == nil or code == 0 or value.error ~= nil or value.timed_out == true or value.cancelled == true
    or value.output_complete == false then return nil end
  local command = tostring(params.command or '')
  if M.expected_no(command, code, value.stderr) then return nil end
  local out = {}
  for key, item in pairs(value) do out[key] = item end
  out.code, out.ok, out.status = code, false, nil
  out.command = command
  out.error = 'bash_exit'
  local shown = command:gsub('%s+', ' ')
  if #shown > 80 then shown = shown:sub(1, 77) .. '...' end
  local lines = { '`' .. shown .. '` exited ' .. code .. ((type(params) == 'table' and params.node ~= nil) and (' on ' .. tostring(params.node)) or '') }
  local err, std = tail(value.stderr, 400), tail(value.stdout, 200)
  if err ~= '' then lines[#lines + 1] = 'stderr: ' .. err end
  if std ~= '' then lines[#lines + 1] = 'stdout: ' .. std end
  out.message = table.concat(lines, '\n')
  out.fix = 'catch it for code, stdout and stderr, or pass nothrow: true to get the result back.'
  -- Diagnose the parser, not just exit 2: grep errors, usage errors and explicit exits
  -- share that status. Never rewrite a command or suggest replaying earlier effects.
  if err:find('unexpected EOF while looking for matching', 1, true)
      or err:find('syntax error near unexpected token', 1, true)
      or err:find('unterminated string literal', 1, true)
      or err:find('regex parse error', 1, true) then
    out.fix = 'Check quoting: JavaScript can consume backslashes before Bash sees them. '
      .. 'Put literal text in run.raw (raw: {script: "..."}) and use tools.bash({command:raw.script}), '
      .. 'or tools.bash({command:"python3 -",stdin:raw.script}) for Python. ' .. out.fix
  end
  out.input = tool
  local redacted = dofile('lua/core/redact.lua').value(out, { tool = tool, args = params })
  return redacted
end

return M

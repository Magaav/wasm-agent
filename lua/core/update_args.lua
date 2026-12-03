-- WHAT THIS NODE'S OWN `wa update` ACCEPTS, AND A REFUSAL FOR EVERY OTHER WORD.
--
-- MEASURED 03/12 (STEP 0 of mission wa-update-is-as-plain-as-mise-upgrade, the avell update rehearsal):
-- the local branch of `wa update` read the four flags it knew with a loop that had no `else`, so ANY other
-- word was silently dropped and the update ran anyway. `wa update --rollback` therefore queued a deploy and
-- followed it to the end - the one command an operator reaches for when an update went wrong did the thing
-- it was meant to undo. A flag this command does not know is a refusal that NAMES it, never an update.
--
-- The remote form (`wa update <node> ...`) owns its own flags and is parsed first
-- (lua/core/remote_update.lua, M.cli, which returns nil when the word after `update` is a flag); by the time
-- this module is asked, the first word after `update` is nil or a flag. Bare words are node names and never
-- reach here.
--
-- Pure: no IO, no host call. `scripts/test-update-args.lua` drives it with tables, and the same module is
-- what lua/core/init.lua uses, so the refusal an operator reads is the parse the row tested.
local M = {}

-- The flags of THIS node's update: flag -> the field it sets. One list, so the parser, the refusal and the
-- usage line cannot disagree about what the command accepts.
M.LOCAL = {
  ["--check"] = "check",
  ["--follow"] = "follow",
  ["--detach"] = "detach",
  ["--verbose"] = "verbose",
  -- `wa update --rollback` on THIS node (Fable 03/12 13:28Z). Before it was a flag this command knew, it was
  -- read as a plain `wa update` and queued a deploy - the one command an operator reaches for after a bad
  -- install did the thing it was meant to undo. What performs it is scripts/rollback-node.sh, handed to the
  -- sentinel by lua/core/update.lua M.rollback: one owner for putting a pair back.
  ["--rollback"] = "rollback",
}

-- A flag that takes the next word as its value. It is not refused here; the value is captured into
-- `values[flag]` so the branch that owns it cannot disagree with the parse about which word it was.
-- `--accept <id>` is the detached side of a request this node already took; `--reason <text>` is recorded
-- with a rollback (and with a deploy request) instead of being invented for the operator.
M.TAKES_VALUE = {
  ["--accept"] = true,
  ["--reason"] = true,
}

-- Flags that are real, but belong to ANOTHER form of the same verb. "Unknown" would send an operator
-- looking for a typo that is not there, so each one names where it lives. `--all`, `requests` and `--accept`
-- are not here: they are answered before this module is reached.
M.ELSEWHERE = {
  ["--binary"] = "`wa update <node> --binary` asks another node for the published release",
  ["--tree"] = "`wa update <node> --tree` asks another node for its tree deploy (this node's own update IS the tree deploy)",
  ["--release"] = "`wa update <node> --release` asks another node for the verified bundle",
  ["--commit"] = "`wa update <node> --commit <sha>` names the commit another node installs",
  ["--to"] = "`wa update <node> --to <sha>` moves another node to a commit and pins it there",
  ["--status"] = "`wa update <node> --status` reads what another node installed",
  ["--pin"] = "`wa update <node> --pin` records a pin on another node; this node's pin is `wa pin`",
  ["--unpin"] = "`wa update <node> --unpin --reason <text>` releases a pin on another node",
  ["--force"] = "`wa update <node> --force --reason <text>` overrides a refusal on another node",
  ["--reason"] = "`--reason <text>` explains a remote request (`wa update <node> --reason ...`)",
  ["--json"] = "`--json` is the remote form's output shape (`wa update <node> --json`)",
}

-- The line an operator can act on, in one place so `--help` and a refusal cannot drift.
function M.usage()
  return {
    "usage: wa update [--check] [--follow|--detach] [--verbose]   update THIS node",
    "       wa update --rollback [--reason <text>]                 put back the pair the last install replaced",
    "       wa update <node> [--commit <sha>] [--binary|--tree|--release] [--rollback] [--status]   another node",
  }
end

local function refusal(word, where, bare)
  local lines = {
    "wa update: " .. word .. (bare and " is not a flag" or " is not a flag of this node's update") ..
      ", so nothing was read, written or queued.",
  }
  for _, line in ipairs(M.usage()) do lines[#lines + 1] = "  " .. line end
  if where and where ~= "" then
    lines[#lines + 1] = "  " .. word .. ": " .. where
  else
    lines[#lines + 1] = "  a flag this command does not know is refused, never ignored: it used to be read as a plain `wa update` and queue a deploy"
  end
  return { ok = false, status = "unknown_flag", error = "unknown_flag", flag = word, lines = lines }
end

-- <argv> (argv[1] == "update") -> the flags, or a refusal that names the word.
function M.parse(argv)
  local out = { ok = true, check = false, follow = false, detach = false, verbose = false,
                rollback = false, values = {} }
  local i = 2
  while argv and argv[i] ~= nil do
    local word = tostring(argv[i])
    if M.LOCAL[word] then
      out[M.LOCAL[word]] = true
    elseif M.TAKES_VALUE[word] then
      out.values[word] = argv[i + 1]   -- captured, not consumed silently: the owning branch reads it here
      i = i + 1
    elseif word:sub(1, 1) == "-" then
      return refusal(word, M.ELSEWHERE[word])
    else
      return refusal(word, nil, true)
    end
    i = i + 1
  end
  -- FLAGS THAT CANNOT GO TOGETHER REFUSE BY NAME, the same law as an unknown flag (C1 read fix 3, Fable 03/12):
  -- a word the command would otherwise drop is a decision taken for the operator. `--reason` is read only by
  -- the rollback branch (lua/core/init.lua), so on any other local form it was silently thrown away; and a
  -- rollback is not a check, a follow or a detach - `--rollback --check` used to run the rollback and ignore
  -- the check, the opposite of what a person adding --check means.
  if M.has(argv, "--reason") then
    if not out.rollback then
      return M.conflict("--reason", "--reason is recorded with a rollback only (`wa update --rollback --reason <text>`); this node's update writes its own reason")
    end
    local value = out.values["--reason"]
    if type(value) ~= "string" or value == "" or value:sub(1, 2) == "--" then
      return M.conflict("--reason", "--reason needs the text after it (`wa update --rollback --reason <text>`)")
    end
  end
  if out.rollback then
    for _, other in ipairs({ "--check", "--follow", "--detach" }) do
      if out[M.LOCAL[other]] then
        return M.conflict("--rollback " .. other, "--rollback puts back the kept pair and cannot be combined with " .. other ..
          "; run `wa update " .. other .. "` on its own")
      end
    end
  end
  return out
end

-- <argv> <word> -> true when the word is in argv after `update`.
function M.has(argv, word)
  for i = 2, #(argv or {}) do if argv[i] == word then return true end end
  return false
end

-- A combination this command refuses: the same shape as an unknown flag (exit 2, the usage, the words named).
function M.conflict(words, why)
  local lines = { "wa update: " .. words .. " cannot be used that way, so nothing was read, written or queued." }
  for _, line in ipairs(M.usage()) do lines[#lines + 1] = "  " .. line end
  lines[#lines + 1] = "  " .. why
  return { ok = false, status = "flag_conflict", error = "flag_conflict", flag = words, lines = lines }
end

return M

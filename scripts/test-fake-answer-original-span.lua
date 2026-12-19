-- Detect on code-masked text, but cut from the original by byte span (18/11 round 2, finding 1).
-- Hermetic: the production detector is pure; no node, provider or process starts here.
local fake_answer = dofile('lua/core/fake_answer.lua')
local FENCE3, FENCE4 = "\96\96\96", "\96\96\96\96"
local SHAPE = "<result>\n<name>bash</name>\n<output>\n$ ls\nREADME.md\n</output>\n</result>"
local checks = 0
local function check(ok, message) assert(ok, message); checks = checks + 1 end
local function quoted(value) return "[" .. tostring(value) .. "]" end
local function indented(prefix) return prefix .. SHAPE:gsub("\n", "\n" .. prefix) end

local function classify(cases)
  for _, case in ipairs(cases) do
    local scan = fake_answer.scan(case[1])
    local message = case[2]
    if case.show_cut then message = message .. ": " .. tostring(scan and scan.stripped) end
    check((scan ~= nil) == (case.found == true), message)
  end
end

local example, ending = "Example:\n\n", "\n\nEnd of the example."
classify {
  { "Here is the protocol, quoted from the docs:\n" .. FENCE4 .. "\n" .. SHAPE .. "\n" .. FENCE4
      .. "\nThat is what a result looks like.", "markup inside a fenced block is documentation, not an imitation" },
  { "~~~text\n" .. SHAPE .. "\n~~~\n", "and the same inside a tilde fence" },
  { "A fixture, unterminated:\n" .. FENCE3 .. "xml\n" .. SHAPE .. "\n", "an unterminated fence is still code", show_cut = true },
  -- Indentation works with four spaces or one tab, even on the first line (18/11 round 3, item 4).
  { example .. indented("    ") .. ending, "markup inside an indented code block is code", show_cut = true },
  { example .. indented("\t") .. ending, "one tab is an indented code block too", show_cut = true },
  { indented("    "), "and so is a block that opens the message", show_cut = true },
  { indented("\t"), "in its tab spelling", show_cut = true },
  { "  " .. SHAPE, "two spaces are not an indent: a bare imitation is still fake", found = true },
  { SHAPE, "and so is one at byte 0 with no indent at all", found = true },
}

local code = FENCE3 .. "lua\nlocal x = 1\nprint(x)\n" .. FENCE3
local before = "The tool answered, so I will show it:\n\n" .. code .. "\n\nAnd here it is as markup:\n"
local after = "\n\nThat is all."
local scan = fake_answer.scan(before .. SHAPE .. after)
local stripped = scan and scan.stripped
check(scan ~= nil, "the real imitation in that message is still found")
check(scan and stripped:find(code, 1, true) ~= nil, "the model's own code block survives the cut, byte for byte: " .. quoted(stripped))
check(scan and stripped:find("That is all.", 1, true) ~= nil, "and so does the sentence after it: " .. quoted(stripped))
check(scan and stripped:find("And here it is as markup:", 1, true) ~= nil, "the prose that introduced the markup is left where it was")
check(scan and stripped:find("<output>", 1, true) == nil, "and the fabricated markup itself is gone")
check(scan and stripped == before .. after, "the stripped text is the original minus exactly that span: " .. quoted(stripped))
check(scan and scan.removed == SHAPE, "what was removed is kept verbatim, not as a bounded quote: " .. quoted(scan and scan.removed))
local blocks = scan and scan.removed_blocks
check(type(blocks) == "table" and #blocks == 1 and blocks[1] == SHAPE, "one removed block, in its own entry")
check(scan and scan.tool == "bash", "the markup names the tool it was describing: " .. tostring(scan and scan.tool))

-- Each span is cut from the original once, in order; the joined and per-block evidence must agree.
local both = fake_answer.scan("First:\n" .. SHAPE .. "\nSecond:\n" .. SHAPE)
local entries = both and both.removed_blocks
check(both ~= nil and both.blocks == 2, "two fabricated blocks are two blocks: " .. tostring(both and both.blocks))
check(both and both.removed == SHAPE .. "\n" .. SHAPE
  and type(entries) == "table" and #entries == 2 and entries[1] == SHAPE and entries[2] == SHAPE, "and both are kept verbatim")
check(both and both.stripped == "First:\n\nSecond:", "leaving the prose that held them: " .. quoted(both and both.stripped))

classify {
  { "The build passed and the tests are green.", "an ordinary answer is not markup" },
  { "The <output> element carries stdout.", "a tag mentioned in prose is prose" },
  { "Done: the command printed\n<result>\n</result>\nand exited 0.",
    "a result element alone on its line is still an imitation", found = true },
}
print(string.format("ok fake-answer-original-span: %d checks", checks))

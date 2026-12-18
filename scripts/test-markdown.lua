-- Markdown for the CLI view.
--
-- What is asserted here is the *rendering decision*, which is the part that can be wrong
-- without a model: which role a heading, a bullet, a fence and a link are given, that a long
-- line is wrapped to the terminal rather than to the byte count, and - the one that matters
-- most - that nothing in the reply is dropped on the way through. A renderer that ate a line
-- would be worse than the plain text it replaced.
--
-- `paint` is passed in, so the test reads the roles the renderer chose without a terminal:
-- the recorder keeps the plain text (what a captured transcript shows) beside the style.
local md = dofile("lua/core/markdown.lua")
local view_lib = dofile("lua/core/cli_view.lua")

local failed = 0
local checks = 0
local function ok(condition, label)
  checks = checks + 1
  if not condition then
    print("FAIL " .. label)
    failed = failed + 1
  end
end

local function has(text, needle)
  return tostring(text):find(needle, 1, true) ~= nil
end

-- A painter that records instead of colouring: the returned text is what a captured
-- transcript carries, and `roles` is what a terminal would have been told.
local function recorder()
  local pieces = {}
  local rec = {
    paint = function(text, style)
      local name
      if type(style) == "table" then name = table.concat(style, "+")
      elseif style == nil then name = "-"
      else name = style end
      pieces[#pieces + 1] = { text = tostring(text), style = name }
      return tostring(text)
    end,
  }
  function rec.role_of(needle)
    for _, piece in ipairs(pieces) do
      if piece.text:find(needle, 1, true) then return piece.style end
    end
    return nil
  end
  function rec.text()
    local out = {}
    for _, piece in ipairs(pieces) do out[#out + 1] = piece.text end
    return table.concat(out)
  end
  -- Every piece carrying a style, concatenated: what a reader would see painted that way. A role that a
  -- pattern extends by one character (a link that swallowed its full stop) is exactly what this shows.
  function rec.styled(style)
    local out = {}
    for _, piece in ipairs(pieces) do if piece.style == style then out[#out + 1] = piece.text end end
    return table.concat(out)
  end
  return rec
end

local function render(source, opts)
  local rec = recorder()
  opts = opts or {}
  opts.paint = rec.paint
  local text = md.render(source, opts)
  return text, rec
end

-- ---- the components ----------------------------------------------------------------

local _, head = render("# A heading\n\nsome words")
ok(head.role_of("heading") == "bold+underline+mdHeading", "a first-level heading is bold and underlined, as Claude Code draws it")
ok(head.role_of("words") == "-", "an ordinary paragraph is left in the terminal's own text colour")

local _, second = render("## A smaller heading")
ok(second.role_of("smaller") == "bold+mdHeading", "a second-level heading is bold too")
local _, third = render("### Deep")
ok(third.role_of("Deep") == "mdHeading", "a deeper heading keeps the colour and loses the weight")

local _, bullets = render("- one\n- two\n\n1. three")
ok(bullets.role_of("\226\128\162") == "mdListBullet", "a bullet gets pi's list-bullet colour")
ok(bullets.role_of("1.") == "mdListBullet", "an ordered list numbers in the same colour")

local _, quote = render("> quoted words")
ok(quote.role_of("quoted") == "mdQuote", "a quote's words take the quote colour")
ok(quote.role_of("\226\148\130") == "mdQuoteBorder", "and its border is drawn separately")

local _, rule = render("---")
ok(rule.role_of("\226\148\128") == "mdHr", "a horizontal rule is pi's rule colour")

-- ---- code --------------------------------------------------------------------------

local fenced = "```lua\nlocal x = 1 -- why\nprint(\"hi\")\n```"
local _, code = render(fenced)
ok(code.role_of("lua") == "mdCodeBlockBorder", "a fence's border names the language")
ok(code.role_of("local") == "syntaxKeyword", "a keyword in a fence is a keyword")
ok(code.role_of("-- why") == "syntaxComment", "a comment is a comment in the language the fence named")
ok(code.role_of("\"hi\"") == "syntaxString", "a string is a string")
ok(code.role_of("1") == "syntaxNumber", "a number is a number")
ok(code.role_of("print") == "syntaxFunction", "a name followed by a call is a function")
ok(not has(code.text(), "```"), "the fence marks themselves do not reach the screen")
ok(has(code.text(), "local x = 1"), "and the code does")

-- An untagged fence gets no comment colour rather than a guess: colouring half a line as a
-- comment because the wrong language was assumed is worse than leaving it plain.
local _, untagged = render("```\n# not necessarily a comment\n```")
ok(untagged.role_of("necessarily") == "mdCodeBlock",
  "an untagged fence colours its body and assumes no comment syntax")
ok(untagged.role_of("#") == "mdCodeBlock", "including the # that another language would call a comment")

-- ---- inline ------------------------------------------------------------------------

local _, inline = render("use `dofile` and **bold** and *italic* and [text](https://example.invalid/x)")
ok(inline.role_of("dofile") == "mdCode", "inline code is pi's code colour")
ok(inline.role_of("bold") == "bold+text", "bold is bold")
ok(inline.role_of("italic") == "italic", "italic is italic")
ok(inline.role_of("text") == "underline+mdLink", "a link's label is underlined, in the link colour")
ok(inline.role_of("https://example.invalid/x") == "underline+mdLinkUrl", "and its target too (17/11: a link reads as one)")
do
  local rendered = md.render("a ***bold-italic*** b", { paint = function(t, st) return "<" .. (type(st) == "table" and table.concat(st, "+") or tostring(st)) .. ">" .. t end })
  ok(rendered:find("<bold+italic+text>bold-italic", 1, true) and not rendered:find("*", 1, true), "***x*** is bold italic, no stray asterisks: " .. rendered)
end

-- Two bugs this test was written to catch, both of them text loss: a pattern with no capture
-- (a bare url) has no `first`, so reading only the capture dropped the whole word; and a
-- segment that begins with a space - which every segment after an inline token does - was
-- rejected rather than read from its first word, gluing the words on either side together.
local _, bare = render("see https://example.invalid/x for more")
ok(has(bare.text(), "https://example.invalid/x"), "a bare url is kept, not swallowed")
ok(has(bare.text(), "for more"), "and the words after it survive")
-- The bare-URL detector is the HOST one (host.link_span, rust/wa-term/src/links.rs): the renderer and the
-- click that copies a link ask one function, so a link underlined here is exactly the string a click on it
-- copies. A sentence's full stop and a wrapping bracket are not part of it, which is the pair the old
-- Lua pattern and the click used to disagree about.
local _, punctuated = render("see https://example.invalid/x. and (https://example.invalid/y) too")
ok(punctuated.styled("underline+mdLinkUrl") == "https://example.invalid/xhttps://example.invalid/y",
  "the links are underlined exactly, without the full stop or the bracket: " .. punctuated.styled("underline+mdLinkUrl"))
ok(has(punctuated.text(), "https://example.invalid/x. and "), "the full stop is text, not link")
ok(has(punctuated.text(), "(https://example.invalid/y)"), "the bracket is text too")
-- The links plugin (Victor 29/11, /plugins): on, every link form and every path a click can open glow neon
-- (underline+linkNeon); off, nothing changes. The switch is the host's; this stands it in for the run.
if type(host) == "table" and type(host.path_span) == "function" then
  local real = host.ux_plugin
  local _, off = render("see https://example.invalid/x and rust/wa-text/src/links.rs:12")
  ok(off.styled("underline+linkNeon") == "", "off: nothing glows")
  ok(off.role_of("rust/wa-text") == "-", "off: a path is plain text")
  host.ux_plugin = function(name) return name == "links" end
  local _, on = render("see https://example.invalid/x, edit rust/wa-text/src/links.rs:12 or `~/notes/a.md`, [docs](https://d.invalid) and 29/11 and/or /login")
  ok(on.styled("underline+linkNeon") == "https://example.invalid/xrust/wa-text/src/links.rs:12~/notes/a.mddocshttps://d.invalid",
    "on: the bare link, the path, the path in backticks and the markdown link glow, exactly: " .. on.styled("underline+linkNeon"))
  ok(has(on.text(), "29/11 and/or /login"), "a date, a pair of words and a command are text")
  host.ux_plugin = real
end

local _, spaced = render("a **b** c")
ok(has(spaced.text(), "a b c"), "the spaces around an inline token are not lost")
ok(not has(spaced.text(), "abc"), "and two words are never glued into one")

-- CommonMark: an underscore inside a word is never emphasis. The old `_([^_]-)_` pattern ate
-- every pair in a tool name and printed `peeropenclawmcp...`; these are the exact identifiers
-- from the operator's screenshot (`work`, 10/11), plus the namespaces and column names beside
-- them. Nothing here may lose a byte, and no piece of them may be styled as emphasis.
-- A peer connector's exact callable name: double underscores, an 8-hex suffix. It is a mail
-- connector on purpose - WhatsApp has one surface now (#118) and a WhatsApp spelling in a fixture
-- would read like a leftover in every grep.
local IDENT = "peer_openclaw__mcp_mail_list_messages_662289dd"
local _, ident = render("call " .. IDENT .. " with conversation_id and scan_days")
ok(has(ident.text(), IDENT), "a tool identifier with double underscores renders verbatim")
ok(has(ident.text(), "conversation_id"), "and a single intra-word underscore survives")
ok(has(ident.text(), "scan_days"), "so does every other identifier in the line")
ok(not has(ident.text(), "peeropenclawmcp"), "the old stripped rendering is gone")
ok(ident.role_of("peer_openclaw__mcp") == "-", "an intra-word underscore is not emphasis")
ok(ident.role_of("conversation_id") == "-", "nor is the one in a column name")

-- The Thinking block passes the same renderer a base style; the rule is the renderer's, so it
-- holds there too rather than in a second copy of the parser.
local _, thinking = render("the tool " .. IDENT, { style = "thinkingText" })
ok(has(thinking.text(), IDENT), "the Thinking view renders the identifier verbatim")
ok(thinking.role_of("peer_openclaw__mcp") == "thinkingText", "and keeps thinking's own colour")

-- Boundary underscores still emphasise, and an underscore inside an emphasised span is literal.
local _, emphasis = render("_one_ and __two__ and _foo_bar_")
ok(emphasis.role_of("one") == "italic", "a word wrapped in single underscores is italic")
ok(emphasis.role_of("two") == "bold+text", "a word wrapped in double underscores is bold")
ok(emphasis.role_of("foo_bar") == "italic", "an underscore inside an italic span stays literal")

-- ---- wrapping, and the width -------------------------------------------------------

local long = string.rep("word ", 60)
local wrapped = render(long, { width = 40, indent = "  " })
local widest = 0
for line in (wrapped .. "\n"):gmatch("([^\n]*)\n") do
  if md.columns(line) > widest then widest = md.columns(line) end
end
ok(widest <= 40, "a wrapped paragraph fits the width it was given")
local wrapped_lines = 0
for _ in (wrapped .. "\n"):gmatch("([^\n]*)\n") do wrapped_lines = wrapped_lines + 1 end
ok(wrapped_lines >= 3, "and is wrapped rather than one long line")

-- A word longer than a line is broken rather than allowed to overflow: a URL is the common
-- case, and a line that overflows the terminal wraps in the terminal's own column, which is
-- where the indent and the colours stop lining up.
local url = "see https://example.invalid/" .. string.rep("a", 120)
local broken = render(url, { width = 40, indent = "  " })
for line in (broken .. "\n"):gmatch("([^\n]*)\n") do
  ok(md.columns(line) <= 40, "a line with an unbreakable word still fits")
  break
end
ok(not has(broken, " " .. string.rep("a", 121)), "and the long word is still there, in pieces")

-- Width is columns, not bytes: the same rule `cli_view.columns` uses, pinned against it so
-- the two cannot drift.
for _, sample in ipairs({ "plain", "\194\183\194\183\194\183", "caf\195\169 \226\134\145", "" }) do
  ok(md.columns(sample) == view_lib.columns(sample), "the two column counts agree on " .. #sample .. " bytes")
end

-- Width is cells, not characters: an emoji is two, an emoji-presented `❤️` is two, a combining
-- accent is none. One-per-character shifted every border after `🏡` in a table by a cell.
ok(md.columns("\240\159\143\161") == 2, "an emoji is two cells")
ok(md.columns("\226\157\164\239\184\143") == 2, "a heart with the emoji selector is two cells")
ok(md.columns("e\204\129") == 1, "a combining accent shares its letter's cell")
ok(md.columns("\228\184\173") == 2, "a CJK character is two cells")
do
  local wide = md.render("| a | b |\n|---|---|\n| casa \240\159\143\161 | x |\n| plain | y |\n| love \226\157\164\239\184\143 | z |", { width = 40, indent = "" })
  local sizes = {}
  for line in (wide .. "\n"):gmatch("([^\n]*)\n") do sizes[md.columns(line)] = true end
  local n = 0
  for _ in pairs(sizes) do n = n + 1 end
  ok(n == 1, "every row of a table with emoji is the same width, so its borders line up: " .. wide)
  ok(md.columns(view_lib.clip("ab\240\159\143\161cd", 4)) <= 4, "a clip counts the emoji as two")
end

-- ---- nothing is lost ---------------------------------------------------------------

-- The property that matters most: whatever the model wrote comes out. A renderer that
-- dropped a line would be worse than the plain text it replaced, so the visible text is
-- compared word for word against the input for the shapes that actually arrive.
local nasty = table.concat({
  "# Title",
  "",
  "A paragraph with `code`, **bold**, *italic*, a [link](https://example.invalid) and a bare",
  "https://example.invalid/bare plus trailing spaces.  ",
  "",
  "> a quote",
  "",
  "```rust",
  "fn main() { println!(\"hi\"); }",
  "```",
  "",
  "- first",
  "- second",
  "",
  "| not | a | table |",
  "---",
  "last words",
}, "\n")
local plain = render(nasty, { width = 60 })
for _, word in ipairs({ "Title", "paragraph", "code", "bold", "italic", "link", "bare", "quote",
  "main", "println", "first", "second", "table", "last", "words" }) do
  ok(has(plain, word), "the reply keeps the word '" .. word .. "'")
end

-- A captured transcript must carry no escape sequences at all: the view decides that, and it
-- decides it by not passing a painter that colours.
local _, captured = render(nasty, { width = 60 })
ok(not has(captured.text(), "\27"), "no escape sequence reaches the text the renderer returns")

-- An empty reply is empty, not a stray blank line.
ok(md.render("", { width = 40 }) == "", "an empty reply renders as nothing")
ok(md.render("   \n\n  ", { width = 40 }) == "", "and so does whitespace")

-- ---- plain wrapping, for the reasoning block ---------------------------------------

local wrapped_plain = md.wrap("one two three four five six seven eight nine ten", { width = 20, indent = "  " })
ok(md.columns(wrapped_plain:match("[^\n]*")) <= 20, "wrapped plain text respects its width")
ok(has(wrapped_plain, "\n"), "and actually wraps")

-- The verdict is at the END of this file: it stood here, before the fence and the wrap checks below
-- it, so a check added under this line could PRINT a FAIL and still exit 0 - a row that cannot fail
-- cannot catch anything (scripts/test-discriminates.sh says the same of a branch's own tests).
-- Moved, not weakened: the same lines now see every check in the file.
-- A wrapped line never starts with the space it broke on.
do
  local wrapped = md.render("aaaa bbbb cccc dddd", { width = 9, indent = "" })
  for line in (wrapped .. "\n"):gmatch("([^\n]*)\n") do
    if line:sub(1, 1) == " " then error("a wrapped line starts with a space: [" .. line .. "]") end
  end
  checks = checks + 1
end


-- ---- tables, task items, nested bullets ------------------------------------------------

do
  local source = "| Name | Count |\n|:-----|------:|\n| **alpha** | 1 |\n| beta | 22 |\n"
  local text, rec = render(source, { width = 40, indent = "" })
  ok(has(text, "\226\148\140") and has(text, "\226\148\152"), "a table is drawn in a box")
  ok(not has(text, "|:-----|"), "the alignment row is not printed")
  ok(rec.role_of("Name") == "bold+mdHeading", "the header row is bold")
  ok(rec.role_of("alpha") == "bold+text", "inline marks work inside a cell")
  ok(has(text, "\226\148\130    22 \226\148\130"), "a right-aligned column is padded on the left")
  local widest = 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do widest = math.max(widest, md.columns(line)) end
  ok(widest <= 40, "and the box fits the width")
  local long = "| a | b |\n|---|---|\n| " .. string.rep("word ", 30) .. "| x |\n"
  local narrow = md.render(long, { width = 30, indent = "" })
  local over = false
  for line in (narrow .. "\n"):gmatch("([^\n]*)\n") do if md.columns(line) > 30 then over = true end end
  ok(not over and select(2, narrow:gsub("word", "")) == 30, "a long cell wraps inside its column and loses no word")
  local tiny = md.render("| one | two | three | four |\n|---|---|---|---|\n| 1 | 2 | 3 | 4 |\n", { width = 20, indent = "" })
  ok(has(tiny, "three: 3") and not has(tiny, "\226\148\140"), "a table too wide even wrapped becomes header: value lines")
  ok(has(md.render("a | b without a separator row", { indent = "" }), "a | b without"), "a pipe in prose is not a table")
end

do
  local text = md.render("- [x] done\n- [ ] todo\n- top\n  - nested\n    - deeper", { indent = "" })
  ok(has(text, "\226\152\145 done") and has(text, "\226\152\144 todo"), "task items show a box, not brackets")
  ok(has(text, "  \226\151\166 nested") and has(text, "    \226\150\170 deeper"), "nested bullets change mark per depth")
end

do
  local _, tinted = render("grey words and **marked** ones", { style = "thinkingText" })
  ok(tinted.role_of("grey") == "thinkingText", "a block's own style colours its plain words")
  ok(tinted.role_of("marked") == "bold+text", "and marked-up words keep their own style")
end

do
  -- `reflow` (the host transcript, 29/10): prose stays one line per paragraph/item/quote line, so
  -- the host wraps it at the window's width when it draws. Since mission every-block-follows-the-width
  -- (Victor 23/11) a TABLE is handed over the same way - cells and their natural column widths, one
  -- marker line per row (`\1t<type>\1<aligns>\1<widths>\1<cell>...`) - because a table laid out at
  -- the width it was written at stayed that wide in a maximised window and wrapped mid-row in a narrow
  -- one. The BOX is drawn by the host at draw time (rust/wa-term/src/transcript.rs `table_rows`, and
  -- `tests/table_reflow.rs` pins the box itself).
  local words = string.rep("word ", 30)
  local text = md.render(words .. "\n\n- " .. words .. "\n\n> " .. words .. "\n\n| a |\n|---|\n| b |", { width = 30, indent = "", reflow = true })
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  ok(md.columns(lines[1]) > 30 and select(2, lines[1]:gsub("word", "")) == 30, "reflow: a paragraph is one line")
  ok(lines[3]:sub(1, 4) == "\226\128\162 " and select(2, lines[3]:gsub("word", "")) == 30, "reflow: a list item is one line")
  ok(lines[5]:sub(1, 4) == "\226\148\130 " and select(2, lines[5]:gsub("word", "")) == 30, "reflow: a quote line is one line")
  -- A table, on the transcript's own call, is its CONTENT: five marker lines (the top rule, the header,
  -- the rule under it, one body row, the bottom rule), the column widths as the columns' OWN widths,
  -- and the cells as text. The box comes from the host, at the width the frame has now.
  local markers = select(2, text:gsub("\1t", ""))
  ok(markers == 5, "reflow: a table hands over its five rows (top rule, header, rule, body, bottom rule), got " .. markers)
  local cache, calls = {}, 0
  local opts = { paint = function(s) calls = calls + 1; return s end }
  md.table_content({ { "head" } }, {}, opts, cache)
  calls = 0
  local delta, changed = md.table_content({ { "x" } }, {}, opts, cache)
  ok(not changed and #delta == 2 and calls == 1, "fixed widths paint only the new row and return it with the foot")
  local grown = md.table_content({ { "wide", "new" } }, {}, opts, cache)
  ok(table.concat(grown, "\n") == md.render("|head|\n|---|\n|x|\n|wide|new|", { reflow = true }),
    "an extra column repads cached rows like replay")
  ok(has(text, "\1to\1") and has(text, "\1th\1") and has(text, "\1tm\1") and has(text, "\1tb\1") and has(text, "\1tc\1"),
    "reflow: each row says which part of the box it is")
  -- The header row names its column's alignment and its natural width, then the cell: `\1th\1l\11\1a`.
  -- (The width is concatenated: `\11` in a Lua string is ONE escape, the byte 11, not `\1` and `1`.)
  ok(has(text, "\1th\1l\1" .. "1" .. "\1a"), "reflow: a column travels as its alignment and its own natural width")
  ok(not has(text, "\226\148\140"), "reflow: and the box is NOT drawn where the text is made")
  -- The plain rendering (a log, a pipe) still gets its box here, because there is no host to draw it.
  local plain_box = md.render("| a | b |\n|---|---|\n| 1 | 2 |", { width = 30, indent = "" })
  ok(has(plain_box, "\226\148\140") and has(plain_box, "\226\148\148"),
    "without reflow the box is drawn here, both corners")
  local wrapped = md.render(words, { width = 30, indent = "" })
  ok(select(2, wrapped:gsub("\n", "")) > 0, "without reflow the paragraph is wrapped as before")
end

-- A fenced line longer than the card wraps inside it, every continuation behind the border (17/11).
do
  local long = string.rep("x", 50)
  local text = md.render("```json\n" .. long .. "\n```", { width = 30, indent = "" })
  local rows = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do rows[#rows + 1] = line end
  local inside, conts = 0, 0
  for _, row in ipairs(rows) do
    if row:find("x", 1, true) then
      inside = inside + 1
      ok(row:sub(1, 3) == "\226\148\130", "a fence row starts at the border: " .. row)
      ok(md.columns(row) <= 30, "a fence row fits the width: " .. md.columns(row))
      if row:find("\226\134\170", 1, true) then conts = conts + 1 end
    end
  end
  ok(inside == 2 and conts == 1, "50 cells in a 30-wide card: two rows, one marked as a continuation")
  local _, copies = md.render("```\n" .. long .. "\n```", { width = 30, indent = "" })
  ok(copies[1] and copies[1].text == long, "the copy is the original line, not the wrapped rows")
end

-- WHO CUTS THE FENCE (Victor 22/11): on the host transcript's call (`reflow`) the body row is handed
-- over WHOLE, so the host cuts it at the width it draws the frame at and a resize re-cuts it. A row
-- cut here is cut for good: a maximised window showed it with empty space to its right.
do
  local long = string.rep("y", 50)
  local text = md.render("```sh\n" .. long .. "\n```", { width = 30, indent = "", reflow = true })
  local body = 0
  for row in (text .. "\n"):gmatch("([^\n]*)\n") do
    if row:find("y", 1, true) then
      body = body + 1
      ok(row:sub(1, 4) == "\226\148\130 ", "reflow: the body row keeps the bar and its space: " .. row)
      ok(md.columns(row) == 52, "reflow: the whole 50-cell line is handed over, not cut at 30: "
        .. md.columns(row))
      ok(not row:find("\226\134\170", 1, true), "reflow: no continuation mark is drawn where it is composed")
    end
  end
  ok(body == 1, "reflow: one stored row for one source line, not the rows the compose width cut ("
    .. body .. ")")
  local cutrows, cutmarked = 0, false
  for row in (md.render("```sh\n" .. long .. "\n```", { width = 30, indent = "" }) .. "\n"):gmatch("([^\n]*)\n") do
    if row:find("y", 1, true) then
      cutrows = cutrows + 1
      if row:find("\226\134\170", 1, true) then cutmarked = true end
    end
  end
  ok(cutrows > 1 and cutmarked, "without reflow the same line is still cut and marked here, for a log to read ("
    .. cutrows .. " rows)")
end

if failed > 0 then
  print(string.format("markdown: %d failed of %d checks", failed, checks))
  os.exit(1)
end
print(string.format("markdown ok (%d checks)", checks))

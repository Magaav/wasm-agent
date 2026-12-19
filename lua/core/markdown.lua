-- Markdown for a terminal, in pi's palette.
--
-- Why this exists. `wa chat` printed the model's answer as raw text: a heading arrived as
-- `# Heading`, a bullet as `- item`, a fence as three backticks and a wall of uncoloured
-- lines. pi renders the same answer as *structure* - a heading in its own colour, a bullet
-- with a coloured mark, code in a bordered block with syntax colours - so a reader with
-- both open reads this one as broken rather than as plain.
--
-- Two properties decide the shape of this file:
--
--   * Width is measured on the **plain** text, never on the painted text. An escape
--     sequence is not a column, so a line painted before it is wrapped wraps early by the
--     length of its own colour codes. So this module builds lines out of segments, wraps
--     the segments, and paints last.
--   * `paint` is passed in, not required. The caller (`cli_view`) owns whether colour is
--     emitted at all, so a captured transcript comes out of here with no escape sequences
--     in it - the same text, minus the colour.
--
-- Nothing is ever dropped. An input this parser does not understand is a paragraph, so the
-- worst case is the plain rendering it replaced; `scripts/test-markdown.lua` asserts that
-- the visible text of a nasty reply survives the round trip.
--
-- Tables are drawn the way Claude Code draws them: a box with a bold header row, each column as
-- wide as it needs or, when the terminal is narrower, wrapped inside its cell; a table that cannot
-- fit even wrapped is printed one row per block (`header: value`), never cut. Task items show a
-- box (☐ / ☑) and nested bullets change their mark per depth.
--
-- What is deliberately not here, because a wrong rendering is worse than a plain one:
-- images, footnotes, nested-list re-indentation, and multi-line strings inside a
-- fence (the highlighter keeps no state between lines, so a `[[` string spanning lines is
-- coloured to the end of its first line and no further).

local M = {}

-- ---- measuring -------------------------------------------------------------------

-- Columns, not bytes: `·` is two bytes and one column, so a byte count makes a line that
-- fits look like it does not, and lets a wrap land inside a character - a rendering bug
-- rather than a cosmetic one. Nor is it one column per character: an emoji (`🏡`) or a CJK
-- character takes two cells, and a combining mark or a zero-width joiner takes none. The emoji
-- selector U+FE0F (`❤️` is `❤` + it) widens its one-cell base to two in the terminals this runs in
-- (foot, kitty, Windows Terminal), so it counts as the second cell. Counting those as one shifted every border after them in a
-- table. The ranges are `cell_width` in rust/wa-term/src/terminal_editor.rs, which wraps the
-- transcript: the two must agree or a line Lua fitted is wrapped again there. `cli_view.columns`
-- is this function; `scripts/test-markdown.lua` pins both.
local WIDE_EMOJI = {
  { 0x231a, 0x231b }, { 0x23e9, 0x23ec }, { 0x23f0, 0x23f0 }, { 0x23f3, 0x23f3 }, { 0x25fd, 0x25fe },
  { 0x2614, 0x2615 }, { 0x2648, 0x2653 }, { 0x267f, 0x267f }, { 0x2693, 0x2693 }, { 0x26a1, 0x26a1 },
  { 0x26aa, 0x26ab }, { 0x26bd, 0x26be }, { 0x26c4, 0x26c5 }, { 0x26ce, 0x26ce }, { 0x26d4, 0x26d4 },
  { 0x26ea, 0x26ea }, { 0x26f2, 0x26f3 }, { 0x26f5, 0x26f5 }, { 0x26fa, 0x26fa }, { 0x26fd, 0x26fd },
  { 0x2705, 0x2705 }, { 0x270a, 0x270b }, { 0x2728, 0x2728 }, { 0x274c, 0x274c }, { 0x274e, 0x274e },
  { 0x2753, 0x2755 }, { 0x2757, 0x2757 }, { 0x2795, 0x2797 }, { 0x27b0, 0x27b0 }, { 0x27bf, 0x27bf },
  { 0x2b1b, 0x2b1c }, { 0x2b50, 0x2b50 }, { 0x2b55, 0x2b55 },
}
local function cell(cp)
  if (cp >= 0x300 and cp <= 0x36f) or (cp >= 0x1ab0 and cp <= 0x1aff)
    or (cp >= 0xfe00 and cp <= 0xfe0e) or (cp >= 0x200b and cp <= 0x200d) then return 0 end
  if (cp >= 0x1100 and cp <= 0x115f) or (cp >= 0x2e80 and cp <= 0xa4cf)
    or (cp >= 0xac00 and cp <= 0xd7a3) or (cp >= 0xf900 and cp <= 0xfaff)
    or (cp >= 0xfe10 and cp <= 0xfe6f) or (cp >= 0xff01 and cp <= 0xff60)
    or (cp >= 0x1f300 and cp <= 0x1faff) then return 2 end
  -- The emoji below U+1F300 a terminal draws two cells wide (the host's `wide_emoji`, the same list):
  -- the run block's waiting mark U+23F3 is one of them.
  for _, range in ipairs(WIDE_EMOJI) do
    if cp >= range[1] and cp <= range[2] then return 2 end
  end
  return 1
end

-- The character at `index`: its byte length and its width in cells.
local function char_at(text, index)
  local byte = text:byte(index)
  local size = (byte >= 240 and 4) or (byte >= 224 and 3) or (byte >= 192 and 2) or 1
  local cp = size == 1 and byte or (byte % (2 ^ (7 - size)))
  for k = 1, size - 1 do cp = cp * 64 + ((text:byte(index + k) or 128) % 64) end
  return size, cell(math.floor(cp))
end

local function columns(text)
  local count, index = 0, 1
  while index <= #text do
    local size, width = char_at(text, index)
    index = index + size
    count = count + width
  end
  return count
end
M.columns = columns
M.char_at = char_at

-- Break a string into pieces of at most `width` columns, never inside a character. Only
-- reached by a word too long to fit on a line of its own (a URL, a base64 blob).
local function chop(text, width)
  local pieces, current, col = {}, {}, 0
  local index = 1
  while index <= #text do
    local size, cells = char_at(text, index)
    if col + cells > width and col > 0 then
      pieces[#pieces + 1] = table.concat(current)
      current, col = {}, 0
    end
    current[#current + 1] = text:sub(index, index + size - 1)
    col = col + cells
    index = index + size
  end
  if #current > 0 then pieces[#pieces + 1] = table.concat(current) end
  return pieces
end

-- ---- inline ----------------------------------------------------------------------

-- The inline forms, in the order they win. `**` before `*` matters: `**bold**` is a bold
-- word and not two italic ones, and a scanner that tried `*` first would render it as one.
-- Lua patterns have no backreferences, so each pair is written out rather than derived.
--
-- Underscore emphasis is not a pattern: CommonMark forbids it inside a word, and that is
-- exactly where a tool name lives (`peer_openclaw__mcp_whatsapp_native_read_newest_...`).
-- `find_underscore` below applies the flanking rule the patterns cannot express.
-- The bare URL is not a pattern here: it is the HOST detector, the same function that answers which
-- link a click copies (rust/wa-term/src/links.rs, host.rs url_at). One implementation, so the two can no
-- longer disagree about where a link ends - they did: this table pattern kept a trailing dot that the
-- click dropped, and its character class stopped at a + that the click accepted.
local LINK = { style = { "underline", "mdLinkUrl" } }
local function link_span(rest)
  if type(host) ~= "table" or type(host.link_span) ~= "function" then return nil end
  local ok, raw = pcall(host.link_span, rest)
  if not ok or type(raw) ~= "string" then return nil end
  local first, stop = raw:match("^(%d+),(%d+)$")
  if not first then return nil end
  return tonumber(first), tonumber(stop)
end

-- THE LINKS PLUGIN (Victor 29/11, /plugins): with it on, a link and a path a reader could open glow neon blue
-- and underlined, and the host's pointer path opens what a click lands on (rust/wa-capabilities/src/ux_plugins.rs).
-- The path detector is the host's too (wa-text), for the same reason the URL one is: drawn and clicked alike.
local function links_plugin()
  if type(host) ~= "table" or type(host.ux_plugin) ~= "function" then return false end
  local ok, on = pcall(host.ux_plugin, "links")
  return ok and on == true
end
M.links_plugin = links_plugin
local NEON = { "underline", "linkNeon" }
local PATH = { style = NEON }
local function path_span(rest)
  if type(host) ~= "table" or type(host.path_span) ~= "function" then return nil end
  local ok, raw = pcall(host.path_span, rest)
  if not ok or type(raw) ~= "string" then return nil end
  local first, stop = raw:match("^(%d+),(%d+)$")
  if not first then return nil end
  return tonumber(first), tonumber(stop)
end
local LINK_ROLES = { mdLink = true, mdLinkUrl = true }
-- A link's own roles, neon while the plugin is on: one place, so every link form follows it.
local function neon_links(out)
  for _, piece in ipairs(out) do
    if type(piece.style) == "table" then
      for _, role in ipairs(piece.style) do
        if LINK_ROLES[role] then piece.style = NEON; break end
      end
    end
  end
  return out
end

local INLINE = {
  { pattern = "`([^`]+)`", style = "mdCode" },
  -- `***x***` first (17/11: it rendered as `*x*` in italic - the italic rule took the inner pair).
  { pattern = "%*%*%*(.-)%*%*%*", style = { "bold", "italic", "text" } },
  { pattern = "%*%*(.-)%*%*", style = { "bold", "text" } },
  { underscore = 2, style = { "bold", "text" } },
  { pattern = "~~(.-)~~", style = "dim" },
  { pattern = "%*([^%*]-)%*", style = "italic" },
  { underscore = 1, style = "italic" },
  { pattern = "%[([^%]]*)%]%(([^%)]*)%)", link = true },
  -- A link reads as one: underlined, light blue (17/11); a click on it copies it (the host).
  { pattern = "<(https?://[^>]+)>", style = { "underline", "mdLinkUrl" } },
}

-- One `_` is a word character here, never a delimiter: a run is a delimiter only when at least
-- one side of it is outside a word. Bytes >= 0x80 are letters (or emoji) and count as word bytes;
-- treating them as punctuation would italicise the middle of a non-ASCII identifier. This is the
-- CommonMark rule restricted to the case this renderer must get right; `*` emphasis keeps its own
-- (intra-word) behaviour because the grammar allows it there.
local function word_byte(byte)
  return byte ~= nil and (byte >= 128 or (byte >= 48 and byte <= 57)
    or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122))
end
local function space_byte(byte)
  return byte == nil or byte == 32 or byte == 9 or byte == 10 or byte == 13
end
local function boundary(rest, start, stop)
  return not (word_byte(rest:byte(start - 1)) and word_byte(rest:byte(stop + 1)))
end

-- The first valid `_` (want = 1) or `__` (want = 2) pair in `rest`, or nil. A run opens when it
-- is not followed by whitespace and sits on a word boundary; it closes when it is not preceded by
-- whitespace and sits on a word boundary. Runs of the other length are skipped, so `__bold__` is
-- one bold span rather than two italic markers, and a single `_` inside `__x__` is not a closer.
local function find_underscore(rest, want)
  local position = 1
  while true do
    local start, stop = rest:find("_+", position)
    if not start then return nil end
    if (stop - start + 1) == want and not space_byte(rest:byte(stop + 1)) and boundary(rest, start, stop) then
      local inner = stop + 1
      local search = inner
      while true do
        local close_start, close_stop = rest:find("_+", search)
        if not close_start then break end
        if (close_stop - close_start + 1) == want and not space_byte(rest:byte(close_start - 1))
          and boundary(rest, close_start, close_stop) and close_start > inner then
          return start, close_stop, rest:sub(inner, close_start - 1)
        end
        search = close_stop + 1
      end
    end
    position = stop + 1
  end
end

-- Text, then the styled pieces of it. Styles are role names from pi's theme, or a list of
-- them (`{ "bold", "text" }`); `cli_view.paint` applies each in turn.
local function inline(text, base)
  local out, rest = {}, tostring(text or "")
  local neon = links_plugin()
  while rest ~= "" do
    local at, found = nil, nil
    for _, form in ipairs(INLINE) do
      local start, stop, first, second
      if form.underscore then
        start, stop, first = find_underscore(rest, form.underscore)
      else
        start, stop, first, second = rest:find(form.pattern)
      end
      if start and (at == nil or start < at) then
        at, found = start, { start = start, stop = stop, first = first, second = second, form = form }
      end
    end
    -- The bare URL, on the same footing as the patterns above: it wins only when it starts earlier.
    do
      local start, stop = link_span(rest)
      if start and (at == nil or start < at) then
        at, found = start, { start = start, stop = stop, form = LINK }
      end
    end
    -- A path, with the links plugin on: the same footing again.
    if neon then
      local start, stop = path_span(rest)
      if start and (at == nil or start < at) then
        at, found = start, { start = start, stop = stop, form = PATH }
      end
    end
    if not at then break end
    if at > 1 then
      out[#out + 1] = { text = rest:sub(1, at - 1), style = base }
    end
    local form = found.form
    if form.link then
      out[#out + 1] = { text = found.first, style = { "underline", "mdLink" } }
      if found.second and found.second ~= "" then
        out[#out + 1] = { text = " ", style = base }
        out[#out + 1] = { text = found.second, style = { "underline", "mdLinkUrl" } }
      end
    else
      -- A pattern with no capture (a bare url, an autolink's brackets) has no `first`:
      -- the match itself is the text. Reading only the capture dropped the whole word.
      local piece = found.first
      if piece == nil then piece = rest:sub(found.start, found.stop) end
      local style = form.style or base
      -- `rust/x.rs` in backticks is still a path to open: with the plugin on, a code span that is
      -- exactly one path glows like the bare path does.
      if neon and form.style == "mdCode" then
        local start, stop = path_span(piece)
        if start == 1 and stop == #piece then style = NEON end
      end
      out[#out + 1] = { text = piece, style = style }
    end
    rest = rest:sub(found.stop + 1)
  end
  if rest ~= "" then out[#out + 1] = { text = rest, style = base } end
  if neon then neon_links(out) end
  return out
end
M.inline = inline

-- ---- code ------------------------------------------------------------------------

local KEYWORDS = {
  lua = { ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true, ["elseif"] = true,
    ["end"] = true, ["false"] = true, ["for"] = true, ["function"] = true, ["goto"] = true,
    ["if"] = true, ["in"] = true, ["local"] = true, ["nil"] = true, ["not"] = true,
    ["or"] = true, ["repeat"] = true, ["return"] = true, ["then"] = true, ["true"] = true,
    ["until"] = true, ["while"] = true },
  rust = { ["as"] = true, ["async"] = true, ["await"] = true, ["break"] = true, ["const"] = true,
    ["continue"] = true, ["crate"] = true, ["dyn"] = true, ["else"] = true, ["enum"] = true,
    ["extern"] = true, ["false"] = true, ["fn"] = true, ["for"] = true, ["if"] = true,
    ["impl"] = true, ["in"] = true, ["let"] = true, ["loop"] = true, ["match"] = true,
    ["mod"] = true, ["move"] = true, ["mut"] = true, ["pub"] = true, ["ref"] = true,
    ["return"] = true, ["self"] = true, ["static"] = true, ["struct"] = true, ["super"] = true,
    ["trait"] = true, ["true"] = true, ["type"] = true, ["unsafe"] = true, ["use"] = true,
    ["where"] = true, ["while"] = true },
  sql = { ["select"] = true, ["from"] = true, ["where"] = true, ["insert"] = true, ["into"] = true,
    ["values"] = true, ["update"] = true, ["set"] = true, ["delete"] = true, ["create"] = true,
    ["table"] = true, ["index"] = true, ["join"] = true, ["left"] = true, ["right"] = true,
    ["inner"] = true, ["on"] = true, ["group"] = true, ["by"] = true, ["order"] = true,
    ["limit"] = true, ["as"] = true, ["and"] = true, ["or"] = true, ["not"] = true,
    ["null"] = true },
}
KEYWORDS.js = { ["async"] = true, ["await"] = true, ["break"] = true, ["case"] = true,
  ["catch"] = true, ["class"] = true, ["const"] = true, ["continue"] = true, ["default"] = true,
  ["delete"] = true, ["do"] = true, ["else"] = true, ["export"] = true, ["extends"] = true,
  ["false"] = true, ["finally"] = true, ["for"] = true, ["from"] = true, ["function"] = true,
  ["if"] = true, ["import"] = true, ["in"] = true, ["instanceof"] = true, ["let"] = true,
  ["new"] = true, ["null"] = true, ["of"] = true, ["return"] = true, ["static"] = true,
  ["super"] = true, ["switch"] = true, ["this"] = true, ["throw"] = true, ["true"] = true,
  ["try"] = true, ["typeof"] = true, ["undefined"] = true, ["var"] = true, ["void"] = true,
  ["while"] = true, ["yield"] = true }
KEYWORDS.ts = KEYWORDS.js
KEYWORDS.typescript = KEYWORDS.js
KEYWORDS.javascript = KEYWORDS.js
KEYWORDS.python = { ["and"] = true, ["as"] = true, ["assert"] = true, ["async"] = true,
  ["await"] = true, ["break"] = true, ["class"] = true, ["continue"] = true, ["def"] = true,
  ["del"] = true, ["elif"] = true, ["else"] = true, ["except"] = true, ["False"] = true,
  ["finally"] = true, ["for"] = true, ["from"] = true, ["global"] = true, ["if"] = true,
  ["import"] = true, ["in"] = true, ["is"] = true, ["lambda"] = true, ["None"] = true,
  ["not"] = true, ["or"] = true, ["pass"] = true, ["raise"] = true, ["return"] = true,
  ["True"] = true, ["try"] = true, ["while"] = true, ["with"] = true, ["yield"] = true }
KEYWORDS.py = KEYWORDS.python
KEYWORDS.sh = { ["case"] = true, ["do"] = true, ["done"] = true, ["elif"] = true, ["else"] = true,
  ["esac"] = true, ["exit"] = true, ["export"] = true, ["fi"] = true, ["for"] = true,
  ["function"] = true, ["if"] = true, ["in"] = true, ["local"] = true, ["return"] = true,
  ["then"] = true, ["while"] = true }
KEYWORDS.bash = KEYWORDS.sh
KEYWORDS.json = { ["true"] = true, ["false"] = true, ["null"] = true }

-- How a comment starts, per language. `--` in Lua and SQL, `#` in a shell and Python, `//`
-- in the C family. An untagged fence gets none of these rather than a guess: colouring half
-- a line as a comment because the wrong language was assumed is worse than leaving it plain.
local COMMENT = {
  lua = "--", sql = "--", haskell = "--",
  sh = "#", bash = "#", zsh = "#", python = "#", py = "#", ruby = "#", yaml = "#", toml = "#", ini = "#",
  js = "//", javascript = "//", ts = "//", typescript = "//", rust = "//", c = "//", h = "//",
  cpp = "//", hpp = "//", go = "//", java = "//", cs = "//", swift = "//", kotlin = "//",
}

-- A small scanner, not a grammar: comments, strings, numbers, keywords, and a name
-- followed by `(` as a call. It is honest about being approximate - it is here to make a
-- fence readable, and the plain rendering is what it degrades to.
local function scan_code(line, lang, emit)
  local n = #line
  local i = 1
  local comment = COMMENT[lang]
  local keywords = KEYWORDS[lang]
  while i <= n do
    local ch = line:sub(i, i)
    local is_comment = comment and #line - i + 1 >= #comment and line:sub(i, i + #comment - 1) == comment
    if is_comment then
      emit(line:sub(i), "syntaxComment")
      return
    elseif ch == '"' or ch == "'" or ch == "`" then
      local close = line:find(ch, i + 1, true)
      local stop = close or n
      emit(line:sub(i, stop), "syntaxString")
      i = stop + 1
    elseif ch:match("%d") then
      local stop = i
      while stop < n and line:sub(stop + 1, stop + 1):match("[%w_%.]") do stop = stop + 1 end
      emit(line:sub(i, stop), "syntaxNumber")
      i = stop + 1
    elseif ch:match("[%a_]") then
      local stop = i
      while stop < n and line:sub(stop + 1, stop + 1):match("[%w_]") do stop = stop + 1 end
      local word = line:sub(i, stop)
      if line:sub(stop + 1, stop + 1) == "(" then
        emit(word, "syntaxFunction")
      elseif keywords and keywords[word] then
        emit(word, "syntaxKeyword")
      else
        emit(word, nil)
      end
      i = stop + 1
    else
      local stop = i
      while stop < n do
        local next_ch = line:sub(stop + 1, stop + 1)
        if next_ch:match("[%w_]") or next_ch == '"' or next_ch == "'" or next_ch == "`" then break end
        if comment and line:sub(stop + 1, stop + #comment) == comment then break end
        stop = stop + 1
      end
      emit(line:sub(i, stop), nil)
      i = stop + 1
    end
  end
end
M.scan_code = scan_code

-- ---- blocks ----------------------------------------------------------------------

local function split_lines(text)
  local lines = {}
  for line in (tostring(text or "") .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = (line:gsub("\r$", ""))
  end
  if lines[#lines] == "" then lines[#lines] = nil end
  return lines
end

local function is_hr(trimmed)
  if #trimmed < 3 then return false end
  return trimmed:match("^%-+$") or trimmed:match("^%*+$") or trimmed:match("^_+$")
end

local function heading_of(line)
  local hashes, rest = line:match("^(#+)%s+(.*)$")
  if not hashes then return nil end
  return #hashes, rest
end

local function list_of(line)
  local indent, mark, rest = line:match("^(%s*)([-%*%+])%s+(.*)$")
  if mark then return indent, mark, rest end
  local indent2, num, rest2 = line:match("^(%s*)(%d+[%.%)])%s+(.*)$")
  if num then return indent2, num, rest2 end
  return nil
end

local function fence_of(line)
  local indent, marks, lang = line:match("^(%s*)(```+)%s*([%w%+%-%_#%.]*)$")
  if marks then return indent, marks, lang end
  local indent2, marks2, lang2 = line:match("^(%s*)(~~~+)%s*([%w%+%-%_#%.]*)$")
  if marks2 then return indent2, marks2, lang2 end
  return nil
end

-- ---- layout ----------------------------------------------------------------------

-- Words and the spaces between them. `pending` survives a segment boundary, because the
-- space that separated `**bold**` from the word after it belongs to the *next* segment and
-- dropping it glues two words together - and a segment that *starts* with a space (every
-- segment after an inline token does) has to be read from its first word, not rejected.
local function tokens_of(segments)
  local out = {}
  local pending = false
  for _, segment in ipairs(segments) do
    local text = segment.text or ""
    local at = 1
    while at <= #text do
      local space = text:match("^%s+", at)
      if space then
        pending = true
        at = at + #space
      end
      local word = text:match("^%S+", at)
      if not word then break end
      if pending then
        out[#out + 1] = { text = " ", glue = true }
        pending = false
      end
      out[#out + 1] = { text = word, style = segment.style }
      at = at + #word
    end
  end
  return out
end

-- Greedy wrapping, and the only place a width is spent. A line that ends on a space drops
-- it: a trailing space is invisible on screen and is not free in a diff.
local function layout(tokens, width, indent, least)
  local room = math.max(least or 8, width - columns(indent))
  local lines, current, col = {}, {}, 0
  local function flush()
    while #current > 0 and current[#current].glue do current[#current] = nil end
    if #current > 0 then lines[#lines + 1] = current end
    current, col = {}, 0
  end
  for _, token in ipairs(tokens) do
    if not (token.glue and #current == 0) then
      local size = columns(token.text)
      if size > room then
        -- Longer than a whole line: break it rather than overflow the terminal.
        for _, piece in ipairs(chop(token.text, room)) do
          if col + columns(piece) > room and #current > 0 then flush() end
          current[#current + 1] = { text = piece, style = token.style }
          col = col + columns(piece)
          if col >= room then flush() end
        end
      elseif col + size > room and #current > 0 then
        -- The line is full. A space that overflows is the line break itself: it must not open
        -- the next line (that is the ` needed.` a wrapped paragraph used to start with).
        flush()
        if not token.glue then
          current[#current + 1] = token
          col = col + size
        end
      else
        current[#current + 1] = token
        col = col + size
      end
    end
  end
  flush()
  if #lines == 0 then lines[1] = {} end
  return lines
end

-- ---- tables ----------------------------------------------------------------------

-- `| a | b |` -> { "a", "b" }. An escaped `\|` is a pipe inside a cell, not a border.
local function cells_of(line)
  local text = line:gsub("\\|", "\0"):gsub("^%s*|", ""):gsub("|%s*$", "")
  local cells = {}
  for cell in (text .. "|"):gmatch("([^|]*)|") do
    cells[#cells + 1] = (cell:gsub("%z", "|"):gsub("^%s+", ""):gsub("%s+$", ""))
  end
  return cells
end

-- The `|---|:---:|---:|` row under a header: the alignment of each column, or nil.
local function aligns_of(line)
  if not line or not line:find("-", 1, true) then return nil end
  if not line:match("^%s*|?%s*:?%-+:?%s*[|%s:%-]*$") then return nil end
  local aligns = {}
  for _, cell in ipairs(cells_of(line)) do
    if not cell:match("^:?%-+:?$") then return nil end
    local left, right = cell:sub(1, 1) == ":", cell:sub(-1) == ":"
    aligns[#aligns + 1] = (left and right) and "center" or right and "right" or "left"
  end
  return aligns
end

-- A table starts at a row with a pipe whose next line is the alignment row.
local function table_at(lines, index)
  local line = lines[index]
  if not line or not line:find("|", 1, true) then return nil end
  local aligns = aligns_of(lines[index + 1])
  if not aligns or #cells_of(line) < 1 then return nil end
  return aligns
end

M.table_at = table_at
M.fence_of = fence_of

local function segments_width(segments)
  local n = 0
  for _, segment in ipairs(segments) do n = n + columns(segment.text or "") end
  return n
end

-- Column widths that fit `width`: each column as wide as its widest cell, then the widest column
-- given up one column at a time until the box fits. Nil when even narrow columns do not fit.
local function fit_columns(natural, width)
  local n = #natural
  local chrome = 3 * n + 1
  local widths, total = {}, chrome
  for i, w in ipairs(natural) do widths[i] = math.max(1, w); total = total + widths[i] end
  local least = 6
  while total > width do
    local widest, at = 0, nil
    for i, w in ipairs(widths) do if w > widest then widest, at = w, i end end
    if not at or widest <= least then return nil end
    widths[at] = widths[at] - 1
    total = total - 1
  end
  return widths
end

local function render_table(rows, aligns, opts)
  local paint, width, indent, base = opts.paint, opts.width, opts.indent, opts.base
  local n = #aligns
  for _, row in ipairs(rows) do n = math.max(n, #row) end
  local header_style = { "bold", "mdHeading" }
  local parsed, natural = {}, {}
  for r, row in ipairs(rows) do
    parsed[r] = {}
    for c = 1, n do
      local segments = inline(row[c] or "", r == 1 and header_style or base)
      parsed[r][c] = segments
      natural[c] = math.max(natural[c] or 0, segments_width(segments))
    end
  end
  local widths = fit_columns(natural, width - columns(indent))
  local out = {}
  local border = function(text) return paint(text, "mdCodeBlockBorder") end
  if not widths then
    -- Too many columns for this terminal even wrapped: each row as `header: value` lines.
    for r = 2, #parsed do
      for c = 1, n do
        local head = (rows[1][c] or "") ~= "" and rows[1][c] or ("#" .. c)
        local segments = { { text = head .. ":", style = header_style }, { text = " ", style = base } }
        for _, segment in ipairs(parsed[r][c]) do segments[#segments + 1] = segment end
        for _, line in ipairs(layout(tokens_of(segments), width, indent)) do
          local parts = { indent }
          for _, token in ipairs(line) do parts[#parts + 1] = paint(token.text, token.style) end
          out[#out + 1] = table.concat(parts)
        end
      end
      if r < #parsed then out[#out + 1] = "" end
    end
    return out
  end
  local function rule(left, mid, right)
    local parts = {}
    for c = 1, n do parts[c] = string.rep("\226\148\128", widths[c] + 2) end
    return indent .. border(left .. table.concat(parts, mid) .. right)
  end
  out[#out + 1] = rule("\226\148\140", "\226\148\172", "\226\148\144")
  for r, row in ipairs(parsed) do
    local wrapped, height = {}, 1
    for c = 1, n do
      wrapped[c] = layout(tokens_of(row[c]), widths[c], "", 1)
      if #row[c] == 0 or segments_width(row[c]) == 0 then wrapped[c] = { {} } end
      height = math.max(height, #wrapped[c])
    end
    for h = 1, height do
      local parts = { indent, border("\226\148\130") }
      for c = 1, n do
        local line = wrapped[c][h] or {}
        local used, painted = 0, {}
        for _, token in ipairs(line) do
          used = used + columns(token.text)
          painted[#painted + 1] = paint(token.text, token.style)
        end
        local gap = math.max(0, widths[c] - used)
        local align = aligns[c] or "left"
        local before = align == "right" and gap or align == "center" and math.floor(gap / 2) or 0
        parts[#parts + 1] = " " .. string.rep(" ", before) .. table.concat(painted)
          .. string.rep(" ", gap - before) .. " " .. border("\226\148\130")
      end
      out[#out + 1] = table.concat(parts)
    end
    if r == 1 then out[#out + 1] = rule("\226\148\156", "\226\148\188", "\226\148\164") end
  end
  out[#out + 1] = rule("\226\148\148", "\226\148\180", "\226\148\152")
  return out
end

-- A TABLE HANDED TO THE HOST (mission every-block-follows-the-width, Victor 23/11). A table is a
-- LAYOUT, not a row: its column widths, its box and its wrapped cells are all functions of the width
-- it is drawn at, so a table laid out where the text is made holds that width - on the base it stayed
-- 78 cells wide in a maximised window, and at 60 columns the box wrapped mid-row into garbage.
--
-- So on the transcript's own call the COLUMNS are what travels, and the box is drawn by the host at
-- the width the frame has now (`rust/wa-term/src/transcript.rs`, `blocks::table`). One marker line per
-- row of the table:
--
--   \1t<type>\1<aligns>\1<natural widths>\1<cell>\1<cell>...
--
-- `type` is o (the top rule), h (the header row), m (the rule under it), b (a body row) or c (the
-- bottom rule). `aligns` is one letter per column (l, r, c). The natural widths are the columns' own
-- widths - each as wide as its widest cell, a fact about the words and never about the window - which
-- is exactly the number the host needs to fit them to the frame. A cell is its painted text; it never
-- contains the marker byte, which markdown text cannot produce.
M.cells_of = cells_of

-- With a per-table cache, pass only new rows. Return only new markers
-- unless the layout changed; the closing rule is always last.
function M.table_content(rows, aligns, opts, cache)
  cache = cache or {}
  local paint, base = opts.paint, opts.base
  -- NO INDENT, deliberately: the host recognises a table by its marker being the FIRST bytes of the
  -- row, and an indented box is not a case the transcript has (an answer markdown is rendered at
  -- indent ""). An indent here would put the marker in the middle of a row and the host would draw
  -- its bytes as prose - worse than a box at the left edge.
  local indent = ""
  local n = cache.n or #aligns
  for _, row in ipairs(rows) do n = math.max(n, #row) end
  local header_style = { "bold", "mdHeading" }
  local natural, painted = cache.natural or {}, cache.painted or {}
  local first = #painted + 1
  for _, row in ipairs(rows) do
    local r = #painted + 1
    painted[r] = {}
    for c = 1, n do
      local segments = inline(row[c] or "", r == 1 and header_style or base)
      local parts = {}
      local used = 0
      for _, segment in ipairs(segments) do
        used = used + columns(segment.text or "")
        parts[#parts + 1] = paint(segment.text or "", segment.style)
      end
      painted[r][c] = table.concat(parts)
      natural[c] = math.max(natural[c] or 0, used)
    end
  end
  local widths, letters = {}, {}
  for c = 1, n do widths[c] = tostring(math.max(1, natural[c] or 1)) end
  for c = 1, n do
    local align = aligns[c] or "left"
    letters[c] = align == "right" and "r" or align == "center" and "c" or "l"
  end
  local layout = table.concat(letters) .. "\1" .. table.concat(widths, ",")
  local changed = layout ~= cache.layout
  cache.layout, cache.n, cache.natural, cache.painted = layout, n, natural, painted
  local function line(kind, cells)
    local parts = { "\1t" .. kind, layout }
    for c = 1, n do parts[#parts + 1] = cells and cells[c] or "" end
    return indent .. table.concat(parts, "\1")
  end
  local out = changed and { line("o") } or {}
  for r = changed and 1 or first, #painted do
    out[#out + 1] = line(r == 1 and "h" or "b", painted[r])
    if r == 1 then out[#out + 1] = line("m") end
  end
  out[#out + 1] = line("c")
  return out, changed
end

-- ---- the renderer -----------------------------------------------------------------

-- `opts`: paint(text, style) -> string, width (columns, default 80), indent (default "  "),
-- reflow (true = prose is one line per paragraph/item/quote line, for the host transcript to wrap
-- at whatever width the window has when it draws - so a resize reflows it (29/10). Tables, fences
-- and rules are still laid out at `width`).
-- Returns the rendered text, one line per `\n`, with no trailing newline.
function M.render(text, opts)
  opts = opts or {}
  local paint = opts.paint or function(plain) return plain end
  local width = tonumber(opts.width) or 80
  local prose_width = opts.reflow and math.huge or width
  local indent = opts.indent or "  "
  -- The block's own colour (thinking is grey): plain words take it, marked-up words keep theirs.
  local base = opts.style
  local lines = split_lines(text)
  local out = {}
  -- Every fenced block, where its title row lands in `out` and what the block holds (#114): the
  -- transcript draws a copy affordance there and a click puts this text on the clipboard. `at` is
  -- 0-based within the rendered rows, which is what the host counts in the write that draws it.
  local copies = {}

  local function push(segments, prefix, prefix_style)
    local body = layout(tokens_of(segments), prose_width, prefix)
    for index, line in ipairs(body) do
      local parts = {}
      if index == 1 and prefix ~= "" then
        parts[#parts + 1] = paint(prefix, prefix_style)
      elseif index > 1 and prefix ~= "" then
        parts[#parts + 1] = string.rep(" ", columns(prefix))
      end
      for _, token in ipairs(line) do
        parts[#parts + 1] = paint(token.text, token.style)
      end
      out[#out + 1] = table.concat(parts)
    end
  end

  -- A prefix already reached the screen. Block markers only start real lines.
  if opts.continuation then
    push(inline(text, base), indent, nil)
    return table.concat(out, "\n"), copies
  end

  local function blank()
    if #out > 0 and out[#out] ~= "" then out[#out + 1] = "" end
  end

  local index = 1
  while index <= #lines do
    local line = lines[index]
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")

    local fence_indent, marks, lang = fence_of(line)
    local aligns = not marks and table_at(lines, index)
    if aligns then
      local rows = { cells_of(line) }
      index = index + 2
      while index <= #lines and lines[index]:find("|", 1, true)
        and lines[index]:gsub("^%s+", "") ~= "" do
        rows[#rows + 1] = cells_of(lines[index])
        index = index + 1
      end
      blank()
      if opts.reflow then
        for _, row in ipairs(M.table_content(rows, aligns, { paint = paint, indent = indent, base = base })) do
          out[#out + 1] = row
        end
      else
        for _, row in ipairs(render_table(rows, aligns, { paint = paint, width = width, indent = indent, base = base })) do
          out[#out + 1] = row
        end
      end
      out[#out + 1] = ""
      index = index - 1   -- the outer loop advances by one
    elseif marks then
      -- A fenced block: a bordered card, the way pi draws one, with the language named on
      -- the border so a reader knows what they are looking at.
      local body = {}
      index = index + 1
      while index <= #lines and not lines[index]:match("^%s*" .. marks:sub(1, 3) .. "+%s*$") do
        body[#body + 1] = lines[index]
        index = index + 1
      end
      if #out > 0 and out[#out] ~= "" then out[#out + 1] = "" end
      local label = lang ~= "" and (" " .. lang) or ""
      out[#out + 1] = paint(indent .. "\226\148\140\226\148\128" .. label, "mdCodeBlockBorder")
      copies[#copies + 1] = { at = #out - 1, text = table.concat(body, "\n") }
      local bar = paint(indent .. "\226\148\130 ", "mdCodeBlockBorder")
      -- A line longer than the card wraps INSIDE it (operator 17/11 "the fence printing breaks"): the
      -- terminal used to wrap it to column 0, outside the border. Each continuation keeps the border and
      -- says it continues (`│↪`), so a reader never mistakes a wrapped half for a line of its own.
      --
      -- WHO CUTS IT. On the transcript's own call (`opts.reflow`) the row is handed over WHOLE and the
      -- host cuts it at the width the frame is drawn at (`rust/wa-term/src/transcript.rs` `wrap_card`,
      -- which writes the same `│↪` in the same place). A row cut HERE is cut for good: the terminal
      -- holds it, so a maximised window shows it with empty space to its right and a shrunk one cuts
      -- it a second time (Victor 22/11). The plain rendering - a log, a captured run - has no host to
      -- cut it, and keeps cutting here.
      local more = paint(indent .. "\226\148\130", "mdCodeBlockBorder") .. paint("\226\134\170", "dim")
      local room = math.max(8, width - columns(indent) - 2)
      for _, code_line in ipairs(body) do
        code_line = code_line:gsub("\t", "    ")
        local pieces = {}
        if opts.reflow then
          pieces[1] = code_line
        else
          local from, used, start = 1, 0, 1
          while from <= #code_line do
            local size, cells = char_at(code_line, from)
            if used + cells > room then pieces[#pieces + 1] = code_line:sub(start, from - 1); start, used = from, 0 end
            used = used + cells
            from = from + size
          end
          pieces[#pieces + 1] = code_line:sub(start)
        end
        for number, piece_line in ipairs(pieces) do
          local parts = { number == 1 and bar or more }
          scan_code(piece_line, lang, function(piece, style)
            if piece == "" then return end
            -- A code block's own colour is the base; a token adds its syntax colour on top.
            parts[#parts + 1] = paint(piece, style or "mdCodeBlock")
          end)
          out[#out + 1] = table.concat(parts)
        end
      end
      out[#out + 1] = paint(indent .. "\226\148\148\226\148\128", "mdCodeBlockBorder")
      if #out > 0 then out[#out + 1] = "" end
    elseif trimmed == "" then
      blank()
    elseif is_hr(trimmed) then
      blank()
      -- A RULE FOLLOWS THE WINDOW (mission every-block-follows-the-width): a rule is nothing but its
      -- width, so on the transcript's own call it is handed over as the marker cli_view's `M.RULE`
      -- already uses (`\1r\1`) and expanded at draw time; without a host the 40-cell rule is drawn
      -- here, which is what a log has room for.
      out[#out + 1] = opts.reflow and paint("\1r\1", "mdHr")
        or paint(indent .. string.rep("\226\148\128", math.max(4, math.min(width - 4, 40))), "mdHr")
      out[#out + 1] = ""
    elseif heading_of(trimmed) then
      local level, rest = heading_of(trimmed)
      blank()
      local style = level == 1 and { "bold", "underline", "mdHeading" }
        or level == 2 and { "bold", "mdHeading" } or "mdHeading"
      push(inline(rest, style), indent, style)
      out[#out + 1] = ""
    elseif trimmed:match("^>") then
      -- A quote: the border in `mdQuoteBorder`, the words in `mdQuote`, gathered from the
      -- consecutive quoted lines so a wrapped quote is one block rather than a stack.
      local gathered = {}
      while index <= #lines and lines[index]:gsub("^%s+", ""):match("^>") do
        gathered[#gathered + 1] = lines[index]:gsub("^%s*>%s?", "")
        index = index + 1
      end
      blank()
      for _, quoted in ipairs(gathered) do
        push(inline(quoted, "mdQuote"), indent .. "\226\148\130 ", "mdQuoteBorder")
      end
      out[#out + 1] = ""
      index = index - 1   -- the outer loop advances by one
    elseif list_of(line) then
      local item_indent, mark, rest = list_of(line)
      -- The view's indent, then the item's own: a bullet at column zero under an indented
      -- paragraph reads as a different block rather than as part of this one.
      -- Nested bullets change their mark per depth (• ◦ ▪), as Claude Code does; `[ ]` / `[x]`
      -- task items get a box instead of the brackets.
      local depth = math.floor(#item_indent:gsub("\t", "  ") / 2) % 3
      local bullet = mark:match("^%d") and mark or ({ "\226\128\162", "\226\151\166", "\226\150\170" })[depth + 1]
      local done, task = rest:match("^%[([ xX])%]%s+(.*)$")
      if done then
        bullet = done == " " and "\226\152\144" or "\226\152\145"
        rest = task
      end
      push(inline(rest, base), indent .. item_indent .. bullet .. " ", "mdListBullet")
    else
      -- A paragraph: consecutive ordinary lines joined, because a hard-wrapped source line
      -- is not a hard-wrapped screen line.
      local gathered = { trimmed }
      index = index + 1
      while index <= #lines do
        local next_line = lines[index]
        local next_trimmed = next_line:gsub("^%s+", ""):gsub("%s+$", "")
        if next_trimmed == "" or fence_of(next_line) or is_hr(next_trimmed)
          or heading_of(next_trimmed) or list_of(next_line) or next_trimmed:match("^>")
          or table_at(lines, index) then
          break
        end
        gathered[#gathered + 1] = next_trimmed
        index = index + 1
      end
      push(inline(table.concat(gathered, " "), base), indent, nil)
      index = index - 1
    end
    index = index + 1
  end

  while #out > 0 and out[#out] == "" do out[#out] = nil end
  return table.concat(out, "\n"), copies
end

-- Plain text, wrapped to a width, with an indent. For text that is not markdown (a model's
-- reasoning) but still has to fit the terminal.
function M.wrap(text, opts)
  opts = opts or {}
  local width = tonumber(opts.width) or 80
  local indent = opts.indent or ""
  local paint = opts.paint or function(plain) return plain end
  local style = opts.style
  local out = {}
  for _, paragraph in ipairs(split_lines(text)) do
    local body = layout(tokens_of({ { text = paragraph, style = style } }), width, indent)
    for _, line in ipairs(body) do
      local parts = { indent }
      for _, token in ipairs(line) do parts[#parts + 1] = paint(token.text, token.style) end
      out[#out + 1] = table.concat(parts)
    end
  end
  return table.concat(out, "\n")
end

return M

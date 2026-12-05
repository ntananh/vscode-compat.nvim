-- Turns a JS regex of a problem matcher, such as background.beginsPattern,
-- into a Vim regex for vim.regex(...):match_str(line). The input is one line
-- of output and the JS regex has no flags. A pattern that Vim cannot match
-- the same way gives an error with the reason, and never a regex that
-- matches other text.
--
-- The result is very magic. Each character that is special in Vim but
-- literal in JS gets a backslash, and \C makes the match case sensitive
-- whatever 'ignorecase' says.
local M = {}

local VERY_MAGIC = '\\v'
local CASE_SENSITIVE = '\\C'

-- Vim keeps nine groups, \1 to \9.
local MAX_GROUPS = 9
-- Large counts can exceed the state limit of the Vim engine. Patterns of
-- problem matchers do not use them.
local MAX_REPEAT = 1000

local ASCII_LIMIT = 0x80
local FIRST_ASTRAL = 0x10000
local FIRST_SURROGATE = 0xd800
local LAST_SURROGATE = 0xdfff
local LAST_CODE_POINT = 0x10ffff
local FIRST_PRINTABLE = 0x20
local DELETE = 0x7f
local BACKSPACE = 0x08

local HEX_BYTE_DIGITS = 2
local HEX_UNIT_DIGITS = 4
local HEX_BASE = 16
local CONTINUATION_BASE = 64
local CONTINUATION_MARK = 0x80
local CONTINUATION_LAST = 0xbf

-- JS \w, and the Vim word class that has the same members. The \w of Vim
-- is the same, but a collection keeps this table in one place.
local WORD_ITEMS = '0-9A-Za-z_'
local DIGIT_ITEMS = '0-9'
-- The members of JS \s. The line feed is here as the text can have one.
local SPACE_ITEMS = ' \\t\\x0a\\x0b\\x0c\\r\\u00a0\\u1680\\u2000-\\u200a'
  .. '\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff'
-- JS . does not match the four line terminators.
local DOT = '[^\\x0a\\x0d\\u2028\\u2029]'

-- Vim has no \b for ASCII words. The keyword class of Vim has other
-- members and depends on 'iskeyword', so \b is a pair of look arounds.
local WORD = '[' .. WORD_ITEMS .. ']'
local WORD_BOUNDARY = ('%%(%s@<=%s@!|%s@<!%s@=)'):format(WORD, WORD, WORD, WORD)
local NOT_WORD_BOUNDARY = ('%%(%s@<=%s@=|%s@<!%s@!)'):format(WORD, WORD, WORD, WORD)

-- \_^ and \_$ are anchors at each place of a pattern, so the place of the
-- anchor cannot make it a literal.
local LINE_START = '\\_^'
local LINE_END = '\\_$'

-- These need a backslash in a Vim collection. [ does not, but [: [= and
-- [. can open a name there, so it is written as a code.
local COLLECTION_ESCAPED = { [']'] = true, ['^'] = true, ['-'] = true, ['\\'] = true }
local COLLECTION_OPEN = '['

---@class RegexSet
---@field items string members, in the syntax of a Vim collection
---@field negated boolean

---@type table<string, RegexSet>
local CLASS_ESCAPES = {
  d = { items = DIGIT_ITEMS, negated = false },
  D = { items = DIGIT_ITEMS, negated = true },
  w = { items = WORD_ITEMS, negated = false },
  W = { items = WORD_ITEMS, negated = true },
  s = { items = SPACE_ITEMS, negated = false },
  S = { items = SPACE_ITEMS, negated = true },
}

---@type table<string, integer>
local CONTROL_ESCAPES = { t = 0x09, n = 0x0a, v = 0x0b, f = 0x0c, r = 0x0d }

---@class RegexGroupKind
---@field suffix string
---@field lookbehind boolean?

-- The text after "(?". Both a look ahead and a look behind are a group
-- followed by an atom suffix in Vim.
---@type table<string, RegexGroupKind>
local GROUP_KINDS = {
  [':'] = { suffix = '' },
  ['='] = { suffix = '@=' },
  ['!'] = { suffix = '@!' },
  ['<='] = { suffix = '@<=', lookbehind = true },
  ['<!'] = { suffix = '@<!', lookbehind = true },
}

local RegexError = {}

---@class RegexState
---@field src string
---@field pos integer next byte to read
---@field groups integer capturing groups opened
---@field closed table<integer, boolean> groups that have their closing paren
---@field refs { group: integer, pos: integer, closed: boolean }[]
---@field lookbehind_depth integer

---@class RegexAtom
---@field text string
---@field assertion boolean? matches no text, so it cannot repeat
---@field astral boolean? one character that JS reads as two units

---@param pos integer
---@param reason string
local function fail(pos, reason)
  error(setmetatable({ pos = pos, reason = reason }, RegexError), 0)
end

---@param st RegexState
---@return string
local function peek(st)
  return st.src:sub(st.pos, st.pos)
end

local MIN_CODE_POINT_BY_LENGTH = { [2] = 0x80, [3] = 0x800, [4] = FIRST_ASTRAL }
local LEAD_BYTE_MASKS = {
  { first = 0xc2, last = 0xdf, length = 2, mask = 0x1f },
  { first = 0xe0, last = 0xef, length = 3, mask = 0x0f },
  { first = 0xf0, last = 0xf4, length = 4, mask = 0x07 },
}

---@param st RegexState
---@return integer code_point, string text
local function read_char(st)
  local start = st.pos
  local lead = st.src:byte(start)
  if lead < ASCII_LIMIT then
    st.pos = start + 1
    return lead, string.char(lead)
  end

  for _, form in ipairs(LEAD_BYTE_MASKS) do
    if lead >= form.first and lead <= form.last then
      local code_point = lead % (form.mask + 1)
      for offset = 1, form.length - 1 do
        local byte = st.src:byte(start + offset)
        if not byte or byte < CONTINUATION_MARK or byte > CONTINUATION_LAST then
          fail(start, 'the pattern is not valid UTF-8')
        end
        code_point = code_point * CONTINUATION_BASE + byte % CONTINUATION_BASE
      end
      local is_valid = code_point >= MIN_CODE_POINT_BY_LENGTH[form.length]
        and code_point <= LAST_CODE_POINT
        and not (code_point >= FIRST_SURROGATE and code_point <= LAST_SURROGATE)
      if not is_valid then
        fail(start, 'the pattern is not valid UTF-8')
      end
      st.pos = start + form.length
      return code_point, st.src:sub(start, st.pos - 1)
    end
  end
  fail(start, 'the pattern is not valid UTF-8')
  return 0, ''
end

---@param code_point integer
---@param start integer
local function check_code_point(code_point, start)
  if code_point == 0 then
    fail(start, 'the NUL character is not supported')
  end
  if code_point >= FIRST_SURROGATE and code_point <= LAST_SURROGATE then
    fail(start, 'a surrogate escape is not supported, as JS reads it as half a character')
  end
end

-- Inside a Vim collection. A control character is a code, as a raw one
-- can break the pattern.
---@param code_point integer
---@return string
local function collection_char(code_point)
  local char = vim.fn.nr2char(code_point, true)
  if code_point < FIRST_PRINTABLE or code_point == DELETE or char == COLLECTION_OPEN then
    return ('\\x%02x'):format(code_point)
  end
  if COLLECTION_ESCAPED[char] then
    return '\\' .. char
  end
  return char
end

-- Outside a collection. A letter, a digit and a multibyte character stand
-- for themselves, and any other ASCII character gets a backslash as it can
-- be special in a very magic pattern. _ is the exception, as \_ is special.
---@param code_point integer
---@return string
local function literal_text(code_point)
  local char = vim.fn.nr2char(code_point, true)
  if code_point < FIRST_PRINTABLE or code_point == DELETE then
    return '[' .. collection_char(code_point) .. ']'
  end
  if code_point >= ASCII_LIMIT or char:match('^[%w_ ]$') then
    return char
  end
  return '\\' .. char
end

---@param set RegexSet
---@return string
local function set_text(set)
  return (set.negated and '[^%s]' or '[%s]'):format(set.items)
end

---@param st RegexState
---@param start integer position of the backslash, for the error
---@param digits integer
---@param name string escape letter, for the error
---@return integer
local function read_hex(st, start, digits, name)
  local text = st.src:sub(st.pos, st.pos + digits - 1)
  if #text ~= digits or text:find('%X') then
    fail(start, ('incomplete \\%s escape, it needs %d hex digits'):format(name, digits))
  end
  st.pos = st.pos + digits
  local code_point = assert(tonumber(text, HEX_BASE))
  check_code_point(code_point, start)
  return code_point
end

---@param st RegexState
---@param start integer
---@param letter string
---@return table? escape
local function parse_code_escape(st, start, letter)
  if letter == 'x' then
    return { kind = 'char', code_point = read_hex(st, start, HEX_BYTE_DIGITS, 'x') }
  end
  if letter == 'u' then
    if peek(st) == '{' then
      fail(start, '\\u{...} code point escapes are not supported')
    end
    return { kind = 'char', code_point = read_hex(st, start, HEX_UNIT_DIGITS, 'u') }
  end
  return nil
end

---@param start integer
---@param letter string
local function reject_escape(start, letter)
  if letter == 'k' then
    fail(start, 'named back references are not supported')
  elseif letter == 'p' or letter == 'P' then
    fail(start, 'Unicode property escapes are not supported')
  elseif letter == 'c' then
    fail(start, '\\c control escapes are not supported')
  elseif letter == '0' then
    fail(start, '\\0 is not supported')
  end
end

---@param st RegexState
---@param start integer
---@param letter string a digit from 1 to 9
---@param in_class boolean
---@return table
local function parse_digit_escape(st, start, letter, in_class)
  if in_class then
    fail(start, 'an octal escape in a class is not supported')
  end
  if peek(st):match('^%d$') then
    fail(start, 'a back reference with two digits is not supported')
  end
  return { kind = 'backref', group = tonumber(letter) }
end

-- Reads the escape that starts at the backslash. A class gets the same
-- escapes as the main pattern, except the ones that need a position.
---@param st RegexState
---@param in_class boolean
---@return table escape kind is char, set, boundary or backref
local function parse_escape(st, in_class)
  local start = st.pos
  local letter = st.src:sub(start + 1, start + 1)
  if letter == '' then
    fail(start, 'the pattern ends with a backslash')
  end
  st.pos = start + 2

  if CLASS_ESCAPES[letter] then
    return { kind = 'set', set = CLASS_ESCAPES[letter] }
  end
  if CONTROL_ESCAPES[letter] then
    return { kind = 'char', code_point = CONTROL_ESCAPES[letter] }
  end
  local code_escape = parse_code_escape(st, start, letter)
  if code_escape then
    return code_escape
  end
  reject_escape(start, letter)

  if letter == 'b' then
    if in_class then
      return { kind = 'char', code_point = BACKSPACE }
    end
    return { kind = 'boundary', text = WORD_BOUNDARY }
  end
  if letter == 'B' then
    if in_class then
      fail(start, '\\B in a class is not supported')
    end
    return { kind = 'boundary', text = NOT_WORD_BOUNDARY }
  end
  if letter:match('^[1-9]$') then
    return parse_digit_escape(st, start, letter, in_class)
  end
  if letter:match('^%a$') then
    fail(start, ('unknown escape \\%s'):format(letter))
  end

  -- Any other escaped character stands for itself.
  st.pos = start + 1
  local code_point = read_char(st)
  return { kind = 'char', code_point = code_point }
end

---@param st RegexState
---@param start integer
---@return integer code_point
local function class_literal(st, start)
  local code_point = read_char(st)
  if code_point >= FIRST_ASTRAL then
    fail(start, 'a character outside the Basic Multilingual Plane in a class is not supported')
  end
  return code_point
end

---@class RegexClassAtom
---@field code_point integer?
---@field set RegexSet?

---@param st RegexState
---@return RegexClassAtom
local function parse_class_atom(st)
  local start = st.pos
  if peek(st) == '\\' then
    local escape = parse_escape(st, true)
    if escape.kind == 'set' then
      return { set = escape.set }
    end
    return { code_point = escape.code_point }
  end
  return { code_point = class_literal(st, start) }
end

-- A range end that is a class escape would be a literal hyphen in a JS
-- regex without the u flag, and a syntax error with it. Neither is a range.
---@param st RegexState
---@param first RegexClassAtom
---@param start integer
---@return string text
local function parse_class_range(st, first, start)
  st.pos = st.pos + 1
  local last = parse_class_atom(st)
  if first.set or last.set then
    fail(start, 'a class escape in a range is not supported')
  end
  if last.code_point < first.code_point then
    fail(start, 'the range is out of order')
  end
  return collection_char(first.code_point) .. '-' .. collection_char(last.code_point)
end

---@param positive string
---@param sets RegexSet[] the negated escapes of the class, as \D
---@param negated boolean
---@return string
local function class_text(positive, sets, negated)
  if #sets == 0 then
    return (negated and '[^%s]' or '[%s]'):format(positive)
  end

  -- A collection cannot hold the complement of a set, so the class is an
  -- alternation of collections. Its complement is a look ahead and one
  -- character.
  local alternatives = {}
  if positive ~= '' then
    table.insert(alternatives, ('[%s]'):format(positive))
  end
  for _, set in ipairs(sets) do
    table.insert(alternatives, set_text(set))
  end
  local union = '%(' .. table.concat(alternatives, '|') .. ')'
  if negated then
    return '%(' .. union .. '@!.)'
  end
  return union
end

---@param st RegexState
---@return RegexAtom
local function parse_class(st)
  local start = st.pos
  st.pos = st.pos + 1
  local negated = peek(st) == '^'
  if negated then
    st.pos = st.pos + 1
  end

  local positive = {}
  local sets = {}
  while peek(st) ~= ']' do
    if st.pos > #st.src then
      fail(start, 'unclosed class')
    end
    local item_start = st.pos
    local atom = parse_class_atom(st)
    local after_dash = st.src:sub(st.pos + 1, st.pos + 1)
    if peek(st) == '-' and after_dash ~= ']' and after_dash ~= '' then
      table.insert(positive, parse_class_range(st, atom, item_start))
    elseif atom.set and atom.set.negated then
      table.insert(sets, atom.set)
    elseif atom.set then
      table.insert(positive, atom.set.items)
    else
      table.insert(positive, collection_char(atom.code_point))
    end
  end
  st.pos = st.pos + 1

  if #positive == 0 and #sets == 0 then
    fail(start, 'an empty class is not supported')
  end
  return { text = class_text(table.concat(positive), sets, negated) }
end

---@param st RegexState
---@return integer? min, integer? max, integer? length bytes of the quantifier
local function parse_braces(st)
  local exact, after_exact = st.src:match('^{(%d+)}()', st.pos)
  if exact then
    return tonumber(exact), tonumber(exact), after_exact - st.pos
  end
  local open_min, open_end = st.src:match('^{(%d+),}()', st.pos)
  if open_min then
    return tonumber(open_min), nil, open_end - st.pos
  end
  local low, high, range_end = st.src:match('^{(%d+),(%d+)}()', st.pos)
  if low then
    return tonumber(low), tonumber(high), range_end - st.pos
  end
  return nil, nil, nil
end

---@param st RegexState
---@return boolean
local function at_braces_quantifier(st)
  return peek(st) == '{' and select(3, parse_braces(st)) ~= nil
end

---@param min integer
---@param max integer?
---@param lazy boolean
---@return string
local function quantifier_text(min, max, lazy)
  local upper = max and tostring(max) or ''
  if min == max then
    return ('{%d}'):format(min)
  end
  if not lazy then
    if min == 0 and not max then
      return '*'
    elseif min == 1 and not max then
      return '+'
    elseif min == 0 and max == 1 then
      return '?'
    end
    return ('{%d,%s}'):format(min, upper)
  end
  if min == 0 and not max then
    return '{-}'
  end
  return ('{-%d,%s}'):format(min, upper)
end

-- Reads a quantifier at the current place, or nothing. A brace that is not
-- a quantifier is a literal in JS, so it is not an error here.
---@param st RegexState
---@return string? text
local function parse_quantifier(st)
  local start = st.pos
  local char = peek(st)
  local min, max, length
  if char == '*' then
    min, max, length = 0, nil, 1
  elseif char == '+' then
    min, max, length = 1, nil, 1
  elseif char == '?' then
    min, max, length = 0, 1, 1
  elseif char == '{' then
    min, max, length = parse_braces(st)
  end
  if not min then
    return nil
  end

  if min > MAX_REPEAT or (max and max > MAX_REPEAT) then
    fail(start, ('the quantifier is too big, the limit is %d'):format(MAX_REPEAT))
  end
  if max and max < min then
    fail(start, 'the quantifier range is out of order')
  end
  st.pos = st.pos + length
  local lazy = peek(st) == '?'
  if lazy then
    st.pos = st.pos + 1
  end
  return quantifier_text(min, max, lazy)
end

local parse_alternation

---@param st RegexState
---@param start integer position of the paren
---@return string prefix, RegexGroupKind kind, boolean capturing
local function parse_group_open(st, start)
  if peek(st) ~= '?' then
    if st.lookbehind_depth > 0 then
      fail(start, 'a group inside a lookbehind is not supported')
    end
    if st.groups >= MAX_GROUPS then
      fail(start, ('more than %d groups, as Vim has no more'):format(MAX_GROUPS))
    end
    st.groups = st.groups + 1
    return '(', { suffix = '' }, true
  end

  local two = st.src:sub(st.pos + 1, st.pos + 2)
  local one = st.src:sub(st.pos + 1, st.pos + 1)
  if GROUP_KINDS[two] then
    st.pos = st.pos + 3
    return '%(', GROUP_KINDS[two], false
  elseif GROUP_KINDS[one] then
    st.pos = st.pos + 2
    return '%(', GROUP_KINDS[one], false
  elseif one == '<' then
    fail(start, 'named groups are not supported')
  end
  fail(start, 'inline flags are not supported')
  return '', { suffix = '' }, false
end

---@param st RegexState
---@return RegexAtom
local function parse_group(st)
  local start = st.pos
  st.pos = st.pos + 1
  local prefix, kind, capturing = parse_group_open(st, start)
  local number = st.groups

  if kind.lookbehind then
    st.lookbehind_depth = st.lookbehind_depth + 1
  end
  local body = parse_alternation(st)
  if kind.lookbehind then
    st.lookbehind_depth = st.lookbehind_depth - 1
  end

  if peek(st) ~= ')' then
    fail(start, 'unclosed group')
  end
  st.pos = st.pos + 1
  if capturing then
    st.closed[number] = true
  end
  return { text = prefix .. body .. ')' .. kind.suffix, assertion = kind.suffix ~= '' }
end

---@param st RegexState
---@param escape table
---@param start integer
---@return RegexAtom
local function escape_atom(st, escape, start)
  if escape.kind == 'set' then
    return { text = set_text(escape.set) }
  elseif escape.kind == 'boundary' then
    return { text = escape.text, assertion = true }
  elseif escape.kind == 'backref' then
    if st.lookbehind_depth > 0 then
      fail(start, 'a back reference inside a lookbehind is not supported')
    end
    table.insert(
      st.refs,
      { group = escape.group, pos = start, closed = st.closed[escape.group] == true }
    )
    return { text = '\\' .. escape.group }
  end
  return { text = literal_text(escape.code_point) }
end

---@param st RegexState
---@return RegexAtom
local function parse_atom(st)
  local start = st.pos
  local char = peek(st)
  if char == '(' then
    return parse_group(st)
  elseif char == '[' then
    return parse_class(st)
  elseif char == '\\' then
    return escape_atom(st, parse_escape(st, false), start)
  elseif char == '.' then
    st.pos = st.pos + 1
    return { text = DOT }
  elseif char == '^' then
    st.pos = st.pos + 1
    return { text = LINE_START, assertion = true }
  elseif char == '$' then
    st.pos = st.pos + 1
    return { text = LINE_END, assertion = true }
  elseif char == '*' or char == '+' or char == '?' or at_braces_quantifier(st) then
    fail(start, 'nothing to repeat')
  end

  local code_point = read_char(st)
  return { text = literal_text(code_point), astral = code_point >= FIRST_ASTRAL }
end

---@param st RegexState
---@return string
local function parse_term(st)
  local start = st.pos
  local atom = parse_atom(st)
  local quantifier = parse_quantifier(st)
  if not quantifier then
    return atom.text
  end

  if atom.assertion then
    fail(start, 'a quantifier after an assertion is not supported')
  end
  if atom.astral then
    fail(
      start,
      'a quantifier on a character outside the Basic Multilingual Plane is not supported, '
        .. 'as JS repeats only the last half of it'
    )
  end
  if parse_quantifier(st) then
    fail(st.pos, 'nothing to repeat')
  end
  return atom.text .. quantifier
end

---@param st RegexState
---@return string
local function parse_sequence(st)
  local terms = {}
  while st.pos <= #st.src do
    local char = peek(st)
    if char == '|' or char == ')' then
      break
    end
    table.insert(terms, parse_term(st))
  end
  return table.concat(terms)
end

---@param st RegexState
---@return string
function parse_alternation(st)
  local branches = { parse_sequence(st) }
  while peek(st) == '|' do
    st.pos = st.pos + 1
    table.insert(branches, parse_sequence(st))
  end
  return table.concat(branches, '|')
end

-- A reference can name a group that comes later in the pattern, so the
-- check waits for the end.
---@param st RegexState
local function check_references(st)
  for _, ref in ipairs(st.refs) do
    if ref.group > st.groups then
      fail(ref.pos, ('back reference \\%d has no group %d'):format(ref.group, ref.group))
    end
    if not ref.closed then
      fail(ref.pos, ('back reference \\%d is used before its group is closed'):format(ref.group))
    end
  end
end

---@param st RegexState
---@return string
local function translate(st)
  local body = parse_alternation(st)
  if st.pos <= #st.src then
    fail(st.pos, 'unmatched )')
  end
  check_references(st)
  return body
end

---@param pattern string JS regex source, without the slashes and flags
---@return string? vim_regex very magic, starts with \v
---@return string? err the reason and the place, when the pattern cannot be translated exactly
function M.to_vim(pattern)
  ---@type RegexState
  local st = {
    src = pattern,
    pos = 1,
    groups = 0,
    closed = {},
    refs = {},
    lookbehind_depth = 0,
  }
  local ok, result = pcall(translate, st)
  if ok then
    return VERY_MAGIC .. CASE_SENSITIVE .. result, nil
  end
  if getmetatable(result) ~= RegexError then
    error(result, 0)
  end
  local regex_error = result --[[@as { pos: integer, reason: string }]]
  return nil, ('regex /%s/ at position %d: %s'):format(pattern, regex_error.pos, regex_error.reason)
end

return M

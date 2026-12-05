-- vscode_compat.regex turns a JS regex of a problem matcher into a Vim
-- regex. A pattern that cannot be translated exactly must give an error.
-- It must never give a Vim regex that matches other text.
local regex = require('vscode_compat.regex')

-- A user can set these in the config. The result must not depend on them,
-- as JS has no case folding.
vim.o.ignorecase = true
vim.o.smartcase = false

local VERY_MAGIC_PREFIX = '\\v'

---@param code integer
---@return string
local function char(code)
  return vim.fn.nr2char(code, true)
end

local NBSP = char(0x00a0)
local IDEOGRAPHIC_SPACE = char(0x3000)
local LINE_SEPARATOR = char(0x2028)

---@param js string
---@return string
local function translate(js)
  local out, err = regex.to_vim(js)
  assert(out, ('/%s/ was rejected: %s'):format(js, tostring(err)))
  assert(err == nil, 'a result has no error')
  assert(vim.startswith(out, VERY_MAGIC_PREFIX), ('/%s/ gave %q, not very magic'):format(js, out))
  return out
end

---@param js string
---@param line string
---@return boolean
local function matches(js, line)
  return vim.regex(translate(js)):match_str(line) ~= nil
end

---@param cases { [1]: string, [2]: string[], [3]: string[] }[]
local function check_cases(cases)
  for _, case in ipairs(cases) do
    local js, hits, misses = case[1], case[2], case[3]
    local re = vim.regex(translate(js))
    for _, line in ipairs(hits) do
      assert(re:match_str(line) ~= nil, ('/%s/ must match %q (%q)'):format(js, line, translate(js)))
    end
    for _, line in ipairs(misses) do
      assert(
        re:match_str(line) == nil,
        ('/%s/ must not match %q (%q)'):format(js, line, translate(js))
      )
    end
  end
end

---@param js string
---@param reason string text the message must have
local function check_rejected(js, reason)
  local out, err = regex.to_vim(js)
  assert(out == nil, ('/%s/ must be rejected, got %q'):format(js, tostring(out)))
  assert(type(err) == 'string', ('/%s/ must give an error text'):format(js))
  assert(err:find(reason, 1, true), ('/%s/ error must have %q, got %q'):format(js, reason, err))
end

-- The text is the same in a match, so a wrong end shows here.
---@param js string
---@param line string
---@return integer start, integer stop 0-based, stop is exclusive
local function span(js, line)
  local _, start, stop = unpack(vim.fn.matchstrpos(line, translate(js)))
  return start, stop
end

-- Plain constructs.
check_cases({
  { 'abc', { 'abc', 'xabcx' }, { 'ab', 'ABC', 'a bc' } },
  { '', { '', 'anything' }, {} },
  { 'a.c', { 'abc', 'a.c', 'a├c' }, { 'ac', 'a\rc', 'a\nc', 'a' .. LINE_SEPARATOR .. 'c' } },
  { '^abc', { 'abc', 'abcd' }, { 'xabc', ' abc' } },
  { 'abc$', { 'abc', 'xabc' }, { 'abcx', 'abc ' } },
  { '^$', { '' }, { ' ', 'a' } },
  -- Inside a pattern the anchors are not literal, and they cannot match.
  { 'a^b', {}, { 'a^b', 'ab' } },
  { 'a$b', {}, { 'a$b', 'ab' } },
  { '(^a|b$)', { 'ax', 'xb' }, { 'xax', 'bx', 'x' } },
  { '(?:^|,)a', { 'a', 'x,a' }, { 'xa' } },
  { 'a|b', { 'a', 'b', 'xbx' }, { 'c', 'xyz' } },
  { '^(?:a|b)c$', { 'ac', 'bc' }, { 'abc', 'c', 'cc' } },
  { 'a(b|)c', { 'ac', 'abc' }, { 'abbc', 'a c' } },
  { 'a()c', { 'ac' }, { 'abc' } },
})

-- JS has no case folding, so ignorecase of Vim must not apply.
check_cases({
  { 'abc', { 'abc' }, { 'ABC', 'aBc' } },
  { '[a-c]x', { 'bx' }, { 'BX', 'Bx' } },
  { '\\wx', { 'ax' }, {} },
})

-- vim.fn.match and matchlist follow 'ignorecase', and vim.regex does not.
assert(vim.fn.match('ABC', translate('abc')) == -1, 'ignorecase must not change the match')
assert(vim.fn.match('ABC', translate('[a-c]+')) == -1, 'ignorecase must not change a class')
assert(vim.fn.match('ABC', translate('(?<=A)b')) == -1, 'ignorecase must not change a look around')

-- Character classes.
check_cases({
  { '^[a-c]+$', { 'a', 'abcabc' }, { '', 'abd', 'ABC' } },
  { '^[^a-c]$', { 'd', '-', '├' }, { 'a', 'c', '' } },
  { '^[abc]$', { 'a', 'c' }, { 'd', 'ab' } },
  { '^[a-cx-z]$', { 'a', 'y' }, { 'd' } },
  { '^[\\]]$', { ']' }, { '[', 'a' } },
  { '^[a\\]b]$', { ']', 'a', 'b' }, { '[' } },
  { '^[[]$', { '[' }, { ']', '' } },
  -- JS reads this as the class [[:alph] and then ]+.
  { '^[[:alpha:]]+$', { 'a]', '[]]', ':]' }, { 'b]', 'a', 'a:' } },
  { '^[\\^a]$', { '^', 'a' }, { 'b' } },
  { '^[a^]$', { '^', 'a' }, { 'b' } },
  { '^[a-]$', { '-', 'a' }, { 'b' } },
  { '^[-a]$', { '-', 'a' }, { 'b' } },
  { '^[\\-a]$', { '-', 'a' }, { 'b' } },
  { '^[a\\\\]$', { '\\', 'a' }, { 'b' } },
  { '^[\\w.-]+$', { 'a.b-c_1' }, { 'a b', 'a/b' } },
  { '^[\\d_]+$', { '12_3' }, { 'a', '1a' } },
  { '^[\\d]$', { '5' }, { 'd', 'a' } },
  { '^[\\s]$', { ' ', '\t', NBSP }, { 'a' } },
  { '^[\\S\\s]$', { 'a', ' ', '├', '\r' }, { '' } },
  { '^[\\S]$', { 'a', '├' }, { ' ', '\t', '\r', NBSP, '' } },
  { '^[\\D]$', { 'a', '├' }, { '1', '' } },
  { '^[\\W]$', { '-', 'é' }, { 'a', '_', '1' } },
  { '^[^\\S]$', { ' ', '\t', IDEOGRAPHIC_SPACE }, { 'a' } },
  { '^[^\\d\\s]$', { 'a', '-' }, { '1', ' ' } },
  { '^[^\\D]$', { '1' }, { 'a' } },
  { '^[a\\D]$', { 'a', 'b' }, { '1' } },
  { '^[^a\\D]$', { '1' }, { 'a', 'b' } },
  { '^[\\b]$', { '\b' }, { 'b', ' ' } },
  { '^[\\t\\r\\f\\v]$', { '\t', '\r', '\f', '\v' }, { 't', 'r' } },
  { '^[\\x41-\\x43]$', { 'A', 'C' }, { 'D', 'a' } },
  { '^[\\u0041]$', { 'A' }, { 'a' } },
  { '^[\\.\\*\\/]+$', { './*' }, { 'a' } },
  { '^[├┤]+$', { '├┤├' }, { '├a', '' } },
  { '^[├-┤]+$', { '├┤' .. char(0x2520) }, { 'a' } },
  { '^[^├]$', { 'a', '┤' }, { '├' } },
  { '^[<>=@%~&{}|()+?*$!#]+$', { '<>=@%~&{}|()+?*$!#' }, { 'a' } },
  { '^[\\n]$', { '\n' }, { 'n' } },
})

-- Escapes outside a class.
check_cases({
  { '^\\d+$', { '0', '1234' }, { '', '12a', 'a', char(0x0661) } },
  { '^\\D$', { 'a', '-', '├' }, { '1', '' } },
  { '^\\w+$', { 'aZ_9' }, { 'é', 'a-b', '', '├' } },
  { '^\\W$', { '-', 'é', ' ', '├' }, { 'a', '_', '1', '' } },
  {
    '^\\s$',
    { ' ', '\t', '\r', '\f', '\v', NBSP, IDEOGRAPHIC_SPACE, LINE_SEPARATOR },
    { 'a', '' },
  },
  { '^\\S$', { 'a', '├', '-' }, { ' ', '\t', '\r', '\f', '\v', NBSP, IDEOGRAPHIC_SPACE, '' } },
  { 'a\\sb', { 'a b', 'a\tb', 'a\rb' }, { 'ab', 'a  b' } },
  { '^\\t$', { '\t' }, { 't', ' ' } },
  { '^\\r$', { '\r' }, { 'r' } },
  { '^\\f$', { '\f' }, { 'f' } },
  { '^\\v$', { '\v' }, { 'v' } },
  { 'a\\nb', { 'a\nb' }, { 'anb', 'ab', 'a b' } },
  { '^\\x41$', { 'A' }, { 'a', 'x41' } },
  { '^\\x411$', { 'A1' }, { 'A', 'a1' } },
  { '^\\u0041$', { 'A' }, { 'a', 'u0041' } },
  { '^\\u00e9$', { 'é' }, { 'e' } },
  { '^\\u251C$', { '├' }, { 'a' } },
  { '^\\u00e91$', { 'é1' }, { 'é' } },
  { '^\\.\\*\\+\\?\\(\\)\\[\\]\\{\\}\\|\\^\\$\\\\\\/$', { '.*+?()[]{}|^$\\/' }, { 'a' } },
  { '^\\-\\_\\@\\%\\&\\~\\=\\<\\>\\#\\!\\,\\:\\;$', { '-_@%&~=<>#!,:;' }, { 'a' } },
  { '^\\"\\\'\\`\\ $', { '"\'` ' }, { 'a' } },
})

-- JS word boundaries are ASCII only. The keyword words of Vim are not.
check_cases({
  {
    '\\bfoo\\b',
    { 'foo', 'a foo b', '(foo)', 'foo.', 'éfoo', 'fooé', '-foo-' },
    { 'xfoo', 'foox', 'foo_', '1foo' },
  },
  { '^\\b', { 'a', '_' }, { '', ' a', '-' } },
  { '\\b$', { 'a', 'a b' }, { '', 'a ' } },
  { 'a\\b', { 'a', 'a b', 'aé' }, { 'ab' } },
  { '\\b.', { 'a' }, { '' } },
  { 'a\\Bb', { 'ab' }, { 'a b', 'a' } },
  { '\\Bfoo', { 'xfoo', '_foo' }, { ' foo', 'foo' } },
  { '^\\B$', { '' }, { 'a' } },
  { '^\\B.$', { '-' }, { 'a' } },
  { 'o\\B.', { 'foo' }, { 'fo ' } },
})

-- Quantifiers.
check_cases({
  { '^ab*c$', { 'ac', 'abc', 'abbbc' }, { 'adc', 'a' } },
  { '^ab+c$', { 'abc', 'abbc' }, { 'ac' } },
  { '^ab?c$', { 'ac', 'abc' }, { 'abbc' } },
  { '^a{2}$', { 'aa' }, { 'a', 'aaa' } },
  { '^a{2,}$', { 'aa', 'aaaa' }, { 'a' } },
  { '^a{2,3}$', { 'aa', 'aaa' }, { 'a', 'aaaa' } },
  { '^a{0,1}$', { '', 'a' }, { 'aa' } },
  { '^a{0}$', { '' }, { 'a' } },
  { '^(ab){2}$', { 'abab' }, { 'ab', 'ababab' } },
  { '^[ab]{3}$', { 'aba' }, { 'ab', 'abab' } },
  { '^.{1,2}$', { 'a', 'ab', '├', '├├' }, { '', 'abc' } },
  { '^├{2}$', { '├├' }, { '├', '├├├' } },
  { '^(?:ab)+$', { 'ab', 'abab' }, { 'aba', '' } },
  { '^a*$', { '', 'aaa' }, { 'b' } },
  -- A brace that does not make a quantifier is a literal in JS.
  { '^a{$', { 'a{' }, { 'a', 'a{{' } },
  { '^a{1$', { 'a{1' }, { 'a' } },
  { '^a{1,$', { 'a{1,' }, { 'a' } },
  { '^a{,3}$', { 'a{,3}' }, { 'a', 'aaa' } },
  { '^a{x}$', { 'a{x}' }, { 'a' } },
  { '^a{1,x}$', { 'a{1,x}' }, { 'a' } },
  { '^{abc}$', { '{abc}' }, { 'abc' } },
  { '^a}$', { 'a}' }, { 'a' } },
  { '^a]$', { 'a]' }, { 'a' } },
  { '^\\{2\\}$', { '{2}' }, { '22' } },
})

-- A lazy quantifier gives the shortest match, and so it changes the end.
-- The end is a byte offset, and the character ├ has 3 bytes.
local lazy_cases = {
  { 'a.*b', 'aXbYb', 5 },
  { 'a.*?b', 'aXbYb', 3 },
  { 'a.+?b', 'aXbYb', 3 },
  { 'a.??b', 'abXb', 2 },
  { 'a.{1,2}?', 'aXYZ', 2 },
  { 'a.{2,}?', 'aXYZ', 3 },
  { 'a.{2}?', 'aXYZ', 3 },
  { 'a(?:XY)+?', 'aXYXY', 3 },
  { 'a(XY)*?', 'aXYXY', 1 },
  { 'a├*?', 'a├├├', 1 },
  { 'a├+?', 'a├├├', 4 },
  { 'a├+', 'a├├├', 10 },
  { 'a\\d+?', 'a123', 2 },
  { 'a\\d*?', 'a123', 1 },
  { 'a[^b]*?c', 'aXcYc', 3 },
}
for _, case in ipairs(lazy_cases) do
  local js, line, expected_end = case[1], case[2], case[3]
  local start, stop = span(js, line)
  assert(start == 0, ('/%s/ start of %q is %d'):format(js, line, start))
  assert(
    stop == expected_end,
    ('/%s/ end in %q is %d, not %d'):format(js, line, stop, expected_end)
  )
end

-- A group gives its text, and a non-capturing group does not.
do
  local list = vim.fn.matchlist('x 12-345 y', translate('(\\d+)-(\\d+)'))
  assert(list[2] == '12' and list[3] == '345', vim.inspect(list))

  list = vim.fn.matchlist('ab', translate('(?:a)(b)'))
  assert(list[1] == 'ab' and list[2] == 'b', vim.inspect(list))

  list = vim.fn.matchlist('ab', translate('(?:(a))((?:b))'))
  assert(list[2] == 'a' and list[3] == 'b', vim.inspect(list))

  list = vim.fn.matchlist('http://localhost:3000/', translate('Local:\\s+http://localhost:(\\d+)/'))
  assert(#list == 0, 'no match without the Local label')

  list = vim.fn.matchlist('a ├ 12 ┤', translate('(├\\D*\\d{1,2}\\D+┤)'))
  assert(list[2] == '├ 12 ┤', vim.inspect(list))
end

-- Back references.
check_cases({
  { '(a)\\1', { 'aa' }, { 'ab', 'a' } },
  { '([\'"])x\\1', { '"x"', "'x'" }, { '"x\'' } },
  { '^(a)(b)\\2\\1$', { 'abba' }, { 'abab' } },
  -- A group that did not take part matches the empty text.
  { '^(?:(a)|b)\\1$', { 'aa', 'b' }, { 'ba', 'a' } },
  { '^(├)\\1$', { '├├' }, { '├a' } },
  { '^(\\w)\\1$', { 'aa' }, { 'ab' } },
})

-- Look around. The text of the look around is not in the match.
check_cases({
  { 'foo(?=bar)', { 'foobar' }, { 'foo', 'foobaz', 'barfoo' } },
  { 'foo(?!bar)', { 'foo', 'foobaz' }, { 'foobar' } },
  { '(?<=\\$)\\d+', { '$5', 'a$12' }, { '5', '€5' } },
  { '(?<!\\$)\\b\\d+', { '5', ' 12' }, { '$5' } },
  { '(?<=ab|c)d', { 'abd', 'cd' }, { 'd', 'bd', 'ad' } },
  { '(?<=^)a', { 'a' }, { 'ba' } },
  { '(?<!^)a', { 'ba' }, { 'a' } },
  { '^(?!.*error).*$', { 'fine', '' }, { 'an error' } },
  { '(?=.*a)(?=.*b)', { 'ab', 'ba' }, { 'a', 'b' } },
  { '(?<=├)x', { '├x' }, { 'x', 'ax' } },
  { '(?=a)a', { 'a' }, { 'b' } },
  { '(?:a(?=b))+', { 'ab' }, { 'a' } },
})
assert(select(2, span('foo(?=bar)', 'foobar')) == 3, 'lookahead is not in the match')
assert(select(2, span('(?<=\\$)\\d+', '$12 ')) == 3, 'lookbehind is not in the match')
assert(select(1, span('(?<=\\$)\\d+', '$12 ')) == 1, 'lookbehind starts after the text')
assert(
  vim.fn.matchlist('foobar', translate('foo(?=(b)ar)'))[2] == 'b',
  'a group in a lookahead is captured'
)

-- Characters that are special in a very magic pattern but not in JS.
do
  local literals = [=[<>=@%~&"'#!,:;-/_` ]=]
  for char_text in literals:gmatch('.') do
    local line = 'a' .. char_text .. 'b'
    check_cases({
      { '^a' .. char_text .. 'b$', { line }, { 'ab', 'a' .. char_text .. char_text .. 'b' } },
      { '^a' .. char_text .. '+b$', { line, 'a' .. char_text .. char_text .. 'b' }, { 'ab' } },
      { '^[' .. char_text .. ']$', { char_text }, { 'a' } },
    })
  end

  -- An escaped punctuation character is the same character.
  local punctuation = [=[!"#$%&'()*+,-./:;<=>?@[\]^_`{|}~ ]=]
  for char_text in punctuation:gmatch('.') do
    check_cases({
      {
        '^a\\' .. char_text .. 'b$',
        { 'a' .. char_text .. 'b' },
        { 'ab', 'a' .. char_text .. char_text .. 'b', 'axb' },
      },
    })
  end
end
check_cases({
  { '%x41', { '%x41' }, { 'A', 'x41' } },
  { '%\\(a%\\)', { '%(a%)' }, { 'a' } },
  { '<foo>', { '<foo>' }, { 'foo', ' foo ' } },
  { 'a=b', { 'a=b' }, { 'ab' } },
  { 'a@=b', { 'a@=b' }, { 'ab' } },
  { 'a@!b', { 'a@!b' }, { 'ab' } },
  { 'a~b', { 'a~b' }, { 'ab', 'axb' } },
  { 'a&b', { 'a&b' }, { 'ab' } },
  { 'a\\|b', { 'a|b' }, { 'a', 'b' } },
  { '\\{1,2\\}', { '{1,2}' }, { '1' } },
  { '~', { '~' }, { 'x' } },
  { '\\/', { '/' }, { 'x' } },
  { 'a/b', { 'a/b' }, { 'ab' } },
  { 'a_b', { 'a_b' }, { 'ab', 'a b' } },
  { '\\_', { '_' }, { 'x' } },
})

-- Characters that are not ASCII.
check_cases({
  { '├', { '├', 'a├b' }, { 'a', '┤' } },
  { '^├+$', { '├', '├├├' }, { '├┤' } },
  { '^.$', { '├', 'é' }, { '├├' } },
  { '^\\W$', { '├' }, {} },
  { '^[^a]$', { '├' }, { 'a' } },
  { 'é', { 'é' }, { 'e' } },
  { '😀', { 'a😀b' }, { '😁' } },
  { '😀\\d', { '😀1' }, { '😀' } },
})

-- Patterns from real problem matchers. The lines are from the tools.
local TSC_TIME = '\\[?\\D*.{1,2}[:.].{1,2}[:.].{1,2}\\D*(├\\D*\\d{1,2}\\D+┤)?(?:\\]| -)'
check_cases({
  {
    [=[^\s*(?:message TS6032:|\[?\D*.{1,2}[:.].{1,2}[:.].{1,2}\D*(├\D*\d{1,2}\D+┤)?(?:\]| -)) File change detected\. Starting incremental compilation\.\.\.]=],
    {
      '[10:15:42 AM] File change detected. Starting incremental compilation...',
      '10:15:42 - File change detected. Starting incremental compilation...',
      '  [10.15.42] File change detected. Starting incremental compilation...',
      'message TS6032: File change detected. Starting incremental compilation...',
      '[10:15:42 AM ├ 12 ms ┤] File change detected. Starting incremental compilation...',
      '\t12:01:02 - File change detected. Starting incremental compilation...',
      -- Letters can come before the time, as \D* takes them.
      'x [10:15:42 AM] File change detected. Starting incremental compilation...',
    },
    {
      '[10:15:42 AM] Starting compilation in watch mode...',
      '[10:15:42 AM] File change detected. Starting incremental compilation',
      '[10:15:42 AM] File change detected. Starting incremental compilation..',
      'File change detected. Starting incremental compilation...',
      'message TS6042: File change detected. Starting incremental compilation...',
      '[10:15:42 AM] File change detected, Starting incremental compilation...',
    },
  },
  {
    [=[^\s*(?:message TS6042:|\[?\D*.{1,2}[:.].{1,2}[:.].{1,2}\D*(├\D*\d{1,2}\D+┤)?(?:\]| -)) (?:Compilation complete\.|Found \d+ errors?\.) Watching for file changes\.]=],
    {
      '[10:15:42 AM] Found 0 errors. Watching for file changes.',
      '[10:15:42 AM] Found 1 error. Watching for file changes.',
      '10:15:42 - Found 12 errors. Watching for file changes.',
      'message TS6042: Compilation complete. Watching for file changes.',
      '[10:15:42 AM ├ 12 ms ┤] Compilation complete. Watching for file changes.',
    },
    {
      '[10:15:42 AM] Found errors. Watching for file changes.',
      '[10:15:42 AM] Found 0 errors. Watching for file changes',
      '[10:15:42 AM] Starting compilation in watch mode...',
      'Found 0 errors. Watching for file changes.',
      'message TS6032: Compilation complete. Watching for file changes.',
    },
  },
  {
    [=[VITE v\d+\.\d+\.\d+\s+ready in \d+ ms]=],
    {
      '  VITE v5.4.11  ready in 312 ms',
      'VITE v10.0.1 ready in 5 ms',
      'VITE v5.4.11\tready in 9 ms',
    },
    {
      'VITE v5.4  ready in 312 ms',
      'vite v5.4.11  ready in 312 ms',
      'VITE v5.4.11ready in 3 ms',
      'VITE v5.4.11  ready in ms',
    },
  },
  {
    [=[Local:\s+http://localhost:(\d+)/]=],
    { '  Local:   http://localhost:5173/', 'Local: http://localhost:3000/' },
    {
      'Local: http://localhost:/',
      'Network: http://localhost:5173/',
      'Local:http://localhost:5173/',
      'Local: http://localhost:5173',
    },
  },
  {
    [=[Started \w+ in \d+\.\d+ seconds]=],
    {
      '2024-05-01 INFO Started DemoApplication in 3.456 seconds (process running for 4.1)',
      'Started App in 0.5 seconds',
    },
    {
      'Started DemoApplication in 3 seconds',
      'Started in 3.4 seconds',
      'Started Demo-App in 3.4 seconds',
    },
  },
  {
    [=[webpack \d+\.\d+\.\d+ compiled (successfully|with \d+ warnings?)]=],
    {
      'webpack 5.91.0 compiled successfully in 1234 ms',
      'webpack 5.91.0 compiled with 1 warning',
      'webpack 5.91.0 compiled with 12 warnings in 5 ms',
    },
    {
      'webpack 5.91.0 compiled with 1 error',
      'webpack 5.91 compiled successfully',
      'webpack 5.91.0 compiled with warnings',
    },
  },
})
assert(
  vim.fn.matchlist(
    '  Local:   http://localhost:5173/',
    translate([=[Local:\s+http://localhost:(\d+)/]=])
  )[2] == '5173',
  'the port is the first group'
)
assert(
  vim.fn.matchlist(
    'webpack 5.91.0 compiled with 2 warnings',
    translate([=[webpack \d+\.\d+\.\d+ compiled (successfully|with \d+ warnings?)]=])
  )[2] == 'with 2 warnings',
  'the alternation is the first group'
)
assert(
  vim.fn.matchlist('[10:15:42 AM ├ 12 ms ┤] x', translate(TSC_TIME .. ' x'))[2]
    == '├ 12 ms ┤',
  'the group with the multibyte characters is the first group'
)
assert(matches('├', '├'), 'multibyte literal')

-- A pattern that cannot be translated exactly gives an error, and not a
-- regex that matches other text.
local rejected = {
  { '(?<name>a)', 'named groups are not supported' },
  { '(?<name>a)\\k<name>', 'named groups are not supported' },
  { '(a)\\k<name>', 'named back references are not supported' },
  { '\\k', 'named back references are not supported' },
  { '\\p{L}', 'Unicode property escapes are not supported' },
  { '\\P{L}', 'Unicode property escapes are not supported' },
  { '\\p', 'Unicode property escapes are not supported' },
  { '[\\p{L}]', 'Unicode property escapes are not supported' },
  { '\\u{41}', 'code point escapes are not supported' },
  { '\\cA', 'control escapes are not supported' },
  { '[\\cA]', 'control escapes are not supported' },
  { '\\0', '\\0 is not supported' },
  { '[\\0]', '\\0 is not supported' },
  { '(?i)a', 'inline flags are not supported' },
  { '(?i:a)', 'inline flags are not supported' },
  { '(?-i:a)', 'inline flags are not supported' },
  { '(?s)a', 'inline flags are not supported' },
  { '(?a', 'inline flags are not supported' },
  { '(?', 'inline flags are not supported' },
  { '(?<=(a))b', 'group inside a lookbehind' },
  { '(?<!(a))b', 'group inside a lookbehind' },
  { '(a)(?<=\\1)b', 'back reference inside a lookbehind' },
  { '\\1', 'no group 1' },
  { '(a)\\2', 'no group 2' },
  { '(a\\1)', 'before its group is closed' },
  { '\\1(a)', 'before its group is closed' },
  { '(a)\\10', 'back reference with two digits' },
  { '(?:a)\\1', 'no group 1' },
  { '[\\1]', 'octal escape in a class' },
  { '*a', 'nothing to repeat' },
  { '+a', 'nothing to repeat' },
  { '?a', 'nothing to repeat' },
  { '{2}a', 'nothing to repeat' },
  { 'a|*', 'nothing to repeat' },
  { '(*a)', 'nothing to repeat' },
  { 'a**', 'nothing to repeat' },
  { 'a+*', 'nothing to repeat' },
  { 'a*??', 'nothing to repeat' },
  { 'a{2}{3}', 'nothing to repeat' },
  { '^*', 'quantifier after an assertion' },
  { '$+', 'quantifier after an assertion' },
  { '\\b+', 'quantifier after an assertion' },
  { '\\B*', 'quantifier after an assertion' },
  { '(?=a)*', 'quantifier after an assertion' },
  { '(?<!a)?', 'quantifier after an assertion' },
  { 'a{2,1}', 'quantifier range is out of order' },
  { 'a{99999}', 'quantifier is too big' },
  { '[]', 'empty class' },
  { '[^]', 'empty class' },
  { '[z-a]', 'range is out of order' },
  { '[\\w-a]', 'class escape in a range' },
  { '[a-\\d]', 'class escape in a range' },
  { '[\\B]', '\\B in a class' },
  { '(', 'unclosed group' },
  { '(a', 'unclosed group' },
  { '(?:a', 'unclosed group' },
  { '(?=a', 'unclosed group' },
  { ')', 'unmatched )' },
  { 'a)', 'unmatched )' },
  { '[a', 'unclosed class' },
  { '[a-', 'unclosed class' },
  { 'a\\', 'pattern ends with a backslash' },
  { '\\x4', 'incomplete \\x escape' },
  { '\\xZZ', 'incomplete \\x escape' },
  { '\\u12', 'incomplete \\u escape' },
  { '[\\u12]', 'incomplete \\u escape' },
  { '\\x00', 'NUL' },
  { '\\u0000', 'NUL' },
  { '[\\x00]', 'NUL' },
  { '\\ud83d\\ude00', 'surrogate' },
  { '[\\ud83d]', 'surrogate' },
  { '😀+', 'character outside the Basic Multilingual Plane' },
  { '😀{2}', 'character outside the Basic Multilingual Plane' },
  { '[😀]', 'character outside the Basic Multilingual Plane' },
  { '\\a', 'unknown escape' },
  { '\\q', 'unknown escape' },
  { '\\e', 'unknown escape' },
  { '\\g', 'unknown escape' },
  { '[\\q]', 'unknown escape' },
  { '(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)', 'more than 9 groups' },
}
for _, case in ipairs(rejected) do
  check_rejected(case[1], case[2])
end

-- Nine groups are the most Vim can reference.
assert(translate('(a)(b)(c)(d)(e)(f)(g)(h)(i)\\9'), 'nine groups')
assert(
  translate('(?:a)(?:b)(?:c)(?:d)(?:e)(?:f)(?:g)(?:h)(?:i)(?:j)(k)\\1'),
  'non-capturing groups are free'
)

-- The error names the pattern and the place.
do
  local _, err = regex.to_vim('ab(?<n>c)')
  ---@cast err string
  assert(err:find('ab(?<n>c)', 1, true), 'the error has the pattern: ' .. err)
  assert(err:find('3', 1, true), 'the error has the position: ' .. err)
end

-- Rejected input must not leak an exception.
for _, js in ipairs({ '(', '[', '\\', '(?<', '(?<=', '{', 'a{', '\\u', '\\x', '[\\', '[a-' }) do
  local ok, out, err = pcall(regex.to_vim, js)
  assert(ok, ('/%s/ raised: %s'):format(js, tostring(out)))
  assert(
    (out == nil) ~= (err == nil),
    ('/%s/ gives a result or an error, never both nor none'):format(js)
  )
end

-- The result compiles in vim.regex for every input that is accepted.
for _, js in ipairs({ '{', 'a{', '{}', '}', ']', 'a{,}', '(?:)', '(?=)', '(?<=)', '(|)' }) do
  local out = regex.to_vim(js)
  if out then
    assert(pcall(vim.regex, out), ('/%s/ gave %q which does not compile'):format(js, out))
  end
end

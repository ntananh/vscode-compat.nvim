-- Parsers of the env files that launch.json can name. The dotenv parser
-- follows lib/main.js of dotenv v17.4.2, the LINE pattern and parse():
-- https://github.com/motdotla/dotenv/blob/v17.4.2/lib/main.js
local M = {}

local WHITESPACE = '%s'
local KEY_CHAR = '[A-Za-z0-9_.%-]'
local QUOTES = { "'", '"', '`' }
local DOUBLE_QUOTE = '"'
local BYTE_ORDER_MARK = '\239\187\191'
local COMMENT_START = '#'
local NEWLINE = '\n'
local EXPORT_WORD = 'export'
local SINGLE_QUOTE = "'"
local ESCAPED_NEWLINE = '\\n'
local ESCAPED_DOLLAR = '\\$'
local SUBSTITUTION_OPEN = '${'
local SUBSTITUTION_CLOSE = '}'

-- dotenv converts every line break to \n before it parses.
---@param text string
---@return string
local function normalize_breaks(text)
  return (text:gsub('\r\n?', NEWLINE))
end

---@param text string
---@param index integer
---@return integer index of the first char that is not white space
local function skip_whitespace(text, index)
  return text:find('%S', index) or #text + 1
end

-- The index of the end of the line that holds index.
---@param text string
---@param index integer
---@return integer
local function line_end(text, index)
  return text:find(NEWLINE, index, true) or #text + 1
end

-- The end of the match of the tail of a dotenv line after a value: only
-- white space on the line, and then a comment or the end of the line.
---@param text string
---@param index integer
---@return integer? index of the end of the line, nil when the tail does not match
local function match_tail(text, index)
  local stop = line_end(text, index)
  local rest = text:sub(index, stop - 1)
  if rest:match('^[ \t\v\f]*$') or rest:match('^[ \t\v\f]*' .. COMMENT_START) then
    return stop
  end
  return nil
end

-- The value in quotes, as the pattern of dotenv reads it: white space, the
-- quote, text where a quote only comes after a backslash, the quote. The
-- longest text wins, but the text must be followed by a valid tail. The value
-- keeps its quotes.
---@param text string
---@param index integer
---@param quote string
---@return string? value, integer? stop
local function match_quoted(text, index, quote)
  local open = skip_whitespace(text, index)
  if text:sub(open, open) ~= quote then
    return nil
  end

  -- reachable[i]: the text from open + 1 to i - 1 is valid quoted text.
  local reachable = { [open + 1] = true }
  local closings = {}
  for position = open + 1, #text do
    if reachable[position] then
      local char = text:sub(position, position)
      if char == quote then
        table.insert(closings, position)
      else
        reachable[position + 1] = true
        if char == '\\' and text:sub(position + 1, position + 1) == quote then
          reachable[position + 2] = true
        end
      end
    end
  end

  for index_of_closing = #closings, 1, -1 do
    local closing = closings[index_of_closing]
    local stop = match_tail(text, closing + 1)
    if stop then
      return text:sub(open, closing), stop
    end
  end
  return nil
end

-- The value of a line after its separator, and where the match stops.
---@param text string
---@param index integer
---@return string value, integer stop
local function match_value(text, index)
  for _, quote in ipairs(QUOTES) do
    local value, stop = match_quoted(text, index, quote)
    if value then
      return value, assert(stop)
    end
  end

  -- An unquoted value runs to a hash or to the end of the line.
  local unquoted = text:match('^[^#\n]+', index)
  if unquoted then
    local stop = match_tail(text, index + #unquoted)
    return unquoted, assert(stop)
  end
  return '', match_tail(text, index) or index
end

-- Reads one assignment that starts at the start of a line: an optional
-- export, a name, = or : and a value. The tries are in the order of the
-- regex of dotenv: with the export word first, then with it as the name.
---@param text string
---@param start integer
---@return string? name, string? value, integer? stop
local function match_assignment(text, start)
  local first = skip_whitespace(text, start)
  local candidates = {}
  if text:sub(first, first + #EXPORT_WORD - 1) == EXPORT_WORD then
    local after = first + #EXPORT_WORD
    if text:sub(after, after):match(WHITESPACE) then
      table.insert(candidates, skip_whitespace(text, after))
    end
  end
  table.insert(candidates, first)

  for _, name_start in ipairs(candidates) do
    local name_stop = text:match('^' .. KEY_CHAR .. '+()', name_start)
    if name_stop then
      local name = text:sub(name_start, name_stop - 1)
      local separator = skip_whitespace(text, name_stop)
      local char = text:sub(separator, separator)
      if char == '=' then
        local value, stop = match_value(text, separator + 1)
        return name, value, stop
      end
      if char == ':' and text:sub(separator + 1, separator + 1):match(WHITESPACE) then
        -- The pattern takes one white space char after the colon at least.
        local value, stop = match_value(text, separator + 2)
        return name, value, stop
      end
    end
  end
  return nil
end

-- Removes the quotes of a value, and expands \n and \r in a double quoted one.
---@param raw string
---@return string
local function unquote(raw)
  local value = vim.trim(raw)
  local first = value:sub(1, 1)
  local is_quoted = #value >= 2 and vim.tbl_contains(QUOTES, first) and value:sub(-1) == first
  if is_quoted then
    value = value:sub(2, -2)
  end
  if first == DOUBLE_QUOTE then
    value = value:gsub('\\n', NEWLINE):gsub('\\r', '\r')
  end
  return value
end

-- The same result as dotenv.parse(): the last assignment of a name wins, and
-- a line that is no assignment is skipped.
---@param source string
---@return table<string, string>
function M.parse(source)
  local text = normalize_breaks(source)
  local env = {}
  local position = 1
  while position <= #text do
    local is_line_start = position == 1 or text:sub(position - 1, position - 1) == NEWLINE
    if not is_line_start then
      position = line_end(text, position) + 1
    else
      local name, value, stop = match_assignment(text, position)
      if name and value and stop then
        env[name] = unquote(value)
        position = stop
      else
        position = line_end(text, position) + 1
      end
    end
  end
  return env
end

-- A file that does not exist adds nothing, as in VS Code. Any other
-- failure to read it must stop the launch.
---@param path string
---@return table<string, string>? env, boolean? failed
function M.read_file(path)
  if not vim.uv.fs_stat(path) then
    return {}
  end

  local ok, lines = pcall(vim.fn.readfile, path, 'b')
  if not ok then
    return nil, true
  end
  local text = table.concat(lines, NEWLINE)
  if vim.startswith(text, BYTE_ORDER_MARK) then
    text = text:sub(#BYTE_ORDER_MARK + 1)
  end
  return M.parse(text)
end

-- The parser of the Python debugger of VS Code follows parseEnvFile of
-- microsoft/vscode-python-debugger, src/extension/common/variables/
-- environment.ts. It does not follow dotenv, so it is a second parser.
-- Counts the backslashes before index: a quote is escaped by an odd number.
---@param text string
---@param index integer
---@return integer
local function backslashes_before(text, index)
  local count = 0
  while index - count - 1 >= 1 and text:sub(index - count - 1, index - count - 1) == '\\' do
    count = count + 1
  end
  return count
end

-- parseEnvLine of VS Code: NAME=value, one pair of quotes removed, and \n
-- in a quoted value is a new line. A line with another form gives no name.
---@param line string
---@return string? name, string? value
local function parse_python_line(line)
  local name, rest = line:match('^%s*(_*[A-Za-z][%w_]*)%s*=(.*)$')
  if not name then
    return nil
  end

  local value = vim.trim(rest)
  local first = value:sub(1, 1)
  local is_quoted = #value >= 2 and (first == SINGLE_QUOTE or first == DOUBLE_QUOTE)
  if is_quoted and value:sub(-1) == first then
    value = value:sub(2, -2):gsub(vim.pesc(ESCAPED_NEWLINE), NEWLINE)
  end
  return name, value
end

-- Reads the ${...} that starts at open, in the form of the pattern of VS Code.
---@param value string
---@param open integer index of the $
---@return string? name, integer? close, boolean is_invalid close is the index of the }
local function read_substitution(value, open)
  local body = open + #SUBSTITUTION_OPEN
  local name, after = value:match('^([A-Za-z][%w_]*)()', body)
  after = after or body

  local char = value:sub(after, after)
  if char == SUBSTITUTION_CLOSE then
    return name, after, name == nil
  end

  -- Text after the name, as in ${NAME:-x}, is a form that VS Code rejects.
  local is_word = char:match('[%w_]') ~= nil
  local has_close = value:find(SUBSTITUTION_CLOSE, after, true) ~= nil
  return nil, nil, char ~= '' and not is_word and has_close
end

-- substituteEnvVars of VS Code: ${NAME} takes the value from the file above
-- it, else from the environment of Neovim, else it is empty. Any other form
-- of ${...} leaves the whole value as it is. \${NAME} is not replaced.
---@param value string
---@param file_env table<string, string>
---@return string
local function substitute_variables(value, file_env)
  local environment = vim.fn.environ()
  local pieces = {}
  local position = 1
  while true do
    local open = value:find(SUBSTITUTION_OPEN, position, true)
    if not open then
      break
    end

    local is_escaped = open > 1 and value:sub(open - 1, open - 1) == '\\'
    local name, close, is_invalid = nil, nil, false
    if not is_escaped then
      name, close, is_invalid = read_substitution(value, open)
    end
    if is_invalid then
      return (value:gsub(vim.pesc(ESCAPED_DOLLAR), '$'))
    end

    if name and close then
      local known = file_env[name]
      if known == nil or known == '' then
        known = environment[name]
      end
      table.insert(pieces, value:sub(position, open - 1))
      table.insert(pieces, known or '')
      position = close + #SUBSTITUTION_CLOSE
    else
      table.insert(pieces, value:sub(position, open + #SUBSTITUTION_OPEN - 1))
      position = open + #SUBSTITUTION_OPEN
    end
  end
  table.insert(pieces, value:sub(position))
  return (table.concat(pieces):gsub(vim.pesc(ESCAPED_DOLLAR), '$'))
end

-- parseEnvFile of VS Code. A quoted value may run over many lines, a quote
-- counts only after the first =, and the file is read in order so that
-- ${NAME} sees the names above it.
---@param content string
---@return table<string, string>
function M.parse_vscode(content)
  local env = {}
  local line = ''
  local quote = nil
  local after_equals = false

  local function finish_line()
    local name, value = parse_python_line(line)
    if name and value then
      env[name] = substitute_variables(value, env)
    end
    line = ''
    after_equals = false
  end

  for index = 1, #content do
    local char = content:sub(index, index)
    local is_quote = after_equals and (char == DOUBLE_QUOTE or char == SINGLE_QUOTE)
    if char == '=' and not quote then
      after_equals = true
      line = line .. char
    elseif is_quote then
      if backslashes_before(content, index) % 2 == 0 then
        if not quote then
          quote = char
        elseif char == quote then
          quote = nil
        end
      end
      line = line .. char
    elseif char == NEWLINE and not quote then
      finish_line()
    else
      line = line .. char
    end
  end
  if vim.trim(line) ~= '' then
    finish_line()
  end
  return env
end

-- A missing file, or one that cannot be read, adds nothing: VS Code only
-- logs it.
---@param path string
---@return table<string, string>
function M.read_vscode_file(path)
  if path == '' or not vim.uv.fs_stat(path) then
    return {}
  end

  local ok, lines = pcall(vim.fn.readfile, path, 'b')
  if not ok then
    return {}
  end
  local text = table.concat(lines, NEWLINE)
  if vim.startswith(text, BYTE_ORDER_MARK) then
    text = text:sub(#BYTE_ORDER_MARK + 1)
  end
  return M.parse_vscode(text)
end

return M

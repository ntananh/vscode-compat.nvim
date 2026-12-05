-- Reads the JSON files of .vscode as VS Code reads them: with comments
-- and trailing commas, and only after the user trusts the file (:trust),
-- because a task or a launch config can run commands.
local M = {}

local VSCODE_DIR = '.vscode'

-- vim.json.decode gives {} an empty_dict metatable, so it is not a list.
local function is_object(value)
  return type(value) == 'table' and not vim.islist(value)
end

-- VS Code treats a null field as a missing one. vim.json.decode gives
-- vim.NIL for null, which is not nil.
---@param object table
---@return table object the same object, with no null field
local function drop_nulls(object)
  for key, value in pairs(object) do
    if value == vim.NIL then
      object[key] = nil
    end
  end
  return object
end

-- The text of a file that the user trusts. The caller checks that the file
-- exists: vim.secure.read gives nil for a missing file and for a denied one.
---@param path string
---@return string? text, string? err
local function read_trusted(path)
  local text = vim.secure.read(path)
  if not text then
    return nil, path .. ': not trusted. Open it and run :trust to allow it'
  end
  -- The caller checks that path is a file, so the text is a string and not true.
  return text --[[@as string]]
end

-- The index after the comment that starts at index, or nil when no comment
-- starts there.
---@param text string
---@param index integer
---@return integer?
local function comment_end(text, index)
  local start = text:sub(index, index + 1)
  if start == '//' then
    local line_end = text:find('\n', index, true)
    return line_end and line_end + 1 or #text + 1
  end
  if start == '/*' then
    local block_end = text:find('*/', index + 2, true)
    return block_end and block_end + 2 or #text + 1
  end
  return nil
end

-- VS Code reads its JSON files with trailing commas allowed, and
-- vim.json.decode does not. A comma in a string or a comment stays.
---@param text string
---@return string
local function strip_trailing_commas(text)
  local parts = {}
  local index = 1
  while index <= #text do
    local char = text:sub(index, index)
    local after_comment = comment_end(text, index)
    if after_comment then
      table.insert(parts, text:sub(index, after_comment - 1))
      index = after_comment
    elseif char == '"' then
      local string_end = index + 1
      while string_end <= #text and text:sub(string_end, string_end) ~= '"' do
        -- A backslash escapes the next char, also a quote.
        string_end = string_end + (text:sub(string_end, string_end) == '\\' and 2 or 1)
      end
      table.insert(parts, text:sub(index, string_end))
      index = string_end + 1
    else
      if char == ',' then
        local next_index = index + 1
        while next_index <= #text do
          local skipped = comment_end(text, next_index)
          if skipped then
            next_index = skipped
          elseif text:sub(next_index, next_index):match('%s') then
            next_index = next_index + 1
          else
            break
          end
        end
        local closer = text:sub(next_index, next_index)
        if closer == ']' or closer == '}' then
          char = ''
        end
      end
      table.insert(parts, char)
      index = index + 1
    end
  end
  return table.concat(parts)
end

---@param root string
---@param name string file in .vscode
---@return table? data nil when the file does not exist
---@return string? err
local function read_json(root, name)
  local path = vim.fs.joinpath(root, VSCODE_DIR, name)
  -- A missing file is no settings. A denied one must stop the task.
  if not vim.uv.fs_stat(path) then
    return nil
  end
  local text, err = read_trusted(path)
  if not text then
    return nil, err
  end

  local ok, data = pcall(vim.json.decode, strip_trailing_commas(text), { skip_comments = true })
  if not ok then
    return nil, ('%s: not valid JSON: %s'):format(path, data)
  end
  if not is_object(data) then
    return nil, path .. ': the file must hold a JSON object'
  end
  return drop_nulls(data)
end

M.VSCODE_DIR = VSCODE_DIR
M.is_object = is_object
M.drop_nulls = drop_nulls
M.read_json = read_json

return M

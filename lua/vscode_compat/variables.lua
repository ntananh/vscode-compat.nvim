-- Expands the variables of VS Code, such as ${workspaceFolder} and
-- ${env:NAME}, in a field of tasks.json, and asks the inputs that
-- ${input:ID} names.
local loader = require('vscode_compat.loader')

local M = {}

local is_object = loader.is_object
local drop_nulls = loader.drop_nulls

-- The name of the variable that an inputs entry of the file answers.
local INPUT_NAME = 'input'

-- Variables that VS Code knows but that need the editor: the open file,
-- the settings, an input prompt or a command of an extension. From
-- evaluateSingleVariable in variableResolver.ts, and defaultBuildTask of
-- the variables reference.
local EDITOR_VARIABLES = {
  config = true,
  command = true,
  input = true,
  extensionInstallFolder = true,
  lineNumber = true,
  columnNumber = true,
  selectedText = true,
  file = true,
  fileWorkspaceFolder = true,
  fileWorkspaceFolderBasename = true,
  relativeFile = true,
  relativeFileDirname = true,
  fileDirname = true,
  fileExtname = true,
  fileBasename = true,
  fileBasenameNoExtension = true,
  fileDirnameBasename = true,
  execPath = true,
  execInstallFolder = true,
  defaultBuildTask = true,
}

-- Variables that VS Code knows and that have a meaning outside the
-- editor. workspaceRoot and workspaceRootFolderName are the old names.
---@type table<string, fun(root: string): string?>
local LOCAL_VARIABLES = {
  workspaceFolder = function(root)
    return root
  end,
  workspaceRoot = function(root)
    return root
  end,
  workspaceFolderBasename = vim.fs.basename,
  workspaceRootFolderName = vim.fs.basename,
  userHome = function()
    return vim.uv.os_homedir()
  end,
  pathSeparator = function()
    return '/'
  end,
  ['/'] = function()
    return '/'
  end,
  -- The folder where the caller started, which can be under the root.
  cwd = function()
    return vim.uv.cwd()
  end,
}

-- What the window of the caller shows. file is the full path of the file in
-- the window, line the number of the line of the cursor, from 1, and column
-- the column of the cursor, from 1, in UTF-16 units.
---@class vscode_variables.Editor
---@field file string?
---@field line integer?
---@field column integer?

-- A function of an editor variable gives its value, or nil and the reason
-- why the window cannot give it.
---@alias vscode_variables.EditorResolver fun(): string?, string?

local NEEDS_FILE = 'needs a file in the window'
local NEEDS_LINE = 'needs a line in the window'
local NEEDS_COLUMN = 'needs a column in the window'
local NEEDS_FILE_IN_ROOT = 'needs a file in the project folder'

-- The extension of a name as Node path.extname gives it: from the last dot,
-- and none when the only dot starts the name.
---@param name string
---@return string
local function extname(name)
  return name:match('^.+(%.[^.]*)$') or ''
end

-- The path of file from root, as Node path.relative gives it: with ".."
-- for each folder of root that file is not under.
---@param root string
---@param file string
---@return string
local function relative_path(root, file)
  local from = vim.split(vim.fs.normalize(root), '/', { plain = true, trimempty = true })
  local to = vim.split(vim.fs.normalize(file), '/', { plain = true, trimempty = true })
  local shared = 0
  while shared < #from and shared < #to and from[shared + 1] == to[shared + 1] do
    shared = shared + 1
  end
  local parts = {}
  for _ = shared + 1, #from do
    table.insert(parts, '..')
  end
  for index = shared + 1, #to do
    table.insert(parts, to[index])
  end
  return table.concat(parts, '/')
end

-- The editor variables that VS Code gives from the file, the line and the
-- column of the window. They follow variableResolver.ts at commit
-- 5bc31cff8e0bec216d466c21e2f2aad389cdde17 of microsoft/vscode:
-- https://github.com/microsoft/vscode/blob/5bc31cff8e0bec216d466c21e2f2aad389cdde17/src/vs/workbench/services/configurationResolver/common/variableResolver.ts
-- The cases start at line 238. fileWorkspaceFolderBasename (line 268) is the
-- basename of the folder of the file, so it needs a file in root. The other
-- editor variables, such as ${selectedText}, are not here, so they stay
-- unsupported.
---@param root string
---@param editor vscode_variables.Editor
---@return table<string, vscode_variables.EditorResolver>
local function editor_resolvers(root, editor)
  local file = editor.file
  ---@param compute fun(file: string): string?, string?
  ---@return vscode_variables.EditorResolver
  local function of_file(compute)
    return function()
      if not file then
        return nil, NEEDS_FILE
      end
      return compute(file)
    end
  end

  -- The workspace folder of the file. VS Code throws when the file is in no
  -- workspace folder (getFolderPathForFile, line 137). Here root is the only
  -- folder, so a file outside it has none.
  ---@param compute fun(folder: string): string
  ---@return vscode_variables.EditorResolver
  local function of_folder(compute)
    return of_file(function(path)
      if not vim.fs.relpath(root, path) then
        return nil, NEEDS_FILE_IN_ROOT
      end
      return compute(root)
    end)
  end

  return {
    file = of_file(function(path)
      return path
    end),
    fileBasename = of_file(vim.fs.basename),
    fileBasenameNoExtension = of_file(function(path)
      local basename = vim.fs.basename(path)
      return basename:sub(1, #basename - #extname(basename))
    end),
    fileDirname = of_file(vim.fs.dirname),
    fileDirnameBasename = of_file(function(path)
      return vim.fs.basename(vim.fs.dirname(path))
    end),
    fileExtname = of_file(function(path)
      return extname(vim.fs.basename(path))
    end),
    relativeFile = of_file(function(path)
      return relative_path(root, path)
    end),
    relativeFileDirname = of_file(function(path)
      local relative = relative_path(root, vim.fs.dirname(path))
      return relative == '' and '.' or relative
    end),
    fileWorkspaceFolder = of_folder(function(folder)
      return folder
    end),
    fileWorkspaceFolderBasename = of_folder(vim.fs.basename),
    lineNumber = function()
      if not editor.line then
        return nil, NEEDS_LINE
      end
      return tostring(editor.line)
    end,
    columnNumber = function()
      if not editor.column then
        return nil, NEEDS_COLUMN
      end
      return tostring(editor.column)
    end,
  }
end

-- The column of the cursor as VS Code counts it: positionColumn of the
-- selection, from 1, in UTF-16 units (getColumnNumber, line 126 of
-- browser/baseConfigurationResolverService.ts at the commit above). The
-- cursor of nvim is a byte index from 0, so a char of more than one byte
-- before it counts once.
---@return integer
local function cursor_column()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local line = vim.api.nvim_get_current_line()
  return vim.str_utfindex(line, 'utf-16', cursor[2], false) + 1
end

---The editor of the current window for ${file}, ${lineNumber} and
---${columnNumber}. With bufnr, the file of that buffer, and the line and the
---column only when the current window shows it. A buffer that is not a file,
---such as a terminal, gives no file.
---@param bufnr integer? the buffer of the file, default the current buffer
---@return vscode_variables.Editor
local function current_editor(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local name = vim.api.nvim_buf_get_name(bufnr)
  if vim.bo[bufnr].buftype ~= '' or name == '' then
    return {}
  end
  local editor = { file = vim.fn.fnamemodify(name, ':p') }
  if vim.api.nvim_get_current_buf() == bufnr then
    editor.line = vim.api.nvim_win_get_cursor(0)[1]
    editor.column = cursor_column()
  end
  return editor
end

-- As VS Code, the text after the first colon is the argument, as in
-- ${env:NAME}, and a name that VS Code does not know, such as ${HOME} or
-- ${PORT:-8080}, stays for the shell. A known variable that needs the
-- editor stops the task, and so does an argument that names a folder of a
-- multi-root workspace. A variable of resolvers, with no argument, is
-- resolved instead of stopped. ${input:ID} is the value that answers has for
-- ID, and stops the task when it has none.
---@param root string
---@param text string
---@param field string name in the message
---@param resolvers table<string, vscode_variables.EditorResolver>
---@param answers table<string, string>? value of each input id
---@return string? expanded, string? err
local function expand_with(root, text, field, resolvers, answers)
  local failure = nil
  local expanded = text:gsub('%${([^}]*)}', function(inner)
    local name, argument = inner:match('^([^:]*):(.*)$')
    name = name or inner
    if name == 'env' then
      if argument and argument ~= '' then
        -- VS Code gives an empty string for a name that is not set.
        return vim.env[argument] or ''
      end
    elseif LOCAL_VARIABLES[name] then
      if not argument then
        return LOCAL_VARIABLES[name](root)
      end
    elseif name == INPUT_NAME and answers and answers[argument or ''] ~= nil then
      return answers[argument]
    elseif resolvers[name] and not argument then
      local value, reason = resolvers[name]()
      if value then
        return value
      end
      failure = failure or ('%s: variable ${%s} %s'):format(field, inner, reason)
      return nil
    elseif not EDITOR_VARIABLES[name] then
      return nil
    end
    failure = failure or ('%s: variable ${%s} is not supported'):format(field, inner)
    return nil
  end)
  if failure then
    return nil, failure
  end
  return expanded
end

---@param root string
---@param text string
---@param field string name in the message
---@param answers table<string, string>? value of each input id
---@return string? expanded, string? err
local function expand(root, text, field, answers)
  return expand_with(root, text, field, {}, answers)
end

-- As expand, and the variables of the file, the line and the column of the
-- window are expanded too. A caller with no window passes an empty editor.
---@param root string
---@param text string
---@param field string name in the message
---@param editor vscode_variables.Editor
---@param answers table<string, string>? value of each input id
---@return string? expanded, string? err
local function expand_in_editor(root, text, field, editor, answers)
  return expand_with(root, text, field, editor_resolvers(root, editor), answers)
end

-- The ids in ${input:ID} of text, in order, once each.
---@param text string
---@return string[]
local function input_ids(text)
  local ids = {}
  for id in text:gmatch('%${' .. INPUT_NAME .. ':([^}]+)}') do
    if not vim.tbl_contains(ids, id) then
      table.insert(ids, id)
    end
  end
  return ids
end

-- Names in ${env:NAME} of text that are not set, once each. expand gives an
-- empty string for them, as VS Code does, so a typo in a name runs.
---@param text string
---@return string[]
local function unset_env_names(text)
  local names = {}
  for name in text:gmatch('%${env:([^}]+)}') do
    if vim.env[name] == nil and not vim.tbl_contains(names, name) then
      table.insert(names, name)
    end
  end
  return names
end

-- The inputs of tasks.json and launch.json: the entries of the inputs list
-- that ${input:ID} names, and the prompts that give their values. As in VS
-- Code (baseConfigurationResolverService.ts, showUserInput), the file of the
-- task or of the debug config gives the inputs, an id is asked once, and a
-- cancel stops the run. A command input needs an extension, so it is an
-- error here.

local INPUT_TYPE = {
  PROMPT_STRING = 'promptString',
  PICK_STRING = 'pickString',
  COMMAND = 'command',
}

-- The error that ask_inputs gives when the user cancels a prompt. The caller can
-- compare with it to stay quiet, as a cancel is not a fault.
local INPUT_CANCELLED = 'input cancelled'

---@class vscode_inputs.Option
---@field label string
---@field value string

---@class vscode_inputs.Definition
---@field id string
---@field type string an INPUT_TYPE
---@field description string?
---@field default string?
---@field password boolean? promptString: hide what the user types
---@field options vscode_inputs.Option[]? pickString
---@field command string? command

---@param value any
---@param name string
---@return string? err
local function optional_string(value, name)
  if value ~= nil and type(value) ~= 'string' then
    return name .. ' must be a string'
  end
  return nil
end

-- An option of pickString is a string, or an object with a label and a
-- value, both strings.
---@param option any
---@param position integer
---@return vscode_inputs.Option? normalized, string? err
local function normalize_option(option, position)
  if type(option) == 'string' then
    return { label = option, value = option }
  end
  if is_object(option) and type(option.label) == 'string' and type(option.value) == 'string' then
    return { label = option.label, value = option.value }
  end
  return nil,
    ('options[%d] must be a string or an object with a string label and a string value'):format(
      position
    )
end

---@param entry table
---@return vscode_inputs.Definition? definition, string? err
local function parse_entry(entry)
  if not is_object(entry) then
    return nil, 'must be an object'
  end
  drop_nulls(entry)
  if type(entry.id) ~= 'string' or entry.id == '' then
    return nil, 'id must be a non-empty string'
  end
  local err = optional_string(entry.description, 'description')
  if err then
    return nil, err
  end
  local definition = { id = entry.id, type = entry.type, description = entry.description }

  if entry.type == INPUT_TYPE.PROMPT_STRING then
    if entry.password ~= nil and type(entry.password) ~= 'boolean' then
      return nil, 'password must be true or false'
    end
    err = optional_string(entry.default, 'default')
    if err then
      return nil, err
    end
    definition.default = entry.default
    definition.password = entry.password
  elseif entry.type == INPUT_TYPE.PICK_STRING then
    if not vim.islist(entry.options) then
      return nil, 'options must be a list'
    end
    err = optional_string(entry.default, 'default')
    if err then
      return nil, err
    end
    definition.default = entry.default
    definition.options = {}
    for position, option in ipairs(entry.options) do
      local normalized
      normalized, err = normalize_option(option, position)
      if not normalized then
        return nil, err
      end
      table.insert(definition.options, normalized)
    end
  elseif entry.type == INPUT_TYPE.COMMAND then
    definition.command = type(entry.command) == 'string' and entry.command or nil
  else
    return nil,
      ("type must be '%s', '%s' or '%s'"):format(
        INPUT_TYPE.PROMPT_STRING,
        INPUT_TYPE.PICK_STRING,
        INPUT_TYPE.COMMAND
      )
  end
  return definition
end

---Checks the inputs list of a file and gives its entries by id. A missing
---list is no inputs. When two entries have the same id the last one counts,
---as in VS Code. A command input is valid here, as it is valid in the file,
---and ask_inputs refuses it.
---@param list any the inputs field
---@param path string file name in the message
---@return table<string, vscode_inputs.Definition>? definitions, string? err
local function parse_inputs(list, path)
  if list == nil then
    return {}
  end
  if not vim.islist(list) then
    return nil, path .. ': inputs must be a list'
  end
  local definitions = {}
  for position, entry in ipairs(list) do
    local definition, err = parse_entry(entry)
    if not definition then
      return nil, ('%s: inputs[%d]: %s'):format(path, position, err)
    end
    definitions[definition.id] = definition
  end
  return definitions
end

---Why a run cannot use the input with id, or nil when it can.
---@param definitions table<string, vscode_inputs.Definition>
---@param id string
---@return string? reason
local function input_unusable_reason(definitions, id)
  local definition = definitions[id]
  if not definition then
    return ('input %s is not defined in inputs'):format(id)
  end
  if definition.type == INPUT_TYPE.COMMAND then
    return ('input %s is of type command, which is not supported'):format(id)
  end
  return nil
end

-- The prompt text: the description, else the id.
---@param definition vscode_inputs.Definition
---@return string
local function prompt_text(definition)
  return definition.description or definition.id
end

-- The options with the default first, as VS Code shows it.
---@param definition vscode_inputs.Definition
---@return vscode_inputs.Option[]
local function ordered_options(definition)
  local options = {}
  for _, option in ipairs(definition.options) do
    if option.value == definition.default then
      table.insert(options, 1, option)
    else
      table.insert(options, option)
    end
  end
  return options
end

-- vim.fn.inputsecret gives an empty string for a cancel, so a password
-- cannot be cancelled. An empty answer gets the default, as the default
-- of VS Code is for a user who enters nothing.
---@param definition vscode_inputs.Definition
---@param on_value fun(value: string?)
local function prompt_secret(definition, on_value)
  local text = vim.fn.inputsecret(prompt_text(definition) .. ': ')
  if text == '' and definition.default then
    text = definition.default
  end
  on_value(text)
end

---@param definition vscode_inputs.Definition
---@param on_value fun(value: string?) nil when the user cancels
local function prompt(definition, on_value)
  if definition.type == INPUT_TYPE.PICK_STRING then
    vim.ui.select(ordered_options(definition), {
      prompt = prompt_text(definition),
      format_item = function(option)
        return option.label
      end,
    }, function(option)
      on_value(option and option.value)
    end)
  elseif definition.password then
    prompt_secret(definition, on_value)
  else
    vim.ui.input({ prompt = prompt_text(definition), default = definition.default }, on_value)
  end
end

---Asks the user for each id, once and in order, and calls done with the
---values by id. The prompts are async, so done can run later. When an id is
---not defined, is a command input, or the user cancels, done gets nil and
---the reason. No prompt shows when one id cannot be used.
---@param definitions table<string, vscode_inputs.Definition>
---@param ids string[]
---@param done fun(answers: table<string, string>?, err: string?)
local function ask_inputs(definitions, ids, done)
  local unique = {}
  for _, id in ipairs(ids) do
    local reason = input_unusable_reason(definitions, id)
    if reason then
      return done(nil, reason)
    end
    if not vim.tbl_contains(unique, id) then
      table.insert(unique, id)
    end
  end

  local answers = {}
  local function ask_from(position)
    local id = unique[position]
    if not id then
      return done(answers)
    end
    prompt(definitions[id], function(value)
      if value == nil then
        return done(nil, INPUT_CANCELLED)
      end
      answers[id] = value
      ask_from(position + 1)
    end)
  end
  ask_from(1)
end

M.INPUT_CANCELLED = INPUT_CANCELLED
M.parse_inputs = parse_inputs
M.input_unusable_reason = input_unusable_reason
M.ask_inputs = ask_inputs
M.expand = expand
M.expand_in_editor = expand_in_editor
M.current_editor = current_editor
M.input_ids = input_ids
M.unset_env_names = unset_env_names

return M

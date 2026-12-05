-- Reads the configurations of .vscode/launch.json into the form that VS Code
-- keeps after it loads the file, with the block of this OS applied and the
-- variables expanded. A configuration that cannot run keeps the reason in its
-- err field, so the others stay usable.
local loader = require('config.vscode.loader')
local platform = require('config.vscode.platform')
local regex = require('config.vscode.regex')
local variables = require('config.vscode.variables')
local workspace = require('config.vscode.workspace')

local M = {}

local is_object = loader.is_object
local drop_nulls = loader.drop_nulls

local LAUNCH_FILE = workspace.LAUNCH_FILE

local REQUEST = {
  LAUNCH = 'launch',
  ATTACH = 'attach',
}

-- The tasks that VS Code runs around a debug session. They are task labels
-- of tasks.json, so they leave the config that goes to the adapter.
local PRE_LAUNCH_TASK = 'preLaunchTask'
local POST_DEBUG_TASK = 'postDebugTask'

-- An entry has one of three forms. With err, the configuration cannot run.
-- With input_ids and no config, it has ${input:ID} that read was not given
-- answers for: it is not an error, so the picker lists it, and read gives
-- it a config when it gets the answers. Else it has its config.
---@class vscode_launch.LaunchConfig
---@field name string
---@field err string? why the configuration cannot run
---@field err_property string? the property of err, when one property has the problem
---@field input_ids string[]? ids of the unanswered inputs, in file order
---@field type string? with input_ids, the type before expansion, for the adapter check
---@field request string? with input_ids, the request before expansion
---@field config table? the configuration for the adapter, with no task field
---@field pre_launch_task string?
---@field post_debug_task string?

---@class vscode_launch.LaunchFile
---@field configurations vscode_launch.LaunchConfig[] in file order
---@field compounds table[] as written in the file
---@field inputs table<string, vscode_inputs.Definition>? nil when inputs_err
---@field inputs_err string? why the inputs list is wrong

-- The keys of value in an order that does not change: the list order, else
-- the sorted names. The order of pairs is not fixed, and the order of the
-- prompts must be.
---@param value table
---@return (string|integer)[]
local function ordered_keys(value)
  local keys = vim.tbl_keys(value)
  if not vim.islist(value) then
    table.sort(keys)
  end
  return keys
end

-- The ids of ${input:ID} in the strings of value, once each. A key has none.
---@param value table
---@param ids string[]
---@return string[] ids
local function collect_input_ids(value, ids)
  for _, key in ipairs(ordered_keys(value)) do
    local item = value[key]
    if type(item) == 'string' then
      for _, id in ipairs(variables.input_ids(item)) do
        if not vim.tbl_contains(ids, id) then
          table.insert(ids, id)
        end
      end
    elseif type(item) == 'table' then
      collect_input_ids(item, ids)
    end
  end
  return ids
end

-- Expands each string of value, in place. A key is not expanded.
---@param root string
---@param value table
---@param field string dotted path of value, in the message
---@param editor vscode_variables.Editor
---@param answers table<string, string>? value of each input id
---@return string? err
local function expand_table(root, value, field, editor, answers)
  local is_list = vim.islist(value)
  for key, item in pairs(value) do
    local item_field = is_list and ('%s[%d]'):format(field, key) or ('%s.%s'):format(field, key)
    if type(item) == 'string' then
      local expanded, err = variables.expand_in_editor(root, item, item_field, editor, answers)
      if not expanded then
        return err
      end
      value[key] = expanded
    elseif type(item) == 'table' then
      local err = expand_table(root, item, item_field, editor, answers)
      if err then
        return err
      end
    end
  end
  return nil
end

-- Takes a task label out of config.
---@param config table
---@param key string
---@return string? label, string? err
local function take_task(config, key)
  local label = config[key]
  config[key] = nil
  if label ~= nil and type(label) ~= 'string' then
    return nil, key .. ' must be a string'
  end
  return label
end

-- A port that expands to an empty string, such as an unset ${env:NAME},
-- cannot connect. VS Code passes it on and the adapter fails late with an
-- unclear error, so the start stops here with the field. Only an empty
-- value is checked: an adapter can accept a port as a string.
---@param config table expanded config
---@return string? err, string? property
local function empty_port_error(config)
  local ports = {
    { field = 'port', value = config.port },
    { field = 'connect.port', value = type(config.connect) == 'table' and config.connect.port },
  }
  for _, port in ipairs(ports) do
    if port.value == '' then
      return port.field .. ' is empty, so the debugger has no port', port.field
    end
  end
  return nil
end

-- The config of an entry of configurations, ready for the adapter.
---@param root string
---@param entry table
---@param field string path of the entry, in the message
---@param editor vscode_variables.Editor
---@param answers table<string, string>?
---@return vscode_launch.LaunchConfig? launch_config, string? err, string? property of err, when one property has the problem
local function build_config(root, entry, field, editor, answers)
  local config, err, block_key = platform.apply_block(entry)
  if not config then
    return nil, err, block_key
  end
  for _, key in ipairs({ 'type', 'request' }) do
    if type(config[key]) ~= 'string' then
      return nil, key .. ' must be a string', key
    end
  end
  if config.request ~= REQUEST.LAUNCH and config.request ~= REQUEST.ATTACH then
    return nil, ("request must be '%s' or '%s'"):format(REQUEST.LAUNCH, REQUEST.ATTACH), 'request'
  end

  local input_ids = collect_input_ids(config, {})
  if #input_ids > 0 and not answers then
    return {
      name = config.name,
      input_ids = input_ids,
      type = config.type,
      request = config.request,
    }
  end

  err = expand_table(root, config, field, editor, answers)
  if err then
    return nil, err
  end
  local port_property
  err, port_property = empty_port_error(config)
  if err then
    return nil, err, port_property
  end

  local launch_config = { name = config.name, config = config }
  launch_config.pre_launch_task, err = take_task(config, PRE_LAUNCH_TASK)
  if err then
    return nil, err, PRE_LAUNCH_TASK
  end
  launch_config.post_debug_task, err = take_task(config, POST_DEBUG_TASK)
  if err then
    return nil, err, POST_DEBUG_TASK
  end
  return launch_config
end

---@param root string
---@param entry any
---@param index integer
---@param seen table<string, boolean> names of the entries before this one
---@param editor vscode_variables.Editor
---@param answers table<string, string>?
---@return vscode_launch.LaunchConfig
local function read_entry(root, entry, index, seen, editor, answers)
  local field = ('configurations[%d]'):format(index)
  if not is_object(entry) then
    return { name = field, err = ('launch %s: must be an object'):format(field) }
  end
  entry = drop_nulls(entry)

  local name = entry.name
  if type(name) ~= 'string' then
    return { name = field, err = ('launch %s: name must be a string'):format(field) }
  end
  if seen[name] then
    return { name = name, err = ('launch %s is in %s more than once'):format(name, LAUNCH_FILE) }
  end
  seen[name] = true

  local launch_config, err, property = build_config(root, entry, field, editor, answers)
  if not launch_config then
    return { name = name, err = ('launch %s: %s'):format(name, err), err_property = property }
  end
  return launch_config
end

---@param root string
---@param editor vscode_variables.Editor taken from the current window
---@param answers table<string, string>? value of each input id. With none, an entry
---  with ${input:ID} has input_ids and no config.
---@return vscode_launch.LaunchFile? launch_file nil when the file does not exist
---@return string? err
function M.read(root, editor, answers)
  local data, err = loader.read_json(root, LAUNCH_FILE)
  if not data then
    return nil, err
  end

  local path = vim.fs.joinpath(root, loader.VSCODE_DIR, LAUNCH_FILE)
  local configurations = data.configurations
  if configurations == nil then
    configurations = {}
  end
  if not vim.islist(configurations) then
    return nil, path .. ': configurations must be a list'
  end
  local compounds = data.compounds
  if compounds == nil then
    compounds = {}
  end
  if not vim.islist(compounds) then
    return nil, path .. ': compounds must be a list'
  end

  local launch_file = { configurations = {}, compounds = compounds }
  launch_file.inputs, launch_file.inputs_err = variables.parse_inputs(data.inputs, path)
  local seen = {}
  for index, entry in ipairs(configurations) do
    table.insert(launch_file.configurations, read_entry(root, entry, index, seen, editor, answers))
  end
  return launch_file
end

-- The messages of VS Code (debugService.ts) for a compound that cannot run.
M.COMPOUND_NO_CONFIGURATIONS =
  'Compound must have "configurations" attribute set in order to start multiple configurations.'
M.COMPOUND_NOT_FOUND = "Could not find launch configuration '%s' in the workspace."

-- The serverReadyAction of a launch.json config: when a line of the output
-- of the debug session matches a pattern, one action runs, once. The action
-- opens a URL, or starts a debug session. The rules are those of the
-- debug-server-ready extension of VS Code:
-- https://github.com/microsoft/vscode/blob/main/extensions/debug-server-ready/src/extension.ts
--
-- Limit: the extension also reads the integrated terminal. The output of a
-- program that runs with console integratedTerminal does not come as DAP
-- output events and nvim-dap has no hook for the data of its terminal
-- buffer, so such a program never triggers the action.
--
-- This part holds the pure rules. The watcher that runs the action is in
-- integration/dap_bridge.lua.

local ACTION = {
  OPEN_EXTERNALLY = 'openExternally',
  OPEN_INTEGRATED_BROWSER = 'openIntegratedBrowser',
  DEBUG_WITH_CHROME = 'debugWithChrome',
  DEBUG_WITH_EDGE = 'debugWithEdge',
  START_DEBUGGING = 'startDebugging',
}
local DEFAULT_ACTION = ACTION.OPEN_EXTERNALLY

-- The adapter type of each browser action, as js-debug names them.
---@type table<string, string>
local BROWSER_ADAPTER = {
  [ACTION.DEBUG_WITH_CHROME] = 'pwa-chrome',
  [ACTION.DEBUG_WITH_EDGE] = 'pwa-msedge',
}
-- Expanded by nvim-dap when it runs the config.
local DEFAULT_WEB_ROOT = '${workspaceFolder}'

-- The default of the extension code. The schema in package.json shows a
-- shorter one that has only a port. It matches "listening on port 3000" and
-- "Now listening on: https://localhost:5001".
local DEFAULT_PATTERN = 'listening on.* (https?://\\S+|[0-9]+)'
local PLACEHOLDER = '%s'
-- A capture of only digits is a port. Any other capture is a full URL.
local PORT_URI_FORMAT = 'http://localhost:%s'
local URL_URI_FORMAT = '%s'

-- The output categories that VS Code reads. The DAP default is console.
local DEFAULT_CATEGORY = 'console'
---@type table<string, boolean>
local WATCHED_CATEGORIES = { console = true, stderr = true, stdout = true }

-- regex.to_vim makes a case sensitive regex. VS Code builds the RegExp of
-- the pattern with the i flag, so the prefix changes to ignore case.
local STRICT_PREFIX = '\\v\\C'
local IGNORE_CASE_PREFIX = '\\v\\c'

local STRING_FIELDS = { 'pattern', 'uriFormat', 'webRoot', 'name' }

---@param pattern string? JS regex, the default when nil
---@return string? vim_regex, string? err
local function compile_server_pattern(pattern)
  local translated, err = regex.to_vim(pattern or DEFAULT_PATTERN)
  if not translated then
    return nil, err
  end
  if not vim.startswith(translated, STRICT_PREFIX) then
    return nil, 'regex.to_vim gave an unknown prefix: ' .. translated
  end
  return IGNORE_CASE_PREFIX .. translated:sub(#STRICT_PREFIX + 1)
end

---@param format string
---@return integer
local function count_server_placeholders(format)
  return #vim.split(format, PLACEHOLDER, { plain = true }) - 1
end

-- The constants that integration/dap_bridge.lua needs at run time.
M.SERVER_READY = {
  ACTION = ACTION,
  DEFAULT_ACTION = DEFAULT_ACTION,
  BROWSER_ADAPTER = BROWSER_ADAPTER,
  DEFAULT_WEB_ROOT = DEFAULT_WEB_ROOT,
  PLACEHOLDER = PLACEHOLDER,
  PORT_URI_FORMAT = PORT_URI_FORMAT,
  URL_URI_FORMAT = URL_URI_FORMAT,
  DEFAULT_CATEGORY = DEFAULT_CATEGORY,
  WATCHED_CATEGORIES = WATCHED_CATEGORIES,
}
M.compile_server_pattern = compile_server_pattern
M.count_server_placeholders = count_server_placeholders

---Checks the field of a config, with no side effect.
---@param action any the serverReadyAction value
---@return string? err why the field cannot run, nil when it can
function M.check_server_ready(action)
  if not loader.is_object(action) then
    return 'serverReadyAction must be an object'
  end
  for _, field in ipairs(STRING_FIELDS) do
    if action[field] ~= nil and type(action[field]) ~= 'string' then
      return ('serverReadyAction.%s must be a string'):format(field)
    end
  end
  if action.killOnServerStop ~= nil and type(action.killOnServerStop) ~= 'boolean' then
    return 'serverReadyAction.killOnServerStop must be a boolean'
  end

  local kind = action.action or DEFAULT_ACTION
  if kind == ACTION.OPEN_INTEGRATED_BROWSER then
    return 'serverReadyAction openIntegratedBrowser needs the browser of VS Code'
  end
  local known = vim.tbl_contains(vim.tbl_values(ACTION), kind)
  if not known then
    local names = vim.tbl_values(ACTION)
    table.sort(names)
    return ('serverReadyAction.action %s is unknown, use one of: %s'):format(
      vim.inspect(kind),
      table.concat(names, ', ')
    )
  end

  local _, err = compile_server_pattern(action.pattern)
  if err then
    return 'serverReadyAction.pattern: ' .. err
  end

  if kind == ACTION.START_DEBUGGING then
    if action.config ~= nil and not loader.is_object(action.config) then
      return 'serverReadyAction.config must be an object'
    end
    if action.config == nil and action.name == nil then
      return 'serverReadyAction startDebugging needs name or config'
    end
    local name = action.config and action.config.name or action.name
    if action.killOnServerStop and type(name) ~= 'string' then
      return 'serverReadyAction killOnServerStop needs the name of the config'
    end
  end
  return nil
end

return M

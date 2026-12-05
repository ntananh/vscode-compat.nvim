-- Maps a launch configuration of launch.json to the nvim-dap configuration
-- that runs it. VS Code finds the debugger by the type of the configuration,
-- and nvim-dap finds the adapter by the same field, so most types only need
-- a check that an adapter exists here.
local dotenv = require('config.vscode.dotenv')
local platform = require('config.vscode.platform')

local M = {}

-- The Python debugger of VS Code reads envFile in its extension, not in
-- debugpy. Source: microsoft/vscode-python-debugger, src/extension/
-- debugger/configuration/resolvers/launch.ts (cwd, line 82; envFile, line
-- 85) and helper.ts (getDebugEnvironmentVariables: the values of env win
-- over the file) and src/extension/common/variables/environment.ts
-- (parseEnvFile). dap-python (enrich_config) lets the file win over env, and
-- its parser does not follow the one of VS Code. So the file is merged here
-- and envFile is pointed at an empty file: dap-python still reads the file
-- of envFile, and a file with no names cannot change env.
local EMPTY_ENV_FILE = platform.is_windows() and 'NUL' or '/dev/null'
-- The value of the setting python.envFile in VS Code, as a path in the project.
local DEFAULT_ENV_FILE = '.env'
local LAUNCH_REQUEST = 'launch'

---@param config table copy that this function may change
---@param _label string
---@param root string the project folder
---@return string? err
local function python_launch(config, _label, root)
  if config.request ~= LAUNCH_REQUEST then
    return nil
  end

  if type(config.cwd) ~= 'string' then
    config.cwd = root
  end

  local path = config.envFile
  if type(path) ~= 'string' then
    path = vim.fs.joinpath(root, DEFAULT_ENV_FILE)
  end
  local env = type(config.env) == 'table' and config.env or {}
  local merged = vim.tbl_extend('force', dotenv.read_vscode_file(path), env)
  config.env = next(merged) == nil and vim.empty_dict() or merged
  config.envFile = EMPTY_ENV_FILE
  return nil
end

-- js-debug resolves ${workspaceFolder} in its own defaults (cwd, outFiles)
-- only when the config has __workspaceFolder, which the VS Code extension
-- sets. Without it a launch cwd becomes the home folder and the default
-- outFiles are dropped. The adapter reads envFile itself, and the values of
-- env win there too, as in VS Code.
---@param config table copy that this function may change
---@param _label string
---@param root string the project folder
---@return string? err
local function node_workspace(config, _label, root)
  if config.__workspaceFolder == nil then
    config.__workspaceFolder = root
  end
  return nil
end

---@class VscodeAdapterEntry
---@field adapter string the type of the nvim-dap adapter
---@field transform? fun(config: table, label: string, root: string): string?, string? changes the copy, gives an error and its property

-- The adapters are registered by plugins and by js/debug.lua. The names of
-- js/debug.lua (NODE_TYPE, CHROME_TYPE and VSCODE_TYPES) are copied here
-- because they are not exported, and tests/integration/vscode_adapters_spec.lua checks
-- that nvim-dap knows each name. A JS type goes unchanged: js/debug.lua
-- registers node and chrome with an enrich_config that renames them.
-- dap-python registers python, and debugpy as another name of it.
---@type table<string, VscodeAdapterEntry>
local REGISTRY = {
  java = { adapter = 'java', transform = require('config.vscode.adapters.java').resolve },
  python = { adapter = 'python', transform = python_launch },
  debugpy = { adapter = 'python', transform = python_launch },
  ['pwa-node'] = { adapter = 'pwa-node', transform = node_workspace },
  ['pwa-chrome'] = { adapter = 'pwa-chrome' },
  node = { adapter = 'node', transform = node_workspace },
  chrome = { adapter = 'chrome' },
}

-- The text of an adapter that nvim-dap does not know.
local NO_ADAPTER = 'type %s has no adapter registered in nvim-dap'

-- How to get an adapter that a plugin registers late, by adapter type. The
-- check stays an error: a start before that also fails.
local LATE_ADAPTER_HINT = {
  java = 'nvim-jdtls registers it when jdtls attaches to a Java file',
}

---Tells that nvim-dap has no adapter of adapter_type, and how to get one
---when a plugin registers it late. :VscodeValidate and the start of a
---config give the same text.
---@param adapter_type string the type of the nvim-dap adapter
---@return string
function M.no_adapter_message(adapter_type)
  local message = NO_ADAPTER:format(adapter_type)
  local hint = LATE_ADAPTER_HINT[adapter_type]
  if hint then
    return message .. '. ' .. hint
  end
  return message
end

---@param root string the project folder, for rules that need it
---@param config table a launch configuration, as launch.lua gives it
---@return table? dap_config the nvim-dap configuration, a copy of config
---@return string? err
---@return string? property of err, when one property has the problem
function M.resolve(root, config)
  local label = 'launch ' .. tostring(config.name)
  if type(config.type) ~= 'string' then
    return nil, label .. ': type is missing', 'type'
  end

  local entry = REGISTRY[config.type]
  if not entry then
    return nil, ('%s: type %s has no debug adapter here'):format(label, config.type), 'type'
  end

  local dap_config = vim.deepcopy(config)
  dap_config.type = entry.adapter
  if entry.transform then
    local err, property = entry.transform(dap_config, label, root)
    if err then
      return nil, err, property
    end
  end
  return dap_config
end

return M

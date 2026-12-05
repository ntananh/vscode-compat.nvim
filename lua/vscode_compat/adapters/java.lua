-- The envFile rules below follow the Java debugger of VS Code, so a launch
-- config runs here as it runs in VS Code. Read at commit
-- e6b7ad9c71c1e60cb4277265a0a569c0297a018a of microsoft/vscode-java-debug:
-- https://github.com/microsoft/vscode-java-debug/blob/e6b7ad9c71c1e60cb4277265a0a569c0297a018a/src/configurationProvider.ts
-- mergeEnvFile (line 185) merges the files, readEnvFile (line 851) reads one
-- file. readEnvFile parses with the dotenv package, which package.json pins
-- at ^17.4.2. The parser is in config.vscode.dotenv.
local dotenv = require('config.vscode.dotenv')

local M = {}

local USER_ERROR = 'cannot load environment file'

-- VS Code tests the field for truth: an empty string and false are as no
-- field.
---@param value any
---@return boolean
local function is_set(value)
  return value ~= nil and value ~= vim.NIL and value ~= false and value ~= '' and value ~= 0
end

-- The envFile field as a list. A field of another type gives an empty list.
---@param config table
---@return any[]
local function env_files(config)
  if type(config.envFile) == 'string' and is_set(config.envFile) then
    return { config.envFile }
  end
  if vim.islist(config.envFile) then
    return config.envFile
  end
  return {}
end

-- The Java debugger takes env and envFile apart. Here envFile is merged
-- into env, as mergeEnvFile does: each file in the order of the list, and a
-- value of a file wins over the same name in env. A field of another type is
-- ignored, as VS Code ignores it. Relative paths are not resolved: VS Code
-- gives them to fs, so they are relative to the working directory of the
-- process, and so they are here.
---@param config table copy that this function may change
---@param label string for the error
---@return string? err, string? property of err
function M.resolve(config, label)
  local env = type(config.env) == 'table' and config.env or {}

  for _, file in ipairs(env_files(config)) do
    if type(file) == 'string' then
      local file_env, failed = dotenv.read_file(file)
      if failed then
        return ('%s: %s %s'):format(label, USER_ERROR, file), 'envFile'
      end
      env = vim.tbl_extend('force', env, file_env)
    end
  end

  config.envFile = nil
  -- An empty env must stay a JSON object: vim.json.encode writes {} as [].
  config.env = next(env) == nil and vim.empty_dict() or env
  return nil
end

-- resolve skips a missing file, as VS Code does. The validation names it
-- so a typo in the path does not go unseen. The paths are read as resolve
-- reads them.
---@param config table
---@return string[] paths of the files that do not exist, in list order
function M.missing_env_files(config)
  local missing = {}
  for _, file in ipairs(env_files(config)) do
    if type(file) == 'string' and not vim.uv.fs_stat(file) then
      table.insert(missing, file)
    end
  end
  return missing
end

-- The Python debugger of VS Code reads envFile in its extension, not in
-- debugpy. Source: microsoft/vscode-python-debugger, src/extension/
-- debugger/configuration/resolvers/launch.ts (cwd, line 82; envFile, line
-- 85) and helper.ts (getDebugEnvironmentVariables: the values of env win
-- over the file) and src/extension/common/variables/environment.ts
-- (parseEnvFile). dap-python (enrich_config) lets the file win over env, and
-- its parser does not follow the one of VS Code. So the file is merged here
-- and envFile is pointed at an empty file: dap-python still reads the file

return M

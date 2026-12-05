-- A compound of launch.json with stopAll, run with real debugpy sessions.
-- The bridge specs use fake sessions. This spec shows that nvim-dap and
-- the bridge give the behavior of VS Code end to end.
local dap_helpers = require('dap_helpers')
local helpers = require('helpers')

local SESSION_TIMEOUT_MS = 20000
local QUIET_MS = 1500

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local project = assert(vim.uv.fs_realpath(temp))
vim.fn.writefile(
  { 'import time', 'while True:', '    time.sleep(0.1)' },
  vim.fs.joinpath(project, 'server.py')
)
vim.fn.writefile({ 'import time', 'time.sleep(1)' }, vim.fs.joinpath(project, 'once.py'))
dap_helpers.create_venv(project)

---@param name string
---@param program string
---@return table
local function python_config(name, program)
  return {
    name = name,
    type = 'debugpy',
    request = 'launch',
    program = '${workspaceFolder}/' .. program,
    python = project .. '/.venv/bin/python',
    console = 'internalConsole',
  }
end

vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local launch_path = vim.fs.joinpath(project, '.vscode', 'launch.json')
vim.fn.writefile({
  vim.json.encode({
    version = '0.2.0',
    configurations = {
      python_config('api', 'server.py'),
      python_config('worker', 'server.py'),
      python_config('once', 'once.py'),
    },
    compounds = {
      { name = 'both', configurations = { 'api', 'worker' }, stopAll = true },
      { name = 'short', configurations = { 'once', 'worker' }, stopAll = true },
    },
  }),
}, launch_path)
helpers.trust(launch_path)
vim.cmd.cd(project)
local buf = helpers.edit(vim.fs.joinpath(project, 'server.py'))

local dap = require('dap')
local bridge = require('config.vscode.integration.dap')

---@param name string
---@return table
local function pick(name)
  for _, config in ipairs(bridge.configs(buf)) do
    if config.name == name then
      return config
    end
  end
  error('no config ' .. name)
end

-- The names of the sessions that run, sorted.
---@return string[]
local function running()
  local names = {}
  for _, session in pairs(dap.sessions()) do
    if not session.closed and session.initialized then
      table.insert(names, session.config.name)
    end
  end
  table.sort(names)
  return names
end

---@param expected string[]
---@param case string
local function wait_running(expected, case)
  local ok = vim.wait(SESSION_TIMEOUT_MS, function()
    return vim.deep_equal(running(), expected)
  end, 50)
  assert(
    ok,
    ('%s: running %s, expected %s'):format(case, vim.inspect(running()), vim.inspect(expected))
  )
end

---@param name string
---@return table
local function session_named(name)
  for _, session in pairs(dap.sessions()) do
    if session.config.name == name and not session.closed then
      return session
    end
  end
  error('no session ' .. name)
end

-- A member whose program ends by itself does not stop the others.
dap.run(pick('short'))
wait_running({ 'once', 'worker' }, 'short start')
wait_running({ 'worker' }, 'once ends')
vim.wait(QUIET_MS)
assert(vim.deep_equal(running(), { 'worker' }), 'an end of a program stopped the others')
dap.set_session(session_named('worker'))
dap.terminate()
wait_running({}, 'short stop')

-- A member that the user stops stops the others.
dap.run(pick('both'))
wait_running({ 'api', 'worker' }, 'both start')
dap.set_session(session_named('api'))
dap.terminate()
wait_running({}, 'stopAll')

-- run_last after a compound starts the whole compound again.
dap.run_last()
wait_running({ 'api', 'worker' }, 'run_last')
dap.terminate({ all = true })
wait_running({}, 'end')

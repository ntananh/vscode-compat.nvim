-- The restart of a debug session is not the same as in VS Code on purpose.
-- VS Code runs the postDebugTask and then the preLaunchTask. Here, an
-- adapter that restarts in place runs no task. An adapter that cannot ends
-- the session, so its postDebugTask runs, but the new session runs no
-- preLaunchTask and gets no postDebugTask (README.md, section of
-- launch.json). A user who relies on this policy would see a build or a
-- cleanup run twice, or not at all, if it changed. It must not change
-- silently. This spec uses a real debugpy session, which has no restart
-- request, so nvim-dap ends the session and starts a new one.
local dap_helpers = require('dap_helpers')
local helpers = require('helpers')

local SESSION_TIMEOUT_MS = 20000
local TASK_TIMEOUT_MS = 10000
local QUIET_MS = 1500

vim.env.SHELL = '/bin/sh'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local project = assert(vim.uv.fs_realpath(temp))
local log = vim.fs.joinpath(project, 'run.log')
vim.fn.writefile(
  { 'import time', 'while True:', '    time.sleep(0.1)' },
  vim.fs.joinpath(project, 'server.py')
)
dap_helpers.create_venv(project)

---@param label string
---@return table
local function logging_task(label)
  return { label = label, type = 'shell', command = ('printf "%s\\n" >> run.log'):format(label) }
end

vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local files = {
  ['launch.json'] = {
    version = '0.2.0',
    configurations = {
      {
        name = 'server',
        type = 'debugpy',
        request = 'launch',
        program = '${workspaceFolder}/server.py',
        python = project .. '/.venv/bin/python',
        console = 'internalConsole',
        preLaunchTask = 'pre',
        postDebugTask = 'post',
      },
    },
  },
  ['tasks.json'] = { version = '2.0.0', tasks = { logging_task('pre'), logging_task('post') } },
}
for name, data in pairs(files) do
  local path = vim.fs.joinpath(project, '.vscode', name)
  vim.fn.writefile({ vim.json.encode(data) }, path)
  helpers.trust(path)
end
vim.cmd.cd(project)
local buf = helpers.edit(vim.fs.joinpath(project, 'server.py'))

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local bridge = require('config.vscode.integration.dap')

---@return string[]
local function log_lines()
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

---@param expected string[]
---@param case string
local function wait_log(expected, case)
  local ok = vim.wait(TASK_TIMEOUT_MS, function()
    return vim.deep_equal(log_lines(), expected)
  end, 50)
  assert(
    ok,
    ('%s: log %s, expected %s'):format(case, vim.inspect(log_lines()), vim.inspect(expected))
  )
end

-- The sessions that run, with their ids.
---@return table[]
local function running()
  local list = {}
  for _, session in pairs(dap.sessions()) do
    if not session.closed and session.initialized then
      table.insert(list, session)
    end
  end
  return list
end

---@param count integer
---@param case string
---@return table session the first one
local function wait_running(count, case)
  local ok = vim.wait(SESSION_TIMEOUT_MS, function()
    return #running() == count
  end, 50)
  assert(ok, ('%s: %d sessions run, expected %d'):format(case, #running(), count))
  return running()[1]
end

---@param case string
local function assert_log_stays(case, expected)
  vim.wait(QUIET_MS)
  assert(
    vim.deep_equal(log_lines(), expected),
    ('%s: log %s'):format(case, vim.inspect(log_lines()))
  )
end

---@param old_id integer
---@param case string
---@return table session the new one
local function wait_new_session(old_id, case)
  local ok = vim.wait(SESSION_TIMEOUT_MS, function()
    local current = running()
    return #current == 1 and current[1].id ~= old_id
  end, 50)
  assert(ok, case .. ': no new session')
  return running()[1]
end

local config
for _, candidate in ipairs(bridge.configs(buf)) do
  if candidate.name == 'server' then
    config = candidate
  end
end
assert(config, 'no config server')

dap.run(config)
local first = wait_running(1, 'start')
wait_log({ 'pre' }, 'start')

-- debugpy does not offer a restart request. This is why the next case
-- shows the path of an end and a new start.
assert(
  not first.capabilities.supportsRestartRequest,
  'debugpy offers a restart request: the path of this spec changed'
)

-- Path of an adapter that cannot restart in place, the real path of debugpy:
-- the old session ends and its postDebugTask runs. The new session does not
-- run the preLaunchTask.
dap.restart()
local second = wait_new_session(first.id, 'restart')
wait_log({ 'pre', 'post' }, 'restart')
assert_log_stays('restart', { 'pre', 'post' })
assert(first.closed, 'the old session is not closed')

-- The new session has no postDebugTask: its end runs no task.
dap.terminate({ all = true })
wait_running(0, 'end')
assert_log_stays('end', { 'pre', 'post' })
assert(second.closed, 'the new session is not closed')

-- Path of an adapter that restarts in place. debugpy cannot, so the
-- capability of a real session is set. nvim-dap then sends a restart request,
-- which debugpy answers with an error. The case shows that this path starts
-- no task and no new session: the answer of a real adapter is not what the
-- policy is about, the request is.
vim.fn.delete(log)
dap.run(config)
local third = wait_running(1, 'second start')
wait_log({ 'pre' }, 'second start')
third.capabilities.supportsRestartRequest = true
dap.restart()
assert_log_stays('in place', { 'pre' })
assert(#running() == 1 and running()[1] == third, 'the restart in place changed the sessions')

dap.terminate({ all = true })
wait_running(0, 'final end')
wait_log({ 'pre', 'post' }, 'final end')

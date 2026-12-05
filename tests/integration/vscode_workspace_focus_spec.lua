-- A run keeps the project where it started. The user can open a file of
-- another project, or :cd to it, while a task, a preLaunchTask or a
-- postDebugTask still runs. A later layer, an input answer and the cleanup
-- must still use the first project, not the focused buffer (design, section
-- 5: capture the workspace once per invocation).
--
-- Both projects have tasks with the same labels, and each task writes the
-- name of its own project. A lookup in the focused project would write
-- "other" lines, so the spec can see it.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local POLL_MS = 50
local LISTENER_KEY = 'vscode_compat.dap_bridge'
-- The first layer runs long enough for the focus to change while it runs.
local SLOW_SECONDS = 1

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local bridge = require('vscode_compat.integration.dap')
local vscode_overseer = require('vscode_compat.integration.overseer')

vim.env.SHELL = '/bin/sh'

local notes = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(message)
  table.insert(notes, tostring(message))
end

-- Writes the project name and the label to run.log in the cwd of the task,
-- which is the project root: no task sets options.cwd.
---@param project_name string
---@param label string
---@param command string? a shell prefix, such as a sleep
---@return table
local function task(project_name, label, command)
  local write = ('printf "%s %s\\n" >> run.log'):format(project_name, label)
  return {
    label = label,
    type = 'shell',
    command = command and (command .. ' && ' .. write) or write,
  }
end

---@param project_name string
---@return string project
local function make_project(project_name)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local tasks = {
    task(project_name, 'slow', 'sleep ' .. SLOW_SECONDS),
    vim.tbl_extend('force', task(project_name, 'stack'), { dependsOn = { 'slow' } }),
    task(project_name, 'asked', 'test "${input:tag}" = v1'),
    task(project_name, 'post'),
  }
  local python = { type = 'python', request = 'launch', program = '${file}' }
  local files = {
    ['tasks.json'] = {
      version = '2.0.0',
      tasks = tasks,
      inputs = { { id = 'tag', type = 'promptString' } },
    },
    ['launch.json'] = {
      version = '0.2.0',
      configurations = {
        vim.tbl_extend('force', python, {
          name = 'app',
          preLaunchTask = 'stack',
          postDebugTask = 'post',
        }),
      },
    },
  }
  for name, data in pairs(files) do
    local path = vim.fs.joinpath(project, '.vscode', name)
    vim.fn.writefile({ vim.json.encode(data) }, path)
    helpers.trust(path)
  end
  vim.fn.writefile({ 'print(1)' }, vim.fs.joinpath(project, 'main.py'))
  return project
end

---@param project string
---@return string[]
local function log_lines(project)
  local log = vim.fs.joinpath(project, 'run.log')
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

---@param project string
local function focus(project)
  vim.cmd.cd(project)
  vim.cmd.edit(vim.fs.joinpath(project, 'main.py'))
end

---@param project string
local function clear_log(project)
  vim.fn.delete(vim.fs.joinpath(project, 'run.log'))
end

local home = make_project('home')
local other = make_project('other')

-- 1. <leader>rr: the user picks stack in home, then opens other and cds to
-- it while slow runs. stack still runs in home after slow.
focus(home)
local real_select = vim.ui.select
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.select = function(_, _, on_choice)
  on_choice('stack')
end
vscode_overseer.pick()
vim.ui.select = real_select
vim.wait(SLOW_SECONDS * 1000 / 2, function()
  return false
end, POLL_MS)
focus(other)
helpers.wait_for(function()
  return #log_lines(home) == 2
end, TASK_TIMEOUT_MS, 'pick: stack did not finish: ' .. vim.inspect(notes))
assert(
  vim.deep_equal(log_lines(home), { 'home slow', 'home stack' }),
  'pick: home log ' .. vim.inspect(log_lines(home))
)
assert(#log_lines(other) == 0, 'pick: a task ran in other: ' .. vim.inspect(log_lines(other)))

-- 2. An input prompt: the focus changes while the prompt is open, and the
-- task runs in home with the answer.
clear_log(home)
focus(home)
local real_input = vim.ui.input
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.input = function(_, on_confirm)
  focus(other)
  on_confirm('v1')
end
vim.ui.select = function(_, _, on_choice)
  on_choice('asked')
end
vscode_overseer.pick()
vim.ui.select = real_select
vim.ui.input = real_input
helpers.wait_for(function()
  return #log_lines(home) == 1
end, TASK_TIMEOUT_MS, 'input: asked did not run: ' .. vim.inspect(notes))
assert(
  vim.deep_equal(log_lines(home), { 'home asked' }),
  'input: home log ' .. vim.inspect(log_lines(home))
)
assert(#log_lines(other) == 0, 'input: a task ran in other: ' .. vim.inspect(log_lines(other)))

-- 3. The bridge: the config of home starts, the focus moves to other while
-- the preLaunchTask runs, and the postDebugTask runs after the focus moved.
clear_log(home)
focus(home)
local config
for _, item in ipairs(bridge.configs(vim.api.nvim_get_current_buf())) do
  if item.name == 'app' then
    config = item
  end
end
assert(config, 'the provider has no app config')
local prepared
coroutine.wrap(function()
  prepared = config()
end)()
vim.wait(SLOW_SECONDS * 1000 / 2, function()
  return false
end, POLL_MS)
focus(other)
helpers.wait_for(function()
  return prepared ~= nil
end, TASK_TIMEOUT_MS, 'bridge: the config did not resolve: ' .. vim.inspect(notes))
assert(
  prepared.program == vim.fs.joinpath(home, 'main.py'),
  'bridge: program ' .. tostring(prepared.program)
)
local session = { config = prepared, on_close = {} }
dap.listeners.before.launch[LISTENER_KEY](session, {})
session.on_close[LISTENER_KEY](session)
helpers.wait_for(function()
  return #log_lines(home) == 3
end, TASK_TIMEOUT_MS, 'bridge: the postDebugTask did not run: ' .. vim.inspect(notes))
assert(
  vim.deep_equal(log_lines(home), { 'home slow', 'home stack', 'home post' }),
  'bridge: home log ' .. vim.inspect(log_lines(home))
)
assert(#log_lines(other) == 0, 'bridge: a task ran in other: ' .. vim.inspect(log_lines(other)))

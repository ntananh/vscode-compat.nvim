-- The bridge runs preLaunchTask and postDebugTask for launch.json configs.
-- The native Overseer hook (setup dap = true) runs them too, so with both on
-- each preLaunchTask runs twice. The bridge must report that and refuse to
-- run tasks. Overseer can turn its hook on after nvim-dap loads, so the
-- check must run at use time too, not only in setup.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local ABORT_FIELD = 'vscode_launch_abort'
local LISTENER_KEY = 'vscode_compat.dap_bridge'
local CONFLICT_NAME = 'native Overseer DAP hooks'
local NATIVE_KEY = 'overseer'
local FIX_HINT = 'dap = false'
local NOT_ENABLED_HINT = 'not enabled at setup'
local TOOK_OVER_HINT = 'took over'

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local overseer = require('overseer')
local bridge = require('vscode_compat.integration.dap')

vim.env.SHELL = '/bin/sh'

local notes = {}
vim.notify = function(message, level)
  table.insert(notes, { message = tostring(message), level = level })
end

---@param pattern string plain text
---@return integer count of notes with an ERROR level that have the text
local function error_notes(pattern)
  return #vim.tbl_filter(function(note)
    return note.level == vim.log.levels.ERROR and note.message:find(pattern, 1, true) ~= nil
  end, notes)
end

---@return boolean
local function bridge_listeners_on()
  for _, request in ipairs({ 'launch', 'attach', 'terminate', 'disconnect' }) do
    if dap.listeners.before[request][LISTENER_KEY] ~= nil then
      return true
    end
  end
  return false
end

local function clear_bridge_listeners()
  for _, request in ipairs({ 'launch', 'attach', 'terminate', 'disconnect' }) do
    dap.listeners.before[request][LISTENER_KEY] = nil
  end
end

local project = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local python = { type = 'python', request = 'launch', program = '${file}' }
local function config(name, extra)
  return vim.tbl_extend('force', python, { name = name }, extra or {})
end
local files = {
  ['launch.json'] = {
    version = '0.2.0',
    configurations = {
      config('pre', { preLaunchTask = 'build' }),
      config('post', { postDebugTask = 'build' }),
      config('plain'),
    },
    compounds = { { name = 'group', preLaunchTask = 'build', configurations = { 'plain' } } },
  },
  ['tasks.json'] = {
    version = '2.0.0',
    tasks = { { label = 'build', type = 'shell', command = 'printf "build\\n" >> run.log' } },
  },
}
for name, data in pairs(files) do
  local path = vim.fs.joinpath(project, '.vscode', name)
  vim.fn.writefile({ vim.json.encode(data) }, path)
  helpers.trust(path)
end
local log = vim.fs.joinpath(project, 'run.log')
local source = vim.fs.joinpath(project, 'main.py')
vim.fn.writefile({ 'print(1)' }, source)
vim.cmd.edit(source)

---@return table<string, table>
local function configs_by_name()
  local by_name = {}
  for _, candidate in ipairs(bridge.configs(vim.api.nvim_get_current_buf())) do
    by_name[candidate.name] = candidate
  end
  return by_name
end

-- Calls the config as nvim-dap does: in a coroutine, before the adapter.
---@param name string
---@return table prepared
local function prepare(name)
  local prepared
  local target = configs_by_name()[name]
  coroutine.wrap(function()
    prepared = target()
  end)()
  helpers.wait_for(function()
    return prepared ~= nil
  end, TASK_TIMEOUT_MS, name .. ' did not resolve')
  return prepared
end

---@return string[]
local function log_lines()
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

-- Hook off: the bridge works as before. Without this the refusals below
-- could come from a bridge that never runs.
overseer.enable_dap(false)
clear_bridge_listeners()
bridge.setup(dap)
assert(bridge_listeners_on(), 'setup did not enable the bridge with the native hook off')
assert(#notes == 0, 'setup told a conflict with no conflict: ' .. vim.inspect(notes))
local ran = prepare('pre')
assert(ran[ABORT_FIELD] == nil, 'pre aborted with no conflict: ' .. vim.inspect(notes))
assert(vim.deep_equal(log_lines(), { 'build' }), 'build log ' .. vim.inspect(log_lines()))

-- Hook on after setup (the load order of lazy.nvim can do this): every
-- config with a task must stop before the task runs, else it runs twice.
vim.fn.delete(log)
notes = {}
overseer.enable_dap(true)
for _, name in ipairs({ 'pre', 'post', 'group' }) do
  local prepared = prepare(name)
  assert(prepared[ABORT_FIELD] == dap.ABORT, name .. ' was not refused')
end
assert(#log_lines() == 0, 'a task ran with the conflict: ' .. vim.inspect(log_lines()))
-- The user must learn the conflict and the fix from the message.
assert(error_notes(CONFLICT_NAME) >= 3, 'no conflict notice: ' .. vim.inspect(notes))
assert(error_notes(FIX_HINT) >= 3, 'the notice has no fix: ' .. vim.inspect(notes))

-- A config with no task needs no bridge, so the conflict must not block it.
notes = {}
local plain = prepare('plain')
assert(plain[ABORT_FIELD] == nil, 'plain was refused: ' .. vim.inspect(notes))
assert(#notes == 0, 'plain told a conflict: ' .. vim.inspect(notes))

-- The terminated hook alone also runs postDebugTask natively.
overseer.enable_dap(false)
assert(prepare('pre')[ABORT_FIELD] == nil, 'pre refused after the hook went off')
dap.listeners.after.event_terminated[NATIVE_KEY] = function() end
assert(prepare('post')[ABORT_FIELD] == dap.ABORT, 'the terminated hook alone was not a conflict')
dap.listeners.after.event_terminated[NATIVE_KEY] = nil

-- Hook on at setup: tell the conflict once and do not enable the bridge
-- listeners. The provider stays, so configs with no task keep working.
clear_bridge_listeners()
vim.fn.delete(log)
notes = {}
overseer.enable_dap(true)
bridge.setup(dap)
assert(not bridge_listeners_on(), 'setup enabled the bridge with the native hook on')
assert(error_notes(FIX_HINT) == 1, 'setup must tell the conflict once: ' .. vim.inspect(notes))
assert(dap.providers.configs['vscode.launch.json'] == bridge.configs, 'the provider is gone')
assert(prepare('plain')[ABORT_FIELD] == nil, 'plain was refused after setup')
assert(prepare('pre')[ABORT_FIELD] == dap.ABORT, 'pre ran after setup with the conflict')
assert(#log_lines() == 0, 'a task ran with the conflict: ' .. vim.inspect(log_lines()))

-- The hook was on at setup and went off later. The bridge listeners were
-- never registered, so a task config would run its preLaunchTask but lose
-- its postDebugTask with no message. It must stop before the task runs.
notes = {}
overseer.enable_dap(false)
for _, name in ipairs({ 'pre', 'post', 'group' }) do
  assert(prepare(name)[ABORT_FIELD] == dap.ABORT, name .. ' ran with no bridge listeners')
end
assert(#log_lines() == 0, 'a task ran with no bridge listeners: ' .. vim.inspect(log_lines()))
assert(error_notes(NOT_ENABLED_HINT) >= 3, 'no restart notice: ' .. vim.inspect(notes))
assert(error_notes(FIX_HINT) >= 3, 'the notice has no fix: ' .. vim.inspect(notes))
assert(prepare('plain')[ABORT_FIELD] == nil, 'plain was refused with no bridge listeners')

-- A new setup with the hook off enables the bridge again.
bridge.setup(dap)
assert(bridge_listeners_on(), 'setup did not enable the bridge with the native hook off')
assert(prepare('pre')[ABORT_FIELD] == nil, 'pre was refused after a clean setup')

-- The hook turns on after prepare and before the session starts. The
-- native hook takes the postDebugTask, so the bridge must not run it too.
local prepared_post = prepare('post')
assert(prepared_post[ABORT_FIELD] == nil, 'post aborted with no conflict')
notes = {}
overseer.enable_dap(true)
local session = { config = prepared_post, on_close = {} }
dap.listeners.before.launch[LISTENER_KEY](session, {})
assert(session.on_close[LISTENER_KEY] == nil, 'the postDebugTask was attached with the conflict')
assert(error_notes(TOOK_OVER_HINT) == 1, 'no notice of the takeover: ' .. vim.inspect(notes))

overseer.enable_dap(false)
bridge.setup(dap)

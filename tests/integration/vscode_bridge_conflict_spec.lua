-- The bridge runs preLaunchTask and postDebugTask for launch.json configs.
-- The native Overseer hook (setup dap = true) does not see these tasks: the
-- deferred config removes the task fields before nvim-dap calls the on_config
-- listeners. So the bridge always runs them, each one once, and warns once
-- that the native hook is on. Overseer can turn its hook on after nvim-dap
-- loads, so the check must run at use time too, not only in setup.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local ABORT_FIELD = 'vscode_launch_abort'
local LISTENER_KEY = 'vscode_compat.dap_bridge'
local WARNING_NAME = 'native Overseer DAP hook is on'
local FIX_HINT = 'dap = false'
local SETTLE_MS = 500

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local overseer = require('overseer')
local bridge = require('vscode_compat.integration.dap')

vim.env.SHELL = '/bin/sh'

local notes = {}
vim.notify = function(message, level)
  table.insert(notes, { message = tostring(message), level = level })
end

---@param level integer
---@param pattern string plain text
---@return integer count of notes with the level that have the text
local function notes_at(level, pattern)
  return #vim.tbl_filter(function(note)
    return note.level == level and note.message:find(pattern, 1, true) ~= nil
  end, notes)
end

---@return table[] notes at WARN level or above (Overseer sends INFO notes of its own)
local function problem_notes()
  return vim.tbl_filter(function(note)
    return note.level ~= nil and note.level >= vim.log.levels.WARN
  end, notes)
end

---@return integer count of notes of the native hook warning, at any level
local function warning_notes()
  return #vim.tbl_filter(function(note)
    return note.message:find(WARNING_NAME, 1, true) ~= nil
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

-- Calls the on_config listeners of nvim-dap on a prepared config, as
-- nvim-dap does after the __call of the config.
---@param prepared table
---@return table what the native hook saw: its preLaunchTask and postDebugTask
local function native_saw(prepared)
  local saw = {}
  for _, listener in pairs(dap.listeners.on_config) do
    local seen = listener(prepared)
    if seen ~= nil then
      saw = { pre = seen.preLaunchTask, post = seen.postDebugTask }
    end
  end
  return saw
end

-- Hook off: the bridge works and tells nothing. Without this the cases below
-- could pass with a bridge that never runs.
overseer.enable_dap(false)
clear_bridge_listeners()
bridge.reset_native_hook_warning_for_test()
bridge.setup(dap)
assert(bridge_listeners_on(), 'setup did not enable the bridge with the native hook off')
assert(#problem_notes() == 0, 'setup warned with the hook off: ' .. vim.inspect(notes))
local ran = prepare('pre')
assert(ran[ABORT_FIELD] == nil, 'pre aborted with the hook off: ' .. vim.inspect(notes))
assert(vim.deep_equal(log_lines(), { 'build' }), 'build log ' .. vim.inspect(log_lines()))

-- Hook on at setup: one WARN, and the listeners are on all the same.
clear_bridge_listeners()
vim.fn.delete(log)
notes = {}
bridge.reset_native_hook_warning_for_test()
overseer.enable_dap(true)
bridge.setup(dap)
assert(bridge_listeners_on(), 'setup did not register the bridge listeners with the hook on')
assert(dap.providers.configs['vscode.launch.json'] == bridge.configs, 'the provider is gone')
assert(
  notes_at(vim.log.levels.WARN, WARNING_NAME) == 1,
  'setup must warn once at WARN level: ' .. vim.inspect(notes)
)
assert(
  notes_at(vim.log.levels.WARN, FIX_HINT) == 1,
  'the warning has no fix: ' .. vim.inspect(notes)
)
assert(#problem_notes() == 1, 'setup sent more than the one warning: ' .. vim.inspect(notes))
bridge.setup(dap)
assert(#problem_notes() == 1, 'a second setup warned again: ' .. vim.inspect(notes))

-- With the hook on, a config with a task runs its task once. The native hook
-- sees no task on the prepared config, so it cannot run it a second time.
for _, name in ipairs({ 'pre', 'group' }) do
  vim.fn.delete(log)
  local prepared = prepare(name)
  assert(prepared[ABORT_FIELD] == nil, name .. ' aborted with the hook on: ' .. vim.inspect(notes))
  local saw = native_saw(prepared)
  assert(
    saw.pre == nil and saw.post == nil,
    name .. ' showed a task to the hook: ' .. vim.inspect(saw)
  )
  vim.wait(SETTLE_MS)
  assert(vim.deep_equal(log_lines(), { 'build' }), name .. ' log ' .. vim.inspect(log_lines()))
end

-- The postDebugTask runs once, when the session closes, from the bridge.
vim.fn.delete(log)
local prepared_post = prepare('post')
assert(prepared_post[ABORT_FIELD] == nil, 'post aborted with the hook on')
local post_saw = native_saw(prepared_post)
assert(post_saw.pre == nil and post_saw.post == nil, 'the hook saw the post task')
assert(
  #log_lines() == 0,
  'post ran its task before the session ended: ' .. vim.inspect(log_lines())
)
local post_session = { config = prepared_post, on_close = {} }
dap.listeners.before.launch[LISTENER_KEY](post_session, {})
assert(post_session.on_close[LISTENER_KEY] ~= nil, 'the bridge did not attach the postDebugTask')
post_session.on_close[LISTENER_KEY]()
helpers.wait_for(function()
  return #log_lines() >= 1
end, TASK_TIMEOUT_MS, 'the postDebugTask did not run')
vim.wait(SETTLE_MS)
assert(vim.deep_equal(log_lines(), { 'build' }), 'post log ' .. vim.inspect(log_lines()))

-- A config with no task runs with the hook on, and tells nothing.
local plain = prepare('plain')
assert(plain[ABORT_FIELD] == nil, 'plain aborted: ' .. vim.inspect(notes))

-- One warning in total: the setup warning, the launches and the second setup
-- must not repeat it. Nothing in this run is an ERROR.
assert(warning_notes() == 1, 'the warning was not once in total: ' .. vim.inspect(notes))
assert(#problem_notes() == 1, 'a launch added a note: ' .. vim.inspect(notes))

-- The hook turns on after setup and prepare, before the session starts. The
-- native hook sees no task, so the bridge must own the postDebugTask, and the
-- first launch of the session tells the hook is on, once.
overseer.enable_dap(false)
clear_bridge_listeners()
bridge.reset_native_hook_warning_for_test()
bridge.setup(dap)
notes = {}
vim.fn.delete(log)
local late_post = prepare('post')
assert(late_post[ABORT_FIELD] == nil, 'post aborted with the hook off')
overseer.enable_dap(true)
local late_saw = native_saw(late_post)
assert(
  late_saw.pre == nil and late_saw.post == nil,
  'the native hook saw a task on the prepared config: ' .. vim.inspect(late_saw)
)
local session = { config = late_post, on_close = {} }
dap.listeners.before.launch[LISTENER_KEY](session, {})
local bridge_owns = session.on_close[LISTENER_KEY] ~= nil
local native_owns = late_saw.post ~= nil
assert(
  bridge_owns and not native_owns,
  'the postDebugTask needs exactly one owner, the bridge: bridge='
    .. tostring(bridge_owns)
    .. ' native='
    .. tostring(native_owns)
)
assert(
  notes_at(vim.log.levels.WARN, WARNING_NAME) == 1,
  'no warning of the late hook: ' .. vim.inspect(notes)
)
local second = { config = prepare('post'), on_close = {} }
dap.listeners.before.launch[LISTENER_KEY](second, {})
assert(second.on_close[LISTENER_KEY] ~= nil, 'the second session lost its postDebugTask')
assert(warning_notes() == 1, 'a second launch warned again: ' .. vim.inspect(notes))
assert(#problem_notes() == 1, 'the late hook case sent other notes: ' .. vim.inspect(notes))

overseer.enable_dap(false)
bridge.setup(dap)

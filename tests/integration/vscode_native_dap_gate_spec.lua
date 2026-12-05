-- The gate for the local DAP bridge (integration/dap_bridge.lua). Overseer
-- has its own preLaunchTask and postDebugTask hook (setup dap = true), but
-- at v2.1.0 it fails 5 of the 9 required items, so the bridge replaces it.
-- This spec runs the 9 items against the native hook and asserts the result
-- of v2.1.0. Run it after each Overseer upgrade. When an item changes, the
-- spec fails: run the gate again, and when all 9 pass, remove the bridge
-- (README, section "Removing the bridge").
--
-- The spec calls the native listeners directly with fake sessions, so it
-- needs no debug adapter. A preLaunchTask hook that never resumes nvim-dap
-- counts as an abort, because no session starts.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
-- Item 4 can only see a timeout that is shorter than this wait. To see a
-- longer one, set VSCODE_GATE_HANG_WAIT_MS to the native timeout plus a
-- margin, for example 610000 for a timeout of 600 s.
local HANG_WAIT_ENV = 'VSCODE_GATE_HANG_WAIT_MS'
local DEFAULT_HANG_WAIT_MS = 2000
local HANG_WAIT_MS = tonumber(vim.env[HANG_WAIT_ENV]) or DEFAULT_HANG_WAIT_MS
-- Words in the source of the native hook that show a timer. With one, a
-- short wait cannot tell a missing timeout from a long one, so item 4
-- cannot be decided.
local TIMER_WORDS = { 'new_timer', 'defer_fn', 'timeout' }
local NATIVE_HOOK_FILE = 'lua/overseer/dap.lua'
local POLL_MS = 50

-- Each item and its result at Overseer v2.1.0. true is a pass.
local EXPECTED = {
  { id = 1, name = 'missing preLaunchTask aborts with a message', pass = false },
  { id = 2, name = 'failed preLaunchTask aborts with a message', pass = true },
  { id = 3, name = 'cancelled preLaunchTask aborts with a message', pass = true },
  { id = 4, name = 'hung preLaunchTask ends with a timeout', pass = false },
  { id = 5, name = 'preLaunchTask comes from the workspace of the config', pass = false },
  { id = 6, name = 'preLaunchTask comes from the vscode_compat provider', pass = true },
  { id = 7, name = 'nvim-dap launch.json decoder accepts JSON5', pass = true },
  { id = 8, name = 'each session runs its own postDebugTask', pass = false },
  { id = 9, name = 'postDebugTask runs at most once per session', pass = false },
}

vim.env.SHELL = '/bin/sh'

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local overseer = require('overseer')

overseer.enable_dap(true)
local native_on_config = assert(dap.listeners.on_config.overseer, 'no native on_config hook')

local notes = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(message)
  table.insert(notes, tostring(message))
end

---@param pattern string plain text
---@return boolean
local function notified(pattern)
  for _, note in ipairs(notes) do
    if note:find(pattern, 1, true) then
      return true
    end
  end
  return false
end

---@param label string
---@param command string
---@return table
local function shell(label, command)
  return { label = label, type = 'shell', command = command }
end

---@param tasks table[]
---@return string project
local function make_project(tasks)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile({ vim.json.encode({ version = '2.0.0', tasks = tasks }) }, path)
  helpers.trust(path)
  vim.fn.writefile({ '' }, vim.fs.joinpath(project, 'main.py'))
  return project
end

---@param path string
---@return string[]
local function read_lines(path)
  if vim.fn.filereadable(path) == 0 then
    return {}
  end
  return vim.fn.readfile(path)
end

local project = make_project({
  shell('ok', 'printf "ok\\n" >> run.log'),
  shell('fail', 'exit 1'),
  -- It never exits, so only a timeout of the hook can end item 4. A task
  -- that exits after a fixed time can race a timeout of the same length.
  shell('hang', 'while :; do sleep 1; done'),
  shell('onlyA', 'printf "onlyA\\n" >> run.log'),
  shell('post1', 'printf "post1\\n" >> post.log'),
  shell('post2', 'printf "post2\\n" >> post.log'),
})
local other_project = make_project({ shell('ok', 'true') })
local post_log = vim.fs.joinpath(project, 'post.log')

-- nvim-dap calls an on_config hook in a coroutine, and the launch goes on
-- only when the hook returns a config. The hook can yield and resume later,
-- so the wrapper keeps what it returns.
---@class GateLaunch
---@field co thread
---@field config table?

---@param fields table
---@return GateLaunch
local function launch(fields)
  local config =
    vim.tbl_extend('force', { type = 'debugpy', request = 'launch', name = 'gate' }, fields)
  local gate_launch = {}
  gate_launch.co = coroutine.create(function()
    gate_launch.config = native_on_config(config)
  end)
  assert(coroutine.resume(gate_launch.co))
  return gate_launch
end

---@param gate_launch GateLaunch
---@return boolean
local function ended(gate_launch)
  return coroutine.status(gate_launch.co) == 'dead'
end

---@param gate_launch GateLaunch
---@return boolean
local function launched(gate_launch)
  return ended(gate_launch)
    and type(gate_launch.config) == 'table'
    and gate_launch.config ~= dap.ABORT
end

---@param fields table
---@param wait_ms integer
---@return GateLaunch
local function launch_and_wait(fields, wait_ms)
  local gate_launch = launch(fields)
  vim.wait(wait_ms, function()
    return ended(gate_launch)
  end, POLL_MS)
  return gate_launch
end

-- The fields of an Overseer task that the spec uses. LuaLS does not load
-- the plugin types.
---@class GateTask
---@field name string
---@field status string
---@field stop fun(self: GateTask)
---@field dispose fun(self: GateTask, force: boolean)

---@param label string
---@return GateTask?
local function task_named(label)
  for _, task in ipairs(overseer.list_tasks({})) do
    if task.name == label then
      return task
    end
  end
  return nil
end

---@param fake_session table
local function fire_terminated(fake_session)
  for key, listener in pairs(dap.listeners.after.event_terminated) do
    if tostring(key):find('overseer', 1, true) then
      listener(fake_session, {})
    end
  end
end

local results = {}
vim.cmd.cd(project)
vim.cmd.edit(vim.fs.joinpath(project, 'main.py'))

-- 1. A label that no provider has.
local missing = launch_and_wait({ preLaunchTask = 'nope' }, TASK_TIMEOUT_MS)
results[1] = not launched(missing) and ended(missing) and notified('nope')

-- 2. A task that exits with 1.
notes = {}
local failed = launch_and_wait({ preLaunchTask = 'fail' }, TASK_TIMEOUT_MS)
results[2] = not launched(failed) and notified('fail')

-- 3. A task that the user stops.
notes = {}
local cancelled = launch({ preLaunchTask = 'hang' })
vim.wait(TASK_TIMEOUT_MS, function()
  return task_named('hang') ~= nil and task_named('hang').status == 'RUNNING'
end, POLL_MS)
local hang_task = assert(task_named('hang'), 'hang did not start')
hang_task:stop()
vim.wait(TASK_TIMEOUT_MS, function()
  return #notes > 0
end, POLL_MS)
results[3] = not launched(cancelled) and notified('hang')
hang_task:dispose(true)

-- 4. A task that never ends.
notes = {}
local hung = launch_and_wait({ preLaunchTask = 'hang' }, HANG_WAIT_MS)
results[4] = ended(hung) and not launched(hung) and #notes > 0

---@return boolean
local function native_hook_has_timer()
  local file = assert(vim.api.nvim_get_runtime_file(NATIVE_HOOK_FILE, false)[1], 'no native hook')
  local source = table.concat(vim.fn.readfile(file), '\n')
  return vim.iter(TIMER_WORDS):any(function(word)
    return source:find(word, 1, true) ~= nil
  end)
end
local hang_undecided = not results[4] and vim.env[HANG_WAIT_ENV] == nil and native_hook_has_timer()
for _, task in ipairs(overseer.list_tasks({})) do
  task:stop()
  task:dispose(true)
end

-- 5. The config belongs to project, and the focused buffer to other_project.
vim.cmd.edit(vim.fs.joinpath(other_project, 'main.py'))
local workspace = launch_and_wait({ preLaunchTask = 'onlyA', cwd = project }, TASK_TIMEOUT_MS)
results[5] = launched(workspace)
  and vim.deep_equal(read_lines(vim.fs.joinpath(project, 'run.log')), { 'onlyA' })
vim.cmd.edit(vim.fs.joinpath(project, 'main.py'))

-- 6. The task comes from the vscode_compat provider, as Overseer's own
-- tasks.json reader is off.
local provided = launch_and_wait({ preLaunchTask = 'ok' }, TASK_TIMEOUT_MS)
vim.wait(TASK_TIMEOUT_MS, function()
  return vim.tbl_contains(read_lines(vim.fs.joinpath(project, 'run.log')), 'ok')
end, POLL_MS)
results[6] = launched(provided)
  and vim.tbl_contains(read_lines(vim.fs.joinpath(project, 'run.log')), 'ok')

-- 7. Overseer puts its JSON5 decoder in nvim-dap. vscode_compat does not use
-- that reader, so this item has no effect on the bridge.
local decoder_ok = pcall(require('dap.ext.vscode').json_decode, '{"a": 1,}')
results[7] = decoder_ok

-- 8 and 9. Two sessions with their own postDebugTask. The sessions end one
-- after the other, and the terminated event of each comes three times. The
-- log is read after each end: a count at the end only cannot see when the
-- two sessions run the task of the other. Each session must run its own
-- task, and each task must run once.
local first = launch({ postDebugTask = 'post1', name = 'first' })
local second = launch({ postDebugTask = 'post2', name = 'second' })
assert(launched(first) and launched(second), 'a config with only postDebugTask did not launch')

-- The tasks run as processes. After the first line, a short wait lets a
-- second or third run write its line, so the log is not read too early.
local SETTLE_MS = 1000
---@param fake_session table
---@param min_lines integer
---@return string[] lines of the post log after the session ended
local function end_session(fake_session, min_lines)
  for _ = 1, 3 do
    fire_terminated(fake_session)
  end
  vim.wait(TASK_TIMEOUT_MS, function()
    return #read_lines(post_log) >= min_lines
  end, POLL_MS)
  vim.wait(SETTLE_MS, function()
    return false
  end, POLL_MS)
  return read_lines(post_log)
end

local after_first = end_session({ id = 1, config = first.config }, 1)
local after_second = end_session({ id = 2, config = second.config }, #after_first + 1)
local second_lines = vim.list_slice(after_second, #after_first + 1)
results[8] = vim.tbl_contains(after_first, 'post1')
  and not vim.tbl_contains(after_first, 'post2')
  and vim.tbl_contains(second_lines, 'post2')
  and not vim.tbl_contains(second_lines, 'post1')
local post_runs = {}
for _, line in ipairs(after_second) do
  post_runs[line] = (post_runs[line] or 0) + 1
end
results[9] = (post_runs.post1 or 0) <= 1 and (post_runs.post2 or 0) <= 1

for _, task in ipairs(overseer.list_tasks({})) do
  task:stop()
  task:dispose(true)
end

local changed = {}
if hang_undecided then
  table.insert(
    changed,
    ('item 4 cannot be decided in %d ms: the native hook has a timer, set %s above its timeout'):format(
      HANG_WAIT_MS,
      HANG_WAIT_ENV
    )
  )
end
for _, item in ipairs(EXPECTED) do
  if results[item.id] ~= item.pass then
    table.insert(
      changed,
      ('item %d (%s) is now a %s'):format(item.id, item.name, results[item.id] and 'pass' or 'fail')
    )
  end
end
assert(
  #changed == 0,
  'native Overseer DAP changed, run the gate again:\n' .. table.concat(changed, '\n')
)

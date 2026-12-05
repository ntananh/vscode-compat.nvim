-- run_last and the picker must not start a compound that still runs. The
-- guard holds while the compound starts and while a member runs, and it is
-- free again after the end, a cancel or a start that failed. No adapter
-- starts here: fake sessions stand for the sessions of nvim-dap.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local ABORT_FIELD = 'vscode_launch_abort'
local LISTENER_KEY = 'config.vscode.dap_bridge'
local REFUSAL = 'still runs'
local SHORT_START_TIMEOUT_MS = 100

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local bridge = require('config.vscode.integration.dap')

vim.env.SHELL = '/bin/sh'

local notes = {}
vim.notify = function(message)
  table.insert(notes, message)
end

local python = { type = 'python', request = 'launch', program = '${file}' }

local project = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local files = {
  ['launch.json'] = {
    version = '0.2.0',
    configurations = {
      vim.tbl_extend('force', python, { name = 'api' }),
      vim.tbl_extend('force', python, { name = 'worker' }),
      vim.tbl_extend('force', python, { name = 'bad', preLaunchTask = 'fail' }),
    },
    compounds = {
      { name = 'both', configurations = { 'api', 'worker' } },
      { name = 'solo', configurations = { 'api' } },
      { name = 'cancelled', configurations = { 'api', 'worker' }, preLaunchTask = 'fail' },
      { name = 'worker_fails', configurations = { 'api', 'bad' } },
      { name = 'api_fails', configurations = { 'bad', 'worker' } },
    },
  },
  ['tasks.json'] = {
    version = '2.0.0',
    tasks = { { label = 'fail', type = 'shell', command = 'exit 3' } },
  },
}
for name, data in pairs(files) do
  local path = vim.fs.joinpath(project, '.vscode', name)
  vim.fn.writefile({ vim.json.encode(data) }, path)
  helpers.trust(path)
end

local file = vim.fs.joinpath(project, 'main.py')
vim.fn.writefile({ 'print(1)' }, file)
vim.cmd.edit(file)
local buf = vim.api.nvim_get_current_buf()
local configs = {}
for _, config in ipairs(bridge.configs(buf)) do
  configs[config.name] = config
end

-- The members that the bridge starts go to dap.run.
local runs = {}
local real_run = dap.run
---@diagnostic disable-next-line: duplicate-set-field
dap.run = function(config, opts)
  table.insert(runs, { config = config, opts = opts })
end

-- Calls the config as nvim-dap does: in a coroutine, before the adapter.
---@param config table
---@return table prepared
local function prepare(config)
  local prepared
  coroutine.wrap(function()
    prepared = config()
  end)()
  helpers.wait_for(function()
    return prepared ~= nil
  end, TASK_TIMEOUT_MS, 'the config did not resolve')
  return prepared
end

---@param prepared table
---@return boolean
local function is_aborted(prepared)
  return prepared[ABORT_FIELD] == dap.ABORT
end

-- Starts the compound as the picker does, and prepares the members that
-- the bridge starts.
---@param name string
---@return table[] members the prepared configs, the first member first
local function start(name)
  runs = {}
  local members = { prepare(configs[name]) }
  for _, run in ipairs(runs) do
    table.insert(members, prepare(run.config))
  end
  return members
end

---@param name string
---@return boolean
local function refused(name)
  notes = {}
  local first = prepare(configs[name])
  if not is_aborted(first) then
    return false
  end
  return vim.iter(notes):any(function(note)
    return note:find(REFUSAL, 1, true) ~= nil
  end)
end

local next_id = 0

---@param config table
---@return table
local function fake_session(config)
  next_id = next_id + 1
  return { id = next_id, config = config, on_close = {} }
end

---@param session table
local function start_session(session)
  dap.sessions()[session.id] = session
  dap.listeners.before.launch[LISTENER_KEY](session, {})
end

---@param session table
local function close_session(session)
  session.closed = true
  dap.sessions()[session.id] = nil
  for _, on_close in pairs(session.on_close) do
    on_close(session)
  end
end

-- Starts the compound again, and ends its members at once, so the next
-- case starts with no state. A refusal fails the spec.
---@param name string
---@param case string
local function assert_free(name, case)
  notes = {}
  local members = start(name)
  local refusal = vim.iter(notes):any(function(note)
    return note:find(REFUSAL, 1, true) ~= nil
  end)
  assert(not refusal, case .. ': the compound is still refused')
  for _, member in ipairs(members) do
    if not is_aborted(member) then
      local session = fake_session(member)
      start_session(session)
      close_session(session)
    end
  end
end

-- A compound that starts is refused until its members run, and while they
-- run. It is free again after the last one ends.
do
  local members = start('both')
  assert(refused('both'), 'starting: no refusal while the members start')
  local api = fake_session(members[1])
  start_session(api)
  assert(refused('both'), 'starting: no refusal while a member has not started')
  local worker = fake_session(members[2])
  start_session(worker)
  assert(refused('both'), 'live: no refusal while the members run')
  close_session(api)
  assert(refused('both'), 'live: no refusal while one member runs')
  close_session(worker)
  assert_free('both', 'after the end')
end

-- A compound of one member: run_last runs the picker entry again.
do
  local members = start('solo')
  assert(refused('solo'), 'solo starting: no refusal')
  local api = fake_session(members[1])
  start_session(api)
  assert(refused('solo'), 'solo live: no refusal')
  close_session(api)
  assert_free('solo', 'solo after the end')
end

-- A compound that the user cancels, or that cannot start, does not hold the
-- guard.
do
  notes = {}
  assert(is_aborted(prepare(configs.cancelled)), 'a failed compound task did not stop it')
  assert_free('cancelled', 'after a failed compound task')
end

-- A member that fails does not release the guard while another member
-- runs. The guard is free after that member ends.
for _, case in ipairs({ 'worker_fails', 'api_fails' }) do
  local members = start(case)
  local live_config
  for _, member in ipairs(members) do
    if not is_aborted(member) then
      live_config = member
    end
  end
  assert(live_config, case .. ': no member was prepared')
  assert(refused(case), case .. ': no refusal while the live member starts')
  local live = fake_session(live_config)
  start_session(live)
  assert(refused(case), case .. ': the failed member released the guard')
  close_session(live)
  assert_free(case, case .. ' after the live member ends')
end

-- The adapter can fail to start with no event of nvim-dap. The timeout ends
-- the start, so the guard is free again.
do
  bridge.set_member_start_timeout_for_test(SHORT_START_TIMEOUT_MS)
  start('both')
  assert(refused('both'), 'timeout: no refusal while the members start')
  helpers.wait_for(function()
    return not refused('both')
  end, TASK_TIMEOUT_MS, 'a start that failed kept the guard')
  bridge.set_member_start_timeout_for_test(nil)
end

dap.run = real_run

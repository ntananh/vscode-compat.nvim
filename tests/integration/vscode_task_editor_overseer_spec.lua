-- A task with ${file} runs on the file of the window where the user starts
-- it, as VS Code uses the active editor at each run. A picker window takes
-- the focus, so the window must be taken before the picker opens, or the
-- task runs on the picker buffer. A rerun takes the window of the second
-- start, not of the first. The tasks run as real processes.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local LABEL = 'Print: Current File'

-- Overseer first: its config runs the setup of the integration module.
require('lazy').load({ plugins = { 'overseer.nvim' } })
local vscode_overseer = require('vscode_compat.integration.overseer')

local root = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(root .. '/.vscode', 'p')
vim.fn.mkdir(root .. '/src', 'p')
local log = root .. '/run.log'
local tasks_path = root .. '/.vscode/tasks.json'
vim.fn.writefile({
  vim.json.encode({
    version = '2.0.0',
    tasks = {
      {
        label = LABEL,
        type = 'process',
        command = '/bin/sh',
        args = { '-c', 'printf "%s\\n" "$1" >> "$2"', 'sh', '${file}', log },
      },
    },
  }),
}, tasks_path)
helpers.trust(tasks_path)

local foo = root .. '/src/Foo.java'
local bar = root .. '/src/Bar.java'
vim.fn.writefile({ 'class Foo {}' }, foo)
vim.fn.writefile({ 'class Bar {}' }, bar)

---@return string[]
local function log_lines()
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

---@param count integer
local function wait_lines(count)
  helpers.wait_for(function()
    return #log_lines() >= count
  end, TASK_TIMEOUT_MS, ('log has not %d lines: %s'):format(count, vim.inspect(log_lines())))
end

-- start with three args, as the picker of the dotfiles calls it after fzf
-- closes, takes the window at the call.
helpers.edit(foo)
local started, start_err
vscode_overseer.start(root, LABEL, function(task, err)
  started, start_err = task, err
end)
assert(started, 'start from Foo.java: ' .. tostring(start_err))
wait_lines(1)
assert(log_lines()[1] == foo, 'start ran on ' .. vim.inspect(log_lines()))

-- pick takes the window before vim.ui.select. The stub moves to a new
-- window, as a picker does, and picks there.
local real_select = vim.ui.select
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.select = function(_, _, on_choice)
  vim.cmd.new()
  on_choice(LABEL)
end
vscode_overseer.pick()
vim.ui.select = real_select
wait_lines(2)
assert(log_lines()[2] == foo, 'pick ran on ' .. vim.inspect(log_lines()))
vim.cmd.close()

-- rerun takes the window of its own key press.
helpers.edit(bar)
vscode_overseer.rerun()
wait_lines(3)
assert(log_lines()[3] == bar, 'rerun ran on ' .. vim.inspect(log_lines()))

-- The generator of :OverseerRun takes the window when Overseer lists the
-- templates, and its builder uses it.
helpers.edit(foo)
local templates = vscode_overseer.provider.generator({ dir = root })
assert(type(templates) == 'table', 'generator: ' .. tostring(templates))
local defn = templates[1].builder()
assert(defn.cmd[5] == foo, ':OverseerRun cmd: ' .. vim.inspect(defn.cmd))

-- :OverseerRun asks with vim.ui.select when there is more than one
-- template. The window must be taken before the picker moves the focus.
vim.fn.writefile({
  vim.json.encode({
    version = '2.0.0',
    tasks = {
      {
        label = LABEL,
        type = 'process',
        command = '/bin/sh',
        args = { '-c', 'printf "%s\\n" "$1" >> "$2"', 'sh', '${file}', log },
      },
      { label = 'other', type = 'process', command = 'true' },
    },
  }),
}, tasks_path)
helpers.trust(tasks_path)
helpers.edit(bar)
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.select = function(items, _, on_choice)
  vim.cmd.new()
  for _, item in ipairs(items) do
    if item.name == LABEL then
      return on_choice(item)
    end
  end
  error('no template ' .. LABEL .. ' in ' .. vim.inspect(items))
end
local run_err_of_template
require('overseer').run_task({}, function(_, err)
  run_err_of_template = err
end)
vim.ui.select = real_select
wait_lines(4)
assert(
  log_lines()[4] == bar,
  ':OverseerRun ran on ' .. vim.inspect(log_lines()) .. ' ' .. tostring(run_err_of_template)
)
vim.cmd.close()

-- A postDebugTask starts when the session closes, from any window, so it
-- gets no editor: its ${file} stops it, as :VscodeValidate reports. It must
-- never run on the file that has the focus at that time.
do
  local dap_bridge = require('vscode_compat.integration.dap_bridge')
  local messages = {}
  local real_notify = vim.notify
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.notify = function(message)
    -- Overseer also notifies when a task ends: keep only the bridge.
    if vim.startswith(message, 'postDebugTask') then
      table.insert(messages, message)
    end
  end
  local session = { on_close = {} }
  dap_bridge.attach_post_debug(session, root, LABEL)
  session.on_close[dap_bridge.LISTENER_KEY]()
  local expected = ('postDebugTask %s: task %s: args: variable ${file} is not supported'):format(
    LABEL,
    LABEL
  )
  local ok = pcall(helpers.wait_for, function()
    return #messages > 0
  end, TASK_TIMEOUT_MS, 'no notice')
  vim.notify = real_notify
  assert(
    ok and vim.deep_equal(messages, { expected }),
    'postDebugTask: ' .. vim.inspect(messages) .. ' log ' .. vim.inspect(log_lines())
  )
  assert(#log_lines() == 4, 'postDebugTask ran on ' .. vim.inspect(log_lines()))

  -- A postDebugTask that starts leaves no global behind.
  local other_session = { on_close = {} }
  dap_bridge.attach_post_debug(other_session, root, 'other')
  other_session.on_close[dap_bridge.LISTENER_KEY]()
  helpers.wait_for(function()
    return vim.iter(require('overseer').list_tasks()):any(function(task)
      return task.name == 'other'
    end)
  end, TASK_TIMEOUT_MS, 'postDebugTask other did not start')
  assert(rawget(_G, '_') == nil, 'postDebugTask set the global _')
end

-- run with no editor has no window, as a preLaunchTask: it stops.
local task, run_err = vscode_overseer.run(root, LABEL)
assert(
  task == nil and run_err == ('task %s: args: variable ${file} is not supported'):format(LABEL),
  'run with no editor: ' .. tostring(run_err)
)

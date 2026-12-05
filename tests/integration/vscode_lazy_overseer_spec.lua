-- The README config loads Overseer on a key or a command, and the Overseer
-- config runs the setup of this module. A picker of the user can load this
-- module before that, as <leader>rr of a custom picker does. If the module
-- then loaded Overseer, the Overseer config would load the module again
-- while it loads, and Lua stops with "loop or previous error". So Overseer
-- loads at the first task, and that task runs.
local helpers = require('helpers')

assert(package.loaded['overseer'] == nil, 'Overseer loaded before the spec')
local ok, runner = pcall(require, 'vscode_compat.integration.overseer')
assert(ok, 'the module did not load: ' .. tostring(runner))
assert(package.loaded['overseer'] == nil, 'the module loaded Overseer')

local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/.vscode', 'p')
local tasks_path = root .. '/.vscode/tasks.json'
vim.fn.writefile({
  '{"version":"2.0.0","tasks":[{"label":"Echo","type":"shell","command":"echo ok"}]}',
}, tasks_path)
helpers.trust(tasks_path)

local started, start_err
runner.start(root, 'Echo', function(task, err)
  started, start_err = task, err
end)
helpers.wait_for(function()
  return started ~= nil or start_err ~= nil
end, 5000, 'start did not call done')
assert(started, 'the task did not start: ' .. tostring(start_err))
helpers.wait_for(function()
  return started:is_complete()
end, 10000, 'the task did not end')
assert(started.status == 'SUCCESS', 'status: ' .. started.status)

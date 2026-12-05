-- The launch input prompts and the serverReadyAction must not need
-- dap_bridge.lua. The bridge is temporary: it holds only the preLaunchTask
-- and the postDebugTask, and it goes when Overseer does this natively. A
-- config with neither task must run with the bridge unavailable.
package.preload['vscode_compat.integration.dap_bridge'] = function()
  error('the bridge was loaded')
end

local helpers = require('helpers')

local TIMEOUT_MS = 5000
local ABORT_FIELD = 'vscode_launch_abort'
local LISTENER_KEY = 'vscode_compat.dap_bridge'
local ANSWER = 'staging'
local READY_LINE = 'Server listening on port 3000'

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local dap_integration = require('vscode_compat.integration.dap')

local notes = {}
vim.notify = function(message)
  table.insert(notes, message)
end

vim.ui.input = function(_, on_confirm)
  on_confirm(ANSWER)
end

local opened = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.open = function(uri)
  table.insert(opened, uri)
  return {}, nil
end

local project = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local launch_path = vim.fs.joinpath(project, '.vscode', 'launch.json')
vim.fn.writefile({
  vim.json.encode({
    version = '0.2.0',
    inputs = { { id = 'env', type = 'promptString', description = 'Env' } },
    configurations = {
      {
        name = 'served',
        type = 'python',
        request = 'launch',
        program = '${file}',
        args = { '${input:env}' },
        serverReadyAction = { action = 'openExternally' },
      },
    },
  }),
}, launch_path)
helpers.trust(launch_path)

local file = vim.fs.joinpath(project, 'main.py')
vim.fn.writefile({ 'print(1)' }, file)
vim.cmd.edit(file)

local config
for _, candidate in ipairs(dap_integration.configs(vim.api.nvim_get_current_buf())) do
  if candidate.name == 'served' then
    config = candidate
  end
end
assert(config, 'the config is not in the list')

local prepared
coroutine.wrap(function()
  prepared = config()
end)()
helpers.wait_for(function()
  return prepared ~= nil
end, TIMEOUT_MS, 'the config did not resolve')

assert(prepared[ABORT_FIELD] ~= dap.ABORT, 'the config aborted: ' .. vim.inspect(notes))
assert(
  vim.deep_equal(prepared.args, { ANSWER }),
  'the input is not in the config: ' .. vim.inspect(prepared.args)
)

-- nvim-dap calls this listener when the session starts, as in the bridge spec.
local session = { id = 1, config = prepared, on_close = {} }
dap.listeners.before.launch[LISTENER_KEY](session, {})
local output_listeners = dap.listeners.after.event_output
local watcher = vim.iter(output_listeners):find(function(key)
  return key:find('server_ready', 1, true) ~= nil
end)
assert(watcher, 'the serverReadyAction watcher did not attach')

output_listeners[watcher](session, { output = READY_LINE .. '\n' })
assert(
  vim.deep_equal(opened, { 'http://localhost:3000' }),
  'the watcher did not react to the line: ' .. vim.inspect(opened)
)

assert(
  package.loaded['vscode_compat.integration.dap_bridge'] == nil,
  'the bridge was loaded by a config with no task'
)

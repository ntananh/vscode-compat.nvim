-- :VscodeValidate checks files, not tasks, so it must not depend on the
-- task integration. The task integration must not reach nvim-dap. The
-- validate module owns the command, and only its bang loads nvim-dap, for
-- the adapter check. A module that cannot load proves each rule. It also
-- records the attempt, as lazy.nvim catches the error of a plugin load and
-- only shows it.
local helpers = require('helpers')

local ADAPTER_ERROR = 'type java has no adapter registered in nvim-dap'
local NO_LOAD = { 'overseer', 'vscode_compat.integration.overseer' }

local load_attempts = {}
for _, module in ipairs(NO_LOAD) do
  package.loaded[module] = nil
  package.preload[module] = function()
    table.insert(load_attempts, module)
    error(module .. ' was loaded by the validate command')
  end
end

local project = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local launch_path = vim.fs.joinpath(project, '.vscode', 'launch.json')
vim.fn.writefile({
  vim.json.encode({
    version = '0.2.0',
    configurations = { { name = 'java_app', type = 'java', request = 'launch' } },
  }),
}, launch_path)
helpers.trust(launch_path)
vim.cmd.cd(project)

-- The command is the one that startup made, not one made here, so a
-- lazy-load trigger that loads Overseer first fails the run below. Startup
-- makes it without the reader of the files: every start of nvim pays for
-- what startup loads.
assert(vim.fn.exists(':VscodeValidate') == 2, 'startup did not create :VscodeValidate')
assert(package.loaded['vscode_compat'] == nil, 'startup loaded the reader of the files')

vim.cmd('VscodeValidate')
assert(#load_attempts == 0, 'no bang loaded ' .. table.concat(load_attempts, ', '))
assert(#vim.fn.getqflist() == 0, 'no bang ' .. vim.inspect(vim.fn.getqflist()))
assert(package.loaded['vscode_compat.integration.dap'] == nil, 'no bang loaded the dap integration')

vim.cmd('VscodeValidate!')
assert(#load_attempts == 0, 'bang loaded ' .. table.concat(load_attempts, ', '))
local items = vim.fn.getqflist()
assert(
  #items == 1 and items[1].type == 'E' and items[1].text:find(ADAPTER_ERROR, 1, true),
  'bang ' .. vim.inspect(items)
)

-- The task integration does not refer to nvim-dap, not even lazily.
local overseer_source = table.concat(
  vim.fn.readfile(
    vim.api.nvim_get_runtime_file('lua/vscode_compat/integration/overseer.lua', false)[1]
  ),
  '\n'
)
for _, name in ipairs({ 'vscode_compat.integration.dap', "require('dap')" }) do
  assert(not overseer_source:find(name, 1, true), 'integration/overseer.lua refers to ' .. name)
end

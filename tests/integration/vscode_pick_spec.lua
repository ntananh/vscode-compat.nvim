-- <leader>rr shows the program of each task in a column on the right, so
-- the user sees what a pick starts before it starts. A task that only runs
-- its dependsOn shows "compound". The items stay labels, so a picker that
-- ignores format_item still works, and the pick still gets a label.
local helpers = require('helpers')

-- Overseer first: its config runs the setup of the integration module.
require('lazy').load({ plugins = { 'overseer.nvim' } })
local vscode_overseer = require('vscode_compat.integration.overseer')

local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/.vscode', 'p')
local tasks_path = root .. '/.vscode/tasks.json'
vim.fn.writefile(
  vim.split(
    [[
{
  "version": "2.0.0",
  "tasks": [
    { "label": "Backend: Run", "type": "shell", "command": "./mvnw spring-boot:run" },
    { "label": "Infra", "type": "shell", "command": "docker compose up" },
    { "label": "Development: Start", "dependsOn": ["Backend: Run", "Infra"] },
    { "label": "Lint", "type": "npm", "script": "lint" }
  ]
}
]],
    '\n'
  ),
  tasks_path
)
helpers.trust(tasks_path)
vim.cmd.cd(vim.fn.fnameescape(root))

local items, opts
local real_select = vim.ui.select
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.select = function(select_items, select_opts, on_choice)
  items, opts = select_items, select_opts
  on_choice(nil)
end
vscode_overseer.pick()
vim.ui.select = real_select

assert(
  vim.deep_equal(items, { 'Backend: Run', 'Infra', 'Development: Start', 'Lint' }),
  'items are not the labels: ' .. vim.inspect(items)
)
assert(opts and type(opts.format_item) == 'function', 'pick gives no format_item')

local lines = vim.tbl_map(opts.format_item, items)
-- The longest label is 18 wide. Two spaces part it from the column.
local expected = {
  'Backend: Run        mvnw',
  'Infra               docker',
  'Development: Start  compound',
  -- A task that cannot run has no column. The pick tells the reason.
  'Lint',
}
assert(vim.deep_equal(lines, expected), 'format_item: ' .. vim.inspect(lines))

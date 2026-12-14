-- A git worktree often links shared files, such as .env or .agent/, to the
-- main checkout. A file tree that opens a link by its target gives a
-- buffer under the main checkout. The task pick, :VscodeValidate and the
-- launch configs then used the .vscode of the main checkout, so a task of
-- the worktree ran in the main checkout. When the file is outside the cwd
-- and the cwd has the .vscode file, the cwd is the project.
local helpers = require('helpers')

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local vscode_overseer = require('vscode_compat.integration.overseer')
local bridge = require('vscode_compat.integration.dap')

local notes = {}
vim.notify = function(message)
  table.insert(notes, message)
end

---A project with one task and one launch config, both named after it.
---@param project string
---@param name string
local function make_project(project, name)
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local files = {
    ['tasks.json'] = {
      version = '2.0.0',
      tasks = { { label = name .. ' task', type = 'shell', command = 'true' } },
    },
    ['launch.json'] = {
      version = '0.2.0',
      configurations = { { name = name .. ' config', type = 'python', request = 'launch' } },
    },
  }
  for file_name, content in pairs(files) do
    local path = vim.fs.joinpath(project, '.vscode', file_name)
    vim.fn.writefile({ vim.json.encode(content) }, path)
    helpers.trust(path)
  end
end

---The labels that the task pick shows for the current buffer.
---@return string[]
local function picked_labels()
  local items = {}
  local real_select = vim.ui.select
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.ui.select = function(select_items, _, on_choice)
    items = select_items
    on_choice(nil)
  end
  vscode_overseer.pick()
  vim.ui.select = real_select
  return items
end

---The names of the launch configs for the current buffer.
---@return string[]
local function config_names()
  return vim.tbl_map(function(config)
    return config.name
  end, bridge.configs(vim.api.nvim_get_current_buf()))
end

---The message of :VscodeValidate for the current buffer.
---@return string
local function validate_message()
  notes = {}
  vim.cmd('VscodeValidate')
  return table.concat(notes, '\n')
end

---Asserts that the three callers use the project of name.
---@param case string
---@param project string
---@param name string
local function assert_project(case, project, name)
  local labels = picked_labels()
  assert(vim.deep_equal(labels, { name .. ' task' }), case .. ' pick: ' .. vim.inspect(labels))
  local configs = config_names()
  assert(
    vim.deep_equal(configs, { name .. ' config' }),
    case .. ' launch: ' .. vim.inspect(configs)
  )
  local message = validate_message()
  local expected = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  assert(message:find(expected, 1, true), case .. ' validate: ' .. message)
end

local base = vim.fn.resolve(vim.fn.tempname())
local main = vim.fs.joinpath(base, 'main')
local worktree = vim.fs.joinpath(base, 'main.feature')
make_project(main, 'main')
make_project(worktree, 'worktree')

local main_env = vim.fs.joinpath(main, '.env')
vim.fn.writefile({ 'A=1' }, main_env)
assert(vim.uv.fs_symlink(main_env, vim.fs.joinpath(worktree, '.env')))
local main_agent = vim.fs.joinpath(main, '.agent')
vim.fn.mkdir(main_agent, 'p')
local main_rules = vim.fs.joinpath(main_agent, 'AGENTS.md')
vim.fn.writefile({ '# rules' }, main_rules)
assert(vim.uv.fs_symlink(main_agent, vim.fs.joinpath(worktree, '.agent')))

vim.cmd.cd(vim.fn.fnameescape(worktree))

-- A linked file and a file in a linked folder, opened by their targets.
vim.cmd.edit(vim.fn.fnameescape(main_env))
assert_project('linked file', worktree, 'worktree')
vim.cmd.edit(vim.fn.fnameescape(main_rules))
assert_project('file in a linked folder', worktree, 'worktree')

-- A file opened by the link path is under the cwd already.
vim.cmd.edit(vim.fn.fnameescape(vim.fs.joinpath(worktree, '.env')))
assert_project('link path', worktree, 'worktree')

-- A project inside the cwd with its own .vscode stays the nearest one.
local nested = vim.fs.joinpath(worktree, 'nested')
make_project(nested, 'nested')
local nested_file = vim.fs.joinpath(nested, 'main.py')
vim.fn.writefile({ 'print(1)' }, nested_file)
vim.cmd.edit(vim.fn.fnameescape(nested_file))
assert_project('nested project', nested, 'nested')

-- A file of another project that the cwd does not link to keeps its own
-- project, as before: only a link of the cwd project moves the search.
local other = vim.fs.joinpath(base, 'other')
make_project(other, 'other')
local other_file = vim.fs.joinpath(other, 'main.py')
vim.fn.writefile({ 'print(1)' }, other_file)
vim.cmd.edit(vim.fn.fnameescape(other_file))
assert_project('other project', other, 'other')

-- In a monorepo with the cwd in a subfolder, a file of a nested project
-- outside the cwd keeps the nested project.
local mono = vim.fs.joinpath(base, 'mono')
make_project(mono, 'mono')
local mono_nested = vim.fs.joinpath(mono, 'nested')
make_project(mono_nested, 'mono nested')
local mono_file = vim.fs.joinpath(mono_nested, 'main.py')
vim.fn.writefile({ 'print(1)' }, mono_file)
local mono_src = vim.fs.joinpath(mono, 'src')
vim.fn.mkdir(mono_src, 'p')
vim.cmd.cd(vim.fn.fnameescape(mono_src))
vim.cmd.edit(vim.fn.fnameescape(mono_file))
assert_project('monorepo subfolder', mono_nested, 'mono nested')

-- With no .vscode in the cwd, the file gives the project, as before.
local empty = vim.fs.joinpath(base, 'empty')
vim.fn.mkdir(empty, 'p')
vim.cmd.cd(vim.fn.fnameescape(empty))
vim.cmd.edit(vim.fn.fnameescape(main_env))
assert_project('cwd with no .vscode', main, 'main')

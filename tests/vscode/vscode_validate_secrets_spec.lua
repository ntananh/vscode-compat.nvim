-- A diagnostic must never show the value of an environment variable: env
-- values often hold tokens and passwords, and :VscodeValidate puts the text
-- in the quickfix list (design, section 5, Diagnostics). The spec puts one
-- sentinel value in each place where an env value can be, in tasks and
-- configs that have problems, and checks that no message has it.
local helpers = require('helpers')
local vscode = require('config.vscode')

local SENTINEL = 'sentinel-7f3a91c2-secret'
-- A name that holds the sentinel in the env of nvim, for ${env:NAME}.
local SENTINEL_NAME = 'VS_SECRET_SENTINEL'

vim.env.SHELL = '/bin/sh'
vim.env[SENTINEL_NAME] = SENTINEL
vim.env.VS_SECRET_UNSET = nil

local project = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')

---@param name string
---@param lines string[]
---@return string path
local function write_file(name, lines)
  local path = vim.fs.joinpath(project, name)
  vim.fn.writefile(lines, path)
  return path
end

-- Env files with the sentinel as a value, and a line that no parser
-- accepts, because a parse error is where a value can leak.
local env_lines = {
  'TOKEN=' .. SENTINEL,
  'QUOTED="' .. SENTINEL,
  SENTINEL .. ' no equals sign',
  'export ' .. SENTINEL,
}
local java_env = write_file('java.env', env_lines)
local python_env = write_file('python.env', env_lines)

local env_ref = '${env:' .. SENTINEL_NAME .. '}'
local secret_env = { TOKEN = SENTINEL, FROM_ENV = env_ref }

local tasks = {
  -- Each task has the sentinel in its env, and a problem.
  {
    label = 'unset',
    type = 'shell',
    command = 'echo ${env:VS_SECRET_UNSET} ' .. env_ref,
    options = { env = secret_env },
  },
  {
    label = 'missing_dependency',
    type = 'shell',
    command = 'echo ' .. env_ref,
    args = { env_ref },
    options = { env = secret_env, cwd = env_ref },
    dependsOn = { 'ghost' },
  },
  {
    label = 'bad_variable',
    type = 'process',
    command = env_ref,
    args = { '${command:x}', env_ref },
    options = { env = secret_env },
  },
  {
    label = 'bad_input',
    type = 'shell',
    command = 'echo ${input:ghost} ' .. env_ref,
    options = { env = secret_env },
  },
  {
    label = 'bad_env_type',
    type = 'shell',
    command = 'true',
    options = { env = { TOKEN = SENTINEL, BAD = { SENTINEL } } },
  },
  {
    label = 'npm_task',
    type = 'npm',
    script = env_ref,
    options = { env = secret_env },
  },
}

local configurations = {
  {
    name = 'java_bad_env',
    type = 'java',
    request = 'launch',
    env = secret_env,
    envFile = { java_env, vim.fs.joinpath(project, 'absent.env') },
    preLaunchTask = 'missing_dependency',
  },
  {
    name = 'python_bad_env',
    type = 'python',
    request = 'launch',
    env = secret_env,
    envFile = python_env,
    postDebugTask = 'bad_input',
  },
  {
    name = 'unknown_type',
    type = 'nosuch',
    request = 'launch',
    env = secret_env,
    args = { env_ref },
  },
  {
    name = 'empty_port',
    type = 'python',
    request = 'attach',
    env = secret_env,
    port = '${env:VS_SECRET_UNSET}',
  },
  {
    name = 'bad_ready',
    type = 'node',
    request = 'launch',
    env = secret_env,
    serverReadyAction = { pattern = '(?<=' .. SENTINEL .. ')', uriFormat = env_ref },
  },
  {
    name = 'bad_variable',
    type = 'node',
    request = 'launch',
    env = { TOKEN = SENTINEL, X = '${command:x}' },
  },
}

for name, data in pairs({
  ['tasks.json'] = { version = '2.0.0', tasks = tasks },
  ['launch.json'] = { version = '0.2.0', configurations = configurations },
}) do
  local path = vim.fs.joinpath(project, '.vscode', name)
  vim.fn.writefile({ vim.json.encode(data) }, path)
  helpers.trust(path)
end

local diagnostics = {}
vim.list_extend(diagnostics, vscode.validate(project))
vim.list_extend(
  diagnostics,
  vscode.validate_launch(project, {
    has_adapter = function()
      return false
    end,
  })
)

-- Each task and config must have a problem, so the check sees real messages.
local labels = {}
for _, diagnostic in ipairs(diagnostics) do
  labels[diagnostic.label or ''] = true
end
for _, item in ipairs(vim.list_extend(vim.deepcopy(tasks), configurations)) do
  local label = item.label or item.name
  assert(labels[label], label .. ' has no diagnostic: ' .. vim.inspect(diagnostics))
end

local leaks = vim.tbl_filter(function(diagnostic)
  return diagnostic.message:find(SENTINEL, 1, true) ~= nil
end, diagnostics)
assert(#leaks == 0, 'a diagnostic shows an env value:\n' .. vim.inspect(leaks))

-- The same problems on the start path go to vim.notify.
local notes = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.notify = function(message)
  table.insert(notes, tostring(message))
end
require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local vscode_overseer = require('config.vscode.integration.overseer')
for _, item in ipairs(tasks) do
  vscode_overseer.start(project, item.label, function(task, err)
    if task then
      task:stop()
    end
    if err then
      vim.notify(err)
    end
  end)
end
local bridge = require('config.vscode.integration.dap')
vim.cmd.edit(vim.fs.joinpath(project, 'main.py'))
for _, config in ipairs(bridge.configs(vim.api.nvim_get_current_buf())) do
  coroutine.wrap(function()
    config()
  end)()
end
vim.wait(2000, function()
  return #notes >= #tasks + #configurations
end, 50)
assert(#notes > 0, 'the start path gave no message')
for _, note in ipairs(notes) do
  assert(not note:find(SENTINEL, 1, true), 'a start message shows an env value: ' .. note)
end

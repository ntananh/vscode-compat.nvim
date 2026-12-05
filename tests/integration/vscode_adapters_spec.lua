-- A launch.json type maps to the adapter that nvim-dap runs it with. A type
-- with no adapter must stop the launch with the reason. Only the Java
-- debugger reads envFile: the other adapters read it themselves, so their
-- field must stay as it is.
-- The plugin spec registers the adapters of js-debug and dap-python in its
-- config, so this loads the same wiring as the editor.
require('lazy').load({ plugins = { 'nvim-dap' } })
local dap = require('dap')
local adapters = require('config.vscode.adapters')

local LAUNCH_NAME = 'Run app'

---@param config table
---@return table
local function launch_config(config)
  return vim.tbl_extend('keep', config, { name = LAUNCH_NAME, request = 'launch' })
end

---@param config table
---@return table
local function resolved(config)
  local result, err = adapters.resolve('/unused', config)
  assert(result, 'resolve failed: ' .. tostring(err))
  return result
end

---@param err string?
---@param expected string
---@param label string
local function assert_error(err, expected, label)
  assert(err, label .. ' gave no error')
  assert(err == expected, ('%s gave %q, wanted %q'):format(label, err, expected))
end

---@param lines string[]
---@return string path
local function write_env_file(lines)
  local path = vim.fn.tempname()
  vim.fn.writefile(lines, path)
  return path
end

---@param actual any
---@param expected any
---@param label string
local function assert_equal(actual, expected, label)
  assert(
    vim.deep_equal(actual, expected),
    ('%s: got %s, wanted %s'):format(label, vim.inspect(actual), vim.inspect(expected))
  )
end

-- Each type goes to its adapter. A JS type goes unchanged: js/debug.lua
-- registers node and chrome with an enrich_config that renames them.
local ADAPTER_OF_TYPE = {
  java = 'java',
  python = 'python',
  debugpy = 'python',
  ['pwa-node'] = 'pwa-node',
  ['pwa-chrome'] = 'pwa-chrome',
  node = 'node',
  chrome = 'chrome',
}
for vscode_type, adapter in pairs(ADAPTER_OF_TYPE) do
  local result = resolved(launch_config({ type = vscode_type, program = 'x' }))
  assert_equal(result.type, adapter, vscode_type .. ' adapter')
  assert_equal(result.program, 'x', vscode_type .. ' keeps the other fields')
  assert_equal(result.name, LAUNCH_NAME, vscode_type .. ' keeps the name')
end

-- A registry type that nvim-dap does not know would fail at the start of
-- the session. js/debug.lua and dap-python own these names, so a drift
-- fails here. The java adapter is not checked: nvim-jdtls registers it
-- when the first Java buffer starts the server.
for vscode_type, adapter in pairs(ADAPTER_OF_TYPE) do
  if adapter ~= 'java' then
    assert(
      dap.adapters[adapter],
      ('nvim-dap has no adapter %s for type %s'):format(adapter, vscode_type)
    )
  end
end

-- An unknown type, and a config with no type.
local unknown, unknown_err = adapters.resolve('/unused', launch_config({ type = 'go' }))
assert(unknown == nil, 'unknown type gave a config')
assert_error(unknown_err, 'launch Run app: type go has no debug adapter here', 'unknown type')
local _, missing_err = adapters.resolve('/unused', launch_config({}))
assert_error(missing_err, 'launch Run app: type is missing', 'missing type')

-- The caller keeps its table, also when the transform changes the config.
local env_file = write_env_file({ 'FROM_FILE=1' })
local input = launch_config({ type = 'debugpy', env = { A = '1' }, args = { 'x' } })
local snapshot = vim.deepcopy(input)
resolved(input)
assert_equal(input, snapshot, 'python input')
local java_input = launch_config({ type = 'java', env = { A = '1' }, envFile = env_file })
local java_snapshot = vim.deepcopy(java_input)
resolved(java_input)
assert_equal(java_input, java_snapshot, 'java input')

-- The rules of envFile follow microsoft/vscode-java-debug, see adapters.lua.
local function java_env(config)
  return resolved(launch_config(vim.tbl_extend('force', { type = 'java' }, config)))
end

-- The file wins over env, as in VS Code: it spreads the file after env.
-- Other env names stay. envFile leaves the config.
local result = java_env({
  env = { SHARED = 'from env', ONLY_ENV = 'e' },
  envFile = write_env_file({ 'SHARED=from file', 'ONLY_FILE=f' }),
})
assert_equal(result.env, { SHARED = 'from file', ONLY_ENV = 'e', ONLY_FILE = 'f' }, 'precedence')
assert_equal(result.envFile, nil, 'envFile is removed')

-- A list reads in order: a later file wins over an earlier one.
local first = write_env_file({ 'A=first', 'B=first' })
local second = write_env_file({ 'B=second' })
result = java_env({ envFile = { first, second } })
assert_equal(result.env, { A = 'first', B = 'second' }, 'file list')

-- A missing file is no error: the launch goes on with env as it is. An
-- empty result is an object, as a JSON {} and not a [].
result = java_env({ env = { A = '1' }, envFile = '/nonexistent/dir/.env' })
assert_equal(result.env, { A = '1' }, 'missing file keeps env')
result = java_env({ envFile = '/nonexistent/dir/.env' })
assert_equal(vim.json.encode(result.env), '{}', 'empty env is an object')
result = java_env({ envFile = { '/nonexistent/.env', first } })
assert_equal(result.env, { A = 'first', B = 'first' }, 'missing file in a list')

-- A path that exists but cannot be read as a file stops the launch.
local directory = vim.fn.tempname()
vim.fn.mkdir(directory, 'p')
local bad, bad_err =
  adapters.resolve('/unused', launch_config({ type = 'java', envFile = directory }))
assert(bad == nil, 'unreadable file gave a config')
assert_error(
  bad_err,
  ('launch Run app: cannot load environment file %s'):format(directory),
  'unreadable file'
)

-- A relative path resolves against the working directory of the process,
-- as fs.existsSync does in VS Code, not against root.
local relative_dir = vim.fn.tempname()
local other_dir = vim.fn.tempname()
vim.fn.mkdir(relative_dir, 'p')
vim.fn.mkdir(other_dir, 'p')
vim.fn.writefile({ 'REL=1' }, vim.fs.joinpath(relative_dir, 'rel.env'))
local old_cwd = vim.fn.getcwd()
vim.fn.chdir(relative_dir)
result = java_env({ envFile = 'rel.env' })
assert_equal(result.env, { REL = '1' }, 'relative path in cwd')
vim.fn.chdir(other_dir)
result = java_env({ envFile = 'rel.env' })
assert_equal(result.env, vim.empty_dict(), 'relative path outside cwd is a missing file')
vim.fn.chdir(old_cwd)

-- Parse rules of the dotenv package that VS Code uses (v17).
local function parse(lines)
  return java_env({ envFile = write_env_file(lines) }).env
end
assert_equal(parse({ '# comment', '', '   ', 'A=1' }), { A = '1' }, 'comments and empty lines')
assert_equal(parse({ 'export A=1', 'export   B = 2' }), { A = '1', B = '2' }, 'export')
assert_equal(parse({ 'A=b=c=d' }), { A = 'b=c=d' }, 'equals in a value')
assert_equal(parse({ '  A  =  spaced value  ' }), { A = 'spaced value' }, 'whitespace')
assert_equal(parse({ 'A=value # comment' }), { A = 'value' }, 'comment after an unquoted value')
assert_equal(parse({ 'A=va#lue' }), { A = 'va' }, 'hash in an unquoted value')
assert_equal(parse({ 'A: colon value' }), { A = 'colon value' }, 'colon separator')
assert_equal(parse({ 'A=' }), { A = '' }, 'empty value')
assert_equal(parse({ 'A=1', 'A=2' }), { A = '2' }, 'last duplicate wins')
assert_equal(parse({ 'not a pair', 'A=1' }), { A = '1' }, 'a bad line is skipped')
assert_equal(parse({ [[A="x # y" # note]] }), { A = 'x # y' }, 'hash in double quotes')
assert_equal(
  parse({ [[A='it is']], 'B=`tick`' }),
  { A = 'it is', B = 'tick' },
  'single quotes and backticks'
)
assert_equal(
  parse({ [[A="line1\nline2"]] }),
  { A = 'line1\nline2' },
  'newline escape in double quotes'
)
assert_equal(
  parse({ [[A='line1\nline2']] }),
  { A = [[line1\nline2]] },
  'no escape in single quotes'
)
assert_equal(
  parse({ 'A="one', 'two"', 'B=3' }),
  { A = 'one\ntwo', B = '3' },
  'multiline quoted value'
)
assert_equal(parse({ [[A="unclosed]] }), { A = '"unclosed' }, 'unclosed quote stays')
assert_equal(parse({ 'A=${B}' }), { A = '${B}' }, 'no expansion')
assert_equal(parse({ '\239\187\191A=1' }), { A = '1' }, 'BOM')

-- The Python debugger of VS Code reads envFile in the extension, not in
-- debugpy: env wins over the file, and a missing file adds nothing. dap-python
-- reads it with the file winning, so the file is merged here and envFile is
-- pointed at an empty file. These tests run dap-python after the transform.
local project = vim.fn.tempname()
vim.fn.mkdir(project, 'p')

---@param config table
---@return table config as the debug adapter gets it
local function python_session(config)
  local dap_config = assert(adapters.resolve(project, launch_config(config)))
  local session_config
  dap.adapters.python(function(adapter)
    adapter.enrich_config(dap_config, function(enriched)
      session_config = enriched
    end)
  end, dap_config)
  return session_config
end

local env_vars = python_session({
  type = 'python',
  env = { SHARED = 'from env', ONLY_ENV = 'e' },
  envFile = write_env_file({ 'SHARED=from file', 'ONLY_FILE=f' }),
}).env
assert_equal(env_vars, { SHARED = 'from env', ONLY_ENV = 'e', ONLY_FILE = 'f' }, 'python env wins')

-- Without envFile VS Code reads python.envFile, which is
-- ${workspaceFolder}/.env by default. An empty string turns it off.
vim.fn.writefile({ 'DEFAULT_FILE=1' }, vim.fs.joinpath(project, '.env'))
env_vars = python_session({ type = 'debugpy' }).env
assert_equal(env_vars, { DEFAULT_FILE = '1' }, 'python default .env of the project')
env_vars = python_session({ type = 'python', envFile = '' }).env
assert(vim.tbl_isempty(env_vars), 'python empty envFile reads no file')
env_vars = python_session({ type = 'python', envFile = '/nonexistent/.env' }).env
assert(vim.tbl_isempty(env_vars), 'python missing file adds nothing')

-- The syntax of the Python extension, not of dotenv: no export, ${NAME} is
-- replaced, and the empty value stays.
local parse_file = write_env_file({
  'export SKIPPED=1',
  'EMPTY=',
  'QUOTED="a\\nb"',
  'BASE=${HOME}/x',
  'REF=${BASE}/y',
  'UNKNOWN=${NO_SUCH_VAR_FOR_TEST}',
  'ESCAPED=\\${HOME}',
})
env_vars = python_session({ type = 'python', envFile = parse_file }).env
assert_equal(env_vars, {
  EMPTY = '',
  QUOTED = 'a\nb',
  BASE = vim.env.HOME .. '/x',
  REF = vim.env.HOME .. '/x/y',
  UNKNOWN = '',
  ESCAPED = '${HOME}',
}, 'python env file syntax')

-- VS Code sets cwd to the workspace folder when the config has none.
local python_cwd = python_session({ type = 'python' }).cwd
assert_equal(python_cwd, project, 'python default cwd')
python_cwd = python_session({ type = 'python', cwd = '/elsewhere' }).cwd
assert_equal(python_cwd, '/elsewhere', 'python cwd is kept')

-- Python attach has no envFile rule in VS Code.
local attach = assert(adapters.resolve(project, {
  name = 'a',
  type = 'python',
  request = 'attach',
  connect = { port = 1 },
}))
assert_equal(attach.cwd, nil, 'attach gets no cwd')
assert_equal(attach.envFile, nil, 'attach gets no envFile')

-- js-debug reads envFile itself, and env wins there too. The field stays.
local js_file = write_env_file({ 'FROM_FILE=1' })
result = resolved(launch_config({ type = 'pwa-node', envFile = { js_file } }))
assert_equal(result.envFile, { js_file }, 'node envFile')
assert_equal(result.env, nil, 'node gets no env')

-- js-debug resolves ${workspaceFolder} in its defaults (cwd and outFiles)
-- only when the config has __workspaceFolder. Without it, a launch cwd
-- becomes the home folder and the default outFiles are dropped.
for _, node_type in ipairs({ 'pwa-node', 'node' }) do
  result = assert(adapters.resolve(project, launch_config({ type = node_type })))
  assert_equal(result.__workspaceFolder, project, node_type .. ' workspace folder')
end
result = assert(
  adapters.resolve(project, launch_config({ type = 'pwa-node', __workspaceFolder = '/own' }))
)
assert_equal(result.__workspaceFolder, '/own', 'node workspace folder is kept')
result = assert(adapters.resolve(project, launch_config({ type = 'pwa-chrome' })))
assert_equal(result.__workspaceFolder, nil, 'chrome is not changed')

-- Only a Java envFile that is missing is reported, in the order of the list.
-- A file that exists, a field of another type and a config with no envFile
-- give nothing.
local present_file = write_env_file({ 'A=1' })
local absent_one = vim.fn.tempname() .. '-one'
local absent_two = vim.fn.tempname() .. '-two'
local java_adapter = require('config.vscode.adapters.java')
assert_equal(
  java_adapter.missing_env_files({ envFile = { absent_one, present_file, absent_two } }),
  { absent_one, absent_two },
  'missing list'
)
assert_equal(
  java_adapter.missing_env_files({ envFile = absent_one }),
  { absent_one },
  'missing string'
)
assert_equal(java_adapter.missing_env_files({ envFile = present_file }), {}, 'present file')
assert_equal(
  java_adapter.missing_env_files({ envFile = { 5, absent_one } }),
  { absent_one },
  'list with a non-string'
)
assert_equal(java_adapter.missing_env_files({ envFile = 5 }), {}, 'envFile of another type')
assert_equal(java_adapter.missing_env_files({}), {}, 'no envFile')
assert_equal(java_adapter.missing_env_files({ envFile = '' }), {}, 'empty envFile')

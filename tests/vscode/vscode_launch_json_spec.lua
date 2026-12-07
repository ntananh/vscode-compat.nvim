-- .vscode/launch.json is read as VS Code reads it: the block of this OS is
-- laid over each configuration, the variables are expanded with the file of
-- the window, and a wrong configuration gets its own error, so the others
-- stay usable.
local helpers = require('helpers')
local launch = require('vscode_compat.launch')

local OS_KEY = ({ Darwin = 'osx', Linux = 'linux' })[vim.uv.os_uname().sysname]
assert(OS_KEY, 'this spec runs on macOS and Linux only')
local OTHER_OS_KEY = OS_KEY == 'osx' and 'linux' or 'osx'

vim.env.LAUNCH_SPEC_PORT = '9229'

---@param text string
---@param trust boolean?
---@return string project
local function make_project(text, trust)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'launch.json')
  vim.fn.writefile(vim.split(text, '\n'), path)
  if trust ~= false then
    helpers.trust(path)
  end
  return project
end

---@param configurations table[]
---@return string project
local function make_configurations(configurations)
  return make_project(vim.json.encode({ version = '0.2.0', configurations = configurations }))
end

---@param configuration table
---@param editor vscode_variables.Editor?
---@return vscode_launch.LaunchConfig
local function read_one(configuration, editor)
  local file, err = launch.read(make_configurations({ configuration }), editor or {})
  assert(file, 'read failed: ' .. tostring(err))
  assert(#file.configurations == 1, 'expected one configuration')
  return file.configurations[1]
end

---@param err string?
---@param expected string
---@param label string
local function assert_error(err, expected, label)
  assert(err == expected, ('%s: expected "%s", got "%s"'):format(label, expected, tostring(err)))
end

local GOOD = { name = 'Run', type = 'node', request = 'launch', program = 'main.js' }

-- A missing file is no launch configuration. An untrusted one must stop.
local file, err = launch.read(vim.fn.resolve(vim.fn.tempname()), {})
assert(file == nil and err == nil, 'a missing file gives nil and no error')

local untrusted = make_project('{"configurations": []}', false)
file, err = launch.read(untrusted, {})
assert(file == nil, 'an untrusted file must not be read')
assert(err and err:find('not trusted', 1, true), 'untrusted error: ' .. tostring(err))

-- File-level errors.
local launch_path = function(project)
  return vim.fs.joinpath(project, '.vscode', 'launch.json')
end
local bad_json = make_project('{"configurations": [')
file, err = launch.read(bad_json, {})
assert(file == nil and err and err:find('not valid JSON', 1, true), 'bad JSON: ' .. tostring(err))

local not_object = make_project('[]')
file, err = launch.read(not_object, {})
assert(
  file == nil and err and err:find('must hold a JSON object', 1, true),
  'bad shape: ' .. tostring(err)
)

local not_list = make_project('{"configurations": {"name": "x"}}')
file, err = launch.read(not_list, {})
assert_error(
  err,
  launch_path(not_list) .. ': configurations must be a list',
  'configurations not a list'
)
assert(file == nil)

local compounds_not_list = make_project('{"configurations": [], "compounds": 3}')
file, err = launch.read(compounds_not_list, {})
assert_error(
  err,
  launch_path(compounds_not_list) .. ': compounds must be a list',
  'compounds not a list'
)

-- No configurations field is an empty list. Compounds stay as written.
local bare = make_project('{"compounds": [{"name": "both", "configurations": ["a", "b"]}]}')
file, err = launch.read(bare, {})
assert(file and not err, 'a file with only compounds')
assert(#file.configurations == 0)
assert(#file.compounds == 1 and file.compounds[1].name == 'both', 'compounds are kept raw')

local no_compounds = make_configurations({ GOOD })
file = assert(launch.read(no_compounds, {}))
assert(vim.islist(file.compounds) and #file.compounds == 0, 'compounds default to an empty list')

-- Each wrong configuration has its own error and the others stay.
local mixed = make_configurations({
  GOOD,
  { name = 'NoType', request = 'launch' },
  { name = 'Good2', type = 'node', request = 'attach', port = 1 },
  { name = 'BadRequest', type = 'node', request = 'run' },
  { type = 'node', request = 'launch' },
  { name = 'NoRequest', type = 'node' },
  { name = 'NumType', type = 5, request = 'launch' },
  { name = 3, type = 'node', request = 'launch' },
  ---@diagnostic disable-next-line: assign-type-mismatch
  'text',
})
file = assert(launch.read(mixed, {}))
local by_index = file.configurations
assert(#by_index == 9, 'all configurations are listed, in file order')
assert(by_index[1].name == 'Run' and by_index[1].err == nil and by_index[1].config)
assert_error(by_index[2].err, 'launch NoType: type must be a string', 'missing type')
assert(by_index[2].config == nil, 'a wrong configuration has no config')
assert(
  by_index[3].err == nil and by_index[3].config.port == 1,
  'a later good configuration is not affected'
)
assert_error(
  by_index[4].err,
  "launch BadRequest: request must be 'launch' or 'attach'",
  'wrong request'
)
assert_error(by_index[5].err, 'launch configurations[5]: name must be a string', 'missing name')
assert_error(by_index[6].err, 'launch NoRequest: request must be a string', 'missing request')
assert_error(by_index[7].err, 'launch NumType: type must be a string', 'type not a string')
assert_error(
  by_index[8].err,
  'launch configurations[8]: name must be a string',
  'name not a string'
)
assert_error(by_index[9].err, 'launch configurations[9]: must be an object', 'entry not an object')

-- A null field is a missing field.
local nulled = read_one({ name = 'Null', type = 'node', request = 'launch', cwd = vim.NIL })
assert(nulled.err == nil and nulled.config.cwd == nil, 'null is a missing field')

-- Platform block: shallow merge, presentation one level deeper, and no
-- platform keys left.
local platform = read_one({
  name = 'Plat',
  type = 'node',
  request = 'launch',
  program = 'base.js',
  env = { A = '1', B = '2' },
  presentation = { group = 'g', order = 1 },
  windows = { program = 'windows.js' },
  [OTHER_OS_KEY] = { program = 'other.js' },
  [OS_KEY] = {
    program = 'os.js',
    env = { A = '3' },
    presentation = { order = 2 },
    extra = true,
  },
})
assert(platform.err == nil, tostring(platform.err))
assert(platform.config.program == 'os.js', 'the block of this OS wins')
assert(vim.deep_equal(platform.config.env, { A = '3' }), 'env is replaced, not merged')
assert(
  vim.deep_equal(platform.config.presentation, { group = 'g', order = 2 }),
  'presentation merges one level'
)
assert(platform.config.extra == true)
for _, key in ipairs({ 'windows', 'osx', 'linux' }) do
  assert(platform.config[key] == nil, key .. ' must be removed')
end

local other_only = read_one({
  name = 'OtherOnly',
  type = 'node',
  request = 'launch',
  program = 'base.js',
  [OTHER_OS_KEY] = { program = 'other.js' },
})
assert(other_only.config.program == 'base.js', 'a block of another OS has no effect')
assert(other_only.config[OTHER_OS_KEY] == nil, 'a block of another OS is removed')

local bad_block = read_one({
  name = 'BadBlock',
  type = 'node',
  request = 'launch',
  [OS_KEY] = 'x',
})
assert_error(
  bad_block.err,
  ('launch BadBlock: %s must be an object'):format(OS_KEY),
  'platform block not an object'
)

-- The block can change a field that the checks read.
local block_request = read_one({
  name = 'BlockRequest',
  type = 'node',
  request = 'launch',
  [OS_KEY] = { request = 'attach' },
})
assert(block_request.config.request == 'attach', 'checks run after the block is applied')

-- Nested expansion with a dotted field path in the error.
local nested = read_one({
  name = 'Nested',
  type = 'node',
  request = 'launch',
  cwd = '${workspaceFolder}/app',
  args = { '--port', '${env:LAUNCH_SPEC_PORT}' },
  env = { PORT = '${env:LAUNCH_SPEC_PORT}', ['${file}'] = 'key stays' },
  count = 3,
})
assert(nested.err == nil, tostring(nested.err))
assert(nested.config.args[2] == '9229', 'a string in a list is expanded')
assert(nested.config.env.PORT == '9229', 'a string in an object is expanded')
assert(nested.config.env['${file}'] == 'key stays', 'a key is not expanded')
assert(nested.config.count == 3, 'a number stays')
assert(nested.config.cwd:match('/app$') and not nested.config.cwd:find('${', 1, true))

local nested_err = read_one({
  name = 'NestedErr',
  type = 'node',
  request = 'launch',
  env = { PORT = '${selectedText}' },
})
assert_error(
  nested_err.err,
  'launch NestedErr: configurations[1].env.PORT: variable ${selectedText} is not supported',
  'nested unsupported'
)
assert(nested_err.config == nil)

-- An input is asked when the config is picked, so the list keeps the config.
local asks = read_one({
  name = 'Asks',
  type = 'node',
  request = 'launch',
  env = { PORT = '${input:port}' },
})
assert(asks.err == nil, tostring(asks.err))
assert(vim.deep_equal(asks.input_ids, { 'port' }), vim.inspect(asks.input_ids))
assert(asks.config == nil, 'a config with an unanswered input is ready')

local list_err = read_one({
  name = 'ListErr',
  type = 'node',
  request = 'launch',
  args = { 'a', '${command:pick}' },
})
assert_error(
  list_err.err,
  'launch ListErr: configurations[1].args[2]: variable ${command:pick} is not supported',
  'list unsupported'
)

-- A variable of the window: with no file it stops, with a file it expands.
local without_file = read_one({
  name = 'NoFile',
  type = 'node',
  request = 'launch',
  program = '${file}',
})
assert_error(
  without_file.err,
  'launch NoFile: configurations[1].program: variable ${file} needs a file in the window',
  'file variable with no file'
)

local FILE_VARIABLES = {
  '${file}',
  '${fileBasename}',
  '${fileBasenameNoExtension}',
  '${fileDirname}',
  '${fileDirnameBasename}',
  '${fileExtname}',
  '${relativeFile}',
  '${relativeFileDirname}',
  '${fileWorkspaceFolder}',
  '${lineNumber}',
  '${fileWorkspaceFolderBasename}',
  '${columnNumber}',
}

---@param project string
---@param editor vscode_variables.Editor
---@return string[] values
local function expand_file_variables(project, editor)
  local read_file = assert(launch.read(project, editor))
  local configuration = read_file.configurations[1]
  assert(configuration.err == nil, tostring(configuration.err))
  return configuration.config.args
end

local file_project = make_configurations({
  { name = 'WithFile', type = 'node', request = 'launch', args = FILE_VARIABLES },
})
assert(
  vim.deep_equal(
    expand_file_variables(
      file_project,
      { file = file_project .. '/src/main.test.js', line = 12, column = 7 }
    ),
    {
      file_project .. '/src/main.test.js',
      'main.test.js',
      'main.test',
      file_project .. '/src',
      'src',
      '.js',
      'src/main.test.js',
      'src',
      file_project,
      '12',
      vim.fs.basename(file_project),
      '7',
    }
  ),
  'file variables of a file in the root'
)

-- A file in the root has "." as the relative folder, as VS Code gives.
local at_root =
  expand_file_variables(file_project, { file = file_project .. '/.env', line = 1, column = 1 })
assert(at_root[6] == '', 'a file that starts with a dot has no extension')
assert(at_root[7] == '.env' and at_root[8] == '.', 'a file in the root')

-- A file outside the root has a relative path with "..", as VS Code gives.
-- It has no workspace folder, so ${fileWorkspaceFolder} and its basename
-- stop the config, as VS Code throws (variableResolver.ts, line 145). A
-- start with the root of the config must not get a folder that is not the
-- folder of the file.
local outside_project = make_configurations({
  {
    name = 'Relative',
    type = 'node',
    request = 'launch',
    args = { '${relativeFile}', '${relativeFileDirname}' },
  },
  { name = 'Folder', type = 'node', request = 'launch', args = { '${fileWorkspaceFolder}' } },
  {
    name = 'FolderBasename',
    type = 'node',
    request = 'launch',
    args = { '${fileWorkspaceFolderBasename}' },
  },
})
local outside_file =
  assert(launch.read(outside_project, { file = '/elsewhere/a/notes.md', line = 3, column = 1 }))
local relative = outside_file.configurations[1]
assert(relative.err == nil, 'relative outside: ' .. tostring(relative.err))
assert(
  relative.config.args[1]:match('^%.%./')
    and relative.config.args[1]:match('/elsewhere/a/notes%.md$'),
  'relativeFile outside: ' .. relative.config.args[1]
)
assert(
  relative.config.args[2]:match('^%.%./') and relative.config.args[2]:match('/elsewhere/a$'),
  'relativeFileDirname outside: ' .. relative.config.args[2]
)
for index, name in ipairs({ 'fileWorkspaceFolder', 'fileWorkspaceFolderBasename' }) do
  local err = outside_file.configurations[index + 1].err
  assert(
    err and err:find('${' .. name .. '} needs a file in the project folder', 1, true),
    name .. ' outside: ' .. tostring(err)
  )
end

-- A line variable needs a line.
local no_line = launch.read(file_project, { file = file_project .. '/notes.md' })
assert(
  ---@diagnostic disable-next-line: need-check-nil
  no_line.configurations[1].err:find('${lineNumber} needs a line in the window', 1, true),
  'lineNumber with no line'
)

-- A column variable needs a column.
local no_column = launch.read(file_project, { file = file_project .. '/notes.md', line = 3 })
assert(
  ---@diagnostic disable-next-line: need-check-nil
  no_column.configurations[1].err:find('${columnNumber} needs a column in the window', 1, true),
  'columnNumber with no column'
)

-- Other editor variables stay unsupported, also with a file.
local selected = read_one({
  name = 'Selected',
  type = 'node',
  request = 'launch',
  program = '${selectedText}',
}, { file = '/work/a.js', line = 1 })
assert_error(
  selected.err,
  'launch Selected: configurations[1].program: variable ${selectedText} is not supported',
  'selectedText'
)

-- A duplicate name: the second configuration gets the error.
local duplicates = make_configurations({
  GOOD,
  { name = 'Run', type = 'node', request = 'launch' },
  { name = 'Other', type = 'node', request = 'launch' },
})
file = assert(launch.read(duplicates, {}))
assert(file.configurations[1].err == nil and file.configurations[1].config, 'the first stays')
assert_error(
  file.configurations[2].err,
  'launch Run is in launch.json more than once',
  'duplicate name'
)
assert(file.configurations[2].config == nil)
assert(file.configurations[3].err == nil)

-- The tasks of a configuration move out of config.
local tasks = read_one({
  name = 'Tasks',
  type = 'node',
  request = 'launch',
  preLaunchTask = 'build',
  postDebugTask = 'clean ${workspaceFolder}',
})
assert(tasks.err == nil, tostring(tasks.err))
assert(tasks.pre_launch_task == 'build')
assert(tasks.post_debug_task:match('^clean /') and not tasks.post_debug_task:find('${', 1, true))
assert(
  tasks.config.preLaunchTask == nil and tasks.config.postDebugTask == nil,
  'tasks leave config'
)

local no_tasks = read_one(GOOD)
assert(no_tasks.pre_launch_task == nil and no_tasks.post_debug_task == nil)

local bad_pre = read_one({ name = 'BadPre', type = 'node', request = 'launch', preLaunchTask = 5 })
assert_error(
  bad_pre.err,
  'launch BadPre: preLaunchTask must be a string',
  'preLaunchTask not a string'
)
assert(bad_pre.config == nil)

local bad_post =
  read_one({ name = 'BadPost', type = 'node', request = 'launch', postDebugTask = { 'x' } })
assert_error(
  bad_post.err,
  'launch BadPost: postDebugTask must be a string',
  'postDebugTask not a string'
)

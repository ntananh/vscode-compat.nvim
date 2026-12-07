-- :VscodeValidate lists each task of tasks.json that cannot run here, and
-- each ${env:NAME} that is not set. VS Code gives an empty string for an
-- unset name, and so does a run here, so a typo in a name only shows here.
local helpers = require('helpers')
local vscode = require('vscode_compat')

vim.env.SHELL = '/bin/sh'
vim.env.VALIDATE_SET = 'yes'
vim.env.VALIDATE_UNSET = nil
vim.env.VALIDATE_ARG = nil
vim.env.VALIDATE_OPTION = nil

---@param tasks table[]
---@return string project, string path
local function make_project(tasks)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  -- One task on each line, so a diagnostic can point at the line.
  local lines = { '{"version": "2.0.0", "tasks": [' }
  for index, task in ipairs(tasks) do
    table.insert(lines, vim.json.encode(task) .. (index < #tasks and ',' or ''))
  end
  table.insert(lines, ']}')
  vim.fn.writefile(lines, path)
  helpers.trust(path)
  return project, path
end

local project, path = make_project({
  { label = 'good', type = 'shell', command = 'echo ${env:VALIDATE_SET}' },
  {
    label = 'typo',
    type = 'shell',
    command = 'echo ${env:VALIDATE_UNSET}',
    options = { env = { A = '${env:VALIDATE_UNSET}' } },
  },
  { label = 'shared', type = 'shell', command = 'true' },
  { label = 'left', dependsOn = 'shared', type = 'shell', command = 'true' },
  { label = 'right', dependsOn = 'shared', type = 'shell', command = 'true' },
  { label = 'both', dependsOn = { 'left', 'right' } },
  {
    label = 'editor',
    type = 'shell',
    command = 'echo ${file} ${columnNumber} ${selectedText}',
    hide = true,
  },
  { label = 'npm', type = 'npm', script = 'build' },
  -- The names are only in args and options.env, and not in the command.
  {
    label = 'outside',
    type = 'process',
    command = 'true',
    args = { '${env:VALIDATE_OPTION}' },
    options = { env = { B = '${env:VALIDATE_ARG}' } },
  },
  -- frontend needs only infra, but one run of infra puts it in the layer
  -- after slow.
  { label = 'slow', type = 'shell', command = 'true' },
  { label = 'infra', type = 'shell', command = 'true' },
  { label = 'backend', dependsOn = { 'slow', 'infra' }, type = 'shell', command = 'true' },
  { label = 'frontend', dependsOn = 'infra', type = 'shell', command = 'true' },
  { label = 'stack', dependsOn = { 'backend', 'frontend' } },
})

-- A shared dependency (shared, through left and right) is not a problem:
-- it runs once, as in VS Code.
local diagnostics = vscode.validate(project)
local expected = {
  {
    severity = 'warning',
    label = 'typo',
    lnum = 3,
    message = 'task typo: ${env:VALIDATE_UNSET} is not set, so it is empty',
  },
  {
    severity = 'error',
    label = 'editor',
    lnum = 8,
    message = 'task editor: command: variable ${selectedText} is not supported',
  },
  {
    severity = 'error',
    label = 'npm',
    lnum = 9,
    message = 'task npm: type npm does not run here, only shell and process',
  },
  {
    severity = 'warning',
    label = 'outside',
    lnum = 10,
    message = 'task outside: ${env:VALIDATE_ARG} is not set, so it is empty',
  },
  {
    severity = 'warning',
    label = 'outside',
    lnum = 10,
    message = 'task outside: ${env:VALIDATE_OPTION} is not set, so it is empty',
  },
  {
    severity = 'error',
    label = 'stack',
    lnum = 15,
    message = 'task stack: to run a shared dependency once, frontend must wait for slow, which it does not need',
  },
}
-- Each diagnostic names its source file. None of these problems is of one
-- property, so none has a property.
for _, diagnostic in ipairs(expected) do
  diagnostic.file = path
end
assert(vim.deep_equal(diagnostics, expected), 'diagnostics ' .. vim.inspect(diagnostics))

-- The command puts them in the quickfix list, at the line of each task.
vim.cmd.cd(project)
vim.cmd('VscodeValidate')
local items = vim.fn.getqflist()
assert(#items == #expected, 'quickfix ' .. vim.inspect(items))
assert(
  vim.api.nvim_buf_get_name(items[1].bufnr) == path,
  'quickfix file ' .. vim.api.nvim_buf_get_name(items[1].bufnr)
)
assert(items[1].lnum == 3 and items[1].type == 'W', 'warning item ' .. vim.inspect(items[1]))
assert(items[2].type == 'E', 'error item ' .. vim.inspect(items[2]))

-- A file that cannot be read gives one error for the file.
local untrusted = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(untrusted, '.vscode'), 'p')
vim.fn.writefile(
  { '{"version": "2.0.0", "tasks": []}' },
  vim.fs.joinpath(untrusted, '.vscode', 'tasks.json')
)
local file_diagnostics = vscode.validate(untrusted)
assert(
  #file_diagnostics == 1
    and file_diagnostics[1].severity == 'error'
    and file_diagnostics[1].message:find('not trusted', 1, true),
  'untrusted ' .. vim.inspect(file_diagnostics)
)

-- A task that names a later task in dependsOn, on the line of its own
-- label, does not take the line of the later task.
local depends_project = make_project({
  { label = 'first', dependsOn = 'later', type = 'shell', command = 'true' },
  { label = 'later', type = 'npm', script = 'build' },
})
local depends_diagnostics = vscode.validate(depends_project)
assert(
  #depends_diagnostics == 2
    and depends_diagnostics[1].label == 'first'
    and depends_diagnostics[1].lnum == 2
    and depends_diagnostics[2].label == 'later'
    and depends_diagnostics[2].lnum == 3,
  'depends lines ' .. vim.inspect(depends_diagnostics)
)

-- A wrong inputs list is a problem of the inputs property.
local inputs_project = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(inputs_project, '.vscode'), 'p')
local inputs_path = vim.fs.joinpath(inputs_project, '.vscode', 'tasks.json')
vim.fn.writefile({
  vim.json.encode({
    version = '2.0.0',
    inputs = 5,
    tasks = { { label = 'ok', type = 'shell', command = 'true' } },
  }),
}, inputs_path)
helpers.trust(inputs_path)
local inputs_diagnostics = vim.tbl_filter(function(diagnostic)
  return diagnostic.property == 'inputs'
end, vscode.validate(inputs_project))
assert(#inputs_diagnostics == 1, 'tasks inputs ' .. vim.inspect(vscode.validate(inputs_project)))

-- A problem matcher, by name or with a pattern, does not run here: the
-- output of the task does not go to the quickfix list. VS Code shows those
-- errors, so a silent drop hides them. Only background.endsPattern is read.
-- An empty list is what VS Code writes for a task with no matcher.
local matcher_project, matcher_path = make_project({
  { label = 'named', type = 'shell', command = 'true', problemMatcher = '$tsc' },
  {
    label = 'pattern',
    type = 'shell',
    command = 'true',
    problemMatcher = { owner = 'x', pattern = { regexp = '(?<=ERR)\\s(.*)$', message = 1 } },
  },
  {
    label = 'watch',
    type = 'shell',
    command = 'true',
    isBackground = true,
    problemMatcher = {
      '$tsc-watch',
      { background = { beginsPattern = 'start', endsPattern = 'ready' } },
    },
  },
  {
    label = 'ready only',
    type = 'shell',
    command = 'true',
    isBackground = true,
    problemMatcher = { background = { beginsPattern = 'start', endsPattern = 'ready' } },
  },
  { label = 'empty', type = 'shell', command = 'true', problemMatcher = {} },
  { label = 'none', type = 'shell', command = 'true' },
})
local matcher_message =
  'task %s: problemMatcher %s is not used here, so errors in the output do not go to the quickfix list'
local matcher_expected = {
  {
    severity = 'warning',
    label = 'named',
    lnum = 2,
    property = 'problemMatcher',
    message = matcher_message:format('named', '$tsc'),
    file = matcher_path,
  },
  {
    severity = 'warning',
    label = 'pattern',
    lnum = 3,
    property = 'problemMatcher',
    message = matcher_message:format('pattern', 'with a pattern'),
    file = matcher_path,
  },
  {
    severity = 'warning',
    label = 'watch',
    lnum = 4,
    property = 'problemMatcher',
    message = matcher_message:format('watch', '$tsc-watch'),
    file = matcher_path,
  },
}
local matcher_diagnostics = vscode.validate(matcher_project)
assert(
  vim.deep_equal(matcher_diagnostics, matcher_expected),
  'matcher diagnostics ' .. vim.inspect(matcher_diagnostics)
)

-- A matcher object with base extends a named matcher, so it does not run
-- here either. The warning names the base.
local base_project, base_path = make_project({
  { label = 'base', type = 'shell', command = 'true', problemMatcher = { base = '$tsc' } },
  {
    label = 'base list',
    type = 'shell',
    command = 'true',
    problemMatcher = { { base = '$eslint-stylish', owner = 'x' } },
  },
})
local base_expected = {
  {
    severity = 'warning',
    label = 'base',
    lnum = 2,
    property = 'problemMatcher',
    message = matcher_message:format('base', '$tsc'),
    file = base_path,
  },
  {
    severity = 'warning',
    label = 'base list',
    lnum = 3,
    property = 'problemMatcher',
    message = matcher_message:format('base list', '$eslint-stylish'),
    file = base_path,
  },
}
local base_diagnostics = vscode.validate(base_project)
assert(
  vim.deep_equal(base_diagnostics, base_expected),
  'base matcher diagnostics ' .. vim.inspect(base_diagnostics)
)

-- A tasks.json with its own lines, for the keys at the top of the file.
---@param lines string[]
---@return string project, string path
local function make_raw_project(lines)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile(lines, path)
  helpers.trust(path)
  return project, path
end

-- fillGlobals of VS Code: a task with no problemMatcher of its own, or a
-- falsy one such as "", gets the one at the top of the file. An empty list
-- is a matcher of its own, so that task gets none.
local file_project, file_path = make_raw_project({
  '{"version": "2.0.0", "problemMatcher": "$tsc", "tasks": [',
  '{"label": "inherits", "type": "shell", "command": "true"},',
  '{"label": "own", "type": "shell", "command": "true", "problemMatcher": "$go"},',
  '{"label": "falsy", "type": "shell", "command": "true", "problemMatcher": ""},',
  '{"label": "empty", "type": "shell", "command": "true", "problemMatcher": []}',
  ']}',
})
local file_expected = {
  {
    severity = 'warning',
    label = 'inherits',
    lnum = 2,
    property = 'problemMatcher',
    message = matcher_message:format('inherits', '$tsc'),
    file = file_path,
  },
  {
    severity = 'warning',
    label = 'own',
    lnum = 3,
    property = 'problemMatcher',
    message = matcher_message:format('own', '$go'),
    file = file_path,
  },
  {
    severity = 'warning',
    label = 'falsy',
    lnum = 4,
    property = 'problemMatcher',
    message = matcher_message:format('falsy', '$tsc'),
    file = file_path,
  },
}
local file_diagnostics = vscode.validate(file_project)
assert(
  vim.deep_equal(file_diagnostics, file_expected),
  'file matcher diagnostics ' .. vim.inspect(file_diagnostics)
)

-- A file with a command and no task runs that command as its one task,
-- with the matcher at the top of the file.
local command_project, command_path = make_raw_project({
  '{"version": "2.0.0", "command": "true", "problemMatcher": "$tsc"}',
})
local command_expected = {
  {
    severity = 'warning',
    label = 'true',
    property = 'problemMatcher',
    message = matcher_message:format('true', '$tsc'),
    file = command_path,
  },
}
local command_diagnostics = vscode.validate(command_project)
assert(
  vim.deep_equal(command_diagnostics, command_expected),
  'file command matcher diagnostics ' .. vim.inspect(command_diagnostics)
)

-- The block of this OS in a task can set its own problemMatcher. It wins
-- over the plain one and over the one at the top of the file
-- (fromWithOsConfig). The block of another OS does not count.
local os_key = assert(require('vscode_compat.platform').os_key())
local other_os_key = os_key == 'windows' and 'linux' or 'windows'
local os_project, os_path = make_raw_project({
  '{"version": "2.0.0", "problemMatcher": "$tsc", "tasks": [',
  vim.json.encode({
    label = 'os block',
    type = 'shell',
    command = 'true',
    problemMatcher = '$eslint-stylish',
    [os_key] = { problemMatcher = '$go' },
  }) .. ',',
  vim.json.encode({
    label = 'os inherits',
    type = 'shell',
    command = 'true',
    [os_key] = { problemMatcher = '$go' },
  }) .. ',',
  vim.json.encode({
    label = 'other os',
    type = 'shell',
    command = 'true',
    [other_os_key] = { problemMatcher = '$go' },
  }),
  ']}',
})
local os_expected = {
  {
    severity = 'warning',
    label = 'os block',
    lnum = 2,
    property = 'problemMatcher',
    message = matcher_message:format('os block', '$go'),
    file = os_path,
  },
  {
    severity = 'warning',
    label = 'os inherits',
    lnum = 3,
    property = 'problemMatcher',
    message = matcher_message:format('os inherits', '$go'),
    file = os_path,
  },
  {
    severity = 'warning',
    label = 'other os',
    lnum = 4,
    property = 'problemMatcher',
    message = matcher_message:format('other os', '$tsc'),
    file = os_path,
  },
}
local os_diagnostics = vscode.validate(os_project)
assert(
  vim.deep_equal(os_diagnostics, os_expected),
  'os block matcher diagnostics ' .. vim.inspect(os_diagnostics)
)

-- Globals.from of VS Code: the block of this OS at the top of the file
-- replaces the values at the top only when it sets promptOnClose or
-- suppressTaskName and the top sets neither. Then its problemMatcher, or
-- none, replaces the one at the top. Else the one at the top stays.
local GLOBAL_OS_CASES = {
  {
    name = 'block with no shared value',
    top = {},
    block = { problemMatcher = '$go' },
    expected = '$tsc',
  },
  {
    name = 'block with a shared value',
    top = {},
    block = { suppressTaskName = true, problemMatcher = '$go' },
    expected = '$go',
  },
  {
    name = 'block and top with a shared value',
    top = { promptOnClose = true },
    block = { suppressTaskName = true, problemMatcher = '$go' },
    expected = '$tsc',
  },
  {
    name = 'block with a shared value and no matcher',
    top = {},
    block = { promptOnClose = false },
    expected = nil,
  },
}
for _, case in ipairs(GLOBAL_OS_CASES) do
  local top = vim.tbl_extend('force', {
    version = '2.0.0',
    problemMatcher = '$tsc',
    tasks = { { label = 'build', type = 'shell', command = 'true' } },
  }, case.top)
  top[os_key] = case.block
  local case_project = make_raw_project({ vim.json.encode(top) })
  local messages = vim.tbl_map(function(diagnostic)
    return diagnostic.message
  end, vscode.validate(case_project))
  local expected = case.expected and { matcher_message:format('build', case.expected) } or {}
  assert(vim.deep_equal(messages, expected), case.name .. ': ' .. vim.inspect(messages))
end

-- The command of a file with no task gets the problemMatcher at the top.
-- VS Code does not read the block of this OS for it, which here would give
-- it $go.
---@type table<string, any>
local command_top = { version = '2.0.0', command = 'true', problemMatcher = '$tsc' }
command_top[os_key] = { suppressTaskName = true, problemMatcher = '$go' }
local command_os_messages = vim.tbl_map(function(diagnostic)
  return diagnostic.message
end, vscode.validate(make_raw_project({ vim.json.encode(command_top) })))
assert(
  vim.deep_equal(command_os_messages, { matcher_message:format('true', '$tsc') }),
  'command with a block of this OS: ' .. vim.inspect(command_os_messages)
)

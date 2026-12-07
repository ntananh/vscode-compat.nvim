-- A task such as "Format: Current File" runs on the file of the window, as
-- in VS Code, so the editor variables of a start from nvim must expand. vtask
-- has no window: there the same task must stop with the reason, and must
-- never run on a guessed file. ${selectedText} stays unsupported.
local helpers = require('helpers')
local tasks = require('vscode_compat.tasks')
local variables = require('vscode_compat.variables')
local vscode = require('vscode_compat')

vim.env.SHELL = '/bin/sh'

local root = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(root .. '/.vscode', 'p')
vim.fn.mkdir(root .. '/src', 'p')
local tasks_path = root .. '/.vscode/tasks.json'
vim.fn.writefile({
  vim.json.encode({
    version = '2.0.0',
    tasks = {
      {
        label = 'Format: Current File',
        type = 'shell',
        command = "bash scripts/spotless.sh apply -- '${file}'",
      },
      {
        label = 'all',
        type = 'process',
        command = '/bin/echo',
        args = {
          '${file}',
          '${fileBasename}',
          '${fileBasenameNoExtension}',
          '${fileDirname}',
          '${fileDirnameBasename}',
          '${fileExtname}',
          '${relativeFile}',
          '${relativeFileDirname}',
          '${fileWorkspaceFolder}',
          '${fileWorkspaceFolderBasename}',
          '${lineNumber}',
          '${columnNumber}',
        },
        options = { cwd = '${fileDirname}', env = { F = '${relativeFile}' } },
      },
      {
        label = 'shell',
        type = 'shell',
        command = 'echo',
        options = { shell = { executable = '/bin/sh', args = { '-x${fileExtname}', '-c' } } },
      },
      { label = 'after', dependsOn = 'Format: Current File', type = 'shell', command = 'true' },
      { label = 'column', type = 'shell', command = 'echo ${columnNumber}' },
      { label = 'selected', type = 'shell', command = 'echo ${selectedText}' },
    },
  }),
}, tasks_path)
helpers.trust(tasks_path)
local tasks_file = assert(tasks.required_tasks(root))

local file = root .. '/src/Foo.java'
local editor = { file = file, line = 12, column = 5 }

-- All file, line and column variables expand in args, cwd and env.
do
  local plan, err = tasks.task_plan(tasks_file, 'all', nil, editor)
  assert(plan, 'all with an editor: ' .. tostring(err))
  local command = plan.command
  assert(
    vim.deep_equal(command.argv, {
      '/bin/echo',
      file,
      'Foo.java',
      'Foo',
      root .. '/src',
      'src',
      '.java',
      'src/Foo.java',
      'src',
      root,
      vim.fs.basename(root),
      '12',
      '5',
    }),
    'all argv: ' .. vim.inspect(command.argv)
  )
  assert(command.cwd == root .. '/src', 'all cwd: ' .. command.cwd)
  assert(command.env.F == 'src/Foo.java', 'all env: ' .. vim.inspect(command.env))
end

-- The command of a shell task and the shell args expand too.
do
  local plan, err = tasks.task_plan(tasks_file, 'Format: Current File', nil, editor)
  assert(plan, 'format with an editor: ' .. tostring(err))
  local argv = plan.command.argv
  assert(
    argv[#argv] == "bash scripts/spotless.sh apply -- '" .. file .. "'",
    'format line: ' .. vim.inspect(argv)
  )
  local shell = assert(tasks.task_plan(tasks_file, 'shell', nil, editor))
  assert(shell.command.argv[2] == '-x.java', 'shell args: ' .. vim.inspect(shell.command.argv))
end

-- A dependsOn task gets the same editor.
do
  local plan, err = tasks.task_plan(tasks_file, 'after', nil, editor)
  assert(plan, 'after with an editor: ' .. tostring(err))
  local dependency = plan.dependencies[1].command.argv
  assert(
    dependency[#dependency]:find(file, 1, true),
    'dependency line: ' .. vim.inspect(dependency)
  )
end

-- With no editor, as in vtask, ${file} stops the task with the old reason,
-- also through task_line, the vtask path.
do
  local expected = 'task Format: Current File: command: variable ${file} is not supported'
  local plan, err = tasks.task_plan(tasks_file, 'Format: Current File')
  assert(plan == nil and err == expected, 'plan with no editor: ' .. tostring(err))
  local line, line_err = tasks.task_line(tasks_file, 'Format: Current File')
  assert(line == nil and line_err == expected, 'task_line: ' .. tostring(line_err))
  local _, init_err = vscode.task_line(root, 'Format: Current File')
  assert(init_err == expected, 'init task_line: ' .. tostring(init_err))
  local _, init_plan_err = vscode.task_plan(root, 'Format: Current File')
  assert(init_plan_err == expected, 'init task_plan with no editor: ' .. tostring(init_plan_err))
end

-- init.task_plan passes the editor on.
do
  local plan, err = vscode.task_plan(root, 'Format: Current File', nil, editor)
  assert(plan, 'init task_plan with an editor: ' .. tostring(err))
end

-- A window with no file, such as a terminal, stops ${file}. A window with
-- no column stops ${columnNumber}.
do
  local _, err = tasks.task_plan(tasks_file, 'Format: Current File', nil, {})
  assert(
    err == 'task Format: Current File: command: variable ${file} needs a file in the window',
    'no file: ' .. tostring(err)
  )
  _, err = tasks.task_plan(tasks_file, 'column', nil, { file = file, line = 1 })
  assert(
    err == 'task column: command: variable ${columnNumber} needs a column in the window',
    'no column: ' .. tostring(err)
  )
end

-- A file that is not in the project folder has no workspace folder: VS Code
-- throws (variableResolver.ts, line 145). A rerun of a task of one project
-- with a file of another project in the window must stop, not run on the
-- folder of the task. A folder whose name only starts with the root is not
-- in it.
do
  local outside = { file = root .. '-other/src/Bar.java', line = 1, column = 1 }
  local _, err = tasks.task_plan(tasks_file, 'all', nil, outside)
  assert(
    err == 'task all: args: variable ${fileWorkspaceFolder} needs a file in the project folder',
    'outside file: ' .. tostring(err)
  )
  local expanded, basename_err =
    variables.expand_in_editor(root, '${fileWorkspaceFolderBasename}', 'command', outside)
  assert(
    expanded == nil
      and basename_err
        == 'command: variable ${fileWorkspaceFolderBasename} needs a file in the project folder',
    'outside basename: ' .. tostring(expanded or basename_err)
  )
end

-- ${selectedText} stays unsupported, also with a window.
do
  local _, err = tasks.task_plan(tasks_file, 'selected', nil, editor)
  assert(
    err == 'task selected: command: variable ${selectedText} is not supported',
    'selectedText: ' .. tostring(err)
  )
end

-- Known limits lists these as not supported: each stops, also with a window,
-- and does not stay for the shell as an unknown name does.
for _, name in ipairs({
  'selectedText',
  'config:editor.tabSize',
  'command:extension.pick',
  'execPath',
  'execInstallFolder',
  'extensionInstallFolder',
  'defaultBuildTask',
}) do
  local text = '${' .. name .. '}'
  local expanded, err = variables.expand_in_editor(root, text, 'command', editor)
  assert(
    expanded == nil and err == ('command: variable %s is not supported'):format(text),
    text .. ': ' .. tostring(expanded or err)
  )
end

-- current_editor gives the file, the line and the column of the cursor of
-- the current window. The column counts UTF-16 units from 1, as the column
-- of VS Code does, so a char before the cursor that is wider than one byte
-- counts once.
do
  vim.fn.writefile({ 'first', 'éa b' }, file)
  local bufnr = helpers.edit(file)
  vim.api.nvim_win_set_cursor(0, { 2, #'éa ' })
  local current = variables.current_editor()
  assert(
    vim.deep_equal(current, { file = file, line = 2, column = 4 }),
    'current_editor: ' .. vim.inspect(current)
  )
  assert(
    vim.deep_equal(variables.current_editor(bufnr), current),
    'current_editor of the current buffer'
  )

  -- A buffer that is not in the current window gives its file only, as the
  -- launch.json provider of nvim-dap gets it.
  vim.cmd.new()
  assert(
    vim.deep_equal(variables.current_editor(bufnr), { file = file }),
    'current_editor of another buffer: ' .. vim.inspect(variables.current_editor(bufnr))
  )
  -- A buffer that is not a file gives nothing.
  assert(
    vim.deep_equal(variables.current_editor(), {}),
    'current_editor of a scratch buffer: ' .. vim.inspect(variables.current_editor())
  )
end

-- :VscodeValidate reports no variable that the window gives, but still
-- reports ${selectedText}, which no start can give.
do
  local diagnostics = vim.tbl_map(function(diagnostic)
    return diagnostic.message
  end, vscode.validate(root))
  assert(
    vim.deep_equal(diagnostics, {
      'task selected: command: variable ${selectedText} is not supported',
    }),
    'validate: ' .. vim.inspect(diagnostics)
  )
end

-- A preLaunchTask runs with no window (the bridge passes none), so
-- :VscodeValidate still reports its ${file}.
do
  local launch_path = root .. '/.vscode/launch.json'
  vim.fn.writefile({
    vim.json.encode({
      version = '0.2.0',
      configurations = {
        {
          name = 'debug',
          type = 'node',
          request = 'launch',
          preLaunchTask = 'Format: Current File',
        },
      },
    }),
  }, launch_path)
  helpers.trust(launch_path)
  local messages = vim.tbl_map(function(diagnostic)
    return diagnostic.message
  end, vscode.validate_launch(root))
  assert(
    #messages == 1 and messages[1]:find('variable ${file} is not supported', 1, true),
    'validate_launch: ' .. vim.inspect(messages)
  )
end

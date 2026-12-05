-- scripts/vtask reads a project's .vscode/tasks.json, the file VS Code
-- uses. A wrong or untrusted file must stop the task with the reason, never
-- run it without the settings.
local helpers = require('helpers')
local vscode = require('config.vscode')

-- VS Code runs a shell task in the shell of the user. A fixed shell keeps
-- the exact lines below the same on each machine.
vim.env.SHELL = '/bin/sh'

---@param files table<string, string> name in .vscode to file text
---@return string project
local function make_project(files)
  local project = vim.fn.tempname()
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  for name, text in pairs(files) do
    local path = vim.fs.joinpath(project, '.vscode', name)
    vim.fn.writefile(vim.split(text, '\n'), path)
    helpers.trust(path)
  end
  return project
end

-- Each wrong file or field stops with the reason.
---@param err string?
---@param reason string
---@param label string
local function assert_error(err, reason, label)
  assert(err, label .. ' gave no error')
  assert(err:find(reason, 1, true), label .. ' gave ' .. err)
end

---@param root string
---@param line string
---@param env table<string, string>?
---@return string stdout, integer code
local function run_in(root, line, env)
  local result = vim.system({ 'sh', '-c', line }, { cwd = root, env = env, text = true }):wait()
  return result.stdout, result.code
end

-- No .vscode folder: no tasks.
local plain = vim.fn.tempname()
vim.fn.mkdir(plain, 'p')

local full = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = {
      { label = 'services', type = 'shell', command = 'echo "up $DEMO_ENV"' },
      { label = 'tool', type = 'process', command = 'printf', args = { '%s|', 'a b', '$HOME' } },
      { label = 'commented', type = 'shell', command = 'echo "up $DEMO_ENV" # a note' },
      -- VS Code treats null as a missing field.
      { label = 'nulls', type = 'shell', command = 'printf n', args = vim.NIL, options = vim.NIL },
    },
  }),
})

-- scripts/vtask lists the labels in fzf and runs the line of one task.
assert(
  vim.deep_equal(assert(vscode.task_labels(full)), { 'services', 'tool', 'commented', 'nulls' }),
  'labels are ' .. vim.inspect(vscode.task_labels(full))
)
local shell_task_line = assert(vscode.task_line(full, 'services'))
assert(
  shell_task_line == ("cd '%s' && exec '/bin/sh' '-c' 'echo \"up $DEMO_ENV\"'"):format(full),
  'shell task line is ' .. shell_task_line
)
local process_task_line = assert(vscode.task_line(full, 'tool'))
assert(
  process_task_line == ("cd '%s' && exec 'printf' '%%s|' 'a b' '$HOME'"):format(full),
  'process task line is ' .. process_task_line
)
-- No shell: $HOME stays as it is.
local process_output = run_in(full, process_task_line)
assert(process_output == 'a b|$HOME|', 'process task printed ' .. process_output)
-- A comment at the end of a shell task ends in the quotes of its line.
local commented_output = run_in(full, assert(vscode.task_line(full, 'commented')))
assert(commented_output == 'up \n', 'commented task printed ' .. commented_output)
local nulls_output = run_in(full, assert(vscode.task_line(full, 'nulls')))
assert(nulls_output == 'n', 'task with null fields printed ' .. nulls_output)

for _, case in ipairs({
  { text = '{"version": "2.0.0", "tasks": [', reason = 'tasks.json' },
  { text = '{"version": "2.0.0", "tasks": {}}', reason = 'tasks' },
}) do
  local _, err = vscode.task_labels(make_project({ ['tasks.json'] = case.text }))
  assert_error(err, case.reason, case.text)
end

---@param label string
---@param arg string
---@return table task
local function arg_task(label, arg)
  return { label = label, type = 'process', command = 'echo', args = { arg } }
end
local bad = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = {
      { label = 'npm', type = 'npm', script = 'start' },
      { label = 'deps', type = 'shell', command = 'true', dependsOn = { 'npm' } },
      arg_task('file', '${file}'),
      arg_task('input', '${input:port}'),
      arg_task('command', '${command:pick}'),
      arg_task('empty env', '${env:}'),
      arg_task('folder', '${workspaceFolder:other}'),
      arg_task('build', '${defaultBuildTask}'),
    },
  }),
})
for _, case in ipairs({
  { label = 'npm', reason = 'npm' },
  { label = 'file', reason = '${file}' },
  { label = 'input', reason = '${input:port}' },
  { label = 'command', reason = '${command:pick}' },
  { label = 'empty env', reason = '${env:}' },
  { label = 'folder', reason = '${workspaceFolder:other}' },
  { label = 'build', reason = '${defaultBuildTask}' },
}) do
  local _, err = vscode.task_line(bad, case.label)
  assert_error(err, case.reason, 'task ' .. case.label)
end

-- A task with no label cannot be picked, so it is not listed.
local unlabeled = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = {
      { type = 'shell', command = 'true' },
      { label = 'named', type = 'shell', command = 'true' },
    },
  }),
})
assert(vim.deep_equal(assert(vscode.task_labels(unlabeled)), { 'named' }), 'unlabeled task listed')
-- Two tasks with one label: a pick of the second would run the first, so
-- the file stops vtask until the user renames one.
local duplicate = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = {
      { label = 'twice', type = 'shell', command = 'echo first' },
      { label = 'twice', type = 'shell', command = 'echo second' },
    },
  }),
})
local _, duplicate_labels_err = vscode.task_labels(duplicate)
assert_error(duplicate_labels_err, 'twice', 'labels with a duplicate label')
local _, duplicate_line_err = vscode.task_line(duplicate, 'twice')
assert_error(duplicate_line_err, 'twice', 'line with a duplicate label')
-- options.cwd and options.env of VS Code. The options at the top of the
-- file fill each task option that the task does not set. A task env
-- replaces the top env as a whole, as in VS Code.
local env_project = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    options = { cwd = 'top', env = { SHARED = 'top', TOP_ONLY = 'top' } },
    tasks = {
      {
        label = 'own',
        type = 'shell',
        command = 'printf "%s|%s|%s|%s|" "$SHARED" "$TOP_ONLY" "$TASK_ONLY" "$FROM_PROCESS"; pwd -P',
        options = {
          cwd = '${workspaceFolder}/sub',
          env = {
            SHARED = 'task',
            TASK_ONLY = '${workspaceFolderBasename}',
            FROM_PROCESS = '${env:HOME}',
          },
        },
      },
      { label = 'top', type = 'shell', command = 'printf "%s|" "$SHARED"; pwd -P' },
      { label = 'unknown', type = 'shell', command = 'true', options = { detached = true } },
      { label = 'number', type = 'shell', command = 'true', options = { env = { A = 1 } } },
      { label = 'name', type = 'shell', command = 'true', options = { env = { ['A=B'] = 'x' } } },
      { label = 'cwd', type = 'shell', command = 'true', options = { cwd = 1 } },
      { label = 'list', type = 'shell', command = 'true', options = { 'cwd' } },
      {
        label = 'missing',
        type = 'shell',
        command = 'echo ran; echo ran',
        options = { cwd = 'missing' },
      },
    },
  }),
})
vim.fn.mkdir(vim.fs.joinpath(env_project, 'top'), 'p')
vim.fn.mkdir(vim.fs.joinpath(env_project, 'sub'), 'p')
-- pwd -P prints /private/var on macOS, where tempname gives /var.
local env_root = assert(vim.uv.fs_realpath(env_project))

---@param line string
---@return string output
local function run_task_line(line)
  local result = vim.system({ 'sh', '-c', line }, { cwd = env_project, text = true }):wait()
  assert(result.code == 0, 'task line failed: ' .. result.stderr)
  return result.stdout
end
local own_output = run_task_line(assert(vscode.task_line(env_project, 'own')))
assert(
  own_output
    == ('task||%s|%s|%s/sub\n'):format(vim.fs.basename(env_project), vim.env.HOME, env_root),
  'task with options printed ' .. own_output
)
local top_output = run_task_line(assert(vscode.task_line(env_project, 'top')))
assert(top_output == ('top|%s/top\n'):format(env_root), 'top options printed ' .. top_output)

-- VS Code ignores an options key that it does not know.
assert(vscode.task_line(env_project, 'unknown'), 'unknown options key stopped the task')
-- A missing cwd stops the whole command, not only its first part.
local missing_result = vim
  .system(
    { 'sh', '-c', assert(vscode.task_line(env_project, 'missing')) },
    { cwd = env_project, text = true }
  )
  :wait()
assert(missing_result.code ~= 0, 'task with a missing cwd did not fail')
assert(missing_result.stdout == '', 'task with a missing cwd printed ' .. missing_result.stdout)

for _, case in ipairs({
  { label = 'number', reason = 'options.env.A' },
  { label = 'name', reason = 'A=B' },
  { label = 'cwd', reason = 'options.cwd' },
  { label = 'list', reason = 'options' },
}) do
  local _, err = vscode.task_line(env_project, case.label)
  assert_error(err, case.reason, 'task ' .. case.label)
end
local _, unknown_err = vscode.task_line(full, 'nope')
assert_error(unknown_err, 'nope', 'unknown task')
local _, deps_err = vscode.task_line(bad, 'deps')
assert_error(deps_err, 'npm', 'task with an npm dependency')
local _, no_labels_err = vscode.task_labels(plain)
assert_error(no_labels_err, 'tasks.json', 'labels without tasks.json')
local _, no_line_err = vscode.task_line(plain, 'services')
assert_error(no_line_err, 'tasks.json', 'line without tasks.json')

-- The rest of the VS Code task rules, from its source
-- (src/vs/workbench/contrib/tasks): a tasks.json that VS Code runs without
-- the editor must run here the same way.
local is_mac = vim.uv.os_uname().sysname == 'Darwin'
-- From the PATH: bash is not in /bin on each system (NixOS, FreeBSD).
local bash = vim.fn.exepath('bash')
local os_key = is_mac and 'osx' or 'linux'
local other_os_key = is_mac and 'linux' or 'osx'
local standard = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = {
      {
        label = 'quoted',
        type = 'shell',
        command = 'printf',
        args = {
          '%s.',
          'a b',
          '$HOME',
          { value = 'x y', quoting = 'escape' },
          { value = '$HOME z', quoting = 'weak' },
          { value = '$HOME', quoting = 'strong' },
        },
      },
      { label = 'list', type = 'shell', command = { 'printf', 'done.' } },
      { label = 'no type', command = 'printf', args = { '%s.', '$HOME' } },
      { label = 'bang', command = 'printf', args = { '%s.', 'a!b' } },
      {
        label = 'os',
        type = 'shell',
        command = 'echo base',
        options = { env = { A = 'base', B = 'base' } },
        [os_key] = {
          command = 'printf',
          args = { '%s.%s', '$A', '$B' },
          options = { env = { B = 'os' } },
        },
        [other_os_key] = { command = 'echo other' },
      },
      {
        label = 'own shell',
        type = 'shell',
        command = 'printf',
        args = { '%s.', '$0 x' },
        options = {
          shell = { executable = bash, args = { '-c' }, quoting = { strong = '"' } },
        },
      },
      {
        label = 'no c',
        type = 'shell',
        command = 'echo ran',
        options = { shell = { executable = '/bin/sh' } },
      },
      {
        label = 'login',
        type = 'shell',
        command = 'shopt -q login_shell && echo login || echo plain',
      },
      {
        label = 'vars',
        type = 'shell',
        command = 'printf',
        args = { '%s.', '${userHome}', '${pathSeparator}', '${/}', '${cwd}' },
      },
      {
        label = 'shell vars',
        type = 'shell',
        command = 'printf "%s." "${HOME}" "${PORT:-8080}" "${workspaceRoot}"',
      },
      { label = 'a', type = 'shell', command = 'sleep 0.5; printf a >> order.txt' },
      { label = 'b', type = 'shell', command = 'printf b >> order.txt' },
      { label = 'fail', type = 'shell', command = 'printf f >> order.txt; exit 3' },
      {
        label = 'parallel',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'a', 'b' },
      },
      {
        label = 'sequence',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'a', 'b' },
        dependsOrder = 'sequence',
      },
      {
        label = 'sequence fails',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'fail', 'b' },
        dependsOrder = 'sequence',
      },
      {
        label = 'parallel fails',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'a', 'fail' },
      },
      { label = 'compound', dependsOn = 'b' },
      {
        label = 'nested',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'compound' },
      },
      { label = 'loop', type = 'shell', command = 'true', dependsOn = { 'loop back' } },
      { label = 'loop back', type = 'shell', command = 'true', dependsOn = { 'loop' } },
      { label = 'twice', dependsOn = { 'b', 'compound' } },
      { label = 'shared', type = 'shell', command = 'printf s >> order.txt' },
      {
        label = 'left',
        type = 'shell',
        command = 'printf l >> order.txt',
        dependsOn = { 'shared' },
      },
      {
        label = 'right',
        type = 'shell',
        command = 'sleep 0.3; printf r >> order.txt',
        dependsOn = { 'shared' },
      },
      {
        label = 'diamond',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'left', 'right' },
      },
      {
        label = 'sequence shared',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'left', 'right' },
        dependsOrder = 'sequence',
      },
      { label = 'private', type = 'shell', command = 'printf p >> order.txt' },
      {
        label = 'with private',
        type = 'shell',
        command = 'printf r >> order.txt',
        dependsOn = { 'shared', 'private' },
      },
      {
        label = 'sequence private',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'left', 'with private' },
        dependsOrder = 'sequence',
      },
      {
        label = 'broken shared',
        type = 'shell',
        command = 'printf f >> order.txt; exit 3',
      },
      {
        label = 'left of broken',
        type = 'shell',
        command = 'printf l >> order.txt',
        dependsOn = { 'broken shared' },
      },
      {
        label = 'right of broken',
        type = 'shell',
        command = 'printf r >> order.txt',
        dependsOn = { 'broken shared' },
      },
      {
        label = 'diamond broken',
        type = 'shell',
        command = 'printf m >> order.txt',
        dependsOn = { 'left of broken', 'right of broken' },
      },
      { label = 'slow', type = 'shell', command = 'printf w >> order.txt' },
      {
        label = 'backend',
        type = 'shell',
        command = 'printf b >> order.txt',
        dependsOn = { 'slow', 'shared' },
      },
      { label = 'stack', dependsOn = { 'backend', 'left' } },
      { label = 'lost', dependsOn = { 'nope' } },
      { label = 'typed', dependsOn = { { type = 'npm', script = 'start' } } },
      { label = 'typed one', dependsOn = { type = 'npm', script = 'start' } },
      { label = 'bad depends', dependsOn = 1 },
      { label = 'watch', type = 'shell', command = 'true', isBackground = true },
      { label = 'on watch', type = 'shell', command = 'true', dependsOn = { 'watch' } },
      { label = 'empty', type = 'shell' },
    },
  }),
})

---@param label string
---@return string stdout
local function standard_output(label)
  local stdout, code = run_in(standard, assert(vscode.task_line(standard, label)))
  assert(code == 0, ('task %s exited with %d'):format(label, code))
  return stdout
end

-- An arg with an unquoted space gets ' quotes. {value, quoting} picks the
-- quotes: escape puts \ before a space, weak is ", strong is '.
local quoted_output = standard_output('quoted')
assert(
  quoted_output == ('a b.%s.x y.%s z.$HOME.'):format(vim.env.HOME, vim.env.HOME),
  'quoted task printed ' .. quoted_output
)
-- A list command is its words joined with spaces. With args, VS Code quotes
-- the joined words as one word, so a list command works only without args.
assert(standard_output('list') == 'done.', 'list command printed ' .. standard_output('list'))
-- With no type, VS Code runs the command as a process, with no shell.
assert(standard_output('no type') == '$HOME.', 'task with no type ran in a shell')
-- sh runs the line, so its quotes must not follow the 'shell' of nvim. For
-- csh, shellescape puts a backslash before !, which sh prints.
local saved_shell = vim.o.shell
vim.o.shell = 'csh'
local bang_output = standard_output('bang')
vim.o.shell = saved_shell
assert(bang_output == 'a!b.', 'task line with csh as shell printed ' .. bang_output)
-- The block of this OS replaces the command and the args, and its env
-- names replace the same names.
assert(standard_output('os') == 'base.os', 'OS block printed ' .. standard_output('os'))
-- options.shell sets the shell, its args and its quotes. The bash cases
-- need bash, which a system can lack.
if bash ~= '' then
  assert(
    standard_output('own shell') == bash .. ' x.',
    'options.shell printed ' .. standard_output('own shell')
  )
end
-- With shell.executable and no shell.args, VS Code adds no -c.
assert(
  assert(vscode.task_line(standard, 'no c'))
    == ("cd '%s' && exec '/bin/sh' 'echo ran'"):format(standard),
  'options.shell without args is ' .. assert(vscode.task_line(standard, 'no c'))
)
-- On macOS, VS Code starts bash, zsh and fish as a login shell.
if bash ~= '' then
  vim.env.SHELL = bash
  local login_line = assert(vscode.task_line(standard, 'login'))
  vim.env.SHELL = '/bin/sh'
  -- An empty HOME, so the profile of the user does not run.
  local login_home = vim.fn.tempname()
  vim.fn.mkdir(login_home, 'p')
  local login_output = run_in(standard, login_line, { HOME = login_home })
  assert(
    login_output == (is_mac and 'login\n' or 'plain\n'),
    'shell task in bash printed ' .. login_output
  )
  vim.fn.delete(login_home, 'rf')
end
local vars_output = standard_output('vars')
assert(
  vars_output == ('%s././.%s.'):format(vim.uv.os_homedir(), vim.uv.cwd()),
  'variables printed ' .. vars_output
)
-- VS Code leaves a name that it does not know, so the shell expands it.
-- workspaceRoot is the old name of workspaceFolder.
local shell_vars_output = standard_output('shell vars')
assert(
  shell_vars_output == ('%s.8080.%s.'):format(vim.env.HOME, standard),
  'variables for the shell printed ' .. shell_vars_output
)

local order_file = vim.fs.joinpath(standard, 'order.txt')

---@param label string
---@return string order, integer code
local function run_order(label)
  vim.fn.delete(order_file)
  local _, code = run_in(standard, assert(vscode.task_line(standard, label)))
  local order = vim.uv.fs_stat(order_file) and table.concat(vim.fn.readfile(order_file)) or ''
  return order, code
end

-- dependsOn runs the dependencies in parallel by default, and the task
-- after all of them. b ends first, because a sleeps.
local order, order_code = run_order('parallel')
assert(order == 'bam' and order_code == 0, 'parallel dependsOn ran ' .. order)
order, order_code = run_order('sequence')
assert(order == 'abm' and order_code == 0, 'sequence dependsOn ran ' .. order)
-- A failed dependency stops the rest of a sequence and the task, with the
-- exit code of the dependency.
order, order_code = run_order('sequence fails')
assert(order == 'f' and order_code == 3, ('failed sequence ran %s, %d'):format(order, order_code))
-- In parallel, the other dependencies end, but the task does not run.
order, order_code = run_order('parallel fails')
assert(order == 'fa' and order_code == 3, ('failed parallel ran %s, %d'):format(order, order_code))
-- A task with no command runs only its dependencies, and dependencies nest.
order = run_order('compound')
assert(order == 'b', 'compound task ran ' .. order)
order = run_order('nested')
assert(order == 'bm', 'nested dependsOn ran ' .. order)

-- A task that two dependencies share runs once, as in VS Code. The layers
-- before it end first, so the dependents wait for it.
order, order_code = run_order('twice')
assert(order == 'b' and order_code == 0, 'shared b ran ' .. order)
order, order_code = run_order('diamond')
assert(order == 'slrm' and order_code == 0, 'diamond ran ' .. order)
-- In a sequence, left ends before right starts, and shared before both.
order, order_code = run_order('sequence shared')
assert(order == 'slrm' and order_code == 0, 'sequence with shared ran ' .. order)
-- A private dependency of a later task in a sequence waits for the earlier
-- task too: p must not run before l ends.
order, order_code = run_order('sequence private')
assert(order == 'slprm' and order_code == 0, 'sequence with private ran ' .. order)
-- A failed shared dependency stops the line at its layer: no dependent
-- runs, and the exit code is the one of the dependency.
order, order_code = run_order('diamond broken')
assert(order == 'f' and order_code == 3, ('failed shared ran %s, %d'):format(order, order_code))
-- One run of shared puts left in the layer after slow, and left does not
-- need slow. A layer cannot express this graph, so it stops before any
-- task runs.
local _, stack_err = vscode.task_line(standard, 'stack')
assert(
  stack_err
    == 'task stack: to run a shared dependency once, left must wait for slow, which it does not need',
  'shared dependency with an extra wait: ' .. tostring(stack_err)
)

-- VS Code waits for a background task until its problem matcher sees the
-- end. A line cannot do that, so these stop with the reason.
for _, case in ipairs({
  { label = 'loop', reason = 'cycle' },
  { label = 'lost', reason = 'nope' },
  { label = 'typed', reason = 'dependsOn' },
  { label = 'typed one', reason = 'extension' },
  { label = 'bad depends', reason = 'dependsOn' },
  { label = 'on watch', reason = 'isBackground' },
  { label = 'empty', reason = 'command' },
}) do
  local _, err = vscode.task_line(standard, case.label)
  assert_error(err, case.reason, 'task ' .. case.label)
end

-- The command, args, type and options at the top of the file fill a task
-- that does not set them. The top args come first.
local globals = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    command = 'printf',
    args = { '%s.', 'g' },
    options = { env = { G = 'top' } },
    tasks = {
      { label = 'child', args = { 't' } },
      {
        label = 'own',
        type = 'shell',
        command = 'printf "%s.%s" "$G" "$O"',
        options = { env = { O = 'own' } },
      },
    },
  }),
})
local child_output = run_in(globals, assert(vscode.task_line(globals, 'child')))
assert(child_output == 'g.t.', 'task with the top command printed ' .. child_output)
local own_env_output = run_in(globals, assert(vscode.task_line(globals, 'own')))
assert(own_env_output == '.own', 'task env with a top env printed ' .. own_env_output)
-- With no task, the top command is the task, with its name as the label.
local global_only = make_project({
  ['tasks.json'] = '{"version": "2.0.0", "command": "printf", "args": ["%s.", "only"]}',
})
assert(
  vim.deep_equal(assert(vscode.task_labels(global_only)), { 'printf' }),
  'labels of a file with only a command are ' .. vim.inspect(vscode.task_labels(global_only))
)
local only_output = run_in(global_only, assert(vscode.task_line(global_only, 'printf')))
assert(only_output == 'only.', 'top command printed ' .. only_output)
-- A task of an extension is not a custom task in VS Code, so the top
-- command is still a task.
local global_npm = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    command = 'true',
    tasks = { { label = 'build', type = 'npm', script = 'build' } },
  }),
})
local npm_labels = assert(vscode.task_labels(global_npm))
assert(
  vim.deep_equal(npm_labels, { 'build', 'true' }),
  'labels of a top command with an npm task are ' .. vim.inspect(npm_labels)
)

-- The old taskName is the label when there is no label. The 0.1.0 format
-- has other rules, so it stops.
local old = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = { { taskName = 'legacy', type = 'shell', command = 'true' } },
  }),
})
assert(vim.deep_equal(assert(vscode.task_labels(old)), { 'legacy' }), 'taskName is not a label')
vim.fn.writefile(
  { vim.json.encode({ version = '0.1.0', command = 'true' }) },
  vim.fs.joinpath(old, '.vscode', 'tasks.json')
)
helpers.trust(vim.fs.joinpath(old, '.vscode', 'tasks.json'))
local _, version_err = vscode.task_labels(old)
assert_error(version_err, '0.1.0', 'tasks.json of version 0.1.0')

-- VS Code allows a trailing comma, also after a comment. A comma in a
-- string or a comment stays.
local commas = make_project({
  ['tasks.json'] = '{"version": "2.0.0", "tasks": [{"label": "a,]", "type": "shell",'
    .. ' "command": "true", // x,}\n},\n/* ,] */],}',
})
local comma_labels = assert(vscode.task_labels(commas))
assert(
  vim.deep_equal(comma_labels, { 'a,]' }),
  'trailing commas gave ' .. vim.inspect(comma_labels)
)

-- A file the user denied stops the task, it does not run without it.
local denied = make_project({ ['tasks.json'] = '{"version": "2.0.0", "tasks": []}' })
assert(vim.secure.trust({
  action = 'deny',
  path = vim.fs.joinpath(denied, '.vscode', 'tasks.json'),
}))
local _, denied_err = vscode.task_labels(denied)
assert_error(denied_err, 'trust', 'denied tasks.json')

-- A task with hide is not in the vtask picker, but runs by its label and
-- as a dependency.
local hidden_tasks = make_project({
  ['tasks.json'] = vim.json.encode({
    version = '2.0.0',
    tasks = {
      { label = 'inner', type = 'shell', command = 'printf i', hide = true },
      { label = 'npm', type = 'npm', script = 'build', hide = true },
      { label = 'outer', type = 'shell', command = 'printf o', dependsOn = 'inner' },
    },
  }),
})
assert(
  vim.deep_equal(assert(vscode.task_labels(hidden_tasks)), { 'outer' }),
  'labels with a hidden task are ' .. vim.inspect(vscode.task_labels(hidden_tasks))
)
assert(vscode.task_line(hidden_tasks, 'inner'), 'hidden task has no line')
local outer_output = run_in(hidden_tasks, assert(vscode.task_line(hidden_tasks, 'outer')))
assert(outer_output == 'io', 'task with a hidden dependency printed ' .. outer_output)

for _, dir in ipairs({
  hidden_tasks,
  plain,
  full,
  bad,
  unlabeled,
  duplicate,
  env_project,
  standard,
  globals,
  global_only,
  global_npm,
  old,
  commas,
  denied,
}) do
  vim.fn.delete(dir, 'rf')
end

-- A task has no window, so expand must keep ${file} as unsupported. Only
-- expand_in_editor takes it, with a file.
do
  local variables = require('config.vscode.variables')
  local expanded, err = variables.expand('/root', '${file}', 'field')
  assert(
    expanded == nil and err == 'field: variable ${file} is not supported',
    'expand took ${file}: ' .. tostring(err)
  )
end

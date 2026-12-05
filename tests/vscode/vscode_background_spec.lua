-- A background task, such as a watch build or a dev server, does not end.
-- A preLaunchTask of that kind is ready when a line of its output matches
-- background.endsPattern of its problemMatcher, as in VS Code.
local helpers = require('helpers')
local tasks = require('vscode_compat.tasks')

---@param task_list table[]
---@return string project
local function make_project(task_list)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile({ vim.json.encode({ version = '2.0.0', tasks = task_list }) }, path)
  helpers.trust(path)
  return project
end

-- The reader keeps each endsPattern: as a string or as { regexp }, in one
-- matcher or in a list of matchers. A named matcher gives none.
do
  local project = make_project({
    {
      label = 'one',
      type = 'shell',
      command = 'true',
      isBackground = true,
      problemMatcher = { background = { beginsPattern = 'start', endsPattern = 'ready in \\d+' } },
    },
    {
      label = 'list',
      type = 'shell',
      command = 'true',
      isBackground = true,
      problemMatcher = {
        '$tsc-watch',
        { background = { endsPattern = { regexp = 'Watching' } } },
        { pattern = { regexp = 'x' } },
      },
    },
    {
      label = 'named',
      type = 'shell',
      command = 'true',
      isBackground = true,
      problemMatcher = '$tsc-watch',
    },
  })
  local by_label = assert(tasks.read(project)).by_label
  assert(
    vim.deep_equal(by_label.one.background_ends, { 'ready in \\d+' }),
    vim.inspect(by_label.one)
  )
  assert(vim.deep_equal(by_label.list.background_ends, { 'Watching' }), vim.inspect(by_label.list))
  assert(vim.deep_equal(by_label.named.background_ends, {}), vim.inspect(by_label.named))
end

-- A task with no problemMatcher of its own gets the one at the top of the
-- file, also its endsPattern. A file with a command and no task runs that
-- command with that matcher too. Before, such a task failed as a
-- preLaunchTask with no endsPattern, and the command was waited for until
-- it ended.
do
  local matcher = { background = { beginsPattern = 'start', endsPattern = 'ready' } }
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile({
    vim.json.encode({
      version = '2.0.0',
      problemMatcher = matcher,
      tasks = {
        { label = 'serve', type = 'shell', command = 'true', isBackground = true },
      },
    }),
  }, path)
  helpers.trust(path)
  local serve = assert(tasks.read(project)).by_label.serve
  assert(vim.deep_equal(serve.background_ends, { 'ready' }), vim.inspect(serve))

  vim.fn.writefile({
    vim.json.encode({
      version = '2.0.0',
      command = 'true',
      isBackground = true,
      problemMatcher = matcher,
    }),
  }, path)
  helpers.trust(path)
  local command_task = assert(tasks.read(project)).by_label['true']
  assert(vim.deep_equal(command_task.background_ends, { 'ready' }), vim.inspect(command_task))

  -- With no matcher, the command has no endsPattern, as a task of the
  -- array. It cannot be a preLaunchTask, as in VS Code, which cannot tell
  -- when it is ready.
  vim.fn.writefile({
    vim.json.encode({ version = '2.0.0', command = 'true', isBackground = true }),
  }, path)
  helpers.trust(path)
  command_task = assert(tasks.read(project)).by_label['true']
  assert(vim.deep_equal(command_task.background_ends, {}), vim.inspect(command_task))
end

-- The block of this OS in a task can set its own problemMatcher, also its
-- endsPattern. It wins over the plain one, as in VS Code.
do
  local os_key = assert(require('vscode_compat.platform').os_key())
  local project = make_project({
    {
      label = 'os',
      type = 'shell',
      command = 'true',
      isBackground = true,
      problemMatcher = { background = { endsPattern = 'plain' } },
      [os_key] = { problemMatcher = { background = { endsPattern = 'os' } } },
    },
  })
  local os_task = assert(tasks.read(project)).by_label.os
  assert(vim.deep_equal(os_task.background_ends, { 'os' }), vim.inspect(os_task))
end

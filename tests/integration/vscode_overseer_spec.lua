-- Tasks of .vscode/tasks.json run through overseer.nvim with the rules of
-- VS Code: dependsOn first, in its order, and the task's own command last.
-- A failed dependency must stop the task, or a build that failed is
-- followed by a run of old output. The tasks run as real processes.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000

-- The plugin spec registers the provider in its config, so this loads the
-- same wiring as the editor.
require('lazy').load({ plugins = { 'overseer.nvim' } })
local overseer = require('overseer')
local template = require('overseer.template')
local vscode_overseer = require('config.vscode.integration.overseer')

-- A fixed shell keeps the commands the same on each machine.
vim.env.SHELL = '/bin/sh'

---@param tasks table[]
---@param trust boolean?
---@return string project, string log
local function make_project(tasks, trust)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile({ vim.json.encode({ version = '2.0.0', tasks = tasks }) }, path)
  if trust ~= false then
    helpers.trust(path)
  end
  return project, vim.fs.joinpath(project, 'run.log')
end

-- A shell task that adds its label, its folder and the env value of
-- MARK to the log.
---@param label string
---@param extra table?
---@return table
local function logging_task(label, extra)
  return vim.tbl_extend('force', {
    label = label,
    type = 'shell',
    command = ('printf "%%s %%s %%s\\n" %s "$(pwd -P)" "${MARK:-}" >> ../run.log'):format(label),
    options = { cwd = 'sub' },
  }, extra or {})
end

---@param log string
---@return string[]
local function log_lines(log)
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

---@param task vscode_overseer.Task
local function wait_done(task)
  helpers.wait_for(function()
    return task:is_complete()
  end, TASK_TIMEOUT_MS, 'task ' .. task.name .. ' did not end: ' .. task.status)
end

-- Sequence: the dependencies run in order, then the task. Each one runs in
-- its own options.cwd under the project, with its own options.env.
do
  local project, log = make_project({
    logging_task('first', { options = { cwd = 'sub', env = { MARK = 'one' } } }),
    logging_task('second'),
    logging_task('all', { dependsOn = { 'first', 'second' }, dependsOrder = 'sequence' }),
  })
  vim.fn.mkdir(vim.fs.joinpath(project, 'sub'), 'p')
  local task = assert(vscode_overseer.run(project, 'all'))
  wait_done(task)
  local sub = vim.fs.joinpath(project, 'sub')
  assert(task.status == 'SUCCESS', 'sequence status ' .. task.status)
  assert(
    vim.deep_equal(log_lines(log), {
      'first ' .. sub .. ' one',
      'second ' .. sub .. ' ',
      'all ' .. sub .. ' ',
    }),
    'sequence log ' .. vim.inspect(log_lines(log))
  )
end

-- Parallel: both dependencies run before the task. A dependency with
-- dependencies of its own keeps its order inside the parallel group.
do
  local project, log = make_project({
    logging_task('slow', { command = 'sleep 0.3 && printf "slow\\n" >> ../run.log' }),
    logging_task('inner'),
    logging_task('chain', { dependsOn = { 'slow', 'inner' }, dependsOrder = 'sequence' }),
    logging_task('quick', { command = 'printf "quick\\n" >> ../run.log' }),
    { label = 'top', dependsOn = { 'chain', 'quick' } },
  })
  vim.fn.mkdir(vim.fs.joinpath(project, 'sub'), 'p')
  local task = assert(vscode_overseer.run(project, 'top'))
  wait_done(task)
  assert(task.status == 'SUCCESS', 'parallel status ' .. task.status)
  local lines = vim.tbl_map(function(line)
    return line:match('^%S+')
  end, log_lines(log))
  -- quick does not wait for the slow chain, and inner waits for slow.
  assert(
    vim.deep_equal(lines, { 'quick', 'slow', 'inner', 'chain' }),
    'parallel log ' .. vim.inspect(lines)
  )
end

-- A failed dependency fails the task, and the task's own command does not
-- run. Overseer's dependencies component would leave the task PENDING.
do
  local project, log = make_project({
    { label = 'broken', type = 'shell', command = 'exit 3' },
    logging_task('after', { dependsOn = 'broken' }),
  })
  vim.fn.mkdir(vim.fs.joinpath(project, 'sub'), 'p')
  local task = assert(vscode_overseer.run(project, 'after'))
  wait_done(task)
  assert(task.status == 'FAILURE', 'failed dependency status ' .. task.status)
  assert(#log_lines(log) == 0, 'the task ran after a failed dependency')
end

-- A task that two dependencies share runs once, as in VS Code, and both
-- dependents wait for it.
do
  local project, log = make_project({
    logging_task('shared'),
    logging_task('left', { dependsOn = 'shared' }),
    logging_task('right', { dependsOn = 'shared' }),
    logging_task('both', { dependsOn = { 'left', 'right' } }),
  })
  vim.fn.mkdir(vim.fs.joinpath(project, 'sub'), 'p')
  local task = assert(vscode_overseer.run(project, 'both'))
  wait_done(task)
  assert(task.status == 'SUCCESS', 'diamond status ' .. task.status)
  local labels = vim.tbl_map(function(line)
    return vim.split(line, ' ', { plain = true })[1]
  end, log_lines(log))
  table.sort(labels, function(first, second)
    return first < second
  end)
  assert(
    vim.deep_equal(labels, { 'both', 'left', 'right', 'shared' }),
    'diamond ran ' .. vim.inspect(log_lines(log))
  )
  local lines = log_lines(log)
  assert(lines[1]:find('^shared '), 'shared did not run first: ' .. vim.inspect(lines))
  assert(lines[4]:find('^both '), 'both did not run last: ' .. vim.inspect(lines))
end

-- An untrusted file runs nothing.
do
  local project = make_project({ logging_task('any') }, false)
  local task, err = vscode_overseer.run(project, 'any')
  assert(task == nil and err and err:find('not trusted', 1, true), 'untrusted: ' .. tostring(err))
end

-- The provider lists the labels of the nearest tasks.json above the search
-- folder, each once: Overseer's own tasks.json reader is off.
do
  local project = make_project({
    logging_task('listed'),
    logging_task('secret', { hide = true }),
  })
  local search_dir = vim.fs.joinpath(project, 'deep', 'er')
  vim.fn.mkdir(search_dir, 'p')
  local names
  template.list({ dir = search_dir }, function(templates)
    names = vim.tbl_map(function(tmpl)
      return tmpl.name
    end, templates)
  end)
  helpers.wait_for(function()
    return names ~= nil
  end, TASK_TIMEOUT_MS, 'no template list')
  local count = 0
  for _, name in ipairs(names) do
    if name == 'listed' then
      count = count + 1
    end
    assert(name ~= 'secret', 'a hidden task is listed')
  end
  assert(count == 1, ('listed is in the list %d times: %s'):format(count, vim.inspect(names)))

  -- The builder reads the file when the task runs, so the run is from the
  -- project of the search folder and not from the cwd of nvim.
  local _, log = project, vim.fs.joinpath(project, 'run.log')
  vim.fn.mkdir(vim.fs.joinpath(project, 'sub'), 'p')
  local task
  overseer.run_task({ name = 'listed', search_params = { dir = search_dir } }, function(new_task)
    task = new_task
  end)
  helpers.wait_for(function()
    return task ~= nil and task:is_complete()
  end, TASK_TIMEOUT_MS, 'the listed task did not run')
  assert(task.status == 'SUCCESS', 'listed status ' .. task.status)
  assert(log_lines(log)[1]:match('^listed '), 'listed log ' .. vim.inspect(log_lines(log)))
end

-- The rerun reads the file again: an edit since the last run counts.
do
  local project, log = make_project({
    { label = 'again', type = 'shell', command = 'printf "old\\n" >> run.log' },
  })
  wait_done(assert(vscode_overseer.run(project, 'again')))
  local path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile({
    vim.json.encode({
      version = '2.0.0',
      tasks = { { label = 'again', type = 'shell', command = 'printf "new\\n" >> run.log' } },
    }),
  }, path)
  helpers.trust(path)
  wait_done(assert(vscode_overseer.run_last()))
  assert(
    vim.deep_equal(log_lines(log), { 'old', 'new' }),
    'rerun log ' .. vim.inspect(log_lines(log))
  )
end

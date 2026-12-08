-- The configs of .vscode/launch.json start in nvim-dap after their
-- preLaunchTask, run in overseer.nvim. A config that cannot run, and a
-- task that fails or is cancelled, must stop the session before the
-- adapter starts: else the debugger runs old output. No adapter starts
-- here: the spec calls each config as nvim-dap does before the adapter.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local ABORT_FIELD = 'vscode_launch_abort'
local LISTENER_KEY = 'vscode_compat.dap_bridge'

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local bridge = require('vscode_compat.integration.dap')

vim.env.SHELL = '/bin/sh'

-- The bridge is in place of the launch.json provider of nvim-dap.
assert(dap.providers.configs['dap.launch.json'] == nil, 'the nvim-dap launch.json provider is on')
assert(
  dap.providers.configs['vscode.launch.json'] == bridge.configs,
  'the bridge is not a provider'
)

local notes = {}
vim.notify = function(message)
  table.insert(notes, message)
end

---@param launch table
---@param tasks table[]
---@return string project, string log
local function make_project(launch, tasks)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local files = {
    ['launch.json'] = vim.tbl_extend('force', { version = '0.2.0' }, launch),
    ['tasks.json'] = { version = '2.0.0', tasks = tasks },
  }
  for name, data in pairs(files) do
    local path = vim.fs.joinpath(project, '.vscode', name)
    vim.fn.writefile({ vim.json.encode(data) }, path)
    helpers.trust(path)
  end
  return project, vim.fs.joinpath(project, 'run.log')
end

---@param label string
---@param command string?
---@return table
local function logging_task(label, command)
  return {
    label = label,
    type = 'shell',
    command = command or ('printf "%s\\n" >> run.log'):format(label),
  }
end

---@param log string
---@return string[]
local function log_lines(log)
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

-- The configs that the provider gives for a buffer of a file in project.
---@param project string
---@return table<string, table>
local function configs_of(project)
  local file = vim.fs.joinpath(project, 'main.py')
  vim.fn.writefile({ 'print(1)' }, file)
  vim.cmd.edit(file)
  local by_name = {}
  for _, config in ipairs(bridge.configs(vim.api.nvim_get_current_buf())) do
    by_name[config.name] = config
  end
  return by_name
end

-- Calls the config as nvim-dap does: in a coroutine, before the adapter.
---@param config table
---@return table prepared
local function prepare(config)
  local prepared
  coroutine.wrap(function()
    prepared = config()
  end)()
  helpers.wait_for(function()
    return prepared ~= nil
  end, TASK_TIMEOUT_MS, 'the config did not resolve')
  return prepared
end

---@param prepared table
---@return boolean
local function is_aborted(prepared)
  return prepared[ABORT_FIELD] == dap.ABORT
end

local python = { type = 'python', request = 'launch', program = '${file}' }

-- The preLaunchTask runs first, and the resolved config comes after it.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'built', preLaunchTask = 'build' }),
    },
  }, { logging_task('build') })
  local prepared = prepare(configs_of(project).built)
  assert(not is_aborted(prepared), 'built aborted: ' .. vim.inspect(notes))
  assert(vim.deep_equal(log_lines(log), { 'build' }), 'build log ' .. vim.inspect(log_lines(log)))
  assert(
    prepared.program == vim.fs.joinpath(project, 'main.py'),
    'program ' .. tostring(prepared.program)
  )
  assert(prepared.preLaunchTask == nil, 'preLaunchTask goes to the adapter')
end

-- A failed preLaunchTask stops the session.
do
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'broken', preLaunchTask = 'fail' }),
    },
  }, { logging_task('fail', 'exit 3') })
  notes = {}
  assert(is_aborted(prepare(configs_of(project).broken)), 'a failed preLaunchTask did not stop it')
  -- Overseer gives its own notice of the failure too.
  local told = vim.iter(notes):any(function(note)
    return note:find('launch broken: preLaunchTask fail ended with FAILURE', 1, true) ~= nil
  end)
  assert(told, vim.inspect(notes))
end

-- A preLaunchTask that the user stops stops the session.
do
  local project = make_project({
    configurations = { vim.tbl_extend('force', python, { name = 'slow', preLaunchTask = 'wait' }) },
  }, { logging_task('wait', 'sleep 30') })
  local config = configs_of(project).slow
  local prepared
  coroutine.wrap(function()
    prepared = config()
  end)()
  local task_list = require('overseer.task_list')
  local task
  helpers.wait_for(function()
    task = vim.iter(task_list.list_tasks()):find(function(candidate)
      return candidate.name == 'wait' and candidate:is_running()
    end)
    return task ~= nil
  end, TASK_TIMEOUT_MS, 'the preLaunchTask did not start')
  task:stop()
  helpers.wait_for(function()
    return prepared ~= nil
  end, TASK_TIMEOUT_MS, 'a stopped preLaunchTask did not end the wait')
  assert(is_aborted(prepared), 'a cancelled preLaunchTask did not stop it')
end

-- A config that cannot run stops before its preLaunchTask runs.
do
  local project, log = make_project({
    configurations = {
      { name = 'unknown', type = 'nosuch', request = 'launch', preLaunchTask = 'build' },
      vim.tbl_extend('force', python, { name = 'missing', preLaunchTask = 'nothere' }),
    },
  }, { logging_task('build') })
  local configs = configs_of(project)
  assert(is_aborted(prepare(configs.unknown)), 'an unknown type did not stop it')
  assert(#log_lines(log) == 0, 'the preLaunchTask ran for a config that cannot run')
  assert(is_aborted(prepare(configs.missing)), 'a missing preLaunchTask did not stop it')
end

-- A preLaunchTask that never ends must not keep the start waiting: after
-- the timeout of the bridge (10 min) the task stops and the start aborts
-- with a message. The spec makes only that one timer short, so the limit
-- stays a private constant of the bridge.
do
  local BRIDGE_TIMEOUT_MS = 10 * 60 * 1000
  local SHORT_TIMEOUT_MS = 300
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'hung', preLaunchTask = 'forever' }),
    },
  }, { logging_task('forever', 'while :; do sleep 1; done') })
  local configs = configs_of(project)

  local real_new_timer = vim.uv.new_timer
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.uv.new_timer = function()
    local timer = assert(real_new_timer())
    return setmetatable({
      start = function(_, timeout, repeat_ms, callback)
        if timeout == BRIDGE_TIMEOUT_MS then
          timeout = SHORT_TIMEOUT_MS
        end
        return timer:start(timeout, repeat_ms, callback)
      end,
    }, {
      __index = function(_, method)
        return function(_, ...)
          return timer[method](timer, ...)
        end
      end,
    })
  end
  notes = {}
  local ok, prepared = pcall(prepare, configs.hung)
  vim.uv.new_timer = real_new_timer
  assert(ok, prepared)

  assert(is_aborted(prepared), 'a preLaunchTask that never ends did not stop the start')
  local told = vim.iter(notes):any(function(note)
    return note:find('preLaunchTask forever did not end in 600 s', 1, true) ~= nil
  end)
  assert(told, 'timeout notes ' .. vim.inspect(notes))
  local task = vim.iter(require('overseer.task_list').list_tasks()):find(function(candidate)
    return candidate.name == 'forever'
  end)
  vim.wait(TASK_TIMEOUT_MS, function()
    return task == nil or not task:is_running()
  end)
  assert(task and not task:is_running(), 'the task still runs after the timeout')
end

-- A config whose adapter nvim-dap does not have stops before its
-- preLaunchTask: a Java build must not run when jdtls has not registered
-- the java adapter yet. A compound checks all its members before its own
-- preLaunchTask, for the same reason. A member that needs an input has no
-- config before its prompt, but its type is known, so it is checked too.
do
  local saved_java = dap.adapters.java
  dap.adapters.java = nil
  local java = { type = 'java', request = 'launch', mainClass = 'Main' }
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', java, { name = 'no_adapter', preLaunchTask = 'build' }),
      vim.tbl_extend('force', java, { name = 'member' }),
      vim.tbl_extend('force', python, { name = 'other_member' }),
      vim.tbl_extend('force', java, { name = 'asked_member', args = '${input:env}' }),
    },
    inputs = { { id = 'env', type = 'promptString', description = 'Env' } },
    compounds = {
      { name = 'both', configurations = { 'other_member', 'member' }, preLaunchTask = 'build' },
      {
        name = 'asked',
        configurations = { 'other_member', 'asked_member' },
        preLaunchTask = 'build',
      },
    },
  }, { logging_task('build') })
  local configs = configs_of(project)
  notes = {}
  -- The real prompt blocks a headless nvim. The check must stop the start
  -- before any prompt.
  local real_input = vim.ui.input
  local prompts = 0
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.ui.input = function(_, on_confirm)
    prompts = prompts + 1
    on_confirm('staging')
  end
  assert(is_aborted(prepare(configs.no_adapter)), 'a missing adapter did not stop it')
  assert(is_aborted(prepare(configs.both)), 'a member with no adapter did not stop the compound')
  assert(
    is_aborted(prepare(configs.asked)),
    'a member with an input and no adapter did not stop the compound'
  )
  vim.ui.input = real_input
  assert(#log_lines(log) == 0, 'the preLaunchTask ran for a missing adapter')
  assert(prompts == 0, 'an input was asked before the adapter check')
  assert(
    #notes == 3
      and notes[1]:find('type java has no adapter registered in nvim-dap. nvim-jdtls', 1, true)
      and notes[2]:find('launch member', 1, true)
      and notes[3]:find('launch asked_member', 1, true),
    'missing adapter notes ' .. vim.inspect(notes)
  )
  dap.adapters.java = saved_java
end

-- A debug port that expands to nothing cannot connect, so the start stops
-- before its preLaunchTask runs. The design asks to block the start, not
-- only to warn in :VscodeValidate.
do
  vim.env.BRIDGE_NO_PORT = nil
  local attach = { type = 'python', request = 'attach', preLaunchTask = 'build' }
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', attach, { name = 'no_port', port = '${env:BRIDGE_NO_PORT}' }),
      vim.tbl_extend('force', attach, {
        name = 'no_connect_port',
        connect = { host = '127.0.0.1', port = '${env:BRIDGE_NO_PORT}' },
      }),
    },
  }, { logging_task('build') })
  local configs = configs_of(project)
  notes = {}
  assert(is_aborted(prepare(configs.no_port)), 'an empty port did not stop it')
  assert(is_aborted(prepare(configs.no_connect_port)), 'an empty connect.port did not stop it')
  assert(#log_lines(log) == 0, 'the preLaunchTask ran for an empty port')
  assert(
    #notes == 2 and notes[1]:find('port is empty', 1, true),
    'empty port notes ' .. vim.inspect(notes)
  )
end

-- The call reads the file again: an edit after the list counts.
do
  local project = make_project({
    configurations = { vim.tbl_extend('force', python, { name = 'edited', args = { 'old' } }) },
  }, {})
  local config = configs_of(project).edited
  local path = vim.fs.joinpath(project, '.vscode', 'launch.json')
  vim.fn.writefile({
    vim.json.encode({
      version = '0.2.0',
      configurations = { vim.tbl_extend('force', python, { name = 'edited', args = { 'new' } }) },
    }),
  }, path)
  helpers.trust(path)
  local prepared = prepare(config)
  assert(vim.deep_equal(prepared.args, { 'new' }), 'args ' .. vim.inspect(prepared.args))
end

-- The postDebugTask runs once, when its own session closes.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'cleaned', postDebugTask = 'clean' }),
    },
  }, { logging_task('clean') })
  local prepared = prepare(configs_of(project).cleaned)
  local session = { config = prepared, on_close = {} }
  dap.listeners.before.launch[LISTENER_KEY](session, {})
  -- A second session of the same config without its own prepare gets none.
  local other = { config = prepared, on_close = {} }
  dap.listeners.before.launch[LISTENER_KEY](other, {})
  assert(other.on_close[LISTENER_KEY] == nil, 'the postDebugTask belongs to two sessions')
  assert(#log_lines(log) == 0, 'the postDebugTask ran before the session closed')
  session.on_close[LISTENER_KEY](session)
  helpers.wait_for(function()
    return #log_lines(log) == 1
  end, TASK_TIMEOUT_MS, 'the postDebugTask did not run')
  assert(vim.deep_equal(log_lines(log), { 'clean' }), 'clean log ' .. vim.inspect(log_lines(log)))
end

-- The postDebugTask asks its inputs, as VS Code does, and runs with the
-- answers. A run with no answers fails at the input.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'tagged', postDebugTask = 'tag' }),
    },
  }, {})
  local tasks_path = vim.fs.joinpath(project, '.vscode', 'tasks.json')
  vim.fn.writefile({
    vim.json.encode({
      version = '2.0.0',
      tasks = { logging_task('tag', 'printf "${input:tag}\\n" >> run.log') },
      inputs = { { id = 'tag', type = 'promptString', description = 'Tag' } },
    }),
  }, tasks_path)
  helpers.trust(tasks_path)
  local real_input = vim.ui.input
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.ui.input = function(_, on_confirm)
    on_confirm('v2')
  end
  local session = { config = prepare(configs_of(project).tagged), on_close = {} }
  dap.listeners.before.launch[LISTENER_KEY](session, {})
  notes = {}
  session.on_close[LISTENER_KEY](session)
  local ran = vim.wait(TASK_TIMEOUT_MS, function()
    return #log_lines(log) == 1
  end, 50)
  vim.ui.input = real_input
  assert(ran, 'the postDebugTask did not run: ' .. vim.inspect(notes))
  assert(vim.deep_equal(log_lines(log), { 'v2' }), 'tag log ' .. vim.inspect(log_lines(log)))
end

-- A background preLaunchTask is ready at the first line that matches its
-- endsPattern, and keeps running in the session. With no endsPattern the
-- bridge cannot tell when it is ready, so the session stops.
do
  local serve = {
    label = 'serve',
    type = 'shell',
    command = 'printf "starting\\nready in 42 ms\\n"; sleep 30',
    isBackground = true,
    problemMatcher = {
      background = { beginsPattern = 'starting', endsPattern = 'ready in \\d+ ms' },
    },
  }
  local blind = vim.tbl_extend('force', serve, { label = 'blind', problemMatcher = {} })
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'served', preLaunchTask = 'serve' }),
      vim.tbl_extend('force', python, { name = 'unready', preLaunchTask = 'blind' }),
    },
  }, { serve, blind })
  local configs = configs_of(project)
  local prepared = prepare(configs.served)
  assert(not is_aborted(prepared), 'served aborted: ' .. vim.inspect(notes))
  local task = vim.iter(require('overseer.task_list').list_tasks()):find(function(candidate)
    return candidate.name == 'serve'
  end)
  assert(task and task:is_running(), 'the background task did not keep running')

  -- A second start uses the task that is ready and runs, as VS Code does.
  -- A second copy of a server cannot bind its port.
  local again = prepare(configs.served)
  assert(not is_aborted(again), 'the second start aborted: ' .. vim.inspect(notes))
  local running = vim.iter(require('overseer.task_list').list_tasks()):filter(function(candidate)
    return candidate.name == 'serve' and candidate:is_running()
  end)
  assert(#running:totable() == 1, 'the second start ran the background task again')
  task:stop()

  -- When the task has ended, the next start runs it again.
  vim.wait(TASK_TIMEOUT_MS, function()
    return task:is_complete()
  end)
  local restarted = prepare(configs.served)
  assert(not is_aborted(restarted), 'the start after the end aborted: ' .. vim.inspect(notes))
  local fresh = vim.iter(require('overseer.task_list').list_tasks()):find(function(candidate)
    return candidate.name == 'serve' and candidate:is_running()
  end)
  assert(fresh and fresh ~= task, 'the start after the end did not run the task again')
  fresh:stop()

  notes = {}
  assert(
    is_aborted(prepare(configs.unready)),
    'a background task with no endsPattern did not stop it'
  )
  local told = vim.iter(notes):any(function(note)
    return note:find('needs background.endsPattern', 1, true) ~= nil
  end)
  assert(told, vim.inspect(notes))
end

-- A background preLaunchTask that ends with exit 0 before its endsPattern
-- matched is not ready: the server it should start is not there, so the
-- session stops. VS Code starts the session in this case. A task that
-- prints the ready line and then ends at once was ready, so it starts.
do
  local background = {
    type = 'shell',
    isBackground = true,
    problemMatcher = { background = { beginsPattern = 'starting', endsPattern = 'ready' } },
  }
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'never_ready', preLaunchTask = 'quits' }),
      vim.tbl_extend('force', python, { name = 'ready_then_end', preLaunchTask = 'brief' }),
    },
  }, {
    vim.tbl_extend('force', background, { label = 'quits', command = 'printf "starting\\n"' }),
    vim.tbl_extend('force', background, {
      label = 'brief',
      command = 'printf "starting\\nready\\n"',
    }),
  })
  local configs = configs_of(project)
  notes = {}
  assert(is_aborted(prepare(configs.never_ready)), 'an exit 0 before ready did not stop it')
  local told_not_ready = vim.iter(notes):any(function(note)
    return note:find('preLaunchTask quits ended before its endsPattern matched', 1, true) ~= nil
  end)
  assert(told_not_ready, 'never ready notes ' .. vim.inspect(notes))
  notes = {}
  local prepared = prepare(configs.ready_then_end)
  assert(not is_aborted(prepared), 'a ready line then exit 0 stopped it: ' .. vim.inspect(notes))
end

-- A fake session of nvim-dap: it records the terminate requests.
---@param id integer
---@param config table
---@return table
local function fake_session(id, config)
  return {
    id = id,
    config = config,
    on_close = {},
    capabilities = { supportsTerminateRequest = true },
    terminated = 0,
    request = function(self, command, _, on_result)
      assert(on_result, 'a request with no callback waits in the coroutine of the caller')
      if command == 'terminate' then
        self.terminated = self.terminated + 1
      end
    end,
  }
end

-- nvim-dap calls the on_session listeners when dap.run makes the session,
-- before the adapter answers a request.
---@param session table
local function create_session(session)
  for _, on_session in pairs(dap.listeners.on_session) do
    on_session(nil, session)
  end
end

---@param session table
local function start_session(session)
  create_session(session)
  dap.listeners.before.launch[LISTENER_KEY](session, {})
end

---@param session table
local function close_session(session)
  session.closed = true
  for _, on_close in pairs(session.on_close) do
    on_close(session)
  end
end

-- The adapter can fail to start after the preLaunchTask passed. The
-- postDebugTask and the watcher of that start must not go to a later
-- session of the same name that no prepare started.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, {
        name = 'failed start',
        postDebugTask = 'clean',
        serverReadyAction = { action = 'openExternally', pattern = 'listening on port ([0-9]+)' },
      }),
    },
  }, { logging_task('clean') })
  local prepared = prepare(configs_of(project)['failed start'])
  assert(not is_aborted(prepared), 'failed start aborted: ' .. vim.inspect(notes))
  -- No session starts for prepared: the adapter failed.

  local plain = fake_session(301, { name = 'failed start', type = 'python', request = 'launch' })
  start_session(plain)
  assert(plain.on_close[LISTENER_KEY] == nil, 'a stale postDebugTask went to a plain session')
  assert(
    dap.listeners.after.event_output['vscode_compat.server_ready.output.301'] == nil,
    'a stale serverReadyAction watcher went to a plain session'
  )
  close_session(plain)
  vim.wait(100)
  assert(
    #log_lines(log) == 0,
    'the postDebugTask of a failed start ran: ' .. vim.inspect(log_lines(log))
  )

  -- A real start of the same name still gets its own.
  local started = fake_session(302, prepare(configs_of(project)['failed start']))
  start_session(started)
  assert(started.on_close[LISTENER_KEY], 'the session of a prepare got no postDebugTask')
  close_session(started)
  helpers.wait_for(function()
    return #log_lines(log) == 1
  end, TASK_TIMEOUT_MS, 'the postDebugTask of the real start did not run')
end

-- A record of a start whose adapter failed is dropped by the next prepare
-- when it is older than the max age, and kept when it is younger.
do
  local PENDING_MAX_AGE_NS = 10 * 60 * 1e9
  local SECOND_NS = 1e9
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'aged', postDebugTask = 'clean' }),
    },
  }, { logging_task('clean') })
  local config = configs_of(project).aged
  local now = 0
  bridge.set_clock_for_test(function()
    return now
  end)

  local young = prepare(config)
  local old = prepare(config)
  now = PENDING_MAX_AGE_NS - SECOND_NS
  prepare(config)
  local kept = fake_session(311, young)
  start_session(kept)
  assert(kept.on_close[LISTENER_KEY], 'a record younger than the max age was dropped')

  now = PENDING_MAX_AGE_NS + SECOND_NS
  prepare(config)
  local dropped = fake_session(312, old)
  start_session(dropped)
  assert(dropped.on_close[LISTENER_KEY] == nil, 'a record older than the max age stays')

  bridge.set_clock_for_test(vim.uv.hrtime)
end

-- A compound runs its preLaunchTask once, then starts each of its configs.
-- The picker runs the first one; the bridge starts the others.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'api' }),
      vim.tbl_extend('force', python, { name = 'worker', args = { 'w' } }),
    },
    compounds = {
      {
        name = 'both',
        configurations = { 'api', 'worker' },
        preLaunchTask = 'build',
        stopAll = true,
      },
      { name = 'broken', configurations = { 'api' }, preLaunchTask = 'fail' },
      { name = 'unknown', configurations = { 'api', 'nosuch' } },
      { name = 'folder', configurations = { { name = 'api', folder = 'web' } } },
      { name = 'empty' },
    },
  }, { logging_task('build'), logging_task('fail', 'exit 3') })

  local runs = {}
  local real_run = dap.run
  ---@diagnostic disable-next-line: duplicate-set-field
  dap.run = function(config, opts)
    table.insert(runs, { config = config, opts = opts })
  end

  local configs = configs_of(project)
  local first = prepare(configs.both)
  assert(not is_aborted(first), 'both aborted: ' .. vim.inspect(notes))
  assert(first.name == 'api', 'the picker runs ' .. tostring(first.name))
  assert(vim.deep_equal(log_lines(log), { 'build' }), 'build log ' .. vim.inspect(log_lines(log)))
  assert(#runs == 1, 'runs ' .. #runs)
  assert(runs[1].opts and runs[1].opts.new == true, 'a member restarts a session of the same name')
  local second = prepare(runs[1].config)
  assert(second.name == 'worker' and vim.deep_equal(second.args, { 'w' }), vim.inspect(second))
  assert(vim.deep_equal(log_lines(log), { 'build' }), 'the compound task ran more than once')

  -- stopAll, as in VS Code: a member that the user stops stops the other
  -- members, once. A program that ends by itself, or a restart, does not.
  -- The request goes through session:request, as dap.terminate and
  -- Session:disconnect send it. The fake never answers: debugpy can send
  -- terminated and exit with no answer to terminate.
  ---@param session table
  ---@param command string
  ---@param arguments table?
  local function stop_request(session, command, arguments)
    session:request(command, arguments or vim.empty_dict(), function() end)
  end
  local api = fake_session(101, first)
  local worker = fake_session(102, second)
  start_session(api)
  start_session(worker)
  stop_request(api, 'disconnect', { restart = true })
  close_session(api)
  vim.wait(50)
  assert(worker.terminated == 0, 'a restart or an end of the program stopped the others')

  -- A new start of the compound makes a new group.
  runs = {}
  local api2 = fake_session(103, prepare(configs.both))
  local worker2 = fake_session(104, prepare(runs[1].config))
  start_session(api2)
  start_session(worker2)
  stop_request(api2, 'terminate')
  close_session(api2)
  helpers.wait_for(function()
    return worker2.terminated == 1
  end, TASK_TIMEOUT_MS, 'stopAll did not stop the other member')
  -- The terminate that the bridge sends to worker2, and a terminate that the
  -- user sends after it, must not start a second stop. The counts include
  -- the terminate of the user on each session.
  stop_request(worker2, 'terminate')
  close_session(worker2)
  vim.wait(50)
  assert(api2.terminated == 1 and worker2.terminated == 2, 'stopAll stopped a member twice')

  -- debugpy answers launch late, so the user can stop a member before the
  -- answer to launch. The stop must stop the other members too.
  runs = {}
  local api4 = fake_session(106, prepare(configs.both))
  local worker4 = fake_session(107, prepare(runs[1].config))
  create_session(api4)
  create_session(worker4)
  stop_request(api4, 'terminate')
  -- The answers to launch come after the stop. The second on_session call
  -- for a member must not stop it a second time.
  start_session(api4)
  start_session(worker4)
  close_session(api4)
  helpers.wait_for(function()
    return worker4.terminated >= 1
  end, TASK_TIMEOUT_MS, 'a stop before the answer to launch did not stop the other member')
  vim.wait(50)
  assert(worker4.terminated == 1, 'stopAll stopped a member twice')
  close_session(worker4)

  -- run_last runs the last config that went to dap.run, which is the last
  -- member that the bridge started. It must start the whole compound
  -- again, with a new group, as VS Code starts the compound again.
  local last_member = runs[#runs].config
  runs = {}
  local again = prepare(last_member)
  assert(not is_aborted(again), 'run_last aborted: ' .. vim.inspect(notes))
  assert(again.name == 'api', 'run_last ran ' .. tostring(again.name) .. ', not the compound')
  assert(#runs == 1, 'run_last started ' .. #runs .. ' other members')
  assert(
    vim.deep_equal(log_lines(log), { 'build', 'build', 'build', 'build' }),
    'run_last did not run the compound task: ' .. vim.inspect(log_lines(log))
  )
  local worker3 = fake_session(105, prepare(runs[1].config))
  start_session(worker3)
  vim.wait(50)
  assert(worker3.terminated == 0, 'run_last joined the stopped group')
  close_session(worker3)

  runs = {}
  notes = {}
  assert(is_aborted(prepare(configs.broken)), 'a failed compound preLaunchTask did not stop it')
  assert(#runs == 0, 'a member started after the compound task failed')
  notes = {}
  assert(is_aborted(prepare(configs.unknown)), 'an unknown member did not stop it')
  assert(#runs == 0, 'a member started for a compound that cannot run')
  local told = vim.iter(notes):any(function(note)
    return note:find("Could not find launch configuration 'nosuch'", 1, true) ~= nil
  end)
  assert(told, vim.inspect(notes))
  assert(is_aborted(prepare(configs.folder)), 'a member in another folder did not stop it')
  notes = {}
  assert(is_aborted(prepare(configs.empty)), 'a compound with no configurations did not stop it')
  told = vim.iter(notes):any(function(note)
    return note:find('Compound must have "configurations" attribute set', 1, true) ~= nil
  end)
  assert(told, vim.inspect(notes))
  dap.run = real_run
end

-- serverReadyAction goes to the serverReadyAction watcher, not to the adapter.
do
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, {
        name = 'server',
        serverReadyAction = { action = 'openExternally', pattern = 'listening on port ([0-9]+)' },
      }),
      vim.tbl_extend('force', python, {
        name = 'bad action',
        serverReadyAction = { action = 'openExternally', pattern = '(?<name>x)' },
      }),
    },
  }, {})
  local configs = configs_of(project)
  local prepared = prepare(configs.server)
  assert(not is_aborted(prepared), 'server aborted: ' .. vim.inspect(notes))
  assert(prepared.serverReadyAction == nil, 'serverReadyAction goes to the adapter')
  local session = fake_session(201, prepared)
  start_session(session)
  local key = 'vscode_compat.server_ready.output.201'
  assert(dap.listeners.after.event_output[key], 'no serverReadyAction listener')
  close_session(session)
  assert(dap.listeners.after.event_output[key] == nil, 'the listener stays after close')
  assert(is_aborted(prepare(configs['bad action'])), 'a bad serverReadyAction did not stop it')
end

-- A config that serverReadyAction starts is a launch.json config too: its
-- variables are expanded, and a type with no adapter does not start.
do
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, {
        name = 'web',
        serverReadyAction = {
          action = 'startDebugging',
          pattern = 'listening on port ([0-9]+)',
          config = {
            type = 'chrome',
            request = 'launch',
            name = 'Browser',
            url = 'http://localhost:3000',
            webRoot = '${workspaceFolder}/web',
          },
        },
      }),
    },
  }, {})
  local runs = {}
  local real_run = dap.run
  ---@diagnostic disable-next-line: duplicate-set-field
  dap.run = function(config, opts)
    table.insert(runs, { config = config, opts = opts })
  end
  -- Starts web, and gives what its server ready output starts.
  ---@param id integer
  ---@return table[] runs
  local function start_from_output(id)
    runs = {}
    local prepared = prepare(configs_of(project).web)
    assert(not is_aborted(prepared), 'web aborted: ' .. vim.inspect(notes))
    local session = fake_session(id, prepared)
    start_session(session)
    dap.listeners.after.event_output['vscode_compat.server_ready.output.' .. id](
      session,
      { category = 'stdout', output = 'listening on port 3000\n' }
    )
    close_session(session)
    return runs
  end

  local started = start_from_output(301)
  assert(#started == 1, 'runs ' .. #started .. ' ' .. vim.inspect(notes))
  assert(started[1].config.type == 'chrome', 'type ' .. tostring(started[1].config.type))
  assert(
    started[1].config.webRoot == vim.fs.joinpath(project, 'web'),
    'webRoot ' .. tostring(started[1].config.webRoot)
  )

  local launch_path = vim.fs.joinpath(project, '.vscode', 'launch.json')
  local launch_json = vim.json.decode(table.concat(vim.fn.readfile(launch_path), '\n'))
  launch_json.configurations[1].serverReadyAction.config.type = 'nosuch'
  vim.fn.writefile({ vim.json.encode(launch_json) }, launch_path)
  helpers.trust(launch_path)
  notes = {}
  assert(#start_from_output(302) == 0, 'a config with no adapter started')
  assert(#notes > 0, 'no message for a config with no adapter')
  dap.run = real_run
end

-- Two configs that start at the same time with the same preLaunchTask, as
-- the members of a compound do, run the task once. VS Code waits for a
-- task that runs, and does not start it again.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'one', preLaunchTask = 'slow' }),
      vim.tbl_extend('force', python, { name = 'two', preLaunchTask = 'slow' }),
    },
  }, { logging_task('slow', 'sleep 1; printf "slow\\n" >> run.log') })
  local configs = configs_of(project)
  local prepared = {}
  for _, name in ipairs({ 'one', 'two' }) do
    coroutine.wrap(function()
      prepared[name] = configs[name]()
    end)()
  end
  helpers.wait_for(function()
    return prepared.one ~= nil and prepared.two ~= nil
  end, TASK_TIMEOUT_MS, 'the configs did not resolve')
  assert(not is_aborted(prepared.one) and not is_aborted(prepared.two), vim.inspect(notes))
  assert(vim.deep_equal(log_lines(log), { 'slow' }), 'slow log ' .. vim.inspect(log_lines(log)))
end

-- debugWithChrome builds its own config, with the webRoot of VS Code,
-- ${workspaceFolder}, when the action has none. The bridge expands it.
do
  local project = make_project({
    configurations = {
      vim.tbl_extend('force', python, {
        name = 'chrome',
        serverReadyAction = { action = 'debugWithChrome', pattern = 'listening on port ([0-9]+)' },
      }),
    },
  }, {})
  local real_adapter = dap.adapters['pwa-chrome']
  dap.adapters['pwa-chrome'] = real_adapter or { type = 'executable', command = 'true' }
  local runs = {}
  local real_run = dap.run
  ---@diagnostic disable-next-line: duplicate-set-field
  dap.run = function(config, opts)
    table.insert(runs, { config = config, opts = opts })
  end
  local session = fake_session(401, prepare(configs_of(project).chrome))
  start_session(session)
  dap.listeners.after.event_output['vscode_compat.server_ready.output.401'](
    session,
    { category = 'stdout', output = 'listening on port 3000\n' }
  )
  close_session(session)
  dap.run = real_run
  dap.adapters['pwa-chrome'] = real_adapter
  assert(#runs == 1, 'runs ' .. #runs .. ' ' .. vim.inspect(notes))
  assert(runs[1].config.webRoot == project, 'webRoot ' .. tostring(runs[1].config.webRoot))
  assert(runs[1].config.url == 'http://localhost:3000', 'url ' .. tostring(runs[1].config.url))
end

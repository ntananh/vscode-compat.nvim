-- ${input:ID} of VS Code in tasks.json and launch.json. A task or a debug
-- config asks each input once, in order, and runs with the answers. A
-- cancelled prompt must stop the run: a task that runs with a guessed value
-- can change the wrong thing. A command input is not supported, and it
-- must stop the run before anything starts.
local helpers = require('helpers')

local TASK_TIMEOUT_MS = 5000
local ABORT_FIELD = 'vscode_launch_abort'
local CANCEL = {}

require('lazy').load({ plugins = { 'overseer.nvim', 'nvim-dap' } })
local dap = require('dap')
local bridge = require('config.vscode.integration.dap')
local variables = require('config.vscode.variables')
local launch = require('config.vscode.launch')
local variables = require('config.vscode.variables')
local vscode = require('config.vscode')
local vscode_overseer = require('config.vscode.integration.overseer')

vim.env.SHELL = '/bin/sh'

local notes = {}
vim.notify = function(message)
  table.insert(notes, message)
end

-- The replies of the stubs by prompt text, and the options of each prompt in
-- the order they were asked. A reply of CANCEL gives nil, as a cancelled
-- prompt does. With deferred set, the reply comes from the event loop, as
-- it does from a real prompt.
local replies = {}
local asked = {}
local deferred = false
local secret_replies = {}

---@param reply any
---@param callback fun(value: any)
local function answer(reply, callback)
  if reply == CANCEL then
    reply = nil
  end
  if deferred then
    vim.schedule(function()
      callback(reply)
    end)
  else
    callback(reply)
  end
end

---@diagnostic disable-next-line: duplicate-set-field
vim.ui.input = function(opts, on_confirm)
  table.insert(asked, { kind = 'input', opts = opts })
  answer(replies[opts.prompt], on_confirm)
end

vim.ui.select = function(items, opts, on_choice)
  table.insert(asked, { kind = 'select', items = items, opts = opts })
  local picked = replies[opts.prompt]
  if picked == CANCEL or picked == nil then
    return answer(CANCEL, on_choice)
  end
  for _, item in ipairs(items) do
    if item.value == picked then
      return answer(item, on_choice)
    end
  end
  error('the stub has no option ' .. tostring(picked))
end

---@diagnostic disable-next-line: duplicate-set-field
vim.fn.inputsecret = function(prompt)
  table.insert(asked, { kind = 'secret', opts = { prompt = prompt } })
  return secret_replies[prompt] or ''
end

---@param new_replies table
local function reply_with(new_replies)
  replies = new_replies
  asked = {}
  notes = {}
end

---@param launch_data table?
---@param tasks_data table?
---@return string project, string log
local function make_project(launch_data, tasks_data)
  local project = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local files = {
    ['launch.json'] = launch_data and vim.tbl_extend('force', { version = '0.2.0' }, launch_data),
    ['tasks.json'] = tasks_data and vim.tbl_extend('force', { version = '2.0.0' }, tasks_data),
  }
  for name, data in pairs(files) do
    local path = vim.fs.joinpath(project, '.vscode', name)
    vim.fn.writefile({ vim.json.encode(data) }, path)
    helpers.trust(path)
  end
  return project, vim.fs.joinpath(project, 'run.log')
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

-- Runs ask and waits for its callback.
---@param definitions table
---@param ids string[]
---@return table? answers, string? err
local function ask(definitions, ids)
  local finished, answers, err = false, nil, nil
  variables.ask_inputs(definitions, ids, function(got_answers, got_err)
    finished, answers, err = true, got_answers, got_err
  end)
  helpers.wait_for(function()
    return finished
  end, TASK_TIMEOUT_MS, 'ask did not call done')
  return answers, err
end

---@param inputs_list table[]
---@return table<string, table> definitions
local function parse(inputs_list)
  return assert(variables.parse_inputs(inputs_list, 'file.json'))
end

-- variables: the ids in a text, and the expansion with answers.
do
  assert(
    vim.deep_equal(variables.input_ids('${input:a} ${env:X} ${input:b} ${input:a}'), { 'a', 'b' }),
    'input_ids'
  )
  assert(vim.deep_equal(variables.input_ids('${workspaceFolder}'), {}), 'input_ids none')
  assert(variables.expand('/p', 'x ${input:a}', 'f', { a = '100%s' }) == 'x 100%s', 'answer')
  local _, err = variables.expand('/p', '${input:a}', 'f')
  assert(err == 'f: variable ${input:a} is not supported', 'without an answer: ' .. tostring(err))
  _, err = variables.expand('/p', '${input:a}', 'f', {})
  assert(err and err:find('is not supported', 1, true), 'unanswered id: ' .. tostring(err))
  local editor_text = variables.expand_in_editor(
    '/p',
    '${input:a}${file}',
    'f',
    { file = '/p/x' },
    { a = '1' }
  )
  assert(editor_text == '1/p/x', 'expand_in_editor ' .. tostring(editor_text))
end

-- parse: a wrong inputs list gives the position in the message.
do
  local _, err = variables.parse_inputs(
    { { id = 'a', type = 'promptString' }, { id = 'b', type = 'nope' } },
    'p.json'
  )
  assert(err and err:find('^p.json: inputs%[2%]: '), 'bad type: ' .. tostring(err))
  _, err = variables.parse_inputs({ { type = 'promptString' } }, 'p.json')
  assert(err and err:find('^p.json: inputs%[1%]: '), 'no id: ' .. tostring(err))
  _, err = variables.parse_inputs({ { id = 'a', type = 'pickString' } }, 'p.json')
  assert(err and err:find('^p.json: inputs%[1%]: .*options'), 'no options: ' .. tostring(err))
  _, err = variables.parse_inputs({ { id = 'a', type = 'pickString', options = { 1 } } }, 'p.json')
  assert(err and err:find('^p.json: inputs%[1%]: '), 'bad option: ' .. tostring(err))
  _, err = variables.parse_inputs('x', 'p.json')
  assert(err and err:find('^p.json: inputs must be'), 'not a list: ' .. tostring(err))
  assert(vim.deep_equal(variables.parse_inputs(nil, 'p.json'), {}), 'no inputs is empty')
end

-- ask: a prompt, with its description and default.
do
  reply_with({ ['Name?'] = 'bob' })
  local definitions = parse({
    { id = 'who', type = 'promptString', description = 'Name?', default = 'ann' },
  })
  local answers = assert(ask(definitions, { 'who' }))
  assert(answers.who == 'bob', 'prompt answer ' .. vim.inspect(answers))
  assert(asked[1].kind == 'input' and asked[1].opts.default == 'ann', vim.inspect(asked))
end

-- ask: an empty answer is an answer, and a password uses the secret prompt.
do
  reply_with({ ['Empty'] = '' })
  secret_replies = { ['Secret: '] = 'hunter2' }
  local definitions = parse({
    { id = 'empty', type = 'promptString', description = 'Empty' },
    { id = 'pw', type = 'promptString', description = 'Secret', password = true },
  })
  local answers = assert(ask(definitions, { 'empty', 'pw' }))
  assert(answers.empty == '', 'empty answer ' .. vim.inspect(answers))
  assert(answers.pw == 'hunter2', 'password ' .. vim.inspect(answers))
  assert(asked[2].kind == 'secret', 'a password must not use vim.ui.input')
  secret_replies = {}
end

-- ask: a pick takes strings and {label, value}, and shows the default first.
do
  reply_with({ Pick = 'v2' })
  local definitions = parse({
    {
      id = 'pick',
      type = 'pickString',
      description = 'Pick',
      options = { { label = 'One', value = 'v1' }, { label = 'Two', value = 'v2' }, 'plain' },
      default = 'plain',
    },
  })
  local answers = assert(ask(definitions, { 'pick' }))
  assert(answers.pick == 'v2', 'pick answer ' .. vim.inspect(answers))
  local items = asked[1].items
  assert(#items == 3, 'items ' .. vim.inspect(items))
  assert(items[1].value == 'plain', 'the default is not first ' .. vim.inspect(items))
  assert(asked[1].opts.format_item(items[2]) == 'One', 'a pick shows the label')

  reply_with({ Pick = 'plain' })
  answers = assert(ask(definitions, { 'pick' }))
  assert(answers.pick == 'plain', 'string option ' .. vim.inspect(answers))
end

-- ask: an id used twice in the ids is asked once, in order.
do
  reply_with({ A = 'x', B = 'y' })
  local definitions = parse({
    { id = 'a', type = 'promptString', description = 'A' },
    { id = 'b', type = 'promptString', description = 'B' },
  })
  local answers = assert(ask(definitions, { 'b', 'a', 'b' }))
  assert(answers.a == 'x' and answers.b == 'y', vim.inspect(answers))
  assert(#asked == 2, 'asked ' .. #asked .. ' times')
  assert(
    asked[1].opts.prompt == 'B' and asked[2].opts.prompt == 'A',
    'order ' .. vim.inspect(asked)
  )
end

-- ask: a cancel, an unknown id and a command stop it, and no later prompt shows.
do
  reply_with({ A = CANCEL, B = 'y' })
  local definitions = parse({
    { id = 'a', type = 'promptString', description = 'A' },
    { id = 'b', type = 'promptString', description = 'B' },
    { id = 'cmd', type = 'command', command = 'extension.pick' },
  })
  local answers, err = ask(definitions, { 'a', 'b' })
  assert(answers == nil and err == variables.INPUT_CANCELLED, 'cancel ' .. tostring(err))
  assert(#asked == 1, 'a prompt shows after a cancel')

  reply_with({})
  answers, err = ask(definitions, { 'missing' })
  ---@cast err string
  assert(answers == nil and err:find('missing', 1, true), 'undefined ' .. tostring(err))
  answers, err = ask(definitions, { 'cmd' })
  ---@cast err string
  assert(answers == nil and err:find('command', 1, true), 'command ' .. tostring(err))
  assert(#asked == 0, 'a prompt shows for an input that cannot run')

  -- Nothing is asked before the first prompt, so a command after a good id
  -- must not leave a prompt for the good id.
  reply_with({ B = 'y' })
  answers, err = ask(definitions, { 'b', 'cmd' })
  ---@cast err string
  assert(answers == nil and err:find('command', 1, true), 'late command ' .. tostring(err))
  assert(#asked == 0, 'a prompt shows before a command input is found')
end

local TASK_INPUTS = {
  { id = 'target', type = 'promptString', description = 'Target' },
  { id = 'mode', type = 'pickString', description = 'Mode', options = { 'fast', 'slow' } },
  { id = 'cmd', type = 'command', command = 'extension.pick' },
}

-- A task with inputs: its own and the ones of its dependsOn are asked, and
-- the task runs with the answers.
do
  local project, log = make_project(nil, {
    inputs = TASK_INPUTS,
    tasks = {
      {
        label = 'prep',
        type = 'shell',
        command = 'printf "prep %s\\n" "${input:mode}" >> run.log',
      },
      {
        label = 'main',
        type = 'shell',
        command = 'printf "main %s %s\\n" "${input:target}" "${input:target}" >> run.log',
        options = { env = { MODE = '${input:mode}' } },
        dependsOn = { 'prep' },
      },
    },
  })
  assert(
    vim.deep_equal(assert(vscode.task_input_ids(project, 'main')), { 'target', 'mode' }),
    'task_input_ids'
  )

  -- Without answers the run is refused, as before.
  local _, err = vscode_overseer.run(project, 'main')
  assert(err and err:find('is not supported', 1, true), 'run without answers: ' .. tostring(err))

  reply_with({ Target = 'app', Mode = 'fast' })
  local task, start_err
  vscode_overseer.start(project, 'main', function(started, failure)
    task, start_err = started, failure
  end)
  helpers.wait_for(function()
    return task ~= nil or start_err ~= nil
  end, TASK_TIMEOUT_MS, 'start did not call done')
  assert(task, 'start failed: ' .. tostring(start_err))
  wait_done(task)
  assert(task.status == 'SUCCESS', 'status ' .. task.status)
  assert(
    vim.deep_equal(log_lines(log), { 'prep fast', 'main app app' }),
    'log ' .. vim.inspect(log_lines(log))
  )
  assert(#asked == 2, 'target asked once: ' .. #asked)

  -- The rerun asks again.
  reply_with({ Target = 'other', Mode = 'slow' })
  deferred = true
  vscode_overseer.rerun()
  helpers.wait_for(function()
    return #log_lines(log) == 4
  end, TASK_TIMEOUT_MS, 'the rerun did not run')
  deferred = false
  assert(log_lines(log)[4] == 'main other other', 'rerun log ' .. vim.inspect(log_lines(log)))
end

-- A cancel starts no task. A command input starts no task and gives an error.
do
  local project, log = make_project(nil, {
    inputs = TASK_INPUTS,
    tasks = {
      {
        label = 'ask',
        type = 'shell',
        command = 'printf "ran\\n" >> run.log; echo ${input:target}',
      },
      { label = 'cmd', type = 'shell', command = 'printf "ran\\n" >> run.log; echo ${input:cmd}' },
      {
        label = 'undef',
        type = 'shell',
        command = 'printf "ran\\n" >> run.log; echo ${input:nope}',
      },
    },
  })
  local before = #require('overseer.task_list').list_tasks()

  reply_with({ Target = CANCEL })
  local task, err, called
  vscode_overseer.start(project, 'ask', function(started, failure)
    task, err, called = started, failure, true
  end)
  helpers.wait_for(function()
    return called
  end, TASK_TIMEOUT_MS, 'start did not call done after a cancel')
  assert(task == nil and err == variables.INPUT_CANCELLED, 'cancel gives ' .. tostring(err))

  for label, expected in pairs({ cmd = 'command', undef = 'nope' }) do
    called = false
    vscode_overseer.start(project, label, function(started, failure)
      task, err, called = started, failure, true
    end)
    helpers.wait_for(function()
      return called
    end, TASK_TIMEOUT_MS, 'start did not call done for ' .. label)
    assert(task == nil and err and err:find(expected, 1, true), label .. ' gives ' .. tostring(err))
  end
  vim.wait(200)
  assert(#log_lines(log) == 0, 'a task ran: ' .. vim.inspect(log_lines(log)))
  assert(#require('overseer.task_list').list_tasks() == before, 'a task was made')
end

-- validate: a defined input is fine, an undefined id and a command input are errors.
do
  local project = make_project(nil, {
    inputs = TASK_INPUTS,
    tasks = {
      { label = 'good', type = 'shell', command = 'echo ${input:target}' },
      { label = 'bad', type = 'shell', command = 'echo ${input:nope}' },
      { label = 'cmd', type = 'shell', command = 'echo ${input:cmd}' },
      { label = 'other', type = 'shell', command = 'echo ${config:x}' },
    },
  })
  local by_label = {}
  for _, diagnostic in ipairs(vscode.validate(project)) do
    assert(diagnostic.severity == vscode.SEVERITY.ERROR, vim.inspect(diagnostic))
    by_label[diagnostic.label] = diagnostic.message
  end
  assert(by_label.good == nil, 'a defined input is reported: ' .. tostring(by_label.good))
  assert(
    by_label.bad and by_label.bad:find('nope', 1, true),
    'undefined: ' .. tostring(by_label.bad)
  )
  assert(by_label.bad:find('not supported', 1, true) == nil, 'undefined reads as unsupported')
  assert(
    by_label.cmd and by_label.cmd:find('command', 1, true),
    'command: ' .. tostring(by_label.cmd)
  )
  assert(
    by_label.other and by_label.other:find('not supported', 1, true),
    'config still unsupported'
  )
end

-- launch.read: a config with unanswered ids is listed with its ids and no
-- config. With answers it expands.
do
  local project = make_project({
    inputs = { { id = 'arg', type = 'promptString', description = 'Arg' } },
    configurations = {
      {
        name = 'asks',
        type = 'python',
        request = 'launch',
        program = 'a.py',
        args = { '${input:arg}', '${input:arg}' },
      },
      { name = 'plain', type = 'python', request = 'launch', program = 'b.py' },
      { name = 'bad', type = 'python', request = 'nope', program = '${input:arg}' },
    },
  })
  local launch_file = assert(launch.read(project, {}))
  assert(
    launch_file.inputs.arg.type == 'promptString',
    'definitions ' .. vim.inspect(launch_file.inputs)
  )
  local entry = launch_file.configurations[1]
  assert(entry.err == nil and entry.config == nil, 'entry ' .. vim.inspect(entry))
  assert(vim.deep_equal(entry.input_ids, { 'arg' }), 'ids ' .. vim.inspect(entry.input_ids))
  assert(
    launch_file.configurations[2].config and launch_file.configurations[2].input_ids == nil,
    'plain'
  )
  assert(launch_file.configurations[3].err, 'a wrong request is still an error')

  launch_file = assert(launch.read(project, {}, { arg = 'v' }))
  assert(vim.deep_equal(launch_file.configurations[1].config.args, { 'v', 'v' }), 'expanded args')
end

local python = { type = 'python', request = 'launch', program = '${file}' }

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

-- A launch config with inputs is listed, asks in the coroutine of nvim-dap,
-- and resolves with the answers. The prompt can answer later.
do
  local project = make_project({
    inputs = { { id = 'arg', type = 'promptString', description = 'Arg' } },
    configurations = {
      vim.tbl_extend('force', python, { name = 'asks', args = { '${input:arg}' } }),
    },
  }, nil)
  local config = assert(configs_of(project).asks, 'the config with inputs is not listed')

  for _, is_deferred in ipairs({ false, true }) do
    deferred = is_deferred
    reply_with({ Arg = 'hello' })
    local prepared = prepare(config)
    assert(not is_aborted(prepared), 'asks aborted: ' .. vim.inspect(notes))
    assert(vim.deep_equal(prepared.args, { 'hello' }), 'args ' .. vim.inspect(prepared.args))
    assert(prepared.program == vim.fs.joinpath(project, 'main.py'), 'program ' .. prepared.program)
  end
  deferred = false

  reply_with({ Arg = CANCEL })
  assert(is_aborted(prepare(config)), 'a cancel did not stop the session')
end

-- An id that launch.json does not define, and a command input, stop the session.
do
  local project = make_project({
    inputs = { { id = 'cmd', type = 'command', command = 'extension.pick' } },
    configurations = {
      vim.tbl_extend('force', python, { name = 'undef', args = { '${input:nope}' } }),
      vim.tbl_extend('force', python, { name = 'cmd', args = { '${input:cmd}' } }),
    },
  })
  local configs = configs_of(project)
  reply_with({})
  assert(is_aborted(prepare(configs.undef)), 'an undefined input did not stop it')
  assert(is_aborted(prepare(configs.cmd)), 'a command input did not stop it')
  assert(#asked == 0, 'a prompt showed')
  local told = vim.iter(notes):any(function(note)
    return note:find('nope', 1, true) ~= nil
  end)
  assert(told, vim.inspect(notes))
end

-- A preLaunchTask with inputs asks the inputs of tasks.json before it starts.
-- launch.json inputs are not used for it, as in VS Code.
do
  local project, log = make_project({
    configurations = {
      vim.tbl_extend('force', python, { name = 'built', preLaunchTask = 'build' }),
    },
  }, {
    inputs = { { id = 'flavor', type = 'promptString', description = 'Flavor' } },
    tasks = {
      {
        label = 'build',
        type = 'shell',
        command = 'printf "build %s\\n" "${input:flavor}" >> run.log',
      },
    },
  })
  local config = configs_of(project).built

  deferred = true
  reply_with({ Flavor = 'debug' })
  local prepared = prepare(config)
  deferred = false
  assert(not is_aborted(prepared), 'built aborted: ' .. vim.inspect(notes))
  assert(vim.deep_equal(log_lines(log), { 'build debug' }), 'log ' .. vim.inspect(log_lines(log)))

  reply_with({ Flavor = CANCEL })
  assert(is_aborted(prepare(config)), 'a cancel did not stop the session')
  vim.wait(200)
  assert(#log_lines(log) == 1, 'the preLaunchTask ran after a cancel')
end

-- The inputs of the config and of its preLaunchTask are both asked.
do
  local project, log = make_project({
    inputs = { { id = 'arg', type = 'promptString', description = 'Arg' } },
    configurations = {
      vim.tbl_extend(
        'force',
        python,
        { name = 'both', args = { '${input:arg}' }, preLaunchTask = 'build' }
      ),
    },
  }, {
    inputs = { { id = 'flavor', type = 'promptString', description = 'Flavor' } },
    tasks = {
      {
        label = 'build',
        type = 'shell',
        command = 'printf "build %s\\n" "${input:flavor}" >> run.log',
      },
    },
  })
  reply_with({ Arg = 'a', Flavor = 'release' })
  local prepared = prepare(configs_of(project).both)
  assert(not is_aborted(prepared), 'both aborted: ' .. vim.inspect(notes))
  assert(vim.deep_equal(prepared.args, { 'a' }), 'args ' .. vim.inspect(prepared.args))
  assert(vim.deep_equal(log_lines(log), { 'build release' }), 'log ' .. vim.inspect(log_lines(log)))
  assert(
    asked[1].opts.prompt == 'Arg' and asked[2].opts.prompt == 'Flavor',
    'order ' .. vim.inspect(asked)
  )
end

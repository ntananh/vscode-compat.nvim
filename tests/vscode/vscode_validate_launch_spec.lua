-- :VscodeValidate also lists each configuration and compound of launch.json
-- that cannot start here. It reports what nvim-dap start would stop on,
-- with nothing run and no input asked. A variable of the editor is not a
-- problem: it depends on the buffer at the time of the start.
local helpers = require('helpers')
local vscode = require('vscode_compat')

vim.env.SHELL = '/bin/sh'
vim.env.LV_SET = 'yes'
vim.env.LV_UNSET = nil

local NO_CONFIGURATIONS =
  'Compound must have "configurations" attribute set in order to start multiple configurations.'

---@param project string
---@param name string
---@param text string
---@return string path
local function write_vscode_file(project, name, text)
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = vim.fs.joinpath(project, '.vscode', name)
  vim.fn.writefile(vim.split(text, '\n'), path)
  helpers.trust(path)
  return path
end

---@param tasks table[]
---@return string project
local function make_tasks_project(tasks)
  local project = vim.fn.resolve(vim.fn.tempname())
  write_vscode_file(
    project,
    'tasks.json',
    vim.json.encode({
      version = '2.0.0',
      inputs = { { id = 'tin', type = 'promptString' } },
      tasks = tasks,
    })
  )
  return project
end

-- launch.json with one entry on each line. lines gives the line of each
-- name, counted here and not found by the code under test.
---@param spec { inputs: any, configurations: table[], compounds: table[] }
---@param project string?
---@return string project, table<string, integer> lines
local function make_launch_project(spec, project)
  project = project or vim.fn.resolve(vim.fn.tempname())
  local text = { '{"version": "0.2.0",', '"inputs": ' .. vim.json.encode(spec.inputs) .. ',' }
  local lines = {}
  local function add_section(key, entries, closing)
    table.insert(text, ('"%s": ['):format(key))
    for index, entry in ipairs(entries) do
      table.insert(text, vim.json.encode(entry) .. (index < #entries and ',' or ''))
      lines[entry.name] = #text
    end
    table.insert(text, closing)
  end
  add_section('configurations', spec.configurations, '],')
  add_section('compounds', spec.compounds or {}, ']}')
  write_vscode_file(project, 'launch.json', table.concat(text, '\n'))
  return project, lines
end

local project = make_tasks_project({
  { label = 'build', type = 'shell', command = 'true' },
  { label = 'with_input', type = 'shell', command = 'echo ${input:tin}' },
  { label = 'npm_task', type = 'npm', script = 'build' },
})

local function node(name, extra)
  return vim.tbl_extend('force', { name = name, type = 'node', request = 'launch' }, extra or {})
end

local launch_project, lines = make_launch_project({
  inputs = {
    { id = 'port', type = 'promptString' },
    { id = 'cmd', type = 'command', command = 'x' },
  },
  configurations = {
    -- The window of the start gives these, so they are not problems.
    node('good', {
      program = '${file}',
      cwd = '${workspaceFolder}/${lineNumber}/${columnNumber}',
      env = { A = '${env:LV_SET}' },
    }),
    node('good_input', { program = '${input:port}' }),
    node('good_task', { preLaunchTask = 'build', postDebugTask = 'with_input' }),
    node('bad_request', { request = 'run' }),
    node('unknown_type', { type = 'nope' }),
    node('cmd_input', { program = '${input:cmd}' }),
    node('undefined_input', { program = '${input:ghost}' }),
    node('bad_expand', { program = '${input:port}${command:x}' }),
    node('bad_ready', { serverReadyAction = 'text' }),
    node('missing_task', { preLaunchTask = 'ghost_task' }),
    node('bad_pre', { preLaunchTask = 'npm_task' }),
    node('bad_post', { postDebugTask = 'npm_task' }),
    node('env_typo', { env = { B = '${env:LV_UNSET}' } }),
  },
  compounds = {
    { name = 'good_compound', configurations = { 'good', 'good_input' }, preLaunchTask = 'build' },
    { name = 'empty_compound', configurations = {} },
    { name = 'no_list' },
    { name = 'missing_member', configurations = { 'good', 'ghost' } },
    { name = 'self_ref', configurations = { 'self_ref' } },
    { name = 'folder', configurations = { { name = 'good' } } },
    { name = 'bad_pre_compound', configurations = { 'good' }, preLaunchTask = 'npm_task' },
  },
}, project)

local diagnostics = vscode.validate_launch(launch_project)

---@param name string
---@return vscode_launch.Diagnostic[]
local function of(name)
  return vim.tbl_filter(function(diagnostic)
    return diagnostic.label == name
  end, diagnostics)
end

---@param name string
---@param severity string
---@param message string
local function assert_one(name, severity, message)
  local found = of(name)
  assert(#found == 1, name .. ': expected one diagnostic, got ' .. vim.inspect(found))
  assert(
    found[1].severity == severity and found[1].message == message and found[1].lnum == lines[name],
    name .. ': ' .. vim.inspect(found[1]) .. ' expected line ' .. tostring(lines[name])
  )
end

for _, name in ipairs({ 'good', 'good_input', 'good_task', 'good_compound' }) do
  assert(#of(name) == 0, name .. ' is not a problem: ' .. vim.inspect(of(name)))
end

assert_one('bad_request', 'error', "launch bad_request: request must be 'launch' or 'attach'")
assert_one('unknown_type', 'error', 'launch unknown_type: type nope has no debug adapter here')
assert_one(
  'cmd_input',
  'error',
  'launch cmd_input: input cmd is of type command, which is not supported'
)
assert_one(
  'undefined_input',
  'error',
  'launch undefined_input: input ghost is not defined in inputs'
)
assert_one(
  'bad_expand',
  'error',
  'launch bad_expand: configurations[8].program: variable ${command:x} is not supported'
)
assert_one(
  'bad_ready',
  'error',
  'launch bad_ready: serverReadyAction: serverReadyAction must be an object'
)
assert_one(
  'missing_task',
  'error',
  'launch missing_task: preLaunchTask ghost_task: task ghost_task is not in tasks.json'
)
assert_one(
  'bad_pre',
  'error',
  'launch bad_pre: preLaunchTask npm_task: task npm_task: type npm does not run here, only shell and process'
)
assert_one(
  'bad_post',
  'error',
  'launch bad_post: postDebugTask npm_task: task npm_task: type npm does not run here, only shell and process'
)
assert_one('env_typo', 'warning', 'launch env_typo: ${env:LV_UNSET} is not set, so it is empty')

assert_one('empty_compound', 'error', 'compound empty_compound: ' .. NO_CONFIGURATIONS)
assert_one('no_list', 'error', 'compound no_list: ' .. NO_CONFIGURATIONS)
assert_one(
  'missing_member',
  'error',
  "compound missing_member: Could not find launch configuration 'ghost' in the workspace."
)
assert_one(
  'self_ref',
  'error',
  "compound self_ref: Could not find launch configuration 'self_ref' in the workspace."
)
assert_one(
  'folder',
  'error',
  'compound folder: {"name":"good"} names a folder of a multi-root workspace, which does not run here'
)
assert_one(
  'bad_pre_compound',
  'error',
  'compound bad_pre_compound: preLaunchTask npm_task: task npm_task: type npm does not run here, only shell and process'
)

-- The list is in file order, and one line in message order.
for index = 2, #diagnostics do
  local previous, current = diagnostics[index - 1], diagnostics[index]
  assert(
    previous.lnum < current.lnum
      or (previous.lnum == current.lnum and previous.message <= current.message),
    'order ' .. vim.inspect({ previous, current })
  )
end

-- A file that cannot be read gives one error for the file.
local untrusted = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(vim.fs.joinpath(untrusted, '.vscode'), 'p')
vim.fn.writefile({ '{"configurations": []}' }, vim.fs.joinpath(untrusted, '.vscode', 'launch.json'))
local untrusted_diagnostics = vscode.validate_launch(untrusted)
assert(
  #untrusted_diagnostics == 1
    and untrusted_diagnostics[1].severity == 'error'
    and untrusted_diagnostics[1].message:find('not trusted', 1, true),
  'untrusted ' .. vim.inspect(untrusted_diagnostics)
)

-- A wrong inputs list is one error for the file, with no line.
local inputs_project = make_launch_project({
  inputs = 5,
  configurations = { node('plain') },
})
local inputs_diagnostics = vscode.validate_launch(inputs_project)
assert(
  #inputs_diagnostics == 1
    and inputs_diagnostics[1].severity == 'error'
    and inputs_diagnostics[1].lnum == nil
    and inputs_diagnostics[1].message:find('inputs', 1, true),
  'inputs ' .. vim.inspect(inputs_diagnostics)
)

-- A configuration that names a task needs the tasks.json of the project.
local no_tasks_project, no_tasks_lines = make_launch_project({
  inputs = {},
  configurations = { node('needs_task', { preLaunchTask = 'build' }) },
})
local no_tasks_diagnostics = vscode.validate_launch(no_tasks_project)
assert(
  #no_tasks_diagnostics == 1
    and no_tasks_diagnostics[1].lnum == no_tasks_lines.needs_task
    and no_tasks_diagnostics[1].message:find('launch needs_task: preLaunchTask build: ', 1, true),
  'no tasks.json ' .. vim.inspect(no_tasks_diagnostics)
)

-- A task input that tasks.json does not define stops the task at the start.
local task_input_project = make_tasks_project({
  { label = 'ghost_input', type = 'shell', command = 'echo ${input:ghost}' },
})
local _, task_input_lines = make_launch_project({
  inputs = {},
  configurations = { node('uses_ghost', { preLaunchTask = 'ghost_input' }) },
}, task_input_project)
local task_input_diagnostics = vscode.validate_launch(task_input_project)
assert(
  #task_input_diagnostics == 1
    and task_input_diagnostics[1].lnum == task_input_lines.uses_ghost
    and task_input_diagnostics[1].message:find('input ghost is not defined', 1, true),
  'task input ' .. vim.inspect(task_input_diagnostics)
)

-- The command lists the problems of both files, each at its own file. The
-- tasks.json of the project has the npm task, which does not run here.
vim.cmd.cd(launch_project)
vim.cmd('VscodeValidate')
local launch_path = vim.fs.joinpath(launch_project, '.vscode', 'launch.json')
local tasks_path = vim.fs.joinpath(launch_project, '.vscode', 'tasks.json')
local items_of = { [launch_path] = {}, [tasks_path] = {} }
for _, item in ipairs(vim.fn.getqflist()) do
  local file = vim.api.nvim_buf_get_name(item.bufnr)
  assert(items_of[file], 'quickfix file ' .. file)
  table.insert(items_of[file], item)
end
assert(#items_of[launch_path] == #diagnostics, vim.inspect(items_of[launch_path]))
assert(#items_of[tasks_path] == 1, vim.inspect(items_of[tasks_path]))
assert(
  items_of[launch_path][1].lnum == lines.bad_request and items_of[launch_path][1].type == 'E',
  vim.inspect(items_of[launch_path][1])
)

-- A project with launch.json only works, and one with neither tells so.
local only_launch = make_launch_project({ inputs = {}, configurations = { node('ok') } })
vim.cmd.cd(only_launch)
local clean_notices = {}
local clean_notify = vim.notify
vim.notify = function(message, _, opts)
  table.insert(clean_notices, { message = message, title = opts and opts.title })
end
vim.cmd('VscodeValidate')
vim.notify = clean_notify
assert(#vim.fn.getqflist() == 0, 'launch only ' .. vim.inspect(vim.fn.getqflist()))
assert(
  #clean_notices == 1 and clean_notices[1].title == 'VscodeValidate',
  'no problem title ' .. vim.inspect(clean_notices)
)

local only_broken = make_launch_project({
  inputs = {},
  configurations = { node('broken', { type = 'nope' }) },
})
vim.cmd.cd(only_broken)
vim.cmd('VscodeValidate')
local broken_items = vim.fn.getqflist()
assert(
  #broken_items == 1
    and vim.api.nvim_buf_get_name(broken_items[1].bufnr)
      == vim.fs.joinpath(only_broken, '.vscode', 'launch.json'),
  'launch only item ' .. vim.inspect(broken_items)
)

local empty = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(empty, 'p')
vim.cmd.cd(empty)
vim.fn.setqflist({}, 'r')
local notices = {}
local notify = vim.notify
vim.notify = function(message, _, opts)
  table.insert(notices, { message = message, title = opts and opts.title })
end
vim.cmd('VscodeValidate')
vim.notify = notify
assert(
  #notices == 1
    and notices[1].message:find('no .vscode/tasks.json or .vscode/launch.json', 1, true)
    and notices[1].title == 'VscodeValidate',
  'neither file ' .. vim.inspect(notices)
)

-- A Java envFile that is missing is skipped at the start, so it is a
-- warning that names the file. VS Code python ignores a missing envFile, so
-- python gets none.
local MISSING_ENV = vim.fs.joinpath(vim.fn.resolve(vim.fn.tempname()), 'absent.env')
local env_project, env_lines = make_launch_project({
  inputs = {},
  configurations = {
    { name = 'java_missing', type = 'java', request = 'launch', envFile = MISSING_ENV },
    { name = 'python_missing', type = 'python', request = 'launch', envFile = MISSING_ENV },
    { name = 'java_no_file', type = 'java', request = 'launch' },
  },
})
local env_diagnostics = vscode.validate_launch(env_project)
assert(#env_diagnostics == 1, 'envFile ' .. vim.inspect(env_diagnostics))
assert(
  env_diagnostics[1].severity == 'warning'
    and env_diagnostics[1].lnum == env_lines.java_missing
    and env_diagnostics[1].message
      == ('launch java_missing: envFile %s does not exist, so it is skipped'):format(MISSING_ENV),
  'java envFile ' .. vim.inspect(env_diagnostics[1])
)

-- A debug port that expands to nothing is an error: the start stops on it.
-- An input answers a port at the start, so it is no problem here.
local port_project, port_lines = make_launch_project({
  inputs = { { id = 'port', type = 'promptString' } },
  configurations = {
    node('empty_port', { request = 'attach', port = '' }),
    node('unset_port', { request = 'attach', port = '${env:LV_UNSET}' }),
    node('unset_connect', {
      request = 'attach',
      connect = { host = '127.0.0.1', port = '${env:LV_UNSET}' },
    }),
    node('number_port', { request = 'attach', port = 9229 }),
    node('input_port', { request = 'attach', port = '${input:port}' }),
  },
})
local port_errors = vim.tbl_filter(function(diagnostic)
  return diagnostic.severity == 'error'
end, vscode.validate_launch(port_project))
local port_expected = {
  { port_lines.empty_port, 'launch empty_port: port is empty, so the debugger has no port' },
  { port_lines.unset_port, 'launch unset_port: port is empty, so the debugger has no port' },
  {
    port_lines.unset_connect,
    'launch unset_connect: connect.port is empty, so the debugger has no port',
  },
}
assert(#port_errors == #port_expected, 'port ' .. vim.inspect(port_errors))
for index, want in ipairs(port_expected) do
  assert(
    port_errors[index].lnum == want[1] and port_errors[index].message == want[2],
    ('port %d: %s'):format(index, vim.inspect(port_errors[index]))
  )
end

-- The adapter check comes in as a function, so validation does not load
-- nvim-dap. Without it the output stays as it was.
local ADAPTER_ERROR = 'type %s has no adapter registered in nvim-dap'
-- nvim-jdtls registers the java adapter late, so the error tells how to get it.
local JDTLS_HINT = '. nvim-jdtls registers it when jdtls attaches to a Java file'
local adapter_project, adapter_lines = make_launch_project({
  inputs = {},
  configurations = {
    node('has_adapter'),
    node('no_adapter', { type = 'python' }),
    node('chrome_ready', { serverReadyAction = { action = 'debugWithChrome' } }),
    node('edge_ready', { serverReadyAction = { action = 'debugWithEdge' } }),
    node('default_ready', { serverReadyAction = { pattern = 'x' } }),
    node('java_app', { type = 'java' }),
  },
})
local function has_adapter(adapter_type)
  return adapter_type == 'node' or adapter_type == 'pwa-chrome'
end

local plain = vscode.validate_launch(adapter_project)
assert(#plain == 0, 'no opts ' .. vim.inspect(plain))
plain = vscode.validate_launch(adapter_project, {})
assert(#plain == 0, 'no has_adapter ' .. vim.inspect(plain))

local checked = vscode.validate_launch(adapter_project, { has_adapter = has_adapter })
local expected = {
  { adapter_lines.no_adapter, 'launch no_adapter: ' .. ADAPTER_ERROR:format('python') },
  {
    adapter_lines.edge_ready,
    'launch edge_ready: serverReadyAction: ' .. ADAPTER_ERROR:format('pwa-msedge'),
  },
  { adapter_lines.java_app, 'launch java_app: ' .. ADAPTER_ERROR:format('java') .. JDTLS_HINT },
}
assert(#checked == #expected, 'has_adapter ' .. vim.inspect(checked))
for index, want in ipairs(expected) do
  assert(
    checked[index].severity == 'error'
      and checked[index].lnum == want[1]
      and checked[index].message == want[2],
    ('has_adapter %d: %s'):format(index, vim.inspect(checked[index]))
  )
end

-- :VscodeValidate checks the files only and never loads nvim-dap: the same
-- files give the same result, whatever ran before. A module that cannot
-- load proves it.
local java_project = make_launch_project({
  inputs = {},
  configurations = { { name = 'java_app', type = 'java', request = 'launch' } },
})
vim.cmd.cd(java_project)
local NO_LOAD = { 'dap', 'vscode_compat.integration.dap' }
local saved_modules = {}
for _, module in ipairs(NO_LOAD) do
  saved_modules[module] = package.loaded[module]
  package.loaded[module] = nil
  package.preload[module] = function()
    error(module .. ' was loaded by :VscodeValidate')
  end
end
vim.cmd('VscodeValidate')
for _, module in ipairs(NO_LOAD) do
  package.preload[module] = nil
  package.loaded[module] = saved_modules[module]
end
assert(#vim.fn.getqflist() == 0, 'adapter check with no bang ' .. vim.inspect(vim.fn.getqflist()))

-- :VscodeValidate! adds the adapter check of nvim-dap. jdtls is not
-- attached here, so nvim-dap has no java adapter.
vim.cmd('VscodeValidate!')
assert(
  package.loaded.dap and package.loaded.dap.adapters.java == nil,
  'nvim-dap is not loaded or has a java adapter'
)
local java_items = vim.fn.getqflist()
assert(
  #java_items == 1
    and java_items[1].type == 'E'
    and java_items[1].text == 'launch java_app: ' .. ADAPTER_ERROR:format('java') .. JDTLS_HINT,
  'command adapter check ' .. vim.inspect(java_items)
)

-- Each diagnostic names its source file, and the property when the check
-- knows it (design, section 5, Diagnostics). A problem of more than one
-- property, such as an unset ${env:NAME}, has none.
local function property_of(found_diagnostics, name)
  local found = vim.tbl_filter(function(diagnostic)
    return diagnostic.label == name
  end, found_diagnostics)
  assert(#found >= 1, 'no diagnostic for ' .. name)
  return found[1].property
end
local launch_path = vim.fs.joinpath(launch_project, '.vscode', 'launch.json')
for _, diagnostic in ipairs(diagnostics) do
  assert(diagnostic.file == launch_path, 'file ' .. vim.inspect(diagnostic))
end
local expected_property = {
  bad_ready = 'serverReadyAction',
  missing_task = 'preLaunchTask',
  bad_pre = 'preLaunchTask',
  bad_post = 'postDebugTask',
  empty_compound = 'configurations',
  missing_member = 'configurations',
  folder = 'configurations',
  bad_pre_compound = 'preLaunchTask',
}
for name, property in pairs(expected_property) do
  assert(property_of(diagnostics, name) == property, name .. ' property')
end
assert(property_of(diagnostics, 'bad_request') == 'request', 'bad_request property')
assert(property_of(diagnostics, 'unknown_type') == 'type', 'unknown_type property')
for _, name in ipairs({ 'env_typo', 'undefined_input' }) do
  assert(property_of(diagnostics, name) == nil, name .. ' has a property')
end
assert(property_of(port_errors, 'empty_port') == 'port', 'empty_port property')
assert(property_of(port_errors, 'unset_connect') == 'connect.port', 'unset_connect property')
assert(property_of(env_diagnostics, 'java_missing') == 'envFile', 'envFile property')
assert(property_of(checked, 'no_adapter') == 'type', 'no_adapter property')
assert(property_of(checked, 'edge_ready') == 'serverReadyAction', 'edge_ready property')
assert(inputs_diagnostics[1].property == 'inputs', 'launch inputs property')

-- The other entry errors that know their property. A directory as the
-- Java envFile cannot be read.
local env_directory = vim.fn.resolve(vim.fn.tempname())
vim.fn.mkdir(env_directory, 'p')
local known_project = make_launch_project({
  inputs = {},
  configurations = {
    { name = 'number_type', type = 5, request = 'launch' },
    node('number_request', { request = 5 }),
    node('number_pre', { preLaunchTask = 5 }),
    node('number_post', { postDebugTask = 5 }),
    node('text_block', { osx = 'x', linux = 'x', windows = 'x' }),
    { name = 'java_folder_env', type = 'java', request = 'launch', envFile = env_directory },
  },
})
local known = vscode.validate_launch(known_project)
local known_property = {
  number_type = 'type',
  number_request = 'request',
  number_pre = 'preLaunchTask',
  number_post = 'postDebugTask',
  text_block = vim.fn.has('mac') == 1 and 'osx' or 'linux',
  java_folder_env = 'envFile',
}
for name, property in pairs(known_property) do
  assert(property_of(known, name) == property, name .. ' property ' .. vim.inspect(known))
end

-- serverReadyAction of launch.json: a line of the output of the debug
-- session tells that the server is ready, and one action runs, once. The
-- spec calls the nvim-dap listeners with fake sessions and fake output
-- events, as nvim-dap does, and stubs the actions.
require('lazy').load({ plugins = { 'nvim-dap' } })
local dap = require('dap')
local server_ready = require('vscode_compat.integration.server_ready')
local dap_integration = require('vscode_compat.integration.dap')
local launch = require('vscode_compat.launch')

-- The watcher gets its nvim-dap calls from integration/dap.lua, so the spec
-- uses the same hooks with a stub that records the started configs.
local function attach(session, action, start_config)
  server_ready.attach(session, action, dap_integration.server_ready_hooks(start_config))
end

local DEFAULT_LINE = 'Server listening on port 3000'

local notes = {}
vim.notify = function(message, level)
  table.insert(notes, { message = message, level = level })
end

local opened = {}
---@diagnostic disable-next-line: duplicate-set-field
vim.ui.open = function(uri)
  table.insert(opened, uri)
  return {}, nil
end

local started = {}
local function start_config(config)
  table.insert(started, config)
end

local next_id = 0

---@param parent table?
---@return table
local function fake_session(parent)
  next_id = next_id + 1
  return { id = next_id, config = {}, on_close = {}, parent = parent }
end

-- The same call as call_listener in nvim-dap: a listener that returns true
-- is removed.
---@param name string
---@param ... any
local function emit(name, ...)
  local listeners = dap.listeners.after[name]
  for key, listener in pairs(listeners) do
    if listener(...) then
      listeners[key] = nil
    end
  end
end

---@param session table
---@param output string
---@param category string?
local function output(session, output, category)
  emit('event_output', session, { category = category, output = output })
end

local function close(session)
  for _, on_close in pairs(session.on_close) do
    on_close(session)
  end
  session.on_close = {}
end

---@param listeners table
---@return integer
local function count(listeners)
  local total = 0
  for _ in pairs(listeners) do
    total = total + 1
  end
  return total
end

local function reset()
  opened = {}
  started = {}
  notes = {}
end

local function eq(expected, actual, message)
  assert(vim.deep_equal(expected, actual), ('%s: %s'):format(message, vim.inspect(actual)))
end

local baseline = count(dap.listeners.after.event_output)
local baseline_initialize = count(dap.listeners.after.initialize)

-- The default pattern and uriFormat: a bare port becomes a localhost URL.
do
  reset()
  local session = fake_session()
  attach(session, {}, start_config)
  output(session, 'starting\n')
  eq({}, opened, 'no match, no action')
  output(session, DEFAULT_LINE .. '\n')
  eq({ 'http://localhost:3000' }, opened, 'default pattern and uriFormat')
end

-- The default pattern ignores case, as the RegExp of VS Code has the i flag,
-- and takes a full URL as it is.
do
  reset()
  local session = fake_session()
  attach(session, {}, start_config)
  output(session, 'Now Listening on: https://localhost:5001\n')
  eq({ 'https://localhost:5001' }, opened, 'a URL capture is not wrapped')
end

-- A custom pattern with a capture, and a uriFormat for it.
do
  reset()
  local session = fake_session()
  attach(session, {
    pattern = 'ready at port (\\d+) now',
    uriFormat = 'http://127.0.0.1:%s/app',
  }, start_config)
  output(session, 'ready at port 8080 now')
  eq({ 'http://127.0.0.1:8080/app' }, opened, 'custom pattern and uriFormat')
end

-- A custom pattern is case sensitive only when VS Code is: it is not.
do
  reset()
  local session = fake_session()
  attach(session, { pattern = 'READY (\\d+)' }, start_config)
  output(session, 'ready 4000')
  eq({ 'http://localhost:4000' }, opened, 'a pattern ignores case')
end

-- A chunk with many lines: the match is in the second line.
do
  reset()
  local session = fake_session()
  attach(session, {}, start_config)
  output(session, 'compiling\r\nlistening on port 4200\r\ndone\r\n')
  eq({ 'http://localhost:4200' }, opened, 'match in a later line')
end

-- A pattern with no capture uses uriFormat as it is.
do
  reset()
  local session = fake_session()
  attach(session, { pattern = 'server is up', uriFormat = 'http://localhost:9999/' }, start_config)
  output(session, 'server is up')
  eq({ 'http://localhost:9999/' }, opened, 'no capture, fixed uri')
end

-- No capture and a %s in uriFormat: an error notice and no action, as
-- VS Code shows an error.
do
  reset()
  local session = fake_session()
  attach(session, { pattern = 'server is up', uriFormat = 'http://h:%s' }, start_config)
  output(session, 'server is up')
  eq({}, opened, 'no action with a bad uriFormat')
  assert(#notes == 1 and notes[1].level == vim.log.levels.ERROR, 'error notice')
  assert(notes[1].message:find('capture', 1, true), notes[1].message)
end

-- A uriFormat with two %s is an error too.
do
  reset()
  local session = fake_session()
  attach(session, { uriFormat = '%s/%s' }, start_config)
  output(session, DEFAULT_LINE)
  eq({}, opened, 'two placeholders')
  assert(#notes == 1 and notes[1].message:find('exactly one', 1, true), 'notice')
end

-- Only the categories that VS Code reads. A missing category is console.
do
  reset()
  local session = fake_session()
  attach(session, {}, start_config)
  output(session, DEFAULT_LINE, 'telemetry')
  output(session, DEFAULT_LINE, 'important')
  eq({}, opened, 'telemetry and important are not read')
  output(session, DEFAULT_LINE, 'stderr')
  eq({ 'http://localhost:3000' }, opened, 'stderr is read')
end

-- It fires once only, and the listener leaves nvim-dap at the first match.
do
  reset()
  local session = fake_session()
  attach(session, {}, start_config)
  assert(count(dap.listeners.after.event_output) == baseline + 1, 'one listener')
  output(session, DEFAULT_LINE)
  output(session, DEFAULT_LINE)
  eq({ 'http://localhost:3000' }, opened, 'one action')
  eq(baseline, count(dap.listeners.after.event_output), 'listener removed after the match')
  eq({}, session.on_close, 'on_close entry removed after the match')
end

-- An event of another session is ignored. An event of a child session counts,
-- as js-debug sends the output of the program from its child session.
do
  reset()
  local session = fake_session()
  local other = fake_session()
  local child = fake_session(session)
  attach(session, {}, start_config)
  output(other, DEFAULT_LINE)
  eq({}, opened, 'other session ignored')
  output(child, DEFAULT_LINE)
  eq({ 'http://localhost:3000' }, opened, 'child session counts')
end

-- The listener goes when the session closes before a match.
do
  reset()
  local session = fake_session()
  attach(session, {}, start_config)
  close(session)
  eq(baseline, count(dap.listeners.after.event_output), 'listener removed on close')
  output(session, DEFAULT_LINE)
  eq({}, opened, 'no action after close')
end

-- Two sessions have their own listeners.
do
  reset()
  local first = fake_session()
  local second = fake_session()
  attach(first, { uriFormat = 'http://a:%s' }, start_config)
  attach(second, { uriFormat = 'http://b:%s' }, start_config)
  output(second, DEFAULT_LINE)
  eq({ 'http://b:3000' }, opened, 'only the second session fires')
  output(first, DEFAULT_LINE)
  eq({ 'http://b:3000', 'http://a:3000' }, opened, 'the first still listens')
end

-- debugWithChrome starts a pwa-chrome launch.
do
  reset()
  ---@diagnostic disable-next-line: duplicate-set-field
  dap.adapters['pwa-chrome'] = function() end
  local session = fake_session()
  attach(session, { action = 'debugWithChrome', webRoot = '/app/web' }, start_config)
  output(session, DEFAULT_LINE)
  eq({}, opened, 'no external open')
  eq({
    {
      type = 'pwa-chrome',
      name = 'Browser Debug',
      request = 'launch',
      url = 'http://localhost:3000',
      webRoot = '/app/web',
    },
  }, started, 'chrome config')
end

-- webRoot defaults to the workspace folder.
do
  reset()
  local session = fake_session()
  attach(session, { action = 'debugWithChrome' }, start_config)
  output(session, DEFAULT_LINE)
  eq('${workspaceFolder}', started[1].webRoot, 'default webRoot')
end

-- debugWithEdge needs the pwa-msedge adapter. A missing one is an error
-- notice and no start, not a crash.
do
  reset()
  dap.adapters['pwa-msedge'] = nil
  local session = fake_session()
  attach(session, { action = 'debugWithEdge' }, start_config)
  output(session, DEFAULT_LINE)
  eq({}, started, 'no start without the adapter')
  assert(#notes == 1 and notes[1].message:find('pwa-msedge', 1, true), 'notice names the adapter')

  reset()
  dap.adapters['pwa-msedge'] = function() end
  local second = fake_session()
  attach(second, { action = 'debugWithEdge' }, start_config)
  output(second, DEFAULT_LINE)
  eq('pwa-msedge', started[1].type, 'edge config')
  dap.adapters['pwa-msedge'] = nil
end

-- startDebugging with a name: the caller looks the config up. With a
-- config: the caller gets it.
do
  reset()
  local session = fake_session()
  attach(session, { action = 'startDebugging', name = 'Launch Browser' }, start_config)
  output(session, DEFAULT_LINE)
  eq({ { name = 'Launch Browser' } }, started, 'by name')

  reset()
  local config = { type = 'pwa-chrome', request = 'launch', name = 'Inline', url = 'http://x' }
  local second = fake_session()
  attach(second, { action = 'startDebugging', config = config }, start_config)
  output(second, DEFAULT_LINE)
  eq({ config }, started, 'by config')
end

-- openExternally reports an error of vim.ui.open.
do
  reset()
  local real_open = vim.ui.open
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.ui.open = function()
    return nil, 'no opener'
  end
  local session = fake_session()
  attach(session, {}, start_config)
  output(session, DEFAULT_LINE)
  vim.ui.open = real_open
  assert(#notes == 1 and notes[1].message:find('no opener', 1, true), 'open error shown')
end

-- An error of an action is shown, and the listeners that follow still run.
do
  reset()
  local session = fake_session()
  local boom = function()
    error('boom')
  end
  attach(session, { action = 'startDebugging', name = 'X' }, boom)
  local other_ran = false
  dap.listeners.after.event_output['spec.other'] = function()
    other_ran = true
  end
  output(session, DEFAULT_LINE)
  dap.listeners.after.event_output['spec.other'] = nil
  assert(other_ran, 'a failed action does not stop other listeners')
  assert(#notes == 1 and notes[1].message:find('boom', 1, true), 'error shown')
end

-- killOnServerStop: the started session stops when the server session ends.
do
  reset()
  ---@diagnostic disable-next-line: duplicate-set-field
  dap.adapters['pwa-chrome'] = function() end
  local server = fake_session()
  attach(server, { action = 'debugWithChrome', killOnServerStop = true }, start_config)
  output(server, DEFAULT_LINE)

  local unrelated = fake_session()
  unrelated.config = { name = 'Other' }
  emit('initialize', unrelated)

  local stopped = {}
  local browser = fake_session()
  browser.config = { name = 'Browser Debug' }
  browser.disconnect = function(_, opts)
    table.insert(stopped, opts)
  end
  emit('initialize', browser)
  close(server)
  vim.wait(200, function()
    return #stopped > 0
  end)
  eq({ { terminateDebuggee = true } }, stopped, 'the browser session stops with the server')
  eq(baseline_initialize, count(dap.listeners.after.initialize), 'initialize listener removed')
end

-- A started session that already ended is left alone, and a server that ends
-- before the child starts leaves no listener.
do
  reset()
  local server = fake_session()
  attach(
    server,
    { action = 'startDebugging', name = 'Child', killOnServerStop = true },
    start_config
  )
  output(server, DEFAULT_LINE)
  local child = fake_session()
  child.config = { name = 'Child' }
  child.closed = true
  child.disconnect = function()
    error('a closed session must not disconnect')
  end
  emit('initialize', child)
  close(server)
  vim.wait(50)

  local early = fake_session()
  attach(
    early,
    { action = 'startDebugging', name = 'Child', killOnServerStop = true },
    start_config
  )
  output(early, DEFAULT_LINE)
  close(early)
  eq(baseline_initialize, count(dap.listeners.after.initialize), 'no listener after an early close')
end

-- Without killOnServerStop the started session stays.
do
  reset()
  local server = fake_session()
  attach(server, { action = 'startDebugging', name = 'Child' }, start_config)
  output(server, DEFAULT_LINE)
  eq(baseline_initialize, count(dap.listeners.after.initialize), 'no tracking by default')
end

-- check: valid fields. vim.json.decode gives an empty object as an empty_dict.
for _, action in ipairs({
  vim.empty_dict(),
  { pattern = 'a(b)', uriFormat = 'http://h:%s', action = 'openExternally' },
  { action = 'debugWithChrome', webRoot = '/w', killOnServerStop = true },
  { action = 'debugWithEdge' },
  { action = 'startDebugging', name = 'N' },
  { action = 'startDebugging', config = { name = 'C', type = 'node', request = 'launch' } },
}) do
  eq(nil, launch.check_server_ready(action), 'valid ' .. vim.inspect(action))
end

-- check: a pattern that Vim cannot match as JS does, an unknown action, and
-- wrong types, each with a reason.
for _, case in ipairs({
  { { pattern = 'a(?<n>b)' }, 'a(?<n>b)' },
  { { action = 'explode' }, 'explode' },
  { { action = 'openIntegratedBrowser' }, 'openIntegratedBrowser' },
  { { pattern = 5 }, 'pattern' },
  { { uriFormat = true }, 'uriFormat' },
  { { webRoot = 1 }, 'webRoot' },
  { { killOnServerStop = 'yes' }, 'killOnServerStop' },
  { { action = 'startDebugging' }, 'name' },
  { { action = 'startDebugging', name = 3 }, 'name' },
  { { action = 'startDebugging', config = 'x' }, 'config' },
  { { action = 'startDebugging', config = { type = 'node' }, killOnServerStop = true }, 'name' },
  { 'text', 'object' },
  { { 'a', 'b' }, 'object' },
}) do
  local err = launch.check_server_ready(case[1])
  assert(type(err) == 'string', 'expected an error for ' .. vim.inspect(case[1]))
  assert(err:find(case[2], 1, true), ('error %q lacks %q'):format(err, case[2]))
end

-- attach with a pattern that fails is an error notice and no listener.
do
  reset()
  local session = fake_session()
  attach(session, { pattern = '(?<n>x)' }, start_config)
  assert(#notes == 1 and notes[1].level == vim.log.levels.ERROR, 'error notice')
  eq(baseline, count(dap.listeners.after.event_output), 'no listener for a bad pattern')
end

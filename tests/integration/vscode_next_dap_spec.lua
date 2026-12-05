-- The server half of "React / Next.js: browser and server debugging
-- verified separately". A Next.js app router app runs under next dev from a
-- pwa-node config of .vscode/launch.json, which the vscode_compat provider
-- gives to nvim-dap. A GET request to the route handler stops at a
-- breakpoint in route.ts. Webpack runs the route as a compiled module with
-- an inline source map, so a stop in the TS file proves that js-debug maps
-- the compiled code to the TS source.
-- The Next.js package is the one of a real project. It is read only here:
-- the temp project links its node_modules to it, and VSCODE_NEXT_NODE_MODULES
-- gives the path. The spec skips when the variable is not set.
local dap_helpers = require('dap_helpers')
local helpers = require('helpers')

local NEXT_NODE_MODULES_ENV = 'VSCODE_NEXT_NODE_MODULES'
local NEXT_BIN = 'node_modules/next/dist/bin/next'
-- next dev has the --webpack flag from Next.js 16. An older next exits with
-- code 1 and does not open the port.
local NEXT_MIN_MAJOR = 16
local LOCAL_HOST = '127.0.0.1'
-- The first request compiles the route, and the compile can be slow.
local STOP_TIMEOUT_MS = 60000
local REQUEST_TIMEOUT_S = 60
local SERVER_START_TIMEOUT_MS = 60000
local EXIT_TIMEOUT_MS = 15000
local END_SETTLE_MS = 5000
local REQUEST_ATTEMPTS = 2
local SESSION_END_TIMEOUT_MS = 15000
local CONFIG_NAME = 'next server'

-- The lines of types are in the TS source only: the compiler removes them.
local ROUTE_FILE = 'route.ts'
local ROUTE_MESSAGE = 'from next route'
local ROUTE_BREAK_LINE = 6
local ROUTE_TS = {
  'interface Greeting {',
  '  text: string',
  '}',
  '',
  'export async function GET(): Promise<Response> {',
  ('  const message: string = %q'):format(ROUTE_MESSAGE),
  '  const greeting: Greeting = { text: message }',
  '  return Response.json(greeting)',
  '}',
}
local LAYOUT_TSX = {
  'export default function RootLayout({ children }: { children: any }) {',
  '  return (',
  '    <html lang="en">',
  '      <body>{children}</body>',
  '    </html>',
  '  )',
  '}',
}
local PAGE_TSX = {
  'export default function Page() {',
  '  return <p>next page</p>',
  '}',
}
local TSCONFIG = {
  vim.json.encode({
    compilerOptions = {
      target = 'ES2017',
      lib = { 'dom', 'esnext' },
      allowJs = true,
      skipLibCheck = true,
      strict = true,
      noEmit = true,
      esModuleInterop = true,
      module = 'esnext',
      moduleResolution = 'bundler',
      resolveJsonModule = true,
      isolatedModules = true,
      jsx = 'preserve',
      incremental = true,
    },
    include = { '**/*.ts', '**/*.tsx' },
    exclude = { 'node_modules' },
  }),
}

local source = vim.env[NEXT_NODE_MODULES_ENV] or ''
if source == '' or vim.fn.filereadable(vim.fs.joinpath(source, 'next', 'package.json')) ~= 1 then
  helpers.skip(('%s is not a node_modules with next'):format(NEXT_NODE_MODULES_ENV))
end
local next_package = vim.json.decode(
  table.concat(vim.fn.readfile(vim.fs.joinpath(source, 'next', 'package.json')), '\n')
)
local next_major = tonumber(next_package.version:match('^(%d+)'))
assert(
  next_major and next_major >= NEXT_MIN_MAJOR,
  ('%s holds next %s, the spec needs next %d or later'):format(
    NEXT_NODE_MODULES_ENV,
    next_package.version,
    NEXT_MIN_MAJOR
  )
)
assert(vim.fn.executable('node') == 1, 'node is not on PATH')

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local project = assert(vim.uv.fs_realpath(temp))

---@param name string
---@param lines string[]
---@return string path
local function write(name, lines)
  local path = vim.fs.joinpath(project, name)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile(lines, path)
  return path
end

-- The OS gives a free port. Another process can take it before next starts,
-- which is rare and fails the spec. The port never selects a process to
-- stop: see project_pids.
---@return integer
local function free_port()
  local tcp = assert(vim.uv.new_tcp())
  assert(tcp:bind(LOCAL_HOST, 0))
  local port = tcp:getsockname().port
  tcp:close()
  return port
end

---@param pid integer
---@return boolean
local function is_alive(pid)
  return vim.uv.kill(pid, 0) == 0
end

-- The processes that run in the temp project: the launcher of next, the
-- server and its workers. The folder is new and random, so no process that
-- this spec did not start has it as its working folder. A port is not an
-- identity: another process can listen on it after next ends, and the
-- cleanup must never stop that process. pgrep is not used: it fails in an
-- agent shell that cannot reach the macOS services.
---@return integer[]
local function project_pids()
  local lsof = vim.system({ 'lsof', '-nP', '-d', 'cwd', '-Fpn' }):wait()
  local found = {}
  local pid
  for line in (lsof.stdout or ''):gmatch('[^\n]+') do
    local kind, value = line:sub(1, 1), line:sub(2)
    if kind == 'p' then
      pid = tonumber(value)
    elseif kind == 'n' and value == project and pid ~= vim.uv.os_getpid() then
      table.insert(found, pid)
    end
  end
  return found
end

local port = free_port()
write('app/layout.tsx', LAYOUT_TSX)
write('app/page.tsx', PAGE_TSX)
local route_ts = write('app/api/hello/route.ts', ROUTE_TS)
write('tsconfig.json', TSCONFIG)
-- The link points to the read only node_modules. Turbopack refuses a
-- node_modules outside the project root, so the config runs webpack.
assert(vim.uv.fs_symlink(source, vim.fs.joinpath(project, 'node_modules')))

vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
local launch_json = write(vim.fs.joinpath('.vscode', 'launch.json'), {
  vim.json.encode({
    version = '0.2.0',
    configurations = {
      {
        name = CONFIG_NAME,
        type = 'pwa-node',
        request = 'launch',
        program = '${workspaceFolder}/' .. NEXT_BIN,
        args = { 'dev', '--webpack', '--hostname', LOCAL_HOST, '--port', tostring(port) },
        cwd = '${workspaceFolder}',
        -- Polling: the file watcher of webpack fails with EMFILE on the many
        -- folders behind the node_modules link, and a build then never ends.
        env = { NEXT_TELEMETRY_DISABLED = '1', WATCHPACK_POLLING = 'true' },
      },
    },
  }),
})
helpers.trust(launch_json)
vim.cmd.cd(project)

local dap = require('dap')
local provider = require('vscode_compat.integration.dap')

---@param bufnr integer
---@return table
local function pick(bufnr)
  for _, config in ipairs(provider.configs(bufnr)) do
    if config.name == CONFIG_NAME then
      return config
    end
  end
  error('the provider has no config ' .. CONFIG_NAME)
end

-- The output of next and the stop events, for the message of a failure.
local log = {}
dap.listeners.after.event_output['vscode_next_dap'] = function(_, body)
  table.insert(log, body.output)
end
dap.listeners.after.event_stopped['vscode_next_dap'] = function(session, body)
  table.insert(log, ('[stopped in session %d: %s]\n'):format(session.id, body.reason))
end

-- The session that stopped is the focused one. Next starts child
-- processes, and js-debug makes one session for each.
---@return boolean
local function stopped_at_route()
  local session = dap.session()
  local frame = session and session.current_frame
  local path = frame and frame.source and frame.source.path
  return path ~= nil and vim.fs.basename(path) == ROUTE_FILE and frame.line == ROUTE_BREAK_LINE
end

local request_done = false
local request_result

-- No :wait() on the request: it would block the loop that serves the
-- messages of js-debug, and the breakpoint would never be seen.
local function send_request()
  request_done = false
  vim.system({
    'curl',
    '-sS',
    '--max-time',
    tostring(REQUEST_TIMEOUT_S),
    ('http://%s:%d/api/hello'):format(LOCAL_HOST, port),
  }, {}, function(result)
    request_result = result
    request_done = true
  end)
end

local recorded_pids = {}
local survivors = {}
local ok, err = pcall(function()
  local buf = helpers.edit(route_ts)
  vim.api.nvim_win_set_cursor(0, { ROUTE_BREAK_LINE, 0 })
  dap.toggle_breakpoint()
  dap.run(pick(buf))

  helpers.wait_for(function()
    return dap_helpers.is_listening(tostring(port))
  end, SERVER_START_TIMEOUT_MS, 'next dev did not listen on port ' .. port)
  recorded_pids = project_pids()

  -- The first request compiles the route. The module can run before
  -- js-debug sets the breakpoint in it, because the node thread does not
  -- wait for the debugger. Then the answer comes with no stop, and the
  -- second request, with the module loaded and the breakpoint set, stops.
  for attempt = 1, REQUEST_ATTEMPTS do
    send_request()
    helpers.wait_for(function()
      return stopped_at_route() or request_done
    end, STOP_TIMEOUT_MS, 'the request did not end and no stop at route.ts')
    if stopped_at_route() then
      break
    end
    assert(attempt < REQUEST_ATTEMPTS, 'no stop at route.ts in ' .. REQUEST_ATTEMPTS .. ' requests')
  end

  dap_helpers.wait_stopped(ROUTE_FILE, ROUTE_BREAK_LINE, 'next route.ts launch.json')
  assert(dap.session().config.type == 'pwa-node', 'the session is not a pwa-node session')
  -- The stop is before the const is set, so the name is in its dead zone.
  dap.step_over()
  dap_helpers.wait_stopped(ROUTE_FILE, ROUTE_BREAK_LINE + 1, 'next step')
  local message = dap_helpers.evaluate('message')
  assert(message:find(ROUTE_MESSAGE, 1, true), 'route message is ' .. message)

  dap.continue()
  helpers.wait_for(function()
    return request_done
  end, REQUEST_TIMEOUT_S * 1000, 'the request did not end after continue')
  assert(request_result.code == 0, 'curl failed: ' .. (request_result.stderr or ''))
  assert(request_result.stdout:find(ROUTE_MESSAGE, 1, true), 'answer ' .. request_result.stdout)

  -- One session for each process: end the root and all its children.
  dap.terminate({ all = true, hierarchy = true })
  helpers.wait_for(function()
    return dap.session() == nil and next(dap.sessions()) == nil
  end, SESSION_END_TIMEOUT_MS, 'the debug sessions did not end')
  -- js-debug stops the tree of next on its own. Give it time to finish.
  vim.wait(END_SETTLE_MS, function()
    return #vim.tbl_filter(is_alive, recorded_pids) == 0
  end, 100)
  survivors = vim.tbl_filter(is_alive, recorded_pids)
end)

-- A session that fails can stay open and keep next running.
if not ok then
  err = ('%s\nlog: %s'):format(err, table.concat(log))
  pcall(dap.terminate, { all = true, hierarchy = true })
end
dap.clear_breakpoints()

-- Only processes in the temp project are stopped, checked again now, so a
-- pid that a new process took after next ended is not stopped. A survivor
-- of the session end is stopped here and reported. In a shell that
-- cannot reach the macOS services (pgrep fails with sysmond), js-debug can
-- fail to stop the tree of next, so a survivor is a gap of the environment
-- and does not fail the spec alone.
for _, pid in ipairs(project_pids()) do
  vim.uv.kill(pid, 'sigkill')
end
vim.wait(EXIT_TIMEOUT_MS, function()
  return not dap_helpers.is_listening(tostring(port))
end, 100)
vim.fn.delete(project, 'rf')
if #survivors > 0 then
  print(
    ('NOTE vscode_next_dap: session end left next processes %s, spec stopped them'):format(
      table.concat(survivors, ',')
    )
  )
end
assert(ok, err)
assert(#recorded_pids > 0, 'no next process found while the server ran')

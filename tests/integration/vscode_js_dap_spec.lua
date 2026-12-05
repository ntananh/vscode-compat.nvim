-- JavaScript and TypeScript debug through .vscode/launch.json with the real
-- js-debug adapter from Mason, node and the Chrome of the system. The
-- js_launch and js_attach specs start the configs of lua/js/debug.lua. This
-- spec starts the configs of launch.json through the config.vscode provider,
-- as a user does with the picker of nvim-dap.
-- (a) A pwa-node launch of a TypeScript program compiled with a source map.
-- (b) A pwa-chrome launch of a TSX page that a local static server serves.
-- Each case sets its breakpoint in the TS or TSX file. The compiled JS file
-- has fewer lines, so a stop at that line proves that the source map works.
local dap_helpers = require('dap_helpers')
local helpers = require('helpers')

local SERVER_TIMEOUT_MS = 10000
local TSC_TIMEOUT_MS = 30000
local LOCAL_HOST = '127.0.0.1'
-- js-debug starts the stable Chrome of the system. A config with no Chrome
-- in this place sets VSCODE_COMPAT_CHROME.
local CHROME_APP = vim.env.VSCODE_COMPAT_CHROME or '/Applications/Google Chrome.app'
-- Headless Chrome opens no window during the spec.
local CHROME_HEADLESS_ARG = '--headless=new'

local NODE_CONFIG_NAME = 'node ts'
local CHROME_CONFIG_NAME = 'chrome tsx'

-- The interface takes lines that the JS file does not have. The break line
-- is the line of the const that sets message.
local NODE_FILE = 'program.ts'
local NODE_MESSAGE = 'from node ts'
local NODE_BREAK_LINE = 5
local NODE_TS = {
  'interface Greeting {',
  '  text: string',
  '}',
  'function greet(): Greeting {',
  ('  const message: string = %q'):format(NODE_MESSAGE),
  '  return { text: message }',
  '}',
  'console.log(greet().text)',
}

-- The JSX types take the first lines, which page.js does not have.
local PAGE_FILE = 'page.tsx'
local PAGE_SCRIPT = 'page.js'
local PAGE_HTML = 'index.html'
local PAGE_MESSAGE = 'from chrome tsx'
local PAGE_BREAK_LINE = 7
local PAGE_TSX = {
  'declare namespace JSX {',
  '  interface IntrinsicElements {',
  '    p: { text: string }',
  '  }',
  '}',
  ('const message: string = %q'):format(PAGE_MESSAGE),
  'console.log(message)',
  'const view = <p text={message}>{message}</p>',
  'function h(tag: string, props: object | null, ...children: unknown[]): unknown[] {',
  '  return [tag, props, children]',
  '}',
  'console.log(view)',
}

-- The TypeScript of the Mason package typescript-language-server. A config
-- with no Mason, such as a fresh config, sets VSCODE_COMPAT_TSC.
local TSC = vim.env.VSCODE_COMPAT_TSC
  or vim.fs.joinpath(
    vim.fn.stdpath('data'),
    'mason',
    'packages',
    'typescript-language-server',
    'node_modules',
    'typescript',
    'bin',
    'tsc'
  )
local STATIC_SERVER = vim.fs.joinpath(vim.env.SPEC_TESTS_DIR, 'fixtures', 'js', 'static_server.js')

assert(vim.fn.executable('node') == 1, 'node is not on PATH')
assert(vim.fn.isdirectory(CHROME_APP) == 1, 'no Chrome in ' .. CHROME_APP)
assert(vim.fn.filereadable(TSC) == 1, 'no tsc in ' .. TSC)

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
local project = assert(vim.uv.fs_realpath(temp))

---@param name string
---@param lines string[]
---@return string path
local function write(name, lines)
  local path = vim.fs.joinpath(project, name)
  vim.fn.writefile(lines, path)
  return path
end

---@param path string
local function compile(path)
  local result = vim
    .system({
      'node',
      TSC,
      '--jsx',
      'react',
      '--jsxFactory',
      'h',
      '--sourceMap',
      '--target',
      'es2020',
      path,
    })
    :wait(TSC_TIMEOUT_MS)
  assert(result.code == 0, 'tsc failed: ' .. (result.stdout or '') .. (result.stderr or ''))
end

-- The launch.json is written again for the Chrome case, because the port of
-- the static server is known only after the server starts.
---@param configurations table[]
local function write_launch_json(configurations)
  vim.fn.mkdir(vim.fs.joinpath(project, '.vscode'), 'p')
  local path = write(
    vim.fs.joinpath('.vscode', 'launch.json'),
    { vim.json.encode({ version = '0.2.0', configurations = configurations }) }
  )
  helpers.trust(path)
end

local node_ts = write(NODE_FILE, NODE_TS)
local page_tsx = write(PAGE_FILE, PAGE_TSX)
write(PAGE_HTML, { ('<script src="%s"></script>'):format(PAGE_SCRIPT) })
compile(node_ts)
compile(page_tsx)
vim.cmd.cd(project)

local dap = require('dap')
local provider = require('config.vscode.integration.dap')

-- The config of launch.json that the provider gives to the picker.
---@param bufnr integer
---@param name string
---@return table
local function pick(bufnr, name)
  for _, config in ipairs(provider.configs(bufnr)) do
    if config.name == name then
      return config
    end
  end
  error('the provider has no config ' .. name)
end

-- A case that fails can leave a session, which would break the next case.
local function end_sessions()
  pcall(dap.terminate, { all = true, hierarchy = true })
end

-- (a) A pwa-node launch of a TS program stops in the TS file.
write_launch_json({
  {
    name = NODE_CONFIG_NAME,
    type = 'pwa-node',
    request = 'launch',
    program = '${workspaceFolder}/program.js',
    cwd = '${workspaceFolder}',
  },
})
local node_ok, node_err = pcall(function()
  local buf = helpers.edit(node_ts)
  vim.api.nvim_win_set_cursor(0, { NODE_BREAK_LINE, 0 })
  dap.toggle_breakpoint()
  dap.run(pick(buf, NODE_CONFIG_NAME))
  dap_helpers.wait_stopped(NODE_FILE, NODE_BREAK_LINE, 'node launch.json')
  assert(dap.session().config.type == 'pwa-node', 'node: the session is not a pwa-node session')
  dap.step_over()
  dap_helpers.wait_stopped(NODE_FILE, NODE_BREAK_LINE + 1, 'node step')
  local message = dap_helpers.evaluate('message')
  assert(message:find(NODE_MESSAGE, 1, true), 'node message is ' .. message)
  dap_helpers.end_session('node launch.json')
end)
if not node_ok then
  end_sessions()
end
dap.clear_breakpoints()

-- (b) A pwa-chrome launch of a TSX page stops in the TSX file. The URL is
-- on the static server, and webRoot maps the URL of the script to a file.
local server_port
local server_stderr = {}
local server = vim.system({ 'node', STATIC_SERVER, project }, {
  stdout = function(_, data)
    server_port = server_port or (data and data:match('%d+'))
  end,
  stderr = function(_, data)
    table.insert(server_stderr, data)
  end,
})

local chrome_ok, chrome_err = pcall(function()
  helpers.wait_for(function()
    return server_port ~= nil
  end, SERVER_TIMEOUT_MS, 'static server did not start: ' .. table.concat(server_stderr))

  write_launch_json({
    {
      name = CHROME_CONFIG_NAME,
      type = 'pwa-chrome',
      request = 'launch',
      url = ('http://%s:%s/%s'):format(LOCAL_HOST, server_port, PAGE_HTML),
      webRoot = '${workspaceFolder}',
      runtimeArgs = { CHROME_HEADLESS_ARG },
    },
  })
  local buf = helpers.edit(page_tsx)
  vim.api.nvim_win_set_cursor(0, { PAGE_BREAK_LINE, 0 })
  dap.toggle_breakpoint()
  dap.run(pick(buf, CHROME_CONFIG_NAME))
  dap_helpers.wait_stopped(PAGE_FILE, PAGE_BREAK_LINE, 'chrome launch.json')
  assert(
    dap.session().config.type == 'pwa-chrome',
    'chrome: the session is not a pwa-chrome session'
  )
  local message = dap_helpers.evaluate('message')
  assert(message:find(PAGE_MESSAGE, 1, true), 'chrome message is ' .. message)
  dap_helpers.end_session('chrome launch.json')
end)
if not chrome_ok then
  end_sessions()
end
dap.clear_breakpoints()
server:kill(9)
vim.fn.delete(project, 'rf')
assert(node_ok, node_err)
assert(chrome_ok, chrome_err)

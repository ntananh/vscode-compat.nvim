-- Shared helpers for the debug specs: wait for a debug session to stop or
-- end, evaluate in it, see the dap-ui panel, wait for a debuggee port, make
-- a Python venv.
local helpers = require('helpers')

local M = {}

local STOP_TIMEOUT_MS = 30000
local END_TIMEOUT_MS = 10000
local EVAL_TIMEOUT_MS = 5000
local VENV_TIMEOUT_MS = 60000
-- lsof starts a process at each poll, so poll slower than helpers.wait_for.
local LISTEN_POLL_MS = 200
-- One window of the dap-ui panel, see lua/config/dap_ui.lua.
local DAPUI_SCOPES = 'dapui_scopes'

local function dap()
  return require('dap')
end

--- Waits until the session stops at line of file. Compares the base name
--- of the source path: debugpy sends a path with no source name.
---@param file string
---@param line integer
---@param case string the spec case, for the failure message
function M.wait_stopped(file, line, case)
  helpers.wait_for(function()
    local session = dap().session()
    local frame = session and session.current_frame
    local path = frame and frame.source and frame.source.path
    return path ~= nil and frame.line == line and vim.fs.basename(path) == file
  end, STOP_TIMEOUT_MS, ('%s: did not stop at %s:%d'):format(case, file, line))
end

--- Evaluates expression in the current frame, as the REPL does.
---@param expression string
---@return string answer The result, or the error when the request fails.
function M.evaluate(expression)
  local session = assert(dap().session(), 'no debug session')
  local answer
  session:request('evaluate', {
    expression = expression,
    frameId = session.current_frame.id,
    context = 'repl',
  }, function(err, response)
    answer = err and ('error: ' .. vim.inspect(err)) or response.result
  end)
  helpers.wait_for(function()
    return answer ~= nil
  end, EVAL_TIMEOUT_MS, 'no answer to evaluate ' .. expression)
  return answer
end

---@param case string the spec case, for the failure message
function M.end_session(case)
  dap().terminate()
  helpers.wait_for(function()
    return dap().session() == nil
  end, END_TIMEOUT_MS, case .. ': debug session did not end')
end

--- True when the dap-ui panel shows in the current tab.
---@return boolean
function M.dapui_is_open()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == DAPUI_SCOPES then
      return true
    end
  end
  return false
end

---@param port string
---@return boolean
function M.is_listening(port)
  local lsof = vim.system({ 'lsof', '-nP', '-t', '-iTCP:' .. port, '-sTCP:LISTEN' }):wait()
  return lsof.code == 0
end

--- Waits until a debuggee listens on port. The failure message has the
--- stderr of the debuggee, read when the wait fails.
---@param port string
---@param timeout_ms integer
---@param debuggee string its name, for the failure message
---@param stderr string[] the stderr chunks of the debuggee
function M.wait_listening(port, timeout_ms, debuggee, stderr)
  local listening = vim.wait(timeout_ms, function()
    return M.is_listening(port)
  end, LISTEN_POLL_MS)
  if not listening then
    error(debuggee .. ' did not listen: ' .. table.concat(stderr), 2)
  end
end

--- Makes project/.venv with no pip. It has no debugpy.
---@param project string
function M.create_venv(project)
  local venv = vim
    .system({ 'python3', '-m', 'venv', '--without-pip', '.venv' }, { cwd = project })
    :wait(VENV_TIMEOUT_MS)
  assert(venv.code == 0, 'python3 -m venv failed: ' .. (venv.stderr or ''))
end

return M

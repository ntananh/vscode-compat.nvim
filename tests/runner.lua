-- Runs one spec inside nvim for run.sh. Paths come in through the
-- environment, so a quote in a path can never break Lua source.
--
-- run.sh counts a spec as passed only when this file writes PASS_MARKER to
-- SPEC_RESULT. A spec that quits nvim early, or a runner that fails to load,
-- writes nothing and fails. A spec that calls helpers.skip writes
-- SKIP_MARKER and its reason on the next line.
local PASS_MARKER = 'pass'
local SKIP_MARKER = 'skip'

-- Time for callbacks the spec scheduled (vim.schedule, defer_fn, autocmds
-- fired late) to run, so their errors count against the spec.
local ASYNC_SETTLE_MS = 50

package.path = vim.env.SPEC_TESTS_DIR .. '/?.lua;' .. package.path

-- stdpath('state') follows the env, so state a spec saves, such as the
-- tree width, goes to nvim's temp dir and not to the real one. run.sh
-- turns shada off, as it got its path at startup.
vim.env.XDG_STATE_HOME = vim.fn.tempname()

local function fail(message)
  io.stderr:write(tostring(message) .. '\n')
  -- :cquit does not fire ExitPre, which :qa! of a pass fires. nvim-dap
  -- closes its sessions there and so stops its debug adapter: without it,
  -- the js-debug server of a failed spec ran on with no parent.
  local ok, err = pcall(vim.api.nvim_exec_autocmds, 'ExitPre', {})
  if not ok then
    io.stderr:write('ExitPre failed: ' .. tostring(err) .. '\n')
  end
  vim.cmd('cquit 1')
end

---@param content string
local function finish(content)
  local file = assert(io.open(vim.env.SPEC_RESULT, 'w'))
  file:write(content)
  file:close()
  vim.cmd('qa!')
end

local function pass()
  finish(PASS_MARKER)
end

-- debug.traceback gives a table error back unchanged, so a skip keeps its
-- reason.
local ok, err = xpcall(dofile, debug.traceback, vim.env.SPEC_PATH)
if not ok then
  local reason = require('helpers').skip_reason(err)
  if reason then
    finish(SKIP_MARKER .. '\n' .. reason)
    return
  end
  fail(err)
  return
end

-- Clear first, so an error a spec caught on purpose with pcall does not count.
vim.v.errmsg = ''
vim.wait(ASYNC_SETTLE_MS)
if vim.v.errmsg ~= '' then
  fail('error after the spec body returned: ' .. vim.v.errmsg)
  return
end

pass()

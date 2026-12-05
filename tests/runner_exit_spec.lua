-- A spec that fails must get the same exit cleanup as one that passes.
-- nvim-dap stops a debug adapter on ExitPre, and nvim does not stop the
-- processes it started when it exits. Without ExitPre, the js-debug server
-- of a failed spec ran on with no parent. The spec here starts a detached
-- child as nvim-dap does and stops it on ExitPre, then fails. This spec
-- runs a copy of run.sh on a temp tests folder.
local TESTS_DIR = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local RUNNER_FILES = { 'run.sh', 'runner.lua', 'helpers.lua' }
local SPEC_ERROR = 'the spec failed on purpose'
-- Longer than the run, so a child alive after the run was not stopped.
local CHILD_SLEEP_S = 60
-- The OS can need a moment to remove a stopped child.
local CHILD_GONE_TIMEOUT_MS = 2000

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
for _, name in ipairs(RUNNER_FILES) do
  assert(vim.uv.fs_copyfile(vim.fs.joinpath(TESTS_DIR, name), vim.fs.joinpath(temp, name)))
end
local pid_file = vim.fs.joinpath(temp, 'child.pid')
vim.fn.writefile({
  ('local handle, pid = assert(vim.uv.spawn("sleep", { args = { "%d" }, detached = true }, function() end))'):format(
    CHILD_SLEEP_S
  ),
  ('vim.fn.writefile({ tostring(pid) }, %q)'):format(pid_file),
  'vim.api.nvim_create_autocmd("ExitPre", { callback = function() handle:kill("sigterm") end })',
  ('error(%q)'):format(SPEC_ERROR),
}, vim.fs.joinpath(temp, 'failing_spec.lua'))

local run = vim
  .system({ 'bash', vim.fs.joinpath(temp, 'run.sh'), 'failing' }, {
    env = { SPEC_JOBS = '1' },
  })
  :wait()
local child_pid = tonumber(vim.fn.readfile(pid_file)[1])
vim.fn.delete(temp, 'rf')

local output = (run.stdout or '') .. (run.stderr or '')
assert(child_pid, 'the failing spec did not start its child:\n' .. output)
local is_gone = vim.wait(CHILD_GONE_TIMEOUT_MS, function()
  return vim.uv.kill(child_pid, 0) ~= 0
end, 50)
if not is_gone then
  vim.uv.kill(child_pid, 'sigkill')
end
assert(is_gone, 'the child of a failed spec still runs: ExitPre did not fire')
assert(output:find('FAIL failing', 1, true), 'the failed spec does not show FAIL:\n' .. output)
assert(output:find(SPEC_ERROR, 1, true), 'the error of the spec is not shown:\n' .. output)
assert(run.code ~= 0, 'a failed spec did not fail the run:\n' .. output)

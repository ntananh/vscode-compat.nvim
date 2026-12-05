-- run.sh prints its report only at the end. A run of slow specs, such as the
-- browser specs, then gives no output for minutes, and a stuck spec looks
-- the same as a slow one. So run.sh names each spec on stderr when it starts.
-- This spec runs a copy of run.sh on a temp tests folder. The inner spec
-- waits until the outer spec saw its start line, so the line must come while
-- the spec runs, not after it.
local TESTS_DIR = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local RUNNER_FILES = { 'run.sh', 'runner.lua', 'helpers.lua' }
local START_LINE = 'RUN waiting'
-- The inner spec gives up after this time, so a run.sh with no start line
-- fails and does not hang.
local INNER_WAIT_MS = 5000
local OUTER_WAIT_MS = 20000

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
for _, name in ipairs(RUNNER_FILES) do
  assert(vim.uv.fs_copyfile(vim.fs.joinpath(TESTS_DIR, name), vim.fs.joinpath(temp, name)))
end
local go_file = vim.fs.joinpath(temp, 'go')
vim.fn.writefile({
  ('local seen = vim.wait(%d, function() return vim.uv.fs_stat(%q) ~= nil end, 10)'):format(
    INNER_WAIT_MS,
    go_file
  ),
  'assert(seen, "run.sh printed no start line while the spec ran")',
}, vim.fs.joinpath(temp, 'waiting_spec.lua'))

local stderr = ''
local run = vim.system({ 'bash', vim.fs.joinpath(temp, 'run.sh'), 'waiting' }, {
  env = { SPEC_JOBS = '1' },
  stderr = function(_, chunk)
    if not chunk then
      return
    end
    stderr = stderr .. chunk
    -- A fast callback cannot call vim.fn, so plain io makes the file.
    if stderr:find(START_LINE, 1, true) then
      assert(io.open(go_file, 'w')):close()
    end
  end,
})
local result = run:wait(OUTER_WAIT_MS)
vim.fn.delete(temp, 'rf')

local stdout = result.stdout or ''
local output = stdout .. stderr
assert(stderr:find(START_LINE, 1, true), 'no start line on stderr:\n' .. output)
assert(
  output:find('PASS waiting', 1, true),
  'the start line did not come while the spec ran:\n' .. output
)
-- The report on stdout stays as it was, so a reader of it does not change.
assert(not stdout:find(START_LINE, 1, true), 'the start line is on stdout:\n' .. output)
assert(result.code == 0, ('the run failed, code %d:\n%s'):format(result.code, output))

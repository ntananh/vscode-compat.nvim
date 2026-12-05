-- A spec that cannot run here, for example with no Next.js package, must
-- show SKIP and not PASS. A PASS would claim that the behavior was verified.
-- The run must still succeed, as a missing tool is not a failure of the code.
-- This spec runs a copy of run.sh on a temp tests folder.
local TESTS_DIR = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local RUNNER_FILES = { 'run.sh', 'runner.lua', 'helpers.lua' }
local SKIP_REASON = 'the tool is not installed'

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
for _, name in ipairs(RUNNER_FILES) do
  assert(vim.uv.fs_copyfile(vim.fs.joinpath(TESTS_DIR, name), vim.fs.joinpath(temp, name)))
end
vim.fn.writefile({
  ('require("helpers").skip(%q)'):format(SKIP_REASON),
  'error("the spec ran on after skip")',
}, vim.fs.joinpath(temp, 'skipped_spec.lua'))
vim.fn.writefile({ 'assert(true)' }, vim.fs.joinpath(temp, 'passed_spec.lua'))

---@param env table<string, string>
---@return vim.SystemCompleted
local function run_specs(env)
  return vim
    .system({ 'bash', vim.fs.joinpath(temp, 'run.sh'), 'skipped', 'passed' }, {
      env = vim.tbl_extend('force', { SPEC_JOBS = '1' }, env),
    })
    :wait()
end

-- The outer run can be strict too, so the default run sets the default.
local run = run_specs({ SPEC_SKIP_FAILS = '0' })
-- A release check must not count a skip as verified, so SPEC_SKIP_FAILS
-- makes a skip fail the run.
local strict_run = run_specs({ SPEC_SKIP_FAILS = '1' })
vim.fn.delete(temp, 'rf')

local output = (run.stdout or '') .. (run.stderr or '')
assert(
  output:find('SKIP skipped: ' .. SKIP_REASON, 1, true),
  'no SKIP line with the reason:\n' .. output
)
assert(not output:find('PASS skipped', 1, true), 'the skipped spec shows PASS:\n' .. output)
assert(output:find('PASS passed', 1, true), 'a passing spec does not show PASS:\n' .. output)
assert(run.code == 0, ('a skip failed the run, code %d:\n%s'):format(run.code, output))

local strict_output = (strict_run.stdout or '') .. (strict_run.stderr or '')
assert(
  strict_output:find('SKIP skipped: ' .. SKIP_REASON, 1, true),
  'strict: no SKIP line with the reason:\n' .. strict_output
)
assert(strict_run.code ~= 0, 'strict: a skip did not fail the run:\n' .. strict_output)
assert(
  strict_output:find('SPEC_SKIP_FAILS', 1, true),
  'strict: the failure does not name SPEC_SKIP_FAILS:\n' .. strict_output
)

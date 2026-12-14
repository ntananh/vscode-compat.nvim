-- Specs that run at the same time must not share one cache folder. The
-- Lua loader of Neovim writes a cache file in 2 steps: first the header,
-- then the bytecode. A spec that reads the file between the steps loads an
-- empty chunk, and the module becomes true, as in "attempt to index upvalue
-- 'strategy' (a boolean value)". A clean install, as in the release check,
-- writes all the cache files at the same time.
-- This spec runs a copy of run.sh on a temp tests folder.
local TESTS_DIR = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')
local RUNNER_FILES = { 'run.sh', 'runner.lua', 'helpers.lua' }
local SPEC_NAMES = { 'first', 'second' }

local temp = vim.fn.tempname()
vim.fn.mkdir(temp, 'p')
for _, name in ipairs(RUNNER_FILES) do
  assert(vim.uv.fs_copyfile(vim.fs.joinpath(TESTS_DIR, name), vim.fs.joinpath(temp, name)))
end

-- Each spec writes its cache folder to a file of its name.
local record_dir = vim.fs.joinpath(temp, 'records')
vim.fn.mkdir(record_dir, 'p')
for _, name in ipairs(SPEC_NAMES) do
  vim.fn.writefile({
    ('vim.fn.writefile({ vim.fn.stdpath("cache") }, vim.env.CACHE_RECORD_DIR .. "/%s")'):format(
      name
    ),
  }, vim.fs.joinpath(temp, name .. '_spec.lua'))
end

local shared_cache = vim.fs.joinpath(temp, 'shared-cache')
local run = vim
  .system({ 'bash', vim.fs.joinpath(temp, 'run.sh'), unpack(SPEC_NAMES) }, {
    env = {
      SPEC_JOBS = tostring(#SPEC_NAMES),
      CACHE_RECORD_DIR = record_dir,
      XDG_CACHE_HOME = shared_cache,
    },
  })
  :wait()
local output = (run.stdout or '') .. (run.stderr or '')

---@param name string
---@return string?
local function cache_of(name)
  local path = vim.fs.joinpath(record_dir, name)
  return vim.uv.fs_stat(path) and vim.fn.readfile(path)[1] or nil
end

local first = cache_of('first')
local second = cache_of('second')
local first_left = first and vim.uv.fs_stat(first) ~= nil
local second_left = second and vim.uv.fs_stat(second) ~= nil
vim.fn.delete(temp, 'rf')

assert(run.code == 0, ('the run failed, code %d:\n%s'):format(run.code, output))
assert(first and second, 'a spec did not record its cache:\n' .. output)
assert(first ~= second, 'the specs share the cache folder ' .. first)
for _, cache in ipairs({ first, second }) do
  assert(
    not vim.fs.relpath(shared_cache, cache),
    ('a spec used the cache of XDG_CACHE_HOME: %s'):format(cache)
  )
end
assert(not first_left and not second_left, 'the runner did not remove the cache folders')

-- A fresh config with only this plugin and its pinned dependencies, for
-- tests/fresh/run.sh. It is also the install recipe of the README: each
-- line here is a step that a user config must do.
--
-- run.sh sets the XDG folders, so lazy.nvim installs into a new data folder
-- and nothing of the user config loads. The install runs once in run.sh,
-- before the specs, because the specs start in parallel.

-- The pins of the version matrix in the README. run.sh checks that each
-- installed plugin is at its pin.
local LAZY_COMMIT = '85c7ff3'
local OVERSEER_COMMIT = '95b1099'
local DAP_COMMIT = 'cfa2d58'
local DAP_PYTHON_COMMIT = '1808458'
local LAZY_URL = 'https://github.com/folke/lazy.nvim.git'

local PLUGIN_DIR = assert(vim.env.VSCODE_COMPAT_PLUGIN_DIR, 'VSCODE_COMPAT_PLUGIN_DIR is not set')
local DEBUGPY_ADAPTER =
  assert(vim.env.VSCODE_COMPAT_DEBUGPY_ADAPTER, 'VSCODE_COMPAT_DEBUGPY_ADAPTER is not set')
local JS_DEBUG_ADAPTER =
  assert(vim.env.VSCODE_COMPAT_JS_DEBUG_ADAPTER, 'VSCODE_COMPAT_JS_DEBUG_ADAPTER is not set')

local LOCAL_HOST = '127.0.0.1'
local PORT_VARIABLE = '${port}'
-- A launch.json written for VS Code has the types node and chrome. VS Code
-- changes them to the js-debug types before it sends the config, and the
-- js-debug server disconnects on the old names.
local JS_DEBUG_TYPES = { node = 'pwa-node', chrome = 'pwa-chrome' }

local lazy_dir = vim.fs.joinpath(vim.fn.stdpath('data'), 'lazy', 'lazy.nvim')
if not vim.uv.fs_stat(lazy_dir) then
  local clone = vim.system({ 'git', 'clone', '--filter=blob:none', LAZY_URL, lazy_dir }):wait()
  assert(clone.code == 0, 'lazy.nvim clone failed: ' .. (clone.stderr or ''))
  local checkout = vim.system({ 'git', '-C', lazy_dir, 'checkout', '-q', LAZY_COMMIT }):wait()
  assert(checkout.code == 0, 'lazy.nvim checkout failed: ' .. (checkout.stderr or ''))
end
vim.opt.rtp:prepend(lazy_dir)

---@param dap table
local function register_js_debug(dap)
  local server = {
    type = 'server',
    host = LOCAL_HOST,
    port = PORT_VARIABLE,
    executable = { command = JS_DEBUG_ADAPTER, args = { PORT_VARIABLE, LOCAL_HOST } },
  }
  for _, js_debug_type in pairs(JS_DEBUG_TYPES) do
    dap.adapters[js_debug_type] = server
  end
  for vscode_type, js_debug_type in pairs(JS_DEBUG_TYPES) do
    dap.adapters[vscode_type] = vim.tbl_extend('force', server, {
      enrich_config = function(config, on_config)
        on_config(vim.tbl_extend('force', config, { type = js_debug_type }))
      end,
    })
  end
end

require('lazy').setup({
  {
    dir = PLUGIN_DIR,
    name = 'vscode-compat.nvim',
    -- plugin/vscode_compat.lua makes :VscodeValidate at startup. It loads
    -- no other module.
    lazy = false,
  },
  {
    'stevearc/overseer.nvim',
    commit = OVERSEER_COMMIT,
    cmd = { 'OverseerRun', 'OverseerToggle' },
    opts = {
      -- Overseer's own tasks.json reader would add each task a second time.
      disable_template_modules = { 'overseer.template.vscode' },
      -- The native DAP hook would run preLaunchTask a second time.
      dap = false,
    },
    config = function(_, opts)
      local overseer = require('overseer')
      overseer.setup(opts)
      require('vscode_compat.integration.overseer').setup(overseer)
    end,
  },
  {
    'mfussenegger/nvim-dap',
    commit = DAP_COMMIT,
    -- With no keys, cmd or event, lazy.nvim loads nvim-dap at startup. Its
    -- config then loads the whole reader of the files at each start.
    lazy = true,
    dependencies = {
      { 'mfussenegger/nvim-dap-python', commit = DAP_PYTHON_COMMIT },
    },
    config = function()
      local dap = require('dap')
      -- dap-python registers the adapters python and debugpy.
      require('dap-python').setup(DEBUGPY_ADAPTER)
      register_js_debug(dap)
      require('vscode_compat.integration.dap').setup(dap)
    end,
  },
}, {
  -- The lock file goes to the fresh data folder, not into the repo.
  lockfile = vim.fs.joinpath(vim.fn.stdpath('data'), 'lazy-lock.json'),
  install = { missing = true },
  change_detection = { enabled = false },
  checker = { enabled = false },
  rocks = { enabled = false },
})

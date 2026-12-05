-- Shared helpers for nvim/tests/*_spec.lua. run.sh puts this directory on
-- package.path, so specs load it with require('helpers').
local M = {}

local POLL_INTERVAL_MS = 50
local ATTACH_TIMEOUT_MS = 5000
local TESTS_DIR = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h')

--- Waits until pred returns true. Raises msg when timeout_ms passes first.
---@param pred fun(): boolean
---@param timeout_ms integer
---@param msg string
function M.wait_for(pred, timeout_ms, msg)
  if vim.wait(timeout_ms, pred, POLL_INTERVAL_MS) then
    return
  end
  error(msg, 2)
end

-- The metatable that marks the error value of skip.
local SKIP_MT = {}

--- Stops the spec when a tool it needs is not here. run.sh shows SKIP with
--- the reason, not PASS: a skipped spec verified nothing.
---@param reason string
function M.skip(reason)
  error(setmetatable({ reason = reason }, SKIP_MT), 0)
end

--- The reason of a skip, or nil when err is a different error.
---@param err any
---@return string?
function M.skip_reason(err)
  if getmetatable(err) == SKIP_MT then
    return err.reason
  end
  return nil
end

--- Opens a file and returns its buffer. A relative path resolves against
--- nvim/tests, so specs can write edit('fixtures/ts/index.ts').
--- :edit runs filetype detection, which fires FileType.
---@param path string
---@return integer bufnr
function M.edit(path)
  local full_path = path
  if not vim.startswith(path, '/') then
    full_path = TESTS_DIR .. '/' .. path
  end

  vim.cmd.edit(vim.fn.fnameescape(full_path))
  return vim.api.nvim_get_current_buf()
end

--- Trusts path, as :trust does. A headless nvim cannot answer the trust
--- prompt of vim.secure.read.
---@param path string
function M.trust(path)
  -- runner.lua points the state dir, where the trust file lives, at a new
  -- temp path.
  vim.fn.mkdir(vim.fn.stdpath('state'), 'p')
  assert(vim.secure.trust({ action = 'allow', path = path }))
end

-- An in-process server that answers formatting with text.
local function fake_format_server(text)
  return function(dispatchers)
    local is_closing = false
    local next_id = 0
    return {
      request = function(method, _, callback)
        next_id = next_id + 1
        if method == 'initialize' then
          callback(nil, { capabilities = { documentFormattingProvider = true } })
        elseif method == 'textDocument/formatting' then
          callback(nil, {
            {
              range = { start = { line = 0, character = 0 }, ['end'] = { line = 1, character = 0 } },
              newText = text .. '\n',
            },
          })
        elseif method == 'shutdown' then
          callback(nil, vim.NIL)
        end
        return true, next_id
      end,
      notify = function(method)
        if method == 'exit' then
          dispatchers.on_exit(0, 0)
        end
        return true
      end,
      is_closing = function()
        return is_closing
      end,
      terminate = function()
        if is_closing then
          return
        end
        is_closing = true
        dispatchers.on_exit(0, 0)
      end,
    }
  end
end

--- Attaches a fake language server to buf. Its formatting replaces the
--- first line with text.
---@param buf integer
---@param root string
---@param text string
function M.attach_format_server(buf, root, text)
  local id = vim.lsp.start({
    name = 'fake_format',
    cmd = fake_format_server(text),
    root_dir = root,
  }, { bufnr = buf })
  local client_id = assert(id, 'fake_format did not start')
  M.wait_for(function()
    local client = vim.lsp.get_client_by_id(client_id)
    return client ~= nil and client.initialized == true
  end, ATTACH_TIMEOUT_MS, 'fake_format did not initialize')
end

return M

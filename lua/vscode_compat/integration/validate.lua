-- :VscodeValidate: the problems of .vscode/tasks.json and launch.json in
-- the quickfix list. It reads the files only, so it needs no task runner.
-- Only the bang loads nvim-dap, for the adapter check. Startup runs setup,
-- so the reader of the files loads only when the command runs.

local M = {}

local VALIDATE_TITLE = 'VscodeValidate'

-- The file in the window, or nil for a buffer with no file.
---@return string?
local function window_file()
  local name = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype == '' and name ~= '' then
    return vim.fn.fnamemodify(name, ':p')
  end
  return nil
end

---@param diagnostics vscode_launch.Diagnostic[]
---@param severity table the SEVERITY values of vscode_compat
---@return table[] items
local function quickfix_items(diagnostics, severity)
  local quickfix_type = {
    [severity.ERROR] = 'E',
    [severity.WARNING] = 'W',
  }
  return vim.tbl_map(function(diagnostic)
    return {
      filename = diagnostic.file,
      lnum = diagnostic.lnum or 1,
      type = quickfix_type[diagnostic.severity],
      text = diagnostic.message,
    }
  end, diagnostics)
end

---Puts the problems of the nearest tasks.json and launch.json in the
---quickfix list and opens it. Each file has its own nearest folder. With no
---problem it only tells so. Only with a bang does it check the adapters of
---nvim-dap, and load nvim-dap for that.
---@param command { bang: boolean }? the arguments of the user command
local function run(command)
  local vscode = require('vscode_compat')
  local file = window_file()
  local dir = vscode.search_dir(file)
  local checked = {}
  local items = {}
  local tasks_root = vscode.find_root(dir)
  if tasks_root then
    local path = vim.fs.joinpath(tasks_root, '.vscode', 'tasks.json')
    table.insert(checked, path)
    vim.list_extend(items, quickfix_items(vscode.validate(tasks_root), vscode.SEVERITY))
  end
  local launch_root = vscode.find_root(vscode.search_dir(file, 'launch.json'), 'launch.json')
  if launch_root then
    local path = vim.fs.joinpath(launch_root, '.vscode', 'launch.json')
    table.insert(checked, path)
    -- Only nvim-dap knows its adapters, so the check loads it. Without the
    -- bang, the result depends on the files only.
    local opts = nil
    if command and command.bang then
      opts = { has_adapter = require('vscode_compat.integration.dap').has_adapter }
    end
    local diagnostics = vscode.validate_launch(launch_root, opts)
    vim.list_extend(items, quickfix_items(diagnostics, vscode.SEVERITY))
  end
  if #checked == 0 then
    vim.notify(
      'no .vscode/tasks.json or .vscode/launch.json in ' .. dir .. ' or above',
      vim.log.levels.ERROR,
      { title = VALIDATE_TITLE }
    )
    return
  end

  vim.fn.setqflist({}, ' ', { title = VALIDATE_TITLE, items = items })
  if #items == 0 then
    vim.notify(
      table.concat(checked, ' and ') .. ': no problem found',
      vim.log.levels.INFO,
      { title = VALIDATE_TITLE }
    )
    return
  end
  vim.cmd.copen()
end

---Creates :VscodeValidate.
function M.setup()
  vim.api.nvim_create_user_command(VALIDATE_TITLE, run, {
    desc = 'List the problems of .vscode/tasks.json and launch.json, ! adds the adapters',
    bang = true,
  })
end

return M

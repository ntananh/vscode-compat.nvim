-- The OS of nvim and the block of a task or a launch configuration that VS
-- Code reads on it.
local loader = require('vscode_compat.loader')

local M = {}

local is_object = loader.is_object
local drop_nulls = loader.drop_nulls

local SYSNAME_MAC = 'Darwin'
local SYSNAME_WINDOWS = 'Windows_NT'

-- The block of a task or of a configuration that VS Code reads on each OS,
-- by uname sysname.
local OS_BLOCK = {
  [SYSNAME_MAC] = 'osx',
  Linux = 'linux',
  [SYSNAME_WINDOWS] = 'windows',
}
local PLATFORM_KEYS = { 'windows', 'osx', 'linux' }
local SYSNAME = vim.uv.os_uname().sysname

---The block key of this OS, or nil on an OS that VS Code has no block for.
---@return string?
local function os_key()
  return OS_BLOCK[SYSNAME]
end

---@return boolean
local function is_windows()
  return SYSNAME == SYSNAME_WINDOWS
end

---@return boolean
local function is_mac()
  return SYSNAME == SYSNAME_MAC
end

-- The block of this OS over the configuration. As getEffectiveConfigForPlatform
-- of VS Code (src/vs/workbench/contrib/debug/common/debugUtils.ts), the merge
-- is shallow, so a field of the block replaces the whole field, and only
-- presentation merges one level deeper.
---@param config table
---@return table? merged, string? err, string? property the OS key of the block, with err
local function apply_block(config)
  local key = os_key()
  local block = key and config[key]
  local merged = vim.deepcopy(config)
  if block ~= nil and block ~= vim.NIL then
    if not is_object(block) then
      return nil, key .. ' must be an object', key
    end
    merged = vim.tbl_extend('force', merged, drop_nulls(block))
    if is_object(config.presentation) and is_object(block.presentation) then
      merged.presentation = vim.tbl_extend('force', config.presentation, block.presentation)
    end
  end
  for _, platform_key in ipairs(PLATFORM_KEYS) do
    merged[platform_key] = nil
  end
  return drop_nulls(merged)
end

M.OS_BLOCK = OS_BLOCK
M.PLATFORM_KEYS = PLATFORM_KEYS
M.SYSNAME = SYSNAME
M.os_key = os_key
M.apply_block = apply_block
M.is_windows = is_windows
M.is_mac = is_mac

return M

-- Finds the project folder that holds .vscode and names its files.
local loader = require('vscode_compat.loader')

local M = {}

local VSCODE_DIR = loader.VSCODE_DIR
local TASKS_FILE = 'tasks.json'
local LAUNCH_FILE = 'launch.json'

---Nearest folder at dir or above it with .vscode/tasks.json, or with the
---other file of .vscode that name gives, as vtask finds the project.
---@param dir string absolute
---@param name string? file in .vscode, tasks.json when nil
---@return string? root
local function find_root(dir, name)
  local folder = dir
  while true do
    if vim.uv.fs_stat(vim.fs.joinpath(folder, VSCODE_DIR, name or TASKS_FILE)) then
      return folder
    end
    local parent = vim.fs.dirname(folder)
    if parent == folder then
      return nil
    end
    folder = parent
  end
end

M.VSCODE_DIR = VSCODE_DIR
M.TASKS_FILE = TASKS_FILE
M.LAUNCH_FILE = LAUNCH_FILE
M.find_root = find_root

return M

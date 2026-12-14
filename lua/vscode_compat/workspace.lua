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

---The file with the links of its folder resolved, so that two names of one
---file are equal, such as /tmp and /private/tmp on macOS. The file itself
---can be new and not on disk yet.
---@param file string absolute
---@return string
local function real_file(file)
  local real_dir = vim.uv.fs_realpath(vim.fs.dirname(file))
  return real_dir and vim.fs.joinpath(real_dir, vim.fs.basename(file)) or vim.fs.normalize(file)
end

---True when an entry in the root folder is a link to the file or to a
---folder above it. Only the root is read, where a worktree has its links.
---@param root string
---@param file string absolute, links resolved
---@return boolean
local function root_links_to(root, file)
  for entry, entry_type in vim.fs.dir(root) do
    if entry_type == 'link' then
      local target = vim.uv.fs_realpath(vim.fs.joinpath(root, entry))
      if target and vim.fs.relpath(target, file) then
        return true
      end
    end
  end
  return false
end

---The folder to search for the project from: the folder of the file, else
---the cwd. A worktree often links .env or .agent/ to the main checkout, and
---a file tree can open the link by its target. So when the project of the
---cwd has a link in its root to the file, the search starts at the cwd, and
---the task of the worktree does not run in the main checkout.
---@param file string? absolute path of the buffer, nil when it has no file
---@param name string? file in .vscode, tasks.json when nil
---@return string
local function search_dir(file, name)
  local cwd = vim.fn.getcwd()
  if not file then
    return cwd
  end

  local cwd_root = find_root(cwd, name)
  if cwd_root and root_links_to(cwd_root, real_file(file)) then
    return cwd
  end
  return vim.fs.dirname(file)
end

M.VSCODE_DIR = VSCODE_DIR
M.TASKS_FILE = TASKS_FILE
M.LAUNCH_FILE = LAUNCH_FILE
M.find_root = find_root
M.search_dir = search_dir

return M

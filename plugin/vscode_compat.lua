-- Startup makes only :VscodeValidate. The reader of the files, Overseer and
-- nvim-dap load when a command or a key needs them, so every start of nvim
-- pays only for this file.
if vim.g.loaded_vscode_compat == 1 then
  return
end
vim.g.loaded_vscode_compat = 1

require('vscode_compat.integration.validate').setup()

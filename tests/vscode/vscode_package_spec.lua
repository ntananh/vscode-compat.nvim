-- vscode_compat is the only API of the .vscode reader. The old facade
-- config.vscode_launch is retired, so no caller can read tasks.json through
-- a second module that can drift from the first.
local vscode = require('vscode_compat')

local loaded, err = pcall(require, 'config.vscode_launch')
assert(not loaded, 'config.vscode_launch is still a module')
assert(tostring(err):find("module 'config.vscode_launch' not found", 1, true), tostring(err))

-- vtask needs these two functions of the package.
assert(type(vscode.task_labels) == 'function', 'vscode_compat has no task_labels')
assert(type(vscode.task_line) == 'function', 'vscode_compat has no task_line')

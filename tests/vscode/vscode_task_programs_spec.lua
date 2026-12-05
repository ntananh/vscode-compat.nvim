-- The task picker shows the program of each task next to its label, as in
-- the design of the picker, so the user sees what a pick starts (mvnw, uv,
-- pnpm) before it starts. A task that only runs its dependsOn has no
-- program of its own. A task that cannot run has no program to show. The
-- order is the order of the picker. The group is the VS Code group of the
-- task, so a picker can put the build and test tasks in their own section.
local helpers = require('helpers')
local vscode = require('vscode_compat')

local root = vim.fn.tempname()
vim.fn.mkdir(root .. '/.vscode', 'p')
local tasks_path = root .. '/.vscode/tasks.json'
vim.fn.writefile(
  vim.split(
    [[
{
  "version": "2.0.0",
  "tasks": [
    { "label": "Backend: Run", "type": "shell", "command": "./mvnw spring-boot:run", "group": "build" },
    { "label": "Python: Run", "type": "shell", "command": "uv", "args": ["run", "main.py"],
      "group": { "kind": "test", "isDefault": true } },
    { "label": "Tool: Run", "type": "process", "command": "${workspaceFolder}/bin/my tool", "group": "none" },
    { "label": "Quoted: Run", "type": "shell", "command": "'./my build.sh' --fast", "group": "development" },
    { "label": "Mac: Run", "type": "shell", "command": "make", "osx": { "command": "gmake" }, "group": "rebuild" },
    { "label": "Env: Run", "type": "shell",
      "command": "set -a && . ./.env && set +a && ./mvnw spring-boot:run" },
    { "label": "Port: Run", "type": "shell", "command": "PORT=8080 ./mvnw spring-boot:run" },
    { "label": "Web: Run", "type": "shell", "command": "cd frontend || exit 1; pnpm dev" },
    { "label": "Cd: Only", "type": "shell", "command": "cd frontend" },
    { "label": "Blank: Run", "type": "shell", "command": "   " },
    { "label": "Dir: Run", "type": "process", "command": "${workspaceFolder}/" },
    { "label": "Development: Start", "dependsOn": ["Backend: Run", "Python: Run"] },
    { "label": "Lint", "type": "npm", "script": "lint", "group": "test" },
    { "label": "Hidden", "type": "shell", "command": "true", "hide": true }
  ]
}
]],
    '\n'
  ),
  tasks_path
)
helpers.trust(tasks_path)

local programs, err = vscode.task_programs(root)
assert(programs, 'task_programs failed: ' .. tostring(err))

local IS_MAC = vim.fn.has('mac') == 1
local expected = {
  { label = 'Backend: Run', program = 'mvnw', group = 'build' },
  -- The object form gives its kind.
  { label = 'Python: Run', program = 'uv', group = 'test' },
  -- A process command is one path, spaces included. VS Code reads "none"
  -- as no group.
  { label = 'Tool: Run', program = 'my tool' },
  -- VS Code drops a group it does not know, and the task stays.
  { label = 'Quoted: Run', program = 'my build.sh' },
  { label = 'Mac: Run', program = IS_MAC and 'gmake' or 'make', group = 'rebuild' },
  -- The shell setup before the program, such as set, a source of .env,
  -- cd or a variable for the command, is not the program. A command after
  -- || runs only when the one before fails, so it is not the program.
  { label = 'Env: Run', program = 'mvnw' },
  { label = 'Port: Run', program = 'mvnw' },
  { label = 'Web: Run', program = 'pnpm' },
  -- A line of only setup shows its first word, as that is what runs.
  { label = 'Cd: Only', program = 'cd' },
  -- A blank command or a folder path names no program. The pick still
  -- runs the task and tells why it fails.
  { label = 'Blank: Run' },
  { label = 'Dir: Run' },
  { label = 'Development: Start', has_dependencies = true },
  -- An npm task cannot run here, so it shows no program. It keeps its
  -- group, so it shows in the same section as in VS Code.
  { label = 'Lint', group = 'test' },
}
assert(
  vim.deep_equal(programs, expected),
  'task_programs: ' .. vim.inspect(programs) .. ' expected ' .. vim.inspect(expected)
)

-- The labels and the programs come in the same order, so the picker can
-- use either list.
local labels = assert(vscode.task_labels(root))
for index, entry in ipairs(programs) do
  assert(entry.label == labels[index], 'order differs at ' .. index)
end

-- An untrusted file gives the same error as task_labels.
local untrusted = vim.fn.tempname()
vim.fn.mkdir(untrusted .. '/.vscode', 'p')
vim.fn.writefile({ '{"version":"2.0.0","tasks":[]}' }, untrusted .. '/.vscode/tasks.json')
local no_programs, untrusted_err = vscode.task_programs(untrusted)
assert(no_programs == nil, 'an untrusted file gave programs')
local _, labels_err = vscode.task_labels(untrusted)
assert(untrusted_err == labels_err, ('errors differ: %s / %s'):format(untrusted_err, labels_err))

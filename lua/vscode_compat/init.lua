-- Reads the tasks of a project from .vscode/tasks.json, the file VS Code
-- uses. scripts/vtask uses it too.
--
-- The file can run shell commands, so nvim reads it only after the user
-- trusts it (:trust). A wrong field stops the task with the reason: a task
-- without the settings the project needs fails later, far from the cause.
local tasks = require('vscode_compat.tasks')
local validation = require('vscode_compat.validation')
local variables = require('vscode_compat.variables')
local workspace = require('vscode_compat.workspace')

local M = {}

---Labels of the tasks in the project's tasks.json that VS Code shows, in
---file order. A task with no label cannot be named, and VS Code drops a
---task with no command and no dependsOn. With no task, the command at the
---top of the file is a task. Two tasks with the same label give an error.
---@param root string project root
---@return string[]? labels, string? err
function M.task_labels(root)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return nil, err
  end
  return tasks_file.labels
end

---@class vscode_compat.TaskProgram
---@field label string
---@field program string? file name of the program that the task starts
---@field has_dependencies boolean? true when the task runs only its dependsOn
---@field group string? the VS Code group kind: build, test, clean or rebuild

---The tasks of task_labels in the same order, each with the program that
---it starts and its group, for the picker. A task that cannot run has no
---program, but keeps its group.
---@param root string project root
---@return vscode_compat.TaskProgram[]? programs, string? err
function M.task_programs(root)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return nil, err
  end
  local programs = {}
  for _, label in ipairs(tasks_file.labels) do
    local task = tasks_file.by_label[label]
    local program = not task.err and tasks.program_of(task.command) or nil
    table.insert(programs, {
      label = label,
      program = program,
      has_dependencies = not program
          and not task.err
          and task.depends_on ~= nil
          and #task.depends_on > 0
        or nil,
      group = task.group,
    })
  end
  return programs
end

---Shell line of the task with label, by the rules of VS Code: its
---dependencies first, then its command in its shell, cwd and env.
---scripts/vtask runs it in a terminal. Two tasks with the same label give
---an error.
---@param root string project root
---@param label string
---@return string? line, string? err
function M.task_line(root, label)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return nil, err
  end
  return tasks.task_line(tasks_file, label)
end

M.find_root = workspace.find_root
M.search_dir = workspace.search_dir

---The task with label and its dependsOn, resolved by the rules of VS Code
---and checked as task_line checks them. Nothing runs. A ${input:ID} needs
---its id in answers, else it is an error. ${file} and the other editor
---variables need an editor, else they are an error, as in task_line.
---@param root string project root
---@param label string
---@param answers table<string, string>? value of each input id
---@param editor vscode_variables.Editor? the window of the start, see variables.current_editor
---@return vscode_launch.TaskPlan? plan, string? err
function M.task_plan(root, label, answers, editor)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return nil, err
  end
  return tasks.task_plan(tasks_file, label, answers, editor)
end

---The ids of ${input:ID} in the task with label and in its dependsOn
---tasks, own task first, once each.
---@param root string project root
---@param label string
---@return string[]? ids, string? err
function M.task_input_ids(root, label)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return nil, err
  end
  return tasks.input_ids_of(tasks_file, label, {}, {})
end

---Asks the inputs of the task with label in tasks.json, and calls done
---with the values by id. A task with no input gets {} at once. Cancel, a
---wrong inputs list, an undefined id and a command input give done(nil,
---err). Nothing runs.
---@param root string project root
---@param label string
---@param done fun(answers: table<string, string>?, err: string?)
function M.ask_task_inputs(root, label, done)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return done(nil, err)
  end
  local ids = tasks.input_ids_of(tasks_file, label, {}, {})
  if #ids == 0 then
    return done({})
  end
  if not tasks_file.inputs then
    return done(nil, tasks_file.inputs_err)
  end
  variables.ask_inputs(tasks_file.inputs, ids, done)
end

---Problems of the tasks in the project's tasks.json, a task that cannot run
---here, an unset ${env:NAME}, and a ${input:ID} that is not defined in the
---inputs of the file or is a command input. They are sorted by the line of the task
---label, then by label, so tasks on one line come in label order. Hidden
---tasks count. A task that VS Code ignores does not. Nothing runs.
---@param root string project root
---@return vscode_launch.Diagnostic[]
function M.validate(root)
  return validation.tasks(root)
end

---Problems of the configurations and compounds of the project's
---launch.json, as a start of each finds them: a configuration that cannot
---run, an unusable input, a task that cannot start, a compound that names a
---missing member, and an unset ${env:NAME}. ${file} and the other editor
---variables are no problem. They are sorted by the line of the name, then
---by message. Nothing runs and nothing is asked.
---@param root string project root
---@param opts { has_adapter: fun(adapter_type: string): boolean }? has_adapter tells if nvim-dap has an adapter of that type. Without it, the adapter is not checked.
---@return vscode_launch.Diagnostic[]
function M.validate_launch(root, opts)
  return validation.launch(root, opts)
end

M.SEVERITY = validation.SEVERITY

return M

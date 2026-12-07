-- Checks tasks.json and launch.json before a run: each problem that stops a
-- start, with its line in the file. Nothing runs and nothing is asked.
local adapters = require('vscode_compat.adapters')
local java_adapter = require('vscode_compat.adapters.java')
local launch = require('vscode_compat.launch')
local loader = require('vscode_compat.loader')
local tasks = require('vscode_compat.tasks')
local variables = require('vscode_compat.variables')
local workspace = require('vscode_compat.workspace')

local M = {}

local VSCODE_DIR = workspace.VSCODE_DIR
local TASKS_FILE = workspace.TASKS_FILE
local LAUNCH_FILE = workspace.LAUNCH_FILE

---@enum vscode_launch.Severity
local SEVERITY = {
  -- The task does not run.
  ERROR = 'error',
  -- The task runs, maybe not as the author meant.
  WARNING = 'warning',
}

---@class vscode_launch.Diagnostic
---@field severity vscode_launch.Severity
---@field label string? nil for a problem of the whole file
---@field lnum integer? line of the task label in tasks.json
---@field message string
---@field file string absolute path of tasks.json or launch.json
---@field property string? the property with the problem, such as preLaunchTask. nil when the problem is of more than one property, or the check does not know it.

-- Keys that hold the label of a task. taskName is the key of the old format.
local LABEL_KEYS = { 'label', 'taskName' }

-- The line of each label in the file: the line where a label key has the
-- label as its value. A label in dependsOn does not count. A label that
-- the search does not find, such as one with a JSON escape in the file,
-- gets no line.
---@param root string
---@param labels string[]
---@return table<string, integer>
local function label_lines(root, labels)
  local lines = vim.fn.readfile(vim.fs.joinpath(root, VSCODE_DIR, TASKS_FILE))
  local found = {}
  for _, label in ipairs(labels) do
    local value = vim.pesc(vim.json.encode(label))
    for lnum, line in ipairs(lines) do
      for _, key in ipairs(LABEL_KEYS) do
        if not found[label] and line:find('"' .. key .. '"%s*:%s*' .. value) then
          found[label] = lnum
        end
      end
      if found[label] then
        break
      end
    end
  end
  return found
end

-- The window of the start gives ${file}, ${lineNumber} and ${columnNumber},
-- so they are no problem of the file. Any file, line and column make them
-- expand.
---@param root string
---@return vscode_variables.Editor
local function placeholder_editor(root)
  return { file = vim.fs.joinpath(root, VSCODE_DIR, LAUNCH_FILE), line = 1, column = 1 }
end

---Problems of the tasks in the project's tasks.json, a task that cannot run
---here, an unset ${env:NAME}, and a ${input:ID} that is not defined in the
---inputs of the file or is a command input. They are sorted by the line of the task
---label, then by label, so tasks on one line come in label order. Hidden
---tasks count. A task that VS Code ignores does not. Nothing runs.
---@param root string project root
---@return vscode_launch.Diagnostic[]
local function validate_tasks(root)
  local path = vim.fs.joinpath(root, VSCODE_DIR, TASKS_FILE)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return { { severity = SEVERITY.ERROR, message = err, file = path } }
  end

  local labels = {}
  for label, task in pairs(tasks_file.by_label) do
    if not task.ignored then
      table.insert(labels, label)
    end
  end
  local lines = label_lines(root, labels)
  table.sort(labels, function(left, right)
    local left_line, right_line = lines[left] or math.huge, lines[right] or math.huge
    if left_line ~= right_line then
      return left_line < right_line
    end
    return left < right
  end)

  local diagnostics = {}
  if tasks_file.inputs_err then
    table.insert(diagnostics, {
      severity = SEVERITY.ERROR,
      message = tasks_file.inputs_err,
      property = 'inputs',
    })
  end
  for _, label in ipairs(labels) do
    -- A task with an input that can be asked is checked as if it had its
    -- answer, so only the real problems of the task show.
    local placeholders = {}
    for _, id in ipairs(tasks.input_ids_of(tasks_file, label, {}, {})) do
      local reason = tasks_file.inputs and variables.input_unusable_reason(tasks_file.inputs, id)
      if reason then
        table.insert(diagnostics, {
          severity = SEVERITY.ERROR,
          label = label,
          lnum = lines[label],
          message = ('task %s: %s'):format(label, reason),
        })
      end
      placeholders[id] = id
    end
    local _, plan_err = tasks.task_plan(tasks_file, label, placeholders, placeholder_editor(root))
    if plan_err then
      table.insert(diagnostics, {
        severity = SEVERITY.ERROR,
        label = label,
        lnum = lines[label],
        message = plan_err,
      })
    end
    local unset = {}
    for _, text in ipairs(tasks.strings_in(tasks_file.by_label[label].command, {})) do
      for _, name in ipairs(variables.unset_env_names(text)) do
        if not vim.tbl_contains(unset, name) then
          table.insert(unset, name)
        end
      end
    end
    table.sort(unset)
    for _, name in ipairs(unset) do
      table.insert(diagnostics, {
        severity = SEVERITY.WARNING,
        label = label,
        lnum = lines[label],
        message = ('task %s: ${env:%s} is not set, so it is empty'):format(label, name),
      })
    end
    for _, matcher in ipairs(tasks_file.by_label[label].unused_matchers or {}) do
      table.insert(diagnostics, {
        severity = SEVERITY.WARNING,
        label = label,
        lnum = lines[label],
        property = 'problemMatcher',
        message = ('task %s: problemMatcher %s is not used here, so errors in the output do not go to the quickfix list'):format(
          label,
          matcher
        ),
      })
    end
  end
  for _, diagnostic in ipairs(diagnostics) do
    diagnostic.file = path
  end
  return diagnostics
end

-- The line of each name in launch.json: the first line where a name key has
-- the name as its value. A name that the search does not find, such as one
-- with a JSON escape in the file, gets no line.
---@param root string
---@param names string[]
---@return table<string, integer>
local function name_lines(root, names)
  local lines = vim.fn.readfile(vim.fs.joinpath(root, VSCODE_DIR, LAUNCH_FILE))
  local found = {}
  for _, name in ipairs(names) do
    local pattern = '"name"%s*:%s*' .. vim.pesc(vim.json.encode(name))
    for lnum, line in ipairs(lines) do
      if line:find(pattern) then
        found[name] = lnum
        break
      end
    end
  end
  return found
end

-- Why the task with label cannot start, as a run of it stops, or nil. An
-- input of the task is checked as if it had its answer. It gets no editor:
-- dap_bridge starts a preLaunchTask and a postDebugTask with none, so their
-- ${file} stops them.
---@param root string
---@param label string
---@return string? err
local function task_problem(root, label)
  local tasks_file, err = tasks.required_tasks(root)
  if not tasks_file then
    return err
  end
  local placeholders = {}
  for _, id in ipairs(tasks.input_ids_of(tasks_file, label, {}, {})) do
    local reason = tasks_file.inputs and variables.input_unusable_reason(tasks_file.inputs, id)
      or tasks_file.inputs_err
    if reason then
      return reason
    end
    placeholders[id] = id
  end
  local _, plan_err = tasks.task_plan(tasks_file, label, placeholders)
  return plan_err
end

-- Unset ${env:NAME} in the strings of the raw entry, sorted. launch.lua has
-- expanded them in its own entry, so the file gives the names.
---@param entry table
---@return string[]
local function unset_env_in(entry)
  local unset = {}
  for _, text in ipairs(tasks.strings_in(entry, {})) do
    for _, name in ipairs(variables.unset_env_names(text)) do
      if not vim.tbl_contains(unset, name) then
        table.insert(unset, name)
      end
    end
  end
  table.sort(unset)
  return unset
end

-- The entries of launch.json as they stand in the file, for the strings
-- that launch.lua expands.
---@param root string
---@return table<string, table> entry by name
local function raw_entries(root)
  local data = loader.read_json(root, LAUNCH_FILE) or {}
  local by_name = {}
  for _, entry in ipairs(vim.islist(data.configurations) and data.configurations or {}) do
    if type(entry) == 'table' and type(entry.name) == 'string' then
      by_name[entry.name] = entry
    end
  end
  return by_name
end

-- Registration is a fact of nvim-dap, so the caller of validate_launch
-- gives has_adapter and this file does not load nvim-dap.
local no_adapter_message = adapters.no_adapter_message

-- The adapter type that a serverReadyAction opens a browser with, or nil for
-- an action that opens none. The action is valid: check_server_ready passed.
---@param action table
---@return string?
local function browser_adapter_of(action)
  return launch.SERVER_READY.BROWSER_ADAPTER[action.action or launch.SERVER_READY.DEFAULT_ACTION]
end

-- A problem of one entry, before it becomes a diagnostic.
---@class vscode_validation.Problem
---@field message string
---@field property string?

-- The problems of one entry of configurations: its own error, its inputs,
-- the adapter, serverReadyAction and its tasks, as a start checks them.
---@param root string
---@param entry vscode_launch.LaunchConfig the entry that the answers made
---@param ids string[] ids of the entry when the first read had no answers
---@param definitions table<string, vscode_inputs.Definition>?
---@param has_adapter? fun(adapter_type: string): boolean
---@return vscode_validation.Problem[] errors
local function configuration_errors(root, entry, ids, definitions, has_adapter)
  local errors = {}
  for _, id in ipairs(ids) do
    local reason = definitions and variables.input_unusable_reason(definitions, id)
    if reason then
      table.insert(errors, { message = ('launch %s: %s'):format(entry.name, reason) })
    end
  end
  if entry.err then
    table.insert(errors, { message = entry.err, property = entry.err_property })
    return errors
  end

  local config, adapter_err, adapter_property = adapters.resolve(root, entry.config)
  if not config then
    table.insert(errors, { message = adapter_err, property = adapter_property })
  else
    if has_adapter and not has_adapter(config.type) then
      table.insert(errors, {
        message = ('launch %s: %s'):format(entry.name, no_adapter_message(config.type)),
        property = 'type',
      })
    end
    if config.serverReadyAction ~= nil then
      local action_err = launch.check_server_ready(config.serverReadyAction)
      if action_err then
        table.insert(errors, {
          message = ('launch %s: serverReadyAction: %s'):format(entry.name, action_err),
          property = 'serverReadyAction',
        })
      else
        local browser_type = browser_adapter_of(config.serverReadyAction)
        if has_adapter and browser_type and not has_adapter(browser_type) then
          table.insert(errors, {
            message = ('launch %s: serverReadyAction: %s'):format(
              entry.name,
              no_adapter_message(browser_type)
            ),
            property = 'serverReadyAction',
          })
        end
      end
    end
  end
  for _, task in ipairs({
    { key = 'preLaunchTask', label = entry.pre_launch_task },
    { key = 'postDebugTask', label = entry.post_debug_task },
  }) do
    local task_err = task.label and task_problem(root, task.label)
    if task_err then
      table.insert(errors, {
        message = ('launch %s: %s %s: %s'):format(entry.name, task.key, task.label, task_err),
        property = task.key,
      })
    end
  end
  return errors
end

-- The problems of one compound, as a start of it finds them.
---@param root string
---@param compound table
---@param names table<string, true> names of the configurations
---@return vscode_validation.Problem[] errors
local function compound_errors(root, compound, names)
  local prefix = 'compound ' .. compound.name
  local errors = {}
  local members = compound.configurations
  local members_property = 'configurations'
  if not vim.islist(members) or #members == 0 then
    table.insert(errors, {
      message = ('%s: %s'):format(prefix, launch.COMPOUND_NO_CONFIGURATIONS),
      property = members_property,
    })
  else
    for _, member in ipairs(members) do
      if type(member) ~= 'string' then
        table.insert(errors, {
          message = ('%s: %s names a folder of a multi-root workspace, which does not run here'):format(
            prefix,
            vim.json.encode(member)
          ),
          property = members_property,
        })
      elseif member == compound.name or not names[member] then
        table.insert(errors, {
          message = ('%s: %s'):format(prefix, launch.COMPOUND_NOT_FOUND:format(member)),
          property = members_property,
        })
      end
    end
  end
  if type(compound.preLaunchTask) == 'string' then
    local task_err = task_problem(root, compound.preLaunchTask)
    if task_err then
      table.insert(errors, {
        message = ('%s: preLaunchTask %s: %s'):format(prefix, compound.preLaunchTask, task_err),
        property = 'preLaunchTask',
      })
    end
  end
  return errors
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
local function validate_launch(root, opts)
  local path = vim.fs.joinpath(root, VSCODE_DIR, LAUNCH_FILE)
  local editor = placeholder_editor(root)
  local launch_file, err = launch.read(root, editor)
  if not launch_file then
    return {
      {
        severity = SEVERITY.ERROR,
        message = err or ('no %s/%s in %s'):format(VSCODE_DIR, LAUNCH_FILE, root),
        file = path,
      },
    }
  end

  -- An entry with ${input:ID} has no config until it gets answers. Each id
  -- gets itself as its answer, so only the real problems of the entry show.
  local ids_of = {}
  local placeholders = {}
  for _, entry in ipairs(launch_file.configurations) do
    if entry.input_ids then
      ids_of[entry.name] = entry.input_ids
      for _, id in ipairs(entry.input_ids) do
        placeholders[id] = id
      end
    end
  end
  local answered = launch_file
  if next(placeholders) then
    answered = launch.read(root, editor, placeholders) or launch_file
  end

  local entries = {}
  local names = {}
  local diagnostics = {}
  local function add(name, severity, message, property)
    table.insert(diagnostics, {
      severity = severity,
      label = name,
      message = message,
      file = path,
      property = property,
    })
  end
  if launch_file.inputs_err then
    table.insert(diagnostics, {
      severity = SEVERITY.ERROR,
      message = launch_file.inputs_err,
      file = path,
      property = 'inputs',
    })
  end

  local raw = raw_entries(root)
  for index, first in ipairs(launch_file.configurations) do
    local entry = ids_of[first.name] and answered.configurations[index] or first
    entries[#entries + 1] = entry.name
    names[entry.name] = true
    for _, problem in
      ipairs(
        configuration_errors(
          root,
          entry,
          ids_of[first.name] or {},
          launch_file.inputs,
          opts and opts.has_adapter
        )
      )
    do
      add(entry.name, SEVERITY.ERROR, problem.message, problem.property)
    end
    if entry.config and entry.config.type == 'java' then
      for _, file in ipairs(java_adapter.missing_env_files(entry.config)) do
        add(
          entry.name,
          SEVERITY.WARNING,
          ('launch %s: envFile %s does not exist, so it is skipped'):format(entry.name, file),
          'envFile'
        )
      end
    end
    for _, name in ipairs(unset_env_in(raw[entry.name] or {})) do
      add(
        entry.name,
        SEVERITY.WARNING,
        ('launch %s: ${env:%s} is not set, so it is empty'):format(entry.name, name)
      )
    end
  end
  for _, compound in ipairs(launch_file.compounds) do
    if type(compound) == 'table' and type(compound.name) == 'string' then
      entries[#entries + 1] = compound.name
      for _, problem in ipairs(compound_errors(root, compound, names)) do
        add(compound.name, SEVERITY.ERROR, problem.message, problem.property)
      end
    end
  end

  local lines = name_lines(root, entries)
  for _, diagnostic in ipairs(diagnostics) do
    diagnostic.lnum = lines[diagnostic.label]
  end
  table.sort(diagnostics, function(left, right)
    local left_line, right_line = left.lnum or math.huge, right.lnum or math.huge
    if left_line ~= right_line then
      return left_line < right_line
    end
    return left.message < right.message
  end)
  return diagnostics
end

M.SEVERITY = SEVERITY
M.tasks = validate_tasks
M.launch = validate_launch

return M

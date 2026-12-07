-- Runs the tasks of .vscode/tasks.json in overseer.nvim. vscode_compat
-- resolves a task and all its dependsOn before anything starts, so a task
-- that vtask would not run does not start here either. The file is read
-- again at each run, so an edit or a removed trust counts at once.
local variables = require('vscode_compat.variables')
local vscode = require('vscode_compat')

local M = {}

local PROVIDER_NAME = 'vscode tasks.json'
local NOTIFY_TITLE = 'tasks.json'

-- The picker column of a task that only runs its dependsOn.
local COMPOUND_COLUMN = 'compound'
-- The spaces between the longest label and the column.
local COLUMN_GAP = 2

-- Runs its sections one after the other and the tasks of a section at the
-- same time. It fails when a section fails. The dependencies component of
-- Overseer leaves the task PENDING when a dependency fails.
local ORCHESTRATOR = 'orchestrator'

-- No on_complete_dispose: the orchestrator reads a disposed subtask as a
-- failed one, so a long task would fail after its dependency is disposed.
local SUBTASK_COMPONENTS = { 'on_exit_set_status' }

---@type { root: string, label: string }?
local last_run = nil

-- The fields of an Overseer task that the code reads. Overseer has no type
-- files in the lua library path.
---@class vscode_overseer.Task
---@field name string
---@field status string
---@field is_complete fun(self: vscode_overseer.Task): boolean
---@field start fun(self: vscode_overseer.Task)
---@field stop fun(self: vscode_overseer.Task)
---@field subscribe fun(self: vscode_overseer.Task, event: string, callback: fun(task: vscode_overseer.Task, payload: any): boolean?)

-- The fields of a task definition that the code builds.
---@class vscode_overseer.TaskDefinition
---@field name string
---@field cmd string[]?
---@field cwd string?
---@field env table<string, string>?
---@field strategy table?
---@field components table?

-- The provider that :OverseerRun asks for templates.
---@class vscode_overseer.TemplateProvider
---@field name string
---@field generator fun(opts: { dir: string }): string|table[]|nil

---@param label string
---@param command vscode_launch.ResolvedCommand
---@param components table? nil for the components of a task that the user starts
---@return vscode_overseer.TaskDefinition
local function command_definition(label, command, components)
  return {
    name = label,
    cmd = command.argv,
    cwd = command.cwd,
    env = command.env,
    components = components,
  }
end

-- A task with dependsOn becomes an orchestrator: a section for each
-- dependency in a sequence, one section for all of them in parallel, then
-- a section for the task's own command. When a task is shared, the plan has
-- layers: a section for each layer, so the shared task runs once. A layer
-- waits for the whole layer before it.
---@param plan vscode_launch.TaskPlan
---@param components table?
---@return vscode_overseer.TaskDefinition
local function definition(plan, components)
  if #plan.dependencies == 0 then
    return command_definition(
      plan.label,
      plan.command --[[@as vscode_launch.ResolvedCommand]],
      components
    )
  end
  local sections
  if plan.layers then
    sections = vim.tbl_map(function(layer)
      return vim.tbl_map(function(node)
        return command_definition(node.label, node.command, SUBTASK_COMPONENTS)
      end, layer)
    end, plan.layers)
  else
    local dependencies = vim.tbl_map(function(dependency)
      return definition(dependency, SUBTASK_COMPONENTS)
    end, plan.dependencies)
    sections = plan.sequence and dependencies or { dependencies }
  end
  if plan.command then
    table.insert(sections, command_definition(plan.label, plan.command, SUBTASK_COMPONENTS))
  end
  return {
    name = plan.label,
    strategy = { ORCHESTRATOR, tasks = sections },
    components = components,
  }
end

---@param root string
---@param label string
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return vscode_overseer.TaskDefinition? task_definition, string? err
local function task_definition(root, label, answers, editor)
  local plan, err = vscode.task_plan(root, label, answers, editor)
  if not plan then
    return nil, err
  end
  last_run = { root = root, label = label }
  return definition(plan)
end

---@param err string
local function notify_failure(err)
  vim.notify(err, vim.log.levels.ERROR, { title = NOTIFY_TITLE })
end

-- The folder of the file in the window, else the cwd, as Overseer searches.
---@return string
local function search_dir()
  local name = vim.api.nvim_buf_get_name(0)
  if vim.bo.buftype == '' and name ~= '' then
    return vim.fn.fnamemodify(name, ':p:h')
  end
  return vim.fn.getcwd()
end

---Starts the task with label of the project at root. Nothing starts when
---the task or one of its dependsOn cannot run. A task with ${input:ID} needs
---the values in answers, or it cannot run: start asks for them. A task with
---${file} or another editor variable needs the editor, or it cannot run:
---start takes it from the window.
---@param root string
---@param label string
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return vscode_overseer.Task? task, string? err
function M.run(root, label, answers, editor)
  local defn, err = task_definition(root, label, answers, editor)
  if not defn then
    return nil, err
  end
  -- Overseer loads here, not with this module. With lazy.nvim, its load
  -- runs the config that loads this module, so a load at the top fails
  -- when a picker loads this module first.
  local task = require('overseer').new_task(defn)
  task:start()
  return task
end

---Asks the inputs of the task, then starts it as run does. The prompts are
---async, so done can run later. A cancel gives done(nil, variables.INPUT_CANCELLED),
---and no task starts. ${file} and the other editor variables come from
---editor, else from the current window at the call: a prompt can move the
---focus, so the window is taken before the prompts.
---@param root string
---@param label string
---@param done fun(task: vscode_overseer.Task?, err: string?)
---@param editor vscode_variables.Editor? default the window at the call; pick passes the window it had before its picker
function M.start(root, label, done, editor)
  editor = editor or variables.current_editor()
  vscode.ask_task_inputs(root, label, function(answers, err)
    if not answers then
      return done(nil, err)
    end
    done(M.run(root, label, answers, editor))
  end)
end

-- Tells the user why a task did not start. A cancel is the choice of the
-- user, so it stays quiet.
---@param err string?
local function notify_start_failure(err)
  if err and err ~= variables.INPUT_CANCELLED then
    notify_failure(err)
  end
end

---Starts the last task again, read from its file again, and asks its
---inputs again. ${file} comes from the current window, as VS Code uses the
---editor of each run. With no done, a failure goes to vim.notify. The return
---values are set only when no prompt was needed, as the task starts at once.
---@param done fun(task: vscode_overseer.Task?, err: string?)?
---@return vscode_overseer.Task? task, string? err
function M.run_last(done)
  if not last_run then
    local err = 'no task of tasks.json ran yet'
    if done then
      done(nil, err)
    end
    return nil, err
  end
  local started, failure
  M.start(last_run.root, last_run.label, function(task, err)
    started, failure = task, err
    if done then
      done(task, err)
    elseif not task then
      notify_start_failure(err)
    end
  end)
  return started, failure
end

---Asks for a task of the nearest tasks.json and starts it.
function M.pick()
  -- The picker window takes the focus, so the window of ${file} is taken
  -- first.
  local editor = variables.current_editor()
  local dir = search_dir()
  local root = vscode.find_root(dir)
  if not root then
    notify_failure('no .vscode/tasks.json in ' .. dir .. ' or above')
    return
  end
  local programs, err = vscode.task_programs(root)
  if not programs then
    notify_failure(err --[[@as string]])
    return
  end
  local labels = {}
  local column_by_label = {}
  local label_width = 0
  for _, entry in ipairs(programs) do
    table.insert(labels, entry.label)
    column_by_label[entry.label] = entry.program or entry.has_dependencies and COMPOUND_COLUMN
    label_width = math.max(label_width, vim.fn.strdisplaywidth(entry.label))
  end
  -- The items stay labels, so a picker that ignores format_item still
  -- works and the choice is a label.
  local function format_item(label)
    local column = column_by_label[label]
    if not column then
      return label
    end
    local padding = label_width - vim.fn.strdisplaywidth(label) + COLUMN_GAP
    return label .. string.rep(' ', padding) .. column
  end
  vim.ui.select(labels, { prompt = 'Task', format_item = format_item }, function(label)
    if not label then
      return
    end
    M.start(root, label, function(_, start_err)
      notify_start_failure(start_err)
    end, editor)
  end)
end

---Starts the last task again, or tells why it cannot.
function M.rerun()
  M.run_last(function(_, err)
    notify_start_failure(err)
  end)
end

-- The tasks of the nearest tasks.json in :OverseerRun. A task that cannot
-- run raises its reason in the builder, and Overseer makes no task. The
-- builder of Overseer is sync, so a task with ${input:ID} is not supported
-- here: use <leader>rr. ${file} comes from the window when Overseer lists
-- the templates. The builder runs after the picker of :OverseerRun, which
-- takes the focus, so the window is taken in the generator. The provider has
-- no cache_key, so Overseer calls the generator at each list.
---@type vscode_overseer.TemplateProvider
M.provider = {
  name = PROVIDER_NAME,
  generator = function(opts)
    local root = vscode.find_root(opts.dir)
    if not root then
      return 'no .vscode/tasks.json in ' .. opts.dir .. ' or above'
    end
    local labels, err = vscode.task_labels(root)
    if not labels then
      return err
    end
    local editor = variables.current_editor()
    return vim.tbl_map(function(label)
      return {
        name = label,
        builder = function()
          local defn, build_err = task_definition(root, label, nil, editor)
          if not defn then
            error(build_err, 0)
          end
          return defn
        end,
      }
    end, labels)
  end,
}

---Adds the tasks of tasks.json to :OverseerRun. Call it after
---overseer.setup and before the first template list: Overseer keeps the
---provider list until the runtimepath changes.
---@param overseer_module table the overseer module
function M.setup(overseer_module)
  overseer_module.register_template(M.provider)
end

return M

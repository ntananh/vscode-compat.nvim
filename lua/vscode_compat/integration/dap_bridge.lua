-- Coordination for a debug session: the preLaunchTask run and wait, and
-- the postDebugTask. This module is temporary: it goes when native Overseer
-- DAP support is good enough. Nothing else may need it.
--
-- This module does not load nvim-dap.
--
-- The tested setup has Overseer's own DAP hook off (dap = false in the
-- Overseer opts): it can wait forever on a failed task. A preLaunchTask that fails, is
-- cancelled or takes too long ends the wait with an error message.
local vscode = require('vscode_compat')
local wait_for = require('vscode_compat.integration.wait').wait_for

local M = {}

local NOTIFY_TITLE = 'launch.json'

-- A build can take long, but a hung task must not keep the session
-- waiting. VS Code waits with no limit.
local PRE_LAUNCH_TIMEOUT_MS = 10 * 60 * 1000

-- The wait result of a background task that showed it is ready. It keeps
-- running during the debug session, as in VS Code.
local READY = 'READY'

-- The listener key in nvim-dap, and the on_close key of a session.
M.LISTENER_KEY = 'vscode_compat.dap_bridge'

---@param message string
local function notify_failure(message)
  vim.notify(message, vim.log.levels.ERROR, { title = NOTIFY_TITLE })
end

-- The regexes that tell when a background task is ready, from the
-- endsPattern of its problemMatcher. nil for a task that ends.
---@param plan vscode_launch.TaskPlan
---@return vim.regex[]? regexes, string? err
local function ready_regexes(plan)
  if not plan.background_ends then
    return nil
  end
  if #plan.background_ends == 0 then
    -- VS Code also cannot track such a task, and asks before it debugs.
    return nil,
      'a background task needs background.endsPattern in its problemMatcher, to tell when it is ready'
  end
  if #plan.dependencies > 0 then
    -- Its output is in a subtask of the orchestrator, which this module
    -- does not watch.
    return nil, 'a background task with dependsOn cannot be a preLaunchTask here'
  end
  local regexes = {}
  for _, pattern in ipairs(plan.background_ends) do
    local translated, err = require('vscode_compat.regex').to_vim(pattern)
    if not translated then
      return nil, ('endsPattern %s: %s'):format(pattern, err)
    end
    table.insert(regexes, vim.regex(translated))
  end
  return regexes
end

-- The callers that wait for a preLaunchTask that runs, by root and label.
---@type table<string, fun(err: string?)[]>
local pre_launch_waiters = {}

-- The background preLaunchTasks that are ready and still run, by root and
-- label. A start that needs one uses it and does not run a second copy,
-- as VS Code does not start a task that is active. A task leaves when it
-- ends.
local ready_tasks = {}

-- Starts the task and waits for it in the coroutine of the caller: until
-- it ends, or for a background task until a line shows that it is ready.
-- Gives an error message when the task does not succeed in time.
---@param root string
---@param label string
---@return string? err
---@return table? task the background task, when it is ready and still runs
local function start_pre_launch_task(root, label)
  -- The inputs of tasks.json, not of launch.json: the task is a task. They
  -- are asked before the plan, as the plan needs the answers.
  local answers, answers_err = wait_for(function(on_done)
    vscode.ask_task_inputs(root, label, on_done)
  end)
  if not answers then
    return ('preLaunchTask %s: %s'):format(label, answers_err)
  end

  local plan, plan_err = vscode.task_plan(root, label, answers)
  if not plan then
    return ('preLaunchTask %s: %s'):format(label, plan_err)
  end
  local regexes, regex_err = ready_regexes(plan)
  if regex_err then
    return ('preLaunchTask %s: %s'):format(label, regex_err)
  end

  local task, err = require('vscode_compat.integration.overseer').run(root, label, answers)
  if not task then
    return ('preLaunchTask %s: %s'):format(label, err)
  end

  local co = coroutine.running()
  local timer = assert(vim.uv.new_timer())
  local resumed = false
  -- Resumes the coroutine once, from the task end or from the timer.
  local function resume(status)
    if resumed then
      return
    end
    resumed = true
    timer:stop()
    timer:close()
    vim.schedule(function()
      coroutine.resume(co, status)
    end)
  end
  task:subscribe('on_complete', function(_, status)
    resume(status)
    return true
  end)
  if regexes then
    task:subscribe('on_output_lines', function(_, lines)
      for _, line in ipairs(lines) do
        for _, regex in ipairs(regexes) do
          if regex:match_str(line) then
            resume(READY)
            return true
          end
        end
      end
      return resumed
    end)
  end
  timer:start(PRE_LAUNCH_TIMEOUT_MS, 0, function()
    resume(nil)
  end)
  -- The task can end before the subscription, for a failed start.
  if task:is_complete() then
    resume(task.status)
  end

  local status = coroutine.yield()
  if status == nil then
    task:stop()
    return ('preLaunchTask %s did not end in %d s'):format(label, PRE_LAUNCH_TIMEOUT_MS / 1000)
  end
  if status ~= 'SUCCESS' and status ~= READY then
    return ('preLaunchTask %s ended with %s'):format(label, status)
  end
  -- Overseer gives the last output lines before on_complete, so a ready
  -- line came first when there was one. A background task that ends with
  -- no ready line did not start what the session needs. VS Code starts the
  -- session in this case, because the end makes the task inactive.
  if regexes and status ~= READY then
    return ('preLaunchTask %s ended before its endsPattern matched'):format(label)
  end
  if status == READY and not task:is_complete() then
    return nil, task
  end
  return nil
end

---As start_pre_launch_task. A caller that asks for a task that runs for
---another caller waits for that run and gets its result, as VS Code does
---not start a task that runs. The members of a compound start at the same
---time and often have the same preLaunchTask. Runs in a coroutine.
---@param root string
---@param label string
---@return string? err
function M.run_pre_launch(root, label)
  local key = root .. '\0' .. label
  local ready_task = ready_tasks[key]
  if ready_task and not ready_task:is_complete() then
    return nil
  end
  ready_tasks[key] = nil

  local waiters = pre_launch_waiters[key]
  if waiters then
    return wait_for(function(on_done)
      table.insert(waiters, on_done)
    end)
  end

  pre_launch_waiters[key] = {}
  -- A Lua error must not leave the other callers to wait for ever.
  local ok, result, task = pcall(start_pre_launch_task, root, label)
  local err = result
  if not ok then
    err = ('preLaunchTask %s failed: %s'):format(label, result)
  elseif task then
    ready_tasks[key] = task
    task:subscribe('on_complete', function()
      if ready_tasks[key] == task then
        ready_tasks[key] = nil
      end
      return true
    end)
  end
  waiters = pre_launch_waiters[key]
  pre_launch_waiters[key] = nil
  for _, on_done in ipairs(waiters) do
    on_done(err)
  end
  return err
end

---Runs the postDebugTask when the session closes. The caller calls it once
---for each session.
---@param session vscode_dap.Session
---@param root string
---@param label string
function M.attach_post_debug(session, root, label)
  session.on_close[M.LISTENER_KEY] = function()
    vim.schedule(function()
      -- As VS Code, it asks the inputs of the task. A cancel is the
      -- choice of the user, so it stays quiet. The session closes with any
      -- window in focus, so the task gets no editor and its ${file} stops
      -- it, as :VscodeValidate reports. overseer.start would take the
      -- window.
      vscode.ask_task_inputs(root, label, function(answers, err)
        if answers then
          local _, run_err = require('vscode_compat.integration.overseer').run(root, label, answers)
          err = run_err
        end
        if err and err ~= require('vscode_compat.variables').INPUT_CANCELLED then
          notify_failure(('postDebugTask %s: %s'):format(label, err))
        end
      end)
    end)
  end
end

return M

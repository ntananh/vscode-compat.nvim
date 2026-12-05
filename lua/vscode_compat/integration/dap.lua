-- Starts the debug configs of .vscode/launch.json in nvim-dap, with their
-- preLaunchTask and postDebugTask run in overseer.nvim.
--
-- nvim-dap calls a config with a __call metatable inside a coroutine before
-- it starts the adapter. The call reads launch.json again, so an edit
-- counts at once. It resolves the config, runs the preLaunchTask and waits
-- for it. A config that cannot run, and a preLaunchTask that fails, is
-- cancelled or takes too long, stops the debug session before the adapter
-- starts. Overseer's own DAP hook must be off (dap = false in the Overseer
-- opts): it can wait forever on a failed task.
-- Required at use: the nvim-dap config of the user calls M.setup.
-- The serverReadyAction watcher is in server_ready.lua, which does not
-- load nvim-dap. This module gives it what needs nvim-dap. The task run is
-- in dap_bridge.lua, which is temporary: it is required only where a
-- preLaunchTask or a postDebugTask is used.
local vscode = require('vscode_compat')

local M = {}

local LAUNCH_FILE = 'launch.json'
local NOTIFY_TITLE = LAUNCH_FILE

-- The provider of nvim-dap that reads launch.json with no trust check and
-- with the rules of nvim-dap. This module replaces it.
local NVIM_DAP_PROVIDER = 'dap.launch.json'
local PROVIDER = 'vscode.launch.json'

-- nvim-dap stops the run when a top level field of the config is
-- dap.ABORT.
local ABORT_FIELD = 'vscode_launch_abort'
M.ABORT_FIELD = ABORT_FIELD
local INVOCATION_FIELD = '__vscode_invocation'

-- The key of the compound that started a session, set on each member config.
-- The value is a plain string for the same reason as INVOCATION_FIELD: it
-- survives the copies and the restarts of nvim-dap.
local COMPOUND_FIELD = '__vscode_compound'

-- The listener key in nvim-dap, and the on_close key of a session. It is
-- the same string as LISTENER_KEY in dap_bridge.lua: the bridge is not
-- loaded here, so a config with no task does not need it.
local LISTENER_KEY = 'vscode_compat.dap_bridge'

-- The listener key that overseer.nvim uses for its own preLaunchTask and
-- postDebugTask hook (setup dap = true).
local NATIVE_HOOK_KEY = 'overseer'
local NATIVE_HOOK_CONFLICT = 'The native Overseer DAP hooks are on and run each preLaunchTask '
  .. 'and postDebugTask a second time. Set dap = false in the Overseer setup opts.'
local BRIDGE_NOT_ENABLED = 'The bridge was not enabled at setup because the native Overseer '
  .. 'DAP hook was on. Set dap = false in the Overseer setup opts and restart nvim.'
local NATIVE_HOOK_TOOK_OVER = 'The native Overseer DAP hook took over the postDebugTask of '
  .. 'this session after it was prepared, so the bridge does not run it. The preLaunchTask '
  .. 'may have run twice. Set dap = false in the Overseer setup opts.'

-- The on_close key of a member of a compound with stopAll.
local STOP_ALL_KEY = LISTENER_KEY .. '.stop_all'

-- The key of the listener and of on_close that stop the session which a
-- serverReadyAction started. The session id makes it unique.
local CHILD_KEY = 'vscode_compat.server_ready.child.'

-- The members of a compound that run, for stopAll. A member that stops
-- stops the others once, as DebugCompoundRoot of VS Code does.
-- The fields of a nvim-dap session that this file reads. nvim-dap has no
-- type files in the lua library path.
---@class vscode_dap.Session
---@field id integer
---@field closed boolean?
---@field capabilities table?
---@field config table
---@field on_close table<string, fun()>
---@field request fun(self: vscode_dap.Session, command: string, arguments: any, callback: fun(err: table?, result: any)?)
---@field disconnect fun(self: vscode_dap.Session, args: table?)

---@class vscode_launch.CompoundGroup
---@field name string the compound
---@field stop_all boolean
---@field sessions table<integer, vscode_dap.Session>
---@field stopped boolean
---@field key string the key of the compound in starting_compounds
---@field starting integer the members that did not settle yet

-- What a config that passed its preLaunchTask adds to its session, until
-- the session sends launch or attach. One record for each prepare, found by
-- the number that prepare puts in the config under INVOCATION_FIELD. The
-- name is no link: after an adapter that fails to start, a later session of
-- the same name that no prepare started would take the record.
---
-- nvim-dap sends the whole config to the adapter as the arguments of the
-- launch or attach request, so the field reaches the adapter. It is a plain
-- number: an adapter ignores a field it does not know, as it does for the
-- __restart field of nvim-dap, and the number survives the copies that
-- nvim-dap makes of the config (a function or a table would not).
---@class vscode_launch.PendingSession
---@field created_ns integer
---@field root string
---@field editor vscode_variables.Editor
---@field post_debug_task string?
---@field server_ready table? the serverReadyAction field
---@field group vscode_launch.CompoundGroup?
---@field settle fun()? ends the start of a member of a compound

---@type table<integer, vscode_launch.PendingSession>
local pending_sessions = {}
local last_invocation = 0

-- nvim-dap tells no one when the adapter fails to start, so the record of
-- such a start stays. It cannot reach a wrong session, and the next prepare
-- drops it after this time.
local PENDING_MAX_AGE_NS = 10 * 60 * 1e9

-- The clock is a seam so that a spec can move time without a wait of
-- PENDING_MAX_AGE_NS.
local now_ns = vim.uv.hrtime

---Sets the clock that ages the pending records. Only for specs.
---@param clock fun(): integer
function M.set_clock_for_test(clock)
  now_ns = clock
end

-- nvim-dap tells no one when the adapter of a member fails to start. After
-- this time a member that did not send launch or attach counts as failed, so
-- the compound can start again.
local MEMBER_START_TIMEOUT_MS = 60 * 1000
local member_start_timeout_ms = MEMBER_START_TIMEOUT_MS

---Sets the time that a member has to start. Only for specs. No value sets the
---default.
---@param timeout_ms integer?
function M.set_member_start_timeout_for_test(timeout_ms)
  member_start_timeout_ms = timeout_ms or MEMBER_START_TIMEOUT_MS
end

local function drop_stale_pending()
  local now = now_ns()
  for invocation, pending in pairs(pending_sessions) do
    if now - pending.created_ns > PENDING_MAX_AGE_NS then
      pending_sessions[invocation] = nil
    end
  end
end

---@param message string
local function notify_failure(message)
  vim.notify(message, vim.log.levels.ERROR, { title = NOTIFY_TITLE })
end

---@param message string
---@return table config that nvim-dap does not run
local function aborted(message)
  notify_failure(message)
  return { [ABORT_FIELD] = require('dap').ABORT }
end

-- The one place of the rule: the bridge and the native hook of Overseer must
-- not both run the tasks. Overseer can turn its hook on after setup runs, so
-- the callers ask again at each use.
---@return boolean
local function native_hook_active()
  local listeners = require('dap').listeners
  return listeners.on_config[NATIVE_HOOK_KEY] ~= nil
    or listeners.after.event_terminated[NATIVE_HOOK_KEY] ~= nil
end

-- Set by M.setup. The listeners give the bridge its postDebugTask, so a
-- bridge without them must not run a task: the preLaunchTask would run and
-- the postDebugTask would be lost with no message.
local bridge_enabled = false

-- Why the bridge must not run a task now, or nil when it can.
---@return string?
local function task_refusal()
  if native_hook_active() then
    return NATIVE_HOOK_CONFLICT
  end
  if not bridge_enabled then
    return BRIDGE_NOT_ENABLED
  end
  return nil
end

-- The file and the line of the window that shows bufnr, for ${file} and
-- ${lineNumber}. A buffer that is not a file gives no file.
---@param bufnr integer
---@return vscode_variables.Editor
local function editor_of(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if vim.bo[bufnr].buftype ~= '' or name == '' then
    return {}
  end
  local editor = { file = vim.fn.fnamemodify(name, ':p') }
  if vim.api.nvim_get_current_buf() == bufnr then
    editor.line = vim.api.nvim_win_get_cursor(0)[1]
  end
  return editor
end

-- The folder to search from: the file of the buffer, else the cwd.
---@param editor vscode_variables.Editor
---@return string
local function search_dir(editor)
  return editor.file and vim.fs.dirname(editor.file) or vim.fn.getcwd()
end

---@param launch_file vscode_launch.LaunchFile
---@param name string
---@return vscode_launch.LaunchConfig?
local function find_entry(launch_file, name)
  for _, configuration in ipairs(launch_file.configurations) do
    if configuration.name == name then
      return configuration
    end
  end
  return nil
end

-- The values of the inputs of launch.json for ids, asked in the coroutine
-- of nvim-dap.
---@param launch_file vscode_launch.LaunchFile
---@param ids string[]
---@return table<string, string>? answers, string? err
local function ask_launch_inputs(launch_file, ids)
  if not launch_file.inputs then
    return nil, launch_file.inputs_err
  end
  return require('vscode_compat.integration.wait').wait_for(function(on_done)
    require('vscode_compat.variables').ask_inputs(launch_file.inputs, ids, on_done)
  end)
end

-- The error of a config whose nvim-dap adapter is not registered, or nil.
-- It is checked before a preLaunchTask: a Java build must not run when
-- jdtls has not registered the java adapter yet.
---@param name string
---@param dap_config table the config that adapters.resolve gave
---@return string? err
local function missing_adapter_error(name, dap_config)
  if M.has_adapter(dap_config.type) then
    return nil
  end
  return ('launch %s: %s'):format(
    name,
    require('vscode_compat.adapters').no_adapter_message(dap_config.type)
  )
end

-- The nvim-dap config of the launch config with name, from the file as it
-- is now. Runs in the coroutine of nvim-dap.
---@param root string
---@param name string
---@param editor vscode_variables.Editor
---@param group vscode_launch.CompoundGroup? the compound that starts it
---@return table config
local function prepare(root, name, editor, group)
  local launch = require('vscode_compat.launch')
  local launch_file, err = launch.read(root, editor)
  if not launch_file then
    return aborted(err or ('no .vscode/%s in %s'):format(LAUNCH_FILE, root))
  end
  local entry = find_entry(launch_file, name)
  if not entry then
    return aborted(('launch %s is not in %s any more'):format(name, LAUNCH_FILE))
  end

  if entry.input_ids then
    local answers, answers_err = ask_launch_inputs(launch_file, entry.input_ids)
    if not answers then
      return aborted(('launch %s: %s'):format(name, answers_err))
    end
    -- The file can change while the prompts are open, so read it again
    -- with the answers and look for the entry again.
    launch_file, err = launch.read(root, editor, answers)
    if not launch_file then
      return aborted(err or ('no .vscode/%s in %s'):format(LAUNCH_FILE, root))
    end
    entry = find_entry(launch_file, name)
    if not entry then
      return aborted(('launch %s is not in %s any more'):format(name, LAUNCH_FILE))
    end
  end
  if entry.err then
    return aborted(entry.err)
  end

  -- Resolve before the task runs: a config that cannot run must not cost
  -- a build first.
  local config, adapter_err = require('vscode_compat.adapters').resolve(root, entry.config)
  if not config then
    return aborted(adapter_err --[[@as string]])
  end
  local missing_err = missing_adapter_error(name, config)
  if missing_err then
    return aborted(missing_err)
  end
  -- The action is for the serverReadyAction watcher, not for the adapter.
  local server_ready = config.serverReadyAction
  config.serverReadyAction = nil
  if server_ready ~= nil then
    local action_err = require('vscode_compat.launch').check_server_ready(server_ready)
    if action_err then
      return aborted(('launch %s: serverReadyAction: %s'):format(name, action_err))
    end
  end

  -- A config with no task needs no bridge, so only a task config is
  -- refused. Refusing before the task runs prevents a second run.
  local refusal = (entry.pre_launch_task or entry.post_debug_task) and task_refusal()
  if refusal then
    return aborted(('launch %s: %s'):format(name, refusal))
  end
  if entry.pre_launch_task then
    local task_err =
      require('vscode_compat.integration.dap_bridge').run_pre_launch(root, entry.pre_launch_task)
    if task_err then
      return aborted(('launch %s: %s'):format(name, task_err))
    end
  end

  drop_stale_pending()
  last_invocation = last_invocation + 1
  config[INVOCATION_FIELD] = last_invocation
  pending_sessions[last_invocation] = {
    created_ns = now_ns(),
    root = root,
    editor = editor,
    post_debug_task = entry.post_debug_task,
    server_ready = server_ready,
    group = group,
  }
  return config
end

---@type fun(root: string, name: string, editor: vscode_variables.Editor): table
local prepare_compound

-- The compounds that start and have a member that did not settle. A compound
-- that runs is found in the sessions of nvim-dap, not here.
---@type table<string, vscode_launch.CompoundGroup>
local starting_compounds = {}

---@param root string
---@param name string
---@return string
local function compound_key(root, name)
  return root .. '\0' .. name
end

---@param key string
---@return boolean
local function compound_runs(key)
  if starting_compounds[key] then
    return true
  end
  for _, session in pairs(require('dap').sessions()) do
    if not session.closed and session.config[COMPOUND_FIELD] == key then
      return true
    end
  end
  return false
end

-- A function that ends the start of one member of the group, or of the
-- compound itself. It counts once, so a late timeout or a second call does
-- nothing. The compound is free to start again when all have settled, and
-- none of its sessions runs.
---@param group vscode_launch.CompoundGroup
---@return fun() settle, fun() arm_timeout
local function member_settler(group)
  local settled = false
  local timer

  local function settle()
    if settled then
      return
    end
    settled = true
    if timer then
      timer:stop()
      timer:close()
      timer = nil
    end
    group.starting = group.starting - 1
    if group.starting == 0 and starting_compounds[group.key] == group then
      starting_compounds[group.key] = nil
    end
  end

  local function arm_timeout()
    local new_timer = assert(vim.uv.new_timer())
    timer = new_timer
    new_timer:start(member_start_timeout_ms, 0, settle)
  end

  return settle, arm_timeout
end

-- The config of one member of a compound. The member settles when it aborts,
-- when its session sends launch or attach, or when the start times out.
---@param root string
---@param name string
---@param editor vscode_variables.Editor
---@param group vscode_launch.CompoundGroup
---@return table config
local function prepare_member(root, name, editor, group)
  local settle, arm_timeout = member_settler(group)
  local ok, config = pcall(prepare, root, name, editor, group)
  if not ok then
    settle()
    error(config, 0)
  end
  if config[ABORT_FIELD] then
    settle()
    return config
  end
  config[COMPOUND_FIELD] = group.key
  pending_sessions[config[INVOCATION_FIELD]].settle = settle
  arm_timeout()
  return config
end

-- A config that nvim-dap prepares in its own coroutine, when it runs it.
-- nvim-dap keeps the last config that went to dap.run for run_last, which
-- is the last member that a compound started. A member that runs a second
-- time starts its compound again, as VS Code does, unless the compound
-- still starts or runs: then prepare_compound refuses.
---@param root string
---@param name string
---@param editor vscode_variables.Editor
---@param group vscode_launch.CompoundGroup?
---@return table
local function deferred_config(root, name, editor, group)
  local started = false
  return setmetatable({ name = name }, {
    __call = function()
      if group and started then
        return prepare_compound(root, group.name, editor)
      end
      started = true
      if group then
        return prepare_member(root, name, editor, group)
      end
      return prepare(root, name, editor, group)
    end,
  })
end

-- Each string of value with its variables expanded, for a config that
-- serverReadyAction gives, as launch.json configs are.
---@param root string
---@param value any
---@param editor vscode_variables.Editor
---@return any? expanded, string? err
local function expand_strings(root, value, editor)
  if type(value) == 'string' then
    return require('vscode_compat.variables').expand_in_editor(
      root,
      value,
      'serverReadyAction',
      editor
    )
  end
  if type(value) ~= 'table' then
    return value
  end
  local expanded = {}
  for key, item in pairs(value) do
    local item_err
    expanded[key], item_err = expand_strings(root, item, editor)
    if item_err then
      return nil, item_err
    end
  end
  return (setmetatable(expanded, getmetatable(value)))
end

-- Stops the session that a serverReadyAction started, when the server
-- session ends. The new session is the first one that starts with the
-- expected name, as in VS Code. It is not a child in nvim-dap, so the name
-- is the link.
---@param server table
---@param expected_name string
local function stop_with_server(server, expected_name)
  local dap = require('dap')
  local key = CHILD_KEY .. server.id
  local started

  dap.listeners.after.initialize[key] = function(session)
    if session == server or session.config.name ~= expected_name then
      return
    end
    started = session
    return true
  end

  server.on_close[key] = function()
    dap.listeners.after.initialize[key] = nil
    local child = started
    if not child then
      return
    end
    -- on_close can run where the editor API is not safe.
    vim.schedule(function()
      if not child.closed then
        child:disconnect({ terminateDebuggee = true })
      end
    end)
  end
end

---@param adapter_type string
---@return boolean
function M.has_adapter(adapter_type)
  return require('dap').adapters[adapter_type] ~= nil
end

---The hooks that the watcher of the serverReadyAction in server_ready.lua
---calls for what needs nvim-dap.
---@param start_config fun(config: table) starts a debug config, or one by name
---@return vscode_server_ready.ServerReadyHooks
local function server_ready_hooks(start_config)
  return {
    listeners = require('dap').listeners,
    has_adapter = M.has_adapter,
    start_child = start_config,
    stop_child = stop_with_server,
  }
end
M.server_ready_hooks = server_ready_hooks

-- Starts a session that serverReadyAction asks for: a config of
-- launch.json by name, or a config of its own.
---@param pending vscode_launch.PendingSession
---@return fun(config: table)
local function session_starter(pending)
  return function(config)
    local dap = require('dap')
    if config.type == nil and config.name ~= nil then
      dap.run(deferred_config(pending.root, config.name, pending.editor), { new = true })
      return
    end
    local expanded, err = expand_strings(pending.root, config, pending.editor)
    if not expanded then
      notify_failure(err --[[@as string]])
      return
    end
    local resolved, adapter_err = require('vscode_compat.adapters').resolve(pending.root, expanded)
    if not resolved then
      notify_failure(adapter_err --[[@as string]])
      return
    end
    dap.run(resolved, { new = true })
  end
end

-- Stops a member of a compound as VS Code does: terminate, and disconnect
-- when the adapter cannot terminate.
---@param session vscode_dap.Session
local function stop_member(session)
  if session.closed then
    return
  end
  if (session.capabilities or {}).supportsTerminateRequest then
    session:request('terminate', vim.empty_dict(), function(err)
      if err then
        notify_failure(('stopAll: %s'):format(err.message or vim.inspect(err)))
      end
    end)
    return
  end
  session:disconnect({ terminateDebuggee = true })
end

-- The compound of each session that runs in one with stopAll. An adapter
-- such as debugpy sends the terminated event before the answer to
-- terminate, so nvim-dap closes the session first. The entry must stay
-- after the close. The keys are weak, so the entry goes with the session.
---@type table<vscode_dap.Session, vscode_launch.CompoundGroup>
local group_of_session = setmetatable({}, { __mode = 'k' })

-- Adds the session to its compound with stopAll. A member that a new start
-- of the compound adds after the stop is stopped too.
---@param session vscode_dap.Session
---@param group vscode_launch.CompoundGroup
local function join_group(session, group)
  if not group.stop_all then
    return
  end
  if group.stopped then
    vim.schedule(function()
      stop_member(session)
    end)
    return
  end
  group.sessions[session.id] = session
  group_of_session[session] = group
  session.on_close[STOP_ALL_KEY] = function()
    group.sessions[session.id] = nil
  end
end

-- Stops the other members when the user stops one, as DebugCompoundRoot of
-- VS Code does. A program that ends by itself sends no terminate or
-- disconnect request, so the others keep running. A restart with a restart
-- request does not count. nvim-dap restarts a session with no restart
-- request by a terminate and a new run, so such a restart counts.
---@param session vscode_dap.Session
---@param request table? the arguments of the request
local function on_stop_request(session, _, _, request)
  local group = group_of_session[session]
  if not group or group.stopped then
    return
  end
  if request and request.restart == true then
    return
  end
  group.stopped = true
  group.sessions[session.id] = nil
  vim.schedule(function()
    for _, member in pairs(group.sessions) do
      stop_member(member)
    end
  end)
end

-- The checks, the compound preLaunchTask and the start of the members of a
-- compound. The group counts the compound itself as a member until it
-- returns, so no member can free the guard before all are counted.
---@param root string
---@param name string
---@param editor vscode_variables.Editor
---@param group vscode_launch.CompoundGroup
---@return table config
local function start_compound(root, name, editor, group)
  local launch = require('vscode_compat.launch')
  local launch_file, err = launch.read(root, editor)
  if not launch_file then
    return aborted(err or ('no .vscode/%s in %s'):format(LAUNCH_FILE, root))
  end
  local compound = nil
  for _, candidate in ipairs(launch_file.compounds) do
    if type(candidate) == 'table' and candidate.name == name then
      compound = candidate
      break
    end
  end
  if not compound then
    return aborted(('compound %s is not in %s any more'):format(name, LAUNCH_FILE))
  end

  local members = compound.configurations
  if not vim.islist(members) or #members == 0 then
    -- VS Code starts nothing for an empty list, with no message. Here the
    -- pick must end, so it ends with the message of a missing list.
    return aborted(('compound %s: %s'):format(name, launch.COMPOUND_NO_CONFIGURATIONS))
  end
  for _, member in ipairs(members) do
    if type(member) ~= 'string' then
      return aborted(
        ('compound %s: %s names a folder of a multi-root workspace, which does not run here'):format(
          name,
          vim.json.encode(member)
        )
      )
    end
    local entry = member ~= name and find_entry(launch_file, member)
    if not entry then
      return aborted(('compound %s: %s'):format(name, launch.COMPOUND_NOT_FOUND:format(member)))
    end
    -- Only the adapter is checked here. A member with unanswered inputs
    -- has no config yet, but its type is known: the check must come before
    -- the preLaunchTask, and its prompts come later. A member that cannot
    -- resolve stops at its own start, as before.
    local unexpanded = entry.config
      or { name = entry.name, type = entry.type, request = entry.request }
    local member_config = require('vscode_compat.adapters').resolve(root, unexpanded)
    local missing_err = member_config and missing_adapter_error(member, member_config)
    if missing_err then
      return aborted(('compound %s: %s'):format(name, missing_err))
    end
  end

  local refusal = type(compound.preLaunchTask) == 'string' and task_refusal()
  if refusal then
    return aborted(('compound %s: %s'):format(name, refusal))
  end
  if type(compound.preLaunchTask) == 'string' then
    local task_err =
      require('vscode_compat.integration.dap_bridge').run_pre_launch(root, compound.preLaunchTask)
    if task_err then
      return aborted(('compound %s: %s'):format(name, task_err))
    end
  end

  group.stop_all = compound.stopAll == true
  group.starting = group.starting + #members
  for index = 2, #members do
    -- new: nvim-dap restarts a running session with the same name.
    require('dap').run(deferred_config(root, members[index], editor, group), { new = true })
  end
  return prepare_member(root, members[1], editor, group)
end

-- The first config of a compound, after the compound preLaunchTask. The
-- bridge starts the other configs. As in VS Code, a config that fails does
-- not stop the others. A compound that still starts or has a live member is
-- refused: a second start would run its members twice. Runs in the
-- coroutine of nvim-dap.
---@param root string
---@param name string
---@param editor vscode_variables.Editor
---@return table config
function prepare_compound(root, name, editor)
  local key = compound_key(root, name)
  if compound_runs(key) then
    return aborted(('compound %s still runs. Stop it before it starts again.'):format(name))
  end

  ---@type vscode_launch.CompoundGroup
  local group = {
    name = name,
    key = key,
    stop_all = false,
    sessions = {},
    stopped = false,
    -- The compound is its own member until start_compound returns.
    starting = 1,
  }
  starting_compounds[key] = group
  local settle_compound = member_settler(group)
  local ok, config = pcall(start_compound, root, name, editor, group)
  settle_compound()
  if not ok then
    error(config, 0)
  end
  return config
end

-- Gives the session what its config asked for: the postDebugTask once,
-- when the session closes, the serverReadyAction and the compound.
---@param session vscode_dap.Session
local function attach_session(session)
  local invocation = session.config[INVOCATION_FIELD]
  local pending = invocation and pending_sessions[invocation]
  if not pending then
    return
  end
  -- Taken once: a restart or a second session with this config finds none.
  pending_sessions[invocation] = nil
  if pending.settle then
    pending.settle()
  end

  if pending.post_debug_task and native_hook_active() then
    -- The hook came on after prepare. Both hooks would run the task, so the
    -- bridge does not attach it. The preLaunchTask ran in prepare, before
    -- this check, so the native hook may have run it a second time.
    notify_failure(NATIVE_HOOK_TOOK_OVER)
  elseif pending.post_debug_task then
    require('vscode_compat.integration.dap_bridge').attach_post_debug(
      session,
      pending.root,
      pending.post_debug_task
    )
  end
  if pending.server_ready then
    require('vscode_compat.integration.server_ready').attach(
      session,
      pending.server_ready,
      server_ready_hooks(session_starter(pending))
    )
  end
  if pending.group then
    join_group(session, pending.group)
  end
end

---The configs of the nearest launch.json, for the picker of nvim-dap. A
---config that cannot run is in the list too, and tells why when picked.
---@param bufnr integer
---@return table[]
function M.configs(bufnr)
  local editor = editor_of(bufnr)
  local root = vscode.find_root(search_dir(editor), LAUNCH_FILE)
  if not root then
    return {}
  end
  local launch_file, err = require('vscode_compat.launch').read(root, editor)
  if not launch_file then
    notify_failure(err --[[@as string]])
    return {}
  end
  local configs = vim.tbl_map(function(configuration)
    return deferred_config(root, configuration.name, editor)
  end, launch_file.configurations)
  for _, compound in ipairs(launch_file.compounds) do
    if type(compound) == 'table' and type(compound.name) == 'string' then
      local name = compound.name
      table.insert(
        configs,
        setmetatable({ name = name }, {
          __call = function()
            return prepare_compound(root, name, editor)
          end,
        })
      )
    end
  end
  return configs
end

---Puts this provider in place of the launch.json provider of nvim-dap. With
---the native Overseer hooks on, it tells the conflict and leaves the
---listeners off, so a config with no task still runs and a config with a
---task is refused at its start.
---@param dap table the nvim-dap module
function M.setup(dap)
  dap.providers.configs[NVIM_DAP_PROVIDER] = nil
  dap.providers.configs[PROVIDER] = M.configs
  bridge_enabled = not native_hook_active()
  if not bridge_enabled then
    notify_failure(NATIVE_HOOK_CONFLICT)
    return
  end
  for _, request in ipairs({ 'launch', 'attach' }) do
    dap.listeners.before[request][LISTENER_KEY] = attach_session
  end
  for _, request in ipairs({ 'terminate', 'disconnect' }) do
    dap.listeners.before[request][LISTENER_KEY] = on_stop_request
  end
end

return M

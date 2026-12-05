local launch = require('config.vscode.launch')

local SERVER_READY = launch.SERVER_READY

local M = {}

local SERVER_READY_NOTIFY_TITLE = 'serverReadyAction'

-- VS Code gives each browser session this name, and killOnServerStop finds
-- the session by it.
local BROWSER_SESSION_NAME = 'Browser Debug'

-- The key of the output listener and of on_close. The session id makes it
-- unique, as each session has its own.
local OUTPUT_KEY = 'config.vscode.server_ready.output.'

---What integration/dap.lua gives the watcher of the serverReadyAction.
---@class vscode_server_ready.ServerReadyHooks
---@field listeners table the listener tables of nvim-dap
---@field has_adapter fun(adapter_type: string): boolean
---@field start_child fun(config: table) starts a debug config, or one by name
---@field stop_child fun(server: table, expected_name: string) stops the
---  session with that name when the server session ends

---@param message string
local function notify_server_ready_failure(message)
  vim.notify(message, vim.log.levels.ERROR, { title = SERVER_READY_NOTIFY_TITLE })
end

-- The first group of the first match in the text, or nil for no match. A
-- group that took part in no match, or no group, gives ''.
---@param vim_regex string
---@param text string
---@return string?
local function find_capture(vim_regex, text)
  for _, line in ipairs(vim.split(text, '\n', { plain = true })) do
    local matched = vim.fn.matchlist((line:gsub('\r$', '')), vim_regex)
    if #matched > 0 then
      return matched[2] or ''
    end
  end
  return nil
end

---@param source table session that sent the event
---@param root table
---@return boolean
local function in_tree(source, root)
  local current = source
  while current do
    if current == root then
      return true
    end
    current = current.parent
  end
  return false
end

-- The same rules as VS Code. With no capture, uriFormat is the URI and has
-- no placeholder. With a capture, uriFormat has exactly one.
---@param action table
---@param capture string
---@return string? uri, string? err
local function build_uri(action, capture)
  if capture == '' then
    local format = action.uriFormat or ''
    if launch.count_server_placeholders(format) > 0 then
      return nil,
        ("Format uri '%s' has a placeholder but the pattern did not capture anything."):format(
          format
        )
    end
    return format
  end

  local default_format = capture:match('^%d+$') and SERVER_READY.PORT_URI_FORMAT
    or SERVER_READY.URL_URI_FORMAT
  local format = action.uriFormat or default_format
  if launch.count_server_placeholders(format) ~= 1 then
    return nil, ("Format uri '%s' must have exactly one placeholder."):format(format)
  end
  local before, after = format:match('^(.-)' .. vim.pesc(SERVER_READY.PLACEHOLDER) .. '(.*)$')
  return before .. capture .. after
end

---@param session table
---@param action table
---@param name string?
---@param config table
---@param hooks vscode_server_ready.ServerReadyHooks
local function start_session(session, action, name, config, hooks)
  if action.killOnServerStop and name then
    hooks.stop_child(session, name)
  end
  hooks.start_child(config)
end

---@param session table
---@param action table
---@param uri string
---@param hooks vscode_server_ready.ServerReadyHooks
local function run_action(session, action, uri, hooks)
  local kind = action.action or SERVER_READY.DEFAULT_ACTION

  if kind == SERVER_READY.ACTION.OPEN_EXTERNALLY then
    local _, err = vim.ui.open(uri)
    if err then
      notify_server_ready_failure(('Cannot open %s: %s'):format(uri, err))
    end
    return
  end

  local adapter = SERVER_READY.BROWSER_ADAPTER[kind]
  if adapter then
    if not hooks.has_adapter(adapter) then
      notify_server_ready_failure(
        ('%s needs the %s adapter, which is not set up.'):format(kind, adapter)
      )
      return
    end
    start_session(session, action, BROWSER_SESSION_NAME, {
      type = adapter,
      name = BROWSER_SESSION_NAME,
      request = 'launch',
      url = uri,
      webRoot = action.webRoot or SERVER_READY.DEFAULT_WEB_ROOT,
    }, hooks)
    return
  end

  if kind == SERVER_READY.ACTION.START_DEBUGGING then
    if action.config then
      start_session(session, action, action.config.name, action.config, hooks)
    else
      start_session(session, action, action.name, { name = action.name }, hooks)
    end
    return
  end

  notify_server_ready_failure(('serverReadyAction %s is not supported.'):format(kind))
end

---@param session table
---@param action table
---@param capture string
---@param hooks vscode_server_ready.ServerReadyHooks
local function fire(session, action, capture, hooks)
  local uri, err = build_uri(action, capture)
  if not uri then
    notify_server_ready_failure(err --[[@as string]])
    return
  end
  -- An error here must not stop the other listeners of the event.
  local ok, run_err = pcall(run_action, session, action, uri, hooks)
  if not ok then
    notify_server_ready_failure(
      ('serverReadyAction %s failed: %s'):format(
        action.action or SERVER_READY.DEFAULT_ACTION,
        run_err
      )
    )
  end
end

---Watches the output of a session for the pattern of its serverReadyAction.
---The first match runs the action and ends the watch. The watch ends too
---when the session closes. The output of child sessions counts, as js-debug
---sends the program output from a child session. The caller has run
---launch.check_server_ready.
---@param session table nvim-dap session of the config
---@param action table serverReadyAction, with no pattern error
---@param hooks vscode_server_ready.ServerReadyHooks
function M.attach(session, action, hooks)
  local vim_regex, err = launch.compile_server_pattern(action.pattern)
  if not vim_regex then
    notify_server_ready_failure('serverReadyAction.pattern: ' .. err)
    return
  end

  local listeners = hooks.listeners
  local key = OUTPUT_KEY .. session.id

  local function stop_watching()
    listeners.after.event_output[key] = nil
    session.on_close[key] = nil
  end

  listeners.after.event_output[key] = function(source, body)
    if not in_tree(source, session) then
      return
    end
    local category = body.category or SERVER_READY.DEFAULT_CATEGORY
    if not SERVER_READY.WATCHED_CATEGORIES[category] or not body.output then
      return
    end
    local capture = find_capture(vim_regex, body.output)
    if not capture then
      return
    end
    stop_watching()
    fire(session, action, capture, hooks)
  end
  session.on_close[key] = stop_watching
end

return M

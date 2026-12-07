-- Reads the tasks of .vscode/tasks.json into the form that VS Code keeps
-- after it loads the file, with the file defaults and the block of this OS
-- applied. A task that cannot run keeps the reason in its err field.
local loader = require('vscode_compat.loader')
local platform = require('vscode_compat.platform')
local variables = require('vscode_compat.variables')
local workspace = require('vscode_compat.workspace')

local M = {}

local is_object = loader.is_object
local drop_nulls = loader.drop_nulls
local read_json = loader.read_json

local VSCODE_DIR = loader.VSCODE_DIR
local TASKS_FILE = workspace.TASKS_FILE

-- The task rules below follow the VS Code source, so a tasks.json runs here
-- as it runs in VS Code: taskConfiguration.ts reads the file, and
-- terminalTaskSystem.ts builds the command line
-- (src/vs/workbench/contrib/tasks).

-- VS Code runs only these task types without an extension. They are also
-- the runtimes of a command: a shell task gives its line to a shell, a
-- process task starts the command with no shell.
local TASK_TYPE = {
  SHELL = 'shell',
  PROCESS = 'process',
}
-- The type of a task that changes a task of an extension.
local CUSTOMIZED_TYPE = '$customized'
-- The format before 2.0.0 has other rules for the args and the task name.
local LEGACY_VERSION = '0.1.0'
local DEPENDS_ORDER_SEQUENCE = 'sequence'
local DEFAULT_CWD = '${workspaceFolder}'

local QUOTING = {
  ESCAPE = 'escape',
  STRONG = 'strong',
  WEAK = 'weak',
}

---@alias vscode_launch.CommandString string|{ value: string, quoting: string }

---@class vscode_launch.Shell
---@field executable string?
---@field args string[]?
---@field quoting table?

---@class vscode_launch.Options
---@field cwd string?
---@field env table?
---@field shell vscode_launch.Shell?

-- A command of a task or of the top of tasks.json, as VS Code keeps it.
---@class vscode_launch.Command
---@field name vscode_launch.CommandString?
---@field runtime string? a TASK_TYPE
---@field args vscode_launch.CommandString[]?
---@field options vscode_launch.Options?
---@field task_selector string?
---@field suppress_task_name boolean?

---@class vscode_launch.Task
---@field label string
---@field err string? why the task cannot run
---@field ignored boolean? VS Code drops a task with no command and no dependsOn
---@field is_extension boolean? a task of an extension type, such as npm
---@field command vscode_launch.Command?
---@field depends_on string[]?
---@field sequence boolean? dependsOrder is sequence
---@field is_background boolean?
---@field background_ends string[]? JS regexes: the task is ready at a line that one matches
---@field unused_matchers string[]? the parts of problemMatcher that do not run here
---@field is_hidden boolean? hide is true: not in the picker
---@field group string? a TASK_GROUPS kind, such as build or test

---@class vscode_launch.TasksFile
---@field root string
---@field by_label table<string, vscode_launch.Task> the first task of each label
---@field labels string[] labels of the picker in file order, once each
---@field duplicate string? a label of more than one task
---@field inputs table<string, vscode_inputs.Definition>? nil when inputs_err
---@field inputs_err string? why the inputs list is wrong. It stops only a task that uses an input.

---@param value any
---@return boolean
local function is_string_list(value)
  if not vim.islist(value) then
    return false
  end
  for _, item in ipairs(value) do
    if type(item) ~= 'string' then
      return false
    end
  end
  return true
end

---@param value any the quoting field of a {value, quoting} object
---@return string quoting a QUOTING value, strong when unknown
local function quoting_of(value)
  if type(value) ~= 'string' then
    return QUOTING.STRONG
  end
  local quoting = value:lower()
  if quoting == QUOTING.ESCAPE or quoting == QUOTING.WEAK then
    return quoting
  end
  return QUOTING.STRONG
end

-- A command or an arg: a string, a string array joined with spaces, or
-- {value, quoting}. VS Code drops a wrong arg with a load error. Here it
-- stops the task, because the line without it does other things.
---@param value any
---@param field string name in the message
---@return vscode_launch.CommandString? command_string, string? err
local function command_string(value, field)
  if type(value) == 'string' then
    return value
  end
  if is_string_list(value) then
    return table.concat(value, ' ')
  end
  if is_object(value) then
    local text = is_string_list(value.value) and table.concat(value.value, ' ') or value.value
    if type(text) == 'string' and text ~= '' then
      return { value = text, quoting = quoting_of(value.quoting) }
    end
  end
  return nil, field .. ' must be a string, an array of strings or {value, quoting}'
end

---@param value vscode_launch.CommandString
---@return string
local function command_value(value)
  return type(value) == 'string' and value or value.value
end

-- VS Code reads options.shell only with a string executable or a string
-- array args, and ignores it in other cases. Here a wrong shell stops the
-- task, because the task would run in another shell than in VS Code.
---@param value any
---@param field string name in the message
---@return vscode_launch.Shell? shell, string? err
local function checked_shell(value, field)
  if not is_object(value) then
    return nil, field .. ' must be an object'
  end
  local shell = drop_nulls(value)
  if shell.executable ~= nil and type(shell.executable) ~= 'string' then
    return nil, field .. '.executable must be a string'
  end
  if shell.args ~= nil and not is_string_list(shell.args) then
    return nil, field .. '.args must be an array of strings'
  end
  if shell.executable == nil and shell.args == nil then
    return nil, field .. ' needs an executable or args'
  end
  local quoting = shell.quoting
  if quoting ~= nil then
    local escape = is_object(quoting) and quoting.escape or nil
    local valid = is_object(quoting)
      and (quoting.strong == nil or type(quoting.strong) == 'string')
      and (quoting.weak == nil or type(quoting.weak) == 'string')
      and (
        escape == nil
        or type(escape) == 'string'
        or (
          is_object(escape)
          and type(escape.escapeChar) == 'string'
          and type(escape.charsToEscape) == 'string'
        )
      )
    if not valid then
      return nil, field .. '.quoting must be {escape, strong, weak} as in VS Code'
    end
  end
  return { executable = shell.executable, args = shell.args, quoting = quoting }
end

-- The task options of VS Code: cwd, env and shell. VS Code ignores other
-- keys.
---@param value any the options object
---@param field string name in the message
---@return vscode_launch.Options? options nil when no option is set
---@return string? err
local function checked_options(value, field)
  if not is_object(value) then
    return nil, field .. ' must be an object'
  end
  local options = drop_nulls(value)
  if options.cwd ~= nil and type(options.cwd) ~= 'string' then
    return nil, field .. '.cwd must be a string'
  end
  if options.env ~= nil and not is_object(options.env) then
    return nil, field .. '.env must be an object'
  end
  local shell, err = nil, nil
  if options.shell ~= nil then
    shell, err = checked_shell(options.shell, field .. '.shell')
    if not shell then
      return nil, err
    end
  end
  if options.cwd == nil and options.env == nil and shell == nil then
    return nil
  end
  return { cwd = options.cwd, env = options.env, shell = shell }
end

---@param command vscode_launch.Command?
---@return boolean
local function is_empty_command(command)
  return command == nil
    or (
      command.name == nil
      and command.runtime == nil
      and (command.args == nil or #command.args == 0)
      and command.options == nil
      and command.task_selector == nil
      and command.suppress_task_name == nil
    )
end

-- The command fields of a task, of an OS block or of the top of the file
-- (fromBase).
---@param config table
---@param field string name in the message
---@return vscode_launch.Command? command, string? err
local function base_command(config, field)
  local command = {}
  local err
  if config.command ~= nil then
    command.name, err = command_string(config.command, field .. 'command')
    if not command.name then
      return nil, err
    end
  end
  if config.type == TASK_TYPE.SHELL or config.type == TASK_TYPE.PROCESS then
    command.runtime = config.type
  end
  -- isShellCommand is the field of the old format. VS Code still reads it.
  local legacy_shell = config.isShellCommand
  if type(legacy_shell) == 'boolean' or is_object(legacy_shell) then
    command.runtime = TASK_TYPE.SHELL
  elseif legacy_shell ~= nil then
    -- JavaScript truth: 0 and '' are false.
    local truthy = legacy_shell ~= 0 and legacy_shell ~= ''
    command.runtime = truthy and TASK_TYPE.SHELL or TASK_TYPE.PROCESS
  end

  if config.args ~= nil then
    if not vim.islist(config.args) then
      return nil, field .. 'args must be an array'
    end
    command.args = {}
    for index, arg in ipairs(config.args) do
      local converted
      converted, err = command_string(arg, ('%sargs[%d]'):format(field, index))
      if not converted then
        return nil, err
      end
      table.insert(command.args, converted)
    end
  end
  if config.options ~= nil then
    command.options, err = checked_options(config.options, field .. 'options')
    if err then
      return nil, err
    end
    if command.options and command.options.shell == nil and is_object(legacy_shell) then
      command.options.shell, err = checked_shell(legacy_shell, field .. 'isShellCommand')
      if err then
        return nil, err
      end
    end
  end
  if type(config.taskSelector) == 'string' then
    command.task_selector = config.taskSelector
  end
  if type(config.suppressTaskName) == 'boolean' then
    command.suppress_task_name = config.suppressTaskName
  end
  return command
end

-- The fields of source that are set replace the fields of target. With
-- shell_fields, the env merges by name.
---@param target table?
---@param source table?
---@param fields string[]
---@return table?
local function assign_fields(target, source, fields)
  if source == nil or next(source) == nil then
    return target
  end
  if target == nil or next(target) == nil then
    return source
  end
  for _, field in ipairs(fields) do
    if source[field] ~= nil then
      target[field] = source[field]
    end
  end
  return target
end

-- The options of an OS block over the options of the task
-- (CommandOptions.assignProperties): cwd and the shell fields replace, and
-- the env merges by name.
---@param target vscode_launch.Options?
---@param source vscode_launch.Options?
---@return vscode_launch.Options?
local function assign_options(target, source)
  if source == nil then
    return target
  end
  if target == nil then
    return source
  end
  if source.cwd ~= nil then
    target.cwd = source.cwd
  end
  if target.env == nil then
    target.env = source.env
  elseif source.env ~= nil then
    target.env = vim.tbl_extend('force', target.env, source.env)
  end
  target.shell = assign_fields(target.shell, source.shell, { 'executable', 'args', 'quoting' })
  return target
end

-- The command of a task or of the file, with the block of this OS over it
-- (CommandConfiguration.from). The args of the block replace the args.
---@param config table
---@param field string prefix of the names in a message
---@return vscode_launch.Command? command nil when no command field is set
---@return string? err
local function command_config(config, field)
  local command, err = base_command(config, field)
  if not command then
    return nil, err
  end
  local os_key = platform.os_key()
  local os_config = os_key and config[os_key]
  if os_config ~= nil and os_config ~= vim.NIL then
    if not is_object(os_config) then
      return nil, ('%s%s must be an object'):format(field, os_key)
    end
    local os_command
    os_command, err = base_command(drop_nulls(os_config), ('%s%s.'):format(field, os_key))
    if not os_command then
      return nil, err
    end
    if is_empty_command(command) then
      command = os_command
    elseif not is_empty_command(os_command) then
      for _, name in ipairs({ 'name', 'runtime', 'task_selector', 'suppress_task_name', 'args' }) do
        if os_command[name] ~= nil then
          command[name] = os_command[name]
        end
      end
      command.options = assign_options(command.options, os_command.options)
    end
  end
  if is_empty_command(command) then
    return nil
  end
  return command
end

-- The options of the file fill the options that the task does not set
-- (CommandOptions.fillProperties). An env of the task replaces the env of
-- the file as a whole.
---@param target vscode_launch.Options?
---@param source vscode_launch.Options?
---@return vscode_launch.Options?
local function fill_options(target, source)
  if source == nil then
    return target
  end
  if target == nil then
    return vim.deepcopy(source)
  end
  target.cwd = target.cwd == nil and source.cwd or target.cwd
  target.env = target.env == nil and vim.deepcopy(source.env) or target.env
  if source.shell ~= nil then
    if target.shell == nil then
      target.shell = vim.deepcopy(source.shell)
    else
      for _, name in ipairs({ 'executable', 'args', 'quoting' }) do
        if target.shell[name] == nil then
          target.shell[name] = vim.deepcopy(source.shell[name])
        end
      end
    end
  end
  return target
end

-- The command at the top of the file fills a task that does not set its own
-- (CommandConfiguration.fillGlobals). The top args come first.
---@param target vscode_launch.Command?
---@param source vscode_launch.Command?
---@param task_name string
---@return vscode_launch.Command?
local function fill_globals(target, source, task_name)
  if is_empty_command(source) then
    return target
  end
  ---@cast source vscode_launch.Command
  target = target or {}
  if target.name == nil then
    target.name = source.name
    if target.task_selector == nil then
      target.task_selector = source.task_selector
    end
    if target.suppress_task_name == nil then
      target.suppress_task_name = source.suppress_task_name
    end
    local args = vim.deepcopy(source.args or {})
    if not target.suppress_task_name then
      table.insert(args, (target.task_selector or '') .. task_name)
    end
    target.args = vim.list_extend(args, target.args or {})
  end
  if target.runtime == nil then
    target.runtime = source.runtime
  end
  target.options = fill_options(target.options, source.options)
  return target
end

-- The defaults of VS Code for a command (CommandConfiguration.fillDefaults).
---@param command vscode_launch.Command?
local function fill_defaults(command)
  if command == nil then
    return
  end
  if command.name ~= nil and command.runtime == nil then
    command.runtime = TASK_TYPE.PROCESS
  end
  if not is_empty_command(command) then
    command.options = command.options or {}
    command.options.cwd = command.options.cwd or DEFAULT_CWD
  end
  command.args = command.args or {}
  -- The 2.0.0 default: the label is not an arg.
  if command.suppress_task_name == nil then
    command.suppress_task_name = true
  end
end

---@param command vscode_launch.Command?
---@return boolean
local function has_command(command)
  return command ~= nil and command.name ~= nil and command_value(command.name) ~= ''
end

-- The quotes that can hold the first word of a shell command line.
local WORD_QUOTES = { ["'"] = true, ['"'] = true }
-- Commands that prepare the shell for the program, such as a source of
-- .env. The picker shows the program after them.
local SHELL_SETUP = {
  ['.'] = true,
  cd = true,
  export = true,
  set = true,
  source = true,
  unset = true,
}
-- A word such as PORT=8080 sets a variable for the command after it.
local ASSIGNMENT_PATTERN = '^[%a_][%w_]*='

-- The first word of a shell command, maybe in quotes, and the text after it.
---@param text string trimmed command
---@return string word, string rest
local function first_word(text)
  local quote = text:sub(1, 1)
  if WORD_QUOTES[quote] then
    -- A quote with no end holds the rest of the line.
    local word = text:match('^' .. quote .. '([^' .. quote .. ']*)')
    return word, vim.trim(text:sub(#word + 3))
  end
  local word = text:match('^%S+') or ''
  return word, vim.trim(text:sub(#word + 1))
end

local SHELL_SEPARATORS = { '&&', '||', ';' }

-- The commands of a shell command line, split at &&, || and ;. A command
-- after || runs only when the one before fails, so it is not in the list.
-- The split does not read quotes.
---@param line string
---@return string[]
local function shell_commands(line)
  local commands = {}
  local rest = line
  local is_fallback = false
  while true do
    local from, separator
    for _, candidate in ipairs(SHELL_SEPARATORS) do
      local at = rest:find(candidate, 1, true)
      if at and (not from or at < from) then
        from, separator = at, candidate
      end
    end
    if not is_fallback then
      table.insert(commands, vim.trim(from and rest:sub(1, from - 1) or rest))
    end
    if not from then
      return commands
    end
    is_fallback = separator == '||'
    rest = rest:sub(from + #separator)
  end
end

-- The program of a shell command line, after the setup before it. For
-- "set -a && . ./.env && ./mvnw run" and "PORT=8080 ./mvnw run" it is
-- ./mvnw. A line of only setup gives its first word.
---@param line string trimmed command line
---@return string
local function shell_program(line)
  for _, command in ipairs(shell_commands(line)) do
    local word, rest = first_word(command)
    while word:match(ASSIGNMENT_PATTERN) and rest ~= '' do
      word, rest = first_word(rest)
    end
    if word ~= '' and not SHELL_SETUP[word] and not word:match(ASSIGNMENT_PATTERN) then
      return word
    end
  end
  return (first_word(line))
end

-- The file name of the program that a task starts, for the picker. A
-- process command is one path. A shell command line starts with the
-- program, maybe in quotes and after setup. A {value, quoting} command is
-- one word.
---@param command vscode_launch.Command?
---@return string? program nil when the task has no command
local function program_of(command)
  if not has_command(command) then
    return nil
  end
  ---@cast command vscode_launch.Command
  local line = vim.trim(command_value(command.name))
  local path = line
  if command.runtime == TASK_TYPE.SHELL and type(command.name) == 'string' then
    path = shell_program(line)
  end
  -- A folder path, such as ${workspaceFolder}/, names no program.
  local name = vim.fs.basename(path)
  return name ~= '' and name or nil
end

---@param value any the dependsOn field
---@param label string
---@return string[]? labels nil when the field is not set
---@return string? err
local function depends_on_labels(value, label)
  if value == nil then
    return nil
  end
  local items = (type(value) == 'string' or is_object(value)) and { value } or value
  if not vim.islist(items) then
    return nil, ('task %s: dependsOn must be a label, an object or an array'):format(label)
  end
  local labels = {}
  for _, item in ipairs(items) do
    if is_object(item) then
      return nil,
        ('task %s: dependsOn %s names a task of an extension, which does not run here'):format(
          label,
          vim.json.encode(item)
        )
    end
    if type(item) ~= 'string' then
      return nil, ('task %s: dependsOn %s is not a label'):format(label, vim.json.encode(item))
    end
    table.insert(labels, item)
  end
  return labels
end

-- The background.endsPattern of each problemMatcher object, as written.
-- A matcher can be a name, an object or a list of both. A named matcher,
-- such as $tsc-watch, comes from an extension and gives none here.
---@param matchers any the problemMatcher field
---@return string[]
local function background_ends(matchers)
  local items = vim.islist(matchers) and matchers or { matchers }
  local patterns = {}
  for _, matcher in ipairs(items) do
    ---@type any
    local background = is_object(matcher) and matcher.background or nil
    ---@type any
    local ends = is_object(background) and background.endsPattern or nil
    if is_object(ends) then
      ends = ends.regexp
    end
    if type(ends) == 'string' then
      table.insert(patterns, ends)
    end
  end
  return patterns
end

-- The parts of problemMatcher that do not run here: each named matcher,
-- the base of each object that extends a named matcher, and 'with a
-- pattern' for each other object with a pattern. Nothing reads the output
-- of a task for errors, so validation shows them as a warning.
---@param matchers any the problemMatcher field
---@return string[]
local function unused_matchers(matchers)
  local items = vim.islist(matchers) and matchers or { matchers }
  local unused = {}
  for _, matcher in ipairs(items) do
    if type(matcher) == 'string' then
      table.insert(unused, matcher)
    elseif is_object(matcher) and type(matcher.base) == 'string' then
      table.insert(unused, matcher.base)
    elseif is_object(matcher) and matcher.pattern ~= nil then
      table.insert(unused, 'with a pattern')
    end
  end
  return unused
end

-- VS Code skips a problemMatcher that is falsy in JS, such as "", 0 or
-- false. A task with one gets the problemMatcher at the top of the file.
---@param matchers any the problemMatcher field
---@return boolean
local function is_matcher_set(matchers)
  return matchers ~= nil and matchers ~= false and matchers ~= '' and matchers ~= 0
end

-- The problemMatcher of a task (fromWithOsConfig): the one in the block of
-- this OS wins over the plain one. nil when the task sets neither, so it
-- gets the one at the top of the file.
---@param raw table task object, with a valid block of this OS
---@return any
local function own_matchers(raw)
  local os_key = platform.os_key()
  local os_config = os_key and raw[os_key] or nil
  if os_config ~= nil and is_object(os_config) and is_matcher_set(os_config.problemMatcher) then
    return os_config.problemMatcher
  end
  if is_matcher_set(raw.problemMatcher) then
    return raw.problemMatcher
  end
  return nil
end

---@param config table
---@return boolean
local function has_shared_value(config)
  return config.promptOnClose ~= nil or config.suppressTaskName ~= nil
end

-- The problemMatcher that a task with none of its own gets (the
-- problemMatcher of Globals.from). VS Code uses the block of this OS at the
-- top of the file only when it sets promptOnClose or suppressTaskName and
-- the top sets neither. Then the block replaces the top as a whole: with no
-- problemMatcher in the block, a task gets none.
---@param data table the tasks.json object, with a valid block of this OS
---@param file_matchers any the problemMatcher at the top of the file, nil when it is not set
---@return any
local function global_matchers(data, file_matchers)
  local os_key = platform.os_key()
  local os_config = os_key and data[os_key] or nil
  if
    os_config == nil
    or not is_object(os_config)
    or not has_shared_value(os_config)
    or has_shared_value(data)
  then
    return file_matchers
  end
  if is_matcher_set(os_config.problemMatcher) then
    return os_config.problemMatcher
  end
  return nil
end

-- The group kinds that VS Code knows (TaskGroup.is in tasks.ts). VS Code
-- drops any other group, "none" too, and keeps the task.
local TASK_GROUPS = { clean = true, build = true, rebuild = true, test = true }

-- The group kind of a task: a kind string or an object with a kind.
---@param raw table task object
---@return string?
local function task_group(raw)
  local kind = type(raw.group) == 'table' and raw.group.kind or raw.group
  if type(kind) == 'string' and TASK_GROUPS[kind] then
    return kind
  end
  return nil
end

-- A task of the tasks array (CustomTask.from, then fillGlobals and
-- fillDefaults).
---@param raw table task object
---@param label string
---@param globals vscode_launch.Command?
---@param inherited_matchers any the problemMatcher for a task with none of its own, nil when there is none
---@return vscode_launch.Task
local function parse_task(raw, label, globals, inherited_matchers)
  local task_type = raw.type
  local group = task_group(raw)
  if
    raw.customize ~= nil
    or (
      task_type ~= nil
      and task_type ~= CUSTOMIZED_TYPE
      and task_type ~= TASK_TYPE.SHELL
      and task_type ~= TASK_TYPE.PROCESS
    )
  then
    return {
      label = label,
      is_extension = true,
      is_hidden = raw.hide == true,
      group = group,
      err = ('task %s: type %s does not run here, only shell and process'):format(
        label,
        tostring(task_type)
      ),
    }
  end

  local command, err = command_config(raw, ('task %s: '):format(label))
  if err then
    return { label = label, err = err, group = group }
  end
  -- A task with its own command does not get its label as an arg.
  if raw.command ~= nil then
    command = command or {}
    command.suppress_task_name = true
  end
  local depends_on
  depends_on, err = depends_on_labels(raw.dependsOn, label)
  if err then
    return { label = label, err = err, group = group }
  end
  if has_command(command) or depends_on == nil then
    command = fill_globals(command, globals, label)
  end
  fill_defaults(command)
  local matchers = own_matchers(raw) or inherited_matchers
  return {
    label = label,
    ignored = not has_command(command) and (depends_on == nil or #depends_on == 0),
    command = command,
    depends_on = depends_on,
    sequence = raw.dependsOrder == DEPENDS_ORDER_SEQUENCE,
    is_background = raw.isBackground == true,
    background_ends = background_ends(matchers),
    unused_matchers = unused_matchers(matchers),
    is_hidden = raw.hide == true,
    group = group,
  }
end

-- The command at the top of the file runs as a task when the file has no
-- task, with the command as the label. VS Code gives it the problemMatcher
-- at the top, and does not read the block of this OS for it.
---@param data table the tasks.json object
---@param globals vscode_launch.Command
---@param file_matchers any the problemMatcher at the top of the file, nil when it is not set
---@return vscode_launch.Task
local function global_task(data, globals, file_matchers)
  local label = command_value(globals.name)
  local command = fill_globals({ suppress_task_name = true }, globals, label)
  fill_defaults(command)
  return {
    label = label,
    command = command,
    is_background = data.isBackground == true or data.isWatching == true,
    background_ends = background_ends(file_matchers),
    unused_matchers = unused_matchers(file_matchers),
  }
end

-- Builds the sh line that scripts/vtask runs for a task: its
-- dependencies first, then its command with its shell, cwd and env. The
-- rules follow terminalTaskSystem.ts of VS Code
-- (src/vs/workbench/contrib/tasks).

-- The quotes for the args of a shell task, by shell name (_shellQuotes).
local BASH_QUOTES = {
  escape = { escapeChar = '\\', charsToEscape = ' "\'' },
  strong = "'",
  weak = '"',
}
local SHELL_QUOTES = {
  cmd = { strong = '"' },
  powershell = {
    escape = { escapeChar = '`', charsToEscape = ' "\'()' },
    strong = "'",
    weak = '"',
  },
  bash = BASH_QUOTES,
  zsh = BASH_QUOTES,
}
-- VS Code uses the bash quotes for other shells on macOS and Linux.
local DEFAULT_QUOTES = BASH_QUOTES
-- The shell when $SHELL is not set.
local FALLBACK_SHELL = '/bin/sh'
-- The default terminal profiles of VS Code on macOS start these shells
-- with -l. Another name with bash or zsh in it gets --login.
local MAC_LOGIN_SHELLS = {
  bash = true,
  zsh = true,
  fish = true,
}
local SHELL_COMMAND_ARG = '-c'

-- The env names that a task allows. env(1) passes the env to the
-- command, and it reads a name with = as the start of the value.
local ENV_NAME = '^[%w_.%-]+$'

---@class vscode_launch.ResolvedCommand
---@field argv string[] the program and its args, with no shell between
---@field cwd string absolute
---@field env table<string, string> added to the env of nvim

---@class vscode_launch.TaskPlan
---@field label string
---@field command vscode_launch.ResolvedCommand? nil for a task with only dependsOn
---@field dependencies vscode_launch.TaskPlan[] in dependsOn order
---@field sequence boolean the dependencies run one after the other
---@field layers vscode_launch.TaskPlan[][]? only when a task is shared: the tasks below this one with a command, as groups that run one after the other, the tasks of a group in parallel
---@field background_ends string[]? JS regexes of readiness, nil for a task that ends

-- A word for sh. The task lines run in sh on each system, but
-- vim.fn.shellescape follows the 'shell' of nvim: for csh it puts a
-- backslash before !, and sh keeps that backslash.
---@param text string
---@return string
local function sh_quote(text)
  return "'" .. text:gsub("'", [['\'']]) .. "'"
end

-- env(1) sets the env in the line itself, so the line runs the same in
-- each terminal.
---@param env table<string, string>
---@param quote fun(text: string): string quotes for the shell that runs the line
---@return string prefix '' with no env, else it ends with a space
local function env_prefix(env, quote)
  local names = vim.tbl_keys(env)
  if #names == 0 then
    return ''
  end
  table.sort(names)
  local words = { 'env' }
  for _, name in ipairs(names) do
    table.insert(words, quote(name .. '=' .. env[name]))
  end
  return table.concat(words, ' ') .. ' '
end

-- With an editor, the variables of its window, such as ${file}, expand too,
-- as in a start from nvim. With none, as in vtask, they stop the task.
---@param root string
---@param text string
---@param field string name in the message
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return string? expanded, string? err
local function expand(root, text, field, answers, editor)
  if editor then
    return variables.expand_in_editor(root, text, field, editor, answers)
  end
  return variables.expand(root, text, field, answers)
end

-- Adds an env object of task options to env, with
-- variables expanded. A name in value replaces the same name in env.
---@param root string
---@param value any the env object, nil when the field is missing
---@param field string name in the message
---@param env table<string, string>
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return string? err
local function add_env(root, value, field, env, answers, editor)
  if value == nil then
    return nil
  end
  if not is_object(value) then
    return field .. ' must be an object'
  end
  for name, text in pairs(value) do
    if not name:match(ENV_NAME) then
      return ('%s name %s must hold only letters, digits, _, . and -'):format(field, name)
    end
    if type(text) ~= 'string' then
      return ('%s.%s must be a string'):format(field, name)
    end
    local expanded, err = expand(root, text, field .. '.' .. name, answers, editor)
    if not expanded then
      return err
    end
    env[name] = expanded
  end
  return nil
end

---@param value string
---@param quotes table
---@return boolean
local function needs_quotes(value, quotes)
  if #value >= 2 then
    local first = value:sub(1, 1)
    if (first == quotes.strong or first == quotes.weak) and first == value:sub(-1) then
      return false
    end
  end
  local quote = nil
  local index = 1
  while index <= #value do
    local char = value:sub(index, index)
    if char == quote then
      quote = nil
    elseif quote == nil then
      if char == quotes.escape then
        index = index + 1
      elseif char == quotes.strong or char == quotes.weak then
        quote = char
      elseif char == ' ' then
        return true
      end
    end
    index = index + 1
  end
  return false
end

---@param value string
---@param quoting string a QUOTING value
---@param quotes table
---@return string
local function quote(value, quoting, quotes)
  if quoting == QUOTING.STRONG and quotes.strong then
    return quotes.strong .. value .. quotes.strong
  end
  if quoting == QUOTING.WEAK and quotes.weak then
    return quotes.weak .. value .. quotes.weak
  end
  if quoting == QUOTING.ESCAPE and quotes.escape then
    local escape = quotes.escape
    if type(escape) == 'string' then
      return (value:gsub(' ', function(space)
        return escape .. space
      end))
    end
    local escaped = {}
    for char in escape.charsToEscape:gmatch('.') do
      escaped[char] = true
    end
    -- VS Code builds a regex class with the chars joined by commas, so a
    -- comma is escaped too when there are two chars or more.
    if #escape.charsToEscape >= 2 then
      escaped[','] = true
    end
    return (
      value:gsub('.', function(char)
        return escaped[char] and escape.escapeChar .. char or nil
      end)
    )
  end
  return value
end

---@param value vscode_launch.CommandString
---@param quotes table
---@return string
local function quote_if_necessary(value, quotes)
  if type(value) == 'string' then
    return needs_quotes(value, quotes) and quote(value, QUOTING.STRONG, quotes) or value
  end
  return quote(value.value, value.quoting, quotes)
end

-- The text that the shell runs (_buildShellCommandLine).
---@param command vscode_launch.CommandString with variables expanded
---@param original vscode_launch.CommandString as in the file
---@param args vscode_launch.CommandString[] with variables expanded
---@param quotes table
---@return string
local function shell_command_line(command, original, args, quotes)
  -- A string command with no args is shell text, as in the old format.
  if
    #args == 0
    and type(command) == 'string'
    and (command == original or needs_quotes(command_value(original), quotes))
  then
    return command
  end
  local words = { quote_if_necessary(command, quotes) }
  for _, arg in ipairs(args) do
    table.insert(words, quote_if_necessary(arg, quotes))
  end
  return table.concat(words, ' ')
end

-- VS Code adds -c after the shell args, unless the args have a -c with only
-- flags after it (_addAllArgument).
---@param shell_args string[]
---@return string[]
local function with_command_arg(shell_args)
  local combined = vim.list_extend({}, shell_args)
  for index, arg in ipairs(shell_args) do
    if arg:lower() == SHELL_COMMAND_ARG then
      local rest_are_flags = true
      for rest = index + 1, #shell_args do
        rest_are_flags = rest_are_flags and vim.startswith(shell_args[rest], '-')
      end
      if index == #shell_args or rest_are_flags then
        return combined
      end
    end
  end
  table.insert(combined, SHELL_COMMAND_ARG)
  return combined
end

---@param path string
---@return string name file name without the extension
local function program_name(path)
  return (vim.fs.basename(path):gsub('%.[^.]*$', ''))
end

-- The args of the default terminal profile of VS Code for the shell.
---@param shell string
---@return string[]
local function default_shell_args(shell)
  if not platform.is_mac() then
    return {}
  end
  local name = program_name(shell)
  if MAC_LOGIN_SHELLS[name] then
    return { '-l' }
  end
  if name:find('zsh', 1, true) or name:find('bash', 1, true) then
    return { '--login' }
  end
  return {}
end

---@param root string
---@param value vscode_launch.CommandString
---@param field string name in the message
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return vscode_launch.CommandString? expanded, string? err
local function expand_command_string(root, value, field, answers, editor)
  local text, err = expand(root, command_value(value), field, answers, editor)
  if not text then
    return nil, err
  end
  if type(value) == 'string' then
    return text
  end
  return { value = text, quoting = value.quoting }
end

---@param root string
---@param words string[]
---@param field string name in the message
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return string[]? expanded, string? err
local function expand_all(root, words, field, answers, editor)
  local expanded = {}
  for _, word in ipairs(words) do
    local text, err = expand(root, word, field, answers, editor)
    if not text then
      return nil, err
    end
    table.insert(expanded, text)
  end
  return expanded
end

-- The shell, its args and the command line of a shell task.
---@param root string
---@param command vscode_launch.Command
---@param name vscode_launch.CommandString with variables expanded
---@param args vscode_launch.CommandString[] with variables expanded
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return string[]? argv, string? err
local function shell_argv(root, command, name, args, answers, editor)
  local default_shell = vim.env.SHELL ~= nil and vim.env.SHELL ~= '' and vim.env.SHELL
    or FALLBACK_SHELL
  local executable = default_shell
  local shell_args = default_shell_args(default_shell)
  local shell = command.options and command.options.shell or {}
  if shell.executable then
    -- The args of the default shell do not fit another shell.
    if shell.executable ~= default_shell then
      shell_args = {}
    end
    local expanded_executable, err =
      expand(root, shell.executable, 'options.shell.executable', answers, editor)
    if not expanded_executable then
      return nil, err
    end
    executable = expanded_executable
  end
  if shell.args then
    local expanded_args, err = expand_all(root, shell.args, 'options.shell.args', answers, editor)
    if not expanded_args then
      return nil, err
    end
    shell_args = expanded_args
  end

  local quotes = shell.quoting or SHELL_QUOTES[program_name(executable):lower()] or DEFAULT_QUOTES
  -- VS Code adds no -c to a shell that the task sets.
  local argv = shell.executable and vim.list_extend({}, shell_args) or with_command_arg(shell_args)
  table.insert(argv, 1, executable)
  table.insert(argv, shell_command_line(name, command.name, args, quotes))
  return argv
end

-- VS Code finds a process command on the PATH, then in the cwd.
---@param name string
---@param cwd string
---@return string
local function process_executable(name, cwd)
  if name:find('/', 1, true) or vim.fn.exepath(name) ~= '' then
    return name
  end
  return vim.fs.joinpath(cwd, name)
end

-- The command of a task with its variables expanded: what runs, where and
-- with which env, before any quoting for a shell line.
---@param root string
---@param label string
---@param command vscode_launch.Command
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return vscode_launch.ResolvedCommand? resolved, string? err
local function resolve_command(root, label, command, answers, editor)
  local options = command.options or {}
  local cwd, err = expand(root, options.cwd or DEFAULT_CWD, 'options.cwd', answers, editor)
  if not cwd then
    return nil, ('task %s: %s'):format(label, err)
  end
  if not vim.startswith(cwd, '/') then
    cwd = vim.fs.joinpath(root, cwd)
  end
  local env = {}
  err = add_env(root, options.env, 'options.env', env, answers, editor)
  if err then
    return nil, ('task %s: %s'):format(label, err)
  end
  local name
  name, err = expand_command_string(root, command.name, 'command', answers, editor)
  if not name then
    return nil, ('task %s: %s'):format(label, err)
  end
  local args = {}
  for _, arg in ipairs(command.args or {}) do
    local expanded
    expanded, err = expand_command_string(root, arg, 'args', answers, editor)
    if not expanded then
      return nil, ('task %s: %s'):format(label, err)
    end
    table.insert(args, expanded)
  end

  local argv
  if command.runtime == TASK_TYPE.SHELL then
    argv, err = shell_argv(root, command, name, args, answers, editor)
    if not argv then
      return nil, ('task %s: %s'):format(label, err)
    end
  else
    argv = { process_executable(command_value(name), cwd) }
    for _, arg in ipairs(args) do
      table.insert(argv, command_value(arg))
    end
  end
  return { argv = argv, cwd = cwd, env = env }
end

-- The shell line of a task command. It sets the cwd and the env itself, so
-- vtask needs no more. exec runs the command in place of the sh, so the
-- terminal job ends with it.
---@param resolved vscode_launch.ResolvedCommand
---@return string
local function command_line(resolved)
  local words = vim.tbl_map(sh_quote, resolved.argv)
  -- && stops at a failed cd: the command must not run in another folder.
  return ('cd %s && exec %s%s'):format(
    sh_quote(resolved.cwd),
    env_prefix(resolved.env, sh_quote),
    table.concat(words, ' ')
  )
end

-- The lines run in parallel, and the group fails with the first failed
-- line, in the order of dependsOn, after all of them end.
---@param lines string[]
---@return string
local function parallel_line(lines)
  if #lines == 1 then
    return ('( %s )'):format(lines[1])
  end
  local parts = {}
  for index, line in ipairs(lines) do
    table.insert(parts, ('( %s ) & p%d=$!'):format(line, index))
  end
  local statuses = {}
  for index = 1, #lines do
    table.insert(parts, ('wait "$p%d"; s%d=$?'):format(index, index))
    table.insert(statuses, ('"$s%d"'):format(index))
  end
  table.insert(
    parts,
    ('for s in %s; do [ "$s" -eq 0 ] || exit "$s"; done'):format(table.concat(statuses, ' '))
  )
  return ('( %s )'):format(table.concat(parts, '; '))
end

-- A task that two dependsOn paths reach is one node of the plan, as in VS
-- Code, so a shell line and overseer.nvim run it once.
---@class vscode_launch.PlanState
---@field nodes table<string, vscode_launch.TaskPlan> the plan of each label that is built
---@field shared boolean a node was reached more than once

-- The plan of a task: its dependencies, then its own command, all
-- resolved. A task that two dependencies share is one table.
---@param tasks_file vscode_launch.TasksFile
---@param label string
---@param chain table<string, true> labels from the first task to this one
---@param state vscode_launch.PlanState
---@param answers table<string, string>?
---@param editor vscode_variables.Editor?
---@return vscode_launch.TaskPlan? plan, string? err
local function task_plan_of(tasks_file, label, chain, state, answers, editor)
  local task = tasks_file.by_label[label]
  if not task then
    return nil, ('task %s is not in %s'):format(label, TASKS_FILE)
  end
  if task.err then
    return nil, task.err
  end
  if task.ignored then
    return nil, ('task %s has no command and no dependsOn, so VS Code ignores it'):format(label)
  end
  -- The caller checks the chain first, so a node that is built is never on it.
  if state.nodes[label] then
    state.shared = true
    return state.nodes[label]
  end
  chain[label] = true

  local dependencies = {}
  for _, dependency in ipairs(task.depends_on or {}) do
    if chain[dependency] then
      return nil, ('task %s: dependsOn has a cycle through %s'):format(label, dependency)
    end
    local dependency_task = tasks_file.by_label[dependency]
    -- VS Code waits for a background task until its problem matcher sees
    -- the end, which does not happen here.
    if dependency_task and dependency_task.is_background then
      return nil, ('task %s: dependency %s is isBackground'):format(label, dependency)
    end
    local plan, err = task_plan_of(tasks_file, dependency, chain, state, answers, editor)
    if not plan then
      return nil, err
    end
    table.insert(dependencies, plan)
  end
  chain[label] = nil

  local resolved = nil
  if has_command(task.command) then
    local err
    resolved, err = resolve_command(tasks_file.root, label, task.command, answers, editor)
    if not resolved then
      return nil, err
    end
  end
  local plan = {
    label = label,
    command = resolved,
    dependencies = dependencies,
    sequence = task.sequence == true,
    background_ends = task.is_background and task.background_ends or nil,
  }
  state.nodes[label] = plan
  return plan
end

---@param plan vscode_launch.TaskPlan
---@return table<vscode_launch.TaskPlan, true> nodes the plan and all below it
---@return vscode_launch.TaskPlan[] ordered the same nodes, the dependsOn order first
local function plan_subtree(plan)
  local nodes = {}
  local ordered = {}
  local function visit(node)
    if nodes[node] then
      return
    end
    nodes[node] = true
    table.insert(ordered, node)
    for _, dependency in ipairs(node.dependencies) do
      visit(dependency)
    end
  end
  visit(plan)
  return nodes, ordered
end

-- The tasks that must end before each task of the plan starts. They are the
-- dependencies. In a sequence, a task also waits for the task before it,
-- and so does each task below it that the earlier task does not need: its
-- own dependencies must not start before the earlier task ends.
---@param plan vscode_launch.TaskPlan
---@return table<vscode_launch.TaskPlan, vscode_launch.TaskPlan[]> predecessors
local function plan_predecessors(plan)
  local predecessors = {}
  for node in pairs(plan_subtree(plan)) do
    predecessors[node] = vim.list_slice(node.dependencies)
  end
  for node in pairs(predecessors) do
    if node.sequence then
      for index = 2, #node.dependencies do
        local earlier = node.dependencies[index - 1]
        local earlier_nodes = plan_subtree(earlier)
        for later in pairs(plan_subtree(node.dependencies[index])) do
          -- A task that the earlier task needs, or that needs it, already
          -- has its place, and an edge would make a cycle.
          if not earlier_nodes[later] and not plan_subtree(later)[earlier] then
            table.insert(predecessors[later], earlier)
          end
        end
      end
    end
  end
  return predecessors
end

-- The tasks that must end before a task starts, direct or not.
---@param predecessors table<vscode_launch.TaskPlan, vscode_launch.TaskPlan[]>
---@return table<vscode_launch.TaskPlan, table<vscode_launch.TaskPlan, true>>
local function plan_ancestors(predecessors)
  local ancestors = {}
  local function collect(node)
    if ancestors[node] then
      return ancestors[node]
    end
    -- The caller rejects a cycle first, so the recursion ends.
    local found = {}
    ancestors[node] = found
    for _, predecessor in ipairs(predecessors[node]) do
      found[predecessor] = true
      for ancestor in pairs(collect(predecessor)) do
        found[ancestor] = true
      end
    end
    return found
  end
  for node in pairs(predecessors) do
    collect(node)
  end
  return ancestors
end

-- The layer of a task is 1 + the largest layer of its predecessors, and a
-- task with none is in layer 1. A task with no command adds no layer: it
-- only joins. A layer waits for the whole layer before it. VS Code waits
-- only for the predecessors, so a graph where a task would wait for a task
-- that it does not need is an error.
-- Example: X needs P and Q, Y needs Q. P and Q are layer 1, and Y in layer
-- 2 would wait for P.
---@param plan vscode_launch.TaskPlan
---@return vscode_launch.TaskPlan[][]? layers nil when the layers cannot be made
---@return string? err
local function plan_layers(plan)
  local predecessors = plan_predecessors(plan)
  local layer_of = {}
  local visiting = {}

  local function layer(node)
    if layer_of[node] then
      return layer_of[node]
    end
    if visiting[node] then
      return nil
    end
    visiting[node] = true
    local deepest = 0
    for _, predecessor in ipairs(predecessors[node]) do
      local predecessor_layer = layer(predecessor)
      if not predecessor_layer then
        return nil
      end
      deepest = math.max(deepest, predecessor_layer)
    end
    visiting[node] = nil
    layer_of[node] = deepest + (node.command and 1 or 0)
    return layer_of[node]
  end

  -- The order of dependsOn inside a layer keeps the line the same in each run.
  local layers = {}
  local _, ordered = plan_subtree(plan)
  for _, node in ipairs(ordered) do
    local node_layer = layer(node)
    if not node_layer then
      return nil, ('task %s: dependsOn has a cycle through %s'):format(plan.label, node.label)
    end
    if node ~= plan and node.command then
      layers[node_layer] = layers[node_layer] or {}
      table.insert(layers[node_layer], node)
    end
  end
  local compact = {}
  for index = 1, #ordered do
    if layers[index] then
      table.insert(compact, layers[index])
    end
  end

  local ancestors = plan_ancestors(predecessors)
  for layer_index, layer_nodes in ipairs(compact) do
    for _, node in ipairs(layer_nodes) do
      for earlier_index = 1, layer_index - 1 do
        for _, earlier in ipairs(compact[earlier_index]) do
          if not ancestors[node][earlier] then
            return nil,
              ('task %s: to run a shared dependency once, %s must wait for %s, which it does not need'):format(
                plan.label,
                node.label,
                earlier.label
              )
          end
        end
      end
    end
  end
  return compact
end

---@param tasks_file vscode_launch.TasksFile
---@param label string
---@param answers table<string, string>? value of each input id, for ${input:ID}
---@param editor vscode_variables.Editor? the window of the start, for ${file}; nil stops ${file}
---@return vscode_launch.TaskPlan? plan, string? err
local function task_plan(tasks_file, label, answers, editor)
  local state = { nodes = {}, shared = false }
  local plan, err = task_plan_of(tasks_file, label, {}, state, answers, editor)
  if not plan then
    return nil, err
  end
  if state.shared then
    plan.layers, err = plan_layers(plan)
    if not plan.layers then
      return nil, err
    end
  end
  return plan
end

-- The line of a task, after the lines of its dependencies.
---@param plan vscode_launch.TaskPlan
---@return string
local function plan_line(plan)
  local own_line = plan.command and command_line(plan.command)
  if plan.layers then
    local layer_lines = vim.tbl_map(function(layer)
      return parallel_line(vim.tbl_map(function(node)
        return command_line(node.command)
      end, layer))
    end, plan.layers)
    local before = table.concat(layer_lines, ' && ')
    return own_line and before .. ' && ' .. own_line or before
  end
  if #plan.dependencies == 0 then
    -- A task with no command has dependencies, or the plan would reject it.
    return own_line --[[@as string]]
  end
  local lines = vim.tbl_map(plan_line, plan.dependencies)
  local before
  if plan.sequence then
    before = table.concat(
      vim.tbl_map(function(line)
        return ('( %s )'):format(line)
      end, lines),
      ' && '
    )
  else
    before = parallel_line(lines)
  end
  return own_line and before .. ' && ' .. own_line or before
end

---@param tasks_file vscode_launch.TasksFile
---@param label string
---@return string? line, string? err
local function task_line(tasks_file, label)
  -- vtask has no window, so ${file} and the other editor variables stop the
  -- task.
  local plan, err = task_plan(tasks_file, label)
  if not plan then
    return nil, err
  end
  return plan_line(plan)
end

---@param root string
---@return vscode_launch.TasksFile? tasks_file nil when the file does not exist
---@return string? err
local function read_tasks(root)
  local data, err = read_json(root, TASKS_FILE)
  if err then
    return nil, err
  end
  if not data then
    return nil
  end

  if data.version == LEGACY_VERSION then
    return nil, ('%s: version %s is not supported, only 2.0.0'):format(TASKS_FILE, LEGACY_VERSION)
  end
  local raw_tasks = data.tasks or {}
  if not vim.islist(raw_tasks) then
    return nil, TASKS_FILE .. ': tasks must be an array'
  end
  local globals
  globals, err = command_config(data, TASKS_FILE .. ': ')
  if err then
    return nil, err
  end
  fill_defaults(globals)
  local file_matchers = is_matcher_set(data.problemMatcher) and data.problemMatcher or nil
  local inherited_matchers = global_matchers(data, file_matchers)

  ---@type vscode_launch.TasksFile
  local tasks_file = { root = root, by_label = {}, labels = {} }
  tasks_file.inputs, tasks_file.inputs_err = variables.parse_inputs(data.inputs, TASKS_FILE)
  local has_custom_task = false
  for _, raw in ipairs(raw_tasks) do
    if is_object(raw) then
      drop_nulls(raw)
      -- taskName is the label field of the old format.
      local label = type(raw.label) == 'string' and raw.label
        or type(raw.taskName) == 'string' and raw.taskName
        or nil
      if label and tasks_file.by_label[label] then
        tasks_file.duplicate = tasks_file.duplicate or label
      elseif label then
        local task = parse_task(raw, label, globals, inherited_matchers)
        tasks_file.by_label[label] = task
        -- VS Code keeps a task of an extension apart from the custom tasks.
        has_custom_task = has_custom_task or not (task.ignored or task.is_extension)
        -- A task with hide runs by its label but is not in the picker.
        if not (task.ignored or task.is_hidden) then
          table.insert(tasks_file.labels, label)
        end
      end
    end
  end
  if not has_custom_task and globals and has_command(globals) then
    local task = global_task(data, globals, file_matchers)
    tasks_file.by_label[task.label] = task
    table.insert(tasks_file.labels, task.label)
  end
  return tasks_file
end

-- A label names one task. With two, a pick of the second runs the first.
---@param label string
---@return string err
local function duplicate_label_error(label)
  return ('task %s is in %s more than once'):format(label, TASKS_FILE)
end

---@param root string
---@return vscode_launch.TasksFile? tasks_file, string? err
local function required_tasks(root)
  local tasks_file, err = read_tasks(root)
  if err then
    return nil, err
  end
  if not tasks_file then
    return nil, ('no %s/%s in %s'):format(VSCODE_DIR, TASKS_FILE, root)
  end

  if tasks_file.duplicate then
    return nil, duplicate_label_error(tasks_file.duplicate)
  end
  return tasks_file
end

-- Each string in value, at any depth.
---@param value any
---@param found string[]
---@return string[] found
local function strings_in(value, found)
  if type(value) == 'string' then
    table.insert(found, value)
  elseif type(value) == 'table' then
    for _, item in pairs(value) do
      strings_in(item, found)
    end
  end
  return found
end

-- The strings of a command that this file expands. A key and the quoting
-- are not expanded.
---@param command vscode_launch.Command
---@return string[]
local function expanded_strings(command)
  local options = command.options or {}
  local shell_options = options.shell or {}
  local found = {}
  for _, value in ipairs({ command.name, command.args, options.cwd, options.env }) do
    strings_in(value, found)
  end
  strings_in(shell_options.executable, found)
  strings_in(shell_options.args, found)
  return found
end

-- The ids of the task with label and of its dependsOn tasks, in that order,
-- once each. A label that tasks.json does not have adds none: the plan
-- reports it.
---@param tasks_file vscode_launch.TasksFile
---@param label string
---@param ids string[]
---@param visited table<string, true>
---@return string[] ids
local function input_ids_of(tasks_file, label, ids, visited)
  local task = tasks_file.by_label[label]
  if not task or visited[label] then
    return ids
  end
  visited[label] = true
  for _, text in ipairs(task.command and expanded_strings(task.command) or {}) do
    for _, id in ipairs(variables.input_ids(text)) do
      if not vim.tbl_contains(ids, id) then
        table.insert(ids, id)
      end
    end
  end
  for _, dependency in ipairs(task.depends_on or {}) do
    input_ids_of(tasks_file, dependency, ids, visited)
  end
  return ids
end

M.TASKS_FILE = TASKS_FILE
M.TASK_TYPE = TASK_TYPE
M.QUOTING = QUOTING
M.DEFAULT_CWD = DEFAULT_CWD
M.SYSNAME = platform.SYSNAME
M.task_plan = task_plan
M.task_line = task_line
M.required_tasks = required_tasks
M.duplicate_label_error = duplicate_label_error
M.input_ids_of = input_ids_of
M.strings_in = strings_in
M.command_value = command_value
M.has_command = has_command
M.program_of = program_of
M.read = read_tasks

return M

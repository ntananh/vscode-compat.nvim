# vscode-compat.nvim

vscode-compat.nvim runs the `.vscode/tasks.json` and `.vscode/launch.json`
files of a project in Neovim. Tasks run in
[overseer.nvim](https://github.com/stevearc/overseer.nvim). Launch
configurations run in [nvim-dap](https://github.com/mfussenegger/nvim-dap).
The plugin follows the rules of VS Code. The Lua namespace is
`vscode_compat`.

## What it does

* Reads both files with the rules of the VS Code source: comments,
  trailing commas, variables, `dependsOn`, and the `windows`, `osx` and
  `linux` blocks.
* Runs a task with its `dependsOn` first, then its command in its shell,
  with `options.cwd` and `options.env`.
* Lists the configurations and compounds of `launch.json` in the nvim-dap
  picker, with `preLaunchTask`, `postDebugTask` and `serverReadyAction`.
* Adds `:VscodeValidate`, which lists the problems of both files in the
  quickfix list.

The plugin sets no key maps. The keys in this file are an example.

## Requirements and tested versions

The plugin needs these plugins:

* overseer.nvim
* nvim-dap
* nvim-dap-python, for Python configurations

Only the versions in this table are known to work:

| Part            | Tested version            |
| --------------- | ------------------------- |
| Neovim          | 0.12.6                    |
| overseer.nvim   | v2.1.0 (commit `95b1099`) |
| nvim-dap        | commit `cfa2d58`          |
| nvim-dap-python | commit `1808458`          |
| lazy.nvim       | commit `85c7ff3`          |

The lazy.nvim commit is the one in the fresh test harness
(`tests/fresh/init.lua`). Overseer is pinned to v2.1.0.

The minimum Neovim version of Overseer (0.11) does not mean that this
plugin supports Neovim 0.11. This plugin is tested only on the versions in
the table. A newer or older version can work, but nobody has checked it.

## Install

The install recipe is `tests/fresh/init.lua`. A user config must do each
step below.

1. Set `dap = false` in the Overseer opts. Overseer v2.1.0 has its own
   `preLaunchTask` hook, and it is on by default. With both hooks on, each
   task runs twice. See "Conflict with the native Overseer hooks".
2. Set `disable_template_modules = { 'overseer.template.vscode' }` in the
   Overseer opts. Without it, Overseer reads `tasks.json` too, and each
   task shows twice.
3. Call `require('vscode_compat.integration.overseer').setup(overseer)`
   after `overseer.setup(opts)`.
4. Make nvim-dap lazy. With no `keys`, `cmd` or `event`, lazy.nvim loads
   nvim-dap at startup, and its config then loads the file reader at each
   start.
5. Call `require('vscode_compat.integration.dap').setup(dap)` in the
   nvim-dap config.
6. Register the debug adapters that your launch configurations use.

The plugin has no remote yet. The `dir` line below points to a local
checkout. Change this line when the repo is published.

```lua
local JS_DEBUG_TYPES = { node = 'pwa-node', chrome = 'pwa-chrome' }

return {
  {
    -- Change this line when the repo is published.
    dir = '~/path/to/vscode-compat.nvim',
    name = 'vscode-compat.nvim',
    -- plugin/vscode_compat.lua makes :VscodeValidate at startup. It loads
    -- no other module.
    lazy = false,
  },
  {
    'stevearc/overseer.nvim',
    tag = 'v2.1.0',
    cmd = { 'OverseerRun', 'OverseerToggle' },
    opts = {
      disable_template_modules = { 'overseer.template.vscode' },
      dap = false,
    },
    config = function(_, opts)
      local overseer = require('overseer')
      overseer.setup(opts)
      require('vscode_compat.integration.overseer').setup(overseer)
    end,
  },
  {
    'mfussenegger/nvim-dap',
    lazy = true,
    dependencies = { 'mfussenegger/nvim-dap-python' },
    config = function()
      local dap = require('dap')

      -- dap-python registers the adapters python and debugpy.
      require('dap-python').setup('/path/to/debugpy-adapter')

      -- js-debug: server adapters for pwa-node and pwa-chrome.
      local server = {
        type = 'server',
        host = '127.0.0.1',
        port = '${port}',
        executable = {
          command = '/path/to/js-debug-adapter',
          args = { '${port}', '127.0.0.1' },
        },
      }
      for _, js_debug_type in pairs(JS_DEBUG_TYPES) do
        dap.adapters[js_debug_type] = server
      end
      -- A launch.json written for VS Code has the types node and chrome.
      -- VS Code changes them to the js-debug types before it sends the
      -- config. The js-debug server disconnects on the old names.
      for vscode_type, js_debug_type in pairs(JS_DEBUG_TYPES) do
        dap.adapters[vscode_type] = vim.tbl_extend('force', server, {
          enrich_config = function(config, on_config)
            on_config(vim.tbl_extend('force', config, { type = js_debug_type }))
          end,
        })
      end

      require('vscode_compat.integration.dap').setup(dap)
    end,
  },
}
```

Replace `/path/to/debugpy-adapter` and `/path/to/js-debug-adapter` with
your own executables. A Java configuration needs the `java` adapter of
your Java setup (for example jdtls). The plugin does not register it.

## Usage

### Command

`:VscodeValidate` lists the problems of the nearest `.vscode/tasks.json`
and `.vscode/launch.json` in the quickfix list. It also lists each
`${env:NAME}` that is not set.

* For `launch.json`, it checks each configuration and compound as a start
  does.
* It does not check a background `preLaunchTask` for its `endsPattern` or
  its `dependsOn`.
* It does not load nvim-dap, so it does not check the debug adapters.
* `:VscodeValidate!` also checks that nvim-dap has the adapter of each
  configuration. A start always checks the adapter before the
  `preLaunchTask`, so a Java build does not run when jdtls has not
  registered the `java` adapter yet.
* A `${env:NAME}` in a `windows`, `osx` or `linux` block is checked on all
  systems.

`:OverseerRun` lists the tasks of `tasks.json` too. It cannot ask for
`${input:...}`. Use the `pick` function below for those tasks.

### Functions and example keys

The module `vscode_compat.integration.overseer` has these functions:

* `run(root, label, answers)` starts the task `label` of the project at
  `root`. It returns the Overseer task, or `nil` and an error.
* `start(root, label, done)` asks for the `${input:...}` values, then
  starts the task as `run` does.
* `run_last(done)` starts the last task again. It reads the file again and
  asks the inputs again.
* `pick()` asks for a task of the nearest `tasks.json` and starts it.
* `rerun()` is `run_last` with a notice when it cannot start.

The plugin sets no keys. This is an example config. It goes in the
Overseer spec of the install section.

```lua
keys = {
  {
    '<leader>rr',
    function()
      require('vscode_compat.integration.overseer').pick()
    end,
    desc = 'Run a task of tasks.json',
  },
  {
    '<leader>rl',
    function()
      require('vscode_compat.integration.overseer').rerun()
    end,
    desc = 'Run the last task again',
  },
  { '<leader>ro', '<cmd>OverseerToggle<cr>', desc = 'Show or hide the task list' },
},
```

### Task keys

The plugin reads `tasks.json` by the rules of the VS Code source:

* Only `shell` and `process` tasks run. A `shell` task runs in
  `$SHELL -c` (`-l` for bash, zsh and fish on macOS), or in
  `options.shell`. The args get the quotes of that shell, and
  `{value, quoting}` sets them. A task with no `type` is a process.
* `command` can be a string or an array of strings. With `args`, VS Code
  quotes an array command as one word.
* The `osx` or `linux` block replaces the fields of the task on that OS.
  Its env names replace the same names.
* The `command`, `args`, `type` and `options` at the top of the file fill
  a task that does not set them. A task `env` replaces the top `env`. It
  does not merge with it. A relative `cwd` is from the project root.
* `dependsOn` runs the dependencies first, in parallel or with
  `"dependsOrder": "sequence"` one after the other. A failed dependency
  stops the task.
* A task that two `dependsOn` paths reach runs once. When no task is
  shared, each task waits only for its own dependencies. When a task is
  shared, the tasks run in layers: a task with no dependency is in layer
  1, and any other task is in the layer after the last layer of its
  dependencies. In a sequence, a task also waits for the one before it.
  The tasks of a layer run in parallel, and the layers run one after the
  other. If a task of a layer fails, the next layers do not run. A layer
  must not add a wait that VS Code does not have. A graph where a task
  would wait for a task that it does not need is an error, before any
  task runs. Example: `backend` needs `slow` and `infra`, and `frontend`
  needs only `infra`. One run of `infra` puts `frontend` in the layer after
  `slow`, so the task stops with the reason.
* A task with `"hide": true` is not in the picker, but runs by its label
  and as a dependency.
* Variables: `${workspaceFolder}`, `${workspaceFolderBasename}`,
  `${env:NAME}`, `${userHome}`, `${cwd}`, `${pathSeparator}` and `${/}`.
  As in VS Code, a name that VS Code does not know, such as `${HOME}`,
  stays for the shell.
* These stop the task, because they need the VS Code editor: a task type
  of an extension, a dependency that is missing, in a cycle, of an
  extension or with `isBackground`, a variable such as `${file}`,
  `${input:...}` or `${command:...}`, and the `0.1.0` format. Two tasks
  with the same label also stop it.
* A `null` field counts as a missing one. A trailing comma is allowed, as
  in VS Code.

A task that cannot run does not start, and the error tells why.

A task with `isBackground` runs until you stop it. To stop at code that
runs at startup, the task makes the app wait for the debugger:
`suspend=y` in the JDWP agent, `--debug-jvm` for Gradle,
`--wait-for-client` for debugpy, `--inspect-brk` for Node.

## Trust and NVIM_APPNAME

The plugin reads `tasks.json` and `launch.json` only after you trust them,
because a task runs shell commands. It reads each file with `vim.secure`.

1. Open the file in nvim.
2. Run `:trust`.

A changed file needs `:trust` again. An untrusted file gives the error
"not trusted. Open it and run :trust to allow it".

The trust store is under `stdpath('state')`. It follows `NVIM_APPNAME`.
A file that you trust with one `NVIM_APPNAME` is not trusted with another.

## vtask companion CLI

`vtask` is a CLI that runs a task of `.vscode/tasks.json` in a terminal.
It uses the reader of this plugin, so a task runs the same in nvim, in
`vtask` and in VS Code. `vtask` is not in this repo. It lives in the
dotfiles of the author.

`vtask` finds the plugin in this order:

1. The folder in `VSCODE_COMPAT_DIR`. When this variable is set and the
   folder has no plugin, `vtask` fails. It does not use another copy.
2. The lazy.nvim install for `NVIM_APPNAME`:
   `$XDG_DATA_HOME/$NVIM_APPNAME/lazy/vscode-compat.nvim`.
3. The dev checkout.

`vtask` reads the file through nvim, so the trust of nvim applies. Run
`vtask` with the same `NVIM_APPNAME` as your editor. Then it uses the
same trust store, and a file that you trusted in nvim runs in `vtask`.

## Debug sessions

nvim-dap lists the configurations of nvim and of the project's
`.vscode/launch.json` together. The plugin reads `launch.json` again each
time you pick a configuration. The configuration runs as in VS Code:

* `preLaunchTask` runs in Overseer first. The debug session does not
  start if the task fails, is stopped, or runs for more than 10 minutes.
  The 10 minutes are fixed (`PRE_LAUNCH_TIMEOUT_MS` in
  `lua/vscode_compat/integration/dap_bridge.lua`). The plugin stops the
  task at the limit. VS Code waits with no limit. A background task
  (`isBackground`) is ready when a line matches `background.endsPattern`
  of its `problemMatcher`. Without that pattern, or with `dependsOn`, the
  configuration does not start. A background task that ends with exit code
  0 before a line matched stops the session with "preLaunchTask X ended
  before its endsPattern matched". This is not the same as in VS Code,
  which starts the session in this case, because the end of the task makes
  it inactive.
* `postDebugTask` runs once, when the session ends. It asks for its
  `${input:...}` values.
* A restart is not the same as in VS Code, which runs `postDebugTask` and
  then `preLaunchTask`. When the adapter restarts in place, no task runs.
  When it cannot, the session ends and its `postDebugTask` runs, but the
  new session runs no `preLaunchTask` and gets no `postDebugTask`.
* The plugin runs `preLaunchTask` and `postDebugTask` with its own bridge
  (`lua/vscode_compat/integration/dap_bridge.lua`), and Overseer has
  `dap = false`. The bridge is temporary, so it holds only these two
  tasks. The input prompts and the `serverReadyAction` watcher do not need
  it, and a config with no task does not load it.
* `${input:...}` asks for the value. `${env:...}`, `${file}` and the other
  variables of VS Code are expanded. A variable that nvim cannot expand
  stops the start with a message.
* `envFile` works for Java and Python, with the parser of the VS Code
  extension. For Python, `cwd` and `envFile` default to the project folder
  and its `.env`, as in VS Code.
* `serverReadyAction` opens the URL, starts a browser session in Chrome,
  or starts a configuration, when the program writes the pattern to the
  debug console. Output to `integratedTerminal` is not seen. As in VS
  Code, each output event is matched alone, so a pattern split across two
  events does not match.
* `compounds` are in the list too. The compound `preLaunchTask` runs once,
  then each configuration starts with its own tasks. A task that already
  runs for another configuration is not started again: the configuration
  waits for it. With `stopAll`, a session that you stop stops the others.
  A program that ends by itself does not. A restart of a session also
  stops them when the adapter cannot restart in place. `run_last` after a
  compound has ended starts the whole compound again. While members still
  run, it can start the compound a second time.

## Conflict with the native Overseer hooks

Overseer v2.1.0 has its own `preLaunchTask` and `postDebugTask` hooks. They
are on by default (`dap = true`). If they are on with the bridge, each task
runs twice. The plugin checks for this and does not run its bridge when the
native hooks are on. The check looks for the Overseer listeners `on_config`
and `after.event_terminated` in nvim-dap.

When the native hooks are on at setup:

* `require('vscode_compat.integration.dap').setup(dap)` shows an error
  notice and does not register the bridge listeners. The notice tells you
  to set `dap = false` in the Overseer opts.
* A launch configuration with a `preLaunchTask` or a `postDebugTask` is
  refused at its start, and no task runs. A compound with a
  `preLaunchTask` is refused too. The error tells you to set `dap = false`
  and, when the bridge was not enabled at setup, to restart nvim.
* A configuration with no task still works, because it needs no bridge.
  The launch.json picker stays in place.

The plugin checks again at each start, because Overseer can turn its hook
on after setup:

* If the hook goes on after setup, a configuration with a task is refused
  as above.
* If the hook goes on after the configuration is prepared and before the
  session starts, the plugin does not attach the `postDebugTask`. It shows
  an error notice. The `preLaunchTask` ran before this check, so it may
  have run twice.
* If the hook was on at setup and goes off later, the bridge listeners are
  not registered, so a configuration with a task is still refused. Restart
  nvim to enable the bridge.

The fix is `dap = false` in the Overseer opts, then a restart of nvim.
The spec `tests/integration/vscode_bridge_conflict_spec.lua` checks this
behavior.

## Known limits and unsupported features

* `debugWithEdge` and `openIntegratedBrowser` in `serverReadyAction` are
  not supported.
* A `folder` entry in a compound (multi-root workspace) is not supported.
* `${input:...}` in a task does not work in `:OverseerRun`. Use `pick`.
* A background `preLaunchTask` needs `background.endsPattern`. It cannot
  have `dependsOn`.
* A background `preLaunchTask` that ends with exit code 0 before the
  pattern matched stops the session. VS Code starts it.
* A restart does not run the tasks as in VS Code (see "Debug sessions").
* The `preLaunchTask` limit of 10 minutes is fixed.
* Output to `integratedTerminal` is not seen by `serverReadyAction`.
* The task types of extensions, `isBackground` dependencies, and the
  `0.1.0` format of `tasks.json` are not supported.

## Removing the bridge

The bridge exists because Overseer's native hook at v2.1.0 fails 5 of the
9 required items. The items are:

1. A missing `preLaunchTask` aborts with a message. Overseer fails.
2. A failed `preLaunchTask` aborts with a message. Overseer passes.
3. A cancelled `preLaunchTask` aborts with a message. Overseer passes.
4. A hung `preLaunchTask` ends with a timeout. Overseer fails: it waits
   with no limit.
5. The `preLaunchTask` comes from the workspace of the config. Overseer
   fails: the task comes from the folder of the focused buffer.
6. The `preLaunchTask` comes from the `vscode_compat` provider. Overseer
   passes.
7. The nvim-dap `launch.json` decoder accepts JSON5. Overseer passes.
8. Each session runs its own `postDebugTask`. Overseer fails: a second
   session replaces the `postDebugTask` of the first.
9. A `postDebugTask` runs at most once per session. Overseer fails: it can
   run more than once.

The spec `tests/integration/vscode_native_dap_gate_spec.lua` runs the 9
items on Overseer's hook and asserts the result of v2.1.0. Run it after
each Overseer upgrade. It fails when an item changes. When all 9 pass,
remove the bridge and set `dap = true`.

Notes on the gate:

* Items 8 and 9 end two sessions one after the other and read the log
  after each end, so each session must run its own `postDebugTask` once.
* The hung task of item 4 never exits, so only a timeout ends it. The wait
  of item 4 is 2000 ms. To set it, use the variable
  `VSCODE_GATE_HANG_WAIT_MS`.
* The spec fails when the source of the native hook has a timer word and
  the variable is not set, because a short wait cannot decide item 4 then.
  To check a native timeout, run the gate with the variable set to the
  timeout plus a margin.

## Development and tests

The specs run headless. Each spec runs in its own nvim process.

```sh
tests/run.sh [name ...]
```

* `name` is a spec, for example `vscode_launch_spec`. With no name, all
  specs run. A spec name is unique in all folders of `tests/`.
* `NVIM_APPNAME` is the config under test. The default is `nvim`.
* `SPEC_JOBS` is the number of specs that run at the same time. The default
  is the CPU count.
* `SPEC_SKIP_FAILS=1` makes a skipped spec fail the run. Use it for a
  release check, where a skip leaves the release unverified.

`tests/fresh/run.sh` runs the specs against `tests/fresh/init.lua`, a
config with only this plugin, Overseer, nvim-dap and nvim-dap-python at
their pins. It reads and writes nothing of your config, data or state. It
checks that each plugin is at its pin.

```sh
tests/fresh/run.sh [name ...]
```

Env:

* `VSCODE_COMPAT_DEBUGPY_ADAPTER`: the debugpy-adapter executable
  (required).
* `VSCODE_COMPAT_JS_DEBUG_ADAPTER`: the js-debug-adapter executable
  (required).
* `VSCODE_COMPAT_PLUGIN_DIR`: the plugin to test. The default is this repo.
* `VSCODE_COMPAT_FRESH_HOME`: the data, state and cache of the fresh
  config. The default is a new temp folder.
* `SPEC_JOBS` and `SPEC_SKIP_FAILS`: as for `tests/run.sh`.

`tests/release.sh <ref>` verifies a release candidate. It tests the commit
of `<ref>` (a branch, tag or commit), not the working tree. Run it from a
normal terminal: the specs need network (plugin install, pip, npm) and
Chrome. It does two gates:

* Gate 2, clean install: the commit installs in a new config and runs the
  `.vscode` files of the specs.
* Gate 3, end to end: all specs of the commit (task, Python compound,
  Chrome TSX, Next.js) and the tests of the `vtask` CLI. A skip fails the
  run.

Env, all required (a missing one fails the run):

* `VSCODE_COMPAT_DEBUGPY_ADAPTER`: the debugpy-adapter executable.
* `VSCODE_COMPAT_JS_DEBUG_ADAPTER`: the js-debug-adapter executable.
* `VSCODE_COMPAT_TSC`: the `tsc` file that the Chrome TSX spec runs.
* `VSCODE_NEXT_NODE_MODULES`: the `node_modules` folder that holds `next`.
* `VSCODE_COMPAT_VTASK_REPO`: the dotfiles repo that holds
  `scripts/vtask`.

Env, optional:

* `VSCODE_COMPAT_CHROME`: the Chrome app. The default is
  `/Applications/Google Chrome.app`.
* `SPEC_JOBS`: as for `tests/run.sh`.

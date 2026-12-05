# Development guide

This guide is for a change to the plugin. The user manual is `README.md`
and `doc/vscode-compat.txt` (`:help vscode-compat`).

## Layout

```
plugin/vscode_compat.lua      startup: makes :VscodeValidate, loads nothing else
lua/vscode_compat/
  init.lua                    entry of the task reader (also used by vtask)
  loader.lua                  reads a .vscode JSON file after :trust
  workspace.lua               finds the folder that holds .vscode
  platform.lua                the OS and its windows/osx/linux block
  variables.lua               ${...} expansion and ${input:...} prompts
  tasks.lua                   tasks.json into the form that VS Code keeps
  launch.lua                  launch.json into the form that VS Code keeps
  validation.lua              the problems of both files, with their lines
  regex.lua                   JS regex of a problem matcher into a Vim regex
  dotenv.lua                  envFile parsers
  adapters/                   launch config to nvim-dap config, per type
  integration/
    overseer.lua              runs tasks in overseer.nvim
    dap.lua                   launch configs and compounds in nvim-dap
    dap_bridge.lua            preLaunchTask and postDebugTask (temporary)
    server_ready.lua          serverReadyAction
    validate.lua              :VscodeValidate
    wait.lua                  waits in a coroutine for an async start
```

Rules of the layout:

* The modules outside `integration/` do not require Overseer, nvim-dap or
  an `integration/` module. They read and check the files only, so `vtask`
  and `:VscodeValidate` can use them with no task runner.
* Only `integration/` talks to Overseer and nvim-dap.
* Startup loads only `plugin/vscode_compat.lua`. A module loads when a
  command, a key or a debug session needs it.
* `dap_bridge.lua` is temporary. Nothing new may depend on it. See
  "Removing the bridge" in the README.

## Rules for a change

* Follow the VS Code source, not the VS Code docs. When a module copies a
  rule of VS Code or of an extension, its comment names the repo, the
  commit and the line, as `adapters/java.lua` and `dotenv.lua` do.
* A task or a configuration that cannot run keeps the reason in its `err`
  field and does not start. Never start it with a guess.
* Read a `.vscode` file only through `loader.lua`, so the `:trust` check
  applies.
* A difference from VS Code goes in "Known limits" of the README and of
  `doc/vscode-compat.txt`.

## Style

Format with [StyLua](https://github.com/JohnnyMorganz/StyLua). The config
is `.stylua.toml` (2 spaces, 100 columns, single quotes).

```sh
stylua --check lua plugin tests
```

## Tests

### Run

`README.md`, section "Development and tests", lists the commands and their
env vars:

* `tests/run.sh [name ...]` runs the specs against the config of
  `NVIM_APPNAME`. That config must load this plugin.
* `tests/fresh/run.sh [name ...]` runs them in a new config with only this
  plugin and its pinned dependencies.
* `tests/release.sh <ref>` is the release check (see "Release").

### Write a spec

* A spec is a Lua file whose name ends in `_spec.lua`. The name must be
  unique in all folders of `tests/`, because `run.sh` finds a spec by its
  name.
* Put a spec that needs no Overseer and no nvim-dap in `tests/vscode/`.
  Put a spec that needs them in `tests/integration/`. Fixture files go in
  `tests/fixtures/`.
* Each spec runs in its own headless nvim. It passes when it ends with no
  error. Use `assert` with a message that names the case.
* Start the file with a comment that says why the behavior matters, not
  only what the spec does.
* `tests/helpers.lua` has the common helpers:
  * `wait_for(pred, timeout_ms, msg)` waits for a condition.
  * `skip(reason)` stops a spec when a tool that it needs is not here. The
    run shows SKIP and not PASS, because a skipped spec verified nothing.
  * `edit(path)` opens a file and returns its buffer.
  * `trust(path)` trusts a file, as `:trust` does. A headless nvim cannot
    answer the trust prompt.
* `tests/dap_helpers.lua` has the helpers for debug sessions, for example
  `wait_stopped`, `evaluate` and `end_session`.
* A spec that measures time has the line `-- run.sh: run alone`. It then
  runs after the other specs, alone.
* A bug fix starts with a spec that fails. Then the fix makes it pass.

### Pins

The tested versions are in four places. A change of a pin changes all of
them:

1. `tests/fresh/init.lua`, the constants at the top.
2. `tests/fresh/run.sh`, the `PINS` list.
3. `README.md`, "Requirements and tested versions" and the install recipe.
4. `doc/vscode-compat.txt`, `vscode-compat-requirements` and
   `vscode-compat-install`.

### The native Overseer gate

`tests/integration/vscode_native_dap_gate_spec.lua` runs the 9 items of
"Removing the bridge" on the native hook of Overseer. Run it after each
Overseer upgrade. The hung task of item 4 waits 2000 ms. When the native
hook has a timeout, set `VSCODE_GATE_HANG_WAIT_MS` to that timeout plus a
margin.

## Docs

`README.md` and `doc/vscode-compat.txt` hold the same user manual. A change
of behavior changes both. `tests/vscode/vscode_help_spec.lua` builds the
help tags and fails on a duplicate tag, a link to a missing tag, or a line
wider than 78 columns.

## Release

1. Commit all changes. The release check tests a commit, not the working
   tree.
2. Run the release check from a normal terminal, because it needs network
   and Chrome. The env vars are in the README.

   ```sh
   tests/release.sh <ref>
   ```

   It must end with `<sha> verified with vtask <sha>`. A skipped spec fails
   the run.
3. Tag a release candidate on the verified commit and push it:

   ```sh
   git tag -a v0.2.0-rc.1 -m "v0.2.0-rc.1" <sha>
   git push origin main v0.2.0-rc.1
   ```

4. Install the candidate in a real config and check that it loads.
5. Tag the release on the same commit, push it, and make the GitHub
   release:

   ```sh
   git tag -a v0.2.0 -m "v0.2.0" <sha>
   git push origin v0.2.0
   gh release create v0.2.0 --verify-tag --title v0.2.0 --notes-file <notes>
   ```

Make the tag only after the last commit. A commit after the check needs
the check again, unless it changes no file that the plugin or the specs
load.

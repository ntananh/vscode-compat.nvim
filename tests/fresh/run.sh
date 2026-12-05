#!/usr/bin/env bash
#
# Runs the specs against tests/fresh/init.lua: a config with only this
# plugin, Overseer, nvim-dap and nvim-dap-python at their pins. Nothing of
# the user config, data or state is read or written.
#
# Usage: tests/fresh/run.sh [name ...]
# Args:
#   name - as for tests/run.sh
# Env:
#   VSCODE_COMPAT_DEBUGPY_ADAPTER  - debugpy-adapter executable (required)
#   VSCODE_COMPAT_JS_DEBUG_ADAPTER - js-debug-adapter executable (required)
#   VSCODE_COMPAT_PLUGIN_DIR - plugin to test (default: this repo)
#   VSCODE_COMPAT_FRESH_HOME - data, state and cache of the fresh config
#                              (default: a new temp folder)
#   SPEC_JOBS, SPEC_SKIP_FAILS - as for tests/run.sh
set -euo pipefail

FRESH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly FRESH_DIR
TESTS_DIR="$(dirname "${FRESH_DIR}")"
readonly TESTS_DIR
readonly APP_NAME="fresh"
# Must match the pins in init.lua.
readonly PINS=(
  "lazy.nvim 85c7ff3"
  "overseer.nvim 95b1099"
  "nvim-dap cfa2d58"
  "nvim-dap-python 1808458"
)

# Fail closed: with no adapter the debug specs fail late and unclear.
check_adapter() {
  local name="$1"
  local path="${!name:-}"
  if [[ -z "${path}" || ! -x "${path}" ]]; then
    echo "fresh/run.sh: ${name} must name an executable, not '${path}'" >&2
    return 1
  fi
}

check_pins() {
  local lazy_root="$1"
  local pin name commit head
  for pin in "${PINS[@]}"; do
    read -r name commit <<<"${pin}"
    head="$(git -C "${lazy_root}/${name}" rev-parse HEAD 2>/dev/null || true)"
    if [[ "${head}" != "${commit}"* ]]; then
      echo "fresh/run.sh: ${name} is at '${head}', not at the pin ${commit}" >&2
      return 1
    fi
  done
}

main() {
  check_adapter VSCODE_COMPAT_DEBUGPY_ADAPTER
  check_adapter VSCODE_COMPAT_JS_DEBUG_ADAPTER

  local fresh_home="${VSCODE_COMPAT_FRESH_HOME:-}"
  if [[ -z "${fresh_home}" ]]; then
    fresh_home="$(mktemp -d "${TMPDIR:-/tmp}/vscode-compat-fresh.XXXXXX")"
  fi

  export VSCODE_COMPAT_PLUGIN_DIR="${VSCODE_COMPAT_PLUGIN_DIR:-$(dirname "${TESTS_DIR}")}"
  export NVIM_APPNAME="${APP_NAME}"
  export XDG_CONFIG_HOME="${TESTS_DIR}"
  export XDG_DATA_HOME="${fresh_home}/data"
  export XDG_STATE_HOME="${fresh_home}/state"
  export XDG_CACHE_HOME="${fresh_home}/cache"
  echo "fresh/run.sh: plugin ${VSCODE_COMPAT_PLUGIN_DIR}, home ${fresh_home}" >&2

  # One install before the specs: specs start in parallel and would clone
  # the same plugins at the same time.
  nvim --headless -i NONE '+Lazy! install' '+qa'
  check_pins "${XDG_DATA_HOME}/${APP_NAME}/lazy"

  "${TESTS_DIR}/run.sh" "$@"
}

main "$@"

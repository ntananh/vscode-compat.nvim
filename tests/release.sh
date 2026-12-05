#!/usr/bin/env bash
#
# Verifies a release candidate. Run it from a normal terminal: the specs need
# network (plugin install, pip, npm) and Chrome. It tests the commit of <ref>,
# not the working tree, so a local edit cannot change the result.
#
# Gate 2, clean install: the commit installs in a new config (tests/fresh)
# and runs the .vscode files of the specs.
# Gate 3, end to end: all specs of the commit (task, Python compound, Chrome
# TSX, Next.js) and the tests of the vtask CLI. A skip leaves the release
# unverified, so a skip fails the run (SPEC_SKIP_FAILS=1).
# Gate 2 and the specs of gate 3 are one run of tests/fresh/run.sh: it
# installs first, then runs each spec. A clean install and the full run are
# so proved by the same pins.
#
# Usage: tests/release.sh <ref>
# Args:
#   ref - branch, tag or commit of this repo
# Env (all required, a missing one fails the run):
#   VSCODE_COMPAT_DEBUGPY_ADAPTER  - debugpy-adapter executable
#   VSCODE_COMPAT_JS_DEBUG_ADAPTER - js-debug-adapter executable
#   VSCODE_COMPAT_TSC              - tsc file that the Chrome TSX spec runs
#   VSCODE_NEXT_NODE_MODULES       - node_modules that holds next
#   VSCODE_COMPAT_VTASK_REPO       - dotfiles repo that holds scripts/vtask
# Env (optional):
#   VSCODE_COMPAT_CHROME - Chrome app (default: /Applications/Google Chrome.app)
#   SPEC_JOBS            - as for tests/run.sh
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly TESTS_DIR
REPO_DIR="$(dirname "${TESTS_DIR}")"
readonly REPO_DIR
readonly DEFAULT_CHROME_APP="/Applications/Google Chrome.app"
readonly VTASK_TEST_FILE="scripts/tests/vtask_test.py"
readonly VTASK_TEST_MODULE="scripts.tests.vtask_test"
readonly NEXT_PACKAGE_FILE="next/package.json"
readonly SHA_LENGTH=12

log() {
  echo "release.sh: $*" >&2
}

# Fail closed: a missing tool makes a spec skip or fail late and unclear.
require_command() {
  local name="$1"
  if ! command -v "${name}" >/dev/null 2>&1; then
    log "${name} is not on PATH"
    return 1
  fi
}

require_executable_env() {
  local name="$1"
  local path="${!name:-}"
  if [[ -z "${path}" || ! -x "${path}" ]]; then
    log "${name} must name an executable, not '${path}'"
    return 1
  fi
}

require_file_env() {
  local name="$1"
  local path="${!name:-}"
  if [[ -z "${path}" || ! -f "${path}" ]]; then
    log "${name} must name a readable file, not '${path}'"
    return 1
  fi
}

check_environment() {
  local failed=0
  local command_name
  for command_name in git nvim node npm python3; do
    require_command "${command_name}" || failed=1
  done

  require_executable_env VSCODE_COMPAT_DEBUGPY_ADAPTER || failed=1
  require_executable_env VSCODE_COMPAT_JS_DEBUG_ADAPTER || failed=1
  require_file_env VSCODE_COMPAT_TSC || failed=1

  local chrome_app="${VSCODE_COMPAT_CHROME:-${DEFAULT_CHROME_APP}}"
  if [[ ! -d "${chrome_app}" ]]; then
    log "no Chrome in '${chrome_app}', set VSCODE_COMPAT_CHROME"
    failed=1
  fi

  local next_modules="${VSCODE_NEXT_NODE_MODULES:-}"
  if [[ ! -f "${next_modules}/${NEXT_PACKAGE_FILE}" ]]; then
    log "VSCODE_NEXT_NODE_MODULES must hold ${NEXT_PACKAGE_FILE}, not '${next_modules}'"
    failed=1
  fi

  # The plugin does not depend on the dotfiles, so the vtask repo comes from
  # the env. A skipped CLI check leaves the release unverified.
  local vtask_repo="${VSCODE_COMPAT_VTASK_REPO:-}"
  if [[ ! -f "${vtask_repo}/${VTASK_TEST_FILE}" ]]; then
    log "VSCODE_COMPAT_VTASK_REPO must be a repo that holds ${VTASK_TEST_FILE}, not '${vtask_repo}'"
    log "example: VSCODE_COMPAT_VTASK_REPO=\$HOME/dotfiles tests/release.sh <ref>"
    failed=1
  fi

  return "${failed}"
}

resolve_sha() {
  local ref="$1"
  local sha
  if ! sha="$(git -C "${REPO_DIR}" rev-parse --verify --quiet "${ref}^{commit}")"; then
    log "'${ref}' is not a commit of ${REPO_DIR}"
    return 1
  fi
  echo "${sha}"
}

# A clone and not a worktree: the copy has no link to the working tree, so
# nothing of the working tree reaches it. --no-local copies the objects
# through the pack protocol, so the clone holds only reachable commits.
checkout_commit() {
  local sha="$1"
  local copy_dir="$2"
  git clone --no-local --quiet "${REPO_DIR}" "${copy_dir}"
  if ! git -C "${copy_dir}" checkout --quiet --detach "${sha}"; then
    log "${sha} is not reachable from a branch or tag, so it cannot be copied"
    return 1
  fi
}

remove_temp_root() {
  rm -rf "$1"
}

run_fresh_gate() {
  local copy_dir="$1"
  local fresh_home="$2"
  log "gate 2 and 3: all specs in a clean install"
  # The own fresh home is new, so the install is a real clean install.
  SPEC_SKIP_FAILS=1 \
    VSCODE_COMPAT_PLUGIN_DIR="${copy_dir}" \
    VSCODE_COMPAT_FRESH_HOME="${fresh_home}" \
    "${copy_dir}/tests/fresh/run.sh"
}

run_vtask_gate() {
  local copy_dir="$1"
  log "gate 3: vtask tests in ${VSCODE_COMPAT_VTASK_REPO}"
  (
    cd "${VSCODE_COMPAT_VTASK_REPO}"
    VSCODE_COMPAT_DIR="${copy_dir}" python3 -m unittest "${VTASK_TEST_MODULE}"
  )
}

main() {
  if [[ "$#" -ne 1 || -z "$1" ]]; then
    log "usage: tests/release.sh <ref>"
    return 2
  fi

  local sha
  sha="$(resolve_sha "$1")"
  local short_sha="${sha:0:${SHA_LENGTH}}"
  log "testing ${sha} (ref '$1')"

  check_environment

  local temp_root
  temp_root="$(mktemp -d "${TMPDIR:-/tmp}/vscode-compat-release.XXXXXX")"
  # Expand the path now: the trap runs after main and its locals are gone.
  # shellcheck disable=SC2064
  trap "remove_temp_root $(printf '%q' "${temp_root}")" EXIT

  local copy_dir="${temp_root}/plugin"
  checkout_commit "${sha}" "${copy_dir}"

  # Each gate runs even after a failure, so one run shows every failed gate.
  local failed=0
  run_fresh_gate "${copy_dir}" "${temp_root}/fresh-home" || failed=1
  run_vtask_gate "${copy_dir}" || failed=1

  if [[ "${failed}" -ne 0 ]]; then
    log "${short_sha} NOT verified, a gate failed"
    return 1
  fi
  log "${short_sha} verified"
}

main "$@"

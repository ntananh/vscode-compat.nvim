#!/usr/bin/env bash
#
# Runs the Lua config specs headless against a Neovim config.
# Each spec gets its own nvim process so state never leaks between specs.
# Specs run in parallel: each one has its own temp state and temp project,
# and the jdtls specs wait on a language server most of the time.
#
# Usage: tests/run.sh [name ...]
# Args:
#   name - spec to run, e.g. "smoke" runs smoke_spec.lua in tests/ or in a
#          subfolder. All specs when empty.
# A spec that measures time has the line ALONE_MARKER. It runs after the
# others, alone, as parallel specs share the CPU.
# Env:
#   NVIM_APPNAME - config under test (default: nvim)
#   SPEC_JOBS    - specs that run at the same time (default: CPU count)
#   SPEC_SKIP_FAILS - 1 makes a skipped spec fail the run, for a release
#                     check where a skip leaves the release unverified
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly TESTS_DIR
readonly SPEC_SUFFIX="_spec.lua"
# Must match PASS_MARKER and SKIP_MARKER in runner.lua.
readonly PASS_MARKER="pass"
readonly SKIP_MARKER="skip"
readonly SPEC_JOBS="${SPEC_JOBS:-$(getconf _NPROCESSORS_ONLN)}"
readonly SPEC_SKIP_FAILS="${SPEC_SKIP_FAILS:-0}"
readonly POLL_SECONDS=0.1
readonly ALONE_MARKER="-- run.sh: run alone"

export NVIM_APPNAME="${NVIM_APPNAME:-nvim}"

# Specs are in tests/ and its subfolders, such as vscode/ (no plugin) and
# integration/ (Overseer, nvim-dap). Fixtures can hold any file name.
find_specs() {
  local pattern="$1"
  find "${TESTS_DIR}" -path "${TESTS_DIR}/fixtures" -prune -o -type f -name "${pattern}" -print | sort
}

spec_paths() {
  if [[ "$#" -eq 0 ]]; then
    find_specs "*${SPEC_SUFFIX}"
    return
  fi

  # A name is unique in all folders, so a spec runs by its name alone.
  local name
  for name in "$@"; do
    local paths
    paths="$(find_specs "${name}${SPEC_SUFFIX}")"
    if [[ -z "${paths}" ]]; then
      echo "run.sh: no spec named '${name}' in ${TESTS_DIR}" >&2
      return 1
    fi
    if [[ "$(wc -l <<<"${paths}")" -gt 1 ]]; then
      echo "run.sh: more than one spec named '${name}':" >&2
      echo "${paths}" >&2
      return 1
    fi
    echo "${paths}"
  done
}

# Headless nvim exits 0 after an error in a -c command, so the exit code
# alone cannot prove a pass. runner.lua writes PASS_MARKER only after the
# spec and its async work finished without an error. A spec that skipped
# does not pass: its reason goes to skip_file.
run_spec() {
  local spec="$1"
  local skip_file="$2"
  local result
  result="$(mktemp "${TMPDIR:-/tmp}/nvim-spec.XXXXXX")"
  # Each spec has its own cache. The Lua loader writes a cache file in 2
  # steps, so a spec that reads a file while another spec writes it can
  # load an empty chunk, and the module then becomes true.
  local cache_dir
  cache_dir="$(mktemp -d "${TMPDIR:-/tmp}/nvim-spec-cache.XXXXXX")"

  # -i NONE: a spec must not read or write the real shada. Its fixture
  # paths filled v:oldfiles, which the start screen lists.
  local rc=0
  SPEC_PATH="${spec}" SPEC_TESTS_DIR="${TESTS_DIR}" SPEC_RESULT="${result}" \
    XDG_CACHE_HOME="${cache_dir}" \
    nvim --headless -i NONE -c 'lua dofile(vim.env.SPEC_TESTS_DIR .. "/runner.lua")' \
    || rc=$?
  rm -r "${cache_dir}"

  local marker
  marker="$(head -n 1 "${result}")"
  if [[ "${rc}" -eq 0 && "${marker}" == "${SKIP_MARKER}" ]]; then
    tail -n +2 "${result}" >"${skip_file}"
  fi
  rm -f "${result}"
  [[ "${rc}" -eq 0 && "${marker}" == "${PASS_MARKER}" ]]
}

spec_name() {
  basename "$1" "${SPEC_SUFFIX}"
}

# bash 3.2 (macOS) has no wait -n, so poll the running jobs.
wait_for_free_job() {
  while [[ "$(jobs -rp | wc -l)" -ge "${SPEC_JOBS}" ]]; do
    sleep "${POLL_SECONDS}"
  done
}

# Each spec writes to its own log, so the output of parallel specs never
# mixes. A <index>.pass file records a pass, a <index>.skip file a skip. The index is the place in the
# spec list, so `run.sh smoke smoke` runs smoke twice.
# The report comes only at the end, so a start line on stderr shows which
# spec runs. Without it a stuck spec looks the same as a slow one. stdout
# keeps only the report.
start_spec() {
  local spec="$1"
  local out_dir="$2"
  local index="$3"
  echo "RUN $(spec_name "${spec}")" >&2
  (
    if run_spec "${spec}" "${out_dir}/${index}.skip" >"${out_dir}/${index}.log" 2>&1 </dev/null; then
      : >"${out_dir}/${index}.pass"
    fi
  ) &
}

runs_alone() {
  grep -qxF -- "${ALONE_MARKER}" "$1"
}

start_shared_specs() {
  local specs="$1"
  local out_dir="$2"
  local index=0
  local spec
  while IFS= read -r spec; do
    index=$((index + 1))
    if runs_alone "${spec}"; then
      continue
    fi
    wait_for_free_job
    start_spec "${spec}" "${out_dir}" "${index}"
  done <<< "${specs}"
  wait
}

start_alone_specs() {
  local specs="$1"
  local out_dir="$2"
  local index=0
  local spec
  while IFS= read -r spec; do
    index=$((index + 1))
    if ! runs_alone "${spec}"; then
      continue
    fi
    start_spec "${spec}" "${out_dir}" "${index}"
    wait
  done <<< "${specs}"
}

# Results come in spec order, not in finish order. A failed spec shows its
# log, as nothing else keeps it. A skip does not fail the run, but it shows
# its reason, as it verified nothing.
report() {
  local specs="$1"
  local out_dir="$2"
  local failed=0
  local skipped=0
  local index=0
  local spec
  while IFS= read -r spec; do
    index=$((index + 1))
    local name
    name="$(spec_name "${spec}")"
    if [[ -f "${out_dir}/${index}.pass" ]]; then
      echo "PASS ${name}"
      continue
    fi
    if [[ -f "${out_dir}/${index}.skip" ]]; then
      echo "SKIP ${name}: $(cat "${out_dir}/${index}.skip")"
      skipped=$((skipped + 1))
      continue
    fi
    echo "FAIL ${name}"
    sed 's/^/  /' "${out_dir}/${index}.log"
    failed=$((failed + 1))
  done <<< "${specs}"

  if [[ "${skipped}" -gt 0 ]]; then
    echo "${skipped} spec(s) skipped" >&2
    if [[ "${SPEC_SKIP_FAILS}" == "1" ]]; then
      echo "a skip fails the run (SPEC_SKIP_FAILS=1)" >&2
      failed=$((failed + skipped))
    fi
  fi
  if [[ "${failed}" -gt 0 ]]; then
    echo "${failed} spec(s) failed (NVIM_APPNAME=${NVIM_APPNAME})" >&2
    return 1
  fi
}

remove_out_dir() {
  local out_dir="$1"
  rm -f "${out_dir}"/*
  rmdir "${out_dir}"
}

main() {
  if [[ ! "${SPEC_JOBS}" =~ ^[1-9][0-9]*$ ]]; then
    echo "run.sh: SPEC_JOBS must be a positive number, not '${SPEC_JOBS}'" >&2
    return 1
  fi
  # Fail closed: a typo such as "true" must not let a skip pass a release.
  if [[ "${SPEC_SKIP_FAILS}" != "0" && "${SPEC_SKIP_FAILS}" != "1" ]]; then
    echo "run.sh: SPEC_SKIP_FAILS must be 0 or 1, not '${SPEC_SKIP_FAILS}'" >&2
    return 1
  fi

  local specs
  specs="$(spec_paths "$@")"
  if [[ -z "${specs}" ]]; then
    echo "run.sh: no specs found in ${TESTS_DIR}" >&2
    return 1
  fi

  local out_dir
  out_dir="$(mktemp -d "${TMPDIR:-/tmp}/nvim-specs.XXXXXX")"
  # Expand the path now: the trap runs after main and its locals are gone.
  # shellcheck disable=SC2064
  trap "remove_out_dir $(printf '%q' "${out_dir}")" EXIT

  start_shared_specs "${specs}" "${out_dir}"
  start_alone_specs "${specs}" "${out_dir}"
  report "${specs}" "${out_dir}"
}

main "$@"

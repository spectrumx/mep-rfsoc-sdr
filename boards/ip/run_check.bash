#!/usr/bin/env bash
# run_check.bash
#
# Runs one check for boards/ip/Makefile and the board Makefile, and
# summarizes a group of checks. Each check's output goes to
# .cache/make/<name>.log and its result to .cache/make/<name>.status.
#
#   run_check.bash run <name> <marker-ERE> [--lock] -- <command...>
#     Runs the command. The check passes only if the command exits 0 AND
#     its output has a line matching the marker (xsim exits 0 on failure).
#     --lock runs it under .cache/make/vivado.lock, one at a time: used for
#     the heavy Vivado runs (IP package checks, make validate).
#     With VERBOSE=1 the output is also shown on the terminal.
#   run_check.bash clear <name...>
#     Removes the named results before a group runs.
#   run_check.bash summary <group> <name...>
#     Prints PASS, FAIL or NOT RUN for each check, records the group's own
#     result as group_<group>, and on all PASS prints
#     "SIM CHECK OK: CHECKS_PASS <group>"; otherwise exits 1.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
LOG_DIR="${PROJECT_ROOT}/.cache/make"
# shellcheck source=sim_check.bash
source "${SCRIPT_DIR}/sim_check.bash"
mkdir -p "${LOG_DIR}"

usage() {
  # Print this file's header comment
  awk 'NR > 1 && !/^#/ {exit} NR > 1 {sub(/^# ?/, ""); print}' "${BASH_SOURCE[0]}" >&2
  exit 2
}

cmd_run() {
  local name="$1" marker="$2" lock=0
  shift 2
  if [[ "${1:-}" == "--lock" ]]; then lock=1; shift; fi
  [[ "${1:-}" == "--" ]] || usage
  shift
  local log="${LOG_DIR}/${name}.log" status="${LOG_DIR}/${name}.status"
  local start rc=0 result
  rm -f "${status}"
  echo "RUN      ${name}"
  start=${SECONDS}
  if [[ "${lock}" -eq 1 ]]; then
    set -- flock "${LOG_DIR}/vivado.lock" "$@"
  fi
  if [[ "${VERBOSE:-0}" == "1" ]]; then
    "$@" 2>&1 | tee "${log}" || rc=$?
  else
    "$@" >"${log}" 2>&1 || rc=$?
  fi
  if [[ "${rc}" -eq 0 ]] && grep -qE -- "${marker}" "${log}"; then
    result=PASS
  else
    result=FAIL
  fi
  echo "${result} $((SECONDS - start))" >"${status}"
  printf '%-8s %s (%ds)\n' "${result}" "${name}" "$((SECONDS - start))"
  if [[ "${result}" == FAIL ]]; then
    echo "         exit ${rc}; log: ${log#"${PROJECT_ROOT}"/}"
    return 1
  fi
}

cmd_clear() {
  local name
  for name in "$@"; do rm -f "${LOG_DIR}/${name}.status"; done
}

cmd_summary() {
  local group="$1" name result secs failed=0 total=0
  shift
  echo
  echo "Check summary: ${group}"
  for name in "$@"; do
    total=$((total + 1))
    if [[ -f "${LOG_DIR}/${name}.status" ]]; then
      read -r result secs <"${LOG_DIR}/${name}.status"
    else
      result="NOT RUN" secs=""
    fi
    [[ "${result}" == PASS ]] || failed=$((failed + 1))
    printf '  %-8s %6s  %s\n' "${result}" "${secs:+${secs}s}" "${name}"
  done
  if [[ "${failed}" -eq 0 ]]; then
    echo "PASS 0" >"${LOG_DIR}/group_${group}.status"
    report_check_ok "CHECKS_PASS ${group}"
  else
    echo "FAIL 0" >"${LOG_DIR}/group_${group}.status"
    echo "CHECKS_FAILED ${group}: ${failed} of ${total} did not pass (logs in .cache/make/)"
    return 1
  fi
}

case "${1:-}" in
  run)     shift; [[ $# -ge 4 ]] || usage; cmd_run "$@" ;;
  clear)   shift; cmd_clear "$@" ;;
  summary) shift; [[ $# -ge 1 ]] || usage; cmd_summary "$@" ;;
  *)       usage ;;
esac

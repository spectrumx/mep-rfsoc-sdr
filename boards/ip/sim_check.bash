# shellcheck shell=bash
# Shared xsim result check, sourced by boards/ip/*/hdl/sim_*.bash.
#
# xsim exits 0 even when a testbench reports failures with $display, so a
# simulation only passes when its output contains the testbench's pass
# marker AND no failure lines.
#
# check_sim_log <log-file> <marker-ERE>
check_sim_log() {
  local log="$1" marker="$2" bad
  bad="$(grep -n -E '^[[:space:]]*FAIL(ED)?\b|^(ERROR|Error|FATAL|Fatal)\b' "${log}" | head -n 20 || true)"
  if [[ -n "${bad}" ]]; then
    echo "error: failure lines in simulation output (${log}):" >&2
    echo "${bad}" >&2
    return 1
  fi
  if ! grep -qE -- "${marker}" "${log}"; then
    echo "error: simulation did not print pass marker ${marker} (${log})" >&2
    return 1
  fi
  echo "SIM CHECK OK: ${marker}"
}

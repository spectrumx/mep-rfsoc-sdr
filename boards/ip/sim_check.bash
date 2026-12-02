# shellcheck shell=bash
# Shared xsim result check, sourced by boards/ip/*/hdl/sim_*.bash.
#
# xsim exits 0 even when a testbench reports failures with $display, so a
# simulation only passes when its output contains the testbench's pass
# marker AND no failure lines.
#
# Every check script ends with check_sim_log (or, for a script that only
# aggregates other checked scripts, report_check_ok), so a passing run
# always prints one standard line, "SIM CHECK OK: <marker>". Callers such
# as pi-task can match that line for any script; the specific marker
# lives only in the script.
report_check_ok() {
  echo "SIM CHECK OK: $1"
}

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
  report_check_ok "${marker}"
}

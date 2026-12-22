#!/usr/bin/env bash
# Record or check the port traces of the five adc_to_udp_stream simulations.
# Run from any directory. Requires Vivado 2024.1.
#
#   compare_traces.bash record   run the five sims and save their traces as
#                                the baseline (.cache/adc_traces/baseline)
#   compare_traces.bash check    run them again (.cache/adc_traces/latest)
#                                and require every trace to be identical to
#                                the baseline
#
# The traces are written by adc_to_udp_stream_trace.svh (see that file for
# the format): every M00 cycle with TVALID high and every AXI read, cycle by
# cycle. Identical traces show that an RTL change left the behavior at the
# DUT's ports unchanged. Each sim script still checks its own pass marker.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"

MODE="${1:-}"
BASE_DIR="${PROJECT_ROOT}/.cache/adc_traces/baseline"
LATEST_DIR="${PROJECT_ROOT}/.cache/adc_traces/latest"
SIMS=(sim_adc_to_udp_stream sim_adc_to_udp_stream_axi sim_adc_to_udp_stream_axis
      sim_check_udp_packet sim_check_udp_packet_tvalid)

case "${MODE}" in
  record) OUT_DIR="${BASE_DIR}" ;;
  check)  OUT_DIR="${LATEST_DIR}" ;;
  *) echo "usage: $0 record|check" >&2; exit 2 ;;
esac

if [[ "${MODE}" == "check" && ! -d "${BASE_DIR}" ]]; then
  echo "error: no baseline in ${BASE_DIR}; run '$0 record' first" >&2
  exit 1
fi

rm -rf "${OUT_DIR}"
mkdir -p "${OUT_DIR}"

# Each sim script writes <name>.trace files into TRACE_DIR and checks its
# own pass marker (set -e stops here if one fails).
for sim in "${SIMS[@]}"; do
  echo "TRACE RUN: ${sim}"
  TRACE_DIR="${OUT_DIR}" bash "${SCRIPT_DIR}/${sim}.bash"
done

# Every trace must exist and have content
count=0
for f in "${OUT_DIR}"/*.trace; do
  [[ -s "${f}" ]] || { echo "FAIL: empty or missing trace ${f}" >&2; exit 1; }
  count=$((count + 1))
done
echo "traces written: ${count} in ${OUT_DIR}"

if [[ "${MODE}" == "record" ]]; then
  report_check_ok '^ADC_TO_UDP_STREAM_TRACES_RECORDED$'
  echo "ADC_TO_UDP_STREAM_TRACES_RECORDED"
  exit 0
fi

# Compare: same set of files, identical contents
status=0
base_list="$(cd "${BASE_DIR}" && ls -1 ./*.trace)"
new_list="$(cd "${LATEST_DIR}" && ls -1 ./*.trace)"
if [[ "${base_list}" != "${new_list}" ]]; then
  echo "FAIL: trace file sets differ" >&2
  diff <(echo "${base_list}") <(echo "${new_list}") >&2 || true
  status=1
fi
for f in "${BASE_DIR}"/*.trace; do
  name="$(basename -- "${f}")"
  if ! cmp -s "${f}" "${LATEST_DIR}/${name}"; then
    echo "FAIL: trace differs: ${name}" >&2
    diff "${f}" "${LATEST_DIR}/${name}" | head -n 20 >&2 || true
    status=1
  else
    echo "trace identical: ${name} ($(wc -l < "${f}") lines)"
  fi
done
if [[ "${status}" -ne 0 ]]; then
  exit 1
fi
echo "ADC_TO_UDP_STREAM_TRACES_MATCH"
report_check_ok '^ADC_TO_UDP_STREAM_TRACES_MATCH$'

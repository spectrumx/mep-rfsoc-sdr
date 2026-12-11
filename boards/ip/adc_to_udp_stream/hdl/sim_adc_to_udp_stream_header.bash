#!/usr/bin/env bash
# adc_to_udp_stream_header unit simulation. Run from any directory. Requires
# Vivado 2024.1. Runs the checker self-test first (it must detect a
# corrupted reference), then the full test; passes only if both do.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"

VIVADO_SETTINGS="/tools/Xilinx/Vivado/2024.1/settings64.sh"
if [[ ! -f "${VIVADO_SETTINGS}" ]]; then
  echo "error: Vivado settings file not found: ${VIVADO_SETTINGS}" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "${VIVADO_SETTINGS}"

WORK="${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_header"
rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"

echo "SIM COMMAND: ${SCRIPT_DIR}/sim_adc_to_udp_stream_header.bash"

xvlog -sv -i "${SCRIPT_DIR}" \
  "${SCRIPT_DIR}/adc_to_udp_stream_header.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream_header_tb.sv"
xelab -debug typical adc_to_udp_stream_header_tb -s header_sim
xelab -debug typical adc_to_udp_stream_header_tb -generic_top SELFTEST=1 -s header_selftest

xsim header_selftest -runall 2>&1 | tee "${WORK}/selftest.log"
if ! grep -q '^ADC_TO_UDP_STREAM_HEADER_SELFTEST_DETECTED' "${WORK}/selftest.log" \
   || grep -q '^FAIL' "${WORK}/selftest.log"; then
  echo "FAIL: checker self-test did not detect the corrupted reference"
  exit 1
fi

xsim header_sim -runall 2>&1 | tee "${WORK}/sim.log"
check_sim_log "${WORK}/sim.log" '^ADC_TO_UDP_STREAM_HEADER_PASS$'

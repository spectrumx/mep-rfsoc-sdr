#!/usr/bin/env bash
# Run the PPS/RFDC/UDP integration simulation and every adc_to_udp_stream
# simulation. Run from any directory. Requires Vivado 2024.1.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"
CACHE_DIR="${PROJECT_ROOT}/.cache"
ADC_HDL_DIR="${PROJECT_ROOT}/boards/ip/adc_to_udp_stream_1.0/hdl"
RESULTS_FILE="${CACHE_DIR}/pps-regression-results.txt"

mkdir -p "${CACHE_DIR}"
exec > >(tee "${RESULTS_FILE}") 2>&1

run_test() {
  local test_script="$1"
  local test_dir
  local test_name
  test_dir="$(dirname -- "${test_script}")"
  test_name="$(basename -- "${test_script}")"
  echo "PPS REGRESSION RUN: ${test_script}"
  (cd "${test_dir}" && bash "./${test_name}")
  echo "PPS REGRESSION PASS: ${test_script}"
}

run_test "${SCRIPT_DIR}/sim_pps_rfdc_udp_integration.bash"
run_test "${ADC_HDL_DIR}/sim_adc_to_udp_stream.bash"
run_test "${ADC_HDL_DIR}/sim_adc_to_udp_stream_axi.bash"
run_test "${ADC_HDL_DIR}/sim_adc_to_udp_stream_axis.bash"
run_test "${ADC_HDL_DIR}/sim_check_udp_packet.bash"
run_test "${ADC_HDL_DIR}/sim_check_udp_packet_tvalid.bash"

# Each run_test script checks its own log and exits non-zero on failure
# (set -e stops here), so reaching this point means every sim passed.
echo "PPS_REGRESSION_PASS"
report_check_ok '^PPS_REGRESSION_PASS$'

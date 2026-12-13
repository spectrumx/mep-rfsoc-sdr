#!/usr/bin/env bash
# Run from any directory; builds in .cache/sim_pps_rfdc_udp_integration/. Requires Vivado 2024.1.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"
CACHE_DIR="${PROJECT_ROOT}/.cache"
VIVADO_SETTINGS="/tools/Xilinx/Vivado/2024.1/settings64.sh"

if [[ ! -f "${VIVADO_SETTINGS}" ]]; then
  echo "error: Vivado settings file not found: ${VIVADO_SETTINGS}" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "${VIVADO_SETTINGS}"

for tool in xvlog xelab xsim; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "error: ${tool} not found after sourcing ${VIVADO_SETTINGS}" >&2
    exit 1
  fi
done

GLBL_V="${XILINX_VIVADO}/data/verilog/src/glbl.v"
XPM_CDC_SV="${XILINX_VIVADO}/data/ip/xpm/xpm_cdc/hdl/xpm_cdc.sv"
RESULTS_FILE="${CACHE_DIR}/pps-rfdc-udp-integration-sim-results.txt"
XSIM_LOG="${CACHE_DIR}/pps-rfdc-udp-integration-xsim.log"

mkdir -p "${CACHE_DIR}"
# Build in a per-script folder so runs never share xsim.dir
WORK="${PROJECT_ROOT}/.cache/sim_pps_rfdc_udp_integration"
mkdir -p "${WORK}"
cd "${WORK}"
SIM_DIR="${WORK}/xsim.dir"
rm -rf "${SIM_DIR}"
rm -f ./*.jou ./*.log ./*.pb ./*.wdb

exec > >(tee "${RESULTS_FILE}") 2>&1

echo "SIM COMMAND: ${SCRIPT_DIR}/sim_pps_rfdc_udp_integration.bash"

xvlog -sv \
  "${GLBL_V}" \
  "${XPM_CDC_SV}" \
  "${SCRIPT_DIR}/pps_sync_ctrl_edge.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl_tile.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl.v" \
  "${SCRIPT_DIR}/rfdc_axis_model.sv" \
  "${SCRIPT_DIR}/udp_capture_contract_model.sv" \
  "${SCRIPT_DIR}/pps_rfdc_udp_integration_tb.sv"

xelab -debug typical pps_rfdc_udp_integration_tb glbl \
  -s pps_rfdc_udp_integration_sim
# Check the xsim output from its own completed tee, not RESULTS_FILE,
# which the background tee may not have flushed yet.
xsim pps_rfdc_udp_integration_sim -runall 2>&1 | tee "${XSIM_LOG}"

check_sim_log "${XSIM_LOG}" '^PPS_RFDC_UDP_INTEGRATION_PASS$'


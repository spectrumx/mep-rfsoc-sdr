#!/usr/bin/env bash
# Run from any directory; builds in .cache/sim_pps_sync_ctrl_axi/. Requires Vivado 2024.1.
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
RESULTS_FILE="${CACHE_DIR}/pps-sync-ctrl-axi-sim-results.txt"
XSIM_LOG="${CACHE_DIR}/pps-sync-ctrl-axi-xsim.log"

mkdir -p "${CACHE_DIR}"
# Build in a per-script folder so runs never share xsim.dir
WORK="${PROJECT_ROOT}/.cache/sim_pps_sync_ctrl_axi"
mkdir -p "${WORK}"
cd "${WORK}"
SIM_DIR="${WORK}/xsim.dir"
rm -rf "${SIM_DIR}"
rm -f ./*.jou ./*.log ./*.pb ./*.wdb

exec > >(tee "${RESULTS_FILE}") 2>&1

echo "SIM COMMAND: ${SCRIPT_DIR}/sim_pps_sync_ctrl_axi.bash"

xvlog -sv \
  "${GLBL_V}" \
  "${XPM_CDC_SV}" \
  "${SCRIPT_DIR}/pps_sync_ctrl_edge.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl_tile.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl_status_cdc.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl_mmcm_reset.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl_axi.v" \
  "${SCRIPT_DIR}/pps_sync_ctrl_axi_tb.sv"

xelab -debug typical pps_sync_ctrl_axi_tb glbl -s pps_sync_ctrl_axi_sim
# Check the xsim output from its own completed tee, not RESULTS_FILE,
# which the background tee may not have flushed yet.
xsim pps_sync_ctrl_axi_sim -runall 2>&1 | tee "${XSIM_LOG}"

check_sim_log "${XSIM_LOG}" '^PPS_SYNC_CTRL_AXI_PASS$'

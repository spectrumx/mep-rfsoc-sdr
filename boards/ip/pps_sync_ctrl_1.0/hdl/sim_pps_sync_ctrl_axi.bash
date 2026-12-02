#!/usr/bin/env bash
# Run from any directory. Xilinx execution must follow repository delegation
# policy (pi-local when invoked by Codex).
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
RESULTS_FILE="${CACHE_DIR}/pps-sync-ctrl-step2-sim-results.txt"
XSIM_LOG="${CACHE_DIR}/pps-sync-ctrl-step2-xsim.log"
SIM_DIR="${SCRIPT_DIR}/xsim.dir"

mkdir -p "${CACHE_DIR}"
cd "${SCRIPT_DIR}"
rm -rf "${SIM_DIR}"
rm -f ./*.jou ./*.log ./*.pb ./*.wdb

exec > >(tee "${RESULTS_FILE}") 2>&1

echo "GATE COMMAND: ${SCRIPT_DIR}/sim_pps_sync_ctrl_axi.bash"

xvlog -sv \
  "${GLBL_V}" \
  "${XPM_CDC_SV}" \
  pps_sync_ctrl_tile.v \
  pps_sync_ctrl.v \
  pps_sync_ctrl_axi.v \
  pps_sync_ctrl_axi_tb.sv

xelab -debug typical pps_sync_ctrl_axi_tb glbl -s pps_sync_ctrl_step2_sim
# Check the xsim output from its own completed tee, not RESULTS_FILE,
# which the background tee may not have flushed yet.
xsim pps_sync_ctrl_step2_sim -runall 2>&1 | tee "${XSIM_LOG}"

check_sim_log "${XSIM_LOG}" '^PPS_SYNC_CTRL_STEP2_PASS$'

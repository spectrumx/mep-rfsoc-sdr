#!/usr/bin/env bash
# Run from any directory. Xilinx execution must follow repository delegation
# policy (pi-local when invoked by Codex).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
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
RESULTS_FILE="${CACHE_DIR}/pps-sync-ctrl-step1-sim-results.txt"
SIM_DIR="${SCRIPT_DIR}/xsim.dir"

mkdir -p "${CACHE_DIR}"
cd "${SCRIPT_DIR}"
rm -rf "${SIM_DIR}"
rm -f ./*.jou ./*.log ./*.pb ./*.wdb

exec > >(tee "${RESULTS_FILE}") 2>&1

echo "GATE COMMAND: ${SCRIPT_DIR}/sim_pps_sync_ctrl.bash"

xvlog -sv \
  "${GLBL_V}" \
  "${XPM_CDC_SV}" \
  pps_sync_ctrl_tile.v \
  pps_sync_ctrl.v \
  pps_sync_ctrl_tb.sv

xelab -debug typical pps_sync_ctrl_tb glbl -s pps_sync_ctrl_step1_sim
xsim pps_sync_ctrl_step1_sim -runall

if ! grep -q '^PPS_SYNC_CTRL_STEP1_PASS$' "${RESULTS_FILE}"; then
  echo "error: simulation did not report the Step 1 pass marker" >&2
  exit 1
fi

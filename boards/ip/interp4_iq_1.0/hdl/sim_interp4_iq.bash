#!/usr/bin/env bash
# interp4_iq unit simulation (plan section 10.2): bit-exact replay of the
# model's vectors plus directed status, tready and reset tests. Run from any
# directory. LONG_BEATS sets the length of each long random segment
# (default 20000 beats).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"
VIVADO_SETTINGS="/tools/Xilinx/Vivado/2024.1/settings64.sh"
WORK="${PROJECT_ROOT}/.cache/sim_interp4_iq"
LONG_BEATS="${LONG_BEATS:-20000}"

rm -rf "${WORK}"
mkdir -p "${WORK}/vec"
echo "GATE COMMAND: ${SCRIPT_DIR}/sim_interp4_iq.bash (LONG_BEATS=${LONG_BEATS})"

python3 "${SCRIPT_DIR}/../model/interp4_model.py" --vectors "${WORK}/vec" --long-beats "${LONG_BEATS}"

# shellcheck disable=SC1090
source "${VIVADO_SETTINGS}"
GLBL_V="${XILINX_VIVADO}/data/verilog/src/glbl.v"
XPM_CDC_SV="${XILINX_VIVADO}/data/ip/xpm/xpm_cdc/hdl/xpm_cdc.sv"

cd "${WORK}"
xvlog -sv -i "${SCRIPT_DIR}" \
  "${GLBL_V}" "${XPM_CDC_SV}" \
  "${SCRIPT_DIR}/interp4_round_sat.v" \
  "${SCRIPT_DIR}/interp4_ctrl.v" \
  "${SCRIPT_DIR}/interp4_rail.v" \
  "${SCRIPT_DIR}/interp4_iq.v" \
  "${SCRIPT_DIR}/interp4_iq_tb.sv"
xelab -debug off interp4_iq_tb glbl -s interp4_iq_sim
xsim interp4_iq_sim -runall -testplusarg "VEC=${WORK}/vec" 2>&1 | tee "${WORK}/xsim.log"

check_sim_log "${WORK}/xsim.log" '^INTERP4_IQ_SIM_PASS$'

#!/usr/bin/env bash
# decim4_iq post-synthesis functional simulation (plan section 7.3): the
# unit testbench and vectors against the out-of-context synthesis netlist
# written by check_ip_package.bash (run that first). Catches DSP-inference
# or pipelining differences from the RTL. Run from any directory.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"
NETLIST="${PROJECT_ROOT}/.cache/check_ip_decim4_iq/decim4_iq_funcsim.v"
WORK="${PROJECT_ROOT}/.cache/sim_decim4_iq_postsynth"
if [[ ! -f "${NETLIST}" ]]; then
  echo "error: ${NETLIST} missing; run check_ip_package.bash first" >&2
  exit 1
fi
rm -rf "${WORK}"
mkdir -p "${WORK}/vec"
echo "GATE COMMAND: ${SCRIPT_DIR}/sim_decim4_iq_postsynth.bash"
python3 "${SCRIPT_DIR}/../model/decim4_model.py" --vectors "${WORK}/vec" --long-beats 4000
# shellcheck disable=SC1091
source /tools/Xilinx/Vivado/2024.1/settings64.sh
cd "${WORK}"
xvlog -sv -i "${SCRIPT_DIR}" "${XILINX_VIVADO}/data/verilog/src/glbl.v" "${NETLIST}" \
  "${SCRIPT_DIR}/decim4_iq_tb.sv"
xelab -debug off -L unisims_ver -L secureip decim4_iq_tb glbl -s decim4_iq_postsynth
xsim decim4_iq_postsynth -runall -testplusarg "VEC=${WORK}/vec" 2>&1 | tee "${WORK}/xsim.log"
check_sim_log "${WORK}/xsim.log" '^DECIM4_IQ_SIM_PASS$'

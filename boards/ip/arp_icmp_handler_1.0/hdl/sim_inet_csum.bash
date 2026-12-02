#!/usr/bin/env bash
# inet_csum / inet_csum_update simulation (plan step 1a). Run from any
# directory. Runs the checker self-test first (must detect an injected
# fault), then the full test; passes only if both do.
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

WORK="${PROJECT_ROOT}/.cache/sim_inet_csum"
rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"

xvlog -sv -d ASSERT_SIM -i "${SCRIPT_DIR}" \
  "${SCRIPT_DIR}/inet_csum.v" "${SCRIPT_DIR}/inet_csum_tb.sv"
xelab -debug typical inet_csum_tb -s inet_csum_sim
xelab -debug typical inet_csum_tb -generic_top SELFTEST=1 -s inet_csum_selftest

xsim inet_csum_selftest -runall 2>&1 | tee "${WORK}/selftest.log"
if ! grep -q '^INET_CSUM_SELFTEST_DETECTED' "${WORK}/selftest.log" \
   || grep -q '^FAIL' "${WORK}/selftest.log"; then
  echo "FAIL: checker self-test did not detect the injected fault"
  exit 1
fi

xsim inet_csum_sim -runall 2>&1 | tee "${WORK}/sim.log"
check_sim_log "${WORK}/sim.log" '^INET_CSUM_PASS$'

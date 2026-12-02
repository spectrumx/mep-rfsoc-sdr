#!/usr/bin/env bash
# Step 5: IP package check (integrity, catalog, out-of-context synthesis).
# Run from any directory.
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"
# shellcheck disable=SC1091
source /tools/Xilinx/Vivado/2024.1/settings64.sh
WORK="${PROJECT_ROOT}/.cache/check_ip_arp_icmp_handler"
rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"
vivado -mode batch -nojournal -nolog -notrace -source "${SCRIPT_DIR}/check_ip_package.tcl" \
  -tclargs "${PROJECT_ROOT}/boards/ip" "${WORK}" 2>&1 | tee "${WORK}/check.log"
check_sim_log "${WORK}/check.log" '^ARP_ICMP_HANDLER_IP_PACKAGE_OK$'

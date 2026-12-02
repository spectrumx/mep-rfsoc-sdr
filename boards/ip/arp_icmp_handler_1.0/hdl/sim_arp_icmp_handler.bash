#!/usr/bin/env bash
# ARP/ICMP handler simulation (plan steps 1-4) and its ARP resolver
# (resolve plan step 3). Run from any directory.
#
# First the checker self-tests: a stub run where every positive case must
# fail and every negative case pass, and three injected faults (flipped
# byte, dropped reply, duplicated reply) that must each be detected. Then
# the real runs with the RX and TX clocks 100 ppm apart in both orders, with
# all RTL assertions active (ASSERT_SIM). Extra seeds: SEEDS="3 4 5".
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

WORK="${PROJECT_ROOT}/.cache/sim_arp_icmp_handler"
rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"

XPM="${XILINX_VIVADO}/data/ip/xpm"
xvlog -sv -d ASSERT_SIM -i "${SCRIPT_DIR}" \
  "${XILINX_VIVADO}/data/verilog/src/glbl.v" \
  "${XPM}/xpm_cdc/hdl/xpm_cdc.sv" \
  "${XPM}/xpm_memory/hdl/xpm_memory.sv" \
  "${SCRIPT_DIR}/inet_csum.v" \
  "${SCRIPT_DIR}/arp_icmp_handler_rx.v" \
  "${SCRIPT_DIR}/arp_icmp_handler_tx.v" \
  "${SCRIPT_DIR}/arp_icmp_handler_arp.v" \
  "${SCRIPT_DIR}/arp_icmp_handler_txmux.v" \
  "${SCRIPT_DIR}/arp_icmp_handler_regs.v" \
  "${SCRIPT_DIR}/arp_icmp_handler.v" \
  "${SCRIPT_DIR}/arp_icmp_handler_tb.sv" \
  "${SCRIPT_DIR}/arp_icmp_handler_arp_tb.sv"

run() {   # run <name> <marker> <generics...>  (TOP selects the testbench)
  local name="$1" marker="$2"; shift 2
  local gens=()
  for g in "$@"; do gens+=(-generic_top "$g"); done
  xelab -debug typical "${TOP:-arp_icmp_handler_tb}" glbl "${gens[@]}" -s "snap_${name}" \
    > "${WORK}/${name}.elab.log" 2>&1 || { cat "${WORK}/${name}.elab.log"; exit 1; }
  xsim "snap_${name}" -runall > "${WORK}/${name}.log" 2>&1 || true
  grep -E '^(TB_SUMMARY|TB_COUNTERS|FAIL|ARP_ICMP_HANDLER|ARP_RESOLVER)' "${WORK}/${name}.log" | sed "s/^/[${name}] /"
  check_sim_log "${WORK}/${name}.log" "${marker}"
}

run stub     '^ARP_ICMP_HANDLER_TB_SELFTEST_PASS$' MODE=1
run inj_byte '^ARP_ICMP_HANDLER_TB_INJECT_DETECTED$' MODE=2
run inj_drop '^ARP_ICMP_HANDLER_TB_INJECT_DETECTED$' MODE=3
run inj_dup  '^ARP_ICMP_HANDLER_TB_INJECT_DETECTED$' MODE=4
run rx_fast  '^ARP_ICMP_HANDLER_PASS$' MODE=0 SEED=1 RX_PPM=100 TX_PPM=-100
for seed in ${SEEDS:-}; do
  run "seed${seed}" '^ARP_ICMP_HANDLER_PASS$' MODE=0 "SEED=${seed}" RX_PPM=-100 TX_PPM=100 \
    RX_GAP_PCT=$(( seed % 30 )) TX_READY_PCT=$(( 30 + seed % 70 ))
done
run tx_fast  '^ARP_ICMP_HANDLER_PASS$' MODE=0 SEED=2 RX_PPM=-100 TX_PPM=100 RX_GAP_PCT=0 TX_READY_PCT=100

# Resolver (arp_icmp_handler_arp_tb): self-test, injected fault, real runs.
TOP=arp_icmp_handler_arp_tb run res_stub   '^ARP_RESOLVER_TB_SELFTEST_PASS$' MODE=1
TOP=arp_icmp_handler_arp_tb run res_inj    '^ARP_RESOLVER_TB_INJECT_DETECTED$' MODE=2
TOP=arp_icmp_handler_arp_tb run res_ready  '^ARP_RESOLVER_PASS$' MODE=0 SEED=1 TX_READY_PCT=100
TOP=arp_icmp_handler_arp_tb run res_stall  '^ARP_RESOLVER_PASS$' MODE=0 SEED=2 TX_READY_PCT=60

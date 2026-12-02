#!/usr/bin/env bash
# TX chain simulation (logic downstream of adc_to_udp_stream): stream FIFOs,
# axis_switch_0, axis_data_fifo_0 and a model of the XXV TX interface, built
# from the Xilinx IPs with the settings in block_design.tcl. Run from any
# directory. Checks T1-T6 (see tx_chain_tb.sv) for each run below, and that
# the simulated IP settings equal the block design's generated .xci files.
#
#   sim_tx_chain.bash            runs for the switch input count in the BD
#   TX_CHAIN_EXTRA_SRCS=a.v,b.v  extra sim sources (e.g. the handler RTL)
#   TX_CHAIN_RUNS="name:G=v,..." override the run list
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../../../ip/sim_check.bash
source "${PROJECT_ROOT}/boards/ip/sim_check.bash"

VIVADO_SETTINGS="/tools/Xilinx/Vivado/2024.1/settings64.sh"
if [[ ! -f "${VIVADO_SETTINGS}" ]]; then
  echo "error: Vivado settings file not found: ${VIVADO_SETTINGS}" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "${VIVADO_SETTINGS}"

BD_DIR="${PROJECT_ROOT}/boards/RFSoC4x2/mep-sdr"
BD_TCL="${BD_DIR}/block_design.tcl"
XCI_DIR="${BD_DIR}/mep-sdr.srcs/sources_1/bd/block_design/ip"
WORK="${PROJECT_ROOT}/.cache/sim_tx_chain"
LOG="${WORK}/sim_tx_chain.log"

rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"

NUM_SI="$(python3 "${SCRIPT_DIR}/tx_chain_config.py" bd2tcl "${BD_TCL}" "${WORK}/ip_config.tcl")"

if [[ -n "${TX_CHAIN_RUNS:-}" ]]; then
  read -r -a RUNS <<< "${TX_CHAIN_RUNS}"
elif [[ "${NUM_SI}" == "4" ]]; then
  RUNS=(
    "none:NUM_SI=4,REPLY_MODE=0,SEED=1"
    "none_seed2:NUM_SI=4,REPLY_MODE=0,SEED=2"
    "mac_stall:NUM_SI=4,REPLY_MODE=0,SEED=3,MAC_RAND_STALL_PCT=5"
    "aligned:NUM_SI=4,REPLY_MODE=0,SEED=5,ALIGNED=1,MAC_RAND_STALL_PCT=5"
    "selftest:NUM_SI=4,REPLY_MODE=0,SEED=1,TRAFFIC_US=400,SELFTEST=1"
  )
else
  RUNS=(
    "none:NUM_SI=5,REPLY_MODE=0,SEED=1"
    "none_seed2:NUM_SI=5,REPLY_MODE=0,SEED=2"
    "mac_stall:NUM_SI=5,REPLY_MODE=0,SEED=3,MAC_RAND_STALL_PCT=5"
    "aligned:NUM_SI=5,REPLY_MODE=0,SEED=5,ALIGNED=1,MAC_RAND_STALL_PCT=5"
    "saturated:NUM_SI=5,REPLY_MODE=2,SEED=4"
    "saturated_aligned:NUM_SI=5,REPLY_MODE=2,SEED=6,ALIGNED=1,MAC_RAND_STALL_PCT=5"
    "handler_flood:NUM_SI=5,REPLY_MODE=1,SEED=7,PING_PERIOD=1600"
    "handler_flood_fast:NUM_SI=5,REPLY_MODE=1,SEED=8,PING_PERIOD=200,ALIGNED=1,MAC_RAND_STALL_PCT=5"
    "handler_flood_max:NUM_SI=5,REPLY_MODE=1,SEED=9,PING_PERIOD=256,PING_LEN=2048,ALIGNED=1,MAC_RAND_STALL_PCT=5"
    "handler_arp_flood:NUM_SI=5,REPLY_MODE=1,SEED=10,PING_PERIOD=200,ALIGNED=1,MAC_RAND_STALL_PCT=5,ARP_TICK=100,ARP_RETRY_MS=1"
    "selftest:NUM_SI=5,REPLY_MODE=0,SEED=1,TRAFFIC_US=400,SELFTEST=1"
  )
fi

# With five inputs the real handler is compiled in for the REPLY_MODE=1 runs.
if [[ "${NUM_SI}" == "5" && -z "${TX_CHAIN_EXTRA_SRCS:-}" ]]; then
  H="${PROJECT_ROOT}/boards/ip/arp_icmp_handler_1.0/hdl"
  TX_CHAIN_EXTRA_SRCS="${H}/inet_csum.v,${H}/arp_icmp_handler_rx.v,${H}/arp_icmp_handler_tx.v,${H}/arp_icmp_handler_arp.v,${H}/arp_icmp_handler_txmux.v,${H}/arp_icmp_handler_regs.v,${H}/arp_icmp_handler.v"
fi

echo "GATE COMMAND: ${SCRIPT_DIR}/sim_tx_chain.bash (NUM_SI=${NUM_SI}, ${#RUNS[@]} runs)" | tee "${LOG}"

vivado -mode batch -nojournal -nolog -notrace \
  -source "${SCRIPT_DIR}/tx_chain_sim.tcl" \
  -tclargs "${WORK}" "${SCRIPT_DIR}" "${TX_CHAIN_EXTRA_SRCS:--}" "${RUNS[@]}" \
  2>&1 | tee -a "${LOG}"

python3 "${SCRIPT_DIR}/tx_chain_config.py" check-xci \
  "${WORK}/created_ip_params.txt" "${XCI_DIR}" 2>&1 | tee -a "${LOG}"

# Every run must have reached its own pass line.
missing=0
for run in "${RUNS[@]}"; do
  name="${run%%:*}"
  if ! awk -v n="${name}" '
      $0 == "TX_CHAIN_RUN_START " n || index($0, "TX_CHAIN_RUN_START " n " ") == 1 {on=1}
      on && /^TX_CHAIN_RUN_PASS$/ {ok=1}
      $0 == "TX_CHAIN_RUN_END " n {on=0}
      END {exit ok ? 0 : 1}' "${LOG}"; then
    echo "FAIL: run ${name} did not pass" | tee -a "${LOG}"
    missing=1
  fi
done
# Five inputs, no reply traffic: same stream FIFO peaks and data use as the
# four-input switch (step 0 baseline, see baseline_four_input.txt).
if [[ "${NUM_SI}" == "5" ]]; then
  while read -r name fifo use out; do
    [[ -z "${name}" || "${name}" == \#* ]] && continue
    got="$(awk -v n="${name}" '
        index($0, "TX_CHAIN_RUN_START " n " ") == 1 {on=1}
        on && /^TX_CHAIN_RESULT stream_fifo_max_beats=/ {
          split($2, a, "="); split($3, b, "="); f=a[2]; o=b[2]}
        on && /^TX_CHAIN_RESULT link_use=/ {split($3, c, "="); u=c[2]}
        $0 == "TX_CHAIN_RUN_END " n {on=0}
        END {print f, u, o}' "${LOG}")"
    read -r gfifo guse gout <<< "${got}"
    if [[ "${gfifo}" == "${fifo}" && "${guse}" == "${use}" ]]; then
      echo "TX_CHAIN_BASELINE_MATCH ${name} stream_fifo=${gfifo} data_use=${guse} out_fifo=${gout} (four inputs: ${out})" | tee -a "${LOG}"
    else
      echo "FAIL: run ${name} stream_fifo=${gfifo:-?} data_use=${guse:-?} differ from the four-input baseline ${fifo} ${use}" | tee -a "${LOG}"
      missing=1
    fi
  done < "${SCRIPT_DIR}/baseline_four_input.txt"
fi
if [[ "${missing}" -eq 0 ]]; then
  echo "TX_CHAIN_PASS" | tee -a "${LOG}"
fi

check_sim_log "${LOG}" '^TX_CHAIN_PASS$'

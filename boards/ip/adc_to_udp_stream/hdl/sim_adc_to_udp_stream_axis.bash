#!/usr/bin/env bash
# Can be run from any directory; builds in .cache/sim_adc_to_udp_stream_axis/.
# Requires Vivado 2024.1 tools from /tools/Xilinx/Vivado/2024.1/settings64.sh.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# Build in a per-script folder so runs never share xsim.dir
WORK="${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_axis"
mkdir -p "${WORK}"
cd "${WORK}"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"

# Port trace for compare_traces.bash: with TRACE_DIR set, each batch run
# writes <name>.trace there (see adc_to_udp_stream_trace.svh)
trace_arg() {
  if [[ -n "${TRACE_DIR:-}" ]]; then
    echo "-testplusarg TRACE=${TRACE_DIR}/$1.trace"
  fi
}

usage() {
  cat <<'EOF'
Usage: ./sim_adc_to_udp_stream_axis.bash [--gui] [-h|--help]

Options:
  --gui       Launch xsim in GUI mode and load adc_to_udp_stream_axis_tb_sim.wcfg if present
  -h, --help  Show this help message
EOF
}

USE_GUI=0
for a in "$@"; do
  case "$a" in
    --gui)
      USE_GUI=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "error: unknown option: $a" >&2
      usage >&2
      exit 1
      ;;
    *)
      echo "error: unexpected argument: $a" >&2
      usage >&2
      exit 1
      ;;
  esac
done

VIVADO_SETTINGS="/tools/Xilinx/Vivado/2024.1/settings64.sh"
if [[ ! -f "${VIVADO_SETTINGS}" ]]; then
  echo "error: Vivado settings file not found: ${VIVADO_SETTINGS}" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "${VIVADO_SETTINGS}"

if ! command -v xvlog >/dev/null 2>&1; then
  echo "error: xvlog not found in PATH after sourcing ${VIVADO_SETTINGS}" >&2
  exit 1
fi

if ! command -v xelab >/dev/null 2>&1; then
  echo "error: xelab not found in PATH after sourcing ${VIVADO_SETTINGS}" >&2
  exit 1
fi

if ! command -v xsim >/dev/null 2>&1; then
  echo "error: xsim not found in PATH after sourcing ${VIVADO_SETTINGS}" >&2
  exit 1
fi

if [[ -n "${XILINX_VIVADO:-}" ]]; then
  VIVADO_ROOT="${XILINX_VIVADO}"
else
  XVLOG_BIN="$(readlink -f "$(command -v xvlog)")"
  VIVADO_ROOT="$(cd "$(dirname "${XVLOG_BIN}")/.." && pwd)"
fi

XPM_DIR="${VIVADO_ROOT}/data/ip/xpm"
GLBL_V="${VIVADO_ROOT}/data/verilog/src/glbl.v"
XPM_CDC_SV="${XPM_DIR}/xpm_cdc/hdl/xpm_cdc.sv"
XPM_MEMORY_SV="${XPM_DIR}/xpm_memory/hdl/xpm_memory.sv"
XPM_FIFO_SV="${XPM_DIR}/xpm_fifo/hdl/xpm_fifo.sv"
WCFG_FILE="${SCRIPT_DIR}/../sim/adc_to_udp_stream_axis_tb_sim.wcfg"

if [[ ! -f "${GLBL_V}" || ! -f "${XPM_CDC_SV}" || ! -f "${XPM_MEMORY_SV}" || ! -f "${XPM_FIFO_SV}" ]]; then
  echo "error: could not find Vivado simulation sources under ${VIVADO_ROOT}/data" >&2
  exit 1
fi

# Clean stale Vivado/xsim artifacts from prior runs.
rm -rf xsim.dir
rm -f ./*.jou ./*.log ./*.pb ./*.wdb ./vivado_pid*.str

# Compile Vivado XPM primitives first so xpm_fifo_async resolves during elaboration.
xvlog -sv -i "${SCRIPT_DIR}" \
  "${GLBL_V}" \
  "${XPM_CDC_SV}" \
  "${XPM_MEMORY_SV}" \
  "${XPM_FIFO_SV}" \
  "${SCRIPT_DIR}/reset_clock_sync.v" \
  "${SCRIPT_DIR}/clock_cycle_counter.v" \
  "${SCRIPT_DIR}/signal_clock_sync.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream_regs.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream_capture.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream_header.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream_tx.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream.v" \
  "${SCRIPT_DIR}/adc_to_udp_stream_axis_tb.sv"

xelab -debug typical adc_to_udp_stream_axis_tb glbl -s sim_adc_to_udp_stream_axis
# Address modes (see the testbench header): 1 = unresolved packet dropped,
# 2 = addresses change mid-packet.
for mode in 1 2; do
  xelab -debug typical adc_to_udp_stream_axis_tb glbl -generic_top "DST_MODE=${mode}" \
    -s "sim_adc_to_udp_stream_axis_m${mode}"
done

if [[ "${USE_GUI}" -eq 1 ]]; then
  if [[ -f "${WCFG_FILE}" ]]; then
    xsim sim_adc_to_udp_stream_axis -gui -view "${WCFG_FILE}"
  else
    xsim sim_adc_to_udp_stream_axis -gui
  fi
else
  mkdir -p "${PROJECT_ROOT}/.cache"
  for mode in 1 2; do
    xsim "sim_adc_to_udp_stream_axis_m${mode}" -runall $(trace_arg "adc_to_udp_stream_axis_m${mode}") > "${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_axis-m${mode}.txt" 2>&1
    grep -E '^(FAIL|\[AXIS\] DST_MODE|ADC_TO_UDP_STREAM_AXIS_PASS)' "${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_axis-m${mode}.txt" | sed "s/^/[mode ${mode}] /"
    check_sim_log "${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_axis-m${mode}.txt" '^ADC_TO_UDP_STREAM_AXIS_PASS$'
  done
  xsim sim_adc_to_udp_stream_axis -runall $(trace_arg adc_to_udp_stream_axis) 2>&1 | tee "${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_axis-sim-results.txt"
  check_sim_log "${PROJECT_ROOT}/.cache/sim_adc_to_udp_stream_axis-sim-results.txt" '^ADC_TO_UDP_STREAM_AXIS_PASS$'
fi

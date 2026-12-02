#!/usr/bin/env bash
# Formal verification of the ARP/ICMP handler (plan section 5.4) with
# SymbiYosys from OSS CAD Suite. Run from any directory.
#
#   formal_arp_icmp_handler.bash            all tasks
#   formal_arp_icmp_handler.bash f1 f2      only these tasks (and their
#                                           self-tests and covers)
#
# Every proof must end DONE (PASS), every cover task must reach all its
# cover statements, every self-test (a deliberately false property) must
# end DONE (FAIL), and no Yosys log may contain an implicitly declared or
# undriven wire (how Yosys silently handles a hierarchical reference).
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel)"
# shellcheck source=../../sim_check.bash
source "${SCRIPT_DIR}/../../sim_check.bash"

OSS_CAD="/tools/oss-cad-suite/environment"
if [[ ! -f "${OSS_CAD}" ]]; then
  echo "error: OSS CAD Suite not found: ${OSS_CAD}" >&2
  exit 1
fi

WORK="${PROJECT_ROOT}/.cache/formal_arp_icmp_handler"
LOG="${WORK}/formal.log"
FORMAL_DIR="${SCRIPT_DIR}/formal"
rm -rf "${WORK}"
mkdir -p "${WORK}"

# group: sby file and its proof, self-test and cover tasks
declare -A SBY=( [f1]=inet_csum.sby [f2]=inet_csum.sby
                 [f3]=arp_icmp_handler.sby [f4]=arp_icmp_handler.sby
                 [f5]=arp_icmp_handler.sby )
declare -A TASKS=( [f1]="f1:PASS f1_selftest:FAIL f1c:PASS"
                   [f2]="f2:PASS f2_selftest:FAIL f2c:PASS"
                   [f3]="f3:PASS f3_selftest:FAIL f3c:PASS"
                   [f4]="f4:PASS f4_selftest:FAIL f4c:PASS"
                   [f5]="f5:PASS f5_selftest:FAIL f5c:PASS" )

GROUPS_TO_RUN=("$@")
if [[ ${#GROUPS_TO_RUN[@]} -eq 0 ]]; then
  GROUPS_TO_RUN=(f1 f2 f3 f4 f5)
fi

echo "GATE COMMAND: ${SCRIPT_DIR}/formal_arp_icmp_handler.bash ${GROUPS_TO_RUN[*]}" | tee "${LOG}"
bad=0
for group in "${GROUPS_TO_RUN[@]}"; do
  sby_file="${SBY[${group}]:?unknown group ${group}}"
  for spec in ${TASKS[${group}]}; do
    task="${spec%%:*}"
    want="${spec##*:}"
    dir="${WORK}/${task}"
    set +e
    (
      cd "${FORMAL_DIR}"
      # shellcheck disable=SC1090
      source "${OSS_CAD}" >/dev/null 2>&1
      timeout 3600 sby -f -d "${dir}" "${sby_file}" "${task}"
    ) > "${WORK}/${task}.out" 2>&1
    set -e
    result="$(grep -o 'DONE ([A-Z]*' "${WORK}/${task}.out" | tail -n 1 | sed 's/DONE (//')"
    grep -E 'summary|DONE|Assert failed|Unreached|reached cover' "${WORK}/${task}.out" \
      | sed "s/^/  [${task}] /" | tee -a "${LOG}" || true
    if [[ "${result}" != "${want}" ]]; then
      echo "FAIL: formal task ${task} ended ${result:-<none>}, expected ${want}" | tee -a "${LOG}"
      bad=1
    fi
    if grep -l -E 'is implicitly declared|is used but has no driver' \
         "${dir}"/model/*.log "${dir}"/*.txt >/dev/null 2>&1; then
      echo "FAIL: formal task ${task}: Yosys reports an implicit or undriven wire" | tee -a "${LOG}"
      bad=1
    fi
    echo "formal task ${task}: ${result:-<none>} (expected ${want})" | tee -a "${LOG}"
  done
done

if [[ "${bad}" -eq 0 ]]; then
  echo "ARP_ICMP_HANDLER_FORMAL_PASS" | tee -a "${LOG}"
fi
check_sim_log "${LOG}" '^ARP_ICMP_HANDLER_FORMAL_PASS$'

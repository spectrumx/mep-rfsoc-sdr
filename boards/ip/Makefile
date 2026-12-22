# Runs the simulation, formal and IP package checks of every IP in this
# folder. Each check is one target named after its script; groups run
# several checks and end with a summary. See README.md.
#
#   make -C boards/ip help            list the groups and checks
#   make -C boards/ip -j4 all         run everything, then summarize
#   make -C boards/ip sim_decim4_iq   run one check
#
# Every check runs its script through run_check.bash, which logs to
# .cache/make/<check>.log and passes only on the script's
# "SIM CHECK OK:" line. A group prints one "SIM CHECK OK: CHECKS_PASS
# <group>" line when all of its checks pass. The scripts need Vivado 2024.1
# and, for the formal proofs, the OSS CAD Suite (see README.md).

SHELL := /bin/bash
.DEFAULT_GOAL := help

IP_DIR := $(patsubst %/,%,$(dir $(abspath $(lastword $(MAKEFILE_LIST)))))
RUN_CHECK := $(IP_DIR)/run_check.bash
SIM_OK := ^SIM CHECK OK:

# VERBOSE=1 also shows each check's output on the terminal
VERBOSE ?= 0
export VERBOSE

# ---------------------------------------------------------------------------
# Checks per IP. Each IP lives in <ip>/ with its scripts in hdl/.
#   <ip>_sim        xsim simulations (sim_*.bash)
#   <ip>_formal     SymbiYosys proofs (formal_*.bash)
#   <ip>_postsynth  simulations of the package check's netlist
#   PACKAGED        IPs with hdl/check_ip_package.bash (target package_<ip>)
# ---------------------------------------------------------------------------
IPS := adc_to_udp_stream arp_icmp_handler decim4_iq function_gen_to_dac \
       interp4_iq pps_sync_ctrl
PACKAGED := adc_to_udp_stream arp_icmp_handler decim4_iq function_gen_to_dac \
            interp4_iq

adc_to_udp_stream_sim := sim_adc_to_udp_stream sim_adc_to_udp_stream_axi \
  sim_adc_to_udp_stream_axis sim_check_udp_packet sim_check_udp_packet_tvalid \
  sim_adc_to_udp_stream_header
adc_to_udp_stream_formal := formal_adc_to_udp_stream

arp_icmp_handler_sim := sim_arp_icmp_handler sim_inet_csum
arp_icmp_handler_formal := formal_arp_icmp_handler

decim4_iq_sim := sim_decim4_iq
decim4_iq_formal := formal_decim4
decim4_iq_postsynth := sim_decim4_iq_postsynth

function_gen_to_dac_sim := sim_function_gen_to_dac \
  sim_function_gen_to_dac_rfdc_connectivity sim_lut_waveform_gen

interp4_iq_sim := sim_interp4_iq
interp4_iq_formal := formal_interp4
interp4_iq_postsynth := sim_interp4_iq_postsynth

pps_sync_ctrl_sim := sim_pps_sync_ctrl sim_pps_sync_ctrl_axi \
  sim_pps_rfdc_udp_integration

# ---------------------------------------------------------------------------
# Check targets
# ---------------------------------------------------------------------------
# $(call script_check,<ip>,<script name without .bash>)
define script_check
.PHONY: $(2)
$(2):
	@$(RUN_CHECK) run $(2) '$(SIM_OK)' -- bash $(IP_DIR)/$(1)/hdl/$(2).bash
endef

# $(call package_check,<ip>): IP integrity and out-of-context synthesis,
# one at a time (they are the heaviest Vivado runs)
define package_check
.PHONY: package_$(1)
package_$(1):
	@$(RUN_CHECK) run package_$(1) '$(SIM_OK)' --lock -- bash $(IP_DIR)/$(1)/hdl/check_ip_package.bash
endef

$(foreach ip,$(IPS),$(foreach s,$($(ip)_sim) $($(ip)_formal) $($(ip)_postsynth),\
  $(eval $(call script_check,$(ip),$(s)))))
$(foreach ip,$(PACKAGED),$(eval $(call package_check,$(ip))))

# A post-synthesis sim needs the netlist its IP's package check writes
$(foreach ip,$(IPS),$(foreach s,$($(ip)_postsynth),$(eval $(s): package_$(ip))))

# ---------------------------------------------------------------------------
# Groups: clear the results, run the checks with -k (keep going after a
# failure), then summarize. The summary sets the group's exit status.
# ---------------------------------------------------------------------------
SIM_CHECKS := $(foreach ip,$(IPS),$($(ip)_sim))
FORMAL_CHECKS := $(foreach ip,$(IPS),$($(ip)_formal))
PACKAGE_CHECKS := $(addprefix package_,$(PACKAGED))
POSTSYNTH_CHECKS := $(foreach ip,$(IPS),$(if $($(ip)_postsynth),package_$(ip) $($(ip)_postsynth)))
ALL_CHECKS := $(SIM_CHECKS) $(FORMAL_CHECKS) $(PACKAGE_CHECKS) \
  $(foreach ip,$(IPS),$($(ip)_postsynth))
ip_checks = $($(1)_sim) $($(1)_formal) $(if $(filter $(1),$(PACKAGED)),package_$(1)) $($(1)_postsynth)

# The PPS sync controller's integration sim and every adc_to_udp_stream sim
PPS_REGRESSION_CHECKS := sim_pps_rfdc_udp_integration $(adc_to_udp_stream_sim)

# $(call group,<target>,<checks>)
define group
.PHONY: $(1)
$(1):
	@$(RUN_CHECK) clear $(2)
	@$$(MAKE) --no-print-directory -k $(2) || true
	@$(RUN_CHECK) summary $(1) $(2)
endef

$(eval $(call group,all,$(ALL_CHECKS)))
$(eval $(call group,sim,$(SIM_CHECKS)))
$(eval $(call group,formal,$(FORMAL_CHECKS)))
$(eval $(call group,package,$(PACKAGE_CHECKS)))
$(eval $(call group,postsynth,$(POSTSYNTH_CHECKS)))
$(eval $(call group,pps_regression,$(PPS_REGRESSION_CHECKS)))
$(foreach ip,$(IPS),$(eval $(call group,$(ip),$(call ip_checks,$(ip)))))

# ---------------------------------------------------------------------------
# Other targets
# ---------------------------------------------------------------------------
# Port-trace comparison against the baseline recorded in .cache/adc_traces
# (only meaningful while refactoring adc_to_udp_stream; not in any group)
.PHONY: traces_adc_to_udp_stream
traces_adc_to_udp_stream:
	@$(RUN_CHECK) run $@ '$(SIM_OK)' -- bash $(IP_DIR)/adc_to_udp_stream/hdl/compare_traces.bash check

.PHONY: help clean
help:
	@echo "Usage: make -C boards/ip [-j4] [VERBOSE=1] <target>"
	@echo ""
	@echo "Groups (run with -k, then print a summary):"
	@echo "  all             every check below except traces_adc_to_udp_stream"
	@echo "  sim             xsim simulations"
	@echo "  formal          SymbiYosys proofs"
	@echo "  package         IP package checks (Vivado, one at a time)"
	@echo "  postsynth       package checks plus their post-synthesis sims"
	@echo "  pps_regression  PPS integration sim plus the adc_to_udp_stream sims"
	@echo "  <ip>            one IP's checks: $(IPS)"
	@echo ""
	@echo "Single checks (logs in .cache/make/<check>.log):"
	@$(foreach c,$(ALL_CHECKS) traces_adc_to_udp_stream,echo "  $(c)";)
	@echo ""
	@echo "  clean           remove .cache/make (logs and results)"

clean:
	@rm -rf $(shell git -C $(IP_DIR) rev-parse --show-toplevel)/.cache/make

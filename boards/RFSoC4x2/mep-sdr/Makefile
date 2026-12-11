SHELL := /bin/bash

VIVADO ?= vivado
VIVADO_FLAGS ?= -mode batch -notrace -nojournal -nolog

PROJECT_NAME := mep-sdr
PROJECT_GLOBS := $(PROJECT_NAME).*
VIVADO_LOG_GLOBS := *.jou *.log *.str
RELEASE_DIR := ../../../src/bitstream
BITSTREAM := $(PROJECT_NAME).runs/impl_1/block_design_wrapper.bit
HWH := $(PROJECT_NAME).gen/sources_1/bd/block_design/hw_handoff/block_design.hwh
# Check runner shared with boards/ip/Makefile (logs in .cache/make/)
IP_DIR := ../../ip
RUN_CHECK := $(IP_DIR)/run_check.bash

# Build-time addresses of the 10G data interface (defaults in eth_addr.tcl).
# Given to `make project` or `make build`, they are fixed in the project;
# `make validate` fails if given values that differ from the project's.
ETH_MAC ?=
ETH_IP ?=
ETH_DST_IP ?=
ifneq ($(strip $(ETH_MAC)),)
export MEP_ETH_MAC := $(ETH_MAC)
endif
ifneq ($(strip $(ETH_IP)),)
export MEP_ETH_IP := $(ETH_IP)
endif
ifneq ($(strip $(ETH_DST_IP)),)
export MEP_ETH_DST_IP := $(ETH_DST_IP)
endif

.PHONY: clean project build validate report-mtbf release help sim-tx-chain check validate-check ip-checks

help:
	@echo "Usage:"
	@echo "  make clean    Remove generated Vivado project files and logs"
	@echo "  make project  Clean and recreate the Vivado project (./init_design.bash)"
	@echo "  make build    Clean, recreate the project and build the bitstream (./init_design.bash --build)"
	@echo "  make validate Run the functional-reset connectivity and RTL validation"
	@echo "  make report-mtbf Generate the synchronizer MTBF report from impl_1"
	@echo "  make release  Copy generated bitstream and handoff files into src/bitstream"
	@echo "  make sim-tx-chain Run the TX chain simulation (sim/tx_chain)"
	@echo "  make check    Run validate, the TX chain sim and every IP check (make -C ../../ip all),"
	@echo "                then print a summary; use -j4 to run them in parallel"
	@echo ""
	@echo "10G interface addresses (project and build; defaults in eth_addr.tcl):"
	@echo "  ETH_MAC=aa:bb:cc:dd:ee:ff  interface MAC, fixed in the image (default 02:4d:45:50:00:01)"
	@echo "  ETH_IP=a.b.c.d             interface IPv4 reset value (default 192.168.4.99)"
	@echo "  ETH_DST_IP=a.b.c.d         destination IPv4 reset value (default 192.168.4.1)"
	@echo "  Every board on one LAN needs its own ETH_MAC, e.g. make build ETH_MAC=02:4d:45:50:00:02"

clean:
	@echo "Removing generated Vivado project files"
	@rm -rf $(PROJECT_GLOBS)
	@echo "Removing Vivado log files"
	@rm -f $(VIVADO_LOG_GLOBS)
	@echo "Project cleanup completed"

# Both run init_design.bash, the same script the README's manual steps use,
# after `make clean` so that it does not ask before removing the old project.
project: clean
	@./init_design.bash

build: clean
	@./init_design.bash --build

validate: $(PROJECT_NAME).xpr
	@echo "Running functional-reset connectivity and RTL validation"
	@$(VIVADO) $(VIVADO_FLAGS) -source validate_and_elaborate.tcl
	@echo "Validation completed successfully"

report-mtbf: $(PROJECT_NAME).xpr
	@echo "Generating synchronizer MTBF report"
	@$(VIVADO) $(VIVADO_FLAGS) -source report_synchronizer_mtbf.tcl
	@echo "Synchronizer MTBF report completed successfully"

release: $(BITSTREAM) $(HWH)
	@echo "Copying generated bitstream and handoff files to $(RELEASE_DIR)"
	@mkdir -p $(RELEASE_DIR)
	@cp $(BITSTREAM) $(RELEASE_DIR)/sdr_bitstream.bit
	@cp $(HWH) $(RELEASE_DIR)/sdr_bitstream.hwh
	@echo "Release files updated:"
	@echo "  $(RELEASE_DIR)/sdr_bitstream.bit"
	@echo "  $(RELEASE_DIR)/sdr_bitstream.hwh"

# TX chain simulation (stream FIFOs, switch and output FIFO)
sim-tx-chain:
	@$(RUN_CHECK) run sim_tx_chain '^SIM CHECK OK:' -- bash sim/tx_chain/sim_tx_chain.bash

# make validate as a recorded check, one Vivado run at a time with the IP
# package checks
validate-check:
	@$(RUN_CHECK) run validate '^FUNCTIONAL_RESET_VALIDATION_PASS' --lock -- $(MAKE) --no-print-directory validate

# Every IP check; its result is recorded as group_all
ip-checks:
	@$(MAKE) --no-print-directory -C $(IP_DIR) all

# Board sign-off before a build: keeps going after a failure, then summarizes.
# Prints "SIM CHECK OK: CHECKS_PASS board" when everything passed.
check:
	@$(RUN_CHECK) clear validate sim_tx_chain group_all
	@$(MAKE) --no-print-directory -k validate-check sim-tx-chain ip-checks || true
	@$(RUN_CHECK) summary board validate sim_tx_chain group_all

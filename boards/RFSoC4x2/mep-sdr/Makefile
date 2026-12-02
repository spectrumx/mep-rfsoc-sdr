SHELL := /bin/bash

VIVADO ?= vivado
VIVADO_FLAGS ?= -mode batch -notrace -nojournal -nolog

PROJECT_NAME := mep-sdr
PROJECT_GLOBS := $(PROJECT_NAME).*
VIVADO_LOG_GLOBS := *.jou *.log *.str
RELEASE_DIR := ../../../src/bitstream
BITSTREAM := $(PROJECT_NAME).runs/impl_1/block_design_wrapper.bit
HWH := $(PROJECT_NAME).gen/sources_1/bd/block_design/hw_handoff/block_design.hwh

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

.PHONY: clean project build validate report-mtbf release help

help:
	@echo "Usage:"
	@echo "  make clean    Remove generated Vivado project files and logs"
	@echo "  make project  Clean and recreate the Vivado project"
	@echo "  make build    Clean, recreate the Vivado project, then run synthesis/implementation/bitstream Tcl"
	@echo "  make validate Run the Step 5.1 functional-reset connectivity and RTL validation gate"
	@echo "  make report-mtbf Generate the Step 5 synchronizer MTBF report from impl_1"
	@echo "  make release  Copy generated bitstream and handoff files into src/bitstream"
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

project: clean
	@echo "Creating Vivado project"
	@$(VIVADO) $(VIVADO_FLAGS) -source init_design.tcl
	@echo "Project initialization completed successfully. You can now open the project with: vivado $(PROJECT_NAME).xpr"

build: project
	@echo "Starting build process (synthesis, implementation, and bitstream generation)"
	@$(VIVADO) $(VIVADO_FLAGS) -source build_design.tcl
	@echo "Build process completed successfully"

validate: $(PROJECT_NAME).xpr
	@echo "Running Step 5.1 functional-reset connectivity and RTL validation"
	@$(VIVADO) $(VIVADO_FLAGS) -source validate_and_elaborate.tcl
	@echo "Step 5.1 validation completed successfully"

report-mtbf: $(PROJECT_NAME).xpr
	@echo "Generating Step 5 synchronizer MTBF report"
	@$(VIVADO) $(VIVADO_FLAGS) -source report_synchronizer_mtbf.tcl
	@echo "Step 5 synchronizer MTBF report completed successfully"

release: $(BITSTREAM) $(HWH)
	@echo "Copying generated bitstream and handoff files to $(RELEASE_DIR)"
	@mkdir -p $(RELEASE_DIR)
	@cp $(BITSTREAM) $(RELEASE_DIR)/sdr_bitstream.bit
	@cp $(HWH) $(RELEASE_DIR)/sdr_bitstream.hwh
	@echo "Release files updated:"
	@echo "  $(RELEASE_DIR)/sdr_bitstream.bit"
	@echo "  $(RELEASE_DIR)/sdr_bitstream.hwh"

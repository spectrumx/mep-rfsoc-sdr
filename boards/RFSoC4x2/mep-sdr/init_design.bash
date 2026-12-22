#!/bin/bash
# Create the mep-sdr Vivado project and, with --build, build the bitstream.
# Run from boards/RFSoC4x2/mep-sdr with Vivado 2024.1's settings64.sh sourced:
#
#   ./init_design.bash            create the project
#   ./init_design.bash --build    create the project, then synthesize,
#                                 implement and write the bitstream
#   ./init_design.bash --clean    remove the project files and logs only
#
# The project is created in place (mep-sdr.xpr, mep-sdr.runs/, ...). If one
# already exists, the script asks before removing it; `make project` and
# `make build` run `make clean` first, so they do not ask.
#
# The 10G interface addresses come from MEP_ETH_MAC, MEP_ETH_IP and
# MEP_ETH_DST_IP (defaults and checks in eth_addr.tcl).
set -euo pipefail

cd "$(dirname "$0")"

PROJECT_NAME="mep-sdr"

# Remove the project files and Vivado logs
cleanup_project() {
    echo "Removing existing ${PROJECT_NAME} project files"
    rm -rf "${PROJECT_NAME}".*
    echo "Removing Vivado log files"
    rm -f ./*.jou ./*.log ./*.str
    echo "Project cleanup completed"
}

project_exists() {
    compgen -G "${PROJECT_NAME}.*" > /dev/null
}

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Options:"
    echo "  --clean, -c    Remove existing project files without creating a new project"
    echo "  --build, -b    Create the project and run the build (synthesis, implementation, bitstream)"
    echo "  --help, -h     Show this help message"
    echo ""
    echo "Default: remove an existing project (after confirmation) and create a new one"
}

BUILD_MODE=false
case "${1:-}" in
    --clean|-c)
        echo "Clean mode: removing project files only"
        cleanup_project
        exit 0
        ;;
    --help|-h)
        usage
        exit 0
        ;;
    --build|-b)
        BUILD_MODE=true
        ;;
    "")
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

if ! command -v vivado > /dev/null; then
    echo "ERROR: vivado not found; source /tools/Xilinx/Vivado/2024.1/settings64.sh first" >&2
    exit 1
fi

# An existing project must be removed before create_project can run
if project_exists; then
    echo "WARNING: this deletes the existing ${PROJECT_NAME} project, including its build results."
    echo ""
    read -p "Do you want to continue? [Y/n]: " -n 1 -r
    echo ""
    # Default to Y if the user just presses Enter
    if [[ $REPLY =~ ^[Yy]$ ]] || [[ -z $REPLY ]]; then
        cleanup_project
    else
        exit 1
    fi
fi

echo "Creating Vivado project"
vivado -mode batch -source init_design.tcl -notrace -nojournal -nolog

if [ "$BUILD_MODE" = true ]; then
    echo "Starting build process (synthesis, implementation, and bitstream generation)"
    vivado -mode batch -source build_design.tcl -notrace -nojournal -nolog
    echo "Build process completed successfully"
else
    echo "Project initialization completed successfully. You can now open the project with: vivado ${PROJECT_NAME}.xpr"
fi

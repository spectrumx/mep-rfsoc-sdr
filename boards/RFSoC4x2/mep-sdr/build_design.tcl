# Build Design TCL Script for MEP-SDR Project
# This script performs synthesis, implementation, and bitstream generation

# Open project
set project_name "mep-sdr"
open_project ./${project_name}.xpr
open_bd_design ./${project_name}.srcs/sources_1/bd/block_design/block_design.bd

# Generate HDL wrapper for the block design
make_wrapper -files [get_files ./${project_name}.srcs/sources_1/bd/block_design/block_design.bd] -top

# Add the generated wrapper file to the project
add_files -norecurse ./${project_name}.srcs/sources_1/bd/block_design/hdl/block_design_wrapper.v

# Set the wrapper as the top-level module for synthesis
set_property top block_design_wrapper [current_fileset]

# Update the compilation order to ensure proper dependency resolution
update_compile_order -fileset sources_1

# Launch implementation run and generate bitstream
launch_runs impl_1 -to_step write_bitstream
wait_on_run impl_1

# A failed implementation run does not necessarily make wait_on_run throw an
# error.  Check the final run state explicitly so `make build` cannot report a
# false success.
set impl_status [get_property STATUS [get_runs impl_1]]
if {![string match "*Complete!*" $impl_status]} {
    error "Implementation did not complete successfully: $impl_status"
}

# Preserve the timing, CDC, MTBF, methodology and DRC reports alongside the
# implementation artifacts.  These reports are generated from the routed design
# used for the bitstream, rather than from an earlier synthesis checkpoint.
open_run impl_1
set report_dir "./${project_name}.runs/impl_1/post_route_reports"
file mkdir $report_dir

report_timing_summary \
    -delay_type min_max \
    -report_unconstrained \
    -check_timing_verbose \
    -max_paths 10 \
    -file "${report_dir}/timing_summary.rpt"
report_cdc \
    -details \
    -file "${report_dir}/cdc.rpt"
report_synchronizer_mtbf \
    -file "${report_dir}/synchronizer_mtbf.rpt"
report_clock_interaction \
    -delay_type min_max \
    -file "${report_dir}/clock_interaction.rpt"
report_methodology \
    -file "${report_dir}/methodology.rpt"
report_drc \
    -file "${report_dir}/drc.rpt"

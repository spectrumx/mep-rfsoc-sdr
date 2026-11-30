# Generate the Step 5 synchronizer MTBF report from the completed routed run.

set project_name "mep-sdr"
open_project ./${project_name}.xpr

set impl_status [get_property STATUS [get_runs impl_1]]
if {![string match "*Complete!*" $impl_status]} {
    error "Implementation is not complete: $impl_status"
}

open_run impl_1
set report_dir "./${project_name}.runs/impl_1/step5_reports"
file mkdir $report_dir
report_synchronizer_mtbf \
    -file "${report_dir}/synchronizer_mtbf.rpt"


# TX chain simulation: build the Xilinx stream FIFO, switch and output FIFO
# with the block design's settings in a scratch project, then run
# tx_chain_tb once per run spec.
#
# vivado -mode batch -source tx_chain_sim.tcl -tclargs <work> <tb dir> \
#        <extra sim sources (comma list or "-")> <run> [<run> ...]
# run: <name>:<GENERIC>=<value>,<GENERIC>=<value>,...
# <work>/ip_config.tcl (from tx_chain_config.py bd2tcl) defines the IPs.

set work     [lindex $argv 0]
set tb_dir   [lindex $argv 1]
set extra    [lindex $argv 2]
set runs     [lrange $argv 3 end]

source [file join $work ip_config.tcl]

create_project -force tx_chain [file join $work proj] -part xczu48dr-ffvg1517-2-e

foreach mod {txc_stream_fifo txc_out_fifo txc_switch} {
    lassign [dict get $cfg $mod] ipname params
    create_ip -name $ipname -vendor xilinx.com -library ip -module_name $mod
    set props {}
    foreach {k v} $params { lappend props CONFIG.$k $v }
    set_property -dict $props [get_ips $mod]
    generate_target {simulation} [get_ips $mod]
}

# Every parameter of the created IPs, for the block-design drift check.
set fh [open [file join $work created_ip_params.txt] w]
foreach mod {txc_stream_fifo txc_out_fifo txc_switch} {
    foreach p [list_property [get_ips $mod] CONFIG.*] {
        puts $fh "$mod [string range $p 7 end] [get_property $p [get_ips $mod]]"
    }
}
close $fh

add_files -fileset sim_1 [file join $tb_dir tx_chain_tb.sv]
if {$extra ne "-"} {
    foreach f [split $extra ,] { add_files -fileset sim_1 $f }
    set_property verilog_define {WITH_HANDLER} [get_filesets sim_1]
}
set_property top tx_chain_tb [get_filesets sim_1]
set_property top_lib xil_defaultlib [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {all} -objects [get_filesets sim_1]

foreach run $runs {
    lassign [split $run :] name gens
    set generic {}
    foreach g [split $gens ,] { lappend generic $g }
    set_property generic $generic [get_filesets sim_1]
    puts "TX_CHAIN_RUN_START $name $generic"
    launch_simulation -simset sim_1 -mode behavioral
    close_sim -force
    puts "TX_CHAIN_RUN_END $name"
}

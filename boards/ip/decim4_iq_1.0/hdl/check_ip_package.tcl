# decim4_iq package check: the IP passes the packager's integrity check,
# appears in the catalog and synthesizes out of context; then a direct
# out-of-context synthesis of the HDL at the tile clock (31.25 ns) reports
# timing and utilization and writes the netlist for the post-synthesis
# simulation (sim_decim4_iq_postsynth.bash).
# vivado -mode batch -source check_ip_package.tcl -tclargs <ip_repo> <work>
set ip_repo [lindex $argv 0]
set work    [lindex $argv 1]
set hdl     [file join $ip_repo decim4_iq_1.0 hdl]

ipx::open_core [file join $ip_repo decim4_iq_1.0 component.xml]
set ok [ipx::check_integrity [ipx::current_core]]
puts "IP_INTEGRITY $ok"
foreach bi [ipx::get_bus_interfaces -of_objects [ipx::current_core]] {
    puts "IP_BUS_INTERFACE [get_property NAME $bi] [get_property ABSTRACTION_TYPE_NAME $bi] [get_property INTERFACE_MODE $bi]"
}
ipx::unload_core [ipx::current_core]
if {!$ok} { puts "FAIL: IP integrity check"; exit 1 }

create_project -force decim4_check [file join $work proj] -part xczu48dr-ffvg1517-2-e
set_property ip_repo_paths $ip_repo [current_project]
update_ip_catalog
create_ip -vlnv user.org:user:decim4_iq:1.0 -module_name decim4_check_ip
set_property XPM_LIBRARIES {XPM_CDC} [current_project]
generate_target {synthesis simulation} [get_ips decim4_check_ip]
create_ip_run [get_ips decim4_check_ip]
launch_runs decim4_check_ip_synth_1 -jobs 4
wait_on_run decim4_check_ip_synth_1
set st [get_property STATUS [get_runs decim4_check_ip_synth_1]]
puts "IP_SYNTH_STATUS $st"
if {![string match "*Complete!*" $st]} { puts "FAIL: IP out-of-context synthesis: $st"; exit 1 }
close_project

# direct out-of-context synthesis with the real clocks
read_verilog -sv [list \
    [file join $hdl decim4_ctrl.v] [file join $hdl decim4_round_sat.v] \
    [file join $hdl decim4_out_mux.v] [file join $hdl decim4_rail.v] \
    [file join $hdl decim4_iq.v]]
set fh [open [file join $work ooc.xdc] w]
puts $fh "create_clock -period 31.250 -name aclk \[get_ports aclk\]"
puts $fh "create_clock -period 10.000 -name ctrl_clk \[get_ports ctrl_clk\]"
puts $fh "set_clock_groups -asynchronous -group aclk -group ctrl_clk"
close $fh
read_xdc -mode out_of_context [file join $work ooc.xdc]
synth_design -top decim4_iq -part xczu48dr-ffvg1517-2-e -mode out_of_context \
    -include_dirs $hdl
report_utilization -file [file join $work utilization.rpt]
report_timing_summary -file [file join $work timing.rpt]
set fh [open [file join $work utilization.rpt]]
set rpt [read $fh]
close $fh
foreach line [split $rpt "\n"] {
    if {[regexp {^\|\s*(CLB LUTs|CLB Registers|DSPs|Block RAM Tile)\*?\s*\|\s*([0-9.]+)} $line -> what n]} {
        puts "IP_UTILIZATION $what $n"
    }
}
set wns [get_property SLACK [get_timing_paths -setup -max_paths 1]]
set whs [get_property SLACK [get_timing_paths -hold -max_paths 1]]
puts "IP_OOC_TIMING WNS $wns WHS $whs"
if {$wns eq "" || $wns < 0} { puts "FAIL: out-of-context setup timing at 31.25 ns: WNS $wns"; exit 1 }
write_verilog -force -mode funcsim [file join $work decim4_iq_funcsim.v]
puts "DECIM4_IQ_IP_PACKAGE_OK"

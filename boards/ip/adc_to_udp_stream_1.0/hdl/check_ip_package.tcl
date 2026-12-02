# Package check: the IP passes the IP packager's integrity check, appears in
# the catalog, generates and synthesizes out of context.
# vivado -mode batch -source check_ip_package.tcl -tclargs <ip_repo> <work>
set ip_repo [lindex $argv 0]
set work    [lindex $argv 1]

ipx::open_core [file join $ip_repo adc_to_udp_stream_1.0 component.xml]
set ok [ipx::check_integrity [ipx::current_core]]
puts "IP_INTEGRITY $ok"
foreach bi [ipx::get_bus_interfaces -of_objects [ipx::current_core]] {
    puts "IP_BUS_INTERFACE [get_property NAME $bi] [get_property ABSTRACTION_TYPE_NAME $bi] [get_property INTERFACE_MODE $bi]"
}
ipx::unload_core [ipx::current_core]
if {!$ok} { puts "FAIL: IP integrity check"; exit 1 }

create_project -force autus_check [file join $work proj] -part xczu48dr-ffvg1517-2-e
set_property ip_repo_paths $ip_repo [current_project]
update_ip_catalog
create_ip -vlnv user.org:user:adc_to_udp_stream:1.0 -module_name autus_check_ip
set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY XPM_FIFO} [current_project]
generate_target {synthesis simulation} [get_ips autus_check_ip]
create_ip_run [get_ips autus_check_ip]
launch_runs autus_check_ip_synth_1 -jobs 4
wait_on_run autus_check_ip_synth_1
set st [get_property STATUS [get_runs autus_check_ip_synth_1]]
puts "IP_SYNTH_STATUS $st"
if {![string match "*Complete!*" $st]} { puts "FAIL: IP out-of-context synthesis: $st"; exit 1 }
open_checkpoint [file join $work proj autus_check.runs autus_check_ip_synth_1 autus_check_ip.dcp]
report_utilization -file [file join $work utilization.rpt]
set fh [open [file join $work utilization.rpt]]
set rpt [read $fh]
close $fh
foreach line [split $rpt "\n"] {
    if {[regexp {^\|\s*(CLB LUTs|CLB Registers|Block RAM Tile)\*?\s*\|\s*([0-9.]+)} $line -> what n]} {
        puts "IP_UTILIZATION $what $n"
    }
}
puts "ADC_TO_UDP_STREAM_IP_PACKAGE_OK"

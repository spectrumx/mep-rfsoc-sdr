# IP package check: the packaged IP passes the IP packager's integrity check,
# appears in the catalog, generates and synthesizes out of context.
# vivado -mode batch -source check_ip_package.tcl -tclargs <ip_repo> <work>
set ip_repo [lindex $argv 0]
set work    [lindex $argv 1]

ipx::open_core [file join $ip_repo arp_icmp_handler_1.0 component.xml]
set ok [ipx::check_integrity [ipx::current_core]]
puts "IP_INTEGRITY $ok"
foreach bi [ipx::get_bus_interfaces -of_objects [ipx::current_core]] {
    puts "IP_BUS_INTERFACE [get_property NAME $bi] [get_property ABSTRACTION_TYPE_NAME $bi] [get_property INTERFACE_MODE $bi]"
}
ipx::unload_core [ipx::current_core]
if {!$ok} { puts "FAIL: IP integrity check"; exit 1 }

create_project -force aih_check [file join $work proj] -part xczu48dr-ffvg1517-2-e
set_property ip_repo_paths $ip_repo [current_project]
update_ip_catalog
create_ip -vlnv user.org:user:arp_icmp_handler:1.0 -module_name aih_check_ip
set_property XPM_LIBRARIES {XPM_CDC XPM_MEMORY} [current_project]
generate_target {synthesis simulation} [get_ips aih_check_ip]
create_ip_run [get_ips aih_check_ip]
launch_runs aih_check_ip_synth_1 -jobs 4
wait_on_run aih_check_ip_synth_1
set st [get_property STATUS [get_runs aih_check_ip_synth_1]]
puts "IP_SYNTH_STATUS $st"
if {![string match "*Complete!*" $st]} { puts "FAIL: IP out-of-context synthesis: $st"; exit 1 }
open_checkpoint [file join $work proj aih_check.runs aih_check_ip_synth_1 aih_check_ip.dcp]
report_utilization -file [file join $work utilization.rpt]
set fh [open [file join $work utilization.rpt]]
set rpt [read $fh]
close $fh
foreach line [split $rpt "\n"] {
    if {[regexp {^\|\s*(CLB LUTs|CLB Registers|Block RAM Tile)\*?\s*\|\s*([0-9.]+)} $line -> what n]} {
        puts "IP_UTILIZATION $what $n"
    }
}
puts "ARP_ICMP_HANDLER_IP_PACKAGE_OK"

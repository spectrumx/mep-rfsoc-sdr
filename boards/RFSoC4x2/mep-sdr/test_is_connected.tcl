open_project mep-sdr.xpr
set bd_file [get_files -of_objects [get_filesets sources_1] -filter {FILE_TYPE == "Block Designs" && NAME =~ */block_design.bd}]
if {[llength $bd_file] > 0} {
    open_bd_design [get_property NAME [lindex $bd_file 0]]
    
    # Test is_connected on specific pins
    set t0_pin [get_bd_pins -quiet pps_sync_ctrl_0/tile0_controlled_resetn]
    if {[llength $t0_pin] > 0} {
        set t0_result [catch {is_connected [lindex $t0_pin 0]} t0_err]
        puts "tile0_controlled_resetn: result=$t0_result value=$t0_result"
        if {$t0_result == 1} {
            puts "tile0_controlled_resetn err=$t0_err"
        }
    }
    
    set t2_pin [get_bd_pins -quiet pps_sync_ctrl_0/tile2_controlled_resetn]
    if {[llength $t2_pin] > 0} {
        set t2_result [catch {is_connected [lindex $t2_pin 0]} t2_err]
        puts "tile2_controlled_resetn: result=$t2_result"
    }
    
    # List unconnected pins
    puts "---"
    set all_pins [get_bd_pins]
    set unconn_count 0
    foreach pin $all_pins {
        set cell [get_property CELL_NAME $pin]
        set pname [get_property NAME $pin]
        if {[string match "*tile0_controlled*" $pname] || [string match "*tile2_controlled*" $pname]} {
            set cresult [catch {is_connected $pin} cerr]
            puts "$cell/$pname: is_connected=$cresult"
        }
    }
}
exit

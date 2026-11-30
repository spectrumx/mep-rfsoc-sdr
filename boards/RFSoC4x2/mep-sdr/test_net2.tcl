open_project mep-sdr.xpr
set bd_file [get_files -of_objects [get_filesets sources_1] -filter {FILE_TYPE == "Block Designs" && NAME =~ */block_design.bd}]
open_bd_design [get_property NAME [lindex $bd_file 0]]

# Get ports properly
puts "=== Ports ==="
set ports [get_bd_ports]
foreach port $ports {
    set pname [get_property NAME $port]
    if {[string match "*pps_comp*" $pname]} {
        puts "Port: $pname"
        # Get pins belonging to this port
        set port_dir [get_property DIR $port]
        puts "  DIR: $port_dir"
        # The port creates a net. Find it by checking all nets
    }
}

# Check the functional reset nets and the raw PPS comparator fork
puts "\n=== Relevant nets ==="
set all_nets [get_bd_nets]
foreach n $all_nets {
    set nn [get_property NAME $n]
    if {[string match "*pps_comp*" $nn] || [string match "*tile0_controlled*" $nn] || [string match "*tile2_controlled*" $nn]} {
        puts "Net: $nn"
        set n_pins [get_bd_pins -of_objects $n]
        puts "  Pins:"
        foreach pp $n_pins {
            puts "    CELL=[get_property CELL_NAME $pp] NAME=[get_property NAME $pp] IS_PORT=[get_property IS_PORT $pp]"
        }
    }
}

# Check instance pin for tile0_controlled_resetn
puts "\n=== tile0_controlled_resetn instance ==="
set inst_pin [get_bd_pins -quiet pps_sync_ctrl_0/tile0_controlled_resetn]
if {[llength $inst_pin] > 0} {
    set ip [lindex $inst_pin 0]
    puts "Pin: [get_property CELL_NAME $ip]/[get_property NAME $ip]"
    set pnet [get_property PARENT_NET $ip]
    puts "PARENT_NET: '$pnet'"
}

# Check tile2_controlled_resetn
puts "\n=== tile2_controlled_resetn instance ==="
set inst_pin [get_bd_pins -quiet pps_sync_ctrl_0/tile2_controlled_resetn]
if {[llength $inst_pin] > 0} {
    set ip [lindex $inst_pin 0]
    set pnet [get_property PARENT_NET $ip]
    puts "PARENT_NET: '$pnet'"
}

# generate_target
puts "\n=== generate_target ==="
set bd_bd [get_files -of_objects [get_filesets sources_1] -filter {NAME == block_design.bd}]
if {[llength $bd_bd] > 0} {
    generate_target all [lindex $bd_bd 0]
    puts "generate_target: success"
    
    # Find wrapper
    set all_srcs [get_files -of_objects [get_filesets sources_1]]
    foreach f $all_srcs {
        set fn [get_property NAME $f]
        if {[string match "*wrapper*" $fn]} {
            puts "Wrapper: $fn"
        }
    }
}

# Check address segments  
puts "\n=== Address segments ==="
set all_seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces]]
puts "Total segments: [llength $all_seg]"
foreach seg $all_seg {
    set sn [get_property NAME $seg]
    if {[string match "*pps_sync*" $sn] || [string match "*rfdc*" $sn] || [string match "*xxv*" $sn]} {
        puts "$sn: OFFSET=[get_property OFFSET $seg] RANGE=[get_property RANGE $seg]"
    }
}

exit

open_project mep-sdr.xpr
set bd_file [get_files -of_objects [get_filesets sources_1] -filter {FILE_TYPE == "Block Designs" && NAME =~ */block_design.bd}]
open_bd_design [get_property NAME [lindex $bd_file 0]]

set bd [current_bd_design]

# tile0_controlled_resetn
puts "=== tile0_controlled_resetn ==="
set t0_cell [get_bd_cells -quiet pps_sync_ctrl_0]
if {[llength $t0_cell] > 0} {
    set t0_pin [get_bd_pins -of_objects [lindex $t0_cell 0] -filter "NAME == tile0_controlled_resetn"]
    if {[llength $t0_pin] > 0} {
        set t0_pin [lindex $t0_pin 0]
        puts "Pin ref: $t0_pin"
        set t0_net [get_bd_nets -of_objects $t0_pin -quiet]
        puts "Connected net: $t0_net"
        if {[llength $t0_net] > 0} {
            set t0_net [lindex $t0_net 0]
            set t0_net_name [get_property NAME $t0_net]
            puts "Net name: $t0_net_name"
            set all_pins_on_net [get_bd_pins -of_objects $t0_net]
            puts "Pins on net:"
            foreach p $all_pins_on_net {
                puts "  [get_property CELL_NAME $p]/[get_property NAME $p]"
            }
        } else {
            puts "UNCONNECTED"
        }
    }
}

# tile2_controlled_resetn
puts "=== tile2_controlled_resetn ==="
set t2_pin [get_bd_pins -of_objects [lindex $t0_cell 0] -filter "NAME == tile2_controlled_resetn"]
if {[llength $t2_pin] > 0} {
    set t2_pin [lindex $t2_pin 0]
    set t2_net [get_bd_nets -of_objects $t2_pin -quiet]
    if {[llength $t2_net] > 0} {
        set t2_net [lindex $t2_net 0]
        set t2_net_name [get_property NAME $t2_net]
        puts "Net name: $t2_net_name"
        set all_pins_on_net [get_bd_pins -of_objects $t2_net]
        foreach p $all_pins_on_net {
            puts "  [get_property CELL_NAME $p]/[get_property NAME $p]"
        }
    } else {
        puts "UNCONNECTED"
    }
}

puts "=== removed Step 3 sidecar probes ==="
foreach removed_port {pps_reset_probe_n pps_led pps_trig_in} {
    if {[llength [get_bd_ports -quiet $removed_port]] > 0} {
        puts "UNEXPECTED: $removed_port still exists"
    } else {
        puts "$removed_port absent as expected"
    }
}

# rfdc/m0_axis_aresetn
puts "=== rfdc/m0_axis_aresetn ==="
set rfdc_cell [get_bd_cells -quiet rfdc]
if {[llength $rfdc_cell] > 0} {
    set r0_pin [get_bd_pins -of_objects [lindex $rfdc_cell 0] -filter "NAME == m0_axis_aresetn"]
    if {[llength $r0_pin] > 0} {
        set r0_pin [lindex $r0_pin 0]
        set r0_net [get_bd_nets -of_objects $r0_pin -quiet]
        if {[llength $r0_net] > 0} {
            set r0_net [lindex $r0_net 0]
            set r0_net_name [get_property NAME $r0_net]
            puts "Net name: $r0_net_name"
            set all_pins_on_net [get_bd_pins -of_objects $r0_net]
            foreach p $all_pins_on_net {
                puts "  [get_property CELL_NAME $p]/[get_property NAME $p]"
            }
        } else {
            puts "UNCONNECTED"
        }
    }
}

# rfdc/m2_axis_aresetn
puts "=== rfdc/m2_axis_aresetn ==="
if {[llength $rfdc_cell] > 0} {
    set r2_pin [get_bd_pins -of_objects [lindex $rfdc_cell 0] -filter "NAME == m2_axis_aresetn"]
    if {[llength $r2_pin] > 0} {
        set r2_pin [lindex $r2_pin 0]
        set r2_net [get_bd_nets -of_objects $r2_pin -quiet]
        if {[llength $r2_net] > 0} {
            set r2_net [lindex $r2_net 0]
            set r2_net_name [get_property NAME $r2_net]
            puts "Net name: $r2_net_name"
            set all_pins_on_net [get_bd_pins -of_objects $r2_net]
            foreach p $all_pins_on_net {
                puts "  [get_property CELL_NAME $p]/[get_property NAME $p]"
            }
        } else {
            puts "UNCONNECTED"
        }
    }
}

# pps_comp_in
puts "=== pps_comp_in ==="
set pc_port [get_bd_ports -quiet pps_comp_in]
if {[llength $pc_port] > 0} {
    set pc_port [lindex $pc_port 0]
    set pc_nets [get_bd_nets -of_objects $pc_port -quiet]
    if {[llength $pc_nets] > 0} {
        set pc_net [lindex $pc_nets 0]
        set pc_net_name [get_property NAME $pc_net]
        puts "Net name: $pc_net_name"
        set all_pins_on_net [get_bd_pins -of_objects $pc_net]
        foreach p $all_pins_on_net {
            puts "  [get_property CELL_NAME $p]/[get_property NAME $p]"
        }
    } else {
        puts "UNCONNECTED"
    }
}

# The separate AH13 sidecar input remains removed. The pps_comp_in listing
# above must include both util_ds_buf_0/BUFG_I and pps_sync_ctrl_0/pps_async.

# Address segments
puts "=== Address segments ==="
set all_seg [get_bd_addr_segs -of_objects [get_bd_addr_spaces]]
foreach seg $all_seg {
    set sn [get_property NAME $seg]
    set sa [get_property OFFSET $seg]
    set sr [get_property RANGE $seg]
    puts "  $sn @ 0x[format "%08X" $sa] (0x[format "%08X" $sr] = [expr {$sr/1024}] KiB)"
}

exit

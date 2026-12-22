open_project mep-sdr.xpr
set bd_file [get_files -of_objects [get_filesets sources_1] -filter {FILE_TYPE == "Block Designs" && NAME =~ */block_design.bd}]
open_bd_design [get_property NAME [lindex $bd_file 0]]

# Check the functional tile-0 reset net.
set inst_pin [get_bd_pins -quiet pps_sync_ctrl_0/tile0_controlled_resetn]
puts "\nInstance pin: $inst_pin"
set inst_nets [get_bd_nets -quiet -of_objects [lindex $inst_pin 0]]
puts "Instance net: '$inst_nets'"

puts "\n=== Functional reset nets ==="
set all_nets [get_bd_nets]
puts "Total BD nets: [llength $all_nets]"
foreach n $all_nets {
    set nn [get_property NAME $n]
    if {[string match "*tile0_controlled*" $nn] || [string match "*tile2_controlled*" $nn]} {
        puts "  Net: $nn"
        set n_pins [get_bd_pins -of_objects $n]
        puts "    Pins: $n_pins"
        foreach pp $n_pins {
            puts "      [get_property CELL_NAME $pp]/[get_property NAME $pp] (IS_PORT=[get_property IS_PORT $pp])"
        }
    }
}

# Now check generate_target
puts "\n=== generate_target ==="
set hier [get_bd_cells /]
puts "hier type: [get_property TYPE $hier]"
puts "hier name: [get_property NAME $hier]"
puts "hier ref: [get_property REF $hier]"
# generate_target needs a file, not a cell
set bd_bd [get_files -of_objects [get_filesets sources_1] -filter {NAME == block_design.bd}]
if {[llength $bd_bd] > 0} {
    puts "BD file: [get_property NAME [lindex $bd_bd 0]]"
    puts "BD file TYPE: [get_property TYPE [lindex $bd_bd 0]]"
}
# Try with the BD file
generate_target all [lindex $bd_bd 0]
puts "generate_target result: success"

# Check if wrapper was generated
set all_srcs [get_files -of_objects [get_filesets sources_1]]
foreach f $all_srcs {
    set fn [get_property NAME $f]
    if {[string match "*wrapper*" $fn]} {
        puts "Wrapper found: $fn"
    }
}

exit

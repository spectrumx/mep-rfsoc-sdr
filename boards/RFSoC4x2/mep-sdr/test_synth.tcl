open_project mep-sdr.xpr
set bd_file [get_files -of_objects [get_filesets sources_1] -filter {FILE_TYPE == "Block Designs" && NAME =~ */block_design.bd}]
open_bd_design [get_property NAME [lindex $bd_file 0]]

# Try synth_ip on the BD
set bd [get_bd_files block_design.bd]
if {[llength $bd] > 0} {
    puts "BD file: [get_property NAME [lindex $bd 0]]"
    set syn_ip [catch {synth_ip [lindex $bd 0]} err]
    puts "synth_ip result: $syn_ip"
    if {$syn_ip != 0} { puts "err: $err" }
    
    # Check if wrapper was created
    set src_files [get_files -of_objects [get_filesets sources_1]]
    foreach f $src_files {
        set fn [get_property NAME $f]
        if {[string match "*wrapper*" $fn] || [string match "*block_design*" $fn]} {
            if {[string match "*.bd" $fn] == 0} {
                puts "Generated file: $fn"
                set_property top $fn [current_fileset]
            }
        }
    }
    update_compile_order -fileset sources_1
}

# Check if we can run synth_design -rtl now
puts "Top: [get_property top [current_fileset]]"
set sr [catch {synth_design -rtl 2>&1} s_err]
puts "synth_design result: $sr"
if {$sr != 0} { puts "err: $s_err" }

exit

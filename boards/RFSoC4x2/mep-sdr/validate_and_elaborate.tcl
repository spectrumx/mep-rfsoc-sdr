# Step 5.1: validate the functional PPS-controlled RFDC reset topology.

set failure_count 0

proc record_check {condition message} {
    upvar #0 failure_count failure_count
    if {$condition} {
        puts "  PASS: $message"
    } else {
        puts "  FAIL: $message"
        incr failure_count
    }
}

proc pin_net {pin_path} {
    set pins [get_bd_pins -quiet $pin_path]
    if {[llength $pins] != 1} {
        return ""
    }
    set nets [get_bd_nets -quiet -of_objects [lindex $pins 0]]
    if {[llength $nets] != 1} {
        return ""
    }
    return [lindex $nets 0]
}

proc pin_paths_on_net {net} {
    set paths {}
    if {$net eq ""} {
        return $paths
    }
    foreach pin [get_bd_pins -quiet -of_objects $net] {
        lappend paths [string trimleft $pin "/"]
    }
    return [lsort $paths]
}

proc port_names_on_net {net} {
    set names {}
    if {$net eq ""} {
        return $names
    }
    foreach port [get_bd_ports -quiet -of_objects $net] {
        lappend names [string trimleft $port "/"]
    }
    return [lsort $names]
}

proc lists_equal {actual expected} {
    return [string equal [lsort $actual] [lsort $expected]]
}

proc bd_hex_to_int {value} {
    set digits [string map {0x "" 0X ""} $value]
    if {[scan $digits %x parsed] != 1} {
        error "not a hexadecimal integer: $value"
    }
    return $parsed
}

open_project mep-sdr.xpr

set bd_files [get_files -of_objects [get_filesets sources_1] \
              -filter {FILE_TYPE == "Block Designs" && NAME =~ */block_design.bd}]
if {[llength $bd_files] != 1} {
    puts "FATAL: expected exactly one block_design.bd"
    exit 1
}
set bd_file [lindex $bd_files 0]
open_bd_design [get_property NAME $bd_file]

puts "=========================================="
puts "Step 5.1: Functional RFDC Reset Validation"
puts "=========================================="

puts "\n--- 1. Block-design validation ---"
set validate_result [catch {validate_bd_design} validate_error]
if {$validate_result != 0} {
    puts "  ERROR: $validate_error"
}
record_check [expr {$validate_result == 0}] "validate_bd_design completed"

puts "\n--- 2. Controller instance and AXI address ---"
set pps_cells [get_bd_cells -quiet pps_sync_ctrl_0]
set controller_ok [expr {[llength $pps_cells] == 1}]
record_check $controller_ok "one pps_sync_ctrl_0 instance exists"
if {$controller_ok} {
    record_check [expr {[get_property VLNV [lindex $pps_cells 0]] eq \
                        "user.org:user:pps_sync_ctrl:1.0"}] \
                 "controller VLNV is user.org:user:pps_sync_ctrl:1.0"
}

set all_segments [get_bd_addr_segs -of_objects [get_bd_addr_spaces]]
set pps_segments {}
foreach segment $all_segments {
    if {[string match "*pps_sync_ctrl*" [get_property NAME $segment]]} {
        lappend pps_segments $segment
    }
}
set segment_ok [expr {[llength $pps_segments] == 1}]
record_check $segment_ok "one controller AXI segment exists"
set address_ok 0
set overlap_found 0
if {$segment_ok} {
    set pps_segment [lindex $pps_segments 0]
    set pps_offset [bd_hex_to_int [get_property OFFSET $pps_segment]]
    set pps_range [bd_hex_to_int [get_property RANGE $pps_segment]]
    set address_ok [expr {$pps_offset == 0xA0070000 &&
                          $pps_range == 0x00010000}]
    foreach other $all_segments {
        if {$other eq $pps_segment} {
            continue
        }
        set parse_failed [catch {
            set other_offset [bd_hex_to_int [get_property OFFSET $other]]
            set other_range [bd_hex_to_int [get_property RANGE $other]]
        }]
        if {!$parse_failed &&
            ($other_offset < ($pps_offset + $pps_range)) &&
            ($pps_offset < ($other_offset + $other_range))} {
            puts "  OVERLAP: [get_property NAME $other]"
            set overlap_found 1
        }
    }
}
record_check $address_ok "controller is mapped at 0xA0070000/64 KiB"
record_check [expr {!$overlap_found}] "controller AXI segment does not overlap"

puts "\n--- 3. Production top-level ports ---"
set pps_comp_ports [get_bd_ports -quiet pps_comp_in]
record_check [expr {[llength $pps_comp_ports] == 1 &&
                    [get_property DIR [lindex $pps_comp_ports 0]] eq "I"}] \
             "pps_comp_in is the single PPS input"
foreach removed_port {pps_trig_in pps_reset_probe_n pps_led} {
    record_check [expr {[llength [get_bd_ports -quiet $removed_port]] == 0}] \
                 "$removed_port is absent"
}

puts "\n--- 4. Raw AJ13 and legacy BUFG PPS nets ---"
set raw_net [pin_net pps_sync_ctrl_0/pps_async]
set expected_raw_pins [list \
    pps_sync_ctrl_0/pps_async \
    util_ds_buf_0/BUFG_I]
set expected_raw_ports [list pps_comp_in]
set raw_ok [expr {$raw_net ne "" &&
                  [lists_equal [pin_paths_on_net $raw_net] $expected_raw_pins] &&
                  [lists_equal [port_names_on_net $raw_net] $expected_raw_ports]}]
record_check $raw_ok \
             "raw AJ13 reaches only BUFG_I and pps_sync_ctrl_0/pps_async"

set legacy_net [pin_net util_ds_buf_0/BUFG_O]
set expected_legacy_pins [list \
    adc_to_udp_stream_A/pps_comp \
    adc_to_udp_stream_B/pps_comp \
    adc_to_udp_stream_C/pps_comp \
    adc_to_udp_stream_D/pps_comp \
    util_ds_buf_0/BUFG_O]
set expected_legacy_ports [list led_0]
set legacy_ok [expr {$legacy_net ne "" &&
                     [lists_equal [pin_paths_on_net $legacy_net] \
                                  $expected_legacy_pins] &&
                     [lists_equal [port_names_on_net $legacy_net] \
                                  $expected_legacy_ports] &&
                     $legacy_net ne $raw_net}]
record_check $legacy_ok \
             "legacy BUFG output still reaches LED0 and all four UDP PPS inputs"

puts "\n--- 5. Controlled RFDC reset nets ---"
set tile0_controlled_net [pin_net pps_sync_ctrl_0/tile0_controlled_resetn]
set tile2_controlled_net [pin_net pps_sync_ctrl_0/tile2_controlled_resetn]
set expected_tile0_controlled [list \
    pps_sync_ctrl_0/tile0_controlled_resetn \
    rfdc/m0_axis_aresetn]
set expected_tile2_controlled [list \
    pps_sync_ctrl_0/tile2_controlled_resetn \
    rfdc/m2_axis_aresetn]
set tile0_controlled_ok [expr {$tile0_controlled_net ne "" &&
    [lists_equal [pin_paths_on_net $tile0_controlled_net] \
                 $expected_tile0_controlled] &&
    [llength [port_names_on_net $tile0_controlled_net]] == 0}]
set tile2_controlled_ok [expr {$tile2_controlled_net ne "" &&
    [lists_equal [pin_paths_on_net $tile2_controlled_net] \
                 $expected_tile2_controlled] &&
    [llength [port_names_on_net $tile2_controlled_net]] == 0}]
record_check $tile0_controlled_ok \
             "tile0 controlled reset drives only rfdc/m0_axis_aresetn"
record_check $tile2_controlled_ok \
             "tile2 controlled reset drives only rfdc/m2_axis_aresetn"
record_check [expr {$tile0_controlled_net ne "" &&
                    $tile2_controlled_net ne "" &&
                    $tile0_controlled_net ne $tile2_controlled_net}] \
             "tile controlled-reset nets are independent"

set rfdc0_net [pin_net rfdc/m0_axis_aresetn]
set rfdc2_net [pin_net rfdc/m2_axis_aresetn]
record_check [expr {$rfdc0_net ne "" &&
                    $rfdc0_net eq $tile0_controlled_net}] \
             "RFDC tile 0 AXIS reset uses tile0_controlled_resetn"
record_check [expr {$rfdc2_net ne "" &&
                    $rfdc2_net eq $tile2_controlled_net}] \
             "RFDC tile 2 AXIS reset uses tile2_controlled_resetn"

puts "\n--- 6. Unchanged downstream/base reset topology ---"
set tile0_base_net [pin_net pps_sync_ctrl_0/tile0_base_resetn]
set expected_tile0_base [list \
    adc_to_udp_stream_C/s01_axis_aresetn \
    adc_to_udp_stream_D/s01_axis_aresetn \
    axis_combiner_C/aresetn \
    axis_combiner_D/aresetn \
    axis_subset_converter_C/aresetn \
    axis_subset_converter_D/aresetn \
    pps_sync_ctrl_0/tile0_base_resetn \
    proc_sys_reset_0/peripheral_aresetn]
set tile0_base_ok [expr {$tile0_base_net ne "" &&
    [lists_equal [pin_paths_on_net $tile0_base_net] $expected_tile0_base] &&
    [llength [port_names_on_net $tile0_base_net]] == 0 &&
    $tile0_base_net ne $tile0_controlled_net}]
record_check $tile0_base_ok \
             "tile 0 downstream/base reset endpoints are unchanged"

set tile2_base_net [pin_net pps_sync_ctrl_0/tile2_base_resetn]
set expected_tile2_base [list \
    adc_to_udp_stream_A/s01_axis_aresetn \
    adc_to_udp_stream_B/s01_axis_aresetn \
    axis_combiner_A/aresetn \
    axis_combiner_B/aresetn \
    axis_subset_converter_A/aresetn \
    axis_subset_converter_B/aresetn \
    pps_sync_ctrl_0/tile2_base_resetn \
    rst_307M2/peripheral_aresetn]
set tile2_base_ok [expr {$tile2_base_net ne "" &&
    [lists_equal [pin_paths_on_net $tile2_base_net] $expected_tile2_base] &&
    [llength [port_names_on_net $tile2_base_net]] == 0 &&
    $tile2_base_net ne $tile2_controlled_net}]
record_check $tile2_base_ok \
             "tile 2 downstream/base reset endpoints are unchanged"

puts "\n--- 7. Status outputs remain software-only ---"
foreach status_pin {tile0_started tile2_started} {
    set status_nets [get_bd_nets -quiet -of_objects \
                     [get_bd_pins -quiet pps_sync_ctrl_0/$status_pin]]
    record_check [expr {[llength $status_nets] == 0}] \
                 "pps_sync_ctrl_0/$status_pin has no fabric consumer"
}

puts "\n--- 8. Output products, wrapper, and RTL elaboration ---"
set target_result [catch {generate_target all [get_files $bd_file]} \
                         target_error]
if {$target_result != 0} {
    puts "  ERROR: $target_error"
}
record_check [expr {$target_result == 0}] \
             "block-design output products generated"

set wrapper_result [catch {make_wrapper -files [get_files $bd_file] -top} \
                          wrapper_error]
if {$wrapper_result != 0} {
    puts "  ERROR: $wrapper_error"
}
record_check [expr {$wrapper_result == 0}] "HDL wrapper generated"

set wrapper_path "[get_property directory [current_project]]/mep-sdr.gen/sources_1/bd/block_design/hdl/block_design_wrapper.v"
if {[file exists $wrapper_path]} {
    add_files -norecurse $wrapper_path
    set_property top block_design_wrapper [current_fileset]
}
update_compile_order -fileset sources_1

# The custom block-design IPs are synthesized out of context. Complete the
# project synthesis run first so standalone RTL elaboration can resolve those
# generated modules/checkpoints.
set synth_runs [get_runs -quiet synth_1]
set synth_run_ok 0
if {[llength $synth_runs] == 1} {
    set synth_run [lindex $synth_runs 0]
    set synth_status [get_property STATUS $synth_run]
    if {![string match "*Complete!*" $synth_status]} {
        set launch_result [catch {launch_runs $synth_run -jobs 4} launch_error]
        if {$launch_result != 0} {
            puts "  ERROR: $launch_error"
        } else {
            wait_on_run $synth_run
            set synth_status [get_property STATUS $synth_run]
        }
    }
    set synth_run_ok [string match "*Complete!*" $synth_status]
    puts "  synth_1 status: $synth_status"
}
record_check $synth_run_ok "synth_1 completed for custom IP checkpoints"

set rtl_result [catch {synth_design -rtl} rtl_error]
if {$rtl_result != 0} {
    puts "  ERROR: $rtl_error"
}
record_check [expr {$rtl_result == 0}] "synth_design -rtl completed"

puts "\n=========================================="
puts "Step 5.1 Validation Summary"
puts "=========================================="
puts "Failures: $failure_count"

if {$failure_count == 0} {
    puts "STEP5.1_FUNCTIONAL_RESET_GATE_PASS"
    exit 0
} else {
    puts "STEP5.1_FUNCTIONAL_RESET_GATE_FAIL"
    exit 1
}

# Validate the functional PPS-controlled RFDC reset topology.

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
puts "Functional RFDC Reset Validation"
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
set pps_in_ports [get_bd_ports -quiet pps_in]
record_check [expr {[llength $pps_in_ports] == 1 &&
                    [get_property DIR [lindex $pps_in_ports 0]] eq "I"}] \
             "pps_in is the single PPS input"
foreach removed_port {pps_comp_in pps_trig_in pps_reset_probe_n} {
    record_check [expr {[llength [get_bd_ports -quiet $removed_port]] == 0}] \
                 "$removed_port is absent"
}
record_check [expr {[llength [get_bd_cells -quiet util_ds_buf_0]] == 0}] \
             "the PPS BUFG (util_ds_buf_0) is absent"

puts "\n--- 4. PPS nets: pin, strobes, sampling MMCMs, LED ---"
set raw_net [pin_net pps_sync_ctrl_0/pps_async]
set raw_ok [expr {$raw_net ne "" &&
                  [lists_equal [pin_paths_on_net $raw_net] \
                               [list pps_sync_ctrl_0/pps_async]] &&
                  [lists_equal [port_names_on_net $raw_net] [list pps_in]]}]
record_check $raw_ok "pps_in reaches only pps_sync_ctrl_0/pps_async"

foreach {tile streams} {0 {C D} 2 {A B}} {
    set strobe_net [pin_net pps_sync_ctrl_0/tile${tile}_pps]
    set expected [list pps_sync_ctrl_0/tile${tile}_pps]
    foreach s $streams {
        lappend expected adc_to_udp_stream_$s/pps_tile
    }
    record_check [expr {$strobe_net ne "" &&
                        [lists_equal [pin_paths_on_net $strobe_net] $expected] &&
                        [llength [port_names_on_net $strobe_net]] == 0}] \
                 "tile$tile PPS strobe reaches only streams [join $streams {, }]"

    set tile_clk_net [pin_net pps_sync_ctrl_0/tile${tile}_clk]
    record_check [expr {$tile_clk_net ne "" &&
                        $tile_clk_net eq [pin_net clk_wiz_pps$tile/clk_in1] &&
                        $tile_clk_net eq [pin_net rfdc/clk_adc$tile]}] \
                 "clk_wiz_pps$tile is driven by the tile $tile ADC clock"
    record_check [expr {[pin_net clk_wiz_pps$tile/clk_out1] ne "" &&
                        [pin_net clk_wiz_pps$tile/clk_out1] eq
                        [pin_net pps_sync_ctrl_0/tile${tile}_fast_clk]}] \
                 "clk_wiz_pps$tile drives tile${tile}_fast_clk"
    record_check [expr {[pin_net clk_wiz_pps$tile/locked] ne "" &&
                        [pin_net clk_wiz_pps$tile/locked] eq
                        [pin_net pps_sync_ctrl_0/tile${tile}_fast_locked] &&
                        [pin_net clk_wiz_pps$tile/reset] ne "" &&
                        [pin_net clk_wiz_pps$tile/reset] eq
                        [pin_net pps_sync_ctrl_0/tile${tile}_fast_reset]}] \
                 "clk_wiz_pps$tile lock and reset connect to pps_sync_ctrl_0"
}

set led_net [pin_net pps_sync_ctrl_0/pps_led]
record_check [expr {$led_net ne "" &&
                    [lists_equal [port_names_on_net $led_net] [list led_0]]}] \
             "LED0 shows the synchronized PPS level"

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
    decim4_C/aresetn \
    decim4_D/aresetn \
    pps_sync_ctrl_0/tile0_base_resetn \
    proc_sys_reset_0/peripheral_aresetn]
set tile0_base_ok [expr {$tile0_base_net ne "" &&
    [lists_equal [pin_paths_on_net $tile0_base_net] $expected_tile0_base] &&
    [llength [port_names_on_net $tile0_base_net]] == 0 &&
    $tile0_base_net ne $tile0_controlled_net}]
record_check $tile0_base_ok \
             "tile 0 downstream/base reset endpoints are unchanged (plus decim4_C/D)"

set tile2_base_net [pin_net pps_sync_ctrl_0/tile2_base_resetn]
set expected_tile2_base [list \
    adc_to_udp_stream_A/s01_axis_aresetn \
    adc_to_udp_stream_B/s01_axis_aresetn \
    axis_combiner_A/aresetn \
    axis_combiner_B/aresetn \
    axis_subset_converter_A/aresetn \
    axis_subset_converter_B/aresetn \
    decim4_A/aresetn \
    decim4_B/aresetn \
    pps_sync_ctrl_0/tile2_base_resetn \
    rst_307M2/peripheral_aresetn]
set tile2_base_ok [expr {$tile2_base_net ne "" &&
    [lists_equal [pin_paths_on_net $tile2_base_net] $expected_tile2_base] &&
    [llength [port_names_on_net $tile2_base_net]] == 0 &&
    $tile2_base_net ne $tile2_controlled_net}]
record_check $tile2_base_ok \
             "tile 2 downstream/base reset endpoints are unchanged (plus decim4_A/B)"

puts "\n--- 7. Status outputs remain software-only ---"
foreach status_pin {tile0_started tile2_started} {
    set status_nets [get_bd_nets -quiet -of_objects \
                     [get_bd_pins -quiet pps_sync_ctrl_0/$status_pin]]
    record_check [expr {[llength $status_nets] == 0}] \
                 "pps_sync_ctrl_0/$status_pin has no fabric consumer"
}

puts "\n--- 8. ARP/ICMP handler integration ---"
proc intf_peers {pin_path} {
    set pins [get_bd_intf_pins -quiet $pin_path]
    if {[llength $pins] != 1} { return {} }
    set nets [get_bd_intf_nets -quiet -of_objects [lindex $pins 0]]
    if {[llength $nets] != 1} { return {} }
    set peers {}
    foreach p [get_bd_intf_pins -quiet -of_objects [lindex $nets 0]] {
        set name [string trimleft $p "/"]
        if {$name ne [string trimleft $pin_path "/"]} { lappend peers $name }
    }
    return [lsort $peers]
}
set aih_cells [get_bd_cells -quiet arp_icmp_handler_0]
record_check [expr {[llength $aih_cells] == 1 &&
                    [get_property VLNV [lindex $aih_cells 0]] eq "user.org:user:arp_icmp_handler:1.0"}] \
             "one arp_icmp_handler_0 (user.org:user:arp_icmp_handler:1.0)"
# The board crosses QSFP lane 0's receive pair to GT X0Y7, so the handler
# receives from XXV core 1 (X0Y7) while core 0 (X0Y4) transmits.
set xxv [get_bd_cells xxv_ethernet_0]
record_check [expr {[get_property CONFIG.NUM_OF_CORES $xxv] == 2 &&
                    [get_property CONFIG.LANE1_GT_LOC $xxv] eq "X0Y4" &&
                    [get_property CONFIG.LANE2_GT_LOC $xxv] eq "X0Y7"}] \
             "xxv_ethernet_0 has core 0 on X0Y4 and core 1 on X0Y7"
record_check [lists_equal [intf_peers arp_icmp_handler_0/S_AXIS_RX] {xxv_ethernet_0/axis_rx_1}] \
             "handler S_AXIS_RX is fed by xxv_ethernet_0/axis_rx_1 (X0Y7)"
record_check [lists_equal [intf_peers xxv_ethernet_0/s_axi_1] {ps8_0_axi_periph/M10_AXI}] \
             "xxv_ethernet_0/s_axi_1 is on ps8_0_axi_periph/M10_AXI"
record_check [lists_equal [intf_peers arp_icmp_handler_0/M_AXIS_TX] {axis_switch_0/S04_AXIS}] \
             "handler M_AXIS_TX drives axis_switch_0/S04_AXIS"
record_check [lists_equal [intf_peers arp_icmp_handler_0/S00_AXI] {ps8_0_axi_periph/M09_AXI}] \
             "handler S00_AXI is on ps8_0_axi_periph/M09_AXI"
foreach {sw fifo} {S00_AXIS axis_data_fifo_A/M_AXIS S01_AXIS axis_data_fifo_B/M_AXIS
                   S02_AXIS axis_data_fifo_C/M_AXIS S03_AXIS axis_data_fifo_D/M_AXIS} {
    record_check [lists_equal [intf_peers axis_switch_0/$sw] [list $fifo]] \
                 "axis_switch_0/$sw still fed by $fifo"
}
record_check [lists_equal [intf_peers axis_switch_0/M00_AXIS] {axis_data_fifo_0/S_AXIS}] \
             "axis_switch_0/M00_AXIS still feeds axis_data_fifo_0"
record_check [lists_equal [intf_peers xxv_ethernet_0/axis_tx_0] {axis_data_fifo_0/M_AXIS}] \
             "xxv_ethernet_0/axis_tx_0 still fed by axis_data_fifo_0"
record_check [expr {[get_property CONFIG.NUM_SI [get_bd_cells axis_switch_0]] == 5}] \
             "axis_switch_0 has 5 inputs"
foreach {pin ref} {arp_icmp_handler_0/rx_aclk     xxv_ethernet_0/rx_clk_out_1
                   arp_icmp_handler_0/rx_aclk     xxv_ethernet_0/rx_core_clk_1
                   arp_icmp_handler_0/rx_reset    xxv_ethernet_0/user_rx_reset_1
                   arp_icmp_handler_0/tx_aclk     xxv_ethernet_0/tx_clk_out_0
                   arp_icmp_handler_0/tx_aresetn  axis_switch_0/aresetn
                   arp_icmp_handler_0/s00_axi_aclk    pps_sync_ctrl_0/s00_axi_aclk
                   arp_icmp_handler_0/s00_axi_aresetn pps_sync_ctrl_0/s00_axi_aresetn} {
    set n [pin_net $pin]
    record_check [expr {$n ne "" && $n eq [pin_net $ref]}] "$pin is on the same net as $ref"
}
# Stream addresses: defined once in the handler and wired to all four
# streams, on the clock their header logic runs on.
foreach port {src_mac src_ip dst_ip dst_mac dst_valid} {
    set want [list arp_icmp_handler_0/$port]
    foreach st {A B C D} { lappend want adc_to_udp_stream_$st/$port }
    record_check [lists_equal [pin_paths_on_net [pin_net arp_icmp_handler_0/$port]] $want] \
                 "arp_icmp_handler_0/$port drives exactly the four streams' $port"
}
foreach st {A B C D} {
    set n [pin_net adc_to_udp_stream_$st/m00_axis_aclk]
    record_check [expr {$n ne "" && $n eq [pin_net arp_icmp_handler_0/tx_aclk]}] \
                 "adc_to_udp_stream_$st/m00_axis_aclk is on the handler's tx_aclk net"
}
# Build-time addresses: the handler's parameters are valid, and match any
# ETH_MAC / ETH_IP / ETH_DST_IP given now (the project fixes them when it is
# created, so a value given only to validate would be silently ignored).
proc norm_hex {v} {
    set v [string tolower [string map {0x "" 0X ""} $v]]
    set v [string trimleft $v 0]
    return [expr {$v eq "" ? "0" : $v}]
}
set eth_script [file join [file dirname [file normalize [info script]]] eth_addr.tcl]
set eth_err ""
set eth_ok [expr {![catch {source $eth_script} eth_err]}]
record_check $eth_ok "eth_addr.tcl accepts the build-time addresses ($eth_err)"
set aih [get_bd_cells -quiet arp_icmp_handler_0]
set proj_vals [dict create \
    MEP_ETH_MAC    [get_property CONFIG.MAC_ADDR $aih] \
    MEP_ETH_IP     [get_property CONFIG.DEFAULT_IP $aih] \
    MEP_ETH_DST_IP [get_property CONFIG.DEFAULT_DST_IP $aih]]
puts "  INFO: project addresses MAC_ADDR=[dict get $proj_vals MEP_ETH_MAC]\
      DEFAULT_IP=[dict get $proj_vals MEP_ETH_IP] DEFAULT_DST_IP=[dict get $proj_vals MEP_ETH_DST_IP]"
set mac12 [string range "000000000000[norm_hex [dict get $proj_vals MEP_ETH_MAC]]" end-11 end]
set first_byte [scan [string range $mac12 0 1] %x]
record_check [expr {($first_byte & 1) == 0 && [norm_hex [dict get $proj_vals MEP_ETH_MAC]] ne "0"}] \
             "MAC_ADDR is a unicast, non-zero address"
if {$eth_ok} {
    foreach {var key} {MEP_ETH_MAC mac_hex MEP_ETH_IP ip_hex MEP_ETH_DST_IP dst_ip_hex} {
        if {[eth_addr::overridden $var]} {
            set given [norm_hex [dict get $eth_addr_values $key]]
            set have [norm_hex [dict get $proj_vals $var]]
            record_check [expr {$given eq $have}] \
                "[string range $var 4 end] given now matches the project (run make project [string range $var 4 end]=... to change it)"
        }
    }
}
# Address map: the handler at 0xA0060000/64 KiB and XXV core 1 at
# 0xA00D0000/64 KiB, every other segment where it was before this change.
# Entries name a cell or a cell's slave interface.
set expected_segments {
    arp_icmp_handler_0 0xA0060000 0x00010000
    axi_gpio_decim 0xA00E0000 0x00010000
    adc_to_udp_stream_A 0xA0030000 0x00010000
    adc_to_udp_stream_B 0xA0020000 0x00010000
    adc_to_udp_stream_C 0xA0040000 0x00010000
    adc_to_udp_stream_D 0xA00C0000 0x00010000
    function_gen_to_dac_A 0xA0050000 0x00010000
    function_gen_to_dac_B 0xA0000000 0x00010000
    pps_sync_ctrl_0 0xA0070000 0x00010000
    rfdc 0xA0080000 0x00040000
    xxv_ethernet_0/s_axi_0 0xA0010000 0x00010000
    xxv_ethernet_0/s_axi_1 0xA00D0000 0x00010000
}
foreach {cell offset range} $expected_segments {
    set found {}
    foreach segment $all_segments {
        set slave [get_bd_addr_segs -quiet -of_objects $segment]
        if {[string match "/${cell}/*" $slave]} { lappend found $segment }
    }
    set ok [expr {[llength $found] == 1}]
    if {$ok} {
        set seg [lindex $found 0]
        set ok [expr {[bd_hex_to_int [get_property OFFSET $seg]] == $offset &&
                      [bd_hex_to_int [get_property RANGE $seg]] == $range}]
    }
    record_check $ok "$cell mapped at $offset/$range"
}

puts "\n--- 8b. RFDC 4.096 GSPS config and decim4_iq decimators ---"
# The RFDC's nominal config is filtered mode (4.096 GSPS, 16x, 8 words,
# 32 MHz); one decim4_iq per channel sits between the RFDC master ports and the
# combiners; axi_gpio_decim sets the mode and reads back mode and
# saturation.
proc net_of {pin_path} { return [pin_net $pin_path] }
foreach t {0 2} {
    foreach {param want} [list Sampling_Rate 4.096 Fabric_Freq 32.000 Outclk_Freq 32.000] {
        set have [get_property CONFIG.ADC${t}_${param} [get_bd_cells rfdc]]
        record_check [expr {$have == $want}] "rfdc ADC${t}_${param} = $want (is $have)"
    }
}
foreach b {00 01 02 03 20 21 22 23} {
    set w [get_property CONFIG.ADC_Data_Width$b [get_bd_cells rfdc]]
    set d [get_property CONFIG.ADC_Decimation_Mode$b [get_bd_cells rfdc]]
    record_check [expr {$w == 8 && $d == 16}] "rfdc ADC $b: 8 words, 16x (is $w words, ${d}x)"
}
set tile_of {A 2 B 2 C 0 D 0}
set ports_of {A {22 23} B {20 21} C {02 03} D {00 01}}
foreach ch {A B C D} {
    set cell [get_bd_cells -quiet decim4_$ch]
    record_check [expr {[llength $cell] == 1 &&
                        [get_property VLNV $cell] eq "user.org:user:decim4_iq:1.0"}] \
                 "decim4_$ch is user.org:user:decim4_iq:1.0"
    lassign [dict get $ports_of $ch] pi pq
    record_check [lists_equal [intf_peers rfdc/m${pi}_axis] [list decim4_$ch/S_AXIS_I]] \
                 "rfdc/m${pi}_axis (I) feeds only decim4_$ch/S_AXIS_I"
    record_check [lists_equal [intf_peers rfdc/m${pq}_axis] [list decim4_$ch/S_AXIS_Q]] \
                 "rfdc/m${pq}_axis (Q) feeds only decim4_$ch/S_AXIS_Q"
    record_check [lists_equal [intf_peers decim4_$ch/M_AXIS_I] [list axis_combiner_$ch/S00_AXIS]] \
                 "decim4_$ch/M_AXIS_I feeds axis_combiner_$ch/S00_AXIS"
    record_check [lists_equal [intf_peers decim4_$ch/M_AXIS_Q] [list axis_combiner_$ch/S01_AXIS]] \
                 "decim4_$ch/M_AXIS_Q feeds axis_combiner_$ch/S01_AXIS"
    set t [dict get $tile_of $ch]
    record_check [expr {[net_of decim4_$ch/aclk] ne "" &&
                        [net_of decim4_$ch/aclk] eq [net_of rfdc/clk_adc$t] &&
                        [net_of decim4_$ch/aclk] eq [net_of rfdc/m${t}_axis_aclk]}] \
                 "decim4_$ch/aclk is clk_adc$t, the RFDC tile $t stream clock"
    set base [expr {$t == 0 ? "pps_sync_ctrl_0/tile0_base_resetn" : "pps_sync_ctrl_0/tile2_base_resetn"}]
    record_check [expr {[net_of decim4_$ch/aresetn] ne "" &&
                        [net_of decim4_$ch/aresetn] eq [net_of $base]}] \
                 "decim4_$ch/aresetn is the tile $t base reset (not the PPS-controlled reset)"
    record_check [expr {[net_of decim4_$ch/ctrl_clk] ne "" &&
                        [net_of decim4_$ch/ctrl_clk] eq [net_of axi_gpio_decim/s_axi_aclk]}] \
                 "decim4_$ch/ctrl_clk is the GPIO clock"
}
set gpio [get_bd_cells -quiet axi_gpio_decim]
record_check [expr {[llength $gpio] == 1}] "one axi_gpio_decim"
if {[llength $gpio] == 1} {
    foreach {param want} {C_IS_DUAL 1 C_ALL_OUTPUTS 1 C_GPIO_WIDTH 2 C_ALL_INPUTS_2 1 C_GPIO2_WIDTH 10} {
        set have [get_property CONFIG.$param $gpio]
        record_check [expr {$have == $want}] "axi_gpio_decim $param = $want (is $have)"
    }
    set dflt [bd_hex_to_int [get_property CONFIG.C_DOUT_DEFAULT $gpio]]
    record_check [expr {$dflt == 1}] "axi_gpio_decim boots in filtered mode (C_DOUT_DEFAULT 1)"
}
foreach {slice from} {decim_mode_bit 0 decim_sat_clear_bit 1} {
    set c [get_bd_cells -quiet $slice]
    record_check [expr {[llength $c] == 1 &&
                        [get_property CONFIG.DIN_FROM $c] == $from &&
                        [get_property CONFIG.DIN_TO $c] == $from &&
                        [net_of $slice/Din] eq [net_of axi_gpio_decim/gpio_io_o]}] \
                 "$slice takes GPIO channel 1 bit $from"
}
record_check [lists_equal [pin_paths_on_net [net_of decim_mode_bit/Dout]] \
    [list decim4_A/mode_filtered decim4_B/mode_filtered decim4_C/mode_filtered \
          decim4_D/mode_filtered decim_mode_bit/Dout]] \
    "the mode bit drives all four decimators and nothing else"
record_check [lists_equal [pin_paths_on_net [net_of decim_sat_clear_bit/Dout]] \
    [list decim4_A/sat_clear decim4_B/sat_clear decim4_C/sat_clear \
          decim4_D/sat_clear interp4_A/sat_clear interp4_B/sat_clear \
          decim_sat_clear_bit/Dout]] \
    "the saturation clear drives the four decimators and two interpolators and nothing else"
set i 0
foreach what {mode_status sat_status} {
    foreach ch {A B C D} {
        record_check [expr {[net_of decim4_$ch/$what] ne "" &&
                            [net_of decim4_$ch/$what] eq [net_of decim_status/In$i]}] \
                     "decim4_$ch/$what is GPIO channel 2 bit $i"
        incr i
    }
}
foreach {ch i} {A 8 B 9} {
    record_check [expr {[net_of interp4_$ch/sat_status] ne "" &&
                        [net_of interp4_$ch/sat_status] eq [net_of decim_status/In$i]}] \
                 "interp4_$ch/sat_status is GPIO channel 2 bit $i"
}
record_check [expr {[get_property CONFIG.NUM_PORTS [get_bd_cells decim_status]] == 10 &&
                    [net_of decim_status/dout] eq [net_of axi_gpio_decim/gpio2_io_i]}] \
             "decim_status (10 bits) is GPIO channel 2"

puts "\n--- 8c. RFDC DACs at 4.096 GSPS and interp4_iq interpolators ---"
# Each DAC tile runs
# at 4.096 GSPS from the 491.52 MHz reference (VCO 12288, divider 3) with
# 16x interpolation, 16 words per beat and a 32 MHz stream clock; one
# interp4_iq per channel sits between its function_gen_to_dac and the RFDC.
foreach t {0 2} {
    foreach {param want} [list Sampling_Rate 4.096 Refclk_Freq 491.520 Fabric_Freq 32.000 Outclk_Freq 32.000] {
        set have [get_property CONFIG.DAC${t}_${param} [get_bd_cells rfdc]]
        record_check [expr {$have == $want}] "rfdc DAC${t}_${param} = $want (is $have)"
    }
    set w [get_property CONFIG.DAC_Data_Width${t}0 [get_bd_cells rfdc]]
    set n [get_property CONFIG.DAC_Interpolation_Mode${t}0 [get_bd_cells rfdc]]
    set m [get_property CONFIG.DAC_Mode${t}0 [get_bd_cells rfdc]]
    record_check [expr {$w == 16 && $n == 16 && $m == 0}] \
                 "rfdc DAC ${t}0: 16 words, 16x, full-Nyquist datapath (is $w words, ${n}x, mode $m)"
}
foreach {ch t s} {A 2 s20_axis B 0 s00_axis} {
    set cell [get_bd_cells -quiet interp4_$ch]
    record_check [expr {[llength $cell] == 1 &&
                        [get_property VLNV $cell] eq "user.org:user:interp4_iq:1.0"}] \
                 "interp4_$ch is user.org:user:interp4_iq:1.0"
    record_check [lists_equal [intf_peers function_gen_to_dac_$ch/M00_AXIS] [list interp4_$ch/S_AXIS]] \
                 "function_gen_to_dac_$ch/M00_AXIS feeds only interp4_$ch/S_AXIS"
    record_check [lists_equal [intf_peers interp4_$ch/M_AXIS] [list rfdc/$s]] \
                 "interp4_$ch/M_AXIS feeds only rfdc/$s"
    record_check [expr {[net_of interp4_$ch/aclk] ne "" &&
                        [net_of interp4_$ch/aclk] eq [net_of rfdc/clk_dac$t] &&
                        [net_of interp4_$ch/aclk] eq [net_of rfdc/s${t}_axis_aclk] &&
                        [net_of interp4_$ch/aclk] eq [net_of function_gen_to_dac_$ch/m00_axis_aclk]}] \
                 "interp4_$ch/aclk is clk_dac$t, the RFDC DAC tile $t stream clock and the generator clock"
    record_check [expr {[net_of interp4_$ch/aresetn] ne "" &&
                        [net_of interp4_$ch/aresetn] eq [net_of rfdc/s${t}_axis_aresetn] &&
                        [net_of interp4_$ch/aresetn] eq [net_of function_gen_to_dac_$ch/m00_axis_aresetn]}] \
                 "interp4_$ch/aresetn is the DAC tile $t stream reset"
    record_check [expr {[net_of interp4_$ch/ctrl_clk] ne "" &&
                        [net_of interp4_$ch/ctrl_clk] eq [net_of axi_gpio_decim/s_axi_aclk]}] \
                 "interp4_$ch/ctrl_clk is the GPIO clock"
}

puts "\n--- 9. Output products, wrapper, and RTL elaboration ---"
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
puts "Functional RFDC Reset Validation Summary"
puts "=========================================="
puts "Failures: $failure_count"

if {$failure_count == 0} {
    puts "FUNCTIONAL_RESET_VALIDATION_PASS"
    exit 0
} else {
    puts "FUNCTIONAL_RESET_VALIDATION_FAIL"
    exit 1
}

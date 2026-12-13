# MEP-SDR Constraints File for RFSoC4x2 Board
# This file defines pin assignments, I/O standards, and timing constraints

# =============================================================================
# CLOCK CONSTRAINTS
# =============================================================================
# 10G Ethernet input clock (156.25 MHz differential clock)
set_property PACKAGE_PIN AA34 [get_ports diff_clock_rtl_clk_n]
set_property PACKAGE_PIN AA33 [get_ports diff_clock_rtl_clk_p]

# =============================================================================
# QSFP MODULE CONTROL SIGNALS
# =============================================================================
# QSFP low power mode control (bus signal)
set_property PACKAGE_PIN AN22 [get_ports {qsfp_lpmode_ls[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp_lpmode_ls[0]}]

# QSFP module select signal (bus signal)
set_property PACKAGE_PIN AK22 [get_ports {qsfp_modsell_ls[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {qsfp_modsell_ls[0]}]

# =============================================================================
# USER LED CONSTRAINTS
# =============================================================================
# LED 0 - Bus signal (indexed), LVCMOS18 I/O standard
set_property PACKAGE_PIN AR11 [get_ports {led_0[0]}]
set_property IOSTANDARD LVCMOS18 [get_ports {led_0[0]}]

# =============================================================================
# TIMING CONSTRAINTS - FALSE PATHS
# =============================================================================
# Define false paths between different clock domains to avoid timing violations
# These clocks operate independently and don't need to meet timing requirements

# The Ethernet TX clock txoutclk_out[0] is auto-derived by the GT, so it is
# referenced through its source pin rather than by name (methodology
# TIMING-28). This resolves to exactly the clock the former
# '*txoutclk_out*' pattern matched; it is empty during synthesis, as before.
set eth_txoutclk [get_clocks -quiet -of_objects [get_pins -quiet -of_objects [get_cells -quiet -hierarchical -filter {REF_NAME == GTYE4_CHANNEL && NAME =~ *xxv_ethernet_0*}] -filter {REF_PIN_NAME == TXOUTCLK}]]

# False paths between RFADC clocks and TX output clocks
set_false_path -setup -from [get_clocks {RFADC0_CLK RFADC2_CLK}] -to $eth_txoutclk
set_false_path -setup -from $eth_txoutclk -to [get_clocks {RFADC0_CLK RFADC2_CLK}]

# False paths between RFADC clocks and PL clocks
set_false_path -setup -from [get_clocks *clk_pl_0*] -to [get_clocks {RFADC0_CLK RFADC2_CLK}]
set_false_path -setup -from [get_clocks {RFADC0_CLK RFADC2_CLK}] -to [get_clocks *clk_pl_0*]

# False paths between PL clocks and TX output clocks
set_false_path -setup -from [get_clocks *clk_pl_0*] -to $eth_txoutclk
set_false_path -setup -from $eth_txoutclk -to [get_clocks *clk_pl_0*]

# False paths between PL clocks and RFDAC clocks
set_false_path -setup -from [get_clocks *clk_pl_0*] -to [get_clocks {RFDAC0_CLK RFDAC2_CLK}]
set_false_path -setup -from [get_clocks {RFDAC0_CLK RFDAC2_CLK}] -to [get_clocks *clk_pl_0*]

# =============================================================================
# PPS (PULSE PER SECOND) SIGNAL
# =============================================================================
# PPS input from the board's comparator receiver (IRIG_COMP_OUT, AJ13).
# It is asynchronous data: pps_sync_ctrl samples it on each tile's 256 MHz
# PPS clock and synchronizes it on timing_clk. Bound the pin-to-first-flop
# delay so the sampling point is close to the pin and similar for every
# sampler; the edge position is measured in 3.9 ns steps.
set_property PACKAGE_PIN AJ13 [get_ports pps_in]
set_property IOSTANDARD LVCMOS18 [get_ports pps_in]
set_max_delay -datapath_only -from [get_ports pps_in] \
    -to [get_cells -hierarchical -filter {NAME =~ *pps_sync_ctrl_0*tile*_edge/pps_meta0_reg}] 3.000

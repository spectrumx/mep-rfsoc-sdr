`timescale 1 ns / 1 ps
///////////////////////////////////////////////////////////////////////////////
// decim4_iq.v -- 4x I/Q decimator between an RFDC ADC and the 64 MSPS
// stream path (plan .cache/rfdc-4096msps-decim4-plan.md, sections 4-5).
//
// Filtered mode (mode_filtered = 1): the RFDC runs at 4096 MSPS with 16x
// decimation and 8 samples per 32 MHz clock on each of I and Q. Each rail
// applies AMD's FIR2 + FIR1a (the RFDC's own 4x pair, PG269 coefficients)
// and emits 2 samples per clock, 64 MSPS, exactly the beat shape the RFDC
// gives today at 1024 MSPS. After any input gap (capture start, reset, PLL
// retune) the first FLUSH_BEATS output beats are suppressed, so only beats
// with a fully fresh filter window are valid. Latency: PIPE clocks.
//
// Direct mode (mode_filtered = 0): the RFDC runs at 1024 MSPS with 2 read
// words; lanes 0-1 and tvalid/tready pass straight through, combinationally,
// as if this block were not there.
//
// The mode is quasi-static: software changes it only while the streams are
// stopped (plan section 4.3). mode_filtered and sat_clear come from an AXI
// GPIO on ctrl_clk; mode_status and sat_status go back to it. All four
// cross with xpm_cdc_single.
///////////////////////////////////////////////////////////////////////////////

module decim4_iq (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF S_AXIS_I:S_AXIS_Q:M_AXIS_I:M_AXIS_Q, ASSOCIATED_RESET aresetn" *)
    input  wire         aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS_I TDATA" *)
    input  wire [127:0] s_axis_i_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS_I TVALID" *)
    input  wire         s_axis_i_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS_I TREADY" *)
    output wire         s_axis_i_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS_Q TDATA" *)
    input  wire [127:0] s_axis_q_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS_Q TVALID" *)
    input  wire         s_axis_q_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS_Q TREADY" *)
    output wire         s_axis_q_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS_I TDATA" *)
    output wire [31:0]  m_axis_i_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS_I TVALID" *)
    output wire         m_axis_i_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS_I TREADY" *)
    input  wire         m_axis_i_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS_Q TDATA" *)
    output wire [31:0]  m_axis_q_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS_Q TVALID" *)
    output wire         m_axis_q_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS_Q TREADY" *)
    input  wire         m_axis_q_tready,

    // control / status (ctrl_clk domain, quasi-static)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 ctrl_clk CLK" *)
    input  wire         ctrl_clk,
    input  wire         mode_filtered,   // 1 = filtered, 0 = direct (bypass)
    input  wire         sat_clear,       // level: clears the sticky flag while high
    output wire         mode_status,     // mode in use (after synchronization)
    output wire         sat_status,      // sticky: an output sample saturated

    // aclk domain, for simulation and debug: a valid output beat saturated
    output wire         sat_event
);

`include "decim4_iq_coefs.vh"

    // ------------------------------------------------- control synchronizers
    wire mode_sync, clear_sync;

    xpm_cdc_single #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)
    ) u_mode_sync (
        .src_clk(1'b0), .src_in(mode_filtered), .dest_clk(aclk), .dest_out(mode_sync)
    );

    xpm_cdc_single #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)
    ) u_clear_sync (
        .src_clk(1'b0), .src_in(sat_clear), .dest_clk(aclk), .dest_out(clear_sync)
    );

    // One more register so the bypass mux select is a plain flop.
    reg mode_q = 1'b0;
    always @(posedge aclk) mode_q <= mode_sync;

    // ------------------------------------------------------------- datapath
    wire [31:0] filt_i, filt_q;
    wire        sat_i, sat_q;

    decim4_rail u_rail_i (.clk(aclk), .s_data(s_axis_i_tdata), .m_data(filt_i), .m_sat(sat_i));
    decim4_rail u_rail_q (.clk(aclk), .s_data(s_axis_q_tdata), .m_data(filt_q), .m_sat(sat_q));

    wire filt_valid;
    decim4_ctrl #(
        .FLUSH_BEATS(DECIM4_FLUSH_BEATS), .PIPE(DECIM4_PIPE)
    ) u_ctrl (
        .clk(aclk), .rstn(aresetn),
        .s_valid(s_axis_i_tvalid & s_axis_q_tvalid),
        .m_valid(filt_valid)
    );

    // --------------------------------------------------------- output mux
    decim4_out_mux u_mux_i (
        .mode(mode_q), .s_tdata(s_axis_i_tdata), .s_tvalid(s_axis_i_tvalid),
        .s_tready(s_axis_i_tready), .filt_tdata(filt_i), .filt_tvalid(filt_valid),
        .m_tdata(m_axis_i_tdata), .m_tvalid(m_axis_i_tvalid), .m_tready(m_axis_i_tready));
    decim4_out_mux u_mux_q (
        .mode(mode_q), .s_tdata(s_axis_q_tdata), .s_tvalid(s_axis_q_tvalid),
        .s_tready(s_axis_q_tready), .filt_tdata(filt_q), .filt_tvalid(filt_valid),
        .m_tdata(m_axis_q_tdata), .m_tvalid(m_axis_q_tvalid), .m_tready(m_axis_q_tready));

    // ----------------------------------------------------------- saturation
    assign sat_event = mode_q & filt_valid & (sat_i | sat_q);

    reg sat_sticky = 1'b0;
    always @(posedge aclk) begin
        if (!aresetn || clear_sync)
            sat_sticky <= 1'b0;
        else if (sat_event)
            sat_sticky <= 1'b1;
    end

    xpm_cdc_single #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)
    ) u_sat_status (
        .src_clk(1'b0), .src_in(sat_sticky), .dest_clk(ctrl_clk), .dest_out(sat_status)
    );

    xpm_cdc_single #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)
    ) u_mode_status (
        .src_clk(1'b0), .src_in(mode_q), .dest_clk(ctrl_clk), .dest_out(mode_status)
    );

endmodule

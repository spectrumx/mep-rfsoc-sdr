`timescale 1 ns / 1 ps
///////////////////////////////////////////////////////////////////////////////
// interp4_iq.v -- 4x I/Q interpolator between function_gen_to_dac and an
// RFDC DAC (plan .cache/dac-4096msps-interp4-plan.md, section 5).
//
// The generator delivers 64 MSPS I/Q, 2 complex samples per 32 MHz beat
// (words I0 Q0 I1 Q1). Each rail applies AMD's FIR1a then FIR2 (the RFDC's
// own first two DUC half-bands, PG269 coefficients) and the block emits
// 256 MSPS I/Q, 8 complex samples per beat (16 words, I0 Q0 ... I7 Q7), for
// the RFDC's 16x interpolation to 4096 MSPS. Latency: PIPE clocks.
//
// The RF-DAC ignores tvalid (PG269 p.123), so beats without s_axis_tvalid
// enter the filters as zeros: when the generator stops, the DAC output
// decays to zero instead of holding the last word. m_axis_tvalid is
// s_axis_tvalid delayed by PIPE. tready passes straight back.
//
// sat_clear comes from an AXI GPIO on ctrl_clk and sat_status goes back to
// it; both cross with xpm_cdc_single.
///////////////////////////////////////////////////////////////////////////////

module interp4_iq (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF S_AXIS:M_AXIS, ASSOCIATED_RESET aresetn" *)
    input  wire         aclk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 aresetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire         aresetn,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS TDATA" *)
    input  wire [63:0]  s_axis_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS TVALID" *)
    input  wire         s_axis_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 S_AXIS TREADY" *)
    output wire         s_axis_tready,

    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS TDATA" *)
    output wire [255:0] m_axis_tdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS TVALID" *)
    output wire         m_axis_tvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:axis:1.0 M_AXIS TREADY" *)
    input  wire         m_axis_tready,

    // status (ctrl_clk domain)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 ctrl_clk CLK" *)
    input  wire         ctrl_clk,
    input  wire         sat_clear,       // level: clears the sticky flag while high
    output wire         sat_status,      // sticky: an output sample saturated

    // aclk domain, for simulation and debug: this output beat saturated
    output wire         sat_event
);

`include "interp4_iq_coefs.vh"

    // ----------------------------------------------------------- input
    // Zero the beats without tvalid; split the interleaved words per rail.
    wire [63:0] in_d = s_axis_tvalid ? s_axis_tdata : 64'd0;
    wire [31:0] in_i = {in_d[47:32], in_d[15:0]};    // I1, I0
    wire [31:0] in_q = {in_d[63:48], in_d[31:16]};   // Q1, Q0

    wire [127:0] out_i, out_q;
    wire         sat_i, sat_q;
    interp4_rail u_rail_i (.clk(aclk), .s_data(in_i), .m_data(out_i), .m_sat(sat_i));
    interp4_rail u_rail_q (.clk(aclk), .s_data(in_q), .m_data(out_q), .m_sat(sat_q));

    genvar l;
    generate
        for (l = 0; l < 8; l = l + 1) begin : g_lane
            assign m_axis_tdata[32*l +: 16]      = out_i[16*l +: 16];
            assign m_axis_tdata[32*l + 16 +: 16] = out_q[16*l +: 16];
        end
    endgenerate

    assign s_axis_tready = m_axis_tready;
    assign sat_event     = sat_i | sat_q;

    // ------------------------------------------------- valid and status
    wire clear_sync, sat_sticky;

    xpm_cdc_single #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)
    ) u_clear_sync (
        .src_clk(1'b0), .src_in(sat_clear), .dest_clk(aclk), .dest_out(clear_sync)
    );

    interp4_ctrl #(.PIPE(INTERP4_PIPE)) u_ctrl (
        .clk(aclk), .rstn(aresetn), .s_valid(s_axis_tvalid),
        .sat_beat(sat_event), .clear(clear_sync),
        .m_valid(m_axis_tvalid), .sat_sticky(sat_sticky));

    xpm_cdc_single #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(1), .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)
    ) u_sat_status (
        .src_clk(1'b0), .src_in(sat_sticky), .dest_clk(ctrl_clk), .dest_out(sat_status)
    );

endmodule

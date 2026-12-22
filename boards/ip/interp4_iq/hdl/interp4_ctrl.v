///////////////////////////////////////////////////////////////////////////////
// interp4_ctrl.v
//
// Valid alignment and the sticky saturation flag for interp4_iq.
//
// m_valid is s_valid registered with the input beat and then delayed by
// PIPE clocks (PIPE + 1 registers, as the data path), so it marks the output
// beats computed from valid input beats (the RFDC DAC ignores tvalid, but it
// keeps the stream readable in simulation and on an ILA). Reset clears the
// delay line. sat_sticky rises on any saturated output beat and holds until
// reset or clear. Proved by formal/check_interp4_ctrl.v (f2).
//
// Single clock domain (aclk of interp4_iq). rstn is a synchronous,
// active-low reset; clear is synchronous (synchronized to aclk in
// interp4_iq) and holds the flag clear while high.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module interp4_ctrl #(
    parameter integer PIPE = 8
) (
    // Clock and synchronous reset
    input  wire clk,
    input  wire rstn,
    // Valid in and out, saturation flag
    input  wire s_valid,
    input  wire sat_beat,     // the output beat of this clock saturated
    input  wire clear,        // synchronous, level
    output wire m_valid,
    output reg  sat_sticky
);
    // Valid delay line: s_valid in at bit 0, m_valid out of bit PIPE
    reg [PIPE:0] vd = {(PIPE+1){1'b0}};
    always @(posedge clk) begin
        if (!rstn)
            vd <= {(PIPE+1){1'b0}};
        else
            vd <= {vd[PIPE-1:0], s_valid};
    end
    assign m_valid = vd[PIPE];

    // Sticky flag: reset and clear take priority over a saturated beat
    initial sat_sticky = 1'b0;
    always @(posedge clk) begin
        if (!rstn || clear)
            sat_sticky <= 1'b0;
        else if (sat_beat)
            sat_sticky <= 1'b1;
    end
endmodule

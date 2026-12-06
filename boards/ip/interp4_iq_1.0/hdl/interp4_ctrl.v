`timescale 1 ns / 1 ps
///////////////////////////////////////////////////////////////////////////////
// interp4_ctrl.v -- valid alignment and the sticky saturation flag for
// interp4_iq.
//
// m_valid is s_valid registered with the input beat and then delayed by
// PIPE clocks (PIPE + 1 registers, as the data path), so it marks the output
// beats computed from valid input beats (the RFDC DAC ignores tvalid, but it
// keeps the stream readable in simulation and on an ILA). Reset clears the
// delay line. sat_sticky rises on any saturated output beat and holds until
// reset or clear. Proved by formal/check_interp4_ctrl.v (f2).
///////////////////////////////////////////////////////////////////////////////

module interp4_ctrl #(
    parameter integer PIPE = 8
) (
    input  wire clk,
    input  wire rstn,
    input  wire s_valid,
    input  wire sat_beat,     // the output beat of this clock saturated
    input  wire clear,        // synchronous, level
    output wire m_valid,
    output reg  sat_sticky
);
    reg [PIPE:0] vd = {(PIPE+1){1'b0}};
    always @(posedge clk) begin
        if (!rstn)
            vd <= {(PIPE+1){1'b0}};
        else
            vd <= {vd[PIPE-1:0], s_valid};
    end
    assign m_valid = vd[PIPE];

    initial sat_sticky = 1'b0;
    always @(posedge clk) begin
        if (!rstn || clear)
            sat_sticky <= 1'b0;
        else if (sat_beat)
            sat_sticky <= 1'b1;
    end
endmodule

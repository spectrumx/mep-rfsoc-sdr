`timescale 1 ns / 1 ps
///////////////////////////////////////////////////////////////////////////////
// interp4_round_sat.v -- v / 2^SH rounded to nearest, ties to even, then
// saturated to OUT_W bits (combinational). Used for every interp4_rail
// rounding; proved by formal/check_interp4_round_sat.v (f1).
///////////////////////////////////////////////////////////////////////////////

module interp4_round_sat #(
    parameter integer IN_W  = 40,
    parameter integer SH    = 20,
    parameter integer OUT_W = 16
) (
    input  wire signed [IN_W-1:0]  v,
    output wire signed [OUT_W-1:0] q,
    output wire                    sat
);
    localparam integer FLO_W = IN_W - SH;

    wire [SH-1:0]            rem = v[SH-1:0];
    wire signed [FLO_W-1:0]  flo = v >>> SH;              // floor
    wire                     up  = rem[SH-1] & ((|rem[SH-2:0]) | flo[0]);
    wire signed [FLO_W:0]    rnd = flo + $signed({1'b0, up});   // signed sum

    localparam signed [FLO_W:0] MAXV =  (1 <<< (OUT_W - 1)) - 1;
    localparam signed [FLO_W:0] MINV = -(1 <<< (OUT_W - 1));

    wire hi = rnd > MAXV;
    wire lo = rnd < MINV;
    assign q   = hi ? MAXV[OUT_W-1:0] : lo ? MINV[OUT_W-1:0] : rnd[OUT_W-1:0];
    assign sat = hi | lo;
endmodule

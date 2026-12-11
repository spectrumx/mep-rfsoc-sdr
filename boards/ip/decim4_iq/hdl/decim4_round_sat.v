///////////////////////////////////////////////////////////////////////////////
// decim4_round_sat.v
//
// Computes v / 2^SH rounded to nearest, ties to even, then saturated to
// OUT_W bits (combinational). Used for both decim4_rail roundings.
//
// Combinational, no clock or reset. decim4_rail uses it after FIR2
// (IN_W 34, SH 12, OUT_W 20; sat unused) and after FIR1a (IN_W 40, SH 20,
// OUT_W 16). Needs SH >= 2. formal/check_decim4_round_sat.v (f2)
// proves the FIR1a parameters only.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module decim4_round_sat #(
    parameter integer IN_W  = 40,
    parameter integer SH    = 20,
    parameter integer OUT_W = 16
) (
    input  wire signed [IN_W-1:0]  v,
    output wire signed [OUT_W-1:0] q,
    output wire                    sat
);
    localparam integer FLO_W = IN_W - SH;

    // Floor and round-up bit: up when the remainder is over one half, or
    // exactly one half with an odd floor
    wire [SH-1:0]            rem = v[SH-1:0];
    wire signed [FLO_W-1:0]  flo = v >>> SH;              // floor
    wire                     up  = rem[SH-1] & ((|rem[SH-2:0]) | flo[0]);
    wire signed [FLO_W:0]    rnd = flo + $signed({1'b0, up});   // signed sum

    // Range of an OUT_W-bit signed result
    localparam signed [FLO_W:0] MAXV =  (1 <<< (OUT_W - 1)) - 1;
    localparam signed [FLO_W:0] MINV = -(1 <<< (OUT_W - 1));

    // Clamp out-of-range results; sat flags a clamped result
    wire hi = rnd > MAXV;
    wire lo = rnd < MINV;
    assign q   = hi ? MAXV[OUT_W-1:0] : lo ? MINV[OUT_W-1:0] : rnd[OUT_W-1:0];
    assign sat = hi | lo;
endmodule

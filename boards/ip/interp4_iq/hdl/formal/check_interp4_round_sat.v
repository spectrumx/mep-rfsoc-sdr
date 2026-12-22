///////////////////////////////////////////////////////////////////////////////
// check_interp4_round_sat.v
//
//  Formal harness for interp4_round_sat (f1)
//  Proves round half to even and saturation for every input in the three
//  configurations interp4_rail uses, one check_rs instance each.
//  FORMAL_SELFTEST_F1 replaces the properties with an error bound that
//  saturation breaks, so it must fail. Tasks f1, f1_selftest and f1c of
//  interp4.sby, run by formal_interp4.bash (pass marker
//  INTERP4_FORMAL_PASS).
//
///////////////////////////////////////////////////////////////////////////////

`default_nettype none
// f1 harness: interp4_round_sat in the three configurations interp4_rail
// uses, for every input:
//   FIR1a sum   38-bit /2^13 -> 21 bits (MID_W)
//   FIR2 sum    42-bit /2^17 -> 16 bits
//   FIR2 delay  21-bit /2^3  -> 16 bits
// Properties (each configuration):
//   - in range: q is v / 2^SH rounded to nearest, ties to even, sat = 0
//   - above range: q is the positive rail and sat = 1; below: negative rail
//   - never wraps
module check_rs #(
    parameter integer IN_W = 42,
    parameter integer SH = 17,
    parameter integer OUT_W = 16
) (
    input wire signed [IN_W-1:0] v
);
    localparam integer DW = IN_W + 3;
    // Device under test
    wire signed [OUT_W-1:0] q;
    wire sat;
    interp4_round_sat #(.IN_W(IN_W), .SH(SH), .OUT_W(OUT_W)) dut (.v(v), .q(q), .sat(sat));

    // Reference in DW bits: error of the result and saturation thresholds
    wire signed [DW-1:0] vx  = v;
    wire signed [DW-1:0] qx  = q;
    wire signed [DW-1:0] d   = (qx <<< SH) - vx;          // error of the result
    localparam signed [DW-1:0] HALF = {{(DW-1){1'b0}}, 1'b1} <<< (SH - 1);
    localparam signed [DW-1:0] MAXQ = (1 <<< (OUT_W - 1)) - 1;
    localparam signed [DW-1:0] MINQ = -(1 <<< (OUT_W - 1));
    wire signed [DW-1:0] top = (MAXQ <<< SH) + HALF;     // MAX + 0.5 rounds to even MAX + 1
    wire signed [DW-1:0] bot = (MINQ <<< SH) - HALF;     // MIN - 0.5 rounds to even MIN

    // Properties (immediate, combinational) and cover statements
    always @(*) begin
`ifndef FORMAL_SELFTEST_F1
        if (vx >= top) begin
            assert (sat && qx == MAXQ);
        end else if (vx < bot) begin
            assert (sat && qx == MINQ);
        end else begin
            assert (!sat);
            assert (d >= -HALF && d <= HALF);
            if (d == HALF || d == -HALF) assert (q[0] == 1'b0);
        end
`else
        assert (d >= -HALF && d <= HALF);    // must fail: saturation breaks the bound
`endif
        // Reach both rails and both exact ties
        cover (sat && qx == MAXQ);
        cover (sat && qx == MINQ);
        cover (!sat && d == HALF);
        cover (!sat && d == -HALF);
    end
endmodule

module check_interp4_round_sat (
    input wire signed [37:0] v1,
    input wire signed [41:0] v2,
    input wire signed [20:0] v3
);
    // FIR1a sum, FIR2 sum, FIR2 delayed phase (widths as in interp4_rail)
    check_rs #(.IN_W(38), .SH(13), .OUT_W(21)) c1 (.v(v1));
    check_rs #(.IN_W(42), .SH(17), .OUT_W(16)) c2 (.v(v2));
    check_rs #(.IN_W(21), .SH(3),  .OUT_W(16)) c3 (.v(v3));
endmodule
`default_nettype wire

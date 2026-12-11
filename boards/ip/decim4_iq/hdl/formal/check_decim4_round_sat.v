///////////////////////////////////////////////////////////////////////////////
// check_decim4_round_sat.v
//
// Formal harness for decim4_round_sat (f2)
//
// Proves the rounding and saturation rules for every 40-bit input with the
// FIR1a parameters (IN_W 40, SH 20, OUT_W 16); the FIR2 instance (IN_W 34,
// SH 12, OUT_W 20) is not checked here. FORMAL_SELFTEST_F2 replaces the
// properties with one that must fail. Tasks f2, f2_selftest and f2c of
// decim4.sby, run by formal_decim4.bash (pass marker DECIM4_FORMAL_PASS).
//
///////////////////////////////////////////////////////////////////////////////

`default_nettype none
// f2 harness: decim4_round_sat at the FIR1a output (40-bit accumulator,
// /2^20, 16-bit output), for every input.
//   - in range: q is v / 2^SH rounded to nearest, ties to even
//   - out of range: q clamps to the rail on the correct side, sat = 1
//   - never wraps: sat = 0 implies the rounded value is representable
module check_decim4_round_sat (
    input wire signed [39:0] v
);
    localparam integer SH = 20;
    // Device under test
    wire signed [15:0] q;
    wire sat;
    decim4_round_sat #(.IN_W(40), .SH(SH), .OUT_W(16)) dut (.v(v), .q(q), .sat(sat));

    // error of the unsaturated result: d = q * 2^SH - v
    wire signed [41:0] d = ($signed({{26{q[15]}}, q}) <<< SH) - v;
    // Half an output step, and the input bounds where rounding leaves
    // the 16-bit range
    localparam signed [41:0] HALF = 42'sd1 <<< (SH - 1);
    wire signed [41:0] top = (42'sd32767 <<< SH) + HALF;   // rounds above max from here
    wire signed [41:0] bot = -(42'sd32768 <<< SH) - HALF;  // below min from here

    // Properties (immediate, combinational) and cover statements
    always @(*) begin
`ifndef FORMAL_SELFTEST_F2
        if (v > top || (v == top)) begin
            // 32767.5 rounds to even 32768: saturates
            assert (sat && q == 16'sh7fff);
        end else if (v < bot) begin
            assert (sat && q == -16'sh8000);
        end else begin
            assert (!sat);
            assert (d >= -HALF && d <= HALF);
            if (d == HALF || d == -HALF) assert (q[0] == 1'b0);   // ties to even
        end
`else
        assert (!sat);    // must fail: large inputs saturate
`endif
        // Reach both rails and an exact tie
        cover (sat && q == 16'sh7fff);
        cover (sat && q == -16'sh8000);
        cover (!sat && d == HALF);
    end
endmodule
`default_nettype wire

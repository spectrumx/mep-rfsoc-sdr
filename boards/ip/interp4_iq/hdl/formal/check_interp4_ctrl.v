///////////////////////////////////////////////////////////////////////////////
// check_interp4_ctrl.v
//
//  Formal harness for interp4_ctrl (f2)
//  Proves the valid latency (PIPE = 8) against a history of s_valid and
//  rstn, and the clear, set and hold rules of sat_sticky, starting in
//  reset. FORMAL_SELFTEST_F2 replaces the latency properties with one that
//  is one clock short and must fail. Tasks f2, f2_selftest and f2c of
//  interp4.sby, run by formal_interp4.bash (pass marker
//  INTERP4_FORMAL_PASS).
//
///////////////////////////////////////////////////////////////////////////////

`default_nettype none
// f2 harness: interp4_ctrl.
//   - m_valid is s_valid of PIPE + 1 clocks ago when reset was high at each
//     of the last PIPE + 1 clocks, and 0 otherwise
//   - sat_sticky clears on reset or clear, sets on a saturated beat, holds
module check_interp4_ctrl (
    input wire clk,
    input wire rstn,
    input wire s_valid,
    input wire sat_beat,
    input wire clear
);
    // Device under test at the latency interp4_iq uses
    localparam integer PIPE = 8;
    wire m_valid, sat_sticky;
    interp4_ctrl #(.PIPE(PIPE)) dut (
        .clk(clk), .rstn(rstn), .s_valid(s_valid), .sat_beat(sat_beat),
        .clear(clear), .m_valid(m_valid), .sat_sticky(sat_sticky));

    // Reference: input histories and the previous clock's sticky inputs
    reg init = 1'b1;
    reg [PIPE:0] vhist = 0;     // s_valid at the last PIPE + 1 clocks
    reg [PIPE:0] rhist = 0;     // rstn at the last PIPE + 1 clocks
    reg past_ok = 1'b0;
    reg p_clr = 1'b0, p_sat = 1'b0, p_sticky = 1'b0;
    always @(posedge clk) begin
        init    <= 1'b0;
        vhist   <= {vhist[PIPE-1:0], s_valid};
        rhist   <= {rhist[PIPE-1:0], rstn};
        past_ok <= 1'b1;
        p_clr   <= !rstn || clear;
        p_sat   <= sat_beat;
        p_sticky <= sat_sticky;
    end
    // Start in reset
    always @(*) if (init) assume (!rstn);

    // Properties (immediate, combinational) and cover statements
    always @(*) begin
        if (!init) begin
`ifndef FORMAL_SELFTEST_F2
            if (&rhist) assert (m_valid == vhist[PIPE]);
            else        assert (!m_valid);
`else
            if (&rhist) assert (m_valid == vhist[PIPE - 1]);   // must fail: one clock short
`endif
            if (past_ok) begin
                if (p_clr)      assert (!sat_sticky);
                else if (p_sat) assert (sat_sticky);
                else            assert (sat_sticky == p_sticky);
            end
        end
        // Reach a valid output, a set flag, and a valid output whose next
        // input beat was invalid (where the self-test differs)
        cover (m_valid);
        cover (sat_sticky);
        cover (!init && &rhist && m_valid && !vhist[PIPE - 1]);
    end
endmodule
`default_nettype wire

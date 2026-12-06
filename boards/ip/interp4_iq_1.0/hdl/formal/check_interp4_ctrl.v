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
    localparam integer PIPE = 8;
    wire m_valid, sat_sticky;
    interp4_ctrl #(.PIPE(PIPE)) dut (
        .clk(clk), .rstn(rstn), .s_valid(s_valid), .sat_beat(sat_beat),
        .clear(clear), .m_valid(m_valid), .sat_sticky(sat_sticky));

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
    always @(*) if (init) assume (!rstn);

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
        cover (m_valid);
        cover (sat_sticky);
        cover (!init && &rhist && m_valid && !vhist[PIPE - 1]);
    end
endmodule
`default_nettype wire

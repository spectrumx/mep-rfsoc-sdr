`default_nettype none
// f1 harness: decim4_ctrl output valid against an independent reference.
//
// Reference, from the flush rule (plan 5.5): the output in cycle T is valid
// exactly when, for the input beat t = T - PIPE,
//   - beat t and the FLUSH_BEATS beats before it were valid, and
//   - reset was released on every edge from t - FLUSH_BEATS through T - 1.
// One equality covers flush safety (never early), liveness (always once the
// window is full, until a gap) and the fixed latency (no other path).
module check_decim4_ctrl (
    input wire clk,
    input wire rstn,
    input wire s_valid
);
    localparam integer F = 17;
    localparam integer P = 9;
    localparam integer D = F + P + 1;     // history depth in edges

    wire m_valid;
    decim4_ctrl #(.FLUSH_BEATS(F), .PIPE(P)) dut (
        .clk(clk), .rstn(rstn), .s_valid(s_valid), .m_valid(m_valid));

    // h_*[0] is the most recent edge. Start in reset (as the BD does).
    reg [D-1:0] h_valid = 0;
    reg [D-1:0] h_rstn  = 0;
    reg         init    = 1'b1;
    reg         prev_m  = 1'b0;
    always @(posedge clk) begin
        h_valid <= {h_valid[D-2:0], s_valid};
        h_rstn  <= {h_rstn[D-2:0], rstn};
        init    <= 1'b0;
        prev_m  <= m_valid;
    end

    // beat t sits at index P-1 (edge P-1 steps ago, latched P edges ago)
    wire window_valid = &h_valid[P-1 +: F + 1];
    wire window_rstn  = &h_rstn[0 +: P + F];
`ifndef FORMAL_SELFTEST_F1
    wire ref_valid = window_valid && window_rstn;
`else
    // must fail: one beat short of the flush
    wire ref_valid = (&h_valid[P-1 +: F]) && (&h_rstn[0 +: P + F - 1]);
`endif

    always @(*) begin
        if (init) assume (!rstn);
        if (!init) assert (m_valid == ref_valid);
        cover (!init && m_valid);
        cover (!init && prev_m && !m_valid && rstn);   // output stops after a gap
    end
endmodule
`default_nettype wire

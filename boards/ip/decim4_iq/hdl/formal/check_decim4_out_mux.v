///////////////////////////////////////////////////////////////////////////////
// check_decim4_out_mux.v
//
// Formal harness for decim4_out_mux (f3)
//
// Proves, for every input, that direct mode passes lanes 0-1, tvalid and
// tready straight through and that filtered mode presents the filter
// output with tready high. FORMAL_SELFTEST_F3 replaces the properties with
// one that must fail. Tasks f3, f3_selftest and f3c of decim4.sby, run by
// formal_decim4.bash (pass marker DECIM4_FORMAL_PASS).
//
///////////////////////////////////////////////////////////////////////////////

`default_nettype none
// f3 harness: decim4_out_mux. Direct mode is an exact bypass of lanes 0-1,
// tvalid and tready; filtered mode presents the filter and never stalls.
module check_decim4_out_mux (
    input wire         mode,
    input wire [127:0] s_tdata,
    input wire         s_tvalid,
    input wire [31:0]  filt_tdata,
    input wire         filt_tvalid,
    input wire         m_tready
);
    // Device under test
    wire [31:0] m_tdata;
    wire m_tvalid, s_tready;
    decim4_out_mux dut (
        .mode(mode), .s_tdata(s_tdata), .s_tvalid(s_tvalid), .s_tready(s_tready),
        .filt_tdata(filt_tdata), .filt_tvalid(filt_tvalid),
        .m_tdata(m_tdata), .m_tvalid(m_tvalid), .m_tready(m_tready));

    // Properties (immediate, combinational) and cover statements
    always @(*) begin
`ifndef FORMAL_SELFTEST_F3
        if (!mode) begin
            assert (m_tdata == s_tdata[31:0]);
            assert (m_tvalid == s_tvalid);
            assert (s_tready == m_tready);
        end else begin
            assert (m_tdata == filt_tdata);
            assert (m_tvalid == filt_tvalid);
            assert (s_tready);
        end
`else
        assert (m_tdata == s_tdata[31:0]);   // must fail in filtered mode
`endif
        // Reach a valid beat in each mode
        cover (!mode && s_tvalid && m_tvalid);
        cover (mode && filt_tvalid && m_tvalid);
    end
endmodule
`default_nettype wire

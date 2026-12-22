///////////////////////////////////////////////////////////////////////////////
// decim4_out_mux.v
//
// Output selection of decim4_iq for one rail (combinational).
// mode = 1: the filter output; mode = 0 (direct): lanes 0-1 of the RFDC beat
// and its tvalid/tready, exactly as if the decimator were not there.
// Proved by formal/check_decim4_out_mux.v (f3).
//
// Combinational, no clock or reset. decim4_iq uses one per rail (I and Q)
// with mode driven by its registered mode (aclk). Direct mode drops lanes
// 2-7 of the RFDC beat (s_tdata[127:32]).
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module decim4_out_mux (
    // Select: 1 = filtered, 0 = direct
    input  wire         mode,
    // Input stream from the RFDC (the direct-mode source)
    input  wire [127:0] s_tdata,
    input  wire         s_tvalid,
    output wire         s_tready,
    // Filter rail output and the shared filtered valid
    input  wire [31:0]  filt_tdata,
    input  wire         filt_tvalid,
    // Output stream
    output wire [31:0]  m_tdata,
    output wire         m_tvalid,
    input  wire         m_tready
);
    // Data and valid from the selected source
    assign m_tdata  = mode ? filt_tdata  : s_tdata[31:0];
    assign m_tvalid = mode ? filt_tvalid : s_tvalid;
    // filtered mode never stalls (the RFDC cannot be stalled, and the stream
    // path ties tready high anyway)
    assign s_tready = mode ? 1'b1 : m_tready;
endmodule

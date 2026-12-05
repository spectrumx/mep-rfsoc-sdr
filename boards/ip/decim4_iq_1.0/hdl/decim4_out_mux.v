`timescale 1 ns / 1 ps
///////////////////////////////////////////////////////////////////////////////
// decim4_out_mux.v -- decim4_iq output selection for one rail (combinational).
// mode = 1: the filter output; mode = 0 (direct): lanes 0-1 of the RFDC beat
// and its tvalid/tready, exactly as if the decimator were not there.
// Proved by formal/check_decim4_out_mux.v (f3).
///////////////////////////////////////////////////////////////////////////////

module decim4_out_mux (
    input  wire         mode,
    input  wire [127:0] s_tdata,
    input  wire         s_tvalid,
    output wire         s_tready,
    input  wire [31:0]  filt_tdata,
    input  wire         filt_tvalid,
    output wire [31:0]  m_tdata,
    output wire         m_tvalid,
    input  wire         m_tready
);
    assign m_tdata  = mode ? filt_tdata  : s_tdata[31:0];
    assign m_tvalid = mode ? filt_tvalid : s_tvalid;
    // filtered mode never stalls (the RFDC cannot be stalled, and the stream
    // path ties tready high anyway)
    assign s_tready = mode ? 1'b1 : m_tready;
endmodule

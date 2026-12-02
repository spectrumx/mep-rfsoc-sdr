`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler_txmux: puts replies (input a) and ARP requests (input b)
// on one AXI-Stream output, a whole frame at a time (tx clock only).
//
// Grants are decided between frames, with a pending reply first; a grant
// lasts until that input's tlast is accepted. Data, keep and last pass
// through unregistered, so each input's own guarantees (held until
// accepted, no gap inside a frame) hold on the output.
module arp_icmp_handler_txmux (
    input  wire        clk,
    input  wire        rst,                   // synchronous, active high

    input  wire        a_tvalid,
    output wire        a_tready,
    input  wire [63:0] a_tdata,
    input  wire [7:0]  a_tkeep,
    input  wire        a_tlast,

    input  wire        b_tvalid,
    output wire        b_tready,
    input  wire [63:0] b_tdata,
    input  wire [7:0]  b_tkeep,
    input  wire        b_tlast,

    output wire        m_tvalid,
    input  wire        m_tready,
    output wire [63:0] m_tdata,
    output wire [7:0]  m_tkeep,
    output wire        m_tlast
);
    localparam [1:0] G_NONE = 2'd0, G_A = 2'd1, G_B = 2'd2;
    reg [1:0] grant;

    assign m_tvalid = (grant == G_A) ? a_tvalid : (grant == G_B) ? b_tvalid : 1'b0;
    assign m_tdata  = (grant == G_B) ? b_tdata : a_tdata;
    assign m_tkeep  = (grant == G_B) ? b_tkeep : a_tkeep;
    assign m_tlast  = (grant == G_B) ? b_tlast : a_tlast;
    assign a_tready = (grant == G_A) && m_tready;
    assign b_tready = (grant == G_B) && m_tready;

    always @(posedge clk) begin
        if (rst) begin
            grant <= G_NONE;
        end else begin
            case (grant)
                G_NONE: grant <= a_tvalid ? G_A : b_tvalid ? G_B : G_NONE;
                default: if (m_tvalid && m_tready && m_tlast) grant <= G_NONE;
            endcase
        end
    end
endmodule

`default_nettype wire

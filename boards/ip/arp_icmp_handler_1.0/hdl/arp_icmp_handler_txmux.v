///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_txmux.v
//
// Frame-level output mux for the ARP/ICMP handler
//
// Single clock domain (tx_aclk). Input a takes replies from
// arp_icmp_handler_tx, input b ARP requests from arp_icmp_handler_arp;
// m_* drives the switch input. Only the grant is registered; a new grant
// starts one cycle after the input's tvalid is seen with no grant.
//
// Reset/boot: rst is synchronous and clears the grant. In the top level
// both inputs share the same TX reset.
//
///////////////////////////////////////////////////////////////////////////////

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

    // Input a: replies (priority)
    input  wire        a_tvalid,
    output wire        a_tready,
    input  wire [63:0] a_tdata,
    input  wire [7:0]  a_tkeep,
    input  wire        a_tlast,

    // Input b: ARP requests
    input  wire        b_tvalid,
    output wire        b_tready,
    input  wire [63:0] b_tdata,
    input  wire [7:0]  b_tkeep,
    input  wire        b_tlast,

    // Output to the switch input
    output wire        m_tvalid,
    input  wire        m_tready,
    output wire [63:0] m_tdata,
    output wire [7:0]  m_tkeep,
    output wire        m_tlast
);
    // Grant: none (between frames), input a or input b
    localparam [1:0] G_NONE = 2'd0, G_A = 2'd1, G_B = 2'd2;
    reg [1:0] grant;

    // Output follows the granted input; with no grant m_tvalid is low
    assign m_tvalid = (grant == G_A) ? a_tvalid : (grant == G_B) ? b_tvalid : 1'b0;
    assign m_tdata  = (grant == G_B) ? b_tdata : a_tdata;
    assign m_tkeep  = (grant == G_B) ? b_tkeep : a_tkeep;
    assign m_tlast  = (grant == G_B) ? b_tlast : a_tlast;
    assign a_tready = (grant == G_A) && m_tready;
    assign b_tready = (grant == G_B) && m_tready;

    // Grant state machine: pick an input between frames (a first) and
    // release on the granted input's last accepted beat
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

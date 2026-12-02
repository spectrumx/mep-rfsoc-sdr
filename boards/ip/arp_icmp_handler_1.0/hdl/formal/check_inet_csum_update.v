///////////////////////////////////////////////////////////////////////////////
// check_inet_csum_update.v
//
//  Formal harness for inet_csum_update (F2)
//  Proves the updated checksum equals a full recomputation for every
//  message except the all-zero one, which gives 0x0000 where the
//  recomputation gives 0xFFFF (also proved). FORMAL_SELFTEST_F2 replaces
//  the properties with one that must fail. Tasks f2, f2_selftest and f2c of
//  inet_csum.sby, run by formal_arp_icmp_handler.bash (pass marker
//  ARP_ICMP_HANDLER_FORMAL_PASS).
//
///////////////////////////////////////////////////////////////////////////////

`default_nettype none

// F2 harness: inet_csum_update against a full recomputation, for every
// message. A message is modelled by `rest`, the folded ones'-complement sum
// of all its words except the changed one (any 16-bit value; 0 only if they
// are all zero), plus the old and new values of the changed word.
module check_inet_csum_update (
    input wire [15:0] rest,
    input wire [15:0] m_old,
    input wire [15:0] m_new
);
`include "arp_icmp_handler_props.vh"
    // Ones'-complement 16-bit addition with end-around carry
    function [15:0] oc_add(input [15:0] a, input [15:0] b);
        reg [16:0] t;
        begin
            t = {1'b0, a} + {1'b0, b};
            oc_add = t[15:0] + {15'd0, t[16]};
        end
    endfunction

    wire [15:0] hc_old  = ~oc_add(rest, m_old);   // request checksum
    wire [15:0] hc_true = ~oc_add(rest, m_new);   // full recomputation
    wire [15:0] hc_upd;

    // Device under test: incremental update of the request checksum
    inet_csum_update dut (
        .old_csum(hc_old),
        .old_word(m_old),
        .new_word(m_new),
        .new_csum(hc_upd)
    );

    // Properties (immediate, combinational) and cover statements
    always @(*) begin
`ifndef FORMAL_SELFTEST_F2
        // Exact except when the updated message is all zero (see
        // inet_csum_update); the handler's case is m_old = 0x0800,
        // m_new = 0x0000.
        if (!(rest == 16'h0000 && m_new == 16'h0000))
            `ASSERT("F2", hc_upd == hc_true);
        if (rest == 16'h0000 && m_new == 16'h0000)
            `ASSERT("F2z", hc_upd == 16'h0000 && hc_true == 16'hFFFF);
`else
        // Must fail: the all-zero message is the documented exception.
        `ASSERT("F2_selftest", hc_upd == hc_true);
`endif
        // Reach the handler's change and a zero updated checksum
        `COVER("F2c_handler", m_old == 16'h0800 && m_new == 16'h0000);
        `COVER("F2c_zero_result", hc_upd == 16'h0000);
    end
endmodule

`default_nettype wire

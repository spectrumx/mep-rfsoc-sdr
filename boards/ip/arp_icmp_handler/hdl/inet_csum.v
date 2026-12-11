///////////////////////////////////////////////////////////////////////////////
// inet_csum.v
//
// Internet checksum sum and incremental update (RFC 1071, RFC 1624)
//
// inet_csum: registered running ones'-complement sum, one 64-bit word per
// clock, single clock domain (used on rx_aclk by arp_icmp_handler_rx).
// inet_csum_update: combinational checksum update for one changed 16-bit
// word.
//
// Reset/boot: no reset. sum starts at 0 (initial value) and a new sum is
// started with clear.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// Internet checksum helpers (RFC 1071, RFC 1624), written from the RFCs.
// No ports or parameters specific to the ARP/ICMP handler, so other IPs can
// use them.
//
// inet_csum: running ones'-complement sum of 16-bit words on a 64-bit
// AXI-Stream style word. Byte i of the word is data[8*i +: 8] (first byte
// on the wire in data[7:0]); 16-bit word k is {byte 2k, byte 2k+1}, so the
// stream must start the summed region on an even byte. keep[i] = 0 counts
// byte i as zero (odd-length tails are padded with zero, as RFC 1071 says).
//
//   clear: start a new sum with this cycle's word (or 0 if !valid)
//   valid: add this cycle's word
//   sum:   folded 16-bit sum of everything added since the last clear;
//          0x0000 only if every added word was 0. The checksum field value
//          is ~sum; a received header is valid if its sum is 0xFFFF.
module inet_csum (
    input  wire        clk,
    input  wire        clear,
    input  wire        valid,
    input  wire [63:0] data,
    input  wire [7:0]  keep,
    output reg  [15:0] sum
);
    initial sum = 16'h0000;

    function [15:0] lane(input [63:0] d, input [7:0] k, input integer n);
        lane = {k[2*n]     ? d[16*n +: 8]     : 8'h00,
                k[2*n + 1] ? d[16*n + 8 +: 8] : 8'h00};
    endfunction

    // Ones'-complement addition of the running sum and four lanes: add as
    // integers, then fold the carries back in twice (one fold can produce
    // one more carry, the second cannot).
    function [15:0] add_word(input [15:0] acc, input [63:0] d, input [7:0] k);
        reg [18:0] s;
        reg [16:0] f;
        begin
            s = {3'b000, acc} + lane(d, k, 0) + lane(d, k, 1)
              + lane(d, k, 2) + lane(d, k, 3);
            f = {1'b0, s[15:0]} + {14'd0, s[18:16]};
            add_word = f[15:0] + {15'd0, f[16]};
        end
    endfunction

    wire [15:0] base = clear ? 16'h0000 : sum;
    wire [15:0] next = valid ? add_word(base, data, keep) : base;

    always @(posedge clk) begin
        sum <= next;
    end

`ifdef FORMAL
`define ARP_ICMP_PROPS
`endif
`ifdef ASSERT_SIM
`define ARP_ICMP_PROPS
`endif
`ifdef ARP_ICMP_PROPS
`include "arp_icmp_handler_props.vh"
    // F1: the lane-parallel sum equals a serial reference that adds one
    // byte pair at a time and folds after every addition.
    function [15:0] oc_add(input [15:0] a, input [15:0] b);
        reg [16:0] t;
        begin
            t = {1'b0, a} + {1'b0, b};
            oc_add = t[15:0] + {15'd0, t[16]};
        end
    endfunction
    reg [15:0] ref_sum;
    integer i;
    `PROP_ALWAYS begin
        ref_sum = base;
        for (i = 0; i < 8; i = i + 2)
            ref_sum = oc_add(ref_sum, {keep[i] ? data[8*i +: 8] : 8'h00,
                                       keep[i+1] ? data[8*i + 8 +: 8] : 8'h00});
        if (valid)
            `ASSERT("F1", next == ref_sum);
        // A sum is 0x0000 only if nothing non-zero was added.
        if (valid && base == 16'h0000 && next == 16'h0000)
            `ASSERT("F1z", (data & {{8{keep[7]}}, {8{keep[6]}}, {8{keep[5]}},
    // 16-bit word n of the beat (bytes 2n, 2n+1), masked by keep
                                    {8{keep[4]}}, {8{keep[3]}}, {8{keep[2]}},
                                    {8{keep[1]}}, {8{keep[0]}}}) == 64'd0);
        `COVER("F1c_wrap", valid && base == 16'hFFFF && next == 16'hFFFF);
        `COVER("F1c_fold2", valid && base != 16'h0000 && next == 16'h0001);
    end
`ifdef FORMAL_SELFTEST_F1
    // Must fail: a single carry fold is not enough for five 16-bit terms,
    // so the checker has to find the counterexample.
    wire [18:0] st_s = {3'b000, base} + lane(data, keep, 0) + lane(data, keep, 1)
                     + lane(data, keep, 2) + lane(data, keep, 3);
    wire [15:0] st_one_fold = st_s[15:0] + {13'd0, st_s[18:16]};
    `PROP_ALWAYS if (valid) `ASSERT("F1_selftest", next == st_one_fold);
`endif
`endif
endmodule

// inet_csum_update: RFC 1624 eqn 3, HC' = ~(~HC + ~m + m'), for one 16-bit
// field changing from old_word (m) to new_word (m'). Combinational.
//
    // Next sum: restart from 0 on clear, add the word when valid
// Exact for every message except one: if the updated message is all zero
// (every other word and new_word are 0), the true checksum is 0xFFFF but
// the update gives 0x0000; HC alone cannot tell that case apart from a
// non-zero message whose words sum to 0xFFFF, where 0x0000 is right.
module inet_csum_update (
    input  wire [15:0] old_csum,
    input  wire [15:0] old_word,
    input  wire [15:0] new_word,
    output wire [15:0] new_csum
);
    wire [17:0] s = {2'b00, ~old_csum} + {2'b00, ~old_word} + {2'b00, new_word};
    wire [16:0] f = {1'b0, s[15:0]} + {15'd0, s[17:16]};
    wire [15:0] folded = f[15:0] + {15'd0, f[16]};
    assign new_csum = ~folded;
endmodule

`default_nettype wire

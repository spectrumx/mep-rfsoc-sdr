///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_rx.v
//
// Receive-side parser and reply commit for the ARP/ICMP handler
//
// Single clock domain (rx_aclk). Captures header bytes 0-41, writes each
// beat that fits into the reply RAM unless a reply is pending, sums the
// IPv4 header on the fly, and decides at tlast. Outputs: the RAM write
// port, the reply handoff (hs_*), the accepted ARP reply handoff to the
// resolver (lrn_*), and the ARP_REPLIES, ICMP_REPLIES and DROPPED counters.
//
// Reset/boot: rst is synchronous (synchronized in the top level) and
// clears the handshakes and counters. The accept rules use cfg_* from
// arp_icmp_handler_regs, which hold their reset values after an RX reset
// until the next configuration transfer arrives.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler_rx: receive side of the ARP/ICMP handler (rx clock only).
//
// Parses every frame from the MAC's RX stream (no back-pressure), decides at
// tlast whether it is an ARP request or an ICMP echo request for this
// interface, writes the frame into the reply RAM as it arrives, and hands a
// committed reply to the TX side through a 4-phase handshake
// (xpm_cdc_handshake source side, in the top level).
//
// Accept rules (RFC 826, RFC 791, RFC 792), checked at tlast:
//   all:  no error flag (tuser) at tlast; frame at least 60 bytes
//   ARP:  Ethernet dst broadcast or our MAC; type 0x0806; htype 1;
//         ptype 0x0800; hlen 6; plen 4; opcode 1; target IP = our IP
//   ICMP: Ethernet dst = our MAC; type 0x0800; version 4, IHL 5; IPv4 header
//         checksum valid; MF clear, offset 0; protocol 1; IP dst = our IP;
//         ICMP type 8, code 0; IP total length >= 28 and within the frame;
//         frame no longer than the RAM
// A frame that starts while a reply is pending (busy) is not written to the
// RAM; if it would have been answered it is counted as dropped.
//
// ARP replies to this interface (for the resolver, on the TX side):
//   Ethernet dst = our MAC; type 0x0806; htype 1; ptype 0x0800; hlen 6;
//   plen 4; opcode 2; target MAC = our MAC; target IP = our IP; plus the
//   checks for all frames. The sender's MAC and IP and the target IP go to
//   the TX side through a second 4-phase handshake (lrn_*). Replies do not
//   use the RAM, are not affected by busy, and are not counted here; one
//   that arrives while the previous one is still in the handshake is
//   ignored (the resolver asks again).
//
// Byte i of the frame is word i/8, lane i%8 (tdata[8*lane +: 8]).
module arp_icmp_handler_rx #(
    parameter integer ADDR_W = 8,                 // RAM depth 2**ADDR_W words
    parameter integer HS_W = ADDR_W + 186,        // handoff payload width
    parameter [47:0]  MAC_ADDR = 48'h024D_4550_0001
) (
    input  wire              clk,
    input  wire              rst,                 // synchronous, active high

    // Configuration from the registers (rx clock)
    input  wire              cfg_arp_en,
    input  wire              cfg_icmp_en,
    input  wire [31:0]       cfg_ip,

    // MAC RX stream: no back-pressure, tuser = bad frame at tlast
    input  wire              s_tvalid,
    input  wire [63:0]       s_tdata,
    input  wire [7:0]        s_tkeep,
    input  wire              s_tlast,
    input  wire              s_tuser,

    // Reply RAM write port
    output reg               ram_we,
    output reg  [ADDR_W-1:0] ram_addr,
    output reg  [63:0]       ram_din,

    // Reply handoff (xpm_cdc_handshake source side)
    output reg               hs_send,
    input  wire              hs_rcv,
    output reg  [HS_W-1:0]   hs_data,

    output reg               lrn_send,            // ARP reply to the resolver
    input  wire              lrn_rcv,
    output reg  [111:0]      lrn_data,            // {sha, spa, tpa}

    // ARP_REPLIES, ICMP_REPLIES and DROPPED
    output reg  [31:0]       cnt_arp,
    output reg  [31:0]       cnt_icmp,
    output reg  [31:0]       cnt_drop
);
    // Header bytes kept: Ethernet + ARP (42) also covers Ethernet + IPv4
    // + ICMP type, code and checksum (38)
    localparam integer DEPTH = 1 << ADDR_W;
    localparam integer HDR_BYTES = 42;
    localparam integer WIDX_W = 12;               // saturating beat counter

    // ------------------------------------------------------------------
    // Frame position and captured header bytes
    // ------------------------------------------------------------------
    reg  [WIDX_W-1:0] widx;            // index of the current beat
    reg               frame_blocked;   // frame started while busy
    reg  [8*HDR_BYTES-1:0] hdr;        // byte i at hdr[8*i +: 8]

    // Busy while a reply is in the handshake. A frame is blocked when its
    // first beat arrives while busy, and stays blocked to its tlast.
    wire busy = hs_send | hs_rcv;
    wire first = (widx == {WIDX_W{1'b0}});
    wire blocked_now = first ? busy : frame_blocked;

    // Capture header bytes 0-41 from beats 0-5
    genvar gb;
    generate
        for (gb = 0; gb < HDR_BYTES; gb = gb + 1) begin : g_hdr
            always @(posedge clk)
                if (s_tvalid && widx == gb / 8)
                    hdr[8*gb +: 8] <= s_tdata[8*(gb % 8) +: 8];
        end
    endgenerate

    // Beat index (saturating, back to 0 after tlast) and the blocked flag,
    // latched on the first beat
    always @(posedge clk) begin
        if (rst) begin
            widx <= {WIDX_W{1'b0}};
            frame_blocked <= 1'b0;
        end else if (s_tvalid) begin
            if (first)
                frame_blocked <= busy;
            if (s_tlast)
                widx <= {WIDX_W{1'b0}};
            else if (widx != {WIDX_W{1'b1}})
                widx <= widx + 1'b1;
        end
    end

    // The frame goes into the RAM as it arrives (only the ICMP reply uses
    // it), unless a reply is pending.
    always @(posedge clk) begin
        if (rst) begin
            ram_we <= 1'b0;
        end else begin
            ram_we <= s_tvalid && !blocked_now && (widx < DEPTH);
        end
        ram_addr <= widx[ADDR_W-1:0];
        ram_din <= s_tdata;
    end

    // ------------------------------------------------------------------
    // IPv4 header checksum over bytes 14-33 (words 1-4)
    // ------------------------------------------------------------------
    // Bytes 14-33: lanes 6-7 of beat 1, beats 2-3, lanes 0-1 of beat 4
    reg  [7:0]  ip_mask;
    always @(*) begin
        case (widx)
            1: ip_mask = 8'hC0;
            2: ip_mask = 8'hFF;
            3: ip_mask = 8'hFF;
            4: ip_mask = 8'h03;
            default: ip_mask = 8'h00;
        endcase
    end
    wire [15:0] ip_sum;
    inet_csum u_ip_csum (
        .clk(clk),
        .clear(s_tvalid && first),
        .valid(s_tvalid && widx >= 1 && widx <= 4),
        .data(s_tdata),
        .keep(ip_mask & s_tkeep),
        .sum(ip_sum)
    );

    // ------------------------------------------------------------------
    // Decision at tlast. Every header byte comes from a beat before the
    // last one: frames shorter than 60 bytes (8 beats) are rejected, and
    // the header ends in beat 5.
    // ------------------------------------------------------------------
    // Number of bytes marked valid in tkeep
    function [3:0] popcount8(input [7:0] k);
        integer i;
        begin
            popcount8 = 4'd0;
            for (i = 0; i < 8; i = i + 1)
                popcount8 = popcount8 + k[i];
        end
    endfunction

    // Frame length at tlast, and whether the frame fits in the RAM
    wire [WIDX_W+3:0] nbytes = {widx, 3'b000} + popcount8(s_tkeep);
    wire              len_ok = nbytes >= 60;
    wire              fits = widx < DEPTH;

    // Ethernet header (bytes 0-13)
    wire [47:0] eth_dst = {hdr[0 +: 8], hdr[8 +: 8], hdr[16 +: 8], hdr[24 +: 8], hdr[32 +: 8], hdr[40 +: 8]};
    wire [47:0] eth_src = {hdr[48 +: 8], hdr[56 +: 8], hdr[64 +: 8], hdr[72 +: 8], hdr[80 +: 8], hdr[88 +: 8]};
    wire [15:0] eth_type = {hdr[96 +: 8], hdr[104 +: 8]};
    wire        dst_bcast = eth_dst == 48'hFFFF_FFFF_FFFF;
    wire [47:0] cfg_mac = MAC_ADDR;
    wire        dst_ours = eth_dst == cfg_mac;

    // ARP fields (bytes 22-41) and the checks common to request and reply
    wire [47:0] arp_sha = {hdr[176 +: 8], hdr[184 +: 8], hdr[192 +: 8], hdr[200 +: 8], hdr[208 +: 8], hdr[216 +: 8]};
    wire [31:0] arp_spa = {hdr[224 +: 8], hdr[232 +: 8], hdr[240 +: 8], hdr[248 +: 8]};
    wire [47:0] arp_tha = {hdr[256 +: 8], hdr[264 +: 8], hdr[272 +: 8], hdr[280 +: 8], hdr[288 +: 8], hdr[296 +: 8]};
    wire [31:0] arp_tpa = {hdr[304 +: 8], hdr[312 +: 8], hdr[320 +: 8], hdr[328 +: 8]};
    wire arp_hdr_ok = eth_type == 16'h0806
                      && {hdr[112 +: 8], hdr[120 +: 8]} == 16'h0001
                      && {hdr[128 +: 8], hdr[136 +: 8]} == 16'h0800
                      && hdr[144 +: 8] == 8'd6 && hdr[152 +: 8] == 8'd4;
    // ARP request for our IP; ARP reply to our MAC and IP
    wire arp_ok = (dst_bcast || dst_ours)
                  && arp_hdr_ok
                  && {hdr[160 +: 8], hdr[168 +: 8]} == 16'h0001
                  && arp_tpa == cfg_ip;
    wire arp_reply_ok = dst_ours
                        && arp_hdr_ok
                        && {hdr[160 +: 8], hdr[168 +: 8]} == 16'h0002
                        && arp_tha == cfg_mac
                        && arp_tpa == cfg_ip;

    // IPv4 and ICMP fields. Byte 20 bits 5:0 and byte 21 are MF and the
    // fragment offset (DF is not checked).
    wire [15:0] ip_total = {hdr[128 +: 8], hdr[136 +: 8]};
    wire [31:0] ip_src = {hdr[208 +: 8], hdr[216 +: 8], hdr[224 +: 8], hdr[232 +: 8]};
    wire [31:0] ip_dst = {hdr[240 +: 8], hdr[248 +: 8], hdr[256 +: 8], hdr[264 +: 8]};
    wire [15:0] icmp_csum_old = {hdr[288 +: 8], hdr[296 +: 8]};
    wire icmp_ok = dst_ours
                   && eth_type == 16'h0800
                   && hdr[112 +: 8] == 8'h45
                   && ip_sum == 16'hFFFF
                   && hdr[160 +: 6] == 6'd0 && hdr[168 +: 8] == 8'd0
                   && hdr[184 +: 8] == 8'd1
                   && ip_dst == cfg_ip
                   && hdr[272 +: 8] == 8'd8 && hdr[280 +: 8] == 8'd0
                   && ip_total >= 16'd28
                   && ({1'b0, ip_total} + 17'd14) <= nbytes;

    // Commit or drop at tlast. ARP takes precedence over ICMP; a request
    // that would be answered but cannot be committed is dropped. learn: an
    // accepted ARP reply, taken only while its handshake is idle.
    wire end_good = s_tvalid && s_tlast && !s_tuser && len_ok;
    wire want_arp = end_good && cfg_arp_en && arp_ok;
    wire want_icmp = end_good && cfg_icmp_en && icmp_ok;
    wire commit_arp = want_arp && !blocked_now;
    wire commit_icmp = want_icmp && !want_arp && !blocked_now && fits;
    wire commit = commit_arp || commit_icmp;
    wire drop = (want_arp || want_icmp) && !commit;
    wire learn = end_good && arp_reply_ok;
    wire learn_take = learn && !lrn_send && !lrn_rcv;

    // Reply ICMP checksum for the type change 8 -> 0 (RFC 1624)
    wire [15:0] icmp_csum_new;
    inet_csum_update u_icmp_csum (
        .old_csum(icmp_csum_old),
        .old_word(16'h0800),            // type 8, code 0
        .new_word(16'h0000),            // type 0, code 0
        .new_csum(icmp_csum_new)
    );

    // Handoff payload, MSB first:
    // {kind_arp, nbeats[ADDR_W:0], last_keep[7:0], peer_mac[47:0],
    //  peer_ip[31:0], our_mac[47:0], our_ip[31:0], icmp_csum[15:0]}
    localparam [ADDR_W:0] ARP_BEATS = 8;
    wire [ADDR_W:0] icmp_nbeats = widx[ADDR_W:0] + 1'b1;
    wire [HS_W-1:0] payload = commit_arp
        ? {1'b1, ARP_BEATS, 8'h0F, arp_sha, arp_spa,
           cfg_mac, cfg_ip, 16'h0000}
        : {1'b0, icmp_nbeats, s_tkeep, eth_src, ip_src,
           cfg_mac, cfg_ip, icmp_csum_new};

    // Reply handshake source: hold send and payload until rcv, and count
    // committed replies and drops
    always @(posedge clk) begin
        if (rst) begin
            hs_send <= 1'b0;
            hs_data <= {HS_W{1'b0}};
            cnt_arp <= 32'd0;
            cnt_icmp <= 32'd0;
            cnt_drop <= 32'd0;
        end else begin
            if (commit) begin
                hs_send <= 1'b1;
                hs_data <= payload;
            end else if (hs_send && hs_rcv) begin
                hs_send <= 1'b0;
            end
            if (commit_arp) cnt_arp <= cnt_arp + 1'b1;
            if (commit_icmp) cnt_icmp <= cnt_icmp + 1'b1;
            if (drop) cnt_drop <= cnt_drop + 1'b1;
        end
    end

    // ARP reply handshake source to the resolver
    always @(posedge clk) begin
        if (rst) begin
            lrn_send <= 1'b0;
            lrn_data <= 112'd0;
        end else if (learn_take) begin
            lrn_send <= 1'b1;
            lrn_data <= {arp_sha, arp_spa, arp_tpa};
        end else if (lrn_send && lrn_rcv) begin
            lrn_send <= 1'b0;
        end
    end

`ifdef FORMAL
`define ARP_ICMP_PROPS
`endif
`ifdef ASSERT_SIM
`define ARP_ICMP_PROPS
`endif
`ifdef ARP_ICMP_PROPS
`include "arp_icmp_handler_props.vh"
    // ------------------------------------------------------------------
    // F3 properties (A5-A7, A9, A10) and the handoff
    // guarantees the TX side assumes.
    // ------------------------------------------------------------------
    reg        f_past = 1'b0;
    reg        f_past_rst, f_past_send, f_past_rcv, f_past_lsend, f_past_lrcv;
    reg [31:0] f_past_arp, f_past_icmp, f_past_drop;
    always @(posedge clk) begin
        f_past <= 1'b1;
        f_past_rst <= rst;
        f_past_send <= hs_send;
        f_past_rcv <= hs_rcv;
        f_past_lsend <= lrn_send;
        f_past_lrcv <= lrn_rcv;
        f_past_arp <= cnt_arp;
        f_past_icmp <= cnt_icmp;
        f_past_drop <= cnt_drop;
    end

    function f_keep_ok(input [7:0] k);
        f_keep_ok = (k == 8'h01 || k == 8'h03 || k == 8'h07 || k == 8'h0F
                     || k == 8'h1F || k == 8'h3F || k == 8'h7F || k == 8'hFF);
    endfunction

    `PROP_ALWAYS begin
        // Environment: the MAC's RX stream and the handshake partner.
`ifdef FORMAL
        if (!f_past) `ASSUME("rx_init_reset", rst);
`endif
        if (s_tvalid && !s_tlast) `ASSUME("rx_keep_full", s_tkeep == 8'hFF);
        if (s_tvalid && s_tlast) `ASSUME("rx_keep_last", f_keep_ok(s_tkeep));
        if (f_past && !f_past_rst) begin
            // 4-phase: rcv rises only while send is high, falls only while
            // send is low.
            if (hs_rcv && !f_past_rcv) `ASSUME("hs_rcv_rise", f_past_send);
            if (!hs_rcv && f_past_rcv) `ASSUME("hs_rcv_fall", !f_past_send);
            if (lrn_rcv && !f_past_lrcv) `ASSUME("lrn_rcv_rise", f_past_lsend);
            if (!lrn_rcv && f_past_lrcv) `ASSUME("lrn_rcv_fall", !f_past_lsend);
        end
        // Induction helper: a frame that started while idle stays idle
        // until its tlast (only a commit makes the handler busy).
        if (!rst && !first && !frame_blocked) `ASSERT("I_idle_frame", !busy);

        if (f_past && !rst) begin
        // A6: no commit for a frame with tuser set at tlast.
        if (commit) `ASSERT("A6", !s_tuser);
        // A7: no commit while busy.
        if (commit) `ASSERT("A7", !busy);
        // Handoff guarantees (assumed by the TX side).
        if (commit) begin
            `ASSERT("RX_len", nbytes >= 60);
            `ASSERT("RX_keep", f_keep_ok(s_tkeep));
            if (commit_icmp) `ASSERT("RX_fits", icmp_nbeats <= DEPTH && icmp_nbeats >= 8);
        end
        // Busy is the handshake: never a commit while one is in flight.
        `ASSERT("A7b", !(commit && hs_send));

`ifdef FORMAL_SELFTEST_F3
        // Must fail: replies do get committed.
        `ASSERT("F3_selftest", !commit);
`endif
        `COVER("C_arp_commit", commit_arp);
        `COVER("C_icmp_commit", commit_icmp);
        `COVER("C_drop_busy", drop && busy);
        `COVER("C_learn", learn_take);
        // A12: a learned reply is a good, complete ARP reply to us.
        if (learn_take) `ASSERT("A12", !s_tuser && nbytes >= 60 && arp_reply_ok);
        // A12b: an ARP reply never commits an answer.
        if (learn) `ASSERT("A12b", !commit);
        end
    end

    always @(posedge clk) begin
        if (f_past && !f_past_rst && !rst) begin
            // A5 (registered form): no RAM write for a blocked frame.
            if (ram_we) `ASSERT("A5w", 1'b1);
            // A7: busy clears only through the handshake.
            if (f_past_send && !hs_send) `ASSERT("A7c", f_past_rcv);
            // A10: counters never decrease and step by at most one.
            `ASSERT("A10a", cnt_arp == f_past_arp || cnt_arp == f_past_arp + 1);
            `ASSERT("A10i", cnt_icmp == f_past_icmp || cnt_icmp == f_past_icmp + 1);
            `ASSERT("A10d", cnt_drop == f_past_drop || cnt_drop == f_past_drop + 1);
        end
        // A9: after reset nothing is sent until a new request commits.
        if (f_past && f_past_rst) `ASSERT("A9", !hs_send);
    end

    // A5, checked on the RAM write port: a write is never issued for a
    // beat of a frame that started while busy.
    reg f_blocked_beat;
    always @(posedge clk) f_blocked_beat <= s_tvalid && blocked_now;
    `PROP_ALWAYS if (f_past && !f_past_rst && !rst && f_blocked_beat) `ASSERT("A5r", !ram_we);
`endif
endmodule

`default_nettype wire

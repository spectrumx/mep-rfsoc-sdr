///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_arp.v
//
// ARP resolver and request generator for the ARP/ICMP handler
//
// Single clock domain (tx_aclk). Inputs: IP_ADDR and DST_IP from the
// registers (cfg_*) and accepted ARP replies from the RX side (lrn_*).
// Outputs: src_ip, dst_ip, dst_mac and dst_valid to the UDP streams, the
// ARP_STATUS word and request/resolve counters to the registers, and
// 60-byte ARP requests on m_* to the output mux.
//
// Reset/boot: rst is synchronous. After reset the IPs hold DEFAULT_IP and
// DEFAULT_DST_IP, dst_valid is low, and no request is sent and no reply
// accepted until the first configuration transfer arrives.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler_arp: ARP resolver and request generator (tx clock only).
// Written from RFC 826.
//
// Holds the interface IP and the destination IP (from the registers, both
// in one transfer), finds the destination's MAC by ARP, and drives the four
// addresses and a valid flag to the UDP streams as one consistent set:
//
//   src_ip, dst_ip  change only together with dst_valid going low, so no
//                   stream ever pairs a new IP with the old MAC
//   dst_mac         changes only when a reply from dst_ip to src_ip is
//                   accepted (lrn_valid)
//   dst_valid       rises only on such a reply; a destination that stops
//                   answering is marked stale but kept and used
//
// Requests: the first as soon as the configuration has arrived after reset
// (or changed), then every RETRY_MS until a reply, then every REFRESH_MS
// once resolved. Once resolved, a request sent while the previous one is
// unanswered counts as missed (consecutive, saturating at 255); after
// STALE_MISSES the entry is stale and requests go every RETRY_MS. Each request is one 60-byte frame (8 beats), sent on
// m_axis without gaps and held until accepted.
module arp_icmp_handler_arp #(
    // Interface MAC and the IP reset values
    parameter [47:0]  MAC_ADDR = 48'h024D_4550_0001,
    parameter [31:0]  DEFAULT_IP = 32'hC0A8_0463,
    parameter [31:0]  DEFAULT_DST_IP = 32'hC0A8_0401,
    // Request timing and stale threshold
    parameter integer TICK_CYCLES = 156250,   // clock cycles per millisecond
    parameter integer RETRY_MS = 1000,
    parameter integer REFRESH_MS = 60000,
    parameter integer STALE_MISSES = 3
) (
    input  wire         clk,
    input  wire         rst,                  // synchronous, active high

    // Addresses from the registers (both IPs in one transfer)
    input  wire         cfg_valid,            // one-cycle pulse
    input  wire [31:0]  cfg_ip,
    input  wire [31:0]  cfg_dst_ip,

    // Accepted ARP replies from the RX side
    input  wire         lrn_valid,            // one-cycle pulse
    input  wire [111:0] lrn_data,             // {sha, spa, tpa}

    // Addresses for the UDP streams
    output reg  [31:0]  src_ip,
    output reg  [31:0]  dst_ip,
    output reg  [47:0]  dst_mac,
    output reg          dst_valid,

    // ARP_STATUS, ARP_REQUESTS and ARP_RESOLVES
    output wire [31:0]  status,
    output reg  [31:0]  cnt_req,
    output reg  [31:0]  cnt_res,

    // ARP request stream to the output mux
    output reg          m_tvalid,
    input  wire         m_tready,
    output reg  [63:0]  m_tdata,
    output reg  [7:0]   m_tkeep,
    output reg          m_tlast
);
    // Millisecond prescaler width
    localparam integer PRE_W = (TICK_CYCLES > 1) ? $clog2(TICK_CYCLES) : 1;

    // Resolver state: configuration seen, stale, reply awaited, misses in
    // a row, time since the last accepted reply (age_s saturates at
    // 0xFFFF, its reset value), request timer and the ms prescaler
    reg              cfg_seen;
    reg              stale, awaiting;
    reg  [7:0]       missed;
    reg  [15:0]      age_s;
    reg  [9:0]       age_ms;
    reg  [31:0]      timer_ms;     // milliseconds until the next request
    reg  [PRE_W-1:0] pre;
    wire             tick = (pre == TICK_CYCLES - 1);

    // Request being sent: its addresses are latched at the start.
    reg              gen_active;
    reg  [2:0]       gen_beat;
    reg  [31:0]      gen_spa, gen_tpa;
    reg              gen_dirty;    // addresses changed while it was sent

    // ARP_STATUS word, as in the register map
    assign status = {age_s, missed, 5'd0, awaiting, stale, dst_valid};

    // Accepted reply fields: sender MAC, sender IP, target IP
    wire [47:0] l_sha = lrn_data[111:64];
    wire [31:0] l_spa = lrn_data[63:32];
    wire [31:0] l_tpa = lrn_data[31:0];

    // cfg_change: first configuration, or either IP differs
    // accept: a reply from dst_ip to src_ip, not in a cfg_change cycle
    // start: the timer has run out and no request is being sent
    wire cfg_change = cfg_valid && (!cfg_seen || cfg_ip != src_ip || cfg_dst_ip != dst_ip);
    wire accept = lrn_valid && cfg_seen && !cfg_change
                  && l_spa == dst_ip && l_tpa == src_ip;
    wire start = cfg_seen && !gen_active && timer_ms == 32'd0 && !cfg_change;
    wire beat_out = m_tvalid && m_tready;
    wire done = beat_out && m_tlast;

    // Request byte at frame offset idx (RFC 826; Ethernet type 0x0806).
    function [7:0] req_byte(input integer idx, input [31:0] spa, input [31:0] tpa);
        begin
            case (idx)
                0, 1, 2, 3, 4, 5:       req_byte = 8'hFF;                  // broadcast
                6, 7, 8, 9, 10, 11:     req_byte = MAC_ADDR[47 - 8*(idx - 6) -: 8];
                12:                     req_byte = 8'h08;
                13:                     req_byte = 8'h06;
                14:                     req_byte = 8'h00;                  // htype 1
                15:                     req_byte = 8'h01;
                16:                     req_byte = 8'h08;                  // ptype IPv4
                17:                     req_byte = 8'h00;
                18:                     req_byte = 8'd6;
                19:                     req_byte = 8'd4;
                20:                     req_byte = 8'h00;                  // opcode 1
                21:                     req_byte = 8'h01;
                22, 23, 24, 25, 26, 27: req_byte = MAC_ADDR[47 - 8*(idx - 22) -: 8];
                28, 29, 30, 31:         req_byte = spa[31 - 8*(idx - 28) -: 8];
                38, 39, 40, 41:         req_byte = tpa[31 - 8*(idx - 38) -: 8];
                default:                req_byte = 8'h00;                  // tha, padding
            endcase
        end
    endfunction

    // Request beat w (bytes 8w to 8w+7)
    function [63:0] req_word(input [2:0] w, input [31:0] spa, input [31:0] tpa);
        integer l;
        begin
            for (l = 0; l < 8; l = l + 1)
                req_word[8*l +: 8] = req_byte(w * 8 + l, spa, tpa);
        end
    endfunction

    // Millisecond tick prescaler
    always @(posedge clk) begin
        if (rst) begin
            pre <= {PRE_W{1'b0}};
        end else begin
            pre <= tick ? {PRE_W{1'b0}} : pre + 1'b1;
        end
    end

    // Resolver state.
    always @(posedge clk) begin
        if (rst) begin
            cfg_seen <= 1'b0;
            src_ip <= DEFAULT_IP;
            dst_ip <= DEFAULT_DST_IP;
            dst_mac <= 48'd0;
            dst_valid <= 1'b0;
            stale <= 1'b0;
            awaiting <= 1'b0;
            missed <= 8'd0;
            age_s <= 16'hFFFF;
            age_ms <= 10'd0;
            timer_ms <= 32'd0;
            cnt_req <= 32'd0;
            cnt_res <= 32'd0;
            gen_dirty <= 1'b0;
        end else begin
            // Request timer and reply age, in milliseconds
            if (tick) begin
                if (timer_ms != 32'd0) timer_ms <= timer_ms - 1'b1;
                if (age_ms == 10'd999) begin
                    age_ms <= 10'd0;
                    if (age_s != 16'hFFFF) age_s <= age_s + 1'b1;
                end else begin
                    age_ms <= age_ms + 1'b1;
                end
            end

            // Request sent: count it and set the timer for the next one. Once
            // resolved, a request sent while the previous one is unanswered
            // counts as missed.
            if (done) begin
                cnt_req <= cnt_req + 1'b1;
                gen_dirty <= 1'b0;
                if (gen_dirty || cfg_change) begin
                    // sent for the old addresses: ask again at once
                    timer_ms <= 32'd0;
                end else begin
                    awaiting <= 1'b1;
                    if (dst_valid && awaiting) begin
                        if (missed != 8'hFF) missed <= missed + 1'b1;
                        if (missed + 1 >= STALE_MISSES) stale <= 1'b1;
                    end
                    timer_ms <= (dst_valid && !(stale || (awaiting && missed + 1 >= STALE_MISSES)))
                                ? REFRESH_MS : RETRY_MS;
                end
            end

            // New addresses: clear the entry and send a request at once
            if (cfg_change) begin
                cfg_seen <= 1'b1;
                src_ip <= cfg_ip;
                dst_ip <= cfg_dst_ip;
                dst_valid <= 1'b0;
                dst_mac <= 48'd0;
                stale <= 1'b0;
                awaiting <= 1'b0;
                missed <= 8'd0;
                timer_ms <= 32'd0;
                if (gen_active && !done) gen_dirty <= 1'b1;
            end else if (accept) begin
                // Accepted reply: take the sender MAC and mark the entry fresh
                dst_mac <= l_sha;
                dst_valid <= 1'b1;
                stale <= 1'b0;
                awaiting <= 1'b0;
                missed <= 8'd0;
                age_s <= 16'd0;
                age_ms <= 10'd0;
                cnt_res <= cnt_res + 1'b1;
                // Next request a refresh period from now, unless a resolved,
                // healthy entry's refresh timer is already running.
                if (done || !dst_valid || stale) timer_ms <= REFRESH_MS;
                // A request that ends in this cycle is still unanswered.
                if (done && !gen_dirty) awaiting <= 1'b1;
            end
        end
    end

    // Request generator.
    always @(posedge clk) begin
        if (rst) begin
            gen_active <= 1'b0;
            gen_beat <= 3'd0;
            gen_spa <= 32'd0;
            gen_tpa <= 32'd0;
            m_tvalid <= 1'b0;
            m_tdata <= 64'd0;
            m_tkeep <= 8'h00;
            m_tlast <= 1'b0;
        end else if (!gen_active) begin
            // Idle: start a request, latching both IPs and loading beat 0
            if (start) begin
                gen_active <= 1'b1;
                gen_spa <= src_ip;
                gen_tpa <= dst_ip;
                gen_beat <= 3'd0;
                m_tvalid <= 1'b1;
                m_tdata <= req_word(3'd0, src_ip, dst_ip);
                m_tkeep <= 8'hFF;
                m_tlast <= 1'b0;
            end
        end else if (beat_out) begin
            // Beat accepted: finish after beat 7, else load the next beat
            if (m_tlast) begin
                gen_active <= 1'b0;
                m_tvalid <= 1'b0;
                m_tlast <= 1'b0;
            end else begin
                gen_beat <= gen_beat + 1'b1;
                m_tdata <= req_word(gen_beat + 1'b1, gen_spa, gen_tpa);
                m_tlast <= (gen_beat + 1'b1 == 3'd7);
                m_tkeep <= (gen_beat + 1'b1 == 3'd7) ? 8'h0F : 8'hFF;
            end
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
    // F5 properties: request frames and the address set.
    // ------------------------------------------------------------------
    reg         f_past = 1'b0;
    reg         f_past_rst, f_past_valid, f_past_ready, f_past_last, f_past_dv;
    reg         f_past_lrn, f_past_accept_ok, f_past_cfg_change;
    reg  [63:0] f_past_data;
    reg  [7:0]  f_past_keep;
    reg  [31:0] f_past_src, f_past_dst;
    reg  [47:0] f_past_mac, f_past_sha;
    always @(posedge clk) begin
        f_past <= 1'b1;
        f_past_rst <= rst;
        f_past_valid <= m_tvalid;
        f_past_ready <= m_tready;
        f_past_last <= m_tlast;
        f_past_data <= m_tdata;
        f_past_keep <= m_tkeep;
        f_past_dv <= dst_valid;
        f_past_src <= src_ip;
        f_past_dst <= dst_ip;
        f_past_mac <= dst_mac;
        f_past_lrn <= lrn_valid;
        f_past_sha <= l_sha;
        f_past_accept_ok <= lrn_valid && l_spa == dst_ip && l_tpa == src_ip;
        f_past_cfg_change <= cfg_change;
    end

    // Beats accepted in the current request.
    reg [3:0] f_beats;
    always @(posedge clk) begin
        if (rst) f_beats <= 4'd0;
        else if (beat_out) f_beats <= m_tlast ? 4'd0 : f_beats + 1'b1;
    end

    `PROP_ALWAYS begin
`ifdef FORMAL
        if (!f_past) `ASSUME("arp_init_reset", rst);
`endif
        if (f_past && !rst) begin
        // R1: a request is 8 beats, all bytes before the last word, 4 in it.
        if (m_tvalid && !m_tlast) `ASSERT("R1a", m_tkeep == 8'hFF);
        if (m_tvalid && m_tlast) `ASSERT("R1b", m_tkeep == 8'h0F && f_beats == 4'd7);
        // R2: no gap inside a request.
        if (gen_active) `ASSERT("R2", m_tvalid);
        if (!gen_active) `ASSERT("R2b", !m_tvalid && f_beats == 4'd0);
        // Helper invariants.
        if (gen_active) `ASSERT("I_beat", f_beats == {1'b0, gen_beat});
        if (m_tvalid) `ASSERT("I_last", m_tlast == (gen_beat == 3'd7));
        if (m_tvalid) `ASSERT("I_keep", m_tkeep == ((gen_beat == 3'd7) ? 8'h0F : 8'hFF));
        `ASSERT("I_stale", !stale || dst_valid);
        `ASSERT("I_pre", pre < TICK_CYCLES);
        if (dst_valid) `ASSERT("I_seen", cfg_seen);

`ifdef FORMAL_SELFTEST_F5
        // Must fail: the destination does get resolved.
        `ASSERT("F5_selftest", !dst_valid);
`endif
        `COVER("C_request", done);
        `COVER("C_resolved", dst_valid && cnt_req != 0);
        `COVER("C_stale", stale);
        `COVER("C_refresh", dst_valid && done);
        end
    end

    always @(posedge clk) begin
        if (f_past && !f_past_rst && !rst) begin
            // R3: held until accepted.
            if (f_past_valid && !f_past_ready) begin
                `ASSERT("R3v", m_tvalid);
                `ASSERT("R3d", m_tdata == f_past_data && m_tkeep == f_past_keep
                               && m_tlast == f_past_last);
            end
            // R4: the IPs change only with dst_valid low.
            if (src_ip != f_past_src || dst_ip != f_past_dst) `ASSERT("R4", !dst_valid);
            // R5: dst_valid rises only on a reply from dst_ip to src_ip.
            if (dst_valid && !f_past_dv) `ASSERT("R5", f_past_accept_ok && !f_past_cfg_change);
            // R6: the MAC changes only to an accepted reply's sender, or to
            // zero when the addresses change.
            if (dst_mac != f_past_mac)
                `ASSERT("R6", (f_past_accept_ok && dst_mac == f_past_sha)
                              || (f_past_cfg_change && dst_mac == 48'd0));
        end
        if (f_past && f_past_rst) `ASSERT("R8", !m_tvalid && !dst_valid);
    end
`endif
endmodule

`default_nettype wire

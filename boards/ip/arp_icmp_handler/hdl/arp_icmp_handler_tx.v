///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_tx.v
//
// Reply generator for the ARP/ICMP handler
//
// Single clock domain (tx_aclk). Takes one reply at a time from the RX
// handoff (hs_*), reads the request back from the reply RAM, patches the
// header bytes, and sends the frame on m_* (64-bit AXI-Stream) to the
// output mux. hs_ack rises once the last beat is accepted and falls after
// hs_req falls.
//
// Reset/boot: rst is synchronous. A reset during a reply restarts it:
// hs_req is still high, so the reply is taken again from S_IDLE.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// arp_icmp_handler_tx: transmit side of the ARP/ICMP handler (tx clock only).
//
// Takes one committed reply from the RX side (xpm_cdc_handshake destination
// side with an external acknowledge, in the top level), streams it to the
// switch and acknowledges when the last beat has been accepted.
//
//   ICMP echo reply: the request read back from the reply RAM with the
//     Ethernet and IPv4 addresses swapped, ICMP type 8 -> 0 and the ICMP
//     checksum from the RX side; everything else unchanged, same length.
//   ARP reply: generated from the handoff fields (60 bytes, 8 beats), RAM
//     data ignored.
//
// The output never pauses inside a frame: the RAM (read latency 1) is read
// one word ahead and the next word is fetched in the cycle the current one
// is accepted.
module arp_icmp_handler_tx #(
    // RAM depth and handoff width (as in arp_icmp_handler_rx)
    parameter integer ADDR_W = 8,
    parameter integer HS_W = ADDR_W + 186
) (
    input  wire              clk,
    input  wire              rst,                 // synchronous, active high

    // Reply handoff (xpm_cdc_handshake destination side, external ack)
    input  wire              hs_req,
    input  wire [HS_W-1:0]   hs_data,
    output reg               hs_ack,

    // Reply RAM read port (read latency 1)
    output wire              ram_en,
    output wire [ADDR_W-1:0] ram_addr,
    input  wire [63:0]       ram_dout,

    // Reply stream to the output mux
    output reg               m_tvalid,
    input  wire              m_tready,
    output reg  [63:0]       m_tdata,
    output reg  [7:0]        m_tkeep,
    output reg               m_tlast
);
    // Reply states: wait for a handoff, send the frame, wait for hs_req
    // to fall
    localparam [1:0] S_IDLE = 2'd0, S_RUN = 2'd1, S_DONE = 2'd2;

    // State and the handoff fields latched when a reply starts
    reg  [1:0]      state;
    reg             kind_arp;
    reg  [ADDR_W:0] nbeats;
    reg  [7:0]      last_keep;
    reg  [47:0]     peer_mac, our_mac;
    reg  [31:0]     peer_ip, our_ip;
    reg  [15:0]     icmp_csum;

    // RAM read-ahead: the fetched word waits on ram_dout until loaded
    reg  [ADDR_W:0] next_addr;   // next RAM word to fetch
    reg  [ADDR_W:0] dout_idx;    // word index now on ram_dout
    reg             dout_valid;

    // The output register loads when empty or when its beat is accepted.
    // The RAM is read while words remain and the read-ahead word is
    // absent or being loaded.
    wire load = !m_tvalid || m_tready;
    assign ram_en = (state == S_RUN) && (next_addr < nbeats) && (!dout_valid || load);
    assign ram_addr = next_addr[ADDR_W-1:0];

    // Byte k of a MAC or IPv4 address, most significant byte first.
    function [7:0] mac_byte(input [47:0] mac, input integer k);
        mac_byte = mac[47 - 8*k -: 8];
    endfunction
    function [7:0] ip_byte(input [31:0] ip, input integer k);
        ip_byte = ip[31 - 8*k -: 8];
    endfunction

    // Header patch. Both kinds: bytes 0-11 (Ethernet dst = peer, src =
    // ours). ARP: bytes 12-41 generated, the rest zero. ICMP: bytes
    // 26-33 IPs swapped, byte 34 type 0, bytes 36-37 checksum.
    function [7:0] reply_byte(input integer idx, input [7:0] b);
        begin
            reply_byte = kind_arp ? 8'h00 : b;
            if (idx < 6) begin
                reply_byte = mac_byte(peer_mac, idx);
            end else if (idx < 12) begin
                reply_byte = mac_byte(our_mac, idx - 6);
            end else if (kind_arp) begin
                case (idx)
                    12: reply_byte = 8'h08;      // type ARP
                    13: reply_byte = 8'h06;
                    14: reply_byte = 8'h00;      // htype 1
                    15: reply_byte = 8'h01;
                    16: reply_byte = 8'h08;      // ptype IPv4
                    17: reply_byte = 8'h00;
                    18: reply_byte = 8'd6;       // hlen
                    19: reply_byte = 8'd4;       // plen
                    20: reply_byte = 8'h00;      // opcode 2 (reply)
                    21: reply_byte = 8'h02;
                    22, 23, 24, 25, 26, 27: reply_byte = mac_byte(our_mac, idx - 22);
                    28, 29, 30, 31:         reply_byte = ip_byte(our_ip, idx - 28);
                    32, 33, 34, 35, 36, 37: reply_byte = mac_byte(peer_mac, idx - 32);
                    38, 39, 40, 41:         reply_byte = ip_byte(peer_ip, idx - 38);
                    default:                reply_byte = 8'h00;
                endcase
            end else begin
                case (idx)
                    26, 27, 28, 29: reply_byte = ip_byte(our_ip, idx - 26);
                    30, 31, 32, 33: reply_byte = ip_byte(peer_ip, idx - 30);
                    34:             reply_byte = 8'h00;              // type 0
                    36:             reply_byte = icmp_csum[15:8];
                    37:             reply_byte = icmp_csum[7:0];
                    default:        reply_byte = b;
                endcase
            end
        end
    endfunction

    // Patch the eight bytes of beat w
    function [63:0] reply_word(input [ADDR_W:0] w, input [63:0] d);
        integer l;
        begin
            for (l = 0; l < 8; l = l + 1)
                reply_word[8*l +: 8] = reply_byte(w * 8 + l, d[8*l +: 8]);
        end
    endfunction

    // Reply state machine
    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE;
            hs_ack <= 1'b0;
            m_tvalid <= 1'b0;
            m_tlast <= 1'b0;
            m_tkeep <= 8'h00;
            m_tdata <= 64'd0;
            dout_valid <= 1'b0;
            next_addr <= {(ADDR_W+1){1'b0}};
            dout_idx <= {(ADDR_W+1){1'b0}};
            kind_arp <= 1'b0;
            nbeats <= {(ADDR_W+1){1'b0}};
        end else begin
            case (state)
                S_IDLE: begin
                    // Latch the handoff fields and start reading at word 0
                    if (hs_req && !hs_ack) begin
                        {kind_arp, nbeats, last_keep, peer_mac, peer_ip,
                         our_mac, our_ip, icmp_csum} <= hs_data;
                        next_addr <= {(ADDR_W+1){1'b0}};
                        dout_valid <= 1'b0;
                        state <= S_RUN;
                    end
                end
                S_RUN: begin
                    // Load the next reply word, or go empty if none is ready
                    if (load) begin
                        if (dout_valid) begin
                            m_tvalid <= 1'b1;
                            m_tdata <= reply_word(dout_idx, ram_dout);
                            m_tlast <= (dout_idx == nbeats - 1'b1);
                            m_tkeep <= (dout_idx == nbeats - 1'b1) ? last_keep : 8'hFF;
                        end else begin
                            m_tvalid <= 1'b0;
                        end
                    end
                    // Fetch the next word, or free the read-ahead once loaded
                    if (ram_en) begin
                        dout_valid <= 1'b1;
                        dout_idx <= next_addr;
                        next_addr <= next_addr + 1'b1;
                    end else if (load && dout_valid) begin
                        dout_valid <= 1'b0;
                    end
                    // Last beat accepted: acknowledge the handoff
                    if (m_tvalid && m_tready && m_tlast) begin
                        m_tvalid <= 1'b0;
                        m_tlast <= 1'b0;
                        hs_ack <= 1'b1;
                        state <= S_DONE;
                    end
                end
                default: begin   // S_DONE: wait for the request to drop
                    if (!hs_req) begin
                        hs_ack <= 1'b0;
                        state <= S_IDLE;
                    end
                end
            endcase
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
    // F4 properties (A1-A4, A8, A9, A11)
    // ------------------------------------------------------------------
    localparam integer DEPTH = 1 << ADDR_W;
    reg        f_past = 1'b0;
    reg        f_past_rst, f_past_req, f_past_ack;
    reg        f_past_valid, f_past_ready, f_past_last;
    reg [63:0] f_past_data;
    reg [7:0]  f_past_keep;
    reg [HS_W-1:0] f_past_hs_data;
    always @(posedge clk) begin
        f_past <= 1'b1;
        f_past_rst <= rst;
        f_past_req <= hs_req;
        f_past_ack <= hs_ack;
        f_past_valid <= m_tvalid;
        f_past_ready <= m_tready;
        f_past_last <= m_tlast;
        f_past_data <= m_tdata;
        f_past_keep <= m_tkeep;
        f_past_hs_data <= hs_data;
    end

    function f_keep_ok(input [7:0] k);
        f_keep_ok = (k == 8'h01 || k == 8'h03 || k == 8'h07 || k == 8'h0F
                     || k == 8'h1F || k == 8'h3F || k == 8'h7F || k == 8'hFF);
    endfunction

    // Fields of the incoming handoff, for the assumptions.
    wire            a_kind = hs_data[HS_W-1];
    wire [ADDR_W:0] a_nbeats = hs_data[HS_W-2 -: ADDR_W+1];
    wire [7:0]      a_keep = hs_data[HS_W-ADDR_W-3 -: 8];

    // Bytes and beats of the frame being sent.
    reg [ADDR_W+1:0] f_beats;     // beats accepted in this frame
    reg              f_in_frame;
    reg [1:0]        f_frames;    // frames sent for this handoff
    always @(posedge clk) begin
        if (rst) begin
            f_beats <= 0;
            f_in_frame <= 1'b0;
            f_frames <= 2'd0;
        end else begin
            if (m_tvalid && m_tready) begin
                f_beats <= m_tlast ? 0 : f_beats + 1'b1;
                f_in_frame <= !m_tlast;
                if (m_tlast && f_frames != 2'd3) f_frames <= f_frames + 1'b1;
            end
            if (state == S_IDLE) f_frames <= 2'd0;
        end
    end

    `PROP_ALWAYS begin
        // Environment: the handoff (RX side guarantees, F3) and the
        // xpm_cdc_handshake destination protocol.
`ifdef FORMAL
        if (!f_past) `ASSUME("tx_init_reset", rst);
`endif
        if (hs_req) begin
            `ASSUME("hs_nbeats", a_nbeats >= 8 && a_nbeats <= DEPTH);
            `ASSUME("hs_keep", f_keep_ok(a_keep));
            if (a_kind) `ASSUME("hs_arp", a_nbeats == 8 && a_keep == 8'h0F);
        end
        if (f_past && !f_past_rst && !rst) begin
            if (hs_req && f_past_req) `ASSUME("hs_stable", hs_data == f_past_hs_data);
            if (hs_req && !f_past_req) `ASSUME("hs_req_rise", !f_past_ack);
            if (!hs_req && f_past_req) `ASSUME("hs_req_fall", f_past_ack);
        end

        if (f_past && !rst) begin
        // A2: tkeep all ones before tlast, contiguous on tlast.
        if (m_tvalid && !m_tlast) `ASSERT("A2a", m_tkeep == 8'hFF);
        if (m_tvalid && m_tlast) `ASSERT("A2b", f_keep_ok(m_tkeep));
        // A3: every frame at least 60 bytes; ARP exactly 60.
        if (m_tvalid && m_tlast) begin
            `ASSERT("A3", f_beats >= 7);
            if (kind_arp) `ASSERT("A3arp", f_beats == 7 && m_tkeep == 8'h0F);
        end
        // A4: data only while a handoff is being served, one frame each.
        if (m_tvalid) `ASSERT("A4a", state == S_RUN && hs_req && !hs_ack);
        `ASSERT("A4b", f_frames <= 2'd1);
        if (state == S_DONE) `ASSERT("A4c", hs_ack && !m_tvalid);
        // A8: never read past the committed length.
        if (ram_en) `ASSERT("A8", next_addr < nbeats);
        // A11: no gap inside a frame.
        if (f_in_frame) `ASSERT("A11", m_tvalid);
        // Helper invariants for induction.
        if (state == S_RUN) `ASSERT("I_run", hs_req && !hs_ack && nbeats >= 8 && nbeats <= DEPTH);
        if (state == S_IDLE) `ASSERT("I_idle", !m_tvalid && !f_in_frame && !hs_ack);
        if (state == S_RUN && dout_valid) `ASSERT("I_dout", dout_idx + 1 == next_addr && dout_idx < nbeats);
        if (state == S_RUN && m_tvalid) `ASSERT("I_beats", f_beats + (dout_valid ? 1 : 0) + 1 == next_addr);
        if (state == S_RUN && !m_tvalid) `ASSERT("I_start", f_beats == 0 && !f_in_frame
                                                    && next_addr == (dout_valid ? 1 : 0));
        if (state == S_RUN && m_tvalid) `ASSERT("I_last", m_tlast == (f_beats == nbeats - 1));
        `ASSERT("I_state", state != 2'd3);
        if (state == S_RUN) `ASSERT("I_frames_run", f_frames == 2'd0);
        if (state == S_RUN && m_tvalid && !m_tlast) `ASSERT("I_ahead", dout_valid);
        if (state == S_RUN && m_tvalid && m_tlast) `ASSERT("I_end", !dout_valid && next_addr == nbeats);
        if (state != S_RUN) `ASSERT("I_quiet", !m_tvalid);
        if (!f_in_frame) `ASSERT("I_nobeats", f_beats == 0);
        if (f_in_frame) `ASSERT("I_inframe", state == S_RUN && f_beats < nbeats);
        if (state == S_RUN && kind_arp) `ASSERT("I_arp", nbeats == 8 && last_keep == 8'h0F);
        if (state == S_RUN) `ASSERT("I_keep", f_keep_ok(last_keep));
        if (m_tvalid && m_tlast) `ASSERT("I_keep_last", m_tkeep == last_keep);
        if (state == S_DONE) `ASSERT("I_frames_done", f_frames == 2'd1 && !f_in_frame);

`ifdef FORMAL_SELFTEST_F4
        // Must fail: replies do complete.
        `ASSERT("F4_selftest", !(m_tvalid && m_tready && m_tlast));
`endif
        `COVER("C_arp_sent", m_tvalid && m_tready && m_tlast && kind_arp);
        `COVER("C_icmp_sent", m_tvalid && m_tready && m_tlast && !kind_arp);
        `COVER("C_stall_mid", f_in_frame && m_tvalid && !m_tready);
        end
    end

    always @(posedge clk) begin
        if (f_past && !f_past_rst && !rst) begin
            // A1: held until accepted.
            if (f_past_valid && !f_past_ready) begin
                `ASSERT("A1v", m_tvalid);
                `ASSERT("A1d", m_tdata == f_past_data && m_tkeep == f_past_keep
                               && m_tlast == f_past_last);
            end
        end
        // A9: after reset no output until a new handoff.
        if (f_past && f_past_rst) `ASSERT("A9", !m_tvalid && !hs_ack);
    end
`endif
endmodule

`default_nettype wire

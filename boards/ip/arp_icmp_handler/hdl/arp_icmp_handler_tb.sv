///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_tb.sv
//
//  Self-checking testbench for arp_icmp_handler (full handler)
//  Sends accepted and rejected ARP and ICMP echo requests on the RX stream
//  with random idle beats and random TX back-pressure, on RX and TX clocks
//  set apart by RX_PPM and TX_PPM. Covers register reset values, payload
//  sizes up to the reply RAM, busy drops, long tready stalls, CTRL enables,
//  an IP_ADDR change, RX and TX resets, and the reply counters. MODE 0
//  prints ARP_ICMP_HANDLER_PASS; the checker self-tests print
//  ARP_ICMP_HANDLER_TB_SELFTEST_PASS (MODE 1) or
//  ARP_ICMP_HANDLER_TB_INJECT_DETECTED (MODE 2-4).
//  Run by sim_arp_icmp_handler.bash.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// Testbench for arp_icmp_handler.
//
// Requests are built here from the RFCs (Ethernet, ARP, IPv4, ICMP) and the
// expected replies are built from scratch from the request's fields, with
// this file's own RFC 1071 checksum, not by patching the request the way
// the DUT does. The monitor compares every reply byte for byte, including
// the last word's tkeep, and fails on any missing, extra or reordered
// reply. ARP requests that the DUT sends on its own (the resolver, at
// reset and when the addresses change) are checked byte for byte against a
// request built here and counted separately; the resolver's behaviour is
// tested in arp_icmp_handler_arp_tb.sv.
//
// MODE: 0 normal
//       1 checker self-test with a stub: the monitor never sees a reply;
//         every positive case must fail and every negative case pass
//       2 injected fault: one reply byte flipped     (must be detected)
//       3 injected fault: one reply dropped          (must be detected)
//       4 injected fault: one reply seen twice       (must be detected)
module arp_icmp_handler_tb #(
    parameter integer SEED = 1,
    parameter integer MODE = 0,
    parameter integer RX_PPM = 100,       // RX clock offset from 156.25 MHz
    parameter integer TX_PPM = -100,      // TX clock offset
    parameter integer RX_GAP_PCT = 10,    // chance of an idle beat in a frame
    parameter integer TX_READY_PCT = 70   // chance tready is high per cycle
);
    // Addresses: ours and the resolver destination (the DUT defaults), and
    // the requesting host (same IP as the destination); reply RAM size
    localparam [47:0] OUR_MAC = 48'h024D_4550_0001;
    localparam [31:0] OUR_IP  = 32'hC0A8_0463;
    localparam [31:0] DST_IP  = 32'hC0A8_0401;
    localparam [47:0] HOST_MAC = 48'h0C42_A1B2_C3D4;
    localparam [31:0] HOST_IP  = 32'hC0A8_0401;
    localparam [47:0] BCAST = 48'hFFFF_FFFF_FFFF;
    localparam integer RAM_BYTES = 2048;

    // ------------------------------------------------------------------
    // Clocks and resets
    // ------------------------------------------------------------------
    // 100 MHz AXI clock; RX and TX clocks at 156.25 MHz offset by RX_PPM
    // and TX_PPM, started at different phases
    real rx_half = 3.2 * (1.0 - RX_PPM * 1.0e-6);
    real tx_half = 3.2 * (1.0 - TX_PPM * 1.0e-6);
    reg axi_clk = 1'b0, rx_clk = 1'b0, tx_clk = 1'b0;
    always #5 axi_clk = ~axi_clk;
    initial begin #1.3; forever #(rx_half) rx_clk = ~rx_clk; end
    initial begin #2.1; forever #(tx_half) tx_clk = ~tx_clk; end

    // Resets, active until the main sequence releases them
    reg axi_resetn = 1'b0;
    reg rx_reset = 1'b1;
    reg tx_resetn = 1'b0;

    // ------------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------------
    // AXI4-Lite register bus
    reg  [5:0]  awaddr = 0, araddr = 0;
    reg         awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg  [31:0] wdata = 0;
    reg  [3:0]  wstrb = 4'hF;
    wire        awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;

    // RX stream from the MAC (tuser marks a bad FCS on the last beat)
    reg         rx_tvalid = 1'b0, rx_tlast = 1'b0, rx_tuser = 1'b0;
    reg  [63:0] rx_tdata = 64'd0;
    reg  [7:0]  rx_tkeep = 8'd0;

    // TX stream and the stream address outputs
    wire        tx_tvalid, tx_tlast;
    reg         tx_tready = 1'b0;
    wire [63:0] tx_tdata;
    wire [7:0]  tx_tkeep;
    wire [47:0] o_src_mac, o_dst_mac;
    wire [31:0] o_src_ip, o_dst_ip;
    wire        o_dst_valid;

    // Device under test with default parameters (full-length resolver timers)
    arp_icmp_handler dut (
        .s00_axi_aclk(axi_clk), .s00_axi_aresetn(axi_resetn),
        .s00_axi_awaddr(awaddr), .s00_axi_awprot(3'd0), .s00_axi_awvalid(awvalid),
        .s00_axi_awready(awready), .s00_axi_wdata(wdata), .s00_axi_wstrb(wstrb),
        .s00_axi_wvalid(wvalid), .s00_axi_wready(wready), .s00_axi_bresp(bresp),
        .s00_axi_bvalid(bvalid), .s00_axi_bready(bready), .s00_axi_araddr(araddr),
        .s00_axi_arprot(3'd0), .s00_axi_arvalid(arvalid), .s00_axi_arready(arready),
        .s00_axi_rdata(rdata), .s00_axi_rresp(rresp), .s00_axi_rvalid(rvalid),
        .s00_axi_rready(rready),
        .rx_aclk(rx_clk), .rx_reset(rx_reset),
        .s_axis_rx_tvalid(rx_tvalid), .s_axis_rx_tdata(rx_tdata),
        .s_axis_rx_tkeep(rx_tkeep), .s_axis_rx_tlast(rx_tlast),
        .s_axis_rx_tuser(rx_tuser),
        .tx_aclk(tx_clk), .tx_aresetn(tx_resetn),
        .m_axis_tx_tvalid(tx_tvalid), .m_axis_tx_tready(tx_tready),
        .m_axis_tx_tdata(tx_tdata), .m_axis_tx_tkeep(tx_tkeep),
        .m_axis_tx_tlast(tx_tlast),
        .src_mac(o_src_mac), .src_ip(o_src_ip), .dst_ip(o_dst_ip),
        .dst_mac(o_dst_mac), .dst_valid(o_dst_valid)
    );

    // ------------------------------------------------------------------
    // Errors and case bookkeeping
    // ------------------------------------------------------------------
    integer errors = 0;
    integer detected = 0;
    integer case_errors_at_start = 0;
    integer n_pos = 0, n_pos_failed = 0, n_neg = 0, n_neg_failed = 0;
    reg [8*48-1:0] case_name;

    // Count an error: MODE 0 prints the first 30, other modes count it as
    // a detection
    task automatic err(input [8*96-1:0] msg);
        begin
            errors = errors + 1;
            if (MODE == 0 && errors <= 30)
                $display("FAIL: %0s [case %0s] at %0t", msg, case_name, $time);
            else if (MODE != 0)
                detected = detected + 1;
        end
    endtask

    // ------------------------------------------------------------------
    // Frame building (RFC 826, 791, 792, 1071)
    // ------------------------------------------------------------------
    reg [7:0] fb [0:4095];         // frame under construction
    integer   fb_len;

    // Big-endian writes into fb at a byte offset
    task automatic put8(input integer off, input [7:0] v);
        fb[off] = v;
    endtask
    task automatic put16(input integer off, input [15:0] v);
        begin fb[off] = v[15:8]; fb[off+1] = v[7:0]; end
    endtask
    task automatic put32(input integer off, input [31:0] v);
        begin put16(off, v[31:16]); put16(off + 2, v[15:0]); end
    endtask
    task automatic put48(input integer off, input [47:0] v);
        begin put16(off, v[47:32]); put32(off + 2, v[31:0]); end
    endtask

    // RFC 1071 checksum of fb[off .. off+len-1], computed byte pair by byte
    // pair with the end-around carry folded at the end.
    function automatic [15:0] csum(input integer off, input integer len);
        integer i;
        reg [31:0] s;
        begin
            s = 0;
            for (i = 0; i < len; i = i + 2)
                s = s + {fb[off + i], (i + 1 < len) ? fb[off + i + 1] : 8'h00};
            while (s[31:16] != 0)
                s = s[15:0] + s[31:16];
            csum = ~s[15:0];
        end
    endfunction

    // Ethernet header: destination, source, EtherType
    task automatic eth(input [47:0] dst, input [47:0] src, input [15:0] etype);
        begin put48(0, dst); put48(6, src); put16(12, etype); end
    endtask

    // ARP body (RFC 826) after the Ethernet header; 42-byte frame
    task automatic arp(input [15:0] op, input [47:0] sha, input [31:0] spa,
                       input [47:0] tha, input [31:0] tpa);
        begin
            put16(14, 16'h0001); put16(16, 16'h0800); put8(18, 6); put8(19, 4);
            put16(20, op); put48(22, sha); put32(28, spa); put48(32, tha);
            put32(38, tpa);
            fb_len = 42;
        end
    endtask

    // IPv4 header at 14 (ihl 5 or 6), then an ICMP echo message.
    // The payload is derived from pseed (all zero if pseed < 0);
    // bad_ip_csum flips one bit of the IP header checksum
    task automatic ipv4_icmp(input [7:0] tos, input [15:0] ident,
                             input [15:0] flags_frag, input [7:0] ttl,
                             input [7:0] proto, input [31:0] src, input [31:0] dst,
                             input integer ihl, input [7:0] icmp_type,
                             input [7:0] icmp_code, input [15:0] id,
                             input [15:0] seq, input integer plen,
                             input integer pseed, input bad_ip_csum);
        integer h, i, icmp_off, total;
        begin
            h = 4 * ihl;
            icmp_off = 14 + h;
            total = h + 8 + plen;
            put8(14, {4'd4, ihl[3:0]}); put8(15, tos); put16(16, total[15:0]);
            put16(18, ident); put16(20, flags_frag); put8(22, ttl); put8(23, proto);
            put16(24, 16'h0000); put32(26, src); put32(30, dst);
            for (i = 34; i < 14 + h; i = i + 1) fb[i] = 8'h00;   // options
            put16(24, csum(14, h) ^ (bad_ip_csum ? 16'h0100 : 16'h0000));
            put8(icmp_off, icmp_type); put8(icmp_off + 1, icmp_code);
            put16(icmp_off + 2, 16'h0000); put16(icmp_off + 4, id);
            put16(icmp_off + 6, seq);
            for (i = 0; i < plen; i = i + 1)
                fb[icmp_off + 8 + i] = (pseed < 0) ? 8'h00 : ((pseed * 31 + i * 7 + (i >> 8)) & 8'hFF);
            put16(icmp_off + 2, csum(icmp_off, 8 + plen));
            fb_len = 14 + total;
        end
    endtask

    // Pad to the 60-byte Ethernet minimum (the sender's padding).
    task automatic pad60(input [7:0] pad_byte);
        begin
            while (fb_len < 60) begin
                fb[fb_len] = pad_byte;
                fb_len = fb_len + 1;
            end
        end
    endtask

    // Request and expected-reply storage.
    reg [7:0] req [0:4095];
    integer   req_len;
    // Copy fb to req, the frame the RX driver sends
    task automatic fb_to_req;
        integer i;
        begin
            for (i = 0; i < fb_len; i = i + 1) req[i] = fb[i];
            req_len = fb_len;
        end
    endtask

    // Expected-reply FIFO (NEXP slots of 2048 bytes) and the reply and drop
    // counts the DUT counters must match
    localparam integer NEXP = 8;
    reg [7:0] exp_mem [0:NEXP*2048-1];
    integer   exp_len [0:NEXP-1];
    integer   exp_wr = 0, exp_rd = 0, exp_n = 0;
    integer   want_arp = 0, want_icmp = 0, want_drop = 0;
    // Push fb onto the expected-reply FIFO
    task automatic fb_to_expected;
        integer i;
        begin
            for (i = 0; i < fb_len; i = i + 1) exp_mem[exp_wr * 2048 + i] = fb[i];
            exp_len[exp_wr] = fb_len;
            exp_wr = (exp_wr + 1) % NEXP;
            exp_n = exp_n + 1;
        end
    endtask

    // Expected ARP reply, from the request fields.
    task automatic expect_arp_reply(input [47:0] req_sha, input [31:0] req_spa,
                                    input [47:0] my_mac, input [31:0] my_ip);
        integer i;
        begin
            for (i = 0; i < 60; i = i + 1) fb[i] = 8'h00;
            eth(req_sha, my_mac, 16'h0806);
            arp(16'h0002, my_mac, my_ip, req_sha, req_spa);
            fb_len = 42;
            pad60(8'h00);
            fb_to_expected();
            want_arp = want_arp + 1;
        end
    endtask

    // Expected echo reply: same IP fields, addresses swapped, type 0, a
    // freshly computed ICMP checksum; bytes after the IP datagram (the
    // sender's padding) are copied from the request.
    task automatic expect_echo_reply(input [7:0] tos, input [15:0] ident,
                                     input [15:0] flags_frag, input [7:0] ttl,
                                     input [31:0] req_src_ip, input [47:0] req_src_mac,
                                     input [15:0] id, input [15:0] seq,
                                     input integer plen, input integer pseed,
                                     input [47:0] my_mac, input [31:0] my_ip);
        integer i, end_ip;
        begin
            eth(req_src_mac, my_mac, 16'h0800);
            ipv4_icmp(tos, ident, flags_frag, ttl, 8'd1, my_ip, req_src_ip, 5,
                      8'd0, 8'd0, id, seq, plen, pseed, 1'b0);
            end_ip = fb_len;
            for (i = end_ip; i < req_len; i = i + 1) fb[i] = req[i];
            fb_len = req_len;
            fb_to_expected();
            want_icmp = want_icmp + 1;
        end
    endtask

    // ------------------------------------------------------------------
    // RX driver (MAC RX stream: no back-pressure)
    // ------------------------------------------------------------------
    // Send req as one frame: random idle beats (gap_pct) after the first,
    // 0xEE in unused lanes, tuser on the last beat if bad_fcs
    task automatic send_req(input bad_fcs, input integer gap_pct);
        integer b, l, nbeats;
        begin
            nbeats = (req_len + 7) / 8;
            for (b = 0; b < nbeats; b = b + 1) begin
                while (gap_pct > 0 && b > 0 && ($urandom % 100) < gap_pct) begin
                    @(posedge rx_clk);
                    rx_tvalid <= 1'b0;
                end
                @(posedge rx_clk);
                rx_tvalid <= 1'b1;
                for (l = 0; l < 8; l = l + 1)
                    rx_tdata[8*l +: 8] <= (b * 8 + l < req_len) ? req[b * 8 + l] : 8'hEE;
                rx_tkeep <= (b == nbeats - 1) ? ((8'hFF >> (8 - (req_len - b * 8))) | 8'h00)
                                              : 8'hFF;
                rx_tlast <= (b == nbeats - 1);
                rx_tuser <= (b == nbeats - 1) && bad_fcs;
            end
            @(posedge rx_clk);
            rx_tvalid <= 1'b0;
            rx_tlast <= 1'b0;
            rx_tuser <= 1'b0;
            repeat (2) @(posedge rx_clk);    // inter-frame gap
        end
    endtask

    // ------------------------------------------------------------------
    // TX side: tready and the monitor
    // ------------------------------------------------------------------
    // tready: high with TX_READY_PCT chance per cycle, low during tx_stall
    integer tx_stall = 0;           // force tready low for this many cycles
    always @(posedge tx_clk) begin
        if (tx_stall > 0) begin
            tx_stall <= tx_stall - 1;
            tx_tready <= 1'b0;
        end else begin
            tx_tready <= ($urandom % 100) < TX_READY_PCT;
        end
    end

    // Monitor state: received bytes, replies seen, resolver requests seen,
    // and the addresses currently configured
    reg [7:0] got [0:4095];
    integer   got_len = 0;
    integer   frames_seen = 0;
    integer   l2;
    reg       dup_pending = 1'b0;
    integer   req_seen = 0;           // ARP requests sent by the DUT
    reg [47:0] cur_mac;
    reg [31:0] cur_ip;

    // A frame from the DUT that is an ARP request (opcode 1) is the
    // resolver's: it must be exactly the request for the current addresses.
    function automatic is_request;
        is_request = got_len == 60 && got[12] == 8'h08 && got[13] == 8'h06
                     && got[20] == 8'h00 && got[21] == 8'h01;
    endfunction
    // Built in its own buffer: fb belongs to the stimulus thread.
    reg [7:0] rq [0:59];
    // Compare got with the resolver request for cur_mac, cur_ip and DST_IP
    task automatic check_request;
        integer i;
        begin
            for (i = 0; i < 60; i = i + 1) rq[i] = 8'h00;
            for (i = 0; i < 6; i = i + 1) begin
                rq[i] = 8'hFF;                              // broadcast
                rq[6 + i] = cur_mac[47 - 8*i -: 8];
                rq[22 + i] = cur_mac[47 - 8*i -: 8];        // sender MAC
            end
            rq[12] = 8'h08; rq[13] = 8'h06;
            rq[14] = 8'h00; rq[15] = 8'h01; rq[16] = 8'h08; rq[17] = 8'h00;
            rq[18] = 8'd6;  rq[19] = 8'd4;  rq[20] = 8'h00; rq[21] = 8'h01;
            for (i = 0; i < 4; i = i + 1) begin
                rq[28 + i] = cur_ip[31 - 8*i -: 8];         // sender IP
                rq[38 + i] = DST_IP[31 - 8*i -: 8];         // target IP
            end
            for (i = 0; i < 60; i = i + 1)
                if (got[i] !== rq[i]) begin
                    err("resolver request byte differs");
                    i = 60;
                end
            req_seen = req_seen + 1;
        end
    endtask

    // Compare got with the oldest expected reply, length and bytes, and pop
    // it; with nothing expected, the reply is unexpected
    task automatic compare_frame;
        integer i, idx;
        begin
            if (exp_n == 0) begin
                err("unexpected reply");
            end else begin
                idx = exp_rd * 2048;
                if (got_len != exp_len[exp_rd]) begin
                    err("reply length differs");
                end else begin
                    for (i = 0; i < got_len; i = i + 1)
                        if (got[i] !== exp_mem[idx + i]) begin
                            err("reply byte differs");
                            i = got_len;
                        end
                end
                exp_rd = (exp_rd + 1) % NEXP;
                exp_n = exp_n - 1;
            end
        end
    endtask

    // Monitor: collect accepted bytes by tkeep; at tlast check a resolver
    // request or compare a reply. MODE 1 captures nothing; MODE 2-4 flip a
    // byte of, drop, or compare twice the third reply
    always @(posedge tx_clk) begin
        if (!tx_resetn) begin
            got_len = 0;                  // a reply cut by reset is discarded
        end else if (MODE != 1 && tx_tvalid && tx_tready) begin
            for (l2 = 0; l2 < 8; l2 = l2 + 1)
                if (tx_tkeep[l2]) begin
                    got[got_len] = tx_tdata[8*l2 +: 8];
                    got_len = got_len + 1;
                end else if (!tx_tlast) begin
                    err("tkeep gap before tlast");
                end
            if (tx_tlast && is_request()) begin
                check_request();
                got_len = 0;
            end else if (tx_tlast) begin
                frames_seen = frames_seen + 1;
                if (MODE == 2 && frames_seen == 3) got[20] = got[20] ^ 8'h10;
                if (MODE == 3 && frames_seen == 3) begin
                    // dropped between DUT and monitor
                end else begin
                    compare_frame();
                    if (MODE == 4 && frames_seen == 3) compare_frame();
                end
                got_len = 0;
            end
        end
    end

    // ------------------------------------------------------------------
    // AXI4-Lite master
    // ------------------------------------------------------------------
    // Write one register: address and data together, then the response
    task automatic axi_write(input [5:0] a, input [31:0] d);
        begin
            @(posedge axi_clk);
            awaddr <= a; wdata <= d; wstrb <= 4'hF;
            awvalid <= 1'b1; wvalid <= 1'b1; bready <= 1'b1;
            @(posedge axi_clk);
            while (!(awready && wready)) @(posedge axi_clk);
            awvalid <= 1'b0; wvalid <= 1'b0;
            while (!bvalid) @(posedge axi_clk);
            @(posedge axi_clk);
            bready <= 1'b0;
        end
    endtask

    // Read one register
    task automatic axi_read(input [5:0] a, output [31:0] d);
        begin
            @(posedge axi_clk);
            araddr <= a; arvalid <= 1'b1; rready <= 1'b1;
            @(posedge axi_clk);
            while (!arready) @(posedge axi_clk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge axi_clk);
            d = rdata;
            @(posedge axi_clk);
            rready <= 1'b0;
        end
    endtask

    // ------------------------------------------------------------------
    // Cases
    // ------------------------------------------------------------------
    // Name a case and note the error count at its start
    task automatic begin_case(input [8*48-1:0] name);
        begin
            case_name = name;
            case_errors_at_start = errors;
        end
    endtask

    // Wait until every expected reply has arrived (or time out), then
    // a little longer so that an unexpected reply would be seen.
    task automatic settle;
        integer t;
        begin
            t = 0;
            while (exp_n > 0 && t < 14000) begin
                @(posedge tx_clk);
                t = t + 1;
            end
            repeat (600) @(posedge tx_clk);
            if (exp_n > 0) begin
                err("missing reply");
                exp_rd = exp_wr;
                exp_n = 0;
            end
        end
    endtask

    // Settle, then record the case as failed or passed; positive cases
    // expect at least one reply. MODE 1 prints every case
    task automatic end_case(input positive);
        reg failed;
        begin
            settle();
            failed = errors != case_errors_at_start;
            if (positive) begin
                n_pos = n_pos + 1;
                if (failed) n_pos_failed = n_pos_failed + 1;
            end else begin
                n_neg = n_neg + 1;
                if (failed) n_neg_failed = n_neg_failed + 1;
            end
            if (MODE == 1)
                $display("TB_CASE %0s %0s %0s", case_name,
                         positive ? "positive" : "negative", failed ? "failed" : "passed");
        end
    endtask

    // ARP request from the host.
    task automatic arp_req(input [47:0] dst_mac, input [15:0] op,
                           input [31:0] target_ip, input [7:0] pad_byte);
        begin
            eth(dst_mac, HOST_MAC, 16'h0806);
            arp(op, HOST_MAC, HOST_IP, 48'h0, target_ip);
            pad60(pad_byte);
            fb_to_req();
        end
    endtask

    // Echo request from the host; the expected reply is queued if answer.
    task automatic ping(input [47:0] dst_mac, input [31:0] dst_ip,
                        input integer plen, input integer pseed,
                        input [15:0] seq, input answer);
        begin
            eth(dst_mac, HOST_MAC, 16'h0800);
            ipv4_icmp(8'h00, 16'h1234 + seq, 16'h4000, 8'd64, 8'd1, HOST_IP, dst_ip,
                      5, 8'd8, 8'd0, 16'h4D45, seq, plen, pseed, 1'b0);
            pad60(8'h00);
            fb_to_req();
            if (answer)
                expect_echo_reply(8'h00, 16'h1234 + seq, 16'h4000, 8'd64, HOST_IP,
                                  HOST_MAC, 16'h4D45, seq, plen, pseed, cur_mac, cur_ip);
        end
    endtask

    // Main-sequence loop variables, register reads and ping sizes
    integer i, k, plen;
    reg [31:0] rd;
    integer cnt_arp_rd, cnt_icmp_rd, cnt_drop_rd;
    integer arp_before, icmp_before, drop_before;
    integer sizes [0:9];

    // Main test sequence
    initial begin
        // Seed the random generator, set the configured addresses, and
        // release all resets
        i = $urandom(SEED);
        cur_mac = OUR_MAC;
        cur_ip = OUR_IP;
        case_name = "reset";
        repeat (20) @(posedge axi_clk);
        axi_resetn <= 1'b1;
        rx_reset <= 1'b0;
        tx_resetn <= 1'b1;
        repeat (200) @(posedge axi_clk);

        // --- registers: reset values -----------------------------------
        begin_case("register reset values");
        axi_read(5'h00, rd); if (rd !== 32'h3) err("CTRL reset value");
        axi_read(5'h04, rd); if (rd !== 32'h45500001) err("MAC_LSB reset value");
        axi_read(5'h08, rd); if (rd !== 32'h0000024D) err("MAC_MSB reset value");
        axi_read(5'h0C, rd); if (rd !== 32'hC0A80463) err("IP_ADDR reset value");
        axi_read(5'h10, rd); if (rd !== 32'h0) err("ARP_REPLIES reset value");
        axi_read(5'h14, rd); if (rd !== 32'h0) err("ICMP_REPLIES reset value");
        axi_read(5'h18, rd); if (rd !== 32'h0) err("DROPPED reset value");
        axi_read(6'h1C, rd); if (rd !== DST_IP) err("DST_IP reset value");
        axi_read(6'h20, rd); if (rd !== 32'h0) err("DST_MAC_LSB reset value");
        axi_read(6'h24, rd); if (rd !== 32'h0) err("DST_MAC_MSB reset value");
        axi_read(6'h28, rd); if (rd[1:0] !== 2'b00) err("ARP_STATUS reset value");
        axi_read(6'h30, rd); if (rd !== 32'h0) err("ARP_RESOLVES reset value");
        axi_read(6'h34, rd); if (rd !== 32'h0) err("unused offset reads 0");
        if (o_src_mac !== OUR_MAC || o_src_ip !== OUR_IP || o_dst_ip !== DST_IP
            || o_dst_valid !== 1'b0) err("stream address ports at reset");
        end_case(1'b0);

        // --- ARP -------------------------------------------------------
        // Answered: broadcast and unicast to our MAC. Ignored: another
        // target IP, opcode 2, another MAC, bad FCS, a 42-byte frame
        begin_case("arp request broadcast");
        arp_req(BCAST, 16'h0001, cur_ip, 8'h00);
        expect_arp_reply(HOST_MAC, HOST_IP, cur_mac, cur_ip);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        begin_case("arp request unicast to our mac");
        arp_req(cur_mac, 16'h0001, cur_ip, 8'h5A);
        expect_arp_reply(HOST_MAC, HOST_IP, cur_mac, cur_ip);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        begin_case("arp request for another ip");
        arp_req(BCAST, 16'h0001, 32'hC0A80464, 8'h00);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("arp reply (not a request)");
        arp_req(BCAST, 16'h0002, cur_ip, 8'h00);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("arp request to another unicast mac");
        arp_req(48'h0011_2233_4455, 16'h0001, cur_ip, 8'h00);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("arp request with bad fcs");
        arp_req(BCAST, 16'h0001, cur_ip, 8'h00);
        send_req(1'b1, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("arp request shorter than 60 bytes");
        eth(BCAST, HOST_MAC, 16'h0806);
        arp(16'h0001, HOST_MAC, HOST_IP, 48'h0, cur_ip);
        fb_to_req();
        send_req(1'b0, 0);
        end_case(1'b0);

        // --- ICMP echo -------------------------------------------------
        // Payloads of 0, 1, 7, 56 and 1472 bytes
        sizes[0] = 0; sizes[1] = 1; sizes[2] = 7; sizes[3] = 56; sizes[4] = 1472;
        for (k = 0; k < 5; k = k + 1) begin
            begin_case("ping sizes 0 1 7 56 1472");
            ping(cur_mac, cur_ip, sizes[k], k + 3, 16'd10 + k, 1'b1);
            send_req(1'b0, RX_GAP_PCT);
            end_case(1'b1);
        end
        // Every last-word length: frames of 60 to 67 bytes.
        for (k = 18; k < 26; k = k + 1) begin
            begin_case("ping every last tkeep");
            ping(cur_mac, cur_ip, k, k, 16'd30 + k, 1'b1);
            send_req(1'b0, RX_GAP_PCT);
            end_case(1'b1);
        end
        begin_case("ping largest that fits the ram");
        ping(cur_mac, cur_ip, RAM_BYTES - 42, 9, 16'd60, 1'b1);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        // One byte more than the RAM holds: dropped and counted
        begin_case("ping longer than the ram");
        ping(cur_mac, cur_ip, RAM_BYTES - 41, 9, 16'd61, 1'b0);
        want_drop = want_drop + 1;
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        // Frames that must not be answered
        begin_case("ping to another ip");
        ping(cur_mac, 32'hC0A80464, 56, 1, 16'd70, 1'b0);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping to the broadcast ip");
        ping(BCAST, 32'hC0A804FF, 56, 1, 16'd71, 1'b0);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping to our ip via broadcast mac");
        ping(BCAST, cur_ip, 56, 1, 16'd72, 1'b0);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping with bad ip checksum");
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h1, 16'h4000, 8'd64, 8'd1, HOST_IP, cur_ip, 5, 8'd8, 8'd0,
                  16'h1, 16'h1, 56, 1, 1'b1);
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping with ip options (ihl 6)");
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h2, 16'h4000, 8'd64, 8'd1, HOST_IP, cur_ip, 6, 8'd8, 8'd0,
                  16'h1, 16'h2, 56, 1, 1'b0);
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping fragment (mf set)");
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h3, 16'h2000, 8'd64, 8'd1, HOST_IP, cur_ip, 5, 8'd8, 8'd0,
                  16'h1, 16'h3, 56, 1, 1'b0);
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping fragment (offset non-zero)");
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h4, 16'h0010, 8'd64, 8'd1, HOST_IP, cur_ip, 5, 8'd8, 8'd0,
                  16'h1, 16'h4, 56, 1, 1'b0);
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("udp to our ip (protocol 17)");
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h5, 16'h4000, 8'd64, 8'd17, HOST_IP, cur_ip, 5, 8'd8, 8'd0,
                  16'h1, 16'h5, 56, 1, 1'b0);
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("icmp echo reply (type 0)");
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h6, 16'h4000, 8'd64, 8'd1, HOST_IP, cur_ip, 5, 8'd0, 8'd0,
                  16'h1, 16'h6, 56, 1, 1'b0);
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ipv6 ethertype");
        eth(cur_mac, HOST_MAC, 16'h86DD);
        fb_len = 14;
        for (k = 14; k < 80; k = k + 1) fb[k] = k;
        fb_len = 80;
        fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping with bad fcs");
        ping(cur_mac, cur_ip, 56, 2, 16'd80, 1'b0);
        send_req(1'b1, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping with ip total length beyond the frame");
        ping(cur_mac, cur_ip, 56, 2, 16'd81, 1'b0);
        req[16] = 8'h01; req[17] = 8'h00;     // 256 > frame
        // keep the IP header checksum valid for the changed length
        for (k = 0; k < req_len; k = k + 1) fb[k] = req[k];
        put16(24, 16'h0000); put16(24, csum(14, 20));
        fb_to_req();
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        begin_case("ping with all-zero id, sequence and payload");
        // Documented exception (inet_csum_update): the reply carries
        // checksum 0x0000 where a full recomputation gives 0xFFFF.
        eth(cur_mac, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h7, 16'h4000, 8'd64, 8'd1, HOST_IP, cur_ip, 5, 8'd8, 8'd0,
                  16'h0, 16'h0, 18, -1, 1'b0);
        fb_to_req();
        expect_echo_reply(8'h00, 16'h7, 16'h4000, 8'd64, HOST_IP, HOST_MAC,
                          16'h0, 16'h0, 18, -1, cur_mac, cur_ip);
        // the model's full recomputation gives 0xFFFF; the DUT sends 0x0000
        exp_mem[((exp_wr + NEXP - 1) % NEXP) * 2048 + 36] = 8'h00;
        exp_mem[((exp_wr + NEXP - 1) % NEXP) * 2048 + 37] = 8'h00;
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        // --- back-to-back and busy -------------------------------------
        begin_case("back-to-back pings: second dropped while busy");
        tx_stall = 3000;               // keep the first reply pending
        ping(cur_mac, cur_ip, 56, 4, 16'd90, 1'b1);
        send_req(1'b0, 0);
        ping(cur_mac, cur_ip, 56, 5, 16'd91, 1'b0);
        want_drop = want_drop + 1;
        send_req(1'b0, 0);
        end_case(1'b1);
        begin_case("ping after the busy period is answered");
        ping(cur_mac, cur_ip, 56, 6, 16'd92, 1'b1);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        begin_case("reply held through a 10000-cycle tready stall");
        tx_stall = 10000;
        ping(cur_mac, cur_ip, 1472, 7, 16'd93, 1'b1);
        send_req(1'b0, 0);
        end_case(1'b1);

        // The ping arrives while the ARP reply is pending: dropped
        begin_case("arp and ping back to back, arp answered first");
        tx_stall = 2000;
        arp_req(BCAST, 16'h0001, cur_ip, 8'h00);
        expect_arp_reply(HOST_MAC, HOST_IP, cur_mac, cur_ip);
        send_req(1'b0, 0);
        ping(cur_mac, cur_ip, 56, 8, 16'd94, 1'b0);
        want_drop = want_drop + 1;
        send_req(1'b0, 0);
        end_case(1'b1);

        // --- counters --------------------------------------------------
        // RX counters against the testbench's counts; ARP_REQUESTS against
        // the resolver requests seen
        begin_case("counters match the testbench");
        repeat (200) @(posedge axi_clk);
        axi_read(5'h10, rd); cnt_arp_rd = rd;
        axi_read(5'h14, rd); cnt_icmp_rd = rd;
        axi_read(5'h18, rd); cnt_drop_rd = rd;
        if (MODE == 0) begin
            if (cnt_arp_rd != want_arp) err("ARP_REPLIES differs from testbench count");
            if (cnt_icmp_rd != want_icmp) err("ICMP_REPLIES differs from testbench count");
            if (cnt_drop_rd != want_drop) err("DROPPED differs from testbench count");
        end
        axi_read(6'h2C, rd);
        if (MODE == 0 && (rd != req_seen || req_seen != 1))
            err("ARP_REQUESTS differs from the requests seen (one at reset)");
        $display("TB_COUNTERS arp=%0d/%0d icmp=%0d/%0d drop=%0d/%0d requests=%0d/%0d",
                 cnt_arp_rd, want_arp, cnt_icmp_rd, want_icmp, cnt_drop_rd, want_drop,
                 rd, req_seen);
        end_case(1'b0);

        // --- configuration changes -------------------------------------
        // IP_ADDR write: answered for the new IP; MAC writes are ignored
        begin_case("new ip used from the next frame; mac is read-only");
        cur_ip = 32'hC0A80A0B;
        axi_write(5'h0C, 32'hC0A80A0B);
        axi_write(5'h04, 32'h00000102);   // ignored: the MAC is fixed
        axi_write(5'h08, 32'h00000200);
        repeat (100) @(posedge axi_clk);
        axi_read(5'h0C, rd); if (rd !== 32'hC0A80A0B) err("IP_ADDR read back");
        axi_read(5'h04, rd); if (rd !== 32'h45500001) err("MAC_LSB changed by a write");
        axi_read(5'h08, rd); if (rd !== 32'h0000024D) err("MAC_MSB changed by a write");
        if (o_src_ip !== 32'hC0A80A0B) err("src_ip port does not follow IP_ADDR");
        arp_req(BCAST, 16'h0001, cur_ip, 8'h00);
        expect_arp_reply(HOST_MAC, HOST_IP, cur_mac, cur_ip);
        send_req(1'b0, RX_GAP_PCT);
        settle();                      // a request while busy is dropped
        ping(cur_mac, cur_ip, 56, 9, 16'd100, 1'b1);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        begin_case("old ip and another mac not answered");
        arp_req(BCAST, 16'h0001, OUR_IP, 8'h00);
        send_req(1'b0, RX_GAP_PCT);
        eth(48'h0200_0000_0102, HOST_MAC, 16'h0800);
        ipv4_icmp(8'h00, 16'h9, 16'h4000, 8'd64, 8'd1, HOST_IP, cur_ip, 5, 8'd8, 8'd0,
                  16'h1, 16'h9, 56, 1, 1'b0);
        pad60(8'h00); fb_to_req(); send_req(1'b0, RX_GAP_PCT);
        end_case(1'b0);

        // CTRL = 2 answers ICMP only, CTRL = 1 ARP only; then both again
        begin_case("ctrl disables arp only");
        axi_write(5'h00, 32'h2);
        repeat (100) @(posedge axi_clk);
        arp_req(BCAST, 16'h0001, cur_ip, 8'h00);
        send_req(1'b0, RX_GAP_PCT);
        ping(cur_mac, cur_ip, 56, 10, 16'd101, 1'b1);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        begin_case("ctrl disables icmp only");
        axi_write(5'h00, 32'h1);
        repeat (100) @(posedge axi_clk);
        ping(cur_mac, cur_ip, 56, 11, 16'd102, 1'b0);
        send_req(1'b0, RX_GAP_PCT);
        arp_req(BCAST, 16'h0001, cur_ip, 8'h00);
        expect_arp_reply(HOST_MAC, HOST_IP, cur_mac, cur_ip);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);
        axi_write(5'h00, 32'h3);
        repeat (100) @(posedge axi_clk);

        // --- resets ----------------------------------------------------
        begin_case("rx reset in the middle of a request");
        fork
            begin
                ping(cur_mac, cur_ip, 1472, 12, 16'd110, 1'b0);
                send_req(1'b0, 0);
            end
            begin
                repeat (60) @(posedge rx_clk);
                rx_reset <= 1'b1;
                repeat (8) @(posedge rx_clk);
                rx_reset <= 1'b0;
            end
        join
        // the RX side restarts with the default settings until the next
        // configuration transfer arrives
        repeat (300) @(posedge axi_clk);
        ping(cur_mac, cur_ip, 56, 13, 16'd111, 1'b1);
        send_req(1'b0, RX_GAP_PCT);
        end_case(1'b1);

        begin_case("tx reset during a reply: reply sent again complete");
        tx_stall = 200;
        ping(cur_mac, cur_ip, 1472, 14, 16'd112, 1'b1);
        send_req(1'b0, 0);
        repeat (260) @(posedge tx_clk);   // reply under way
        tx_resetn <= 1'b0;
        repeat (4) @(posedge tx_clk);
        tx_resetn <= 1'b1;
        end_case(1'b1);

        // --- random pings with random sizes ----------------------------
        for (k = 0; k < 40; k = k + 1) begin
            begin_case("random pings");
            plen = $urandom % 1473;
            ping(cur_mac, cur_ip, plen, 100 + k, 16'd200 + k, 1'b1);
            send_req(1'b0, RX_GAP_PCT);
            end_case(1'b1);
        end

        // --- verdict ---------------------------------------------------
        repeat (200) @(posedge axi_clk);
        // one request at reset, one for the new IP, one after the TX reset
        if (MODE == 0 && req_seen != 3) err("resolver requests seen differ from 3");
        $display("TB_SUMMARY mode=%0d positive=%0d (failed %0d) negative=%0d (failed %0d) errors=%0d detected=%0d",
                 MODE, n_pos, n_pos_failed, n_neg, n_neg_failed, errors, detected);
        // Pass marker per MODE
        case (MODE)
            0: if (errors == 0) $display("ARP_ICMP_HANDLER_PASS");
            1: if (n_pos_failed == n_pos && n_neg_failed == 0 && n_pos > 0)
                   $display("ARP_ICMP_HANDLER_TB_SELFTEST_PASS");
               else
                   $display("FAIL: stub self-test: positives must all fail, negatives all pass");
            default: if (detected > 0) $display("ARP_ICMP_HANDLER_TB_INJECT_DETECTED");
                     else $display("FAIL: injected fault %0d was not detected", MODE);
        endcase
        $finish;
    end

    // Safety net.
    initial begin
        #200ms;
        $display("FAIL: testbench timeout");
        $finish;
    end
endmodule

`default_nettype wire

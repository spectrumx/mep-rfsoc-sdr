///////////////////////////////////////////////////////////////////////////////
// arp_icmp_handler_arp_tb.sv
//
//  Self-checking testbench for the arp_icmp_handler ARP resolver
//  Checks the DUT's ARP requests byte for byte and their retry and refresh
//  intervals, replies that must be ignored, resolution and dst_mac,
//  ARP_STATUS, stale after STALE unanswered refreshes, MAC replacement,
//  DST_IP and IP_ADDR changes, the request and resolve counters, a TX
//  reset, and that no IP changes while dst_valid is high. MODE 0 prints
//  ARP_RESOLVER_PASS; the checker self-tests print
//  ARP_RESOLVER_TB_SELFTEST_PASS (MODE 1) or
//  ARP_RESOLVER_TB_INJECT_DETECTED (MODE 2).
//  Run by sim_arp_icmp_handler.bash.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// Testbench for the ARP resolver of arp_icmp_handler.
//
// The whole handler runs with its timers scaled down (TICK_CYCLES clock
// cycles per "millisecond"). A host model answers the DUT's ARP requests
// when told to; the monitor checks every frame the DUT sends: its own
// requests byte for byte against a request built here from RFC 826, and
// replies to the host's requests the same way. Request timing is measured
// from the end of one request to the start of the next.
//
// MODE: 0 normal
//       1 checker self-test: the host's replies carry a wrong sender IP, so
//         nothing may resolve; every check that needs a resolution must
//         fail and the others pass
//       2 injected fault: the reference request has one byte flipped
//         (must be detected)
module arp_icmp_handler_arp_tb #(
    parameter integer MODE = 0,
    parameter integer SEED = 1,
    parameter integer TX_READY_PCT = 100
);
    // Scaled-down resolver timers, our addresses, the destination, and two
    // host MACs
    localparam integer TICK = 16;             // cycles per ms
    localparam integer RETRY = 8;             // ms
    localparam integer REFRESH = 40;          // ms
    localparam integer STALE = 3;
    localparam [47:0] OUR_MAC = 48'h024D_4550_0001;
    localparam [31:0] OUR_IP  = 32'hC0A8_0463;
    localparam [31:0] DST_IP  = 32'hC0A8_0401;
    localparam [47:0] HOST_MAC = 48'h0C42_A1B2_C3D4;
    localparam [47:0] HOST_MAC2 = 48'h0C42_A1B2_C3D5;
    localparam [47:0] BCAST = 48'hFFFF_FFFF_FFFF;

    // ------------------------------------------------------------------
    // Clocks, resets, DUT
    // ------------------------------------------------------------------
    // 100 MHz AXI clock; RX and TX clocks near 156.25 MHz, slightly apart
    reg axi_clk = 1'b0, rx_clk = 1'b0, tx_clk = 1'b0;
    always #5 axi_clk = ~axi_clk;
    initial begin #1.3; forever #3.2003 rx_clk = ~rx_clk; end
    initial begin #2.1; forever #3.1997 tx_clk = ~tx_clk; end
    // Resets, active until the main sequence releases them
    reg axi_resetn = 1'b0, rx_reset = 1'b1, tx_resetn = 1'b0;

    // AXI4-Lite register bus
    reg  [5:0]  awaddr = 0, araddr = 0;
    reg         awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg  [31:0] wdata = 0;
    wire        awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;
    // RX and TX streams and the stream address outputs
    reg         rx_tvalid = 1'b0, rx_tlast = 1'b0, rx_tuser = 1'b0;
    reg  [63:0] rx_tdata = 64'd0;
    reg  [7:0]  rx_tkeep = 8'd0;
    wire        tx_tvalid, tx_tlast;
    reg         tx_tready = 1'b1;
    wire [63:0] tx_tdata;
    wire [7:0]  tx_tkeep;
    wire [47:0] src_mac, dst_mac;
    wire [31:0] src_ip, dst_ip;
    wire        dst_valid;

    // Device under test: the whole handler with the scaled-down timers
    arp_icmp_handler #(
        .MAC_ADDR(OUR_MAC), .DEFAULT_IP(OUR_IP), .DEFAULT_DST_IP(DST_IP),
        .TICK_CYCLES(TICK), .RETRY_MS(RETRY), .REFRESH_MS(REFRESH),
        .STALE_MISSES(STALE)
    ) dut (
        .s00_axi_aclk(axi_clk), .s00_axi_aresetn(axi_resetn),
        .s00_axi_awaddr(awaddr), .s00_axi_awprot(3'd0), .s00_axi_awvalid(awvalid),
        .s00_axi_awready(awready), .s00_axi_wdata(wdata), .s00_axi_wstrb(4'hF),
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
        .src_mac(src_mac), .src_ip(src_ip), .dst_ip(dst_ip),
        .dst_mac(dst_mac), .dst_valid(dst_valid)
    );

    // ------------------------------------------------------------------
    // Checks and bookkeeping
    // ------------------------------------------------------------------
    integer errors = 0, detected = 0;
    integer n_res = 0, n_res_failed = 0, n_other = 0, n_other_failed = 0;
    integer case_err0 = 0;
    reg [8*56-1:0] case_name = "reset";

    // Count an error: MODE 0 prints the first 30, other modes count it as
    // a detection
    task automatic err(input [8*80-1:0] msg);
        begin
            errors = errors + 1;
            if (MODE == 0 && errors <= 30)
                $display("FAIL: %0s [case %0s] at %0t", msg, case_name, $time);
            else if (MODE != 0)
                detected = detected + 1;
        end
    endtask
    // Name a case and note the error count at its start
    task automatic begin_case(input [8*56-1:0] name);
        begin case_name = name; case_err0 = errors; end
    endtask
    // needs_resolution: the case can only pass if a reply was accepted
    task automatic end_case(input needs_resolution);
        reg failed;
        begin
            failed = errors != case_err0;
            if (needs_resolution) begin
                n_res = n_res + 1; if (failed) n_res_failed = n_res_failed + 1;
            end else begin
                n_other = n_other + 1; if (failed) n_other_failed = n_other_failed + 1;
            end
            if (MODE == 1)
                $display("TB_CASE %0s %0s %0s", case_name,
                         needs_resolution ? "resolve" : "other", failed ? "failed" : "passed");
        end
    endtask

    // The address set the streams see must never pair a changed IP with a
    // valid flag (checked on every TX clock).
    reg [31:0] p_src, p_dst;
    reg        p_ok = 1'b0;
    always @(posedge tx_clk) begin
        if (tx_resetn && p_ok && (src_ip !== p_src || dst_ip !== p_dst) && dst_valid)
            err("an IP changed while dst_valid was high");
        p_src <= src_ip; p_dst <= dst_ip; p_ok <= tx_resetn;
        if (src_mac !== OUR_MAC) err("src_mac is not MAC_ADDR");
    end

    // ------------------------------------------------------------------
    // Frames
    // ------------------------------------------------------------------
    // Frame under construction and big-endian writes into it
    reg [7:0] fb [0:63];
    integer   fb_len;
    task automatic put16(input integer o, input [15:0] v);
        begin fb[o] = v[15:8]; fb[o+1] = v[7:0]; end
    endtask
    task automatic put32(input integer o, input [31:0] v);
        begin put16(o, v[31:16]); put16(o + 2, v[15:0]); end
    endtask
    task automatic put48(input integer o, input [47:0] v);
        begin put16(o, v[47:32]); put32(o + 2, v[31:0]); end
    endtask
    // ARP frame (RFC 826) padded to 60 bytes, or 42 if short.
    task automatic arp_frame(input [47:0] edst, input [47:0] esrc, input [15:0] op,
                             input [47:0] sha, input [31:0] spa,
                             input [47:0] tha, input [31:0] tpa, input short);
        integer i;
        begin
            for (i = 0; i < 64; i = i + 1) fb[i] = 8'h00;
            put48(0, edst); put48(6, esrc); put16(12, 16'h0806);
            put16(14, 16'h0001); put16(16, 16'h0800); fb[18] = 6; fb[19] = 4;
            put16(20, op); put48(22, sha); put32(28, spa); put48(32, tha); put32(38, tpa);
            fb_len = short ? 42 : 60;
        end
    endtask

    // Send fb on the RX stream, beats back to back, 0xEE in unused lanes;
    // tuser on the last beat if bad_fcs
    task automatic send_frame(input bad_fcs);
        integer b, l, nb;
        begin
            nb = (fb_len + 7) / 8;
            for (b = 0; b < nb; b = b + 1) begin
                @(posedge rx_clk);
                rx_tvalid <= 1'b1;
                for (l = 0; l < 8; l = l + 1)
                    rx_tdata[8*l +: 8] <= (b * 8 + l < fb_len) ? fb[b * 8 + l] : 8'hEE;
                rx_tkeep <= (b == nb - 1) ? (8'hFF >> (8 - (fb_len - b * 8))) : 8'hFF;
                rx_tlast <= (b == nb - 1);
                rx_tuser <= (b == nb - 1) && bad_fcs;
            end
            @(posedge rx_clk);
            rx_tvalid <= 1'b0; rx_tlast <= 1'b0; rx_tuser <= 1'b0;
            repeat (2) @(posedge rx_clk);
        end
    endtask

    // Host reply to a request from (spa, tpa): from mac, to our MAC/IP.
    // In MODE 1 the sender IP is wrong, so the reply never resolves
    task automatic host_reply(input [47:0] mac, input [31:0] from_ip, input [31:0] to_ip);
        begin
            arp_frame(OUR_MAC, mac, 16'h0002, mac,
                      (MODE == 1) ? from_ip ^ 32'h0000_0100 : from_ip, OUR_MAC, to_ip, 1'b0);
            send_frame(1'b0);
        end
    endtask

    // ------------------------------------------------------------------
    // TX monitor: requests (opcode 1) and replies (opcode 2)
    // ------------------------------------------------------------------
    // tready: high with TX_READY_PCT chance per cycle
    always @(posedge tx_clk) tx_tready <= ($urandom % 100) < TX_READY_PCT;

    // Monitor state: received bytes, frame counts, expected addresses, and
    // request timing
    reg [7:0] got [0:4095];
    integer   got_len = 0, l2, i2;
    integer   req_seen = 0, rep_seen = 0;
    reg [31:0] exp_spa, exp_tpa;          // expected request addresses
    reg [47:0] exp_rep_tha = HOST_MAC;
    reg [31:0] exp_rep_tpa = DST_IP;
    time      t_req_start = 0, t_req_end = 0, t_prev_end = 0;
    integer   gap_cycles = -1;            // end of previous request to start of this
    reg       in_frame = 1'b0;
    reg [7:0] rq [0:59];

    // Build the expected request from exp_spa and exp_tpa into rq; MODE 2
    // flips a target IP byte in the reference for the third request
    task automatic build_req_ref;
        integer i;
        begin
            for (i = 0; i < 60; i = i + 1) rq[i] = 8'h00;
            for (i = 0; i < 6; i = i + 1) begin
                rq[i] = 8'hFF; rq[6 + i] = OUR_MAC[47 - 8*i -: 8];
                rq[22 + i] = OUR_MAC[47 - 8*i -: 8];
            end
            rq[12] = 8'h08; rq[13] = 8'h06; rq[15] = 8'h01; rq[16] = 8'h08;
            rq[18] = 8'd6; rq[19] = 8'd4; rq[21] = 8'h01;
            for (i = 0; i < 4; i = i + 1) begin
                rq[28 + i] = exp_spa[31 - 8*i -: 8];
                rq[38 + i] = exp_tpa[31 - 8*i -: 8];
            end
            if (MODE == 2 && req_seen == 2) rq[40] = rq[40] ^ 8'h01;
        end
    endtask

    // Monitor: a 60-byte ARP request is compared byte for byte and its gap
    // from the previous request recorded; a 60-byte reply is checked on its
    // MAC and IP fields; any other frame is an error
    integer tx_cycle = 0;
    integer start_cycle = 0, prev_end_cycle = -1;
    always @(posedge tx_clk) begin
        tx_cycle <= tx_cycle + 1;
        if (!tx_resetn) begin
            got_len = 0; in_frame = 1'b0; prev_end_cycle = -1;
        end else if (tx_tvalid && tx_tready) begin
            if (!in_frame) start_cycle = tx_cycle;
            in_frame = !tx_tlast;
            for (l2 = 0; l2 < 8; l2 = l2 + 1)
                if (tx_tkeep[l2]) begin got[got_len] = tx_tdata[8*l2 +: 8]; got_len = got_len + 1; end
            if (tx_tlast) begin
                if (got_len == 60 && got[12] == 8'h08 && got[13] == 8'h06 && got[21] == 8'h01) begin
                    build_req_ref();
                    for (i2 = 0; i2 < 60; i2 = i2 + 1)
                        if (got[i2] !== rq[i2]) begin err("request byte differs"); i2 = 60; end
                    gap_cycles = (prev_end_cycle < 0) ? -1 : start_cycle - prev_end_cycle;
                    prev_end_cycle = tx_cycle;
                    req_seen = req_seen + 1;
                end else if (got_len == 60 && got[21] == 8'h02) begin
                    // our reply to the host's request for our IP
                    if ({got[0], got[1], got[2], got[3], got[4], got[5]} !== exp_rep_tha
                        || {got[6], got[7], got[8], got[9], got[10], got[11]} !== OUR_MAC
                        || {got[28], got[29], got[30], got[31]} !== exp_spa
                        || {got[38], got[39], got[40], got[41]} !== exp_rep_tpa)
                        err("reply fields differ");
                    rep_seen = rep_seen + 1;
                end else begin
                    err("unexpected frame");
                end
                got_len = 0;
            end
        end
    end

    // Wait for the next request; returns its gap (end of the previous
    // request to its start, in TX cycles; -1 for the first after reset).
    task automatic wait_request(input integer max_cycles, output integer gap, output reg seen);
        integer n0, t;
        begin
            n0 = req_seen; t = 0;
            while (req_seen == n0 && t < max_cycles) begin @(posedge tx_clk); t = t + 1; end
            seen = req_seen != n0;
            gap = gap_cycles;
        end
    endtask

    // ------------------------------------------------------------------
    // AXI4-Lite master
    // ------------------------------------------------------------------
    // Write one register: address and data together, then the response
    task automatic axi_write(input [5:0] a, input [31:0] d);
        begin
            @(posedge axi_clk);
            awaddr <= a; wdata <= d; awvalid <= 1'b1; wvalid <= 1'b1; bready <= 1'b1;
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

    // Wait for dst_valid to reach v within max cycles.
    task automatic wait_valid(input v, input integer max_cycles, output reg ok);
        integer t;
        begin
            t = 0;
            while (dst_valid !== v && t < max_cycles) begin @(posedge tx_clk); t = t + 1; end
            ok = dst_valid === v;
        end
    endtask

    // ------------------------------------------------------------------
    // Cases
    // ------------------------------------------------------------------
    // Retry and refresh periods in TX cycles, and main-sequence variables
    localparam integer P_RETRY = RETRY * TICK;
    localparam integer P_REFRESH = REFRESH * TICK;
    integer gap, k, n_req0, n_res_reg;
    reg seen, ok;
    reg [31:0] rd;

    // Main test sequence
    initial begin
        // Seed the random generator, set the expected request addresses, and
        // release all resets
        k = $urandom(SEED);
        exp_spa = OUR_IP; exp_tpa = DST_IP;
        repeat (20) @(posedge axi_clk);
        axi_resetn <= 1'b1; rx_reset <= 1'b0; tx_resetn <= 1'b1;

        begin_case("first request after reset");
        wait_request(400, gap, seen);
        if (!seen) err("no request after reset");
        if (dst_valid !== 1'b0) err("dst_valid high before any reply");
        end_case(1'b0);

        begin_case("unanswered requests repeat every retry period");
        for (k = 0; k < 3; k = k + 1) begin
            wait_request(P_RETRY + 4 * TICK, gap, seen);
            if (!seen) err("retry request missing");
            else if (gap < P_RETRY - TICK || gap > P_RETRY + 8) err("retry interval out of range");
        end
        end_case(1'b0);

        begin_case("replies that must not resolve");
        // wrong sender IP, wrong target IP, wrong target MAC, to another
        // MAC, broadcast, a request (opcode 1), bad FCS, short frame
        arp_frame(OUR_MAC, HOST_MAC, 16'h0002, HOST_MAC, DST_IP + 1, OUR_MAC, OUR_IP, 0); send_frame(0);
        arp_frame(OUR_MAC, HOST_MAC, 16'h0002, HOST_MAC, DST_IP, OUR_MAC, OUR_IP + 1, 0); send_frame(0);
        arp_frame(OUR_MAC, HOST_MAC, 16'h0002, HOST_MAC, DST_IP, HOST_MAC2, OUR_IP, 0); send_frame(0);
        arp_frame(HOST_MAC2, HOST_MAC, 16'h0002, HOST_MAC, DST_IP, OUR_MAC, OUR_IP, 0); send_frame(0);
        arp_frame(BCAST, HOST_MAC, 16'h0002, HOST_MAC, DST_IP, OUR_MAC, OUR_IP, 0); send_frame(0);
        arp_frame(OUR_MAC, HOST_MAC, 16'h0002, HOST_MAC, DST_IP, OUR_MAC, OUR_IP, 0); send_frame(1);
        arp_frame(OUR_MAC, HOST_MAC, 16'h0002, HOST_MAC, DST_IP, OUR_MAC, OUR_IP, 1); send_frame(0);
        repeat (200) @(posedge tx_clk);
        if (dst_valid !== 1'b0) err("resolved from a reply that must be ignored");
        axi_read(6'h30, rd); if (rd !== 0) err("ARP_RESOLVES counted an ignored reply");
        end_case(1'b0);

        begin_case("reply from the destination resolves");
        host_reply(HOST_MAC, DST_IP, OUR_IP);
        wait_valid(1'b1, 200, ok);
        if (!ok) err("not resolved after the reply");
        if (dst_mac !== HOST_MAC) err("dst_mac is not the host's MAC");
        repeat (100) @(posedge axi_clk);
        axi_read(6'h20, rd); if (rd !== HOST_MAC[31:0]) err("DST_MAC_LSB");
        axi_read(6'h24, rd); if (rd !== {16'd0, HOST_MAC[47:32]}) err("DST_MAC_MSB");
        axi_read(6'h28, rd); if (rd[2:0] !== 3'b001) err("ARP_STATUS not resolved/fresh");
        if (rd[31:16] > 1) err("ARP_STATUS age not reset by the reply");
        axi_read(6'h30, rd); if (rd !== 1) err("ARP_RESOLVES is not 1");
        end_case(1'b1);

        begin_case("refresh at the refresh period, answered, never stale");
        for (k = 0; k < 2; k = k + 1) begin
            wait_request(P_REFRESH + 4 * TICK, gap, seen);
            if (!seen) err("refresh request missing");
            // the first refresh is timed from the reply, which came up to a
            // retry period after the previous request
            else if (gap > P_REFRESH + 8 + ((k == 0) ? P_RETRY + 400 : 0)
                     || gap < P_REFRESH - TICK)
                err("refresh interval out of range");
            host_reply(HOST_MAC, DST_IP, OUR_IP);
            repeat (100) @(posedge tx_clk);
            if (dst_valid !== 1'b1) err("lost the entry on refresh");
        end
        axi_read(6'h28, rd); if (rd[1] !== 1'b0) err("stale after answered refreshes");
        end_case(1'b1);

        begin_case("host's request for our IP still answered");
        arp_frame(BCAST, HOST_MAC, 16'h0001, HOST_MAC, DST_IP, 48'h0, OUR_IP, 0);
        k = rep_seen;
        send_frame(0);
        repeat (300) @(posedge tx_clk);
        if (rep_seen != k + 1) err("no reply to the host's request");
        end_case(1'b0);

        begin_case("unanswered refreshes: stale after 3, entry kept");
        // the next refresh (k = 0) is the first unanswered one; a refresh
        // sent while one is unanswered counts as missed
        for (k = 0; k < STALE + 1; k = k + 1) begin
            wait_request(P_REFRESH + 4 * TICK, gap, seen);
            if (!seen) err("refresh request missing while unanswered");
        end
        repeat (20) @(posedge axi_clk);
        repeat (100) @(posedge axi_clk);
        axi_read(6'h28, rd);
        if (rd[1] !== 1'b1) err("not stale after 3 missed refreshes");
        // retries after going stale count as missed too
        if (rd[15:8] < STALE) err("missed count below 3");
        if (dst_valid !== 1'b1 || dst_mac !== HOST_MAC) err("stale entry not kept");
        wait_request(P_REFRESH, gap, seen);
        if (!seen || gap > P_RETRY + 8) err("stale entry not retried every retry period");
        end_case(1'b1);

        begin_case("reply clears stale; new host MAC is taken");
        host_reply(HOST_MAC2, DST_IP, OUR_IP);
        repeat (200) @(posedge tx_clk);
        if (dst_mac !== HOST_MAC2 || dst_valid !== 1'b1) err("new MAC not taken");
        repeat (100) @(posedge axi_clk);
        axi_read(6'h28, rd); if (rd[1] !== 1'b0 || rd[15:8] !== 0) err("stale not cleared");
        end_case(1'b1);

        begin_case("new DST_IP: invalid at once, resolves only from it");
        exp_tpa = 32'hC0A80402;
        axi_write(6'h1C, 32'hC0A80402);
        wait_valid(1'b0, 400, ok);
        if (!ok) err("dst_valid not cleared by a DST_IP write");
        if (dst_ip !== 32'hC0A80402) err("dst_ip port does not follow DST_IP");
        wait_request(400, gap, seen);
        if (!seen) err("no request for the new DST_IP");
        host_reply(HOST_MAC, DST_IP, OUR_IP);             // old destination
        repeat (200) @(posedge tx_clk);
        if (dst_valid !== 1'b0) err("resolved from the old destination");
        host_reply(HOST_MAC, 32'hC0A80402, OUR_IP);
        wait_valid(1'b1, 200, ok);
        if (!ok) err("not resolved from the new destination");
        end_case(1'b1);

        begin_case("new IP_ADDR: invalid at once, requests carry it");
        exp_spa = 32'hC0A80462;
        exp_rep_tpa = 32'hC0A80402;
        axi_write(6'h0C, 32'hC0A80462);
        wait_valid(1'b0, 400, ok);
        if (!ok) err("dst_valid not cleared by an IP_ADDR write");
        if (src_ip !== 32'hC0A80462) err("src_ip port does not follow IP_ADDR");
        wait_request(400, gap, seen);
        if (!seen) err("no request after the IP_ADDR change");
        host_reply(HOST_MAC, 32'hC0A80402, OUR_IP);       // to the old IP
        repeat (200) @(posedge tx_clk);
        if (dst_valid !== 1'b0) err("resolved from a reply to the old IP");
        host_reply(HOST_MAC, 32'hC0A80402, 32'hC0A80462);
        wait_valid(1'b1, 200, ok);
        if (!ok) err("not resolved after the IP_ADDR change");
        end_case(1'b1);

        begin_case("counters match the frames seen");
        repeat (100) @(posedge axi_clk);
        axi_read(6'h2C, rd);
        if (rd != req_seen) err("ARP_REQUESTS differs from the requests seen");
        axi_read(6'h30, n_res_reg);
        $display("TB_COUNTERS requests=%0d/%0d resolves=%0d", rd, req_seen, n_res_reg);
        if (MODE == 0 && n_res_reg != 6) err("ARP_RESOLVES is not 6");
        end_case(1'b0);

        begin_case("tx reset: unresolved, asks again with the registers");
        tx_resetn <= 1'b0;
        repeat (4) @(posedge tx_clk);
        tx_resetn <= 1'b1;
        @(posedge tx_clk);
        if (dst_valid !== 1'b0) err("dst_valid high after a TX reset");
        wait_request(800, gap, seen);
        if (!seen) err("no request after the TX reset");
        if (src_ip !== 32'hC0A80462 || dst_ip !== 32'hC0A80402)
            err("addresses after the TX reset are not the registers'");
        end_case(1'b0);

        // Summary and pass marker per MODE
        repeat (200) @(posedge axi_clk);
        $display("TB_SUMMARY mode=%0d resolve=%0d (failed %0d) other=%0d (failed %0d) errors=%0d detected=%0d requests=%0d",
                 MODE, n_res, n_res_failed, n_other, n_other_failed, errors, detected, req_seen);
        case (MODE)
            0: if (errors == 0) $display("ARP_RESOLVER_PASS");
            1: if (n_res_failed == n_res && n_other_failed == 0 && n_res > 0)
                   $display("ARP_RESOLVER_TB_SELFTEST_PASS");
               else
                   $display("FAIL: self-test: resolve cases must all fail, others pass");
            default: if (detected > 0) $display("ARP_RESOLVER_TB_INJECT_DETECTED");
                     else $display("FAIL: injected fault %0d was not detected", MODE);
        endcase
        $finish;
    end

    // Global simulation timeout (20 ms)
    initial begin
        #20ms;
        $display("FAIL: testbench timeout");
        $finish;
    end
endmodule

`default_nettype wire

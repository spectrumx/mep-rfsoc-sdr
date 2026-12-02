///////////////////////////////////////////////////////////////////////////////
// tx_chain_tb.sv
//
//  Self-checking testbench for the TX chain downstream of adc_to_udp_stream
//  Uses the Xilinx stream FIFO, switch and output FIFO IPs, generated
//  with the block design's settings. Checks T1-T6 below for one run; each
//  passing run prints TX_CHAIN_RUN_PASS. Run by sim_tx_chain.bash (through
//  tx_chain_sim.tcl) once per run spec; the script prints TX_CHAIN_PASS
//  when every run passed and the simulated IP settings match the block
//  design's .xci files.
//
///////////////////////////////////////////////////////////////////////////////

// TX chain simulation: the logic downstream of adc_to_udp_stream.
//
// Four stream models -> stream FIFOs (axis_data_fifo, as axis_data_fifo_A-D)
// -> txc_switch (axis_switch_0) -> txc_out_fifo (axis_data_fifo_0) -> a model of
// the XXV TX interface. With NUM_SI = 5 a reply source drives the fifth
// switch input, as the ARP/ICMP handler does in the block design.
//
// Checks:
//   T1 every stream frame at the MAC equals its source frame, byte for byte,
//      in order; handler frames are checked for order, tlast and tkeep
//   T2 tvalid never drops inside a frame at the MAC
//   T3 the stream FIFOs never push back on their source (adc_to_udp_stream)
//      and no stream frame is due while the previous one is still sending
//      (push-back is only reported with the saturated source, REPLY_MODE 2)
//   T4 frames out per source equal frames in
//   T5 FIFO occupancy and link use are reported
//   T6 a reply waits at most four data frames plus one reply for the switch
//
// REPLY_MODE: 0 none, 2 saturated (an always-valid source of back-to-back
// 1514-byte frames, worse than any host can cause), 1 the real handler
// (arp_icmp_handler, compiled in with WITH_HANDLER) answering a flood of
// PING_LEN-byte echo request frames that start every PING_PERIOD RX clocks.
// The handler also sends its own ARP requests (60 bytes; the testbench never
// answers them, so they repeat every ARP_RETRY_MS of ARP_TICK clocks); they
// are recognized at the MAC by their broadcast destination and counted
// against the handler's request counter.

`timescale 1ns / 1ps
`default_nettype none

module tx_chain_tb #(
    parameter integer NUM_SI = 4,
    parameter integer REPLY_MODE = 0,
    parameter integer SEED = 1,
    parameter integer TRAFFIC_US = 2000,
    parameter integer MAC_RAND_STALL_PCT = 0,
    parameter integer STREAM_PERIOD = 5000,   // cycles per frame (32 us)
    parameter integer ALIGNED = 0,            // 1: all streams start together
    parameter integer PING_PERIOD = 1600,     // REPLY_MODE 1: RX clocks per ping
    parameter integer PING_LEN = 1514,        // REPLY_MODE 1: request frame
                                              //   bytes, even, 64..2048
    parameter integer ARP_TICK = 156250,      // REPLY_MODE 1: handler clocks per
    parameter integer ARP_RETRY_MS = 1000,    //   "ms" and its request period
    parameter integer SELFTEST = 0            // 1: corrupt one MAC-side byte;
                                              //    the run passes only if T1
                                              //    catches it
);
    // Four data streams; source index NS is the reply source
    localparam integer NS = 4;
    localparam integer NSRC = 5;              // index 4: reply source
    localparam integer FRAME_BEATS = 1038;    // 8298 bytes
    localparam [7:0] FRAME_LAST_KEEP = 8'h03;
    // Reply frames: 1514 bytes from the saturated source; the request's
    // length from the handler (an echo reply is as long as its request).
    localparam integer REPLY_LEN = (REPLY_MODE == 1) ? PING_LEN : 1514;
    localparam integer REPLY_BEATS = (REPLY_LEN + 7) / 8;
    localparam [7:0] REPLY_LAST_KEEP = (REPLY_LEN % 8 == 0) ? 8'hFF
                                       : ((8'd1 << (REPLY_LEN % 8)) - 8'd1);
    localparam integer MAC_IFG = 3;           // preamble + gap + FCS, cycles
    // T6 bound: four data frames and one reply, each with its MAC gap, plus
    // 64 cycles of margin
    localparam integer T6_LIMIT = NS * (FRAME_BEATS + MAC_IFG)
                                  + REPLY_BEATS + MAC_IFG + 64;
    localparam integer TRAFFIC_CYCLES = (TRAFFIC_US * 625) / 4;  // 156.25 MHz
    // 1: the real handler drives the fifth switch input
    localparam integer HANDLER = (NUM_SI == 5 && REPLY_MODE == 1) ? 1 : 0;

    // 156.25 MHz clock, reset, traffic window and cycle count
    reg clk = 1'b0;
    always #3.2 clk = ~clk;
    reg aresetn = 1'b0;
    reg traffic = 1'b0;
    integer cycle = 0;
    always @(posedge clk) cycle <= cycle + 1;

    // Beat contents of a source frame: tag (0xA5 ^ src), src, frame, beat
    // and a mix; the monitor reads src and frame from the first beat
    function automatic [63:0] beat_data(input integer src, input integer frame,
                                        input integer beat);
        reg [15:0] mix;
        begin
            mix = frame * 7 + beat * 13 + src * 101 + SEED;
            beat_data = {8'hA5 ^ src[7:0], src[7:0], frame[15:0], beat[15:0], mix};
        end
    endfunction

    // Frame length in beats and last-beat tkeep: data stream or reply
    function automatic integer frame_beats(input integer src);
        frame_beats = (src == NS) ? REPLY_BEATS : FRAME_BEATS;
    endfunction

    function automatic [7:0] last_keep(input integer src);
        last_keep = (src == NS) ? REPLY_LAST_KEEP : FRAME_LAST_KEEP;
    endfunction

    // ------------------------------------------------------------------
    // Sources
    // ------------------------------------------------------------------
    reg  [NSRC-1:0] src_tvalid;
    wire [NSRC-1:0] src_tready;
    reg  [63:0]     src_tdata [0:NSRC-1];
    reg  [7:0]      src_tkeep [0:NSRC-1];
    reg  [NSRC-1:0] src_tlast;

    // Per-source counters and the T6 reply wait
    integer frames_in   [0:NSRC-1];
    integer push_back   [0:NSRC-1];   // T3: cycles with tvalid && !tready
    integer overruns    [0:NSRC-1];   // T3: frame due while still sending
    integer reply_wait_max = 0;       // T6
    integer reply_wait_start = 0;
    reg     reply_waiting = 1'b0;

    // One source per slot: data streams start a frame every STREAM_PERIOD
    // cycles from a random (or ALIGNED) phase; the saturated reply source
    // (REPLY_MODE 2, NUM_SI 5) sends back to back
    genvar gs;
    generate
        for (gs = 0; gs < NSRC; gs = gs + 1) begin : g_src
            localparam integer S = gs;
            localparam integer ACTIVE = (S < NS) ? 1
                                      : ((NUM_SI == 5 && REPLY_MODE == 2) ? 1 : 0);
            integer beat;
            integer frame_id;
            integer next_frame;
            integer t_next;
            integer phase;
            reg finishing;
            reg start;
            // Start phase; ALIGNED staggers the streams by one cycle
            initial begin
                phase = ALIGNED ? S : ($urandom(SEED * 1000 + S) % STREAM_PERIOD);
                frames_in[S] = 0;
                push_back[S] = 0;
                overruns[S] = 0;
            end
            // Count push-back (T3) and step through the frame on each
            // accepted beat
            always @(posedge clk) begin
                if (!aresetn) begin
                    src_tvalid[S] <= 1'b0;
                    src_tlast[S] <= 1'b0;
                    src_tdata[S] <= 64'd0;
                    src_tkeep[S] <= 8'd0;
                    beat = 0;
                    frame_id = 0;
                    next_frame = 0;
                    t_next = -1;
                end else begin
                    if (src_tvalid[S] && !src_tready[S])
                        push_back[S] = push_back[S] + 1;
                    finishing = src_tvalid[S] && src_tready[S]
                                && (beat == frame_beats(S) - 1);
                    if (src_tvalid[S] && src_tready[S]) begin
                        if (finishing) begin
                            src_tvalid[S] <= 1'b0;
                            src_tlast[S] <= 1'b0;
                            frames_in[S] = frames_in[S] + 1;
                        end else begin
                            beat = beat + 1;
                            src_tdata[S] <= beat_data(S, frame_id, beat);
                            src_tlast[S] <= (beat == frame_beats(S) - 1);
                            src_tkeep[S] <= (beat == frame_beats(S) - 1)
                                            ? last_keep(S) : 8'hFF;
                        end
                    end
                    // Start of the next frame: data streams on a fixed
                    // cadence (as the ADC fills), the reply source back to
                    // back.
                    start = 1'b0;
                    if (ACTIVE != 0 && traffic) begin
                        if (S < NS) begin
                            if (t_next < 0)
                                t_next = cycle + phase;
                            if (cycle >= t_next) begin
                                t_next = t_next + STREAM_PERIOD;
                                if (src_tvalid[S] && !finishing)
                                    overruns[S] = overruns[S] + 1;
                                else
                                    start = 1'b1;
                            end
                        end else if (!src_tvalid[S] || finishing) begin
                            start = 1'b1;
                        end
                    end
                    if (start) begin
                        beat = 0;
                        frame_id = next_frame;
                        next_frame = next_frame + 1;
                        src_tvalid[S] <= 1'b1;
                        src_tdata[S] <= beat_data(S, frame_id, 0);
                        src_tkeep[S] <= 8'hFF;
                        src_tlast[S] <= 1'b0;
                    end
                end
            end
        end
    endgenerate

    // T6: wait of each reply frame at the fifth switch input for its first
    // beat to be accepted.
    reg ns_in_frame = 1'b0;
    always @(posedge clk) begin
        if (aresetn && NUM_SI == 5) begin
            if (sw_tvalid[NS] && !ns_in_frame && !reply_waiting) begin
                reply_waiting = 1'b1;
                reply_wait_start = cycle;
            end
            if (sw_tvalid[NS] && sw_tready[NS]) begin
                if (reply_waiting) begin
                    reply_waiting = 1'b0;
                    if (cycle - reply_wait_start > reply_wait_max)
                        reply_wait_max = cycle - reply_wait_start;
                end
                ns_in_frame = !sw_tlast[NS];
            end
        end
    end

    // ------------------------------------------------------------------
    // DUT: stream FIFOs, switch, output FIFO (Xilinx IP, block design
    // settings)
    // ------------------------------------------------------------------
    // Switch-side streams: 0 to NS-1 from the stream FIFOs, NS the reply
    wire [NSRC-1:0] sw_tvalid;
    wire [NSRC-1:0] sw_tready;
    wire [63:0]     sw_tdata [0:NSRC-1];
    wire [7:0]      sw_tkeep [0:NSRC-1];
    wire [NSRC-1:0] sw_tlast;

    // T5: stream FIFO occupancy and peak, in beats
    integer occ     [0:NS-1];
    integer occ_max [0:NS-1];

    // Stream FIFOs (axis_data_fifo_A-D) and their occupancy tracking
    genvar gf;
    generate
        for (gf = 0; gf < NS; gf = gf + 1) begin : g_fifo
            txc_stream_fifo u_fifo (
                .s_axis_aresetn(aresetn),
                .s_axis_aclk(clk),
                .s_axis_tvalid(src_tvalid[gf]),
                .s_axis_tready(src_tready[gf]),
                .s_axis_tdata(src_tdata[gf]),
                .s_axis_tkeep(src_tkeep[gf]),
                .s_axis_tlast(src_tlast[gf]),
                .m_axis_tvalid(sw_tvalid[gf]),
                .m_axis_tready(sw_tready[gf]),
                .m_axis_tdata(sw_tdata[gf]),
                .m_axis_tkeep(sw_tkeep[gf]),
                .m_axis_tlast(sw_tlast[gf])
            );
            initial begin
                occ[gf] = 0;
                occ_max[gf] = 0;
            end
            always @(posedge clk) begin
                if (src_tvalid[gf] && src_tready[gf]) occ[gf] = occ[gf] + 1;
                if (sw_tvalid[gf] && sw_tready[gf]) occ[gf] = occ[gf] - 1;
                if (occ[gf] > occ_max[gf]) occ_max[gf] = occ[gf];
            end
        end
    endgenerate

    // Reply source straight into the fifth switch input (no FIFO in the
    // block design either): the synthetic source, or the real handler.
    wire        h_tvalid, h_tlast;
    wire [63:0] h_tdata;
    wire [7:0]  h_tkeep;
    assign sw_tvalid[NS] = HANDLER ? h_tvalid : src_tvalid[NS];
    assign src_tready[NS] = HANDLER ? 1'b0 : sw_tready[NS];
    assign sw_tdata[NS] = HANDLER ? h_tdata : src_tdata[NS];
    assign sw_tkeep[NS] = HANDLER ? h_tkeep : src_tkeep[NS];
    assign sw_tlast[NS] = HANDLER ? h_tlast : src_tlast[NS];

    // Handler counters, compared with the frames at the MAC (T4)
    integer pings_sent = 0;
    integer handler_replies = 0;
    integer handler_requests = 0;
    integer requests_out = 0;          // handler ARP requests seen at the MAC
    reg     cur_req = 1'b0;            // the handler frame now at the MAC is a request
    integer handler_drops = 0;
`ifdef WITH_HANDLER
    // RX clock 100 ppm fast; a flood of PING_LEN-byte echo requests for the
    // handler's reset address.
    localparam integer RQ_BEATS = REPLY_BEATS;
    localparam [7:0]   RQ_LAST_KEEP = REPLY_LAST_KEEP;
    reg rx_clk = 1'b0;
    always #(3.2 * (1.0 - 100.0e-6)) rx_clk = ~rx_clk;
    // Request frame bytes and the RX stream into the handler
    reg [7:0] rq [0:2047];
    reg        rq_tvalid = 1'b0, rq_tlast = 1'b0;
    reg [63:0] rq_tdata = 64'd0;
    reg [7:0]  rq_tkeep = 8'd0;
    integer    rq_beat = 0, rq_wait = 0, rq_seq = 0, rb, rl;
    reg        rq_active = 1'b0;

    // Big-endian 16-bit store and Internet checksum over the request bytes
    task automatic rq_put16(input integer off, input [15:0] v);
        begin rq[off] = v[15:8]; rq[off + 1] = v[7:0]; end
    endtask
    function automatic [15:0] rq_csum(input integer off, input integer len);
        integer i;
        reg [31:0] t;
        begin
            t = 0;
            for (i = 0; i < len; i = i + 2) t = t + {rq[off + i], rq[off + i + 1]};
            while (t[31:16] != 0) t = t[15:0] + t[31:16];
            rq_csum = ~t[15:0];
        end
    endfunction
    // Request template: Ethernet to 02:4D:45:50:00:01, IPv4 192.168.4.1 to
    // 192.168.4.99 (header checksum filled in), ICMP echo request id 0x4D45,
    // then a byte ramp
    initial begin
        rq_put16(0, 16'h024D); rq_put16(2, 16'h4550); rq_put16(4, 16'h0001);
        rq_put16(6, 16'h0C42); rq_put16(8, 16'hA1B2); rq_put16(10, 16'hC3D4);
        rq_put16(12, 16'h0800);
        rq_put16(14, 16'h4500); rq_put16(16, PING_LEN - 14); rq_put16(18, 16'h1234);
        rq_put16(20, 16'h4000); rq_put16(22, 16'h4001); rq_put16(24, 16'h0000);
        rq_put16(26, 16'hC0A8); rq_put16(28, 16'h0401);
        rq_put16(30, 16'hC0A8); rq_put16(32, 16'h0463);
        rq_put16(24, rq_csum(14, 20));
        rq_put16(34, 16'h0800); rq_put16(36, 16'h0000); rq_put16(38, 16'h4D45);
        rq_put16(40, 16'h0000);
        for (rb = 42; rb < 2048; rb = rb + 1) rq[rb] = rb[7:0];
    end
    // Start a request every PING_PERIOD RX clocks with a new sequence
    // number and ICMP checksum; the handler's RX input has no tready
    always @(posedge rx_clk) begin
        if (!aresetn) begin
            rq_tvalid <= 1'b0;
            rq_active = 1'b0;
            rq_wait = 0;
        end else begin
            if (rq_wait > 0) rq_wait = rq_wait - 1;
            if (!rq_active && traffic && rq_wait == 0) begin
                rq_seq = rq_seq + 1;
                rq_put16(40, rq_seq[15:0]);
                rq_put16(36, 16'h0000);
                rq_put16(36, rq_csum(34, PING_LEN - 34));
                rq_active = 1'b1;
                rq_beat = 0;
                rq_wait = PING_PERIOD;
            end
            if (rq_active) begin
                rq_tvalid <= 1'b1;
                for (rl = 0; rl < 8; rl = rl + 1)
                    rq_tdata[8*rl +: 8] <= (rq_beat * 8 + rl < PING_LEN) ? rq[rq_beat * 8 + rl] : 8'h00;
                rq_tkeep <= (rq_beat == RQ_BEATS - 1) ? RQ_LAST_KEEP : 8'hFF;
                rq_tlast <= (rq_beat == RQ_BEATS - 1);
                if (rq_beat == RQ_BEATS - 1) begin
                    rq_active = 1'b0;
                    pings_sent = pings_sent + 1;
                end
                rq_beat = rq_beat + 1;
            end else begin
                rq_tvalid <= 1'b0;
                rq_tlast <= 1'b0;
            end
        end
    end

    // The real handler; its AXI-Lite port is idle, so it keeps its reset
    // addresses
    arp_icmp_handler #(
        .TICK_CYCLES(ARP_TICK), .RETRY_MS(ARP_RETRY_MS)
    ) u_handler (
        .s00_axi_aclk(clk), .s00_axi_aresetn(aresetn),
        .s00_axi_awaddr(6'd0), .s00_axi_awprot(3'd0), .s00_axi_awvalid(1'b0),
        .s00_axi_awready(), .s00_axi_wdata(32'd0), .s00_axi_wstrb(4'd0),
        .s00_axi_wvalid(1'b0), .s00_axi_wready(), .s00_axi_bresp(),
        .s00_axi_bvalid(), .s00_axi_bready(1'b0), .s00_axi_araddr(6'd0),
        .s00_axi_arprot(3'd0), .s00_axi_arvalid(1'b0), .s00_axi_arready(),
        .s00_axi_rdata(), .s00_axi_rresp(), .s00_axi_rvalid(), .s00_axi_rready(1'b0),
        .rx_aclk(rx_clk), .rx_reset(!aresetn),
        .s_axis_rx_tvalid(rq_tvalid), .s_axis_rx_tdata(rq_tdata),
        .s_axis_rx_tkeep(rq_tkeep), .s_axis_rx_tlast(rq_tlast), .s_axis_rx_tuser(1'b0),
        .tx_aclk(clk), .tx_aresetn(aresetn),
        .m_axis_tx_tvalid(h_tvalid), .m_axis_tx_tready(HANDLER ? sw_tready[NS] : 1'b0),
        .m_axis_tx_tdata(h_tdata), .m_axis_tx_tkeep(h_tkeep), .m_axis_tx_tlast(h_tlast),
        .src_mac(), .src_ip(), .dst_ip(), .dst_mac(), .dst_valid()
    );
    // Handler counters read hierarchically: echo replies, dropped requests,
    // ARP requests
    always @(*) begin
        handler_replies = u_handler.u_rx.cnt_icmp;
        handler_drops = u_handler.u_rx.cnt_drop;
        handler_requests = u_handler.u_arp.cnt_req;
    end
`else
    // Without the handler the fifth input carries the synthetic source
    assign h_tvalid = 1'b0;
    assign h_tlast = 1'b0;
    assign h_tdata = 64'd0;
    assign h_tkeep = 8'd0;
`endif

    // Flatten the switch inputs for axis_switch_0; with four inputs the
    // reply slot is never ready
    wire [NUM_SI-1:0]    s_tvalid;
    wire [NUM_SI-1:0]    s_tready;
    wire [NUM_SI*64-1:0] s_tdata;
    wire [NUM_SI*8-1:0]  s_tkeep;
    wire [NUM_SI-1:0]    s_tlast;
    genvar gi;
    generate
        for (gi = 0; gi < NUM_SI; gi = gi + 1) begin : g_sw
            assign s_tvalid[gi] = sw_tvalid[gi];
            assign sw_tready[gi] = s_tready[gi];
            assign s_tdata[gi*64 +: 64] = sw_tdata[gi];
            assign s_tkeep[gi*8 +: 8] = sw_tkeep[gi];
            assign s_tlast[gi] = sw_tlast[gi];
        end
        if (NUM_SI == 4) begin : g_no_reply_input
            assign sw_tready[NS] = 1'b0;
        end
    endgenerate

    // Switch output into the output FIFO
    wire        x_tvalid, x_tready, x_tlast;
    wire [63:0] x_tdata;
    wire [7:0]  x_tkeep;

    // axis_switch_0: NUM_SI inputs to one output
    txc_switch u_switch (
        .aclk(clk),
        .aresetn(aresetn),
        .s_axis_tvalid(s_tvalid),
        .s_axis_tready(s_tready),
        .s_axis_tdata(s_tdata),
        .s_axis_tkeep(s_tkeep),
        .s_axis_tlast(s_tlast),
        .m_axis_tvalid(x_tvalid),
        .m_axis_tready(x_tready),
        .m_axis_tdata(x_tdata),
        .m_axis_tkeep(x_tkeep),
        .m_axis_tlast(x_tlast),
        .s_req_suppress({NUM_SI{1'b0}}),
        .s_decode_err()
    );

    // Output FIFO (axis_data_fifo_0) to the MAC model
    wire        o_tvalid, o_tlast;
    reg         mac_tready = 1'b0;
    wire [63:0] o_tdata;
    wire [7:0]  o_tkeep;

    txc_out_fifo u_out_fifo (
        .s_axis_aresetn(aresetn),
        .s_axis_aclk(clk),
        .s_axis_tvalid(x_tvalid),
        .s_axis_tready(x_tready),
        .s_axis_tdata(x_tdata),
        .s_axis_tkeep(x_tkeep),
        .s_axis_tlast(x_tlast),
        .m_axis_tvalid(o_tvalid),
        .m_axis_tready(mac_tready),
        .m_axis_tdata(o_tdata),
        .m_axis_tkeep(o_tkeep),
        .m_axis_tlast(o_tlast)
    );

    // T5: output FIFO occupancy and peak, in beats
    integer out_occ = 0;
    integer out_occ_max = 0;
    always @(posedge clk) begin
        if (x_tvalid && x_tready) out_occ = out_occ + 1;
        if (o_tvalid && mac_tready) out_occ = out_occ - 1;
        if (out_occ > out_occ_max) out_occ_max = out_occ;
    end

    // ------------------------------------------------------------------
    // MAC model and monitor
    // ------------------------------------------------------------------
    // MAC-side frame state, per-source counters, link use (T5) and a
    // signature of the data frame order
    integer ifg = 0;
    integer ifg_n;
    reg     in_frame = 1'b0;
    integer cur_src, cur_frame, cur_beat;
    integer frames_out  [0:NSRC-1];
    integer next_expect [0:NSRC-1];
    integer errors = 0;
    integer gaps = 0;
    integer beats_out = 0;
    integer beats_in_window = 0;
    integer data_beats_in_window = 0;
    reg [31:0] signature = 32'h811C9DC5;
    integer k;

    initial begin
        for (k = 0; k < NSRC; k = k + 1) begin
            frames_out[k] = 0;
            next_expect[k] = 0;
        end
    end

    // Count an error; in SELFTEST it is reported as the detected fault
    task automatic fail(input [8*96-1:0] msg);
        begin
            errors = errors + 1;
            if (SELFTEST != 0)
                $display("TX_CHAIN_SELFTEST_DETECTED %0s (cycle %0d)", msg, cycle);
            else if (errors <= 20)
                $display("FAIL: %0s (cycle %0d)", msg, cycle);
        end
    endtask

    // Self-test: flip one bit of one beat as the monitor sees it.
    wire [63:0] mon_tdata = o_tdata ^ ((SELFTEST != 0 && beats_out == 20000)
                                       ? 64'h0000_0100_0000_0000 : 64'd0);

    // MAC: accept beats when not in the gap after a frame or a random stall.
    // Monitor each accepted beat: identify the frame on its first beat,
    // then check data, tlast and tkeep (T1) and count gaps (T2).
    always @(posedge clk) begin
        if (!aresetn) begin
            mac_tready <= 1'b0;
            ifg = 0;
        end else begin
            if (o_tvalid && mac_tready) begin
                beats_out = beats_out + 1;
                if (traffic) begin
                    beats_in_window = beats_in_window + 1;
                    if (!in_frame ? (o_tdata[63:56] != 8'h4D && o_tdata[55:48] < NS) : (cur_src < NS))
                        data_beats_in_window = data_beats_in_window + 1;
                end
                if (!in_frame && HANDLER && o_tdata[63:56] == 8'h4D) begin
                    // frame from the handler (source MAC byte 1 in lane 7):
                    // a reply, or an ARP request (broadcast destination);
                    // its bytes are checked by the handler's own testbench
                    cur_req = (o_tdata[47:0] == 48'hFFFF_FFFF_FFFF);
                    cur_src = NS;
                    cur_frame = 0;
                    cur_beat = 0;
                    in_frame = 1'b1;
                end else if (!in_frame) begin
                    // Data frame: source and frame number from the first
                    // beat, in order per source
                    cur_src = o_tdata[55:48];
                    cur_frame = o_tdata[47:32];
                    cur_beat = 0;
                    if (cur_src >= NSRC || (cur_src == NS && NUM_SI != 5)) begin
                        fail("T1 frame from an unknown source");
                        cur_src = 0;
                    end else if (cur_frame != (next_expect[cur_src] & 16'hFFFF)) begin
                        fail("T1 frame out of order or missing");
                    end
                    next_expect[cur_src] = cur_frame + 1;
                    in_frame = 1'b1;
                end
                // T1: contents (data frames only), tlast and tkeep; a handler
                // ARP request is 60 bytes (eight beats, last tkeep 0x0F)
                if (!(HANDLER && cur_src == NS) && mon_tdata !== beat_data(cur_src, cur_frame, cur_beat))
                    fail("T1 data mismatch");
                if ((cur_beat == ((cur_src == NS && cur_req) ? 8 : frame_beats(cur_src)) - 1) !== o_tlast)
                    fail("T1 tlast at the wrong beat");
                if (o_tkeep !== ((cur_beat == ((cur_src == NS && cur_req) ? 8 : frame_beats(cur_src)) - 1)
                                 ? ((cur_src == NS && cur_req) ? 8'h0F : last_keep(cur_src)) : 8'hFF))
                    fail("T1 tkeep mismatch");
                cur_beat = cur_beat + 1;
                // End of frame: count it; data frames update the signature
                if (o_tlast) begin
                    if (cur_src == NS && cur_req) requests_out = requests_out + 1;
                    frames_out[cur_src] = frames_out[cur_src] + 1;
                    if (cur_src < NS)
                        signature = (signature ^ {cur_src[7:0], 8'h00, cur_frame[15:0]})
                                    * 32'h01000193;
                    in_frame = 1'b0;
                end
            end else if (in_frame && !o_tvalid) begin
                gaps = gaps + 1;
                if (gaps <= 5) fail("T2 tvalid gap inside a frame at the MAC");
            end
            // tready: low for MAC_IFG cycles after each frame, plus optional
            // random stalls.
            ifg_n = ifg;
            if (ifg_n > 0) ifg_n = ifg_n - 1;
            if (o_tvalid && mac_tready && o_tlast) ifg_n = MAC_IFG;
            ifg = ifg_n;
            mac_tready <= (ifg_n == 0)
                          && !(MAC_RAND_STALL_PCT > 0
                               && ($urandom % 100) < MAC_RAND_STALL_PCT);
        end
    end

    // ------------------------------------------------------------------
    // Sequence and verdict
    // ------------------------------------------------------------------
    integer s, total_push, total_over, drain, done;
    integer link_pct_x10, data_pct_x10;
    initial begin
        $display("TX_CHAIN_CONFIG NUM_SI=%0d REPLY_MODE=%0d SEED=%0d TRAFFIC_US=%0d MAC_RAND_STALL_PCT=%0d ALIGNED=%0d",
                 NUM_SI, REPLY_MODE, SEED, TRAFFIC_US, MAC_RAND_STALL_PCT, ALIGNED);
        // Reset, then TRAFFIC_US of traffic
        repeat (32) @(posedge clk);
        aresetn = 1'b1;
        repeat (64) @(posedge clk);
        traffic = 1'b1;
        repeat (TRAFFIC_CYCLES) @(posedge clk);
        traffic = 1'b0;
        // Drain: wait until every started frame has left the MAC side.
        drain = 0;
        done = 0;
        while (!done && drain < 200000) begin
            @(posedge clk);
            drain = drain + 1;
            done = 1;
            for (s = 0; s < NSRC; s = s + 1)
                if (src_tvalid[s] || (!(HANDLER && s == NS) && frames_out[s] != frames_in[s])) done = 0;
            if (HANDLER && (sw_tvalid[NS] || frames_out[NS] != handler_replies + handler_requests)) done = 0;
        end

        // Totals and link use over the traffic window
        total_push = 0;
        total_over = 0;
        for (s = 0; s < NSRC; s = s + 1) begin
            total_push = total_push + push_back[s];
            total_over = total_over + overruns[s];
        end
        link_pct_x10 = (beats_in_window * 1000) / TRAFFIC_CYCLES;
        data_pct_x10 = (data_beats_in_window * 1000) / TRAFFIC_CYCLES;

        // Report (T5) and the data frame order signature
        $display("TX_CHAIN_RESULT frames_in=%0d,%0d,%0d,%0d,%0d frames_out=%0d,%0d,%0d,%0d,%0d",
                 frames_in[0], frames_in[1], frames_in[2], frames_in[3], frames_in[4],
                 frames_out[0], frames_out[1], frames_out[2], frames_out[3], frames_out[4]);
        $display("TX_CHAIN_RESULT stream_fifo_max_beats=%0d,%0d,%0d,%0d out_fifo_max_beats=%0d (depth 8192)",
                 occ_max[0], occ_max[1], occ_max[2], occ_max[3], out_occ_max);
        $display("TX_CHAIN_RESULT link_use=%0d.%0d%% data_use=%0d.%0d%% (beats accepted per cycle)",
                 link_pct_x10 / 10, link_pct_x10 % 10, data_pct_x10 / 10, data_pct_x10 % 10);
        $display("TX_CHAIN_RESULT push_back_cycles=%0d overruns=%0d gaps=%0d reply_wait_max=%0d (limit %0d)",
                 total_push, total_over, gaps, reply_wait_max, T6_LIMIT);
        $display("TX_CHAIN_SIGNATURE %08h", signature);

        // Verdict
        if (!done) fail("T4 chain did not drain");
        for (s = 0; s < NSRC; s = s + 1)
            if (!(HANDLER && s == NS) && frames_out[s] != frames_in[s])
                fail("T4 frames out differ from frames in");
        if (HANDLER) begin
            $display("TX_CHAIN_RESULT handler pings_sent=%0d replies=%0d dropped_busy=%0d replies_at_mac=%0d arp_requests=%0d requests_at_mac=%0d",
                     pings_sent, handler_replies, handler_drops, frames_out[NS] - requests_out,
                     handler_requests, requests_out);
            if (frames_out[NS] - requests_out != handler_replies) fail("T4 handler replies at the MAC differ from its counter");
            if (requests_out != handler_requests) fail("T4 handler ARP requests at the MAC differ from its counter");
            if (requests_out == 0) fail("T4 the handler sent no ARP request");
            if (handler_replies == 0) fail("T6 the handler sent no replies");
        end
        // The saturated source is a bound no host reaches: the real handler
        // holds one reply at a time and the round-robin switch passes it
        // once per scan, so it is checked in REPLY_MODE 1. With the
        // saturated source T3 push-back is reported, not failed
        // (docs/known_bugs.md KB-2); every other check holds.
        if (total_push != 0 && NUM_SI == 5 && REPLY_MODE == 2)
            $display("TX_CHAIN_LIMIT T3 saturated replies push back on the streams: %0d cycles",
                     total_push);
        else if (total_push != 0)
            fail("T3 a stream FIFO pushed back on its source");
        if (total_over != 0) fail("T3 a stream frame was due while the previous was sending");
        // T4: every stream sent its rate's frame count, less one
        for (s = 0; s < NS; s = s + 1)
            if (frames_in[s] < (TRAFFIC_CYCLES / STREAM_PERIOD) - 1)
                fail("T4 a stream sent fewer frames than its rate allows");
        if (NUM_SI == 5 && REPLY_MODE == 2 && frames_in[NS] == 0)
            fail("T6 saturated mode sent no replies");
        if (reply_wait_max > T6_LIMIT) fail("T6 a reply waited too long");

        // Run result: with SELFTEST the run passes only if a fault was caught
        if (SELFTEST != 0) begin
            if (errors > 0) $display("TX_CHAIN_RUN_PASS");
            else $display("FAIL: self-test fault was not detected");
        end else if (errors == 0) begin
            $display("TX_CHAIN_RUN_PASS");
        end else begin
            $display("TX_CHAIN_RUN_FAILED errors=%0d", errors);
        end
        $finish;
    end
endmodule

`default_nettype wire

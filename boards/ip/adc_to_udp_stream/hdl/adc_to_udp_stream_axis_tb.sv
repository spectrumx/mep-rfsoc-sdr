///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_axis_tb.sv
//
// Self-checking AXIS-focused scaffold for adc_to_udp_stream.
// This testbench is separate from check_udp_packet_tb.sv so the original
// packet-byte checker can remain the manual golden steady-state regression.
//
// Drives S01 with fixed and pseudo-random TVALID bubbles and stalls M00
// TREADY in the Ethernet/IP/UDP header, radio header, payload and final beat
// of packets 1 and 2; packet 3 uses a sink that raises TREADY only after
// TVALID. Checks that a stalled M00 beat stays stable, TKEEP and TUSER on
// every beat, the packet length, and that packets 1-3 carry contiguous
// accepted S01 samples at a constant offset. Prints
// ADC_TO_UDP_STREAM_AXIS_PASS on success; run by
// sim_adc_to_udp_stream_axis.bash.
//
// DST_MODE (addresses on the src_mac .. dst_valid ports):
//   0  resolved throughout: every packet carries address set A
//   1  dst_valid low when the second packet's header is built: that packet
//      is not sent, DROPPED_NO_DST counts 1, and the next packet is whole
//      and continues the samples exactly one packet later
//   2  the address ports change to set B in the middle of the second
//      packet: that packet still carries set A, the next ones set B
// Every packet's addresses and IPv4 header checksum are checked.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream_axis_tb;

    // DUT parameters
    parameter integer C_S00_AXI_DATA_WIDTH = 32;
    parameter integer C_S00_AXI_ADDR_WIDTH = 7;
    parameter integer C_S01_AXIS_TDATA_WIDTH = 64;
    parameter integer C_M00_AXIS_TDATA_WIDTH = 64;
    parameter integer C_M00_AXIS_TKEEP_WIDTH = 8;
    parameter integer UDP_PORT = 60133;
    // Address scenario on the src_mac .. dst_valid ports (see the header)
    parameter integer DST_MODE = 0;

    // Stimulus length and expected packet layout
    localparam integer NUM_INPUT_BEATS = 6144;
    localparam integer WORDS_PER_PACKET = 4096;
    localparam integer EXPECTED_PKT_BYTES = 8298;
    localparam integer EXPECTED_PAYLOAD_BYTES = 8192;
    localparam integer PAYLOAD_BYTE_OFFSET = 106;

    // S00 AXI4-Lite signals
    reg s00_axi_aclk;
    reg s00_axi_aresetn;
    reg [C_S00_AXI_ADDR_WIDTH-1:0] s00_axi_awaddr;
    reg [2:0] s00_axi_awprot;
    reg s00_axi_awvalid;
    wire s00_axi_awready;
    reg [C_S00_AXI_DATA_WIDTH-1:0] s00_axi_wdata;
    reg [(C_S00_AXI_DATA_WIDTH/8)-1:0] s00_axi_wstrb;
    reg s00_axi_wvalid;
    wire s00_axi_wready;
    wire [1:0] s00_axi_bresp;
    wire s00_axi_bvalid;
    reg s00_axi_bready;
    reg [C_S00_AXI_ADDR_WIDTH-1:0] s00_axi_araddr;
    reg [2:0] s00_axi_arprot;
    reg s00_axi_arvalid;
    wire s00_axi_arready;
    wire [C_S00_AXI_DATA_WIDTH-1:0] s00_axi_rdata;
    wire [1:0] s00_axi_rresp;
    wire s00_axi_rvalid;
    reg s00_axi_rready;

    // S01 AXIS signals
    reg s01_axis_aclk;
    reg s01_axis_aresetn;
    reg s01_axis_tvalid;
    reg [C_S01_AXIS_TDATA_WIDTH-1:0] s01_axis_tdata;
    wire s01_axis_tready;

    // M00 AXIS signals
    reg m00_axis_aclk;
    reg m00_axis_aresetn;
    wire m00_axis_tvalid;
    wire [C_M00_AXIS_TDATA_WIDTH-1:0] m00_axis_tdata;
    wire [C_M00_AXIS_TKEEP_WIDTH-1:0] m00_axis_tkeep;
    wire m00_axis_tuser;
    wire m00_axis_tlast;
    reg m00_axis_tready;

    // Address sets A and B.
    localparam [47:0] SRC_MAC_A = 48'h024D_4550_0001, DST_MAC_A = 48'h0C42_A1B2_C3D4;
    localparam [31:0] SRC_IP_A = 32'hC0A8_0463, DST_IP_A = 32'hC0A8_0401;
    localparam [47:0] SRC_MAC_B = 48'h024D_4550_0001, DST_MAC_B = 48'h0C42_A1B2_C3D5;
    localparam [31:0] SRC_IP_B = 32'hC0A8_0462, DST_IP_B = 32'hC0A8_0402;
    // Address port drivers; mode 1 holds dst_valid low after the first
    // header is built, through the build of the second
    reg [47:0] src_mac_p = SRC_MAC_A, dst_mac_p = DST_MAC_A;
    reg [31:0] src_ip_p = SRC_IP_A, dst_ip_p = DST_IP_A;
    reg        set_b = 1'b0;
    integer    upd_count = 0;       // packet headers built, from time zero
    wire       dst_valid_p = !(DST_MODE == 1 && upd_count == 1);

    // DUT instance (PPS input tied high)
    adc_to_udp_stream #(
        .C_S00_AXI_DATA_WIDTH(C_S00_AXI_DATA_WIDTH),
        .C_S00_AXI_ADDR_WIDTH(C_S00_AXI_ADDR_WIDTH),
        .C_S01_AXIS_TDATA_WIDTH(C_S01_AXIS_TDATA_WIDTH),
        .C_M00_AXIS_TDATA_WIDTH(C_M00_AXIS_TDATA_WIDTH),
        .C_M00_AXIS_TKEEP_WIDTH(C_M00_AXIS_TKEEP_WIDTH),
        .UDP_PORT(UDP_PORT)
    ) dut (
        .s00_axi_aclk(s00_axi_aclk),
        .s00_axi_aresetn(s00_axi_aresetn),
        .s00_axi_awaddr(s00_axi_awaddr),
        .s00_axi_awprot(s00_axi_awprot),
        .s00_axi_awvalid(s00_axi_awvalid),
        .s00_axi_awready(s00_axi_awready),
        .s00_axi_wdata(s00_axi_wdata),
        .s00_axi_wstrb(s00_axi_wstrb),
        .s00_axi_wvalid(s00_axi_wvalid),
        .s00_axi_wready(s00_axi_wready),
        .s00_axi_bresp(s00_axi_bresp),
        .s00_axi_bvalid(s00_axi_bvalid),
        .s00_axi_bready(s00_axi_bready),
        .s00_axi_araddr(s00_axi_araddr),
        .s00_axi_arprot(s00_axi_arprot),
        .s00_axi_arvalid(s00_axi_arvalid),
        .s00_axi_arready(s00_axi_arready),
        .s00_axi_rdata(s00_axi_rdata),
        .s00_axi_rresp(s00_axi_rresp),
        .s00_axi_rvalid(s00_axi_rvalid),
        .s00_axi_rready(s00_axi_rready),
        .s01_axis_aclk(s01_axis_aclk),
        .s01_axis_aresetn(s01_axis_aresetn),
        .s01_axis_tvalid(s01_axis_tvalid),
        .s01_axis_tdata(s01_axis_tdata),
        .s01_axis_tready(s01_axis_tready),
        .m00_axis_aclk(m00_axis_aclk),
        .m00_axis_aresetn(m00_axis_aresetn),
        .m00_axis_tvalid(m00_axis_tvalid),
        .m00_axis_tdata(m00_axis_tdata),
        .m00_axis_tkeep(m00_axis_tkeep),
        .m00_axis_tuser(m00_axis_tuser),
        .m00_axis_tlast(m00_axis_tlast),
        .m00_axis_tready(m00_axis_tready),
        // Header addresses from the DST_MODE drivers
        .src_mac(src_mac_p),
        .src_ip(src_ip_p),
        .dst_ip(dst_ip_p),
        .dst_mac(dst_mac_p),
        .dst_valid(dst_valid_p),
        .pps_comp(1'b1)
    );

    // Clock generation: S00 156.25 MHz
    initial begin
        s00_axi_aclk = 1'b0;
        forever #3.2ns s00_axi_aclk = ~s00_axi_aclk;
    end

    // Clock generation: S01 38.4 MHz
    initial begin
        s01_axis_aclk = 1'b0;
        forever #13.02ns s01_axis_aclk = ~s01_axis_aclk;
    end

    // Clock generation: M00 156.25 MHz
    initial begin
        m00_axis_aclk = 1'b0;
        forever #3.2ns m00_axis_aclk = ~m00_axis_aclk;
    end

    // Reset generation: release all resets after 20 ns
    initial begin
        s00_axi_aresetn = 1'b0;
        s01_axis_aresetn = 1'b0;
        m00_axis_aresetn = 1'b0;
        #20ns;
        s00_axi_aresetn = 1'b1;
        m00_axis_aresetn = 1'b1;
        s01_axis_aresetn = 1'b1;
    end

    // M00 beat capture, packet bytes and accepted S01 samples
    reg [63:0] tdata_collected [0:2047];
    reg [7:0] tkeep_collected [0:2047];
    reg [7:0] pkt_byte_stream [0:16383];
    reg [15:0] accepted_sample_words [0:(NUM_INPUT_BEATS*4)-1];
    // Monitor counters, stall bookkeeping and S01 bubble statistics
    integer beat_count;
    integer pkt_byte_count;
    integer packet_index;
    integer drive_sample_count;
    integer accepted_sample_count;
    integer accepted_s01_beats;
    integer completed_m00_beats;
    integer verified_packets;
    integer protocol_failures;
    integer byte_check_failures;
    integer input_done;
    integer test_done;
    integer m00_stall_cycles_remaining;
    integer header_stall_done;
    integer radio_stall_done;
    integer payload_stall_done;
    integer final_stall_done;
    integer payload_start_delta;
    integer s01_hold_cycles;
    integer s01_hold_events;
    integer s01_bubble_cycles;
    integer s01_bubble_events;

    // M00 outputs from the previous cycle, for the stall stability check
    reg prev_m00_tvalid;
    reg prev_m00_tready;
    reg [63:0] prev_m00_tdata;
    reg [7:0] prev_m00_tkeep;
    reg prev_m00_tlast;
    reg prev_m00_tuser;

    // Initialize DUT inputs and stimulus counters
    initial begin
        s00_axi_awaddr = {C_S00_AXI_ADDR_WIDTH{1'b0}};
        s00_axi_awprot = 3'h0;
        s00_axi_awvalid = 1'b0;
        s00_axi_wdata = {C_S00_AXI_DATA_WIDTH{1'b0}};
        s00_axi_wstrb = {(C_S00_AXI_DATA_WIDTH/8){1'b0}};
        s00_axi_wvalid = 1'b0;
        s00_axi_bready = 1'b1;
        s00_axi_araddr = {C_S00_AXI_ADDR_WIDTH{1'b0}};
        s00_axi_arprot = 3'h0;
        s00_axi_arvalid = 1'b0;
        s00_axi_rready = 1'b1;
        s01_axis_tvalid = 1'b0;
        s01_axis_tdata = {C_S01_AXIS_TDATA_WIDTH{1'b0}};
        m00_axis_tready = 1'b1;
        drive_sample_count = 0;
        accepted_sample_count = 0;
        accepted_s01_beats = 0;
        input_done = 0;
        test_done = 0;
    end

    // S00 AXI-Lite setup: match check_udp_packet_tb.sv (run in parallel with S01 driver)
    initial begin
        #100ns;
        s00_axi_awaddr  = 7'h00;
        s00_axi_wdata   = 32'h0;
        s00_axi_wstrb   = 4'hF;
        s00_axi_awvalid = 1'b1;
        s00_axi_wvalid  = 1'b1;
        @(posedge s00_axi_aclk);
        @(posedge s00_axi_aclk);
        s00_axi_awvalid = 1'b0;
        s00_axi_wvalid  = 1'b0;
    end

    // S01 driver: match check_udp_packet_tb.sv timing and data pattern
    initial begin
        s01_axis_tvalid = 1'b0;
        s01_axis_tdata  = 64'h0;
        @(posedge m00_axis_aresetn);
        #100ns;
        drive_sample_count = 0;
        accepted_sample_count = 0;
        drive_s01_deterministic_bubbles(NUM_INPUT_BEATS);
        input_done = 1;
    end

    // Watchdog: fail if the test has not finished after 1 ms
    initial begin
        #1ms;
        if (!test_done) begin
            $display("FAIL: AXIS scaffold timeout: verified_packets=%0d protocol_failures=%0d byte_check_failures=%0d",
                     verified_packets, protocol_failures, byte_check_failures);
            $finish;
        end
    end

    // AXI4-Lite write helper (not used by the current test flow)
    task automatic axi_write;
        input [C_S00_AXI_ADDR_WIDTH-1:0] addr;
        input [31:0] data;
        input [3:0] strb;
        begin
            @(posedge s00_axi_aclk);
            s00_axi_awaddr = addr;
            s00_axi_awvalid = 1'b1;
            s00_axi_wdata = data;
            s00_axi_wstrb = strb;
            s00_axi_wvalid = 1'b1;
            s00_axi_bready = 1'b1;

            while (s00_axi_awvalid || s00_axi_wvalid) begin
                @(posedge s00_axi_aclk);
                if (s00_axi_awvalid && s00_axi_awready) begin
                    s00_axi_awvalid = 1'b0;
                end
                if (s00_axi_wvalid && s00_axi_wready) begin
                    s00_axi_wvalid = 1'b0;
                end
            end

            while (!s00_axi_bvalid) begin
                @(posedge s00_axi_aclk);
            end
            @(posedge s00_axi_aclk);
            s00_axi_bready = 1'b0;
        end
    endtask

    // Build the next four-sample S01 word and advance the sample count
    task automatic next_s01_word;
        output [63:0] word;
        reg [15:0] s1;
        reg [15:0] s2;
        reg [15:0] s3;
        reg [15:0] s4;
        begin
            s1 = drive_sample_count[15:0];
            s2 = drive_sample_count[15:0] + 16'd1;
            s3 = drive_sample_count[15:0] + 16'd2;
            s4 = drive_sample_count[15:0] + 16'd3;
            word = {s4, s3, s2, s1};
            drive_sample_count = drive_sample_count + 4;
        end
    endtask

    // Build the next four-sample S01 word without advancing the count
    task automatic make_s01_word;
        output [63:0] word;
        reg [15:0] s1;
        reg [15:0] s2;
        reg [15:0] s3;
        reg [15:0] s4;
        begin
            s1 = drive_sample_count[15:0];
            s2 = drive_sample_count[15:0] + 16'd1;
            s3 = drive_sample_count[15:0] + 16'd2;
            s4 = drive_sample_count[15:0] + 16'd3;
            word = {s4, s3, s2, s1};
        end
    endtask

    // Record an accepted S01 beat's four samples for payload checking
    task automatic record_accepted_s01_word;
        input [63:0] word;
        begin
            accepted_sample_words[accepted_sample_count + 0] = word[15:0];
            accepted_sample_words[accepted_sample_count + 1] = word[31:16];
            accepted_sample_words[accepted_sample_count + 2] = word[47:32];
            accepted_sample_words[accepted_sample_count + 3] = word[63:48];
            accepted_sample_count = accepted_sample_count + 4;
            accepted_s01_beats = accepted_s01_beats + 1;
        end
    endtask

    // Hold S01 TVALID low for the given number of cycles
    task automatic insert_s01_bubble;
        input integer cycles;
        input [8*48-1:0] label;
        integer gap;
        begin
            s01_axis_tvalid = 1'b0;
            s01_bubble_events = s01_bubble_events + 1;
            s01_bubble_cycles = s01_bubble_cycles + cycles;
            $display("[AXIS] Starting S01 TVALID bubble after accepted_beats=%0d location=%0s cycles=%0d time=%0t",
                     accepted_s01_beats, label, cycles, $time);
            for (gap = 0; gap < cycles; gap = gap + 1) begin
                @(posedge s01_axis_aclk);
            end
        end
    endtask

    // Pseudo-random bubble selector: hashes the beat index; active only
    // after beat 1200 and before the last 16 beats
    function automatic should_insert_prbs_bubble;
        input integer sent;
        reg [31:0] mixed;
        begin
            mixed = (sent * 32'd1103515245) + 32'd12345;
            should_insert_prbs_bubble = (sent > 1200) && (sent < (NUM_INPUT_BEATS - 16)) && (mixed[7:0] == 8'h5A);
        end
    endfunction

    // Present one S01 beat, wait for TREADY, then record it as accepted
    task automatic drive_s01_accepted_word;
        reg [63:0] word;
        integer held_cycles;
        begin
            make_s01_word(word);
            s01_axis_tdata = word;
            s01_axis_tvalid = 1'b1;
            held_cycles = 0;
            do begin
                @(posedge s01_axis_aclk);
                if (!s01_axis_tready) begin
                    held_cycles = held_cycles + 1;
                end
            end while (!s01_axis_tready);
            if (held_cycles > 0) begin
                s01_hold_events = s01_hold_events + 1;
                s01_hold_cycles = s01_hold_cycles + held_cycles;
            end
            record_accepted_s01_word(word);
            drive_sample_count = drive_sample_count + 4;
        end
    endtask

    // Main S01 stimulus: bubbles at fixed beats around the first FIFO
    // boundary, plus pseudo-random bubbles later in the stream
    task automatic drive_s01_deterministic_bubbles;
        input integer beats;
        integer sent;
        begin
            sent = 0;
            while (sent < beats) begin
                if (sent == 37) begin
                    insert_s01_bubble(3, "before first packet fill");
                end
                if (sent == 1023) begin
                    insert_s01_bubble(2, "before first FIFO boundary");
                end
                if (sent == 1024) begin
                    insert_s01_bubble(3, "after first FIFO boundary");
                end
                if (should_insert_prbs_bubble(sent)) begin
                    insert_s01_bubble(1 + (sent % 3), "deterministic pseudo-random");
                end
                drive_s01_accepted_word();
                sent = sent + 1;
            end
            @(posedge s01_axis_aclk);
            s01_axis_tvalid = 1'b0;
        end
    endtask

    // The S01 drivers below are not used by the current test flow.

    // Continuous TVALID; the next word is loaded after each TREADY
    task automatic drive_s01_continuous;
        input integer beats;
        integer sent;
        reg [63:0] word;
        begin
            sent = 0;
            next_s01_word(word);
            s01_axis_tdata = word;
            s01_axis_tvalid = 1'b1;
            while (sent < beats) begin
                @(posedge s01_axis_aclk);
                if (s01_axis_tready) begin
                    accepted_s01_beats = accepted_s01_beats + 1;
                    sent = sent + 1;
                    if (sent < beats) begin
                        next_s01_word(word);
                        s01_axis_tdata = word;
                    end
                end
            end
            s01_axis_tvalid = 1'b0;
        end
    endtask

    // Continuous TVALID; the sample count advances only on TREADY
    task automatic drive_s01_continuous_v2;
        // Matches check_udp_packet_tb.sv data driving exactly.
        input integer beats;
        integer i;
        reg [15:0] s1;
        reg [15:0] s2;
        reg [15:0] s3;
        reg [15:0] s4;
        begin
            for (i = 0; i < beats; i = i + 1) begin
                @(posedge s01_axis_aclk);
                s1 = drive_sample_count[15:0];
                s2 = drive_sample_count[15:0] + 16'd1;
                s3 = drive_sample_count[15:0] + 16'd2;
                s4 = drive_sample_count[15:0] + 16'd3;
                s01_axis_tdata = {s4, s3, s2, s1};
                s01_axis_tvalid = 1'b1;
                if (s01_axis_tready) begin
                    accepted_s01_beats = accepted_s01_beats + 1;
                    drive_sample_count = drive_sample_count + 4;
                end
            end
            @(posedge s01_axis_aclk);
            s01_axis_tvalid = 1'b0;
        end
    endtask

    // Drop TVALID for bubble_cycles every bubble_period beats
    task automatic drive_s01_with_bubbles;
        input integer beats;
        input integer bubble_period;
        input integer bubble_cycles;
        integer sent;
        integer gap;
        reg [63:0] word;
        begin
            sent = 0;
            while (sent < beats) begin
                if ((bubble_period > 0) && (sent > 0) && ((sent % bubble_period) == 0)) begin
                    s01_axis_tvalid = 1'b0;
                    for (gap = 0; gap < bubble_cycles; gap = gap + 1) begin
                        @(posedge s01_axis_aclk);
                    end
                end
                next_s01_word(word);
                drive_s01_hold_until_ready(word);
                sent = sent + 1;
            end
        end
    endtask

    // Present one beat, hold it until TREADY, then drop TVALID
    task automatic drive_s01_hold_until_ready;
        input [63:0] word;
        begin
            s01_axis_tdata = word;
            s01_axis_tvalid = 1'b1;
            do begin
                @(posedge s01_axis_aclk);
            end while (!s01_axis_tready);
            accepted_s01_beats = accepted_s01_beats + 1;
            s01_axis_tvalid = 1'b0;
        end
    endtask

    // Initialize monitor and stall state
    initial begin
        beat_count = 0;
        pkt_byte_count = 0;
        packet_index = 0;
        completed_m00_beats = 0;
        verified_packets = 0;
        protocol_failures = 0;
        byte_check_failures = 0;
        prev_m00_tvalid = 1'b0;
        prev_m00_tready = 1'b0;
        prev_m00_tdata = 64'h0;
        prev_m00_tkeep = 8'h0;
        prev_m00_tlast = 1'b0;
        prev_m00_tuser = 1'b0;
        m00_stall_cycles_remaining = 0;
        header_stall_done = 0;
        radio_stall_done = 0;
        payload_stall_done = 0;
        final_stall_done = 0;
        payload_start_delta = -1;
        s01_hold_cycles = 0;
        s01_hold_events = 0;
        s01_bubble_cycles = 0;
        s01_bubble_events = 0;
    end

    // Index of the first accepted S01 sample equal to sample_word, or -1
    function automatic integer find_accepted_sample_index;
        input [15:0] sample_word;
        integer sample_index;
        begin
            find_accepted_sample_index = -1;
            for (sample_index = 0; sample_index < accepted_sample_count; sample_index = sample_index + 1) begin
                if ((find_accepted_sample_index < 0) && (accepted_sample_words[sample_index] == sample_word)) begin
                    find_accepted_sample_index = sample_index;
                end
            end
        end
    endfunction

    // M00 TREADY driver: one-shot stalls at fixed beats of packets 1 and 2,
    // TVALID-first sink for packet 3
    always @(posedge m00_axis_aclk or negedge m00_axis_aresetn) begin
        if (!m00_axis_aresetn) begin
            m00_axis_tready <= 1'b1;
            m00_stall_cycles_remaining <= 0;
            header_stall_done <= 0;
            radio_stall_done <= 0;
            payload_stall_done <= 0;
            final_stall_done <= 0;
        end else if (m00_stall_cycles_remaining > 0) begin
            m00_stall_cycles_remaining <= m00_stall_cycles_remaining - 1;
            if (m00_stall_cycles_remaining == 1) begin
                m00_axis_tready <= 1'b1;
            end
        end else begin
            // Packet 3 uses a TVALID-first sink: TREADY only follows an
            // observed TVALID. AXI4-Stream requires the master not to wait
            // for TREADY before asserting TVALID, so this must not deadlock.
            m00_axis_tready <= (packet_index == 3) ? m00_axis_tvalid : 1'b1;
            if (!header_stall_done && (packet_index == 1) && (beat_count == 2)) begin
                header_stall_done <= 1;
                start_m00_stall("Ethernet/IP/UDP header", 4);
            end else if (!radio_stall_done && (packet_index == 1) && (beat_count == 8)) begin
                radio_stall_done <= 1;
                start_m00_stall("radio header", 4);
            end else if (!payload_stall_done && (packet_index == 2) && (beat_count == 20)) begin
                payload_stall_done <= 1;
                start_m00_stall("payload", 5);
            end else if (!final_stall_done && (packet_index == 2) && (beat_count == 1037)) begin
                final_stall_done <= 1;
                start_m00_stall("final transfer", 4);
            end
        end
    end

    // Drop M00 TREADY for the given number of cycles and log the stall
    task automatic start_m00_stall;
        input [8*32-1:0] label;
        input integer cycles;
        begin
            m00_axis_tready <= 1'b0;
            m00_stall_cycles_remaining <= cycles;
            $display("[AXIS] Starting M00 TREADY stall at packet=%0d beat=%0d location=%0s cycles=%0d time=%0t",
                     packet_index, beat_count, label, cycles, $time);
        end
    endtask

    // M00 monitor: check stalled-beat stability and TKEEP/TUSER, collect
    // beats, and verify packets 1-3 on TLAST
    always @(posedge m00_axis_aclk) begin
        if (!m00_axis_aresetn) begin
            beat_count <= 0;
            pkt_byte_count <= 0;
            packet_index <= 0;
            completed_m00_beats <= 0;
            prev_m00_tvalid <= 1'b0;
            prev_m00_tready <= 1'b0;
            prev_m00_tdata <= 64'h0;
            prev_m00_tkeep <= 8'h0;
            prev_m00_tlast <= 1'b0;
            prev_m00_tuser <= 1'b0;
        end else begin
            check_m00_stability();

            if (m00_axis_tvalid && m00_axis_tready) begin
                completed_m00_beats = completed_m00_beats + 1;
                tdata_collected[beat_count] = m00_axis_tdata;
                tkeep_collected[beat_count] = m00_axis_tkeep;

                if (m00_axis_tuser !== 1'b0) begin
                    protocol_failures = protocol_failures + 1;
                    $display("FAIL: M00 TUSER asserted at time %0t", $time);
                end
                if (m00_axis_tlast && (m00_axis_tkeep !== 8'h03)) begin
                    protocol_failures = protocol_failures + 1;
                    $display("FAIL: final M00 TKEEP expected 0x03, got 0x%02x at packet %0d",
                             m00_axis_tkeep, packet_index);
                end
                if (!m00_axis_tlast && (m00_axis_tkeep !== 8'hFF)) begin
                    protocol_failures = protocol_failures + 1;
                    $display("FAIL: non-final M00 TKEEP expected 0xff, got 0x%02x at packet %0d beat %0d",
                             m00_axis_tkeep, packet_index, beat_count);
                end

                if (m00_axis_tlast) begin
                    reconstruct_packet_bytes(beat_count);
                    check_addresses(packet_index);
                    if ((packet_index >= 1) && (packet_index <= 3)) begin
                        // mode 1: the second packet was not sent, so received
                        // packet n >= 1 is sent packet n + 1
                        verify_payload_packet(packet_index + ((DST_MODE == 1) ? 1 : 0));
                    end
                    packet_index = packet_index + 1;
                    beat_count <= 0;
                end else begin
                    beat_count <= beat_count + 1;
                end
            end

            prev_m00_tvalid <= m00_axis_tvalid;
            prev_m00_tready <= m00_axis_tready;
            prev_m00_tdata <= m00_axis_tdata;
            prev_m00_tkeep <= m00_axis_tkeep;
            prev_m00_tlast <= m00_axis_tlast;
            prev_m00_tuser <= m00_axis_tuser;
        end
    end

    // A beat held with TVALID high and TREADY low must keep TVALID, TDATA,
    // TKEEP, TLAST and TUSER unchanged on the next cycle
    task automatic check_m00_stability;
        begin
            if (prev_m00_tvalid && !prev_m00_tready) begin
                if ((m00_axis_tvalid !== prev_m00_tvalid) ||
                    (m00_axis_tdata !== prev_m00_tdata) ||
                    (m00_axis_tkeep !== prev_m00_tkeep) ||
                    (m00_axis_tlast !== prev_m00_tlast) ||
                    (m00_axis_tuser !== prev_m00_tuser)) begin
                    protocol_failures = protocol_failures + 1;
                    $display("FAIL: M00 changed while stalled at time %0t", $time);
                    $display("      prev valid=%0b data=0x%016x keep=0x%02x last=%0b user=%0b",
                             prev_m00_tvalid, prev_m00_tdata, prev_m00_tkeep,
                             prev_m00_tlast, prev_m00_tuser);
                    $display("      curr valid=%0b data=0x%016x keep=0x%02x last=%0b user=%0b",
                             m00_axis_tvalid, m00_axis_tdata, m00_axis_tkeep,
                             m00_axis_tlast, m00_axis_tuser);
                end
            end
        end
    endtask

    // Count headers built (drives dst_valid in mode 1) and switch the
    // address ports in mode 2
    always @(posedge m00_axis_aclk) begin
        if (dut.update_packet_m00 && m00_axis_aresetn && !dut.user_reset_m00)
            upd_count <= upd_count + 1;
        // mode 2: switch to set B in the middle of the second packet
        if (DST_MODE == 2 && !set_b && packet_index == 1 && beat_count == 300) begin
            set_b <= 1'b1;
            src_mac_p <= SRC_MAC_B; dst_mac_p <= DST_MAC_B;
            src_ip_p <= SRC_IP_B; dst_ip_p <= DST_IP_B;
        end
    end

    // Addresses and IPv4 header checksum of the received packet.
    task automatic check_addresses;
        input integer pkt;
        reg use_b;
        reg [47:0] em_src, em_dst;
        reg [31:0] ei_src, ei_dst;
        reg [31:0] sum;
        integer k;
        begin
            // Expected set: B from the third packet in mode 2, else A
            use_b = (DST_MODE == 2) && (pkt >= 2);
            em_src = use_b ? SRC_MAC_B : SRC_MAC_A;  em_dst = use_b ? DST_MAC_B : DST_MAC_A;
            ei_src = use_b ? SRC_IP_B : SRC_IP_A;    ei_dst = use_b ? DST_IP_B : DST_IP_A;
            if ({pkt_byte_stream[0], pkt_byte_stream[1], pkt_byte_stream[2],
                 pkt_byte_stream[3], pkt_byte_stream[4], pkt_byte_stream[5]} !== em_dst ||
                {pkt_byte_stream[6], pkt_byte_stream[7], pkt_byte_stream[8],
                 pkt_byte_stream[9], pkt_byte_stream[10], pkt_byte_stream[11]} !== em_src ||
                {pkt_byte_stream[26], pkt_byte_stream[27], pkt_byte_stream[28], pkt_byte_stream[29]} !== ei_src ||
                {pkt_byte_stream[30], pkt_byte_stream[31], pkt_byte_stream[32], pkt_byte_stream[33]} !== ei_dst) begin
                byte_check_failures = byte_check_failures + 1;
                $display("FAIL: packet %0d addresses differ from set %s", pkt, use_b ? "B" : "A");
            end
            // IPv4 header (bytes 14-33): the ones' complement sum, checksum
            // included, must be 0xFFFF
            sum = 0;
            for (k = 14; k < 34; k = k + 2)
                sum = sum + {pkt_byte_stream[k], pkt_byte_stream[k + 1]};
            while (sum[31:16] != 0) sum = sum[15:0] + sum[31:16];
            if (sum[15:0] !== 16'hFFFF) begin
                byte_check_failures = byte_check_failures + 1;
                $display("FAIL: packet %0d IPv4 header checksum invalid", pkt);
            end
        end
    endtask

    // Rebuild the packet byte stream from the collected beats using TKEEP
    task automatic reconstruct_packet_bytes;
        input integer last_beat;
        integer b;
        integer lane;
        reg [7:0] cur_tkeep;
        reg [63:0] cur_tdata;
        begin
            pkt_byte_count = 0;
            for (b = 0; b <= last_beat; b = b + 1) begin
                cur_tkeep = tkeep_collected[b];
                cur_tdata = tdata_collected[b];
                for (lane = 0; lane < 8; lane = lane + 1) begin
                    if (cur_tkeep[lane]) begin
                        pkt_byte_stream[pkt_byte_count] = cur_tdata[lane*8 +: 8];
                        pkt_byte_count = pkt_byte_count + 1;
                    end
                end
            end
        end
    endtask

    // Check the packet length and that the payload is a contiguous run of
    // accepted S01 samples starting at the same offset as the first
    // verified packet; finish the test after three packets
    task automatic verify_payload_packet;
        input integer pkt_num;
        integer b;
        integer fail_count;
        integer first_fail;
        integer expected_sample_index;
        integer payload_start_index;
        integer current_payload_delta;
        reg [15:0] exp_word;
        reg [15:0] first_payload_word;
        reg [7:0] exp_byte;
        reg [7:0] act_byte;
        begin
            fail_count = 0;
            first_fail = -1;
            first_payload_word = {pkt_byte_stream[PAYLOAD_BYTE_OFFSET + 1],
                                  pkt_byte_stream[PAYLOAD_BYTE_OFFSET + 0]};
            payload_start_index = find_accepted_sample_index(first_payload_word);

            $display("[AXIS] ===== Packet %0d scaffold verification =====", pkt_num);
            $display("[AXIS] pkt_byte_count = %0d (expected = %0d)", pkt_byte_count, EXPECTED_PKT_BYTES);

            if (pkt_byte_count != EXPECTED_PKT_BYTES) begin
                fail_count = fail_count + 1;
                first_fail = -2;
            end

            if (payload_start_index < 0) begin
                fail_count = fail_count + 1;
                first_fail = 0;
                $display("FAIL: Packet %0d first payload word 0x%04x was not found in accepted S01 samples",
                         pkt_num, first_payload_word);
            end else begin
                current_payload_delta = payload_start_index - (pkt_num * WORDS_PER_PACKET);
                $display("[AXIS] Packet %0d payload_start_index=%0d start_delta=%0d first_word=0x%04x",
                         pkt_num, payload_start_index, current_payload_delta, first_payload_word);
                if (payload_start_delta < 0) begin
                    payload_start_delta = current_payload_delta;
                end else if (current_payload_delta != payload_start_delta) begin
                    fail_count = fail_count + 1;
                    first_fail = 0;
                    $display("FAIL: Packet %0d payload start delta changed: expected=%0d actual=%0d",
                             pkt_num, payload_start_delta, current_payload_delta);
                end

                for (b = 0; b < EXPECTED_PAYLOAD_BYTES; b = b + 1) begin
                    expected_sample_index = payload_start_index + (b / 2);
                    if (expected_sample_index < accepted_sample_count) begin
                        exp_word = accepted_sample_words[expected_sample_index];
                        exp_byte = ((b % 2) == 0) ? exp_word[7:0] : exp_word[15:8];
                    end else begin
                        exp_word = 16'h0;
                        exp_byte = 8'h0;
                        fail_count = fail_count + 1;
                        if (first_fail == -1) begin
                            first_fail = b;
                        end
                    end
                    act_byte = pkt_byte_stream[PAYLOAD_BYTE_OFFSET + b];
                    if ((expected_sample_index < accepted_sample_count) && (act_byte !== exp_byte)) begin
                        fail_count = fail_count + 1;
                        if (first_fail == -1) begin
                            first_fail = b;
                        end
                    end
                end
            end

            if (fail_count == 0) begin
                $display("[AXIS] Packet %0d payload PASS", pkt_num);
            end else begin
                byte_check_failures = byte_check_failures + fail_count;
                if (first_fail >= 0) begin
                    expected_sample_index = payload_start_index + (first_fail / 2);
                    act_byte = pkt_byte_stream[PAYLOAD_BYTE_OFFSET + first_fail];
                    if ((payload_start_index >= 0) && (expected_sample_index < accepted_sample_count)) begin
                        exp_word = accepted_sample_words[expected_sample_index];
                        exp_byte = ((first_fail % 2) == 0) ? exp_word[7:0] : exp_word[15:8];
                        $display("FAIL: Packet %0d payload mismatches=%0d first_payload_byte=%0d expected=0x%02x actual=0x%02x",
                                 pkt_num, fail_count, first_fail, exp_byte, act_byte);
                    end else begin
                        $display("FAIL: Packet %0d payload mismatches=%0d first_payload_byte=%0d expected_sample_index=%0d accepted_sample_count=%0d actual=0x%02x",
                                 pkt_num, fail_count, first_fail, expected_sample_index, accepted_sample_count, act_byte);
                    end
                end else begin
                    $display("FAIL: Packet %0d byte count mismatch", pkt_num);
                end
            end

            verified_packets = verified_packets + 1;
            if (verified_packets == 3) begin
                finish_axis_test();
            end
        end
    endtask

    // Check that every stall scenario ran, print statistics and the
    // pass marker, then end the simulation
    task automatic finish_axis_test;
        begin
            test_done = 1;
            // DROPPED_NO_DST must be 1 in mode 1 and 0 otherwise, and mode 2
            // must have switched to set B
            if (dut.dropped_no_dst_m00 !== ((DST_MODE == 1) ? 1 : 0)) begin
                protocol_failures = protocol_failures + 1;
                $display("FAIL: DROPPED_NO_DST is %0d, expected %0d",
                         dut.dropped_no_dst_m00, (DST_MODE == 1) ? 1 : 0);
            end
            if (DST_MODE == 2 && !set_b) begin
                protocol_failures = protocol_failures + 1;
                $display("FAIL: mode 2 never switched to address set B");
            end
            $display("[AXIS] DST_MODE=%0d dropped_no_dst=%0d", DST_MODE, dut.dropped_no_dst_m00);
            if (!header_stall_done || !radio_stall_done || !payload_stall_done || !final_stall_done) begin
                protocol_failures = protocol_failures + 1;
                $display("FAIL: not all M00 stall scenarios executed: header=%0d radio=%0d payload=%0d final=%0d",
                         header_stall_done, radio_stall_done, payload_stall_done, final_stall_done);
            end
            $display("[AXIS] accepted_s01_beats=%0d completed_m00_beats=%0d verified_packets=%0d",
                     accepted_s01_beats, completed_m00_beats, verified_packets);
            $display("[AXIS] s01_hold_events=%0d s01_hold_cycles=%0d",
                     s01_hold_events, s01_hold_cycles);
            $display("[AXIS] s01_bubble_events=%0d s01_bubble_cycles=%0d",
                     s01_bubble_events, s01_bubble_cycles);
            $display("[AXIS] stall_done header=%0d radio=%0d payload=%0d final=%0d",
                     header_stall_done, radio_stall_done, payload_stall_done, final_stall_done);
            if ((protocol_failures == 0) && (byte_check_failures == 0)) begin
                $display("PASS: AXIS M00 characterization test passed (0 failures).");
                $display("ADC_TO_UDP_STREAM_AXIS_PASS");
            end else begin
                $display("FAIL: AXIS M00 characterization protocol_failures=%0d byte_check_failures=%0d",
                         protocol_failures, byte_check_failures);
            end
            $finish;
        end
    endtask

    // Optional port trace (+TRACE=<file>) for compare_traces.bash
`include "adc_to_udp_stream_trace.svh"

endmodule

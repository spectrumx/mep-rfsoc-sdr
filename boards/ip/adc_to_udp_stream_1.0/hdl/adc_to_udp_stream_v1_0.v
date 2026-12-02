///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_v1_0.v
//
// Convert 64-bit I/Q stream from ADC block to UDP Packets 
// on a 64-bit AXIS Bus
//
//  Assumes constant stream from 64-bit input
//
// Expected Packet header
//   struct RfPktHeader {
//     uint64_t sample_idx; 
//     uint64_t sample_rate_numerator;
//     uint64_t sample_rate_denominator;
//     uint32_t frequency_idx;
//     uint32_t num_subchannels;
//     uint32_t pkt_samples;
//     uint16_t bits_per_int;
//     unsigned is_complex : 1;
//     unsigned reserved0 : 7;
//     uint8_t samples_per_adc_clock;
//     uint64_t first_sample_adc_clock;
//     uint64_t pps_adc_clock;
//     uint64_t reserved4;
//   } __attribute__((__packed__)); 
//
// Addresses: the Ethernet and IPv4 source and destination come from the
// src_mac .. dst_valid ports (arp_icmp_handler, on m00_axis_aclk), which
// hold them once for the whole interface. A packet whose header is built
// while dst_valid is low is not sent: its payload is drained from the FIFO
// as usual, packet_idx and sample_idx advance, and DROPPED_NO_DST counts
// it. The stream never sends to a broadcast or unresolved address.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream_v1_0 #
(
    // Parameters of Axi Slave Bus Interface S00_AXI
    parameter integer C_S00_AXI_DATA_WIDTH	= 32,
    parameter integer C_S00_AXI_ADDR_WIDTH	= 7,

    // Parameters of Input AXIS Slave Bus Interface S01_AXIS
    parameter integer C_S01_AXIS_TDATA_WIDTH = 64, 

    // Parameters of Output AXIS Master Bus Interface M00_AXIS
    parameter integer C_M00_AXIS_TDATA_WIDTH = 64,
    parameter integer C_M00_AXIS_TKEEP_WIDTH = 8,

    // Default port
    parameter integer UDP_PORT = 60133
)
(
    // Ports of Axi Slave Bus Interface S00_AXI
    input wire  s00_axi_aclk,
    input wire  s00_axi_aresetn,
    input wire [C_S00_AXI_ADDR_WIDTH-1 : 0] s00_axi_awaddr,
    input wire [2 : 0] s00_axi_awprot,
    input wire  s00_axi_awvalid,
    output wire  s00_axi_awready,
    input wire [C_S00_AXI_DATA_WIDTH-1 : 0] s00_axi_wdata,
    input wire [(C_S00_AXI_DATA_WIDTH/8)-1 : 0] s00_axi_wstrb,
    input wire  s00_axi_wvalid,
    output wire  s00_axi_wready,
    output wire [1 : 0] s00_axi_bresp,
    output wire  s00_axi_bvalid,
    input wire  s00_axi_bready,
    input wire [C_S00_AXI_ADDR_WIDTH-1 : 0] s00_axi_araddr,
    input wire [2 : 0] s00_axi_arprot,
    input wire  s00_axi_arvalid,
    output wire  s00_axi_arready,
    output reg [C_S00_AXI_DATA_WIDTH-1 : 0] s00_axi_rdata,
    output wire [1 : 0] s00_axi_rresp,
    output wire  s00_axi_rvalid,
    input wire  s00_axi_rready,

    // Ports of AXIS Slave Bus Interface S01_AXIS
    input wire s01_axis_aclk,
    input wire s01_axis_aresetn,
    input wire s01_axis_tvalid,
    input wire [C_S01_AXIS_TDATA_WIDTH-1 : 0] s01_axis_tdata,
    output wire s01_axis_tready,

    // Ports of AXIS Master Bus Interface M00_AXIS
    input wire m00_axis_aclk,
    input wire m00_axis_aresetn,
    output wire m00_axis_tvalid,
    output wire [C_M00_AXIS_TDATA_WIDTH-1 : 0] m00_axis_tdata,
    output wire [C_M00_AXIS_TKEEP_WIDTH-1 : 0] m00_axis_tkeep,
    output wire m00_axis_tuser,
    output wire m00_axis_tlast,
    input wire m00_axis_tready,

    // Addresses for the header (m00_axis_aclk domain, from arp_icmp_handler)
    input wire [47:0] src_mac,
    input wire [31:0] src_ip,
    input wire [31:0] dst_ip,
    input wire [47:0] dst_mac,
    input wire dst_valid,

    // ADC Clock
    input wire pps_comp
);

    // Local params
    localparam integer RADIO_HEADER_BYTES = 64;
    localparam integer PAYLOAD_WORDS = 4096;                                // Payload length (in 16-bit words)
    localparam integer UDP_HEADER_LENGTH = 8 + (PAYLOAD_WORDS * 2) + RADIO_HEADER_BYTES; 
    localparam integer IP_HEADER_LENGTH  = 20 + UDP_HEADER_LENGTH;          // 20 bytes (IP header) + UDP length
    localparam integer TOTAL_HEADER_LENGTH = 14 + IP_HEADER_LENGTH;         // 14 bytes (Ethernet header) + IP length

    localparam integer HEADER_STATE = (RADIO_HEADER_BYTES / 8) + 6;         // States to tx (words + headers)
    localparam integer FINAL_STATE = (PAYLOAD_WORDS / 4) + HEADER_STATE;    // States to tx (words + headers)

    localparam integer WORDS_PER_AXIS = C_S01_AXIS_TDATA_WIDTH / 16;        // 16-bit words
    localparam integer AXIS_PER_BUFFER = PAYLOAD_WORDS / WORDS_PER_AXIS;    // Ping-pong buffer size

    localparam integer FIFO_LENGTH = 2048;                                  // Longer than required length (power of 2)
    localparam integer FIFO_BUFFER = FIFO_LENGTH - (PAYLOAD_WORDS/4);
    localparam integer FIFO_READ_DELAY = 2;

    // Ping-pong buffer 
    wire buffer_select_s01;
    wire fifo_0_write_en_s01;
    wire fifo_1_write_en_s01;
    wire fifo_0_read_en;
    wire fifo_1_read_en;

    // Define the UDP packet 
    reg [C_M00_AXIS_TDATA_WIDTH-1:0] udp_packet[0:FINAL_STATE];       // 22 words for 64-bit chunks

    // Ethernet Header
    reg [7:0] eth_type[1:0];                    // EtherType (e.g., 0x0800 for IPv4)

    // Initial IP Header Parts 
    reg [15:0] ip_header_length;
    reg [15:0] udp_header_length;
    reg [7:0] ip_header[0:19];                  // Array to store 8-bit words of IP header
    reg [7:0] udp_header[0:7];                  // Array to store 8-bit words of UDP header
    reg start_udp_header;
    reg in_udp_header;
    wire update_packet_s01;

    // Radio packet header
    wire [7:0] radio_header[RADIO_HEADER_BYTES-1:0];     // Radio packet header (see comment at top of file) 
    reg [63:0] sample_idx;                      // Index of sample
    reg [63:0] sample_rate_numerator;           // Sample rate numerator
    reg [63:0] sample_rate_denominator;         // Sample rate denominator
    reg [31:0] frequency_idx;                   // Frequency index
    reg [31:0] num_subchannels;                 // Number of subchannels in packet
    reg [31:0] pkt_samples;                     // Number of samples in packet
    reg [15:0] bits_per_int;                    // Size of sample in bits
    reg [7:0] is_complex;                       // Is data complex?
    reg [7:0] samples_per_adc_clock;            // Samples per adc clock
    reg [63:0] pps_clock_count;                 // Clock cycle count of last PPS rising-edge
    reg [63:0] write_en_clock_count;            // Clock cycle count of first sample in packet

    reg [63:0] packet_idx;                      // 64-bit counter for sent packets
    reg [63:0] sample_idx_offset;               // 64-bit offset for sample index

    // State machine signals
    reg [15:0] packet_state;                    // Current state/index (0 to 5 to traverse the packet header)
    wire start_payload;
    wire in_payload;

    // AXI bus signals
    reg [C_M00_AXIS_TDATA_WIDTH-1:0] udp_packet_axis_data;           
    reg [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_out_data_prev;           

    // Received-beat and full-buffer counters
    reg [31:0] received_counter_s01;                // 32-bit counter for received AXIS transactions
    reg [31:0] full_buffer_counter;             // 32-bit counter for full buffers

    //////////////////////////////////////////////////////////////////////////
    // Sync user_reset to all clock domains
    //////////////////////////////////////////////////////////////////////////

    reg user_reset_s00;                            // User reset
    wire user_reset_s01;
    wire user_reset_m00;

    initial begin
        user_reset_s00 = 1'b1;
    end

    // Two stage reset sync for S01 clock domain
    reset_clock_sync user_reset_s01_sync (
        .clk1_in(s01_axis_aclk),
        .reset_clk0(user_reset_s00),
        .reset_clk1(user_reset_s01)
    );

    // Two stage reset sync for M00 clock domain
    reset_clock_sync user_reset_m00_sync (
        .clk1_in(m00_axis_aclk),
        .reset_clk0(user_reset_s00),
        .reset_clk1(user_reset_m00)
    );

    //////////////////////////////////////////////////////////////////////////
    // Count rising edges of ADC clock when PPS goes high
    //////////////////////////////////////////////////////////////////////////

    wire [63:0] adc_clk_count;
    reg [31:0] pps_count;                       // Count PPS rising edges
    reg pps_detect_s01;                  // S01
    reg enable_next_pps_s00;                    // S00 clock domain
    wire enable_next_pps_s01;                   // S01 clock domain
    reg [1:0] sync_enable_next_pps_s01;
    reg pps_comp_s01;

    initial begin
        pps_count = 32'h0;
        pps_detect_s01 = 1'b0;
        enable_next_pps_s00 = 1'b0;
        pps_comp_s01 = 1'b0;
    end

    // Sync enable next PPS request from S00 bus
    reset_clock_sync enable_next_pps_sync (
        .clk1_in(s01_axis_aclk),
        .reset_clk0(enable_next_pps_s00),
        .reset_clk1(enable_next_pps_s01)
    );

    // ADC clock counter
    rising_edge_counter #(
        .COUNTER_WIDTH(64)
    ) adc_clk_counter_inst (
        .clk_in(s01_axis_aclk),
        .resetn(s01_axis_aresetn),
        .edge_count(adc_clk_count)
    );

    // PPS counter and PPS clock cycle counter
    always @(posedge s01_axis_aclk or negedge s01_axis_aresetn) begin
        if(!s01_axis_aresetn) begin
            pps_comp_s01 = 1'b0;
            pps_count <= 32'h0;
            pps_clock_count <= 64'h0;
            pps_detect_s01 <= 1'b0;
        end else begin
            // Reset PPS on user reset if enable next pps is not set
            if (user_reset_s01 && !enable_next_pps_s01) begin
                pps_count <= 32'h0;
                pps_clock_count <= 64'h0;
                pps_detect_s01 <= 1'b0;
            // Reset PPS detect if enable_next_pps is disabled
            end else if (pps_detect_s01 && !enable_next_pps_s01) begin
                pps_detect_s01 <= 1'b0;
            // Check for rising edge of PPS
            end else if (pps_comp && !pps_comp_s01) begin
                pps_count <= pps_count + 1;
                pps_clock_count <= adc_clk_count;

                // Sync enable next pps signal
                if(!pps_detect_s01 && enable_next_pps_s01) begin
                    pps_detect_s01 <= 1'b1;
                end
            end

            // Sync PPS to ADC clock
            pps_comp_s01 <= pps_comp;
        end
    end

    // Update sample index
    always @(*) begin
        sample_idx = packet_idx * (PAYLOAD_WORDS / 2) + sample_idx_offset;
    end

    //////////////////////////////////////////////////////////////////////////
    // Ping-pong buffer for incoming ADC samples
    // Use block ram FIFO
    //////////////////////////////////////////////////////////////////////////

    // FIFO
    reg fifo_0_reset;
    reg fifo_1_reset;
    reg fifo_0_full_reg_s01;
    reg fifo_1_full_reg_s01;
    reg fifo_0_full_delay_s01;
    reg fifo_1_full_delay_s01;
    reg fifo_0_read_en_latched;
    reg fifo_1_read_en_latched;
    reg fifo_0_rst_busy_latched_s01;
    reg fifo_1_rst_busy_latched_s01;
    reg fifo_0_empty_latched;
    reg fifo_1_empty_latched;

    wire [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_0_out_data;
    wire [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_1_out_data;
    wire [11:0] fifo_0_wr_count;
    wire [11:0] fifo_1_wr_count;
    wire [11:0] fifo_0_rd_count;
    wire [11:0] fifo_1_rd_count;
    wire fifo_0_wr_rst_busy;
    wire fifo_0_rd_rst_busy;
    wire fifo_1_wr_rst_busy;
    wire fifo_1_rd_rst_busy;

    wire fifo_0_full_s01;
    wire fifo_1_full_s01;
    // FIFO full flags (connected, not used by the logic)
    wire fifo_0_full_raw_s01;
    wire fifo_1_full_raw_s01;
    wire fifo_0_empty;
    wire fifo_1_empty;
    wire fifo_0_rst_busy_s01;
    wire fifo_1_rst_busy_s01;
    wire fifo_0_full_trigger_s01;
    wire fifo_1_full_trigger_s01;
    wire fifo_0_rst_combined_s01;
    wire fifo_1_rst_combined_s01;
    wire capture_enable_s01;
    // Per-FIFO write gate: out of reset, capture enabled, not reset-busy
    wire fifo_0_ready_s01;
    wire fifo_1_ready_s01;

    initial begin
        fifo_0_empty_latched = 1'b0;
        fifo_1_empty_latched = 1'b0;
    end

    // The FIFO empty flags are read-side (M00) outputs; synchronize them into
    // S01 before the drain-reset logic uses them.
    wire fifo_0_empty_s01;
    wire fifo_1_empty_s01;

    signal_clock_sync fifo_0_empty_sync (
        .clk1_in(s01_axis_aclk),
        .signal_clk0(fifo_0_empty),
        .signal_clk1(fifo_0_empty_s01)
    );

    signal_clock_sync fifo_1_empty_sync (
        .clk1_in(s01_axis_aclk),
        .signal_clk0(fifo_1_empty),
        .signal_clk1(fifo_1_empty_s01)
    );

    always @(posedge s01_axis_aclk or negedge s01_axis_aresetn) begin
        if (!s01_axis_aresetn || user_reset_s01) begin
            received_counter_s01 <= 0;
            fifo_0_rst_busy_latched_s01 <= 0;
            fifo_1_rst_busy_latched_s01 <= 0;
            fifo_0_reset <= 1;
            fifo_1_reset <= 1;
        end else begin
            if (s01_axis_tvalid && s01_axis_tready) begin
                received_counter_s01 <= received_counter_s01 + 1;
            end

            // Latch reset busy to delay extra cycle
            fifo_0_rst_busy_latched_s01 <= fifo_0_rst_busy_s01;
            fifo_1_rst_busy_latched_s01 <= fifo_1_rst_busy_s01;

            fifo_0_empty_latched <= fifo_0_empty_s01;
            fifo_1_empty_latched <= fifo_1_empty_s01;

            if (!fifo_0_empty_latched && fifo_0_empty_s01) begin
                fifo_0_reset <= 1;
            end else if(fifo_0_reset) begin
                fifo_0_reset <= 0;
            end

            if (!fifo_1_empty_latched && fifo_1_empty_s01) begin
                fifo_1_reset <= 1;
            end else if(fifo_1_reset) begin
                fifo_1_reset <= 0;
            end
        end
    end

    // When full select other buffer
    assign buffer_select_s01 = fifo_0_full_s01 | fifo_0_full_reg_s01;
    // Each side checks only its own domain's reset-busy flag: writes (S01)
    // wait for wr_rst_busy, reads (M00) wait for rd_rst_busy.
    assign fifo_0_rst_busy_s01 = fifo_0_wr_rst_busy;
    assign fifo_1_rst_busy_s01 = fifo_1_wr_rst_busy;
    assign fifo_0_rst_combined_s01 = fifo_0_rst_busy_s01 || fifo_0_rst_busy_latched_s01;
    assign fifo_1_rst_combined_s01 = fifo_1_rst_busy_s01 || fifo_1_rst_busy_latched_s01;

    // S01 write enables. TREADY is tied high (see ERRATA.md); a valid beat
    // is written only to the FIFO picked by buffer_select_s01, and only
    // when that FIFO is ready.
    assign capture_enable_s01 = !user_reset_s01 || pps_detect_s01;
    assign fifo_0_ready_s01 = s01_axis_aresetn && capture_enable_s01 && !fifo_0_rst_combined_s01;
    assign fifo_1_ready_s01 = s01_axis_aresetn && capture_enable_s01 && !fifo_1_rst_combined_s01;
    assign s01_axis_tready = 1'b1;
    assign fifo_0_write_en_s01 = s01_axis_tvalid && fifo_0_ready_s01 && !buffer_select_s01;
    assign fifo_1_write_en_s01 = s01_axis_tvalid && fifo_1_ready_s01 && buffer_select_s01;

    // Flag fifo full transition for a single cycle
    always @(posedge m00_axis_aclk) begin
        if (!m00_axis_aresetn || user_reset_m00) begin
            fifo_0_full_reg_s01 <= 1'b0;
            fifo_0_full_delay_s01 <= 1'b0;
            fifo_1_full_reg_s01 <= 1'b0;
            fifo_1_full_delay_s01 <= 1'b0;
            full_buffer_counter <= 1'b0;
        end else begin
            if(fifo_0_full_s01) begin
                fifo_0_full_reg_s01 <= 1'b1;
                full_buffer_counter <= full_buffer_counter + 1;
                if (!fifo_1_full_s01) begin
                    fifo_1_full_reg_s01 <= 1'b0;
                end
            end
            if(fifo_1_full_s01) begin
                fifo_1_full_reg_s01 <= 1'b1;
                full_buffer_counter <= full_buffer_counter + 1;
                if (!fifo_0_full_s01) begin
                    fifo_0_full_reg_s01 <= 1'b0;
                end
            end

            fifo_0_full_delay_s01 <= fifo_0_full_reg_s01;
            fifo_1_full_delay_s01 <= fifo_1_full_reg_s01;
        end
    end

    assign fifo_0_full_trigger_s01 = fifo_0_full_reg_s01 && !fifo_0_full_delay_s01;
    assign fifo_1_full_trigger_s01 = fifo_1_full_reg_s01 && !fifo_1_full_delay_s01;
    assign update_packet_s01 = fifo_0_full_trigger_s01 || fifo_1_full_trigger_s01;

    //////////////////////////////////////////////////////////////////////////
    // Packet timestamp (radio header first_sample_adc_clock)
    //
    // Each ping-pong FIFO holds exactly one packet fill between resets, but
    // the payload alignment (udp_packet[13] and fifo_out_data_prev) carries
    // the previous fill's last beat into the start of the next packet. The
    // packet's first payload sample is therefore the beat written just before
    // the first write into its own FIFO. Its adc_clk_count (tracked in
    // last_write_clock_s01) is captured synchronously at that first write in
    // the S01 domain, then moved to the M00 packet builder with an XPM
    // handshake.
    // The value is stable for a whole packet fill before the header snapshot
    // (update_packet_s01) reads it, and it is not changed again until the
    // FIFO has been drained and reset.
    //////////////////////////////////////////////////////////////////////////

    // Latest write clock, plus per-FIFO capture (armed, ts, pending) and
    // handshake (src, send, rcv, M00 output) signals
    reg [63:0] last_write_clock_s01;          // adc_clk_count of the latest FIFO write
    reg fifo_0_ts_armed_s01;
    reg fifo_1_ts_armed_s01;
    reg [63:0] fifo_0_ts_s01;
    reg [63:0] fifo_1_ts_s01;
    reg fifo_0_ts_pending_s01;
    reg fifo_1_ts_pending_s01;
    reg [63:0] fifo_0_ts_src_s01;
    reg [63:0] fifo_1_ts_src_s01;
    reg fifo_0_ts_send_s01;
    reg fifo_1_ts_send_s01;
    wire fifo_0_ts_rcv_s01;
    wire fifo_1_ts_rcv_s01;
    wire [63:0] fifo_0_ts_m00;
    wire [63:0] fifo_1_ts_m00;

    // Capture each FIFO's first-sample timestamp and send it to M00
    always @(posedge s01_axis_aclk or negedge s01_axis_aresetn) begin
        if (!s01_axis_aresetn) begin
            last_write_clock_s01 <= 64'h0;
            fifo_0_ts_armed_s01 <= 1'b1;
            fifo_1_ts_armed_s01 <= 1'b1;
            fifo_0_ts_s01 <= 64'h0;
            fifo_1_ts_s01 <= 64'h0;
            fifo_0_ts_pending_s01 <= 1'b0;
            fifo_1_ts_pending_s01 <= 1'b0;
            fifo_0_ts_src_s01 <= 64'h0;
            fifo_1_ts_src_s01 <= 64'h0;
            fifo_0_ts_send_s01 <= 1'b0;
            fifo_1_ts_send_s01 <= 1'b0;
        end else begin
            // Handshake: load and send when idle, release once received.
            // Ordered before the capture so a capture in the same cycle
            // leaves pending set and is sent next.
            if (!fifo_0_ts_send_s01 && !fifo_0_ts_rcv_s01 && fifo_0_ts_pending_s01) begin
                fifo_0_ts_src_s01 <= fifo_0_ts_s01;
                fifo_0_ts_send_s01 <= 1'b1;
                fifo_0_ts_pending_s01 <= 1'b0;
            end else if (fifo_0_ts_send_s01 && fifo_0_ts_rcv_s01) begin
                fifo_0_ts_send_s01 <= 1'b0;
            end

            if (!fifo_1_ts_send_s01 && !fifo_1_ts_rcv_s01 && fifo_1_ts_pending_s01) begin
                fifo_1_ts_src_s01 <= fifo_1_ts_s01;
                fifo_1_ts_send_s01 <= 1'b1;
                fifo_1_ts_pending_s01 <= 1'b0;
            end else if (fifo_1_ts_send_s01 && fifo_1_ts_rcv_s01) begin
                fifo_1_ts_send_s01 <= 1'b0;
            end

            if (fifo_0_write_en_s01 || fifo_1_write_en_s01) begin
                last_write_clock_s01 <= adc_clk_count;
            end

            // Arm on FIFO reset; on the first write after it, capture the
            // clock of the preceding beat (the packet's first payload sample)
            if (fifo_0_reset) begin
                fifo_0_ts_armed_s01 <= 1'b1;
            end else if (fifo_0_write_en_s01 && fifo_0_ts_armed_s01) begin
                fifo_0_ts_armed_s01 <= 1'b0;
                fifo_0_ts_s01 <= last_write_clock_s01;
                fifo_0_ts_pending_s01 <= 1'b1;
            end

            if (fifo_1_reset) begin
                fifo_1_ts_armed_s01 <= 1'b1;
            end else if (fifo_1_write_en_s01 && fifo_1_ts_armed_s01) begin
                fifo_1_ts_armed_s01 <= 1'b0;
                fifo_1_ts_s01 <= last_write_clock_s01;
                fifo_1_ts_pending_s01 <= 1'b1;
            end
        end
    end

    // FIFO 0 timestamp: S01 to M00 handshake
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(64)
    ) fifo_0_ts_cdc (
        .src_clk(s01_axis_aclk),
        .src_in(fifo_0_ts_src_s01),
        .src_send(fifo_0_ts_send_s01),
        .src_rcv(fifo_0_ts_rcv_s01),
        .dest_clk(m00_axis_aclk),
        .dest_req(),
        .dest_ack(1'b0),
        .dest_out(fifo_0_ts_m00)
    );

    // FIFO 1 timestamp: S01 to M00 handshake
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(64)
    ) fifo_1_ts_cdc (
        .src_clk(s01_axis_aclk),
        .src_in(fifo_1_ts_src_s01),
        .src_send(fifo_1_ts_send_s01),
        .src_rcv(fifo_1_ts_rcv_s01),
        .dest_clk(m00_axis_aclk),
        .dest_req(),
        .dest_ack(1'b0),
        .dest_out(fifo_1_ts_m00)
    );

    // The header snapshot is taken on update_packet_s01 (M00 domain); use the
    // timestamp of the FIFO whose fill triggered it.
    always @(*) begin
        if (fifo_0_full_trigger_s01)
            write_en_clock_count = fifo_0_ts_m00;
        else
            write_en_clock_count = fifo_1_ts_m00;
    end

    //////////////////////////////////////////////////////////////////////////
    // AXI-readable S01 counters (RECEIVED_COUNTER, PPS_COUNTER)
    //
    // Sampled continuously in the S01 domain and moved to S00 with an XPM
    // handshake, so a register read never returns a torn multi-bit value.
    // Reads lag the live counters by a few cycles.
    //////////////////////////////////////////////////////////////////////////

    // Handshake source word: {pps_count, received_counter_s01}
    reg [63:0] s01_counters_src_s01;
    reg s01_counters_send_s01;
    wire s01_counters_rcv_s01;
    wire [63:0] s01_counters_s00;

    // Resample the counters each time the handshake is idle
    always @(posedge s01_axis_aclk or negedge s01_axis_aresetn) begin
        if (!s01_axis_aresetn) begin
            s01_counters_src_s01 <= 64'h0;
            s01_counters_send_s01 <= 1'b0;
        end else if (!s01_counters_send_s01 && !s01_counters_rcv_s01) begin
            s01_counters_src_s01 <= {pps_count, received_counter_s01};
            s01_counters_send_s01 <= 1'b1;
        end else if (s01_counters_send_s01 && s01_counters_rcv_s01) begin
            s01_counters_send_s01 <= 1'b0;
        end
    end

    // S01 counters: S01 to S00 handshake
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(64)
    ) s01_counters_cdc (
        .src_clk(s01_axis_aclk),
        .src_in(s01_counters_src_s01),
        .src_send(s01_counters_send_s01),
        .src_rcv(s01_counters_rcv_s01),
        .dest_clk(s00_axi_aclk),
        .dest_req(),
        .dest_ack(1'b0),
        .dest_out(s01_counters_s00)
    );

    // pps_clock_count (radio header pps_adc_clock) changes in S01 on each PPS
    // edge; resample it continuously into M00 for the header snapshot.
    reg [63:0] pps_clock_count_src_s01;
    reg pps_clock_count_send_s01;
    wire pps_clock_count_rcv_s01;
    wire [63:0] pps_clock_count_m00;

    // Resample pps_clock_count each time the handshake is idle
    always @(posedge s01_axis_aclk or negedge s01_axis_aresetn) begin
        if (!s01_axis_aresetn) begin
            pps_clock_count_src_s01 <= 64'h0;
            pps_clock_count_send_s01 <= 1'b0;
        end else if (!pps_clock_count_send_s01 && !pps_clock_count_rcv_s01) begin
            pps_clock_count_src_s01 <= pps_clock_count;
            pps_clock_count_send_s01 <= 1'b1;
        end else if (pps_clock_count_send_s01 && pps_clock_count_rcv_s01) begin
            pps_clock_count_send_s01 <= 1'b0;
        end
    end

    // pps_clock_count: S01 to M00 handshake
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(4),
        .INIT_SYNC_FF(0),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(4),
        .WIDTH(64)
    ) pps_clock_count_cdc (
        .src_clk(s01_axis_aclk),
        .src_in(pps_clock_count_src_s01),
        .src_send(pps_clock_count_send_s01),
        .src_rcv(pps_clock_count_rcv_s01),
        .dest_clk(m00_axis_aclk),
        .dest_req(),
        .dest_ack(1'b0),
        .dest_out(pps_clock_count_m00)
    );

    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("block"),    // Use BRAM
        .ECC_MODE("no_ecc"),
        .FIFO_WRITE_DEPTH(FIFO_LENGTH),
        .WRITE_DATA_WIDTH(C_S01_AXIS_TDATA_WIDTH),
        .READ_DATA_WIDTH(C_M00_AXIS_TDATA_WIDTH),
        .WR_DATA_COUNT_WIDTH(12),
        .RD_DATA_COUNT_WIDTH(12),
        .PROG_FULL_THRESH(FIFO_LENGTH-FIFO_BUFFER-1),
        .PROG_EMPTY_THRESH(3)
    ) fifo_0_inst (
        .rst(fifo_0_reset),
        .sleep(1'b0),
        .injectdbiterr(1'b0),
        .injectsbiterr(1'b0),

        // Write side
        .wr_clk(s01_axis_aclk),
        .wr_en(fifo_0_write_en_s01),
        .din(s01_axis_tdata),
        .full(fifo_0_full_raw_s01),
        .prog_full(fifo_0_full_s01),
        .wr_data_count(fifo_0_wr_count),
        .wr_rst_busy(fifo_0_wr_rst_busy),

        // Read side
        .rd_clk(m00_axis_aclk),
        .rd_en(fifo_0_read_en),
        .dout(fifo_0_out_data),
        .empty(fifo_0_empty),
        .rd_data_count(fifo_0_rd_count),
        .rd_rst_busy(fifo_0_rd_rst_busy)
    );

    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("block"),    // Use BRAM
        .ECC_MODE("no_ecc"),
        .FIFO_WRITE_DEPTH(FIFO_LENGTH),
        .WRITE_DATA_WIDTH(C_S01_AXIS_TDATA_WIDTH),
        .READ_DATA_WIDTH(C_M00_AXIS_TDATA_WIDTH),
        .WR_DATA_COUNT_WIDTH(12),
        .RD_DATA_COUNT_WIDTH(12),
        .PROG_FULL_THRESH(FIFO_LENGTH-FIFO_BUFFER-1),
        .PROG_EMPTY_THRESH(3)
    ) fifo_1_inst (
        .rst(fifo_1_reset),
        .sleep(1'b0),
        .injectdbiterr(1'b0),
        .injectsbiterr(1'b0),

        // Write side
        .wr_clk(s01_axis_aclk),
        .wr_en(fifo_1_write_en_s01),
        .din(s01_axis_tdata),
        .full(fifo_1_full_raw_s01),
        .prog_full(fifo_1_full_s01),
        .wr_data_count(fifo_1_wr_count),
        .wr_rst_busy(fifo_1_wr_rst_busy),

        // Read side
        .rd_clk(m00_axis_aclk),
        .rd_en(fifo_1_read_en),
        .dout(fifo_1_out_data),
        .empty(fifo_1_empty),
        .rd_data_count(fifo_1_rd_count),
        .rd_rst_busy(fifo_1_rd_rst_busy)
    );

    //////////////////////////////////////////////////////////////////////////
    // Generate UDP Stream
    //////////////////////////////////////////////////////////////////////////

    // Initialize Ethernet frame, IP header, UDP header
    integer i;
    initial begin
        // Ethernet frame (addresses from the src_mac and dst_mac ports)
        eth_type[0] = 8'h08;
        eth_type[1] = 8'h00;    // EtherType for IPv4

        // IP Header
        ip_header[0][7:0] = 8'h45;   // Version (4) + Header Length (5)
        ip_header[1][7:0] = 8'h00;
        ip_header[2][7:0] = IP_HEADER_LENGTH[15:8]; // Length MSB
        ip_header[3][7:0] = IP_HEADER_LENGTH[7:0];   // Length LSB
        ip_header[4][7:0] = 8'h00;   // Identification (0)
        ip_header[5][7:0] = 8'h01;
        ip_header[6][7:0] = 8'h40;   // Flags and Fragment Offset
        ip_header[7][7:0] = 8'h00;
        ip_header[8][7:0] = 8'hFF;   // TTL (255) and protocol (UDP)
        ip_header[9][7:0] = 8'h11;
        // Bytes 10-19 (checksum, source and destination IP) are not used:
        // the header takes them from ip_csum and the src_ip/dst_ip ports.
        for (i = 10; i < 20; i = i + 1) begin
            ip_header[i] = 8'h00;
        end

        // UDP Header
        udp_header[0][7:0] = UDP_PORT[15:8];
        udp_header[1][7:0] = UDP_PORT[7:0];
        udp_header[2][7:0] = UDP_PORT[15:8];
        udp_header[3][7:0] = UDP_PORT[7:0];
        udp_header[4][7:0] = UDP_HEADER_LENGTH[15:8];  // UDP Length MSB
        udp_header[5][7:0] = UDP_HEADER_LENGTH[7:0];   // UDP Length LSB
        udp_header[6][7:0] = 8'h00;   // Checksum placeholder 
        udp_header[7][7:0] = 8'h00;   // 

        // Radio Header fields
        packet_idx[63:0] = 64'd0;
        sample_idx[63:0] = 64'd0;
        sample_idx_offset[63:0] = 64'd0;
        sample_rate_numerator[63:0] = 64'd1228800000; // Default 1.2288Gsps
        sample_rate_denominator[63:0] = 64'd16; // Default 16x divisor
        frequency_idx[31:0] = 32'd0;
        num_subchannels[31:0] = 32'd1;
        pkt_samples[31:0] = PAYLOAD_WORDS / 2; 
        bits_per_int[15:0] = 16'd16;
        is_complex[7:0] = 8'd1;
        samples_per_adc_clock[7:0] = 8'd2;
        write_en_clock_count[63:0] = 64'd0;
        pps_clock_count[63:0] = 64'd0;

        // UDP Packet - initialize to 0
        for (i = 0; i <= FINAL_STATE; i = i + 1) begin
            udp_packet[i] = 64'b0;
        end
    end

    // Assign Radio Header
    assign radio_header[0] = sample_idx[7:0];
    assign radio_header[1] = sample_idx[15:8];
    assign radio_header[2] = sample_idx[23:16];
    assign radio_header[3] = sample_idx[31:24];
    assign radio_header[4] = sample_idx[39:32];
    assign radio_header[5] = sample_idx[47:40];
    assign radio_header[6] = sample_idx[55:48];
    assign radio_header[7] = sample_idx[63:56];
    assign radio_header[8] = sample_rate_numerator[7:0];
    assign radio_header[9] = sample_rate_numerator[15:8];
    assign radio_header[10] = sample_rate_numerator[23:16];
    assign radio_header[11] = sample_rate_numerator[31:24];
    assign radio_header[12] = sample_rate_numerator[39:32];
    assign radio_header[13] = sample_rate_numerator[47:40];
    assign radio_header[14] = sample_rate_numerator[55:48];
    assign radio_header[15] = sample_rate_numerator[63:56];
    assign radio_header[16] = sample_rate_denominator[7:0];
    assign radio_header[17] = sample_rate_denominator[15:8];
    assign radio_header[18] = sample_rate_denominator[23:16];
    assign radio_header[19] = sample_rate_denominator[31:24];
    assign radio_header[20] = sample_rate_denominator[39:32];
    assign radio_header[21] = sample_rate_denominator[47:40];
    assign radio_header[22] = sample_rate_denominator[55:48];
    assign radio_header[23] = sample_rate_denominator[63:56];
    assign radio_header[24] = frequency_idx[7:0];
    assign radio_header[25] = frequency_idx[15:8];
    assign radio_header[26] = frequency_idx[23:16];
    assign radio_header[27] = frequency_idx[31:24];
    assign radio_header[28] = num_subchannels[7:0];
    assign radio_header[29] = num_subchannels[15:8];
    assign radio_header[30] = num_subchannels[23:16];
    assign radio_header[31] = num_subchannels[31:24];
    assign radio_header[32] = pkt_samples[7:0];
    assign radio_header[33] = pkt_samples[15:8];
    assign radio_header[34] = pkt_samples[23:16];
    assign radio_header[35] = pkt_samples[31:24];
    assign radio_header[36] = bits_per_int[7:0];
    assign radio_header[37] = bits_per_int[15:8];
    assign radio_header[38] = is_complex[7:0];
    assign radio_header[39] = 8'd0;
    assign radio_header[40] = write_en_clock_count[7:0];
    assign radio_header[41] = write_en_clock_count[15:8];
    assign radio_header[42] = write_en_clock_count[23:16];
    assign radio_header[43] = write_en_clock_count[31:24];
    assign radio_header[44] = write_en_clock_count[39:32];
    assign radio_header[45] = write_en_clock_count[47:40];
    assign radio_header[46] = write_en_clock_count[55:48];
    assign radio_header[47] = write_en_clock_count[63:56];
    assign radio_header[48] = pps_clock_count_m00[7:0];
    assign radio_header[49] = pps_clock_count_m00[15:8];
    assign radio_header[50] = pps_clock_count_m00[23:16];
    assign radio_header[51] = pps_clock_count_m00[31:24];
    assign radio_header[52] = pps_clock_count_m00[39:32];
    assign radio_header[53] = pps_clock_count_m00[47:40];
    assign radio_header[54] = pps_clock_count_m00[55:48];
    assign radio_header[55] = pps_clock_count_m00[63:56];
    assign radio_header[56] = 8'd0;
    assign radio_header[57] = 8'd0;
    assign radio_header[58] = 8'd0;
    assign radio_header[59] = 8'd0;
    assign radio_header[60] = 8'd0;
    assign radio_header[61] = 8'd0;
    assign radio_header[62] = 8'd0;
    assign radio_header[63] = 8'd0;

    // IPv4 header checksum (RFC 1071) over the constant fields (bytes 0-9)
    // and the current addresses; bytes 10-11 count as zero.
    wire [31:0] ip_csum_sum = {16'h0, ip_header[0], ip_header[1]} + {16'h0, ip_header[2], ip_header[3]}
                            + {16'h0, ip_header[4], ip_header[5]} + {16'h0, ip_header[6], ip_header[7]}
                            + {16'h0, ip_header[8], ip_header[9]}
                            + {16'h0, src_ip[31:16]} + {16'h0, src_ip[15:0]}
                            + {16'h0, dst_ip[31:16]} + {16'h0, dst_ip[15:0]};
    wire [31:0] ip_csum_fold = {16'h0, ip_csum_sum[15:0]} + {16'h0, ip_csum_sum[31:16]};
    wire [15:0] ip_csum = ~(ip_csum_fold[15:0] + ip_csum_fold[31:16]);

    // Header bytes 0-41 (Ethernet, IPv4, UDP) from their current sources.
    wire [7:0] hdr_b [0:41];
    genvar gh;
    generate
        // Bytes 0-11: destination then source MAC, most significant first
        for (gh = 0; gh < 6; gh = gh + 1) begin : g_hdr_mac
            assign hdr_b[gh]     = dst_mac[47 - 8*gh -: 8];
            assign hdr_b[6 + gh] = src_mac[47 - 8*gh -: 8];
        end
        // Bytes 14-23: IPv4 version through protocol
        for (gh = 0; gh < 10; gh = gh + 1) begin : g_hdr_ip_const
            assign hdr_b[14 + gh] = ip_header[gh];
        end
        // Bytes 26-33: source and destination IP, most significant first
        for (gh = 0; gh < 4; gh = gh + 1) begin : g_hdr_ip_addr
            assign hdr_b[26 + gh] = src_ip[31 - 8*gh -: 8];
            assign hdr_b[30 + gh] = dst_ip[31 - 8*gh -: 8];
        end
        // Bytes 34-41: UDP header
        for (gh = 0; gh < 8; gh = gh + 1) begin : g_hdr_udp
            assign hdr_b[34 + gh] = udp_header[gh];
        end
    endgenerate
    // Bytes 12-13: EtherType; bytes 24-25: IPv4 header checksum
    assign hdr_b[12] = eth_type[0];
    assign hdr_b[13] = eth_type[1];
    assign hdr_b[24] = ip_csum[15:8];
    assign hdr_b[25] = ip_csum[7:0];

    // Packet is sent only if the destination was resolved when its header
    // was built.
    reg pkt_send;

    // Assign Ethernet frame, IP header, UDP header, and payload to output
    always @(posedge m00_axis_aclk) begin
        // Reassign static packet on reset or update
        // Update is triggered when sending a new packet
        if (!m00_axis_aresetn || user_reset_m00 || (update_packet_s01 == 1'b1)) begin
            // Sample dst_valid with the header: decides if the packet is sent
            pkt_send <= dst_valid;

            // Assign 64-bit udp packet
            // Assumes payload is a least 4 words long
            udp_packet[0][63:0] <= {hdr_b[7], hdr_b[6], hdr_b[5], hdr_b[4], hdr_b[3], hdr_b[2], hdr_b[1], hdr_b[0]};
            udp_packet[1][63:0] <= {hdr_b[15], hdr_b[14], hdr_b[13], hdr_b[12], hdr_b[11], hdr_b[10], hdr_b[9], hdr_b[8]};
            udp_packet[2][63:0] <= {hdr_b[23], hdr_b[22], hdr_b[21], hdr_b[20], hdr_b[19], hdr_b[18], hdr_b[17], hdr_b[16]};
            udp_packet[3][63:0] <= {hdr_b[31], hdr_b[30], hdr_b[29], hdr_b[28], hdr_b[27], hdr_b[26], hdr_b[25], hdr_b[24]};
            udp_packet[4][63:0] <= {hdr_b[39], hdr_b[38], hdr_b[37], hdr_b[36], hdr_b[35], hdr_b[34], hdr_b[33], hdr_b[32]};

            // Assign radio packet
            udp_packet[5][63:0] <= {radio_header[5], radio_header[4],radio_header[3], radio_header[2], radio_header[1], radio_header[0], hdr_b[41], hdr_b[40]};
            udp_packet[6][63:0] <= {radio_header[13], radio_header[12], radio_header[11], radio_header[10],radio_header[9], radio_header[8], radio_header[7], radio_header[6]};
            udp_packet[7][63:0] <= {radio_header[21], radio_header[20], radio_header[19], radio_header[18], radio_header[17], radio_header[16], radio_header[15], radio_header[14]};
            udp_packet[8][63:0] <= {radio_header[29], radio_header[28], radio_header[27], radio_header[26], radio_header[25], radio_header[24], radio_header[23], radio_header[22]};
            udp_packet[9][63:0] <= {radio_header[37], radio_header[36], radio_header[35], radio_header[34], radio_header[33], radio_header[32], radio_header[31], radio_header[30]};
            udp_packet[10][63:0] <= {radio_header[45], radio_header[44], radio_header[43], radio_header[42], radio_header[41], radio_header[40], radio_header[39], radio_header[38]};
            udp_packet[11][63:0] <= {radio_header[53], radio_header[52], radio_header[51], radio_header[50], radio_header[49], radio_header[48], radio_header[47], radio_header[46]};
            udp_packet[12][63:0] <= {radio_header[61], radio_header[60], radio_header[59], radio_header[58], radio_header[57], radio_header[56], radio_header[55], radio_header[54]};

            // Assign payload from input stream buffer
            // Align ADC data with next full AXIS transacation
            // Sequence # + size
            udp_packet[13][63:0] <= {udp_packet_axis_data[63:16], radio_header[63], radio_header[62]};
        end
    end

    //////////////////////////////////////////////////////////////////////////
    // AXI4 Stream Output Data Bus
    //////////////////////////////////////////////////////////////////////////
    wire fifo_0_full_reg_m00;
    wire fifo_1_full_reg_m00;
    wire update_packet_m00;
    wire capture_enable_m00;

    // Send UDP Packet over AXI bus
    assign start_payload = (packet_state >= (HEADER_STATE-FIFO_READ_DELAY)) && (packet_state <= FINAL_STATE);
    assign in_payload = (packet_state >= HEADER_STATE) && (packet_state <= FINAL_STATE);

    signal_clock_sync fifo_0_full_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(fifo_0_full_reg_s01),
        .signal_clk1(fifo_0_full_reg_m00)
    );

    signal_clock_sync fifo_1_full_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(fifo_1_full_reg_s01),
        .signal_clk1(fifo_1_full_reg_m00)
    );

    signal_clock_sync update_packet_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(update_packet_s01),
        .signal_clk1(update_packet_m00)
    );

    // capture_enable_s01 is combinational (!user_reset_s01 || pps_detect_s01);
    // register it so the synchronizer input comes straight from a flop.
    reg capture_enable_q_s01;
    always @(posedge s01_axis_aclk or negedge s01_axis_aresetn) begin
        if (!s01_axis_aresetn)
            capture_enable_q_s01 <= 1'b0;
        else
            capture_enable_q_s01 <= capture_enable_s01;
    end

    signal_clock_sync capture_enable_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(capture_enable_q_s01),
        .signal_clk1(capture_enable_m00)
    );

    reg udp_packet_axis_valid;
    // Output TVALID is gated by the synchronized capture enable
    wire udp_packet_axis_tvalid = udp_packet_axis_valid && capture_enable_m00;
    // AXI4-Stream: the output register (and the FSM and FIFO reads that feed
    // it) may advance whenever it is not holding a presented beat. TVALID
    // therefore never waits for TREADY, and a held beat stays stable until
    // TREADY accepts it.
    // A packet that is not sent drains as if every beat were accepted.
    wire m00_axis_can_load = m00_axis_tready || !pkt_send || !udp_packet_axis_tvalid;

    always @(posedge m00_axis_aclk or negedge m00_axis_aresetn) begin
        if (~m00_axis_aresetn || user_reset_m00) begin
            packet_idx <= 64'd0;
            packet_state <= 16'd0;
            fifo_0_read_en_latched <= 0;
            fifo_1_read_en_latched <= 0;
            start_udp_header <= 0;
            in_udp_header <= 0;
        end else begin
            // State machine to send the UDP packet over AXI4 Stream
            // start when input stream buffer is full
            if (update_packet_m00) begin
                // Reset state to start a new packet transmission
                packet_state <= 16'd0;
                start_udp_header <= 1'b1;
                packet_idx <= packet_idx + 1;       // Increment packets sent counter
            end else if (m00_axis_can_load) begin
                if (start_udp_header) begin
                    // Wait one cycle for packet to update
                    in_udp_header <= 1'b1;
                end

                if (start_udp_header || in_udp_header) begin
                    // Switch from header to payload
                    if( packet_state >= (HEADER_STATE - 1)) begin
                        start_udp_header <= 1'b0;
                        in_udp_header <= 1'b0;
                    end
                end

                // Increment packet state
                if (in_udp_header || in_payload) begin
                    if (packet_state <= FINAL_STATE + 1) begin
                        packet_state <= packet_state + 1;
                    end
                end
            end

            // update latched read enables
            if(start_payload) begin 
                // Buffer select = 0, read from Buffer 1 
                if (fifo_1_full_reg_m00) begin
                    fifo_1_read_en_latched <= 1;
                end

                // Buffer select = 1, read from Buffer 0 
                if (fifo_0_full_reg_m00) begin
                    fifo_0_read_en_latched <= 1;
                end
            end

            // Reset read enables when fifo is empty
            // of buffer is active for write
            if (fifo_0_empty || !buffer_select_s01) begin
                fifo_0_read_en_latched <= 0;
            end

            if (fifo_1_empty || buffer_select_s01) begin
                fifo_1_read_en_latched <= 0;
            end
        end

    end

    // Read FIFO data only when the M00 master can load a new output beat.
    assign fifo_0_read_en = fifo_0_read_en_latched && start_payload && m00_axis_can_load && !fifo_0_rd_rst_busy;
    assign fifo_1_read_en = fifo_1_read_en_latched && start_payload && m00_axis_can_load && !fifo_1_rd_rst_busy;

    always @(posedge m00_axis_aclk or negedge m00_axis_aresetn) begin
        if (~m00_axis_aresetn || user_reset_m00) begin
            udp_packet_axis_data <= 16'b0; // default to 0
            fifo_out_data_prev <= 16'b0; // default to 0
            udp_packet_axis_valid <= 1'b0;
        end else if (m00_axis_can_load) begin
            // First transaction
            if (start_udp_header && !in_udp_header) begin
                // Prefetch tdata one cycle before asserting TVALID so the
                // header-to-payload byte alignment stays fixed.
                udp_packet_axis_valid <= 1'b0;
                udp_packet_axis_data <= udp_packet[packet_state];
            end else if(in_udp_header) begin
            // If read enable is active, assign AXIS buffer to FIFO output
                udp_packet_axis_valid <= 1'b1;
                udp_packet_axis_data <= udp_packet[packet_state];
            end else if(fifo_0_read_en) begin
                udp_packet_axis_valid <= 1'b1;
                fifo_out_data_prev <= fifo_0_out_data;
                udp_packet_axis_data <= {fifo_0_out_data[47:0], fifo_out_data_prev[63:48]};
            end else if(fifo_1_read_en) begin
                udp_packet_axis_valid <= 1'b1;
                fifo_out_data_prev <= fifo_1_out_data;
                udp_packet_axis_data <= {fifo_1_out_data[47:0], fifo_out_data_prev[63:48]};
            end else begin
                udp_packet_axis_valid <= 1'b0;
            end
        end
    end

    // AXI4-Stream control signals
    assign m00_axis_tvalid = udp_packet_axis_tvalid && pkt_send; // Valid while sending a packet to a resolved destination
    assign m00_axis_tdata = udp_packet_axis_data;       // Transmit each 64-bit word of the UDP packet
    assign m00_axis_tuser = 1'b0;
    assign m00_axis_tlast = (packet_state == FINAL_STATE) && m00_axis_tvalid; // Mark the last word of the packet
    assign m00_axis_tkeep = m00_axis_tlast ? 8'h03 : 8'hFF;

    //////////////////////////////////////////////////////////////////////////
    // Packets not sent because the destination was unresolved
    //////////////////////////////////////////////////////////////////////////
    reg  [31:0] dropped_no_dst_m00;
    wire [31:0] dropped_no_dst_s00;
    // Count headers built while dst_valid is low (M00 domain)
    always @(posedge m00_axis_aclk) begin
        if (!m00_axis_aresetn)
            dropped_no_dst_m00 <= 32'd0;
        else if (update_packet_s01 && !user_reset_m00 && !dst_valid)
            dropped_no_dst_m00 <= dropped_no_dst_m00 + 1'b1;
    end
    // DROPPED_NO_DST count: M00 to S00 Gray-code CDC
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) dropped_no_dst_cdc (
        .src_clk(m00_axis_aclk), .src_in_bin(dropped_no_dst_m00),
        .dest_clk(s00_axi_aclk), .dest_out_bin(dropped_no_dst_s00)
    );

    //////////////////////////////////////////////////////////////////////////
    // AXI4-Lite Control Bus
    //////////////////////////////////////////////////////////////////////////

    // Register byte offsets
    localparam [6:0] REG_CTRL                    = 7'h00;
    localparam [6:0] REG_FREQUENCY_IDX           = 7'h04;
    localparam [6:0] REG_RECEIVED_COUNTER        = 7'h08;
    // 0x0C-0x18 reserved (were ETH_DST_MAC_LSB/MSB, IP_SRC_ADDR, IP_DST_ADDR;
    // the addresses now come from arp_icmp_handler): read 0, writes ignored.
    localparam [6:0] REG_IP_SRC_PORT             = 7'h1C;
    localparam [6:0] REG_IP_DST_PORT             = 7'h20;
    localparam [6:0] REG_SAMPLE_IDX_OFFSET_LSB   = 7'h24;
    localparam [6:0] REG_SAMPLE_IDX_OFFSET_MSB   = 7'h28;
    localparam [6:0] REG_PPS_COUNTER             = 7'h2C;
    localparam [6:0] REG_SAMPLE_RATE_NUM_LSB     = 7'h30;
    localparam [6:0] REG_SAMPLE_RATE_NUM_MSB     = 7'h34;
    localparam [6:0] REG_SAMPLE_RATE_DEN_LSB     = 7'h38;
    localparam [6:0] REG_SAMPLE_RATE_DEN_MSB     = 7'h3C;
    localparam [6:0] REG_DROPPED_NO_DST          = 7'h40;

    assign s00_axi_bresp = 2'b00;
    assign s00_axi_rresp = 2'b00;

    // Merge AXI byte-lane writes into a 32-bit register image. Each WSTRB bit
    // selects the corresponding byte from the incoming write data; unselected
    // bytes retain the current register value.
    function automatic [31:0] apply_wstrb;
        input [31:0] old_value;
        input [31:0] new_value;
        input [3:0]  wstrb;
        begin
            apply_wstrb[7:0]   = wstrb[0] ? new_value[7:0]   : old_value[7:0];
            apply_wstrb[15:8]  = wstrb[1] ? new_value[15:8]  : old_value[15:8];
            apply_wstrb[23:16] = wstrb[2] ? new_value[23:16] : old_value[23:16];
            apply_wstrb[31:24] = wstrb[3] ? new_value[31:24] : old_value[31:24];
        end
    endfunction

    // Current register values as 32-bit words, the base for WSTRB merges
    wire [31:0] ctrl_word;
    wire [31:0] udp_src_port_word;
    wire [31:0] udp_dst_port_word;

    assign ctrl_word = {30'h0, enable_next_pps_s00, user_reset_s00};
    assign udp_src_port_word = {16'h0, udp_header[0], udp_header[1]};
    assign udp_dst_port_word = {16'h0, udp_header[2], udp_header[3]};

    wire [31:0] sample_idx_lsb_word;
    wire [31:0] sample_idx_msb_word;

    assign sample_idx_lsb_word = sample_idx_offset[31:0];
    assign sample_idx_msb_word = sample_idx_offset[63:32];

    //////////////////////////////////////////////////////////////////////////
    // AXI4-Lite handshake state
    //
    // AW and W are accepted independently and held until a single register
    // write can be committed. BVALID stays asserted until the master accepts
    // the response. The read channel accepts one address at a time and holds
    // RVALID/RDATA stable until RREADY.
    //////////////////////////////////////////////////////////////////////////

    // Latched AW/W and response valids. A write commits once AW and W are
    // both latched and no write response is pending.
    reg [C_S00_AXI_ADDR_WIDTH-1:0] pending_aw_addr;
    reg pending_aw;
    reg [C_S00_AXI_DATA_WIDTH-1:0] pending_w_data;
    reg [(C_S00_AXI_DATA_WIDTH/8)-1:0] pending_w_strb;
    reg pending_w;
    reg bvalid_reg;
    reg rvalid_reg;
    reg [C_S00_AXI_ADDR_WIDTH-1:0] araddr_latch;
    wire write_commit = pending_aw && pending_w && !bvalid_reg;

    // Latched write data merged into each register's value by WSTRB
    wire [31:0] merged_ctrl;
    wire [31:0] merged_freq_idx;
    wire [31:0] merged_sample_idx_lsb;
    wire [31:0] merged_sample_idx_msb;
    wire [31:0] merged_sample_rate_num_lsb;
    wire [31:0] merged_sample_rate_num_msb;
    wire [31:0] merged_sample_rate_den_lsb;
    wire [31:0] merged_sample_rate_den_msb;
    wire [31:0] merged_udp_src_port;
    wire [31:0] merged_udp_dst_port;

    assign merged_ctrl            = apply_wstrb(ctrl_word, pending_w_data, pending_w_strb);
    assign merged_freq_idx        = apply_wstrb(frequency_idx, pending_w_data, pending_w_strb);
    assign merged_sample_idx_lsb  = apply_wstrb(sample_idx_lsb_word, pending_w_data, pending_w_strb);
    assign merged_sample_idx_msb  = apply_wstrb(sample_idx_msb_word, pending_w_data, pending_w_strb);
    assign merged_sample_rate_num_lsb = apply_wstrb(sample_rate_numerator[31:0], pending_w_data, pending_w_strb);
    assign merged_sample_rate_num_msb = apply_wstrb(sample_rate_numerator[63:32], pending_w_data, pending_w_strb);
    assign merged_sample_rate_den_lsb = apply_wstrb(sample_rate_denominator[31:0], pending_w_data, pending_w_strb);
    assign merged_sample_rate_den_msb = apply_wstrb(sample_rate_denominator[63:32], pending_w_data, pending_w_strb);
    assign merged_udp_src_port    = apply_wstrb(udp_src_port_word, pending_w_data, pending_w_strb);
    assign merged_udp_dst_port    = apply_wstrb(udp_dst_port_word, pending_w_data, pending_w_strb);

    // AW/W ready while nothing is latched and no write response is
    // pending; AR ready while no read response is pending
    assign s00_axi_awready = !pending_aw && !bvalid_reg;
    assign s00_axi_wready  = !pending_w  && !bvalid_reg;
    assign s00_axi_arready = !rvalid_reg;
    assign s00_axi_bvalid  = bvalid_reg;

    // AW channel: accept and latch address independently
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            pending_aw_addr <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
            pending_aw      <= 1'b0;
        end else begin
            if (s00_axi_awvalid && s00_axi_awready) begin
                pending_aw_addr <= s00_axi_awaddr;
                pending_aw      <= 1'b1;
            end else if (bvalid_reg && s00_axi_bready) begin
                pending_aw      <= 1'b0;
            end
        end
    end

    // W channel: accept and latch data/strb independently
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            pending_w_data <= {C_S00_AXI_DATA_WIDTH{1'b0}};
            pending_w_strb <= {(C_S00_AXI_DATA_WIDTH/8){1'b0}};
            pending_w      <= 1'b0;
        end else begin
            if (s00_axi_wvalid && s00_axi_wready) begin
                pending_w_data <= s00_axi_wdata;
                pending_w_strb <= s00_axi_wstrb;
                pending_w      <= 1'b1;
            end else if (bvalid_reg && s00_axi_bready) begin
                pending_w      <= 1'b0;
            end
        end
    end

    // B channel: assert BVALID on write commit, hold until BREADY
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            bvalid_reg <= 1'b0;
        end else begin
            if (write_commit) begin
                bvalid_reg <= 1'b1;
            end else if (bvalid_reg && s00_axi_bready) begin
                bvalid_reg <= 1'b0;
            end
        end
    end

    wire pps_detect_s00;
    signal_clock_sync pps_detect_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(pps_detect_s01),
        .signal_clk1(pps_detect_s00)
    );

    // Register write side effects. Read-only and unsupported offsets complete
    // with an OKAY write response but leave writable state unchanged.
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (~s00_axi_aresetn) begin
            sample_rate_numerator[63:0] <= 64'd1228800000;
            sample_rate_denominator[63:0] <= 64'd16;
            frequency_idx[31:0] <= 32'd0;
            user_reset_s00 <= 1'b1;
            enable_next_pps_s00 <= 1'b0;
        end else begin
            if (write_commit) begin
                case (pending_aw_addr[6:0])
                    REG_CTRL: begin
                        user_reset_s00 <= merged_ctrl[0];
                        enable_next_pps_s00 <= merged_ctrl[1];
                    end
                    REG_FREQUENCY_IDX: begin
                        frequency_idx <= merged_freq_idx;
                    end
                    REG_IP_SRC_PORT: begin
                        udp_header[0] <= merged_udp_src_port[15:8];
                        udp_header[1] <= merged_udp_src_port[7:0];
                    end
                    REG_IP_DST_PORT: begin
                        udp_header[2] <= merged_udp_dst_port[15:8];
                        udp_header[3] <= merged_udp_dst_port[7:0];
                    end
                    REG_SAMPLE_IDX_OFFSET_LSB: begin
                        sample_idx_offset[31:0] <= merged_sample_idx_lsb;
                    end
                    REG_SAMPLE_IDX_OFFSET_MSB: begin
                        sample_idx_offset[63:32] <= merged_sample_idx_msb;
                    end
                    REG_SAMPLE_RATE_NUM_LSB: begin
                        sample_rate_numerator[31:0] <= merged_sample_rate_num_lsb;
                    end
                    REG_SAMPLE_RATE_NUM_MSB: begin
                        sample_rate_numerator[63:32] <= merged_sample_rate_num_msb;
                    end
                    REG_SAMPLE_RATE_DEN_LSB: begin
                        sample_rate_denominator[31:0] <= merged_sample_rate_den_lsb;
                    end
                    REG_SAMPLE_RATE_DEN_MSB: begin
                        sample_rate_denominator[63:32] <= merged_sample_rate_den_msb;
                    end
                    default: begin
                    end
                endcase
            end

            // Armed PPS detected: clear user_reset and enable_next_pps
            if (pps_detect_s00 && enable_next_pps_s00) begin
                user_reset_s00 <= 1'b0;
                enable_next_pps_s00 <= 1'b0;
            end
        end
    end

    assign s00_axi_rvalid = rvalid_reg;

    // Register readback mux. The selected data is captured when AR handshakes
    // and remains stable while the read response is pending.
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            araddr_latch <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
            s00_axi_rdata <= 32'h0;
            rvalid_reg <= 1'b0;
        end else begin
            if (rvalid_reg && s00_axi_rready) begin
                rvalid_reg <= 1'b0;
            end else if (s00_axi_arvalid && s00_axi_arready) begin
                araddr_latch <= s00_axi_araddr;
                rvalid_reg <= 1'b1;
                case (s00_axi_araddr[6:0])
                    REG_CTRL: s00_axi_rdata <= {30'h0, enable_next_pps_s00, user_reset_s00};
                    REG_FREQUENCY_IDX: s00_axi_rdata <= frequency_idx;
                    REG_RECEIVED_COUNTER: s00_axi_rdata <= s01_counters_s00[31:0];
                    REG_IP_SRC_PORT: s00_axi_rdata <= {16'h0, udp_header[0], udp_header[1]};
                    REG_IP_DST_PORT: s00_axi_rdata <= {16'h0, udp_header[2], udp_header[3]};
                    REG_SAMPLE_IDX_OFFSET_LSB: s00_axi_rdata <= sample_idx_offset[31:0];
                    REG_SAMPLE_IDX_OFFSET_MSB: s00_axi_rdata <= sample_idx_offset[63:32];
                    REG_PPS_COUNTER: s00_axi_rdata <= s01_counters_s00[63:32];
                    REG_SAMPLE_RATE_NUM_LSB: s00_axi_rdata <= sample_rate_numerator[31:0];
                    REG_SAMPLE_RATE_NUM_MSB: s00_axi_rdata <= sample_rate_numerator[63:32];
                    REG_SAMPLE_RATE_DEN_LSB: s00_axi_rdata <= sample_rate_denominator[31:0];
                    REG_SAMPLE_RATE_DEN_MSB: s00_axi_rdata <= sample_rate_denominator[63:32];
                    REG_DROPPED_NO_DST: s00_axi_rdata <= dropped_no_dst_s00;
                    default: s00_axi_rdata <= 32'h0;
                endcase
            end
        end
    end

endmodule

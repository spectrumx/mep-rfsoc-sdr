///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream.v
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
// hold them once for the whole interface. 
//
//   adc_to_udp_stream_regs     S00  AXI4-Lite registers
//   adc_to_udp_stream_capture  S01  ADC clock count, PPS edges, next-PPS start,
//                                   ping-pong FIFO writes, drain resets,
//                                   first-sample timestamps
//   adc_to_udp_stream_header   M00  Ethernet/IPv4/UDP/radio header
//   adc_to_udp_stream_tx       M00  fill detect, beat sequencer, FIFO reads,
//                                   AXI4-Stream output, DROPPED_NO_DST
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream #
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
    output wire [C_S00_AXI_DATA_WIDTH-1 : 0] s00_axi_rdata,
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

    // PPS strobe from pps_sync_ctrl, synchronous to s01_axis_aclk
    input wire pps_tile
);

    // Packet size
    localparam integer RADIO_HEADER_BYTES = 64;
    localparam integer PAYLOAD_WORDS = 4096;                                // Payload length (in 16-bit words)

    // Ping-pong FIFO depth; prog_full marks one whole packet
    localparam integer FIFO_LENGTH = 2048;                                  // Longer than required length (power of 2)
    localparam integer FIFO_BUFFER = FIFO_LENGTH - (PAYLOAD_WORDS/4);

    //////////////////////////////////////////////////////////////////////////
    // Signals between the modules, named by clock domain
    //////////////////////////////////////////////////////////////////////////

    // Registers (S00) and their copies in S01 and M00
    wire        user_reset_s00;             // CTRL bit 0
    wire        user_reset_s01;
    wire        user_reset_m00;
    wire        enable_next_pps_s00;        // CTRL bit 1
    wire        enable_next_pps_s01;
    wire [31:0] frequency_idx_s00;
    wire [63:0] sample_rate_numerator_s00;
    wire [63:0] sample_rate_denominator_s00;
    wire [63:0] sample_idx_offset_s00;
    wire [15:0] udp_src_port_s00;
    wire [15:0] udp_dst_port_s00;

    // Capture (S01)
    wire        pps_detect_s01;             // Armed PPS edge seen
    wire        pps_detect_s00;
    wire        buffer_select_s01;          // Ping-pong select
    wire        capture_enable_q_s01;
    wire        capture_enable_m00;

    // Ping-pong FIFOs
    wire        fifo_0_reset_s01;
    wire        fifo_1_reset_s01;
    wire        fifo_0_write_en_s01;
    wire        fifo_1_write_en_s01;
    wire        fifo_0_wr_rst_busy_s01;
    wire        fifo_1_wr_rst_busy_s01;
    wire        fifo_0_prog_full_s01;       // FIFO holds a whole packet
    wire        fifo_1_prog_full_s01;
    wire        fifo_0_empty_m00;
    wire        fifo_1_empty_m00;
    wire        fifo_0_empty_s01;
    wire        fifo_1_empty_s01;
    wire        fifo_0_read_en_m00;
    wire        fifo_1_read_en_m00;
    wire        fifo_0_rd_rst_busy_m00;
    wire        fifo_1_rd_rst_busy_m00;
    wire [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_0_out_data_m00;
    wire [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_1_out_data_m00;

    // Packet output (M00)
    wire        fifo_0_full_reg_m00;
    wire        fifo_1_full_reg_m00;
    wire        fifo_0_full_reg_dly_m00;
    wire        fifo_1_full_reg_dly_m00;
    wire        fifo_0_full_trigger_m00;
    wire        update_packet_m00;          // Start of a packet
    wire        update_packet_dly_m00;
    wire [14*64-1:0] header_beats_m00;
    wire        pkt_send_m00;
    wire [63:0] packet_idx_m00;
    wire [47:0] payload_carry_m00;
    wire [31:0] dropped_no_dst_m00;
    wire [31:0] dropped_no_dst_s00;

    // Handshakes
    wire [63:0] fifo_0_ts_src_s01;
    wire [63:0] fifo_1_ts_src_s01;
    wire        fifo_0_ts_send_s01;
    wire        fifo_1_ts_send_s01;
    wire        fifo_0_ts_rcv_s01;
    wire        fifo_1_ts_rcv_s01;
    wire [63:0] fifo_0_ts_m00;
    wire [63:0] fifo_1_ts_m00;
    wire [63:0] s01_counters_src_s01;       // {pps_count, received_counter}
    wire        s01_counters_send_s01;
    wire        s01_counters_rcv_s01;
    wire [63:0] s01_counters_s00;
    wire [63:0] pps_clock_count_src_s01;
    wire        pps_clock_count_send_s01;
    wire        pps_clock_count_rcv_s01;
    wire [63:0] pps_clock_count_m00;

    //////////////////////////////////////////////////////////////////////////
    // AXI4-Lite registers (S00)
    //////////////////////////////////////////////////////////////////////////

    adc_to_udp_stream_regs #(
        .C_S00_AXI_DATA_WIDTH(C_S00_AXI_DATA_WIDTH),
        .C_S00_AXI_ADDR_WIDTH(C_S00_AXI_ADDR_WIDTH),
        .UDP_PORT(UDP_PORT)
    ) u_regs (
        .clk(s00_axi_aclk),
        .rstn(s00_axi_aresetn),
        .s_axi_awaddr(s00_axi_awaddr),
        .s_axi_awvalid(s00_axi_awvalid),
        .s_axi_awready(s00_axi_awready),
        .s_axi_wdata(s00_axi_wdata),
        .s_axi_wstrb(s00_axi_wstrb),
        .s_axi_wvalid(s00_axi_wvalid),
        .s_axi_wready(s00_axi_wready),
        .s_axi_bresp(s00_axi_bresp),
        .s_axi_bvalid(s00_axi_bvalid),
        .s_axi_bready(s00_axi_bready),
        .s_axi_araddr(s00_axi_araddr),
        .s_axi_arvalid(s00_axi_arvalid),
        .s_axi_arready(s00_axi_arready),
        .s_axi_rdata(s00_axi_rdata),
        .s_axi_rresp(s00_axi_rresp),
        .s_axi_rvalid(s00_axi_rvalid),
        .s_axi_rready(s00_axi_rready),
        .user_reset(user_reset_s00),
        .enable_next_pps(enable_next_pps_s00),
        .frequency_idx(frequency_idx_s00),
        .sample_rate_numerator(sample_rate_numerator_s00),
        .sample_rate_denominator(sample_rate_denominator_s00),
        .sample_idx_offset(sample_idx_offset_s00),
        .udp_src_port(udp_src_port_s00),
        .udp_dst_port(udp_dst_port_s00),
        .pps_detect(pps_detect_s00),
        .received_counter(s01_counters_s00[31:0]),
        .pps_counter(s01_counters_s00[63:32]),
        .dropped_no_dst(dropped_no_dst_s00)
    );

    //////////////////////////////////////////////////////////////////////////
    // Control from the registers (S00 into S01 and M00)
    //////////////////////////////////////////////////////////////////////////

    // user_reset (CTRL bit 0) from S00 into S01 and M00
    reset_clock_sync user_reset_s01_sync (
        .clk1_in(s01_axis_aclk),
        .reset_clk0(user_reset_s00),
        .reset_clk1(user_reset_s01)
    );

    reset_clock_sync user_reset_m00_sync (
        .clk1_in(m00_axis_aclk),
        .reset_clk0(user_reset_s00),
        .reset_clk1(user_reset_m00)
    );

    // enable_next_pps (CTRL bit 1) from S00 into S01
    reset_clock_sync enable_next_pps_sync (
        .clk1_in(s01_axis_aclk),
        .reset_clk0(enable_next_pps_s00),
        .reset_clk1(enable_next_pps_s01)
    );

    //////////////////////////////////////////////////////////////////////////
    // ADC timing and capture (S01)
    //////////////////////////////////////////////////////////////////////////

    adc_to_udp_stream_capture #(
        .C_S01_AXIS_TDATA_WIDTH(C_S01_AXIS_TDATA_WIDTH)
    ) u_capture (
        .clk(s01_axis_aclk),
        .rstn(s01_axis_aresetn),
        .user_reset(user_reset_s01),
        .enable_next_pps(enable_next_pps_s01),
        .pps_tile(pps_tile),                            // S01 PPS strobe
        .s_axis_tvalid(s01_axis_tvalid),
        .s_axis_tready(s01_axis_tready),
        .pps_detect(pps_detect_s01),
        .fifo_0_reset(fifo_0_reset_s01),
        .fifo_1_reset(fifo_1_reset_s01),
        .fifo_0_wr_en(fifo_0_write_en_s01),
        .fifo_1_wr_en(fifo_1_write_en_s01),
        .fifo_0_wr_rst_busy(fifo_0_wr_rst_busy_s01),
        .fifo_1_wr_rst_busy(fifo_1_wr_rst_busy_s01),
        .fifo_0_prog_full(fifo_0_prog_full_s01),
        .fifo_0_empty(fifo_0_empty_s01),
        .fifo_1_empty(fifo_1_empty_s01),
        .fifo_0_full_reg(fifo_0_full_reg_m00),          // unsynchronized (M00 register)
        .buffer_select(buffer_select_s01),
        .capture_enable_q(capture_enable_q_s01),
        .counters_src(s01_counters_src_s01),
        .counters_send(s01_counters_send_s01),
        .counters_rcv(s01_counters_rcv_s01),
        .pps_clock_count_src(pps_clock_count_src_s01),
        .pps_clock_count_send(pps_clock_count_send_s01),
        .pps_clock_count_rcv(pps_clock_count_rcv_s01),
        .fifo_0_ts_src(fifo_0_ts_src_s01),
        .fifo_0_ts_send(fifo_0_ts_send_s01),
        .fifo_0_ts_rcv(fifo_0_ts_rcv_s01),
        .fifo_1_ts_src(fifo_1_ts_src_s01),
        .fifo_1_ts_send(fifo_1_ts_send_s01),
        .fifo_1_ts_rcv(fifo_1_ts_rcv_s01)
    );

    //////////////////////////////////////////////////////////////////////////
    // Ping-pong FIFOs (S01 write, M00 read)
    //////////////////////////////////////////////////////////////////////////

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
        .rst(fifo_0_reset_s01),
        .sleep(1'b0),
        .injectdbiterr(1'b0),
        .injectsbiterr(1'b0),

        // Write side
        .wr_clk(s01_axis_aclk),
        .wr_en(fifo_0_write_en_s01),
        .din(s01_axis_tdata),
        .full(),
        .prog_full(fifo_0_prog_full_s01),
        .wr_data_count(),
        .wr_rst_busy(fifo_0_wr_rst_busy_s01),

        // Read side
        .rd_clk(m00_axis_aclk),
        .rd_en(fifo_0_read_en_m00),
        .dout(fifo_0_out_data_m00),
        .empty(fifo_0_empty_m00),
        .rd_data_count(),
        .rd_rst_busy(fifo_0_rd_rst_busy_m00)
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
        .rst(fifo_1_reset_s01),
        .sleep(1'b0),
        .injectdbiterr(1'b0),
        .injectsbiterr(1'b0),

        // Write side
        .wr_clk(s01_axis_aclk),
        .wr_en(fifo_1_write_en_s01),
        .din(s01_axis_tdata),
        .full(),
        .prog_full(fifo_1_prog_full_s01),
        .wr_data_count(),
        .wr_rst_busy(fifo_1_wr_rst_busy_s01),

        // Read side
        .rd_clk(m00_axis_aclk),
        .rd_en(fifo_1_read_en_m00),
        .dout(fifo_1_out_data_m00),
        .empty(fifo_1_empty_m00),
        .rd_data_count(),
        .rd_rst_busy(fifo_1_rd_rst_busy_m00)
    );

    // FIFO empty flags (M00, read side) into S01 for the drain resets
    signal_clock_sync fifo_0_empty_sync (
        .clk1_in(s01_axis_aclk),
        .signal_clk0(fifo_0_empty_m00),
        .signal_clk1(fifo_0_empty_s01)
    );

    signal_clock_sync fifo_1_empty_sync (
        .clk1_in(s01_axis_aclk),
        .signal_clk0(fifo_1_empty_m00),
        .signal_clk1(fifo_1_empty_s01)
    );

    //////////////////////////////////////////////////////////////////////////
    // Capture state, timestamps and PPS clock count (S01 into M00)
    //////////////////////////////////////////////////////////////////////////

    // Capture enable (registered in _capture) from S01 into M00
    signal_clock_sync capture_enable_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(capture_enable_q_s01),
        .signal_clk1(capture_enable_m00)
    );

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

    // pps_clock_count (radio header pps_adc_clock): S01 to M00 handshake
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

    //////////////////////////////////////////////////////////////////////////
    // Packet header and output (M00)
    //////////////////////////////////////////////////////////////////////////

    adc_to_udp_stream_header #(
        .PAYLOAD_WORDS(PAYLOAD_WORDS),
        .RADIO_HEADER_BYTES(RADIO_HEADER_BYTES)
    ) u_header (
        .clk(m00_axis_aclk),
        .rstn(m00_axis_aresetn),
        .user_reset(user_reset_m00),
        .load(update_packet_m00),
        .packet_idx(packet_idx_m00),
        .fifo_0_full_trigger(fifo_0_full_trigger_m00),
        .fifo_0_ts(fifo_0_ts_m00),
        .fifo_1_ts(fifo_1_ts_m00),
        .pps_clock_count(pps_clock_count_m00),
        .sample_idx_offset(sample_idx_offset_s00),              // unsynchronized (S00)
        .sample_rate_numerator(sample_rate_numerator_s00),      // unsynchronized (S00)
        .sample_rate_denominator(sample_rate_denominator_s00),  // unsynchronized (S00)
        .frequency_idx(frequency_idx_s00),                      // unsynchronized (S00)
        .udp_src_port(udp_src_port_s00),                        // unsynchronized (S00)
        .udp_dst_port(udp_dst_port_s00),                        // unsynchronized (S00)
        .src_mac(src_mac),
        .src_ip(src_ip),
        .dst_ip(dst_ip),
        .dst_mac(dst_mac),
        .dst_valid(dst_valid),
        .payload_carry(payload_carry_m00),
        .header_beats(header_beats_m00),
        .pkt_send(pkt_send_m00)
    );

    adc_to_udp_stream_tx #(
        .C_M00_AXIS_TDATA_WIDTH(C_M00_AXIS_TDATA_WIDTH),
        .C_M00_AXIS_TKEEP_WIDTH(C_M00_AXIS_TKEEP_WIDTH),
        .PAYLOAD_WORDS(PAYLOAD_WORDS),
        .RADIO_HEADER_BYTES(RADIO_HEADER_BYTES)
    ) u_tx (
        .clk(m00_axis_aclk),
        .rstn(m00_axis_aresetn),
        .user_reset(user_reset_m00),
        .fifo_0_prog_full(fifo_0_prog_full_s01),        // unsynchronized (S01)
        .fifo_1_prog_full(fifo_1_prog_full_s01),        // unsynchronized (S01)
        .fifo_0_empty(fifo_0_empty_m00),
        .fifo_1_empty(fifo_1_empty_m00),
        .fifo_0_rd_rst_busy(fifo_0_rd_rst_busy_m00),
        .fifo_1_rd_rst_busy(fifo_1_rd_rst_busy_m00),
        .fifo_0_dout(fifo_0_out_data_m00),
        .fifo_1_dout(fifo_1_out_data_m00),
        .fifo_0_rd_en(fifo_0_read_en_m00),
        .fifo_1_rd_en(fifo_1_read_en_m00),
        .buffer_select(buffer_select_s01),              // unsynchronized (S01)
        .fifo_0_full_reg(fifo_0_full_reg_m00),
        .fifo_1_full_reg(fifo_1_full_reg_m00),
        .fifo_0_full_trigger(fifo_0_full_trigger_m00),
        .update_packet(update_packet_m00),
        .fifo_0_full_reg_dly(fifo_0_full_reg_dly_m00),
        .fifo_1_full_reg_dly(fifo_1_full_reg_dly_m00),
        .update_packet_dly(update_packet_dly_m00),
        .capture_enable(capture_enable_m00),
        .header_beats(header_beats_m00),
        .pkt_send(pkt_send_m00),
        .packet_idx(packet_idx_m00),
        .payload_carry(payload_carry_m00),
        .dst_valid(dst_valid),
        .dropped_no_dst(dropped_no_dst_m00),
        .m_axis_tvalid(m00_axis_tvalid),
        .m_axis_tdata(m00_axis_tdata),
        .m_axis_tkeep(m00_axis_tkeep),
        .m_axis_tuser(m00_axis_tuser),
        .m_axis_tlast(m00_axis_tlast),
        .m_axis_tready(m00_axis_tready)
    );

    // Fill flags and packet start, delayed by two M00 cycles for the
    // sequencer (source and destination are both M00 here)
    signal_clock_sync fifo_0_full_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(fifo_0_full_reg_m00),
        .signal_clk1(fifo_0_full_reg_dly_m00)
    );

    signal_clock_sync fifo_1_full_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(fifo_1_full_reg_m00),
        .signal_clk1(fifo_1_full_reg_dly_m00)
    );

    signal_clock_sync update_packet_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(update_packet_m00),
        .signal_clk1(update_packet_dly_m00)
    );

    //////////////////////////////////////////////////////////////////////////
    // Status back to the registers (S01 and M00 into S00)
    //////////////////////////////////////////////////////////////////////////

    // S01 counters (RECEIVED_COUNTER, PPS_COUNTER): S01 to S00 handshake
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

    // Armed-PPS detect for the CTRL clear, from S01 to the registers. The
    // synchronizer is clocked by m00_axis_aclk, as in the original design,
    // and its output is used in S00 (known bug KB-15).
    signal_clock_sync pps_detect_sync (
        .clk1_in(m00_axis_aclk),
        .signal_clk0(pps_detect_s01),
        .signal_clk1(pps_detect_s00)
    );

    // DROPPED_NO_DST count: M00 to S00 Gray-code CDC
    xpm_cdc_gray #(
        .DEST_SYNC_FF(4), .INIT_SYNC_FF(0), .REG_OUTPUT(1),
        .SIM_ASSERT_CHK(0), .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(32)
    ) dropped_no_dst_cdc (
        .src_clk(m00_axis_aclk), .src_in_bin(dropped_no_dst_m00),
        .dest_clk(s00_axi_aclk), .dest_out_bin(dropped_no_dst_s00)
    );

endmodule

///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_header.v
//
// Packet header of adc_to_udp_stream: Ethernet, IPv4, UDP and radio header
//
// Single clock: the Ethernet TX (M00) clock (clk). Builds the 106 header
// bytes of a packet from their sources and, on load (the start of each
// packet), snapshots them into the 14 header beats that the output stage
// sends, together with pkt_send (dst_valid at that moment). The packet
// format is all in this file.
//
// Frame layout (bytes, each beat carries 8 bytes, byte 0 in bits 7:0):
//   0-13    Ethernet: destination MAC, source MAC, EtherType 0x0800
//   14-33   IPv4: constant fields, header checksum, source and destination IP
//   34-41   UDP: source and destination port, length, checksum (0)
//   42-105  radio header (RfPktHeader, below), little endian
//   106-    payload; beat 13 carries bytes 104-105 and the first six
//           payload bytes, which are the previous fill's last beat
//           (payload_carry) because of the payload alignment
//
// Radio header (RfPktHeader, packed, little endian, offsets in bytes):
//    0 uint64 sample_idx               packet count x 2048 + offset
//    8 uint64 sample_rate_numerator    register
//   16 uint64 sample_rate_denominator  register
//   24 uint32 frequency_idx            register
//   28 uint32 num_subchannels          1
//   32 uint32 pkt_samples              2048
//   36 uint16 bits_per_int             16
//   38 uint8  is_complex (bit 0)       1
//   39 uint8  samples_per_adc_clock    sent as 0
//   40 uint64 first_sample_adc_clock   timestamp of the fill being sent
//   48 uint64 pps_adc_clock            ADC clock count of the latest PPS
//   56 uint64 reserved4                0
//
// Sources: the addresses and dst_valid come from arp_icmp_handler on this
// clock. The register values (sample-index offset, sample rate, frequency
// index, UDP ports) come from the S00 registers without a synchronizer, as
// in the original single-module design (an open item in the methodology
// baseline). The timestamps arrive through handshakes in the top level.
//
// Reset: the snapshot is also taken while rstn (synchronous here) is low or
// user_reset is high, so the beats always follow their sources when idle.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream_header #
(
    // Payload length in 16-bit words, and radio header length in bytes
    parameter integer PAYLOAD_WORDS = 4096,
    parameter integer RADIO_HEADER_BYTES = 64
)
(
    // Ethernet TX (M00) clock, reset and user reset
    input  wire          clk,
    input  wire          rstn,
    input  wire          user_reset,

    // Start of a packet: snapshot the header
    input  wire          load,

    // Packet count, from the output stage
    input  wire [63:0]   packet_idx,

    // First-sample timestamps of the two FIFOs and the latest PPS clock count
    // (all on this clock); fifo_0_full_trigger picks FIFO 0's timestamp
    input  wire          fifo_0_full_trigger,
    input  wire [63:0]   fifo_0_ts,
    input  wire [63:0]   fifo_1_ts,
    input  wire [63:0]   pps_clock_count,

    // Register values (S00 clock domain, unsynchronized)
    input  wire [63:0]   sample_idx_offset,
    input  wire [63:0]   sample_rate_numerator,
    input  wire [63:0]   sample_rate_denominator,
    input  wire [31:0]   frequency_idx,
    input  wire [15:0]   udp_src_port,
    input  wire [15:0]   udp_dst_port,

    // Addresses from arp_icmp_handler (this clock)
    input  wire [47:0]   src_mac,
    input  wire [31:0]   src_ip,
    input  wire [31:0]   dst_ip,
    input  wire [47:0]   dst_mac,
    input  wire          dst_valid,

    // Payload bytes carried from the previous fill into beat 13
    input  wire [47:0]   payload_carry,

    // Header beats 0-13 (beat k in bits 64k+63 .. 64k) and the send decision
    output wire [14*64-1:0] header_beats,
    output reg           pkt_send
);

    // ---------------------------------------------------------------------
    // Lengths and constant fields
    // ---------------------------------------------------------------------
    localparam integer UDP_HEADER_LENGTH = 8 + (PAYLOAD_WORDS * 2) + RADIO_HEADER_BYTES;
    localparam integer IP_HEADER_LENGTH  = 20 + UDP_HEADER_LENGTH;          // 20 bytes (IP header) + UDP length

    // EtherType for IPv4
    localparam [15:0] ETH_TYPE_IPV4 = 16'h0800;

    // IPv4 header bytes 0-9: version and header length, length, ID, flags,
    // TTL and protocol. Bytes 10-19 (checksum and addresses) follow below.
    wire [7:0] ip_header [0:9];
    assign ip_header[0] = 8'h45;                    // Version (4) + Header Length (5)
    assign ip_header[1] = 8'h00;
    assign ip_header[2] = IP_HEADER_LENGTH[15:8];   // Length MSB
    assign ip_header[3] = IP_HEADER_LENGTH[7:0];    // Length LSB
    assign ip_header[4] = 8'h00;                    // Identification (1)
    assign ip_header[5] = 8'h01;
    assign ip_header[6] = 8'h40;                    // Flags and Fragment Offset
    assign ip_header[7] = 8'h00;
    assign ip_header[8] = 8'hFF;                    // TTL (255) and protocol (UDP)
    assign ip_header[9] = 8'h11;

    // UDP header: ports from the registers, length, checksum unused (0)
    wire [7:0] udp_header [0:7];
    assign udp_header[0] = udp_src_port[15:8];
    assign udp_header[1] = udp_src_port[7:0];
    assign udp_header[2] = udp_dst_port[15:8];
    assign udp_header[3] = udp_dst_port[7:0];
    assign udp_header[4] = UDP_HEADER_LENGTH[15:8]; // UDP Length MSB
    assign udp_header[5] = UDP_HEADER_LENGTH[7:0];  // UDP Length LSB
    assign udp_header[6] = 8'h00;                   // Checksum placeholder
    assign udp_header[7] = 8'h00;

    // ---------------------------------------------------------------------
    // Radio header (RfPktHeader)
    // ---------------------------------------------------------------------
    // Sample index of the packet's first sample
    wire [63:0] sample_idx = packet_idx * (PAYLOAD_WORDS / 2) + sample_idx_offset;

    // Timestamp of the fill being sent: the FIFO whose fill started this
    // packet
    wire [63:0] first_sample_adc_clock = fifo_0_full_trigger ? fifo_0_ts : fifo_1_ts;

    // Constant fields
    wire [31:0] num_subchannels = 32'd1;
    wire [31:0] pkt_samples     = PAYLOAD_WORDS / 2;
    wire [15:0] bits_per_int    = 16'd16;
    wire [7:0]  is_complex      = 8'd1;

    // The whole radio header as one little-endian vector, fields in struct
    // order from bit 0: byte n of the header is radio_header[8n+7:8n]
    wire [RADIO_HEADER_BYTES*8-1:0] radio_header = {
        64'd0,                      // 56 reserved4
        pps_clock_count,            // 48 pps_adc_clock
        first_sample_adc_clock,     // 40 first_sample_adc_clock
        8'd0,                       // 39 samples_per_adc_clock (sent as 0)
        is_complex,                 // 38 is_complex, reserved0
        bits_per_int,               // 36 bits_per_int
        pkt_samples,                // 32 pkt_samples
        num_subchannels,            // 28 num_subchannels
        frequency_idx,              // 24 frequency_idx
        sample_rate_denominator,    // 16 sample_rate_denominator
        sample_rate_numerator,      //  8 sample_rate_numerator
        sample_idx                  //  0 sample_idx
    };

    // ---------------------------------------------------------------------
    // Ethernet, IPv4 and UDP header bytes 0-41
    // ---------------------------------------------------------------------
    // IPv4 header checksum (RFC 1071) over the constant fields (bytes 0-9)
    // and the current addresses; bytes 10-11 count as zero.
    wire [31:0] ip_csum_sum = {16'h0, ip_header[0], ip_header[1]} + {16'h0, ip_header[2], ip_header[3]}
                            + {16'h0, ip_header[4], ip_header[5]} + {16'h0, ip_header[6], ip_header[7]}
                            + {16'h0, ip_header[8], ip_header[9]}
                            + {16'h0, src_ip[31:16]} + {16'h0, src_ip[15:0]}
                            + {16'h0, dst_ip[31:16]} + {16'h0, dst_ip[15:0]};
    wire [31:0] ip_csum_fold = {16'h0, ip_csum_sum[15:0]} + {16'h0, ip_csum_sum[31:16]};
    wire [15:0] ip_csum = ~(ip_csum_fold[15:0] + ip_csum_fold[31:16]);

    // Header bytes 0-41 (Ethernet, IPv4, UDP) from their current sources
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
    assign hdr_b[12] = ETH_TYPE_IPV4[15:8];
    assign hdr_b[13] = ETH_TYPE_IPV4[7:0];
    assign hdr_b[24] = ip_csum[15:8];
    assign hdr_b[25] = ip_csum[7:0];

    // ---------------------------------------------------------------------
    // Frame bytes 0-105 and the header snapshot
    // ---------------------------------------------------------------------
    // All 106 header bytes as one little-endian vector (byte n in bits
    // 8n+7:8n): bytes 0-41 from hdr_b, then the radio header
    wire [42*8-1:0] hdr_le;
    generate
        for (gh = 0; gh < 42; gh = gh + 1) begin : g_hdr_le
            assign hdr_le[8*gh +: 8] = hdr_b[gh];
        end
    endgenerate
    wire [(42 + RADIO_HEADER_BYTES)*8-1:0] frame_le = {radio_header, hdr_le};

    // Header beats, loaded at the start of each packet (and held at their
    // sources while idle). Beat k is frame bytes 8k..8k+7; beat 13 adds the
    // carried payload bytes.
    reg [63:0] udp_packet [0:13];
    integer i;
    initial begin
        for (i = 0; i <= 13; i = i + 1) begin
            udp_packet[i] = 64'b0;
        end
    end

    always @(posedge clk) begin
        if (!rstn || user_reset || (load == 1'b1)) begin
            // Sample dst_valid with the header: decides if the packet is sent
            pkt_send <= dst_valid;
            for (i = 0; i < 13; i = i + 1) begin
                udp_packet[i] <= frame_le[64*i +: 64];
            end
            udp_packet[13] <= {payload_carry, frame_le[8*104 +: 16]};
        end
    end

    generate
        for (gh = 0; gh < 14; gh = gh + 1) begin : g_beats
            assign header_beats[64*gh +: 64] = udp_packet[gh];
        end
    endgenerate

endmodule

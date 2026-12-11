///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_tx.v
//
// Packet output of adc_to_udp_stream: fill detect, beat sequencer, FIFO
// reads and the M00 AXI4-Stream master
//
// Single clock: the Ethernet TX (M00) clock (clk), with its active-low
// reset (rstn) and the synchronized user reset. When a ping-pong FIFO
// reports a full packet, starts a packet (update_packet), steps through its
// beats, reads the payload from the full FIFO and presents every beat on
// M00:
//
//   beats 0-13      header (header_beats, from adc_to_udp_stream_header)
//   beats 14-1038   payload, realigned by two bytes across FIFO words; the
//                   last beat has TKEEP 0x03
//
// Fill detect: fifo_*_prog_full are the FIFOs' write-side (S01) flags, read
// here without a synchronizer, and buffer_select comes from the S01 capture
// logic the same way, exactly as in the original single-module design (known
// bug KB-13). fifo_*_full_reg and update_packet
// return through two-flop synchronizers in the top level, which on this
// clock act as two-cycle delays (*_dly).
//
// Output handshake: the output register (and the sequencer and FIFO reads
// that feed it) advances whenever it is not holding a presented beat, so
// TVALID never waits for TREADY and a held beat stays stable until TREADY.
// A packet whose header was built while dst_valid was low (pkt_send low) is
// not presented: it drains as if every beat were accepted and is counted in
// dropped_no_dst.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream_tx #
(
    // M00 AXI4-Stream widths
    parameter integer C_M00_AXIS_TDATA_WIDTH = 64,
    parameter integer C_M00_AXIS_TKEEP_WIDTH = 8,

    // Payload length in 16-bit words, and radio header length in bytes
    parameter integer PAYLOAD_WORDS = 4096,
    parameter integer RADIO_HEADER_BYTES = 64
)
(
    // Ethernet TX (M00) clock, reset and user reset
    input  wire        clk,
    input  wire        rstn,
    input  wire        user_reset,

    // Ping-pong FIFOs, read side
    input  wire        fifo_0_prog_full,     // S01 flag, unsynchronized
    input  wire        fifo_1_prog_full,     // S01 flag, unsynchronized
    input  wire        fifo_0_empty,
    input  wire        fifo_1_empty,
    input  wire        fifo_0_rd_rst_busy,
    input  wire        fifo_1_rd_rst_busy,
    input  wire [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_0_dout,
    input  wire [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_1_dout,
    output wire        fifo_0_rd_en,
    output wire        fifo_1_rd_en,
    input  wire        buffer_select,        // from the S01 capture logic

    // Fill detect, and its delayed copies from the top-level synchronizers
    output reg         fifo_0_full_reg,
    output reg         fifo_1_full_reg,
    output wire        fifo_0_full_trigger,  // FIFO 0's fill starts this packet
    output wire        update_packet,        // start of a packet (header load)
    input  wire        fifo_0_full_reg_dly,
    input  wire        fifo_1_full_reg_dly,
    input  wire        update_packet_dly,

    // Capture enable, synchronized to clk
    input  wire        capture_enable,

    // Header, from adc_to_udp_stream_header
    input  wire [14*64-1:0] header_beats,
    input  wire        pkt_send,
    output reg  [63:0] packet_idx,           // packets started
    output wire [47:0] payload_carry,        // first payload bytes of the next packet

    // Packets not sent because the destination was unresolved
    input  wire        dst_valid,
    output reg  [31:0] dropped_no_dst,

    // M00 AXI4-Stream master
    output wire        m_axis_tvalid,
    output wire [C_M00_AXIS_TDATA_WIDTH-1:0] m_axis_tdata,
    output wire [C_M00_AXIS_TKEEP_WIDTH-1:0] m_axis_tkeep,
    output wire        m_axis_tuser,
    output wire        m_axis_tlast,
    input  wire        m_axis_tready
);

    // ---------------------------------------------------------------------
    // Packet phases (beat numbers of packet_state)
    // ---------------------------------------------------------------------
    localparam integer FIFO_READ_DELAY = 2;
    localparam integer HEADER_BEATS = (RADIO_HEADER_BYTES / 8) + 6;            // 14 header beats (0-13)
    localparam integer LAST_BEAT = (PAYLOAD_WORDS / 4) + HEADER_BEATS;         // 1038, the beat with TLAST
    localparam integer LAST_HEADER_BEAT = HEADER_BEATS - 1;                    // 13
    localparam integer FIRST_PAYLOAD_BEAT = HEADER_BEATS;                      // 14
    localparam integer PAYLOAD_READ_START = HEADER_BEATS - FIFO_READ_DELAY;    // 12: FIFO reads may begin

    reg [15:0] packet_state;            // Beat number within the packet
    reg start_udp_header;               // Packet started, first header beat being loaded
    reg in_udp_header;                  // Header beats being presented
    reg fifo_0_read_en_latched;
    reg fifo_1_read_en_latched;
    reg fifo_0_full_delay;
    reg fifo_1_full_delay;

    // Named phase tests on packet_state
    wire payload_read_window = (packet_state >= PAYLOAD_READ_START) && (packet_state <= LAST_BEAT);
    wire in_payload          = (packet_state >= FIRST_PAYLOAD_BEAT) && (packet_state <= LAST_BEAT);
    wire reached_last_header = (packet_state >= LAST_HEADER_BEAT);
    wire state_can_advance   = (packet_state <= LAST_BEAT + 1);
    wire at_last_beat        = (packet_state == LAST_BEAT);

    initial begin
        packet_idx = 64'd0;
    end

    // ---------------------------------------------------------------------
    // Fill detect: start a packet when a FIFO reports a full packet
    // ---------------------------------------------------------------------
    // Flag fifo full transition for a single cycle
    always @(posedge clk) begin
        if (!rstn || user_reset) begin
            fifo_0_full_reg <= 1'b0;
            fifo_0_full_delay <= 1'b0;
            fifo_1_full_reg <= 1'b0;
            fifo_1_full_delay <= 1'b0;
        end else begin
            if(fifo_0_prog_full) begin
                fifo_0_full_reg <= 1'b1;
                if (!fifo_1_prog_full) begin
                    fifo_1_full_reg <= 1'b0;
                end
            end
            if(fifo_1_prog_full) begin
                fifo_1_full_reg <= 1'b1;
                if (!fifo_0_prog_full) begin
                    fifo_0_full_reg <= 1'b0;
                end
            end

            fifo_0_full_delay <= fifo_0_full_reg;
            fifo_1_full_delay <= fifo_1_full_reg;
        end
    end

    assign fifo_0_full_trigger = fifo_0_full_reg && !fifo_0_full_delay;
    wire   fifo_1_full_trigger = fifo_1_full_reg && !fifo_1_full_delay;
    assign update_packet = fifo_0_full_trigger || fifo_1_full_trigger;

    // ---------------------------------------------------------------------
    // Beat sequencer and FIFO read enables
    // ---------------------------------------------------------------------
    reg udp_packet_axis_valid;
    reg [C_M00_AXIS_TDATA_WIDTH-1:0] udp_packet_axis_data;
    reg [C_M00_AXIS_TDATA_WIDTH-1:0] fifo_out_data_prev;

    // Output TVALID is gated by the synchronized capture enable
    wire udp_packet_axis_tvalid = udp_packet_axis_valid && capture_enable;
    // The output register may load a new beat unless it holds a presented
    // beat that TREADY has not taken; a packet that is not sent drains as if
    // every beat were accepted.
    wire m00_axis_can_load = m_axis_tready || !pkt_send || !udp_packet_axis_tvalid;

    always @(posedge clk or negedge rstn) begin
        if (~rstn || user_reset) begin
            packet_idx <= 64'd0;
            packet_state <= 16'd0;
            fifo_0_read_en_latched <= 0;
            fifo_1_read_en_latched <= 0;
            start_udp_header <= 0;
            in_udp_header <= 0;
        end else begin
            // Start a new packet when a FIFO fill is reported
            if (update_packet_dly) begin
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
                    if (reached_last_header) begin
                        start_udp_header <= 1'b0;
                        in_udp_header <= 1'b0;
                    end
                end

                // Next beat
                if (in_udp_header || in_payload) begin
                    if (state_can_advance) begin
                        packet_state <= packet_state + 1;
                    end
                end
            end

            // Read from the FIFO that holds the full packet
            if(payload_read_window) begin
                if (fifo_1_full_reg_dly) begin
                    fifo_1_read_en_latched <= 1;
                end
                if (fifo_0_full_reg_dly) begin
                    fifo_0_read_en_latched <= 1;
                end
            end

            // Stop reading a FIFO when it is empty or selected for writing
            if (fifo_0_empty || !buffer_select) begin
                fifo_0_read_en_latched <= 0;
            end

            if (fifo_1_empty || buffer_select) begin
                fifo_1_read_en_latched <= 0;
            end
        end
    end

    // Read FIFO data only when the M00 master can load a new output beat.
    assign fifo_0_rd_en = fifo_0_read_en_latched && payload_read_window && m00_axis_can_load && !fifo_0_rd_rst_busy;
    assign fifo_1_rd_en = fifo_1_read_en_latched && payload_read_window && m00_axis_can_load && !fifo_1_rd_rst_busy;

    // ---------------------------------------------------------------------
    // Output register
    // ---------------------------------------------------------------------
    // Header beat for the current packet_state: beats 0-13 from the header
    // snapshot; beyond them the original beat table held zeros (and nothing
    // past LAST_BEAT), which the sequencer never selects for output
    wire [63:0] header_beat = (packet_state < HEADER_BEATS) ? header_beats[64*packet_state +: 64] :
                              (packet_state <= LAST_BEAT)   ? 64'd0 : {64{1'bx}};

    always @(posedge clk or negedge rstn) begin
        if (~rstn || user_reset) begin
            udp_packet_axis_data <= 16'b0; // default to 0
            fifo_out_data_prev <= 16'b0; // default to 0
            udp_packet_axis_valid <= 1'b0;
        end else if (m00_axis_can_load) begin
            // First transaction
            if (start_udp_header && !in_udp_header) begin
                // Prefetch tdata one cycle before asserting TVALID so the
                // header-to-payload byte alignment stays fixed.
                udp_packet_axis_valid <= 1'b0;
                udp_packet_axis_data <= header_beat;
            end else if(in_udp_header) begin
                // Header beats
                udp_packet_axis_valid <= 1'b1;
                udp_packet_axis_data <= header_beat;
            end else if(fifo_0_rd_en) begin
                // Payload from FIFO 0, realigned by two bytes
                udp_packet_axis_valid <= 1'b1;
                fifo_out_data_prev <= fifo_0_dout;
                udp_packet_axis_data <= {fifo_0_dout[47:0], fifo_out_data_prev[63:48]};
            end else if(fifo_1_rd_en) begin
                // Payload from FIFO 1, realigned by two bytes
                udp_packet_axis_valid <= 1'b1;
                fifo_out_data_prev <= fifo_1_dout;
                udp_packet_axis_data <= {fifo_1_dout[47:0], fifo_out_data_prev[63:48]};
            end else begin
                udp_packet_axis_valid <= 1'b0;
            end
        end
    end

    // The output word's upper six bytes start the next packet's payload
    assign payload_carry = udp_packet_axis_data[63:16];

    // AXI4-Stream outputs
    assign m_axis_tvalid = udp_packet_axis_tvalid && pkt_send; // Valid while sending a packet to a resolved destination
    assign m_axis_tdata = udp_packet_axis_data;       // Transmit each 64-bit word of the UDP packet
    assign m_axis_tuser = 1'b0;
    assign m_axis_tlast = at_last_beat && m_axis_tvalid; // Mark the last word of the packet
    assign m_axis_tkeep = m_axis_tlast ? 8'h03 : 8'hFF;

    // ---------------------------------------------------------------------
    // Packets not sent because the destination was unresolved
    // ---------------------------------------------------------------------
    // Count headers built while dst_valid is low
    always @(posedge clk) begin
        if (!rstn)
            dropped_no_dst <= 32'd0;
        else if (update_packet && !user_reset && !dst_valid)
            dropped_no_dst <= dropped_no_dst + 1'b1;
    end

    // ---------------------------------------------------------------------
    // Formal properties (formal_adc_to_udp_stream.bash, group f1)
    // ---------------------------------------------------------------------
`ifdef FORMAL
`define ADC_STREAM_PROPS
`endif
`ifdef ASSERT_SIM
`define ADC_STREAM_PROPS
`endif
`ifdef ADC_STREAM_PROPS
`include "adc_to_udp_stream_props.vh"
    // Previous-cycle copies
    reg f_past = 1'b0;
    reg f_past_rstn, f_past_user_reset, f_past_tvalid, f_past_tready, f_past_tlast;
    reg f_past_pkt_send, f_past_capture_enable, f_past_update_packet, f_past_update_dly;
    reg f_past2_update_packet;
    reg f_past_full_0, f_past2_full_0, f_past_full_1, f_past2_full_1;
    reg [C_M00_AXIS_TDATA_WIDTH-1:0] f_past_tdata;
    reg [C_M00_AXIS_TKEEP_WIDTH-1:0] f_past_tkeep;
    always @(posedge clk) begin
        f_past <= 1'b1;
        f_past_rstn <= rstn;
        f_past_user_reset <= user_reset;
        f_past_tvalid <= m_axis_tvalid;
        f_past_tready <= m_axis_tready;
        f_past_tlast <= m_axis_tlast;
        f_past_tdata <= m_axis_tdata;
        f_past_tkeep <= m_axis_tkeep;
        f_past_pkt_send <= pkt_send;
        f_past_capture_enable <= capture_enable;
        f_past_update_packet <= update_packet;
        f_past2_update_packet <= f_past_update_packet;
        f_past_update_dly <= update_packet_dly;
        f_past_full_0 <= fifo_0_full_reg;
        f_past2_full_0 <= f_past_full_0;
        f_past_full_1 <= fifo_1_full_reg;
        f_past2_full_1 <= f_past_full_1;
    end

    // A beat was presented and not taken in the previous cycle, the module
    // is still out of reset, and no new packet has started since: no header
    // load (the cycle after update_packet) and no sequencer restart (the
    // cycle after update_packet_dly). A packet start during a stall is the
    // ping-pong overflow case (README, Errata): the next fill completed
    // before the previous packet was sent, and the new packet replaces it.
    wire f_stalled = f_past && f_past_rstn && !f_past_user_reset
                     && f_past_tvalid && !f_past_tready
                     && rstn && !user_reset
                     && !f_past_update_packet && !f_past_update_dly;

    `PROP_ALWAYS begin
        // Environment, as the top level and adc_to_udp_stream_header drive
        // these inputs
`ifdef FORMAL
        if (!f_past) `ASSUME("tx_init_reset", !rstn);
`endif
        if (f_past && f_past_rstn && rstn) begin
            // The synchronized capture enable falls only while user_reset is
            // set (user_reset reaches M00 first; see the top level)
            if (f_past_capture_enable && !capture_enable)
                `ASSUME("E_capture_enable", user_reset);
            // pkt_send changes only when the header is loaded
            if (pkt_send != f_past_pkt_send)
                `ASSUME("E_pkt_send", f_past_user_reset || f_past_update_packet);
            // The *_dly inputs are two-cycle delays of the module's outputs
            `ASSUME("E_update_dly", update_packet_dly == f_past2_update_packet);
            `ASSUME("E_full_0_dly", fifo_0_full_reg_dly == f_past2_full_0);
            `ASSUME("E_full_1_dly", fifo_1_full_reg_dly == f_past2_full_1);
        end

        if (f_past && rstn) begin
            // T1: a presented beat stays presented and unchanged until TREADY
            if (f_stalled) begin
                `ASSERT("T1_valid", m_axis_tvalid);
                `ASSERT("T1_data", m_axis_tdata == f_past_tdata);
                `ASSERT("T1_keep", m_axis_tkeep == f_past_tkeep);
                `ASSERT("T1_last", m_axis_tlast == f_past_tlast);
            end
            // T2: TKEEP is all ones except on the last beat (0x03)
            `ASSERT("T2_keep", m_axis_tkeep == (m_axis_tlast ? 8'h03 : 8'hFF));
            // T3: TLAST only on a presented beat; TUSER always 0
            `ASSERT("T3_last", !m_axis_tlast || m_axis_tvalid);
            `ASSERT("T3_user", m_axis_tuser == 1'b0);
            // T4: nothing is presented for a packet that is not sent
            `ASSERT("T4_drop", pkt_send || !m_axis_tvalid);
            // T5: never both FIFOs read at once, and a FIFO is read only when
            // the output register can take the word
            `ASSERT("T5_one_fifo", !(fifo_0_rd_en && fifo_1_rd_en));
            `ASSERT("T5_latched", !(fifo_0_read_en_latched && fifo_1_read_en_latched));
            `ASSERT("T5_can_load", !(fifo_0_rd_en || fifo_1_rd_en) || m00_axis_can_load);
`ifdef FORMAL_SELFTEST_F1
            // Must fail: beats are presented
            `ASSERT("F1_selftest", !m_axis_tvalid);
`endif
            `COVER("C_stall", f_stalled);
            `COVER("C_beat", m_axis_tvalid && m_axis_tready);
            `COVER("C_last", m_axis_tvalid && m_axis_tready && m_axis_tlast);
        end
    end
`endif

endmodule

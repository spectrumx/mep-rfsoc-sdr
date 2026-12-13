///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_capture.v
//
// ADC (S01) side of adc_to_udp_stream: PPS timing and the write side of the
// ping-pong buffers
//
// Single clock: the ADC (S01) clock (clk) with its active-low asynchronous
// reset (rstn). The module has two sections:
//
//   Timing: counts ADC clock cycles, detects PPS rising edges and records
//   the ADC clock count of the latest one, and arms the next-PPS capture
//   start: with enable_next_pps set, the first PPS edge raises pps_detect,
//   which starts the capture and is reported in the CTRL register.
//
//   Capture: writes valid S01 beats into one of the two ping-pong FIFOs,
//   resets each FIFO once the packet builder has drained it, counts the
//   valid beats received, and records each fill's first-sample ADC clock
//   count for the radio header.
//
// pps_tile is this tile's PPS strobe from pps_sync_ctrl: one cycle of this
// clock per PPS edge, already synchronized and placed on a known tile clock
// edge. Its rising edge (against pps_tile_q) counts the PPS and latches the
// PPS clock count, so every stream on a tile sees the same edge on the same
// clock.
//
// Ping-pong select: buffer_select picks FIFO 1 while FIFO 0 is full, using
// FIFO 0's prog_full (this clock) and fifo_0_full_reg, a register of the
// packet builder (M00 clock). fifo_0_full_reg arrives here without a
// synchronizer, exactly as in the original single-module design (known bug
// KB-13). buffer_select is also used by the packet builder.
//
// S01 TREADY is tied high: a valid beat is written only when its FIFO is
// out of reset and capture is enabled, so TREADY does not prove a beat was
// stored (README, Errata).
//
// Timestamps: each FIFO's capture is armed by its reset; on the first write
// after it, the ADC clock count of the preceding beat (the packet's first
// payload sample, because the payload alignment carries the previous fill's
// last beat) is sent to M00.
//
// Clock-domain handshakes: the module drives the source side of four
// handshakes whose XPM instances sit in the top level: the AXI-readable
// counters ({pps_count, received_counter}, to S00), pps_clock_count (to
// M00), and the two first-sample timestamps (to M00). The counters and
// pps_clock_count are resampled every time their handshake is idle; each
// timestamp is sent once per fill.
//
// Reset: rstn clears the counters, the PPS state and the timestamps, and
// holds both FIFOs in reset. user_reset (CTRL bit 0, synchronized) holds
// both FIFOs in reset and clears the received-beat counter; it also clears
// the PPS counters unless a next-PPS start is armed.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module adc_to_udp_stream_capture #
(
    parameter integer C_S01_AXIS_TDATA_WIDTH = 64
)
(
    // ADC (S01) clock and reset
    input  wire        clk,
    input  wire        rstn,

    // Control, synchronized to clk (CTRL bits 0 and 1)
    input  wire        user_reset,
    input  wire        enable_next_pps,

    // Raw PPS input
    input  wire        pps_tile,

    // S01 stream handshake (data goes straight to the FIFOs)
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,

    // Armed PPS edge seen (next-PPS start), for the CTRL register
    output reg         pps_detect,

    // Ping-pong FIFOs, write side
    output reg         fifo_0_reset,
    output reg         fifo_1_reset,
    output wire        fifo_0_wr_en,
    output wire        fifo_1_wr_en,
    input  wire        fifo_0_wr_rst_busy,
    input  wire        fifo_1_wr_rst_busy,
    input  wire        fifo_0_prog_full,     // FIFO 0 holds a whole packet
    input  wire        fifo_0_empty,         // synchronized to clk
    input  wire        fifo_1_empty,         // synchronized to clk

    // Ping-pong select (fifo_0_full_reg comes from the M00 packet builder)
    input  wire        fifo_0_full_reg,
    output wire        buffer_select,

    // Capture enable, registered for its M00 synchronizer
    output reg         capture_enable_q,

    // Source side of the S01 counters handshake (to S00)
    output reg  [63:0] counters_src,         // {pps_count, received_counter}
    output reg         counters_send,
    input  wire        counters_rcv,

    // Source side of the pps_clock_count handshake (to M00)
    output reg  [63:0] pps_clock_count_src,
    output reg         pps_clock_count_send,
    input  wire        pps_clock_count_rcv,

    // Source side of the two timestamp handshakes (to M00)
    output reg  [63:0] fifo_0_ts_src,
    output reg         fifo_0_ts_send,
    input  wire        fifo_0_ts_rcv,
    output reg  [63:0] fifo_1_ts_src,
    output reg         fifo_1_ts_send,
    input  wire        fifo_1_ts_rcv
);

    // ---------------------------------------------------------------------
    // ADC clock count and PPS timing
    // ---------------------------------------------------------------------
    wire [63:0] adc_clk_count;                  // ADC clock cycles since rstn release
    reg [31:0] pps_count;                       // Count PPS rising edges
    reg [63:0] pps_clock_count;                 // ADC clock count of the latest PPS edge
    reg pps_tile_q;                             // pps_tile one clock earlier

    initial begin
        pps_count = 32'h0;
        pps_detect = 1'b0;
        pps_tile_q = 1'b0;
        pps_clock_count = 64'd0;
    end

    // ADC clock counter
    clock_cycle_counter #(
        .COUNTER_WIDTH(64)
    ) adc_clk_counter_inst (
        .clk(clk),
        .resetn(rstn),
        .count(adc_clk_count)
    );

    // PPS counter, PPS clock count and the armed next-PPS detect
    always @(posedge clk or negedge rstn) begin
        if(!rstn) begin
            pps_tile_q = 1'b0;
            pps_count <= 32'h0;
            pps_clock_count <= 64'h0;
            pps_detect <= 1'b0;
        end else begin
            // Reset PPS on user reset if enable next pps is not set
            if (user_reset && !enable_next_pps) begin
                pps_count <= 32'h0;
                pps_clock_count <= 64'h0;
                pps_detect <= 1'b0;
            // Reset PPS detect if enable_next_pps is disabled
            end else if (pps_detect && !enable_next_pps) begin
                pps_detect <= 1'b0;
            // Check for rising edge of PPS
            end else if (pps_tile && !pps_tile_q) begin
                pps_count <= pps_count + 1;
                pps_clock_count <= adc_clk_count;

                // Arm the start on this edge if it was requested
                if(!pps_detect && enable_next_pps) begin
                    pps_detect <= 1'b1;
                end
            end

            // PPS one clock earlier, for the edge detect
            pps_tile_q <= pps_tile;
        end
    end

    // ---------------------------------------------------------------------
    // FIFO drain resets and the received-beat counter
    // ---------------------------------------------------------------------
    reg [31:0] received_counter;          // Valid S01 beats received
    reg fifo_0_rst_busy_latched;
    reg fifo_1_rst_busy_latched;
    reg fifo_0_empty_latched;
    reg fifo_1_empty_latched;

    initial begin
        fifo_0_empty_latched = 1'b0;
        fifo_1_empty_latched = 1'b0;
    end

    // Reset a FIFO for one cycle when it becomes empty (the packet builder
    // has drained it); hold both in reset while stopped
    always @(posedge clk or negedge rstn) begin
        if (!rstn || user_reset) begin
            received_counter <= 0;
            fifo_0_rst_busy_latched <= 0;
            fifo_1_rst_busy_latched <= 0;
            fifo_0_reset <= 1;
            fifo_1_reset <= 1;
        end else begin
            if (s_axis_tvalid && s_axis_tready) begin
                received_counter <= received_counter + 1;
            end

            // Latch reset busy to delay extra cycle
            fifo_0_rst_busy_latched <= fifo_0_wr_rst_busy;
            fifo_1_rst_busy_latched <= fifo_1_wr_rst_busy;

            fifo_0_empty_latched <= fifo_0_empty;
            fifo_1_empty_latched <= fifo_1_empty;

            if (!fifo_0_empty_latched && fifo_0_empty) begin
                fifo_0_reset <= 1;
            end else if(fifo_0_reset) begin
                fifo_0_reset <= 0;
            end

            if (!fifo_1_empty_latched && fifo_1_empty) begin
                fifo_1_reset <= 1;
            end else if(fifo_1_reset) begin
                fifo_1_reset <= 0;
            end
        end
    end

    // ---------------------------------------------------------------------
    // Ping-pong select and write enables
    // ---------------------------------------------------------------------
    // When FIFO 0 is full, select FIFO 1
    assign buffer_select = fifo_0_prog_full | fifo_0_full_reg;

    // Writes wait for the FIFO's own write-side reset-busy flag, one extra
    // cycle included
    wire fifo_0_rst_combined = fifo_0_wr_rst_busy || fifo_0_rst_busy_latched;
    wire fifo_1_rst_combined = fifo_1_wr_rst_busy || fifo_1_rst_busy_latched;

    // S01 write enables. TREADY is tied high (README, Errata); a valid beat
    // is written only to the FIFO picked by buffer_select, and only when
    // that FIFO is ready.
    // Capture enable: out of user reset, or started by an armed PPS
    wire capture_enable = !user_reset || pps_detect;
    wire fifo_0_ready = rstn && capture_enable && !fifo_0_rst_combined;
    wire fifo_1_ready = rstn && capture_enable && !fifo_1_rst_combined;
    assign s_axis_tready = 1'b1;
    assign fifo_0_wr_en = s_axis_tvalid && fifo_0_ready && !buffer_select;
    assign fifo_1_wr_en = s_axis_tvalid && fifo_1_ready && buffer_select;

    // capture_enable is combinational; register it so its M00 synchronizer
    // input comes straight from a flop
    always @(posedge clk or negedge rstn) begin
        if (!rstn)
            capture_enable_q <= 1'b0;
        else
            capture_enable_q <= capture_enable;
    end

    // ---------------------------------------------------------------------
    // First-sample timestamps (radio header first_sample_adc_clock)
    // ---------------------------------------------------------------------
    // Each ping-pong FIFO holds exactly one packet fill between resets, but
    // the payload alignment carries the previous fill's last beat into the
    // start of the next packet. The packet's first payload sample is
    // therefore the beat written just before the first write into its own
    // FIFO; its adc_clk_count (last_write_clock) is captured at that first
    // write and sent to M00. The value is stable for a whole fill before the
    // header snapshot reads it, and is not changed again until the FIFO has
    // been drained and reset.
    reg [63:0] last_write_clock;          // adc_clk_count of the latest FIFO write
    reg fifo_0_ts_armed;
    reg fifo_1_ts_armed;
    reg [63:0] fifo_0_ts;
    reg [63:0] fifo_1_ts;
    reg fifo_0_ts_pending;
    reg fifo_1_ts_pending;

    // Capture each FIFO's first-sample timestamp and send it to M00
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            last_write_clock <= 64'h0;
            fifo_0_ts_armed <= 1'b1;
            fifo_1_ts_armed <= 1'b1;
            fifo_0_ts <= 64'h0;
            fifo_1_ts <= 64'h0;
            fifo_0_ts_pending <= 1'b0;
            fifo_1_ts_pending <= 1'b0;
            fifo_0_ts_src <= 64'h0;
            fifo_1_ts_src <= 64'h0;
            fifo_0_ts_send <= 1'b0;
            fifo_1_ts_send <= 1'b0;
        end else begin
            // Handshake: load and send when idle, release once received.
            // Ordered before the capture so a capture in the same cycle
            // leaves pending set and is sent next.
            if (!fifo_0_ts_send && !fifo_0_ts_rcv && fifo_0_ts_pending) begin
                fifo_0_ts_src <= fifo_0_ts;
                fifo_0_ts_send <= 1'b1;
                fifo_0_ts_pending <= 1'b0;
            end else if (fifo_0_ts_send && fifo_0_ts_rcv) begin
                fifo_0_ts_send <= 1'b0;
            end

            if (!fifo_1_ts_send && !fifo_1_ts_rcv && fifo_1_ts_pending) begin
                fifo_1_ts_src <= fifo_1_ts;
                fifo_1_ts_send <= 1'b1;
                fifo_1_ts_pending <= 1'b0;
            end else if (fifo_1_ts_send && fifo_1_ts_rcv) begin
                fifo_1_ts_send <= 1'b0;
            end

            if (fifo_0_wr_en || fifo_1_wr_en) begin
                last_write_clock <= adc_clk_count;
            end

            // Arm on FIFO reset; on the first write after it, capture the
            // clock of the preceding beat (the packet's first payload sample)
            if (fifo_0_reset) begin
                fifo_0_ts_armed <= 1'b1;
            end else if (fifo_0_wr_en && fifo_0_ts_armed) begin
                fifo_0_ts_armed <= 1'b0;
                fifo_0_ts <= last_write_clock;
                fifo_0_ts_pending <= 1'b1;
            end

            if (fifo_1_reset) begin
                fifo_1_ts_armed <= 1'b1;
            end else if (fifo_1_wr_en && fifo_1_ts_armed) begin
                fifo_1_ts_armed <= 1'b0;
                fifo_1_ts <= last_write_clock;
                fifo_1_ts_pending <= 1'b1;
            end
        end
    end

    // ---------------------------------------------------------------------
    // Counter and PPS clock count handshakes (to S00 and M00)
    // ---------------------------------------------------------------------
    // Resample the AXI-readable counters each time their handshake is idle
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            counters_src <= 64'h0;
            counters_send <= 1'b0;
        end else if (!counters_send && !counters_rcv) begin
            counters_src <= {pps_count, received_counter};
            counters_send <= 1'b1;
        end else if (counters_send && counters_rcv) begin
            counters_send <= 1'b0;
        end
    end

    // Resample pps_clock_count each time its handshake is idle
    always @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            pps_clock_count_src <= 64'h0;
            pps_clock_count_send <= 1'b0;
        end else if (!pps_clock_count_send && !pps_clock_count_rcv) begin
            pps_clock_count_src <= pps_clock_count;
            pps_clock_count_send <= 1'b1;
        end else if (pps_clock_count_send && pps_clock_count_rcv) begin
            pps_clock_count_send <= 1'b0;
        end
    end

endmodule

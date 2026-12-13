///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_edge.v
//
// Per-tile PPS edge detector with sub-clock phase measurement
//
// Samples the asynchronous PPS pin on fast_clk, which is 8x the tile clock
// and phase-aligned to it (an MMCM driven by the tile clock), so each PPS
// edge is located to one fast_clk cycle (3.9 ns at 256 MHz). A rising edge
// counts only after the input has been low for QUAL_CYCLES fast cycles; this
// rejects ringing and the undefined power-up state of the board's PPS
// receiver. Each accepted edge, delayed by phase_adjust fast cycles, flips a
// toggle that the tile clock samples; the tile domain turns the flip into a
// one-cycle pps_strobe.
//
// The fast cycle at which the toggle flips is recorded as edge_phase (0-7,
// counted from the tile clock edge). From the PPS edge at the pin to the tile
// clock edge that samples the toggle is
//     (EDGE_LATENCY_FAST + phase_adjust + 8 - edge_phase) fast cycles
// plus the part of a fast cycle before the first sampling edge; pps_strobe
// is high in the tile cycle after that edge. With the PPS and the tile clock
// locked to one reference, edge_phase is the same every second; phase_adjust
// moves it away from the 7-to-0 wrap, where a one-cycle change in the edge
// would move the strobe by a whole tile clock.
//
// Clock domains: fast_clk (sampling) and tile_clk (strobe and status). The
// two are related (fast_clk comes from an MMCM driven by tile_clk), so the
// toggle, edge_phase and tile_tick paths between them are timed, not
// synchronized. pps_async is synchronized by three ASYNC_REG flops;
// phase_adjust is quasi-static and crosses with xpm_cdc_array_single.
//
// Reset/boot: fast_clk logic is held in reset while fast_locked is low or
// tile_resetn is low; the qualifier then needs QUAL_CYCLES of low input
// before the first edge counts.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

module pps_sync_ctrl_edge #(
    // Fast cycles of low input required before a rising edge is accepted
    parameter integer QUAL_CYCLES = 8192,
    parameter integer CDC_SYNC_STAGES = 3
) (
    // Asynchronous PPS pin and the quasi-static phase adjust (0-7 fast cycles)
    input  wire        pps_async,
    input  wire [2:0]  phase_adjust,

    // Fast sampling clock (8x tile_clk, phase-aligned) and its MMCM lock
    input  wire        fast_clk,
    input  wire        fast_locked,

    // Tile clock domain
    input  wire        tile_clk,
    input  wire        tile_resetn,
    output reg         pps_strobe,         // one tile cycle per accepted edge
    output reg  [31:0] edge_count,         // accepted edges since reset
    output reg  [2:0]  edge_phase,         // fast cycle of the last toggle flip
    output reg         edge_valid          // at least one edge since reset
);

    // Fixed fast cycles from the first sampling edge to the toggle flip with
    // phase_adjust 0: three synchronizer flops, the edge compare and the
    // delay stage (see the header)
    localparam integer EDGE_LATENCY_FAST = 4;
    localparam integer QUAL_WIDTH = $clog2(QUAL_CYCLES + 1);

    // ---------------------------------------------------------------------
    // Fast-domain reset: asserted asynchronously, released on fast_clk
    // ---------------------------------------------------------------------
    wire fast_reset_async = !(fast_locked && tile_resetn);
    (* ASYNC_REG = "TRUE" *) reg fast_rst_meta;
    (* ASYNC_REG = "TRUE" *) reg fast_rst_sync;
    always @(posedge fast_clk or posedge fast_reset_async) begin
        if (fast_reset_async) begin
            fast_rst_meta <= 1'b1;
            fast_rst_sync <= 1'b1;
        end else begin
            fast_rst_meta <= 1'b0;
            fast_rst_sync <= fast_rst_meta;
        end
    end

    // Phase adjust into fast_clk (changed only between starts)
    wire [2:0] phase_adjust_fast;
    xpm_cdc_array_single #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_INPUT_REG(0),
        .WIDTH(3)
    ) phase_adjust_cdc (
        .src_clk(1'b0),
        .src_in(phase_adjust),
        .dest_clk(fast_clk),
        .dest_out(phase_adjust_fast)
    );

    // ---------------------------------------------------------------------
    // Tile clock reference: tile_tick toggles every tile cycle, so the fast
    // domain can number its cycles 0-7 from the tile clock edge
    // ---------------------------------------------------------------------
    reg tile_tick;
    always @(posedge tile_clk or negedge tile_resetn) begin
        if (!tile_resetn)
            tile_tick <= 1'b0;
        else
            tile_tick <= !tile_tick;
    end

    // ---------------------------------------------------------------------
    // Fast domain: synchronizer, qualified edge detect, phase count, delay
    // ---------------------------------------------------------------------
    (* ASYNC_REG = "TRUE" *) reg pps_meta0;
    (* ASYNC_REG = "TRUE" *) reg pps_meta1;
    (* ASYNC_REG = "TRUE" *) reg pps_meta2;
    reg pps_prev;
    reg [QUAL_WIDTH-1:0] low_count;     // consecutive low cycles (saturating)
    reg tick_fast;                      // tile_tick one fast cycle later
    reg tick_fast_d;
    reg [2:0] phase_count;              // index of the current fast cycle
    reg delay_pending;                  // edge seen, waiting phase_adjust
    reg [2:0] delay_count;
    reg pps_toggle;                     // flips once per accepted edge
    reg [2:0] flip_phase;               // fast cycle at which it flipped

    // The tile edge is fast cycle 0; tile_tick's new value is first sampled
    // at cycle 1 and compared at cycle 2
    wire tick_changed = (tick_fast != tick_fast_d);
    wire [2:0] phase_next = tick_changed ? 3'd2 : (phase_count + 3'd1);
    wire low_qualified = (low_count >= QUAL_CYCLES);
    wire pps_rise = pps_meta2 && !pps_prev && low_qualified;

    always @(posedge fast_clk) begin
        if (fast_rst_sync) begin
            pps_meta0 <= 1'b0;
            pps_meta1 <= 1'b0;
            pps_meta2 <= 1'b0;
            pps_prev <= 1'b0;
            low_count <= {QUAL_WIDTH{1'b0}};
            tick_fast <= 1'b0;
            tick_fast_d <= 1'b0;
            phase_count <= 3'd0;
            delay_pending <= 1'b0;
            delay_count <= 3'd0;
            pps_toggle <= 1'b0;
            flip_phase <= 3'd0;
        end else begin
            pps_meta0 <= pps_async;
            pps_meta1 <= pps_meta0;
            pps_meta2 <= pps_meta1;
            pps_prev <= pps_meta2;

            if (pps_meta2)
                low_count <= {QUAL_WIDTH{1'b0}};
            else if (!low_qualified)
                low_count <= low_count + 1'b1;

            tick_fast <= tile_tick;
            tick_fast_d <= tick_fast;
            phase_count <= phase_next;

            // Delay the accepted edge by phase_adjust cycles, then flip
            if (pps_rise && !delay_pending) begin
                delay_pending <= 1'b1;
                delay_count <= phase_adjust_fast;
            end else if (delay_pending) begin
                if (delay_count == 3'd0) begin
                    delay_pending <= 1'b0;
                    pps_toggle <= !pps_toggle;
                    flip_phase <= phase_next;
                end else begin
                    delay_count <= delay_count - 3'd1;
                end
            end
        end
    end

    // ---------------------------------------------------------------------
    // Tile domain: strobe, edge count and phase of the last edge
    // ---------------------------------------------------------------------
    // While the fast domain is in reset its toggle is 0; follow it without
    // a strobe so a relock cannot create a false edge
    reg fast_rst_tile;
    reg toggle_tile;
    reg toggle_tile_d;
    always @(posedge tile_clk or negedge tile_resetn) begin
        if (!tile_resetn) begin
            fast_rst_tile <= 1'b1;
            toggle_tile <= 1'b0;
            toggle_tile_d <= 1'b0;
            pps_strobe <= 1'b0;
            edge_count <= 32'h0;
            edge_phase <= 3'd0;
            edge_valid <= 1'b0;
        end else begin
            fast_rst_tile <= fast_rst_sync;
            toggle_tile <= pps_toggle;
            toggle_tile_d <= toggle_tile;
            if (fast_rst_tile) begin
                toggle_tile <= 1'b0;
                toggle_tile_d <= 1'b0;
            end
            pps_strobe <= !fast_rst_tile && (toggle_tile != toggle_tile_d);
            if (!fast_rst_tile && (toggle_tile != toggle_tile_d)) begin
                edge_count <= edge_count + 32'h1;
                edge_phase <= flip_phase;
                edge_valid <= 1'b1;
            end
        end
    end

endmodule

`default_nettype wire

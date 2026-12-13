///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_mmcm_reset.v
//
// Reset control for one PPS sampling MMCM
//
// The MMCM that makes a tile's fast PPS sampling clock is driven by that
// tile's clock, which stops and restarts when the RFDC tile PLL relocks (on
// each RX retune). An MMCM whose input was interrupted may stay unlocked
// until it is reset. When locked has been low for UNLOCK_CYCLES, this pulses
// mmcm_reset for RESET_CYCLES, then waits HOLDOFF_CYCLES for the MMCM to lock
// before trying again. mmcm_reset is also held while resetn is low.
//
// Clock domains: clk only (a free-running clock; locked is synchronized to
// it). Reset/boot: mmcm_reset is high during resetn low.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

module pps_sync_ctrl_mmcm_reset #(
    parameter integer UNLOCK_CYCLES = 1024,      // about 10 us at 97 MHz
    parameter integer RESET_CYCLES = 64,
    parameter integer HOLDOFF_CYCLES = 1048576   // about 11 ms at 97 MHz
) (
    input  wire clk,
    input  wire resetn,
    input  wire locked,
    output wire mmcm_reset
);

    localparam integer TIMER_WIDTH = $clog2(HOLDOFF_CYCLES + RESET_CYCLES + 1);
    localparam integer UNLOCK_WIDTH = $clog2(UNLOCK_CYCLES + 1);

    // Timer counts down through the reset pulse and then the hold-off
    reg [TIMER_WIDTH-1:0] timer;
    reg [UNLOCK_WIDTH-1:0] unlocked_count;

    assign mmcm_reset = !resetn || (timer > HOLDOFF_CYCLES);

    always @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            timer <= {TIMER_WIDTH{1'b0}};
            unlocked_count <= {UNLOCK_WIDTH{1'b0}};
        end else if (timer != {TIMER_WIDTH{1'b0}}) begin
            timer <= timer - 1'b1;
            unlocked_count <= {UNLOCK_WIDTH{1'b0}};
        end else if (locked) begin
            unlocked_count <= {UNLOCK_WIDTH{1'b0}};
        end else if (unlocked_count == UNLOCK_CYCLES) begin
            timer <= HOLDOFF_CYCLES + RESET_CYCLES;
            unlocked_count <= {UNLOCK_WIDTH{1'b0}};
        end else begin
            unlocked_count <= unlocked_count + 1'b1;
        end
    end

endmodule

`default_nettype wire

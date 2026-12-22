///////////////////////////////////////////////////////////////////////////////
// reset_clock_sync.v
//
// Synchronize reset across two clock domains
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module reset_clock_sync 
(
    input wire clk1_in,
    input wire reset_clk0,
    output wire reset_clk1
);

// Plain two-flop synchronizer: assertion and deassertion both pass through
// both flops, so the asynchronous input never drives logic directly.
// Deassertion timing is unchanged; assertion is one clk1_in cycle later.
(* ASYNC_REG = "TRUE" *) reg reset_sync1;
(* ASYNC_REG = "TRUE" *) reg reset_sync2;

initial begin
    reset_sync1 = 1'b0;
    reset_sync2 = 1'b0;
end

// Two stage reset sync for S01 clock domain
always @(posedge clk1_in) begin
    reset_sync1 <= reset_clk0;
    reset_sync2 <= reset_sync1;
end

assign reset_clk1 = reset_sync2;

endmodule
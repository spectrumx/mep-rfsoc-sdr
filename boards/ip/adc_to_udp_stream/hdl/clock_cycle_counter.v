///////////////////////////////////////////////////////////////////////////////
// clock_cycle_counter.v
//
// Free-running count of the cycles of its own clock
//
// Counts every rising edge of clk from the release of resetn (active low,
// asynchronous). adc_to_udp_stream uses it on the ADC clock as the time base
// for the radio header's first-sample and PPS clock counts.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module clock_cycle_counter #
(
    parameter integer COUNTER_WIDTH = 64
)
(
    input wire clk,
    input wire resetn,
    output reg [COUNTER_WIDTH-1 : 0] count
);

always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
        count <= {COUNTER_WIDTH{1'b0}}; // Reset the counter
    end else begin
        count <= count + 1; // One count per clock cycle
    end
end

endmodule

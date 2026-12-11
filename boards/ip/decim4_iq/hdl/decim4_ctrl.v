///////////////////////////////////////////////////////////////////////////////
// decim4_ctrl.v
//
// Output valid of decim4_iq: start flush and fixed latency.
//
// The filter history shifts every clock, so an output beat is only good if
// it and the FLUSH_BEATS input beats before it were all valid: then the
// composite window (139 input samples) holds no sample from before a gap,
// a reset or a capture start.
//
//   run      consecutive valid input beats before this one, saturating at
//            FLUSH_BEATS; cleared by any invalid beat and by reset
//   good     s_valid && run == FLUSH_BEATS
//   m_valid  good delayed by exactly PIPE clocks (no other path)
//
// Small and arithmetic-free on purpose, so the flush and latency rules are
// proved, not just simulated.
//
// Single clock (aclk of decim4_iq); s_valid is the AND of the I and Q
// input tvalids. rstn is synchronous, active low, and clears the run
// counter and the valid delay line, so with continuous valid input the
// first m_valid comes FLUSH_BEATS + PIPE clocks after reset is released.
// Proved by formal/check_decim4_ctrl.v (task f1 of formal/decim4.sby).
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module decim4_ctrl #(
    parameter integer FLUSH_BEATS = 17,
    parameter integer PIPE        = 9
) (
    input  wire clk,
    input  wire rstn,        // synchronous, active low
    input  wire s_valid,
    output wire m_valid
);

    // Run counter wide enough to hold FLUSH_BEATS
    localparam integer RUN_W = $clog2(FLUSH_BEATS + 1);

    // Run counter and valid delay line (bit 0 newest)
    reg [RUN_W-1:0] run  = {RUN_W{1'b0}};
    reg [PIPE-1:0]  pipe = {PIPE{1'b0}};

    wire good = s_valid && (run == FLUSH_BEATS);

    // Count consecutive valid beats; shift good into the delay line
    always @(posedge clk) begin
        if (!rstn) begin
            run  <= {RUN_W{1'b0}};
            pipe <= {PIPE{1'b0}};
        end else begin
            if (!s_valid)
                run <= {RUN_W{1'b0}};
            else if (run != FLUSH_BEATS)
                run <= run + 1'b1;
            pipe <= {pipe[PIPE-2:0], good};
        end
    end

    assign m_valid = pipe[PIPE-1];

endmodule

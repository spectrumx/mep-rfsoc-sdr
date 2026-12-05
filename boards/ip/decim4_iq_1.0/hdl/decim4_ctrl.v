`timescale 1 ns / 1 ps
///////////////////////////////////////////////////////////////////////////////
// decim4_ctrl.v -- output valid of decim4_iq: start flush and fixed latency.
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
// Formal properties: formal/decim4_ctrl_props.sv. Small and arithmetic-free
// on purpose, so the flush and latency rules are proved, not just simulated.
///////////////////////////////////////////////////////////////////////////////

module decim4_ctrl #(
    parameter integer FLUSH_BEATS = 17,
    parameter integer PIPE        = 9
) (
    input  wire clk,
    input  wire rstn,        // synchronous, active low
    input  wire s_valid,
    output wire m_valid
);

    localparam integer RUN_W = $clog2(FLUSH_BEATS + 1);

    reg [RUN_W-1:0] run  = {RUN_W{1'b0}};
    reg [PIPE-1:0]  pipe = {PIPE{1'b0}};

    wire good = s_valid && (run == FLUSH_BEATS);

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

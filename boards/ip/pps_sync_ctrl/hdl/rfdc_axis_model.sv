///////////////////////////////////////////////////////////////////////////////
// rfdc_axis_model.sv
//
//  Behavioral model of one RFDC tile's ADC AXI4-Stream outputs
//  Simulation-only source for pps_rfdc_udp_integration_tb (run by
//  sim_pps_rfdc_udp_integration.bash). Each 64-bit beat carries the tile ID,
//  the lane number, and a 32-bit per-lane sample index, so the testbench
//  can tell which tile and lane a sample came from and whether any were
//  skipped or repeated.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// Behavioral RFDC AXIS source used by the PPS-start integration regression.
// All channels are suppressed while the tile output reset is asserted. After
// release, each channel waits a configurable number of tile-clock cycles and
// then emits a continuous monotonic stream beginning at sample zero.
module rfdc_axis_model #(
    parameter integer TILE_ID = 0,
    parameter integer CHANNELS = 4
) (
    input  wire                         tile_clk,
    input  wire                         tile_resetn,
    input  wire [7:0]                   release_latency,
    output reg  [CHANNELS-1:0]          m_axis_tvalid,
    output wire [CHANNELS*64-1:0]       m_axis_tdata,
    input  wire [CHANNELS-1:0]          m_axis_tready
);

    // Tile tag placed in tdata[63:56] of every beat
    localparam [7:0] TILE_TAG = TILE_ID[7:0];

    // Release-latency counter, stream-active flag, and per-lane sample index
    reg [7:0] latency_count;
    reg active;
    reg [31:0] sample_index [0:CHANNELS-1];
    integer channel;

    // Beat format: {tile tag, lane tag, 16'h0000, sample index[31:0]}
    genvar lane;
    generate
        for (lane = 0; lane < CHANNELS; lane = lane + 1) begin : lane_data
            localparam [7:0] CHANNEL_TAG = lane[7:0];
            assign m_axis_tdata[lane*64 +: 64] = {
                TILE_TAG,
                CHANNEL_TAG,
                16'h0000,
                sample_index[lane]
            };
        end
    endgenerate

    // Reset holds every lane idle at sample zero. After release, count tile
    // clocks up to release_latency, then raise tvalid on all lanes and hold
    // it high; each lane index advances on its own tvalid/tready handshake
    always @(posedge tile_clk or negedge tile_resetn) begin
        if (!tile_resetn) begin
            latency_count <= 8'h00;
            active <= 1'b0;
            m_axis_tvalid <= {CHANNELS{1'b0}};
            for (channel = 0; channel < CHANNELS; channel = channel + 1)
                sample_index[channel] <= 32'h0000_0000;
        end else if (!active) begin
            if (latency_count >= release_latency) begin
                active <= 1'b1;
                m_axis_tvalid <= {CHANNELS{1'b1}};
            end else begin
                latency_count <= latency_count + 1'b1;
            end
        end else begin
            for (channel = 0; channel < CHANNELS; channel = channel + 1) begin
                if (m_axis_tvalid[channel] && m_axis_tready[channel])
                    sample_index[channel] <= sample_index[channel] + 1'b1;
            end
        end
    end

endmodule

`default_nettype wire

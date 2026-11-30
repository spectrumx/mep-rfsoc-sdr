`timescale 1 ns / 1 ps
`default_nettype none

// Minimal model of the existing RFDC-to-UDP capture boundary. It represents
// the two RFDC lanes combined into one adc_to_udp_stream channel, the existing
// next-PPS capture gate, the first FIFO write, and packet availability after a
// small fixed number of accepted pairs. Packet serialization is covered by
// the unchanged adc_to_udp_stream regressions run alongside this test.
module udp_capture_contract_model #(
    parameter integer PACKET_PAIRS = 8
) (
    input  wire          tile_clk,
    input  wire          base_resetn,
    input  wire          pps_async,
    input  wire          software_capture_enable,
    input  wire          legacy_gate_enable,
    input  wire          lane0_tvalid,
    input  wire [63:0]   lane0_tdata,
    output wire          lane0_tready,
    input  wire          lane1_tvalid,
    input  wire [63:0]   lane1_tdata,
    output wire          lane1_tready,
    output wire          capture_open,
    output wire          fifo_write,
    output wire [127:0]  fifo_data,
    output reg           packet_valid
);

    reg pps_meta;
    reg pps_sync;
    reg pps_sync_d;
    reg pps_seen;
    integer packet_pair_count;

    wire pps_rising = pps_sync && !pps_sync_d;

    assign capture_open = software_capture_enable &&
                          (!legacy_gate_enable || pps_seen);
    assign lane0_tready = 1'b1;
    assign lane1_tready = 1'b1;
    assign fifo_write = base_resetn && capture_open &&
                        lane0_tvalid && lane1_tvalid;
    assign fifo_data = {lane1_tdata, lane0_tdata};

    always @(posedge tile_clk or negedge base_resetn) begin
        if (!base_resetn) begin
            pps_meta <= 1'b0;
            pps_sync <= 1'b0;
            pps_sync_d <= 1'b0;
            pps_seen <= 1'b0;
            packet_pair_count <= 0;
            packet_valid <= 1'b0;
        end else begin
            pps_meta <= pps_async;
            pps_sync <= pps_meta;
            pps_sync_d <= pps_sync;
            packet_valid <= 1'b0;

            if (!legacy_gate_enable)
                pps_seen <= 1'b0;
            else if (pps_rising)
                pps_seen <= 1'b1;

            if (!software_capture_enable) begin
                packet_pair_count <= 0;
            end else if (fifo_write) begin
                if (packet_pair_count == PACKET_PAIRS-1) begin
                    packet_pair_count <= 0;
                    packet_valid <= 1'b1;
                end else begin
                    packet_pair_count <= packet_pair_count + 1;
                end
            end
        end
    end

endmodule

`default_nettype wire

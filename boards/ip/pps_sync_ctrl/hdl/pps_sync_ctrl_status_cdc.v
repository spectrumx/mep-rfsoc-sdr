///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_status_cdc.v
//
// Status bundle crossing for pps_sync_ctrl_axi
//
// Sends src_data to dest_clk as one xpm_cdc_handshake bundle each time it
// differs from the last bundle sent, so dest_data always holds a value that
// existed in the source domain (never a mix of two). Used for the per-tile
// PPS edge count and phase, which change once per second.
//
// Clock domains: src_clk (source) and dest_clk (destination), unrelated.
// Reset/boot: dest_data is zero until the first bundle arrives.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

module pps_sync_ctrl_status_cdc #(
    parameter integer WIDTH = 36,
    parameter integer CDC_SYNC_STAGES = 3
) (
    input  wire             src_clk,
    input  wire             src_resetn,
    input  wire [WIDTH-1:0] src_data,
    input  wire             dest_clk,
    input  wire             dest_resetn,
    output reg  [WIDTH-1:0] dest_data
);

    // Source side: send on change, hold until received, release
    localparam [1:0] IDLE = 2'd0;
    localparam [1:0] ASSERT = 2'd1;
    localparam [1:0] RELEASE = 2'd2;

    reg [1:0] state;
    reg [WIDTH-1:0] payload;
    reg [WIDTH-1:0] last_sent;
    reg send;
    wire received;
    wire [WIDTH-1:0] dest_payload;
    wire dest_valid;

    always @(posedge src_clk or negedge src_resetn) begin
        if (!src_resetn) begin
            state <= IDLE;
            payload <= {WIDTH{1'b0}};
            last_sent <= {WIDTH{1'b0}};
            send <= 1'b0;
        end else begin
            case (state)
                IDLE: begin
                    send <= 1'b0;
                    if (src_data != last_sent) begin
                        payload <= src_data;
                        send <= 1'b1;
                        state <= ASSERT;
                    end
                end
                ASSERT: begin
                    send <= 1'b1;
                    if (received) begin
                        send <= 1'b0;
                        last_sent <= payload;
                        state <= RELEASE;
                    end
                end
                RELEASE: begin
                    send <= 1'b0;
                    if (!received)
                        state <= IDLE;
                end
                default: begin
                    send <= 1'b0;
                    state <= IDLE;
                end
            endcase
        end
    end

    // Bundle handshake; dest_req pulses once per received bundle
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(WIDTH)
    ) bundle_cdc (
        .src_clk(src_clk),
        .src_in(payload),
        .src_send(send),
        .src_rcv(received),
        .dest_clk(dest_clk),
        .dest_out(dest_payload),
        .dest_req(dest_valid),
        .dest_ack(1'b0)
    );

    // Destination side: keep the latest bundle
    always @(posedge dest_clk or negedge dest_resetn) begin
        if (!dest_resetn)
            dest_data <= {WIDTH{1'b0}};
        else if (dest_valid)
            dest_data <= dest_payload;
    end

endmodule

`default_nettype wire

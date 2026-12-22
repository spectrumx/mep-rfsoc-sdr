///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_tile.v
//
// Per-tile controlled stream reset for pps_sync_ctrl
//
// Runs entirely in tile_clk with tile_base_resetn as its asynchronous
// reset. An arm command latches the arm generation and holds
// controlled_resetn low. A go event carrying the same generation, sent by
// the timing domain well away from any PPS edge, enables the start; the next
// pps_strobe (this tile's own PPS edge detector, pps_sync_ctrl_edge) sets the
// sticky started flag, which releases the reset on the following tile clock
// edge. Both tiles receive the go event in the same second, so both start on
// the same PPS edge. Disarm or controlled_enable low (bypass) returns the
// reset to its base reset. An event received before start, while not armed
// for that generation, raises generation_mismatch_error.
//
// Command and event requests use the XPM handshakes' external destination
// acknowledge: each request is acknowledged once it has been consumed.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// One RFDC stream-reset controller. Command and event payloads arrive through
// XPM handshakes instantiated by pps_sync_ctrl, so each multibit bundle
// is stable while it is sampled in this clock domain.
module pps_sync_ctrl_tile #(
    // Arm generation and PPS sequence widths (match pps_sync_ctrl)
    parameter integer GENERATION_WIDTH = 8,
    parameter integer PPS_SEQUENCE_WIDTH = 32
) (
    // Tile clock domain: clock, base reset, and synchronized controls
    input  wire                              tile_clk,
    input  wire                              tile_base_resetn,
    input  wire                              controlled_enable,
    input  wire                              clear_errors,
    input  wire                              pps_strobe,

    // Command handshake: payload {opcode[1:0], generation}
    input  wire                              command_req,
    input  wire [GENERATION_WIDTH+1:0]       command_payload,
    output reg                               command_ack,

    // Go event handshake: payload {generation, PPS sequence of the start}
    input  wire                              event_req,
    input  wire [GENERATION_WIDTH+PPS_SEQUENCE_WIDTH-1:0]
                                                event_payload,
    output reg                               event_ack,

    // Controlled reset and tile status (tile clock domain)
    output wire                              controlled_resetn,
    output reg                               armed,
    output reg                               started,
    output reg  [GENERATION_WIDTH-1:0]       arm_generation,
    output reg  [PPS_SEQUENCE_WIDTH-1:0]     accepted_pps_sequence,
    output reg                               generation_mismatch_error
);

    // Command opcodes (match pps_sync_ctrl)
    localparam [1:0] COMMAND_ARM = 2'b01;
    localparam [1:0] COMMAND_DISARM = 2'b10;

    // Unpack command and event bundles
    wire [1:0] command_opcode =
        command_payload[GENERATION_WIDTH+1:GENERATION_WIDTH];
    wire [GENERATION_WIDTH-1:0] command_generation =
        command_payload[GENERATION_WIDTH-1:0];
    wire [GENERATION_WIDTH-1:0] event_arm_generation =
        event_payload[GENERATION_WIDTH+PPS_SEQUENCE_WIDTH-1:
                      PPS_SEQUENCE_WIDTH];
    wire [PPS_SEQUENCE_WIDTH-1:0] event_pps_sequence =
        event_payload[PPS_SEQUENCE_WIDTH-1:0];

    // Base reset always has direct authority. Controller-driven assertion and
    // PPS-driven deassertion both originate in tile-clocked state. Bypass (the
    // inverse of controlled_enable) can never introduce a reset assertion.
    assign controlled_resetn = tile_base_resetn &&
                               (!controlled_enable || !armed || started);

    // Start enabled by the go event; the next pps_strobe starts the tile
    reg go;

    // Tile arm/start state and handshake acknowledges
    always @(posedge tile_clk or negedge tile_base_resetn) begin
        if (!tile_base_resetn) begin
            command_ack <= 1'b0;
            event_ack <= 1'b0;
            armed <= 1'b0;
            go <= 1'b0;
            started <= 1'b0;
            arm_generation <= {GENERATION_WIDTH{1'b0}};
            accepted_pps_sequence <= {PPS_SEQUENCE_WIDTH{1'b0}};
            generation_mismatch_error <= 1'b0;
        end else begin
            // Complete each external XPM destination handshake only after the
            // local command/event has been consumed.
            if (!command_req)
                command_ack <= 1'b0;
            if (!event_req)
                event_ack <= 1'b0;

            if (clear_errors)
                generation_mismatch_error <= 1'b0;

            // Bypass: clear arm/start state and errors
            if (!controlled_enable) begin
                armed <= 1'b0;
                go <= 1'b0;
                started <= 1'b0;
                generation_mismatch_error <= 1'b0;

                // Commands/events arriving while bypass takes effect are
                // acknowledged so neither source handshake can deadlock.
                if (command_req && !command_ack)
                    command_ack <= 1'b1;
                if (event_req && !event_ack)
                    event_ack <= 1'b1;
            end else begin
                // Arm or disarm command
                if (command_req && !command_ack) begin
                    command_ack <= 1'b1;
                    case (command_opcode)
                        COMMAND_ARM: begin
                            armed <= 1'b1;
                            go <= 1'b0;
                            started <= 1'b0;
                            arm_generation <= command_generation;
                            accepted_pps_sequence <=
                                {PPS_SEQUENCE_WIDTH{1'b0}};
                            generation_mismatch_error <= 1'b0;
                        end
                        COMMAND_DISARM: begin
                            armed <= 1'b0;
                            go <= 1'b0;
                            started <= 1'b0;
                            generation_mismatch_error <= 1'b0;
                        end
                        default: begin
                            // Invalid opcodes are filtered in the timing
                            // domain. A defensive default leaves state alone.
                        end
                    endcase
                end

                // Go event: enable the start only if armed for this generation
                if (event_req && !event_ack) begin
                    event_ack <= 1'b1;
                    if (armed && !started &&
                        (event_arm_generation == arm_generation)) begin
                        go <= 1'b1;
                        accepted_pps_sequence <= event_pps_sequence;
                    end else if (!started) begin
                        generation_mismatch_error <= 1'b1;
                    end
                end

                // Start on this tile's next PPS edge after the go event
                if (armed && go && !started && pps_strobe) begin
                    started <= 1'b1;
                    go <= 1'b0;
                end
            end
        end
    end

endmodule

`default_nettype wire

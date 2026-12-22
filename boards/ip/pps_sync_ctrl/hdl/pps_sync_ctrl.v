///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl.v
//
// PPS-aligned reset release for two RFDC tile clock domains
//
// Arms two pps_sync_ctrl_tile instances (tile 0 and tile 2) with a new arm
// generation, then releases both controlled resets on the same PPS edge.
// Each tile detects the PPS edge on its own clock (pps_sync_ctrl_edge, at
// 8x the tile clock), so the release is a fixed number of tile clocks after
// the edge, plus the edge's measured position within the clock. The timing
// domain only decides which edge: once both tiles hold the arm, it sends a
// go event at least GO_GUARD_CYCLES after a PPS edge and no later than
// GO_LATE_CYCLES (or at any time once the PPS has been absent for
// PPS_ABSENT_CYCLES), so both tiles take the go well inside one second and
// start on the next edge.
//
// Clock domains: timing_clk (commands, go timing, PPS count, errors),
// tile0_clk / tile2_clk (one tile controller each) and tile0_fast_clk /
// tile2_fast_clk (PPS sampling, 8x each tile clock).
//
// CDC: pps_async is synchronized into timing_clk (count and go timing only)
// and into each fast clock. Arm/disarm commands and go events cross to each
// tile as xpm_cdc_handshake bundles. The controlled-mode level and the
// generation-mismatch clear cross with xpm_cdc_single / xpm_cdc_pulse;
// one-bit tile state returns to timing_clk through xpm_cdc_single.
//
// Reset/boot: controlled mode is enabled only when timing_resetn is high
// and bypass is low; otherwise each controlled reset follows its base
// reset. late_arm_error is kept in the status for compatibility and is
// never set: an arm waits for the next valid go time instead.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// Event-aligned PPS controller core. This module intentionally has no AXI4-
// Lite interface; the register/control-plane wrapper is pps_sync_ctrl_axi.
// arm_cmd, disarm_cmd, clear_error_mask, and bypass are synchronous to
// timing_clk.
module pps_sync_ctrl #(
    // Arm generation and PPS counter widths, XPM synchronizer depth
    parameter integer GENERATION_WIDTH = 8,
    parameter integer PPS_SEQUENCE_WIDTH = 32,
    parameter integer CDC_SYNC_STAGES = 3,
    // Go window in timing_clk cycles (defaults for about 97 MHz) and the
    // fast-clock low time that qualifies a PPS rising edge
    parameter integer GO_GUARD_CYCLES = 97000,          // 1 ms after an edge
    parameter integer GO_LATE_CYCLES = 87000000,        // 0.9 s after an edge
    parameter integer PPS_ABSENT_CYCLES = 145000000,    // 1.5 s: PPS absent
    parameter integer QUAL_CYCLES = 8192                // 32 us at 256 MHz
) (
    // Timing clock domain and asynchronous PPS input
    input  wire                              timing_clk,
    input  wire                              timing_resetn,
    input  wire                              pps_async,
    output wire                              pps_level,   // synchronized PPS

    // Fast PPS sampling clocks (8x each tile clock) and their MMCM locks;
    // phase adjust per tile (0-7 fast cycles, quasi-static)
    input  wire                              tile0_fast_clk,
    input  wire                              tile0_fast_locked,
    input  wire [2:0]                        tile0_phase_adjust,
    input  wire                              tile2_fast_clk,
    input  wire                              tile2_fast_locked,
    input  wire [2:0]                        tile2_phase_adjust,

    // Timing-domain controls; arm/disarm are taken only when cmd_ready
    input  wire                              bypass,
    input  wire                              arm_cmd,
    input  wire                              disarm_cmd,
    input  wire [2:0]                        clear_error_mask,
    output wire                              cmd_ready,

    // Tile 0 clock domain (*_timing outputs are synchronized to timing_clk)
    input  wire                              tile0_clk,
    input  wire                              tile0_base_resetn,
    output wire                              tile0_controlled_resetn,
    output wire                              tile0_armed,
    output wire                              tile0_started,
    output wire                              tile0_armed_timing,
    output wire                              tile0_started_timing,
    output wire [GENERATION_WIDTH-1:0]       tile0_arm_generation,
    output wire [PPS_SEQUENCE_WIDTH-1:0]     tile0_accepted_pps_sequence,
    output wire                              tile0_pps_strobe,
    output wire [31:0]                       tile0_edge_count,
    output wire [2:0]                        tile0_edge_phase,
    output wire                              tile0_edge_valid,

    // Tile 2 clock domain (*_timing outputs are synchronized to timing_clk)
    input  wire                              tile2_clk,
    input  wire                              tile2_base_resetn,
    output wire                              tile2_controlled_resetn,
    output wire                              tile2_armed,
    output wire                              tile2_started,
    output wire                              tile2_armed_timing,
    output wire                              tile2_started_timing,
    output wire [GENERATION_WIDTH-1:0]       tile2_arm_generation,
    output wire [PPS_SEQUENCE_WIDTH-1:0]     tile2_accepted_pps_sequence,
    output wire                              tile2_pps_strobe,
    output wire [31:0]                       tile2_edge_count,
    output wire [2:0]                        tile2_edge_phase,
    output wire                              tile2_edge_valid,

    // Timing clock domain counters, status, and sticky errors
    output reg  [GENERATION_WIDTH-1:0]       arm_generation,
    output reg  [PPS_SEQUENCE_WIDTH-1:0]     pps_sequence,
    output reg  [PPS_SEQUENCE_WIDTH-1:0]     accepted_pps_sequence,
    output wire                              arm_pending,
    output wire                              both_armed,
    output wire                              both_started,
    output reg                               late_arm_error,
    output reg                               invalid_command_error,
    output wire                              generation_mismatch_error
);

    // Command bundle {opcode, generation}; event bundle {generation, PPS seq}
    localparam [1:0] COMMAND_ARM = 2'b01;
    localparam [1:0] COMMAND_DISARM = 2'b10;
    localparam integer COMMAND_WIDTH = GENERATION_WIDTH + 2;
    localparam integer EVENT_WIDTH = GENERATION_WIDTH + PPS_SEQUENCE_WIDTH;

    // Handshake transfer states (shared by command and event transfers)
    localparam [1:0] TRANSFER_IDLE = 2'd0;
    localparam [1:0] TRANSFER_ASSERT = 2'd1;
    localparam [1:0] TRANSFER_RELEASE = 2'd2;

    // PPS rising-edge detect in timing_clk (count and go timing only)
    wire pps_synchronized;
    reg pps_synchronized_d;
    wire pps_rising = pps_synchronized && !pps_synchronized_d;
    assign pps_level = pps_synchronized;

    // timing_clk cycles since the last PPS edge (saturating; starts
    // saturated, as if the PPS were absent) and the go window
    localparam integer SINCE_WIDTH = $clog2(PPS_ABSENT_CYCLES + 1);
    reg [SINCE_WIDTH-1:0] since_pps;
    wire go_window_open =
        (since_pps >= GO_GUARD_CYCLES) &&
        ((since_pps <= GO_LATE_CYCLES) || (since_pps >= PPS_ABSENT_CYCLES));

    // Command transfer to both tiles
    reg [1:0] command_state;
    reg [COMMAND_WIDTH-1:0] command_payload;
    reg command_send;
    reg command_is_arm;
    wire tile0_command_received;
    wire tile2_command_received;
    wire [COMMAND_WIDTH-1:0] tile0_command_payload;
    wire [COMMAND_WIDTH-1:0] tile2_command_payload;
    wire tile0_command_req;
    wire tile2_command_req;
    wire tile0_command_ack;
    wire tile2_command_ack;

    // Go event transfer to both tiles
    reg [1:0] event_state;
    reg [EVENT_WIDTH-1:0] event_payload;
    reg event_send;
    wire tile0_event_received;
    wire tile2_event_received;
    wire [EVENT_WIDTH-1:0] tile0_event_payload;
    wire [EVENT_WIDTH-1:0] tile2_event_payload;
    wire tile0_event_req;
    wire tile2_event_req;
    wire tile0_event_ack;
    wire tile2_event_ack;

    // Arm tracking: pending (waiting for the go window) and acknowledged by
    // both tiles
    reg arm_pending_reg;
    reg both_arm_acknowledged;

    // Controlled-mode enable, error clear, and mismatch signals
    wire controlled_enable_timing = timing_resetn && !bypass;
    wire tile0_controlled_enable;
    wire tile2_controlled_enable;
    wire tile0_clear_errors;
    wire tile2_clear_errors;
    wire tile0_mismatch;
    wire tile2_mismatch;
    wire tile0_mismatch_timing;
    wire tile2_mismatch_timing;

    // Status outputs; commands are accepted only when both transfers are idle
    assign arm_pending = arm_pending_reg;
    assign both_armed = both_arm_acknowledged &&
                        tile0_armed_timing && tile2_armed_timing;
    assign both_started = tile0_started_timing && tile2_started_timing;
    assign generation_mismatch_error = tile0_mismatch_timing ||
                                       tile2_mismatch_timing;
    assign cmd_ready = (command_state == TRANSFER_IDLE) &&
                       (event_state == TRANSFER_IDLE);

    // PPS is asynchronous data. It is never used in a clock expression and
    // src_clk is intentionally tied low because SRC_INPUT_REG is disabled.
    xpm_cdc_single #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_INPUT_REG(0)
    ) pps_level_cdc (
        .src_clk(1'b0),
        .src_in(pps_async),
        .dest_clk(timing_clk),
        .dest_out(pps_synchronized)
    );

    // Synchronize the inverse of bypass. XPM synchronizers initialize to zero,
    // so startup and timing reset both resolve to the safe bypass state.
    xpm_cdc_single #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_INPUT_REG(1)
    ) tile0_mode_cdc (
        .src_clk(timing_clk),
        .src_in(controlled_enable_timing),
        .dest_clk(tile0_clk),
        .dest_out(tile0_controlled_enable)
    );

    xpm_cdc_single #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_INPUT_REG(1)
    ) tile2_mode_cdc (
        .src_clk(timing_clk),
        .src_in(controlled_enable_timing),
        .dest_clk(tile2_clk),
        .dest_out(tile2_controlled_enable)
    );

    // Generation-mismatch clear is a timing-clock pulse, so unlike raw PPS it
    // is a valid source for XPM pulse transfer into each tile domain.
    xpm_cdc_pulse #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .REG_OUTPUT(1),
        .RST_USED(1),
        .SIM_ASSERT_CHK(0)
    ) tile0_clear_errors_cdc (
        .src_clk(timing_clk),
        .src_pulse(clear_error_mask[1]),
        .dest_clk(tile0_clk),
        .src_rst(!timing_resetn),
        .dest_rst(!tile0_base_resetn),
        .dest_pulse(tile0_clear_errors)
    );

    xpm_cdc_pulse #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .REG_OUTPUT(1),
        .RST_USED(1),
        .SIM_ASSERT_CHK(0)
    ) tile2_clear_errors_cdc (
        .src_clk(timing_clk),
        .src_pulse(clear_error_mask[1]),
        .dest_clk(tile2_clk),
        .src_rst(!timing_resetn),
        .dest_rst(!tile2_base_resetn),
        .dest_pulse(tile2_clear_errors)
    );

    // One command packet is held until both tile domains acknowledge it.
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(1),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(COMMAND_WIDTH)
    ) tile0_command_cdc (
        .src_clk(timing_clk),
        .src_in(command_payload),
        .src_send(command_send),
        .src_rcv(tile0_command_received),
        .dest_clk(tile0_clk),
        .dest_out(tile0_command_payload),
        .dest_req(tile0_command_req),
        .dest_ack(tile0_command_ack)
    );

    xpm_cdc_handshake #(
        .DEST_EXT_HSK(1),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(COMMAND_WIDTH)
    ) tile2_command_cdc (
        .src_clk(timing_clk),
        .src_in(command_payload),
        .src_send(command_send),
        .src_rcv(tile2_command_received),
        .dest_clk(tile2_clk),
        .dest_out(tile2_command_payload),
        .dest_req(tile2_command_req),
        .dest_ack(tile2_command_ack)
    );

    // The accepted PPS event and both generation fields cross as stable
    // handshake bundles rather than as independently synchronized bits.
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(1),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(EVENT_WIDTH)
    ) tile0_event_cdc (
        .src_clk(timing_clk),
        .src_in(event_payload),
        .src_send(event_send),
        .src_rcv(tile0_event_received),
        .dest_clk(tile0_clk),
        .dest_out(tile0_event_payload),
        .dest_req(tile0_event_req),
        .dest_ack(tile0_event_ack)
    );

    xpm_cdc_handshake #(
        .DEST_EXT_HSK(1),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(EVENT_WIDTH)
    ) tile2_event_cdc (
        .src_clk(timing_clk),
        .src_in(event_payload),
        .src_send(event_send),
        .src_rcv(tile2_event_received),
        .dest_clk(tile2_clk),
        .dest_out(tile2_event_payload),
        .dest_req(tile2_event_req),
        .dest_ack(tile2_event_ack)
    );

    // Per-tile PPS edge detectors
    pps_sync_ctrl_edge #(
        .QUAL_CYCLES(QUAL_CYCLES),
        .CDC_SYNC_STAGES(CDC_SYNC_STAGES)
    ) tile0_edge (
        .pps_async(pps_async),
        .phase_adjust(tile0_phase_adjust),
        .fast_clk(tile0_fast_clk),
        .fast_locked(tile0_fast_locked),
        .tile_clk(tile0_clk),
        .tile_resetn(tile0_base_resetn),
        .pps_strobe(tile0_pps_strobe),
        .edge_count(tile0_edge_count),
        .edge_phase(tile0_edge_phase),
        .edge_valid(tile0_edge_valid)
    );

    pps_sync_ctrl_edge #(
        .QUAL_CYCLES(QUAL_CYCLES),
        .CDC_SYNC_STAGES(CDC_SYNC_STAGES)
    ) tile2_edge (
        .pps_async(pps_async),
        .phase_adjust(tile2_phase_adjust),
        .fast_clk(tile2_fast_clk),
        .fast_locked(tile2_fast_locked),
        .tile_clk(tile2_clk),
        .tile_resetn(tile2_base_resetn),
        .pps_strobe(tile2_pps_strobe),
        .edge_count(tile2_edge_count),
        .edge_phase(tile2_edge_phase),
        .edge_valid(tile2_edge_valid)
    );

    // Tile 0 stream-reset controller
    pps_sync_ctrl_tile #(
        .GENERATION_WIDTH(GENERATION_WIDTH),
        .PPS_SEQUENCE_WIDTH(PPS_SEQUENCE_WIDTH)
    ) tile0_controller (
        .tile_clk(tile0_clk),
        .tile_base_resetn(tile0_base_resetn),
        .controlled_enable(tile0_controlled_enable),
        .clear_errors(tile0_clear_errors),
        .pps_strobe(tile0_pps_strobe),
        .command_req(tile0_command_req),
        .command_payload(tile0_command_payload),
        .command_ack(tile0_command_ack),
        .event_req(tile0_event_req),
        .event_payload(tile0_event_payload),
        .event_ack(tile0_event_ack),
        .controlled_resetn(tile0_controlled_resetn),
        .armed(tile0_armed),
        .started(tile0_started),
        .arm_generation(tile0_arm_generation),
        .accepted_pps_sequence(tile0_accepted_pps_sequence),
        .generation_mismatch_error(tile0_mismatch)
    );

    // Tile 2 stream-reset controller
    pps_sync_ctrl_tile #(
        .GENERATION_WIDTH(GENERATION_WIDTH),
        .PPS_SEQUENCE_WIDTH(PPS_SEQUENCE_WIDTH)
    ) tile2_controller (
        .tile_clk(tile2_clk),
        .tile_base_resetn(tile2_base_resetn),
        .controlled_enable(tile2_controlled_enable),
        .clear_errors(tile2_clear_errors),
        .pps_strobe(tile2_pps_strobe),
        .command_req(tile2_command_req),
        .command_payload(tile2_command_payload),
        .command_ack(tile2_command_ack),
        .event_req(tile2_event_req),
        .event_payload(tile2_event_payload),
        .event_ack(tile2_event_ack),
        .controlled_resetn(tile2_controlled_resetn),
        .armed(tile2_armed),
        .started(tile2_started),
        .arm_generation(tile2_arm_generation),
        .accepted_pps_sequence(tile2_accepted_pps_sequence),
        .generation_mismatch_error(tile2_mismatch)
    );

    // One-bit state returns to the timing domain. Multibit generation/sequence
    // values remain in their owning domains; pps_sync_ctrl_axi publishes them
    // to AXI through its own stable-bundle handshakes.
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1)) tile0_armed_cdc (
        .src_clk(tile0_clk), .src_in(tile0_armed), .dest_clk(timing_clk),
        .dest_out(tile0_armed_timing));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1)) tile2_armed_cdc (
        .src_clk(tile2_clk), .src_in(tile2_armed), .dest_clk(timing_clk),
        .dest_out(tile2_armed_timing));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1)) tile0_started_cdc (
        .src_clk(tile0_clk), .src_in(tile0_started), .dest_clk(timing_clk),
        .dest_out(tile0_started_timing));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1)) tile2_started_cdc (
        .src_clk(tile2_clk), .src_in(tile2_started), .dest_clk(timing_clk),
        .dest_out(tile2_started_timing));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1)) tile0_mismatch_cdc (
        .src_clk(tile0_clk), .src_in(tile0_mismatch), .dest_clk(timing_clk),
        .dest_out(tile0_mismatch_timing));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(1)) tile2_mismatch_cdc (
        .src_clk(tile2_clk), .src_in(tile2_mismatch), .dest_clk(timing_clk),
        .dest_out(tile2_mismatch_timing));

    // Timing-domain command, go event, and error control
    always @(posedge timing_clk or negedge timing_resetn) begin
        if (!timing_resetn) begin
            pps_synchronized_d <= 1'b0;
            since_pps <= PPS_ABSENT_CYCLES;
            pps_sequence <= {PPS_SEQUENCE_WIDTH{1'b0}};
            accepted_pps_sequence <= {PPS_SEQUENCE_WIDTH{1'b0}};
            arm_generation <= {GENERATION_WIDTH{1'b0}};
            command_state <= TRANSFER_IDLE;
            command_payload <= {COMMAND_WIDTH{1'b0}};
            command_send <= 1'b0;
            command_is_arm <= 1'b0;
            event_state <= TRANSFER_IDLE;
            event_payload <= {EVENT_WIDTH{1'b0}};
            event_send <= 1'b0;
            arm_pending_reg <= 1'b0;
            both_arm_acknowledged <= 1'b0;
            late_arm_error <= 1'b0;
            invalid_command_error <= 1'b0;
        end else begin
            pps_synchronized_d <= pps_synchronized;
            if (pps_rising)
                since_pps <= {SINCE_WIDTH{1'b0}};
            else if (since_pps < PPS_ABSENT_CYCLES)
                since_pps <= since_pps + 1'b1;

            // Clear late-arm (mask bit 0) and invalid-command (bit 2) errors.
            // Bit 1 reaches the tiles through the clear_errors pulse transfers.
            if (clear_error_mask[0])
                late_arm_error <= 1'b0;
            if (clear_error_mask[2])
                invalid_command_error <= 1'b0;

            // Command transfer: send one arm/disarm bundle to both tiles, wait
            // for both to receive it, then for both handshakes to return idle
            case (command_state)
                TRANSFER_IDLE: begin
                    command_send <= 1'b0;
                    // Arm: issue the next generation
                    if (arm_cmd && !disarm_cmd && !bypass &&
                        (event_state == TRANSFER_IDLE)) begin
                        arm_generation <= arm_generation +
                                          {{(GENERATION_WIDTH-1){1'b0}}, 1'b1};
                        command_payload <= {
                            COMMAND_ARM,
                            arm_generation +
                                {{(GENERATION_WIDTH-1){1'b0}}, 1'b1}
                        };
                        command_is_arm <= 1'b1;
                        command_send <= 1'b1;
                        command_state <= TRANSFER_ASSERT;
                        arm_pending_reg <= 1'b1;
                        both_arm_acknowledged <= 1'b0;
                    // Disarm: resend the current generation
                    end else if (disarm_cmd && !arm_cmd &&
                                 (event_state == TRANSFER_IDLE)) begin
                        command_payload <= {COMMAND_DISARM, arm_generation};
                        command_is_arm <= 1'b0;
                        command_send <= 1'b1;
                        command_state <= TRANSFER_ASSERT;
                        arm_pending_reg <= 1'b0;
                        both_arm_acknowledged <= 1'b0;
                    // Arm and disarm together, arm in bypass, or event busy
                    end else if (arm_cmd || disarm_cmd) begin
                        invalid_command_error <= 1'b1;
                    end
                end
                TRANSFER_ASSERT: begin
                    command_send <= 1'b1;
                    // Hold send until both tiles have received the bundle
                    if (tile0_command_received && tile2_command_received) begin
                        command_send <= 1'b0;
                        command_state <= TRANSFER_RELEASE;
                        if (command_is_arm)
                            both_arm_acknowledged <= 1'b1;
                    end
                end
                TRANSFER_RELEASE: begin
                    command_send <= 1'b0;
                    if (!tile0_command_received && !tile2_command_received)
                        command_state <= TRANSFER_IDLE;
                end
                default: begin
                    command_state <= TRANSFER_IDLE;
                    command_send <= 1'b0;
                end
            endcase

            // Go transfer: once both tiles hold the arm and the go window is
            // open, send {arm generation, PPS sequence of the next edge}
            case (event_state)
                TRANSFER_IDLE: begin
                    event_send <= 1'b0;
                    if (go_window_open && !pps_rising && arm_pending_reg &&
                        both_arm_acknowledged && tile0_armed_timing &&
                        tile2_armed_timing) begin
                        event_payload <= {
                            arm_generation,
                            pps_sequence +
                                {{(PPS_SEQUENCE_WIDTH-1){1'b0}}, 1'b1}
                        };
                        accepted_pps_sequence <= pps_sequence +
                            {{(PPS_SEQUENCE_WIDTH-1){1'b0}}, 1'b1};
                        event_send <= 1'b1;
                        event_state <= TRANSFER_ASSERT;
                        arm_pending_reg <= 1'b0;
                    end
                end
                TRANSFER_ASSERT: begin
                    event_send <= 1'b1;
                    if (tile0_event_received && tile2_event_received) begin
                        event_send <= 1'b0;
                        event_state <= TRANSFER_RELEASE;
                    end
                end
                TRANSFER_RELEASE: begin
                    event_send <= 1'b0;
                    if (!tile0_event_received && !tile2_event_received)
                        event_state <= TRANSFER_IDLE;
                end
                default: begin
                    event_state <= TRANSFER_IDLE;
                    event_send <= 1'b0;
                end
            endcase

            // Count every synchronized PPS rising edge
            if (pps_rising)
                pps_sequence <= pps_sequence +
                    {{(PPS_SEQUENCE_WIDTH-1){1'b0}}, 1'b1};

            // Commands while busy, or arm and disarm together, are invalid
            if ((arm_cmd || disarm_cmd) && !cmd_ready)
                invalid_command_error <= 1'b1;
            if (arm_cmd && disarm_cmd)
                invalid_command_error <= 1'b1;

            // Bypass cancels any pending arm
            if (bypass) begin
                arm_pending_reg <= 1'b0;
                both_arm_acknowledged <= 1'b0;
            end
        end
    end

endmodule

`default_nettype wire

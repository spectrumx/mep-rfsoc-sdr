///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_axi.v
//
// AXI4-Lite register interface for the PPS sync controller
//
// Wraps pps_sync_ctrl with the register map in ../README.md. Clock
// domains: s00_axi_aclk (registers), timing_clk (core control, go timing
// and the fast-clock MMCM resets), tile0_clk and tile2_clk (controlled RFDC
// stream resets and PPS strobes), tile0_fast_clk and tile2_fast_clk (PPS
// sampling at 8x the tile clocks).
//
// AW and W are captured independently. COMMAND and ERROR_STATUS writes
// cross to timing_clk through an acknowledged xpm_cdc_handshake, and
// their B response is held until the timing domain has taken them.
// CONTROL.BYPASS crosses as a level. Status is published from timing_clk
// as one snapshot (on change and on a periodic refresh); reads return
// the latest snapshot. Each tile's PPS edge count and phase cross from its
// tile clock as one bundle whenever they change.
//
// Reset/boot: BYPASS resets to 1, so the controlled resets follow their
// base resets until software clears BYPASS and arms a generation.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// AXI4-Lite control-plane wrapper for the event-aligned PPS controller.
// AXI commands cross into timing_clk as one acknowledged bundle; status crosses
// back as one atomic snapshot. The core's discrete command/status interface is
// intentionally contained inside this wrapper.
module pps_sync_ctrl_axi #(
    // AXI4-Lite slave bus parameters
    parameter integer C_S00_AXI_DATA_WIDTH = 32,
    parameter integer C_S00_AXI_ADDR_WIDTH = 7,
    // Core parameters (status snapshot packing assumes widths 8 and 32)
    parameter integer GENERATION_WIDTH = 8,
    parameter integer PPS_SEQUENCE_WIDTH = 32,
    parameter integer CDC_SYNC_STAGES = 3,
    // Go window (timing_clk cycles) and PPS qualification (fast cycles);
    // see pps_sync_ctrl
    parameter integer GO_GUARD_CYCLES = 97000,
    parameter integer GO_LATE_CYCLES = 87000000,
    parameter integer PPS_ABSENT_CYCLES = 145000000,
    parameter integer QUAL_CYCLES = 8192
) (
    // Ports of AXI4-Lite slave interface S00_AXI
    input  wire                                  s00_axi_aclk,
    input  wire                                  s00_axi_aresetn,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0]       s00_axi_awaddr,
    input  wire [2:0]                            s00_axi_awprot,
    input  wire                                  s00_axi_awvalid,
    output wire                                  s00_axi_awready,
    input  wire [C_S00_AXI_DATA_WIDTH-1:0]       s00_axi_wdata,
    input  wire [(C_S00_AXI_DATA_WIDTH/8)-1:0]   s00_axi_wstrb,
    input  wire                                  s00_axi_wvalid,
    output wire                                  s00_axi_wready,
    output wire [1:0]                            s00_axi_bresp,
    output wire                                  s00_axi_bvalid,
    input  wire                                  s00_axi_bready,
    input  wire [C_S00_AXI_ADDR_WIDTH-1:0]       s00_axi_araddr,
    input  wire [2:0]                            s00_axi_arprot,
    input  wire                                  s00_axi_arvalid,
    output wire                                  s00_axi_arready,
    output wire [C_S00_AXI_DATA_WIDTH-1:0]       s00_axi_rdata,
    output wire [1:0]                            s00_axi_rresp,
    output wire                                  s00_axi_rvalid,
    input  wire                                  s00_axi_rready,

    // Timing clock domain and asynchronous PPS input
    input  wire                                  timing_clk,
    input  wire                                  timing_resetn,
    input  wire                                  pps_async,
    output wire                                  pps_led,   // PPS level
    // Tile 0 clock domain, its PPS strobe and its fast PPS sampling clock
    // (8x tile0_clk from an MMCM; fast_reset drives that MMCM's reset)
    input  wire                                  tile0_clk,
    input  wire                                  tile0_base_resetn,
    output wire                                  tile0_controlled_resetn,
    output wire                                  tile0_pps,
    input  wire                                  tile0_fast_clk,
    input  wire                                  tile0_fast_locked,
    output wire                                  tile0_fast_reset,
    // Observation-only output: tile-0 sticky STARTED state, driven
    // directly from the core's tile0 clock domain (no extra CDC required).
    output wire                                  tile0_started,
    // Tile 2 clock domain, PPS strobe and fast PPS sampling clock
    input  wire                                  tile2_clk,
    input  wire                                  tile2_base_resetn,
    output wire                                  tile2_controlled_resetn,
    output wire                                  tile2_pps,
    input  wire                                  tile2_fast_clk,
    input  wire                                  tile2_fast_locked,
    output wire                                  tile2_fast_reset
);

    // Register offsets (see README.md register map)
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_ID_VERSION       = 7'h00;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_CONTROL          = 7'h04;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_COMMAND          = 7'h08;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_STATUS           = 7'h0c;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_TILE0_STATUS     = 7'h10;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_TILE2_STATUS     = 7'h14;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_ARM_GENERATION   = 7'h18;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_PPS_SEQUENCE     = 7'h1c;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_ERROR_STATUS     = 7'h20;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_PHASE_ADJUST     = 7'h24;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_TILE0_PPS        = 7'h28;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_TILE0_EDGE_COUNT = 7'h2c;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_TILE2_PPS        = 7'h30;
    localparam [C_S00_AXI_ADDR_WIDTH-1:0] REG_TILE2_EDGE_COUNT = 7'h34;

    // ID value, bundle widths, and handshake transfer states
    localparam [31:0] ID_VERSION = 32'h5053_0003;
    localparam integer AXI_COMMAND_WIDTH = 6;
    localparam integer STATUS_WIDTH = 51;
    localparam [1:0] TRANSFER_IDLE = 2'd0;
    localparam [1:0] TRANSFER_ASSERT = 2'd1;
    localparam [1:0] TRANSFER_RELEASE = 2'd2;

    // Merge new data into old data using the byte write strobes
    function automatic [31:0] apply_wstrb;
        input [31:0] old_value;
        input [31:0] new_value;
        input [3:0] wstrb;
        begin
            apply_wstrb[7:0] = wstrb[0] ? new_value[7:0] : old_value[7:0];
            apply_wstrb[15:8] = wstrb[1] ? new_value[15:8] : old_value[15:8];
            apply_wstrb[23:16] = wstrb[2] ? new_value[23:16] : old_value[23:16];
            apply_wstrb[31:24] = wstrb[3] ? new_value[31:24] : old_value[31:24];
        end
    endfunction

    // ---------------------------------------------------------------------
    // AXI write/read channels
    // ---------------------------------------------------------------------
    // Captured write address/data, responses, and AXI-side register state
    reg [C_S00_AXI_ADDR_WIDTH-1:0] pending_aw_addr;
    reg pending_aw;
    reg [31:0] pending_w_data;
    reg [3:0] pending_w_strb;
    reg pending_w;
    reg bvalid_reg;
    reg command_response_pending;
    reg rvalid_reg;
    reg [31:0] rdata_reg;
    reg bypass_axi;
    reg [2:0] tile0_phase_adjust_axi;
    reg [2:0] tile2_phase_adjust_axi;
    reg [GENERATION_WIDTH-1:0] expected_arm_generation_axi;
    wire [STATUS_WIDTH-1:0] status_payload_axi;
    wire status_payload_valid_axi;

    // Write data with unstrobed bytes as zero; CONTROL merges with its
    // current value
    wire [31:0] effective_write_data =
        apply_wstrb(32'h0000_0000, pending_w_data, pending_w_strb);
    wire [31:0] merged_control =
        apply_wstrb({31'h0, bypass_axi}, pending_w_data, pending_w_strb);

    // COMMAND decode: 0 no-op, 1 arm, 2 disarm, 4 clear all errors;
    // any other value is sent to the core as an invalid command
    wire command_is_arm = (effective_write_data == 32'h0000_0001);
    wire command_is_disarm = (effective_write_data == 32'h0000_0002);
    wire command_is_clear = (effective_write_data == 32'h0000_0004);
    wire command_is_noop = (effective_write_data == 32'h0000_0000);
    wire command_is_invalid = !command_is_noop && !command_is_arm &&
                              !command_is_disarm && !command_is_clear;
    wire [2:0] error_clear_mask = effective_write_data[2:0];

    // AXI-side command transfer state
    reg [1:0] axi_command_state;
    reg [AXI_COMMAND_WIDTH-1:0] axi_command_payload;
    reg axi_command_send;
    wire axi_command_received;
    wire command_transfer_idle = (axi_command_state == TRANSFER_IDLE);

    // Commit a write once AW and W are both held. COMMAND and ERROR_STATUS
    // writes that need a transfer also wait for the transfer to be idle.
    wire write_targets_command =
        (pending_aw_addr == REG_COMMAND) && !command_is_noop;
    wire write_targets_error_clear =
        (pending_aw_addr == REG_ERROR_STATUS) &&
        (error_clear_mask != 3'b000);
    wire write_needs_command_transfer =
        write_targets_command || write_targets_error_clear;
    wire write_commit = pending_aw && pending_w && !bvalid_reg &&
        (!write_needs_command_transfer || command_transfer_idle);

    // AXI handshakes: one write and one read outstanding, OKAY responses
    assign s00_axi_awready = s00_axi_aresetn && !pending_aw && !bvalid_reg &&
                             !command_response_pending;
    assign s00_axi_wready = s00_axi_aresetn && !pending_w && !bvalid_reg &&
                            !command_response_pending;
    assign s00_axi_bvalid = bvalid_reg;
    assign s00_axi_bresp = 2'b00;
    assign s00_axi_arready = s00_axi_aresetn && !rvalid_reg;
    assign s00_axi_rvalid = rvalid_reg;
    assign s00_axi_rdata = rdata_reg;
    assign s00_axi_rresp = 2'b00;

    // Write address capture
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            pending_aw_addr <= {C_S00_AXI_ADDR_WIDTH{1'b0}};
            pending_aw <= 1'b0;
        end else begin
            if (s00_axi_awvalid && s00_axi_awready) begin
                pending_aw_addr <= s00_axi_awaddr;
                pending_aw <= 1'b1;
            end else if (write_commit) begin
                pending_aw <= 1'b0;
            end
        end
    end

    // Write data capture
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            pending_w_data <= 32'h0000_0000;
            pending_w_strb <= 4'h0;
            pending_w <= 1'b0;
        end else begin
            if (s00_axi_wvalid && s00_axi_wready) begin
                pending_w_data <= s00_axi_wdata;
                pending_w_strb <= s00_axi_wstrb;
                pending_w <= 1'b1;
            end else if (write_commit) begin
                pending_w <= 1'b0;
            end
        end
    end

    // Write response: immediate, or after the command transfer is taken
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            bvalid_reg <= 1'b0;
            command_response_pending <= 1'b0;
        end else begin
            if (write_commit) begin
                if (write_needs_command_transfer)
                    command_response_pending <= 1'b1;
                else
                    bvalid_reg <= 1'b1;
            end

            // Command writes complete only after the timing domain consumes
            // the bundle. This makes an AXI write response an ordering point
            // for software and prevents reads from observing a prior command.
            if (command_response_pending && axi_command_received) begin
                command_response_pending <= 1'b0;
                bvalid_reg <= 1'b1;
            end else if (bvalid_reg && s00_axi_bready) begin
                bvalid_reg <= 1'b0;
            end
        end
    end

    // PHASE_ADJUST: per-tile fast-cycle delay before the tile strobe
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            tile0_phase_adjust_axi <= 3'd0;
            tile2_phase_adjust_axi <= 3'd0;
        end else if (write_commit && (pending_aw_addr == REG_PHASE_ADJUST)) begin
            tile0_phase_adjust_axi <= effective_write_data[2:0];
            tile2_phase_adjust_axi <= effective_write_data[10:8];
        end
    end

    // CONTROL.BYPASS (resets to 1) and expected arm generation
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            bypass_axi <= 1'b1;
            expected_arm_generation_axi <=
                {GENERATION_WIDTH{1'b0}};
        end else begin
            if (write_commit && (pending_aw_addr == REG_CONTROL))
                bypass_axi <= merged_control[0];

            // Rebase the AXI-side stale-snapshot guard while bypassed. This
            // makes an AXI-only reset recover even though the timing-domain
            // core intentionally retains its generation counter.
            if (bypass_axi && status_payload_valid_axi)
                expected_arm_generation_axi <=
                    status_payload_axi[GENERATION_WIDTH-1:0];
            else if (write_commit &&
                     (pending_aw_addr == REG_COMMAND) &&
                     command_is_arm && !bypass_axi)
                expected_arm_generation_axi <= expected_arm_generation_axi +
                    {{(GENERATION_WIDTH-1){1'b0}}, 1'b1};
        end
    end

    // ---------------------------------------------------------------------
    // AXI-to-timing command transfer
    // payload[0]=arm, [1]=disarm, [4:2]=clear mask, [5]=invalid.
    // ---------------------------------------------------------------------
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            axi_command_state <= TRANSFER_IDLE;
            axi_command_payload <= {AXI_COMMAND_WIDTH{1'b0}};
            axi_command_send <= 1'b0;
        end else begin
            case (axi_command_state)
                TRANSFER_IDLE: begin
                    axi_command_send <= 1'b0;
                    if (write_commit && write_needs_command_transfer) begin
                        if (write_targets_error_clear) begin
                            axi_command_payload <= {
                                1'b0, error_clear_mask, 1'b0, 1'b0
                            };
                        end else if (command_is_arm) begin
                            axi_command_payload <= 6'b000001;
                        end else if (command_is_disarm) begin
                            axi_command_payload <= 6'b000010;
                        end else if (command_is_clear) begin
                            axi_command_payload <= 6'b011100;
                        end else begin
                            axi_command_payload <= 6'b100000;
                        end
                        axi_command_send <= 1'b1;
                        axi_command_state <= TRANSFER_ASSERT;
                    end
                end
                TRANSFER_ASSERT: begin
                    axi_command_send <= 1'b1;
                    if (axi_command_received) begin
                        axi_command_send <= 1'b0;
                        axi_command_state <= TRANSFER_RELEASE;
                    end
                end
                TRANSFER_RELEASE: begin
                    axi_command_send <= 1'b0;
                    if (!axi_command_received)
                        axi_command_state <= TRANSFER_IDLE;
                end
                default: begin
                    axi_command_state <= TRANSFER_IDLE;
                    axi_command_send <= 1'b0;
                end
            endcase
        end
    end

    // Timing-domain side of the command transfer
    wire [AXI_COMMAND_WIDTH-1:0] timing_command_payload;
    wire timing_command_req;
    reg timing_command_ack;
    reg core_arm_cmd;
    reg core_disarm_cmd;
    reg [2:0] core_clear_error_mask;
    wire core_cmd_ready;

    // AXI-to-timing command handshake (acknowledged by timing logic)
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(1),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(AXI_COMMAND_WIDTH)
    ) axi_command_cdc (
        .src_clk(s00_axi_aclk),
        .src_in(axi_command_payload),
        .src_send(axi_command_send),
        .src_rcv(axi_command_received),
        .dest_clk(timing_clk),
        .dest_out(timing_command_payload),
        .dest_req(timing_command_req),
        .dest_ack(timing_command_ack)
    );

    // Turn each received bundle into one-cycle core command pulses. Error
    // clears are taken at once; arm/disarm wait for core_cmd_ready. An
    // invalid command is driven as arm and disarm together, which the core
    // reports as invalid_command_error.
    always @(posedge timing_clk or negedge timing_resetn) begin
        if (!timing_resetn) begin
            timing_command_ack <= 1'b0;
            core_arm_cmd <= 1'b0;
            core_disarm_cmd <= 1'b0;
            core_clear_error_mask <= 3'b000;
        end else begin
            core_arm_cmd <= 1'b0;
            core_disarm_cmd <= 1'b0;
            core_clear_error_mask <= 3'b000;

            if (!timing_command_req)
                timing_command_ack <= 1'b0;
            else if (!timing_command_ack) begin
                if (timing_command_payload[4:2] != 3'b000) begin
                    core_clear_error_mask <= timing_command_payload[4:2];
                    timing_command_ack <= 1'b1;
                end else if (core_cmd_ready) begin
                    if (timing_command_payload[5]) begin
                        core_arm_cmd <= 1'b1;
                        core_disarm_cmd <= 1'b1;
                    end else begin
                        core_arm_cmd <= timing_command_payload[0];
                        core_disarm_cmd <= timing_command_payload[1];
                    end
                    timing_command_ack <= 1'b1;
                end
            end
        end
    end

    // Bypass crosses as the inverse controlled-enable level. Its XPM startup
    // value is zero, which makes the timing-domain default bypass-safe.
    wire controlled_enable_timing;
    xpm_cdc_single #(
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_INPUT_REG(1)
    ) control_mode_cdc (
        .src_clk(s00_axi_aclk),
        .src_in(!bypass_axi),
        .dest_clk(timing_clk),
        .dest_out(controlled_enable_timing)
    );

    // ---------------------------------------------------------------------
    // Controller core and atomic timing-to-AXI status publication
    // ---------------------------------------------------------------------
    // Core outputs; only the timing-domain ones are published to AXI
    wire tile0_armed;
    wire tile0_armed_timing;
    wire tile0_started_timing;
    wire [GENERATION_WIDTH-1:0] tile0_arm_generation;
    wire [PPS_SEQUENCE_WIDTH-1:0] tile0_accepted_pps_sequence;
    wire tile2_armed;
    wire tile2_started;
    wire [31:0] tile0_edge_count;
    wire [2:0] tile0_edge_phase;
    wire tile0_edge_valid;
    wire [31:0] tile2_edge_count;
    wire [2:0] tile2_edge_phase;
    wire tile2_edge_valid;
    wire tile2_armed_timing;
    wire tile2_started_timing;
    wire [GENERATION_WIDTH-1:0] tile2_arm_generation;
    wire [PPS_SEQUENCE_WIDTH-1:0] tile2_accepted_pps_sequence;
    wire [GENERATION_WIDTH-1:0] arm_generation;
    wire [PPS_SEQUENCE_WIDTH-1:0] pps_sequence;
    wire [PPS_SEQUENCE_WIDTH-1:0] accepted_pps_sequence;
    wire arm_pending;
    wire both_armed;
    wire both_started;
    wire late_arm_error;
    wire invalid_command_error;
    wire generation_mismatch_error;

    // Event-aligned PPS controller core
    pps_sync_ctrl #(
        .GENERATION_WIDTH(GENERATION_WIDTH),
        .PPS_SEQUENCE_WIDTH(PPS_SEQUENCE_WIDTH),
        .CDC_SYNC_STAGES(CDC_SYNC_STAGES),
        .GO_GUARD_CYCLES(GO_GUARD_CYCLES),
        .GO_LATE_CYCLES(GO_LATE_CYCLES),
        .PPS_ABSENT_CYCLES(PPS_ABSENT_CYCLES),
        .QUAL_CYCLES(QUAL_CYCLES)
    ) core (
        .timing_clk(timing_clk),
        .timing_resetn(timing_resetn),
        .pps_async(pps_async),
        .pps_level(pps_led),
        .tile0_fast_clk(tile0_fast_clk),
        .tile0_fast_locked(tile0_fast_locked),
        .tile0_phase_adjust(tile0_phase_adjust_axi),
        .tile2_fast_clk(tile2_fast_clk),
        .tile2_fast_locked(tile2_fast_locked),
        .tile2_phase_adjust(tile2_phase_adjust_axi),
        .bypass(!controlled_enable_timing),
        .arm_cmd(core_arm_cmd),
        .disarm_cmd(core_disarm_cmd),
        .clear_error_mask(core_clear_error_mask),
        .cmd_ready(core_cmd_ready),
        .tile0_clk(tile0_clk),
        .tile0_base_resetn(tile0_base_resetn),
        .tile0_controlled_resetn(tile0_controlled_resetn),
        .tile0_armed(tile0_armed),
        .tile0_started(tile0_started),
        .tile0_armed_timing(tile0_armed_timing),
        .tile0_started_timing(tile0_started_timing),
        .tile0_arm_generation(tile0_arm_generation),
        .tile0_accepted_pps_sequence(tile0_accepted_pps_sequence),
        .tile0_pps_strobe(tile0_pps),
        .tile0_edge_count(tile0_edge_count),
        .tile0_edge_phase(tile0_edge_phase),
        .tile0_edge_valid(tile0_edge_valid),
        .tile2_clk(tile2_clk),
        .tile2_base_resetn(tile2_base_resetn),
        .tile2_controlled_resetn(tile2_controlled_resetn),
        .tile2_armed(tile2_armed),
        .tile2_started(tile2_started),
        .tile2_armed_timing(tile2_armed_timing),
        .tile2_started_timing(tile2_started_timing),
        .tile2_arm_generation(tile2_arm_generation),
        .tile2_accepted_pps_sequence(tile2_accepted_pps_sequence),
        .tile2_pps_strobe(tile2_pps),
        .tile2_edge_count(tile2_edge_count),
        .tile2_edge_phase(tile2_edge_phase),
        .tile2_edge_valid(tile2_edge_valid),
        .arm_generation(arm_generation),
        .pps_sequence(pps_sequence),
        .accepted_pps_sequence(accepted_pps_sequence),
        .arm_pending(arm_pending),
        .both_armed(both_armed),
        .both_started(both_started),
        .late_arm_error(late_arm_error),
        .invalid_command_error(invalid_command_error),
        .generation_mismatch_error(generation_mismatch_error)
    );

    // Status snapshot (LSB first): [7:0] arm generation, [39:8] accepted
    // PPS sequence, [40] pending, [41] both armed, [42] both started,
    // [43] tile 0 armed, [44] tile 0 started, [45] tile 2 armed,
    // [46] tile 2 started, [47] late arm, [48] generation mismatch,
    // [49] invalid command, [50] controlled mode active
    wire [STATUS_WIDTH-1:0] live_status_timing = {
        controlled_enable_timing,
        invalid_command_error,
        generation_mismatch_error,
        late_arm_error,
        tile2_started_timing,
        tile2_armed_timing,
        tile0_started_timing,
        tile0_armed_timing,
        both_started,
        both_armed,
        arm_pending,
        accepted_pps_sequence,
        arm_generation
    };

    // Timing-to-AXI status publication state
    reg [1:0] status_source_state;
    reg [STATUS_WIDTH-1:0] status_source_payload;
    reg [STATUS_WIDTH-1:0] status_last_published;
    reg status_source_send;
    reg [7:0] status_refresh_counter;
    wire status_source_received;

    // Publish a snapshot when live status differs from the last one sent,
    // or when the refresh counter reaches zero (255 timing_clk cycles
    // after the previous snapshot was received)
    always @(posedge timing_clk or negedge timing_resetn) begin
        if (!timing_resetn) begin
            status_source_state <= TRANSFER_IDLE;
            status_source_payload <= {STATUS_WIDTH{1'b0}};
            status_last_published <= {STATUS_WIDTH{1'b0}};
            status_source_send <= 1'b0;
            status_refresh_counter <= 8'h00;
        end else begin
            if (status_refresh_counter != 8'h00)
                status_refresh_counter <= status_refresh_counter - 1'b1;

            case (status_source_state)
                TRANSFER_IDLE: begin
                    status_source_send <= 1'b0;
                    if ((live_status_timing != status_last_published) ||
                        (status_refresh_counter == 8'h00)) begin
                        status_source_payload <= live_status_timing;
                        status_source_send <= 1'b1;
                        status_source_state <= TRANSFER_ASSERT;
                    end
                end
                TRANSFER_ASSERT: begin
                    status_source_send <= 1'b1;
                    if (status_source_received) begin
                        status_source_send <= 1'b0;
                        status_source_state <= TRANSFER_RELEASE;
                        status_last_published <= status_source_payload;
                        status_refresh_counter <= 8'hff;
                    end
                end
                TRANSFER_RELEASE: begin
                    status_source_send <= 1'b0;
                    if (!status_source_received)
                        status_source_state <= TRANSFER_IDLE;
                end
                default: begin
                    status_source_state <= TRANSFER_IDLE;
                    status_source_send <= 1'b0;
                end
            endcase
        end
    end

    // Latest status snapshot held in the AXI domain
    reg [STATUS_WIDTH-1:0] status_snapshot_axi;

    // Timing-to-AXI status handshake; dest_req pulses for one AXI cycle
    // per received snapshot (internal destination acknowledge)
    xpm_cdc_handshake #(
        .DEST_EXT_HSK(0),
        .DEST_SYNC_FF(CDC_SYNC_STAGES),
        .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0),
        .SRC_SYNC_FF(CDC_SYNC_STAGES),
        .WIDTH(STATUS_WIDTH)
    ) status_snapshot_cdc (
        .src_clk(timing_clk),
        .src_in(status_source_payload),
        .src_send(status_source_send),
        .src_rcv(status_source_received),
        .dest_clk(s00_axi_aclk),
        .dest_out(status_payload_axi),
        .dest_req(status_payload_valid_axi),
        .dest_ack(1'b0)
    );

    // Capture each received snapshot
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn)
            status_snapshot_axi <= {STATUS_WIDTH{1'b0}};
        else if (status_payload_valid_axi)
            status_snapshot_axi <= status_payload_axi;
    end

    // Decode snapshot fields
    wire [GENERATION_WIDTH-1:0] status_arm_generation =
        status_snapshot_axi[GENERATION_WIDTH-1:0];
    wire [PPS_SEQUENCE_WIDTH-1:0] status_accepted_pps_sequence =
        status_snapshot_axi[39:8];
    // A previous generation's snapshot may still be crossing when software
    // issues a re-arm. Qualifying command-dependent state with the generation
    // expected by the AXI domain prevents a stale BOTH_ARMED/STARTED result
    // from satisfying the new command's poll. Disarm deliberately leaves the
    // prior state visible until a post-command snapshot reports the actual
    // tile-domain release; status must never predict completion.
    wire status_generation_current =
        (status_arm_generation == expected_arm_generation_axi);
    wire status_arm_pending = status_snapshot_axi[40] ||
                              (!bypass_axi && !status_generation_current);
    wire status_both_armed = status_snapshot_axi[41] &&
                             status_generation_current;
    wire status_both_started = status_snapshot_axi[42] &&
                               status_generation_current;
    wire status_tile0_armed = status_snapshot_axi[43] &&
                              status_generation_current;
    wire status_tile0_started = status_snapshot_axi[44] &&
                                status_generation_current;
    wire status_tile2_armed = status_snapshot_axi[45] &&
                              status_generation_current;
    wire status_tile2_started = status_snapshot_axi[46] &&
                                status_generation_current;
    wire [2:0] status_errors = status_snapshot_axi[49:47];
    wire status_controlled_active = status_snapshot_axi[50];
    wire status_error_summary = |status_errors;

    // ---------------------------------------------------------------------
    // Per-tile PPS edge status to AXI, and fast-clock lock and MMCM reset
    // ---------------------------------------------------------------------
    // Bundle {valid, phase[2:0], count[31:0]} sent from the tile clock when
    // it changes (once per PPS edge)
    wire [35:0] tile0_edge_axi;
    wire [35:0] tile2_edge_axi;
    pps_sync_ctrl_status_cdc tile0_edge_status (
        .src_clk(tile0_clk),
        .src_resetn(tile0_base_resetn),
        .src_data({tile0_edge_valid, tile0_edge_phase, tile0_edge_count}),
        .dest_clk(s00_axi_aclk),
        .dest_resetn(s00_axi_aresetn),
        .dest_data(tile0_edge_axi)
    );
    pps_sync_ctrl_status_cdc tile2_edge_status (
        .src_clk(tile2_clk),
        .src_resetn(tile2_base_resetn),
        .src_data({tile2_edge_valid, tile2_edge_phase, tile2_edge_count}),
        .dest_clk(s00_axi_aclk),
        .dest_resetn(s00_axi_aresetn),
        .dest_data(tile2_edge_axi)
    );

    // MMCM lock into AXI (status) and timing_clk (reset control)
    wire tile0_fast_locked_axi;
    wire tile2_fast_locked_axi;
    wire tile0_fast_locked_timing;
    wire tile2_fast_locked_timing;
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)) tile0_locked_axi_cdc (
        .src_clk(1'b0), .src_in(tile0_fast_locked), .dest_clk(s00_axi_aclk),
        .dest_out(tile0_fast_locked_axi));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)) tile2_locked_axi_cdc (
        .src_clk(1'b0), .src_in(tile2_fast_locked), .dest_clk(s00_axi_aclk),
        .dest_out(tile2_fast_locked_axi));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)) tile0_locked_timing_cdc (
        .src_clk(1'b0), .src_in(tile0_fast_locked), .dest_clk(timing_clk),
        .dest_out(tile0_fast_locked_timing));
    xpm_cdc_single #(.DEST_SYNC_FF(CDC_SYNC_STAGES), .INIT_SYNC_FF(1),
        .SIM_ASSERT_CHK(0), .SRC_INPUT_REG(0)) tile2_locked_timing_cdc (
        .src_clk(1'b0), .src_in(tile2_fast_locked), .dest_clk(timing_clk),
        .dest_out(tile2_fast_locked_timing));

    // The tile clocks stop and restart when the RFDC tile PLLs relock (each
    // RX retune), which can leave an MMCM unlocked; reset it until it locks
    pps_sync_ctrl_mmcm_reset tile0_mmcm_reset (
        .clk(timing_clk),
        .resetn(timing_resetn),
        .locked(tile0_fast_locked_timing),
        .mmcm_reset(tile0_fast_reset)
    );
    pps_sync_ctrl_mmcm_reset tile2_mmcm_reset (
        .clk(timing_clk),
        .resetn(timing_resetn),
        .locked(tile2_fast_locked_timing),
        .mmcm_reset(tile2_fast_reset)
    );

    // Tile PPS register: [2:0] edge phase, [3] near the 7-to-0 wrap (phase 0
    // or 7), [4] at least one edge seen, [5] fast clock locked
    wire [2:0] tile0_phase_axi = tile0_edge_axi[34:32];
    wire [2:0] tile2_phase_axi = tile2_edge_axi[34:32];
    wire [31:0] tile0_pps_reg = {
        26'h0, tile0_fast_locked_axi, tile0_edge_axi[35],
        ((tile0_phase_axi == 3'd0) || (tile0_phase_axi == 3'd7)),
        tile0_phase_axi
    };
    wire [31:0] tile2_pps_reg = {
        26'h0, tile2_fast_locked_axi, tile2_edge_axi[35],
        ((tile2_phase_axi == 3'd0) || (tile2_phase_axi == 3'd7)),
        tile2_phase_axi
    };

    // Capture read data on AR acceptance and hold it with RVALID until RREADY.
    always @(posedge s00_axi_aclk or negedge s00_axi_aresetn) begin
        if (!s00_axi_aresetn) begin
            rvalid_reg <= 1'b0;
            rdata_reg <= 32'h0000_0000;
        end else begin
            if (s00_axi_arvalid && s00_axi_arready) begin
                rvalid_reg <= 1'b1;
                // Register read decode
                case (s00_axi_araddr)
                    REG_ID_VERSION:
                        rdata_reg <= ID_VERSION;
                    REG_CONTROL:
                        rdata_reg <= {31'h0, bypass_axi};
                    REG_COMMAND:
                        rdata_reg <= 32'h0000_0000;
                    REG_STATUS:
                        rdata_reg <= {
                            27'h0, status_controlled_active,
                            status_error_summary,
                            status_both_started, status_arm_pending,
                            status_both_armed
                        };
                    // Generation [15:8] is the core's issued generation, shown
                    // only while the tile reports armed
                    REG_TILE0_STATUS:
                        rdata_reg <= {
                            16'h0000,
                            status_tile0_armed ? status_arm_generation :
                                {GENERATION_WIDTH{1'b0}},
                            6'h00, status_tile0_started, status_tile0_armed
                        };
                    REG_TILE2_STATUS:
                        rdata_reg <= {
                            16'h0000,
                            status_tile2_armed ? status_arm_generation :
                                {GENERATION_WIDTH{1'b0}},
                            6'h00, status_tile2_started, status_tile2_armed
                        };
                    REG_ARM_GENERATION:
                        rdata_reg <= {{(32-GENERATION_WIDTH){1'b0}},
                                      status_arm_generation};
                    REG_PPS_SEQUENCE:
                        rdata_reg <= status_accepted_pps_sequence;
                    REG_ERROR_STATUS:
                        rdata_reg <= {29'h0, status_errors[2],
                                      status_errors[1], status_errors[0]};
                    REG_PHASE_ADJUST:
                        rdata_reg <= {21'h0, tile2_phase_adjust_axi,
                                      5'h00, tile0_phase_adjust_axi};
                    REG_TILE0_PPS:
                        rdata_reg <= tile0_pps_reg;
                    REG_TILE0_EDGE_COUNT:
                        rdata_reg <= tile0_edge_axi[31:0];
                    REG_TILE2_PPS:
                        rdata_reg <= tile2_pps_reg;
                    REG_TILE2_EDGE_COUNT:
                        rdata_reg <= tile2_edge_axi[31:0];
                    default:
                        rdata_reg <= 32'h0000_0000;
                endcase
            end else if (rvalid_reg && s00_axi_rready) begin
                rvalid_reg <= 1'b0;
            end
        end
    end

    // Unused protection inputs are part of the AXI4-Lite interface contract.
    wire unused_prot = &{1'b0, s00_axi_awprot, s00_axi_arprot};

endmodule

`default_nettype wire

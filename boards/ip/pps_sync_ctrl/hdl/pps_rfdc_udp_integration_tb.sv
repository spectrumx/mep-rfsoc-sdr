///////////////////////////////////////////////////////////////////////////////
// pps_rfdc_udp_integration_tb.sv
//
//  Self-checking testbench for pps_sync_ctrl driving RFDC tile resets
//  Connects the controller core to two rfdc_axis_model tiles (four lanes
//  each) and four udp_capture_contract_model channels (two lanes each).
//  Covers immediate, legacy PPS-gated, dual-gated, and RFDC-only modes. The
//  scoreboard checks tile and lane tags, sample-zero first writes (all but
//  legacy mode), gap-free samples, packet completion, and dual vs RFDC-only
//  payload equality. Also covers missing PPS, repeated arm, a tile that
//  takes the arm late, base-reset loss, mode changes, and randomized clocks,
//  latency, PPS phase, and reset order. Each tile clock is divided from a
//  fast clock at 8x, as the MMCM makes it on the board.
//  Prints PPS_RFDC_UDP_INTEGRATION_PASS on success.
//  Run by sim_pps_rfdc_udp_integration.bash, also part of
//  make -C boards/ip pps_regression.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

module pps_rfdc_udp_integration_tb;

    // Capture modes: IMMEDIATE (bypass, no gate), LEGACY (bypass, UDP PPS
    // gate), DUAL (controller and UDP gate), RFDC (controller only)
    localparam integer MODE_IMMEDIATE = 0;
    localparam integer MODE_LEGACY = 1;
    localparam integer MODE_DUAL = 2;
    localparam integer MODE_RFDC = 3;
    // Accepted lane pairs per modeled UDP packet
    localparam integer PACKET_PAIRS = 8;

    // Clocks: timing_clk is 100 MHz; tile half periods (ns) vary per run
    reg timing_clk = 1'b0;
    reg tile0_clk = 1'b0;
    reg tile2_clk = 1'b0;
    reg tile0_fast_clk = 1'b0;
    reg tile2_fast_clk = 1'b0;
    integer tile0_half_period = 3;
    integer tile2_half_period = 5;
    integer tile0_div = 0;
    integer tile2_div = 0;

    // Resets and controller command inputs (timing_clk domain)
    reg timing_resetn = 1'b0;
    reg tile0_base_resetn = 1'b0;
    reg tile2_base_resetn = 1'b0;
    reg pps_async = 1'b0;
    reg bypass = 1'b1;
    reg arm_cmd = 1'b0;
    reg disarm_cmd = 1'b0;
    reg [2:0] clear_error_mask = 3'b000;

    // UDP model capture controls and per-tile RFDC model release latency
    reg software_capture_enable = 1'b0;
    reg legacy_gate_enable = 1'b0;
    reg [7:0] tile0_release_latency = 0;
    reg [7:0] tile2_release_latency = 0;

    // Controller outputs
    wire cmd_ready;
    wire tile0_controlled_resetn;
    wire tile2_controlled_resetn;
    wire tile0_armed;
    wire tile2_armed;
    wire tile0_started;
    wire tile2_started;
    wire tile0_armed_timing;
    wire tile2_armed_timing;
    wire tile0_started_timing;
    wire tile2_started_timing;
    wire [7:0] tile0_arm_generation;
    wire [7:0] tile2_arm_generation;
    wire [31:0] tile0_accepted_pps_sequence;
    wire [31:0] tile2_accepted_pps_sequence;
    wire [7:0] arm_generation;
    wire [31:0] pps_sequence;
    wire [31:0] accepted_pps_sequence;
    wire arm_pending;
    wire both_armed;
    wire both_started;
    wire late_arm_error;
    wire invalid_command_error;
    wire generation_mismatch_error;

    // RFDC model AXIS lanes (four per tile)
    wire [3:0] tile0_tvalid;
    wire [3:0] tile0_tready;
    wire [255:0] tile0_tdata;
    wire [3:0] tile2_tvalid;
    wire [3:0] tile2_tready;
    wire [255:0] tile2_tdata;

    // UDP model outputs, one bit or 128-bit slice per channel
    wire [3:0] capture_open;
    wire [3:0] fifo_write;
    wire [511:0] fifo_data;
    wire [3:0] packet_valid;

    // Scoreboard: per-channel write and packet counts, first and last
    // sample index per lane, and the saved dual-mode payload
    integer error_count = 0;
    integer scenario_id = 0;
    integer write_count [0:3];
    integer packet_count [0:3];
    reg [31:0] last_lane0 [0:3];
    reg [31:0] last_lane1 [0:3];
    reg [31:0] first_lane0 [0:3];
    reg [31:0] first_lane1 [0:3];
    reg [127:0] dual_payload [0:3][0:PACKET_PAIRS-1];
    // Scenario flags that select which scoreboard checks apply
    reg scenario_active = 1'b0;
    reg selected_event_seen = 1'b0;
    reg event_required = 1'b0;
    reg zero_start_required = 1'b0;
    reg save_dual_payload = 1'b0;
    reg compare_dual_payload = 1'b0;

    // Loop and stimulus variables
    integer i;
    integer j;
    integer mode;
    integer phase_delay;
    integer pulse_width;
    reg [7:0] generation_before;

    // Device under test: controller core with 3-stage CDC synchronizers
    pps_sync_ctrl #(
        .GENERATION_WIDTH(8),
        .PPS_SEQUENCE_WIDTH(32),
        .CDC_SYNC_STAGES(3),
        .GO_GUARD_CYCLES(20),
        .GO_LATE_CYCLES(100000),
        .PPS_ABSENT_CYCLES(100001),
        .QUAL_CYCLES(6)
    ) dut (
        .timing_clk(timing_clk),
        .timing_resetn(timing_resetn),
        .pps_async(pps_async),
        .pps_level(),
        .tile0_fast_clk(tile0_fast_clk),
        .tile0_fast_locked(1'b1),
        .tile0_phase_adjust(3'd0),
        .tile2_fast_clk(tile2_fast_clk),
        .tile2_fast_locked(1'b1),
        .tile2_phase_adjust(3'd5),
        .bypass(bypass),
        .arm_cmd(arm_cmd),
        .disarm_cmd(disarm_cmd),
        .clear_error_mask(clear_error_mask),
        .cmd_ready(cmd_ready),
        .tile0_clk(tile0_clk),
        .tile0_base_resetn(tile0_base_resetn),
        .tile0_controlled_resetn(tile0_controlled_resetn),
        .tile0_armed(tile0_armed),
        .tile0_started(tile0_started),
        .tile0_armed_timing(tile0_armed_timing),
        .tile0_started_timing(tile0_started_timing),
        .tile0_arm_generation(tile0_arm_generation),
        .tile0_accepted_pps_sequence(tile0_accepted_pps_sequence),
        .tile0_pps_strobe(),
        .tile0_edge_count(),
        .tile0_edge_phase(),
        .tile0_edge_valid(),
        .tile2_clk(tile2_clk),
        .tile2_base_resetn(tile2_base_resetn),
        .tile2_controlled_resetn(tile2_controlled_resetn),
        .tile2_armed(tile2_armed),
        .tile2_started(tile2_started),
        .tile2_armed_timing(tile2_armed_timing),
        .tile2_started_timing(tile2_started_timing),
        .tile2_arm_generation(tile2_arm_generation),
        .tile2_accepted_pps_sequence(tile2_accepted_pps_sequence),
        .tile2_pps_strobe(),
        .tile2_edge_count(),
        .tile2_edge_phase(),
        .tile2_edge_valid(),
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

    // RFDC tile models, each held in reset by its controlled reset
    rfdc_axis_model #(.TILE_ID(0), .CHANNELS(4)) tile0_rfdc (
        .tile_clk(tile0_clk),
        .tile_resetn(tile0_controlled_resetn),
        .release_latency(tile0_release_latency),
        .m_axis_tvalid(tile0_tvalid),
        .m_axis_tdata(tile0_tdata),
        .m_axis_tready(tile0_tready)
    );

    rfdc_axis_model #(.TILE_ID(2), .CHANNELS(4)) tile2_rfdc (
        .tile_clk(tile2_clk),
        .tile_resetn(tile2_controlled_resetn),
        .release_latency(tile2_release_latency),
        .m_axis_tvalid(tile2_tvalid),
        .m_axis_tdata(tile2_tdata),
        .m_axis_tready(tile2_tready)
    );

    // UDP channels 0-1 take tile 0 lane pairs (0,1) and (2,3); channels 2-3
    // take the same pairs from tile 2. Each uses its tile's base reset
    genvar channel;
    generate
        for (channel = 0; channel < 4; channel = channel + 1) begin : udp_channels
            if (channel < 2) begin : tile0_pair
                udp_capture_contract_model #(.PACKET_PAIRS(PACKET_PAIRS)) udp (
                    .tile_clk(tile0_clk),
                    .base_resetn(tile0_base_resetn),
                    .pps_async(pps_async),
                    .software_capture_enable(software_capture_enable),
                    .legacy_gate_enable(legacy_gate_enable),
                    .lane0_tvalid(tile0_tvalid[channel*2]),
                    .lane0_tdata(tile0_tdata[(channel*2)*64 +: 64]),
                    .lane0_tready(tile0_tready[channel*2]),
                    .lane1_tvalid(tile0_tvalid[channel*2+1]),
                    .lane1_tdata(tile0_tdata[(channel*2+1)*64 +: 64]),
                    .lane1_tready(tile0_tready[channel*2+1]),
                    .capture_open(capture_open[channel]),
                    .fifo_write(fifo_write[channel]),
                    .fifo_data(fifo_data[channel*128 +: 128]),
                    .packet_valid(packet_valid[channel])
                );
            end else begin : tile2_pair
                udp_capture_contract_model #(.PACKET_PAIRS(PACKET_PAIRS)) udp (
                    .tile_clk(tile2_clk),
                    .base_resetn(tile2_base_resetn),
                    .pps_async(pps_async),
                    .software_capture_enable(software_capture_enable),
                    .legacy_gate_enable(legacy_gate_enable),
                    .lane0_tvalid(tile2_tvalid[(channel-2)*2]),
                    .lane0_tdata(tile2_tdata[((channel-2)*2)*64 +: 64]),
                    .lane0_tready(tile2_tready[(channel-2)*2]),
                    .lane1_tvalid(tile2_tvalid[(channel-2)*2+1]),
                    .lane1_tdata(tile2_tdata[((channel-2)*2+1)*64 +: 64]),
                    .lane1_tready(tile2_tready[(channel-2)*2+1]),
                    .capture_open(capture_open[channel]),
                    .fifo_write(fifo_write[channel]),
                    .fifo_data(fifo_data[channel*128 +: 128]),
                    .packet_valid(packet_valid[channel])
                );
            end
        end
    endgenerate

    // Clock generators
    always #5 timing_clk = ~timing_clk;
    always #(tile0_half_period / 8.0) tile0_fast_clk = ~tile0_fast_clk;
    always #(tile2_half_period / 8.0) tile2_fast_clk = ~tile2_fast_clk;
    always @(posedge tile0_fast_clk) begin
        tile0_div = tile0_div + 1;
        if (tile0_div == 4) begin
            tile0_div = 0;
            tile0_clk = ~tile0_clk;
        end
    end
    always @(posedge tile2_fast_clk) begin
        tile2_div = tile2_div + 1;
        if (tile2_div == 4) begin
            tile2_div = 0;
            tile2_clk = ~tile2_clk;
        end
    end

    // Log a failure tagged with the scenario number
    task automatic fail;
        input [8*160-1:0] message;
        begin
            $error("scenario %0d: %0s", scenario_id, message);
            error_count = error_count + 1;
        end
    endtask

    // Scoreboard for one UDP channel, called on each tile clock: no write
    // or packet before the selected PPS, correct tile and lane tags, equal
    // lane indices, first sample zero when required, no gaps, and dual
    // payload save/compare for the first PACKET_PAIRS writes
    task automatic check_channel;
        input integer index;
        input write_enable;
        input packet_enable;
        input [127:0] data_pair;
        reg [31:0] lane0_index;
        reg [31:0] lane1_index;
        reg [7:0] expected_tile;
        reg [7:0] expected_lane0;
        reg [7:0] expected_lane1;
        begin
            if (scenario_active) begin
                if (event_required && !selected_event_seen &&
                    (write_enable || packet_enable))
                    fail("FIFO write or packet occurred before selected PPS");

                if (packet_enable)
                    packet_count[index] = packet_count[index] + 1;

                if (write_enable) begin
                    lane0_index = data_pair[31:0];
                    lane1_index = data_pair[95:64];
                    expected_tile = (index < 2) ? 8'd0 : 8'd2;
                    expected_lane0 = (index < 2) ? index*2 : (index-2)*2;
                    expected_lane1 = expected_lane0 + 1'b1;

                    if ((data_pair[63:56] != expected_tile) ||
                        (data_pair[127:120] != expected_tile))
                        fail("RFDC tile tag mismatch at FIFO boundary");
                    if ((data_pair[55:48] != expected_lane0) ||
                        (data_pair[119:112] != expected_lane1))
                        fail("RFDC lane tag mismatch at FIFO boundary");
                    if (lane0_index != lane1_index)
                        fail("paired RFDC lanes did not begin consistently");

                    if (write_count[index] == 0) begin
                        first_lane0[index] = lane0_index;
                        first_lane1[index] = lane1_index;
                        if (zero_start_required &&
                            ((lane0_index != 0) || (lane1_index != 0)))
                            fail("controller-driven first FIFO sample was not sample zero");
                    end else if ((lane0_index != last_lane0[index] + 1) ||
                                 (lane1_index != last_lane1[index] + 1)) begin
                        fail("stale, duplicated, or skipped FIFO sample");
                    end

                    if (write_count[index] < PACKET_PAIRS) begin
                        if (save_dual_payload)
                            dual_payload[index][write_count[index]] = data_pair;
                        if (compare_dual_payload &&
                            (data_pair !== dual_payload[index][write_count[index]]))
                            fail("dual and RFDC-only payload sequences differ");
                    end

                    last_lane0[index] = lane0_index;
                    last_lane1[index] = lane1_index;
                    write_count[index] = write_count[index] + 1;
                end
            end
        end
    endtask

    // Run the scoreboard on each channel in its tile clock domain
    always @(posedge tile0_clk) begin
        check_channel(0, fifo_write[0], packet_valid[0], fifo_data[0 +: 128]);
        check_channel(1, fifo_write[1], packet_valid[1], fifo_data[128 +: 128]);
    end

    always @(posedge tile2_clk) begin
        check_channel(2, fifo_write[2], packet_valid[2], fifo_data[256 +: 128]);
        check_channel(3, fifo_write[3], packet_valid[3], fifo_data[384 +: 128]);
    end

    // Wait a number of timing_clk rising edges
    task automatic wait_timing_cycles;
        input integer count;
        integer n;
        begin
            for (n = 0; n < count; n = n + 1)
                @(posedge timing_clk);
        end
    endtask

    // Wait up to 1000 timing cycles for cmd_ready, else stop the simulation
    task automatic wait_for_cmd_ready;
        integer timeout;
        begin
            timeout = 0;
            while (!cmd_ready && timeout < 1000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!cmd_ready)
                $fatal(1, "timeout waiting for cmd_ready");
        end
    endtask

    // Pulse arm_cmd for one timing cycle once the controller is ready
    task automatic issue_arm;
        begin
            wait_for_cmd_ready();
            @(negedge timing_clk);
            arm_cmd = 1'b1;
            @(negedge timing_clk);
            arm_cmd = 1'b0;
        end
    endtask

    // Pulse disarm_cmd, then wait for both tiles to leave armed and for
    // cmd_ready
    task automatic issue_disarm;
        integer timeout;
        begin
            wait_for_cmd_ready();
            @(negedge timing_clk);
            disarm_cmd = 1'b1;
            @(negedge timing_clk);
            disarm_cmd = 1'b0;
            timeout = 0;
            while ((tile0_armed || tile2_armed) && timeout < 1000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (tile0_armed || tile2_armed)
                $fatal(1, "timeout waiting for disarm");
            wait_for_cmd_ready();
        end
    endtask

    // Wait for both_armed and check both RFDC models are held in reset
    task automatic wait_for_both_armed;
        integer timeout;
        begin
            timeout = 0;
            while (!both_armed && timeout < 1000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!both_armed)
                $fatal(1, "timeout waiting for both_armed");
            if (tile0_controlled_resetn || tile2_controlled_resetn)
                fail("arm did not suppress both RFDC tiles");
            // The go event follows once the guard time after a PPS is over
            timeout = 0;
            while (!(dut.tile0_controller.go && dut.tile2_controller.go) &&
                   timeout < 2000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!(dut.tile0_controller.go && dut.tile2_controller.go))
                $fatal(1, "timeout waiting for the go event");
        end
    endtask

    // Wait for tile 0's local arm only (used when tile 2 cannot acknowledge)
    task automatic wait_for_tile0_armed;
        integer timeout;
        begin
            timeout = 0;
            while (!tile0_armed && timeout < 1000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!tile0_armed)
                $fatal(1, "timeout waiting for tile0 local arm");
            if (tile0_controlled_resetn)
                fail("tile0 local arm did not suppress its RFDC model");
        end
    endtask

    // Wait for both_started and check both tiles are released with the same
    // arm generation and accepted PPS sequence
    task automatic wait_for_both_started;
        integer timeout;
        begin
            timeout = 0;
            while (!both_started && timeout < 1000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!both_started)
                $fatal(1, "timeout waiting for both_started");
            if (!tile0_controlled_resetn || !tile2_controlled_resetn)
                fail("accepted PPS did not release both RFDC tiles");
            if ((tile0_arm_generation != tile2_arm_generation) ||
                (tile0_accepted_pps_sequence != tile2_accepted_pps_sequence))
                fail("tiles started with inconsistent event metadata");
        end
    endtask

    // Drive a PPS pulse delay_ns after a timing_clk edge for width_ns, and
    // mark the selected event as sent for the scoreboard
    task automatic emit_pps;
        input integer delay_ns;
        input integer width_ns;
        begin
            @(posedge timing_clk);
            #(delay_ns);
            selected_event_seen = 1'b1;
            pps_async = 1'b1;
            #(width_ns);
            pps_async = 1'b0;
            #(60);                  // low time that qualifies the next edge
        end
    endtask

    // Pulse clear_error_mask = 3'b111 for one timing cycle
    task automatic clear_errors;
        begin
            @(negedge timing_clk);
            clear_error_mask = 3'b111;
            @(negedge timing_clk);
            clear_error_mask = 3'b000;
            wait_timing_cycles(4);
        end
    endtask

    // Zero the per-channel scoreboard counters and sample records
    task automatic clear_scoreboard;
        begin
            for (j = 0; j < 4; j = j + 1) begin
                write_count[j] = 0;
                packet_count[j] = 0;
                last_lane0[j] = 0;
                last_lane1[j] = 0;
                first_lane0[j] = 0;
                first_lane1[j] = 0;
            end
        end
    endtask

    // Reset everything, set bypass, legacy gate, and scoreboard flags for the
    // mode, set model latencies, then release the tile base resets with the
    // given skews. Checks that controlled idle leaves the RFDC resets
    // released
    task automatic reset_scenario;
        input integer selected_mode;
        input integer tile0_latency;
        input integer tile2_latency;
        input integer tile0_skew_ns;
        input integer tile2_skew_ns;
        begin
            scenario_active = 1'b0;
            timing_resetn = 1'b0;
            tile0_base_resetn = 1'b0;
            tile2_base_resetn = 1'b0;
            pps_async = 1'b0;
            arm_cmd = 1'b0;
            disarm_cmd = 1'b0;
            clear_error_mask = 3'b000;
            software_capture_enable = 1'b0;
            bypass = (selected_mode == MODE_IMMEDIATE) ||
                     (selected_mode == MODE_LEGACY);
            legacy_gate_enable = (selected_mode == MODE_LEGACY) ||
                                 (selected_mode == MODE_DUAL);
            tile0_release_latency = tile0_latency;
            tile2_release_latency = tile2_latency;
            selected_event_seen = 1'b0;
            event_required = selected_mode != MODE_IMMEDIATE;
            zero_start_required = selected_mode != MODE_LEGACY;
            save_dual_payload = 1'b0;
            compare_dual_payload = 1'b0;
            clear_scoreboard();
            #40;
            timing_resetn = 1'b1;
            scenario_active = 1'b1;
            if (selected_mode == MODE_IMMEDIATE || selected_mode == MODE_LEGACY)
                software_capture_enable = 1'b1;
            if (tile0_skew_ns <= tile2_skew_ns) begin
                #(tile0_skew_ns);
                tile0_base_resetn = 1'b1;
                #(tile2_skew_ns-tile0_skew_ns);
                tile2_base_resetn = 1'b1;
            end else begin
                #(tile2_skew_ns);
                tile2_base_resetn = 1'b1;
                #(tile0_skew_ns-tile2_skew_ns);
                tile0_base_resetn = 1'b1;
            end
            wait_timing_cycles(20);
            if (!bypass &&
                (!tile0_controlled_resetn || !tile2_controlled_resetn))
                fail("controlled idle asserted RFDC reset before arm");
        end
    endtask

    // Wait until every channel has PACKET_PAIRS writes and one packet, stop
    // capture, and check both channels of each tile began on the same sample
    task automatic wait_for_packet_set;
        integer timeout;
        begin
            timeout = 0;
            while (((write_count[0] < PACKET_PAIRS) ||
                    (write_count[1] < PACKET_PAIRS) ||
                    (write_count[2] < PACKET_PAIRS) ||
                    (write_count[3] < PACKET_PAIRS) ||
                    (packet_count[0] < 1) || (packet_count[1] < 1) ||
                    (packet_count[2] < 1) || (packet_count[3] < 1)) &&
                   timeout < 3000) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (timeout >= 3000)
                $fatal(1, "timeout waiting for four UDP packet contracts");
            software_capture_enable = 1'b0;
            wait_timing_cycles(4);
            if ((write_count[0] < PACKET_PAIRS) ||
                (write_count[1] < PACKET_PAIRS) ||
                (write_count[2] < PACKET_PAIRS) ||
                (write_count[3] < PACKET_PAIRS))
                fail("not every UDP channel accepted a complete packet prefix");
            if ((first_lane0[0] != first_lane0[1]) ||
                (first_lane0[2] != first_lane0[3]))
                fail("the four RFDC streams did not begin consistently by tile");
        end
    endtask

    // Run one capture in the given mode with random base-reset skew.
    // Immediate just captures; legacy checks no writes before PPS; the
    // controller modes arm, check no writes while waiting, then send PPS
    task automatic run_mode;
        input integer selected_mode;
        input integer tile0_latency;
        input integer tile2_latency;
        input integer pps_phase;
        input integer pps_width;
        input save_dual;
        input compare_dual;
        begin
            scenario_id = scenario_id + 1;
            reset_scenario(selected_mode, tile0_latency, tile2_latency,
                           $urandom_range(0, 13), $urandom_range(0, 13));
            save_dual_payload = save_dual;
            compare_dual_payload = compare_dual;

            if (selected_mode == MODE_IMMEDIATE) begin
                wait_for_packet_set();
            end else if (selected_mode == MODE_LEGACY) begin
                wait_timing_cycles(10);
                if ((write_count[0] != 0) || (write_count[1] != 0) ||
                    (write_count[2] != 0) || (write_count[3] != 0))
                    fail("legacy PPS gate wrote before PPS");
                emit_pps(pps_phase, pps_width);
                wait_for_packet_set();
            end else begin
                issue_arm();
                wait_for_both_armed();
                software_capture_enable = 1'b1;
                wait_timing_cycles(8);
                if ((write_count[0] != 0) || (write_count[1] != 0) ||
                    (write_count[2] != 0) || (write_count[3] != 0))
                    fail("controller-driven mode wrote while armed and waiting");
                emit_pps(pps_phase, pps_width);
                wait_for_both_started();
                wait_for_packet_set();
                issue_disarm();
            end

            scenario_active = 1'b0;
        end
    endtask

    // Main test sequence
    initial begin
        // Allow the Xilinx global simulation reset to complete once before
        // applying any logical scenario reset/release sequence.
        #150;

        // One capture in each mode; dual saves its payload and RFDC-only
        // compares against it
        run_mode(MODE_IMMEDIATE, 0, 0, 0, 25, 1'b0, 1'b0);
        $display("PASS: immediate mode");
        run_mode(MODE_LEGACY, 2, 5, 3, 29, 1'b0, 1'b0);
        $display("PASS: legacy UDP PPS-gated mode");
        run_mode(MODE_DUAL, 3, 7, 6, 31, 1'b1, 1'b0);
        $display("PASS: dual RFDC/UDP PPS-gated mode");
        run_mode(MODE_RFDC, 3, 7, 1, 37, 1'b0, 1'b1);
        $display("PASS: RFDC-only PPS mode and dual payload equivalence");

        // Missing PPS must hold both RFDC models reset and produce no data.
        scenario_id = scenario_id + 1;
        reset_scenario(MODE_RFDC, 4, 6, 2, 7);
        issue_arm();
        wait_for_both_armed();
        software_capture_enable = 1'b1;
        wait_timing_cycles(80);
        if (both_started || tile0_controlled_resetn || tile2_controlled_resetn)
            fail("missing PPS did not hold both RFDC resets");
        if ((write_count[0] != 0) || (write_count[1] != 0) ||
            (write_count[2] != 0) || (write_count[3] != 0))
            fail("missing PPS produced FIFO data");
        software_capture_enable = 1'b0;
        issue_disarm();
        scenario_active = 1'b0;

        // A second legal ARM while pending selects a new generation and still
        // releases exactly once on a later PPS.
        scenario_id = scenario_id + 1;
        reset_scenario(MODE_RFDC, 1, 9, 1, 4);
        issue_arm();
        wait_for_both_armed();
        generation_before = arm_generation;
        issue_arm();
        wait_for_both_armed();
        if (arm_generation != generation_before + 1'b1)
            fail("repeated arm did not select a new generation");
        software_capture_enable = 1'b1;
        emit_pps(7, 33);
        wait_for_both_started();
        wait_for_packet_set();
        issue_disarm();
        scenario_active = 1'b0;

        // A PPS before both tiles hold the arm starts nothing. The tile held
        // in base reset takes the pending arm when released; both then start
        // together on a later PPS. late_arm_error is never set.
        scenario_id = scenario_id + 1;
        reset_scenario(MODE_RFDC, 2, 2, 0, 0);
        tile2_base_resetn = 1'b0;
        wait_timing_cycles(6);
        issue_arm();
        wait_for_tile0_armed();
        software_capture_enable = 1'b1;
        emit_pps(0, 24);
        wait_timing_cycles(40);
        if (both_started || (tile0_tvalid != 0) || (tile2_tvalid != 0) ||
            (write_count[0] != 0) || (write_count[2] != 0))
            fail("a PPS before both tiles held the arm started a stream");
        tile2_base_resetn = 1'b1;
        wait_for_both_armed();
        emit_pps(3, 26);
        wait_for_both_started();
        if (late_arm_error)
            fail("late_arm_error was set");
        wait_for_packet_set();
        issue_disarm();
        scenario_active = 1'b0;
        run_mode(MODE_RFDC, 2, 2, 4, 27, 1'b0, 1'b0);

        // Losing one tile's base reset after the go event: that tile loses
        // its arm and does not start or send data (the other tile may start
        // alone; software checks both_started). A clean reinitialization
        // must recover.
        scenario_id = scenario_id + 1;
        reset_scenario(MODE_DUAL, 5, 3, 2, 3);
        issue_arm();
        wait_for_both_armed();
        software_capture_enable = 1'b1;
        @(negedge tile0_clk);
        tile0_base_resetn = 1'b0;
        wait_timing_cycles(16);
        emit_pps(2, 28);
        wait_timing_cycles(30);
        if (both_started || tile0_started || (write_count[0] != 0) ||
            (write_count[1] != 0))
            fail("base-reset arm loss let the reset tile start");
        software_capture_enable = 1'b0;
        tile0_base_resetn = 1'b1;
        wait_for_cmd_ready();
        issue_disarm();
        scenario_active = 1'b0;
        run_mode(MODE_DUAL, 5, 3, 5, 35, 1'b0, 1'b0);

        // Mode changes are legal while disarmed and must not assert either
        // RFDC reset without an ARM command.
        scenario_id = scenario_id + 1;
        reset_scenario(MODE_IMMEDIATE, 0, 0, 1, 1);
        software_capture_enable = 1'b0;
        bypass = 1'b0;
        wait_timing_cycles(16);
        if (!tile0_controlled_resetn || !tile2_controlled_resetn)
            fail("disarmed switch into controlled mode asserted reset");
        bypass = 1'b1;
        wait_timing_cycles(16);
        if (!tile0_controlled_resetn || !tile2_controlled_resetn)
            fail("switch back to bypass asserted reset");
        scenario_active = 1'b0;

        // Randomize model latency, independent tile clocks, PPS phase, mode,
        // and base-reset release ordering. Each run performs a fresh arm.
        for (i = 0; i < 24; i = i + 1) begin
            tile0_half_period = 2 + $urandom_range(0, 5);
            tile2_half_period = 2 + $urandom_range(0, 6);
            phase_delay = $urandom_range(0, 9);
            pulse_width = 22 + $urandom_range(0, 45);
            mode = (i[0]) ? MODE_DUAL : MODE_RFDC;
            run_mode(mode,
                     $urandom_range(0, 15),
                     $urandom_range(0, 15),
                     phase_delay,
                     pulse_width,
                     1'b0,
                     1'b0);
        end
        $display("PASS: randomized clocks/latency/phase/reset ordering");

        // No valid sequence may set the invalid-command or mismatch errors
        if (invalid_command_error)
            fail("valid capture sequences set invalid_command_error");
        if (generation_mismatch_error)
            fail("valid capture sequences set generation_mismatch_error");

        // Print the pass marker only when no errors were logged
        if (error_count == 0) begin
            $display("PPS_RFDC_UDP_INTEGRATION_PASS");
            $finish;
        end else begin
            $fatal(1, "PPS/RFDC/UDP integration failed with %0d errors", error_count);
        end
    end

    // Global simulation timeout (10 ms)
    initial begin
        #10000000;
        $fatal(1, "PPS/RFDC/UDP integration simulation timeout");
    end

endmodule

`default_nettype wire

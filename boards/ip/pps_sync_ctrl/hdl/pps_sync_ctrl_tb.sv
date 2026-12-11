///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_tb.sv
//
//  Self-checking testbench for pps_sync_ctrl (controller core, no AXI)
//  Drives the discrete command inputs with an asynchronous PPS and two
//  unrelated tile clocks. Checks bypass boot, PPS event counting across
//  phases and widths, arm/PPS reset release on a tile clock edge, base-reset
//  authority, missing/late PPS and late-arm rejection, one release per arm,
//  and randomized clock ratios; prints a tile-0 PPS-to-release latency
//  histogram. Prints PPS_SYNC_CTRL_CORE_PASS on success.
//  Run by sim_pps_sync_ctrl.bash.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module pps_sync_ctrl_tb;

    // Controller parameters
    localparam integer GENERATION_WIDTH = 8;
    localparam integer PPS_SEQUENCE_WIDTH = 32;

    // Clocks: timing_clk is 100 MHz; tile half periods (ns) are changed by
    // the test to vary clock ratios
    reg timing_clk = 1'b0;
    reg tile0_clk = 1'b0;
    reg tile2_clk = 1'b0;
    integer tile0_half_period = 3;
    integer tile2_half_period = 5;

    // Resets and controller command inputs (timing_clk domain). PPS starts
    // high and the controller boots in bypass
    reg timing_resetn = 1'b0;
    reg tile0_base_resetn = 1'b0;
    reg tile2_base_resetn = 1'b0;
    reg pps_async = 1'b1;
    reg bypass = 1'b1;
    reg arm_cmd = 1'b0;
    reg disarm_cmd = 1'b0;
    reg [2:0] clear_error_mask = 3'b000;

    // DUT outputs
    wire cmd_ready;
    wire tile0_controlled_resetn;
    wire tile2_controlled_resetn;
    wire tile0_armed;
    wire tile2_armed;
    wire tile0_started;
    wire tile2_started;
    wire [GENERATION_WIDTH-1:0] tile0_arm_generation;
    wire [GENERATION_WIDTH-1:0] tile2_arm_generation;
    wire [PPS_SEQUENCE_WIDTH-1:0] tile0_accepted_pps_sequence;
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

    // Error count, clock cycle counters, and tile-0 release latency stats
    integer error_count = 0;
    integer tile0_cycle_count = 0;
    integer tile2_cycle_count = 0;
    integer release_count = 0;
    integer latency_start_cycle = 0;
    integer latency_min = 1000000;
    integer latency_max = 0;
    integer latency_samples = 0;
    integer latency_histogram [0:63];
    integer observed_latency;
    // Loop index / PPS sequence snapshot and PPS stimulus variables
    integer i;
    integer phase;
    integer random_phase;
    integer random_width;
    // Time of the last tile clock edge, for reset-release alignment checks
    time last_tile0_posedge = 0;
    time last_tile2_posedge = 0;
    // Latency tracking enable, state-coverage flags, and previous armed
    // state for disarm detection
    reg track_release = 1'b0;
    reg seen_bypass_tile0 = 1'b0;
    reg seen_bypass_tile2 = 1'b0;
    reg seen_armed_tile0 = 1'b0;
    reg seen_armed_tile2 = 1'b0;
    reg seen_started_tile0 = 1'b0;
    reg seen_started_tile2 = 1'b0;
    reg seen_disarmed_tile0 = 1'b0;
    reg seen_disarmed_tile2 = 1'b0;
    reg seen_late_arm_error = 1'b0;
    reg previous_tile0_armed = 1'b0;
    reg previous_tile2_armed = 1'b0;

    // Device under test: controller core with 3-stage CDC synchronizers
    pps_sync_ctrl #(
        .GENERATION_WIDTH(GENERATION_WIDTH),
        .PPS_SEQUENCE_WIDTH(PPS_SEQUENCE_WIDTH),
        .CDC_SYNC_STAGES(3)
    ) dut (
        .timing_clk(timing_clk),
        .timing_resetn(timing_resetn),
        .pps_async(pps_async),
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
        .tile0_armed_timing(),
        .tile0_started_timing(),
        .tile0_arm_generation(tile0_arm_generation),
        .tile0_accepted_pps_sequence(tile0_accepted_pps_sequence),
        .tile2_clk(tile2_clk),
        .tile2_base_resetn(tile2_base_resetn),
        .tile2_controlled_resetn(tile2_controlled_resetn),
        .tile2_armed(tile2_armed),
        .tile2_started(tile2_started),
        .tile2_armed_timing(),
        .tile2_started_timing(),
        .tile2_arm_generation(tile2_arm_generation),
        .tile2_accepted_pps_sequence(tile2_accepted_pps_sequence),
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

    // Clock generators
    always #5 timing_clk = ~timing_clk;
    always begin
        #(tile0_half_period) tile0_clk = ~tile0_clk;
    end
    always begin
        #(tile2_half_period) tile2_clk = ~tile2_clk;
    end

    // Tile 0 monitor: counts cycles, flags an unknown controlled reset, and
    // records bypass, armed, started, and disarm coverage
    always @(posedge tile0_clk) begin
        tile0_cycle_count = tile0_cycle_count + 1;
        last_tile0_posedge = $time;
        if (tile0_base_resetn &&
            ((tile0_controlled_resetn !== 1'b0) &&
             (tile0_controlled_resetn !== 1'b1))) begin
            $error("tile0 controlled reset is unknown at %0t", $time);
            error_count = error_count + 1;
        end
        if (tile0_base_resetn) begin
            if (bypass && tile0_controlled_resetn)
                seen_bypass_tile0 = 1'b1;
            if (tile0_armed && !tile0_started)
                seen_armed_tile0 = 1'b1;
            if (tile0_started)
                seen_started_tile0 = 1'b1;
            if (previous_tile0_armed && !tile0_armed)
                seen_disarmed_tile0 = 1'b1;
            previous_tile0_armed = tile0_armed;
        end
    end

    // Tile 2 monitor: same checks and coverage as tile 0
    always @(posedge tile2_clk) begin
        tile2_cycle_count = tile2_cycle_count + 1;
        last_tile2_posedge = $time;
        if (tile2_base_resetn &&
            ((tile2_controlled_resetn !== 1'b0) &&
             (tile2_controlled_resetn !== 1'b1))) begin
            $error("tile2 controlled reset is unknown at %0t", $time);
            error_count = error_count + 1;
        end
        if (tile2_base_resetn) begin
            if (bypass && tile2_controlled_resetn)
                seen_bypass_tile2 = 1'b1;
            if (tile2_armed && !tile2_started)
                seen_armed_tile2 = 1'b1;
            if (tile2_started)
                seen_started_tile2 = 1'b1;
            if (previous_tile2_armed && !tile2_armed)
                seen_disarmed_tile2 = 1'b1;
            previous_tile2_armed = tile2_armed;
        end
    end

    // Record late_arm_error for coverage
    always @(posedge timing_clk) begin
        if (late_arm_error)
            seen_late_arm_error = 1'b1;
    end

    // Controller-driven deassertion while armed must coincide with a local
    // tile clock edge. Base-reset and bypass releases are intentionally exempt.
    always @(posedge tile0_controlled_resetn) begin
        if (!bypass && tile0_base_resetn && tile0_armed) begin
            if ($time != last_tile0_posedge) begin
                $error("tile0 reset deasserted away from tile clock at %0t", $time);
                error_count = error_count + 1;
            end
            // Record tile-0 cycles from the PPS emit to this release
            if (track_release) begin
                release_count = release_count + 1;
                observed_latency = tile0_cycle_count - latency_start_cycle;
                if (observed_latency < latency_min)
                    latency_min = observed_latency;
                if (observed_latency > latency_max)
                    latency_max = observed_latency;
                if ((observed_latency >= 0) && (observed_latency < 64))
                    latency_histogram[observed_latency] =
                        latency_histogram[observed_latency] + 1;
                latency_samples = latency_samples + 1;
            end
        end
    end

    // Tile 2 alignment check (no latency tracking)
    always @(posedge tile2_controlled_resetn) begin
        if (!bypass && tile2_base_resetn && tile2_armed &&
            ($time != last_tile2_posedge)) begin
            $error("tile2 reset deasserted away from tile clock at %0t", $time);
            error_count = error_count + 1;
        end
    end

    // Log an error and count it when condition is true
    task automatic fail_if;
        input condition;
        input [8*120-1:0] message;
        begin
            if (condition) begin
                $error("%0s", message);
                error_count = error_count + 1;
            end
        end
    endtask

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
            while (!cmd_ready && (timeout < 1000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!cmd_ready) begin
                $fatal(1, "timeout waiting for cmd_ready");
            end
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
            while ((tile0_armed || tile2_armed) && (timeout < 1000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (tile0_armed || tile2_armed)
                $fatal(1, "timeout waiting for disarm");
            wait_for_cmd_ready();
        end
    endtask

    // Wait for both_armed, then check both tiles are armed with the same
    // generation and both controlled resets are asserted
    task automatic wait_for_both_armed;
        integer timeout;
        begin
            timeout = 0;
            while (!both_armed && (timeout < 1000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!both_armed)
                $fatal(1, "timeout waiting for both_armed");
            fail_if(!tile0_armed || !tile2_armed,
                    "both_armed asserted without both local armed states");
            fail_if(tile0_arm_generation != tile2_arm_generation,
                    "tiles acknowledged different arm generations");
            fail_if(tile0_controlled_resetn || tile2_controlled_resetn,
                    "armed controller did not assert both stream resets");
        end
    endtask

    // Wait for both_started, then check both resets are released and both
    // tiles report the same accepted PPS sequence and arm generation
    task automatic wait_for_both_started;
        integer timeout;
        begin
            timeout = 0;
            while (!both_started && (timeout < 1000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!both_started)
                $fatal(1, "timeout waiting for both_started");
            fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                    "started controller did not release both resets");
            fail_if(tile0_accepted_pps_sequence !=
                    tile2_accepted_pps_sequence,
                    "tiles accepted different PPS sequences");
            fail_if(tile0_accepted_pps_sequence != accepted_pps_sequence,
                    "tile PPS sequence differs from timing-domain acceptance");
            fail_if(tile0_arm_generation != tile2_arm_generation,
                    "started tiles report different arm generations");
            fail_if(generation_mismatch_error,
                    "generation mismatch error asserted during valid capture");
        end
    endtask

    // Drive a PPS pulse phase_delay ns after a timing_clk edge for
    // high_width ns, and mark the tile-0 cycle used as the latency start
    task automatic emit_pps;
        input integer phase_delay;
        input integer high_width;
        begin
            @(posedge timing_clk);
            #(phase_delay);
            latency_start_cycle = tile0_cycle_count;
            pps_async = 1'b1;
            #(high_width);
            pps_async = 1'b0;
        end
    endtask

    // Pulse clear_error_mask = 3'b111 for one timing cycle
    task automatic clear_sticky_errors;
        begin
            @(negedge timing_clk);
            clear_error_mask = 3'b111;
            @(negedge timing_clk);
            clear_error_mask = 3'b000;
            wait_timing_cycles(2);
        end
    endtask

    // Arm, send one PPS, wait for both started, and check tile 0 released
    // its reset exactly once
    task automatic run_capture;
        input integer phase_delay;
        input integer high_width;
        integer releases_before;
        begin
            issue_arm();
            wait_for_both_armed();
            releases_before = release_count;
            track_release = 1'b1;
            emit_pps(phase_delay, high_width);
            wait_for_both_started();
            track_release = 1'b0;
            fail_if(release_count != (releases_before + 1),
                    "one arm did not cause exactly one tile0 reset release");
        end
    endtask

    // Main test sequence
    initial begin
        // Clear the latency histogram
        for (i = 0; i < 64; i = i + 1)
            latency_histogram[i] = 0;

        // Keep logical resets active until after the Xilinx global simulation
        // reset. PPS starts high to exercise the startup-high requirement.
        #150;
        tile0_base_resetn = 1'b1;
        tile2_base_resetn = 1'b1;
        timing_resetn = 1'b1;

        // Bypass boot passes base resets through, and the startup-high PPS
        // counts as exactly one event
        wait_timing_cycles(12);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "bypass boot did not pass base resets through");
        fail_if(pps_sequence != 1,
                "PPS already high at reset release did not create one event");
        wait_timing_cycles(8);
        fail_if(pps_sequence != 1,
                "sustained PPS high created duplicate events");
        pps_async = 1'b0;
        wait_timing_cycles(8);
        $display("PASS: shell/default/bypass checks");

        // Sweep every integer-nanosecond phase of the 10 ns timing clock.
        for (phase = 0; phase < 10; phase = phase + 1) begin
            i = pps_sequence;
            emit_pps(phase, 21);
            wait_timing_cycles(10);
            fail_if(pps_sequence != (i + 1),
                    "phase-swept PPS was missed or duplicated");
        end

        // A long pulse and two distinct pulses must produce one and two events.
        i = pps_sequence;
        emit_pps(3, 97);
        wait_timing_cycles(10);
        fail_if(pps_sequence != (i + 1),
                "long PPS level created the wrong event count");
        i = pps_sequence;
        emit_pps(1, 24);
        wait_timing_cycles(5);
        emit_pps(7, 24);
        wait_timing_cycles(10);
        fail_if(pps_sequence != (i + 2),
                "repeated valid PPS pulses created the wrong event count");
        $display("PASS: asynchronous PPS phase/width/event checks");

        // Enter controlled mode. The mode alone must not assert reset; arm does.
        bypass = 1'b0;
        wait_timing_cycles(12);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "controlled idle mode asserted reset before arm");

        // One full arm/PPS/start capture in controlled mode
        run_capture(2, 27);

        // Base reset while STARTED has direct authority, clears only the local
        // controller, and returns to released controlled-idle after deassertion.
        wait_for_cmd_ready();
        @(negedge tile0_clk);
        tile0_base_resetn = 1'b0;
        #1;
        fail_if(tile0_controlled_resetn,
                "tile0 base reset did not assert controlled reset");
        repeat (4) @(posedge tile0_clk);
        @(negedge tile0_clk);
        tile0_base_resetn = 1'b1;
        repeat (4) @(posedge tile0_clk);
        fail_if(tile0_armed || tile0_started,
                "tile0 base reset did not clear local state");
        fail_if(!tile0_controlled_resetn,
                "tile0 did not return to released idle after base reset");
        fail_if(!tile2_started,
                "tile0 base reset incorrectly cleared tile2 STARTED");
        issue_disarm();

        // PPS already high when armed is an old event and cannot start either
        // tile. Only a later synchronized rising edge may release the resets.
        i = pps_sequence;
        @(negedge timing_clk);
        pps_async = 1'b1;
        wait_timing_cycles(12);
        fail_if(pps_sequence != (i + 1),
                "pre-arm high PPS did not create exactly one timing event");
        issue_arm();
        wait_for_both_armed();
        wait_timing_cycles(15);
        fail_if(tile0_started || tile2_started,
                "arming while PPS high reused an old event");
        pps_async = 1'b0;
        wait_timing_cycles(8);
        track_release = 1'b1;
        emit_pps(3, 26);
        wait_for_both_started();
        track_release = 1'b0;
        issue_disarm();

        // Deterministically sweep relative tile-clock phases with unrelated
        // timing, tile-0, and tile-2 clock periods.
        tile0_half_period = 3;
        tile2_half_period = 5;
        for (phase = 0; phase < 12; phase = phase + 1) begin
            run_capture(phase % 10, 23 + (phase % 4));
            issue_disarm();
        end
        run_capture(1, 25);
        $display("PASS: one-tile/reset release directed checks");

        // STARTED is sticky and later PPS events cannot release again.
        i = release_count;
        track_release = 1'b1;
        emit_pps(4, 26);
        wait_timing_cycles(12);
        track_release = 1'b0;
        fail_if(!both_started, "STARTED was not sticky after a later PPS");
        fail_if(release_count != i,
                "one arm caused more than one reset release");
        issue_disarm();
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "disarm did not leave stream resets released");

        // Base reset while armed invalidates atomic coordination. A PPS after
        // the timing domain observes the lost local state must be rejected.
        issue_arm();
        wait_for_both_armed();
        tile0_base_resetn = 1'b0;
        wait_timing_cycles(12);
        fail_if(tile0_armed, "base reset while armed did not clear tile0");
        tile0_base_resetn = 1'b1;
        wait_timing_cycles(8);
        emit_pps(4, 25);
        wait_timing_cycles(12);
        fail_if(!late_arm_error,
                "lost tile arm state did not reject the next PPS");
        fail_if(tile0_started || tile2_started,
                "base-reset arm loss allowed a partial start");
        issue_disarm();
        clear_sticky_errors();

        // Missing PPS holds reset and STARTED remains clear until disarm.
        issue_arm();
        wait_for_both_armed();
        wait_timing_cycles(40);
        fail_if(tile0_started || tile2_started,
                "missing PPS unexpectedly started a tile");
        fail_if(tile0_controlled_resetn || tile2_controlled_resetn,
                "missing PPS unexpectedly released a stream reset");
        issue_disarm();

        // Hold one tile in base reset so the arm cannot be atomically accepted.
        tile2_base_resetn = 1'b0;
        wait_timing_cycles(5);
        issue_arm();
        emit_pps(1, 28);
        wait_timing_cycles(15);
        fail_if(!late_arm_error,
                "partial/late arm did not set late_arm_error");
        fail_if(tile0_started || tile2_started,
                "partial arm accepted a PPS event");
        tile2_base_resetn = 1'b1;
        wait_for_cmd_ready();
        wait_timing_cycles(12);
        emit_pps(2, 25);
        wait_timing_cycles(15);
        fail_if(tile0_started || tile2_started,
                "rejected late arm accepted a later PPS without rearm");

        // A new generation clears the blocked request and coordinates both.
        clear_sticky_errors();
        run_capture(6, 29);
        fail_if(tile0_arm_generation != arm_generation,
                "tile arm generation differs from issued generation");
        issue_disarm();

        // Runt pulse may be ignored; regardless, one arm can release only once.
        issue_arm();
        wait_for_both_armed();
        i = release_count;
        track_release = 1'b1;
        emit_pps(2, 1);
        wait_timing_cycles(10);
        if (!both_started)
            emit_pps(5, 24);
        wait_for_both_started();
        emit_pps(1, 24);
        wait_timing_cycles(12);
        track_release = 1'b0;
        fail_if(release_count != (i + 1),
                "runt/double PPS caused more than one release per arm");
        issue_disarm();
        $display("PASS: two-tile generation/late-arm coordination");

        // Randomized phase/width and clock-ratio regression. Clock ratios are
        // changed only while disarmed and both outputs are released.
        for (i = 0; i < 32; i = i + 1) begin
            tile0_half_period = 2 + $urandom_range(0, 5);
            tile2_half_period = 3 + $urandom_range(0, 6);
            random_phase = $urandom_range(0, 9);
            random_width = 21 + $urandom_range(0, 59);
            wait_timing_cycles(8);
            run_capture(random_phase, random_width);
            issue_disarm();
        end

        // Bypass after an arm must release both paths and can never assert one.
        issue_arm();
        wait_for_both_armed();
        bypass = 1'b1;
        wait_timing_cycles(15);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "bypass failed to release an armed reset");
        fail_if(tile0_armed || tile2_armed,
                "bypass failed to clear local armed states");
        wait_timing_cycles(10);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "bypass introduced a reset assertion");

        // Final sticky-error and state-coverage checks
        fail_if(invalid_command_error,
                "valid regression unexpectedly set invalid-command error");
        fail_if(generation_mismatch_error,
                "valid regression unexpectedly set generation mismatch");
        fail_if(!seen_bypass_tile0 || !seen_bypass_tile2,
                "coverage missed bypass on one or both tiles");
        fail_if(!seen_armed_tile0 || !seen_armed_tile2,
                "coverage missed armed state on one or both tiles");
        fail_if(!seen_started_tile0 || !seen_started_tile2,
                "coverage missed started state on one or both tiles");
        fail_if(!seen_disarmed_tile0 || !seen_disarmed_tile2,
                "coverage missed disarm transition on one or both tiles");
        fail_if(!seen_late_arm_error,
                "coverage missed late-arm error transition");

        // Report tile-0 PPS-to-release latency range and histogram
        $display("LATENCY_TILE0_CYCLES samples=%0d min=%0d max=%0d",
                 latency_samples, latency_min, latency_max);
        for (i = 0; i < 64; i = i + 1) begin
            if (latency_histogram[i] != 0)
                $display("LATENCY_HISTOGRAM cycles=%0d count=%0d",
                         i, latency_histogram[i]);
        end

        // Print the pass marker only when no errors were logged
        if (error_count == 0) begin
            $display("PASS: randomized robustness regression");
            $display("PPS_SYNC_CTRL_CORE_PASS");
            $finish;
        end else begin
            $fatal(1, "PPS sync controller core test failed with %0d errors",
                   error_count);
        end
    end

    // Global simulation timeout (1 ms)
    initial begin
        #1000000;
        $fatal(1, "PPS sync controller core simulation timeout");
    end

endmodule

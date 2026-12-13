///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_tb.sv
//
//  Self-checking testbench for pps_sync_ctrl (controller core, no AXI)
//  Drives the discrete command inputs with an asynchronous PPS, two
//  unrelated tile clocks and a fast clock at 8x each tile clock. Checks:
//  - bypass boot and controlled idle leave the stream resets released;
//  - each tile's edge detector gives exactly one strobe per qualified PPS
//    edge (none for an edge without the qualifying low time, none for a PPS
//    already high), and counts edges;
//  - the PPS-to-strobe time matches the documented formula
//    (4 + phase_adjust + 8 - edge_phase fast cycles, plus less than one fast
//    cycle) for PPS phases swept across the tile clock and every
//    phase_adjust value;
//  - arm, go and start: both tiles start on the same PPS edge, release one
//    tile cycle after their strobe on a tile clock edge, report the same
//    accepted sequence, and start once per arm;
//  - the go window: no go within GO_GUARD_CYCLES of an edge, and none
//    between GO_LATE_CYCLES and PPS_ABSENT_CYCLES, so the next edge is used;
//  - missing PPS, disarm, base-reset and bypass behavior;
//  - an unlocked fast clock gives no strobes and no false strobe on relock;
//  - randomized tile clock ratios and PPS phases.
//  Prints PPS_SYNC_CTRL_CORE_PASS on success. Run by sim_pps_sync_ctrl.bash.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module pps_sync_ctrl_tb;

    // Controller parameters, with short windows for simulation
    localparam integer GENERATION_WIDTH = 8;
    localparam integer PPS_SEQUENCE_WIDTH = 32;
    localparam integer GO_GUARD_CYCLES = 20;
    localparam integer GO_LATE_CYCLES = 300;
    localparam integer PPS_ABSENT_CYCLES = 600;
    localparam integer QUAL_CYCLES = 6;

    // Clocks: timing_clk is 100 MHz. Each tile clock is divided from its
    // fast clock (8x), so tile edges fall on fast edges as with the MMCM.
    reg timing_clk = 1'b0;
    reg tile0_fast_clk = 1'b0;
    reg tile2_fast_clk = 1'b0;
    reg tile0_clk = 1'b0;
    reg tile2_clk = 1'b0;
    real tile0_fast_half = 0.375;       // tile0 period 6 ns
    real tile2_fast_half = 0.625;       // tile2 period 10 ns
    integer tile0_div = 0;
    integer tile2_div = 0;

    // Resets, locks, command inputs (timing_clk domain) and phase adjust
    reg timing_resetn = 1'b0;
    reg tile0_base_resetn = 1'b0;
    reg tile2_base_resetn = 1'b0;
    reg tile0_fast_locked = 1'b1;
    reg tile2_fast_locked = 1'b1;
    reg pps_async = 1'b1;
    reg bypass = 1'b1;
    reg arm_cmd = 1'b0;
    reg disarm_cmd = 1'b0;
    reg [2:0] clear_error_mask = 3'b000;
    reg [2:0] tile0_phase_adjust = 3'd0;
    reg [2:0] tile2_phase_adjust = 3'd0;

    // DUT outputs
    wire pps_level;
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
    wire tile0_pps_strobe;
    wire tile2_pps_strobe;
    wire [31:0] tile0_edge_count;
    wire [31:0] tile2_edge_count;
    wire [2:0] tile0_edge_phase;
    wire [2:0] tile2_edge_phase;
    wire tile0_edge_valid;
    wire tile2_edge_valid;
    wire [GENERATION_WIDTH-1:0] arm_generation;
    wire [PPS_SEQUENCE_WIDTH-1:0] pps_sequence;
    wire [PPS_SEQUENCE_WIDTH-1:0] accepted_pps_sequence;
    wire arm_pending;
    wire both_armed;
    wire both_started;
    wire late_arm_error;
    wire invalid_command_error;
    wire generation_mismatch_error;

    // Error count and loop variables
    integer error_count = 0;
    integer i;
    integer k;
    integer n;
    integer count_before;
    integer tile0_strobes = 0;
    integer tile2_strobes = 0;
    integer tile0_releases = 0;
    integer tile2_releases = 0;
    integer start_edge_tile0;
    integer start_edge_tile2;
    real offset;
    real residue;
    real fast_period;
    realtime pps_rise_time = 0;
    realtime tile0_strobe_time = 0;
    realtime tile2_strobe_time = 0;
    realtime last_tile0_posedge = 0;
    realtime last_tile2_posedge = 0;
    reg check_formula = 1'b0;
    integer formula_checks = 0;

    // Device under test
    pps_sync_ctrl #(
        .GENERATION_WIDTH(GENERATION_WIDTH),
        .PPS_SEQUENCE_WIDTH(PPS_SEQUENCE_WIDTH),
        .CDC_SYNC_STAGES(3),
        .GO_GUARD_CYCLES(GO_GUARD_CYCLES),
        .GO_LATE_CYCLES(GO_LATE_CYCLES),
        .PPS_ABSENT_CYCLES(PPS_ABSENT_CYCLES),
        .QUAL_CYCLES(QUAL_CYCLES)
    ) dut (
        .timing_clk(timing_clk),
        .timing_resetn(timing_resetn),
        .pps_async(pps_async),
        .pps_level(pps_level),
        .tile0_fast_clk(tile0_fast_clk),
        .tile0_fast_locked(tile0_fast_locked),
        .tile0_phase_adjust(tile0_phase_adjust),
        .tile2_fast_clk(tile2_fast_clk),
        .tile2_fast_locked(tile2_fast_locked),
        .tile2_phase_adjust(tile2_phase_adjust),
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
        .tile0_pps_strobe(tile0_pps_strobe),
        .tile0_edge_count(tile0_edge_count),
        .tile0_edge_phase(tile0_edge_phase),
        .tile0_edge_valid(tile0_edge_valid),
        .tile2_clk(tile2_clk),
        .tile2_base_resetn(tile2_base_resetn),
        .tile2_controlled_resetn(tile2_controlled_resetn),
        .tile2_armed(tile2_armed),
        .tile2_started(tile2_started),
        .tile2_armed_timing(),
        .tile2_started_timing(),
        .tile2_arm_generation(tile2_arm_generation),
        .tile2_accepted_pps_sequence(tile2_accepted_pps_sequence),
        .tile2_pps_strobe(tile2_pps_strobe),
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

    // Clock generators
    always #5 timing_clk = ~timing_clk;
    always begin
        #(tile0_fast_half) tile0_fast_clk = ~tile0_fast_clk;
    end
    always begin
        #(tile2_fast_half) tile2_fast_clk = ~tile2_fast_clk;
    end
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

    // Tile edge times, strobe counts and widths
    always @(posedge tile0_clk) begin
        last_tile0_posedge = $realtime;
        if (tile0_base_resetn && (tile0_controlled_resetn !== 1'b0) &&
            (tile0_controlled_resetn !== 1'b1)) begin
            $error("tile0 controlled reset is unknown at %0t", $realtime);
            error_count = error_count + 1;
        end
    end
    always @(posedge tile2_clk) begin
        last_tile2_posedge = $realtime;
        if (tile2_base_resetn && (tile2_controlled_resetn !== 1'b0) &&
            (tile2_controlled_resetn !== 1'b1)) begin
            $error("tile2 controlled reset is unknown at %0t", $realtime);
            error_count = error_count + 1;
        end
    end
    always @(posedge tile0_pps_strobe) begin
        tile0_strobes = tile0_strobes + 1;
        tile0_strobe_time = $realtime;
    end
    always @(posedge tile2_pps_strobe) begin
        tile2_strobes = tile2_strobes + 1;
        tile2_strobe_time = $realtime;
    end
    // A strobe lasts exactly one tile cycle
    always @(negedge tile0_pps_strobe) begin
        if ((tile0_strobe_time > 0.0) &&
            ((($realtime - tile0_strobe_time) - 16.0 * tile0_fast_half > 0.02) ||
             (($realtime - tile0_strobe_time) - 16.0 * tile0_fast_half < -0.02))) begin
            $error("tile0 strobe width %f at %f", $realtime - tile0_strobe_time, $realtime);
            error_count = error_count + 1;
        end
    end

    // Controlled releases while armed: on a tile clock edge, one tile cycle
    // after that tile's strobe
    always @(posedge tile0_controlled_resetn) begin
        if (!bypass && tile0_base_resetn && tile0_armed) begin
            tile0_releases = tile0_releases + 1;
            if ($realtime != last_tile0_posedge) begin
                $error("tile0 release away from tile clock at %0t", $realtime);
                error_count = error_count + 1;
            end
            if ((($realtime - tile0_strobe_time) - 16.0 * tile0_fast_half > 0.02) ||
                (($realtime - tile0_strobe_time) - 16.0 * tile0_fast_half < -0.02)) begin
                $error("tile0 release %f after its strobe", $realtime - tile0_strobe_time);
                error_count = error_count + 1;
            end
        end
    end
    always @(posedge tile2_controlled_resetn) begin
        if (!bypass && tile2_base_resetn && tile2_armed) begin
            tile2_releases = tile2_releases + 1;
            if ($realtime != last_tile2_posedge) begin
                $error("tile2 release away from tile clock at %0t", $realtime);
                error_count = error_count + 1;
            end
            if ((($realtime - tile2_strobe_time) - 16.0 * tile2_fast_half > 0.02) ||
                (($realtime - tile2_strobe_time) - 16.0 * tile2_fast_half < -0.02)) begin
                $error("tile2 release %f after its strobe", $realtime - tile2_strobe_time);
                error_count = error_count + 1;
            end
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

    task automatic wait_timing_cycles;
        input integer count;
        integer c;
        begin
            for (c = 0; c < count; c = c + 1)
                @(posedge timing_clk);
        end
    endtask

    task automatic wait_for_cmd_ready;
        integer timeout;
        begin
            timeout = 0;
            while (!cmd_ready && (timeout < 1000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!cmd_ready)
                $fatal(1, "timeout waiting for cmd_ready");
        end
    endtask

    task automatic issue_arm;
        begin
            wait_for_cmd_ready();
            @(negedge timing_clk);
            arm_cmd = 1'b1;
            @(negedge timing_clk);
            arm_cmd = 1'b0;
        end
    endtask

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

    // Wait until both tiles hold the arm and have taken the go event
    task automatic wait_for_go;
        integer timeout;
        begin
            timeout = 0;
            while (!(dut.tile0_controller.go && dut.tile2_controller.go) &&
                   (timeout < 2000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!(dut.tile0_controller.go && dut.tile2_controller.go))
                $fatal(1, "timeout waiting for the go event");
            fail_if(!both_armed, "go delivered without both_armed");
            fail_if(tile0_controlled_resetn || tile2_controlled_resetn,
                    "armed controller did not assert both stream resets");
        end
    endtask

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
            fail_if(tile0_accepted_pps_sequence != tile2_accepted_pps_sequence,
                    "tiles accepted different PPS sequences");
            fail_if(tile0_accepted_pps_sequence != accepted_pps_sequence,
                    "tile PPS sequence differs from the go event");
            fail_if(generation_mismatch_error,
                    "generation mismatch error during a valid capture");
        end
    endtask

    // PPS pulse starting offset_ns after a timing_clk edge, high width_ns,
    // followed by a low time long enough to qualify the next edge
    task automatic emit_pps;
        input real offset_ns;
        input integer width_ns;
        begin
            @(posedge timing_clk);
            #(offset_ns);
            pps_rise_time = $realtime;
            pps_async = 1'b1;
            #(width_ns);
            pps_async = 1'b0;
            #(40);
        end
    endtask

    // Arm, wait for the go event, send one PPS, and check both tiles
    // started on it, once
    task automatic run_capture;
        input real offset_ns;
        input integer width_ns;
        integer releases0;
        integer releases2;
        integer edges0;
        integer edges2;
        begin
            issue_arm();
            wait_for_go();
            releases0 = tile0_releases;
            releases2 = tile2_releases;
            edges0 = tile0_edge_count;
            edges2 = tile2_edge_count;
            emit_pps(offset_ns, width_ns);
            wait_for_both_started();
            wait_timing_cycles(4);
            fail_if(tile0_releases != releases0 + 1,
                    "one arm did not release tile0 exactly once");
            fail_if(tile2_releases != releases2 + 1,
                    "one arm did not release tile2 exactly once");
            fail_if((tile0_edge_count != edges0 + 1) ||
                    (tile2_edge_count != edges2 + 1),
                    "the start edge was not the next edge on both tiles");
        end
    endtask

    // Main test sequence
    initial begin
        #150;
        tile0_base_resetn = 1'b1;
        tile2_base_resetn = 1'b1;
        timing_resetn = 1'b1;

        // Bypass boot passes base resets through. PPS starts high: neither
        // the timing count nor the tile detectors count it
        wait_timing_cycles(12);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "bypass boot did not pass base resets through");
        fail_if((tile0_strobes != 0) || (tile2_strobes != 0),
                "PPS high at boot created a tile strobe");
        pps_async = 1'b0;
        wait_timing_cycles(8);
        $display("PASS: bypass boot");

        // One strobe and one count per qualified edge on both tiles
        for (i = 0; i < 10; i = i + 1) begin
            count_before = tile0_strobes;
            n = tile2_strobes;
            emit_pps(i + 0.13, 21 + i);
            wait_timing_cycles(4);
            fail_if(tile0_strobes != count_before + 1, "tile0 strobe count");
            fail_if(tile2_strobes != n + 1, "tile2 strobe count");
        end
        fail_if(tile0_edge_count != tile0_strobes, "tile0 edge count");
        fail_if(tile2_edge_count != tile2_strobes, "tile2 edge count");
        fail_if(!tile0_edge_valid || !tile2_edge_valid, "edge valid not set");

        // An edge without the qualifying low time is ignored
        count_before = tile0_strobes;
        @(posedge timing_clk);
        pps_async = 1'b1;
        #20;
        pps_async = 1'b0;
        #1.3;                       // shorter than QUAL_CYCLES fast cycles
        pps_async = 1'b1;
        #20;
        pps_async = 1'b0;
        #40;
        wait_timing_cycles(4);
        fail_if(tile0_strobes != count_before + 1,
                "an unqualified edge was counted or the first was missed");
        $display("PASS: edge detection and qualification");

        // Strobe timing formula on tile 0, PPS phase swept across the tile
        // clock in quarter fast cycles, every phase adjust value
        fast_period = 2.0 * tile0_fast_half;
        for (k = 0; k < 8; k = k + 1) begin
            tile0_phase_adjust = k;
            wait_timing_cycles(4);
            for (i = 0; i < 32; i = i + 1) begin
                @(posedge tile0_clk);
                #(i * fast_period / 4.0 + 0.011);
                pps_rise_time = $realtime;
                pps_async = 1'b1;
                #25;
                pps_async = 1'b0;
                #40;
                // Strobe rises one tile cycle after the edge that sampled
                // the toggle
                offset = (tile0_strobe_time - 8.0 * fast_period) - pps_rise_time;
                residue = offset - (4 + k + 8 - tile0_edge_phase) * fast_period;
                formula_checks = formula_checks + 1;
                if (!((residue > 0.0) && (residue <= fast_period + 0.001))) begin
                    $error("strobe formula: adjust %0d phase %0d offset %f residue %f",
                           k, tile0_edge_phase, offset, residue);
                    error_count = error_count + 1;
                end
            end
        end
        tile0_phase_adjust = 3'd0;
        $display("PASS: strobe timing formula (%0d edges)", formula_checks);

        // Controlled mode alone holds no reset; one arm, one start
        bypass = 1'b0;
        wait_timing_cycles(12);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "controlled idle asserted reset before arm");
        #(GO_GUARD_CYCLES * 10 + 50);
        run_capture(2.3, 27);

        // STARTED is sticky; a later PPS releases nothing more
        n = tile0_releases;
        emit_pps(4.7, 26);
        wait_timing_cycles(8);
        fail_if(!both_started, "STARTED was not sticky");
        fail_if(tile0_releases != n, "a later PPS released again");
        issue_disarm();
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "disarm did not leave stream resets released");

        // PPS already high at arm: only a later rising edge starts
        @(negedge timing_clk);
        pps_async = 1'b1;
        #(GO_GUARD_CYCLES * 10 + 50);
        issue_arm();
        wait_for_go();
        wait_timing_cycles(20);
        fail_if(tile0_started || tile2_started,
                "arming while PPS high reused an old edge");
        pps_async = 1'b0;
        #40;
        emit_pps(3.1, 26);
        wait_for_both_started();
        issue_disarm();
        $display("PASS: arm, go and start");

        // Go guard: an arm right after an edge waits GO_GUARD_CYCLES
        emit_pps(1.7, 25);
        issue_arm();
        wait_timing_cycles(6);
        fail_if(dut.tile0_controller.go || dut.tile2_controller.go,
                "go sent inside the guard time after an edge");
        wait_for_go();
        emit_pps(2.9, 25);
        wait_for_both_started();
        issue_disarm();

        // Go late: an arm after GO_LATE_CYCLES (PPS still present) waits for
        // the next edge, which does not start; the edge after it does
        emit_pps(1.1, 25);
        wait_timing_cycles(GO_LATE_CYCLES + 20);
        issue_arm();
        wait_timing_cycles(40);
        fail_if(dut.tile0_controller.go || dut.tile2_controller.go,
                "go sent late in the second");
        emit_pps(2.2, 25);
        wait_timing_cycles(6);
        fail_if(tile0_started || tile2_started,
                "the edge after a late arm started a tile");
        wait_for_go();
        emit_pps(3.3, 25);
        wait_for_both_started();
        issue_disarm();

        // PPS absent: go is allowed, and the start waits for an edge
        wait_timing_cycles(PPS_ABSENT_CYCLES + 10);
        issue_arm();
        wait_for_go();
        wait_timing_cycles(60);
        fail_if(tile0_started || tile2_started || tile0_controlled_resetn ||
                tile2_controlled_resetn, "missing PPS released a tile");
        emit_pps(5.5, 25);
        wait_for_both_started();
        issue_disarm();
        $display("PASS: go window");

        // Base reset while started clears only that tile
        #(GO_GUARD_CYCLES * 10 + 50);
        run_capture(6.1, 27);
        @(negedge tile0_clk);
        tile0_base_resetn = 1'b0;
        #1;
        fail_if(tile0_controlled_resetn,
                "tile0 base reset did not assert controlled reset");
        repeat (4) @(posedge tile0_fast_clk);
        tile0_base_resetn = 1'b1;
        repeat (8) @(posedge tile0_clk);
        fail_if(tile0_armed || tile0_started,
                "tile0 base reset did not clear local state");
        fail_if(!tile2_started, "tile0 base reset cleared tile2 STARTED");
        issue_disarm();

        // A tile held in base reset cannot take the arm: no go and no start
        // until it leaves reset and takes the pending arm; then both start
        // together on a later edge
        tile2_base_resetn = 1'b0;
        wait_timing_cycles(5);
        #(GO_GUARD_CYCLES * 10 + 50);
        issue_arm();
        wait_timing_cycles(60);
        fail_if(dut.tile0_controller.go, "go sent with tile2 not armed");
        emit_pps(1.9, 25);
        wait_timing_cycles(10);
        fail_if(tile0_started || tile2_started, "partial arm started a tile");
        tile2_base_resetn = 1'b1;
        wait_for_go();
        emit_pps(2.6, 25);
        wait_for_both_started();
        fail_if(late_arm_error, "late_arm_error is set");
        issue_disarm();
        $display("PASS: base reset and partial arm");

        // Unlocked fast clock: no strobes; relock gives no false strobe and
        // detection resumes after the qualifying low time
        count_before = tile0_strobes;
        tile0_fast_locked = 1'b0;
        wait_timing_cycles(4);
        emit_pps(2.0, 25);
        wait_timing_cycles(4);
        fail_if(tile0_strobes != count_before, "strobe while unlocked");
        tile0_fast_locked = 1'b1;
        wait_timing_cycles(10);
        fail_if(tile0_strobes != count_before, "false strobe on relock");
        emit_pps(3.0, 25);
        wait_timing_cycles(4);
        fail_if(tile0_strobes != count_before + 1, "no strobe after relock");
        $display("PASS: fast clock lock");

        // Randomized tile clock periods (unrelated tiles), PPS phase/width
        for (i = 0; i < 24; i = i + 1) begin
            tile0_fast_half = (16 + $urandom_range(0, 40)) / 32.0;
            tile2_fast_half = (16 + $urandom_range(0, 48)) / 32.0;
            tile0_phase_adjust = $urandom_range(0, 7);
            tile2_phase_adjust = $urandom_range(0, 7);
            #(GO_GUARD_CYCLES * 10 + 50);
            run_capture($urandom_range(0, 97) / 10.0, 21 + $urandom_range(0, 40));
            issue_disarm();
        end
        $display("PASS: randomized clocks and phases");

        // Bypass after an arm releases both and asserts nothing
        issue_arm();
        wait_for_go();
        bypass = 1'b1;
        wait_timing_cycles(15);
        fail_if(!tile0_controlled_resetn || !tile2_controlled_resetn,
                "bypass failed to release an armed reset");
        fail_if(tile0_armed || tile2_armed,
                "bypass failed to clear local armed states");

        fail_if(invalid_command_error, "invalid-command error set");
        fail_if(generation_mismatch_error, "generation mismatch set");
        fail_if(late_arm_error, "late_arm_error set");

        if (error_count == 0) begin
            $display("PPS_SYNC_CTRL_CORE_PASS");
            $finish;
        end else begin
            $fatal(1, "PPS sync controller core test failed with %0d errors",
                   error_count);
        end
    end

    // Global simulation timeout
    initial begin
        #5000000;
        $fatal(1, "PPS sync controller core simulation timeout");
    end

endmodule

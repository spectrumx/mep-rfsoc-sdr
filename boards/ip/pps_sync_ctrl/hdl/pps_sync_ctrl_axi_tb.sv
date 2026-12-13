///////////////////////////////////////////////////////////////////////////////
// pps_sync_ctrl_axi_tb.sv
//
//  Self-checking testbench for pps_sync_ctrl_axi (AXI4-Lite wrapper + core)
//  Drives the controller only through the AXI4-Lite slave, with an
//  asynchronous PPS and unrelated AXI, timing, and tile clocks. Checks the
//  register map and reset defaults, WSTRB merge, AW/W ordering, B/R
//  backpressure, invalid commands and RW1C error clearing, repeated arm,
//  arm/PPS start, missing PPS, a tile that takes the arm late, the
//  per-tile PPS registers (edge count, phase, lock) and PHASE_ADJUST,
//  AXI-only reset recovery, and randomized clock ratios. Each tile clock is
//  divided from a fast clock at 8x, as the MMCM makes it on the board.
//  Prints PPS_SYNC_CTRL_AXI_PASS on success.
//  Run by sim_pps_sync_ctrl_axi.bash.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module pps_sync_ctrl_axi_tb;

    // AXI bus widths and register offsets (see the README register map)
    localparam integer AXI_DATA_WIDTH = 32;
    localparam integer AXI_ADDR_WIDTH = 7;
    localparam [6:0] REG_ID_VERSION = 7'h00;
    localparam [6:0] REG_CONTROL = 7'h04;
    localparam [6:0] REG_COMMAND = 7'h08;
    localparam [6:0] REG_STATUS = 7'h0c;
    localparam [6:0] REG_TILE0_STATUS = 7'h10;
    localparam [6:0] REG_TILE2_STATUS = 7'h14;
    localparam [6:0] REG_ARM_GENERATION = 7'h18;
    localparam [6:0] REG_PPS_SEQUENCE = 7'h1c;
    localparam [6:0] REG_ERROR_STATUS = 7'h20;
    localparam [6:0] REG_PHASE_ADJUST = 7'h24;
    localparam [6:0] REG_TILE0_PPS = 7'h28;
    localparam [6:0] REG_TILE0_EDGE_COUNT = 7'h2c;
    localparam [6:0] REG_TILE2_PPS = 7'h30;
    localparam [6:0] REG_TILE2_EDGE_COUNT = 7'h34;
    localparam [6:0] REG_INVALID = 7'h38;
    localparam [31:0] ID_VERSION = 32'h5053_0003;

    // Clocks: AXI 156.25 MHz, timing 100 MHz; tile half periods (ns) are
    // changed by the test to vary clock ratios
    reg axi_clk = 1'b0;
    reg timing_clk = 1'b0;
    reg tile0_clk = 1'b0;
    reg tile2_clk = 1'b0;
    reg tile0_fast_clk = 1'b0;
    reg tile2_fast_clk = 1'b0;
    integer tile0_half_period = 3;
    integer tile2_half_period = 7;
    integer tile0_div = 0;
    integer tile2_div = 0;
    wire tile0_pps;
    wire tile2_pps;
    wire pps_led;

    // Resets and asynchronous PPS input
    reg axi_resetn = 1'b0;
    reg timing_resetn = 1'b0;
    reg tile0_base_resetn = 1'b0;
    reg tile2_base_resetn = 1'b0;
    reg pps_async = 1'b0;

    // AXI4-Lite signals (testbench is master, DUT is slave)
    reg [6:0] axi_awaddr = 7'h00;
    reg [2:0] axi_awprot = 3'h0;
    reg axi_awvalid = 1'b0;
    wire axi_awready;
    reg [31:0] axi_wdata = 32'h0;
    reg [3:0] axi_wstrb = 4'h0;
    reg axi_wvalid = 1'b0;
    wire axi_wready;
    wire [1:0] axi_bresp;
    wire axi_bvalid;
    reg axi_bready = 1'b0;
    reg [6:0] axi_araddr = 7'h00;
    reg [2:0] axi_arprot = 3'h0;
    reg axi_arvalid = 1'b0;
    wire axi_arready;
    wire [31:0] axi_rdata;
    wire [1:0] axi_rresp;
    wire axi_rvalid;
    reg axi_rready = 1'b0;

    // Controlled RFDC resets from the DUT
    wire tile0_controlled_resetn;
    wire tile2_controlled_resetn;

    // Failure count, AXI handshake counters, and tile-0 release latency
    integer failures = 0;
    integer aw_accept_count = 0;
    integer w_accept_count = 0;
    integer b_response_count = 0;
    integer ar_accept_count = 0;
    integer r_response_count = 0;
    integer tile0_cycle_count = 0;
    integer latency_start_cycle = 0;
    integer latency_samples = 0;
    integer latency_min = 1000000;
    integer latency_max = 0;
    integer latency_value;
    integer release_count = 0;
    // Loop, expected-value, and PPS stimulus variables
    integer i;
    integer expected_bypass;
    integer phase;
    integer random_phase;
    integer random_width;
    // Latency tracking enable, last tile clock edge times, and B/R values
    // held while stalled, for the backpressure monitor
    reg track_release = 1'b0;
    time last_tile0_edge = 0;
    time last_tile2_edge = 0;
    reg previous_b_stall = 1'b0;
    reg previous_r_stall = 1'b0;
    reg [1:0] held_bresp = 2'b00;
    reg [31:0] held_rdata = 32'h0;
    reg [1:0] held_rresp = 2'b00;

    // Device under test: AXI wrapper with the controller core inside
    pps_sync_ctrl_axi #(
        .GO_GUARD_CYCLES(20),
        .GO_LATE_CYCLES(100000),
        .PPS_ABSENT_CYCLES(100001),
        .QUAL_CYCLES(6)
    ) dut (
        .s00_axi_aclk(axi_clk),
        .s00_axi_aresetn(axi_resetn),
        .s00_axi_awaddr(axi_awaddr),
        .s00_axi_awprot(axi_awprot),
        .s00_axi_awvalid(axi_awvalid),
        .s00_axi_awready(axi_awready),
        .s00_axi_wdata(axi_wdata),
        .s00_axi_wstrb(axi_wstrb),
        .s00_axi_wvalid(axi_wvalid),
        .s00_axi_wready(axi_wready),
        .s00_axi_bresp(axi_bresp),
        .s00_axi_bvalid(axi_bvalid),
        .s00_axi_bready(axi_bready),
        .s00_axi_araddr(axi_araddr),
        .s00_axi_arprot(axi_arprot),
        .s00_axi_arvalid(axi_arvalid),
        .s00_axi_arready(axi_arready),
        .s00_axi_rdata(axi_rdata),
        .s00_axi_rresp(axi_rresp),
        .s00_axi_rvalid(axi_rvalid),
        .s00_axi_rready(axi_rready),
        .timing_clk(timing_clk),
        .timing_resetn(timing_resetn),
        .pps_async(pps_async),
        .pps_led(pps_led),
        .tile0_clk(tile0_clk),
        .tile0_base_resetn(tile0_base_resetn),
        .tile0_controlled_resetn(tile0_controlled_resetn),
        .tile0_pps(tile0_pps),
        .tile0_fast_clk(tile0_fast_clk),
        .tile0_fast_locked(1'b1),
        .tile0_fast_reset(),
        .tile2_clk(tile2_clk),
        .tile2_base_resetn(tile2_base_resetn),
        .tile2_controlled_resetn(tile2_controlled_resetn),
        .tile2_pps(tile2_pps),
        .tile2_fast_clk(tile2_fast_clk),
        .tile2_fast_locked(1'b1),
        .tile2_fast_reset()
    );

    // Clock generators
    always #3.2 axi_clk = ~axi_clk;
    always #5 timing_clk = ~timing_clk;
    // Fast clocks at 8x each tile clock; the tile clocks divide them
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

    // Log a failure message and count it
    task automatic fail_test;
        input [8*160-1:0] message;
        begin
            failures = failures + 1;
            $error("%0s", message);
        end
    endtask

    // Compare actual to expected (4-state) and log a mismatch
    task automatic check_equal;
        input [31:0] actual;
        input [31:0] expected;
        input [8*120-1:0] message;
        begin
            if (actual !== expected) begin
                failures = failures + 1;
                $error("%0s: expected 0x%08x got 0x%08x",
                       message, expected, actual);
            end
        end
    endtask

    // AXI monitor: counts accepted AW/W/B/AR/R handshakes and checks that
    // BVALID/BRESP and RVALID/RDATA/RRESP hold steady while stalled
    always @(posedge axi_clk) begin
        if (axi_resetn) begin
            if (axi_awvalid && axi_awready)
                aw_accept_count = aw_accept_count + 1;
            if (axi_wvalid && axi_wready)
                w_accept_count = w_accept_count + 1;
            if (axi_bvalid && axi_bready)
                b_response_count = b_response_count + 1;
            if (axi_arvalid && axi_arready)
                ar_accept_count = ar_accept_count + 1;
            if (axi_rvalid && axi_rready)
                r_response_count = r_response_count + 1;

            if (previous_b_stall) begin
                if (!axi_bvalid || (axi_bresp !== held_bresp))
                    fail_test("BVALID/BRESP changed while BREADY was low");
            end
            if (previous_r_stall) begin
                if (!axi_rvalid || (axi_rdata !== held_rdata) ||
                    (axi_rresp !== held_rresp))
                    fail_test("RVALID/RDATA/RRESP changed while RREADY was low");
            end

            previous_b_stall = axi_bvalid && !axi_bready;
            previous_r_stall = axi_rvalid && !axi_rready;
            if (axi_bvalid && !axi_bready)
                held_bresp = axi_bresp;
            if (axi_rvalid && !axi_rready) begin
                held_rdata = axi_rdata;
                held_rresp = axi_rresp;
            end
        end else begin
            previous_b_stall = 1'b0;
            previous_r_stall = 1'b0;
        end
    end

    // Tile clock monitors: count tile-0 cycles, record edge times, and flag
    // an unknown controlled reset
    always @(posedge tile0_clk) begin
        tile0_cycle_count = tile0_cycle_count + 1;
        last_tile0_edge = $time;
        if (tile0_base_resetn &&
            ((tile0_controlled_resetn !== 1'b0) &&
             (tile0_controlled_resetn !== 1'b1)))
            fail_test("tile0 controlled reset became unknown");
    end

    always @(posedge tile2_clk) begin
        last_tile2_edge = $time;
        if (tile2_base_resetn &&
            ((tile2_controlled_resetn !== 1'b0) &&
             (tile2_controlled_resetn !== 1'b1)))
            fail_test("tile2 controlled reset became unknown");
    end

    // A controller release while armed must land on a tile clock edge, and
    // tile 0 records PPS-to-release latency. Bypass and base-reset releases
    // are exempt
    always @(posedge tile0_controlled_resetn) begin
        if (tile0_base_resetn && !dut.bypass_axi && dut.tile0_armed) begin
            if ($time != last_tile0_edge)
                fail_test("tile0 controlled reset deasserted asynchronously");
            if (track_release) begin
                release_count = release_count + 1;
                latency_value = tile0_cycle_count - latency_start_cycle;
                if (latency_value < latency_min)
                    latency_min = latency_value;
                if (latency_value > latency_max)
                    latency_max = latency_value;
                latency_samples = latency_samples + 1;
            end
        end
    end

    always @(posedge tile2_controlled_resetn) begin
        if (tile2_base_resetn && !dut.bypass_axi && dut.tile2_armed &&
            ($time != last_tile2_edge))
            fail_test("tile2 controlled reset deasserted asynchronously");
    end

    // Wait a number of AXI or timing clock rising edges
    task automatic wait_axi_cycles;
        input integer count;
        integer n;
        begin
            for (n = 0; n < count; n = n + 1)
                @(posedge axi_clk);
        end
    endtask

    task automatic wait_timing_cycles;
        input integer count;
        integer n;
        begin
            for (n = 0; n < count; n = n + 1)
                @(posedge timing_clk);
        end
    endtask

    // Wait for BVALID, check BRESP is OKAY, then accept it with a one-cycle
    // BREADY pulse
    task automatic accept_b_response;
        integer timeout;
        begin
            timeout = 0;
            while (!axi_bvalid && (timeout < 3000)) begin
                @(posedge axi_clk);
                timeout = timeout + 1;
            end
            if (!axi_bvalid)
                $fatal(1, "timeout waiting for AXI BVALID");
            if (axi_bresp != 2'b00)
                fail_test("AXI write returned non-OKAY response");
            @(negedge axi_clk);
            axi_bready = 1'b1;
            @(posedge axi_clk);
            @(negedge axi_clk);
            axi_bready = 1'b0;
        end
    endtask

    // Write with AWVALID and WVALID raised together; drop each on handshake
    task automatic axi_write_same_cycle;
        input [6:0] address;
        input [31:0] data;
        input [3:0] strobe;
        integer aw_done;
        integer w_done;
        begin
            aw_done = 0;
            w_done = 0;
            @(negedge axi_clk);
            axi_awaddr = address;
            axi_awvalid = 1'b1;
            axi_wdata = data;
            axi_wstrb = strobe;
            axi_wvalid = 1'b1;
            while (!aw_done || !w_done) begin
                @(posedge axi_clk);
                if (axi_awvalid && axi_awready)
                    aw_done = 1;
                if (axi_wvalid && axi_wready)
                    w_done = 1;
                @(negedge axi_clk);
                if (aw_done)
                    axi_awvalid = 1'b0;
                if (w_done)
                    axi_wvalid = 1'b0;
            end
            accept_b_response();
        end
    endtask

    // Write with the address handshake three cycles before the data
    task automatic axi_write_aw_before_w;
        input [6:0] address;
        input [31:0] data;
        input [3:0] strobe;
        begin
            @(negedge axi_clk);
            axi_awaddr = address;
            axi_awvalid = 1'b1;
            do @(posedge axi_clk); while (!axi_awready);
            @(negedge axi_clk);
            axi_awvalid = 1'b0;
            wait_axi_cycles(3);
            @(negedge axi_clk);
            axi_wdata = data;
            axi_wstrb = strobe;
            axi_wvalid = 1'b1;
            do @(posedge axi_clk); while (!axi_wready);
            @(negedge axi_clk);
            axi_wvalid = 1'b0;
            accept_b_response();
        end
    endtask

    // Write with the data handshake three cycles before the address
    task automatic axi_write_w_before_aw;
        input [6:0] address;
        input [31:0] data;
        input [3:0] strobe;
        begin
            @(negedge axi_clk);
            axi_wdata = data;
            axi_wstrb = strobe;
            axi_wvalid = 1'b1;
            do @(posedge axi_clk); while (!axi_wready);
            @(negedge axi_clk);
            axi_wvalid = 1'b0;
            wait_axi_cycles(3);
            @(negedge axi_clk);
            axi_awaddr = address;
            axi_awvalid = 1'b1;
            do @(posedge axi_clk); while (!axi_awready);
            @(negedge axi_clk);
            axi_awvalid = 1'b0;
            accept_b_response();
        end
    endtask

    // Write, then hold BREADY low for stall_cycles; BVALID must stay high
    // and AWREADY/WREADY low until the response is accepted
    task automatic axi_write_hold_bready;
        input [6:0] address;
        input [31:0] data;
        input [3:0] strobe;
        input integer stall_cycles;
        integer aw_done;
        integer w_done;
        integer timeout;
        integer n;
        begin
            aw_done = 0;
            w_done = 0;
            @(negedge axi_clk);
            axi_awaddr = address;
            axi_awvalid = 1'b1;
            axi_wdata = data;
            axi_wstrb = strobe;
            axi_wvalid = 1'b1;
            while (!aw_done || !w_done) begin
                @(posedge axi_clk);
                if (axi_awvalid && axi_awready)
                    aw_done = 1;
                if (axi_wvalid && axi_wready)
                    w_done = 1;
                @(negedge axi_clk);
                if (aw_done)
                    axi_awvalid = 1'b0;
                if (w_done)
                    axi_wvalid = 1'b0;
            end
            timeout = 0;
            while (!axi_bvalid && (timeout < 1000)) begin
                @(posedge axi_clk);
                timeout = timeout + 1;
            end
            if (!axi_bvalid)
                $fatal(1, "timeout waiting for stalled BVALID");
            for (n = 0; n < stall_cycles; n = n + 1) begin
                @(posedge axi_clk);
                if (!axi_bvalid || axi_awready || axi_wready)
                    fail_test("write response did not remain backpressured");
            end
            @(negedge axi_clk);
            axi_bready = 1'b1;
            @(posedge axi_clk);
            @(negedge axi_clk);
            axi_bready = 1'b0;
        end
    endtask

    // Read one register, check RRESP is OKAY, and accept with a one-cycle
    // RREADY pulse
    task automatic axi_read;
        input [6:0] address;
        output [31:0] data;
        integer timeout;
        begin
            @(negedge axi_clk);
            axi_araddr = address;
            axi_arvalid = 1'b1;
            do @(posedge axi_clk); while (!axi_arready);
            @(negedge axi_clk);
            axi_arvalid = 1'b0;
            timeout = 0;
            while (!axi_rvalid && (timeout < 1000)) begin
                @(posedge axi_clk);
                timeout = timeout + 1;
            end
            if (!axi_rvalid)
                $fatal(1, "timeout waiting for AXI RVALID");
            data = axi_rdata;
            if (axi_rresp != 2'b00)
                fail_test("AXI read returned non-OKAY response");
            @(negedge axi_clk);
            axi_rready = 1'b1;
            @(posedge axi_clk);
            @(negedge axi_clk);
            axi_rready = 1'b0;
        end
    endtask

    // Read with RREADY held low for stall_cycles; RVALID and RDATA must hold
    // and ARREADY stay low
    task automatic axi_read_stall;
        input [6:0] address;
        input integer stall_cycles;
        output [31:0] data;
        integer n;
        begin
            @(negedge axi_clk);
            axi_araddr = address;
            axi_arvalid = 1'b1;
            do @(posedge axi_clk); while (!axi_arready);
            @(negedge axi_clk);
            axi_arvalid = 1'b0;
            while (!axi_rvalid)
                @(posedge axi_clk);
            data = axi_rdata;
            for (n = 0; n < stall_cycles; n = n + 1) begin
                @(posedge axi_clk);
                if (!axi_rvalid || axi_arready || (axi_rdata !== data))
                    fail_test("read response did not remain backpressured");
            end
            @(negedge axi_clk);
            axi_rready = 1'b1;
            @(posedge axi_clk);
            @(negedge axi_clk);
            axi_rready = 1'b0;
        end
    endtask

    // Read a register and compare it to an exact value
    task automatic expect_register;
        input [6:0] address;
        input [31:0] expected;
        input [8*120-1:0] message;
        reg [31:0] data;
        begin
            axi_read(address, data);
            check_equal(data, expected, message);
        end
    endtask

    // Read a register up to 1000 times until (data & mask) == expected
    task automatic poll_register;
        input [6:0] address;
        input [31:0] mask;
        input [31:0] expected;
        input [8*120-1:0] message;
        integer timeout;
        reg [31:0] data;
        begin
            timeout = 0;
            data = 32'h0;
            while (timeout < 1000) begin
                axi_read(address, data);
                if ((data & mask) == expected)
                    timeout = 1000;
                else
                    timeout = timeout + 1;
            end
            if ((data & mask) != expected) begin
                failures = failures + 1;
                $error("%0s: mask 0x%08x expected 0x%08x got 0x%08x",
                       message, mask, expected, data);
            end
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
            #(60);                  // low time that qualifies the next edge
        end
    endtask

    // Wait until both tiles have taken the go event for the current arm
    task automatic wait_for_go;
        integer timeout;
        begin
            timeout = 0;
            while (!(dut.core.tile0_controller.go &&
                     dut.core.tile2_controller.go) && (timeout < 2000)) begin
                @(posedge timing_clk);
                timeout = timeout + 1;
            end
            if (!(dut.core.tile0_controller.go && dut.core.tile2_controller.go))
                fail_test("go event did not reach both tiles");
        end
    endtask

    // Write ARM (COMMAND bit 0), wait for STATUS both-armed, and check both
    // controlled resets are asserted
    task automatic axi_arm;
        begin
            axi_write_same_cycle(REG_COMMAND, 32'h1, 4'hf);
            poll_register(REG_STATUS, 32'h1, 32'h1,
                          "BOTH_ARMED did not assert");
            if (tile0_controlled_resetn || tile2_controlled_resetn)
                fail_test("armed controller did not assert both resets");
        end
    endtask

    // Write DISARM (COMMAND bit 1), wait for STATUS armed/pending/started
    // to clear, and check both controlled resets are released
    task automatic axi_disarm;
        begin
            axi_write_same_cycle(REG_COMMAND, 32'h2, 4'hf);
            poll_register(REG_STATUS, 32'h7, 32'h0,
                          "disarm did not clear armed/pending/started");
            if (!tile0_controlled_resetn || !tile2_controlled_resetn)
                fail_test("disarm did not release both resets");
        end
    endtask

    // Arm, send one PPS, wait for STATUS both-started, and check tile 0
    // released its reset exactly once
    task automatic axi_capture;
        input integer phase_delay;
        input integer high_width;
        integer releases_before;
        begin
            axi_arm();
            wait_for_go();
            releases_before = release_count;
            track_release = 1'b1;
            emit_pps(phase_delay, high_width);
            poll_register(REG_STATUS, 32'h4, 32'h4,
                          "BOTH_STARTED did not assert");
            track_release = 1'b0;
            if (release_count != (releases_before + 1))
                fail_test("one AXI arm did not cause exactly one release");
        end
    endtask

    // Register read-back values
    reg [31:0] read_data;
    reg [31:0] tile0_status;
    reg [31:0] tile2_status;
    reg [31:0] generation_before;
    reg [31:0] generation_after;

    // Main test sequence
    initial begin
        // Hold all logical resets until after glbl.GSR.
        #180;
        tile0_base_resetn = 1'b1;
        tile2_base_resetn = 1'b1;
        timing_resetn = 1'b1;
        axi_resetn = 1'b1;
        wait_axi_cycles(30);

        // Complete register map and bypass-safe reset defaults.
        expect_register(REG_ID_VERSION, ID_VERSION, "ID_VERSION");
        expect_register(REG_CONTROL, 32'h0000_0001, "CONTROL reset default");
        expect_register(REG_COMMAND, 32'h0000_0000, "COMMAND read value");
        expect_register(REG_STATUS, 32'h0000_0000, "STATUS reset default");
        expect_register(REG_TILE0_STATUS, 32'h0000_0000,
                        "TILE0_STATUS reset default");
        expect_register(REG_TILE2_STATUS, 32'h0000_0000,
                        "TILE2_STATUS reset default");
        expect_register(REG_ARM_GENERATION, 32'h0000_0000,
                        "ARM_GENERATION reset default");
        expect_register(REG_PPS_SEQUENCE, 32'h0000_0000,
                        "PPS_SEQUENCE reset default");
        expect_register(REG_ERROR_STATUS, 32'h0000_0000,
                        "ERROR_STATUS reset default");
        expect_register(REG_PHASE_ADJUST, 32'h0000_0000,
                        "PHASE_ADJUST reset default");
        expect_register(REG_TILE0_EDGE_COUNT, 32'h0000_0000,
                        "TILE0_EDGE_COUNT reset default");
        expect_register(REG_INVALID, 32'h0000_0000, "invalid address read");
        if (!tile0_controlled_resetn || !tile2_controlled_resetn)
            fail_test("AXI reset default held an RFDC reset");

        // All WSTRB combinations: only byte lane zero can update BYPASS.
        expected_bypass = 1;
        for (i = 0; i < 16; i = i + 1) begin
            axi_write_same_cycle(REG_CONTROL, (i[0] ? 32'h0 : 32'h1), i[3:0]);
            if (i[0])
                expected_bypass = i[0] ? 0 : 1;
            expect_register(REG_CONTROL, expected_bypass,
                            "CONTROL WSTRB merge");
        end
        // Restore bypass
        axi_write_same_cycle(REG_CONTROL, 32'h1, 4'hf);
        $display("PASS: register bank/default/WSTRB checks");

        // Protocol orderings and response backpressure.
        axi_write_aw_before_w(REG_CONTROL, 32'h0, 4'h1);
        expect_register(REG_CONTROL, 32'h0, "AW-before-W write");
        axi_write_w_before_aw(REG_CONTROL, 32'h1, 4'h1);
        expect_register(REG_CONTROL, 32'h1, "W-before-AW write");
        axi_write_same_cycle(REG_CONTROL, 32'h0, 4'h1);
        expect_register(REG_CONTROL, 32'h0, "simultaneous AW/W write");
        axi_write_hold_bready(REG_CONTROL, 32'h1, 4'h1, 5);
        expect_register(REG_CONTROL, 32'h1, "BREADY stalled write");
        axi_read_stall(REG_ID_VERSION, 5, read_data);
        check_equal(read_data, ID_VERSION, "RREADY stalled read");
        axi_read_stall(7'h7c, 4, read_data);
        check_equal(read_data, 32'h0, "stalled invalid-address read");
        axi_write_same_cycle(REG_ID_VERSION, 32'hdead_beef, 4'hf);
        expect_register(REG_ID_VERSION, ID_VERSION,
                        "write to read-only register");
        axi_write_same_cycle(REG_INVALID, 32'hffff_ffff, 4'hf);
        expect_register(REG_INVALID, 32'h0, "write to invalid address");
        axi_write_same_cycle(REG_PHASE_ADJUST, 32'hffff_ffff, 4'hf);
        expect_register(REG_PHASE_ADJUST, 32'h0000_0707,
                        "PHASE_ADJUST keeps bits [2:0] and [10:8]");
        axi_write_same_cycle(REG_PHASE_ADJUST, 32'h0000_0503, 4'hf);
        expect_register(REG_PHASE_ADJUST, 32'h0000_0503, "PHASE_ADJUST write");
        $display("PASS: AXI ordering/backpressure/map checks");

        // Enter controlled mode. Mode alone must not hold reset.
        axi_write_same_cycle(REG_CONTROL, 32'h0, 4'h1);
        poll_register(REG_STATUS, 32'h10, 32'h10,
                      "controlled mode did not reach timing domain");
        if (!tile0_controlled_resetn || !tile2_controlled_resetn)
            fail_test("controlled idle asserted reset before arm");

        // Invalid command sets sticky INVALID_CMD; selective RW1C clears it.
        axi_write_same_cycle(REG_COMMAND, 32'h0000_0008, 4'hf);
        poll_register(REG_ERROR_STATUS, 32'h4, 32'h4,
                      "invalid command error did not set");
        poll_register(REG_STATUS, 32'h8, 32'h8,
                      "error summary did not set");
        axi_write_same_cycle(REG_ERROR_STATUS, 32'h4, 4'h1);
        poll_register(REG_ERROR_STATUS, 32'h4, 32'h0,
                      "invalid command RW1C did not clear");

        // Repeated ARM commands are serialized and each advances generation.
        axi_read(REG_ARM_GENERATION, generation_before);
        axi_write_same_cycle(REG_COMMAND, 32'h1, 4'hf);
        axi_write_same_cycle(REG_COMMAND, 32'h1, 4'hf);
        poll_register(REG_STATUS, 32'h1, 32'h1,
                      "repeated ARM did not reach BOTH_ARMED");
        axi_read(REG_ARM_GENERATION, generation_after);
        if (generation_after[7:0] != (generation_before[7:0] + 2))
            fail_test("repeated ARM command was lost or duplicated");
        axi_disarm();
        $display("PASS: command/status CDC and repeated-command checks");

        // Basic AXI-driven arm/start and atomic per-tile generation status.
        axi_capture(2, 27);
        axi_read(REG_TILE0_STATUS, tile0_status);
        axi_read(REG_TILE2_STATUS, tile2_status);
        if ((tile0_status[1:0] != 2'b11) ||
            (tile2_status[1:0] != 2'b11) ||
            (tile0_status[15:8] != tile2_status[15:8]))
            fail_test("tile status did not report one accepted generation");
        axi_read(REG_PPS_SEQUENCE, read_data);
        if (read_data == 0)
            fail_test("accepted PPS sequence did not advance");

        // STARTED is sticky and a later PPS cannot release again.
        i = release_count;
        track_release = 1'b1;
        emit_pps(4, 25);
        wait_timing_cycles(15);
        track_release = 1'b0;
        poll_register(REG_STATUS, 32'h4, 32'h4,
                      "STARTED was not sticky");
        if (release_count != i)
            fail_test("one arm caused multiple releases");

        // Base reset while started clears one local state only.
        tile0_base_resetn = 1'b0;
        wait_timing_cycles(10);
        tile0_base_resetn = 1'b1;
        poll_register(REG_TILE0_STATUS, 32'h3, 32'h0,
                      "tile0 base reset did not clear tile0 status");
        poll_register(REG_TILE2_STATUS, 32'h2, 32'h2,
                      "tile0 base reset incorrectly cleared tile2 STARTED");
        axi_disarm();

        // PPS high before arm is old and cannot release until a later edge.
        pps_async = 1'b1;
        wait_timing_cycles(12);
        axi_arm();
        wait_for_go();
        wait_timing_cycles(20);
        axi_read(REG_STATUS, read_data);
        if (read_data[2])
            fail_test("arm while PPS high reused an old PPS event");
        pps_async = 1'b0;
        wait_timing_cycles(8);
        track_release = 1'b1;
        emit_pps(3, 25);
        poll_register(REG_STATUS, 32'h4, 32'h4,
                      "new PPS after high-at-arm did not start");
        track_release = 1'b0;
        axi_disarm();

        // Missing PPS leaves STARTED clear and resets held until disarm.
        axi_arm();
        wait_timing_cycles(35);
        axi_read(REG_STATUS, read_data);
        if (read_data[2] || tile0_controlled_resetn ||
            tile2_controlled_resetn)
            fail_test("missing PPS did not preserve armed wait");
        axi_disarm();

        // A tile in base reset cannot take the arm: no start on the next
        // PPS. It takes the pending arm when released, and both then start
        // together on a later edge. LATE_ARM is never set.
        tile2_base_resetn = 1'b0;
        wait_timing_cycles(5);
        axi_write_same_cycle(REG_COMMAND, 32'h1, 4'hf);
        emit_pps(1, 26);
        wait_timing_cycles(15);
        if (dut.core.tile0_started || dut.core.tile2_started)
            fail_test("partial arm caused a tile start");
        tile2_base_resetn = 1'b1;
        wait_for_go();
        emit_pps(2, 25);
        poll_register(REG_STATUS, 32'h4, 32'h4,
                      "arm taken after base reset did not start");
        axi_read(REG_ERROR_STATUS, read_data);
        if (read_data[0])
            fail_test("LATE_ARM was set");
        axi_disarm();

        // Per-tile PPS registers: one count per PPS, edge seen, locked
        axi_read(REG_TILE0_EDGE_COUNT, generation_before);
        axi_read(REG_TILE2_EDGE_COUNT, generation_after);
        emit_pps(3, 27);
        emit_pps(4, 27);
        wait_axi_cycles(60);
        axi_read(REG_TILE0_EDGE_COUNT, read_data);
        check_equal(read_data, generation_before + 2, "TILE0_EDGE_COUNT +2");
        axi_read(REG_TILE2_EDGE_COUNT, read_data);
        check_equal(read_data, generation_after + 2, "TILE2_EDGE_COUNT +2");
        axi_read(REG_TILE0_PPS, read_data);
        if (read_data[5:4] != 2'b11)
            fail_test("TILE0_PPS did not report edge seen and locked");
        axi_read(REG_TILE2_PPS, read_data);
        if (read_data[5:4] != 2'b11)
            fail_test("TILE2_PPS did not report edge seen and locked");
        if (read_data[3] != ((read_data[2:0] == 3'd0) || (read_data[2:0] == 3'd7)))
            fail_test("TILE2_PPS near-boundary flag does not match its phase");
        axi_write_same_cycle(REG_PHASE_ADJUST, 32'h0, 4'hf);

        // Add INVALID_CMD; RW1C of another bit leaves it, its own bit clears.
        axi_write_same_cycle(REG_COMMAND, 32'h3, 4'hf);
        poll_register(REG_ERROR_STATUS, 32'h5, 32'h4,
                      "invalid command error did not set");
        axi_write_same_cycle(REG_ERROR_STATUS, 32'h1, 4'h1);
        poll_register(REG_ERROR_STATUS, 32'h5, 32'h4,
                      "RW1C of another bit cleared INVALID_CMD");
        axi_write_same_cycle(REG_ERROR_STATUS, 32'h4, 4'h1);
        poll_register(REG_ERROR_STATUS, 32'h5, 32'h0,
                      "INVALID_CMD RW1C did not clear");
        // A fresh arm after clearing the errors starts normally
        axi_capture(6, 29);
        axi_disarm();

        // Deterministic phase sweep through AXI commands.
        tile0_half_period = 3;
        tile2_half_period = 7;
        for (phase = 0; phase < 10; phase = phase + 1) begin
            axi_capture(phase, 23 + (phase % 4));
            axi_disarm();
        end

        // Randomized timing/tile ratios, PPS phase, and valid pulse width.
        for (i = 0; i < 20; i = i + 1) begin
            tile0_half_period = 2 + $urandom_range(0, 5);
            tile2_half_period = 3 + $urandom_range(0, 6);
            random_phase = $urandom_range(0, 9);
            random_width = 21 + $urandom_range(0, 59);
            wait_timing_cycles(5);
            axi_capture(random_phase, random_width);
            axi_disarm();
        end

        // AXI reset must restore bypass and release an armed controller.
        axi_arm();
        axi_resetn = 1'b0;
        wait_axi_cycles(8);
        axi_resetn = 1'b1;
        wait_axi_cycles(40);
        expect_register(REG_CONTROL, 32'h1,
                        "AXI reset did not restore bypass");
        poll_register(REG_STATUS, 32'h10, 32'h0,
                      "bypass did not reach timing domain after AXI reset");
        if (!tile0_controlled_resetn || !tile2_controlled_resetn)
            fail_test("AXI reset/bypass did not release RFDC resets");
        poll_register(REG_STATUS, 32'h7, 32'h0,
                      "status did not recover after AXI reset");

        // Re-enter controlled mode after an AXI-only reset. The AXI-side
        // stale-snapshot guard must rebase to the timing domain's retained
        // generation rather than waiting forever for generation one.
        axi_write_same_cycle(REG_CONTROL, 32'h0, 4'h1);
        poll_register(REG_STATUS, 32'h10, 32'h10,
                      "controlled mode did not recover after AXI reset");
        axi_capture(5, 31);
        axi_disarm();

        // Final response-accounting checks after allowing all handshakes idle.
        wait_axi_cycles(20);
        if ((aw_accept_count != w_accept_count) ||
            (aw_accept_count != b_response_count))
            fail_test("AXI write accepted/response counts differ");
        if (ar_accept_count != r_response_count)
            fail_test("AXI read accepted/response counts differ");

        // Report tile-0 PPS-to-release latency range
        $display("LATENCY_TILE0_CYCLES samples=%0d min=%0d max=%0d",
                 latency_samples, latency_min, latency_max);

        // Print the pass marker only when no failures were logged
        if (failures == 0) begin
            $display("PASS: integrated AXI/core robustness regression");
            $display("PPS_SYNC_CTRL_AXI_PASS");
            $finish;
        end else begin
            $fatal(1, "PPS sync controller AXI test failed with %0d errors",
                   failures);
        end
    end

    // Global simulation timeout (3 ms)
    initial begin
        #3000000;
        $fatal(1, "PPS sync controller AXI simulation timeout");
    end

endmodule

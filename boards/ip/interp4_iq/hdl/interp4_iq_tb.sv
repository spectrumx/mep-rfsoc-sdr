///////////////////////////////////////////////////////////////////////////////
// interp4_iq_tb.sv
//
// Self-checking xsim testbench for interp4_iq.
//
// Part 1 replays the vectors written by model/interp4_model.py --vectors
// (+VEC=<dir>): impulses in both lanes, DC, step, tones (passband, edge,
// near Nyquist), generator-like words, worst-case saturation, a full-scale
// square wave, gaps of 1/2/5/30 beats with junk data that must be ignored,
// dropouts, long random runs. Every clock's output (all 16 words, tvalid and
// sat_event) must match the model bit for bit at the model latency, and
// nothing may be X.
//
// Part 2 is directed: sticky saturation status and clear across the clock
// domains, tready pass-through, and a reset in the middle of a stream
// (tvalid returns exactly PIPE clocks after valid input resumes).
//
// Run by sim_interp4_iq.bash against the RTL and by
// sim_interp4_iq_postsynth.bash against the out-of-context synthesis
// netlist. aclk is 32 MHz and ctrl_clk about 96 MHz, asynchronous.
//
// Pass marker: INTERP4_IQ_SIM_PASS
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module interp4_iq_tb;

`include "interp4_iq_coefs.vh"

    // Clocks
    reg aclk = 1'b0;
    reg ctrl_clk = 1'b0;
    always #15.625 aclk = ~aclk;        // 32 MHz tile clock
    always #5.2    ctrl_clk = ~ctrl_clk; // ~96 MHz control clock, asynchronous

    // DUT inputs (sd/sv: input stream, mrdy: output tready, clr: sat_clear)
    reg          aresetn = 1'b0;
    reg  [63:0]  sd = 0;
    reg          sv = 1'b0;
    reg          mrdy = 1'b1;
    reg          clr = 1'b0;

    // DUT outputs
    wire [255:0] md;
    wire         mv, srdy, sat_status, sat_event;

    // Device under test
    interp4_iq dut (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_tdata(sd), .s_axis_tvalid(sv), .s_axis_tready(srdy),
        .m_axis_tdata(md), .m_axis_tvalid(mv), .m_axis_tready(mrdy),
        .ctrl_clk(ctrl_clk), .sat_clear(clr), .sat_status(sat_status), .sat_event(sat_event)
    );

    // ---------------------------------------------------------------- state
    integer errors = 0;
    integer checked = 0;
    integer cyc = 0;            // index of the input line presented at this edge
    bit     replay = 0;
    bit     xcheck = 0;
    bit     saw_sat = 0;

    // Expected output of one model clock: tvalid, 16 words, sat_event
    typedef struct {
        int v;
        logic [255:0] d;
        int s;
    } exp_t;
    exp_t expv[$];

    // Count an error; print only the first 25
    task automatic fail(input string msg);
        errors = errors + 1;
        if (errors <= 25) $display("FAIL: %s", msg);
    endtask

    // ------------------------------------------------------------- monitor
    // At the edge that presents line cyc, the outputs on the wires are the
    // ones registered at the previous edge: model clock cyc - 1.
    always @(posedge aclk) begin
        if (xcheck && $isunknown({mv, md, srdy, sat_event}))
            fail($sformatf("cycle %0d: X on an output", cyc));
        if (replay && cyc >= 1 && cyc - 1 < expv.size()) begin
            exp_t e;
            e = expv[cyc - 1];
            checked = checked + 1;
            if (mv !== (e.v != 0))
                fail($sformatf("clock %0d: tvalid %b, model %0d", cyc - 1, mv, e.v));
            if (md !== e.d)
                fail($sformatf("clock %0d: data\n  got   %h\n  model %h", cyc - 1, md, e.d));
            if (sat_event !== (e.s != 0))
                fail($sformatf("clock %0d: sat_event %b, model %0d", cyc - 1, sat_event, e.s));
            if (e.s) saw_sat = 1;
        end
        cyc = cyc + 1;
    end

    // ---------------------------------------------------------- stimulus
    // Vector directory, file handles and the fields of one line
    string vec;
    integer fin, fexp, r, nin, k;
    reg [3:0] lv;
    reg [15:0] w [0:15];
    reg [31:0] c;
    reg [3:0] ev, es;

    initial begin
        // Load the expected outputs, one line per model clock
        if (!$value$plusargs("VEC=%s", vec)) begin
            $display("FATAL: pass +VEC=<vector dir>");
            $finish;
        end
        fexp = $fopen({vec, "/interp4_exp.hex"}, "r");
        if (fexp == 0) begin $display("FATAL: cannot open %s/interp4_exp.hex", vec); $finish; end
        while (!$feof(fexp)) begin
            exp_t e;
            r = $fscanf(fexp, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                        c, ev, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7],
                        w[8], w[9], w[10], w[11], w[12], w[13], w[14], w[15], es);
            if (r != 19) continue;
            if (c != expv.size()) begin $display("FATAL: expected file out of order at %0d", c); $finish; end
            e.v = ev; e.s = es;
            for (k = 0; k < 8; k = k + 1) begin
                e.d[32*k +: 16]      = w[k];       // I lane k
                e.d[32*k + 16 +: 16] = w[8 + k];   // Q lane k
            end
            expv.push_back(e);
        end
        $fclose(fexp);
        $display("INFO: %0d expected output clocks", expv.size());

        // Reset, then zero input before the X check starts
        repeat (20) @(negedge aclk);
        aresetn = 1'b1;
        repeat (20) @(negedge aclk);       // zero input: the history is zero
        xcheck = 1;

        // ---------------- part 1: vector replay
        // One input line per clock, applied at the falling edge
        fin = $fopen({vec, "/interp4_in.hex"}, "r");
        if (fin == 0) begin $display("FATAL: cannot open %s/interp4_in.hex", vec); $finish; end
        nin = 0;
        while (!$feof(fin)) begin
            r = $fscanf(fin, "%h %h %h %h %h\n", lv, w[0], w[1], w[2], w[3]);
            if (r != 5) continue;
            @(negedge aclk);
            if (nin == 0) begin
                replay = 1;
                cyc = 0;      // the next rising edge presents line 0
            end
            sv = lv[0];
            sd = {w[3], w[1], w[2], w[0]};   // Q1 I1 Q0 I0 (lines hold I0 I1 Q0 Q1)
            nin = nin + 1;
        end
        $fclose(fin);
        // drain: zeros, invalid, until the model's last clock
        repeat (INTERP4_PIPE + 2) begin
            @(negedge aclk);
            sv = 1'b0;
            sd = {$urandom, $urandom};
        end
        replay = 0;
        $display("INFO: replayed %0d input beats, checked %0d output clocks", nin, checked);
        if (checked < expv.size())
            fail($sformatf("only %0d of %0d model clocks checked", checked, expv.size()));

        // ---------------- part 2a: sticky saturation status and clear
        repeat (20) @(negedge ctrl_clk);
        if (!saw_sat) fail("vectors produced no saturated beat");
        if (sat_status !== 1'b1) fail("sat_status not set after saturated beats");
        @(negedge ctrl_clk) clr = 1'b1;
        repeat (20) @(negedge ctrl_clk);
        clr = 1'b0;
        repeat (20) @(negedge ctrl_clk);
        if (sat_status !== 1'b0) fail("sat_status not cleared by sat_clear");

        // ---------------- part 2b: tready pass-through
        @(negedge aclk) mrdy = 1'b0;
        #1 if (srdy !== 1'b0) fail("s_axis_tready does not follow m_axis_tready (0)");
        @(negedge aclk) mrdy = 1'b1;
        #1 if (srdy !== 1'b1) fail("s_axis_tready does not follow m_axis_tready (1)");

        // ---------------- part 2c: reset in the middle of a stream
        begin : reset_test
            int resume, first_valid, n;
            // 40 valid random beats
            repeat (40) begin
                @(negedge aclk); sv = 1'b1; sd = {$urandom, $urandom};
            end
            if (mv !== 1'b1) fail("reset test: output not valid before the reset");
            // Reset for 4 clocks with tvalid low; the output must not be valid
            @(negedge aclk) begin aresetn = 1'b0; sv = 1'b0; end
            repeat (3) begin
                @(negedge aclk);
                if (mv !== 1'b0) fail("reset test: output valid during reset");
            end
            // Release with valid input and find where tvalid returns
            @(negedge aclk) begin aresetn = 1'b1; sv = 1'b1; sd = {$urandom, $urandom}; end
            resume = cyc;                    // edge that registers the first valid beat
            first_valid = -1;
            for (n = 0; n < 30 && first_valid < 0; n = n + 1) begin
                @(negedge aclk); sd = {$urandom, $urandom};
                if (mv === 1'b1) first_valid = cyc - 1;   // registered at the previous edge
            end
            if (first_valid != resume + INTERP4_PIPE)
                fail($sformatf("reset test: tvalid %0d edges after the first valid input, expected %0d",
                               first_valid - resume, INTERP4_PIPE));
            else
                $display("INFO: after reset, tvalid returns %0d edges after valid input", first_valid - resume);
            // Stop the input; the output must decay to zero
            sv = 1'b0;
            repeat (60) @(negedge aclk);
            if (md !== 256'd0) fail("output not back to zero 60 beats after the input stopped");
        end

        // Result
        if (errors == 0) begin
            $display("INFO: %0d output clocks bit-exact", checked);
            $display("INTERP4_IQ_SIM_PASS");
        end else begin
            $display("FAIL: %0d errors", errors);
        end
        $finish;
    end
endmodule

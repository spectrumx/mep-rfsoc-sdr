///////////////////////////////////////////////////////////////////////////////
// decim4_iq_tb.sv
//
// Self-checking xsim testbench for decim4_iq.
//
// Part 1 replays the vectors written by model/decim4_model.py --vectors
// (+VEC=<dir>): impulses in every lane, DC, step, tones, worst-case
// saturation, flush gaps of 1/2/17/18/300 beats, dropouts, bypass, mode
// changes while stopped, long random runs. Every valid output beat must
// match the model bit for bit, at the model cycle plus the latency (PIPE in
// filtered mode, 0 in bypass), with the same saturation flag, and with I and
// Q valid together. Nothing may be X.
//
// Part 2 is directed: sticky saturation status and clear, base reset in the
// middle of a stream (clean restart after exactly FLUSH_BEATS + PIPE),
// mode status read-back, and mode changes while streaming (unsupported:
// outputs must stay free of X).
//
// Run by sim_decim4_iq.bash against the RTL and by
// sim_decim4_iq_postsynth.bash against the out-of-context synthesis
// netlist; both write the vectors and pass their directory as +VEC.
// 32 MHz aclk and an asynchronous ~96 MHz ctrl_clk; I and Q share one
// tvalid and the outputs are always ready. Prints the first 25 failures.
//
// Pass marker: DECIM4_IQ_SIM_PASS
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps

module decim4_iq_tb;

`include "decim4_iq_coefs.vh"

    // Clocks
    reg aclk = 1'b0;
    reg ctrl_clk = 1'b0;
    always #15.625 aclk = ~aclk;        // 32 MHz tile clock
    always #5.2    ctrl_clk = ~ctrl_clk; // ~96 MHz control clock, asynchronous

    // Stimulus: reset, I and Q beats with a shared tvalid, mode, sat_clear
    reg          aresetn = 1'b0;
    reg  [127:0] si = 0, sq = 0;
    reg          sv = 1'b0;
    reg          mode = 1'b1;
    reg          clr  = 1'b0;

    // DUT outputs
    wire [31:0] mi, mq;
    wire mvi, mvq, sri, srq, mode_status, sat_status, sat_event;

    // Device under test, outputs always ready
    decim4_iq dut (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_i_tdata(si), .s_axis_i_tvalid(sv), .s_axis_i_tready(sri),
        .s_axis_q_tdata(sq), .s_axis_q_tvalid(sv), .s_axis_q_tready(srq),
        .m_axis_i_tdata(mi), .m_axis_i_tvalid(mvi), .m_axis_i_tready(1'b1),
        .m_axis_q_tdata(mq), .m_axis_q_tvalid(mvq), .m_axis_q_tready(1'b1),
        .ctrl_clk(ctrl_clk), .mode_filtered(mode), .sat_clear(clr),
        .mode_status(mode_status), .sat_status(sat_status), .sat_event(sat_event)
    );

    // ---------------------------------------------------------------- state
    integer errors = 0;
    integer checked = 0;
    integer cyc = 0;            // index of the input line presented at this edge
    bit     replay = 0;         // part 1 checking on
    bit     xcheck = 0;         // X checks on (after reset)
    bit     saw_sat = 0;

    // Expected output beat (one decim4_exp.hex line): input cycle c,
    // mode m, I and Q lanes, saturation flag s; queued in output order
    typedef struct {
        int unsigned c;
        int m;
        logic [15:0] i0, i1, q0, q1;
        int s;
    } exp_t;
    exp_t expq[$];

    // Count an error; print only the first 25
    task automatic fail(input string msg);
        errors = errors + 1;
        if (errors <= 25) $display("FAIL: %s", msg);
    endtask

    // ------------------------------------------------------------- monitor
    // Sample just before each rising edge (values of the cycle that ends).
    always @(posedge aclk) begin
        // After reset: no X on valids, tready, sat_event, or data while valid
        if (xcheck) begin
            if ($isunknown({mvi, mvq}))
                fail($sformatf("cycle %0d: X on output tvalid", cyc));
            else if ((mvi || mvq) && $isunknown({mi, mq}))
                fail($sformatf("cycle %0d: X on output tdata while valid", cyc));
            if ($isunknown({sri, srq, sat_event}))
                fail($sformatf("cycle %0d: X on tready or sat_event", cyc));
        end
        // Replay: I and Q valid together; each valid beat matches the next
        // expected beat in cycle (input cycle + latency), data and sat_event
        if (replay) begin
            if (mvi !== mvq)
                fail($sformatf("cycle %0d: I valid %b, Q valid %b", cyc, mvi, mvq));
            if (mvi === 1'b1) begin
                if (expq.size() == 0) begin
                    fail($sformatf("cycle %0d: unexpected output beat %h %h", cyc, mi, mq));
                end else begin
                    exp_t e;
                    int lat;
                    e = expq.pop_front();
                    lat = e.m ? DECIM4_PIPE : 0;
                    checked = checked + 1;
                    if (cyc - lat != e.c)
                        fail($sformatf("output at cycle %0d belongs to input %0d, expected input %0d",
                                       cyc, cyc - lat, e.c));
                    if (mi !== {e.i1, e.i0} || mq !== {e.q1, e.q0})
                        fail($sformatf("input %0d (mode %0d): got I %h Q %h, model I %h%h Q %h%h",
                                       e.c, e.m, mi, mq, e.i1, e.i0, e.q1, e.q0));
                    if (sat_event !== (e.s != 0))
                        fail($sformatf("input %0d: sat_event %b, model %0d", e.c, sat_event, e.s));
                    if (e.s) saw_sat = 1;
                end
            end
        end
        cyc = cyc + 1;
    end

    // ------------------------------------------------------------ helpers
    // Change mode_filtered at a ctrl_clk falling edge
    task automatic set_mode(input bit m);
        @(negedge ctrl_clk) mode = m;
    endtask

    // n invalid beats with random data
    task automatic idle(input int n);
        repeat (n) begin
            @(negedge aclk);
            sv = 1'b0;
            si = {4{$urandom}};
            sq = {4{$urandom}};
        end
    endtask

    // Random 128-bit beat
    function automatic [127:0] rnd128();
        return {$urandom, $urandom, $urandom, $urandom};
    endfunction

    // ---------------------------------------------------------- stimulus
    // Vector files and one parsed input line (mode, valid, 8 I and 8 Q
    // lanes)
    string vec;
    integer fin, fexp, r, nin;
    reg [3:0] lm, lv;
    reg [15:0] w [0:15];
    integer k;

    initial begin
        // Vector directory from +VEC
        if (!$value$plusargs("VEC=%s", vec)) begin
            $display("FATAL: pass +VEC=<vector dir>");
            $finish;
        end
        // expected beats
        fexp = $fopen({vec, "/decim4_exp.hex"}, "r");
        if (fexp == 0) begin $display("FATAL: cannot open %s/decim4_exp.hex", vec); $finish; end
        while (!$feof(fexp)) begin
            exp_t e;
            reg [31:0] c;
            reg [3:0] m, s;
            r = $fscanf(fexp, "%h %h %h %h %h %h %h\n", c, m, e.i0, e.i1, e.q0, e.q1, s);
            if (r == 7) begin
                e.c = c; e.m = m; e.s = s;
                expq.push_back(e);
            end
        end
        $fclose(fexp);
        $display("INFO: %0d expected output beats", expq.size());

        // reset, mode = filtered (the first vector lines are filtered)
        mode = 1'b1;
        repeat (20) @(negedge aclk);
        aresetn = 1'b1;
        repeat (20) @(negedge aclk);
        xcheck = 1;

        // ---------------- part 1: vector replay
        fin = $fopen({vec, "/decim4_in.hex"}, "r");
        if (fin == 0) begin $display("FATAL: cannot open %s/decim4_in.hex", vec); $finish; end
        nin = 0;
        // One input line per aclk cycle, driven at the falling edge
        while (!$feof(fin)) begin
            r = $fscanf(fin, "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                        lm, lv, w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7],
                        w[8], w[9], w[10], w[11], w[12], w[13], w[14], w[15]);
            if (r != 18) continue;
            @(negedge aclk);
            if (nin == 0) begin
                replay = 1;
                cyc = 0;      // the next rising edge presents line 0
            end
            if (lm[0] != mode) mode = lm[0];   // only changes inside a long gap
            sv = lv[0];
            for (k = 0; k < 8; k = k + 1) begin
                si[16*k +: 16] = w[k];
                sq[16*k +: 16] = w[8 + k];
            end
            nin = nin + 1;
        end
        $fclose(fin);
        // Drain the pipeline; every expected beat must have appeared
        idle(DECIM4_PIPE + 4);
        replay = 0;
        $display("INFO: replayed %0d input beats, checked %0d output beats", nin, checked);
        if (expq.size() != 0)
            fail($sformatf("%0d expected output beats never appeared", expq.size()));

        // ---------------- part 2a: sticky saturation status and clear
        repeat (20) @(negedge ctrl_clk);
        if (!saw_sat) fail("vectors produced no saturated beat");
        if (sat_status !== 1'b1) fail("sat_status not set after saturated beats");
        @(negedge ctrl_clk) clr = 1'b1;
        repeat (20) @(negedge ctrl_clk);
        clr = 1'b0;
        repeat (20) @(negedge ctrl_clk);
        if (sat_status !== 1'b0) fail("sat_status not cleared by sat_clear");

        // ---------------- part 2b: mode status read-back
        set_mode(1'b0);
        repeat (30) @(negedge ctrl_clk);
        if (mode_status !== 1'b0) fail("mode_status did not follow mode = 0");
        set_mode(1'b1);
        repeat (30) @(negedge ctrl_clk);
        if (mode_status !== 1'b1) fail("mode_status did not follow mode = 1");

        // ---------------- part 2c: base reset in the middle of a stream
        begin : reset_test
            int first_valid, rel, n;
            first_valid = -1;
            // stream long enough for output to run
            repeat (60) begin
                @(negedge aclk);
                sv = 1'b1; si = rnd128(); sq = rnd128();
            end
            if (mvi !== 1'b1) fail("reset test: output not running before the reset");
            // Hold reset with random data: output must stay invalid
            @(negedge aclk) aresetn = 1'b0;
            repeat (3) begin
                @(negedge aclk); si = rnd128(); sq = rnd128();
                if (mvi !== 1'b0) fail("reset test: output valid during reset");
            end
            @(negedge aclk) aresetn = 1'b1;
            rel = cyc;                        // first edge with reset released
            // Find the first valid output after the release
            for (n = 0; n < 80 && first_valid < 0; n = n + 1) begin
                si = rnd128(); sq = rnd128();
                @(negedge aclk);
                if (mvi === 1'b1) first_valid = cyc;   // the edge that will sample it
            end
            if (first_valid != rel + DECIM4_FLUSH_BEATS + DECIM4_PIPE)
                fail($sformatf("reset test: first output %0d edges after release, expected %0d",
                               first_valid - rel, DECIM4_FLUSH_BEATS + DECIM4_PIPE));
            else
                $display("INFO: restart after reset: first output %0d edges after release",
                         first_valid - rel);
            // Output then stays valid while the input does
            repeat (20) begin
                @(negedge aclk); si = rnd128(); sq = rnd128();
                if (mvi !== 1'b1) fail("reset test: output not continuous after the flush");
            end
        end

        // ---------------- part 2d: mode changes while streaming (misuse)
        repeat (6) begin
            set_mode(~mode);
            repeat (13) begin
                @(negedge aclk); sv = ($urandom % 8) != 0; si = rnd128(); sq = rnd128();
            end
        end
        set_mode(1'b1);
        idle(40);

        // Result and pass marker
        if (errors == 0) begin
            $display("INFO: %0d output beats bit-exact", checked);
            $display("DECIM4_IQ_SIM_PASS");
        end else begin
            $display("FAIL: %0d errors", errors);
        end
        $finish;
    end

endmodule

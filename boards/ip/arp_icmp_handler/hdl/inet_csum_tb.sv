///////////////////////////////////////////////////////////////////////////////
// inet_csum_tb.sv
//
//  Self-checking testbench for inet_csum and inet_csum_update
//  Checks the registered inet_csum sum on the RFC 1071 example, fold corner
//  cases and 20000 random words with random byte masks and clears. Checks
//  inet_csum_update for the handler's type 8 -> 0 change at every request
//  checksum, and on 200000 random updates. Prints INET_CSUM_PASS when no
//  check failed and coverage is complete; with SELFTEST = 1 it must print
//  INET_CSUM_SELFTEST_DETECTED instead. Run by sim_inet_csum.bash.
//
///////////////////////////////////////////////////////////////////////////////

`timescale 1 ns / 1 ps
`default_nettype none

// Testbench for inet_csum and inet_csum_update.
// The references below are written independently of the DUT: a byte-serial
// RFC 1071 sum (one byte pair at a time, folding after each addition) and a
// full recomputation of the updated message's checksum.
//
// SELFTEST = 1 flips one bit of one DUT result as the checker sees it; the
// run then passes only if the checker reports it.
module inet_csum_tb #(
    parameter integer SEED = 1,
    parameter integer SELFTEST = 0
);
    // 100 MHz clock for the registered inet_csum sum
    reg clk = 1'b0;
    always #5 clk = ~clk;

    // inet_csum inputs: one 64-bit word per valid beat, clear starts a sum
    reg         clear = 1'b0;
    reg         valid = 1'b0;
    reg  [63:0] data = 64'd0;
    reg  [7:0]  keep = 8'd0;
    wire [15:0] sum;

    // Device under test: lane-parallel RFC 1071 sum
    inet_csum dut (
        .clk(clk), .clear(clear), .valid(valid),
        .data(data), .keep(keep), .sum(sum)
    );

    // Device under test: RFC 1624 checksum update (combinational)
    reg  [15:0] u_old_csum, u_old_word, u_new_word;
    wire [15:0] u_new_csum;
    inet_csum_update dut_u (
        .old_csum(u_old_csum), .old_word(u_old_word),
        .new_word(u_new_word), .new_csum(u_new_csum)
    );

    // Error, self-test detection and check counts, and coverage counters
    integer errors = 0;
    integer detected = 0;
    integer checks = 0;
    integer cov_fold2 = 0, cov_zero = 0, cov_ffff = 0, cov_rfc = 0;
    integer cov_upd_all = 0, cov_upd_exception = 0, cov_upd_random = 0;

    // Record a mismatch: an error (first 20 printed), or with SELFTEST a
    // detection
    task automatic report(input [8*80-1:0] msg, input [15:0] got, input [15:0] want);
        begin
            if (SELFTEST != 0) begin
                detected = detected + 1;
            end else begin
                errors = errors + 1;
                if (errors <= 20)
                    $display("FAIL: %0s got %04h want %04h", msg, got, want);
            end
        end
    endtask

    // Ones'-complement 16-bit addition with end-around carry
    function automatic [15:0] oc_add(input [15:0] a, input [15:0] b);
        reg [16:0] t;
        begin
            t = {1'b0, a} + {1'b0, b};
            oc_add = t[15:0] + {15'd0, t[16]};
        end
    endfunction

    // Byte-serial reference over one word: bytes in wire order, a masked
    // byte counts as zero, pairs (0,1), (2,3), ... form big-endian words.
    function automatic [15:0] ref_word(input [15:0] acc, input [63:0] d, input [7:0] k);
        integer i;
        reg [7:0] hi, lo;
        begin
            ref_word = acc;
            for (i = 0; i < 8; i = i + 2) begin
                hi = k[i] ? d[8*i +: 8] : 8'h00;
                lo = k[i+1] ? d[8*i + 8 +: 8] : 8'h00;
                ref_word = oc_add(ref_word, {hi, lo});
            end
        end
    endfunction

    // Drive one word; the DUT sum is registered, compare one cycle later.
    reg [15:0] expect_sum = 16'h0000;
    reg        check_next = 1'b0;
    integer    flip_at = 1000;

    // Drive one beat, update the reference, and check the sum after the
    // clock edge. With SELFTEST, check number flip_at sees bit 2 flipped
    task automatic push(input c, input [63:0] d, input [7:0] k);
        begin
            clear <= c;
            valid <= 1'b1;
            data <= d;
            keep <= k;
            expect_sum = ref_word(c ? 16'h0000 : expect_sum, d, k);
            @(posedge clk);
            clear <= 1'b0;
            valid <= 1'b0;
            #1;
            checks = checks + 1;
            if (((SELFTEST != 0 && checks == flip_at) ? (sum ^ 16'h0004) : sum) !== expect_sum)
                report("inet_csum sum", sum, expect_sum);
        end
    endtask

    // Full recomputation of a 2-word message {w0, w1}.
    function automatic [15:0] full_csum(input [15:0] w0, input [15:0] w1);
        full_csum = ~oc_add(oc_add(16'h0000, w0), w1);
    endfunction

    // Main-sequence loop variables and stimulus
    integer n, j, hc, variant;
    reg [63:0] d;
    reg [7:0] k;
    reg [15:0] s_target, rest, want, m_old, m_new;
    // Main test sequence
    initial begin
        // Seed the random generator and let the clock run a few cycles
        n = $urandom(SEED);
        repeat (3) @(posedge clk);

        // RFC 1071 section 3 example: 0001 f203 f4f5 f6f7 sums to ddf2.
        push(1'b1, {8'hf7, 8'hf6, 8'hf5, 8'hf4, 8'h03, 8'hf2, 8'h01, 8'h00}, 8'hFF);
        if (sum !== 16'hddf2) report("RFC 1071 example", sum, 16'hddf2);
        else cov_rfc = cov_rfc + 1;

        // All zero stays zero; all ones stays 0xFFFF; carries that need a
        // second fold.
        push(1'b1, 64'd0, 8'hFF);
        if (sum === 16'h0000) cov_zero = cov_zero + 1;
        push(1'b1, {64{1'b1}}, 8'hFF);
        push(1'b0, {64{1'b1}}, 8'hFF);
        if (sum === 16'hFFFF) cov_ffff = cov_ffff + 1;
        push(1'b1, 64'hFFFF_FFFF_FFFF_FFFF, 8'hFF);
        push(1'b0, 64'h0000_0000_0000_0100, 8'h03);   // 0xFFFF + 0x0001
        if (sum === 16'h0001) cov_fold2 = cov_fold2 + 1;

        // Random sequences with random byte masks, including clears.
        for (n = 0; n < 20000; n = n + 1) begin
            d = {$urandom, $urandom};
            k = $urandom;
            if (($urandom % 4) == 0) k = 8'hFF;
            push(($urandom % 16) == 0, d, k);
        end

        // inet_csum_update, the handler's change (type 8 -> 0), for every
        // request checksum a message can have. ~HC = rest +' 0x0800, so
        // rest = ~HC -' 0x0800 (two representations when ~HC == 0x0800:
        // rest = 0 for an all-zero rest, 0xFFFF otherwise).
        for (hc = 0; hc < 65536; hc = hc + 1) begin
            s_target = ~hc[15:0];
            if (s_target == 16'h0000) continue;    // unreachable: m_old != 0
            for (variant = 0; variant < 2; variant = variant + 1) begin
                if (s_target > 16'h0800) rest = s_target - 16'h0800;
                else if (s_target == 16'h0800) rest = variant ? 16'hFFFF : 16'h0000;
                else rest = s_target - 16'h0800 - 16'h0001;   // borrow wraps
                if (variant == 1 && s_target != 16'h0800) continue;
                // the message {0x0800, rest} really has checksum hc
                if (full_csum(16'h0800, rest) !== hc[15:0])
                    report("update test setup", full_csum(16'h0800, rest), hc[15:0]);
                u_old_csum = hc[15:0];
                u_old_word = 16'h0800;
                u_new_word = 16'h0000;
                #1;
                want = full_csum(16'h0000, rest);
                if (rest == 16'h0000) begin
                    // documented exception: all-zero updated message
                    cov_upd_exception = cov_upd_exception + 1;
                    if (u_new_csum !== 16'h0000 || want !== 16'hFFFF)
                        report("update all-zero exception", u_new_csum, 16'h0000);
                end else if (u_new_csum !== want) begin
                    report("update type 8 -> 0", u_new_csum, want);
                end
                cov_upd_all = cov_upd_all + 1;
            end
        end

        // Random m and m', including results 0x0000 and 0xFFFF.
        for (n = 0; n < 200000; n = n + 1) begin
            rest = $urandom;
            m_old = $urandom;
            m_new = $urandom;
            if (n % 7 == 0) m_new = 16'h0000;
            if (n % 11 == 0) rest = 16'hFFFF;
            if (n % 13 == 0) begin
                // force a true result of 0x0000: rest + m_new == 0xFFFF
                m_new = ~rest;
            end
            u_old_csum = full_csum(m_old, rest);
            u_old_word = m_old;
            u_new_word = m_new;
            #1;
            want = full_csum(m_new, rest);
            if (!(rest == 16'h0000 && m_new == 16'h0000) && u_new_csum !== want)
                report("update random", u_new_csum, want);
            if (want == 16'h0000) cov_upd_random = cov_upd_random + 1;
        end

        // Verdict: the self-test needs a detection; the normal run needs
        // full coverage and no errors
        if (SELFTEST != 0) begin
            if (detected > 0) $display("INET_CSUM_SELFTEST_DETECTED %0d", detected);
            else $display("FAIL: self-test fault was not detected");
        end else begin
            $display("INET_CSUM_COVERAGE rfc=%0d zero=%0d ffff=%0d fold2=%0d upd_all=%0d upd_exception=%0d upd_zero_result=%0d checks=%0d",
                     cov_rfc, cov_zero, cov_ffff, cov_fold2, cov_upd_all,
                     cov_upd_exception, cov_upd_random, checks);
            if (cov_rfc == 0 || cov_zero == 0 || cov_ffff == 0 || cov_fold2 == 0
                || cov_upd_all < 65535 || cov_upd_exception != 1 || cov_upd_random == 0)
                $display("FAIL: coverage incomplete");
            else if (errors == 0)
                $display("INET_CSUM_PASS");
        end
        $finish;
    end
endmodule

`default_nettype wire

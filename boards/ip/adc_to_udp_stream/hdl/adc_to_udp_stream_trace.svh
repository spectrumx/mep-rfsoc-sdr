///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_trace.svh
//
//  Port trace for the adc_to_udp_stream testbenches (test only)
//  Included inside a testbench module that has the standard DUT port names
//  (m00_axis_*, s00_axi_*). When the simulation is started with
//  +TRACE=<file> (xsim -testplusarg TRACE=<file>), it writes a cycle-exact
//  text record of the DUT's outputs; without the plusarg it writes nothing.
//  compare_traces.bash records a baseline and diffs later runs against it,
//  to show that a change to the RTL leaves the behavior at the ports
//  identical.
//
//  Lines (all values in hex, cycles counted from time zero):
//    M00 <cycle> <tready> <tdata> <tkeep> <tlast> <tuser>
//        every M00 clock cycle in which tvalid is high
//    AXR <cycle> <araddr> <rdata> <rresp>
//        every AXI read response, at the cycle RVALID rises (the data is
//        stable from then until RREADY accepts it); <araddr> is the last
//        address presented with ARVALID high
//  Signals are sampled at the falling clock edge, half a cycle away from
//  the edges where the DUT and the testbench drive them.
//
///////////////////////////////////////////////////////////////////////////////

    // Trace file, opened only when +TRACE=<file> is given
    string  trace_path;
    integer trace_fd = 0;
    initial begin
        if ($value$plusargs("TRACE=%s", trace_path)) begin
            trace_fd = $fopen(trace_path, "w");
            if (trace_fd == 0)
                $display("FAIL: cannot open trace file %0s", trace_path);
        end
    end

    // M00: one line per cycle with TVALID high
    longint trace_m00_cycle = 0;
    always @(negedge m00_axis_aclk) begin
        if (trace_fd != 0 && m00_axis_tvalid === 1'b1) begin
            $fwrite(trace_fd, "M00 %0d %h %h %h %h %h\n", trace_m00_cycle,
                    m00_axis_tready, m00_axis_tdata, m00_axis_tkeep,
                    m00_axis_tlast, m00_axis_tuser);
            $fflush(trace_fd);
        end
        trace_m00_cycle = trace_m00_cycle + 1;
    end

    // AXI reads: remember the presented address, log each response when
    // RVALID rises. Some testbenches raise RREADY in the same time step as
    // the clock edge that completes the read, so the handshake itself is
    // not visible at the falling edge; the RVALID rise always is.
    longint trace_s00_cycle = 0;
    reg [31:0] trace_araddr = 32'h0;
    reg        trace_rvalid_q = 1'b0;
    always @(negedge s00_axi_aclk) begin
        if (trace_fd != 0) begin
            if (s00_axi_arvalid === 1'b1)
                trace_araddr = s00_axi_araddr;
            if (s00_axi_rvalid === 1'b1 && trace_rvalid_q !== 1'b1) begin
                $fwrite(trace_fd, "AXR %0d %h %h %h\n", trace_s00_cycle,
                        trace_araddr, s00_axi_rdata, s00_axi_rresp);
                $fflush(trace_fd);
            end
        end
        trace_rvalid_q = s00_axi_rvalid;
        trace_s00_cycle = trace_s00_cycle + 1;
    end

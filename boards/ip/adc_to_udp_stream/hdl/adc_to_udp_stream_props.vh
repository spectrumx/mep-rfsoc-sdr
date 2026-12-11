///////////////////////////////////////////////////////////////////////////////
// adc_to_udp_stream_props.vh
//
// Property macros for the adc_to_udp_stream formal proofs
//
// The same macros as arp_icmp_handler_props.vh, under this IP's name so each
// IP packages its own copy. Properties are immediate assertions inside
// clocked always blocks of the module they check (the installed open-source
// Yosys accepts neither concurrent SVA nor bind):
//   FORMAL      (SymbiYosys): assert / assume / cover
//   ASSERT_SIM  (xsim):       ASSERT and ASSUME print a FAIL line that the
//                             shared sim check rejects; COVER does nothing
// Synthesis defines neither, so the macros expand to nothing. Included by
// adc_to_udp_stream_tx.v and adc_to_udp_stream_regs.v; proved by
// formal_adc_to_udp_stream.bash.
//
///////////////////////////////////////////////////////////////////////////////

`ifndef ADC_TO_UDP_STREAM_PROPS_VH
`define ADC_TO_UDP_STREAM_PROPS_VH

// PROP_ALWAYS opens a block of combinational properties: evaluated on
// every step in formal, sampled at the clock edge in simulation (so delta-
// cycle glitches cannot trip it). The enclosing module must have `clk`.
`ifdef FORMAL
  `define PROP_ALWAYS always @(*)
  `define ASSERT(id, c) assert (c)
  `define ASSUME(id, c) assume (c)
  `define COVER(id, c)  cover (c)
`elsif ASSERT_SIM
  `define PROP_ALWAYS always @(posedge clk)
  `define ASSERT(id, c) if (!(c)) $display("FAIL: ASSERT %0s at %0t", id, $time)
  `define ASSUME(id, c) if (!(c)) $display("FAIL: ASSUME %0s at %0t", id, $time)
  `define COVER(id, c)  begin end
`endif

`endif

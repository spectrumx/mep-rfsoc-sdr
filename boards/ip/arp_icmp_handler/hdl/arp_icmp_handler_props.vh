// Property macros shared by simulation and formal verification.
//
// Properties are immediate assertions inside clocked always blocks of the
// module they check (the installed open-source Yosys accepts neither
// concurrent SVA nor bind). The same text serves both tools:
//   FORMAL      (SymbiYosys): assert / assume / cover
//   ASSERT_SIM  (xsim):       ASSERT and ASSUME print a FAIL line that the
//                             shared sim check rejects, so every simulation
//                             also checks that its stimulus obeys the formal
//                             assumptions; COVER does nothing.
// Synthesis defines neither, so the macros expand to nothing.
`ifndef ARP_ICMP_HANDLER_PROPS_VH
`define ARP_ICMP_HANDLER_PROPS_VH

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

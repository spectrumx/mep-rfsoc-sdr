# decim4_iq — 4x I/Q decimator after the RFDC

One instance per ADC channel, between the RFDC's I and Q master ports and the
channel's `axis_combiner`. Design: `docs/design/decim4_filter.md`; test
results: `docs/testing/decim4_filter_tests.md`.

- **Filtered mode** (`mode_filtered` = 1): the RFDC runs at 4096 MSPS with
  16x decimation and delivers 8 samples per 32 MHz clock on I and on Q. Each
  rail applies AMD's FIR2 then FIR1a (PG269 v2.4 Gen 3 coefficients, the
  RFDC's own 4x pair) and emits 2 samples per clock: 64 MSPS, the same beat
  shape the RFDC gives at 1024 MSPS. Output beat n carries the outputs whose
  newest input sample is lane 2 and lane 6 of input beat n.
- **Start flush:** the history shifts every clock; an output beat is valid
  only if it and the 17 input beats before it were valid (139-sample
  window), so after a capture start, retune or reset the first 17 beats are
  withheld and nothing partial reaches the stream.
- **Latency:** 9 clocks (`DECIM4_PIPE`); a synced start's first sample comes
  17 + 9 clocks after the RFDC's first valid beat.
- **Direct mode** (`mode_filtered` = 0): lanes 0–1, tvalid and tready pass
  straight through, combinationally.
- **Fixed point:** 16-bit in, FIR2 rounded (half to even) to 20 bits with 3
  fractional bits, FIR1a rounded half to even and saturated to 16 bits.
  `sat_status` is sticky (clear with `sat_clear`), `sat_event` is per beat.
- **Control:** `mode_filtered`, `sat_clear`, `mode_status`, `sat_status` are
  on `ctrl_clk` (the AXI GPIO clock) and cross with `xpm_cdc_single`. Change
  the mode only with the streams stopped.
- **Resources (out of context):** 108 DSP48E2, about 780 LUTs, 2,420
  registers per instance; +9.7 ns setup slack at 31.25 ns.

## Files

| File | Purpose |
|---|---|
| `model/decim4_model.py` | Coefficients, bit-exact model, `--verify` (filter design), `--gen-vh`, `--vectors` |
| `hdl/decim4_iq_coefs.vh` | Generated pair coefficients and constants; regenerate, do not edit |
| `hdl/decim4_iq.v` | Top: AXIS ports, mode and status synchronizers, sticky saturation |
| `hdl/decim4_rail.v` | One rail's FIR2 + FIR1a pipeline |
| `hdl/decim4_ctrl.v` | Flush counter and output valid |
| `hdl/decim4_round_sat.v`, `hdl/decim4_out_mux.v` | Rounding/saturation and output selection (formally checked) |

## Checks

| Command | Checks | Pass marker |
|---|---|---|
| `python3 model/decim4_model.py --verify` | coefficients, responses (ripple, aliases, match to the 1024 MSPS chain), fixed point against scipy, flush length, group delay | `FILTER_VERIFY_PASS` |
| `hdl/sim_decim4_iq.bash` | xsim, bit-exact against the model: impulses, DC, step, tones, saturation, flush gaps, dropouts, bypass, mode changes, random; reset restart, status read-back (`LONG_BEATS=640000` for about 1e7 samples per rail) | `DECIM4_IQ_SIM_PASS` |
| `hdl/formal_decim4.bash` | SymbiYosys: f1 flush and fixed latency (exact valid reference), f2 rounding/saturation for every input, f3 bypass equivalence; self-tests and covers | `DECIM4_FORMAL_PASS` |
| `hdl/check_ip_package.bash` | IP integrity, catalog, OOC synthesis, timing at 31.25 ns, funcsim netlist | `DECIM4_IQ_IP_PACKAGE_OK` |
| `hdl/sim_decim4_iq_postsynth.bash` | the unit testbench against the synthesized netlist (run the package check first) | `DECIM4_IQ_SIM_PASS` |

All scripts print `SIM CHECK OK: <marker>` on success.

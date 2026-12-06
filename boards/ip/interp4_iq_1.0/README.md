# interp4_iq — 4x I/Q interpolator before the RFDC DAC

One instance per DAC channel, between `function_gen_to_dac` and the RFDC's
DAC stream input. Plan: `.cache/dac-4096msps-interp4-plan.md`.

- **Rates:** in, 64 MSPS I/Q as 2 complex samples per 32 MHz beat (words
  I0 Q0 I1 Q1); out, 256 MSPS I/Q as 8 complex samples per beat (16 words,
  I0 Q0 … I7 Q7, PG269's I/Q-interleaved DAC format), for the RFDC's 16x
  interpolation to 4096 MSPS.
- **Filters:** each rail applies AMD's FIR1a then FIR2 (PG269 v2.4 Gen 3
  DUC half-bands, the same coefficients as `decim4_iq`, read from its model).
  In each x2 stage one output phase is the input delayed (centre tap 0.5,
  stage gain 2) and the other is the symmetric pair sum.
- **Invalid input:** the RF-DAC ignores `tvalid` (PG269 p.123), so beats
  without `s_axis_tvalid` enter the filters as zeros. When the generator
  stops, the output is exactly zero from the 16th beat after the last
  valid one (plus the latency).
- **Latency:** 8 clocks from the input register to the output register
  (`INTERP4_PIPE`); `m_axis_tvalid` is `s_axis_tvalid` with the same delay.
  `s_axis_tready` follows `m_axis_tready`.
- **Fixed point:** 16-bit in; FIR1a rounded half to even to 21 bits with
  3 fractional bits; FIR2 (both phases) rounded half to even and saturated
  to 16 bits. `sat_status` is sticky (clear with `sat_clear`, both on
  `ctrl_clk`, crossing with `xpm_cdc_single`); `sat_event` is per beat.
- **Resources (out of context):** 108 DSP48E2, 584 LUTs, 1,572 registers per
  instance; +9.7 ns setup slack at 31.25 ns.
- **Model figures:** passband ripple 0.00055 dB over ±25.6 MHz; worst image
  of the passband −90.9 dB up to 2048 MHz with the RFDC's 16x; passband
  within 0.00025 dB of today's 1024 MSPS chain; group delay 17.25 input
  samples (269.5 ns).

## Files

| File | Purpose |
|---|---|
| `model/interp4_model.py` | Bit-exact model, `--verify` (filter design), `--gen-vh`, `--vectors` |
| `hdl/interp4_iq_coefs.vh` | Generated pair coefficients and constants; regenerate, do not edit |
| `hdl/interp4_iq.v` | Top: AXIS ports, input zeroing, lane interleave, status |
| `hdl/interp4_rail.v` | One rail's FIR1a + FIR2 pipeline |
| `hdl/interp4_ctrl.v` | Valid delay and sticky saturation (formally checked) |
| `hdl/interp4_round_sat.v` | Rounding and saturation (formally checked) |

## Checks

| Command | Checks | Pass marker |
|---|---|---|
| `python3 model/interp4_model.py --verify` | coefficients and include, responses (ripple, images, match to the 1024 MSPS chain, group delay), fixed point against a float reference, phase structure, zero history | `FILTER_VERIFY_PASS` |
| `hdl/sim_interp4_iq.bash` | xsim, bit-exact against the model on every clock: impulses, DC, step, tones, generator words, saturation, gaps with junk data, dropouts, random; status, tready, reset | `INTERP4_IQ_SIM_PASS` |
| `hdl/formal_interp4.bash` | SymbiYosys: f1 rounding/saturation in all three configurations for every input, f2 valid latency and sticky flag; self-tests and covers | `INTERP4_FORMAL_PASS` |
| `hdl/check_ip_package.bash` | IP integrity, catalog, OOC synthesis, timing at 31.25 ns, funcsim netlist | `INTERP4_IQ_IP_PACKAGE_OK` |
| `hdl/sim_interp4_iq_postsynth.bash` | the unit testbench against the synthesized netlist (run the package check first) | `INTERP4_IQ_SIM_PASS` |

All scripts print `SIM CHECK OK: <marker>` on success.

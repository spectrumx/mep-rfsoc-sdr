# interp4_iq — 4x I/Q interpolator before the RFDC DAC

One instance per DAC channel, between `function_gen_to_dac` and the RFDC's
DAC stream input.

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

## Verification

| Command | Checks | Pass marker |
|---|---|---|
| `python3 model/interp4_model.py --verify` | coefficients and include, responses (ripple, images, match to the 1024 MSPS chain, group delay), fixed point against a float reference, phase structure, zero history | `FILTER_VERIFY_PASS` |
| `hdl/sim_interp4_iq.bash` | xsim, bit-exact against the model on every clock: impulses, DC, step, tones, generator words, saturation, gaps with junk data, dropouts, random; status, tready, reset | `INTERP4_IQ_SIM_PASS` |
| `hdl/formal_interp4.bash` | SymbiYosys: f1 rounding/saturation in all three configurations for every input, f2 valid latency and sticky flag; self-tests and covers | `INTERP4_FORMAL_PASS` |
| `hdl/check_ip_package.bash` | IP integrity, catalog, OOC synthesis, timing at 31.25 ns, funcsim netlist | `INTERP4_IQ_IP_PACKAGE_OK` |
| `hdl/sim_interp4_iq_postsynth.bash` | the unit testbench against the synthesized netlist (run the package check first) | `INTERP4_IQ_SIM_PASS` |

All scripts print `SIM CHECK OK: <marker>` on success.

Run them in this order: the model first (it also confirms the generated
include matches), then the RTL simulation and formal proofs, then the package
check, which writes the netlist the post-synthesis simulation needs.

### `model/interp4_model.py --verify`

Checks the filter design on paper, with no HDL involved:

1. *Coefficients:* FIR1a has 59 taps (15 pairs) and FIR2 23 (6 pairs),
   taken from `decim4_iq`'s model; both centre taps are exactly 0.5 and
   both odd-phase tap sets sum to 0.5, so each x2 stage has a DC gain of 1
   on both output phases. `hdl/interp4_iq_coefs.vh` must match what the
   model would generate (sha256 printed).
2. *Responses:* the full chain (fabric 4x plus the RFDC's 16x to 4096 MSPS)
   has at most 0.001 dB passband ripple over +-25.6 MHz and every image of
   the passband at or below -89 dB up to 2048 MHz; the fabric stage alone
   also meets -89 dB; the passband stays within 0.001 dB of the 1024 MSPS
   chain the design replaced; the group delay is 17.25 input samples, the
   same as `decim4_iq`.
3. *Fixed point:* the FIR1a output fits `MID_W` bits, both pre-adders fit
   the DSP's 27-bit A/D port, and a worst-case input drives the output into
   saturation. A -3 dBFS tone with noise is run through the bit-exact model
   and a float reference: the error must stay within the rounding bound and
   the fabric's quantization noise must sit the required margin below a
   14-bit DAC's. The two delayed phases are checked exactly: FIR1a's is the
   input shifted by `MID_FRAC`, FIR2's is the FIR1a output rounded back.
4. *Zero history and gaps:* zero input gives exactly zero output, and an
   impulse dies out within 40 input samples, so a stopped tone decays to
   zero.

### `hdl/sim_interp4_iq.bash`

RTL simulation: runs `interp4_iq_tb.sv` in xsim. The script first writes the
stimulus and expected outputs with the model (`--vectors`):

- *Part 1, replay:* every segment below is streamed through both rails;
  every clock's full output (all 16 words, `tvalid` and `sat_event`) must
  equal the model at the model's latency, and no output bit may be X.
  - an impulse in each input lane, DC, a full-scale step;
  - tones in the passband, at the passband edge and near Nyquist;
  - generator-like words, as `function_gen_to_dac` produces them;
  - the worst-case saturation pattern and a full-scale square wave;
  - gaps of 1, 2, 5 and 30 beats with junk data on the bus, which must be
    ignored (beats without `tvalid` enter the filters as zeros), and random
    dropouts;
  - long uniform and Gaussian random runs (`LONG_BEATS`, 20,000 beats by
    default).
- *Part 2, directed:* (a) the sticky saturation flag sets, holds and clears
  across the `ctrl_clk` crossing; (b) `s_axis_tready` follows
  `m_axis_tready`; (c) a reset in the middle of a stream brings `tvalid`
  back exactly 8 clocks after valid input resumes and the output returns to
  zero. Output data after the reset is not compared with the model: the
  rails have no reset, so their history carries through.

### `hdl/formal_interp4.bash`

Formal proofs with SymbiYosys on the small blocks, where a proof covers every
input rather than a sample:

- *f1, `interp4_round_sat`:* round half to even and saturation are correct
  for every input in each of the three configurations `interp4_rail` uses
  (FIR1a to `MID_W`, FIR2 to 16 bits, and the delayed phase to 16 bits).
- *f2, `interp4_ctrl`:* `m_valid` is `s_valid` delayed by exactly the
  pipeline latency, and the sticky saturation flag sets, holds and clears
  correctly, starting from reset.

Each proof has a self-test (a deliberately wrong property that must fail,
so a vacuous proof cannot pass) and a cover task that must reach every cover
statement. The configurations and the latency are written into the
harnesses, so regenerating the include with different widths needs the
harnesses updated to match.

### `hdl/check_ip_package.bash`

Runs Vivado on the packaged IP: the IP integrity check, the IP catalog (create
and generate the IP as the block design would), out-of-context synthesis
through an IP run, and a direct synthesis of the HDL with the real 31.25 ns
clock that must meet setup timing (prints `IP_OOC_TIMING WNS ... WHS ...`). It
writes the utilization and timing reports and a functional-simulation netlist.

### `hdl/sim_interp4_iq_postsynth.bash`

Post-synthesis simulation: runs the same testbench and vectors against that
netlist. It catches what RTL simulation cannot: a difference introduced by
synthesis, such as DSP inference, register absorption or trimming, or a
simulation-only construct.

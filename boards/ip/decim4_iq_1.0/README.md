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

## Verification

| Command | Checks | Pass marker |
|---|---|---|
| `python3 model/decim4_model.py --verify` | coefficients, responses (ripple, aliases, match to the 1024 MSPS chain), fixed point against scipy, flush length, group delay | `FILTER_VERIFY_PASS` |
| `hdl/sim_decim4_iq.bash` | xsim, bit-exact against the model: impulses, DC, step, tones, saturation, flush gaps, dropouts, bypass, mode changes, random; reset restart, status read-back (`LONG_BEATS=640000` for about 1e7 samples per rail) | `DECIM4_IQ_SIM_PASS` |
| `hdl/formal_decim4.bash` | SymbiYosys: f1 flush and fixed latency (exact valid reference), f2 rounding/saturation for every input, f3 bypass equivalence; self-tests and covers | `DECIM4_FORMAL_PASS` |
| `hdl/check_ip_package.bash` | IP integrity, catalog, OOC synthesis, timing at 31.25 ns, funcsim netlist | `DECIM4_IQ_IP_PACKAGE_OK` |
| `hdl/sim_decim4_iq_postsynth.bash` | the unit testbench against the synthesized netlist (run the package check first) | `DECIM4_IQ_SIM_PASS` |

All scripts print `SIM CHECK OK: <marker>` on success.

Run them in this order: the model first (it also confirms the generated
include matches), then the RTL simulation and formal proofs, then the package
check, which writes the netlist the post-synthesis simulation needs.

### `model/decim4_model.py --verify`

Checks the filter design on paper, with no HDL involved:

1. *Coefficients:* FIR2, FIR1a and the RFDC's FIR3/4 are symmetric, zero at
   every even offset from the centre (half-band), have a DC gain of exactly
   2^shift with a centre tap of exactly 0.5, and every non-centre tap fits
   the DSP48E2's 18-bit B port. `hdl/decim4_iq_coefs.vh` must match what the
   model would generate (sha256 printed).
2. *Responses:* the full chain (RFDC 16x at 4096 MSPS plus the fabric 4x)
   has at most 0.001 dB passband ripple over +-25.6 MHz, every alias into the
   passband at or below -89 dB, and stays within 0.001 dB of the 1024 MSPS
   chain the design replaced.
3. *Fixed point:* the FIR2 output fits `MID_W` bits without saturating, the
   FIR1a pre-adder fits the DSP's 27-bit A/D port, and a worst-case input
   (the sign of the composite taps) does drive the output into saturation.
   A -3 dBFS tone with noise is run through the bit-exact model and a float
   reference: the error must stay within the rounding bound, and the
   fabric's quantization noise must be at least 20 dB below the measured ADC
   noise floor.
4. *Flush length:* the composite window is 139 input samples, which needs
   17 flush beats with output lanes 2/6 (lanes 0/4 would need 18).
5. *Group delay:* 69 input samples through the fabric filter; prints the
   synced-start latency (11 + 17 + 9 clocks).

### `hdl/sim_decim4_iq.bash`

RTL simulation: runs `decim4_iq_tb.sv` in xsim. The script first writes the
stimulus and expected outputs with the model (`--vectors`), so every check is
against the model, bit for bit:

- *Part 1, replay:* every segment below is streamed through both rails;
  every valid output beat must equal the model's value and saturation flag
  at the model's cycle plus the latency (9 clocks filtered, 0 bypassed), I
  and Q must be valid together, and no output bit may be X.
  - an impulse in each of the 8 lanes, DC, a full-scale step;
  - tones in the passband, the transition band and two alias bands;
  - the worst-case saturation pattern and a full-scale square wave;
  - input gaps of 1, 2, 17, 18 and 300 beats (around the 17-beat flush),
    and random single-beat dropouts;
  - direct mode, with and without dropouts, and mode changes while stopped;
  - long uniform and Gaussian random runs (`LONG_BEATS`, 20,000 beats by
    default; `LONG_BEATS=640000` gives about 10^7 samples per rail).
- *Part 2, directed:* (a) the sticky saturation flag sets, holds and clears
  across the `ctrl_clk` crossing; (b) `mode_status` reads back the mode;
  (c) a reset in the middle of a stream restarts cleanly, with the first
  valid beat exactly 17 + 9 clocks after input resumes; (d) changing the
  mode while streaming (not supported) leaves no X on the outputs.

### `hdl/formal_decim4.bash`

Formal proofs with SymbiYosys on the small control blocks, where a proof
covers every input rather than a sample:

- *f1, `decim4_ctrl`:* `m_valid` equals an independent reference built
  from the `s_valid` and reset history: valid exactly when the beat and the
  17 before it were valid, 9 clocks later.
- *f2, `decim4_round_sat`:* round half to even and saturation are correct
  for every 40-bit input with the FIR1a parameters. The FIR2 instance is not
  proved; the model shows its saturation never acts.
- *f3, `decim4_out_mux`:* direct mode is an exact bypass of data, `tvalid`
  and `tready`, and filtered mode presents the filter output.

Each proof has a self-test (a deliberately wrong property that must fail,
so a vacuous proof cannot pass) and a cover task that must reach every cover
statement. The script also fails if Yosys reports an implicit or undriven
wire.

### `hdl/check_ip_package.bash`

Runs Vivado on the packaged IP: the IP integrity check, the IP catalog (create
and generate the IP as the block design would), out-of-context synthesis
through an IP run, and a direct synthesis of the HDL with the real 31.25 ns
clock that must meet setup timing (prints `IP_OOC_TIMING WNS ... WHS ...`). It
writes the utilization and timing reports and a functional-simulation netlist.

### `hdl/sim_decim4_iq_postsynth.bash`

Post-synthesis simulation: runs the same testbench and vectors against that
netlist. It catches what RTL simulation cannot: a difference introduced by
synthesis, such as DSP inference, register absorption or trimming, or a
simulation-only construct.

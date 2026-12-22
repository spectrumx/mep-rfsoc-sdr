# function_gen_to_dac — test-tone generator for the RFDC DACs

One instance per DAC channel. It generates a sine/cosine tone, a DC I/Q
level or zeros, controlled over AXI4-Lite, and streams 64 MSPS I/Q to
`interp4_iq`, which interpolates it for the RFDC DAC. Design, beat map and
register details: [DAC test-tone generator](../../../docs/design/function_gen_to_dac_overview.md).

- **Stream:** `m00_axis_tdata` is 64 bits, four signed 16-bit words per beat
  (`I0 Q0 I1 Q1`, two complex samples), one beat per 32 MHz `m00_axis_aclk`
  cycle while enabled: 64 MSPS. 14-bit DAC values are saturated to
  `[-8192, +8191]` and MSB-aligned in each word. There is no `tlast`,
  `tkeep` or `tuser`.
- **Generator:** two `lut_waveform_gen` lookup-table oscillators (phase
  accumulator plus sine/cosine table), each producing two consecutive
  samples per clock.
- **Startup:** a 2-cycle pipeline flush, so the first beat holds two fresh
  samples.
- **Backpressure:** the oscillators keep running while `tready` is low, so
  the waveform keeps wall-clock phase and skips the samples not taken.
- **Configuration:** registers are written on `s00_axi_aclk` and moved to the
  stream clock as one request/acknowledge bundle, so a tone never mixes old
  and new settings.
- **Resources (out of context):** about 5,600 LUTs, 990 registers and
  4 DSP48E2 per instance; +9.1 ns setup slack at 31.25 ns.
- **File name:** the top-level file is `function_gen_to_dac.v` and its
  module `function_gen_to_dac`; the dot in the file name is kept because
  `component.xml` lists the file by that name.

The HDL banner gives the DAC rate as 1024 MSPS with 16x interpolation. The
DAC runs at 4096 MSPS behind `interp4_iq` (see the design document); the
generator's own 64 MSPS output is the same at either DAC rate.

## Registers

| Offset | Register | Definition |
|---:|---|---|
| `0x00` | `WAVEFORM_TYPE` | `0` zero output, `1` sine/cosine, `2` DC I/Q; other values give zero output |
| `0x04` | `FREQUENCY` | Tone frequency in Hz (signed: negative tones run the other way) |
| `0x08` | `AMPLITUDE` | Q15 amplitude scale; `0x0000` mutes, `0x7FFF` is near full scale |
| `0x0C` | `PHASE` | Phase offset in phase-accumulator units |
| `0x10` | `OFFSET` | Signed 14-bit DAC code in bits `[13:0]`; I in DC mode (Q is 0) |
| `0x14` | `ENABLE` | Bit 0 enables the stream |

## Files

| File | Purpose |
|---|---|
| `hdl/function_gen_to_dac.v` | Top level: AXI4-Lite registers, configuration crossing, output packing |
| `hdl/lut_waveform_gen.v` | Lookup-table sine/cosine oscillator |
| `hdl/*_tb.sv`, `hdl/sim_*.bash` | Testbenches and their scripts (see Verification) |
| `hdl/check_ip_package.bash`, `.tcl` | IP package and out-of-context synthesis check |
| `sim/sim_lut_waveform_gen.wcfg` | xsim wave-window layout for the oscillator testbench (not loaded by any script) |

## Verification

| Command | Checks | Pass marker |
|---|---|---|
| `hdl/sim_lut_waveform_gen.bash` | oscillator alone: frequencies from DC to 10 MHz, signed frequency, phase offsets | `LUT_WAVEFORM_GEN_PASS` |
| `hdl/sim_function_gen_to_dac.bash` | full generator: stream format and continuity, DAC word conversion, AXI4-Lite access, configuration updates across the clock crossing, waveform modes | `FUNCTION_GEN_TO_DAC_PASS` |
| `hdl/sim_function_gen_to_dac_rfdc_connectivity.bash` | packaged port set connected to an RFDC DAC input model (`tdata`, `tvalid`, `tready` only) | `FUNCTION_GEN_TO_DAC_RFDC_CONNECTIVITY_PASS` |
| `hdl/check_ip_package.bash` | IP integrity, catalog, out-of-context synthesis, timing (31.25 ns stream, 10 ns AXI clock), utilization | `FUNCTION_GEN_TO_DAC_IP_PACKAGE_OK` |

All scripts need Vivado 2024.1 and print `SIM CHECK OK: <marker>` on
success.

### `hdl/sim_lut_waveform_gen.bash`

Runs `lut_waveform_gen_tb.sv`: the oscillator at DC, 100 kHz, 2 MHz and
10 MHz, with positive and negative frequencies, measuring each tone's
frequency from its zero crossings, then phase-offset steps.

### `hdl/sim_function_gen_to_dac.bash`

Runs `function_gen_to_dac_tb.sv`: the AXI-Stream beat format and sample
continuity across beats, DAC word range and conversion, register readback,
AW/W ordering, WSTRB byte lanes, read backpressure and resets during
transactions, configuration updates across the AXI-to-stream clock crossing
(checked inside the DUT), enable and phase-update behavior, and the zero, DC
and sine modes with mode changes while enabled.

### `hdl/sim_function_gen_to_dac_rfdc_connectivity.bash`

Runs `function_gen_to_dac_rfdc_connectivity_tb.sv`: the packaged top-level
ports driving an RFDC DAC input model through `tdata`, `tvalid` and `tready`
only, with the model checking the words it accepts.

### `hdl/check_ip_package.bash`

Runs Vivado on the packaged IP: the IP integrity check, the IP catalog
(create and generate the IP as the block design would), out-of-context
synthesis through an IP run, and a direct synthesis of the HDL with the
stream and AXI clocks that must meet setup timing (prints
`IP_OOC_TIMING WNS ... WHS ...`).

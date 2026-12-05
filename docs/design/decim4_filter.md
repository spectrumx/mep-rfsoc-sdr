# 4x decimation filter stage (`decim4_iq`)

The RFDC's ADCs can run at 4096 MSPS instead of 1024 MSPS. A 4x decimator
in the FPGA fabric then brings each channel back to the same 64 MSPS I/Q
stream as before. Everything after the decimator is unchanged: the
combiners, subset converters, `adc_to_udp_stream`, packets and headers. A
runtime capture mode selects either this filtered path or the original
direct path. The IP lives in `boards/ip/decim4_iq_1.0/`; its README lists
the source files and checks. Test results are in
[the filter test report](../testing/decim4_filter_tests.md).

## Signal path

```
            ADC        RFDC (hard)                     fabric (decim4_iq)              unchanged
RF in --> 4096 MSPS -> NCO, FIR4, FIR3, FIR2, FIR1a ->  FIR2 -> FIR1a           ->  combiner -> subset -> adc_to_udp
                       16x, 256 MSPS I/Q              256 -> 128 -> 64 MSPS
                       8 samples per 32 MHz clock      2 samples per 32 MHz clock
```

One `decim4_iq` per channel sits between the RFDC's I and Q master ports and
that channel's combiner. Channel D uses m00/m01 and C uses m02/m03 on tile
0; B uses m20/m21 and A uses m22/m23 on tile 2.

## Capture modes

| | `filtered` (default) | `direct` |
|---|---|---|
| ADC sample rate | 4096 MSPS | 1024 MSPS |
| RFDC | 16x, 8 read words per clock, clock divider code 5 | 16x, 2 read words per clock, divider code 3 |
| Fabric | FIR2 + FIR1a, 4x, 17-beat start flush | lanes 0-1 passed straight through |
| Output | 64 MSPS I/Q, 2 samples per 32 MHz clock | same |
| Synced start latency | 37 ADC clocks | 11 ADC clocks |

The RFDC tile clock is 32 MHz in both modes, so nothing downstream changes.
The bitstream's nominal RFDC configuration is filtered mode. Software
switches modes at runtime with `--capture-mode` at startup or MQTT
`set capture_mode` (see [the ICD](../interface/start_capture_icd.md)). A
switch takes about 0.5 s and is refused while RX is running.

The software runs the change as one sequence (`apply_capture_mode`). It
holds the streams in reset. Then, for each ADC tile, it stops the FIFO,
runs `DynamicPLLConfig`, and sets the read-word count and the clock
divider. Next it sets the decimator mode bit and retunes the NCOs for the
new rate, which restarts the FIFOs. Finally it clears the FIFO flags and
reads back the PLL lock, divider, read words, the decimators' mode and the
FIFO overflow flags, failing the change if any of them is wrong.

## Filter design

The fabric filter is AMD's own 4x pair, FIR2 then FIR1a, with the PG269 v2.4
Gen 3 coefficients unchanged. These two stages set the passband edge and the
alias protection of the original 64 MSPS output. In filtered mode they run
at the same rates as in the original chain, after the RFDC's own 16x.

| Stage | Taps | Coefficients (first half, outer tap first; centre) | DC gain |
|---|---|---|---|
| FIR2 | 23 | -12, 0, 84, 0, -337, 0, 1008, 0, -2693, 0, 10142; centre 16384 | 2^15 |
| FIR1a | 59 | 5, 0, -17, 0, 44, 0, -96, 0, 187, 0, -335, 0, 565, 0, -906, 0, 1401, 0, -2112, 0, 3145, 0, -4723, 0, 7415, 0, -13331, 0, 41526; centre 65536 | 2^17 |

Both are symmetric half-band filters with a centre tap of 0.5. The HDL uses
6 and 15 symmetric tap pairs (add the pair, then multiply) plus a shift for
the centre. The coefficient include `hdl/decim4_iq_coefs.vh` is generated
from the Python model, which is the single source of the coefficients.

The structure is fully parallel at the 32 MHz tile clock. Each clock, one
beat of 8 input samples (lane 0 earliest) produces 4 FIR2 outputs and 2
FIR1a outputs. Output beat n carries the outputs whose newest input sample
is lane 2 and lane 6 of input beat n.

| Resource, per channel | Use |
|---|---|
| DSP48E2 | 108 (432 for four channels) |
| LUTs | about 780 |
| Registers | about 2,420 |

The arithmetic takes 16-bit input. FIR2's output is rounded half to even to
20 bits, keeping 3 fractional bits; it cannot overflow (maximum 359,488,
below 2^19). FIR1a's output is rounded half to even and saturated to 16
bits, and a sticky saturation flag per channel can be read by software.

The composite filter spans 139 input samples (17.4 beats), and its history
shifts every clock. After any break in the RFDC stream (a capture start, a
retune or a mode change), an output beat is valid only if it and the 17
input beats before it were all valid. The first 17 beats are therefore
withheld, and only fully settled outputs reach the stream. The choice of
output lanes 2 and 6 is what makes the flush 17 beats; lanes 0 and 4 would
need 18.

The pipeline adds 9 clocks. A synced start's first sample comes 17 + 9 = 26
clocks after the RFDC's first valid beat, 37 clocks after the PPS latch in
total. The filter's group delay is 69 input samples (269.5 ns, 17.25 output
samples); with the RFDC's stages, the whole filtered chain delays a signal
by 342 ns, against 290 ns for the direct chain.

![Fabric composite impulse response](../img/decim4_impulse.png)

## Predicted response

The plot shows the modelled response of both complete chains (RFDC plus,
in filtered mode, the fabric stage) against the input frequency's offset
from the NCO. The upper panel covers the whole band the RFDC passes; the
lower panel zooms into the passband in milli-dB.

![Composite response, filtered vs direct](../img/decim4_response.png)

| Figure (model) | Filtered | Direct |
|---|---|---|
| Passband ripple, +-25.6 MHz | +0.00027 / -0.00029 dB | +0.00052 / -0.00027 dB |
| Worst alias into the passband | -90.9 dB | -93.4 dB |
| Difference between the two passbands | 0.00025 dB max | |
| Quantization noise of the fabric (against floating point) | -98.1 dBFS | |

The filtered chain meets PG269's 89 dB stopband figure. It is 2.5 dB weaker
than the direct chain because FIR4 and FIR3 see a wider input band at
4096 MSPS.

## Control and status

The decimators are controlled through the AXI GPIO `axi_gpio_decim` at
0xA00E0000.

| Channel | Bits | Meaning |
|---|---|---|
| 1 (out) | 0 | mode: 1 = filtered (boot default), 0 = direct |
| 1 (out) | 1 | saturation clear (level) |
| 2 (in) | 0-3 | mode in use, channels A-D (after synchronization) |
| 2 (in) | 4-7 | sticky saturation, channels A-D |

Status telemetry carries `capture_mode`, `adc_sample_rate_mhz` and
`decimator` (`mode_filtered` and `saturated` per channel). MQTT
`clear_saturation` clears the saturation flags.

## Sample labels

The `sample_idx` of a PPS-aligned capture counts samples from the PPS edge.
At the start, software writes the offset `(t + 1) * f_s + 2 * L`, where `L`
is 37 (filtered, synced start), 11 (direct, synced start) or 22 (legacy
gate, either mode). The first packet then satisfies
`sample_idx - (t + 1) * f_s == 2 * (first_sample_adc_clock - pps_adc_clock)`.
The [ICD](../interface/start_capture_icd.md) gives the details.

## Clocks

Every converter clock is an exact integer-N multiple of the 491.52 MHz
reference, with fractional mode off (read back from the tiles):

| Converter | Rate | VCO | Output divider |
|---|---|---|---|
| ADC, filtered | 4096 MSPS | 491.52 x 25 = 12288 MHz | 3 |
| ADC, direct | 1024 MSPS | 12288 MHz | 12 |
| DAC (default) | 1024 MSPS | 12288 MHz | 12 |
| DAC (test rate) | 983.04 MSPS | 491.52 x 24 = 11796.48 MHz | 12 |

The 32 MHz fabric clocks are exact divisions as well.

The DAC also has an optional 983.04 MSPS rate, for loopback tests only. At
that rate its fabric clock runs at 30.72 MHz and the function generator at
61.44 MSPS. Software scales the generator's frequency register by
1024 / 983.04, so the tone stays where it is set, and the TX offset limit
becomes +-30.72 MHz. No bitstream change is needed, and the default
(1024 MSPS) leaves everything exactly as before. The
[filter test report](../testing/decim4_filter_tests.md) explains why the
tests need it.

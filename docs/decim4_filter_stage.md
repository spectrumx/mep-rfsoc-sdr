# 4x decimation filter stage (`decim4_iq`)

The RFDC ADCs can run at 4096 MSPS instead of 1024 MSPS, followed by a 4x
decimator in the fabric that brings each channel back to the same 64 MSPS
I/Q stream as before. Everything after the decimator (combiners, subset
converters, `adc_to_udp_stream`, packets, headers) is unchanged. A runtime
**capture mode** selects between the new filtered path and today's direct
path.

Design plan and decision record: `.cache/rfdc-4096msps-decim4-plan.md` (local).
IP: `boards/ip/decim4_iq_1.0/` (see its README for files and checks).

## Signal path

```
            ADC        RFDC (hard)                     fabric (decim4_iq)              unchanged
RF in --> 4096 MSPS -> NCO, FIR4, FIR3, FIR2, FIR1a ->  FIR2 -> FIR1a           ->  combiner -> subset -> adc_to_udp
                       16x, 256 MSPS I/Q              256 -> 128 -> 64 MSPS
                       8 samples per 32 MHz clock      2 samples per 32 MHz clock
```

One `decim4_iq` per channel sits between the RFDC's I and Q master ports and
the channel's combiner: D = m00/m01 and C = m02/m03 on tile 0, B = m20/m21
and A = m22/m23 on tile 2.

## Capture modes

| | `filtered` (default) | `direct` |
|---|---|---|
| ADC sample rate | 4096 MSPS | 1024 MSPS |
| RFDC | 16x, 8 read words per clock, clock divider code 5 | 16x, 2 read words per clock, divider code 3 |
| Fabric | FIR2 + FIR1a, 4x, 17-beat start flush | lanes 0-1 passed straight through |
| Output | 64 MSPS I/Q, 2 samples per 32 MHz clock | same |
| Synced start latency | 37 ADC clocks | 11 ADC clocks |
| ADC noise density (measured) | about -157 dBFS/Hz | about -153 dBFS/Hz |

The RFDC tile clock is 32 MHz in both modes, so nothing downstream changes.
The bitstream's nominal RFDC configuration is the filtered mode; software
switches modes at runtime (`--capture-mode`, MQTT `set capture_mode`, see
`docs/start_capture_icd.md`). The switch takes about 0.5 s and is refused
while RX is running.

Mode-change sequence (software, `apply_capture_mode`): streams held in
reset; per ADC tile FIFO off, `DynamicPLLConfig`, read words, clock divider;
the decimator mode bit; the NCOs retuned for the new rate (which restarts the
FIFOs); FIFO flags cleared; then PLL lock, divider, read words, the
decimators' mode and the FIFO overflow flags are read back and checked.

## Filter design

The fabric filter is AMD's own 4x pair, FIR2 then FIR1a, with the PG269 v2.4
Gen 3 coefficients unchanged. These are the two stages that set the passband
edge and the alias protection of today's 64 MSPS output; in filtered mode
they run at the same rates as in today's chain, after the RFDC's own 16x.

| Stage | Taps | Coefficients (first half, outer tap first; centre) | DC gain |
|---|---|---|---|
| FIR2 | 23 | -12, 0, 84, 0, -337, 0, 1008, 0, -2693, 0, 10142; centre 16384 | 2^15 |
| FIR1a | 59 | 5, 0, -17, 0, 44, 0, -96, 0, 187, 0, -335, 0, 565, 0, -906, 0, 1401, 0, -2112, 0, 3145, 0, -4723, 0, 7415, 0, -13331, 0, 41526; centre 65536 | 2^17 |

Both are half-band filters, symmetric, with the centre tap 0.5: the HDL uses
6 and 15 symmetric pairs (pre-add, then multiply) plus a shift for the
centre. The coefficient include `hdl/decim4_iq_coefs.vh` is generated from
the Python model, which is the single source.

**Structure.** Fully parallel at the 32 MHz tile clock: each clock one beat
of 8 input samples (lane 0 earliest) gives 4 FIR2 outputs and 2 FIR1a outputs.
Output beat n carries the outputs whose newest input sample is lane 2 and
lane 6 of input beat n. 108 DSP48E2 per channel (432 for four), about 780
LUTs and 2,420 registers per channel.

**Fixed point.** 16-bit input. FIR2 is rounded half to even to 20 bits with 3
fractional bits kept (it never overflows: maximum 359,488 < 2^19). FIR1a is
rounded half to even and saturated to 16 bits. A sticky saturation flag per
channel is readable from software.

**Start flush.** The composite filter spans 139 input samples (17.4 beats).
The history shifts every clock, so after any break in the RFDC stream
(capture start, retune, mode change) an output beat is valid only if it and
the 17 input beats before it were valid. The first 17 beats are withheld,
so only fully settled outputs reach the stream. With output lanes 2/6 the
flush is 17 beats; lanes 0/4 would need 18.

**Latency.** 9 clocks of pipeline. A synced start's first sample comes
17 + 9 = 26 clocks after the RFDC's first valid beat, 37 clocks after the
PPS latch in total. The filter's group delay is 69 input samples
(269.5 ns, 17.25 output samples); with the RFDC's stages the whole filtered
chain is 342 ns, against 290 ns for the direct chain.

![Fabric composite impulse response](img/decim4_impulse.png)

## Predicted response

![Composite response, filtered vs direct](img/decim4_response.png)

| Figure (model) | Filtered | Direct (today) |
|---|---|---|
| Passband ripple, +-25.6 MHz | +0.00027 / -0.00029 dB | +0.00052 / -0.00027 dB |
| Worst alias into the passband | -90.9 dB | -93.4 dB |
| Difference between the two passbands | 0.00025 dB max | |
| Quantization noise of the fabric (vs float) | -98.1 dBFS | |

The filtered chain meets PG269's 89 dB stopband figure; it is 2.5 dB weaker
than today's because FIR4/FIR3 see a wider input band at 4096 MSPS.

## Control and status

AXI GPIO `axi_gpio_decim` at 0xA00E0000:

| Channel | Bits | Meaning |
|---|---|---|
| 1 (out) | 0 | mode: 1 = filtered (boot default), 0 = direct |
| 1 (out) | 1 | saturation clear (level) |
| 2 (in) | 0-3 | mode in use, channels A-D (after synchronization) |
| 2 (in) | 4-7 | sticky saturation, channels A-D |

Status telemetry carries `capture_mode`, `adc_sample_rate_mhz` and
`decimator` (`mode_filtered`, `saturated` per channel); MQTT
`clear_saturation` clears the flags.

## Sample labels

`sample_idx` of a PPS-aligned capture counts samples from the PPS edge:
the offset written at the start is `(t + 1) * f_s + 2 * L`, with `L` = 37
(filtered, synced), 11 (direct, synced) or 22 (legacy gate, both modes).
The first packet then satisfies
`sample_idx - (t + 1) * f_s == 2 * (first_sample_adc_clock - pps_adc_clock)`.
See `docs/start_capture_icd.md`.

## Verification before hardware

| Check | Result |
|---|---|
| Filter design (`model/decim4_model.py --verify`) | coefficients, half-band structure and DC gain; responses as above; bit-exact model vs scipy within 0.56 LSB (bound 0.60); flush 17; group delay 69 |
| Unit simulation (xsim) | bit-exact with the model on impulses in every lane, DC, step, tones, saturation patterns, flush gaps of 1/2/17/18/300 beats, dropouts, bypass and mode changes; 1,282,411 random beats (about 1e7 samples per rail); restart after reset at exactly 17 + 9 clocks |
| Post-synthesis simulation | the same vectors on the synthesized netlist, bit-exact |
| Formal (SymbiYosys) | output valid equals an independent flush/latency reference for every input pattern (k-induction); rounding and saturation correct for every 40-bit input; direct mode an exact bypass |
| Build | timing met (decimators at 31.25 ns with about 20 ns slack); `make validate` 134 checks |

## Hardware results (2026-12-04)

Loopback L1: DAC A into channel A (tile 2), DAC B into channel C (tile 0),
RX and TX at 300 MHz, tone at +5 MHz. B and D were left open. No splitter or
terminators were available.

| Test | Result |
|---|---|
| Tone, both modes | +5.000 MHz, correct sign, spurs <= -65.7 dBc |
| 100 mode switches | all clean, 0.49-0.52 s each, read-back right every time |
| Synced start latency | direct 11 clocks on all ports in 50/50 starts; filtered 37 nominal (variations below) |
| Legacy start latency | 21 or 22 clocks, both modes (known gate jitter) |
| Transition band | follows the model from 0 to -76 dB (at 38 MHz) within 1.6 dB |
| Cross-tile alignment | 3/48 starts skewed by one clock in each mode (KB-1 rate); no regression |
| 30-minute filtered soak, 4 streams | no sample slips in 19-31 million packets per port, no saturation |
| Noise and spurs (open inputs) | filtered 4 dB lower noise density; no new spurs |
| Alias rejection (TX DAC at 983.04 MSPS) | filtered: every point <= -91.7 dBc; where above the floor it matches the model within 3 dB |
| Alias rejection (tinySA) | filtered: nothing above the -90 dBc floor at 39-128 MHz; direct (old and new images): -53.6 dBc worst, from ADC fs/8 interleaving spurs |
| Passband, filtered vs direct (TX DAC at 983.04 MSPS) | 0.010-0.024 dB rms difference, within the 0.017-0.018 dB repeatability of direct mode against itself |

### Transition band

The measured roll-off matches the model's shape at every point, in both
modes and on both tiles. The scatter (up to 1.6 dB) is the loopback's own
level variation, the same as in the passband.

![Transition band, measured vs model](img/decim4_h4_transition.png)

### Alias rejection

Tones were stepped from 40 to 125 MHz either side of the RX NCO, where the
model predicts -94 to -140 dB of rejection, and the output was measured at
the predicted alias frequency `((offset + 32) mod 64) - 32` MHz with
65536-point FFTs (977 Hz bins).

![Alias rejection at both TX DAC rates](img/decim4_h3_alias.png)

- **TX DAC at 1024 MSPS (left, inconclusive).** The function generator runs
  at 64 MSPS, so the DAC's own interpolation images lie at
  f_tx +- k * 64 MHz: exactly the RF frequencies the receive aliases map to,
  at about the DAC's -89 dB interpolation rejection. Filtered mode read
  -87 to -103 dBc.
- **TX DAC at 983.04 MSPS (right, `set tx_dac_rate 983.04`).** The images
  move to f_tx +- k * 61.44 MHz, 2.56 * k MHz away from the aliases.
  - Filtered mode: every point is at or below -91.7 dBc, most at the
    measurement floor (about -104 dBc).
  - At +-105 and +-115 MHz, where the model's rejection is weakest (-94.0
    and -95.3 dB), the alias rises above the floor and measures -91.7 to
    -96.1 dBc: the fabric filter's rejection, measured directly, within
    about 3 dB of the model.
  - Direct mode (today's chain) reads -50 to -97 dBc, worst near +-105 to
    125 MHz, well above its own model (-96 to -141 dB). The RFDC filters are
    the same in both chains, so this points to other products of the test
    signal folding into the band at 1024 MSPS. The exact paths are not
    identified. At 4096 MSPS (filtered mode) they do not appear.

### Passband through the loopback

![Passband at both TX DAC rates](img/decim4_h2_passband.png)

- **TX DAC at 1024 MSPS (left).** The level varied by 1.3-2.5 dB and repeated
  runs differed by up to 3.6 dB. The ADC sampled at an exact multiple of the
  DAC rate (1024 = 1 x 1024, 4096 = 4 x 1024), so DAC images folded onto the
  tone with a phase that changed at every PLL relock.
- **TX DAC at 983.04 MSPS (right).** Filtered, direct and a repeated direct
  run agree within about 0.03 dB at every offset except +20 MHz; the
  -0.15 to +0.04 dB slope is the analog and DAC response.
  - Filtered minus direct: 0.010 dB rms (A) and 0.024 dB rms (C).
  - Direct against itself: 0.017 and 0.018 dB rms.
  - The model predicts a 0.00025 dB difference, below what the loopback can
    resolve.
  - At +20 MHz direct mode reads up to +0.95 dB high in three of four runs: a
    spur within about 5 kHz of the tone, adding with a varying phase. It is
    seen only at 1024 MSPS and is not identified. Filtered mode is clean.

### Start of a capture

![First samples of a synced start, direct vs filtered](img/decim4_packet0.png)

In filtered mode the first packet fits the continuous tone from sample 2: the
flush leaves no transient. In both modes samples 0-1 of packet 0 are zero,
and in direct mode samples 2-15 come from a different time. The 2026-12-02
image (before this change) behaves exactly like direct mode, so this is
pre-existing: see KB-4 in `docs/known_bugs.md`.

### Cross-tile alignment

DAC A and DAC B run continuously at the same frequency, so the phase between
channels A (tile 2) and C (tile 0) at equal `sample_idx` is fixed within a PLL
lock; a one-clock shift of one tile shows as a +-56.25 deg jump at 5 MHz.

![Cross-tile phase per start](img/decim4_h7_crosstile.png)

Both modes skew in 3 of 48 starts, the KB-1 rate. On this image each skew is
also visible in the headers (the shifted tile's start latency differs by one
clock), so receivers can detect it with the label check above. Separately,
filtered starts sometimes read 36 clocks on all four ports: the PPS was
latched one clock later, and the data did not move. Once in about 90
filtered starts a tile shifted by one 256 MSPS sample (3.9 ns, 7 deg); that
is not visible in the headers and needs more starts on a split source to
quantify.

### Not tested

- Same-tile channel match: needs a splitter. Both channels use
  bit-identical filters (simulation).
- Absolute delay from the PPS edge: the TX function generator cannot start
  on PPS.
- Saturation: the DAC (8191 bins, about -13 dBFS at the ADC) cannot reach
  ADC full scale. Saturation is proved formally and simulated.

## Characterization with an independent source (tinySA)

A tinySA ULTRA+ (ZS407) generator into ADC channel A, controlled from the
capture host over USB. Only channel A streams, so every packet arrives (no
host drops). The source is not locked to the board's reference, so none of
the loopback's coherent-image effects apply. RX at 300 MHz unless noted.

| Test | Filtered | Direct | Notes |
|---|---|---|---|
| F1 passband, +-25 MHz, 1 MHz steps | filtered minus direct 0.026 dB rms (RX 300), 0.071 dB rms (RX 700, one 0.49 dB edge point) | | model difference 0.0003 dB; the common 0.2 dB sawtooth is the tinySA's level steps |
| F2 transition band, 24-40 MHz, 0.5 MHz steps | 0.30 dB rms from the model, 1.5 dB max (down to -60 dB) | 0.35 dB rms, 1.5 dB max | |
| F3 alias rejection, 39-200 MHz | no alias above the measurement floor (about -90 dBc) at 39-128 MHz | -53.6 to -86 dBc; the same on the 2026-12-02 image | below |
| F4 linearity, -71 to -21 dBm | slope 0.998, within 0.37 dB of a line | slope 1.005, within 0.30 dB | gain -12.0 dBFS per dBm (0 dBFS is about +12 dBm); the tinySA clamps near -18.5 dBm |
| F5 noise, tinySA output off | -157.9 dBFS/Hz | -153.4 dBFS/Hz | filtered 4.5 dB lower |

![Passband, independent source](img/decim4_tsa_passband.png)

![Transition band, independent source](img/decim4_tsa_transition.png)

![Linearity](img/decim4_tsa_linearity.png)

### Alias rejection with the independent source

![Alias rejection, independent source](img/decim4_tsa_alias.png)

The tinySA's low-output mode tops out near -18.5 dBm, so the floor here is
about -90 dBc (the 983.04 MSPS DAC test above reached -104 dBc).

**Filtered mode.** Every point from 39 to 128 MHz is at the floor. The
three points above it (+180, -140 and -180 MHz) are the tinySA's own
harmonics, for example 2 x 160 MHz landing at +20 MHz, not aliases.

**Direct mode** (today's path) reaches -53.6 dBc at -127 MHz, and -60 to
-65 dBc for tones 101-127 MHz above the NCO. That is 30-60 dB worse than the
PG269 coefficients predict.

- The 2026-12-02 image, before this change, measures the same. Point by
  point the new image is 0.1 dB from it (median), so this is pre-existing,
  not a regression.
- It is not the decimation filters. The strong points are exactly the
  tones whose k * 128 MHz +- f products fall inside the output band:

  | Offset | Tone | Product | Lands at |
  |---|---|---|---|
  | +101 MHz | 401 MHz | 401 - 128 = 273 MHz | -27 MHz |
  | -127 MHz | 173 MHz | 173 + 128 = 301 MHz | +1 MHz |
  | +180 MHz | 480 MHz | 6 x 128 - 480 = 288 MHz | -12 MHz |

  This is the pattern of ADC interleaving spurs at multiples of fs/8
  (128 MHz at 1024 MSPS). Because 128 MHz is a multiple of the 64 MSPS
  output rate, those spurs land exactly on the alias frequencies, inside
  the passband, where no decimation filter can remove them.
- At 4096 MSPS the same products sit at k * 512 MHz +- f, far outside the
  band. That is why filtered mode is clean.

Filtered mode is 25-35 dB better than direct mode for interferers 95-130 MHz
from the NCO.

## Clocks and the loopback

All converter clocks are exact integer-N multiples of the 491.52 MHz
reference, with fractional mode off (read back from the tiles):

| Converter | Rate | VCO | Output divider |
|---|---|---|---|
| ADC, filtered | 4096 MSPS | 491.52 x 25 = 12288 MHz | 3 |
| ADC, direct | 1024 MSPS | 12288 MHz | 12 |
| DAC (default) | 1024 MSPS | 12288 MHz | 12 |
| DAC (test rate) | 983.04 MSPS | 491.52 x 24 = 11796.48 MHz | 12 |

The 32 MHz fabric clocks are exact divisions as well. None of this is a
problem for normal operation.

What limited the first loopback tests is a different relationship: the ADC
rate was an exact multiple of the DAC rate, and both come from one
reference. So the DAC's images, and its 64 MSPS interpolation images, landed
exactly on the tone and on the receive aliases. In normal reception there is
no DAC in the path, so this is only a test-setup effect. The test rate of
983.04 MSPS breaks the relationship.

## TX DAC rate for loopback tests

`set tx_dac_rate 983.04` (MQTT, TX stopped) or `--tx-dac-rate-mhz 983.04` at
startup. The default stays 1024 MSPS, and with the default nothing changes:
the same DAC rate, NCO setup and function-generator registers as before.

At 983.04 MSPS:
- the DAC tiles are reprogrammed with `DynamicPLLConfig`, and their PLL
  lock is checked;
- the fabric clock runs at 30.72 MHz (the divider is unchanged), so the
  function generator runs at 61.44 MSPS;
- the generator's frequency register is scaled by 1024 / 983.04, so the
  tone stays where it is set;
- the TX offset limit becomes +-30.72 MHz;
- no bitstream change is needed.

An external signal generator is the alternative.

## Known issues

- **KB-1:** synced starts can skew the two ADC tiles by one clock (both
  modes; on this image visible in the headers).
- **KB-4:** packet 0 of a PPS-aligned start begins with 2 zero samples, and
  in direct mode 14 stale samples.
- The one-RFDC-sample tile shift in filtered mode (above), seen once.

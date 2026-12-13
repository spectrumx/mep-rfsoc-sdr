# 4x decimation filter stage: test results

Verification and hardware results for the `decim4_iq` filter stage. The
design is described in [the filter design document](../design/decim4_filter.md),
and the receive chain's wider performance in
[the receive performance report](rx_performance.md). Terms such as dBc and
SFDR are defined at the end of that report.

## Verification before hardware

Before the design reached a board, a Python model of the filter served as
the reference for everything else. The checks below compare the model with
an independent floating-point implementation, then compare the HDL against
the model bit for bit.

| Check | Result |
|---|---|
| Filter design (`model/decim4_model.py --verify`) | coefficients, half-band structure and DC gain correct; responses as in the design document; bit-exact model within 0.56 LSB of scipy (bound 0.60); flush 17 beats; group delay 69 samples |
| Unit simulation (xsim) | bit-exact with the model on impulses in every lane, DC, a step, tones, saturation patterns, flush gaps of 1, 2, 17, 18 and 300 beats, dropouts, bypass and mode changes, and 1,282,411 random beats (about 10 million samples per rail); restart after reset at exactly 17 + 9 clocks |
| Post-synthesis simulation | the same vectors on the synthesized netlist, bit-exact |
| Formal proofs (SymbiYosys) | output-valid timing equals an independent flush and latency reference for every input pattern; rounding and saturation correct for every 40-bit input; direct mode an exact bypass |
| Build | timing met (the decimators have about 20 ns of slack at 31.25 ns); `make validate` passes with no failures |

## Loopback tests with the board's own DAC

The first hardware tests used the board itself as the signal source. DAC
output A was cabled to ADC input A (tile 2) and DAC output B to input C
(tile 0); inputs B and D were left open. The receiver and transmitter were
both tuned to 300 MHz, with the test tone 5 MHz above the centre.

| Test | Result |
|---|---|
| Tone in both modes | at +5.000 MHz with the correct sign; spurs at or below -65.7 dBc |
| 100 mode switches | all clean, 0.49-0.52 s each, read-back correct every time |
| Synced start latency | direct mode 11 clocks on all inputs in 50 of 50 starts; filtered mode 37 nominal, with variations described below |
| Legacy start latency | 21 or 22 clocks in both modes (the known jitter of that gate) |
| Transition band | follows the model from 0 to -76 dB (at 38 MHz) within 1.6 dB |
| Cross-tile alignment | 3 of 48 starts skewed by one clock in each mode, the rate this image's PPS release gave; no change from the earlier image |
| 30-minute soak, 4 streams, filtered | no sample slips in 19-31 million packets per input; no saturation |
| Noise and spurs on the open inputs | filtered mode 4 dB lower noise density; no new spurs |
| Alias rejection, DAC at 983.04 MSPS | filtered mode at or below -91.7 dBc at every point; where above the floor, within 3 dB of the model |
| Passband, filtered against direct, DAC at 983.04 MSPS | 0.010-0.024 dB rms apart, inside direct mode's own run-to-run spread of 0.017-0.018 dB |

### Why the DAC needed a different sample rate

Every converter clock on the board derives from the same 491.52 MHz
reference, and by default the ADC runs at exactly 1 or 4 times the DAC's
rate. A DAC produces copies (images) of its output at multiples of its
sample rate, and its 64 MSPS internal generator produces further images 64
MHz apart. With the rates locked together, those images land exactly on
the test tone and on the frequencies where the receiver's aliases would
appear. They cannot be separated from what is being measured, and their
phase changes each time the PLLs relock, so the level wanders by several
dB.

Moving the DAC to 983.04 MSPS breaks the relationship. Its images then fall
2.56 MHz times k away from the aliases, where a fine FFT resolves them, and
nothing folds onto the tone. Normal reception has no DAC in the path, so
this affects only loopback testing. The rate is an opt-in setting
(`set tx_dac_rate`), not the default.

### Transition band

**What was tested.** A tone was stepped through the region where the
filter goes from passing to rejecting, 24 to 40 MHz either side of the
centre, and its level in the output was compared with the model.

**How to read the plot.** The line is the model's response; the markers
are measurements in both modes and on both tiles. Points on the line mean
the hardware filter has the designed shape.

![Transition band, measured against the model](../img/decim4_h4_transition.png)

The measured roll-off follows the model at every point, in both modes and
on both tiles. The scatter of up to 1.6 dB is the loopback's own level
variation, the same as in its passband.

### Alias rejection

**What was tested.** Tones were placed 40 to 125 MHz from the centre,
outside the output band, where the model predicts -94 to -140 dB of
rejection. The output was measured at the frequency each tone would alias
to, `((offset + 32) mod 64) - 32` MHz, using 65536-point FFTs (977 Hz per
bin).

**How to read the plot.** The lines are the model's rejection; markers are
measurements; the gray dashes are the measurement floor. The left panel
uses the DAC at its default rate, the right panel at 983.04 MSPS. A point
on the floor means no alias could be detected.

![Alias rejection at both DAC rates](../img/decim4_h3_alias.png)

At the default DAC rate the test is inconclusive: the DAC's own images,
about 89 dB below its tone, sit exactly where the aliases would be, and
filtered mode reads -87 to -103 dBc. At 983.04 MSPS every filtered-mode
point is at or below -91.7 dBc, most of them at the floor (about -104 dBc).
Near 105 and 115 MHz, where the model's rejection is weakest (-94.0 and
-95.3 dB), the alias rises just above the floor and measures -91.7 to
-96.1 dBc. That is the fabric filter's rejection measured directly, within
about 3 dB of the model.

Direct mode reads -50 to -97 dBc, worst near 105 to 125 MHz and well above
its own model. The same RFDC filters run in both modes, so this is not a
filter weakness; the independent-source tests below trace it to the ADC.

### Passband

**What was tested.** The tone was stepped across the passband, +-25 MHz,
in both modes, with a second direct-mode run to measure repeatability.

**How to read the plot.** Each curve is a level relative to the tone at
+5 MHz. The left panel uses the DAC at its default rate, the right panel
at 983.04 MSPS; the two have different scales.

![Passband at both DAC rates](../img/decim4_h2_passband.png)

At the default rate the level varied by 1.3-2.5 dB and repeated runs
differed by up to 3.6 dB, the image folding described above. At 983.04
MSPS filtered mode, direct mode and the repeat agree within about 0.03 dB
at every offset except +20 MHz, and the gentle -0.15 to +0.04 dB slope is
the analog and DAC response. Filtered and direct differ by 0.010 dB rms on
input A and 0.024 dB rms on C, no more than direct mode differs from itself
(0.017 and 0.018 dB). The model predicts 0.00025 dB, far below what the
loopback can resolve. At +20 MHz direct mode reads up to 0.95 dB high in
three of four runs, from a spur within about 5 kHz of the tone that is seen
only at 1024 MSPS and is not identified.

### Start of a capture

**What was tested.** For captures started on a PPS edge, the first samples
of the first packet were compared with a continuous fit of the tone.

**How to read the plot.** The line is the continuous tone; the dots are
the first 40 samples as delivered. Dots on the line are good samples. The
gray band marks samples 0-1; the red band marks samples 2-15 in direct mode.

![First samples of a synced start, direct and filtered](../img/decim4_packet0.png)

In filtered mode the first packet fits the continuous tone from sample 2
on: the flush leaves no transient. In both modes samples 0 and 1 of the
first packet are zero, and in direct mode samples 2 to 15 come from a
different moment. The 1024 MSPS image without the filter behaves exactly
like direct mode, so the problem does not come from the filter; it is tracked as KB-4 in
[known bugs](../known_bugs.md).

### Cross-tile alignment

**What was tested.** DAC A and DAC B run continuously at the same
frequency, so the phase between inputs A (tile 2) and C (tile 0) at equal
sample labels stays fixed while the PLLs stay locked. Synced starts were
repeated across several relocks.

**How to read the plot.** Each point is one start, grouped by lock, as the
phase change from that lock's usual value. A jump of +-56.25 degrees at
5 MHz means one tile's samples moved by one ADC clock (2 samples).

![Cross-tile phase per start](../img/decim4_h7_crosstile.png)

Both modes skewed in 3 of 48 starts, the rate this image's PPS release gave. On
this image each skew also shows in the packet headers, because the shifted
tile's start latency differs by one clock, so a receiver can detect it with
the label check in the design document. Separately, filtered starts
sometimes read 36 clocks on all four inputs: the PPS was latched one clock
later and the data did not move. Once in about 90 filtered starts a tile
shifted by one 256 MSPS sample (3.9 ns, 7 degrees), which the headers
cannot show; quantifying it needs more starts with one source split into
two inputs.

### Not tested

Matching between the two inputs of one tile needs a signal splitter, which
was not available; both inputs run bit-identical filters in simulation. The
absolute delay from a PPS edge to the output needs a transmitter that can
start on PPS, which the built-in generator cannot. Saturation needs a
signal near ADC full scale, which the DAC (about -13 dBFS at the ADC at its
maximum) cannot reach; the saturation logic is proved formally and
simulated instead.

## Tests with an independent signal generator

**What was tested.** A tinySA ULTRA+ (ZS407) signal generator, controlled
over USB, was cabled to input A, with only that input streaming so every
packet arrived. Its clock is independent of the board's, so none of the
loopback's image effects apply. The receiver was tuned to 300 MHz unless
noted. The transition band and alias rejection were remeasured more densely
in the overnight run of 2026-12-05 (see
[the receive performance report](rx_performance.md)); the table and plots
below use that run for those two tests.

| Test | Filtered | Direct | Notes |
|---|---|---|---|
| Passband, +-25 MHz in 1 MHz steps | filtered minus direct 0.026 dB rms at 300 MHz, 0.071 dB rms at 700 MHz (one 0.49 dB edge point) | | model difference 0.0003 dB; the 0.2 dB sawtooth common to both modes is the generator's level stepping |
| Transition band, 24-40 MHz in 0.25 MHz steps, both sides | 0.20 dB rms from the model's shape, down to -60 dB | 0.20 dB rms | after aligning each side's level; the filtered pass's lower side read 0.7 dB low overall, a source level offset |
| Alias rejection, 39-200 MHz in 1 MHz steps, both sides | worst -70.9 dBc; 46 of 180 points from 39 to 128 MHz above the floor (about -91 dBc), none from the filter | worst -52.6 dBc; the same on the earlier image | below |
| Linearity, -71 to -21 dBm | slope 0.998, within 0.37 dB of a straight line | slope 1.005, within 0.30 dB | gain -12.0 dBFS per dBm, so 0 dBFS is about +12 dBm; the generator's clean output stops near -18.5 dBm |
| Noise, generator output off | -157.9 dBFS/Hz | -153.4 dBFS/Hz | filtered mode 4.5 dB lower |

**How to read the plots.** The passband plot shows each mode's level
across the band (left) and their difference with the model's predicted
difference (right). The transition plot compares the measured roll-off with
the model. The linearity plot shows the output level against the
generator's level; a straight line of slope one is ideal, and the dotted
lines are the noise in the same bandwidth.

![Passband with an independent source](../img/decim4_tsa_passband.png)

![Transition band with an independent source](../img/decim4_tsa_transition.png)

![Linearity](../img/decim4_tsa_linearity.png)

### Alias rejection with the independent source

**How to read the plot.** The black lines are the model's alias rejection
for each mode. The markers are measurements against the tone's distance
from the centre: circles for tones above the centre, squares for tones
below it, filled for filtered mode and open for direct mode; green
triangles are direct mode on the 1024 MSPS image without the filter. Points
that sit in a flat band near -90 dBc are at the measurement floor: the
generator's clean output tops out near -18.5 dBm, so the floor here is
higher than the 983.04 MSPS loopback test's -104 dBc.

![Alias rejection with an independent source](../img/decim4_tsa_alias.png)

In filtered mode most points from 39 to 128 MHz are at the floor. The 46
that rise above it are all present at the same or a higher level in direct
mode, so they are not the decimation filter, whose modelled rejection there
is -94 to -140 dB. The two strongest, for tones 76 and 108 MHz below the
centre (-70.9 and -77.1 dBc), also appear with the board's DAC as the
source on input C (-84 and -78 dBc): they land at 512 MHz - f, the pattern
of interleaving spurs of the 4096 MSPS converter. Most of the others are
absent with the DAC as the source and are most likely the generator's own
spurs. The first tinySA test used coarser steps that did not include
these offsets.

Direct mode reaches -53.6 dBc for a tone 127 MHz below the centre, and -60
to -65 dBc for tones 101 to 127 MHz above it, 30-60 dB worse than the
filter coefficients predict. The image from before the 4.096 GSPS work
measures the same, point for point within 0.1 dB (median), so this is not a
regression. Nor is it the decimation filters: the strong points are exactly
the tones whose products at k x 128 MHz +- f fall inside the output band.

| Offset | Tone | Product | Lands at |
|---|---|---|---|
| +101 MHz | 401 MHz | 401 - 128 = 273 MHz | -27 MHz |
| -127 MHz | 173 MHz | 173 + 128 = 301 MHz | +1 MHz |
| +180 MHz | 480 MHz | 6 x 128 - 480 = 288 MHz | -12 MHz |

That is the pattern of interleaving spurs from the ADC's sub-converters at
multiples of one eighth of the sample rate (128 MHz at 1024 MSPS). Because
128 MHz is a multiple of the 64 MSPS output rate, those spurs land exactly
on the alias frequencies, inside the passband, where no decimation filter
can remove them. At 4096 MSPS the same products sit at k x 512 MHz +- f,
far outside the band for most inputs; where they do land in the band they
are 30-50 dB weaker than direct mode's (see the interleaving section of
[the receive performance report](rx_performance.md)). For interferers 95 to
130 MHz from the centre, filtered mode is 25-35 dB better than direct
mode.

## Known issues

Two issues concerned starts in either mode on this image. A synced start
could skew the two ADC tiles by one clock (the skew showed in the headers);
the per-tile PPS edge detection in `pps_sync_ctrl` has since removed it.
KB-4: the first packet of a PPS-aligned start begins with 2
zero samples, followed in direct mode by 14 stale samples. A third, the
one-RFDC-sample tile shift in filtered mode, has been seen once and is not
yet quantified. Details are in [known bugs](../known_bugs.md).

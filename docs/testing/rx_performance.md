# Receive performance, 100 MHz to 7 GHz

This report gives the measured performance of the receive chain of the
RFSoC 4x2 SDR image, in both of its capture modes, from 100 MHz to 7 GHz.
The 4x decimation filter that the image adds is described in
[the filter design document](../design/decim4_filter.md) and tested in
[the filter test report](decim4_filter_tests.md). Terms are defined at the
end. The measurements were made on 2026-12-05 with the 4.096 GSPS image
(bitstream `d27f0c31...`), in an unattended run of 5.3 hours and 9,869
measurements. The loopback test L1, 3,058 measurements, was made on
2026-12-06 on the image that adds the transmit interpolator (bitstream
`82e74ef9...`), whose receive chain is unchanged, with the DAC's output
mode chosen per carrier as described in
[the interpolation filter design](../design/interp4_filter.md#output-mode);
its transmit side is described in the
[transmit performance report](tx_performance.md).

## Introduction

The RFSoC 4x2 is a development board, made by Real Digital, built around
an AMD Zynq UltraScale+ RFSoC (XCZU48DR). An RFSoC, or radio-frequency
system-on-chip, places three kinds of hardware on a single die: RF data
converters fast enough to sample radio signals directly, a programmable
FPGA fabric, and a multi-core Arm processor running Linux. In a
conventional receiver, analog mixers and local oscillators move a signal
to a low frequency before a slower converter digitizes it. Here the
converters digitize the RF signal itself, the FPGA fabric connected to
them on-chip performs the remaining signal processing, and the processor
handles configuration and control.

| Board feature | Specification |
|---|---|
| ADC inputs | 4 (SMA), 14-bit, up to 5 GSPS; in two tiles: tile 2 serves inputs A and B, tile 0 serves C and D |
| DAC outputs | 2 (SMA) |
| Digital front end (RFDC) | per input: a numerically controlled oscillator (NCO) and mixer, then decimation filters |
| Network | 10 Gb Ethernet, implemented in the FPGA |

The ADCs sample the RF signal directly, with no analog mixer in front of
them. In the chip's RF Data Converter block (RFDC), a digital oscillator
(NCO) and mixer shift the chosen centre frequency down to 0 Hz, and a chain
of decimation filters keeps only a narrow band around it while lowering the
sample rate.

For each of the four inputs, the FPGA image turns this into a stream of
complex (I/Q) samples at 64 million samples per second, covering about
+-25.6 MHz around a tunable centre frequency. It sends the stream as UDP
packets over the 10 Gb link to a recording computer, with sample
timestamps tied to absolute time by a pulse-per-second (PPS) input. The
two DAC outputs carry a built-in test-tone generator. The image has two
capture modes, selectable while it runs; both deliver the same stream, so
a recording computer sees no difference except in the performance measured
here.

| | filtered (default) | direct |
|---|---|---|
| ADC sample rate | 4096 MSPS | 1024 MSPS |
| Decimation | 16x in the RFDC, then 4x in the FPGA (`decim4_iq`) | 16x in the RFDC |
| Output | 64 MSPS I/Q | 64 MSPS I/Q |
| Use | general use: lower noise, better spur and alias behaviour | captures that must start with the least delay after a PPS edge |

## Setup

```mermaid
flowchart LR
    loop(["loopback<br/>SMA cable"])
    tsa["tinySA ULTRA+<br/>signal generator<br/>(USB from the<br/>test computer)"]
    subgraph board["RFSoC 4x2 board"]
        dacB["DAC B"]
        adcA["ADC A"]
        adcC["ADC C"]
        eth["Ethernet"]
        qsfp["QSFP28<br/>10 GbE"]
    end
    pc["Test computer"]
    loop ---- dacB
    loop ---> adcC
    tsa -- "SMA cable" --> adcA
    adcA ~~~ eth
    adcC ~~~ qsfp
    eth <-- "control (MQTT)" --> pc
    qsfp -- "samples" --> pc
```

The diagram shows the bench. As on the board, the RF connectors are on its
left edge and the network ports on its right. The signal generator feeds ADC
input A through a coaxial cable. A second cable runs outside the board from
DAC output B back to ADC input C, so the board can also test itself with its
own test tones. A test computer runs every measurement automatically: it
sets the signal generator over USB, tunes the board with MQTT commands over
Ethernet, and analyses the samples the board streams back over 10 Gb
Ethernet. Only one input streams at a time, so the computer receives every
packet. Spectra are averaged FFTs of 65536 or 131072 points (977 or 488 Hz
per bin) with a Blackman-Harris window, and a tone's level is the power
summed over the few bins it occupies. Every point is measured in both
capture modes.

The main source is a tinySA ULTRA+ (ZS407) signal generator. Its clock is
independent of the board's, so its spurs never line up with the board's
own sampling products, as they do when the board tests itself through its
DAC. Its output has two modes, and they differ in what can be trusted.

| Generator range | Output mode | Level | Spurs |
|---|---|---|---|
| Up to 800 MHz | low-output | accurate up to about -18.5 dBm; a higher request gives -18.5 dBm, repeatably | clean; used for all spur measurements |
| Above 800 MHz | normal | repeatable at -20 dBm (the two modes' passes agree within 0.1 dB); requests above about -20 dBm are not repeatable | carries its own spurs and harmonics |

Absolute levels rest on the generator's level setting, with cable loss not
removed, so gain and noise figure are good to about +-2 dB, and above
800 MHz they also include the generator's uncalibrated level. Comparisons
between modes, or between nearby frequencies, are much more precise.

| Test | What |
|---|---|
| R1 | A -20 dBm tone at 11 offsets from -25 to +25 MHz around 139 centre frequencies (every 50 MHz from 100 MHz to 7 GHz): output frequency and sign, gain, mirror, spurs |
| R2 | At the same centres, no input signal (generator off): noise density and an approximate noise figure |
| R3 | For 70 centres (every 100 MHz), every other input up to 7 GHz that the ADC lands on the tuned signal |
| R4 | Leakage maps: the whole output spectrum for each input frequency, at a 300 MHz centre (inputs 10-800 MHz in 1 MHz steps) and a 1090 MHz centre (10-2200 MHz in 4 MHz steps) |
| L1 | Loopback: DAC B into input C, with the DAC at 3932.16 MSPS, on R1's grid of 11 offsets around 139 centre frequencies from 100 MHz to 7 GHz: output frequency and sign, level, mirror, spurs |
| L2 | Loopback leakage map at a 300 MHz centre, DAC tone 10-900 MHz in 2 MHz steps (previous transmit chain) |
| L3 | The DAC's own products (images, harmonics, interpolation images), measured by retuning the receiver to each (previous transmit chain) |
| P | A pilot tone on both inputs every 30 minutes, to track drift |

The decimation filter's transition band and alias rejection were measured
in the same run; they are reported with the
[filter test results](decim4_filter_tests.md).

## Summary

The receiver tunes correctly everywhere tested: at all 1,529 tone
frequencies in each mode, from 75 MHz to 7.025 GHz, the tone appeared at
its expected output frequency with the correct sign. The gain is the same
in both modes, since one ADC and front end serve both. It stays between
-11 and -13 dB per dBm up to 2.7 GHz, where a second estimate from the
DAC loopback agrees within about 1 dB. Above that the generator shows it
falling, to about -16 dB at 5 GHz and -23 dB at 7 GHz, but the loopback
estimate stays near -10 to -14 dB up to 5.3 GHz and falls only to about
-17 dB at 7 GHz. Neither source is calibrated there, so the gain is known
only to about 4 dB from 2.7 to 5.3 GHz and about 7 dB from 5.3 to 7 GHz.

Filtered mode has about 5 dB less noise at every frequency: its
approximate noise figure is 27-28 dB up to 2.5 GHz, against 31.5-33 dB in
direct mode. It has 1-3 fold frequencies below 7 GHz for any centre, usually
more than 1 GHz away, where direct mode has 11-13, typically within about
270 MHz. Both modes need an external band-pass filter in real use, and
filtered mode makes that filter much easier to build.

In filtered mode, no input between 10 MHz and 2.2 GHz produced anything in
the output stronger than -70 dBc that direct mode did not also show at the
same level; the stronger responses in the maps are the generator's own
spurs. Direct mode shows hundreds of responses of its own, up to about
-34 dBc, from the converter's interleaving and from folding at 1024 MSPS.
On input C these interleaving products are up to 30 dB stronger than on
input A. A few fixed spurs appear whatever the input, the largest at
327.68 MHz (-78 dBFS on input C, -94 dBFS on input A).

Two tuning rules follow: avoid centre frequencies within about 32 MHz of
every 2048 MHz in filtered mode, or of every 512 MHz in direct mode. The
board stayed stable through the run: the loopback pilot moved by less than
0.1 dB in 5 hours.

## Gain across RF (R1, L1)

**What was tested.** The board was tuned to each of 139 centre frequencies
from 100 MHz to 7 GHz, 50 MHz apart. At each one, the generator put a -20
dBm tone at 11 offsets from -25 to +25 MHz, so the tones together cover the
whole range in 5 MHz steps. For each tone, the test computer recorded where
it appeared in the output, how strong it was, how strong its mirror at the
opposite output frequency was, and the largest other signal in the output
band.

For comparison, the board's own DAC B, cabled to input C, played a tone of
fixed amplitude at the same 1,529 frequencies. The DAC ran at 3932.16 MSPS,
its self-test rate, rather than its default of 4096 MSPS. Every image a DAC
makes lies a whole multiple of its sample rate from the tone. At 4096 MSPS
that is also the rate at which filtered mode's ADC samples, so each image
would fold onto exactly the output frequency of the tone, and the receiver
would report the sum of the DAC's images rather than the tone being tested.
At 3932.16 MSPS the folded images land a multiple of 163.84 MHz away from
the tone, outside the output band except near the bottom of the range.
Normal reception has no DAC in the path, so the choice matters only for
loopback tests.

The DAC's output level was measured separately: DAC A, playing at the same
rate and amplitude into the tinySA used as a spectrum analyzer, every
25 MHz up to 7 GHz (test T2 of the
[transmit performance report](tx_performance.md)). The loopback level minus
that output level gives a second estimate of the gain, independent of the
generator, if DAC B puts out the same level as DAC A.

### Gain from the generator and from the loopback

![Gain against input frequency](../img/rxperf_gain.png)

Each dot is one tone, plotted at its input frequency. The gain stays between
-11 and -13 dB per dBm up to 2.7 GHz, so 0 dBFS is reached at about +12 dBm,
then falls to about -16 dB at 5 GHz and -23 dB at 7 GHz. The two modes agree
within 0.1 dB, since one ADC and front end serve both. The 1 dB ripple with
a 100-150 MHz period is typical of reflections between the cable and the
board's input. Above 800 MHz (gray) the generator's level is repeatable but
not calibrated; dotted lines mark the Nyquist-zone edges (blue every 2048
MHz, orange every 512 MHz).

The diamonds are the loopback estimate, at the 416 frequencies per mode
where both the loopback and the analyzer measured, from 75 MHz to 7 GHz.
Up to 2.7 GHz the two estimates agree: the loopback's reads a median
0.9 dB higher, with 90% of points within -0.4 to +1.7 dB of the
generator's, the spread coming from the ripple of the two different
cables. Above 2.7 GHz they part. The loopback estimate stays between -9.6
and -13.9 dB per dBm up to 5.3 GHz and then falls, to about -12.4 dB at
6 GHz and -16.8 dB at 7 GHz, while the generator's falls to about -16 dB at
4.8 GHz, -19 dB at 6 GHz and -23 dB at 7 GHz. The loopback reads a median
2.2 dB higher over 2.7-3.8 GHz, 1.9 dB over 3.8-5.3 GHz (at most 4.6 dB)
and 6.1 dB over 5.3-7 GHz (at most 8.0 dB). Above 2.7 GHz both estimates
rest on readings that are not calibrated, the generator's output level and
the analyzer's input level, and they also use different DACs (A and B),
inputs (A and C) and cables. So above 2.7 GHz the gain, and the noise
figure computed from it in R2, are uncertain by about 4 dB up to 5.3 GHz
and about 7 dB above,
and the receiver may hold its gain to higher frequencies than the generator
suggests. A power meter at the end of each cable would settle it.

### DAC loopback into input C

![Loopback level against tone frequency](../img/rxperf_loopback_gain.png)

Here the level combines the DAC's output and the receiver's gain, so it is
in dBFS rather than per dBm. The two modes agree within 0.21 dB for 95% of
the tones, as they do with the generator. Up to the DAC's sample rate the
tone is the DAC's real output, not an image. Over the DAC's first clean
band, 0-1769 MHz, the level falls by about 4.5 dB, from -13.1 to -17.6
dBFS; the generator plot above shows the receiver within about 1.5 dB over
that range, so most of the fall is the DAC's own roll-off. Through the gap
between the DAC's clean bands, 1769-2163 MHz, the curve continues smoothly,
and over the second band, 2163-3736 MHz, where the DAC uses its mix-mode,
it stays between -17.4 and -19.6 dBFS. The DAC keeps mix-mode through its
sample rate up to 1.5 times it (5898 MHz), so the curve carries on through
3932 MHz without a null, to -23.5 dBFS at 4.5 GHz and -29.4 dBFS at
5.5 GHz, and in normal mode above that falls to -40.5 dBFS at 7 GHz; part
of that fall is the receiver's own gain, which drops by about 7 dB from 5
to 7 GHz. Two direct-mode tones, at 2560 and 5120 MHz, read 1 dB low and
6 dB high. There the tone and its own fold coincide (see
[Tuning limits](#tuning-limits)) and add with a phase that depends on the
source, so they can read high or low; the generator's tones read about
3 dB high there.

### Gain and noise figure by centre frequency

The table collects the generator measurements at a selection of centre
frequencies: the gain, and the approximate noise figure from R2 below.

| Centre (MHz) | gain filtered / direct (dB re dBm) | approx. NF filtered / direct (dB) |
|---|---|---|
| 100 | -11.0 / -10.9 | 27.2 / 31.1 |
| 300 | -11.8 / -12.0 | 27.4 / 31.7 |
| 700 | -12.3 / -12.2 | 28.1 / 32.2 |
| 1100 | -11.9 / -12.0 | 27.5 / 31.8 |
| 1500 | -11.7 / -11.9 | 27.1 / 32.0 |
| 2000 | -11.9 / -11.9 | 27.5 / 32.5 |
| 2500 | -12.2 / -12.2 | 27.2 / 34.0 |
| 3000 | -13.7 / -13.7 | 29.1 / 33.9 |
| 3500 | -14.1 / -14.2 | 29.6 / 34.2 |
| 4000 | -12.5 / -12.6 | 28.4 / 32.6 |
| 4500 | -13.4 / -13.7 | 28.8 / 33.9 |
| 5000 | -16.0 / -16.0 | 31.0 / 36.3 |
| 5500 | -15.8 / -15.7 | 31.3 / 36.6 |
| 6000 | -18.8 / -18.7 | 33.6 / 38.9 |
| 6500 | -20.5 / -20.4 | 35.8 / 40.8 |
| 7000 | -23.4 / -23.3 | 38.6 / 43.5 |

## Sign, mirror and spurs across RF (R1, L1)

Every tone in both tests, 1,529 per mode from each source, appeared at its expected output frequency with the
correct sign.

### Signal generator into input A

**How to read the plot.** The top panel is each tone's mirror relative to
the tone, where more negative is better. The bottom panel is the worst SFDR
among each centre's 11 tones, where higher is better. In the gray region,
above 800 MHz, the generator's own spurs set the SFDR, so the bottom panel
there measures the generator rather than the board. The dotted lines and
gray region are as in the gain plot.

![Mirror and SFDR across RF](../img/rxperf_tone.png)

**What it shows.** The receiver's mixer is digital and makes no mirror of
its own that these tests can see. With the clean source, almost every mirror
reading is just the noise in the few FFT bins measured, typically 1-2 dB
above it, so filtered mode's lower readings (a median -85 dBc against -80
dBc) only restate its lower noise. Below 800 MHz no reading rose more than
13 dB above the noise; the largest, -74 dBc (filtered) and -68 dBc (direct),
are both at a 660 MHz input, present in both modes, so they reach the ADC
from the source. Above 800 MHz the readings that stand out, up to -32 dBc,
are the generator's own spurs at the mirror frequency, and the slow rise
above 3 GHz is the noise growing relative to a weaker tone as the gain
falls. With the clean source, filtered mode's worst SFDR per centre is 39-57
dB, median 46 dB. Direct mode's is 30-36 dB, median 31 dB, from spurs
filtered mode does not show, and falls to 0 dB for centres near 512 MHz,
where a tone's fold lands in the band (see [Tuning limits](#tuning-limits)).

### DAC loopback into input C

![Loopback mirror and SFDR](../img/rxperf_loopback_tone.png)

The panels are as for the generator, with the dotted lines at the DAC's
Nyquist-zone edges. The mirror readings are again mostly the noise: only 12
of 1,390 filtered-mode readings and 33 of 1,390 direct-mode readings stand
more than 6 dB above it (the 139 tones at zero offset, whose mirror is the
tone itself, are left out). Over the DAC's first band, 0-1769 MHz, they
read lower in dBc than with the generator, a median -102 dBc in filtered
mode and -96 dBc in direct mode, only because the DAC tone is about 17 dB
stronger. Above 4 GHz the readings rise in dBc as the tone weakens while
the noise stays the same. The few readings that stand out, up to -43 dBc
at the 6400 MHz centre in filtered mode and -46 dBc at the 1600 MHz centre
in direct mode, are other signals that happen to fall at the mirror
frequency there, not a mirror made by the receiver's digital mixer.

The SFDR here measures the receiver and the DAC together, so it is a lower
bound on the receiver's. Filtered mode's worst SFDR per centre has a median
of 66 dB over 0-1769 MHz (36.1-70.9 dB) and 57 dB over 2163-3736 MHz
(31.7-59.8 dB). The lowest values, 36-46 dB at the 100 and 150 MHz
centres, are the DAC's images at the sample rate and twice it, which
filtered mode's ADC folds to 163.84 MHz and 327.68 MHz minus the tone
frequency, inside the output band only near the bottom of the range. Above
3736 MHz the median falls to 37 dB. It reaches about 0 dB at the 3950 MHz
centre, where the tone's reflection about the DAC's sample rate, as strong
as the tone in mix-mode, falls in the output band, and at the 4100 MHz
centre, filtered mode's own tuning limit near 4096 MHz. Direct mode's SFDR
is lower everywhere, a median of 35 dB over the first band and 29 dB over
the second: it falls to 0 dB at centres near each multiple of
512 MHz, where the tone's own fold lands in the band (see
[Tuning limits](#tuning-limits)), and between them its 1024 MSPS ADC folds
the DAC's other images into the band.

## Noise (R2)

**What was tested.** At each of the 139 centres, with the generator's
output switched off (its port then looks like a 50 ohm termination), the
test computer measured the noise the receiver produces on its own.
Combined with the gain from R1, this gives an approximate noise figure.
The noise density is taken from the median FFT bin, so a few discrete
signals in the band do not inflate it.

**How to read the plot.** The top panel is the noise density in the digital
output, for input A (solid) and for input C with the loopback cable
attached and the DAC off (dashed). The bottom panel is the approximate
noise figure for input A, the receiver's added noise referred to its
input. Lower is better in both.

![Noise density and approximate noise figure](../img/rxperf_noise.png)

**What it shows.** Filtered mode's noise density is -158.7 dBFS/Hz
(median), direct mode's -153.8 dBFS/Hz: 4.9 dB lower. At 4096 MSPS the
ADC's own noise is spread over a 2048 MHz wide band instead of 512 MHz,
and since the decimation keeps only the narrow band of interest, less of
that noise ends up in the output. Input C on the other tile has the same
noise density in filtered mode; its dashed curve carries peaks because it
is measured from the total power, which includes discrete pickup. The
noise figure is flat at 27-28 dB (filtered) and 31.5-33 dB (direct) up to
2.5 GHz, then rises because the gain falls while the noise floor stays
about constant. That rise uses the generator's gain; with the loopback's
gain estimate instead it would be about 2-4 dB smaller up to 5.3 GHz and
about 6-7 dB smaller above (see
[Gain across RF](#gain-across-rf-r1-l1)). Small peaks at 4096 MHz (filtered) and at multiples of
512 MHz (direct) are the tuning limits, where noise from both sides of the
fold point adds.

The captures without a signal also show a few strong discrete signals, at
the same level in both modes and therefore real signals at the input: the
largest is at 1501.6 MHz (-27.5 dBFS), with others at 1907.2, 2003.2 and
3547.6 MHz. The generator stays connected and powered with its output off,
and is the likely source, though this was not confirmed.

## ADC fold images (R3)

**What was tested.** For 70 centre frequencies, every 100 MHz, the test
computer worked out every input frequency up to 7 GHz that the ADC maps
onto the same digital frequency as a signal 5 MHz above the centre. These
depend only on the ADC sample rate, so the two modes have different lists.
The generator then put a tone at each of those frequencies, 1,061 of them,
and the computer measured how much of it appeared in the output.

Only the 117 fold inputs below 800 MHz had a source of known level.
Every one of them appeared at exactly the strength the front-end gain from
R1 predicts for its input frequency, within +-0.6 dB: the sampling gives
fold frequencies no rejection at all. The plot therefore shows, for every
fold, the level predicted from the R1 gain curve, and marks the measured
points.

**How to read the plot.** Each panel is one mode. The horizontal axis is
the centre frequency, the vertical axis an input frequency that lands on
the tuned signal; the black diagonal is the tuned signal itself. Each
square is a fold, coloured by how strong a signal there arrives relative
to the same signal at the tuned frequency: white is equal, red stronger,
blue weaker. Circles mark the folds measured with the clean source. The
fewer squares, and the farther they sit from the diagonal, the easier the
filter in front of the receiver.

![Fold images per centre frequency](../img/rxperf_images.png)

| Centre (MHz) | folds below 7 GHz: filtered / direct | nearest fold, filtered / direct (MHz) | strongest fold, filtered / direct (dB re tuned) |
|---|---|---|---|
| 300 | 2 / 13 | 3791 / 719 | -1.6 / -0.3 |
| 700 | 2 / 13 | 3391 / 319 | -1.3 / +0.1 |
| 1090 | 2 / 12 | 3001 / 953 | -1.9 / +0.6 |
| 1700 | 3 / 13 | 2391 / 1367 | -0.1 / 0.0 |
| 2300 | 3 / 13 | 1791 / 2815 | -0.7 / 0.0 |
| 3000 | 2 / 12 | 1091 / 3139 | +2.0 / +2.5 |
| 4500 | 2 / 13 | 3687 / 4711 | +1.2 / +1.7 |
| 6000 | 3 / 12 | 6283 / 6283 | +6.5 / +7.5 |

**What it shows.** Sampling provides no protection: a signal at any fold
frequency arrives at the same strength as a wanted signal, changed only by
the front end's response at its own frequency. For centres above about
3 GHz, folds from lower frequencies arrive stronger than the tuned signal,
by up to 12 dB at the top of the range, because they pass the front end
with more gain. Across all 70 centres, filtered mode has 1-3 folds below
7 GHz, typically 1,150 MHz from the tuned frequency; direct mode has 11-13,
typically 270 MHz away. For a 1090 MHz centre, a filter in front of the
receiver has to reject 3001 and 5191 MHz in filtered mode, but 12
frequencies including 71 and 953 MHz in direct mode, which calls for a
much sharper filter or for tuning kept inside one Nyquist zone with a
filter made for that zone.

## Tuning limits

The ADC samples a real (not complex) signal, so every input has a mirror
copy reflected about each multiple of half the sample rate. When the centre
frequency sits within about 32 MHz of one of those points, the mirror of a
signal near the centre lands inside the output band.

| Mode | Half the ADC rate | Avoid centre frequencies within about 32 MHz of |
|---|---|---|
| filtered | 2048 MHz | 2048, 4096, 6144 MHz |
| direct | 512 MHz | 512, 1024, 1536, 2048, 2560, ... MHz |

These limits show in every panel of the R1 and R2 plots: the direct-mode
SFDR falls to 0 dB at centres near 512 and 1024 MHz, the nearest fold in
R3 comes within 6 MHz (direct) or 18 MHz (filtered), and the noise rises
by up to 3 dB. Two direct-mode R1 tones at exactly 2560 and 5120 MHz,
where a tone and its own fold coincide, read about 3 dB high and are left
out of the gain plot. Filtered mode has a quarter as many of these limits.

## What leaks into one channel (R4)

**What was tested.** With the receiver held at one centre frequency, the
generator stepped a tone across a wide range of inputs, and the test
computer kept the whole output spectrum for each. Most of those inputs lie
far outside the band the receiver is tuned to, so ideally the output shows
nothing; anything that does appear is a way for an out-of-band signal to
leak in. The centre was 300 MHz with inputs from 10 to 800 MHz in 1 MHz
steps, and 1090 MHz with inputs from 10 to 2200 MHz in 4 MHz steps. The
generator was at its clean maximum of -18.5 dBm below 800 MHz.

**How to read the plot.** Each map is one mode. The horizontal axis is the
input frequency, the vertical axis the output frequency, and the colour
the output level relative to what the same input would give inside the
passband: bright is strong, black is below -100 dB. The diagonal line
through the centre is the passband itself, where the input appears at its
own frequency. Any other line is a leak. A horizontal line is a fixed spur,
present whatever the input. A diagonal or V-shaped line is a product that
moves with the input. A feature at the same place and strength in both
maps comes from the analog side, usually the generator; a feature in one
mode only is made by that mode's sampling.

![Leakage map at a 300 MHz centre](../img/rxperf_leak300.png)

![Leakage map at a 1090 MHz centre](../img/rxperf_leak1090.png)

**What it shows.** In filtered mode the passband line is almost alone. The
faint lines that do appear are at the same strength in direct mode: of the
340 points above -60 dB at the 300 MHz centre, 328 are within 6 dB of
the direct-mode value and none is stronger in filtered mode, so they reach
the ADC as real signals, which here are the generator's own spurs. Nothing
that filtered mode alone produces is stronger than -70.9 dB at the 300 MHz
centre or -70.2 dB at the 1090 MHz centre. Some of these weak products,
such as inputs of 192 and 224 MHz landing at 512 - f, follow the pattern of
interleaving spurs at 4096 MSPS (see the next section).

Direct mode adds a full-strength fold line (inputs near 1024 - 300 =
724 MHz land in the band at the same strength as the passband) and a
family of fainter diagonal lines, the interleaving products at
k x 128 MHz +- f. Hundreds of points in each direct-mode map are above
-70 dB and at least 10 dB stronger than in filtered mode; the strongest
reach -42.5 dB at the 300 MHz centre and about -34 dB at the 1090 MHz
centre. Some of
these are the generator's harmonics, which direct mode folds into the band
and filtered mode does not, so not all are the converter's own.

Three fixed spurs appear in the maps whatever the input.

| Frequency | Modes | Level, input A | Level, input C |
|---|---|---|---|
| 327.68 MHz | both | -94 dBFS | -78 dBFS |
| 286.72 MHz | direct only | -95 dBFS | -86 dBFS |
| 1069.4 MHz | both | -105 dBFS | not measured |

327.68 MHz is two thirds of the board's 491.52 MHz reference clock. These
spurs are weak, but they sit 16-48 dB above the noise in one 977 Hz FFT
bin and can be mistaken for signals in a long, fine-resolution capture.

Above 800 MHz in the 1090 MHz map (right of the dashed line) the generator
switches to its normal mode, and its many spurs fill the map in both
modes; its level there is not calibrated. In direct mode only, inputs near
1500 MHz raise the whole output band by about 20 dB. The cause was not
investigated; the 1501.6 MHz signal seen in the captures without a signal
is nearby.

## Interleaving spurs

Fast ADCs are built from several slower converters that take turns, and
small mismatches between them create spurs at k x fs / 8 +- f, where f is
the input frequency. At 1024 MSPS that spacing is 128 MHz, a multiple of
the 64 MSPS output rate, so for some inputs these spurs fall inside the
output band, at exactly the frequency where that input's alias would be,
and no decimation filter can remove them. At 4096 MSPS the spacing is
512 MHz.

| Mode, input | Strongest measured | Notes |
|---|---|---|
| direct, A (tile 2) | -42.5 dBc (62 MHz input at a 300 MHz centre) | -50 to -53 dBc for inputs near 610-622 MHz; the image from before the 4.096 GSPS work measures the same |
| direct, C (tile 0) | -27.6 dBc (448 MHz input landing at 320 MHz) | -40 dBc for 64 and 576 MHz inputs; the 448 MHz input gives -59 dBc on input A |
| filtered, A and C | -71 to -84 dBc | inputs of 192 and 224 MHz at a 300 MHz centre (512 - f), seen with both sources |

The two tiles differ by up to 30 dB in direct mode. Each tile calibrates
its interleaving separately, and these tests did not change the
calibration settings. In filtered mode the products are 30-50 dB weaker on
both tiles.

## The DAC's own products (L2, L3)

**What was tested.** These two tests were made in the main run, on the
previous transmit chain: the DAC at 1024 MSPS or its 983.04 MSPS test rate,
interpolating 16x from the generator's 64 MSPS with no fabric interpolator.
The receiver was retuned to each of the DAC's expected products, its images
around multiples of the DAC rate, its harmonics and its interpolation
images, to measure them, and a leakage map like R4 was taken with the DAC
as the source, at a 300 MHz centre. The current DAC's products are
measured, against this chain, in the
[transmit performance report](tx_performance.md). The loopback's level,
mirror and SFDR are in the two sections above.

**How to read the plots.** The first plot shows each DAC product relative
to its tone, at both DAC rates; filled points are above the measurement
floor, open ones at it. The leakage map reads like those in R4.

![DAC products](../img/rxperf_dac_products.png)

![Leakage map with the DAC as source](../img/rxperf_leak300_dac.png)

**What it shows.** The DAC's own products, relative to its tone, are its
images around the DAC rate (-1 to -56 dBc, depending on frequency), its
second and third harmonics (-57 to -88 dBc) and its interpolation images
at multiples of one sixteenth of its rate (-72 dBc or below at
983.04 MSPS, -82 dBc or below at 1024 MSPS). The leakage map with the DAC
shows the same contrast as with the generator: filtered mode's map has
only the DAC's lines (its image at 983.04 - f and its second harmonic),
while direct mode's is dense with fold and interleaving products.

## Stability over the run (P)

![Pilot tone level over the run](../img/rxperf_pilot.png)

Every 30 minutes the run measured a fixed tone on both inputs in both
modes. The loopback pilot on input C stayed within +-0.04 dB for the whole
5.3 hours, so the board's gain did not drift. The generator pilot on input
A stayed within +-0.1 dB except for two readings 0.6 and 2.0 dB low, at
the same moment in both modes. Since every R1 tone was measured in both
modes about 50 minutes apart and the two agree within 0.1 dB throughout,
these were brief dips of the generator's output at the moment of the
pilot reading, and they do not affect the data.

## Limits of these measurements

Absolute levels depend on the generator's level accuracy and an
uncalibrated cable; above 800 MHz they also include the generator's
normal-mode level, which is repeatable but not calibrated. Above 800 MHz
the generator's own spurs set the measured SFDR. Inputs A and C were
measured with different sources, so differences between the two tiles and
between the sources cannot always be separated; a signal splitter feeding
both from one source would. In an earlier run of the loopback test the
tone vanished from the receiver for 30 minutes with no error reported
([KB-11](../known_bugs.md#kb-11-the-dac-b-to-adc-c-loopback-tone-can-vanish-for-minutes-with-no-error)).
The run used here had no dropout; one direct-mode point (centre 150 MHz,
offset -25 MHz) found the tone at the previous point's offset, read
correctly in five repeats, and the report uses the first repeat. The clean
source reaches only about -18.5 dBm (about -30 dBFS), so nothing here tests
overload or saturation.

## Terms

| Term | Meaning |
|---|---|
| dBm | Power relative to 1 mW; here, the level the signal generator is set to. |
| dBFS | Level relative to digital full scale: 0 dBFS is the largest signal the samples can hold. |
| dBc | Level relative to a reference signal (the "carrier"), usually the wanted tone; -80 dBc means 80 dB below it. |
| Gain (here) | Output level in dBFS minus input level in dBm; it converts the digital numbers back to power at the input. |
| Centre frequency, tuning, NCO | The RF frequency moved to 0 Hz in the output; a tone 5 MHz above it appears at +5 MHz. |
| I/Q, sign | The output is complex, so +5 MHz and -5 MHz are different frequencies; "correct sign" means a tone above the centre appears at a positive frequency. |
| Mirror (I/Q image) | A copy of a tone at the opposite output frequency (-5 MHz for a +5 MHz tone). An analog I/Q mixer creates one through small gain and phase mismatches; the RFDC's mixer is digital and creates none, so a mirror seen here is a real signal at that frequency, or noise. |
| Nyquist zone | An ADC sampling at fs can tell frequencies apart only within a band fs/2 wide. Zone 1 is 0 to fs/2, zone 2 is fs/2 to fs, and so on; a signal in any zone lands somewhere in zone 1 after sampling. |
| Fold, image (ADC) | Two input frequencies that land on the same digital frequency after sampling, for example f and fs - f; the system cannot tell them apart. |
| Alias (decimation) | The same effect when the sample rate is lowered digitally; decimation filters suppress signals that would otherwise alias into the output band. |
| Passband | The part of the output band reproduced without loss: +-25.6 MHz here. |
| Spur | An unwanted tone produced by the system itself (or by the test source), not present in the input. A fixed spur stays at one frequency whatever the input. |
| SFDR | Spurious-free dynamic range: the level of the wanted tone minus the level of the largest spur in the output band, in dB. A large SFDR means small spurs. |
| Noise density (NSD) | Noise power per hertz of bandwidth, in dBFS/Hz; lower is better. |
| Noise figure (NF) | How much noise the receiver adds compared with a perfect receiver at room temperature; NF = NSD (dBm/Hz) + 174 dB. Lower is better. |
| Interleaving spur | Fast ADCs are built from several slower ADCs taking turns; small mismatches between them create spurs at multiples of fs divided by the number of sub-ADCs. |
| Loopback | A cable from one of the board's DAC outputs to one of its ADC inputs, so the board measures its own test tones. |
| DAC image | A copy of a DAC's output tone at k x fs_dac +- f, produced by the DAC's sampling; the DAC's sinc response weakens it but does not remove it. |
| Leakage map | The full output spectrum recorded for each of many input frequencies, showing every path by which an input reaches the output. |

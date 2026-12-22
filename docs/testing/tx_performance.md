# Transmit performance, DAC at 4096 MSPS

This report gives the measured performance of the transmit chain of the
RFSoC 4x2 SDR image after its DACs moved from 1024 to 4096 MSPS, compared
with the image before the change. The 4x interpolation stage that made the
change possible is described in
[the interpolation filter design](../design/interp4_filter.md). Terms are
defined at the end. The measurements were made on 2026-12-05: a baseline on
the old image (bitstream `d27f0c31...`), then the same tests on the new
image (bitstream `82e74ef9...`), each at the image's nominal DAC rate and
at its self-test rate. On 2026-12-06 software changed how it picks the
DAC's output mode (see [Output mode](../design/interp4_filter.md#output-mode)),
and the new image's tests that this affects, T1, T2, L1 and L2, were
repeated; the results below use the repeat.

## Introduction

The SDR image has a built-in test-tone generator on each of the board's two
DAC outputs. The generator makes a complex (I/Q) tone at 64 million samples
per second, a few megahertz from a carrier frequency set by software, and
the chip's RF Data Converter block (RFDC) interpolates it to the DAC's
sample rate and mixes it up to the carrier with a digital oscillator (NCO).
The tone is used for tests, above all to let the board measure its own
receiver through a cable from a DAC output to an ADC input.

A DAC sampling at fs produces a clean output only below about 0.45 fs; above
that, and up to about 0.95 fs with the DAC's mix-mode, it can still be used
in its second Nyquist zone. It also makes a copy of every tone at fs - f
(the DAC image), whose strength depends on how close f is to fs/2. Raising
the sample rate therefore widens the usable output range and pushes the
image away from the tone. The RFDC's own interpolation stops at 16x for a
64 MSPS input, so the new image adds a 4x interpolator in the FPGA fabric.

| | old image | new image |
|---|---|---|
| Generator | 64 MSPS I/Q | 64 MSPS I/Q, unchanged |
| Interpolation | 16x in the RFDC | 4x in the fabric (`interp4_iq`), then 16x in the RFDC |
| DAC rate, nominal | 1024 MSPS | 4096 MSPS |
| DAC rate, self-test | 983.04 MSPS | 3932.16 MSPS |
| Clean output bands (PG269 Table 60) | 0-461 MHz and 563-973 MHz | 0-1843 MHz and 2253-3891 MHz |

The self-test rate is 0.96 times the nominal one. At the nominal rate the
DAC image of a loopback tone lands exactly on the tone in the receiver
(both converters run from the same clock), so loopback tests use the
self-test rate, where the image lands well away from it.

## Setup

```mermaid
flowchart LR
    loop(["loopback<br/>SMA cable"])
    tsa["tinySA ULTRA+<br/>spectrum analyzer<br/>(USB from the<br/>test computer)"]
    subgraph board["RFSoC 4x2 board"]
        dacA["DAC A"]
        dacB["DAC B"]
        adcC["ADC C"]
        eth["Ethernet"]
        qsfp["QSFP28<br/>10 GbE"]
    end
    pc["Test computer"]
    tsa ---|"SMA cable"| dacA
    loop ---- dacB
    loop ---> adcC
    dacA ~~~ eth
    adcC ~~~ qsfp
    eth <-- "control (MQTT)" --> pc
    qsfp -- "samples" --> pc
```

DAC output A feeds a tinySA ULTRA+ (ZS407) used as a spectrum analyzer, so
its tones are measured in absolute power (dBm) over the whole spectrum. DAC
output B loops back through a cable into ADC input C, as in the
[receive tests](rx_performance.md), so the board measures its own tone. A
test computer runs every measurement: it sets up the board with MQTT
commands, reads the tinySA over USB, and analyses the samples the board
streams back over 10 Gb Ethernet.

The tinySA used a fixed 20 dB input attenuation. At 10 dB its own
distortion raised the measured second harmonic by up to 6.5 dB; at 20 and
30 dB the readings agreed. Its spectra used 850 kHz resolution bandwidth
(RBW) for wide scans and 30 kHz around each expected product. Every tone
had amplitude 8000 (of 32767) unless stated, at a 5 MHz offset from the
carrier.

| Test | What |
|---|---|
| T1 | Wide spectrum of DAC A from 10 MHz up, for tones at 100, 250, 450, 700, 1500, 2500, 3500 and 5000 MHz, with each expected product (DAC images, harmonics, interpolation images) then measured in a narrow scan |
| T2 | Output level of DAC A against tone frequency, every 25 MHz |
| T3 | Harmonics against amplitude (8000 down to 250) at 105 and 455 MHz, and at three tinySA attenuations |
| T4 | DAC A's output with TX stopped and with TX running at zero amplitude |
| T5 | Close-in spectrum around 105 and 455 MHz tones: 2 MHz span at 3 kHz RBW, 40 MHz span at 100 kHz RBW |
| L1 | Loopback: DAC B into input C at the self-test rate, 11 offsets from -25 to +25 MHz around 139 carriers (every 50 MHz from 100 MHz to 7 GHz), in both receive modes: level, sign, mirror, spurs |
| L2 | A short loopback check (3 offsets around 70 carriers) run with T1-T5 |

T1-T5 and L2 ran at both rates of each image. The old image's T1 and T2
reached 7 GHz. On the new image the tinySA stopped responding three times
during wide scans; the third time the scan was at 6.51-6.89 GHz, in its
ultra band, and with its scans kept below 5.3 GHz the run completed without
a hang, so the new image's T1 stops at 5.3 GHz. T2 uses only narrow 1 MHz
scans, which never hung, and reaches 7 GHz. The repeat after the output-mode
change covered T1, T2, L1 and L2; T3-T5 use tones at 105 and 455 MHz, or
TX idle, where the mode did not change, and come from the first run.

## Summary

The new image's output is usable over four times the bandwidth of the old.
Its level stays within -1.2 to -6.1 dBm from 25 MHz to 0.45 fs (1843 MHz)
and within -5.9 to -8.4 dBm in the second band, 2253-3891 MHz, where the
old image's output, above 973 MHz, was only its own DAC images. Above the
DAC rate, where software now keeps mix-mode up to 1.5 fs, the output
continues without a null: -8.6 dBm at 4 GHz, -10.9 dBm at 5 GHz and
-22 dBm at 7 GHz. Through the
loopback, the new image's tone stays within 4.5 dB of its low-frequency
level up to 1750 MHz and within 7 dB across 2163-3736 MHz, the second
band at that rate; over the same ranges the old image's fell by up to
55 dB.

The DAC image, the strongest unwanted output, is 15 dB weaker at 100 MHz
(-34 against -19 dBc) and stays below the tone up to 3.5 GHz; on the old
image it was within 3 dB of the tone from 450 MHz and above it from
1500 MHz. Above the DAC rate the tone's reflection about fs is about as
strong as the tone (+4 dBc at 5 GHz), so output there needs an analog
filter. The interpolation images, at multiples of 64 MHz from the tone,
are -69 to -77 dBc up to 3.5 GHz, against -48 to -70 dBc on the old
image. Harmonics are similar at the same output power; the third harmonic
at 455-700 MHz is -55 dBc at full amplitude because the new image puts out
2.5 dB more power there for the same digital amplitude. With TX idle, the
only line from 10 MHz to 5.3 GHz is a fixed one at 4275 MHz, present on
both images whatever the DAC does.

In the loopback, the worst SFDR at each carrier has a median of 70 dB below
950 MHz in filtered receive mode, against 43 dB on the old image, and 56 dB
across 2163-3736 MHz, against 22 dB.

## Output level (T2, L1)

![DAC A output level against frequency, both images](../img/tx_level.png)

The plot shows DAC A's output power, as read by the tinySA, for a tone at
each frequency. On the new image (blue and orange) the level falls slowly
from about -1.5 dBm at 25 MHz to -7 dBm at 2 GHz, the DAC's sinc response,
then stays between -6 and -8.5 dBm through the second band, where the DAC
runs in mix-mode. Software keeps mix-mode through the DAC rate up to
1.5 fs, where it is the stronger of the DAC's two output modes, so the
level carries on through fs without a null: -8.6 dBm at 4 GHz,
-10.9 dBm at 5 GHz and -19.6 dBm at 6 GHz (4096 MSPS). Above 1.5 fs, in
normal mode, it is -21 to -22 dBm at 6.5-7 GHz. Throughout, it follows the
ideal response of the mode in use to within 1-7 dB, the shortfall growing
with frequency as board and cable losses do. The old image (green and red)
used normal mode wherever the carrier fell in an odd Nyquist zone, so its
level falls into a null at every multiple of its DAC rate, with only
images between them.

| Band | Old image, 1024 MSPS | New image, 4096 MSPS |
|---|---|---|
| First (0-0.45 fs) | -1.5 to -5.4 dBm (to 461 MHz) | -1.2 to -6.1 dBm (to 1843 MHz) |
| Second, mix-mode (0.55-0.95 fs) | -4.6 to -6.3 dBm (563-973 MHz) | -5.9 to -8.4 dBm (2253-3891 MHz) |
| Third, mix-mode (fs-1.5 fs) | only DAC images | -8.7 to -20.4 dBm (4096-6144 MHz) |

The self-test rates give the same levels within 1 dB in their own bands.
Levels include an uncalibrated cable and the tinySA's level accuracy,
about +-1.5 dB.

![Loopback level, new image against old](../img/tx_loopback_level.png)

The loopback shows the same thing through the receiver, at the self-test
rates, out to 7 GHz. The two
receive modes read the same level (median difference 0.03 dB, 95% of
points within 0.21 dB), so only the receiver's gain, the same in both, lies
between these levels and the DAC's output. In filtered mode the new
image's tone reads -13.1 dBFS at 100 MHz and stays between -13.1 and
-19.6 dBFS all the way to 3.7 GHz, with no dip around fs/2 (1966 MHz)
where the DAC changes to mix-mode. The old image's level falls into a null
at every multiple of 983.04 MHz and is -28 dBFS at 1500 MHz and -38 dBFS
at 3500 MHz. Above 3932 MHz the new image's tone carries on smoothly,
-23.5 dBFS at 4.5 GHz, -29.4 at 5.5 GHz and -40.5 at 7 GHz, while the
old image's has a null at every multiple of 983.04 MHz and reads -39 to
-57 dBFS between them.

## Spurious products (T1)

![DAC A spectrum, tone at 450 MHz, both images](../img/tx_wide450.png)

The two spectra are a 450 MHz tone at each image's nominal rate, from
10 MHz to 5.3 GHz. On the old image (lower panel) every red dotted line, a
DAC image at k x 1024 +- 450 MHz, carries a line, as strong as -1 dBc next
to the tone at 574 MHz and still about -20 dBc at 3.5 GHz. On the new
image (upper panel) the first DAC image, at 4096 - 450 = 3646 MHz, is
-20 dBc, and the next, at 4546 MHz, about -27 dBc. Apart from the fixed
line at 4275 MHz (T4), nothing else is stronger than -55 dBc: the third
harmonic at 1350 MHz and its DAC image at 2746 MHz.

![Strongest product of each family against tone frequency](../img/tx_products.png)

For each of the eight T1 tones, the plot gives the strongest product of
each family, solid for the new image and dashed for the old.

| Family | Where | Old image, 1024 MSPS | New image, 4096 MSPS |
|---|---|---|---|
| DAC image | k x fs +- f | -19 dBc at 100 MHz, -1 dBc at 450 MHz, above the tone from 1500 MHz | -33 dBc at 100 MHz, -20 dBc at 450 MHz, -5 dBc at 1500 MHz, -1.4 dBc at 2500 MHz, +4 dBc at 5000 MHz |
| Interpolation image | k x 64 MHz from the tone, and (new image) k x 256 MHz | -48 to -70 dBc | -68 to -77 dBc up to 3500 MHz |
| Harmonic | 2f, 3f and their DAC images | -65 to -38 dBc | -65 to -54 dBc |

The 5000 MHz tone is above both images' DAC rates. On the new image, in
mix-mode, its strongest DAC image is its reflection about fs, at
2 fs - 5000 = 3192 MHz and +4 dBc: mix-mode's response is about as strong
on both sides of fs. Before the mode change, in normal mode, the strongest
was the digital tone itself at 904 MHz, +16 dBc, and the tone was 9 dB
weaker. On the old image the 5000 MHz tone is likewise only a DAC image.
The new image adds a second family of interpolation images, at multiples
of 256 MHz, from the RFDC's own interpolation; at 4096 MSPS they are -68 to
-75 dBc up to 3500 MHz, as low as the fabric's.

## Harmonics against amplitude (T3)

| Amplitude | 105 MHz, old | 105 MHz, new | 455 MHz, old | 455 MHz, new |
|---|---|---|---|---|
| 8000 (tone dBm) | -1.7 | -1.7 | -5.4 | -2.9 |
| 8000: HD2 / HD3 (dBc) | -64 / -76 | -63 / -76 | -59 / -64 | -63 / -53 |
| 5657 | -65 / -75 | -65 / -75 | -61 / -69 | -67 / -62 |
| 4000 | -70 / -73 | -66 / -74 | -63 / -71 | -71 / -71 |
| 2000 | -67 / -68 | -68 / -69 | -65 / -65 | -73 / -70 |

At 455 MHz the old image's harmonics land above its Nyquist frequency and
show up as their aliases (HD2 at 114 MHz, HD3 at 341 MHz); the table gives
the stronger of the alias and the analog harmonic. Below amplitude 2000
the harmonics stay at about -82 dBm whatever the amplitude, so they rise in
dBc as the tone falls; at that level something other than the tone sets
them, possibly the tinySA, and this test could not tell which.

At 105 MHz the two images agree within about 3 dB. At 455 MHz the new
image's third harmonic is 11 dB stronger at full amplitude, but its tone is
also 2.5 dB stronger: the DAC's sinc response loses 3 dB at 455 MHz with a
1024 MSPS clock and almost nothing at 4096 MSPS. A third harmonic grows by
3 dB for each 1 dB of tone, so at equal output power (new image at amplitude
5657, -5.9 dBm, against old at 8000, -5.4 dBm) the two are within 2 dB
(-62 and -64 dBc). For a cleaner tone at these frequencies, lower the
amplitude: at 4000 both harmonics are -71 dBc. The DAC's decoder has a
"linearity optimized" mode that may improve this; it was not tested.

## Idle output (T4)

With TX stopped, and with TX running at amplitude 0, the only line between
10 MHz and 5.3 GHz was at 4275.3 MHz: -57 to -61 dBm at 30 kHz RBW, the
same on both images and at every DAC rate. With a tone on it stays where it
is, at -49 to -50 dBm in the 850 kHz scans, so it is wider than a pure
tone. It does not move with the DAC rate or the tone, so it does not come
from the DAC; whether it comes from the board or the tinySA was not
determined. The old image at 983.04 MSPS
also showed a -59 dBm line at 983.25 MHz with the generator running at zero
amplitude.

When TX stops, the new image's interpolator feeds zeros to the DAC, so the
output is exactly zero. Before, a stopped generator left its last word on
the DAC's input.

## Close-in spectrum (T5)

![Close-in spectrum around 105 and 455 MHz tones](../img/tx_close_in.png)

Within 20 MHz of the tone, both images show the tinySA's floor at about
-80 dBc (100 kHz RBW). Within 1 MHz there are lines at fixed offsets below
the tone, the largest at -0.626 MHz: -40 dBc in six of the eight traces
(two per image), -57 dBc in the other two. Smaller ones sit at -0.94,
-0.70, -0.56, -0.38 and -0.31 MHz, at -54 to -64 dBc. The -0.626 MHz line
appears on both images, at both DAC rates and both tone frequencies, so it
does not come from the DAC chain; it is most likely the tinySA's own, but
that was not confirmed.

## Loopback sign, mirror and SFDR (L1, L2)

![Loopback SFDR, new image against old](../img/tx_loopback_sfdr.png)

Every one of the 1,529 loopback tones in each receive mode appeared at
its expected output frequency with the correct sign. The mirror readings
are mostly the receiver's noise: only 12 of 1,390 in filtered mode and 33
in direct mode stood more than 6 dB above it, about as many as on the old
image (20 and 42).

The plot gives, for each carrier, the worst SFDR over its 11 offsets. Here
SFDR measures the DAC more than the receiver: the largest spur in the
output band is usually a DAC product. In filtered mode the new image's
median is 70 dB below 950 MHz and 56 dB across 2163-3736 MHz, against
43 dB and 22 dB for the old image, whose DAC images often land in or near
the band. The new image's SFDR dips only near fs/2 (1850-2150 MHz), where
its own DAC image comes close to the tone, and near the DAC rate, where the
tone's reflection about fs, about as strong as the tone in mix-mode, comes
close to it. Above 3736 MHz its median is 37 dB in filtered mode, against
12 dB on the old image.

| Worst SFDR per carrier, median | Old image, 983.04 MSPS | New image, 3932.16 MSPS |
|---|---|---|
| Filtered, carriers to 950 MHz | 43 dB | 70 dB |
| Filtered, 2163-3736 MHz | 22 dB | 56 dB |
| Direct, carriers to 950 MHz | 6 dB | 39 dB |
| Direct, 2163-3736 MHz | -4 dB | 29 dB |
| Filtered, carriers above 3736 MHz | 12 dB | 37 dB |
| Direct, carriers above 3736 MHz | -7 dB | 17 dB |

Direct mode samples at 1024 MSPS, so its ADC folds the DAC images and
harmonics into the output band at many more carriers, and its SFDR
scatters from 0 to 67 dB. Even so, the new image raises its median by
about 33 dB.

The short check L2 agreed with L1 within 0.11 dB at all 42 filtered-mode
points and within 1.2 dB at the 42 direct-mode points.

## Saturation flag

Each interpolator has a sticky saturation flag, read and cleared through
the service with the decimators' flags. A steady tone never sets it: at
amplitude 8000 it stayed clear for 10 s after a clear. Starting or stopping
TX, or changing the offset, does set it, even at amplitude 7000, because
the sudden step rings above full scale in the half-band filters for a few
samples. Software should clear the flag after TX settles.

## Limits of these measurements

Absolute levels rest on the tinySA's accuracy (about +-1.5 dB) and an
uncalibrated cable. Its 20 dB attenuation and floor of about -73 dBm at
850 kHz RBW limit the products it can see to about -70 dBc below 4 GHz and
-60 dBc above; products weaker than that are not reported. Above 5.3 GHz
the new image's T1 spectra were not measured; its level (T2) and the
loopback reach 7 GHz.

Twice the loopback tone vanished from the receiver's output with no error
from the board or the runner. In the baseline's L2 it was missing for 39
points over 3 minutes; in L1's first run, direct mode lost it from the
2700 MHz carrier on, for 955 of the next 957 points over 30 minutes, while
the level read at the noise floor. A live check right afterwards read
every frequency correctly in both modes. The cause is not known: it could
be the board's DAC B or ADC C, or the loopback cable. It is tracked as
[KB-11](../known_bugs.md#kb-11-the-dac-b-to-adc-c-loopback-tone-can-vanish-for-minutes-with-no-error);
the test runners now detect it and re-measure or stop. The repeat after
the output-mode change, which the results above use, had no dropout. One
direct-mode point in it (carrier 150 MHz, offset -25 MHz) found the tone
at +25 MHz, the previous point's offset, as did the first lost point of the
30-minute dropout. Measured again five times, each straight after the
point before it, it read correctly every time; the results above use the
first of those.

## Terms

| Term | Meaning |
|---|---|
| dBm | Power relative to 1 mW, here as read by the tinySA. |
| dBFS | Level relative to digital full scale in the receiver: 0 dBFS is the largest signal the samples can hold. |
| dBc | Level relative to the wanted tone (the "carrier"); -60 dBc means 60 dB below it. |
| Carrier, offset | The frequency set by software, where the RFDC's NCO places the generator's 0 Hz; the tone sits at carrier + offset. |
| DAC image | A copy of a DAC's output at k x fs +- f, produced by its sampling. The DAC's sinc response weakens it, but no digital filter can remove it; real transmission needs an analog filter. |
| Sinc response | The fall in a DAC's output with frequency, from holding each sample for one clock period: 0 at fs, -3.9 dB at fs/2. |
| Mix-mode | A DAC output mode that moves energy from the first Nyquist zone into the second and third (fs/2 to 1.5 fs), so tones there come out at usable level. |
| Nyquist zone | The band fs/2 wide that a converter sampling at fs can represent: zone 1 is 0 to fs/2, zone 2 is fs/2 to fs. |
| Interpolation, interpolation image | Raising the sample rate by inserting samples and filtering; imperfect filtering leaves copies of the signal at multiples of the lower rate. |
| Harmonic (HD2, HD3) | Tones at 2f and 3f made by the DAC's nonlinearity. |
| SFDR | Spurious-free dynamic range: the wanted tone's level minus the largest spur in the receiver's output band, in dB. |
| Mirror | A copy of a tone at the opposite output frequency of the receiver (-5 MHz for +5 MHz). |
| Loopback | A cable from a DAC output to an ADC input, so the board measures its own tones. |
| Self-test rate | A DAC rate 0.96 times the nominal one, used for loopback so the DAC image does not land on the tone in the receiver. |
| RBW | Resolution bandwidth: the width of the analyzer's filter; a narrower one lowers its noise floor. |

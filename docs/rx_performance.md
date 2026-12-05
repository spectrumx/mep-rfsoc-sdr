# Receive performance, 100 MHz to 7 GHz

Measured performance of the RFSoC 4x2 receive chain (ADC, RFDC, the
`decim4_iq` stage, the 64 MSPS stream) in both capture modes, across RF.
The filter stage itself is characterized in
`docs/decim4_filter_stage.md`.

Measured 2026-12-04 on the 4.096 GSPS image (bitstream `d27f0c31...`).
Raw results and scripts: `.cache/hw-results/rfdc-4096msps-decim4/` (local).

## Setup

- **Source:** a tinySA ULTRA+ (ZS407) generator, controlled over USB from
  the capture host, cabled to ADC channel A (tile 2, SMA).
  - Low-output mode (clean sine) up to 800 MHz.
  - Normal output mode above 800 MHz, with its own spurs and harmonics.
  - The source is not locked to the board's reference.
- **Measurement:** only channel A streams, so every packet arrives.
  65536- or 131072-point FFTs, Blackman-Harris window. Levels are
  integrated over the tone's bins.
- **Two modes:**
  - filtered: ADC at 4096 MSPS, RFDC 16x, fabric 4x;
  - direct: ADC at 1024 MSPS, RFDC 16x.

  Both deliver 64 MSPS I/Q.
- **Absolute levels:** based on the tinySA's level setting, cable loss
  not removed. So gain and noise figure are good to about +-2 dB.
  Relative results (mode against mode, frequency against frequency) are
  much better than that.

| Test | What |
|---|---|
| S1 | Tone at RX + 5 MHz, -20 dBm, at 25 RX frequencies (100 MHz to 7 GHz): output frequency and sign, gain, I/Q mirror, SFDR |
| S2 | Noise with the tinySA output off (about 50 ohm): noise density and an approximate noise figure |
| S3 | ADC fold images: for 8 RX frequencies, every input frequency up to 7 GHz that samples onto the tuned tone, at the same level as the tone |
| F1-F5 | Filter-stage tests at 300 MHz (see the filter document) |

## Summary

- **Tuning.** The tone came out at +5.000 MHz with the correct sign at all
  25 RX frequencies in both modes. This covers filtered mode's Nyquist zones
  1-4 (zone 2 above 2048 MHz flips the NCO sign) and direct mode's zones
  1-14.
- **Gain** is the same in both modes (one ADC and front end). It is flat
  within about 1.5 dB up to 2.7 GHz, then rolls off: about -2 dB at
  3-4.5 GHz, -4 dB at 5 GHz, -7 dB at 6 GHz and -11.5 dB at 7 GHz, relative
  to 100 MHz. That is source, cable and front end together.
- **Noise.** Filtered mode is 4-5 dB lower at every frequency. Its
  approximate noise figure is 27-29 dB up to 2.5 GHz, rising to 38.6 dB at
  7 GHz, against 31-34 and 43 dB in direct mode. The ADC's noise spreads
  over a 4x wider band, and the fabric filter removes three quarters of it.
- **Images.** The ADC has no rejection of its own at its fold frequencies:
  any input there arrives within about 2 dB of a wanted signal, less where
  the front end rolls off. Filtered mode has 2-3 such frequencies below
  7 GHz, the nearest at least 1.1 GHz away. Direct mode has 12-13, some
  within 70-400 MHz of the tuned frequency. Any real deployment needs an
  external band-pass filter; filtered mode makes it far easier to build.
- **Exclusion zones.** Tuning within about 32 MHz of a multiple of fs/2
  puts the signal's own mirror in the output band. That is every 512 MHz in
  direct mode, and every 2048 MHz in filtered mode.
- **Spurs.** Direct mode shows ADC interleaving spurs at k x 128 MHz +- f
  (fs/8). They land in the band for some input frequencies at up to about
  -54 dBc, and the 2026-12-02 image does the same. In filtered mode the
  equivalent spurs sit at k x 512 MHz +- f, outside the band.

## Gain, sign and spurs across RF

![Gain, mirror and SFDR across RF](img/rxperf_tone.png)

Dotted lines mark the Nyquist-zone edges: every 512 MHz in direct mode
(orange), and every 2048 MHz in filtered mode (blue).

| RX (MHz) | gain filtered / direct (dB re dBm) | approx. NF filtered / direct (dB) | I/Q mirror filtered / direct (dBc) |
|---|---|---|---|
| 100 | -10.9 / -10.8 | 27.0 / 31.3 | -87 / -80 |
| 200 | -11.6 / -11.6 | 27.3 / 31.6 | -86 / -81 |
| 300 | -11.9 / -11.9 | 27.8 / 32.1 | -85 / -81 |
| 500 | -12.2 / -12.2 | 29.2 / 31.9 | -85 / -80 |
| 700 | -12.2 / -12.2 | 27.3 / 32.1 | -86 / -78 |
| 900 | -11.6 / -11.5 | 32.8 / 36.6 | -85 / -80 |
| 1090 | -11.9 / -11.8 | 27.2 / 32.0 | -86 / -81 |
| 1300 | -12.1 / -12.1 | 27.8 / 32.3 | -85 / -75 |
| 1500 | -12.0 / -11.9 | 27.5 / 31.7 | -86 / -80 |
| 1700 | -12.1 / -12.0 | 27.7 / 32.0 | -86 / -81 |
| 1900 | -12.3 / -12.6 | 27.5 / 33.3 | -86 / -81 |
| 2100 | -11.8 / -11.7 | 28.1 / 32.0 | -86 / -81 |
| 2300 | -11.7 / -12.1 | 27.7 / 33.8 | -86 / -81 |
| 2500 | -12.3 / -12.2 | 27.7 / 32.4 | -85 / -76 |
| 2700 | -11.9 / -11.8 | 29.9 / 33.6 | -79 / -80 |
| 3000 | -13.6 / -13.6 | 29.3 / 34.3 | -84 / -79 |
| 3300 | -13.9 / -13.8 | 29.5 / 33.9 | -77 / -79 |
| 3600 | -13.7 / -13.7 | 31.3 / 33.9 | -82 / -79 |
| 4000 | -12.5 / -13.0 | 28.8 / 33.4 | -84 / -76 |
| 4500 | -13.5 / -13.4 | 29.0 / 34.4 | -83 / -79 |
| 5000 | -15.7 / -15.6 | 31.2 / 36.8 | -82 / -77 |
| 5500 | -15.2 / -15.1 | 33.4 / 36.9 | -82 / -74 |
| 6000 | -18.8 / -18.7 | 34.5 / 39.0 | -78 / -73 |
| 6500 | -20.5 / -20.4 | 36.1 / 40.5 | -69 / -66 |
| 7000 | -23.4 / -23.3 | 38.6 / 43.3 | -70 / -69 |

Notes:
- **Gain** is the output level in dBFS minus the tinySA level in dBm. At
  -12 dB per dBm, 0 dBFS corresponds to about +12 dBm at the generator.
- **I/Q mirror** is the level at -5 MHz relative to the +5 MHz tone (the
  mixer's I/Q balance). Filtered mode is 5-8 dB better below 2.5 GHz. Both
  modes degrade toward 7 GHz.
- **SFDR.** With the clean low-output source (100-700 MHz), filtered mode
  shows 46-61 dB. Direct mode drops to 30-36 dB at 100-300 MHz, from
  spurs not seen in filtered mode. It drops to 0 dB at 500 MHz, where the
  tone's mirror around 512 MHz lands in the band (an exclusion zone,
  below).
- **SFDR above 800 MHz** is set by the tinySA's normal-mode spurs: the same
  spurs, at the same levels, in both modes (gray squares in the plot). For
  example, its 1500 MHz setting carries a spur 8.5 dB above the tone.

## Noise

![Noise density and approximate noise figure](img/rxperf_noise.png)

- **Noise figure** is NSD (dBFS/Hz) minus gain (dB re dBm) plus 174. It
  rests on the tinySA's level accuracy, so it is approximate (+-2 dB).
- **Mode difference:** filtered mode is 4-5 dB lower at every frequency.
  The ADC's noise at 4096 MSPS spreads over 2048 MHz instead of 512 MHz,
  and the decimation keeps only the band of interest.
- **900 MHz:** the jump there (both modes, tinySA off) fits pickup of
  signals in the 900 MHz cellular band through the board or cable; the
  source is not identified.
- **Smaller peaks at 2.7 and 5.5 GHz** (filtered mode) are likely the
  same kind of pickup.

## ADC fold images

![Fold images per RX frequency](img/rxperf_images.png)

For each RX frequency the tinySA was set to every input frequency up to
7 GHz that samples onto the tuned tone (RX + 5 MHz), at the same level. The
plot shows each one's level at the output relative to the tone itself. 0 dBc
means no rejection at all.

| RX (MHz) | fold frequencies below 7 GHz: filtered / direct | nearest fold, filtered / direct (MHz) | strongest fold, filtered / direct (dBc) |
|---|---|---|---|
| 300 | 2 / 13 | 3791 / 719 | -1.8 / -0.2 |
| 700 | 2 / 13 | 3391 / 319 | -1.0 / +0.4 |
| 1090 | 2 / 12 | 3001 / 953 | -1.5 / +0.5 |
| 1700 | 3 / 13 | 2391 / 1367 | -0.4 / +0.0 |
| 2300 | 3 / 13 | 1791 / 2815 | -0.4 / +0.2 |
| 3000 | 2 / 12 | 1091 / 3139 | +1.5 / +1.8 |
| 4500 | 2 / 13 | 3687 / 4711 | +2.7 / +3.1 |
| 6000 | 3 / 12 | 6283 / 6283 | +8.0 / +9.0 |

- **Every fold frequency passes at full strength.** The sampling itself
  provides no protection, and the only attenuation comes from the front
  end's roll-off.
- **Above about 3 GHz the folds come in stronger than the tuned signal**
  (up to +9 dB at 6 GHz). The lower frequencies that fold there see more
  front-end gain.
- **Filtered mode** needs a band-pass filter that rejects 2-3 frequency
  regions, all at least about 1.1 GHz from the tuned frequency (for RX at
  1090 MHz: 3001 and 5191 MHz).
- **Direct mode** needs one that rejects 12-13 regions, including
  71/953 MHz around a 1090 MHz signal. That needs a much sharper filter, or
  tuning confined to one Nyquist zone with a filter for that zone.

## Tuning exclusion zones

The ADC samples real signals, so a signal's mirror about any multiple of
fs/2 is also in the sampled band. When the RX center is within about
32 MHz of k x fs/2, that mirror lands in the 64 MSPS output.

| Mode | fs/2 | Avoid RX centers within about 32 MHz of |
|---|---|---|
| filtered | 2048 MHz | 2048, 4096, 6144 MHz |
| direct | 512 MHz | 512, 1024, 1536, 2048, 2560, ... MHz |

Measured: with RX at 500 MHz in direct mode (12 MHz from 512 MHz), the
+5 MHz tone's mirror appeared at +19 MHz at the same level as the tone.

## Direct-mode interleaving spurs

At 1024 MSPS the ADC produces interleaving spurs at k x 128 MHz +- f (fs/8).
128 MHz is a multiple of the 64 MSPS output rate, so for some inputs these
spurs fall inside the output band, at exactly the frequency where that
input's alias would be.

- **Measured:** up to -53.6 dBc for a tone 127 MHz below the NCO, and -60
  to -65 dBc for tones 101-127 MHz above it (filter document, F3).
- **Pre-existing:** the 2026-12-02 image (before the 4.096 GSPS work) shows
  the same.
- **Filtered mode:** the spurs move to k x 512 MHz +- f, far outside the
  band. Nothing rose above the -90 dBc measurement floor.
- **The k x 128 ± f pattern is inferred, not confirmed.** The RFDC's
  interleaving calibration settings were not changed in these tests.

## Limits of these measurements

- **Source accuracy:** absolute levels rest on the tinySA's level
  accuracy and an uncalibrated cable.
- **Source spurs above 800 MHz:** the tinySA's normal output mode has its
  own spurs and harmonics, so SFDR there measures the source.
- **Single channel:** only channel A (tile 2) was measured; channel match
  needs a splitter.
- **No large-signal tests:** the tinySA's clean mode reaches only about
  -18.5 dBm (-30 dBFS), so there is no compression or saturation test.

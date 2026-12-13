# PPS timing performance

Measured timing of PPS-aligned captures: where the PPS edge falls in the
labelled sample stream, how repeatable each start is, how well the two ADC
tiles agree, and how the board's clocks track the PPS. The labelling rules
are described under "Sample labels" in
[the MQTT control interface](../interface/mqtt_control_interface.md#sample-labels),
and the PPS detector in
[the PPS sync controller](../../boards/ip/pps_sync_ctrl/README.md).

Labels are in samples at `f_s` = 64 MSPS (15.625 ns per sample), the output
rate of both capture modes. A synced start is `capture_synced_pps`; a legacy
start is `capture_next_pps`, which uses the next-PPS gate in each
`adc_to_udp_stream` core.

## Test setup

- A GPS-disciplined source provides the PPS and the 10 MHz reference. The
  10 MHz goes to the CLK IN SMA (J14). The PPS goes through a two-way
  splitter to the PPS input (J7) and to ADC input D (tile 0), with no
  attenuator; the edge peaks at about 900 counts of the ADC's 32,767.
- DAC A is cabled to ADC A (tile 2) and DAC B to ADC C (tile 0), for tone
  tests across the two tiles. ADC B is terminated in 50 ohms.
- A host on the 10G link records the UDP streams and drives the service over
  MQTT.

## Summary

| Measurement | Result |
|---|---|
| PPS edge against its label, synced, `filtered` | -0.63 to +0.48 samples (-10 to +8 ns), 18 starts in 6 tile start-ups |
| PPS edge against its label, synced, `direct` | -0.74 to +0.41 samples (-12 to +6 ns), 15 starts in 5 tile start-ups |
| PPS edge against its label, legacy | 46 to 52 samples late (0.73 to 0.81 us), both modes |
| ADC-input-to-stream latency (calibration) | 61.1 samples `filtered`, 62.7 samples `direct`; each moves by up to 0.8 samples between tile start-ups |
| Within one tile start-up | hardware latency steady to within 0.3 samples; a label moves by one sample when the PPS sits on a detector step boundary |
| Header start latency | 33 clocks (`filtered`) and 7 clocks (`direct`) in every synced start |
| Tile 0 against tile 2 | same tone phase in every start to within 0.004 samples, across 10 relocks |
| PPS counts | exactly 32,000,000 tile clocks per PPS second over 10 minutes, on all four streams |
| Without the 10 MHz reference | clocks about 83 ppm slow; labels drift about 5,300 samples per second |

## PPS edge position in the labelled stream

A label `n * f_s` is meant to be the sample taken at the PPS edge at the
PPS connector. To check this, the PPS itself is fed to ADC D and its edge
is located in the data.

### Method

After each start, the host keeps every packet within three packets of a
second boundary (`sample_idx` within 6,144 of a multiple of `f_s`) for 5
seconds. The edge appears as a sharp burst in the I/Q magnitude, about 300
times the noise level, followed by about 10 us of ringing. Its position is
where the burst's first lobe crosses half its height, interpolated between
samples; the position is the same at 100 and 500 MHz.

![PPS edge on ADC D for a synced and a legacy start in each mode](../img/pps_edge_waveform.png)

The PPS edge as ADC D sees it, for one synced start (with the calibration)
and one legacy start in each mode, each scaled to its own peak. The marker
is the measured edge position; index 0 is the labelled `n * f_s`. In
`filtered` mode the first lobe is lower than the ringing that follows; the
position is taken from the first lobe in both modes.

Each test cycle switches the capture mode, which restarts both tiles' PLLs
and RFDC data paths (a tile start-up, as at boot or on a retune), then makes
three synced and three legacy starts in that mode. The service records each
tile's PPS phase, so the label's rounding to a whole sample can be taken
out, leaving the hardware latency alone.

### Calibration

Labels from the start latency and the PPS phase alone, without the
ADC-to-stream latency, over 20 tile start-ups in each mode:

| Mode | Starts | Edge after `n * f_s` | Hardware latency (rounding removed) | Spread of start-up means |
|---|---|---|---|---|
| `filtered` | 57 | 60.33 to 61.52 samples | mean 61.12, 60.56 to 61.50 | 60.66 to 61.44 |
| `direct` | 60 | 62.23 to 63.41 samples | mean 62.66, 62.25 to 63.03 | 62.25 to 63.02 |

The latency is the time a sample takes from the ADC input to the stream:
the converter, the RFDC's decimation filters and interface, and in
`filtered` mode the fabric decimator, about 0.95 us. The filters account
for 290 ns (`direct`) and 342 ns (`filtered`) of it; the rest is the RFDC's
converter and interface latency, together with any difference between the
comparator's actual delay and the 102 ns assumed in the label. This test
measures the sum and cannot separate the parts.

![ADC-to-stream latency at each tile start-up](../img/pps_latency_startups.png)

Within one start-up the measured latency varied by at most 0.27 samples,
the spread of the edge measurement itself. At each start-up it moves by up
to 0.8 samples (about 12 ns) in both modes; this is RFDC latency that only
the RFDC's multi-tile synchronization could fix. Because the latency moves
at every start-up, a calibration value is the mean over many start-ups: over
20 start-ups the mean is known to about 0.1 sample, and a repeated
calibration on the same board gives the same values. The values change only
with the hardware: a different board (the comparator's delay differs
between parts by up to about 5 samples), or a change to the PPS input, the
RFDC configuration, the decimators or the stream path. Earlier runs, 65
starts across three mode-change relocks and two reboots, fell in the same
ranges.

The means, 61.1 and 62.7 samples, are the calibration values
`ADC_TO_STREAM_SAMPLES` at the top of `src/mep_rfsoc_sdr/capture_control.py`.
Synced labels subtract them.

### Result with the calibration

| Mode | Starts | Start-ups | Edge after `n * f_s` |
|---|---|---|---|
| `filtered` | 18 | 6 | mean -0.11, -0.63 to +0.48 samples |
| `direct` | 15 | 5 | mean -0.29, -0.74 to +0.41 samples |

A synced label places the PPS edge within about 0.75 samples (12 ns) of
`n * f_s`. Two things make up the error: the start-up-to-start-up latency
spread, and the label's rounding to a whole sample, up to half a sample,
which depends on the tile's PPS phase. The splitter and its two cables add
less than a few nanoseconds between the PPS input and ADC D.

![PPS edge position for synced and legacy starts](../img/pps_edge_result.png)

Only tile 0 was measured directly. Tile 2's streams start in step with
tile 0's (see below), so the same result applies to them.

### Legacy next-PPS gate

Legacy starts are labelled `(epoch_s + 1) * f_s + 44` in both modes, with
no PPS phase and no ADC-to-stream latency. Over the same tile start-ups:

| Mode | Starts | Edge after `n * f_s` |
|---|---|---|
| `filtered` | 77 | mean 48.4, 46.3 to 50.6 samples |
| `direct` | 75 | mean 49.7, 48.3 to 51.9 samples |

Within one start-up the gate opens 21 or 22 clocks after the stream's PPS
strobe, so the edge moves by 2 samples from start to start. Across start-ups
it also moves with the PPS phase, which the legacy label does not measure,
for about 4.3 samples in all. Legacy labels are about 48 samples (0.76 us)
late
([KB-17](../known_bugs.md#kb-17-legacy-next-pps-labels-are-about-49-samples-late-and-vary-by-4)).
Use synced starts when the label must match the PPS edge.

## Start-to-start repeatability

Over 196 stream starts on A and C (176 `filtered`, 20 `direct`, across 10
PLL relocks):

- The header's `first_sample_adc_clock - pps_adc_clock` was 33 clocks
  (`filtered`) and 7 clocks (`direct`) in every start.
- Every first-sample label matched the formula for its tile's PPS phase.
- When a PPS edge sits on a 3.9 ns step boundary of the detector, the tile's
  phase alternates between two neighbouring values from one second to the
  next, and the label moves by one sample.

## Alignment between the two ADC tiles

A tone from the board's DACs was sent to ADC A (tile 2) and ADC C (tile 0)
at the same time. Across 22 usable starts at 2.5 and 10 MHz offsets, and a
series of 10 relocks with 10 starts each, the A-C phase was the same in
every start of a lock to within 0.004 samples, with no start skewed by a
clock.

## PPS counting

Over 10 minutes with all four streams running, every stream recorded 601
PPS stamps, each exactly 32,000,000 tile clocks after the last. Both tiles'
PPS detectors counted 588 edges in 588 seconds. Each stream's PPS count
rises by one per second.

## Reference clock

With the 10 MHz reference on CLK IN, the tile clocks are locked to the PPS
source: every PPS second held exactly 32,000,000 tile clocks and the tiles'
PPS phases did not drift over 10 minutes. With CLK IN unplugged, the
on-board oscillator free-runs about 83 ppm slow: each second held
31,997,330 to 31,997,336 tile clocks, the PPS phases cycled through all
eight steps, and labels drifted from the true sample count by about 5,300
samples per second. PPS counting still worked. The service does not report
whether the reference is locked.

![Tile PPS phase over 10 minutes, with and without the 10 MHz reference](../img/pps_reference_phase.png)

Each tile's PPS phase, read every 15 seconds. With the reference, both
tiles hold one phase; the steps between 4 and 5 are a PPS edge sitting on
a step boundary. Without it, the phase wraps many times between readings,
so the readings look random.

## Retuning while streaming

Five receive retunes while streaming (1100, 1500, 900, 2410 and 1090 MHz)
relocked the tiles' clocks each time. The PPS detectors stayed locked and
kept counting, each tile's phase moved to a new value, and the next six
synced starts were labelled and timed as predicted.

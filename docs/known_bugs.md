# Known bugs

Open problems found on hardware, accepted design limits found in
simulation, and test-setup limitations, that are not fixed in this branch. Each entry gives the symptom,
how it was measured, what is known about the cause, and the workaround.
IP-level errata for `adc_to_udp_stream` are in
`boards/ip/adc_to_udp_stream_1.0/ERRATA.md`.

## KB-1: synced starts can skew ADC tiles 0 and 2 by one clock

| | |
|---|---|
| Affects | `capture_synced_pps` (and legacy `capture_next_pps`, more often) |
| Streams | A/B (ADC tile 2) versus C/D (ADC tile 0) |
| Size | exactly one ADC fabric clock (2 samples at 64 MS/s, 31.25 ns) |
| Rate | synced: 0-44% of starts depending on the PLL lock, 11% overall; legacy: about 30% |
| Status | open; cause not confirmed |

### Symptom

After a synced start, the samples of a tile-2 stream and a tile-0 stream that
carry the same `sample_idx` are sometimes one ADC clock apart. The headers do
not show it: the start latency (first-sample clock minus the latched PPS clock)
is 11 clocks on all four streams on every synced start.

### Measurement (hardware test HW9, 2026-12-01)

Both DACs transmitted the same tone continuously (TX never restarted), DAC A
into a tile-2 ADC and DAC B into a tile-0 ADC. For each of 20 starts, the tone
phase difference between the two streams was measured over packets with equal
`sample_idx`. A fixed DAC or cable offset is constant across starts; a change
between starts comes from the receive side. Two tone offsets separate a sample
shift (phase change proportional to the tone frequency) from an NCO phase
change (the same at both).

| Pair | Mode | 2.5 MHz | 10 MHz |
|---|---|---|---|
| A-C | synced | 0 of 14 starts skewed | 0 of 10 |
| A-C | legacy | 0 of 14 | 3 of 13, +-2 samples |
| B-D | synced | 1 of 13, -2 samples | 2 of 13, -2 samples |
| B-D | legacy | 5 of 12, +-2 samples | 5 of 18, +-2 samples |

Every skew is exactly 2 samples at both tone frequencies, so it is a sample
shift of one ADC clock, not a phase effect.

### Probable cause (hypothesis)

ADC tile 0 and tile 2 run on separate fabric clocks (`RFADC0_CLK`,
`RFADC2_CLK`): same frequency, relative phase fixed only until the tile PLLs
re-lock. `set_adc_nco` calls `DynamicPLLConfig` on every RX retune, so the
phase changes with each retune. The PPS-aligned release reaches each tile
through its own clock-domain crossing; when the two clocks' edges are close,
the release can land one cycle apart. Each tile's header latency is measured
against its own PPS latch, which shifts with it, so the headers stay equal.
This fits a rate that differs between runs separated by many retunes (A-C: 0
of 24 synced starts; B-D, measured later: 3 of 26).

### Re-lock characterization (2026-12-01)

Pair A-C, 10 MHz tone, 15 synced starts after each of 8 PLL re-locks (an RX
retune 1100 -> 1090 MHz re-runs `DynamicPLLConfig` on both tiles):

| Lock | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | All |
|---|---|---|---|---|---|---|---|---|---|
| Skewed / usable | 1/5 | 0/10 | 4/9 | 1/10 | 1/10 | 0/6 | 0/8 | 0/8 | 7/66 |

Every skew is exactly 2 samples (one ADC clock). The rate varies with the
lock (half the locks show none, one shows 4 of 9), which supports the
hypothesis that it depends on the tile clocks' relative phase set at each
PLL lock. With this many starts per lock the dependence is likely but not
proven; "usable" counts only starts where the lossy packet sampling caught
matching packets on both streams.

### Impact

- Single-tile use (A with B, or C with D) is not affected.
- Cross-tile coherent processing (A or B with C or D) can be off by one
  ADC clock on some starts, in both capture modes. Synced mode reduces how
  often, it does not guarantee alignment.

### Workaround

- Verify cross-tile alignment per start with a common reference signal
  when it matters, and restart the capture if it is off.
- A real fix needs deterministic cross-tile alignment: RFDC multi-tile
  synchronization (MTS with SYSREF) or a release that crosses into both
  tile clocks deterministically. Planned with the F6 Tier B/C follow-up.

## KB-2: the 10G TX path has no headroom for a saturated fifth source

| | |
|---|---|
| Affects | `axis_switch_0` input S04 (`arp_icmp_handler_0` replies) |
| Streams | all four ADC streams (push-back on `adc_to_udp_stream`) |
| Size | about 18% of the 10G link is free with four streams |
| Rate | never with the real handler; only with a source that is always valid |
| Status | accepted design limit (found in simulation, step 6 of the ARP plan) |

### Symptom

In the TX chain simulation
(`boards/RFSoC4x2/mep-sdr/sim/tx_chain/sim_tx_chain.bash`), a synthetic
source on the fifth switch input that sends 1514-byte frames back to back
without pause makes the stream FIFOs push back on the streams (check T3).
Frames are still intact and in order; on hardware, push-back on
`adc_to_udp_stream` loses samples.

### Measurement (simulation, 2026-12-02, 2 ms of traffic per run)

| Run | Fifth input | Link use | Push-back cycles |
|---|---|---|---|
| `none` | idle | 81.8% | 0 |
| `saturated` | always-valid 1514-byte frames | 99.1% | 258659 |
| `handler_flood_fast` | real handler, 1514-byte pings at line rate | 90.1% | 0 |
| `handler_flood_max` | real handler, 2048-byte pings at line rate | 92.8% | 0 |
| `handler_arp_flood` | real handler, pings at line rate plus an ARP request every ~0.7 us | 91.4% | 0 |

Under the line-rate floods the handler answered 127 requests and dropped
the rest while busy (1436 of 1563, and 1094 of 1221).

### Cause

The four streams use about 82% of the link, and the round-robin switch
gives every waiting input a turn, so a source that is always ready takes
more than the free 18%. The real handler is not such a source: it holds
one reply at a time and accepts the next request only after that reply
has left, so it cannot keep its input requesting.

### Impact

- None with the current design: no host traffic makes the handler exceed
  the free share.
- Any future source on the switch (another responder, a larger reply
  buffer, several replies in flight) must keep its rate below the free
  share, or the ADC streams lose samples.

### Workaround

- Not needed for the handler. A future source needs a rate limit, or a
  switch arbitration that gives the streams priority.
- The saturated runs stay in the simulation as a report
  (`TX_CHAIN_LIMIT` line) so a change in headroom is visible.

## KB-3: start timestamps are one second high if the PPS edge is not on the system second

| | |
|---|---|
| Affects | `capture_next_pps` and `capture_synced_pps` (the `sample_idx` of every packet) |
| Streams | all four, by the same amount |
| Size | exactly one second (`f_s` samples) |
| Rate | test setup: 7 of 10 legacy starts, and starts in both modes in HW8; deployed setup: none expected |
| Status | open; test-setup condition, safeguard not implemented |

### Symptom

The first packet of a capture carries `sample_idx = (t + 1) * f_s`, where `t`
is the board's system-time second when the start was commanded. On the test
bench some captures are labelled one second later than the PPS edge they
actually started on. Sample continuity, the `D` invariant and cross-stream
alignment are not affected; only the absolute time label is.

### Measurement (hardware tests HW1, HW8, 2026-12-01)

The test GPSDO's PPS edge arrives about 0.25 s after each NTP second (the
first packet of every start is at second + 0.253 s on the capture host): the
GPSDO is not UTC-aligned, and the board and the capture host keep time from
network NTP. 7 of 10 legacy starts were labelled one second high; HW8 shows
the flip in both start modes.

### Cause

`_write_next_pps_sample_offset` (`src/mep_rfsoc_sdr/capture_control.py`)
waits for the first half of a system-time second, then labels the capture
`int(now) + 1` and arms it for the next PPS edge. That is right only when
the PPS edge falls on the system second (board clock within about 0.1 s of
the PPS). With the edge 0.25 s into the second, a start armed before that
edge begins one second earlier than its label.

### Impact

- Deployed systems take the capture host's time from GPS PPS over UART,
  the board's NTP from the capture host, and the RFSoC PPS from the same
  GPS, so the edge is on the second and labels are right.
- On any setup whose PPS is not aligned to the board's clock, absolute
  timestamps can be one second off. Relative timing within a capture is
  correct.

### Workaround

- For representative tests use a GPS-locked GPSDO, or the same GPS PPS
  that disciplines the board's clock.
- Possible safeguard (not implemented): at arm time, measure the PPS edge
  against system time (`PPS_COUNTER` or the PPS sync controller's
  `pps_sequence`) and warn or refuse a timed start if it is more than
  about 50 ms off the second.


## KB-4: the first packet of a PPS-aligned start begins with 2 zero and 14 stale samples

| | |
|---|---|
| Affects | `capture_synced_pps` in direct mode, and every start on the 2026-12-02 image (2-word RFDC); filtered mode: the 2 zero samples only |
| Streams | all four |
| Size | samples 0-1 of packet 0 are zero; samples 2-15 (7 ADC clocks) carry the right amplitude but come from another time; from sample 16 on the stream is continuous |
| Rate | every start whose packet 0 is received |
| Status | open; found 2026-12-04 |

### Symptom

A tone captured from loopback L1 fits a single continuous sinusoid from
sample 16 of packet 0 onwards. Samples 0-1 are exactly zero; samples 2-15 have
the tone's amplitude but not its phase. The headers do not show it.

### Measurement (2026-12-04, 300 MHz loopback, 5 MHz tone)

| Image | Mode | Starts with packet 0 | Zero samples | Stale samples |
|---|---|---|---|---|
| 2026-12-04 (decim4_iq) | direct | 6 of 6 | 0-1 | 2-15 |
| 2026-12-04 (decim4_iq) | filtered | 5 of 6 | 0-1 | none |
| 2026-12-02 reference | (direct only) | 6 of 10 | 0-1 | 2-15 |

### Cause (partly known)

- The two zeros come after the decimator (they are there in filtered mode
  too), most likely from `adc_to_udp_stream`'s first beat of packet 0. The
  same packet carries the stale `first_sample_adc_clock` that the test tools
  already skip.
- The 7 stale beats come from the RFDC read side after its AXIS reset is
  released. In filtered mode the decimator's 17-beat flush discards them.

### Impact

A capture that must begin exactly at the PPS edge has 16 unusable samples
(250 ns) in direct mode, and 2 (31 ns) in filtered mode, at the start of
packet 0.

### Workaround

Discard the first 16 samples of packet 0 in direct mode, or the first 2 in
filtered mode.

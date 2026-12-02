# Known bugs

Open problems found on hardware, and accepted design limits found in
simulation, that are not fixed in this branch. Each entry gives the symptom,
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

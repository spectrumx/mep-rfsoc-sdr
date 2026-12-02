# S01 AXI4-Stream Non-Standard TREADY Behavior

## Affected Interface

- IP: `adc_to_udp_stream`
- HDL: `hdl/adc_to_udp_stream_v1_0.v`
- Interface: S01 AXI4-Stream slave input
- Affected signals: `s01_axis_tvalid`, `s01_axis_tready`, `s01_axis_tdata`

## Non-Standard Behavior

The S01 input does not fully follow the AXI4-Stream convention that every cycle with `TVALID && TREADY` represents a beat that is accepted, stored, and later emitted.

In this IP:

- `s01_axis_tready` is tied high.
- FIFO writes are gated by `s01_axis_tvalid`, selected FIFO readiness, and ping-pong buffer selection.
- Internal reset-busy and buffer-management windows can prevent a valid beat from being written even while `s01_axis_tready` remains high.
- Low-`TVALID` cycles are ignored and are not written into either FIFO.
- `received_counter_s01` advances on `s01_axis_tvalid && s01_axis_tready`; because `s01_axis_tready` is tied high, it counts valid source beats, not confirmed FIFO writes.

The important integration consequence is that `s01_axis_tready` does not prove that a sample was stored.

## Integration Guidance

Use this IP only where the upstream source can tolerate non-storing windows while `s01_axis_tready` remains high.

Do not rely on S01 for:

- Lossless storage of every `TVALID && TREADY` beat.
- Backpressure during internal reset-busy or buffer-management windows.
- Receive-counter values that exactly match payload FIFO write count.
- AXI4-Stream compliance checks that require every accepted S01 beat to appear in the M00 packet payload.

If the upstream source cannot tolerate dropped beats, add buffering, gating, or a protocol adapter outside this IP. Treat `s01_axis_tready` as a source-advance signal, not as a confirmed-storage signal.

# Ping-Pong FIFO Overflow Is Not Flagged

## Affected Logic

- IP: `adc_to_udp_stream`
- HDL: `hdl/adc_to_udp_stream_v1_0.v`
- Instances: `fifo_0_inst`, `fifo_1_inst` (`xpm_fifo_async`, 2048 x 64 bits)
- Affected signals: the FIFOs' `overflow` outputs are not connected

## Behavior

Each S01 fill writes one packet (1024 beats, `prog_full`) into one FIFO while
the other is read out on M00. If a FIFO is still being drained when the
other FIFO fills, writes continue into the full FIFO and `xpm_fifo_async`
drops beats once it is full. Nothing records the drop: there is no status
bit, and `sample_idx` is derived from the packet count, so the dropped
samples appear as a silent discontinuity in the payload data.

## Why It Does Not Occur in the RFSoC4x2 Design

- Fill rate: 64 bits at the RFADC fabric clock. The Python control
  reprograms the ADC PLLs to 1024 MS/s at startup (`set_adc_nco`), which
  makes that clock 32 MHz, so one 1024-beat fill takes 32 us. (The block
  design's build-time default, 1.2288 GS/s, would give 38.4 MHz and 26.7 us.)
- Drain rate: 64 bits at the Ethernet TX clock (156.25 MHz), so one
  1038-beat packet takes 6.6 us when `m00_axis_tready` is high.
- Each M00 output feeds a packet-mode `axis_data_fifo` that is 8192 beats
  deep (about 7.9 packets) before the 4-input `axis_switch` and the 10G MAC.

The internal FIFO therefore drains about five times faster than it fills,
and only stalls when its downstream `axis_data_fifo` is full. That requires
the 10G link to fall behind for a sustained period. With all four channels
enabled the link carries four frames every 32 us, each 8298 bytes plus the
4-byte FCS, 8-byte preamble and 12-byte inter-frame gap (8322 bytes on the
wire): about 8.3 Gb/s, or 83% of the 10 Gb/s line rate. At the build-time
default rate the same traffic would need 99.9% of line rate, with almost no
margin.

## Integration Guidance

- Do not raise the per-channel sample rate, add channels to the same link,
  or reduce the downstream FIFO depth without re-checking this budget.
- If any of those change, connect the `overflow` outputs to a sticky status
  bit readable over AXI before relying on payload continuity.

# Addresses Come From Ports; Unresolved Packets Are Dropped

## Affected Interface

- Inputs `src_mac`, `src_ip`, `dst_ip`, `dst_mac`, `dst_valid`, sampled on
  `m00_axis_aclk` with no synchronizer.
- Register `DROPPED_NO_DST` (0x40, read-only). Offsets 0x0C-0x18 (the former
  `ETH_DST_MAC_LSB/MSB`, `IP_SRC_ADDR`, `IP_DST_ADDR`) are reserved: they read
  0 and ignore writes.

## Behavior

- The Ethernet and IPv4 addresses and the IPv4 header checksum are taken
  from the ports when each packet's header is built, together with
  `dst_valid`. A change of the ports takes effect at the next packet; a
  packet never mixes old and new addresses.
- A packet whose header is built while `dst_valid` is low is not sent: no
  beat is presented on M00, its payload drains from the ping-pong FIFO as if
  every beat were accepted, `packet_idx` and `sample_idx` advance (the
  receiver sees a gap of whole packets), and `DROPPED_NO_DST` counts it.
  The stream never sends to a broadcast or unresolved address.

## Integration Guidance

Drive the ports from `arp_icmp_handler` (which changes `src_ip`, `dst_ip`
and `dst_mac` only together with `dst_valid`, on its `tx_aclk`), and clock
M00 from the same `tx_aclk`. Driving them from another clock domain needs a
synchronizer outside this IP.

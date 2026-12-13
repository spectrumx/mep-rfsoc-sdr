# adc_to_udp_stream — ADC samples to UDP packets on the 10G link

One instance per ADC channel (`adc_to_udp_stream_A` to `_D`), between the
channel's `axis_subset_converter` (S01, 64-bit I/Q beats on the RFDC tile
clock) and its `axis_data_fifo` in front of the 10G switch and MAC (M00, on
the Ethernet TX clock). Software controls it over AXI4-Lite (S00); the
Ethernet and IPv4 addresses come from `arp_icmp_handler`. Interface and
labels: [Control service ICD](../../../docs/interface/mqtt_control_interface.md).

- **Packets:** each packet carries 4096 16-bit words (2048 complex
  samples) from one ping-pong FIFO fill, behind Ethernet, IPv4, UDP and a
  64-byte radio header: 8298 bytes in 1038 beats of 64 bits, the last with
  `tkeep` 0x03. The radio header layout is the `RfPktHeader` struct in the
  top-level HDL's banner (sample index, sample rate, frequency index,
  sample format, first-sample and PPS ADC clock counts).
- **Capture start:** `CTRL` bit 0 (`user_reset`) holds the stream in reset;
  clearing it starts capture at once. Setting bit 1 (`enable_next_pps`)
  with bit 0 starts capture on the next PPS edge (`pps_tile`, the tile's
  PPS strobe from `pps_sync_ctrl`, synchronous to the S01 clock), after which
  the IP clears both bits.
- **Addresses:** taken from the `src_mac`, `src_ip`, `dst_ip`, `dst_mac`
  and `dst_valid` ports when each packet's header is built; a packet built
  while `dst_valid` is low is dropped and counted in `DROPPED_NO_DST` (see
  Errata).
- **Clock domains:** S00 (AXI, registers), S01 (ADC, capture and PPS
  timing) and M00 (Ethernet TX, packet builder and output). Two
  `xpm_fifo_async` ping-pong buffers carry the samples from S01 to M00.
- **Resources (out of context):** about 1,600 LUTs, 3,180 registers and
  8 block RAM tiles per instance.

## Registers

| Offset | Register | Access | Reset | Definition |
|---:|---|---|---|---|
| `0x00` | `CTRL` | RW | `0x1` | Bit 0 `user_reset`, bit 1 `enable_next_pps` (cleared by the IP when the armed PPS arrives) |
| `0x04` | `FREQUENCY_IDX` | RW | 0 | Frequency metadata for the radio header (kHz) |
| `0x08` | `RECEIVED_COUNTER` | RO | 0 | Valid S01 beats received (see Errata) |
| `0x0C`–`0x18` | reserved | – | 0 | Read 0, writes ignored (formerly the address registers) |
| `0x1C` | `IP_SRC_PORT` | RW | 60133 | UDP source port (bits 15:0) |
| `0x20` | `IP_DST_PORT` | RW | 60133 | UDP destination port (bits 15:0) |
| `0x24`, `0x28` | `SAMPLE_IDX_OFFSET_LSB/MSB` | RW | 0 | 64-bit offset added to the packet-count sample index |
| `0x2C` | `PPS_COUNTER` | RO | 0 | PPS rising edges counted on the ADC clock |
| `0x30`, `0x34` | `SAMPLE_RATE_NUM_LSB/MSB` | RW | 1228800000 | Sample-rate numerator for the radio header |
| `0x38`, `0x3C` | `SAMPLE_RATE_DEN_LSB/MSB` | RW | 16 | Sample-rate denominator for the radio header |
| `0x40` | `DROPPED_NO_DST` | RO | 0 | Packets not sent because the destination was unresolved |

The UDP ports and the sample-index offset are not cleared by
`s00_axi_aresetn`; they hold their power-up values until written. Writes
use `WSTRB`; unsupported offsets complete with an OKAY response.

## Structure

The top level connects four single-clock modules and holds every
clock-domain crossing (the ping-pong FIFOs, XPM handshakes, the Gray-code
counter and the two-flop synchronizers). A few signals cross without a
synchronizer; the top level marks each one "unsynchronized", and
[known bugs](../../../docs/known_bugs.md) KB-13 to KB-15 describe them.

| Module | Clock | Contents |
|---|---|---|
| `adc_to_udp_stream_regs` | S00 | AXI4-Lite registers, PPS start of CTRL |
| `adc_to_udp_stream_capture` | S01 | ADC clock count, PPS edges and count, next-PPS start; ping-pong writes, drain resets, received-beat count, first-sample timestamps |
| `adc_to_udp_stream_header` | M00 | Ethernet, IPv4, UDP and radio header; header snapshot per packet |
| `adc_to_udp_stream_tx` | M00 | Fill detect, beat sequencer, FIFO reads, AXI4-Stream output, `DROPPED_NO_DST` |

## Files

| File | Purpose |
|---|---|
| `hdl/adc_to_udp_stream.v` | Top level: module instances, ping-pong FIFOs, clock-domain crossings |
| `hdl/adc_to_udp_stream_{regs,capture,header,tx}.v` | The four single-clock modules (see Structure) |
| `hdl/clock_cycle_counter.v` | Free-running clock-cycle counter (ADC clock count) |
| `hdl/reset_clock_sync.v`, `hdl/signal_clock_sync.v` | Two-flop synchronizers |
| `hdl/adc_to_udp_stream_props.vh` | Property macros for the formal proofs (in `_tx` and `_regs`) |
| `hdl/*_tb.sv`, `hdl/sim_*.bash` | Testbenches and their scripts (see Verification) |
| `hdl/adc_to_udp_stream_trace.svh`, `hdl/compare_traces.bash` | Port traces for showing that an RTL change keeps the behavior |
| `hdl/formal/`, `hdl/formal_adc_to_udp_stream.bash` | Formal proofs of the output and register rules |
| `hdl/check_ip_package.bash`, `.tcl` | IP package and out-of-context synthesis check |
| `sim/*.wcfg` | xsim wave-window layouts, loaded by the scripts' `--gui` option |

## Verification

| Command | Checks | Pass marker |
|---|---|---|
| `hdl/sim_adc_to_udp_stream.bash` | stimulus only: PPS-gated start, reset, restart, a TREADY stall; no checks | `ADC_TO_UDP_STREAM_RUN_COMPLETE` |
| `hdl/sim_adc_to_udp_stream_axi.bash` | S00 registers: reset values, read/write, WSTRB, AW/W ordering, backpressure, reset mid-transaction, CTRL PPS clear, S01 counters | `ADC_TO_UDP_STREAM_AXI_PASS` |
| `hdl/sim_adc_to_udp_stream_axis.bash` | S01 TVALID bubbles, M00 TREADY stalls, TVALID-first sink, packet length, contiguous samples, address modes (resolved, dropped, changed mid-packet) | `ADC_TO_UDP_STREAM_AXIS_PASS` |
| `hdl/sim_check_udp_packet.bash` | packets 1-3 byte by byte: Ethernet, IPv4, UDP and radio headers, payload | `CHECK_UDP_PACKET_PASS` |
| `hdl/sim_check_udp_packet_tvalid.bash` | as above with periodic S01 TVALID gaps | `CHECK_UDP_PACKET_TVALID_PASS` |
| `hdl/sim_adc_to_udp_stream_header.bash` | header module alone: 4000 random headers compared byte for byte with a reference built from the specification; self-test | `ADC_TO_UDP_STREAM_HEADER_PASS` |
| `hdl/formal_adc_to_udp_stream.bash` | SymbiYosys: f1 AXI4-Stream output rules (`_tx`), f2 AXI4-Lite register rules (`_regs`); self-tests and covers | `ADC_TO_UDP_STREAM_FORMAL_PASS` |
| `hdl/compare_traces.bash record\|check` | runs the five top-level sims and records, or compares against, their cycle-exact port traces | `ADC_TO_UDP_STREAM_TRACES_MATCH` |
| `hdl/check_ip_package.bash` | IP integrity, catalog, out-of-context synthesis, utilization | `ADC_TO_UDP_STREAM_IP_PACKAGE_OK` |

All scripts print `SIM CHECK OK: <marker>` on success. The simulations and
the package check need Vivado 2024.1; the formal proofs need OSS CAD Suite.

### `hdl/sim_adc_to_udp_stream_header.bash`

Unit simulation of `adc_to_udp_stream_header`. Random values go into every
header source (addresses, UDP ports, packet index, sample-index offset,
sample rate, frequency index, timestamps, PPS clock count, carried payload
bytes, `dst_valid`); after each load all 14 header beats are compared with a
reference the testbench builds from the specification: Ethernet II, IPv4
(RFC 791, with its own RFC 1071 checksum, checked to verify), UDP and the
`RfPktHeader` struct. It also checks `pkt_send`, that the beats hold between
loads, and that they follow their sources while a reset is active. The
self-test run corrupts the reference checksum and must be detected. Byte 81
(`samples_per_adc_clock`) is not compared: the hardware sends 0
([KB-12](../../../docs/known_bugs.md#kb-12-the-radio-headers-samples_per_adc_clock-field-is-always-0)).

### `hdl/formal_adc_to_udp_stream.bash`

SymbiYosys proofs by k-induction on the two single-clock modules that face
an AXI bus; the properties are inside the modules (`ifdef FORMAL`).

- *f1, `adc_to_udp_stream_tx`:* a presented M00 beat stays presented and
  unchanged until TREADY, unless a new packet starts during the stall (the
  ping-pong overflow case, see Errata); TKEEP is all ones except 0x03 on the
  last beat; TLAST only on a presented beat; TUSER 0; nothing is presented
  for a dropped packet; never both FIFOs read at once, and a FIFO is read
  only when the output register can take the word. It assumes what the top
  level guarantees: the synchronized capture enable falls only while
  `user_reset` is set, `pkt_send` changes only at a header load, and the
  `*_dly` inputs are two-cycle delays. The payload is reduced to 16 words so
  a whole packet fits the cover depth.
- *f2, `adc_to_udp_stream_regs`:* BVALID, and RVALID with RDATA, stay until
  accepted; responses are OKAY; no write is accepted while its response is
  pending and no read while a read response is; a write response only after
  both its AW and W; `FREQUENCY_IDX` changes only by a write to its offset,
  takes the WSTRB merge, and reads back its value; reserved offsets read 0;
  an armed PPS clears `user_reset` and `enable_next_pps`.

Each group has a self-test (a deliberately wrong property that must fail)
and a cover task. The script proves a staged copy of `_tx` without
`or negedge rstn` in its sensitivity lists: Yosys cannot map blocks that
combine that asynchronous reset with a synchronous `user_reset` condition,
and the formal model treats asynchronous resets as synchronous anyway.

### `hdl/compare_traces.bash`

Runs the five top-level simulations with `+TRACE` and writes one line per M00
clock cycle with TVALID high and one per AXI read response, with cycle
numbers (format in `hdl/adc_to_udp_stream_trace.svh`). `record` saves them
as the baseline in `.cache/adc_traces/`; `check` reruns and requires every
trace to be identical. Use it to show that a restructuring of the RTL leaves
the behavior at the ports unchanged.

## Errata

### S01 AXI4-Stream Non-Standard TREADY Behavior

#### Affected Interface

- IP: `adc_to_udp_stream`
- HDL: `hdl/adc_to_udp_stream_capture.v`
- Interface: S01 AXI4-Stream slave input
- Affected signals: `s01_axis_tvalid`, `s01_axis_tready`, `s01_axis_tdata`

#### Non-Standard Behavior

The S01 input does not fully follow the AXI4-Stream convention that every cycle with `TVALID && TREADY` represents a beat that is accepted, stored, and later emitted.

In this IP:

- `s01_axis_tready` is tied high.
- FIFO writes are gated by `s01_axis_tvalid`, selected FIFO readiness, and ping-pong buffer selection.
- Internal reset-busy and buffer-management windows can prevent a valid beat from being written even while `s01_axis_tready` remains high.
- Low-`TVALID` cycles are ignored and are not written into either FIFO.
- `received_counter` (in `adc_to_udp_stream_capture`) advances on `s01_axis_tvalid && s01_axis_tready`; because `s01_axis_tready` is tied high, it counts valid source beats, not confirmed FIFO writes.

The important integration consequence is that `s01_axis_tready` does not prove that a sample was stored.

#### Integration Guidance

Use this IP only where the upstream source can tolerate non-storing windows while `s01_axis_tready` remains high.

Do not rely on S01 for:

- Lossless storage of every `TVALID && TREADY` beat.
- Backpressure during internal reset-busy or buffer-management windows.
- Receive-counter values that exactly match payload FIFO write count.
- AXI4-Stream compliance checks that require every accepted S01 beat to appear in the M00 packet payload.

If the upstream source cannot tolerate dropped beats, add buffering, gating, or a protocol adapter outside this IP. Treat `s01_axis_tready` as a source-advance signal, not as a confirmed-storage signal.

### Ping-Pong FIFO Overflow Is Not Flagged

#### Affected Logic

- IP: `adc_to_udp_stream`
- HDL: `hdl/adc_to_udp_stream.v`
- Instances: `fifo_0_inst`, `fifo_1_inst` (`xpm_fifo_async`, 2048 x 64 bits)
- Affected signals: the FIFOs' `overflow` outputs are not connected

#### Behavior

Each S01 fill writes one packet (1024 beats, `prog_full`) into one FIFO while
the other is read out on M00. If a FIFO is still being drained when the
other FIFO fills, writes continue into the full FIFO and `xpm_fifo_async`
drops beats once it is full. Nothing records the drop: there is no status
bit, and `sample_idx` is derived from the packet count, so the dropped
samples appear as a silent discontinuity in the payload data.

#### Why It Does Not Occur in the RFSoC4x2 Design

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

#### Integration Guidance

- Do not raise the per-channel sample rate, add channels to the same link,
  or reduce the downstream FIFO depth without re-checking this budget.
- If any of those change, connect the `overflow` outputs to a sticky status
  bit readable over AXI before relying on payload continuity.

### Addresses Come From Ports; Unresolved Packets Are Dropped

#### Affected Interface

- Inputs `src_mac`, `src_ip`, `dst_ip`, `dst_mac`, `dst_valid`, sampled on
  `m00_axis_aclk` with no synchronizer.
- Register `DROPPED_NO_DST` (0x40, read-only). Offsets 0x0C-0x18 (the former
  `ETH_DST_MAC_LSB/MSB`, `IP_SRC_ADDR`, `IP_DST_ADDR`) are reserved: they read
  0 and ignore writes.

#### Behavior

- The Ethernet and IPv4 addresses and the IPv4 header checksum are taken
  from the ports when each packet's header is built, together with
  `dst_valid`. A change of the ports takes effect at the next packet; a
  packet never mixes old and new addresses.
- A packet whose header is built while `dst_valid` is low is not sent: no
  beat is presented on M00, its payload drains from the ping-pong FIFO as if
  every beat were accepted, `packet_idx` and `sample_idx` advance (the
  receiver sees a gap of whole packets), and `DROPPED_NO_DST` counts it.
  The stream never sends to a broadcast or unresolved address.

#### Integration Guidance

Drive the ports from `arp_icmp_handler` (which changes `src_ip`, `dst_ip`
and `dst_mac` only together with `dst_valid`, on its `tx_aclk`), and clock
M00 from the same `tx_aclk`. Driving them from another clock domain needs a
synchronizer outside this IP.

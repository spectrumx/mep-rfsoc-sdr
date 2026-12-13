# start_capture_rx.py MQTT Interface Control Document (ICD)

## Overview

`start_capture_rx.py` exposes an MQTT-based command interface for runtime control of the RFSoC RX capture pipeline. The service name is `rfsoc`.

## Connection Parameters

| Parameter | Value |
|---|---|
| Broker | `192.168.20.1` |
| Port | `1883` |
| Client ID | `rfsoc` |
| QoS | `0` |
| Keepalive | `60 s` |

## Topics

| Direction | Topic | Description |
|---|---|---|
| Subscribe | `rfsoc/command` | Incoming JSON commands |
| Publish | `rfsoc/status` | Retained status telemetry |

## Command Message Format

Commands are published to `rfsoc/command` as JSON objects with two fields:

| Field | Type | Description |
|---|---|---|
| `task_name` | string | Command identifier (required) |
| `arguments` | string | Space-delimited arguments (command-dependent) |

## Commands

| task_name | arguments | Description |
|---|---|---|
| `reset` | — | Reset all active channels, stopping capture and setting `state_RX` to `inactive`. Leaves the PPS sync controller as configured. |
| `capture` | — | Immediately start capture on all active channels with sample index reset to zero. Puts the PPS sync controller in bypass first. |
| `capture_next_pps` | — | Legacy: arm capture to start on the next PPS edge using the stream's next-PPS gate. Sample index is set to `(epoch_s + 1) * f_s + 2 * L` (see "Sample labels" below). Puts the PPS sync controller in bypass first. |
| `capture_synced_pps` | — | Synchronized: start capture on the next PPS edge with the PPS sync controller releasing both RFDC tiles on that edge (no legacy gate). Sample index as for `capture_next_pps`, with this start's latency `L`. Requires a bitstream with `pps_sync_ctrl_0`. |
| (all three starts) | — | First wait up to `--arp-timeout` (default 3 s) for the destination to answer ARP. If it does not, nothing changes, `network.last_error` names the destination, and the status is published. |
| `set` | `freq_metadata <freq_hz>` | Update the frequency metadata register (`FREQUENCY_IDX`) on all active channels to `round(freq_hz / 1e3)` kHz. Does not reconfigure the ADC NCO. |
| `set` | `freq_IF <freq_mhz>` | Retune the ADC NCO on all four tile/block pairs to the RF frequency `freq_mhz` (non-negative; the NCO sign follows the Nyquist zone), update sample rate metadata, and update frequency metadata. Frequency is rounded to kHz precision. |
| `set` | `capture_mode <filtered\|direct>` | Switch the ADC capture mode (see "Capture modes" below). Only while `state_RX` is `inactive`. Reconfigures both ADC tiles and the decimators, retunes the NCOs for the new ADC rate, and checks the read-back; on failure `state` is `error` and RX stays in reset. Bitstreams without decimators accept `direct` only. |
| `set` | `channel <ch_list>` | Set active channels to a comma-separated list (e.g., `A,B,C,D`). Resets all channels after updating the channel set. |
| `set` | `tx_center_freq <mhz>` | Set the TX DAC RFDC mixer/NCO center frequency on all TX channels. Clean output needs a carrier in a usable band of the 4096 MSPS DAC: 0-1843 MHz, or 2253-3891 MHz (second Nyquist zone, mix-mode); other carriers are allowed (the output is then a DAC image) and `tx_band` reports where the carrier lies. |
| `set` | `tx_offset_freq <mhz>` | Set the TX function-generator baseband offset frequency. Magnitude must be less than 32 MHz. |
| `set` | `tx_amplitude <bins>` | Set the TX waveform peak amplitude in DAC bins (0..8191). |
| `set` | `tx_dac_rate <msps>` | TX DAC sample rate: `4096` (default) or `3932.16`. Only with TX stopped. The 64 MSPS function generator feeds a fabric 4x interpolator and the RFDC's 16x (64x in all). For loopback tests: at 3932.16 the DAC's image (Fs - f) lands 163.84 MHz from the tone in the 4096 MSPS receiver instead of on it, and the generator's images (spaced 61.44 MHz) no longer land on the receive aliases (spaced 64 MHz). Only the DAC tiles' PLLs change; the ADCs are not touched. The TX offset limit becomes +-30.72 MHz; the offset is compensated so the tone stays where it is set. Startup option `--tx-dac-rate-mhz`. |
| `set` | `tx_channel <ch_list>` | Set TX DAC channel(s): `A`, `B`, or `A,B`. Affects subsequent `tx_center_freq`, `tx_offset_freq`, and `tx_amplitude` commands. |
| `set` | `dst_ip <a.b.c.d>` | Set the destination IPv4 address of the UDP streams (on the interface's subnet). Only while `state_RX` is `inactive`. The destination is resolved again by ARP. |
| `set` | `src_ip <a.b.c.d>` | Set the 10G interface's IPv4 address (stream source, ARP and ping). Only while `state_RX` is `inactive`. The destination is resolved again by ARP. |
| `clear_saturation` | — | Clear the decimators' and TX interpolators' sticky saturation flags (`decimator.saturated`, `decimator.tx_saturated`). Bitstreams with decimators only. |
| `get` | `tlm` | Request the current status telemetry to be published to `rfsoc/status`. `status`, `network`, `src_ip` and `dst_ip` do the same. |

## Status Telemetry

The `rfsoc/status` topic carries a retained JSON payload:

| Field | Type | Description |
|---|---|---|
| `state` | string | `starting`, `ready`, `active` (RX or TX active), `error`, or `offline` (on shutdown and disconnect/Will). |
| `state_RX` | string | `active` while RX capture is enabled or armed, otherwise `inactive`. |
| `state_TX` | string | `active` while TX is running, otherwise `inactive`. |
| `f_c_hz` | number | Current center frequency in Hz (from metadata). |
| `f_if_hz` | number | Current IF/NCO frequency in Hz. |
| `f_s` | number | Current output sample rate in Hz. |
| `pps_count` | integer | Monotonically increasing PPS counter (max across all channels). |
| `pps_sync` | object \| null | PPS sync controller status, or `null` if the bitstream has no controller. See below. |
| `network` | object \| null | 10G interface addresses and ARP state, or `null` if the bitstream has no `arp_icmp_handler_0`. See below. |
| `channels` | string[] | List of currently active channel identifiers (e.g., `["A", "B"]`). |
| `capture_mode` | string | `filtered` or `direct` (see "Capture modes"). Always `direct` on bitstreams without decimators. |
| `adc_sample_rate_mhz` | number | ADC sample rate of the current mode: 4096 (filtered) or 1024 (direct). `f_s` is 64 MSPS in both. |
| `decimator` | object \| null | Decimator read-back, or `null` if the bitstream has no decimators: `mode_filtered` and `saturated`, each per channel (`A`..`D`) booleans, and `tx_saturated` per DAC channel (`A`, `B`) for the TX interpolators. `saturated` and `tx_saturated` are sticky until `clear_saturation`. A full-scale tone never sets `tx_saturated` while it runs steadily, but TX start, stop and offset changes clip briefly in the interpolator and set it (measured at amplitudes 7000 and 8000), so send `clear_saturation` after the TX settings settle to watch the steady signal. |
| `tx_channels` | string[] | Currently active TX channel identifiers (e.g., `["A"]`). |
| `tx_center_freq` | number \| null | TX DAC NCO center frequency in MHz, or `null` if not set. |
| `tx_offset_freq` | number | TX function-generator baseband offset frequency in MHz. |
| `tx_amplitude_bins` | integer | TX waveform peak amplitude in DAC bins (0..8191). |
| `tx_dac_rate_mhz` | number | TX DAC sample rate in MSPS (4096 unless set otherwise). |
| `tx_band` | object \| null | Where `tx_center_freq` lies for the DAC: `nyquist_zone` (1, 2, ...) and `in_band` (inside 0-0.45 Fs or 0.55-0.95 Fs); `null` if no center is set. |

### `pps_sync` object

| Field | Type | Description |
|---|---|---|
| `mode` | string | `bypass` (legacy behavior, boot default) or `controlled`. |
| `armed` | boolean | Both RFDC tiles have acknowledged the current arm. |
| `arm_pending` | boolean | An arm has been issued and is not yet acknowledged by both tiles. |
| `started` | boolean | Both tiles were released by an accepted PPS. |
| `controlled_active` | boolean | The controller is in controlled mode. |
| `arm_generation` | integer | Generation number of the latest arm. |
| `pps_sequence` | integer | Count of PPS edges accepted by the controller. |
| `tile0`, `tile2` | object | Per tile: `armed`, `started`, `arm_generation`. |
| `tile0_pps`, `tile2_pps` | object | Per tile PPS edge detector: `phase` (0-7, the 3.9 ns step of the tile clock in which the last PPS edge arrived), `near_wrap` (phase 0 or 7), `edge_seen`, `fast_locked` (the tile's 256 MHz PPS sampling clock is locked), `edge_count` (PPS edges counted on the tile clock) and `phase_adjust` (0-7 fast cycles of delay the service set to keep the phase away from the wrap). |
| `errors` | object | Sticky flags: `late_arm` (always `false`: an arm that misses a PPS edge waits for the next one), `generation_mismatch`, `invalid_command`. |

### `network` object

| Field | Type | Description |
|---|---|---|
| `src_mac` | string | Interface MAC (fixed in the bitstream), e.g. `02:4d:45:50:00:01`. |
| `src_ip`, `dst_ip` | string | Interface and destination IPv4 addresses. |
| `dst_mac` | string \| null | Destination MAC found by ARP, or `null` while unresolved. |
| `resolved` | boolean | The streams have a destination MAC and send to it. |
| `stale` | boolean | Three or more requests in a row went unanswered; the last MAC is still used. |
| `reply_awaited` | boolean | A request is unanswered. |
| `unanswered_requests` | integer | Consecutive unanswered requests while resolved (saturates at 255). |
| `seconds_since_reply` | integer | Seconds since the last accepted ARP reply (saturates at 65535). |
| `arp_requests`, `arp_resolves` | integer | ARP requests sent and replies accepted. |
| `dropped_no_dst` | object | Per channel (`A`..`D`): packets not sent because the destination was unresolved. |
| `last_error` | string \| null | Why the last capture start was refused, or `null`. |

## Capture modes

Bitstreams with the `decim4_iq` decimators (`axi_gpio_decim` in the overlay)
run the ADCs in one of two modes. Both deliver 64 MSPS I/Q, 2 samples per
32 MHz clock, so packets and headers are the same.

| | `filtered` (default) | `direct` |
|---|---|---|
| ADC sample rate | 4096 MSPS | 1024 MSPS |
| Decimation | RFDC 16x, then the fabric FIR2 + FIR1a 4x | RFDC 16x |
| Passband / alias rejection | +-25.6 MHz flat within 0.001 dB; aliases <= -89 dB (the same filters as the RFDC's own last two stages) | today's RFDC response |
| Synced start latency `L` | 35 ADC clocks (9 + 17-beat filter flush + 9-clock pipeline) | 9 ADC clocks |
| Use | default | captures that must start at the PPS edge with the shortest delay |

After any break in the RFDC stream (capture start, retune, mode change) the
filtered mode withholds its first 17 output beats until the filter holds only
fresh samples, so no partial filter output is sent.

The header's sample-rate fields stay `1024000000 / 16` (64 MSPS) in both modes.

## Sample labels

`sample_idx` of a synced capture counts samples from the PPS edge at the
board's PPS connector: index `n * f_s` is the sample taken at a PPS edge. A
sample takes about 1 us to travel from the ADC input to the stream, so the
label of a synced start's first sample is the start latency less that
time: about 18 samples after the PPS edge in `filtered` mode, and about 36
samples before it in `direct` mode, where the start latency is shorter.
Legacy next-PPS starts are labelled from the start latency alone (see
below). `capture` (immediate) starts at 0.

### Synced start (`capture_synced_pps`)

The PPS input reaches the fabric through the board's comparator (pin AJ13).
Each ADC tile samples it on its own 256 MHz clock, 8 steps of 3.906 ns per
32 MHz tile clock, and takes the edge on a known tile clock edge. Both tiles
take the same PPS edge, and each releases its streams a fixed number of tile
clocks later. Every step has a fixed length:

| Step | `filtered` | `direct` |
|---|---|---|
| PPS connector to the comparator output (LMV7235, 75-150 ns; 102 ns assumed in the label) | same | same |
| Comparator output to the tile clock edge that takes the edge: `4 + phase_adjust + 8 - phase` steps of 3.906 ns (20-74 ns) | same | same |
| Tile clock edge to the first delivered sample (`L`) | 35 clocks (9 + 17-beat filter flush + 9-clock pipeline) | 9 clocks |
| Header `first_sample_adc_clock - pps_adc_clock` (`L - 2`; the stream stamps the PPS strobe 2 clocks after the tile edge) | 33 clocks | 7 clocks |

`phase` and `phase_adjust` are the tile's `tile0_pps` / `tile2_pps` fields.
Before a synced start the service reads each tile's phase; if it is within two
steps of the 7-to-0 wrap (0, 1, 6 or 7) it sets `phase_adjust` to move it to
4, then waits for an edge, so a PPS edge never lands next to a tile clock edge.
The first sample of each stream is then labelled

    (epoch_s + 1) * f_s + round(2 * (L + t_edge / 31.25 ns) - C)
    t_edge = 102 ns + (4 + phase_adjust + 8 - phase) * 3.906 ns

with that stream's tile's `phase` and `phase_adjust`, and `C` the measured
ADC-input-to-stream latency: 61.1 samples (`filtered`) and 62.7 samples
(`direct`), the calibration values at the top of `capture_control.py`.
Streams on tile 0
(C, D) and tile 2 (A, B) can start one sample apart in label. Measured on A
(tile 2) and C (tile 0) over 196 stream starts (176 filtered, 20 direct,
across 10 PLL relocks): the header latency was 33 clocks (filtered) and 7
clocks (direct) in every start, every label matched the formula, and a tone
sent to both tiles had the same A-C phase in every start of a lock to within
0.004 samples. When the edge sits on a step boundary, `phase` alternates
between two neighbouring values from one PPS to the next; the label then
moves by one sample from rounding.

### Legacy next-PPS gate (`capture_next_pps`)

The gate is in each stream, after the decimator, so its latency is the same
in both modes: the first sample is labelled `(epoch_s + 1) * f_s + 2 * 22`.
The gate opens 21 or 22 clocks after the stream's PPS strobe, varying from
start to start and between streams (both values on every stream in 101
starts), so a legacy start can be 2 samples off in label. The label also
leaves out the PPS input delay, the time to the tile clock edge (`t_edge`
above) and the ADC-to-stream latency, so the PPS edge falls 46 to 52 samples
after `n * f_s` in legacy captures
([KB-17](../known_bugs.md#kb-17-legacy-next-pps-labels-are-about-49-samples-late-and-vary-by-4)).

### Reference clock

Labels count `f_s` samples per PPS second, which holds only when the board's
clocks are locked to the same source as the PPS: the 10 MHz reference on the
CLK IN SMA (J14), used unless the service is started with
`--internal_clock`. With CLK IN connected, every PPS second held exactly
32,000,000 tile clocks over 10 minutes and the tile phases did not drift.
With it unplugged, the clocks ran about 83 ppm slow (31,997,330 to
31,997,336 tile clocks per second), the tile phases cycled through all eight
steps, and labels drift from the true sample count by about 5,300 samples
per second. The service does not report whether the reference is locked.

The label already includes the start latency and, for synced starts, the
ADC-to-stream latency, so receivers must not correct it again with the
header clock fields. How closely the labels match the PPS edge, measured
with the PPS on an ADC input, is in
[PPS timing performance](../testing/pps_performance.md).

## Will Message

On unexpected disconnect, the MQTT Will publishes to `rfsoc/status`:
```json
{"state": "offline"}
```

## 10G Data Interface: Addresses, ARP and Ping

The FPGA's 10G interface carries the UDP sample streams as unicast frames to
the destination host's MAC, which the FPGA finds by ARP. It never sends the
streams to the broadcast address. It also answers ARP requests for its IPv4
address and ICMP echo requests (ping) sent to it.

- **Addresses:** the interface MAC is fixed in the bitstream (default
  `02:4d:45:50:00:01`, a locally administered address; set per build with
  `make build ETH_MAC=...`). The interface IP (default 192.168.4.99) and the
  destination IP (default 192.168.4.1) are set with `set src_ip` / `set
  dst_ip` or the `--src-ip` / `--dst-ip` service options. Every board on one
  LAN needs its own `ETH_MAC`.
- **Subnet:** the destination must be on the interface's subnet; there is
  no gateway. The capture host must own the destination IP on its 10G
  interface and answer ARP for it (the Linux default).
- **Resolution:** the FPGA sends an ARP request for the destination after
  startup and after any address change, every second until it is answered,
  then every 60 s. The refresh also keeps a switch from forgetting the
  capture host's port. If refreshes go unanswered the last MAC is kept
  (`stale`) and requests go every second.
- **Before resolution:** the streams send nothing; each packet built while
  the destination is unresolved is counted in `dropped_no_dst`. Capture
  starts wait for resolution (see Commands). The initial capture at service
  startup does the same; if the destination does not answer, the service
  still comes up (`ready`) with capture held in reset and `network.last_error`
  set, and a later start command retries.
- **Ignored:** broadcast pings, IP options and fragments, and requests that
  arrive while a reply is pending (one reply at a time; see
  `boards/ip/arp_icmp_handler/README.md` for the register map, counters
  and limits).
- **Security:** like any ARP client, the FPGA believes the first host on the
  LAN that answers for the destination IP. Use a dedicated link or VLAN
  where that matters.

## Notes

- The `capture_next_pps` and `capture_synced_pps` commands wait for the fractional second to drop below 0.5 before arming, then sleep an additional 100 ms. The sample index offset is computed from `epoch_s + 1`.
- Only one PPS mode is active at a time: `capture` and `capture_next_pps` return the PPS sync controller to bypass, and `capture_synced_pps` puts it in controlled mode. `reset` changes neither.
- `capture_synced_pps` fails (status reason `unexpected command failure`) if the controller does not acknowledge the arm within 100 ms.
- The `set freq_IF` command rounds the requested frequency to 3 decimal places (kHz precision) before applying.
- Unknown `set` parameters log a warning and are ignored.
- Commands missing `task_name` log a warning and are ignored.

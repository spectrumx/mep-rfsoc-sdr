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
| `capture_next_pps` | — | Legacy: arm capture to start on the next PPS edge using the stream's next-PPS gate. Sample index is set to `floor((epoch_s + 1) * f_s)`. Puts the PPS sync controller in bypass first. |
| `capture_synced_pps` | — | Synchronized: start capture on the next PPS edge with the PPS sync controller releasing both RFDC tiles on that edge (no legacy gate). Same timing and sample index as `capture_next_pps`. Requires a bitstream with `pps_sync_ctrl_0`. |
| `set` | `freq_metadata <freq_hz>` | Update the frequency metadata register (`FREQUENCY_IDX`) on all active channels to `round(freq_hz / 1e3)` kHz. Does not reconfigure the ADC NCO. |
| `set` | `freq_IF <freq_mhz>` | Retune the ADC NCO on all four tile/block pairs to the RF frequency `freq_mhz` (non-negative; the NCO sign follows the Nyquist zone), update sample rate metadata, and update frequency metadata. Frequency is rounded to kHz precision. |
| `set` | `channel <ch_list>` | Set active channels to a comma-separated list (e.g., `A,B,C,D`). Resets all channels after updating the channel set. |
| `set` | `tx_center_freq <mhz>` | Set the TX DAC RFDC mixer/NCO center frequency on all TX channels. |
| `set` | `tx_offset_freq <mhz>` | Set the TX function-generator baseband offset frequency. Magnitude must be less than 32 MHz. |
| `set` | `tx_amplitude <bins>` | Set the TX waveform peak amplitude in DAC bins (0..8191). |
| `set` | `tx_channel <ch_list>` | Set TX DAC channel(s): `A`, `B`, or `A,B`. Affects subsequent `tx_center_freq`, `tx_offset_freq`, and `tx_amplitude` commands. |
| `get` | `tlm` | Request the current status telemetry to be published to `rfsoc/status`. |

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
| `channels` | string[] | List of currently active channel identifiers (e.g., `["A", "B"]`). |
| `tx_channels` | string[] | Currently active TX channel identifiers (e.g., `["A"]`). |
| `tx_center_freq` | number \| null | TX DAC NCO center frequency in MHz, or `null` if not set. |
| `tx_offset_freq` | number | TX function-generator baseband offset frequency in MHz. |
| `tx_amplitude_bins` | integer | TX waveform peak amplitude in DAC bins (0..8191). |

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
| `errors` | object | Sticky flags: `late_arm`, `generation_mismatch`, `invalid_command`. |

## Will Message

On unexpected disconnect, the MQTT Will publishes to `rfsoc/status`:
```json
{"state": "offline"}
```

## 10G Data Interface: ARP and Ping

The FPGA's 10G interface, which carries the UDP sample streams, also answers
ARP requests for its IPv4 address and ICMP echo requests (ping) sent to it,
so a host can resolve and ping it without a static neighbor entry. The UDP
stream frames are unchanged.

- Address: one per interface, the source MAC and IP of the data frames
  (the `arp_icmp_handler_0` registers reset to the same values as the
  streams' source address). This interface does not change them.
- Ignored: broadcast pings, IP options and fragments, and requests that
  arrive while a reply is pending (one reply at a time; see
  `boards/ip/arp_icmp_handler_1.0/README.md` for the register map, counters
  and limits).

## Notes

- The `capture_next_pps` and `capture_synced_pps` commands wait for the fractional second to drop below 0.5 before arming, then sleep an additional 100 ms. The sample index offset is computed from `epoch_s + 1`.
- Only one PPS mode is active at a time: `capture` and `capture_next_pps` return the PPS sync controller to bypass, and `capture_synced_pps` puts it in controlled mode. `reset` changes neither.
- `capture_synced_pps` fails (status reason `unexpected command failure`) if the controller does not acknowledge the arm within 100 ms.
- The `set freq_IF` command rounds the requested frequency to 3 decimal places (kHz precision) before applying.
- Unknown `set` parameters log a warning and are ignored.
- Commands missing `task_name` log a warning and are ignored.

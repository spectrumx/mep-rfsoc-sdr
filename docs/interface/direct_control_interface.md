# Direct RFSoC Control

`rfsoc_control` owns and initializes the overlay without starting MQTT. Stop
the MQTT service first; both programs use `/var/lock/rfsoc.lock`, so they cannot
own the hardware concurrently.

Capture can start immediately, on the next PPS with the legacy stream gate,
or on the next PPS with the PPS sync controller releasing both RFDC tiles on
the same edge (`capture.synced_pps`, TUI Run tab **Next PPS, synced**, startup flag `--pps-sync`). The legacy modes put the
controller in bypass first; reset leaves it as configured. Status includes a
`pps_sync` object (`null` when the bitstream has no controller).

Status also includes a `network` object (`null` when the bitstream has no
`arp_icmp_handler_0`): the 10G interface's MAC and IP, the destination IP,
the destination MAC found by ARP, and whether it is resolved. Every capture
start waits up to `--arp-timeout` seconds for the destination to answer ARP
and is refused otherwise (the streams never send to an unresolved or
broadcast address). The interface and destination IPs are the `src_ip` and
`dst_ip` settings on the TUI's Network command tab and in the agent protocol's
`config.get` / `config.set`; they can be changed only while RX is inactive.
The TUI's State panel shows the addresses and the ARP state on its `10G` line.
See [the ICD](mqtt_control_interface.md) for the field list.

## Human control

Launch the TUI (the default mode) with:

```bash
sudo -E rfsoc_control
```

The common startup options accepted by `start_capture_rx` are also accepted by
`rfsoc_control`. The TUI is built on [Textual](https://textual.textualize.io/)
(a package dependency) and works over SSH; the mouse and the keyboard (Tab,
arrows, Enter) both work.

The screen has two columns:

- **Left, telemetry and state.** The State panel summarizes the run state, capture
  mode and channels, the tuning, the PPS count and PPS sync mode, the 10G
  addresses and ARP state, the saturation flags and the bitstream digest. Below
  it, tabs show every status field: **RX**, **TX**, **Network**, **PPS sync**,
  **Bitstream** (package version, bitstream and HWH paths and SHA-256, clock
  source) and **Events** (every command with its result, and the log). The
  status is read from the hardware once a second.
- **Right, commands**, one tab per group, covering every operation of the
  controller:

  | Tab | Commands |
  |---|---|
  | Run | RX: Reset, Capture now, Next PPS (legacy gate), Next PPS synced, Clear saturation; TX: Start TX, Stop TX |
  | RX | Channels (A–D checkboxes), capture mode, IF/NCO (MHz); shows the header frequency and rate metadata |
  | TX | Channels (A, B checkboxes; none turns TX off), center (MHz), offset (MHz), amplitude (DAC bins), DAC rate |
  | Network | Interface IP, destination IP (RX inactive) |
  | PLL | Query the PLL configuration of an ADC or DAC tile |
  | Registers | Read or write a register of any HWH-described IP, by name or byte offset |
  | Session | Refresh, IPython, Shut down |

  Each setting has its own **Set** button. Settings with fixed choices are
  dropdowns. Each control shows the board's current value until you change
  it, and returns to the board's value after **Set**. The packet-header
  frequency and sample-rate metadata follow the IF/NCO and capture mode, so
  the RX tab shows them rather than setting them; agent and batch modes can
  still write them. The line under the tabs shows the last command's result, and errors
  in red. Register **Write** and **Shut down** act only on a second press
  within 3 s. A raw offset write (no register name) also needs **Allow raw
  offset writes**.

Ctrl+R refreshes the status and Ctrl+Q (pressed twice) shuts down. **IPython**
on the Session tab closes the TUI and keeps the same loaded overlay and lock.
The namespace contains `ol`, `ctl`, `state`, and `args`. Exiting IPython
resets all RX streams, disables TX, releases the process lock, and exits.

## Agent mode

Agent mode uses newline-delimited JSON on standard input and output. Logs are
sent to standard error. Start it locally or through SSH:

```bash
sudo -E rfsoc_control agent
```

Every request has `protocol_version`, `request_id`, `operation`, and an
`arguments` object. A bounded `timeout` is also required by `wait`:

```json
{"protocol_version":1,"request_id":"discover","operation":"capabilities","arguments":{}}
{"protocol_version":1,"request_id":"status","operation":"session.status","arguments":{}}
{"protocol_version":1,"request_id":"capture","operation":"capture.immediate","arguments":{}}
{"protocol_version":1,"request_id":"wait","operation":"wait","arguments":{"field":"pps_count","at_least":10},"timeout":5}
{"protocol_version":1,"request_id":"done","operation":"session.shutdown","arguments":{}}
```

Start with `capabilities`; it is the authoritative operation/schema list and
also reports package, bitfile, HWH, IP, and register metadata. Each response is
correlated by `request_id` and contains `ok`, a result or structured error,
elapsed time, and a current state snapshot when one is available.

TX start is rejected unless the process was launched with `--allow-tx`.
Register writes are rejected unless it was launched with
`--allow-register-writes`; raw writes must additionally set `"raw": true` and
remain confined to the selected HWH-described IP range. Agent mode cannot run
Python, shell commands, MQTT, or arbitrary physical-memory operations.

## Batch plans

Run a deterministic plan with:

```bash
sudo -E rfsoc_control run plan.json
```

A minimal plan is:

```json
{
  "protocol_version": 1,
  "cleanup": "required",
  "stop_on_failure": true,
  "steps": [
    {
      "id": "initial-status",
      "operation": "session.status",
      "arguments": {},
      "expect_ok": true,
      "assertions": [
        {"path": "result.state", "equals": "ready"}
      ]
    },
    {
      "id": "capture",
      "operation": "capture.immediate",
      "arguments": {},
      "assertions": [
        {"path": "result.state", "equals": "active"}
      ]
    }
  ]
}
```

The result document includes each request and response, assertion failures,
timing, artifact identity, and an overall `passed` value. Exit status is zero
for a passing plan, one for an executed plan with a failed operation or
assertion, and two for an invalid/unreadable plan. Cleanup is always performed,
including after EOF, signals, or failures; a plan cannot disable it.

Set a step's `expect_ok` to `false` when a structured operation error is the
expected test result, and assert its stable code with a path such as
`response.error.code` in the emitted result document (`error.code` in the
step-level assertion itself, because assertions address the protocol response).

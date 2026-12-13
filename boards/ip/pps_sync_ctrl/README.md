# pps_sync_ctrl — PPS-aligned start of both ADC tiles

`pps_sync_ctrl` starts the RFDC ADC streams of tile 0 (streams C, D) and
tile 2 (streams A, B) on the same PPS edge, a fixed and known time after
that edge, and gives every stream a PPS strobe on its own tile clock. It sits
between the board's PPS input (pin AJ13) and the RFDC ADC AXIS resets
(`m0_axis_aresetn`, `m2_axis_aresetn`); its strobes drive the
`adc_to_udp_stream` `pps_tile` inputs. The service uses it for
`capture_synced_pps` ([MQTT control interface](../../../docs/interface/mqtt_control_interface.md));
open issues are in [known bugs](../../../docs/known_bugs.md).

- **PPS edge detection per tile.** Each tile samples the PPS pin on its own
  256 MHz clock (8x the 32 MHz tile clock, from an MMCM driven by that tile
  clock, phase-aligned to it). A rising edge counts only after the input has
  been low for 8192 fast cycles (32 µs). Each edge gives one tile-clock
  strobe and records `phase`, the fast cycle (0-7, from the tile clock edge)
  at which it reached the tile.
- **Latency.** From the PPS edge at the pin to the tile clock edge that takes
  it is `4 + PHASE_ADJUST + 8 - phase` fast cycles (3.9 ns each), plus less
  than one fast cycle before the first sampling edge. The strobe is high in
  the next tile cycle, and a started tile's reset is released one tile cycle
  after that. With the PPS and the tile clocks locked to one reference,
  `phase` is the same every second.
- **Phase adjust.** `PHASE_ADJUST` delays each tile's edge by 0-7 fast cycles
  before the tile takes it. Software uses it to keep `phase` away from the
  7-to-0 wrap (`near_wrap`), where a one-cycle change in the edge would move
  the start by a whole tile clock.
- **Arm, go and start.** An arm holds both tiles' RFDC streams in reset. Once
  both tiles hold it, the timing domain sends each tile a go event at least
  1 ms after a PPS edge and no later than 0.9 s after it (or at any time once
  the PPS has been absent for 1.5 s). Each tile then starts on its own next
  PPS strobe, so both start on the same edge. `PPS_SEQUENCE` reports the
  timing domain's count of that edge.
- **Boot.** `CONTROL.BYPASS` resets to 1: each controlled reset follows its
  base reset until software clears bypass and arms. Edge detection, strobes
  and counts run in bypass too.
- **Clocks.** `s00_axi_aclk` (registers), `timing_clk` (commands, go timing,
  PPS count; the PS's 97 MHz `pl_clk0`), `tile0_clk` / `tile2_clk` (32 MHz
  ADC fabric clocks), `tile0_fast_clk` / `tile2_fast_clk` (256 MHz PPS
  sampling). The core resets each MMCM (`tile*_fast_reset`) when it stays
  unlocked, which happens when a tile clock restarts on a tile PLL relock.

## Registers

| Offset | Register | Access | Definition |
|---:|---|---|---|
| `0x00` | `ID_VERSION` | RO | `0x50530003` |
| `0x04` | `CONTROL` | RW | Bit 0 `BYPASS`; reset value 1 |
| `0x08` | `COMMAND` | WO | Bit 0 arm, bit 1 disarm, bit 2 clear all errors |
| `0x0c` | `STATUS` | RO | Bit 0 both armed, bit 1 pending, bit 2 both started, bit 3 error summary, bit 4 controlled mode active |
| `0x10` | `TILE0_STATUS` | RO | Bit 0 armed, bit 1 started, arm generation `[15:8]` |
| `0x14` | `TILE2_STATUS` | RO | As `TILE0_STATUS` |
| `0x18` | `ARM_GENERATION` | RO | Issued arm generation `[7:0]` |
| `0x1c` | `PPS_SEQUENCE` | RO | PPS sequence of the start edge |
| `0x20` | `ERROR_STATUS` | RW1C | Bit 0 late arm (never set), bit 1 generation mismatch, bit 2 invalid command |
| `0x24` | `PHASE_ADJUST` | RW | `[2:0]` tile 0, `[10:8]` tile 2, in fast cycles; reset 0 |
| `0x28` | `TILE0_PPS` | RO | `[2:0]` phase of the last edge, bit 3 near the wrap (phase 0 or 7), bit 4 edge seen, bit 5 fast clock locked |
| `0x2c` | `TILE0_EDGE_COUNT` | RO | PPS edges detected by tile 0 |
| `0x30` | `TILE2_PPS` | RO | As `TILE0_PPS` |
| `0x34` | `TILE2_EDGE_COUNT` | RO | PPS edges detected by tile 2 |

A `COMMAND` write's AXI response returns only after the timing domain has
taken it, so sequential writes are ordered. A new arm or disarm must wait
until the previous one has reached both tiles (`both armed` after an arm);
otherwise the controller sets the invalid-command error. Status is published
from the timing domain as one snapshot; each tile's PPS registers are
published from its tile clock as one bundle per edge.

## Structure

| Module | Clock | Contents |
|---|---|---|
| `pps_sync_ctrl_axi` | `s00_axi_aclk`, `timing_clk` | AXI4-Lite registers, command and status crossings, MMCM reset control, per-tile PPS status crossings |
| `pps_sync_ctrl` | `timing_clk` | Arm/disarm commands to both tiles, the go window and go event, PPS count, errors |
| `pps_sync_ctrl_edge` (one per tile) | `tile*_fast_clk`, `tile*_clk` | PPS synchronizer, qualified edge detect, phase count, phase adjust delay, tile strobe and edge count |
| `pps_sync_ctrl_tile` (one per tile) | `tile*_clk` | Arm state, go, start on the strobe, controlled reset |
| `pps_sync_ctrl_status_cdc` | source and AXI clocks | One status bundle per change, through `xpm_cdc_handshake` |
| `pps_sync_ctrl_mmcm_reset` | `timing_clk` | Reset pulse for an MMCM that stays unlocked |

Commands and go events cross into each tile as `xpm_cdc_handshake` bundles;
one-bit tile state returns to `timing_clk` through `xpm_cdc_single`. The
fast-to-tile and tile-to-fast paths inside `pps_sync_ctrl_edge` are timed
(the fast clock comes from an MMCM driven by the tile clock).

## Files

| File | Contents |
|---|---|
| `hdl/pps_sync_ctrl_axi.v` | Top level: AXI4-Lite wrapper |
| `hdl/pps_sync_ctrl.v` | Controller core |
| `hdl/pps_sync_ctrl_edge.v` | Per-tile PPS edge detector |
| `hdl/pps_sync_ctrl_tile.v` | Per-tile start controller |
| `hdl/pps_sync_ctrl_status_cdc.v` | Status bundle crossing |
| `hdl/pps_sync_ctrl_mmcm_reset.v` | MMCM reset control |
| `hdl/pps_sync_ctrl_tb.sv` | Core testbench |
| `hdl/pps_sync_ctrl_axi_tb.sv` | AXI wrapper testbench |
| `hdl/pps_rfdc_udp_integration_tb.sv` | Integration testbench with RFDC and UDP models |
| `hdl/rfdc_axis_model.sv`, `hdl/udp_capture_contract_model.sv` | Behavioral models for the integration testbench |
| `hdl/sim_*.bash` | Simulation scripts |
| `component.xml`, `xgui/` | IP package |

## Verification

| Command | Checks | Pass marker |
|---|---|---|
| `boards/ip/pps_sync_ctrl/hdl/sim_pps_sync_ctrl.bash` | Core: edge detection, strobe timing, arm/go/start, go window | `PPS_SYNC_CTRL_CORE_PASS` |
| `boards/ip/pps_sync_ctrl/hdl/sim_pps_sync_ctrl_axi.bash` | AXI4-Lite protocol, registers and the integrated core | `PPS_SYNC_CTRL_AXI_PASS` |
| `boards/ip/pps_sync_ctrl/hdl/sim_pps_rfdc_udp_integration.bash` | The core with RFDC tile and UDP capture models | `PPS_RFDC_UDP_INTEGRATION_PASS` |

Run them in any order, or all with `make -C boards/ip pps_sync_ctrl`;
`make -C boards/ip pps_regression` runs the integration simulation with every
`adc_to_udp_stream` simulation ([IP checks](../README.md)). Each script ends
with `SIM CHECK OK: <marker>` and writes its log to `.cache/`. In every
testbench each tile clock is divided from a fast clock at 8x, as the MMCM
makes it on the board, and the go window and PPS qualification are shortened.

### sim_pps_sync_ctrl.bash

Drives the core's discrete commands with an asynchronous PPS and two
unrelated tile clocks. It checks that bypass boot and controlled idle hold no
reset; one strobe and one count per qualified edge on both tiles, none for a
PPS already high at boot or an edge without the low time; the PPS-to-strobe
time against the latency formula for 32 PPS phases across the tile clock at
each of the 8 phase adjust values (256 edges); one start per arm, on the next
edge on both tiles, released on a tile clock edge one cycle after the strobe;
the go window (no go within the guard time, none late in the second, go when
the PPS is absent); base reset, a tile that takes the arm late, bypass; no
strobe while a fast clock is unlocked and none on relock; and 24 runs with
random tile clock periods, phase adjusts and PPS phases.

### sim_pps_sync_ctrl_axi.bash

Drives the controller only through AXI4-Lite. It checks reset values, the
register map, `WSTRB` merging, AW/W ordering, B and R backpressure, invalid
commands and RW1C error clearing, repeated arms, arm/PPS start, a PPS already
high at arm, missing PPS, a tile that takes the arm late, `PHASE_ADJUST`
read-back, the per-tile edge count (+1 per PPS) and PPS status bits, recovery
from an AXI-only reset, and 30 phase and clock-ratio runs.

### sim_pps_rfdc_udp_integration.bash

Connects the core to two behavioral RFDC tiles (four AXIS lanes each) and
four paired-stream UDP capture models. It covers immediate, legacy PPS-gated,
dual-gated and RFDC-only starts; checks tile and lane tags, first samples,
gap-free samples and packet completion, and that dual and RFDC-only payloads
match; and covers missing PPS, repeated arm, a tile that takes the arm late,
loss of one tile's base reset after the go event, mode changes, and 24
randomized runs of clocks, RFDC release latency, PPS phase and reset order.

## Errata

- **One tile's base reset after the go event.** A tile that loses its base
  reset after the go event loses its arm and does not start; the other tile
  starts alone on the next edge. Base resets only change at boot and RFDC
  reset; software checks `both started` after a synced start.
- **`late_arm_error` is never set.** An arm made late in the second waits for
  the next go window instead of being rejected; the bit is kept so the
  register layout is unchanged.

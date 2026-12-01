# PPS Synchronization Controller

This directory contains the PPS synchronization controller core
(`pps_sync_ctrl`), its AXI4-Lite control-plane wrapper (`pps_sync_ctrl_axi`),
and the IP-XACT package.

The core accepts timing-clock-synchronous abstract commands and coordinates two
independent RFDC tile clock domains. PPS is asynchronous data synchronized once
into `timing_clk`. The next PPS is accepted only after both tile domains have
acknowledged the same arm-generation command. Command and accepted-event
generation bundles cross clock domains through `xpm_cdc_handshake` instances.

The safe boot mode is bypass. In bypass or controlled-idle mode each controlled
reset follows its base reset. An acknowledged arm asserts both controlled
resets; the accepted PPS event releases each reset on a local tile-clock edge.
A PPS that arrives before both arm acknowledgements sets `late_arm_error`, is
not fanned out, and requires a new arm generation.

Run the self-checking controller core regression with:

```bash
boards/ip/pps_sync_ctrl_1.0/hdl/sim_pps_sync_ctrl.bash
```

Run the AXI4-Lite protocol and integrated controller regression with:

```bash
boards/ip/pps_sync_ctrl_1.0/hdl/sim_pps_sync_ctrl_axi.bash
```

Run the RFDC-start integration simulation with:

```bash
boards/ip/pps_sync_ctrl_1.0/hdl/sim_pps_rfdc_udp_integration.bash
```

Run the complete PPS regression, the integration simulation plus all five
`adc_to_udp_stream` simulations, with:

```bash
boards/ip/pps_sync_ctrl_1.0/hdl/sim_pps_regression.bash
```

The integration testbench instantiates the real controller, two behavioral RFDC
tiles with four AXIS lanes each, and four paired-stream UDP capture-contract
models. It covers immediate, legacy PPS-gated, dual-gated, and RFDC-only
modes; checks the first FIFO samples and packet threshold; compares dual and
RFDC-only payloads; and exercises missing/late PPS, repeated arm, base-reset
recovery, legal mode changes, and randomized clocks, reset ordering, PPS phase,
and RFDC release latency.

## AXI4-Lite register map

| Offset | Register | Access | Definition |
|---:|---|---|---|
| `0x00` | `ID_VERSION` | RO | `0x50530002` |
| `0x04` | `CONTROL` | RW | Bit 0 `BYPASS`; reset value 1 |
| `0x08` | `COMMAND` | WO | Bit 0 arm, bit 1 disarm, bit 2 clear all errors |
| `0x0c` | `STATUS` | RO | Bit 0 both armed, bit 1 pending, bit 2 both started, bit 3 error summary, bit 4 controlled mode active |
| `0x10` | `TILE0_STATUS` | RO | Armed, started, arm generation `[15:8]` |
| `0x14` | `TILE2_STATUS` | RO | Armed, started, arm generation `[15:8]` |
| `0x18` | `ARM_GENERATION` | RO | Issued arm generation `[7:0]` |
| `0x1c` | `PPS_SEQUENCE` | RO | Accepted PPS sequence |
| `0x20` | `ERROR_STATUS` | RW1C | Late arm, generation mismatch, invalid command |

The wrapper uses independent AXI AW/W capture, holds responses during
backpressure, transfers commands to the timing domain with an acknowledged XPM
handshake, and returns an atomic status snapshot through a second handshake.

## RFSoC4x2 integration

The RFSoC4x2 block design maps the controller at `0xA0070000`. The controller
uses the comparator-derived `IRIG_COMP_OUT` signal on AJ13. The raw
`pps_comp_in` net forks before the legacy BUFG: one branch enters
`pps_sync_ctrl_0/pps_async`, where the core performs its own asynchronous-input
synchronization, and the other continues to `util_ds_buf_0/BUFG_I` for the
unchanged legacy ADC-to-UDP path. The controller must not consume `BUFG_O`.

In the board design, `tile0_controlled_resetn` drives only RFDC
`m0_axis_aresetn` and `tile2_controlled_resetn` drives only RFDC
`m2_axis_aresetn`. The downstream ADC-to-UDP, combiner, subset-converter,
FIFO, and packet resets remain on their original base-reset nets. Both sticky
`tile*_started` values are observable through the AXI status registers.

The synthesized boot default remains bypass, so the controlled RFDC resets
follow their base resets until software explicitly selects controlled mode and
arms a generation.

The existing PS-generated PL clock/reset drive both AXI4-Lite and the common
timing domain. An LMK-derived `FPGA_REFCLK_IN_P/N` clock would be a better
timing source; it is not exposed by the current block design and can replace
this one once its board pins and frequency are established.

The simulation scripts require Vivado 2024.1 and write their output to the
repository's ignored `.cache/` directory: the core regression to
`.cache/pps-sync-ctrl-core-sim-results.txt`, including the tile-0
PPS-to-release latency histogram; the AXI regression to
`.cache/pps-sync-ctrl-axi-sim-results.txt`; the integration simulation to
`.cache/pps-rfdc-udp-integration-sim-results.txt`; and the complete PPS
regression to `.cache/pps-regression-results.txt`.

Keep verification result records out of the IP source directory; they belong
in the repository's ignored `.cache/` directory.

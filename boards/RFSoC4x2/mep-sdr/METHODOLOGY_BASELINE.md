# Methodology and DRC baseline

Triage of the `report_methodology`, `report_drc` and `report_cdc` rows that a
clean `make build` produces (`mep-sdr.runs/impl_1/step5_reports/`). Each row
is either accepted with a reason, or points to the item that tracks it.

Baseline build: 2026-11-30, before the adc_to_udp_stream timestamp/CDC fixes.
Re-check the counts after every release build; a new rule or a higher count
needs triage before release.

## Accepted

| Rule | Count | Where | Reason |
|---|---|---|---|
| LUTAR-1 | 11 | `xxv_ethernet_0` reset logic, AXI downsizer FIFO | Inside Xilinx IP; not user logic. |
| TIMING-18 | 1 | `pps_comp_in` (AJ13) | PPS is asynchronous and is synchronized inside the IP that uses it, so an input delay has no meaning. |
| PDCN-1569 | 3 | AXI downsizer FIFO (Xilinx IP) | LUT-equation note inside vendor IP. |
| RTSTAT-10 | 1 (39 nets) | AXI downsizer FIFO (Xilinx IP) | Unused IP outputs with no loads. |
| CDC-10 | 2 | `proc_sys_reset_0`, `rst_307M2` (Xilinx IP) | Reset outputs of the Xilinx reset IP; reset synchronization is that IP's job. |
| (log) | 1 | `No full run available 2` | Printed by `report_synchronizer_mtbf`; informational. |

## Tracked elsewhere

| Rule | Count | Item | Note |
|---|---|---|---|
| PLCK-58 | 1 | H2 | AJ13 legacy BUFG; kept until Step 9.3 of the PPS rollout. |
| CLKC-56 | 1 | H4 | Clock wizard fed by the PS PL clock BUFG without a LOC. |
| TIMING-4, TIMING-27 | 1, 1 | H4 | Clock wizard input defined as a primary clock. |
| TIMING-24 | 22 | H3b | XPM `set_max_delay -datapath_only` overridden by the `-setup` false paths in `constraints.xdc`. |
| TIMING-28 | 4 | H3a | Auto-derived `txoutclk_out[0]` referenced by name; fixed by referencing its source pin. |
| TIMING-17 | 512 | H1 | Timestamp registers clocked by a data signal; fixed by synchronous capture. |
| TIMING-9, TIMING-10 | 1, 1 | F6 | adc_to_udp_stream clock-domain crossings; see below. |
| CDC-1, CDC-2, CDC-10, CDC-13 | 936, 4, 4, 232 | F6 | Almost all in adc_to_udp_stream; see below. |
| `UNDEFINED` MTBF | rows | H8 | Vivado reports `ZERO*` toggle rates on status synchronizers. |

## Not accepted: adc_to_udp_stream clock-domain crossings (F6)

`report_cdc` lists 936 CDC-1 (1-bit unknown CDC circuitry) and 232 CDC-13
(CDC on a non-FD primitive) critical rows. Nearly all are inside the four
`adc_to_udp_stream` instances:

- Each FIFO's write-side and read-side `rst_busy` flags are ORed into
  `fifo_*_rst_busy_s01`, which gates both the S01 write enable and the M00
  read enable (`fifo_*_inst` rows, about 225 per instance). The RTL also
  reads `prog_full` in the M00 domain and `empty` in the S01 domain without
  synchronization.
- The M00 packet builder reads AXI-written header fields (`ip_header`,
  `eth_dst_mac`, `udp_header`) directly from the S00 domain.
- `capture_enable_s01` and `user_reset` are combined before
  `signal_clock_sync`, which has no `ASYNC_REG` (CDC-2, CDC-10, TIMING-10).

These are design defects, not accepted baseline. They are tracked as F6 in
the cleanup plan.

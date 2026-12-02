# Methodology and DRC baseline

Triage of the `report_methodology`, `report_drc` and `report_cdc` rows that a
clean `make build` produces (`mep-sdr.runs/impl_1/step5_reports/`). Each row
is either accepted with a reason, or points to the item that tracks it.

Baseline build: 2026-12-02, with `arp_icmp_handler_0` on the 10G interface
and `xxv_ethernet_0` as two cores (core 1 on GT X0Y7 receives for the
handler; the board crosses QSFP lane 0's receive pair to that channel).
The previous baseline, 2026-11-30, had the adc_to_udp_stream timestamp fix
and the Tier A clock-domain fixes. Timing met (WNS 1.980 ns, WHS 0.009 ns).
The handler adds no methodology, DRC or Critical CDC rows: its crossings
are XPM primitives timed by their own max-delay constraints, which no
false path overrides (core 1's `rxoutclk_out[0]_1` to clk_pl_0 and to
txoutclk, and clk_pl_0 to it, all met). XXV core 1 adds copies of core 0's
LUTAR-1 and TIMING-24 rows. Re-check the counts after every release
build; a new rule or a higher count needs triage before release.

## Accepted

| Rule | Count | Where | Reason |
|---|---|---|---|
| LUTAR-1 | 19 | `xxv_ethernet_0` reset logic (8 more with core 1), AXI downsizer FIFO | Inside Xilinx IP; not user logic. |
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
| TIMING-24 | 40 | H3b | XPM `set_max_delay -datapath_only` constraints (FIFOs and the handshakes) overridden by the `-setup` false paths in `constraints.xdc`. |
| TIMING-9 | 1 | F6 | Remaining adc_to_udp_stream crossings; see below. |
| CDC-1, CDC-13 | 1172, 192 | F6 | Almost all in adc_to_udp_stream; see below. |
| `UNDEFINED` MTBF | 475 rows | H8 | Vivado reports `ZERO*` toggle rates on status and handshake synchronizers. About 96 rows are `arp_icmp_handler_0` (configuration handshake and counter Gray-code crossings), the rest of the increase is XXV core 1. Worst finite MTBF 4.59e+80 years (`adc_to_udp_stream_D/capture_enable_sync`, 8.25 ns settling). Previous baseline: 424 rows, 1.56e+87 years. |

Cleared by the 2026-11-30 fixes: TIMING-17 (512, H1), TIMING-28 (4, H3a),
TIMING-10 (1) and CDC-2 (4) (`ASYNC_REG`), and the adc_to_udp_stream CDC-10
rows.

## Not accepted: adc_to_udp_stream clock-domain crossings (F6)

Fixed (Tier A): each FIFO's `rst_busy` flags are now checked only in their
own domain, `reset_clock_sync` is a true two-flop synchronizer, both
synchronizer modules carry `ASYNC_REG`, `capture_enable_s01` is registered
before its synchronizer, the FIFO `empty` flags are synchronized before the
S01 drain-reset logic, and `pps_clock_count` reaches the header through a
handshake.

Still open. The CDC-1/CDC-13 count counts endpoints, not distinct crossings,
and nearly all remaining endpoints trace to two root causes:

- Ping-pong select: `buffer_select_s01` combines the S01 `prog_full` with
  `fifo_0_full_reg_s01`, a register in the M00 domain, and the M00 side reads
  `prog_full` directly. The select drives both FIFO write enables and the
  packet-timestamp capture, so one unsynchronized signal reaches several
  hundred endpoints per instance. The exact switch cycle sets how many beats
  each fill gets, so this needs a redesign rather than an added
  synchronizer.
- The M00 packet builder reads AXI-written header fields (`ip_header`,
  `eth_dst_mac`, `udp_header`) directly from the S00 domain.

Also open (small timing shifts, need a hardware PPS-alignment check):
`pps_detect_sync` is clocked by `m00_axis_aclk` but consumed in S00, and the
raw `pps_comp` input is used after a single flop.

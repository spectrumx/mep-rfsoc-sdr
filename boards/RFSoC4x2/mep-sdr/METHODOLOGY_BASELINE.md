# Methodology and DRC baseline

Triage of the `report_methodology`, `report_drc` and `report_cdc` rows that a
clean `make build` produces (`mep-sdr.runs/impl_1/step5_reports/`). Each row
is either accepted with a reason, or points to the item that tracks it.

Baseline build: 2026-12-05, with the RFDC DACs at 4.096 GSPS (16x, 16
words, 32 MHz) behind the two `interp4_iq` interpolators, whose saturation
flags are on `axi_gpio_decim` channel 2 bits 8-9. Timing met (WNS 1.716 ns,
WHS 0.010 ns). The interpolators run on RFDAC0/2_CLK with 16.7-16.9 ns
setup slack. Against the 2026-12-04 baseline: CDC-3 (Info) 235 -> 239, the
interpolators' four `xpm_cdc_single` synchronizers (saturation clear in,
saturation status out); MTBF UNDEFINED rows 484 -> 486 (their two status
synchronizers, as the decimators'); the two clear synchronizers are
> 1.8e+308 years. Every methodology and DRC count unchanged.

Previous baseline build: 2026-12-04, with the RFDC ADCs at a nominal 4.096 GSPS
(8 words, 32 MHz), the four `decim4_iq` decimators and `axi_gpio_decim`.
Timing met (WNS 1.063 ns, WHS 0.010 ns). The worst path is still in the
10G TX clock (`axis_data_fifo_C`, 86% routing). The decimators run on
RFADC0/2_CLK, now analysed at 31.25 ns with 19.8-20.2 ns slack; their worst
path is a 10.9 ns DSP adder cascade. Against the 2026-12-02 (second)
baseline: new DPOP-3 (48) and CDC-11 (8); every other methodology, DRC and
CDC count unchanged; MTBF UNDEFINED rows 472 -> 484 (8 are the decimator
status synchronizers). Previous baseline, 2026-12-02 (second), with the ARP
resolver in
`arp_icmp_handler_0` and the streams taking their addresses from its ports
(the stream address registers are gone). Timing met (WNS 1.713 ns, WHS
0.010 ns). Against the first 2026-12-02 baseline (handler without the
resolver, two-core XXV; WNS 1.980 ns): TIMING-24 40 -> 48 and CDC-13
192 -> 128; every other count unchanged. The 8 new TIMING-24 rows are
between clk_pl_0 and the TX clock (`txoutclk_out[0]`: 9 rows TX to
clk_pl_0, 1 row clk_pl_0 to TX), matching the 8 new XPM crossings on that
clock pair: the handler's address transfer to TX and status transfer to
AXI (`xpm_cdc_handshake`), its request and resolve counters, and each
stream's `DROPPED_NO_DST` counter (`xpm_cdc_gray`). The handler and the
address ports add no Critical CDC rows. The 64 fewer CDC-13 rows are the
stream header fields that were read from the AXI clock; the address ports
are on the TX clock. Earlier baselines: 2026-12-02 (first) added the
handler and XXV core 1 (copies of core 0's LUTAR-1 and TIMING-24 rows);
2026-11-30 had the adc_to_udp_stream timestamp fix and the Tier A
clock-domain fixes. Re-check the counts after every release build; a new
rule or a higher count needs triage before release.

## Accepted

| Rule | Count | Where | Reason |
|---|---|---|---|
| LUTAR-1 | 19 | `xxv_ethernet_0` reset logic (8 more with core 1), AXI downsizer FIFO | Inside Xilinx IP; not user logic. |
| TIMING-18 | 1 | `pps_comp_in` (AJ13) | PPS is asynchronous and is synchronized inside the IP that uses it, so an input delay has no meaning. |
| PDCN-1569 | 3 | AXI downsizer FIFO (Xilinx IP) | LUT-equation note inside vendor IP. |
| RTSTAT-10 | 1 (39 nets) | AXI downsizer FIFO (Xilinx IP) | Unused IP outputs with no loads. |
| CDC-10 | 2 | `proc_sys_reset_0`, `rst_307M2` (Xilinx IP) | Reset outputs of the Xilinx reset IP; reset synchronization is that IP's job. |
| DPOP-3 | 48 | `decim4_*/u_rail_*`, one per FIR2 and FIR1a output adder (8 rails x 6) | Vivado builds each sum as a DSP cascade whose last stage feeds the fabric `acc` register instead of PREG. The path has about 20 ns of slack at 31.25 ns, so the suggested extra pipelining buys nothing. |
| CDC-11 | 8 | `axi_gpio_decim` channel 1 bits to the `xpm_cdc_single` synchronizers in the four decimators (mode and saturation clear) | One quasi-static GPIO flop fanning out to four independent synchronizers in two tile clocks. Software changes the mode only with the streams stopped, and each decimator reports the mode it uses back on GPIO channel 2. |
| (log) | 1 | `No full run available 2` | Printed by `report_synchronizer_mtbf`; informational. |

## Tracked elsewhere

| Rule | Count | Item | Note |
|---|---|---|---|
| PLCK-58 | 1 | H2 | AJ13 legacy BUFG; kept until Step 9.3 of the PPS rollout. |
| CLKC-56 | 1 | H4 | Clock wizard fed by the PS PL clock BUFG without a LOC. |
| TIMING-4, TIMING-27 | 1, 1 | H4 | Clock wizard input defined as a primary clock. |
| TIMING-24 | 48 | H3b | XPM `set_max_delay -datapath_only` constraints (FIFOs, handshakes and Gray-code counters) overridden by the `-setup` false paths in `constraints.xdc`. 40 before the ARP resolver; the 8 added are clk_pl_0 to and from the TX clock (see above). |
| TIMING-9 | 1 | F6 | Remaining adc_to_udp_stream crossings; see below. |
| CDC-1, CDC-13 | 1172, 128 | F6 | Almost all in adc_to_udp_stream; see below. CDC-13 was 192 before the header address fields moved to the TX clock. |
| `UNDEFINED` MTBF | 486 rows | H8 | Vivado reports `ZERO*` toggle rates on status and handshake synchronizers: 98 rows `arp_icmp_handler_0`, 34-39 per stream, 58 XXV, 160 RFDC, 8 decimator status (mode and saturation read-back), 2 interpolator saturation status. Worst finite MTBF 6.9e+80 years (`adc_to_udp_stream_A/capture_enable_sync`). The decimators' mode and clear synchronizers and the interpolators' clear synchronizers are > 1.8e+308 years. Previous baselines: 472 rows, 1.8e+78 years; 475 rows, 4.59e+80 years; 424 rows, 1.56e+87 years. |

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
- The M00 packet builder reads the AXI-written UDP ports (`udp_header`)
  directly from the S00 domain. (The addresses no longer do: they come
  from `arp_icmp_handler_0` on the TX clock.)

Also open (small timing shifts, need a hardware PPS-alignment check):
`pps_detect_sync` is clocked by `m00_axis_aclk` but consumed in S00, and the
raw `pps_comp` input is used after a single flop.

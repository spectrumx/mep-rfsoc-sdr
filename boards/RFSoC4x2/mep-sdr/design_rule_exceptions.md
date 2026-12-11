# Design rule exceptions

The post-route reports of a full `make build`
(`mep-sdr.runs/impl_1/post_route_reports/`: `report_methodology`,
`report_drc`, `report_cdc` and `report_synchronizer_mtbf`) always contain
some rows. This page lists the rows that are accepted, each with a reason,
and gives the count of every rule a build is expected to produce. Rows that
point to real problems are open known bugs (KB-13 to KB-16 in
[known bugs](../../../docs/known_bugs.md)); the second table maps their
counts to those entries.

After a build, compare each rule's count with the tables below. A rule that
is not listed, or a count that is higher, needs triage before release.

## Reference build

2026-12-11, built with `make build` as the README describes: timing met
(WNS 1.732 ns, WHS 0.009 ns). The worst setup path runs from the XXV
Ethernet RX core into the `arp_icmp_handler_0` IP checksum on the 10G RX
clock, 66% routing.

## Accepted

| Rule | Count | Where | Reason |
|---|---|---|---|
| LUTAR-1 | 19 | `xxv_ethernet_0` reset logic (8 more with core 1), AXI downsizer FIFO | Inside Xilinx IP; not user logic. |
| TIMING-18 | 1 | `pps_comp_in` (AJ13) | PPS is asynchronous and is synchronized inside the IP that uses it, so an input delay has no meaning. |
| PDCN-1569 | 3 | AXI downsizer FIFO (Xilinx IP) | LUT-equation note inside vendor IP. |
| RTSTAT-10 | 1 (39 nets) | AXI downsizer FIFO (Xilinx IP) | Unused IP outputs with no loads. |
| CDC-10 | 2 | `proc_sys_reset_0`, `rst_307M2` (Xilinx IP) | Reset outputs of the Xilinx reset IP; reset synchronization is that IP's job. |
| DPOP-3 | 48 | `decim4_*/u_rail_*`, one per FIR2 and FIR1a output adder (8 rails x 6) | Vivado builds each sum as a DSP cascade whose last stage feeds the fabric `sum_r` register instead of PREG. The path has about 20 ns of slack at 31.25 ns, so the suggested extra pipelining buys nothing. |
| CDC-3 | 239 | Every two-flop and XPM synchronizer of a single bit | Informational: a 1-bit crossing through an `ASYNC_REG` synchronizer, the correct structure. |
| CDC-9 | 22 | `xxv_ethernet_0` reset synchronizers (Xilinx IP) | Informational: an asynchronous reset through an `ASYNC_REG` synchronizer, the correct structure. |
| CDC-6 | 10 | `xxv_ethernet_0` configuration registers: packet length limits, inter-packet gap, test-pattern seeds (Xilinx IP) | Multi-bit values synchronized bit by bit inside vendor IP; they are written only during setup and are static while the link runs. |
| CDC-15 | 1522 | Data words of the XPM async FIFOs and handshakes: 230 to 276 per `adc_to_udp_stream` instance, 99 per `function_gen_to_dac`, 66 in the RFDC | The destination captures each word only when the handshake or FIFO says it is stable, so the data needs no synchronizer of its own. |
| CDC-11 | 8 | `axi_gpio_decim` channel 1 bits to the `xpm_cdc_single` synchronizers in the four decimators (mode and saturation clear) | One quasi-static GPIO flop fanning out to four independent synchronizers in two tile clocks. Software changes the mode only with the streams stopped, and each decimator reports the mode it uses back on GPIO channel 2. |
| `UNDEFINED` MTBF | 476 rows | Status and handshake synchronizers: 98 `arp_icmp_handler_0`, 34 per stream, 58 XXV, 160 RFDC, 8 decimator status (mode and saturation read-back), 2 interpolator saturation status | Vivado assumes a zero toggle rate (`ZERO*`) on these inputs and cannot compute an MTBF. The overall MTBF of all 1,212 synchronizers is 2.4e+83 years; the decimators' mode and clear and the interpolators' clear synchronizers are above 1.8e+308 years. |
| (log) | 1 | `No full run available 2` | Printed by `report_synchronizer_mtbf`; informational. |

## Open

| Rule | Count | Known bug |
|---|---|---|
| CDC-1, CDC-13 | 1172, 112 | Nearly all in `adc_to_udp_stream`: [KB-13](../../../docs/known_bugs.md#kb-13-the-adc_to_udp_stream-ping-pong-select-crosses-clock-domains-without-a-synchronizer) and [KB-14](../../../docs/known_bugs.md#kb-14-the-packet-builder-reads-six-axi-written-header-fields-without-a-synchronizer). The reports count endpoints, not distinct crossings. |
| TIMING-9 | 1 | [KB-13](../../../docs/known_bugs.md#kb-13-the-adc_to_udp_stream-ping-pong-select-crosses-clock-domains-without-a-synchronizer), [KB-14](../../../docs/known_bugs.md#kb-14-the-packet-builder-reads-six-axi-written-header-fields-without-a-synchronizer) |
| PLCK-58 | 1 | [KB-16](../../../docs/known_bugs.md#kb-16-clock-and-timing-constraint-warnings-in-the-board-design) |
| CLKC-56 | 1 | [KB-16](../../../docs/known_bugs.md#kb-16-clock-and-timing-constraint-warnings-in-the-board-design) |
| TIMING-4, TIMING-27 | 1, 1 | [KB-16](../../../docs/known_bugs.md#kb-16-clock-and-timing-constraint-warnings-in-the-board-design) |
| TIMING-24 | 48 | [KB-16](../../../docs/known_bugs.md#kb-16-clock-and-timing-constraint-warnings-in-the-board-design) |

[KB-15](../../../docs/known_bugs.md#kb-15-the-pps-start-path-uses-a-synchronizer-on-the-wrong-clock-and-a-single-flop-input)
(PPS start path) produces no rule rows of its own.

# arp_icmp_handler

Answers ARP requests for the interface's IPv4 address and ICMP echo requests
(ping) sent to it, on the 10G Ethernet MAC (XXV, 64-bit AXI-Stream). Written
from the specifications only: RFC 826 (ARP), RFC 791 (IPv4), RFC 792 (ICMP),
RFC 1071 and RFC 1624 (Internet checksum), IEEE 802.3 framing and AMD PG210.

The ADC data streams are not touched: replies enter the TX path through their
own switch input (`axis_switch_0/S04_AXIS`) between complete data frames.

On the RFSoC 4x2 the handler receives from XXV core 1 (`axis_rx_1`, GT
X0Y7) while core 0 (GT X0Y4) transmits: the board crosses the QSFP28 lanes
between GT channels, and QSFP lane 0 (the QSFP-to-SFP+ adapter) transmits on
X0Y4 but receives on X0Y7. Core 1's registers are at 0xA00D0000.

## Interfaces

| Interface | Clock | Description |
|---|---|---|
| `S_AXIS_RX` | `rx_aclk` | the MAC's RX stream; no `tready`; `tuser` = bad frame at `tlast` |
| `M_AXIS_TX` | `tx_aclk` | replies, one complete frame at a time, no gaps inside a frame |
| `S00_AXI` | `s00_axi_aclk` | AXI4-Lite registers |
| `rx_reset` | async | active high (the MAC's `user_rx_reset`), synchronized inside |
| `tx_aresetn` | `tx_aclk` | active low, synchronous |

## Registers

| Offset | Name | Access | Reset | Description |
|---|---|---|---|---|
| 0x00 | `CTRL` | RW | 0x3 | bit 0 answer ARP, bit 1 answer ICMP echo |
| 0x04 | `MAC_LSB` | RW | 0x2B3C4D5E | MAC bytes 2-5 |
| 0x08 | `MAC_MSB` | RW | 0x0000001A | MAC bytes 0-1 in bits 15:0 |
| 0x0C | `IP_ADDR` | RW | 0xC0A80463 | IPv4 address (192.168.4.99), first byte in 31:24 |
| 0x10 | `ARP_REPLIES` | RO | 0 | ARP replies committed |
| 0x14 | `ICMP_REPLIES` | RO | 0 | echo replies committed |
| 0x18 | `DROPPED` | RO | 0 | requests that would be answered but were not (busy, too long) |

The reset MAC and IP equal the source MAC and IP that `adc_to_udp_stream`
puts in the data frames, so the interface has one address. If the streams'
`IP_SRC_ADDR` is changed, write the same value to `IP_ADDR`. MAC byte 0 is
the first byte on the wire, as in `adc_to_udp_stream`. Counters reset with
the RX side (`rx_reset`).

## What is answered

Checked when the frame's last word arrives; the frame must have no error
flag and be at least 60 bytes long (the MAC already drops shorter frames).

| Request | Conditions | Reply |
|---|---|---|
| ARP | dst MAC broadcast or ours; type 0x0806; htype 1; ptype 0x0800; hlen 6, plen 4; opcode 1; target IP = ours | opcode 2, our MAC/IP as sender, requester as target; 60 bytes |
| ICMP echo | dst MAC ours; type 0x0800; IPv4, IHL 5; header checksum valid; not a fragment; protocol 1; dst IP ours; type 8, code 0; IP length within the frame; frame at most 2048 bytes | addresses swapped, type 0, ICMP checksum updated (RFC 1624); everything else, including the sender's padding, unchanged |

Everything else is ignored, including broadcast pings (by MAC or by IP),
IP options, fragments, VLAN-tagged frames and other protocols.

## Behavior and limits

- **One reply at a time.** A request that starts while a reply is pending
  is ignored and counted in `DROPPED`. A host that waits for each reply
  (`arping`, `ping`, the kernel's ARP) is never affected; a flood is
  answered at the rate the TX path takes replies. So the TX load the
  handler adds never exceeds the ping traffic the host sends, and it stays
  inside the link share the ADC streams leave free: in the TX chain
  simulation a line-rate flood of 2048-byte requests raises link use from
  82% to 93% with no push-back on the streams. A source that replied
  without this limit would push back on them (`docs/known_bugs.md` KB-2).
- **Echo request size:** up to 2048 bytes per frame (1500-byte MTU pings
  fit); larger requests are dropped and counted.
- **ICMP checksum:** the request's checksum is not verified; it is updated
  for the type change (RFC 1624 eqn 3), so a request with a wrong checksum
  gets a reply with a wrong checksum, which the requester discards. The
  update is exact except for an echo request whose identifier, sequence
  number and payload are all zero: its reply carries 0x0000 instead of
  0xFFFF and is discarded by the requester (no ping tool sends this).
- **Resets:** after an RX reset the RX side uses the reset address until the
  next configuration transfer (a few microseconds; the registers are resent
  continuously). A TX reset during a reply restarts that reply.

## Structure

| Module | Clock | Function |
|---|---|---|
| `arp_icmp_handler` | - | top level: wiring and the XPM primitives |
| `arp_icmp_handler_rx` | rx | parser, accept rules, RAM write, counters |
| `arp_icmp_handler_tx` | tx | RAM read, header patch, AXI-Stream output |
| `arp_icmp_handler_regs` | AXI | registers, configuration and counter CDC |
| `inet_csum`, `inet_csum_update` | rx | RFC 1071 sum, RFC 1624 update (reusable) |

Clock crossings are XPM primitives only: the reply RAM
(`xpm_memory_sdpram`, 256 x 64 bits) and the reply handoff
(`xpm_cdc_handshake`) in the top level, the RX reset synchronizer
(`xpm_cdc_async_rst`), and the configuration handshake and counter
crossings (`xpm_cdc_handshake`, `xpm_cdc_gray`) in `arp_icmp_handler_regs`.

## Verification

| Script | Checks | Pass marker |
|---|---|---|
| `hdl/sim_inet_csum.bash` | checksum modules, every request checksum | `INET_CSUM_PASS` |
| `hdl/sim_arp_icmp_handler.bash` | all accept/reject cases, sizes, back-pressure, busy, resets, registers, two clock orders | `ARP_ICMP_HANDLER_PASS` |
| `hdl/formal_arp_icmp_handler.bash` | F1-F4 proofs (SymbiYosys) | `ARP_ICMP_HANDLER_FORMAL_PASS` |
| `hdl/check_ip_package.bash` | IP integrity, out-of-context synthesis | `ARP_ICMP_HANDLER_IP_PACKAGE_OK` |

Each script prints `SIM CHECK OK: <marker>` on success. The simulations
include checker self-tests (a stub DUT and injected faults that must be
detected), and every formal task has a deliberately false variant that must
fail. Properties are in the RTL under `FORMAL` / `ASSERT_SIM` (see
`hdl/arp_icmp_handler_props.vh`) and are active in every simulation.

Formal (`hdl/formal/`, OSS CAD Suite in `/tools/oss-cad-suite`):

| Task | Module | Proved |
|---|---|---|
| F1 | `inet_csum` | lane-parallel sum equals a byte-serial reference, all inputs |
| F2 | `inet_csum_update` | equals a full recomputation for every message (except the all-zero one, also proved) |
| F3 | `arp_icmp_handler_rx` | no RAM write for a frame that starts while busy; no commit with a bad frame or while busy; handshake; counters |
| F4 | `arp_icmp_handler_tx` | AXI-Stream rules under any `tready`; `tkeep`; minimum length; one frame per reply; no read past the length; no gap in a frame |

F3 and F4 use a 16-word RAM; the properties do not depend on the depth.

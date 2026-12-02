# arp_icmp_handler

The addresses of the 10G interface (XXV, 64-bit AXI-Stream). It holds the
interface's MAC and IPv4 address and the destination's IPv4 address, finds
the destination's MAC by ARP, and drives all four to the `adc_to_udp_stream`
instances, which send only while the destination is resolved. It also
answers ARP requests for the interface's address and ICMP echo requests
(ping) sent to it. Written from the specifications only: RFC 826 (ARP),
RFC 791 (IPv4), RFC 792 (ICMP), RFC 1071 and RFC 1624 (Internet checksum),
IEEE 802.3 framing and AMD PG210.

Replies and the handler's own ARP requests enter the TX path through their
own switch input (`axis_switch_0/S04_AXIS`) between complete data frames.

On the RFSoC 4x2 the handler receives from XXV core 1 (`axis_rx_1`, GT
X0Y7) while core 0 (GT X0Y4) transmits: the board crosses the QSFP28 lanes
between GT channels, and QSFP lane 0 (the QSFP-to-SFP+ adapter) transmits on
X0Y4 but receives on X0Y7. Core 1's registers are at 0xA00D0000.

## Interfaces

| Interface | Clock | Description |
|---|---|---|
| `S_AXIS_RX` | `rx_aclk` | the MAC's RX stream; no `tready`; `tuser` = bad frame at `tlast` |
| `M_AXIS_TX` | `tx_aclk` | replies and ARP requests, one complete frame at a time, no gaps inside a frame |
| `src_mac`, `src_ip`, `dst_ip`, `dst_mac`, `dst_valid` | `tx_aclk` | addresses for the streams' headers (the streams' `m00_axis_aclk` must be `tx_aclk`); `src_mac` is the constant `MAC_ADDR` |
| `S00_AXI` | `s00_axi_aclk` | AXI4-Lite registers |
| `rx_reset` | async | active high (the MAC's `user_rx_reset`), synchronized inside |
| `tx_aresetn` | `tx_aclk` | active low, synchronous |

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `MAC_ADDR` | 0x024D45500001 | interface MAC, fixed in the image (02:4d:45:50:00:01) |
| `DEFAULT_IP` | 0xC0A80463 | `IP_ADDR` reset value (192.168.4.99) |
| `DEFAULT_DST_IP` | 0xC0A80401 | `DST_IP` reset value (192.168.4.1) |
| `TICK_CYCLES` | 156250 | `tx_aclk` cycles per millisecond (156.25 MHz) |
| `RETRY_MS` | 1000 | request period while unresolved or stale |
| `REFRESH_MS` | 60000 | request period while resolved |
| `STALE_MISSES` | 3 | unanswered requests in a row before the entry is stale |

The block design sets the first three from `boards/RFSoC4x2/mep-sdr/eth_addr.tcl`
(make variables `ETH_MAC`, `ETH_IP`, `ETH_DST_IP`).

## Registers

| Offset | Name | Access | Reset | Description |
|---|---|---|---|---|
| 0x00 | `CTRL` | RW | 0x3 | bit 0 answer ARP, bit 1 answer ICMP echo |
| 0x04 | `MAC_LSB` | RO | `MAC_ADDR` | MAC bytes 2-5 |
| 0x08 | `MAC_MSB` | RO | `MAC_ADDR` | MAC bytes 0-1 in bits 15:0 |
| 0x0C | `IP_ADDR` | RW | `DEFAULT_IP` | interface IPv4 address, first byte in 31:24 |
| 0x10 | `ARP_REPLIES` | RO | 0 | ARP replies committed |
| 0x14 | `ICMP_REPLIES` | RO | 0 | echo replies committed |
| 0x18 | `DROPPED` | RO | 0 | requests that would be answered but were not (busy, too long) |
| 0x1C | `DST_IP` | RW | `DEFAULT_DST_IP` | destination IPv4 address |
| 0x20 | `DST_MAC_LSB` | RO | 0 | resolved destination MAC bytes 2-5 |
| 0x24 | `DST_MAC_MSB` | RO | 0 | resolved destination MAC bytes 0-1 in bits 15:0 |
| 0x28 | `ARP_STATUS` | RO | 0 | bit 0 resolved, bit 1 stale, bit 2 reply awaited; 15:8 unanswered requests in a row while resolved; 31:16 seconds since the last accepted reply (both saturate) |
| 0x2C | `ARP_REQUESTS` | RO | 0 | ARP requests sent |
| 0x30 | `ARP_RESOLVES` | RO | 0 | ARP replies accepted from `DST_IP` |

`IP_ADDR` is the one interface address: the streams' source IP and the
address ARP and ping are answered for. MAC byte 0 is the first byte on the
wire. `ARP_REPLIES`, `ICMP_REPLIES` and `DROPPED` reset with the RX side
(`rx_reset`); the resolver and its counters with the TX side.

## What is answered

Checked when the frame's last word arrives; the frame must have no error
flag and be at least 60 bytes long (the MAC already drops shorter frames).

| Request | Conditions | Reply |
|---|---|---|
| ARP | dst MAC broadcast or ours; type 0x0806; htype 1; ptype 0x0800; hlen 6, plen 4; opcode 1; target IP = ours | opcode 2, our MAC/IP as sender, requester as target; 60 bytes |
| ICMP echo | dst MAC ours; type 0x0800; IPv4, IHL 5; header checksum valid; not a fragment; protocol 1; dst IP ours; type 8, code 0; IP length within the frame; frame at most 2048 bytes | addresses swapped, type 0, ICMP checksum updated (RFC 1624); everything else, including the sender's padding, unchanged |

Everything else is ignored, including broadcast pings (by MAC or by IP),
IP options, fragments, VLAN-tagged frames and other protocols.

## Destination resolution

- **Requests:** a 60-byte ARP request for `DST_IP` (sender `MAC_ADDR`,
  `IP_ADDR`; broadcast) as soon as the registers have reached the TX side
  after a reset or an address change, then every `RETRY_MS` until a reply,
  then every `REFRESH_MS`. The refresh also re-teaches a switch where the
  capture host is, which otherwise forgets a host that only receives.
- **Replies accepted:** dst MAC ours; type 0x0806; htype 1, ptype 0x0800,
  hlen 6, plen 4; opcode 2; target MAC ours; target IP = `IP_ADDR`; sender
  IP = `DST_IP`; no error flag; at least 60 bytes. The sender MAC becomes
  `dst_mac` and `dst_valid` goes high. A later reply with another MAC
  replaces it.
- **No answer:** once resolved, a request sent while the previous one is
  unanswered counts as missed; after `STALE_MISSES` the entry is stale but
  kept and used, and requests go every `RETRY_MS`. `dst_valid` never falls
  for lack of replies, so the streams never fall back to broadcast.
- **Address change:** a write to `IP_ADDR` or `DST_IP` changes `src_ip` /
  `dst_ip` and clears `dst_valid` in the same TX cycle, so no stream pairs a
  new IP with the old MAC; the destination is then resolved again.
- **Output priority:** a pending echo or ARP reply goes before a request;
  frames are never interleaved.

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
  continuously). A TX reset during a reply restarts that reply; after a TX
  reset the destination is unresolved until it answers again.

## Structure

| Module | Clock | Function |
|---|---|---|
| `arp_icmp_handler` | - | top level: wiring and the XPM primitives |
| `arp_icmp_handler_rx` | rx | parser, accept rules, RAM write, counters |
| `arp_icmp_handler_tx` | tx | RAM read, header patch, reply output |
| `arp_icmp_handler_arp` | tx | resolver, request generator, stream addresses |
| `arp_icmp_handler_txmux` | tx | replies and requests onto `M_AXIS_TX`, whole frames |
| `arp_icmp_handler_regs` | AXI | registers, configuration, status and counter CDC |
| `inet_csum`, `inet_csum_update` | rx | RFC 1071 sum, RFC 1624 update (reusable) |

Clock crossings are XPM primitives only: the reply RAM
(`xpm_memory_sdpram`, 256 x 64 bits), the reply handoff and the accepted
ARP reply handoff (`xpm_cdc_handshake`) in the top level, the RX reset
synchronizer (`xpm_cdc_async_rst`), and in `arp_icmp_handler_regs` the
configuration to RX and to TX, the resolver status to AXI
(`xpm_cdc_handshake`, all resent continuously) and the counters
(`xpm_cdc_gray`).

## Verification

| Script | Checks | Pass marker |
|---|---|---|
| `hdl/sim_inet_csum.bash` | checksum modules, every request checksum | `INET_CSUM_PASS` |
| `hdl/sim_arp_icmp_handler.bash` | all accept/reject cases, sizes, back-pressure, busy, resets, registers, two clock orders, the handler's own requests byte for byte; then the resolver (`arp_icmp_handler_arp_tb`, timers scaled down): request timing and bytes, accepted and ignored replies, refresh, stale, MAC change, `DST_IP` and `IP_ADDR` changes, counters, TX reset | `ARP_ICMP_HANDLER_PASS`, `ARP_RESOLVER_PASS` |
| `hdl/formal_arp_icmp_handler.bash` | F1-F5 proofs (SymbiYosys) | `ARP_ICMP_HANDLER_FORMAL_PASS` |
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
| F5 | `arp_icmp_handler_arp` | requests are 8-beat, 60-byte frames held until accepted with no gap; the IPs change only with `dst_valid` low; `dst_valid` rises only on a reply from `dst_ip` to `src_ip`; `dst_mac` changes only to such a reply's sender (or to 0 on an address change) |

F3 and F4 use a 16-word RAM and F5 timers of a few cycles; the properties
depend on neither.

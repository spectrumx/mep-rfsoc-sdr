"""Driver for the 10G interface's addresses (``arp_icmp_handler_0``).

The handler holds the interface's MAC (fixed in the bitstream), its IPv4
address and the destination IPv4 address, finds the destination's MAC by
ARP, and drives all four to the UDP streams. The streams send nothing while
the destination is unresolved; they never broadcast.

Register map (``boards/ip/arp_icmp_handler_1.0/README.md``):

==========  ================  ======  ========================================
Offset      Register          Access  Fields
==========  ================  ======  ========================================
``0x04``    ``MAC_LSB``       RO      interface MAC bytes 2-5
``0x08``    ``MAC_MSB``       RO      interface MAC bytes 0-1 in bits 15:0
``0x0c``    ``IP_ADDR``       RW      interface IPv4, first byte in 31:24
``0x1c``    ``DST_IP``        RW      destination IPv4
``0x20``    ``DST_MAC_LSB``   RO      resolved destination MAC bytes 2-5
``0x24``    ``DST_MAC_MSB``   RO      resolved destination MAC bytes 0-1
``0x28``    ``ARP_STATUS``    RO      bit 0 resolved, bit 1 stale, bit 2 reply
                                      awaited, [15:8] unanswered requests,
                                      [31:16] seconds since the last reply
``0x2c``    ``ARP_REQUESTS``  RO      ARP requests sent
``0x30``    ``ARP_RESOLVES``  RO      ARP replies accepted
==========  ================  ======  ========================================

Writing ``IP_ADDR`` or ``DST_IP`` makes the destination unresolved until the
new pair is resolved; the streams drop their packets meanwhile.
"""

import ipaddress
import time

IP_NAME = "arp_icmp_handler_0"

REG_MAC_LSB = 0x04
REG_MAC_MSB = 0x08
REG_IP_ADDR = 0x0C
REG_DST_IP = 0x1C
REG_DST_MAC_LSB = 0x20
REG_DST_MAC_MSB = 0x24
REG_ARP_STATUS = 0x28
REG_ARP_REQUESTS = 0x2C
REG_ARP_RESOLVES = 0x30

# adc_to_udp_stream: packets not sent because the destination was unresolved
REG_STREAM_DROPPED_NO_DST = 0x40

DEFAULT_RESOLVE_TIMEOUT_S = 3.0


class NetInterfaceError(RuntimeError):
    """The interface has no handler, or an address operation failed."""


class DestinationUnresolved(NetInterfaceError):
    """The destination's MAC was not resolved in time."""


def parse_host_ip(value, what="IP address"):
    """Parse a dotted-quad unicast host address; return it as an int."""
    try:
        addr = ipaddress.IPv4Address(str(value).strip())
    except ValueError as exc:
        raise ValueError(f"{what} {value!r} is not an IPv4 address") from exc
    if (addr.is_unspecified or addr.is_multicast or addr.is_reserved
            or int(addr) == 0xFFFFFFFF):
        raise ValueError(f"{what} {addr} is not a unicast host address")
    return int(addr)


def ip_text(value):
    return str(ipaddress.IPv4Address(int(value) & 0xFFFFFFFF))


def mac_text(lsb, msb):
    value = ((int(msb) & 0xFFFF) << 32) | (int(lsb) & 0xFFFFFFFF)
    return ":".join(f"{(value >> (8 * (5 - i))) & 0xFF:02x}" for i in range(6))


class NetInterface:
    """Register-level access to the interface address handler."""

    def __init__(self, ip):
        self._ip = ip

    @classmethod
    def from_overlay(cls, overlay, name=IP_NAME):
        """Return a driver, or None when the overlay has no handler."""
        if overlay is None:
            return None
        ip_dict = getattr(overlay, "ip_dict", None)
        if isinstance(ip_dict, dict) and name not in ip_dict:
            return None
        ip = getattr(overlay, name, None)
        return None if ip is None else cls(ip)

    def read(self, offset):
        ip = self._ip
        reader = ip.read if hasattr(ip, "read") else ip.mmio.read
        return int(reader(offset))

    def write(self, offset, value):
        ip = self._ip
        writer = ip.write if hasattr(ip, "write") else ip.mmio.write
        writer(offset, int(value))

    # -- addresses ----------------------------------------------------------
    def src_mac(self):
        return mac_text(self.read(REG_MAC_LSB), self.read(REG_MAC_MSB))

    def src_ip(self):
        return ip_text(self.read(REG_IP_ADDR))

    def dst_ip(self):
        return ip_text(self.read(REG_DST_IP))

    def set_src_ip(self, value):
        ip = parse_host_ip(value, "source IP")
        if ip == self.read(REG_DST_IP):
            raise ValueError(f"source IP {ip_text(ip)} equals the destination IP")
        self.write(REG_IP_ADDR, ip)

    def set_dst_ip(self, value):
        ip = parse_host_ip(value, "destination IP")
        if ip == self.read(REG_IP_ADDR):
            raise ValueError(f"destination IP {ip_text(ip)} equals the source IP")
        self.write(REG_DST_IP, ip)

    # -- resolver -----------------------------------------------------------
    def status(self):
        st = self.read(REG_ARP_STATUS)
        resolved = bool(st & 0x1)
        return {
            "src_mac": self.src_mac(),
            "src_ip": self.src_ip(),
            "dst_ip": self.dst_ip(),
            "dst_mac": (mac_text(self.read(REG_DST_MAC_LSB), self.read(REG_DST_MAC_MSB))
                        if resolved else None),
            "resolved": resolved,
            "stale": bool(st & 0x2),
            "reply_awaited": bool(st & 0x4),
            "unanswered_requests": (st >> 8) & 0xFF,
            "seconds_since_reply": (st >> 16) & 0xFFFF,
            "arp_requests": self.read(REG_ARP_REQUESTS),
            "arp_resolves": self.read(REG_ARP_RESOLVES),
        }

    def resolved(self):
        return bool(self.read(REG_ARP_STATUS) & 0x1)

    def wait_resolved(self, timeout_s=DEFAULT_RESOLVE_TIMEOUT_S, poll_s=0.01,
                      clock=time.monotonic, sleep=time.sleep):
        """Wait until the destination is resolved; raise DestinationUnresolved."""
        deadline = clock() + timeout_s
        while not self.resolved():
            if clock() >= deadline:
                raise DestinationUnresolved(
                    f"destination {self.dst_ip()} did not answer ARP within "
                    f"{timeout_s:g} s (interface {self.src_ip()})"
                )
            sleep(poll_s)

"""Driver for the PPS synchronization controller (``pps_sync_ctrl_0``).

The controller coordinates the RFDC tile-0 and tile-2 stream resets so both
tiles start on the same PPS edge. Each tile detects the PPS edge on its own
clock, sampled at 8x that clock, and reports the fast cycle (``phase``, 0-7)
at which the edge reached its tile; ``PHASE_ADJUST`` delays each tile's edge
by 0-7 fast cycles to keep ``phase`` away from the 7-to-0 wrap. It boots in
bypass, where the controlled resets follow their base resets and the design
behaves like the legacy one.

Register map (``boards/ip/pps_sync_ctrl/README.md``):

==========  ==================  ======  ==========================================
Offset      Register            Access  Fields
==========  ==================  ======  ==========================================
``0x00``    ``ID_VERSION``      RO      ``0x50530003``
``0x04``    ``CONTROL``         RW      bit 0 ``BYPASS`` (reset 1)
``0x08``    ``COMMAND``         WO      bit 0 arm, bit 1 disarm, bit 2 clear errors
``0x0c``    ``STATUS``          RO      bit 0 both armed, bit 1 arm pending,
                                        bit 2 both started, bit 3 error summary,
                                        bit 4 controlled mode active
``0x10``    ``TILE0_STATUS``    RO      bit 0 armed, bit 1 started, [15:8] generation
``0x14``    ``TILE2_STATUS``    RO      as ``TILE0_STATUS``
``0x18``    ``ARM_GENERATION``  RO      [7:0] issued arm generation
``0x1c``    ``PPS_SEQUENCE``    RO      accepted PPS sequence
``0x20``    ``ERROR_STATUS``    RW1C    bit 0 late arm (never set), bit 1 generation
                                        mismatch, bit 2 invalid command
``0x24``    ``PHASE_ADJUST``    RW      [2:0] tile 0, [10:8] tile 2 (fast cycles)
``0x28``    ``TILE0_PPS``       RO      [2:0] phase, bit 3 near the wrap (0 or 7),
                                        bit 4 edge seen, bit 5 fast clock locked
``0x2c``    ``TILE0_EDGE_COUNT``RO      PPS edges detected by tile 0
``0x30``    ``TILE2_PPS``       RO      as ``TILE0_PPS``
``0x34``    ``TILE2_EDGE_COUNT``RO      PPS edges detected by tile 2
==========  ==================  ======  ==========================================

A command write's AXI response returns only after the controller's timing
domain has consumed it, so sequential writes are ordered. A new arm or disarm
must wait until the previous one has reached both tiles (``both_armed`` after
an arm); otherwise the controller flags ``invalid_command``.
"""

import time
from dataclasses import asdict, dataclass

IP_NAME = "pps_sync_ctrl_0"
ID_VERSION = 0x5053_0003

REG_ID_VERSION = 0x00
REG_CONTROL = 0x04
REG_COMMAND = 0x08
REG_STATUS = 0x0C
REG_TILE0_STATUS = 0x10
REG_TILE2_STATUS = 0x14
REG_ARM_GENERATION = 0x18
REG_PPS_SEQUENCE = 0x1C
REG_ERROR_STATUS = 0x20
REG_PHASE_ADJUST = 0x24
REG_TILE0_PPS = 0x28
REG_TILE0_EDGE_COUNT = 0x2C
REG_TILE2_PPS = 0x30
REG_TILE2_EDGE_COUNT = 0x34

# Fast PPS sampling cycles per tile clock, and the fixed fast cycles from the
# first sampling edge to the tile's toggle (pps_sync_ctrl_edge.v). The tile
# clock edge that takes the PPS comes
#   EDGE_LATENCY_FAST + phase_adjust + FAST_PER_TILE_CLOCK - phase
# fast cycles after the first sampling edge.
FAST_PER_TILE_CLOCK = 8
EDGE_LATENCY_FAST = 4

CONTROL_BYPASS = 0x1
COMMAND_ARM = 0x1
COMMAND_DISARM = 0x2
COMMAND_CLEAR_ERRORS = 0x4

ERROR_LATE_ARM = 0x1
ERROR_GENERATION_MISMATCH = 0x2
ERROR_INVALID_COMMAND = 0x4
ERROR_ALL = ERROR_LATE_ARM | ERROR_GENERATION_MISMATCH | ERROR_INVALID_COMMAND


class PpsSyncError(RuntimeError):
    """The PPS sync controller is missing, unexpected, or rejected a command."""


@dataclass(frozen=True)
class TileStatus:
    armed: bool
    started: bool
    arm_generation: int

    @classmethod
    def decode(cls, value):
        return cls(
            armed=bool(value & 0x1),
            started=bool(value & 0x2),
            arm_generation=(value >> 8) & 0xFF,
        )


@dataclass(frozen=True)
class TilePps:
    """One tile's PPS edge detector: last edge phase, count and lock."""
    phase: int
    near_wrap: bool
    edge_seen: bool
    fast_locked: bool
    edge_count: int
    phase_adjust: int

    @classmethod
    def decode(cls, value, edge_count, phase_adjust):
        return cls(
            phase=value & 0x7,
            near_wrap=bool(value & 0x8),
            edge_seen=bool(value & 0x10),
            fast_locked=bool(value & 0x20),
            edge_count=edge_count,
            phase_adjust=phase_adjust,
        )

    def fast_cycles_to_tile_edge(self):
        """Fast cycles from the first PPS sampling edge to the tile clock
        edge that took it (see EDGE_LATENCY_FAST)."""
        return (EDGE_LATENCY_FAST + self.phase_adjust
                + FAST_PER_TILE_CLOCK - self.phase)


@dataclass(frozen=True)
class PpsSyncStatus:
    bypass: bool
    both_armed: bool
    arm_pending: bool
    both_started: bool
    error_summary: bool
    controlled_active: bool
    arm_generation: int
    pps_sequence: int
    tile0: TileStatus
    tile2: TileStatus
    tile0_pps: TilePps
    tile2_pps: TilePps
    late_arm: bool
    generation_mismatch: bool
    invalid_command: bool

    def as_dict(self):
        """JSON-friendly form used in the service status payload."""
        return {
            "mode": "bypass" if self.bypass else "controlled",
            "armed": self.both_armed,
            "arm_pending": self.arm_pending,
            "started": self.both_started,
            "controlled_active": self.controlled_active,
            "arm_generation": self.arm_generation,
            "pps_sequence": self.pps_sequence,
            "tile0": asdict(self.tile0),
            "tile2": asdict(self.tile2),
            "tile0_pps": asdict(self.tile0_pps),
            "tile2_pps": asdict(self.tile2_pps),
            "errors": {
                "late_arm": self.late_arm,
                "generation_mismatch": self.generation_mismatch,
                "invalid_command": self.invalid_command,
            },
        }


class PpsSyncCtrl:
    """Register-level access to one PPS sync controller instance."""

    def __init__(self, ip):
        self._ip = ip

    @classmethod
    def from_overlay(cls, overlay, name=IP_NAME):
        """Return a driver, or None when the overlay has no such controller."""
        if overlay is None:
            return None
        ip_dict = getattr(overlay, "ip_dict", None)
        if isinstance(ip_dict, dict) and name not in ip_dict:
            return None
        ip = getattr(overlay, name, None)
        return None if ip is None else cls(ip)

    # -- raw access -------------------------------------------------------
    def read(self, offset):
        ip = self._ip
        reader = ip.read if hasattr(ip, "read") else ip.mmio.read
        return int(reader(offset))

    def write(self, offset, value):
        ip = self._ip
        writer = ip.write if hasattr(ip, "write") else ip.mmio.write
        writer(offset, int(value))

    # -- identification ---------------------------------------------------
    def version(self):
        return self.read(REG_ID_VERSION)

    def check_version(self):
        value = self.version()
        if value != ID_VERSION:
            raise PpsSyncError(
                f"unexpected PPS sync controller ID_VERSION 0x{value:08x} "
                f"(expected 0x{ID_VERSION:08x})"
            )
        return value

    # -- control ----------------------------------------------------------
    @property
    def bypass(self):
        return bool(self.read(REG_CONTROL) & CONTROL_BYPASS)

    def set_bypass(self, enabled):
        self.write(REG_CONTROL, CONTROL_BYPASS if enabled else 0)

    def arm(self):
        self.write(REG_COMMAND, COMMAND_ARM)

    def disarm(self):
        self.write(REG_COMMAND, COMMAND_DISARM)

    def phase_adjust(self):
        """(tile 0, tile 2) PPS phase adjust in fast cycles."""
        value = self.read(REG_PHASE_ADJUST)
        return value & 0x7, (value >> 8) & 0x7

    def set_phase_adjust(self, tile0, tile2):
        if not (0 <= tile0 <= 7 and 0 <= tile2 <= 7):
            raise ValueError("PPS phase adjust must be 0-7 fast cycles")
        self.write(REG_PHASE_ADJUST, (tile2 << 8) | tile0)

    def tile_pps(self):
        """(tile 0, tile 2) PPS edge detector status."""
        adjust0, adjust2 = self.phase_adjust()
        return (
            TilePps.decode(self.read(REG_TILE0_PPS),
                           self.read(REG_TILE0_EDGE_COUNT), adjust0),
            TilePps.decode(self.read(REG_TILE2_PPS),
                           self.read(REG_TILE2_EDGE_COUNT), adjust2),
        )

    def clear_errors(self, mask=ERROR_ALL):
        """Clear sticky errors (write-one-to-clear on ERROR_STATUS)."""
        self.write(REG_ERROR_STATUS, mask & ERROR_ALL)

    def errors(self):
        return self.read(REG_ERROR_STATUS) & ERROR_ALL

    # -- status -----------------------------------------------------------
    def status(self):
        status = self.read(REG_STATUS)
        errors = self.errors()
        tile0_pps, tile2_pps = self.tile_pps()
        return PpsSyncStatus(
            bypass=self.bypass,
            both_armed=bool(status & 0x01),
            arm_pending=bool(status & 0x02),
            both_started=bool(status & 0x04),
            error_summary=bool(status & 0x08),
            controlled_active=bool(status & 0x10),
            arm_generation=self.read(REG_ARM_GENERATION) & 0xFF,
            pps_sequence=self.read(REG_PPS_SEQUENCE),
            tile0=TileStatus.decode(self.read(REG_TILE0_STATUS)),
            tile2=TileStatus.decode(self.read(REG_TILE2_STATUS)),
            tile0_pps=tile0_pps,
            tile2_pps=tile2_pps,
            late_arm=bool(errors & ERROR_LATE_ARM),
            generation_mismatch=bool(errors & ERROR_GENERATION_MISMATCH),
            invalid_command=bool(errors & ERROR_INVALID_COMMAND),
        )

    def wait_for(self, predicate, timeout_s, poll_s=0.001, clock=time.monotonic,
                 sleep=time.sleep):
        """Poll status until predicate(status) is true; return that status."""
        deadline = clock() + timeout_s
        while True:
            status = self.status()
            if predicate(status):
                return status
            if clock() >= deadline:
                raise PpsSyncError(
                    f"PPS sync controller did not reach the expected state "
                    f"within {timeout_s}s: {status.as_dict()}"
                )
            sleep(poll_s)

"""Shared command-line options for RFSoC service and direct control."""

import argparse
import sys

if __package__ in (None, ""):
    from capture_control import (
        ADC_IF_MHZ,
        ALL_CHANNELS,
        CAPTURE_MODE_CHOICES,
        TX_CHANNEL_CHOICES,
        TX_MAX_AMPLITUDE_BINS,
    )
else:
    from .capture_control import (
        ADC_IF_MHZ,
        ALL_CHANNELS,
        CAPTURE_MODE_CHOICES,
        TX_CHANNEL_CHOICES,
        TX_MAX_AMPLITUDE_BINS,
    )


LOG_LEVELS = ("DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL")


class DirectArgumentParser(argparse.ArgumentParser):
    """Permit the direct interface name before or after startup options.

    The inherited ``--channels`` option takes one or more values. Standard
    argparse would otherwise consume a trailing ``agent``/``run`` token as a
    channel before it considers positional arguments.
    """

    _interfaces = ("tui", "agent", "run")
    _single_value_options = {
        "-f",
        "--freq",
        "--tx-channel",
        "--tx-center-freq",
        "--tx-offset-freq",
        "--tx-amplitude",
        "--log-level",
        "-l",
        "--bitfile",
        "--capture-mode",
        "--tx-dac-rate-mhz",
    }

    def parse_args(self, args=None, namespace=None):
        args = list(sys.argv[1:] if args is None else args)
        positional_indexes = self._find_positionals(args)
        interface_indexes = [
            index for index in positional_indexes if args[index] in self._interfaces
        ]
        if interface_indexes:
            interface_index = interface_indexes[0]
            ordered_indexes = [interface_index]
            if args[interface_index] == "run":
                plan_indexes = [
                    index for index in positional_indexes if index != interface_index
                ]
                if plan_indexes:
                    ordered_indexes.append(plan_indexes[0])
            prefix = [args[index] for index in ordered_indexes]
            args = prefix + [
                token for index, token in enumerate(args) if index not in ordered_indexes
            ]
        return super().parse_args(args, namespace)

    def _find_positionals(self, args):
        positionals = []
        index = 0
        while index < len(args):
            token = args[index]
            if token in self._single_value_options:
                index += 2
                continue
            if token in ("-c", "--channels"):
                index += 1
                while index < len(args) and args[index] in ALL_CHANNELS:
                    index += 1
                continue
            if not token.startswith("-"):
                positionals.append(index)
            index += 1
        return positionals


def add_hardware_arguments(parser):
    parser.add_argument(
        "-f",
        "--freq",
        type=float,
        default=ADC_IF_MHZ,
        help="IF/NCO frequency in MHz",
    )
    parser.add_argument(
        "-c",
        "--channels",
        type=str,
        nargs="+",
        choices=ALL_CHANNELS,
        default=["A"],
        help="RX channels to capture",
    )
    parser.add_argument(
        "--capture-mode",
        choices=CAPTURE_MODE_CHOICES,
        default=None,
        help="filtered: ADC 4096 MSPS with the fabric 4x filter (default on "
        "bitstreams with decimators); direct: ADC 1024 MSPS, decimators "
        "bypassed, shortest PPS start latency (the only mode without them)",
    )
    parser.add_argument(
        "-r",
        "--reset",
        action="store_true",
        help="Start with ADC capture held in reset",
    )
    parser.add_argument(
        "-i",
        "--internal_clock",
        action="store_true",
        help="Use internal clock instead of external ref",
    )
    parser.add_argument(
        "--pps-sync",
        action="store_true",
        help="Start capture with the PPS sync controller (RFDC tiles released "
        "together on the next PPS) instead of the legacy next-PPS gate; "
        "external clock only",
    )
    parser.add_argument(
        "--tx-channel",
        type=str,
        default=None,
        choices=TX_CHANNEL_CHOICES,
        help="TX DAC output channel: A, B, A,B, or None; default is safe-off",
    )
    parser.add_argument(
        "--tx-center-freq",
        type=float,
        default=None,
        help="Stage selected TX DAC RFDC mixer/NCO center frequency in MHz",
    )
    parser.add_argument(
        "--tx-offset-freq",
        type=float,
        default=None,
        help="Stage selected TX function-generator baseband offset frequency in MHz",
    )
    parser.add_argument(
        "--tx-amplitude",
        type=int,
        default=None,
        help=f"TX waveform peak amplitude in DAC bins, 0..{TX_MAX_AMPLITUDE_BINS}",
    )
    parser.add_argument(
        "--tx-dac-rate-mhz",
        type=float,
        default=None,
        help="TX DAC sample rate in MSPS: 1024 (default) or 983.04 (loopback "
        "tests: moves the DAC's interpolation images off the receive aliases)",
    )
    parser.add_argument(
        "--tx-start",
        action="store_true",
        help="Start TX after startup configuration is complete",
    )
    parser.add_argument(
        "--src-ip",
        type=str,
        default=None,
        help="10G interface IPv4 address (default: the bitstream's build-time value)",
    )
    parser.add_argument(
        "--dst-ip",
        type=str,
        default=None,
        help="Destination IPv4 address for the UDP streams, on the interface's "
        "subnet (default: the bitstream's build-time value)",
    )
    parser.add_argument(
        "--arp-timeout",
        type=float,
        default=3.0,
        help="Seconds a capture start waits for the destination to answer ARP",
    )
    parser.add_argument(
        "--log-level",
        "-l",
        type=str,
        default="INFO",
        choices=LOG_LEVELS,
    )
    return parser


def build_service_parser():
    parser = argparse.ArgumentParser(description="Tune RFSoC and stream data over QSFP")
    return add_hardware_arguments(parser)


def build_direct_parser():
    parser = DirectArgumentParser(
        description="Control RFSoC directly with a TUI or machine-readable session"
    )
    add_hardware_arguments(parser)
    parser.add_argument(
        "--bitfile",
        default=None,
        help="Load an explicit development bitfile instead of the packaged artifact",
    )
    parser.add_argument(
        "--allow-register-writes",
        action="store_true",
        help="Permit agent/batch register writes within HWH-described IP ranges",
    )
    parser.add_argument(
        "--allow-tx",
        action="store_true",
        help="Permit agent/batch TX start operations",
    )
    parser.add_argument(
        "interface",
        nargs="?",
        choices=("tui", "agent", "run"),
        default="tui",
        help="Direct interface; default: tui",
    )
    parser.add_argument(
        "test_plan",
        nargs="?",
        help="Versioned JSON test plan for run mode",
    )
    return parser

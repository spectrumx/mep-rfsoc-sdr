"""Interactive terminal UI for a live :class:`CaptureController`."""

import json
import time
from enum import Enum

from .capture_control import (
    ALL_CHANNELS,
    TX_CHANNEL_CHOICES,
    parse_capture_channels,
    parse_capture_mode,
    parse_tx_amplitude_bins,
    parse_tx_offset_mhz,
)
from .net_interface import parse_host_ip


def _network_field(state, key):
    return (state.get("network") or {}).get(key) or "n/a"


def _network_summary(state):
    """One line for the 10G interface addresses and the ARP state."""
    net = state.get("network")
    if not net:
        return "no address handler in this bitstream"
    if net.get("resolved"):
        arp = "resolved %s%s" % (net.get("dst_mac"), " (stale)" if net.get("stale") else "")
    else:
        arp = "UNRESOLVED (streams send nothing)"
    line = "%s %s -> %s, %s" % (net.get("src_mac"), net.get("src_ip"), net.get("dst_ip"), arp)
    if net.get("last_error"):
        line += "\n     last error: %s" % net["last_error"]
    return line


class TuiExit(Enum):
    SHUTDOWN = "shutdown"
    IPYTHON = "ipython"


def validate_configuration_value(name, value):
    """Validate and normalize one editable TUI value without touching hardware."""

    if name == "rx_channels":
        return parse_capture_channels(value.replace(" ", ""))
    if name in ("adc_if_mhz", "tx_center_freq_mhz"):
        return float(value)
    if name == "capture_mode":
        return parse_capture_mode(value)
    if name in ("frequency_metadata_hz", "sample_rate_metadata_hz"):
        parsed = float(value)
        if name == "sample_rate_metadata_hz" and parsed <= 0:
            raise ValueError("Sample-rate metadata must be greater than zero")
        return parsed
    if name == "tx_offset_freq_mhz":
        return parse_tx_offset_mhz(value)
    if name == "tx_amplitude_bins":
        return parse_tx_amplitude_bins(value)
    if name in ("src_ip", "dst_ip"):
        parse_host_ip(value, "source IP" if name == "src_ip" else "destination IP")
        return value.strip()
    if name == "tx_channel":
        if value not in TX_CHANNEL_CHOICES:
            raise ValueError("TX channel must be one of %s" % (TX_CHANNEL_CHOICES,))
        return value
    raise ValueError("Unknown configuration field: %s" % name)


class ControlTui:
    """A dialog-based full-screen TUI that remains usable over ordinary SSH."""

    def __init__(self, controller):
        self.controller = controller
        self.events = []
        self._dialogs = None

    def run(self):
        try:
            from prompt_toolkit.shortcuts import (
                input_dialog,
                message_dialog,
                radiolist_dialog,
                yes_no_dialog,
            )
        except ImportError as exc:
            raise RuntimeError(
                "The rfsoc_control TUI requires the prompt_toolkit runtime dependency"
            ) from exc
        self._dialogs = {
            "input": input_dialog,
            "message": message_dialog,
            "radio": radiolist_dialog,
            "confirm": yes_no_dialog,
        }
        self._event("TUI started; hardware is initialized and capture is reset")
        while True:
            choice = self._radio(
                "RFSoC direct control",
                self._overview_text(),
                [
                    ("refresh", "Refresh status"),
                    ("configuration", "Configuration"),
                    ("capture", "Capture control"),
                    ("tx", "TX control"),
                    ("registers", "Register browser/editor"),
                    ("pll", "PLL configuration"),
                    ("events", "Event log"),
                    ("help", "Help"),
                    ("ipython", "Exit TUI and enter IPython"),
                    ("exit", "Exit and safely shut down"),
                ],
            )
            if choice is None or choice == "exit":
                if self._confirm("Exit", "Reset RX, disable TX, and exit?"):
                    return TuiExit.SHUTDOWN
                continue
            if choice == "ipython":
                if self._confirm(
                    "Enter IPython",
                    "Close the TUI and retain this live overlay in IPython?",
                ):
                    return TuiExit.IPYTHON
                continue
            try:
                self._dispatch(choice)
            except Exception as exc:
                self._event("FAILED %s: %s" % (choice, exc))
                self._message("Operation failed", str(exc))

    def _dispatch(self, choice):
        if choice == "refresh":
            self.controller.status()
            self._event("Status refreshed")
        elif choice == "configuration":
            self._configuration_menu()
        elif choice == "capture":
            self._capture_menu()
        elif choice == "tx":
            self._tx_menu()
        elif choice == "registers":
            self._register_menu()
        elif choice == "pll":
            self._pll_menu()
        elif choice == "events":
            self._message("Event log", "\n".join(self.events[-30:]) or "No events")
        elif choice == "help":
            self._message("Help", self._help_text())

    def _configuration_menu(self):
        state = self.controller.status(refresh=False)
        choice = self._radio(
            "Configuration",
            "Select a live setting. Each change is validated and confirmed before apply.",
            [
                ("rx_channels", "RX channels: %s" % ",".join(state["channels"])),
                ("adc_if_mhz", "ADC IF/NCO: %.6f MHz" % (state["f_if_hz"] / 1e6)),
                (
                    "capture_mode",
                    "Capture mode: %s (ADC %.0f MSPS)"
                    % (state["capture_mode"], state["adc_sample_rate_mhz"]),
                ),
                (
                    "frequency_metadata_hz",
                    "Frequency metadata: %.3f Hz" % state["f_c_hz"],
                ),
                (
                    "sample_rate_metadata_hz",
                    "Sample-rate metadata: %.3f Hz" % state["f_s"],
                ),
                (
                    "tx_channel",
                    "TX channels: %s" % (",".join(state["tx_channels"]) or "None"),
                ),
                (
                    "tx_center_freq_mhz",
                    "TX center: %s MHz" % state["tx_center_freq"],
                ),
                ("tx_offset_freq_mhz", "TX offset: %s MHz" % state["tx_offset_freq"]),
                ("tx_amplitude_bins", "TX amplitude: %s bins" % state["tx_amplitude_bins"]),
                ("src_ip", "10G interface IP: %s" % _network_field(state, "src_ip")),
                ("dst_ip", "Destination IP: %s" % _network_field(state, "dst_ip")),
                (None, "Back"),
            ],
        )
        if choice is None:
            return
        current = self._current_config_value(choice, state)
        entered = self._input(
            "Edit configuration",
            "%s\nCurrent/applied value: %s\nEnter pending value:"
            % (choice, current),
            str(current),
        )
        if entered is None:
            return
        pending = validate_configuration_value(choice, entered)
        if not self._confirm(
            "Apply configuration",
            "Field: %s\nApplied: %s\nPending: %s" % (choice, current, pending),
        ):
            self._event("Cancelled %s change" % choice)
            return
        result = self._apply_configuration(choice, pending)
        self._event("Applied %s=%s" % (choice, pending))
        self._message("Configuration applied", self._pretty(result))

    @staticmethod
    def _current_config_value(name, state):
        values = {
            "rx_channels": ",".join(state["channels"]),
            "adc_if_mhz": state["f_if_hz"] / 1e6,
            "capture_mode": state["capture_mode"],
            "frequency_metadata_hz": state["f_c_hz"],
            "sample_rate_metadata_hz": state["f_s"],
            "tx_channel": ",".join(state["tx_channels"]) or "None",
            "tx_center_freq_mhz": state["tx_center_freq"],
            "tx_offset_freq_mhz": state["tx_offset_freq"],
            "tx_amplitude_bins": state["tx_amplitude_bins"],
            "src_ip": _network_field(state, "src_ip"),
            "dst_ip": _network_field(state, "dst_ip"),
        }
        return values[name]

    def _apply_configuration(self, name, value):
        methods = {
            "rx_channels": self.controller.set_rx_channels,
            "adc_if_mhz": self.controller.set_adc_if,
            "capture_mode": self.controller.set_capture_mode,
            "frequency_metadata_hz": self.controller.set_frequency_metadata,
            "sample_rate_metadata_hz": self.controller.set_sample_rate_metadata,
            "tx_channel": self.controller.set_tx_channel,
            "tx_center_freq_mhz": self.controller.set_tx_center_freq,
            "tx_offset_freq_mhz": self.controller.set_tx_offset_freq,
            "tx_amplitude_bins": self.controller.set_tx_amplitude,
            "src_ip": self.controller.set_src_ip,
            "dst_ip": self.controller.set_dst_ip,
        }
        return methods[name](value)

    def _capture_menu(self):
        choice = self._radio(
            "Capture control",
            "Legacy capture modes put the PPS sync controller in bypass; the "
            "synchronized mode uses it instead of the legacy gate.",
            [
                ("reset", "Reset selected RX streams"),
                ("immediate", "Start immediate capture"),
                ("next_pps", "Start legacy next-PPS capture"),
                ("synced_pps", "Capture on next PPS (synchronized)"),
                (None, "Back"),
            ],
        )
        if choice is None:
            return
        methods = {
            "reset": self.controller.reset,
            "immediate": self.controller.capture_now,
            "next_pps": self.controller.capture_next_pps,
            "synced_pps": self.controller.capture_synced_pps,
        }
        result = methods[choice]()
        self._event("Capture action: %s" % choice)
        self._message("Capture result", self._pretty(result))

    def _tx_menu(self):
        state = self.controller.status(refresh=False)
        choice = self._radio(
            "TX control",
            "TX is %s. Start requires staged channel and amplitude configuration."
            % ("ON" if state["tx_enabled"] else "OFF"),
            [("start", "Start TX"), ("stop", "Stop TX"), (None, "Back")],
        )
        if choice is None:
            return
        if choice == "start" and not self._confirm(
            "Start TX", "Enable the configured TX waveform now?"
        ):
            return
        result = self.controller.start_tx() if choice == "start" else self.controller.stop_tx()
        self._event("TX %s" % choice)
        self._message("TX result", self._pretty(result))

    def _pll_menu(self):
        converter = self._radio(
            "PLL type", "Select converter type", [("adc", "ADC"), ("dac", "DAC")]
        )
        if converter is None:
            return
        tile = self._input("PLL tile", "Enter tile number:", "0")
        if tile is None:
            return
        result = self.controller.pll_config(converter, int(tile, 0))
        self._event("Read %s PLL tile %s" % (converter, tile))
        self._message("PLL configuration", self._pretty(result))

    def _register_menu(self):
        ips = self.controller.list_ips()
        if not ips:
            self._message("Registers", "The overlay exposes no HWH-described IP blocks")
            return
        ip_name = self._radio(
            "Register browser",
            "Select an HWH-described IP block",
            [
                (
                    ip["name"],
                    "%s (base=%s range=%s)"
                    % (ip["name"], ip["phys_addr"], ip["addr_range"]),
                )
                for ip in ips
            ],
        )
        if ip_name is None:
            return
        registers = self.controller.list_registers(ip_name)
        selections = []
        for register in registers:
            selections.append(
                (
                    ("named", register["name"]),
                    "%s @ 0x%X (%s)"
                    % (
                        register["name"],
                        register["offset"] or 0,
                        register["access"] or "access unspecified",
                    ),
                )
            )
        selections.append((("raw", None), "Expert raw offset within this IP"))
        selected = self._radio(
            "Register", "Select a documented register or expert raw offset", selections
        )
        if selected is None:
            return
        kind, register = selected
        offset = None
        if kind == "raw":
            value = self._input(
                "Expert raw offset", "Enter an aligned offset within %s:" % ip_name, "0x0"
            )
            if value is None:
                return
            offset = int(value, 0)
        current = self.controller.read_register(ip_name, register=register, offset=offset)
        action = self._radio(
            "Register value",
            self._pretty(current),
            [("refresh", "Refresh/read"), ("write", "Write value"), (None, "Back")],
        )
        if action in (None, "refresh"):
            if action == "refresh":
                self._message(
                    "Register read",
                    self._pretty(
                        self.controller.read_register(
                            ip_name, register=register, offset=offset
                        )
                    ),
                )
            return
        new_text = self._input("Register write", "Enter unsigned 32-bit value:", "0x0")
        if new_text is None:
            return
        new_value = int(new_text, 0)
        target = "%s.%s" % (ip_name, register) if register else "%s+0x%X" % (ip_name, offset)
        warning = (
            "EXPERT RAW WRITE\n" if kind == "raw" else "DOCUMENTED REGISTER WRITE\n"
        )
        if not self._confirm(
            "Confirm register write",
            warning
            + "Target: %s\nAbsolute address: %s\nOld: %s\nNew: 0x%08X"
            % (target, current["absolute_address"], current["value_hex"], new_value),
        ):
            self._event("Cancelled register write to %s" % target)
            return
        result = self.controller.write_register(
            ip_name,
            new_value,
            register=register,
            offset=offset,
            raw=(kind == "raw"),
        )
        self._event("Register write %s <- 0x%08X" % (target, new_value))
        self._message("Register write result", self._pretty(result))

    def _overview_text(self):
        try:
            state = self.controller.status()
            artifacts = self.controller.artifact_identity()
            return (
                "State: {state}  PPS: {pps_count}  clock: {clock}\n"
                "RX: {rx}  IF: {if_mhz:.6f} MHz  metadata: {metadata:.3f} Hz\n"
                "TX: {tx_state}  channels: {tx_channels}  center: {center} MHz  "
                "offset: {offset} MHz  amplitude: {amplitude}\n"
                "10G: {network}\n"
                "Package: {package}\nBitfile: {bitfile}\n\nRecent events:\n{events}"
            ).format(
                state=state["state"],
                pps_count=state["pps_count"],
                clock=artifacts["clock_source"],
                rx=",".join(state["channels"]),
                if_mhz=state["f_if_hz"] / 1e6,
                metadata=state["f_c_hz"],
                tx_state="ON" if state["tx_enabled"] else "OFF",
                tx_channels=",".join(state["tx_channels"]) or "None",
                center=state["tx_center_freq"],
                offset=state["tx_offset_freq"],
                amplitude=state["tx_amplitude_bins"],
                network=_network_summary(state),
                package=artifacts["package_version"],
                bitfile=artifacts["bitfile_path"],
                events="\n".join(self.events[-5:]),
            )
        except Exception as exc:
            return "Status refresh failed: %s\n\nRecent events:\n%s" % (
                exc,
                "\n".join(self.events[-5:]),
            )

    @staticmethod
    def _help_text():
        return (
            "Use arrow keys and Enter to select an action; Tab moves between dialog "
            "buttons. Configuration edits show applied and pending values before they "
            "are written. Immediate and next-PPS are the existing legacy capture paths. "
            "Register access is confined to IP ranges described by the loaded HWH. Raw "
            "writes are expert operations and always require confirmation. Entering "
            "IPython closes the TUI and preserves the live overlay until IPython exits."
        )

    def _event(self, message):
        self.events.append("%s %s" % (time.strftime("%H:%M:%S"), message))

    @staticmethod
    def _pretty(value):
        return json.dumps(value, indent=2, sort_keys=True, default=str)

    def _radio(self, title, text, values):
        return self._dialogs["radio"](title=title, text=text, values=values).run()

    def _input(self, title, text, default=""):
        return self._dialogs["input"](
            title=title, text=text, default=default
        ).run()

    def _message(self, title, text):
        return self._dialogs["message"](title=title, text=text).run()

    def _confirm(self, title, text):
        return bool(self._dialogs["confirm"](title=title, text=text).run())


def run_tui(controller):
    return ControlTui(controller).run()

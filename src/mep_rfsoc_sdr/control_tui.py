"""Full-screen terminal UI for a live :class:`CaptureController`.

Layout: telemetry and state on the left (a summary panel above tabbed field
tables and an event log), commands on the right (one tab per group, every
controller operation present), and a one-line command status below them.
Hardware calls run in worker threads; the controller serializes them.
"""

import logging
import time
from enum import Enum

from .agent_interface import CONFIG_SETTERS, _configuration
from .capture_control import (
    ALL_CHANNELS,
    TX_CHANNEL_CHOICES,
    TX_DAC_RATE_CHOICES_MHZ,
    parse_capture_channels,
    parse_capture_mode,
    parse_tx_amplitude_bins,
    parse_tx_dac_rate,
    parse_tx_offset_mhz,
)
from .net_interface import parse_host_ip

POLL_INTERVAL_S = 1.0
CONFIRM_WINDOW_S = 3.0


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
    if name == "tx_dac_rate_mhz":
        return parse_tx_dac_rate(value)
    if name in ("src_ip", "dst_ip"):
        parse_host_ip(value, "source IP" if name == "src_ip" else "destination IP")
        return value.strip()
    if name == "tx_channel":
        if value not in TX_CHANNEL_CHOICES:
            raise ValueError("TX channel must be one of %s" % (TX_CHANNEL_CHOICES,))
        return value
    raise ValueError("Unknown configuration field: %s" % name)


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


def _mhz(hz):
    return "n/a" if hz is None else "%.6f MHz" % (hz / 1e6)


def _summary_text(state, identity):
    """The state panel: what is running, where it is tuned, and the 10G link."""
    pps = state.get("pps_sync") or {}
    dec = state.get("decimator") or {}
    sat = [ch for ch, on in (dec.get("saturation") or {}).items() if on]
    lines = [
        "State %s   RX %s   TX %s" % (state.get("state"), state.get("state_RX"), state.get("state_TX")),
        "Mode %s (ADC %g MSPS)   channels %s"
        % (state.get("capture_mode"), state.get("adc_sample_rate_mhz") or 0, ",".join(state.get("channels") or [])),
        "Center %s   IF/NCO %s   fs %s" % (_mhz(state.get("f_c_hz")), _mhz(state.get("f_if_hz")), _mhz(state.get("f_s"))),
        "PPS count %s   sync %s%s" % (
            state.get("pps_count"),
            pps.get("mode", "n/a"),
            "   ERRORS %s" % ",".join(k for k, v in (pps.get("errors") or {}).items() if v)
            if any((pps.get("errors") or {}).values()) else "",
        ),
        "10G " + _network_summary(state),
        "Saturation %s" % (",".join(sat) if sat else "none"),
        "Bitstream %s" % ((identity.get("bitfile_sha256") or "n/a")[:12]),
    ]
    return "\n".join(lines)


def _rows(mapping, prefix=""):
    """Flatten a status object into (field, value) rows."""
    rows = []
    for key, value in mapping.items():
        name = prefix + str(key)
        if isinstance(value, dict):
            rows.extend(_rows(value, name + "."))
        elif isinstance(value, (list, tuple)):
            rows.append((name, ",".join(str(v) for v in value) or "-"))
        elif isinstance(value, float) and value.is_integer():
            rows.append((name, str(int(value))))
        else:
            rows.append((name, "-" if value is None else str(value)))
    return rows


# Which status keys each left-hand tab shows.
STATE_TABS = (
    ("RX", ("state", "state_RX", "capture_mode", "adc_sample_rate_mhz", "channels", "f_c_hz",
            "f_if_hz", "f_s", "pps_count", "decimator")),
    ("TX", ("state_TX", "tx_enabled", "tx_channels", "tx_center_freq", "tx_offset_freq",
            "tx_offset_freq_by_channel", "tx_amplitude_bins", "tx_amplitude_configured",
            "tx_dac_rate_mhz", "tx_band")),
    ("Network", ("network",)),
    ("PPS sync", ("pps_sync",)),
)

# Settings forms on the RX, TX and Network command tabs:
# (configuration name, label, hint, choices or None). The RX channels are a
# row of checkboxes, built separately; a setting with choices is a dropdown.
SETTING_FORMS = {
    "RX": (
        ("capture_mode", "Mode", None, ("filtered", "direct")),
        ("adc_if_mhz", "IF / NCO", "MHz (RF frequency)", None),
    ),
    "TX": (
        ("tx_center_freq_mhz", "Center", "MHz (DAC NCO)", None),
        ("tx_offset_freq_mhz", "Offset", "MHz, magnitude <= 32", None),
        ("tx_amplitude_bins", "Amplitude", "DAC bins 0..8191", None),
        ("tx_dac_rate_mhz", "DAC rate", None, tuple("%g" % r for r in TX_DAC_RATE_CHOICES_MHZ)),
    ),
    "Network": (
        ("src_ip", "Interface IP", "a.b.c.d (RX inactive)", None),
        ("dst_ip", "Destination", "a.b.c.d (RX inactive)", None),
    ),
}

# Channel checkbox rows: tab -> (configuration name, channels, checkbox id prefix).
CHANNEL_ROWS = {
    "RX": ("rx_channels", ALL_CHANNELS, "rxch_"),
    "TX": ("tx_channel", ("A", "B"), "txch_"),
}

# Buttons on the Run and Session tabs: id -> (label, description, variant).
RX_RUN_BUTTONS = {
    "cmd_reset": ("Reset", "Stop capture on all channels (state_RX inactive)", "default"),
    "cmd_capture_now": ("Capture now", "Start immediately; sample index from zero", "primary"),
    "cmd_capture_next_pps": ("Next PPS", "Start on the next PPS edge (legacy stream gate)", "primary"),
    "cmd_capture_synced_pps": ("Next PPS, synced", "Start both ADC tiles on the same PPS edge", "primary"),
    "cmd_clear_saturation": ("Clear saturation", "Clear the sticky decimator/interpolator flags", "default"),
}
TX_RUN_BUTTONS = {
    "cmd_tx_start": ("Start TX", "Transmit on the TX tab's channels and settings", "error"),
    "cmd_tx_stop": ("Stop TX", "Send zeros and disable the DAC outputs", "primary"),
}
SESSION_BUTTONS = {
    "cmd_refresh": ("Refresh", "Read status from the hardware now", "default"),
    "cmd_ipython": ("IPython", "Close the TUI, keep the overlay and lock in IPython", "warning"),
    "cmd_shutdown": ("Shut down", "Reset RX, disable TX, release the lock and exit", "error"),
}

TUI_CSS = """
#status_bar { height: 1; background: $panel; padding: 0 1; }
#main { height: 1fr; }
#left { width: 1fr; height: 100%; }
#summary { height: auto; border: round $warning; padding: 0 1; }
#state_tabs { height: 1fr; }
#state_tabs > ContentSwitcher { height: 1fr; }
#state_tabs > ContentSwitcher > TabPane { height: 1fr; padding: 0 1; overflow-y: auto; }
#events { border: none; }
#commands { width: 1fr; height: 100%; border: round $primary; padding: 0 1; }
#cmd_tabs { height: 1fr; }
#cmd_tabs > ContentSwitcher { height: 1fr; }
#cmd_tabs > ContentSwitcher > TabPane { height: 1fr; overflow-y: auto; padding: 0 1; }
.btnrow { height: 1; margin: 0 0 1 0; }
.btn { min-width: 20; margin: 0 1 0 0; }
.btndesc { width: 1fr; color: $text-muted; }
.field { height: 1; margin: 0 0 1 0; }
.flabel { width: 13; color: $text-muted; }
.finput { width: 1fr; height: 1; border: none; padding: 0 1; background: $primary-background-lighten-1; }
.finput:focus { background: $primary-background-lighten-3; }
.fselect { width: 1fr; }
.chan { width: auto; margin: 0 2 0 0; }
.chan > .toggle--button { color: $panel; background: $panel; }
.chan.-on > .toggle--button { color: $text; background: $success; }
.chanpad { width: 1fr; }
.runhead { color: $accent; text-style: bold; margin: 0 0 1 0; }
.derived { height: auto; margin: 0 0 1 0; }
.setbtn { min-width: 7; margin: 0 0 0 1; }
.result { height: auto; margin-top: 1; }
#cmd_status { height: 1; }
"""


def _build_app(controller):
    """Build the Textual app class; Textual is imported only when the TUI runs."""
    from rich.markup import escape
    from rich.table import Table
    from textual.app import App
    from textual.containers import Horizontal, Vertical
    from textual.widgets import (Button, Checkbox, Footer, Input, RichLog, Select, Static,
                                 TabbedContent, TabPane)

    def field_table(rows, header=True):
        table = Table(expand=False, show_edge=False, box=None, padding=(0, 3, 0, 0), show_header=header)
        table.add_column("Field", style="cyan", no_wrap=True)
        table.add_column("Value")
        for name, value in rows:
            table.add_row(name, value)
        return table

    class LogToTui(logging.Handler):
        def __init__(self, app):
            super().__init__(logging.INFO)
            self.app = app

        def emit(self, record):
            try:
                self.app.call_from_thread(self.app.log_event, "%s %s" % (record.levelname, record.getMessage()))
            except Exception:
                pass

    class ControlApp(App):
        TITLE = "RFSoC direct control"
        CSS = TUI_CSS
        BINDINGS = [("ctrl+r", "refresh", "Refresh"), ("ctrl+q", "shutdown", "Shut down")]

        def __init__(self):
            super().__init__()
            self.controller = controller
            self.state = {}
            self.identity = {}
            self.busy = False
            self.armed = {}           # confirm button id -> time of the first press
            self.shown = {}           # control id -> board value it last showed

        # ---- layout ----
        def compose(self):
            yield Static("starting", id="status_bar", markup=False)
            with Horizontal(id="main"):
                with Vertical(id="left"):
                    summary = Static("", id="summary", markup=False)
                    summary.border_title = "State"
                    yield summary
                    with TabbedContent(id="state_tabs"):
                        for name, _keys in STATE_TABS:
                            with TabPane(name, id="st_%s" % name.lower().replace(" ", "_")):
                                yield Static("", id="tbl_%s" % name.lower().replace(" ", "_"))
                        with TabPane("Bitstream", id="st_bitstream"):
                            yield Static("", id="tbl_bitstream")
                        with TabPane("Events", id="st_events"):
                            yield RichLog(id="events", wrap=True, markup=False)
                commands = Vertical(id="commands")
                commands.border_title = "Commands"
                with commands:
                    with TabbedContent(id="cmd_tabs"):
                        with TabPane("Run", id="ct_run"):
                            yield Static("RX capture", classes="runhead")
                            yield from self.button_rows(RX_RUN_BUTTONS)
                            yield Static("TX", classes="runhead")
                            yield from self.button_rows(TX_RUN_BUTTONS)
                        for group, forms in SETTING_FORMS.items():
                            with TabPane(group, id="ct_%s" % group.lower()):
                                if group in CHANNEL_ROWS:
                                    name, channels, prefix = CHANNEL_ROWS[group]
                                    with Horizontal(classes="field"):
                                        yield Static("Channels", classes="flabel")
                                        for channel in channels:
                                            yield Checkbox(channel, id=prefix + channel, compact=True,
                                                           classes="chan")
                                        yield Static("", classes="chanpad")
                                        yield Button("Set", id="do_%s" % name, compact=True, classes="setbtn")
                                for name, label, hint, choices in forms:
                                    with Horizontal(classes="field"):
                                        yield Static(label, classes="flabel")
                                        if choices:
                                            yield Select([(c, c) for c in choices], allow_blank=False,
                                                         id="set_%s" % name, compact=True, classes="fselect")
                                        else:
                                            yield Input(placeholder=hint, id="set_%s" % name, classes="finput")
                                        yield Button("Set", id="do_%s" % name, compact=True, classes="setbtn")
                                if group == "RX":
                                    # The header metadata follows the IF and mode settings.
                                    yield Static("", id="rx_derived", classes="derived")
                        with TabPane("PLL", id="ct_pll"):
                            with Horizontal(classes="field"):
                                yield Static("Converter", classes="flabel")
                                yield Select([("ADC", "adc"), ("DAC", "dac")], value="adc", allow_blank=False,
                                             id="pll_type", compact=True, classes="fselect")
                            with Horizontal(classes="field"):
                                yield Static("Tile", classes="flabel")
                                yield Select([(str(t), t) for t in range(4)], value=0, allow_blank=False,
                                             id="pll_tile", compact=True, classes="fselect")
                            with Horizontal(classes="btnrow"):
                                yield Button("Query", id="cmd_pll", compact=True, classes="btn", variant="primary")
                            yield Static("", id="pll_result", classes="result")
                        with TabPane("Registers", id="ct_registers"):
                            with Horizontal(classes="field"):
                                yield Static("IP", classes="flabel")
                                yield Select([], prompt="IP block", id="reg_ip", compact=True, classes="fselect")
                            with Horizontal(classes="field"):
                                yield Static("Register", classes="flabel")
                                yield Select([], prompt="by name, or offset below", id="reg_name",
                                             compact=True, classes="fselect")
                            with Horizontal(classes="field"):
                                yield Static("Offset", classes="flabel")
                                yield Input(placeholder="byte offset, e.g. 0x28 (if no register)",
                                            id="reg_offset", classes="finput")
                            with Horizontal(classes="field"):
                                yield Static("Value", classes="flabel")
                                yield Input(placeholder="32-bit value for Write, e.g. 0x1", id="reg_value",
                                            classes="finput")
                            yield Checkbox("Allow raw offset writes", id="reg_raw", compact=True)
                            with Horizontal(classes="btnrow"):
                                yield Button("Read", id="cmd_reg_read", compact=True, classes="btn", variant="primary")
                                yield Button("Write", id="cmd_reg_write", compact=True, classes="btn", variant="error")
                            yield Static("", id="reg_result", classes="result")
                        with TabPane("Session", id="ct_session"):
                            yield from self.button_rows(SESSION_BUTTONS)
                    yield Static("[dim]ready[/]", id="cmd_status")
            yield Footer()

        @staticmethod
        def button_rows(buttons):
            for button_id, (label, desc, variant) in buttons.items():
                with Horizontal(classes="btnrow"):
                    yield Button(label, id=button_id, compact=True, classes="btn", variant=variant)
                    yield Static(desc, classes="btndesc")

        # ---- lifecycle ----
        def on_mount(self):
            self.log_handler = LogToTui(self)
            root = logging.getLogger()
            self.saved_handlers = list(root.handlers)
            for handler in self.saved_handlers:
                root.removeHandler(handler)   # stderr output would corrupt the screen
            root.addHandler(self.log_handler)
            self.log_event("TUI started; hardware is initialized and capture is reset")
            self.run_worker(self.load_static, thread=True)
            self.set_interval(POLL_INTERVAL_S, self.poll)
            self.poll()

        def on_unmount(self):
            root = logging.getLogger()
            root.removeHandler(self.log_handler)
            for handler in self.saved_handlers:
                root.addHandler(handler)

        def load_static(self):
            identity = self.controller.artifact_identity()
            ips = [ip["name"] for ip in self.controller.list_ips()]
            self.call_from_thread(self.show_static, identity, ips)

        def show_static(self, identity, ips):
            self.identity = identity
            self.query_one("#tbl_bitstream", Static).update(field_table(_rows(identity)))
            self.query_one("#reg_ip", Select).set_options([(ip, ip) for ip in ips])

        # ---- telemetry ----
        def poll(self):
            if not self.busy:
                self.run_worker(self.read_status, thread=True, group="poll", exclusive=True)

        def read_status(self):
            try:
                state = self.controller.status(refresh=True)
            except Exception as exc:
                self.call_from_thread(self.log_event, "status read failed: %s" % exc)
                return
            self.call_from_thread(self.show_state, state)

        def show_state(self, state):
            self.state = state
            net = state.get("network") or {}
            self.query_one("#status_bar", Static).update(
                "%s | RX %s | TX %s | PPS %s | 10G %s | %s"
                % (state.get("state"), state.get("state_RX"), state.get("state_TX"), state.get("pps_count"),
                   "resolved" if net.get("resolved") else "unresolved" if net else "n/a",
                   time.strftime("%H:%M:%S")))
            self.query_one("#summary", Static).update(_summary_text(state, self.identity))
            for name, keys in STATE_TABS:
                rows = _rows({k: state.get(k) for k in keys if k in state})
                self.query_one("#tbl_%s" % name.lower().replace(" ", "_"), Static).update(field_table(rows))
            current = _configuration_from_state(state)
            if not current:
                return
            # Each control shows the board's value, unless the user has changed it
            # since it was last shown; Set or a matching board value resyncs it.
            for forms in SETTING_FORMS.values():
                for name, _label, _hint, choices in forms:
                    value = _display(current.get(name))
                    widget = self.query_one("#set_%s" % name, Select if choices else Input)
                    if choices and value not in choices:
                        continue
                    self.show_value(name, widget, value)
            for group, (_name, channels, prefix) in CHANNEL_ROWS.items():
                active = set(state.get("channels" if group == "RX" else "tx_channels") or ())
                for channel in channels:
                    self.show_value(prefix + channel, self.query_one("#" + prefix + channel, Checkbox),
                                    channel in active)
            self.query_one("#rx_derived", Static).update(field_table([
                ("Freq meta", "%s  (packet headers; set by IF / NCO)" % _mhz(state.get("f_c_hz"))),
                ("Rate meta", "%s  (packet headers; set by Mode)" % _mhz(state.get("f_s"))),
            ], header=False))

        def show_value(self, key, widget, value):
            """Put the board's value in a control the user is not editing."""
            if widget.has_focus or widget.value != self.shown.get(key, widget.value):
                if widget.value != value:
                    return
            widget.value = value
            self.shown[key] = value

        # ---- commands ----
        def on_button_pressed(self, event):
            button_id = event.button.id or ""
            if button_id in ("cmd_reg_write", "cmd_shutdown") and not self.confirmed(button_id):
                return
            if button_id == "cmd_shutdown":
                self.exit(TuiExit.SHUTDOWN)
            elif button_id == "cmd_ipython":
                self.exit(TuiExit.IPYTHON)
            elif button_id == "cmd_refresh":
                self.poll()
            elif button_id.startswith("do_"):
                self.set_config(button_id[3:])
            else:
                action = self.command_for(button_id)
                if action:
                    self.run_command(*action)

        def confirmed(self, button_id):
            """A risky button acts on a second press within CONFIRM_WINDOW_S."""
            now = time.monotonic()
            if now - self.armed.get(button_id, 0) <= CONFIRM_WINDOW_S:
                self.armed.pop(button_id, None)
                return True
            self.armed[button_id] = now
            self.show_status("Press again within %g s to confirm" % CONFIRM_WINDOW_S, warn=True)
            return False

        def command_for(self, button_id):
            c = self.controller
            simple = {
                "cmd_reset": ("reset", c.reset),
                "cmd_capture_now": ("capture now", c.capture_now),
                "cmd_capture_next_pps": ("capture on next PPS", c.capture_next_pps),
                "cmd_capture_synced_pps": ("capture on next PPS (synchronized)", c.capture_synced_pps),
                "cmd_clear_saturation": ("clear saturation", c.clear_decimator_saturation),
                "cmd_tx_start": ("start TX", c.start_tx),
                "cmd_tx_stop": ("stop TX", c.stop_tx),
            }
            if button_id in simple:
                return simple[button_id]
            if button_id == "cmd_pll":
                converter = self.query_one("#pll_type", Select).value
                tile = self.query_one("#pll_tile", Select).value
                return ("PLL %s tile %s" % (converter, tile),
                        lambda: c.pll_config(converter, int(tile)), "#pll_result")
            if button_id in ("cmd_reg_read", "cmd_reg_write"):
                return self.register_command(button_id == "cmd_reg_write")
            return None

        def register_command(self, write):
            ip = self.query_one("#reg_ip", Select).value
            if ip is Select.NULL:
                self.show_status("Choose an IP block", error=True)
                return None
            name = self.query_one("#reg_name", Select).value
            register = None if name is Select.NULL else name
            offset_text = self.query_one("#reg_offset", Input).value.strip()
            offset = int(offset_text, 0) if offset_text and register is None else None
            if register is None and offset is None:
                self.show_status("Choose a register or enter an offset", error=True)
                return None
            target = "%s.%s" % (ip, register if register else "0x%X" % offset)
            if not write:
                return ("read %s" % target,
                        lambda: self.controller.read_register(ip, register=register, offset=offset), "#reg_result")
            value = self.query_one("#reg_value", Input).value.strip()
            if not value:
                self.show_status("Enter a value to write", error=True)
                return None
            raw = self.query_one("#reg_raw", Checkbox).value
            return ("write %s = %s" % (target, value),
                    lambda: self.controller.write_register(ip, value, register=register, offset=offset, raw=raw),
                    "#reg_result")

        def set_config(self, name):
            rows = {row[0]: row for row in CHANNEL_ROWS.values()}
            if name in rows:
                _name, channels, prefix = rows[name]
                text = ",".join(c for c in channels if self.query_one("#" + prefix + c, Checkbox).value)
                for c in channels:
                    self.shown.pop(prefix + c, None)
                if not text and name == "tx_channel":
                    text = "None"          # no TX channel: TX off
                elif not text:
                    self.show_status("Check at least one RX channel", error=True)
                    return
            else:
                widget = self.query_one("#set_%s" % name)
                text = str(widget.value).strip()
                self.shown.pop(name, None)
            if not text:
                self.show_status("Enter a value for %s" % name, error=True)
                return
            try:
                value = validate_configuration_value(name, text)
            except Exception as exc:
                self.show_status("%s: %s" % (name, exc), error=True)
                return
            if name == "rx_channels":
                value = ",".join(value)
            setter = getattr(self.controller, CONFIG_SETTERS[name])
            self.run_command("set %s = %s" % (name, text), lambda: setter(value))

        def run_command(self, label, call, result_id=None):
            if self.busy:
                self.show_status("Busy: wait for the previous command", warn=True)
                return
            self.busy = True
            self.show_status("%s ..." % label)
            self.run_worker(lambda: self.execute(label, call, result_id), thread=True, group="cmd")

        def execute(self, label, call, result_id):
            try:
                result = call()
            except Exception as exc:
                self.call_from_thread(self.finish, label, None, exc, result_id)
                return
            self.call_from_thread(self.finish, label, result, None, result_id)

        def finish(self, label, result, error, result_id):
            self.busy = False
            if error is not None:
                self.show_status("FAILED %s: %s" % (label, error), error=True)
                self.log_event("FAILED %s: %s" % (label, error))
            else:
                self.show_status("OK %s" % label)
                self.log_event("OK %s" % label)
                if result_id and isinstance(result, dict):
                    self.query_one(result_id, Static).update(field_table(_rows(result)))
            self.poll()

        def on_select_changed(self, event):
            if event.select.id == "reg_ip" and event.value is not Select.NULL:
                try:
                    regs = self.controller.list_registers(event.value)
                except Exception as exc:
                    self.show_status("registers of %s: %s" % (event.value, exc), error=True)
                    return
                self.query_one("#reg_name", Select).set_options(
                    [("%s (0x%X)" % (r["name"], r["offset"] or 0), r["name"]) for r in regs])

        # ---- helpers ----
        def show_status(self, text, error=False, warn=False):
            widget = self.query_one("#cmd_status", Static)
            style = "bold red" if error else "yellow" if warn else "green" if text.startswith("OK") else "dim"
            widget.update("[%s]%s[/]" % (style, escape(text)))

        def log_event(self, text):
            self.query_one("#events", RichLog).write("%s  %s" % (time.strftime("%H:%M:%S"), text))

        def action_refresh(self):
            self.poll()

        def action_shutdown(self):
            if self.confirmed("cmd_shutdown"):
                self.exit(TuiExit.SHUTDOWN)

    return ControlApp


def _display(value):
    """A setting's value as the text a control shows (whole floats without .0)."""
    if value is None:
        return ""
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return str(value)


def _configuration_from_state(state):
    """The current value of each setting, read from a status snapshot."""

    class _Snapshot:
        def status(self, refresh=False):
            return state

    try:
        config = _configuration(_Snapshot())
    except (KeyError, TypeError):
        return {}
    config["rx_channels"] = ",".join(config.get("rx_channels") or ALL_CHANNELS)
    return config


def run_tui(controller):
    try:
        app_class = _build_app(controller)
    except ImportError as exc:
        raise RuntimeError(
            "The rfsoc_control TUI needs the textual package: "
            "pip install textual (it is a dependency of mep_rfsoc_sdr)"
        ) from exc
    result = app_class().run()
    return result if isinstance(result, TuiExit) else TuiExit.SHUTDOWN

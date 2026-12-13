"""Shared RFSoC capture, TX, overlay, and register control.

This module deliberately has no MQTT, TUI, or agent-protocol dependencies.
Board-only imports are delayed until an overlay is actually constructed so
parsing and protocol helpers can be tested on a development host.
"""

import fcntl
import hashlib
import importlib.resources
import logging
import os
import time
from dataclasses import dataclass, field
from enum import Enum
from threading import RLock

if __package__ in (None, ""):
    import pps_sync_ctrl as pps
    import net_interface as net
else:
    from . import pps_sync_ctrl as pps
    from . import net_interface as net


# ---------------------------------------------------------------------------
# PPS timing calibration values
#
# Measured on an RFSoC 4x2 with the PPS split to the PPS input (J7) and to
# ADC D, so the PPS edge can be found in the sample stream; method and
# results in docs/testing/pps_performance.md. Measure them again after any
# change to the PPS input, the RFDC configuration, the decimators or the
# stream path.
#
# PPS connector to the PPS detector's first sampling edge: the LMV7235
# comparator (75-150 ns), the route to the detector, and half a 3.906 ns
# detector step for where the edge falls before the first sampling edge.
# A datasheet estimate: its error is part of ADC_TO_STREAM_SAMPLES below.
PPS_INPUT_DELAY_NS = 101.95
# Samples from the ADC input to the stream, by capture mode: the converter,
# the RFDC's decimation filters and interface, and in filtered mode the
# fabric decimator. Synced start labels subtract it, so that index
# n * f_s is the sample taken at the PPS edge at the connector. The latency
# is fixed while the tiles stay locked but moves by up to 0.8 samples at
# each tile start-up (boot, mode change, retune); the values are the means
# over 20 start-ups in each mode (2026-12-21).
ADC_TO_STREAM_SAMPLES = {
    "filtered": 61.1,
    "direct": 62.7,
}
# ---------------------------------------------------------------------------


SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
BITFILE_NAME = "sdr_bitstream.bit"
LOCK_FILE = os.path.join(os.sep, "var", "lock", "rfsoc.lock")

ADC_SAMPLE_FREQUENCY_MHZ = 1024
DAC_SAMPLE_FREQUENCY_MHZ = 4096
ADC_DECIMATION = 16
ADC_IF_MHZ = 1090
OVERLAY_SETTLE_TIME_S = 5.0
PPS_SYNC_ARM_TIMEOUT_S = 0.1
# Time allowed for a PPS edge after a PPS phase adjust (one second plus margin)
PPS_PHASE_SETTLE_S = 2.5

ALL_CHANNELS = ("A", "B", "C", "D")

# Capture modes of the 4.096 GSPS bitstream (decim4_iq decimators and the
# axi_gpio_decim control GPIO). Both give 64 MSPS I/Q, 2 samples per 32 MHz
# clock, so the stream path and its header are the same in either mode.
#   filtered: ADC 4096 MSPS, RFDC 16x to 256 MSPS (8 words per clock), then
#             the fabric FIR2 + FIR1a 4x (same filters and output rate as
#             the RFDC's own 1024 MSPS chain), 17-beat start flush
#   direct:   ADC 1024 MSPS, RFDC 16x, 2 words per clock, decimators
#             bypassed: today's data path, for captures that must start at
#             the PPS edge with the shortest latency
# Bitstreams without the decimators run direct mode only, as before.
@dataclass(frozen=True)
class CaptureMode:
    name: str
    adc_fs_mhz: float
    rfdc_read_words: int
    fab_clk_div_code: int    # RFDC FabClkOutDiv code: /2^(code-1) after a fixed /8
    total_decimation: int
    decim_mode_bit: int


CAPTURE_MODES = {
    "filtered": CaptureMode("filtered", 4096.0, 8, 5, 64, 1),
    "direct": CaptureMode("direct", 1024.0, 2, 3, 16, 0),
}
CAPTURE_MODE_CHOICES = tuple(CAPTURE_MODES)
DEFAULT_CAPTURE_MODE = "filtered"
DECIM_GPIO_NAME = "axi_gpio_decim"
DECIM_GPIO_OUT = 0x0      # channel 1: bit 0 mode (1 = filtered), bit 1 saturation clear
DECIM_GPIO_STATUS = 0x8   # channel 2: bits 0-3 mode in use A-D, bits 4-7 sticky saturation A-D,
                          # bits 8-9 sticky saturation of the TX interpolators on DAC A, B
DECIM_MODE_SETTLE_S = 0.05
ADC_TILES = (0, 2)
ADC_BLOCKS = (0, 1)

# Start latency in ADC fabric clocks (32 MHz, 2 samples each), by capture
# mode and start type, added to the start label so sample_idx counts samples
# from the PPS edge.
# Synced: from the tile clock edge that takes the PPS edge (pps_sync_ctrl) to
# the first delivered sample: the release, the RFDC and stream path, plus the
# 17-beat flush and the 9-clock decimator pipeline in filtered mode, measured
# as the stream header's first-sample clock minus its PPS clock, plus 2 (the
# PPS strobe is stamped 2 clocks after the tile edge that takes it). The time
# from the PPS edge at the connector to that tile clock edge is added per
# tile from the measured PPS phase, and the calibrated ADC-to-stream latency
# subtracted (synced_start_offset_samples).
# Legacy next-PPS gate: from the PPS edge, the same in both modes because the
# gate is in the stream, after the decimator.
SAMPLES_PER_ADC_CLOCK = 2
START_LATENCY_CLOCKS = {
    ("direct", "synced"): 9,
    ("filtered", "synced"): 9 + 17 + 9,
    ("direct", "legacy"): 22,
    ("filtered", "legacy"): 22,
}
ADC_FABRIC_CLOCK_NS = 31.25
# PPS phases within two fast cycles of the 7-to-0 wrap; a synced start moves
# such a tile's phase to PPS_PHASE_TARGET first
PPS_PHASE_NEAR_WRAP = (0, 1, 6, 7)
PPS_PHASE_TARGET = 4
# ADC tile of each stream
CHANNEL_TILE = {"A": 2, "B": 2, "C": 0, "D": 0}

TX_CHANNEL_CHOICES = ("A", "B", "A,B", "None")
TX_WAVEFORM_SINE_COS = 1
TX_BASEBAND_NYQUIST_MHZ = 32.0
# TX DAC sample rates. The DACs
# run at 4096 MSPS (491.52 MHz x 25 / 3, the ADCs' VCO): the 64 MSPS function
# generator feeds the interp4_iq fabric 4x interpolator and the RFDC's 16x,
# 64x in all (TX_INTERPOLATION). 3932.16 MSPS (491.52 x 24 / 3) is for
# loopback tests: each tile has its own PLL, so only the DACs move; the
# generator's 64 MSPS-design clock then runs at 61.44 MSPS, its images
# (f +- k * 61.44 MHz) no longer land on the receive aliases (f +- k * 64 MHz),
# and the DAC image (Fs - f) lands 163.84 MHz from the tone instead of on it.
TX_INTERPOLATION = 64
TX_DAC_RATE_CHOICES_MHZ = (float(DAC_SAMPLE_FREQUENCY_MHZ), 3932.16)
# Usable output bands of the DAC's full-Nyquist datapath (PG269 Table 60):
# 0-0.45 Fs, and 0.55-0.95 Fs with mix-mode (second Nyquist zone).
# The DAC output mode itself is chosen per carrier in SDROverlay._dac_nyquist_setting.
TX_BANDS_FS = ((0.0, 0.45), (0.55, 0.95))
TX_MAX_AMPLITUDE_BINS = 8191
TX_DEFAULT_PHASE = 0
TX_DEFAULT_OFFSET = 0
TX_DEFAULT_OFFSET_FREQ_MHZ = 0.0
TX_FREQUENCY_REG_BITS = 32
TX_CHANNEL_CONFIG = {
    "A": {
        "dac_tile": 2,
        "dac_block": 0,
        "function_generators": ("function_gen_to_dac_A",),
    },
    "B": {
        "dac_tile": 0,
        "dac_block": 0,
        "function_generators": ("function_gen_to_dac_B",),
    },
}


class Ctrl(Enum):
    # adc_to_udp_stream REG_CTRL = {enable_next_pps, user_reset}.
    CAPTURE = 0           # stream enabled
    RESET = 1             # stream held in reset
    CAPTURE_NEXT_PPS = 3  # held in reset until the next PPS clears both bits


class CommandError(ValueError):
    """A requested capture-control operation was malformed or unsupported."""


class InstanceLockError(RuntimeError):
    """The RFSoC process lock could not be acquired."""


@dataclass
class CaptureData:
    state: str = "starting"
    state_RX: str = "inactive"
    state_TX: str = "inactive"
    f_c_hz: float = 0.0
    f_if_hz: float = 0.0
    f_s: float = 0.0
    pps_count: int = 0
    pps_publish_interval_s: float = 0.0
    pps_sync: object = None  # PPS sync controller status dict, or None
    network: object = None   # 10G interface address status dict, or None
    network_error: object = None  # why the last capture start was refused
    resolve_timeout_s: float = 3.0
    channels: tuple = field(default_factory=tuple)
    capture_mode: str = "direct"
    decimator: object = None  # decimator mode/saturation readback, or None

    # The service still stores these values here for wire compatibility. The
    # shared control implementation never publishes MQTT messages itself.
    mqtt_client: object = None
    ol: object = None
    accept_commands: bool = False
    hardware_lock: RLock = field(default_factory=RLock, repr=False)

    bitfile_path: object = None
    clock_source: object = None

    tx_enabled: bool = False
    tx_channels: tuple = field(default_factory=tuple)
    tx_center_freq: object = None
    tx_offset_freq: float = TX_DEFAULT_OFFSET_FREQ_MHZ
    tx_offset_freq_by_channel: dict = field(
        default_factory=lambda: {
            channel: TX_DEFAULT_OFFSET_FREQ_MHZ for channel in TX_CHANNEL_CONFIG
        }
    )
    tx_amplitude_bins: int = 0
    tx_amplitude_configured: bool = False
    tx_dac_rate_mhz: float = float(DAC_SAMPLE_FREQUENCY_MHZ)


def status_number(value):
    # These fields were historically numeric. Keep them numeric even before
    # hardware init so older status consumers can safely call float(...).
    return 0.0 if value is None else value


def update_state(data):
    if data.state in ("starting", "error", "offline"):
        return
    data.state = "active" if (
        data.state_RX == "active" or data.state_TX == "active"
    ) else "ready"


def status_payload(data):
    return {
        "state": data.state,
        "state_RX": data.state_RX,
        "state_TX": data.state_TX,
        "f_c_hz": status_number(data.f_c_hz),
        "f_if_hz": status_number(data.f_if_hz),
        "f_s": status_number(data.f_s),
        "pps_count": data.pps_count,
        "pps_sync": data.pps_sync,
        "network": data.network,
        "channels": data.channels,
        "capture_mode": data.capture_mode,
        "adc_sample_rate_mhz": adc_sample_frequency_mhz(data),
        "decimator": data.decimator,
        "tx_enabled": data.tx_enabled,
        "tx_channels": data.tx_channels,
        "tx_center_freq": data.tx_center_freq,
        "tx_offset_freq": data.tx_offset_freq,
        "tx_offset_freq_by_channel": data.tx_offset_freq_by_channel,
        "tx_amplitude_bins": data.tx_amplitude_bins,
        "tx_amplitude_configured": data.tx_amplitude_configured,
        "tx_dac_rate_mhz": data.tx_dac_rate_mhz,
        "tx_band": tx_band(data.tx_center_freq, data.tx_dac_rate_mhz),
    }


def tx_band(center_mhz, rate_mhz):
    """Nyquist zone of the TX carrier and whether it is in a usable DAC band."""
    if center_mhz is None:
        return None
    f = abs(float(center_mhz))
    zone = int(f // (rate_mhz / 2.0)) + 1
    in_band = any(lo * rate_mhz <= f <= hi * rate_mhz for lo, hi in TX_BANDS_FS)
    return {"nyquist_zone": zone, "in_band": in_band}


def get_bitfile_path(explicit_path=None):
    if explicit_path:
        path = os.path.abspath(os.path.expanduser(str(explicit_path)))
        if not os.path.exists(path):
            raise FileNotFoundError(f"Explicit bitfile does not exist: {path}")
        return path

    try:
        bitfile_path = (
            importlib.resources.files("mep_rfsoc_sdr") / "bitstream" / BITFILE_NAME
        )
        if bitfile_path.exists():
            return str(bitfile_path)
    except Exception:
        logging.exception("Could not find bitfile in installed package")

    local_bitfile_path = os.path.join(SCRIPT_DIR, "..", "bitstream", BITFILE_NAME)
    if os.path.exists(local_bitfile_path):
        logging.info("Using local bitfile: %s", local_bitfile_path)
        return local_bitfile_path

    raise FileNotFoundError(
        f"Could not find bitfile {BITFILE_NAME} in package or local directory"
    )


def adc_sample_rate_hz():
    """Output sample rate: 64 MSPS in both capture modes."""
    return int(ADC_SAMPLE_FREQUENCY_MHZ * 1_000_000 / ADC_DECIMATION)


def has_decimator(data):
    return data.ol is not None and getattr(data.ol, DECIM_GPIO_NAME, None) is not None


def adc_sample_frequency_mhz(data):
    """ADC sample rate for the current capture mode (1024 MHz without decimators)."""
    if data.ol is not None and has_decimator(data):
        return CAPTURE_MODES[data.capture_mode].adc_fs_mhz
    return float(ADC_SAMPLE_FREQUENCY_MHZ)


def parse_capture_mode(value):
    mode = str(value).strip().lower()
    if mode not in CAPTURE_MODES:
        raise CommandError(
            f"capture mode must be one of {', '.join(CAPTURE_MODE_CHOICES)}"
        )
    return mode


def start_label_offset_samples(data, start):
    """Samples from the PPS edge to the first delivered sample (start label)."""
    return SAMPLES_PER_ADC_CLOCK * START_LATENCY_CLOCKS[(data.capture_mode, start)]


def tx_amplitude_bins_to_q15(amplitude_bins):
    return int(round(amplitude_bins * 0x7FFF / TX_MAX_AMPLITUDE_BINS))


def encode_signed_frequency_hz(frequency_hz):
    min_hz = -(1 << (TX_FREQUENCY_REG_BITS - 1))
    max_hz = (1 << (TX_FREQUENCY_REG_BITS - 1)) - 1
    if not min_hz <= frequency_hz <= max_hz:
        raise ValueError(
            f"TX offset frequency must fit signed {TX_FREQUENCY_REG_BITS}-bit Hz "
            f"register ({min_hz}..{max_hz} Hz)"
        )
    return frequency_hz & ((1 << TX_FREQUENCY_REG_BITS) - 1)


def parse_capture_channels(value):
    if isinstance(value, str):
        channels = tuple(ch for ch in value.split(",") if ch)
    else:
        channels = tuple(value)
    if not channels:
        raise CommandError("at least one RX channel is required")
    invalid = sorted(set(channels) - set(ALL_CHANNELS))
    if invalid:
        raise CommandError(f"invalid RX channel(s): {', '.join(invalid)}")
    return channels


def parse_tx_channels(value):
    if value is None or value == "None":
        return ()
    channels = tuple(ch for ch in value.split(",") if ch)
    invalid = sorted(set(channels) - set(TX_CHANNEL_CONFIG))
    if invalid:
        raise CommandError(f"invalid TX channel(s): {', '.join(invalid)}")
    return channels


def parse_tx_offset_mhz(value):
    offset = TX_DEFAULT_OFFSET_FREQ_MHZ if value is None else float(value)
    if abs(offset) >= TX_BASEBAND_NYQUIST_MHZ:
        raise ValueError(
            f"TX offset magnitude must be less than "
            f"{TX_BASEBAND_NYQUIST_MHZ:.1f} MHz"
        )
    return offset


def parse_tx_amplitude_bins(value):
    amplitude = int(value)
    if not 0 <= amplitude <= TX_MAX_AMPLITUDE_BINS:
        raise ValueError(f"TX amplitude must be in DAC bins 0..{TX_MAX_AMPLITUDE_BINS}")
    return amplitude


def set_tx_dac_nco(overlay, f_c_mhz, f_s_mhz, tile, block):
    overlay.set_dac_nco(f_c_mhz, f_s_mhz, tile, block)
    logging.info(
        "TX DAC NCO set: tile=%d block=%d f_c=%.6f MHz f_s=%.6f MHz",
        tile,
        block,
        f_c_mhz,
        f_s_mhz,
    )


def get_tx_function_generator(channel, data, required):
    generator_names = TX_CHANNEL_CONFIG[channel]["function_generators"]
    for gen_name in generator_names:
        gen = getattr(data.ol, gen_name, None)
        if gen is not None:
            return gen_name, gen
    if not required:
        logging.info(
            "TX function generator IP for channel %s not present; nothing to disable",
            channel,
        )
        return None, None
    raise RuntimeError(
        f"Overlay does not expose a TX function generator for channel {channel} "
        f"({', '.join(generator_names)})"
    )


def set_tx_function_generator_amplitude(channel, tx_amplitude_q15, data):
    gen_name, gen = get_tx_function_generator(channel, data, required=False)
    if gen is None:
        return
    gen.register_map.AMPLITUDE = tx_amplitude_q15
    logging.info(
        "TX channel %s function generator %s amplitude set to Q15 0x%04X",
        channel,
        gen_name,
        tx_amplitude_q15,
    )


def configure_tx_function_generator(channel, tx_offset_mhz, tx_amplitude_q15, data):
    gen_name, gen = get_tx_function_generator(
        channel, data, required=tx_offset_mhz is not None
    )
    if gen is None:
        return
    regs = gen.register_map
    if tx_offset_mhz is None:
        regs.AMPLITUDE = 0
        regs.WAVEFORM_TYPE = 0
        regs.FREQUENCY = 0
        regs.PHASE = TX_DEFAULT_PHASE
        regs.OFFSET = TX_DEFAULT_OFFSET
        regs.ENABLE = 0
        logging.info("TX channel %s function generator %s disabled", channel, gen_name)
        return

    regs.ENABLE = 0
    tx_offset_mhz = float(tx_offset_mhz)
    rate = data.tx_dac_rate_mhz
    if rate == DAC_SAMPLE_FREQUENCY_MHZ:
        tx_offset_hz = int(round(tx_offset_mhz * 1e6))
    else:
        # The generator computes its phase step for a 64 MSPS clock
        # (lut_waveform_gen CLOCK_FREQUENCY); at rate/64 the tone scales by
        # rate/4096, so program the offset scaled by the inverse.
        limit = rate / TX_INTERPOLATION / 2
        if abs(tx_offset_mhz) >= limit:
            raise ValueError(
                f"TX offset magnitude must be less than {limit:.2f} MHz "
                f"at a {rate:g} MSPS DAC rate"
            )
        tx_offset_hz = int(round(tx_offset_mhz * 1e6 * DAC_SAMPLE_FREQUENCY_MHZ / rate))
    tx_offset_reg = encode_signed_frequency_hz(tx_offset_hz)
    regs.WAVEFORM_TYPE = TX_WAVEFORM_SINE_COS
    regs.FREQUENCY = tx_offset_reg
    regs.AMPLITUDE = tx_amplitude_q15
    regs.PHASE = TX_DEFAULT_PHASE
    regs.OFFSET = TX_DEFAULT_OFFSET
    regs.ENABLE = 1
    logging.info(
        "TX channel %s function generator %s enabled at signed offset %.6f MHz "
        "(programmed %d Hz as 0x%08X, amplitude Q15 0x%04X)",
        channel,
        gen_name,
        tx_offset_mhz,
        tx_offset_hz,
        tx_offset_reg,
        tx_amplitude_q15,
    )


def disable_all_tx(data):
    for channel in TX_CHANNEL_CONFIG:
        configure_tx_function_generator(channel, None, None, data)
    data.tx_enabled = False
    data.state_TX = "inactive"
    update_state(data)


def apply_tx_center_freq(channel, data):
    if data.tx_center_freq is None:
        return
    cfg = TX_CHANNEL_CONFIG[channel]
    set_tx_dac_nco(
        data.ol,
        data.tx_center_freq,
        data.tx_dac_rate_mhz,
        cfg["dac_tile"],
        cfg["dac_block"],
    )


def parse_tx_dac_rate(value):
    rate = float(value)
    for choice in TX_DAC_RATE_CHOICES_MHZ:
        if abs(rate - choice) < 1e-6:
            return choice
    raise CommandError(
        "TX DAC rate must be one of "
        + ", ".join(f"{c:g}" for c in TX_DAC_RATE_CHOICES_MHZ) + " MSPS"
    )


def set_tx_dac_rate(value, data):
    """Change the TX DAC tiles' sample rate (TX stopped). Test use only."""
    rate = parse_tx_dac_rate(value)
    if data.tx_enabled:
        raise CommandError("the TX DAC rate can only be changed with TX stopped; send tx_stop first")
    if rate == data.tx_dac_rate_mhz:
        return
    tiles = sorted({cfg["dac_tile"] for cfg in TX_CHANNEL_CONFIG.values()})
    previous = data.tx_dac_rate_mhz
    try:
        for tile in tiles:
            data.ol.set_dac_rate(tile, rate)
        verify_pll_locks(data, tiles=tiles, converter_type="dac")
    except Exception:
        logging.exception("TX DAC rate change to %g MSPS failed; restoring %g", rate, previous)
        for tile in tiles:
            try:
                data.ol.set_dac_rate(tile, previous)
            except Exception:
                logging.exception("TX DAC rate restore failed on tile %d", tile)
        raise
    data.tx_dac_rate_mhz = rate
    logging.info("TX DAC rate set to %g MSPS on tiles %s", rate, tiles)


def require_tx_ready_to_start(data):
    if not data.tx_channels:
        raise CommandError("tx_start requires at least one TX channel")
    if not data.tx_amplitude_configured:
        raise CommandError(
            f"tx_start requires tx_amplitude in DAC bins 0..{TX_MAX_AMPLITUDE_BINS}"
        )


def start_tx(data):
    require_tx_ready_to_start(data)
    tx_amp_q15 = tx_amplitude_bins_to_q15(data.tx_amplitude_bins)
    try:
        for channel in TX_CHANNEL_CONFIG:
            if channel not in data.tx_channels:
                configure_tx_function_generator(channel, None, None, data)
        for channel in data.tx_channels:
            apply_tx_center_freq(channel, data)
            configure_tx_function_generator(
                channel,
                data.tx_offset_freq_by_channel[channel],
                tx_amp_q15,
                data,
            )
    except Exception:
        data.tx_enabled = False
        data.state_TX = "inactive"
        try:
            disable_all_tx(data)
        except Exception:
            logging.exception("Failed to disable TX after tx_start failure")
        raise
    data.tx_enabled = True
    data.state_TX = "active"
    update_state(data)
    logging.info("TX started on channels: %s", data.tx_channels)


def stop_tx(data):
    disable_all_tx(data)
    logging.info("TX stopped")


def configure_initial_tx(args, data):
    disable_all_tx(data)
    tx_requested = any(
        value is not None
        for value in (
            args.tx_channel,
            args.tx_center_freq,
            args.tx_offset_freq,
            args.tx_amplitude,
        )
    ) or args.tx_start
    if not tx_requested:
        return
    if args.tx_amplitude is None:
        raise ValueError(
            "--tx-amplitude is required when TX configuration is provided. "
            f"Use DAC bins 0..{TX_MAX_AMPLITUDE_BINS}."
        )
    data.tx_channels = parse_tx_channels(args.tx_channel)
    data.tx_center_freq = args.tx_center_freq
    data.tx_offset_freq = parse_tx_offset_mhz(args.tx_offset_freq)
    data.tx_amplitude_bins = parse_tx_amplitude_bins(args.tx_amplitude)
    data.tx_amplitude_configured = True
    for channel in data.tx_channels:
        data.tx_offset_freq_by_channel[channel] = data.tx_offset_freq
    logging.info(
        "TX configured but stopped: channels=%s center=%s MHz offset=%.6f MHz "
        "amplitude=%d DAC bins",
        data.tx_channels,
        data.tx_center_freq,
        data.tx_offset_freq,
        data.tx_amplitude_bins,
    )


def stream_for(channel, data):
    return getattr(data.ol, f"adc_to_udp_stream_{channel}")


def write_sample_rate_metadata(sample_rate_hz, data, channels=ALL_CHANNELS):
    sample_rate_hz = int(round(sample_rate_hz))
    sample_rate_raw = sample_rate_hz * ADC_DECIMATION
    logging.info("Setting sample rate metadata to: %d", sample_rate_raw)
    for channel in channels:
        stream_for(channel, data).register_map.SAMPLE_RATE_NUMERATOR_LSB = sample_rate_raw
    data.f_s = sample_rate_hz


def write_frequency_metadata(f_c_hz, data, channels=ALL_CHANNELS):
    f_c_hz = float(f_c_hz)
    f_c_khz = int(round(f_c_hz / 1e3))
    logging.info("Setting frequency metadata to: %d kHz", f_c_khz)
    for channel in channels:
        stream_for(channel, data).register_map.FREQUENCY_IDX = f_c_khz
    data.f_c_hz = f_c_hz


def update_adc_nco(freq_mhz, data):
    freq_mhz = round(float(freq_mhz), 3)
    if freq_mhz < 0:
        raise ValueError("RX center frequency must be non-negative")
    freq_hz = freq_mhz * 1e6

    # Pass the physical RF center frequency. SDROverlay selects the RFDC NCO
    # sign from Nyquist-zone parity so the complex I/Q spectrum keeps the same
    # frequency orientation on both sides of a Nyquist-zone boundary. The
    # zone depends on the ADC rate, so it follows the capture mode.
    f_s_mhz = adc_sample_frequency_mhz(data)
    for tile, block in ((0, 0), (0, 1), (2, 0), (2, 1)):
        data.ol.set_adc_nco(freq_mhz, f_s_mhz, tile, block)

    # Stream metadata is written to every RX stream so later channel changes do
    # not expose stale frequency or sample-rate metadata.
    write_sample_rate_metadata(adc_sample_rate_hz(), data)
    write_frequency_metadata(freq_hz, data)

    # Set this last so status never claims a retune that failed partway through.
    data.f_if_hz = freq_hz
    logging.info("ADC mixer and metadata updated to %.3f MHz", freq_mhz)


def _decim_gpio(data):
    return getattr(data.ol, DECIM_GPIO_NAME)


def read_decimator_status(data):
    """Mode in use and sticky saturation per channel, from axi_gpio_decim."""
    if not has_decimator(data):
        data.decimator = None
        return None
    value = int(_decim_gpio(data).read(DECIM_GPIO_STATUS))
    status = {
        "mode_filtered": {ch: bool(value >> i & 1) for i, ch in enumerate(ALL_CHANNELS)},
        "saturated": {ch: bool(value >> (4 + i) & 1) for i, ch in enumerate(ALL_CHANNELS)},
        "tx_saturated": {ch: bool(value >> (8 + i) & 1) for i, ch in enumerate(("A", "B"))},
    }
    data.decimator = status
    return status


def clear_decimator_saturation(data):
    """Pulse the saturation clear (GPIO channel 1 bit 1), keeping the mode."""
    if not has_decimator(data):
        raise CommandError("this bitstream has no decimators")
    gpio = _decim_gpio(data)
    mode_bit = CAPTURE_MODES[data.capture_mode].decim_mode_bit
    gpio.write(DECIM_GPIO_OUT, mode_bit | 0x2)
    time.sleep(0.001)
    gpio.write(DECIM_GPIO_OUT, mode_bit)
    time.sleep(0.001)
    return read_decimator_status(data)


def apply_capture_mode(mode, freq_mhz, data):
    """Switch the ADC tiles and the decimators to a capture mode (RX idle).

    Sequence: streams held in reset; per ADC tile FIFO off,
    DynamicPLLConfig, read words and fabric clock divider; the decimator
    mode bit; then the mixers retuned for the new rate (which restarts the
    FIFOs), the FIFO flags cleared, and lock, divider, words, FIFO flags and
    the decimators' mode read back.
    """
    mode = parse_capture_mode(mode)
    if not has_decimator(data):
        if mode != "direct":
            raise CommandError("this bitstream has no decimators: direct mode only")
        data.capture_mode = "direct"
        update_adc_nco(freq_mhz, data)
        return
    cfg = CAPTURE_MODES[mode]
    set_channel_ctrl(Ctrl.RESET, data)
    previous = data.capture_mode
    data.capture_mode = mode
    try:
        for tile in ADC_TILES:
            data.ol.configure_adc_rate(
                tile, cfg.adc_fs_mhz, cfg.rfdc_read_words, cfg.fab_clk_div_code, ADC_BLOCKS
            )
        _decim_gpio(data).write(DECIM_GPIO_OUT, cfg.decim_mode_bit)
        update_adc_nco(freq_mhz, data)
        for tile in ADC_TILES:
            data.ol.clear_adc_fifo_flags(tile, ADC_BLOCKS)
        verify_pll_locks(data, tiles=ADC_TILES)
        problems = []
        for tile in ADC_TILES:
            rb = data.ol.adc_rate_readback(tile, ADC_BLOCKS)
            if rb["fab_clk_div_code"] != cfg.fab_clk_div_code:
                problems.append(f"tile {tile} FabClkOutDiv {rb['fab_clk_div_code']}")
            for block, words in rb["read_words"].items():
                if words != cfg.rfdc_read_words:
                    problems.append(f"tile {tile} block {block} FabRdVldWords {words}")
        deadline = time.monotonic() + DECIM_MODE_SETTLE_S
        while True:
            status = read_decimator_status(data)
            wrong = [ch for ch, on in status["mode_filtered"].items() if on != bool(cfg.decim_mode_bit)]
            if not wrong or time.monotonic() >= deadline:
                break
            time.sleep(0.002)
        if wrong:
            problems.append(f"decimator mode not {mode} on {','.join(wrong)}")
        for tile in ADC_TILES:
            flags = data.ol.read_adc_fifo_flags(tile, ADC_BLOCKS)
            for block, value in flags.items():
                if value:
                    problems.append(f"tile {tile} block {block} FIFO flags 0x{value:x}")
        if problems:
            raise RuntimeError(f"capture mode {mode} read-back: " + "; ".join(problems))
    except Exception:
        logging.exception("Capture mode change %s -> %s failed", previous, mode)
        hold_capture_in_reset(data)
        data.state = "error"
        raise
    logging.info("Capture mode %s: ADC %.0f MSPS, %d words, divider code %d",
                 mode, cfg.adc_fs_mhz, cfg.rfdc_read_words, cfg.fab_clk_div_code)


def set_capture_mode(value, data):
    mode = parse_capture_mode(value)
    _require_rx_idle(data, "a capture mode change")
    apply_capture_mode(mode, data.f_if_hz / 1e6, data)
    if data.state == "error":
        data.state = "ready"
    update_state(data)


def set_channel_ctrl(ctrl, data):
    for channel in data.channels:
        stream_for(channel, data).register_map.CTRL = ctrl.value
    data.state_RX = "active" if ctrl in (Ctrl.CAPTURE, Ctrl.CAPTURE_NEXT_PPS) else "inactive"
    update_state(data)


def hold_capture_in_reset(data):
    try:
        set_channel_ctrl(Ctrl.RESET, data)
    except Exception:
        logging.exception("Failed to reset capture after retune failure")

    # set_channel_ctrl() writes state_RX=inactive, so the service error state
    # must be set last.
    data.state = "error"


def pps_sync_for(data):
    """PPS sync controller driver, or None if the bitstream has none."""
    return pps.PpsSyncCtrl.from_overlay(data.ol)


def net_for(data):
    """Interface address driver, or None if the bitstream has no handler."""
    return net.NetInterface.from_overlay(data.ol)


def refresh_network(data):
    """Read the interface addresses, the resolver state and each stream's
    count of packets dropped while the destination was unresolved."""
    ni = net_for(data)
    if ni is None:
        data.network = None
        return None
    status = ni.status()
    dropped = {}
    for channel in ALL_CHANNELS:
        stream = stream_for(channel, data)
        if hasattr(stream, "read"):
            dropped[channel] = int(stream.read(net.REG_STREAM_DROPPED_NO_DST))
    status["dropped_no_dst"] = dropped
    status["last_error"] = data.network_error
    data.network = status
    return status


def require_destination(data):
    """Refuse a capture start until the destination's MAC is resolved.

    Without the handler (an older bitstream) there is nothing to wait for.
    """
    ni = net_for(data)
    if ni is None:
        return
    try:
        ni.wait_resolved(data.resolve_timeout_s)
    except net.DestinationUnresolved as exc:
        data.network_error = f"capture start refused: {exc}"
        refresh_network(data)
        raise
    data.network_error = None


def _require_rx_idle(data, what):
    if data.state_RX == "active":
        raise CommandError(f"{what} can only be changed while RX is inactive; send reset first")


def set_network_addresses(data, src_ip=None, dst_ip=None):
    """Set the interface and/or destination IPv4 address (RX must be idle)."""
    ni = net_for(data)
    if ni is None:
        raise CommandError(f"this bitstream has no {net.IP_NAME}")
    try:
        src = None if src_ip is None else net.parse_host_ip(src_ip, "source IP")
        dst = None if dst_ip is None else net.parse_host_ip(dst_ip, "destination IP")
        new_src = src if src is not None else ni.read(net.REG_IP_ADDR)
        new_dst = dst if dst is not None else ni.read(net.REG_DST_IP)
        if new_src == new_dst:
            raise ValueError(f"source and destination IP are both {net.ip_text(new_src)}")
        # Write in an order that never makes the two equal in between.
        if dst is not None and dst == ni.read(net.REG_IP_ADDR):
            ni.write(net.REG_IP_ADDR, new_src)
            ni.write(net.REG_DST_IP, new_dst)
        else:
            if dst is not None:
                ni.write(net.REG_DST_IP, new_dst)
            if src is not None:
                ni.write(net.REG_IP_ADDR, new_src)
    except ValueError as exc:
        raise CommandError(str(exc)) from exc
    logging.info("10G interface %s, destination %s", net.ip_text(new_src), net.ip_text(new_dst))
    refresh_network(data)


def set_src_ip(value, data):
    _require_rx_idle(data, "src_ip")
    set_network_addresses(data, src_ip=value)


def set_dst_ip(value, data):
    _require_rx_idle(data, "dst_ip")
    set_network_addresses(data, dst_ip=value)


def select_legacy_pps_mode(data):
    """Put the PPS sync controller in bypass so legacy capture runs alone.

    Bypass is the controller's boot default, so this writes nothing unless
    capture_synced_pps was used earlier. Without a controller it is a no-op.
    """
    ctrl = pps_sync_for(data)
    if ctrl is not None and not ctrl.bypass:
        ctrl.set_bypass(True)
        logging.info("PPS sync controller returned to bypass for legacy capture")


def _write_next_pps_sample_offset(data, start, offsets=None):
    """Wait for the first half of a second, then set SAMPLE_IDX_OFFSET for
    a capture that starts on the next PPS.

    The label counts samples from the PPS edge: the PPS second's sample
    count plus the start latency in samples, from ``offsets`` (per channel)
    or else the known latency for the capture mode and start type
    (``start``: "legacy" or "synced").
    """
    current_time = time.time()
    while (current_time - int(current_time)) > 0.5:
        time.sleep(0.1)
        current_time = time.time()
    time.sleep(0.1)
    current_time_s = int(current_time) + 1
    for channel in data.channels:
        offset = (offsets[channel] if offsets is not None
                  else start_label_offset_samples(data, start))
        samples_since_epoch = current_time_s * int(round(data.f_s)) + offset
        stream = stream_for(channel, data)
        stream.register_map.SAMPLE_IDX_OFFSET_LSB = samples_since_epoch & 0xFFFFFFFF
        stream.register_map.SAMPLE_IDX_OFFSET_MSB = samples_since_epoch >> 32


def capture_now(data):
    require_destination(data)
    select_legacy_pps_mode(data)
    set_channel_ctrl(Ctrl.RESET, data)
    for channel in data.channels:
        stream = stream_for(channel, data)
        stream.register_map.SAMPLE_IDX_OFFSET_LSB = 0
        stream.register_map.SAMPLE_IDX_OFFSET_MSB = 0
    set_channel_ctrl(Ctrl.CAPTURE, data)


def capture_next_pps(data):
    require_destination(data)
    select_legacy_pps_mode(data)
    set_channel_ctrl(Ctrl.RESET, data)
    data.pps_count = 0
    _write_next_pps_sample_offset(data, "legacy")
    set_channel_ctrl(Ctrl.CAPTURE_NEXT_PPS, data)


def center_pps_phase(ctrl, clock=time.monotonic, sleep=time.sleep):
    """Move each tile's PPS phase away from the 7-to-0 wrap; return the
    (tile 0, tile 2) PPS status to use for the start label.

    A tile whose last PPS phase is within two fast cycles of the wrap gets a
    new phase adjust that puts it at PPS_PHASE_TARGET; the change takes effect
    on the next PPS edge, which this waits for.
    """
    tile0, tile2 = ctrl.tile_pps()
    adjust = [tile0.phase_adjust, tile2.phase_adjust]
    changed = False
    for index, tile in enumerate((tile0, tile2)):
        if tile.edge_seen and tile.fast_locked and tile.phase in PPS_PHASE_NEAR_WRAP:
            adjust[index] = (tile.phase_adjust + PPS_PHASE_TARGET - tile.phase) % 8
            changed = True
    if not changed:
        return tile0, tile2
    counts = (tile0.edge_count, tile2.edge_count)
    ctrl.set_phase_adjust(*adjust)
    logging.info("PPS phase adjust set to tile 0: %d, tile 2: %d", *adjust)
    deadline = clock() + PPS_PHASE_SETTLE_S
    while True:
        tile0, tile2 = ctrl.tile_pps()
        if tile0.edge_count != counts[0] and tile2.edge_count != counts[1]:
            return tile0, tile2
        if clock() >= deadline:
            logging.warning("No PPS edge after the PPS phase adjust")
            return tile0, tile2
        sleep(0.05)


def synced_start_offset_samples(data, tile_pps):
    """Label of the first sample of a synced start on the tile described by
    tile_pps (a pps_sync_ctrl.TilePps), in samples from the PPS edge: the
    time from the PPS edge to the first sample reaching the stream, less the
    calibrated ADC-to-stream latency. Negative when the first sample was
    taken before the PPS edge (direct mode)."""
    fast_ns = ADC_FABRIC_CLOCK_NS / pps.FAST_PER_TILE_CLOCK
    to_tile_edge_ns = (PPS_INPUT_DELAY_NS
                       + tile_pps.fast_cycles_to_tile_edge() * fast_ns)
    clocks = (START_LATENCY_CLOCKS[(data.capture_mode, "synced")]
              + to_tile_edge_ns / ADC_FABRIC_CLOCK_NS)
    return int(round(SAMPLES_PER_ADC_CLOCK * clocks
                     - ADC_TO_STREAM_SAMPLES[data.capture_mode]))


def capture_synced_pps(data):
    """Start capture on the next PPS with both RFDC tiles released together.

    RFDC-only mode of the PPS sync controller: the controller holds the
    tile-0 and tile-2 RFDC stream resets until the next PPS and releases both
    on that edge, each on its own tile clock edge. The UDP streams are enabled
    with plain CTRL=CAPTURE (no legacy next-PPS gate), so they see no samples
    until the release. Each stream's start label includes its tile's measured
    PPS phase. The controller is left as configured afterwards; reset does
    not change it.
    """
    ctrl = pps_sync_for(data)
    if ctrl is None:
        raise CommandError(
            "capture_synced_pps requires the PPS sync controller "
            f"({pps.IP_NAME}), which this bitstream does not have"
        )
    ctrl.check_version()
    require_destination(data)
    set_channel_ctrl(Ctrl.RESET, data)
    data.pps_count = 0
    tile0, tile2 = center_pps_phase(ctrl)
    tiles = {0: tile0, 2: tile2}
    for number, tile in tiles.items():
        if not (tile.edge_seen and tile.fast_locked):
            logging.warning("Tile %d PPS detector has no edge or no lock "
                            "(%s); the start label may be off", number, tile)
        elif tile.phase in PPS_PHASE_NEAR_WRAP:
            logging.warning("Tile %d PPS phase %d is near the clock wrap; the "
                            "start may move by one ADC clock", number, tile.phase)
    _write_next_pps_sample_offset(data, "synced", offsets={
        channel: synced_start_offset_samples(data, tiles[CHANNEL_TILE[channel]])
        for channel in data.channels
    })
    ctrl.clear_errors()
    if ctrl.bypass:
        ctrl.set_bypass(False)
    ctrl.arm()
    status = ctrl.wait_for(lambda st: st.both_armed or st.error_summary,
                           PPS_SYNC_ARM_TIMEOUT_S)
    if status.error_summary or not status.both_armed:
        raise pps.PpsSyncError(
            f"PPS sync controller rejected the arm: {status.as_dict()}"
        )
    set_channel_ctrl(Ctrl.CAPTURE, data)
    data.pps_sync = status.as_dict()
    logging.info("PPS sync controller armed (generation %d); capture starts "
                 "on the next PPS", status.arm_generation)


def _resolve_pll_locked_value():
    try:
        import xrfdc

        for name in ("XRFDC_PLL_LOCKED", "PLL_LOCKED"):
            val = getattr(xrfdc, name, None)
            if val is not None:
                return val, f"xrfdc.{name}"
    except Exception:
        pass
    return 0x2, "hardcoded 0x2 (xrfdc constant not found)"


PLL_LOCKED, PLL_LOCKED_SOURCE = _resolve_pll_locked_value()


def verify_pll_locks(data, tiles=(0, 2), converter_type="adc", timeout_s=5.0):
    deadline = time.monotonic() + timeout_s
    logging.info(
        "Verifying %s PLL lock for tiles %s (locked value = %s, from %s)",
        converter_type.upper(),
        tuple(tiles),
        PLL_LOCKED,
        PLL_LOCKED_SOURCE,
    )
    while True:
        unlocked = []
        for tile in tiles:
            cfg = data.ol.get_pll_config(converter_type, tile)
            if cfg.get("pll_lock_status") != PLL_LOCKED:
                unlocked.append((tile, cfg))
        if not unlocked:
            for tile in tiles:
                logging.info("%s tile %d PLL locked", converter_type.upper(), tile)
            return
        if time.monotonic() >= deadline:
            tile, cfg = unlocked[0]
            raise RuntimeError(
                f"{converter_type.upper()} PLL lock check failed after {timeout_s}s "
                f"for tiles {tuple(t for t, _ in unlocked)}; "
                f"tile {tile} lock_status={cfg.get('pll_lock_status')!r} "
                f"(expected {PLL_LOCKED}), "
                f"ref_clk={cfg.get('ref_clk_freq_mhz')} MHz "
                f"sample_rate={cfg.get('sample_rate_mhz')} MHz"
            )
        time.sleep(0.25)


def check_stream_registers_readable(data, channels=ALL_CHANNELS):
    for channel in channels:
        value = int(stream_for(channel, data).register_map.PPS_COUNTER)
        logging.info("Register check: stream %s PPS_COUNTER readable (=%d)", channel, value)


def _default_overlay_factory(bitfile_path):
    if __package__ in (None, ""):
        from sdr_overlay import SDROverlay
    else:
        from .sdr_overlay import SDROverlay

    return SDROverlay(bitfile_name=bitfile_path, ignore_version=True)


def initialize_hardware(args, data, overlay_factory=None):
    logging.info("Initializing RFSoC 10G Overlay")
    bitfile_path = get_bitfile_path(getattr(args, "bitfile", None))
    logging.info("Opening overlay with bitfile: %s", bitfile_path)
    factory = overlay_factory or _default_overlay_factory
    data.ol = factory(bitfile_path)
    data.bitfile_path = bitfile_path
    logging.info("Waiting %.1fs for overlay/fabric settle", OVERLAY_SETTLE_TIME_S)
    time.sleep(OVERLAY_SETTLE_TIME_S)
    data.clock_source = "internal" if args.internal_clock else "external"
    data.resolve_timeout_s = getattr(args, "arp_timeout", data.resolve_timeout_s)
    src_ip = getattr(args, "src_ip", None)
    dst_ip = getattr(args, "dst_ip", None)
    if src_ip is not None or dst_ip is not None:
        set_network_addresses(data, src_ip=src_ip, dst_ip=dst_ip)
    data.ol.configure_clock(data.clock_source)
    configure_initial_tx(args, data)
    tx_dac_rate = getattr(args, "tx_dac_rate_mhz", None)
    if tx_dac_rate is not None and parse_tx_dac_rate(tx_dac_rate) != data.tx_dac_rate_mhz:
        set_tx_dac_rate(tx_dac_rate, data)
    if args.tx_start:
        require_tx_ready_to_start(data)
        for channel in data.tx_channels:
            apply_tx_center_freq(channel, data)
    data.channels = ALL_CHANNELS
    set_channel_ctrl(Ctrl.RESET, data)
    requested = getattr(args, "capture_mode", None)
    if has_decimator(data):
        mode = requested or DEFAULT_CAPTURE_MODE
    else:
        if requested not in (None, "direct"):
            raise ValueError("this bitstream has no decimators: --capture-mode direct only")
        mode = "direct"
    data.capture_mode = mode
    apply_capture_mode(mode, args.freq, data)
    verify_pll_locks(data)
    if args.tx_start:
        dac_tiles = sorted({TX_CHANNEL_CONFIG[ch]["dac_tile"] for ch in data.tx_channels})
        verify_pll_locks(data, tiles=dac_tiles, converter_type="dac")
    check_stream_registers_readable(data)
    if args.tx_start:
        start_tx(data)


def start_initial_capture(args, data):
    if args.reset:
        return
    try:
        _start_initial_capture(args, data)
    except net.DestinationUnresolved as exc:
        # Keep the service up with capture held in reset; a later start
        # command retries once the destination answers.
        logging.error("Initial capture not started: %s", exc)
        set_channel_ctrl(Ctrl.RESET, data)


def _start_initial_capture(args, data):
    if args.internal_clock:
        if getattr(args, "pps_sync", False):
            logging.warning("--pps-sync needs the external clock and PPS; "
                            "starting an immediate capture instead")
        capture_now(data)
    elif getattr(args, "pps_sync", False):
        capture_synced_pps(data)
    else:
        capture_next_pps(data)


def read_pps_counter(data):
    return max(
        int(stream_for("A", data).register_map.PPS_COUNTER),
        int(stream_for("B", data).register_map.PPS_COUNTER),
        int(stream_for("C", data).register_map.PPS_COUNTER),
        int(stream_for("D", data).register_map.PPS_COUNTER),
    )


def refresh_pps_sync(data):
    ctrl = pps_sync_for(data)
    data.pps_sync = None if ctrl is None else ctrl.status().as_dict()
    return data.pps_sync


def refresh_decimator(data):
    try:
        read_decimator_status(data)
    except Exception:
        logging.exception("Decimator status read failed")
        data.decimator = None


def refresh_pps_count(data):
    data.pps_count = read_pps_counter(data)
    refresh_pps_sync(data)
    refresh_network(data)
    refresh_decimator(data)
    return data.pps_count


def set_adc_if(value, data):
    try:
        update_adc_nco(value, data)
    except Exception:
        hold_capture_in_reset(data)
        raise
    if data.state == "error":
        data.state = "ready"
    update_state(data)


def set_rx_channels(value, data):
    data.channels = parse_capture_channels(value)
    logging.info("Set active RX channels to: %s", data.channels)
    set_channel_ctrl(Ctrl.RESET, data)


def set_tx_center_freq(value, data):
    data.tx_center_freq = float(value)
    if data.tx_enabled:
        for channel in data.tx_channels:
            apply_tx_center_freq(channel, data)
    logging.info("TX center frequency set to %.6f MHz", data.tx_center_freq)


def set_tx_offset_freq(value, data):
    tx_offset = parse_tx_offset_mhz(value)
    data.tx_offset_freq = tx_offset
    for channel in data.tx_channels:
        data.tx_offset_freq_by_channel[channel] = tx_offset
    if data.tx_enabled:
        tx_amp_q15 = tx_amplitude_bins_to_q15(data.tx_amplitude_bins)
        for channel in data.tx_channels:
            configure_tx_function_generator(
                channel,
                data.tx_offset_freq_by_channel[channel],
                tx_amp_q15,
                data,
            )
    logging.info("TX offset frequency set to %.6f MHz", tx_offset)


def set_tx_amplitude(value, data):
    data.tx_amplitude_bins = parse_tx_amplitude_bins(value)
    data.tx_amplitude_configured = True
    if data.tx_enabled:
        tx_amp_q15 = tx_amplitude_bins_to_q15(data.tx_amplitude_bins)
        for channel in data.tx_channels:
            configure_tx_function_generator(
                channel,
                data.tx_offset_freq_by_channel[channel],
                tx_amp_q15,
                data,
            )
    logging.info("TX amplitude set to %d DAC bins", data.tx_amplitude_bins)


def set_tx_channel(value, data):
    if value not in TX_CHANNEL_CHOICES:
        raise CommandError(f"tx_channel must be one of {TX_CHANNEL_CHOICES}, got {value}")
    new_channels = parse_tx_channels(value)
    if not new_channels:
        stop_tx(data)
        data.tx_channels = ()
        data.tx_amplitude_bins = 0
        data.tx_amplitude_configured = False
        return
    for channel in new_channels:
        data.tx_offset_freq_by_channel[channel] = data.tx_offset_freq
    data.tx_channels = new_channels
    if data.tx_enabled:
        start_tx(data)
    logging.info("TX channels set to: %s", data.tx_channels)


def safe_shutdown(data):
    with data.hardware_lock:
        if data.ol is not None:
            try:
                data.channels = ALL_CHANNELS
                set_channel_ctrl(Ctrl.RESET, data)
            except Exception:
                logging.exception("Cleanup channel reset failed")
            try:
                disable_all_tx(data)
            except Exception:
                logging.exception("Cleanup TX disable failed")
        data.state = "offline"


def acquire_instance_lock(lock_path=LOCK_FILE):
    try:
        lock_file = open(lock_path, "w")
    except PermissionError as exc:
        raise InstanceLockError(
            f"Permission denied. Try running as root to write to {lock_path}"
        ) from exc
    try:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        lock_file.write(str(os.getpid()))
        lock_file.flush()
    except BlockingIOError as exc:
        lock_file.close()
        raise InstanceLockError("Another instance of this script is already running!") from exc
    return lock_file


def release_instance_lock(lock_file, lock_path=LOCK_FILE):
    fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
    lock_file.close()
    try:
        os.remove(lock_path)
    except FileNotFoundError:
        pass


def _sha256(path):
    if not path or not os.path.isfile(path):
        return None
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        while True:
            block = source.read(1024 * 1024)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def _package_version():
    try:
        from importlib.metadata import version
    except ImportError:
        from importlib_metadata import version
    try:
        return version("mep_rfsoc_sdr")
    except Exception:
        return "unknown"


def _plain_metadata(value):
    if isinstance(value, dict):
        return {str(k): _plain_metadata(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_plain_metadata(item) for item in value]
    if isinstance(value, (str, int, float, bool)) or value is None:
        return value
    return str(value)


class CaptureController:
    """Serialized high-level API shared by MQTT, TUI, and agent adapters."""

    def __init__(self, data=None):
        self.data = data or CaptureData()

    @property
    def ol(self):
        return self.data.ol

    def initialize(self, args, overlay_factory=None, start_capture=False):
        with self.data.hardware_lock:
            self.data.f_if_hz = args.freq * 1e6
            try:
                initialize_hardware(args, self.data, overlay_factory=overlay_factory)
                self.data.channels = parse_capture_channels(args.channels)
                if start_capture:
                    start_initial_capture(args, self.data)
                else:
                    set_channel_ctrl(Ctrl.RESET, self.data)
                # The first "ready" status is published from this state, so
                # read the controller now (None without one, as before).
                refresh_pps_sync(self.data)
                refresh_network(self.data)
                refresh_decimator(self.data)
            except Exception:
                self.data.state = "error"
                raise
            self.data.state = "ready"
            update_state(self.data)

    def status(self, refresh=True):
        with self.data.hardware_lock:
            if refresh and self.data.ol is not None:
                refresh_pps_count(self.data)
            return status_payload(self.data)

    def reset(self):
        with self.data.hardware_lock:
            set_channel_ctrl(Ctrl.RESET, self.data)
            return self.status(refresh=True)

    def capture_now(self):
        with self.data.hardware_lock:
            capture_now(self.data)
            return self.status(refresh=True)

    def capture_next_pps(self):
        with self.data.hardware_lock:
            capture_next_pps(self.data)
            return self.status(refresh=True)

    def capture_synced_pps(self):
        with self.data.hardware_lock:
            capture_synced_pps(self.data)
            return self.status(refresh=True)

    def set_src_ip(self, value):
        with self.data.hardware_lock:
            set_src_ip(value, self.data)
            return self.status(refresh=True)

    def set_dst_ip(self, value):
        with self.data.hardware_lock:
            set_dst_ip(value, self.data)
            return self.status(refresh=True)

    def set_rx_channels(self, value):
        with self.data.hardware_lock:
            set_rx_channels(value, self.data)
            return self.status(refresh=True)

    def set_adc_if(self, value):
        with self.data.hardware_lock:
            set_adc_if(value, self.data)
            return self.status(refresh=True)

    def set_capture_mode(self, value):
        with self.data.hardware_lock:
            set_capture_mode(value, self.data)
            return self.status(refresh=True)

    def clear_decimator_saturation(self):
        with self.data.hardware_lock:
            clear_decimator_saturation(self.data)
            return self.status(refresh=True)

    def set_frequency_metadata(self, value):
        with self.data.hardware_lock:
            write_frequency_metadata(value, self.data)
            return self.status(refresh=False)

    def set_sample_rate_metadata(self, value):
        with self.data.hardware_lock:
            value = float(value)
            if value <= 0:
                raise CommandError("sample-rate metadata must be greater than zero")
            write_sample_rate_metadata(value, self.data)
            return self.status(refresh=False)

    def set_tx_channel(self, value):
        with self.data.hardware_lock:
            set_tx_channel(value, self.data)
            return self.status(refresh=False)

    def set_tx_center_freq(self, value):
        with self.data.hardware_lock:
            set_tx_center_freq(value, self.data)
            return self.status(refresh=False)

    def set_tx_offset_freq(self, value):
        with self.data.hardware_lock:
            set_tx_offset_freq(value, self.data)
            return self.status(refresh=False)

    def set_tx_dac_rate(self, value):
        with self.data.hardware_lock:
            set_tx_dac_rate(value, self.data)
            return self.status(refresh=False)

    def set_tx_amplitude(self, value):
        with self.data.hardware_lock:
            set_tx_amplitude(value, self.data)
            return self.status(refresh=False)

    def start_tx(self):
        with self.data.hardware_lock:
            start_tx(self.data)
            return self.status(refresh=False)

    def stop_tx(self):
        with self.data.hardware_lock:
            stop_tx(self.data)
            return self.status(refresh=False)

    def pll_config(self, converter_type, tile):
        with self.data.hardware_lock:
            return self.data.ol.get_pll_config(converter_type, int(tile))

    def artifact_identity(self):
        bitfile = self.data.bitfile_path
        hwh = os.path.splitext(bitfile)[0] + ".hwh" if bitfile else None
        return {
            "package_version": _package_version(),
            "bitfile_path": bitfile,
            "bitfile_sha256": _sha256(bitfile),
            "hwh_path": hwh if hwh and os.path.exists(hwh) else None,
            "hwh_sha256": _sha256(hwh),
            "clock_source": self.data.clock_source,
        }

    def list_ips(self):
        ip_dict = getattr(self.data.ol, "ip_dict", {}) or {}
        result = []
        for name in sorted(ip_dict):
            desc = ip_dict[name]
            result.append(
                {
                    "name": name,
                    "phys_addr": desc.get("phys_addr"),
                    "addr_range": desc.get("addr_range"),
                    "type": desc.get("type"),
                    "registers": self.list_registers(name),
                }
            )
        return result

    def list_registers(self, ip_name):
        desc = self._ip_description(ip_name)
        registers = desc.get("registers", {}) or {}
        result = []
        for name in sorted(registers):
            info = registers[name] or {}
            result.append(
                {
                    "name": name,
                    "offset": self._register_offset(info),
                    "size": info.get("size"),
                    "access": info.get("access"),
                    "description": info.get("description"),
                    "fields": _plain_metadata(info.get("fields", {})),
                }
            )
        return result

    def read_register(self, ip_name, register=None, offset=None):
        with self.data.hardware_lock:
            resolved_offset, info = self._resolve_register(ip_name, register, offset)
            value = int(self._ip_read(ip_name, resolved_offset)) & 0xFFFFFFFF
            return {
                "ip": ip_name,
                "register": register,
                "offset": resolved_offset,
                "absolute_address": self._absolute_address(ip_name, resolved_offset),
                "value": value,
                "value_hex": f"0x{value:08X}",
                "access": info.get("access") if info else None,
                "fields": _plain_metadata(info.get("fields", {})) if info else {},
            }

    def write_register(self, ip_name, value, register=None, offset=None, raw=False):
        with self.data.hardware_lock:
            resolved_offset, info = self._resolve_register(ip_name, register, offset)
            access = str(info.get("access", "")) if info else ""
            if info and access.lower() in ("read-only", "ro"):
                raise CommandError(f"register {ip_name}.{register} is read-only")
            if info is None and not raw:
                raise CommandError("raw offset writes require explicit raw permission")
            value = int(value, 0) if isinstance(value, str) else int(value)
            if not 0 <= value <= 0xFFFFFFFF:
                raise CommandError("register value must fit unsigned 32 bits")
            old_value = None
            if access.lower() not in ("write-only", "wo"):
                try:
                    old_value = int(self._ip_read(ip_name, resolved_offset)) & 0xFFFFFFFF
                except Exception:
                    pass
            self._ip_write(ip_name, resolved_offset, value)
            readback = None
            if access.lower() not in ("write-only", "wo"):
                try:
                    readback = int(self._ip_read(ip_name, resolved_offset)) & 0xFFFFFFFF
                except Exception:
                    pass
            return {
                "ip": ip_name,
                "register": register,
                "offset": resolved_offset,
                "absolute_address": self._absolute_address(ip_name, resolved_offset),
                "old_value": old_value,
                "requested_value": value,
                "readback": readback,
            }

    def safe_shutdown(self):
        safe_shutdown(self.data)

    def _ip_description(self, ip_name):
        ip_dict = getattr(self.data.ol, "ip_dict", {}) or {}
        if ip_name not in ip_dict:
            raise CommandError(f"unknown IP block: {ip_name}")
        return ip_dict[ip_name]

    @staticmethod
    def _register_offset(info):
        value = info.get("address_offset", info.get("offset"))
        if value is None:
            return None
        return int(value, 0) if isinstance(value, str) else int(value)

    def _resolve_register(self, ip_name, register, offset):
        desc = self._ip_description(ip_name)
        info = None
        if register is not None:
            registers = desc.get("registers", {}) or {}
            if register not in registers:
                raise CommandError(f"unknown register: {ip_name}.{register}")
            info = registers[register] or {}
            offset = self._register_offset(info)
        if offset is None:
            raise CommandError("register name or offset is required")
        offset = int(offset, 0) if isinstance(offset, str) else int(offset)
        addr_range_value = desc.get("addr_range", 0)
        addr_range = (
            int(addr_range_value, 0)
            if isinstance(addr_range_value, str)
            else int(addr_range_value)
        )
        if offset < 0 or offset + 4 > addr_range or offset % 4:
            raise CommandError(
                f"offset 0x{offset:X} is outside/aligned incorrectly for {ip_name}"
            )
        return offset, info

    def _ip_object(self, ip_name):
        current = self.data.ol
        for part in ip_name.replace("/", ".").split("."):
            current = getattr(current, part)
        return current

    def _ip_read(self, ip_name, offset):
        ip = self._ip_object(ip_name)
        if hasattr(ip, "read"):
            return ip.read(offset)
        return ip.mmio.read(offset)

    def _ip_write(self, ip_name, offset, value):
        ip = self._ip_object(ip_name)
        if hasattr(ip, "write"):
            ip.write(offset, value)
        else:
            ip.mmio.write(offset, value)

    def _absolute_address(self, ip_name, offset):
        base = self._ip_description(ip_name).get("phys_addr")
        if base is None:
            return None
        base = int(base, 0) if isinstance(base, str) else int(base)
        return base + int(offset)

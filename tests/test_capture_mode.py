"""Capture modes of the 4.096 GSPS bitstream (filtered / direct), no hardware."""

import types
import unittest
from unittest import mock

from mep_rfsoc_sdr import capture_control as cc


class FakeTime:
    now = 1_700_000_000.2

    @classmethod
    def time(cls):
        return cls.now

    @staticmethod
    def sleep(_seconds):
        pass

    clock = 0.0

    @classmethod
    def monotonic(cls):
        cls.clock += 0.01      # advances, so every timeout in the code expires
        return cls.clock


class FakeRegisterMap:
    pass


class FakeStream:
    def __init__(self):
        self.register_map = FakeRegisterMap()


class FakeGpio:
    """axi_gpio_decim: channel 1 written by software; channel 2 mirrors the
    decimators (mode in use, sticky saturation) and the TX interpolators
    (sticky saturation, bits 8-9)."""

    def __init__(self, log, follow_mode=True):
        self.log = log
        self.out = 1            # boots in filtered mode
        self.saturated = 0
        self.tx_saturated = 0
        self.follow_mode = follow_mode

    def write(self, offset, value):
        self.log.append(("gpio_write", offset, value))
        if offset == cc.DECIM_GPIO_OUT:
            self.out = value
            if value & 0x2:
                self.saturated = 0
                self.tx_saturated = 0

    def read(self, offset):
        if offset == cc.DECIM_GPIO_STATUS:
            mode = (self.out & 1) if self.follow_mode else 1
            return (0xF if mode else 0x0) | (self.saturated << 4) | (self.tx_saturated << 8)
        return self.out


class FakeModeOverlay:
    def __init__(self, decimator=True, follow_mode=True, ignore_div=False, fifo_flags=0):
        self.log = []
        self.rate = {0: None, 2: None}
        self.words = {0: 8, 2: 8}
        self.div = {0: 5, 2: 5}
        self.ignore_div = ignore_div
        self.fifo_flags = fifo_flags
        for channel in cc.ALL_CHANNELS:
            setattr(self, f"adc_to_udp_stream_{channel}", FakeStream())
        if decimator:
            self.axi_gpio_decim = FakeGpio(self.log, follow_mode)

    def configure_adc_rate(self, tile, f_s_mhz, read_words, clk_div_code, blocks=(0, 1)):
        self.log.append(("configure_adc_rate", tile, f_s_mhz, read_words, clk_div_code))
        self.rate[tile] = f_s_mhz
        self.words[tile] = read_words
        if not self.ignore_div:
            self.div[tile] = clk_div_code

    def set_adc_nco(self, rf_freq_mhz, f_s_mhz, tile, block):
        self.log.append(("set_adc_nco", rf_freq_mhz, f_s_mhz, tile, block))

    def clear_adc_fifo_flags(self, tile, blocks=(0, 1)):
        self.log.append(("clear_fifo_flags", tile))

    def read_adc_fifo_flags(self, tile, blocks=(0, 1)):
        return {block: self.fifo_flags for block in blocks}

    def adc_rate_readback(self, tile, blocks=(0, 1)):
        return {"fab_clk_div_code": self.div[tile],
                "read_words": {block: self.words[tile] for block in blocks}}

    def get_pll_config(self, converter_type, tile):
        return {"pll_lock_status": cc.PLL_LOCKED}


def make_data(**kwargs):
    ol = FakeModeOverlay(**kwargs)
    return cc.CaptureData(ol=ol, channels=cc.ALL_CHANNELS, state="ready",
                          f_if_hz=1090e6), ol


@mock.patch.object(cc, "time", FakeTime)
class CaptureModeTests(unittest.TestCase):
    def test_output_rate_is_64_msps_in_both_modes(self):
        for mode in cc.CAPTURE_MODES.values():
            self.assertEqual(mode.adc_fs_mhz * 1e6 / mode.total_decimation, 64e6)
        self.assertEqual(cc.adc_sample_rate_hz(), 64_000_000)

    def test_clk_adc_is_32_mhz_in_both_modes(self):
        # fixed /8 ahead of the divider, then /2^(code-1); 8 or 2 words/clock
        for mode in cc.CAPTURE_MODES.values():
            clk = mode.adc_fs_mhz / 8 / 2 ** (mode.fab_clk_div_code - 1)
            self.assertEqual(clk, 32.0)
            self.assertEqual(mode.adc_fs_mhz / 16 / mode.rfdc_read_words, 32.0)

    def test_filtered_mode_sequence(self):
        data, ol = make_data()
        cc.apply_capture_mode("filtered", 1090.0, data)
        names = [entry[0] for entry in ol.log]
        # both tiles reconfigured, then the mode bit, then the NCOs (which
        # restart the FIFOs), then the FIFO flags cleared
        self.assertEqual(names[:2], ["configure_adc_rate", "configure_adc_rate"])
        self.assertEqual(ol.log[2], ("gpio_write", cc.DECIM_GPIO_OUT, 1))
        self.assertEqual(names[3:7], ["set_adc_nco"] * 4)
        self.assertEqual(names[7:9], ["clear_fifo_flags"] * 2)
        self.assertEqual(ol.log[0], ("configure_adc_rate", 0, 4096.0, 8, 5))
        self.assertTrue(all(e[2] == 4096.0 for e in ol.log if e[0] == "set_adc_nco"))
        self.assertEqual(data.capture_mode, "filtered")
        self.assertEqual(cc.adc_sample_frequency_mhz(data), 4096.0)
        self.assertEqual(data.decimator["mode_filtered"], dict.fromkeys(cc.ALL_CHANNELS, True))
        status = cc.status_payload(data)
        self.assertEqual((status["capture_mode"], status["adc_sample_rate_mhz"]), ("filtered", 4096.0))
        self.assertEqual(status["f_s"], 64_000_000)

    def test_direct_mode_settings(self):
        data, ol = make_data()
        cc.apply_capture_mode("direct", 1090.0, data)
        self.assertEqual(ol.log[0], ("configure_adc_rate", 0, 1024.0, 2, 3))
        self.assertEqual(ol.log[1], ("configure_adc_rate", 2, 1024.0, 2, 3))
        self.assertIn(("gpio_write", cc.DECIM_GPIO_OUT, 0), ol.log)
        self.assertTrue(all(e[2] == 1024.0 for e in ol.log if e[0] == "set_adc_nco"))
        self.assertEqual(data.decimator["mode_filtered"], dict.fromkeys(cc.ALL_CHANNELS, False))

    def test_retune_uses_the_mode_rate(self):
        data, ol = make_data()
        cc.apply_capture_mode("filtered", 1090.0, data)
        ol.log.clear()
        cc.update_adc_nco(1700.0, data)
        self.assertTrue(all(e[1:3] == (1700.0, 4096.0) for e in ol.log))

    def test_mode_change_refused_while_rx_active(self):
        data, ol = make_data()
        cc.set_channel_ctrl(cc.Ctrl.CAPTURE, data)
        with self.assertRaises(cc.CommandError):
            cc.set_capture_mode("direct", data)
        self.assertEqual(ol.log, [])

    def test_unknown_mode_rejected(self):
        data, _ = make_data()
        with self.assertRaises(cc.CommandError):
            cc.set_capture_mode("bypass", data)

    def test_readback_mismatch_fails_and_holds_reset(self):
        data, _ = make_data(ignore_div=True)
        with self.assertRaises(RuntimeError) as ctx:
            cc.apply_capture_mode("direct", 1090.0, data)
        self.assertIn("FabClkOutDiv", str(ctx.exception))
        self.assertEqual((data.state, data.state_RX), ("error", "inactive"))

    def test_decimator_not_following_fails(self):
        data, _ = make_data(follow_mode=False)
        with self.assertRaises(RuntimeError) as ctx:
            cc.apply_capture_mode("direct", 1090.0, data)
        self.assertIn("decimator mode", str(ctx.exception))

    def test_fifo_flags_fail_the_change(self):
        data, _ = make_data(fifo_flags=0x1)
        with self.assertRaises(RuntimeError) as ctx:
            cc.apply_capture_mode("filtered", 1090.0, data)
        self.assertIn("FIFO flags", str(ctx.exception))

    def test_set_capture_mode_recovers_from_error(self):
        data, _ = make_data()
        data.state = "error"
        cc.set_capture_mode("direct", data)
        self.assertEqual(data.state, "ready")

    def test_bitstream_without_decimators_is_direct_only(self):
        data, ol = make_data(decimator=False)
        with self.assertRaises(cc.CommandError):
            cc.apply_capture_mode("filtered", 1090.0, data)
        cc.apply_capture_mode("direct", 1090.0, data)
        self.assertEqual(data.capture_mode, "direct")
        self.assertEqual([e[0] for e in ol.log], ["set_adc_nco"] * 4)
        self.assertTrue(all(e[2] == 1024.0 for e in ol.log))
        self.assertIsNone(cc.read_decimator_status(data))
        self.assertEqual(cc.status_payload(data)["adc_sample_rate_mhz"], 1024.0)

    def test_saturation_status_and_clear_keep_the_mode(self):
        data, ol = make_data()
        cc.apply_capture_mode("filtered", 1090.0, data)
        ol.axi_gpio_decim.saturated = 0b0101
        ol.axi_gpio_decim.tx_saturated = 0b10
        status = cc.read_decimator_status(data)
        self.assertEqual(status["saturated"], {"A": True, "B": False, "C": True, "D": False})
        self.assertEqual(status["tx_saturated"], {"A": False, "B": True})
        status = cc.clear_decimator_saturation(data)
        self.assertFalse(any(status["saturated"].values()))
        self.assertFalse(any(status["tx_saturated"].values()))
        self.assertEqual(ol.axi_gpio_decim.out, 1)

    def test_start_labels_count_from_the_pps_edge(self):
        data, _ = make_data()
        data.f_s = 64_000_000
        for mode, start, clocks in (("direct", "synced", 11), ("filtered", "synced", 37),
                                    ("direct", "legacy", 22), ("filtered", "legacy", 22)):
            data.capture_mode = mode
            cc._write_next_pps_sample_offset(data, start)
            reg = cc.stream_for("A", data).register_map
            value = reg.SAMPLE_IDX_OFFSET_MSB << 32 | reg.SAMPLE_IDX_OFFSET_LSB
            self.assertEqual(value, 1_700_000_001 * 64_000_000 + 2 * clocks, (mode, start))

    def test_initialize_picks_the_mode(self):
        cases = ((True, None, "filtered"), (True, "direct", "direct"),
                 (True, "filtered", "filtered"), (False, None, "direct"))
        for decimator, requested, expect in cases:
            ol = FakeModeOverlay(decimator=decimator)
            ol.configure_clock = lambda source: None
            for channel in cc.ALL_CHANNELS:
                getattr(ol, f"adc_to_udp_stream_{channel}").register_map.PPS_COUNTER = 0
            data = cc.CaptureData()
            args = types.SimpleNamespace(
                bitfile="x.bit", internal_clock=True, arp_timeout=3.0, src_ip=None,
                dst_ip=None, tx_channel=None, tx_center_freq=None, tx_offset_freq=None,
                tx_amplitude=None, tx_start=False, freq=1090.0, capture_mode=requested)
            with mock.patch.object(cc, "get_bitfile_path", return_value="x.bit"):
                cc.initialize_hardware(args, data, overlay_factory=lambda path: ol)
            self.assertEqual(data.capture_mode, expect, (decimator, requested))
            rates = {e[2] for e in ol.log if e[0] == "set_adc_nco"}
            self.assertEqual(rates, {cc.CAPTURE_MODES[expect].adc_fs_mhz})
        ol = FakeModeOverlay(decimator=False)
        ol.configure_clock = lambda source: None
        args.capture_mode = "filtered"
        with mock.patch.object(cc, "get_bitfile_path", return_value="x.bit"):
            with self.assertRaises(ValueError):
                cc.initialize_hardware(args, cc.CaptureData(), overlay_factory=lambda path: ol)

if __name__ == "__main__":
    unittest.main()

"""TX DAC rates: 4096 MSPS by default (64 MSPS generator, 64x interpolation), 3932.16 for loopback tests."""

import types
import unittest
from unittest import mock

from mep_rfsoc_sdr import capture_control as cc


class FakeRegisterMap:
    pass


class FakeGen:
    def __init__(self):
        self.register_map = FakeRegisterMap()


class FakeTxOverlay:
    def __init__(self):
        self.calls = []
        self.function_gen_to_dac_A = FakeGen()
        self.function_gen_to_dac_B = FakeGen()

    def set_dac_nco(self, f_c_mhz, f_s_mhz, tile, block):
        self.calls.append(("set_dac_nco", f_c_mhz, f_s_mhz, tile, block))

    def set_dac_rate(self, tile, f_s_mhz):
        self.calls.append(("set_dac_rate", tile, f_s_mhz))

    def get_pll_config(self, converter_type, tile):
        return {"pll_lock_status": cc.PLL_LOCKED}


def tx_data(rate=None):
    ol = FakeTxOverlay()
    data = cc.CaptureData(ol=ol, state="ready", tx_channels=("A", "B"),
                          tx_center_freq=300.0, tx_amplitude_bins=2000,
                          tx_amplitude_configured=True)
    data.tx_offset_freq_by_channel = {"A": 5.0, "B": -7.25}
    if rate is not None:
        cc.set_tx_dac_rate(rate, data)
        ol.calls.clear()
    return data, ol


class TxDacRateTests(unittest.TestCase):
    def test_default_is_4096_and_unscaled(self):
        data, ol = tx_data()
        self.assertEqual(data.tx_dac_rate_mhz, 4096.0)
        self.assertEqual(cc.status_payload(data)["tx_dac_rate_mhz"], 4096.0)
        cc.start_tx(data)
        # the NCO runs at the DAC rate
        self.assertEqual([c for c in ol.calls if c[0] == "set_dac_nco"],
                         [("set_dac_nco", 300.0, cc.DAC_SAMPLE_FREQUENCY_MHZ, 2, 0),
                          ("set_dac_nco", 300.0, cc.DAC_SAMPLE_FREQUENCY_MHZ, 0, 0)])
        self.assertFalse(any(c[0] == "set_dac_rate" for c in ol.calls))
        # the generator runs at its design rate, 64 MSPS: offset in Hz, unscaled
        self.assertEqual(ol.function_gen_to_dac_A.register_map.FREQUENCY, 5_000_000)
        self.assertEqual(ol.function_gen_to_dac_B.register_map.FREQUENCY,
                         cc.encode_signed_frequency_hz(-7_250_000))

    def test_setting_the_default_touches_nothing(self):
        data, ol = tx_data()
        cc.set_tx_dac_rate("4096", data)
        self.assertEqual(ol.calls, [])

    def test_selftest_rate_reprograms_both_tiles_and_scales_the_generator(self):
        data, ol = tx_data()
        cc.set_tx_dac_rate("3932.16", data)
        self.assertEqual(ol.calls, [("set_dac_rate", 0, 3932.16), ("set_dac_rate", 2, 3932.16)])
        ol.calls.clear()
        cc.start_tx(data)
        self.assertTrue(all(c[2] == 3932.16 for c in ol.calls if c[0] == "set_dac_nco"))
        # the generator runs at 3932.16 / 64 = 61.44 MSPS: program f * 4096 / 3932.16
        self.assertEqual(ol.function_gen_to_dac_A.register_map.FREQUENCY,
                         round(5e6 * 4096 / 3932.16))
        cc.stop_tx(data)
        cc.set_tx_dac_rate(4096, data)
        self.assertEqual(data.tx_dac_rate_mhz, 4096.0)

    def test_offset_limit_follows_the_rate(self):
        data, _ = tx_data(rate=3932.16)
        data.tx_offset_freq_by_channel = {"A": 30.0, "B": 0.0}
        cc.start_tx(data)                       # below 3932.16 / 128 = 30.72 MHz
        cc.stop_tx(data)
        data.tx_offset_freq_by_channel = {"A": 31.0, "B": 0.0}
        with self.assertRaises(ValueError):
            cc.start_tx(data)

    def test_refused_while_tx_runs_and_bad_rates_rejected(self):
        data, ol = tx_data()
        cc.start_tx(data)
        with self.assertRaises(cc.CommandError):
            cc.set_tx_dac_rate(3932.16, data)
        cc.stop_tx(data)
        for bad in (1000, 1024, 983.04, 8192):
            with self.assertRaises(cc.CommandError):
                cc.set_tx_dac_rate(bad, data)
        self.assertEqual(data.tx_dac_rate_mhz, 4096.0)

    def test_failed_change_restores_the_previous_rate(self):
        data, ol = tx_data()
        with mock.patch.object(cc, "verify_pll_locks", side_effect=RuntimeError("no lock")):
            with self.assertRaises(RuntimeError):
                cc.set_tx_dac_rate(3932.16, data)
        self.assertEqual(data.tx_dac_rate_mhz, 4096.0)
        self.assertEqual(ol.calls[-2:], [("set_dac_rate", 0, 4096.0), ("set_dac_rate", 2, 4096.0)])

    def test_cli_default_is_none(self):
        from mep_rfsoc_sdr.cli_options import build_service_parser
        self.assertIsNone(build_service_parser().parse_args(["-r"]).tx_dac_rate_mhz)
        args = build_service_parser().parse_args(["-r", "--tx-dac-rate-mhz", "3932.16"])
        self.assertEqual(args.tx_dac_rate_mhz, 3932.16)

    def test_band_report(self):
        self.assertIsNone(cc.tx_band(None, 4096.0))
        self.assertEqual(cc.tx_band(300.0, 4096.0), {"nyquist_zone": 1, "in_band": True})
        self.assertEqual(cc.tx_band(2000.0, 4096.0), {"nyquist_zone": 1, "in_band": False})   # 1843-2253 gap
        self.assertEqual(cc.tx_band(3000.0, 4096.0), {"nyquist_zone": 2, "in_band": True})
        self.assertEqual(cc.tx_band(5000.0, 4096.0), {"nyquist_zone": 3, "in_band": False})
        self.assertEqual(cc.tx_band(1800.0, 3932.16)["in_band"], False)                      # 0.45 x 3932.16 = 1769
        data, _ = tx_data()
        self.assertEqual(cc.status_payload(data)["tx_band"], {"nyquist_zone": 1, "in_band": True})


if __name__ == "__main__":
    unittest.main()

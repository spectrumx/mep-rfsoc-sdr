"""TX DAC rate option: the default (1024 MSPS) must leave TX exactly as before."""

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
    def test_default_is_1024_and_unchanged(self):
        data, ol = tx_data()
        self.assertEqual(data.tx_dac_rate_mhz, 1024.0)
        self.assertEqual(cc.status_payload(data)["tx_dac_rate_mhz"], 1024.0)
        cc.start_tx(data)
        # same NCO rate as before the option existed
        self.assertEqual([c for c in ol.calls if c[0] == "set_dac_nco"],
                         [("set_dac_nco", 300.0, cc.DAC_SAMPLE_FREQUENCY_MHZ, 2, 0),
                          ("set_dac_nco", 300.0, cc.DAC_SAMPLE_FREQUENCY_MHZ, 0, 0)])
        self.assertFalse(any(c[0] == "set_dac_rate" for c in ol.calls))
        # same generator registers as before: offset in Hz, unscaled
        self.assertEqual(ol.function_gen_to_dac_A.register_map.FREQUENCY, 5_000_000)
        self.assertEqual(ol.function_gen_to_dac_B.register_map.FREQUENCY,
                         cc.encode_signed_frequency_hz(-7_250_000))

    def test_setting_the_default_touches_nothing(self):
        data, ol = tx_data()
        cc.set_tx_dac_rate("1024", data)
        self.assertEqual(ol.calls, [])

    def test_983_reprograms_both_tiles_and_scales_the_generator(self):
        data, ol = tx_data()
        cc.set_tx_dac_rate("983.04", data)
        self.assertEqual(ol.calls, [("set_dac_rate", 0, 983.04), ("set_dac_rate", 2, 983.04)])
        ol.calls.clear()
        cc.start_tx(data)
        self.assertTrue(all(c[2] == 983.04 for c in ol.calls if c[0] == "set_dac_nco"))
        # the generator runs at 61.44 MSPS: program f * 1024 / 983.04
        self.assertEqual(ol.function_gen_to_dac_A.register_map.FREQUENCY,
                         round(5e6 * 1024 / 983.04))
        cc.stop_tx(data)
        cc.set_tx_dac_rate(1024, data)
        self.assertEqual(data.tx_dac_rate_mhz, 1024.0)

    def test_offset_limit_follows_the_rate(self):
        data, _ = tx_data(rate=983.04)
        data.tx_offset_freq_by_channel = {"A": 31.0, "B": 0.0}
        with self.assertRaises(ValueError):
            cc.start_tx(data)

    def test_refused_while_tx_runs_and_bad_rates_rejected(self):
        data, ol = tx_data()
        cc.start_tx(data)
        with self.assertRaises(cc.CommandError):
            cc.set_tx_dac_rate(983.04, data)
        cc.stop_tx(data)
        with self.assertRaises(cc.CommandError):
            cc.set_tx_dac_rate(1000, data)
        self.assertEqual(data.tx_dac_rate_mhz, 1024.0)

    def test_failed_change_restores_the_previous_rate(self):
        data, ol = tx_data()
        with mock.patch.object(cc, "verify_pll_locks", side_effect=RuntimeError("no lock")):
            with self.assertRaises(RuntimeError):
                cc.set_tx_dac_rate(983.04, data)
        self.assertEqual(data.tx_dac_rate_mhz, 1024.0)
        self.assertEqual(ol.calls[-2:], [("set_dac_rate", 0, 1024.0), ("set_dac_rate", 2, 1024.0)])

    def test_cli_default_is_none(self):
        from mep_rfsoc_sdr.cli_options import build_service_parser
        self.assertIsNone(build_service_parser().parse_args(["-r"]).tx_dac_rate_mhz)
        args = build_service_parser().parse_args(["-r", "--tx-dac-rate-mhz", "983.04"])
        self.assertEqual(args.tx_dac_rate_mhz, 983.04)


if __name__ == "__main__":
    unittest.main()

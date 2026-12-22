import unittest

from mep_rfsoc_sdr import capture_control as cc


class FakeIp:
    def __init__(self):
        self.values = {0: 0x12345678}

    def read(self, offset):
        return self.values[offset]

    def write(self, offset, value):
        self.values[offset] = value


class FakeOverlay:
    def __init__(self):
        self.demo = FakeIp()
        self.ip_dict = {
            "demo": {
                "phys_addr": "0xA0000000",
                "addr_range": "0x100",
                "registers": {
                    "VALUE": {
                        "address_offset": "0x0",
                        "access": "read-write",
                    },
                    "STATUS": {"address_offset": 4, "access": "read-only"},
                },
            }
        }


class CaptureControlTests(unittest.TestCase):
    def test_channel_and_frequency_parsing(self):
        self.assertEqual(cc.parse_capture_channels("A,C"), ("A", "C"))
        self.assertEqual(cc.encode_signed_frequency_hz(-1), 0xFFFFFFFF)
        with self.assertRaises(cc.CommandError):
            cc.parse_capture_channels("A,Z")
        with self.assertRaises(ValueError):
            cc.parse_tx_offset_mhz(32)

    def test_status_keeps_historic_numeric_defaults(self):
        status = cc.status_payload(cc.CaptureData(f_c_hz=None, f_if_hz=None, f_s=None))
        self.assertEqual(status["f_c_hz"], 0.0)
        self.assertEqual(status["f_if_hz"], 0.0)
        self.assertEqual(status["f_s"], 0.0)

    def test_hwh_register_access_is_range_checked(self):
        controller = cc.CaptureController(cc.CaptureData(ol=FakeOverlay()))
        value = controller.read_register("demo", register="VALUE")
        self.assertEqual(value["value"], 0x12345678)
        self.assertEqual(value["absolute_address"], 0xA0000000)
        result = controller.write_register("demo", "0x55", register="VALUE")
        self.assertEqual(result["readback"], 0x55)
        with self.assertRaises(cc.CommandError):
            controller.read_register("demo", offset=0x100)
        with self.assertRaises(cc.CommandError):
            controller.write_register("demo", 1, register="STATUS")


class FakeRegisterMap:
    pass


class FakeStream:
    def __init__(self):
        self.register_map = FakeRegisterMap()


class FakeRfOverlay:
    def __init__(self):
        self.nco_calls = []
        for channel in cc.ALL_CHANNELS:
            setattr(self, f"adc_to_udp_stream_{channel}", FakeStream())

    def set_adc_nco(self, rf_freq_mhz, f_s_mhz, tile, block):
        self.nco_calls.append((rf_freq_mhz, f_s_mhz, tile, block))


class StateAndNcoTests(unittest.TestCase):
    def test_status_reports_service_rx_and_tx_states(self):
        status = cc.status_payload(cc.CaptureData())
        self.assertEqual(
            (status["state"], status["state_RX"], status["state_TX"]),
            ("starting", "inactive", "inactive"),
        )

    def test_state_follows_rx_and_tx_once_ready(self):
        data = cc.CaptureData(ol=FakeRfOverlay(), channels=cc.ALL_CHANNELS)
        cc.set_channel_ctrl(cc.Ctrl.CAPTURE, data)
        self.assertEqual((data.state, data.state_RX), ("starting", "active"))
        data.state = "ready"
        cc.update_state(data)
        self.assertEqual(data.state, "active")
        cc.set_channel_ctrl(cc.Ctrl.RESET, data)
        self.assertEqual((data.state, data.state_RX), ("ready", "inactive"))
        data.state_TX = "active"
        cc.update_state(data)
        self.assertEqual(data.state, "active")

    def test_retune_failure_leaves_error_state(self):
        data = cc.CaptureData(ol=FakeRfOverlay(), channels=cc.ALL_CHANNELS, state="ready")
        cc.set_channel_ctrl(cc.Ctrl.CAPTURE, data)
        with self.assertRaises(ValueError):
            cc.set_adc_if(-1.0, data)
        self.assertEqual((data.state, data.state_RX), ("error", "inactive"))
        cc.set_adc_if(1700.0, data)
        self.assertEqual(data.state, "ready")

    def test_adc_nco_gets_positive_rf_frequency(self):
        overlay = FakeRfOverlay()
        data = cc.CaptureData(ol=overlay, channels=cc.ALL_CHANNELS)
        cc.update_adc_nco(2200.0, data)
        self.assertEqual(len(overlay.nco_calls), 4)
        self.assertTrue(all(call[0] == 2200.0 for call in overlay.nco_calls))
        self.assertEqual(data.f_if_hz, 2200.0e6)
        with self.assertRaises(ValueError):
            cc.update_adc_nco(-10.0, data)
        self.assertEqual(data.f_if_hz, 2200.0e6)

    def test_safe_shutdown_ends_offline(self):
        data = cc.CaptureData(state="ready")
        cc.safe_shutdown(data)
        self.assertEqual(data.state, "offline")


if __name__ == "__main__":
    unittest.main()

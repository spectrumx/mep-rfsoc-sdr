import unittest

from mep_rfsoc_sdr.cli_options import build_direct_parser, build_service_parser
from mep_rfsoc_sdr.control_tui import TuiExit, validate_configuration_value
from mep_rfsoc_sdr.rfsoc_control import build_ipython_namespace


class StubController:
    ol = object()

    def status(self):
        return {"state": "inactive"}


class CliAndTuiTests(unittest.TestCase):
    def test_service_parser_defaults_remain_compatible(self):
        args = build_service_parser().parse_args([])
        self.assertEqual(args.freq, 1090)
        self.assertEqual(args.channels, ["A"])
        self.assertFalse(args.reset)
        self.assertFalse(args.internal_clock)
        self.assertFalse(args.tx_start)

    def test_direct_mode_may_follow_multi_value_channels(self):
        args = build_direct_parser().parse_args(["-c", "A", "B", "agent"])
        self.assertEqual(args.interface, "agent")
        self.assertEqual(args.channels, ["A", "B"])
        args = build_direct_parser().parse_args(
            ["-c", "A", "B", "run", "plan.json"]
        )
        self.assertEqual(args.interface, "run")
        self.assertEqual(args.test_plan, "plan.json")
        self.assertEqual(args.channels, ["A", "B"])

    def test_tui_validation_and_exit_values(self):
        self.assertEqual(validate_configuration_value("rx_channels", "A, C"), ("A", "C"))
        self.assertEqual(validate_configuration_value("tx_amplitude_bins", "42"), 42)
        self.assertEqual(
            validate_configuration_value("sample_rate_metadata_hz", "64000000"),
            64000000.0,
        )
        with self.assertRaises(ValueError):
            validate_configuration_value("tx_amplitude_bins", "9000")
        self.assertEqual(TuiExit.IPYTHON.value, "ipython")

    def test_tui_ip_fields(self):
        self.assertEqual(validate_configuration_value("dst_ip", " 192.168.4.2 "), "192.168.4.2")
        self.assertEqual(validate_configuration_value("src_ip", "192.168.4.98"), "192.168.4.98")
        for bad in ("192.168.4", "0.0.0.0", "224.0.0.1"):
            with self.assertRaises(ValueError):
                validate_configuration_value("dst_ip", bad)

    def test_tui_network_summary(self):
        from mep_rfsoc_sdr.control_tui import _network_summary
        self.assertIn("no address handler", _network_summary({"network": None}))
        net = {"src_mac": "02:4d:45:50:00:01", "src_ip": "192.168.4.99",
               "dst_ip": "192.168.4.1", "dst_mac": None, "resolved": False,
               "stale": False, "last_error": "capture start refused: x"}
        line = _network_summary({"network": net})
        self.assertIn("UNRESOLVED", line)
        self.assertIn("capture start refused", line)

    def test_ipython_namespace_is_small_and_live(self):
        controller = StubController()
        args = object()
        namespace = build_ipython_namespace(controller, args)
        self.assertEqual(set(namespace), {"ol", "ctl", "state", "args"})
        self.assertIs(namespace["ol"], controller.ol)
        self.assertEqual(namespace["state"](), {"state": "inactive"})


if __name__ == "__main__":
    unittest.main()

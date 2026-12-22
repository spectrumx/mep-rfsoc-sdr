import io
import json
import unittest

from mep_rfsoc_sdr.agent_interface import (
    OperationRegistry,
    handle_json_line,
    handle_request,
    run_agent,
    run_batch,
)


class StubController:
    def __init__(self):
        self.current = {
            "state": "inactive",
            "f_c_hz": 1090000000.0,
            "f_if_hz": 1090000000.0,
            "f_s": 64000000,
            "capture_mode": "filtered",
            "adc_sample_rate_mhz": 4096.0,
            "decimator": None,
            "pps_count": 3,
            "channels": ("A",),
            "tx_enabled": False,
            "tx_channels": (),
            "tx_center_freq": None,
            "tx_offset_freq": 0.0,
            "tx_offset_freq_by_channel": {"A": 0.0, "B": 0.0},
            "tx_amplitude_bins": 0,
            "tx_amplitude_configured": False,
        }

    def status(self, refresh=True):
        return dict(self.current)

    def artifact_identity(self):
        return {"package_version": "test", "bitfile_sha256": "abc"}

    def list_ips(self):
        return []

    def list_registers(self, ip):
        return []

    def start_tx(self):
        self.current["tx_enabled"] = True
        return self.status()

    def reset(self):
        self.current["state"] = "inactive"
        return self.status()

    def set_dst_ip(self, value):
        self.current["network"] = {"src_ip": "192.168.4.99", "dst_ip": value}
        return self.status()


class AgentInterfaceTests(unittest.TestCase):
    def setUp(self):
        self.controller = StubController()
        self.registry = OperationRegistry(self.controller)

    def test_destination_ip_through_config(self):
        cfg = self.registry.execute("config.get", {})
        self.assertIsNone(cfg["dst_ip"])          # no handler in the stub yet
        self.registry.execute("config.set", {"name": "dst_ip", "value": "192.168.4.2"})
        cfg = self.registry.execute("config.get", {})
        self.assertEqual((cfg["src_ip"], cfg["dst_ip"]), ("192.168.4.99", "192.168.4.2"))

    def test_framing_correlation_and_malformed_json(self):
        request = {
            "protocol_version": 1,
            "request_id": "abc",
            "operation": "session.status",
            "arguments": {},
        }
        response = handle_request(self.registry, request)
        self.assertTrue(response["ok"])
        self.assertEqual(response["request_id"], "abc")
        malformed = handle_json_line(self.registry, "not json")
        self.assertEqual(malformed["error"]["code"], "malformed_json")

        output = io.StringIO()
        run_agent(self.registry, io.StringIO(json.dumps(request) + "\n"), output)
        self.assertEqual(len(output.getvalue().splitlines()), 1)
        self.assertEqual(json.loads(output.getvalue())["request_id"], "abc")

    def test_capabilities_and_permission_rejections(self):
        capabilities = self.registry.capabilities()
        names = {operation["name"] for operation in capabilities["operations"]}
        self.assertIn("capture.immediate", names)
        self.assertIn("register.write", names)
        self.assertEqual(capabilities["protocol_version"], 1)
        self.assertIn(
            "sample_rate_metadata_hz",
            capabilities["configuration"]["writable_fields"],
        )
        self.assertTrue(
            all("result_schema" in operation for operation in capabilities["operations"])
        )

        response = handle_request(
            self.registry,
            {
                "protocol_version": 1,
                "request_id": 1,
                "operation": "tx.start",
                "arguments": {},
            },
        )
        self.assertFalse(response["ok"])
        self.assertEqual(response["error"]["code"], "permission_denied")

    def test_non_json_hardware_value_becomes_correlated_error(self):
        self.controller.current["f_c_hz"] = float("nan")
        response = handle_request(
            self.registry,
            {
                "protocol_version": 1,
                "request_id": "nan-result",
                "operation": "session.status",
                "arguments": {},
            },
        )
        self.assertFalse(response["ok"])
        self.assertEqual(response["request_id"], "nan-result")
        self.assertEqual(response["error"]["code"], "serialization_error")

    def test_batch_assertions_and_exit_code(self):
        plan = {
            "protocol_version": 1,
            "steps": [
                {
                    "id": "status",
                    "operation": "session.status",
                    "assertions": [{"path": "result.state", "equals": "inactive"}],
                }
            ],
        }
        result, exit_code = run_batch(self.registry, plan)
        self.assertTrue(result["passed"])
        self.assertEqual(exit_code, 0)

        plan["steps"][0]["assertions"][0]["equals"] = "active"
        result, exit_code = run_batch(self.registry, plan)
        self.assertFalse(result["passed"])
        self.assertEqual(exit_code, 1)

        expected_error_plan = {
            "protocol_version": 1,
            "steps": [
                {
                    "operation": "tx.start",
                    "expect_ok": False,
                    "assertions": [
                        {"path": "error.code", "equals": "permission_denied"}
                    ],
                }
            ],
        }
        result, exit_code = run_batch(self.registry, expected_error_plan)
        self.assertTrue(result["passed"])
        self.assertEqual(exit_code, 0)


if __name__ == "__main__":
    unittest.main()

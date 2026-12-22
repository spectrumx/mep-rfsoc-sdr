import sys
import types
import unittest
from unittest import mock

from mep_rfsoc_sdr import capture_control as cc
from mep_rfsoc_sdr import pps_sync_ctrl as pps


class FakePpsIp:
    """Register-level model of pps_sync_ctrl_0 (enough for the driver)."""

    def __init__(self, ack_arm=True, version=pps.ID_VERSION, base_phase=(3, 3)):
        self.version = version
        # PPS phase each tile would report with phase adjust 0; the edge
        # count advances on every read, as if an edge arrived between reads
        self.base_phase = list(base_phase)
        self.phase_adjust = [0, 0]
        self.edge_count = [100, 200]
        self.ack_arm = ack_arm
        self.bypass = True
        self.armed = False
        self.started = False
        self.generation = 0
        self.errors = 0
        self.writes = []

    def read(self, offset):
        if offset == pps.REG_ID_VERSION:
            return self.version
        if offset == pps.REG_CONTROL:
            return int(self.bypass)
        if offset == pps.REG_STATUS:
            return (int(self.armed) | int(self.started) << 2
                    | int(bool(self.errors)) << 3 | int(not self.bypass) << 4)
        if offset in (pps.REG_TILE0_STATUS, pps.REG_TILE2_STATUS):
            return int(self.armed) | int(self.started) << 1 | self.generation << 8
        if offset == pps.REG_ARM_GENERATION:
            return self.generation
        if offset == pps.REG_PPS_SEQUENCE:
            return 7
        if offset == pps.REG_ERROR_STATUS:
            return self.errors
        if offset == pps.REG_PHASE_ADJUST:
            return self.phase_adjust[0] | self.phase_adjust[1] << 8
        if offset in (pps.REG_TILE0_PPS, pps.REG_TILE2_PPS):
            index = 0 if offset == pps.REG_TILE0_PPS else 1
            phase = (self.base_phase[index] + self.phase_adjust[index]) % 8
            return phase | int(phase in (0, 7)) << 3 | 1 << 4 | 1 << 5
        if offset in (pps.REG_TILE0_EDGE_COUNT, pps.REG_TILE2_EDGE_COUNT):
            index = 0 if offset == pps.REG_TILE0_EDGE_COUNT else 1
            self.edge_count[index] += 1
            return self.edge_count[index]
        raise AssertionError(f"unexpected read 0x{offset:02x}")

    def write(self, offset, value):
        self.writes.append((offset, value))
        if offset == pps.REG_CONTROL:
            self.bypass = bool(value & 1)
            if self.bypass:
                self.armed = False
        elif offset == pps.REG_COMMAND:
            if value == pps.COMMAND_ARM:
                if self.bypass:
                    self.errors |= pps.ERROR_INVALID_COMMAND
                elif self.ack_arm:
                    self.generation = (self.generation + 1) & 0xFF
                    self.armed, self.started = True, False
            elif value == pps.COMMAND_DISARM:
                self.armed = False
        elif offset == pps.REG_ERROR_STATUS:
            self.errors &= ~value
        elif offset == pps.REG_PHASE_ADJUST:
            self.phase_adjust = [value & 0x7, (value >> 8) & 0x7]
        else:
            raise AssertionError(f"unexpected write 0x{offset:02x}")


class FakeRegisterMap:
    pass


class FakeStream:
    def __init__(self):
        self.register_map = FakeRegisterMap()
        self.register_map.PPS_COUNTER = 0


class FakeOverlay:
    def __init__(self, pps_ip=None):
        for channel in cc.ALL_CHANNELS:
            setattr(self, f"adc_to_udp_stream_{channel}", FakeStream())
        if pps_ip is not None:
            self.pps_sync_ctrl_0 = pps_ip


class FakeTime:
    """Freeze time in the first half of a second; make sleeps free."""

    @staticmethod
    def time():
        return 1_700_000_000.2

    @staticmethod
    def sleep(_seconds):
        pass

    monotonic = staticmethod(__import__("time").monotonic)


def make_data(pps_ip=None, channels=("A", "C")):
    return cc.CaptureData(ol=FakeOverlay(pps_ip), channels=channels,
                          f_s=76_800_000.0, state="ready")


def ctrl_values(data):
    return {ch: cc.stream_for(ch, data).register_map.CTRL for ch in data.channels}


class DriverTests(unittest.TestCase):
    def test_from_overlay_absent_or_present(self):
        self.assertIsNone(pps.PpsSyncCtrl.from_overlay(None))
        self.assertIsNone(pps.PpsSyncCtrl.from_overlay(FakeOverlay()))
        overlay = FakeOverlay(FakePpsIp())
        overlay.ip_dict = {"adc_to_udp_stream_A": {}}
        self.assertIsNone(pps.PpsSyncCtrl.from_overlay(overlay))
        overlay.ip_dict["pps_sync_ctrl_0"] = {}
        self.assertIsNotNone(pps.PpsSyncCtrl.from_overlay(overlay))

    def test_version_and_status_decoding(self):
        ip = FakePpsIp()
        ctrl = pps.PpsSyncCtrl(ip)
        self.assertEqual(ctrl.check_version(), pps.ID_VERSION)
        ctrl.set_bypass(False)
        ctrl.arm()
        status = ctrl.status()
        self.assertFalse(status.bypass)
        self.assertTrue(status.both_armed and status.controlled_active)
        self.assertEqual(status.arm_generation, 1)
        self.assertEqual(status.tile0, pps.TileStatus(True, False, 1))
        self.assertEqual(status.as_dict()["mode"], "controlled")
        self.assertEqual(status.as_dict()["errors"]["invalid_command"], False)
        with self.assertRaises(pps.PpsSyncError):
            pps.PpsSyncCtrl(FakePpsIp(version=0x1234)).check_version()

    def test_tile_pps_decoding_and_phase_adjust(self):
        ip = FakePpsIp(base_phase=(7, 2))
        ctrl = pps.PpsSyncCtrl(ip)
        tile0, tile2 = ctrl.tile_pps()
        self.assertEqual((tile0.phase, tile0.near_wrap), (7, True))
        self.assertEqual((tile2.phase, tile2.near_wrap), (2, False))
        self.assertTrue(tile0.edge_seen and tile0.fast_locked)
        # 4 fixed + adjust 0 + 8 - phase 7 fast cycles to the tile edge
        self.assertEqual(tile0.fast_cycles_to_tile_edge(), 5)
        ctrl.set_phase_adjust(5, 1)
        self.assertEqual(ip.writes[-1], (pps.REG_PHASE_ADJUST, 0x105))
        self.assertEqual(ctrl.phase_adjust(), (5, 1))
        with self.assertRaises(ValueError):
            ctrl.set_phase_adjust(8, 0)
        self.assertIn("tile0_pps", ctrl.status().as_dict())

    def test_clear_errors_is_write_one_to_clear(self):
        ip = FakePpsIp()
        ctrl = pps.PpsSyncCtrl(ip)
        ctrl.arm()  # arm while in bypass is rejected by the controller
        self.assertTrue(ctrl.status().invalid_command)
        ctrl.clear_errors()
        self.assertEqual(ip.writes[-1], (pps.REG_ERROR_STATUS, pps.ERROR_ALL))
        self.assertEqual(ctrl.errors(), 0)


@mock.patch.object(cc, "time", FakeTime)
class CaptureSequenceTests(unittest.TestCase):
    def test_synced_capture_arms_and_enables_streams(self):
        ip = FakePpsIp()
        data = make_data(ip)
        cc.capture_synced_pps(data)
        self.assertFalse(ip.bypass)
        self.assertTrue(ip.armed)
        self.assertEqual(set(ctrl_values(data).values()), {cc.Ctrl.CAPTURE.value})
        # labels count from the PPS edge: 9 clocks (direct, synced) plus the
        # time to the tile clock edge: phase 3 gives 4 + 0 + 8 - 3 = 9 fast
        # cycles (35.2 ns) + PPS_INPUT_DELAY_NS (102.0 ns) = 4.39 clocks;
        # 2 x 13.39 = 26.8 samples, less the ADC-to-stream latency
        expected_offset = (1_700_000_001 * 76_800_000
                           + round(26.78 - cc.ADC_TO_STREAM_SAMPLES["direct"]))
        stream = cc.stream_for("A", data).register_map
        self.assertEqual(stream.SAMPLE_IDX_OFFSET_LSB, expected_offset & 0xFFFFFFFF)
        self.assertEqual(stream.SAMPLE_IDX_OFFSET_MSB, expected_offset >> 32)
        self.assertEqual(data.state_RX, "active")
        self.assertEqual(data.pps_sync["mode"], "controlled")
        self.assertTrue(data.pps_sync["armed"])

    def test_synced_capture_centers_a_phase_near_the_wrap(self):
        # Tile 0 (streams C, D) at phase 7 is moved to phase 4 with adjust 5;
        # tile 2 (A, B) at phase 2 is left alone
        ip = FakePpsIp(base_phase=(7, 2))
        data = make_data(ip)
        cc.capture_synced_pps(data)
        self.assertEqual(ip.phase_adjust, [5, 0])
        second = 1_700_000_001 * 76_800_000
        # tile 0: 4 + 5 + 8 - 4 = 13 fast cycles; tile 2: 4 + 0 + 8 - 2 = 10
        for channel, fast_cycles in (("C", 13), ("A", 10)):
            clocks = cc.START_LATENCY_CLOCKS[("direct", "synced")] + (cc.PPS_INPUT_DELAY_NS + fast_cycles * 31.25 / 8) / 31.25
            offset = cc.stream_for(channel, data).register_map.SAMPLE_IDX_OFFSET_LSB
            label = round(2 * clocks - cc.ADC_TO_STREAM_SAMPLES["direct"])
            self.assertEqual(offset, (second + label) & 0xFFFFFFFF,
                             channel)

    def test_synced_capture_without_controller_is_a_command_error(self):
        data = make_data()
        with self.assertRaises(cc.CommandError):
            cc.capture_synced_pps(data)

    def test_unacknowledged_arm_fails_and_leaves_streams_in_reset(self):
        ip = FakePpsIp(ack_arm=False)
        data = make_data(ip)
        with mock.patch.object(cc, "PPS_SYNC_ARM_TIMEOUT_S", 0.0):
            with self.assertRaises(pps.PpsSyncError):
                cc.capture_synced_pps(data)
        self.assertEqual(set(ctrl_values(data).values()), {cc.Ctrl.RESET.value})
        self.assertEqual(data.state_RX, "inactive")
        self.assertFalse(ip.bypass)  # left as configured

    def test_legacy_captures_select_bypass_and_reset_does_not(self):
        ip = FakePpsIp()
        data = make_data(ip)
        cc.capture_synced_pps(data)
        cc.set_channel_ctrl(cc.Ctrl.RESET, data)
        self.assertFalse(ip.bypass)  # reset leaves the controller alone
        cc.capture_next_pps(data)
        self.assertTrue(ip.bypass)
        self.assertEqual(set(ctrl_values(data).values()), {cc.Ctrl.CAPTURE_NEXT_PPS.value})
        cc.capture_synced_pps(data)
        cc.capture_now(data)
        self.assertTrue(ip.bypass)
        self.assertEqual(set(ctrl_values(data).values()), {cc.Ctrl.CAPTURE.value})

    def test_legacy_capture_writes_nothing_when_already_bypass(self):
        ip = FakePpsIp()
        data = make_data(ip)
        cc.capture_next_pps(data)
        cc.capture_now(data)
        self.assertEqual(ip.writes, [])

    def test_legacy_capture_without_controller_is_unchanged(self):
        data = make_data()
        cc.capture_next_pps(data)
        self.assertEqual(set(ctrl_values(data).values()), {cc.Ctrl.CAPTURE_NEXT_PPS.value})
        cc.capture_now(data)
        self.assertEqual(set(ctrl_values(data).values()), {cc.Ctrl.CAPTURE.value})

    def test_startup_selects_mode_from_flags(self):
        def args(**kw):
            base = dict(reset=False, internal_clock=False, pps_sync=False)
            base.update(kw)
            return types.SimpleNamespace(**base)

        for flags, expected in (
            ({}, "capture_next_pps"),
            ({"pps_sync": True}, "capture_synced_pps"),
            ({"internal_clock": True}, "capture_now"),
            ({"internal_clock": True, "pps_sync": True}, "capture_now"),
        ):
            with mock.patch.multiple(cc, capture_now=mock.DEFAULT,
                                     capture_next_pps=mock.DEFAULT,
                                     capture_synced_pps=mock.DEFAULT) as m:
                cc.start_initial_capture(args(**flags), make_data())
                called = [name for name, fn in m.items() if fn.called]
                self.assertEqual(called, [expected], flags)
        # Older argument namespaces without pps_sync keep legacy behavior.
        with mock.patch.object(cc, "capture_next_pps") as legacy:
            cc.start_initial_capture(
                types.SimpleNamespace(reset=False, internal_clock=False), make_data())
            legacy.assert_called_once()


class StatusTests(unittest.TestCase):
    def test_status_includes_pps_sync_or_null(self):
        data = make_data()
        cc.refresh_pps_count(data)
        self.assertIsNone(cc.status_payload(data)["pps_sync"])
        data = make_data(FakePpsIp())
        cc.refresh_pps_count(data)
        self.assertEqual(cc.status_payload(data)["pps_sync"]["mode"], "bypass")

    def test_first_ready_status_after_initialize_has_pps_sync(self):
        # The first "ready" publish after startup must carry the controller
        # state, not null (null means "no controller in the bitstream").
        for pps_ip, expected in ((FakePpsIp(), "bypass"), (None, None)):
            controller = cc.CaptureController(cc.CaptureData())

            def fake_init(args, data, overlay_factory=None, pps_ip=pps_ip):
                data.ol = FakeOverlay(pps_ip)
                data.f_s = 76_800_000.0

            args = mock.Mock(freq=1090, channels="A")
            with mock.patch.object(cc, "initialize_hardware", fake_init):
                controller.initialize(args, start_capture=False)
            payload = controller.status(refresh=False)
            self.assertEqual(payload["state"], "ready")
            got = payload["pps_sync"] and payload["pps_sync"]["mode"]
            self.assertEqual(got, expected)


class FrontEndTests(unittest.TestCase):
    def test_cli_flag_defaults_off(self):
        from mep_rfsoc_sdr.cli_options import build_direct_parser, build_service_parser
        self.assertFalse(build_service_parser().parse_args([]).pps_sync)
        self.assertTrue(build_service_parser().parse_args(["--pps-sync"]).pps_sync)
        self.assertFalse(build_direct_parser().parse_args(["agent"]).pps_sync)

    def test_agent_operation_dispatches(self):
        from mep_rfsoc_sdr.agent_interface import OperationRegistry, handle_request
        from test_agent_interface import StubController

        class Controller(StubController):
            def __init__(self):
                super().__init__()
                self.calls = []

            def capture_synced_pps(self):
                self.calls.append("synced")
                return self.status()

        controller = Controller()
        registry = OperationRegistry(controller)
        names = {op["name"] for op in registry.capabilities()["operations"]}
        self.assertIn("capture.synced_pps", names)
        self.assertIn("capture.next_pps", names)
        response = handle_request(registry, {
            "protocol_version": 1, "request_id": "s",
            "operation": "capture.synced_pps", "arguments": {}})
        self.assertTrue(response["ok"], response)
        self.assertEqual(controller.calls, ["synced"])

    def test_mqtt_command_dispatches(self):
        paho = types.ModuleType("paho")
        paho.mqtt = types.ModuleType("paho.mqtt")
        paho.mqtt.client = types.ModuleType("paho.mqtt.client")
        paho.mqtt.client.Client = object
        with mock.patch.dict(sys.modules, {"paho": paho, "paho.mqtt": paho.mqtt,
                                           "paho.mqtt.client": paho.mqtt.client}):
            from mep_rfsoc_sdr import start_capture_rx as svc
            with mock.patch.object(svc, "capture_synced_pps") as synced, \
                 mock.patch.object(svc, "publish_status") as published:
                svc.handle_command("capture_synced_pps", "", svc.data)
            synced.assert_called_once_with(svc.data)
            published.assert_called_once_with(svc.data, "capture_synced_pps")


if __name__ == "__main__":
    unittest.main()

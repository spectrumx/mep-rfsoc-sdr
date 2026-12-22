import unittest
from unittest import mock

from mep_rfsoc_sdr import capture_control as cc
from mep_rfsoc_sdr import cli_options
from mep_rfsoc_sdr import net_interface as net


class FakeHandlerIp:
    """Register-level model of arp_icmp_handler_0 (enough for the driver)."""

    def __init__(self, resolved=True):
        self.regs = {
            net.REG_MAC_LSB: 0x45500001, net.REG_MAC_MSB: 0x024D,
            net.REG_IP_ADDR: 0xC0A80463, net.REG_DST_IP: 0xC0A80401,
            net.REG_DST_MAC_LSB: 0xA1B2C3D4, net.REG_DST_MAC_MSB: 0x0C42,
            net.REG_ARP_STATUS: (5 << 16) | (int(resolved) & 1),
            net.REG_ARP_REQUESTS: 7, net.REG_ARP_RESOLVES: 3,
        }
        self.writes = []

    def read(self, offset):
        return self.regs[offset]

    def write(self, offset, value):
        self.writes.append((offset, value))
        self.regs[offset] = value
        if offset in (net.REG_IP_ADDR, net.REG_DST_IP):
            self.regs[net.REG_ARP_STATUS] &= ~0x1     # unresolved until ARP


class FakeStreamIp:
    def __init__(self, dropped):
        self.dropped = dropped

    def read(self, offset):
        assert offset == net.REG_STREAM_DROPPED_NO_DST
        return self.dropped


class FakeOverlay:
    def __init__(self, handler):
        self.arp_icmp_handler_0 = handler
        self.ip_dict = {"arp_icmp_handler_0": {}}
        for i, ch in enumerate("ABCD"):
            setattr(self, f"adc_to_udp_stream_{ch}", FakeStreamIp(i))


def make_data(resolved=True, **kw):
    handler = FakeHandlerIp(resolved)
    data = cc.CaptureData(ol=FakeOverlay(handler), **kw)
    return data, handler


class ParseTests(unittest.TestCase):
    def test_host_addresses(self):
        self.assertEqual(net.parse_host_ip("192.168.4.1"), 0xC0A80401)
        for bad in ("1.2.3", "192.168.4.256", "0.0.0.0", "255.255.255.255",
                    "224.0.0.1", "240.0.0.1", "host"):
            with self.assertRaises(ValueError, msg=bad):
                net.parse_host_ip(bad)

    def test_mac_text(self):
        self.assertEqual(net.mac_text(0x45500001, 0x024D), "02:4d:45:50:00:01")


class DriverTests(unittest.TestCase):
    def test_absent_without_handler(self):
        ol = FakeOverlay(FakeHandlerIp())
        ol.ip_dict = {}
        self.assertIsNone(net.NetInterface.from_overlay(ol))
        self.assertIsNone(net.NetInterface.from_overlay(None))

    def test_status_decodes_registers(self):
        st = net.NetInterface(FakeHandlerIp()).status()
        self.assertEqual(st["src_mac"], "02:4d:45:50:00:01")
        self.assertEqual(st["src_ip"], "192.168.4.99")
        self.assertEqual(st["dst_ip"], "192.168.4.1")
        self.assertEqual(st["dst_mac"], "0c:42:a1:b2:c3:d4")
        self.assertTrue(st["resolved"])
        self.assertEqual(st["seconds_since_reply"], 5)
        self.assertEqual((st["arp_requests"], st["arp_resolves"]), (7, 3))

    def test_unresolved_has_no_dst_mac(self):
        st = net.NetInterface(FakeHandlerIp(resolved=False)).status()
        self.assertFalse(st["resolved"])
        self.assertIsNone(st["dst_mac"])

    def test_wait_resolved_times_out_naming_the_destination(self):
        ni = net.NetInterface(FakeHandlerIp(resolved=False))
        t = [0.0]
        with self.assertRaisesRegex(net.DestinationUnresolved, "192.168.4.1"):
            ni.wait_resolved(1.0, clock=lambda: t[0],
                             sleep=lambda s: t.__setitem__(0, t[0] + 0.5))


class ServiceAddressTests(unittest.TestCase):
    def test_set_dst_ip_writes_register_and_refreshes(self):
        data, handler = make_data()
        cc.set_dst_ip("192.168.4.2", data)
        self.assertEqual(handler.regs[net.REG_DST_IP], 0xC0A80402)
        self.assertEqual(data.network["dst_ip"], "192.168.4.2")
        self.assertFalse(data.network["resolved"])

    def test_set_src_ip(self):
        data, handler = make_data()
        cc.set_src_ip("192.168.4.98", data)
        self.assertEqual(handler.regs[net.REG_IP_ADDR], 0xC0A80462)

    def test_rejected_values_leave_registers_unchanged(self):
        data, handler = make_data()
        for setter, value in ((cc.set_dst_ip, "192.168.4.99"),     # equals source
                              (cc.set_src_ip, "192.168.4.1"),      # equals destination
                              (cc.set_dst_ip, "0.0.0.0"),
                              (cc.set_src_ip, "255.255.255.255"),
                              (cc.set_dst_ip, "239.1.1.1")):
            with self.assertRaises(cc.CommandError):
                setter(value, data)
        self.assertEqual(handler.writes, [])

    def test_only_while_rx_idle(self):
        data, handler = make_data(state_RX="active")
        with self.assertRaisesRegex(cc.CommandError, "RX is inactive"):
            cc.set_dst_ip("192.168.4.2", data)
        self.assertEqual(handler.writes, [])

    def test_swap_order_never_makes_addresses_equal(self):
        data, handler = make_data()
        # new destination = current source: the source must move first
        cc.set_network_addresses(data, src_ip="192.168.4.1", dst_ip="192.168.4.99")
        self.assertEqual([w[0] for w in handler.writes], [net.REG_IP_ADDR, net.REG_DST_IP])

    def test_network_status_includes_stream_drops(self):
        data, _ = make_data()
        cc.refresh_network(data)
        self.assertEqual(data.network["dropped_no_dst"], {"A": 0, "B": 1, "C": 2, "D": 3})
        self.assertIn("network", cc.status_payload(data))


class CaptureGatingTests(unittest.TestCase):
    def test_start_refused_before_anything_changes(self):
        data, _ = make_data(resolved=False, resolve_timeout_s=0.01)
        with mock.patch.object(cc, "set_channel_ctrl") as ctrl:
            with self.assertRaises(net.DestinationUnresolved):
                cc.capture_now(data)
            with self.assertRaises(net.DestinationUnresolved):
                cc.capture_next_pps(data)
            ctrl.assert_not_called()
        self.assertIn("192.168.4.1", data.network["last_error"])

    def test_resolved_start_proceeds_and_clears_the_error(self):
        data, _ = make_data(resolve_timeout_s=0.01)
        data.network_error = "old"
        with mock.patch.object(cc, "set_channel_ctrl") as ctrl, \
             mock.patch.object(cc, "select_legacy_pps_mode"):
            data.channels = ()
            cc.capture_now(data)
            ctrl.assert_called()
        self.assertIsNone(data.network_error)

    def test_initial_capture_held_in_reset_when_unresolved(self):
        data, _ = make_data(resolved=False, resolve_timeout_s=0.01)
        args = mock.Mock(reset=False, internal_clock=True, pps_sync=False)
        with mock.patch.object(cc, "set_channel_ctrl") as ctrl:
            cc.start_initial_capture(args, data)     # does not raise
            ctrl.assert_called_once_with(cc.Ctrl.RESET, data)

    def test_without_handler_nothing_is_required(self):
        data = cc.CaptureData(ol=object())
        cc.require_destination(data)


class ServiceTests(unittest.TestCase):
    def _svc(self):
        import sys
        import types
        paho = types.ModuleType("paho")
        paho.mqtt = types.ModuleType("paho.mqtt")
        paho.mqtt.client = types.ModuleType("paho.mqtt.client")
        paho.mqtt.client.Client = object
        patcher = mock.patch.dict(sys.modules, {"paho": paho, "paho.mqtt": paho.mqtt,
                                                "paho.mqtt.client": paho.mqtt.client})
        patcher.start()
        self.addCleanup(patcher.stop)
        from mep_rfsoc_sdr import start_capture_rx as svc
        return svc

    def test_refused_start_publishes_status(self):
        svc = self._svc()
        with mock.patch.object(svc, "capture_next_pps",
                               side_effect=net.DestinationUnresolved("no reply")), \
             mock.patch.object(svc, "publish_status") as published:
            svc.handle_command("capture_next_pps", "", svc.data)
        published.assert_called_once_with(svc.data, "capture_next_pps refused")

    def test_set_dst_ip_command(self):
        svc = self._svc()
        with mock.patch.object(svc.cc, "set_dst_ip") as setter, \
             mock.patch.object(svc, "publish_status") as published:
            svc.handle_command("set", "dst_ip 192.168.4.2", svc.data)
        setter.assert_called_once_with("192.168.4.2", svc.data)
        published.assert_called_once_with(svc.data, "set dst_ip")


class CliTests(unittest.TestCase):
    def test_address_options(self):
        args = cli_options.build_service_parser().parse_args(
            ["--src-ip", "192.168.4.98", "--dst-ip", "192.168.4.2", "--arp-timeout", "5"])
        self.assertEqual((args.src_ip, args.dst_ip, args.arp_timeout),
                         ("192.168.4.98", "192.168.4.2", 5.0))
        args = cli_options.build_service_parser().parse_args([])
        self.assertIsNone(args.src_ip)
        self.assertEqual(args.arp_timeout, 3.0)


if __name__ == "__main__":
    unittest.main()

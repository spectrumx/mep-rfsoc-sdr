"""NCO sign rules in SDROverlay (RFDC and PYNQ stubbed; no hardware needed)."""
import importlib
import sys
import types
import unittest
from unittest import mock


def _stub_modules():
    xrfdc = types.SimpleNamespace(
        COARSE_MIX_BYPASS="bypass", EVNT_SRC_TILE="tile", MIXER_SCALE_1P0="1.0",
        MIXER_MODE_R2C="R2C", MIXER_MODE_C2R="C2R", MIXER_TYPE_FINE="fine",
        EVENT_MIXER="mixer")
    pynq = types.SimpleNamespace(Overlay=object)
    return {"xrfdc": xrfdc, "xrfclk": types.SimpleNamespace(), "pynq": pynq}


class FakeBlock:
    def __init__(self):
        self.NyquistZone = None
        self.MixerSettings = None
        self.events = []

    def UpdateEvent(self, event):
        self.events.append(event)


class FakeTile:
    def __init__(self):
        self.blocks = [FakeBlock(), FakeBlock()]
        self.pll = None

    def DynamicPLLConfig(self, source, ref_mhz, f_s_mhz):
        self.pll = (source, ref_mhz, f_s_mhz)

    def SetupFIFO(self, enable):
        pass


class NcoSignTests(unittest.TestCase):
    # Fs = 1024 MS/s: zones 1..5 at 300, 700, 1090, 1700, 2200 MHz (HW2 set).
    CASES = ((300, 1), (700, 2), (1090, 1), (1700, 2), (2200, 1))

    def setUp(self):
        patcher = mock.patch.dict(sys.modules, _stub_modules())
        patcher.start()
        self.addCleanup(patcher.stop)
        sys.modules.pop("mep_rfsoc_sdr.sdr_overlay", None)
        self.module = importlib.import_module("mep_rfsoc_sdr.sdr_overlay")
        self.addCleanup(sys.modules.pop, "mep_rfsoc_sdr.sdr_overlay", None)
        overlay = object.__new__(self.module.SDROverlay)
        overlay.rfdc = types.SimpleNamespace(adc_tiles=[FakeTile() for _ in range(4)],
                                             dac_tiles=[FakeTile() for _ in range(4)])
        self.overlay = overlay

    def test_adc_and_dac_follow_the_same_zone_parity_rule(self):
        # Verified on hardware (HW2): RX shows a +2.5 MHz RF tone at +2.5 MHz in
        # zones 1-5 with this rule; the DAC must use the same rule for a +offset
        # baseband tone to transmit above the carrier.
        for f_c, parity in self.CASES:
            with self.subTest(f_c=f_c):
                self.overlay.set_adc_nco(f_c, 1024, 2, 0)
                self.overlay.set_dac_nco(f_c, 1024, 0, 0)
                adc = self.overlay.rfdc.adc_tiles[2].blocks[0]
                dac = self.overlay.rfdc.dac_tiles[0].blocks[0]
                expected = f_c if parity == 2 else -f_c
                self.assertEqual(adc.NyquistZone, parity)
                self.assertEqual(dac.NyquistZone, parity)
                self.assertEqual(adc.MixerSettings["Freq"], expected)
                self.assertEqual(dac.MixerSettings["Freq"], expected)
                self.assertEqual(dac.MixerSettings["MixerMode"], "C2R")
                self.assertEqual(dac.events[-1], "mixer")


if __name__ == "__main__":
    unittest.main()

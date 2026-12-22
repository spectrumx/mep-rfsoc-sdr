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
    # Fs = 1024 MS/s: zones 1..5 at 300, 700, 1090, 1700, 2200 MHz (hardware test set).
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

    # DAC output mode (NyquistZone 2 = mix-mode) at Fs = 1024 MS/s: mix-mode in
    # physical zones 2 and 3, normal mode in zones 1, 4 and 5.
    DAC_CASES = ((300, 1), (700, 2), (1090, 2), (1700, 1), (2200, 1))

    def test_adc_follows_the_zone_parity_rule(self):
        # Verified on hardware: RX shows a +2.5 MHz RF tone at +2.5 MHz in
        # zones 1-5 with this rule.
        for f_c, parity in self.CASES:
            with self.subTest(f_c=f_c):
                self.overlay.set_adc_nco(f_c, 1024, 2, 0)
                adc = self.overlay.rfdc.adc_tiles[2].blocks[0]
                self.assertEqual(adc.NyquistZone, parity)
                self.assertEqual(adc.MixerSettings["Freq"], f_c if parity == 2 else -f_c)

    def test_dac_picks_the_stronger_output_mode_and_matching_nco_sign(self):
        for f_c, setting in self.DAC_CASES:
            with self.subTest(f_c=f_c):
                self.overlay.set_dac_nco(f_c, 1024, 0, 0)
                dac = self.overlay.rfdc.dac_tiles[0].blocks[0]
                self.assertEqual(dac.NyquistZone, setting)
                self.assertEqual(dac.MixerSettings["Freq"], f_c if setting == 2 else -f_c)
                self.assertEqual(dac.MixerSettings["MixerMode"], "C2R")
                self.assertEqual(dac.events[-1], "mixer")

    def test_dac_mode_boundaries_at_4096(self):
        f = self.module.SDROverlay._dac_nyquist_setting
        self.assertEqual([f(x, 4096) for x in (2047, 2048, 4095, 4096, 6143, 6144, 8191, 8192, 10240)],
                         [1, 2, 2, 2, 2, 1, 1, 1, 2])


if __name__ == "__main__":
    unittest.main()

import xrfclk
import xrfdc
from pynq import Overlay


class SDROverlay(Overlay):
    # LMX synthesizer output feeding every converter tile clock input (MHz).
    # This is the tile PLL reference; it must match the reference the
    # bitstream's RFDC IP was built for. Changing it is not a software-only
    # change and requires rebuilding the bitstream.
    LMX_FREQ_MHZ = 491.52

    def __init__(self, bitfile_name, **kwargs):
        super().__init__(bitfile_name, **kwargs)
        # SDR Overlay initialization

    def configure_clock(self, clock_source="internal"):
        """
        Program the board clock chain that feeds the converter tiles.

        The chain is two chips in series:
            LMK -> LMK04828 jitter cleaner; produces a clean reference for the LMX.
            LMX -> LMX2594 RF synthesizer; multiplies that reference up to
                   LMX_FREQ_MHZ and drives it into every converter tile clock input.

        clock_source loads a LMK04828 register file which configures PLL1's input
        source. The critical register is 0x147 bit 4 (CLKin_SEL0_TYPE): 0 makes
        the pin a hardware input so the board can select the external SMA clock;
        1 makes it an output, fixing the onboard VCXO path.
        """
        if clock_source == "internal":
            # Selected key registers in LMK04828_245.76.txt:
            #   0x147 bit4 (CLKin_SEL0_TYPE) = 1  output pin, fixes onboard VCXO path
            #   0x154 (CLKin2 R divider LSB)  = 0x7D (125)
            #   0x159 bits[2:0] (PLL1 CP gain)= 0x07
            #   0x15A bit4 (PLL1 CP gain)     = 1
            xrfclk.set_ref_clks(lmk_freq=245.76, lmx_freq=self.LMX_FREQ_MHZ)
        elif clock_source == "external":
            # Selected key registers in LMK04828_122.88.txt:
            #   0x147 bit4 (CLKin_SEL0_TYPE) = 0  input pin, board selects external SMA clock
            #   0x154 (CLKin2 R divider LSB)  = 0x0C (12)
            #   0x159 bits[2:0] (PLL1 CP gain)= 0x00
            #   0x15A bit4 (PLL1 CP gain)     = 0
            xrfclk.set_ref_clks(lmk_freq=122.88, lmx_freq=self.LMX_FREQ_MHZ)
        else:
            raise ValueError(f"Unknown clock_source: {clock_source!r}. Expected 'internal' or 'external'.")

    def set_adc_nco(self, rf_freq_mhz, f_s_mhz, tile, block):
        """Configure an RF-ADC fine mixer to down-convert ``rf_freq_mhz`` to DC.

        The ADC produces a real RF sample stream and the RFDC fine mixer converts
        it to complex I/Q (R2C). Adjacent RF Nyquist zones alternate spectral
        orientation, so the NCO sign must alternate too if increasing RF
        frequency is to remain increasing complex-baseband frequency:

            odd Nyquist zone  -> negative NCO
            even Nyquist zone -> positive NCO

        The RFDC API accepts the RF-frequency value directly and folds it to the
        equivalent digital NCO frequency internally.
        """
        rf_freq_mhz = float(rf_freq_mhz)
        f_s_mhz = float(f_s_mhz)
        if rf_freq_mhz < 0:
            raise ValueError("ADC RF center frequency must be non-negative")

        pll_freq = self.LMX_FREQ_MHZ  # LMX output = tile PLL reference
        nyquist_zone = self._nyquist_zone(rf_freq_mhz, f_s_mhz)

        # Preserve RF spectral orientation through the real-to-complex DDC.
        # Example at Fs=1024 MSPS:
        #   1700 MHz is physical zone 4 (even) -> +1700 MHz NCO
        #   2200 MHz is physical zone 5 (odd)  -> -2200 MHz NCO
        nco_freq_mhz = rf_freq_mhz if nyquist_zone == 2 else -rf_freq_mhz

        mixer = {
            "CoarseMixFreq": xrfdc.COARSE_MIX_BYPASS,
            "EventSource": xrfdc.EVNT_SRC_TILE,
            "FineMixerScale": xrfdc.MIXER_SCALE_1P0,
            "Freq": nco_freq_mhz,
            "MixerMode": xrfdc.MIXER_MODE_R2C,
            "MixerType": xrfdc.MIXER_TYPE_FINE,
            "PhaseOffset": 0.0,
        }

        adc_tile = self.rfdc.adc_tiles[tile]
        # DynamicPLLConfig Source arg (XRFDC_INTERNAL_PLL_CLK = 0x1): use the
        # on-chip PLL to multiply pll_freq up to f_s. The alternative,
        # XRFDC_EXTERNAL_CLK = 0x0, bypasses the PLL and uses the incoming
        # clock directly as the sample clock.
        adc_tile.DynamicPLLConfig(1, pll_freq, f_s_mhz)
        adc_tile.blocks[block].NyquistZone = nyquist_zone
        adc_tile.blocks[block].MixerSettings = mixer
        adc_tile.blocks[block].UpdateEvent(xrfdc.EVENT_MIXER)
        adc_tile.SetupFIFO(True)

    # ADC fabric FIFO interrupt status (16-bit DRP register, write 1 to
    # clear): tile DRP base 0x16000 + tile * 0x4000, block + block * 0x400,
    # ISR at 0x010 (rfdc v12.2 xrfdc_hw.h). Bits: user-data overflow 0x1,
    # underflow 0x2, marginal overflow 0x4, marginal underflow 0x8. Read
    # directly because xrfdc's Python API does not expose GetIntrStatus.
    ADC_FIFO_ISR_MASK = 0xF

    @staticmethod
    def _adc_fifo_isr_offset(tile, block):
        return 0x16000 + tile * 0x4000 + block * 0x400 + 0x010

    def configure_adc_rate(self, tile, f_s_mhz, read_words, clk_div_code, blocks=(0, 1)):
        """Set an ADC tile's sample rate and fabric interface, FIFO left stopped.

        The capture-mode change of the 4.096 GSPS bitstream (PG269: change the
        read words and the fabric clock divider only with the FIFO stopped):
        FIFO off, DynamicPLLConfig to f_s, FabRdVldWords on each block, then
        FabClkOutDiv (code k divides by 2^(k-1) after the tile's fixed /8).
        The caller retunes the mixers and restarts the FIFO
        (``set_adc_nco`` does both).
        """
        adc_tile = self.rfdc.adc_tiles[tile]
        adc_tile.SetupFIFO(False)
        adc_tile.DynamicPLLConfig(1, self.LMX_FREQ_MHZ, float(f_s_mhz))
        for block in blocks:
            adc_tile.blocks[block].FabRdVldWords = int(read_words)
        adc_tile.FabClkOutDiv = int(clk_div_code)

    def adc_rate_readback(self, tile, blocks=(0, 1)):
        adc_tile = self.rfdc.adc_tiles[tile]
        return {
            "fab_clk_div_code": adc_tile.FabClkOutDiv,
            "read_words": {block: adc_tile.blocks[block].FabRdVldWords for block in blocks},
        }

    def clear_adc_fifo_flags(self, tile, blocks=(0, 1)):
        for block in blocks:
            self.rfdc.mmio.write(self._adc_fifo_isr_offset(tile, block), self.ADC_FIFO_ISR_MASK)

    def read_adc_fifo_flags(self, tile, blocks=(0, 1)):
        return {
            block: self.rfdc.mmio.read(self._adc_fifo_isr_offset(tile, block)) & self.ADC_FIFO_ISR_MASK
            for block in blocks
        }

    def set_dac_rate(self, tile, f_s_mhz):
        """Reprogram a DAC tile's sample rate (its FIFO stopped meanwhile).

        The fabric clock divider is left as built, so the tile's fabric
        clock scales with the rate (30.72 MHz at 3932.16 MSPS). Each tile has
        its own PLL: the ADC tiles are not touched.
        """
        dac_tile = self.rfdc.dac_tiles[tile]
        dac_tile.SetupFIFO(False)
        dac_tile.DynamicPLLConfig(1, self.LMX_FREQ_MHZ, float(f_s_mhz))
        dac_tile.SetupFIFO(True)

    def set_dac_nco(self, f_c_mhz, f_s_mhz, tile, block):
        """Configure an RF-DAC fine mixer to up-convert complex I/Q to ``f_c_mhz``.

        On the RF-DAC the NyquistZone setting selects the analog output mode
        (PG269, RF-DAC Nyquist Zone Operation): 1 is normal mode, 2 is
        mix-mode. It is chosen for the strongest output at the carrier (see
        ``_dac_nyquist_setting``), not by zone parity as on the ADC.

        The NCO sign follows the setting actually written, so a positive
        baseband offset lands above the carrier (RF = f_c + offset):

            NyquistZone 1 -> negative NCO
            NyquistZone 2 -> positive NCO

        In zones 1 and 2 this is the same as before the mode rule changed.
        The carrier itself (a DC baseband input) lands on f_c either way.
        """
        f_c_mhz = float(f_c_mhz)
        f_s_mhz = float(f_s_mhz)
        pll_freq = self.LMX_FREQ_MHZ  # LMX output = tile PLL reference
        nyquist_zone = self._dac_nyquist_setting(f_c_mhz, f_s_mhz)
        nco_freq_mhz = f_c_mhz if nyquist_zone == 2 else -f_c_mhz

        mixer = {
            "CoarseMixFreq": xrfdc.COARSE_MIX_BYPASS,
            "EventSource": xrfdc.EVNT_SRC_TILE,
            "FineMixerScale": xrfdc.MIXER_SCALE_1P0,
            "Freq": nco_freq_mhz,
            "MixerMode": xrfdc.MIXER_MODE_C2R,
            "MixerType": xrfdc.MIXER_TYPE_FINE,
            "PhaseOffset": 0.0,
        }

        dac_tile = self.rfdc.dac_tiles[tile]
        # DynamicPLLConfig Source arg (XRFDC_INTERNAL_PLL_CLK = 0x1): use the
        # on-chip PLL to multiply pll_freq up to f_s. The alternative,
        # XRFDC_EXTERNAL_CLK = 0x0, bypasses the PLL and uses the incoming
        # clock directly as the sample clock.
        dac_tile.DynamicPLLConfig(1, pll_freq, f_s_mhz)
        dac_tile.blocks[block].NyquistZone = nyquist_zone
        dac_tile.blocks[block].MixerSettings = mixer
        dac_tile.blocks[block].UpdateEvent(xrfdc.EVENT_MIXER)
        dac_tile.SetupFIFO(True)

    def get_pll_config(self, converter_type, tile):
        """
        Read back the PLL configuration and lock status for a tile.

        Wraps the xrfdc PLLConfig property (populated from XRFdc_GetPLLConfig)
        and the raw PLLLockStatus property (from XRFdc_GetPLLLockStatus:
        XRFDC_PLL_UNLOCKED = 0x1, XRFDC_PLL_LOCKED = 0x2). The raw value is
        returned as-is so the caller compares against the driver's own
        constant rather than relying on a literal here.

        converter_type: "adc" or "dac"
        tile: tile index

        Returns a dict with the reference clock, sample rate, divider values
        the driver chose, the raw lock status, and the sample rate
        reconstructed from the dividers as a consistency check.
        """
        converter_type = converter_type.lower()
        if converter_type == "adc":
            tile_obj = self.rfdc.adc_tiles[tile]
        elif converter_type == "dac":
            tile_obj = self.rfdc.dac_tiles[tile]
        else:
            raise ValueError("converter_type must be 'adc' or 'dac'")

        pll = tile_obj.PLLConfig

        config = {
            "converter_type": converter_type,
            "tile": tile,
            "enabled": pll.get("Enabled"),
            "ref_clk_freq_mhz": pll.get("RefClkFreq"),
            "sample_rate_mhz": pll.get("SampleRate"),
            "ref_clk_divider": pll.get("RefClkDivider"),
            "feedback_divider": pll.get("FeedbackDivider"),
            "output_divider": pll.get("OutputDivider"),
            "pll_lock_status": tile_obj.PLLLockStatus,
        }

        out_div = config["output_divider"]
        if out_div:
            config["calculated_sample_rate_mhz"] = (
                config["ref_clk_freq_mhz"] * config["feedback_divider"] / out_div
            )

        return config

    @staticmethod
    def _dac_nyquist_setting(f_c_mhz, f_s_mhz):
        """
        Return the RF-DAC NyquistZone setting (output mode) for a carrier.

        Normal mode has the zero-order-hold response |sinc(x)|, x = f / Fs,
        with nulls at every multiple of Fs. Mix-mode has
        |sin^2(pi x / 2)| / (pi x / 2), with nulls only at multiples of 2 Fs.
        Their ratio, mix over normal, is |tan(pi x / 2)|, so mix-mode is the
        stronger exactly for x in [0.5, 1.5) modulo 2: physical zones 2 and 3,
        6 and 7, ...; normal mode in zones 1, 4, 5, 8, ...
        """
        if f_s_mhz <= 0:
            raise ValueError("Sample rate must be greater than 0 MHz")
        x = abs(float(f_c_mhz)) / float(f_s_mhz)
        return 2 if 0.5 <= (x % 2.0) < 1.5 else 1

    @staticmethod
    def _nyquist_zone(f_c_mhz, f_s_mhz):
        """
        Return the RFSoC NyquistZone setting for a given carrier.

        f_c_mhz: carrier / NCO center frequency in MHz
        f_s_mhz: ADC sample rate in MHz

        The hardware wants PARITY, not the literal zone:
            odd physical zones (1, 3, 5, ...) -> 1
            even physical zones (2, 4, 6, ...) -> 2
        because only the spectral inversion (which flips on even zones)
        affects calibration and NCO tuning direction.
        """
        half = f_s_mhz / 2.0
        if half <= 0:
            raise ValueError("Sample rate must be greater than 0 MHz")
        physical_zone = int(abs(f_c_mhz) // half) + 1   # 1, 2, 3, 4, ...
        return 1 if (physical_zone % 2 == 1) else 2      # odd -> 1, even -> 2

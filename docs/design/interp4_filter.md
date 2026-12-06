# 4x interpolation filter stage (`interp4_iq`)

The RFDC's DACs run at 4096 MSPS instead of 1024 MSPS. A 4x interpolator
in the FPGA fabric takes the function generator's 64 MSPS I/Q stream up to
256 MSPS, and the RFDC's own 16x interpolation takes it the rest of the
way. The generator is unchanged. The IP lives in
`boards/ip/interp4_iq_1.0/`; its README lists the source files and checks.
It is the transmit counterpart of the
[4x decimation filter stage](decim4_filter.md) and uses the same two AMD
filters in the opposite order. Its measured performance on hardware is in
the [transmit performance report](../testing/tx_performance.md).

## Signal path

```
            fabric                         fabric (interp4_iq)          RFDC (hard)                                DAC
fn gen  ->  64 MSPS I/Q                 -> FIR1a -> FIR2             -> FIR1a, FIR2, FIR3, FIR4, NCO, mix-mode  -> 4096 MSPS -> RF out
            2 samples per 32 MHz clock     64 -> 128 -> 256 MSPS        16x, 256 -> 4096 MSPS
                                           8 samples per 32 MHz clock
```

One `interp4_iq` per DAC channel sits between `function_gen_to_dac_A` or
`_B` and the RFDC's DAC stream input: DAC B (tile 0) on `s00_axis`, DAC A
(tile 2) on `s20_axis`. The 1024 MSPS TX path is gone; there is no TX
mode switch.

## Why 4096 MSPS

The generator stays at 64 MSPS and the total interpolation must be a whole
number, so the DAC rate must be an exact multiple of 64 MSPS that the DAC
tile's PLL can make from the board's 491.52 MHz reference, which is never
changed. The PLL makes Fs = 491.52 x N / M with N a whole number, the
oscillator 491.52 x N between 7863 and 13760 MHz (N = 16..27), and M one of
1, 2, 3, 4, 6, 8, ... (PG269 Table 65; Vivado offers no reference divider
for this). Only N = 25 makes 491.52 x N a multiple of 64, so the
candidates are 12288 / M:

| M | Rate (MSPS) | x 64 | Notes |
|---|---|---|---|
| 1 | 12288 | 192 | above the DAC's 10 GS/s maximum |
| 2 | 6144 | 96 | RFDC 24x; its clock output is 48 MHz, so the 32 MHz stream clock would need an MMCM |
| 3 | **4096** | **64** | **chosen**: RFDC 16x as before, 16 words at 32 MHz, the tile's own clock output |
| 4 | 3072 | 48 | RFDC 12x, MMCM |

8192 MSPS would need M = 1.5 or a reference divider of 3, which the IP
does not offer. Above 7 GS/s the DAC would also need its half-rate IMR
datapath (Vivado limits the full-Nyquist datapath to 7.0 GS/s).

4096 MSPS uses the same oscillator and dividers as the ADCs (12288 / 3).
Each converter tile has its own PLL (PG269: "one PLL per tile", "each tile
has independent clocking"), so the DAC tiles can move to the 3932.16 MSPS
self-test rate (11796.48 / 3) without touching the ADCs.

## Filter design

The fabric filter is AMD's own pair, FIR1a then FIR2, with the PG269 v2.4
Gen 3 coefficients unchanged; they are the same filters the RFDC applies
first in its own interpolation chain. The coefficients are read from the
decimator's model, so both IPs share one transcription.

| Stage | Taps | Rate | Role |
|---|---|---|---|
| FIR1a | 59 | 64 -> 128 MSPS | sets the passband edge and removes the image at 64 MSPS |
| FIR2 | 23 | 128 -> 256 MSPS | removes the image at 128 MSPS |

Both are half-band filters with a centre tap of 0.5. Interpolating by 2
doubles the gain, so in each stage one output phase is just the input
delayed (FIR1a: x[p - 14], FIR2: mid[r - 5]) and only the other phase
needs multipliers: 15 symmetric pairs for FIR1a and 6 for FIR2. The
structure is fully parallel at the 32 MHz tile clock: each clock takes 2
input samples and produces 4 FIR1a outputs and 8 FIR2 outputs.

| Resource, per channel | Use |
|---|---|
| DSP48E2 | 108 (216 for both channels) |
| LUTs | about 580 |
| Registers | about 1,570 |

The arithmetic takes 16-bit input. FIR1a's output is rounded half to even
to 21 bits, keeping 3 fractional bits; its largest possible value is
606,464, below 2^20, so it never saturates. FIR2's output, both phases,
is rounded half to even and saturated to 16 bits, the width of the DAC's
datapath. A steady tone cannot reach saturation, but the abrupt start or
stop of a full-scale tone, or a jump of its offset, rings above full scale
in the filters and clips for a few samples; so can the generator's non-sine
waveforms. On hardware a steady tone at amplitude 8000 left the sticky flag
clear for 10 s after a clear, while TX start, stop and offset changes set
it even at amplitude 7000. Software can read the flag per channel and
should clear it once the TX settings have settled.

The RF-DAC ignores `tvalid` (PG269 p.123): it converts whatever is on the
bus. Before, a stopped generator left its last word there. The
interpolator feeds zeros into its filters for every beat without `tvalid`,
so when TX stops the DAC output is exactly zero from the 16th beat after
the last valid one. The interpolator needs no start flush: it starts from
zero history.

The pipeline is 8 clocks from the input register to the output register.
The filter's group delay is 17.25 input samples (269.5 ns), the same as
the decimator's.

## Predicted response

The plot shows the modelled response of the complete chains against the
output frequency's offset from the NCO: today's (RFDC 16x from 64 to
1024 MSPS) and the new one (fabric 4x, then RFDC 16x to 4096 MSPS). The
upper panel covers up to 2048 MHz; the lower panel is the passband in
milli-dB.

![Interpolation chain response, new vs today](../img/interp4_response.png)

| Figure (model) | New chain | Today's chain |
|---|---|---|
| Passband ripple, +-25.6 MHz | +0.00027 / -0.00029 dB | +0.00052 / -0.00027 dB |
| Worst image of the passband | -90.9 dB (at 118.7 MHz) | -93.4 dB |
| Difference between the two passbands | 0.00025 dB max | |
| Fabric rounding noise (complex, against floating point) | -99.3 dBFS | |

## DAC output bands

At 4096 MSPS the DAC's full-Nyquist datapath gives clean output over 0-0.45
Fs and, with mix-mode, 0.55-0.95 Fs (PG269 Table 60):

| Band | 4096 MSPS | 3932.16 MSPS (self-test) |
|---|---|---|
| First Nyquist zone | 0-1843 MHz | 0-1769 MHz |
| Second Nyquist zone (mix-mode) | 2253-3891 MHz | 2163-3736 MHz |

Software reports in `tx_band` whether the carrier is in one of these
bands. Carriers outside them are still allowed, as for the loopback tests,
where the output is a DAC image. The DAC's own image at Fs - f is not
removed by any digital filter; real transmission needs an external
reconstruction filter.

### Output mode

The DAC's analog output follows one of two responses, chosen per carrier
through the RF-DAC's Nyquist-zone setting (PG269, RF-DAC Nyquist Zone
Operation). With x = f / Fs:

| Mode | Response | Nulls |
|---|---|---|
| Normal (setting 1) | \|sinc(x)\| | every multiple of Fs |
| Mix-mode (setting 2) | \|sin^2(pi x / 2)\| / (pi x / 2) | 0 and every multiple of 2 Fs |

Mix-mode is the stronger of the two by a factor of |tan(pi x / 2)|, so
exactly for x from 0.5 to 1.5 (modulo 2). Software therefore uses mix-mode
for carriers in physical Nyquist zones 2 and 3 and normal mode in zones 1
and 4 (`SDROverlay._dac_nyquist_setting`). At 4096 MSPS that is mix-mode
from 2048 to 6144 MHz. Before this rule the setting followed zone parity
as on the ADC, which put normal mode, and its null at Fs, in zone 3: the
output fell into a null just above Fs and recovered only slowly. The NCO
sign follows the setting actually written, which keeps a positive baseband
offset above the carrier in every zone (checked on hardware at carriers in
all four zones). PG269's clean bands above cover only zones 1 and 2, so
zone 3 output is not covered by its specification.

## Control and status

The interpolators share `axi_gpio_decim` (0xA00E0000) with the
decimators: channel 1 bit 1 clears the decimators' and interpolators'
sticky saturation flags together, and channel 2 bits 8 and 9 read the
interpolators' flags for DAC A and DAC B (bits 0-7 are the decimators').
Both cross with `xpm_cdc_single`.

## Clocks and rates

| Converter | Rate | VCO | Output divider | Stream clock |
|---|---|---|---|---|
| DAC (default) | 4096 MSPS | 491.52 x 25 = 12288 MHz | 3 | 32 MHz |
| DAC (self-test) | 3932.16 MSPS | 491.52 x 24 = 11796.48 MHz | 3 | 30.72 MHz |
| ADC, filtered | 4096 MSPS | 12288 MHz | 3 | 32 MHz |

At 3932.16 MSPS the generator runs at 61.44 MSPS; software scales its
frequency register by 4096 / 3932.16 so the tone stays where it is set,
and the TX offset limit becomes +-30.72 MHz. The DAC's image (Fs - f) then
lands 163.84 MHz from the tone in the 4096 MSPS receiver, outside its
+-32 MHz output, instead of exactly on the tone. No bitstream change is
needed.

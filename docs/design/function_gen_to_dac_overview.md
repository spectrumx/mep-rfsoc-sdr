# function_gen_to_dac Overview

## RFDC DAC Connection Overview

`function_gen_to_dac` is packaged as a Vivado block-design IP that is controlled over AXI4-Lite and produces a 64 MSPS I/Q stream for an RF-DAC. It does not drive the RFDC directly: an `interp4_iq` 4x interpolator ([design](interp4_filter.md)) sits between the generator and each RFDC DAC input.

| Setting | Value |
|---|---|
| DAC tiles/blocks | DAC 0 block 0 (port B), DAC 2 block 0 (port A) |
| Generator output | 64 MSPS I/Q, 2 complex samples per 32 MHz beat (4 words) |
| Fabric interpolation | 4x (`interp4_iq`: FIR1a + FIR2) to 256 MSPS, 8 complex samples per beat (16 words) |
| RFDC interpolation | 16x (FIR1a, FIR2, FIR3, FIR4), 64x in all |
| Samples per AXI4-Stream cycle (RFDC) | 16 |
| Datapath Mode | DUC 0 to Fs/2 (full Nyquist) |
| Mixer Type / Mode | Fine / I/Q -> Real |
| Decoder Mode | SNR Optimized |
| DAC Sampling Rate | 4096 MHz (3932.16 MHz for loopback tests) |
| RFDC reference clock | 491.52 MHz (VCO 12288 MHz, output divider 3) |

Rate and stream implications:

- Generator complex sample rate: `4096 MSPS / 64 = 64 MSPS`.
- Generator stream: 4 signed 16-bit words per beat (2 interleaved I/Q pairs), `m00_axis_tdata` 64 bits, 32 MHz beat clock.
- RFDC stream: 16 words per beat (8 I/Q pairs), 256 bits, the same 32 MHz clock (the DAC tile's clock out, Fs / 128).
- The stream is continuous sample data, not a packet interface. Packet-only ports are intentionally absent: no `tlast`, no `tkeep`, no `tuser`.
- The RF-DAC ignores `tvalid` (PG269 p.123); `interp4_iq` feeds zeros for beats without it, so a stopped generator gives a silent DAC.

## Beat Map

The word order is `I0, Q0, I1, Q1`. Each word is a signed two's-complement RF-DAC word. RF-DAC 14-bit sample values are saturated to `[-8192,+8191]`, then MSB-aligned into the 16-bit stream word by shifting left two bits.

```text
8-byte RFDC DAC AXI4-Stream beat map

One 64-bit m00_axis beat = 8 bytes = 4 signed 16-bit words = 2 interleaved I/Q samples

Beat   Stream bytes   B0      B1       B2      B3       B4      B5       B6      B7
----   ------------   ------  -------  ------  -------  ------  -------  ------  -------
  0      0..7         I0[7:0] I0[15:8] Q0[7:0] Q0[15:8] I1[7:0] I1[15:8] Q1[7:0] Q1[15:8]
  1      8..15        I2[7:0] I2[15:8] Q2[7:0] Q2[15:8] I3[7:0] I3[15:8] Q3[7:0] Q3[15:8]
  2     16..23        I4[7:0] I4[15:8] Q4[7:0] Q4[15:8] I5[7:0] I5[15:8] Q5[7:0] Q5[15:8]

Legend:
  I* = 16-bit in-phase word for complex sample *
  Q* = 16-bit quadrature word for complex sample *
  Each 16-bit word is little-endian within its word lane.
```

Representative RF-DAC word values:

- Maximum positive RF-DAC code: `+8191 -> 16'h7ffc`
- Positive one: `+1 -> 16'h0004`
- Zero: `0 -> 16'h0000`
- Negative one: `-1 -> 16'hfffc`
- Minimum negative RF-DAC code: `-8192 -> 16'h8000`

## HDL Structure

The top-level module is `hdl/function_gen_to_dac.v`.

Interfaces:

- `S00_AXI`: 32-bit AXI4-Lite slave register interface.
- `M00_AXIS`: AXI4-Stream master intended to feed the RFDC DAC-side stream path.

Stream constants:

- `C_M00_AXIS_TDATA_WIDTH = 64`
- `WORDS_PER_BEAT = 4`
- `COMPLEX_SAMPLES_PER_BEAT = 2`
- `LOGICAL_SAMPLE_RATE = 64000000`
- `m00_axis_aclk` package frequency metadata: `32000000`

The HDL instantiates two `lut_waveform_gen` lanes. The second lane advances by one logical complex-sample phase offset so each accepted AXIS beat carries two consecutive I/Q samples. Sine/cosine and DC modes use the same `I0,Q0,I1,Q1` packing.

## Register Map

The registers use conventional 32-bit word-aligned byte offsets.

| Offset | Register | Use |
|---:|---|---|
| `0x00` | `WAVEFORM_TYPE` | `0` zero output, `1` sine/cosine, `2` DC I/Q. Other values produce zero output. |
| `0x04` | `FREQUENCY` | Output frequency in Hz for sine/cosine mode. |
| `0x08` | `AMPLITUDE` | Q15 amplitude scale. `0x0000` mutes waveform component, `0x7FFF` is near full scale. |
| `0x0C` | `PHASE` | 32-bit phase offset in phase-accumulator units. |
| `0x10` | `OFFSET` | Signed 14-bit RF-DAC code in bits `[13:0]`; used as I in DC mode, with Q set to zero. |
| `0x14` | `ENABLE` | Bit 0 enables stream output. |

Configuration registers are written in `s00_axi_aclk` and transferred to the DAC clock domain with a request/acknowledge CDC bundle. One transfer is in flight at a time. Writes that arrive while a transfer is pending, including one in the same cycle, are collected and sent as the next transfer, so no write is lost.

## Package Metadata

The IP package exports:

- VLNV: `user.org:user:function_gen_to_dac:1.0`
- AXI4-Lite interface: `S00_AXI`
- RFDC-facing stream interface: `M00_AXIS`
- `M00_AXIS` physical ports: `m00_axis_tdata[63:0]`, `m00_axis_tvalid`, `m00_axis_tready`
- `M00_AXIS` metadata: `TDATA_NUM_BYTES = 8`, no packet-only ports
- `M00_AXIS_CLK.FREQ_HZ = 32000000`
- Fixed model parameter `C_M00_AXIS_TDATA_WIDTH = 64`

## Verification

The generator's simulations and IP package check are described in its
[README](../../boards/ip/function_gen_to_dac/README.md#verification).

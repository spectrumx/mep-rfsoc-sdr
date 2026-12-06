# Documentation

Two documents track the state of the project as a whole and sit at the top
level. The rest are grouped by purpose: interface documents describe how to
control the board and what it sends, design documents explain how parts of
the FPGA image and software work, and testing documents give measured
results. Plots shared by several documents are in `img/`.

## Project status

| Document | Summary |
|---|---|
| [Known bugs](known_bugs.md) | Open problems and design limits found in testing, each with its symptom, measurement, cause and workaround. |
| [Recommended features](recommended_features.md) | Improvements worth making that no current plan requires, each with its gain, cost and how to check it. |

## Interface

| Document | Summary |
|---|---|
| [Control service ICD](interface/start_capture_icd.md) | The MQTT interface of the board's control service: topics, commands, status telemetry, capture modes, sample labels, and the 10G interface's addresses. |
| [Direct control](interface/direct-control.md) | Controlling the board without MQTT: the interactive TUI, the JSON-lines agent mode and batch test plans. |

## Design

| Document | Summary |
|---|---|
| [4x decimation filter stage](design/decim4_filter.md) | The `decim4_iq` filter and the two capture modes: signal path, filter coefficients and structure, start flush and latency, predicted response, control registers, sample labels and converter clocks. |
| [DAC test-tone generator](design/function_gen_to_dac_overview.md) | The `function_gen_to_dac` IP that drives the DACs: its RFDC connection, sample beat map, HDL structure and register map. |
| [4x interpolation filter stage](design/interp4_filter.md) | The `interp4_iq` filter that feeds the 4096 MSPS DACs from the 64 MSPS generator: signal path, why 4096 MSPS, filter structure, predicted response, output bands, status bits and DAC clocks. |

## Testing

| Document | Summary |
|---|---|
| [Receive performance](testing/rx_performance.md) | Measured performance from 100 MHz to 7 GHz in both capture modes, from a dense overnight run: gain, noise figure, mirror and spurs, ADC fold images, tuning limits, leakage maps, interleaving spurs, and loopback through the board's own DAC. Includes an introduction to the board and a glossary of terms. |
| [Transmit performance](testing/tx_performance.md) | Measured DAC output after the move from 1024 to 4096 MSPS, against the image before: output level and bands, DAC images, interpolation images, harmonics, idle output, close-in spectrum, and loopback through the receiver to 7 GHz. |
| [Filter stage test results](testing/decim4_filter_tests.md) | Verification of the decimation filter (model, simulation, formal proofs) and its hardware tests, with the board's DAC in loopback and with an independent signal generator. |

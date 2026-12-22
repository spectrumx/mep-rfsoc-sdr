# MEP RFSoC 4x2 SDR documentation

This documentation describes the MEP RFSoC 4x2 software-defined radio FPGA image. 
The image and its control software turn the RFSoC 4x2 development board
into a radio with four receive channels and two transmit channels. At the
heart of the board is an AMD Zynq UltraScale+ RFSoC, a single chip that
combines three kinds of hardware: RF data converters (the RFDC), FPGA
fabric and an Arm processor. The converters digitize radio signals
directly, without the analog mixing stages of a conventional receiver. The
fabric beside them on the chip filters each channel and streams the samples
to a host computer over 10 Gigabit Ethernet, while Python software on the
chip's Arm processor configures the hardware and answers commands. The
[project README](../README.md) explains how to set up the board; this page
is the starting point for everything else.

## How the system works

The diagram follows the signals through the RFSoC chip. The boxes outside
it are the board's connectors, in the order they sit on the board: the RF
connectors on its left edge, the network ports on its right. Solid lines
carry samples and packets; the dotted line carries control. The board's
clock and PPS inputs are left out; see Timing below.

```mermaid
flowchart LR
    %% Each row is a separate chain, declared top to bottom in the order of
    %% the board's connectors; with no links between rows, the layout keeps
    %% that order. An outer box around everything would reorder the rows.
    dacp["DAC A<br/>DAC B"]
    adcp["ADC A<br/>ADC B<br/>ADC C<br/>ADC D"]
    subgraph chip["RFSoC chip"]
        dac["RF DACs<br/>4096 MSPS"]
        interp["interp4_iq<br/>4x interpolation"]
        fgen["function_gen_to_dac<br/>test tone, 64 MSPS"]
        arm["Arm processor<br/>Python control software"]
        adc["RF ADCs<br/>4096 MSPS"]
        decim["decim4_iq<br/>4x decimation"]
        stream["adc_to_udp_stream<br/>UDP packets with<br/>PPS timestamps"]
        arp["arp_icmp_handler<br/>ARP and ping"]
        eth["10G Ethernet"]
    end
    gbe["1GbE"]
    qsfp["QSFP28<br/>10 GbE"]

    dacp --- dac
    dac <-- "256 MSPS" --> interp
    interp <--> fgen
    fgen ~~~ arm
    arm -. "control" .- gbe
    adcp --- adc
    adc -- "256 MSPS" --> decim
    decim -- "64 MSPS" --> stream
    stream --> eth
    arp --> eth
    eth --- qsfp
    %% Links 1 and 2 keep only their left arrowhead, so the transmit path
    %% points from the generator toward the DACs
    linkStyle 1,2 marker-end:none
```

- **Receive.** In the default filtered capture mode each ADC samples at
  4096 MSPS, and the converters' own decimation filters and the
  `decim4_iq` stage in the fabric bring each channel down to a 64 MSPS I/Q
  stream. The direct capture mode instead runs the ADCs at 1024 MSPS and
  passes the converters' output straight through, at the same 64 MSPS. `adc_to_udp_stream` packs
  each channel's samples into UDP packets whose header carries the sample
  time, frequency and sample rate; capture starts immediately or on a PPS
  edge.
- **Network.** The packets leave through the QSFP port on the 10G link.
  `arp_icmp_handler`
  answers ARP and ping for the board's address and finds the destination
  host's MAC address by ARP, so nothing is sent until the host answers.
- **Transmit.** `function_gen_to_dac` makes a test tone or DC level at
  64 MSPS; `interp4_iq` and the converters' own interpolation filters
  raise it to the DACs' 4096 MSPS.
- **Timing.** A PPS input timestamps the samples, and `pps_sync_ctrl` can
  release both ADC tiles on the same PPS edge so that their channels line
  up.
- **Control.** A service on the Arm processor takes commands and reports
  status over MQTT, through the 1GbE port. `rfsoc_control`, also on the
  processor, controls the hardware directly instead, from a terminal UI, a
  JSON-lines agent mode or a batch test plan.

## Where to start

| If you want to | Read |
|---|---|
| Set up the board and receive data | The [project README](../README.md): equipment, installation, receiving data |
| Control the board from another program | The [control service ICD](interface/mqtt_control_interface.md), or [direct control](interface/direct_control_interface.md) without MQTT |
| Learn what the board can measure and transmit | [Receive performance](testing/rx_performance.md) (it starts with an introduction to the board and ends with a glossary), then [transmit performance](testing/tx_performance.md) |
| Understand part of the FPGA design | The [design documents](#design) and the [IP core](#ip-cores) READMEs |
| Change and rebuild the FPGA design | The [Vivado build guide](../README.md#vivado-build-guide), [IP checks](../boards/ip/README.md#ip-checks) and the [design rule exceptions](../boards/RFSoC4x2/mep-sdr/design_rule_exceptions.md) |
| Add a new IP core | The [IP template](../boards/ip/README.md#ip-template): folder layout, HDL and README conventions, check scripts, and the steps to add a core |
| Know what is broken or worth adding | [Known bugs](known_bugs.md) and [recommended features](recommended_features.md) |

## Interface

How to control the board, and what it reports and sends.

| Document | Summary |
|---|---|
| [Control service ICD](interface/mqtt_control_interface.md) | The MQTT interface of the board's control service: topics, commands, status telemetry, capture modes, sample labels, and the 10G interface's addresses. |
| [Direct control](interface/direct_control_interface.md) | Controlling the board without MQTT: the interactive TUI, the JSON-lines agent mode and batch test plans. |
| [MEP ansible deployment](interface/mep_ansible_deployment.md) | What the MEP ansible playbooks must provide to install and run this package: the wheel and its bitstream, the service link, board access, and the capture host's network ports. |

## Design

How the signal-processing parts of the FPGA image work, and why they were
built that way.

| Document | Summary |
|---|---|
| [4x decimation filter stage](design/decim4_filter.md) | The `decim4_iq` filter and the two capture modes: signal path, filter coefficients and structure, start flush and latency, predicted response, control registers, sample labels and converter clocks. |
| [4x interpolation filter stage](design/interp4_filter.md) | The `interp4_iq` filter that feeds the 4096 MSPS DACs from the 64 MSPS generator: signal path, why 4096 MSPS, filter structure, predicted response, output bands, status bits and DAC clocks. |
| [DAC test-tone generator](design/function_gen_to_dac_overview.md) | The `function_gen_to_dac` IP that drives the DACs: its RFDC connection, sample beat map, HDL structure and register map. |

### IP cores

The custom FPGA blocks, in `boards/ip/`. Each README describes the block's
interfaces, registers and files, and how it is verified.
[Custom IP cores](../boards/ip/README.md) describes the layout and conventions
every block follows, and runs every block's simulations, formal proofs and
package checks with one command.

| IP | Summary |
|---|---|
| [adc_to_udp_stream](../boards/ip/adc_to_udp_stream/README.md) | ADC samples to UDP packets on the 10G link, one per ADC channel; capture start, PPS timing, packet header, errata. |
| [arp_icmp_handler](../boards/ip/arp_icmp_handler/README.md) | Answers ARP and ping for the streams' address and resolves the destination MAC by ARP. |
| [decim4_iq](../boards/ip/decim4_iq/README.md) | 4x I/Q decimator after the RFDC ADCs, with a direct-mode bypass. |
| [function_gen_to_dac](../boards/ip/function_gen_to_dac/README.md) | Test-tone and DC generator that drives the DACs. |
| [interp4_iq](../boards/ip/interp4_iq/README.md) | 4x I/Q interpolator before the RFDC DACs. |
| [pps_sync_ctrl](../boards/ip/pps_sync_ctrl/README.md) | Releases both RFDC ADC tiles on the same PPS edge. |

## Testing and verification

Measured results from the hardware, and how the design is checked before
it reaches the hardware.

| Document | Summary |
|---|---|
| [Receive performance](testing/rx_performance.md) | Measured performance from 100 MHz to 7 GHz in both capture modes, from a dense overnight run: gain, noise figure, mirror and spurs, ADC fold images, tuning limits, leakage maps, interleaving spurs, and loopback through the board's own DAC. Includes an introduction to the board and a glossary of terms. |
| [Transmit performance](testing/tx_performance.md) | Measured DAC output after the move from 1024 to 4096 MSPS, against the image before: output level and bands, DAC images, interpolation images, harmonics, idle output, close-in spectrum, and loopback through the receiver to 7 GHz. |
| [Filter stage test results](testing/decim4_filter_tests.md) | Verification of the decimation filter (model, simulation, formal proofs) and its hardware tests, with the board's DAC in loopback and with an independent signal generator. |
| [PPS timing performance](testing/pps_performance.md) | Where the PPS edge falls in the labelled stream in both capture modes, start-to-start repeatability, alignment between the ADC tiles, PPS counting, and the effect of the 10 MHz reference. |
| [IP checks](../boards/ip/README.md#ip-checks) | Running the IP cores' simulations, formal proofs and package checks, alone or all together, and reading their results. |
| [Design rule exceptions](../boards/RFSoC4x2/mep-sdr/design_rule_exceptions.md) | The rows a full build's methodology, DRC, CDC and MTBF reports are expected to contain: the accepted ones with their reasons, and the counts of the open ones, which are known bugs. A new rule or a higher count stands out. |

## Project status

| Document | Summary |
|---|---|
| [Known bugs](known_bugs.md) | Open problems and design limits found in testing, each with its symptom, measurement, cause and workaround. |
| [Recommended features](recommended_features.md) | Improvements worth making, each with its gain, cost and how to check it. |

## About these pages

Documents are grouped by purpose in `interface/`, `design/` and
`testing/`; plots shared by several documents are in `img/`. Each IP core's
README lives next to its HDL in `boards/ip/`. Every page is reachable from
this one: when you add a document, link it from the section it belongs to.

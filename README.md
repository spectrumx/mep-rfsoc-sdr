# SpectrumX MEP RFSoC 4x2 SDR
This repository contains a PYNQ overlay which provides SDR functionality for the [RFSoC 4x2 Development Board](https://www.rfsoc-pynq.io) for the SpectrumX Mobile Experiment Platform (MEP) project. SpectrumX is a nexus for innovation in spectrum research, education, and national-level partnerships. More information can be found on the SpectrumX [website](https://www.spectrumx.org/).

The SDR overlay provides flexible software-controlled transmit and receive capability for the RFSoC 4x2 board. Data is transferred to and from the board to a PC over a 10Gbps SFP+ connection, using the QSFP28 connector and a Quad to Single SFP adapter.

The full documentation, including the control interface, the design of the signal-processing blocks, and the receive and transmit test reports, is indexed in [docs/README.md](docs/README.md).

## Contents

- [Required Equipment](#required-equipment)
- [RFSoC 4x2 Installation Guide](#rfsoc-4x2-installation-guide)
- [Receiving Data](#receiving-data)
- [Vivado build guide](#vivado-build-guide)
- [Documentation](docs/README.md)

## Required Equipment

- RFSoC 4x2 Development Board
- Intel 10GbE x520 SFP NIC (Or compatible alternative)
- QSFP to SFP+ Adapter
- SFP+ Direct Attach Cable (Or equivalent)
- PC with 10GbE capable NIC installed

## RFSoC 4x2 Installation Guide

Clone this repository on the RFSoC 4x2. **Important**: This repository uses Git submodules for external dependencies, so you must initialize them:

```bash
git clone --recursive https://github.com/spectrumx/mep-rfsoc-sdr.git
cd mep-rfsoc-sdr
```

Then build and install the package:
```bash
sudo `which python` -m pip install --upgrade pip build
sudo `which python` -m build
sudo `which python` -m pip install . -v
```

Finally, link and enable the service so that it runs on boot:
```bash
sudo ln -sf `python -c 'import importlib.resources; print(importlib.resources.files("mep_rfsoc_sdr") / "systemd" / "mep-rfsoc-sdr.service")'` /etc/systemd/system/mep-rfsoc-sdr.service
sudo systemctl daemon-reload
sudo systemctl enable mep-rfsoc-sdr
```

The bitstream and hardware description files are not included in the repo by default. The build hook fetches the official files from the release page at: https://github.com/spectrumx/mep-rfsoc-sdr/releases into `dist/bitstream-v{version}` and includes those files in the installed package. To override the official files, manually place `sdr_bitstream.bit` and `sdr_bitstream.hwh` in `src/bitstream`, then rerun the build and install commands above. The build hook will copy those user-provided files into `dist/bitstream-v{version}` and include them in the installed package.

## Receiving Data

The SDR image streams captured RF data over a UDP connection. I/Q data is sent in interleaved packets with a header providing timing and frequency information. Telemetry and commands are optionally sent over MQTT. This data stream can be received and parsed by utilties in the [mep-examples](https://github.com/spectrumx/mep-examples) repository.

To launch the UDP streaming script on the RFSoC 4x2, run:

```bash
sudo -E `which python` -m mep_rfsoc_sdr.start_capture_rx
```

The script configures the RFSoC overlay, tunes the ADC NCO, starts UDP streaming, and optionally enables a DAC transmit tone from the function-generator IP. If MQTT control is not available, command line flags can be used to set the default configuration:

Command line options:

| Option | Default | Description |
| --- | --- | --- |
| `-f`, `--freq` | `1090` | ADC IF/NCO frequency in MHz. |
| `-c`, `--channels` | `A` | ADC capture channels to stream. Valid channels are `A`, `B`, `C`, and `D`. |
| `-r`, `--reset` | disabled | Load and configure the overlay, but leave ADC capture held in reset. |
| `-i`, `--internal_clock` | external ref | Use the internal clock configuration instead of an external reference. |
| `--tx-channel` | `A` | DAC output channel for the TX tone: `A`, `B`, `A,B`, or `None`. |
| `--tx-center-freq` | unset | RFDC DAC mixer/NCO center frequency in MHz for selected TX channel(s). |
| `--tx-offset-freq` | unset | Function-generator baseband offset frequency in MHz. If TX is otherwise requested, defaults to `0`. Must be less than `32 MHz` in magnitude. |
| `--tx-amplitude` | `8191` | TX waveform peak amplitude in signed 14-bit DAC bins, `0..8191`. |
| `--pps-sync` | disabled | Start with the PPS sync controller (both RFDC tiles released on the next PPS) instead of the legacy next-PPS gate; external clock only. |
| `--src-ip` | bitstream default (`192.168.4.99`) | IPv4 address of the 10G interface (stream source, ARP and ping). |
| `--dst-ip` | bitstream default (`192.168.4.1`) | IPv4 address the UDP streams are sent to; must be on the interface's subnet. Its MAC is found by ARP. |
| `--arp-timeout` | `3` | Seconds a capture start waits for the destination to answer ARP. At startup, an unanswered destination leaves capture held in reset (the service stays up). |
| `-l`, `--log-level` | `INFO` | Python logging level. |

The streams go to the destination host's own MAC, which the FPGA finds by
ARP; nothing is sent until the destination answers, and nothing is ever sent
to the broadcast address. The capture host must own the destination IP on
its 10G interface. Both IPs can also be changed over MQTT (`set src_ip`,
`set dst_ip`); see [the ICD](docs/interface/mqtt_control_interface.md).

For direct control on the Zynq without MQTT, including the interactive TUI,
IPython handoff, NDJSON agent protocol, and JSON batch plans, see
[Direct RFSoC Control](docs/interface/direct_control_interface.md).

## Vivado build guide

The build scripts expect Vivado 2024.1 and a license for the XXV_Ethernet core. Source the Vivado environment script, the path will depend on the installation:

```bash
source /tools/Xilinx/Vivado/2024.1/settings64.sh
```

Initialize and build the Vivado project:

```bash
cd boards/RFSoC4x2/mep-sdr
make build
```

`make build` removes any existing project and build results (`make clean`),
then runs `./init_design.bash --build`, which creates the project and runs
synthesis, implementation and bitstream generation. Running
`./init_design.bash --build` directly does the same, but asks before removing
an existing project. The bitstream is written to
`mep-sdr.runs/impl_1/block_design_wrapper.bit`, and the timing, CDC, MTBF,
methodology and DRC reports to `mep-sdr.runs/impl_1/post_route_reports/`;
compare them with the
[design rule exceptions](boards/RFSoC4x2/mep-sdr/design_rule_exceptions.md).
`make help` lists the other targets.

The 10G interface's MAC is fixed in the image (default `02:4d:45:50:00:01`), and
the interface and destination IPv4 addresses get their reset values from the
build (defaults `192.168.4.99` and `192.168.4.1`). Override them when the
project is created; every board on one LAN needs its own MAC:

```bash
make build ETH_MAC=02:4d:45:50:00:02 ETH_IP=192.168.4.98 ETH_DST_IP=192.168.4.1
# or, with the script:
MEP_ETH_MAC=02:4d:45:50:00:02 MEP_ETH_IP=192.168.4.98 ./init_design.bash --build
```

The defaults and the checks (unicast MAC, valid host addresses) are in
`boards/RFSoC4x2/mep-sdr/eth_addr.tcl`; the values used are printed in the
build log and readable from the `arp_icmp_handler_0` registers.

To only create the project, run `make project` (or `./init_design.bash`
without `--build`). This creates the Vivado project and instantiates the block
design, which can then be opened in Vivado:

```bash
vivado mep-sdr.xpr
```

`make clean` removes the project and its build results.

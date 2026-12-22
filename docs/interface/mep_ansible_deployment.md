# MEP ansible deployment

On an MEP system, the board's control software is installed and the capture
host's network is set up by the MEP ansible playbooks (`spectrumx/ansible`),
not by the steps in the [README](../../README.md). This page lists what those
playbooks must provide for this package to run, compares that with what the
playbooks do, and gives the effect of each difference.

The MQTT interface the playbooks' services use is described in the
[control service ICD](mqtt_control_interface.md); installing by hand is
covered in the README.

## Summary

| Requirement | What the playbooks do | Effect |
|---|---|---|
| Install a wheel that contains this release's bitstream and unit file | `rfsoc.yml` installs a fixed release wheel by URL (`v0.1.3`) | The board runs the pinned release's bitstream and software, whatever was installed before |
| Link the unit file from the installed package's real path | `rfsoc.yml` links `.../python3.10/site-packages/...` | On PYNQ 4 (Python 3.12) the link points at a missing file and the service does not start |
| Log into the board with the inventory's key | `rfsoc.yml` connects as the account running ansible, with no `become`; no playbook installs that key on the board | On a newly imaged board the play is unreachable, and `ignore_unreachable` skips it without an error |
| Name the capture host's 10G port `en2` | `host.yml` installs a udev rule that matches one PCI address | On a host whose 10G NIC is at another address, the port keeps its kernel name, the `en2` profile never activates, and the board has no 10G link |
| Control and 10G network profiles | `RFSoC Control` (`en1`) and `RFSoC High Speed` (`en2`) profiles | Match this package's defaults (below) |

## Board image

The package runs on the RFSoC 4x2 PYNQ images 3.0.1, 3.1.1 and 4.0.0. Two
paths differ between them:

| | PYNQ 3.x | PYNQ 4.0 |
|---|---|---|
| Python in `pynq-venv` | 3.10 | 3.12 |
| Package location | `/usr/local/share/pynq-venv/lib/python3.10/site-packages/mep_rfsoc_sdr` | `/usr/local/share/pynq-venv/lib/python3.12/site-packages/mep_rfsoc_sdr` |
| XRT (`XILINX_XRT`) | `/usr` | `/opt/xilinx/xrt` (set by `/etc/profile.d/xrt_setup.sh`) |

The unit file sets `XILINX_XRT=/usr` and then sources the image's
`/etc/profile.d/xrt_setup.sh` when it exists, so the same unit starts on both.
Releases up to and including `v0.1.3` hard-code `/usr`; on PYNQ 4 their
service exits at start-up with `No such library '/usr/lib/libxrt_core.so.2'`
and systemd restarts it every 10 s.

`/usr/bin/python` links to `python3` on both images, so the inventory's
`ansible_python_interpreter=/usr/bin/python` works on either. The image's
host name is `pynq` on both, which the capture host's DHCP reservation
matches.

## Installing the package

- **Wheel and bitstream.** The wheel carries the bitstream and hardware
  description (`mep_rfsoc_sdr/bitstream/sdr_bitstream.{bit,hwh}`), chosen when
  the wheel is built (see the README). Installing a release wheel by URL
  therefore also selects that release's FPGA image. The version string comes
  from the latest git tag, so a wheel built from an untagged commit has the
  previous release's number plus a `+g<hash>` suffix.
- **Dependencies.** `rfsoc.yml` installs with `--no-deps` and adds `paho-mqtt`
  itself. `pynq` and `ipython` are part of every supported image. `textual`,
  which only the `rfsoc_control` TUI uses, is not: without it the MQTT service
  and `rfsoc_control`'s agent and batch modes run normally, and the TUI exits
  with an error naming the missing package.
- **Unit link.** The unit file is installed inside the package
  (`mep_rfsoc_sdr/systemd/mep-rfsoc-sdr.service`) and has to be linked to
  `/etc/systemd/system/mep-rfsoc-sdr.service`, then enabled. The link source
  must be the package's real location on the image in use (table above), for
  example as printed by the README's command:

  ```bash
  /usr/local/share/pynq-venv/bin/python -c 'import importlib.resources; print(importlib.resources.files("mep_rfsoc_sdr") / "systemd" / "mep-rfsoc-sdr.service")'
  ```

  [KB-9](../known_bugs.md#kb-9-the-systemd-unit-is-linked-in-by-hand-and-points-into-a-venv)
  describes the limits of a hand-made link.

## Access to the board

`rfsoc.yml` targets the inventory's `[rfsoc]` group over SSH, with the
inventory's private key, as the account that runs ansible on the capture
host, and without `become`. The matching public key must be in that account's
`authorized_keys` on the board. A newly imaged board has no keys installed,
and no playbook adds them, so the key has to be installed by hand after each
re-image. The play sets `ignore_unreachable: true`, so a missing key shows up
only as an unchanged board.

## Capture host network

| Port | Profile | Addresses | Used for |
|---|---|---|---|
| `en1` | `RFSoC Control` | `192.168.20.1/24`, shared (DHCP), with a reservation for host name `pynq` | Board management (SSH) and MQTT: the service connects to the broker at `192.168.20.1` |
| `en2` | `RFSoC High Speed` | `192.168.4.1/24`, MTU 9000 | UDP sample streams: the bitstream's default destination is `192.168.4.1`, and its source is `192.168.4.99` |

The ports are named by a udev rule that matches each NIC's PCI address. When
the rule does not match the host's 10G NIC, the port keeps its kernel name
(`ethN`), and NetworkManager does not activate `RFSoC High Speed`. Renaming
the port by hand needs it down first, and it stays down until brought up
again: `nmcli dev status` shows `en2` as `unavailable`. With the host port
down, the board's 10G core reports no receive link, ARP for the destination
never resolves, and capture starts are refused after 3 s with the reason in
`network.last_error` (see the ICD). Bringing the port up
(`ip link set en2 up`) lets NetworkManager activate the profile.

Each stream's UDP port is fixed in the bitstream (`CONFIG.UDP_PORT` in
`boards/RFSoC4x2/mep-sdr/block_design.tcl`), with the same source and
destination port. The recorder on the capture host listens on the same
ports:

| Channel | UDP port |
|---|---|
| A | 60134 |
| B | 60133 |
| C | 60132 |
| D | 60131 |

The packet and header format is in the
[adc_to_udp_stream README](../../boards/ip/adc_to_udp_stream/README.md).

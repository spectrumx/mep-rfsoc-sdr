# Known bugs

Open problems found on hardware, accepted design limits found in
simulation, and test-setup limitations, that are not fixed in this branch. Each entry gives the symptom,
how it was measured, what is known about the cause, and the workaround.
IP-level errata for `adc_to_udp_stream` are in the Errata section of its
[README](../boards/ip/adc_to_udp_stream/README.md#errata).

KB-6, KB-8 and KB-9 are packaging and install issues, all low severity. Two
deliberate properties of the install flow are not tracked here: the build
hook fetching the bitstream over the network (boards are always
provisioned in a lab with internet access), and the un-pinned `pynq>=2.7`
requirement (the PYNQ image on these boards is controlled by hand).

## Summary

The bugs are listed below from most to least severe. High severity means
captured data can be wrong in normal use without an obvious sign; medium
means data is wrong in a known, limited way that a receiver can work
around; low means the problem affects installation, packaging or an
unlikely configuration rather than captured data.

| Bug | Severity | Summary |
|---|---|---|
| [KB-1](#kb-1-synced-starts-can-skew-adc-tiles-0-and-2-by-one-clock) | High | Synced starts can skew ADC tiles 0 and 2 by one clock (2 samples), in about 11% of starts; cause not confirmed. |
| [KB-4](#kb-4-the-first-packet-of-a-pps-aligned-start-begins-with-2-zero-and-14-stale-samples) | Medium | The first packet of a PPS-aligned start begins with 2 zero samples, and in direct mode 14 stale ones; every start. |
| [KB-3](#kb-3-start-timestamps-are-one-second-high-if-the-pps-edge-is-not-on-the-system-second) | Medium | Start timestamps are one second high if the PPS edge is not on the system second; seen on the test bench, not expected when deployed. |
| [KB-11](#kb-11-the-dac-b-to-adc-c-loopback-tone-can-vanish-for-minutes-with-no-error) | Medium | The loopback tone can vanish from the receiver for minutes with no error; seen twice in self-tests, cause unknown; the test runners now detect it. |
| [KB-13](#kb-13-the-adc_to_udp_stream-ping-pong-select-crosses-clock-domains-without-a-synchronizer) | Medium | The `adc_to_udp_stream` ping-pong select crosses clock domains without a synchronizer; latent, never seen to fail. |
| [KB-8](#kb-8-a-stale-distbitstream-vversion-cache-can-be-packaged-and-nothing-clears-it) | Low | A stale bitstream cache in `dist/` can be packaged, and nothing clears it. |
| [KB-9](#kb-9-the-systemd-unit-is-linked-in-by-hand-and-points-into-a-venv) | Low | The systemd unit is linked in by hand and points into a virtual environment. |
| [KB-6](#kb-6-installed-wheels-have-no-mep_rfsoc_sdr__version__) | Low | Installed wheels have no `mep_rfsoc_sdr.__version__`. |
| [KB-12](#kb-12-the-radio-headers-samples_per_adc_clock-field-is-always-0) | Low | The radio header's `samples_per_adc_clock` field is always 0 instead of 2. |
| [KB-14](#kb-14-the-packet-builder-reads-six-axi-written-header-fields-without-a-synchronizer) | Low | Six AXI-written header fields reach the packet builder without a synchronizer; a retune while streaming can mislabel one packet. |
| [KB-15](#kb-15-the-pps-start-path-uses-a-synchronizer-on-the-wrong-clock-and-a-single-flop-input) | Low | The PPS start path uses a synchronizer on the wrong clock and a single-flop PPS input. |
| [KB-16](#kb-16-clock-and-timing-constraint-warnings-in-the-board-design) | Low | Clock and timing-constraint warnings in every build; timing is met. |

## KB-1: synced starts can skew ADC tiles 0 and 2 by one clock

| | |
|---|---|
| Affects | `capture_synced_pps` (and legacy `capture_next_pps`, more often) |
| Streams | A/B (ADC tile 2) versus C/D (ADC tile 0) |
| Size | exactly one ADC fabric clock (2 samples at 64 MS/s, 31.25 ns) |
| Rate | synced: 0-44% of starts depending on the PLL lock, 11% overall; legacy: about 30% |
| Severity | high |
| Status | open; cause not confirmed |

### Symptom

After a synced start, the samples of a tile-2 stream and a tile-0 stream that
carry the same `sample_idx` are sometimes one ADC clock apart. The headers do
not show it: the start latency (first-sample clock minus the latched PPS clock)
is 11 clocks on all four streams on every synced start.

### Measurement (hardware test HW9, 2026-12-01)

Both DACs transmitted the same tone continuously (TX never restarted), DAC A
into a tile-2 ADC and DAC B into a tile-0 ADC. For each of 20 starts, the tone
phase difference between the two streams was measured over packets with equal
`sample_idx`. A fixed DAC or cable offset is constant across starts; a change
between starts comes from the receive side. Two tone offsets separate a sample
shift (phase change proportional to the tone frequency) from an NCO phase
change (the same at both).

| Pair | Mode | 2.5 MHz | 10 MHz |
|---|---|---|---|
| A-C | synced | 0 of 14 starts skewed | 0 of 10 |
| A-C | legacy | 0 of 14 | 3 of 13, +-2 samples |
| B-D | synced | 1 of 13, -2 samples | 2 of 13, -2 samples |
| B-D | legacy | 5 of 12, +-2 samples | 5 of 18, +-2 samples |

Every skew is exactly 2 samples at both tone frequencies, so it is a sample
shift of one ADC clock, not a phase effect.

### Probable cause (hypothesis)

ADC tile 0 and tile 2 run on separate fabric clocks (`RFADC0_CLK`,
`RFADC2_CLK`): same frequency, relative phase fixed only until the tile PLLs
re-lock. `set_adc_nco` calls `DynamicPLLConfig` on every RX retune, so the
phase changes with each retune. The PPS-aligned release reaches each tile
through its own clock-domain crossing; when the two clocks' edges are close,
the release can land one cycle apart. Each tile's header latency is measured
against its own PPS latch, which shifts with it, so the headers stay equal.
This fits a rate that differs between runs separated by many retunes (A-C: 0
of 24 synced starts; B-D, measured later: 3 of 26).

### Re-lock characterization (2026-12-01)

Pair A-C, 10 MHz tone, 15 synced starts after each of 8 PLL re-locks (an RX
retune 1100 -> 1090 MHz re-runs `DynamicPLLConfig` on both tiles):

| Lock | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | All |
|---|---|---|---|---|---|---|---|---|---|
| Skewed / usable | 1/5 | 0/10 | 4/9 | 1/10 | 1/10 | 0/6 | 0/8 | 0/8 | 7/66 |

Every skew is exactly 2 samples (one ADC clock). The rate varies with the
lock (half the locks show none, one shows 4 of 9), which supports the
hypothesis that it depends on the tile clocks' relative phase set at each
PLL lock. With this many starts per lock the dependence is likely but not
proven; "usable" counts only starts where the lossy packet sampling caught
matching packets on both streams.

### Impact

- Single-tile use (A with B, or C with D) is not affected.
- Cross-tile coherent processing (A or B with C or D) can be off by one
  ADC clock on some starts, in both capture modes. Synced mode reduces how
  often, it does not guarantee alignment.

### Workaround

- Verify cross-tile alignment per start with a common reference signal
  when it matters, and restart the capture if it is off.
- A real fix needs deterministic cross-tile alignment: RFDC multi-tile
  synchronization (MTS with SYSREF) or a release that crosses into both
  tile clocks deterministically. Planned with the F6 Tier B/C follow-up.

## KB-3: start timestamps are one second high if the PPS edge is not on the system second

| | |
|---|---|
| Affects | `capture_next_pps` and `capture_synced_pps` (the `sample_idx` of every packet) |
| Streams | all four, by the same amount |
| Size | exactly one second (`f_s` samples) |
| Rate | test setup: 7 of 10 legacy starts, and starts in both modes in HW8; deployed setup: none expected |
| Severity | medium |
| Status | open; test-setup condition, safeguard not implemented |

### Symptom

The first packet of a capture carries `sample_idx = (t + 1) * f_s`, where `t`
is the board's system-time second when the start was commanded. On the test
bench some captures are labelled one second later than the PPS edge they
actually started on. Sample continuity, the `D` invariant and cross-stream
alignment are not affected; only the absolute time label is.

### Measurement (hardware tests HW1, HW8, 2026-12-01)

The test GPSDO's PPS edge arrives about 0.25 s after each NTP second (the
first packet of every start is at second + 0.253 s on the capture host): the
GPSDO is not UTC-aligned, and the board and the capture host keep time from
network NTP. 7 of 10 legacy starts were labelled one second high; HW8 shows
the flip in both start modes.

### Cause

`_write_next_pps_sample_offset` (`src/mep_rfsoc_sdr/capture_control.py`)
waits for the first half of a system-time second, then labels the capture
`int(now) + 1` and arms it for the next PPS edge. That is right only when
the PPS edge falls on the system second (board clock within about 0.1 s of
the PPS). With the edge 0.25 s into the second, a start armed before that
edge begins one second earlier than its label.

### Impact

- Deployed systems take the capture host's time from GPS PPS over UART,
  the board's NTP from the capture host, and the RFSoC PPS from the same
  GPS, so the edge is on the second and labels are right.
- On any setup whose PPS is not aligned to the board's clock, absolute
  timestamps can be one second off. Relative timing within a capture is
  correct.

### Workaround

- For representative tests use a GPS-locked GPSDO, or the same GPS PPS
  that disciplines the board's clock.
- Possible safeguard (not implemented): at arm time, measure the PPS edge
  against system time (`PPS_COUNTER` or the PPS sync controller's
  `pps_sequence`) and warn or refuse a timed start if it is more than
  about 50 ms off the second.


## KB-4: the first packet of a PPS-aligned start begins with 2 zero and 14 stale samples

| | |
|---|---|
| Affects | `capture_synced_pps` in direct mode, and every start on the 2026-12-02 image (2-word RFDC); filtered mode: the 2 zero samples only |
| Streams | all four |
| Size | samples 0-1 of packet 0 are zero; samples 2-15 (7 ADC clocks) carry the right amplitude but come from another time; from sample 16 on the stream is continuous |
| Rate | every start whose packet 0 is received |
| Severity | medium |
| Status | open; found 2026-12-04 |

### Symptom

A tone captured from loopback L1 fits a single continuous sinusoid from
sample 16 of packet 0 onwards. Samples 0-1 are exactly zero; samples 2-15 have
the tone's amplitude but not its phase. The headers do not show it.

### Measurement (2026-12-04, 300 MHz loopback, 5 MHz tone)

| Image | Mode | Starts with packet 0 | Zero samples | Stale samples |
|---|---|---|---|---|
| 2026-12-04 (decim4_iq) | direct | 6 of 6 | 0-1 | 2-15 |
| 2026-12-04 (decim4_iq) | filtered | 5 of 6 | 0-1 | none |
| 2026-12-02 reference | (direct only) | 6 of 10 | 0-1 | 2-15 |

### Cause (partly known)

- The two zeros come after the decimator (they are there in filtered mode
  too), most likely from `adc_to_udp_stream`'s first beat of packet 0. The
  same packet carries the stale `first_sample_adc_clock` that the test tools
  already skip.
- The 7 stale beats come from the RFDC read side after its AXIS reset is
  released. In filtered mode the decimator's 17-beat flush discards them.

### Impact

A capture that must begin exactly at the PPS edge has 16 unusable samples
(250 ns) in direct mode, and 2 (31 ns) in filtered mode, at the start of
packet 0.

### Workaround

Discard the first 16 samples of packet 0 in direct mode, or the first 2 in
filtered mode.

## KB-6: installed wheels have no `mep_rfsoc_sdr.__version__`

| | |
|---|---|
| Affects | `mep_rfsoc_sdr.__version__` / `__version_tuple__` (`src/mep_rfsoc_sdr/__init__.py:1-4`) |
| Size | the attributes are absent from every installed wheel |
| Rate | always, for wheel installs; sdist-built trees keep the file on disk |
| Severity | low |
| Status | open; found 2026-12-04 |

### Symptom

After `pip install .`, `import mep_rfsoc_sdr; mep_rfsoc_sdr.__version__` raises
`AttributeError`. The `try`/`except ImportError` guard swallows the missing
module and the module `__getattr__` only resolves `SDROverlay`.

### Measurement (2026-12-04)

- `python -m build` produces `mep_rfsoc_sdr-0.1.3+g775b5b37f.d20261205`, whose
  wheel has no `mep_rfsoc_sdr/_version.py`, and the sdist does.
- Writing `src/mep_rfsoc_sdr/_version.py` by hand and rebuilding the wheel
  still excludes it; deleting the `_version.py` line from `.gitignore`
  (`.gitignore:44`) makes it appear in the wheel. hatchling filters the file
  list through `.gitignore`.
- `capture_control._package_version()` (`capture_control.py:1191-1199`) uses
  `importlib.metadata` and returns the right version from an installed wheel,
  so the metadata itself is fine.

### Cause

The `version-file` hook is registered for the sdist target only
(`pyproject.toml:28-29`), and the generated file is gitignored, which hatchling
honours when selecting wheel files. The two combine so that no wheel ever
carries it.

### Impact

Only cosmetic today, since nothing reads `__version__`, but field logs and
bug reports that quote it get an `AttributeError` instead of a version.

### Workaround

- Use `capture_control._package_version()` (or
  `importlib.metadata.version("mep_rfsoc_sdr")`) for anything that reports a
  version.
- A real fix: also register
  `[tool.hatch.build.targets.wheel.hooks.vcs] version-file = …`, or mark the
  file as a build artifact so `.gitignore` does not filter it.

## KB-8: a stale `dist/bitstream-v<version>/` cache can be packaged, and nothing clears it

| | |
|---|---|
| Affects | `dist/bitstream-v<version>/`, the staging directory the build hook force-includes |
| Rate | any rebuild after a failed or interrupted fetch, or after retiring a version's assets, with `src/bitstream` left empty |
| Severity | low |
| Status | open; found 2026-12-04 |

### Symptom

The hook prefers local files, then the cache, then the network
(`get_bitstream.py:46-56`). With `src/bitstream` empty it never revalidates
`dist/bitstream-v<version>/`, so an old or partial bitstream stays in every
subsequent wheel for that version name. The hook's `clean()` method would
remove it, but it never runs in the documented flow.

### Measurement (2026-12-04)

- Three consecutive builds with an existing `dist/bitstream-v0.1.3/` printed no
  `Downloading` line at all; the cache was reused without a message.
- `grep "\.clean(" hatchling/builders/plugin/interface.py` shows build-hook
  `clean()` runs only under `HATCH_BUILD_CLEAN` / `hatch build --clean`, which
  neither `pip install .` nor `python -m build` sets.

### Cause

`dist/` is the build cache and gitignored (`.gitignore:41`), and the
version-tagged name means a rebuild for the same version sees an unchanged
directory.

### Impact

Silent packaging of the wrong FPGA image under a correct-looking version
string.

### Workaround

- `rm -rf dist` (or `dist/bitstream-*`) before a build whose bitstream
  changed, or keep the file in `src/bitstream`, which always wins.
- A real fix: stamp the cache with the asset digest, or set
  `HATCH_BUILD_CLEAN=1` in the build wrapper.

## KB-9: the systemd unit is linked in by hand and points into a venv

| | |
|---|---|
| Affects | `src/systemd/mep-rfsoc-sdr.service`, installed by the README one-liner (`README.md:30-35`) |
| Rate | every install; the link is not updated or removed by pip |
| Severity | low |
| Status | open; found 2026-12-04 |

### Symptom

The unit file lives inside the installed package and is symlinked into
`/etc/systemd/system/` by hand. Nothing owns the link: pip does not know about
it, `ExecStart` hardcodes `/usr/local/share/pynq-venv/bin/start_capture_rx`
(`src/systemd/mep-rfsoc-sdr.service:12`), and a `pip uninstall`, a venv move, or
a Python upgrade leaves a unit that points at a missing binary and fails at
boot with `status=203/EXEC`.

### Measurement (2026-12-04)

- A plain venv install puts the unit at
  `…/site-packages/mep_rfsoc_sdr/systemd/mep-rfsoc-sdr.service` and creates
  `bin/start_capture_rx` with the install interpreter's shebang, so the
  README's `importlib.resources` path and the unit's `ExecStart` are both valid
  only while that install exists at that path.

### Impact

None while a board is provisioned once and left alone, which is the current
lab pattern. Repeated installs, or any change to the venv layout, need the
`ln -sf`, `daemon-reload` and `enable` steps re-run by hand, and a missed step
shows up as a board that does not start streaming after a power cycle.

### Workaround

- Re-run the three README commands after every install, then confirm with
  `systemctl status mep-rfsoc-sdr`.
- A real fix: an `rfsoc_control install-service` subcommand that writes the
  unit with the path resolved from `sys.executable` at install time and runs
  `daemon-reload`.

## KB-11: the DAC B to ADC C loopback tone can vanish for minutes with no error

| | |
|---|---|
| Affects | loopback self-tests (DAC B into ADC C); possibly DAC B's output or ADC C's input in any use |
| Rate | twice in about 10 hours of loopback measurement, lasting 3 and 30 minutes; one single misplaced reading in a further 1.6 hours |
| Severity | medium |
| Status | open; found 2026-12-05; detected by the test runners since 2026-12-05 |

### Symptom

During an automated loopback sweep the DAC B tone disappears from the
receiver's output on input C. The level reads at the noise floor (about
-107 dBFS against the expected -13 to -20 dBFS), while the board reports TX
active at the requested carrier and offset, RX streaming, and no error. It
then comes back by itself, or stays gone until the sweep moves on.

### Measurement (2026-12-05)

- Old image (bitstream `d27f0c31...`), DAC 983.04 MSPS: the TX baseline's
  short loopback check lost the tone for 39 of 84 points over 3 minutes.
  The same points, measured again minutes later, matched the full sweep
  within 0.70 dB.
- New image (bitstream `82e74ef9...`), DAC 3932.16 MSPS: in the 7 GHz
  loopback sweep, direct mode lost the tone from the 2700 MHz carrier on,
  for 955 of the next 957 points over 30 minutes. A live check right after
  the sweep read every frequency tried (1000-5000 MHz) correctly in both
  modes, and a re-run of the 957 points had no dropout.
- In both cases TX was not stopped or restarted around the loss: the
  runner only changes the carrier and offset between points.
- The first lost point of the 30-minute loss (carrier 2700 MHz, offset
  -25 MHz, the first offset at a new carrier) did not read at the noise
  floor: the tone was at +25 MHz (-18.5 dBFS in the mirror bin), the
  previous point's offset. Every later point read at the floor.

### Measurement (2026-12-06)

- New image, DAC 3932.16 MSPS, the 7 GHz loopback sweep repeated after the
  DAC output-mode change: no loss. One direct-mode point, again the first
  offset at a new carrier (carrier 150 MHz, offset -25 MHz), found the tone
  at +25 MHz, the previous point's offset (-14.8 dBFS in the mirror bin,
  -112 dBFS at -25 MHz). Measured again five times, each straight after the
  point before it, it read correctly every time.

### Cause

Not known. It is not tied to frequency, receive mode (both modes lost the
tone in the first case, only direct mode in the second) or image. The
candidates are the board's DAC B or ADC C path, or the loopback cable and
its connectors; nothing recorded during the losses separates them. The
misplaced readings, both at the first offset of a new carrier, suggest that
a capture can sometimes start before the new TX offset has reached the
hardware; whether that is the same fault as the losses is not known.

### Impact

Loopback measurements taken during a loss are wrong but look like a deep
null, so without a check they pass as data. If the cause is the board, a
real transmission or reception could also stop silently.

### Workaround

The test runners (`rxperf.py` and `txbase.py` in the hardware-test
scripts) now check every loopback reading. A reading more than 20 dB below
the same point in the other receive mode, or below the previous reading,
triggers a measurement of a reference tone (300 MHz carrier, +5 MHz). If
the reference is there, the low reading is a real null and is kept. If not,
the runner restarts TX and measures the reference again: if the tone is
back it measures the point again, and if not it stops the run with a
message, leaving the board restored. A low reading whose mirror bin holds a
tone near the expected level is a misplaced tone: the runner measures the
point again, and stops if it is misplaced twice. Every check is logged in
the run's `events.jsonl` (`loopback_check`, `loopback_misplaced`,
`loopback_lost`, `loopback_recovered`, `loopback_dead`), so the next loss
will show whether restarting TX clears it, which would point at the board
rather than the cable.

## KB-12: the radio header's `samples_per_adc_clock` field is always 0

| | |
|---|---|
| Affects | radio header byte 39 (`RfPktHeader.samples_per_adc_clock`), every packet of `adc_to_udp_stream` |
| Size | the field reads 0; the design takes 2 samples per ADC clock (`SAMPLES_PER_ADC_CLOCK = 2` in `capture_control.py`) |
| Rate | always |
| Severity | low |
| Status | open; found 2026-12-09 |

### Symptom

Byte 39 of the 64-byte radio header (frame byte 81) is always 0. The
`RfPktHeader` struct in the HDL banner defines it as
`uint8_t samples_per_adc_clock`, and the design produces two samples per
ADC fabric clock, so a receiver that reads the field gets 0 instead of 2.

### Measurement (2026-12-09)

- The new unit testbench `sim_adc_to_udp_stream_header.bash` builds the
  header independently from the struct. Every other header byte matches over
  4000 random headers; byte 81 is 0 where the struct gives 2, so the testbench
  skips that byte with a reference to this entry.
- In the RTL before the refactor, `samples_per_adc_clock` was a register set
  to 2 but never used, and `radio_header[39]` was assigned the constant 0
  (`adc_to_udp_stream_v1_0.v` at commit 2fa1058 and on `origin/main`). The
  refactored `adc_to_udp_stream_header.v` keeps the same 0.

### Cause

The header byte is hard-wired to 0 instead of the field's value.

### Impact

None known: the service computes sample timing with its own constant, and no
receiver in this repository reads the field. A receiver that relies on it to
convert `first_sample_adc_clock` or `pps_adc_clock` to sample counts gets a
wrong (zero) scale.

### Workaround

Use 2 samples per ADC clock on the receiving side. A fix sends the constant
in `adc_to_udp_stream_header.v` and re-enables the byte in the header
testbench.

## KB-13: the `adc_to_udp_stream` ping-pong select crosses clock domains without a synchronizer

| | |
|---|---|
| Affects | each `adc_to_udp_stream` instance: the ping-pong FIFO select and fill detect |
| Size | most of the 1172 CDC-1 and 112 CDC-13 rows, and the TIMING-9 row, of a full build ([design rule exceptions](../boards/RFSoC4x2/mep-sdr/design_rule_exceptions.md)) |
| Rate | no failure seen in simulation or on hardware |
| Severity | medium (latent) |
| Status | open |

### Symptom

None observed. The risk is a metastable or late-arriving select bit, which
could write a beat to the wrong FIFO or start a packet one fill early or
late, corrupting packet contents without an error.

### Measurement

`report_cdc` on the 2026-12-09 build. The reports count endpoints, not
distinct crossings: one unsynchronized signal reaches several hundred
endpoints per instance because the select drives both FIFO write enables and
the first-sample timestamp capture.

### Cause

`buffer_select` in `adc_to_udp_stream_capture` (S01 clock) combines FIFO 0's
S01 `prog_full` with `fifo_0_full_reg`, a register of `adc_to_udp_stream_tx`
on the M00 clock. The M00 side in turn reads both FIFOs' `prog_full` flags and
`buffer_select` directly. The top level marks each of these connections
"unsynchronized".

### Impact

None known. If the select resolves late, one fill can get a beat more or less
than the other, which shifts the payload and its first-sample timestamp.

### Workaround

None needed so far. A synchronizer alone does not fix it, because the exact
switch cycle sets how many beats each fill gets: the select needs a redesign
in which each side decides from its own side of the FIFOs.

## KB-14: the packet builder reads six AXI-written header fields without a synchronizer

| | |
|---|---|
| Affects | `adc_to_udp_stream` header fields `udp_src_port`, `udp_dst_port`, `frequency_idx`, `sample_rate_numerator`, `sample_rate_denominator` and `sample_idx_offset` |
| Size | part of the CDC-1, CDC-13 and TIMING-9 rows shared with KB-13 |
| Rate | only for a packet built while software writes one of these registers; a retune (`freq_IF`) or a `freq_metadata` or sample-rate change while streaming does this |
| Severity | low |
| Status | open |

### Symptom

A packet sent while one of these registers is being written can carry a mix
of the old and new value in that field.

### Measurement

`report_cdc` on the 2026-12-09 build; the six connections are marked
"unsynchronized (S00)" in the top level.

### Cause

The registers are written on the AXI (S00) clock, and
`adc_to_udp_stream_header` snapshots them on the M00 clock once per packet
with no synchronizer or handshake. (The Ethernet and IP addresses do not
cross: they come from `arp_icmp_handler_0` on the M00 clock.)

### Impact

The service writes `FREQUENCY_IDX` and `SAMPLE_RATE_NUMERATOR` on every
retune and metadata change, without stopping the stream; it writes
`SAMPLE_IDX_OFFSET` only with the stream stopped, and leaves the UDP port
registers at their reset values. A packet
built during one of those writes can carry a wrong frequency or sample rate
in its header; the packets before and after it are correct. Not seen on
hardware. Separately from the crossing, the 64-bit fields are written as two
32-bit registers, so a packet between the two writes carries half of each
value.

### Workaround

Stop the stream before changing frequency or sample-rate metadata, or ignore
the header of the first packet after a change. A fix sends the fields through
a handshake, or captures a snapshot in S00 at packet start.

## KB-15: the PPS start path uses a synchronizer on the wrong clock and a single-flop input

| | |
|---|---|
| Affects | `adc_to_udp_stream` next-PPS start: `pps_detect_sync` and the `pps_comp` input |
| Size | at most a clock of timing shift in when the start is detected or cleared |
| Rate | not measured |
| Severity | low |
| Status | open; needs a hardware PPS-alignment check before changing |

### Symptom

None observed. The start and its CTRL clear may shift by a clock relative to
a fully synchronized design.

### Measurement

Design review; these connections add no rule rows of their own to the
post-route reports.

### Cause

- `pps_detect_sync` is clocked by `m00_axis_aclk`, but its output is used in
  the AXI (S00) register block.
- The raw `pps_comp` input is edge-detected in `adc_to_udp_stream_capture`
  after a single register stage, not a two-flop synchronizer.

### Impact

A small, possibly varying offset in the PPS-aligned start. Changing either
connection can move the start by a clock, so a fix needs a hardware check of
PPS alignment.

### Workaround

None needed so far.

## KB-16: clock and timing-constraint warnings in the board design

| | |
|---|---|
| Affects | board clocking and constraints (`constraints.xdc`, clock wizard, AJ13 PPS input) |
| Size | PLCK-58 (1), CLKC-56 (1), TIMING-4 (1), TIMING-27 (1), TIMING-24 (48) |
| Rate | every build |
| Severity | low |
| Status | open |

### Symptom

Methodology rows in every build; timing is met.

### Measurement

`report_methodology` on the 2026-12-09 build.

### Cause

- PLCK-58: the AJ13 PPS input drives a legacy BUFG, kept while the legacy PPS
  capture path uses it.
- CLKC-56: the clock wizard is fed by the PS PL clock BUFG without a LOC.
- TIMING-4, TIMING-27: the clock wizard's input is defined as a primary clock.
- TIMING-24: the XPM `set_max_delay -datapath_only` constraints on the FIFOs,
  handshakes and Gray-code counters are overridden by the `-setup` false
  paths in `constraints.xdc`, so those crossings' data paths are not timed.

### Impact

None seen. The overridden XPM constraints mean a crossing's data path delay
is not bounded by timing analysis.

### Workaround

None needed. A fix removes the overriding false paths and corrects the clock
definitions, followed by a full build and a review of the reports.

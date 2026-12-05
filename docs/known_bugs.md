# Known bugs

Open problems found on hardware, accepted design limits found in
simulation, and test-setup limitations, that are not fixed in this branch. Each entry gives the symptom,
how it was measured, what is known about the cause, and the workaround.
IP-level errata for `adc_to_udp_stream` are in
`boards/ip/adc_to_udp_stream_1.0/ERRATA.md`.

KB-5 to KB-10 are packaging and install issues, all low severity. Two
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
| [KB-5](#kb-5-the-packaged-bitstream-is-downloaded-with-no-integrity-check-and-a-partial-or-mismatched-download-is-cached-and-reused) | Low | The packaged bitstream is downloaded with no integrity check, so a partial or mismatched download can be installed and reused. |
| [KB-8](#kb-8-a-stale-distbitstream-vversion-cache-can-be-packaged-and-nothing-clears-it) | Low | A stale bitstream cache in `dist/` can be packaged, and nothing clears it. |
| [KB-2](#kb-2-the-10g-tx-path-has-no-headroom-for-a-saturated-fifth-source) | Low | The 10G TX path has no headroom for a fifth source that is always sending; never happens with the real ARP/ICMP handler. |
| [KB-9](#kb-9-the-systemd-unit-is-linked-in-by-hand-and-points-into-a-venv) | Low | The systemd unit is linked in by hand and points into a virtual environment. |
| [KB-7](#kb-7-the-wheel-installs-a-file-into-the-pynq-images-xrfclk-directory) | Low | The wheel installs a clock file into the PYNQ image's `xrfclk` directory. |
| [KB-6](#kb-6-installed-wheels-have-no-mep_rfsoc_sdr__version__) | Low | Installed wheels have no `mep_rfsoc_sdr.__version__`. |
| [KB-10](#kb-10-packaging-metadata-and-install-doc-hygiene) | Low | Packaging metadata and install-document hygiene. |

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

## KB-2: the 10G TX path has no headroom for a saturated fifth source

| | |
|---|---|
| Affects | `axis_switch_0` input S04 (`arp_icmp_handler_0` replies) |
| Streams | all four ADC streams (push-back on `adc_to_udp_stream`) |
| Size | about 18% of the 10G link is free with four streams |
| Rate | never with the real handler; only with a source that is always valid |
| Severity | low |
| Status | accepted design limit (found in simulation, step 6 of the ARP plan) |

### Symptom

In the TX chain simulation
(`boards/RFSoC4x2/mep-sdr/sim/tx_chain/sim_tx_chain.bash`), a synthetic
source on the fifth switch input that sends 1514-byte frames back to back
without pause makes the stream FIFOs push back on the streams (check T3).
Frames are still intact and in order; on hardware, push-back on
`adc_to_udp_stream` loses samples.

### Measurement (simulation, 2026-12-02, 2 ms of traffic per run)

| Run | Fifth input | Link use | Push-back cycles |
|---|---|---|---|
| `none` | idle | 81.8% | 0 |
| `saturated` | always-valid 1514-byte frames | 99.1% | 258659 |
| `handler_flood_fast` | real handler, 1514-byte pings at line rate | 90.1% | 0 |
| `handler_flood_max` | real handler, 2048-byte pings at line rate | 92.8% | 0 |
| `handler_arp_flood` | real handler, pings at line rate plus an ARP request every ~0.7 us | 91.4% | 0 |

Under the line-rate floods the handler answered 127 requests and dropped
the rest while busy (1436 of 1563, and 1094 of 1221).

### Cause

The four streams use about 82% of the link, and the round-robin switch
gives every waiting input a turn, so a source that is always ready takes
more than the free 18%. The real handler is not such a source: it holds
one reply at a time and accepts the next request only after that reply
has left, so it cannot keep its input requesting.

### Impact

- None with the current design: no host traffic makes the handler exceed
  the free share.
- Any future source on the switch (another responder, a larger reply
  buffer, several replies in flight) must keep its rate below the free
  share, or the ADC streams lose samples.

### Workaround

- Not needed for the handler. A future source needs a rate limit, or a
  switch arbitration that gives the streams priority.
- The saturated runs stay in the simulation as a report
  (`TX_CHAIN_LIMIT` line) so a change in headroom is visible.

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

## KB-5: the packaged bitstream is downloaded with no integrity check, and a partial or mismatched download is cached and reused

| | |
|---|---|
| Affects | the `get_bitstream.py` build hook, so every `pip install .` and `python -m build` that has to fetch the assets |
| Files | `sdr_bitstream.bit` (34 437 482 B) and `sdr_bitstream.hwh` (1 760 620 B) baked into the wheel |
| Size | a wrong or truncated bitstream in an installed package, undetectable at install time |
| Rate | every build that fetches: a clean checkout with an empty `src/bitstream`, or any build after `rm -rf dist` |
| Severity | low |
| Status | open; found 2026-12-04 in a packaging review |

### Symptom

`download_file()` (`get_bitstream.py:15-20`) runs `urllib.request.urlretrieve`
straight into the destination with no checksum, signature, or size check, and
the release page publishes no checksums either. Three consequences:

1. an interrupted download leaves a truncated file at the final name;
2. `stage_bitstream_asset()` (`get_bitstream.py:46-56`) returns early on
   `if dist_file.exists()`, so that truncated file is reused silently by every
   later build, in every wheel, forever, until `dist/` is removed by hand;
3. `release_asset_url()` (`get_bitstream.py:26-29`) prints a note and falls
   back to `releases/latest/download/` when the version-tagged asset is
   missing, so a wheel labelled version *v* can contain the bitstream of a
   different release.

Fetching over the network is by design and not the issue here; the absence of
any verification is.

### Measurement (2026-12-04)

- A local server that sends `Content-Length: 1000000` and 1000 bytes of body:
  `urlretrieve` raises `ContentTooShortError` and leaves a 1000-byte
  `sdr_bitstream.bit`; the `dist_file.exists()` check is true, so the next
  build packages it.
- `releases/download/v9.9.9/sdr_bitstream.bit` answers 404 (so any missing tag
  takes the `latest` path); `v0.1.3` and `latest` both answer 200 with the same
  34 437 482-byte asset.
- A tree with no `.git` (tarball, or a checkout without tags) builds as
  `0.0.0` because of `fallback-version` (`pyproject.toml:38-39`) and
  `version_is_known()` treats `0.0.0` as unknown, so such a build *always*
  takes the `latest` path.

### Impact

- The pairing of package version to bitstream version, which is the reason the
  bitstream ships inside the wheel, is not enforced anywhere.
- A corrupted bitstream installs and loads like a valid one; PYNQ reports a
  failure at overlay load time, on hardware, rather than at build time.
- Nothing in the flow tells you which of the two assets went into a wheel.

### Workaround

- Before booting a new image, check what went in:
  `python -m zipfile -l dist/*.whl`, and compare
  `sha256sum src/bitstream/sdr_bitstream.bit` with the installed file under
  `…/site-packages/mep_rfsoc_sdr/bitstream/`.
- When the bitstream for a version changes, drop the cache first:
  `rm -rf dist/bitstream-*` (see KB-8).
- A real fix: publish and pin a `sha256` per asset, download to `*.part` and
  `os.replace()` only after the digest matches, and fail the build instead of
  falling back to `latest`.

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

## KB-7: the wheel installs a file into the PYNQ image's `xrfclk` directory

| | |
|---|---|
| Affects | `"src/clk" = "/xrfclk"` in `[tool.hatch.build.targets.wheel.force-include]` (`pyproject.toml:34-36`) |
| File | `site-packages/xrfclk/LMK04828_122.88.txt` |
| Rate | installed on every wheel install, deleted on every `pip uninstall` |
| Severity | low |
| Status | open; found 2026-12-04 |

### Symptom

A destination starting with `/` is relative to the wheel root, so the wheel
writes into `xrfclk/`, a directory owned by the `xrfclk` module that ships in
the PYNQ image and is not a pip package (`pypi.org/pypi/xrfclk` answers 404).
The package is thus declaring a file in another distribution's namespace, and
`pip uninstall mep_rfsoc_sdr` removes a file the image needs.

### Measurement (2026-12-04)

- `pip install --no-deps .` into a fresh venv creates
  `site-packages/xrfclk/LMK04828_122.88.txt` and records it in the wheel
  `RECORD` alongside `mep_rfsoc_sdr/bitstream/*`.
- Only the external-clock file ships. The internal-clock path calls
  `xrfclk.set_ref_clks(lmk_freq=245.76, …)` (`src/mep_rfsoc_sdr/sdr_overlay.py:37`),
  which needs `LMK04828_245.76.txt` from the image's own copy: one of the two
  register files is packaged, the other is an untracked dependency on the
  image.

### Impact

- Uninstalling or upgrading this package can silently break `xrfclk`
  clocking on the board.
- `--internal_clock` depends on an image file that this repo does not ship or
  check.

### Workaround

- Avoid `pip uninstall` on a board image; reinstall over the top.
- A real fix: ship the register files inside the package
  (`mep_rfsoc_sdr/clk/`), pass the resolved path to `xrfclk`, and ship the
  245.76 file too.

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
string, which is the failure KB-5 exists to catch and does not.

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

## KB-10: packaging metadata and install-doc hygiene

| | |
|---|---|
| Affects | `pyproject.toml:9` and `:11`, `README.md:23-28`, and the absence of any packaging check in CI |
| Rate | static; every install reads them |
| Severity | low |
| Status | open; found 2026-12-04 |

### Symptom

- `requires-python = ">=3.7"` (`pyproject.toml:9`) is too low: bitstream lookup
  uses `importlib.resources.files` (`capture_control.py:222`), added in 3.9,
  and the transitive `pynqmetadata` dependency requires 3.10. A 3.7 or 3.8
  install resolves and fails at runtime.
- `ipython` is a hard dependency (`pyproject.toml:11`) though only the IPython
  handoff in `rfsoc_control` uses it. Resolving the three declared
  dependencies pulls 40 distributions into the environment
  (grpcio, grpcio-tools, pydantic, numpy, jsonschema, jedi,
  `prompt_toolkit`, tqdm, …) on a board that runs two entry points.
- The README builds twice: `python -m build` writes an sdist and a wheel into
  `dist/` (`README.md:26`), then `pip install .` (`README.md:27`) builds a
  second wheel from the tree and installs that one. The artifacts from the
  first command are never installed, so the wheel you inspected is not the
  wheel that got installed, and the bitstream staging runs twice.
- No packaging check exists, so none of KB-5 to KB-10 is caught by a tool.

### Measurement (2026-12-04)

- `pip install --dry-run --report` for the three dependencies reports 40
  distributions.
- The two README build commands each print their own artifact name; timings on
  a warm cache: `python -m build` about 7 s, `pip install .` about 3.5 s,
  both re-running the build hook.
- `pip install .` always reinstalls a local directory even when the same
  version is already present, which is why the iterate-on-the-board loop works
  despite the fixed version string.

### Impact

Cosmetic on the current PYNQ image (Python 3.10, `ipython` already present),
misleading for anyone packaging this for another environment, and the double
build doubles the blast radius of KB-5 and KB-8.

### Workaround

- `requires-python = ">=3.9"` (or `>=3.10` to match the PYNQ image), move
  `ipython` to an optional-dependencies extra, and drop the `python -m build`
  line from the README install steps (keep it for release artifacts).
- Add a packaging check (`twine check`, plus an install-from-sdist smoke test)
  next to the existing Python unit tests.

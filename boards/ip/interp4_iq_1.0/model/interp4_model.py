#!/usr/bin/env python3
"""Reference model of the interp4_iq fabric interpolator
(plan .cache/dac-4096msps-interp4-plan.md, sections 5 and 10).

One file holds everything derived from the PG269 coefficients for the TX
side; the coefficients themselves come from the decimator's model
(boards/ip/decim4_iq_1.0/model/decim4_model.py), so both IPs share one
transcription:

- the bit-exact integer model of the HDL (``interp_rail``, ``run_beats``),
  written as a plain direct-form convolution on the zero-stuffed signal,
  not as the HDL's polyphase pipeline;
- the Verilog coefficient include ``hdl/interp4_iq_coefs.vh`` (``--gen-vh``);
- filter-design verification (``--verify``, prints FILTER_VERIFY_PASS);
- simulation vectors for the HDL testbench (``--vectors DIR``).

Data path (one rail, I or Q; both rails are identical):

    x: 16-bit samples at 64 MSPS, 2 per 32 MHz beat (lane k of beat n is
       input index 2n + k, lane 0 earliest); a beat without tvalid is zeros
    FIR1a (59 taps, x2): u1 = x zero-stuffed (u1[2p] = x[p]),
           acc1[i] = sum h1[j] u1[i - j]
           mid[i]  = round_half_even(acc1[i] / 2^(16 - MID_FRAC))   (MID_W bits)
           (gain 2 = 2 h1 / 2^17; the odd phase is x[p - 14] << MID_FRAC exactly)
    FIR2  (23 taps, x2): u2 = mid zero-stuffed,
           acc2[o] = sum h2[j] u2[o - j]
           out[o]  = saturate_16(round_half_even(acc2[o] / 2^(14 + MID_FRAC)))

Output beat n carries out[8n .. 8n + 7] (lane 0 earliest); every output of
beat n depends only on input beats <= n, so the HDL emits it PIPE clocks
after input beat n. The interpolator has no flush: a reset or a gap simply
feeds zeros, and the history decays to silence.

Python 3 with numpy; ``--verify`` also needs scipy (matplotlib optional).
"""

import argparse
import hashlib
import importlib.util
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location(
    "decim4_model", os.path.join(HERE, "..", "..", "decim4_iq_1.0", "model", "decim4_model.py"))
dm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(dm)

# PG269 v2.4 Gen 3 coefficients (shared with decim4_iq). The DUC uses the
# same half-band filters as the DDC: "Interpolation Filter Details (Gen 3)",
# p.112-113.
FIR1A_HALF, FIR1A_CENTRE, FIR1A_SHIFT = dm.FIR1A_HALF, dm.FIR1A_CENTRE, dm.FIR1A_SHIFT
FIR2_HALF, FIR2_CENTRE, FIR2_SHIFT = dm.FIR2_HALF, dm.FIR2_CENTRE, dm.FIR2_SHIFT
FIR34_HALF, FIR34_CENTRE, FIR34_SHIFT = dm.FIR34_HALF, dm.FIR34_CENTRE, dm.FIR34_SHIFT
H1, H2, H34 = dm.H1, dm.H2, dm.H34
C1, C2 = dm.C1, dm.C2            # pair coefficients, nearest the centre first
round_half_even, saturate, full_taps = dm.round_half_even, dm.saturate, dm.full_taps

IN_W = 16                # generator word width
OUT_W = 16               # RFDC DAC word width (16-bit datapath)
MID_FRAC = 3             # fractional bits kept between FIR1a and FIR2
MID_W = 21               # FIR1a output width (checked by verify)
SH1 = FIR1A_SHIFT - 1 - MID_FRAC    # 13: gain 2 and MID_FRAC kept
SH2 = FIR2_SHIFT - 1 + MID_FRAC     # 17
LANES_IN = 2
LANES_OUT = 8
PIPE = 8                 # HDL latency: output register PIPE clocks after the input register
GD1 = (len(H1) - 1) // 2 // 2       # 14: FIR1a delay in input samples (x[p - 14])
GD2 = (len(H2) - 1) // 2 // 2       # 5:  FIR2 delay in FIR1a outputs (mid[r - 5])

# Quantization noise of the 14-bit converter for a complex full-scale-normalised
# signal: 10 log10(2 / 12 / 2^26) = -86.1 dBFS. The fabric's rounding noise
# must sit at least 12 dB below it (rounding the output to 16 bits alone
# gives -98.1 dBFS).
DAC14_DBFS = 10 * np.log10(2 / 12 / 2 ** 26)
FABRIC_MARGIN_DB = 12.0


def interp_rail(x):
    """Bit-exact output of one rail: out[o] for o = 0 .. 4 len(x) - 1.

    x: input samples by absolute index (zeros for beats without tvalid),
    history before index 0 is zero. Returns (out, sat, mid).
    """
    x = np.asarray(x, dtype=np.int64)
    u1 = np.zeros(2 * len(x), dtype=np.int64)
    u1[::2] = x
    acc1 = np.convolve(u1, H1)[:len(u1)]
    mid = round_half_even(acc1, SH1)
    u2 = np.zeros(2 * len(mid), dtype=np.int64)
    u2[::2] = mid
    acc2 = np.convolve(u2, H2)[:len(u2)]
    out, sat = saturate(round_half_even(acc2, SH2), OUT_W)
    return out, sat, mid


def run_beats(i_beats, q_beats, valid):
    """Cycle-level model of interp4_iq.

    i_beats, q_beats: (n, 2) input words per beat; valid: tvalid per beat.
    Returns a list per output clock c = 0 .. n - 1 + PIPE of
    (c, tvalid, i[8], q[8], sat): the beat the HDL presents after clock c,
    where input beat c is registered at clock c.
    """
    i_beats = np.asarray(i_beats, dtype=np.int64)
    q_beats = np.asarray(q_beats, dtype=np.int64)
    valid = np.asarray(valid, bool)
    xi = np.where(valid[:, None], i_beats, 0).reshape(-1)
    xq = np.where(valid[:, None], q_beats, 0).reshape(-1)
    pad = np.zeros(2 * PIPE, dtype=np.int64)          # zeros after the end
    oi, si, _ = interp_rail(np.r_[xi, pad])
    oq, sq, _ = interp_rail(np.r_[xq, pad])
    oi = oi.reshape(-1, LANES_OUT)
    oq = oq.reshape(-1, LANES_OUT)
    sat = (si | sq).reshape(-1, LANES_OUT).any(axis=1)
    res = []
    n = len(valid)
    for c in range(n + PIPE):
        b = c - PIPE
        if b < 0:
            res.append((c, 0, [0] * 8, [0] * 8, 0))
        else:
            v = int(valid[b]) if b < n else 0
            res.append((c, v, [int(t) for t in oi[b]], [int(t) for t in oq[b]], int(sat[b])))
    return res


# --------------------------------------------------------------------------
# Verilog coefficient include
def coef_vh_text():
    def func(name, coefs, width):
        lines = [f"function automatic signed [{width - 1}:0] {name};",
                 "    input integer k;",
                 "    begin",
                 "        case (k)"]
        for k, c in enumerate(coefs):
            lines.append(f"            {k}: {name} = {c};")
        lines += [f"            default: {name} = 0;", "        endcase",
                  "    end", "endfunction"]
        return "\n".join(lines)

    return "\n".join([
        "// GENERATED by boards/ip/interp4_iq_1.0/model/interp4_model.py --gen-vh.",
        "// Do not edit; edit the model and regenerate.",
        f"// PG269 v2.4 Gen 3 FIR1a and FIR2 symmetric pair coefficients; sha256 {coef_digest()}",
        "// Element k multiplies the taps at offset +-(2k+1) from the centre.",
        f"localparam integer INTERP4_FIR1A_PAIRS = {len(C1)};",
        f"localparam integer INTERP4_FIR2_PAIRS  = {len(C2)};",
        f"localparam integer INTERP4_SH1         = {SH1};",
        f"localparam integer INTERP4_SH2         = {SH2};",
        f"localparam integer INTERP4_MID_FRAC    = {MID_FRAC};",
        f"localparam integer INTERP4_MID_W       = {MID_W};",
        f"localparam integer INTERP4_GD1         = {GD1};",
        f"localparam integer INTERP4_GD2         = {GD2};",
        f"localparam integer INTERP4_PIPE        = {PIPE};",
        func("interp4_fir1a_coef", C1, 18),
        func("interp4_fir2_coef", C2, 18),
        "",
    ])


def coef_digest():
    blob = repr((FIR1A_HALF, FIR1A_CENTRE, FIR2_HALF, FIR2_CENTRE)).encode()
    return hashlib.sha256(blob).hexdigest()[:16]


VH_PATH = os.path.join(HERE, "..", "hdl", "interp4_iq_coefs.vh")


# --------------------------------------------------------------------------
# Verification (plan section 10.1)
class Checks:
    def __init__(self):
        self.fails = 0

    def check(self, ok, msg):
        print(("  PASS: " if ok else "  FAIL: ") + msg)
        if not ok:
            self.fails += 1


def float_taps(half, centre, shift):
    return full_taps(half, centre).astype(float) / 2 ** shift


def response(stages, fs_in, f):
    """|H| of a chain of x2 interpolation stages at output frequencies f, normalised so
    the passband gain is 1 (the stage gain of 2 only undoes the zero-stuffing)."""
    r = np.ones_like(f, dtype=float)
    fs = fs_in
    for h in stages:
        fs *= 2
        n = np.arange(len(h))
        r = r * np.abs(np.exp(-2j * np.pi * np.outer(f / fs, n)) @ h)
    return r


def chain_figures(stages, fs_in, fp=25.6e6):
    """Passband ripple over +-fp and the worst image of that band, up to fs_out / 2."""
    fs_out = fs_in * 2 ** len(stages)
    pb = np.linspace(-fp, fp, 4001)
    p = 20 * np.log10(response(stages, fs_in, pb))
    worst, at = -999.0, 0.0
    for k in range(1, int(fs_out / 2 / fs_in) + 1):
        for kk in (k, -k):
            f = np.linspace(kk * fs_in - fp, kk * fs_in + fp, 801)
            f = f[np.abs(f) <= fs_out / 2]
            if len(f):
                r = 20 * np.log10(response(stages, fs_in, f) + 1e-300)
                if r.max() > worst:
                    worst, at = r.max(), f[np.argmax(r)]
    return p.max(), p.min(), worst, at


def verify(plot_dir=None):
    c = Checks()
    print("1. Coefficients")
    c.check(len(H1) == 59 and len(H2) == 23 and len(C1) == 15 and len(C2) == 6,
            "FIR1a 59 taps (15 pairs), FIR2 23 taps (6 pairs), from decim4_model")
    c.check(FIR1A_CENTRE == 2 ** (FIR1A_SHIFT - 1) and FIR2_CENTRE == 2 ** (FIR2_SHIFT - 1),
            "centre taps are 0.5: the x2 stages pass the even phase through exactly")
    odd1 = sum(int(v) for k, v in enumerate(H1) if (k - 29) % 2 != 0)
    odd2 = sum(int(v) for k, v in enumerate(H2) if (k - 11) % 2 != 0)
    c.check(odd1 == 2 ** (FIR1A_SHIFT - 1) and odd2 == 2 ** (FIR2_SHIFT - 1),
            "odd-phase taps sum to 0.5: both phases have DC gain 1 after the x2 gain")
    with open(VH_PATH) as fh:
        vh = fh.read()
    c.check(vh == coef_vh_text(), f"hdl/interp4_iq_coefs.vh matches the model (sha256 {coef_digest()})")

    print("2. Responses")
    f1 = float_taps(FIR1A_HALF, FIR1A_CENTRE, FIR1A_SHIFT)
    f2 = float_taps(FIR2_HALF, FIR2_CENTRE, FIR2_SHIFT)
    f34 = float_taps(FIR34_HALF, FIR34_CENTRE, FIR34_SHIFT)
    today = [f1, f2, f34, f34]                  # RFDC 16x from 64 MSPS: 1024 MSPS
    new = [f1, f2, f1, f2, f34, f34]            # fabric 4x, then RFDC 16x: 4096 MSPS
    rt = chain_figures(today, 64e6)
    rn = chain_figures(new, 64e6)
    rf = chain_figures([f1, f2], 64e6)
    for name, r in (("today, RFDC 16x to 1024 MSPS", rt), ("new, fabric 4x + RFDC 16x to 4096 MSPS", rn),
                    ("fabric 4x alone (to 256 MSPS)", rf)):
        print(f"  {name}: ripple {r[0]:+.5f}/{r[1]:+.5f} dB, worst image {r[2]:.1f} dB at {r[3] / 1e6:.1f} MHz")
    c.check(rn[0] - rn[1] <= 0.001, f"new chain passband ripple {rn[0] - rn[1]:.5f} dB <= 0.001 dB over +-25.6 MHz")
    c.check(rn[2] <= -89.0, f"new chain worst image of the passband {rn[2]:.1f} dB <= -89 dB up to 2048 MHz")
    c.check(rf[2] <= -89.0, f"fabric stage alone: worst image {rf[2]:.1f} dB <= -89 dB")
    f = np.linspace(-25.6e6, 25.6e6, 2001)
    diff = np.max(np.abs(20 * np.log10(response(new, 64e6, f)) - 20 * np.log10(response(today, 64e6, f))))
    c.check(diff <= 0.001, f"passband difference from today's chain {diff:.5f} dB <= 0.001 dB")
    gd = (len(H1) - 1) / 2 / 128e6 + (len(H2) - 1) / 2 / 256e6
    print(f"  fabric group delay {gd * 1e9:.2f} ns = {gd * 64e6:.2f} input samples")
    c.check(abs(gd * 64e6 - 17.25) < 1e-9, "fabric group delay 17.25 input samples (as decim4_iq)")
    if plot_dir:
        try:
            import matplotlib
            matplotlib.use("Agg")
            import matplotlib.pyplot as plt
            ff = np.linspace(0, 2048e6, 20001)
            fig, ax = plt.subplots(2, 1, figsize=(9, 7))
            ax[0].plot(ff / 1e6, 20 * np.log10(response(new, 64e6, ff) + 1e-12), label="new: fabric 4x + RFDC 16x")
            ax[0].plot(ff[ff <= 512e6] / 1e6, 20 * np.log10(response(today, 64e6, ff[ff <= 512e6]) + 1e-12),
                       label="today: RFDC 16x")
            ax[0].set_ylim(-140, 5)
            ax[0].set_xlabel("output frequency offset from the NCO (MHz)")
            ax[1].plot(f / 1e6, 20 * np.log10(response(new, 64e6, f)) * 1e3, label="new")
            ax[1].plot(f / 1e6, 20 * np.log10(response(today, 64e6, f)) * 1e3, label="today")
            ax[1].set_xlabel("passband (MHz)")
            ax[1].set_ylabel("milli-dB")
            ax[0].set_ylabel("dB")
            for a in ax:
                a.grid(True)
                a.legend()
            fig.tight_layout()
            os.makedirs(plot_dir, exist_ok=True)
            fig.savefig(os.path.join(plot_dir, "interp4_response.png"))
            print(f"  plot: {os.path.join(plot_dir, 'interp4_response.png')}")
        except Exception as exc:
            print(f"  (no plot: {exc!r})")

    print("3. Fixed point")
    a1 = sum(abs(int(v)) for k, v in enumerate(H1) if (k - 29) % 2 != 0)
    a2 = sum(abs(int(v)) for k, v in enumerate(H2) if (k - 11) % 2 != 0)
    print(f"  odd-phase sum|h| x2: FIR1a {2 * a1 / 2 ** FIR1A_SHIFT:.4f}, FIR2 {2 * a2 / 2 ** FIR2_SHIFT:.4f}")
    max_mid = -(-(a1 * 2 ** (IN_W - 1)) // 2 ** SH1)
    c.check(max_mid < 2 ** (MID_W - 1), f"FIR1a output fits MID_W={MID_W} bits (max {max_mid} < {2 ** (MID_W - 1)})")
    c.check(2 * 2 ** (IN_W - 1) <= 2 ** 26 and 2 * 2 ** (MID_W - 1) <= 2 ** 26,
            "pre-adder sums fit the 27-bit DSP48E2 A/D port")
    acc1_max = a1 * 2 ** IN_W
    acc2_max = a2 * 2 ** MID_W
    print(f"  accumulators need {int(np.ceil(np.log2(acc1_max))) + 1} (FIR1a) and "
          f"{int(np.ceil(np.log2(acc2_max))) + 1} (FIR2) bits")
    worst = worst_case_input()
    out, sat, _ = interp_rail(worst)
    c.check(bool(sat.any()), "worst-case pattern (sign of the composite taps) drives the output into saturation")
    sq = np.tile(np.repeat([2 ** (IN_W - 1) - 1, -2 ** (IN_W - 1)], 16), 8)
    _, sat_sq, _ = interp_rail(sq)
    print(f"  full-scale square wave saturates {int(sat_sq.sum())} of {len(sat_sq)} outputs")
    # bit-exact model against a float reference on the same integer input
    rng = np.random.default_rng(7)
    n = 1 << 14
    t = np.arange(n)
    amp = 0.7 * 2 ** (IN_W - 1)
    xi = np.round(amp * np.cos(2 * np.pi * 0.0712 * t) + rng.normal(0, 30, n)).astype(np.int64)
    xq = np.round(amp * np.sin(2 * np.pi * 0.0712 * t) + rng.normal(0, 30, n)).astype(np.int64)
    oi, si, _ = interp_rail(xi)
    oq, sq_, _ = interp_rail(xq)
    fi = float_chain(xi.astype(float), f1, f2)
    fq = float_chain(xq.astype(float), f1, f2)
    err = (oi - fi) + 1j * (oq - fq)
    err_dbfs = 10 * np.log10(np.mean(np.abs(err) ** 2) / 2 ** (2 * (OUT_W - 1)))
    bound = 0.5 + 2 * a2 / 2 ** FIR2_SHIFT * 0.5 / 2 ** MID_FRAC
    maxerr = max(np.max(np.abs(oi - fi)), np.max(np.abs(oq - fq)))
    c.check(not (si.any() or sq_.any()), "test tone at -3 dBFS does not saturate")
    c.check(maxerr <= bound + 1e-9, f"bit-exact vs float: max error {maxerr:.3f} LSB <= rounding bound {bound:.3f} LSB")
    c.check(err_dbfs <= DAC14_DBFS - FABRIC_MARGIN_DB,
            f"fabric quantization noise {err_dbfs:.1f} dBFS <= 14-bit DAC {DAC14_DBFS:.1f} - {FABRIC_MARGIN_DB:.0f} dB")
    # phase structure: odd FIR2 outputs are round(mid[r - 5] / 8); mid odd = x[p - 14] << 3
    _, _, mid = interp_rail(xi)
    c.check(np.array_equal(mid[1::2][GD1:], xi[:len(mid[1::2]) - GD1] << MID_FRAC),
            "FIR1a odd phase is x[p - 14] << MID_FRAC exactly")
    c.check(np.array_equal(oi[1::2][GD2:], round_half_even(mid[:len(oi[1::2]) - GD2], MID_FRAC)),
            "FIR2 odd phase is round(mid[r - 5] / 2^MID_FRAC)")

    print("4. Zero history and gaps")
    z, zs, _ = interp_rail(np.zeros(64, np.int64))
    c.check(not z.any() and not zs.any(), "zero input gives exactly zero output")
    imp = np.zeros(64, np.int64)
    imp[3] = 1000
    o, _, _ = interp_rail(imp)
    span = np.nonzero(o)[0]
    print(f"  impulse response spans outputs {span.min()}..{span.max()} ({span.max() - span.min() + 1} samples)")
    c.check(span.max() - 4 * 3 < 4 * 40, "an impulse dies out within 40 input samples (a stopped tone decays)")
    return c.fails


def float_chain(x, f1, f2):
    """scipy-free float reference: zero-stuff and convolve, gain 2 per stage."""
    u1 = np.zeros(2 * len(x))
    u1[::2] = x
    y1 = np.convolve(u1, 2 * f1)[:len(u1)]
    u2 = np.zeros(2 * len(y1))
    u2[::2] = y1
    return np.convolve(u2, 2 * f2)[:len(u2)]


def worst_case_input():
    """Input that maximises one output: the sign of that output's response
    to each input sample, for the output phase with the largest sum |h|."""
    n = len(H1) + 8
    best, best_x = -1.0, None
    for phase in range(4):
        o = 4 * (n - 1) + phase
        g = np.array([float_chain(np.eye(n)[k], H1 / 2 ** 17, H2 / 2 ** 15)[o] for k in range(n)])
        s = float(np.abs(g).sum())
        if s > best:
            best = s
            best_x = np.where(g >= 0, 2 ** (IN_W - 1) - 1, -2 ** (IN_W - 1)).astype(np.int64)
    return np.r_[best_x, np.zeros(8, np.int64)]


# --------------------------------------------------------------------------
# Simulation vectors
def vector_cases(seed=1, long_beats=20000):
    """Stimulus segments: (name, i_beats, q_beats, valid)."""
    rng = np.random.default_rng(seed)
    fs = 2 ** (IN_W - 1)
    segs = []

    def seg(name, i, q, v=None):
        i = np.asarray(i, dtype=np.int64).reshape(-1, LANES_IN)
        q = np.asarray(q, dtype=np.int64).reshape(-1, LANES_IN)
        v = np.ones(len(i), bool) if v is None else np.asarray(v, bool)
        segs.append((name, i, q, v))

    def gap(n):
        junk = rng.integers(-fs, fs, size=(n, LANES_IN))      # must be ignored
        seg("gap", junk, -junk, np.zeros(n, bool))

    gap(8)
    for lane in range(LANES_IN):
        i = np.zeros((40, LANES_IN), np.int64)
        i[10, lane] = 20000
        seg(f"impulse lane {lane}", i, -i)
        gap(3)
    seg("dc", np.full((60, LANES_IN), 12345), np.full((60, LANES_IN), -23456))
    step = np.zeros((60, LANES_IN), np.int64)
    step[25:] = fs - 1
    seg("full-scale step", step, -step - 1)
    gap(30)
    n = 400 * LANES_IN
    t = np.arange(n)
    for name, f in (("passband tone", 0.08), ("edge tone", 0.39), ("near-Nyquist tone", 0.47)):
        ph = 2 * np.pi * f * t + rng.uniform(0, 6.28)
        seg(name, np.round(0.9 * fs * np.cos(ph)), np.round(0.9 * fs * np.sin(ph)))
        gap(1)
    # generator-like words: 14-bit values MSB-aligned
    ph = 2 * np.pi * 0.11 * t
    seg("generator words", (np.round(8000 * np.cos(ph)).astype(np.int64)) * 4,
        (np.round(8000 * np.sin(ph)).astype(np.int64)) * 4)
    gap(2)
    w = worst_case_input()
    wb = np.concatenate([w, np.zeros((-len(w)) % LANES_IN, np.int64)])
    seg("worst-case", np.tile(wb, 3), -np.tile(wb, 3) - 1)
    sqw = np.tile(np.repeat([fs - 1, -fs], 16), 40)
    seg("full-scale square", sqw, sqw[::-1].copy())
    for g in (1, 2, 5, 30):
        r = rng.integers(-fs, fs, size=(30, LANES_IN))
        seg(f"pre-gap {g}", r, r[::-1])
        gap(g)
    r = rng.integers(-fs, fs, size=(200, LANES_IN))
    v = np.ones(200, bool)
    v[[40, 41, 90, 150, 151, 152]] = False
    seg("dropouts", r, -r, v)
    r = rng.integers(-fs, fs, size=(long_beats, LANES_IN))
    seg("random uniform", r, rng.integers(-fs, fs, size=(long_beats, LANES_IN)))
    gap(4)
    g = np.clip(np.round(rng.normal(0, fs / 4, size=(long_beats, LANES_IN))), -fs, fs - 1)
    seg("random gaussian", g, np.clip(np.round(rng.normal(0, fs / 4, size=(long_beats, LANES_IN))), -fs, fs - 1))
    gap(40)
    return segs


def write_vectors(out_dir, long_beats):
    segs = vector_cases(long_beats=long_beats)
    i = np.concatenate([s[1] for s in segs])
    q = np.concatenate([s[2] for s in segs])
    v = np.concatenate([s[3] for s in segs])
    res = run_beats(i, q, v)
    os.makedirs(out_dir, exist_ok=True)
    mask = (1 << 16) - 1
    with open(os.path.join(out_dir, "interp4_in.hex"), "w") as fh:
        for c in range(len(v)):
            fh.write(f"{int(v[c]):x} " + " ".join(f"{int(x) & mask:04x}" for x in list(i[c]) + list(q[c])) + "\n")
    with open(os.path.join(out_dir, "interp4_exp.hex"), "w") as fh:
        for (c, tv, oi, oq, sat) in res:
            fh.write(f"{c:08x} {tv:x} " + " ".join(f"{x & mask:04x}" for x in oi + oq) + f" {sat:x}\n")
    with open(os.path.join(out_dir, "interp4_segments.txt"), "w") as fh:
        c0 = 0
        for name, si, *_ in segs:
            fh.write(f"{c0} {c0 + len(si) - 1} {name}\n")
            c0 += len(si)
    nsat = sum(r[4] for r in res)
    print(f"vectors: {len(v)} input beats, {len(res)} output clocks ({nsat} saturated) -> {out_dir}")
    print(f"VECTORS {len(v)} {len(res)}")
    return len(v), len(res)


# --------------------------------------------------------------------------
def main(argv):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--verify", action="store_true")
    p.add_argument("--plot-dir", default=None)
    p.add_argument("--gen-vh", action="store_true", help="write hdl/interp4_iq_coefs.vh")
    p.add_argument("--vectors", metavar="DIR")
    p.add_argument("--long-beats", type=int, default=20000)
    a = p.parse_args(argv)
    rc = 0
    if a.gen_vh:
        with open(VH_PATH, "w") as fh:
            fh.write(coef_vh_text())
        print(f"wrote {os.path.normpath(VH_PATH)}")
    if a.verify:
        fails = verify(a.plot_dir)
        print("FILTER_VERIFY_PASS" if fails == 0 else f"FILTER_VERIFY_FAIL ({fails})")
        rc = 1 if fails else 0
    if a.vectors:
        write_vectors(a.vectors, a.long_beats)
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

#!/usr/bin/env python3
"""Reference model of the decim4_iq fabric decimator (plan sections 5 and 7).

One file holds the PG269 coefficients and everything derived from them:

- the bit-exact integer model of the HDL (``decimate_rail``, ``run_beats``),
  written as a plain direct-form convolution on absolute input indices, not
  as the HDL's polyphase pipeline;
- ``FLUSH_BEATS`` and the output lane choice;
- the Verilog coefficient include ``hdl/decim4_iq_coefs.vh`` (``--gen-vh``);
- filter-design verification (``--verify``, prints FILTER_VERIFY_PASS);
- simulation vectors for the HDL testbench (``--vectors DIR``).

Data path (one rail, I or Q; both rails are identical):

    x: 16-bit samples at 256 MSPS, 8 per 32 MHz beat (lane k of beat n is
       input index 8n + k, lane 0 earliest)
    FIR2  (23 taps, /2): acc2 = sum h2[j] x[e - j] for even newest index e
           mid = round_half_even(acc2 / 2^(15 - MID_FRAC))   (MID_W bits)
    FIR1a (59 taps, /2): acc1 = sum h1[j] mid[e - 2j] for e = 2 (mod 4)
           out = saturate_16(round_half_even(acc1 / 2^(17 + MID_FRAC)))

Each output beat n carries the outputs with newest input index 8n + 2 and
8n + 6 (lane 0 = 8n + 2). The composite window spans 139 input samples, so
the first output whose window is all fresh after a restart is beat 17:
FLUSH_BEATS = 17 suppressed beats.

Python 3 with numpy; ``--verify`` also needs scipy (matplotlib optional).
"""

import argparse
import hashlib
import os
import sys

import numpy as np

# --------------------------------------------------------------------------
# PG269 v2.4 "Decimation Filter Details (Gen 3)", p.73-74: first half of each
# filter, outer tap first, up to the tap next to the centre; then the centre.
FIR2_HALF = (-12, 0, 84, 0, -337, 0, 1008, 0, -2693, 0, 10142)
FIR2_CENTRE = 16384
FIR2_SHIFT = 15          # DC gain 2^15
FIR1A_HALF = (5, 0, -17, 0, 44, 0, -96, 0, 187, 0, -335, 0, 565, 0, -906, 0,
              1401, 0, -2112, 0, 3145, 0, -4723, 0, 7415, 0, -13331, 0, 41526)
FIR1A_CENTRE = 65536
FIR1A_SHIFT = 17         # DC gain 2^17
# RFDC FIR3 and FIR4 (same coefficients), used only for the response check.
FIR34_HALF = (-6, 0, 54, 0, -254, 0, 1230)
FIR34_CENTRE = 2048
FIR34_SHIFT = 12

IN_W = 16                # RFDC sample width
OUT_W = 16               # output sample width (as the RFDC today)
MID_FRAC = 3             # fractional bits kept between FIR2 and FIR1a
MID_W = 20               # FIR2 output width (checked by verify)
LANES_IN = 8
LANES_OUT = 2
OUT_PHASE = 2            # newest input index of output lane 0 within a beat
PIPE = 9                 # HDL latency in clocks, s_axis to m_axis (filtered)

# Measured ADC noise floor at the 64 MSPS output (H1, direct mode, unused
# channel, 2026-12-04): -76 dBFS. Fabric noise must be 20 dB below it.
ADC_FLOOR_DBFS = -76.0


def full_taps(half, centre):
    return np.array(list(half) + [centre] + list(half[::-1]), dtype=np.int64)


H2 = full_taps(FIR2_HALF, FIR2_CENTRE)      # 23 taps
H1 = full_taps(FIR1A_HALF, FIR1A_CENTRE)    # 59 taps
H34 = full_taps(FIR34_HALF, FIR34_CENTRE)   # 15 taps
SPAN = len(H2) + 2 * (len(H1) - 1)          # 139 input samples


def pairs(half):
    """Non-zero symmetric pair coefficients, nearest the centre first.

    Element k multiplies the two taps at offset +-(2k+1) from the centre.
    """
    nz = [c for c in half[::-1] if c != 0]
    return tuple(nz)


C2 = pairs(FIR2_HALF)    # 6 pairs
C1 = pairs(FIR1A_HALF)   # 15 pairs


def flush_beats(out_phase=OUT_PHASE, lanes_in=LANES_IN, span=SPAN):
    """Suppressed beats after a restart: first beat n with all windows fresh."""
    n = 0
    while out_phase + lanes_in * n - (span - 1) < 0:
        n += 1
    return n


FLUSH_BEATS = flush_beats()


# --------------------------------------------------------------------------
# Bit-exact arithmetic
def round_half_even(v, shift):
    """Round v / 2^shift to the nearest integer, ties to even (numpy int64)."""
    v = np.asarray(v, dtype=np.int64)
    q = v >> shift
    r = v - (q << shift)
    half = np.int64(1) << (shift - 1)
    up = (r > half) | ((r == half) & ((q & 1) == 1))
    return q + up.astype(np.int64)


def saturate(v, width):
    lo, hi = -(1 << (width - 1)), (1 << (width - 1)) - 1
    v = np.asarray(v, dtype=np.int64)
    return np.clip(v, lo, hi), (v < lo) | (v > hi)


def fir2_mid(x):
    """FIR2 + rounding: mid[e] for every even newest index e >= 22, else 0.

    np.convolve on int64 is an exact direct-form sum h2[j] x[e - j].
    """
    x = np.asarray(x, dtype=np.int64)
    acc = np.convolve(x, H2)[:len(x)]
    keep = np.zeros(len(x), bool)
    keep[len(H2) - 1::2] = True
    return np.where(keep, round_half_even(acc, FIR2_SHIFT - MID_FRAC), 0)


def decimate_rail(x):
    """Bit-exact output of one rail for every output index whose window fits.

    x: input samples by absolute index. Returns (out, sat, first_e) where
    out[q] is the output with newest input index e = first_e + 4q.
    """
    x = np.asarray(x, dtype=np.int64)
    mid = fir2_mid(x)
    first_e = SPAN - 1
    while first_e % 4 != OUT_PHASE % 4:
        first_e += 1
    h1_up = np.zeros(2 * (len(H1) - 1) + 1, dtype=np.int64)
    h1_up[::2] = H1                       # sum h1[j] mid[e - 2j]
    acc = np.convolve(mid, h1_up)[:len(x)][first_e::4]
    out, sat = saturate(round_half_even(acc, FIR1A_SHIFT + MID_FRAC), OUT_W)
    return out, sat, first_e


def run_beats(i_beats, q_beats, valid, mode):
    """Cycle-level model of decim4_iq.

    i_beats, q_beats: (ncycles, 8) int arrays; valid, mode: (ncycles,) bools
    (mode 1 = filtered). The history shifts every clock, valid or not; an
    output beat is valid in filtered mode only if it and the previous
    FLUSH_BEATS input beats were all valid.

    Returns a list of (cycle, mode, i0, i1, q0, q1, sat) for every valid
    output beat; cycle is the input cycle (the HDL adds PIPE in filtered
    mode and nothing in bypass).
    """
    i_beats = np.asarray(i_beats, dtype=np.int64)
    q_beats = np.asarray(q_beats, dtype=np.int64)
    n = len(valid)
    out_i, sat_i, first_e = decimate_rail(i_beats.reshape(-1))
    out_q, sat_q, _ = decimate_rail(q_beats.reshape(-1))
    res = []
    run = 0
    for c in range(n):
        prior = run              # consecutive valid beats before this one
        run = run + 1 if valid[c] else 0
        if not valid[c]:
            continue
        if not mode[c]:
            res.append((c, 0, int(i_beats[c, 0]), int(i_beats[c, 1]),
                        int(q_beats[c, 0]), int(q_beats[c, 1]), 0))
            continue
        if prior < FLUSH_BEATS:
            continue
        e0 = LANES_IN * c + OUT_PHASE
        k0 = (e0 - first_e) // 4
        k1 = k0 + 1
        sat = int(sat_i[k0] or sat_i[k1] or sat_q[k0] or sat_q[k1])
        res.append((c, 1, int(out_i[k0]), int(out_i[k1]),
                    int(out_q[k0]), int(out_q[k1]), sat))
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

    digest = coef_digest()
    return "\n".join([
        "// GENERATED by boards/ip/decim4_iq_1.0/model/decim4_model.py --gen-vh.",
        "// Do not edit; edit the model and regenerate.",
        f"// PG269 v2.4 Gen 3 FIR2 and FIR1a symmetric pair coefficients; sha256 {digest}",
        "// Element k multiplies the taps at offset +-(2k+1) from the centre.",
        f"localparam integer DECIM4_FIR2_PAIRS  = {len(C2)};",
        f"localparam integer DECIM4_FIR1A_PAIRS = {len(C1)};",
        f"localparam integer DECIM4_FIR2_CENTRE_SHIFT  = {int(np.log2(FIR2_CENTRE))};",
        f"localparam integer DECIM4_FIR1A_CENTRE_SHIFT = {int(np.log2(FIR1A_CENTRE))};",
        f"localparam integer DECIM4_FIR2_SHIFT  = {FIR2_SHIFT};",
        f"localparam integer DECIM4_FIR1A_SHIFT = {FIR1A_SHIFT};",
        f"localparam integer DECIM4_MID_FRAC    = {MID_FRAC};",
        f"localparam integer DECIM4_MID_W       = {MID_W};",
        f"localparam integer DECIM4_FLUSH_BEATS = {FLUSH_BEATS};",
        f"localparam integer DECIM4_PIPE        = {PIPE};",
        func("decim4_fir2_coef", C2, 18),
        func("decim4_fir1a_coef", C1, 18),
        "",
    ])


def coef_digest():
    blob = repr((FIR2_HALF, FIR2_CENTRE, FIR1A_HALF, FIR1A_CENTRE)).encode()
    return hashlib.sha256(blob).hexdigest()[:16]


HERE = os.path.dirname(os.path.abspath(__file__))
VH_PATH = os.path.join(HERE, "..", "hdl", "decim4_iq_coefs.vh")


# --------------------------------------------------------------------------
# Verification (plan section 7.2)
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
    """|H| of a chain of /2 stages at absolute input frequencies f."""
    r = np.ones_like(f, dtype=float)
    fs = fs_in
    for h in stages:
        n = np.arange(len(h))
        r = r * np.abs(np.exp(-2j * np.pi * np.outer(f / fs, n)) @ h)
        fs /= 2
    return r


def chain_figures(stages, fs_in):
    fo = fs_in / 2 ** len(stages)
    fp = 0.4 * fo
    pb = np.linspace(-fp, fp, 4001)
    p = 20 * np.log10(response(stages, fs_in, pb))
    worst = -999.0
    for k in range(1, int(fs_in / fo)):
        for kk in (k, -k):
            f = np.linspace(kk * fo - fp, kk * fo + fp, 801)
            f = f[np.abs(f) <= fs_in / 2]
            if len(f):
                worst = max(worst, 20 * np.log10(response(stages, fs_in, f).max()))
    gd = 0.0
    fs = fs_in
    for h in stages:
        gd += (len(h) - 1) / 2 / fs
        fs /= 2
    return p.max(), p.min(), worst, gd, fo


def verify(plot_dir=None):
    from scipy import signal

    c = Checks()
    print("1. Coefficient transcription")
    for name, half, centre, shift in (("FIR2", FIR2_HALF, FIR2_CENTRE, FIR2_SHIFT),
                                      ("FIR1a", FIR1A_HALF, FIR1A_CENTRE, FIR1A_SHIFT),
                                      ("FIR3/4", FIR34_HALF, FIR34_CENTRE, FIR34_SHIFT)):
        h = full_taps(half, centre)
        mid = len(h) // 2
        c.check(np.array_equal(h, h[::-1]), f"{name}: {len(h)} taps, symmetric")
        even_off = [h[mid + d] for d in range(2, mid + 1, 2)]
        odd_off = [h[mid + d] for d in range(1, mid + 1, 2)]
        c.check(all(v == 0 for v in even_off) and all(v != 0 for v in odd_off),
                f"{name}: half-band (zero at every even offset from the centre)")
        c.check(int(h.sum()) == 2 ** shift and centre == 2 ** (shift - 1),
                f"{name}: DC gain 2^{shift} exactly, centre 2^{shift - 1} (0.5)")
        c.check(max(abs(int(v)) for v in h if v != centre) < 2 ** 17,
                f"{name}: non-centre taps fit 18-bit signed (DSP48E2 B port)")
    with open(VH_PATH) as fh:
        vh = fh.read()
    c.check(vh == coef_vh_text(),
            f"hdl/decim4_iq_coefs.vh matches the model (sha256 {coef_digest()})")

    print("2. Responses (section 5.1)")
    f2 = float_taps(FIR2_HALF, FIR2_CENTRE, FIR2_SHIFT)
    f1 = float_taps(FIR1A_HALF, FIR1A_CENTRE, FIR1A_SHIFT)
    f34 = float_taps(FIR34_HALF, FIR34_CENTRE, FIR34_SHIFT)
    old = [f34, f34, f2, f1]
    new = [f34, f34, f2, f1, f2, f1]
    ro = chain_figures(old, 1024e6)
    rn = chain_figures(new, 4096e6)
    for name, r in (("today 1024 MSPS, RFDC 16x", ro),
                    ("new 4096 MSPS, RFDC 16x + fabric 4x", rn)):
        print(f"  {name}: ripple {r[0]:+.5f}/{r[1]:+.5f} dB, worst alias "
              f"{r[2]:.1f} dB, group delay {r[3] * 1e9:.1f} ns")
    c.check(rn[0] - rn[1] <= 0.001, f"new chain passband ripple {rn[0] - rn[1]:.5f} dB <= 0.001 dB")
    c.check(rn[2] <= -89.0, f"new chain worst alias into the passband {rn[2]:.1f} dB <= -89 dB")
    f = np.linspace(-25.6e6, 25.6e6, 2001)
    diff = np.max(np.abs(20 * np.log10(response(new, 4096e6, f))
                         - 20 * np.log10(response(old, 1024e6, f))))
    c.check(diff <= 0.001, f"passband difference from today's chain {diff:.5f} dB <= 0.001 dB")
    fab = [f2, f1]
    rf = chain_figures(fab, 256e6)
    print(f"  fabric alone (256 MSPS in): ripple {rf[0]:+.5f}/{rf[1]:+.5f} dB, "
          f"worst alias {rf[2]:.1f} dB")
    if plot_dir:
        try:
            import matplotlib
            matplotlib.use("Agg")
            import matplotlib.pyplot as plt
            ff = np.linspace(-128e6, 128e6, 4097)
            fig, ax = plt.subplots(2, 1, figsize=(9, 7))
            for st, fs, lab in ((old, 1024e6, "today"), (new, 4096e6, "new")):
                fx = ff if lab == "new" else ff[np.abs(ff) <= 512e6]
                ax[0].plot(fx / 1e6, 20 * np.log10(response(st, fs, fx) + 1e-12), label=lab)
                ax[1].plot(f / 1e6, 20 * np.log10(response(st, fs, f)), label=lab)
            ax[0].set_ylim(-140, 5)
            ax[0].set_xlabel("input offset from NCO (MHz)")
            ax[1].set_xlabel("passband (MHz)")
            for a in ax:
                a.grid(True)
                a.legend()
                a.set_ylabel("dB")
            fig.tight_layout()
            os.makedirs(plot_dir, exist_ok=True)
            fig.savefig(os.path.join(plot_dir, "decim4_response.png"))
            print(f"  plot: {os.path.join(plot_dir, 'decim4_response.png')}")
        except Exception as exc:  # plots are optional
            print(f"  (no plot: {exc!r})")

    print("3. Fixed point")
    g2 = int(np.abs(H2).sum())
    g1 = int(np.abs(H1).sum())
    print(f"  sum|h|: FIR2 {g2 / 2 ** FIR2_SHIFT:.4f}, FIR1a {g1 / 2 ** FIR1A_SHIFT:.4f}")
    max_mid = -(-(g2 * 2 ** (IN_W - 1)) // 2 ** (FIR2_SHIFT - MID_FRAC))
    c.check(max_mid < 2 ** (MID_W - 1),
            f"FIR2 output fits MID_W={MID_W} bits without saturation (max {max_mid})")
    pre1 = 2 * 2 ** (MID_W - 1)
    c.check(pre1 <= 2 ** 26, "FIR1a pre-adder sum fits the 27-bit DSP48E2 A/D port")
    acc1_max = g1 * 2 ** (MID_W - 1)
    print(f"  FIR1a accumulator needs {int(np.ceil(np.log2(acc1_max))) + 1} bits")
    worst = worst_case_input()
    out, sat, _ = decimate_rail(worst)
    c.check(bool(sat.any()), "worst-case pattern (sign of the composite taps) drives the output into saturation")
    # SQNR: bit-exact against float on the same integer input
    rng = np.random.default_rng(7)
    n = 1 << 16
    t = np.arange(n)
    amp = 0.7 * 2 ** (IN_W - 1)
    xi = np.round(amp * np.cos(2 * np.pi * 0.0371 * t) + rng.normal(0, 30, n)).astype(np.int64)
    xq = np.round(amp * np.sin(2 * np.pi * 0.0371 * t) + rng.normal(0, 30, n)).astype(np.int64)
    oi, si, first_e = decimate_rail(xi)
    oq, sq, _ = decimate_rail(xq)
    fi = float_chain(xi.astype(float), f2, f1, first_e, len(oi))
    fq = float_chain(xq.astype(float), f2, f1, first_e, len(oq))
    err = (oi - fi) + 1j * (oq - fq)
    err_dbfs = 10 * np.log10(np.mean(np.abs(err) ** 2) / 2 ** (2 * (OUT_W - 1)))
    bound = 0.5 + g1 / 2 ** FIR1A_SHIFT * 0.5 / 2 ** MID_FRAC
    maxerr = max(np.max(np.abs(oi - fi)), np.max(np.abs(oq - fq)))
    c.check(not (si.any() or sq.any()), "SQNR test signal does not saturate")
    c.check(maxerr <= bound + 1e-9,
            f"bit-exact vs scipy float: max error {maxerr:.3f} LSB <= rounding bound {bound:.3f} LSB")
    c.check(err_dbfs <= ADC_FLOOR_DBFS - 20,
            f"fabric quantization noise {err_dbfs:.1f} dBFS <= ADC floor {ADC_FLOOR_DBFS:.0f} - 20 dB")

    print("4. Flush length")
    c.check(SPAN == 139, f"composite window {SPAN} input samples")
    c.check(FLUSH_BEATS == 17, f"FLUSH_BEATS = {FLUSH_BEATS} with output lanes {OUT_PHASE}/{OUT_PHASE + 4}")
    for ph in range(4):
        print(f"  output lanes {ph}/{ph + 4}: {flush_beats(out_phase=ph)} beats")
    c.check(flush_beats(out_phase=0) == 18, "lanes 0/4 would need 18 beats")

    print("5. Group delay")
    gd_in = (len(H2) - 1) // 2 + 2 * ((len(H1) - 1) // 2)
    print(f"  fabric filter: {gd_in} input samples = {gd_in / 256e6 * 1e9:.2f} ns "
          f"= {gd_in / 4:.2f} output samples; HDL pipeline {PIPE} clocks")
    print(f"  filtered synced-start latency: 11 + {FLUSH_BEATS} + {PIPE} = "
          f"{11 + FLUSH_BEATS + PIPE} tile clocks (11 from KB-1)")
    c.check(gd_in == 69, "fabric group delay 69 input samples")
    return c.fails


def float_chain(x, f2, f1, first_e, nout):
    """scipy.signal reference: same decimation phase as the model."""
    from scipy import signal
    y2 = signal.upfirdn(f2, x, down=2)          # y2[k]: newest index 2k
    y1 = signal.upfirdn(f1, y2[1:], down=2)     # newest y2 index 1+2q -> e = 2+4q
    # y1[q] has newest input index e = 4q + 2; start where the model starts
    q0 = (first_e - 2) // 4
    return y1[q0:q0 + nout]


def worst_case_input():
    """Input that maximises one output: sign of the composite impulse response."""
    x = np.zeros(SPAN + 64, dtype=np.int64)
    # composite taps on input index, newest first
    up1 = np.zeros(2 * (len(H1) - 1) + 1)
    up1[::2] = H1
    comp = np.convolve(H2.astype(float), up1)
    e = SPAN - 1 + 8
    while e % 4 != OUT_PHASE % 4:
        e += 1
    for j, h in enumerate(comp):
        x[e - j] = (2 ** (IN_W - 1) - 1) if h >= 0 else -(2 ** (IN_W - 1))
    return x


# --------------------------------------------------------------------------
# Simulation vectors
def vector_cases(seed=1, long_beats=20000):
    """Stimulus segments: (name, i_beats, q_beats, valid, mode)."""
    rng = np.random.default_rng(seed)
    fs = 2 ** (IN_W - 1)
    segs = []

    def seg(name, i, q, v=None, mode=1):
        i = np.asarray(i, dtype=np.int64).reshape(-1, LANES_IN)
        q = np.asarray(q, dtype=np.int64).reshape(-1, LANES_IN)
        v = np.ones(len(i), bool) if v is None else np.asarray(v, bool)
        segs.append((name, i, q, v, np.full(len(i), mode, bool)))

    def gap(n, mode=1):
        junk = rng.integers(-fs, fs, size=(n, LANES_IN))
        seg("gap", junk, -junk, np.zeros(n, bool), mode)

    gap(8)
    # impulse in every lane, I and Q (opposite sign on Q)
    for lane in range(LANES_IN):
        i = np.zeros((40, LANES_IN), np.int64)
        i[20, lane] = 20000
        seg(f"impulse lane {lane}", i, -i)
        gap(3)
    seg("dc", np.full((60, LANES_IN), 12345), np.full((60, LANES_IN), -23456))
    step = np.zeros((60, LANES_IN), np.int64)
    step[25:] = fs - 1
    seg("full-scale step", step, -step - 1)
    gap(2)
    n = 400 * LANES_IN
    t = np.arange(n)
    for name, f in (("passband tone", 0.05), ("transition tone", 0.115),
                    ("alias-band tone", 0.19), ("alias-band tone 2", 0.37)):
        ph = 2 * np.pi * f * t + rng.uniform(0, 6.28)
        seg(name, np.round(0.9 * fs * np.cos(ph)), np.round(0.9 * fs * np.sin(ph)))
        gap(1)
    w = worst_case_input()
    wb = np.concatenate([w, np.zeros((-len(w)) % LANES_IN, np.int64)])
    seg("worst-case +", np.tile(wb, 3), -np.tile(wb, 3) - 1)
    sq = np.tile(np.repeat([fs - 1, -fs], 4 * 3), 40)
    seg("full-scale square", sq, sq[::-1].copy())
    # flush: gaps of 1, 2, 17, 18 and long, with stale random history
    for g in (1, 2, 17, 18, 300):
        r = rng.integers(-fs, fs, size=(30, LANES_IN))
        seg(f"pre-gap {g}", r, r[::-1])
        gap(g)
    # valid pattern with short dropouts inside a stream
    r = rng.integers(-fs, fs, size=(200, LANES_IN))
    v = np.ones(200, bool)
    v[[40, 41, 90, 150, 151, 152]] = False
    seg("dropouts", r, -r, v)
    gap(PIPE + 3)          # let the filtered pipeline drain before the mode changes
    # bypass (direct mode), then back to filtered
    r = rng.integers(-fs, fs, size=(120, LANES_IN))
    gap(12, mode=0)
    seg("bypass", r, r[:, ::-1], mode=0)
    r2 = r.copy()
    r2[50:53] = 0
    seg("bypass dropouts", r2, r2, np.r_[np.ones(50, bool), np.zeros(3, bool), np.ones(67, bool)], mode=0)
    gap(12, mode=0)
    gap(12, mode=1)
    # long random: white full-scale uniform, then gaussian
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
    m = np.concatenate([s[4] for s in segs])
    res = run_beats(i, q, v, m)
    os.makedirs(out_dir, exist_ok=True)
    mask = (1 << IN_W) - 1
    with open(os.path.join(out_dir, "decim4_in.hex"), "w") as fh:
        for c in range(len(v)):
            words = [int(m[c]), int(v[c])] + [int(x) & mask for x in i[c]] + [int(x) & mask for x in q[c]]
            fh.write(f"{words[0]:x} {words[1]:x} " + " ".join(f"{w:04x}" for w in words[2:]) + "\n")
    with open(os.path.join(out_dir, "decim4_exp.hex"), "w") as fh:
        for (c, mode, i0, i1, q0, q1, sat) in res:
            fh.write(f"{c:08x} {mode:x} {i0 & mask:04x} {i1 & mask:04x} {q0 & mask:04x} {q1 & mask:04x} {sat:x}\n")
    # segment map for readable testbench failures
    with open(os.path.join(out_dir, "decim4_segments.txt"), "w") as fh:
        c0 = 0
        for name, si, *_ in segs:
            fh.write(f"{c0} {c0 + len(si) - 1} {name}\n")
            c0 += len(si)
    nsat = sum(r[6] for r in res)
    print(f"vectors: {len(v)} input beats, {len(res)} output beats "
          f"({sum(1 for r in res if r[1] == 0)} bypass, {nsat} saturated) -> {out_dir}")
    print(f"VECTORS {len(v)} {len(res)}")
    return len(v), len(res)


# --------------------------------------------------------------------------
def main(argv):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--verify", action="store_true")
    p.add_argument("--plot-dir", default=None)
    p.add_argument("--gen-vh", action="store_true", help="write hdl/decim4_iq_coefs.vh")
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

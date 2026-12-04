"""How noisy a camera clip is, compared with the noise model the denoiser was tuned on.

The denoiser's thresholds are set in units of the camera's noise as testset/noise_model.json gives
it, fitted on one gig's footage. Other gigs differ (ISO, light): across 16 R50 V clips from different
gigs the luma noise in the shadows ranged from about 0.65x to 1.7x the model's (records/speed_log.md,
2026-12-03). measure() estimates that factor for a clip in about 4-7 s at 4K on the PC:

* 6 frames (3 at 30 % and 3 at 70 % of the clip) go through the denoiser's own colour and
  noise-equalising transforms, where the model's noise has unit strength at every brightness;
* in each 16x16 block of the brightness plane, Immerkaer's fast noise estimate (a 3x3 Laplacian
  kernel; it responds to noise far more than to smooth picture);
* per brightness band, the 10th percentile over blocks, i.e. the flattest blocks, where the estimate
  is mostly noise; the same on frames of the model's own synthetic noise (same grain size and colour)
  gives the reference, so the ratio is the clip's noise relative to the model's;
* only the shadows (DaVinci Intermediate below 0.14), where the model was fitted and gig footage has
  plenty of flat dark background. Above that the model extrapolates and real noise falls well below it.

Texture in every block makes the estimate high (a scene with no flat area anywhere), so it is used
to choose settings with margin, not as an exact number.
"""

from __future__ import annotations

import os
import subprocess
from pathlib import Path

import numpy as np
from scipy import ndimage

from . import colour_pipeline as cp

B = 16                                       # block size
EDGES = np.array([0.0, 0.05, 0.08, 0.11, 0.14])   # DI brightness bands used (the model's fitted range)
Q = 10                                       # percentile of the blocks' estimates (the flattest)
MIN_BLOCKS = 5000                            # fewer shadow blocks than this: no estimate
_K = np.array([[1, -2, 1], [-2, 4, -2], [1, -2, 1]], np.float32)
_ref = None


def _blocks(di: np.ndarray):
    """Per block of one DI frame: brightness, and the noise estimate on the equalised brightness plane."""
    from . import denoisers
    z = denoisers.noise_transform().forward(di)[..., 0]
    c = np.abs(ndimage.convolve(z, _K, mode="nearest"))
    h, w = (z.shape[0] // B) * B, (z.shape[1] // B) * B
    sig = (np.sqrt(np.pi / 2) / 6) * c[:h, :w].reshape(h // B, B, w // B, B).mean((1, 3))
    lvl = di[:h, :w].mean(-1).reshape(h // B, B, w // B, B).mean((1, 3))
    return lvl.ravel(), sig.ravel()


def _bands(lvl, sig):
    """Per band: the Q-th percentile of the estimates (nan with under 200 blocks), and the block count."""
    p, n = [], []
    for a, b in zip(EDGES[:-1], EDGES[1:]):
        m = (lvl >= a) & (lvl < b)
        n.append(int(m.sum()))
        p.append(np.percentile(sig[m], Q) if m.sum() >= 200 else np.nan)
    return np.array(p), np.array(n)


def reference():
    """The estimate per band on the model's own synthetic noise over a flat ramp (fixed seed)."""
    global _ref
    if _ref is None:
        from .noise_model import NoiseModel
        model = NoiseModel.load(Path(__file__).resolve().parents[1] / "testset" / "noise_model.json")
        h, w, n = 1080, 1920, 4
        ramp = np.broadcast_to(np.linspace(0, EDGES[-1] + 0.02, w, dtype=np.float32)[None, :, None], (h, w, 3))
        clean = np.broadcast_to(ramp, (n, h, w, 3)).copy()
        noisy = clean + model.synthesise_sequence(clean, np.random.default_rng(0))
        lv, sg = zip(*(_blocks(f) for f in noisy))
        _ref = _bands(np.concatenate(lv), np.concatenate(sg))[0]
    return _ref


def _frames(path, seconds, n, color_range):
    """n frames from `seconds` in, as C-Log3 / Cinema Gamut RGB 16-bit codes (as lab.video_io decodes
    them, before scaling to 0..1)."""
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                            "-of", "csv=p=0", str(path)], capture_output=True, text=True, check=True).stdout
    w, h = (int(x) for x in probe.strip().split(",")[:2])
    vf = (f"scale=in_color_matrix=bt709:in_range={color_range}:out_range=pc"
          ":flags=accurate_rnd+full_chroma_int+bicubic,format=rgb48le")
    raw = subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-ss", f"{seconds:.3f}", "-i", str(path), "-vf", vf,
                          "-frames:v", str(n), "-f", "rawvideo", "-pix_fmt", "rgb48le", "-"],
                         capture_output=True, check=True).stdout
    return np.frombuffer(raw, "<u2").reshape(-1, h, w, 3)


_lut = None


def _to_dwgdi(codes: np.ndarray) -> np.ndarray:
    """16-bit C-Log3 / Cinema Gamut codes -> DWG/DI, as colour_pipeline.clog3cg_to_dwgdi(codes / 65535)
    gives it, bit for bit: the C-Log3 curve comes from a table of its value at each of the 65536 codes
    (the same float32 input and float64 maths), which is about 25 times faster than evaluating both of
    its branches for every sample."""
    global _lut
    if _lut is None:
        _lut = cp.clog3_decode(np.arange(65536, dtype=np.uint16).astype(np.float32) / 65535.0)
    return cp.di_encode(cp.apply_matrix(_lut[codes], cp.M_CG_TO_DWG)).astype(np.float32)


def _memory_gb() -> float:
    """The machine's memory in GB (0 if unknown)."""
    try:
        if os.name == "nt":
            import ctypes

            class MS(ctypes.Structure):
                _fields_ = [("len", ctypes.c_ulong), ("load", ctypes.c_ulong), ("total", ctypes.c_ulonglong),
                            ("avail", ctypes.c_ulonglong), ("pt", ctypes.c_ulonglong), ("pa", ctypes.c_ulonglong),
                            ("vt", ctypes.c_ulonglong), ("va", ctypes.c_ulonglong), ("ve", ctypes.c_ulonglong)]
            m = MS(); m.len = ctypes.sizeof(MS)
            return m.total / 2**30 if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(m)) else 0.0
        return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30
    except (OSError, ValueError, AttributeError):
        return 0.0


def measure(path, duration: float, color_range: str = "pc", positions=(0.3, 0.7), n=3):
    """(factor, shadow blocks): the clip's luma noise relative to the model's, or (None, blocks) when
    the clip has too little shadow to measure (fewer than MIN_BLOCKS blocks)."""
    # The two stretches decode at the same time, and frames go through the transforms several at a
    # time (numpy and scipy let go of Python's lock in their loops); the result is the same as one at
    # a time. At 4K on an i5-13500 a measurement took 5.5 s with 3 at a time and 4.1 with all 6, but
    # peak memory went from 3.7 to 6.2 GB (with the reference), so 6 only with 24 GB or more.
    from concurrent.futures import ThreadPoolExecutor
    nw = int(os.environ.get("CLIP_NOISE_THREADS", 6 if _memory_gb() >= 24 else 3))
    with ThreadPoolExecutor(1) as bg:
        ref = bg.submit(reference)       # the first call builds it (about 5 s), alongside the clip's frames
        with ThreadPoolExecutor(len(positions)) as ex:
            frames = [fr for fs in ex.map(lambda f: _frames(path, duration * f, n, color_range), positions) for fr in fs]
        with ThreadPoolExecutor(nw) as ex:
            lv, sg = zip(*ex.map(lambda fr: _blocks(_to_dwgdi(fr)), frames))
        ref.result()
    got, cnt = _bands(np.concatenate(lv), np.concatenate(sg))
    ok = ~np.isnan(got)
    if cnt[ok].sum() < MIN_BLOCKS:
        return None, int(cnt.sum())
    ratio = got[ok] / reference()[ok]
    return float(np.average(ratio, weights=cnt[ok])), int(cnt[ok].sum())

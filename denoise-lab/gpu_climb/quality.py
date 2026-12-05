"""Quality guard for the GPU climb: PSNR against the clean picture on three synthetic 1080p scenes,
over frames 3-9 (full temporal support), overall and on the worst 5 % of 64x64 regions.
  A: the benchmark's slow smooth pan.
  B: multi-scale texture panning (5, 2) px/frame with a textured square moving (-4, 3) px/frame.
  C: texture under a smooth, uneven, sub-pixel flow of up to ~9 px/frame. This is the sensitive one:
     search_range=1 loses 0.58 dB on it.
A change passes if every scene stays within 0.05 dB overall and 0.15 dB worst-5 % of the baseline.

Usage (from denoise-lab/):
    python gpu_climb/quality.py [denoiser] [--params JSON] [--save NAME] [--vs NAME]"""
import json, sys
from pathlib import Path
import numpy as np
from scipy.ndimage import gaussian_filter, map_coordinates

LAB = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LAB))
from lab import denoisers  # noqa: E402
from lab.noise_model import NoiseModel  # noqa: E402

OUT = Path.home() / ".cache" / "gpu_climb"
OUT.mkdir(parents=True, exist_ok=True)
H, W, T = 1080, 1920, 13


def scene_a():
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
    fr = []
    for k in range(T):
        x = xx + 2.0 * k
        b = 0.1 + 0.05 * np.sin(x / 37.0) * np.cos(yy / 23.0) + 0.03 * np.sin((x + yy) / 5.0)
        fr.append(np.stack([b * 1.1, b, b * 0.8], -1))
    return np.array(fr, np.float32)


def scene_b():
    rng = np.random.default_rng(7)
    pad = 160
    big = np.zeros((H + 2 * pad, W + 2 * pad, 3), np.float32)
    for s, a in [(1.0, 0.02), (3.0, 0.04), (12.0, 0.08)]:
        n = gaussian_filter(rng.standard_normal(big.shape[:2]).astype(np.float32), s)
        big += a * (n / n.std())[..., None] * np.array([1.0, 0.9, 1.1], np.float32)
    big += 0.15
    obj = 0.25 + 0.06 * gaussian_filter(rng.standard_normal((200, 200)).astype(np.float32), 1.5) / 0.1
    fr = []
    for k in range(T):
        f = big[pad + 2 * k: pad + 2 * k + H, pad + 5 * k: pad + 5 * k + W].copy()
        oy, ox = 400 + 3 * k, 900 - 4 * k
        f[oy:oy + 200, ox:ox + 200] = obj[..., None] * np.array([1.2, 0.8, 0.6], np.float32)
        fr.append(f)
    return np.clip(np.array(fr, np.float32), 0.0, 1.0)


def scene_c():
    rng = np.random.default_rng(11)
    pad = 200
    hh, ww = H + 2 * pad, W + 2 * pad
    tex = np.zeros((hh, ww), np.float32)
    for sg, a in [(0.8, 0.03), (2.5, 0.05), (8.0, 0.08)]:
        n = gaussian_filter(rng.standard_normal((hh, ww)).astype(np.float32), sg)
        tex += a * n / n.std()
    tex += 0.2
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
    fx = 6.0 * np.sin(yy / 300.0) + 3.0 * np.cos(xx / 410.0)
    fy = 4.0 * np.cos(xx / 260.0) - 2.0 * np.sin(yy / 190.0)
    fr = []
    for k in range(T):
        f = map_coordinates(tex, [yy + pad + fy * (k - 6), xx + pad + fx * (k - 6)], order=1, mode="reflect")
        fr.append(np.stack([f * 1.1, f, f * 0.85], -1))
    return np.clip(np.array(fr, np.float32), 0.0, 1.0)


def metrics(out, clean):
    o, c = out[3:10], clean[3:10]
    mse = ((o - c) ** 2).mean(axis=(0, 3))
    whole = 10 * np.log10(1.0 / mse.mean())
    r = mse[: H // 64 * 64, : W // 64 * 64].reshape(H // 64, 64, W // 64, 64).mean(axis=(1, 3)).ravel()
    worst = np.sort(r)[-max(1, len(r) // 20):]
    return round(float(whole), 3), round(float(10 * np.log10(1.0 / worst.mean())), 3)


arg = lambda k: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else None
name = sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith("--") else "gpu_blend"
model = NoiseModel.load(LAB / "testset" / "noise_model.json")
params = json.loads(arg("--params") or "{}")
res = {}
for sname, fn in [("A", scene_a), ("B", scene_b), ("C", scene_c)]:
    clean = fn()
    noisy = clean + model.synthesise_sequence(clean, np.random.default_rng(1))
    res[sname] = metrics(denoisers.run(name, noisy, **params), clean)
    print(f"scene {sname}: PSNR {res[sname][0]:.3f} dB, worst 5% {res[sname][1]:.3f} dB", flush=True)
if arg("--save"):
    (OUT / f"q_{arg('--save')}.json").write_text(json.dumps(res))
if arg("--vs"):
    ref = json.loads((OUT / f"q_{arg('--vs')}.json").read_text())
    ok = all(res[s][0] >= ref[s][0] - 0.05 and res[s][1] >= ref[s][1] - 0.15 for s in res)
    print("vs", arg("--vs"), {s: (round(res[s][0] - ref[s][0], 3), round(res[s][1] - ref[s][1], 3)) for s in res},
          "OK" if ok else "FAIL")

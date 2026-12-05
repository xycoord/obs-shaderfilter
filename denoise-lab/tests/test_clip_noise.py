"""Checks lab/clip_noise.py's estimate: on the noise model's own synthetic noise scaled by k, over
shadows with some smooth shading (not a flat field), it must give k within 10 %.

Usage (from denoise-lab/, with the venv's Python):  python tests/test_clip_noise.py
"""
import sys
from pathlib import Path

import numpy as np

LAB = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LAB))
from lab import clip_noise  # noqa: E402
from lab.noise_model import NoiseModel  # noqa: E402

model = NoiseModel.load(LAB / "testset" / "noise_model.json")
h, w, n = 1080, 1920, 3
yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
shade = 0.02 + 0.11 * xx / w + 0.01 * np.sin(yy / 90.0)          # DI 0.02-0.13, gently shaded
clean = np.broadcast_to(np.stack([shade * 1.05, shade, shade * 0.9], -1), (n, h, w, 3)).copy()
noise = model.synthesise_sequence(clean, np.random.default_rng(5))
for k in (0.6, 1.0, 1.7):
    lv, sg = zip(*(clip_noise._blocks(f) for f in clean + k * noise))
    got, cnt = clip_noise._bands(np.concatenate(lv), np.concatenate(sg))
    ok = ~np.isnan(got)
    est = float(np.average(got[ok] / clip_noise.reference()[ok], weights=cnt[ok]))
    print(f"noise x{k}: estimated x{est:.2f}")
    assert abs(est / k - 1) < 0.1, f"noise x{k} estimated as x{est:.2f}"
print("OK")

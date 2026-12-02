"""Real-footage guard for changes to the GPU denoiser's algorithm (the synthetic quality.py can't show
real noise, stage light or real motion).

Uses the PC's real test items (testset/pc_annlui, built from the Ann Lui gig's camera files with
lab/realset.py and the motion windows' prep script; git-ignored):
- 10 static items: the lab's real gain (the denoised frame against the same static area one GOP
  later, as score.py's real part), per item and mean;
- three 13-frame 4K windows from the middle of performances: the middle frame's change against a
  saved baseline, over the whole frame, in the moving areas (where the input changes well beyond
  noise) and in the still ones, with the most-changed 5 % of 32x32 blocks; and side-by-side crops
  (baseline | new | difference x8) of the three most-changed places, to look at.

Usage (from denoise-lab/):
    python gpu_climb/real_guard.py --save base          # before the change
    python gpu_climb/real_guard.py --vs base [--crops]  # after it (with the change switched on)
Outputs and crops go to ~/.cache/gpu_climb/real_<name>*."""
import json
import os
import sys
import time
from pathlib import Path

import numpy as np
from scipy import ndimage

LAB = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LAB))
from lab import denoisers, metrics, realset  # noqa: E402

arg = lambda k: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else None
CACHE = Path.home() / ".cache" / "gpu_climb"
CACHE.mkdir(parents=True, exist_ok=True)
D = LAB / "testset" / "pc_annlui"
name = arg("--save") or "current"
params = json.loads(os.environ.get("PARAMS", "{}"))


def psnr(a, b, m=None):
    d = (a - b) ** 2
    mse = d[m].mean() if m is not None else d.mean()
    return 10 * np.log10(1.0 / max(float(mse), 1e-20))


res = {"real": {}, "motion": {}, "seconds": {}}
items = json.loads((D / "meta.json").read_text())["real"]
for item in items:
    z = np.load(D / "real" / f"{item}.npz")
    window = z["window"].astype(np.float32)
    o = denoisers.run("gpu_blend", window, **params)
    res["real"][item] = metrics.evaluate_real(o[realset.HALF], window[realset.HALF], z["later"], z["mask"])["gain_db"]
res["real_mean"] = float(np.mean(list(res["real"].values())))
print(f"static real gain: mean {res['real_mean']:+.3f} dB  ({', '.join(f'{v:+.2f}' for v in res['real'].values())})")

mids = {}
for f in sorted((D / "real").glob("motion_*.npy")):
    x = np.load(f)
    denoisers.run("gpu_blend", x[:3], **params)          # warm-up
    t0 = time.perf_counter()
    o = denoisers.run("gpu_blend", x, **params)
    res["seconds"][f.stem] = time.perf_counter() - t0
    mids[f.stem] = o[6]
    np.save(CACHE / f"real_{name}_{f.stem}.npy", o[6].astype(np.float32))

if arg("--save"):
    (CACHE / f"real_{name}.json").write_text(json.dumps(res, indent=2))
    print(f"saved as {name}")

base = arg("--vs")
if base:
    b = json.loads((CACHE / f"real_{base}.json").read_text())
    print(f"static real gain vs {base}: {res['real_mean'] - b['real_mean']:+.3f} dB mean; per item "
          + ", ".join(f"{res['real'][k] - b['real'][k]:+.2f}" for k in items)
          + f"; worst {min(res['real'][k] - b['real'][k] for k in items):+.3f}")
    for f in sorted((D / "real").glob("motion_*.npy")):
        x = np.load(f, mmap_mode="r")
        lum = np.asarray(x[[5, 6, 7]]).mean(-1)
        moving = ndimage.gaussian_filter(np.abs(lum[2] - lum[0]), 3) > 0.02
        ob = np.load(CACHE / f"real_{base}_{f.stem}.npy")
        on = mids[f.stem]
        blk = ((on - ob) ** 2).mean(-1)
        h32, w32 = blk.shape[0] // 32, blk.shape[1] // 32
        bm = blk[:h32 * 32, :w32 * 32].reshape(h32, 32, w32, 32).mean((1, 3))
        worst5 = 10 * np.log10(1.0 / max(float(np.sort(bm.ravel())[-max(1, bm.size // 20):].mean()), 1e-20))
        print(f"{f.stem} ({moving.mean():.0%} moving; {res['seconds'][f.stem]:.2f} s against {b['seconds'][f.stem]:.2f}): "
              f"change against {base}: PSNR whole {psnr(on, ob):.1f} dB, moving {psnr(on, ob, moving):.1f}, "
              f"still {psnr(on, ob, ~moving):.1f}, most-changed 5 % of blocks {worst5:.1f}; largest {np.abs(on - ob).max():.3f}")
        if "--crops" in sys.argv:
            from PIL import Image
            for i, idx in enumerate(np.argsort(bm.ravel())[::-1][:3]):
                by, bx = divmod(int(idx), w32)
                cy, cx = min(max(by * 32 + 16 - 96, 0), on.shape[0] - 192), min(max(bx * 32 + 16 - 96, 0), on.shape[1] - 192)
                tiles = [ob[cy:cy + 192, cx:cx + 192], on[cy:cy + 192, cx:cx + 192]]
                tiles.append(np.clip(0.5 + 8 * (tiles[1] - tiles[0]), 0, 1))
                img = np.concatenate([np.clip(t, 0, 1) for t in tiles], 1)
                p = CACHE / f"real_{name}_vs_{base}_{f.stem}_{i}.png"
                Image.fromarray((img * 255).astype(np.uint8)).resize((576 * 2, 192 * 2), Image.NEAREST).save(p)
                print(f"   crop {i}: ({cx},{cy}) -> {p}")

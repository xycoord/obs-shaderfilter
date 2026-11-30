"""Speed measure for the GPU climb: median seconds per megapixel-frame of gpu_blend on 13 synthetic
frames at 1080p and 4K (the same frames bench_laptop.py uses).

Usage (from denoise-lab/):
    python gpu_climb/climb.py [--repeats N] [--save NAME] [--vs NAME]
--save keeps this run's output in ~/.cache/gpu_climb/out_NAME_<w>.npy; --vs reports the largest
difference from a saved output (0 means the change kept the output bit-identical)."""
import statistics, sys, time
from pathlib import Path
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from bench_laptop import synthetic  # noqa: E402
from lab import denoisers  # noqa: E402

CACHE = Path.home() / ".cache" / "gpu_climb"
CACHE.mkdir(parents=True, exist_ok=True)
arg = lambda k: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else None
reps = int(arg("--repeats") or 5)

for (h, w) in [(1080, 1920), (2160, 3840)]:
    x = synthetic(13, h, w)
    mp = x.shape[0] * h * w / 1e6
    denoisers.run("gpu_blend", x[:3])  # warm-up: shader compilation
    times, out = [], None
    for _ in range(reps if h < 2000 else max(reps - 2, 1)):
        t0 = time.perf_counter()
        out = denoisers.run("gpu_blend", x)
        times.append((time.perf_counter() - t0) / mp)
    note = ""
    if arg("--save"):
        np.save(CACHE / f"out_{arg('--save')}_{w}.npy", out)
    if arg("--vs"):
        ref = np.load(CACHE / f"out_{arg('--vs')}_{w}.npy", mmap_mode="r")
        note = f"  max diff vs {arg('--vs')}: {float(np.max(np.abs(out - ref))):.2e}"
    print(f"{w}x{h}: median {statistics.median(times):.4f} s/MP  "
          f"(min {min(times):.4f} max {max(times):.4f}){note}", flush=True)
    del x, out

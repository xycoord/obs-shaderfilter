"""Where gpu_blend's time goes: runs it once on 13 synthetic 1080p frames (or 4K with --4k) with
GIGDENOISE_PROFILE=1, which runs each GPU stage on its own and waits for it, and prints seconds per
stage. Stages run one at a time here, so the total is larger than a normal run's.

Usage (from denoise-lab/):  python gpu_climb/profile.py [--4k]"""
import os, sys
from pathlib import Path
os.environ["GIGDENOISE_PROFILE"] = "1"
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gigdenoise_gpu  # noqa: E402
from bench_laptop import synthetic  # noqa: E402
from lab import denoisers  # noqa: E402

h, w = (2160, 3840) if "--4k" in sys.argv else (1080, 1920)
x = synthetic(13, h, w)
denoisers.run("gpu_blend", x[:3])
gigdenoise_gpu.profile()
denoisers.run("gpu_blend", x)
p = gigdenoise_gpu.profile()
counts = {k: p.pop(k) for k in ("calls", "imported_in", "imported_out") if k in p}
total = sum(p.values())
for k, v in sorted(p.items(), key=lambda kv: -kv[1]):
    print(f"{k:14s} {v:7.3f} s  {100 * v / total:5.1f} %")
print(f"{'total':14s} {total:7.3f} s   tiles: {counts}")

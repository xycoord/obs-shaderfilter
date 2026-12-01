"""Full-resolution motion search time: runs gpu_blend on 13 synthetic frames (1080p, or 4K with
--4k) with GIGDENOISE_PROFILE=1 several times and prints the median seconds spent in the level-0
search, the stage that dominates. Quicker and steadier than climb.py for search-only changes.

Usage (from denoise-lab/):  python gpu_climb/search_time.py [--4k] [--repeats N]"""
import os, statistics, sys
from pathlib import Path
os.environ["GIGDENOISE_PROFILE"] = "1"
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gigdenoise_gpu  # noqa: E402
from bench_laptop import synthetic  # noqa: E402
from lab import denoisers  # noqa: E402

arg = lambda k: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else None
h, w = (2160, 3840) if "--4k" in sys.argv else (1080, 1920)
x = synthetic(13, h, w)
denoisers.run("gpu_blend", x[:3])
gigdenoise_gpu.profile()
level0, rest = [], []
for _ in range(int(arg("--repeats") or 5)):
    denoisers.run("gpu_blend", x)
    p = gigdenoise_gpu.profile()
    s = {k: v for k, v in p.items() if k.startswith("search_w")}
    top = max(s, key=lambda k: int(k[8:]))
    level0.append(s[top])
    rest.append(sum(s.values()) - s[top])
print(f"{w}x{h} search level 0: median {statistics.median(level0) * 1e3:.1f} ms "
      f"(min {min(level0) * 1e3:.1f}), coarser levels {statistics.median(rest) * 1e3:.1f} ms")

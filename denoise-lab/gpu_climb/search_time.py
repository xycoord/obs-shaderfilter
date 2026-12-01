"""Time one GPU stage: runs gpu_blend on 13 synthetic frames (1080p, or 4K with --4k) with
GIGDENOISE_PROFILE=1 several times and prints the median seconds spent in that stage. Quicker and
steadier than climb.py for changes to one shader. By default it times the full-resolution motion
search (the search level that dominates); --stage NAME times another stage (e.g. degrain, blur).

Usage (from denoise-lab/):  python gpu_climb/search_time.py [--4k] [--repeats N] [--stage NAME]"""
import os, statistics, sys
from pathlib import Path
os.environ["GIGDENOISE_PROFILE"] = "1"
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gigdenoise_gpu  # noqa: E402
from bench_laptop import synthetic  # noqa: E402
from lab import denoisers  # noqa: E402

arg = lambda k: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else None
h, w = (2160, 3840) if "--4k" in sys.argv else (1080, 1920)
stage = arg("--stage")
if arg("--scene"):
    # One of quality.py's scenes (A, B or C) with the lab's noise, for timing a stage on motion
    # less uniform than the benchmark's pan. Only quality.py's definitions are run, not its main part.
    src = (Path(__file__).parent / "quality.py").read_text()
    ns = {"__file__": str(Path(__file__).parent / "quality.py")}
    exec(src[:src.index("\narg = lambda")], ns)
    from lab.noise_model import NoiseModel  # noqa: E402
    import numpy as np  # noqa: E402
    clean = ns[f"scene_{arg('--scene').lower()}"]()
    model = NoiseModel.load(Path(__file__).resolve().parents[1] / "testset" / "noise_model.json")
    x = clean + model.synthesise_sequence(clean, np.random.default_rng(1))
    h, w = x.shape[1:3]
else:
    x = synthetic(13, h, w)
denoisers.run("gpu_blend", x[:3])
gigdenoise_gpu.profile()
main, rest = [], []
for _ in range(int(arg("--repeats") or 5)):
    denoisers.run("gpu_blend", x)
    p = gigdenoise_gpu.profile()
    if stage:
        main.append(p.get(stage, 0.0))
        continue
    s = {k: v for k, v in p.items() if k.startswith("search_w")}
    top = max(s, key=lambda k: int(k[8:]))
    main.append(s[top])
    rest.append(sum(s.values()) - s[top])
what = stage or "search level 0"
tail = f", coarser levels {statistics.median(rest) * 1e3:.1f} ms" if rest else ""
print(f"{w}x{h} {what}: median {statistics.median(main) * 1e3:.1f} ms (min {min(main) * 1e3:.1f}){tail}")

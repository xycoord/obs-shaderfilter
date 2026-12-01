"""Checks denoise_clip.py end to end on a synthetic clip: its chunked, streamed output must be
exactly what one gpu_blend run over the whole clip gives (same frames, same order, nothing lost at
the chunk joins or the ends).

Makes a 3-second 1080p 10-bit 4:2:2 HEVC clip with noise (ffmpeg's testsrc2 + libx265), runs the
tool with --codec raw, and compares against decoding, converting and denoising the whole clip at
once. 72 frames: the tool's first chunk reads 48 frames and outputs 42, the last reads 24 more.

Usage (from denoise-lab/, with the venv's Python):  python tests/test_denoise_clip.py
"""
import subprocess
import sys
import tempfile
from pathlib import Path

import numpy as np

LAB = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(LAB))
import gigdenoise_gpu as g  # noqa: E402
from lab import denoisers  # noqa: E402

W, H, N = 1920, 1080, 72
with tempfile.TemporaryDirectory() as d:
    d = Path(d)
    src = d / "clip.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
                    f"testsrc2=size={W}x{H}:rate=24000/1001,noise=alls=12:allf=t+u",
                    "-frames:v", str(N), "-pix_fmt", "yuv422p10le", "-color_range", "pc",
                    "-c:v", "libx265", "-x265-params", "log-level=error", "-crf", "18", str(src)], check=True)
    subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(src), "--out", str(d), "--codec", "raw"], check=True)
    got = np.fromfile(d / "clip_dn.yuv", "<u2")

    raw = np.frombuffer(subprocess.run(["ffmpeg", "-v", "error", "-i", str(src), "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-"],
                                       capture_output=True, check=True).stdout, "<u2").reshape(N, -1)
    ny, nc = W * H, W // 2 * H
    rgb = np.empty((N, H, W, 3), np.float32)
    c = np.ascontiguousarray
    g.yuv422_to_rgb(c(raw[:, :ny]).reshape(N, H, W), c(raw[:, ny:ny + nc]).reshape(N, H, W // 2),
                    c(raw[:, ny + nc:]).reshape(N, H, W // 2), rgb, True)
    out = denoisers.gpu_blend(rgb, clog3_io=True)
    y, u, v = np.empty((N, H, W), np.uint16), np.empty((N, H, W // 2), np.uint16), np.empty((N, H, W // 2), np.uint16)
    g.rgb_to_yuv422(out, y, u, v)
    want = np.concatenate([y.reshape(N, -1), u.reshape(N, -1), v.reshape(N, -1)], 1).ravel()

    assert got.size == want.size, f"frame count: got {got.size / (ny + 2 * nc)}, want {N}"
    diff = np.abs(got.astype(np.int32) - want.astype(np.int32)).reshape(N, -1).max(1)
    bad = np.nonzero(diff)[0]
    print(f"{N} frames; frames that differ: {list(bad) if len(bad) else 'none'}; largest difference {diff.max()} codes")
    assert not len(bad), "the chunked output differs from a single run over the whole clip"
    print("OK")

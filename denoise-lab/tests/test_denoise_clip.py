"""Checks denoise_clip.py end to end on a synthetic clip: its chunked, streamed output must be
exactly what one gpu_blend_yuv run over the whole clip gives (same frames, same order, nothing lost
at the chunk joins or the ends), and within rounding of the CPU's Y'CbCr conversions.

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
    d = d_ = Path(d)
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
    c = np.ascontiguousarray
    Y, U, V = c(raw[:, :ny]).reshape(N, H, W), c(raw[:, ny:ny + nc]).reshape(N, H, W // 2), c(raw[:, ny + nc:]).reshape(N, H, W // 2)
    pack = lambda y, u, v: np.concatenate([y.reshape(N, -1), u.reshape(N, -1), v.reshape(N, -1)], 1).ravel()

    # 1. The tool (camera samples through the GPU, in chunks) against one gpu_blend_yuv run over the
    #    whole clip: must be identical. The tool reads ffmpeg's v210, which keeps samples within
    #    4..1019 (this clip's saturated synthetic colours go outside; camera C-Log3 doesn't), so its
    #    reference is the planes clipped the same way; with GIGDENOISE_V210=0 it reads the planes.
    def check(label, got, Y, U, V):
        want = pack(*denoisers.gpu_blend_yuv(Y, U, V, True))
        assert got.size == want.size, f"{label}: frame count: got {got.size / (ny + 2 * nc)}, want {N}"
        diff = np.abs(got.astype(np.int32) - want.astype(np.int32)).reshape(N, -1).max(1)
        bad = np.nonzero(diff)[0]
        print(f"{label}: {N} frames; frames that differ from a whole-clip run: {list(bad) if len(bad) else 'none'}; largest difference {diff.max()} codes")
        assert not len(bad), f"{label}: the chunked output differs from a single run over the whole clip"
    cl = lambda a: np.clip(a, 4, 1019)
    check("v210 input", got, cl(Y), cl(U), cl(V))
    import os
    r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(src), "--out", str(d / "planes"), "--codec", "raw"],
                       env={**os.environ, "GIGDENOISE_V210": "0"}, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr[-4000:]
    got_planes = np.fromfile(d / "planes" / "clip_dn.yuv", "<u2")
    check("planar input", got_planes, Y, U, V)

    # 2. The GPU's Y'CbCr conversions against the CPU ones (float RGB through gpu_blend), with the
    #    averaging switched off (thresholds near 0): the same maths, so they must agree. With it on,
    #    a rounding-level difference in the input can flip a motion vector on this clip's sharp
    #    synthetic edges, so that comparison is only reported (on real footage it stays within 2 codes).
    y, u, v = np.empty((N, H, W), np.uint16), np.empty((N, H, W // 2), np.uint16), np.empty((N, H, W // 2), np.uint16)
    rgb = np.empty((N, H, W, 3), np.float32)
    g.yuv422_to_rgb(Y, U, V, rgb, True)
    for label, kw in (("as used", {}), ("averaging off", dict(thsad=1e-4, thsadc=1e-4))):
        g.rgb_to_yuv422(denoisers.gpu_blend(rgb, clog3_io=True, **kw), y, u, v)
        ref = got_planes if not kw else pack(*denoisers.gpu_blend_yuv(Y, U, V, True, **kw))
        d = np.abs(ref.astype(np.int32) - pack(y, u, v).astype(np.int32))
        print(f"GPU vs CPU Y'CbCr conversions, {label}: largest difference {d.max()} codes, {np.mean(d > 0) * 100:.3f} % of samples differ")
    assert d.max() <= 1, "the GPU's Y'CbCr conversions differ from the CPU's"

    # 3. The editing codecs keep the colour: each tagged output, decoded, has the same mean Y, Cb and
    #    Cr as the raw output within half a code. (Tagging the output BT.709 without saying the input
    #    was BT.709 made ffmpeg convert from BT.601: skin went towards magenta, Y down 3-5 codes.)
    for codec in ("prores-fast", "prores-lt", "dnxhr"):
        out = d_ / f"clip_{codec}"
        r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(src), "--out", str(out), "--codec", codec],
                           capture_output=True, text=True)
        assert r.returncode == 0, f"denoise_clip.py --codec {codec} failed:\n{r.stdout[-2000:]}\n{r.stderr[-4000:]}"
        dec = np.frombuffer(subprocess.run(["ffmpeg", "-v", "error", "-i", str(out / "clip_dn.mov"), "-map", "0:v", "-f", "rawvideo",
                                            "-pix_fmt", "yuv422p10le", "-"], capture_output=True, check=True).stdout, "<u2")
        a, b = got.reshape(N, -1).astype(np.float64), dec.reshape(N, -1).astype(np.float64)
        means = [float(np.mean(b[:, s] - a[:, s])) for s in (slice(0, ny), slice(ny, ny + nc), slice(ny + nc, None))]
        print(f"{codec}: mean shift Y {means[0]:+.2f}, Cb {means[1]:+.2f}, Cr {means[2]:+.2f} codes")
        assert max(map(abs, means)) < 0.5, f"{codec} shifts the colour"
    print("OK")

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
                    "-frames:v", str(N), "-pix_fmt", "yuv422p10le", "-color_range", "pc", "-timecode", "01:00:00:00",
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
    def check(label, got, Y, U, V, **params):
        want = pack(*denoisers.gpu_blend_yuv(Y, U, V, True, **params))
        assert got.size == want.size, f"{label}: frame count: got {got.size / (ny + 2 * nc)}, want {N}"
        diff = np.abs(got.astype(np.int32) - want.astype(np.int32)).reshape(N, -1).max(1)
        bad = np.nonzero(diff)[0]
        print(f"{label}: {N} frames; frames that differ from a whole-clip run: {list(bad) if len(bad) else 'none'}; largest difference {diff.max()} codes")
        assert not len(bad), f"{label}: the chunked output differs from a single run over the whole clip"
    import importlib.util, os
    spec = importlib.util.spec_from_file_location("denoise_clip", LAB / "denoise_clip.py")
    dc = importlib.util.module_from_spec(spec); spec.loader.exec_module(dc)
    cl = lambda a: np.clip(a, 4, 1019)
    check("v210 input", got, cl(Y), cl(U), cl(V), **dc.PRESETS["strong"])
    r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(src), "--out", str(d / "planes"), "--codec", "raw"],
                       env={**os.environ, "GIGDENOISE_V210": "0"}, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr[-4000:]
    got_planes = np.fromfile(d / "planes" / "clip_dn.yuv", "<u2")
    check("planar input", got_planes, Y, U, V, **dc.PRESETS["strong"])
    # A lighter preset (fewer frames of context) chunks the same way.
    r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(src), "--out", str(d / "medium"), "--codec", "raw",
                        "--preset", "medium"], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr[-4000:]
    check("--preset medium", np.fromfile(d / "medium" / "clip_dn.yuv", "<u2"), cl(Y), cl(U), cl(V), **dc.PRESETS["medium"])
    # --preset auto with a given noise level above the model's: strong's frames and search, with the
    # averaging's thresholds raised by the level (its measuring is tests/test_clip_noise.py's).
    r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(src), "--out", str(d / "auto"), "--codec", "raw",
                        "--preset", "auto", "--noise", "1.5"], capture_output=True, text=True)
    assert r.returncode == 0, r.stderr[-4000:]
    m = 1.5
    check("--preset auto --noise 1.5", np.fromfile(d / "auto" / "clip_dn.yuv", "<u2"), cl(Y), cl(U), cl(V), **dc.PRESETS["strong"],
          thsad=300 * m, thsadc=450 * m, tex_lo=0.3 * m * m, tex_hi=1.0 * m * m)

    # 2. The GPU's Y'CbCr conversions against the CPU ones (float RGB through gpu_blend), with the
    #    averaging switched off (thresholds near 0): the same maths, so they must agree. With it on,
    #    a rounding-level difference in the input can flip a motion vector on this clip's sharp
    #    synthetic edges, so that comparison is only reported (on real footage it stays within 2 codes).
    y, u, v = np.empty((N, H, W), np.uint16), np.empty((N, H, W // 2), np.uint16), np.empty((N, H, W // 2), np.uint16)
    rgb = np.empty((N, H, W, 3), np.float32)
    g.yuv422_to_rgb(Y, U, V, rgb, True)
    for label, kw in (("as used", dc.PRESETS["strong"]), ("averaging off", dict(thsad=1e-4, thsadc=1e-4))):
        g.rgb_to_yuv422(denoisers.gpu_blend(rgb, clog3_io=True, **kw), y, u, v)
        ref = got_planes if label == "as used" else pack(*denoisers.gpu_blend_yuv(Y, U, V, True, **kw))
        d = np.abs(ref.astype(np.int32) - pack(y, u, v).astype(np.int32))
        print(f"GPU vs CPU Y'CbCr conversions, {label}: largest difference {d.max()} codes, {np.mean(d > 0) * 100:.3f} % of samples differ")
    # On Metal and Intel the colour planes are 16-bit floats by default (GIGDENOISE_HALF, see lib.rs
    # half_px): with no averaging to smooth it, their rounding shows as up to 3 codes in about 0.01 %
    # of samples of this clip (1 code with GIGDENOISE_HALF=0; on real footage with averaging, at most
    # 1 code in under 0.5 % of samples).
    half_default = "px" if ("(Metal)" in g.adapter() or "Intel" in g.adapter()) else ""
    half = os.environ.get("GIGDENOISE_DEGRAIN", half_default) == "px" \
        and os.environ.get("GIGDENOISE_HALF", "1") != "0"
    assert d.max() <= (3 if half else 1), "the GPU's Y'CbCr conversions differ from the CPU's"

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
        tag = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format_tags=comment", "-of", "default=nw=1:nk=1",
                              str(out / "clip_dn.mov")], capture_output=True, text=True).stdout.strip()
        assert tag.startswith("gigdenoise denoise_clip "), f"{codec}: no version stamp in the comment tag ({tag!r})"
    print(f"version stamp: {tag}")

    # 4. Selects (--edl): a file of the clip's full length in which the EDL's ranges are denoised
    #    exactly as in a whole-clip run (each decoded with its TR frames of context) and the rest is
    #    black. Two shots: source frames 10-19, and 40-45 named as a proxy of the clip would be.
    #    The EDL is given among the inputs, as dragging it onto a launcher does (same as --edl).
    edl = d_ / "cut.edl"
    edl.write_text("TITLE: test\nFCM: NON-DROP FRAME\n\n"
                   "001  AX       V     C        01:00:00:10 01:00:00:20 00:00:00:00 00:00:00:10\n"
                   "* FROM CLIP NAME: clip.mp4\n\n"
                   "002  AX       V     C        01:00:01:16 01:00:01:22 00:00:00:10 00:00:00:16\n"
                   "* FROM CLIP NAME: clip_proxy.mov\n")
    r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), str(edl), str(src), "--handles", "0",
                        "--out", str(d_ / "selects"), "--codec", "raw"], capture_output=True, text=True)
    assert r.returncode == 0, f"--edl failed:\n{r.stdout[-2000:]}\n{r.stderr[-4000:]}"
    sel = np.fromfile(d_ / "selects" / "clip.yuv", "<u2").reshape(-1, ny + 2 * nc)
    whole = got.reshape(N, -1)
    used = np.zeros(N, bool)
    used[10:20] = used[40:46] = True
    blk = np.concatenate([np.full(ny, 64), np.full(2 * nc, 512)]).astype(np.uint16)
    bad_used = [f for f in range(N) if used[f] and not np.array_equal(sel[f], whole[f])]
    bad_black = [f for f in range(N) if not used[f] and not np.array_equal(sel[f], blk)]
    print(f"--edl: {len(sel)} frames (clip {N}); used frames that differ from a whole-clip run: {bad_used or 'none'}; "
          f"others not black: {bad_black or 'none'}")
    assert len(sel) == N and not bad_used and not bad_black, "--edl output is wrong"

    # 5. prores-fast coded on the GPU (the default where it can be) gives prores_aw's packets, with the
    #    same timing, timecode and audio: whole clip and selects (black frames too), against
    #    GIGDENOISE_GPU_PRORES=0 (ffmpeg's encoder). 1080 rows end in a part macroblock row.
    def video_md5(f):
        r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(f), "-map", "0:v", "-c", "copy", "-f", "framemd5", "-"],
                           capture_output=True, text=True, check=True).stdout
        return "".join(l for l in r.splitlines(True) if not l.startswith("#"))

    def streams(f):
        r = subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-of", "flat", str(f)], capture_output=True, text=True).stdout
        return [l for l in r.splitlines() if "tags.encoder" not in l]

    for label, extra, name in (("whole clip", [str(src)], "clip_dn.mov"),
                               ("selects", [str(edl), str(src), "--handles", "0"], "clip.mov")):
        res = {}
        for gpu in ("1", "0"):
            out = d_ / f"gpu_prores_{gpu}_{name}"
            r = subprocess.run([sys.executable, str(LAB / "denoise_clip.py"), *extra, "--out", str(out), "--codec", "prores-fast"],
                               env={**os.environ, "GIGDENOISE_GPU_PRORES": gpu}, capture_output=True, text=True)
            assert r.returncode == 0, f"prores-fast ({label}, GIGDENOISE_GPU_PRORES={gpu}) failed:\n{r.stdout[-2000:]}\n{r.stderr[-4000:]}"
            res[gpu] = (video_md5(out / name), streams(out / name))
        same = res["1"][0] == res["0"][0]
        print(f"prores-fast on the GPU, {label}: video packets and timing {'identical to' if same else 'DIFFER from'} "
              f"ffmpeg's prores_aw; streams {'the same' if res['1'][1] == res['0'][1] else 'DIFFER'}")
        assert same and res["1"][1] == res["0"][1], f"GPU ProRes ({label}) differs from prores_aw"
    print("OK")

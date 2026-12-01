"""Denoise camera clips on the GPU and write files ready to edit in DaVinci Resolve.

For Canon R50 V clips (10-bit 4:2:2 HEVC, C-Log3 / Cinema Gamut). Each clip is denoised with the
lab's GPU temporal denoiser (gpu_blend) and written as an editing file, still in C-Log3 / Cinema
Gamut so grading works exactly as before, with the camera's audio, frame rate and timecode:

- Windows / Linux: DNxHR HQX (10-bit 4:2:2) .mov. Free Resolve on Windows can't open the camera's
  10-bit 4:2:2 HEVC but can open these. --no-denoise only converts, which is quicker.
- macOS: ProRes 422 HQ .mov, on the Mac's hardware ProRes encoder where ffmpeg has it. Free
  Resolve on a Mac opens the camera files itself, so there only the denoising is needed.

Usage (from denoise-lab/, with the venv's Python):
    python denoise_clip.py CLIP_OR_FOLDER [more ...] [--out FOLDER] [--codec dnxhr|prores]
                           [--no-denoise] [--start SECONDS] [--seconds SECONDS] [--overwrite]
Results go next to each clip (or into --out) as <name>_dn.mov (<name>_conv.mov with
--no-denoise). Needs ffmpeg and ffprobe on PATH.
"""
import argparse
import json
import platform
import queue
import subprocess
import sys
import threading
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lab import denoisers  # noqa: E402

TR = 6       # gpu_blend's temporal radius: frames of context each side of every output frame


def encoders():
    out = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    return {line.split()[1] for line in out.splitlines()[1:] if len(line.split()) > 1}


def codec_args(codec):
    """ffmpeg output options for the editing codec. Both are legal-range ("video levels") 10-bit
    4:2:2, which Resolve reads as such, giving the same picture as the camera's full-range file."""
    tags = ["-color_range", "tv", "-colorspace", "bt709"]
    if codec == "raw":                  # uncompressed yuv422p10le, for tests
        return ["-c:v", "rawvideo", "-f", "rawvideo"]
    if codec == "dnxhr":
        return ["-c:v", "dnxhd", "-profile:v", "dnxhr_hqx", *tags]
    if "prores_videotoolbox" in encoders():
        return ["-c:v", "prores_videotoolbox", "-profile:v", "hq", *tags]
    return ["-c:v", "prores_ks", "-profile:v", "3", *tags]


def probe(path):
    j = json.loads(subprocess.run(["ffprobe", "-v", "error", "-print_format", "json", "-show_streams",
                                   "-show_format", str(path)], capture_output=True, check=True).stdout)
    v = next(s for s in j["streams"] if s["codec_type"] == "video")
    tags = {**j.get("format", {}).get("tags", {}), **{k: x for s in j["streams"] for k, x in s.get("tags", {}).items()}}
    return {
        "w": int(v["width"]), "h": int(v["height"]), "fps": v["r_frame_rate"],
        "range": "pc" if v.get("color_range") == "pc" else "tv",
        "frames": int(v["nb_frames"]) if str(v.get("nb_frames", "")).isdigit() else None,
        "timecode": tags.get("timecode"),
        "audio": any(s["codec_type"] == "audio" for s in j["streams"]),
    }


def timecode_at(tc, fps, seconds):
    """The camera's start timecode moved on by `seconds` (non-drop-frame, at the nominal rate)."""
    if not tc or not seconds:
        return tc
    n, d = (int(x) for x in fps.split("/"))
    nominal = round(n / d)
    hh, mm, ss, ff = (int(x) for x in tc.replace(";", ":").split(":"))
    f = ((hh * 60 + mm) * 60 + ss) * nominal + ff + round(seconds * n / d)
    return f"{f // (3600 * nominal) % 24:02d}:{f // (60 * nominal) % 60:02d}:{f // nominal % 60:02d}:{f % nominal:02d}"


def trim(a):
    return (["-ss", str(a.start)] if a.start else []), (["-t", str(a.seconds)] if a.seconds else [])


def tail_args(info, a):
    tc = timecode_at(info["timecode"], info["fps"], a.start)
    return (["-c:a", "pcm_s24le"] if info["audio"] else []) + (["-timecode", tc] if tc else [])


def convert_only(src, dst, info, a):
    ss, t = trim(a)
    rng = "" if info["range"] == "tv" else ",scale=in_range=pc:out_range=tv"
    cmd = (["ffmpeg", "-v", "error", "-stats", "-y", *ss, "-i", str(src), *t, "-map", "0:v:0"]
           + (["-map", "0:a?"] if info["audio"] else [])
           + ["-vf", f"format=yuv422p10le{rng}", *codec_args(a.codec), *tail_args(info, a), str(dst)])
    subprocess.run(cmd, check=True)


def denoise(src, dst, info, a):
    import gigdenoise_gpu as g
    w, h = info["w"], info["h"]
    w2 = (w + 1) // 2
    ny, nc = w * h, w2 * h
    fsize = (ny + 2 * nc) * 2                      # one yuv422p10le frame: Y, then U, then V
    ss, t = trim(a)
    dec = subprocess.Popen(["ffmpeg", "-v", "error", *ss, "-i", str(src), *t, "-map", "0:v:0", "-fps_mode", "passthrough",
                            "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-"], stdout=subprocess.PIPE, bufsize=fsize)
    enc = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-color_range", "tv",
                            "-s", f"{w}x{h}", "-r", info["fps"], "-i", "-", *ss, "-i", str(src), *t, "-map", "0:v"]
                           + (["-map", "1:a?"] if info["audio"] and a.codec != "raw" else [])
                           + [*codec_args(a.codec), *(tail_args(info, a) if a.codec != "raw" else []), str(dst)],
                           stdin=subprocess.PIPE, bufsize=fsize)

    k = 48 if w * h <= 2_100_000 else 24        # new frames read per GPU call
    # Chunks: each input buffer holds 2*TR frames carried over from the previous chunk, then up to
    # k new ones, decoded straight into it. Two of them, so the reader fills one while the GPU works
    # on the other.
    shape = (k + 2 * TR, h, w, 3)
    ins = [np.empty(shape, np.float32), np.empty(shape, np.float32)]
    in_free = [threading.Semaphore(1), threading.Semaphore(1)]
    filled = queue.Queue()

    def reader():
        bi, eof = 0, False
        while not eof:
            in_free[bi].acquire()
            n = 0
            while n < k:
                buf = dec.stdout.read(fsize)
                if len(buf) < fsize:
                    eof = True
                    break
                p = np.frombuffer(buf, "<u2")
                g.yuv422_to_rgb(p[:ny].reshape(1, h, w), p[ny:ny + nc].reshape(1, h, w2), p[ny + nc:].reshape(1, h, w2),
                                ins[bi][2 * TR + n:2 * TR + n + 1], info["range"] == "pc")
                n += 1
            filled.put((bi, n, eof))
            bi ^= 1

    # Two output buffers, so the GPU fills one while the writer empties the other.
    outs = [np.empty(shape, np.float32), np.empty(shape, np.float32)]
    free = [threading.Semaphore(1), threading.Semaphore(1)]
    to_write = queue.Queue()
    written = [0]

    def writer():
        yb, ub, vb = (np.empty((1, h, w), np.uint16), np.empty((1, h, w2), np.uint16), np.empty((1, h, w2), np.uint16))
        while (job := to_write.get()) is not None:
            bi, a0, a1 = job
            for f in outs[bi][a0:a1]:
                g.rgb_to_yuv422(f[None], yb, ub, vb)
                enc.stdin.write(yb.tobytes() + ub.tobytes() + vb.tobytes())
                written[0] += 1
            free[bi].release()
        enc.stdin.close()

    threading.Thread(target=reader, daemon=True).start()
    wt = threading.Thread(target=writer, daemon=True)
    wt.start()

    # Chunk c's buffer holds input frames [start - carry, start + n): `carry` frames from before
    # (2*TR, fewer at the clip's start) and n new ones. It outputs frames up to start + n - TR, the
    # last that has its TR frames of context after it (or to the end of the clip on the last chunk),
    # from where the previous chunk stopped. So every output frame sees the same TR frames either
    # side as a single run over the whole clip would give it, and chunking doesn't change the result.
    start, done, carry, ob, prev = 0, 0, 0, 0, None
    t0 = time.time()
    recent = [(t0, 0)]
    total_frames = info["frames"] if info["frames"] and not (a.seconds or a.start) else None
    tm = {"wait for decode": 0.0, "carry context": 0.0, "wait for writer": 0.0, "GPU": 0.0}
    while True:
        c0 = time.time()
        bi, n, eof = filled.get()
        c1 = time.time()
        if prev is not None:
            pb, pn = prev
            carry = min(2 * TR, start)
            ins[bi][2 * TR - carry:2 * TR] = ins[pb][2 * TR + pn - carry:2 * TR + pn]
            in_free[pb].release()                # the reader may refill it now
        c2 = time.time()
        end = start + n if eof else max(start + n - TR, done)
        if end > done:
            i0 = 2 * TR - carry                  # buffer index of input frame start - carry
            first = start - carry
            free[ob].acquire()
            c3 = time.time()
            m = 2 * TR + n - i0
            denoisers.gpu_blend(ins[bi][i0:2 * TR + n], clog3_io=True, keep=(done - first, end - first), out=outs[ob][:m])
            c4 = time.time()
            to_write.put((ob, done - first, end - first))
            ob ^= 1
            done = end
        else:
            c3 = c4 = time.time()
        for key, d in zip(tm, (c1 - c0, c2 - c1, c3 - c2, c4 - c3)):
            tm[key] += d
        prev = (bi, n)
        start += n
        if eof:
            break
        # Speed over the last few chunks, not since the start: the first chunks also compile the
        # shaders and allocate GPU memory, which would make the estimate far too slow.
        recent.append((time.time(), done))
        del recent[:-5]
        (ta_, da), (tb_, db) = recent[0], recent[-1]
        fps = (db - da) / (tb_ - ta_) if tb_ > ta_ else done / (time.time() - t0)
        of = f"/{total_frames}" if total_frames else ""
        eta = f", about {(total_frames - done) / fps / 60:.0f} min left" if total_frames and fps > 0 else ""
        print(f"\r  {done}{of} frames, {fps:.1f} fps{eta}   ", end="", flush=True)
    to_write.put(None)
    wt.join()
    dec.wait()
    if enc.wait() != 0:
        raise RuntimeError("ffmpeg encode failed")
    el = time.time() - t0
    print(f"\r  {written[0]} frames in {el:.0f} s ({written[0] / el:.1f} fps)              ")
    if a.timing:
        print("  main thread: " + ", ".join(f"{k} {v:.1f} s" for k, v in tm.items()))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("inputs", nargs="+", help="camera clips or folders of them")
    ap.add_argument("--out", help="folder for the results (default: next to each clip)")
    ap.add_argument("--codec", choices=["dnxhr", "prores", "raw"], default="prores" if platform.system() == "Darwin" else "dnxhr",
                    help="editing codec (default: prores on macOS, dnxhr elsewhere; raw: uncompressed .yuv, for tests)")
    ap.add_argument("--no-denoise", action="store_true", help="only convert to the editing codec")
    ap.add_argument("--start", type=float, default=0, help="start this many seconds in")
    ap.add_argument("--seconds", type=float, default=0, help="only this many seconds")
    ap.add_argument("--overwrite", action="store_true")
    ap.add_argument("--timing", action="store_true", help="print where the time went")
    a = ap.parse_args()
    clips = []
    for p in map(Path, a.inputs):
        if p.is_dir():
            clips += sorted(q for q in p.iterdir() if q.suffix.lower() in (".mp4", ".mov") and not q.stem.endswith(("_dn", "_conv")))
        else:
            clips.append(p)
    for src in clips:
        info = probe(src)
        dst = (Path(a.out) if a.out else src.parent) / f"{src.stem}{'_conv' if a.no_denoise else '_dn'}{'.yuv' if a.codec == 'raw' else '.mov'}"
        if dst.exists() and not a.overwrite:
            print(f"{src.name}: {dst.name} exists, skipped (--overwrite to redo)")
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        print(f"{src.name} ({info['w']}x{info['h']}, {info['fps']} fps) -> {dst}", flush=True)
        (convert_only if a.no_denoise else denoise)(src, dst, info, a)


if __name__ == "__main__":
    main()

"""Denoise camera clips on the GPU and write files ready to edit in DaVinci Resolve.

For Canon R50 V clips (10-bit 4:2:2 HEVC, C-Log3 / Cinema Gamut). Each clip is denoised with the
lab's GPU temporal denoiser (gpu_blend_yuv) and written as a 10-bit 4:2:2 ProRes 422 .mov,
still in C-Log3 / Cinema Gamut so grading works exactly as before, with the camera's audio, frame
rate and timecode. Free Resolve on Windows can't open the camera's 10-bit 4:2:2 HEVC but can open
these (--no-denoise only converts, which is quicker); on a Mac, where free Resolve opens the camera
files itself, the hardware ProRes encoder is used. --codec picks a larger, higher-rate ProRes or
DNxHR HQX instead (sizes in CODECS below).

Usage (from denoise-lab/, with the venv's Python):
    python denoise_clip.py CLIP_OR_FOLDER [more ...] [--out FOLDER] [--codec prores-fast|prores-lt|prores|prores-hq|dnxhr]
                           [--no-denoise] [--start SECONDS] [--seconds SECONDS] [--overwrite]
Results go next to each clip (or into --out) as <name>_dn.mov (<name>_conv.mov with
--no-denoise). Needs ffmpeg and ffprobe on PATH.
"""
import argparse
import json
import os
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


# Editing codecs, all 10-bit 4:2:2. Size per minute of 4K 23.976 fps, measured on a denoised gig
# clip (a noisy one is 15-27 % bigger in ProRes; DNxHR's rate is fixed), and luma PSNR against the
# picture they were made from: the camera's HEVC is about 1.0 GB/min.
#   prores-fast  ProRes 422 from ffmpeg's prores_aw   1.9 GB/min   59.5 dB   (default without a
#                hardware ProRes encoder: 87 fps on the i5-13500 against 21 for prores_ks LT)
#   prores-lt    ProRes 422 LT   2.1-2.2 GB/min   56.5-58.8 dB   (default on a Mac, in hardware)
#   prores       ProRes 422      3.0-3.1 GB/min   58.3-61.7 dB
#   prores-hq    ProRes 422 HQ   3.9 GB/min   59.7 dB
#   dnxhr        DNxHR HQX       5.0 GB/min
# (prores_aw sets quality, not bit rate: its profile 2 lands between prores_ks's LT and 422 in size
# with luma 0.7 dB better than LT and chroma 0.2 dB worse. Second figures from 5 s of raw denoised
# output of the Gerry Farrow gig, 2026-12-02.)
CODECS = {"prores-lt": ("lt", "1"), "prores": ("standard", "2"), "prores-hq": ("hq", "3")}


def default_codec():
    return "prores-lt" if "prores_videotoolbox" in encoders() else "prores-fast"


def codec_args(codec):
    """ffmpeg output options for the editing codec. All are legal-range ("video levels") 10-bit
    4:2:2, which Resolve reads as such, giving the same picture as the camera's full-range file.
    ProRes uses the Mac's hardware encoder (prores_videotoolbox) where ffmpeg has it."""
    tags = ["-color_range", "tv", "-colorspace", "bt709"]
    if codec == "raw":                  # uncompressed yuv422p10le, for tests
        return ["-c:v", "rawvideo", "-f", "rawvideo"]
    if codec == "dnxhr":
        return ["-c:v", "dnxhd", "-profile:v", "dnxhr_hqx", *tags]
    if codec == "prores-fast":
        return ["-c:v", "prores_aw", "-profile:v", "2", *tags]
    vt, ks = CODECS[codec]
    if "prores_videotoolbox" in encoders():
        return ["-c:v", "prores_videotoolbox", "-profile:v", vt, *tags]
    return ["-c:v", "prores_ks", "-profile:v", ks, *tags]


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


FF_PRIO = (getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0)
           if sys.platform == "win32" and os.environ.get("GIGDENOISE_FF_PRIO", "1") != "0" else 0)


def decoder(cmd):
    """Start ffmpeg writing raw frames to a pipe; returns (process, unbuffered binary reader).

    Python's Windows pipes are created with the system's default buffer, and 4K frames squeezed
    through it came in at about 23 fps (40 unbuffered) against ffmpeg's own 60-70; a 1 MB pipe
    reads at about 61. Unbuffered reads fill the frame buffers directly (`read_into`)."""
    if sys.platform == "win32":
        import _winapi
        import msvcrt
        r, w = _winapi.CreatePipe(None, 1 << 20)
        rfd, wfd = msvcrt.open_osfhandle(r, os.O_RDONLY), msvcrt.open_osfhandle(w, 0)
        try:
            proc = subprocess.Popen(cmd, stdout=wfd, stdin=subprocess.DEVNULL, creationflags=FF_PRIO)
        finally:
            os.close(wfd)
        return proc, os.fdopen(rfd, "rb", buffering=0)
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, bufsize=0)
    return proc, proc.stdout


def read_into(f, arr):
    """Fill a contiguous array from an unbuffered stream; False at the end of the stream."""
    mv = memoryview(arr).cast("B")
    got = 0
    while got < len(mv):
        n = f.readinto(mv[got:])
        if not n:
            return False
        got += n
    return True


def denoise(src, dst, info, a):
    import gigdenoise_gpu as g
    w, h = info["w"], info["h"]
    w2 = (w + 1) // 2
    ny, nc = w * h, w2 * h
    fsize = (ny + 2 * nc) * 2                      # one yuv422p10le frame: Y, then U, then V
    ss, t = trim(a)
    # On a Mac the media engine decodes the camera's 10-bit 4:2:2 HEVC (bit-identical frames, about a
    # sixth of the CPU time), leaving the CPU and memory bandwidth to the GPU and the encoder; ffmpeg
    # falls back to software if it can't.
    hw = ["-hwaccel", "videotoolbox"] if sys.platform == "darwin" else []
    # Widths that are a multiple of 4 (1080p, 4K) go through the GPU as the camera's own 10-bit
    # 4:2:2 samples, a third of the bytes of float RGB and no CPU conversion; other widths as float
    # RGB, converted on the CPU. The samples come from ffmpeg as v210 (6 pixels in 16 bytes): a third
    # fewer bytes than yuv422p10le planes, which ffmpeg also writes faster (4K 66 against 58 fps on an
    # i5-13500) and the GPU unpacks for nothing; same output. GIGDENOISE_V210=0 uses the planes.
    yuv = w % 4 == 0 and hasattr(g, "denoise_tiles_yuv")
    v210 = yuv and hasattr(g, "denoise_tiles_v210") and os.environ.get("GIGDENOISE_V210", "1") != "0"
    rw = denoisers.v210_row_words(w)
    raw_out = ["-c:v", "v210", "-f", "rawvideo"] if v210 else ["-f", "rawvideo", "-pix_fmt", "yuv422p10le"]
    # (GIGDENOISE_DEC_THREADS / GIGDENOISE_ENC_THREADS cap ffmpeg's threads, for measuring)
    dthr = ["-threads", os.environ["GIGDENOISE_DEC_THREADS"]] if os.environ.get("GIGDENOISE_DEC_THREADS") else []
    ethr = ["-threads", os.environ["GIGDENOISE_ENC_THREADS"]] if os.environ.get("GIGDENOISE_ENC_THREADS") else []
    dec, dec_out = decoder(["ffmpeg", "-v", "error", "-nostdin", *hw, *dthr, *ss, "-i", str(src), *t, "-map", "0:v:0", "-fps_mode", "passthrough",
                            *raw_out, "-"])
    # The frames are BT.709 legal range, and the input must say both: the output is tagged BT.709, and
    # with the input's matrix unstated ffmpeg converted it from BT.601 to BT.709 before encoding,
    # shifting colours (skin towards magenta, luma down 3-5 codes; fixed 2026-12-02).
    # -nostdin: without it ffmpeg also polls its standard input for keys, and now and then quit
    # early (exit code 0) partway through a clip, so writing to it failed with OSError 22 (2026-12-02).
    enc = subprocess.Popen(["ffmpeg", "-v", "error", "-nostdin", "-y", "-f", "rawvideo", "-pix_fmt", "yuv422p10le",
                            "-color_range", "tv", "-colorspace", "bt709",
                            "-s", f"{w}x{h}", "-r", info["fps"], "-i", "-", *ss, "-i", str(src), *t, "-map", "0:v"]
                           + (["-map", "1:a?"] if info["audio"] and a.codec != "raw" else [])
                           + [*codec_args(a.codec), *ethr, *(tail_args(info, a) if a.codec != "raw" else []), str(dst)],
                           stdin=subprocess.PIPE, bufsize=fsize, creationflags=FF_PRIO)

    # New frames read per GPU call. On a Mac the CPU and GPU share memory, and at 4K 24 frames a call
    # peaked at 8.9 GB and pushed a 16 GB M1 Pro into swap; 12 peaks at 5.6 GB with no swapping and
    # ran at 6.7-6.8 fps against 6.1-6.9 (the GPU work per frame is within 10 % either way).
    k = 48 if w * h <= 2_100_000 else 12 if sys.platform == "darwin" else 24
    k = int(os.environ.get("GIGDENOISE_CLIP_K", k))  # for measuring
    L = k + 2 * TR

    def new_buf():
        if v210:
            return [np.empty((L, h, rw), np.uint32)]
        if yuv:
            return [np.empty((L, h, w), np.uint16), np.empty((L, h, w2), np.uint16), np.empty((L, h, w2), np.uint16)]
        return [np.empty((L, h, w, 3), np.float32)]

    # Chunks: each input buffer holds 2*TR frames carried over from the previous chunk, then up to
    # k new ones, decoded straight into it. Two of them, so the reader fills one while the GPU works
    # on the other.
    ins = [new_buf(), new_buf()]
    in_free = [threading.Semaphore(1), threading.Semaphore(1)]
    filled = queue.Queue()

    def reader():
        bi, eof = 0, False
        p = None if yuv else np.empty(fsize // 2, np.uint16)
        read, prev_n = 0, None                           # frames read so far; in the previous chunk
        while not eof:
            in_free[bi].acquire()
            # The previous chunk's last 2*TR frames (fewer at the clip's start) go in front of this
            # one's: copied here, off the main thread (0.6 s per 20 s of 4K there), from a buffer
            # the GPU only reads meanwhile.
            if prev_n is not None:
                c = min(2 * TR, read)
                for dst_a, src_a in zip(ins[bi], ins[bi ^ 1]):
                    dst_a[2 * TR - c:2 * TR] = src_a[2 * TR + prev_n - c:2 * TR + prev_n]
            n = 0
            while n < k:
                j = 2 * TR + n
                if yuv:                                  # the frame (or each plane) read straight into place
                    if not all(read_into(dec_out, arr[j]) for arr in ins[bi]):
                        eof = True
                        break
                else:
                    if not read_into(dec_out, p):
                        eof = True
                        break
                    g.yuv422_to_rgb(p[:ny].reshape(1, h, w), p[ny:ny + nc].reshape(1, h, w2), p[ny + nc:].reshape(1, h, w2),
                                    ins[bi][0][j:j + 1], info["range"] == "pc")
                n += 1
            filled.put((bi, n, eof))
            read, prev_n = read + n, n
            bi ^= 1

    # Two output buffers, so the GPU fills one while the writer empties the other. On the 4:2:2
    # route they hold only the frames a chunk keeps (at most k + TR, on the last chunk), not its
    # 2*TR frames of context too: 0.4 GB less at 4K.
    def new_out():
        if yuv:
            m = k + TR
            return [np.empty((m, h, w), np.uint16), np.empty((m, h, w2), np.uint16), np.empty((m, h, w2), np.uint16)]
        return new_buf()

    outs = [new_out(), new_out()]
    free = [threading.Semaphore(1), threading.Semaphore(1)]
    to_write = queue.Queue()
    written = [0]
    enc_failed = threading.Event()
    enc_error = [None]                           # what writing to the encoder raised

    def writer():
        yb, ub, vb = (np.empty((1, h, w), np.uint16), np.empty((1, h, w2), np.uint16), np.empty((1, h, w2), np.uint16))
        while (job := to_write.get()) is not None:
            bi, a0, a1 = job
            try:
                for f in range(a0, a1):
                    if enc_failed.is_set():
                        break
                    if yuv:                              # already legal-range 4:2:2 from the GPU
                        for plane in outs[bi]:           # holding the kept frames from index 0
                            enc.stdin.write(plane[f - a0].data)
                    else:
                        g.rgb_to_yuv422(outs[bi][0][f:f + 1], yb, ub, vb)
                        enc.stdin.write(yb.tobytes() + ub.tobytes() + vb.tobytes())
                    written[0] += 1
            except OSError as e:                         # the encoder has gone: stop rather than hang
                enc_error[0] = enc_error[0] or repr(e)
                enc_failed.set()
            free[bi].release()
        try:
            enc.stdin.close()
        except OSError:
            enc_failed.set()

    threading.Thread(target=reader, daemon=True).start()
    wt = threading.Thread(target=writer, daemon=True)
    wt.start()

    # Chunk c's buffer holds input frames [start - carry, start + n): `carry` frames from before
    # (2*TR, fewer at the clip's start) and n new ones. It outputs frames up to start + n - TR, the
    # last that has its TR frames of context after it (or to the end of the clip on the last chunk),
    # from where the previous chunk stopped. So every output frame sees the same TR frames either
    # side as a single run over the whole clip would give it, and chunking doesn't change the result.
    # The calls stream: the carried frames stay on the GPU from the previous call (when a call fits
    # one piece), so only the n new ones are uploaded and transformed. GIGDENOISE_STREAM=0 turns it off.
    stream_on = os.environ.get("GIGDENOISE_STREAM", "1") != "0"
    stream_carry = lambda c: c if stream_on else None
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
            carry = min(2 * TR, start)           # (the reader has put them in front of this chunk)
            in_free[pb].release()                # the reader may refill it now
        c2 = time.time()
        end = start + n if eof else max(start + n - TR, done)
        if end > done:
            i0 = 2 * TR - carry                  # buffer index of input frame start - carry
            first = start - carry
            free[ob].acquire()
            if enc_failed.is_set():
                break
            c3 = time.time()
            m = 2 * TR + n - i0
            keep = (done - first, end - first)
            if v210:
                denoisers.gpu_blend_v210(ins[bi][0][i0:2 * TR + n], w, info["range"] == "pc", keep=keep,
                                         out=tuple(arr[:keep[1] - keep[0]] for arr in outs[ob]), carry=stream_carry(carry))
            elif yuv:
                yi, ui, vi = (arr[i0:2 * TR + n] for arr in ins[bi])
                denoisers.gpu_blend_yuv(yi, ui, vi, info["range"] == "pc", keep=keep,
                                        out=tuple(arr[:keep[1] - keep[0]] for arr in outs[ob]), carry=stream_carry(carry))
            else:
                denoisers.gpu_blend(ins[bi][0][i0:2 * TR + n], clog3_io=True, keep=keep, out=outs[ob][0][:m])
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
    if hasattr(g, "release_pool"):
        g.release_pool()                         # the stream's frames and buffers on the GPU
    if enc_failed.is_set():
        dec.kill()
    if enc.wait() != 0 or enc_failed.is_set():
        dec.wait()
        raise RuntimeError(f"ffmpeg encode failed after {written[0]} frames (exit code {enc.returncode}; writing to it raised {enc_error[0]})")
    if dec.wait() != 0:
        raise RuntimeError(f"ffmpeg decode failed (exit code {dec.returncode}); the output stops at frame {written[0]}")
    el = time.time() - t0
    print(f"\r  {written[0]} frames in {el:.0f} s ({written[0] / el:.1f} fps)              ")
    if a.timing:
        print("  main thread: " + ", ".join(f"{k} {v:.1f} s" for k, v in tm.items()))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("inputs", nargs="+", help="camera clips or folders of them")
    ap.add_argument("--out", help="folder for the results (default: next to each clip)")
    ap.add_argument("--codec", choices=["prores-fast", *CODECS, "dnxhr", "raw"], default=None,
                    help="editing codec: prores-fast (ProRes 422 from ffmpeg's fast encoder, about 1.9 GB a minute "
                         "of 4K; the default unless there's a hardware ProRes encoder), prores-lt (2.1; the default on "
                         "a Mac), prores (3.0), prores-hq (3.9) or dnxhr (DNxHR HQX, 5.0); raw: uncompressed .yuv, for tests")
    ap.add_argument("--no-denoise", action="store_true", help="only convert to the editing codec")
    ap.add_argument("--start", type=float, default=0, help="start this many seconds in")
    ap.add_argument("--seconds", type=float, default=0, help="only this many seconds")
    ap.add_argument("--overwrite", action="store_true")
    ap.add_argument("--timing", action="store_true", help="print where the time went")
    a = ap.parse_args()
    a.codec = a.codec or default_codec()
    clips = []
    for p in map(Path, a.inputs):
        if p.is_dir():
            clips += sorted(q for q in p.iterdir() if q.suffix.lower() in (".mp4", ".mov")
                            and not q.stem.endswith(("_dn", "_conv", ".part")) and not q.name.startswith("."))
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
        # Written as <name>.part.mov and renamed when finished, so a run that is stopped or fails
        # part-way leaves no file that a later run would take for a finished one and skip.
        part = dst.with_name(f"{dst.stem}.part{dst.suffix}")
        try:
            (convert_only if a.no_denoise else denoise)(src, part, info, a)
            part.replace(dst)
        finally:
            part.unlink(missing_ok=True)


if __name__ == "__main__":
    main()

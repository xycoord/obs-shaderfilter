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

Selects (see README.md, "Denoising only what the edit uses"): --proxy makes small editing proxies
into proxies/; --edl CUT.edl denoises only the shots an edit uses (plus --handles seconds) into
denoised/<name>.mov, full length with the rest black, ready to relink in Resolve.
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

TR = 6       # gpu_blend's temporal radius: frames of context each side of every output frame (set by --preset)

# Denoising presets (--preset): less denoising for more speed, measured on an M1 Pro on real 4K R50 V
# footage (records/speed_log.md, 2026-12-03). "full" is the denoiser as tuned. "fast" averages the same
# 6 frames either side but searches for motion with 2 diamond steps instead of 4 and no final diagonal
# check: about 25 % less GPU time, noise removal within 0.1 dB, the synthetic quality guard within
# its limits. "medium" and "light" also average fewer frames (4 and 3 either side): about 40 % and
# 50 % less GPU time, removing about 1 and 1.75 dB less noise.
PRESETS = {
    "full": dict(tr=6, search_range=4, polish=True),
    "fast": dict(tr=6, search_range=2, polish=False),
    "medium": dict(tr=4, search_range=2, polish=False),
    "light": dict(tr=3, search_range=2, polish=False),
}
PARAMS = {k: v for k, v in PRESETS["full"].items() if k != "tr"}

# --preset auto: measure each clip's noise (lab/clip_noise.py: its shadow noise relative to the noise
# model the denoiser was tuned on; about 4-8 s a clip at 4K on the PC) and pick the strength from it. Across 16
# R50 V gig clips it ranged from 0.65 to 1.7. A clip at or below 0.75 gets light, up to 0.9 medium, and
# otherwise fast: on real 4K windows, light on a 0.65 clip leaves less grain in flat areas than full
# strength does on a clip at the model's level (0.40-0.42 against 0.46 codes). Above 1 the averaging's
# thresholds also rise with the noise (thsad, thsadc by the factor, the texture mask's by its square),
# up to 2x: the same thresholds in units of this clip's noise. Below 1 they stay, since lowering them
# lost 0.1-0.7 dB on the synthetic scenes. Too little shadow to measure: fast, as is.
AUTO_LEVELS = ((0.75, "light"), (0.9, "medium"))
AUTO_MAX = 2.0


def auto_settings(src, info, a):
    """(tr, params, note) for --preset auto on this clip."""
    if a.noise is not None:
        level, how = a.noise, "given"
    else:
        from lab import clip_noise
        t0 = time.time()
        level, _ = clip_noise.measure(src, info["duration"], info["range"])
        how = f"measured in {time.time() - t0:.0f} s"
    name = "fast" if level is None else next((p for lim, p in AUTO_LEVELS if level <= lim), "fast")
    preset = PRESETS[name]
    params = {k: v for k, v in preset.items() if k != "tr"}
    m = 1.0 if level is None else min(max(level, 1.0), AUTO_MAX)
    if m > 1.0:
        params.update(thsad=300 * m, thsadc=450 * m, tex_lo=0.3 * m * m, tex_hi=1.0 * m * m)
    note = (f"noise {level:.2f}x" if level is not None else "noise not measurable") + f", {name}"
    print(f"  {'noise level ' + f'{level:.2f}x the model' if level is not None else 'too little shadow to measure the noise'}"
          f" ({how}): {name}" + (f", thresholds x{m:.2f}" if m > 1 else ""), flush=True)
    return preset["tr"], params, note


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
        "w": int(v["width"]), "h": int(v["height"]), "fps": v["r_frame_rate"], "pix_fmt": v.get("pix_fmt"),
        "range": "pc" if v.get("color_range") == "pc" else "tv",
        "frames": int(v["nb_frames"]) if str(v.get("nb_frames", "")).isdigit() else None,
        "timecode": tags.get("timecode"),
        "audio": any(s["codec_type"] == "audio" for s in j["streams"]),
        "duration": float(j.get("format", {}).get("duration") or 0),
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


def stamp(a, segments=None):
    """A note for the output file's comment tag (Resolve shows it in the clip's metadata), so a file
    can be traced to the tool version and settings that made it, e.g. files from before the colour
    fix of 2026-12-02. The commit is the repository's (with "+changes" when the tree differs)."""
    lab = Path(__file__).resolve().parent
    try:
        rev = subprocess.run(["git", "-C", str(lab), "rev-parse", "--short", "HEAD"], capture_output=True,
                             text=True, timeout=10).stdout.strip() or "unknown"
        dirty = subprocess.run(["git", "-C", str(lab), "status", "--porcelain", "--untracked-files=no"],
                               capture_output=True, text=True, timeout=10).stdout.strip()
        rev += "+changes" if dirty else ""
    except (OSError, subprocess.SubprocessError):
        rev = "unknown"
    switches = " ".join(f"{k}={v}" for k, v in sorted(os.environ.items()) if k.startswith("GIGDENOISE_"))
    return (f"gigdenoise denoise_clip {rev}, {time.strftime('%Y-%m-%d')}, {a.codec}"
            + (" (coded on the GPU)" if getattr(a, "gpu_prores", False) else "")
            + (f", preset {a.preset}" if getattr(a, "preset", "full") != "full" else "")
            + (f" ({a.auto_note})" if getattr(a, "auto_note", None) else "")
            + (f", selects ({len(segments)} ranges)" if segments else "") + (f", {switches}" if switches else ""))


def hw_decode(src, info, qsv=True):
    """(input args, filter prefix) to decode the clip in hardware where that gives the same frames.

    Mac: the media engine (VideoToolbox; bit-identical frames, about a sixth of the CPU time), ffmpeg
    falling back to software if it can't. Windows: Intel Quick Sync on the CPU's own graphics, for
    the camera's 10-bit 4:2:2 HEVC, which Nvidia's decoder can't do. On an i5-13500 (UHD 770) the
    frames are bit-identical and 4K decodes to v210 at 110 fps against 77 in software, at about half
    the CPU (2026-12-04): proxies 1.85x and --no-denoise 1.45x faster, and with the GPU crate's
    copies spread over threads, denoising a whole 4K clip full 30.2 -> 32.2, fast 37.8 -> 39.1 fps.
    Quick Sync doesn't fall back by itself, so a one-frame trial decode decides, and software is used
    if it fails (no Intel graphics, graphics off in the BIOS, no driver). GIGDENOISE_QSV=0 turns it
    off; qsv=False leaves it off unless GIGDENOISE_QSV=1."""
    if sys.platform == "darwin":
        return ["-hwaccel", "videotoolbox"], ""
    qsv = {"0": False, "1": True}.get(os.environ.get("GIGDENOISE_QSV"), qsv)
    if sys.platform != "win32" or info.get("pix_fmt") != "yuv422p10le" or not qsv:
        return [], ""
    hw, vf = ["-hwaccel", "qsv", "-hwaccel_output_format", "qsv"], "hwdownload,format=y210le,"
    ok = subprocess.run(["ffmpeg", "-v", "quiet", "-nostdin", *hw, "-i", str(src), "-map", "0:v:0", "-frames:v", "1",
                         "-vf", vf + "format=yuv422p10le", "-f", "null", "-"],
                        capture_output=True, creationflags=FF_PRIO).returncode == 0
    return (hw, vf) if ok else ([], "")


def convert_only(src, dst, info, a):
    ss, t = trim(a)
    rng = "" if info["range"] == "tv" else ",scale=in_range=pc:out_range=tv"
    hw, hvf = hw_decode(src, info)
    cmd = (["ffmpeg", "-v", "error", "-stats", "-y", *hw, *ss, "-i", str(src), *t, "-map", "0:v:0"]
           + (["-map", "0:a?"] if info["audio"] else [])
           + ["-vf", f"{hvf}format=yuv422p10le{rng}", *codec_args(a.codec), *tail_args(info, a), str(dst)])
    subprocess.run(cmd, check=True)


def make_proxy(src, dst, info, a):
    """A small editing proxy: 1920 pixels wide (height to match), 10-bit 4:2:2 ProRes 422 Proxy
    from ffmpeg's fast encoder, with the camera's audio and timecode, so an edit made with it
    conforms to the camera clips (and to their denoised selects, see --edl)."""
    rng = "" if info["range"] == "tv" else ":in_range=pc:out_range=tv"
    hw, hvf = hw_decode(src, info)
    cmd = (["ffmpeg", "-v", "error", "-stats", "-nostdin", "-y", *hw, "-i", str(src), "-map", "0:v:0"]
           + (["-map", "0:a?"] if info["audio"] else [])
           + ["-vf", f"{hvf}scale=1920:-2:flags=bicubic{rng},format=yuv422p10le",
              "-c:v", "prores_aw", "-profile:v", "0", "-color_range", "tv", "-colorspace", "bt709",
              *tail_args(info, a), str(dst)])
    subprocess.run(cmd, check=True)


def clip_frames(src, info):
    """Frames the clip decodes to: its video packets with a presentation time of 0 or later. The
    container's own count can include frames an edit list hides (a stream-copied cut kept 11 of
    them: 971 counted, 960 decoded), which decoding, and Resolve, skip. Reads packets only (0.2 s
    for 40 s of 4K)."""
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts",
                          "-of", "csv=p=0", str(src)], capture_output=True, text=True, check=True).stdout
    return sum(1 for x in out.split() if x.strip().lstrip("-").isdigit() and not x.strip().startswith("-"))


def tc_frames(tc, nominal):
    """hh:mm:ss:ff (or ;ff) to a frame count at the nominal (whole) rate, non-drop-frame."""
    hh, mm, ss, ff = (int(x) for x in tc.replace(";", ":").replace(".", ":").split(":"))
    return ((hh * 60 + mm) * 60 + ss) * nominal + ff


def read_edl(path):
    """The video events of a CMX 3600 EDL as DaVinci Resolve exports one (File > Export > Timeline >
    EDL): [(clip name, source in, source out)] with timecodes as strings, source out exclusive.
    The clip comes from the event's "* FROM CLIP NAME:" line (else its reel name)."""
    import re
    events, cur = [], None
    tc = r"\d\d[:;]\d\d[:;]\d\d[:;.]\d\d"
    for line in Path(path).read_text(encoding="utf-8", errors="replace").splitlines():
        m = re.match(rf"^\s*(\d+)\s+(\S+)\s+(\S+)\s+(\S+)(?:\s+\d+)?\s+({tc})\s+({tc})\s+({tc})\s+({tc})\s*$", line)
        if m:
            cur = None
            if m.group(3).upper().startswith("V") or m.group(3).upper() == "B":
                cur = [m.group(2), m.group(5), m.group(6)]
                events.append(cur)
            continue
        m = re.match(r"^\s*\*\s*FROM CLIP NAME:\s*(.+?)\s*$", line, re.I)
        if m and cur is not None:
            cur[0] = m.group(1)
    return [tuple(e) for e in events]


def clip_stem(name):
    """A clip's name as the EDL may give it, reduced to the camera file's stem: no folder, no
    extension, no suffix this tool adds (_dn, _conv, _proxy)."""
    stem = Path(name.replace("\\", "/")).stem
    for suffix in ("_dn", "_conv", "_proxy"):
        if stem.lower().endswith(suffix):
            stem = stem[:-len(suffix)]
    return stem.lower()


def edl_ranges(events, clips, handles):
    """For each camera clip the EDL uses: its frame ranges to denoise (the events' source ranges
    plus `handles` seconds either side, merged, within the clip). Returns ({clip path: ranges},
    [EDL clip names not found among `clips`])."""
    by_stem = {clip_stem(c.name): c for c in clips}
    wanted, missing = {}, []
    for name, tin, tout in events:
        c = by_stem.get(clip_stem(name))
        if c is None:
            if name not in missing:
                missing.append(name)
            continue
        wanted.setdefault(c, []).append((tin, tout))
    out = {}
    for c, spans in wanted.items():
        info = probe(c)
        n, d = (int(x) for x in info["fps"].split("/"))
        nominal = round(n / d)
        if not info["timecode"]:
            raise RuntimeError(f"{c.name} has no timecode, so the EDL's source times can't be placed in it")
        t0 = tc_frames(info["timecode"], nominal)
        total = clip_frames(c, info)
        hf = round(handles * n / d)
        rs = sorted((max(0, tc_frames(a, nominal) - t0 - hf), min(total, tc_frames(b, nominal) - t0 + hf)) for a, b in spans)
        merged = []
        for f0, f1 in rs:
            if f1 <= f0:
                continue
            if merged and f0 <= merged[-1][1]:
                merged[-1] = (merged[-1][0], max(merged[-1][1], f1))
            else:
                merged.append((f0, f1))
        if merged:
            out[c] = merged
    return out, missing


FF_PRIO = (getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0)
           if sys.platform == "win32" and os.environ.get("GIGDENOISE_FF_PRIO", "1") != "0" else 0)


def decoder(cmd, frame_bytes=0):
    """Start ffmpeg writing raw frames to a pipe; returns (process, unbuffered binary reader).

    Python's Windows pipes are created with the system's default buffer, and 4K frames squeezed
    through it came in at about 23 fps (40 unbuffered) against ffmpeg's own 60-70; a 1 MB pipe
    reads at about 61. Unbuffered reads fill the frame buffers directly (`read_into`).

    The pipe holds about six frames (8 * frame_bytes, at least 1 MB), so ffmpeg keeps decoding
    while the reader waits for a buffer the GPU is done with. With 1 MB it stalled for up to about
    250 ms a chunk at --preset fast and then took twice as long over the next chunk's frames: on the
    PC a whole 4K clip at fast waited 1.8 s on decoding against 0.9 (38.2 -> 39.3 fps, 2026-12-04)."""
    if sys.platform == "win32":
        import _winapi
        import msvcrt
        r, w = _winapi.CreatePipe(None, max(1 << 20, 8 * frame_bytes))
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


class MkvProRes:
    """A minimal Matroska stream of ProRes packets (one video track, a cluster a frame), for ffmpeg to
    copy into the .mov: ffmpeg has no demuxer for bare ProRes frames. The timestamps here are only
    increasing; the reader's setts filter gives each frame its exact time, and the frame duration
    (rounded to the nanosecond) gives the stream its frame rate, which the .mov's timecode track needs. Progressive, no aspect
    ratio and an undetermined language, so the .mov comes out as prores_aw's own does (byte for byte
    but for the encoder tag, checked 2026-12-04)."""

    def __init__(self, f, w, h, fps, colour=(1, 2, 2, 1)):
        self.f, self.n = f, 0
        el, u = self._el, self._uint
        ebml = el(0x1A45DFA3, u(0x4286, 1) + u(0x42F7, 1) + u(0x42F2, 4) + u(0x42F3, 8)
                  + el(0x4282, b"matroska") + u(0x4287, 4) + u(0x4285, 2))
        seg = bytes.fromhex("1853806701FFFFFFFFFFFFFF")          # Segment, size unknown
        info = el(0x1549A966, u(0x2AD7B1, 1000000) + el(0x4D80, b"gigdenoise") + el(0x5741, b"gigdenoise"))
        mat, trc, prim, rng = colour                              # BT.709 matrix, legal range
        col = el(0x55B0, u(0x55B1, mat) + u(0x55B9, rng) + u(0x55BA, trc) + u(0x55BB, prim))
        video = el(0xE0, u(0x9A, 2) + u(0x9D, 0) + u(0xB0, w) + u(0xBA, h) + u(0x54B2, 3) + col)
        # the frame duration gives the stream its frame rate, which the .mov's timecode track needs
        fn, fd = (int(x) for x in fps.split("/"))
        dur = u(0x23E383, round(1e9 * fd / fn))
        track = el(0xAE, u(0xD7, 1) + u(0x73C5, 1) + u(0x83, 1) + dur + el(0x86, b"V_PRORES") + el(0x22B59C, b"und") + video)
        f.write(ebml + seg + info + el(0x1654AE6B, track))

    @staticmethod
    def _vint(n):
        for k in range(1, 9):
            if n < (1 << (7 * k)) - 1:
                return ((1 << (7 * k)) | n).to_bytes(k, "big")
        raise ValueError(n)

    @classmethod
    def _el(cls, id_, payload):
        return id_.to_bytes((id_.bit_length() + 7) // 8, "big") + cls._vint(len(payload)) + payload

    @classmethod
    def _uint(cls, id_, v):
        return cls._el(id_, v.to_bytes(max(1, (v.bit_length() + 7) // 8), "big"))

    def write(self, pkt):
        block = self._vint(1) + b"\x00\x00\x80" + pkt         # track 1, time +0, keyframe
        self.f.write(self._el(0x1F43B675, self._uint(0xE7, self.n) + self._el(0xA3, block)))
        self.n += 1


def denoise(src, dst, info, a, segments=None):
    """Denoise src into dst. segments=None: the whole clip (or --start/--seconds). segments=[(f0, f1),
    ...] (sorted, disjoint frame ranges): a file of the clip's full length, timecode and audio in
    which only those frames are denoised and the rest are black, so it relinks in place of the
    camera clip. Each range is decoded with up to TR frames either side for context, so its frames
    come out exactly as a whole-clip run gives them."""
    import gigdenoise_gpu as g
    w, h = info["w"], info["h"]
    w2 = (w + 1) // 2
    ny, nc = w * h, w2 * h
    fsize = (ny + 2 * nc) * 2                      # one yuv422p10le frame: Y, then U, then V
    ss, t = trim(a) if segments is None else ([], [])
    fn, fd = (int(x) for x in info["fps"].split("/"))
    # Hardware decoding where it gives the same frames (hw_decode), leaving the CPU to the encoder and
    # to the copies to and from the card.
    hw, hvf = hw_decode(src, info)
    hvf = ["-vf", hvf.rstrip(",")] if hvf else []
    # Widths that are a multiple of 4 (1080p, 4K) go through the GPU as the camera's own 10-bit
    # 4:2:2 samples, a third of the bytes of float RGB and no CPU conversion; other widths as float
    # RGB, converted on the CPU. The samples come from ffmpeg as v210 (6 pixels in 16 bytes): a third
    # fewer bytes than yuv422p10le planes, which ffmpeg also writes faster (4K 66 against 58 fps on an
    # i5-13500) and the GPU unpacks for nothing; same output. GIGDENOISE_V210=0 uses the planes.
    yuv = w % 4 == 0 and hasattr(g, "denoise_tiles_yuv")
    v210 = yuv and hasattr(g, "denoise_tiles_v210") and os.environ.get("GIGDENOISE_V210", "1") != "0"
    rw = denoisers.v210_row_words(w)
    raw_out = ["-c:v", "v210", "-f", "rawvideo"] if v210 else ["-f", "rawvideo", "-pix_fmt", "yuv422p10le"]
    # prores-fast is coded on the GPU on discrete cards, bit for bit what ffmpeg's prores_aw writes
    # (gpu/src/prores.rs): only each frame's packet comes back over PCIe (~1.5 MB at 4K, not 33 MB
    # of planes), no CPU encoder runs, and ffmpeg only copies the packets into the .mov.
    # GIGDENOISE_GPU_PRORES=0/1 overrides. Off by default on integrated GPUs (Apple Silicon, Intel
    # Arc), where memory is shared and the GPU is the limit, so CPU prores_aw runs in parallel on
    # idle cores: M1 Pro 4K light 11.2 -> 27.1 fps (2026-12-05); Intel Arc 130V 4K fast 6.4 -> 8.75
    # fps (+36%), light 8.8 -> 13.0 fps (+48%), identical video stream (2026-12-05).
    is_disc = getattr(g, "is_discrete", lambda: sys.platform != "darwin")()
    gpu_pr_default = "1" if is_disc else "0"
    gpu_pr = (a.codec == "prores-fast" and v210 and hasattr(g, "prores_encode")
              and os.environ.get("GIGDENOISE_GPU_PRORES", gpu_pr_default) != "0")
    # (GIGDENOISE_DEC_THREADS / GIGDENOISE_ENC_THREADS cap ffmpeg's threads, for measuring)
    dthr = ["-threads", os.environ["GIGDENOISE_DEC_THREADS"]] if os.environ.get("GIGDENOISE_DEC_THREADS") else []
    ethr = ["-threads", os.environ["GIGDENOISE_ENC_THREADS"]] if os.environ.get("GIGDENOISE_ENC_THREADS") else []
    # The frames are BT.709 legal range, and the input must say both: the output is tagged BT.709, and
    # with the input's matrix unstated ffmpeg converted it from BT.601 to BT.709 before encoding,
    # shifting colours (skin towards magenta, luma down 3-5 codes; fixed 2026-12-02).
    # -nostdin: without it ffmpeg also polls its standard input for keys, and now and then quit
    # early (exit code 0) partway through a clip, so writing to it failed with OSError 22 (2026-12-02).
    # (with GPU ProRes the frames come as packets in Matroska, copied; setts gives frame n the time
    # n * fd / fn, as the raw input's -r does, so the .mov's timing is the same. -time_base:v too:
    # Homebrew's ffmpeg 9.1 kept the Matroska input's millisecond time base for the copied stream and
    # read setts's n * fd as milliseconds, so a 3 s clip came out 72 s long at 1000/1001 fps; with it
    # the packets and timing match prores_aw's there as well, 2026-12-05)
    a.gpu_prores = gpu_pr                          # (for the output's comment tag)
    v_in = (["-f", "matroska", "-i", "-"] if gpu_pr else
            ["-f", "rawvideo", "-pix_fmt", "yuv422p10le", "-color_range", "tv", "-colorspace", "bt709",
             "-s", f"{w}x{h}", "-r", info["fps"], "-i", "-"])
    v_codec = (["-c:v", "copy", "-tag:v", "apcn", "-bsf:v", f"setts=ts=N*{fd}:duration={fd}:time_base=1/{fn}",
                "-time_base:v", f"1/{fn}"]
               if gpu_pr else [*codec_args(a.codec), *ethr])
    enc = subprocess.Popen(["ffmpeg", "-v", "error", "-nostdin", "-y", *v_in, *ss, "-i", str(src), *t, "-map", "0:v"]
                           + (["-map", "1:a?"] if info["audio"] and a.codec != "raw" else [])
                           + [*v_codec, *(tail_args(info, a) if a.codec != "raw" else []),
                              *(["-metadata", f"comment={stamp(a, segments)}"] if a.codec != "raw" else []), str(dst)],
                           stdin=subprocess.PIPE, bufsize=fsize, creationflags=FF_PRIO)
    mkv = MkvProRes(enc.stdin, w, h, info["fps"]) if gpu_pr else None

    # New frames read per GPU call. On integrated GPUs (Apple Silicon, Intel Arc) the CPU and GPU
    # share memory: at 4K 24 frames a call peaked at 8.9 GB on a 16 GB M1 Pro (6.7 GB on a 16 GB
    # Intel Arc laptop, splitting into 4 tiles with no frame ring); 12 peaks at 5.1-5.6 GB and fits
    # 4K in one piece with the frame ring (Intel Arc 4K fast 8.9 -> 13.3 fps with px+dp4a).
    k = 48 if w * h <= 2_100_000 else 12 if not is_disc else 24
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
    # A legal-range black frame, for the frames outside the ranges denoised.
    black = (np.full((h, w), 64, np.uint16), np.full((h, w2), 512, np.uint16), np.full((h, w2), 512, np.uint16))

    def writer():
        yb, ub, vb = (np.empty((1, h, w), np.uint16), np.empty((1, h, w2), np.uint16), np.empty((1, h, w2), np.uint16))
        black_pk = None
        while (job := to_write.get()) is not None:
            try:
                if job[0] == "black":            # ("black", frames)
                    if mkv is not None and black_pk is None:
                        black_pk = g.prores_encode(*(p[None] for p in black), 2)[0]
                    for _ in range(job[1]):
                        if enc_failed.is_set():
                            break
                        if mkv is not None:
                            mkv.write(black_pk)
                        else:
                            for plane in black:
                                enc.stdin.write(plane.data)
                        written[0] += 1
                    continue
                if job[0] == "packets":          # ("packets", output buffer (unused), packets)
                    for pk in job[2]:
                        if enc_failed.is_set():
                            break
                        mkv.write(pk)
                        written[0] += 1
                    continue
                _, bi, a0, a1 = job              # ("frames", output buffer, first, end)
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
            finally:
                if job[0] in ("frames", "packets"):
                    free[job[1]].release()
        try:
            enc.stdin.close()
        except OSError:
            enc_failed.set()

    wt = threading.Thread(target=writer, daemon=True)
    wt.start()

    # The calls stream: the carried frames stay on the GPU from the previous call (when a call fits
    # one piece), so only the n new ones are uploaded and transformed. GIGDENOISE_STREAM=0 turns it off.
    stream_on = os.environ.get("GIGDENOISE_STREAM", "1") != "0"
    stream_carry = lambda c: c if stream_on else None
    t0 = time.time()
    tm = {"wait for decode": 0.0, "carry context": 0.0, "wait for writer": 0.0, "GPU": 0.0}
    ob_ = [0]
    if segments is None:
        total_frames = info["frames"] if info["frames"] and not (a.seconds or a.start) else None
    else:
        total_frames = sum(f1 - f0 for f0, f1 in segments)
    denoised = [0]
    recent = [(t0, 0)]

    def run_range(first=None, n_out=None, lead=0, tail=0):
        """Decode and denoise one stretch, sending its output frames to the writer: with first=None
        the whole clip (or --start/--seconds); else frames first..first+n_out of the clip, decoded
        from first-lead to first+n_out+tail so they keep their TR frames of context."""
        if first is None:
            seek, count = [*ss], [*t]
        else:
            # Half a frame before the first frame wanted, so rounding can't skip it; ffmpeg's input
            # seek decodes from the keyframe before and drops what comes ahead of it.
            f = first - lead
            seek = ["-ss", f"{(f - 0.5) * fd / fn:.6f}"] if f > 0 else []
            count = ["-frames:v", str(lead + n_out + tail)]
        dec, dec_out = decoder(["ffmpeg", "-v", "error", "-nostdin", *hw, *dthr, *seek, "-i", str(src), *count,
                                "-map", "0:v:0", "-fps_mode", "passthrough", *hvf, *raw_out, "-"], fsize)
        in_free = [threading.Semaphore(1), threading.Semaphore(1)]
        filled = queue.Queue()

        def reader():
            bi, eof = 0, False
            p = None if yuv else np.empty(fsize // 2, np.uint16)
            read, prev_n = 0, None                       # frames read so far; in the previous chunk
            while not eof:
                in_free[bi].acquire()
                # The previous chunk's last 2*TR frames (fewer at the stretch's start) go in front of
                # this one's: copied here, off the main thread (0.6 s per 20 s of 4K there), from a
                # buffer the GPU only reads meanwhile.
                if prev_n is not None:
                    c = min(2 * TR, read)
                    for dst_a, src_a in zip(ins[bi], ins[bi ^ 1]):
                        dst_a[2 * TR - c:2 * TR] = src_a[2 * TR + prev_n - c:2 * TR + prev_n]
                n = 0
                while n < k:
                    j = 2 * TR + n
                    if yuv:                              # the frame (or each plane) read straight into place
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

        threading.Thread(target=reader, daemon=True).start()
        # Open the card (device and shader compiles, 0.6 s on the PC) while ffmpeg starts decoding,
        # rather than at the first GPU call after it: the whole 4K clip at fast 39.7 -> 40.4 fps. On
        # this thread, as the device is per thread and the GPU calls run here; a no-op after the first.
        g.max_binding()
        # Chunk c's buffer holds input frames [start - carry, start + n): `carry` frames from before
        # (2*TR, fewer at the stretch's start) and n new ones. It outputs frames up to start + n - TR,
        # the last that has its TR frames of context after it (or to the end on the last chunk), from
        # where the previous chunk stopped. So every output frame sees the same TR frames either side
        # as a single run over the whole clip would give it, and chunking doesn't change the result.
        # A range outputs only frames lead..lead+n_out of what it decodes.
        stop = None if n_out is None else lead + n_out
        start, done, carry, prev = 0, lead, 0, None
        while True:
            c0 = time.time()
            bi, n, eof = filled.get()
            c1 = time.time()
            if prev is not None:
                pb, pn = prev
                carry = min(2 * TR, start)       # (the reader has put them in front of this chunk)
                in_free[pb].release()            # the reader may refill it now
            c2 = time.time()
            end = start + n if eof else max(start + n - TR, done)
            if stop is not None:
                end = min(end, stop)
            if end > done:
                ob = ob_[0]
                i0 = 2 * TR - carry              # buffer index of input frame start - carry
                first_in = start - carry
                free[ob].acquire()
                if enc_failed.is_set():
                    break
                c3 = time.time()
                m = 2 * TR + n - i0
                keep = (done - first_in, end - first_in)
                if v210:
                    pk = denoisers.gpu_blend_v210(ins[bi][0][i0:2 * TR + n], w, info["range"] == "pc", keep=keep,
                                                  out=tuple(arr[:keep[1] - keep[0]] for arr in outs[ob]), carry=stream_carry(carry),
                                                  tr=TR, prores=2 if gpu_pr else None, **PARAMS)
                elif yuv:
                    yi, ui, vi = (arr[i0:2 * TR + n] for arr in ins[bi])
                    denoisers.gpu_blend_yuv(yi, ui, vi, info["range"] == "pc", keep=keep,
                                            out=tuple(arr[:keep[1] - keep[0]] for arr in outs[ob]), carry=stream_carry(carry),
                                            tr=TR, **PARAMS)
                else:
                    denoisers.gpu_blend(ins[bi][0][i0:2 * TR + n], clog3_io=True, keep=keep, out=outs[ob][0][:m],
                                        tr=TR, **PARAMS)
                c4 = time.time()
                if gpu_pr:
                    to_write.put(("packets", ob, pk))
                else:
                    to_write.put(("frames", ob, done - first_in, end - first_in))
                ob_[0] ^= 1
                denoised[0] += end - done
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
            recent.append((time.time(), denoised[0]))
            del recent[:-5]
            (ta_, da), (tb_, db) = recent[0], recent[-1]
            fps = (db - da) / (tb_ - ta_) if tb_ > ta_ else denoised[0] / (time.time() - t0)
            of = f"/{total_frames}" if total_frames else ""
            eta = f", about {(total_frames - denoised[0]) / fps / 60:.0f} min left" if total_frames and fps > 0 else ""
            print(f"\r  {denoised[0]}{of} frames, {fps:.1f} fps{eta}   ", end="", flush=True)
        if enc_failed.is_set():
            dec.kill()
        dec.wait()
        if dec.returncode != 0 and not enc_failed.is_set():
            raise RuntimeError(f"ffmpeg decode failed (exit code {dec.returncode}); the output stops at frame {written[0]}")
        if stop is not None and done < stop and not enc_failed.is_set():
            raise RuntimeError(f"decoding ended early: frame {first - lead + done} of the clip (wanted {first + n_out})")

    try:
        if segments is None:
            run_range()
        else:
            n_clip = clip_frames(src, info)
            pos = 0
            for f0, f1 in segments:
                if f0 > pos:
                    to_write.put(("black", f0 - pos))
                run_range(f0, f1 - f0, min(TR, f0), min(TR, n_clip - f1))
                pos = f1
                if enc_failed.is_set():
                    break
            if n_clip > pos:
                to_write.put(("black", n_clip - pos))
    finally:
        to_write.put(None)
        wt.join()
        if hasattr(g, "release_pool"):
            g.release_pool()                     # the stream's frames and buffers on the GPU
    if enc.wait() != 0 or enc_failed.is_set():
        raise RuntimeError(f"ffmpeg encode failed after {written[0]} frames (exit code {enc.returncode}; writing to it raised {enc_error[0]})")
    el = time.time() - t0
    extra = f" ({denoised[0]} denoised)" if segments is not None else ""
    print(f"\r  {written[0]} frames{extra} in {el:.0f} s ({denoised[0] / el:.1f} fps)              ")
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
    ap.add_argument("--proxy", action="store_true",
                    help="only make small editing proxies (1920 wide, ProRes 422 Proxy, same name, timecode and "
                         "audio) into --out (default: a proxies folder next to the clips)")
    ap.add_argument("--edl", help="denoise only what this EDL uses (exported from Resolve: File > Export > Timeline > "
                                  "EDL), each clip written full length with the rest black, under its own name, into "
                                  "--out (default: a denoised folder next to the clips), ready to relink")
    ap.add_argument("--handles", type=float, default=2.0, help="with --edl, seconds kept either side of each shot (2)")
    ap.add_argument("--preset", choices=[*PRESETS, "auto"], default="full",
                    help="less denoising for more speed: full (default), fast (same strength, quicker motion search; "
                         "about 1.3x), medium (about 1.7x, a little more noise left), light (about 2x, more noise left); "
                         "auto measures each clip's noise and picks fast, medium or light (cleaner clips get lighter, "
                         "faster denoising; noisier ones stronger thresholds)")
    ap.add_argument("--noise", type=float, help="with --preset auto, use this noise level (1 = the model's) "
                                                 "instead of measuring it")
    a = ap.parse_args()
    global TR, PARAMS
    if a.preset != "auto":
        TR = PRESETS[a.preset]["tr"]
        PARAMS = {k: v for k, v in PRESETS[a.preset].items() if k != "tr"}
    # An EDL among the inputs means --edl, so dragging a gig folder and an EDL onto the launcher
    # (denoise_clip.bat, denoise_clip.command) denoises just the edit's selects.
    edls = [p for p in a.inputs if p.lower().endswith(".edl")]
    if edls:
        if len(edls) > 1 or a.edl:
            ap.error("give one EDL")
        a.edl = edls[0]
        a.inputs = [p for p in a.inputs if p != a.edl]
        if not a.inputs:
            ap.error("give the camera clips (or their folder) along with the EDL")
    a.codec = a.codec or default_codec()
    clips = []
    for p in map(Path, a.inputs):
        if p.is_dir():
            clips += sorted(q for q in p.iterdir() if q.suffix.lower() in (".mp4", ".mov")
                            and not q.stem.endswith(("_dn", "_conv", ".part")) and not q.name.startswith("."))
        else:
            clips.append(p)
    ext = ".yuv" if a.codec == "raw" else ".mov"
    if a.edl:
        # Selects: only the ranges the edit uses (plus handles), into files named as the camera
        # clips (so Resolve relinks them by name) that keep their full length and timecode.
        events = read_edl(a.edl)
        plan, missing = edl_ranges(events, clips, a.handles)
        for name in missing:
            print(f"EDL clip not found among the clips given: {name}")
        used = sum(f1 - f0 for r in plan.values() for f0, f1 in r)
        print(f"{len(events)} shots in the EDL use {len(plan)} clips; {used} frames to denoise "
              f"(with {a.handles:g} s handles)", flush=True)
        jobs = [(src, (Path(a.out) if a.out else src.parent / "denoised") / f"{src.stem}{ext}", ranges)
                for src, ranges in plan.items()]
    else:
        suffix = "" if a.proxy else "_conv" if a.no_denoise else "_dn"
        jobs = [(src, (Path(a.out) if a.out else src.parent / "proxies" if a.proxy else src.parent) / f"{src.stem}{suffix}{ext}", None)
                for src in clips]
    for src, dst, ranges in jobs:
        info = probe(src)
        if dst.resolve() == src.resolve():
            print(f"{src.name}: the result would replace the clip itself; choose another --out")
            continue
        if dst.exists() and not a.overwrite:
            print(f"{src.name}: {dst.name} exists, skipped (--overwrite to redo)")
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        what = f", {sum(f1 - f0 for f0, f1 in ranges)} frames in {len(ranges)} ranges" if ranges else ""
        print(f"{src.name} ({info['w']}x{info['h']}, {info['fps']} fps{what}) -> {dst}", flush=True)
        # Written as <name>.part.mov and renamed when finished, so a run that is stopped or fails
        # part-way leaves no file that a later run would take for a finished one and skip.
        part = dst.with_name(f"{dst.stem}.part{dst.suffix}")
        try:
            if a.proxy:
                make_proxy(src, part, info, a)
            elif a.no_denoise:
                convert_only(src, part, info, a)
            else:
                if a.preset == "auto":
                    TR, PARAMS, a.auto_note = auto_settings(src, info, a)
                denoise(src, part, info, a, segments=ranges)
            part.replace(dst)
        finally:
            part.unlink(missing_ok=True)


if __name__ == "__main__":
    main()

"""Denoisers under test. Each takes and returns DWG/DI frames, float32 [T, H, W, 3].

Add one by writing a function ``name(frames, **params)`` and registering it in
DENOISERS with its default parameters.
"""

from __future__ import annotations

import subprocess

import numpy as np

OFFSET, SCALE = 0.1, 1.2
PREFETCH = 4  # frames VapourSynth renders in parallel (one per core); MVTools itself is single-threaded  # map DI (which dips slightly below 0 in noise) into [0, 1] for 16-bit tools


# --- VapourSynth bridge -------------------------------------------------------

def _vs():
    import vapoursynth as vs
    return vs, vs.core


def to_clip(frames: np.ndarray):
    """[T, H, W, 3] float32 -> VapourSynth RGBS clip."""
    vs, core = _vs()
    t, h, w, _ = frames.shape
    blank = core.std.BlankClip(format=vs.RGBS, width=w, height=h, length=t, fpsnum=24000, fpsden=1001)
    arr = np.ascontiguousarray(frames, dtype=np.float32)

    def fill(n, f):
        fout = f.copy()
        for p in range(3):
            np.asarray(fout[p])[:] = arr[n, :, :, p]
        return fout

    return core.std.ModifyFrame(blank, blank, fill)


def from_clip(clip) -> np.ndarray:
    vs, core = _vs()
    if clip.format.id != vs.RGBS:
        clip = core.resize.Point(clip, format=vs.RGBS, matrix_in_s="709")
    out = np.empty((clip.num_frames, clip.height, clip.width, 3), np.float32)
    for n, f in enumerate(clip.frames(prefetch=PREFETCH)):
        for p in range(3):
            out[n, :, :, p] = np.asarray(f[p])
    return out


def _to_yuv16(frames):
    """DI RGB -> YUV444P16 (BT.709 matrix used purely to separate brightness from colour)."""
    vs, core = _vs()
    c = to_clip((frames + OFFSET) / SCALE)
    return core.resize.Point(c, format=vs.YUV444P16, matrix_s="709", range_s="full")


def _from_yuv16(clip):
    vs, core = _vs()
    return from_clip(core.resize.Point(clip, format=vs.RGBS, matrix_in_s="709", range_in_s="full")) * SCALE - OFFSET


# --- Denoisers --------------------------------------------------------------

def none(frames):
    return frames


def ffmpeg_filter(frames, vf: str):
    t, h, w, _ = frames.shape
    data = (np.clip((frames + OFFSET) / SCALE, 0, 1) * 65535 + 0.5).astype("<u2").tobytes()
    raw = subprocess.run(
        ["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb48le", "-s", f"{w}x{h}", "-r", "24",
         "-i", "-", "-vf", f"format=gbrp16le,{vf},format=rgb48le", "-f", "rawvideo", "-pix_fmt", "rgb48le", "-"],
        input=data, check=True, capture_output=True,
    ).stdout
    out = np.frombuffer(raw, "<u2").reshape(t, h, w, 3).astype(np.float32) / 65535
    return out * SCALE - OFFSET


def hqdn3d(frames, luma_spatial=4.0, chroma_spatial=3.0, luma_tmp=6.0, chroma_tmp=4.5):
    return ffmpeg_filter(frames, f"hqdn3d={luma_spatial}:{chroma_spatial}:{luma_tmp}:{chroma_tmp}")


def atadenoise(frames, s=9, thr_a=0.02, thr_b=0.04):
    return ffmpeg_filter(frames, f"atadenoise=s={s}:0a={thr_a}:0b={thr_b}:1a={thr_a}:1b={thr_b}:2a={thr_a}:2b={thr_b}")


def mdegrain(frames, tr=2, blksize=16, overlap=8, pel=2, thsad=400, thsadc=None, search=4,
             searchparam=2, prefilter_sigma=0.0):
    """MVTools motion-compensated temporal averaging (MDegrain), tr = frames each side (1-6)."""
    vs, core = _vs()
    clip = _to_yuv16(frames)
    search_clip = clip
    if prefilter_sigma > 0:  # motion search on a blurred copy is more robust in heavy noise
        search_clip = core.std.Convolution(clip, matrix=[1, 2, 1, 2, 4, 2, 1, 2, 1])
    sup_search = core.mv.Super(search_clip, pel=pel, sharp=2)
    sup = core.mv.Super(clip, pel=pel, sharp=2, levels=1)
    vecs = []
    for d in range(1, tr + 1):
        for back in (True, False):
            vecs.append(core.mv.Analyse(sup_search, isb=back, delta=d, blksize=blksize, overlap=overlap,
                                        search=search, searchparam=searchparam, truemotion=False))
    thsadc = thsad if thsadc is None else thsadc
    fn = getattr(core.mv, f"Degrain{tr}")
    out = fn(clip, sup, *vecs, thsad=thsad, thsadc=thsadc)
    return _from_yuv16(out)


def vbm3d(frames, sigma_y=6.0, sigma_c=6.0, radius=1, final=True, block_step=8, bm_range=9, ps_num=2, ps_range=4):
    """Video BM3D (VS-BM3D, CPU). sigma is on the 0-255 scale of the [0, 1] working signal."""
    vs, core = _vs()
    c = to_clip((frames + OFFSET) / SCALE)
    opp = core.bm3d.RGB2OPP(c, sample=1)
    sig = [sigma_y, sigma_c, sigma_c]
    basic = core.bm3d.VBasic(opp, sigma=sig, radius=radius, block_step=block_step, bm_range=bm_range,
                             ps_num=ps_num, ps_range=ps_range, matrix=100)
    basic = core.bm3d.VAggregate(basic, radius=radius, sample=1)
    out = basic
    if final:
        fin = core.bm3d.VFinal(opp, ref=basic, sigma=sig, radius=radius, block_step=block_step,
                               bm_range=bm_range, ps_num=ps_num, ps_range=ps_range, matrix=100)
        out = core.bm3d.VAggregate(fin, radius=radius, sample=1)
    rgb = core.bm3d.OPP2RGB(out, sample=1)
    return from_clip(rgb) * SCALE - OFFSET


DENOISERS = {
    "none": (none, {}),
    "hqdn3d": (hqdn3d, {}),
    "atadenoise": (atadenoise, {}),
    "mdegrain": (mdegrain, {}),
    "vbm3d": (vbm3d, {}),
}


def run(name: str, frames: np.ndarray, **params) -> np.ndarray:
    fn, defaults = DENOISERS[name]
    return fn(np.asarray(frames, np.float32), **{**defaults, **params}).astype(np.float32, copy=False)


# --- Denoising in the noise-equalised space (lab/vst.py) ---------------------

_TRANSFORMS = {}
VST_AXIS = "noise"  # which brightness axis the noise-equalised space uses (see lab/vst.py)
VST_SCALE, VST_OFFSET = 130.0, (10.0, 65.0, 65.0)  # unit noise -> ~2 8-bit steps; fits [0, 1]


def noise_transform(axis=None):
    axis = axis or VST_AXIS
    if axis not in _TRANSFORMS:
        from pathlib import Path
        from .noise_model import NoiseModel
        from .vst import NoiseTransform
        _TRANSFORMS[axis] = NoiseTransform.from_model(
            NoiseModel.load(Path(__file__).resolve().parents[1] / "testset" / "noise_model.json"), axis=axis)
    return _TRANSFORMS[axis]


def to_clip16(planes: np.ndarray):
    """[T, H, W, 3] values in [0, 1] -> YUV444P16 clip, planes passed through untouched."""
    vs, core = _vs()
    t, h, w, _ = planes.shape
    blank = core.std.BlankClip(format=vs.YUV444P16, width=w, height=h, length=t, fpsnum=24000, fpsden=1001)
    arr = np.ascontiguousarray((np.clip(planes, 0, 1) * 65535 + 0.5).astype(np.uint16))

    def fill(n, f):
        fout = f.copy()
        for p in range(3):
            np.asarray(fout[p])[:] = arr[n, :, :, p]
        return fout

    return core.std.ModifyFrame(blank, blank, fill)


def from_clip16(clip) -> np.ndarray:
    out = np.empty((clip.num_frames, clip.height, clip.width, 3), np.float32)
    for n, f in enumerate(clip.frames(prefetch=PREFETCH)):
        for p in range(3):
            out[n, :, :, p] = np.asarray(f[p])
    return out / 65535


def per_frame_chunks(fn, *arrays, workers=4):
    """Apply fn to matching chunks of frames on several threads (numpy releases the GIL)."""
    from concurrent.futures import ThreadPoolExecutor
    t = arrays[0].shape[0]
    bounds = np.linspace(0, t, min(workers, t) + 1).astype(int)
    with ThreadPoolExecutor(len(bounds) - 1) as ex:
        parts = list(ex.map(lambda ab: fn(*(a[ab[0]:ab[1]] for a in arrays)), zip(bounds[:-1], bounds[1:])))
    return np.concatenate(parts)


def to_vst(frames):
    off = np.array(VST_OFFSET, np.float32)
    return per_frame_chunks(lambda f: (noise_transform().forward(f) + off) / VST_SCALE, np.asarray(frames, np.float32))


def from_vst(planes):
    off = np.array(VST_OFFSET, np.float32)
    return per_frame_chunks(lambda p: noise_transform().backward(p * VST_SCALE - off), np.asarray(planes, np.float32))


def mdegrain_planes(planes, tr=2, blksize=16, overlap=8, pel=2, thsad=400, thsadc=None, search=4,
                    searchparam=2, chroma_search=True, limit=None, limitc=None, search_blur=0.0,
                    truemotion=False, recalc_blksize=None, light_tr=None):
    """MDegrain on three planes already in [0, 1] (no colour conversion).

    search_blur > 0 estimates motion on a Gaussian-blurred copy (so coarse noise blotches
    don't steer the vectors) while still averaging the original pixels. recalc_blksize
    refines the vectors with smaller blocks.
    """
    vs, core = _vs()
    clip = to_clip16(planes)
    sup = core.mv.Super(clip, pel=pel, sharp=2, levels=1 if search_blur > 0 else 0)
    if search_blur > 0:
        from scipy import ndimage
        blurred = ndimage.gaussian_filter(planes, (0, search_blur, search_blur, 0))
        sup_search = core.mv.Super(to_clip16(blurred), pel=pel, sharp=2)
    else:
        sup_search = sup
    vecs = []
    for d in range(1, tr + 1):
        for back in (True, False):
            v = core.mv.Analyse(sup_search, isb=back, delta=d, blksize=blksize, overlap=overlap, search=search,
                                searchparam=searchparam, chroma=chroma_search, truemotion=truemotion)
            if recalc_blksize:
                v = core.mv.Recalculate(sup_search, v, blksize=recalc_blksize, overlap=recalc_blksize // 2,
                                        thsad=thsad, truemotion=truemotion)
            vecs.append(v)
    kw = {"thsad": thsad, "thsadc": thsad if thsadc is None else thsadc}
    if limit is not None:
        kw["limit"] = limit
    if limitc is not None:
        kw["limitc"] = limitc
    out = getattr(core.mv, f"Degrain{tr}")(clip, sup, *vecs, **kw)
    if light_tr:
        light = getattr(core.mv, f"Degrain{light_tr}")(clip, sup, *vecs[: 2 * light_tr], **kw)
        return from_clip16(out), from_clip16(light)
    return from_clip16(out)


def mdegrain_vst(frames, **params):
    """MDegrain in the noise-equalised, decorrelated space."""
    return from_vst(mdegrain_planes(to_vst(frames), **params))


DENOISERS["mdegrain_vst"] = (mdegrain_vst, {})


def mdegrain_vst_blend(frames, tr=4, light_tr=2, tex_lo=0.3, tex_hi=1.0, hp_sigma=1.5, energy_sigma=3.0,
                       spatial_sigma_y=0.0, spatial_sigma_c=0.0, spatial_mode="basic", **params):
    """Strong MDegrain where the picture is flat, lighter where there is fine texture.

    Both results share one motion analysis. Texture is detected on the light result's
    brightness plane in the noise-equalised space (noise std 1), as local energy of its
    fine band; tex_lo/tex_hi are in those units squared.
    """
    from scipy import ndimage
    planes = to_vst(frames)
    strong, light = mdegrain_planes(planes, tr=tr, light_tr=light_tr, **params)
    def blend(st, li):
        y = li[..., 0] * VST_SCALE
        hp = y - ndimage.gaussian_filter(y, (0, hp_sigma, hp_sigma))
        energy = ndimage.gaussian_filter(hp ** 2, (0, energy_sigma, energy_sigma))
        m = np.clip((energy - tex_lo) / (tex_hi - tex_lo), 0, 1)[..., None]
        return st * (1 - m) + li * m

    out = per_frame_chunks(blend, strong, light)
    if spatial_sigma_y > 0 or spatial_sigma_c > 0:
        out = bm3d_planes(out, spatial_sigma_y, spatial_sigma_c, spatial_mode)
    return from_vst(out)


def bm3d_planes(planes, sigma_y, sigma_c, mode="basic", block_step=8, bm_range=9):
    """Spatial BM3D on planes in the noise-equalised space (no colour conversion).

    sigma_* are in units of the original noise std (1.0 = the camera's full noise).
    """
    vs, core = _vs()
    t, h, w, _ = planes.shape
    blank = core.std.BlankClip(format=vs.YUV444PS, width=w, height=h, length=t)
    arr = np.ascontiguousarray(planes, dtype=np.float32)

    def fill(n, f):
        fout = f.copy()
        for p in range(3):
            np.asarray(fout[p])[:] = arr[n, :, :, p]
        return fout

    clip = core.std.ModifyFrame(blank, blank, fill)
    unit = 255.0 / VST_SCALE  # one noise std on BM3D's 0-255 sigma scale
    sig = [sigma_y * unit, sigma_c * unit, sigma_c * unit]
    basic = core.bm3d.Basic(clip, sigma=sig, block_step=block_step, bm_range=bm_range)
    out = basic if mode == "basic" else core.bm3d.Final(clip, ref=basic, sigma=sig, block_step=block_step,
                                                        bm_range=bm_range)
    res = np.empty_like(arr)
    for n, f in enumerate(out.frames(prefetch=PREFETCH)):
        for p in range(3):
            res[n, :, :, p] = np.asarray(f[p])
    return res


DENOISERS["mdegrain_vst_blend"] = (mdegrain_vst_blend, {})


# The climb's result (records/climb_log.md, round 6).
BEST_PARAMS = {"tr": 6, "light_tr": 2, "thsad": 300, "thsadc": 300, "spatial_sigma_y": 0.4, "spatial_sigma_c": 0.8}
DENOISERS["best"] = (mdegrain_vst_blend, BEST_PARAMS)

# Named versions from the climb, for side-by-side comparisons.
ROUND5_PARAMS = {"tr": 6, "light_tr": 2, "thsad": 300, "thsadc": 300}
DENOISERS["round5"] = (mdegrain_vst_blend, ROUND5_PARAMS)
DENOISERS["round6"] = (mdegrain_vst_blend, BEST_PARAMS)

# Round 5 with the speed climb's accepted search settings (records/speed_log.md, step 3e).
ROUND5_FAST_PARAMS = {**ROUND5_PARAMS, "thsadc": 450, "chroma_search": False, "pel": 1}
DENOISERS["round5_fast"] = (mdegrain_vst_blend, ROUND5_FAST_PARAMS)


# --- Rust implementation (rust/, built with `maturin develop --release`) -------

def rust_blend(frames, tr=6, light_tr=2, thsad=300, thsadc=450, tex_lo=0.3, tex_hi=1.0, hp_sigma=1.5,
               energy_sigma=3.0, search_range=4, spatial_y=0.0, spatial_c=0.0, spatial_lambda=2.7, spatial_step=4, spatial_pre=False, colour_sad=False):
    """Round 5 re-implemented from scratch in Rust: same structure as mdegrain_vst_blend with
    brightness-only, whole-pixel motion search. thsad/thsadc use MVTools' scale (8x8 block, 8-bit)."""
    import gigdenoise
    T = noise_transform()
    inv = T._inverse_tables()
    unit = 64 * 255.0 / VST_SCALE  # MVTools thSAD per one unit of noise std, per pixel
    step = (T.grid[-1] - T.grid[0]) / (len(T.grid) - 1)
    return gigdenoise.denoise(
        np.ascontiguousarray(frames, np.float32), T.curves.astype(np.float32), float(T.grid[0]), float(step),
        T.matrix.astype(np.float32), T.inverse.astype(np.float32),
        np.stack([t[2] for t in inv]).astype(np.float32),
        np.array([t[0] for t in inv], np.float32), np.array([t[1] for t in inv], np.float32),
        tr=tr, light_tr=light_tr, th_y=thsad / unit, th_c=thsadc / unit, tex_lo=tex_lo, tex_hi=tex_hi,
        hp_sigma=hp_sigma, energy_sigma=energy_sigma, search_range=search_range, spatial_y=spatial_y,
        spatial_c=spatial_c, spatial_lambda=spatial_lambda, spatial_step=spatial_step, spatial_pre=spatial_pre, colour_sad=colour_sad)


DENOISERS["rust_blend"] = (rust_blend, {})

# Load sharing (records/climb_log.md, round 7): stricter temporal matching keeps detail, a light
# spatial pass (mostly on colour) makes up the noise reduction.
ROUND7_PARAMS = {**ROUND5_FAST_PARAMS, "thsad": 220, "spatial_sigma_y": 0.25, "spatial_sigma_c": 0.8}
DENOISERS["round7"] = (mdegrain_vst_blend, ROUND7_PARAMS)


def with_axis(axis, name):
    """Run another denoiser with the given brightness axis for the noise-equalised space."""
    def run_it(frames, **params):
        global VST_AXIS
        old, VST_AXIS = VST_AXIS, axis
        try:
            fn, defaults = DENOISERS[name]
            return fn(frames, **{**defaults, **params})
        finally:
            VST_AXIS = old
    return run_it


for _n in ("round5", "round5_fast", "round7", "rust_blend"):
    DENOISERS[_n + "_grey"] = (with_axis("grey", _n), {})

# Round 8: Rust pipeline, grey-aligned brightness axis, stricter temporal matching plus a light
# spatial DCT pass. Matches round 5's brightness noise reduction with far more detail kept.
ROUND8_PARAMS = {"thsad": 220, "spatial_y": 0.4, "spatial_c": 0.8}
DENOISERS["round8"] = (with_axis("grey", "rust_blend"), ROUND8_PARAMS)


# --- GPU implementation (gpu/, built with `maturin develop --release`) ---------

def _gpu_plan(t_len, h, w, tr, margin, mem_mb, max_binding_mb, keep=None, plane_bytes=16, batch2_px=0, px=None):
    """Tiles and frame windows for gpu_blend: the split that processes the fewest pixels in all
    (tile margins and each window's tr frames of context each side are extra work), with a
    window's working set inside mem_mb and its largest buffer (the colour planes, plane_bytes per
    pixel per frame: 16 as stored on Metal, 12 elsewhere) inside the device's binding limit.
    keep=(a, b): only frames a..b are output (see gpu_blend).

    Working set, measured on an RTX 2070 SUPER (2026-12-02): about 16.2 bytes per pixel per frame
    stay for every frame of a window (the three colour planes 12, plane 0 doubling as the level-0
    brightness; the pyramid, packed brightness and motion vectors about 4.2), planned as 18; on Metal
    the planes are 8 bytes a pixel as 16-bit floats (16 with GIGDENOISE_HALF=0) and the brightness 4
    more, planned as 18 (26). The averaging, blurs and
    output work one frame at a time in buffers of about 44 bytes per pixel, planned as 48 once, or
    twice for frames of up to batch2_px pixels, which go two a batch (Metal: 4 million; see batch2_px
    in gpu/src/lib.rs). The largest binding is one colour plane (4 bytes per pixel-frame), or the
    whole pixel-at-a-time planes buffer on Metal. (Until 2026-12-02 this planned 32 and 64, with the
    three planes in one binding: a 36-frame 4K window took two column tiles here; now it takes one.)"""
    k0, k1 = keep if keep is not None else (0, t_len)
    need = min(k1 + tr, t_len) - max(k0 - tr, 0)   # frames one window over the whole kept range reads
    px = plane_bytes == 16 if px is None else px   # pixel-at-a-time planes (Metal), 16 or 8 bytes
    per_frame = plane_bytes + (4 if px else 0) + 6
    bind_bytes = plane_bytes if px else 4
    best = None
    for ny in range(1, 9):
        for nx in range(1, 9):
            th_, tw_ = -(-h // ny), -(-w // nx)
            px = (th_ + (2 * margin if ny > 1 else 0)) * (tw_ + (2 * margin if nx > 1 else 0))
            once = 48 * px * (2 if px <= batch2_px else 1)
            frames_fit = int(min((mem_mb * 2 ** 20 - once) / (per_frame * px), max_binding_mb * 2 ** 20 / (bind_bytes * px)))
            if frames_fit < min(need, 2 * tr + 1):
                continue
            span = k1 - k0 if frames_fit >= need else frames_fit - 2 * tr
            work = sum(min(s + span + tr, t_len) - max(s - tr, 0) for s in range(k0, k1, span)) * px * ny * nx
            if best is None or work < best[0]:
                best = (work, ny, nx, span)
    if best is None:
        raise MemoryError("gpu_blend: no tiling fits mem_mb")
    return best[1:]


def _gpu_mem_mb(adapter, discrete_bytes=0, free_bytes=0):
    """Working-set budget in MB for gpu_blend's planner (see gpu_blend's docstring).

    On a discrete GPU, free_bytes (gigdenoise_gpu.available_memory(): what the driver says this
    process can still allocate) caps the budget, less 512 MB for wgpu's staging and other small
    buffers, so that other programs holding graphics memory don't push a run into shared memory.
    The floor of 512 MB still plans small pieces when almost nothing is free."""
    import os
    if os.environ.get("GIGDENOISE_MEM_MB"):
        return int(os.environ["GIGDENOISE_MEM_MB"])
    if "(Metal)" in adapter:
        ram_mb = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") // 2 ** 20
        return int(min(max(ram_mb // 4, 2048), 8192))
    if discrete_bytes:
        mb = max(2048, int(0.75 * discrete_bytes / 2 ** 20))
        if free_bytes:
            mb = min(mb, max(512, int(free_bytes / 2 ** 20) - 512))
        return mb
    # Integrated Intel on Linux (shared memory): ~27 % of RAM (~4 GB on a 16 GB laptop) fits a
    # 24-frame 4K call (k=12) in one piece with the frame ring and cuts host RSS by 1.4 GB.
    if "Intel" in adapter and hasattr(os, "sysconf"):
        ram_mb = os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") // 2 ** 20
        return int(min(max(ram_mb * 27 // 100, 2048), 8192))
    return 2048


def gpu_blend(frames, tr=6, light_tr=2, thsad=300, thsadc=450, tex_lo=0.3, tex_hi=1.0, hp_sigma=1.5,
              energy_sigma=3.0, search_range=4, margin=96, mem_mb=None, clog3_io=False, keep=None, out=None, polish=True):
    """Round 5 on the GPU (wgpu compute shaders); same parameters as rust_blend.

    The clip is processed in overlapping pieces that fit in GPU memory: windows of frames (with
    tr frames of context each side) and, if needed, spatial tiles (with `margin` pixels of
    context). _gpu_plan picks the split with the least extra work for a working set of mem_mb.
    mem_mb defaults to GIGDENOISE_MEM_MB if set; else a quarter of system memory (at most 8192)
    on Metal, where the GPU shares system memory; else 3/4 of a discrete GPU's own memory, capped
    by what is free on it right now; else 2048 (an integrated GPU, which shares, and can push
    into swap, the system's memory).

    clog3_io: frames are camera C-Log3 / Cinema Gamut (as lab.video_io decodes them) and the
    result is too; the GPU converts to and from DWG/DI. keep=(a, b): only frames a..b are output
    (the rest are context, used for the motion search and averaging), for streaming a long clip in
    chunks; other frames of the result are left unwritten. out: an array to write into (same shape
    as frames), to avoid allocating a new one per call."""
    import gigdenoise_gpu
    frames = np.asarray(frames, np.float32)
    t_len, h, w, _ = frames.shape
    tiles = _gpu_tiles(t_len, h, w, tr, margin, mem_mb, keep)
    if out is None:
        out = np.empty_like(frames)
    gigdenoise_gpu.denoise_tiles(frames, out, tiles, *_gpu_tables(), **_gpu_params(
        tr, light_tr, thsad, thsadc, tex_lo, tex_hi, hp_sigma, energy_sigma, search_range, polish),
        **({"clog3_io": True} if clog3_io else {}))
    return out


def _gpu_tiles(t_len, h, w, tr, margin, mem_mb, keep, align=1):
    """The pieces for gpu_blend (see _gpu_plan), as denoise_tiles takes them; with align, tile x
    bounds are multiples of it."""
    import gigdenoise_gpu
    if mem_mb is None:
        free = getattr(gigdenoise_gpu, "available_memory", lambda: 0)()
        mem_mb = _gpu_mem_mb(gigdenoise_gpu.adapter(), gigdenoise_gpu.discrete_memory(), free)
    k0, k1 = keep if keep is not None else (0, t_len)
    # The colour planes are 8 bytes per pixel with degrain_px.wgsl (Metal and Intel default;
    # GIGDENOISE_DEGRAIN overrides it), as 16-bit floats (16 bytes with GIGDENOISE_HALF=0), else 12.
    import os
    adapter = gigdenoise_gpu.adapter()
    px = os.environ.get("GIGDENOISE_DEGRAIN", "px" if ("(Metal)" in adapter or "Intel" in adapter) else "") == "px"
    half = px and os.environ.get("GIGDENOISE_HALF", "1") != "0"   # 16-bit pixel-at-a-time planes (default)
    tiles_y, tiles_x, span = _gpu_plan(t_len, h, w, tr, margin, mem_mb, gigdenoise_gpu.max_binding() / 2 ** 20, (k0, k1),
                                       plane_bytes=(8 if half else 16) if px else 12, px=px,
                                       batch2_px=4_000_000 if "(Metal)" in adapter else 0)
    th_, tw_ = -(-h // tiles_y), -(-w // tiles_x)
    tw_ = -(-tw_ // align) * align
    margin = -(-margin // align) * align
    tiles = []
    for ty in range(tiles_y):
        for tx in range(tiles_x):
            y0, y1 = ty * th_, min((ty + 1) * th_, h)
            x0, x1 = min(tx * tw_, w), min((tx + 1) * tw_, w)
            if x0 >= x1:
                continue
            Y0, Y1 = (max(y0 - margin, 0), min(y1 + margin, h)) if tiles_y > 1 else (0, h)
            X0, X1 = (max(x0 - margin, 0), min(x1 + margin, w)) if tiles_x > 1 else (0, w)
            for s in range(k0, k1, span):
                e = min(s + span, k1)
                S, E = max(s - tr, 0), min(e + tr, t_len)
                tiles.append((S, E, Y0, Y1, X0, X1, s, e, y0, y1, x0, x1))
    return tiles


def _gpu_tables():
    """The noise transform's tables, as denoise_tiles takes them."""
    T = noise_transform()
    inv = T._inverse_tables()
    step = (T.grid[-1] - T.grid[0]) / (len(T.grid) - 1)
    return (T.curves.astype(np.float32), float(T.grid[0]), float(step), T.matrix.astype(np.float32),
            T.inverse.astype(np.float32), np.stack([t[2] for t in inv]).astype(np.float32),
            np.array([t[0] for t in inv], np.float32), np.array([t[1] for t in inv], np.float32))


def _gpu_params(tr, light_tr, thsad, thsadc, tex_lo, tex_hi, hp_sigma, energy_sigma, search_range, polish=True):
    unit = 64 * 255.0 / VST_SCALE
    return dict(tr=tr, light_tr=light_tr, th_y=thsad / unit, th_c=thsadc / unit, tex_lo=tex_lo, tex_hi=tex_hi,
                hp_sigma=hp_sigma, energy_sigma=energy_sigma, search_range=search_range, polish=polish)


def gpu_blend_yuv(y, u, v, full_range, tr=6, light_tr=2, thsad=300, thsadc=450, tex_lo=0.3, tex_hi=1.0,
                  hp_sigma=1.5, energy_sigma=3.0, search_range=4, margin=96, mem_mb=None, keep=None, out=None, carry=None, prores=None,
                  polish=True):
    """gpu_blend on camera files' own samples: 10-bit 4:2:2 Y'CbCr in u16, y [T][H][W] and u, v
    [T][H][W/2] (full_range: 0..1023, else legal range), C-Log3 / Cinema Gamut. Returns legal-range
    (oy, ou, ov) of the same shapes, ready for an editing codec; or writes into out=(oy, ou, ov).
    The GPU does the Y'CbCr <-> RGB conversion, so a third as many bytes go to and from it as with
    float RGB, and no CPU time goes on converting. The width must be a multiple of 4.
    With keep=(a, b), out may hold just frames a..b (b - a frames) instead of all of them.
    carry=n streams a clip through successive calls: this call's first n frames are the previous
    call's last n, which stay on the GPU between calls (when a call is one piece of whole frames;
    FrameStore in gpu/src/lib.rs) and aren't uploaded or transformed again. Same output either way.
    gigdenoise_gpu.release_pool() frees them."""
    import gigdenoise_gpu
    t_len, h, w = y.shape
    tiles = _gpu_tiles(t_len, h, w, tr, margin, mem_mb, keep, align=4)
    if out is None:
        out = (np.empty_like(y), np.empty_like(u), np.empty_like(v))
    out_first = keep[0] if keep is not None and out[0].shape[0] < t_len else 0
    pk = gigdenoise_gpu.denoise_tiles_yuv(y, u, v, *out, tiles, *_gpu_tables(), **_gpu_params(
        tr, light_tr, thsad, thsadc, tex_lo, tex_hi, hp_sigma, energy_sigma, search_range, polish),
        clog3_io=True, full_range=bool(full_range), out_first=out_first, carry=carry, prores=prores)
    return out if prores is None else pk


def v210_row_words(w):
    """32-bit words in one row of a v210 frame w pixels wide (rows are padded to 48 pixels)."""
    return (w + 47) // 48 * 32


def gpu_blend_v210(frames, width, full_range, tr=6, light_tr=2, thsad=300, thsadc=450, tex_lo=0.3, tex_hi=1.0,
                   hp_sigma=1.5, energy_sigma=3.0, search_range=4, margin=96, mem_mb=None, keep=None, out=None, carry=None, prores=None,
                  polish=True):
    """gpu_blend_yuv with v210 input, as ffmpeg's v210 encoder writes it: frames is uint32
    [T][H][v210_row_words(width)]. A third fewer bytes than the planes; the same output. (ffmpeg's
    v210 keeps samples within 4..1019; camera C-Log3 stays well inside that.)
    prores=profile (0-3): return the frames as ProRes packets coded on the GPU, bit for bit ffmpeg's
    prores_aw (a list of bytes, one a kept frame), instead of filling out."""
    import gigdenoise_gpu
    t_len, h = frames.shape[:2]
    w = width
    tiles = _gpu_tiles(t_len, h, w, tr, margin, mem_mb, keep, align=4)
    if out is None:
        out = (np.empty((t_len, h, w), np.uint16), np.empty((t_len, h, w // 2), np.uint16), np.empty((t_len, h, w // 2), np.uint16))
    out_first = keep[0] if keep is not None and out[0].shape[0] < t_len else 0
    pk = gigdenoise_gpu.denoise_tiles_v210(frames, w, *out, tiles, *_gpu_tables(), **_gpu_params(
        tr, light_tr, thsad, thsadc, tex_lo, tex_hi, hp_sigma, energy_sigma, search_range, polish),
        clog3_io=True, full_range=bool(full_range), out_first=out_first, carry=carry, prores=prores)
    return out if prores is None else pk


DENOISERS["gpu_blend"] = (gpu_blend, {})

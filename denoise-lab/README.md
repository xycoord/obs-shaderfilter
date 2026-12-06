# Denoise lab

Test bench for denoising Canon R50 V C-Log3 / Cinema Gamut gig footage, working in
DaVinci Wide Gamut / DaVinci Intermediate like the Resolve pipeline.

## Denoising your clips

`denoise_clip.py` denoises Canon R50 V camera clips on the GPU and writes files ready to edit in
DaVinci Resolve. The picture stays in C-Log3 / Cinema Gamut, so set up your colour management or
CST exactly as you would for the camera files; the camera's audio (as 24-bit PCM), frame rate and
start timecode carry over.

It writes 10-bit 4:2:2 ProRes 422 `.mov` files: on Windows `--codec prores-fast` (about 1.9 GB
per minute of 4K, slightly better luma and slightly worse chroma fidelity than `prores_ks`'s LT),
bit for bit what ffmpeg's fast `prores_aw` encoder writes but coded on the GPU as each frame is
denoised (`GIGDENOISE_GPU_PRORES=0` uses `prores_aw` on the CPU instead, same video); on a Mac ProRes
422 LT from the hardware encoder. (On a Mac `--codec prores-fast` uses `prores_aw` on the CPU: coding
it on the M1 Pro's GPU was less than half as fast, since there the GPU is already the limit.)

- **Windows:** free Resolve on Windows can't open the camera's 10-bit 4:2:2 HEVC, but it can open
  these, so this also replaces any separate "make it editable" transcode. `--no-denoise` does just
  that conversion, faster. The tool decodes the camera files on the CPU's Intel graphics (Quick
  Sync) where it can: the same frames, proxies and `--no-denoise` about 1.5-1.85x faster, denoising
  about 4-7 % (it falls back to the CPU by itself; `GIGDENOISE_QSV=0` turns it off).
- **macOS:** free Resolve opens the camera files itself, so the tool is only for denoising. ProRes
  is written on the Mac's hardware encoder where ffmpeg has `prores_videotoolbox`.

Size per minute of 4K (the camera's own files are about 1.0 GB): `prores-fast` about 1.9 GB
(default on Windows), ProRes 422 LT about 2.1 GB (`--codec prores-lt`, default on a Mac), ProRes 422 3.0 (`--codec prores`), ProRes 422 HQ 3.9 (`--codec prores-hq`), DNxHR HQX
5.0 (`--codec dnxhr`). ProRes spends fewer bits on a clean picture, so denoised clips come out
15-27 % smaller than noisy ones would; even LT stays within 56.5 dB (luma) of the picture it encodes.

One-off setup: ffmpeg and ffprobe on PATH (Windows: `winget install Gyan.FFmpeg`; macOS:
`brew install ffmpeg`), then the lab's environment with the GPU crate built
(`python -m venv .venv`, `pip install maturin numpy scipy`, then `cd gpu && maturin develop --release`;
see `LAPTOP.md`). On Windows use a python.org Python, not one bundled with another program.

Use, from this folder:

    .venv\Scripts\python denoise_clip.py "E:\path\to\clip.MP4"            (Windows)
    .venv/bin/python denoise_clip.py /path/to/clip.MP4                     (macOS)

Pass several clips or a whole folder at once. Without typing: on Windows drag clips or a folder
onto `denoise_clip.bat`; on a Mac double-click `denoise_clip.command`, drag them into the Terminal
window it opens and press Return. The shortcuts denoise with `--preset auto` (below), so each
clip's strength suits its noise; typed commands default to `--preset full`. Results go next to each clip as `<name>_dn.mov` (`<name>_conv.mov` with
`--no-denoise`); existing results are skipped unless you pass `--overwrite`. Other options:
`--out FOLDER`, `--codec prores-fast|prores-lt|prores|prores-hq|dnxhr`, and `--start`/`--seconds`
to try a short stretch first.

For less noisy footage, or when time matters more than the last bit of noise, `--preset` trades
some denoising for speed (real 4K: on an M1 Pro 20 s of a gig clip 2026-12-05, on the PC a whole 40 s clip 2026-12-04;
`records/speed_log.md`):

| `--preset` | what changes | 4K on the Intel Arc 130V | 4K on the M1 Pro | 4K on the PC | noise removed |
|---|---|---|---|---|---|
| `full` (default) | nothing | about 7 fps (~10 fps opt-in fast stack) | about 14 fps | about 33 fps | as tuned |
| `fast` | a quicker motion search, same frames averaged | about 9 fps (~13 fps opt-in fast stack) | about 19 fps | about 40 fps | within 0.1 dB of full |
| `medium` | also 4 frames each side instead of 6 | about 11 fps (~14 fps opt-in fast stack) | about 25 fps, faster than real time | about 49 fps | about 1 dB less |
| `light` | also 3 frames each side | about 14 fps (~16 fps opt-in fast stack) | about 29 fps | about 54 fps | about 1.75 dB less |

The lighter presets leave a little more grain in flat areas; none showed smearing or ghosting on
moving detail. The preset is recorded in each file's comment tag.

`--preset auto` measures each clip's noise first (a few seconds a clip at 4K) and picks for it. Gigs
differ: across 16 R50 V clips from different gigs the shadows' noise ranged from about 0.65x to 1.7x
what the denoiser was tuned on. A clip at 0.75x or below gets `light`, up to 0.9x `medium`, otherwise
`fast`, so cleaner footage is denoised faster while ending up no grainier than a typical clip at full
strength; on a noisier clip the averaging's thresholds also rise with its noise (up to 2x). The
measured level and the choice are printed and recorded in the comment tag, e.g. `preset auto (noise
0.66x, light)`. `--noise 1.3` gives the level instead of measuring it. A clip with too little dark
background to measure gets `fast`.

On the PC the ProRes encoder used to cap medium and light at about 42 fps; since it runs on the GPU
(evening of 2026-12-04) they are about 49 and 54. The measurement for `auto` takes about 8 s for the first clip of a run on the PC and about 4 s for each one after (it
was about 20 s before 2026-12-04); on the M1 Pro about 3-4 s (11 s before).

What to expect on the RTX 2070 SUPER PC (i5-13500): 4K denoising about 33 frames a second on a
whole clip, faster than real time (a minute of 23.976 fps footage in about 44 s; it was about 13 on
2026-12-01); 1080p several times faster. At 4K the GPU is the limit at every preset: about 95 % of
the time is spent in GPU calls (denoising and ProRes coding), with decoding on the CPU's Intel
graphics running alongside. On an M1 Pro MacBook (16 GB), 4K is about
14 frames a second at full strength (2026-12-05). On an Intel Core Ultra 5 226V laptop with Arc 130V
integrated graphics (16 GB, Linux Vulkan, plugged in and in performance mode), 4K is about 7 fps at
full, 9 at fast, 11 at medium and 14 at light with `prores_aw` on the CPU (2026-12-05; passing
`GIGDENOISE_SEARCH_INT=1 GIGDENOISE_DEGRAIN=px GIGDENOISE_CLIP_K=12 GIGDENOISE_MEM_MB=4096`
reaches about 10 fps at full, 13 at fast, 14 at medium and 16 at light with 1.4 GB less RAM and
unchanged quality). The camera's samples go to the GPU as they are and
come back as the editing codec's, so the CPU only decodes and encodes. The denoised picture
matches what `gpu_blend_yuv` gives for the whole clip at once, frame for frame
(`tests/test_denoise_clip.py`).

Each denoised file says what made it in its comment tag (in Resolve: the clip's metadata), e.g.
`gigdenoise denoise_clip d0d9b35, 2026-12-02, prores-fast`: the tool's commit (`+changes` when the
code differed from it), the date, the codec, and any `GIGDENOISE_` switches set. Files without it
are from before 2026-12-02 and may have the colour shift fixed that day.

Since the evening of 2026-12-02 farther frames start their motion search from the
nearer frame's vectors and skip the coarse levels: about 4 % faster and slightly more noise removed
on the real test footage, with the picture changing a little. `GIGDENOISE_CHAIN=0` gives the old
search's output exactly (`records/speed_log.md`). On a Mac the colour planes are also kept as
16-bit floats from the same evening, which makes 4K about 30 % faster there and changes at most one
code in under half a percent of samples; `GIGDENOISE_HALF=0` keeps 32-bit planes.

### Denoising only what the edit uses

A gig's footage is mostly unused, so you can edit first and denoise only the shots in the edit:

1. **Something to edit with.** On a Mac, edit the camera files directly. On Windows, where free
   Resolve can't open them, make small proxies first:
   `denoise_clip.py "E:\gig" --proxy` writes `E:\gig\proxies\<name>.mov` for each clip: 1920 wide,
   ProRes 422 Proxy, with the camera's timecode and audio (about 0.18 GB a minute; about 5x real
   time on the PC, decoding on the CPU's Intel graphics with Quick Sync, 3x without). Or drag the
   gig folder onto `make_proxies.bat`.
2. **Edit** in Resolve, then export the timeline as an EDL (File > Export > Timeline, format EDL).
3. **Denoise the selects:** `denoise_clip.py "E:\gig" --edl cut.edl` writes `E:\gig\denoised\<name>.mov`
   for each clip the edit uses. Each keeps the camera clip's full length, timecode and audio, so it
   lines up exactly; the shots plus 2 seconds of handles either side (`--handles`) are denoised, and
   everything else is black, which costs next to no time or disk. Each denoised frame is exactly
   what denoising the whole clip gives it. Clips the edit doesn't use are skipped. An EDL given
   among the clips counts as `--edl`, so you can also drag the gig folder and the EDL together onto
   `denoise_clip.bat` (Windows) or into `denoise_clip.command`'s window (Mac).
4. **Relink** the clips in Resolve to the `denoised` folder (in the media pool, select them, then
   right-click > Relink Selected Clips). The denoised files have the proxies' names, so Resolve can
   match them by name. If you extend a shot past its handles you'll see black: run step 3 again with
   the new EDL (`--overwrite`).

On a 40-second 4K test with two shots (100 frames), the selects file was 201 MB and took 15 s,
against 1239 MB and 34 s for the whole clip. The EDL's clip names can be the camera files', the
proxies' or this tool's (`_dn`, `_conv`, `_proxy` suffixes are ignored). Not yet tried inside Resolve
itself: please check a relink on a short project first.

Setup: `python3 -m venv .venv && . .venv/bin/activate && pip install vapoursynth vapoursynth-mvtools vapoursynth-bm3d scikit-image scipy numpy colour-science`

## Data (not committed)

- `footage/`: trimmed camera clips, stream-copied, never re-encoded.
- `sources/`: clean 4K stretches of Xiph's Netflix test sequences, fetched by
  `python fetch_sources.py`. Licence CC BY-NC-ND 4.0: personal, non-commercial use only.

## Building the sets

1. `python fit_noise.py footage/<locked-off clip>.MP4` fits `testset/noise_model.json`
   from frames one GOP (12 frames) apart, plus the frame-to-frame carry-over.
   Check it with `python tests/check_noise_model.py footage/<clip>.MP4 y0 y1 x0 x1`.
2. `python build_testset.py` builds `testset/tuning/` and `testset/heldout/` from
   `testset_config.json`. Each set has a synthetic part (clean 4K + modelled noise; covers
   motion) and a real part (genuine noise in static areas of the gig clips, scored against
   the raw frame one GOP later). The sets are split by source sequence and by camera take.

## The measure

`python score.py <denoiser> [--params '{...}'] --label <name>` scores the tuning set:
a score in dB (average of the synthetic and real gains) plus guards: worst 5 % regions,
moving areas, texture detail, SSIM, flicker, colour noise and speed.

`python compare.py results/tuning/<best>.json results/tuning/<candidate>.json` applies the
acceptance rules in `climb_rules.json`: the score must rise and no guard may get worse
beyond its tolerance.

The held-back set (`--set heldout --milestone "<reason>"`) is only scored at agreed
milestones and every run is logged to `records/heldout_log.jsonl` (committed). It never decides anything.

`python review.py none mdegrain --run <name>` renders 1:1 comparisons on the real footage.
`python tests/test_colour.py` checks the colour maths. Denoisers live in `lab/denoisers.py`.

## Rust implementation

`rust/` holds a from-scratch Rust version of the round-5 denoiser (no MVTools or VapourSynth), about 2x faster
than the tuned MVTools pipeline and 3.3x faster than the round-5 start at equal quality. Build it into the lab's
environment with:

    cd rust && maturin develop --release

It is the `rust_blend` denoiser (`round8` and the `*_grey` variants also use it). It is compiled for this
machine's CPU (`target-cpu=native` in rust/.cargo/config.toml); remove that line to build a portable copy.
Set `GIGDENOISE_PROFILE=1` to print stage timings.

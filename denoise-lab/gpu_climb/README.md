# Speeding up the GPU denoiser on your own machine

This is a handover for carrying on the speed work on the GPU denoiser (`gpu_blend`) on other hardware:
an M1 MacBook and a PC with an Nvidia RTX 2070. It is written so you, or a Claude Code session working
for you, can pick it up cold. Start a session in this repository and point it at this file.

## Where things stand

The work is on the branch `claude/gpu-speed-lnl`. It was tuned on an Intel laptop (Core Ultra 5 226V,
Arc 130V integrated graphics, Vulkan on Linux), where it went from 0.98 to 0.032 seconds per
megapixel-frame at 1080p. That is about 15 frames a second at 1080p, against about 10 for the Rust CPU
version on the same laptop. The full round-by-round record, including what was tried and undone, is in
`records/speed_log.md` under "GPU speed climb on an Intel Arc 130V laptop".

It has since been tuned on an Nvidia RTX 2070 SUPER under Windows (section "GPU speed climb on an
Nvidia RTX 2070 SUPER" in the same log): 0.0233 to 0.0122 seconds per megapixel-frame at 1080p, about
40 frames a second and 3x the Rust CPU version there. Nothing has been measured on Apple hardware yet,
and the batching changes from the Nvidia climb (see below) have not been re-measured on Intel, so
treat every choice as a starting point to re-test rather than a result that carries over.

## How the denoiser is built

- **Python** (`lab/denoisers.py`, `gpu_blend`) plans how to split the clip into tiles and frame
  windows so each piece fits in a memory budget (`mem_mb`, default 2048), then makes one call into
  the GPU crate.
- **Rust host code** (`gpu/src/lib.rs`) uses `wgpu`, which runs on Vulkan, Metal or DirectX 12. It
  creates the buffers, runs the stages and copies results back into the numpy output.
- **Shaders** (`gpu/src/wgsl/*.wgsl`) are written in WGSL. The stages are: forward colour transform,
  brightness pyramid, 8-bit packing of the brightness (`pack.wgsl`), hierarchical block-matching
  motion search (`search.wgsl`), temporal averaging (`degrain.wgsl`), blurs for a texture measure,
  and the final mix and inverse transform.

On the Intel laptop at 1080p the time split was roughly: motion search 34–41 %, averaging 20 %,
copies between numpy and the GPU 17–30 %, blurs 7 %. Run `gpu_climb/profile.py` to get the split on
your machine first, because it will be different.

## Building and measuring

Follow `LAPTOP.md` to set up Python and build both crates, but check out `claude/gpu-speed-lnl`
instead of the branch it names. On macOS, Homebrew's `rustup` works (`brew install rustup`, then
`rustup default stable`), and the system Python is too old, so use a Homebrew 3.11 or newer. After any change to Rust or WGSL, rebuild with
`cd gpu && maturin develop --release`.

All commands run from `denoise-lab/`:

- `python bench_laptop.py` compares the Rust CPU version with the GPU version at 1080p and 4K.
- `python gpu_climb/climb.py` is the speed measure: the median seconds per megapixel-frame over
  several runs. Add `--save NAME` to keep the output and `--vs NAME` to check a later build gives the
  same output.
- `python gpu_climb/quality.py --save base`, then `--vs base` after a change, is the quality guard.
  It uses three synthetic scenes, one of which has large, uneven motion that catches a weakened motion
  search. A change passes if every scene stays within 0.05 dB overall and 0.15 dB on the worst 5 % of
  regions. Make your own `base` on your machine before changing anything, because GPU arithmetic can
  differ slightly between vendors.
- `python gpu_climb/profile.py` (add `--4k` for 4K) prints time per stage.

The method that worked: measure the unchanged code twice to learn how noisy the timings are, then
change one thing at a time, keep it only if it beats the noise and passes the quality guard, and
commit each kept change. On a laptop, keep it plugged in and in performance mode, because battery
mode moved the numbers by several times.

## Lessons from the Intel climb

- **The motion search is limited by memory reads, not arithmetic.** Shrinking the brightness it reads,
  first to half-float and then to 8 bits packed four to a word, gave the biggest search wins. Spreading
  each block across a subgroup, using textures, and caching tiles in workgroup memory all made it
  slower on Intel. A discrete Nvidia card has very different memory and caches, so these may be
  worth re-trying there.
- **The 8-bit packing assumes brightness runs from 0 to about 100** under the default noise transform
  (`LUM_SCALE = 102` in `pack.wgsl` and `search.wgsl`). A transform with a wider range needs that
  changed.
- **Spatial tiling changes the output slightly; frame windows don't.** Bigger tiles mean less repeated
  work at the overlaps, which is why the planner picks the split with the least total work. With
  more GPU memory, raising `mem_mb` should help.
- **8×8 workgroups were fastest for the search on Intel; 16×4 on Nvidia.** Re-test on Apple
  (`GIGDENOISE_WG_search`).
- **On Intel, keep an eye on the batching.** Copying in and reading back one frame at a time adds a
  submission per frame. That paid off well on the discrete card but hasn't been measured on the
  laptop; `GIGDENOISE_BATCH_FRAMES=13` restores a single batch for reading back.

## What to try on each machine

**Nvidia RTX 2070 SUPER (Windows): done, see the speed log.** What was kept: `mem_mb` defaults to
3/4 of a discrete card's own memory; the input is copied in one frame at a time and the output read
back one frame at a time, each overlapped with GPU work; the averaging reads each vector once for all
three planes; and on Nvidia the search uses 16x4 workgroups with the current frame's patch in
workgroup memory. Dispatches now take thread counts, and `GIGDENOISE_WG_<stage>="x,y"`,
`GIGDENOISE_SEARCH_TILE=0/1` and `GIGDENOISE_BATCH_FRAMES` override the choices for measuring. Still
untried there: subgroup operations, caching reference tiles, and DirectX 12 (wgpu picks Vulkan).

A second session then worked on the search alone (`gpu_climb/search_time.py` times just the
full-resolution search). Padding the brightness with repeated edge pixels, unrolling the SAD rows,
and scoring each diamond step's four neighbours in one pass took it from 109 to 47 ms at 1080p,
for 0.0097 s per megapixel-frame overall (about 50 frames a second). These search changes apply on
every GPU and haven't been measured on Intel or the Mac.

A third session sped up the averaging (`search_time.py --stage degrain`, optionally `--scene C`
for uneven motion): blocks that share a vector for a reference now share their samples, taking it
from about 86 to 49 ms, for 0.0083 s per megapixel-frame at 1080p (about 58 frames a second). At
4K the run was then limited by copying results into numpy on the CPU. A fourth session copied the
results back on several threads and reused GPU buffers between pieces and calls of the same shape:
0.0064 s per megapixel-frame at 1080p (about 75 frames a second) and 0.0070 at 4K (about 17).
`GIGDENOISE_DBG=1` prints where each piece's time goes; `GIGDENOISE_COPY_THREADS` and
`GIGDENOISE_POOL=0` override the new choices. The buffer pool applies on every GPU (and should
help the Mac too, since it also avoids wgpu's zero-fill); it hasn't been measured there.
(On the Mac the sample-sharing `degrain.wgsl` turned out slower; Metal has its own averaging
shader, `degrain_px.wgsl`, described below.)

Windows setup notes: the build needs the Visual Studio C++ build tools and a python.org Python
(an MSYS Python, such as Inkscape's on PATH, won't do). If git has no identity on a new machine, set
it for this repository before committing.

**M1 MacBook.** Done on an M1 Pro: see "GPU speed climb on an M1 Pro MacBook" in
`records/speed_log.md`. Metal zero-copy and a bigger working set are on by default there, and a
fifth session tuned the search and averaging shaders for Apple's GPU: 0.0092 s/MP at 1080p (about
52 frames a second) and 0.0117 at 4K (about 10). There, unlike on Nvidia, the shaders are limited by
the number of instructions issued, and a load costs about as much as a few arithmetic operations
even when it hits the cache. So the Metal choices cut instructions: integer SADs on the packed
bytes, reference rows read in pairs of words, and an averaging shader (`degrain_px.wgsl`) that
works its weights out once per workgroup and reads all three planes of a sample in one 16-byte
load. `GIGDENOISE_SEARCH_INT=0/1` and `GIGDENOISE_DEGRAIN=px/once` override them, and both are
untried on Intel and Nvidia, where they may help too (Arc is also an integrated GPU).
A sixth session did the same for the blurs (`blur_win.wgsl` and `blur4.wgsl`: several outputs per
thread sliding along the blur's axis, rows read a vec4 at a time, hp2 folded in, 256-thread
workgroups), for 0.0076 s/MP at 1080p (about 63 frames a second) and 0.0107 at 4K, with identical
output; `GIGDENOISE_BLUR=win/plain` and `GIGDENOISE_BLUR4=0` override it. On Metal, `profile.py`
now overstates short passes such as the blurs by 2-3x, so check a stage's real share by
timing whole runs before working on it.
`GIGDENOISE_WGSL_DIR=path` loads `<path>/<stage>.wgsl` in place of a built-in shader, for trying
variants without rebuilding. Watch for shader changes that help one vendor and cost another:
several have, and are chosen per backend in `gpu/src/lib.rs`. The notes below are the original plan.
Like the Intel laptop, the M1 shares one memory between CPU and GPU, so the copies
are pure overhead and the lessons from Intel mostly apply. wgpu runs on Metal there.
- The zero-copy option described below is Vulkan-only, so on the Mac the code silently uses the
  copying path. Metal has its own way to use program memory in place (`newBufferWithBytesNoCopy`),
  which needs page-aligned memory. It is the most likely large win on the Mac.
- Check what largest buffer Metal allows (`gigdenoise_gpu.max_binding()`), because the planner
  limits tile sizes by it.

## The zero-copy option and its open problem

Setting `GIGDENOISE_IMPORT=1` makes the GPU use the numpy arrays' memory in place, through the Vulkan
extension `VK_EXT_external_memory_host`, instead of copying frames in and out. On the Intel laptop it
was 14 % faster at 1080p and 11 % faster at 4K, with identical output. It is off by default because
it twice crashed the GPU (Vulkan "device lost") at 4K while the laptop was short of memory and
swapping. The likely cause is the kernel moving the imported memory while the GPU uses it. It only
matters for integrated GPUs, so it is irrelevant on the 2070.

## Other things to know

- A separate session added a neighbour-refinement pass to the motion search (commit `ee8a05f` on
  `claude/eloquent-franklin-pq7l0v`). It changes the output and is not merged into this branch. It
  touches the same files, so decide whether you want it before starting, since merging it later
  means redoing conflicts.
- The quality guard only uses synthetic scenes. Before relying on any change that alters the output,
  check it on real footage with the lab's test set (see `README.md`).
- Speeds are in seconds per megapixel-frame. A 1080p frame is about 2.07 megapixels, so frames per
  second at 1080p is 0.482 divided by the figure.

## Latest from the RTX 2070 SUPER session (2026-12-02): read this first on the Mac

The PC's clip tool went from about 13 to about 27 fps at 4K in two days, past real time. Everything
is on this branch and in `records/speed_log.md` (the sections from "Clip tool on the RTX 2070 SUPER
after the M1 Pro's" on). What touches Metal, and what to check there:

- **Colour fix in the clip tool:** the encoder's input now says BT.709 (it was converted from BT.601,
  skin towards magenta). Files made before 2026-12-02 need re-running; the test checks it.
- **Encoder dropping out:** ffmpeg now runs with `-nostdin` (it polled standard input for keys and
  sometimes quit early, exit code 0, OSError 22 on the next write).
- **Defaults:** ProRes from `prores_aw` (`--codec prores-fast`) where there's no hardware encoder; the
  Mac keeps ProRes LT on `prores_videotoolbox`. Frames come from ffmpeg as v210 (a third fewer bytes;
  `gpu_blend_v210`); identical output on camera C-Log3 (v210 keeps samples within 4..1019).
- **Search:** one-pass diamond sums for 8x8 blocks and one-pass diagonal polish (Metal keeps `sad()`
  for the 16x16 polish, DIAG16, per the Mac's own measurement); dp4a sums and 16x8 workgroups are
  Nvidia-only; the tried-vector list is now off on Nvidia too (it already was on Metal).
- **Averaging (`degrain.wgsl`, not Metal's `degrain_px.wgsl`):** sharing written out per block, one
  chroma weight total, cells in 256-px vertical strips (`STRIP`, Nvidia only; untried elsewhere).
- **Planes:** on Vulkan the three planes are separate buffers and plane 0 is the brightness. Metal's
  pixel-at-a-time planes keep their layout, but `forward*.wgsl` gained a binding (6, a one-word dummy
  on Metal) and `degrain_px.wgsl` reads frames through `slot()`: **check Metal still gives the same
  output** (`tests/test_denoise_clip.py`, `climb.py --vs`).
- **Planner:** `_gpu_plan` now plans 18 bytes per pixel-frame plus 48 once (26 with Metal's 16-byte
  planes) from measured figures, with the binding limit per plane; it was 32 and 64. On the Mac this
  fits more frames per tile at the same budget, so tiling (and output, slightly) may change.
- **Frame ring (`FrameStore`, `slot()`):** the clip tool passes `carry`, and the frames carried from
  the previous call stay on the GPU (planes, pyramid, packed levels), so only new frames are uploaded
  and transformed. Only when a call is one piece of whole frames. The ring is the call's size (24
  frames on the Mac at k = 12). Same output. It should help the Mac more than the PC (half of each
  Mac call's upload, forward and packing was context): **please measure**, and watch memory, since
  the ring stays allocated between calls (it counts as free for the planner, like the pool).
- **For the Mac to do:** pull, rebuild, run the test, `climb.py --vs` against a saved pre-merge
  output, and time the tool on real 4K (`--start 60 --seconds 20 --timing`) against 7.5-9.3 fps.
- **Done on the M1 Pro (2026-12-02):** identical output; 4K in the tool 8.5 -> 10 fps and 0.7 GB
  less memory, from the v210 input. The ring stays off at 4K there (each call is two column tiles in
  the 4 GB budget; forcing one piece swapped and was slower), so nothing was changed for Metal. See
  "After merging the PC's v210, frame ring and planner work" in the speed log.
- **Later the same day:** `final_yuv.wgsl` converts each workgroup row's pixels once into workgroup
  memory (identical output, 54 -> 48 ms a 4K call here; untried on Metal). The chained search
  (now the default everywhere; `GIGDENOISE_CHAIN=0` is the old search, bit for bit) searches farther
  frames from the nearer frame's vectors and skips their coarse levels: 4 % faster here, passes both
  quality guards, output changes slightly. **On the Mac:** time it against `GIGDENOISE_CHAIN=0`
  (the search is a bigger share there) and save new `climb.py` baselines, since output changed. 16-bit planes were bounded at 4 % of
  a call here, but would also halve the Mac's frame store in shared memory. Outputs now carry a
  version stamp in their comment tag. Real-footage guard: `gpu_climb/real_guard.py` (needs the
  git-ignored `testset/pc_annlui`, PC only for now).
- **Done on the M1 Pro (2026-12-02, later):** the chained search (search 9 % faster) and the shared
  output conversion (84 -> 73 ms) help there too, and pass `quality.py` the same as on the PC. The
  Mac also now stores its pixel-at-a-time planes as 16-bit floats (`GIGDENOISE_HALF=0` for f32):
  a 24-frame 4K call fits in one piece, so the frame ring applies, and the 4K clip tool went from
  about 10 to about 13 fps (at most 1 code different from f32 in under 0.5 % of samples). New
  `climb.py` baseline there: `half`. See the speed log's 2026-12-02 M1 Pro sections.
- **Launchers (PC, 2026-12-02, evening):** the Mac now has one too. `denoise_clip.command` (double-click,
  drag clips, a folder, and optionally an EDL into its window, press Return), alongside
  `denoise_clip.bat` and a new `make_proxies.bat` on Windows. An EDL given among the inputs now
  counts as `--edl`, so selects work by drag and drop. **On the Mac:** pull (no rebuild needed),
  then double-click `denoise_clip.command` once to check it opens and finds ffmpeg; if macOS says
  it can't be opened, right-click > Open once, or `chmod +x denoise_clip.command`.
- **Shortcuts use `--preset auto` (PC, 2026-12-04, at the user's request):** `denoise_clip.bat` and
  `denoise_clip.command` pass it before the user's arguments, so a later `--preset` still wins.
  If the Mac had a local launcher change doing the same, the committed one now replaces it.

## From the M1 Pro (2026-12-03): presets that trade denoising for speed (Logan's idea)

`denoise_clip.py --preset full|fast|medium|light`, from a climb on the Mac (speed log, "Less
denoising for more speed"). The motion search needs less effort than it was given: 2 diamond steps
and no final diagonal check (`search_range=2, polish=False`; `polish` is new, a parameter through
`gpu_blend*` and search.wgsl's P.pad4 bit 2) keep the noise removal within 0.1 dB and the quality
guard within its limits, for half the search time; medium and light also average 4 and 3 frames
each side. Mac 4K clip tool: 13 / 16 / 22 / 26 fps. Default unchanged. **On the PC:** pull, rebuild
(the `polish` parameter changes the crate's signatures), run the test (it now also checks
`--preset medium`), and time the presets on real 4K.

## From the M1 Pro (2026-12-03, later): `--preset auto` and the Mac's chunk size

- `lab/clip_noise.py` measures a clip's shadow noise against the noise model (about 11 s at 4K, on the
  CPU; 4-8 s on the PC since 2026-12-04, see the speed log), and `denoise_clip.py --preset auto` uses it: light at 0.75x or below, medium to 0.9x, fast
  above, thresholds raised by the level above 1x (at most 2x). Python only, no shader change, so it
  should behave the same on the PC: after pulling, run `tests/test_clip_noise.py` and
  `tests/test_denoise_clip.py` (now also checks `--preset auto --noise 1.5`). Survey of 16 gig clips
  and the reasoning in `records/speed_log.md`, "Each clip's noise level". Also found there: real noise
  falls with brightness far below the model's (flat above DI 0.12), so midtone/highlight thresholds
  are 2-5x looser than intended; not changed.
- The Mac's 12 new frames per chunk was re-measured against 8, 16 and 24: 24 is 20-25 % slower, the
  others are within noise. `GIGDENOISE_CLIP_K` overrides it for measuring.

## Latest from the RTX 2070 SUPER session (2026-12-01): read this first on the Mac

The user's goal has moved from benchmark speed to using the denoiser on real projects. A summary
for Logan, a teammate, covering both machines in plain terms, is at
https://claude.ai/artifact/J8c5KQkSW81kBWf7EVENqd (it has the M1 Pro's numbers up to its sixth
session). Changes since the Mac last merged, all on this branch:

- **Correctness audit** (an independent review of everything since `bab665e`; details in
  `records/speed_log.md`, "Correctness audit"). Fixed: `nbr8`'s sums were used for a neighbour clamped
  at ±128 once the tried-vector list was full (`search_range` >= 5 only; Metal's `NSEEN = 0` with
  `NBR8 = true` hit it at any range, so check the Metal search after merging); the pool kept stale
  sizes (`release_pool()` added); every process crashed at exit (device now leaked); one-frame clips
  and `tr=0` panicked. Also: the memory budget now uses free VRAM where `VK_EXT_memory_budget` exists.
- **Real footage:** checked on the Ann Lui gig's camera files (the tuning set's clips aren't on the
  PC; equivalent items built with `lab/realset.py`): quality unchanged against `bab665e`, moving areas
  visually identical. Section "Real-footage check" in the speed log.
- **Batch-sized buffers:** strong, light, the blur temporaries, energy and the copied-out output hold
  one batch, not every frame (`lt0`/`lo0` in Params; `_gpu_plan` budgets 32 bytes per pixel-frame plus
  64 once and takes the planes' real size). About 80 -> 22 bytes per pixel-frame, so 4K fits one
  tile. This touched `blur_win.wgsl`, `blur4.wgsl` and `degrain_px.wgsl`; they were checked on Vulkan
  through their switches (bit-identical at 1080p) but **not on Metal**. At 4K the output changes
  slightly (tile seams gone). It should help the Mac at 4K too: please measure.
- **Borrowed from Metal:** the integer-SAD search and `blur_win`/`blur4` are now Nvidia's defaults too
  (both faster there, same output or quality); `degrain_px.wgsl` was slower on Nvidia, so it stays
  Metal-only. PC now: 0.0058 s/MP at 1080p (83 fps), 0.0063 at 4K (19 fps).
- **Clip tool, `denoise_clip.py`** (usage in the main `README.md`): turns R50 V camera clips into
  denoised editing files in C-Log3, with audio, frame rate and timecode. Default ProRes 422 LT (about
  2.1 GB a minute of 4K against 5.0 for DNxHR HQX, chosen because the user is short of storage;
  `--codec prores|prores-hq|dnxhr`). The camera's 10-bit 4:2:2 samples go to the GPU as they are
  (`forward_yuv.wgsl`, `final_yuv.wgsl`, `gpu_blend_yuv`), so the CPU only decodes and encodes.
  Chunked output is bit-identical to a whole-clip run (`tests/test_denoise_clip.py`). On the PC: 4K
  about 13 fps; the user ran a full 5-minute gig clip and confirmed the ProRes LT file opens fine in
  free Resolve 21.2 on Windows. On Windows it also replaces the transcode free Resolve needs there.
- **For the Mac to do:** pull and rebuild; run `tests/test_denoise_clip.py`; time a real clip
  (`python denoise_clip.py CLIP --start 60 --seconds 20 --timing`), which should use
  `prores_videotoolbox`; open the result in Resolve next to the camera file. Then check whether the
  batch-sized buffers, the audit's search fix and the YUV route changed Metal's speed (the PC's guess
  for the Mac is 8-10 fps at 4K in the tool). Free Resolve on the Mac opens the camera files directly,
  so there the tool is only for denoising.
- **Done on the M1 Pro (2026-12-01):** merged and tested; see "After merging the clip tool and
  batch-sized buffers" in `records/speed_log.md`. 4K went from about 10 to about 17 fps in
  `climb.py` (one tile now fits). One frame a batch made 720p-1440p 26-35 % slower on Metal, so Metal
  now batches two frames for pieces up to 4 MP: 1080p back to about 67 fps, output identical. The
  audit's search fix changes nothing on Metal in the quality scenes. The clip test passes; real 4K
  clips run at 4.7-5.6 fps in the tool, GPU-bound and probably short of memory. Tiles of different
  widths now share pooled buffers (output identical, small gain).
  Then, for memory: the tool's 4:2:2 output buffers hold only the kept frames, macOS decodes on the
  media engine (`-hwaccel videotoolbox`, bit-identical), and on macOS 4K reads 12 new frames a call
  instead of 24 (peak 8.9 -> 5.6 GB, swapping gone with Chrome open): real 4K about 6.4-6.8 fps.
  Then the search runs only for the kept frames (the context frames are only references): about
  98 ms per 4K output frame on the GPU, against 114-127, and 7.5-9.3 fps in the tool on real 4K,
  identical output. What's still repeated between calls is about a tenth of a call.

## From the Intel Arc 130V Linux session (2026-12-05, branch `gemini/speed-arc`): note for Cam

The Intel-only shader defaults (`blur_win`/`blur4`, `NSEEN=0`, wide-only `STRIP=32` for `P.w >= 2560`)
are gated behind `info.vendor == 0x8086` and don't touch the PC or the Mac. Four shared pieces did
change and should be re-checked after merging:

1. **GPU ProRes default now checks `gigdenoise_gpu.is_discrete()` instead of `sys.platform == "darwin"`**
   (`gpu/src/lib.rs`, `denoise_clip.py`). `ADAPTER` is cached in its own thread-local `OnceCell` so
   `is_discrete()` requests the adapter (~30 ms) without compiling shaders early (preserving the
   overlap of device/shader creation with ffmpeg decoder start-up). On the RTX 2070 SUPER PC
   `is_discrete()` returns `True` (GPU ProRes stays on); on the M1 Pro and Intel Arc it returns
   `False` (`prores_aw` on the CPU by default, +36-48 % on Intel Arc, identical output). **Please
   re-check on the PC** that `gigdenoise_gpu.is_discrete()` returns `True`, GPU ProRes stays on by
   default, and whole-clip start-up / speed are unchanged; **on the Mac** check `is_discrete()`
   returns `False` and `tests/test_denoise_clip.py` still passes.
2. **`STRIP_MIN_W` constant in `gpu/src/wgsl/degrain.wgsl`:** `if (STRIP > 0u && P.w >= STRIP_MIN_W)`.
   On Nvidia `STRIP_MIN_W` is `0u` (identical behaviour to before); Metal uses `degrain_px.wgsl`.
   **Re-check** one `climb.py --vs` and `tests/test_denoise_clip.py` on the PC to confirm zero diff
   and unchanged speed.
3. **Vulkan `v210` in-place import under opt-in `GIGDENOISE_IMPORT=1`** (`gpu/src/lib.rs`): off by
   default on Vulkan, unchanged on Metal. On Intel Arc Linux it was 6/6 stable (0 crashes) but
   14-18 % slower at 4K than copying, so it remains opt-in.
4. **Improved `gpu/src/wgsl/degrain_px.wgsl`** (2026-12-06, Session 2): split the `k` loop at
   `nk_light = min(nk, 2*light_tr)` so the light average folds in as a prefix sum (drops 5 live
   accumulator registers and the per-`k` branch; 4K `degrain_px` 232 -> 224 ms on Intel Arc,
   `quality.py` 0.000 dB), replaced `tab: array<vec4<f32>, 128>` (`bitcast<f32>` of integer motion
   vectors) with separate `g_vec: array<vec2<i32>, 128>` and `g_wt: array<vec2<f32>, 128>` arrays
   (avoids Vulkan subnormal flushing), and added `STRIP`/`STRIP_MIN_W` (0 on Metal, no-op there).
   **Please re-check on the Mac** (`climb.py --vs` and `tests/test_denoise_clip.py`) since Metal
   uses `degrain_px.wgsl` by default — the prefix-sum split should either match or slightly speed up
   Metal too.
5. **Intel-only Session 2 defaults (`info.vendor == 0x8086` in `gpu/src/lib.rs`, `"Intel" in adapter`
   in `lab/denoisers.py`, `not is_discrete()` in `denoise_clip.py`):** `forward_yuv` and `down` use
   `(32, 4)` workgroups; `search_int` + `dot4` + `(32, 4)` search WG and `planes_px` (`degrain_px.wgsl`
   with `half_px`) are now ON by default on Intel; `_gpu_mem_mb` budgets ~27 % RAM on integrated
   Intel Linux and `denoise_clip.py` uses `k = 12` at 4K for `not is_discrete()` (matches existing
   Mac `k = 12` and PC `k = 24`). `tests/test_denoise_clip.py` updated to recognize Intel's `half`
   default alongside Metal's. **PC & Mac check:** verify `is_discrete()` is `True` on PC (keeps
   `k = 24`, GPU ProRes, planar `degrain.wgsl`) and `False` on Mac (keeps `k = 12`, CPU `prores_aw`,
   `degrain_px.wgsl`), and both test suites pass.
6. **Preset restructure (`denoise_clip.py`, `denoise_clip.command`, `tests/test_denoise_clip.py`,
   `README.md`):** replaced `full` + `fast` with `strong` (`tr=6, search_range=2, polish=False`,
   default for typed CLI) alongside `medium` (`tr=4`), `light` (`tr=3`) and `auto` (picks
   `light`/`medium`/`strong`). Rationale: all tiers share the same detail-preservation target
   (`quality.py --vs base` within 0.02 dB on scenes B/C and +0.26 dB on scene A) and trade off
   denoising strength against speed, without mixing a speed name (`fast`) into strength names.
7. **New Intel-default GPU wins (Rounds 22–26, gated behind `info.vendor == 0x8086` except bit-identical
   `one_lum`, overridable for PC/Mac testing):**
   - `GIGDENOISE_SUB_SEARCH=1` (`search.wgsl`): alternating `(bx ^ by ^ pair_d ^ pair_side) & 1`
     2:1 row-subsampled 16x16 search + complementary 8-row exact final SAD + halved diamond range
     for chained `d >= 3` (4K search L0 384 -> 166 ms, 2.3x faster; `quality.py` A +0.26 / B -0.008 /
     C -0.007 dB; +13 % `fast`, +21 % `full` on real 4K; **worth trying on PC and Mac too!**).
   - `GIGDENOISE_SL_HALF=1` + `GIGDENOISE_BAKE_DI=1` (`lib.rs`, `common.wgsl`, `blur4.wgsl`,
     `blur_win.wgsl`, `final_yuv.wgsl`): packs strong+light into one `f16` `vec4<u32>` + `f32`
     light Y for blur, and bakes `di_decode` into `inv_tab` on CPU (`final_yuv` -17.3 %, `degrain`
     -5.2 %, 0.000 dB diff on `quality.py`, 72.5 dB real 4K PSNR).
   - `GIGDENOISE_PX_SHARED=1` (`degrain_px_shared.wgsl`): Intel-only `f16` refs-outer 4-block
     sample-sharing + prefix-sum split (`degrain` 5.11 -> 4.28 s on real 4K, -16.2 %; Metal keeps
     blocks-outer `degrain_px.wgsl`).
   - `GIGDENOISE_SYM_SEARCH=1` (`lib.rs`, `search_rev.wgsl`): symmetric frame-pair search — searches
     only forward pairs `(t, t+d)`, caches carried forward MVs in `FrameStore` (halving `search_w3840`
     4.14 -> 2.05 s and coarse pyramid -42 %), and derives all backward pairs `(ti, ti-d)` in a single
     barrier-free `search_rev.wgsl` dispatch (fused 2-candidate 16-row SAD scoring inverse-warped `-f1`
     and `-f0`/`(0,0)`). Total 4K search -31 %, +6.6–10.2 % real 4K `strong`, 0-code chunk diff, and
     **improved** `quality.py --vs base` across all 3 scenes (A +0.476, B -0.003, C -0.008 dB; **worth
     trying on PC and Mac too!**). Note: `pairs` stride changed from 3 to 4 `u32`s and a bug in `search.wgsl`
     `b == 8` (coarse levels) under `SUB_SEARCH` was fixed.
   - `GIGDENOISE_HALF_ENERGY=1` (`blur4.wgsl`, `final_yuv.wgsl`, `final.wgsl`, `lib.rs`): fuses 2x2
     downsample directly into `blur4y(hp=true)` (coalesced `vec2<f32>` writes), runs `energy_sigma` at
     half-res with variance-matched sigma (`sqrt(sigma^2 - 0.5)/2`), and reads nearest-neighbor in
     `final`/`final_yuv` (isolated 4K `blur` 52.6 -> 31.7 ms, -39.7 %; real 4K `blur` 1.28 -> 0.67 s,
     -47 %; `quality.py` B 0.000 / C -0.008 dB OK).
   - `GIGDENOISE_ONE_LUM=1` (`forward.wgsl`, `forward_yuv.wgsl`, `down.wgsl`, `pack.wgsl`, `lib.rs`,
     bit-identical): whenever `planes_px && per == 1` (copied-in frames), runs `forward -> pack -> down`
     per frame with 1-frame scratch buffers for `lum0` and `pyr`, freeing **~1.06 GB VRAM** in
     `FrameStore` at 4K (unchanged on Metal `v210_import` where `per == t_len`, and Nvidia where
     `planes_px == false`).
8. **Full round-by-round record** (Rounds 1-26, reaching **15–17.7 / 16–18.3 / 16–20.8 fps** across
   `strong`/`medium`/`light` at 4K and **0.0054 s/MP / 92.7 fps** at 1080p on Intel Arc 130V) is in
   `records/speed_log.md` under "GPU speed climb on the Intel Arc 130V laptop, again (2026-12-05)".

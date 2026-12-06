# Speed climb (quality held constant)

Speed is the median of three runs of `python bench.py <denoiser>` on a 13-frame, 1920x1080 crop of real
4K footage at full pixel scale, on this 4-core cloud machine. Quality is checked by rescoring the tuning set.

| Step | Change | Round-6 settings (s/MP-frame) | Speed-up | Quality |
|---|---|---|---|---|
| Start | | 1.18 | 1.0x | +7.648 dB |
| 1 | VapourSynth renders 4 frames at once instead of one (MVTools and BM3D are single-threaded per frame) | 0.74 | 1.6x | identical |
| 2 | Noise-equalising transform and texture blend run on 4 threads | 0.53 | 2.2x | identical (every measure and every clip unchanged) |

Round-5 settings (no spatial BM3D) now run at 0.43 s/MP-frame.

Where the time goes now (round-6 settings, single-threaded stage timings): MDegrain analysis and averaging
about 0.33, spatial BM3D 0.12, texture blend 0.11, the two transforms 0.09 together.

## Round-5 settings (chosen version)

Starting point: round 5 after steps 1-2, 0.425 s/MP-frame. Acceptance (`compare_speed.py`): quality checked against
this fixed start, score may fall at most 0.1 dB, every guard within tolerance, texture may fall at most 0.01 on any
clip, and at least 1.10x faster than the current fastest.

| Step | Change | s/MP-frame | vs start | Quality vs start | Result |
|---|---|---|---|---|---|
| 3a | Motion search on brightness only | 0.294 | 1.45x | moving areas -0.21 dB, worst regions -0.27 dB | rejected |
| 3b | ...and smaller block overlap | 0.229 | 1.86x | moving -0.50 dB, SSIM and colour noise worse | rejected |
| 3c | Whole-pixel motion search (colour still used) | 0.338 | 1.26x | all held | accepted |
| 3d | ...and a narrower search refinement | 0.324 | 1.31x | all held | (superseded) |
| 3e | Brightness-only, whole-pixel search, colour matching loosened to compensate (thSADC 450) | 0.250 | 1.70x | all held; score +0.36 dB, texture 0.780 to 0.817 | **accepted** |

## Rust rewrite (bold option, approved overnight)

`rust/` reimplements the round-5 pipeline from scratch (no MVTools, no VapourSynth): noise-equalising
transform, hierarchical whole-pixel block matching on brightness (16x16 blocks every 8 px), MDegrain-style
weighted averaging for the strong and light results in one pass, texture blend, inverse transform, all in
one multi-threaded call. Built with `maturin develop --release`; used as the `rust_blend` denoiser.

| Version | s/MP-frame (median of 5) | Quality vs round-5 start | Result |
|---|---|---|---|
| round5_fast (MVTools, step 3e) | 0.232 | accepted earlier | |
| Rust v1 | ~0.18 | worst regions -0.16 dB, flicker +3.0 % (just outside tolerance) | rejected |
| Rust v2: cheaper diamond search, zero-copy input | 0.124 | all held; score +6.30 dB (start +5.81), texture 0.809 | **accepted** (1.9x over MVTools fast, 3.4x over the round-5 start) |

| Rust v3 (single-pass averaging restored, no output copy) | 0.127 | identical output to v2 | accepted |

Rust v3 is 3.3x faster than the round-5 start (0.425) and 9x faster than the original round-6 timing (1.18),
on the same benchmark.

Blind council check, real footage, MVTools round 5 against Rust v3: the two are near-identical. Three of four
judges preferred Rust (cleaner colour noise, crisper moving hair); one preferred MVTools because of an apparent
colour shift in the darkest panning shot. Averaged over all frames there is no colour bias (R-G +0.2, B-G +0.7,
brightness +0.8 levels for Rust against -0.1, +0.7, +0.7 for MVTools): the per-frame difference is Rust removing
more of the coarse colour mottle. Both lift near-blacks by under a level on average.

## GPU speed climb on an Intel Arc 130V laptop (Core Ultra 5 226V, Vulkan, plugged in, performance mode)

Measure: median of 5 runs (3 at 4K) of `gpu_blend` on 13 synthetic frames, seconds per megapixel-frame.
Quality guard: PSNR against the clean picture on three synthetic 1080p scenes (slow pan; texture with a
moving object; smooth uneven sub-pixel flow, which loses 0.58 dB with `search_range=1`), within 0.05 dB
overall and 0.15 dB on the worst 5 % of regions. Rounds 1-5 kept output bit-identical; later rounds are
"same quality".

| Round | Change | 1080p | 4K | Result |
|---|---|---|---|---|
| start | | 0.98 | 1.06 | |
| 1 | frame windows as long as memory allows (were 1 output frame each) | 0.112 | 0.124 | kept |
| 2 | unclamped SAD fast path | 0.103 | 0.115 | kept |
| 3 | don't re-score vectors already tried | 0.081 | 0.090 | kept |
| 4 | current block cached in workgroup memory | 0.172 | 0.191 | undone |
| 5 | stop a SAD once it can't win | 0.076 | 0.085 | kept |
| 6 | one subgroup per block (lanes over pixels) | search 1.4 s vs 1.06 s | | undone |
| 7 | brightness in textures | search 3.0 s vs 1.06 s | | undone |
| 8 | search on half-float brightness, 2 pixels per word | 0.056 | 0.063 | kept |
| 9 | one copy each way between numpy and the GPU | 0.042 | 0.050 | kept |
| 10 | tiles and windows chosen for least work in a 2 GB working set | 0.037 | 0.044 | kept |
| 11 | search on 8-bit brightness, 4 pixels per word | 0.032 | 0.040 | kept |
| 12 | averaging: vector read once for 3 planes; interleaved planes; half-float references | | | undone (no gain / slower) |
| 13 | search workgroup shapes 16x4, 32x2, 64x1 | | | 8x8 stays fastest |
| 14 | directly mapped input/output buffers | 0.032 | | undone (no gain) |
| 15 | multi-threaded upload/readback copies | 0.038 | | undone (slower) |
| 16 | zero copy: numpy arrays imported as GPU buffers (VK_EXT_external_memory_host), once per call | 0.0275 | 0.035 | kept as opt-in (`GIGDENOISE_IMPORT=1`): lost the GPU twice at 4K |

Rust CPU on the same machine: 0.048-0.049 at 1080p, so the GPU version is about 1.5x faster there. At 4K
both vary widely with memory pressure on this 16 GB machine (Rust 0.054-0.092, GPU 0.040-0.078).
The search is memory-bound, not arithmetic-bound: shrinking the data it reads gave the big wins, while
spreading each sum across lanes, textures and on-chip tiles all slowed it down. Remaining time at 1080p
(about 1 s per 13-frame clip): search 41 %, averaging 21 %, copies in and out about 17 %, blurs 8 %.

Round 16 (zero copy, opt-in). The laptop's GPU shares main memory with the CPU, and its Vulkan driver supports
VK_EXT_external_memory_host, so the frames and the output array are imported in place as GPU buffers:
the forward transform reads the numpy frames directly (any positive strides) and the final stage writes
the kept crop straight into `out`. Both arrays are imported once per `denoise_tiles` call and shared by
all tiles; importing per tile was slower at 4K, because column tiles each span the whole array and
pinning it seven times cost more than the copies saved. Interleaved A/B on the same build, 4 pairs each: 1080p 0.0275 vs 0.0318 (14 % faster), 4K 0.035 vs 0.039 (11 %
faster). Output identical to round 11 at both sizes. Without the extension (other drivers, other
backends) or for arrays too large for one binding, it falls back to copying per tile.
It is off by default because it is not yet reliable: in 15 runs of four 4K clips each, 2 ended with the
Vulkan device lost, both while the machine had only about 5 GB free and was swapping; 8 runs of the
copy path in the same conditions, and every 1080p run, were fine. The likely cause is the kernel
moving or reclaiming the imported pages while the GPU uses them (they can't be locked in memory: the
memlock limit here is 8 MB). Turn it on with `GIGDENOISE_IMPORT=1`.

## GPU speed climb on an Nvidia RTX 2070 SUPER (8 GB, Windows 11, Vulkan, Core i5-13500)

Same measure and quality guard as the Intel climb, with a fresh quality `base` made on this machine.
Repeat runs of unchanged code differed by about 4 %, and other programs on the desktop (Reaper,
browsers) shifted whole runs by up to 15 %, so close calls were measured interleaved in one process.
Every kept change passed the quality guard (all scenes within 0.001 dB of base).

| Round | Change | 1080p | 4K | Result |
|---|---|---|---|---|
| start | branch as handed over (wgpu picks Vulkan) | 0.0233 | 0.0267 | |
| 1 | on a discrete GPU, `mem_mb` defaults to 3/4 of its own memory (6 GB here): 1 tile at 1080p (was 2), 2 at 4K (was 7) | 0.0215 | 0.0238 | kept (output changes only by the old tile seams) |
| 2 | averaging, blurs and final mix in batches of output frames, each batch copied back while the GPU works on the next | 0.0180 | 0.0181 | kept, identical output |
| 3 | averaging reads each reference's vector and SAD once for all three planes | 0.0166 | | kept (output within 1e-7); averaging 111 → 94 ms |
| 4 | search workgroups 16x4 on Nvidia (8x8, 32x1, 32x2, 16x8, 4x8, 8x4, 16x2, 64x1, 32x4, 16x16 also tried) | 0.0152 | 0.0165 | kept, identical output |
| 5 | frames copied in one at a time, each transformed while the next is copied | 0.0131 | 0.0147 | kept, identical output |
| 6 | averaging and blur workgroup shapes 16x4, 32x2, 32x1, 16x8 | | | 8x8 stays (others within noise, 32x1 slower) |
| 7 | search keeps the workgroup's patch of the current frame in workgroup memory (Nvidia only) | 0.0122 | 0.0133 | kept, identical output; lost on Intel in its round 4 |

Rust CPU on the same machine: 0.036 at 1080p and 0.033 at 4K, so the GPU version is now 3x faster
at 1080p (about 40 frames a second) and 2.4x at 4K (about 9).

Notes:
- The copies were the main new cost of a discrete card, as expected, but not mainly because of
  PCIe: at 1080p the bus copy took about 40 ms of a 575 ms run, while copying out of the mapped
  staging buffer into numpy (including first touch of the fresh output array) took about 65 ms and
  writing the input about 35 ms. Rounds 2 and 5 hide both behind GPU work; the run is now GPU-bound
  (stages sum to about 0.31 s of a 0.33 s run at 1080p).
- Batching the end stages one frame at a time was best (two frames the same at 1080p, 10 % slower
  at 4K; one batch of all frames 15-25 % slower). `GIGDENOISE_BATCH_FRAMES` sets it.
- 6 GB is safe here with 1.7 GB held by other programs; a run that overflows the card's memory
  doesn't fail on Windows but spills into system memory, so watch for that on smaller cards.
- Rounds 2, 3 and 5 also apply to the Intel laptop and haven't been measured there. Rounds 4 and 7
  are Nvidia-only, round 1 discrete-only.
- Remaining time at 1080p (stages run one at a time): search 35 %, averaging 24 %, copies 27 %
  (now overlapped), forward 5 %, blurs 5 %. Not tried yet: subgroup operations in the search,
  caching reference tiles, and DirectX 12 (wgpu picks Vulkan, and the discrete-memory query is
  Vulkan-only).

### Second session: the motion search (RTX 2070 SUPER)

Measured with `gpu_climb/search_time.py`, the full-resolution search alone (it was over 90 % of the
search): median of 5 profiled runs, repeatable to about 1 %. `profile.py` now splits the search by level.

| Round | Change | Level-0 search, 1080p | Whole run 1080p / 4K | Result |
|---|---|---|---|---|
| start | after round 7 above | 109 ms | 0.0122 / 0.0133 | |
| 8 | tried-vector list 16 long (was 32) | 106.6 ms | | kept, identical output |
| 9 | integer byte differences instead of float (no int-to-float conversions) | 110.6 ms | | undone |
| 10 | brightness padded by 64 px of repeated edge pixels, so edge blocks take the fast path | 84.4 ms | 0.0113 / 0.0126 | kept, quality within 0.001 dB |
| 11 | 16x16 SAD rows unrolled, a row's 9 words loaded before use | 50.3 ms | 0.0102 / 0.0112 | kept, identical output |
| 12 | 8x8 SAD rows unrolled too (coarser levels 9.9 → 7.4 ms) | 50.5 ms | 0.0098 / 0.0111 | kept, identical output |
| 13 | two rows per step; early exit checked every fourth row | 50 ms; 55-60 ms | | undone |
| 14 | workgroup shapes re-tried after 11-12 | 16x4 51.0, 16x8 50.7, 8x8 52.0, others 53-55 ms | | 16x4 stays; the current-frame tile still matters (68 ms without) |
| 15 | each diamond step scores its 4 neighbours in one pass over 18 reference rows | 47.0 ms (4K 188 vs 208) | 0.0097 / 0.0109 | kept, identical output |
| 16 | the same pass also keeping the 4 diagonal sums | 59 ms | | undone |

Final `bench_laptop.py`: GPU 0.0097 at 1080p (about 50 frames a second) and 0.0113 at 4K (about
11), against Rust CPU 0.0365 and 0.0338.

Notes:
- A temporary counter in the shader settled what to do: 13.2 candidates are scored per
  full-resolution block, the early exit almost never fires (15.2 of 16 rows read), and 0.66 of the
  13 scores took the per-pixel clamping path at the frame edge. Round 10 removed those.
- After round 10 the search was waiting on memory latency, not bandwidth or arithmetic: avoiding
  conversions did nothing, while letting a row's loads overlap (round 11) cut it by 40 %. Once that
  was hidden, arithmetic started to count, which is why the 8-sum pass (round 16) lost and the
  4-sum pass (round 15) won.
- Rounds 8-12 and 15 apply on every GPU and haven't been measured on Intel or the Mac.
- Remaining time at 1080p (stages one at a time): averaging 27 %, copies 34 % (overlapped in a
  normal run), search 20 %, forward 7 %, blurs 6 %. The averaging is now the largest GPU stage.

### Third session: the averaging step (RTX 2070 SUPER)

Measured with `gpu_climb/search_time.py --stage degrain` (median of 5 profiled runs; about 5 % noise
between runs here), also on the quality guard's scenes with `--scene A/B/C`, since the benchmark's
uniform pan could flatter changes that depend on the motion.

| Round | Change | Averaging, 1080p benchmark | Result |
|---|---|---|---|
| start | after round 16 above | 86-90 ms | |
| 17 | each (block, reference) vector and weight worked out once per 8x8 workgroup in workgroup memory | 80-83 ms | kept (folded into 18) |
| 18 | references outer, blocks inner: a block whose vector equals an earlier block's reuses its samples | 49-51 ms | kept, output within 1e-7 |
| 19 | planes stored a pixel at a time (one 16-byte read per sample) | 55 ms | undone (as on Intel) |
| 20 | reuse decision and entry packing done once per workgroup | 56 ms vs 48-49 back to back | undone |
| 21 | window weights from a 16-entry table instead of sin | 52-53 ms | undone (no gain) |

Round 18 on the quality scenes, before → after: slow pan 83 → 53 ms, moving object 80 → 48 ms,
uneven sub-pixel flow 94 → 44 ms. Neighbouring blocks share vectors often enough even under uneven
motion; real footage with many independent motions will gain less.

Final `bench_laptop.py`: GPU 0.0083 at 1080p (about 58 frames a second), against Rust CPU 0.035.
At 4K the GPU is 0.0101-0.0113: the run is now limited by the CPU copying results into numpy
(about 0.49 s per 13-frame 4K clip, including first touch of the fresh output array, against about
0.68 s of GPU work), so the 4K figure barely moved this round. Speeding up that copy (several
threads, or reusing an output array) is the next thing for 4K.

### Fourth session: copies and buffers at 4K (RTX 2070 SUPER)

`GIGDENOISE_DBG=1` now prints, per piece, the upload, the search-to-end time, and the read-back's
waiting and copying. At the start, each 4K tile spent 210-260 ms copying 650 MB into numpy on one
thread (about 3 GB/s) against about 325 ms of GPU work, so the copy, not the GPU, set the pace.

| Round | Change | 1080p | 4K | Result |
|---|---|---|---|---|
| start | after round 18 | 0.0083 | 0.0101-0.0113 | |
| 22 | read-back copy on several threads (half the logical CPUs, at most 8; 4 and 8 the same) | 0.0082 | 0.0094 | kept, identical output; copy 80-107 ms per tile |
| 23 | upload copy on several threads | | | undone: it already ran at about 9 GB/s |
| 24 | GPU buffers reused across pieces and calls of the same shape | 0.0065 | 0.0070 | kept, identical output |

Round 24. Allocating and freeing a 4K tile's few GB of buffers cost about 30 ms each way, and wgpu
zero-fills every new buffer on the GPU; with reuse, a 4K tile's search-to-end time fell from 325 to
262 ms and its whole run from 470 to 336 ms. The pool is used only while every piece of a call has the
same input and kept shape, so it never holds more than one piece's working set, and it keeps those
buffers allocated between calls (`GIGDENOISE_POOL=0` turns it off). The 1080p gain comes from
repeated calls at one size, which is how a video filter calls it; the first call at a new size
still pays for allocation.

Final `bench_laptop.py`: GPU 0.0064 at 1080p (about 75 frames a second) and 0.0070 at 4K (about
17), against Rust CPU 0.035 and 0.033: 5.4x and 4.7x. Remaining 4K time per tile: upload about
72 ms with the GPU mostly idle, then about 262 ms GPU-bound.

### Correctness audit (2026-12-01)

An independent review of everything since `bab665e` (run on the 2070 SUPER, Metal paths emulated)
found, and these are now fixed:
- With `search_range` 5 or more, once the tried-vector list (16 entries) was full, a vector at the
  ±128 limit could take the one-pass sum of the position one pixel beyond it, so its SAD was
  understated. The one-pass sums are now used only for unclamped neighbours. On the review's zoom
  clip the one-pass and plain searches are now identical at ranges 3, 4, 5 and 8 (before: up to
  1.6e-2 apart at 5 and 8). Default `search_range=4` was never affected.
- The buffer pool kept buffers of sizes the last run didn't use (for example after `tr` changed);
  it now keeps only the last run's buffers. `gigdenoise_gpu.release_pool()` frees it.
- Older bugs: every process using the GPU crashed at exit (the device is now leaked at shutdown),
  and a one-frame clip or `tr=0` panicked on an empty buffer (buffers are now at least one word).

It also noted that the memory budget ignored VRAM other programs hold; that is fixed below.
Default output is bit-identical to before the fixes, and speed is unchanged.

### Memory budget from free VRAM (2026-12-01, RTX 2070 SUPER)

The budget for a discrete GPU was 3/4 of its memory whatever else was using it. It is now capped
by what the driver says this process can still allocate (`VK_EXT_memory_budget`, heap budget minus
usage, counting this process's pooled buffers as free), less 512 MB, with a floor of 512 MB:
`gigdenoise_gpu.available_memory()`. With the card free nothing changes (7019 MB free, so still
5991 MB and the same plan). 4K, steady state, median of three runs after a warm-up:

| | free-memory budget | old fixed 5991 MB |
|---|---|---|
| nothing else on the GPU | 0.75-0.79 s (5991 MB, 2 tiles) | 0.80 s |
| another process holding about 5 GB, idle | 1.27-1.30 s (4500 MB, 3 tiles) | 1.51 s |
| another process holding about 5 GB, busy | 2.09-2.52 s (4491 MB, 3 tiles) | 2.98 s |

With the old budget the card ran at 7.7-7.8 GB of 8 GB; with the new one at about 4.5-4.8 GB, as
Windows can then move the other process's idle memory out. On Windows the driver's budget lets a
process use more than is physically free (it pages other processes out), so the cap is gentler
than nvidia-smi's free figure; on Linux, where over-allocating fails instead, it matters more.

### The M1 Pro's Metal shaders tried on the RTX 2070 SUPER (2026-12-01)

Stage times from `search_time.py` (median of 3, two alternating rounds each):

| Option | Stage, 1080p | Result |
|---|---|---|
| integer-SAD search (`GIGDENOISE_SEARCH_INT=1`, rounds 27-34) | full-resolution search 47.0 / 46.8 → 39.9 / 39.9 ms | kept on Nvidia |
| `degrain_px.wgsl` (`GIGDENOISE_DEGRAIN=px`, rounds 39-41) | averaging 31.2 / 30.4 → 40.8 / 40.9 ms; forward 5.1 → 6.6 ms (pixel-at-a-time planes) | stays Metal-only |

Integer search, whole run back to back: 1080p 0.0065-0.0066 → 0.0062-0.0064, 4K 0.0074-0.0079 →
0.0072. Quality guard within 0.001 dB of base; real-footage gain on the Ann Lui items +6.714 dB
against +6.705; real 4K windows 17.1-19.0 fps against 16.2-18.5. It is now the default on Nvidia
as well as Metal (Intel still untried). Final `bench_laptop.py`: GPU 0.0062 at 1080p (78 frames a
second) and 0.0069 at 4K (17.5), against Rust CPU 0.037 and 0.037.

### Blurs (2026-12-01, RTX 2070 SUPER)

`search_time.py --stage blur` (four one-axis passes per frame) and `--stage hp2`, 1080p:

| Change | Blurs + hp2, 1080p | 4K blurs | Result |
|---|---|---|---|
| start | 17.8 + 1.7 ms | 65 ms | |
| each 16x16 workgroup loads its strip (16 lines plus the radius each side) into workgroup memory once; taps summed from it in the same order | 12.7 + 1.7 | 42.5 | kept, identical output |
| (light - blurred)^2 formed while loading the third blur, so the hp2 pass is gone | 12.4 | | kept, identical output |

### Where a real file's time would go (2026-12-01, this PC, 4K 10-bit 4:2:2 HEVC from the R50 V)

ffmpeg on 240 frames of C029: CPU decode 58 fps (62 with the lab's conversion to 16-bit RGB);
the 2070 SUPER can't decode 4:2:2 HEVC (ffmpeg fell back to the CPU); ProRes 422 HQ encode on the
CPU 17.5 fps; 10-bit HEVC encode on NVENC 53 fps (4:2:0 only). The lab's numpy colour conversions
take 1.8 s per 4K frame into DWG/DI and 1.6 s back to C-Log3 (one thread), so a file tool must do
them on the GPU. The GPU denoise itself is about 17.5 fps at 4K; real time at 23.976 fps needs
0.0050 s/MP, about 1.4x faster than now.

### Real-footage check (2026-12-01, RTX 2070 SUPER)

The tuning set's real clips aren't on this PC, so equivalent items were built with
`lab/realset.py` from the original camera files of the same gig (Ann Lui, C028-C032; 10 items, two
per clip, into the git-ignored `testset/pc_annlui/real`), plus three 13-frame 4K windows from the
middle of performances (C029 at 90 s, C031 at 30 s, C032 at 120 s; 36-40 % of each frame moving).
The GPU code from before these sessions (`bab665e`, run with the same 5991 MB budget so tiling
matches) was built from a worktree for comparison.

| | real gain, static areas (mean of 10) | 4K speed on the motion windows |
|---|---|---|
| GPU before (`bab665e`) | +6.705 dB | 4.8-5.3 fps |
| GPU now (`23c6325`) | +6.705 dB (each item within 0.04 dB) | 16.2-18.5 fps |
| Rust CPU | +6.598 dB | 3.3-3.4 fps |

In moving areas the new and old GPU output agree to 60-62 dB PSNR (63-64 dB over the whole frame),
against about 46 dB between either and the CPU version. Fewer than 0.07 % of pixels differ by more
than 0.01, in spots of at most about 30 pixels; the largest differences (0.025-0.028) are at the
frame edges, in near-black areas, where the edge padding changes the order of the sums and a block
occasionally picks another vector. Side-by-side crops of the worst spots show no visible
difference. The C030 items have little static area (3-9 %), so their gains are less reliable.


## GPU speed climb on an M1 Pro MacBook (16 GB, Metal, plugged in, Low Power Mode off)

Seconds per megapixel-frame from `gpu_climb/climb.py` (median of 5 runs at 1080p, 3 at 4K). Quality
guard baseline made on this machine; every kept change passes it.

| round | change | 1080p | 4K | result |
|---|---|---|---|---|
| 0 | branch as handed over (two runs) | 0.0374-0.0382 | 0.0525-0.0603 | |
| 1 | zero copy on Metal: numpy arrays wrapped with `newBufferWithBytesNoCopy` | 0.0326 | 0.0386 | kept, on by default on Metal |
| 2 | working set a quarter of system memory on Metal (4 GB here) instead of 2 GB | 0.0283 | 0.0297 | kept |
| 3 | search workgroup shapes 16x4, 32x1, 32x2, 4x8, 8x4, 16x8 | | | 8x8 stays (16x4 about 2 % faster at 1080p, too small to keep a per-platform shape) |

Final `bench_laptop.py`: GPU 0.028 (17 frames/s) at 1080p and 0.032 (3.8 frames/s) at 4K, against
Rust CPU 0.046 and 0.064 on the same Mac. The machine warms up over long runs, which moves 4K
timings by up to 20 % between runs of the same build, so compare changes by alternating builds.

Round 1. Same idea as Intel round 16, through Metal instead of Vulkan: the pages holding each array
become a shared-storage MTLBuffer, so no frames are copied in or out. Output bit-identical. Unlike the
Vulkan version it showed no faults: 25 4K runs in a row, alternating contiguous and strided input,
all finished with identical output. Turn it off with `GIGDENOISE_IMPORT=0`.

Round 2. With 4 GB the 1080p clip needs no spatial tiles and 4K needs three column tiles instead of
seven. 8 GB was a further 5 % faster at 4K (two tiles) and the same at 1080p, but is half this
machine's memory. Tiling changes the output slightly; the quality guard moved by at most 0.001 dB.
`GIGDENOISE_MEM_MB` overrides the budget.

Remaining time at 4K: search 62 %, averaging 20 %, blurs 10 %, copies none.

### After merging the RTX 2070 SUPER work (re-measured on the same M1 Pro)

The merged code was 12 % slower here at 1080p and 5 % at 4K than the Mac's own last build, measured
by alternating the two builds. Two of the Nvidia changes cost time on Metal:

- The search's workgroup-memory patch is switched off away from Nvidia, but the shader still declared
  it (about 5 KB), and Metal reserves declared workgroup memory whether it is used or not. That made
  the search 14 % slower. It is now declared with one element when unused. Turning the patch on
  (`GIGDENOISE_SEARCH_TILE=1`) was 6 % slower at 1080p and no faster at 4K.
- Reading each vector once for all three planes made the averaging about 10 % slower here (the reverse
  of Nvidia). The per-plane shader is kept as `degrain_planes.wgsl` and used by default on Metal;
  `GIGDENOISE_DEGRAIN=planes/once` overrides it.

The rest carries over without loss. One-frame batching of the end stages was within noise of a single
batch (`GIGDENOISE_BATCH_FRAMES=13`), because with zero copy there is nothing to overlap. 16x4 search
workgroups were 2-3 % faster at 1080p and up to 5 % at 4K in three interleaved comparisons, so Metal now
uses them too. Output is identical to the Mac's earlier build throughout.

Result: GPU 0.0272 (17.7 frames/s) at 1080p and 0.0301 (4.0 frames/s) at 4K, against Rust CPU 0.045
and 0.053.


### After merging the RTX 2070 SUPER search work (same M1 Pro)

The search rounds 8-16 above carry over well: alternating the Mac's previous build with the merged one
gave 0.0273 → 0.0207 at 1080p (24 % faster) and 0.0308 → 0.023 at 4K (25 % faster), about 24 and 4.3
frames a second, with the quality guard passing (within 0.002 dB; the edge padding changes the output
slightly). Turning the current-frame patch on, or going back to 8x8 search workgroups, moved the
time by 1-3 % either way across two interleaved runs, which is within the drift here, so the
defaults stay. The Metal-only averaging choice was not re-checked after this merge.

### After merging the RTX 2070 SUPER averaging work (same M1 Pro)

- The new sample-sharing averaging (`degrain.wgsl`) is slower here, not faster: 190-210 ms against
  150 ms for `degrain_planes.wgsl` on the benchmark and on scene C, and the whole run 10 % slower
  (two interleaved runs). Metal keeps `degrain_planes.wgsl`.
- The full-resolution search took 270 ms here against 47 ms on the 2070 SUPER, far more than the
  hardware difference, and no workgroup shape moved it. Two things in it are slow on Metal: the
  tried-vector list (a dynamically indexed private array) and the one-pass neighbour sums. Without
  both, the search takes 200 ms (27 % less) and the coarser levels 20 ms instead of 36, with
  identical output, because re-scoring a vector can never replace the best. Metal now skips both;
  `GIGDENOISE_SEARCH_PLAIN=0` restores them. Whole run: 0.0214 → 0.0196 at 1080p, 0.0247 → 0.0218 at
  4K, back to back.
- Shader bounds checks (wgpu adds them on Metal) cost about 7 % of the search and the averaging.
  `GIGDENOISE_UNCHECKED=1` turns them off for measuring; it is not the default, because the frames are
  numpy memory used in place and an indexing slip would then corrupt it silently.
- `GIGDENOISE_SUB="old=>new|||old2=>new2"` substitutes text in every shader at load, for trying shader
  variants without rebuilding.
- Resources: the run is GPU-bound (stage times add up to the wall time), the 10 CPU cores sit almost
  idle, and peak memory is 5.6 GB of 16. A 6 or 8 GB working set was no faster than 4 GB at 4K now.

Result: about 0.0195 at 1080p (25 frames a second) and 0.022-0.024 at 4K (4.4 frames a second).

### After merging the RTX 2070 SUPER copy and buffer-reuse work (same M1 Pro)

Buffer reuse carries over: 1080p 0.0192 without it (`GIGDENOISE_POOL=0`) against 0.0178 with it, 7 %
faster, identical output. 4K is unchanged at about 0.023, within its noise. The threaded read-back does
nothing here, because Metal writes the results straight into numpy. Current figures: about 0.018 at
1080p (27 frames a second) and 0.021-0.023 at 4K (about 4.4).

### Fifth session: Metal-specific search and averaging shaders (same M1 Pro)

Shader times from `gpu_climb/search_time.py` (13-frame 1080p benchmark clip, median of 3-5 profiled
runs, about 2 % noise for the search and 5-10 % for the averaging); whole-run figures from
`climb.py`, alternating the two settings being compared. Every kept change passes the quality guard
(within 0.001 dB of `base`).

What limits these shaders on the M1 Pro is the number of instructions issued, not memory. Three
measurements showed it. Four extra loads per SAD row of cached data (44 % more loads) made the
search 45 % slower. A second, unused copy of the integer SAD arithmetic made it 22 % slower. In the
averaging, dropping two of the three sample loads cut 68 ms to 47. Loads that hit the cache cost
about as much as several arithmetic operations, and so do the selects needed to line words up.

The search (full-resolution level; coarser levels in brackets):

| Round | Change | Search, 1080p | Result |
|---|---|---|---|
| start | as handed over | 194 ms (18-19) | |
| 25 | one call site for the SAD (candidates from a small state machine) | 193 | undone: code size isn't the limit |
| 26 | constant divisor in the 16x16 SAD's early-exit test | 194 | undone |
| 27 | integer SADs on the packed bytes: per-byte \|a-b\| for four bytes at once with 32-bit operations, summed in two 16-bit lanes | 136 | kept, quality within 0.002 dB |
| 28 | cheaper per-byte \|a-b\| (13 operations a word instead of 17) | 133 | kept |
| 29 | early-exit test every fourth row | 140 | undone |
| 30 | reference rows read as vec4s (two loads and 11 selects a row) | 123; current rows too: 143 | ref only, superseded by 31 |
| 31 | reference rows read in pairs of words (three loads, five selects) | 111 (13-14) | kept with 27-28 |
| 32 | current block held in 16 private vec4s | 139 | undone |
| 33 | separate loops for odd and even reference words (no select) | 199 | undone |
| 34 | one-pass neighbour sums (round 15) back on, with integer sums | 108 → 96 | kept, identical output |
| 35 | the same pass also keeping the diagonal sums; or reading its rows in pairs | 124-132; 101-107 | undone |
| 36 | constant arrays in the candidate loops replaced by arithmetic | no change | undone |
| 37 | skipping duplicate predictors without the tried-vector list | 100 vs 101 | undone (within noise) |
| 38 | workgroup shapes 16x4, 8x8, 32x2, 8x4, 16x8, 32x1 | 98-102 | 16x4 stays |

The averaging:

| Round | Change | Averaging, 1080p | Result |
|---|---|---|---|
| start | `degrain_planes.wgsl` as handed over | 125-133 ms | |
| 39 | each reference's vector and SAD read once for all three planes, into plain variables (not arrays), two weights instead of three | 76 | kept, output within 1.2e-7 |
| 40 | vectors and weights worked out once per 8x8 workgroup into workgroup memory | 67 | kept |
| 41 | planes stored a pixel at a time (Y, U, V, unused), one 16-byte read per sample | 53-58 | kept |
| 42 | blocks with the same vector share their samples (branches uniform across the workgroup) | 62-67 vs 54-59 | undone |
| 43 | two pixels per thread (8x4 threads per cell) | 54-57 vs 57-60 | undone (within noise) |

Rounds 39-41 are `degrain_px.wgsl`, which replaces `degrain_planes.wgsl` on Metal. On the quality
guard's scenes A, B and C it takes 57, 59 and 54 ms, against 183, 149 and 164 for `degrain.wgsl`.
Round 42's first version compared vectors stored as floats with `==`. Small integers stored that way
are denormals, which Metal flushes to zero, so different vectors compared equal and the output moved
by 0.04. Compare such values with `bitcast` back to integers.

Whole run, alternating builds or settings:

| Step | 1080p | 4K |
|---|---|---|
| start (two runs) | 0.0151-0.0153 | 0.019-0.022 |
| rounds 27-31 | 0.0114-0.0119 | 0.0145-0.0153 |
| round 34 (off → on) | 0.0120 → 0.0115 | 0.0154 → 0.0150 |
| rounds 39-41 (per-plane shader → `degrain_px`) | 0.0115 → 0.0091 | 0.0153 → 0.0126 |

Final `bench_laptop.py`: GPU 0.0092 at 1080p (52.6 frames a second) and 0.0117 at 4K (10.3), against
Rust CPU 0.048 and 0.079 on the same Mac: 5.2x and 6.7x.

Notes:
- All of these are Metal-only choices in `gpu/src/lib.rs`: `GIGDENOISE_SEARCH_INT=0/1` switches
  rounds 27-34, and `GIGDENOISE_DEGRAIN=px/once` switches the averaging, so both can be tried on
  Intel and Nvidia. The other platforms' shader paths give bit-identical output to before, checked
  by building the previous commit and running both with the Nvidia settings on this Mac.
- Two changes reach every platform but don't change output: brightness rows are padded to an even
  number of words (no change at 1080p or 4K), and the planner now allows 16 bytes per pixel-frame
  for the largest buffer, since the Metal planes buffer is 16 (it was 12). It still plans by the
  96-byte working set everywhere tried.
- `GIGDENOISE_WGSL_DIR=path` loads `<path>/<stage>.wgsl` in place of a built-in shader, for trying
  variants without rebuilding.
- Remaining time at 1080p (`profile.py`): search 29 %, averaging 26 %, blurs 22 %, forward
  transform 10 %, final mix 6 %. The blurs (four one-axis passes over one plane per frame) are now
  nearly as large as the averaging and haven't been tuned for Metal.


### Sixth session: Metal-specific blurs (same M1 Pro)

The texture measure blurs the light brightness plane twice (sigma 1.5, 13 taps, then sigma 3, 25
taps), each as an x pass and a y pass, with hp2 squaring the difference in between. Stage times are
from `gpu_climb/search_time.py --stage blur` (13-frame 1080p clip); whole-run figures from `climb.py`,
alternating the two settings being compared. Every kept change gives bit-identical output (checked
with `climb.py --vs`, and on fourteen small frame sizes against `blur.wgsl`, with a deliberately broken
shader as a control), so the quality guard passes unchanged.

| Round | Change | Blur + hp2, 1080p | Result |
|---|---|---|---|
| start | `blur.wgsl` + `hp2.wgsl`, as handed over | 57 + 5 ms | |
| 44 | sliding window: each thread makes N outputs along the blur's axis, loading each sample and tap once; plain indexing away from the edges | N=1: 40-44, N=2: 33-36, N=4: 30-32, N=8: 30-35 | N=4 kept |
| 45 | workgroup shapes for round 44 (8x8, 32x2, 64x1, 16x4, 32x1, 16x8) | 30-32; 4x16 39-41 | 8x8 stays |
| 46 | compile-time radius (fully unrollable loops) instead of the uniform | no change | undone |
| 47 | hp2 folded into the first blur's y pass | 34 in all, against 30 + 5 | kept |
| 48 | rows read a vec4 at a time: x pass makes one vec4 of outputs from the vec4s around it, with the taps zero-padded so each lines up with a fixed component; y pass makes four rows of one vec4 | x passes 10.6 → 6.1 and 8 → 6.5, y passes 7.5 → 14.4 and 5.7 → 9.8 (8x8) | see 49 |
| 49 | 256-thread workgroups for round 48 (16x16, 8x32, 32x8, 64x4, 256x1 all alike) | 21.5-23.6; y passes back to 5.5 | kept, 16x16 |
| 50 | 256-thread workgroups for round 44's scalar shader; and for `forward` and `final` | 31-32; no change | not used |

In a first check of three runs each, round 44 took the whole run from 0.0092 to 0.0082 s/MP at
1080p with N=1 and to 0.0078 with N=4. Rounds 44-47
(`blur_win.wgsl`): 0.0090-0.0100 → 0.0080-0.0082 at 1080p and 0.0123-0.016 → 0.0110 at 4K. Round
48-49 (`blur4.wgsl`): 0.0079-0.0080 → 0.0076 at 1080p and 0.0110 → 0.0107 at 4K, over two
alternating pairs of 9 runs.

Notes:
- `blur4.wgsl` needs a width that is a multiple of 4 (1080p, 4K and the 4K column tiles all are);
  other widths use `blur_win.wgsl`. Both are Metal-only choices in `gpu/src/lib.rs`:
  `GIGDENOISE_BLUR=win/plain` picks between them and `blur.wgsl` + `hp2.wgsl`, and
  `GIGDENOISE_BLUR4=0` turns off the vec4 shader. Other platforms keep `blur.wgsl` and `hp2.wgsl`
  unchanged, so their output and speed are as before. Both new shaders are untried on Intel and
  Nvidia.
- The RTX 2070 SUPER session's `blur.wgsl` (each 16x16 workgroup loads its strip into workgroup
  memory, (light - blurred)^2 formed while loading the second blur), merged afterwards, takes 54 ms
  here against 24 for `blur4.wgsl` in the same profile, with the same output, so Metal keeps
  `blur4.wgsl`.
- Round 48's y pass was twice as slow as round 44's with 64- or 128-thread workgroups and as fast
  with any 256-thread shape. The x pass and the other stages didn't care. A likely reason is that the
  Metal compiler gives each thread more registers when the workgroup is smaller, so fewer threads
  run at once to hide memory latency, but this wasn't confirmed.
- After round 49 each blur pass takes 5.5-6.5 ms in the profile whatever its radius, the same as
  hp2's 5 ms, so the passes are no longer limited by their arithmetic. The profile also overstates
  them now. Turning all four passes into empty shaders (output wrong, timing only) made the whole
  run only 0.0003-0.0004 s/MP faster, about 4 % at 1080p, so the blurs cost about 8 ms of a real
  1080p run, not the 22 ms the profile shows. That is the most any further blur work could save.
  Fusing passes through workgroup memory (for example the first blur's y pass with the second
  blur's x pass, which keeps the output identical) would save part of one pass, under 1 %, so it
  wasn't tried.

Final `bench_laptop.py`: GPU 0.0077 at 1080p (63 frames a second), against Rust CPU 0.046 (6x).
The 4K figure in the same run, 0.0126, came with the Rust CPU version also 25 % slower than in the
fifth session's run, so the Mac was hot; `climb.py` gives 0.0107 at 4K (about 11.3 frames a second).
Remaining time at 1080p (`profile.py`, which overstates the short passes): search 39 %, averaging
26 %, blurs 14 %, forward transform 12 %, final mix 6 %.

### After merging the clip tool and batch-sized buffers (same M1 Pro, 2026-12-01)

Merged up to `1d867a3` (correctness audit, batch-sized buffers, Nvidia defaults borrowed from Metal,
clip tool). Plugged in, Low Power Mode off; previous build (`c8383e9`) and new build timed
alternately with `climb.py`, three pairs.

| build | 1080p | 4K |
|---|---|---|
| `c8383e9` | 0.0074 | 0.0102-0.0144 |
| `1d867a3` as merged | 0.0098-0.0099 | 0.0072-0.0074 |
| `1d867a3` + two frames a batch up to 4 MP on Metal | 0.0071-0.0073 | 0.0071-0.0072 |

- **4K:** the batch-sized buffers let a 13-frame 4K clip fit one tile in the 4 GB budget (it took
  three column tiles before), so 4K went from about 10 to about 17 frames a second. Output differs
  from before by up to 0.024 at 4K (tile seams gone); the quality guard passes.
- **1080p got 33 % slower with one frame a batch.** Each batch now reuses the same per-batch buffers,
  and on Metal the batches then stop overlapping: 1080p went from 196 to 260 ms per 13 frames
  (`GIGDENOISE_DBG=1`, all of it GPU time). `GIGDENOISE_BATCH_FRAMES` 2, 3, 4, 7 and 13 all gave
  195-197 ms. By frame size, one frame a batch against two: 720p 120 / 91 ms, 1440p 463 / 342,
  3200x1800 535 / 531, 4K 765 / 768. So Metal now batches two frames when the piece is at most 4
  million pixels (`batch2_px` in `gpu/src/lib.rs`), and `_gpu_plan` budgets the second frame's
  buffers by the same rule. Other platforms are unchanged. 1080p output is bit-identical to `c8383e9`.
- **Audit's search fix on Metal:** Metal's search (one-pass neighbour sums with no tried-vector list)
  matches the plain search exactly at `search_range` 4, 5 and 8 on scenes B and C, before and after
  the fix, so the bug didn't show up in these scenes and the fix changes nothing here.
- `tests/test_denoise_clip.py` passes (chunked output identical to a whole-clip run; 1080p test clip
  at 23 fps through the tool including x265 decode). Homebrew's ffmpeg had to be upgraded first (8.0
  to 9.1): an x265 update had removed the library it was linked against. ffmpeg here has
  `prores_videotoolbox`.
- **Clip tool on real 4K footage** (`denoise_clip.py ... --seconds 20 --timing`, ProRes 422 LT through
  `prores_videotoolbox`): 4.7 fps on `A_0005C022` (a Canon 4K 10-bit 4:2:2 clip in Documents) and
  5.0-5.6 fps on the Foule Live Session's `V_0010C003` (60 s in), against the PC's guess of 8-10.
  GPU-bound (decode wait about 1.5 s of 90). Each 4K call is 36 frames in for 24 out, and with the 4
  GB budget that needs three column tiles, so each output frame costs about 1.5 x 1.15 times the
  `climb.py` work. A 10-second synthetic 4K clip gave 6.0-6.2 fps.
- **Pool for tiles of different widths:** the three column tiles have different widths (edge tiles
  one margin, the middle one two), so the pool was off and every tile allocated and zero-filled
  about 2.7 GB of fresh buffers. `Gpu::empty` now takes the smallest free buffer that is big enough
  and at most a quarter bigger, keyed by the call's largest piece (a version without the quarter cap
  held 4.8 GB and was slower). Tiles went from 1.2-1.7 s to 0.9-1.0 s in a short `GIGDENOISE_DBG`
  run, but a 20-second run only from 5.0 to 5.2-5.6 fps. Output bit-identical to `GIGDENOISE_POOL=0`
  (raw output compared byte for byte).
- **Memory is the likely limit for the tool on a 16 GB Mac.** The tool's own buffers are four of 36
  4K frames of 16-bit 4:2:2 (about 4.8 GB), on top of the GPU's 3-4 GB, and macOS had 11 GB in swap
  during these runs (with Chrome and other apps open). An 8 GB GPU budget was faster on the synthetic
  clip (7.1 against 6.2 fps, two symmetric tiles) but slower on the real one (4.7 against 5.6).
  Worth trying next: output buffers of k frames instead of k + 2*TR (saves about 0.8 GB at 4K),
  importing the YUV input zero-copy like the RGB path, and a smaller k at 4K so one tile fits.

### Clip tool memory on the M1 Pro (2026-12-01)

Twenty seconds of the Foule Live Session's `V_0010C003` (60 s in), ProRes 422 LT. Swap figures are
from `vm_stat` across the run; Chrome held about 8 GB throughout and swap was nearly full, so
these runs were all under memory pressure and vary between runs.

- At the start: 4.8 fps, peak 8.9 GB, 10.5 GB swapped out and 5.9 GB back in during the run.
- **Output buffers hold only the kept frames** (`denoise_tiles_yuv(..., out_first=)`,
  `gpu_blend_yuv` with a short `out`): k + TR frames instead of k + 2*TR, 0.4 GB less at 4K. Output
  byte-identical on 5 s of the real clip; `tests/test_denoise_clip.py` passes. Next run: 6.1 fps,
  2.9 GB swapped out.
- **Hardware decoding on macOS** (`-hwaccel videotoolbox`): bit-identical frames (framemd5 over 24
  frames), 7.6 s of CPU for 10 s of 4K against 42 s in software. Speed is hard to separate from
  swapping (3.6-6.7 fps across runs with it on).
- **Chunk size and GPU budget**, one real 36-frame chunk in isolation (no decode, encode or swap):
  111-131 ms per output frame for k = 12-48 and 4 or 6 GB, so the split hardly matters to the GPU;
  real and synthetic frames cost the same. The benchmark's 59 ms per 4K frame is lower because its
  edge frames have less context; the tool reprocesses 2*TR frames of context per chunk.
- In the tool, with hardware decoding: k 12, 4 GB: 6.7 fps, peak 5.6 GB, 0.3 GB swapped out; k 24,
  4 GB: 6.2 fps, peak 8.9 GB, 3.0 GB out; k 16, 3 GB: 6.6 fps, 5.7 GB; k 12, 3 GB: 6.5 fps, 5.8 GB.
  One round only (a repeat was stopped when the drive had to be unplugged), so the 4K default stays
  k = 24; `GIGDENOISE_CLIP_K` sets it for measuring. A smaller k at 4K on 16 GB Macs looks worth
  confirming.
- **Follow-up, same day:** two more rounds on `A_0005C022` (3 s in) and one on `V_0010C003`:

  | k at 4K | fps | peak | swapped out |
  |---|---|---|---|
  | 24 | 6.1, 6.9, 6.3 | 8.9 GB | 2.7-7.0 GB |
  | 16 | 6.2, 6.6 | 6.7 GB | 0.2-0.6 GB |
  | 12 | 6.8, 6.7, 6.4 | 5.6 GB | 0-0.3 GB |

  So on macOS the tool now reads 12 new frames per call at 4K (24 elsewhere). The output is not
  byte-identical to k = 24, because a 24-frame call fits in two column tiles where a 36-frame one
  needed three, and spatial tiling changes the output slightly: on 5 s of `V_0010C003`, 2.9 % of
  samples differ, 0.03 % by more than 2 codes (out of 1023), at most 59. Chunking itself still
  changes nothing (`tests/test_denoise_clip.py`).

### Search only the kept frames (2026-12-01, M1 Pro)

`run()` searched every frame of a call against its neighbours, but only the kept (output) frames
are averaged, so the context frames' own vectors were never used. Pairs are now built for the
kept frames only (they still use the context frames as references). The clip tool's 4K calls (24
frames in, 12 kept) search 144 pairs instead of 204. Callers that keep every frame (`climb.py`,
`bench_laptop.py`) are unchanged.

- Output: byte-identical on 5 s of `V_0010C003` through the tool; `climb.py` output identical at
  1080p and 4K; `tests/test_denoise_clip.py` passes.
- One real 36- or 24-frame 4K call in isolation: 97-98 ms per output frame, against 114-127.
- The tool on 20 s of `V_0010C003`: 7.5 and 9.3 fps at k = 12 (peak 5.5 GB; the slower run had 1-2
  GB of swapping), against 6.4-6.8 before; k = 24 stayed at 6.2 fps with 6 GB swapped out, so k = 12
  stays the Mac default.
- What a 12-kept 4K call spends now (`GIGDENOISE_PROFILE`): full-resolution search 37 %, averaging
  20 %, upload 11 %, forward transform 9 %, final 7 %, blurs 4 %, read-back 4 %, the rest under 5 %.
  Only the context frames' share of upload, forward, pyramid and packing is still repeated between
  calls, about a tenth of the call, so carrying it over isn't worth the complexity yet.
- Aside: `climb.py` at 1080p sometimes runs in a slow mode for a whole process (about 262 against
  196 ms per 13 frames; forward transform 2.4x and final mix 1.3x slower) and later doesn't. It
  happens only with zero-copy (a steady 237 ms with `GIGDENOISE_IMPORT=0`), and went away by itself
  after the heavy tool runs stopped, so it looks like the state of the input and output pages
  rather than any change here. Alternate builds when comparing 1080p.

### Clip tool on the RTX 2070 SUPER after the M1 Pro's "kept frames only" search (2026-12-02)

Twenty seconds of 4K from the Gerry Farrow gig (`V_0008C004`, 90 s in, or the same stretch copied
locally), ProRes output, `--timing`; runs alternated with the build or option they're compared to.

| change | 4K fps | main thread: GPU calls / wait for decode | output |
|---|---|---|---|
| merged `33655cb` (search only the kept frames' pairs) | 12.3-12.7 | 27.0-27.8 s / 7.6-8.4 s | identical |
| decoder pipe made with a 1 MB buffer, frames read unbuffered straight into the chunk buffers | 13.6-13.9 | 29.4-31.2 / 1.1-1.8 | identical |
| ProRes 422 from `prores_aw` (`--codec prores-fast`, now the default without a hardware encoder) | 16.0-16.3 | 27.0-27.8 / 0.8-0.9 | see below |
| ffmpeg processes at below-normal priority | 16.7-16.9 (16.2-16.3 without) | 26.2-26.4 / 0.9 | identical |

- **Pipe:** Python's Windows pipes have the system's default buffer; 4K yuv422p10le through one came
  in at 23 fps with `read()` and copies, 41 unbuffered with `readinto`, 61 with a 1 MB pipe (ffmpeg's
  decode alone: 72 to `-f null`). The encoder's side reached 89-96 fps either way, so it was left.
- **Encoder:** on 5 s of raw denoised output, `prores_ks` LT 2.21 GB/min, luma 58.8 dB, 21 fps to
  encode; `prores_aw` profile 2 ("standard") 1.86 GB/min, 59.5 dB luma, chroma 0.2 dB lower, 87 fps.
  `prores_aw` sets quality, not rate, so its profiles don't line up with `prores_ks`'s. With
  `prores_ks` the CPU was full (decode plus encode about 30 s of all cores per 20 s of footage) and
  the GPU calls were 12 % slower; now decode and encode take about 40 % of the CPU and the GPU denoise
  is about 90 % of the wall time.
- **Not kept:** `GIGDENOISE_BATCH_FRAMES=2` (16.4 against 16.3, same output); chunk sizes 16 and 36
  new frames (15.2 and 14.6 against 16.3; output differs by tiling); `GIGDENOISE_UNCHECKED` (now
  also a list of shader names): all shaders 17.0-17.4 against 16.2-16.6, but `final_yuv` unchecked
  changes 31 of 398 million chroma samples by 1 code (compiled arithmetic, not an out-of-range
  access: every RGB-path shader and `forward_yuv` give identical output unchecked); the search alone
  16.9 against 16.5, identical. A few per cent, so left as a measuring switch.
- **Where a 4K tile's time goes now** (`GIGDENOISE_DBG`, 24 kept frames of 1920 columns): upload
  64 ms (137-268 ms for the first tile of each call, when the encoder starts on the previous call's
  frames), search to end 500 ms, copy back 44-117 ms. The GPU mostly waits during the upload, so
  overlapping it (the next tile's frames written while this one computes, or the reader feeding the
  GPU directly) is the next step, worth an estimated 5-15 %.

### Colour shift in the clip tool's ProRes and DNxHR files (found and fixed 2026-12-02)

The user saw skin go slightly towards magenta in Resolve against the camera file. The GPU output
was right (mean Y, Cb, Cr within 0.3 codes of the camera's in every brightness band), but the
encoder's ffmpeg was told the frames were legal range without their matrix, and its output was
tagged BT.709, so ffmpeg converted them from BT.601 to BT.709 before encoding: Y down 2.5-3.9
codes and Cb up 1-2.2 in mid-tones, more in warm areas. Every file made with the tool's denoising
since it was written (2026-12-01) has it; `--no-denoise` files don't. The input now says BT.709 too,
and `tests/test_denoise_clip.py` checks each editing codec's decoded mean against the raw output
(within 0.1 code now; the old tool fails it). The earlier ProRes PSNR figures (56.5 dB for LT)
include this shift, so the true figures are higher (58.8 dB for LT on 5 s of this gig).

### Where the rest of a 4K call goes, and why overlapping uploads isn't worth it here (2026-12-02, RTX 2070 SUPER)

One real 36-frame 4K chunk (24 kept, two column tiles) denoised repeatedly with nothing else
running: 1.134 s a call (47 ms per output frame, 21 fps), every tile uploading in 62 ms and copying
back in 44 ms (only an output buffer's first use is slower, 115-121 ms, from first-touch page faults).
`GIGDENOISE_PROFILE` puts the GPU stages at 1.03 s a call: full-resolution search 42 %, averaging
31 %, final and forward 5 % each, blurs 4 %. So the GPU is idle only about 0.1 s a call, and that
is about what the frames' trips over PCIe cost (about 1.3 GB up and 0.8 GB back a call), which run
on the same queue as the compute in wgpu. Writing the next tile's frames while this one computes
would hide the CPU's copying but not those transfers: about 3 % at best, so it wasn't built.

In the tool the same calls take about 1.26 s (25.2 s of GPU calls for 480 frames): the decoder
refills the next chunk in a burst as each call starts (24 frames in 0.4 s) and the call's first tile
then uploads in 100-270 ms. Tried and not kept:
- persistent staging buffers for uploads and read-backs, instead of wgpu's per-call staging and a
  new read-back buffer per batch: first-tile times unchanged (the memory wasn't the cause);
- pacing the reader and writer over each call at 0.6-0.75 of the last call's time per frame: tiles
  evened out (1145-1220 ms a pair against 1255-1310) but the whole run didn't get faster (17.1-17.5
  fps against 17.5-17.7 without), the contention just moved;
- 12 or 8 new frames a call (8 fits one tile): 16.4-16.8 and 15.9 fps against 17.7-17.8 for 24.

Now 17.5-17.8 fps at 4K in the tool on this PC (ProRes from `prores_aw`). What's left is mostly GPU
compute (search and averaging), the 10 % of it the two tiles' overlap does twice, and contention
with ffmpeg on the CPU. Ideas not yet tried: frames packed three 10-bit samples a word (v210-style)
over PCIe and the pipes, a third less traffic (an estimated 3-5 %); a resident ring of raw frames
on the GPU so context frames aren't re-sent (about a third of the upload).

### Hill climb on the motion search (2026-12-02, RTX 2070 SUPER)

Measure: the search's GPU time (`GIGDENOISE_PROFILE`) per call on one real 36-frame 4K chunk of the
Gerry Farrow gig (24 kept, two column tiles, as the clip tool runs it), median of 3-5 calls, about
1 % noise; variants loaded with `GIGDENOISE_WGSL_DIR`, compared alternately; every round's output
compared byte for byte with the start. Start: full resolution 434.6 ms, coarser levels 111.0
(1008-wide 84.5, 504-wide 21.4), 546 in all.

Where full resolution's time went (variants with a part removed): diamond steps about 255 ms
(about three one-pass neighbour reads a block: on real noisy footage the descent usually walks
several pixels), predictors about 130, diagonal polish about 82. The 1008-wide level cost three
times its share of pixels, because 8x8 blocks scored every candidate separately.

| Round | Change | Full res. / coarser (ms) | Result |
|---|---|---|---|
| 1 | one-pass diamond neighbour sums for 8x8 blocks too (`nbr4_8`, integer SADs) | 433 / 87.1 | kept, identical |
| 2 | the polish's 4 diagonals in one pass (`diag4`), not four `sad()` calls | 411-414 / 87.9 | kept, identical |
| 3 | the same for 8x8 blocks (`diag4_8`) | 410-412 / 79.4 | kept, identical |
| 4 | reference rows of the passes read in word pairs (`lum2`) | 413-414 / 81.7 | undone |
| 5 | byte-difference sums with `dot4U8Packed` (dp4a), not 16-bit lanes | 378.4 / 77.8 | kept, identical; Nvidia only |
| 6 | integer early-exit threshold in `sad()` instead of a float compare per row | 379-382 / 78.6 | undone |
| 7 | workgroups 16x8 (16x4 378-381; 16x16 374, 32x4 373, 32x8 376, 8x8 377, 8x16 379, 32x2 393, 8x4 416) | 369-372 / 76.5 | kept, identical; Nvidia only |
| 8 | the passes load each reference row one row ahead | 374 / 76.6 | undone |

Built in: 367.4 / 76.4 ms, 444 in all (−18.7 %, against a 20 % target, stopped after the 8-round
budget with the last two rounds flat). Output identical on the real chunk and on `climb.py` at
1080p and 4K; with the old and new shader under the Intel settings (`GIGDENOISE_SEARCH_INT=0
GIGDENOISE_SEARCH_TILE=0`, 8x8) and the integer settings without dp4a (`GIGDENOISE_SEARCH_DOT4=0`,
16x4) the output is identical too, so other GPUs' results don't change (their speed is unmeasured:
rounds 1-3 reach Metal, and round 2 every platform). `climb.py`: 1080p 0.0056 s/MP (89 fps), 4K
0.0062 (19.4 fps). Clip tool on 20 s of 4K: 17.5-17.8 → 19.1-19.3 fps, same output.

`tests/test_denoise_clip.py` failed once (the tool exited with an error on its ProRes LT run, error
not captured) and then passed 4 times, with 9 more good runs of the tool on its clip; with this
morning's DNxHR hang (before these changes) it points at an intermittent encoder-side failure. The
test now prints the tool's output when that happens.

### After merging the PC's 2026-12-02 work (M1 Pro)

Merged up to `725bc9d` (encoder colour fix, pipe reads, `prores_aw` default without a hardware
ProRes encoder, Nvidia search hill climb). Output identical to before the merge on `climb.py`
(1080p and 4K); quality guard passes.

- The search hill climb's passes also run on Metal (they're tied to NBR8 and SAD_INT). Switched off
  one at a time with `GIGDENOISE_SUB` (`search_time.py --scene C`, 1080p, two rounds): the 16x16
  polish's one-pass diagonals made the full-resolution search slower here (84.5-84.7 ms without,
  88.1-88.2 with); the 8x8 diamond and diagonal passes help the coarser levels (11.1-11.4 ms with,
  12.9-13.4 and 11.7-11.9 without). So Metal now sets `DIAG16 = false` in `search.wgsl` and keeps the
  8x8 passes: 83.3 ms + 11.1-11.8, identical output.
- The colour fix: 2 s of `V_0010C009` from last night's `Denoise clips.command` run (before the fix)
  against the fixed tool: Y -0.99 codes on average (largest 19), Cb +0.63 (13), Cr -0.04 (8). Files
  made before the fix keep that shift and should be redone.
- `denoise_clip.py` now writes each result as `<name>_dn.part.mov` and renames it when the clip has
  finished (removing it on Ctrl-C or an error), so a stopped run never leaves a file that a later run
  skips as done. Tested with SIGINT (temporary file removed) and SIGHUP, as when the Terminal window
  is closed (temporary file left, replaced by the next run).

### Hill climb on the averaging (2026-12-02, RTX 2070 SUPER)

Same real 4K chunk and method as the search climb, timing `degrain` (`GIGDENOISE_PROFILE`); start
315.4-315.8 ms per call (two tiles, 24 frames).

What the time was (variants with wrong output): with no reference reads at all it still took 223
ms, so the sample-sharing machinery (round 18) cost more than memory. Without the sharing it took
281-288 ms, and then 74 ms without reference reads: the gathers were 210 of it.

| Round | Change | Averaging (ms) | Result |
|---|---|---|---|
| 1 | no sample sharing between the 4 blocks (it used a private array indexed at run time) | 282-288 | kept, identical |
| 2 | blocks outer, references inner, sums in registers | 555-563 | undone (a reference's 4 blocks read close together, which keeps the reads cached); 1-code differences |
| 3 | one address per block and reference, planes by stride | 291-296 | undone |
| 4 | sharing back, written out per block with named samples (no arrays); branches uniform per workgroup | 268.8 | kept, identical |
| 5 | one chroma weight total per block instead of two equal ones (8 fewer registers) | 226-231 | kept, identical |
| 6 | light result finished once its references are in, through a helper taking the sums | 313-320 | undone; 1-code differences |
| 7 | reference count fixed at 12 (unrollable loop), as an experiment | 227-230 | undone (no gain) |

Built in: 230 ms (−27 %). Output identical on the real chunk, on `climb.py` at 1080p and 4K, and
under the Intel settings (Metal uses `degrain_px.wgsl`, unchanged). Synthetic and guard scenes,
before → after: 4K benchmark 124 → 90 ms, scene A 30.3 → 21.4, B 25.0 → 18.3, C 27.6 → 18.4.
`climb.py`: 1080p 0.0052 s/MP (93 fps), 4K 0.0058 (20.8 fps). Clip tool on 20 s of 4K: 19.1-19.3
→ 20.3-20.4 fps, same output; `tests/test_denoise_clip.py` passes.

Lesson: on this card the averaging was limited by how many threads fit (registers), not by memory
once the arrays were gone; round 5 freed 8 registers a thread and gained 15 %.

### Frames packed as v210 (2026-12-02, RTX 2070 SUPER)

The clip tool now asks ffmpeg for v210 (6 pixels of 10-bit 4:2:2 in four 32-bit words, rows padded
to 48 pixels) instead of yuv422p10le planes: 22.1 MB a 4K frame instead of 33.2. `forward_yuv.wgsl`
unpacks it (P.pad2 bit 8; in_off is the piece's first pixel within its groups, in_sy the row
words), `run()` uploads only the groups covering each piece, and `denoise_tiles_v210` /
`gpu_blend_v210` take the frames; `denoise_tiles_yuv` and `denoise_tiles_v210` share one body
(`tiles_yuv`). Pixel positions and chroma pairs stay piece-relative, so the output is the planes'.

- ffmpeg into Python through the 1 MB pipe, 240 4K frames: v210 66.3-67.2 fps, planes 58.4.
- One real 36-frame 4K call (24 kept): 912 ms against 956 with planes; output identical.
- Clip tool, 20 s of 4K, alternating: 21.9-22.2 fps against 20.4 (`GIGDENOISE_V210=0`); the
  GPU calls take 20.1-20.3 s against 21.6-21.7. Output identical (same checksum).
- ffmpeg's v210 encoder keeps samples within 4..1019 (codes 0-3 and 1020-1023 are reserved in
  SDI). The R50 V's C-Log3 never goes there (a real 4K chunk: Y 103-958, chroma 415-650; v210 and
  planes identical sample for sample), but the test clip's saturated synthetic colours do (about
  650,000 chroma samples per 8 frames, changed by up to 4 codes). `tests/test_denoise_clip.py`
  now checks the v210 run against a whole-clip run on planes clipped to 4..1019, and the planar
  run (`GIGDENOISE_V210=0`) against the unclipped planes; both identical.
- Only the input is packed. The output (planes, 4 bytes a pixel back over the bus and into the
  encoder's pipe) could be packed the same way, but a piece's kept columns start on multiples of 4,
  not 6, so pieces would share v210 groups at their joins.

### Output packed as v210 too: tried, not kept (2026-12-02, RTX 2070 SUPER)

`final_yuv.wgsl` wrote v210 (one thread a group of 6 pixels, 7 colour conversions against 6 per 4
pixels), each piece only the groups covering its kept columns, with the host merging a group two
pieces share (only that piece's samples, by masks); the tool fed the encoder `-f v210`. Output
identical to the planar output, also with 1080p forced into tiles joined inside v210 groups (320,
640, 960...), and `tests/test_denoise_clip.py` passed. One real 4K call: 935 ms against 953. In the
tool on 20 s of 4K, alternating with input-only v210: 21.2-21.4 fps against 21.4-21.5, GPU calls
20.8-20.9 s either way (the encoder's v210 decoding costs CPU and the smaller read-back was within
noise; a Node.js install was running in the background, so all five runs were a little slower than
earlier). Reverted: no gain, and a second output mode to maintain.

### Council on what's next (2026-12-02): four judges, three model families

One brief to Opus, Fable (both Claude), GPT-6.1 Sol (Codex) and Gemini 4 Hydrogen (Antigravity
CLI), all at high effort, each verified as the model that answered. GPT couldn't read the repository
(its read-only sandbox rejected commands on Windows), so its ideas were made without the speed log
and two repeat things already done.

Agreed by all four:
- Keep the pre-render clip tool as the workflow; don't build a Resolve plugin now. A plugin can't
  help on Windows (free Resolve there can't decode the camera files, so a transcode is needed
  anyway), and the engine being wgpu means real interop work (Metal on the Mac is plausible through
  wgpu-hal; CUDA on Windows means a bridge or a port). OpenFX is the only route that fits (DCTL has no
  temporal access; a Fuse would be a port into Fusion). If it's ever wanted: first a small diagnostic
  OpenFX plugin on free 21.2 (Mac first) that checks ±6-frame temporal access, the buffer type
  offered, colour and memory. Unconfirmed: whether free 21.2 gives third-party plugins ±6 frames (a
  Resolve 14-era manual called multi-frame access Studio-only), and GPU buffers on Windows.
- The biggest win in time and storage is denoising only what the edit uses: edit originals (Mac) or
  proxies (Windows), export an EDL or FCPXML, denoise the used ranges plus handles.
- Keep the 12 context frames resident on the GPU between calls (a ring), so only the 24 new frames
  are uploaded and transformed: identical output, an estimated 4-6 %.

Agreed by three or two (Claude and Gemini unless noted):
- One tile at 4K: drop the f32 brightness pyramid once packed (one-frame scratch), so 36 frames fit
  the budget; check max_binding for the 3.6 GB planes; output changes only at the old seam. About
  5-8 % (Opus, Fable; Gemini via f16 planes).
- Finish the light average early by splitting the reference loop inline (not through a helper, which
  was round 6's mistake): bit-identical, up to 15 % of the averaging (Opus, Gemini).
- Algorithm changes worth a guarded try: far references predicted from near ones or from the
  reverse pair, possibly without the coarse levels for them (Opus, Fable, Gemini; 10-20 %); chroma
  averaged at half width (Opus, Fable); stopping the search at the noise floor for static blocks
  (Fable). Fewer references (tr 6 → 4) was rejected by all who weighed it: about 1.6 dB less noise
  removal in theory.
- Cheap measurements: the DirectX 12 backend (Opus, Fable); integer sums inside nbr8/diag4 and no
  tried-vector list on Nvidia (Gemini, bit-identical); final_yuv's redundant colour conversions
  (Opus, Fable); decoding on the i5-13500's iGPU (Opus, Fable; the iGPU looks disabled).
- Before any algorithm change, a real-footage guard (static gain and moving-area PSNR on the Ann Lui
  items and 4K windows), plus strobes, hands, hair and coloured LEDs (Fable, GPT, Gemini).
- Other workflow points: one noise model for every ISO (Fable, Gemini); stamp outputs with the tool's
  version (files from before the colour fix can't be told apart); retries and frame-count checks for
  unattended batches.
- M1 Pro: real time isn't reachable by tuning (needs 2.6-3.2x). Most useful there: zero-copy import of
  the v210 input, the ring, half-precision planes (changes output), the algorithm changes above.

### One piece at 4K, averaging in strips, frames kept on the GPU between calls (2026-12-02, RTX 2070 SUPER)

Clip tool on the same 20 s of 4K, alternating; the GPU times from `GIGDENOISE_PROFILE` on one real
36-frame chunk.

1. **Planes in three buffers, no brightness copy.** `forward.wgsl` / `forward_yuv.wgsl` wrote the
   three opponent planes into one [T][3][H][W] buffer and plane 0 again into a [T][H][W] brightness
   buffer for the pyramid. Now each plane has its own [T][H][W] buffer and plane 0 is the brightness
   (`degrain.wgsl` binds the three). 1.2 GB less at 4K, and a 36-frame 4K plane (1.2 GB) fits the
   2 GB binding limit that the three together (3.6 GB) didn't. Output identical. Metal's
   pixel-at-a-time planes keep their own layout (checked here with `GIGDENOISE_DEGRAIN=px`).
2. **Planner on measured bytes.** A 36-frame piece held 16.2 bytes per pixel-frame plus about 44 per
   pixel for the one-frame buffers; `_gpu_plan` now plans 18 and 48 (26 on Metal), with the binding
   limit checked per plane. A 36-frame 4K chunk now takes one piece (5151 MB) instead of two column
   tiles. Output changes from the two-tile version (18 % of samples, up to 52 codes): the right
   tile's coarse pyramid grid was offset from the whole frame's, so its predictors differed
   throughout; one piece is what an untiled run gives.
3. **But one piece was slower** (tool 21.0-21.2 fps against 21.9-22.0 with two tiles; averaging
   +17 %, forward +19 %). Not memory: 28-frame chunks showed the same. Full 3840-px rows put more of
   the 12 references' rows in play at once than the 4 MB L2 holds. **`degrain.wgsl` now takes its 8x8
   cells in vertical strips** (`STRIP`, 32 cells = 256 px on Nvidia, `GIGDENOISE_STRIP`): one-piece
   averaging 271 → 182 ms (strip 8: 228, 12: 205, 16: 192, 24: 186, 64: 194), identical output. The
   same for the search (`SSTRIP`) didn't help (361-373 ms at any width) and was taken out.
4. **The frame ring.** In a stream (`gpu_blend_v210(..., carry=n)`, the tool passes its 2*TR carried
   frames), the planes, the f32 pyramid and the packed levels live in a 36-frame ring kept between
   calls (`FrameStore` in lib.rs; `slot()` in common.wgsl maps a call's frame to its slot); carried
   frames aren't uploaded, transformed, shrunk or packed again. Each slot keeps a hash of its frame's
   input (every 8th row), so a carried frame that isn't the one in the ring is caught and the call
   computes everything. Only when a call is one piece of whole frames; `release_pool()` frees it, and
   `available_memory()` counts it as free like the pool. A first version mapped the slot on every
   read and cost several per cent in the search and averaging; the shaders now map each frame once.
   Tool: 22.9-23.1 fps streaming, 22.3-22.5 not streaming, 22.5 two tiles. Output identical to not
   streaming; `tests/test_denoise_clip.py` passes (its 1080p chunks carry 12 frames in a 48-frame
   ring).
5. **The reader copies the carried frames** into the next chunk's buffer (it was 0.6 s per 20 s on
   the main thread): 23.6-23.7 fps.

Now: 4K about 23.6 fps in the tool (real time is 23.976). Separately, the tool's encoder error
(intermittent: "ffmpeg encode failed after 2 frames", encoder exit code 0) happened twice in this
round and not in 24 runs straight after; the tool now reports the exception that writing to the
encoder raised, to find it next time.

### No tried-vector list in the search on Nvidia either (2026-12-02, council: Gemini)

The search kept a 16-entry list of vectors already scored, a private array indexed at run time
(local memory on Nvidia). Since the one-pass neighbour and diagonal sums score every candidate
anyway, it saved little; without it (`NSEEN` 0, as on Metal) a real 4K chunk's full-resolution
search took 363 -> 277 ms and the coarser levels 73 -> 30, identical output (re-scoring a vector
can't beat the best, so nothing changes). Clip tool, 20 s of 4K: 27.0-27.1 fps, against 23.5 with
`GIGDENOISE_SEEN=1`. `climb.py`: 1080p 0.0047 s/MP (103 fps), 4K 0.0055 (21.9 fps). Gemini's other
half, whole-number sums inside nbr8/diag4, made no difference (363.3 against 363.0 ms).

### Two more council items tried, not kept (2026-12-02, RTX 2070 SUPER)

- **Light result finished inline** (Opus, Gemini): the reference loop blends the light result from
  the strong sums once its 4 references are in, and drops the light sums (20 registers a thread).
  Written inline this time (round 6 went through a helper). Averaging 199.8-199.9 ms against
  182.3-182.9, and 1-code differences in 0.0004 % of samples (the compiler orders the arithmetic
  differently), so the compiler doesn't turn the freed registers into speed here.
- **DirectX 12 backend** (Opus, Fable): `WGPU_BACKEND=dx12` now picks it (lib.rs builds the instance
  from that variable; Vulkan by default here). One 24-frame 4K call: 0.89 s against 0.755 on Vulkan
  (same 5991 MB budget given by hand, since the free-memory query is Vulkan-only), and its compiler's
  output differs (15 codes in 0.013 % of samples). Vulkan stays.
- Search workgroup shapes re-checked after dropping the tried-vector list: 16x8 still best
  (275-278 ms; 16x4 280, 16x16 281, 8x8 284, 32x4 286, 32x8 290).
- For reference: a 24-frame 4K call is now 0.755 s of GPU time alone (32 fps); the tool reaches
  27 fps, the rest being contention with ffmpeg's decoding and encoding on the CPU.

### The encoder dropping out, found; and two small checks (2026-12-02, RTX 2070 SUPER)

- **Encoder dropping out.** Now and then the tool stopped with "ffmpeg encode failed after N frames"
  (2, 14...), the encoder having exited with code 0 partway through a clip; with the exception now
  recorded, writing to it had raised OSError 22 (Windows' answer when a pipe's reader has gone).
  ffmpeg polls standard input for key presses unless told `-nostdin`, and quits cleanly on 'q'. Both
  of the tool's ffmpeg processes now run with `-nostdin` (and the decoder with an empty stdin). Before:
  about 1 run in 15 failed through the day; after: 12 runs of 20 s of 4K in a row, all good
  (26.7-27.3 fps, identical output).
- **ffmpeg thread caps** (Fable): `GIGDENOISE_DEC_THREADS` / `GIGDENOISE_ENC_THREADS` (measuring).
  6 and 6: 26.3 fps; 10 and 8: 26.8; encoder 4: 26.8; uncapped 26.9-27.0. Left uncapped.
- **Ring sized to the call** rather than at least 36 frames: on the Mac the calls are 24 frames, and a
  36-frame ring would have held half as much again as the planner budgets. A clip's first call is
  shorter (nothing carried), so the second rebuilds the ring once.

### After merging the PC's v210, frame ring and planner work (2026-12-02, M1 Pro)

Merged at eaa91f7 and rebuilt. `tests/test_denoise_clip.py` passes (v210 and planar runs identical to
a whole-clip run), and `climb.py --vs` against the pre-merge build is identical at 1080p and 4K. The
synthetic benchmark's speed is unchanged (old and new builds alternated: 1080p 0.196-0.20 s a run,
4K 0.752-0.756 s either way), as expected: the strips, separate planes and dropped tried-vector list
are Nvidia or Vulkan changes, and Metal already had the rest.

Clip tool, 20 s of real 4K R50 V C-Log3 from `--start 60`, all with Chrome open:

| Build | fps | peak memory |
|---|---|---|
| before the merge (b3f0575) | 7.3, 8.5, 8.7 | 5.4 GB |
| merged, planar input (`GIGDENOISE_V210=0`) | 8.1 | 5.4 GB |
| merged, default (v210 input) | 9.9, 9.9, 10.2, 10.3 | 4.7 GB |

So the v210 input is worth about 20 % on the Mac too, and 0.7 GB less memory.

The frame ring doesn't switch on here at 4K: a k = 12 call (24 frames) needs 5.2 GB as one piece
under the new planner (26 bytes per pixel-frame on Metal), more than the 4 GB budget, so it is cut
into two column tiles, and the ring only works on calls of one piece. Forcing it on doesn't pay:

- k = 12 as one piece (`GIGDENOISE_MEM_MB=6144`): 8.0 fps with the ring, 5.9 without, peaks of 7 GB
  and 4-9 GB swapped on this 16 GB Mac.
- k = 6, one piece within the default budget: 9.2 fps with the ring, 8.5 without (the ring is worth
  about 8 % where it applies), peak 5.2 GB. k = 8 at 4.6 GB: 8.4 fps, with swapping.
- k = 12 in two tiles (the default) stays fastest at 10.2 fps.

Kept as merged; nothing changed for Metal. Making the ring work per tile would be needed to use it
at 4K here, and at about 8 % it's not obviously worth the complication. At 1080p calls are one piece
and use it already.

### Selects only: denoising just what the edit uses (2026-12-02)

The council's biggest workflow saving. `denoise_clip.py --edl CUT.edl` reads a CMX 3600 EDL as
Resolve exports it (clip from "* FROM CLIP NAME:", source timecode in/out), turns each shot into
frames of its camera clip (from the clip's start timecode), adds `--handles` seconds (2) either side,
merges, and writes `denoised/<name>.mov` per clip used: the clip's full length, timecode and audio,
the ranges denoised and the rest black (legal black, 64/512/512). Each range is decoded on its own
from TR frames before to TR frames after (seeking to half a frame before, then `-frames:v`), so its
frames keep their context and come out exactly as a whole-clip run gives them. `--proxy` makes
1920-wide ProRes 422 Proxy copies with the camera's timecode and audio to edit with on Windows.

- `tests/test_denoise_clip.py` part 4: an EDL with two shots on the synthetic clip; the result is 72
  frames, shot frames identical to the whole-clip run, the rest black.
- Real 4K (40 s of the Gerry Farrow gig, 960 frames, two shots of 60 and 40 frames): shot frames
  identical to a full run (decoded frame checksums), the rest black; 201 MB and 15 s against 1239 MB
  and 34 s. Proxy of the same 40 s: 13 s, 121 MB.
- The clip's length is counted as its video packets with presentation time >= 0: the container's
  frame count included 11 frames an edit list hides in this stream-copied cut (971 against 960).
- Not yet tried inside Resolve (relinking the proxies to the denoised files).

### Real-footage guard, and stopping the search at the noise floor (2026-12-02)

`gpu_climb/real_guard.py` (new): the static real gain on the 10 Ann Lui items, and the change in the
middle frame of the three 4K motion windows against a saved baseline (whole, moving and still areas,
most-changed 5 % of blocks), with crops of the most-changed places. Baseline today: +6.714 dB static
gain, the same as on 2026-12-01 before all of this week's speed work (which kept output identical).

**Stop at the noise floor** (Fable): a full-resolution block whose zero vector already scores at or
below ZSTOP keeps it and skips the predictors, descent and polish (two frames of a still area differ
by about 1.13 units a pixel). Variant `ZSTOP` in search.wgsl, not merged.

| ZSTOP | full-res search | static real gain | synthetic A / B / C (overall, worst 5 %) |
|---|---|---|---|
| off | 276 ms | +6.714 | |
| 1.15 | 259 | +0.400 dB (worst item -0.04) | A -0.067 / -0.051 (fails 0.05), B, C 0 |
| 1.25 | 249 | +0.378 (worst -0.12) | A -0.083 / -0.072 |
| 1.4 | 231 | +0.319 (worst -0.13) | A -0.123 / -0.129 |
| 1.25, only where the coarse vector is 0 | 275 | +0.039 | A -0.014 (passes) |

On real gig footage, holding still areas at the zero vector averages them better than the noise-fitted
vectors the descent finds (+0.4 dB, one item +1.7); the most-changed places are dark flat areas
where only the fine residual noise differs, no structure. But the synthetic slow pan (scene A) loses
a little: slow motion in flat areas scores under the threshold and is pinned at zero. The speed gain
is small (2-6 % of a call), so this is a quality choice (favour the zero vector for locked-off
cameras) rather than a speed-up; left off, for the user to decide. Requiring the coarse level's
vector to be zero too keeps scene A but loses both the speed and the gain.

### Far references predicted from near ones ("chained" search, council: Opus, Fable, Gemini) (2026-12-02, RTX 2070 SUPER)

Switch `GIGDENOISE_CHAIN=1` (off by default; off is bit-identical). Only the nearest pairs (one frame
apart) go through the coarse levels. Each farther pair (d frames apart) skips them and is searched at
full resolution after the d-1 pair of the same frame, trying two extra predictors: that pair's
vector for the same block, and it scaled by d/(d-1). The pairs go in one dispatch per distance so
the nearer pair is finished first.

| | coarse levels | full-res search | 4K clip tool (gerry_80s, 480 frames, two runs each) |
|---|---|---|---|
| off | 29 ms | 276 ms | 26.6, 26.8 fps |
| on | 5.1 | 263 | 27.8, 27.8 |

Quality, both guards: synthetic A +0.086 dB overall / +0.099 worst 5 %, B -0.002 / -0.010, C 0
(passes); static real gain +0.130 dB mean (worst item -0.068). On the three real 4K motion windows
the middle frame changes by 47.6 dB PSNR over the whole frame (moving areas 45.5-46.2, still
48.9-49.7). The most-changed blocks sit at frame edges and corners in near-black areas, where the
coarse levels used to steer the far pairs; the crops show different fine noise and, on C031, a
slightly different low-level colour pattern in a soft red glow. Nothing structural, and neither
version looks worse at a glance. Kept as a switch, not the default: a 4 % speed-up that changes
the output slightly (better on both measures) is the user's call.

### Half-width chroma and 16-bit planes: bounds measured, not built; output conversion shared (2026-12-02, RTX 2070 SUPER)

A real 4K call (36 frames in, 24 kept, planar input; the clip tool's v210 and carried frames trim
the transfers): search 304 ms (full resolution 275), averaging 182, upload 113, readback 87,
output conversion 54, input conversion 32, blurs 30, pyramid and packing 11.

Upper bounds for two council ideas (half-width chroma: Opus, Fable; 16-bit planes: Gemini), timed with a throwaway averaging shader that reads
the planes as if they took half the bytes (wrong output, timing only):

| | averaging, real 4K call |
|---|---|
| now | 182-183 ms |
| both chroma planes at half width | 160 |
| all three planes at half the bytes (what 16-bit floats would give) | 150 |

So averaging chroma at half width could save at most 22 ms a call (3 %), before paying for half-pixel
vectors in chroma and the chroma detail lost (the opponent planes mix brightness in through the
curve, so they aren't the camera's half-width Cb/Cr). 16-bit planes could save at most 33 ms
(4 %) before the unpacking, and would round the planes (about 1 part in 2000) so output codes
would change. Neither built on this PC; 16-bit planes may still be worth it on the Mac, where they'd
also halve the frame store in shared memory.

**Output conversion shared** (council: Opus, Fable; kept): each thread writes four pixels but converts six
(one each side for the chroma filter); the 34 pixels a workgroup row needs are now converted once
into workgroup memory. 54 -> 48 ms a call, identical output (it's memory-bound: the conversion's
reads of the averaged planes stay).

**Made the default (2026-12-02, the user's call):** `GIGDENOISE_CHAIN=0` gives the old search, bit
for bit. With the shared output conversion too, the 4K clip tool runs at 28.3 fps (twice) against
27.1 with the old search; the clip tool test passes.

### After merging the chained search and shared output conversion; 16-bit planes on Metal (2026-12-02, M1 Pro)

Merged at e5a0233. One real 24-frame 4K call (12 kept, as the Mac's clip tool makes them), GPU
stage times from `GIGDENOISE_PROFILE`, two runs each, alternated:

| | full call (min) | search | output conversion |
|---|---|---|---|
| chained search, shared output conversion (the PC's defaults) | 1315-1336 ms | 567-575 ms | 73 |
| `GIGDENOISE_CHAIN=0` | 1364-1381 | 627-628 | 73 |
| chained, the previous `final_yuv.wgsl` | 1332-1336 | 568-571 | 84 |

Both help here too: the search 9 % faster, the output conversion 84 -> 73 ms (1-code differences in a
handful of samples, the Metal compiler ordering the arithmetic differently). `quality.py` with the
chained search: A +0.087 / +0.100 dB, B -0.002 / -0.011, C -0.001 / 0.0, the same as the PC's.
Clip tool timings for these alone were within the run-to-run noise (9.8-11.0 fps against 9.7-10.1).

**16-bit planes (council: Gemini; the PC's bound was 4 % of a call there, but suggested for the
Mac's memory).** With Metal's pixel-at-a-time planes, `forward.wgsl` / `forward_yuv.wgsl` now store
(Y, U) and (V, 0) as two words of 16-bit floats, 8 bytes a pixel instead of 16, and
`degrain_px.wgsl` reads them through `px_at()` (lib.rs swaps in the unpacking). The level-0
brightness the search uses stays f32, so the search is untouched. The planner plans 18 bytes per
pixel-frame on Metal instead of 26, so the clip tool's 24-frame 4K call fits the 4 GB budget in one
piece, and with one piece the frame ring (kept frames carried on the GPU between calls) applies.

- One real call: 1066-1135 ms against 1273-1287 (averaging 275 -> 204 ms, upload 153 -> 102,
  forward 106 -> 74, blurs 55 -> 39; search 560 -> 518 from the one piece).
- Clip tool, 20 s of real 4K, alternated: **12.8, 13.0 fps against 9.9, 10.7**; peak memory 5.3 GB
  against 4.8.
- Output: against f32 planes in the same one piece, at most 1 code in 0.07-0.43 % of samples. Against
  the default before (two column tiles), up to 41 codes in 3-5 % of samples, which is the tiling
  change (one piece is what an untiled run gives), not the rounding. `quality.py`: the same as f32
  to three decimals.
- `climb.py` (13 synthetic frames): 1080p 0.0066 -> 0.0061 s/MP; 4K within noise (swap was full).
  New baseline saved as `half`.
- `tests/test_denoise_clip.py`: the chunked runs are still identical to whole-clip runs. Its check of
  the GPU's Y'CbCr conversions with the averaging switched off now allows 3 codes when 16-bit planes
  are on (3 codes in 0.011 % of samples; 1 with f32).

On by default with Metal's planes; `GIGDENOISE_HALF=0` keeps f32. Untried elsewhere (the PC's
separate planes are f32; its bound was 4 % of a call).

### Less denoising for more speed: presets (2026-12-03, M1 Pro; Logan's suggestion)

Goal (the user's): map the speed / quality trade-off and give the clip tool a few presets, changing
only settings and search effort, with the full denoiser kept as the default.

Measure, frozen for the climb: one real 4K call with 12 kept frames and the setting's own context
frames, on two windows of a real R50 V clip (60 s and 200 s in), against the full-strength output:
GPU ms per output frame; the luma noise left in flat areas (Immerkaer's estimate on the weakest 30 %
of the reference's fine structure; reported as noise reduction in dB against the input); PSNR
against the full-strength output, overall and where the picture moves. Plus `quality.py --vs full2`
(the three synthetic scenes, PSNR against the clean picture). Unchanged baseline twice: identical
quality figures, speed within about 4 %. Full strength removes 13.2 and 12.1 dB of the flat-area
noise on the two windows. Stage times with `GIGDENOISE_PROFILE` (which adds about 10 %), 3 rounds of
3 calls alternated:

| setting | ms/frame | search | averaging | real noise removed (60 s / 200 s) | synthetic A / B / C vs full |
|---|---|---|---|---|---|
| full: 6 frames each side, search_range 4, diagonal check | 90 | 44 | 17 | 13.19 / 12.09 dB | 0 |
| search_range 2 | 78 | 31 | 17 | 13.14 / 12.07 | +0.03 / 0.0 / -0.00 |
| search_range 1 | 72 | 24 | 16 | 13.13 / 12.08 | +0.06 / -0.00 / **-0.60** |
| search_range 2, no diagonal check (**fast**) | 67-69 | 21.5 | 16.3 | 13.07 / 12.01 | +0.19 / -0.00 / -0.01 |
| + far pairs one diamond step (`FAR_RANGE=1`) | 61 | 16 | 16 | 13.03 / 12.03 | +0.02 / -0.02 / **-0.27** |
| fast, 5 frames each side | 58-60 | 18 | 14 | 12.81 / 11.67 | -0.12 / -0.06 / -0.01 |
| fast, 4 frames each side (**medium**) | 51-53 | 14 | 11.6 | 12.43 / 11.14 | -0.60 / -0.14 / -0.02 |
| fast, 3 frames each side (**light**) | 44-46 | 10.5 | 9.6 | 11.86 / 10.42 | -1.37 / -0.28 / -0.02 |
| 4 frames each side, full search | 74 | 29 | 12 | 12.51 / 11.20 | -0.74 / -0.14 / -0.01 |

- The number of frames averaged is the strength dial: each frame fewer each side costs about
  0.3-0.6 dB of real noise removal and saves about 12 % of the time. The synthetic slow pan (A)
  loses most, since its matches are perfect; real footage loses less.
- The motion search does more than it needs to on this footage: 2 diamond steps and no final
  diagonal check find matches as good for the averaging (real noise removal within 0.1 dB, the
  uneven-motion scene C within 0.01 dB), in half the search time. One step everywhere, or one step
  for the farther frames (which start from the nearer frame's vector), loses on scene C (0.6 and
  0.27 dB) and gains little more, so neither is used.
- Close-ups of the most-changed places against full strength (input | full | setting | difference
  x8) show no smearing or ghosting for any preset, only a little more grain in flat areas for
  medium and light.

Built: `polish=False` (a parameter through gpu_blend*, search.wgsl P.pad4 bit 2) skips the diagonal
check, and `denoise_clip.py --preset full|fast|medium|light` (full: today's; fast: 6 frames, range
2, no diagonal; medium: 4 frames; light: 3 frames, both with fast's search). The default output is
unchanged (identical `quality.py`, real-footage output and clip test), and the test now also checks
`--preset medium` chunked against a whole-clip run with the same settings (identical).

Clip tool, 20 s of real 4K, two runs each alternated:

| preset | fps | peak memory |
|---|---|---|
| full | 12.7, 13.0 | 5.3 GB |
| fast | 15.6, 16.7 | 5.3-5.5 GB |
| medium | 22.1, 22.8 | 4.6 GB |
| light | 25.7, 25.7 | 4.3 GB (faster than real time) |

Not measured on the PC. The presets use only existing settings plus `polish`, so they should work
there; the gains will differ (the search is a smaller share of the PC's time).

Correction, same day: the climb's real-footage script called `gpu_blend_yuv` with `full_range=False`,
but the R50 V records full range (`color_range=pc`), so it read every level too dark (by about 6 % of the range near black). Below
the noise transform's floor (DI -0.1, about full-range code 107) the darkest pixels were clipped,
which lifted near-black areas by up to 25 codes in its outputs and made flat-area noise look lower
than it is. The clip tool reads the range from the file and was never affected (its output's mean
level matches the camera's to within 0.15 code at every brightness on these windows; only the
sub-black noise tail is clipped, raising the darkest 0.1 % of samples by up to 5 codes). Speeds are
unaffected. The presets' real-footage noise removal, re-measured with the right range:

| preset | real noise removed (60 s / 200 s) | grain left in flat areas |
|---|---|---|
| full | 9.81 / 10.64 dB | 32 / 29 % |
| fast | 9.75 / 10.62 | 33 / 29 % |
| medium | 8.81 / 9.68 (1.0 dB less) | 36 / 33 % |
| light | 8.07 / 8.87 (1.75 dB less) | 40 / 36 % |

So each frame fewer each side costs about 0.5-0.8 dB, and the presets' order and the choice of fast's
search stand. The close-ups above came from the mis-read outputs; side by side on the clip tool's own
output (20 s, full and light) the presets look as described.

### Mac clip tool: chunk size re-measured (2026-12-03, M1 Pro)

The Mac reads 12 new frames per chunk (24 swapped before the 16-bit planes). Re-measured on 20 s of
real 4K now that memory use is lower, alternated, `GIGDENOISE_CLIP_K` (a measuring switch):

| new frames per chunk | full, fps | fast, fps | peak memory |
|---|---|---|---|
| 8 | 12.5 | 17.1 | 4.4 GB |
| 12 (as is) | 11.5, 12.4, 11.9 | 17.5, 16.9, 16.6 | 5.3 GB |
| 16 | 11.8 | 15.8 | 4.4 GB |
| 24 | 9.6, 9.8 | 12.8, 13.9 | 5.8 GB |

24 is 20-25 % slower (no swapping, so the call itself is slower; a 36-frame call no longer fits the
planner's one piece, which turns the frame ring off). 8-16 are within the run-to-run spread of 12.
Kept at 12.

### Each clip's noise level: `--preset auto` (2026-12-03, M1 Pro)

The thresholds are in units of the camera noise of `testset/noise_model.json`, fitted on one
locked-off clip. `lab/clip_noise.py` estimates a clip's noise relative to it: frames through the
denoiser's colour and noise-equalising transforms, Immerkaer's estimate on the brightness plane per
16x16 block, the 10th percentile per brightness band (the flattest blocks), divided by the same on the
model's own synthetic noise (same grain and colour), over the shadows (DI below 0.14) where the model
was fitted. 6 frames at 30 % and 70 % of the clip, about 11 s at 4K. On the model's synthetic noise
scaled 0.6, 1.0 and 1.7 it gives 0.59, 1.00 and 1.71 (`tests/test_clip_noise.py`). Two runs at
different times of one clip agree within about 10-15 %.

16 R50 V C-Log3 clips, shadows' luma noise against the model: 0.65 (Midnight Rodeo), 0.66 (a
2025-11-16 gig), 0.68 (Safety Jacket), 0.73 (Fyfe Dangerfield, outdoors), 0.77 (Ann Lui), 0.78 (a
daytime talk), 0.82 (Chloe Foy), 0.84, 0.86, 0.87, 1.01, 1.03, 1.03, 1.13 (the 2026-11-26 test clip),
1.70 (Simon Joyner), and 2.39 for a clip flagged limited range (probably another picture profile,
which the tool doesn't handle). In every clip the measured noise falls with brightness well below the
model's, which is flat above DI 0.12 (where its fit stops): about 0.6x at DI 0.25 and 0.2-0.3x at 0.5
for a clip at 1.0x in the shadows (a one-GOP-apart temporal measurement agrees: 0.66 at 0.25). So in
midtones and highlights the thresholds are 2-5x looser than "the same in noise units" would make them.
Not changed here; a model fitted over the whole brightness range would need its own quality check.

Matching the thresholds to the noise (thsad, thsadc x level, the texture mask's tex_lo/tex_hi x level
squared, which is exactly the noise-equalised space rescaled), on the synthetic scenes with the
model's noise scaled, PSNR:

| scene, noise | thresholds as tuned | x the true level | x the measured level |
|---|---|---|---|
| A x0.6 | 48.99 | 48.83 | 48.82 (0.59) |
| B x0.6 | 48.10 | 47.42 | 47.87 (0.87) |
| C x0.6 | 45.87 | 45.79 | 45.73 (1.36) |
| A x1.6 | 38.86 | 40.10 | 40.10 (1.59) |
| B x1.6 | 37.42 | 40.73 | 41.10 (1.73) |
| C x1.6 | 37.14 | 39.08 | 39.97 (2.04) |

Raising them for noisier footage gains 1.2-3.7 dB; lowering them for cleaner footage loses 0.1-0.7 dB,
so they are only ever raised. (B and C are textured everywhere, with no flat area, which is why the
measurement reads high there; real gig footage has flat dark background.) On the 1.70x gig clip, real
4K, thresholds x1.7 remove 0.3 dB more noise in flat areas (37 % -> 36 % of the grain left), change
moving areas by about 49 dB PSNR, and close-ups of the most-changed spots (moving fingers on frets)
show no ghosting or smearing.

The bigger lever on cleaner footage is fewer frames. Grain left in flat areas, legal 10-bit codes, real
4K windows:

| clip (noise level) | camera | full | medium (tr 4, fast search) | light (tr 3) |
|---|---|---|---|---|
| test clip (1.13), 60 s / 200 s | 1.21 / 1.34 | 0.455 / 0.458 | 0.51 / 0.51 | 0.56 / 0.56 |
| Midnight Rodeo (0.65), 80 s / 180 s | 0.86 / 0.72 | 0.375 / 0.352 | 0.40 / 0.38 | 0.42 / 0.40 |
| 2025-11-16 gig (0.66) | 0.59 | 0.31 | 0.34 | 0.35 |
| Simon Joyner (1.70) | 1.34 | 0.50 | 0.57 | 0.63 |

Light on a 0.65x clip leaves less grain than full on a 1.13x clip. So `--preset auto` picks light at
0.75x or below, medium up to 0.9x, fast above, raises the thresholds by the level above 1 (at most 2x),
and uses fast when there is too little shadow to measure. It prints and stamps the level and the choice.
`--noise X` skips the measurement; the clip test checks `--preset auto --noise 1.5` chunked against a
whole-clip run with the same settings (identical).

### Presets on the RTX 2070 SUPER PC (2026-12-04, after merging 240110e..7f16515)

Clip tool on `gerry_80s.mov` (real 4K C-Log3, 20 s from 10 s in, 480 frames, prores-fast), one run each
after a warm-up: full 29.0 fps (output md5 ...4b1a5c11, unchanged from before the merge), fast 34.1,
medium 38.2, light 38.1, auto 35.2 (measured 0.94x in 20 s, chose fast; same output as fast).
Medium and light tie. Light's timing: GPU 10.6 s of 13 s, waiting for decode 0.9 s and for the writer
0.7 s, so the GPU is still the main cost; why tr 3 saves nothing over tr 4 here is not yet looked into.
`tests/test_clip_noise.py` and `tests/test_denoise_clip.py` pass.

### Why light is no faster than medium on the PC (2026-12-04)

One 24-frame 4K call on the real chunk (`chunk_10.npy`, with each preset's own context frames), GPU
alone, unprofiled, min of 4: full 696 ms (34.5 fps), fast 573 (41.9), medium 455 (52.7), light 396
(60.6). So light is 13 % faster than medium on the card. Profiled (ms): search 259 / 145 / 95 / 70,
degrain 177 / 171 / 114 / 88; the rest barely moves with the preset: host upload 96-114, host read
82-84, final_yuv 46, forward_yuv 26-31, blurs 28.

The clip tool caps both at about 38 fps because the CPU is full: on `gerry_80s.mov` (20 s) ffmpeg
alone decodes to v210 at 78.6 fps and decodes plus encodes prores_aw at 54.1 fps, i.e. about
12.7 ms of the whole i5-13500 per frame decoding and 5.8 ms encoding. During a light run the CPU sat
at 83-94 % and the GPU calls stretched from 396 to about 510 ms (host copies competing). Full is
still GPU-bound (34.5 GPU-only vs 29 in the tool), fast partly. More GPU work on the PC only helps
full and fast; medium and light need the decode off the CPU. The RTX 2070 SUPER's NVDEC can't decode
HEVC 4:2:2; the i5-13500's UHD 770 can (Quick Sync), but its integrated graphics is off in the BIOS.
(Not so, it turned out: with decoding moved to Quick Sync the CPU sat at about 45 % and light was
still 38 fps. See "Quick Sync decoding on the PC" below.)

### Hill climb on the fast preset, RTX 2070 SUPER (2026-12-04): plateau, nothing kept

Measure: one 24-frame real 4K call (`chunk_10.npy`, 36 planar frames uploaded, no carry) with fast,
min of 8 unprofiled calls, fast and full outputs checked bit for bit. Baseline 575-580 ms (41.5 fps on
the card; spread about 2-3 ms). Profile: degrain 170, search level 0 146, upload 115, read-back 83,
final_yuv 46, forward_yuv 31, blurs 29.

| round | change | call (ms) | result |
|---|---|---|---|
| 1 | search workgroups (16x8 now) | 16x4 578, 32x4 581, 16x16 581, 32x8 583, 8x8 588 | 16x8 stays |
| 2 | degrain strip width (32 cells now) | 48: 582, 64: 583, 24: 585, 16: 592, 8: 632 | 32 stays |
| 3 | search with the polish compiled out | 579 vs 580 | no gain (not register-bound) |
| 4 | `GIGDENOISE_DEGRAIN=px` (interleaved planes) | f32 878, f16 651; outputs differ | much slower here |
| 5 | final_yuv: neighbouring threads convert neighbouring pixels | final_yuv 46.1 -> 43.6, call inside noise | identical, too small to keep |
| 6 | degrain: one clamped index for the three planes | 578 vs 578 | the compiler already does it |
| 7 | nbr8 stops once all four partial sums reach the best | 578-581 vs 578 | identical; warps rarely stop together |

Diagnostics (outputs wrong): without the diamond steps the search takes 50 ms, so the nbr8 passes are
about 97 of its 147; degrain's time follows the vectors (117-171 ms) through its sample sharing.

The clip tool at fast spends about 650 ms per call in GPU calls against about 520 the card alone
would need for its smaller v210 upload with the frame ring: the rest is the CPU, full with ffmpeg
(see "Why light is no faster than medium"). So on this PC the next fast gain is decoding off the
CPU (Quick Sync on the i5-13500's integrated graphics, off in the BIOS), not shader work.
(Wrong about the cause: see the next section.)

### Quick Sync decoding on the PC (2026-12-04)

With the i5-13500's UHD 770 turned on in the BIOS and Intel's driver 32.0.101.7092 installed, ffmpeg
decodes the camera's HEVC Rext 10-bit 4:2:2 on it (`-hwaccel qsv -hwaccel_output_format qsv`, then
`hwdownload,format=y210le`). On `gerry_80s.mov` (10 s in): frames bit-identical to software decoding,
both as yuv422p10le and as v210; decoding 20 s to v210 at 110.6 fps against 76.6 in software, CPU
about 35 % against 63 %. D3D11VA on the Intel adapter gave no gain (72 fps, CPU unchanged).

| job (gerry_80s.mov) | software decode | Quick Sync | output |
|---|---|---|---|
| denoise, fast, 20 s (fps while running, two runs each) | 39.1 / 39.2 | 37.0 / 36.9 | identical |
| denoise, light, 20 s (whole run, two each) | 37.9 / 38.1 | 39.1 / 37.5 | identical |
| `--proxy`, 971 frames (three each) | 13.1 / 14.5 / 14.5 s | 7.4 / 7.9 / 7.4 s | identical |
| `--no-denoise`, 40 s (three each) | 17.8 / 15.7 / 15.6 s | 10.7 / 11.4 / 11.7 s | identical |

So the earlier explanation was wrong: denoising on this PC is not waiting on the CPU. With Quick Sync
the CPU dropped from about 65 % to 45 % during a fast run and the main thread still waited on decoding
only 0.9 s of 15; the GPU calls took 13.8 s (13.5 with software decoding). At light, GPU calls 11.0 s
of 480 frames against about 7.9 s for the card alone on planar input (396 ms a 24-frame call), so the
gap between the tool and the card is inside the GPU call as the tool makes it (v210 input, frame ring,
carry, read-back), not the decoder. Fast is a little slower with Quick Sync, perhaps memory bandwidth:
the integrated graphics shares the CPU's DDR4 with the uploads to the card. Not looked into.

Kept: proxies and `--no-denoise` decode with Quick Sync by default on Windows (about 1.85x and 1.45x
faster), after a one-frame trial decode, falling back to software if it fails; only for 10-bit 4:2:2
sources (the only format checked). Denoising keeps software decoding (`GIGDENOISE_QSV=1` for Quick Sync,
`GIGDENOISE_QSV=0` off everywhere). The same change gives proxies and `--no-denoise` VideoToolbox on a
Mac, as denoising already had (bit-identical there, falling back to software); not yet timed on the
Mac. Default denoise output unchanged (video md5 ...5239822d both ways). Tests pass, also with
`GIGDENOISE_QSV=1`.

Next on the PC, if anything: why the tool's GPU call at light takes about 11 s per 480 frames against
about 8 for the card alone (the v210/ring path against the planar measure).
(Answered in the next section, which also makes Quick Sync the default for denoising.)

### Why the clip tool's GPU calls were slower than the card alone (2026-12-04)

Each call of a light run on `gerry_80s.mov`, timed from a wrapper: the first 1.5 s (shaders compiled,
memory set up), the second 0.62 s, then about 470 ms, against 396 for the card-alone measure. Four
of the tool's own calls, saved and replayed with nothing else running, took 381 ms (v210 input and the
frame ring are, if anything, a little faster than the planar measure). The call in the middle of the
run that came right after a pause, with ffmpeg stalled on a full pipe, took 384. So the extra time
came from what runs alongside. Replayed with ffmpeg running flat out next to them: 387 ms alone, about
440 with software decoding, 410-425 with the prores_aw encoder, about 490 with Quick Sync decoding
(little CPU, much memory traffic). The profile showed which stages stretch: the card's own work barely
(degrain 89 -> 97, search 70 -> 72), the host's copies a lot (read-back 84 -> 132 -> 229 ms, upload
58 -> 71 -> 117). `GIGDENOISE_DBG` inside the tool: upload about 100 ms a call (58 alone), the copy out
of the staging buffer 206-234 ms (70 alone), the wait for the card down to about 95.

Three single-threaded CPU jobs in the call, each slowed by sharing the cores and memory with ffmpeg:
- the read-back copy out of staging (24 4K frames as u16 planes, about 400 MB): one thread, about
  1.8 GB/s in the tool. It runs while the card works on the next frame, so spreading it over threads
  (as the RGB path already did) halved it but mostly moved the time into the wait for the card;
- the v210 upload (`write_v210_frame`, 24 new frames, about 530 MB) into the mapped write buffer,
  frame by frame between the forward transforms: now bands of rows on `copy_threads()` threads
  (`SendWrite` wraps wgpu's `WriteOnly<[u8]>`, whose `Send` needs `T: Sized`);
- the frame ring's hashes (every 8th row of all 30 frames, about 21 million words through one
  multiply chain, about 25 ms a call alone): now frames split over threads, same hashes.

With the three on threads (`copy_threads()`, 8 on the i5-13500; `GIGDENOISE_COPY_THREADS=1` gives the
old behaviour) a light call in the tool takes about 383 ms against 451-462, fast about 552 against 594.
Output identical at every preset (video md5 full ...90481497 whole clip, fast ...02d3262c, light
...11f4769b over 20 s).

The threads then changed what Quick Sync does: with the copies no longer queuing behind ffmpeg's
memory traffic, decoding on the integrated graphics frees CPU that the encoder and the copies use.
Whole clip (960 frames, two runs each, fps):

| preset | before (1 copy thread, CPU decode) | threads, CPU decode | threads + Quick Sync |
|---|---|---|---|
| full | 30.2 / 30.3 | | 32.2 / 32.3 |
| fast | 36.4 / 36.2 | 37.7 / 37.8 | 39.3 / 39.2 (38.9 / 39.1 again) |
| medium | 41.8 / 40.1 | | 42.0 / 42.0 |
| light | 40.9 / 40.6 | 39.6 / 39.4 | 42.3 / 39.5 (42.3 / 41.4 again) |

Copy threads with Quick Sync: fast 8 -> 39.0, 4 -> 38.6, 2 -> 37.0; light 2, 4 and 8 all 41.4-43.0,
so the default stays. At medium and light the main thread now waits 2-6 s on the writer: the
prores_aw encoder is the limit there. So Quick Sync is now the default for denoising too
(`GIGDENOISE_QSV=0` off), with the same one-frame trial and fallback. The tool's 20 s runs understate
all of this: start-up (the first call alone is 1.5 s) is a large share of 480 frames, so speeds in the
README's PC column are now from the whole clip. The threaded upload and hashes also run on the Mac
(5 copy threads on an M1 Pro); not yet timed there. Tests pass.

### `--preset auto`'s noise measurement on the PC: 20 s -> 4-8 s (2026-12-04)

`lab/clip_noise.measure` on `gerry_80s.mov`: 20.5 s the first time in a process, 16.2 s after
(cProfile). Of the 16.2: the C-Log3 curve (`clog3_decode`, both `10**x` branches worked out in
float64 for all 150 million samples of six 4K frames) 7.3 s, the noise-equalising transform 2.7,
DaVinci Intermediate encoding 2.6, ffmpeg decoding the six frames 1.7, the rest about 2. The first
call also builds the reference on the model's synthetic noise, 5.3 s (mostly FFTs).

- The curve now comes from a table of its value at each of the 65536 codes ffmpeg's rgb48 can give,
  made with the same float32 input and float64 maths, so the result is the same bit for bit.
- The two stretches decode at once, and the six frames go through the transforms on threads (6 with
  24 GB of memory or more, else 3; `CLIP_NOISE_THREADS` overrides). Peak array memory: 3.7 GB with 3,
  6.2 GB with 6 (tracemalloc, with the reference).
- The reference builds in the background while the clip's frames are decoded and measured.

Same result to the last digit (0.9406377618883617 on 108,995 blocks). Warm calls: 2 threads 6.9 s,
3 threads 5.5, 6 threads 4.1; a fresh process 7-7.3 s. In the tool: "measured in 8 s" for the first
clip, against about 20 before. Both test files pass. Not timed on the Mac (16 GB, so 3 threads).


### ProRes coded on the GPU: medium 39 -> 49 fps, light 39 -> 55 on the PC (2026-12-04)

At medium and light the PC's limit had become ffmpeg's `prores_aw` on the CPU (the main thread
waited 3-6 s a clip on the writer). `prores-fast` is now coded on the card (`gpu/src/prores.rs`,
`gpu/src/wgsl/prores.wgsl`), bit for bit what `prores_aw` writes (ffmpeg 8.0
`proresenc_anatoliy.c`: its DCT, slices, codes and rate control), so a 4K frame comes back as its
~1.3 MB packet instead of 33 MB of planes and no CPU encoder runs. The packets go into ffmpeg as a
small hand-written Matroska stream with `-c:v copy -tag:v apcn` and the `setts` bitstream filter for
the timestamps. The `.mov` has the same video frames (framemd5) and the same stream description as
before except the encoder tag; the comment tag says "(coded on the GPU)". `GIGDENOISE_GPU_PRORES=0`
goes back to `prores_aw` on the CPU. Checked identical to `prores_aw` on synthetic frames at 512x128,
520x120, 136x48, 720x486, 1920x1080, 1928x1088 and all four profiles, 24 real 4K frames, the tool's own
calls, and the whole clip and selects in `tests/test_denoise_clip.py`.

How the encoder is split (each a compute pass): DCTs (a workgroup per slice and luma/chroma half);
each slice plane's size at the profile's first quantiser; which slices rate control can take to
another quantiser, and their sizes there; per frame, each slice's quantiser as a map from the one it
starts on to the one it ends on, the maps chained by a parallel scan, and each slice's offset; the
codes, a workgroup per slice plane. Rate control is the one sequential part of `prores_aw`: each
slice starts on the quantiser the previous one ended on. On denoised footage about 99 % of slices
stay on the first (qp 2 at `apcn`; a typical slice is about 400 bytes against a band top of 984), so
only the slices over their band there, and those after them until one is under its band (back on
the first), are counted at the others. The scan checks no other slice starts off the first
quantiser; if one does, every slice is counted at every quantiser and the scan runs again (indirect
dispatches that are empty otherwise; `GIGDENOISE_PRORES_NO_LIST=1` forces that path for tests, also
identical).

Encoder time on the RTX 2070 SUPER, ms per 24 4K frames, inside the tool's calls (one frame a
record), `GIGDENOISE_PROFILE`:
- first version, a thread per slice plane coding it alone: 65 (DCT 13.5 with four frames a record,
  sizes at every quantiser 22.3, scan 2.9, writing 26.1);
- each slice plane coded by a workgroup of 64, a thread a scan index across the slice's blocks, the
  threads sharing their stretches' last nonzero coefficients so each starts where the one before left
  off: writing 26 -> 20.7, but counting all five quantisers that way 22 -> 39;
- sizes at the first quantiser only, plus the listed slices: 39 -> 10.1 + 3.4;
- the writing pass reusing the counting pass's per-thread state and bits for slices on the first
  quantiser: 19.5 -> 10.4;
- the slices' rate-control maps worked out by a thread a slice before the scan: scan 7.8 -> 2.5 + 1.7;
- now about 39: DCT 8.2, sizes 10.1 + 3.5, marking 2.5, maps 1.7, scan 2.5, writing 10.4.
Tried and dropped: plain stores for the words a thread writes alone (no change: atomics weren't the
cost), half a scan index a thread with 128-thread workgroups (count 10.1 -> 11.3), the slice plane
loaded into workgroup memory first (count 12.6, writing 14.3: occupancy).

A 24-frame call of the tool (saved calls, replayed, median of 9): 525 ms giving planes, 505 giving
packets (530 with the first version). Whole clip (`gerry_80s.mov`, 960 frames, fps, two runs each,
interleaved, before the pipe change below):

| preset | GPU encoder | `prores_aw` |
|---|---|---|
| full | 32.9 / 32.9 | 32.2 / 32.1 |
| fast | 37.9 / 38.5 | 38.7 / 38.4 |
| medium | 49.1 / 49.5 | 39.6 / 39.0 |
| light | 54.6 / 54.8 | 39.4 / 39.7 |

**The decoder's pipe.** At fast the GPU route then waited 1.8 s a clip on decoding against 0.9.
ffmpeg decodes this clip at about 90 fps on its own (Quick Sync, through the tool's pipe and reads),
and still 79-89 with the tool's calls running on the card, but in the tool every third chunk took
about 600 ms to read against 300. The reader waits for a buffer the card is done with (200-280 ms a
chunk at fast, 50-100 at light), and with a 1 MB pipe ffmpeg stalls meanwhile and is slow to get
going again. The pipe now holds about six frames (8 yuv422p10le frames' bytes, 133 MB at 4K): fast
38.0 / 38.3 -> 39.7 / 39.4 (64 MB 38.8 / 38.7, 128 MB 39.4 / 39.2, 256 MB 39.5 / 39.3); medium
48.5 -> 48.6, light 54.3 -> 54.0 (no change). So all four presets are now as fast or faster than
with `prores_aw`, and light is faster than medium again.

**Found on the way: the picture depends on free graphics memory.** Two runs of the same saved call
gave different planes when another program (a second denoiser) held graphics memory during one of
them: `_gpu_mem_mb` caps the plan at what the driver says is free, so the call was cut into column
tiles, and tiled output differs from untiled (tile seams; also with `GIGDENOISE_MEM_MB` 3000 or 1500
forced). The GPU encoder was identical to `prores_aw` on the tiled planes too. Not changed here.

**Start-up: the card opened while ffmpeg starts.** A run spent about 2 s getting going: 0.9 s
waiting for the first chunk, then a first call of 1.46 s (0.77 the second, 0.53 after). Opening the
device (adapter, shader compiles) is 0.6 s of that, and happened at the first call, after the wait.
The tool now opens it as soon as the decoder is started (on the main thread: the device is per
thread). Whole clip at fast, four interleaved pairs: 39.5-39.8 -> 40.2-40.6 fps, same picture. The
ProRes shaders compile in 13 ms, not worth moving; the rest of the first call is allocating its
buffers, which needs the call's shapes.

**The GPU route's .mov differs run to run in layout only.** Video and audio streams are identical
(stream checksums the same across 8 runs), but where ffmpeg puts the audio chunks among the
copied video packets depends on timing, so whole-file checksums differ; the CPU-encoder route's
file repeats exactly. `-max_interleave_delta 0` still gave three different files in six runs, and cost about
1 % (39.8 against 40.2), so it isn't used. Compare runs by stream (`ffmpeg -i x.mov -map 0:v -c copy
-f md5 -`), not by file.

### The PC's 4 December work on the M1 Pro (2026-12-05)

Merged 4d83afd..1a4840a (threaded host copies, early device open, bigger decoder pipe, faster noise
measurement, GPU ProRes). Default output unchanged; both test files pass after one fix:

- **GPU ProRes timing on Homebrew's ffmpeg 9.1.** The GPU encoder's packets were identical to
  `prores_aw`'s on Metal, but the .mov came out 24 times too long (3 s clip, 72 s at 1000/1001 fps):
  this ffmpeg kept the Matroska input's millisecond time base for the copied stream and read setts's
  `N*1001` as milliseconds. `-time_base:v 1/fn` on the output fixes it (packets, timing and streams
  then match `prores_aw`'s, whole clip and selects). The PC's ffmpeg was already right; the option
  states what it did.
- **GPU ProRes is off by default on a Mac** (`GIGDENOISE_GPU_PRORES=1` turns it on). 20 s of real 4K
  at `--preset light`, `--codec prores-fast`: 11.2 / 11.3 fps on the GPU against 27.1 / 27.1 with
  `prores_aw` on the CPU. The Mac's GPU is the limit and read-back costs nothing there (shared
  memory), so moving the encoder onto it only adds work. The Mac's default codec (ProRes 422 LT on
  VideoToolbox) was never affected; `prores_aw` on the CPU runs about as fast as it (27.1 against
  27.4-27.8 at light).

Clip tool, 20 s of real 4K (`V_0006C002`, 60 s in; a different clip from 2026-12-03's, so compare
within a row), ProRes LT on VideoToolbox, two rounds alternated, fps:

| preset | merged | `GIGDENOISE_COPY_THREADS=1` (single-threaded copies, as before) | peak memory |
|---|---|---|---|
| full | 14.0, 13.5 | 12.9, 13.3 | 5.3 GB |
| fast | 19.4, 18.5 | 18.3, 18.0 | 5.3 GB |
| medium | 24.2, 24.3 | 22.7, 23.3 | 4.6 GB |
| light | 27.8, 27.4 | 26.4, 26.2 | 4.3 GB |

The threaded copies (v210 upload and frame-ring hashes; the Mac has no read-back) give 2-7 % here
too. Medium is now faster than real time on this clip. `--preset auto`'s noise measurement: 3.0 and
3.6 s on this 4K clip (3 threads on a 16 GB Mac), against about 11 s before; same level (0.849x).

### Mac: input frames used in place, output conversion written out (2026-12-05, M1 Pro)

Where an M1 Pro's 4K clip-tool call goes now (`GIGDENOISE_PROFILE`, one real call per preset, ms
per output frame): full search 43, averaging 17, input copy 8, output conversion 6, input
conversion 5.5, blurs 3.5; light search 10, averaging 9.5, input copy 6, output conversion 6,
input conversion 4, blurs 3.5. The main thread spends about 95 % of a run in GPU calls, so only
GPU-side work matters. Bench: 18 v210 frames of `V_0006C002` (60 s in), `--preset light`, 12 kept,
median of 5, output against a saved run.

- **v210 frames used in place.** The v210 path copied each frame into a one-frame buffer on the main
  thread (about 4 ms a 4K frame), then transformed it, so the GPU waited for every copy. On Metal the
  call's frames are now wrapped in place (`newBufferWithBytesNoCopy`, as the float path already was)
  and transformed in one dispatch: `forward_yuv.wgsl` reads frame t at `in_sx + t * in_st` (both 0
  when copied, so other GPUs read the same words). Input copy 105 ms -> 0 a call, input conversion
  50 -> 34 ms (one dispatch instead of 18). Same output. `GIGDENOISE_IMPORT=0` copies as before.
- **Output conversion without indexed arrays.** Ablations of `final_yuv.wgsl` (12 frames, 71 ms):
  without the C-Log3 curve 67, without reading the averaged planes 54, with only its writes 5,
  without the inverse-table look-ups 33.5. Written out plane by plane (no arrays indexed in loops,
  which Metal keeps in slow per-thread memory) it took 64 ms, and with each look-up reading its two
  neighbouring table entries as one 8-byte pair (Metal binds the table as pairs, `GIGDENOISE_ITAB2`)
  59-60. Pairs alone, with the loops, gave nothing (73.6). Output: 23 samples of 199 million differ
  by 1 code (the compiler rounds the rewritten sums slightly differently). Applies on every GPU; the
  pairs are Metal only. The PC should check its output and speed after merging.
- Tried and not kept: the same rewrite of `forward_yuv.wgsl`'s table loop (34 -> 28.5 ms, but 4
  codes in 0.002 % of samples after denoising), so the input conversion keeps its loop and its
  output is unchanged.

Clip tool, 20 s of real 4K, old (`GIGDENOISE_IMPORT=0 GIGDENOISE_ITAB2=0` and the previous shaders)
and new alternated, two rounds, fps:

| preset | before | after |
|---|---|---|
| full | 14.2, 13.7 | 14.4, 14.2 |
| fast | 19.3, 19.3 | 18.7, 19.2 |
| medium | 22.6, 24.5 | 24.9, 25.2 |
| light | 27.6, 26.4 | 29.1, 29.2 |

So 6-10 % at light, a few per cent at medium, and within the noise at full and fast, where the
search dominates. Less than the profile suggested, because outside profiling the copies partly
overlapped the GPU's work. Tests pass.

### PC re-check of the Mac's 5 Dec commits (ac7f09d, 7328c4a) (2026-12-05)

The rewritten `final_yuv.wgsl` runs on the PC too (the paired inverse table, `GIGDENOISE_ITAB2`, and
v210 frames used in place are Metal only). Whole clip (`gerry_80s.mov`, 960 frames), the module
built before and after the merge, interleaved, the same (new) `denoise_clip.py`:

| preset | before (fps) | after (fps) | video stream |
|---|---|---|---|
| full | 29.4 / 29.6 | 29.3 / 29.9 | identical |
| fast | 34.8 / 38.1 / 37.1 | 38.2 / 37.3 / 36.2 | identical (9cb8c4c2, as on 4 Dec) |
| medium | 42.5 / 41.8 | 42.8 / 40.6 | identical |
| light | 42.1 / 42.0 | 41.6 / 42.0 | identical |

So on the PC the output is bit for bit unchanged and the speed is the same. All runs were slower
than on 4 Dec (light 42 against 55) because Reaper was in use, holding about 4 cores; both builds
were equally affected. `test_denoise_clip` passes, including GPU ProRes packets and timing against
`prores_aw` with the added `-time_base:v`.

## GPU speed climb on the Intel Arc 130V laptop, again (2026-12-05)

Branch `gemini/speed-arc` (from `claude/gpu-speed-lnl` at `8a80f6e`), 12-round budget reached with
all section 4 candidates measured.

- **Machine:** Dell XPS 13 9350, Ubuntu 26.04.1 LTS (kernel `7.0.0-44-generic`), Intel Core Ultra 5
  226V (8 cores, 1 thread/core), 15 GiB shared RAM (31 GiB swap), Intel Arc Graphics 130V / 140V
  (`0x8086:0x64a0`, integrated GPU), Mesa `26.0.8-1ubuntu0.3` Vulkan 1.4.335. wgpu picks
  `Intel(R) Graphics (LNL) (Vulkan)` (`max_binding = 2048 MB`, `discrete_memory = 0`). ffmpeg
  `8.0.1-3ubuntu2` (`--enable-libvpl`, `--enable-libx265`, hwaccels include `vaapi`/`qsv`, ProRes
  encoders `prores`/`prores_aw`/`prores_ks`). Plugged in (`AC=1`), `powerprofilesctl` set to
  `performance`, `systemd-inhibit --what=idle:sleep`.
- **Measure and noise:** `denoise_clip.py` whole-clip fps on a 20.16 s (481-frame) stream-copied
  cut of a real Canon R50 V 4K 10-bit 4:2:2 HEVC C-Log3 gig clip (`V_0006C028H260820_21380602_CANON.MP4`),
  default codec `prores-fast`, climb preset `--preset fast`. (The full 50 s / 1195-frame clip
  measured 5.40-5.50 fps at `fast` on `8a80f6e`, matching the 20 s cut's 5.12-5.61 fps while
  cutting per-run time 2.5x; startup is ~1.5 s, under 3 % of a run.) Every round interleaved old and
  new on the same clip, checked video stream MD5 (`ffmpeg -i out.mov -map 0:v -c copy -f md5 -`),
  and tracked peak process-tree RSS and `/proc/vmstat` swap deltas. At default `k = 24`, desktop
  apps plus the tool's 5.3-6.7 GB RSS caused ~30-500 MB swap traffic and thermal/SoC power-budget
  drift of up to ~8 % across runs, so every change was judged strictly against its own interleaved
  `old` runs. Fresh `quality.py --save base` (A 44.342 / 43.084, B 43.408 / 42.157, C 42.431 /
  41.513 dB) and `climb.py --save base` (1080p 0.0134 s/MP, 4K 0.0143 s/MP — already 2.4-2.8x faster
  than the original Intel climb's 0.032 / 0.040 s/MP from Cam's PC/Mac work).
- **Where the time went at the start (`8a80f6e`, `fast`, 10 s `GIGDENOISE_PROFILE=1`):** main thread
  98.5 % in GPU calls (92.1 / 83.5 s of 93.9 / 85.7 s; decode wait 1.1 s, writer wait 0.0 s). Each
  36-frame 4K call (`k = 24`, 2048 MB budget) split into **4 column tiles** (`w1056` / `w1152`, 41
  tile calls per 240 frames, +15 % overlap pixels and frame ring off): `search` 29.8 % (12.34 s),
  `degrain` 26.9 % (11.15 s), `blur` 18.5 % (7.64 s, old `blur.wgsl`), `final_yuv` 5.7 %,
  `forward_yuv` 5.1 %, GPU ProRes 4.1 % (plus tile read-back/re-upload overhead), `host_read` 3.3 %,
  `host_upload` 2.7 %, `pack` + `down` 3.9 %.

| Round | Change | 4K `fast` interleaved `old -> new` (fps) | Stage / secondary metric | Output | Result |
|---|---|---|---|---|---|
| 1 | `blur_win` / `blur4` on by default on Intel (`0x8086`) | 5.90/6.03 -> **6.45/6.66** (+9.9 %) | 4K blur 273.8 -> 100.3 (`blur_win`) -> **62.5 ms** (`blur4`, 4.4x) | bit-identical | **kept** (`5deac88`) |
| 2 | Drop search tried-vector list (`NSEEN=0`) on Intel (`0x8086`) | 6.06/6.43 -> **6.95/6.93** (+11.1 %) | 4K search L0 659.3 -> **495.2 ms** (-25 %); `climb.py` 1080p 0.0104, 4K 0.0108 s/MP | bit-identical | **kept** (`dd21a8f`) |
| 3 | CPU `prores_aw` default on integrated GPUs (`is_discrete()`) | 6.39/6.50 -> **8.75/8.75** (+35.8 %) | `light` 8.82 -> **13.02 fps** (+47.6 %); writer wait stays 0.0 s | bit-identical | **kept** (`6a14737`) |
| 4 | `GIGDENOISE_SEARCH_INT=1` & `GIGDENOISE_SEARCH_DOT4=1` | 8.80/8.08 -> 8.48/8.51 (`INT`), 8.67/8.27 (`INT+DOT4`) | Isolated 4K full search 492.9 -> 473.2 -> 422.7 ms (-14 %); `quality.py` +0.001 dB OK | MD5 differs | not kept (flat on `fast`; switches exist) |
| 5 | `degrain` `STRIP` sweep (0..64) & `degrain_px` (f32 / f16) | 9.65/9.24 -> 9.00/8.83 (`STRIP=64`, -5.6 %); **9.89/9.88** (`px f16`, +4.7 %) | 4K `degrain`: 307 -> 293 (`STRIP=64`), 290 (`px f32`), **228 ms** (`px f16`, -26 %); `quality.py` 0.000 dB | `STRIP` identical; `px f16` differs | `STRIP` rejected on 1056-px tiles; `px f16` opt-in for user decision |
| 6 | Search WG shape (`8x8`..`32x8`), `SEARCH_TILE=1`, `DIAG16=false`, `VEC_REF=true` | 9.01/8.33 -> 7.78/8.07 (`16x8`, -8.5 %) | Scene C: `16x8`/`8x16` 98.6 vs `8x8` 102.9 ms; `SEARCH_TILE=1` +31 % slower; `DIAG16=false` +8 % slower; `VEC_REF` flat | bit-identical | not kept (`8x8` stays) |
| 7 | `BATCH_FRAMES` (1/2/4/8), `ITAB2=1`, `COPY_THREADS` (1/2/4/8) | 9.43/8.72 (`batch=1`) -> 8.55/8.87 (`batch=2`) | 10 s screen: `ITAB2=1` 7.70 and `COPY_THREADS` 1/2/8 7.69-7.80 vs base 7.51-7.94 (within noise); `climb.py` 1080p 0.0103 vs 0.0106 | bit-identical | not kept |
| 8 | Linux HW decode (`qsv` / `vaapi`) | 8.88/8.33 -> 7.49/7.67 (`vaapi`, -12 %) | QSV failed (no MFX runtime, -9); VAAPI 481/481 frames bit-identical (`framemd5`), 4.4x less CPU & -700 MB RSS, decode-only 18.2 vs 11.0 s SW; `light` 11.75 -> 13.30 | bit-identical | not kept (reverted: shared SoC power/mem slowed `fast` GPU calls 52-56 -> 59-61 s) |
| 9 | Custom Intel `degrain.wgsl` (split light/strong loops: 40 -> 20 live floats; block-outer; WG dedup) | 8.82/8.49 -> 8.85/8.53 (+0.4 %, flat) | Synthetic `degrain`: scene C 67.0 -> **53.0 ms** (-21 %), scene A 73.5 -> **62.0 ms** (-16 %), 4K 300.9 -> **248.3 ms** (-17.5 %) | bit-identical (`0.00e+00`) | not kept (didn't carry into real clip wall time under CPU+GPU SoC power sharing) |
| 10 | Mac memory / 1-piece frame ring (`k=12, mem=4096`) + wide `STRIP=32` | 9.26/9.38/8.87/7.88 (8.85) -> 8.74/8.36 (planar `STRIP=0`); **9.52/11.14/9.35/11.23 (10.31, +16.5 %)** (`STRIP=32`); 10.63 (`STRIP=48`); 10.45/9.95/10.27 (`px f16`); 8.21 (`k=12, 2 GB`) | Host RSS **6.7 -> 5.3 GB (-1.4 GB)**; 10 s GPU profile 31.6 -> **25.8 s** (forward -46 %, upload -45 %, blur -58 %, degrain -34 %); `quality.py` 0.000 dB | untiled f32 (removes 4-tile seams) | wide-only `STRIP=32` (`P.w >= 2560`) **kept** (`5369bc6`); `k=12, mem=4096` opt-in for user decision |
| 11 | Vulkan zero-copy (`GIGDENOISE_IMPORT=1`, plus `v210` in-place import in `5369bc6`) | tiled 8.53/7.98 -> 5.85/7.69 (-18 %); ring 11.23/9.83 -> 9.41/8.65 (-14 %, extra 10.64/9.81) | **6/6** 20 s 4K runs (2,886 frames) stable, 0 failures; `climb.py` 1080p 0.0107 -> 0.0101, 4K 0.0119 -> 0.0219 s/MP | bit-identical | not kept as default (slower at 4K: userptr pin/unpin + uncached reads) |
| 12 | Custom `search.wgsl` skip duplicate predictors (`c == best`, `(0,0)`, `c2 == c1`) with `NSEEN=0` | tiled 8.96/8.18 -> 8.65/8.44 (flat); ring 10.72 -> 9.90 (-8 %) | Subgroup divergence on handheld motion outweighs skipped `sad()` calls | bit-identical | not kept |

Before and after on `annlui_C028_20s.mp4` (481 frames, 4K 10-bit 4:2:2 HEVC C-Log3, `prores-fast`),
starting commit `8a80f6e` vs final commit `5369bc6`, two interleaved runs each:

| preset | start `8a80f6e` (fps) | final `5369bc6` (fps) | gain | peak RSS (start -> final) | video stream |
|---|---|---|---|---|---|
| `full` | 4.75 / 4.72 (mean 4.74) | **7.05 / 7.08** (mean 7.07) | **+49 %** (1.49x) | 5.4 -> 6.6 GB | identical (`18b0927a...`) |
| `fast` | 5.61 / 5.90 (mean 5.76) | **8.59 / 9.20** (mean 8.90) | **+55 %** (1.55x) | 5.4 -> 6.7 GB | identical (`7073e240...`) |
| `medium` | 7.03 / 6.74 (mean 6.89) | **10.96 / 11.02** (mean 10.99) | **+60 %** (1.60x) | 5.3 -> 6.5 GB | identical (`1f2949f5...`) |
| `light` | 7.81 / 7.63 (mean 7.72) | **14.16 / 14.09** (mean 14.13) | **+83 %** (1.83x) | 5.3 -> 6.5 GB | identical (`e43313df...`) |

With opt-in `GIGDENOISE_CLIP_K=12 GIGDENOISE_MEM_MB=4096` (1-piece untiled f32 + frame ring + automatic
wide `STRIP=32`), `fast` reaches **9.35-11.23 fps (mean 10.31 fps, +79 % over interleaved start)**
while cutting peak RSS from 6.7 to 5.3 GB and eliminating 4-tile seams (`quality.py` 0.000 dB).
Both `tests/test_clip_noise.py` and `tests/test_denoise_clip.py` pass on `5369bc6`.

### Session 2 on the Intel Arc 130V laptop (2026-12-06, Rounds 13-21, synergies & quality-neutral stack)

Continued on `gemini/speed-arc` after a clean reboot, combining per-stage GPU profiling with theoretical
Xe2 hardware checks (register pressure / GRF occupancy, SIMD16/32 row coalescing, and coupled opt-in synergies).

| Round | Change | Stage / clip result | Output | Result |
|---|---|---|---|---|
| 13 | `search.wgsl` 64-bit `lum2` `cur_row` + incremental `L/M/R` alignment; peeled `nbr8` | Scene C: 102.2 vs 102.8 ms (flat); peeled 106.0 ms (slower) | bit-identical | not kept |
| 14 | `degrain.wgsl` workgroup SLM patch cache (`g_patch[144]`) | Scene C 65.7 -> 96.3 ms; real 4K `degrain` 11.47 -> 12.84 s; `fast` 8.90 -> 8.27 fps (-7 %) | bit-identical | not kept (L1/L2 beats SLM everywhere on Xe2) |
| 15 | ffmpeg decode/encode thread caps (`4/4`, `4/2`, `1/2`) | Peak RSS 6.65 -> 5.74 / 5.48 / 4.61 GB (-0.9 to -2.1 GB), but `fast` 9.49 -> 9.22 / 9.03 fps | bit-identical | not kept |
| 16 | Intel Xe2 wide workgroups (`forward_yuv`/`down` `32x4`, `blur4` `64x4`) + single-read `v210` | Real 4K `forward_yuv` 1.82 -> **1.59 s (-12.7 %)**, `down` 0.32 -> **0.28-0.31 s (-5 to -12 %)**; `blur4=(64,4)` won synthetic (63.5 -> 59.7 ms) but regressed tiled 4K (+17 % blur); single-read `v210` flat at `32x4` (0.949 -> 0.939 s) | bit-identical | `forward_yuv`/`down` `(32,4)` **kept** on Intel; `blur4` stays `(16,16)` |
| 17 | `degrain` register-pressure analysis + improved `degrain_px.wgsl` (prefix-sum `nk_light` split, `g_vec`/`g_wt` no `bitcast<f32>`, wide `STRIP`) | Combining `f16` with `degrain.wgsl`'s 4-block refs-outer loop regressed 4K `degrain` 231 -> 325 ms (+41 %, GRF spill/Large-GRF cliff). Improved `degrain_px.wgsl`: synthetic 4K 305.8 -> **223.9 ms (-26.8 %, vs 232.1 stock `degrain_px`)**, real 4K `degrain` 8.50 -> **5.85 s (-31.2 %)** (`4.62 s` 1-piece). Planar blocks-outer won synthetic (305.8 -> 270.4 ms) but lost on real 4K (8.33 -> 8.80 s) | `degrain_px`: `quality.py` 0.000 dB, real 4K PSNR 76.41 dB | improved `degrain_px.wgsl` **kept** (stays opt-in on Intel via `GIGDENOISE_DEGRAIN=px`) |
| 18-19 | `SEARCH_INT=1` + `DOT4=1` + `WG_search=32x4` synergy; `nbr8` single-unpack; `final_yuv 16x4` | Isolated 4K `search` L0: 492.2 -> 414.6 (`INT+DOT4`) -> **392.5 ms (`32x4`, -20 %)**, coarse 18.4 -> **12.5 ms (-32 %)**; real 10 s 1-piece `search_w3840` 7.30 -> **6.85 s (-6.2 %)**; `final_yuv 16x4` slower (1.62 -> 1.79 s); `nbr8` single-unpack regressed real 4K | `SEARCH_INT+DOT4`: `quality.py` +0.001 / 0.000 / 0.000 dB OK | Intel `SEARCH_INT=1` now auto-enables `dot4` + `(32,4)` WG (stays opt-in on Intel) |
| 20 | Bit-identical `pl12` (`vec2<f32>` packed U/V chroma, 2 buffers, exact 12 B/px) | Synthetic 4K `degrain` 302.0 -> 324.1 ms (+7.3 % slower); real 10 s 4K `degrain` 8.36 vs 8.37 s (flat) | bit-identical (`0.00e+00`) | not kept (reverted) |
| 21 | Confirmation: bit-identical default (`climb.py` 0.00e+00, 1080p 0.0103 / 4K 0.0110 s/MP, MD5 `7073e240...`, both tests pass) + full unprofiled 20 s 4-preset benchmark of opt-in quality-neutral stack | See table below | `quality.py` +0.001 / 0.000 / 0.000 dB OK | **kept** |

Full unprofiled 20 s 4-preset benchmark on `annlui_C028_20s.mp4` (`prores-fast`) stacking the three
quality-neutral opt-in switches (`GIGDENOISE_SEARCH_INT=1 GIGDENOISE_DEGRAIN=px GIGDENOISE_CLIP_K=12 GIGDENOISE_MEM_MB=4096` —
note `SEARCH_INT=1` on Intel now automatically uses `dot4` + `32x4` search WG, and `DEGRAIN=px` uses
the prefix-sum `f16` `degrain_px.wgsl` + wide `STRIP=32`), two runs each:

| preset | start `8a80f6e` (fps) | bit-identical default (fps) | opt-in 1-piece quality-neutral (fps) | gain vs start | peak RSS |
|---|---|---|---|---|---|
| `full` | 4.74 | 7.07 (+49 %) | **10.34 / 9.89** (mean **10.12**) | **+114 % (2.14x)** | 5.3 GB (-1.3 GB) |
| `fast` | 5.76 | 8.90 (+55 %) | **14.03 / 12.49** (mean **13.26**) | **+130 % (2.30x)** | 5.1-5.4 GB (-1.4 GB) |
| `medium` | 6.89 | 10.99 (+60 %) | **13.38 / 14.06** (mean **13.72**) | **+99 % (1.99x)** | 5.1 GB (-1.4 GB) |
| `light` | 7.72 | 14.13 (+83 %) | **15.00 / 16.67** (mean **15.84**) | **+105 % (2.05x)** | 5.0 GB (-1.5 GB) |

(Even kept tiled without `CLIP_K=12`, `GIGDENOISE_SEARCH_INT=1 GIGDENOISE_DEGRAIN=px` reached **10.52 / 9.22, mean 9.87 fps** at `fast`.)
Both `tests/test_clip_noise.py` and `tests/test_denoise_clip.py` pass on `21978f9`.

**User-approved Intel defaults enabled (2026-12-06):** With user approval ("quality neutral wins are
good wins"), all three quality-neutral wins are now ON by default on Intel (`gpu/src/lib.rs`,
`lab/denoisers.py`, `denoise_clip.py`, `tests/test_denoise_clip.py`): `planes_px` + `half_px` on
Intel `0x8086`, `search_int` + `dot4` + `32x4` search WG on Intel `0x8086`, `_gpu_mem_mb` ~27 % RAM
(~4.2 GB on 16 GB Linux), and `k = 12` at 4K on integrated GPUs (`not is_discrete()`). Out-of-the-box
(zero env vars) verification: `_gpu_tiles` plans 1 piece at 4K (`24x2160x3840`), `quality.py --vs base`
passes (`A +0.001/+0.001 dB, B 0/0, C 0/0`), `climb.py` 1080p **0.0091 s/MP** (53 fps, down from
0.0134 at `8a80f6e`), 20 s real 4K clip out of the box (2 runs each, matching the opt-in MD5s
exactly): `full` **9.75 / 9.39 fps**, `fast` **9.97 / 12.20 fps** (up to **14.03 fps** with low swap),
`medium` **14.30 / 14.30 fps**, `light` **15.41 / 17.92 fps**, peak RSS **5.06–5.35 GB**; both tests
pass `OK`.

### Session 3 on the Intel Arc 130V laptop (2026-12-06, Rounds 22-26 & preset restructure)

Quality-neutral algorithmic and data-layout wins (`quality.py --vs base` guard held) + preset restructure:

| Round | Change | Result | Quality | Kept |
|---|---|---|---|---|
| 22 | Alternating 2:1 row-subsampled 16x16 search (`(bx ^ by ^ pair_d ^ pair_side) & 1`, complementary 8-row exact final SAD, halved diamond range for chained `d >= 3`, `GIGDENOISE_SUB_SEARCH=1`) | 4K search L0 384 -> **166.5 ms (2.3x)**; interleaved 20 s 4K `fast` 10.96 -> **12.41 fps (+13.2 %)**, `full` 9.41 -> **11.42 fps (+21.4 %)**; 1080p clip test 28.4 -> **33.9 fps** | `quality.py`: **A +0.263/+0.278**, B -0.008/-0.012, C -0.007/-0.008 dB **OK**; even/odd flat-noise ratio 0.991 (4 % lower noise than base); 1-px horiz 44.32 vs 44.15 dB; real 4K PSNR 62.5 dB / SSIM 0.9995 | **kept** (`40a0969`) |
| 23 | Packed `f16` strong+light (`GIGDENOISE_SL_HALF=1`, 16 B/px `vec4<u32>` + `f32` light Y for blur) + CPU-baked `di_decode` in `inv_tab` (`GIGDENOISE_BAKE_DI=1`) | Real 4K `final_yuv` 1.931 -> 1.764 (`SL_HALF`) -> **1.597 s (-17.3 %)**; `degrain` 5.271 -> **4.999 s (-5.2 %)** | `quality.py`: 0.000 dB change; real 4K PSNR 72.53 dB | **kept** (`9d6aa09`) |
| 24A | Intel `degrain_px_shared.wgsl` (`f16` packed + refs-outer 4-block sample sharing + prefix-sum `nk_light` split dropping 20 live registers) | 4K synthetic `degrain` 231.5 -> **198.6 ms (-14.2 %)**; real 4K `degrain` 5.108 -> **4.281 s (-16.2 %)**; interleaved 20 s `fast` 13.85 -> **14.26 fps** (peak **14.96 fps**); `climb.py` 1080p **0.0060 s/MP (80.5 fps)**, 4K min **0.0080 s/MP** | `quality.py`: 0.000 dB change | **kept** (`9d6aa09`) |
| 24B | Half-resolution `energy_sigma` blur via separate `down` pass | `blur` 1.132 -> 0.877 s (-0.255 s), but extra 4K `down` dispatch added +0.276 s | `quality.py`: -0.004 dB B, -0.002 dB C | not kept (reverted) |
| 25 | Symmetric frame-pair search (`GIGDENOISE_SYM_SEARCH=1`): search only forward pairs `(t, t+d)` with `FrameStore` forward-MV caching (72 vs 144 full searches) + dedicated single-dispatch `search_rev.wgsl` (fused 2-candidate 16-row SAD scoring inverse-warped `-f1` and `-f0`/`(0,0)`) | Real 4K `search_w3840` 4.14 -> **2.05 s (-50.6 %)**, `search_rev` **0.85 s**, total search 4.33 -> **3.00 s (-30.6 %)**; interleaved 20 s `strong` 14.03 -> **14.96 fps** (+6.6 % overall, +10.2 % warm, peak **15.57 fps**); `climb.py` 1080p **0.0057 s/MP** (min **0.0055** = 87.7 fps) | `quality.py` (`strong`): **A +0.476/+0.448, B -0.003/-0.032, C -0.008/-0.020 dB OK** (beat `SYM=0` on all 3 scenes); real 4K PSNR 60.08 dB, identical dark/mid MAD 0.6630, lower temporal diff std 6.716 vs 6.771; 0-code chunk diff | **kept** (`a067733`) |
| 26A | 4-byte 11-10-11 fixed-point `u32` `planes` (`PACK32`) | Isolated 4K `degrain` only -1 % min (198.0 -> 196.2 ms; unpack ALU offset bandwidth) | `quality.py`: within 0.003 dB, but out-of-gamut random YUV clipped (max 44 codes on `averaging off`) | not kept (reverted) |
| 26B+C | Fused `blur4y(hp=true)` 2x2 downsample + variance-matched half-res `energy_sigma` + nearest-neighbor `energy_at` (`GIGDENOISE_HALF_ENERGY=1`) + bit-identical 1-frame `lum0`/`pyr` per-frame streaming (`GIGDENOISE_ONE_LUM=1`, frees **~1.06 GB** `FrameStore` VRAM) | Isolated 4K `blur` 52.6 -> **31.7 ms (-39.7 %)**; real 4K `blur` 1.28 -> **0.67 s (-47 %)**; 3 balanced 20 s `strong` pairs 14.66 -> **15.45 fps** (peak **17.69 fps**, GPU 31.0 -> **29.2 s**); `climb.py` 1080p **0.0054 s/MP** (min **0.0052** = **92.7 fps**), 4K **0.0118 s/MP** (min **0.0098**); +0.9–1.6 GB more free RAM | `quality.py` (`strong`): **A +0.476/+0.448, B 0.000/-0.029, C -0.008/-0.018 dB OK**; default: **A +0.415/+0.390, B +0.005/-0.022, C +0.001/-0.007 dB OK**; `one_lum` bit-identical MD5; 0-code chunk diff | **kept** (`1839051`) |

**Preset restructure (`85e5aa8`) & Final 3-preset 20 s real 4K results (`1839051`, out-of-the-box, zero env vars, `annlui_C028_20s.mp4`, 481 frames):**
Replaced `full` + `fast` with **`strong`** (`tr=6, search_range=2, polish=False`, default), **`medium`** (`tr=4`), **`light`** (`tr=3`), and **`auto`** (picks `light`/`medium`/`strong`). Every tier holds constant detail preservation and trades off denoising strength against speed:

| preset | start `8a80f6e` (fps) | final `1839051` (fps, warm → cool) | speedup vs start | peak RSS |
|---|---|---|---|---|
| `strong` (default) | 4.67 (`full`) / 5.37 (`fast`) | **13.5–17.7 fps** (cool **16.1–17.7**, mean **15.5**) | **2.9–3.3×** vs `fast` (**3.3–3.8×** vs `full`) | 5.1–5.3 GB |
| `medium` | 6.72 | **15.6–18.3 fps** (mean **16.9**) | **2.5–2.7×** | 5.0–5.1 GB |
| `light` | 7.91 | **15.6–20.8 fps** (cool **20.8**) | **2.0–2.6×** | 5.0–5.1 GB |

`climb.py` on `1839051`: **1080p `0.0054 s/MP` (min `0.0052` = 92.7 fps, 2.5× start and faster than desktop RTX 2070 SUPER's `0.0058`)**, **4K `0.0118 s/MP` (min `0.0098`)**. Both `tests/test_clip_noise.py` and `tests/test_denoise_clip.py` pass `OK` (0-code chunk diff across `v210`, `planar`, `medium`, `auto`, `--edl`; 1080p clip test **36.9 fps**).

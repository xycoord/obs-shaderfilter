// GPU version of the round-5 denoiser (see ../../rust/src/lib.rs for the CPU reference).
// Images are planar f32 storage buffers; coordinates are clamped at the edges.
struct Params {
    w: u32, h: u32, t: u32, tr: u32,
    light_tr: u32, nbx: u32, nby: u32, npairs: u32,
    wl: u32, hl: u32, nbxl: u32, nbyl: u32,
    bsl: u32, offl: u32, range: u32, has_coarse: u32,
    wc: u32, hc: u32, nbxc: u32, nbyc: u32,
    radius: u32, axis: u32, pad1: u32, pad2: u32,
    th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32,
    fwd_lo: f32, fwd_step: f32, fwd_n: u32, inv_n: u32,
    inv_lo: vec4<f32>,
    inv_step: vec4<f32>,
    // input element (word) offset and strides; output offset and strides; crop start and size
    in_off: u32, in_st: u32, in_sy: u32, in_sx: u32,
    out_off: u32, out_st: u32, out_sy: u32, out_sx: u32,
    ct: u32, cy: u32, cx: u32, ot: u32,
    oh: u32, ow: u32, pad3: u32, pad4: u32,
};
@group(0) @binding(0) var<uniform> P: Params;

// The search's 8-bit brightness levels (pack.wgsl) carry LPAD pixels (LPADW words) of repeated
// edge pixels on every side, so blocks and candidates near or past the edge read whole words
// with no clamping. A row is an even number of words (so the search can read it in pairs), which
// adds a word of padding on the right when needed. Must match lib.rs.
const LPAD: i32 = 64;
const LPADW: i32 = 16;
fn lum_w4p() -> u32 { return ((P.wl + 3u) / 4u + 2u * u32(LPADW) + 1u) & ~1u; }
fn lum_hp() -> u32 { return P.hl + 2u * u32(LPAD); }
// Word index of the word holding pixel column 4*x4 (x4 may be negative, down to -LPADW) of row y
// (down to -LPAD) of frame f.
fn lum_at(f: u32, x4: i32, y: i32) -> u32 { return (f * lum_hp() + u32(y + LPAD)) * lum_w4p() + u32(x4 + LPADW); }

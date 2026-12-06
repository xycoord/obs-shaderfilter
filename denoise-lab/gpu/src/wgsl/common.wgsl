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
    // first frame held in the per-batch buffers (strong, light, blur temporaries, energy), and the
    // first output frame held in the output buffer (0 when it holds them all); the frame ring's
    // size (pad5, 0 = no ring) and the slot of the call's frame 0 (pad6), see slot()
    lt0: u32, lo0: u32, pad5: u32, pad6: u32,
};
@group(0) @binding(0) var<uniform> P: Params;

// Where frame f of a call is held in the per-frame buffers (colour planes, brightness pyramid,
// packed brightness). In a stream (lib.rs) they are a ring of P.pad5 frames kept between calls, so
// the frames one call shares with the next aren't uploaded and transformed again. (f and P.pad6 are
// both below P.pad5, and both 0 with no ring.) Shaders map a frame once, not on every read: a
// mapping on every read made the search and averaging several per cent slower.
fn slot(f: u32) -> u32 {
    let s = f + P.pad6;
    return select(s, s - P.pad5, P.pad5 > 0u && s >= P.pad5);
}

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
// (f is the frame's slot: see slot() below; the search maps its two frames once.)
fn lum_at(f: u32, x4: i32, y: i32) -> u32 { return (f * lum_hp() + u32(y + LPAD)) * lum_w4p() + u32(x4 + LPADW); }

// Camera colour <-> working space, for denoising camera files directly (forward.wgsl and
// final.wgsl, when P.pad2 == 1): Canon C-Log3 / Cinema Gamut (the normalised signal the lab's
// decoder produces) <-> DaVinci Wide Gamut / DaVinci Intermediate. Same published formulas as
// lab/colour_pipeline.py (clog3cg_to_dwgdi, dwgdi_to_clog3cg), in f32.
const LOG2_10: f32 = 3.321928094887362;
fn clog3_decode(v: f32) -> f32 {
    var x: f32;
    if (v < 0.097465473) { x = -(exp2((0.12783901 - v) / 0.36726845 * LOG2_10) - 1.0) / 14.98325; }
    else if (v <= 0.15277891) { x = (v - 0.12512219) / 1.9754798; }
    else { x = (exp2((v - 0.12240537) / 0.36726845 * LOG2_10) - 1.0) / 14.98325; }
    return x * 0.9;
}
fn clog3_encode(lin: f32) -> f32 {
    let x = lin / 0.9;
    if (x < -0.014) { return -0.36726845 * log2(max(-x * 14.98325 + 1.0, 1e-12)) / LOG2_10 + 0.12783901; }
    if (x <= 0.014) { return 1.9754798 * x + 0.12512219; }
    return 0.36726845 * log2(max(x * 14.98325 + 1.0, 1e-12)) / LOG2_10 + 0.12240537;
}
fn di_encode(x: f32) -> f32 {
    if (x <= 0.00262409) { return x * 10.44426855; }
    return 0.07329248 * (log2(max(x + 0.0075, 1e-12)) + 7.0);
}
fn di_decode(v: f32) -> f32 {
    if (v <= 0.02740668) { return v / 10.44426855; }
    return exp2(v / 0.07329248 - 7.0) - 0.0075;
}
fn clog3cg_to_dwgdi(c: vec3<f32>) -> vec3<f32> {
    let l = vec3(clog3_decode(c.x), clog3_decode(c.y), clog3_decode(c.z));
    let m = vec3(dot(vec3(1.0138952138, -0.0133436679, -0.0005515459), l),
                 dot(vec3(-0.0076472956, 0.9866417925, 0.0210055031), l),
                 dot(vec3(0.0675813186, -0.0767385525, 1.0091572339), l));
    return vec3(di_encode(m.x), di_encode(m.y), di_encode(m.z));
}
fn dwglin_to_clog3cg(l: vec3<f32>) -> vec3<f32> {
    let m = vec3(dot(vec3(0.9863785908, 0.0133604083, 0.0002610009), l),
                 dot(vec3(0.0090369483, 1.0120232721, -0.0210602204), l),
                 dot(vec3(-0.0653686871, 0.0760617715, 0.9893069156), l));
    return vec3(clog3_encode(m.x), clog3_encode(m.y), clog3_encode(m.z));
}
fn dwgdi_to_clog3cg(d: vec3<f32>) -> vec3<f32> {
    return dwglin_to_clog3cg(vec3(di_decode(d.x), di_decode(d.y), di_decode(d.z)));
}

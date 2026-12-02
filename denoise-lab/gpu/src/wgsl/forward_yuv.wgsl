// forward.wgsl for 10-bit 4:2:2 Y'CbCr input (camera files): one frame of the tile, as u16 values
// two to a word: Y [h][w], then U [h][w/2], then V [h][w/2]. Converted to RGB as yuv422_to_rgb in
// lib.rs does on the CPU (BT.709; chroma co-sited with even pixels, odd pixels take the mean of
// their two neighbours), then as forward.wgsl. P.pad2 bits: 1 camera colour (C-Log3 / Cinema Gamut
// in, see common.wgsl), 4 full-range input (0..1023; else legal range).
@group(0) @binding(1) var<storage, read> src: array<u32>;
@group(0) @binding(2) var<storage, read> tab: array<f32>;          // [3][fwd_n]
@group(0) @binding(3) var<storage, read> mat: array<f32>;          // [3][3]
// The planes as forward.wgsl stores them: plane 0 in lum0, 1 in planes, 2 in pl2, each [T][H][W]
// (or with PLANES_PX all three in planes, [T][H][W][4]).
@group(0) @binding(4) var<storage, read_write> planes: array<f32>;
const PLANES_PX: bool = false;
@group(0) @binding(5) var<storage, read_write> lum0: array<f32>;   // [T][H][W]
@group(0) @binding(6) var<storage, read_write> pl2: array<f32>;    // [T][H][W]

const KR: f32 = 0.2126;
const KB: f32 = 0.0722;

fn u16at(i: u32) -> f32 {
    return f32((src[i / 2u] >> ((i & 1u) * 16u)) & 0xffffu);
}

// v210 (P.pad2 bit 8): each row is groups of 6 pixels in four words, 10 bits a sample:
//   w0 = Cb0 | Y0 << 10 | Cr0 << 20,  w1 = Y1 | Cb1 << 10 | Y2 << 20,
//   w2 = Cr1 | Y3 << 10 | Cb2 << 20,  w3 = Y4 | Cr2 << 10 | Y5 << 20,
// pixels 2c and 2c + 1 sharing Cb_c and Cr_c. Rows are P.in_sy words; the tile starts P.in_off
// pixels into the first group (an even number, so its chroma pairs line up with the groups').
// Word and shift (in tens of bits) of each sample, two bits per entry, indexed by position:
const VY_W = 3988u;  // Y0..Y5 in words 0, 1, 1, 2, 3, 3
const VY_S = 2145u;  // shifts 1, 0, 2, 1, 0, 2
const VB_W = 36u;    // Cb0..Cb2 in words 0, 1, 2
const VB_S = 36u;    // shifts 0, 1, 2
const VR_W = 56u;    // Cr0..Cr2 in words 0, 2, 3
const VR_S = 18u;    // shifts 2, 0, 1
fn v210(y: u32, g: u32, wt: u32, st: u32, i: u32) -> f32 {
    let wd = src[y * P.in_sy + g * 4u + ((wt >> (2u * i)) & 3u)];
    return f32((wd >> (10u * ((st >> (2u * i)) & 3u))) & 0x3ffu);
}
fn y_at(x: u32, y: u32) -> f32 {
    if ((P.pad2 & 8u) == 0u) { return u16at(y * P.w + x); }
    let xx = x + P.in_off;
    return v210(y, xx / 6u, VY_W, VY_S, xx % 6u);
}
// Chroma pair k of row y (tile-relative): (Cb, Cr).
fn c_at(k: u32, y: u32) -> vec2<f32> {
    let w2 = (P.w + 1u) / 2u;
    if ((P.pad2 & 8u) == 0u) {
        let ui = P.w * P.h + y * w2 + k;      // U sample k of row y; V is h * w2 further on
        return vec2(u16at(ui), u16at(ui + P.h * w2));
    }
    let kk = k + P.in_off / 2u;
    return vec2(v210(y, kk / 3u, VB_W, VB_S, kk % 3u), v210(y, kk / 3u, VR_W, VR_S, kk % 3u));
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let x = id.x; let y = id.y; let t = id.z + P.pad3;  // pad3: first frame of this batch
    if (x >= P.w || y >= P.h || t >= P.t) { return; }
    let pix = (slot(t) * P.h + y) * P.w + x;   // its place in the frame store (see slot())
    let w2 = (P.w + 1u) / 2u;
    let k = x / 2u;
    var c = c_at(k, y);
    if ((x & 1u) == 1u && k + 1u < w2) {
        c = 0.5 * (c + c_at(k + 1u, y));
    }
    let cb = c.x; let cr = c.y;
    var yo = 64.0; var ys = 1.0 / 876.0; var cs = 1.0 / 896.0;
    if ((P.pad2 & 4u) != 0u) { yo = 0.0; ys = 1.0 / 1023.0; cs = 1.0 / 1023.0; }
    let yy = (y_at(x, y) - yo) * ys;
    let pb = (cb - 512.0) * cs;
    let pr = (cr - 512.0) * cs;
    let rr = yy + 2.0 * (1.0 - KR) * pr;
    let bb = yy + 2.0 * (1.0 - KB) * pb;
    let gg = (yy - KR * rr - KB * bb) / (1.0 - KR - KB);
    var rgb = vec3(rr, gg, bb);
    if ((P.pad2 & 1u) != 0u) { rgb = clog3cg_to_dwgdi(rgb); }   // camera C-Log3 / Cinema Gamut in
    var v: array<f32, 3>;
    for (var c = 0u; c < 3u; c++) {
        let f = clamp((rgb[c] - P.fwd_lo) / P.fwd_step, 0.0, f32(P.fwd_n - 1u) - 1e-3);
        let i = u32(f);
        let a = f - f32(i);
        v[c] = tab[c * P.fwd_n + i] * (1.0 - a) + tab[c * P.fwd_n + i + 1u] * a;
    }
    for (var p = 0u; p < 3u; p++) {
        let z = mat[p * 3u] * v[0] + mat[p * 3u + 1u] * v[1] + mat[p * 3u + 2u] * v[2];
        if (PLANES_PX) { planes[pix * 4u + p] = z; if (p == 0u) { lum0[pix] = z; } }
        else if (p == 0u) { lum0[pix] = z; } else if (p == 1u) { planes[pix] = z; } else { pl2[pix] = z; }
    }
}

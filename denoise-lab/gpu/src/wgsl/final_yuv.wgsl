// final.wgsl for 10-bit 4:2:2 Y'CbCr output (editing codecs): the same mix and inverse per pixel,
// then BT.709 legal-range Y'CbCr as rgb_to_yuv422 in lib.rs does on the CPU (chroma filtered
// [1, 2, 1] / 4 around each even pixel). One thread makes four output pixels, so it writes whole
// words: Y two to a word, U and V one word each. Per frame of the output buffer: Y [oh][ow], then
// U [oh][ow/2], then V [oh][ow/2], u16 two to a word; needs ow and the crop's x to be multiples of 4.
@group(0) @binding(1) var<storage, read> strong: array<f32>;
@group(0) @binding(2) var<storage, read> light: array<f32>;
@group(0) @binding(3) var<storage, read> energy: array<f32>;  // [T][H][W]
@group(0) @binding(4) var<storage, read> imat: array<f32>;    // [3][3]
@group(0) @binding(5) var<storage, read> itab: array<f32>;    // [3][inv_n]
// Entries j and j + 1 of the inverse table. On Metal lib.rs binds the table as pairs instead
// (array<vec2<f32>>, entry j's pair at j), so each look-up is one 8-byte read rather than two.
fn inv_pair(j: u32) -> vec2<f32> { return vec2(itab[j], itab[j + 1u]); }
@group(0) @binding(6) var<storage, read_write> dst: array<u32>;

const KR: f32 = 0.2126;
const KB: f32 = 0.0722;

// Inverse table look-up for plane c (linear between entries).
fn inv_at(c: u32, yv: f32) -> f32 {
    let f = clamp((yv - P.inv_lo[c]) / P.inv_step[c], 0.0, f32(P.inv_n - 1u) - 1e-3);
    let i = u32(f);
    let a = f - f32(i);
    let e = inv_pair(c * P.inv_n + i);
    return e.x * (1.0 - a) + e.y * a;
}

fn energy_at(tl: u32, y: u32, x: u32) -> f32 {
    if ((P.pad2 & 32u) == 0u) { return energy[(tl * P.h + y) * P.w + x]; }
    return energy[(tl * (P.h >> 1u) + (y >> 1u)) * (P.w >> 1u) + (x >> 1u)];
}

// The denoised RGB of tile pixel (x, y) of the per-batch frame tl, as final.wgsl makes it. Written
// out plane by plane: arrays indexed in loops were kept in slow per-thread memory on an M1 Pro.
fn rgb_at(tl: u32, y: u32, x: u32) -> vec3<f32> {
    let pix = (tl * P.h + y) * P.w + x;
    let mk = clamp((energy_at(tl, y, x) - P.tex_lo) / (P.tex_hi - P.tex_lo), 0.0, 1.0);
    let ps = P.h * P.w;
    let o0 = ((tl * 3u) * P.h + y) * P.w + x;
    let s0 = strong[o0]; let s1 = strong[o0 + ps]; let s2 = strong[o0 + 2u * ps];
    let z0 = s0 + mk * (light[o0] - s0);
    let z1 = s1 + mk * (light[o0 + ps] - s1);
    let z2 = s2 + mk * (light[o0 + 2u * ps] - s2);
    var res = vec3(inv_at(0u, imat[0] * z0 + imat[1] * z1 + imat[2] * z2),
                   inv_at(1u, imat[3] * z0 + imat[4] * z1 + imat[5] * z2),
                   inv_at(2u, imat[6] * z0 + imat[7] * z1 + imat[8] * z2));
    if ((P.pad2 & 16u) != 0u) { res = dwglin_to_clog3cg(res); } // inv_tab already has di_decode baked in
    else if ((P.pad2 & 1u) != 0u) { res = dwgdi_to_clog3cg(res); }   // back to camera C-Log3 / Cinema Gamut
    return res;
}

fn q(v: f32) -> u32 { return u32(clamp(floor(v + 0.5), 0.0, 1023.0)); }

// The 8 threads of a workgroup row write 32 output pixels next to each other and need pixels
// x0 - 1 .. x0 + 4 each, so the row's 34 pixels are converted once into workgroup memory (as luma,
// Pb, Pr) instead of 48 times by the threads that share them. The same sums, so the same output.
var<workgroup> g_c: array<vec3<f32>, 272>;   // [8 rows][34 pixels]

fn conv(tl: u32, y: u32, xi: i32) -> vec3<f32> {
    let x = u32(clamp(xi, 0, i32(P.w) - 1));
    let c = rgb_at(tl, y, x);
    let l = KR * c.x + (1.0 - KR - KB) * c.y + KB * c.z;
    return vec3(l, (c.z - l) / (2.0 * (1.0 - KB)), (c.x - l) / (2.0 * (1.0 - KR)));
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_id) lid: vec3<u32>) {
    let ox = id.x * 4u;
    let oz = id.z + P.pad3;  // output frame; pad3: first output frame of this batch
    if (oz >= P.ot) { return; }   // the same for the whole workgroup
    let t = oz + P.ct;
    let tl = t - P.lt0;
    let y = min(id.y, P.oh - 1u) + P.cy;   // rows past the end still help with the barrier
    let x0 = i32(ox + P.cx);
    let r = lid.y * 34u + lid.x * 4u;      // this thread's x0 - 1 is g_c[r]
    g_c[r + 1u] = conv(tl, y, x0);
    g_c[r + 2u] = conv(tl, y, x0 + 1);
    g_c[r + 3u] = conv(tl, y, x0 + 2);
    g_c[r + 4u] = conv(tl, y, x0 + 3);
    if (lid.x == 0u) { g_c[r] = conv(tl, y, x0 - 1); }
    if (lid.x == 7u) { g_c[r + 5u] = conv(tl, y, x0 + 4); }
    workgroupBarrier();
    if (ox >= P.ow || id.y >= P.oh) { return; }
    // (luma, Pb, Pr) of pixels x0 - 1 .. x0 + 4
    let c0 = g_c[r]; let c1 = g_c[r + 1u]; let c2 = g_c[r + 2u];
    let c3 = g_c[r + 3u]; let c4 = g_c[r + 4u];
    let u0 = q(512.0 + 896.0 * 0.25 * (c0.y + 2.0 * c1.y + c2.y));
    let u1 = q(512.0 + 896.0 * 0.25 * (c2.y + 2.0 * c3.y + c4.y));
    let v0 = q(512.0 + 896.0 * 0.25 * (c0.z + 2.0 * c1.z + c2.z));
    let v1 = q(512.0 + 896.0 * 0.25 * (c2.z + 2.0 * c3.z + c4.z));
    let n = P.oh * P.ow;                         // Y samples per frame
    let fo = (oz - P.lo0) * n;                   // words per frame = n (Y n/2, U n/4, V n/4)
    let yw = fo + (id.y * P.ow + ox) / 2u;
    dst[yw] = q(64.0 + 876.0 * c1.x) | (q(64.0 + 876.0 * c2.x) << 16u);
    dst[yw + 1u] = q(64.0 + 876.0 * c3.x) | (q(64.0 + 876.0 * c4.x) << 16u);
    let cw = (id.y * (P.ow / 2u) + ox / 2u) / 2u;
    dst[fo + n / 2u + cw] = u0 | (u1 << 16u);
    dst[fo + n / 2u + n / 4u + cw] = v0 | (v1 << 16u);
}

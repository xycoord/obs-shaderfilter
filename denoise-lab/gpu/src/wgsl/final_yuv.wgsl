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
@group(0) @binding(6) var<storage, read_write> dst: array<u32>;

const KR: f32 = 0.2126;
const KB: f32 = 0.0722;

// The denoised RGB of tile pixel (x, y) of the per-batch frame tl, as final.wgsl makes it.
fn rgb_at(tl: u32, y: u32, x: u32) -> vec3<f32> {
    let pix = (tl * P.h + y) * P.w + x;
    let mk = clamp((energy[pix] - P.tex_lo) / (P.tex_hi - P.tex_lo), 0.0, 1.0);
    var z: array<f32, 3>;
    for (var p = 0u; p < 3u; p++) {
        let o = ((tl * 3u + p) * P.h + y) * P.w + x;
        z[p] = strong[o] + mk * (light[o] - strong[o]);
    }
    var res: vec3<f32>;
    for (var c = 0u; c < 3u; c++) {
        let yv = imat[c * 3u] * z[0] + imat[c * 3u + 1u] * z[1] + imat[c * 3u + 2u] * z[2];
        let f = clamp((yv - P.inv_lo[c]) / P.inv_step[c], 0.0, f32(P.inv_n - 1u) - 1e-3);
        let i = u32(f);
        let a = f - f32(i);
        res[c] = itab[c * P.inv_n + i] * (1.0 - a) + itab[c * P.inv_n + i + 1u] * a;
    }
    if ((P.pad2 & 1u) != 0u) { res = dwgdi_to_clog3cg(res); }   // back to camera C-Log3 / Cinema Gamut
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
    for (var j = 1u; j <= 4u; j++) { g_c[r + j] = conv(tl, y, x0 + i32(j) - 1); }
    if (lid.x == 0u) { g_c[r] = conv(tl, y, x0 - 1); }
    if (lid.x == 7u) { g_c[r + 5u] = conv(tl, y, x0 + 4); }
    workgroupBarrier();
    if (ox >= P.ow || id.y >= P.oh) { return; }
    var yy: array<f32, 4>;
    var pb: array<f32, 6>;
    var pr: array<f32, 6>;
    for (var j = 0u; j < 6u; j++) {
        let c = g_c[r + j];
        if (j >= 1u && j <= 4u) { yy[j - 1u] = c.x; }
        pb[j] = c.y;
        pr[j] = c.z;
    }
    let u0 = q(512.0 + 896.0 * 0.25 * (pb[0] + 2.0 * pb[1] + pb[2]));
    let u1 = q(512.0 + 896.0 * 0.25 * (pb[2] + 2.0 * pb[3] + pb[4]));
    let v0 = q(512.0 + 896.0 * 0.25 * (pr[0] + 2.0 * pr[1] + pr[2]));
    let v1 = q(512.0 + 896.0 * 0.25 * (pr[2] + 2.0 * pr[3] + pr[4]));
    let n = P.oh * P.ow;                         // Y samples per frame
    let fo = (oz - P.lo0) * n;                   // words per frame = n (Y n/2, U n/4, V n/4)
    let yw = fo + (id.y * P.ow + ox) / 2u;
    dst[yw] = q(64.0 + 876.0 * yy[0]) | (q(64.0 + 876.0 * yy[1]) << 16u);
    dst[yw + 1u] = q(64.0 + 876.0 * yy[2]) | (q(64.0 + 876.0 * yy[3]) << 16u);
    let cw = (id.y * (P.ow / 2u) + ox / 2u) / 2u;
    dst[fo + n / 2u + cw] = u0 | (u1 << 16u);
    dst[fo + n / 2u + n / 4u + cw] = v0 | (v1 << 16u);
}

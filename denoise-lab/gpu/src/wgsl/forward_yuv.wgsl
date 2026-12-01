// forward.wgsl for 10-bit 4:2:2 Y'CbCr input (camera files): one frame of the tile, as u16 values
// two to a word: Y [h][w], then U [h][w/2], then V [h][w/2]. Converted to RGB as yuv422_to_rgb in
// lib.rs does on the CPU (BT.709; chroma co-sited with even pixels, odd pixels take the mean of
// their two neighbours), then as forward.wgsl. P.pad2 bits: 1 camera colour (C-Log3 / Cinema Gamut
// in, see common.wgsl), 4 full-range input (0..1023; else legal range).
@group(0) @binding(1) var<storage, read> src: array<u32>;
@group(0) @binding(2) var<storage, read> tab: array<f32>;          // [3][fwd_n]
@group(0) @binding(3) var<storage, read> mat: array<f32>;          // [3][3]
@group(0) @binding(4) var<storage, read_write> planes: array<f32>; // [T][3][H][W], or [T][H][W][4] with PLANES_PX
const PLANES_PX: bool = false;
@group(0) @binding(5) var<storage, read_write> lum0: array<f32>;   // [T][H][W]

const KR: f32 = 0.2126;
const KB: f32 = 0.0722;

fn u16at(i: u32) -> f32 {
    return f32((src[i / 2u] >> ((i & 1u) * 16u)) & 0xffffu);
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let x = id.x; let y = id.y; let t = id.z + P.pad3;  // pad3: first frame of this batch
    if (x >= P.w || y >= P.h || t >= P.t) { return; }
    let pix = (t * P.h + y) * P.w + x;
    let w2 = (P.w + 1u) / 2u;
    let k = x / 2u;
    let ui = P.w * P.h + y * w2 + k;      // U sample k of row y; V is h * w2 further on
    let vo = P.h * w2;
    var cb = u16at(ui);
    var cr = u16at(ui + vo);
    if ((x & 1u) == 1u && k + 1u < w2) {
        cb = 0.5 * (cb + u16at(ui + 1u));
        cr = 0.5 * (cr + u16at(ui + vo + 1u));
    }
    var yo = 64.0; var ys = 1.0 / 876.0; var cs = 1.0 / 896.0;
    if ((P.pad2 & 4u) != 0u) { yo = 0.0; ys = 1.0 / 1023.0; cs = 1.0 / 1023.0; }
    let yy = (u16at(y * P.w + x) - yo) * ys;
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
    let plane = P.w * P.h;
    for (var p = 0u; p < 3u; p++) {
        let z = mat[p * 3u] * v[0] + mat[p * 3u + 1u] * v[1] + mat[p * 3u + 2u] * v[2];
        if (PLANES_PX) { planes[pix * 4u + p] = z; } else { planes[(t * 3u + p) * plane + y * P.w + x] = z; }
        if (p == 0u) { lum0[pix] = z; }
    }
}

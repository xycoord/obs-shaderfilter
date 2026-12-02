@group(0) @binding(1) var<storage, read> src: array<f32>;          // [T][H][W][3] DWG/DI
@group(0) @binding(2) var<storage, read> tab: array<f32>;          // [3][fwd_n]
@group(0) @binding(3) var<storage, read> mat: array<f32>;          // [3][3]
// The opponent planes, each [T][H][W] in its own buffer (one 4K window of 36 frames is 1.2 GB a
// plane, inside a 2 GB binding limit where all three together aren't): plane 0 in lum0, which is
// also the level-0 brightness the pyramid is built from, plane 1 in planes, plane 2 in pl2. With
// PLANES_PX (set at load time, for degrain_px.wgsl) planes holds all three a pixel at a time,
// [T][H][W][4], lum0 plane 0 again, and pl2 is unused.
@group(0) @binding(4) var<storage, read_write> planes: array<f32>;
const PLANES_PX: bool = false;
@group(0) @binding(5) var<storage, read_write> lum0: array<f32>;   // [T][H][W]
@group(0) @binding(6) var<storage, read_write> pl2: array<f32>;    // [T][H][W]

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let x = id.x; let y = id.y; let t = id.z + P.pad3;  // pad3: first frame of this batch
    if (x >= P.w || y >= P.h || t >= P.t) { return; }
    let pix = (slot(t) * P.h + y) * P.w + x;   // its place in the frame store (see slot())
    let s = P.in_off + t * P.in_st + y * P.in_sy + x * P.in_sx;
    var rgb = vec3(src[s], src[s + 1u], src[s + 2u]);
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

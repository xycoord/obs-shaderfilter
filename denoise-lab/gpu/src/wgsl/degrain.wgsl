// MDegrain-style weighted average, gathered per output pixel from the 2x2 overlapping
// 16x16 blocks that cover it (sin^2 windows sum to 1). Writes the strong (all refs) and
// light (refs within light_tr) results for all three planes.
@group(0) @binding(1) var<storage, read> planes: array<f32>;   // [T][3][H][W]
@group(0) @binding(2) var<storage, read> lookup: array<i32>;   // [T][2*tr] pair index or -1
@group(0) @binding(3) var<storage, read> fvx: array<i32>;      // finest [npairs][nby][nbx]
@group(0) @binding(4) var<storage, read> fvy: array<i32>;
@group(0) @binding(5) var<storage, read> fsad: array<f32>;
@group(0) @binding(6) var<storage, read_write> strong: array<f32>; // [T][3][H][W]
@group(0) @binding(7) var<storage, read_write> light: array<f32>;

fn sample(f: u32, p: u32, x: i32, y: i32) -> f32 {
    let cx = clamp(x, 0, i32(P.w) - 1);
    let cy = clamp(y, 0, i32(P.h) - 1);
    return planes[((f * 3u + p) * P.h + u32(cy)) * P.w + u32(cx)];
}

fn wt(s: f32, th: f32) -> f32 {
    if (s >= th) { return 0.0; }
    return (th * th - s * s) / (th * th + s * s);
}

fn win(i: i32) -> f32 {
    let s = sin(3.14159265 * (f32(i) + 0.5) / 16.0);
    return s * s;
}

// An 8x8 workgroup covers one 8x8 cell of pixels, and every pixel in a cell lies under the same
// 2x2 blocks. So each (block, reference) vector and weight is worked out once per workgroup here
// instead of by all 64 threads. MAXK bounds 2*tr.
const MAXK: u32 = 32u;
var<workgroup> g_vec: array<vec2<i32>, 128>;   // [4 blocks][MAXK]
var<workgroup> g_wt: array<vec2<f32>, 128>;    // (luma, chroma) weight; 0 = reference unused

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>, @builtin(workgroup_id) wid: vec3<u32>,
        @builtin(local_invocation_index) li: u32) {
    let x = i32(id.x); let y = i32(id.y); let t = id.z + P.pad3;  // pad3: first frame of this batch
    let tl = t - P.lt0;     // its place in the per-batch buffers (light, blur temporaries)
    let nk = 2u * P.tr;
    // Blocks under this cell: (bx0 + i, by0 + j) for i, j in 0..2.
    let bx0 = i32(wid.x); let by0 = i32(wid.y);
    for (var i = li; i < 4u * nk; i += 64u) {
        let b = i / nk; let k = i % nk;
        let bi = u32(by0 + i32(b / 2u)) * P.nbx + u32(bx0 + i32(b & 1u));
        var w = vec2(0.0, 0.0);
        var v = vec2(0, 0);
        let pi = lookup[t * nk + k];
        if (pi >= 0) {
            let fi = u32(pi) * P.nbx * P.nby + bi;
            let sd = fsad[fi];
            w = vec2(wt(sd, P.th_y), wt(sd, P.th_c));
            v = vec2(fvx[fi], fvy[fi]);
        }
        g_wt[b * MAXK + k] = w;
        g_vec[b * MAXK + k] = v;
    }
    workgroupBarrier();
    if (id.x >= P.w || id.y >= P.h || t >= P.t) { return; }
    // References outer, the 4 blocks inner: blocks moved by the same vector for a reference read
    // the same pixels, so a block reuses an earlier block's samples (the vectors are the same for
    // the whole workgroup, so this doesn't diverge). Each block's sums still run in reference order.
    let s0 = vec3(sample(t, 0u, x, y), sample(t, 1u, x, y), sample(t, 2u, x, y));
    var vs: array<vec3<f32>, 4>; var vl: array<vec3<f32>, 4>;
    var ns: array<vec3<f32>, 4>; var nl: array<vec3<f32>, 4>;
    for (var b = 0u; b < 4u; b++) {
        vs[b] = s0; vl[b] = s0; ns[b] = vec3(1.0); nl[b] = vec3(1.0);
    }
    for (var k = 0u; k < nk; k++) {
        let rf = select(t + 1u + k / 2u, t - 1u - k / 2u, (k & 1u) == 0u);
        let is_light = k / 2u + 1u <= P.light_tr;
        var got: array<vec3<f32>, 4>;
        for (var b = 0u; b < 4u; b++) {
            let wk = g_wt[b * MAXK + k];
            if (max(wk.x, wk.y) <= 0.0) { continue; }
            let vk = g_vec[b * MAXK + k];
            var v = vec3(0.0);
            var found = false;
            for (var e = 0u; e < b; e++) {
                let we = g_wt[e * MAXK + k];
                if (max(we.x, we.y) > 0.0 && all(g_vec[e * MAXK + k] == vk)) { v = got[e]; found = true; break; }
            }
            if (!found) {
                let rx = x + vk.x; let ry = y + vk.y;
                v = vec3(sample(rf, 0u, rx, ry), sample(rf, 1u, rx, ry), sample(rf, 2u, rx, ry));
            }
            got[b] = v;
            // A zero weight adds exactly nothing, as skipping it did.
            let w = vec3(wk.x, wk.y, wk.y);
            vs[b] += w * v; ns[b] += w;
            if (is_light) { vl[b] += w * v; nl[b] += w; }
        }
    }
    var acc_s = vec3(0.0);
    var acc_l = vec3(0.0);
    for (var b = 0u; b < 4u; b++) {
        let ox = (bx0 + i32(b & 1u)) * 8 - 8; let oy = (by0 + i32(b / 2u)) * 8 - 8;
        let ww = win(x - ox) * win(y - oy);
        acc_s += ww * vs[b] / ns[b];
        acc_l += ww * vl[b] / nl[b];
    }
    for (var p = 0u; p < 3u; p++) {
        let o = ((tl * 3u + p) * P.h + id.y) * P.w + id.x;
        strong[o] = acc_s[p];
        light[o] = acc_l[p];
    }
}

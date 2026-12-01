// Separable Gaussian along one axis (axis 0 = x, 1 = y), reflect boundary like scipy.
// Input plane p of a [T][3][H][W] buffer (stride_planes = 3) or a [T][H][W] buffer (1).
@group(0) @binding(1) var<storage, read> src: array<f32>;
@group(0) @binding(2) var<storage, read> kern: array<f32>;     // 2*radius+1 taps
@group(0) @binding(3) var<storage, read_write> dst: array<f32>; // [T][H][W]
// With pad4 = 1 the blurred values are (src - sub)^2 rather than src, sub a [T][H][W] buffer:
// the texture measure's squared high-pass, formerly its own pass (hp2), computed while loading.
@group(0) @binding(4) var<storage, read> sub: array<f32>;

// The value at pixel (sx, sy) of frame t's input.
fn val(base: u32, t: u32, sx: i32, sy: i32) -> f32 {
    let v = src[base + u32(sy) * P.w + u32(sx)];
    if (P.pad4 == 1u) {
        let d = v - sub[(t * P.h + u32(sy)) * P.w + u32(sx)];
        return d * d;
    }
    return v;
}

fn refl(i: i32, n: i32) -> i32 {
    var j = i;
    if (j < 0) { j = -j - 1; }
    if (j >= n) { j = 2 * n - j - 1; }
    return clamp(j, 0, n - 1);
}

// Each 16x16 workgroup first loads its 16 lines plus `radius` pixels either side along the blur
// axis into workgroup memory (reflecting at the picture's edges only there), then every thread
// sums its taps from that copy instead of from the buffer. Along x the copy is [line][position];
// along y it is [position][line], so that in both cases neighbouring threads load neighbouring
// addresses. The taps are summed in the same order as before. Radii above MAXR (sigma above
// about 3.9) use the direct path.
const TS: u32 = 16u;
const MAXR: i32 = 16;
var<workgroup> tile: array<f32, 768>;   // TS * (TS + 2 * MAXR)

@compute @workgroup_size(16, 16, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_id) lid: vec3<u32>,
        @builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_index) li: u32) {
    let x = i32(id.x); let y = i32(id.y); let t = id.z + P.pad3;  // pad3: first frame of this batch
    let tl = t - P.lt0;     // its place in the per-batch buffers (light, blur temporaries)
    // pad1 = plane stride (1 or 3), pad2 = plane index
    let base = (tl * P.pad1 + P.pad2) * P.w * P.h;
    let r = i32(P.radius);
    let w = i32(P.w); let h = i32(P.h);
    let inside = id.x < P.w && id.y < P.h && t < P.t;
    if (r <= MAXR) {
        let span = i32(TS) + 2 * r;
        let x0 = i32(wid.x * TS); let y0 = i32(wid.y * TS);
        for (var i = i32(li); i < i32(TS) * span; i += i32(TS * TS)) {
            var sx: i32; var sy: i32;
            if (P.axis == 0u) {
                sy = clamp(y0 + i / span, 0, h - 1);
                sx = refl(x0 - r + i % span, w);
            } else {
                sx = clamp(x0 + i % i32(TS), 0, w - 1);
                sy = refl(y0 - r + i / i32(TS), h);
            }
            tile[i] = val(base, tl, sx, sy);
        }
        workgroupBarrier();
        if (!inside) { return; }
        var a = 0.0;
        if (P.axis == 0u) {
            let o = i32(lid.y) * span + i32(lid.x);
            for (var j = 0; j <= 2 * r; j++) { a += kern[u32(j)] * tile[o + j]; }
        } else {
            let o = i32(lid.y) * i32(TS) + i32(lid.x);
            for (var j = 0; j <= 2 * r; j++) { a += kern[u32(j)] * tile[o + j * i32(TS)]; }
        }
        dst[(tl * P.h + id.y) * P.w + id.x] = a;
        return;
    }
    if (!inside) { return; }
    var a = 0.0;
    for (var j = -r; j <= r; j++) {
        var sx = x; var sy = y;
        if (P.axis == 0u) { sx = refl(x + j, w); } else { sy = refl(y + j, h); }
        a += kern[u32(j + r)] * val(base, tl, sx, sy);
    }
    dst[(tl * P.h + id.y) * P.w + id.x] = a;
}

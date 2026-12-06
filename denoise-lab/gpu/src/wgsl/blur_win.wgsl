// Separable Gaussian along one axis (axis 0 = x, 1 = y), reflect boundary like scipy; Metal's
// version of blur.wgsl, same output. Input plane p of a [T][3][H][W] buffer (stride_planes = 3) or
// a [T][H][W] buffer (1). Each thread makes BN consecutive outputs along the blur's axis, sliding a
// window of BN samples along it, so each sample and tap is loaded once per thread rather than once
// per output; away from the edges the samples are read without reflecting their index.
@group(0) @binding(1) var<storage, read> src: array<f32>;
@group(0) @binding(2) var<storage, read> kern: array<f32>;     // 2*radius+1 taps
@group(0) @binding(3) var<storage, read_write> dst: array<f32>; // [T][H][W]
// pad4 = 1: write (light - blurred)^2 instead of the blur (hp2.wgsl folded into the pass).
@group(0) @binding(4) var<storage, read> light: array<f32>;   // [T][3][H][W]
const BN: u32 = 1u;

fn refl(i: i32, n: i32) -> i32 {
    var j = i;
    if (j < 0) { j = -j - 1; }
    if (j >= n) { j = 2 * n - j - 1; }
    return clamp(j, 0, n - 1);
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let t = id.z + P.pad3;  // pad3: first frame of this batch
    let tl = t - P.lt0;     // its place in the per-batch buffers (light, blur temporaries)
    let ax = P.axis == 0u;
    // pos: the first output's place along the axis, n: the axis length.
    let pos = i32(select(id.y, id.x, ax) * BN);
    let n = i32(select(P.h, P.w, ax));
    if (pos >= n || select(id.x, id.y, ax) >= select(P.w, P.h, ax) || t >= P.t) { return; }
    // pad1 = plane stride (1 or 3), pad2 = plane index; base: start of this row (x) or column (y).
    let base = (tl * P.pad1 + P.pad2) * P.w * P.h + select(id.x, id.y * P.w, ax);
    let step = select(P.w, 1u, ax);
    let r = i32(P.radius);
    var a0 = 0.0; var a1 = 0.0; var a2 = 0.0; var a3 = 0.0;
    var w0 = 0.0; var w1 = 0.0; var w2 = 0.0; var w3 = 0.0;
    if (pos - r >= 0 && pos + 3 + r < n) {
        var i = base + u32(pos - r) * step;
        w0 = src[i]; i += step;
        w1 = src[i]; i += step;
        w2 = src[i]; i += step;
        for (var j = -r; j <= r; j++) {
            w3 = src[i];
            let k = kern[u32(j + r)];
            a0 += k * w0;
            a1 += k * w1;
            a2 += k * w2;
            a3 += k * w3;
            w0 = w1;
            w1 = w2;
            w2 = w3;
            i += step;
        }
    } else {
        w0 = src[base + u32(refl(pos - r + 0, n)) * step];
        w1 = src[base + u32(refl(pos - r + 1, n)) * step];
        w2 = src[base + u32(refl(pos - r + 2, n)) * step];
        for (var j = -r; j <= r; j++) {
            w3 = src[base + u32(refl(pos + j + 3, n)) * step];
            let k = kern[u32(j + r)];
            a0 += k * w0;
            a1 += k * w1;
            a2 += k * w2;
            a3 += k * w3;
            w0 = w1;
            w1 = w2;
            w2 = w3;
        }
    }
    let px = (tl * P.h + select(id.y * BN, id.y, ax)) * P.w + select(id.x, id.x * BN, ax);
    let o = px;
    let os = select(P.w, 1u, ax);
    if ((P.pad4 & 1u) != 0u) {
        let lo = px + select(tl * 2u * P.h * P.w, 0u, (P.pad4 & 2u) != 0u);
        { let d = light[lo + 0u * os] - a0; dst[o + 0u * os] = d * d; }
        if (pos + 1 < n) { let d = light[lo + 1u * os] - a1; dst[o + 1u * os] = d * d; }
        if (pos + 2 < n) { let d = light[lo + 2u * os] - a2; dst[o + 2u * os] = d * d; }
        if (pos + 3 < n) { let d = light[lo + 3u * os] - a3; dst[o + 3u * os] = d * d; }
    } else {
        { dst[o + 0u * os] = a0; }
        if (pos + 1 < n) { dst[o + 1u * os] = a1; }
        if (pos + 2 < n) { dst[o + 2u * os] = a2; }
        if (pos + 3 < n) { dst[o + 3u * os] = a3; }
    }
}


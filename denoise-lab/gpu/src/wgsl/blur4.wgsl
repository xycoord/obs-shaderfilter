// Separable Gaussian along one axis (axis 0 = x, 1 = y), reflect boundary like scipy; Metal's
// version of blur.wgsl for widths that are a multiple of 4, same output. Input plane p of a
// [T][3][H][W] buffer (stride_planes = 3) or a [T][H][W] buffer (1). Samples are read four at a
// time (one vec4 of a row), so a SIMD group reads whole consecutive runs of memory.
//   x: each thread makes the four outputs of one vec4, from the vec4s of the row around it, with
//      the taps zero-padded to a multiple of four (kv) so that every tap lines up with a fixed
//      component. A zero tap adds exactly nothing, so the sums are the same as blur.wgsl's.
//   y: each thread makes BN rows of one vec4, sliding a window of BN rows down the column.
// Near the ends of the axis the samples are read one at a time with a reflected index.
@group(0) @binding(1) var<storage, read> src: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read> kern: array<f32>;      // 2*radius+1 taps
@group(0) @binding(3) var<storage, read_write> dst: array<vec2<f32>>; // [T][H][W] (pairs of floats)
// pad4 = 1: write (light - blurred)^2 instead of the blur (hp2.wgsl folded into the pass).
@group(0) @binding(4) var<storage, read> light: array<vec4<f32>>; // [T][3][H][W]
// The taps for x as vec4s: kv[q] holds tap index 4q - 4 - R4 + radius .. +3 (zero outside the
// kernel), where R4 is the radius rounded up to a multiple of 4.
@group(0) @binding(5) var<storage, read> kv: array<vec4<f32>>;
const BN: u32 = 4u;

fn refl(i: i32, n: i32) -> i32 {
    var j = i;
    if (j < 0) { j = -j - 1; }
    if (j >= n) { j = 2 * n - j - 1; }
    return clamp(j, 0, n - 1);
}

fn put(o: u32, lo: u32, a: vec4<f32>) {
    var v = a;
    if ((P.pad4 & 1u) != 0u) {
        let d = light[lo] - a;
        v = d * d;
    }
    dst[o * 2u] = v.xy;
    dst[o * 2u + 1u] = v.zw;
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let t = id.z + P.pad3;  // pad3: first frame of this batch
    let tl = t - P.lt0;     // its place in the per-batch buffers (light, blur temporaries)
    let w4 = P.w / 4u;
    if (id.x >= w4 || t >= P.t) { return; }
    // pad1 = plane stride (1 or 3), pad2 = plane index; plane: its first vec4.
    let plane = (tl * P.pad1 + P.pad2) * w4 * P.h;
    let r = i32(P.radius);
    let lshift = select(tl * 2u * w4 * P.h, 0u, (P.pad4 & 2u) != 0u);  // light plane 0 of frame t, relative to dst
    if (P.axis == 0u) {
        if (id.y >= P.h) { return; }
        let row = plane + id.y * w4;
        let o = (tl * P.h + id.y) * w4 + id.x;
        let x0 = i32(id.x) * 4;
        let n = i32(P.w);
        let r4 = (r + 3) / 4 * 4;
        var a = vec4<f32>(0.0);
        if (x0 - r4 >= 0 && x0 + 3 + r4 < n) {
            let q0 = row + id.x - u32(r4 / 4);
            let nch = u32(r4 / 2 + 1);
            var kp = kv[0];
            for (var c = 0u; c < nch; c++) {
                let s = src[q0 + c];
                let kc = kv[c + 1u];
                a.x += s.x * kc.x; a.x += s.y * kc.y; a.x += s.z * kc.z; a.x += s.w * kc.w;
                a.y += s.x * kp.w; a.y += s.y * kc.x; a.y += s.z * kc.y; a.y += s.w * kc.z;
                a.z += s.x * kp.z; a.z += s.y * kp.w; a.z += s.z * kc.x; a.z += s.w * kc.y;
                a.w += s.x * kp.y; a.w += s.y * kp.z; a.w += s.z * kp.w; a.w += s.w * kc.x;
                kp = kc;
            }
        } else {
            let rs = row * 4u;
            for (var j = -r; j <= r; j++) {
                let k = kern[u32(j + r)];
                let i0 = rs + u32(refl(x0 + j, n));
                let i1 = rs + u32(refl(x0 + 1 + j, n));
                let i2 = rs + u32(refl(x0 + 2 + j, n));
                let i3 = rs + u32(refl(x0 + 3 + j, n));
                a.x += k * src[i0 / 4u][i0 % 4u];
                a.y += k * src[i1 / 4u][i1 % 4u];
                a.z += k * src[i2 / 4u][i2 % 4u];
                a.w += k * src[i3 / 4u][i3 % 4u];
            }
        }
        put(o, o + lshift, a);
        return;
    }
    let y0 = i32(id.y * BN);
    let n = i32(P.h);
    if (y0 >= n) { return; }
    let col = plane + id.x;
    var a0 = vec4<f32>(0.0); var a1 = vec4<f32>(0.0); var a2 = vec4<f32>(0.0); var a3 = vec4<f32>(0.0);
    var s0 = vec4<f32>(0.0); var s1 = vec4<f32>(0.0); var s2 = vec4<f32>(0.0); var s3 = vec4<f32>(0.0);
    if (y0 - r >= 0 && y0 + 3 + r < n) {
        var i = col + u32(y0 - r) * w4;
        s0 = src[i]; i += w4;
        s1 = src[i]; i += w4;
        s2 = src[i]; i += w4;
        for (var j = -r; j <= r; j++) {
            s3 = src[i];
            let k = kern[u32(j + r)];
            a0 += k * s0; a1 += k * s1; a2 += k * s2; a3 += k * s3;
            s0 = s1; s1 = s2; s2 = s3;
            i += w4;
        }
    } else {
        s0 = src[col + u32(refl(y0 - r, n)) * w4];
        s1 = src[col + u32(refl(y0 - r + 1, n)) * w4];
        s2 = src[col + u32(refl(y0 - r + 2, n)) * w4];
        for (var j = -r; j <= r; j++) {
            s3 = src[col + u32(refl(y0 + j + 3, n)) * w4];
            let k = kern[u32(j + r)];
            a0 += k * s0; a1 += k * s1; a2 += k * s2; a3 += k * s3;
            s0 = s1; s1 = s2; s2 = s3;
        }
    }
    let o = (tl * P.h + u32(y0)) * w4 + id.x;
    if ((P.pad4 & 4u) != 0u) {
        // Fused hp2 + 2x2 downsample: 4 rows x 4 cols -> 2 rows x 2 half-res cols (coalesced vec2 writes).
        let d0 = light[o + lshift] - a0;
        let d1 = light[o + w4 + lshift] - a1;
        let d2 = light[o + 2u * w4 + lshift] - a2;
        let d3 = light[o + 3u * w4 + lshift] - a3;
        let r0 = d0 * d0 + d1 * d1;
        let r1 = d2 * d2 + d3 * d3;
        let ho = (tl * (P.h / 2u) + u32(y0) / 2u) * w4 + id.x;
        dst[ho] = 0.25 * vec2(r0.x + r0.y, r0.z + r0.w);
        dst[ho + w4] = 0.25 * vec2(r1.x + r1.y, r1.z + r1.w);
        return;
    }
    put(o, o + lshift, a0);
    if (y0 + 1 < n) { put(o + w4, o + w4 + lshift, a1); }
    if (y0 + 2 < n) { put(o + 2u * w4, o + 2u * w4 + lshift, a2); }
    if (y0 + 3 < n) { put(o + 3u * w4, o + 3u * w4 + lshift, a3); }
}

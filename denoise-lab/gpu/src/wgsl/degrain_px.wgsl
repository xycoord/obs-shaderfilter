// Version of degrain.wgsl for Apple GPUs (the default on Metal; GIGDENOISE_DEGRAIN=px/once
// overrides). On an M1 Pro the averaging is limited by the number of loads issued, so:
// - the planes are stored a pixel at a time, (Y, U, V, unused) in one vec4 (forward.wgsl with
//   PLANES_PX), and one 16-byte read gets a sample of all three;
// - an 8x8 workgroup covers one 8x8 cell of pixels, all under the same 2x2 blocks, so each
//   (block, reference) vector and pair of weights is worked out once into workgroup memory;
// - sums live in plain variables: private arrays indexed in loops are slow on Metal.
// 125 -> 55 ms per 13-frame 1080p clip on an M1 Pro against the per-plane shader it replaces
// (two-thirds of that from the table and plain variables, a third from the pixel layout), output
// within 2e-7 (the sums are taken in the same order). Sharing samples between blocks with the
// same vector, as degrain.wgsl does, was slower here even with workgroup-uniform branches.
// MDegrain-style weighted average, gathered per output pixel from the 2x2 overlapping 16x16
// blocks that cover it (sin^2 windows sum to 1). Writes the strong (all refs) and light (refs
// within light_tr) results for all three planes.
// [T][H][W] (Y, U, V, -); lib.rs swaps in two words of 16-bit floats, (Y, U) and (V, 0), by default
// (half_px; GIGDENOISE_HALF=0 keeps f32)
@group(0) @binding(1) var<storage, read> planes: array<vec4<f32>>;
fn px_at(i: u32) -> vec4<f32> { return planes[i]; }
@group(0) @binding(2) var<storage, read> lookup: array<i32>;   // [T][2*tr] pair index or -1
@group(0) @binding(3) var<storage, read> fvx: array<i32>;      // finest [npairs][nby][nbx]
@group(0) @binding(4) var<storage, read> fvy: array<i32>;
@group(0) @binding(5) var<storage, read> fsad: array<f32>;
@group(0) @binding(6) var<storage, read_write> strong: array<f32>; // [T][3][H][W]
@group(0) @binding(7) var<storage, read_write> light: array<f32>;

fn wt(s: f32, th: f32) -> f32 {
    if (s >= th) { return 0.0; }
    return (th * th - s * s) / (th * th + s * s);
}

fn win(i: i32) -> f32 {
    let s = sin(3.14159265 * (f32(i) + 0.5) / 16.0);
    return s * s;
}

// Per (block, reference) of this workgroup's cell: vector and (luma, chroma) weights.
// 4 blocks x 2*tr references, tr <= 16. Kept in separate i32/f32 arrays so integer vectors are
// never bitcast through f32 (avoids subnormal flushing on Vulkan/Intel).
var<workgroup> g_vec: array<vec2<i32>, 128>;
var<workgroup> g_wt: array<vec2<f32>, 128>;

// STRIP / STRIP_MIN_W (set at load time, same as degrain.wgsl; 0 on Metal): vertical strip order
// on wide frames keeps the 12 references in L2 on Intel/Nvidia.
const STRIP: u32 = 0u;
const STRIP_MIN_W: u32 = 0u;

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_index) li: u32,
        @builtin(workgroup_id) wid: vec3<u32>, @builtin(local_invocation_id) lid: vec3<u32>) {
    var cx = wid.x; var cy = wid.y;
    if (STRIP > 0u && P.w >= STRIP_MIN_W) {
        let sw = max(STRIP, 1u);
        let nx = (P.w + 7u) / 8u; let ny = (P.h + 7u) / 8u;
        let lin = wid.y * nx + wid.x;
        let full = nx / sw;
        let s = lin / (sw * ny);
        if (s < full) {
            let r = lin - s * sw * ny;
            cx = s * sw + r % sw; cy = r / sw;
        } else {
            let rem = max(nx - full * sw, 1u);
            let r = lin - full * sw * ny;
            cx = full * sw + r % rem; cy = r / rem;
        }
    }
    let px = cx * 8u + lid.x; let py = cy * 8u + lid.y;
    let x = i32(px); let y = i32(py); let t = id.z + P.pad3;  // pad3: first frame of this batch
    let tl = t - P.lt0;     // its place in the per-batch buffers (light, blur temporaries)
    let nk = 2u * P.tr;
    let bx0 = i32(cx); let by0 = i32(cy);
    if (t < P.t) {
        for (var e = li; e < 4u * nk; e += 64u) {
            let b = e / nk; let k = e % nk;
            var w = vec2(0.0);
            var v = vec2(0);
            let pi = lookup[t * nk + k];
            if (pi >= 0) {
                let bi = u32(by0 + i32(b >> 1u)) * P.nbx + u32(bx0 + i32(b & 1u));
                let fi = u32(pi) * P.nbx * P.nby + bi;
                let sd = fsad[fi];
                w = vec2(wt(sd, P.th_y), wt(sd, P.th_c));
                v = vec2(fvx[fi], fvy[fi]);
            }
            g_wt[e] = w;
            g_vec[e] = v;
        }
    }
    workgroupBarrier();
    if (px >= P.w || py >= P.h || t >= P.t) { return; }
    let c = px_at((slot(t) * P.h + py) * P.w + px);
    let nk_light = min(nk, 2u * P.light_tr);
    var as0 = 0.0; var as1 = 0.0; var as2 = 0.0;
    var al0 = 0.0; var al1 = 0.0; var al2 = 0.0;
    // The light average is the prefix of k = 0..nk_light: splitting the k loop folds light in
    // before the remaining references, freeing 5 accumulator registers and dropping the per-k branch.
    for (var b = 0u; b < 4u; b++) {
        let ox = (bx0 + i32(b & 1u)) * 8 - 8; let oy = (by0 + i32(b >> 1u)) * 8 - 8;
        let ww = win(x - ox) * win(y - oy);
        var vs0 = c.x; var vs1 = c.y; var vs2 = c.z;
        var nsy = 1.0; var nsc = 1.0;
        let base = b * nk;
        for (var k = 0u; k < nk_light; k++) {
            let w = g_wt[base + k];
            let wy = w.x; let wc = w.y;
            if (wy <= 0.0 && wc <= 0.0) { continue; }
            let mv = g_vec[base + k];
            let rf = slot(select(t + 1u + k / 2u, t - 1u - k / 2u, (k & 1u) == 0u));   // its slot
            let rx = clamp(x + mv.x, 0, i32(P.w) - 1);
            let ry = clamp(y + mv.y, 0, i32(P.h) - 1);
            let v = px_at((rf * P.h + u32(ry)) * P.w + u32(rx));
            vs0 += wy * v.x; vs1 += wc * v.y; vs2 += wc * v.z; nsy += wy; nsc += wc;
        }
        al0 += ww * vs0 / nsy; al1 += ww * vs1 / nsc; al2 += ww * vs2 / nsc;
        for (var k = nk_light; k < nk; k++) {
            let w = g_wt[base + k];
            let wy = w.x; let wc = w.y;
            if (wy <= 0.0 && wc <= 0.0) { continue; }
            let mv = g_vec[base + k];
            let rf = slot(select(t + 1u + k / 2u, t - 1u - k / 2u, (k & 1u) == 0u));   // its slot
            let rx = clamp(x + mv.x, 0, i32(P.w) - 1);
            let ry = clamp(y + mv.y, 0, i32(P.h) - 1);
            let v = px_at((rf * P.h + u32(ry)) * P.w + u32(rx));
            vs0 += wy * v.x; vs1 += wc * v.y; vs2 += wc * v.z; nsy += wy; nsc += wc;
        }
        as0 += ww * vs0 / nsy; as1 += ww * vs1 / nsc; as2 += ww * vs2 / nsc;
    }
    let hw = P.h * P.w;
    let o = (tl * 3u * P.h + py) * P.w + px;
    strong[o] = as0; strong[o + hw] = as1; strong[o + 2u * hw] = as2;
    light[o] = al0; light[o + hw] = al1; light[o + 2u * hw] = al2;
}

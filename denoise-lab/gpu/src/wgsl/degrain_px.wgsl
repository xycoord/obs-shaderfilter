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

// Per (block, reference) of this workgroup's cell: vector (bitcast to f32), luma weight, chroma
// weight. 4 blocks x 2*tr references, tr <= 16.
var<workgroup> tab: array<vec4<f32>, 128>;

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>, @builtin(local_invocation_index) li: u32,
        @builtin(workgroup_id) wid: vec3<u32>) {
    let x = i32(id.x); let y = i32(id.y); let t = id.z + P.pad3;  // pad3: first frame of this batch
    let tl = t - P.lt0;     // its place in the per-batch buffers (light, blur temporaries)
    let nk = 2u * P.tr;
    let bx1 = i32(wid.x) + 1; let by1 = i32(wid.y) + 1;   // = (x + 8) / 8 and (y + 8) / 8 here
    if (t < P.t) {
        for (var e = li; e < 4u * nk; e += 64u) {
            let b = e / nk; let k = e % nk;
            var v = vec4(0.0);
            let pi = lookup[t * nk + k];
            if (pi >= 0) {
                let bi = u32(by1 - 1 + i32(b >> 1u)) * P.nbx + u32(bx1 - 1 + i32(b & 1u));
                let fi = u32(pi) * P.nbx * P.nby + bi;
                let sd = fsad[fi];
                v = vec4(bitcast<f32>(fvx[fi]), bitcast<f32>(fvy[fi]), wt(sd, P.th_y), wt(sd, P.th_c));
            }
            tab[e] = v;
        }
    }
    workgroupBarrier();
    if (id.x >= P.w || id.y >= P.h || t >= P.t) { return; }
    let c = px_at((slot(t) * P.h + id.y) * P.w + id.x);
    var as0 = 0.0; var as1 = 0.0; var as2 = 0.0;
    var al0 = 0.0; var al1 = 0.0; var al2 = 0.0;
    for (var b = 0u; b < 4u; b++) {
        let ox = (bx1 - 1 + i32(b & 1u)) * 8 - 8; let oy = (by1 - 1 + i32(b >> 1u)) * 8 - 8;
        let ww = win(x - ox) * win(y - oy);
        var vs0 = c.x; var vs1 = c.y; var vs2 = c.z; var vl0 = c.x; var vl1 = c.y; var vl2 = c.z;
        var nsy = 1.0; var nsc = 1.0; var nly = 1.0; var nlc = 1.0;
        for (var k = 0u; k < nk; k++) {
            let e = tab[b * nk + k];
            let wy = e.z; let wc = e.w;
            if (wy <= 0.0 && wc <= 0.0) { continue; }
            let rf = slot(select(t + 1u + k / 2u, t - 1u - k / 2u, (k & 1u) == 0u));   // its slot
            let cx = clamp(x + bitcast<i32>(e.x), 0, i32(P.w) - 1);
            let cy = clamp(y + bitcast<i32>(e.y), 0, i32(P.h) - 1);
            let v = px_at((rf * P.h + u32(cy)) * P.w + u32(cx));
            vs0 += wy * v.x; vs1 += wc * v.y; vs2 += wc * v.z; nsy += wy; nsc += wc;
            if (k / 2u + 1u <= P.light_tr) { vl0 += wy * v.x; vl1 += wc * v.y; vl2 += wc * v.z; nly += wy; nlc += wc; }
        }
        as0 += ww * vs0 / nsy; as1 += ww * vs1 / nsc; as2 += ww * vs2 / nsc;
        al0 += ww * vl0 / nly; al1 += ww * vl1 / nlc; al2 += ww * vl2 / nlc;
    }
    let hw = P.h * P.w;
    let o = (tl * 3u * P.h + id.y) * P.w + id.x;
    strong[o] = as0; strong[o + hw] = as1; strong[o + 2u * hw] = as2;
    light[o] = al0; light[o + hw] = al1; light[o + 2u * hw] = al2;
}

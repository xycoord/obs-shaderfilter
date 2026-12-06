// Intel Arc version of degrain_px.wgsl (16-bit packed pixel planes, refs-outer with 4-block
// vector sample sharing, prefix-sum light/strong split dropping 20 live registers, and wide STRIP).
// On Intel Xe2, keeping vl[4]/nl[4] live alongside vs[4]/ns[4] tripped Large-GRF / register spills
// (325 ms at 4K), while splitting the k loop at 2*light_tr stays inside normal GRF occupancy and
// cuts 4K degrain to 198 ms (-14 % vs blocks-outer degrain_px, -35 % vs planar; -16 % on real 4K).
@group(0) @binding(1) var<storage, read> planes: array<vec4<f32>>;
fn px_at(i: u32) -> vec4<f32> { return planes[i]; }
@group(0) @binding(2) var<storage, read> lookup: array<i32>;   // [T][2*tr] pair index or -1
@group(0) @binding(3) var<storage, read> fvx: array<i32>;      // finest [npairs][nby][nbx]
@group(0) @binding(4) var<storage, read> fvy: array<i32>;
@group(0) @binding(5) var<storage, read> fsad: array<f32>;
@group(0) @binding(6) var<storage, read_write> strong: array<f32>; // [T][3][H][W]
@group(0) @binding(7) var<storage, read_write> light: array<f32>;

fn samp3(f: u32, x: i32, y: i32) -> vec3<f32> {
    let cx = clamp(x, 0, i32(P.w) - 1);
    let cy = clamp(y, 0, i32(P.h) - 1);
    return px_at((f * P.h + u32(cy)) * P.w + u32(cx)).xyz;
}

fn wt(s: f32, th: f32) -> f32 {
    if (s >= th) { return 0.0; }
    return (th * th - s * s) / (th * th + s * s);
}

fn win(i: i32) -> f32 {
    let s = sin(3.14159265 * (f32(i) + 0.5) / 16.0);
    return s * s;
}

const MAXK: u32 = 32u;
var<workgroup> g_vec: array<vec2<i32>, 128>;
var<workgroup> g_wt: array<vec2<f32>, 128>;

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
    let x = i32(px); let y = i32(py); let t = id.z + P.pad3;
    let tl = t - P.lt0;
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
            g_wt[b * MAXK + k] = w;
            g_vec[b * MAXK + k] = v;
        }
    }
    workgroupBarrier();
    if (px >= P.w || py >= P.h || t >= P.t) { return; }
    let s0 = px_at((slot(t) * P.h + py) * P.w + px).xyz;
    let nk_light = min(nk, 2u * P.light_tr);
    var vs0 = s0; var vs1 = s0; var vs2 = s0; var vs3 = s0;
    var ns0 = vec2(1.0); var ns1 = vec2(1.0); var ns2 = vec2(1.0); var ns3 = vec2(1.0);
    for (var k = 0u; k < nk_light; k++) {
        let rf = slot(select(t + 1u + k / 2u, t - 1u - k / 2u, (k & 1u) == 0u));
        let w0 = g_wt[k]; let w1 = g_wt[MAXK + k]; let w2 = g_wt[2u * MAXK + k]; let w3 = g_wt[3u * MAXK + k];
        let c0 = g_vec[k]; let c1 = g_vec[MAXK + k]; let c2 = g_vec[2u * MAXK + k]; let c3 = g_vec[3u * MAXK + k];
        let a0 = max(w0.x, w0.y) > 0.0; let a1 = max(w1.x, w1.y) > 0.0;
        let a2 = max(w2.x, w2.y) > 0.0; let a3 = max(w3.x, w3.y) > 0.0;
        var v0 = vec3(0.0); var v1 = vec3(0.0); var v2 = vec3(0.0); var v3 = vec3(0.0);
        if (a0) { v0 = samp3(rf, x + c0.x, y + c0.y); }
        if (a1) { if (a0 && all(c1 == c0)) { v1 = v0; } else { v1 = samp3(rf, x + c1.x, y + c1.y); } }
        if (a2) { if (a0 && all(c2 == c0)) { v2 = v0; } else if (a1 && all(c2 == c1)) { v2 = v1; } else { v2 = samp3(rf, x + c2.x, y + c2.y); } }
        if (a3) { if (a0 && all(c3 == c0)) { v3 = v0; } else if (a1 && all(c3 == c1)) { v3 = v1; } else if (a2 && all(c3 == c2)) { v3 = v2; } else { v3 = samp3(rf, x + c3.x, y + c3.y); } }
        if (a0) { vs0 += vec3(w0.x, w0.y, w0.y) * v0; ns0 += w0; }
        if (a1) { vs1 += vec3(w1.x, w1.y, w1.y) * v1; ns1 += w1; }
        if (a2) { vs2 += vec3(w2.x, w2.y, w2.y) * v2; ns2 += w2; }
        if (a3) { vs3 += vec3(w3.x, w3.y, w3.y) * v3; ns3 += w3; }
    }
    let wx0 = win(i32(lid.x) + 8); let wx1 = win(i32(lid.x));
    let wy0 = win(i32(lid.y) + 8); let wy1 = win(i32(lid.y));
    let ww0 = wx0 * wy0; let ww1 = wx1 * wy0; let ww2 = wx0 * wy1; let ww3 = wx1 * wy1;
    let acc_l = ww0 * vs0 / ns0.xyy + ww1 * vs1 / ns1.xyy + ww2 * vs2 / ns2.xyy + ww3 * vs3 / ns3.xyy;
    for (var k = nk_light; k < nk; k++) {
        let rf = slot(select(t + 1u + k / 2u, t - 1u - k / 2u, (k & 1u) == 0u));
        let w0 = g_wt[k]; let w1 = g_wt[MAXK + k]; let w2 = g_wt[2u * MAXK + k]; let w3 = g_wt[3u * MAXK + k];
        let c0 = g_vec[k]; let c1 = g_vec[MAXK + k]; let c2 = g_vec[2u * MAXK + k]; let c3 = g_vec[3u * MAXK + k];
        let a0 = max(w0.x, w0.y) > 0.0; let a1 = max(w1.x, w1.y) > 0.0;
        let a2 = max(w2.x, w2.y) > 0.0; let a3 = max(w3.x, w3.y) > 0.0;
        var v0 = vec3(0.0); var v1 = vec3(0.0); var v2 = vec3(0.0); var v3 = vec3(0.0);
        if (a0) { v0 = samp3(rf, x + c0.x, y + c0.y); }
        if (a1) { if (a0 && all(c1 == c0)) { v1 = v0; } else { v1 = samp3(rf, x + c1.x, y + c1.y); } }
        if (a2) { if (a0 && all(c2 == c0)) { v2 = v0; } else if (a1 && all(c2 == c1)) { v2 = v1; } else { v2 = samp3(rf, x + c2.x, y + c2.y); } }
        if (a3) { if (a0 && all(c3 == c0)) { v3 = v0; } else if (a1 && all(c3 == c1)) { v3 = v1; } else if (a2 && all(c3 == c2)) { v3 = v2; } else { v3 = samp3(rf, x + c3.x, y + c3.y); } }
        if (a0) { vs0 += vec3(w0.x, w0.y, w0.y) * v0; ns0 += w0; }
        if (a1) { vs1 += vec3(w1.x, w1.y, w1.y) * v1; ns1 += w1; }
        if (a2) { vs2 += vec3(w2.x, w2.y, w2.y) * v2; ns2 += w2; }
        if (a3) { vs3 += vec3(w3.x, w3.y, w3.y) * v3; ns3 += w3; }
    }
    let acc_s = ww0 * vs0 / ns0.xyy + ww1 * vs1 / ns1.xyy + ww2 * vs2 / ns2.xyy + ww3 * vs3 / ns3.xyy;
    let as0 = acc_s.x; let as1 = acc_s.y; let as2 = acc_s.z;
    let al0 = acc_l.x; let al1 = acc_l.y; let al2 = acc_l.z;
    let hw = P.h * P.w;
    let o = (tl * 3u * P.h + py) * P.w + px;
    strong[o] = as0; strong[o + hw] = as1; strong[o + 2u * hw] = as2;
    light[o] = al0; light[o + hw] = al1; light[o + 2u * hw] = al2;
}

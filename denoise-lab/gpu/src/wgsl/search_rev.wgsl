// Symmetric backward-pair motion vector lookup (16x16 blocks, level 0).
// For each backward pair (ti, ti - d), derives two candidate vectors from the already-searched
// forward pair (ti - d, ti): inverse-warped c0 = -v_fwd(bx - round(f0.x/8), by - round(f0.y/8))
// and c1 = (f1 != f0 ? -f0 : (0,0)). Both candidates are scored over all 16 rows in a single
// pass sharing current-block loads (or a single 16-row pass when c0 == c1), with zero cross-pair
// dependencies so all backward pairs run in one dispatch.
@group(0) @binding(1) var<storage, read> lum: array<u32>;
@group(0) @binding(2) var<storage, read> pairs: array<u32>;    // [npairs][4] (cur, ref, prev, fwd_pi)
@group(0) @binding(3) var<storage, read_write> vx: array<i32>;
@group(0) @binding(4) var<storage, read_write> vy: array<i32>;
@group(0) @binding(5) var<storage, read_write> sad_out: array<f32>;
@group(0) @binding(6) var<storage, read> lum2: array<vec2<u32>>;

const SAD_INT: bool = false;
const VEC_REF: bool = false;
const K16: f32 = 102.0 / 255.0 / 256.0;

fn absdiff4(a: u32, b: u32) -> u32 {
    let na = ~a;
    let lt = ((na & b) + (((na ^ b) >> 1u) & 0x7F7F7F7Fu)) & 0x80808080u;
    let m = (lt << 1u) - (lt >> 7u);
    return (a ^ m) - (b ^ m);
}
fn lanes(d: u32) -> u32 { return (d & 0x00FF00FFu) + ((d >> 8u) & 0x00FF00FFu); }
fn lane_sum(acc: u32) -> u32 { return (acc & 0xFFFFu) + (acc >> 16u); }

fn ref_row16(i: u32, sh: u32) -> vec4<u32> {
    var w: vec4<u32>; var w5: u32;
    if (VEC_REF) {
        let a = lum2[i >> 1u]; let b = lum2[(i >> 1u) + 1u]; let c = lum2[(i >> 1u) + 2u];
        let odd = (i & 1u) != 0u;
        w = select(vec4(a, b), vec4(a.y, b, c.x), odd);
        w5 = select(c.x, c.y, odd);
    } else {
        w = vec4(lum[i], lum[i + 1u], lum[i + 2u], lum[i + 3u]); w5 = lum[i + 4u];
    }
    if (sh == 0u) { return w; }
    return (w >> vec4(sh)) | (vec4(w.y, w.z, w.w, w5) << vec4(32u - sh));
}

fn cur_row16(i: u32) -> vec4<u32> {
    return vec4(lum[i], lum[i + 1u], lum[i + 2u], lum[i + 3u]);
}

fn row16_int(c: vec4<u32>, r: vec4<u32>) -> u32 {
    return (lanes(absdiff4(c.x, r.x)) + lanes(absdiff4(c.y, r.y)))
         + (lanes(absdiff4(c.z, r.z)) + lanes(absdiff4(c.w, r.w)));
}

fn px(f: u32, x: i32, y: i32) -> f32 {
    let cx = clamp(x, 0, i32(P.wl) - 1);
    let cy = clamp(y, 0, i32(P.hl) - 1);
    let v = unpack4x8unorm(lum[lum_at(f, cx / 4, cy)]);
    return v[u32(cx) & 3u] * 102.0;
}

fn sad16_full(cur: u32, rf: u32, ox: i32, oy: i32, dx: i32, dy: i32) -> f32 {
    let w4 = lum_w4p();
    let rx = ox + dx;
    let hl = i32(P.hl);
    if ((ox & 3) == 0 && min(min(ox, rx), min(oy, oy + dy)) >= -LPAD
        && max(ox, rx) + 20 <= 4 * i32((P.wl + 3u) / 4u) + LPAD && max(oy, oy + dy) + 16 <= hl + LPAD) {
        let sh = u32(rx & 3) * 8u;
        var ci = lum_at(cur, (ox + LPAD) / 4 - LPADW, oy);
        var ri = lum_at(rf, (rx + LPAD) / 4 - LPADW, oy + dy);
        if (SAD_INT) {
            var acc = 0u;
            for (var j = 0; j < 16; j++) {
                acc += row16_int(cur_row16(ci), ref_row16(ri, sh));
                ci += w4; ri += w4;
            }
            return f32(lane_sum(acc)) * K16;
        }
        var s = 0.0;
        for (var j = 0; j < 16; j++) {
            let r = ref_row16(ri, sh);
            let c = cur_row16(ci);
            let d0 = abs(unpack4x8unorm(c.x) - unpack4x8unorm(r.x));
            let d1 = abs(unpack4x8unorm(c.y) - unpack4x8unorm(r.y));
            let d2 = abs(unpack4x8unorm(c.z) - unpack4x8unorm(r.z));
            let d3 = abs(unpack4x8unorm(c.w) - unpack4x8unorm(r.w));
            s += (d0.x + d0.y) + (d0.z + d0.w) + (d1.x + d1.y) + (d1.z + d1.w)
               + (d2.x + d2.y) + (d2.z + d2.w) + (d3.x + d3.y) + (d3.z + d3.w);
            ci += w4; ri += w4;
        }
        return s * 102.0 / 256.0;
    }
    var s = 0.0;
    for (var j = 0; j < 16; j++) {
        for (var i = 0; i < 16; i++) {
            s += abs(px(cur, ox + i, oy + j) - px(rf, ox + i + dx, oy + j + dy));
        }
    }
    return s / 256.0;
}

// Score two candidates simultaneously in one 16-row pass sharing cur_row16(ci) loads.
fn sad16_pair(cur: u32, rf: u32, ox: i32, oy: i32, a: vec2<i32>, b: vec2<i32>) -> vec2<f32> {
    let w4 = lum_w4p();
    let rxa = ox + a.x; let rxb = ox + b.x;
    let hl = i32(P.hl);
    if (SAD_INT && (ox & 3) == 0
        && min(min(ox, min(rxa, rxb)), min(oy, min(oy + a.y, oy + b.y))) >= -LPAD
        && max(ox, max(rxa, rxb)) + 20 <= 4 * i32((P.wl + 3u) / 4u) + LPAD
        && max(oy, max(oy + a.y, oy + b.y)) + 16 <= hl + LPAD) {
        let sha = u32(rxa & 3) * 8u;
        let shb = u32(rxb & 3) * 8u;
        var ci = lum_at(cur, (ox + LPAD) / 4 - LPADW, oy);
        var ria = lum_at(rf, (rxa + LPAD) / 4 - LPADW, oy + a.y);
        var rib = lum_at(rf, (rxb + LPAD) / 4 - LPADW, oy + b.y);
        var acca = 0u; var accb = 0u;
        for (var j = 0; j < 16; j++) {
            let c = cur_row16(ci);
            acca += row16_int(c, ref_row16(ria, sha));
            accb += row16_int(c, ref_row16(rib, shb));
            ci += w4; ria += w4; rib += w4;
        }
        return vec2<f32>(f32(lane_sum(acca)) * K16, f32(lane_sum(accb)) * K16);
    }
    return vec2<f32>(sad16_full(cur, rf, ox, oy, a.x, a.y), sad16_full(cur, rf, ox, oy, b.x, b.y));
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let bx = id.x; let by = id.y; let pi = id.z + P.pad3;
    if (bx >= P.nbxl || by >= P.nbyl || pi >= P.npairs) { return; }
    let cur = slot(pairs[pi * 4u]);
    let rf = slot(pairs[pi * 4u + 1u]);
    let fwd_pi = pairs[pi * 4u + 3u];
    let ox = i32(bx * 8u) - i32(P.offl);
    let oy = i32(by * 8u) - i32(P.offl);
    let nblks = P.nbxl * P.nbyl;
    let fbase = fwd_pi * nblks;

    let f0 = vec2<i32>(vx[fbase + by * P.nbxl + bx], vy[fbase + by * P.nbxl + bx]);
    let wx = clamp(i32(bx) - (f0.x + sign(f0.x) * 4) / 8, 0, i32(P.nbxl) - 1);
    let wy = clamp(i32(by) - (f0.y + sign(f0.y) * 4) / 8, 0, i32(P.nbyl) - 1);
    let f1 = vec2<i32>(vx[fbase + u32(wy) * P.nbxl + u32(wx)], vy[fbase + u32(wy) * P.nbxl + u32(wx)]);
    let c0 = clamp(-f1, vec2(-128), vec2(128));
    let c1 = select(vec2(0, 0), clamp(-f0, vec2(-128), vec2(128)), any(f1 != f0));
    var best = c0;
    var best_s: f32;
    if (all(c0 == c1)) {
        best_s = sad16_full(cur, rf, ox, oy, c0.x, c0.y);
    } else {
        let ss = sad16_pair(cur, rf, ox, oy, c0, c1);
        if (ss.y < ss.x) { best = c1; best_s = ss.y; } else { best_s = ss.x; }
    }
    let o = pi * nblks + by * P.nbxl + bx;
    vx[o] = best.x; vy[o] = best.y; sad_out[o] = best_s;
}

// Block matching on one pyramid level for every (frame, reference) pair.
// Blocks of bsl x bsl every 8 pixels starting at -offl. Predictors: zero, and the
// coarser level's vector (x2) for the block under this one's centre and its four
// neighbours. Then a small-diamond descent and one diagonal polish.
@group(0) @binding(1) var<storage, read> lum: array<u32>;      // this level, 8-bit in fours [T][hl][(wl+3)/4] (see pack.wgsl)
@group(0) @binding(2) var<storage, read> pairs: array<u32>;    // [npairs][2] (cur, ref)
@group(0) @binding(3) var<storage, read> cvx: array<i32>;      // coarser vectors [npairs][nbyc][nbxc]
@group(0) @binding(4) var<storage, read> cvy: array<i32>;
@group(0) @binding(5) var<storage, read_write> vx: array<i32>; // this level [npairs][nbyl][nbxl]
@group(0) @binding(6) var<storage, read_write> vy: array<i32>;
@group(0) @binding(7) var<storage, read_write> sad_out: array<f32>;

// With CUR_TILE, the workgroup's patch of the current frame is loaded once into workgroup memory:
// every candidate re-reads the current block, and all blocks in a workgroup share the current
// frame. 15-20 % faster search on an RTX 2070 SUPER; off elsewhere, because workgroup-memory
// tiles lost on Intel Arc 130V. CUR_TILE and the workgroup shape WX x WY are set at load time;
// the patch is wide enough for 16x16 blocks.
const CUR_TILE: bool = false;
const WX: u32 = 8u;
const WY: u32 = 8u;
const TW: u32 = ((WX - 1u) * 8u + 16u) / 4u;
const TH: u32 = (WY - 1u) * 8u + 16u;
var<workgroup> tile: array<u32, TW * TH>;
var<private> tile_x0: i32;  // patch origin, pixels (a multiple of 4)
var<private> tile_y0: i32;

fn px(f: u32, x: i32, y: i32) -> f32 {
    let cx = clamp(x, 0, i32(P.wl) - 1);
    let cy = clamp(y, 0, i32(P.hl) - 1);
    let v = unpack4x8unorm(lum[lum_at(f, cx / 4, cy)]);
    return v[u32(cx) & 3u] * 102.0;
}

// SAD of the block at (ox, oy) against the reference block moved by (dx, dy), or a value
// >= best when it can't beat best: abs differences are never negative, so the running sum only
// grows and a row-end partial already at or past best decides the comparison exactly.
fn sad(cur: u32, rf: u32, ox: i32, oy: i32, dx: i32, dy: i32, best: f32) -> f32 {
    var s = 0.0;
    let b = i32(P.bsl);
    let bb = f32(b * b);
    let wl = i32(P.wl); let hl = i32(P.hl);
    // Fast path when both blocks (and the reference's extra word) lie inside the padded level:
    // whole words, no clamping, since the padding holds the clamped values. The current block
    // starts on a word; a reference starting `sh` bytes into a word takes each four pixels from
    // two neighbouring words.
    let w4 = lum_w4p();
    let rx = ox + dx;
    if ((ox & 3) == 0 && min(min(ox, rx), min(oy, oy + dy)) >= -LPAD
        && max(ox, rx) + b + 4 <= 4 * i32((P.wl + 3u) / 4u) + LPAD && max(oy, oy + dy) + b <= hl + LPAD) {
        let sh = u32(rx & 3) * 8u;
        var ci = select(lum_at(cur, (ox + LPAD) / 4 - LPADW, oy), u32(oy - tile_y0) * TW + u32(ox - tile_x0) / 4u, CUR_TILE);
        let cstep = select(w4, TW, CUR_TILE);
        var ri = lum_at(rf, (rx + LPAD) / 4 - LPADW, oy + dy);
        let nw = u32(b) / 4u;
        if (b == 16) {
            // Full-resolution blocks: a row is 4 words (5 for the reference), all loaded before
            // any is used so the loads overlap.
            for (var j = 0; j < 16; j++) {
                let r0 = lum[ri]; let r1 = lum[ri + 1u]; let r2 = lum[ri + 2u]; let r3 = lum[ri + 3u]; let r4 = lum[ri + 4u];
                var c: vec4<u32>;
                if (CUR_TILE) { c = vec4(tile[ci], tile[ci + 1u], tile[ci + 2u], tile[ci + 3u]); }
                else { c = vec4(lum[ci], lum[ci + 1u], lum[ci + 2u], lum[ci + 3u]); }
                var r = vec4(r0, r1, r2, r3);
                if (sh != 0u) { r = (r >> vec4(sh)) | (vec4(r1, r2, r3, r4) << vec4(32u - sh)); }
                let d0 = abs(unpack4x8unorm(c.x) - unpack4x8unorm(r.x));
                let d1 = abs(unpack4x8unorm(c.y) - unpack4x8unorm(r.y));
                let d2 = abs(unpack4x8unorm(c.z) - unpack4x8unorm(r.z));
                let d3 = abs(unpack4x8unorm(c.w) - unpack4x8unorm(r.w));
                s += (d0.x + d0.y) + (d0.z + d0.w);
                s += (d1.x + d1.y) + (d1.z + d1.w);
                s += (d2.x + d2.y) + (d2.z + d2.w);
                s += (d3.x + d3.y) + (d3.z + d3.w);
                if (s * 102.0 / bb >= best) { return s * 102.0 / bb; }
                ci += cstep; ri += w4;
            }
            return s * 102.0 / bb;
        }
        if (b == 8) {
            // Coarser levels' 8x8 blocks: 2 words a row (3 for the reference).
            for (var j = 0; j < 8; j++) {
                let r0 = lum[ri]; let r1 = lum[ri + 1u]; let r2 = lum[ri + 2u];
                var c: vec2<u32>;
                if (CUR_TILE) { c = vec2(tile[ci], tile[ci + 1u]); } else { c = vec2(lum[ci], lum[ci + 1u]); }
                var r = vec2(r0, r1);
                if (sh != 0u) { r = (r >> vec2(sh)) | (vec2(r1, r2) << vec2(32u - sh)); }
                let d0 = abs(unpack4x8unorm(c.x) - unpack4x8unorm(r.x));
                let d1 = abs(unpack4x8unorm(c.y) - unpack4x8unorm(r.y));
                s += (d0.x + d0.y) + (d0.z + d0.w);
                s += (d1.x + d1.y) + (d1.z + d1.w);
                if (s * 102.0 / bb >= best) { return s * 102.0 / bb; }
                ci += cstep; ri += w4;
            }
            return s * 102.0 / bb;
        }
        for (var j = 0; j < b; j++) {
            var prev = lum[ri];
            for (var k = 0u; k < nw; k++) {
                let nxt = lum[ri + k + 1u];
                let rw = select((prev >> sh) | (nxt << (32u - sh)), prev, sh == 0u);
                var cw: u32;
                if (CUR_TILE) { cw = tile[ci + k]; } else { cw = lum[ci + k]; }
                let d = abs(unpack4x8unorm(cw) - unpack4x8unorm(rw));
                s += (d.x + d.y) + (d.z + d.w);
                prev = nxt;
            }
            if (s * 102.0 / bb >= best) { return s * 102.0 / bb; }
            ci += cstep; ri += w4;
        }
        return s * 102.0 / bb;
    }
    for (var j = 0; j < b; j++) {
        for (var i = 0; i < b; i++) {
            s += abs(px(cur, ox + i, oy + j) - px(rf, ox + i + dx, oy + j + dy));
        }
        if (s / bb >= best) { return s / bb; }
    }
    return s / bb;
}

// ---- The 8 neighbours of a vector in one pass (16x16 blocks) ----
// The diamond steps score the 4 neighbours of the best vector so far and the polish the 4
// diagonal ones; their reference blocks overlap almost entirely. nbr8 reads the 18 reference rows
// once and keeps 8 sums, each added up in the same order as sad() does, so the values equal
// sad()'s full sums. (sad() may stop early with a partial sum that is already >= best; a full sum
// is too, so every comparison comes out the same.)

// One row's SAD added in sad()'s order.
fn acc_row(s: f32, c: vec4<u32>, r: vec4<u32>) -> f32 {
    var t = s;
    let d0 = abs(unpack4x8unorm(c.x) - unpack4x8unorm(r.x));
    let d1 = abs(unpack4x8unorm(c.y) - unpack4x8unorm(r.y));
    let d2 = abs(unpack4x8unorm(c.z) - unpack4x8unorm(r.z));
    let d3 = abs(unpack4x8unorm(c.w) - unpack4x8unorm(r.w));
    t += (d0.x + d0.y) + (d0.z + d0.w);
    t += (d1.x + d1.y) + (d1.z + d1.w);
    t += (d2.x + d2.y) + (d2.z + d2.w);
    t += (d3.x + d3.y) + (d3.z + d3.w);
    return t;
}

// Four words of pixels starting t bytes (0..5) into the six words w0..w5 (w = w0..w3, v = w4, w5).
fn align4(w: vec4<u32>, v: vec2<u32>, t: u32) -> vec4<u32> {
    let a = select(w, vec4(w.y, w.z, w.w, v.x), t >= 4u);
    let b = select(vec4(w.y, w.z, w.w, v.x), vec4(w.z, w.w, v.x, v.y), t >= 4u);
    let sh = (t & 3u) * 8u;
    return select((a >> vec4(sh)) | (b << vec4(32u - sh)), a, sh == 0u);
}

fn cur_row(cur: u32, ox: i32, oy: i32, j: i32) -> vec4<u32> {
    if (CUR_TILE) {
        let i = u32(oy + j - tile_y0) * TW + u32(ox - tile_x0) / 4u;
        return vec4(tile[i], tile[i + 1u], tile[i + 2u], tile[i + 3u]);
    }
    let i = lum_at(cur, (ox + LPAD) / 4 - LPADW, oy + j);
    return vec4(lum[i], lum[i + 1u], lum[i + 2u], lum[i + 3u]);
}

// True if all 8 neighbours of c (and the six-word reads) lie inside the padded level.
fn nbr_fast(ox: i32, oy: i32, c: vec2<i32>) -> bool {
    let rx = ox + c.x; let ry = oy + c.y;
    return P.bsl == 16u && (ox & 3) == 0 && min(min(ox, rx - 1), min(oy, ry - 1)) >= -LPAD
        && max(ox + 20, rx + 24) <= 4 * i32((P.wl + 3u) / 4u) + LPAD && max(oy, ry + 1) + 16 <= i32(P.hl) + LPAD;
}

// Full SADs of the neighbours of c: .a in the diamond order (1,0), (-1,0), (0,1), (0,-1);
// .b in the diagonal order (1,1), (-1,-1), (1,-1), (-1,1).
struct Nbr { a: vec4<f32>, b: vec4<f32> };
fn nbr8(cur: u32, rf: u32, ox: i32, oy: i32, c: vec2<i32>) -> Nbr {
    let rx = ox + c.x; let ry = oy + c.y;
    let s0 = u32((rx - 1) & 3);                       // bytes into the first word for dx = -1
    var ri = lum_at(rf, (rx - 1 + LPAD) / 4 - LPADW, ry - 1);
    let w4 = lum_w4p();
    var a = vec4(0.0); var b = vec4(0.0);
    var cm = vec4(0u);                                // current row rr - 1
    var c0 = cur_row(cur, ox, oy, 0);                 // current row rr (rr >= 0)
    for (var rr = -1; rr <= 16; rr++) {
        let w = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
        let v = vec2(lum[ri + 4u], lum[ri + 5u]);
        let L = align4(w, v, s0); let M = align4(w, v, s0 + 1u); let R = align4(w, v, s0 + 2u);
        var cp = vec4(0u);                            // current row rr + 1
        if (rr + 1 <= 15) { cp = cur_row(cur, ox, oy, rr + 1); }
        // current row rr + 1 against this reference row: dy = -1
        if (rr <= 14) {
            a.w = acc_row(a.w, cp, M);                // (0, -1)
            if (NBR_DIAG) {
                b.z = acc_row(b.z, cp, R);            // (1, -1)
                b.y = acc_row(b.y, cp, L);            // (-1, -1)
            }
        }
        // current row rr: dy = 0
        if (rr >= 0 && rr <= 15) {
            a.x = acc_row(a.x, c0, R);                // (1, 0)
            a.y = acc_row(a.y, c0, L);                // (-1, 0)
        }
        // current row rr - 1: dy = +1
        if (rr >= 1) {
            a.z = acc_row(a.z, cm, M);                // (0, 1)
            if (NBR_DIAG) {
                b.x = acc_row(b.x, cm, R);            // (1, 1)
                b.w = acc_row(b.w, cm, L);            // (-1, 1)
            }
        }
        if (rr >= 0) { cm = c0; }
        c0 = cp;
        ri += w4;
    }
    return Nbr(a * 102.0 / 256.0, b * 102.0 / 256.0);  // as sad(): s * 102 / bb
}

// NBR8: the diamond steps score their 4 neighbours in one nbr8 pass (8-9 % faster full-resolution
// search on an RTX 2070 SUPER, identical output). NBR_DIAG: the pass also keeps the 4 diagonal
// sums for the polish; that was 17 % slower (twice the arithmetic, no early exit), so it is off.
const NBR8: bool = true;
const NBR_DIAG: bool = false;
const NSEEN: u32 = 16u;
var<private> seen: array<vec2<i32>, 16>;
var<private> nseen: u32 = 0u;

// True if v was scored already (its SAD can't beat best_s, so scoring it again changes nothing).
fn was_seen(v: vec2<i32>) -> bool {
    for (var i = 0u; i < nseen; i++) {
        if (all(seen[i] == v)) { return true; }
    }
    if (nseen < NSEEN) { seen[nseen] = v; nseen++; }
    return false;
}

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>, @builtin(workgroup_id) wid: vec3<u32>,
        @builtin(local_invocation_index) li: u32) {
    let bx = id.x; let by = id.y; let pi = id.z;
    let cur = pairs[pi * 2u]; let rf = pairs[pi * 2u + 1u];
    tile_x0 = i32(wid.x * WX * 8u) - i32(P.offl);
    tile_y0 = i32(wid.y * WY * 8u) - i32(P.offl);
    if (CUR_TILE) {
        let w4 = i32((P.wl + 3u) / 4u);
        for (var i = li; i < TW * TH; i += WX * WY) {
            // clamped into the padded level, whose border repeats the edge pixels
            let gy = clamp(tile_y0 + i32(i / TW), -LPAD, i32(P.hl) + LPAD - 1);
            let gx = clamp((tile_x0 + LPAD) / 4 - LPADW + i32(i % TW), -LPADW, w4 + LPADW - 1);
            tile[i] = lum[lum_at(cur, gx, gy)];
        }
        workgroupBarrier();
    }
    if (bx >= P.nbxl || by >= P.nbyl || pi >= P.npairs) { return; }
    let ox = i32(bx * 8u) - i32(P.offl);
    let oy = i32(by * 8u) - i32(P.offl);
    let lim = 128;
    var best = vec2<i32>(0, 0);
    var best_s = sad(cur, rf, ox, oy, 0, 0, 3.0e38);
    _ = was_seen(best);
    if (P.has_coarse == 1u) {
        let cxb = clamp((ox + i32(P.bsl) / 2) / 2 / 8, 0, i32(P.nbxc) - 1);
        let cyb = clamp((oy + i32(P.bsl) / 2) / 2 / 8, 0, i32(P.nbyc) - 1);
        let offs = array<vec2<i32>, 5>(vec2(0, 0), vec2(-1, 0), vec2(1, 0), vec2(0, -1), vec2(0, 1));
        for (var k = 0u; k < 5u; k++) {
            let qx = clamp(cxb + offs[k].x, 0, i32(P.nbxc) - 1);
            let qy = clamp(cyb + offs[k].y, 0, i32(P.nbyc) - 1);
            let ci = pi * P.nbxc * P.nbyc + u32(qy) * P.nbxc + u32(qx);
            let c = clamp(vec2<i32>(cvx[ci] * 2, cvy[ci] * 2), vec2(-lim), vec2(lim));
            if (was_seen(c)) { continue; }
            let s = sad(cur, rf, ox, oy, c.x, c.y, best_s);
            if (s < best_s) { best_s = s; best = c; }
        }
    }
    let dia = array<vec2<i32>, 4>(vec2(1, 0), vec2(-1, 0), vec2(0, 1), vec2(0, -1));
    let diag = array<vec2<i32>, 4>(vec2(1, 1), vec2(-1, -1), vec2(1, -1), vec2(-1, 1));
    // Neighbour sums from nbr8 for the centre nb_c, when nb_ok. They are for the unclamped
    // neighbours, so a neighbour clamped at the +-lim limit is scored by sad() instead: it is
    // usually the centre, which was seen, but once the seen list is full (search_range >= 5) the
    // centre may not be on it.
    var nb: Nbr; var nb_c = vec2(0, 0); var nb_ok = false;
    for (var it = 0u; it < P.range; it++) {
        let centre = best;
        var improved = false;
        nb_ok = NBR8 && nbr_fast(ox, oy, centre);
        if (nb_ok) { nb = nbr8(cur, rf, ox, oy, centre); nb_c = centre; }
        for (var k = 0u; k < 4u; k++) {
            let c = clamp(centre + dia[k], vec2(-lim), vec2(lim));
            if (was_seen(c)) { continue; }
            var s: f32;
            if (nb_ok && all(c == centre + dia[k])) { s = nb.a[k]; } else { s = sad(cur, rf, ox, oy, c.x, c.y, best_s); }
            if (s < best_s) { best_s = s; best = c; improved = true; }
        }
        if (!improved) { break; }
    }
    let centre = best;
    if (!NBR_DIAG) {
        nb_ok = false;
    } else if (!(nb_ok && all(nb_c == centre))) {
        nb_ok = NBR8 && nbr_fast(ox, oy, centre);
        if (nb_ok) { nb = nbr8(cur, rf, ox, oy, centre); }
    }
    for (var k = 0u; k < 4u; k++) {
        let c = clamp(centre + diag[k], vec2(-lim), vec2(lim));
        if (was_seen(c)) { continue; }
        var s: f32;
        if (nb_ok && all(c == centre + diag[k])) { s = nb.b[k]; } else { s = sad(cur, rf, ox, oy, c.x, c.y, best_s); }
        if (s < best_s) { best_s = s; best = c; }
    }
    let o = pi * P.nbxl * P.nbyl + by * P.nbxl + bx;
    vx[o] = best.x; vy[o] = best.y; sad_out[o] = best_s;
}

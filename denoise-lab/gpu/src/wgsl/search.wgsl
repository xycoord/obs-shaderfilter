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
@group(0) @binding(8) var<storage, read> lum2: array<vec2<u32>>;  // the same buffer as lum, 8 bytes at a time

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

// SAD_INT: the SADs are added up as integers on the packed bytes (absdiff4 below) instead of
// unpacking each byte to a float. VEC_REF: reference rows are read 8 bytes at a time through lum2
// instead of a word at a time. Both are set at load time: on an M1 Pro the search is limited by
// instructions issued rather than by memory, and together they made it 43 % faster there.
const SAD_INT: bool = false;
const SUB_SEARCH: bool = false;
const VEC_REF: bool = false;
const K16: f32 = 102.0 / 255.0 / 256.0;  // integer SAD of a 16x16 block to brightness units per pixel
const K16_SUB: f32 = 102.0 / 255.0 / 128.0; // 8-row subsampled 16x16 block
const K8: f32 = 102.0 / 255.0 / 64.0;

// Per-byte |a - b| of four packed bytes without unpacking them. Bit 7 of the per-byte average of
// ~a and b is set where a < b; flipping those bytes in both words makes every byte difference
// non-negative, so one 32-bit subtraction gives all four with no borrows between them.
fn absdiff4(a: u32, b: u32) -> u32 {
    let na = ~a;
    let lt = ((na & b) + (((na ^ b) >> 1u) & 0x7F7F7F7Fu)) & 0x80808080u;
    let m = (lt << 1u) - (lt >> 7u);                       // 0xFF in the bytes where a < b
    return (a ^ m) - (b ^ m);
}
// A word's four byte differences added into two 16-bit lanes (a 16x16 block's total fits a lane).
// On Nvidia lib.rs swaps these two for dot4U8Packed(d, 0x01010101u) and a plain sum (one dp4a
// instruction a word; full-resolution search 9 % faster on an RTX 2070 SUPER, same totals).
fn lanes(d: u32) -> u32 { return (d & 0x00FF00FFu) + ((d >> 8u) & 0x00FF00FFu); }
fn lane_sum(acc: u32) -> u32 { return (acc & 0xFFFFu) + (acc >> 16u); }

// Four words of pixels starting `sh` bits into word i of lum (a 16x16 block's reference row).
fn ref_row16(i: u32, sh: u32) -> vec4<u32> {
    var w: vec4<u32>; var w5: u32;
    if (VEC_REF) {
        // Words i..i+4 from the three pairs holding them (rows are whole pairs, see common.wgsl).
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
// Two words of pixels starting `sh` bits into word i (an 8x8 block's reference row).
fn ref_row8(i: u32, sh: u32) -> vec2<u32> {
    var w: vec2<u32>; var w3: u32;
    if (VEC_REF) {
        let a = lum2[i >> 1u]; let b = lum2[(i >> 1u) + 1u];
        let odd = (i & 1u) != 0u;
        w = select(a, vec2(a.y, b.x), odd);
        w3 = select(b.x, b.y, odd);
    } else {
        w = vec2(lum[i], lum[i + 1u]); w3 = lum[i + 2u];
    }
    if (sh == 0u) { return w; }
    return (w >> vec2(sh)) | (vec2(w.y, w3) << vec2(32u - sh));
}
// The current block's row: four (16x16) or two (8x8) words starting at i.
fn cur_row16(i: u32) -> vec4<u32> {
    if (CUR_TILE) { return vec4(tile[i], tile[i + 1u], tile[i + 2u], tile[i + 3u]); }
    return vec4(lum[i], lum[i + 1u], lum[i + 2u], lum[i + 3u]);
}
fn cur_row8(i: u32) -> vec2<u32> {
    if (CUR_TILE) { return vec2(tile[i], tile[i + 1u]); }
    return vec2(lum[i], lum[i + 1u]);
}

fn px(f: u32, x: i32, y: i32) -> f32 {
    let cx = clamp(x, 0, i32(P.wl) - 1);
    let cy = clamp(y, 0, i32(P.hl) - 1);
    let v = unpack4x8unorm(lum[lum_at(f, cx / 4, cy)]);
    return v[u32(cx) & 3u] * 102.0;
}

fn row16_int(c: vec4<u32>, r: vec4<u32>) -> u32 {
    return (lanes(absdiff4(c.x, r.x)) + lanes(absdiff4(c.y, r.y)))
         + (lanes(absdiff4(c.z, r.z)) + lanes(absdiff4(c.w, r.w)));
}

// Complementary 8 rows of a 16x16 block averaged with the searched 8 rows (`even_s`) so degrain
// receives the exact 256-pixel SAD for the winning vector.
fn sad_other8(cur: u32, rf: u32, ox: i32, oy: i32, dx: i32, dy: i32, even_s: f32) -> f32 {
    let w4 = lum_w4p();
    let rx = ox + dx;
    let hl = i32(P.hl);
    if ((ox & 3) == 0 && min(min(ox, rx), min(oy, oy + dy)) >= -LPAD
        && max(ox, rx) + 20 <= 4 * i32((P.wl + 3u) / 4u) + LPAD && max(oy, oy + dy) + 16 <= hl + LPAD) {
        let sh = u32(rx & 3) * 8u;
        let cstep = select(w4, TW, CUR_TILE);
        var ci = select(lum_at(cur, (ox + LPAD) / 4 - LPADW, oy), u32(oy - tile_y0) * TW + u32(ox - tile_x0) / 4u, CUR_TILE);
        var ri = lum_at(rf, (rx + LPAD) / 4 - LPADW, oy + dy);
        var acc = 0u;
        for (var j = 0; j < 8; j++) {
            acc += row16_int(cur_row16(ci), ref_row16(ri, sh));
            ci += cstep * 2u; ri += w4 * 2u;
        }
        return 0.5 * (even_s + f32(lane_sum(acc)) * K16_SUB);
    }
    return even_s;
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
            if (SAD_INT && SUB_SEARCH) {
                var acc = 0u;
                let cstep2 = cstep * 2u;
                let w42 = w4 * 2u;
                for (var j = 0; j < 8; j++) {
                    acc += row16_int(cur_row16(ci), ref_row16(ri, sh));
                    let sf = f32(lane_sum(acc)) * K16_SUB;
                    if (sf >= best) { return sf; }
                    ci += cstep2; ri += w42;
                }
                return f32(lane_sum(acc)) * K16_SUB;
            }
            if (SAD_INT) {
                var acc = 0u;
                for (var j = 0; j < 16; j++) {
                    let c = cur_row16(ci); let r = ref_row16(ri, sh);
                    acc += (lanes(absdiff4(c.x, r.x)) + lanes(absdiff4(c.y, r.y)))
                         + (lanes(absdiff4(c.z, r.z)) + lanes(absdiff4(c.w, r.w)));
                    let sf = f32(lane_sum(acc)) * K16;
                    if (sf >= best) { return sf; }
                    ci += cstep; ri += w4;
                }
                return f32(lane_sum(acc)) * K16;
            }
            for (var j = 0; j < 16; j++) {
                let r = ref_row16(ri, sh);
                let c = cur_row16(ci);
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
            if (SAD_INT && SUB_SEARCH) {
                var acc = 0u;
                let cstep2 = cstep * 2u;
                let w42 = w4 * 2u;
                for (var j = 0; j < 8; j++) {
                    acc += row16_int(cur_row16(ci), ref_row16(ri, sh));
                    let sf = f32(lane_sum(acc)) * K16_SUB;
                    if (sf >= best) { return sf; }
                    ci += cstep2; ri += w42;
                }
                return f32(lane_sum(acc)) * K16_SUB;
            }
            if (SAD_INT) {
                var acc = 0u;
                for (var j = 0; j < 8; j++) {
                    let c = cur_row8(ci); let r = ref_row8(ri, sh);
                    acc += lanes(absdiff4(c.x, r.x)) + lanes(absdiff4(c.y, r.y));
                    let sf = f32(lane_sum(acc)) * K8;
                    if (sf >= best) { return sf; }
                    ci += cstep; ri += w4;
                }
                return f32(lane_sum(acc)) * K8;
            }
            for (var j = 0; j < 8; j++) {
                let c = cur_row8(ci); let r = ref_row8(ri, sh);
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

// One row's SAD added in sad()'s order (with SAD_INT, as a whole number of byte steps, exact).
fn acc_row(s: f32, c: vec4<u32>, r: vec4<u32>) -> f32 {
    if (SAD_INT) {
        return s + f32(lane_sum((lanes(absdiff4(c.x, r.x)) + lanes(absdiff4(c.y, r.y)))
                              + (lanes(absdiff4(c.z, r.z)) + lanes(absdiff4(c.w, r.w)))));
    }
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
    if (SAD_INT && SUB_SEARCH && !NBR_DIAG) {
        let shm = u32(rx & 3) * 8u;
        var rim = lum_at(rf, (rx + LPAD) / 4 - LPADW, ry - 1);
        var M_prev = ref_row16(rim, shm);
        rim += w4 * 2u;
        ri += w4; // row ry + 0
        var au = vec4(0u);
        for (var k = 0; k < 8; k++) {
            let ck = cur_row(cur, ox, oy, k * 2);
            au.w += row16_int(ck, M_prev);
            let w = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
            let v = vec2(lum[ri + 4u], lum[ri + 5u]);
            let L = align4(w, v, s0);
            let R = align4(w, v, s0 + 2u);
            au.x += row16_int(ck, R);
            au.y += row16_int(ck, L);
            let M_next = ref_row16(rim, shm);
            au.z += row16_int(ck, M_next);
            M_prev = M_next;
            ri += w4 * 2u;
            rim += w4 * 2u;
        }
        let af = vec4<f32>(f32(lane_sum(au.x)), f32(lane_sum(au.y)), f32(lane_sum(au.z)), f32(lane_sum(au.w)));
        return Nbr(af * K16_SUB, vec4(0.0));
    }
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
    if (SAD_INT) { return Nbr(a * K16, b * K16); }      // as sad()
    return Nbr(a * 102.0 / 256.0, b * 102.0 / 256.0);  // as sad(): s * 102 / bb
}

// The 4 diagonal neighbours of c alone, in nbr8's diagonal order (1,1), (-1,-1), (1,-1), (-1,1),
// for the final polish: one pass over the 18 reference rows instead of four sad() calls.
fn diag4(cur: u32, rf: u32, ox: i32, oy: i32, c: vec2<i32>) -> vec4<f32> {
    let rx = ox + c.x; let ry = oy + c.y;
    let s0 = u32((rx - 1) & 3);
    var ri = lum_at(rf, (rx - 1 + LPAD) / 4 - LPADW, ry - 1);
    let w4 = lum_w4p();
    if (SAD_INT && SUB_SEARCH) {
        let w0 = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
        let v0 = vec2(lum[ri + 4u], lum[ri + 5u]);
        var L_prev = align4(w0, v0, s0);
        var R_prev = align4(w0, v0, s0 + 2u);
        ri += w4 * 2u;
        var bu = vec4(0u);
        for (var k = 0; k < 8; k++) {
            let ck = cur_row(cur, ox, oy, k * 2);
            bu.z += row16_int(ck, R_prev);
            bu.y += row16_int(ck, L_prev);
            let w = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
            let v = vec2(lum[ri + 4u], lum[ri + 5u]);
            let L_next = align4(w, v, s0);
            let R_next = align4(w, v, s0 + 2u);
            bu.x += row16_int(ck, R_next);
            bu.w += row16_int(ck, L_next);
            L_prev = L_next;
            R_prev = R_next;
            ri += w4 * 2u;
        }
        let bf = vec4<f32>(f32(lane_sum(bu.x)), f32(lane_sum(bu.y)), f32(lane_sum(bu.z)), f32(lane_sum(bu.w)));
        return bf * K16_SUB;
    }
    var b = vec4(0.0);
    var cm = vec4(0u);
    var c0 = cur_row(cur, ox, oy, 0);
    for (var rr = -1; rr <= 16; rr++) {
        let w = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
        let v = vec2(lum[ri + 4u], lum[ri + 5u]);
        let L = align4(w, v, s0); let R = align4(w, v, s0 + 2u);
        var cp = vec4(0u);
        if (rr + 1 <= 15) { cp = cur_row(cur, ox, oy, rr + 1); }
        if (rr <= 14) { b.z = acc_row(b.z, cp, R); b.y = acc_row(b.y, cp, L); }   // (1, -1), (-1, -1)
        if (rr >= 1) { b.x = acc_row(b.x, cm, R); b.w = acc_row(b.w, cm, L); }    // (1, 1), (-1, 1)
        if (rr >= 0) { cm = c0; }
        c0 = cp;
        ri += w4;
    }
    if (SAD_INT) { return b * K16; }
    return b * 102.0 / 256.0;
}

// ---- The same for the coarser levels' 8x8 blocks (integer SADs only) ----
// The 4 diamond neighbours of c in one pass over the 10 reference rows, each row's 10 pixels from
// one four-word read. Integer sums are exact in any order, so the totals equal sad()'s.
fn nbr_fast8(ox: i32, oy: i32, c: vec2<i32>) -> bool {
    let rx = ox + c.x; let ry = oy + c.y;
    return SAD_INT && P.bsl == 8u && (ox & 3) == 0 && min(min(ox, rx - 1), min(oy, ry - 1)) >= -LPAD
        && max(ox + 12, rx + 20) <= 4 * i32((P.wl + 3u) / 4u) + LPAD && max(oy, ry + 1) + 8 <= i32(P.hl) + LPAD;
}
// Two words of pixels starting t bytes (0..5) into the four words w.
fn align2(w: vec4<u32>, t: u32) -> vec2<u32> {
    let a = select(w.xy, w.yz, t >= 4u);
    let b = select(w.yz, w.zw, t >= 4u);
    let sh = (t & 3u) * 8u;
    return select((a >> vec2(sh)) | (b << vec2(32u - sh)), a, sh == 0u);
}
fn row8(c: vec2<u32>, r: vec2<u32>) -> u32 { return lane_sum(lanes(absdiff4(c.x, r.x)) + lanes(absdiff4(c.y, r.y))); }
fn cur_row2(cur: u32, ox: i32, oy: i32, j: i32) -> vec2<u32> {
    if (CUR_TILE) {
        let i = u32(oy + j - tile_y0) * TW + u32(ox - tile_x0) / 4u;
        return vec2(tile[i], tile[i + 1u]);
    }
    let i = lum_at(cur, (ox + LPAD) / 4 - LPADW, oy + j);
    return vec2(lum[i], lum[i + 1u]);
}
fn nbr4_8(cur: u32, rf: u32, ox: i32, oy: i32, c: vec2<i32>) -> vec4<f32> {
    let rx = ox + c.x; let ry = oy + c.y;
    let s0 = u32((rx - 1) & 3);
    var ri = lum_at(rf, (rx - 1 + LPAD) / 4 - LPADW, ry - 1);
    let w4 = lum_w4p();
    var a = vec4(0u);
    var cm = vec2(0u);
    var c0 = cur_row2(cur, ox, oy, 0);
    for (var rr = -1; rr <= 8; rr++) {
        let w = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
        let L = align2(w, s0); let M = align2(w, s0 + 1u); let R = align2(w, s0 + 2u);
        var cp = vec2(0u);
        if (rr + 1 <= 7) { cp = cur_row2(cur, ox, oy, rr + 1); }
        if (rr <= 6) { a.w += row8(cp, M); }                        // (0, -1)
        if (rr >= 0 && rr <= 7) { a.x += row8(c0, R); a.y += row8(c0, L); }  // (1, 0), (-1, 0)
        if (rr >= 1) { a.z += row8(cm, M); }                        // (0, 1)
        if (rr >= 0) { cm = c0; }
        c0 = cp;
        ri += w4;
    }
    return vec4<f32>(a) * K8;
}
// The 4 diagonal neighbours of c for 8x8 blocks, in diag4's order.
fn diag4_8(cur: u32, rf: u32, ox: i32, oy: i32, c: vec2<i32>) -> vec4<f32> {
    let rx = ox + c.x; let ry = oy + c.y;
    let s0 = u32((rx - 1) & 3);
    var ri = lum_at(rf, (rx - 1 + LPAD) / 4 - LPADW, ry - 1);
    let w4 = lum_w4p();
    var b = vec4(0u);
    var cm = vec2(0u);
    var c0 = cur_row2(cur, ox, oy, 0);
    for (var rr = -1; rr <= 8; rr++) {
        let w = vec4(lum[ri], lum[ri + 1u], lum[ri + 2u], lum[ri + 3u]);
        let L = align2(w, s0); let R = align2(w, s0 + 2u);
        var cp = vec2(0u);
        if (rr + 1 <= 7) { cp = cur_row2(cur, ox, oy, rr + 1); }
        if (rr <= 6) { b.z += row8(cp, R); b.y += row8(cp, L); }   // (1, -1), (-1, -1)
        if (rr >= 1) { b.x += row8(cm, R); b.w += row8(cm, L); }   // (1, 1), (-1, 1)
        if (rr >= 0) { cm = c0; }
        c0 = cp;
        ri += w4;
    }
    return vec4<f32>(b) * K8;
}

// NBR8: the diamond steps score their 4 neighbours in one nbr8 pass (8-9 % faster full-resolution
// search on an RTX 2070 SUPER, identical output). NBR_DIAG: the pass also keeps the 4 diagonal
// sums for the polish; that was 17 % slower (twice the arithmetic, no early exit), so it is off.
// On an M1 Pro NBR8 was slower with float sums and 11 % faster with SAD_INT; NBR_DIAG 30 % slower.
// With NBR8, the polish scores its 4 diagonals in one diag4 pass instead (full-resolution search
// 436 -> 412 ms on a real 4K chunk on an RTX 2070 SUPER), and with SAD_INT the coarser levels' 8x8
// blocks get the same two passes (nbr4_8, diag4_8: coarser levels 111 -> 79 ms). Same output: the
// sums equal sad()'s. DIAG16 = false keeps the 16x16 blocks' polish on sad() (Metal: the diag4 pass
// made the full-resolution search 4 % slower on an M1 Pro, 84.6 -> 88.2 ms on scene C at 1080p;
// the 8x8 passes stay, coarser levels 13.2 -> 11.2 ms).
const NBR8: bool = true;
const DIAG16: bool = true;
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
    // pairs: (current, reference, the pair one frame nearer or none) per pair; a dispatch may cover
    // pairs from P.pad3 on (lib.rs's GIGDENOISE_CHAIN groups them by distance)
    let bx = id.x; let by = id.y; let pi = id.z + P.pad3;
    let cur = slot(pairs[pi * 3u]); let rf = slot(pairs[pi * 3u + 1u]);   // the frames' slots (see slot())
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
    let oy0 = i32(by * 8u) - i32(P.offl);
    let p_cur = pairs[pi * 3u];
    let p_ref = pairs[pi * 3u + 1u];
    let pair_d = u32(abs(i32(p_ref) - i32(p_cur)));
    let pair_side = u32(p_ref > p_cur);
    let row_off = select(0, i32((bx ^ by ^ pair_d ^ pair_side) & 1u), SUB_SEARCH && SAD_INT && P.bsl == 16u);
    let oy = oy0 + row_off;
    let lim = 128;
    var best = vec2<i32>(0, 0);
    var best_s = sad(cur, rf, ox, oy, 0, 0, 3.0e38);
    _ = was_seen(best);
    if (P.has_coarse == 1u) {
        let cxb = clamp((ox + i32(P.bsl) / 2) / 2 / 8, 0, i32(P.nbxc) - 1);
        let cyb = clamp((oy0 + i32(P.bsl) / 2) / 2 / 8, 0, i32(P.nbyc) - 1);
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
    var max_it = P.range;
    if ((P.pad4 & 1u) == 1u) {
        // Seeded from the pair one frame nearer (already searched, this level): its vector for this
        // block, and that vector scaled to this pair's distance.
        let pv = pairs[pi * 3u + 2u];
        if (pv != 0xffffffffu) {
            let qi = pv * P.nbxl * P.nbyl + by * P.nbxl + bx;
            let v1 = vec2<i32>(vx[qi], vy[qi]);
            let d = i32(pair_d);
            let num = v1 * d;
            let v2 = (num + sign(num) * ((d - 1) / 2)) / (d - 1);   // rounded, half away from 0
            if (SUB_SEARCH && SAD_INT) {
                if (d >= 3 && P.bsl == 16u) { max_it = max(1u, P.range / 2u); }
                let c1 = clamp(v1, vec2(-lim), vec2(lim));
                if (any(c1 != best) && !was_seen(c1)) {
                    let s = sad(cur, rf, ox, oy, c1.x, c1.y, best_s);
                    if (s < best_s) { best_s = s; best = c1; }
                }
                let c2 = clamp(v2, vec2(-lim), vec2(lim));
                if (any(c2 != best) && any(c2 != c1) && !was_seen(c2)) {
                    let s = sad(cur, rf, ox, oy, c2.x, c2.y, best_s);
                    if (s < best_s) { best_s = s; best = c2; }
                }
            } else {
                for (var k = 0u; k < 2u; k++) {
                    let c = clamp(select(v1, v2, k == 1u), vec2(-lim), vec2(lim));
                    if (was_seen(c)) { continue; }
                    let s = sad(cur, rf, ox, oy, c.x, c.y, best_s);
                    if (s < best_s) { best_s = s; best = c; }
                }
            }
        }
    }
    let dia = array<vec2<i32>, 4>(vec2(1, 0), vec2(-1, 0), vec2(0, 1), vec2(0, -1));
    let diag = array<vec2<i32>, 4>(vec2(1, 1), vec2(-1, -1), vec2(1, -1), vec2(-1, 1));
    // Neighbour sums from nbr8 for the centre nb_c, when nb_ok. They are for the unclamped
    // neighbours, so a neighbour clamped at the +-lim limit is scored by sad() instead: it is
    // usually the centre, which was seen, but once the seen list is full (search_range >= 5) the
    // centre may not be on it.
    var nb: Nbr; var nb_c = vec2(0, 0); var nb_ok = false;
    for (var it = 0u; it < max_it; it++) {
        let centre = best;
        var improved = false;
        nb_ok = NBR8 && nbr_fast(ox, oy, centre);
        if (nb_ok) { nb = nbr8(cur, rf, ox, oy, centre); nb_c = centre; }
        else if (NBR8 && nbr_fast8(ox, oy, centre)) { nb.a = nbr4_8(cur, rf, ox, oy, centre); nb_c = centre; nb_ok = true; }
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
    // P.pad4 bit 2 (polish=False, the clip tool's faster presets): no final check of the four
    // diagonal neighbours.
    if ((P.pad4 & 2u) != 0u) {
        if (SUB_SEARCH && SAD_INT && P.bsl == 16u) { best_s = sad_other8(cur, rf, ox, oy0 + (1 - row_off), best.x, best.y, best_s); }
        let o = pi * P.nbxl * P.nbyl + by * P.nbxl + bx;
        vx[o] = best.x; vy[o] = best.y; sad_out[o] = best_s;
        return;
    }
    if (!NBR_DIAG) {
        nb_ok = NBR8 && DIAG16 && nbr_fast(ox, oy, centre);
        if (nb_ok) { nb.b = diag4(cur, rf, ox, oy, centre); }
        else if (NBR8 && nbr_fast8(ox, oy, centre)) { nb.b = diag4_8(cur, rf, ox, oy, centre); nb_ok = true; }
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
    if (SUB_SEARCH && SAD_INT && P.bsl == 16u) { best_s = sad_other8(cur, rf, ox, oy0 + (1 - row_off), best.x, best.y, best_s); }
    let o = pi * P.nbxl * P.nbyl + by * P.nbxl + bx;
    vx[o] = best.x; vy[o] = best.y; sad_out[o] = best_s;
}

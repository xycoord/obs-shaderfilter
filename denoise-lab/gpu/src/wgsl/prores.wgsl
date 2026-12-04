// ProRes 422 encoding on the GPU, bit for bit what ffmpeg's prores_aw writes (libavcodec/
// proresenc_anatoliy.c, ffmpeg 8.0; progressive, 4:2:2, no alpha), so a frame comes back from the
// card as its ~1.3 MB packet instead of 33 MB of 4K planes, and no CPU encoder runs. See prores.rs.
//
// prores_aw codes a frame as slices of up to 8 macroblocks (16x16), 8x8 integer DCTs
// (ff_jpeg_fdct_islow_10), and adaptive Rice/exp-Golomb codes. The one sequential part is its rate
// control: each slice starts at the quantiser the previous slice ended on and steps it up or down
// until its size lies inside a band. So:
//   pr_dct    the DCTs, coefficients stored per slice plane in coding order (scan index i, block b),
//             two 16-bit coefficients a word;
//   pr_count  every slice plane's coded size at every quantiser in the profile's range, a workgroup
//             a slice plane and quantiser;
//   pr_mark, pr_args   the slices whose other quantisers rate control can need (see pr_mark);
//   pr_scan   per frame: each slice's quantiser as a map from the one it starts on to the one it ends
//             on, the maps chained by a parallel scan, then each slice's offset;
//   pr_write  the codes, a workgroup a slice plane, each thread's bits at its offset.

struct PR {
    w: u32, h: u32, mbw: u32, mbh: u32,
    nsl: u32, spr: u32, nq: u32, frame_words: u32,
    in_off: u32, coef_frame: u32, cap_words: u32, qs: u32,
    bitrate: u32, out_off: u32, hdr_words: u32, mode: u32,
    sel_off: u32, nfr: u32, no_list: u32, map_off: u32,
};
@group(0) @binding(0) var<uniform> U: PR;
// 4:2:2 planes as final_yuv.wgsl writes them: per frame Y [h][w], U [h][w/2], V [h][w/2], u16 pairs
@group(0) @binding(1) var<storage, read> planes: array<u32>;
// coefficients, two a word (coef_frame coefficients a frame)
@group(0) @binding(2) var<storage, read_write> coef: array<u32>;
// [0,64) scan, [64,128) its inverse, [128,135) DC codebooks, [135,151) run codebooks,
// [151,161) level codebooks, [161,225) luma quantiser matrix, [225,289) chroma
@group(0) @binding(3) var<storage, read> tab: array<u32>;
// per macroblock column: slice index in the row, its first column, its macroblocks; then per slice
// of a row: first column, macroblocks
@group(0) @binding(4) var<storage, read> rowtab: array<u32>;
// per frame, slice, quantiser, plane: coded bytes
@group(0) @binding(5) var<storage, read_write> sizes: array<u32>;
// per frame and slice: byte offset of the slice in the slice data, quantiser index; then from
// sel_off per frame and slice: 1 if the slice is listed; from map_off per frame and slice: its map
// (slice_map) for the scan's first pass
@group(0) @binding(6) var<storage, read_write> info: array<u32>;
// per frame, cap_words words from out_off: the packet (zeroed beforehand)
@group(0) @binding(7) var<storage, read_write> outw: array<atomic<u32>>;
// the frame and picture header with the size fields zero (hdr_words words)
@group(0) @binding(8) var<storage, read> hdr: array<u32>;
// 0 listed slices, 1 "the list wasn't enough", 4-6, 8-10, 12-14 indirect dispatch sizes (zeroed beforehand)
@group(0) @binding(9) var<storage, read_write> ctl: array<atomic<u32>, 16>;
// (frame << 16) | slice of the listed slices
@group(0) @binding(10) var<storage, read_write> list: array<u32>;
// per frame, slice plane and thread, pr_count's at the first quantiser for pr_write: the stretch's
// starting state and its bits (see pack_start)
@group(0) @binding(11) var<storage, read_write> starts: array<u32>;

const FIRST_DC_CB: u32 = 0xB8u;

// The slice's place: (row, first column, macroblocks).
fn slice_geom(s: u32) -> vec3<u32> {
    let si = s % U.spr;
    return vec3<u32>(s / U.spr, rowtab[3u * U.mbw + 2u * si], rowtab[3u * U.mbw + 2u * si + 1u]);
}

// Coefficient index of slice plane p's first coefficient (slice at column sx of row my); coefficient
// i of block b follows at + i * (blocks) + b.
fn plane_base(f: u32, p: u32, my: u32, sx: u32) -> u32 {
    let n4 = U.mbw * U.mbh * 256u;    // luma coefficients a frame (4 blocks a macroblock)
    let bpm = select(2u, 4u, p == 0u);
    var pb = 0u;
    if (p == 1u) { pb = n4; } else if (p == 2u) { pb = n4 + n4 / 2u; }
    return f * U.coef_frame + pb + (my * U.mbw + sx) * bpm * 64u;
}

// --- DCT ------------------------------------------------------------------------------------------

// 32 blocks of 64 at a stride of 65 (no two lanes' rows in the same memory bank); then the
// coefficients in coding order (2048)
var<workgroup> sh: array<i32, 2080>;

fn i16w(x: i32) -> i32 { return (x << 16u) >> 16u; }
fn descale(x: i32, n: u32) -> i32 { return (x + (1 << (n - 1u))) >> n; }

fn sample(f: u32, p: u32, x: u32, y: u32) -> i32 {
    let cw = U.w / 2u;
    let yy = min(y, U.h - 1u);
    var idx: u32;
    if (p == 0u) {
        idx = yy * U.w + min(x, U.w - 1u);
    } else {
        idx = U.w * U.h + (p - 1u) * (U.h * cw) + yy * cw + min(x, cw - 1u);
    }
    let wd = planes[U.in_off + f * U.frame_words + (idx >> 1u)];
    return i32((wd >> ((idx & 1u) * 16u)) & 0xFFFFu);
}

// One workgroup per slice and half (luma; chroma), 32 blocks of it by 8 rows (then columns):
// thread j + 32 r. Luma blocks go 4 a macroblock (left-top, right-top, left-bottom, right-bottom);
// chroma U blocks at j < 16, V at j >= 16, 2 a macroblock (top, bottom). The coefficients are put in
// coding order in workgroup memory and written out a word (two) per thread at a time.
@compute @workgroup_size(256, 1, 1)
fn pr_dct(@builtin(local_invocation_index) li: u32, @builtin(workgroup_id) wid: vec3<u32>,
          @builtin(num_workgroups) nwg: vec3<u32>) {
    let f = wid.z;
    let wg = wid.x + wid.y * nwg.x;
    let s = wg / 2u;
    let half = wg % 2u;
    if (s >= U.nsl) { return; }
    let g = slice_geom(s);
    let j = li % 32u;
    let r = li / 32u;
    var p = 0u;
    var b = j;
    var nb = 4u * g.z;
    if (half == 1u) {
        nb = 2u * g.z;
        if (j < 16u) { p = 1u; } else { p = 2u; b = j - 16u; }
    }
    let valid = b < nb;
    var x0: u32; var y0: u32;
    if (p == 0u) {
        x0 = (g.y + b / 4u) * 16u + (b & 1u) * 8u;
        y0 = g.x * 16u + ((b >> 1u) & 1u) * 8u;
    } else {
        x0 = (g.y + b / 2u) * 8u;
        y0 = g.x * 16u + (b & 1u) * 8u;
    }
    if (valid) {
        // row pass (CONST_BITS 13, PASS1_BITS 1)
        let d0 = sample(f, p, x0, y0 + r); let d1 = sample(f, p, x0 + 1u, y0 + r);
        let d2 = sample(f, p, x0 + 2u, y0 + r); let d3 = sample(f, p, x0 + 3u, y0 + r);
        let d4 = sample(f, p, x0 + 4u, y0 + r); let d5 = sample(f, p, x0 + 5u, y0 + r);
        let d6 = sample(f, p, x0 + 6u, y0 + r); let d7 = sample(f, p, x0 + 7u, y0 + r);
        let t0 = d0 + d7; let t7 = d0 - d7; let t1 = d1 + d6; let t6 = d1 - d6;
        let t2 = d2 + d5; let t5 = d2 - d5; let t3 = d3 + d4; let t4 = d3 - d4;
        let t10 = t0 + t3; let t13 = t0 - t3; let t11 = t1 + t2; let t12 = t1 - t2;
        let o = j * 65u + r * 8u;
        sh[o + 0u] = i16w((t10 + t11) * 2);
        sh[o + 4u] = i16w((t10 - t11) * 2);
        let z1 = (t12 + t13) * 4433;
        sh[o + 2u] = i16w(descale(z1 + t13 * 6270, 12u));
        sh[o + 6u] = i16w(descale(z1 - t12 * 15137, 12u));
        let y1 = t4 + t7; let y2 = t5 + t6; var y3 = t4 + t6; var y4 = t5 + t7;
        let z5 = (y3 + y4) * 9633;
        let u4 = t4 * 2446; let u5 = t5 * 16819; let u6 = t6 * 25172; let u7 = t7 * 12299;
        let w1 = y1 * -7373; let w2 = y2 * -20995;
        y3 = y3 * -16069 + z5; y4 = y4 * -3196 + z5;
        sh[o + 7u] = i16w(descale(u4 + w1 + y3, 12u));
        sh[o + 5u] = i16w(descale(u5 + w2 + y4, 12u));
        sh[o + 3u] = i16w(descale(u6 + w2 + y3, 12u));
        sh[o + 1u] = i16w(descale(u7 + w1 + y4, 12u));
    }
    workgroupBarrier();
    // column pass: thread j + 32 c takes column c of block j; results stay scaled by 8 (OUT_SHIFT 2)
    let c = r;
    var r0 = 0; var r1 = 0; var r2 = 0; var r3 = 0; var r4 = 0; var r5 = 0; var r6 = 0; var r7 = 0;
    if (valid) {
        let o = j * 65u + c;
        let d0 = sh[o]; let d1 = sh[o + 8u]; let d2 = sh[o + 16u]; let d3 = sh[o + 24u];
        let d4 = sh[o + 32u]; let d5 = sh[o + 40u]; let d6 = sh[o + 48u]; let d7 = sh[o + 56u];
        let t0 = d0 + d7; let t7 = d0 - d7; let t1 = d1 + d6; let t6 = d1 - d6;
        let t2 = d2 + d5; let t5 = d2 - d5; let t3 = d3 + d4; let t4 = d3 - d4;
        let t10 = t0 + t3; let t13 = t0 - t3; let t11 = t1 + t2; let t12 = t1 - t2;
        r0 = i16w(descale(t10 + t11, 2u));
        r4 = i16w(descale(t10 - t11, 2u));
        let z1 = (t12 + t13) * 4433;
        r2 = i16w(descale(z1 + t13 * 6270, 15u));
        r6 = i16w(descale(z1 - t12 * 15137, 15u));
        let y1 = t4 + t7; let y2 = t5 + t6; var y3 = t4 + t6; var y4 = t5 + t7;
        let z5 = (y3 + y4) * 9633;
        let u4 = t4 * 2446; let u5 = t5 * 16819; let u6 = t6 * 25172; let u7 = t7 * 12299;
        let w1 = y1 * -7373; let w2 = y2 * -20995;
        y3 = y3 * -16069 + z5; y4 = y4 * -3196 + z5;
        r7 = i16w(descale(u4 + w1 + y3, 15u));
        r5 = i16w(descale(u5 + w2 + y4, 15u));
        r3 = i16w(descale(u6 + w2 + y3, 15u));
        r1 = i16w(descale(u7 + w1 + y4, 15u));
    }
    workgroupBarrier();
    if (valid) {
        // coding order: natural index k*8 + c is scan index tab[64 + k*8 + c]; U then V in chroma
        let o = select(0u, 64u * nb, p == 2u);
        sh[o + tab[64u + c] * nb + b] = r0;
        sh[o + tab[72u + c] * nb + b] = r1;
        sh[o + tab[80u + c] * nb + b] = r2;
        sh[o + tab[88u + c] * nb + b] = r3;
        sh[o + tab[96u + c] * nb + b] = r4;
        sh[o + tab[104u + c] * nb + b] = r5;
        sh[o + tab[112u + c] * nb + b] = r6;
        sh[o + tab[120u + c] * nb + b] = r7;
    }
    workgroupBarrier();
    // out, two coefficients a word (plane bases and 64 * blocks are even)
    let words = 32u * nb;                       // a plane's words
    let nw = select(words, 2u * words, half == 1u);
    for (var k = li; k < nw; k += 256u) {
        var pp = select(0u, 1u, half == 1u);
        var kk = k;
        if (half == 1u && k >= words) { pp = 2u; kk = k - words; }
        let v = (u32(sh[2u * k]) & 0xFFFFu) | (u32(sh[2u * k + 1u]) << 16u);
        coef[plane_base(f, pp, g.x, g.y) / 2u + kk] = v;
    }
}

// --- codes ------------------------------------------------------------------------------------------

// The codeword for val in codebook cb as (length, bits): Rice below the switch, exp-Golomb above.
fn vlc(cb: u32, val: u32) -> vec2<u32> {
    let sw = (cb & 3u) + 1u;
    let rice = cb >> 5u;
    let ex = (cb >> 2u) & 7u;
    let sv = sw << rice;
    if (val >= sv) {
        let v = val - sv + (1u << ex);
        let e = firstLeadingBit(v);
        return vec2<u32>(2u * e - ex + sw + 1u, v);
    }
    return vec2<u32>((val >> rice) + 1u + rice, (1u << rice) | (val & ((1u << rice) - 1u)));
}

fn make_code(x: i32) -> u32 { return u32((x << 1u) ^ (x >> 31u)); }

// a / d for a < 2^15, from a float estimate (within one) and a correction: exact.
fn udiv(a: u32, d: u32, rd: f32) -> u32 {
    var q = u32(f32(a) * rd);
    if (q * d > a) { q -= 1u; }
    if ((q + 1u) * d <= a) { q += 1u; }
    return q;
}

// Bit writer: words of the packet, big-endian bit order, OR-ed in (two slice planes can share a word).
var<private> acc: u32;
var<private> nacc: u32;
var<private> wpos: u32;
var<private> wend: u32;

fn bswap(x: u32) -> u32 {
    return (x << 24u) | ((x & 0xFF00u) << 8u) | ((x >> 8u) & 0xFF00u) | (x >> 24u);
}

fn flush_word() {
    if (wpos < wend) { atomicOr(&outw[wpos], bswap(acc)); }
    wpos += 1u;
}

fn put(c: vec2<u32>) {
    let n = nacc + c.x;
    if (n < 32u) {
        acc |= c.y << (32u - n);
        nacc = n;
    } else {
        let rem = n - 32u;
        acc |= c.y >> rem;
        flush_word();
        acc = select(0u, c.y << (32u - rem), rem > 0u);
        nacc = rem;
    }
}

fn put_byte(byte_at: u32, v: u32) {
    let wi = byte_at / 4u;
    if (wi < wend) { atomicOr(&outw[wi], (v & 0xFFu) << ((byte_at % 4u) * 8u)); }
}

// ff_prores_run_to_cb and ff_prores_level_to_cb as arithmetic (no table reads per coefficient)
fn run_cb(r: u32) -> u32 {
    if (r < 2u) { return 0x06u; }
    if (r < 4u) { return 0x05u; }
    if (r == 4u) { return 0x04u; }
    if (r < 9u) { return 0x29u; }
    if (r < 15u) { return 0x28u; }
    return 0x4Cu;
}
fn level_cb(l: u32) -> u32 {
    if (l == 0u || l == 4u) { return 0x04u; }
    if (l == 1u) { return 0x0Au; }
    if (l == 2u) { return 0x05u; }
    if (l == 3u) { return 0x06u; }
    if (l < 9u) { return 0x28u; }
    return 0x4Cu;
}

// AC coding state: the last nonzero coefficient's position, run and level (the codebooks follow them)
var<private> last: i32;
var<private> prev_run: u32;
var<private> prev_level: u32;

// AC coefficient c at position pos (of the slice plane's coding order), quantiser qm: its bits.
fn ac(c: i32, pos: i32, qm: u32, rq: f32, wr: bool) -> u32 {
    let a = u32(abs(c));
    if (a < qm) { return 0u; }
    let level = udiv(a, qm, rq);
    let run = u32(pos - last - 1);
    let c1 = vlc(run_cb(prev_run), run);
    let c2 = vlc(level_cb(prev_level), level - 1u);
    if (wr) { put(c1); put(vec2<u32>(c2.x + 1u, (c2.y << 1u) | select(0u, 1u, c < 0))); }
    prev_run = min(run, 15u);
    prev_level = min(level, 9u);
    last = pos;
    return c1.x + c2.x + 1u;
}

fn lo16(w: u32) -> i32 { return i32(w << 16u) >> 16u; }
fn hi16(w: u32) -> i32 { return i32(w) >> 16u; }

// A slice plane is coded by a workgroup of 64: thread t takes the AC coefficients of scan index t + 1
// (one a block: a stretch of the coding order) and, for t < blocks, block t's DC. A DC code depends
// only on the two before it, so those go in parallel. An AC code depends on the nonzero coefficient
// before it (its position, run and level), so each thread first finds its stretch's last two nonzero
// coefficients, the threads share them, and each starts its stretch where the one before left off.
var<workgroup> w_last: array<i32, 64>;          // per stretch: its last nonzero position, or -1
var<workgroup> w_run: array<u32, 64>;           // that coefficient's run (to 15) and level (to 9)
var<workgroup> w_lev: array<u32, 64>;
var<workgroup> w_scan: array<vec2<u32>, 64>;    // DC bits, AC bits
var<workgroup> w_sum: atomic<u32>;

struct Plane { base: u32, nb: u32, nw: u32, qo: u32 };

fn plane_at(f: u32, s: u32, p: u32) -> Plane {
    let g = slice_geom(s);
    let nb = g.z * select(2u, 4u, p == 0u);
    return Plane(plane_base(f, p, g.x, g.y) / 2u, nb, nb / 2u, select(225u, 161u, p == 0u));
}

fn dc_at(pl: Plane, b: u32, scale: i32) -> i32 {
    let wd = coef[pl.base + b / 2u];
    return (select(lo16(wd), hi16(wd), (b & 1u) == 1u) - 0x4000) / scale;
}

// Block b's DC code (prores_aw's encode_dcs): the first absolute, the rest as differences whose sign
// follows the difference before, in a codebook chosen by the code before.
fn dc_code(pl: Plane, b: u32, qp: u32) -> vec2<u32> {
    let scale = i32(tab[pl.qo] * qp);
    let d0 = dc_at(pl, b, scale);
    if (b == 0u) { return vlc(FIRST_DC_CB, make_code(d0)); }
    let d1 = dc_at(pl, b - 1u, scale);
    var sgn = 0;
    var cb = 5u;
    if (b >= 2u) {
        let d2 = dc_at(pl, b - 2u, scale);
        let pd = d1 - d2;
        sgn = pd >> 31u;
        var s2 = 0;
        if (b >= 3u) { s2 = (d2 - dc_at(pl, b - 3u, scale)) >> 31u; }
        cb = min(make_code((pd ^ s2) - s2), 6u);
    }
    let delta = d0 - d1;
    return vlc(tab[128u + cb], make_code((delta ^ sgn) - sgn));
}

// Sets thread t's AC starting state (last, prev_run, prev_level); every thread of the workgroup calls
// it (it has barriers). Returns whether stretch t has a nonzero coefficient.
fn stretch_start(pl: Plane, t: u32, qp: u32) -> bool {
    var lastp = -1;
    var lastp2 = -1;
    var lasta = 0u;
    var qm = 1u;
    if (t < 63u) {
        let i = t + 1u;
        qm = tab[pl.qo + tab[i]] * qp;
        let qmi = i32(qm);
        let row = pl.base + i * pl.nw;
        let pos0 = i32(t * pl.nb);
        var k = pl.nw;
        loop {
            if (k == 0u || lastp2 >= 0) { break; }
            k -= 1u;
            let wd = coef[row + k];
            let h = abs(hi16(wd));
            let l = abs(lo16(wd));
            if (h >= qmi) {
                if (lastp < 0) { lastp = pos0 + i32(2u * k) + 1; lasta = u32(h); } else if (lastp2 < 0) { lastp2 = pos0 + i32(2u * k) + 1; }
            }
            if (l >= qmi) {
                if (lastp < 0) { lastp = pos0 + i32(2u * k); lasta = u32(l); } else if (lastp2 < 0) { lastp2 = pos0 + i32(2u * k); }
            }
        }
    }
    w_last[t] = lastp;
    if (lastp >= 0) { w_lev[t] = min(udiv(lasta, qm, 1.0 / f32(qm)), 9u); }
    workgroupBarrier();
    var pp = -1;
    var pc = 0u;
    if (lastp >= 0) {
        var j = i32(t) - 1;
        loop {
            if (j < 0) { break; }
            let v = w_last[j];
            if (v >= 0) { pp = v; pc = u32(j); break; }
            j -= 1;
        }
        let run = select(lastp - pp - 1, lastp - lastp2 - 1, lastp2 >= 0);
        w_run[t] = min(u32(run), 15u);
    }
    workgroupBarrier();
    last = pp;
    prev_run = 4u;
    prev_level = 2u;
    if (pp >= 0) { prev_run = w_run[pc]; prev_level = w_lev[pc]; }
    return lastp >= 0;
}

// The AC starting state and a stretch's bits in a word: the position before + 1 (to 2016, 11 bits),
// run (4), level (4), bits (13: at most 32 coefficients of under 46 bits).
fn pack_start(bits: u32) -> u32 {
    return u32(last + 1) | (prev_run << 11u) | (prev_level << 15u) | (bits << 19u);
}

// Sets the state from pack_start's word; returns the bits.
fn unpack_start(v: u32) -> u32 {
    last = i32(v & 0x7FFu) - 1;
    prev_run = (v >> 11u) & 15u;
    prev_level = (v >> 15u) & 15u;
    return v >> 19u;
}

// Codes stretch t from the state stretch_start() set, writing the bits if wr; returns their number.
// It skips ahead to the next word holding a coefficient that quantises to nonzero before the costly part.
fn stretch(pl: Plane, t: u32, qp: u32, wr: bool) -> u32 {
    let i = t + 1u;
    let qm = tab[pl.qo + tab[i]] * qp;
    let qmi = i32(qm);
    let rq = 1.0 / f32(qm);
    let row = pl.base + i * pl.nw;
    let pos0 = i32(t * pl.nb);
    var bits = 0u;
    var k = 0u;
    loop {
        var wd = 0u;
        loop {
            if (k >= pl.nw) { break; }
            wd = coef[row + k];
            if (max(abs(lo16(wd)), abs(hi16(wd))) >= qmi) { break; }
            k += 1u;
        }
        if (k >= pl.nw) { break; }
        let pos = pos0 + i32(2u * k);
        bits += ac(lo16(wd), pos, qm, rq, wr);
        bits += ac(hi16(wd), pos + 1, qm, rq, wr);
        k += 1u;
    }
    return bits;
}

var<workgroup> w_n: u32;

// A workgroup per frame, slice, plane and quantiser. mode 0: the first quantiser, every slice; 1: the
// others, every slice; 2: the others, listed slices (the list's frames, not wid.z). A slice plane's
// quantisers are in neighbouring workgroups, which read the same coefficients.
@compute @workgroup_size(64, 1, 1)
fn pr_count(@builtin(local_invocation_index) li: u32, @builtin(workgroup_id) wid: vec3<u32>,
            @builtin(num_workgroups) nwg: vec3<u32>) {
    var f = wid.z;
    let wg = wid.x + wid.y * nwg.x;
    let nqd = select(U.nq - 1u, 1u, U.mode == 0u);
    var r = wg / nqd;
    if (U.mode == 2u) {
        if (li == 0u) { w_n = atomicLoad(&ctl[0]); }
        if (r >= 3u * workgroupUniformLoad(&w_n)) { return; }
        let e = list[r / 3u];
        f = e >> 16u;
        r = (r % 3u) * U.nsl + (e & 0xFFFFu);
    } else if (r >= U.nsl * 3u) { return; }
    let qi = select(1u, 0u, U.mode == 0u) + wg % nqd;
    let p = r / U.nsl;
    let s = r % U.nsl;
    if (li == 0u) { atomicStore(&w_sum, 0u); }
    let pl = plane_at(f, s, p);
    let qp = U.qs + qi;
    var bits = 0u;
    if (li < pl.nb) { bits = dc_code(pl, li, qp).x; }
    let has = stretch_start(pl, li, qp);
    let at_start = pack_start(0u);
    var acb = 0u;
    if (has) { acb = stretch(pl, li, qp, false); }
    if (U.mode == 0u) { starts[(f * 3u * U.nsl + r) * 64u + li] = at_start | (acb << 19u); }
    bits += acb;
    atomicAdd(&w_sum, bits);
    workgroupBarrier();
    if (li == 0u) { sizes[((f * U.nsl + s) * U.nq + qi) * 3u + p] = (atomicLoad(&w_sum) + 7u) / 8u; }
}

// --- rate control and layout ------------------------------------------------------------------------

var<workgroup> smap: array<u32, 256>;
var<workgroup> ssum: array<u32, 256>;

fn mget(m: u32, q: u32) -> u32 { return (m >> (3u * q)) & 7u; }

// a, then b
fn compose(a: u32, b: u32) -> u32 {
    var r = 0u;
    for (var q = 0u; q < U.nq; q++) { r |= mget(b, mget(a, q)) << (3u * q); }
    return r;
}

fn identity() -> u32 {
    var r = 0u;
    for (var q = 0u; q < U.nq; q++) { r |= q << (3u * q); }
    return r;
}

fn slice_bytes(f: u32, s: u32, q: u32) -> u32 {
    let i = ((f * U.nsl + s) * U.nq + q) * 3u;
    return sizes[i] + sizes[i + 1u] + sizes[i + 2u];
}

// Slice s's quantiser index after its rate control, for each index it starts on (prores_aw's
// encode_slice: a slice touching a frame edge not on a macroblock boundary keeps the one it starts on).
// A slice touching a frame edge not on a macroblock boundary
fn slice_edge(g: vec3<u32>) -> bool {
    return ((U.h & 15u) != 0u && g.x == U.mbh - 1u) || ((U.w & 15u) != 0u && g.y + g.z == U.mbw);
}

// The slice's band of bytes (prores_aw: its share of the bitrate, an eighth either way)
fn slice_band(g: vec3<u32>) -> vec2<u32> {
    let tgt = (g.z * U.bitrate) >> 2u;
    return vec2<u32>((tgt - (tgt >> 3u)) >> 3u, (tgt + (tgt >> 3u)) >> 3u);
}

fn slice_map(f: u32, s: u32) -> u32 {
    let g = slice_geom(s);
    if (slice_edge(g)) { return identity(); }
    let band = slice_band(g);
    let lo = band.x;
    let hi = band.y;
    var m = 0u;
    for (var q = 0u; q < U.nq; q++) {
        var r = q;
        if (slice_bytes(f, s, r) > hi && r < U.nq - 1u) {
            loop {
                r += 1u;
                if (!(slice_bytes(f, s, r) > hi && r < U.nq - 1u)) { break; }
            }
        } else if (slice_bytes(f, s, r) < lo && r > 0u) {
            loop {
                r -= 1u;
                if (!(slice_bytes(f, s, r) < lo && r > 0u)) { break; }
            }
        }
        m |= r << (3u * q);
    }
    return m;
}

// A slice at the first quantiser: 1 over its band (rate control raises the quantiser), 2 under it (a
// slice on a raised quantiser comes back down to the first, if smaller there as usual), 0 in it or at
// an edge (it ends on the quantiser it starts on).
fn band_kind(f: u32, s: u32) -> u32 {
    let g = slice_geom(s);
    if (slice_edge(g)) { return 0u; }
    let b = slice_bytes(f, s, 0u);
    let band = slice_band(g);
    if (b > band.y) { return 1u; }
    if (b < band.x) { return 2u; }
    return 0u;
}

var<workgroup> m_over: array<i32, 256>;
var<workgroup> m_down: array<i32, 256>;

// One workgroup a frame: lists the slices rate control can see on a quantiser other than the first.
// The frame starts on the first, and a slice starts raised only if an earlier slice went over its band
// and none since was under it; those slices and the ones over their band are listed (the slices in 256
// runs, the latest of each kind scanned across the runs).
@compute @workgroup_size(256, 1, 1)
fn pr_mark(@builtin(local_invocation_index) li: u32, @builtin(workgroup_id) wid: vec3<u32>) {
    let f = wid.z;
    let n = U.nsl;
    let per = (n + 255u) / 256u;
    let s0 = min(li * per, n);
    let s1 = min(s0 + per, n);
    var lo = -1;
    var ld = -1;
    for (var s = s0; s < s1; s++) {
        let k = band_kind(f, s);
        if (k == 1u) { lo = i32(s); } else if (k == 2u) { ld = i32(s); }
    }
    m_over[li] = lo;
    m_down[li] = ld;
    workgroupBarrier();
    for (var d = 1u; d < 256u; d <<= 1u) {
        var a = m_over[li];
        var b = m_down[li];
        if (li >= d) { a = max(a, m_over[li - d]); b = max(b, m_down[li - d]); }
        workgroupBarrier();
        m_over[li] = a;
        m_down[li] = b;
        workgroupBarrier();
    }
    lo = -1;
    ld = -1;
    if (li > 0u) { lo = m_over[li - 1u]; ld = m_down[li - 1u]; }
    for (var s = s0; s < s1; s++) {
        let k = band_kind(f, s);
        let sel = (lo > ld || k == 1u) && U.no_list == 0u;
        info[U.sel_off + f * n + s] = select(0u, 1u, sel);
        if (sel) { list[atomicAdd(&ctl[0], 1u)] = (f << 16u) | s; }
        if (k == 1u) { lo = i32(s); } else if (k == 2u) { ld = i32(s); }
    }
}

fn set_size(at: u32, n: u32, z: u32) {
    let gx = min(n, 32768u);
    atomicStore(&ctl[at], gx);
    atomicStore(&ctl[at + 1u], select(0u, (n + gx - 1u) / max(gx, 1u), n > 0u));
    atomicStore(&ctl[at + 2u], z);
}

// The indirect dispatch sizes. mode 0: pr_count of the listed slices; 1: if the scan found the list
// wasn't enough, pr_count of every slice's other quantisers and the scan again, else nothing.
@compute @workgroup_size(1, 1, 1)
fn pr_args() {
    if (U.mode == 0u) {
        set_size(4u, atomicLoad(&ctl[0]) * 3u * (U.nq - 1u), 1u);
    } else {
        let again = atomicLoad(&ctl[1]) != 0u;
        set_size(8u, U.nsl * 3u * (U.nq - 1u), select(0u, U.nfr, again));
        atomicStore(&ctl[12], 1u); atomicStore(&ctl[13], 1u); atomicStore(&ctl[14], select(0u, U.nfr, again));
    }
}

// Each slice's map, a thread a slice, for pr_scan's first pass.
@compute @workgroup_size(64, 1, 1)
fn pr_maps(@builtin(global_invocation_id) gid: vec3<u32>) {
    let s = gid.x;
    if (s >= U.nsl) { return; }
    info[U.map_off + gid.z * U.nsl + s] = slice_map(gid.z, s);
}

// The slice's map: pr_maps' in the first pass, worked out again in the second (after every size was
// counted).
fn map_of(f: u32, s: u32) -> u32 {
    if (U.mode == 0u) { return info[U.map_off + f * U.nsl + s]; }
    return slice_map(f, s);
}

// One workgroup a frame: the slices in 256 runs, each run's maps chained, the runs' maps scanned,
// then each slice's quantiser and offset. In the first pass (mode 0) it notes a slice off pr_mark's list
// starting on a quantiser other than the first (its sizes there weren't counted). A composed map is
// only ever read at the quantiser the frame is on, so the uncounted sizes of quantisers the frame
// doesn't reach don't matter.
@compute @workgroup_size(256, 1, 1)
fn pr_scan(@builtin(local_invocation_index) li: u32, @builtin(workgroup_id) wid: vec3<u32>) {
    let f = wid.z;
    let n = U.nsl;
    let per = (n + 255u) / 256u;
    let s0 = min(li * per, n);
    let s1 = min(s0 + per, n);
    var cm = identity();
    for (var s = s0; s < s1; s++) { cm = compose(cm, map_of(f, s)); }
    smap[li] = cm;
    workgroupBarrier();
    for (var d = 1u; d < 256u; d <<= 1u) {
        var v = smap[li];
        if (li >= d) { v = compose(smap[li - d], v); }
        workgroupBarrier();
        smap[li] = v;
        workgroupBarrier();
    }
    var q = 0u;                       // the profile's first quantiser starts each frame
    if (li > 0u) { q = mget(smap[li - 1u], 0u); }
    var tot = 0u;
    for (var s = s0; s < s1; s++) {
        if (U.mode == 0u && q != 0u && info[U.sel_off + f * n + s] == 0u) { atomicOr(&ctl[1], 1u); }
        q = mget(map_of(f, s), q);
        info[(f * n + s) * 2u + 1u] = q;
        tot += 6u + slice_bytes(f, s, q);
    }
    ssum[li] = tot;
    workgroupBarrier();
    for (var d = 1u; d < 256u; d <<= 1u) {
        var v = ssum[li];
        if (li >= d) { v += ssum[li - d]; }
        workgroupBarrier();
        ssum[li] = v;
        workgroupBarrier();
    }
    var off = 0u;
    if (li > 0u) { off = ssum[li - 1u]; }
    for (var s = s0; s < s1; s++) {
        info[(f * n + s) * 2u] = off;
        off += 6u + slice_bytes(f, s, info[(f * n + s) * 2u + 1u]);
    }
}

// --- writing ------------------------------------------------------------------------------------------

var<workgroup> w_q: u32;

fn wr_begin(bit: u32) {
    wpos = bit / 32u;
    nacc = bit % 32u;
    acc = 0u;
}

// A workgroup per frame, slice and plane (as pr_count: each thread's bits, from pr_count at the first
// quantiser or counted again, scanned for its offset, then written); the luma one also writes the slice's header and its entry in the
// picture's table of slice sizes, and the first the frame's headers.
@compute @workgroup_size(64, 1, 1)
fn pr_write(@builtin(local_invocation_index) li: u32, @builtin(workgroup_id) wid: vec3<u32>,
            @builtin(num_workgroups) nwg: vec3<u32>) {
    let f = wid.z;
    let r = wid.x + wid.y * nwg.x;
    if (r >= U.nsl * 3u) { return; }
    let p = r / U.nsl;
    let s = r % U.nsl;
    let n = U.nsl;
    let q = info[(f * n + s) * 2u + 1u];
    let off = info[(f * n + s) * 2u];
    let si = ((f * n + s) * U.nq + q) * 3u;
    let ys = sizes[si]; let us = sizes[si + 1u]; let vs = sizes[si + 2u];
    let ob = U.out_off + f * U.cap_words;
    wend = ob + U.cap_words;
    let fb = ob * 4u;
    let tb = fb + U.hdr_words * 4u;               // the table of slice sizes
    let sb = tb + 2u * n + off;                   // this slice
    if (r == 0u && li == 0u) {
        // the frame and picture headers
        let last = (f * n + n - 1u) * 2u;
        let total = info[last] + 6u + slice_bytes(f, n - 1u, info[last + 1u]);
        for (var k = 0u; k < U.hdr_words; k++) {
            if (ob + k < wend) { atomicOr(&outw[ob + k], hdr[k]); }
        }
        let hb = U.hdr_words * 4u;                 // the picture header's 8 bytes end the header
        let pic = 8u + 2u * n + total;             // picture size
        let fsz = hb + 2u * n + total;             // frame size
        put_byte(fb, fsz >> 24u); put_byte(fb + 1u, fsz >> 16u); put_byte(fb + 2u, fsz >> 8u); put_byte(fb + 3u, fsz);
        let pb = fb + hb - 8u;
        put_byte(pb + 1u, pic >> 24u); put_byte(pb + 2u, pic >> 16u); put_byte(pb + 3u, pic >> 8u); put_byte(pb + 4u, pic);
    }
    if (p == 0u && li == 0u) {
        let sz = 6u + ys + us + vs;
        put_byte(tb + 2u * s, sz >> 8u); put_byte(tb + 2u * s + 1u, sz);
        put_byte(sb, 6u << 3u); put_byte(sb + 1u, U.qs + q);
        put_byte(sb + 2u, ys >> 8u); put_byte(sb + 3u, ys);
        put_byte(sb + 4u, us >> 8u); put_byte(sb + 5u, us);
    }
    var start = sb + 6u;
    if (p >= 1u) { start += ys; }
    if (p == 2u) { start += us; }
    let pl = plane_at(f, s, p);
    let qp = U.qs + q;
    var dc = vec2<u32>(0u, 0u);
    if (li < pl.nb) { dc = dc_code(pl, li, qp); }
    // the stretch's starting state and bits: as pr_count left them at the first quantiser, else again
    if (li == 0u) { w_q = q; }
    var acb = 0u;
    var has = false;
    if (workgroupUniformLoad(&w_q) == 0u) {
        acb = unpack_start(starts[(f * 3u * n + r) * 64u + li]);
        has = acb > 0u;
    } else {
        has = stretch_start(pl, li, qp);
        let at_start = pack_start(0u);
        if (has) { acb = stretch(pl, li, qp, false); }
        _ = unpack_start(at_start);
    }
    let l0 = last; let r0 = prev_run; let v0 = prev_level;
    let mine = vec2<u32>(dc.x, acb);
    w_scan[li] = mine;
    workgroupBarrier();
    for (var d = 1u; d < 64u; d <<= 1u) {
        var v = w_scan[li];
        if (li >= d) { v += w_scan[li - d]; }
        workgroupBarrier();
        w_scan[li] = v;
        workgroupBarrier();
    }
    let before = w_scan[li] - mine;
    let bit0 = start * 8u;
    if (li < pl.nb) {
        wr_begin(bit0 + before.x);
        put(dc);
        if (nacc > 0u) { flush_word(); }
    }
    if (has) {
        wr_begin(bit0 + w_scan[63].x + before.y);
        last = l0; prev_run = r0; prev_level = v0;
        _ = stretch(pl, li, qp, true);
        if (nacc > 0u) { flush_word(); }
    }
}

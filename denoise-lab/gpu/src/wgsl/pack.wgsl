// Brightness level as 8-bit values, four neighbouring pixels per word (pixel 4k + i in byte i).
// The noise-equalised brightness runs from 0 to about 100 with noise of about 1, so steps of
// LUM_SCALE / 255 (0.4) add little to it. The level is padded by LPAD pixels on every side (see
// common.wgsl) with the nearest edge pixel, as are columns past a width that isn't a multiple of 4.
const LUM_SCALE: f32 = 102.0;
@group(0) @binding(1) var<storage, read> src: array<f32>;          // [T][hl][wl]
@group(0) @binding(2) var<storage, read_write> dst: array<u32>;    // [T][hl + 2 LPAD][(wl+3)/4 + 2 LPADW]

@compute @workgroup_size(8, 8, 1)
fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    let t = id.z + P.pad3;  // pad3: first frame of this dispatch
    if (id.x >= lum_w4p() || id.y >= lum_hp() || t >= P.t) { return; }
    let s = slot(t);
    let ss = select(s, 0u, (P.pad2 & 64u) != 0u);
    let y = u32(clamp(i32(id.y) - LPAD, 0, i32(P.hl) - 1));
    let row = (ss * P.hl + y) * P.wl;
    var v: vec4<f32>;
    for (var i = 0; i < 4; i++) {
        let x = clamp((i32(id.x) - LPADW) * 4 + i, 0, i32(P.wl) - 1);
        v[i] = src[row + u32(x)] / LUM_SCALE;
    }
    dst[(s * lum_hp() + id.y) * lum_w4p() + id.x] = pack4x8unorm(v);
}

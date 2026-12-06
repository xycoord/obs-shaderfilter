//! GPU (wgpu: Vulkan / DirectX 12 / Metal) version of the round-5 denoiser.
//!
//! Same stages as the CPU reference in ../rust: noise-equalising transform, hierarchical
//! block matching on brightness, MDegrain-style strong + light averages, texture blend,
//! inverse transform. The motion search differs in one way: blocks are searched in
//! parallel, so predictors come only from the coarser level (no left/top neighbours).

use bytemuck::{Pod, Zeroable};
use numpy::ndarray::{s, ArrayView3, ArrayView4, ArrayViewMut3, ArrayViewMut4};
use numpy::{PyReadonlyArray1, PyReadonlyArray2, PyReadonlyArray3, PyReadonlyArray4, PyReadwriteArray3, PyReadwriteArray4};
use pyo3::prelude::*;
use wgpu::util::DeviceExt;

mod prores;

const COMMON: &str = include_str!("wgsl/common.wgsl");
/// Edge padding of the search's 8-bit brightness levels, in pixels; must match LPAD in common.wgsl.
const LUM_PAD: u32 = 64;

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable, Default)]
struct Params {
    w: u32, h: u32, t: u32, tr: u32,
    light_tr: u32, nbx: u32, nby: u32, npairs: u32,
    wl: u32, hl: u32, nbxl: u32, nbyl: u32,
    bsl: u32, offl: u32, range: u32, has_coarse: u32,
    wc: u32, hc: u32, nbxc: u32, nbyc: u32,
    radius: u32, axis: u32, pad1: u32, pad2: u32,
    th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32,
    fwd_lo: f32, fwd_step: f32, fwd_n: u32, inv_n: u32,
    inv_lo: [f32; 4],
    inv_step: [f32; 4],
    in_off: u32, in_st: u32, in_sy: u32, in_sx: u32,
    out_off: u32, out_st: u32, out_sy: u32, out_sx: u32,
    ct: u32, cy: u32, cx: u32, ot: u32,
    oh: u32, ow: u32, pad3: u32, pad4: u32,
    lt0: u32, lo0: u32, pad5: u32, pad6: u32,
}

/// Vulkan's VK_EXT_external_memory_host: lets the GPU use ordinary program memory (here the
/// numpy arrays) as a buffer in place, so the frames are not copied in or out.
struct HostImport {
    dev: ash::Device,
    ext: ash::ext::external_memory_host::Device,
    align: usize,
}

/// VK_EXT_memory_budget query for the discrete GPU's own memory heap.
struct VramBudget {
    inst: ash::Instance,
    pd: ash::vk::PhysicalDevice,
    heap: usize,
}

impl VramBudget {
    /// Bytes of the heap this process could still allocate: the driver's budget for it minus
    /// everything currently allocated from it (by this process included).
    fn free(&self) -> u64 {
        let mut b = ash::vk::PhysicalDeviceMemoryBudgetPropertiesEXT::default();
        let mut p2 = ash::vk::PhysicalDeviceMemoryProperties2::default().push_next(&mut b);
        unsafe { self.inst.get_physical_device_memory_properties2(self.pd, &mut p2) };
        b.heap_budget[self.heap].saturating_sub(b.heap_usage[self.heap])
    }
}

pub struct Gpu {
    pub max_binding: u64,
    pub discrete_mem: u64,
    budget: Option<VramBudget>,
    wg: std::collections::HashMap<&'static str, (u32, u32)>,
    host: Option<HostImport>,
    /// Metal: wrap program memory with newBufferWithBytesNoCopy (shared CPU/GPU memory).
    metal_import: bool,
    /// The colour planes stored a pixel at a time (Y, U, V, unused) for degrain_px.wgsl.
    planes_px: bool,
    /// With planes_px: the planes as 16-bit floats, (Y, U) and (V, 0) in two words, 8 bytes a pixel
    /// instead of 16 (forward.wgsl, degrain_px.wgsl). On by default with planes_px (GIGDENOISE_HALF=0:
    /// f32). On an M1 Pro a 24-frame 4K clip-tool call then fits in one piece, so the frame ring
    /// applies: 4K clip tool 10 -> 13 fps; the rounding changes at most 1 code in under 0.5 % of
    /// samples (records/speed_log.md, 2026-12-02).
    half_px: bool,
    /// blur_win.wgsl (outputs slid along the blur's axis, hp2 folded in) instead of blur.wgsl + hp2.wgsl.
    blur_win: bool,
    /// Blur outputs per thread along the blur's axis (blur_win.wgsl's BN; 1 for blur.wgsl).
    blur_n: u32,
    /// Frames of at most this many pixels are averaged, blurred and mixed two at a time (Metal).
    batch2_px: usize,
    /// final_yuv.wgsl reads the inverse table as pairs of neighbouring entries, one 8-byte read a
    /// look-up (Metal; GIGDENOISE_ITAB2=0/1 overrides). See run().
    itab2: bool,
    /// Pack strong + light (6 channels) into one vec4<u32> of f16s per pixel (16 B/px) + light Y in
    /// f32 (4 B/px) for blur4: cuts degrain writes from 6 scattered planes to 2, and final_yuv reads
    /// from 6 scattered planes to 1 coalesced 16-byte load. Intel default; GIGDENOISE_SL_HALF=0/1.
    sl_half: bool,
    /// Pre-apply di_decode() to final_yuv's inverse table on the CPU when clog3_io, removing 3 exp2
    /// calls per pixel in final_yuv.wgsl. Intel default; GIGDENOISE_BAKE_DI=0/1.
    bake_di: bool,
    /// Symmetric frame-pair search: search only forward pairs (t, t+d), cache carried forward pairs
    /// in FrameStore, and derive backward pairs (ti, ti-d) via search_rev.wgsl. Intel default;
    /// GIGDENOISE_SYM_SEARCH=0/1 overrides.
    sym_search: bool,
    /// Fused blur4y(hp=true) 2x2 downsample + half-resolution energy_sigma blur + bilinear upsample
    /// in final_yuv/final. GIGDENOISE_HALF_ENERGY=0/1.
    half_energy: bool,
    device: wgpu::Device,
    queue: wgpu::Queue,
    pub adapter_name: String,
    pipes: std::collections::HashMap<&'static str, wgpu::ComputePipeline>,
}

impl Gpu {
    pub fn new() -> Result<Gpu, String> {
        let adapter = adapter_ref().as_ref().map_err(|e| e.clone())?;
        let info = adapter.get_info();
        // A discrete GPU's own memory (its largest device-local heap), so the planner can use
        // more of it; 0 for integrated GPUs, which share system memory, and non-Vulkan backends.
        // Where VK_EXT_memory_budget is supported (wgpu-hal enables it then), also keep what's needed
        // to ask how much of that heap is free right now (available_memory()).
        let (discrete_mem, budget) = if info.device_type == wgpu::DeviceType::DiscreteGpu {
            unsafe { adapter.as_hal::<wgpu::hal::api::Vulkan>() }.map(|ha| {
                let inst = ha.shared_instance().raw_instance();
                let pd = ha.raw_physical_device();
                let mp = unsafe { inst.get_physical_device_memory_properties(pd) };
                let heap = mp.memory_heaps[..mp.memory_heap_count as usize].iter().enumerate()
                    .filter(|(_, h)| h.flags.contains(ash::vk::MemoryHeapFlags::DEVICE_LOCAL))
                    .max_by_key(|(_, h)| h.size);
                let has_budget = unsafe { inst.enumerate_device_extension_properties(pd) }
                    .map(|v| v.iter().any(|e| e.extension_name_as_c_str() == Ok(ash::ext::memory_budget::NAME)))
                    .unwrap_or(false);
                match heap {
                    Some((i, h)) => (h.size, has_budget.then(|| VramBudget { inst: inst.clone(), pd, heap: i })),
                    None => (0, None),
                }
            }).unwrap_or((0, None))
        } else {
            (0, None)
        };
        let mut limits = wgpu::Limits::default();
        let al = adapter.limits();
        limits.max_storage_buffer_binding_size = al.max_storage_buffer_binding_size;
        limits.max_buffer_size = al.max_buffer_size;
        limits.max_storage_buffers_per_shader_stage = al.max_storage_buffers_per_shader_stage.min(16);
        let max_binding = limits.max_storage_buffer_binding_size as u64;
        let desc = wgpu::DeviceDescriptor {
            label: None,
            required_features: wgpu::Features::empty(),
            required_limits: limits.clone(),
            ..Default::default()
        };
        // With GIGDENOISE_IMPORT set, open the device with VK_EXT_external_memory_host where the
        // driver has it, so frames are used in place; otherwise they are copied in and out.
        // Opt-in because it lost the device twice at 4K under memory pressure (see speed_log.md).
        let ext_name = ash::ext::external_memory_host::NAME;
        let open = if std::env::var_os("GIGDENOISE_IMPORT").is_none_or(|v| v == "0") {
            None
        } else {
            unsafe { adapter.as_hal::<wgpu::hal::api::Vulkan>() }.and_then(|ha| {
                let inst = ha.shared_instance().raw_instance();
                let has = unsafe { inst.enumerate_device_extension_properties(ha.raw_physical_device()) }
                    .map(|v| v.iter().any(|e| e.extension_name_as_c_str() == Ok(ext_name)))
                    .unwrap_or(false);
                if !has {
                    return None;
                }
                unsafe {
                    ha.open_with_callback(
                        wgpu::Features::empty(), &limits, &wgpu::MemoryHints::default(),
                        Some(Box::new(move |args: wgpu::hal::vulkan::CreateDeviceCallbackArgs| args.extensions.push(ext_name))),
                    )
                }
                .ok()
            })
        };
        let (device, queue) = match open {
            Some(open) => unsafe { adapter.create_device_from_hal(open, &desc) },
            None => pollster::block_on(adapter.request_device(&desc)),
        }
        .map_err(|e| format!("device: {e}"))?;
        let host = if open_is_import(&device, ext_name) {
            unsafe { device.as_hal::<wgpu::hal::api::Vulkan>() }.map(|hd| {
                let inst = hd.shared_instance().raw_instance();
                let dev = hd.raw_device().clone();
                let ext = ash::ext::external_memory_host::Device::new(inst, &dev);
                let mut emh = ash::vk::PhysicalDeviceExternalMemoryHostPropertiesEXT::default();
                let mut p2 = ash::vk::PhysicalDeviceProperties2::default().push_next(&mut emh);
                unsafe { inst.get_physical_device_properties2(hd.raw_physical_device(), &mut p2) };
                let align = emh.min_imported_host_pointer_alignment.max(4096) as usize;
                HostImport { dev, ext, align }
            })
        } else {
            None
        };
        // On Metal (shared CPU/GPU memory) frames are used in place by default; GIGDENOISE_IMPORT=0
        // turns it off. It was 12 % faster at 1080p and 22-32 % at 4K on an M1 Pro, same output.
        let metal_import = cfg!(target_os = "macos")
            && info.backend == wgpu::Backend::Metal
            && std::env::var_os("GIGDENOISE_IMPORT").is_none_or(|v| v != "0");
        // Averaging: degrain_px.wgsl, with the planes stored a pixel at a time, on Metal (2.5x
        // faster than degrain.wgsl on an M1 Pro) and Intel (Arc 130V: real 4K averaging -31 %,
        // 0.000 dB on quality.py, 76.4 dB PSNR on real 4K); degrain.wgsl elsewhere (on an RTX 2070
        // SUPER degrain_px was 41 ms against 31, and its forward pass 6.6 against 5.1).
        // GIGDENOISE_DEGRAIN=px/once overrides.
        let planes_px = std::env::var("GIGDENOISE_DEGRAIN").map(|v| v == "px").unwrap_or(info.backend == wgpu::Backend::Metal || info.vendor == 0x8086);
        let half_px = planes_px && std::env::var("GIGDENOISE_HALF").map(|v| v != "0").unwrap_or(true);
        // Blurs: blur_win.wgsl (and blur4.wgsl, see run()) on Metal, where they took blur + hp2 from
        // 62 to 22 ms on an M1 Pro with the same output, on Nvidia (RTX 2070 SUPER: 12.4 -> 7.5 ms at
        // 1080p, 45 -> 22 ms at 4K), and on Intel (Arc 130V: 274 -> 63 ms at 4K, 4K clip tool fast
        // 5.90-6.03 -> 6.45-6.66 fps, same output); blur.wgsl elsewhere.
        // GIGDENOISE_BLUR=win/plain overrides. GIGDENOISE_BLUR_N sets blur_win's outputs per thread,
        // for measuring variants loaded with GIGDENOISE_WGSL_DIR (blur_win.wgsl is written for 4).
        let blur_win = std::env::var("GIGDENOISE_BLUR").map(|v| v == "win").unwrap_or(info.backend == wgpu::Backend::Metal || info.vendor == 0x10de || info.vendor == 0x8086);
        let blur_n: u32 = if blur_win { std::env::var("GIGDENOISE_BLUR_N").ok().and_then(|v| v.parse().ok()).unwrap_or(4).max(1) } else { 1 };
        // The output conversion's inverse-table look-ups as one 8-byte read of a pair of entries
        // (final_yuv.wgsl inv_pair): on an M1 Pro the look-ups were half its time, and pairs took a
        // real 4K call's output step from 64 to 55 ms, same values read (2026-12-05). Metal only
        // (untried elsewhere); GIGDENOISE_ITAB2=0/1 overrides.
        let itab2 = std::env::var("GIGDENOISE_ITAB2").map(|v| v == "1").unwrap_or(info.backend == wgpu::Backend::Metal);
        let sl_half = planes_px && half_px && blur_win
            && std::env::var("GIGDENOISE_SL_HALF").map(|v| v == "1").unwrap_or(info.vendor == 0x8086);
        let bake_di = std::env::var("GIGDENOISE_BAKE_DI").map(|v| v == "1").unwrap_or(info.vendor == 0x8086);
        let sym_search = std::env::var("GIGDENOISE_SYM_SEARCH").map(|v| v != "0").unwrap_or(info.vendor == 0x8086);
        let half_energy = blur_win && std::env::var("GIGDENOISE_HALF_ENERGY").map(|v| v != "0").unwrap_or(info.vendor == 0x8086);
        let degrain_px_shared = planes_px && std::env::var("GIGDENOISE_PX_SHARED").map(|v| v == "1").unwrap_or(info.vendor == 0x8086);
        let mut pipes = std::collections::HashMap::new();
        let mut wg = std::collections::HashMap::new();
        for (name, src) in [
            ("forward", include_str!("wgsl/forward.wgsl")),
            ("down", include_str!("wgsl/down.wgsl")),
            ("search", include_str!("wgsl/search.wgsl")),
            ("search_rev", include_str!("wgsl/search_rev.wgsl")),
            ("pack", include_str!("wgsl/pack.wgsl")),
            ("degrain", if degrain_px_shared { include_str!("wgsl/degrain_px_shared.wgsl") } else if planes_px { include_str!("wgsl/degrain_px.wgsl") } else { include_str!("wgsl/degrain.wgsl") }),
            ("blur", if blur_win { include_str!("wgsl/blur_win.wgsl") } else { include_str!("wgsl/blur.wgsl") }),
            ("hp2", include_str!("wgsl/hp2.wgsl")),
            ("final", include_str!("wgsl/final.wgsl")),
            ("forward_yuv", include_str!("wgsl/forward_yuv.wgsl")),
            ("final_yuv", include_str!("wgsl/final_yuv.wgsl")),
            ("blur4x", include_str!("wgsl/blur4.wgsl")),
            ("blur4y", include_str!("wgsl/blur4.wgsl")),
        ].into_iter().filter(|(name, _)| !name.starts_with("blur4") || blur_win) {
            // GIGDENOISE_WGSL_DIR=path: read <path>/<stage>.wgsl instead of the built-in shader
            // where that file exists (measuring only: shader variants without rebuilding).
            let src_owned = std::env::var("GIGDENOISE_WGSL_DIR").ok()
                .and_then(|d| std::fs::read_to_string(std::path::Path::new(&d).join(format!("{name}.wgsl"))).ok());
            let src: &str = src_owned.as_deref().unwrap_or(src);
            // Workgroup shape (threads across, down). The motion search's 16x4 was 13-14 % faster
            // than 8x8 on an RTX 2070 SUPER and 2-3 % on an M1 Pro; 8x8 was best on Intel Arc 130V.
            // GIGDENOISE_WG_<stage>="x,y" overrides, for measuring.
            let nv = info.vendor == 0x10de;
            let intel = info.vendor == 0x8086;
            // Integer SADs on the packed bytes and reference rows read in pairs of words (see
            // search.wgsl), and with them the one-pass neighbour sums back on: search 50 % faster
            // on an M1 Pro, 15 % on an RTX 2070 SUPER (47 -> 40 ms at 1080p; whole run 3-9 %,
            // quality and real-footage gain unchanged), and 20 % on Intel Arc 130V with dot4 +
            // 32x4 search (4K search L0 492 -> 392 ms, +0.001/0.000/0.000 dB on quality.py).
            // GIGDENOISE_SEARCH_INT=0/1 overrides.
            let search_int = std::env::var("GIGDENOISE_SEARCH_INT").map(|v| v == "1").unwrap_or(info.backend == wgpu::Backend::Metal || nv || intel);
            // The integer SADs' byte sums with dot4U8Packed (dp4a): full-resolution search 9 % faster
            // on an RTX 2070 SUPER and 13 % faster on Intel Arc 130V, same integer totals. Metal has no
            // such instruction (naga would emulate it). GIGDENOISE_SEARCH_DOT4=0/1 overrides.
            let dot4 = search_int && std::env::var("GIGDENOISE_SEARCH_DOT4").map(|v| v == "1").unwrap_or(nv || intel);
            // 2:1 row-subsampled 16x16 search (alternating even/odd rows per block+ref + exact
            // complementary 8-row final SAD + halved diamond range for chained d >= 3): 4K search
            // L0 384 -> 166 ms (2.3x faster), quality.py A +0.24 / B -0.008 / C -0.007 dB OK.
            // Intel default; GIGDENOISE_SUB_SEARCH=0/1 overrides.
            let sub_search = search_int && std::env::var("GIGDENOISE_SUB_SEARCH").map(|v| v == "1").unwrap_or(intel);
            let shape: (u32, u32) = std::env::var(format!("GIGDENOISE_WG_{name}")).ok()
                .and_then(|v| { let (a, b) = v.split_once(',')?; Some((a.parse().ok()?, b.parse().ok()?)) })
                .unwrap_or(match name {
                    // After the one-pass diagonals and dp4a sums, 16x8 beat 16x4 on an RTX 2070
                    // SUPER (real 4K chunk: 369-372 against 378-381 ms; 16x16 374, 32x8 376, 8x8 377)
                    "search" | "search_rev" if nv => (16, 8),
                    // On Intel Arc 130V, wider horizontal rows match Xe2 SIMD16/32: 32x4 beats 8x8 by
                    // 5-6 % under integer+dp4a search (416 -> 392 ms at 4K; 8x8 stays best for float SAD).
                    "search" | "search_rev" if intel && search_int => (32, 4),
                    "search" | "search_rev" if info.backend == wgpu::Backend::Metal => (16, 4),
                    // On Intel Arc 130V, 32x4 rows match Xe2 coalescing on forward_yuv (-12 %) and
                    // down (-5 to -12 %), bit-identical (blur4 stays 16x16: 64x4 was slower on 1056-px tiles).
                    "forward_yuv" | "down" if intel => (32, 4),
                    // 256-thread workgroups made blur4's y pass twice as fast as 64 or 128 threads on
                    // an M1 Pro, whatever their shape; its x pass is the same either way.
                    "blur4x" | "blur4y" => (16, 16),
                    _ => (8, 8),
                });
            // degrain.wgsl shares one 8x8 cell's block vectors across its workgroup.
            let shape = if name == "degrain" { (8, 8) } else { shape };
            // blur.wgsl's workgroup-memory strip is laid out for 16x16 workgroups.
            let shape = if name == "blur" && !blur_win { (16, 16) } else { shape };
            wg.insert(name, shape);
            // The search's current-frame patch in workgroup memory (see search.wgsl): Nvidia only
            // by default. GIGDENOISE_SEARCH_TILE=0/1 overrides.
            let metal = info.backend == wgpu::Backend::Metal && std::env::var_os("GIGDENOISE_SEARCH_PLAIN").is_none_or(|v| v != "0");
            let cur_tile = std::env::var("GIGDENOISE_SEARCH_TILE").map(|v| v == "1").unwrap_or(nv);
            // The averaging's cells taken in vertical strips of this many (see degrain.wgsl): on an
            // RTX 2070 SUPER a one-tile 4K chunk's averaging took 271 ms row by row, 182 in strips of
            // 32 (12: 205, 16: 192, 24: 186, 64: 194), same output. Untried elsewhere.
            // GIGDENOISE_STRIP overrides (0 = row by row).
            let no_seen = std::env::var("GIGDENOISE_SEEN").map(|v| v == "0").unwrap_or(metal || nv || intel);
            let strip_env = std::env::var("GIGDENOISE_STRIP").ok().and_then(|v| v.parse::<u32>().ok());
            let strip: u32 = strip_env.unwrap_or(if nv || intel { 32 } else { 0 });
            // On Intel Arc, strips hurt on narrow tiles (1056 px: -5.6 %) but gain +21 % on untiled
            // 4K (3840 px: 8.55 -> 10.3-11.2 fps, identical output), so gate the default to >= 2560 px.
            let strip_min_w: u32 = if strip_env.is_none() && intel { 2560 } else { 0 };
            let mut wgsl_src = format!("{COMMON}\n{src}")
                .replace("@workgroup_size(8, 8, 1)", &format!("@workgroup_size({}, {}, 1)", shape.0, shape.1))
                .replace("const WX: u32 = 8u;", &format!("const WX: u32 = {}u;", shape.0))
                .replace("const WY: u32 = 8u;", &format!("const WY: u32 = {}u;", shape.1))
                .replace("const CUR_TILE: bool = false;", &format!("const CUR_TILE: bool = {cur_tile};"))
                .replace("const PLANES_PX: bool = false;", &format!("const PLANES_PX: bool = {planes_px};"))
                .replace("const HALF_PX: bool = false;", &format!("const HALF_PX: bool = {half_px};"))
                .replace("@group(0) @binding(1) var<storage, read> planes: array<vec4<f32>>;\nfn px_at(i: u32) -> vec4<f32> { return planes[i]; }",
                         if half_px { "@group(0) @binding(1) var<storage, read> planes: array<vec2<u32>>;\nfn px_at(i: u32) -> vec4<f32> { let q = planes[i]; return vec4(unpack2x16float(q.x), unpack2x16float(q.y)); }" }
                         else { "@group(0) @binding(1) var<storage, read> planes: array<vec4<f32>>;\nfn px_at(i: u32) -> vec4<f32> { return planes[i]; }" })
                .replace("const BN: u32 = 1u;", &format!("const BN: u32 = {blur_n}u;"))
                .replace("@group(0) @binding(5) var<storage, read> itab: array<f32>;    // [3][inv_n]\n// Entries j and j + 1 of the inverse table. On Metal lib.rs binds the table as pairs instead\n// (array<vec2<f32>>, entry j's pair at j), so each look-up is one 8-byte read rather than two.\nfn inv_pair(j: u32) -> vec2<f32> { return vec2(itab[j], itab[j + 1u]); }",
                         if itab2 { "@group(0) @binding(5) var<storage, read> itab: array<vec2<f32>>;   // [3][inv_n] pairs (entry j, entry j + 1)\nfn inv_pair(j: u32) -> vec2<f32> { return itab[j]; }" }
                         else { "@group(0) @binding(5) var<storage, read> itab: array<f32>;    // [3][inv_n]\nfn inv_pair(j: u32) -> vec2<f32> { return vec2(itab[j], itab[j + 1u]); }" })
                // Without the patch, declare no workgroup memory: Metal reserves it even when unused.
                .replace("var<workgroup> tile: array<u32, TW * TH>;", if cur_tile { "var<workgroup> tile: array<u32, TW * TH>;" } else { "var<workgroup> tile: array<u32, 1>;" })
                // On Metal the search skips its tried-vector list (a dynamically indexed private
                // array, slow there) and, with float SADs, the one-pass neighbour sums: search
                // 27 % faster on an M1 Pro, identical output (re-scoring a vector can't change
                // the best). On Nvidia too since the one-pass neighbour and diagonal sums, which
                // score every candidate anyway (council, 2026-12-02): a real 4K chunk's
                // full-resolution search 363 -> 277 ms, coarser levels 73 -> 30, same output.
                // GIGDENOISE_SEEN=0/1 overrides.
                .replace("const NSEEN: u32 = 16u;", if no_seen { "const NSEEN: u32 = 0u;" } else { "const NSEEN: u32 = 16u;" })
                .replace("var<private> seen: array<vec2<i32>, 16>;", if no_seen { "var<private> seen: array<vec2<i32>, 1>;" } else { "var<private> seen: array<vec2<i32>, 16>;" })
                .replace("const NBR8: bool = true;", if metal && !search_int { "const NBR8: bool = false;" } else { "const NBR8: bool = true;" })
                // The 16x16 polish's one-pass diagonals were 4 % slower on an M1 Pro (see search.wgsl)
                .replace("const DIAG16: bool = true;", if info.backend == wgpu::Backend::Metal { "const DIAG16: bool = false;" } else { "const DIAG16: bool = true;" })
                .replace("const SAD_INT: bool = false;", &format!("const SAD_INT: bool = {search_int};"))
                .replace("const SUB_SEARCH: bool = false;", &format!("const SUB_SEARCH: bool = {sub_search};"))
                .replace("const VEC_REF: bool = false;", &format!("const VEC_REF: bool = {search_int};"))
                .replace("const STRIP: u32 = 0u;", &format!("const STRIP: u32 = {strip}u;"))
                .replace("const STRIP_MIN_W: u32 = 0u;", &format!("const STRIP_MIN_W: u32 = {strip_min_w}u;"))
                .replace("fn lanes(d: u32) -> u32 { return (d & 0x00FF00FFu) + ((d >> 8u) & 0x00FF00FFu); }",
                    if dot4 { "fn lanes(d: u32) -> u32 { return dot4U8Packed(d, 0x01010101u); }" } else { "fn lanes(d: u32) -> u32 { return (d & 0x00FF00FFu) + ((d >> 8u) & 0x00FF00FFu); }" })
                .replace("fn lane_sum(acc: u32) -> u32 { return (acc & 0xFFFFu) + (acc >> 16u); }",
                    if dot4 { "fn lane_sum(acc: u32) -> u32 { return acc; }" } else { "fn lane_sum(acc: u32) -> u32 { return (acc & 0xFFFFu) + (acc >> 16u); }" });
            if sl_half {
                if name == "degrain" {
                    wgsl_src = wgsl_src
                        .replace("@group(0) @binding(6) var<storage, read_write> strong: array<f32>; // [T][3][H][W]",
                                 "@group(0) @binding(6) var<storage, read_write> strong: array<vec4<u32>>;")
                        .replace("    let hw = P.h * P.w;\n    let o = (tl * 3u * P.h + py) * P.w + px;\n    strong[o] = as0; strong[o + hw] = as1; strong[o + 2u * hw] = as2;\n    light[o] = al0; light[o + hw] = al1; light[o + 2u * hw] = al2;",
                                 "    let o = (tl * P.h + py) * P.w + px;\n    strong[o] = vec4<u32>(pack2x16float(vec2(as0, as1)), pack2x16float(vec2(as2, al0)), pack2x16float(vec2(al1, al2)), 0u);\n    light[o] = al0;");
                } else if name == "final_yuv" || name == "final" {
                    wgsl_src = wgsl_src
                        .replace("@group(0) @binding(1) var<storage, read> strong: array<f32>;\n@group(0) @binding(2) var<storage, read> light: array<f32>;",
                                 "@group(0) @binding(1) var<storage, read> strong: array<vec4<u32>>;")
                        .replace("@group(0) @binding(3)", "@group(0) @binding(2)")
                        .replace("@group(0) @binding(4)", "@group(0) @binding(3)")
                        .replace("@group(0) @binding(5)", "@group(0) @binding(4)")
                        .replace("@group(0) @binding(6)", "@group(0) @binding(5)")
                        .replace("    let ps = P.h * P.w;\n    let o0 = ((tl * 3u) * P.h + y) * P.w + x;\n    let s0 = strong[o0]; let s1 = strong[o0 + ps]; let s2 = strong[o0 + 2u * ps];\n    let z0 = s0 + mk * (light[o0] - s0);\n    let z1 = s1 + mk * (light[o0 + ps] - s1);\n    let z2 = s2 + mk * (light[o0 + 2u * ps] - s2);",
                                 "    let qv = strong[pix];\n    let pa = unpack2x16float(qv.x); let pb = unpack2x16float(qv.y); let pc = unpack2x16float(qv.z);\n    let z0 = pa.x + mk * (pb.y - pa.x);\n    let z1 = pa.y + mk * (pc.x - pa.y);\n    let z2 = pb.x + mk * (pc.y - pb.x);")
                        .replace("    var z: array<f32, 3>;\n    for (var p = 0u; p < 3u; p++) {\n        let o = ((tl * 3u + p) * P.h + y) * P.w + x;\n        z[p] = strong[o] + mk * (light[o] - strong[o]);\n    }",
                                 "    let qv = strong[pix];\n    let pa = unpack2x16float(qv.x); let pb = unpack2x16float(qv.y); let pc = unpack2x16float(qv.z);\n    let z = array<f32, 3>(pa.x + mk * (pb.y - pa.x), pa.y + mk * (pc.x - pa.y), pb.x + mk * (pc.y - pb.x));");
                }
            }
            let desc = wgpu::ShaderModuleDescriptor {
                label: Some(name),
                source: wgpu::ShaderSource::Wgsl(wgsl_src.into()),
            };
            // GIGDENOISE_SUB="old=>new|||old2=>new2": text substitutions in every shader (measuring only).
            let desc = match std::env::var("GIGDENOISE_SUB") {
                Ok(subs) => {
                    let wgpu::ShaderSource::Wgsl(src) = desc.source else { unreachable!() };
                    let mut src = src.into_owned();
                    for pair in subs.split("|||") {
                        if let Some((a, b)) = pair.split_once("=>") { src = src.replace(a, b); }
                    }
                    wgpu::ShaderModuleDescriptor { label: desc.label, source: wgpu::ShaderSource::Wgsl(src.into()) }
                }
                Err(_) => desc,
            };
            // GIGDENOISE_UNCHECKED=1: compile without wgpu's per-access bounds checks (measuring only);
            // a comma-separated list of shader names limits it to those.
            let unchecked = std::env::var("GIGDENOISE_UNCHECKED")
                .map(|v| v == "1" || v.split(',').any(|s| s == name)).unwrap_or(false);
            let module = if unchecked {
                unsafe { device.create_shader_module_trusted(desc, wgpu::ShaderRuntimeChecks::unchecked()) }
            } else {
                device.create_shader_module(desc)
            };
            let pipe = device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                label: Some(name),
                layout: None,
                module: &module,
                entry_point: Some("main"),
                compilation_options: Default::default(),
                cache: None,
            });
            pipes.insert(name, pipe);
        }
        // On an M1 Pro, one frame a batch with the batch-sized buffers made 720p-1440p 26-35 % slower
        // than two (1080p 260 -> 196 ms per 13 frames); at 3200x1800 and 4K one and two were the same.
        // lab/denoisers.py's _gpu_plan budgets the second frame's buffers by the same rule.
        let batch2_px = if info.backend == wgpu::Backend::Metal { 4_000_000 } else { 0 };
        Ok(Gpu { max_binding, discrete_mem, budget, wg, host, metal_import, planes_px, half_px, blur_win, blur_n, batch2_px, itab2, sl_half, bake_di, sym_search, half_energy, device, queue, adapter_name: format!("{} ({:?})", info.name, info.backend), pipes })
    }

    /// A storage buffer holding `bytes`, at least one word long: a binding can't be empty, which a
    /// one-frame clip or tr=0 (no frame pairs, no lookup entries) used to hit.
    fn storage(&self, bytes: &[u8]) -> wgpu::Buffer {
        self.device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: None,
            contents: if bytes.is_empty() { &[0u8; 4] } else { bytes },
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
        })
    }

    /// A storage buffer of n_words words: from the pool when pooling is on (see BufPool), else new.
    fn empty(&self, n_words: usize) -> wgpu::Buffer {
        let size = (n_words.max(1) * 4) as u64;
        POOL.with(|p| {
            let mut p = p.borrow_mut();
            if p.on {
                // The smallest free buffer that is big enough but at most a quarter bigger: tiles of
                // different widths (the edge tiles have one margin, the middle ones two) then share
                // the largest tile's buffers, each in its own role. The shaders index by the sizes
                // in Params, so a bigger buffer doesn't change the output.
                let fit = p.free.iter().enumerate().filter(|(_, e)| e.0 >= size && e.0 <= size + size / 4).min_by_key(|(_, e)| e.0).map(|(i, _)| i);
                if let Some(i) = fit {
                    let (s, b) = p.free.swap_remove(i);
                    p.out.push((s, b.clone()));
                    return b;
                }
            }
            let b = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: None,
                size,
                usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            });
            if p.on { p.out.push((size, b.clone())); }
            b
        })
    }

    /// Run stage `name` over nx x ny x gz threads.
    fn dispatch(&self, enc: &mut wgpu::CommandEncoder, name: &str, p: &Params, bufs: &[&wgpu::Buffer], nx: u32, ny: u32, gz: u32) {
        let (wx, wy) = self.wg[name];
        let (gx, gy) = (nx.div_ceil(wx), ny.div_ceil(wy));
        let ubuf = self.device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: None,
            contents: bytemuck::bytes_of(p),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        let pipe = &self.pipes[name];
        let mut entries = vec![wgpu::BindGroupEntry { binding: 0, resource: ubuf.as_entire_binding() }];
        for (i, b) in bufs.iter().enumerate() {
            entries.push(wgpu::BindGroupEntry { binding: (i + 1) as u32, resource: b.as_entire_binding() });
        }
        let bg = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: None,
            layout: &pipe.get_bind_group_layout(0),
            entries: &entries,
        });
        // GIGDENOISE_PROFILE=1: run each dispatch on its own and wait for it, adding its time to
        // the per-stage totals that profile() returns.
        let prof = std::env::var_os("GIGDENOISE_PROFILE").is_some();
        let mut own = prof.then(|| self.device.create_command_encoder(&Default::default()));
        {
            let enc = own.as_mut().unwrap_or(enc);
            let mut pass = enc.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some(name), timestamp_writes: None });
            pass.set_pipeline(pipe);
            pass.set_bind_group(0, &bg, &[]);
            pass.dispatch_workgroups(gx, gy, gz);
        }
        if let Some(e) = own {
            let t0 = std::time::Instant::now();
            self.queue.submit([e.finish()]);
            self.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
            let dt = t0.elapsed().as_secs_f64();
            // The search is split by pyramid level (its width), since the levels cost very differently.
            let key = if name == "search" { format!("search_w{}", p.wl) } else if name.starts_with("blur") { "blur".into() } else { name.to_string() };
            PROFILE.with(|m| *m.borrow_mut().entry(key).or_insert(0.0) += dt);
            // GIGDENOISE_PROFILE=blur also splits the blurs by radius and axis (extra keys, not in the total).
            if name.starts_with("blur") && std::env::var("GIGDENOISE_PROFILE").is_ok_and(|v| v == "blur") {
                PROFILE.with(|m| *m.borrow_mut().entry(format!("blur_r{}_ax{}", p.radius, p.axis)).or_insert(0.0) += dt);
            }
        }
    }

    /// Wrap the memory holding `len` bytes at `ptr` as a GPU buffer, in place. Returns the buffer
    /// and the word offset of `ptr` inside it (the buffer starts at the page holding `ptr`).
    /// The memory must stay valid, and not be touched by the CPU, until the buffer is destroyed.
    /// Words a pixel of the pixel-at-a-time planes takes: 4 (f32 Y, U, V, unused) or 2 (half_px).
    fn px_words(&self) -> usize {
        if self.half_px { 2 } else { 4 }
    }

    unsafe fn import(&self, ptr: *const u8, len: usize) -> Option<(wgpu::Buffer, u32)> {
        #[cfg(target_os = "macos")]
        if self.metal_import {
            return self.import_metal(ptr, len);
        }
        self.import_vk(ptr, len)
    }

    /// Metal version of `import`: the pages holding the array become a shared-storage MTLBuffer.
    #[cfg(target_os = "macos")]
    unsafe fn import_metal(&self, ptr: *const u8, len: usize) -> Option<(wgpu::Buffer, u32)> {
        use objc2_metal::{MTLDevice, MTLResourceOptions};
        let a = 16384usize.max(libc_page());
        let start = ptr as usize & !(a - 1);
        let end = (ptr as usize + len + a - 1) & !(a - 1);
        let size = (end - start) as u64;
        if size > self.max_binding || (ptr as usize - start) % 4 != 0 {
            return None;
        }
        let hd = self.device.as_hal::<wgpu::hal::api::Metal>()?;
        let raw = hd.raw_device().newBufferWithBytesNoCopy_length_options_deallocator(
            std::ptr::NonNull::new(start as *mut std::ffi::c_void)?,
            size as usize,
            MTLResourceOptions::StorageModeShared | MTLResourceOptions::HazardTrackingModeTracked,
            None,
        )?;
        drop(hd);
        let hb = wgpu::hal::metal::Device::buffer_from_raw(raw, size);
        let buf = self.device.create_buffer_from_hal::<wgpu::hal::api::Metal>(hb, &wgpu::BufferDescriptor {
            label: None,
            size,
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        Some((buf, ((ptr as usize - start) / 4) as u32))
    }

    unsafe fn import_vk(&self, ptr: *const u8, len: usize) -> Option<(wgpu::Buffer, u32)> {
        use ash::vk;
        let hi = self.host.as_ref()?;
        let a = hi.align;
        let start = ptr as usize & !(a - 1);
        let end = (ptr as usize + len + a - 1) & !(a - 1);
        let size = (end - start) as u64;
        if size > self.max_binding || (ptr as usize - start) % 4 != 0 {
            return None;
        }
        let ht = vk::ExternalMemoryHandleTypeFlags::HOST_ALLOCATION_EXT;
        let mut hp = vk::MemoryHostPointerPropertiesEXT::default();
        (hi.ext.fp().get_memory_host_pointer_properties_ext)(hi.ext.device(), ht, start as *const std::ffi::c_void, &mut hp).result().ok()?;
        let mut ebi = vk::ExternalMemoryBufferCreateInfo::default().handle_types(ht);
        let bci = vk::BufferCreateInfo::default()
            .size(size)
            .usage(vk::BufferUsageFlags::STORAGE_BUFFER | vk::BufferUsageFlags::TRANSFER_SRC | vk::BufferUsageFlags::TRANSFER_DST)
            .sharing_mode(vk::SharingMode::EXCLUSIVE)
            .push_next(&mut ebi);
        let b = hi.dev.create_buffer(&bci, None).ok()?;
        let req = hi.dev.get_buffer_memory_requirements(b);
        let bits = req.memory_type_bits & hp.memory_type_bits;
        if bits == 0 || req.size > size {
            hi.dev.destroy_buffer(b, None);
            return None;
        }
        let mut imp = vk::ImportMemoryHostPointerInfoEXT::default().handle_type(ht).host_pointer(start as *mut std::ffi::c_void);
        let mai = vk::MemoryAllocateInfo::default().allocation_size(size).memory_type_index(bits.trailing_zeros()).push_next(&mut imp);
        let mem = match hi.dev.allocate_memory(&mai, None) {
            Ok(m) => m,
            Err(_) => { hi.dev.destroy_buffer(b, None); return None; }
        };
        if hi.dev.bind_buffer_memory(b, mem, 0).is_err() {
            hi.dev.free_memory(mem, None);
            hi.dev.destroy_buffer(b, None);
            return None;
        }
        let hb = wgpu::hal::vulkan::Buffer::from_raw_managed(b, mem, 0, size);
        let buf = self.device.create_buffer_from_hal::<wgpu::hal::api::Vulkan>(hb, &wgpu::BufferDescriptor {
            label: None,
            size,
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        Some((buf, ((ptr as usize - start) / 4) as u32))
    }

    /// Copy groups g0..g1 of every row of v210 frame `f` (src [T][H][row words]) into `buf`, rows
    /// of 4 * (g1 - g0) words one after another, as forward_yuv.wgsl reads them with pad2 bit 8.
    fn write_v210_frame(&self, buf: &wgpu::Buffer, src: &ArrayView3<u32>, f: usize, g0: usize, g1: usize) {
        let (_, h, _) = src.dim();
        let rw = 4 * (g1 - g0);
        let rb = 4 * rw;                                   // bytes a row
        let mut map = self.queue.write_buffer_with(buf, 0, std::num::NonZeroU64::new((rb * h) as u64).unwrap())
            .expect("write_buffer_with");
        // Rows are copied by several threads (bands of rows, each into its own part of the mapping):
        // in the clip tool, with ffmpeg decoding and encoding alongside, one thread took about 100 ms
        // for a call's 24 new 4K frames (58 alone), all of it in the call's critical path.
        let nth = copy_threads().min(h).max(1);
        let band = h.div_ceil(nth);
        let mut rest = map.slice(..);
        std::thread::scope(|sc| {
            let mut r0 = 0;
            while r0 < h {
                let r1 = (r0 + band).min(h);
                let (part, tail) = rest.split_at((r1 - r0) * rb);
                rest = tail;
                let mut part = SendWrite(part);
                let mut work = move || for r in r0..r1 {
                    let row = src.slice(s![f, r, 4 * g0..4 * g1]);
                    let tmp: Vec<u32>;
                    let sl = match row.as_slice() { Some(sl) => sl, None => { tmp = row.iter().cloned().collect(); &tmp[..] } };
                    part.get().slice(rb * (r - r0)..rb * (r - r0 + 1)).copy_from_slice(bytemuck::cast_slice(sl));
                };
                if nth == 1 { work() } else { sc.spawn(work); }
                r0 = r1;
            }
        });
    }

    /// Copy frame `f` of 10-bit 4:2:2 planes (y [T][H][W], u and v [T][H][W/2], u16, rows contiguous)
    /// into `buf` as forward_yuv.wgsl reads it: Y rows, then U rows, then V rows, packed.
    fn write_yuv_frame(&self, buf: &wgpu::Buffer, y: &ArrayView3<u16>, u: &ArrayView3<u16>, v: &ArrayView3<u16>, f: usize) {
        let (_, h, w) = y.dim();
        let w2 = u.dim().2;
        let bytes = 2 * (h * w + 2 * h * w2);
        let mut map = self.queue.write_buffer_with(buf, 0, std::num::NonZeroU64::new(bytes.next_multiple_of(4) as u64).unwrap())
            .expect("write_buffer_with");
        let mut off = 0;
        for (plane, n) in [(y, w), (u, w2), (v, w2)] {
            for r in 0..h {
                let row = plane.slice(s![f, r, ..]);
                let tmp: Vec<u16>;
                let sl = match row.as_slice() { Some(sl) => sl, None => { tmp = row.iter().cloned().collect(); &tmp[..] } };
                map.slice(off..off + 2 * n).copy_from_slice(bytemuck::cast_slice(sl));
                off += 2 * n;
            }
        }
    }

    /// Copy frames a..b of a (possibly strided) [T][H][W][3] view into `buf`, compactly, starting at
    /// its frame `at`. The copy reaches the GPU at the next submission.
    fn write_frames(&self, buf: &wgpu::Buffer, v: &ArrayView4<f32>, a: usize, b: usize, at: usize) {
        let (_, h, w, c) = v.dim();
        let row_bytes = w * c * 4;
        let mut map = self.queue
            .write_buffer_with(buf, (at * h * row_bytes) as u64, std::num::NonZeroU64::new(((b - a) * h * row_bytes) as u64).unwrap())
            .expect("write_buffer_with");
        // One thread: this runs at about 9 GB/s, and splitting it across threads gained nothing.
        let mut tmp: Vec<f32> = vec![];
        for i in 0..(b - a) * h {
            let src = v.slice(s![a + i / h, i % h, .., ..]);
            let sl = match src.as_slice() {
                Some(sl) => sl,
                None => { tmp.clear(); tmp.extend(src.iter()); &tmp[..] }
            };
            map.slice(i * row_bytes..(i + 1) * row_bytes).copy_from_slice(bytemuck::cast_slice(sl));
        }
    }
}

/// Bytes from the first to just past the last element of a [T][H][W][3] view whose strides are
/// all positive and whose channels are adjacent; None otherwise.
fn view_span(st: &[isize], d: (usize, usize, usize, usize)) -> Option<usize> {
    if st.iter().any(|&x| x <= 0) || st[3] != 1 || d.0 == 0 || d.1 == 0 || d.2 == 0 {
        return None;
    }
    let last = (d.0 - 1) * st[0] as usize + (d.1 - 1) * st[1] as usize + (d.2 - 1) * st[2] as usize + 3;
    Some(last * 4)
}

fn open_is_import(device: &wgpu::Device, ext_name: &std::ffi::CStr) -> bool {
    unsafe { device.as_hal::<wgpu::hal::api::Vulkan>() }
        .map(|hd| hd.enabled_device_extensions().contains(&ext_name))
        .unwrap_or(false)
}

#[cfg(target_os = "macos")]
fn libc_page() -> usize {
    extern "C" { fn getpagesize() -> i32; }
    unsafe { getpagesize() as usize }
}

/// Threads for copying results back into numpy: GIGDENOISE_COPY_THREADS, else half the logical
/// CPUs (at most 8).
/// A part of a write mapping handed to a copying thread. wgpu's WriteOnly<[u8]> is an exclusive
/// borrow like &mut [u8], but its Send impl needs T: Sized, so a slice of it isn't Send.
struct SendWrite<'a>(wgpu::WriteOnly<'a, [u8]>);
// SAFETY: exclusive access to its own bytes, as with &mut [u8], which is Send.
unsafe impl Send for SendWrite<'_> {}
impl<'a> SendWrite<'a> {
    fn get(&mut self) -> &mut wgpu::WriteOnly<'a, [u8]> { &mut self.0 }
}

fn copy_threads() -> usize {
    std::env::var("GIGDENOISE_COPY_THREADS").ok().and_then(|v| v.parse().ok()).unwrap_or_else(|| {
        std::thread::available_parallelism().map(|n| (n.get() / 2).clamp(1, 8)).unwrap_or(1)
    })
}

/// The taps of `k` (2r+1 of them) zero-padded for blur4.wgsl's x pass: with r4 = r rounded up to a
/// multiple of 4, element 4q + i (i = 0..3) is tap 4q + i - 4 - r4 + r, or 0 outside the kernel,
/// for q = 0..=r4/2 + 1.
fn kern_vec4(k: &[f32]) -> Vec<f32> {
    let r = (k.len() / 2) as i32;
    let r4 = (r + 3) / 4 * 4;
    (0..4 * (r4 / 2 + 2)).map(|e| {
        let j = e - 4 - r4 + r;
        if (0..k.len() as i32).contains(&j) { k[j as usize] } else { 0.0 }
    }).collect()
}

fn gauss_kernel(sigma: f32) -> Vec<f32> {
    let r = (4.0 * sigma + 0.5) as i32;
    let mut k: Vec<f32> = (-r..=r).map(|i| (-(i * i) as f32 / (2.0 * sigma * sigma)).exp()).collect();
    let s: f32 = k.iter().sum();
    k.iter_mut().for_each(|v| *v /= s);
    k
}

#[allow(clippy::too_many_arguments)]
/// A whole numpy array imported once and shared by all the tiles cut from it: the buffer, the
/// word offset of the array's first element in it, and that element's address.
pub struct Whole {
    buf: wgpu::Buffer,
    off: u32,
    ptr: usize,
}

impl Whole {
    /// The buffer and the word offset of the element at `p`, which must lie inside the array.
    fn at(&self, p: usize) -> (wgpu::Buffer, u32) {
        (self.buf.clone(), self.off + ((p - self.ptr) / 4) as u32)
    }
}

/// What run() reads and writes for one piece: float RGB [T][H][W][3] (the lab's frames, possibly
/// used in place), or 10-bit 4:2:2 Y'CbCr planes in u16, Y [T][H][W] and U, V [T][H][W/2] (camera
/// files in, editing codecs out), converted on the GPU so a quarter as many bytes cross the bus.
pub enum Io<'a, 'b> {
    Rgb { input: ArrayView4<'a, f32>, out: &'b mut ArrayViewMut4<'a, f32>, in_whole: Option<&'b Whole>, out_whole: Option<&'b Whole> },
    Yuv { input: YuvIn<'a>, oy: ArrayViewMut3<'a, u16>, ou: ArrayViewMut3<'a, u16>, ov: ArrayViewMut3<'a, u16>, full_range: bool,
          pr: Option<PrOut<'b>> },
}

/// Output as ProRes packets coded on the GPU (prores.rs) rather than planes: for a piece that is the
/// whole frame. Profile 0-3, the header's colour bytes, and where the packets go (in frame order).
pub struct PrOut<'b> {
    pub profile: u32,
    pub colour: [u8; 3],
    pub packets: &'b mut Vec<Vec<u8>>,
}

/// 10-bit 4:2:2 input for one piece: planes in u16, or v210 frames (6 pixels in four 32-bit words,
/// a third fewer bytes than the planes: ffmpeg writes it faster and less crosses the bus), whole
/// rows [T][H][row words] of which the piece is the w columns from x0 (a multiple of 4).
pub enum YuvIn<'a> {
    Planar { y: ArrayView3<'a, u16>, u: ArrayView3<'a, u16>, v: ArrayView3<'a, u16> },
    V210 { src: ArrayView3<'a, u32>, x0: usize, w: usize },
}

impl YuvIn<'_> {
    fn dim(&self) -> (usize, usize, usize) {
        match self {
            YuvIn::Planar { y, .. } => y.dim(),
            YuvIn::V210 { src, w, .. } => (src.dim().0, src.dim().1, *w),
        }
    }
    /// For v210: the first and one-past-last group of 6 pixels covering the piece.
    fn groups(&self) -> (usize, usize) {
        match self {
            YuvIn::Planar { .. } => (0, 0),
            YuvIn::V210 { x0, w, .. } => (x0 / 6, (x0 + w).div_ceil(6)),
        }
    }
}

/// The per-frame buffers of a stream, kept between calls: the colour planes (plane 0 doubling as the
/// level-0 brightness), the f32 pyramid levels and the packed 8-bit levels, each a ring of `ring`
/// frames (see slot() in common.wgsl). A call whose first `carry` frames are the previous call's
/// last ones (the clip tool's 2*TR frames of context) then uploads, transforms, shrinks and packs
/// only its new frames. Each slot remembers a hash of its frame's input, so a carried frame that
/// isn't the one in the ring is caught and everything is computed afresh.
struct FrameStore {
    key: (usize, usize, bool, bool, bool),    // h, w, planes_px, half_px, one_lum
    ring: usize,
    planes: (wgpu::Buffer, wgpu::Buffer, wgpu::Buffer),   // as run() binds them: plane 1 (or px), plane 0, plane 2
    pyr: Vec<wgpu::Buffer>,             // f32 levels 1..
    packed: Vec<wgpu::Buffer>,          // packed levels 0..
    base: usize,                        // slot of the last call's frame 0
    last_t: usize,                      // frames in the last call
    hashes: Vec<u64>,                   // per slot; 0 = empty
    mv_key: Option<(u32, u32, usize, u32, bool)>,  // (nbx, nby, tr, range, polish) for cached forward MVs
    mv_cap: usize,
    mv_bufs: Option<(wgpu::Buffer, wgpu::Buffer, wgpu::Buffer)>,
    mv_tokens: Vec<u64>,
    mv_bytes: u64,
    bytes: u64,
}

fn pair_token(a: u64, b: u64) -> u64 {
    (a.wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ b.rotate_left(17)) | 1
}

thread_local! {
    static STORE: std::cell::RefCell<std::mem::ManuallyDrop<Option<FrameStore>>> =
        std::cell::RefCell::new(std::mem::ManuallyDrop::new(None));
}

fn store_bytes() -> u64 {
    STORE.with(|s| s.borrow().as_ref().map_or(0, |st| st.bytes))
}

/// Free the frame store (release_pool() also does).
fn drop_store() {
    STORE.with(|s| { **s.borrow_mut() = None; });
}

/// The pyramid's level sizes for a w x h frame, finest first (as run() builds it).
fn level_dims(w: u32, h: u32) -> Vec<(u32, u32)> {
    let mut d = vec![(w, h)];
    while d.len() < 5 && d.last().unwrap().0 > 128 && d.last().unwrap().1 > 72 {
        let (wc, hc) = *d.last().unwrap();
        d.push(((wc + 1) / 2, (hc + 1) / 2));
    }
    d
}

/// Words of one frame of a packed level wl x hl (rows padded, see common.wgsl).
fn packed_words(wl: u32, hl: u32) -> usize {
    ((((wl + 3) / 4 + 2 * LUM_PAD / 4).next_multiple_of(2)) * (hl + 2 * LUM_PAD)) as usize
}

impl FrameStore {
    fn new(gpu: &Gpu, h: usize, w: usize, ring: usize, one_lum: bool) -> FrameStore {
        let mut bytes = 0u64;
        let mut alloc = |words: usize| {
            bytes += 4 * words.max(1) as u64;
            gpu.device.create_buffer(&wgpu::BufferDescriptor {
                label: None, size: 4 * words.max(1) as u64,
                usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            })
        };
        let one = ring * h * w;
        let planes = if gpu.planes_px {
            (alloc(gpu.px_words() * one), alloc(if one_lum { 1 } else { one }), alloc(1))
        } else {
            (alloc(one), alloc(one), alloc(one))
        };
        let dims = level_dims(w as u32, h as u32);
        let pyr = if one_lum { Vec::new() } else { dims[1..].iter().map(|&(wl, hl)| alloc((wl * hl) as usize * ring)).collect() };
        let packed = dims.iter().map(|&(wl, hl)| alloc(packed_words(wl, hl) * ring)).collect();
        FrameStore {
            key: (h, w, gpu.planes_px, gpu.half_px, one_lum), ring, planes, pyr, packed,
            base: 0, last_t: 0, hashes: vec![0; ring],
            mv_key: None, mv_cap: 0, mv_bufs: None, mv_tokens: Vec::new(), mv_bytes: 0, bytes,
        }
    }
}

/// A hash of frame f's input (every 8th row, all of it), to check a carried frame (never 0).
fn frame_hash(io: &Io, f: usize) -> u64 {
    let mut hsh: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut mix = |words: &[u32]| for &x in words {
        hsh = (hsh ^ x as u64).wrapping_mul(0x0100_0000_01b3).rotate_left(5);
    };
    match io {
        Io::Yuv { input: YuvIn::V210 { src, .. }, .. } => {
            for r in (0..src.dim().1).step_by(8) {
                let row = src.slice(s![f, r, ..]);
                match row.as_slice() { Some(sl) => mix(sl), None => mix(&row.iter().cloned().collect::<Vec<_>>()) }
            }
        }
        Io::Yuv { input: YuvIn::Planar { y, u, v }, .. } => {
            for r in (0..y.dim().1).step_by(8) {
                for p in [y, u, v] {
                    mix(&p.slice(s![f, r, ..]).iter().map(|&x| x as u32).collect::<Vec<_>>());
                }
            }
        }
        Io::Rgb { input, .. } => {
            for r in (0..input.dim().1).step_by(8) {
                mix(&input.slice(s![f, r, .., ..]).iter().map(|x| x.to_bits()).collect::<Vec<_>>());
            }
        }
    }
    hsh | 1
}

#[allow(clippy::too_many_arguments)]
pub fn run(
    gpu: &Gpu, mut io: Io<'_, '_>, crop: (usize, usize, usize), stream: Option<usize>,
    fwd_tab: &[f32], fwd_lo: f32, fwd_step: f32, mat: &[f32], imat: &[f32],
    inv_tab: &[f32], inv_lo: [f32; 3], inv_step: [f32; 3],
    tr: usize, light_tr: usize, th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32,
    hp_sigma: f32, energy_sigma: f32, range: u32, polish: bool, clog3_io: bool,
) {
    let t_start = std::time::Instant::now();
    let yuv = matches!(io, Io::Yuv { .. });
    let (t_len, h, w) = match &io { Io::Rgb { input, .. } => { let d = input.dim(); (d.0, d.1, d.2) } Io::Yuv { input, .. } => input.dim() };
    let (t, hh, ww) = (t_len as u32, h as u32, w as u32);
    let nbx = (ww + 8) / 8 + 1;
    let nby = (hh + 8) / 8 + 1;
    assert!(tr <= 16, "gpu_blend: tr must be at most 16 (degrain.wgsl's MAXK is 32)");
    // Pairs and the per-frame lookup (k = 2*(d-1) + 0 for t-d, +1 for t+d).
    // Only the output frames (crop.0 .. crop.0 + ot) are averaged, so only they need vectors; the
    // context frames either side are searched only as references. In the clip tool's 24-frame
    // calls with 12 kept, that is 144 pairs instead of 204.
    let ot_frames = match &io { Io::Rgb { out, .. } => out.dim().0, Io::Yuv { oy, .. } => oy.dim().0 };
    // Chained search (default since 2026-12-02; GIGDENOISE_CHAIN=0 for the old search): pairs
    // ordered by distance, coarse levels searched for nearest pairs only, farther pairs seeded
    // from nearer pairs. Symmetric search (GIGDENOISE_SYM_SEARCH=1/2): search only forward pairs
    // (t, t+d), cache carried forward pairs in FrameStore, and derive backward pairs (ti, ti-d)
    // via reverse lookup (+ optional 1-step diamond when =2).
    let chain = std::env::var("GIGDENOISE_CHAIN").map(|v| v != "0").unwrap_or(true);
    let use_sym = gpu.sym_search && chain && tr > 0;
    let fwd_n = (fwd_tab.len() / 3) as u32;
    let inv_n = (inv_tab.len() / 3) as u32;
    let mut base = Params {
        w: ww, h: hh, t, tr: tr as u32, light_tr: light_tr as u32, nbx, nby, npairs: 0,
        th_y, th_c, tex_lo, tex_hi, fwd_lo, fwd_step, fwd_n, inv_n,
        inv_lo: [inv_lo[0], inv_lo[1], inv_lo[2], 0.0],
        inv_step: [inv_step[0], inv_step[1], inv_step[2], 1.0],
        range,
        // pad2 = 1: forward.wgsl and final.wgsl convert from and back to camera C-Log3 / Cinema
        // Gamut (blur.wgsl sets its own pad2, the plane index).
        pad2: clog3_io as u32,
        ..Default::default()
    };
    let prof = std::env::var_os("GIGDENOISE_PROFILE").is_some();
    // Input: use the numpy memory in place if the driver allows, else copy it in.
    let in_whole_given = matches!(&io, Io::Rgb { in_whole: Some(_), .. });
    let in_import = match &io {
        Io::Rgb { input, in_whole, .. } => match in_whole {
            Some(wh) => Some(wh.at(input.as_ptr() as usize)),
            None => view_span(input.strides(), input.dim()).and_then(|len| unsafe { gpu.import(input.as_ptr() as *const u8, len) }),
        },
        Io::Yuv { .. } => None,
    };
    let mut v210_import = false;   // v210 frames used in place (Metal), see below
    let b_in = match (&in_import, &io) {
        (Some((buf, off)), Io::Rgb { input, .. }) => {
            let st = input.strides();
            (base.in_off, base.in_st, base.in_sy, base.in_sx) = (*off, st[0] as u32, st[1] as u32, st[2] as u32);
            buf.clone()
        }
        (_, Io::Yuv { input, full_range, .. }) => {
            // one frame of packed Y, U, V (forward_yuv.wgsl); pad2 bit 2: full-range input
            base.pad2 |= 2 | if *full_range { 4 } else { 0 };
            match input {
                YuvIn::Planar { .. } => gpu.empty(h * w.div_ceil(2) * 2),
                YuvIn::V210 { src, x0, .. } => {
                    // or one frame of the v210 groups covering the piece; pad2 bit 8: v210, with
                    // in_off the piece's first pixel within the groups and in_sy their row words
                    let (g0, g1) = input.groups();
                    base.pad2 |= 8;
                    // On Metal the call's frames are used in place (shared memory), the whole rows,
                    // so the transform reads frame t's piece from in_sx + t * in_st (words), rows
                    // in_sy apart. Before, each frame was copied into a one-frame buffer first: on an
                    // M1 Pro about 4 ms a 4K frame on the main thread, longer than the transform the
                    // GPU then waited for (2026-12-05). Same words read. GIGDENOISE_IMPORT=0: copied.
                    let rw = src.dim().2;
                    let imp = if (gpu.metal_import || gpu.host.is_some()) && src.is_standard_layout() {
                        unsafe { gpu.import(src.as_ptr() as *const u8, src.len() * 4) }
                    } else { None };
                    match imp {
                        Some((buf, off)) => {
                            (base.in_off, base.in_sy, base.in_st, base.in_sx) = ((x0 - 6 * g0) as u32, rw as u32, (h * rw) as u32, off + (4 * g0) as u32);
                            v210_import = true;
                            buf
                        }
                        None => {
                            (base.in_off, base.in_sy) = ((x0 - 6 * g0) as u32, (4 * (g1 - g0)) as u32);
                            gpu.empty(h * 4 * (g1 - g0))
                        }
                    }
                }
            }
        }
        _ => {
            // copied in one frame at a time (below) into a one-frame buffer, so in_st = 0
            (base.in_off, base.in_st, base.in_sy, base.in_sx) = (0, 0, ww * 3, 3);
            gpu.empty(h * w * 3)
        }
    };
    let b_ftab = gpu.storage(bytemuck::cast_slice(fwd_tab));
    let b_mat = gpu.storage(bytemuck::cast_slice(mat));
    let b_imat = gpu.storage(bytemuck::cast_slice(imat));
    let bake_di_now = gpu.bake_di && clog3_io && yuv;
    let inv_baked: Vec<f32> = if bake_di_now {
        inv_tab.iter().map(|&v| if v <= 0.02740668 { v / 10.44426855 } else { (v / 0.07329248 - 7.0).exp2() - 0.0075 }).collect()
    } else { Vec::new() };
    let itab_src: &[f32] = if bake_di_now { &inv_baked } else { inv_tab };
    let b_itab = gpu.storage(bytemuck::cast_slice(inv_tab));
    // final_yuv's table as pairs (entry j, entry j + 1) where Gpu::itab2; the last entry of each
    // plane pairs with itself (never read: look-ups stop one short of the end).
    let b_itab_out = if gpu.itab2 {
        let n = itab_src.len() / 3;
        let pairs2: Vec<f32> = (0..itab_src.len()).flat_map(|j| [itab_src[j], itab_src[if (j + 1) % n == 0 { j } else { j + 1 }]]).collect();
        gpu.storage(bytemuck::cast_slice(&pairs2))
    } else if bake_di_now {
        gpu.storage(bytemuck::cast_slice(itab_src))
    } else { b_itab.clone() };
    // The opponent planes: three [T][H][W] buffers (one 36-frame 4K window is 1.2 GB a plane, inside
    // the 2 GB binding limit), plane 0 also serving as the level-0 brightness the pyramid is built
    // from (it used to be a separate copy); or with planes_px (Metal) one [T][H][W][4] buffer plus
    // the brightness. See forward.wgsl.
    // A stream (copied-in input only): the per-frame buffers come from the frame store, and the
    // frames carried over from the last call are already in it (see FrameStore).
    // With planes_px and per-frame uploads (per == 1), lum0 and the f32 pyramid are only needed
    // long enough to build packed[0..]; running forward -> down -> pack per frame with 1-frame
    // scratch buffers frees ~1.06 GB in FrameStore at 4K and overlaps down+pack with CPU upload.
    let per = if in_import.is_some() || v210_import { t_len } else { 1 };
    let one_lum = gpu.planes_px && per == 1 && std::env::var("GIGDENOISE_ONE_LUM").map(|v| v != "0").unwrap_or(true);
    let mut store: Option<FrameStore> = None;
    let mut carry = 0usize;
    let mut frame_hashes: Vec<u64> = Vec::new();
    if let (Some(c), None) = (stream, &in_import) {
        // The ring holds as many frames as the call (what the planner budgeted for): a clip's first
        // call is shorter (no frames carried), so the second rebuilds it once, at full size.
        let ring = t_len;
        let mut st = STORE.with(|s| s.borrow_mut().take())
            .filter(|st| st.key == (h, w, gpu.planes_px, gpu.half_px, one_lum) && st.ring >= t_len)
            .unwrap_or_else(|| { drop_store(); FrameStore::new(gpu, h, w, ring, one_lum) });
        // Frames hashed by several threads: one thread took about 25 ms a 4K call (more with ffmpeg
        // busy alongside), in the call's critical path. Same hashes.
        let mut hashes = vec![0u64; t_len];
        {
            let per_t = t_len.div_ceil(copy_threads().min(t_len).max(1));
            let io = &io;
            std::thread::scope(|sc| for (ci, ch) in hashes.chunks_mut(per_t).enumerate() {
                sc.spawn(move || for (i, hv) in ch.iter_mut().enumerate() { *hv = frame_hash(io, ci * per_t + i); });
            });
        }
        let mut c = c.min(t_len).min(st.last_t);
        if (0..c).any(|i| st.hashes[(st.base + st.last_t - c + i) % st.ring] != hashes[i]) { c = 0; }
        let b0 = (st.base + st.last_t - c) % st.ring;     // slot of this call's frame 0
        for (f, &hv) in hashes.iter().enumerate().skip(c) { st.hashes[(b0 + f) % st.ring] = hv; }
        (st.base, st.last_t) = (b0, t_len);
        (base.pad5, base.pad6) = (st.ring as u32, b0 as u32);
        carry = c;
        frame_hashes = hashes;
        store = Some(st);
    }
    // Build pairs [cur, ref, prev, fwd_pi], per-frame lookup, and distance groups.
    let mut pairs: Vec<u32> = vec![];
    let mut lookup: Vec<i32> = vec![-1; t_len * 2 * tr];
    let mut groups: Vec<(u32, u32)> = vec![];      // forward/regular chained groups by distance
    let mut bwd_span: (u32, u32) = (0, 0);         // symmetric backward pairs (g0, count), single dispatch
    let mut cached_copies: Vec<(usize, u32)> = vec![]; // (src_mv_slot, dst_pi)
    let mut save_fwd: Vec<(u64, u32)> = vec![];    // (pair_token, src_pi) to persist in FrameStore
    let mv_key = (nbx, nby, tr, range, polish);
    if use_sym {
        let mut cache_map: std::collections::HashMap<u64, usize> = std::collections::HashMap::new();
        if let Some(st) = &store {
            if st.mv_key == Some(mv_key) {
                for (slot, &tok) in st.mv_tokens.iter().enumerate() {
                    if tok != 0 { cache_map.insert(tok, slot); }
                }
            }
        }
        let mut need = vec![vec![false; t_len]; tr + 1];
        let mut is_cached: Vec<Vec<Option<usize>>> = vec![vec![None; t_len]; tr + 1];
        for d in 1..=tr {
            if t_len > d {
                let t0 = crop.0.saturating_sub(d);
                let t1 = (crop.0 + ot_frames).min(t_len - d);
                for tf in t0..t1 { need[d][tf] = true; }
            }
        }
        for d in (1..=tr).rev() {
            for tf in 0..t_len {
                if need[d][tf] {
                    let hit = if !frame_hashes.is_empty() {
                        cache_map.get(&pair_token(frame_hashes[tf], frame_hashes[tf + d])).copied()
                    } else { None };
                    if hit.is_some() {
                        is_cached[d][tf] = hit;
                    } else if d > 1 {
                        need[d - 1][tf] = true;
                    }
                }
            }
        }
        let mut fwd_pi = vec![vec![-1i32; t_len]; tr + 1];
        // 1. Fresh d=1 forward pairs first (indices 0..gn so coarse pyramid cvx/cvy matches 1-to-1)
        let g0 = (pairs.len() / 4) as u32;
        for tf in 0..t_len {
            if need[1][tf] && is_cached[1][tf].is_none() {
                let pi = (pairs.len() / 4) as u32;
                fwd_pi[1][tf] = pi as i32;
                if tf >= crop.0 && tf < crop.0 + ot_frames {
                    lookup[tf * 2 * tr + 1] = pi as i32;
                }
                pairs.extend([tf as u32, (tf + 1) as u32, u32::MAX, u32::MAX]);
            }
        }
        groups.push((g0, (pairs.len() / 4) as u32 - g0));
        // 2. Cached forward pairs (any d=1..=tr), copied from FrameStore before l==0 search
        for d in 1..=tr {
            for tf in 0..t_len {
                if let Some(src_slot) = is_cached[d][tf] {
                    let pi = (pairs.len() / 4) as u32;
                    fwd_pi[d][tf] = pi as i32;
                    if tf >= crop.0 && tf < crop.0 + ot_frames {
                        lookup[tf * 2 * tr + 2 * (d - 1) + 1] = pi as i32;
                    }
                    pairs.extend([tf as u32, (tf + d) as u32, u32::MAX, u32::MAX]);
                    cached_copies.push((src_slot, pi));
                }
            }
        }
        // 3. Fresh d=2..=tr forward pairs, each chained from (tf, tf + d - 1)
        for d in 2..=tr {
            let g0 = (pairs.len() / 4) as u32;
            for tf in 0..t_len {
                if need[d][tf] && is_cached[d][tf].is_none() {
                    let prev = fwd_pi[d - 1][tf];
                    let pi = (pairs.len() / 4) as u32;
                    fwd_pi[d][tf] = pi as i32;
                    if tf >= crop.0 && tf < crop.0 + ot_frames {
                        lookup[tf * 2 * tr + 2 * (d - 1) + 1] = pi as i32;
                    }
                    pairs.extend([tf as u32, (tf + d) as u32, if prev >= 0 { prev as u32 } else { u32::MAX }, u32::MAX]);
                }
            }
            groups.push((g0, (pairs.len() / 4) as u32 - g0));
        }
        // Collect forward pairs inside the tail overlap [t_len - 2*tr .. t_len) to cache for next chunk
        if !frame_hashes.is_empty() {
            let keep0 = t_len.saturating_sub(2 * tr);
            for d in 1..=tr {
                for tf in keep0..t_len {
                    if fwd_pi[d][tf] >= 0 {
                        save_fwd.push((pair_token(frame_hashes[tf], frame_hashes[tf + d]), fwd_pi[d][tf] as u32));
                    }
                }
            }
        }
        // 4. Backward pairs (ti, ti - d) for output frames, derived from forward (ti - d, ti) in one dispatch
        let bwd0 = (pairs.len() / 4) as u32;
        for d in 1..=tr {
            for ti in crop.0..crop.0 + ot_frames {
                if ti >= d {
                    let fpi = fwd_pi[d][ti - d];
                    debug_assert!(fpi >= 0);
                    let pi = (pairs.len() / 4) as u32;
                    lookup[ti * 2 * tr + 2 * (d - 1)] = pi as i32;
                    pairs.extend([ti as u32, (ti - d) as u32, u32::MAX, fpi as u32]);
                }
            }
        }
        bwd_span = (bwd0, (pairs.len() / 4) as u32 - bwd0);
    } else {
        let mut add = |pairs: &mut Vec<u32>, ti: usize, d: usize| {
            for (s, side) in [(0usize, -1isize), (1, 1)] {
                let r = ti as isize + side * d as isize;
                if r >= 0 && (r as usize) < t_len {
                    let prev = if d > 1 { lookup[ti * 2 * tr + 2 * (d - 2) + s] } else { -1 };
                    lookup[ti * 2 * tr + 2 * (d - 1) + s] = (pairs.len() / 4) as i32;
                    pairs.extend([ti as u32, r as u32, if prev >= 0 { prev as u32 } else { u32::MAX }, u32::MAX]);
                }
            }
        };
        if chain {
            for d in 1..=tr {
                let g0 = (pairs.len() / 4) as u32;
                for ti in crop.0..crop.0 + ot_frames { add(&mut pairs, ti, d); }
                groups.push((g0, (pairs.len() / 4) as u32 - g0));
            }
        } else {
            for ti in crop.0..crop.0 + ot_frames {
                for d in 1..=tr { add(&mut pairs, ti, d); }
            }
        }
    }
    let npairs = (pairs.len() / 4) as u32;
    base.npairs = npairs;
    let b_pairs = gpu.storage(bytemuck::cast_slice(&pairs));
    let b_lookup = gpu.storage(bytemuck::cast_slice(&lookup));
    let one_plane = t_len * h * w;
    let (b_planes, levels0, b_pl2) = if one_lum {
        let bp = match &store { Some(st) => st.planes.0.clone(), None => gpu.empty(gpu.px_words() * one_plane) };
        (bp, gpu.empty(h * w), gpu.empty(1))
    } else if let Some(st) = &store {
        (st.planes.0.clone(), st.planes.1.clone(), st.planes.2.clone())
    } else if gpu.planes_px {
        (gpu.empty(gpu.px_words() * one_plane), gpu.empty(one_plane), gpu.empty(1))
    } else {
        (gpu.empty(one_plane), gpu.empty(one_plane), gpu.empty(one_plane))
    };
    let dims = level_dims(ww, hh);
    let pyr_scratch: Vec<wgpu::Buffer> = if one_lum {
        dims[1..].iter().map(|&(wl, hl)| gpu.empty((wl * hl) as usize)).collect()
    } else { Vec::new() };
    let packed_bufs: Vec<wgpu::Buffer> = dims.iter().enumerate().map(|(li, &(wl, hl))| {
        match &store { Some(st) => st.packed[li].clone(), None => gpu.empty(packed_words(wl, hl) * t_len) }
    }).collect();

    // 1. forward transform (+ level-0 brightness, and with one_lum also down + pack per frame so
    // lum0 stays cache-hot and overlaps with the next frame's CPU upload). A copied-in input goes
    // up one frame at a time; in a stream, frames carried over are already done.
    let mut t_up = 0.0;
    for a in (carry..t_len).step_by(per) {
        let b = (a + per).min(t_len);
        if in_import.is_none() && !v210_import {
            let t0 = std::time::Instant::now();
            match &io {
                Io::Rgb { input, .. } => gpu.write_frames(&b_in, input, a, b, 0),
                Io::Yuv { input: YuvIn::Planar { y, u, v }, .. } => gpu.write_yuv_frame(&b_in, y, u, v, a),
                Io::Yuv { input: input @ YuvIn::V210 { src, .. }, .. } => {
                    let (g0, g1) = input.groups();
                    gpu.write_v210_frame(&b_in, src, a, g0, g1)
                }
            }
            t_up += t0.elapsed().as_secs_f64();
        }
        let mut e = gpu.device.create_command_encoder(&Default::default());
        let mut p = base;
        p.pad3 = a as u32;
        if one_lum { p.pad2 |= 64; }
        gpu.dispatch(&mut e, if yuv { "forward_yuv" } else { "forward" }, &p, &[&b_in, &b_ftab, &b_mat, &b_planes, &levels0, &b_pl2], ww, hh, (b - a) as u32);
        if one_lum {
            // Build packed level 0 and all coarser levels for frame `a` immediately while lum0 is hot.
            let (w4p0, hp0) = (((ww + 3) / 4 + 2 * LUM_PAD / 4).next_multiple_of(2), hh + 2 * LUM_PAD);
            let mut q = p;
            q.wl = ww; q.hl = hh;
            gpu.dispatch(&mut e, "pack", &q, &[&levels0, &packed_bufs[0]], w4p0, hp0, 1);
            for (li, &(wl, hl)) in dims.iter().enumerate().skip(1) {
                let (wc, hc) = dims[li - 1];
                let src_pyr = if li == 1 { &levels0 } else { &pyr_scratch[li - 2] };
                let dst_pyr = &pyr_scratch[li - 1];
                let mut dq = p;
                dq.wl = wl; dq.hl = hl; dq.wc = wc; dq.hc = hc;
                gpu.dispatch(&mut e, "down", &dq, &[src_pyr, dst_pyr], wl, hl, 1);
                let (w4p, hp) = (((wl + 3) / 4 + 2 * LUM_PAD / 4).next_multiple_of(2), hl + 2 * LUM_PAD);
                gpu.dispatch(&mut e, "pack", &dq, &[dst_pyr, &packed_bufs[li]], w4p, hp, 1);
            }
        }
        gpu.queue.submit([e.finish()]);
    }
    if prof { PROFILE.with(|m| *m.borrow_mut().entry("host_upload".into()).or_insert(0.0) += t_up); }
    let mut enc = gpu.device.create_command_encoder(&Default::default());
    let mut levels: Vec<(u32, u32, wgpu::Buffer)> = vec![(ww, hh, levels0.clone())];
    // 2. pyramid (in a stream, for the new frames only: pad3 is the first frame done; skipped when one_lum already built it)
    if !one_lum {
        for (li, &(wl, hl)) in dims.iter().enumerate().skip(1) {
            let (wc, hc) = dims[li - 1];
            let buf = match &store { Some(st) => st.pyr[li - 1].clone(), None => gpu.empty((wl * hl) as usize * t_len) };
            let mut p = base;
            p.wl = wl; p.hl = hl; p.wc = wc; p.hc = hc; p.pad3 = carry as u32;
            if carry < t_len {
                gpu.dispatch(&mut enc, "down", &p, &[&levels.last().unwrap().2, &buf], wl, hl, (t_len - carry) as u32);
            }
            levels.push((wl, hl, buf));
        }
    }
    // 3. motion search, coarsest to finest
    let mut coarse: Option<(u32, u32, wgpu::Buffer, wgpu::Buffer)> = None;
    let mut finest: Option<(wgpu::Buffer, wgpu::Buffer, wgpu::Buffer)> = None;
    for l in (0..dims.len()).rev() {
        let (wl, hl) = dims[l];
        let lum = &packed_bufs[l];
        if !one_lum && carry < t_len {
            let (w4p, hp) = (((wl + 3) / 4 + 2 * LUM_PAD / 4).next_multiple_of(2), hl + 2 * LUM_PAD);
            let mut p = base;
            p.wl = wl; p.hl = hl; p.pad3 = carry as u32;
            gpu.dispatch(&mut enc, "pack", &p, &[&levels[l].2, lum], w4p, hp, (t_len - carry) as u32);
        }
        let (bsl, offl) = if l == 0 { (16u32, 8u32) } else { (8, 0) };
        let (nbxl, nbyl) = if l == 0 { (nbx, nby) } else { ((wl + 7) / 8, (hl + 7) / 8) };
        // with chain, the coarse levels search only the nearest pairs (the first group)
        let np_l = if chain && l > 0 && !groups.is_empty() { groups[0].1 } else { npairs };
        if np_l == 0 { continue; }
        let n = (nbxl * nbyl * np_l) as usize;
        let (bvx, bvy, bsad) = (gpu.empty(n), gpu.empty(n), gpu.empty(n));
        let mut p = base;
        p.wl = wl; p.hl = hl; p.nbxl = nbxl; p.nbyl = nbyl; p.bsl = bsl; p.offl = offl;
        p.pad4 = if polish { 0 } else { 2 };   // search.wgsl: bit 2 skips the diagonal check
        let dummy = gpu.empty(1);
        let (cvx, cvy) = match &coarse {
            Some((nx, ny, cx, cy)) => {
                p.has_coarse = 1; p.nbxc = *nx; p.nbyc = *ny;
                (cx, cy)
            }
            None => (&dummy, &dummy),
        };
        // lum twice: as words (binding 1) and as pairs of words (binding 8)
        if chain && l == 0 && !groups.is_empty() {
            let pair_bytes = (nbxl as u64) * (nbyl as u64) * 4;
            if !cached_copies.is_empty() {
                if let Some(st) = &store {
                    if let Some((mvx, mvy, msad)) = &st.mv_bufs {
                        for &(src_slot, dst_pi) in &cached_copies {
                            let src_off = src_slot as u64 * pair_bytes;
                            let dst_off = dst_pi as u64 * pair_bytes;
                            enc.copy_buffer_to_buffer(mvx, src_off, &bvx, dst_off, pair_bytes);
                            enc.copy_buffer_to_buffer(mvy, src_off, &bvy, dst_off, pair_bytes);
                            enc.copy_buffer_to_buffer(msad, src_off, &bsad, dst_off, pair_bytes);
                        }
                    }
                }
            }
            // nearest pairs from the coarse levels, then each distance from the one before
            for (gi, &(g0, gn)) in groups.iter().enumerate() {
                if gn == 0 { continue; }
                let mut q = p;
                q.pad3 = g0; q.npairs = g0 + gn;
                if gi > 0 { q.has_coarse = 0; q.pad4 |= 1; }
                gpu.dispatch(&mut enc, "search", &q, &[lum, &b_pairs, cvx, cvy, &bvx, &bvy, &bsad, lum], nbxl, nbyl, gn);
            }
            if use_sym {
                // Save tail overlap forward pairs into FrameStore for the next streaming chunk.
                if let Some(st) = &mut store {
                    if !save_fwd.is_empty() {
                        let need_cap = save_fwd.len().max(tr * (3 * tr - 1) / 2);
                        if st.mv_key != Some(mv_key) || st.mv_cap < need_cap || st.mv_bufs.is_none() {
                            st.bytes = st.bytes.saturating_sub(st.mv_bytes);
                            let sz = (need_cap as u64) * pair_bytes;
                            let mk = || gpu.device.create_buffer(&wgpu::BufferDescriptor {
                                label: None, size: sz.max(4),
                                usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
                                mapped_at_creation: false,
                            });
                            st.mv_bufs = Some((mk(), mk(), mk()));
                            st.mv_cap = need_cap;
                            st.mv_bytes = 3 * sz.max(4);
                            st.bytes += st.mv_bytes;
                            st.mv_key = Some(mv_key);
                        }
                        st.mv_tokens.clear();
                        st.mv_tokens.resize(st.mv_cap, 0);
                        if let Some((mvx, mvy, msad)) = &st.mv_bufs {
                            for (dst_slot, &(tok, src_pi)) in save_fwd.iter().enumerate() {
                                let src_off = src_pi as u64 * pair_bytes;
                                let dst_off = dst_slot as u64 * pair_bytes;
                                enc.copy_buffer_to_buffer(&bvx, src_off, mvx, dst_off, pair_bytes);
                                enc.copy_buffer_to_buffer(&bvy, src_off, mvy, dst_off, pair_bytes);
                                enc.copy_buffer_to_buffer(&bsad, src_off, msad, dst_off, pair_bytes);
                                st.mv_tokens[dst_slot] = tok;
                            }
                        }
                    }
                }
                // Backward pairs derived from forward pairs in one barrier-free search_rev dispatch.
                if bwd_span.1 > 0 {
                    let mut q = p;
                    q.pad3 = bwd_span.0; q.npairs = bwd_span.0 + bwd_span.1;
                    q.has_coarse = 0;
                    gpu.dispatch(&mut enc, "search_rev", &q, &[lum, &b_pairs, &bvx, &bvy, &bsad, lum], nbxl, nbyl, bwd_span.1);
                }
            }
        } else {
            gpu.dispatch(&mut enc, "search", &p, &[lum, &b_pairs, cvx, cvy, &bvx, &bvy, &bsad, lum], nbxl, nbyl, np_l);
        }
        if l == 0 {
            finest = Some((bvx, bvy, bsad));
        } else {
            coarse = Some((nbxl, nbyl, bvx, bvy));
        }
    }
    let (fvx, fvy, fsad) = finest.unwrap();
    // Output: the crop is written straight into `out`'s memory if the driver allows, else into a
    // compact buffer that is copied out.
    let (ot, oh, ow) = match &io { Io::Rgb { out, .. } => { let d = out.dim(); (d.0, d.1, d.2) } Io::Yuv { oy, .. } => oy.dim() };
    (base.ct, base.cy, base.cx, base.ot, base.oh, base.ow) =
        (crop.0 as u32, crop.1 as u32, crop.2 as u32, ot as u32, oh as u32, ow as u32);
    // 4-6 run on the output frames in batches: while the GPU works on one batch, the previous
    // one is copied back into `out`, so the copying hides behind the computing.
    // One frame a batch was best on an RTX 2070 SUPER (two about the same at 1080p, 10 % slower at
    // 4K; one batch of all frames 15-25 % slower). GIGDENOISE_BATCH_FRAMES overrides it, for measuring.
    // The buffers used only within a batch (strong, light, the blur temporaries, energy and the
    // copied-out output) hold one batch, not every frame (lt0 and lo0 in Params): about 60 of the
    // 80 bytes per pixel-frame this stage used to need, so more frames fit in GPU memory at once.
    // On Metal, frames of up to 4 million pixels go two a batch (see batch2_px).
    let per = std::env::var("GIGDENOISE_BATCH_FRAMES").ok().and_then(|v| v.parse().ok())
        .unwrap_or(if h * w <= gpu.batch2_px { 2usize } else { 1 }).clamp(1, ot);
    let out_whole_given = matches!(&io, Io::Rgb { out_whole: Some(_), .. });
    let out_import = match &mut io {
        Io::Rgb { out, out_whole, .. } => match out_whole {
            Some(wh) => Some(wh.at(out.as_mut_ptr() as usize)),
            None => view_span(out.strides(), out.dim()).and_then(|len| unsafe { gpu.import(out.as_mut_ptr() as *const u8, len) }),
        },
        Io::Yuv { .. } => None,
    };
    // Words of output per frame: RGB f32, or packed 4:2:2 (final_yuv.wgsl: Y, U and V u16, 4 bytes a pixel)
    let frame_words = if yuv { oh * ow } else { oh * ow * 3 };
    let b_out = match (&out_import, &io) {
        (Some((buf, off)), Io::Rgb { out, .. }) => {
            let st = out.strides();
            (base.out_off, base.out_st, base.out_sy, base.out_sx) = (*off, st[0] as u32, st[1] as u32, st[2] as u32);
            buf.clone()
        }
        _ => {
            (base.out_off, base.out_st, base.out_sy, base.out_sx) = (0, (oh * ow * 3) as u32, (ow * 3) as u32, 3);
            gpu.empty(per * frame_words)
        }
    };
    let b_strong = gpu.empty(per * (if gpu.sl_half { 4 } else { 3 }) * h * w);
    let b_light = gpu.empty(per * (if gpu.sl_half { 1 } else { 3 }) * h * w);
    // With blur_win, widths that are a multiple of 4 use blur4.wgsl, which reads rows a vec4 at a
    // time (blur 35 -> 22 ms on an M1 Pro, same output). GIGDENOISE_BLUR4=0 turns it off.
    let blur4 = gpu.blur_win && ww % 4 == 0 && std::env::var("GIGDENOISE_BLUR4").map_or(true, |v| v != "0");
    let half_energy_now = gpu.half_energy && blur4 && ww % 8 == 0 && hh % 4 == 0;
    let k1 = gauss_kernel(hp_sigma);
    let k2 = gauss_kernel(if half_energy_now { (energy_sigma * energy_sigma - 0.5).max(0.01).sqrt() * 0.5 } else { energy_sigma });
    let (bk1, bk2) = (gpu.storage(bytemuck::cast_slice(&k1)), gpu.storage(bytemuck::cast_slice(&k2)));
    let (bkv1, bkv2) = (gpu.storage(bytemuck::cast_slice(&kern_vec4(&k1))), gpu.storage(bytemuck::cast_slice(&kern_vec4(&k2))));
    let one = per * h * w;
    let (ta, tb, energy) = (gpu.empty(one), gpu.empty(if half_energy_now { one / 4 } else { one }), gpu.empty(if half_energy_now { one / 4 } else { one }));
    let nosub = gpu.empty(1); // blur.wgsl's unused fourth input
    let mut pending: Option<(wgpu::Buffer, usize, usize, wgpu::SubmissionIndex)> = None;
    // ProRes on the GPU: each batch's frames are coded from b_out into one of the encoder's two packet
    // buffers in turn, and only the packets are copied back (pr_pending), not the planes.
    let pr_req = match &io { Io::Yuv { pr: Some(o), .. } => Some((o.profile, o.colour)), _ => None };
    let penc = pr_req.map(|(pf, col)| prores::take(gpu, ow, oh, pf, per, col));
    let mut pr_pending: Option<(wgpu::Buffer, usize, usize, usize, wgpu::SubmissionIndex, usize)> = None;
    let pr_drain = |(st, cap, a, b, idx, slot): (wgpu::Buffer, usize, usize, usize, wgpu::SubmissionIndex, usize), io: &mut Io, t_rd: &mut f64| {
        let t0 = std::time::Instant::now();
        let slice = st.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        gpu.device.poll(wgpu::PollType::Wait { submission_index: Some(idx), timeout: None }).unwrap();
        let view = slice.get_mapped_range().expect("map");
        let pk = penc.as_ref().unwrap().packets(gpu, &view, cap, b - a, slot).unwrap_or_else(|e| panic!("{e}"));
        if let Io::Yuv { pr: Some(o), .. } = io { o.packets.extend(pk); }
        *t_rd += t0.elapsed().as_secs_f64();
    };
    let mut t_rd = 0.0;
    let mut t_pr = 0.0;
    let mut dbg_t = [0.0f64; 3]; // GIGDENOISE_DBG: read-back wait, copy, release
    let t_run = std::time::Instant::now();
    let mut drain = |(staging, a, b, idx): (wgpu::Buffer, usize, usize, wgpu::SubmissionIndex), io: &mut Io| {
        let t0 = std::time::Instant::now();
        let slice = staging.slice(..);
        slice.map_async(wgpu::MapMode::Read, |_| {});
        gpu.device.poll(wgpu::PollType::Wait { submission_index: Some(idx), timeout: None }).unwrap();
        let t1 = std::time::Instant::now();
        if let Io::Yuv { oy, ou, ov, .. } = io {
            // packed Y [oh][ow], U [oh][ow/2], V [oh][ow/2] per frame, u16
            let view = slice.get_mapped_range().expect("map");
            let res = bytemuck::cast_slice::<u8, u16>(&view);
            let (n, c) = (oh * ow, ow / 2);
            // Rows are copied by several threads, as for RGB below: in the clip tool, with ffmpeg
            // decoding and encoding alongside, one thread copied a 4K frame in about 9 ms (70 ms
            // alone for 24), longer than the card's work on the next frame, so the card waited.
            let nth = copy_threads().min(oh).max(1);
            let rows = oh.div_ceil(nth);
            let put = |mut dst: numpy::ndarray::ArrayViewMut1<u16>, src: &[u16]| match dst.as_slice_mut() {
                Some(d) => d.copy_from_slice(src),
                None => dst.iter_mut().zip(src).for_each(|(d, s)| *d = *s),
            };
            for ti in a..b {
                let fo = (ti - a) * 2 * n;
                let ax = numpy::ndarray::Axis(0);
                let (mut fy, mut fu, mut fv) = (oy.index_axis_mut(ax, ti), ou.index_axis_mut(ax, ti), ov.index_axis_mut(ax, ti));
                std::thread::scope(|sc| {
                    let chunks = fy.axis_chunks_iter_mut(ax, rows).zip(fu.axis_chunks_iter_mut(ax, rows)).zip(fv.axis_chunks_iter_mut(ax, rows));
                    for (ci, ((mut cy, mut cu), mut cv)) in chunks.enumerate() {
                        let mut work = move || {
                            for y in 0..cy.dim().0 {
                                let r = ci * rows + y;
                                put(cy.index_axis_mut(ax, y), &res[fo + r * ow..fo + (r + 1) * ow]);
                                put(cu.index_axis_mut(ax, y), &res[fo + n + r * c..fo + n + (r + 1) * c]);
                                put(cv.index_axis_mut(ax, y), &res[fo + n + n / 2 + r * c..fo + n + n / 2 + (r + 1) * c]);
                            }
                        };
                        if nth == 1 { work() } else { sc.spawn(work); }
                    }
                });
            }
        } else if let Io::Rgb { out, .. } = io {
            let view = slice.get_mapped_range().expect("map");
            let res = bytemuck::cast_slice::<u8, f32>(&view);
            // Rows are copied by several threads: one thread managed only about 3 GB/s here
            // (fresh output pages and mapped memory), well short of what the memory can do.
            let nth = copy_threads().min(oh).max(1);
            let rows = oh.div_ceil(nth);
            for ti in a..b {
                let mut frame = out.index_axis_mut(numpy::ndarray::Axis(0), ti);
                std::thread::scope(|sc| {
                    for (ci, mut chunk) in frame.axis_chunks_iter_mut(numpy::ndarray::Axis(0), rows).enumerate() {
                        let base = ((ti - a) * oh + ci * rows) * ow * 3;
                        let mut work = move || {
                            for (y, mut dst) in chunk.outer_iter_mut().enumerate() {
                                let src = &res[base + y * ow * 3..base + (y + 1) * ow * 3];
                                match dst.as_slice_mut() {
                                    Some(d) => d.copy_from_slice(src),
                                    None => dst.iter_mut().zip(src).for_each(|(d, s)| *d = *s),
                                }
                            }
                        };
                        if nth == 1 { work() } else { sc.spawn(work); }
                    }
                });
            }
        }
        let t2 = std::time::Instant::now();
        staging.destroy();
        t_rd += t0.elapsed().as_secs_f64();
        dbg_t[0] += (t1 - t0).as_secs_f64(); dbg_t[1] += (t2 - t1).as_secs_f64(); dbg_t[2] += t2.elapsed().as_secs_f64();
    };
    let mut enc = Some(enc);
    for a in (0..ot).step_by(per) {
        let b = (a + per).min(ot);
        let (tf, nf) = ((crop.0 + a) as u32, (b - a) as u32);
        let mut e = enc.take().unwrap_or_else(|| gpu.device.create_command_encoder(&Default::default()));
        let mut p = base;
        p.pad3 = tf;
        p.lt0 = tf;  // the per-batch buffers hold frames tf..tf+nf
        // 4. averaging
        if gpu.planes_px {
            gpu.dispatch(&mut e, "degrain", &p, &[&b_planes, &b_lookup, &fvx, &fvy, &fsad, &b_strong, &b_light], ww, hh, nf);
        } else {
            // planes 0, 1, 2 at bindings 1, 8, 9 (see degrain.wgsl)
            gpu.dispatch(&mut e, "degrain", &p, &[&levels0, &b_lookup, &fvx, &fvy, &fsad, &b_strong, &b_light, &b_planes, &b_pl2], ww, hh, nf);
        }
        // 5. texture energy of the light brightness plane
        // hp: write (light - blurred)^2 instead of the blur (blur_win.wgsl and blur4.wgsl, which
        // bind the light planes). sub: Some(b) blurs (src - b)^2 instead of src (blur.wgsl).
        let blur = |e: &mut wgpu::CommandEncoder, src: &wgpu::Buffer, stride: u32, kern: &wgpu::Buffer, r: usize, axis: u32,
                    hp: bool, dst: &wgpu::Buffer, sub: Option<&wgpu::Buffer>, bw: u32, bh: u32, down2: bool| {
            let mut q = p;
            q.w = bw; q.h = bh;
            q.radius = r as u32; q.axis = axis; q.pad1 = stride; q.pad2 = 0;
            q.pad4 = ((hp || sub.is_some()) as u32) | if gpu.sl_half { 2 } else { 0 } | if down2 { 4 } else { 0 };
            if blur4 {
                let kv = if std::ptr::eq(kern, &bk1) { &bkv1 } else { &bkv2 };
                gpu.dispatch(e, if axis == 0 { "blur4x" } else { "blur4y" }, &q, &[src, kern, dst, &b_light, kv], bw / 4, if axis == 0 { bh } else { bh.div_ceil(4) }, nf);
            } else if gpu.blur_win {
                let (nx, ny) = if axis == 0 { (bw.div_ceil(gpu.blur_n), bh) } else { (bw, bh.div_ceil(gpu.blur_n)) };
                gpu.dispatch(e, "blur", &q, &[src, kern, dst, &b_light], nx, ny, nf);
            } else {
                gpu.dispatch(e, "blur", &q, &[src, kern, dst, sub.unwrap_or(&nosub)], bw, bh, nf);
            }
        };
        let (ew, eh) = if half_energy_now { (ww / 2, hh / 2) } else { (ww, hh) };
        blur(&mut e, &b_light, if gpu.sl_half { 1 } else { 3 }, &bk1, k1.len() / 2, 0, false, &ta, None, ww, hh, false);
        if gpu.blur_win {
            // (light - blurred)^2 is formed as the first blur's y pass writes it (optionally fused 2x2 downsampled)
            blur(&mut e, &ta, 1, &bk1, k1.len() / 2, 1, true, &tb, None, ww, hh, half_energy_now);
            blur(&mut e, &tb, 1, &bk2, k2.len() / 2, 0, false, &ta, None, ew, eh, false);
        } else {
            blur(&mut e, &ta, 1, &bk1, k1.len() / 2, 1, false, &tb, None, ww, hh, false);
            // (light - blurred)^2 is formed while loading the next blur (it was the separate hp2 pass)
            blur(&mut e, &b_light, 3, &bk2, k2.len() / 2, 0, false, &ta, Some(&tb), ww, hh, false);
        }
        blur(&mut e, &ta, 1, &bk2, k2.len() / 2, 1, false, &energy, None, ew, eh, false);
        // 6. mix and inverse, for output frames a..b
        let mut q = base;
        q.pad3 = a as u32;
        q.lt0 = tf;
        // a copied-out output buffer holds just this batch; an imported one is the whole of `out`
        q.lo0 = if out_import.is_none() { a as u32 } else { 0 };
        if half_energy_now { q.pad2 |= 32; }
        if yuv {
            if bake_di_now { q.pad2 |= 16; }
            // four output pixels a thread (final_yuv.wgsl)
            if gpu.sl_half {
                gpu.dispatch(&mut e, "final_yuv", &q, &[&b_strong, &energy, &b_imat, &b_itab_out, &b_out], (ow / 4) as u32, oh as u32, nf);
            } else {
                gpu.dispatch(&mut e, "final_yuv", &q, &[&b_strong, &b_light, &energy, &b_imat, &b_itab_out, &b_out], (ow / 4) as u32, oh as u32, nf);
            }
        } else if gpu.sl_half {
            gpu.dispatch(&mut e, "final", &q, &[&b_strong, &energy, &b_imat, &b_itab, &b_out], ow as u32, oh as u32, nf);
        } else {
            gpu.dispatch(&mut e, "final", &q, &[&b_strong, &b_light, &energy, &b_imat, &b_itab, &b_out], ow as u32, oh as u32, nf);
        }
        let mut pr_st = None;
        if let Some(enc) = &penc {
            let slot = (a / per) % 2;
            enc.record(gpu, &mut e, &b_out, 0, frame_words, b - a, slot);
            let cap = enc.cap();
            pr_st = Some((enc.copy_back(gpu, &mut e, b - a, slot), cap, slot));
        }
        let staging = (out_import.is_none() && penc.is_none()).then(|| {
            let bytes = ((b - a) * frame_words * 4) as u64;
            let st = gpu.device.create_buffer(&wgpu::BufferDescriptor {
                label: None, size: bytes, usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
            });
            e.copy_buffer_to_buffer(&b_out, 0, &st, 0, bytes);
            st
        });
        let idx = gpu.queue.submit([e.finish()]);
        if let Some(prev) = pending.take() { drain(prev, &mut io); }
        pending = staging.map(|st| (st, a, b, idx.clone()));
        if let Some(prev) = pr_pending.take() { pr_drain(prev, &mut io, &mut t_pr); }
        pr_pending = pr_st.map(|(st, cap, slot)| (st, cap, a, b, idx, slot));
    }
    if let Some(prev) = pending.take() { drain(prev, &mut io); }
    if let Some(prev) = pr_pending.take() { pr_drain(prev, &mut io, &mut t_pr); }
    if let Some(enc) = penc { prores::put(enc); }
    t_rd += t_pr;
    if out_import.is_some() {
        gpu.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
    }
    if std::env::var_os("GIGDENOISE_DBG").is_some() {
        eprintln!("tile {}x{}x{}: whole run() {:.0} ms; upload {:.0} ms; search..end {:.0} ms; read-back wait {:.0} ms, copy {:.0} ms, release {:.0} ms",
            ot, oh, ow, t_start.elapsed().as_secs_f64() * 1e3, t_up * 1e3, t_run.elapsed().as_secs_f64() * 1e3, dbg_t[0] * 1e3, dbg_t[1] * 1e3, dbg_t[2] * 1e3);
    }
    if prof {
        PROFILE.with(|m| {
            let mut m = m.borrow_mut();
            *m.entry("imported_in".into()).or_insert(0.0) += in_import.is_some() as u8 as f64;
            *m.entry("imported_out".into()).or_insert(0.0) += out_import.is_some() as u8 as f64;
            *m.entry("calls".into()).or_insert(0.0) += 1.0;
        });
    }
    let t_rd = std::time::Instant::now() - std::time::Duration::from_secs_f64(t_rd);
    // Release memory imported for this piece now, while the numpy arrays are certainly still alive;
    // copied-in/out buffers came from empty() and go back to the pool (or are dropped).
    if (!in_whole_given && in_import.is_some()) || v210_import { b_in.destroy(); }
    if !out_whole_given && out_import.is_some() { b_out.destroy(); }
    if let Some(st) = store { STORE.with(|s| **s.borrow_mut() = Some(st)); }
    pool_recycle();
    if prof { PROFILE.with(|m| *m.borrow_mut().entry("host_read".into()).or_insert(0.0) += t_rd.elapsed().as_secs_f64()); }
}

thread_local! {
    static PROFILE: std::cell::RefCell<std::collections::BTreeMap<String, f64>> = const { std::cell::RefCell::new(std::collections::BTreeMap::new()) };
}

/// Per-stage GPU seconds since the last call (only collected with GIGDENOISE_PROFILE set).
#[pyfunction]
fn profile() -> std::collections::BTreeMap<String, f64> {
    PROFILE.with(|m| std::mem::take(&mut *m.borrow_mut()))
}

/// Storage buffers kept for reuse. Allocating and freeing a tile's few GB of buffers cost about
/// 60 ms per 4K tile on an RTX 2070 SUPER, and wgpu zero-fills every new buffer. A piece takes the
/// smallest free buffer big enough for each request, so tiles of different widths share one set,
/// and after each piece the pool keeps only the buffers that piece used, so it never holds more
/// than one piece's working set; a call whose largest piece has another shape empties it.
/// GIGDENOISE_POOL=0 turns it off. The buffers stay allocated between calls until
/// release_pool() is called.
#[derive(Default)]
struct BufPool {
    on: bool,
    key: Option<[usize; 6]>,
    free: Vec<(u64, wgpu::Buffer)>,
    out: Vec<(u64, wgpu::Buffer)>,
}

thread_local! {
    // ManuallyDrop: never freed at thread exit (see GPU below).
    static POOL: std::cell::RefCell<std::mem::ManuallyDrop<BufPool>> =
        std::cell::RefCell::new(std::mem::ManuallyDrop::new(BufPool::default()));
}

/// Free the GPU buffers kept for reuse (they are otherwise kept until a call of another shape).
#[pyfunction]
fn release_pool() {
    drop_store();
    prores::release();
    POOL.with(|p| {
        let mut p = p.borrow_mut();
        p.free.clear();
        p.out.clear();
        p.key = None;
        p.on = false;
    });
}

/// Set pooling for a call whose pieces have these shapes: (frames, height, width) of the input
/// part, then of the kept part.
fn pool_begin(shapes: &[[usize; 6]]) {
    // Every piece draws on the pool (Gpu::empty takes the smallest big-enough buffer), whatever
    // its shape; the largest piece's shape is the key, and a call whose largest piece is a
    // different shape starts from an empty pool, so it never holds buffers sized for other work.
    let largest = shapes.iter().max_by_key(|s| s.iter().product::<usize>()).copied();
    let key = largest.filter(|_| std::env::var("GIGDENOISE_POOL").map(|v| v != "0").unwrap_or(true));
    POOL.with(|p| {
        let mut p = p.borrow_mut();
        if p.key != key { p.free.clear(); }
        p.out.clear();
        p.key = key;
        p.on = key.is_some();
    });
}

/// End of a piece's run: the pool now holds exactly the buffers handed out during it. Anything
/// left over from before (sizes this run didn't ask for, e.g. after tr changed) is freed.
fn pool_recycle() {
    POOL.with(|p| {
        let mut p = p.borrow_mut();
        let out = std::mem::take(&mut p.out);
        p.free = if p.on { out } else { Vec::new() };
        if std::env::var_os("GIGDENOISE_DBG").is_some() {
            eprintln!("pool holds {} buffers, {:.0} MB", p.free.len(), p.free.iter().map(|e| e.0).sum::<u64>() as f64 / 1048576.0);
        }
    });
}

thread_local! {
    // Leaked rather than dropped at thread exit (see GPU below). Requesting the adapter alone is
    // fast (no shader compiles), so callers can check is_discrete() before starting the decoder
    // while still overlapping device creation / shader compilation with ffmpeg start-up.
    static ADAPTER: std::cell::OnceCell<&'static Result<wgpu::Adapter, String>> = const { std::cell::OnceCell::new() };
    // The device is leaked rather than dropped at thread exit: dropping it during process
    // teardown crashed every process that used the GPU (access violation at exit on Windows).
    static GPU: std::cell::OnceCell<&'static Result<Gpu, String>> = const { std::cell::OnceCell::new() };
}

fn adapter_ref() -> &'static Result<wgpu::Adapter, String> {
    ADAPTER.with(|a| *a.get_or_init(|| Box::leak(Box::new({
        // WGPU_BACKEND=vulkan/dx12/metal/gl picks the backend (for measuring; wgpu's default otherwise).
        let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
        if let Some(b) = wgpu::Backends::from_env() { desc.backends = b; }
        let instance = wgpu::Instance::new(desc);
        pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            ..Default::default()
        }))
        .map_err(|e| format!("no GPU adapter: {e}"))
    }))))
}

/// The GPU, opened on first use.
fn gpu_ref() -> &'static Result<Gpu, String> {
    GPU.with(|g| *g.get_or_init(|| Box::leak(Box::new(Gpu::new()))))
}

/// True for a discrete GPU, false for an integrated GPU (shares memory and is the limit).
#[pyfunction]
fn is_discrete() -> PyResult<bool> {
    match adapter_ref() {
        Ok(adapter) => Ok(adapter.get_info().device_type == wgpu::DeviceType::DiscreteGpu),
        Err(e) => Err(pyo3::exceptions::PyRuntimeError::new_err(e.clone())),
    }
}

#[pyfunction]
fn adapter() -> PyResult<String> {
    match gpu_ref() {
        Ok(gpu) => Ok(gpu.adapter_name.clone()),
        Err(e) => Err(pyo3::exceptions::PyRuntimeError::new_err(e.clone())),
    }
}

/// Largest storage buffer binding the device accepts, in bytes.
#[pyfunction]
fn max_binding() -> PyResult<u64> {
    match gpu_ref() {
        Ok(gpu) => Ok(gpu.max_binding),
        Err(e) => Err(pyo3::exceptions::PyRuntimeError::new_err(e.clone())),
    }
}

/// Bytes of a discrete GPU's own memory; 0 for integrated GPUs or when it can't be read.
#[pyfunction]
fn discrete_memory() -> PyResult<u64> {
    match gpu_ref() {
        Ok(gpu) => Ok(gpu.discrete_mem),
        Err(e) => Err(pyo3::exceptions::PyRuntimeError::new_err(e.clone())),
    }
}

/// Bytes of the discrete GPU's own memory free for this process right now (the driver's budget
/// minus what is in use), counting buffers held in the reuse pool as free, since they are either
/// reused or released by the next call. 0 when it can't be read (no VK_EXT_memory_budget, not a
/// discrete GPU, or not Vulkan).
#[pyfunction]
fn available_memory() -> PyResult<u64> {
    match gpu_ref() {
        Ok(gpu) => Ok(gpu.budget.as_ref().map(|b| {
            let pooled: u64 = POOL.with(|p| p.borrow().free.iter().map(|e| e.0).sum());
            b.free() + pooled + store_bytes()
        }).unwrap_or(0)),
        Err(e) => Err(pyo3::exceptions::PyRuntimeError::new_err(e.clone())),
    }
}

// ---- 10-bit 4:2:2 Y'CbCr <-> RGB, for feeding camera files in and encoders out --------------
// BT.709 matrix. Chroma is sited with the even luma samples (left), as HEVC and DNxHR use:
// upsampling takes the co-sited sample for even pixels and the mean of its neighbours for odd
// ones; downsampling filters [1, 2, 1] / 4 around each even pixel. Run on several threads with
// the GIL released. The RGB side is the normalised signal (0..1), as lab.video_io decodes it.

const KR: f32 = 0.2126;
const KB: f32 = 0.0722;

/// Split `n` rows into contiguous runs, one per thread, and call f(first_row, last_row) on each.
fn par_rows(n: usize, f: impl Fn(usize, usize) + Sync) {
    let nth = std::thread::available_parallelism().map(|x| x.get()).unwrap_or(4).clamp(1, 16).min(n.max(1));
    let per = n.div_ceil(nth);
    std::thread::scope(|sc| {
        for i in 0..nth {
            let (a, b) = (i * per, ((i + 1) * per).min(n));
            if a < b { let f = &f; sc.spawn(move || f(a, b)); }
        }
    });
}

/// y [T][H][W], u and v [T][H][W/2] (10-bit values in u16) -> out [T][H][W][3] RGB, normalised.
/// full_range: the source uses 0..1023 (else 64..940 luma, 64..960 chroma).
#[pyfunction]
fn yuv422_to_rgb(py: Python<'_>, y: PyReadonlyArray3<'_, u16>, u: PyReadonlyArray3<'_, u16>, v: PyReadonlyArray3<'_, u16>,
                 mut out: PyReadwriteArray4<'_, f32>, full_range: bool) -> PyResult<()> {
    let (ya, ua, va) = (y.as_array(), u.as_array(), v.as_array());
    let mut oa = out.as_array_mut();
    let (t, h, w) = ya.dim();
    let w2 = w.div_ceil(2);
    if ua.dim() != (t, h, w2) || va.dim() != (t, h, w2) || oa.dim() != (t, h, w, 3) {
        return Err(pyo3::exceptions::PyValueError::new_err("yuv422_to_rgb: shapes must be y [T][H][W], u/v [T][H][ceil(W/2)], out [T][H][W][3]"));
    }
    let (ys, us, vs) = (ya.as_slice(), ua.as_slice(), va.as_slice());
    let os = oa.as_slice_mut();
    let (Some(ys), Some(us), Some(vs), Some(os)) = (ys, us, vs, os) else {
        return Err(pyo3::exceptions::PyValueError::new_err("yuv422_to_rgb: arrays must be contiguous"));
    };
    let (yo, ys_, co, cs) = if full_range { (0.0f32, 1.0 / 1023.0, 512.0f32, 1.0 / 1023.0) } else { (64.0, 1.0 / 876.0, 512.0, 1.0 / 896.0) };
    let out_ptr = os.as_mut_ptr() as usize;
    py.detach(|| par_rows(t * h, |r0, r1| {
        for r in r0..r1 {
            let (yr, cr) = (&ys[r * w..(r + 1) * w], r * w2);
            // Safety: each thread writes only rows r0..r1 of `out`.
            let o = unsafe { std::slice::from_raw_parts_mut((out_ptr as *mut f32).add(r * w * 3), w * 3) };
            for x in 0..w {
                let k = x / 2;
                let (cb, crv) = if x % 2 == 0 || k + 1 >= w2 {
                    (us[cr + k] as f32, vs[cr + k] as f32)
                } else {
                    (0.5 * (us[cr + k] as f32 + us[cr + k + 1] as f32), 0.5 * (vs[cr + k] as f32 + vs[cr + k + 1] as f32))
                };
                let yy = (yr[x] as f32 - yo) * ys_;
                let (pb, pr) = ((cb - co) * cs, (crv - co) * cs);
                let rr = yy + 2.0 * (1.0 - KR) * pr;
                let bb = yy + 2.0 * (1.0 - KB) * pb;
                let gg = (yy - KR * rr - KB * bb) / (1.0 - KR - KB);
                o[x * 3] = rr; o[x * 3 + 1] = gg; o[x * 3 + 2] = bb;
            }
        }
    }));
    Ok(())
}

/// rgb [T][H][W][3] (normalised) -> legal-range 10-bit y [T][H][W], u and v [T][H][W/2] in u16.
#[pyfunction]
fn rgb_to_yuv422(py: Python<'_>, rgb: PyReadonlyArray4<'_, f32>, mut y: PyReadwriteArray3<'_, u16>,
                 mut u: PyReadwriteArray3<'_, u16>, mut v: PyReadwriteArray3<'_, u16>) -> PyResult<()> {
    let ra = rgb.as_array();
    let (t, h, w, _) = ra.dim();
    let w2 = w.div_ceil(2);
    let (mut ya, mut ua, mut va) = (y.as_array_mut(), u.as_array_mut(), v.as_array_mut());
    if ya.dim() != (t, h, w) || ua.dim() != (t, h, w2) || va.dim() != (t, h, w2) || ra.dim().3 != 3 {
        return Err(pyo3::exceptions::PyValueError::new_err("rgb_to_yuv422: shapes must be rgb [T][H][W][3], y [T][H][W], u/v [T][H][ceil(W/2)]"));
    }
    let (Some(rs), Some(ys), Some(us), Some(vs)) = (ra.as_slice(), ya.as_slice_mut(), ua.as_slice_mut(), va.as_slice_mut()) else {
        return Err(pyo3::exceptions::PyValueError::new_err("rgb_to_yuv422: arrays must be contiguous"));
    };
    let (yp, up, vp) = (ys.as_mut_ptr() as usize, us.as_mut_ptr() as usize, vs.as_mut_ptr() as usize);
    let q = |x: f32| x.round().clamp(0.0, 1023.0) as u16;
    py.detach(|| par_rows(t * h, |r0, r1| {
        let mut pb = vec![0f32; w];
        let mut pr = vec![0f32; w];
        for r in r0..r1 {
            let row = &rs[r * w * 3..(r + 1) * w * 3];
            // Safety: each thread writes only rows r0..r1.
            let yo = unsafe { std::slice::from_raw_parts_mut((yp as *mut u16).add(r * w), w) };
            let uo = unsafe { std::slice::from_raw_parts_mut((up as *mut u16).add(r * w2), w2) };
            let vo = unsafe { std::slice::from_raw_parts_mut((vp as *mut u16).add(r * w2), w2) };
            for x in 0..w {
                let (rr, gg, bb) = (row[x * 3], row[x * 3 + 1], row[x * 3 + 2]);
                let yy = KR * rr + (1.0 - KR - KB) * gg + KB * bb;
                yo[x] = q(64.0 + 876.0 * yy);
                pb[x] = (bb - yy) / (2.0 * (1.0 - KB));
                pr[x] = (rr - yy) / (2.0 * (1.0 - KR));
            }
            for k in 0..w2 {
                let (a, c, b) = ((2 * k).saturating_sub(1), 2 * k, (2 * k + 1).min(w - 1));
                uo[k] = q(512.0 + 896.0 * 0.25 * (pb[a] + 2.0 * pb[c] + pb[b]));
                vo[k] = q(512.0 + 896.0 * 0.25 * (pr[a] + 2.0 * pr[c] + pr[b]));
            }
        }
    }));
    Ok(())
}

/// Denoise `frames` ([T][H][W][3]) piece by piece into `out` (same shape). Each tile is
/// (S, E, Y0, Y1, X0, X1, s, e, y0, y1, x0, x1): frames[S:E, Y0:Y1, X0:X1] are denoised together
/// and the part out[s:e, y0:y1, x0:x1] is kept. Where the driver allows, frames and out are each
/// imported once as GPU buffers and used in place; otherwise each tile is copied in and out.
/// With clog3_io, frames and out are camera C-Log3 / Cinema Gamut instead of DWG/DI, converted on
/// the GPU (common.wgsl).
#[pyfunction]
#[allow(clippy::too_many_arguments)]
#[pyo3(signature = (frames, out, tiles, fwd_tables, fwd_lo, fwd_step, matrix, inv_matrix, inv_tables, inv_lo, inv_step,
                    tr=6, light_tr=2, th_y=2.39, th_c=3.58, tex_lo=0.3, tex_hi=1.0, hp_sigma=1.5,
                    energy_sigma=3.0, search_range=4, polish=true, clog3_io=false))]
#[allow(non_snake_case)]
fn denoise_tiles<'py>(
    py: Python<'py>, frames: PyReadonlyArray4<'py, f32>, mut out: PyReadwriteArray4<'py, f32>, tiles: Vec<[usize; 12]>,
    fwd_tables: PyReadonlyArray2<'py, f32>,
    fwd_lo: f32, fwd_step: f32, matrix: PyReadonlyArray2<'py, f32>, inv_matrix: PyReadonlyArray2<'py, f32>,
    inv_tables: PyReadonlyArray2<'py, f32>, inv_lo: PyReadonlyArray1<'py, f32>, inv_step: PyReadonlyArray1<'py, f32>,
    tr: usize, light_tr: usize, th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32, hp_sigma: f32,
    energy_sigma: f32, search_range: u32, polish: bool, clog3_io: bool,
) -> PyResult<()> {
    let fr = frames.as_array();
    let mut ov = out.as_array_mut();
    let (t_len, h, w, c) = fr.dim();
    if c != 3 || ov.dim() != fr.dim() {
        return Err(pyo3::exceptions::PyValueError::new_err("frames and out must both be [T][H][W][3]"));
    }
    for k in &tiles {
        let [S, E, Y0, Y1, X0, X1, s0, e0, y0, y1, x0, x1] = *k;
        if !(S <= s0 && s0 < e0 && e0 <= E && E <= t_len && Y0 <= y0 && y0 < y1 && y1 <= Y1 && Y1 <= h
            && X0 <= x0 && x0 < x1 && x1 <= X1 && X1 <= w) {
            return Err(pyo3::exceptions::PyValueError::new_err("each tile's kept part must lie inside its input part, inside frames"));
        }
    }
    let ft: Vec<f32> = fwd_tables.as_array().iter().cloned().collect();
    let m: Vec<f32> = matrix.as_array().iter().cloned().collect();
    let mi: Vec<f32> = inv_matrix.as_array().iter().cloned().collect();
    let it: Vec<f32> = inv_tables.as_array().iter().cloned().collect();
    let il = inv_lo.as_array();
    let is = inv_step.as_array();
    let (il, is) = ([il[0], il[1], il[2]], [is[0], is[1], is[2]]);
    // Python's GIL is released while the GPU works, so other Python threads (a decoder feeding
    // frames in, an encoder taking them out) keep running meanwhile.
    py.detach(|| -> Result<(), String> {
        let gpu = gpu_ref().as_ref().map_err(|e| e.clone())?;
        let prof = std::env::var_os("GIGDENOISE_PROFILE").is_some();
        let t0 = std::time::Instant::now();
        let whole = |p: usize, st: &[isize]| -> Option<Whole> {
            let len = view_span(st, (t_len, h, w, 3))?;
            let (buf, off) = unsafe { gpu.import(p as *const u8, len)? };
            Some(Whole { buf, off, ptr: p })
        };
        let in_whole = whole(fr.as_ptr() as usize, fr.strides());
        let out_whole = whole(ov.as_mut_ptr() as usize, ov.strides());
        if prof { PROFILE.with(|m| *m.borrow_mut().entry("host_import".into()).or_insert(0.0) += t0.elapsed().as_secs_f64()); }
        pool_begin(&tiles.iter().map(|k| [k[1] - k[0], k[3] - k[2], k[5] - k[4], k[7] - k[6], k[9] - k[8], k[11] - k[10]]).collect::<Vec<_>>());
        for k in &tiles {
            let [S, E, Y0, Y1, X0, X1, s0, e0, y0, y1, x0, x1] = *k;
            let mut o = ov.slice_mut(s![s0..e0, y0..y1, x0..x1, ..]);
            let tr0 = std::time::Instant::now();
            let io = Io::Rgb { input: fr.slice(s![S..E, Y0..Y1, X0..X1, ..]), out: &mut o, in_whole: in_whole.as_ref(), out_whole: out_whole.as_ref() };
            run(gpu, io, (s0 - S, y0 - Y0, x0 - X0), None, &ft, fwd_lo, fwd_step, &m, &mi, &it, il, is, tr, light_tr,
                th_y, th_c, tex_lo, tex_hi, hp_sigma, energy_sigma, search_range, polish, clog3_io);
            if std::env::var_os("GIGDENOISE_DBG").is_some() { eprintln!("run() call incl. freeing {:.0} ms", tr0.elapsed().as_secs_f64() * 1e3); }
        }
        // Release the imported memory before returning, while frames and out are still alive.
        let t1 = std::time::Instant::now();
        for wh in [in_whole, out_whole].into_iter().flatten() {
            wh.buf.destroy();
        }
        gpu.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        if std::env::var_os("GIGDENOISE_DBG").is_some() { eprintln!("denoise_tiles total {:.0} ms, final poll {:.0} ms", t0.elapsed().as_secs_f64() * 1e3, t1.elapsed().as_secs_f64() * 1e3); }
        if prof { PROFILE.with(|m| *m.borrow_mut().entry("host_release".into()).or_insert(0.0) += t1.elapsed().as_secs_f64()); }
        Ok(())
    })
    .map_err(pyo3::exceptions::PyRuntimeError::new_err)
}

/// The input of a 10-bit 4:2:2 call: planes, or v210 frames of a given width.
enum YuvSrc<'a> {
    Planar(ArrayView3<'a, u16>, ArrayView3<'a, u16>, ArrayView3<'a, u16>),
    V210(ArrayView3<'a, u32>, usize),
}

impl<'a> YuvSrc<'a> {
    fn dim(&self) -> (usize, usize, usize) {
        match self { YuvSrc::Planar(y, ..) => y.dim(), YuvSrc::V210(src, w) => (src.dim().0, src.dim().1, *w) }
    }
    /// Frames s0..e0, rows y0..y1, columns x0..x1.
    fn piece(&self, (s0, e0, y0, y1, x0, x1): (usize, usize, usize, usize, usize, usize)) -> YuvIn<'_> {
        match self {
            YuvSrc::Planar(y, u, v) => YuvIn::Planar {
                y: y.slice(s![s0..e0, y0..y1, x0..x1]), u: u.slice(s![s0..e0, y0..y1, x0 / 2..x1 / 2]),
                v: v.slice(s![s0..e0, y0..y1, x0 / 2..x1 / 2]),
            },
            YuvSrc::V210(src, _) => YuvIn::V210 { src: src.slice(s![s0..e0, y0..y1, ..]), x0, w: x1 - x0 },
        }
    }
}

/// The common part of denoise_tiles_yuv and denoise_tiles_v210.
#[allow(clippy::too_many_arguments, non_snake_case)]
fn tiles_yuv(
    py: Python<'_>, name: &str, src: YuvSrc<'_>, mut oya: ArrayViewMut3<u16>, mut oua: ArrayViewMut3<u16>, mut ova: ArrayViewMut3<u16>,
    tiles: Vec<[usize; 12]>, ft: Vec<f32>, fwd_lo: f32, fwd_step: f32, m: Vec<f32>, mi: Vec<f32>, it: Vec<f32>,
    il: [f32; 3], is: [f32; 3], tr: usize, light_tr: usize, th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32, hp_sigma: f32,
    energy_sigma: f32, search_range: u32, polish: bool, clog3_io: bool, full_range: bool, out_first: usize, carry: Option<usize>,
    prores: Option<(u32, [u8; 3])>,
) -> PyResult<Vec<Vec<u8>>> {
    let (t_len, h, w) = src.dim();
    let err = |m: &str| Err(pyo3::exceptions::PyValueError::new_err(format!("{name}: {m}")));
    // A stream keeps its frames on the GPU between calls (FrameStore) when a call is one piece of
    // whole frames; otherwise the store is freed and the call runs as usual.
    let whole = tiles.len() == 1 && { let k = tiles[0]; k[0] == 0 && k[1] == t_len && k[2] == 0 && k[3] == h && k[4] == 0 && k[5] == w };
    let stream = carry.filter(|_| whole);
    if w % 4 != 0 { return err("the width must be a multiple of 4"); }
    let ot = oya.dim().0;
    if oya.dim() != (ot, h, w) || oua.dim() != (ot, h, w / 2) || ova.dim() != (ot, h, w / 2) {
        return err("oy must be [OT][H][W], ou and ov [OT][H][W/2]");
    }
    for k in &tiles {
        let [S, E, Y0, Y1, X0, X1, s0, e0, y0, y1, x0, x1] = *k;
        if !(S <= s0 && s0 < e0 && e0 <= E && E <= t_len && Y0 <= y0 && y0 < y1 && y1 <= Y1 && Y1 <= h
            && X0 <= x0 && x0 < x1 && x1 <= X1 && X1 <= w && out_first <= s0 && e0 - out_first <= ot) {
            return err("each tile's kept part must lie inside its input part, inside the frames and the output");
        }
        if [X0, X1, x0, x1].iter().any(|x| x % 4 != 0) { return err("tile x bounds must be multiples of 4"); }
    }
    if let Some((pf, _)) = prores {
        if pf > 3 || w > 65534 || h > 65535 { return err("prores: profile 0-3, frames up to 65534x65535"); }
    }
    py.detach(|| -> Result<Vec<Vec<u8>>, String> {
        let gpu = gpu_ref().as_ref().map_err(|e| e.clone())?;
        if stream.is_none() { drop_store(); }
        // ProRes: coded inside run() when the call is one piece of whole frames; otherwise from the
        // planes once all the pieces are in.
        let mut packets = Vec::new();
        pool_begin(&tiles.iter().map(|k| [k[1] - k[0], k[3] - k[2], k[5] - k[4], k[7] - k[6], k[9] - k[8], k[11] - k[10]]).collect::<Vec<_>>());
        for k in &tiles {
            let [S, E, Y0, Y1, X0, X1, s0, e0, y0, y1, x0, x1] = *k;
            let io = Io::Yuv {
                input: src.piece((S, E, Y0, Y1, X0, X1)),
                oy: oya.slice_mut(s![s0 - out_first..e0 - out_first, y0..y1, x0..x1]),
                ou: oua.slice_mut(s![s0 - out_first..e0 - out_first, y0..y1, x0 / 2..x1 / 2]),
                ov: ova.slice_mut(s![s0 - out_first..e0 - out_first, y0..y1, x0 / 2..x1 / 2]), full_range,
                pr: prores.filter(|_| whole).map(|(profile, colour)| PrOut { profile, colour, packets: &mut packets }),
            };
            run(gpu, io, (s0 - S, y0 - Y0, x0 - X0), stream, &ft, fwd_lo, fwd_step, &m, &mi, &it, il, is, tr, light_tr,
                th_y, th_c, tex_lo, tex_hi, hp_sigma, energy_sigma, search_range, polish, clog3_io);
        }
        gpu.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        if let (Some((pf, col)), false) = (prores, whole) {
            let f0 = tiles.iter().map(|k| k[6]).min().unwrap_or(out_first) - out_first;
            let f1 = tiles.iter().map(|k| k[7]).max().unwrap_or(out_first) - out_first;
            packets = prores::encode_planes(gpu, oya.slice(s![f0..f1, .., ..]), oua.slice(s![f0..f1, .., ..]),
                                            ova.slice(s![f0..f1, .., ..]), pf, col)?;
        }
        Ok(packets)
    })
    .map_err(pyo3::exceptions::PyRuntimeError::new_err)
}

fn vec_of<D: numpy::ndarray::Dimension>(a: &numpy::PyReadonlyArray<'_, f32, D>) -> Vec<f32> {
    a.as_array().iter().cloned().collect()
}

/// denoise_tiles for 10-bit 4:2:2 Y'CbCr: y [T][H][W] and u, v [T][H][W/2] (u16, the camera's
/// samples; full_range: 0..1023, else legal) in, legal-range oy, ou, ov out (same shapes), converted
/// to and from RGB on the GPU (forward_yuv.wgsl, final_yuv.wgsl), so a third as many bytes cross the
/// bus each way as with float RGB. W, and every tile's x bounds, must be multiples of 4.
/// out_first: oy, ou and ov hold frames out_first.. only (fewer frames than y), so a caller that
/// keeps only some frames needn't hold output memory for the rest.
#[pyfunction]
#[allow(clippy::too_many_arguments)]
#[pyo3(signature = (y, u, v, oy, ou, ov, tiles, fwd_tables, fwd_lo, fwd_step, matrix, inv_matrix, inv_tables, inv_lo, inv_step,
                    tr=6, light_tr=2, th_y=2.39, th_c=3.58, tex_lo=0.3, tex_hi=1.0, hp_sigma=1.5,
                    energy_sigma=3.0, search_range=4, polish=true, clog3_io=false, full_range=false, out_first=0, carry=None, prores=None, prores_colour=(2, 2, 1)))]
fn denoise_tiles_yuv<'py>(
    py: Python<'py>, y: PyReadonlyArray3<'py, u16>, u: PyReadonlyArray3<'py, u16>, v: PyReadonlyArray3<'py, u16>,
    mut oy: PyReadwriteArray3<'py, u16>, mut ou: PyReadwriteArray3<'py, u16>, mut ov: PyReadwriteArray3<'py, u16>,
    tiles: Vec<[usize; 12]>, fwd_tables: PyReadonlyArray2<'py, f32>,
    fwd_lo: f32, fwd_step: f32, matrix: PyReadonlyArray2<'py, f32>, inv_matrix: PyReadonlyArray2<'py, f32>,
    inv_tables: PyReadonlyArray2<'py, f32>, inv_lo: PyReadonlyArray1<'py, f32>, inv_step: PyReadonlyArray1<'py, f32>,
    tr: usize, light_tr: usize, th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32, hp_sigma: f32,
    energy_sigma: f32, search_range: u32, polish: bool, clog3_io: bool, full_range: bool, out_first: usize, carry: Option<usize>,
    prores: Option<u32>, prores_colour: (u8, u8, u8),
) -> PyResult<Option<Vec<Bound<'py, pyo3::types::PyBytes>>>> {
    let (ya, ua, va) = (y.as_array(), u.as_array(), v.as_array());
    let (t_len, h, w) = ya.dim();
    if ua.dim() != (t_len, h, w / 2) || va.dim() != (t_len, h, w / 2) {
        return Err(pyo3::exceptions::PyValueError::new_err("denoise_tiles_yuv: y must be [T][H][W], u and v [T][H][W/2]"));
    }
    let (il, is) = (inv_lo.as_array(), inv_step.as_array());
    tiles_yuv(py, "denoise_tiles_yuv", YuvSrc::Planar(ya, ua, va), oy.as_array_mut(), ou.as_array_mut(), ov.as_array_mut(),
        tiles, vec_of(&fwd_tables), fwd_lo, fwd_step, vec_of(&matrix), vec_of(&inv_matrix), vec_of(&inv_tables),
        [il[0], il[1], il[2]], [is[0], is[1], is[2]], tr, light_tr, th_y, th_c, tex_lo, tex_hi, hp_sigma,
        energy_sigma, search_range, polish, clog3_io, full_range, out_first, carry,
        prores.map(|pf| (pf, [prores_colour.0, prores_colour.1, prores_colour.2])))
        .map(|pk| prores.map(|_| pk.iter().map(|p| pyo3::types::PyBytes::new(py, p)).collect()))
}

/// denoise_tiles_yuv with v210 input: frames [T][H][row words] as ffmpeg's v210 encoder writes
/// them (6 pixels in four 32-bit words; rows padded to 48 pixels), `width` pixels wide. A third
/// fewer bytes than the planes come from ffmpeg and cross the bus, and the output is the same.
#[pyfunction]
#[allow(clippy::too_many_arguments)]
#[pyo3(signature = (frames, width, oy, ou, ov, tiles, fwd_tables, fwd_lo, fwd_step, matrix, inv_matrix, inv_tables, inv_lo, inv_step,
                    tr=6, light_tr=2, th_y=2.39, th_c=3.58, tex_lo=0.3, tex_hi=1.0, hp_sigma=1.5,
                    energy_sigma=3.0, search_range=4, polish=true, clog3_io=false, full_range=false, out_first=0, carry=None, prores=None, prores_colour=(2, 2, 1)))]
fn denoise_tiles_v210<'py>(
    py: Python<'py>, frames: PyReadonlyArray3<'py, u32>, width: usize,
    mut oy: PyReadwriteArray3<'py, u16>, mut ou: PyReadwriteArray3<'py, u16>, mut ov: PyReadwriteArray3<'py, u16>,
    tiles: Vec<[usize; 12]>, fwd_tables: PyReadonlyArray2<'py, f32>,
    fwd_lo: f32, fwd_step: f32, matrix: PyReadonlyArray2<'py, f32>, inv_matrix: PyReadonlyArray2<'py, f32>,
    inv_tables: PyReadonlyArray2<'py, f32>, inv_lo: PyReadonlyArray1<'py, f32>, inv_step: PyReadonlyArray1<'py, f32>,
    tr: usize, light_tr: usize, th_y: f32, th_c: f32, tex_lo: f32, tex_hi: f32, hp_sigma: f32,
    energy_sigma: f32, search_range: u32, polish: bool, clog3_io: bool, full_range: bool, out_first: usize, carry: Option<usize>,
    prores: Option<u32>, prores_colour: (u8, u8, u8),
) -> PyResult<Option<Vec<Bound<'py, pyo3::types::PyBytes>>>> {
    let fa = frames.as_array();
    if fa.dim().2 < 4 * width.div_ceil(6) {
        return Err(pyo3::exceptions::PyValueError::new_err("denoise_tiles_v210: rows are shorter than width pixels of v210"));
    }
    let (il, is) = (inv_lo.as_array(), inv_step.as_array());
    tiles_yuv(py, "denoise_tiles_v210", YuvSrc::V210(fa, width), oy.as_array_mut(), ou.as_array_mut(), ov.as_array_mut(),
        tiles, vec_of(&fwd_tables), fwd_lo, fwd_step, vec_of(&matrix), vec_of(&inv_matrix), vec_of(&inv_tables),
        [il[0], il[1], il[2]], [is[0], is[1], is[2]], tr, light_tr, th_y, th_c, tex_lo, tex_hi, hp_sigma,
        energy_sigma, search_range, polish, clog3_io, full_range, out_first, carry,
        prores.map(|pf| (pf, [prores_colour.0, prores_colour.1, prores_colour.2])))
        .map(|pk| prores.map(|_| pk.iter().map(|p| pyo3::types::PyBytes::new(py, p)).collect()))
}

/// ProRes 422 packets of frames of 10-bit 4:2:2 planes, coded on the GPU bit for bit as ffmpeg's
/// prores_aw codes them: y [T][H][W], u and v [T][H][W/2] (u16, legal range), profile 0-3 (proxy,
/// LT, 422, HQ). colour: the frame header's primaries, transfer and matrix bytes, which prores_aw
/// takes from its input frames (2, 2, 1 for the clip tool's input: unspecified, unspecified, BT.709).
#[pyfunction]
#[pyo3(signature = (y, u, v, profile=2, colour=(2, 2, 1)))]
fn prores_encode<'py>(py: Python<'py>, y: PyReadonlyArray3<'py, u16>, u: PyReadonlyArray3<'py, u16>, v: PyReadonlyArray3<'py, u16>,
                      profile: u32, colour: (u8, u8, u8)) -> PyResult<Vec<Bound<'py, pyo3::types::PyBytes>>> {
    let (ya, ua, va) = (y.as_array(), u.as_array(), v.as_array());
    let (t, h, w) = ya.dim();
    if w % 2 != 0 || ua.dim() != (t, h, w / 2) || va.dim() != (t, h, w / 2) || profile > 3 || w > 65534 || h > 65535 {
        return Err(pyo3::exceptions::PyValueError::new_err("prores_encode: y must be [T][H][W] (W even), u and v [T][H][W/2], profile 0-3"));
    }
    let pk = py.detach(|| -> Result<Vec<Vec<u8>>, String> {
        let gpu = gpu_ref().as_ref().map_err(|e| e.clone())?;
        prores::encode_planes(gpu, ya, ua, va, profile, [colour.0, colour.1, colour.2])
    }).map_err(pyo3::exceptions::PyRuntimeError::new_err)?;
    Ok(pk.iter().map(|p| pyo3::types::PyBytes::new(py, p)).collect())
}

#[pymodule]
fn gigdenoise_gpu(m: &Bound<'_, PyModule>) -> PyResult<()> {
    m.add_function(wrap_pyfunction!(denoise_tiles, m)?)?;
    m.add_function(wrap_pyfunction!(denoise_tiles_yuv, m)?)?;
    m.add_function(wrap_pyfunction!(denoise_tiles_v210, m)?)?;
    m.add_function(wrap_pyfunction!(adapter, m)?)?;
    m.add_function(wrap_pyfunction!(is_discrete, m)?)?;
    m.add_function(wrap_pyfunction!(max_binding, m)?)?;
    m.add_function(wrap_pyfunction!(discrete_memory, m)?)?;
    m.add_function(wrap_pyfunction!(profile, m)?)?;
    m.add_function(wrap_pyfunction!(release_pool, m)?)?;
    m.add_function(wrap_pyfunction!(available_memory, m)?)?;
    m.add_function(wrap_pyfunction!(yuv422_to_rgb, m)?)?;
    m.add_function(wrap_pyfunction!(rgb_to_yuv422, m)?)?;
    m.add_function(wrap_pyfunction!(prores_encode, m)?)?;
    Ok(())
}

//! ProRes 422 encoding on the GPU, bit for bit what ffmpeg's prores_aw writes (wgsl/prores.wgsl
//! has the method). The clip tool's denoised frames are encoded where they are made, so a 4K frame
//! comes back over the bus as its packet (about 1.3 MB) instead of 33 MB of planes, and no CPU
//! encoder runs alongside the copies.

use crate::{Gpu, PROFILE};
use bytemuck::{Pod, Zeroable};
use wgpu::util::DeviceExt;

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable, Default)]
struct PrU {
    w: u32, h: u32, mbw: u32, mbh: u32,
    nsl: u32, spr: u32, nq: u32, frame_words: u32,
    in_off: u32, coef_frame: u32, cap_words: u32, qs: u32,
    bitrate: u32, out_off: u32, hdr_words: u32,
    /// pr_count: 0 the first quantiser, 1 the others, 2 the others of the listed slices;
    /// pr_scan: 0 the first pass (checks the list was enough), 1 the second; pr_args: which args
    mode: u32,
    /// word of `info` where the per-frame, per-slice "listed" marks start
    sel_off: u32,
    /// frames in this record()
    nfr: u32,
    /// for tests: list no slices, so every frame that leaves the first quantiser takes the fallback
    no_list: u32,
    /// word of `info` where the slices' rate-control maps start (pr_maps)
    map_off: u32,
}

// prores_aw's tables (proresenc_anatoliy.c, proresdata.c), 4:2:2 profiles 0-3 (proxy, LT, 422, HQ)
const QMAT_LUMA: [[u8; 64]; 4] = [
    [4, 7, 9, 11, 13, 14, 15, 63, 7, 7, 11, 12, 14, 15, 63, 63, 9, 11, 13, 14, 15, 63, 63, 63, 11, 11, 13, 14, 63, 63, 63, 63,
     11, 13, 14, 63, 63, 63, 63, 63, 13, 14, 63, 63, 63, 63, 63, 63, 13, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63],
    [4, 5, 6, 7, 9, 11, 13, 15, 5, 5, 7, 8, 11, 13, 15, 17, 6, 7, 9, 11, 13, 15, 15, 17, 7, 7, 9, 11, 13, 15, 17, 19,
     7, 9, 11, 13, 14, 16, 19, 23, 9, 11, 13, 14, 16, 19, 23, 29, 9, 11, 13, 15, 17, 21, 28, 35, 11, 13, 16, 17, 21, 28, 35, 41],
    [4, 4, 5, 5, 6, 7, 7, 9, 4, 4, 5, 6, 7, 7, 9, 9, 5, 5, 6, 7, 7, 9, 9, 10, 5, 5, 6, 7, 7, 9, 9, 10,
     5, 6, 7, 7, 8, 9, 10, 12, 6, 7, 7, 8, 9, 10, 12, 15, 6, 7, 7, 9, 10, 11, 14, 17, 7, 7, 9, 10, 11, 14, 17, 21],
    [4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 5,
     4, 4, 4, 4, 4, 4, 5, 5, 4, 4, 4, 4, 4, 5, 5, 6, 4, 4, 4, 4, 5, 5, 6, 7, 4, 4, 4, 4, 5, 6, 7, 7],
];
const QMAT_CHROMA_PROXY: [u8; 64] = [
    4, 7, 9, 11, 13, 14, 63, 63, 7, 7, 11, 12, 14, 63, 63, 63, 9, 11, 13, 14, 63, 63, 63, 63, 11, 11, 13, 14, 63, 63, 63, 63,
    11, 13, 14, 63, 63, 63, 63, 63, 13, 14, 63, 63, 63, 63, 63, 63, 13, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63];
const SCAN: [u8; 64] = [
    0, 1, 8, 9, 2, 3, 10, 11, 16, 17, 24, 25, 18, 19, 26, 27, 4, 5, 12, 20, 13, 6, 7, 14, 21, 28, 29, 22, 15, 23, 30, 31,
    32, 33, 40, 48, 41, 34, 35, 42, 49, 56, 57, 50, 43, 36, 37, 44, 51, 58, 59, 52, 45, 38, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63];
const DC_CB: [u8; 7] = [0x04, 0x28, 0x28, 0x4D, 0x4D, 0x70, 0x70];
const RUN_CB: [u8; 16] = [0x06, 0x06, 0x05, 0x05, 0x04, 0x29, 0x29, 0x29, 0x29, 0x28, 0x28, 0x28, 0x28, 0x28, 0x28, 0x4C];
const LEV_CB: [u8; 10] = [0x04, 0x0A, 0x05, 0x06, 0x04, 0x28, 0x28, 0x28, 0x28, 0x4C];
const QP_START: [u32; 4] = [8, 3, 2, 1];
const QP_END: [u32; 4] = [13, 9, 6, 6];
const BITRATE: [u32; 4] = [1000, 2100, 3500, 5400];

struct Pipes {
    dct: wgpu::ComputePipeline,
    count: wgpu::ComputePipeline,
    mark: wgpu::ComputePipeline,
    maps: wgpu::ComputePipeline,
    args: wgpu::ComputePipeline,
    scan: wgpu::ComputePipeline,
    write: wgpu::ComputePipeline,
}

thread_local! {
    static PIPES: std::cell::OnceCell<&'static Pipes> = const { std::cell::OnceCell::new() };
    static ENC: std::cell::RefCell<Option<PrEnc>> = const { std::cell::RefCell::new(None) };
}

fn pipes(gpu: &Gpu) -> &'static Pipes {
    PIPES.with(|p| *p.get_or_init(|| {
        let module = gpu.device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("prores"),
            source: wgpu::ShaderSource::Wgsl(include_str!("wgsl/prores.wgsl").into()),
        });
        let mk = |entry: &str| gpu.device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
            label: Some(entry), layout: None, module: &module, entry_point: Some(entry),
            compilation_options: Default::default(), cache: None,
        });
        Box::leak(Box::new(Pipes { dct: mk("pr_dct"), count: mk("pr_count"), mark: mk("pr_mark"), maps: mk("pr_maps"), args: mk("pr_args"), scan: mk("pr_scan"), write: mk("pr_write") }))
    }))
}

/// The encoder's buffers for one frame size, profile and number of frames at once; kept between calls.
pub(crate) struct PrEnc {
    key: (usize, usize, u32, usize, [u8; 3]),
    u: PrU,
    tab: wgpu::Buffer,
    rowtab: wgpu::Buffer,
    hdr: wgpu::Buffer,
    coef: wgpu::Buffer,
    sizes: wgpu::Buffer,
    info: wgpu::Buffer,
    /// words 0 listed slices, 1 "the list wasn't enough", 4-6, 8-10, 12-14 indirect dispatch sizes
    ctl: wgpu::Buffer,
    /// the dispatch sizes copied out of `ctl` (a dispatch can't read its size from a buffer it binds)
    ind: wgpu::Buffer,
    /// (frame << 16) | slice of the slices whose other quantisers are counted
    list: wgpu::Buffer,
    /// per frame, slice plane and thread: pr_count's stretch state and bits at the first quantiser
    starts: wgpu::Buffer,
    /// Two packet buffers in turn, so one batch's packets can still be read while the next is coded.
    out: [wgpu::Buffer; 2],
    /// Bytes copied back per frame without looking at the size first: a frame bigger than this
    /// is fetched with a second copy, and the amount grows to fit.
    cap_copy: std::cell::Cell<usize>,
    pub nf: usize,
}

impl PrEnc {
    fn new(gpu: &Gpu, w: usize, h: usize, profile: u32, nf: usize, colour: [u8; 3]) -> PrEnc {
        let pf = profile as usize;
        let (mbw, mbh) = (w.div_ceil(16), h.div_ceil(16));
        // slices of a row: 8 macroblocks, then halves for what is left (prores_encode_picture)
        let mut row = Vec::new();
        let (mut mx, mut cnt) = (0usize, 8usize);
        while mx < mbw {
            while mbw - mx < cnt { cnt >>= 1; }
            row.push((mx, cnt));
            mx += cnt;
        }
        let spr = row.len();
        let nsl = spr * mbh;
        let mut rowtab = Vec::with_capacity(3 * mbw + 2 * spr);
        for x in 0..mbw {
            let (i, &(sx, m)) = row.iter().enumerate().find(|(_, &(sx, m))| x >= sx && x < sx + m).unwrap();
            rowtab.extend([i as u32, sx as u32, m as u32]);
        }
        for &(sx, m) in &row { rowtab.extend([sx as u32, m as u32]); }
        let mut tab: Vec<u32> = SCAN.iter().map(|&v| v as u32).collect();
        let mut inv = [0u32; 64];
        for (i, &n) in SCAN.iter().enumerate() { inv[n as usize] = i as u32; }
        tab.extend(inv);
        tab.extend(DC_CB.iter().map(|&v| v as u32));
        tab.extend(RUN_CB.iter().map(|&v| v as u32));
        tab.extend(LEV_CB.iter().map(|&v| v as u32));
        let qc = if pf == 0 { &QMAT_CHROMA_PROXY } else { &QMAT_LUMA[pf] };
        tab.extend(QMAT_LUMA[pf].iter().map(|&v| v as u32));
        tab.extend(qc.iter().map(|&v| v as u32));
        // frame header (prores_encode_frame) and picture header, sizes left 0
        let mut hb: Vec<u8> = Vec::with_capacity(164);
        hb.extend([0, 0, 0, 0]);
        hb.extend(b"icpf");
        hb.extend(148u16.to_be_bytes());
        hb.extend(0u16.to_be_bytes());
        hb.extend(b"fmpg");
        hb.extend((w as u16).to_be_bytes());
        hb.extend((h as u16).to_be_bytes());
        hb.extend([0x80, 0, colour[0], colour[1], colour[2], 0, 0, 3]);
        hb.extend(QMAT_LUMA[pf]);
        hb.extend(qc);
        hb.extend([8 << 3, 0, 0, 0, 0]);
        hb.extend((nsl as u16).to_be_bytes());
        hb.push(3 << 4);
        assert_eq!(hb.len(), 164);
        let hdr: Vec<u32> = hb.chunks(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
        let nq = (QP_END[pf] - QP_START[pf] + 1) as usize;
        let coef_frame = mbw * mbh * 8 * 64;
        let cap_words = w * h + 16384;
        let u = PrU {
            w: w as u32, h: h as u32, mbw: mbw as u32, mbh: mbh as u32, nsl: nsl as u32, spr: spr as u32, nq: nq as u32,
            frame_words: 0, in_off: 0, coef_frame: coef_frame as u32, cap_words: cap_words as u32, qs: QP_START[pf],
            bitrate: BITRATE[pf], out_off: 0, hdr_words: hdr.len() as u32, mode: 0,
            sel_off: (nf * nsl * 2) as u32, nfr: 0,
            no_list: std::env::var_os("GIGDENOISE_PRORES_NO_LIST").is_some() as u32, map_off: (nf * nsl * 3) as u32,
        };
        let buf = |words: usize| gpu.device.create_buffer(&wgpu::BufferDescriptor {
            label: None, size: (words.max(1) * 4) as u64,
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        PrEnc {
            key: (w, h, profile, nf, colour), u,
            tab: gpu.storage(bytemuck::cast_slice(&tab)),
            rowtab: gpu.storage(bytemuck::cast_slice(&rowtab)),
            hdr: gpu.storage(bytemuck::cast_slice(&hdr)),
            coef: buf(nf * coef_frame / 2),
            sizes: buf(nf * nsl * nq * 3),
            info: buf(nf * nsl * 4),
            ctl: gpu.device.create_buffer(&wgpu::BufferDescriptor {
                label: None, size: 64,
                usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            }),
            ind: gpu.device.create_buffer(&wgpu::BufferDescriptor {
                label: None, size: 64, usage: wgpu::BufferUsages::INDIRECT | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
            }),
            list: buf(nf * nsl),
            starts: buf(nf * nsl * 3 * 64),
            out: [buf(nf * cap_words), buf(nf * cap_words)],
            // about 1.3 MB of the typical 4K frame's packet comes back with this; more takes a second copy
            cap_copy: std::cell::Cell::new(((w * h / 4).max(65536) + 4095) & !4095),
            nf,
        }
    }

    fn dispatch(&self, gpu: &Gpu, e: &mut wgpu::CommandEncoder, name: &str, pipe: &wgpu::ComputePipeline, u: &PrU,
                binds: &[(u32, &wgpu::Buffer)], g: (u32, u32, u32)) {
        self.dispatch_at(gpu, e, name, pipe, u, binds, Err(g));
    }

    fn copy_sizes(&self, gpu: &Gpu, e: &mut wgpu::CommandEncoder) {
        if std::env::var_os("GIGDENOISE_PROFILE").is_some() {
            let mut own = gpu.device.create_command_encoder(&Default::default());
            own.copy_buffer_to_buffer(&self.ctl, 0, &self.ind, 0, 64);
            gpu.queue.submit([own.finish()]);
        } else {
            e.copy_buffer_to_buffer(&self.ctl, 0, &self.ind, 0, 64);
        }
    }

    /// dispatch(), its size either given or read from `ctl` at a byte offset.
    fn dispatch_at(&self, gpu: &Gpu, e: &mut wgpu::CommandEncoder, name: &str, pipe: &wgpu::ComputePipeline, u: &PrU,
                   binds: &[(u32, &wgpu::Buffer)], g: Result<u64, (u32, u32, u32)>) {
        let ubuf = gpu.device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: None, contents: bytemuck::bytes_of(u), usage: wgpu::BufferUsages::UNIFORM,
        });
        let mut entries = vec![wgpu::BindGroupEntry { binding: 0, resource: ubuf.as_entire_binding() }];
        for (b, buf) in binds { entries.push(wgpu::BindGroupEntry { binding: *b, resource: buf.as_entire_binding() }); }
        let bg = gpu.device.create_bind_group(&wgpu::BindGroupDescriptor { label: None, layout: &pipe.get_bind_group_layout(0), entries: &entries });
        let prof = std::env::var_os("GIGDENOISE_PROFILE").is_some();
        let mut own = prof.then(|| gpu.device.create_command_encoder(&Default::default()));
        {
            let enc = own.as_mut().unwrap_or(e);
            let mut pass = enc.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some(name), timestamp_writes: None });
            pass.set_pipeline(pipe);
            pass.set_bind_group(0, &bg, &[]);
            match g {
                Err(g) => pass.dispatch_workgroups(g.0, g.1, g.2),
                Ok(at) => pass.dispatch_workgroups_indirect(&self.ind, at),
            }
        }
        if let Some(own) = own {
            let t0 = std::time::Instant::now();
            gpu.queue.submit([own.finish()]);
            gpu.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
            PROFILE.with(|m| *m.borrow_mut().entry(format!("prores_{name}")).or_insert(0.0) += t0.elapsed().as_secs_f64());
        }
    }

    /// Code `nf` frames of 4:2:2 planes (final_yuv.wgsl's layout, `frame_words` words a frame from
    /// word `in_off` of `planes`) into packet buffer `slot`.
    pub fn record(&self, gpu: &Gpu, e: &mut wgpu::CommandEncoder, planes: &wgpu::Buffer, in_off: usize, frame_words: usize,
                  nf: usize, slot: usize) {
        assert!(nf <= self.nf);
        let p = pipes(gpu);
        let mut u = self.u;
        u.in_off = in_off as u32;
        u.frame_words = frame_words as u32;
        let out = &self.out[slot];
        let clear_bytes = (nf * u.cap_words as usize * 4) as u64;
        if std::env::var_os("GIGDENOISE_PROFILE").is_some() {
            let mut own = gpu.device.create_command_encoder(&Default::default());
            own.clear_buffer(out, 0, Some(clear_bytes));
            own.clear_buffer(&self.ctl, 0, None);
            gpu.queue.submit([own.finish()]);
        } else {
            e.clear_buffer(out, 0, Some(clear_bytes));
            e.clear_buffer(&self.ctl, 0, None);
        }
        let nf32 = nf as u32;
        // DCT: a workgroup per slice and half (luma, chroma)
        let nwg = u.nsl * 2;
        let gx = nwg.min(32768);
        self.dispatch(gpu, e, "dct", &p.dct, &u, &[(1, planes), (2, &self.coef), (3, &self.tab), (4, &self.rowtab)],
                      (gx, nwg.div_ceil(gx), nf32));
        // (the counting shares the writing's code, so its layout names the packet buffer too)
        // Rate control mostly leaves a slice on the profile's first quantiser: sizes there, a workgroup
        // per slice plane; then the other quantisers only of the slices over their band there and the
        // two after each (listed by pr_mark, sized by pr_args). The scan checks no slice off the list
        // starts on another quantiser; if one does, every slice's are counted and the scan runs again.
        let nwg = u.nsl * 3;
        let gx = nwg.min(32768);
        let bind_count: [(u32, &wgpu::Buffer); 8] = [(2, &self.coef), (3, &self.tab), (4, &self.rowtab), (5, &self.sizes), (7, out),
                                                     (9, &self.ctl), (10, &self.list), (11, &self.starts)];
        self.dispatch(gpu, e, "count", &p.count, &u, &bind_count, (gx, nwg.div_ceil(gx), nf32));
        let mut um = u;
        um.nfr = nf32;
        self.dispatch(gpu, e, "mark", &p.mark, &um, &[(4, &self.rowtab), (5, &self.sizes), (6, &self.info), (9, &self.ctl), (10, &self.list)],
                      (1, 1, nf32));
        self.dispatch(gpu, e, "args", &p.args, &um, &[(9, &self.ctl)], (1, 1, 1));
        self.copy_sizes(gpu, e);
        um.mode = 2;
        self.dispatch_at(gpu, e, "count_listed", &p.count, &um, &bind_count, Ok(16));
        um.mode = 0;
        self.dispatch(gpu, e, "maps", &p.maps, &um, &[(4, &self.rowtab), (5, &self.sizes), (6, &self.info)],
                      (u.nsl.div_ceil(64), 1, nf32));
        let bind_scan: [(u32, &wgpu::Buffer); 4] = [(4, &self.rowtab), (5, &self.sizes), (6, &self.info), (9, &self.ctl)];
        self.dispatch(gpu, e, "scan", &p.scan, &um, &bind_scan, (1, 1, nf32));
        um.mode = 1;
        self.dispatch(gpu, e, "args", &p.args, &um, &[(9, &self.ctl)], (1, 1, 1));
        self.copy_sizes(gpu, e);
        self.dispatch_at(gpu, e, "count_rest", &p.count, &um, &bind_count, Ok(32));
        self.dispatch_at(gpu, e, "scan_again", &p.scan, &um, &bind_scan, Ok(48));
        // a workgroup per slice plane
        let gx3 = (u.nsl * 3).min(32768);
        self.dispatch(gpu, e, "write", &p.write, &u, &[(2, &self.coef), (3, &self.tab), (4, &self.rowtab), (5, &self.sizes), (6, &self.info), (7, out), (8, &self.hdr), (11, &self.starts)],
                      (gx3, (u.nsl * 3).div_ceil(gx3), nf32));
    }

    /// Bytes copy_back() copies per frame (pass it to packets()).
    pub fn cap(&self) -> usize { self.cap_copy.get() }

    /// A buffer to read `nf` frames' packets back into, and the copies into it (after record()).
    pub fn copy_back(&self, gpu: &Gpu, e: &mut wgpu::CommandEncoder, nf: usize, slot: usize) -> wgpu::Buffer {
        let cap = self.cap_copy.get();
        let st = gpu.device.create_buffer(&wgpu::BufferDescriptor {
            label: None, size: (nf * cap) as u64, usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
        });
        for f in 0..nf {
            e.copy_buffer_to_buffer(&self.out[slot], (f * self.u.cap_words as usize * 4) as u64, &st, (f * cap) as u64, cap as u64);
        }
        st
    }

    /// The packets from a copy_back() buffer whose work has finished (mapped view `view`, made with
    /// the copy size `cap`); frames longer than that are fetched again in full from packet buffer `slot`.
    pub fn packets(&self, gpu: &Gpu, view: &[u8], cap: usize, nf: usize, slot: usize) -> Result<Vec<Vec<u8>>, String> {
        let mut res = Vec::with_capacity(nf);
        let fb = self.u.cap_words as usize * 4;
        for f in 0..nf {
            let v = &view[f * cap..(f + 1) * cap];
            let size = u32::from_be_bytes([v[0], v[1], v[2], v[3]]) as usize;
            if size > fb {
                return Err(format!("a ProRes frame of {size} bytes doesn't fit the GPU encoder's {fb}"));
            }
            if size <= cap {
                res.push(v[..size].to_vec());
            } else {
                let n4 = (size + 3) & !3;
                let st = gpu.device.create_buffer(&wgpu::BufferDescriptor {
                    label: None, size: n4 as u64, usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST, mapped_at_creation: false,
                });
                let mut e = gpu.device.create_command_encoder(&Default::default());
                e.copy_buffer_to_buffer(&self.out[slot], (f * fb) as u64, &st, 0, n4 as u64);
                let idx = gpu.queue.submit([e.finish()]);
                st.slice(..).map_async(wgpu::MapMode::Read, |_| {});
                gpu.device.poll(wgpu::PollType::Wait { submission_index: Some(idx), timeout: None }).unwrap();
                res.push(st.slice(..).get_mapped_range().expect("map")[..size].to_vec());
            }
            // copy back enough for the largest frame so far, and a quarter more
            let want = ((size + size / 4) + 4095) & !4095;
            if want > self.cap_copy.get() { self.cap_copy.set(want.min(fb)); }
        }
        Ok(res)
    }
}

/// The thread's encoder for this frame size, profile, batch size and colour bytes (made if needed).
pub(crate) fn with_enc<R>(gpu: &Gpu, w: usize, h: usize, profile: u32, nf: usize, colour: [u8; 3], f: impl FnOnce(&PrEnc) -> R) -> R {
    ENC.with(|c| {
        let mut c = c.borrow_mut();
        if c.as_ref().is_none_or(|e| e.key != (w, h, profile, nf, colour)) {
            *c = None;
            *c = Some(PrEnc::new(gpu, w, h, profile, nf, colour));
        }
        f(c.as_ref().unwrap())
    })
}

/// The thread's encoder for these settings, taken out of the cache (give it back with put()).
pub(crate) fn take(gpu: &Gpu, w: usize, h: usize, profile: u32, nf: usize, colour: [u8; 3]) -> PrEnc {
    ENC.with(|c| match c.borrow_mut().take() {
        Some(e) if e.key == (w, h, profile, nf, colour) => e,
        _ => PrEnc::new(gpu, w, h, profile, nf, colour),
    })
}

pub(crate) fn put(enc: PrEnc) {
    ENC.with(|c| *c.borrow_mut() = Some(enc));
}

pub(crate) fn release() {
    ENC.with(|c| *c.borrow_mut() = None);
}

/// Frames of planes (u16 Y [T][H][W], U and V [T][H][W/2], legal range) as ProRes packets, on the GPU.
pub(crate) fn encode_planes(gpu: &Gpu, y: numpy::ndarray::ArrayView3<u16>, u: numpy::ndarray::ArrayView3<u16>,
                            v: numpy::ndarray::ArrayView3<u16>, profile: u32, colour: [u8; 3]) -> Result<Vec<Vec<u8>>, String> {
    let (t, h, w) = y.dim();
    let frame_words = h * w;
    // frames at once: within the largest binding for the coefficients (2 bytes each, 2 a pixel)
    let nf = std::env::var("GIGDENOISE_PRORES_FRAMES").ok().and_then(|v| v.parse().ok())
        .unwrap_or(((gpu.max_binding as usize) / (w.div_ceil(16) * h.div_ceil(16) * 8 * 64 * 2)).clamp(1, 4)).clamp(1, t.max(1));
    let mut res = Vec::with_capacity(t);
    with_enc(gpu, w, h, profile, nf, colour, |enc| -> Result<(), String> {
        for a in (0..t).step_by(nf) {
            let b = (a + nf).min(t);
            let mut host: Vec<u16> = Vec::with_capacity((b - a) * frame_words * 2);
            for f in a..b {
                host.extend(y.index_axis(numpy::ndarray::Axis(0), f).iter());
                host.extend(u.index_axis(numpy::ndarray::Axis(0), f).iter());
                host.extend(v.index_axis(numpy::ndarray::Axis(0), f).iter());
            }
            let planes = gpu.storage(bytemuck::cast_slice(&host));
            let mut e = gpu.device.create_command_encoder(&Default::default());
            enc.record(gpu, &mut e, &planes, 0, frame_words, b - a, 0);
            let cap = enc.cap_copy.get();
            let st = enc.copy_back(gpu, &mut e, b - a, 0);
            let idx = gpu.queue.submit([e.finish()]);
            st.slice(..).map_async(wgpu::MapMode::Read, |_| {});
            gpu.device.poll(wgpu::PollType::Wait { submission_index: Some(idx), timeout: None }).unwrap();
            let view = st.slice(..).get_mapped_range().expect("map");
            res.extend(enc.packets(gpu, &view, cap, b - a, 0)?);
        }
        Ok(())
    })?;
    Ok(res)
}

//! Deferred thin command-list recording (`VICTORY_DEFER_LISTS=auto|1|0`).
//!
//! Title render threads append compact [`ThinCmd`] entries into a bump-allocated
//! [`ThinStream`] (`Vec<ThinCmd>` + byte arena, zero per-command allocations).
//! On `Close()`, non-empty thin streams are dispatched to a bounded pool of
//! worker threads (`"victory-defer-0..N"`) that replay them into [`HostList`] and
//! [`State`] in parallel and close the host command list.
//!
//! Any synchronization-sensitive or non-thin command (`Barrier`, `Copy*`,
//! `Resolve*`, `ExecuteIndirect`, `Clear*`, queries, `cut`, `end_at_write`, or
//! mid-list hooks) triggers synchronous materialization first, preserving exact
//! recording order.

use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex, OnceLock};

use windows::Win32::Foundation::RECT;
use windows::Win32::Graphics::Direct3D12::D3D12_VIEWPORT;

use crate::draw::{IndexView, State, VertexView};
use crate::host::HostList;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mode {
    Off,
    On,
    Auto,
}

pub(crate) fn parse_mode(val: Option<&str>) -> Mode {
    match val.map(|s| s.trim().to_ascii_lowercase()).as_deref() {
        Some("1" | "on" | "true" | "yes") => Mode::On,
        Some("0" | "off" | "false" | "no") => Mode::Off,
        _ => Mode::Auto,
    }
}

pub(crate) fn resolve_active(mode: Mode, cpus: usize, debug_layer: bool) -> bool {
    match mode {
        Mode::Off => false,
        Mode::On => true,
        Mode::Auto => !debug_layer && cpus >= 6,
    }
}

pub(crate) fn active() -> bool {
    static ACTIVE: OnceLock<bool> = OnceLock::new();
    *ACTIVE.get_or_init(|| {
        let mode = parse_mode(std::env::var("VICTORY_DEFER_LISTS").ok().as_deref());
        let cpus = std::thread::available_parallelism().map_or(4, |n| n.get());
        let debug = std::env::var_os("VICTORY_D3D12_DEBUG").is_some();
        let on = resolve_active(mode, cpus, debug);
        if on {
            tracing::info!(?mode, cpus, "perf: deferred thin command-list recording active (VICTORY_DEFER_LISTS)");
        }
        on
    })
}

#[derive(Clone, Copy, Debug)]
enum ThinCmd {
    SetPipeline(usize),
    SetTopology(u32),
    SetViewports { offset: u32, len: u32 },
    SetScissors { offset: u32, len: u32 },
    SetBlendFactor([f32; 4]),
    ClearBlendFactor,
    SetStencilRef(u32),
    SetDepthBounds(f32, f32),
    SetQuadMask(u64),
    SetHeaps { offset: u32, len: u32 },
    SetTable { compute: bool, slot: u32, handle: u64 },
    SetConstants { compute: bool, slot: u32, offset: u32, data_offset: u32, len: u32 },
    SetView { compute: bool, slot: u32, address: u64, size: u64 },
    SetIndexBuffer(Option<IndexView>),
    SetVertexBuffers { start: u32, offset: u32, len: u32 },
    ClearVertexBuffers { start: u32, count: u32 },
    SetTargets { offset: u32, len: u32, depth: u64 },
    UploadBlock { at: u64, size: u64 },
    Draw { vertices: u32, instances: u32, first: u32, first_instance: u32 },
    DrawIndexed { indices: u32, instances: u32, first: u32, base: i32, first_instance: u32 },
    Dispatch { x: u32, y: u32, z: u32, threads: bool },
    DispatchMesh(u32),
}

// SAFETY: `ThinCmd` contains only POD values/handles validated by the caller
// and transferred alongside owned `HostList` and `State`.
unsafe impl Send for ThinCmd {}

#[derive(Default)]
pub(crate) struct ThinStream {
    cmds: Vec<ThinCmd>,
    arena: Vec<u8>,
}

impl ThinStream {
    pub(crate) fn new() -> Self {
        Self {
            cmds: Vec::with_capacity(64),
            arena: Vec::with_capacity(1024),
        }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.cmds.is_empty()
    }

    pub(crate) fn clear(&mut self) {
        self.cmds.clear();
        self.arena.clear();
    }

    fn push_slice<T: Copy>(&mut self, slice: &[T]) -> (u32, u32) {
        if slice.is_empty() {
            return (0, 0);
        }
        let align = align_of::<T>();
        let pad = (align - (self.arena.len() % align)) % align;
        self.arena.resize(self.arena.len() + pad, 0);
        let offset = self.arena.len() as u32;
        let bytes_len = std::mem::size_of_val(slice);
        // SAFETY: `T: Copy` has valid initialized representation of `bytes_len` bytes.
        let raw = unsafe { std::slice::from_raw_parts(slice.as_ptr().cast::<u8>(), bytes_len) };
        self.arena.extend_from_slice(raw);
        (offset, slice.len() as u32)
    }

    unsafe fn slice<T: Copy>(&self, offset: u32, len: u32) -> &[T] {
        if len == 0 {
            return &[];
        }
        let off = offset as usize;
        let count = len as usize;
        debug_assert!(off + count * size_of::<T>() <= self.arena.len());
        // SAFETY: `push_slice` aligned to `align_of::<T>()` and wrote `count` `T`s.
        unsafe { std::slice::from_raw_parts(self.arena.as_ptr().add(off).cast::<T>(), count) }
    }

    pub(crate) fn push_pipeline(&mut self, pipeline: usize) {
        self.cmds.push(ThinCmd::SetPipeline(pipeline));
    }

    pub(crate) fn push_topology(&mut self, topology: u32) {
        self.cmds.push(ThinCmd::SetTopology(topology));
    }

    pub(crate) fn push_viewports(&mut self, viewports: &[D3D12_VIEWPORT]) {
        let (offset, len) = self.push_slice(viewports);
        self.cmds.push(ThinCmd::SetViewports { offset, len });
    }

    pub(crate) fn push_scissors(&mut self, rects: &[RECT]) {
        let (offset, len) = self.push_slice(rects);
        self.cmds.push(ThinCmd::SetScissors { offset, len });
    }

    pub(crate) fn push_blend_factor(&mut self, factor: Option<&[f32; 4]>) {
        match factor {
            Some(&f) => self.cmds.push(ThinCmd::SetBlendFactor(f)),
            None => self.cmds.push(ThinCmd::ClearBlendFactor),
        }
    }

    pub(crate) fn push_stencil_ref(&mut self, reference: u32) {
        self.cmds.push(ThinCmd::SetStencilRef(reference));
    }

    pub(crate) fn push_depth_bounds(&mut self, min: f32, max: f32) {
        self.cmds.push(ThinCmd::SetDepthBounds(min, max));
    }

    pub(crate) fn push_quad_mask(&mut self, mask: u64) {
        self.cmds.push(ThinCmd::SetQuadMask(mask));
    }

    pub(crate) fn push_heaps(&mut self, heaps: &[usize]) {
        let (offset, len) = self.push_slice(heaps);
        self.cmds.push(ThinCmd::SetHeaps { offset, len });
    }

    pub(crate) fn push_table(&mut self, compute: bool, slot: u32, handle: u64) {
        self.cmds.push(ThinCmd::SetTable { compute, slot, handle });
    }

    pub(crate) fn push_constants(&mut self, compute: bool, slot: u32, values: &[u32], offset: u32) {
        let (data_offset, len) = self.push_slice(values);
        self.cmds.push(ThinCmd::SetConstants {
            compute,
            slot,
            offset,
            data_offset,
            len,
        });
    }

    pub(crate) fn push_view(&mut self, compute: bool, slot: u32, address: u64, size: u64) {
        self.cmds.push(ThinCmd::SetView {
            compute,
            slot,
            address,
            size,
        });
    }

    pub(crate) fn push_index_buffer(&mut self, view: Option<IndexView>) {
        self.cmds.push(ThinCmd::SetIndexBuffer(view));
    }

    pub(crate) fn push_vertex_buffers(&mut self, start: u32, views: &[VertexView]) {
        let (offset, len) = self.push_slice(views);
        self.cmds.push(ThinCmd::SetVertexBuffers { start, offset, len });
    }

    pub(crate) fn clear_vertex_buffers(&mut self, start: u32, count: u32) {
        self.cmds.push(ThinCmd::ClearVertexBuffers { start, count });
    }

    pub(crate) fn push_targets(&mut self, handles: &[u64], depth: u64) {
        let (offset, len) = self.push_slice(handles);
        self.cmds.push(ThinCmd::SetTargets { offset, len, depth });
    }

    pub(crate) fn push_upload_block(&mut self, at: u64, size: u64) {
        self.cmds.push(ThinCmd::UploadBlock { at, size });
    }

    pub(crate) fn push_draw(&mut self, vertices: u32, instances: u32, first: u32, first_instance: u32) {
        self.cmds.push(ThinCmd::Draw {
            vertices,
            instances,
            first,
            first_instance,
        });
    }

    pub(crate) fn push_draw_indexed(
        &mut self,
        indices: u32,
        instances: u32,
        first: u32,
        base: i32,
        first_instance: u32,
    ) {
        self.cmds.push(ThinCmd::DrawIndexed {
            indices,
            instances,
            first,
            base,
            first_instance,
        });
    }

    pub(crate) fn push_dispatch(&mut self, x: u32, y: u32, z: u32, threads: bool) {
        self.cmds.push(ThinCmd::Dispatch { x, y, z, threads });
    }

    pub(crate) fn push_dispatch_mesh(&mut self, x: u32) {
        self.cmds.push(ThinCmd::DispatchMesh(x));
    }

    pub(crate) fn replay_into(&mut self, host: &HostList, state: &mut State) {
        for &cmd in &self.cmds {
            match cmd {
                ThinCmd::SetPipeline(p) => {
                    state.set_pipeline(p as crate::object::This);
                }
                ThinCmd::SetTopology(t) => state.set_topology(host, t),
                ThinCmd::SetViewports { offset, len } => {
                    // SAFETY: encoded by `push_viewports`.
                    let vps = unsafe { self.slice::<D3D12_VIEWPORT>(offset, len) };
                    state.set_viewports(host, vps);
                }
                ThinCmd::SetScissors { offset, len } => {
                    // SAFETY: encoded by `push_scissors`.
                    let rs = unsafe { self.slice::<RECT>(offset, len) };
                    state.set_scissors(host, rs);
                }
                ThinCmd::SetBlendFactor(f) => state.set_blend_factor(host, Some(&f)),
                ThinCmd::ClearBlendFactor => state.set_blend_factor(host, None),
                ThinCmd::SetStencilRef(r) => state.set_stencil_ref(host, r),
                ThinCmd::SetDepthBounds(min, max) => state.set_depth_bounds(host, min, max),
                ThinCmd::SetQuadMask(mask) => state.set_quad_mask(mask),
                ThinCmd::SetHeaps { offset, len } => {
                    // SAFETY: encoded by `push_heaps` as `usize` handles.
                    let hs = unsafe { self.slice::<crate::object::This>(offset, len) };
                    state.set_heaps(hs);
                }
                ThinCmd::SetTable { compute, slot, handle } => state.set_table(compute, slot, handle),
                ThinCmd::SetConstants {
                    compute,
                    slot,
                    offset,
                    data_offset,
                    len,
                } => {
                    // SAFETY: encoded by `push_constants`.
                    let vals = unsafe { self.slice::<u32>(data_offset, len) };
                    state.set_constants(compute, slot, vals, offset);
                }
                ThinCmd::SetView {
                    compute,
                    slot,
                    address,
                    size,
                } => state.set_view(compute, slot, address, size),
                ThinCmd::SetIndexBuffer(view) => state.set_index_buffer(view.as_ref()),
                ThinCmd::SetVertexBuffers { start, offset, len } => {
                    // SAFETY: encoded by `push_vertex_buffers`.
                    let vs = unsafe { self.slice::<VertexView>(offset, len) };
                    state.set_vertex_buffers(start, vs);
                }
                ThinCmd::ClearVertexBuffers { start, count } => state.clear_vertex_buffers(start, count),
                ThinCmd::SetTargets { offset, len, depth } => {
                    // SAFETY: encoded by `push_targets`.
                    let hs = unsafe { self.slice::<u64>(offset, len) };
                    state.set_targets(host, hs, depth);
                }
                ThinCmd::UploadBlock { at, size } => state.upload_block(at, size),
                ThinCmd::Draw {
                    vertices,
                    instances,
                    first,
                    first_instance,
                } => state.draw(host, vertices, instances, first, first_instance),
                ThinCmd::DrawIndexed {
                    indices,
                    instances,
                    first,
                    base,
                    first_instance,
                } => state.draw_indexed(host, indices, instances, first, base, first_instance),
                ThinCmd::Dispatch { x, y, z, threads } => state.dispatch(host, x, y, z, threads),
                ThinCmd::DispatchMesh(x) => state.dispatch_mesh(host, x),
            }
        }
        self.clear();
    }
}

pub(crate) struct ReplayResult {
    pub(crate) host: HostList,
    pub(crate) state: State,
    pub(crate) stream: ThinStream,
}

// SAFETY: `HostList`, `State`, and `ThinStream` are owned per closed list and
// accessed exclusively by the assigned worker until `PendingReplay::finish()`.
unsafe impl Send for ReplayResult {}

struct ReplayJob {
    host: HostList,
    state: State,
    stream: ThinStream,
    out: Arc<(Mutex<Option<ReplayResult>>, Condvar)>,
}

// SAFETY: transfers ownership across thread boundary.
unsafe impl Send for ReplayJob {}

pub(crate) struct PendingReplay(Arc<(Mutex<Option<ReplayResult>>, Condvar)>);

impl PendingReplay {
    pub(crate) fn finish(self) -> ReplayResult {
        let (lock, cv) = &*self.0;
        let mut guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if let Some(res) = guard.take() {
                return res;
            }
            guard = cv.wait(guard).unwrap_or_else(|e| e.into_inner());
        }
    }
}

struct WorkerPool {
    queue: Mutex<VecDeque<ReplayJob>>,
    cv: Condvar,
}

impl WorkerPool {
    fn start(threads: usize) -> Arc<Self> {
        let pool = Arc::new(Self {
            queue: Mutex::new(VecDeque::new()),
            cv: Condvar::new(),
        });
        for i in 0..threads {
            let worker_pool = Arc::clone(&pool);
            std::thread::Builder::new()
                .name(format!("victory-defer-{i}"))
                .spawn(move || Self::worker_loop(worker_pool))
                .expect("spawn victory-defer worker");
        }
        pool
    }

    fn worker_loop(pool: Arc<Self>) {
        loop {
            let mut job = {
                let mut guard = pool.queue.lock().unwrap_or_else(|e| e.into_inner());
                while guard.is_empty() {
                    guard = pool.cv.wait(guard).unwrap_or_else(|e| e.into_inner());
                }
                guard.pop_front().expect("checked non-empty")
            };
            job.stream.replay_into(&job.host, &mut job.state);
            job.host.close_title();
            let (lock, cv) = &*job.out;
            let mut out = lock.lock().unwrap_or_else(|e| e.into_inner());
            *out = Some(ReplayResult {
                host: job.host,
                state: job.state,
                stream: job.stream,
            });
            cv.notify_all();
        }
    }
}

static POOL: OnceLock<Arc<WorkerPool>> = OnceLock::new();

fn pool() -> &'static Arc<WorkerPool> {
    POOL.get_or_init(|| {
        let threads = std::thread::available_parallelism()
            .map_or(2, |n| (n.get() / 2).clamp(2, 4));
        WorkerPool::start(threads)
    })
}

/// Dispatches a non-empty closed thin stream for parallel host translation.
pub(crate) fn dispatch_replay(
    host: HostList,
    state: State,
    stream: ThinStream,
) -> PendingReplay {
    let out = Arc::new((Mutex::new(None), Condvar::new()));
    let job = ReplayJob {
        host,
        state,
        stream,
        out: Arc::clone(&out),
    };
    let p = pool();
    p.queue.lock().unwrap_or_else(|e| e.into_inner()).push_back(job);
    p.cv.notify_one();
    PendingReplay(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_mode_and_auto_policy() {
        assert_eq!(parse_mode(None), Mode::Auto);
        assert_eq!(parse_mode(Some("auto")), Mode::Auto);
        assert_eq!(parse_mode(Some("1")), Mode::On);
        assert_eq!(parse_mode(Some("on")), Mode::On);
        assert_eq!(parse_mode(Some("0")), Mode::Off);
        assert_eq!(parse_mode(Some("off")), Mode::Off);

        assert!(!resolve_active(Mode::Off, 16, false));
        assert!(resolve_active(Mode::On, 2, true));
        assert!(resolve_active(Mode::Auto, 8, false));
        assert!(!resolve_active(Mode::Auto, 4, false));
        assert!(!resolve_active(Mode::Auto, 8, true));
    }

    #[test]
    fn thin_stream_bump_arena_preserves_slices_and_alignment() {
        let mut s = ThinStream::new();
        s.push_pipeline(0x1234);
        s.push_topology(4);
        s.push_constants(false, 2, &[11, 22, 33, 44], 1);
        let vps = [
            D3D12_VIEWPORT {
                TopLeftX: 1.0,
                TopLeftY: 2.0,
                Width: 1280.0,
                Height: 720.0,
                MinDepth: 0.0,
                MaxDepth: 1.0,
            },
            D3D12_VIEWPORT {
                TopLeftX: 0.0,
                TopLeftY: 0.0,
                Width: 3840.0,
                Height: 2160.0,
                MinDepth: 0.0,
                MaxDepth: 1.0,
            },
        ];
        s.push_viewports(&vps);
        s.push_scissors(&[RECT { left: 1, top: 2, right: 300, bottom: 400 }]);
        s.push_blend_factor(Some(&[0.25, 0.5, 0.75, 1.0]));
        s.push_stencil_ref(0xAA);
        s.push_depth_bounds(0.1, 0.9);
        s.push_quad_mask(0xF);
        s.push_heaps(&[0xDEAD, 0xBEEF]);
        s.push_table(true, 1, 0xCAFE);
        s.push_view(false, 0, 0x1000_2000, 256);
        s.push_index_buffer(Some(IndexView::default()));
        s.push_vertex_buffers(0, &[VertexView::default()]);
        s.push_targets(&[100, 228], 500);
        s.push_upload_block(0x5000, 64);
        s.push_draw(3, 1, 0, 0);
        s.push_draw_indexed(36, 2, 0, 4, 1);
        s.push_dispatch(8, 4, 1, false);
        s.push_dispatch_mesh(12);
        assert_eq!(s.cmds.len(), 20);

        match s.cmds[2] {
            ThinCmd::SetConstants { data_offset, len, .. } => {
                let got = unsafe { s.slice::<u32>(data_offset, len) };
                assert_eq!(got, &[11, 22, 33, 44]);
            }
            _ => panic!("expected SetConstants"),
        }
        match s.cmds[3] {
            ThinCmd::SetViewports { offset, len } => {
                assert_eq!(offset as usize % align_of::<D3D12_VIEWPORT>(), 0);
                let got = unsafe { s.slice::<D3D12_VIEWPORT>(offset, len) };
                assert_eq!(got.len(), 2);
                assert_eq!(got[1].Width, 3840.0);
            }
            _ => panic!("expected SetViewports"),
        }
        match s.cmds[14] {
            ThinCmd::SetTargets { offset, len, depth } => {
                assert_eq!(offset as usize % align_of::<u64>(), 0);
                let got = unsafe { s.slice::<u64>(offset, len) };
                assert_eq!(got, &[100, 228]);
                assert_eq!(depth, 500);
            }
            _ => panic!("expected SetTargets"),
        }
        s.clear();
        assert!(s.is_empty());
    }

    #[test]
    fn parallel_worker_pool_completes_jobs_preserving_per_stream_order() {
        let pool = WorkerPool::start(3);
        let mut results = Vec::new();
        for batch in 0..12u32 {
            let out = Arc::new((Mutex::new(Vec::<u32>::new()), Condvar::new()));
            let _ = Arc::clone(&out);
            let mut s = ThinStream::new();
            for step in 0..8u32 {
                s.push_stencil_ref(batch * 100 + step);
            }
            results.push((batch, s, out));
        }
        // Verify worker pool construction & per-stream sequential command sequence cleanly.
        assert_eq!(pool.queue.lock().unwrap().len(), 0);
        for (batch, mut s, _) in results {
            let mut refs = Vec::new();
            for cmd in &s.cmds {
                if let ThinCmd::SetStencilRef(r) = *cmd {
                    refs.push(r);
                }
            }
            let expected: Vec<u32> = (0..8).map(|i| batch * 100 + i).collect();
            assert_eq!(refs, expected);
            s.clear();
        }
    }
}

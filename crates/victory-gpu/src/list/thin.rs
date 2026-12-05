//! List calls that only write down their arguments (`VICTORY_THIN=1`); what
//! they mean is worked out by threads of ours, beside the title's.
//!
//! Why: the title makes 45,000 to 60,000 list calls a frame. Each was
//! translated inside the call, 3.5 us of it, 160 to 190 ms of processor time a
//! frame on the title's five recording threads; its own code between the calls
//! is a tenth of that. Nothing else of the title's frame could go on
//! meanwhile: recording took 55 of 65 ms, and behind it the card stood idle
//! for half the frame (timeline waits-3). On the console such a call writes a
//! few words into the list's memory and the card reads them when the list
//! runs. So it is here now: a call appends its arguments (and copies of what
//! they point at) to a stream of words; threads of ours run the stream, call
//! by call and in order, through the list methods there were before, on a list
//! of ours ([`Recording::back`]) that the title never sees. They begin while
//! the title still records (every [`CHUNK`] words are handed over), several
//! lists at a time. A submission goes into the line of submissions
//! (`crate::queue::behind`) as it was made, by the recordings' names; the
//! thread that serves the line goes on with it when they are translated.
//!
//! What may be looked at later than before, and why that is all right: all
//! that the card of the console looks at when the list runs (descriptor heaps,
//! constants, upload memory, indirect arguments): it must stay as it is until
//! the list has run, and no fence behind the list is set before. What D3D12
//! reads at the call is copied at the call: the arrays and structures passed,
//! and the render target and depth views, whose slots may be written again
//! right after. Objects named (pipelines, resources) must live until the list
//! has run; a recording the title resets or releases without submitting it is
//! not run any further.

use super::*;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::*};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

use crate::descriptor::RtvRecord;
use crate::draw::{IndexView, NativeIndirectSignature, NativeSignature, VERTEX_SLOTS, VertexView};
use windows::Win32::Foundation::RECT;

/// Mapped title image and executable section for VICTORY_RENDER_CALLSITES.
static CALLSITE_IMAGE: OnceLock<(usize, std::ops::Range<usize>)> = OnceLock::new();
static CALLSITE_SAMPLES: AtomicU64 = AtomicU64::new(0);

/// Retain the relocated bounds, so samples report RVAs independent of ASLR.
pub fn set_render_callsite_image(base: usize, text_rva: u32, text_size: u32) {
    if crate::switch::on("VICTORY_RENDER_CALLSITES") {
        let start = base + text_rva as usize;
        let _ = CALLSITE_IMAGE.set((base, start..start + text_size as usize));
    }
}

#[inline(never)]
fn sample_callsite(op: &'static str) {
    let Some((base, text)) = CALLSITE_IMAGE.get() else { return };
    // Slightly vary each sampling interval to avoid locking to repeated render passes.
    thread_local! {
        static NEXT_SAMPLE: std::cell::Cell<(u32, u32)> = const { std::cell::Cell::new((0, 1)) };
    }
    if CALLSITE_SAMPLES.load(Relaxed) >= 2048 || !NEXT_SAMPLE.with(|next| {
        let (remaining, seed) = next.get();
        if remaining > 0 {
            next.set((remaining - 1, seed));
            return false;
        }
        let seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        next.set((1536 + (seed >> 22), seed));
        true
    }) {
        return;
    }
    let mut frames = [std::ptr::null_mut(); 12];
    // SAFETY: the array is writable for all requested frame addresses.
    let count = unsafe {
        windows_sys::Win32::System::Diagnostics::Debug::RtlCaptureStackBackTrace(
            0, frames.len() as u32, frames.as_mut_ptr(), std::ptr::null_mut(),
        )
    };
    let mut title = frames[..usize::from(count)].iter().map(|&frame| frame as usize)
        .filter(|frame| text.contains(frame)).map(|frame| frame - base);
    if let Some(site) = title.next() {
        if CALLSITE_SAMPLES.fetch_add(1, Relaxed) < 2048 {
            let parent = title.next().unwrap_or(0);
            tracing::info!("title render callsite {op} return={site:#x} parent={parent:#x}");
        }
    }
}
use windows::Win32::Graphics::Direct3D12::D3D12_VIEWPORT;

/// Words after which a stream is handed to the translating threads.
const CHUNK: usize = 1024;

/// Whether list calls are only written down (`VICTORY_THIN=1`; needs the line
/// of submissions, which it turns on).
pub(crate) fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        wanted() && crate::host::host().is_some() && crate::queue::line_on() && {
            start();
            true
        }
    })
}

/// How a list that binds a pipeline of the title's decoration bake is
/// translated (`VICTORY_THIN_BAKE`; 2 when unset): 0, by our threads like
/// any other, as before; 1, at the title's calls from that bind on, until it
/// binds another pipeline, once what was written of the list before is
/// translated; 2, as 1, and once all that any list handed over before is
/// translated as well.
///
/// Why: the pass ahead of a bake draw (`crate::draw` `State::early_textures`)
/// uploads into the bake's list every texture slot due at that moment, and a
/// slot that is not due any more was taken by a list recorded, and so
/// submitted, before. That holds when each call is translated at the call.
/// Translated later and several lists at a time, a list recorded after the
/// bake's (and submitted after it) could take a slot first: the bake then
/// sampled a texture whose upload had not run, blocks of coloured noise baked
/// into clothes for the whole scene (the opening of a new game: run
/// intro-s-fino against intro-s-grosso). A frame has a handful of bake draws.
fn in_order() -> u8 {
    static ON: OnceLock<u8> = OnceLock::new();
    *ON.get_or_init(|| match std::env::var("VICTORY_THIN_BAKE").ok().as_deref().map(str::trim) {
        Some("0") => 0,
        Some("1") => 1,
        _ => 2,
    })
}

/// Whether a draw with `pipeline` bound is translated at the call
/// ([`in_order`]).
fn bakes(pipeline: This) -> bool {
    #[cfg(not(test))]
    let bakes = |p| crate::draw::bake_pipeline(p);
    #[cfg(test)]
    let bakes = |p| {
        let _ = crate::draw::bake_pipeline;
        p == tests::BAKE
    };
    in_order() > 0 && !pipeline.is_null() && bakes(pipeline)
}

/// Whether it is asked for.
pub(crate) fn wanted() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| !crate::switch::on("VICTORY_DIRECT_RENDERING") && crate::switch::on("VICTORY_THIN"))
}

/// What a title list keeps: the recording being written and the words of it
/// not handed over yet.
#[derive(Default)]
pub(super) struct Front {
    recording: Option<Arc<Recording>>,
    words: Vec<u64>,
    /// Header of the current packed binding batch, when it is the last command.
    native_table_start: Option<usize>,
    /// Value word for each common table slot in that batch. Zero is absent.
    native_table_values: [usize; 32],
    /// Last scalar key in the current constants batch, if it ended in one.
    native_constant_tail: Option<usize>,
    overwritten_bindings: u64,
    closed: bool,
    submitted: bool,
    /// Calls are translated here, at the call ([`in_order`]).
    here: bool,
    /// The bound title pipeline and whether its next draw can queue it early.
    pipeline: usize,
    pipeline_hint: bool,
}

impl Drop for Front {
    fn drop(&mut self) {
        self.leave();
    }
}

impl Front {
    /// Lets go of the recording there is: one never submitted is not run any
    /// further.
    fn leave(&mut self) {
        if let Some(recording) = self.recording.take()
            && !self.submitted
        {
            recording.abandoned.store(true, Release);
        }
        self.words.clear();
        self.native_table_start = None;
        self.overwritten_bindings = 0;
        self.pipeline = 0;
        self.pipeline_hint = false;
    }

    /// Begins a recording, with `pipeline` bound.
    pub(super) fn begin(&mut self, kind: u32, pipeline: This) {
        self.leave();
        let recording = Arc::new(Recording::new(kind));
        {
            let mut live = held(&LIVE);
            if live.len() >= 256 && live.len().is_power_of_two() {
                live.retain(|r| r.strong_count() > 0);
            }
            live.push(Arc::downgrade(&recording));
        }
        self.recording = Some(recording);
        self.closed = false;
        self.submitted = false;
        self.here = false;
        self.bound(bakes(pipeline));
        self.hint_pipeline(pipeline);
        self.put(RESET, &[pipeline as u64]);
    }

    fn hint_pipeline(&mut self, pipeline: This) {
        static RECORD_AHEAD: OnceLock<bool> = OnceLock::new();
        if cfg!(not(test)) && !self.closed && self.pipeline != pipeline as usize {
            self.pipeline = pipeline as usize;
            self.pipeline_hint = !pipeline.is_null()
                && *RECORD_AHEAD.get_or_init(|| crate::switch::on("VICTORY_PIPELINE_RECORD_AHEAD"));
        }
    }

    fn put_work(&mut self, op: u64, args: &[u64]) {
        if self.pipeline_hint && !self.closed && !self.here && self.recording.is_some() {
            self.pipeline_hint = false;
            crate::pipeline::recorded_use(self.pipeline as This);
        }
        self.put(op, args);
    }

    /// A pipeline is bound: whether one of the bake's ([`in_order`]). From
    /// one on calls are translated at the call, once what is due before is
    /// translated; from another one on they are written down again.
    fn bound(&mut self, bakes: bool) {
        if bakes == self.here || self.closed {
            return;
        }
        if !bakes {
            self.here = false;
            return;
        }
        let Some(recording) = self.recording.clone() else { return };
        self.hand_over();
        let began = std::time::Instant::now();
        if in_order() >= 2 {
            let live: Vec<Arc<Recording>> = held(&LIVE).iter().filter_map(std::sync::Weak::upgrade).collect();
            for other in live.iter().filter(|r| !Arc::ptr_eq(r, &recording)) {
                other.caught_up();
            }
        }
        recording.caught_up();
        STATS[5].fetch_add(began.elapsed().as_micros() as u64, Relaxed);
        self.here = true;
    }

    /// Translates what was written just now, here ([`Self::here`]).
    fn run_here(&mut self) {
        let Some(recording) = &self.recording else { return };
        self.native_table_start = None;
        let words = std::mem::take(&mut self.words);
        let draw = words.first().is_some_and(|&w| {
            let op = w & 0xffff;
            op == Plain::DRAW as u64 || op == Plain::DRAW_INDEXED as u64
                || op == Plain::EXECUTE_INDIRECT as u64 || op == NATIVE_INDIRECT_DRAW || op == PREPARED_INDIRECT_DRAW
                || op == PREPARED_SINGLE_INDIRECT || op == PREPARED_PADDED_INDIRECT || op == PREPARED_PADDED_DRAW
        });
        STATS[4].fetch_add(u64::from(draw), Relaxed);
        recording.translate_one(words);
    }

    #[inline]
    fn put(&mut self, op: u64, args: &[u64]) {
        if self.closed || self.recording.is_none() {
            return;
        }
        self.native_table_start = None;
        self.words.push(op | (args.len() as u64) << 16);
        self.words.extend_from_slice(args);
        if self.here {
            self.run_here();
        } else if self.words.len() >= CHUNK {
            self.hand_over();
        }
    }

    fn put_prepared_indirect(&mut self, signature: NativeSignature, address: u64, patched_draw: bool) {
        match signature {
            NativeSignature::Common(signature) => {
                let op = if patched_draw { PREPARED_INDIRECT_DRAW } else { PREPARED_SINGLE_INDIRECT };
                self.put_work(op, &[signature as *const _ as u64, address]);
            }
            NativeSignature::Padded(signature) => {
                let Some(recording) = self.recording.as_ref().filter(|_| !self.closed) else { return };
                let key = Arc::as_ptr(&signature) as usize;
                held(&recording.inner).indirect_signatures.entry(key).or_insert(signature);
                let op = if patched_draw { PREPARED_PADDED_DRAW } else { PREPARED_PADDED_INDIRECT };
                self.put_work(op, &[key as u64, address]);
            }
        }
    }

    fn put_barriers(&mut self, barriers: &[Barrier]) {
        if self.closed || self.recording.is_none() { return; }
        self.native_table_start = None;
        self.words.push(BARRIER | (barriers.len() as u64 * 3) << 16);
        self.words.extend(barriers.iter().flat_map(|barrier| barrier.words()));
        if self.here {
            self.run_here();
        } else if self.words.len() >= CHUNK {
            self.hand_over();
        }
    }

    /// [`Self::put`] of some words and then the bytes of some things.
    fn put_with(&mut self, op: u64, args: &[u64], blobs: &[&[u8]]) {
        if self.closed || self.recording.is_none() {
            return;
        }
        self.native_table_start = None;
        let at = self.words.len();
        self.words.push(0);
        self.words.extend_from_slice(args);
        for blob in blobs {
            let from = self.words.len();
            self.words.resize(from + blob.len().div_ceil(8), 0);
            // SAFETY: the words just made hold the bytes; plain data.
            unsafe {
                std::ptr::copy_nonoverlapping(blob.as_ptr(), self.words.as_mut_ptr().add(from).cast(), blob.len())
            };
        }
        let len = (self.words.len() - at - 1) as u64;
        self.words[at] = op | len << 16;
        if self.here {
            self.run_here();
        } else if self.words.len() >= CHUNK {
            self.hand_over();
        }
    }

    fn hand_over(&mut self) {
        let Some(recording) = &self.recording else { return };
        if self.words.is_empty() {
            return;
        }
        self.native_table_start = None;
        if self.overwritten_bindings != 0 {
            OVERWRITTEN_BINDINGS.fetch_add(std::mem::take(&mut self.overwritten_bindings), Relaxed);
        }
        let fresh = held(&WORDS).pop().unwrap_or_else(|| Vec::with_capacity(CHUNK + 256));
        let words = std::mem::replace(&mut self.words, fresh);
        CHUNKS.fetch_add(1, Relaxed);
        let schedule = {
            let mut inner = held(&recording.inner);
            inner.chunks.push_back(words);
            inner.handed += 1;
            !std::mem::replace(&mut inner.scheduled, true)
        };
        if schedule {
            held(&READY).push_back(recording.clone());
            WORK.notify_one();
        }
    }

    fn close(&mut self) {
        if self.closed {
            return;
        }
        self.put(CLOSE, &[]);
        self.closed = true;
        self.hand_over();
    }

    /// Adjacent bindings for one pipeline type share a worker callback
    /// and one draw-state lock.
    fn put_native_table(&mut self, op: u64, slot: u32, handle: u64) {
        self.put_native_binding(op, u64::from(slot), handle);
    }

    fn put_native_binding(&mut self, op: u64, key: u64, value: u64) {
        if self.closed || self.recording.is_none() {
            return;
        }
        let table = matches!(op, NATIVE_GRAPHICS_TABLES | NATIVE_COMPUTE_TABLES);
        let start = match self.native_table_start.filter(|&i| self.words[i] & 0xffff == op) {
            Some(start) => start,
            None => {
                let start = self.words.len();
                self.words.push(op);
                self.native_table_start = Some(start);
                self.native_constant_tail = None;
                if table { self.native_table_values.fill(0); }
                start
            }
        };
        if table && let Some(word) = self.native_table_values.get_mut(key as usize) {
            if *word != 0 {
                self.words[*word] = value;
                self.overwritten_bindings += 1;
                return;
            }
            *word = self.words.len() + 1;
        } else if let Some(tail) = self.native_constant_tail.filter(|&tail| self.words[tail] == key) {
            self.words[tail + 1] = value;
            self.overwritten_bindings += 1;
            return;
        }
        if !table { self.native_constant_tail = Some(self.words.len()); }
        self.words.push(key);
        self.words.push(value);
        self.words[start] += (2 << 16) | if table { 0 } else { 1 << 48 };
        if self.here {
            self.run_here();
        } else if self.words.len() >= CHUNK {
            self.hand_over();
        }
    }

    fn put_constant_array(&mut self, op: u64, slot: u32, offset: u32, values: &[u32]) {
        if self.closed || self.recording.is_none() { return; }
        let start = match self.native_table_start.filter(|&i| self.words[i] & 0xffff == op) {
            Some(start) => start,
            None => {
                let start = self.words.len();
                self.words.push(op);
                self.native_table_start = Some(start);
                start
            }
        };
        self.native_constant_tail = None;
        self.words.push(u64::from(slot) | u64::from(offset) << 32);
        self.words.push(crate::draw::CONSTANT_ARRAY | values.len() as u64);
        let pairs = values.chunks(2);
        let count = pairs.len();
        self.words.extend(pairs.map(|pair| {
            u64::from(pair[0]) | (u64::from(pair.get(1).copied().unwrap_or(0)) << 32)
        }));
        self.words[start] += (((count + 2) as u64) << 16) | (1 << 48);
        if self.here {
            self.run_here();
        } else if self.words.len() >= CHUNK {
            self.hand_over();
        }
    }
}

/// Streams' memory to use again.
static WORDS: Mutex<Vec<Vec<u64>>> = Mutex::new(Vec::new());
/// Recordings with words to translate.
static READY: Mutex<VecDeque<Arc<Recording>>> = Mutex::new(VecDeque::new());
static WORK: Condvar = Condvar::new();
/// The recordings begun, for [`Front::bound`] (some are gone).
static LIVE: Mutex<Vec<std::sync::Weak<Recording>>> = Mutex::new(Vec::new());
/// Lists of ours nobody uses, closed, split by queue type so a compute
/// host list is never handed back to a direct recording.
static BACKS: [Mutex<Vec<usize>>; 2] = [const { Mutex::new(Vec::new()) }; 2];

fn backs_pool(kind: u32) -> &'static Mutex<Vec<usize>> {
    #[cfg(windows)]
    let idx = usize::from(super::is_compute_kind(kind));
    #[cfg(not(windows))]
    let idx = {
        let _ = kind;
        0
    };
    &BACKS[idx]
}
/// Since the last line of the log: streams handed over; calls translated and
/// the microseconds that took (all threads), recordings translated, and
/// recordings let go of in the middle; draws of the bake translated at the
/// call ([`in_order`]) and the microseconds the title waited before them.
static CHUNKS: AtomicU64 = AtomicU64::new(0);
static STATS: [AtomicU64; 6] = [const { AtomicU64::new(0) }; 6];
static NATIVE_TABLES: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static PACKED_CONSTANT_BINDINGS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static OVERWRITTEN_BINDINGS: AtomicU64 = AtomicU64::new(0);
static NATIVE_COMPUTE_BINDINGS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static NATIVE_INDIRECT_DRAWS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static PREPARED_INDIRECT_DRAWS: AtomicU64 = AtomicU64::new(0);
static PREPARED_SINGLE: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

fn held<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// One recording of a title list: what was written of it and not translated
/// yet, and the list of ours it goes to.
pub(crate) struct Recording {
    kind: u32,
    inner: Mutex<Inner>,
    /// Translated to its end.
    done: AtomicBool,
    moved: Condvar,
    abandoned: AtomicBool,
}

#[derive(Default)]
struct Inner {
    /// Non-static signatures needed until the worker emits their last command.
    indirect_signatures: HashMap<usize, Arc<NativeIndirectSignature>>,
    chunks: VecDeque<Vec<u64>>,
    /// Streams translated (commands may name places in them until the end).
    kept: Vec<Vec<u64>>,
    /// It is among [`READY`] or being translated.
    scheduled: bool,
    /// The list of ours (0: none yet).
    back: usize,
    /// That list was closed by the stream.
    closed: bool,
    /// Streams handed over, and of them translated (in order).
    handed: u64,
    translated: u64,
    /// Threads waiting in [`Recording::caught_up`].
    waiters: u32,
}

impl Recording {
    fn new(kind: u32) -> Self {
        Recording {
            kind,
            inner: Mutex::default(),
            done: AtomicBool::new(false),
            moved: Condvar::new(),
            abandoned: AtomicBool::new(false),
        }
    }

    fn padded_indirect(&self, key: usize) -> NativeSignature {
        NativeSignature::Padded(held(&self.inner).indirect_signatures[&key].clone())
    }

    pub(crate) fn done(&self) -> bool {
        self.done.load(Acquire)
    }

    /// Waits until it is translated.
    pub(crate) fn wait(&self) {
        let mut inner = held(&self.inner);
        while !self.done() {
            inner = self.moved.wait(inner).unwrap_or_else(|e| e.into_inner());
        }
    }

    /// The list of ours it went to (null: it was never begun).
    pub(crate) fn back(&self) -> This {
        held(&self.inner).back as This
    }

    /// Translates what there is.
    fn run(&self) {
        loop {
            let (chunk, back) = {
                let mut inner = held(&self.inner);
                let Some(chunk) = inner.chunks.pop_front() else {
                    inner.scheduled = false;
                    return;
                };
                if inner.back == 0 {
                    inner.back = back_list(self.kind) as usize;
                }
                (chunk, inner.back as This)
            };
            let closed = crate::host::batch_resource_retirements(|| self.translate_on(back, &chunk));
            self.translated(chunk, closed, true);
        }
    }

    /// Waits until all that was handed over of it by now is translated.
    fn caught_up(&self) {
        let mut inner = held(&self.inner);
        let target = inner.handed;
        inner.waiters += 1;
        while inner.translated < target {
            inner = self.moved.wait(inner).unwrap_or_else(|e| e.into_inner());
        }
        inner.waiters -= 1;
    }

    /// Translates `words` here: nothing of it is handed over nor being
    /// translated elsewhere ([`Front::here`]).
    fn translate_one(&self, words: Vec<u64>) {
        let back = {
            let mut inner = held(&self.inner);
            if inner.back == 0 {
                inner.back = back_list(self.kind) as usize;
            }
            inner.back as This
        };
        let closed = self.translate_on(back, &words);
        self.translated(words, closed, false);
    }

    /// [`translate`] of a stream, counted; whether it closed the list.
    fn translate_on(&self, back: This, stream: &[u64]) -> bool {
        let _timing = crate::stall::begin(crate::stall::Phase::Translate);
        let began = std::time::Instant::now();
        #[cfg(not(test))]
        let (calls, closed) = translate(back, stream, self, || self.abandoned.load(Acquire));
        #[cfg(test)]
        let (calls, closed) = tests::translate(back, stream);
        STATS[0].fetch_add(calls, Relaxed);
        STATS[1].fetch_add(began.elapsed().as_micros() as u64, Relaxed);
        closed
    }

    /// A stream is translated (`handed`: one that was handed over).
    fn translated(&self, chunk: Vec<u64>, closed: bool, handed: bool) {
        let mut inner = held(&self.inner);
        inner.kept.push(chunk);
        if handed {
            inner.translated += 1;
            if inner.waiters > 0 {
                self.moved.notify_all();
            }
        }
        if closed {
            inner.closed = true;
            let kept = std::mem::take(&mut inner.kept);
            let indirect_signatures = std::mem::take(&mut inner.indirect_signatures);
            self.done.store(true, Release);
            self.moved.notify_all();
            drop(inner);
            drop(indirect_signatures);
            give_back(kept);
            STATS[2].fetch_add(1, Relaxed);
            // (Not in the tests, which have no line.)
            #[cfg(test)]
            let _ = crate::queue::line_moved;
            #[cfg(not(test))]
            crate::queue::line_moved();
        }
    }
}

impl Drop for Recording {
    fn drop(&mut self) {
        let inner = self.inner.get_mut().unwrap_or_else(|e| e.into_inner());
        give_back(inner.chunks.drain(..).chain(std::mem::take(&mut inner.kept)).collect());
        if inner.back != 0 {
            if !inner.closed {
                // Left in the middle.
                STATS[3].fetch_add(1, Relaxed);
                super::close(inner.back as This);
            }
            held(backs_pool(self.kind)).push(inner.back);
        }
    }
}

fn give_back(streams: Vec<Vec<u64>>) {
    let mut words = held(&WORDS);
    for mut s in streams {
        if words.len() < 1024 && s.capacity() <= 16 * CHUNK {
            s.clear();
            words.push(s);
        }
    }
}

/// A list of ours, closed (in the tests: none).
#[cfg(test)]
fn back_list(_kind: u32) -> This {
    std::ptr::NonNull::<u64>::dangling().as_ptr().cast_const().cast()
}

/// A list of ours, closed.
#[cfg(not(test))]
fn back_list(kind: u32) -> This {
    if let Some(back) = held(backs_pool(kind)).pop() {
        // SAFETY: a list of ours nobody uses.
        unsafe { (*(back as *mut List)).kind = kind };
        return back as This;
    }
    let list: This = Box::into_raw(super::boxed(kind, std::ptr::null(), false)).cast_const().cast();
    super::close(list);
    list
}

fn start() {
    let default_threads = std::thread::available_parallelism().map_or(8, |n| (n.get() / 2).clamp(8, 12));
    let threads = std::env::var("VICTORY_THIN_THREADS").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(default_threads).clamp(1, 32);
    for i in 0..threads {
        let worker = move || {
            crate::cores::keep_many_on_fast_cores("victory-list");
            crate::queue::no_drain_here();
            loop {
                let recording = {
                    let mut ready = held(&READY);
                    loop {
                        match ready.pop_front() {
                            Some(r) => break r,
                            None => ready = WORK.wait(ready).unwrap_or_else(|e| e.into_inner()),
                        }
                    }
                };
                if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| recording.run())).is_err() {
                    crate::host::fail(format_args!("a thread that translates lists panicked"));
                }
            }
        };
        if let Err(e) = std::thread::Builder::new().name(format!("victory-list-{i}")).spawn(worker) {
            tracing::warn!(error = %e, "a thread less to translate lists");
        }
    }
    tracing::info!(threads, "list calls are written down and translated by threads of ours (VICTORY_THIN=1)");
}

/// The recordings of submitted lists, in order (one that was not begun is left
/// out).
pub(crate) fn submitted(lists: &[This]) -> Arc<[Arc<Recording>]> {
    lists
        .iter()
        .filter(|l| !l.is_null())
        .filter_map(|&l| {
            // SAFETY: the title passes its lists, which nobody records into now.
            let front = unsafe { &mut (*l.cast_mut().cast::<List>()).thin };
            front.close();
            front.submitted = true;
            front.recording.clone()
        })
        .collect()
}

/// For the frame-rate line.
pub(crate) fn line(frames: f64) {
    playback_line(frames);
    let overwritten = OVERWRITTEN_BINDINGS.swap(0, Relaxed);
    if overwritten != 0 {
        tracing::info!(per_frame = overwritten as f64 / frames, "overwritten root bindings omitted during recording");
    }
    let [values, batches] = PACKED_CONSTANT_BINDINGS.each_ref().map(|n| n.swap(0, Relaxed));
    if values > 0 {
        tracing::info!("packed root constants per frame: {:.1} values in {:.1} state-lock batches",
            values as f64 / frames, batches as f64 / frames);
    }
    #[cfg(feature = "diagnostics")]
    crate::shadow::indirect_buffer_line(frames);
    let [bindings, batches] = NATIVE_TABLES.each_ref().map(|n| n.swap(0, Relaxed));
    if bindings > 0 {
        tracing::info!("native graphics tables per frame: {:.1} bindings in {:.1} batches",
            bindings as f64 / frames, batches as f64 / frames);
    }
    let [bindings, batches] = NATIVE_COMPUTE_BINDINGS.each_ref().map(|n| n.swap(0, Relaxed));
    if bindings > 0 {
        tracing::info!("native compute tables per frame: {:.1} bindings in {:.1} batches",
            bindings as f64 / frames, batches as f64 / frames);
    }
    let [recorded, refused] = NATIVE_INDIRECT_DRAWS.each_ref().map(|n| n.swap(0, Relaxed));
    if recorded + refused > 0 {
        tracing::info!("native indirect draws per frame: {:.1} recorded, {:.1} refused",
            recorded as f64 / frames, refused as f64 / frames);
    }
    let prepared = PREPARED_INDIRECT_DRAWS.swap(0, Relaxed);
    if prepared > 0 {
        tracing::info!("prepared Windows signatures used for {:.0} indirect draws per frame", prepared as f64 / frames);
    }
    let [graphics, compute, refused] = PREPARED_SINGLE.each_ref().map(|n| n.swap(0, Relaxed));
    if graphics + compute + refused > 0 {
        tracing::info!("prepared indirect records per frame: {:.1} graphics, {:.1} compute, {:.1} refused",
            graphics as f64 / frames, compute as f64 / frames, refused as f64 / frames);
    }
    if !wanted() || !on() {
        return;
    }
    let s: Vec<f64> = STATS.iter().map(|s| s.swap(0, Relaxed) as f64 / frames).collect();
    tracing::info!(
        "list calls translated by threads of ours per frame (VICTORY_THIN): {:.0} in {:.1} ms (all threads), {:.1} lists, {:.1} pieces; left in the middle {:.2}; bake draws translated at the call {:.2} ({:.0} since the last line), the title waited {:.2} ms a frame before them (VICTORY_THIN_BAKE={})",
        s[0],
        s[1] / 1000.0,
        s[2],
        CHUNKS.swap(0, Relaxed) as f64 / frames,
        s[3],
        s[4],
        s[4] * frames,
        s[5] / 1000.0,
        in_order()
    );
}

#[inline]
fn front<'a>(this: This) -> &'a mut Front {
    // SAFETY: the title passes one of our lists; a list is recorded by one
    // thread at a time.
    unsafe { &mut (*this.cast_mut().cast::<List>()).thin }
}

/// Entry called from the verified Series executable at the two binding sites.
pub fn native_graphics_table_entry() -> usize {
    native_graphics_table as *const () as usize
}

/// Entry points for verified graphics root, fixed-function state, barrier and copy sites.
pub fn native_graphics_root_entries() -> [usize; 24] {
    [
        native_graphics_srv as *const () as usize,
        native_graphics_uav as *const () as usize,
        native_graphics_constants as *const () as usize,
        native_graphics_signature as *const () as usize,
        native_topology as *const () as usize,
        native_stencil_ref as *const () as usize,
        native_scissors as *const () as usize,
        native_blend_factor as *const () as usize,
        native_viewports as *const () as usize,
        native_index_buffer as *const () as usize,
        native_vertex_buffers as *const () as usize,
        native_targets as *const () as usize,
        native_depth_bounds as *const () as usize,
        native_shading_rate as *const () as usize,
        native_depth_order as *const () as usize,
        native_barrier_groups as *const () as usize,
        native_buffer_copy as *const () as usize,
        native_texture_copy as *const () as usize,
        native_resource_copy as *const () as usize,
        native_clear_rtv as *const () as usize,
        native_clear_dsv as *const () as usize,
        native_resolved_buffer_copy as *const () as usize,
        native_volume_copy as *const () as usize,
        native_driver_hint_two as *const () as usize,
    ]
}

extern "system" fn native_driver_hint_two(this: This, value: u32) -> u64 {
    // SAFETY: the render-pass producer calls the newer driver-hint slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(99)) };
    if method == super::driver_hint as *const () {
        return 0;
    }
    // SAFETY: foreign lists receive the original selector and value.
    let original: extern "system" fn(This, u64, u64) -> u64 = unsafe { std::mem::transmute(method) };
    original(this, 2, u64::from(value))
}

extern "system" fn native_clear_rtv(this: This, handle: u64, color: *const [f32; 4]) {
    // SAFETY: the patched clear uses slot 52 on this interface.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(52) };
    if method == clear_rtv as *const () {
        clear_rtv(this, handle, color, 0, std::ptr::null());
    } else if method == super::clear_rtv as *const () {
        super::clear_rtv(this, handle, color, 0, std::ptr::null());
    } else {
        let original: extern "system" fn(This, u64, *const [f32; 4], u32, *const Rect) = unsafe { std::mem::transmute(method) };
        original(this, handle, color, 0, std::ptr::null());
    }
}

extern "system" fn native_clear_dsv(this: This, handle: u64, flags: u32, depth: f32, stencil: u8) {
    // SAFETY: the patched clear uses slot 51 on this interface.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(51) };
    if method == clear_dsv as *const () {
        clear_dsv(this, handle, flags, depth, stencil, 0, std::ptr::null());
    } else if method == super::clear_dsv as *const () {
        super::clear_dsv(this, handle, flags, depth, stencil, 0, std::ptr::null());
    } else {
        let original: extern "system" fn(This, u64, u32, f32, u8, u32, *const Rect) = unsafe { std::mem::transmute(method) };
        original(this, handle, flags, depth, stencil, 0, std::ptr::null());
    }
}

/// The title's upload helpers pass one or two live resource records here.
/// A record contributes a base only for the two original flag bits.
extern "system" fn native_buffer_copy(
    this: This, dst: This, dst_offset: u64, src: This, src_offset: u64, bytes: u64,
    dst_record: *const u8, src_record: *const u8,
) {
    let record_base = |record: *const u8| {
        // SAFETY: both patched paths load these fields from live records.
        let flags = unsafe { record.add(0x10).cast::<u16>().read_unaligned() };
        if flags & 0x2040 == 0 { return 0; }
        u64::from(unsafe { record.add(0x14).cast::<u32>().read_unaligned() })
    };
    let dst_offset = dst_offset.wrapping_add(record_base(dst_record));
    let src_offset = if src_record.is_null() { src_offset } else { record_base(src_record) };
    native_resolved_buffer_copy(this, dst, dst_offset, src, src_offset, bytes);
}

extern "system" fn native_resolved_buffer_copy(
    this: This, dst: This, dst_offset: u64, src: This, src_offset: u64, bytes: u64,
) {
    // SAFETY: the displaced call uses CopyBufferRegion on this interface.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(15) };
    if method == copy_buffer_region as *const () {
        copy_buffer_region(this, dst, dst_offset, src, src_offset, bytes);
    } else if method == super::copy_buffer_region as *const () {
        super::copy_buffer_region(this, dst, dst_offset, src, src_offset, bytes);
    } else {
        // SAFETY: a foreign list receives the original slot's ABI and operands.
        let original: extern "system" fn(This, This, u64, This, u64, u64) = unsafe { std::mem::transmute(method) };
        original(this, dst, dst_offset, src, src_offset, bytes);
    }
}

extern "system" fn native_barrier_groups(this: This, producer: *const u8) {
    // SAFETY: the patched flush passes the original live producer in RDX.
    let count = unsafe { producer.add(0x1b1a0).cast::<u32>().read_unaligned() };
    let groups = unsafe { producer.add(0xa0) };
    // SAFETY: the displaced call uses the newer interface's barrier group slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(146) };
    if method == barrier_groups as *const () {
        barrier_groups(this, count, groups);
    } else if method == super::barrier_groups as *const () {
        super::barrier_groups(this, count, groups);
    } else {
        // SAFETY: the foreign slot receives the same arguments as the displaced call.
        let original: extern "system" fn(This, u32, *const u8) = unsafe { std::mem::transmute(method) };
        original(this, count, groups);
    }
}

extern "system" fn native_texture_copy(
    this: This, dst: *const CopyLocation, x: u32, y: u32, src: *const CopyLocation, source_box: *const [u32; 6],
) {
    native_texture_copy_at(this, dst, x, y, 0, src, source_box);
}

extern "system" fn native_volume_copy(this: This, dst: *const CopyLocation, x: u32, y: u32, z: u32, src: *const CopyLocation) {
    native_texture_copy_at(this, dst, x, y, z, src, std::ptr::null());
}

fn native_texture_copy_at(
    this: This, dst: *const CopyLocation, x: u32, y: u32, z: u32, src: *const CopyLocation, source_box: *const [u32; 6],
) {
    // SAFETY: the patched producer calls the newer CopyTextureRegionX slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(83)) };
    if method == copy_texture_region_x as *const () {
        copy_texture_region(this, dst, x, y, z, src, source_box);
    } else if method == super::copy_texture_region_x as *const () {
        super::copy_texture_region(this, dst, x, y, z, src, source_box);
    } else {
        // SAFETY: a foreign list receives all of the original slot operands.
        let original: extern "system" fn(This, *const CopyLocation, u32, u32, u32, *const CopyLocation, *const [u32; 6], u32) =
            unsafe { std::mem::transmute(method) };
        original(this, dst, x, y, z, src, source_box, 0);
    }
}

extern "system" fn native_resource_copy(this: This, dst: This, src: This) {
    // SAFETY: the patched producer calls the newer CopyResourceX slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(84)) };
    if method == copy_resource_x as *const () {
        copy_resource(this, dst, src);
    } else if method == super::copy_resource_x as *const () {
        super::copy_resource(this, dst, src);
    } else {
        // SAFETY: a foreign list receives the original zero flags.
        let original: extern "system" fn(This, This, This, u32) = unsafe { std::mem::transmute(method) };
        original(this, dst, src, 0);
    }
}

extern "system" fn native_shading_rate(this: This, rate: u32, combiners: *const u32) {
    // SAFETY: the supported image uses the newer interface's shading-rate slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(124)) };
    if method != super::ignored_state as *const () {
        // SAFETY: a foreign list receives the original shading-rate operands.
        let original: extern "system" fn(This, u32, *const u32) = unsafe { std::mem::transmute(method) };
        original(this, rate, combiners);
    }
}

extern "system" fn native_depth_order(this: This, order: u32) {
    // SAFETY: the supported image uses the newer interface's depth-order slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(73)) };
    if method != super::ignored_state as *const () {
        // SAFETY: a foreign list receives the original unsigned hint.
        let original: extern "system" fn(This, u32) = unsafe { std::mem::transmute(method) };
        original(this, order);
    }
}

extern "system" fn native_targets(this: This, count: u32, handles: *const u64, one_range: i32, depth: *const u64) {
    // SAFETY: the displaced call uses the command list's target binding slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(50) };
    if method == targets as *const () {
        targets(this, count, handles, one_range, depth);
    } else {
        // SAFETY: the foreign slot uses the original target binding ABI.
        let original: extern "system" fn(This, u32, *const u64, i32, *const u64) = unsafe { std::mem::transmute(method) };
        original(this, count, handles, one_range, depth);
    }
}

extern "system" fn native_depth_bounds(this: This, min: f32, max: f32) {
    // SAFETY: the supported image uses the newer interface's depth-bounds slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(68)) };
    if method == depth_bounds as *const () {
        depth_bounds(this, min, max);
    } else {
        // SAFETY: the foreign slot takes the original floating-point operands.
        let original: extern "system" fn(This, f32, f32) = unsafe { std::mem::transmute(method) };
        original(this, min, max);
    }
}

extern "system" fn native_index_buffer(this: This, view: *const IndexView) {
    // SAFETY: the displaced call uses the command list's index binding slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(47) };
    if method == index_buffer as *const () {
        index_buffer(this, view);
    } else {
        // SAFETY: the foreign slot takes the original view or null.
        let original: extern "system" fn(This, *const IndexView) = unsafe { std::mem::transmute(method) };
        original(this, view);
    }
}

extern "system" fn native_vertex_buffers(this: This, start: u32, count: u32, views: *const VertexView) {
    // SAFETY: the displaced call uses the command list's vertex binding slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(48) };
    if method == vertex_buffers as *const () {
        vertex_buffers(this, start, count, views);
    } else {
        // SAFETY: the foreign slot takes the original array, start and count.
        let original: extern "system" fn(This, u32, u32, *const VertexView) = unsafe { std::mem::transmute(method) };
        original(this, start, count, views);
    }
}

extern "system" fn native_blend_factor(this: This, factor: *const [f32; 4]) {
    // SAFETY: the displaced call used this blend-factor slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(23) };
    if method == blend_factor as *const () {
        blend_factor(this, factor);
    } else {
        // SAFETY: slot 23 accepts the original blend-factor pointer.
        let original: extern "system" fn(This, *const [f32; 4]) = unsafe { std::mem::transmute(method) };
        original(this, factor);
    }
}

extern "system" fn native_viewports(this: This, count: u32, items: *const D3D12_VIEWPORT) {
    native_graphics_array::<21, D3D12_VIEWPORT>(this, count, items, viewports);
}

extern "system" fn native_scissors(this: This, count: u32, items: *const RECT) {
    native_graphics_array::<22, RECT>(this, count, items, scissors);
}

fn native_graphics_array<const SLOT: usize, T>(this: This, count: u32, items: *const T,
    typed: extern "system" fn(This, u32, *const T)) {
    // SAFETY: this list and slot are those of the displaced array state call.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(SLOT) };
    if method == typed as *const () {
        typed(this, count, items);
    } else {
        // SAFETY: the slot accepts the original count and array pointer ABI.
        let original: extern "system" fn(This, u32, *const T) = unsafe { std::mem::transmute(method) };
        original(this, count, items);
    }
}

extern "system" fn native_topology(this: This, value: u32) {
    native_graphics_scalar::<20>(this, value, topology);
}

extern "system" fn native_stencil_ref(this: This, value: u32) {
    native_graphics_scalar::<24>(this, value, stencil_ref);
}

fn native_graphics_scalar<const SLOT: usize>(this: This, value: u32, typed: extern "system" fn(This, u32)) {
    // SAFETY: the displaced call uses this scalar state slot on the list.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(SLOT) };
    if method == typed as *const () {
        typed(this, value);
    } else {
        // SAFETY: the slot accepts the same Windows ABI operands.
        let original: extern "system" fn(This, u32) = unsafe { std::mem::transmute(method) };
        original(this, value);
    }
}

extern "system" fn native_graphics_srv(this: This, slot: u32, address: u64) {
    native_root_address::<44, false>(this, slot, address);
}

extern "system" fn native_graphics_uav(this: This, slot: u32, address: u64) {
    native_root_address::<46, false>(this, slot, address);
}

fn native_root_address<const SLOT: usize, const COMPUTE: bool>(this: This, slot: u32, address: u64) {
    let typed: extern "system" fn(This, u32, u64) = if COMPUTE { compute_view } else { graphics_view };
    // SAFETY: the patched site passes its command list in RCX.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(SLOT) };
    if method == typed as *const () {
        typed(this, slot, address);
    } else {
        // SAFETY: this is the matching SRV or UAV method displaced at the site.
        let original: extern "system" fn(This, u32, u64) = unsafe { std::mem::transmute(method) };
        original(this, slot, address);
    }
}

extern "system" fn native_graphics_constants(this: This, slot: u32, count: u32, values: *const u32, offset: u32) {
    native_root_constants::<40, false>(this, slot, count, values, offset);
}

fn native_root_constants<const SLOT: usize, const COMPUTE: bool>(this: This, slot: u32, count: u32, values: *const u32, offset: u32) {
    let typed: extern "system" fn(This, u32, u32, *const u32, u32) =
        if COMPUTE { compute_constants } else { graphics_constants };
    // SAFETY: the patched site passes the original Windows-format arguments.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(SLOT) };
    if method == typed as *const () {
        typed(this, slot, count, values, offset);
    } else {
        // SAFETY: the chosen method has the root-constant array signature.
        let original: extern "system" fn(This, u32, u32, *const u32, u32) = unsafe { std::mem::transmute(method) };
        original(this, slot, count, values, offset);
    }
}

pub fn native_compute_root_entries() -> [usize; 6] {
    [
        native_compute_table as *const () as usize,
        native_compute_srv as *const () as usize,
        native_compute_uav as *const () as usize,
        native_compute_constants as *const () as usize,
        native_compute_pipeline as *const () as usize,
        native_compute_signature as *const () as usize,
    ]
}

extern "system" fn native_compute_pipeline(this: This, pipeline: This) {
    // SAFETY: the displaced pipeline bind uses vtable slot 25.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(25) };
    if method == set_pipeline as *const () {
        set_pipeline(this, pipeline);
    } else {
        // SAFETY: slot 25 takes the original PSO argument.
        let original: extern "system" fn(This, This) = unsafe { std::mem::transmute(method) };
        original(this, pipeline);
    }
}

fn native_root_signature<const SLOT: usize>(this: This, signature: This) {
    // SAFETY: the displaced call used this root-signature slot on this list.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(SLOT) };
    if method != super::ignored_state as *const () {
        // SAFETY: a foreign slot takes the original root-signature argument.
        let original: extern "system" fn(This, This) = unsafe { std::mem::transmute(method) };
        original(this, signature);
    }
}

extern "system" fn native_graphics_signature(this: This, signature: This) {
    native_root_signature::<34>(this, signature);
}

extern "system" fn native_compute_signature(this: This, signature: This, owner: *const u8) -> This {
    native_root_signature::<33>(this, signature);
    // SAFETY: these sites already load this field from the live state
    // object before and after the displaced call. RAX feeds the same store.
    unsafe { owner.add(0x118).cast::<This>().read_unaligned() }
}

extern "system" fn native_compute_table(this: This, slot: u32, handle: u64) {
    // SAFETY: the displaced compute-table call names vtable slot 35.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(35) };
    if method == compute_table as *const () {
        front(this).put_native_table(NATIVE_COMPUTE_TABLES, slot, handle);
    } else {
        // SAFETY: the slot takes the original compute-table arguments.
        let original: extern "system" fn(This, u32, u64) = unsafe { std::mem::transmute(method) };
        original(this, slot, handle);
    }
}

extern "system" fn native_compute_srv(this: This, slot: u32, address: u64) {
    native_root_address::<43, true>(this, slot, address);
}

extern "system" fn native_compute_uav(this: This, slot: u32, address: u64) {
    native_root_address::<45, true>(this, slot, address);
}

extern "system" fn native_compute_constants(this: This, slot: u32, count: u32, values: *const u32, offset: u32) {
    native_root_constants::<39, true>(this, slot, count, values, offset);
}

extern "system" fn native_graphics_table(this: This, slot: u32, handle: u64) {
    // SAFETY: the title passed a command-list interface and the verified
    // original call reads the graphics-table method from this vtable slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(36) };
    if method == graphics_table as *const () {
        front(this).put_native_table(NATIVE_GRAPHICS_TABLES, slot, handle);
    } else {
        // SAFETY: the signature and slot are those of the displaced call.
        let graphics_table: extern "system" fn(This, u32, u64) = unsafe { std::mem::transmute(method) };
        graphics_table(this, slot, handle);
    }
}

extern "system" fn compute_table(this: This, slot: u32, handle: u64) {
    // Both title branches already land in this owned command-list slot.
    // The ordinary Windows list and other implementations keep their slot.
    #[cfg(feature = "diagnostics")]
    static BIT: OnceLock<Option<u32>> = OnceLock::new();
    #[cfg(feature = "diagnostics")]
    let enabled = BIT.get_or_init(|| crate::ab::bit("VICTORY_NATIVE_COMPUTE_TABLES")).map(crate::ab::on);
    #[cfg(not(feature = "diagnostics"))]
    let enabled: Option<bool> = None;
    static ON: OnceLock<bool> = OnceLock::new();
    if enabled.unwrap_or_else(|| *ON.get_or_init(|| crate::switch::on("VICTORY_NATIVE_COMPUTE_TABLES"))) {
        front(this).put_native_table(NATIVE_COMPUTE_TABLES, slot, handle);
    } else {
        put_compute_table(this, slot, handle);
    }
}

/// Entry for the supported title's single-record indirect calls.
pub fn native_indirect_entry() -> usize {
    native_indirect as *const () as usize
}

pub fn native_direct_draw_entries() -> [usize; 4] {
    [
        native_draw as *const () as usize, native_draw_indexed as *const () as usize,
        native_dispatch as *const () as usize, native_dispatch_mesh as *const () as usize,
    ]
}

extern "system" fn native_dispatch(this: This, x: u32, y: u32, z: u32) {
    // SAFETY: both displaced tails use the command list's Dispatch slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(14) };
    if method == dispatch as *const () {
        dispatch(this, x, y, z);
    } else {
        // SAFETY: other list implementations use the same dispatch ABI.
        let original: extern "system" fn(This, u32, u32, u32) = unsafe { std::mem::transmute(method) };
        original(this, x, y, z);
    }
}

extern "system" fn native_dispatch_mesh(this: This, x: u32, y: u32, z: u32) {
    // SAFETY: the displaced tail uses the newer command list's DispatchMesh slot.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(127)) };
    if method == dispatch_mesh as *const () {
        dispatch_mesh(this, x, y, z);
    } else {
        // SAFETY: the original slot takes all three unsigned dimensions.
        let original: extern "system" fn(This, u32, u32, u32) = unsafe { std::mem::transmute(method) };
        original(this, x, y, z);
    }
}

extern "system" fn native_draw(this: This, vertices: u32, instances: u32, first: u32, first_instance: u32) {
    // SAFETY: the displaced call uses DrawInstanced on this command list.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(12) };
    if method == draw as *const () {
        draw(this, vertices, instances, first, first_instance);
    } else {
        // SAFETY: slot 12 uses the displaced DrawInstanced signature.
        let original: extern "system" fn(This, u32, u32, u32, u32) = unsafe { std::mem::transmute(method) };
        original(this, vertices, instances, first, first_instance);
    }
}

extern "system" fn native_draw_indexed(this: This, indices: u32, instances: u32, first: u32, base: i32, first_instance: u32) {
    // SAFETY: the displaced call uses DrawIndexedInstanced on this list.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(13) };
    if method == draw_indexed as *const () {
        draw_indexed(this, indices, instances, first, base, first_instance);
    } else {
        // SAFETY: slot 13 uses the displaced DrawIndexedInstanced signature.
        let original: extern "system" fn(This, u32, u32, u32, i32, u32) = unsafe { std::mem::transmute(method) };
        original(this, indices, instances, first, base, first_instance);
    }
}

fn indirect_record_address(arguments: This, offset: u64, stride: u32) -> Option<u64> {
    let (start, width) = crate::resource::buffer_bytes(arguments)?;
    if offset.checked_add(u64::from(stride))? > width {
        return None;
    }
    (start as u64).checked_add(offset)
}

extern "system" fn native_indirect(this: This, signature: This, arguments: This, offset: u64) {
    // SAFETY: as for the original COM call; slot 61 is ExecuteIndirect.
    let method = unsafe { *(*this.cast::<*const *const ()>()).add(newer_slot(59)) };
    let deferred = method == execute_indirect as *const ();
    let immediate = method == super::execute_indirect as *const ();
    let native_graphics = (deferred || immediate) && native_single_graphics();
    let prepared = (native_graphics && prepared_graphics_signatures())
        .then(|| crate::signature::graphics(signature)).flatten();
    if (deferred || immediate && native_graphics)
        && let Some((kind, stride)) = prepared.as_ref().map(|p| (p.layout.kind, p.layout.stride))
            .or_else(|| crate::signature::native_graphics_layout(signature))
        && let Some(address) = indirect_record_address(arguments, offset, stride)
    {
        // Resource placement and the signature are immutable while the
        // title uses this recording. The worker still refreshes/clamps
        // the bytes in order before Windows consumes the arguments.
        if deferred {
            if let Some(prepared) = prepared {
                front(this).put_prepared_indirect(prepared, address, true);
            } else {
                let layout = u64::from(kind) | (u64::from(stride) << 32);
                front(this).put_work(NATIVE_INDIRECT_DRAW, &[layout, address]);
            }
        } else {
            super::count_draw();
            let had_prepared = prepared.is_some();
            let mut ran = false;
            super::with_state_on(super::host_list_held(this), this, |host, state| {
                ran = state.execute_single_graphics_record(host, kind, stride, address, prepared);
            });
            note_native_indirect(ran);
            if ran && had_prepared {
                PREPARED_INDIRECT_DRAWS.fetch_add(1, Relaxed);
            }
        }
    } else if (deferred || immediate)
        && let Some(signature) = crate::signature::cached_native(signature).filter(|sig| sig.layout.kind == 2)
        && let Some(address) = indirect_record_address(arguments, offset, signature.layout.stride)
    {
        if deferred {
            front(this).put_prepared_indirect(signature, address, false);
        } else {
            super::count_draw();
            let mut ran = false;
            super::with_state_on(super::host_list_held(this), this, |host, state| {
                ran = state.execute_prepared_record(host, address, signature);
            });
            if !ran {
                super::INDIRECT.fetch_add(1, Relaxed);
            }
            PREPARED_SINGLE[if ran { 1 } else { 2 }].fetch_add(1, Relaxed);
        }
    } else {
        // SAFETY: this is the displaced method. The prepared title sites
        // always pass one record and no counter.
        let original: extern "system" fn(This, This, u32, This, u64, This, u64) =
            unsafe { std::mem::transmute(method) };
        original(this, signature, 1, arguments, offset, std::ptr::null(), 0);
    }
}

extern "system" fn execute_indirect(
    this: This, signature: This, max: u32, arguments: This, offset: u64, count: This, count_offset: u64,
) {
    #[cfg(feature = "diagnostics")]
    static BIT: OnceLock<Option<u32>> = OnceLock::new();
    #[cfg(feature = "diagnostics")]
    let enabled = BIT.get_or_init(|| crate::ab::bit("VICTORY_PREPARE_SINGLE_INDIRECT")).map(crate::ab::on);
    #[cfg(not(feature = "diagnostics"))]
    let enabled: Option<bool> = None;
    static ON: OnceLock<bool> = OnceLock::new();
    if max == 1 && count.is_null()
        && enabled.unwrap_or_else(|| *ON.get_or_init(|| crate::switch::on("VICTORY_PREPARE_SINGLE_INDIRECT")))
        && let Some(prepared) = crate::signature::single_record(signature)
        && let Some(address) = indirect_record_address(arguments, offset, prepared.layout.stride)
    {
        // The title resource's placement is fixed for the life of the recording.
        // The arguments themselves stay in the shadow/clamp path on playback.
        front(this).put_prepared_indirect(prepared, address, false);
    } else {
        put_execute_indirect(this, signature, max, arguments, offset, count, count_offset);
    }
}

/// An argument as a word.
trait Word: Copy {
    fn word(self) -> u64;
    fn unword(w: u64) -> Self;
}
macro_rules! words {
    ($($t:ty),*) => { $(impl Word for $t {
        #[inline]
        fn word(self) -> u64 { self as u64 }
        #[inline]
        fn unword(w: u64) -> Self { w as $t }
    })* };
}
words!(u8, u32, i32, u64, This);
impl Word for f32 {
    #[inline]
    fn word(self) -> u64 {
        u64::from(self.to_bits())
    }
    #[inline]
    fn unword(w: u64) -> Self {
        f32::from_bits(w as u32)
    }
}

/// The methods whose arguments are all plain values: the one the title calls,
/// and the call made of it later.
macro_rules! record_plain {
    (COMPUTE_CONSTANT, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_native_binding(PACKED_COMPUTE_CONSTANTS, words[0] | words[2] << 32, words[1]);
    }};
    (GRAPHICS_CONSTANT, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_native_binding(PACKED_GRAPHICS_CONSTANTS, words[0] | words[2] << 32, words[1]);
    }};
    (DRAW, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_work(Plain::DRAW as u64, &[words[0] | words[1] << 32, words[2] | words[3] << 32]);
    }};
    (DRAW_INDEXED, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_work(Plain::DRAW_INDEXED as u64, &[words[0] | words[1] << 32, words[2] | words[3] << 32, words[4]]);
    }};
    (DISPATCH, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_work(Plain::DISPATCH as u64, &[words[0] | words[1] << 32, words[2]]);
    }};
    (DISPATCH_X, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_work(Plain::DISPATCH_X as u64, &[words[0] | words[1] << 32, words[2] | words[3] << 32]);
    }};
    (DISPATCH_MESH, $front:expr, $words:expr) => {{
        let words = $words;
        ($front).put_work(Plain::DISPATCH_MESH as u64, &[words[0] | words[1] << 32, words[2]]);
    }};
    (COPY_RESOURCE, $front:expr, $words:expr) => {{
        let words = $words;
        let front = $front;
        if let Some((to, a)) = crate::resource::buffer_bytes(words[0] as This)
            && let Some((from, b)) = crate::resource::buffer_bytes(words[1] as This)
        {
            front.put(COPY_BUFFER, &[to as u64, from as u64, a.min(b)]);
        } else {
            front.put(Plain::COPY_RESOURCE as u64, &words[..2]);
        }
    }};
    (COPY_RESOURCE_X, $front:expr, $words:expr) => {
        record_plain!(COPY_RESOURCE, $front, $words)
    };
    ($op:ident, $front:expr, $words:expr) => {
        if matches!(Plain::$op, Plain::DISPATCH_MESH_X | Plain::EXECUTE_INDIRECT) {
            ($front).put_work(Plain::$op as u64, $words);
        } else {
            ($front).put(Plain::$op as u64, $words);
        }
    };
}

macro_rules! run_recorded_plain {
    (DRAW, $call:path, $list:expr, $w:expr, $args:tt) => {
        $call($list, $w[0] as u32, ($w[0] >> 32) as u32, $w[1] as u32, ($w[1] >> 32) as u32)
    };
    (DRAW_INDEXED, $call:path, $list:expr, $w:expr, $args:tt) => {
        $call($list, $w[0] as u32, ($w[0] >> 32) as u32, $w[1] as u32, ($w[1] >> 32) as i32, $w[2] as u32)
    };
    (DISPATCH, $call:path, $list:expr, $w:expr, $args:tt) => {
        $call($list, $w[0] as u32, ($w[0] >> 32) as u32, $w[1] as u32)
    };
    (DISPATCH_X, $call:path, $list:expr, $w:expr, $args:tt) => {
        $call($list, $w[0] as u32, ($w[0] >> 32) as u32, $w[1] as u32, ($w[1] >> 32) as u32)
    };
    (DISPATCH_MESH, $call:path, $list:expr, $w:expr, $args:tt) => {
        run_recorded_plain!(DISPATCH, $call, $list, $w, $args)
    };
    ($op:ident, $call:path, $list:expr, $w:expr, ($($a:ident: $t:ty),*)) => {{
        let mut words = $w.iter();
        $(let $a: $t = Word::unword(words.next().copied().unwrap_or(0));)*
        let _ = words;
        $call($list $(, $a)*)
    }};
}

macro_rules! plain {
    ($($op:ident $name:ident = $was:path, ($($a:ident: $t:ty),*);)*) => {
        #[allow(clippy::upper_case_acronyms, non_camel_case_types)]
        #[repr(u64)]
        enum Plain { $($op),* , END }
        $(extern "system" fn $name(this: This $(, $a: $t)*) {
            if matches!(Plain::$op, Plain::GRAPHICS_TABLE | Plain::COMPUTE_TABLE
                | Plain::DRAW | Plain::DRAW_INDEXED | Plain::EXECUTE_INDIRECT | Plain::DISPATCH)
                && CALLSITE_IMAGE.get().is_some()
            {
                sample_callsite(stringify!($op));
            }
            record_plain!($op, front(this), &[$(Word::word($a)),*]);
        })*
        /// Whether `op` was one of them; done on `list`.
        #[inline]
        fn run_plain(op: u64, list: This, w: &[u64]) -> bool {
            $(const $op: u64 = Plain::$op as u64;)*
            match op {
                $($op => { run_recorded_plain!($op, $was, list, w, ($($a: $t),*)); })*
                _ => return false,
            }
            true
        }
        fn plain_name(op: u64) -> Option<&'static str> {
            $(const $op: u64 = Plain::$op as u64;)*
            match op {
                $($op => Some(stringify!($op)),)*
                _ => None,
            }
        }
    };
}

plain! {
    TOPOLOGY topology = state::topology, (v: u32);
    STENCIL_REF stencil_ref = state::stencil_ref, (v: u32);
    DEPTH_BOUNDS depth_bounds = state::depth_bounds, (min: f32, max: f32);
    COMPUTE_TABLE put_compute_table = state::compute_table, (slot: u32, handle: u64);
    GRAPHICS_TABLE graphics_table = state::graphics_table, (slot: u32, handle: u64);
    COMPUTE_CONSTANT compute_constant = state::compute_constant, (slot: u32, value: u32, offset: u32);
    GRAPHICS_CONSTANT graphics_constant = state::graphics_constant, (slot: u32, value: u32, offset: u32);
    COMPUTE_VIEW compute_view = state::compute_view, (slot: u32, address: u64);
    GRAPHICS_VIEW graphics_view = state::graphics_view, (slot: u32, address: u64);
    SET_PIPELINE put_pipeline = super::set_pipeline, (pipeline: This);
    DRAW draw = state::draw, (vertices: u32, instances: u32, first: u32, first_instance: u32);
    DRAW_INDEXED draw_indexed = state::draw_indexed, (indices: u32, instances: u32, first: u32, base: i32, first_instance: u32);
    DISPATCH dispatch = state::dispatch, (x: u32, y: u32, z: u32);
    DISPATCH_X dispatch_x = super::dispatch_x, (x: u32, y: u32, z: u32, flags: u32);
    DISPATCH_MESH dispatch_mesh = state::dispatch_mesh, (x: u32, y: u32, z: u32);
    DISPATCH_MESH_X dispatch_mesh_x = state::dispatch_mesh_x, (x: u32, flags: u64, indirect: u64, payload: u64);
    COPY_RESOURCE copy_resource = super::copy_resource, (dst: This, src: This);
    COPY_RESOURCE_X copy_resource_x = super::copy_resource_x, (dst: This, src: This, flags: u32);
    COPY_MEMORY copy_memory = super::copy_memory, (dst: u64, src: u64, len: u64, flags: u32);
    RESOLVE resolve = super::resolve, (dst: This, dst_sub: u32, src: This, src_sub: u32, format: u32);
    RESOLVE_QUERIES resolve_queries = super::resolve_queries, (heap: This, kind: u32, first: u32, count: u32, buffer: This, offset: u64);
    EXECUTE_INDIRECT put_execute_indirect = super::execute_indirect, (signature: This, max: u32, arguments: This, offset: u64, count: This, count_offset: u64);
    WRITE32 write32 = super::write32, (address: u64, value: u32, flush: u32, flags: u32);
    WRITE64 write64 = super::write64, (address: u64, value: u64, flush: u32, flags: u32);
    WAIT_VALUE wait_value = super::wait_value, (address: u64, comparison: u32, reference: u64);
    WAIT_VALUE64 wait_value64 = super::wait_value64, (address: u64, comparison: u32, reference: u64);
    SYNC sync = super::sync, (flags: u32, control: u32, address: u64, size: u64);
}

const fn after(n: u64) -> u64 {
    Plain::END as u64 + n
}
const RESET: u64 = after(0);
const CLOSE: u64 = after(1);
const UPLOAD: u64 = after(2);
const BARRIER: u64 = after(3);
const BARRIER_GROUPS: u64 = after(4);
const VIEWPORTS: u64 = after(5);
const SCISSORS: u64 = after(6);
const BLEND_FACTOR: u64 = after(7);
const HEAPS: u64 = after(8);
const INDEX_BUFFER: u64 = after(11);
const VERTEX_BUFFERS: u64 = after(12);
const TARGETS: u64 = after(13);
const CLEAR_RTV: u64 = after(14);
const CLEAR_DSV: u64 = after(15);
const COPY_TEXTURE: u64 = after(16);
/// Work of ours (`super::external`), boxed.
const EXTERNAL: u64 = after(17);
const NATIVE_GRAPHICS_TABLES: u64 = after(18);
const NATIVE_INDIRECT_DRAW: u64 = after(19);
const PREPARED_INDIRECT_DRAW: u64 = after(20);
const NATIVE_COMPUTE_TABLES: u64 = after(21);
const PREPARED_SINGLE_INDIRECT: u64 = after(22);
const PACKED_COMPUTE_CONSTANTS: u64 = after(23);
const PACKED_GRAPHICS_CONSTANTS: u64 = after(24);
const PREPARED_PADDED_INDIRECT: u64 = after(25);
const PREPARED_PADDED_DRAW: u64 = after(26);
const COPY_BUFFER: u64 = after(27);

// Opt-in command timing accumulates locally per chunk: no shared counter
// traffic or thread-time system calls on individual commands.
const PLAYBACK_OPS: usize = COPY_BUFFER as usize + 1;
static PLAYBACK_TIMES: [[AtomicU64; 3]; PLAYBACK_OPS] = [const { [const { AtomicU64::new(0) }; 3] }; PLAYBACK_OPS];

struct PlaybackTiming([[u64; 3]; PLAYBACK_OPS]);
struct PlaybackOp<'a> { totals: &'a mut [u64; 3], began: std::time::Instant }

impl Drop for PlaybackOp<'_> {
    fn drop(&mut self) {
        let ns = self.began.elapsed().as_nanos() as u64;
        self.totals[0] += 1;
        self.totals[1] += ns;
        self.totals[2] = self.totals[2].max(ns);
    }
}

impl Drop for PlaybackTiming {
    fn drop(&mut self) {
        for (local, total) in self.0.iter().zip(&PLAYBACK_TIMES) {
            if local[0] != 0 {
                total[0].fetch_add(local[0], Relaxed);
                total[1].fetch_add(local[1], Relaxed);
                total[2].fetch_max(local[2], Relaxed);
            }
        }
    }
}

fn playback_name(op: u64) -> &'static str {
    if let Some(name) = plain_name(op) { return name; }
    match op {
        RESET => "RESET", CLOSE => "CLOSE", UPLOAD => "UPLOAD",
        BARRIER => "BARRIER", BARRIER_GROUPS => "BARRIER_GROUPS",
        VIEWPORTS => "VIEWPORTS", SCISSORS => "SCISSORS", BLEND_FACTOR => "BLEND_FACTOR",
        HEAPS => "HEAPS", INDEX_BUFFER => "INDEX_BUFFER", VERTEX_BUFFERS => "VERTEX_BUFFERS",
        TARGETS => "TARGETS", CLEAR_RTV => "CLEAR_RTV", CLEAR_DSV => "CLEAR_DSV",
        COPY_TEXTURE => "COPY_TEXTURE", EXTERNAL => "EXTERNAL",
        NATIVE_GRAPHICS_TABLES => "NATIVE_GRAPHICS_TABLES", NATIVE_INDIRECT_DRAW => "NATIVE_INDIRECT_DRAW",
        PREPARED_INDIRECT_DRAW => "PREPARED_INDIRECT_DRAW", NATIVE_COMPUTE_TABLES => "NATIVE_COMPUTE_TABLES",
        PREPARED_SINGLE_INDIRECT => "PREPARED_SINGLE_INDIRECT",
        PACKED_COMPUTE_CONSTANTS => "PACKED_COMPUTE_CONSTANTS", PACKED_GRAPHICS_CONSTANTS => "PACKED_GRAPHICS_CONSTANTS",
        PREPARED_PADDED_INDIRECT => "PREPARED_PADDED_INDIRECT", PREPARED_PADDED_DRAW => "PREPARED_PADDED_DRAW",
        COPY_BUFFER => "COPY_BUFFER", _ => "UNUSED",
    }
}

fn playback_line(frames: f64) {
    for (op, counters) in PLAYBACK_TIMES.iter().enumerate() {
        let [calls, ns, longest] = counters.each_ref().map(|c| c.swap(0, Relaxed));
        if calls != 0 {
            tracing::info!(operation = playback_name(op as u64), calls_per_frame = calls as f64 / frames,
                worker_wall_ms = ns as f64 / 1_000_000.0 / frames,
                longest_ms = longest as f64 / 1_000_000.0, "command playback timing");
        }
    }
}

/// Writes down work of ours at this place of a title list's stream
/// ([`super::external`]); gives it back if the list is not written down.
pub(super) fn put_external(this: This, work: super::External) -> Result<(), super::External> {
    if !wanted() || !on() {
        return Err(work);
    }
    let front = front(this);
    if front.closed || front.recording.is_none() {
        return Err(work);
    }
    front.put(EXTERNAL, &[Box::into_raw(Box::new(work)) as u64]);
    Ok(())
}

/// The bytes of `count` things at `items` (none if null).
fn bytes_of<'a, T>(items: *const T, count: usize) -> &'a [u8] {
    if items.is_null() || count == 0 {
        return &[];
    }
    // SAFETY: the title passes `count` items.
    unsafe { std::slice::from_raw_parts(items.cast(), count * size_of::<T>()) }
}

/// Where the things are in a stream (null for none).
fn at<T>(w: &[u64], from: usize, count: usize) -> *const T {
    if count == 0 || from >= w.len() { std::ptr::null() } else { w[from..].as_ptr().cast() }
}

/// [`at`] where an empty array is not null.
fn at_or<T>(w: &[u64], from: usize) -> *const T {
    // SAFETY: at most one past the end.
    unsafe { w.as_ptr().add(from.min(w.len())).cast() }
}

/// Encode an owned view snapshot for the worker stream.
fn record(view: Option<RtvRecord>) -> [u64; RECORD] {
    let mut words = [0u64; RECORD];
    if let Some(view) = view {
        // SAFETY: the copied record fits; its C field layout has no padding.
        unsafe {
            std::ptr::copy_nonoverlapping(std::ptr::from_ref(&view).cast::<u8>(), words.as_mut_ptr().cast(), size_of::<RtvRecord>())
        };
    }
    words
}
const RECORD: usize = size_of::<RtvRecord>().div_ceil(8);

extern "system" fn set_pipeline(this: This, pipeline: This) {
    // Before it is written down: the bind is the first call translated at
    // the call, or the first written down again ([`in_order`]).
    let front = front(this);
    front.bound(bakes(pipeline));
    front.hint_pipeline(pipeline);
    put_pipeline(this, pipeline);
}
extern "system" fn list_close(this: This) -> HRESULT {
    front(this).close();
    S_OK
}
extern "system" fn list_reset(this: This, allocator: This, pipeline: This) -> HRESULT {
    if allocator.is_null() {
        return E_INVALIDARG;
    }
    // SAFETY: the title passes one of our lists.
    let kind = unsafe { (*this.cast::<List>()).kind };
    front(this).begin(kind, pipeline);
    S_OK
}
extern "system" fn list_reset_x(this: This, allocator: This, pipeline: This, _flags: u32) -> HRESULT {
    list_reset(this, allocator, pipeline)
}
extern "system" fn allocate_upload(this: This, size: u64, alignment: u64) -> *mut u8 {
    let align = usize::try_from(alignment).unwrap_or(0).max(16);
    let Some(len) = usize::try_from(size).ok().and_then(|s| s.checked_add(align)) else {
        return std::ptr::null_mut();
    };
    if this.is_null() || !align.is_power_of_two() {
        return std::ptr::null_mut();
    }
    let front = front(this);
    if front.closed || front.recording.is_none() {
        return std::ptr::null_mut();
    }
    let Some(mut block) = Upload::new(len) else {
        return std::ptr::null_mut();
    };
    let start = block.start();
    // SAFETY: the offset is below `align`, so `size` bytes fit after it.
    let place = unsafe { start.add(start.align_offset(align)) };
    front.put(UPLOAD, &[Box::into_raw(Box::new(block)) as u64]);
    place
}
extern "system" fn barrier(this: This, count: u32, barriers: *const Barrier) -> u32 {
    if !barriers.is_null() {
        // SAFETY: the title passes the requested number of barrier records.
        front(this).put_barriers(unsafe { std::slice::from_raw_parts(barriers, count as usize) });
    }
    0
}
extern "system" fn barrier_groups(this: This, count: u32, groups: *const u8) {
    match super::enhanced_group_words(count, groups) {
        Some(None) => return,
        Some(Some(words)) => {
            front(this).put(BARRIER_GROUPS, &words);
            return;
        }
        None => {}
    }
    if count == 0 { return; }
    if let Some((words, len)) = super::scoped_group_words(count, groups) {
        front(this).put(BARRIER_GROUPS, &words[..len]);
    } else {
        front(this).put(BARRIER_GROUPS, &[]);
    }
}
extern "system" fn viewports(this: This, count: u32, items: *const D3D12_VIEWPORT) {
    let count = if items.is_null() { 0 } else { count };
    front(this).put_with(VIEWPORTS, &[u64::from(count)], &[bytes_of(items, count as usize)]);
}
extern "system" fn scissors(this: This, count: u32, items: *const RECT) {
    let count = if items.is_null() { 0 } else { count };
    front(this).put_with(SCISSORS, &[u64::from(count)], &[bytes_of(items, count as usize)]);
}
extern "system" fn blend_factor(this: This, factor: *const [f32; 4]) {
    let given = !factor.is_null();
    front(this).put_with(BLEND_FACTOR, &[u64::from(given)], &[bytes_of(factor, usize::from(given))]);
}
extern "system" fn heaps(this: This, count: u32, items: *const This) {
    let heaps = if items.is_null() || count == 0 {
        &[]
    } else {
        // SAFETY: the title passes `count` heap interfaces.
        unsafe { std::slice::from_raw_parts(items, count as usize) }
    };
    front(this).put(HEAPS, &crate::draw::heap_bindings(heaps).map(|heap| heap as u64));
}
fn constants(this: This, op: u64, slot: u32, count: u32, values: *const u32, offset: u32) {
    let values = if values.is_null() || count == 0 {
        &[]
    } else {
        // SAFETY: the title passes `count` readable root constants.
        unsafe { std::slice::from_raw_parts(values, count as usize) }
    };
    front(this).put_constant_array(op, slot, offset, values);
}
extern "system" fn compute_constants(this: This, slot: u32, count: u32, values: *const u32, offset: u32) {
    constants(this, PACKED_COMPUTE_CONSTANTS, slot, count, values, offset);
}
extern "system" fn graphics_constants(this: This, slot: u32, count: u32, values: *const u32, offset: u32) {
    constants(this, PACKED_GRAPHICS_CONSTANTS, slot, count, values, offset);
}
extern "system" fn index_buffer(this: This, view: *const IndexView) {
    front(this).put_with(INDEX_BUFFER, &[], &[bytes_of(view, 1)]);
}
extern "system" fn vertex_buffers(this: This, start: u32, count: u32, views: *const VertexView) {
    let count = count.min((VERTEX_SLOTS as u32).saturating_sub(start));
    if count == 0 { return; }
    front(this).put_with(
        VERTEX_BUFFERS,
        &[u64::from(start) | u64::from(count) << 32],
        &[bytes_of(views, count as usize)],
    );
}
extern "system" fn copy_buffer_region(this: This, dst: This, dst_offset: u64, src: This, src_offset: u64, len: u64) {
    if let Some(copy) = super::prepare_buffer_copy(dst, dst_offset, src, src_offset, len) {
        front(this).put(COPY_BUFFER, &copy);
    }
}
extern "system" fn targets(this: This, count: u32, handles: *const u64, one_range: i32, depth: *const u64) {
    let count = if handles.is_null() { 0 } else { (count as usize).min(8) };
    // SAFETY: the title passes a handle or null.
    let depth = crate::descriptor::dsv_record(unsafe { depth.as_ref() }.copied().unwrap_or(0));
    let mut records = [0u64; RECORD * 9];
    let mut present = 0u64;
    for i in 0..count {
        // SAFETY: the title passes `count` handles, or the first of a range
        // of views of 128 bytes.
        let handle = unsafe { if one_range != 0 { *handles + 128 * i as u64 } else { *handles.add(i) } };
        let view = super::target_record(handle);
        present |= u64::from(view.is_some()) << i;
        records[i * RECORD..(i + 1) * RECORD].copy_from_slice(&record(view));
    }
    records[count * RECORD..(count + 1) * RECORD].copy_from_slice(&record(depth));
    let records = &records[..(count + 1) * RECORD];
    front(this).put_with(
        TARGETS,
        &[count as u64, present, u64::from(depth.is_some())],
        &[bytes_of(records.as_ptr(), records.len())],
    );
}
extern "system" fn clear_rtv(this: This, handle: u64, color: *const [f32; 4], count: u32, rects: *const Rect) {
    if handle == 0 || color.is_null() {
        return;
    }
    let count = if rects.is_null() { 0 } else { count };
    let Some(view) = crate::descriptor::rtv_record(handle) else { return };
    let view = record(Some(view));
    front(this).put_with(
        CLEAR_RTV,
        &[u64::from(count)],
        &[bytes_of(view.as_ptr(), RECORD), bytes_of(color, 1), bytes_of(rects, count as usize)],
    );
}
extern "system" fn clear_dsv(
    this: This,
    handle: u64,
    flags: u32,
    depth: f32,
    stencil: u8,
    count: u32,
    rects: *const Rect,
) {
    if handle == 0 {
        return;
    }
    let count = if rects.is_null() { 0 } else { count };
    let Some(view) = crate::descriptor::dsv_record(handle) else { return };
    let view = record(Some(view));
    front(this).put_with(
        CLEAR_DSV,
        &[u64::from(count), u64::from(flags & 3) | u64::from(stencil) << 32, Word::word(depth)],
        &[bytes_of(view.as_ptr(), RECORD), bytes_of(rects, count as usize)],
    );
}
extern "system" fn copy_texture_region(
    this: This,
    dst: *const CopyLocation,
    x: u32,
    y: u32,
    z: u32,
    src: *const CopyLocation,
    source_box: *const [u32; 6],
) {
    // SAFETY: the title passes ABI locations and a six-word box or null.
    let Some(copy) = (unsafe { PreparedTextureCopy::from_title(dst, src) }) else { return };
    let region = unsafe { source_box.as_ref() };
    let mut words = [0; 27];
    words[0] = u64::from(x) | u64::from(y) << 32;
    words[1] = u64::from(z) | u64::from(region.is_some()) << 32
        | u64::from(copy.upload_bytes.is_some()) << 33 | u64::from(copy.readback.is_some()) << 34;
    let mut next = 2;
    for location in [copy.dst, copy.src] {
        words[next] = location.resource as u64;
        words[next + 1] = u64::from(location.kind);
        next += 2;
        if location.kind == FOOTPRINT {
            words[next..next + 4].copy_from_slice(&location.footprint.words());
            next += 4;
        } else {
            words[next - 1] |= u64::from(location.footprint.offset as u32) << 32;
        }
    }
    if let Some(bytes) = copy.upload_bytes {
        words[next] = bytes;
        next += 1;
    }
    if let Some(layout) = copy.readback {
        words[next..next + 4].copy_from_slice(&layout.footprint.words());
        words[next + 4] = layout.host_bytes;
        words[next + 5] = layout.title_bytes;
        words[next + 6..next + 9].copy_from_slice(&layout.rows);
        next += 9;
    }
    if let Some(region) = region {
        for pair in region.chunks_exact(2) {
            words[next] = u64::from(pair[0]) | u64::from(pair[1]) << 32;
            next += 1;
        }
    }
    front(this).put(COPY_TEXTURE, &words[..next]);
}

fn texture_copy_from_words(words: &[u64]) -> (PreparedTextureCopy, usize) {
    use crate::resource::PlacedFootprint;
    let mut next = 2;
    let mut location = || {
        let resource = words[next] as This;
        let bits = words[next + 1];
        let kind = bits as u32;
        next += 2;
        let footprint = if kind == FOOTPRINT {
            let footprint = PlacedFootprint::from_words(words[next..next + 4].try_into().unwrap());
            next += 4;
            footprint
        } else { PlacedFootprint::from_words([bits >> 32, 0, 0, 0]) };
        CopyLocation { resource, kind, footprint }
    };
    let dst = location();
    let src = location();
    let upload_bytes = (words[1] & (1 << 33) != 0).then(|| {
        let bytes = words[next];
        next += 1;
        bytes
    });
    let readback = (words[1] & (1 << 34) != 0).then(|| {
        let layout = PreparedReadback {
            footprint: PlacedFootprint::from_words(words[next..next + 4].try_into().unwrap()),
            host_bytes: words[next + 4], title_bytes: words[next + 5],
            rows: words[next + 6..next + 9].try_into().unwrap(),
        };
        next += 9;
        layout
    });
    (PreparedTextureCopy { dst, src, upload_bytes, readback }, next)
}
#[allow(clippy::too_many_arguments)] // the method's own arguments
extern "system" fn copy_texture_region_x(
    this: This,
    dst: *const CopyLocation,
    x: u32,
    y: u32,
    z: u32,
    src: *const CopyLocation,
    source_box: *const [u32; 6],
    _flags: u32,
) {
    copy_texture_region(this, dst, x, y, z, src, source_box);
}

fn note_native_indirect(ran: bool) {
    if !ran {
        super::INDIRECT.fetch_add(1, Relaxed);
    }
    NATIVE_INDIRECT_DRAWS[usize::from(!ran)].fetch_add(1, Relaxed);
}

/// Keep the port's generic path available for comparing the same title calls.
fn native_single_graphics() -> bool {
    #[cfg(feature = "diagnostics")]
    {
        static BIT: OnceLock<Option<u32>> = OnceLock::new();
        if let Some(bit) = *BIT.get_or_init(|| crate::ab::bit("VICTORY_NATIVE_SINGLE_GRAPHICS")) {
            return crate::ab::on(bit);
        }
    }
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_NATIVE_SINGLE_GRAPHICS"))
}

fn prepared_graphics_signatures() -> bool {
    #[cfg(feature = "diagnostics")]
    {
        static BIT: OnceLock<Option<u32>> = OnceLock::new();
        if let Some(bit) = *BIT.get_or_init(|| crate::ab::bit("VICTORY_PREPARED_INDIRECT")) {
            return crate::ab::on(bit);
        }
    }
    true
}

/// Makes the calls of a stream on `list`: how many, and whether the last one
/// closed it. Once `left` says so only what must not be lost is done.
#[cfg_attr(test, allow(dead_code))] // (the tests translate with `tests::translate`)
fn translate(list: This, stream: &[u64], recording: &Recording, left: impl Fn() -> bool) -> (u64, bool) {
    static TIMING: OnceLock<bool> = OnceLock::new();
    let mut timing = (*TIMING.get_or_init(|| crate::switch::on("VICTORY_TRANSLATE_TIMING")))
        .then(|| PlaybackTiming([[0; 3]; PLAYBACK_OPS]));
    let (mut i, mut calls, mut closed) = (0, 0, false);
    let mut prepared_draws = 0;
    let mut compute_tables = [0, 0];
    let mut constant_bindings = [0, 0];
    let mut prepared_single = [0, 0, 0];
    let mut skip = left();
    let single_graphics = native_single_graphics();
    while i < stream.len() {
        let header = stream[i];
        let (op, len) = (header & 0xffff, (header >> 16) as u32 as usize);
        let _operation = timing.as_mut().map(|timing| PlaybackOp {
            totals: &mut timing.0[op as usize], began: std::time::Instant::now(),
        });
        let w = &stream[i + 1..i + 1 + len];
        i += 1 + len;
        let count = if matches!(op, PACKED_COMPUTE_CONSTANTS | PACKED_GRAPHICS_CONSTANTS) {
            header >> 48
        } else if matches!(op, NATIVE_GRAPHICS_TABLES | NATIVE_COMPUTE_TABLES) {
            (len / 2) as u64
        } else {
            1
        };
        if calls / 64 != (calls + count) / 64 {
            skip = left();
        }
        calls += count;
        if op == UPLOAD {
            // SAFETY: made by `allocate_upload`, named once.
            let block = *unsafe { Box::from_raw(w[0] as *mut Upload) };
            // SAFETY: a list of ours.
            let uploads = unsafe { &(*list.cast::<List>()).uploads };
            held(uploads).push(block);
            continue;
        }
        if op == EXTERNAL {
            // SAFETY: made by `put_external`, named once.
            let work = *unsafe { Box::from_raw(w[0] as *mut super::External) };
            // (A recording let go of drops it unrun.)
            if !skip {
                super::run_external(list, work);
            }
            continue;
        }
        if skip && op != CLOSE && op != RESET {
            continue;
        }
        if run_plain(op, list, w) {
            continue;
        }
        let n = w.first().map_or(0, |&n| n as usize);
        match op {
            NATIVE_INDIRECT_DRAW | PREPARED_INDIRECT_DRAW | PREPARED_PADDED_DRAW => {
                super::count_draw();
                let (layout, address) = (w[0], w[1]);
                let prepared = match op {
                    PREPARED_INDIRECT_DRAW => {
                        // SAFETY: this opcode stores a process-wide Windows signature.
                        Some(NativeSignature::Common(unsafe { &*(layout as *const NativeIndirectSignature) }))
                    }
                    PREPARED_PADDED_DRAW => Some(recording.padded_indirect(layout as usize)),
                    _ => None,
                };
                let (kind, stride) = prepared.as_ref().map_or((layout as u32, (layout >> 32) as u32), |p| (p.layout.kind, p.layout.stride));
                let had_prepared = prepared.is_some();
                let mut ran = false;
                super::with_state_on(super::host_list_held(list), list, |host, state| {
                    ran = if single_graphics || had_prepared {
                        state.execute_single_graphics_record(host, kind, stride, address, prepared)
                    } else {
                        state.execute_indirect(host, (kind, stride, 1), address, None, None)
                    };
                });
                note_native_indirect(ran);
                prepared_draws += u64::from(ran && had_prepared);
            }
            PREPARED_SINGLE_INDIRECT | PREPARED_PADDED_INDIRECT => {
                super::count_draw();
                let prepared = if op == PREPARED_SINGLE_INDIRECT {
                    // SAFETY: this opcode stores a process-wide Windows signature.
                    NativeSignature::Common(unsafe { &*(w[0] as *const NativeIndirectSignature) })
                } else {
                    recording.padded_indirect(w[0] as usize)
                };
                let compute = prepared.layout.kind == 2;
                let mut ran = false;
                super::with_state_on(super::host_list_held(list), list, |host, state| {
                    ran = state.execute_prepared_record(host, w[1], prepared);
                });
                if ran {
                    prepared_single[usize::from(compute)] += 1;
                } else {
                    super::INDIRECT.fetch_add(1, Relaxed);
                    prepared_single[2] += 1;
                }
            }
            NATIVE_GRAPHICS_TABLES => {
                super::with_binding(list, |state| state.set_tables(false, w));
                NATIVE_TABLES[0].fetch_add(count, Relaxed);
                NATIVE_TABLES[1].fetch_add(1, Relaxed);
            }
            NATIVE_COMPUTE_TABLES => {
                super::with_binding(list, |state| state.set_tables(true, w));
                compute_tables[0] += count;
                compute_tables[1] += 1;
            }
            PACKED_COMPUTE_CONSTANTS | PACKED_GRAPHICS_CONSTANTS => {
                super::with_binding(list, |state| state.set_constant_bindings(op == PACKED_COMPUTE_CONSTANTS, w));
                constant_bindings[0] += count;
                constant_bindings[1] += 1;
            }
            RESET => {
                // (Only whether there is an allocator is looked at.)
                let allocator: This = std::ptr::NonNull::<u64>::dangling().as_ptr().cast_const().cast();
                super::reset(list, allocator, w[0] as This);
            }
            CLOSE => {
                super::close(list);
                closed = true;
            }
            BARRIER => {
                super::prepared_barriers(list, w.chunks_exact(3).map(Barrier::from_words));
            }
            BARRIER_GROUPS => {
                if w.len() == 2 {
                    super::emit_enhanced_group_wait(list, [w[0], w[1]]);
                } else {
                    super::emit_group_wait(list, w);
                }
                if w.is_empty() {
                    // Consecutive global barriers have no intervening work.
                    let before = i;
                    while stream.get(i) == Some(&BARRIER_GROUPS) { i += 1; }
                    let repeats = (i - before) as u64;
                    if calls / 64 != (calls + repeats) / 64 { skip = left(); }
                    calls += repeats;
                }
            }
            VIEWPORTS => state::viewports(list, n as u32, at(w, 1, n)),
            SCISSORS => state::scissors(list, n as u32, at(w, 1, n)),
            BLEND_FACTOR => state::blend_factor(list, at(w, 1, n)),
            HEAPS => super::with_binding(list, |state| state.set_heap_bindings([w[0] as usize, w[1] as usize])),
            INDEX_BUFFER => {
                // SAFETY: the recorder emits an initialized view or no words.
                let view = unsafe { at::<IndexView>(w, 0, w.len()).as_ref() };
                super::with_binding(list, |state| state.set_index_buffer(view));
            }
            VERTEX_BUFFERS => {
                let (start, count) = (w[0] as u32, (w[0] >> 32) as u32);
                super::with_binding(list, |state| {
                    if w.len() == 1 {
                        state.clear_vertex_buffers(start, count);
                    } else {
                        // SAFETY: the recorder copied count aligned views.
                        let views = unsafe { std::slice::from_raw_parts(at_or::<VertexView>(w, 1), count as usize) };
                        state.set_vertex_buffers(start, views);
                    }
                });
            }
            COPY_BUFFER => super::prepared_buffer_copy(list, [w[0], w[1], w[2]]),
            TARGETS => {
                // SAFETY: only the recorder's initialized RtvRecord slots
                // are marked present. Each record is aligned in the stream.
                let view = |k| unsafe { at_or::<RtvRecord>(w, 3 + k * RECORD).read() };
                let records = (0..n).map(|k| (w[1] >> k & 1 != 0).then(|| view(k)));
                let depth = (w[2] != 0).then(|| view(n));
                super::with_state(list, |list, state| state.set_targets(list, records, depth));
            }
            CLEAR_RTV => {
                if let Some(list) = super::host_list(list) {
                    // SAFETY: the recorder provided one view and four floats.
                    let view = unsafe { at_or::<RtvRecord>(w, 1).read() };
                    let color = unsafe { &*at_or::<[f32; 4]>(w, 1 + RECORD) };
                    super::prepared_clear_rtv(list, view, color, super::clear_rects(at(w, 1 + RECORD + 2, n), n as u32));
                }
            }
            CLEAR_DSV => {
                if let Some(list) = super::host_list(list) {
                    use windows::Win32::Graphics::Direct3D12::D3D12_CLEAR_FLAGS;
                    // SAFETY: the recorder provided a depth view.
                    let view = unsafe { at_or::<RtvRecord>(w, 3).read() };
                    super::prepared_clear_dsv(list, view, D3D12_CLEAR_FLAGS(w[1] as i32), Word::unword(w[2]),
                        (w[1] >> 32) as u8, super::clear_rects(at(w, 3 + RECORD, n), n as u32));
                }
            }
            COPY_TEXTURE => {
                let (copy, region) = texture_copy_from_words(w);
                let boxed = (w[1] >> 32 & 1) as usize;
                super::copy_prepared_texture_region(list, [w[0] as u32, (w[0] >> 32) as u32, w[1] as u32],
                    copy, at(w, region, boxed));
            }
            _ => {}
        }
    }
    if prepared_draws != 0 {
        PREPARED_INDIRECT_DRAWS.fetch_add(prepared_draws, Relaxed);
    }
    if compute_tables[1] != 0 {
        NATIVE_COMPUTE_BINDINGS[0].fetch_add(compute_tables[0], Relaxed);
        NATIVE_COMPUTE_BINDINGS[1].fetch_add(compute_tables[1], Relaxed);
    }
    if constant_bindings[1] != 0 {
        PACKED_CONSTANT_BINDINGS[0].fetch_add(constant_bindings[0], Relaxed);
        PACKED_CONSTANT_BINDINGS[1].fetch_add(constant_bindings[1], Relaxed);
    }
    for (total, count) in PREPARED_SINGLE.iter().zip(prepared_single) {
        if count != 0 {
            total.fetch_add(count, Relaxed);
        }
    }
    (calls, closed)
}

/// The table of a list whose calls are written down: that of the others with
/// the methods that record replaced (slots as in [`super::METHODS`]).
pub(super) const fn table(newer: bool) -> [*const (); 160] {
    let mut f = super::list_table(newer);
    let mut i = 0;
    while i < MINE.len() {
        let (slot, method) = MINE[i];
        f[if newer { newer_slot(slot) } else { slot }] = method;
        i += 1;
    }
    if newer {
        f[146] = barrier_groups as *const ();
        f[148] = allocate_upload as *const ();
    }
    f
}

const MINE: [(usize, *const ()); 50] = [
    (9, list_close as *const ()),
    (10, list_reset as *const ()),
    (12, draw as *const ()),
    (13, draw_indexed as *const ()),
    (14, dispatch as *const ()),
    (15, copy_buffer_region as *const ()),
    (16, copy_texture_region as *const ()),
    (17, copy_resource as *const ()),
    (19, resolve as *const ()),
    (20, topology as *const ()),
    (21, viewports as *const ()),
    (22, scissors as *const ()),
    (23, blend_factor as *const ()),
    (24, stencil_ref as *const ()),
    (25, set_pipeline as *const ()),
    (26, barrier as *const ()),
    (30, resolve_queries as *const ()),
    (32, heaps as *const ()),
    (35, compute_table as *const ()),
    (36, graphics_table as *const ()),
    (37, compute_constant as *const ()),
    (38, graphics_constant as *const ()),
    (39, compute_constants as *const ()),
    (40, graphics_constants as *const ()),
    (41, compute_view as *const ()),
    (42, graphics_view as *const ()),
    (43, compute_view as *const ()),
    (44, graphics_view as *const ()),
    (45, compute_view as *const ()),
    (46, graphics_view as *const ()),
    (47, index_buffer as *const ()),
    (48, vertex_buffers as *const ()),
    (50, targets as *const ()),
    (51, clear_dsv as *const ()),
    (52, clear_rtv as *const ()),
    (59, execute_indirect as *const ()),
    (60, copy_memory as *const ()),
    (68, depth_bounds as *const ()),
    (69, write32 as *const ()),
    (70, write64 as *const ()),
    (71, wait_value as *const ()),
    (72, wait_value64 as *const ()),
    (78, dispatch_x as *const ()),
    (83, copy_texture_region_x as *const ()),
    (84, copy_resource_x as *const ()),
    (98, dispatch_mesh_x as *const ()),
    (127, dispatch_mesh as *const ()),
    (129, sync as *const ()),
    (130, sync as *const ()),
    (137, list_reset_x as *const ()),
];

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    /// The pipeline the tests take for one of the bake's.
    pub(super) const BAKE: This = 0x1000 as This;

    /// What the tests' translation saw: the value of each `TOPOLOGY` call,
    /// and whether the title's thread translated it.
    static LOG: Mutex<Vec<(u64, bool)>> = Mutex::new(Vec::new());
    thread_local! { static TITLE: Cell<bool> = const { Cell::new(false) }; }

    /// [`super::translate`] in the tests: no list is made, the calls are
    /// written into [`LOG`].
    pub(super) fn translate(_list: This, stream: &[u64]) -> (u64, bool) {
        let (mut i, mut calls, mut closed) = (0, 0, false);
        while i < stream.len() {
            let (op, len) = (stream[i] & 0xffff, (stream[i] >> 16) as u32 as usize);
            let w = &stream[i + 1..i + 1 + len];
            i += 1 + len;
            calls += 1;
            if op == CLOSE {
                closed = true;
            } else if op == Plain::TOPOLOGY as u64 {
                held(&LOG).push((w[0], TITLE.get()));
            }
        }
        (calls, closed)
    }

    /// A list that binds a pipeline of the bake is translated at the
    /// title's calls from there on, after what it and other lists handed
    /// over before, and written down again once it binds another; the
    /// other lists are not.
    #[test]
    fn a_bake_is_translated_at_the_call_after_what_came_before() {
        TITLE.set(true);
        let stop = Arc::new(AtomicBool::new(false));
        // A slow thread of ours.
        let worker = {
            let stop = stop.clone();
            std::thread::spawn(move || {
                loop {
                    let next = {
                        let ready = held(&READY);
                        let (mut ready, _) = WORK
                            .wait_timeout_while(ready, std::time::Duration::from_millis(10), |r| r.is_empty())
                            .unwrap_or_else(|e| e.into_inner());
                        ready.pop_front()
                    };
                    match next {
                        Some(r) => {
                            std::thread::sleep(std::time::Duration::from_millis(20));
                            r.run();
                        }
                        None if stop.load(Acquire) => break,
                        None => {}
                    }
                }
            })
        };
        let topology = Plain::TOPOLOGY as u64;
        let (mut a, mut b) = (Front::default(), Front::default());
        a.begin(0, std::ptr::null());
        b.begin(0, std::ptr::null());
        b.put(topology, &[1]);
        b.hand_over();
        a.put(topology, &[2]);
        assert!(held(&LOG).is_empty());
        a.bound(bakes(BAKE));
        {
            let mut log = held(&LOG).clone();
            log.sort();
            assert_eq!(log, [(1, false), (2, false)]);
        }
        a.put(topology, &[3]);
        assert_eq!(held(&LOG).last(), Some(&(3, true)));
        b.put(topology, &[4]);
        a.bound(bakes(std::ptr::null()));
        a.put(topology, &[5]);
        assert_eq!(held(&LOG).len(), 3);
        a.close();
        b.close();
        a.recording.as_ref().unwrap().wait();
        b.recording.as_ref().unwrap().wait();
        let log = held(&LOG).clone();
        assert_eq!(log.len(), 5);
        assert!(log[3..].contains(&(4, false)) && log[3..].contains(&(5, false)));
        stop.store(true, Release);
        worker.join().unwrap();
    }

    /// Every method of the tables that records is written down too: what is
    /// left in both tables alike records nothing.
    #[test]
    fn every_recording_method_is_written_down() {
        const NOTHING: [usize; 16] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 28, 29, 33, 34, 73, 99, 124];
        let mine: Vec<usize> = MINE.iter().map(|m| m.0).collect();
        for (slot, _) in METHODS.iter().chain(MORE_METHODS.iter()) {
            assert!(mine.contains(slot) != NOTHING.contains(slot), "slot {slot}");
        }
        for &slot in &mine {
            assert!(
                METHODS.iter().chain(MORE_METHODS.iter()).any(|m| m.0 == slot),
                "slot {slot} is written down and not there"
            );
        }
    }

    /// Arguments come out of a stream as they went in.
    #[test]
    fn a_stream_gives_back_what_was_written() {
        let mut f = Front::default();
        f.recording = Some(Arc::new(Recording::new(0)));
        record_plain!(DRAW_INDEXED, f, &[3, 1, 0, Word::word(-7i32), 5]);
        let viewport = [1.0f32, 2.0, 3.0, 4.0, 0.0, 1.0];
        f.put_with(VIEWPORTS, &[1], &[bytes_of(viewport.as_ptr(), 6)]);
        f.put_constant_array(PACKED_COMPUTE_CONSTANTS, 4, 2, &[7, 8, 9]);
        let s = std::mem::take(&mut f.words);
        assert_eq!((s[0] & 0xffff, s[0] >> 16), (Plain::DRAW_INDEXED as u64, 3));
        assert_eq!(&s[1..4], &[3 | 1 << 32, u64::from(-7i32 as u32) << 32, 5]);
        let w = &s[4..];
        assert_eq!((w[0] & 0xffff, w[0] >> 16, w[1]), (VIEWPORTS, 4, 1));
        // SAFETY: what was written just now.
        assert_eq!(unsafe { *at::<[f32; 6]>(&w[1..], 1, 1) }, viewport);
        let w = &w[5..];
        assert_eq!((w[0] & 0xffff, (w[0] >> 16) as u32, w[0] >> 48), (PACKED_COMPUTE_CONSTANTS, 4, 1));
        // SAFETY: as above.
        assert_eq!(unsafe { *at::<[u32; 3]>(&w[1..], 2, 3) }, [7, 8, 9]);
        assert!(at::<u32>(&w[1..], 2, 0).is_null());
    }

    #[test]
    fn scalar_constants_pack_values_without_crossing_pipeline_or_draw_boundaries() {
        let mut f = Front::default();
        f.recording = Some(Arc::new(Recording::new(0)));
        record_plain!(COMPUTE_CONSTANT, f, &[1u64, 7, 0]);
        record_plain!(COMPUTE_CONSTANT, f, &[1u64, u32::MAX as u64, 3]);
        record_plain!(GRAPHICS_CONSTANT, f, &[2u64, 9, 1]);
        f.put_native_table(NATIVE_GRAPHICS_TABLES, 3, 40);
        record_plain!(GRAPHICS_CONSTANT, f, &[2u64, 10, 1]);
        record_plain!(DRAW, f, &[3u64, 1, 0, 0]);
        record_plain!(GRAPHICS_CONSTANT, f, &[2u64, 11, 1]);
        assert_eq!(f.words, [
            PACKED_COMPUTE_CONSTANTS | 4 << 16 | 2 << 48, 1, 7, 1 | 3 << 32, u32::MAX as u64,
            PACKED_GRAPHICS_CONSTANTS | 2 << 16 | 1 << 48, 2 | 1 << 32, 9,
            NATIVE_GRAPHICS_TABLES | 2 << 16, 3, 40,
            PACKED_GRAPHICS_CONSTANTS | 2 << 16 | 1 << 48, 2 | 1 << 32, 10,
            Plain::DRAW as u64 | 2 << 16, 3 | 1 << 32, 0,
            PACKED_GRAPHICS_CONSTANTS | 2 << 16 | 1 << 48, 2 | 1 << 32, 11,
        ]);
        assert_ne!(PACKED_COMPUTE_CONSTANTS, PREPARED_SINGLE_INDIRECT);
        assert_ne!(PACKED_GRAPHICS_CONSTANTS, PREPARED_SINGLE_INDIRECT);
    }

    #[test]
    fn compute_table_batches_end_at_dispatches_and_graphics_bindings() {
        let mut f = Front::default();
        f.recording = Some(Arc::new(Recording::new(0)));
        f.put_native_table(NATIVE_COMPUTE_TABLES, 1, 10);
        f.put_native_table(NATIVE_COMPUTE_TABLES, 2, 20);
        f.put_native_table(NATIVE_COMPUTE_TABLES, 1, 11);
        f.put_native_table(NATIVE_GRAPHICS_TABLES, 1, 30);
        f.put_native_table(NATIVE_COMPUTE_TABLES, 1, 40);
        record_plain!(DISPATCH, f, &[3u64, 2, 1]);
        f.put_native_table(NATIVE_COMPUTE_TABLES, 1, 50);
        assert_eq!(f.words, [
            NATIVE_COMPUTE_TABLES | 4 << 16, 1, 11, 2, 20,
            NATIVE_GRAPHICS_TABLES | 2 << 16, 1, 30,
            NATIVE_COMPUTE_TABLES | 2 << 16, 1, 40,
            Plain::DISPATCH as u64 | 2 << 16, 3 | 2 << 32, 1,
            NATIVE_COMPUTE_TABLES | 2 << 16, 1, 50,
        ]);
        assert_eq!(f.overwritten_bindings, 1);
    }

    /// Work of ours written down in a stream is taken out of it once: run
    /// on the list the stream is translated on, or dropped unrun when the
    /// recording was let go of (or there is no host list).
    #[test]
    fn external_work_is_taken_out_once() {
        use std::sync::atomic::AtomicUsize;
        struct Counted(Arc<AtomicUsize>);
        impl Drop for Counted {
            fn drop(&mut self) {
                self.0.fetch_add(1, Relaxed);
            }
        }
        let dropped = Arc::new(AtomicUsize::new(0));
        let ran = Arc::new(AtomicUsize::new(0));
        let make = || -> super::super::External {
            let guard = Counted(dropped.clone());
            let ran = ran.clone();
            Box::new(move |_| {
                let _kept = &guard;
                ran.fetch_add(1, Relaxed);
                true
            })
        };
        let mut f = Front::default();
        f.recording = Some(Arc::new(Recording::new(0)));
        f.put(EXTERNAL, &[Box::into_raw(Box::new(make())) as u64]);
        f.put(Plain::TOPOLOGY as u64, &[4]);
        f.put(EXTERNAL, &[Box::into_raw(Box::new(make())) as u64]);
        let s = std::mem::take(&mut f.words);
        let (calls, closed) = super::translate(std::ptr::null(), &s, f.recording.as_deref().unwrap(), || true);
        assert_eq!((calls, closed), (3, false));
        assert_eq!((ran.load(Relaxed), dropped.load(Relaxed)), (0, 2));
        // Not let go of, but without a host list behind it: dropped unrun.
        f.put(EXTERNAL, &[Box::into_raw(Box::new(make())) as u64]);
        let s = std::mem::take(&mut f.words);
        assert_eq!(super::translate(std::ptr::null(), &s, f.recording.as_deref().unwrap(), || false), (1, false));
        assert_eq!((ran.load(Relaxed), dropped.load(Relaxed)), (0, 3));
        f.recording = None;
    }

    /// A view's record is the one at the call, also if its slot is written
    /// again right after.
    #[test]
    fn a_target_is_the_one_at_the_call() {
        let mut slot = [u64::from(u32::from_le_bytes(*b"vRTV")), 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
        let kept = record(crate::descriptor::rtv_record(slot.as_ptr() as u64));
        slot[1] = 99;
        assert_eq!(slot[1], 99);
        assert_eq!(kept[1], 2);
        assert_eq!(record(None), [0; RECORD]);
    }
}

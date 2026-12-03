//! Host pipelines are made by workers, not by the title thread that first
//! records a draw with them. Translating a shader and the host driver's
//! compile take from milliseconds to seconds each (structurisation of the
//! biggest compute programs ~0.4 s, some driver compiles 3.4 s), and
//! the title's first world frame wants over 1,200 new pipelines: made
//! on its recording threads, that frame took more than 30 s and the
//! title's GPU watchdog ended the run (decision 0007, "Pipelines made off
//! the title's threads").
//!
//! A first use queues the pipeline and waits for it within a budget per
//! frame, so the cheap ones (menus, one-off passes such as a colour-grading
//! bake) are there at once as before; past the budget a draw or dispatch
//! whose pipeline is not ready is dropped, as an untranslated one is.
//!
//! The default budget is half a second per title frame. A pass the title
//! runs only once and whose pipeline takes longer is lost. Passes over the
//! screen (no vertex input, no depth) have workers and a longer budget of
//! their own ([`screen_budget`]): the title fills its lighting tables with
//! such draws once, at the world's first frame, and behind a world's worth of
//! pipelines they were dropped; that run had no lamps and no diffuse light to
//! its end (run textures-d2, the first after a new translation; Belobug
//! 18e57db8 found the same).

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::time::{Duration, Instant};

use super::Shader;
use super::host::{GraphicsState, HostPipeline};

/// What a host pipeline is made from, and the host pipeline once made.
pub(crate) struct Pending {
    shaders: Vec<Arc<Shader>>,
    graphics: Mutex<Option<Box<GraphicsState>>>,
    queue_state: AtomicU8,
    /// The ordered entry to remove when a real draw promotes this pipeline.
    early_queue: OnceLock<(u64, bool)>,
    /// Taken by a worker from [`Queue::slow`].
    was_slow: AtomicBool,
    was_speculative: AtomicBool,
    made: OnceLock<Option<Arc<HostPipeline>>>,
    wait_lock: Mutex<()>,
    done: Condvar,
    /// What identifies it across runs (shader containers and state), and
    /// whether a draw or dispatch has requested it yet.
    key: String,
    first_use_rank: u32,
    previously_requested: bool,
    legacy_slow: bool,
    queued_at: OnceLock<Instant>,
    used: AtomicBool,
    title_seen: AtomicBool,
    /// A pass over the screen ([`GraphicsState::screen_pass`]) or a confirmed
    /// opening-scene / bake producer that must never sit behind cold RT shaders.
    screen: bool,
    /// Confirmed first-scene / bake producer prepared early even on a cold cache.
    scene_input: bool,
    /// Why this pipeline is intentionally skipped (e.g. RT resolve without BVH).
    left_out: Option<&'static str>,
}

// Only startup preparation inserts entries. Title creation takes ownership
// of each prepared pipeline while equivalent live requests can still share it.
static STARTUP_HITS: AtomicU64 = AtomicU64::new(0);
static LIVE_HITS: AtomicU64 = AtomicU64::new(0);
static SPECULATIVE_STARTED: AtomicU64 = AtomicU64::new(0);
static SPECULATIVE_READY_ON_USE: AtomicU64 = AtomicU64::new(0);

pub(super) fn startup_hits() -> u64 { STARTUP_HITS.load(Ordering::Relaxed) }
pub(super) fn live_hits() -> u64 { LIVE_HITS.load(Ordering::Relaxed) }

const LIVE_LIMIT: usize = 32 * 1024;

#[derive(Default)]
struct LivePipelines {
    entries: std::collections::HashMap<[u8; 32], std::sync::Weak<Pending>>,
    last_trim: Option<u64>,
}

static LIVES: OnceLock<Mutex<LivePipelines>> = OnceLock::new();

fn live_pipelines() -> std::sync::MutexGuard<'static, LivePipelines> {
    LIVES.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner())
}

struct StartupPipeline {
    ready: std::sync::Weak<HostPipeline>,
    unclaimed: Option<Arc<HostPipeline>>,
}

static STARTUP: OnceLock<Mutex<std::collections::HashMap<[u8; 32], StartupPipeline>>> = OnceLock::new();

fn startup_pipeline(identity: &[u8; 32], claim: bool) -> Option<Arc<HostPipeline>> {
    let mut cache = STARTUP.get()?.lock().unwrap_or_else(|e| e.into_inner());
    let entry = cache.get_mut(identity)?;
    if claim && let Some(ready) = entry.unclaimed.take() {
        return Some(ready);
    }
    entry.ready.upgrade()
}

pub(super) fn trim_startup() {
    if let Some(live) = LIVES.get() && let Ok(mut live) = live.try_lock() {
        live.entries.retain(|_, pending| pending.strong_count() != 0);
        if live.entries.capacity() > live.entries.len().saturating_mul(2).max(128) {
            live.entries.shrink_to_fit();
        }
    }
    let Some(cache) = STARTUP.get() else { return };
    let dropped: Vec<_> = {
        let Ok(mut cache) = cache.try_lock() else { return };
        let unused: Vec<_> = cache.extract_if(|_, entry| entry.unclaimed.is_some() || entry.ready.strong_count() == 0)
            .map(|(_, entry)| entry).collect();
        if !unused.is_empty() { cache.shrink_to_fit(); }
        unused
    };
    let unclaimed = dropped.iter().filter(|entry| entry.unclaimed.is_some()).count();
    drop(dropped);
    if unclaimed != 0 {
        tracing::info!(unclaimed, "startup pipeline ownership released under memory pressure");
    }
}

pub(super) fn preload(shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>, identity: [u8; 32]) -> bool {
    let pending = Pending::shared(shaders, graphics, identity, false);
    if pending.left_out.is_some() { return false; }
    if startup_pipeline(&identity, false).is_some() { return true; }
    pending.make();
    let Some(Some(ready)) = pending.made.get() else { return false };
    let retired = {
        let mut startup = STARTUP.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner());
        let unclaimed = (!pending.title_seen.load(Ordering::Acquire)).then(|| ready.clone());
        startup.insert(identity, StartupPipeline { ready: Arc::downgrade(ready), unclaimed })
    };
    drop(retired);
    true
}

pub(super) fn pipeline_identity(shaders: &[Arc<Shader>], graphics: Option<&GraphicsState>) -> [u8; 32] {
    pipeline_components_identity(shaders.iter().map(|shader| (shader.stage, &shader.archive_hash)), graphics)
}

pub(super) fn pipeline_components_identity<'stage, 'container>(
    shaders: impl ExactSizeIterator<Item = (&'stage str, &'container [u8; 32])>, graphics: Option<&GraphicsState>,
) -> [u8; 32] {
    let mut hash = blake3::Hasher::new();
    hash.update(b"OceanDrive live startup pipeline v1\0");
    hash.update(&(shaders.len() as u64).to_le_bytes());
    for (stage, container) in shaders {
        hash.update(&[stage.len() as u8]);
        hash.update(stage.as_bytes());
        hash.update(container);
    }
    hash.update(&[u8::from(graphics.is_some())]);
    if let Some(graphics) = graphics { graphics.hash_into(&mut hash); }
    *hash.finalize().as_bytes()
}

pub(super) fn legacy_key(shaders: &[Arc<Shader>], graphics: Option<&GraphicsState>) -> String {
    let mut key = blake3::Hasher::new();
    for shader in shaders {
        key.update(shader.stage.as_bytes());
        key.update(shader.hash.as_bytes());
    }
    if let Some(graphics) = graphics { key.update(graphics.describe().as_bytes()); }
    key.finalize().to_hex()[..32].to_owned()
}

fn named(shaders: &[Arc<Shader>], hint: usize) -> bool {
    let name: &[u8] = [b"CS_RaytracingResolve".as_slice(), b"CS_ScreenProbes_ActivateRays".as_slice()][hint];
    shaders
        .iter()
        .any(|s| s.stage == "compute" && *s.name_hints[hint].get_or_init(|| {
            s.with_container(|container| container.windows(name.len()).any(|window| window == name)).unwrap_or(false)
        }))
}

/// Shader hashes whose pipelines are left out in every build
/// (`VICTORY_LEAVE_OUT=<16 hex digits>[,..]`; `VICTORY_SKIP_PIPELINES` does
/// the same in diagnostics builds only). The decal heap's
/// `CS_DefragHeap_ComputeRelocations` (02384a60fda6f2d0), translatable for
/// 32-lane hosts through host waves that meet by spinning, took 11.85 ms of
/// the card a frame in the first gameplay area (timing run, 2026-11-26).
fn leave_out() -> &'static [String] {
    static HASHES: OnceLock<Vec<String>> = OnceLock::new();
    HASHES.get_or_init(|| {
        std::env::var("VICTORY_LEAVE_OUT")
            .unwrap_or_default()
            .split(',')
            .map(|h| h.trim().to_ascii_lowercase())
            .filter(|h| h.len() == 16 && h.bytes().all(|b| b.is_ascii_hexdigit()))
            .collect()
    })
}

fn left_out(shaders: &[Arc<Shader>]) -> Option<&'static str> {
    if !leave_out().is_empty() && shaders.iter().any(|s| leave_out().contains(&s.hash)) {
        return Some("named in VICTORY_LEAVE_OUT, left out");
    }
    static SKIP_RT_RESOLVE: OnceLock<bool> = OnceLock::new();
    let skip_rt = *SKIP_RT_RESOLVE.get_or_init(|| {
        let builder = std::env::var_os("VICTORY_BVH_BUILDER").is_some_and(|v| v == "1");
        if builder {
            return false;
        }
        // Without BVH, ~1,000 CS_RaytracingResolve shaders shade no hits while
        // clogging the cold compiler queue; skip unless VICTORY_RT_RESOLVE=1.
        std::env::var_os("VICTORY_RT_RESOLVE").is_none_or(|v| v == "0")
    });
    if skip_rt && named(shaders, 0) {
        return Some("shades ray-tracing hits without BVH, left out");
    }
    // The screen probes' ray activation runs without the structure builder
    // too: left out, the probes kept stale values and surfaces lit mostly by
    // them took a magenta or violet cast (papers on a wall, irises), at no
    // frame-rate gain (bisected and measured by a tester, issue #2 of the
    // public repository, 2026-11-27). `VICTORY_ACTIVATE_RAYS=0`: left out,
    // as before.
    static SKIP_ACTIVATE_RAYS: OnceLock<bool> = OnceLock::new();
    let skip_activate =
        *SKIP_ACTIVATE_RAYS.get_or_init(|| std::env::var_os("VICTORY_ACTIVATE_RAYS").is_some_and(|v| v == "0"));
    if skip_activate && named(shaders, 1) {
        return Some("ray activation shader without BVH, left out");
    }
    None
}

/// Confirmed first-scene producers. Prepare these at creation even on a cold
/// launch so cutscene lighting, tiling, and bakes never miss their first frame.
fn scene_input(shaders: &[Arc<Shader>]) -> bool {
    shaders.iter().any(|s| {
        matches!(
            s.hash.as_str(),
            "970c4fbb3b017c0e"
                | "068c90badc86f1fd"
                | "e4a7e088c7780ce8"
                | "ebe4e53f031f5249"
                | "2cc4c197ee29e291"
                | "369cbe906ea72764"
        ) || crate::draw::BAKE_PIXEL_SHADERS.contains(&s.hash.as_str())
    })
}

// SAFETY: D3D12 objects are free-threaded; the graphics state (whose input
// elements point into its own names) is only read after creation.
unsafe impl Send for Pending {}
// SAFETY: as above.
unsafe impl Sync for Pending {}

impl Pending {
    pub(super) fn shaders(&self) -> &[Arc<Shader>] {
        &self.shaders
    }

    pub(super) fn create(shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>) -> Arc<Self> {
        let identity = pipeline_identity(&shaders, graphics.as_deref());
        super::known::note(*identity.first_chunk().unwrap(), &shaders, graphics.as_deref());
        Self::shared(shaders, graphics, identity, true)
    }

    fn shared(
        shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>, identity: [u8; 32], title: bool,
    ) -> Arc<Self> {
        let active = live_pipelines().entries.get(&identity).and_then(std::sync::Weak::upgrade);
        if let Some(active) = active {
            if title { active.claim_preloaded(&identity); }
            LIVE_HITS.fetch_add(1, Ordering::Relaxed);
            return active;
        }
        let mut pending = Self::plan(shaders, graphics, identity);
        let mut live = live_pipelines();
        if let Some(active) = live.entries.get(&identity).and_then(std::sync::Weak::upgrade) {
            drop(live);
            if title { active.claim_preloaded(&identity); }
            LIVE_HITS.fetch_add(1, Ordering::Relaxed);
            return active;
        }
        pending.title_seen.store(title, Ordering::Release);
        let retired = if let Some(prepared) = startup_pipeline(&identity, title) {
            let _ = pending.made.set(Some(prepared));
            if title { STARTUP_HITS.fetch_add(1, Ordering::Relaxed); }
            pending.graphics.get_mut().unwrap_or_else(|e| e.into_inner()).take()
        } else { None };
        let pending = Arc::new(pending);
        if live.entries.len() >= LIVE_LIMIT
            && live.last_trim.is_none_or(|at| crate::host::long_ago(at, 1000, 0))
        {
            live.last_trim = Some(crate::host::moment());
            live.entries.retain(|_, pending| pending.strong_count() != 0);
        }
        if live.entries.len() < LIVE_LIMIT {
            live.entries.insert(identity, Arc::downgrade(&pending));
        }
        drop(live);
        drop(retired);
        pending
    }

    fn claim_preloaded(&self, identity: &[u8; 32]) {
        if self.title_seen.load(Ordering::Acquire) || self.title_seen.swap(true, Ordering::AcqRel) {
            return;
        }
        if startup_pipeline(identity, true).is_some() {
            STARTUP_HITS.fetch_add(1, Ordering::Relaxed);
        }
    }

    #[cfg(test)]
    fn new(shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>) -> Pending {
        let identity = pipeline_identity(&shaders, graphics.as_deref());
        Self::plan(shaders, graphics, identity)
    }

    #[cfg(test)]
    fn startup_identity(&self) -> [u8; 32] {
        self.with_graphics(|graphics| pipeline_identity(&self.shaders, graphics))
    }

    #[cfg(test)]
    pub(super) fn with_graphics<T>(&self, inspect: impl FnOnce(Option<&GraphicsState>) -> T) -> T {
        let graphics = self.graphics.lock().unwrap_or_else(|e| e.into_inner());
        inspect(graphics.as_deref())
    }

    fn plan(shaders: Vec<Arc<Shader>>, graphics: Option<Box<GraphicsState>>, identity: [u8; 32]) -> Pending {
        let scene_input = scene_input(&shaders);
        let screen = (graphics.as_ref().is_some_and(|g| g.screen_pass())
            && shaders.iter().all(|s| s.stage != "mesh"))
            || scene_input;
        let left_out = left_out(&shaders);
        let key = blake3::Hash::from_bytes(identity).to_hex()[..32].to_owned();
        let legacy = legacy_key(&shaders, graphics.as_deref());
        let (previously_requested, first_use_rank) = super::library::first_use_priority(&key, &legacy);
        let legacy_slow = slow_limit() != usize::MAX && super::library::slow(&legacy);
        Pending {
            screen,
            scene_input,
            left_out,
            shaders,
            graphics: Mutex::new(if left_out.is_none() { graphics } else { None }),
            queue_state: AtomicU8::new(NOT_QUEUED),
            early_queue: OnceLock::new(),
            was_slow: AtomicBool::new(false),
            was_speculative: AtomicBool::new(false),
            made: OnceLock::new(),
            wait_lock: Mutex::new(()),
            done: Condvar::new(),
            key,
            first_use_rank,
            previously_requested,
            legacy_slow,
            queued_at: OnceLock::new(),
            used: AtomicBool::new(false),
            title_seen: AtomicBool::new(false),
        }
    }

    #[cfg(test)]
    pub(super) fn key(&self) -> &str {
        &self.key
    }

    fn make(&self) {
        self.made.get_or_init(|| {
            let began = Instant::now();
            let graphics = self.graphics.lock().unwrap_or_else(|e| e.into_inner()).take();
            let made = HostPipeline::new(&self.shaders, graphics.as_deref()).map(Arc::new);
            super::library::note_time(&self.key, began.elapsed().as_millis() as u64);
            if first_use_timing() {
                tracing::info!(key = %self.key, rank = self.first_use_rank,
                    queue_ms = self.queued_at.get().map_or(0.0, |at| began.saturating_duration_since(*at).as_secs_f64() * 1e3),
                    build_ms = began.elapsed().as_secs_f64() * 1e3, frame = crate::frame::current(),
                    ready = made.is_some(), "pipeline first-use build");
            }
            made
        });
        let _held = self.wait_lock.lock().unwrap_or_else(|e| e.into_inner());
        self.done.notify_all();
    }
}

/// Why a pipeline has no host pipeline (diagnostics): left out on purpose
/// ([`left_out`]), its shaders that do not translate, else "refused" or
/// "being made"; `None` if it has one. (A pipeline left out is never made:
/// it was counted as "being made" in every frame, some 630 indirect
/// ray-tracing resolves a frame in gameplay, while no pipeline was queued.)
#[cfg(feature = "diagnostics")]
pub(crate) fn missing(p: &Pending) -> Option<String> {
    if let Some(why) = p.left_out {
        return Some(format!("left out on purpose: {why}"));
    }
    match p.made.get() {
        Some(Some(_)) => None,
        None => Some("being made".into()),
        Some(None) => {
            let failed: Vec<String> = p
                .shaders
                .iter()
                .filter(|s| matches!(s.translated.get(), Some(None)))
                .map(|s| format!("{} {}", s.stage, s.hash))
                .collect();
            Some(if failed.is_empty() {
                format!("refused {:?}", p.shaders)
            } else {
                failed.join(" + ")
            })
        }
    }
}

/// The hashes of the shaders `p` is made of.
pub(crate) fn hashes(p: &Pending) -> String {
    let hashes: Vec<&str> = p.shaders.iter().map(|s| s.hash.as_str()).collect();
    hashes.join("+")
}

/// Waiting allowed per title frame, over all threads.
fn wait_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let millis = std::env::var("VICTORY_PIPELINE_WAIT_MS")
            .ok()
            .and_then(|value| value.trim().parse::<u64>().ok())
            .unwrap_or(500);
        tracing::info!(millis, "host pipeline wait budget per frame");
        Duration::from_millis(millis)
    })
}

/// As [`wait_budget`], for passes over the screen (`VICTORY_SCREEN_WAIT_MS`,
/// 10 s; 0: like the others). Below the title's 30 s watchdog.
fn screen_budget() -> Duration {
    static BUDGET: OnceLock<Duration> = OnceLock::new();
    *BUDGET.get_or_init(|| {
        let millis = std::env::var("VICTORY_SCREEN_WAIT_MS").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(10_000);
        Duration::from_millis(millis)
    })
}

/// Whether passes over the screen go before the others.
fn screens_first() -> bool {
    !screen_budget().is_zero()
}

/// Pipelines queued and not made yet.
static WAITING: AtomicU64 = AtomicU64::new(0);

/// Draws and dispatches (direct and indirect) asked of a pipeline left out on
/// purpose ([`left_out`]), since the last [`take_left_out`].
static LEFT_OUT: AtomicU64 = AtomicU64::new(0);

/// See [`LEFT_OUT`] (for the frame line).
pub(crate) fn take_left_out() -> u64 {
    LEFT_OUT.swap(0, Ordering::Relaxed)
}

/// Pipelines queued and not made yet (for the frame line).
pub(crate) fn waiting() -> u64 {
    WAITING.load(Ordering::Relaxed)
}

/// The host pipeline if it is made (or is made within the frame's budget);
/// queues it on first use.
pub(crate) fn ready(p: &Arc<Pending>) -> Option<&HostPipeline> {
    if p.left_out.is_some() {
        LEFT_OUT.fetch_add(1, Ordering::Relaxed);
        return None;
    }
    // A still-pending pipeline was requested by the title too. Prewarm it
    // on the next launch, even if this run never got to use it.
    if !p.used.load(Ordering::Relaxed) && !p.used.swap(true, Ordering::Relaxed) {
        let ready_at_request = p.made.get().is_some_and(Option::is_some);
        super::library::note_used(&p.key);
        if ready_at_request && p.was_speculative.load(Ordering::Relaxed) {
            SPECULATIVE_READY_ON_USE.fetch_add(1, Ordering::Relaxed);
        }
        if first_use_timing() {
            tracing::info!(key = %p.key, rank = p.first_use_rank, frame = crate::frame::current(),
                ready = ready_at_request, "pipeline first request");
        }
    }
    if p.made.get().is_none() {
        start(p, REQUESTED);
        wait(p, crate::frame::current());
    }
    p.made.get()?.as_deref()
}

/// A recorded draw names this pipeline before playback reaches the command.
/// Without a worker, leave creation to playback and its usual miss policy.
pub(super) fn recorded_use(p: &Arc<Pending>) {
    if p.left_out.is_none() && p.made.get().is_none()
        && p.queue_state.load(Ordering::Relaxed) < REQUESTED && workers()
    {
        start(p, REQUESTED);
    }
}

/// Makes `p` on this thread if it is not made yet (waiting for a worker
/// that is making it); whether it has a host pipeline.
pub(crate) fn now(p: &Arc<Pending>) -> bool {
    if p.left_out.is_some() {
        return false;
    }
    p.make();
    p.made.get().is_some_and(|made| made.is_some())
}

/// At the title's creation of a pipeline: starts it at once if an earlier
/// run drew with it (during loading, so the world's first frames find it),
/// or if it is a confirmed opening-scene / bake producer.
pub(crate) fn early(p: &Arc<Pending>) {
    if p.made.get().is_some() { return; }
    if p.left_out.is_some() {
        return;
    }
    if p.shaders.is_empty() { return; }
    if p.scene_input || p.previously_requested || super::library::wanted_early(&p.key) {
        super::library::EARLY.fetch_add(1, Ordering::Relaxed);
        start(p, if p.scene_input { REQUESTED } else { EARLY });
    } else if speculative_pipelines() && !crate::residency::pressured()
        && p.shaders.iter().all(|shader| shader.translated.get().is_some_and(Option::is_some))
    {
        // A new state combination can reuse the translated shader stages.
        // Keep this work below both requested and previously used pipelines.
        start(p, SPECULATIVE);
    }
}

fn speculative_pipelines() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_PIPELINE_SPECULATIVE"))
}

/// Whether the frame's budget is one for all threads together: a thread
/// that waits takes what is left of it and gives back what it did not
/// use. Counted only when a wait had ended, the budget was one per thread:
/// each of the title's five recording threads began its first wait of a
/// frame with nothing counted yet and waited the whole half second, 2.5 s
/// of waiting in every frame in which pipelines were being made (runs
/// 34-49: "2504 ms waiting for pipelines" in each such frame).
/// On by default; `VICTORY_PIPELINE_WAIT_SHARED=0` counts as before.
fn shared_budget() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_PIPELINE_WAIT_SHARED").is_none_or(|v| v != "0"))
}

fn reserve_wait(spent: &mut (Option<u64>, Duration), frame: u64, budget: Duration, shared: bool) -> Duration {
    if spent.0.is_some_and(|newer| newer > frame) { return Duration::ZERO; }
    if spent.0 != Some(frame) { *spent = (Some(frame), Duration::ZERO); }
    let left = budget.saturating_sub(spent.1);
    if shared { spent.1 += left; }
    left
}

/// Waits for `p` while frame `frame` has budget left.
fn wait(p: &Pending, frame: u64) {
    if p.made.get().is_some() { return; }
    let screen = p.screen && screens_first();
    let budget = if screen { screen_budget() } else { wait_budget() };
    if budget.is_zero() {
        return;
    }
    // The frame the budget belongs to, and what was waited of it (or is
    // taken by a thread waiting now); of the passes over the screen too.
    static SPENT: [Mutex<(Option<u64>, Duration)>; 2] = [const { Mutex::new((None, Duration::ZERO)) }; 2];
    let spent_of = &SPENT[usize::from(screen)];
    let shared = shared_budget();
    let left = {
        let mut spent = spent_of.lock().unwrap_or_else(|e| e.into_inner());
        reserve_wait(&mut spent, frame, budget, shared)
    };
    if left.is_zero() {
        return;
    }
    let started = Instant::now();
    let mut held = p.wait_lock.lock().unwrap_or_else(|e| e.into_inner());
    while p.made.get().is_none() {
        let rest = left.saturating_sub(started.elapsed());
        if rest.is_zero() {
            break;
        }
        held = p.done.wait_timeout(held, rest).unwrap_or_else(|e| e.into_inner()).0;
    }
    drop(held);
    let waited = started.elapsed().min(left);
    if screen && waited > Duration::from_millis(500) {
        tracing::info!(
            ms = waited.as_millis() as u64,
            made = p.made.get().is_some(),
            shaders = ?p.shaders,
            "a pass over the screen was waited for (VICTORY_SCREEN_WAIT_MS=0: dropped past half a second a frame)"
        );
    }
    {
        let mut spent = spent_of.lock().unwrap_or_else(|e| e.into_inner());
        // A frame that began meanwhile has its own budget.
        if spent.0 == Some(frame) {
            if shared {
                spent.1 = spent.1.saturating_sub(left - waited);
            } else {
                spent.1 += waited;
            }
        }
    }
    #[cfg(feature = "diagnostics")]
    crate::copystat::add(
        crate::copystat::C::PipelineWaitUs,
        started.elapsed().as_micros() as u64,
    );
}

const NOT_QUEUED: u8 = 0;
const SPECULATIVE: u8 = 1;
const EARLY: u8 = 2;
const REQUESTED: u8 = 3;
const MAKING: u8 = 4;
const SPECULATIVE_LIMIT: usize = 64;

/// How many workers may make pipelines at once that are known to take long
/// and that no draw has asked for: a quarter of them. On a fresh cache (a
/// change of the translator or the driver) the early list begins with
/// programs that take tens of seconds each: all 16 workers were in them
/// through the whole of the title's loading, 97 pipelines made in 20 s, and
/// the first minute and a half of the world ran at 0.5 to 1.6 s a frame,
/// dropping up to 2,900 draws a frame (run shaders-1).
/// `VICTORY_PIPELINE_SLOW=0`: in the order the title creates them, as before.
fn slow_limit() -> usize {
    static LIMIT: OnceLock<usize> = OnceLock::new();
    *LIMIT.get_or_init(|| {
        if std::env::var_os("VICTORY_PIPELINE_SLOW").is_some_and(|v| v == "0") {
            usize::MAX
        } else {
            (worker_count(None, std::thread::available_parallelism().map_or(2, |n| n.get())) / 4).max(1)
        }
    })
}

fn first_use_timing() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_PIPELINE_FIRST_USE_TIMING").is_some_and(|v| v == "1"))
}

struct Queue {
    /// Requested passes over the screen: before all others, and the only ones
    /// [`SCREEN_WORKERS`] take.
    screen: VecDeque<Arc<Pending>>,
    early: std::collections::BTreeMap<(u32, u64), Arc<Pending>>,
    /// Those of the early ones known to take long, and how many of them are
    /// being made ([`slow_limit`]).
    slow: std::collections::BTreeMap<(u32, u64), Arc<Pending>>,
    sequence: u64,
    slow_now: usize,
    requested: VecDeque<Arc<Pending>>,
    speculative: VecDeque<Weak<Pending>>,
    speculative_now: bool,
}

impl Queue {
    const fn new() -> Self {
        Self {
            screen: VecDeque::new(),
            early: std::collections::BTreeMap::new(),
            slow: std::collections::BTreeMap::new(),
            sequence: 0,
            slow_now: 0,
            requested: VecDeque::new(),
            speculative: VecDeque::new(),
            speculative_now: false,
        }
    }

    /// Queues an unrequested pipeline or promotes one queued at creation.
    /// Returns whether it is new to the queue, or `None` if nothing changed.
    fn push(&mut self, p: &Arc<Pending>, priority: u8) -> Option<bool> {
        self.push_as(p, priority, priority == EARLY && slow_limit() != usize::MAX
            && (p.legacy_slow || super::library::slow(&p.key)))
    }

    fn push_as(&mut self, p: &Arc<Pending>, priority: u8, slow: bool) -> Option<bool> {
        let prev = p.queue_state.load(Ordering::Relaxed);
        if prev >= priority {
            return None;
        }
        if priority == SPECULATIVE && self.speculative.len() == SPECULATIVE_LIMIT {
            self.speculative.retain(|queued| queued.strong_count() != 0);
            if self.speculative.len() == SPECULATIVE_LIMIT { return None; }
        }
        if prev == SPECULATIVE {
            self.speculative.retain(|queued| !std::ptr::eq(queued.as_ptr(), Arc::as_ptr(p)));
        }
        if prev == EARLY && let Some(&(sequence, slow)) = p.early_queue.get() {
            let order = (p.first_use_rank, sequence);
            if slow { self.slow.remove(&order); }
            else { self.early.remove(&order); }
        }
        p.queue_state.store(priority, Ordering::Relaxed);
        if prev == NOT_QUEUED && first_use_timing() { let _ = p.queued_at.set(Instant::now()); }
        if priority == REQUESTED && p.screen && screens_first() {
            self.screen.push_back(p.clone());
        } else if priority == REQUESTED {
            self.requested.push_back(p.clone());
        } else if priority == SPECULATIVE {
            self.speculative.push_back(Arc::downgrade(p));
        } else {
            let sequence = self.sequence;
            self.sequence += 1;
            let _ = p.early_queue.set((sequence, slow));
            let queue = if slow { &mut self.slow } else { &mut self.early };
            queue.insert((p.first_use_rank, sequence), p.clone());
        }
        Some(priority != SPECULATIVE && prev <= SPECULATIVE)
    }

    fn pop(&mut self, screens_only: bool, slow_limit: usize) -> Option<Arc<Pending>> {
        let mut p = self.screen.pop_front();
        if p.is_none() && !screens_only {
            p = self.requested.pop_front().or_else(|| self.early.pop_first().map(|(_, p)| p));
            if p.is_none() && self.slow_now < slow_limit {
                p = self.slow.pop_first().map(|(_, p)| p);
                if let Some(p) = &p {
                    p.was_slow.store(true, Ordering::Relaxed);
                    self.slow_now += 1;
                }
            }
            if p.is_none() && !self.speculative_now && !self.speculative.is_empty() && !crate::residency::pressured() {
                while let Some(candidate) = self.speculative.pop_front() {
                    let Some(candidate) = candidate.upgrade() else { continue };
                    candidate.was_speculative.store(true, Ordering::Relaxed);
                    self.speculative_now = true;
                    SPECULATIVE_STARTED.fetch_add(1, Ordering::Relaxed);
                    PEAK.fetch_max(WAITING.fetch_add(1, Ordering::Relaxed) + 1, Ordering::Relaxed);
                    p = Some(candidate);
                    break;
                }
            }
        }
        let p = p?;
        p.queue_state.store(MAKING, Ordering::Relaxed);
        Some(p)
    }
}

static QUEUE: Mutex<Queue> = Mutex::new(Queue::new());
static GENERAL_AVAILABLE: Condvar = Condvar::new();
static SCREEN_AVAILABLE: Condvar = Condvar::new();
static GENERAL_WORKERS: AtomicU64 = AtomicU64::new(0);

/// Start or promote work for a draw without waiting behind the entire early
/// list. Queue changes and worker claims happen under the same lock.
fn start(p: &Arc<Pending>, priority: u8) {
    if p.queue_state.load(Ordering::Relaxed) >= priority {
        return;
    }
    if !workers() {
        if priority != SPECULATIVE && p.queue_state.swap(MAKING, Ordering::Relaxed) == NOT_QUEUED {
            p.make();
        }
        return;
    }
    if priority == SPECULATIVE && GENERAL_WORKERS.load(Ordering::Relaxed) < 2 {
        return;
    }
    let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(new) = queue.push(p, priority) {
        if new {
            PEAK.fetch_max(WAITING.fetch_add(1, Ordering::Relaxed) + 1, Ordering::Relaxed);
        }
        GENERAL_AVAILABLE.notify_one();
        if priority == REQUESTED && p.screen && screens_first() {
            SCREEN_AVAILABLE.notify_one();
        }
    }
}

/// Workers that make passes over the screen alone, besides the others.
const SCREEN_WORKERS: usize = 2;

fn next(screens_only: bool) -> Arc<Pending> {
    let available = if screens_only { &SCREEN_AVAILABLE } else { &GENERAL_AVAILABLE };
    let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
    loop {
        if let Some(p) = queue.pop(screens_only, slow_limit()) {
            return p;
        }
        queue = available.wait(queue).unwrap_or_else(|e| e.into_inner());
    }
}

/// How many workers make pipelines: `asked` (`VICTORY_PIPELINE_WORKERS`, 1 to
/// 64), else two thirds of the logical processors, 2 to 16. They run below the
/// title's own threads, and a cold cache queues hundreds at once.
fn worker_count(asked: Option<usize>, processors: usize) -> usize {
    worker_count_for(asked, processors, false)
}

fn worker_count_for(asked: Option<usize>, processors: usize, limited_ram: bool) -> usize {
    match asked {
        Some(n) => n.clamp(1, 64),
        None if limited_ram => (processors * 3 / 4).clamp(2, 8),
        None => (processors * 2 / 3).clamp(2, 16),
    }
}

/// Starts the workers ([`worker_count`]) on first use.
fn workers() -> bool {
    static RUNNING: OnceLock<bool> = OnceLock::new();
    *RUNNING.get_or_init(|| {
        let mut running = false;
        let workers = worker_count_for(
            std::env::var("VICTORY_PIPELINE_WORKERS")
                .ok()
                .and_then(|v| v.trim().parse().ok()),
            std::thread::available_parallelism().map_or(2, |n| n.get()),
            crate::residency::limited_host_ram(),
        );
        tracing::info!(workers, "pipeline workers");
        let screens = if screens_first() { SCREEN_WORKERS } else { 0 };
        for i in 0..workers + screens {
            let screens_only = i >= workers;
            if screens_only && !running { break; }
            let spawned = std::thread::Builder::new()
                .name(format!("victory-pipelines-{i}"))
                .spawn(move || {
                    // Below the title's own threads (loading, recording),
                    // and the streaming one, which is below normal itself
                    // (`VICTORY_PIPELINE_LOWEST=0`: level with it, as before).
                    let lowest = !screens_only && std::env::var_os("VICTORY_PIPELINE_LOWEST").is_none_or(|v| v != "0");
                    // SAFETY: a plain call on our own thread.
                    unsafe {
                        use windows::Win32::System::Threading::*;
                        let priority = if lowest { THREAD_PRIORITY_LOWEST } else { THREAD_PRIORITY_BELOW_NORMAL };
                        let _ = SetThreadPriority(GetCurrentThread(), priority);
                    }
                    loop {
                        let p = next(screens_only);
                        p.make();
                        let slow = p.was_slow.load(Ordering::Relaxed);
                        let speculative = p.was_speculative.load(Ordering::Relaxed);
                        if slow || speculative {
                            let mut queue = QUEUE.lock().unwrap_or_else(|e| e.into_inner());
                            queue.slow_now -= usize::from(slow);
                            if speculative { queue.speculative_now = false; }
                            GENERAL_AVAILABLE.notify_one();
                        }
                        if WAITING.fetch_sub(1, Ordering::Relaxed) == 1 {
                            drained();
                        } else {
                            super::library::save_while_busy();
                        }
                    }
                });
            if let Err(e) = spawned {
                tracing::warn!(error = %e, "no pipeline worker");
            } else {
                running = true;
                if !screens_only { GENERAL_WORKERS.fetch_add(1, Ordering::Relaxed); }
            }
        }
        running
    })
}

/// The most pipelines waiting at once since the workers last ran out.
static PEAK: AtomicU64 = AtomicU64::new(0);

/// The workers ran out of work: logged after a batch of 10 or more, and
/// the cache saved (at most every 20 s).
fn drained() {
    use super::library::{EARLY, LOADED, MADE};
    if PEAK.swap(0, Ordering::Relaxed) >= 10 {
        tracing::info!(
            made = MADE.load(Ordering::Relaxed),
            loaded = LOADED.load(Ordering::Relaxed),
            started_early = EARLY.load(Ordering::Relaxed),
            speculative_started = SPECULATIVE_STARTED.load(Ordering::Relaxed),
            speculative_ready_at_first_use = SPECULATIVE_READY_ON_USE.load(Ordering::Relaxed),
            "host pipelines all made"
        );
    }
    super::library::save(false);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn startup_identity_distinguishes_graphics_values_with_the_same_debug_text() {
        let plan = |bits| {
            let mut graphics = Box::new(GraphicsState::default());
            graphics.rasterizer.DepthBiasClamp = f32::from_bits(bits);
            Pending::new(Vec::new(), Some(graphics))
        };
        let first = plan(0x7fc0_0001);
        let second = plan(0x7fc0_0002);
        assert_ne!(first.key(), second.key());
        assert_ne!(first.startup_identity(), second.startup_identity());
        assert_eq!(first.startup_identity(), plan(0x7fc0_0001).startup_identity());
    }

    #[test]
    fn late_recording_thread_cannot_reopen_a_newer_frames_wait_budget() {
        let budget = Duration::from_millis(20);
        let mut spent = (None, Duration::ZERO);
        assert_eq!(reserve_wait(&mut spent, 0, budget, true), budget);
        assert_eq!(reserve_wait(&mut spent, 0, budget, true), Duration::ZERO);
        assert_eq!(reserve_wait(&mut spent, 2, budget, true), budget);
        assert_eq!(reserve_wait(&mut spent, 1, budget, true), Duration::ZERO);
        assert_eq!(reserve_wait(&mut spent, 2, budget, true), Duration::ZERO);
        assert_eq!(reserve_wait(&mut spent, 3, budget, true), budget);
    }

    #[test]
    fn worker_count_follows_the_processors_and_the_switch() {
        assert_eq!(worker_count(None, 1), 2);
        assert_eq!(worker_count(None, 24), 16);
        assert_eq!(worker_count(None, 64), 16);
        assert_eq!(worker_count(Some(0), 24), 1);
        assert_eq!(worker_count(Some(20), 24), 20);
        assert_eq!(worker_count_for(None, 8, true), 6);
        assert_eq!(worker_count_for(None, 16, true), 8);
        assert_eq!(worker_count_for(None, 24, true), 8);
        assert_eq!(worker_count_for(Some(12), 8, true), 12);
    }

    /// A first use queues the pipeline and, within the budget, gets the
    /// worker's answer (here: no host pipeline for no shaders).
    #[test]
    fn first_use_is_made_by_a_worker() {
        let p = Arc::new(Pending::new(Vec::new(), None));
        assert!(ready(&p).is_none());
        assert_ne!(p.queue_state.load(Ordering::Relaxed), NOT_QUEUED);
        let started = Instant::now();
        while p.made.get().is_none() && started.elapsed() < Duration::from_secs(10) {
            std::thread::yield_now();
        }
        assert!(matches!(p.made.get(), Some(None)));
    }

    /// A pipeline left out on purpose (a ray-tracing resolve without the structure builder)
    /// is never queued, so never made: it is counted as left out, and named so, not as
    /// "being made" (some 630 indirect dispatches a frame were, in every gameplay frame).
    #[test]
    fn pipelines_left_out_are_counted_and_never_queued() {
        let mut p = Pending::new(Vec::new(), None);
        p.left_out = Some("shades ray-tracing hits without BVH, left out");
        let p = Arc::new(p);
        let before = LEFT_OUT.load(Ordering::Relaxed);
        assert!(ready(&p).is_none());
        assert!(ready(&p).is_none());
        assert!(!now(&p));
        assert_eq!(p.queue_state.load(Ordering::Relaxed), NOT_QUEUED);
        assert!(p.made.get().is_none());
        assert!(LEFT_OUT.load(Ordering::Relaxed) >= before + 2);
        #[cfg(feature = "diagnostics")]
        assert_eq!(
            missing(&p).as_deref(),
            Some("left out on purpose: shades ray-tracing hits without BVH, left out")
        );
    }

    #[test]
    fn pending_pipeline_is_recorded_for_the_next_launch() {
        let mut p = Pending::new(Vec::new(), None);
        p.key = "pending-pipeline-test".to_owned();
        // Simulate a worker that has taken the job but cannot finish it yet.
        p.queue_state.store(MAKING, Ordering::Relaxed);
        let p = Arc::new(p);

        assert!(!super::super::library::wanted_early(&p.key));
        assert!(ready(&p).is_none());
        assert!(p.made.get().is_none());
        assert!(super::super::library::wanted_early(&p.key));
    }

    #[test]
    fn draws_promote_early_pipelines_without_claiming_them_twice() {
        let earlier = Arc::new(Pending::new(Vec::new(), None));
        let promoted = Arc::new(Pending::new(Vec::new(), None));
        let requested = Arc::new(Pending::new(Vec::new(), None));
        let mut queue = Queue::new();

        assert_eq!(queue.push(&earlier, EARLY), Some(true));
        assert_eq!(queue.push(&promoted, EARLY), Some(true));
        assert_eq!(queue.push(&requested, REQUESTED), Some(true));
        assert_eq!(queue.push(&promoted, REQUESTED), Some(false));
        assert_eq!(queue.push(&promoted, REQUESTED), None);

        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &requested));
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &promoted));
        assert_eq!(queue.push(&promoted, REQUESTED), None);
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &earlier));
        assert!(queue.pop(false, 1).is_none());
    }

    #[test]
    fn first_use_ranks_order_background_builds_without_delaying_requested_or_slow_limits() {
        let ranked = |rank| {
            let mut p = Pending::new(Vec::new(), None);
            p.first_use_rank = rank;
            Arc::new(p)
        };
        let (late, first, second, slow_late, slow_first, urgent) =
            (ranked(90), ranked(0), ranked(1), ranked(80), ranked(2), ranked(99));
        let mut queue = Queue::new();
        for p in [&late, &second, &first] { queue.push_as(p, EARLY, false); }
        for p in [&slow_late, &slow_first] { queue.push_as(p, EARLY, true); }
        queue.push_as(&urgent, REQUESTED, false);
        for expected in [&urgent, &first, &second, &late, &slow_first] {
            assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), expected));
        }
        assert!(queue.pop(false, 1).is_none());
        queue.slow_now -= 1;
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &slow_late));
    }

    #[test]
    fn pipelines_known_to_take_long_leave_workers_for_the_others() {
        let new = || Arc::new(Pending::new(Vec::new(), None));
        let (long, longer, asked, quick) = (new(), new(), new(), new());
        let mut queue = Queue::new();
        for p in [&long, &longer, &asked] {
            assert_eq!(queue.push_as(p, EARLY, true), Some(true));
        }
        assert_eq!(queue.push_as(&quick, EARLY, false), Some(true));
        // The quick one first, then one long one at a time; one a draw asks
        // for waits for nobody.
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &quick));
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &long));
        assert!(queue.pop(false, 1).is_none());
        assert_eq!(queue.push_as(&asked, REQUESTED, true), Some(false));
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &asked));
        assert!(!asked.was_slow.load(Ordering::Relaxed));
        assert!(queue.pop(false, 1).is_none());
        queue.slow_now -= 1;
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &longer));
        assert!(queue.pop(false, 1).is_none());
    }

    /// Passes over the screen go before all others, and workers of their own
    /// take nothing else.
    #[test]
    fn passes_over_the_screen_go_first() {
        let of = |screen| {
            let mut p = Pending::new(Vec::new(), None);
            p.screen = screen;
            Arc::new(p)
        };
        let (world, screen) = (of(false), of(true));
        let mut queue = Queue::new();
        assert_eq!(queue.push(&world, REQUESTED), Some(true));
        assert_eq!(queue.push(&screen, REQUESTED), Some(true));
        assert!(Arc::ptr_eq(&queue.pop(true, 1).unwrap(), &screen));
        assert!(queue.pop(true, 1).is_none());
        assert!(Arc::ptr_eq(&queue.pop(false, 1).unwrap(), &world));
    }
}

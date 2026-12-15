//! NVIDIA DLSS or AMD FSR in place of the title's FidelityFX upscaler
//! (on by default; `VICTORY_UPSCALER=off` leaves the title as it is).
//!
//! The title calls FidelityFX through four imports of
//! `amd_fidelityfx_loader_xbox.dll`; `apps/victory` puts [`create_context`],
//! [`destroy_context`], [`query`] and [`dispatch`] in their slots, so the
//! console's FidelityFX code never runs. The descriptions are FidelityFX's
//! public API (`ffx_api.h`, `ffx_upscale.h`): a context is an object of
//! ours, made for DLSS or for FSR ([`crate::fsr`]) as the upscaler taken
//! when the title makes it. On a DLSS context the jitter queries are
//! answered as FSR answers them, and a dispatch is a DLSS evaluation
//! recorded into the title's host list where the dispatch stands; on an
//! FSR context both are AMD's runtime's. The title picks the FidelityFX path
//! only on a Series S; `apps/victory` detours its pick, after [`prepare`]
//! or [`crate::fsr::prepare`] said one of the two is ready.
//!
//! Which upscaler answers (the title's own, DLSS or FSR), and at what part
//! of the output size the title renders for DLSS or FSR, is asked for at any
//! time ([`ask_upscaler`], [`ask_scale`]: the layer's settings) and taken up
//! where the title takes up its own
//! settings: at its start and at its frame reset, which makes the
//! render-size targets, the upscaler and its context again from sizes it
//! asks for anew: every reset
//! destroys the title's FidelityFX context and makes it again (its callback
//! 18, "FidelityFX upscaler (FSR)"), so a change between DLSS and FSR is
//! a context of the other kind. The reset's
//! callback that sets those sizes is detoured ([`resetting`]) and what is
//! asked is taken there, so every size the reset reads is the new one and
//! none read before it is; outside a reset the title is answered as it was
//! at the last. A change asks the title for the reset by the request its
//! own settings raise, on the title's render thread as it begins a frame
//! ([`render_frame_begins`]). The thread matters: the render thread tests
//! the request twice at a frame's end, before and after it lets the update
//! thread go on. A reset found at the first test runs while the update
//! thread waits; one found only at the second runs while the update thread
//! builds the next frame, which is then recorded with pointers the reset
//! freed (the cascade shadows' shader instance, for one). Raised on the
//! render thread at its frame's begin, the request is there at the first test.
//!
//! NGX is called by function pointer from the driver's core library
//! (`_nvngx.dll`), not linked: nothing of NVIDIA's is part of this program.
//! Its parameter maps are a C++ interface, called through its table of
//! virtual functions, whose layout is checked at start ([`Layout`]).

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering::Relaxed};
use std::sync::{Arc, Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::ID3D12Resource;
use windows::core::Interface;

use crate::object::This;

/// The title's upscaler can be answered by DLSS or FSR where the host has one
/// (checked when the title loads; with neither, the title keeps its own).
/// `VICTORY_UPSCALER_UNHOOK=1` leaves the title's own completely unhooked
/// (`VICTORY_UPSCALER=off` starts with TAAU via `ask_upscaler(OWN)` while
/// keeping hooks live for F10 toggling).
pub fn wanted() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("VICTORY_UPSCALER_UNHOOK").as_deref() != Ok("1"))
}

/// The upscalers: the title's own (TAA2), DLSS, FSR, XeSS.
pub const OWN: u32 = 0;
pub const DLSS: u32 = 1;
pub const FSR: u32 = 2;
pub const XESS: u32 = 3;
/// Asked for: the default ([`ask_upscaler`]).
const DEFAULT: u32 = u32::MAX;

/// What is asked for: the upscaler, and the render size as a part of the
/// output size (an `f32`'s bits).
static ASKED_UPSCALER: AtomicU32 = AtomicU32::new(DEFAULT);
static ASKED_SCALE: AtomicU32 = AtomicU32::new(0x3F80_0000);

/// What the title is answered with: the scale's bits, the upscaler above
/// them ([`UPSCALER_SHIFT`]); nothing until the title first asks.
static TAKEN: AtomicU64 = AtomicU64::new(NOT_TAKEN);
const NOT_TAKEN: u64 = u64::MAX;
const UPSCALER_SHIFT: u32 = 32;

/// Why DLSS, FSR, and XeSS, by their number less one, cannot answer in this run.
static MISSING: [OnceLock<String>; 3] = [const { OnceLock::new() }; 3];

/// The title's request for its frame reset (`g_frame_reset_request`, a
/// byte), as an address; 0 where the reset is not hooked, and what is asked
/// later than the start is then for the next start.
static RESET_REQUEST: AtomicUsize = AtomicUsize::new(0);

/// The title's render thread tells its frames' begins
/// ([`render_frame_begins`]); without them the request is not raised.
static RENDER_THREAD: AtomicBool = AtomicBool::new(false);

/// Why neither DLSS nor FSR answers in this run, where neither can.
static NOT_USED: OnceLock<String> = OnceLock::new();

/// Both sides of the title's render size are multiples of this: it makes
/// targets of a half, a quarter and a sixteenth of the size rounding down
/// and counts the 16-pixel tiles they hold rounding up.
const GRID: i32 = 16;

/// Whether `upscaler` can answer in this run.
fn ready(upscaler: u32) -> bool {
    match upscaler {
        DLSS => NGX.get().is_some(),
        FSR => crate::fsr::ready(),
        XESS => crate::xess::ready(),
        _ => true,
    }
}

fn name(upscaler: u32) -> &'static str {
    match upscaler {
        DLSS => "DLSS",
        FSR => "FSR",
        XESS => "XeSS",
        _ => "the title's own",
    }
}

/// The upscaler of what is asked or taken.
fn upscaler_of(taken: u64) -> u32 {
    (taken >> UPSCALER_SHIFT) as u32
}

/// The upscaler asked for, as it can answer: the default is DLSS where it
/// is ready, else FSR where it is, else the title's own; one asked that is
/// not ready leaves the title's own ([`status`] says why).
fn asked_upscaler() -> u32 {
    match ASKED_UPSCALER.load(Relaxed) {
        DEFAULT => [DLSS, FSR].into_iter().find(|&u| ready(u)).unwrap_or(OWN),
        u if ready(u) => u,
        _ => OWN,
    }
}

fn asked_for() -> u64 {
    u64::from(ASKED_SCALE.load(Relaxed)) | u64::from(asked_upscaler()) << UPSCALER_SHIFT
}

/// Asks for an upscaler: [`OWN`], [`DLSS`], [`FSR`], or [`XESS`]; `None`
/// (or any other number) for the default. From any thread, taken at the
/// title's frame reset (module comment).
pub fn ask_upscaler(which: Option<u32>) {
    let which = which.filter(|w| matches!(*w, OWN | DLSS | FSR | XESS)).unwrap_or(DEFAULT);
    ASKED_UPSCALER.store(which, Relaxed);
}

/// `upscaler` ([`DLSS`] or [`FSR`]) cannot answer in this run: why, for
/// [`status`].
pub fn missing(upscaler: u32, why: &str) {
    if let Some(slot) = upscaler.checked_sub(1).and_then(|i| MISSING.get(i as usize)) {
        let _ = slot.set(why.to_owned());
    }
}

/// Asks for a render size of `scale` of the output size (to the title's
/// grid: [`render_size`]); from any thread, taken at the title's frame
/// reset.
pub fn ask_scale(scale: f64) {
    ASKED_SCALE.store((scale as f32).to_bits(), Relaxed);
}

/// The title's frame reset is hooked ([`resetting`] is called from it) and
/// its request is the byte at `request`.
pub fn reset_hooked(request: usize) {
    RESET_REQUEST.store(request, Relaxed);
}

/// The begin of the render thread's frames is hooked
/// ([`render_frame_begins`] is called from it).
pub fn render_thread_hooked() {
    RENDER_THREAD.store(true, Relaxed);
}

/// Neither DLSS nor FSR can answer in this run: why, for [`status`].
pub fn not_used(why: &str) {
    let _ = NOT_USED.set(why.to_owned());
}

/// What is asked for is taken while the title runs.
pub fn live() -> bool {
    NOT_USED.get().is_none() && RESET_REQUEST.load(Relaxed) != 0 && RENDER_THREAD.load(Relaxed)
}

/// For the settings menu: how the upscaler stands against what was asked
/// for: which answers (and FSR's version), why one asked is not there, or
/// when what is asked is taken; empty with nothing to say.
pub fn status() -> String {
    if let Some(why) = NOT_USED.get() {
        return format!("Not there: {why}.");
    }
    let mut said = Vec::new();
    let asked = ASKED_UPSCALER.load(Relaxed);
    if matches!(asked, DLSS | FSR | XESS) && !ready(asked) {
        let why = MISSING[asked as usize - 1].get().map_or("not readied", String::as_str);
        said.push(format!("{} not there: {why}.", name(asked)));
    }
    match TAKEN.load(Relaxed) {
        taken if taken != NOT_TAKEN && taken != asked_for() => {
            said.push(if live() { "Waits for the title's frame reset." } else { "Taken at the next start." }.to_owned());
        }
        taken => match upscaler_of(if taken == NOT_TAKEN { asked_for() } else { taken }) {
            DLSS => {
                let rr = crate::dlss_rr::status_note();
                if rr.is_empty() {
                    said.push("DLSS answers.".to_owned());
                } else {
                    said.push(format!("DLSS answers ({rr})."));
                }
            }
            FSR => said.push(crate::fsr::version().map_or("FSR answers.".to_owned(), |v| format!("FSR {v} answers."))),
            XESS => said.push("Intel XeSS answers.".to_owned()),
            _ => {}
        },
    }
    said.join(" ")
}

/// What the title is answered with: at its first question what is asked,
/// from then on what its last frame reset took ([`resetting`]).
fn taken() -> u64 {
    let asked = asked_for();
    match TAKEN.compare_exchange(NOT_TAKEN, asked, Relaxed, Relaxed) {
        Ok(_) => asked,
        Err(taken) => taken,
    }
}

/// The title's render thread begins a frame: while what is asked is not
/// what the title was answered with, its request for the frame reset is
/// raised, here and on this thread so that the frame's end finds it at its
/// first test (module comment), and at every frame until the reset has
/// taken it.
pub fn render_frame_begins() {
    let request = RESET_REQUEST.load(Relaxed);
    let taken = TAKEN.load(Relaxed);
    if request != 0 && taken != NOT_TAKEN && taken != asked_for() {
        // SAFETY: the title's global in its mapped image, a byte its own
        // code sets to 1 (`frame_reset_request`) and reads on its update
        // and render threads.
        unsafe { (request as *mut u8).write_volatile(1) };
    }
}

/// The upscaler that answers as the title was last told, or as asked
/// before it was told anything (for the settings menu): [`OWN`], [`DLSS`]
/// or [`FSR`].
pub(crate) fn upscaler() -> u32 {
    upscaler_of(match TAKEN.load(Relaxed) {
        NOT_TAKEN => asked_for(),
        taken => taken,
    })
}

/// Active DLSS render scale (`render / output`) when DLSS is selected and scaling
/// below native resolution. Used by static sampler creation to compute negative mip LOD bias.
pub(crate) fn active_scale() -> Option<f32> {
    let raw = match TAKEN.load(Relaxed) {
        NOT_TAKEN => asked_for(),
        taken => taken,
    };
    if upscaler_of(raw) != DLSS {
        return None;
    }
    let scale = f32::from_bits(raw as u32);
    (scale.is_finite() && (0.1..0.99).contains(&scale)).then_some(scale)
}

/// DLSS or FSR answers as the title was last told, or as asked before it
/// was told anything (for the settings menu).
pub(crate) fn on() -> bool {
    upscaler() != OWN
}

/// The title's frame reset is about to set its output and render size, the
/// first thing it makes again: what is asked is taken from here on.
pub fn resetting() {
    crate::rr::reset_guides(None);
    crate::slotfree::frame_reset();
    let asked = asked_for();
    let was = TAKEN.swap(asked, Relaxed);
    if was != asked {
        tracing::info!(
            upscaler = name(upscaler_of(asked)),
            scale = f32::from_bits(asked as u32),
            "upscaler: the settings' choice taken at the title's frame reset"
        );
    }
}

/// Active upscaler label, render scale, and last (render, upscale) sizes for the benchmark HUD.
pub(crate) fn hud_info() -> (&'static str, f32, Option<([u32; 2], [u32; 2])>) {
    let taken = taken();
    let upscaler = upscaler_of(taken);
    let scale = f32::from_bits(taken as u32);
    let rw = SIZES[0].load(Relaxed);
    let rh = SIZES[1].load(Relaxed);
    let uw = SIZES[2].load(Relaxed);
    let uh = SIZES[3].load(Relaxed);
    let sizes = (rw > 0 && rh > 0 && uw > 0 && uh > 0).then_some(([rw, rh], [uw, uh]));
    let kind = match upscaler {
        DLSS if crate::dlss_rr::active() => "DLSS-RR",
        DLSS => "DLSS",
        FSR => "FSR",
        XESS => "XeSS",
        _ if crate::sharpen::strength() > 0.0 => "NIS",
        _ => "Game TAAU",
    };
    (kind, scale, sizes)
}

/// DLSS or FSR answers in place of the title's own upscaler (for the
/// detour of its pick): the layer answers the title's FidelityFX path.
pub fn answers() -> bool {
    upscaler_of(taken()) != OWN
}

/// Select the logical viewport separately from the texture footprint.
pub fn render_size(width: i32, height: i32) -> (i32, i32) {
    let choice = taken();
    let scale = f32::from_bits(choice as u32);
    let native = upscaler_of(choice) == DLSS && scale == 1.0;
    let exact = native && std::env::var("VICTORY_NATIVE_DLAA").as_deref() != Ok("0");
    let size = choose_size(width, height, scale, exact);
    if native {
        tracing::info!(width, height, render_width = size.0, render_height = size.1, "DLAA: selected render size");
    }
    size
}

fn choose_size(width: i32, height: i32, scale: f32, exact: bool) -> (i32, i32) {
    // Limit the exception to the tested output. 1440p and UHD already align.
    if exact && scale == 1.0 && (width, height) == (1920, 1080) {
        return (width, height);
    }
    let scale = f64::from(scale);
    let side = |output: i32| {
        let lines = (f64::from(output) * scale / f64::from(GRID) + 0.5).floor() as i32;
        lines.min(output / GRID).max(1) * GRID
    };
    (side(width), side(height))
}

// FidelityFX API constants (`ffx_api.h`, `ffx_upscale.h`).
const FFX_OK: u32 = 0;
const FFX_ERROR: u32 = 1;
const FFX_UNKNOWN_DESCTYPE: u32 = 2;
const FFX_PARAMETER: u32 = 6;
const CREATE_UPSCALE: u64 = 0x0001_0000;
const DISPATCH_UPSCALE: u64 = 0x0001_0001;
const QUERY_PHASE_COUNT: u64 = 0x0001_0004;
const QUERY_JITTER_OFFSET: u64 = 0x0001_0005;
const QUERY_GPU_MEMORY: u64 = 0x0001_0008;
/// `FFX_UPSCALE_ENABLE_*` create flags.
const FFX_HDR: u32 = 1 << 0;
const FFX_DISPLAY_RESOLUTION_MV: u32 = 1 << 1;
const FFX_MV_JITTERED: u32 = 1 << 2;
const FFX_DEPTH_INVERTED: u32 = 1 << 3;
const FFX_AUTO_EXPOSURE: u32 = 1 << 5;

// NGX constants (`nvsdk_ngx_defs.h`).
const NGX_VERSION_API: u32 = 0x15;
const NGX_ENGINE_CUSTOM: i32 = 0;
const NGX_FEATURE_SUPER_SAMPLING: i32 = 1;
const DLSS_IS_HDR: i32 = 1 << 0;
const DLSS_MV_LOW_RES: i32 = 1 << 1;
const DLSS_MV_JITTERED: i32 = 1 << 2;
const DLSS_DEPTH_INVERTED: i32 = 1 << 3;
const DLSS_AUTO_EXPOSURE: i32 = 1 << 6;
/// `NVSDK_NGX_DLSS_Hint_Render_Preset_*` (DLSS 4.5 transformer presets).
const PRESET_K: u32 = 11;
const PRESET_L: u32 = 12;
const PRESET_M: u32 = 13;

/// `NVSDK_NGX_SUCCEED`.
pub(crate) fn succeeded(result: u32) -> bool {
    result & 0xFFF0_0000 != 0xBAD0_0000
}

// The core's exports (`nvsdk_ngx.h`; `__cdecl`, the Win64 convention).
type InitProjectId = unsafe extern "C" fn(
    project: *const u8,
    engine: i32,
    engine_version: *const u8,
    data_path: *const u16,
    device: *mut c_void,
    version: u32,
    info: *const CommonInfo,
) -> u32;
pub(crate) type GetParams = unsafe extern "C" fn(out: *mut *mut Params) -> u32;
pub(crate) type DestroyParams = unsafe extern "C" fn(params: *mut Params) -> u32;
pub(crate) type CreateFeature =
    unsafe extern "C" fn(list: *mut c_void, feature: i32, params: *mut Params, handle: *mut *mut c_void) -> u32;
pub(crate) type EvaluateFeature =
    unsafe extern "C" fn(list: *mut c_void, handle: *const c_void, params: *const Params, progress: *const c_void) -> u32;
pub(crate) type ReleaseFeature = unsafe extern "C" fn(handle: *mut c_void) -> u32;
type LogCallback = unsafe extern "C" fn(message: *const u8, level: u32, feature: i32);

/// `NVSDK_NGX_FeatureCommonInfo`.
#[repr(C)]
struct CommonInfo {
    paths: *const *const u16,
    path_count: u32,
    internal: *mut c_void,
    log: Option<LogCallback>,
    log_level: u32,
    other_sinks_off: bool,
}

/// `NVSDK_NGX_Parameter`: a C++ object, its virtual function table first.
#[repr(C)]
pub(crate) struct Params {
    vtable: *const usize,
}

/// Where each `Set` and `Get` overload of `NVSDK_NGX_Parameter` is in its
/// table. Declared: `Set` for u64, f32, f64, u32, i32, D3D11, D3D12,
/// pointer, the same eight `Get`, then `Reset`. MSVC places the overloads
/// of one name in reverse order of declaration; which layout the core has
/// is found at start ([`probe`]).
#[derive(Clone, Copy, Debug)]
pub(crate) struct Layout {
    set_u32: usize,
    set_i32: usize,
    set_f32: usize,
    set_d3d12: usize,
    set_pointer: usize,
    get_u32: usize,
    get_i32: usize,
    get_f32: usize,
    name: &'static str,
}

const LAYOUTS: [Layout; 2] = [
    Layout {
        set_u32: 4,
        set_i32: 3,
        set_f32: 6,
        set_d3d12: 1,
        set_pointer: 0,
        get_u32: 12,
        get_i32: 11,
        get_f32: 14,
        name: "overloads in reverse order",
    },
    Layout {
        set_u32: 3,
        set_i32: 4,
        set_f32: 1,
        set_d3d12: 6,
        set_pointer: 7,
        get_u32: 11,
        get_i32: 12,
        get_f32: 9,
        name: "overloads in declared order",
    },
];

/// A parameter map of NGX's and the layout of its table.
#[derive(Clone, Copy)]
pub(crate) struct Map {
    pub(crate) params: *mut Params,
    pub(crate) layout: Layout,
}

impl Map {
    pub(crate) fn set_pointer(&self, name: &std::ffi::CStr, value: *const c_void) {
        // SAFETY: this is the void-pointer setter, with a live map and a terminated name.
        let f: unsafe extern "C" fn(*mut Params, *const u8, *const c_void) =
            unsafe { std::mem::transmute(self.slot(self.layout.set_pointer)) };
        unsafe { f(self.params, name.as_ptr().cast(), value) };
    }

    fn slot(&self, index: usize) -> usize {
        // SAFETY: a live map from the core; its table has 17 entries and
        // every index here is below that.
        unsafe { (*self.params).vtable.add(index).read() }
    }

    pub(crate) fn set_u32(&self, name: &std::ffi::CStr, value: u32) {
        // SAFETY: the table's entry for this overload ([`Layout`]).
        let f: unsafe extern "C" fn(*mut Params, *const u8, u32) =
            unsafe { std::mem::transmute(self.slot(self.layout.set_u32)) };
        // SAFETY: a live map and a terminated name.
        unsafe { f(self.params, name.as_ptr().cast(), value) };
    }

    pub(crate) fn set_i32(&self, name: &std::ffi::CStr, value: i32) {
        // SAFETY: as `set_u32`.
        let f: unsafe extern "C" fn(*mut Params, *const u8, i32) =
            unsafe { std::mem::transmute(self.slot(self.layout.set_i32)) };
        // SAFETY: as `set_u32`.
        unsafe { f(self.params, name.as_ptr().cast(), value) };
    }

    pub(crate) fn set_f32(&self, name: &std::ffi::CStr, value: f32) {
        // SAFETY: as `set_u32`.
        let f: unsafe extern "C" fn(*mut Params, *const u8, f32) =
            unsafe { std::mem::transmute(self.slot(self.layout.set_f32)) };
        // SAFETY: as `set_u32`.
        unsafe { f(self.params, name.as_ptr().cast(), value) };
    }

    pub(crate) fn set_resource(&self, name: &std::ffi::CStr, value: *mut c_void) {
        // SAFETY: as `set_u32`.
        let f: unsafe extern "C" fn(*mut Params, *const u8, *mut c_void) =
            unsafe { std::mem::transmute(self.slot(self.layout.set_d3d12)) };
        // SAFETY: as `set_u32`; NGX holds no reference to the resource.
        unsafe { f(self.params, name.as_ptr().cast(), value) };
    }

    /// A `Get` overload into eight bytes (wider than any of the kinds read).
    fn get(&self, index: usize, name: &std::ffi::CStr) -> Option<u64> {
        let mut out = 0u64;
        // SAFETY: the table's entry; every overload takes a pointer to at
        // most eight bytes.
        let f: unsafe extern "C" fn(*const Params, *const u8, *mut u64) -> u32 =
            unsafe { std::mem::transmute(self.slot(index)) };
        // SAFETY: a live map, a terminated name and eight writable bytes.
        let result = unsafe { f(self.params, name.as_ptr().cast(), &mut out) };
        succeeded(result).then_some(out)
    }

    pub(crate) fn get_i32(&self, name: &std::ffi::CStr) -> Option<i32> {
        self.get(self.layout.get_i32, name).map(|v| v as u32 as i32)
    }

    pub(crate) fn get_u32(&self, name: &std::ffi::CStr) -> Option<u32> {
        self.get(self.layout.get_u32, name).map(|v| v as u32)
    }
}

/// The core's functions and what init gave.
pub(crate) struct Ngx {
    pub(crate) allocate: GetParams,
    pub(crate) destroy: DestroyParams,
    pub(crate) create: CreateFeature,
    pub(crate) evaluate: EvaluateFeature,
    pub(crate) release: ReleaseFeature,
    pub(crate) layout: Layout,
    preset: Option<u32>,
    negate_jitter: bool,
}

// SAFETY: function pointers into the core, and plain values.
unsafe impl Send for Ngx {}
// SAFETY: as above; calls into NGX go under [`LOCK`].
unsafe impl Sync for Ngx {}

pub(crate) static NGX: OnceLock<Ngx> = OnceLock::new();

/// NGX's calls are not thread-safe: every one goes under this.
static LOCK: Mutex<()> = Mutex::new(());

pub(crate) fn lock() -> std::sync::MutexGuard<'static, ()> {
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

/// A UTF-16 string, terminated.
fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

/// The folders the registry names for NGX's core, in the order NVIDIA's
/// own loader reads them (`nvsdk_ngx_loader.h`): the driver's keys (a
/// driver installed into the driver store), then the older location, which
/// is the one Wine and Proton set. The loader's first source, a query of
/// the adapter for the same path, is not made.
fn core_folders() -> Vec<String> {
    [
        (r"SYSTEM\CurrentControlSet\Services\nvlddmkm\Parameters\NGXCore", "NGXPath"),
        (r"SYSTEM\CurrentControlSet\Services\nvlddmkm\NGXCore", "NGXPath"),
        (r"SOFTWARE\NVIDIA Corporation\Global\NGXCore", "FullPath"),
    ]
    .into_iter()
    .filter_map(|(key, value)| registry_text(key, value))
    .collect()
}

/// A text value under `HKEY_LOCAL_MACHINE`.
fn registry_text(key: &str, value: &str) -> Option<String> {
    use windows_sys::Win32::System::Registry::{HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ, RegGetValueW};
    let key = wide(key);
    let value = wide(value);
    let mut buffer = vec![0u16; 1024];
    let mut bytes = (buffer.len() * 2) as u32;
    // SAFETY: terminated strings and a buffer of `bytes` bytes.
    let status = unsafe {
        RegGetValueW(
            HKEY_LOCAL_MACHINE,
            key.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_SZ,
            std::ptr::null_mut(),
            buffer.as_mut_ptr().cast(),
            &mut bytes,
        )
    };
    if status != 0 {
        return None;
    }
    let len = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
    Some(String::from_utf16_lossy(&buffer[..len]))
}

/// Loads NGX's core: from the registry's folders, else by name.
fn load_core() -> Result<(usize, String), String> {
    use windows_sys::Win32::System::LibraryLoader::LoadLibraryW;
    let mut tried = Vec::new();
    let named = core_folders().into_iter().map(|folder| format!(r"{}\_nvngx.dll", folder.trim_end_matches('\\')));
    for path in named.chain(["_nvngx.dll".to_owned(), "nvngx.dll".to_owned()]) {
        let w = wide(&path);
        // SAFETY: a terminated path.
        let module = unsafe { LoadLibraryW(w.as_ptr()) };
        if !module.is_null() {
            return Ok((module as usize, path));
        }
        tried.push(path);
    }
    Err(format!("no NGX core ({})", tried.join(", ")))
}

fn export(module: usize, name: &std::ffi::CStr) -> Result<usize, String> {
    use windows_sys::Win32::System::LibraryLoader::GetProcAddress;
    // SAFETY: a loaded module and a terminated name.
    match unsafe { GetProcAddress(module as _, name.as_ptr().cast()) } {
        Some(f) => Ok(f as usize),
        None => Err(format!("the NGX core has no {}", name.to_string_lossy())),
    }
}

/// NGX's own log lines (`VICTORY_DLSS_LOG=1`).
unsafe extern "C" fn ngx_log(message: *const u8, _level: u32, _feature: i32) {
    if message.is_null() {
        return;
    }
    // SAFETY: NGX passes a terminated string, valid for the call.
    let text = unsafe { std::ffi::CStr::from_ptr(message.cast()) };
    tracing::debug!("NGX: the library says: {}", text.to_string_lossy().trim_end());
}

/// Which layout the core's parameter maps have: an integer and a float set
/// and read back on a map of its own. None if neither layout reads them.
fn probe(allocate: GetParams, destroy: DestroyParams) -> Option<Layout> {
    for layout in LAYOUTS {
        let mut params = std::ptr::null_mut();
        // SAFETY: the core's export; it writes the map's pointer.
        if !succeeded(unsafe { allocate(&mut params) }) || params.is_null() {
            return None;
        }
        let map = Map { params, layout };
        map.set_u32(c"victory.probe.u32", 0x1234_5678);
        map.set_f32(c"victory.probe.f32", 2.5);
        let whole = map.get_u32(c"victory.probe.u32") == Some(0x1234_5678)
            && map.get(layout.get_f32, c"victory.probe.f32").map(|v| v as u32) == Some(2.5f32.to_bits());
        // SAFETY: a map from `allocate`.
        unsafe { destroy(params) };
        if whole {
            return Some(layout);
        }
    }
    None
}

fn parse_preset(val: Option<&str>) -> Option<u32> {
    let v = val?.trim();
    if v.is_empty() || v.eq_ignore_ascii_case("auto") || v.eq_ignore_ascii_case("default") {
        return None;
    }
    match v.parse::<u32>() {
        Ok(n) => Some(n),
        Err(_) => match v.to_ascii_uppercase().as_bytes() {
            [c @ b'A'..=b'O'] => Some(u32::from(c - b'A') + 1),
            _ => None,
        },
    }
}

/// The preset override asked (`VICTORY_DLSS_PRESET`: letter `A..=O` or number), else `None` (Auto).
fn preset() -> Option<u32> {
    parse_preset(std::env::var("VICTORY_DLSS_PRESET").ok().as_deref())
}

/// Official NVIDIA DLSS 4.5 per-mode preset recommendations when no explicit override is set:
/// K for DLAA/UltraQuality/Quality/Balanced, M for Performance, L for UltraPerformance.
fn hint_preset(override_preset: Option<u32>, hint: &str) -> u32 {
    if let Some(p) = override_preset {
        return p;
    }
    match hint {
        "DLSS.Hint.Render.Preset.Performance" => PRESET_M,
        "DLSS.Hint.Render.Preset.UltraPerformance" => PRESET_L,
        _ => PRESET_K,
    }
}

fn reactive_enabled_for(val: Option<&str>) -> bool {
    val.is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true" | "yes"))
}

fn reactive_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| reactive_enabled_for(std::env::var("VICTORY_DLSS_REACTIVE").ok().as_deref()))
}

fn auto_exposure_override() -> Option<bool> {
    static OVERRIDE: OnceLock<Option<bool>> = OnceLock::new();
    *OVERRIDE.get_or_init(|| {
        match std::env::var("VICTORY_DLSS_AUTO_EXPOSURE").ok().as_deref().map(|v| v.trim().to_ascii_lowercase()) {
            Some(ref v) if matches!(v.as_str(), "1" | "on" | "true") => Some(true),
            Some(ref v) if matches!(v.as_str(), "0" | "off" | "false") => Some(false),
            _ => None,
        }
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BiasMaskPolicy {
    Auto,
    Disabled,
    Title,
    Fallback,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum BiasMaskSource {
    None,
    Title,
    Luminance,
}

impl BiasMaskPolicy {
    fn parse(value: &str) -> Self {
        match value.trim().to_ascii_lowercase().as_str() {
            "0" | "off" | "false" => Self::Disabled,
            "title" => Self::Title,
            "fallback" | "luma" => Self::Fallback,
            _ => Self::Auto,
        }
    }

    fn use_title(self, sr_reactive: bool) -> bool {
        matches!(self, Self::Title) || (matches!(self, Self::Auto) && sr_reactive)
    }

    fn use_fallback(self) -> bool {
        matches!(self, Self::Auto | Self::Fallback)
    }

    fn select(self, rr: bool, sr_reactive: bool, title: bool, fallback: bool) -> BiasMaskSource {
        match self {
            Self::Disabled => BiasMaskSource::None,
            Self::Title => if title { BiasMaskSource::Title } else { BiasMaskSource::None },
            Self::Fallback => if rr && fallback { BiasMaskSource::Luminance } else { BiasMaskSource::None },
            // RR uses the HDR luminance mask by default so the title's FSR reactive mask
            // does not reject temporal history around tire dust/particles under Transformer presets.
            Self::Auto => {
                if rr {
                    if fallback { BiasMaskSource::Luminance } else { BiasMaskSource::None }
                } else if sr_reactive && title {
                    BiasMaskSource::Title
                } else {
                    BiasMaskSource::None
                }
            }
        }
    }
}

fn bias_mask_policy() -> BiasMaskPolicy {
    static MODE: OnceLock<BiasMaskPolicy> = OnceLock::new();
    *MODE.get_or_init(|| BiasMaskPolicy::parse(&std::env::var("VICTORY_DLSS_BIAS_MASK").unwrap_or_default()))
}

fn select_bias_mask(
    mode: BiasMaskPolicy,
    rr: bool,
    sr_reactive: bool,
    title: Option<*mut c_void>,
    fallback: Option<*mut c_void>,
) -> Option<*mut c_void> {
    static SEEN: AtomicU32 = AtomicU32::new(0);
    let source = mode.select(rr, sr_reactive, title.is_some(), fallback.is_some());
    let bit = 1 << (source as u32 + 3 * u32::from(rr));
    if SEEN.load(Relaxed) & bit == 0 && SEEN.fetch_or(bit, Relaxed) & bit == 0 {
        tracing::info!(rr, ?mode, ?source, "DLSS: current color bias mask");
    }
    match source {
        BiasMaskSource::Title => title,
        BiasMaskSource::Luminance => fallback,
        BiasMaskSource::None => None,
    }
}

const MASK_READ: u32 = 0x40;

struct RestoreMask<F: Fn(u32, u32)> {
    transition: F,
    before: u32,
}

impl<F: Fn(u32, u32)> Drop for RestoreMask<F> {
    fn drop(&mut self) {
        (self.transition)(MASK_READ, self.before);
    }
}

fn reactive_input<T, F: Fn(u32, u32)>(
    state: Option<u32>,
    placed_alias: bool,
    transition: F,
    input: impl FnOnce() -> Option<T>,
) -> (Option<T>, Option<RestoreMask<F>>) {
    let Some(state) = state else { return (None, None) };
    let Some(before) = crate::ffx::texture_legacy_state(state) else {
        static SAID: AtomicBool = AtomicBool::new(false);
        if !SAID.swap(true, Relaxed) {
            tracing::warn!(
                state = format_args!("{state:#x}"),
                "DLSS: skipping title reactive mask with unsupported texture state (said once)"
            );
        }
        return (None, None);
    };
    // For a format alias the input path copies into an untracked placed texture in COMMON.
    let restore = (!placed_alias && before & MASK_READ == 0).then(|| {
        transition(before, MASK_READ);
        RestoreMask { transition, before }
    });
    match input() {
        Some(resource) => (Some(resource), restore),
        None => (None, None),
    }
}

fn rr_camera_matrices(
    wtv: Option<[[f32; 4]; 4]>,
    vtc: Option<[[f32; 4]; 4]>,
) -> (Option<[[f32; 4]; 4]>, Option<[[f32; 4]; 4]>) {
    match (wtv, vtc) {
        (Some(w), Some(v)) => (Some(w), Some(v)),
        _ => (None, None),
    }
}

fn preset_name(preset: u32) -> String {
    match preset {
        1..=15 => char::from(b'A' + (preset - 1) as u8).to_string(),
        n => n.to_string(),
    }
}

/// Makes NGX ready on the host device, before the title runs: loads the
/// core, initialises it with a project identifier, asks whether DLSS is
/// there and checks the parameter maps' layout. Ok: the line to print;
/// Err: why DLSS is not used.
pub fn prepare() -> Result<String, String> {
    let _zone = victory_tracy::zone!("upscaler: prepare");
    let host = crate::host::host().ok_or("no host D3D12 device")?;
    let (module, core) = load_core()?;
    let init = export(module, c"NVSDK_NGX_D3D12_Init_ProjectID")?;
    let get_capability = export(module, c"NVSDK_NGX_D3D12_GetCapabilityParameters")?;
    let allocate = export(module, c"NVSDK_NGX_D3D12_AllocateParameters")?;
    let destroy = export(module, c"NVSDK_NGX_D3D12_DestroyParameters")?;
    let create = export(module, c"NVSDK_NGX_D3D12_CreateFeature")?;
    let evaluate = export(module, c"NVSDK_NGX_D3D12_EvaluateFeature")?;
    let release = export(module, c"NVSDK_NGX_D3D12_ReleaseFeature")?;
    // SAFETY: the core's exports, of these signatures (`nvsdk_ngx.h`).
    let (init, get_capability, allocate, destroy, create, evaluate, release): (
        InitProjectId,
        GetParams,
        GetParams,
        DestroyParams,
        CreateFeature,
        EvaluateFeature,
        ReleaseFeature,
    ) = unsafe {
        (
            std::mem::transmute::<usize, InitProjectId>(init),
            std::mem::transmute::<usize, GetParams>(get_capability),
            std::mem::transmute::<usize, GetParams>(allocate),
            std::mem::transmute::<usize, DestroyParams>(destroy),
            std::mem::transmute::<usize, CreateFeature>(create),
            std::mem::transmute::<usize, EvaluateFeature>(evaluate),
            std::mem::transmute::<usize, ReleaseFeature>(release),
        )
    };
    // The model's folder, searched after the program's own (including
    // bundled Streamline folders when `VICTORY_DLSS_PATH` is unset).
    let model = std::env::var("VICTORY_DLSS_PATH")
        .ok()
        .filter(|p| !p.trim().is_empty())
        .or_else(|| {
            let mut candidates = Vec::new();
            if let Some(dir) = std::env::var_os("VICTORY_STREAMLINE_DIR").filter(|d| !d.is_empty()) {
                candidates.push(std::path::PathBuf::from(dir));
            }
            if let Some(exe_dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(std::path::Path::to_path_buf)) {
                candidates.push(exe_dir.join("streamline"));
                candidates.push(exe_dir.join("streamline").join("bin").join("x64"));
            }
            candidates
                .into_iter()
                .find(|d| d.join("nvngx_dlss.dll").is_file())
                .map(|d| d.to_string_lossy().into_owned())
        });
    // Kept for the run: NGX may look in the folder after init returns.
    let paths: &'static [*const u16] = Box::leak(
        model.as_deref().map(|p| Box::leak(wide(p).into_boxed_slice()).as_ptr()).into_iter().collect(),
    );
    let log = std::env::var_os("VICTORY_DLSS_LOG").is_some_and(|v| v == "1");
    let info: &'static CommonInfo = Box::leak(Box::new(CommonInfo {
        paths: if paths.is_empty() { std::ptr::null() } else { paths.as_ptr() },
        path_count: paths.len() as u32,
        internal: std::ptr::null_mut(),
        log: log.then_some(ngx_log as LogCallback),
        log_level: u32::from(log),
        other_sinks_off: false,
    }));
    // NGX writes its own files (logs) under this folder.
    let data = wide(&std::env::temp_dir().to_string_lossy());
    // A project identifier of ours (GUID form), engine "custom".
    const PROJECT: &std::ffi::CStr = c"6e0c1f52-5b0a-4c1e-9d63-2f1a7c9b4d10";
    // SAFETY: the export, with terminated strings, the live host device and
    // an information block that outlives the call.
    let result = unsafe {
        init(
            PROJECT.as_ptr().cast(),
            NGX_ENGINE_CUSTOM,
            c"1.0".as_ptr().cast(),
            data.as_ptr(),
            host.device.as_raw(),
            NGX_VERSION_API,
            info,
        )
    };
    if !succeeded(result) {
        return Err(format!("NGX init refused ({result:#x}; core {core})"));
    }
    let layout = probe(allocate, destroy).ok_or("NGX's parameter maps have neither known layout")?;
    let mut caps = std::ptr::null_mut();
    // SAFETY: the export; it writes the map's pointer.
    let result = unsafe { get_capability(&mut caps) };
    if !succeeded(result) || caps.is_null() {
        return Err(format!("NGX gave no capability parameters ({result:#x})"));
    }
    let map = Map { params: caps, layout };
    let available = map.get_i32(c"SuperSampling.Available");
    let old_driver = map.get_i32(c"SuperSampling.NeedsUpdatedDriver");
    let init_result = map.get_i32(c"SuperSampling.FeatureInitResult");
    // SAFETY: a map from `get_capability`, which the caller destroys.
    unsafe { destroy(caps) };
    if old_driver.is_some_and(|v| v != 0) {
        return Err("DLSS needs a newer driver".to_owned());
    }
    if available != Some(1) {
        return Err(format!(
            "DLSS is not available (SuperSampling.Available {available:?}, FeatureInitResult {init_result:?}; \
             model folder {})",
            model.as_deref().unwrap_or("none: VICTORY_DLSS_PATH unset")
        ));
    }
    let rr_dll = rr_runtime_present(model.as_deref());
    RR_DLL.store(rr_dll, Relaxed);
    tracing::info!(
        available = rr_dll,
        requested = crate::rr::asked(),
        "DLSS Ray Reconstruction: runtime check"
    );
    let preset = preset();
    let negate_jitter = std::env::var("VICTORY_DLSS_JITTER").as_deref() == Ok("negate");
    let _ = NGX.set(Ngx {
        allocate,
        destroy,
        create,
        evaluate,
        release,
        layout,
        preset,
        negate_jitter,
    });
    Ok(format!(
        "NGX core {core}, model folder {}, preset {}, parameter maps with {}{}",
        model.as_deref().unwrap_or("none (the program's own)"),
        preset.map_or_else(|| "auto (K/M/L)".to_owned(), preset_name),
        layout.name,
        if negate_jitter { ", jitter negated (VICTORY_DLSS_JITTER=negate)" } else { "" }
    ))
}

/// The title's mode pick went through the detour: `picked` is what the
/// title's function gave, `answered` what the title is told.
pub fn mode_picked(picked: u32, answered: u32) {
    static SAID: AtomicBool = AtomicBool::new(false);
    if picked != answered && !SAID.swap(true, Relaxed) {
        tracing::debug!(picked, answered, "upscaler: the title's mode pick answered with FidelityFX in place of its own, run by DLSS or FSR");
    }
    FORCED.fetch_add(u64::from(picked != answered), Relaxed);
}

/// A DLSS feature and the parameter map it is evaluated with. Released
/// when the last share goes: the context's, and each host list's that
/// evaluated it ([`crate::host::HostList::hold`]), let go once it has run.
struct Feature {
    handle: usize,
    params: usize,
    /// Render and output size it was made for, and quality preset index.
    render: [u32; 2],
    output: [u32; 2],
    quality: i32,
    /// Made to find the exposure itself (the context's flag, or a dispatch
    /// without an exposure texture).
    auto_exposure: bool,
}

impl Drop for Feature {
    fn drop(&mut self) {
        let Some(ngx) = NGX.get() else { return };
        let _held = lock();
        // SAFETY: a handle and a map from the core, used by nothing that is
        // still to run (every list that evaluated it held a share).
        unsafe {
            let result = (ngx.release)(self.handle as *mut c_void);
            if !succeeded(result) {
                tracing::warn!(result = format_args!("{result:#x}"), "DLSS: a feature could not be released");
            }
            (ngx.destroy)(self.params as *mut Params);
        }
        RELEASED.fetch_add(1, Relaxed);
    }
}

/// A context the title made.
struct Context {
    flags: u32,
    max_render: [u32; 2],
    max_upscale: [u32; 2],
    feature: Mutex<Option<Arc<Feature>>>,
    rr_feature: Mutex<Option<Arc<Feature>>>,
    /// What the last feature that could not be made was asked for (render
    /// and output size, quality, auto exposure): not tried again as long as the
    /// title asks the same.
    refused: Mutex<Option<([u32; 2], [u32; 2], i32, bool)>>,
    /// Made for FSR: the runtime's side ([`crate::fsr`]); none, for DLSS/XeSS.
    fsr: Option<crate::fsr::Context>,
    /// Made for Intel XeSS ([`crate::xess`]); none, for DLSS/FSR.
    xess: Option<crate::xess::Context>,
}

/// Since the start: features made and released, the detour's answers that
/// were not the title's.
static CREATED: AtomicU64 = AtomicU64::new(0);
static RELEASED: AtomicU64 = AtomicU64::new(0);
static FORCED: AtomicU64 = AtomicU64::new(0);
/// Since the last report: evaluations, failed evaluations or creations,
/// resets asked, dispatches with nothing recorded (no host list or
/// resource), dispatches without an exposure texture, queries by type
/// (phase count, jitter, memory, other), and descriptions not known.
static EVALUATED: AtomicU64 = AtomicU64::new(0);
static FAILED: AtomicU64 = AtomicU64::new(0);
static RESETS: AtomicU64 = AtomicU64::new(0);
static SKIPPED: AtomicU64 = AtomicU64::new(0);
static NO_EXPOSURE: AtomicU64 = AtomicU64::new(0);
static QUERIES: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
/// The last dispatch's render and output size.
static SIZES: [AtomicU32; 4] = [const { AtomicU32::new(0) }; 4];
/// The jitter passed since the last report: x and y, least and most.
static JITTER: Mutex<Option<[f32; 4]>> = Mutex::new(None);
/// Diagnostics: the pre-exposure passed since the last report, least and
/// most, and how many were not finite.
#[cfg(feature = "diagnostics")]
static PRE_EXPOSURE: Mutex<Option<([f32; 2], u64)>> = Mutex::new(None);

/// Diagnostics: what a dispatch asks, as far as it stays the same from
/// frame to frame: the five resources (colour, depth, motion vectors,
/// exposure, output), the render and output sizes, a reset, and whether
/// the pre-exposure and the frame's time are finite and above 0.
#[cfg(feature = "diagnostics")]
#[derive(Clone, Copy, PartialEq, Eq)]
struct Asked {
    resources: [usize; 5],
    sizes: [u32; 4],
    reset: bool,
    sound: [bool; 2],
}

/// Diagnostics: a line at each dispatch that asks something other than the
/// one before it ([`Asked`]), the first 200: the log then has the frame at
/// which the title changed a resource, asked a reset or passed a value no
/// evaluation can use (a picture that goes black and stays so after a
/// change of scene is one of these, or is not the upscaler's).
#[cfg(feature = "diagnostics")]
fn asked(now: Asked, pre_exposure: f32, frame_ms: f32) {
    static LAST: Mutex<Option<Asked>> = Mutex::new(None);
    static SAID: AtomicU64 = AtomicU64::new(0);
    {
        let mut p = PRE_EXPOSURE.lock().unwrap_or_else(|e| e.into_inner());
        let p = p.get_or_insert(([f32::MAX, f32::MIN], 0));
        if pre_exposure.is_finite() {
            p.0 = [p.0[0].min(pre_exposure), p.0[1].max(pre_exposure)];
        } else {
            p.1 += 1;
        }
    }
    let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
    if *last == Some(now) {
        return;
    }
    let first = last.is_none();
    *last = Some(now);
    drop(last);
    if first || SAID.fetch_add(1, Relaxed) >= 200 {
        return;
    }
    let [colour, depth, vectors, exposure, output] = now.resources;
    tracing::debug!(
        frame = crate::frame::current(),
        colour = format_args!("{colour:#x}"),
        depth = format_args!("{depth:#x}"),
        motion_vectors = format_args!("{vectors:#x}"),
        exposure = format_args!("{exposure:#x}"),
        output = format_args!("{output:#x}"),
        render = format_args!("{}x{}", now.sizes[0], now.sizes[1]),
        upscale = format_args!("{}x{}", now.sizes[2], now.sizes[3]),
        reset = now.reset,
        pre_exposure,
        frame_ms,
        "upscaler: a dispatch asks other than the one before it"
    );
}

fn header_type(desc: *const u8) -> u64 {
    // SAFETY: the title passes a description, its type first.
    unsafe { desc.cast::<u64>().read_unaligned() }
}

fn read<T: Copy>(desc: *const u8, offset: usize) -> T {
    // SAFETY: a field of the description the title passed, by the layout
    // of `ffx_upscale.h`.
    unsafe { desc.add(offset).cast::<T>().read_unaligned() }
}

/// `ffxCreateContext(context, description, allocator)`: a context for the
/// upscaler taken ([`upscaler_of`]), fixed for its life; with the title's
/// own taken (the title took the FidelityFX path itself), for the default.
/// A context is written whatever the runtime answered: the title does not
/// test the result (`gctx_ffx_fsr_create_context_q`).
pub extern "system" fn create_context(context: *mut *mut c_void, desc: *const u8, _alloc: *const c_void) -> u32 {
    let _zone = victory_tracy::zone!("upscaler: create context");
    if context.is_null() || desc.is_null() {
        return FFX_PARAMETER;
    }
    if header_type(desc) != CREATE_UPSCALE {
        once_unknown("create", header_type(desc));
        return FFX_UNKNOWN_DESCTYPE;
    }
    let upscaler = match upscaler_of(taken()) {
        OWN => [DLSS, FSR, XESS].into_iter().find(|&u| ready(u)).unwrap_or(DLSS),
        u => u,
    };
    let (fsr, xess, code) = match upscaler {
        FSR => {
            let (fsr, code) = crate::fsr::create(desc);
            (Some(fsr), None, code)
        }
        XESS => {
            let xess = crate::host::host().and_then(|h| crate::xess::create_context(&h.device));
            (None, xess, FFX_OK)
        }
        _ => (None, None, FFX_OK),
    };
    let ctx = Context {
        flags: read(desc, 0x10),
        max_render: [read(desc, 0x14), read(desc, 0x18)],
        max_upscale: [read(desc, 0x1C), read(desc, 0x20)],
        feature: Mutex::new(None),
        rr_feature: Mutex::new(None),
        refused: Mutex::new(None),
        fsr,
        xess,
    };
    tracing::info!(
        upscaler = name(upscaler),
        flags = format_args!("{:#x}", ctx.flags),
        hdr = ctx.flags & FFX_HDR != 0,
        depth_inverted = ctx.flags & FFX_DEPTH_INVERTED != 0,
        auto_exposure = ctx.flags & FFX_AUTO_EXPOSURE != 0,
        max_render = format_args!("{}x{}", ctx.max_render[0], ctx.max_render[1]),
        max_upscale = format_args!("{}x{}", ctx.max_upscale[0], ctx.max_upscale[1]),
        "upscaler: the title made its FidelityFX context"
    );
    // SAFETY: the title's slot for the context.
    unsafe { context.write(Box::into_raw(Box::new(ctx)).cast()) };
    code
}

/// `ffxDestroyContext(context, allocator)`.
pub extern "system" fn destroy_context(context: *mut *mut c_void, _alloc: *const c_void) -> u32 {
    if context.is_null() {
        return FFX_PARAMETER;
    }
    // SAFETY: the title's slot, holding what `create_context` wrote.
    let ctx = unsafe { context.read() };
    if ctx.is_null() {
        return FFX_PARAMETER;
    }
    // SAFETY: made by `create_context`; the title destroys it once.
    drop(unsafe { Box::from_raw(ctx.cast::<Context>()) });
    // SAFETY: the title's slot.
    unsafe { context.write(std::ptr::null_mut()) };
    tracing::debug!("upscaler: the title destroyed its FidelityFX context");
    FFX_OK
}

/// FSR's Halton number (`ffx_fsr3upscaler.cpp` `halton`).
fn halton(index: i32, base: i32) -> f32 {
    let (mut f, mut result) = (1.0f32, 0.0f32);
    let mut current = index;
    while current > 0 {
        f /= base as f32;
        result += f * (current % base) as f32;
        current = (current as f32 / base as f32).floor() as i32;
    }
    result
}

fn jitter_phase_count(render: u32, display: u32) -> i32 {
    (8.0f32 * (display as f32 / render.max(1) as f32).powi(2)).ceil() as i32
}

/// `ffxQuery(context, description)`: on an FSR context the runtime's
/// answer ([`crate::fsr::query`]), else answered here.
pub extern "system" fn query(context: *mut *mut c_void, desc: *mut u8) -> u32 {
    if desc.is_null() {
        return FFX_PARAMETER;
    }
    // SAFETY: the title's slot, holding what `create_context` wrote.
    let ctx = if context.is_null() { std::ptr::null_mut() } else { unsafe { context.read() } };
    if !ctx.is_null() {
        // SAFETY: made by `create_context`, alive until the title destroys
        // it.
        let ctx = unsafe { &*ctx.cast::<Context>() };
        if let Some(fsr) = &ctx.fsr
            && let Some(code) = crate::fsr::query(fsr, desc)
        {
            let i = match header_type(desc) {
                QUERY_PHASE_COUNT => 0,
                QUERY_JITTER_OFFSET => 1,
                _ => 2,
            };
            QUERIES[i].fetch_add(1, Relaxed);
            return code;
        }
    }
    let desc = desc.cast_const();
    match header_type(desc) {
        QUERY_PHASE_COUNT => {
            QUERIES[0].fetch_add(1, Relaxed);
            let render: u32 = read(desc, 0x10);
            let display: u32 = read(desc, 0x14);
            let out: *mut i32 = read(desc, 0x18);
            if render == 0 || out.is_null() {
                return FFX_PARAMETER;
            }
            // As FSR / NVIDIA Programming Guide: ceil(8 * (display / render)^2).
            let count = jitter_phase_count(render, display);
            // SAFETY: the title's out pointer.
            unsafe { out.write(count) };
            FFX_OK
        }
        QUERY_JITTER_OFFSET => {
            QUERIES[1].fetch_add(1, Relaxed);
            let index: i32 = read(desc, 0x10);
            let count: i32 = read(desc, 0x14);
            let (x, y): (*mut f32, *mut f32) = (read(desc, 0x18), read(desc, 0x20));
            if count <= 0 || x.is_null() || y.is_null() {
                return FFX_PARAMETER;
            }
            let i = index.rem_euclid(count) + 1;
            // SAFETY: the title's out pointers.
            unsafe {
                x.write(halton(i, 2) - 0.5);
                y.write(halton(i, 3) - 0.5);
            }
            FFX_OK
        }
        QUERY_GPU_MEMORY => {
            QUERIES[2].fetch_add(1, Relaxed);
            let out: *mut u64 = read(desc, 0x10);
            if out.is_null() {
                return FFX_PARAMETER;
            }
            // SAFETY: `FfxApiEffectMemoryUsage`: total, aliasable.
            unsafe {
                out.write_unaligned(0);
                out.add(1).write_unaligned(0);
            }
            FFX_OK
        }
        other => {
            QUERIES[3].fetch_add(1, Relaxed);
            once_unknown("query", other);
            FFX_UNKNOWN_DESCTYPE
        }
    }
}

fn once_unknown(call: &str, kind: u64) {
    static SAID: AtomicBool = AtomicBool::new(false);
    if !SAID.swap(true, Relaxed) {
        tracing::warn!(call, kind = format_args!("{kind:#x}"), "DLSS: a FidelityFX description of a kind not answered (said once)");
    }
}

fn once_failed(what: &str, result: u32) {
    FAILED.fetch_add(1, Relaxed);
    static SAID: AtomicBool = AtomicBool::new(false);
    if !SAID.swap(true, Relaxed) {
        tracing::error!(
            what,
            result = format_args!("{result:#x}"),
            "DLSS: a call failed; the title's upscaled picture is not written (said once; counted)"
        );
    }
}

/// The perf-quality value for a render-to-output ratio. A size on the
/// title's grid ([`GRID`]) lies a little to either side of its mode's
/// ratio.
fn perf_quality(ratio: f32) -> i32 {
    match ratio {
        r if r >= 0.98 => 5,  // DLAA
        r if r >= 0.65 => 2,  // MaxQuality (0.667)
        r if r >= 0.57 => 1,  // Balanced (0.58)
        r if r >= 0.49 => 0,  // MaxPerf (0.5)
        _ => 3,               // UltraPerformance (0.333)
    }
}

/// Makes a feature on `list` for a render size up to `render` and an output
/// of `output`.
fn make_feature(
    ngx: &Ngx,
    ctx: &Context,
    list: *mut c_void,
    render: [u32; 2],
    output: [u32; 2],
    quality: i32,
    auto_exposure: bool,
    packed: Option<bool>,
) -> Option<Feature> {
    let _zone = victory_tracy::zone!("upscaler: make the feature");
    let mut params = std::ptr::null_mut();
    // SAFETY: the export; it writes the map's pointer.
    let result = unsafe { (ngx.allocate)(&mut params) };
    if !succeeded(result) || params.is_null() {
        once_failed("allocating a parameter map", result);
        return None;
    }
    let map = Map { params, layout: ngx.layout };
    let mut flags = 0;
    if ctx.flags & FFX_HDR != 0 {
        flags |= DLSS_IS_HDR;
    }
    if ctx.flags & FFX_DISPLAY_RESOLUTION_MV == 0 {
        flags |= DLSS_MV_LOW_RES;
    }
    if ctx.flags & FFX_MV_JITTERED != 0 {
        flags |= DLSS_MV_JITTERED;
    }
    if ctx.flags & FFX_DEPTH_INVERTED != 0 {
        flags |= DLSS_DEPTH_INVERTED;
    }
    if auto_exposure {
        flags |= DLSS_AUTO_EXPOSURE;
    }
    map.set_u32(c"CreationNodeMask", 1);
    map.set_u32(c"VisibilityNodeMask", 1);
    map.set_u32(c"Width", render[0]);
    map.set_u32(c"Height", render[1]);
    map.set_u32(c"OutWidth", output[0]);
    map.set_u32(c"OutHeight", output[1]);
    map.set_i32(c"PerfQualityValue", quality);
    map.set_i32(c"DLSS.Feature.Create.Flags", flags);
    map.set_i32(c"DLSS.Enable.Output.Subrects", 0);
    map.set_i32(c"FreeMemOnReleaseFeature", 1);
    let (feature_id, preset_label) = if let Some(is_packed) = packed {
        map.set_i32(c"DLSS.Denoise.Mode", 1);
        map.set_i32(c"DLSS.Roughness.Mode", i32::from(is_packed));
        map.set_i32(c"DLSS.Use.HW.Depth", 1);
        let p = crate::rr::preset();
        for hint in [
            c"RayReconstruction.Hint.Render.Preset.DLAA",
            c"RayReconstruction.Hint.Render.Preset.Quality",
            c"RayReconstruction.Hint.Render.Preset.Balanced",
            c"RayReconstruction.Hint.Render.Preset.Performance",
            c"RayReconstruction.Hint.Render.Preset.UltraPerformance",
            c"RayReconstruction.Hint.Render.Preset.UltraQuality",
        ] {
            map.set_u32(hint, p);
        }
        (13, preset_name(p))
    } else {
        for hint in [
            c"DLSS.Hint.Render.Preset.DLAA",
            c"DLSS.Hint.Render.Preset.Quality",
            c"DLSS.Hint.Render.Preset.Balanced",
            c"DLSS.Hint.Render.Preset.Performance",
            c"DLSS.Hint.Render.Preset.UltraPerformance",
            c"DLSS.Hint.Render.Preset.UltraQuality",
        ] {
            let p = hint_preset(ngx.preset, hint.to_str().unwrap_or(""));
            map.set_u32(hint, p);
        }
        (
            NGX_FEATURE_SUPER_SAMPLING,
            ngx.preset.map_or_else(|| "auto (K/M/L)".to_owned(), preset_name),
        )
    };
    let mut handle = std::ptr::null_mut();
    // (What the feature takes of the card is in no pool of the account:
    // the system's figures around its making say it.)
    let memory = |when| {
        if let Some(host) = crate::host::host() {
            host.log_video_memory(when);
        }
    };
    memory("right before the DLSS feature is made");
    // SAFETY: an open host list, a map of the core's and its out pointer.
    let result = unsafe { (ngx.create)(list, feature_id, params, &mut handle) };
    memory("right after the DLSS feature is made");
    if !succeeded(result) || handle.is_null() {
        // SAFETY: a map from `allocate`.
        unsafe { (ngx.destroy)(params) };
        once_failed("creating the feature", result);
        return None;
    }
    CREATED.fetch_add(1, Relaxed);
    tracing::info!(
        render = format_args!("{}x{}", render[0], render[1]),
        output = format_args!("{}x{}", output[0], output[1]),
        perf_quality = quality,
        preset = preset_label,
        ray_reconstruction = packed.is_some(),
        flags = format_args!("{flags:#x}"),
        "DLSS: feature made"
    );
    Some(Feature { handle: handle as usize, params: params as usize, render, output, quality, auto_exposure })
}

/// A title resource's host copy, made readable as a draw's shader view is
/// (`draw.rs` `readable`): the title hands its upscaler inputs in a layout
/// shaders read them in.
fn input(list: &crate::host::HostList, resource: This) -> Option<*mut c_void> {
    input_resource(list, resource).map(ID3D12Resource::as_raw)
}

/// As [`input`], the host copy itself (for [`crate::fsr`]).
pub(crate) fn input_resource<'a>(list: &crate::host::HostList, resource: This) -> Option<&'a ID3D12Resource> {
    const NON_PIXEL_SHADER_RESOURCE: u32 = 0x40;
    if resource.is_null() {
        return None;
    }
    let aliased = crate::resource::alias_of(resource).is_some_and(|source| crate::texture::alias(list, resource, source));
    #[cfg(feature = "diagnostics")]
    if !aliased
        && let Some(t) = crate::resource::host_resource(resource)
        && crate::texture::title_written(t)
    {
        crate::texture::used(resource);
    }
    #[cfg(not(feature = "diagnostics"))]
    let _ = aliased;
    crate::list::uses(list, resource, NON_PIXEL_SHADER_RESOURCE);
    crate::resource::host_resource(resource)
}

/// The output's host copy: the title hands its upscaler an output in the
/// unordered access layout.
fn output(list: &crate::host::HostList, resource: This) -> Option<*mut c_void> {
    output_resource(list, resource).map(ID3D12Resource::as_raw)
}

/// As [`output`], the host copy itself (for [`crate::fsr`]).
pub(crate) fn output_resource<'a>(list: &crate::host::HostList, resource: This) -> Option<&'a ID3D12Resource> {
    const UNORDERED_ACCESS: u32 = 0x8;
    if resource.is_null() {
        return None;
    }
    crate::list::uses(list, resource, UNORDERED_ACCESS);
    crate::resource::host_resource(resource)
}

/// `ffxDispatch(context, description)`: on an FSR context the runtime's
/// dispatch ([`crate::fsr::dispatch`]), else DLSS evaluated where the
/// title's list stands.
pub extern "system" fn dispatch(context: *mut *mut c_void, desc: *const u8) -> u32 {
    let _zone = victory_tracy::zone!("upscaler: evaluate");
    if context.is_null() || desc.is_null() {
        return FFX_PARAMETER;
    }
    if header_type(desc) != DISPATCH_UPSCALE {
        once_unknown("dispatch", header_type(desc));
        return FFX_UNKNOWN_DESCTYPE;
    }
    // SAFETY: the title's slot, holding what `create_context` wrote.
    let ctx = unsafe { context.read() };
    if ctx.is_null() {
        return FFX_PARAMETER;
    }
    // SAFETY: made by `create_context`, alive until the title destroys it.
    let ctx = unsafe { &*ctx.cast::<Context>() };
    let title_list = read::<usize>(desc, 0x10) as This;
    // `FfxApiResource`: the resource first, 0x30 bytes each.
    let resource = |offset: usize| read::<usize>(desc, offset) as This;
    let (color, depth, vectors, exposure, reactive, transparency, out) = (
        resource(0x18),
        resource(0x48),
        resource(0x78),
        resource(0xA8),
        resource(0xD8),
        resource(0x108),
        resource(0x138),
    );
    let reactive_state: u32 = read(desc, 0x100);
    let mut jitter: [f32; 2] = [read(desc, 0x168), read(desc, 0x16C)];
    if ctx.fsr.is_none() && NGX.get().is_some_and(|ngx| ngx.negate_jitter) {
        jitter = [-jitter[0], -jitter[1]];
    }
    let scale: [f32; 2] = [read(desc, 0x170), read(desc, 0x174)];
    let render: [u32; 2] = [read(desc, 0x178), read(desc, 0x17C)];
    let upscale: [u32; 2] = [read(desc, 0x180), read(desc, 0x184)];
    let frame_ms: f32 = read(desc, 0x190);
    let pre_exposure: f32 = read(desc, 0x194);
    let reset = read::<u8>(desc, 0x198) != 0;
    let dispatch_flags: u32 = read(desc, 0x1AC);
    if dispatch_flags != 0 && ctx.fsr.is_none() {
        static SAID: AtomicBool = AtomicBool::new(false);
        if !SAID.swap(true, Relaxed) {
            tracing::warn!(flags = format_args!("{dispatch_flags:#x}"), "DLSS: a dispatch has FidelityFX flags DLSS has no input for (said once)");
        }
    }
    for (i, v) in render.iter().chain(&upscale).enumerate() {
        SIZES[i].store(*v, Relaxed);
    }
    {
        let mut j = JITTER.lock().unwrap_or_else(|e| e.into_inner());
        let j = j.get_or_insert([f32::MAX, f32::MIN, f32::MAX, f32::MIN]);
        *j = [j[0].min(jitter[0]), j[1].max(jitter[0]), j[2].min(jitter[1]), j[3].max(jitter[1])];
    }
    {
        static SAID: AtomicBool = AtomicBool::new(false);
        if !SAID.swap(true, Relaxed) {
            tracing::debug!(
                render = format_args!("{}x{}", render[0], render[1]),
                upscale = format_args!("{}x{}", upscale[0], upscale[1]),
                jitter = format_args!("{} {}", jitter[0], jitter[1]),
                motion_scale = format_args!("{} {}", scale[0], scale[1]),
                frame_ms,
                pre_exposure,
                reset,
                exposure_given = !exposure.is_null(),
                reactive_given = !reactive.is_null(),
                transparency_given = !transparency.is_null(),
                upscaler = if ctx.fsr.is_some() { "FSR" } else { "DLSS" },
                "upscaler: the title's first upscaler dispatch"
            );
        }
    }
    #[cfg(feature = "diagnostics")]
    asked(
        Asked {
            resources: [color, depth, vectors, exposure, out].map(|r| r as usize),
            sizes: [render[0], render[1], upscale[0], upscale[1]],
            reset,
            sound: [pre_exposure.is_finite() && pre_exposure > 0.0, frame_ms.is_finite() && frame_ms > 0.0],
        },
        pre_exposure,
        frame_ms,
    );
    if let Some(fsr) = &ctx.fsr {
        return crate::fsr::dispatch(fsr, ctx.flags, desc, title_list);
    }
    if let Some(xess) = &ctx.xess {
        let mut code = FFX_ERROR;
        crate::list::with_state(title_list, |list, state| {
            let found = (
                input_resource(list, color),
                input_resource(list, depth),
                input_resource(list, vectors),
                output_resource(list, out),
            );
            let (Some(color_res), Some(depth_res), Some(vectors_res), Some(out_res)) = found else {
                SKIPPED.fetch_add(1, Relaxed);
                return;
            };
            let exp_res = input_resource(list, exposure);
            let reactive_res = input_resource(list, reactive);
            list.note_gpu_work();
            let ok = crate::xess::dispatch(
                xess,
                &list.list,
                color_res,
                depth_res,
                vectors_res,
                exp_res,
                reactive_res,
                out_res,
                render,
                upscale,
                jitter,
                reset,
            );
            state.after_foreign(list);
            if ok {
                EVALUATED.fetch_add(1, Relaxed);
                RESETS.fetch_add(u64::from(reset), Relaxed);
                code = FFX_OK;
                crate::sharpen::record(list, state, out_res.as_raw(), ctx.flags & FFX_HDR != 0);
            }
        });
        return code;
    }
    let _rr_active = crate::dlss_rr::note_dispatch(reset, false);
    let Some(ngx) = NGX.get() else { return FFX_ERROR };
    let mut code = FFX_ERROR;
    let mut ran = false;
    let (title_depth, title_vectors) = (depth, vectors);
    crate::list::with_state(title_list, |list, state| {
        ran = true;
        let found = (input(list, color), input(list, depth), input(list, vectors), output(list, out));
        let (Some(color), Some(depth), Some(vectors), Some(out)) = found else {
            SKIPPED.fetch_add(1, Relaxed);
            static SAID: AtomicBool = AtomicBool::new(false);
            if !SAID.swap(true, Relaxed) {
                tracing::warn!(
                    colour = found.0.is_some(),
                    depth = found.1.is_some(),
                    motion_vectors = found.2.is_some(),
                    output = found.3.is_some(),
                    "DLSS: a dispatch recorded nothing; a resource the title named has no host copy (false), and the \
                     output keeps what it had (said once; counted)"
                );
            }
            return;
        };
        let auto_exposure_ov = auto_exposure_override();
        let exposure = if auto_exposure_ov == Some(true) { None } else { input(list, exposure) };
        if exposure.is_none() {
            NO_EXPOSURE.fetch_add(1, Relaxed);
        }
        let eff_pre_exposure = if pre_exposure.is_finite() && pre_exposure > 0.0 {
            pre_exposure
        } else {
            1.0
        };
        let bias_policy = bias_mask_policy();
        let sr_reactive = reactive_enabled();
        let mask_state = (bias_policy.use_title(sr_reactive)
            && !reactive.is_null()
            && crate::resource::host_side(reactive).is_some())
        .then_some(reactive_state);
        let mask_alias = mask_state.and_then(|_| crate::resource::alias_of(reactive));
        let (title_reactive, restore_mask) = reactive_input(
            mask_state,
            mask_alias.is_some(),
            |from, to| crate::barriers::title_transition(list, reactive as usize, u32::MAX, from, to),
            || input(list, reactive),
        );
        list.note_gpu_work();
        let raw = list.list.as_raw();
        let wanted_render = [ctx.max_render[0].max(render[0]), ctx.max_render[1].max(render[1])];
        let quality = perf_quality(render[0] as f32 / upscale[0].max(1) as f32);
        let mut guides = if crate::rr::ready() {
            if reset {
                crate::rr::reset_guides(Some(crate::queue::presented() + 1));
            }
            // SAFETY: input() returned this live list's D3D12 color texture.
            let borrowed = bias_policy
                .use_fallback()
                .then(|| unsafe { ID3D12Resource::from_raw_borrowed(&color) })
                .flatten();
            let guides = crate::rr::gather(list, render, ctx.flags, borrowed, eff_pre_exposure);
            state.after_foreign(list);
            guides
        } else {
            None
        };
        let mut rr_failed = false;
        let result = loop {
            let packed = guides.as_ref().map(|g| g.packed);
            let by_rr = packed.is_some();
            let slot_ref = if by_rr { &ctx.rr_feature } else { &ctx.feature };
            // The feature for these sizes, made on this list if it is not yet.
            // NGX's creation records into the list (`make_feature`), failed or
            // not: the list's state is NGX's from then on.
            let mut made_here = false;
            let (feature, old) = {
                let mut slot = slot_ref.lock().unwrap_or_else(|e| e.into_inner());
                // With no exposure texture the feature finds the exposure.
                let auto_exposure = match auto_exposure_ov {
                    Some(true) => true,
                    Some(false) => exposure.is_none(),
                    None => ctx.flags & FFX_AUTO_EXPOSURE != 0 || exposure.is_none(),
                };
                let fits = slot.as_ref().is_some_and(|f| {
                    f.output == upscale
                        && f.quality == quality
                        && render[0] <= f.render[0]
                        && render[1] <= f.render[1]
                        && (f.auto_exposure || !auto_exposure)
                });
                let asked = (wanted_render, upscale, quality, auto_exposure);
                let mut refused = ctx.refused.lock().unwrap_or_else(|e| e.into_inner());
                if fits {
                    (slot.clone(), None)
                } else if !by_rr && *refused == Some(asked) {
                    (None, slot.take())
                } else {
                    made_here = true;
                    let made = {
                        let _held = lock();
                        make_feature(ngx, ctx, raw, wanted_render, upscale, quality, auto_exposure, packed)
                    };
                    if !by_rr {
                        *refused = made.is_none().then_some(asked);
                    }
                    let feature = made.map(Arc::new);
                    let old = std::mem::replace(&mut *slot, feature.clone());
                    (feature, old)
                }
            };
            // The context's share of a feature replaced goes outside the lock.
            drop(old);
            let Some(feature) = feature else {
                if made_here {
                    // A failed creation may have set heaps, a root signature or
                    // a pipeline of NGX's: the title's next draw sets its own.
                    state.after_foreign(list);
                }
                if by_rr {
                    crate::rr::creation_failed();
                    guides = None;
                    continue;
                }
                break None;
            };
            let map = Map { params: feature.params as *mut Params, layout: ngx.layout };
            let result = {
                let _held = lock();
                map.set_resource(c"Color", color);
                map.set_resource(c"Output", out);
                map.set_resource(c"Depth", depth);
                map.set_resource(c"MotionVectors", vectors);
                map.set_resource(c"ExposureTexture", exposure.unwrap_or(std::ptr::null_mut()));
                map.set_f32(c"Jitter.Offset.X", jitter[0]);
                map.set_f32(c"Jitter.Offset.Y", jitter[1]);
                map.set_f32(c"MV.Scale.X", if scale[0] == 0.0 { 1.0 } else { scale[0] });
                map.set_f32(c"MV.Scale.Y", if scale[1] == 0.0 { 1.0 } else { scale[1] });
                map.set_i32(
                    c"Reset",
                    i32::from(reset || made_here || rr_failed || crate::rr::switching(by_rr)),
                );
                map.set_f32(c"Sharpness", 0.0);
                map.set_u32(c"DLSS.Render.Subrect.Dimensions.Width", render[0]);
                map.set_u32(c"DLSS.Render.Subrect.Dimensions.Height", render[1]);
                map.set_f32(c"DLSS.Pre.Exposure", eff_pre_exposure);
                map.set_f32(c"DLSS.Exposure.Scale", 1.0);
                map.set_f32(c"FrameTimeDeltaInMsec", frame_ms);
                let (wtv, vtc) = rr_camera_matrices(
                    guides.as_ref().and_then(|g| g.view.map(|v| v.world_to_view)),
                    by_rr
                        .then(|| {
                            view_to_clip(
                                [read(desc, 0x19C), read(desc, 0x1A0)],
                                read(desc, 0x1A4),
                                render[0] as f32 / render[1].max(1) as f32,
                                ctx.flags & FFX_DEPTH_INVERTED != 0,
                            )
                        })
                        .flatten(),
                );
                if let Some(guides) = guides.as_ref() {
                    let rr_reactive = select_bias_mask(
                        bias_policy,
                        true,
                        sr_reactive,
                        title_reactive,
                        guides.reactive.as_ref().map(Interface::as_raw),
                    );
                    map.set_resource(c"DLSS.Input.DiffuseAlbedo", guides.albedo.as_raw());
                    map.set_resource(c"DLSS.Input.SpecularAlbedo", guides.specular.as_raw());
                    map.set_resource(c"GBuffer.Normals", guides.normals.as_raw());
                    map.set_resource(
                        c"GBuffer.Roughness",
                        guides.roughness.as_ref().map_or(std::ptr::null_mut(), Interface::as_raw),
                    );
                    map.set_resource(
                        c"DLSSD.SpecularHitDistance",
                        guides.hit.as_ref().map_or(std::ptr::null_mut(), Interface::as_raw),
                    );
                    map.set_resource(
                        c"DLSS.Input.Bias.Current.Color.Mask",
                        rr_reactive.unwrap_or(std::ptr::null_mut()),
                    );
                    map.set_u32(c"DLSS.Input.Bias.Current.Color.Subrect.Base.X", 0);
                    map.set_u32(c"DLSS.Input.Bias.Current.Color.Subrect.Base.Y", 0);
                    map.set_resource(
                        c"GBuffer.SpecularMvec",
                        guides.specular_mv.as_ref().map_or(std::ptr::null_mut(), Interface::as_raw),
                    );
                    map.set_pointer(
                        c"WorldToViewMatrix",
                        wtv.as_ref().map_or(std::ptr::null(), |m| m.as_ptr().cast()),
                    );
                    map.set_pointer(
                        c"ViewToClipMatrix",
                        vtc.as_ref().map_or(std::ptr::null(), |m| m.as_ptr().cast()),
                    );
                } else {
                    let sr_reactive_raw = select_bias_mask(bias_policy, false, sr_reactive, title_reactive, None);
                    map.set_resource(
                        c"DLSS.Input.Bias.Current.Color.Mask",
                        sr_reactive_raw.unwrap_or(std::ptr::null_mut()),
                    );
                    if sr_reactive_raw.is_some() {
                        map.set_u32(c"DLSS.Input.Bias.Current.Color.Subrect.Base.X", 0);
                        map.set_u32(c"DLSS.Input.Bias.Current.Color.Subrect.Base.Y", 0);
                    }
                }
                // SAFETY: an open host list, a live feature and its map.
                unsafe { (ngx.evaluate)(raw, feature.handle as *const c_void, map.params, std::ptr::null()) }
            };
            // NGX left the list in a state of its own.
            state.after_foreign(list);
            // The list's run needs the feature: released only after it.
            list.hold(Box::new(feature));
            if by_rr && !succeeded(result) {
                crate::rr::eval_failed(result);
                rr_failed = true;
                guides = None;
                continue;
            }
            if succeeded(result) {
                crate::rr::took(by_rr);
                if by_rr {
                    crate::rr::eval_succeeded();
                    static FIRST: AtomicBool = AtomicBool::new(true);
                    if FIRST.swap(false, Relaxed) {
                        tracing::info!(
                            converted = guides.as_ref().is_some_and(|g| g.converted),
                            "Ocean: first successful DLSS Ray Reconstruction evaluation"
                        );
                    }
                }
            }
            break Some(result);
        };
        drop(restore_mask);
        let Some(result) = result else { return };
        if succeeded(result) {
            EVALUATED.fetch_add(1, Relaxed);
            RESETS.fetch_add(u64::from(reset), Relaxed);
            code = FFX_OK;
            crate::sharpen::record(list, state, out, ctx.flags & FFX_HDR != 0);
            // The frame's depth, motion vectors and camera, for the frame
            // generated at its present.
            crate::dlssfg::dispatched(
                list,
                title_list,
                &crate::dlssfg::Dispatched {
                    depth: title_depth,
                    vectors: title_vectors,
                    render,
                    upscale,
                    vectors_scale: scale,
                    jitter,
                    reset,
                    planes: [read(desc, 0x19C), read(desc, 0x1A0)],
                    fov: read(desc, 0x1A4),
                    depth_inverted: ctx.flags & FFX_DEPTH_INVERTED != 0,
                    vectors_jittered: ctx.flags & FFX_MV_JITTERED != 0,
                    vectors_at_output: ctx.flags & FFX_DISPLAY_RESOLUTION_MV != 0,
                },
            );
        } else {
            once_failed("evaluating", result);
        }
    });
    if !ran {
        SKIPPED.fetch_add(1, Relaxed);
        static SAID: AtomicBool = AtomicBool::new(false);
        if !SAID.swap(true, Relaxed) {
            tracing::warn!(
                list = format_args!("{:#x}", title_list as usize),
                "DLSS: a dispatch recorded nothing; the list the title named has no host list, and the output keeps \
                 what it had (said once; counted)"
            );
        }
    }
    code
}

// SAFETY: two integers that name NGX objects; they are used under `LOCK`.
unsafe impl Send for Feature {}
// SAFETY: as above.
unsafe impl Sync for Feature {}

/// The report's line (diagnostics builds): what was counted since the last.
#[cfg(feature = "diagnostics")]
pub(crate) fn report(frames: f64) {
    if NGX.get().is_none() && !crate::fsr::ready() {
        return;
    }
    let per = |v: &AtomicU64| v.swap(0, Relaxed) as f64 / frames;
    let jitter = JITTER.lock().unwrap_or_else(|e| e.into_inner()).take();
    let jitter = jitter.map_or("none".to_owned(), |j| format!("x {:.3}..{:.3}, y {:.3}..{:.3}", j[0], j[1], j[2], j[3]));
    let s: Vec<u32> = SIZES.iter().map(|v| v.load(Relaxed)).collect();
    let pre = PRE_EXPOSURE.lock().unwrap_or_else(|e| e.into_inner()).take();
    let pre = pre.map_or("none".to_owned(), |(p, bad)| format!("{}..{}, {bad} not finite", p[0], p[1]));
    let fsr = crate::fsr::report(frames);
    tracing::debug!(
        "  upscaler (VICTORY_UPSCALER) per frame: DLSS {:.2} evaluated, {:.2} failed, {:.2} resets, {:.2} dispatches \
         with nothing recorded (no host list or resource), {:.2} without an exposure texture; {fsr}; queries {:.2} \
         phase counts, {:.2} jitters, {:.2} memory, {:.2} other; jitter passed {jitter}; pre-exposure passed {pre}; \
         last render {}x{}, output {}x{}; since the start {} DLSS features made, {} released, {} mode picks answered \
         with FidelityFX",
        per(&EVALUATED),
        per(&FAILED),
        per(&RESETS),
        per(&SKIPPED),
        per(&NO_EXPOSURE),
        per(&QUERIES[0]),
        per(&QUERIES[1]),
        per(&QUERIES[2]),
        per(&QUERIES[3]),
        s[0],
        s[1],
        s[2],
        s[3],
        CREATED.load(Relaxed),
        RELEASED.load(Relaxed),
        FORCED.load(Relaxed),
    );
}

// NGX RR inputs adapted from skuza-oss/vodka.
static RR_DLL: AtomicBool = AtomicBool::new(false);
pub fn rr_available() -> bool {
    RR_DLL.load(Relaxed) && NGX.get().is_some()
}
fn rr_runtime_present(model: Option<&str>) -> bool {
    const DLL: &str = "nvngx_dlssd.dll";
    let name = wide(DLL);
    // SAFETY: the module name is terminated; this lookup leaves NGX in charge of loading it.
    let loaded = unsafe { windows_sys::Win32::System::LibraryLoader::GetModuleHandleW(name.as_ptr()) };
    !loaded.is_null()
        || model.is_some_and(|dir| std::path::Path::new(dir).join(DLL).is_file())
        || std::env::current_exe().ok().is_some_and(|exe| exe.with_file_name(DLL).is_file())
        || std::path::Path::new(DLL).is_file()
}

fn view_to_clip(planes: [f32; 2], fov: f32, aspect: f32, depth_inverted: bool) -> Option<[[f32; 4]; 4]> {
    let near = planes[0].min(planes[1]);
    let far = planes[0].max(planes[1]);
    if !(near > 0.0 && far > near && far.is_finite() && fov > 0.01 && fov < 3.1 && aspect > 0.1 && aspect < 10.0) {
        return None;
    }
    let sx = 1.0 / ((fov / 2.0).tan() * aspect);
    let sy = 1.0 / (fov / 2.0).tan();
    let (a, b) = if depth_inverted {
        (near / (far - near), near * far / (far - near))
    } else {
        (far / (near - far), near * far / (near - far))
    };
    Some([
        [sx, 0.0, 0.0, 0.0],
        [0.0, sy, 0.0, 0.0],
        [0.0, 0.0, a, -1.0],
        [0.0, 0.0, b, 0.0],
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_preset_handles_auto_and_overrides() {
        assert_eq!(parse_preset(None), None);
        assert_eq!(parse_preset(Some("")), None);
        assert_eq!(parse_preset(Some("auto")), None);
        assert_eq!(parse_preset(Some("Default")), None);
        assert_eq!(parse_preset(Some("k")), Some(PRESET_K));
        assert_eq!(parse_preset(Some("L")), Some(PRESET_L));
        assert_eq!(parse_preset(Some("M")), Some(PRESET_M));
        assert_eq!(parse_preset(Some("13")), Some(13));
    }

    #[test]
    fn hint_preset_matches_nvidia_dlss45_recommendations() {
        assert_eq!(hint_preset(None, "DLSS.Hint.Render.Preset.DLAA"), PRESET_K);
        assert_eq!(hint_preset(None, "DLSS.Hint.Render.Preset.UltraQuality"), PRESET_K);
        assert_eq!(hint_preset(None, "DLSS.Hint.Render.Preset.Quality"), PRESET_K);
        assert_eq!(hint_preset(None, "DLSS.Hint.Render.Preset.Balanced"), PRESET_K);
        assert_eq!(hint_preset(None, "DLSS.Hint.Render.Preset.Performance"), PRESET_M);
        assert_eq!(hint_preset(None, "DLSS.Hint.Render.Preset.UltraPerformance"), PRESET_L);
        assert_eq!(hint_preset(Some(PRESET_M), "DLSS.Hint.Render.Preset.Quality"), PRESET_M);
        assert_eq!(hint_preset(Some(PRESET_K), "DLSS.Hint.Render.Preset.Performance"), PRESET_K);
    }

    #[test]
    fn perf_quality_and_jitter_phase_counts() {
        assert_eq!(perf_quality(1.0), 5);
        assert_eq!(perf_quality(0.667), 2);
        assert_eq!(perf_quality(0.58), 1);
        assert_eq!(perf_quality(0.5), 0);
        assert_eq!(perf_quality(0.333), 3);

        // Balanced 0.58 => 8 / 0.58^2 = 23.78 -> ceil = 24
        assert_eq!(jitter_phase_count(58, 100), 24);
        // Quality 0.667 => 8 / 0.667^2 = 17.98 -> ceil = 18
        assert_eq!(jitter_phase_count(2, 3), 18);
        // Performance 0.5 => 8 * 4 = 32
        assert_eq!(jitter_phase_count(1, 2), 32);
    }

    #[test]
    fn reactive_mask_is_opt_in_by_default() {
        assert!(!reactive_enabled_for(None));
        assert!(!reactive_enabled_for(Some("0")));
        assert!(!reactive_enabled_for(Some("off")));
        assert!(reactive_enabled_for(Some("1")));
        assert!(reactive_enabled_for(Some("on")));
    }

    #[test]
    fn bias_mask_policy_keeps_rr_on_luminance_by_default() {
        let auto = BiasMaskPolicy::parse("");
        assert_eq!(auto.select(true, false, true, true), BiasMaskSource::Luminance);
        assert_eq!(auto.select(true, true, true, true), BiasMaskSource::Luminance);
        assert_eq!(auto.select(false, false, true, true), BiasMaskSource::None);
        assert_eq!(auto.select(false, true, true, true), BiasMaskSource::Title);

        let off = BiasMaskPolicy::parse("off");
        assert!(!off.use_title(true) && !off.use_fallback());
        assert_eq!(off.select(true, true, true, true), BiasMaskSource::None);
        assert_eq!(off.select(false, true, true, true), BiasMaskSource::None);

        let title = BiasMaskPolicy::parse("title");
        assert!(title.use_title(false) && !title.use_fallback());
        assert_eq!(title.select(true, false, true, true), BiasMaskSource::Title);
        assert_eq!(title.select(true, false, false, true), BiasMaskSource::None);

        let fallback = BiasMaskPolicy::parse("fallback");
        assert!(!fallback.use_title(true) && fallback.use_fallback());
        assert_eq!(fallback.select(true, true, true, true), BiasMaskSource::Luminance);
        assert_eq!(fallback.select(false, true, true, true), BiasMaskSource::None);
    }

    #[test]
    fn reactive_input_validates_state_skips_alias_and_restores_on_drop() {
        use std::cell::RefCell;

        let ops = RefCell::new(Vec::new());
        {
            let (res, restore) = reactive_input(
                Some(crate::ffx::STATE_UNORDERED_ACCESS),
                false,
                |from, to| ops.borrow_mut().push((from, to)),
                || Some(7u32),
            );
            assert_eq!(res, Some(7));
            assert!(restore.is_some());
            assert_eq!(*ops.borrow(), vec![(0x8, MASK_READ)]);
        }
        assert_eq!(*ops.borrow(), vec![(0x8, MASK_READ), (MASK_READ, 0x8)]);

        ops.borrow_mut().clear();
        let (res, restore) = reactive_input(
            Some(crate::ffx::STATE_UNORDERED_ACCESS),
            true,
            |from, to| ops.borrow_mut().push((from, to)),
            || Some(9u32),
        );
        assert_eq!(res, Some(9));
        assert!(restore.is_none());
        assert!(ops.borrow().is_empty());

        ops.borrow_mut().clear();
        let (res, restore) = reactive_input::<u32, _>(
            Some(crate::ffx::STATE_UNORDERED_ACCESS),
            false,
            |from, to| ops.borrow_mut().push((from, to)),
            || None,
        );
        assert!(res.is_none() && restore.is_none());
        assert_eq!(*ops.borrow(), vec![(0x8, MASK_READ), (MASK_READ, 0x8)]);

        ops.borrow_mut().clear();
        let (res, restore) = reactive_input(
            Some(0),
            false,
            |from, to| ops.borrow_mut().push((from, to)),
            || Some(1u32),
        );
        assert!(res.is_none() && restore.is_none());
        assert!(ops.borrow().is_empty());
    }

    #[test]
    fn rr_camera_matrices_never_yield_half_null_pair() {
        let id = [[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0], [0.0, 0.0, 0.0, 1.0]];
        assert_eq!(rr_camera_matrices(None, Some(id)), (None, None));
        assert_eq!(rr_camera_matrices(Some(id), None), (None, None));
        assert_eq!(rr_camera_matrices(Some(id), Some(id)), (Some(id), Some(id)));
    }

    #[test]
    fn native_grid_modes() {
        for (w, h) in [(1920, 1080), (2560, 1440), (3840, 2160)] {
            assert_eq!(choose_size(w, h, 1.0, true), (w, h));
        }
        assert_eq!(choose_size(1920, 1080, 1.0, false), (1920, 1072));
        assert_eq!(choose_size(1920, 1080, 0.667, true), (1280, 720));
        assert_eq!(choose_size(2560, 1440, 0.667, false), (1712, 960));
        assert_eq!(choose_size(1920, 1080, 0.5, false), (960, 544));
        assert_eq!(choose_size(1600, 900, 1.0, true), (1600, 896));
    }

    #[test]
    #[ignore = "requires an NVIDIA GPU and NGX model folder"]
    fn create_both_dlss_features() {
        probe_ngx([1712, 960], [2560, 1440]);
    }

    #[test]
    #[ignore = "requires NVIDIA GPU and installed NGX models"]
    fn native_dlaa_probe() {
        for (w, h) in [(1920, 1080), (2560, 1440), (3840, 2160)] {
            let (x, y) = choose_size(w, h, 1.0, true);
            assert_eq!(perf_quality(x as f32 / w as f32), 5);
            probe_ngx([x as u32, y as u32], [w as u32, h as u32]);
        }
    }

    fn probe_ngx(render: [u32; 2], output: [u32; 2]) {
        use windows::Win32::Graphics::{Direct3D12::*, Dxgi::Common::*};
        const DEFAULT_HEAP: D3D12_HEAP_PROPERTIES = D3D12_HEAP_PROPERTIES {
            Type: D3D12_HEAP_TYPE_DEFAULT,
            CPUPageProperty: D3D12_CPU_PAGE_PROPERTY_UNKNOWN,
            MemoryPoolPreference: D3D12_MEMORY_POOL_UNKNOWN,
            CreationNodeMask: 0,
            VisibleNodeMask: 0,
        };
        let create_texture = |device: &ID3D12Device, size: [u32; 2], format: DXGI_FORMAT| -> windows::core::Result<ID3D12Resource> {
            let mut texture: Option<ID3D12Resource> = None;
            unsafe {
                device.CreateCommittedResource(
                    &DEFAULT_HEAP,
                    D3D12_HEAP_FLAG_NONE,
                    &D3D12_RESOURCE_DESC {
                        Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
                        Width: u64::from(size[0]),
                        Height: size[1],
                        DepthOrArraySize: 1,
                        MipLevels: 1,
                        Format: format,
                        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                        Flags: D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
                        ..Default::default()
                    },
                    if size[0] == 2560 {
                        D3D12_RESOURCE_STATE_UNORDERED_ACCESS
                    } else {
                        D3D12_RESOURCE_STATE_ALL_SHADER_RESOURCE
                    },
                    None,
                    &mut texture,
                )?;
            }
            let texture = texture.ok_or_else(|| windows::core::Error::from(windows::Win32::Foundation::E_FAIL))?;
            crate::hostmem::committed(crate::hostmem::Pool::RayTracing, &DEFAULT_HEAP, &texture);
            Ok(texture)
        };
        if NGX.get().is_none() {
            println!("{}", prepare().expect("NGX initialization"));
        }
        assert!(crate::rr::asked() && crate::rr::ready());
        let host = crate::host::host().unwrap();
        let ngx = NGX.get().unwrap();
        let quality = perf_quality(render[0] as f32 / output[0].max(1) as f32);
        let ctx = Context {
            flags: FFX_HDR | FFX_DEPTH_INVERTED,
            max_render: render,
            max_upscale: output,
            feature: Mutex::new(None),
            rr_feature: Mutex::new(None),
            refused: Mutex::new(None),
            fsr: None,
            xess: None,
        };
        for packed in [None, Some(true)] {
            let list = host.new_list().unwrap();
            let feature = {
                let _guard = lock();
                make_feature(ngx, &ctx, list.list.as_raw(), ctx.max_render, ctx.max_upscale, quality, true, packed)
            };
            let f = feature.as_ref().expect("create feature");
            let map = Map { params: f.params as *mut Params, layout: ngx.layout };
            let mut textures = Vec::new();
            for (name, fmt, size) in [
                (c"Color", DXGI_FORMAT_R16G16B16A16_FLOAT, ctx.max_render),
                (c"Output", DXGI_FORMAT_R16G16B16A16_FLOAT, ctx.max_upscale),
                (c"MotionVectors", DXGI_FORMAT_R16G16_FLOAT, ctx.max_render),
                (c"Depth", DXGI_FORMAT_R32_FLOAT, ctx.max_render),
                (c"DLSS.Input.Bias.Current.Color.Mask", DXGI_FORMAT_R8_UNORM, ctx.max_render),
                (c"DLSS.Input.DiffuseAlbedo", DXGI_FORMAT_R16G16B16A16_FLOAT, ctx.max_render),
                (c"DLSS.Input.SpecularAlbedo", DXGI_FORMAT_R16G16B16A16_FLOAT, ctx.max_render),
                (c"GBuffer.Normals", DXGI_FORMAT_R16G16B16A16_FLOAT, ctx.max_render),
            ] {
                if packed.is_none() && textures.len() == 5 {
                    break;
                }
                let tex = create_texture(&host.device, size, fmt).unwrap();
                map.set_resource(name, tex.as_raw());
                textures.push(tex);
            }
            map.set_u32(c"DLSS.Input.Bias.Current.Color.Subrect.Base.X", 0);
            map.set_u32(c"DLSS.Input.Bias.Current.Color.Subrect.Base.Y", 0);
            map.set_f32(c"Jitter.Offset.X", 0.125);
            map.set_f32(c"Jitter.Offset.Y", -0.25);
            map.set_f32(c"Sharpness", 0.0);
            map.set_resource(c"ExposureTexture", std::ptr::null_mut());
            map.set_u32(c"DLSS.Render.Subrect.Dimensions.Width", render[0]);
            map.set_u32(c"DLSS.Render.Subrect.Dimensions.Height", render[1]);
            map.set_i32(c"Reset", 1);
            map.set_f32(c"FrameTimeDeltaInMsec", 16.7);
            map.set_f32(c"DLSS.Pre.Exposure", 1.0);
            map.set_f32(c"DLSS.Exposure.Scale", 1.0);
            map.set_f32(c"MV.Scale.X", 1.0);
            map.set_f32(c"MV.Scale.Y", 1.0);
            let identity = [[1f32, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0], [0.0, 0.0, 1.0, 0.0], [0.0, 0.0, 0.0, 1.0]];
            let proj = view_to_clip([0.1, 1000.0], 1.0, render[0] as f32 / render[1] as f32, true).unwrap();
            if packed.is_some() {
                map.set_pointer(c"WorldToViewMatrix", identity.as_ptr().cast());
                map.set_pointer(c"ViewToClipMatrix", proj.as_ptr().cast());
            }
            let result = unsafe { (ngx.evaluate)(list.list.as_raw(), f.handle as *const c_void, map.params, std::ptr::null()) };
            list.close();
            assert!(succeeded(result), "evaluation failed {result:#x}");
            unsafe {
                let fence: ID3D12Fence = host.device.CreateFence(0, D3D12_FENCE_FLAG_NONE).unwrap();
                host.run_own(&list.list, &fence, 1).unwrap();
                let start = std::time::Instant::now();
                while fence.GetCompletedValue() == 0 {
                    assert!(start.elapsed().as_secs() < 30);
                    std::thread::sleep(std::time::Duration::from_millis(2));
                }
                assert_eq!(fence.GetCompletedValue(), 1);
            }
            list.release();
        }
    }
}

//! The performance panel, in the output's top left corner
//! ([`super::show_in_corner`]): native & frame-gen FPS, frame-time graph,
//! 1% / 0.1% lows & max frame time, process & system CPU %, CPU preparing
//! ms/frame, async-sampled GPU util %, busy %, temperature (C) & power (W),
//! process RAM (GB), VRAM used/budget (GB), active resolution, upscaler,
//! Reflex state, and pipeline compilation progress. Toggled with F9 or
//! shown from the start with `VICTORY_PERF_OVERLAY=1`.
//!
//! Hidden, presents read one atomic here. While shown, slow OS / NVAPI
//! telemetry is sampled asynchronously at ~3 Hz off the render thread so
//! presenting never stalls.

use std::sync::atomic::{AtomicI32, AtomicU32, AtomicU64, Ordering};

/// Toggles of the panel so far, odd while it shows; [`UNREAD`] until the
/// environment was read.
static TOGGLES: AtomicU32 = AtomicU32::new(UNREAD);
const UNREAD: u32 = u32::MAX;

/// [`TOGGLES`], read from the environment the first time.
fn toggles() -> u32 {
    let t = TOGGLES.load(Ordering::Acquire);
    if t != UNREAD {
        return t;
    }
    let on = std::env::var("VICTORY_PERF_OVERLAY").is_ok_and(|v| !matches!(v.trim(), "" | "0"));
    let _ = TOGGLES.compare_exchange(UNREAD, u32::from(on), Ordering::AcqRel, Ordering::Acquire);
    TOGGLES.load(Ordering::Acquire)
}

/// Shows the panel if it is hidden, hides it if it shows.
pub fn toggle() {
    toggles();
    // Under the sampler's lock, so that a panel being made as it is hidden
    // is not shown after.
    let _sampler = sampler::lock();
    if TOGGLES.fetch_add(1, Ordering::AcqRel).wrapping_add(1) % 2 == 0 {
        super::hide_corner();
    }
}

/// Swap chain presents so far, on either path (the title's frames, and
/// frame generation's own with them).
static PRESENTS: AtomicU64 = AtomicU64::new(0);

/// A swap chain present was made.
pub(crate) fn presented() {
    PRESENTS.fetch_add(1, Ordering::Relaxed);
}

/// Frames shown by a present beyond the one it was given: those Streamline's
/// frame generation adds to it.
pub(crate) fn presented_more(n: u64) {
    PRESENTS.fetch_add(n, Ordering::Relaxed);
}

/// Active swap-chain output dimensions (`(width << 32) | height`).
static OUTPUT_SIZE: AtomicU64 = AtomicU64::new(0);
/// Title 3D scene output dimensions (`(width << 32) | height`).
static GAME_SIZE: AtomicU64 = AtomicU64::new(0);

/// Updates the active swap-chain output dimensions.
pub(crate) fn set_output(width: u32, height: u32) {
    OUTPUT_SIZE.store((u64::from(width) << 32) | u64::from(height), Ordering::Relaxed);
}

/// Records the title's 3D scene output resolution for the HUD.
pub fn set_game_resolution(width: u32, height: u32) {
    GAME_SIZE.store((u64::from(width) << 32) | u64::from(height), Ordering::Relaxed);
}

/// Per-second figures from the host frame meter, stored as f32 bits (all-ones before first report).
static BUSY: AtomicU32 = AtomicU32::new(u32::MAX);
static COPIED: AtomicU32 = AtomicU32::new(u32::MAX);
static PREP_MS: AtomicU32 = AtomicU32::new(u32::MAX);

/// Updates per-second GPU busy share, copied MB/frame, and CPU preparing ms/frame.
pub(crate) fn second(busy_percent: f64, copied_mb: f64, prep_ms: f64) {
    BUSY.store((busy_percent as f32).to_bits(), Ordering::Relaxed);
    COPIED.store((copied_mb as f32).to_bits(), Ordering::Relaxed);
    PREP_MS.store((prep_ms as f32).to_bits(), Ordering::Relaxed);
}

/// Asynchronous OS & NVAPI telemetry (tenths of % for CPU, raw u32/i32 for GPU).
static CPU_PROC_X10: AtomicU32 = AtomicU32::new(u32::MAX);
static CPU_SYS_X10: AtomicU32 = AtomicU32::new(u32::MAX);
static GPU_UTIL: AtomicU32 = AtomicU32::new(u32::MAX);
static GPU_TEMP_C: AtomicI32 = AtomicI32::new(i32::MIN);
static GPU_POWER_MW: AtomicU32 = AtomicU32::new(u32::MAX);

pub(crate) use sampler::frame;

mod telemetry {
    use std::ffi::c_void;
    use std::sync::Once;
    use std::sync::atomic::Ordering::Relaxed;
    use std::time::{Duration, Instant};

    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
    use windows_sys::Win32::System::SystemInformation::{GetSystemInfo, SYSTEM_INFO};
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetProcessTimes, GetSystemTimes};

    use super::{CPU_PROC_X10, CPU_SYS_X10, GPU_POWER_MW, GPU_TEMP_C, GPU_UTIL, TOGGLES};

    const SAMPLE_INTERVAL: Duration = Duration::from_millis(333);

    pub(super) fn ensure_started() {
        static STARTED: Once = Once::new();
        STARTED.call_once(|| {
            let _ = std::thread::Builder::new()
                .name("victory-perf-telemetry".into())
                .spawn(run);
        });
    }

    fn ft_to_100ns(ft: FILETIME) -> u64 {
        (u64::from(ft.dwHighDateTime) << 32) | u64::from(ft.dwLowDateTime)
    }

    struct NvApi {
        gpu: *mut c_void,
        pstates: Option<unsafe extern "C" fn(*mut c_void, *mut u8) -> i32>,
        thermal: Option<unsafe extern "C" fn(*mut c_void, u32, *mut u8) -> i32>,
        power: Option<unsafe extern "C" fn(*mut c_void, *mut u8) -> i32>,
    }

    impl NvApi {
        fn open() -> Option<Self> {
            type QueryFn = unsafe extern "C" fn(u32) -> *mut c_void;
            type InitFn = unsafe extern "C" fn() -> i32;
            type EnumFn = unsafe extern "C" fn(*mut *mut c_void, *mut u32) -> i32;

            const ID_INIT: u32 = 0x0150_E828;
            const ID_ENUM_GPUS: u32 = 0xE5AC_921F;
            const ID_DYNAMIC_PSTATES: u32 = 0x60DE_D2ED;
            const ID_THERMAL_SETTINGS: u32 = 0xE364_0A56;
            const ID_POWER_TOPOLOGY: u32 = 0xEDCF_624E;

            let name: Vec<u16> = "nvapi64.dll\0".encode_utf16().collect();
            // SAFETY: constant NUL-terminated DLL name.
            let module = unsafe { LoadLibraryW(name.as_ptr()) };
            if module.is_null() {
                return None;
            }
            // SAFETY: standard NVAPI entry export.
            let query_ptr = unsafe { GetProcAddress(module, c"nvapi_QueryInterface".as_ptr().cast()) }?;
            // SAFETY: matches `nvapi_QueryInterface` signature.
            let query: QueryFn = unsafe { std::mem::transmute(query_ptr) };

            let init_ptr = unsafe { query(ID_INIT) };
            let enum_ptr = unsafe { query(ID_ENUM_GPUS) };
            if init_ptr.is_null() || enum_ptr.is_null() {
                return None;
            }
            // SAFETY: valid NVAPI function pointers checked non-null.
            let init: InitFn = unsafe { std::mem::transmute(init_ptr) };
            if unsafe { init() } != 0 {
                return None;
            }
            let enum_gpus: EnumFn = unsafe { std::mem::transmute(enum_ptr) };
            let mut gpus = [std::ptr::null_mut(); 64];
            let mut count = 0u32;
            if unsafe { enum_gpus(gpus.as_mut_ptr(), &mut count) } != 0 || count == 0 || gpus[0].is_null() {
                return None;
            }

            let resolve = |id: u32| -> *mut c_void { unsafe { query(id) } };
            let pstates_ptr = resolve(ID_DYNAMIC_PSTATES);
            let thermal_ptr = resolve(ID_THERMAL_SETTINGS);
            let power_ptr = resolve(ID_POWER_TOPOLOGY);

            Some(Self {
                gpu: gpus[0],
                // SAFETY: non-null pointers correspond to their fixed NVAPI interface IDs.
                pstates: (!pstates_ptr.is_null()).then(|| unsafe { std::mem::transmute(pstates_ptr) }),
                thermal: (!thermal_ptr.is_null()).then(|| unsafe { std::mem::transmute(thermal_ptr) }),
                power: (!power_ptr.is_null()).then(|| unsafe { std::mem::transmute(power_ptr) }),
            })
        }

        fn sample(&self) {
            if let Some(f) = self.pstates {
                let mut buf = [0u8; 72];
                buf[0..4].copy_from_slice(&((1u32 << 16) | 72).to_le_bytes());
                // SAFETY: `buf` matches NV_GPU_DYNAMIC_PSTATES_INFO_EX_VER1 layout.
                if unsafe { f(self.gpu, buf.as_mut_ptr()) } == 0 {
                    let present = u32::from_le_bytes(buf[8..12].try_into().unwrap_or([0; 4]));
                    if present & 1 != 0 {
                        let util = u32::from_le_bytes(buf[12..16].try_into().unwrap_or([0; 4]));
                        GPU_UTIL.store(util.min(100), Relaxed);
                    }
                }
            }
            if let Some(f) = self.thermal {
                let mut buf = [0u8; 68];
                buf[0..4].copy_from_slice(&((2u32 << 16) | 68).to_le_bytes());
                // SAFETY: `buf` matches NV_GPU_THERMAL_SETTINGS_VER2 layout; 15 = NVAPI_THERMAL_TARGET_ALL.
                if unsafe { f(self.gpu, 15, buf.as_mut_ptr()) } == 0 {
                    let cnt = u32::from_le_bytes(buf[4..8].try_into().unwrap_or([0; 4]));
                    if cnt >= 1 {
                        let temp = i32::from_le_bytes(buf[20..24].try_into().unwrap_or([0; 4]));
                        GPU_TEMP_C.store(temp, Relaxed);
                    }
                }
            }
            if let Some(f) = self.power {
                let mut buf = [0u8; 72];
                buf[0..4].copy_from_slice(&((1u32 << 16) | 72).to_le_bytes());
                // SAFETY: `buf` matches NV_GPU_CLIENT_POWER_TOPOLOGY_STATUS_VER1 layout.
                if unsafe { f(self.gpu, buf.as_mut_ptr()) } == 0 {
                    let cnt = u32::from_le_bytes(buf[4..8].try_into().unwrap_or([0; 4])).min(4);
                    let mut max_mw = 0u32;
                    for i in 0..cnt as usize {
                        let off = 8 + i * 16 + 8;
                        let mw = u32::from_le_bytes(buf[off..off + 4].try_into().unwrap_or([0; 4]));
                        max_mw = max_mw.max(mw);
                    }
                    if cnt > 0 && max_mw > 0 {
                        GPU_POWER_MW.store(max_mw, Relaxed);
                    }
                }
            }
        }
    }

    fn run() {
        let mut sys_info = SYSTEM_INFO::default();
        // SAFETY: valid out pointer.
        unsafe { GetSystemInfo(&mut sys_info) };
        let cpus = f64::from(sys_info.dwNumberOfProcessors.max(1));
        let nvapi = NvApi::open();

        let zero = FILETIME { dwLowDateTime: 0, dwHighDateTime: 0 };
        let mut prev_wall = Instant::now();

        let read_cpu = || -> (u64, u64, u64, u64) {
            let (mut c, mut e, mut k, mut u) = (zero, zero, zero, zero);
            // SAFETY: valid out pointers for current process.
            let ok_p = unsafe { GetProcessTimes(GetCurrentProcess(), &mut c, &mut e, &mut k, &mut u) };
            let proc_total = if ok_p != 0 { ft_to_100ns(k) + ft_to_100ns(u) } else { 0 };
            let (mut idle, mut kern, mut user) = (zero, zero, zero);
            // SAFETY: valid out pointers.
            let ok_s = unsafe { GetSystemTimes(&mut idle, &mut kern, &mut user) };
            if ok_s != 0 {
                (proc_total, ft_to_100ns(idle), ft_to_100ns(kern), ft_to_100ns(user))
            } else {
                (proc_total, 0, 0, 0)
            }
        };

        let (mut prev_proc_100ns, mut prev_sys_idle, mut prev_sys_kern, mut prev_sys_user) =
            read_cpu();

        loop {
            std::thread::sleep(SAMPLE_INTERVAL);
            if TOGGLES.load(Relaxed) % 2 == 0 {
                continue;
            }
            let now = Instant::now();
            let wall_100ns = now.duration_since(prev_wall).as_nanos() as f64 / 100.0;
            prev_wall = now;
            let (p1, i1, k1, u1) = read_cpu();
            if wall_100ns > 0.0 && p1 >= prev_proc_100ns {
                let pct = ((p1 - prev_proc_100ns) as f64 / (wall_100ns * cpus) * 100.0).clamp(0.0, 100.0);
                CPU_PROC_X10.store((pct * 10.0).round() as u32, Relaxed);
            }
            prev_proc_100ns = p1;

            let dk = k1.saturating_sub(prev_sys_kern);
            let du = u1.saturating_sub(prev_sys_user);
            let di = i1.saturating_sub(prev_sys_idle);
            let total = dk + du;
            if total > 0 {
                let busy = total.saturating_sub(di) as f64 / total as f64 * 100.0;
                CPU_SYS_X10.store((busy.clamp(0.0, 100.0) * 10.0).round() as u32, Relaxed);
            }
            prev_sys_idle = i1;
            prev_sys_kern = k1;
            prev_sys_user = u1;

            if let Some(nv) = &nvapi {
                nv.sample();
            }
        }
    }
}

mod sampler {
    use std::collections::VecDeque;
    use std::sync::{Mutex, MutexGuard};
    use std::time::{Duration, Instant};

    use super::super::{Band, Panel, Row, Span, Tone};
    use super::{
        BUSY, CPU_PROC_X10, CPU_SYS_X10, GAME_SIZE, GPU_POWER_MW, GPU_TEMP_C, GPU_UTIL, OUTPUT_SIZE, PREP_MS,
        PRESENTS, TOGGLES, telemetry, toggles,
    };
    use crate::hostmem::{Place, Pool};
    use std::sync::atomic::Ordering;

    /// The panel's width in characters (`COLUMNS * 9 px` at 1x).
    const COLUMNS: u16 = 36;
    const GRAPH: usize = COLUMNS as usize * 4;
    /// How often the panel is regenerated.
    const REFRESH: Duration = Duration::from_millis(250);
    const RATE_OVER_MS: f32 = 1000.0;
    const LOWS_OVER_MS: f32 = 60_000.0;
    const LOWS_LEAST: usize = 100;
    const PRESENT_SAMPLES: usize = 5;

    pub(super) struct Sampler {
        toggles: u32,
        last: Instant,
        times: VecDeque<f32>,
        minute: VecDeque<f32>,
        minute_ms: f32,
        refreshed: Option<Instant>,
        presents: VecDeque<(Instant, u64)>,
    }

    static SAMPLER: Mutex<Option<Sampler>> = Mutex::new(None);

    pub(super) fn lock() -> MutexGuard<'static, Option<Sampler>> {
        SAMPLER.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// One of the title's frames reached the host's present (on either path).
    pub(crate) fn frame() {
        if toggles() % 2 == 0 {
            return;
        }
        telemetry::ensure_started();
        let mut held = lock();
        let t = TOGGLES.load(Ordering::Acquire);
        if t % 2 == 0 {
            return;
        }
        let now = Instant::now();
        if held.as_ref().is_none_or(|s| s.toggles != t) {
            *held = Some(Sampler {
                toggles: t,
                last: now,
                times: VecDeque::with_capacity(GRAPH + 1),
                minute: VecDeque::new(),
                minute_ms: 0.0,
                refreshed: None,
                presents: VecDeque::with_capacity(PRESENT_SAMPLES + 1),
            });
        }
        let s = held.as_mut().expect("made above");
        if s.refreshed.is_some() {
            let ms = now.duration_since(s.last).as_secs_f32() * 1000.0;
            s.times.push_back(ms);
            if s.times.len() > GRAPH {
                s.times.pop_front();
            }
            s.minute.push_back(ms);
            s.minute_ms += ms;
            while s.minute.len() > 1 && s.minute_ms - s.minute[0] >= LOWS_OVER_MS {
                s.minute_ms -= s.minute.pop_front().unwrap_or(0.0);
            }
        }
        s.last = now;
        if s.refreshed.is_some_and(|at| now.duration_since(at) < REFRESH) {
            return;
        }
        s.refreshed = Some(now);
        s.presents.push_back((now, PRESENTS.load(Ordering::Relaxed)));
        if s.presents.len() > PRESENT_SAMPLES {
            s.presents.pop_front();
        }
        super::super::show_in_corner(s.panel());
    }

    fn span(column: u16, text: impl Into<String>, tone: Tone) -> Span {
        Span { column, text: text.into(), tone }
    }

    fn right(text: impl Into<String>, tone: Tone) -> Span {
        let text = text.into();
        span(COLUMNS.saturating_sub(text.chars().count() as u16), text, tone)
    }

    fn line(label: &str, value: impl Into<String>, tone: Tone) -> Row {
        Row { band: Band::Plain, spans: vec![span(0, label, Tone::Dim), right(value, tone)] }
    }

    fn rule() -> Row {
        Row { band: Band::Rule, spans: Vec::new() }
    }

    fn rate_and_time(ms: f32) -> String {
        let time = if ms < 99.95 { format!("{ms:.1}") } else { format!("{ms:.0}") };
        format!("{:>3.0} fps {time:>5} ms", 1000.0 / ms.max(0.001))
    }

    fn gb(bytes: u64) -> f64 {
        bytes as f64 / f64::from(1u32 << 30)
    }

    fn pool_colour(pool: Pool) -> [u8; 3] {
        match pool {
            Pool::Streamed => [255, 82, 142],
            Pool::Textures => [120, 200, 130],
            Pool::Copies => [186, 132, 248],
            Pool::FedHeap => [240, 190, 110],
            Pool::Geometry => [116, 192, 245],
            Pool::RayTracing => [255, 130, 168],
            Pool::Bind => [156, 224, 178],
            Pool::FrameGen => [228, 120, 208],
            Pool::Sharpen => [246, 170, 118],
            Pool::Upload => [164, 184, 124],
            Pool::ReadBack => [191, 176, 194],
            Pool::Diagnostics => [146, 142, 178],
            Pool::AliasPool => [232, 208, 132],
        }
    }

    const FREE: [u8; 3] = [74, 58, 88];
    const UNNAMED: [u8; 3] = [54, 42, 66];

    fn vram_bar(rows: &mut Vec<Row>, budget: u64, used: u64) {
        let a = crate::hostmem::now();
        let mut parts: Vec<(u64, [u8; 3])> =
            a.largest(Place::Card).into_iter().map(|(p, bytes)| (bytes, pool_colour(p))).collect();
        if a.free[Place::Card as usize] > 0 {
            parts.push((a.free[Place::Card as usize], FREE));
        }
        parts.sort_by_key(|&(bytes, _)| std::cmp::Reverse(bytes));
        let named = a.total(Place::Card);
        let unnamed = used.saturating_sub(named);
        let scale = budget.max(used).max(named).max(1);
        let share = |bytes: u64| (u128::from(bytes) * u128::from(u16::MAX) / u128::from(scale)) as u16;
        let stacked: Vec<(u16, [u8; 3])> =
            parts.into_iter().map(|(bytes, c)| (share(bytes), c)).chain([(share(unnamed), UNNAMED)]).collect();
        rows.push(Row { band: Band::Meter { parts: stacked, mark: Some(share(budget)), thick: 4 }, spans: Vec::new() });
    }

    impl Sampler {
        fn panel(&self) -> Panel {
            let (fg_mult, fg_backend) = crate::dlssfg::hud_status();
            let fg_on = fg_mult > 1;
            let shown = match (self.presents.front(), self.presents.back()) {
                (Some(&(t0, c0)), Some(&(t1, c1))) if fg_on && t1 > t0 => {
                    Some((c1 - c0) as f64 / t1.duration_since(t0).as_secs_f64())
                }
                _ => None,
            };

            let (mut n, mut sum) = (0u32, 0.0f32);
            for &ms in self.times.iter().rev() {
                if sum >= RATE_OVER_MS {
                    break;
                }
                (n, sum) = (n + 1, sum + ms);
            }
            let longest = self.times.iter().copied().fold(0.0f32, f32::max);

            let mut rows = vec![Row {
                band: Band::Title,
                spans: vec![span(0, "OCEAN DRIVE", Tone::Value), right("BENCHMARK", Tone::Dim)],
            }];

            let mut head = Vec::new();
            if n > 0 {
                let rate = format!("{:.0}", n as f32 * 1000.0 / sum);
                let mut after = rate.chars().count() as u16 * 2 + 1;
                head.push(span(0, rate, Tone::Heading));
                if let Some(shown) = shown {
                    let shown_txt = format!("({shown:.0})");
                    let width = shown_txt.chars().count() as u16;
                    head.push(span(after, shown_txt, Tone::Now));
                    after += width + 1;
                }
                head.push(span(after, "fps", Tone::Dim));
                head.push(right(format!("{:.1} ms", sum / n as f32), Tone::Value));
            } else {
                head.push(span(0, "-", Tone::Dim));
                head.push(span(3, "fps", Tone::Dim));
            }
            rows.push(Row { band: Band::Head, spans: head });

            if fg_on {
                let fg_text = match shown {
                    Some(s) => format!("{fg_mult}x {fg_backend}  {s:.0} fps"),
                    None => format!("{fg_mult}x {fg_backend}"),
                };
                rows.push(line("Frame Gen", fg_text, Tone::Now));
            } else {
                rows.push(line("Frame Gen", "Off", Tone::Dim));
            }

            let mut sorted: Vec<f32> = self.times.iter().copied().collect();
            sorted.sort_by(f32::total_cmp);
            let median = sorted.get(sorted.len() / 2).copied().unwrap_or(0.0);
            let top = longest.max(1000.0 / 30.0);
            let bars = self
                .times
                .iter()
                .map(|&ms| {
                    let tone = if ms > 1.5 * median { Tone::Value } else { Tone::Now };
                    ((ms / top * 255.0).clamp(0.0, 255.0) as u8, tone)
                })
                .collect();
            rows.push(Row { band: Band::Bars(bars), spans: Vec::new() });

            let mut slowest: Vec<f32> = self.minute.iter().copied().collect();
            slowest.sort_by(|a, b| b.total_cmp(a));
            let low = |share: f32| {
                let k = ((slowest.len() as f32 * share).ceil() as usize).max(1);
                slowest[..k].iter().sum::<f32>() / k as f32
            };
            if slowest.len() >= LOWS_LEAST {
                let low1 = low(0.01);
                let low01 = low(0.001);
                rows.push(line(
                    "1% / 0.1%",
                    format!("{:.0} / {:.0} fps", 1000.0 / low1.max(0.001), 1000.0 / low01.max(0.001)),
                    Tone::Text,
                ));
                rows.push(line("Max frame", rate_and_time(slowest[0]), Tone::Dim));
            } else {
                rows.push(line("1% / 0.1%", "-", Tone::Dim));
                rows.push(line("Max frame", "-", Tone::Dim));
            }

            rows.push(rule());

            let cpu_proc = CPU_PROC_X10.load(Ordering::Relaxed);
            let cpu_sys = CPU_SYS_X10.load(Ordering::Relaxed);
            let cpu_str = match (cpu_proc, cpu_sys) {
                (p, s) if p != u32::MAX && s != u32::MAX => {
                    format!("{:.0}% app / {:.0}% sys", p as f32 / 10.0, s as f32 / 10.0)
                }
                (p, _) if p != u32::MAX => format!("{:.0}% app", p as f32 / 10.0),
                _ => "-".to_owned(),
            };
            rows.push(line("CPU", cpu_str, Tone::Text));

            let prep = f32::from_bits(PREP_MS.load(Ordering::Relaxed));
            if !prep.is_nan() {
                let prep_tone = if prep > 8.0 { Tone::Value } else { Tone::Now };
                rows.push(line("CPU prep", format!("{prep:.1} ms/frame"), prep_tone));
            }

            let util = GPU_UTIL.load(Ordering::Relaxed);
            let busy = f32::from_bits(BUSY.load(Ordering::Relaxed));
            let gpu_str = match (util != u32::MAX, !busy.is_nan()) {
                (true, true) => format!("{util}% util  {busy:.0}% busy"),
                (true, false) => format!("{util}% util"),
                (false, true) => format!("{busy:.0}% busy"),
                (false, false) => "-".to_owned(),
            };
            rows.push(line("GPU", gpu_str, Tone::Text));

            let temp = GPU_TEMP_C.load(Ordering::Relaxed);
            let power_mw = GPU_POWER_MW.load(Ordering::Relaxed);
            if temp != i32::MIN || power_mw != u32::MAX {
                let tp = match (temp != i32::MIN, power_mw != u32::MAX) {
                    (true, true) => format!("{temp} C  {:.0} W", power_mw as f32 / 1000.0),
                    (true, false) => format!("{temp} C"),
                    (false, true) => format!("{:.0} W", power_mw as f32 / 1000.0),
                    (false, false) => String::new(),
                };
                rows.push(line("GPU therm/pwr", tp, Tone::Dim));
            }

            rows.push(rule());

            rows.push(line("RAM", format!("{:.1} GB", gb(crate::host::private_resident())), Tone::Text));
            if let Some(g) = crate::host::host().and_then(|h| h.video_memory_groups()) {
                let tone = if g[0][1] > g[0][0] { Tone::Value } else { Tone::Now };
                rows.push(line("VRAM", format!("{:.1} / {:.1} GB", gb(g[0][1]), gb(g[0][0])), tone));
                vram_bar(&mut rows, g[0][0], g[0][1]);
            }

            rows.push(rule());

            let game_packed = GAME_SIZE.load(Ordering::Relaxed);
            let out_packed = if game_packed != 0 { game_packed } else { OUTPUT_SIZE.load(Ordering::Relaxed) };
            let out_w = (out_packed >> 32) as u32;
            let out_h = (out_packed & 0xFFFF_FFFF) as u32;
            let (up_kind, up_scale, sizes) = crate::dlss::hud_info();
            let res_str = match (out_w > 0 && out_h > 0, sizes) {
                (true, Some((ren, _))) if up_kind != "Game TAAU" && (ren[0] != out_w || ren[1] != out_h) => {
                    format!("{}x{} -> {}x{}", ren[0], ren[1], out_w, out_h)
                }
                (true, _) => format!("{out_w}x{out_h}"),
                (false, Some((ren, ups))) if ren != ups => format!("{}x{} -> {}x{}", ren[0], ren[1], ups[0], ups[1]),
                (false, Some((_, ups))) => format!("{}x{}", ups[0], ups[1]),
                (false, None) => "-".to_owned(),
            };
            rows.push(line("Resolution", res_str, Tone::Text));

            let up_str = if up_kind == "Game TAAU" {
                "Game TAAU".to_owned()
            } else if up_scale > 0.0 && up_scale <= 1.01 {
                format!("{up_kind} ({:.0}%)", up_scale * 100.0)
            } else {
                up_kind.to_owned()
            };
            let up_tone = if up_kind == "Game TAAU" { Tone::Text } else { Tone::Value };
            rows.push(line("Upscaler", up_str, up_tone));

            let reflex = crate::reflex::hud_label();
            rows.push(line("Reflex", reflex, if reflex == "Off" { Tone::Dim } else { Tone::Now }));

            let [made, loaded, making, waiting] = crate::pipeline::host_counts();
            if waiting > 0 {
                rows.push(line("Pipelines", format!("{}", made + loaded), Tone::Dim));
                rows.push(line(
                    "Compiling",
                    format!("{making} now, {} queued", waiting.saturating_sub(making)),
                    Tone::Value,
                ));
            } else {
                rows.push(line("Pipelines", format!("{}", made + loaded), Tone::Dim));
            }

            Panel { columns: COLUMNS, rows }
        }
    }
}

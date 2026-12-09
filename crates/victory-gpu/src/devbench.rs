//! Live Dev Bench & Hot-Reload HTTP controller (`VICTORY_DEV_BENCH=<port>`).
//!
//! Completely inactive with zero runtime cost when `VICTORY_DEV_BENCH` is unset.
//! When enabled, listens on `127.0.0.1:<port>` (or the explicit `<host>:<port>`
//! given) and exposes:
//! - `GET  /status`         — current frame, draws/frame, in_world, loaded/refused replacements
//! - `POST /reload`         — live `.dxil` hot-reload from `VICTORY_SHADER_REPLACE`
//! - `POST /measure`        — clean uninstrumented FPS window + optional `cardzones` window
//! - `POST /capture`        — deterministic full-resolution backbuffer PNG capture
//! - `POST /dump-pipelines` — dump used pipeline keys for `VICTORY_PREWARM_MODE=file:<path>`
//! - `POST /exit`           — gracefully terminate process (`exit(0)`, flushes PGO/atexit)

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Condvar, Mutex, Once};
use std::time::{Duration, Instant};

static ACTIVE: AtomicBool = AtomicBool::new(false);
static LAST_FRAME: AtomicU64 = AtomicU64::new(0);
static LAST_DRAWS: AtomicU64 = AtomicU64::new(0);
static CAPTURE_PENDING: AtomicBool = AtomicBool::new(false);

struct CaptureJob {
    path: PathBuf,
    done: Option<Result<(u64, u32, u32), String>>,
}

static CAPTURE_LOCK: Mutex<Option<CaptureJob>> = Mutex::new(None);
static CAPTURE_CV: Condvar = Condvar::new();

static RELOAD_LOCK: Mutex<u64> = Mutex::new(0);
static RELOAD_CV: Condvar = Condvar::new();

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MeasurePhase {
    Idle,
    Warmup,
    Clean,
    CardZones,
    Done,
}

struct MeasureState {
    phase: MeasurePhase,
    warmup_left: u32,
    clean_left: u32,
    card_left: u32,
    last_ts: Option<Instant>,
    clean_ms: Vec<f64>,
    clean_draws: Vec<u64>,
    card_snapshot: Option<crate::cardzones::CardSnapshot>,
}

impl MeasureState {
    const fn new() -> Self {
        Self {
            phase: MeasurePhase::Idle,
            warmup_left: 0,
            clean_left: 0,
            card_left: 0,
            last_ts: None,
            clean_ms: Vec::new(),
            clean_draws: Vec::new(),
            card_snapshot: None,
        }
    }
}

static MEASURE_LOCK: Mutex<MeasureState> = Mutex::new(MeasureState::new());
static MEASURE_CV: Condvar = Condvar::new();

/// Starts the dev-bench HTTP server once if `VICTORY_DEV_BENCH` is set.
pub(crate) fn init() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        let Some(raw) = std::env::var("VICTORY_DEV_BENCH").ok().map(|s| s.trim().to_owned()).filter(|s| !s.is_empty())
        else {
            return;
        };
        if matches!(raw.to_ascii_lowercase().as_str(), "0" | "off" | "false") {
            return;
        }
        let addr = if raw.contains(':') { raw } else { format!("127.0.0.1:{raw}") };
        match TcpListener::bind(&addr) {
            Ok(listener) => {
                ACTIVE.store(true, Ordering::Release);
                tracing::info!(addr = %addr, "devbench: HTTP controller listening");
                let _ = std::thread::Builder::new()
                    .name("victory-devbench".into())
                    .spawn(move || serve(listener));
            }
            Err(e) => {
                tracing::warn!(addr = %addr, error = %e, "devbench: failed to bind HTTP controller");
            }
        }
    });
}

/// Fast-path check for `capture::wanted`.
#[inline(always)]
pub(crate) fn capture_wanted() -> bool {
    ACTIVE.load(Ordering::Relaxed) && CAPTURE_PENDING.load(Ordering::Relaxed)
}

/// Called from `capture::save_read_back` when a backbuffer readback completes.
pub(crate) fn on_capture_readback(
    frame: u64,
    width: u32,
    height: u32,
    pitch: usize,
    bgra: bool,
    rows: &[u8],
) {
    if !CAPTURE_PENDING.load(Ordering::Relaxed) {
        return;
    }
    let path = {
        let guard = CAPTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let Some(job) = guard.as_ref() else {
            CAPTURE_PENDING.store(false, Ordering::Release);
            return;
        };
        if job.done.is_some() {
            return;
        }
        job.path.clone()
    };
    let res = crate::capture::write_full_png(&path, width, height, pitch, bgra, rows).map(|()| (frame, width, height));
    let mut guard = CAPTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(job) = guard.as_mut() {
        job.done = Some(res);
    }
    CAPTURE_PENDING.store(false, Ordering::Release);
    CAPTURE_CV.notify_all();
}

/// Called once per presented frame from `host.rs::present()`.
/// Zero overhead when `VICTORY_DEV_BENCH` is unset.
#[inline(always)]
pub(crate) fn on_present(frame: u64, draws: u64) {
    if !ACTIVE.load(Ordering::Relaxed) {
        return;
    }
    on_present_active(frame, draws);
}

#[cold]
fn on_present_active(frame: u64, draws: u64) {
    LAST_FRAME.store(frame, Ordering::Relaxed);
    LAST_DRAWS.store(draws, Ordering::Relaxed);

    // 1. Apply any staged live PSO reloads cleanly at this frame boundary.
    let applied = crate::pipeline::make::apply_pending_reloads();
    if applied > 0 {
        let mut epoch = RELOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        *epoch += 1;
        RELOAD_CV.notify_all();
    }

    // 2. Advance any active measurement window.
    let mut m = MEASURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let now = Instant::now();
    match m.phase {
        MeasurePhase::Idle | MeasurePhase::Done => {}
        MeasurePhase::Warmup => {
            if m.warmup_left > 0 {
                m.warmup_left -= 1;
            }
            if m.warmup_left == 0 {
                m.last_ts = Some(now);
                if m.clean_left > 0 {
                    m.phase = MeasurePhase::Clean;
                } else if m.card_left > 0 {
                    crate::cardzones::reset_window();
                    crate::cardzones::set_dynamic_times(true);
                    m.phase = MeasurePhase::CardZones;
                } else {
                    m.phase = MeasurePhase::Done;
                    MEASURE_CV.notify_all();
                }
            }
        }
        MeasurePhase::Clean => {
            if let Some(prev) = m.last_ts.replace(now) {
                m.clean_ms.push(now.duration_since(prev).as_secs_f64() * 1000.0);
                m.clean_draws.push(draws);
            }
            if m.clean_left > 0 {
                m.clean_left -= 1;
            }
            if m.clean_left == 0 {
                if m.card_left > 0 {
                    crate::cardzones::reset_window();
                    crate::cardzones::set_dynamic_times(true);
                    m.phase = MeasurePhase::CardZones;
                } else {
                    m.phase = MeasurePhase::Done;
                    MEASURE_CV.notify_all();
                }
            }
        }
        MeasurePhase::CardZones => {
            if m.card_left > 0 {
                m.card_left -= 1;
            }
            if m.card_left == 0 {
                crate::cardzones::set_dynamic_times(false);
                m.card_snapshot = Some(crate::cardzones::snapshot_window());
                m.phase = MeasurePhase::Done;
                MEASURE_CV.notify_all();
            }
        }
    }
}

fn serve(listener: TcpListener) {
    for stream in listener.incoming().flatten() {
        let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
        let _ = stream.set_write_timeout(Some(Duration::from_secs(30)));
        handle_connection(stream);
    }
}

fn handle_connection(mut stream: TcpStream) {
    let mut reader = BufReader::new(match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });
    let mut req_line = String::new();
    if reader.read_line(&mut req_line).is_err() || req_line.is_empty() {
        return;
    }
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("/");

    let mut content_len = 0usize;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line).is_err() {
            return;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            break;
        }
        if let Some((k, v)) = trimmed.split_once(':')
            && k.eq_ignore_ascii_case("content-length")
        {
            content_len = v.trim().parse().unwrap_or(0).min(1024 * 1024);
        }
    }
    let mut body = vec![0u8; content_len];
    if content_len > 0 && reader.read_exact(&mut body).is_err() {
        return;
    }
    let body_str = String::from_utf8_lossy(&body);

    let exiting = (method, path) == ("POST", "/exit");
    let (status, json) = match (method, path) {
        ("GET", "/status") => (200, handle_status()),
        ("POST", "/reload") => (200, handle_reload(&body_str)),
        ("POST", "/measure") => (200, handle_measure(&body_str)),
        ("POST", "/capture") => handle_capture(&body_str),
        ("POST", "/dump-pipelines") => handle_dump_pipelines(&body_str),
        ("POST", "/exit") => {
            let resp = match flush_pgo_profile() {
                Some(rc) => format!(r#"{{"exiting":true,"pgo_rc":{rc}}}"#),
                None => r#"{"exiting":true}"#.to_owned(),
            };
            (200, resp)
        }
        _ => (404, r#"{"error":"not found"}"#.to_owned()),
    };

    let reason = if status == 200 { "OK" } else if status == 400 { "Bad Request" } else if status == 404 { "Not Found" } else { "Internal Server Error" };
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{json}",
        json.len()
    );
    let _ = stream.write_all(resp.as_bytes());
    let _ = stream.flush();
    if exiting {
        // Yield briefly so the HTTP client receives the 200 OK before CRT atexit flushes profiles.
        std::thread::spawn(|| {
            std::thread::sleep(Duration::from_millis(50));
            std::process::exit(0);
        });
    }
}

#[allow(unexpected_cfgs)]
fn flush_pgo_profile() -> Option<i32> {
    #[cfg(pgo_gen)]
    {
        // SAFETY: linked by `rustc -Cprofile-generate` when `--cfg pgo_gen` is set;
        // flush before `std::process::exit(0)` so title/driver teardown cannot drop `.profraw`.
        unsafe extern "C" {
            fn __llvm_profile_write_file() -> core::ffi::c_int;
        }
        return Some(unsafe { __llvm_profile_write_file() });
    }
    #[cfg(not(pgo_gen))]
    None
}

fn handle_status() -> String {
    let frame = LAST_FRAME.load(Ordering::Relaxed);
    let draws = LAST_DRAWS.load(Ordering::Relaxed);
    let in_world = draws >= 500;
    let (loaded, refused) = crate::shader_replace::stats();
    let used_pipelines = crate::pipeline::make::used_pipeline_keys().len();
    format!(
        r#"{{"frame":{frame},"draws":{draws},"in_world":{in_world},"loaded_replacements":{loaded},"refused_count":{refused},"used_pipelines":{used_pipelines}}}"#
    )
}

fn handle_reload(body: &str) -> String {
    let started = Instant::now();
    let filter = parse_json_string_array(body, "hashes");
    let summary = match crate::shader_replace::reload(filter.as_deref()) {
        Ok(s) => s,
        Err(e) => {
            return format!(
                r#"{{"reloaded_hashes":[],"rebuilt_psos":0,"refused_count":0,"elapsed_ms":{},"errors":[{}]}}"#,
                started.elapsed().as_millis(),
                json_str(&e)
            );
        }
    };

    let gen_before = *RELOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let report = crate::pipeline::make::reload_shaders(&summary.changed);

    // Wait for the next frame boundary to atomically swap the rebuilt PSOs.
    if report.rebuilt_psos > 0 {
        let mut guard = RELOAD_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let deadline = Instant::now() + Duration::from_secs(5);
        while *guard == gen_before {
            let rem = deadline.saturating_duration_since(Instant::now());
            if rem.is_zero() {
                break;
            }
            let (g, _) = RELOAD_CV.wait_timeout(guard, rem).unwrap_or_else(|e| e.into_inner());
            guard = g;
        }
    }

    let hashes_json: Vec<String> = summary
        .changed
        .iter()
        .map(|(h, st)| json_str(&format!("{h}.{st}")))
        .collect();
    let errors_json: Vec<String> = report.errors.iter().map(|e| json_str(e)).collect();
    format!(
        r#"{{"reloaded_hashes":[{}],"rebuilt_psos":{},"refused_count":{},"elapsed_ms":{},"errors":[{}]}}"#,
        hashes_json.join(","),
        report.rebuilt_psos,
        summary.refused_count,
        started.elapsed().as_millis(),
        errors_json.join(",")
    )
}

fn handle_measure(body: &str) -> String {
    let warmup = parse_json_u64(body, "warmup_frames").unwrap_or(30) as u32;
    let clean = parse_json_u64(body, "clean_frames").unwrap_or(120) as u32;
    let card = parse_json_u64(body, "card_frames").unwrap_or(60) as u32;

    {
        let mut m = MEASURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        m.warmup_left = warmup;
        m.clean_left = clean;
        m.card_left = card;
        m.last_ts = None;
        m.clean_ms.clear();
        m.clean_draws.clear();
        m.card_snapshot = None;
        crate::cardzones::set_dynamic_times(false);
        if warmup > 0 {
            m.phase = MeasurePhase::Warmup;
        } else if clean > 0 {
            m.phase = MeasurePhase::Clean;
        } else if card > 0 {
            crate::cardzones::reset_window();
            crate::cardzones::set_dynamic_times(true);
            m.phase = MeasurePhase::CardZones;
        } else {
            m.phase = MeasurePhase::Done;
        }
    }

    let mut m = MEASURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let deadline = Instant::now() + Duration::from_secs(120);
    while m.phase != MeasurePhase::Done {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            crate::cardzones::set_dynamic_times(false);
            m.phase = MeasurePhase::Idle;
            return r#"{"error":"measure timed out waiting for frames"}"#.to_owned();
        }
        let (g, _) = MEASURE_CV.wait_timeout(m, rem).unwrap_or_else(|e| e.into_inner());
        m = g;
    }

    let mut ms = std::mem::take(&mut m.clean_ms);
    let draws = std::mem::take(&mut m.clean_draws);
    let card_snap = m.card_snapshot.take();
    m.phase = MeasurePhase::Idle;
    drop(m);

    let frames = ms.len();
    let avg_ms = if frames > 0 { ms.iter().sum::<f64>() / frames as f64 } else { 0.0 };
    ms.sort_by(|a, b| a.total_cmp(b));
    let pct = |p: f64| -> f64 {
        if ms.is_empty() {
            return 0.0;
        }
        let idx = ((ms.len() as f64 - 1.0) * p).round() as usize;
        ms[idx.min(ms.len() - 1)]
    };
    let median_ms = pct(0.50);
    let p95_ms = pct(0.95);
    let p99_ms = pct(0.99);
    let fps_avg = if avg_ms > 0.0 { 1000.0 / avg_ms } else { 0.0 };
    let fps_median = if median_ms > 0.0 { 1000.0 / median_ms } else { 0.0 };
    let fps_1pct_low = if p99_ms > 0.0 { 1000.0 / p99_ms } else { 0.0 };
    let avg_draws = if !draws.is_empty() {
        draws.iter().sum::<u64>() as f64 / draws.len() as f64
    } else {
        0.0
    };

    let clean_json = format!(
        r#"{{"frames":{frames},"avg_ms":{avg_ms:.3},"median_ms":{median_ms:.3},"p95_ms":{p95_ms:.3},"p99_ms":{p99_ms:.3},"fps_avg":{fps_avg:.2},"fps_median":{fps_median:.2},"fps_1pct_low":{fps_1pct_low:.2},"avg_draws":{avg_draws:.1}}}"#
    );

    let card_json = match card_snap {
        Some(c) => {
            let passes: Vec<String> = c
                .top_passes
                .iter()
                .map(|p| {
                    format!(
                        r#"{{"name":{},"hash":{},"stage":{},"ms":{:.3},"stretches":{:.1},"max_ms":{:.3}}}"#,
                        json_str(&p.name),
                        json_str(&p.hash),
                        json_str(&p.stage),
                        p.ms,
                        p.stretches,
                        p.max_ms
                    )
                })
                .collect();
            let pixels: Vec<String> = c
                .top_pixels
                .iter()
                .map(|(n, v)| format!(r#"{{"name":{},"ms":{:.3}}}"#, json_str(n), v))
                .collect();
            format!(
                r#"{{"frames":{},"graphics_queue_ms":{:.3},"compute_queue_ms":{:.3},"between_lists_ms":{:.3},"rt_builds_ms":{:.3},"depth_twins_ms":{:.3},"top_passes":[{}],"top_pixels":[{}]}}"#,
                c.frames,
                c.graphics_queue_ms,
                c.compute_queue_ms,
                c.between_lists_ms,
                c.rt_builds_ms,
                c.depth_twins_ms,
                passes.join(","),
                pixels.join(",")
            )
        }
        None => "null".to_owned(),
    };

    format!(r#"{{"clean":{clean_json},"cardzones":{card_json}}}"#)
}

fn handle_capture(body: &str) -> (u16, String) {
    let Some(path_str) = parse_json_string(body, "path") else {
        return (400, r#"{"error":"missing required field 'path'"}"#.to_owned());
    };
    let path = PathBuf::from(&path_str);
    {
        let mut guard = CAPTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(CaptureJob { path: path.clone(), done: None });
        CAPTURE_PENDING.store(true, Ordering::Release);
    }
    let mut guard = CAPTURE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let deadline = Instant::now() + Duration::from_secs(30);
    while guard.as_ref().is_some_and(|j| j.done.is_none()) {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            CAPTURE_PENDING.store(false, Ordering::Release);
            *guard = None;
            return (500, r#"{"error":"capture timed out waiting for present"}"#.to_owned());
        }
        let (g, _) = CAPTURE_CV.wait_timeout(guard, rem).unwrap_or_else(|e| e.into_inner());
        guard = g;
    }
    let res = guard.take().and_then(|j| j.done);
    match res {
        Some(Ok((frame, width, height))) => (
            200,
            format!(
                r#"{{"path":{},"frame":{frame},"width":{width},"height":{height}}}"#,
                json_str(&path_str)
            ),
        ),
        Some(Err(e)) => (500, format!(r#"{{"error":{}}}"#, json_str(&e))),
        None => (500, r#"{"error":"capture cancelled"}"#.to_owned()),
    }
}

fn handle_dump_pipelines(body: &str) -> (u16, String) {
    let Some(path_str) = parse_json_string(body, "path") else {
        return (400, r#"{"error":"missing required field 'path'"}"#.to_owned());
    };
    match crate::pipeline::make::dump_used_pipelines(std::path::Path::new(&path_str)) {
        Ok(count) => (200, format!(r#"{{"path":{},"count":{count}}}"#, json_str(&path_str))),
        Err(e) => (500, format!(r#"{{"error":{}}}"#, json_str(&e))),
    }
}

fn json_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str(r#"\""#),
            '\\' => out.push_str(r#"\\"#),
            '\n' => out.push_str(r#"\n"#),
            '\r' => out.push_str(r#"\r"#),
            '\t' => out.push_str(r#"\t"#),
            c if c < '\x20' => out.push_str(&format!(r#"\u{:04x}"#, c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn find_json_field<'a>(body: &'a str, key: &str) -> Option<&'a str> {
    let needle = format!("\"{key}\"");
    let pos = body.find(&needle)?;
    let rest = &body[pos + needle.len()..];
    let colon = rest.find(':')?;
    Some(rest[colon + 1..].trim_start())
}

fn parse_json_u64(body: &str, key: &str) -> Option<u64> {
    let val = find_json_field(body, key)?;
    let digits: String = val.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().ok()
}

fn parse_json_string(body: &str, key: &str) -> Option<String> {
    let val = find_json_field(body, key)?;
    if !val.starts_with('"') {
        return None;
    }
    let mut out = String::new();
    let mut chars = val[1..].chars();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                other => out.push(other),
            },
            c => out.push(c),
        }
    }
    None
}

fn parse_json_string_array(body: &str, key: &str) -> Option<Vec<String>> {
    let val = find_json_field(body, key)?;
    if !val.starts_with('[') {
        return None;
    }
    let end = val.find(']')?;
    let inner = &val[1..end];
    let mut items = Vec::new();
    let mut rest = inner;
    while let Some(q1) = rest.find('"') {
        let after = &rest[q1 + 1..];
        let Some(q2) = after.find('"') else { break };
        items.push(after[..q2].to_owned());
        rest = &after[q2 + 1..];
    }
    Some(items)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_parsers_work() {
        let body = r#"{"warmup_frames": 15, "path": "C:\\tmp\\out.png", "hashes": ["abcd1234abcd1234", "0011223344556677"]}"#;
        assert_eq!(parse_json_u64(body, "warmup_frames"), Some(15));
        assert_eq!(parse_json_string(body, "path").as_deref(), Some(r"C:\tmp\out.png"));
        assert_eq!(
            parse_json_string_array(body, "hashes"),
            Some(vec!["abcd1234abcd1234".to_owned(), "0011223344556677".to_owned()])
        );
    }
}

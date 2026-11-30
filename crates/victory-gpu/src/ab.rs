//! Diagnostics: switches that change while the title runs, so that one run
//! measures both sides in the same scene. `VICTORY_AB=<seconds>,<switch>[,<switch>..]`:
//! every so many seconds, at a present, the next phase begins; switch number
//! n is on in the phases whose number has bit n, so that all combinations
//! come one after another, again and again. Each phase's frame times are
//! logged at its end (the frames of its first second left out). A switch
//! named here does not go by its own variable any more.

use std::sync::atomic::{AtomicU32, AtomicU64, Ordering::Relaxed};
use std::sync::{Mutex, OnceLock};

struct Asked {
    seconds: f64,
    switches: Vec<String>,
}

fn parse(text: &str) -> Option<Asked> {
    let mut parts = text.split(',').map(str::trim);
    let seconds = parts.next()?.parse::<f64>().ok().filter(|s| *s > 1.0)?;
    let switches: Vec<String> = parts.filter(|s| !s.is_empty()).map(str::to_string).collect();
    (!switches.is_empty() && switches.len() <= 8).then_some(Asked { seconds, switches })
}

fn asked() -> Option<&'static Asked> {
    static ASKED: OnceLock<Option<Asked>> = OnceLock::new();
    ASKED.get_or_init(|| parse(&std::env::var("VICTORY_AB").ok()?)).as_ref()
}

/// The switches that are on now, a bit each.
static BITS: AtomicU32 = AtomicU32::new(0);

/// Whether `switch` is on now, if it is one of those that change.
pub(crate) fn pick(switch: &str) -> Option<bool> {
    bit(switch).map(on)
}

/// The number of `switch` among those that change.
pub(crate) fn bit(switch: &str) -> Option<u32> {
    Some(asked()?.switches.iter().position(|s| s == switch)? as u32)
}

/// Whether the switch of that number is on now.
pub(crate) fn on(bit: u32) -> bool {
    BITS.load(Relaxed) >> bit & 1 != 0
}

/// What the run has seen of the phase under way.
struct Phase {
    started: std::time::Instant,
    number: u64,
    began: std::time::Instant,
    last: std::time::Instant,
    drawn: u64,
    first_frame: Option<u64>,
    last_prepared: u64,
    prepared: u64,
    frames: Vec<f32>,
    draws: u64,
}

/// The frames' mean, median, 90th and 95th percentiles.
fn summary(frames: &mut [f32]) -> (f32, f32, f32, f32) {
    if frames.is_empty() {
        return (0.0, 0.0, 0.0, 0.0);
    }
    let mean = frames.iter().sum::<f32>() / frames.len() as f32;
    frames.sort_by(f32::total_cmp);
    let p95 = frames[((frames.len() - 1) as f32 * 0.95).round() as usize];
    (mean, frames[frames.len() / 2], frames[frames.len() * 9 / 10], p95)
}

fn benchmark_frames() -> Option<(u64, u64)> {
    static RANGE: OnceLock<Option<(u64, u64)>> = OnceLock::new();
    *RANGE.get_or_init(|| {
        let text = std::env::var("VICTORY_BENCH_FRAMES").ok()?;
        let range = text.split_once("..").and_then(|(first, last)| {
            let (first, last) = (first.trim().parse().ok()?, last.trim().parse().ok()?);
            (first > 0 && first < last).then_some((first, last))
        });
        if range.is_none() {
            tracing::warn!(range = %text, "expected VICTORY_BENCH_FRAMES=first..last");
        }
        range
    })
}

// Separate totals so the periodic FPS line can reset its counters independently.
static PREPARED_US: AtomicU64 = AtomicU64::new(0);
static SUBMISSIONS: AtomicU64 = AtomicU64::new(0);

pub(crate) fn benchmark_prepared(us: u64) {
    if benchmark_frames().is_some() || asked().is_some() {
        PREPARED_US.fetch_add(us, Relaxed);
        SUBMISSIONS.fetch_add(1, Relaxed);
    }
}

/// The intervals between two specific title presents, matched to the image
/// capture frame numbers. Preparation counts work finished between those presents.
#[derive(Default)]
pub(crate) struct Benchmark {
    start: Option<(u64, u64, u64)>,
    intervals: Vec<f32>,
}

impl Benchmark {
    pub(crate) fn presented(&mut self, frame: u64, interval_ms: f32) {
        let Some((first, last)) = benchmark_frames() else { return };
        if frame == first {
            self.start = Some((PREPARED_US.load(Relaxed), SUBMISSIONS.load(Relaxed), crate::draw::drawn()));
        }
        if frame <= first || frame > last || self.start.is_none() {
            return;
        }
        self.intervals.push(interval_ms);
        if frame == last {
            let Some((prepared, submissions, draws)) = self.start.take() else { return };
            let n = self.intervals.len();
            let complete = n as u64 == last - first;
            let (mean, median, p90, p95) = summary(&mut self.intervals);
            let preparation = PREPARED_US.load(Relaxed).saturating_sub(prepared) as f64 / 1000.0 / n as f64;
            tracing::info!(
                first_frame = first, last_frame = last, complete, presents = n,
                mean_ms = mean, median_ms = median, p90_ms = p90, p95_ms = p95,
                prepare_ms_per_frame = preparation,
                submissions = SUBMISSIONS.load(Relaxed).saturating_sub(submissions),
                draws = crate::draw::drawn().saturating_sub(draws),
                "matched frame benchmark"
            );
            self.intervals.clear();
        }
    }
}

/// The title's present ends on this thread. `change`: called when another
/// phase begins, before any switch changes, with what `switch` is and what it
/// will be.
pub(crate) fn presented(frame: u64, change: impl Fn(&str, bool, bool)) {
    let Some(asked) = asked() else {
        return;
    };
    static PHASE: Mutex<Option<Phase>> = Mutex::new(None);
    let now = std::time::Instant::now();
    let drawn = crate::draw::drawn();
    let prepared = PREPARED_US.load(Relaxed);
    let mut phase = PHASE.lock().unwrap_or_else(|e| e.into_inner());
    let p = phase.get_or_insert_with(|| Phase {
        started: now,
        number: 0,
        began: now,
        last: now,
        drawn,
        first_frame: None,
        last_prepared: prepared,
        prepared: 0,
        frames: Vec::new(),
        draws: 0,
    });
    if (now - p.began).as_secs_f64() > 1.0 {
        p.first_frame.get_or_insert(frame);
        p.frames.push((now - p.last).as_secs_f32() * 1000.0);
        p.draws += drawn.saturating_sub(p.drawn);
        p.prepared += prepared.saturating_sub(p.last_prepared);
    }
    (p.last, p.drawn) = (now, drawn);
    p.last_prepared = prepared;
    let number = ((now - p.started).as_secs_f64() / asked.seconds) as u64;
    if number == p.number {
        return;
    }
    let bits = |number: u64| (number % (1 << asked.switches.len())) as u32;
    let (was, will) = (bits(p.number), bits(number));
    let (mean, median, p90, p95) = summary(&mut p.frames);
    let prepare_ms_per_frame = p.prepared as f64 / 1000.0 / p.frames.len().max(1) as f64;
    let on: Vec<&str> = asked.switches.iter().enumerate().filter(|(n, _)| was >> n & 1 != 0).map(|(_, s)| s.as_str()).collect();
    tracing::info!(
        first_frame = p.first_frame,
        last_frame = frame,
        prepare_ms_per_frame,
        "A/B phase {} bits {was} on [{}]: {} frames, mean {mean:.1} ms, median {median:.1}, p90 {p90:.1}, p95 {p95:.1}, {:.0} draws a frame",
        p.number,
        on.join(" "),
        p.frames.len(),
        p.draws as f64 / p.frames.len().max(1) as f64
    );
    for (n, switch) in asked.switches.iter().enumerate() {
        change(switch, was >> n & 1 != 0, will >> n & 1 != 0);
    }
    BITS.store(will, Relaxed);
    (p.number, p.began, p.draws) = (number, now, 0);
    p.first_frame = None;
    p.prepared = 0;
    p.frames.clear();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switches_and_seconds_are_read_and_frames_summed_up() {
        let a = parse("10, VICTORY_A,VICTORY_B").unwrap();
        assert_eq!((a.seconds, a.switches), (10.0, vec!["VICTORY_A".to_string(), "VICTORY_B".to_string()]));
        assert!(parse("10").is_none());
        assert!(parse("x,VICTORY_A").is_none());
        assert!(parse("0,VICTORY_A").is_none());
        assert_eq!(summary(&mut [30.0, 10.0, 20.0]), (20.0, 20.0, 30.0, 30.0));
        assert_eq!(summary(&mut []), (0.0, 0.0, 0.0, 0.0));
        assert_eq!(pick("VICTORY_NONE_SUCH"), None);
    }
}

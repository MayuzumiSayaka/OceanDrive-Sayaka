//! Small first-request journal, independent of driver library serialization.

use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, mpsc};
use std::time::Duration;

const HEADER: &str = "OceanDrive pipeline first-use v1\n";
const LIMIT: usize = 100_000;
const MAX_BYTES: usize = HEADER.len() + LIMIT * 35;

struct Entry {
    key: Arc<str>,
    rank: Option<u32>,
    observed: bool,
}

struct Journal {
    entries: Vec<Entry>,
    positions: HashMap<Arc<str>, usize>,
    observed: Vec<usize>,
    generation: u64,
    saved: u64,
    limit: usize,
}

impl Journal {
    fn open(path: &Path) -> std::io::Result<Self> {
        let mut bytes = Vec::new();
        match std::fs::File::open(path) {
            Ok(file) => { file.take(MAX_BYTES as u64).read_to_end(&mut bytes)?; }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        Ok(Self::load(&bytes, LIMIT))
    }

    fn load(bytes: &[u8], limit: usize) -> Self {
        let mut this = Self { entries: Vec::new(), positions: HashMap::new(), observed: Vec::new(),
            generation: 0, saved: 0, limit };
        let text = String::from_utf8_lossy(bytes);
        let ordered = text.starts_with(HEADER);
        let mut rank = 0;
        for line in text.split_inclusive('\n').skip(usize::from(ordered)) {
            let (key, ranked) = if ordered {
                // New records end with a newline. A short final write cannot
                // turn a prefix into a supposedly complete pipeline key.
                let Some(row) = line.strip_suffix('\n') else { continue };
                match row.split_once(' ') {
                    Some(("R", key)) => (key, true),
                    Some(("U", key)) => (key, false),
                    _ => continue,
                }
            } else {
                // The old HashSet file has no ordering evidence, even when
                // its physical line order happens to repeat across starts.
                (line.trim_end_matches(['\r', '\n']), false)
            };
            if key.len() != 32 || !key.bytes().all(|b| b.is_ascii_hexdigit()) || this.positions.contains_key(key) { continue; }
            if this.entries.len() == limit { break; }
            let key: Arc<str> = Arc::from(key);
            this.positions.insert(key.clone(), this.entries.len());
            this.entries.push(Entry { key, rank: ranked.then_some(rank), observed: false });
            rank += u32::from(ranked);
        }
        this
    }

    fn note(&mut self, key: &str) {
        let i = match self.positions.get(key) {
            Some(&i) => i,
            None if self.entries.len() < self.limit => {
                let key: Arc<str> = Arc::from(key);
                let i = self.entries.len();
                self.positions.insert(key.clone(), i);
                self.entries.push(Entry { key, rank: None, observed: false });
                i
            }
            None => return,
        };
        if !self.entries[i].observed {
            self.entries[i].observed = true;
            self.observed.push(i);
            self.generation += 1;
        }
    }

    fn snapshot(&self) -> (u64, Vec<(Arc<str>, bool)>) {
        let mut rows = Vec::with_capacity(self.entries.len());
        rows.extend(self.observed.iter().map(|&i| (self.entries[i].key.clone(), true)));
        rows.extend(self.entries.iter().filter(|e| !e.observed).map(|e| (e.key.clone(), e.rank.is_some())));
        (self.generation, rows)
    }
}

pub(super) fn read_order(path: &Path) -> std::io::Result<HashMap<Arc<str>, Option<u32>>> {
    Ok(Journal::open(path)?.entries.into_iter().map(|entry| (entry.key, entry.rank)).collect())
}

enum Command {
    Flush(mpsc::Sender<Result<(), String>>),
    Stop,
}

pub(super) struct Store {
    state: Arc<Mutex<Journal>>,
    commands: mpsc::SyncSender<Command>,
    worker: Option<std::thread::JoinHandle<()>>,
    pub(super) cold: bool,
}

impl Store {
    pub(super) fn open(path: PathBuf) -> std::io::Result<Self> {
        let journal = Journal::open(&path)?;
        let cold = journal.entries.is_empty();
        tracing::info!(pipelines = journal.entries.len(), ranked = journal.entries.iter().filter(|e| e.rank.is_some()).count(),
            "pipeline first-use journal loaded");
        let state = Arc::new(Mutex::new(journal));
        let shared = state.clone();
        let (commands, receiver) = mpsc::sync_channel(1);
        let worker = std::thread::Builder::new().name("ocean-drive-pipeline-first-use".into()).spawn(move || loop {
            let command = receiver.recv_timeout(Duration::from_secs(5));
            let result = flush(&path, &shared);
            if let Err(error) = &result { tracing::warn!(%error, "pipeline first-use journal not saved"); }
            match command {
                Ok(Command::Flush(done)) => { let _ = done.send(result); }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Ok(Command::Stop) | Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        })?;
        Ok(Self { state, commands, worker: Some(worker), cold })
    }

    pub(super) fn contains(&self, key: &str) -> bool {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).positions.contains_key(key)
    }

    pub(super) fn priority(&self, key: &str, legacy: &str) -> (bool, u32) {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let exact = state.positions.get(key);
        let previous = state.positions.get(legacy);
        let rank = exact.into_iter().chain(previous)
            .filter_map(|&i| state.entries[i].rank).min().unwrap_or(u32::MAX);
        (exact.is_some() || previous.is_some(), rank)
    }

    pub(super) fn note(&self, key: &str) {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).note(key);
    }

    pub(super) fn flush(&self) -> Result<(), String> {
        let (done, finished) = mpsc::channel();
        self.commands.send(Command::Flush(done)).map_err(|e| e.to_string())?;
        finished.recv().map_err(|e| e.to_string())?
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        let _ = self.commands.send(Command::Stop);
        if let Some(worker) = self.worker.take() { let _ = worker.join(); }
    }
}

fn flush(path: &std::path::Path, shared: &Mutex<Journal>) -> Result<(), String> {
    let (generation, rows) = {
        let state = shared.lock().unwrap_or_else(|e| e.into_inner());
        if state.generation == state.saved { return Ok(()); }
        state.snapshot()
    };
    let mut text = String::with_capacity(HEADER.len() + rows.len() * 35);
    text.push_str(HEADER);
    for (key, ranked) in rows {
        text.push_str(if ranked { "R " } else { "U " });
        text.push_str(&key);
        text.push('\n');
    }
    std::fs::create_dir_all(path.parent().unwrap()).and_then(|()| replace(path, text.as_bytes()))
        .map_err(|e| e.to_string())?;
    // A request recorded during disk I/O has a later generation and remains
    // dirty. No payload, device object or draw-thread file handle is retained.
    shared.lock().unwrap_or_else(|e| e.into_inner()).saved = generation;
    Ok(())
}

fn replace(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let temporary = path.with_extension(format!("first-use-{}-{}.tmp", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
    let mut file = std::fs::OpenOptions::new().create_new(true).write(true).open(&temporary)?;
    let written = file.write_all(bytes);
    drop(file);
    let result = written.and_then(|()| std::fs::rename(&temporary, path));
    if result.is_err() { let _ = std::fs::remove_file(temporary); }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    const A: &str = "00000000000000000000000000000001";
    const B: &str = "00000000000000000000000000000002";
    const C: &str = "00000000000000000000000000000003";

    #[test]
    fn legacy_membership_does_not_invent_ranks_and_first_requests_migrate_in_order() {
        let mut journal = Journal::load(format!("{C}\n{A}\n{B}").as_bytes(), 3);
        assert!(journal.entries.iter().all(|e| e.rank.is_none()));
        journal.note(B);
        journal.note(A);
        journal.note(B);
        assert_eq!(journal.snapshot().1, vec![(Arc::from(B), true), (Arc::from(A), true), (Arc::from(C), false)]);
        journal.note("00000000000000000000000000000004");
        assert_eq!(journal.entries.len(), 3);
    }

    #[test]
    fn background_flush_and_reload_preserve_ranks_without_a_driver_library() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("early-pipelines.txt");
        let store = Store::open(path.clone()).unwrap();
        assert!(store.cold);
        store.note(B);
        store.note(A);
        store.note(B);
        store.flush().unwrap();
        drop(store);
        let store = Store::open(path.clone()).unwrap();
        assert!(!store.cold);
        assert_eq!(store.priority(B, ""), (true, 0));
        assert_eq!(store.priority(A, ""), (true, 1));
        assert_eq!(store.priority(A, B), (true, 0));
        store.note(C);
        store.note(B);
        // Normal owner shutdown drains a pending first-use entry too.
        drop(store);
        let store = Store::open(path).unwrap();
        assert_eq!(store.priority(C, ""), (true, 0));
        assert_eq!(store.priority(B, ""), (true, 1));
        assert_eq!(store.priority(A, ""), (true, 2));
        drop(store);
    }

    #[test]
    fn parsing_preserves_valid_prefixes_and_bounds_duplicate_or_unfinished_records() {
        let bytes = format!("{HEADER}R {B}\nR {B}\nU {C}\nR {A}");
        let journal = Journal::load(bytes.as_bytes(), 2);
        assert_eq!(journal.entries.len(), 2);
        assert_eq!(journal.entries[0].rank, Some(0));
        assert_eq!(journal.entries[1].rank, None);
        assert!(!journal.positions.contains_key(A), "unfinished final record is not published");
        let bytes = format!("{HEADER}R {B}\ninvalid\nR {A}\nU {C}\n");
        let journal = Journal::load(bytes.as_bytes(), 2);
        assert_eq!(journal.entries.iter().map(|e| e.key.as_ref()).collect::<Vec<_>>(), [B, A]);
    }

    #[test]
    fn failed_flush_keeps_earlier_requests_dirty_for_retry() {
        let directory = tempfile::tempdir().unwrap();
        let blocked = directory.path().join("file");
        std::fs::write(&blocked, b"not a directory").unwrap();
        let shared = Mutex::new(Journal::load(&[], 3));
        shared.lock().unwrap().note(A);
        assert!(flush(&blocked.join("early.txt"), &shared).is_err());
        assert_eq!(shared.lock().unwrap().saved, 0);
        shared.lock().unwrap().note(B);
        let path = directory.path().join("early.txt");
        flush(&path, &shared).unwrap();
        let loaded = Journal::load(&std::fs::read(path).unwrap(), 3);
        assert_eq!(loaded.entries.iter().map(|e| e.key.as_ref()).collect::<Vec<_>>(), [A, B]);
    }
}

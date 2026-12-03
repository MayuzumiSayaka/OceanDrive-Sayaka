//! Every pipeline the title has ever created, kept on disk
//! (`VICTORY_PIPELINE_BOOK=1`), and their host pipelines made ahead of a run
//! (`victory warm`), so that the driver's own cache on disk has them before
//! a draw asks for one.
//!
//! The title creates 84,000 pipelines while it loads and draws with some
//! 2,000 of them; which ones is known from earlier runs (`library`), and
//! those are made during loading. One met for the first time (a place never
//! seen, or everything after a change of the translator or of the driver) is
//! compiled when a draw wants it. Making all of them in the running title
//! (`VICTORY_EARLY_ALL=1`) ended it inside the driver's compiler; made here,
//! a compiler that crashes or hangs ends a child process, costs that pipeline
//! alone and is named in `warm-bad.txt`.
//!
//! Two files beside the library, both only ever added to (a torn end is cut
//! off): `known-shaders.bin` (stage, hash, length, container) and
//! `known-pipelines.bin` (length, then the key, the shaders' stages and
//! hashes, and the graphics state). They hold the title's own code: they stay
//! in the cache folder.

use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::CString;
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::*;
use windows::Win32::Graphics::Dxgi::Common::*;
use windows::core::PCSTR;

use super::Shader;
use super::host::{GraphicsState, HostPipeline};

const SHADERS: &str = "known-shaders.bin";
const PIPELINES: &str = "known-pipelines.bin";
const EXACT_RECORD: u8 = 0x80;
/// Stages by their number in the files.
const STAGES: [&str; 8] =
    ["vertex", "pixel", "domain", "hull", "geometry", "compute", "amplification", "mesh"];
const STAGE_PREFIX: usize = 17 + STAGES.len() * 33;

/// `VICTORY_PIPELINE_BOOK=1`: the pipelines the title creates are kept.
fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_PIPELINE_BOOK").is_some_and(|v| v == "1"))
}

struct Book {
    dir: PathBuf,
    _writer: std::fs::File,
    keys: HashSet<[u8; 16]>,
    shaders: HashSet<[u8; 32]>,
    new_shaders: VecDeque<(u8, Arc<Shader>)>,
    new_pipelines: Vec<u8>,
    added: usize,
}

static BOOK: OnceLock<Option<Mutex<Book>>> = OnceLock::new();

fn book() -> Option<&'static Mutex<Book>> {
    BOOK.get_or_init(|| {
        let dir = super::library::folder().filter(|_| on())?;
        std::fs::create_dir_all(&dir).ok()?;
        // Startup recovery and retry offsets both require a single writer.
        // Offline warm-up can still open the archive itself for reading.
        let writer = std::fs::OpenOptions::new().write(true).create(true).truncate(false)
            .share_mode(0).open(dir.join("known-pipelines.lock"))
            .inspect_err(|error| tracing::warn!(%error, "title pipeline archive writer unavailable")).ok()?;
        let mut keys = HashSet::new();
        let mut shaders = HashSet::new();
        let ends = [
            scan_shaders(&dir, |_, hash, _, _| {
                shaders.insert(hash);
            }),
            scan_pipelines(&dir, |_, record| {
                keys.extend(record.key);
            }),
        ];
        for (file, end) in [SHADERS, PIPELINES].iter().zip(ends) {
            let end = end.inspect_err(|error| tracing::warn!(%error, file, "title pipeline archive could not be read")).ok()?;
            let path = dir.join(file);
            if std::fs::metadata(&path).is_ok_and(|m| m.len() > end)
            {
                std::fs::OpenOptions::new().write(true).open(&path).and_then(|file| file.set_len(end))
                    .inspect_err(|error| tracing::warn!(%error, file, "title pipeline archive tail could not be repaired")).ok()?;
            }
        }
        tracing::info!(pipelines = keys.len(), shaders = shaders.len(), "title pipelines known from earlier runs");
        let spawned = std::thread::Builder::new().name("victory-known".into()).spawn(|| {
            loop {
                std::thread::sleep(std::time::Duration::from_secs(2));
                flush();
            }
        });
        spawned.ok()?;
        Some(Mutex::new(Book {
            dir, _writer: writer, keys, shaders, new_shaders: VecDeque::new(),
            new_pipelines: Vec::new(), added: 0,
        }))
    })
    .as_ref()
}

/// The title created a pipeline.
pub(super) fn note(id: [u8; 16], shaders: &[Arc<Shader>], graphics: Option<&GraphicsState>) {
    let Some(book) = book() else { return };
    if shaders.is_empty() || shaders.len() > STAGES.len() { return; }
    let mut book = book.lock().unwrap_or_else(|e| e.into_inner());
    if book.keys.contains(&id) {
        return;
    }
    let mut stages = [0u8; STAGES.len()];
    for (shader, stage) in shaders.iter().zip(&mut stages) {
        let Some(code) = STAGES.iter().position(|&name| name == shader.stage) else { return };
        *stage = code as u8;
    }
    book.keys.insert(id);
    let mut entry = id.to_vec();
    entry.push(EXACT_RECORD | shaders.len() as u8);
    for (s, stage) in shaders.iter().zip(stages) {
        let hash = s.archive_hash;
        entry.push(stage);
        entry.extend(hash);
        if book.shaders.insert(hash) {
            book.new_shaders.push_back((stage, s.clone()));
        }
    }
    entry.push(u8::from(graphics.is_some()));
    if let Some(g) = graphics {
        g.put(&mut entry, true);
    }
    book.new_pipelines.extend((entry.len() as u32).to_le_bytes());
    book.new_pipelines.extend(entry);
    book.added += 1;
}

struct ArchiveWrite {
    dir: PathBuf,
    shaders: VecDeque<(u8, Arc<Shader>)>,
    shader_written: usize,
    pipelines: Vec<u8>,
    pipeline_written: usize,
    added: usize,
}

/// One writer publishes shader bytes before the pipeline records referring to
/// them. A failed write retains its exact position for the next flush.
static FLUSHING: Mutex<Option<ArchiveWrite>> = Mutex::new(None);

impl ArchiveWrite {
    fn append(&mut self) -> std::io::Result<()> {
        if !self.shaders.is_empty() {
            let path = Arc::new(self.dir.join(SHADERS));
            let mut file = std::fs::OpenOptions::new().create(true).append(true).open(path.as_ref())?;
            let mut end = file.metadata()?.len();
            while let Some((stage, shader)) = self.shaders.front() {
                let mut header = [0; 37];
                header[0] = *stage;
                header[1..33].copy_from_slice(&shader.archive_hash);
                header[33..].copy_from_slice(&(shader.size as u32).to_le_bytes());
                let offset = end.checked_sub(self.shader_written as u64)
                    .ok_or_else(|| std::io::Error::other("shader archive shrank during append"))? + header.len() as u64;
                if self.shader_written < header.len() {
                    append_bytes(&mut file, &header, &mut self.shader_written)?;
                }
                let mut contained = self.shader_written - header.len();
                let appended = shader.with_container(|bytes| append_bytes(&mut file, bytes, &mut contained))
                    .ok_or_else(|| std::io::Error::other("original shader container is unavailable"))?;
                self.shader_written = header.len() + contained;
                appended?;
                shader.note_archive(path.clone(), offset);
                end = offset + contained as u64;
                self.shaders.pop_front();
                self.shader_written = 0;
            }
        }
        if self.pipeline_written < self.pipelines.len() {
            let mut file = std::fs::OpenOptions::new().create(true).append(true).open(self.dir.join(PIPELINES))?;
            append_bytes(&mut file, &self.pipelines, &mut self.pipeline_written)?;
        }
        Ok(())
    }
}

fn append_bytes(file: &mut std::fs::File, bytes: &[u8], written: &mut usize) -> std::io::Result<()> {
    while *written < bytes.len() {
        match file.write(&bytes[*written..]) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(count) => *written += count,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

/// Writes what was noted, including the last partial batch at shutdown.
pub(super) fn flush() {
    let Some(Some(book)) = BOOK.get() else { return };
    let mut pending = FLUSHING.lock().unwrap_or_else(|e| e.into_inner());
    // Drain a previously interrupted batch, then take this flush's work.
    for _ in 0..(1 + usize::from(pending.is_some())) {
        if pending.is_none() {
            let mut book = book.lock().unwrap_or_else(|e| e.into_inner());
            if book.added == 0 {
                return;
            }
            *pending = Some(ArchiveWrite {
                dir: book.dir.clone(),
                shaders: std::mem::take(&mut book.new_shaders),
                shader_written: 0,
                pipelines: std::mem::take(&mut book.new_pipelines),
                pipeline_written: 0,
                added: std::mem::take(&mut book.added),
            });
        }
        let batch = pending.as_mut().unwrap();
        if let Err(error) = batch.append() {
            tracing::warn!(%error, pipelines = batch.added, "title pipeline archive write will be retried");
            return;
        }
        tracing::info!(pipelines = batch.added, "title pipelines written down");
        pending.take();
    }
}

fn open_archive(path: PathBuf) -> std::io::Result<Option<(std::io::BufReader<std::fs::File>, u64)>> {
    match std::fs::File::open(path) {
        Ok(file) => {
            let len = file.metadata()?.len();
            Ok(Some((std::io::BufReader::new(file), len)))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

fn reopen_archive(file: &std::fs::File) -> Option<std::fs::File> {
    use windows_sys::Win32::Foundation::{GENERIC_READ, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{FILE_SHARE_DELETE, FILE_SHARE_READ, FILE_SHARE_WRITE, ReOpenFile};
    // SAFETY: the input handle stays live. Reopen the same archive with a
    // separate cursor, allowing the archive writer to append as before.
    let handle = unsafe { ReOpenFile(file.as_raw_handle(), GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, 0) };
    if handle == INVALID_HANDLE_VALUE { return None; }
    // SAFETY: the returned handle is owned solely by this worker.
    Some(unsafe { std::fs::File::from_raw_handle(handle) })
}

/// Calls `f` with each container's stage, hash, place and length; where the
/// last whole one ends.
fn walk_shaders(dir: &Path, f: impl FnMut(u8, [u8; 32], u64, u32)) -> u64 {
    scan_shaders(dir, f).unwrap_or_default()
}

fn scan_shaders(dir: &Path, mut f: impl FnMut(u8, [u8; 32], u64, u32)) -> std::io::Result<u64> {
    let Some((mut file, len)) = open_archive(dir.join(SHADERS))? else { return Ok(0) };
    scan_shader_records(&mut file, len, &mut f)
}

fn scan_shader_records(
    file: &mut std::io::BufReader<std::fs::File>, len: u64, mut f: impl FnMut(u8, [u8; 32], u64, u32),
) -> std::io::Result<u64> {
    let mut at = 0;
    let mut head = [0u8; 37];
    while len - at >= head.len() as u64 {
        file.read_exact(&mut head)?;
        let size = u32::from_le_bytes([head[33], head[34], head[35], head[36]]);
        if u64::from(size) > len - at - 37 {
            break;
        }
        file.seek_relative(i64::from(size))?;
        let mut hash = [0; 32];
        hash.copy_from_slice(&head[1..33]);
        f(head[0], hash, at + 37, size);
        at += 37 + u64::from(size);
    }
    Ok(at)
}

#[derive(Clone, Copy)]
struct PipelineRecord {
    at: u64,
    len: u32,
    key: Option<[u8; 16]>,
    exact: bool,
}

impl PipelineRecord {
    fn read(self, file: &mut (impl Read + Seek), bytes: &mut Vec<u8>) -> Option<()> {
        let len = self.len as usize;
        bytes.try_reserve_exact(len.saturating_sub(bytes.len())).ok()?;
        bytes.resize(len, 0);
        file.seek(SeekFrom::Start(self.at)).ok()?;
        file.read_exact(bytes).ok()
    }

    fn canonical_key(self, file: &mut (impl Read + Seek), bytes: &mut Vec<u8>) -> Option<[u8; 16]> {
        if self.exact { return self.key; }
        self.read(file, bytes)?;
        PipelineRecipe::read(bytes)?.identity().first_chunk::<16>().copied()
    }

    fn read_stage_prefix<'a>(
        self, file: &mut (impl Read + Seek), prefix: &'a mut [u8; STAGE_PREFIX],
    ) -> std::io::Result<Option<&'a [[u8; 33]]>> {
        let bytes = &mut prefix[..(self.len as usize).min(STAGE_PREFIX)];
        file.seek(SeekFrom::Start(self.at))?;
        file.read_exact(bytes)?;
        Ok(recorded_stages(bytes))
    }
}

/// Enumerate complete record locations, reading only their keys. The final
/// offset is used by the archive owner to repair a torn tail.
fn walk_pipelines(dir: &Path, f: impl FnMut(usize, PipelineRecord)) -> u64 {
    scan_pipelines(dir, f).unwrap_or_default()
}

fn scan_pipelines(dir: &Path, f: impl FnMut(usize, PipelineRecord)) -> std::io::Result<u64> {
    let Some((mut file, len)) = open_archive(dir.join(PIPELINES))? else { return Ok(0) };
    scan_pipeline_records(&mut file, len, f)
}

fn scan_pipeline_records(
    file: &mut std::io::BufReader<std::fs::File>, len: u64, mut f: impl FnMut(usize, PipelineRecord),
) -> std::io::Result<u64> {
    let (mut at, mut n) = (0, 0);
    let mut head = [0; 4];
    while len - at >= 4 {
        file.read_exact(&mut head)?;
        let size = u32::from_le_bytes(head);
        if u64::from(size) > len - at - 4 {
            break;
        }
        let (key, exact) = if size >= 17 {
            let mut key = [0; 16];
            let mut marker = [0; 1];
            file.read_exact(&mut key)?;
            file.read_exact(&mut marker)?;
            file.seek_relative(i64::from(size - 17))?;
            (Some(key), marker[0] & EXACT_RECORD != 0)
        } else {
            file.seek_relative(i64::from(size))?;
            (None, false)
        };
        f(n, PipelineRecord { at: at + 4, len: size, key, exact });
        (at, n) = (at + 4 + u64::from(size), n + 1);
    }
    Ok(at)
}

/// How many pipelines are known in `dir`.
pub fn count(dir: &Path) -> usize {
    let mut n = 0;
    walk_pipelines(dir, |_, _| n += 1);
    n
}

/// The key of each pipeline known in `dir`, in archive order.
pub fn keys(dir: &Path) -> Vec<String> {
    let mut all = Vec::new();
    walk_pipelines(dir, |_, record| {
        all.push(record.key.map_or_else(String::new, |key| String::from_utf8(key_text(&key).to_vec()).unwrap()));
    });
    all
}

pub struct WarmEntry {
    pub written: String,
    pub canonical: String,
    pub location: WarmLocation,
    pub shaders: Option<WarmShaders>,
}

pub struct WarmShaders(Vec<(u64, u32)>);

impl WarmShaders {
    pub fn argument(&self) -> String {
        self.0.iter().map(|(at, len)| format!("{at}:{len}")).collect::<Vec<_>>().join(";")
    }

    pub fn from_argument(argument: &str) -> Option<Self> {
        let locations = argument.split(';').map(|location| {
            let (at, len) = location.split_once(':')?;
            Some((at.parse().ok()?, len.parse().ok()?))
        }).collect::<Option<Vec<_>>>()?;
        (locations.len() <= STAGES.len()).then_some(Self(locations))
    }
}

#[derive(Clone, Copy)]
pub struct WarmLocation {
    at: u64,
    len: u32,
    key: [u8; 32],
}

impl WarmLocation {
    pub fn argument(self) -> String {
        format!("{}:{}:{}", self.at, self.len, String::from_utf8_lossy(&self.key))
    }

    pub fn from_argument(argument: &str) -> Option<Self> {
        let (at, rest) = argument.split_once(':')?;
        let (len, key) = rest.split_once(':')?;
        Some(Self { at: at.parse().ok()?, len: len.parse().ok()?, key: key.as_bytes().try_into().ok()? })
    }

    fn record(self, archive: &mut (impl Read + Seek), archive_len: u64) -> std::io::Result<PipelineRecord> {
        use std::io::{Error, ErrorKind};
        let changed = || Error::new(ErrorKind::InvalidData, "pipeline archive changed during warm-up");
        let header = self.at.checked_sub(4).ok_or_else(changed)?;
        if self.len < 17 || u64::from(self.len) > archive_len.saturating_sub(self.at) {
            return Err(changed());
        }
        let mut size = [0; 4];
        let mut key = [0; 16];
        let mut marker = [0; 1];
        archive.seek(SeekFrom::Start(header))?;
        archive.read_exact(&mut size)?;
        archive.read_exact(&mut key)?;
        archive.read_exact(&mut marker)?;
        if u32::from_le_bytes(size) != self.len || key_text(&key) != self.key {
            return Err(changed());
        }
        Ok(PipelineRecord { at: self.at, len: self.len, key: Some(key), exact: marker[0] & EXACT_RECORD != 0 })
    }
}

/// Recorded and canonical keys and their locations at each archive ordinal. Legacy state is
/// interpreted from metadata only; shader containers are not needed here.
pub fn warm_entries(dir: &Path) -> Vec<Option<WarmEntry>> {
    let Ok(Some((mut archive, len))) = open_archive(dir.join(PIPELINES)) else { return Vec::new() };
    let mut entries = Vec::new();
    let _ = scan_pipeline_records(&mut archive, len, |_, record| entries.push(record));
    let mut bytes = Vec::new();
    entries.into_iter().map(|record| {
        let key = record.key?;
        let canonical = record.canonical_key(&mut archive, &mut bytes)?;
        let key = key_text(&key);
        Some(WarmEntry {
            written: String::from_utf8(key.to_vec()).unwrap(),
            canonical: String::from_utf8(key_text(&canonical).to_vec()).unwrap(),
            location: WarmLocation { at: record.at, len: record.len, key },
            shaders: None,
        })
    }).collect()
}

/// Build the shader directory once, then read only the selected pipeline
/// headers. Helpers with complete locations do not read the directory again.
pub fn locate_warm_shaders(dir: &Path, entries: &mut [Option<WarmEntry>], selected: &[usize]) -> std::io::Result<()> {
    if selected.is_empty() { return Ok(()); }
    let mut places = HashMap::new();
    scan_shaders(dir, |_, hash, at, len| { places.insert(hash, (at, len)); })?;
    let Some((mut archive, len)) = open_archive(dir.join(PIPELINES))? else { return Ok(()); };
    // A pipeline record starts with its key, stage count, and stage records.
    let mut prefix = [0; STAGE_PREFIX];
    let mut selected = selected.to_vec();
    selected.sort_unstable();
    for n in selected {
        let Some(entry) = &mut entries[n] else { continue; };
        let record = entry.location.record(&mut archive, len)?;
        if let Some(stages) = record.read_stage_prefix(&mut archive, &mut prefix)? {
            entry.shaders = stages.iter().map(|stage| places.get(stage.last_chunk::<32>().unwrap()).copied())
                .collect::<Option<Vec<_>>>().map(WarmShaders);
        }
    }
    Ok(())
}

fn key_text(key: &[u8; 16]) -> [u8; 32] {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut text = [0; 32];
    for (byte, hex) in key.iter().zip(text.chunks_exact_mut(2)) {
        hex[0] = HEX[(byte >> 4) as usize];
        hex[1] = HEX[(byte & 15) as usize];
    }
    text
}

/// Previously used pipelines and any first-request ranks saved for them.
pub fn early_order(dir: &Path) -> HashMap<Arc<str>, Option<u32>> {
    super::library::first_use_order(dir)
}

/// What a driver's cached pipelines depend on besides the title's: the
/// translator with its settings, and the driver.
pub fn fingerprint() -> String {
    static FINGERPRINT: OnceLock<String> = OnceLock::new();
    FINGERPRINT.get_or_init(compute_fingerprint).clone()
}

fn compute_fingerprint() -> String {
    // Opening the device sets host shader capabilities. A cold warm-up
    // parent and a running game's first pipeline must hash the same settings.
    let host = crate::host::host();
    let mut h = blake3::Hasher::new();
    h.update(b"same-process-startup-v2\0warm-pso-v1\0");
    h.update(env!("VICTORY_PIPELINE_ABI").as_bytes());
    h.update(&crate::shader_cache::translation());
    if let Some(host) = host {
        h.update(&host.driver().to_le_bytes());
        for value in host.adapter_identity() {
            h.update(&value.to_le_bytes());
        }
    }
    // Runtime replacement can invalidate native blobs without a display-driver update.
    let system = std::env::var_os("SystemRoot").map(PathBuf::from);
    let local = std::env::current_exe().ok().and_then(|p| p.parent().map(|p| p.join("D3D12")));
    for dir in [local, system.map(|p| p.join("System32"))] {
        if let Some(digest) = dir.and_then(|path| hash_runtime(&path.join("D3D12Core.dll")).ok()) {
            h.update(digest.as_bytes());
        }
    }
    h.update(&super::samplers::order());
    h.finalize().to_hex()[..16].to_owned()
}

fn hash_runtime(path: &Path) -> std::io::Result<blake3::Hash> {
    let mut file = std::fs::File::open(path)?;
    let mut hash = blake3::Hasher::new();
    let mut buffer = [0; 64 << 10];
    loop {
        let bytes = file.read(&mut buffer)?;
        if bytes == 0 { return Ok(hash.finalize()); }
        hash.update(&buffer[..bytes]);
    }
}

/// The translations of earlier runs are in `dir`.
pub fn use_translations(dir: PathBuf) {
    crate::shader_cache::use_shader_cache(dir);
}

/// Prepare Windows indirect clamping and command signatures before execution.
pub fn prepare_indirect() {
    if crate::indirect::prepare_enabled() {
        crate::indirect::prepare();
    }
}

/// Available memory for the separate warm-up compiler processes.
pub fn warm_memory_headroom() -> Option<u64> {
    crate::residency::warm_memory_headroom()
}

/// Cached-state calls accepted and refused by the warm-up worker's driver.
pub fn take_warm_blob_counts() -> [u64; 2] {
    let [accepted, rejected, _] = super::library::take_warm_blob_activity();
    [accepted, rejected]
}

/// Makes the host pipelines of those of `which` (numbers in the file) and
/// lets each go again after exporting device-specific PSO data. `each` is told
/// the number before, and what came of it after: milliseconds and whether
/// there is one.
pub fn make(
    dir: &Path, which: &[(usize, Option<WarmLocation>, Option<WarmShaders>)], mut each: impl FnMut(usize, Option<(f64, bool)>),
) -> std::io::Result<()> {
    if let Err(error) = super::library::export_warm_blobs(dir) {
        tracing::warn!(%error, "offline pipeline blob export unavailable");
    }
    let Some((mut archive, len)) = open_archive(dir.join(PIPELINES))? else {
        return Err(std::io::Error::new(std::io::ErrorKind::NotFound, "pipeline archive missing"));
    };
    let wanted: HashSet<usize> = which.iter().filter_map(|(n, location, _)| location.is_none().then_some(*n)).collect();
    let mut entries = HashMap::new();
    if !wanted.is_empty() {
        scan_pipeline_records(&mut archive, len, |n, record| {
            if wanted.contains(&n) {
                entries.insert(n, record);
            }
        })?;
    }
    let mut ordered = Vec::with_capacity(which.len());
    for (n, location, shaders) in which {
        if let Some(location) = location {
            ordered.push((*n, location.record(&mut archive, len)?, shaders.as_ref()));
        } else if let Some(&record) = entries.get(n) {
            ordered.push((*n, record, None));
        }
    }
    let mut places = HashMap::new();
    let scan = ordered.iter().any(|(_, _, shaders)| shaders.is_none());
    if scan {
        scan_shaders(dir, |_, hash, at, len| { places.insert(hash, (at, len)); })?;
    }
    let shader_path = Arc::new(dir.join(SHADERS));
    let mut file = std::fs::File::open(shader_path.as_ref())?;
    let shader_len = file.metadata()?.len();
    let mut archive = archive.into_inner();
    let mut bytes = Vec::new();
    // Device and static-sampler initialization are process costs, not PSO costs.
    let _ = crate::host::host();
    for (n, entry, shaders) in ordered {
        if entry.read(&mut archive, &mut bytes).is_none() {
            return Err(std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "could not read pipeline record"));
        }
        if !scan {
            let stages = recorded_stages(&bytes).ok_or_else(|| std::io::Error::other("pipeline stage list changed"))?;
            let shaders = &shaders.unwrap().0;
            if stages.len() != shaders.len() { return Err(std::io::Error::other("pipeline stage count changed")); }
            for (stage, &(at, len)) in stages.iter().zip(shaders) {
                let hash = *stage.last_chunk::<32>().unwrap();
                if places.get(&hash) == Some(&(at, len)) { continue; }
                let header = at.checked_sub(37).filter(|_| at <= shader_len && u64::from(len) <= shader_len - at)
                    .ok_or_else(|| std::io::Error::other("shader location changed"))?;
                let mut bytes = [0; 37];
                file.seek(SeekFrom::Start(header))?;
                file.read_exact(&mut bytes)?;
                if bytes[1..33] != hash || u32::from_le_bytes(*bytes.last_chunk::<4>().unwrap()) != len {
                    return Err(std::io::Error::other("shader archive changed during warm-up"));
                }
                places.insert(hash, (at, len));
            }
        }
        each(n, None);
        let began = std::time::Instant::now();
        let mut read = |stage, hash: &[u8; 32]| read_archive_shader(&shader_path, &mut file, &places, stage, hash);
        let made = parse(&bytes, &mut read)
            .and_then(|(shaders, g, _)| HostPipeline::new(&shaders, g.as_deref()))
            .is_some();
        each(n, Some((began.elapsed().as_secs_f64() * 1e3, made)));
    }
    Ok(())
}

/// Materialize previously used pipelines on this process's device before title
/// execution. Driver-cache receipts are not treated as live GPU objects.
/// The archive remains local; no title code is executed by this operation.
pub fn preload_used(dir: &Path, jobs: usize, limit: Option<usize>, progress: impl Fn(usize, usize, usize) + Sync) -> usize {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
    const MAX_STARTUP_PIPELINES: usize = 4_096;
    const STARTUP_RESERVE: u64 = 3 << 30;
    super::library::prepare_warm_blob_catalog();
    let used = early_order(dir);
    if used.is_empty() { progress(0, 0, 0); return 0; }
    let Ok(Some((mut archive, len))) = open_archive(dir.join(PIPELINES)) else {
        progress(0, 0, 0);
        return 0;
    };
    let bad = startup_bad_keys(dir, &fingerprint());
    let limit = limit.unwrap_or(MAX_STARTUP_PIPELINES).min(MAX_STARTUP_PIPELINES);
    let entries = startup_entries(&mut archive, len, &used, &bad, Some(limit));
    let total = entries.len();
    progress(0, total, 0);
    if total == 0 { return 0; }
    let mut selected: Vec<_> = entries.iter().map(|&(_, record)| record).collect();
    selected.sort_unstable_by_key(|record| record.at);
    let mut wanted = HashSet::new();
    let mut prefix = [0; STAGE_PREFIX];
    let selected_only = selected.into_iter().all(|record| {
        match record.read_stage_prefix(&mut archive, &mut prefix) {
            Ok(stages) => {
                for stage in stages.into_iter().flatten() {
                    wanted.insert(*stage.last_chunk::<32>().unwrap());
                }
                true
            }
            Err(_) => false,
        }
    });
    let shader_path = Arc::new(dir.join(SHADERS));
    let Ok(Some((mut shader_archive, shader_len))) = open_archive(shader_path.as_ref().clone()) else {
        return 0;
    };
    let mut places = HashMap::new();
    let _ = scan_shader_records(&mut shader_archive, shader_len, |_, hash, at, len| {
        if !selected_only || wanted.contains(&hash) {
            places.insert(hash, (at, len));
        }
    });
    let shader_archive = shader_archive.into_inner();
    drop(wanted);
    let _ = crate::host::host();
    let next = AtomicUsize::new(0);
    let done = AtomicUsize::new(0);
    let ready = AtomicUsize::new(0);
    let memory_stop = AtomicBool::new(false);
    // Reopen the indexed files by handle so each compiler has independent
    // cursors, even if a cache path is concurrently replaced.
    let archive = Mutex::new(archive.into_inner());
    std::thread::scope(|scope| {
        for _ in 0..jobs.clamp(1, 8).min(total) {
            let (entries, places, next, done, ready, progress, archive, memory_stop, shader_path) =
                (&entries, &places, &next, &done, &ready, &progress, &archive, &memory_stop, &shader_path);
            let shader_archive = &shader_archive;
            scope.spawn(move || {
                let Some(mut file) = reopen_archive(shader_archive)
                    .or_else(|| std::fs::File::open(shader_path.as_ref()).ok()) else { return };
                let mut pipeline_file = {
                    let original = archive.lock().unwrap_or_else(|e| e.into_inner());
                    reopen_archive(&original)
                };
                let mut read = |stage, hash: &[u8; 32]| read_archive_shader(shader_path, &mut file, places, stage, hash);
                let mut bytes = Vec::new();
                while !memory_stop.load(Ordering::Relaxed) {
                    let index = next.fetch_add(1, Ordering::Relaxed);
                    let Some((_, record)) = entries.get(index) else { break; };
                    // Bound admission without paying for a system memory query
                    // on every pipeline. Already admitted work can finish.
                    if !cfg!(test) && index.is_multiple_of(16)
                        && warm_memory_headroom().is_some_and(|bytes| bytes < STARTUP_RESERVE)
                    {
                        memory_stop.store(true, Ordering::Relaxed);
                        break;
                    }
                    let loaded = if let Some(file) = pipeline_file.as_mut() {
                        record.read(file, &mut bytes)
                    } else {
                        record.read(&mut *archive.lock().unwrap_or_else(|e| e.into_inner()), &mut bytes)
                    };
                    let made = loaded.and_then(|()| parse(&bytes, &mut read))
                        .is_some_and(|(shaders, g, identity)| super::make::preload(shaders, g, identity));
                    if made { ready.fetch_add(1, Ordering::Relaxed); }
                    let count = done.fetch_add(1, Ordering::Relaxed) + 1;
                    if count.is_multiple_of(32) || count == total {
                        progress(count, total, ready.load(Ordering::Relaxed));
                    }
                }
            });
        }
    });
    let made = ready.load(Ordering::Relaxed);
    let done = done.load(Ordering::Relaxed);
    progress(done, total, made);
    if memory_stop.load(Ordering::Relaxed) {
        tracing::info!(done, total, ready = made, "startup pipeline preparation stopped at the memory reserve");
    }
    made
}

fn startup_bad_keys(dir: &Path, fingerprint: &str) -> HashSet<String> {
    std::fs::read_to_string(dir.join("warm-bad.txt"))
        .unwrap_or_default().lines().filter_map(|line| {
            let mut words = line.split_whitespace();
            (words.next()? == fingerprint).then(|| words.next().map(str::to_owned)).flatten()
        }).collect()
}

fn startup_entries(
    archive: &mut std::io::BufReader<std::fs::File>, len: u64,
    used: &HashMap<Arc<str>, Option<u32>>, bad: &HashSet<String>, limit: Option<usize>,
) -> Vec<(u32, PipelineRecord)> {
    let mut seen = HashSet::new();
    let mut entries = Vec::new();
    let mut rejected = Vec::new();
    let _ = scan_pipeline_records(archive, len, |_, record| {
        let Some(key) = record.key else { return };
        let hex = key_text(&key);
        let text = std::str::from_utf8(&hex).unwrap();
        if bad.contains(text) {
            rejected.push(record);
        } else if let Some(rank) = used.get(text) && seen.insert(key) {
            entries.push((rank.unwrap_or(u32::MAX), record));
        }
    });
    // Old unordered entries retain archive order within their priority.
    entries.sort_by_key(|(rank, _)| *rank);
    let mut bytes = Vec::new();
    seen.clear();
    for record in rejected {
        if let Some(identity) = record.canonical_key(archive, &mut bytes) {
            seen.insert(identity);
        }
    }
    entries.into_iter().filter(|&(_, record)| {
        record.canonical_key(archive, &mut bytes).is_some_and(|key| {
            let text = key_text(&key);
            !bad.contains(std::str::from_utf8(&text).unwrap()) && seen.insert(key)
        })
    }).take(limit.unwrap_or(usize::MAX)).collect()
}

struct PipelineRecipe<'a> {
    stages: &'a [[u8; 33]],
    graphics: Option<Box<GraphicsState>>,
    exact: bool,
}

fn recorded_stages(entry: &[u8]) -> Option<&[[u8; 33]]> {
    let count = usize::from(*entry.get(16)? & !EXACT_RECORD);
    if count == 0 || count > STAGES.len() { return None; }
    let stages = entry.get(17..17 + count * 33)?.as_chunks::<33>().0;
    stages.iter().all(|stage| usize::from(stage[0]) < STAGES.len()).then_some(stages)
}

impl<'a> PipelineRecipe<'a> {
    fn read(entry: &'a [u8]) -> Option<Self> {
        let stages = recorded_stages(entry)?;
        let exact = entry[16] & EXACT_RECORD != 0;
        let rest = &entry[17 + stages.len() * 33..];
        let (&graphics, rest) = rest.split_first()?;
        let graphics = match graphics {
            0 if rest.is_empty() || !exact => None,
            1 => Some(Box::new(GraphicsState::get(rest, exact)?)),
            _ => return None,
        };
        Some(Self { stages, graphics, exact })
    }

    fn shaders(&self) -> impl ExactSizeIterator<Item = (&'static str, &'a [u8; 32])> {
        self.stages.iter().map(|stage| (STAGES[usize::from(stage[0])], stage.last_chunk::<32>().unwrap()))
    }

    fn identity(&self) -> [u8; 32] {
        super::make::pipeline_components_identity(self.shaders(), self.graphics.as_deref())
    }
}

#[allow(clippy::type_complexity)]
fn parse(
    entry: &[u8],
    read: &mut impl FnMut(&'static str, &[u8; 32]) -> Option<Arc<Shader>>,
) -> Option<(Vec<Arc<Shader>>, Option<Box<GraphicsState>>, [u8; 32])> {
    let recipe = PipelineRecipe::read(entry)?;
    let identity = recipe.identity();
    if recipe.exact && identity[..16] != entry[..16] {
        return None;
    }
    let shaders = recipe.shaders().map(|(stage, hash)| read(stage, hash)).collect::<Option<_>>()?;
    Some((shaders, recipe.graphics, identity))
}

fn read_archive_shader(
    path: &Arc<PathBuf>, file: &mut std::fs::File, places: &HashMap<[u8; 32], (u64, u32)>, stage: &'static str, hash: &[u8; 32],
) -> Option<Arc<Shader>> {
    let mut loaded = None;
    let shader = super::archived_shader(stage, hash, || {
        let &(at, len) = places.get(hash)?;
        let mut bytes = vec![0; len as usize];
        file.seek(SeekFrom::Start(at)).ok()?;
        file.read_exact(&mut bytes).ok()?;
        loaded = Some(at);
        Some(bytes)
    })?;
    if let Some(at) = loaded { shader.note_archive(path.clone(), at); }
    Some(shader)
}

/// Calls `$f` with each number of a graphics state but its input elements',
/// as a place of 32 bits, in one order.
macro_rules! numbers {
    ($g:expr, $f:ident) => {{
        $f!($g.blend.AlphaToCoverageEnable.0);
        $f!($g.blend.IndependentBlendEnable.0);
        for t in &mut $g.blend.RenderTarget {
            $f!(t.BlendEnable.0);
            $f!(t.LogicOpEnable.0);
            $f!(t.SrcBlend.0);
            $f!(t.DestBlend.0);
            $f!(t.BlendOp.0);
            $f!(t.SrcBlendAlpha.0);
            $f!(t.DestBlendAlpha.0);
            $f!(t.BlendOpAlpha.0);
            $f!(t.LogicOp.0);
            $f!(t.RenderTargetWriteMask);
        }
        $f!($g.sample_mask);
        $f!($g.rasterizer.FillMode.0);
        $f!($g.rasterizer.CullMode.0);
        $f!($g.rasterizer.FrontCounterClockwise.0);
        $f!($g.rasterizer.DepthBias);
        $f!($g.rasterizer.DepthClipEnable.0);
        $f!($g.rasterizer.MultisampleEnable.0);
        $f!($g.rasterizer.AntialiasedLineEnable.0);
        $f!($g.rasterizer.ForcedSampleCount);
        $f!($g.rasterizer.ConservativeRaster.0);
        $f!($g.depth.DepthEnable.0);
        $f!($g.depth.DepthWriteMask.0);
        $f!($g.depth.DepthFunc.0);
        $f!($g.depth.StencilEnable.0);
        $f!($g.depth.StencilReadMask);
        $f!($g.depth.StencilWriteMask);
        for face in [&mut $g.depth.FrontFace, &mut $g.depth.BackFace] {
            $f!(face.StencilFailOp.0);
            $f!(face.StencilDepthFailOp.0);
            $f!(face.StencilPassOp.0);
            $f!(face.StencilFunc.0);
        }
        $f!($g.strip_cut.0);
        $f!($g.topology.0);
        $f!($g.targets.NumRenderTargets);
        for format in &mut $g.targets.RTFormats {
            $f!(format.0);
        }
        $f!($g.depth_format.0);
        $f!($g.samples.Count);
        $f!($g.samples.Quality);
    }};
}

impl GraphicsState {
    /// The state as bytes.
    fn put(&self, out: &mut Vec<u8>, wide_lengths: bool) {
        self.encode(wide_lengths, |bytes| out.extend_from_slice(bytes));
    }

    /// Use the archive's field order with full counts/lengths for live identity.
    pub(super) fn hash_into(&self, hash: &mut blake3::Hasher) {
        self.encode(true, |bytes| { hash.update(bytes); });
    }

    fn encode(&self, wide_lengths: bool, mut out: impl FnMut(&[u8])) {
        out(&[u8::from(self.depth_bounds)]);
        for f in [self.rasterizer.DepthBiasClamp, self.rasterizer.SlopeScaledDepthBias] {
            out(&f.to_le_bytes());
        }
        let mut plain = GraphicsState {
            blend: self.blend,
            sample_mask: self.sample_mask,
            rasterizer: self.rasterizer,
            depth: self.depth,
            strip_cut: self.strip_cut,
            topology: self.topology,
            targets: self.targets,
            depth_format: self.depth_format,
            samples: self.samples,
            ..Default::default()
        };
        macro_rules! write {
            ($x:expr) => {
                out(&($x as u32).to_le_bytes())
            };
        }
        numbers!(plain, write);
        if wide_lengths {
            out(&(self.inputs.len() as u64).to_le_bytes());
        } else {
            out(&[self.inputs.len() as u8]);
        }
        for (e, name) in self.inputs.iter().zip(&self.names) {
            let name = name.as_bytes();
            if wide_lengths {
                out(&(name.len() as u64).to_le_bytes());
            } else {
                out(&[name.len() as u8]);
            }
            out(name);
            for v in [
                e.SemanticIndex,
                e.Format.0 as u32,
                e.InputSlot,
                e.AlignedByteOffset,
                e.InputSlotClass.0 as u32,
                e.InstanceDataStepRate,
            ] {
                out(&v.to_le_bytes());
            }
        }
    }

    fn get(bytes: &[u8], wide_lengths: bool) -> Option<GraphicsState> {
        let mut g = GraphicsState::default();
        let (&bounds, mut rest) = bytes.split_first()?;
        g.depth_bounds = bounds != 0;
        let mut next = || {
            let (head, after) = rest.split_first_chunk::<4>()?;
            rest = after;
            Some(u32::from_le_bytes(*head))
        };
        g.rasterizer.DepthBiasClamp = f32::from_bits(next()?);
        g.rasterizer.SlopeScaledDepthBias = f32::from_bits(next()?);
        macro_rules! read {
            ($x:expr) => {
                $x = next()? as _
            };
        }
        numbers!(g, read);
        let length = |rest: &mut &[u8]| {
            if wide_lengths {
                let (head, after) = rest.split_first_chunk::<8>()?;
                *rest = after;
                usize::try_from(u64::from_le_bytes(*head)).ok()
            } else {
                let (&value, after) = rest.split_first()?;
                *rest = after;
                Some(usize::from(value))
            }
        };
        let count = length(&mut rest)?;
        if count > rest.len() / 25 { return None; }
        let mut elements = Vec::new();
        for _ in 0..count {
            let len = length(&mut rest)?;
            let (name, after) = rest.split_at_checked(len)?;
            let (numbers, after) = after.split_first_chunk::<24>()?;
            rest = after;
            let mut v = [0u32; 6];
            for (v, b) in v.iter_mut().zip(numbers.chunks_exact(4)) {
                *v = u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
            }
            elements.push((CString::new(name).ok()?, v));
        }
        if wide_lengths && !rest.is_empty() { return None; }
        g.names = elements.iter().map(|e| e.0.clone()).collect();
        g.inputs = g
            .names
            .iter()
            .zip(&elements)
            .map(|(name, (_, v))| D3D12_INPUT_ELEMENT_DESC {
                SemanticName: PCSTR(name.as_ptr().cast()),
                SemanticIndex: v[0],
                Format: DXGI_FORMAT(v[1] as i32),
                InputSlot: v[2],
                AlignedByteOffset: v[3],
                InputSlotClass: D3D12_INPUT_CLASSIFICATION(v[4] as i32),
                InstanceDataStepRate: v[5],
            })
            .collect();
        Some(g)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pipeline_archive_retry_does_not_append_completed_shader_bytes_again() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        let blocked = dir.join(PIPELINES);
        std::fs::create_dir(&blocked).unwrap();
        let shader = super::super::shader("vertex", &[1, 2, 3]);
        let mut expected = vec![0];
        expected.extend(shader.archive_hash);
        expected.extend(3u32.to_le_bytes());
        expected.extend([1, 2, 3]);
        let mut batch = ArchiveWrite {
            dir: dir.to_owned(),
            shaders: VecDeque::from([(0, shader)]),
            shader_written: 0,
            pipelines: vec![4, 5],
            pipeline_written: 0,
            added: 1,
        };
        assert!(batch.append().is_err());
        assert!(batch.shaders.is_empty());
        assert_eq!(batch.pipeline_written, 0);
        std::fs::remove_dir(&blocked).unwrap();
        batch.append().unwrap();
        assert_eq!(std::fs::read(dir.join(SHADERS)).unwrap(), expected);
        assert_eq!(std::fs::read(blocked).unwrap(), [4, 5]);
    }

    #[test]
    fn archived_shader_bytes_are_validated_once_then_shared() {
        let bytes = b"pipeline archive shader interning fixture";
        let hash = *blake3::hash(bytes).as_bytes();
        assert!(super::super::archived_shader("vertex", &hash, || Some(vec![0; bytes.len()])).is_none());
        let first = super::super::archived_shader("vertex", &hash, || Some(bytes.to_vec())).unwrap();
        let next = super::super::archived_shader("vertex", &hash, || panic!("interned archive shader was reread")).unwrap();
        assert_eq!(first.archive_hash, hash);
        assert!(Arc::ptr_eq(&first, &next));
    }

    #[test]
    fn startup_prioritizes_saved_first_requests_before_applying_the_limit() {
        let directory = tempfile::tempdir().unwrap();
        let dir = directory.path();
        let mut records = Vec::new();
        let mut push = |key: [u8; 16], count: u8, digest: u8| {
            records.extend_from_slice(&51u32.to_le_bytes());
            records.extend_from_slice(&key);
            records.extend_from_slice(&[count, 5]);
            records.extend_from_slice(&[digest; 32]);
            records.push(0);
        };
        for id in [1, 2, 3, 4, 3] {
            push([id; 16], 1, id);
        }
        let exact = |digest| {
            let identity = super::super::make::pipeline_components_identity(std::iter::once(("compute", &[digest; 32])), None);
            *identity.first_chunk::<16>().unwrap()
        };
        push(exact(3), EXACT_RECORD | 1, 3);
        push(exact(4), EXACT_RECORD | 1, 4);
        std::fs::write(dir.join(PIPELINES), records).unwrap();
        let key = |id| format!("{id:02x}").repeat(16);
        let exact_key = |digest| String::from_utf8(key_text(&exact(digest)).to_vec()).unwrap();
        std::fs::write(dir.join("early-pipelines.txt"), format!(
            "OceanDrive pipeline first-use v1\nR {}\nR {}\nR {}\nR {}\nU {}\nR {}\nR {}",
            key(3), exact_key(3), key(4), exact_key(4), key(1), key(2), key(5),
        )).unwrap();
        let used = early_order(dir);
        assert!(!used.contains_key(key(5).as_str()));
        let bad = HashSet::from([key(4)]);
        let (mut archive, len) = open_archive(dir.join(PIPELINES)).unwrap().unwrap();
        let selected = startup_entries(&mut archive, len, &used, &bad, Some(2));
        let mut archive = archive.into_inner();
        let mut bytes = Vec::new();
        let keys: Vec<_> = selected.into_iter().map(|(_, record)| {
            record.read(&mut archive, &mut bytes).unwrap();
            assert_eq!(bytes.first_chunk::<16>().copied(), record.key);
            String::from_utf8(key_text(&record.key.unwrap()).to_vec()).unwrap()
        }).collect();
        assert_eq!(keys, [key(3), key(2)]);
    }

    // Opt-in local integration: the archive stays outside the repository.
    // No game is run, and the second pass must reuse the same live objects.
    #[test]
    fn startup_preparation_reuses_live_pipelines_without_driver_calls() {
        let Some(dir) = std::env::var_os("VICTORY_TEST_PIPELINE_CACHE") else { return };
        let dir = PathBuf::from(dir);
        use_translations(dir.with_file_name("shaders"));
        let ready = preload_used(&dir, 1, Some(4), |_, _, _| {});
        assert!(ready > 0, "the provided local archive must contain usable pipelines");
        let before = super::super::library::MADE.load(std::sync::atomic::Ordering::Relaxed);
        let again = preload_used(&dir, 1, Some(4), |_, _, _| {});
        assert_eq!(again, ready);
        assert_eq!(super::super::library::MADE.load(std::sync::atomic::Ordering::Relaxed), before,
            "the second preparation must not call the driver's PSO creation path");
        // The serialized title key must also match what normal pipeline creation computes.
        let used = early_order(&dir);
        let bad = startup_bad_keys(&dir, &fingerprint());
        let (mut archive, len) = open_archive(dir.join(PIPELINES)).unwrap().unwrap();
        let entries = startup_entries(&mut archive, len, &used, &bad, Some(4));
        let mut archive = archive.into_inner();
        let mut places = HashMap::new();
        walk_shaders(&dir, |_, hash, at, len| { places.insert(hash, (at, len)); });
        let shader_path = Arc::new(dir.join(SHADERS));
        let mut file = std::fs::File::open(shader_path.as_ref()).unwrap();
        let mut read = |stage, hash: &[u8; 32]| read_archive_shader(&shader_path, &mut file, &places, stage, hash);
        let mut handed_over = 0;
        let mut entry = Vec::new();
        for (_, record) in entries {
            record.read(&mut archive, &mut entry).unwrap();
            let key = key_text(&record.key.unwrap());
            let Some((shaders, graphics, _)) = parse(&entry, &mut read) else { continue };
            let legacy = (entry[16] & EXACT_RECORD == 0).then(|| super::super::make::legacy_key(&shaders, graphics.as_deref()));
            let pending = super::super::make::Pending::create(shaders, graphics);
            assert_eq!(legacy.as_deref().unwrap_or_else(|| pending.key()), std::str::from_utf8(&key).unwrap());
            if super::super::make::ready(&pending).is_some() { handed_over += 1; }
        }
        assert_eq!(handed_over, ready);
        assert_eq!(super::super::library::MADE.load(std::sync::atomic::Ordering::Relaxed), before,
            "normal pipeline requests must reuse the prepared object too");
    }

    #[test]
    fn a_state_comes_back_as_it_was() {
        let mut g = GraphicsState { sample_mask: 7, depth_bounds: true, ..Default::default() };
        g.rasterizer.DepthBias = -3;
        g.rasterizer.SlopeScaledDepthBias = 1.25;
        g.blend.RenderTarget[3].RenderTargetWriteMask = 5;
        g.depth.StencilReadMask = 9;
        g.targets.NumRenderTargets = 2;
        g.targets.RTFormats[1] = DXGI_FORMAT_R8_UNORM;
        g.depth_format = DXGI_FORMAT_D32_FLOAT;
        g.names = vec![CString::new("POSITION").unwrap(), CString::new("T").unwrap()];
        g.inputs = g
            .names
            .iter()
            .enumerate()
            .map(|(n, name)| D3D12_INPUT_ELEMENT_DESC {
                SemanticName: PCSTR(name.as_ptr().cast()),
                SemanticIndex: n as u32,
                Format: DXGI_FORMAT_R32G32_FLOAT,
                InputSlot: 2,
                AlignedByteOffset: D3D12_APPEND_ALIGNED_ELEMENT,
                InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_INSTANCE_DATA,
                InstanceDataStepRate: 4,
            })
            .collect();
        let mut bytes = Vec::new();
        g.put(&mut bytes, true);
        let back = GraphicsState::get(&bytes, true).expect("whole");
        assert_eq!(back.describe(), g.describe());
        assert!(GraphicsState::get(&bytes[..bytes.len() - 1], true).is_none());
        assert!(GraphicsState::get(&bytes[..9], true).is_none());
    }

    #[test]
    fn a_torn_end_is_not_read() {
        let dir = std::env::temp_dir().join(format!("victory-known-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let mut bytes = Vec::new();
        for n in 0..3u8 {
            bytes.extend(20u32.to_le_bytes());
            bytes.extend([n; 20]);
        }
        std::fs::write(dir.join(PIPELINES), &bytes[..bytes.len() - 5]).unwrap();
        assert_eq!(count(&dir), 2);
        assert_eq!(keys(&dir)[1], "01".repeat(16));
        assert_eq!(walk_pipelines(&dir, |_, _| ()), 48);
        let mut shader = vec![5u8];
        shader.extend([9; 32]);
        shader.extend(4u32.to_le_bytes());
        shader.extend([1, 2, 3, 4]);
        let one = shader.len() as u64;
        shader.extend_from_slice(&shader.clone()[..20]);
        std::fs::write(dir.join(SHADERS), &shader).unwrap();
        let mut seen = Vec::new();
        assert_eq!(walk_shaders(&dir, |stage, hash, at, len| seen.push((stage, hash[0], at, len))), one);
        assert_eq!(seen, [(5, 9, 37, 4)]);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

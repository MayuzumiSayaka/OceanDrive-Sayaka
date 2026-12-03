use super::DIR;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed};
use windows::Win32::Graphics::Direct3D12::{D3D12_CACHED_PIPELINE_STATE, ID3D12PipelineState};

const DIRECTORY: &str = "warm-pso-v1";
const MAX_BLOB: usize = 8 << 20;
const MAX_READING: usize = 64 << 20;
static EXPORT: OnceLock<PathBuf> = OnceLock::new();
static READING: AtomicUsize = AtomicUsize::new(0);
static USED: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
type BlobKeys = Box<[[u8; 32]]>;
static CATALOG: OnceLock<Option<BlobKeys>> = OnceLock::new();
static CATALOG_MISSES: AtomicU64 = AtomicU64::new(0);

pub(super) fn benchmark_line() {
    let [accepted, rejected, accepted_bytes] = take_activity();
    tracing::info!(accepted, rejected, accepted_bytes, active_bytes = READING.load(Relaxed),
        absent_files_skipped = CATALOG_MISSES.swap(0, Relaxed), "benchmark offline pipeline blobs");
}

pub(super) fn take_activity() -> [u64; 3] {
    USED.each_ref().map(|counter| counter.swap(0, Relaxed))
}

pub(super) fn export(dir: &Path) -> io::Result<()> {
    let dir = dir.join(DIRECTORY);
    fs::create_dir_all(&dir)?;
    let _ = EXPORT.set(dir);
    Ok(())
}

fn folder() -> Option<&'static Path> {
    static FOLDER: OnceLock<Option<PathBuf>> = OnceLock::new();
    FOLDER.get_or_init(|| {
        let root = EXPORT.get().cloned().or_else(|| DIR.get().map(|dir| dir.join(DIRECTORY)))?;
        root.is_dir().then(|| root.join(crate::pipeline::known::fingerprint()))
    }).as_deref()
}

/// A play session uses the blobs present at startup. Warm-up exporters
/// keep live lookups because other helpers can add entries while they run.
pub(super) fn prepare_catalog() {
    if EXPORT.get().is_some() { return; }
    let Some(folder) = folder() else { return };
    let _ = CATALOG.get_or_init(|| match read_catalog(folder) {
        Ok(keys) => {
            tracing::info!(entries = keys.len(), "offline Windows pipeline blob catalog prepared");
            Some(keys)
        }
        Err(error) => {
            tracing::debug!(%error, "offline Windows pipeline blobs use direct lookups");
            None
        }
    });
}

fn read_catalog(folder: &Path) -> io::Result<BlobKeys> {
    const MAX_KEYS: usize = 65_536;
    let mut keys = Vec::new();
    let entries = match fs::read_dir(folder) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(keys.into_boxed_slice()),
        Err(error) => return Err(error),
    };
    for entry in entries {
        let name = entry?.file_name();
        let Some(name) = name.to_str() else { continue };
        let Some((stem, suffix)) = name.rsplit_once('.') else { continue };
        if !suffix.eq_ignore_ascii_case("pso") { continue; }
        let Ok(mut key) = <[u8; 32]>::try_from(stem.as_bytes()) else { continue };
        if !key.iter().all(u8::is_ascii_hexdigit) { continue; }
        key.make_ascii_lowercase();
        if keys.len() == MAX_KEYS { return Err(io::Error::other("pipeline blob catalog exceeds its entry budget")); }
        keys.push(key);
    }
    keys.sort_unstable();
    keys.dedup();
    Ok(keys.into_boxed_slice())
}

fn filename(key: &str) -> Option<PathBuf> {
    if EXPORT.get().is_none() && key.len() == 32
        && let Some(keys) = CATALOG.get().and_then(Option::as_deref)
        && keys.binary_search_by(|known| known.as_slice().cmp(key.as_bytes())).is_err()
    {
        CATALOG_MISSES.fetch_add(1, Relaxed);
        return None;
    }
    let folder = folder()?;
    Some(folder.join(key).with_extension("pso"))
}

struct Reading(usize);

impl Drop for Reading {
    fn drop(&mut self) { READING.fetch_sub(self.0, Relaxed); }
}

fn read_blob(path: &Path) -> Option<(Vec<u8>, Reading)> {
    let mut file = File::open(path).ok()?;
    let len = usize::try_from(file.metadata().ok()?.len()).ok()?;
    if len == 0 || len > MAX_BLOB { return None; }
    READING.fetch_update(Relaxed, Relaxed, |used| used.checked_add(len).filter(|&next| next <= MAX_READING)).ok()?;
    let reading = Reading(len);
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(len).ok()?;
    bytes.resize(len, 0);
    file.read_exact(&mut bytes).ok()?;
    Some((bytes, reading))
}

fn write_blob(path: &Path, pso: &ID3D12PipelineState) -> io::Result<()> {
    // SAFETY: the driver supplies an owned, immutable blob for this PSO.
    let blob = unsafe { pso.GetCachedBlob() }.map_err(io::Error::other)?;
    let len = unsafe { blob.GetBufferSize() };
    if len == 0 || len > MAX_BLOB { return Ok(()); }
    let data = unsafe { std::slice::from_raw_parts(blob.GetBufferPointer().cast::<u8>(), len) };
    let parent = path.parent().expect("warm pipeline cache directory");
    fs::create_dir_all(parent)?;
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let pending = path.with_extension(format!("{}.{}.pending", std::process::id(), NEXT.fetch_add(1, Relaxed)));
    let mut file = OpenOptions::new().write(true).create_new(true).open(&pending)?;
    let result: io::Result<()> = (move || {
        file.write_all(data)?;
        file.sync_data()?;
        Ok(())
    })().and_then(|()| fs::rename(&pending, path));
    if result.is_err() { let _ = fs::remove_file(pending); }
    result
}

pub(super) fn create(
    key: &str, create: impl Fn(D3D12_CACHED_PIPELINE_STATE) -> windows::core::Result<ID3D12PipelineState>,
) -> windows::core::Result<ID3D12PipelineState> {
    let path = filename(key);
    if let Some((bytes, _reading)) = path.as_deref().and_then(read_blob) {
        let desc = D3D12_CACHED_PIPELINE_STATE { pCachedBlob: bytes.as_ptr().cast(), CachedBlobSizeInBytes: bytes.len() };
        if let Ok(pso) = create(desc) {
            USED[0].fetch_add(1, Relaxed);
            USED[2].fetch_add(bytes.len() as u64, Relaxed);
            static FIRST: std::sync::Once = std::sync::Once::new();
            FIRST.call_once(|| tracing::info!("offline Windows pipeline blob accepted"));
            return Ok(pso);
        }
        USED[1].fetch_add(1, Relaxed);
    }
    let pso = create(D3D12_CACHED_PIPELINE_STATE::default())?;
    if EXPORT.get().is_some() && let Some(path) = path {
        if let Err(error) = write_blob(&path, &pso) {
            static FIRST: std::sync::Once = std::sync::Once::new();
            FIRST.call_once(|| tracing::warn!(%error, "could not persist an offline Windows pipeline blob"));
        }
    }
    Ok(pso)
}

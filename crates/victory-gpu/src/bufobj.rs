//! Lightweight upload-only buffer object classification & range-tracked ring.
//!
//! Buffers created in write-combined or GPU-coherent memory without GPU-write
//! bind flags (`0x80 | 0x104 | 0x108`) and without CPU readback (`bit 2`) are
//! classified at creation time as upload-only buffer objects. Writes route
//! through [`rings::UploadRing`] with [`seen::SeenRanges`], avoiding dirty-page
//! watches and CPU readback tracking.

pub mod rings;
pub mod seen;

use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};

pub const GPU_WRITE_FLAGS: u32 = 0x80 | 0x104 | 0x108;
pub const CPU_READ_FLAG: u32 = 1 << 2;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BufferClass {
    UploadOnly,
    General,
}

#[inline]
pub fn classify(write_combined_or_coherent: bool, bind_flags: u32, cpu_flags: u32) -> BufferClass {
    if write_combined_or_coherent
        && (bind_flags & GPU_WRITE_FLAGS) == 0
        && (cpu_flags & CPU_READ_FLAG) == 0
    {
        BufferClass::UploadOnly
    } else {
        BufferClass::General
    }
}

pub struct Entry {
    pub base: u64,
    pub size: u64,
    pub seen: seen::SeenRanges,
}

struct Registry {
    entries: HashMap<u64, Entry>,
    ring: rings::UploadRing,
}

static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();

fn registry() -> &'static Mutex<Registry> {
    REGISTRY.get_or_init(|| {
        Mutex::new(Registry {
            entries: HashMap::new(),
            ring: rings::UploadRing::default(),
        })
    })
}

pub fn register(base: u64, size: u64) {
    if base == 0 || size == 0 {
        return;
    }
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.entries.insert(
        base,
        Entry {
            base,
            size,
            seen: seen::SeenRanges::default(),
        },
    );
}

pub fn unregister(base: u64) {
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.entries.remove(&base);
}

pub fn record_write(base: u64, offset: u64, len: u64) -> bool {
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    let Some(entry) = reg.entries.get_mut(&base) else {
        return false;
    };
    entry.seen.record(offset, len.min(entry.size.saturating_sub(offset)));
    true
}

pub fn take_dirty_ranges(base: u64) -> Vec<(u64, u64)> {
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.entries
        .get_mut(&base)
        .map_or_else(Vec::new, |e| e.seen.drain_merged())
}

pub fn finish_submission(submit_fence: u64) {
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.ring.finish_submission(submit_fence);
}

pub fn reclaim(completed_fence: u64) {
    let mut reg = registry().lock().unwrap_or_else(|e| e.into_inner());
    reg.ring.reclaim(completed_fence);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_upload_only_at_creation() {
        assert_eq!(classify(true, 0, 0), BufferClass::UploadOnly);
        assert_eq!(classify(false, 0, 0), BufferClass::General);
        assert_eq!(classify(true, 0x80, 0), BufferClass::General);
        assert_eq!(classify(true, 0x104, 0), BufferClass::General);
        assert_eq!(classify(true, 0x108, 0), BufferClass::General);
        assert_eq!(classify(true, 0, CPU_READ_FLAG), BufferClass::General);
    }
}

//! Texture contents the title writes itself (decision 0007, "Texture
//! memory"): streamed pages, layout-library copies, movie frames, glyph
//! atlases. Such a texture lives in console memory in its tiled layout;
//! before a submission samples its host copy, the memory is detiled into a
//! staging buffer when its content changed, and the staging buffer is
//! copied into the host texture.
//!
//! "Changed" means a page of the memory was written since the last detiling
//! ([`crate::watch`]), in write-watched memory; in physical-page views,
//! which cannot be watched, a content hash of the whole memory at every
//! submission that samples it.
//!
//! shortcut: a change detiles the whole texture, not the pages written.
//! Only textures read through descriptor tables are brought up to date
//! (directly indexed views are not known per draw); plane 0 is uploaded
//! (every mip and array slice), depth and stencil planes are not.

pub(crate) mod ahead;
pub(crate) mod converted;

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use windows::Win32::Graphics::Direct3D12::*;

use crate::host::{HostList, host};
use crate::object::This;

macro_rules! once {
    ($($arg:tt)*) => {{
        static ONCE: std::sync::Once = std::sync::Once::new();
        ONCE.call_once(|| tracing::warn!($($arg)*));
    }};
}

#[derive(Clone, Copy)]
struct NativeUploadPart {
    source: victory_formats::pc_texture::Part,
    offset: usize,
    pitch: usize,
    span: usize,
}

impl NativeUploadPart {
    fn bytes(self) -> usize {
        self.source.row_bytes * self.source.rows
    }
}

/// A texture's upload state: the staging buffer laid out as the host
/// texture's subresources, and what was last detiled.
pub(crate) struct Staging {
    /// A buffer of its own, or the block [`Staging::piece`] is part of.
    buffer: ID3D12Resource,
    /// Where in `buffer` it begins (the footprints count from there).
    base: u64,
    /// Back in the pool with the last list that names it.
    _piece: Option<crate::pool::StagingPiece>,
    /// Its bytes.
    #[cfg(feature = "diagnostics")]
    size: u64,
    data: *mut u8,
    geometry: Arc<crate::resource::TextureUploadLayout>,
    layout: StagingLayout,
    source_format: u32,
    stream_prepared: Option<StreamPrepared>,
    /// Complete guarded uploads can release the staging cache reference.
    guarded_deferred: bool,
    /// Mips per array slice, of the title's texture.
    mips: u32,
    /// The first of them that is read and uploaded
    /// (`crate::resource::held_only`), the one the host copy begins at, and
    /// the bytes of title memory read.
    first: u32,
    level0: u32,
    read: usize,
    /// Which host copy it uploads into, and what that is told to hold.
    serial: u64,
    /// Lookup key only; no borrowed title resource is dereferenced at retirement.
    resource_key: usize,
    holds: Arc<crate::resource::Holds>,
    /// Evidence for the heap slot that schedules this upload.
    upload_evidence: Option<Fingerprint>,
    /// Made by the pass over textures picked by index, for one upload
    /// ([`once`]): read when the list is submitted, and never looked at again.
    once: std::sync::atomic::AtomicBool,
    /// The staging buffer's bytes (counted in `STAGED` while it lives).
    bytes: u64,
    memory: *const u8,
    last: Mutex<Last>,
    /// Whether the staging buffer was detiled since a submitted list last
    /// uploaded it, and whether one has uploaded it at all: a list records
    /// the upload only then. (Every list that sampled a title texture
    /// uploaded all of it again, changed or not: 5,411 subresource copies
    /// of 1,120 textures in one frame of run 18.)
    dirty: std::sync::atomic::AtomicBool,
    /// Subresources changed since their last submission-time upload.
    pending_parts: Mutex<Vec<bool>>,
    uploaded: std::sync::atomic::AtomicBool,
    /// When a list last recorded a use of it (`crate::host::moment`).
    used: std::sync::atomic::AtomicU64,
    /// How many bytes of the texture's memory were mapped when a list last
    /// recorded an upload of it ([`fill_unlocked`]; 0: not asked).
    expected: std::sync::atomic::AtomicU64,
    /// Levels on demand (`crate::tiles`): the texture's host copy was made
    /// without memory of its own when the staging buffer was made.
    on_demand: bool,
    /// For such a texture: the levels that were the title's at the last
    /// detiling (a bit a level; the staging buffer holds zeros for the
    /// others), and what that was judged by ([`Staging::judgement`]).
    detiled: std::sync::atomic::AtomicU32,
    judged: [std::sync::atomic::AtomicU64; 2],
    /// For such a texture: when an upload last left a held level without
    /// tiles (`crate::host::moment`, never 0; 0: none did). The upload is
    /// recorded again about a second later if the card has room by then
    /// ([`upload`]).
    waiting: std::sync::atomic::AtomicU64,
    /// Recorded for a one-shot decoration bake (`BAKING`): submission-time
    /// refresh must wait for title memory to stop remapping
    /// (`title_memory_reading`) instead of taking `no_wait()` /
    /// `refresh_unlocked()` or the 30-frame partial-read throttle.
    exact: std::sync::atomic::AtomicBool,
}

/// What a texture's staging buffer holds: the hash of the memory detiled
/// (memory not watched), or the write-watch asking it was detiled after.
#[derive(Default)]
struct Last {
    /// The staging allocation has already been used by a refresh.
    refreshed: bool,
    hash: Option<Digest>,
    /// The last complete guarded read used by the staging refresh.
    guarded: Option<GuardedSnapshot>,
    /// One proof per selected slice prefix when larger array mips are absent.
    native_array: Option<Arc<NativeArrayRevision>>,
    /// Rows prepared for a populated host copy, awaiting their first refresh.
    adopted_prefill: bool,
    asked: u64,
    /// Frame and mapping revision of the last partial read.
    partial: Option<(u64, u64)>,
    /// Until this frame a guarded texture is hashed at every check: its
    /// first checks, and after the hash found a change the guard had not
    /// seen ([`hot_textures`]). 0: not checked under the guard yet.
    hot_until: u64,
    /// Linear planes the CPU writes ([`Staging::movie_plane`]): the digest of
    /// the memory at the last asking ([`Staging::plane_unchanged`]), the frame
    /// of that asking and what it found, how many askings in a row found it
    /// changed, and the frame until which it is taken as changing unasked.
    plane: Option<Digest>,
    plane_frame: u64,
    plane_same: bool,
    plane_changes: u32,
    plane_trust_until: u64,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct NativeArrayRevision {
    key: [u8; 32],
    start: usize,
    bytes: usize,
    stride: usize,
    prefix: usize,
    slices: Vec<crate::watch::PublishedRevision>,
}

impl NativeArrayRevision {
    fn covers(&self, start: usize, bytes: usize) -> bool {
        self.start == start && self.bytes == bytes
    }

    fn current(&self) -> bool {
        self.slices.iter().enumerate().all(|(slice, &revision)| {
            crate::watch::published_revision(self.start + slice * self.stride, self.prefix) == Some(revision)
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GuardedSnapshot {
    Whole(crate::watch::PublishedRevision),
    Sparse(crate::watch::PublishedRevision),
}

impl GuardedSnapshot {
    fn revision(start: usize, len: usize) -> Option<Self> {
        crate::watch::published_revision(start, len).map(Self::Whole)
            .or_else(|| crate::watch::sparse_revision(start, len).map(Self::Sparse))
    }
}

/// Whether a linear plane the CPU writes is uploaded again only when its
/// memory changed (`VICTORY_PLANE_SAME=0`: by every list that uses it, every
/// frame, as before).
///
/// Every single-level linear R8 texture counts as such a plane (a video's
/// frames are), and each list that used one filled an upload buffer with all
/// of it when it was submitted, changed or not: in the profile of run
/// opt3-prof2 (a world cutscene, no video) a fifth of the submitting thread's
/// samples were `fill_plane`, and the frame line had 19 ms and 25 MB of
/// textures a frame.
fn plane_same() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_PLANE_SAME").is_none_or(|v| v != "0"))
}

/// Since the start: uploads of such planes recorded, uploads left out as the
/// memory was what the last asking found, and their bytes.
static PLANES: [std::sync::atomic::AtomicU64; 3] = [const { std::sync::atomic::AtomicU64::new(0) }; 3];

/// Frames a guarded texture is hashed at every check from its first check,
/// and after the hash found a change the guard did not see.
const HOT_FRAMES: u64 = 64;

/// Whether a guarded texture whose memory the hash found changed although
/// the guard saw no write is hashed at every check for a while
/// ([`HOT_FRAMES`]), not every eighth frame. A title that writes such a
/// texture through another view of its pages (the guard sees none of it)
/// every frame, a video's frames in a ring of three, showed each one up
/// to eight frames late and in turns: the boot logo video and the loading
/// animation flickered between old and new pictures (fx-flicker run 1441:
/// the presented picture cycled through three, a new one every eight
/// frames). A texture also starts hot, for the ones written that way from
/// the start (the six-star screen of the first seconds, which the hash
/// never caught changing). `VICTORY_TEXTURE_HOT=0`: every eighth frame
/// only, as before.
fn hot_textures() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_HOT").is_none_or(|v| v != "0"))
}

// SAFETY: the staging mapping is written only at submission, under
// `last`'s lock; the title memory is only read.
unsafe impl Send for Staging {}
// SAFETY: as above.
unsafe impl Sync for Staging {}

#[derive(Default)]
struct StagingCache {
    entries: HashMap<usize, Arc<Staging>>,
    building: HashMap<usize, u64>,
}

static STAGING: Mutex<Option<StagingCache>> = Mutex::new(None);

/// How a texture the host writes is copied into the texture
/// of a view the title placed in its memory in another format
/// ([`alias`]): every level of every layer as each of the two formats lays
/// it out for a copy (the same bytes: the texels are as wide), the written
/// texture's layout first.
struct Through {
    bytes: u64,
    copies: [u64; 2],
    parts: Vec<(
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
        D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
    )>,
}

/// The most levels times layers [`alias`] copies (a cube of nine levels).
const ALIAS_PARTS: u32 = 54;

/// The copy layouts of [`alias`], by the placed view's texture.
static THROUGH: Mutex<Option<HashMap<usize, Arc<Through>>>> = Mutex::new(None);
static ALIAS_DIRECT_COPIES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn can_copy_alias_directly(dst: &crate::resource::HostTexture, src: &crate::resource::HostTexture) -> bool {
    const DEPTH_STENCIL: u32 = 0x2;
    if dst.tiled.is_some() || src.tiled.is_some() || (dst.flags() | src.flags()) & DEPTH_STENCIL != 0 {
        return false;
    }
    let (a, b) = (dst.upload_desc(), src.upload_desc());
    crate::resource::family(a.Format.0 as u32) == crate::resource::family(b.Format.0 as u32)
        && a.Dimension == b.Dimension && a.Width == b.Width && a.Height == b.Height
        && a.DepthOrArraySize == b.DepthOrArraySize && a.MipLevels == b.MipLevels
        && a.SampleDesc.Count == b.SampleDesc.Count && a.SampleDesc.Quality == b.SampleDesc.Quality
}

/// Brings `placed`, the texture of a view the title placed in the memory
/// of `source` in another format (`crate::resource::alias_of`), up to date
/// with what the host wrote to `source`: the texels of every level and
/// layer are copied as they are. Compatible Windows formats copy directly,
/// and cross-family formats use a buffer. Recorded the first time
/// the list reads the view
/// and again whenever the list used `source` in another way since (wrote
/// it, or read it itself). Leaves `placed` in the copy destination state,
/// as [`upload`] does. Returns the exact Windows destination prepared.
pub(crate) fn alias(list: &HostList, placed: This, source: This) -> Option<Arc<crate::resource::HostTexture>> {
    use windows::core::Interface;
    const TARGET_OR_UNORDERED: u32 = 0x4 | 0x8;
    const COPY_DEST: u32 = 0x400;
    const COPY_SOURCE: u32 = 0x800;
    // (All of its levels: the copy is level by level.)
    crate::resource::want_level(placed, 0);
    let dst_copy = crate::resource::host_copy(placed)?;
    let src_copy = crate::resource::host_copy(source)?;
    let (to, from) = (&dst_copy.texture, &src_copy.texture);
    if to.as_raw() == from.as_raw() {
        return Some(dst_copy);
    }
    let copies = [dst_copy.serial, src_copy.serial];
    if list.alias_copy_current(placed as usize, copies, &src_copy, COPY_SOURCE) {
        return Some(dst_copy);
    }
    let direct = can_copy_alias_directly(&dst_copy, &src_copy);
    let staged = if direct {
        None
    } else {
        let host = host()?;
        let mut map = THROUGH.lock().unwrap_or_else(|e| e.into_inner());
        let map = map.get_or_insert_with(HashMap::new);
        Some(match map.get(&(placed as usize)).filter(|through| through.copies == copies) {
            Some(through) => through.clone(),
            None => {
                let (of_from, of_to) = (src_copy.upload_desc(), dst_copy.upload_desc());
                // Levels times layers (a volume's slices are one part).
                let count = |d: &D3D12_RESOURCE_DESC| {
                    let layers = if d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D {
                        1
                    } else {
                        u32::from(d.DepthOrArraySize)
                    };
                    u32::from(d.MipLevels) * layers
                };
                let parts = count(&of_from);
                if parts == 0 || parts > ALIAS_PARTS || parts != count(&of_to) {
                    return None;
                }
                let mut rows = [(); 2]
                    .map(|()| vec![D3D12_PLACED_SUBRESOURCE_FOOTPRINT::default(); parts as usize]);
                let mut bytes = [0u64; 2];
                // SAFETY: plain queries; the out pointers are ours and
                // hold `parts` layouts each.
                unsafe {
                    host.device.GetCopyableFootprints(
                        &of_from,
                        0,
                        parts,
                        0,
                        Some(rows[0].as_mut_ptr()),
                        None,
                        None,
                        Some(&mut bytes[0]),
                    );
                    host.device.GetCopyableFootprints(
                        &of_to,
                        0,
                        parts,
                        0,
                        Some(rows[1].as_mut_ptr()),
                        None,
                        None,
                        Some(&mut bytes[1]),
                    );
                }
                let alike = rows[0].iter().zip(&rows[1]).all(|(a, b)| {
                    let (fa, fb) = (a.Footprint, b.Footprint);
                    a.Offset == b.Offset
                        && (fa.Width, fa.Height, fa.Depth, fa.RowPitch)
                            == (fb.Width, fb.Height, fb.Depth, fb.RowPitch)
                });
                if bytes[0] == 0 || bytes[0] != bytes[1] || !alike {
                    return None;
                }
                tracing::info!(
                    view = ?placed,
                    texture = ?source,
                    width = of_from.Width,
                    height = of_from.Height,
                    parts,
                    written_as = of_from.Format.0,
                    read_as = of_to.Format.0,
                    "a view placed in the memory of a texture the host writes, in another format: read from that texture by a copy on the host"
                );
                let [of_written, of_read] = rows;
                let through = Arc::new(Through {
                    bytes: bytes[0],
                    copies,
                    parts: of_written.into_iter().zip(of_read).collect(),
                });
                map.insert(placed as usize, through.clone());
                through
            }
        })
    };
    let staged = match staged {
        Some(through) => {
            let scratch = list.alias_copy_scratch(through.bytes)?;
            Some((through, scratch))
        }
        None => None,
    };
    let first = list.first_alias_copy(placed as usize, copies);
    // The source's first use in the list records nothing (its prelude
    // brings it to the state); a use in another way since the last copy
    // shows as a change of state.
    let before = list.transition_copy(&src_copy, COPY_SOURCE).map(|(texture, before, after)| {
        let barrier = crate::host::transition(
            texture,
            D3D12_RESOURCE_STATES(before as i32),
            D3D12_RESOURCE_STATES(after as i32),
        );
        // SAFETY: an open list and a live texture.
        unsafe { list.list.ResourceBarrier(&[barrier]) };
        before
    });
    if !first && before.is_none() {
        return Some(dst_copy);
    }
    card_writes(list, placed, &dst_copy, None);
    crate::list::ensure_state_copy(list, &dst_copy, COPY_DEST);
    list.flush_barriers();
    #[cfg(feature = "diagnostics")]
    list.note_op(|| format!("alias copy of {source:?} into {placed:?}"));
    if let Some((through, scratch)) = staged {
        copy_alias_via_scratch(list, to, from, &through, &scratch);
    } else {
        // SAFETY: distinct resources with the same shape and format family.
        // The retained copies above are in the source and destination states.
        unsafe { list.list.CopyResource(to, from) };
        ALIAS_DIRECT_COPIES.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    }
    // A draw that also writes the source (a view of it handled before
    // this one) needs it in that state again; the next read of the alias
    // then copies once more, as it must after a write.
    if let Some(before) = before
        && before & TARGET_OR_UNORDERED != 0
    {
        crate::list::ensure_state_copy(list, &src_copy, before);
    }
    Some(dst_copy)
}

fn copy_alias_via_scratch(list: &HostList, to: &ID3D12Resource, from: &ID3D12Resource, through: &Through, scratch: &ID3D12Resource) {
    let part = |texture: &ID3D12Resource, index: usize| D3D12_TEXTURE_COPY_LOCATION {
        // SAFETY: a borrowed pointer the location never releases.
        pResource: unsafe { std::mem::transmute_copy(texture) },
        Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
        Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
            SubresourceIndex: index as u32,
        },
    };
    let rows = |row: &D3D12_PLACED_SUBRESOURCE_FOOTPRINT| D3D12_TEXTURE_COPY_LOCATION {
        // SAFETY: as above.
        pResource: unsafe { std::mem::transmute_copy(scratch) },
        Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
        Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
            PlacedFootprint: *row,
        },
    };
    let (common, read, written) = (
        D3D12_RESOURCE_STATE_COMMON,
        D3D12_RESOURCE_STATE_COPY_SOURCE,
        D3D12_RESOURCE_STATE_COPY_DEST,
    );
    // SAFETY: an open list and live resources; the buffer is as big as
    // the footprints and rests in the common state between copies.
    unsafe {
        list.list
            .ResourceBarrier(&[crate::host::transition(scratch, common, written)]);
        for (index, (of_written, _)) in through.parts.iter().enumerate() {
            list.list
                .CopyTextureRegion(&rows(of_written), 0, 0, 0, &part(from, index), None);
        }
        list.list
            .ResourceBarrier(&[crate::host::transition(scratch, written, read)]);
        for (index, (_, of_read)) in through.parts.iter().enumerate() {
            list.list
                .CopyTextureRegion(&part(to, index), 0, 0, 0, &rows(of_read), None);
        }
        list.list
            .ResourceBarrier(&[crate::host::transition(scratch, read, common)]);
    }
}

/// Whether a texture refresh that finds the runtime remapping title memory
/// goes on without waiting for it (`VICTORY_TEXTURE_NO_WAIT=1`; off by
/// default).
///
/// A texture whose memory is all mapped is read in place, under a lock
/// the runtime takes alone while it changes a mapping
/// (`crate::watch::title_memory_reading`), so that no page goes away under
/// the read. While the world streams in the runtime remaps all the time,
/// and each of the frame's 150-360 refreshes waited for it: runs 99-101
/// have 4, 15 and 16 frame lines with over 300 ms of "textures", up to
/// 3,708 ms, and on every one of them the wait for this lock is the whole
/// of it (1,345 of 1,381 ms; 3,630 of 3,708; the write-watch askings 3-12
/// ms, the texture's own lock 0).
///
/// With the switch the refresh asks for the lock without waiting. If the
/// runtime has it, the texture is read through the kernel instead, which
/// needs no lock: it fails if a page is not there, and then the texture is
/// left as it is and read at its next refresh, a frame later. A read
/// through the kernel costs about 0.6 ms a megabyte against 0.3 in place.
///
/// What changes for the picture: a texture that arrives while the runtime
/// is remapping may show a frame later. A staging buffer that holds nothing
/// yet is filled with what is there all the same ([`fill_unlocked`]): a list
/// has recorded the upload from it by then.
fn no_wait() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_NO_WAIT").is_some_and(|v| v == "1"))
}

/// Whether a refresh that does not wait ([`no_wait`]) and finds a page
/// missing fills a staging buffer that was never filled from the pages that
/// are there (`VICTORY_TEXTURE_FILL=0`: it was left as it was made).
///
/// Left for the next refresh, it was uploaded as it was: the upload is
/// recorded before the refresh, and a texture picked by index has no next
/// refresh (its staging buffer goes with the upload). A texture the title
/// holds only the smaller levels of is never all there, so whenever the
/// runtime was remapping at that moment, its levels became zeros on the
/// card, good ones too: of 16,135 textures a recorded frame's slots show,
/// 2,382 had zeros in the first level shown; 137 of that frame's 787 repeated
/// uploads put zeros over a filled level (run pic1-1; 68,700 refreshes left
/// in the 150 s of world of run play1).
fn fill_unlocked() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_FILL").is_none_or(|v| v != "0"))
}

/// Since the last frame-rate line, with [`no_wait`]: refreshes that read
/// through the kernel because title memory was being remapped, and those
/// left for the next refresh because a page was not there; staging buffers
/// filled from the pages there ([`fill_unlocked`]), and of them those that
/// got less than was mapped (their slots are looked at again).
pub(crate) static UNLOCKED: [std::sync::atomic::AtomicU64; 4] = [const { std::sync::atomic::AtomicU64::new(0) }; 4];

/// Since the last frame-rate line, exact refreshes (for a bake) that found
/// the runtime remapping title memory ([`exact_unlocked`]): read whole
/// through the kernel without waiting, and those that had to wait (a page
/// was not there).
pub(crate) static EXACT_UNLOCKED: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];

/// Whether an exact refresh (the uploads before a bake, `BAKING`) that
/// finds the runtime remapping title memory first reads the texture whole
/// through the kernel, and waits for the remapping to end only if a page of
/// it is not there (`VICTORY_EXACT_NO_WAIT=0`: it always waits, as before).
/// A read through the kernel that succeeds got every byte as title memory
/// holds it at that moment, which is what waiting gave; it fails, rather
/// than reading something else, where a page is away. Waiting made the
/// texture refreshes of a cutscene second 866 ms a frame, 808 of them
/// waiting for title memory to hold still (diag run of 2026-11-26 15:58,
/// with `VICTORY_TEXTURE_NO_WAIT=1`, where only exact refreshes wait).
fn exact_unlocked() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_EXACT_NO_WAIT").is_none_or(|v| v != "0"))
}

/// Since the last frame-rate line, of texture refreshes on every thread, in
/// microseconds: waiting for the texture's own lock (another thread is
/// refreshing the same texture), asking the write watch and the guards,
/// waiting for title memory to hold still (the lock the runtime takes
/// alone while it remaps, `crate::watch::title_memory_reading`), and the
/// refreshes in all.
///
/// While the world streams in, the frame line's "textures" is seconds a
/// frame in some runs and tenths in others for the same megabytes (2,566
/// ms for 110 MB in run 93, 314 ms for 132 MB in run 91; before these
/// counters, runs 81, 83, 85 and 94 each had lines of 1.5-2.9 s), and the
/// submitting thread is not running while it lasts (run 93: 240-310 ms of
/// its own time a frame beside 1,100-1,800 ms of "textures"): it waits.
/// These say for what.
pub(crate) static REFRESH_WAITS: [std::sync::atomic::AtomicU64; 4] = [const { std::sync::atomic::AtomicU64::new(0) }; 4];

/// `f`'s result, its time added to [`REFRESH_WAITS`]' place `slot`.
fn waited<T>(slot: usize, f: impl FnOnce() -> T) -> T {
    let started = std::time::Instant::now();
    let out = f();
    REFRESH_WAITS[slot].fetch_add(started.elapsed().as_micros() as u64, std::sync::atomic::Ordering::Relaxed);
    out
}

const READ_CACHE_BYTES: usize = 64 << 20;
const READ_CACHE_BUFFERS: usize = 16;

struct ReadCache {
    idle: Vec<(u64, Vec<u8>)>,
    bytes: usize,
}

static READ_CACHE: Mutex<ReadCache> = Mutex::new(ReadCache { idle: Vec::new(), bytes: 0 });
static ACTIVE_READ_BYTES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

pub(crate) fn benchmark_memory() -> [u64; 6] {
    use std::sync::atomic::Ordering::Relaxed;
    let idle = READ_CACHE.lock().unwrap_or_else(|e| e.into_inner()).bytes as u64;
    let (source_retained, source_reserved) = converted::benchmark_memory();
    [idle, ACTIVE_READ_BYTES.load(Relaxed), source_retained, source_reserved,
        DETILE_PLAN_MEMORY[0].load(Relaxed), STREAM_PREPARED.load(Relaxed)]
}

struct ActiveRead(u64);

impl ActiveRead {
    fn track(bytes: usize) -> Self {
        let bytes = bytes as u64;
        ACTIVE_READ_BYTES.fetch_add(bytes, std::sync::atomic::Ordering::Relaxed);
        Self(bytes)
    }
}

impl Drop for ActiveRead {
    fn drop(&mut self) {
        ACTIVE_READ_BYTES.fetch_sub(self.0, std::sync::atomic::Ordering::Relaxed);
    }
}

/// Borrows scratch shared by submit and streaming workers. Contents are
/// unspecified until the caller fills them. An active read owns its buffer
/// throughout, and cache contention never delays the read.
pub(crate) fn with_read<R>(size: usize, f: impl FnOnce(&mut [u8]) -> R) -> R {
    let mut read = Vec::new();
    // Keep full texture snapshots available for other large reads. A small
    // DDS row read should not force the next snapshot to allocate a second one.
    let reuse_limit = size.saturating_mul(4).max(256 << 10);
    if size != 0 && size <= READ_CACHE_BYTES
        && let Ok(mut cache) = READ_CACHE.try_lock()
        && let Some((index, _)) = cache.idle.iter().enumerate()
            .filter(|(_, (_, bytes))| (size..=reuse_limit).contains(&bytes.capacity()))
            .min_by_key(|(_, (_, bytes))| bytes.capacity())
    {
        read = cache.idle.swap_remove(index).1;
        cache.bytes -= read.capacity();
    }
    if read.len() < size {
        read.reserve_exact(size - read.len());
        read.resize(size, 0);
    }
    let bytes = read.capacity();
    let active = (bytes != 0 && crate::stall::enabled()).then(|| ActiveRead::track(bytes));
    let result = f(&mut read[..size]);
    drop(active);
    if bytes != 0 && bytes <= READ_CACHE_BYTES
        && let Ok(mut cache) = READ_CACHE.try_lock()
        && cache.idle.len() < READ_CACHE_BUFFERS
        && bytes <= READ_CACHE_BYTES - cache.bytes
    {
        cache.idle.push((crate::host::moment(), read));
        cache.bytes += bytes;
    }
    result
}

pub(crate) fn trim_read_cache(pressured: bool) {
    let mut retired = Vec::new();
    let retained = {
        let Ok(mut cache) = READ_CACHE.try_lock() else { return };
        let mut index = 0;
        while index < cache.idle.len() {
            if pressured || crate::host::long_ago(cache.idle[index].0, 5000, 0) {
                let (_, buffer) = cache.idle.swap_remove(index);
                cache.bytes -= buffer.capacity();
                retired.push(buffer);
            } else {
                index += 1;
            }
        }
        cache.bytes
    };
    if !retired.is_empty() {
        let released = retired.iter().map(Vec::capacity).sum::<usize>();
        drop(retired);
        tracing::debug!(released, retained, "texture read scratch cache trimmed");
    }
}

/// Whether a texture all of whose memory is mapped is read through the
/// kernel's copy instead of in place (`VICTORY_TEXTURE_COPY=1`; off by
/// default). Round 3 of the memory work read every such texture that way
/// to be safe from pages taken away under the read; it cost 0.6 ms per MB
/// against 0.3 in place (90-105 ms a frame while the world streams in, runs
/// 72 and 73, against 20-40), and both runs with it lost the graphics
/// device, for a reason not found. The read in place is safe now for
/// another reason (`crate::watch::title_memory_reading`); this switch is
/// left to tell whether the copy was what lost the device.
fn through_copy() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_COPY").is_some_and(|v| v == "1"))
}

fn direct_uploads() -> bool {
    #[cfg(feature = "diagnostics")]
    {
        if crate::copystat::mode() != 0 {
            return false;
        }
        if let Some(on) = crate::ab::pick("VICTORY_DIRECT_TEXTURE_UPLOADS") {
            return on;
        }
    }
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_DIRECT_TEXTURE_UPLOADS"))
}

static DIRECT_UPLOADS: [std::sync::atomic::AtomicU64; 6] = [const { std::sync::atomic::AtomicU64::new(0) }; 6];

pub(crate) fn direct_upload_line(frames: f64) {
    use std::sync::atomic::Ordering::Relaxed;
    let [linear, mapped, bytes, attempts, borrowed, scattered] = DIRECT_UPLOADS.each_ref().map(|n| n.swap(0, Relaxed));
    if attempts > 0 || borrowed > 0 {
        tracing::info!("direct texture uploads per frame: {:.1} linear copies, {:.1} mapped reads, {:.1} borrowed views, {:.2} MiB of intermediate copying avoided, {:.1} watched attempts, {:.1} scattered reads",
            linear as f64 / frames, mapped as f64 / frames, borrowed as f64 / frames, bytes as f64 / (1048576.0 * frames), attempts as f64 / frames, scattered as f64 / frames);
    }
}

fn fragmented_texture_reads() -> bool {
    #[cfg(feature = "diagnostics")]
    if let Some(on) = crate::ab::pick("VICTORY_FRAGMENTED_TEXTURE_READS") {
        return on;
    }
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_FRAGMENTED_TEXTURE_READS"))
}

static FRAGMENTED_UPLOADS: [std::sync::atomic::AtomicU64; 4] = [const { std::sync::atomic::AtomicU64::new(0) }; 4];

pub(crate) fn fragmented_upload_line(frames: f64) {
    use std::sync::atomic::Ordering::Relaxed;
    let [checked, unchanged, bytes, avoided] = FRAGMENTED_UPLOADS.each_ref().map(|n| n.swap(0, Relaxed));
    if checked > 0 {
        tracing::info!(
            "fragmented texture views per frame: {:.1} checked, {:.1} unchanged, {:.2} MiB snapshotted, {:.2} MiB of snapshots avoided",
            checked as f64 / frames, unchanged as f64 / frames, bytes as f64 / (1048576.0 * frames),
            avoided as f64 / (1048576.0 * frames)
        );
    }
}

/// Calls `f` with the `size` bytes of title memory at `memory`, read
/// through the kernel into a borrowed read buffer; pages that are not
/// there read as zeros. The bytes are those a read in place would see.
fn with_title<R>(memory: *const u8, size: usize, f: impl FnOnce(&[u8]) -> R) -> R {
    with_read(size, |read| {
        crate::host::copy_mapped(read.as_mut_ptr(), memory, size, false);
        f(read)
    })
}

/// Staging buffers alive (also those only a list still holds) and their
/// bytes.
static STAGED: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];

pub(crate) fn live_staging_bytes() -> u64 {
    STAGED[1].load(std::sync::atomic::Ordering::Relaxed)
}

impl Drop for Staging {
    fn drop(&mut self) {
        use std::sync::atomic::Ordering::Relaxed;
        STAGED[0].fetch_sub(1, Relaxed);
        STAGED[1].fetch_sub(self.bytes, Relaxed);
        if let Some(Fingerprint::Uploading(upload)) = &self.upload_evidence {
            upload.abandon();
        }
    }
}

enum StagingLayout {
    Original(victory_formats::texture::Layout),
    Prepared(Arc<PreparedLayout>),
}

/// One immutable source layout owned by a PC texture and its staging generations.
/// Compile address runs only when an actual detile needs them; native DDS copies
/// never build an unused plan. A denied admission keeps the ordinary detiler.
pub(crate) struct PreparedLayout {
    layout: Arc<victory_formats::texture::Layout>,
    compiled: std::sync::OnceLock<Option<BudgetedDetilePlan>>,
}

struct BudgetedDetilePlan {
    plan: victory_formats::texture::DetilePlan,
    _reservation: DetileReservation,
}

const DETILE_PLAN_LIMIT: u64 = 32 << 20;
static DETILE_PLAN_MEMORY: [std::sync::atomic::AtomicU64; 3] = [const { std::sync::atomic::AtomicU64::new(0) }; 3];
static SHARED_DETILE_LAYOUTS: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];

struct DetileReservation(u64);

impl Drop for DetileReservation {
    fn drop(&mut self) { DETILE_PLAN_MEMORY[0].fetch_sub(self.0, std::sync::atomic::Ordering::Relaxed); }
}

impl PreparedLayout {
    pub(crate) fn new(layout: victory_formats::texture::Layout) -> Self {
        Self { layout: Arc::new(layout), compiled: Default::default() }
    }

    pub(crate) fn layout(&self) -> &victory_formats::texture::Layout { &self.layout }

    pub(crate) fn shared(layout: &victory_formats::texture::Layout) -> Arc<Self> {
        use std::sync::atomic::Ordering::Relaxed;
        type LayoutKey = [u32; 9];
        #[derive(Default)]
        struct Layouts {
            entries: HashMap<LayoutKey, std::sync::Weak<PreparedLayout>>,
            misses: usize,
        }
        static LAYOUTS: std::sync::LazyLock<Mutex<Layouts>> = std::sync::LazyLock::new(Mutex::default);
        const LIMIT: usize = 4_096;
        let desc = &layout.desc;
        let key = [desc.dimension as u32, desc.width, desc.height, desc.depth, desc.mips,
            desc.element_bytes, desc.block, desc.samples, desc.swizzle.0];
        SHARED_DETILE_LAYOUTS[0].fetch_add(1, Relaxed);
        let mut layouts = LAYOUTS.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = layouts.entries.get(&key).and_then(std::sync::Weak::upgrade)
            && existing.layout() == layout
            && existing.compiled.get().is_none_or(Option::is_some)
        {
            SHARED_DETILE_LAYOUTS[1].fetch_add(1, Relaxed);
            return existing;
        }
        let prepared = Arc::new(Self::new(layout.clone()));
        layouts.misses = layouts.misses.wrapping_add(1);
        if layouts.entries.len() >= LIMIT && layouts.misses.is_multiple_of(256) {
            layouts.entries.retain(|_, layout| layout.strong_count() != 0);
        }
        if layouts.entries.len() < LIMIT || layouts.entries.contains_key(&key) {
            layouts.entries.insert(key, Arc::downgrade(&prepared));
        }
        prepared
    }

    fn plan(&self) -> Option<&victory_formats::texture::DetilePlan> {
        self.compiled.get_or_init(|| {
            use std::sync::atomic::Ordering::Relaxed;
            let bound = victory_formats::texture::DetilePlan::metadata_bound(&self.layout) as u64
                + std::mem::size_of::<DetileReservation>() as u64;
            let before = match DETILE_PLAN_MEMORY[0].fetch_update(Relaxed, Relaxed,
                |used| used.checked_add(bound).filter(|&next| next <= DETILE_PLAN_LIMIT)) {
                Ok(before) => before,
                Err(_) => { DETILE_PLAN_MEMORY[2].fetch_add(1, Relaxed); return None; }
            };
            DETILE_PLAN_MEMORY[1].fetch_max(before + bound, Relaxed);
            let mut reservation = DetileReservation(bound);
            let started = std::time::Instant::now();
            let plan = victory_formats::texture::DetilePlan::new_shared(self.layout.clone());
            COMPILED_DETILE[2].fetch_add(started.elapsed().as_nanos() as u64, Relaxed);
            let retained = plan.metadata_bytes() as u64 + std::mem::size_of::<DetileReservation>() as u64;
            DETILE_PLAN_MEMORY[0].fetch_sub(reservation.0 - retained, Relaxed);
            reservation.0 = retained;
            Some(BudgetedDetilePlan { plan, _reservation: reservation })
        }).as_ref().map(|compiled| &compiled.plan)
    }
}

impl std::ops::Deref for StagingLayout {
    type Target = victory_formats::texture::Layout;
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Original(layout) => layout,
            Self::Prepared(plan) => plan.layout(),
        }
    }
}

fn compiled_detile() -> bool {
    #[cfg(feature = "diagnostics")]
    if let Some(on) = crate::ab::pick("VICTORY_COMPILED_DETILE") {
        return on;
    }
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_COMPILED_DETILE"))
}

static COMPILED_DETILE: [std::sync::atomic::AtomicU64; 3] = [const { std::sync::atomic::AtomicU64::new(0) }; 3];
static PARTIAL_DETILE: [std::sync::atomic::AtomicU64; 4] = [const { std::sync::atomic::AtomicU64::new(0) }; 4];

pub(crate) fn compiled_detile_line(frames: f64) {
    converted::line(frames);
    use std::sync::atomic::Ordering::Relaxed;
    let [mips, time, compile] = COMPILED_DETILE.each_ref().map(|n| n.swap(0, Relaxed));
    let [requests, shared] = SHARED_DETILE_LAYOUTS.each_ref().map(|n| n.swap(0, Relaxed));
    if requests != 0 {
        tracing::info!(requests, shared, "immutable detile layout reuse across textures");
    }
    let [partial, saved, borrowed, native] = PARTIAL_DETILE.each_ref().map(|n| n.swap(0, Relaxed));
    if partial != 0 {
        tracing::info!(partial, scratch_bytes_avoided = saved, borrowed_source_bytes = borrowed, native_source_bytes = native,
            "dirty texture refreshes using subresource windows");
    }
    let denied = DETILE_PLAN_MEMORY[2].swap(0, Relaxed);
    if mips > 0 || compile > 0 || denied > 0 {
        tracing::info!("compiled detiles per frame: {:.0} subresources, {:.2} ms copying, {:.2} ms building address plans",
            mips as f64 / frames, time as f64 / (1e6 * frames), compile as f64 / (1e6 * frames));
        tracing::info!("compiled detile metadata: {:.2} MiB reserved, {:.2} MiB lifetime peak, {} MiB limit, {denied} admissions denied",
            DETILE_PLAN_MEMORY[0].load(Relaxed) as f64 / (1 << 20) as f64,
            DETILE_PLAN_MEMORY[1].load(Relaxed) as f64 / (1 << 20) as f64,
            DETILE_PLAN_LIMIT >> 20);
    }
}

/// For the memory line: staging buffers alive, their bytes, and how many
/// of them their texture still has (the others wait for a list's reset).
#[cfg(feature = "diagnostics")]
pub(crate) fn memory() -> [u64; 3] {
    use std::sync::atomic::Ordering::Relaxed;
    let kept = STAGING
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .map_or(0, |map| map.entries.len() as u64);
    [STAGED[0].load(Relaxed), STAGED[1].load(Relaxed), kept]
}

/// Staging buffers let go as idle since the start, and their bytes.
static LET_GO: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];
static NATIVE_CACHE_RETIRED: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];
static NATIVE_DEFERRED: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];
static NATIVE_ARRAY_PARTS: [std::sync::atomic::AtomicU64; 2] = [const { std::sync::atomic::AtomicU64::new(0) }; 2];

pub(super) fn native_cache_line() {
    crate::host::alias_scratch_line();
    let direct_copies = ALIAS_DIRECT_COPIES.swap(0, std::sync::atomic::Ordering::Relaxed);
    if direct_copies != 0 {
        tracing::info!(direct_copies, "texture alias copies without scratch");
    }
    use std::sync::atomic::Ordering::Relaxed;
    let clear_avoided = crate::pool::staging_clear_avoided();
    if clear_avoided != 0 {
        tracing::info!(clear_avoided, "bytes of pooled staging initialization avoided before complete DDS writes");
    }
    let [count, bytes] = NATIVE_CACHE_RETIRED.each_ref().map(|n| n.swap(0, Relaxed));
    if count != 0 {
        tracing::info!("guarded staging cache ownership retired: {count} entries, {:.2} MiB; in-flight references and pool capacity remain separately owned",
            bytes as f64 / (1 << 20) as f64);
    }
    let [reused, refreshed] = NATIVE_DEFERRED.each_ref().map(|n| n.swap(0, Relaxed));
    if reused + refreshed != 0 {
        tracing::info!(reused, refreshed, "guarded texture dependencies that reused the PC texture or acquired staging");
    }
    let [copied, reused] = NATIVE_ARRAY_PARTS.each_ref().map(|n| n.swap(0, Relaxed));
    if copied + reused != 0 {
        tracing::info!(copied, reused, "native array subresources copied or reused during replacement");
    }
}

/// For the memory line: staging buffers let go as idle, and their bytes.
#[cfg(feature = "diagnostics")]
pub(crate) fn let_go() -> [u64; 2] {
    use std::sync::atomic::Ordering::Relaxed;
    [LET_GO[0].load(Relaxed), LET_GO[1].load(Relaxed)]
}

/// Lets go of the staging buffers no list recorded a use of for `IDLE_MS`
/// and `IDLE_FRAMES` frames and no list holds: a staging buffer is system memory the size of its
/// texture, kept so that an unchanged texture is not uploaded again, and
/// those of textures no longer sampled were kept for the run (2,246 of
/// them, 2.1 GB, at the end of run 24). The next list that samples such a
/// texture makes a staging buffer anew, detiles and uploads once more.
/// Called before a submission starts, by the thread that submits.
pub(crate) fn let_go_idle() {
    use std::sync::atomic::Ordering::Relaxed;
    const IDLE_FRAMES: u64 = 4;
    let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
    let Some(map) = cache.as_mut().map(|cache| &mut cache.entries) else {
        return;
    };
    if map.is_empty() {
        return;
    }
    let idle_ms = crate::host::ram_idle_ms(crate::residency::headroom());
    // A list that recorded an upload or a check holds the staging until it
    // is reset: one only the table holds is named by no list, recorded or
    // running.
    let (mut went, mut bytes) = (0u64, 0u64);
    let mut retired = Vec::new();
    map.retain(|_, s| {
        let idle_ms = if s.stream_prepared.as_ref().is_some_and(StreamPrepared::pending) {
            idle_ms.min(3_000)
        } else { idle_ms };
        let keep = Arc::strong_count(s) > 1
            || !crate::host::long_ago(s.used.load(Relaxed), idle_ms, IDLE_FRAMES);
        if !keep {
            LET_GO[0].fetch_add(1, Relaxed);
            LET_GO[1].fetch_add(s.bytes, Relaxed);
            went += 1;
            bytes += s.bytes;
            retired.push(s.clone());
        }
        keep
    });
    drop(cache);
    drop(retired);
    if went > 0 {
        crate::host::trail(|| format!("sweep: {went} staging buffers of textures let go ({} KiB), held by no list", bytes >> 10));
    }
}

/// Textures the host GPU wrote by a copy or resolve: their contents are on
/// the host, not in title memory, which stays as it was.
static HOST_WRITTEN: Mutex<Option<std::collections::HashSet<usize>>> = Mutex::new(None);

/// A host copy or resolve writes `resource`.
pub(crate) fn host_written(resource: This) {
    let new = {
        let mut set = HOST_WRITTEN.lock().unwrap_or_else(|e| e.into_inner());
        set.get_or_insert_with(Default::default).insert(resource as usize)
    };
    // Diagnostics (run 177): where its title memory is, for placed views
    // the title reads that memory through ([`placed_in_host_written`]).
    if new && let Some((at, desc)) = crate::resource::texture_memory(resource) {
        // SAFETY: 56 bytes in the description's layout.
        let words = unsafe { std::ptr::from_ref(&desc).cast::<[u32; 14]>().read_unaligned() };
        let bytes = crate::resource::placed_bytes(&words).unwrap_or(0);
        if !at.is_null() && bytes > 0 {
            HOST_WRITTEN_AT
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(at as u64, (bytes, words[4], words[6], words[7], words[8], resource as usize));
        }
    }
}

/// The title memory of textures the host copied into, by address: bytes
/// and description words 4, 6, 7 and 8 (width, height, layers and levels,
/// format).
static HOST_WRITTEN_AT: Mutex<std::collections::BTreeMap<u64, (u64, u32, u32, u32, u32, usize)>> =
    Mutex::new(std::collections::BTreeMap::new());

/// A texture the title placed at `address` (description words `desc`) was
/// made: says so once if it lies in the memory of a texture the host
/// copied into ([`host_written`]). Its own host copy is filled from title
/// memory, which the copy never reached: the copied texels are on the
/// card in the other texture, where no shader that reads this view finds
/// them.
pub(crate) fn placed_in_host_written(address: u64, desc: &[u32; 14]) {
    let hit = {
        let map = HOST_WRITTEN_AT.lock().unwrap_or_else(|e| e.into_inner());
        map.range(..=address)
            .next_back()
            .filter(|(at, d)| address < **at + d.0)
            .map(|(at, d)| (*at, *d))
    };
    if let Some((at, (bytes, width, height, layers_levels, format, _))) = hit {
        static SAID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        if SAID.fetch_add(1, std::sync::atomic::Ordering::Relaxed) < 200 {
            tracing::warn!(
                view_address = format_args!("{address:#x}"),
                view_offset = address - at,
                view_width = desc[4],
                view_height = desc[6],
                view_layers_levels = format_args!("{:#x}", desc[7]),
                view_format = desc[8],
                copied_address = format_args!("{at:#x}"),
                copied_bytes = bytes,
                copied_width = width,
                copied_height = height,
                copied_layers_levels = format_args!("{layers_levels:#x}"),
                copied_format = format,
                "HERO LEAD: a placed texture view lies in the memory of a texture the host copied into: it is filled from title memory, which the copy never reached"
            );
        }
    }
}

/// Whether the host GPU wrote `resource` by a copy or resolve
/// ([`host_written`]): its host copy cannot be made again from title
/// memory.
pub(crate) fn host_wrote(resource: usize) -> bool {
    HOST_WRITTEN
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .is_some_and(|set| set.contains(&resource))
}

/// The title released a resource.
pub(crate) fn forget(resource: usize) {
    unstage(resource as This);
    let mut set = HOST_WRITTEN.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(set) = set.as_mut() {
        set.remove(&resource);
    }
    // Its memory may be given to other textures now (run 177: most of the
    // "HERO LEAD" lines were views in memory a released texture had held).
    HOST_WRITTEN_AT.lock().unwrap_or_else(|e| e.into_inner()).retain(|_, d| d.5 != resource);
    let mut through = THROUGH.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(through) = through.as_mut() {
        through.remove(&resource);
    }
}

/// Whether `resource`'s host copy takes its contents from title memory:
/// a texture the host GPU does not render to or write.
pub(crate) fn title_written(texture: &ID3D12Resource) -> bool {
    // SAFETY: a live resource.
    title_written_flags(unsafe { texture.GetDesc() }.Flags.0 as u32)
}

pub(crate) fn title_written_flags(flags: u32) -> bool {
    const TARGET_DEPTH_UNORDERED: u32 = 0x7;
    flags & TARGET_DEPTH_UNORDERED == 0
}

/// Records, once per list, the copy of `resource`'s staging buffer into
/// its host copy, and the detiling that refreshes the staging buffer at
/// submission if the memory changed. Leaves the texture in the copy
/// destination state.
pub(crate) fn upload(list: &HostList, resource: This, _texture: &ID3D12Resource) {
    upload_from(list, resource, 0);
}

thread_local! {
    /// The thread records uploads for a draw that bakes from them.
    pub(crate) static BAKING: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// The thread records the upload of a texture picked by index, of which
    /// that many bytes were found mapped just now (`u64::MAX`: not asked).
    pub(crate) static PICKING: std::cell::Cell<Option<u64>> = const { std::cell::Cell::new(None) };
    pub(crate) static TRACK_PICKED_UPLOAD: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Whether a staging buffer made for one upload of a texture picked by index
/// is filled without asking the write watch and the guards
/// (`VICTORY_TEXTURE_ONCE=0`: with, as before). What they say is for the next
/// refresh, and there is none: the buffer goes with the upload. Asking guards
/// the texture's blocks (a change of protection, under the lock every other
/// refresh wants), and the title's next write there faults to open them.
fn once() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_ONCE").is_none_or(|v| v != "0"))
}

/// A 128-bit digest of `bytes`, to tell a texture's memory changed: four
/// lanes of folded multiplications over 64 bytes at a time. (Not a
/// cryptographic one, which took 0.27 ms a megabyte, four times the detiling
/// it was to spare; nobody makes up textures to collide.)
pub(crate) fn digest(bytes: &[u8]) -> Digest {
    let (blocks, rest) = bytes.as_chunks::<64>();
    let mut state = DigestState::new();
    state.blocks(blocks);
    state.finish(rest, bytes.len())
}

fn digest_segments(segments: &[&[u8]]) -> Digest {
    let mut state = DigestState::new();
    let mut tail = [0; 64];
    let (mut used, mut len) = (0, 0);
    for mut bytes in segments.iter().copied() {
        len += bytes.len();
        if used != 0 {
            let consumed = bytes.len().min(tail.len() - used);
            tail[used..used + consumed].copy_from_slice(&bytes[..consumed]);
            used += consumed;
            if used != tail.len() { continue; }
            state.blocks(std::slice::from_ref(&tail));
            bytes = &bytes[consumed..];
        }
        let (blocks, rest) = bytes.as_chunks::<64>();
        state.blocks(blocks);
        tail[..rest.len()].copy_from_slice(rest);
        used = rest.len();
    }
    state.finish(&tail[..used], len)
}

/// Hash the same sparse source a refresh would read, with a bounded
/// scratch buffer. Resolve the title's shown runs once for the full range.
fn digest_there(memory: *const u8, len: usize) -> Option<Digest> {
    const CHUNK: usize = 1 << 20;
    let start = memory as usize;
    let mut runs = crate::inplace::shown_runs(start, len);
    if runs.is_empty() { runs.push((start, len)); }
    let mut runs = runs.into_iter().peekable();
    with_read(len.min(CHUNK), |scratch| {
        let mut state = DigestState::new();
        let mut got = 0;
        for from in (0..len).step_by(CHUNK) {
            let n = (len - from).min(CHUNK);
            let (at, end) = (start + from, start + from + n);
            let mut filled = 0;
            while let Some(&(run, bytes)) = runs.peek().filter(|&&(run, _)| run < end) {
                let left = at.max(run);
                let right = end.min(run + bytes);
                if left < right {
                    if filled < left - at { scratch[filled..left - at].fill(0); }
                    got += crate::host::read_there_run(left, &mut scratch[left - at..right - at]);
                    filled = filled.max(right - at);
                }
                if run + bytes > end { break; }
                runs.next();
            }
            scratch[filled..n].fill(0);
            let (blocks, rest) = scratch[..n].as_chunks::<64>();
            state.blocks(blocks);
            if from + n == len {
                return (got != 0).then(|| state.finish(rest, len));
            }
        }
        None
    })
}

/// The same digest over bounded reads, without joining them in a buffer.
struct DigestState([u64; 4]);

impl DigestState {
    const K: [u64; 8] = [
        0xa076_1d64_78bd_642f,
        0xe703_7ed1_a0b4_28db,
        0x8ebc_6af0_9c88_c6e3,
        0x5899_65cc_7537_4cc3,
        0x1d8e_4e27_c47d_124f,
        0xeb44_acca_b455_d165,
        0x9e37_79b9_7f4a_7c15,
        0xc2b2_ae3d_27d4_eb4f,
    ];

    fn new() -> Self {
        Self([Self::K[0], Self::K[1], Self::K[2], Self::K[3]])
    }

    fn fold(a: u64, b: u64) -> u64 {
        let p = u128::from(a) * u128::from(b);
        p as u64 ^ (p >> 64) as u64
    }

    fn blocks(&mut self, blocks: &[[u8; 64]]) {
        for block in blocks {
            for (i, lane) in self.0.iter_mut().enumerate() {
                let a = u64::from_le_bytes(block[16 * i..16 * i + 8].try_into().unwrap());
                let b = u64::from_le_bytes(block[16 * i + 8..16 * i + 16].try_into().unwrap());
                // Keep both inputs even when one product factor is zero.
                *lane = Self::fold(a ^ Self::K[4 + i], b ^ *lane)
                    .wrapping_add(a.rotate_left(23) ^ lane.rotate_left(41)) ^ b;
            }
        }
    }

    /// `rest` is the final partial block, including an empty one when the
    /// input ends on a block boundary. `len` counts all blocks and rest.
    fn finish(mut self, rest: &[u8], len: usize) -> Digest {
        let mut last = [0u8; 64];
        last[..rest.len()].copy_from_slice(rest);
        self.blocks(std::slice::from_ref(&last));
        let lanes = self.0;
        let k = Self::K;
        let len = len as u64;
        let low = Self::fold(lanes[0] ^ k[1], lanes[1] ^ len) ^ Self::fold(lanes[2] ^ k[3], lanes[3] ^ k[5]);
        let high = Self::fold(lanes[0].rotate_left(32) ^ k[6], lanes[2] ^ len) ^ Self::fold(lanes[1].rotate_left(32) ^ k[7], lanes[3] ^ k[2]);
        Digest(u128::from(low) << 64 | u128::from(high))
    }
}

/// See [`digest`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Digest(u128);

impl Digest {
    fn fingerprint(self) -> u64 {
        (self.0 as u64 ^ (self.0 >> 64) as u64) | 1
    }
}

/// [`upload`] of the levels from `first` on, the ones a view shows: of a
/// texture the title placed there may be no memory of the larger ones, and
/// what lies there is another texture's. (After victory-amd 4436f8f1.)
/// Whether `list` has recorded [`upload_from`]'s upload of `resource`
/// from level `first` (or been asked to: see [`UPLOAD_STAGED`]).
pub(crate) fn upload_listed_copy(list: &HostList, copy: &crate::resource::HostTexture, first: u32) -> bool {
    let first = if crate::resource::held_only() { first } else { 0 };
    list.texture_upload_listed(copy.serial, first)
}

thread_local! {
    /// Set by [`upload_from`] when it found or made the texture's staging
    /// buffer (its upload is recorded or checked at submission): for a
    /// caller that must know the upload happened.
    pub(crate) static UPLOAD_STAGED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

pub(crate) fn upload_from(list: &HostList, resource: This, first: u32) {
    if let Some(copy) = crate::resource::host_copy(resource) {
        upload_from_copy(list, resource, first, &copy);
    }
}

/// Records the upload into the same retained copy the caller will sample.
pub(crate) fn upload_from_copy(list: &HostList, resource: This, first: u32, copy: &Arc<crate::resource::HostTexture>) {
    let first = if crate::resource::held_only() { first } else { 0 };
    let host_written = HOST_WRITTEN
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .is_some_and(|set| set.contains(&(resource as usize)));
    // shortcut: a texture the host copied into keeps the host's contents
    // even if the title later writes its memory too.
    if host_written {
        return;
    }
    // Mip growth may replace a title resource's host copy while this list
    // still retains the old one. Deduplicate only within one copy.
    if !list.first_texture_upload(copy.serial, first) {
        return;
    }
    // Copy-over-title commands also use the resource marker to know that
    // this recording has established the title's contents.
    let _ = list.first_use(resource as usize);
    let texture = &copy.texture;
    ahead::listed(copy);
    if (lazy_native_staging() || lazy_guarded_staging()) && PICKING.get().is_none() && !BAKING.get()
        && let Some(refresh) = NativeTextureRefresh::new(resource, copy, first)
    {
        UPLOAD_STAGED.set(true);
        list.defer_native_texture(refresh);
        return;
    }
    let Some(staging) = staging(resource, copy, first) else {
        return;
    };
    UPLOAD_STAGED.set(true);
    use std::sync::atomic::Ordering::Relaxed;
    let baking = BAKING.get();
    if baking {
        staging.exact.store(true, Relaxed);
    }
    let picking = PICKING.get();
    if picking.is_none() {
        // A draw samples it through a table: kept and checked from here on.
        staging.once.store(false, Relaxed);
    }
    staging.used.store(crate::host::moment(), Relaxed);
    // Levels on demand: a view of the texture now starts at another
    // level, or another texture now starts inside its span, with no byte
    // of its memory changed. The levels are judged anew: detiled again at
    // this list's submission, and uploaded by this list.
    if staging.on_demand && staging.judgement() != staging.judged() {
        staging.forget();
        staging.mark_all_dirty();
    }
    // Levels on demand: the last upload left a held level without tiles
    // (the card had no room, or no heap could be had), and nothing else
    // would record an upload again until the title writes the texture: the
    // level stayed empty, the texture blurred or black. Asked again about
    // once a second, and only when the card has room; the staging buffer
    // still holds the level's bytes.
    if staging.on_demand {
        let since = staging.waiting.load(Relaxed);
        if since != 0 && crate::host::long_ago(since, 1000, 2) {
            if crate::resource::room_lately() {
                staging.waiting.store(0, Relaxed);
                staging.mark_all_dirty();
                crate::tiles::STATS[10].fetch_add(1, Relaxed);
            } else {
                staging.waiting.store(crate::host::moment().max(1), Relaxed);
            }
        }
    }
    // The video decoder cycles CPU-written linear plane buffers. Keep a
    // dedicated per-list upload buffer through the list's GPU fence so
    // concurrent frames never overwrite each other or stall on staging hashes.
    if staging.movie_plane() {
        let (at, len) = staging.memory();
        let footprint = staging.geometry.footprints[0].Footprint;
        let pitch = footprint.RowPitch as usize;
        let bytes = pitch * staging.geometry.rows[0] as usize;
        // Its memory is what it was when a list last recorded its upload:
        // the host copy holds these bytes.
        if plane_same() && staging.uploaded.load(Relaxed) && staging.plane_unchanged() {
            let n = PLANES[1].fetch_add(1, Relaxed) + 1;
            PLANES[2].fetch_add(bytes as u64, Relaxed);
            if n == 1 || n.is_multiple_of(20_000) {
                tracing::info!(
                    left_out = n,
                    mb = PLANES[2].load(Relaxed) >> 20,
                    uploaded = PLANES[0].load(Relaxed),
                    "linear planes the CPU writes: uploads left out as their memory had not changed (VICTORY_PLANE_SAME=0: all made)"
                );
            }
            return;
        }
        PLANES[0].fetch_add(1, Relaxed);
        let plane = staging.clone();
        let Some(source) = list.plane_upload(bytes as u64, (at, len), move |dst| {
            fill_plane(&plane.layout, at, len, dst, bytes, pitch);
        }) else {
            once!("no upload buffer for a CPU-written movie plane");
            return;
        };
        record_upload(list, resource, texture, &staging, &source, 0);
        staging.uploaded.store(true, Relaxed);
        return;
    }
    // With `VICTORY_PRELUDE_UPLOADS=1`: whether to upload is decided when
    // the list is submitted, after the check that refreshes the staging
    // buffer, and the copy goes on the list's prelude ([`PreludeUpload`]).
    if prelude_uploads() && !baking {
        if no_wait() && fill_unlocked() {
            let there = match picking {
                Some(there) if there != u64::MAX => there,
                _ => mapped_bytes(staging.memory, staging.read),
            };
            staging.expected.store(there, Relaxed);
        }
        let on_demand = crate::resource::OnDemand::from_copy(copy);
        list.defer_prelude_upload(PreludeUpload {
            staging, copy: copy.clone(), on_demand, submission_owned: false,
        });
        return;
    }
    // The host texture has the staging buffer's contents: only the check
    // at submission is left, and what it finds changed the next list that
    // samples the texture uploads (a frame late where every list of the
    // frame was recorded before that check). During a one-shot bake we
    // always record the copy so any change found at submission lands in
    // VRAM before the bake draw executes.
    if !baking && staging.uploaded.load(Relaxed) && !staging.dirty.load(Relaxed) {
        #[cfg(feature = "diagnostics")]
        crate::copystat::add(crate::copystat::C::TexSkipped, 1);
        list.defer_texture(staging, None);
        return;
    }
    #[cfg(feature = "diagnostics")]
    crate::copystat::add(crate::copystat::C::TexUploads, 1);
    if no_wait() && fill_unlocked() {
        let there = match picking {
            Some(there) if there != u64::MAX => there,
            _ => mapped_bytes(staging.memory, staging.read),
        };
        staging.expected.store(there, Relaxed);
    }
    record_upload(list, resource, texture, &staging, &staging.buffer, staging.base);
    // When the list is submitted, its copy takes what the staging buffer
    // holds by then: noted before the check below, which sets `dirty`
    // again if it detiles (the next list then uploads once more).
    {
        let staging = staging.clone();
        list.defer_host(move || {
            staging.uploaded.store(true, Relaxed);
            staging.dirty.store(false, Relaxed);
        });
    }
    // A host copy that took the place of one with fewer levels: the slots
    // that show that one are made again once this upload has run.
    if staging.first == staging.level0 && copy.grown.swap(false, Relaxed) {
        let start = staging.memory as u64;
        list.defer_host(move || crate::descriptor::host::levels_changed_after(start));
    }
    let on_demand = crate::resource::OnDemand::from_copy(copy);
    let complete = on_demand.map_or(UploadCompletion::Hold, UploadCompletion::OnDemand);
    list.defer_texture(staging, Some(complete));
}

#[derive(Clone)]
pub(crate) enum UploadCompletion {
    Hold,
    OnDemand(crate::resource::OnDemand),
}

impl UploadCompletion {
    pub(crate) fn run(&self, staging: &Staging) {
        use std::sync::atomic::Ordering::Relaxed;
        match self {
            Self::Hold => staging.note_held(),
            Self::OnDemand(on_demand) => {
                let waiting = on_demand.uploaded(staging.detiled.load(Relaxed), staging.memory as u64);
                staging.waiting.store(if waiting { crate::host::moment().max(1) } else { 0 }, Relaxed);
                if waiting {
                    crate::descriptor::host::levels_waiting(staging.memory as u64);
                }
            }
        }
    }
}

/// Whether title textures that lists sample are uploaded on each list's
/// prelude at submission, when the check that refreshes the staging buffer
/// has run, if it changed or was never uploaded (`VICTORY_PRELUDE_UPLOADS=1`;
/// off: the list records the upload when it samples the texture, if the
/// staging buffer was changed then, as before; bakes and movie planes keep
/// that either way).
///
/// Ported from Belobug/VIctory-Belobug-AMD 5d6bd84 ("Upload title textures
/// in submission prelude to fix frame-order & flickering"), where it is the
/// only way. Recorded when the list samples a texture, an upload is left out
/// if the staging buffer held what the host copy holds at that moment; the
/// check at submission may then find the memory changed and detile it, and
/// only the next list that samples the texture uploads that: a frame late
/// when every list of the frame was recorded before the check (a ring of
/// video buffers then shows an old picture, a texture streamed in shows the
/// last one for a frame). Decided at submission, the copy takes what the
/// check found, in the submission that samples it. A candidate of the
/// flicker at scene loads (analysis 6.12).
pub(crate) fn prelude_uploads() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_PRELUDE_UPLOADS").is_some_and(|v| v == "1"))
}

/// Whether the prelude of the list being submitted records the upload into
/// a host texture ([`PreludeUpload::finish_refresh`]): `Some(first upload)`
/// when it was never uploaded or its staging buffer was detiled since the
/// last upload; `None` when the host texture holds what the staging buffer
/// holds. (Ported from Belobug/VIctory-Belobug-AMD 5d6bd84.)
fn claim_upload(uploaded: &std::sync::atomic::AtomicBool, dirty: &std::sync::atomic::AtomicBool) -> Option<bool> {
    use std::sync::atomic::Ordering::AcqRel;
    let was_uploaded = uploaded.swap(true, AcqRel);
    let was_dirty = dirty.swap(false, AcqRel);
    (!was_uploaded || was_dirty).then_some(!was_uploaded)
}

/// A conservative source span for one 2D subresource. Tail mips share a
/// block and therefore share a span; a dirty page refreshes all of them.
fn subresource_span(layout: &victory_formats::texture::Layout, mip: u32, slice: u32) -> Option<(u64, u64)> {
    layout.subresource_span(mip, slice).ok().map(|span| (span.start, span.end))
}

/// A title texture a list samples, its upload decided at the list's
/// submission ([`prelude_uploads`]): its staging buffer, its host copy (both
/// held by the list until it is reset), and its levels on demand. (Ported
/// from Belobug/VIctory-Belobug-AMD 5d6bd84, without its texture store's
/// prefill, which this tree does not have.)
#[derive(Clone)]
pub(crate) struct PreludeUpload {
    staging: Arc<Staging>,
    pub(crate) copy: Arc<crate::resource::HostTexture>,
    /// Created during submission, so the original recording does not own it.
    pub(crate) submission_owned: bool,
    on_demand: Option<crate::resource::OnDemand>,
}

fn lazy_native_staging() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    prelude_uploads() && *ON.get_or_init(|| crate::switch::on("VICTORY_NATIVE_TEXTURE_LAZY_STAGING"))
}

fn lazy_guarded_staging() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    prelude_uploads() && *ON.get_or_init(|| crate::switch::on("VICTORY_GUARDED_TEXTURE_LAZY_STAGING"))
}

fn guarded_staging_layout(copy: &crate::resource::HostTexture, layout: &victory_formats::texture::Texture) -> bool {
    use victory_formats::texture::{Dimension, Swizzle};
    if !lazy_guarded_staging() || copy.flags() & 0x7 != 0 { return false; }
    let [plane] = layout.planes.as_slice() else { return false; };
    let desc = &plane.layout.desc;
    desc.dimension == Dimension::Tex2d && desc.samples == 1
        && desc.swizzle != Swizzle::LINEAR && !desc.swizzle.xor()
}

/// A guarded texture whose recording needs only an ordered source
/// dependency. A package-backed first upload or a changed source acquires
/// staging when submitted.
pub(crate) struct NativeTextureRefresh {
    resource: crate::resource::TextureRef,
    copy: Arc<crate::resource::HostTexture>,
    source: (usize, usize),
    first: u32,
    allow_hashed: bool,
}

impl NativeTextureRefresh {
    fn new(resource: This, copy: &Arc<crate::resource::HostTexture>, first: u32) -> Option<Self> {
        if copy.tiled.is_some() || !crate::resource::at_title_address(resource) {
            return None;
        }
        let held = copy.holds.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let full_texture = first == 0 && copy.base == 0;
        if !full_texture && (!lazy_native_staging() || held.as_ref().is_none_or(|held| held.array.is_none())) {
            return None;
        }
        if held.is_none() && !(lazy_native_staging() && converted::configured()) {
            return None;
        }
        let (memory, desc) = crate::resource::texture_memory(resource)?;
        let layout = crate::resource::texture_layout(&desc)?;
        let allow_hashed = guarded_staging_layout(copy, &layout);
        let plane = &layout.planes.first()?.layout;
        let first = if full_texture {
            0
        } else {
            let mips = copy.base + u32::from(copy.upload_desc().MipLevels);
            staging_first_mip(&layout, copy, first).max(copy.base).min(mips - 1)
        };
        let bytes = plane.bytes_from(first) as usize;
        let held_array = first != 0 && held.as_ref().is_some_and(|held| {
            held.first == first && held.array.as_ref().is_some_and(|array| array.covers(memory as usize, bytes))
        });
        let guarded_contents = full_texture && held.as_ref().is_some_and(|held| {
            held.first == 0 && held.guarded.is_some() && (allow_hashed || held.hash.is_none() && lazy_native_staging())
        });
        if !held_array && !guarded_contents
            && !(full_texture && lazy_native_staging() && copy.flags() & 0x7 == 0 && layout.planes.len() == 1
                && victory_formats::pc_texture::supports_native_layout(&plane.desc) && !plane.desc.swizzle.xor()
                && converted::deferred_first_upload(&plane.desc, desc.format(), memory as usize, bytes))
        {
            return None;
        }
        Some(Self {
            resource: crate::resource::TextureRef::retain(resource),
            copy: copy.clone(),
            source: (memory as usize, bytes),
            first,
            allow_hashed,
        })
    }

    pub(crate) fn memory(&self) -> (usize, usize) {
        self.source
    }

    pub(crate) fn stage(&self) -> Option<PreludeUpload> {
        use std::sync::atomic::Ordering::Relaxed;
        let held = self.copy.holds.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let (at, bytes) = self.source;
        let array = held.as_ref().filter(|held| held.first == self.first)
            .and_then(|held| held.array.as_ref()).filter(|array| array.covers(at, bytes));
        let unchanged = if self.first == 0 {
            held.as_ref().is_some_and(|held| held.first == 0 && (held.hash.is_none() || self.allow_hashed)
                && held.guarded.is_some_and(|revision| crate::watch::published_revision(at, bytes) == Some(revision)))
        } else {
            array.is_some_and(|array| array.current())
        };
        if unchanged {
            NATIVE_DEFERRED[0].fetch_add(1, Relaxed);
            return None;
        }
        let resource = self.resource.get();
        if host_wrote(resource as usize) {
            return None;
        }
        // Take an unused preparation outright. An upload already adopted
        // by another list can still be in flight, so never write into it.
        let staging = if self.first == 0 && let Some(prepared) = take_stream_prepared(resource, &self.copy) {
            prepared.last.lock().unwrap_or_else(|e| e.into_inner()).adopted_prefill = true;
            prepared
        } else {
            let stage = make_staging(resource, &self.copy, self.first, crate::pool::StagingInit::Clear)?;
            stage.dirty.store(false, Relaxed);
            if let Some(array) = array {
                // These revisions describe the existing PC texture. The new
                // staging buffer only needs to contain changed slices.
                stage.last.lock().unwrap_or_else(|e| e.into_inner()).native_array = Some(array.clone());
            }
            stage
        };
        // A newly created copy still needs its first-upload alias barrier.
        // Each stage is private, so inherit initialization from the copy.
        staging.uploaded.store(held.is_some() || self.copy.prelude_initialized.load(Relaxed), Relaxed);
        NATIVE_DEFERRED[1].fetch_add(1, Relaxed);
        staging.once.store(false, Relaxed);
        staging.used.store(crate::host::moment(), Relaxed);
        Some(PreludeUpload { staging, copy: self.copy.clone(), on_demand: None, submission_owned: true })
    }
}

impl PreludeUpload {
    /// The staging buffer, for the submission's check (`Step::Texture`).
    pub(crate) fn staging(&self) -> Arc<Staging> {
        self.staging.clone()
    }

    pub(crate) fn staging_key(&self) -> usize {
        Arc::as_ptr(&self.staging) as usize
    }

    /// On the submitting thread, once the check that refreshes the staging
    /// buffer has run for this submission: `Some(first upload)` if the
    /// list's prelude records the copy into the host texture, with what the
    /// list's own upload noted when it was recorded (a host copy grown, the
    /// levels on demand given memory, what the host copy holds).
    pub(crate) fn finish_refresh(&self) -> Option<bool> {
        use std::sync::atomic::Ordering::Relaxed;
        // A private stage with no readable replacement must leave the
        // texture untouched and let a subsequent submission retry.
        if self.submission_owned && !self.staging.dirty.load(Relaxed) {
            return None;
        }
        let Some(first_upload) = claim_upload(&self.staging.uploaded, &self.staging.dirty) else {
            #[cfg(feature = "diagnostics")]
            crate::copystat::add(crate::copystat::C::TexSkipped, 1);
            return None;
        };
        self.copy.prelude_initialized.store(true, Relaxed);
        #[cfg(feature = "diagnostics")]
        crate::copystat::add(crate::copystat::C::TexUploads, 1);
        // A host copy that took the place of one with fewer levels: the slots
        // that show that one are made again once this upload has run.
        if self.staging.first == self.staging.level0 && self.copy.grown.swap(false, Relaxed) {
            crate::descriptor::host::levels_changed_after(self.staging.memory as u64);
        }
        // Levels on demand (`crate::tiles`): the held levels the staging
        // buffer holds as the title's are given the card's memory before the
        // prelude copies into them; else what the host copy now holds is
        // noted.
        match &self.on_demand {
            Some(on_demand) => {
                let waiting = on_demand.uploaded(self.staging.detiled.load(Relaxed), self.staging.memory as u64);
                self.staging.waiting.store(if waiting { crate::host::moment().max(1) } else { 0 }, Relaxed);
                // A texture picked by index has no staging buffer after this
                // upload: its slots are made due again by the texture pass.
                if waiting {
                    crate::descriptor::host::levels_waiting(self.staging.memory as u64);
                }
            }
            None => self.staging.note_held(),
        }
        Some(first_upload)
    }

    /// Records the copy of the staging buffer into the host texture on
    /// `list` (the prelude), the host texture in the copy destination state.
    pub(crate) fn record(&self, list: &ID3D12GraphicsCommandList) {
        let texture = &self.copy.texture;
        let mut pending = self.staging.pending_parts.lock().unwrap_or_else(|e| e.into_inner());
        // The staging buffer lives as long as `self.staging`, which the
        // list's steps hold until it is reset.
        for (i, footprint) in self.staging.geometry.footprints.iter().enumerate() {
            if !std::mem::take(&mut pending[i]) { continue; }
            let to = D3D12_TEXTURE_COPY_LOCATION {
                // SAFETY: a borrowed pointer the location never releases.
                pResource: unsafe { std::mem::transmute_copy(texture) },
                Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
                Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                    SubresourceIndex: self.staging.host_subresource(i),
                },
            };
            let from = D3D12_TEXTURE_COPY_LOCATION {
                // SAFETY: as above.
                pResource: unsafe { std::mem::transmute_copy(&self.staging.buffer) },
                Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
                Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                    PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT {
                        Offset: self.staging.base + footprint.Offset,
                        ..*footprint
                    },
                },
            };
            // SAFETY: an open list; both locations name live resources.
            unsafe { list.CopyTextureRegion(&to, 0, 0, 0, &from, None) };
        }
    }
}

fn record_upload(
    list: &HostList,
    resource: This,
    texture: &ID3D12Resource,
    staging: &Staging,
    source: &ID3D12Resource,
    base: u64,
) {
    use std::sync::atomic::Ordering::Relaxed;
    const COPY_DEST: u32 = 0x400;
    // A texture cut from a block may lie where another did: what the card
    // holds of that one is done with before the first upload into this one.
    // (Not one in the PC's memory: `crate::host::in_card_heap`.)
    if crate::pool::on() && !staging.uploaded.load(Relaxed) && crate::host::in_card_heap(texture) {
        let aliasing = D3D12_RESOURCE_BARRIER {
            Type: D3D12_RESOURCE_BARRIER_TYPE_ALIASING,
            Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
            Anonymous: D3D12_RESOURCE_BARRIER_0 {
                Aliasing: std::mem::ManuallyDrop::new(D3D12_RESOURCE_ALIASING_BARRIER {
                    pResourceBefore: std::mem::ManuallyDrop::new(None),
                    // SAFETY: a borrowed pointer the barrier never releases.
                    pResourceAfter: unsafe { std::mem::transmute_copy(texture) },
                }),
            },
        };
        // SAFETY: an open list and a live texture.
        unsafe { list.list.ResourceBarrier(&[aliasing]) };
    }
    crate::list::ensure_state(list, resource, COPY_DEST);
    // The staging/plane upload buffer lives until the list is reset.
    for (i, footprint) in staging.geometry.footprints.iter().enumerate() {
        #[cfg(feature = "diagnostics")]
        {
            let f = footprint.Footprint;
            // SAFETY: live resources.
            let (gpu, d) = unsafe { (source.GetGPUVirtualAddress(), texture.GetDesc()) };
            let len = u64::from(f.RowPitch) * u64::from(staging.geometry.rows[i]) * u64::from(f.Depth);
            list.note_read(
                || {
                    format!(
                        "texture upload {resource:?} ({}x{}x{} f{} mips {}) sub {i} of {} from staging {gpu:#x}+{:#x}: offset {:#x} {}x{}x{} pitch {}",
                        d.Width,
                        d.Height,
                        d.DepthOrArraySize,
                        d.Format.0,
                        d.MipLevels,
                        staging.geometry.footprints.len(),
                        staging.size,
                        base + footprint.Offset,
                        f.Width,
                        f.Height,
                        f.Depth,
                        f.RowPitch
                    )
                },
                (gpu + base + footprint.Offset, len),
            );
        }
        let to = D3D12_TEXTURE_COPY_LOCATION {
            // SAFETY: a borrowed pointer the location never releases.
            pResource: unsafe { std::mem::transmute_copy(texture) },
            Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                SubresourceIndex: staging.host_subresource(i),
            },
        };
        let from = D3D12_TEXTURE_COPY_LOCATION {
            // SAFETY: as above.
            pResource: unsafe { std::mem::transmute_copy(source) },
            Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                PlacedFootprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT {
                    Offset: base + footprint.Offset,
                    ..*footprint
                },
            },
        };
        // SAFETY: an open list; both locations name live resources.
        unsafe { list.list.CopyTextureRegion(&to, 0, 0, 0, &from, None) };
    }
}

fn fill_plane(
    layout: &victory_formats::texture::Layout,
    at: usize,
    len: usize,
    dst: usize,
    bytes: usize,
    pitch: usize,
) {
    // SAFETY: the list owns this full upload allocation until its GPU work completes.
    let out = unsafe { std::slice::from_raw_parts_mut(dst as *mut u8, bytes) };
    let mip = &layout.mips[0];
    let straight = mip.offset == 0 && mip.pitch as usize * layout.desc.element_bytes as usize == pitch && bytes <= len;
    // First without the runtime's lock on its mappings: a read that has
    // every page is the plane's bytes whether a mapping changes meanwhile
    // or not (a page that stays shows the same memory after the change), and
    // one that misses a page fails and is made again below, with the lock.
    // The submitting thread waited for that lock here behind the title's
    // XMemMapPhysicalPages, 85 to 375 calls a frame while a scene streams in:
    // 19 waits and 4.9 ms a frame (timeline opt8 tl.70).
    // `VICTORY_PLANE_PIN=1`: always with the lock, as before.
    static PIN: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if !*PIN.get_or_init(|| std::env::var_os("VICTORY_PLANE_PIN").is_some_and(|v| v == "1")) {
        let read = if straight {
            crate::host::read_into(at as *const _, out)
        } else {
            with_read(len, |read| crate::host::read_into(at as *const _, read) && layout.detile(read, 0, 0, out, pitch, bytes).is_ok())
        };
        if read {
            return;
        }
    }
    let _pin = crate::watch::title_memory_reading();
    if straight && crate::host::read_into(at as *const _, out) {
        return;
    }
    with_read(len, |read| {
        crate::host::copy_mapped(read.as_mut_ptr(), at as *const u8, len, false);
        if let Err(error) = layout.detile(read, 0, 0, out, pitch, bytes) {
            out.fill(0);
            once!("could not copy the linear plane into the list's upload buffer: {error:?}");
        }
    });
}

/// Levels on demand: the levels a list claimed for its zeros
/// (`crate::tiles::Tiled::claim`), held by the list's submission-time
/// step. A list that is reset without having been submitted gives the
/// claim up, or the next list that writes those levels would send no zeros
/// and what its write does not cover would be what the tiles' last owner
/// left.
struct Claimed {
    on_demand: crate::resource::OnDemand,
    fresh: u32,
    ran: std::sync::atomic::AtomicBool,
}

impl Drop for Claimed {
    fn drop(&mut self) {
        if self.fresh != 0
            && !*self.ran.get_mut()
            && let Some(tiled) = self.on_demand.tiled()
        {
            tiled.unclaim(self.fresh);
        }
    }
}

/// Records copies of zeros into every subresource of `texture`, which is in
/// the copy destination state.
pub(crate) fn zeros(list: &HostList, host: &crate::host::Host, texture: &ID3D12Resource) {
    // SAFETY: a live resource.
    let d = unsafe { texture.GetDesc() };
    let layers = if d.Dimension == D3D12_RESOURCE_DIMENSION_TEXTURE3D { 1 } else { u32::from(d.DepthOrArraySize) };
    let count = u32::from(d.MipLevels) * layers;
    let mut footprints = vec![D3D12_PLACED_SUBRESOURCE_FOOTPRINT::default(); count as usize];
    let mut bytes = 0u64;
    // SAFETY: outputs for `count` subresources.
    unsafe {
        host.device
            .GetCopyableFootprints(&d, 0, count, 0, Some(footprints.as_mut_ptr()), None, None, Some(&mut bytes));
    }
    if bytes == 0 || bytes == u64::MAX {
        return;
    }
    let Some((buffer, data)) = list.upload(host, bytes) else {
        return;
    };
    // SAFETY: a mapped buffer of `bytes` bytes, just made.
    unsafe { std::ptr::write_bytes(data, 0, bytes as usize) };
    for (i, footprint) in footprints.iter().enumerate() {
        let to = D3D12_TEXTURE_COPY_LOCATION {
            // SAFETY: a borrowed pointer the location never releases.
            pResource: unsafe { std::mem::transmute_copy(texture) },
            Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: i as u32 },
        };
        let from = D3D12_TEXTURE_COPY_LOCATION {
            // SAFETY: as above; the list holds the buffer until it is reset.
            pResource: unsafe { std::mem::transmute_copy(&buffer) },
            Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { PlacedFootprint: *footprint },
        };
        // SAFETY: an open list; both locations name live resources.
        unsafe { list.list.CopyTextureRegion(&to, 0, 0, 0, &from, None) };
    }
}

/// Levels on demand (`crate::tiles`): the card itself is about to write
/// title texture `resource` in `list` (a copy or a resolve into level
/// `level`, or into every level). If its host copy `texture` was made
/// without memory, the levels written get theirs when the list is
/// submitted, ahead of it on the queue; the ones that have none yet are
/// first written with zeros, here in the same list, so that what the
/// card's write does not cover is not what the tiles' last owner left.
/// To be called before the list is brought to the state of that write.
/// shortcut: two lists that write the same new level, submitted in the
/// other order than recorded, lose the first one's write under the zeros
/// of the other; so does an upload recorded and not yet submitted.
pub(crate) fn card_writes(list: &HostList, resource: This, copy: &Arc<crate::resource::HostTexture>, level: Option<u32>) {
    let Some(on_demand) = crate::resource::OnDemand::from_copy(copy) else {
        return;
    };
    let Some(tiled) = on_demand.tiled() else {
        return;
    };
    let levels = match level {
        Some(level) => tiled.with_level(level),
        None => tiled.every_level(),
    };
    if levels == 0 {
        return;
    }
    let fresh = tiled.claim(levels);
    // Of them, the ones whose zeros could not be recorded.
    let mut unzeroed = if host().is_none() { fresh } else { 0 };
    if fresh != 0
        && let Some(host) = host()
    {
        const COPY_DEST: u32 = 0x400;
        crate::list::ensure_state_copy(list, copy, COPY_DEST);
        let d = copy.upload_desc();
        let texture = &copy.texture;
        for level in (0..u32::from(d.MipLevels).min(32)).filter(|&level| fresh & (1u32 << level) != 0) {
            let mut footprint = D3D12_PLACED_SUBRESOURCE_FOOTPRINT::default();
            let mut bytes = 0u64;
            // SAFETY: outputs for one subresource.
            unsafe {
                host.device
                    .GetCopyableFootprints(&d, level, 1, 0, Some(&mut footprint), None, None, Some(&mut bytes));
            }
            let Some((buffer, data)) = list.upload(host, bytes) else {
                // (With the levels that share its tiles, if it is one of
                // the small ones.)
                unzeroed |= tiled.with_level(level);
                continue;
            };
            // SAFETY: a mapped buffer of `bytes` bytes, just made.
            unsafe { std::ptr::write_bytes(data, 0, bytes as usize) };
            let to = D3D12_TEXTURE_COPY_LOCATION {
                // SAFETY: a borrowed pointer the location never releases.
                pResource: unsafe { std::mem::transmute_copy(texture) },
                Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
                Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: level },
            };
            let from = D3D12_TEXTURE_COPY_LOCATION {
                // SAFETY: as above; the list holds the buffer until it is reset.
                pResource: unsafe { std::mem::transmute_copy(&buffer) },
                Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
                Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { PlacedFootprint: footprint },
            };
            // SAFETY: an open list; both locations name live resources.
            unsafe { list.list.CopyTextureRegion(&to, 0, 0, 0, &from, None) };
        }
    }
    // A new level without its zeros gets no tiles from this list: the
    // card's write into it is lost (the level reads zeros, as before the
    // write), which is less wrong than a part write over what the tiles'
    // last owner left. The next list that writes it claims it again.
    unzeroed &= fresh;
    if unzeroed != 0 {
        tiled.unclaim(unzeroed);
    }
    let levels = levels & !unzeroed;
    if levels == 0 {
        return;
    }
    let memory = crate::resource::texture_memory(resource).map_or(0, |(memory, _)| memory as u64);
    let step = Claimed {
        on_demand,
        fresh: fresh & !unzeroed,
        ran: std::sync::atomic::AtomicBool::new(false),
    };
    list.defer_host(move || {
        step.ran.store(true, std::sync::atomic::Ordering::Relaxed);
        step.on_demand.card_wrote(levels, memory);
    });
}

impl Staging {
    /// Levels on demand: what says, beside the mapping, which levels of
    /// the texture are the title's now. First the lowest level a live view
    /// of the texture shows (0 without a view that says): the title's own
    /// word, a texture it holds from level 3 on is viewed from level 3.
    /// Then where the next texture placed in this one's span starts, in
    /// bytes from this one's start (`u64::MAX`: none does): for a texture
    /// viewed from level 0 although a neighbour sits where its large
    /// levels would be.
    fn judgement(&self) -> [u64; 2] {
        let start = self.memory as u64;
        let first = crate::descriptor::host::first_viewed(start).map_or(0, u64::from);
        let limit = crate::descriptor::host::next_start(start, start.saturating_add(self.layout.size))
            .map_or(u64::MAX, |at| at - start);
        [first, limit]
    }

    /// What [`Staging::judgement`] said at the last detiling.
    fn judged(&self) -> [u64; 2] {
        use std::sync::atomic::Ordering::Relaxed;
        [self.judged[0].load(Relaxed), self.judged[1].load(Relaxed)]
    }

    /// Levels on demand: the levels that are the title's now, a bit a
    /// level. A level is held if no view starts above it, its bytes end
    /// before the next texture starts, and all of them are mapped. The
    /// smallest levels share the texture's first block and are held
    /// together. (The console layout: that block first, then the other
    /// levels from the smallest up, level 0 last:
    /// `victory_formats::texture::Layout`.) A texture this cannot tell
    /// the levels of holds them all.
    fn held_levels(&self, [first, limit]: [u64; 2]) -> u32 {
        let mips = &self.layout.mips;
        if self.layout.slices != 1 || mips.is_empty() || mips.len() > 32 {
            return u32::MAX;
        }
        let tail = (self.layout.first_tail_mip as usize).min(mips.len());
        let there = |from: u64, to: u64| {
            to > from && to <= limit && committed(self.memory.wrapping_add(from as usize), (to - from) as usize)
        };
        let mut held = 0u32;
        for (level, m) in mips.iter().enumerate().take(tail) {
            let end = if level == 0 { self.layout.slice_size } else { mips[level - 1].offset };
            if level as u64 >= first && there(m.offset, end) {
                held |= 1 << level;
            }
        }
        if tail < mips.len() && there(0, self.layout.alignment.min(self.layout.slice_size)) {
            for level in tail..mips.len() {
                if level as u64 >= first {
                    held |= 1 << level;
                }
            }
        }
        held
    }

    /// Forgets what the staging buffer was last filled from: the next
    /// refresh detiles anew, whether the memory changed or not.
    fn forget(&self) {
        let mut last = self.last.lock().unwrap_or_else(|e| e.into_inner());
        *last = Last { refreshed: last.refreshed, ..Last::default() };
    }

    /// The title memory the texture is read from: address and bytes.
    pub(crate) fn memory(&self) -> (usize, usize) {
        (self.memory as usize, self.read)
    }

    /// The title's level and the array slice of the staging buffer's part
    /// `i`.
    fn part(&self, i: usize) -> (u32, u32) {
        let mips = self.mips - self.first;
        (self.first + i as u32 % mips, i as u32 / mips)
    }

    fn host_subresource(&self, i: usize) -> u32 {
        let (mip, slice) = self.part(i);
        mip - self.level0 + slice * (self.mips - self.level0)
    }

    /// The host copy holds what the staging buffer was filled from
    /// ([`unchanged`]).
    fn note_held(&self) {
        let held = {
            let last = self.last.lock().unwrap_or_else(|e| e.into_inner());
            let guarded = match last.guarded {
                Some(GuardedSnapshot::Whole(revision)) => Some(revision),
                _ => None,
            };
            let array = last.native_array.clone();
            (last.hash.is_some() || guarded.is_some() || array.is_some()).then_some(crate::resource::HeldTexture {
                first: self.first, hash: last.hash, guarded, array,
            })
        };
        let retire = held.as_ref().is_some_and(|held| (held.array.is_some() && lazy_native_staging()
            && crate::resource::at_title_address(self.resource_key as This)) || held.guarded.is_some()
            && (self.guarded_deferred || self.first == 0 && held.hash.is_none()
                && (self.once.load(std::sync::atomic::Ordering::Relaxed) || lazy_native_staging())));
        *self.holds.lock().unwrap_or_else(|e| e.into_inner()) = held;
        if retire && !self.on_demand {
            self.retire_native_cache();
        }
    }

    /// A guarded upload no longer needs its payload cached to remember PC
    /// contents. Recorded/in-flight lists still own this exact staging; only
    /// the cache reference goes. Never remove a replacement at a reused key.
    fn retire_native_cache(&self) {
        let retired = {
            let mut map = STAGING.lock().unwrap_or_else(|e| e.into_inner());
            let Some(map) = map.as_mut().map(|cache| &mut cache.entries) else { return };
            if !map.get(&self.resource_key).is_some_and(|current| std::ptr::eq(current.as_ref(), self)) { return; }
            map.remove(&self.resource_key)
        };
        if let Some(retired) = retired {
            use std::sync::atomic::Ordering::Relaxed;
            NATIVE_CACHE_RETIRED[0].fetch_add(1, Relaxed);
            NATIVE_CACHE_RETIRED[1].fetch_add(retired.bytes, Relaxed);
            // Destruction may return a pool piece: keep it outside STAGING.
            drop(retired);
        }
    }

    /// Detiles the texture memory into the staging buffer if it changed
    /// since the last time (and is mapped at all).
    pub(crate) fn refresh(&self) {
        use std::sync::atomic::Ordering::Relaxed;
        let started = std::time::Instant::now();
        let _texture = crate::timeline::span("a texture's refresh");
        let read = self.refresh_now();
        let preparing = &crate::host::PREPARING;
        preparing[2].fetch_add(started.elapsed().as_micros() as u64, Relaxed);
        preparing[3].fetch_add(read as u64, Relaxed);
    }

    fn movie_plane(&self) -> bool {
        use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_R8_UNORM;
        let desc = &self.layout.desc;
        !self.on_demand
            && desc.dimension == victory_formats::texture::Dimension::Tex2d
            && desc.swizzle.0 == 0
            && desc.depth == 1
            && desc.mips == 1
            && desc.samples == 1
            && self.geometry.footprints.len() == 1
            && self.geometry.footprints[0].Offset == 0
            && self.geometry.footprints[0].Footprint.Format == DXGI_FORMAT_R8_UNORM
    }

    /// Whether a linear plane's memory ([`Staging::movie_plane`]) is what the
    /// asking before this one found, of an earlier frame ([`plane_same`]).
    /// Asked once a frame: every list of the frame gets that answer, so a
    /// plane that changes is uploaded by each list that uses it, as before.
    /// One that changed at four askings in a row is a video: taken as
    /// changing for the next 30 frames without reading it.
    fn plane_unchanged(&self) -> bool {
        const VIDEO: u32 = 4;
        const TRUST: u64 = 30;
        let frame = crate::frame::current();
        let mut last = self.last.lock().unwrap_or_else(|e| e.into_inner());
        if frame < last.plane_trust_until {
            return false;
        }
        if last.plane.is_some() && last.plane_frame == frame {
            return last.plane_same;
        }
        let (at, len) = self.memory();
        let now = with_title(at as *const u8, len, digest);
        let same = last.plane == Some(now);
        last.plane = Some(now);
        last.plane_frame = frame;
        last.plane_same = same;
        if same {
            last.plane_changes = 0;
        } else {
            last.plane_changes += 1;
            if last.plane_changes >= VIDEO {
                last.plane_changes = 0;
                last.plane_trust_until = frame + TRUST;
            }
        }
        same
    }

    /// Returns the bytes of title memory read.
    fn refresh_now(&self) -> usize {
        let whole = std::time::Instant::now();
        let read = self.refresh_timed();
        REFRESH_WAITS[3].fetch_add(whole.elapsed().as_micros() as u64, std::sync::atomic::Ordering::Relaxed);
        read
    }

    fn refresh_timed(&self) -> usize {
        let size = self.read;
        let start = self.memory as usize;
        let mut last = waited(0, || self.last.lock().unwrap_or_else(|e| e.into_inner()));
        let last = &mut *last;
        let fresh = !std::mem::replace(&mut last.refreshed, true);
        let needs_sample = matches!(self.upload_evidence, Some(Fingerprint::Uploading(_)));
        let exact = self.exact.swap(false, std::sync::atomic::Ordering::Relaxed);
        let alone = self.once.load(std::sync::atomic::Ordering::Relaxed);
        if alone && !exact && last.hash.is_some() {
            return 0;
        }
        let previous = last.guarded.take();
        let partial_remapped = last.partial.is_some_and(|(_, mapping)| {
            crate::watch::mapping_revision(start, start + size) != mapping
        });
        let mut guarded = previous.and_then(|_| GuardedSnapshot::revision(start, size));
        if std::mem::take(&mut last.adopted_prefill) && (guarded.is_none() || guarded != previous) {
            self.pending_parts.lock().unwrap_or_else(|e| e.into_inner()).fill(false);
            self.dirty.store(false, std::sync::atomic::Ordering::Relaxed);
        }
        if !exact && guarded.is_some() && guarded == previous {
            last.guarded = guarded;
            return 0;
        }
        let tracked_array = last.native_array.is_some();
        if tracked_array && self.refresh_native_array(last, fresh, exact) { return 0; }
        if !self.on_demand
            && let Some((mut rows, revision)) = converted::Rows::from_source(
                &self.layout.desc, self.source_format, start, self.layout.size as usize, size)
            && self.fill_converted_rows(&mut rows, fresh, revision)
        {
            if let Some(Fingerprint::Uploading(upload)) = &self.upload_evidence { upload.record_revision(revision); }
            last.hash = None;
            last.guarded = Some(GuardedSnapshot::Whole(revision));
            last.partial = None;
            converted::DIRECT[0].fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            converted::DIRECT[1].fetch_add(size as u64, std::sync::atomic::Ordering::Relaxed);
            return 0; // No Xbox snapshot, content hash or detile was performed.
        }
        if !tracked_array && self.refresh_native_array(last, fresh, exact) { return 0; }
        if !alone && guarded.is_none()
            && let Some((now, written)) = waited(1, || crate::watch::writes(start, start + size, false))
        {
            if !exact && !partial_remapped && last.asked != 0 && written.iter().all(|&(_, w)| w <= last.asked) {
                return 0;
            }
            let changed = if last.asked != 0 && !partial_remapped && last.partial.is_none()
                && !exact && !self.on_demand && !needs_sample
            {
                self.changed_part_spans(size, last.asked, &written)
            } else {
                None
            };
            last.asked = now;
            // The write-watch path detiles without computing a digest.
            last.hash = None;
            last.partial = None;
            // Read through the copy, which stands unmapped pages: memory of
            // big pools is too slow to ask page by page.
            let read_bytes = changed.and_then(|spans| self.refresh_changed_parts(size, spans))
                .unwrap_or_else(|| {
                    if needs_sample || !self.try_direct_upload(size) {
                        with_read(size, |tiled| {
                            crate::host::copy_mapped(tiled.as_mut_ptr(), self.memory, size, false);
                            self.detile(tiled);
                        });
                    }
                    size
                });
            #[cfg(feature = "diagnostics")]
            crate::copystat::add(crate::copystat::C::TexWatched, read_bytes as u64);
            return read_bytes;
        }
        // The guards publish a revision for fully covered mappings. Other
        // view memory still takes turns hashing to catch untracked writes.
        // `VICTORY_TEXTURE_GUARD=0` hashes at every check.
        static GUARD: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        let mut blind = false;
        if !alone && guarded.is_none()
            && *GUARD.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_GUARD").is_none_or(|v| v != "0"))
            && let Some((now, written)) = waited(1, || crate::watch::writes(start, start + size, true))
        {
            const HASH_EVERY: u64 = 8;
            let unwritten = last.asked != 0 && written.iter().all(|&(_, w)| w <= last.asked);
            last.asked = now;
            // Take the revision before the texture read, so a concurrent
            // write or remap expires the snapshot even if the read succeeds.
            guarded = GuardedSnapshot::revision(start, size);
            if let Some(revision) = guarded {
                if !exact && previous == Some(revision) {
                    last.guarded = guarded;
                    return 0;
                }
            } else {
                let frame = crate::frame::current();
                let turn = frame
                    .wrapping_add((start >> 16) as u64)
                    .is_multiple_of(HASH_EVERY);
                // A texture starts hot while its writes are untracked.
                if last.hot_until == 0 {
                    last.hot_until = frame + HOT_FRAMES;
                }
                let hot = hot_textures() && frame < last.hot_until;
                if previous.is_none() && !exact && !partial_remapped && unwritten && !turn && !hot {
                    return 0;
                }
                blind = unwritten;
            }
        }
        // A change the guard did not see: hashed at every check for a while.
        let found_blind = |last: &mut Last| {
            if blind && hot_textures() {
                last.hot_until = crate::frame::current() + HOT_FRAMES;
                #[cfg(feature = "diagnostics")]
                crate::copystat::add(crate::copystat::C::TexHot, 1);
            }
        };
        if let Some(changed) = self.refresh_package_snapshot(last, size) {
            if changed { found_blind(last); }
            return size;
        }
        // From here on the texture's memory may be read in place. Held until
        // that read is done: the runtime changes what title memory shows
        // only with this taken alone, so what `committed` finds mapped
        // stays mapped (see `crate::watch::title_memory_reading`; without
        // it a page went between the asking and the read in runs 71 and
        // 74).
        let _mapped = if no_wait() && !exact {
            // Not waited for: while the runtime remaps title memory the
            // texture is read through the kernel instead, whole or not at
            // all (`no_wait`).
            let Some(mapped) = crate::watch::title_memory_reading_now() else {
                return self.refresh_unlocked(last, size, previous.is_some() || tracked_array);
            };
            mapped
        } else if exact && exact_unlocked() {
            match crate::watch::title_memory_reading_now() {
                Some(mapped) => mapped,
                None => match self.refresh_exact_unlocked(last, size) {
                    Some(read) => {
                        if read {
                            found_blind(last);
                        }
                        return size;
                    }
                    None => waited(2, crate::watch::title_memory_reading),
                },
            }
        } else {
            waited(2, crate::watch::title_memory_reading)
        };
        if let Some(GuardedSnapshot::Sparse(revision)) = guarded {
            // The mapping lock now prevents a known hole from becoming a
            // different backing while the resident runs are copied.
            if let Some((current, runs)) = crate::watch::sparse_snapshot(start, size)
                && current == revision
            {
                let complete = with_read(size, |tiled| {
                    tiled.fill(0);
                    for (at, bytes) in runs {
                        let from = at - start;
                        if !crate::host::read_into(at as *const u8, &mut tiled[from..from + bytes]) {
                            return false;
                        }
                    }
                    // As in the partial fallback, an empty source keeps
                    // the current upload and its digest.
                    if tiled.iter().any(|&b| b != 0) {
                        self.detile_if_new(last, tiled);
                    }
                    true
                });
                if complete {
                    last.guarded = guarded;
                    last.partial = None;
                    return size;
                }
            }
            guarded = None;
        }
        if !needs_sample && direct_uploads() && !through_copy() && self.borrow_upload(size, |tiled| {
            if self.detile_observed(last, tiled, guarded) {
                found_blind(last);
            }
        }) {
            last.partial = None;
            return size;
        }
        if !needs_sample && fragmented_texture_reads() && !through_copy()
            && let Some(changed) = self.refresh_fragmented(size, last)
        {
            if changed {
                found_blind(last);
            }
            last.guarded = guarded;
            last.partial = None;
            return size;
        }
        let mut read = (0, false);
        let planned = crate::watch::soft().is_some_and(|soft| {
            (soft.visit_parts)(start, size, &mut |backing| {
                read = self.refresh_mapped(last, size, guarded, exact, needs_sample, Some(backing));
                read.0 != 0
            })
        });
        if !planned {
            read = self.refresh_mapped(last, size, guarded, exact, needs_sample, None);
        }
        if read.1 {
            found_blind(last);
        }
        read.0
    }

    /// Read the source under the caller's mapping lease, reusing any soft
    /// backing already resolved and held by the runtime's visitor.
    /// Returns the bytes read and whether detiling changed the upload.
    fn refresh_mapped(
        &self, last: &mut Last, size: usize, guarded: Option<GuardedSnapshot>,
        exact: bool, needs_sample: bool, backing: Option<&[(usize, &[u8])]>,
    ) -> (usize, bool) {
        let soft_runs = if backing.is_none() {
            crate::watch::soft().map(|_| crate::watch::soft_runs(self.memory as usize, size))
        } else {
            None
        };
        let start = self.memory as usize;
        let committed = || match backing {
            Some(parts) => committed_between(self.memory, size, parts.iter().map(|&(at, bytes)| (at, bytes.len()))),
            None => committed_with_runs(self.memory, size, soft_runs.as_deref()),
        };
        let mapped_whole = matches!(guarded,
            Some(GuardedSnapshot::Whole(revision)) if revision.mapping_current(start, size));
        let copied_source = needs_sample || through_copy()
            || backing.map_or_else(
                || soft_runs.as_ref().is_some_and(|runs| !runs.is_empty()),
                |parts| !parts.is_empty(),
            );
        if copied_source {
            // When a retry is due, the copy itself classifies the source.
            // During the delay, keep detecting unannounced completion of
            // foreign mappings without copying an incomplete texture again.
            if !mapped_whole && !exact
                && last.partial.is_some_and(|(at, before)| {
                    crate::watch::mapping_revision(start, start + size) == before
                        && crate::frame::current() < at + 30
                })
                && !committed()
            {
                return (0, false);
            }
            let changed = self.refresh_snapshot(last, size, guarded, backing);
            return (size, changed);
        }
        if !mapped_whole && !committed() {
            // Partly mapped: a streamed texture with only some mips' pages
            // there, the usual state while it streams in. Read through the
            // copy, which stands unmapped pages (zeros), and upload what
            // is there; nothing at all mapped changes nothing.
            // Unannounced changes still get a bounded retry. A title
            // allocation or remap invalidates that delay immediately.
            let frame = crate::frame::current();
            let mapping = crate::watch::mapping_revision(start, start + size);
            if !exact && last.partial.is_some_and(|(at, before)| mapping == before && frame < at + 30) {
                return (0, false);
            }
            let changed = self.refresh_snapshot(last, size, guarded, backing);
            return (size, changed);
        }
        last.partial = None;
        // Copy-backed views returned above. `_mapped` keeps this native
        // source committed until the read in place below is done.
        // SAFETY: committed memory of the texture's layout size, and it
        // stays committed while `_mapped` is held.
        let tiled = unsafe { std::slice::from_raw_parts(self.memory, size) };
        let changed = self.detile_observed(last, tiled, guarded);
        (size, changed)
    }

    /// The snapshot itself classifies copy-backed sources while the caller
    /// holds the mapping lease. Incomplete reads retain the existing upload
    /// when none of the source has arrived.
    fn refresh_snapshot(
        &self, last: &mut Last, size: usize, guarded: Option<GuardedSnapshot>, backing: Option<&[(usize, &[u8])]>,
    ) -> bool {
        let start = self.memory as usize;
        let mapping = crate::watch::mapping_revision(start, start.saturating_add(size));
        with_read(size, |tiled| {
            let whole = match backing {
                Some(parts) => crate::host::copy_with_backing(tiled, self.memory, parts),
                None => crate::host::copy_mapped(tiled.as_mut_ptr(), self.memory, size, false),
            };
            last.partial = (!whole).then(|| (crate::frame::current(), mapping));
            if !whole && tiled.iter().all(|&b| b == 0) { return false; }
            self.detile_observed(last, tiled, if whole { guarded } else { None })
        })
    }

    /// The package owns immutable bytes. Read the fallback snapshot without
    /// holding the address-space lease and publish only if its title proof
    /// still covers the same mapping and writes after I/O.
    fn refresh_package_snapshot(&self, last: &mut Last, size: usize) -> Option<bool> {
        let soft = crate::watch::soft()?;
        let visit = soft.package_texture?;
        let start = self.memory as usize;
        if !(soft.may_contain)(start, size) { return None; }
        let revision = crate::watch::published_revision(start, size)?;
        let mut changed = false;
        visit(start, size, &mut |spans| with_read(size, |tiled| {
            let mut tail = &mut tiled[..];
            for span in spans {
                let (output, rest) = tail.split_at_mut(span.bytes);
                if span.backing.read_range(span.offset, output).is_err() { return false; }
                tail = rest;
            }
            if crate::watch::published_revision(start, size) != Some(revision) { return false; }
            changed = self.detile_observed(last, tiled, Some(GuardedSnapshot::Whole(revision)));
            last.partial = None;
            changed
        })).then_some(changed)
    }

    fn detile_if_new(&self, last: &mut Last, tiled: &[u8]) -> bool {
        let hash = digest(tiled);
        #[cfg(feature = "diagnostics")]
        crate::copystat::add(crate::copystat::C::TexHashed, tiled.len() as u64);
        if last.hash == Some(hash) {
            return false;
        }
        last.hash = Some(hash);
        self.detile_hashed(tiled, Some(hash));
        #[cfg(feature = "diagnostics")]
        crate::copystat::add(crate::copystat::C::TexChanged, tiled.len() as u64);
        true
    }

    fn detile_observed(&self, last: &mut Last, tiled: &[u8], guarded: Option<GuardedSnapshot>) -> bool {
        let Some(GuardedSnapshot::Whole(revision)) = guarded else {
            last.guarded = guarded;
            return self.detile_if_new(last, tiled);
        };
        // The old proof already handled the unchanged case. The writer's
        // new revision authorizes this refresh without rehashing the pixels.
        if !self.detile_parts(tiled, None, Some(revision)) { return false; }
        last.hash = None;
        last.guarded = guarded;
        #[cfg(feature = "diagnostics")]
        crate::copystat::add(crate::copystat::C::TexChanged, tiled.len() as u64);
        true
    }

    /// The runtime owns the backing window through the callback. Our caller
    /// holds the mapping guard, so the chosen view also stays the title's.
    fn borrow_upload(&self, size: usize, mut visit: impl FnMut(&[u8])) -> bool {
        use std::sync::atomic::Ordering::Relaxed;
        if !Self::visit_section_source(self.memory as usize, size, &mut visit) {
            return false;
        }
        DIRECT_UPLOADS[4].fetch_add(1, Relaxed);
        DIRECT_UPLOADS[2].fetch_add(size as u64, Relaxed);
        true
    }

    /// The caller holds the mapping lease for the complete visit.
    fn visit_section_source(at: usize, bytes: usize, visit: &mut dyn FnMut(&[u8])) -> bool {
        if let Some(soft) = crate::watch::soft() && (soft.may_contain)(at, bytes) {
            return (soft.visit)(at, bytes, visit);
        }
        let crate::inplace::Cover::Run(section, offset) = crate::inplace::cover(at, bytes) else { return false };
        let generation = crate::inplace::section_generation(section);
        let crate::shared::SectionWindowLookup::Available(window) =
            crate::inplace::section_window(section, generation, offset, bytes) else { return false };
        // SAFETY: the retained window owns this committed span.
        visit(unsafe { std::slice::from_raw_parts(window.address() as *const u8, bytes) });
        true
    }

    /// Hash mapped windows directly to recognize an unchanged source.
    /// When an upload is needed, the private snapshot supplies both the
    /// published digest and the detiled bytes, even if a write races the read.
    fn refresh_fragmented(&self, size: usize, last: &mut Last) -> Option<bool> {
        use std::sync::atomic::Ordering::Relaxed;
        let soft = crate::watch::soft()?;
        let mut changed = false;
        let mut copied = false;
        if !(soft.visit_segments)(self.memory as usize, size, &mut |segments| {
            if let Some(previous) = last.hash {
                #[cfg(feature = "diagnostics")]
                crate::copystat::add(crate::copystat::C::TexHashed, size as u64);
                if digest_segments(segments) == previous { return; }
            }
            copied = true;
            changed = with_read(size, |tiled| {
                let mut tail = &mut tiled[..];
                for bytes in segments {
                    let (part, rest) = tail.split_at_mut(bytes.len());
                    part.copy_from_slice(bytes);
                    tail = rest;
                }
                self.detile_if_new(last, tiled)
            });
        }) {
            return None;
        }
        FRAGMENTED_UPLOADS[0].fetch_add(1, Relaxed);
        FRAGMENTED_UPLOADS[if copied { 2 } else { 3 }].fetch_add(size as u64, Relaxed);
        if !changed {
            FRAGMENTED_UPLOADS[1].fetch_add(1, Relaxed);
        }
        Some(changed)
    }

    /// Use the Windows staging buffer directly for matching linear rows.
    /// For larger watched textures, a nonblocking mapping guard can instead
    /// let the detiler read the title's mapping without an intermediate copy.
    fn try_direct_upload(&self, size: usize) -> bool {
        use std::sync::atomic::Ordering::Relaxed;
        if !direct_uploads() {
            return false;
        }
        DIRECT_UPLOADS[3].fetch_add(1, Relaxed);
        if self.copy_linear_upload(size) {
            DIRECT_UPLOADS[0].fetch_add(1, Relaxed);
            DIRECT_UPLOADS[2].fetch_add(size as u64, Relaxed);
            return true;
        }
        if size < 256 << 10 || through_copy() {
            return false;
        }
        let Some(_mapping) = crate::watch::title_memory_reading_now() else {
            return false;
        };
        if self.borrow_upload(size, |tiled| self.detile(tiled)) {
            return true;
        }
        if fragmented_texture_reads() && self.try_scattered_upload(size) {
            DIRECT_UPLOADS[5].fetch_add(1, Relaxed);
            DIRECT_UPLOADS[2].fetch_add(size as u64, Relaxed);
            return true;
        }
        // Soft mappings have no readable bytes at their title address.
        // Use the same real-page test as elsewhere in the guarded detiler,
        // without materializing views while the mapping guard is held.
        if !crate::watch::soft_runs(self.memory as usize, size).is_empty()
            || !native_committed(self.memory, size)
        {
            return false;
        }
        // SAFETY: the mappings are known readable and remain stable for
        // the duration of this read, as with the ordinary mapped detiler.
        let tiled = unsafe { std::slice::from_raw_parts(self.memory, size) };
        self.detile(tiled);
        DIRECT_UPLOADS[1].fetch_add(1, Relaxed);
        DIRECT_UPLOADS[2].fetch_add(size as u64, Relaxed);
        true
    }

    /// Detile complete 2D sources straight from their retained section windows.
    /// The watched refresh owns the destination and keeps the mapping lease.
    fn try_scattered_upload(&self, size: usize) -> bool {
        let layout = &self.layout;
        if self.on_demand || size as u64 != layout.size
            || layout.desc.dimension != victory_formats::texture::Dimension::Tex2d
            || layout.desc.samples != 1 || !layout.addressable()
        {
            return false;
        }
        let Some(soft) = crate::watch::soft() else { return false; };
        let source = self.memory as usize;
        if !(soft.may_contain)(source, size) { return false; }
        let parts = self.geometry.footprints.iter().enumerate().map(|(i, footprint)| {
            let (mip, slice) = self.part(i);
            let geometry = layout.mips.get(mip as usize)?;
            let rows = self.geometry.rows[i] as usize;
            let pitch = footprint.Footprint.RowPitch as usize;
            let row_bytes = geometry.width as usize * layout.desc.element_bytes as usize;
            if footprint.Footprint.Depth != 1 || geometry.height as usize != rows || row_bytes > pitch {
                return None;
            }
            let start = usize::try_from(footprint.Offset).ok()?;
            let len = rows.checked_sub(1)?.checked_mul(pitch)?.checked_add(row_bytes)?;
            let end = start.checked_add(len)?;
            (end <= self.bytes as usize).then_some((mip, slice, pitch, start..end))
        }).collect::<Option<Vec<_>>>();
        let Some(parts) = parts else { return false; };
        let mut complete = false;
        let borrowed = (soft.visit_segments)(source, size, &mut |segments| {
            let mut end = 0;
            let ends: Vec<_> = segments.iter().map(|segment| {
                end += segment.len();
                end
            }).collect();
            let mut pending = self.pending_parts.lock().unwrap_or_else(|e| e.into_inner());
            for (mip, slice, pitch, destination) in &parts {
                // SAFETY: the footprint fits this owned upload allocation.
                let rows = unsafe { std::slice::from_raw_parts_mut(self.data.add(destination.start), destination.len()) };
                let copied = layout.visit_row_spans(*mip, *slice, 0..size as u64, |span| {
                    let mut from = span.tiled as usize;
                    let mut segment = ends.partition_point(|&end| end <= from);
                    let to = span.row as usize * *pitch + span.linear;
                    let mut output = &mut rows[to..to + span.bytes];
                    while !output.is_empty() {
                        let base = ends[segment] - segments[segment].len();
                        let n = output.len().min(ends[segment] - from);
                        let (part, remaining) = output.split_at_mut(n);
                        part.copy_from_slice(&segments[segment][from - base..from - base + n]);
                        output = remaining;
                        from += n;
                        segment += 1;
                    }
                    true
                });
                if copied.is_err() { return; }
            }
            pending.fill(true);
            self.dirty.store(true, std::sync::atomic::Ordering::Relaxed);
            complete = true;
        });
        borrowed && complete
    }

    /// Copy compatible linear subresources directly into their Windows upload
    /// footprints. Validate the complete chain before changing any staging.
    fn copy_linear_upload(&self, size: usize) -> bool {
        use victory_formats::texture::Swizzle;
        if self.on_demand || self.layout.desc.swizzle != Swizzle::LINEAR {
            return false;
        }
        let spans = (0..self.geometry.footprints.len()).map(|i| self.linear_upload_span(i, size));
        if !spans.clone().all(|span| span.is_some()) { return false; }
        let copy = |(from, to, len)| {
            // SAFETY: both spans were checked against the layout and the
            // staging allocation; copy_mapped handles absent source pages.
            let (src, dst) = unsafe { (self.memory.add(from), self.data.add(to)) };
            crate::host::copy_mapped(dst, src, len, false);
        };
        let mut pending = None;
        for (from, to, len) in spans.flatten() {
            if let Some((src, dst, count)) = &mut pending
                && *src + *count == from && *dst + *count == to
            {
                *count += len;
            } else if let Some(previous) = pending.replace((from, to, len)) {
                copy(previous);
            }
        }
        let Some(last) = pending else { return false };
        copy(last);
        self.mark_all_dirty();
        true
    }

    /// The only bytes the ordinary detiler writes into this footprint.
    fn linear_upload_span(&self, i: usize, size: usize) -> Option<(usize, usize, usize)> {
        let footprint = self.geometry.footprints.get(i)?;
        let rows = self.geometry.rows[i];
        let (level, slice) = self.part(i);
        let mip = self.layout.mips.get(level as usize)?;
        let row_bytes = mip.width as usize * self.layout.desc.element_bytes as usize;
        if footprint.Footprint.Depth != 1 || mip.depth != 1 || mip.height != rows
            || row_bytes > footprint.Footprint.RowPitch as usize
            || (rows > 1 && (row_bytes != footprint.Footprint.RowPitch as usize || mip.pitch != mip.width))
        {
            return None;
        }
        let len = row_bytes.checked_mul(rows as usize)?;
        let from = usize::try_from(self.layout.offset(level, 0, 0, slice).ok()?).ok()?;
        let to = usize::try_from(footprint.Offset).ok()?;
        (len > 0 && from.checked_add(len)? <= size && to.checked_add(len)? <= self.bytes as usize)
            .then_some((from, to, len))
    }

    /// A refresh while the runtime is remapping title memory ([`no_wait`]):
    /// the texture is read through the kernel, which fails if a page of it
    /// is not there at this moment. Then a staging buffer that was filled
    /// before keeps what it holds and the texture is looked at again at its
    /// next refresh (what was learnt about writes to it is forgotten, so
    /// that it is not passed over as unwritten); one never filled takes the
    /// pages that are there ([`Staging::fill`]). Returns the bytes read.
    fn refresh_unlocked(&self, last: &mut Last, size: usize, had_revision: bool) -> usize {
        use std::sync::atomic::Ordering::Relaxed;
        let read = with_read(size, |read| {
            if !crate::host::read_into(self.memory, read) {
                return false;
            }
            let hash = digest(read);
            if last.hash != Some(hash) {
                last.hash = Some(hash);
                self.detile_hashed(read, Some(hash));
            }
            true
        });
        if read {
            last.partial = None;
            UNLOCKED[0].fetch_add(1, Relaxed);
            size
        } else if !had_revision && last.hash.is_none() && fill_unlocked() {
            self.fill(last, size)
        } else {
            UNLOCKED[1].fetch_add(1, Relaxed);
            last.asked = 0;
            0
        }
    }

    /// An exact refresh (for a bake) that finds the runtime remapping
    /// title memory ([`exact_unlocked`]): the texture is read whole through
    /// the kernel, which needs no lock and fails if a page of it is not
    /// there; read, it is what title memory holds now, as a read under the
    /// lock would be. `Some(changed)` if read (and detiled if it changed),
    /// `None` if a page was missing: then the refresh waits for the lock
    /// as before.
    fn refresh_exact_unlocked(&self, last: &mut Last, size: usize) -> Option<bool> {
        use std::sync::atomic::Ordering::Relaxed;
        let mut changed = false;
        let read = with_read(size, |read| {
            if !crate::host::read_into(self.memory, read) {
                return false;
            }
            let hash = digest(read);
            if last.hash != Some(hash) {
                last.hash = Some(hash);
                self.detile_hashed(read, Some(hash));
                changed = true;
            }
            true
        });
        EXACT_UNLOCKED[usize::from(!read)].fetch_add(1, Relaxed);
        if read {
            last.partial = None;
        }
        read.then_some(changed)
    }

    /// The first filling of the staging buffer while the runtime is
    /// remapping title memory, of a texture not all of which can be read:
    /// with the pages that are there, zeros for the others, as a partly
    /// mapped texture is filled under the lock. Pages that are away only
    /// for the moment of a change (the runtime unmaps the rest of a view to
    /// change one page of it) are read when that change is over. If less
    /// was read than was mapped when the upload was recorded, or is mapped
    /// now, the texture's slots are looked at again.
    fn fill(&self, last: &mut Last, size: usize) -> usize {
        use std::sync::atomic::Ordering::Relaxed;
        let start = self.memory as u64;
        let mapping = crate::watch::mapping_revision(start as usize, start as usize + size);
        let mut there = 0;
        let got = with_read(size, |read| {
            let mut got = 0;
            for _ in 0..4 {
                got = crate::host::read_there(self.memory, read) as u64;
                there = mapped_bytes(self.memory, size);
                if got >= there.max(self.expected.load(Relaxed)) {
                    break;
                }
                crate::watch::change_over();
            }
            if got != 0 {
                let hash = digest(read);
                last.hash = Some(hash);
                self.detile_hashed(read, Some(hash));
            }
            got
        });
        last.partial = Some((crate::frame::current(), mapping));
        UNLOCKED[2].fetch_add(1, Relaxed);
        if got < there.max(self.expected.load(Relaxed)) {
            UNLOCKED[3].fetch_add(1, Relaxed);
            last.asked = 0;
            crate::descriptor::host::read_short(start);
        } else {
            crate::descriptor::host::read_all(start);
        }
        size
    }

    /// Detiles `tiled` (the texture's memory) into the staging buffer.
    fn detile(&self, tiled: &[u8]) {
        self.detile_hashed(tiled, None);
    }

    fn detile_hashed(&self, tiled: &[u8], hash: Option<Digest>) {
        self.detile_parts(tiled, hash, None);
    }

    fn mark_all_dirty(&self) {
        self.pending_parts.lock().unwrap_or_else(|e| e.into_inner()).fill(true);
        self.dirty.store(true, std::sync::atomic::Ordering::Relaxed);
    }

    fn changed_part_spans(&self, size: usize, after: u64, written: &[(usize, u64)]) -> Option<Vec<((usize, usize), usize)>> {
        const PAGE: usize = crate::watch::PAGE;
        let start = self.memory as usize;
        let mut spans = Vec::new();
        for i in 0..self.geometry.footprints.len() {
            let (mip, slice) = self.part(i);
            let (from, end) = subresource_span(&self.layout, mip, slice)?;
            let (from, to) = (from as usize, (end as usize).min(size));
            if from >= to { return None; }
            let (first, last) = ((start + from) / PAGE, (start + to).div_ceil(PAGE));
            let candidate = written.partition_point(|&(page, _)| page < first);
            if written[candidate..].iter().take_while(|&&(page, _)| page < last).any(|&(_, at)| at > after) {
                spans.push(((from, to), i));
            }
        }
        Some(spans)
    }

    /// Refresh proven dirty 2D subresources using one source window at a time.
    /// Packed mips at the same offset share one snapshot of the tail block.
    fn refresh_changed_parts(&self, size: usize, mut spans: Vec<((usize, usize), usize)>) -> Option<usize> {
        if spans.is_empty() { return Some(0); }
        spans.sort_unstable();
        let plan = match &self.layout {
            StagingLayout::Prepared(layout) if compiled_detile() => layout.plan(),
            _ => None,
        };
        let direct = direct_uploads() && !through_copy();
        let (mut read, mut capacity, mut borrowed_bytes, mut native_bytes) = (0, 0, 0, 0);
        for group in spans.chunk_by(|a, b| a.0 == b.0) {
            let (from, to) = group[0].0;
            let length = to.checked_sub(from).filter(|&length| length != 0)?;
            if self.refresh_converted_group(from..to, group) {
                native_bytes += length;
                continue;
            }
            // SAFETY: these spans lie within the source layout.
            let source = unsafe { self.memory.add(from) };
            let detile = |tiled: &[u8]| {
                let _pending = self.pending_parts.lock().unwrap_or_else(|e| e.into_inner());
                self.detile_changed_group(tiled, from, group, plan)
            };
            let mut result = None;
            let borrowed = direct && self.visit_changed_source(source, length, |tiled| result = detile(tiled));
            if borrowed {
                result?;
                borrowed_bytes += length;
            } else {
                with_read(length, |scratch| {
                    crate::host::copy_mapped(scratch.as_mut_ptr(), source, length, false);
                    detile(scratch)
                })?;
                capacity = capacity.max(length);
            }
            read += length;
        }
        let mut pending = self.pending_parts.lock().unwrap_or_else(|e| e.into_inner());
        for &(_, i) in &spans { pending[i] = true; }
        use std::sync::atomic::Ordering::Relaxed;
        self.dirty.store(true, Relaxed);
        PARTIAL_DETILE[0].fetch_add(1, Relaxed);
        PARTIAL_DETILE[1].fetch_add((size - capacity) as u64, Relaxed);
        PARTIAL_DETILE[2].fetch_add(borrowed_bytes as u64, Relaxed);
        PARTIAL_DETILE[3].fetch_add(native_bytes as u64, Relaxed);
        Some(read)
    }

    fn refresh_converted_group(&self, range: std::ops::Range<usize>, group: &[((usize, usize), usize)]) -> bool {
        let start = self.memory as usize;
        let (at, bytes) = (start + range.start, range.len());
        let Some((mut rows, revision)) = converted::Rows::from_source_range(
            &self.layout.desc, self.source_format, start, self.layout.size as usize, range,
        ) else { return false; };
        // SAFETY: the caller holds the refresh lock. Transactions write
        // only the selected footprints, with the same ownership as detiling.
        let output = unsafe { std::slice::from_raw_parts_mut(self.data, self.bytes as usize) };
        let dds = rows.with_rows(|source| source.geometry());
        let output_bytes = output.len();
        let parts = group.iter().map(|&(_, i)| self.native_part(dds, output_bytes, i));
        self.replace_converted_parts(&mut rows, output, parts, || {
            crate::watch::published_revision(at, bytes) == Some(revision)
        })
    }

    /// A Windows array suffix can read disjoint tiled prefixes from the
    /// same DDS. The more detailed mips between those prefixes need no
    /// coverage and cannot invalidate this staging generation.
    fn refresh_native_array(&self, last: &mut Last, fresh: bool, exact: bool) -> bool {
        use std::sync::atomic::Ordering::Relaxed;
        if self.first == 0 || self.layout.slices <= 1 || self.on_demand || !converted::configured()
        {
            return false;
        }
        let start = self.memory as usize;
        let size = self.layout.size as usize;
        let stride = self.layout.slice_size as usize;
        let Some((_, prefix)) = subresource_span(&self.layout, self.first, 0) else { return false; };
        let prefix = prefix as usize;
        if !exact && last.native_array.as_ref().is_some_and(|before| before.current()) { return true; }
        let before = last.native_array.take();
        let private_replacement = fresh && before.is_some();
        let mut key = before.as_ref().map(|before| before.key);
        let mut revisions = before.map_or_else(Vec::new, |before| {
            Arc::try_unwrap(before).map_or_else(|shared| shared.slices.clone(), |owned| owned.slices)
        });
        let mut selected = Vec::new();
        let mut rows = None;
        let mut tiled_bytes = 0;
        for i in 0..self.layout.slices as usize {
            let range = i * stride..i * stride + prefix;
            if !exact && let Some(&before) = revisions.get(i)
                && crate::watch::published_revision(start + range.start, range.len()) == Some(before)
            {
                continue;
            }
            tiled_bytes += range.len();
            let Some((source, revision)) = converted::Rows::from_source_range(
                &self.layout.desc, self.source_format, start, size, range,
            ) else { return false; };
            let identity = source.key();
            if *key.get_or_insert(identity) != identity { return false; }
            if i == revisions.len() { revisions.push(revision); } else { revisions[i] = revision; }
            selected.push(i);
            if rows.is_none() { rows = Some(source); }
        }
        let Some(key) = key else { return false; };
        let evidence = Arc::new(NativeArrayRevision { key, start, bytes: self.read, stride, prefix, slices: revisions });
        if let Some(mut rows) = rows {
            let current = || evidence.current();
            let mips = (self.mips - self.first) as usize;
            let indices = selected.iter().flat_map(|slice| slice * mips..(slice + 1) * mips);
            // SAFETY: the caller owns this staging allocation's refresh.
            let output = unsafe { std::slice::from_raw_parts_mut(self.data, self.bytes as usize) };
            if fresh {
                if !self.read_converted_indices(&mut rows, output, indices.clone()) || !current() {
                    output.fill(0);
                    return false;
                }
            } else {
                let dds = rows.with_rows(|source| source.geometry());
                let output_bytes = output.len();
                let parts = indices.clone().map(|i| self.native_part(dds, output_bytes, i));
                if !self.replace_converted_parts(&mut rows, output, parts, current) { return false; }
            }
            let mut pending = self.pending_parts.lock().unwrap_or_else(|e| e.into_inner());
            if private_replacement {
                pending.fill(false);
                let copied = selected.len() * mips;
                NATIVE_ARRAY_PARTS[0].fetch_add(copied as u64, Relaxed);
                NATIVE_ARRAY_PARTS[1].fetch_add((pending.len() - copied) as u64, Relaxed);
            }
            for i in indices { pending[i] = true; }
            self.dirty.store(true, Relaxed);
            converted::DIRECT[0].fetch_add(1, Relaxed);
            converted::DIRECT[1].fetch_add(tiled_bytes as u64, Relaxed);
        }
        if let Some(Fingerprint::Uploading(upload)) = &self.upload_evidence { upload.record_array(evidence.clone()); }
        last.native_array = Some(evidence);
        last.hash = None;
        last.asked = 0;
        last.partial = None;
        true
    }

    fn visit_changed_source(&self, source: *const u8, bytes: usize, mut visit: impl FnMut(&[u8])) -> bool {
        let Some(_mapping) = crate::watch::title_memory_reading_now() else { return false };
        let at = source as usize;
        if Self::visit_section_source(at, bytes, &mut visit) { return true; }
        // Kernel page queries are only worth considering when they can
        // avoid a large copy, as in the full direct-upload path.
        if bytes < 256 << 10 || !crate::watch::native_private(at, bytes) || !native_committed(source, bytes) {
            return false;
        }
        // SAFETY: the readable private mapping is stable under the lease.
        visit(unsafe { std::slice::from_raw_parts(source, bytes) });
        true
    }

    fn detile_changed_group(
        &self, tiled: &[u8], from: usize, group: &[((usize, usize), usize)],
        plan: Option<&victory_formats::texture::DetilePlan>,
    ) -> Option<()> {
        for &(_, i) in group {
            let (mip, slice) = self.part(i);
            let footprint = &self.geometry.footprints[i];
            let pitch = footprint.Footprint.RowPitch as usize;
            let depth_pitch = pitch * self.geometry.rows[i] as usize;
            let offset = footprint.Offset as usize;
            let len = depth_pitch.min((self.bytes as usize).saturating_sub(offset));
            // SAFETY: the caller owns the staging refresh under last.
            let linear = unsafe { std::slice::from_raw_parts_mut(self.data.add(offset), len) };
            match plan {
                Some(plan) => plan.detile_window(tiled, from, mip, slice, linear, pitch, depth_pitch),
                None => self.layout.detile_window(tiled, from, mip, slice, linear, pitch, depth_pitch),
            }.ok()?;
        }
        Some(())
    }

    fn fill_converted_rows(
        &self, converted: &mut converted::Rows, fresh: bool, revision: crate::watch::PublishedRevision,
    ) -> bool {
        // SAFETY: the refresh owns this allocation's writable span under
        // the last lock. It is separate from the file and any transaction.
        let output = unsafe { std::slice::from_raw_parts_mut(self.data, self.bytes as usize) };
        let current = || crate::watch::published_revision(self.memory as usize, self.read) == Some(revision);
        if fresh {
            if !self.read_converted_rows(converted, output) || !current() {
                // No earlier refresh had populated this upload allocation.
                // Restore its initial contents before any ordinary fallback.
                output.fill(0);
                return false;
            }
        } else {
            let dds = converted.with_rows(|source| source.geometry());
            let parts = self.native_parts(dds, output.len());
            if !self.replace_converted_parts(converted, output, parts, current) { return false; }
        }
        self.pending_parts.lock().unwrap_or_else(|e| e.into_inner()).fill(true);
        self.dirty.store(true, std::sync::atomic::Ordering::Relaxed);
        true
    }

    fn native_parts(
        &self, dds: victory_formats::pc_texture::Dds, output_bytes: usize,
    ) -> impl Iterator<Item = Option<NativeUploadPart>> + Clone + '_ {
        (0..self.geometry.footprints.len()).map(move |i| self.native_part(dds, output_bytes, i))
    }

    fn native_part(&self, dds: victory_formats::pc_texture::Dds, output_bytes: usize, i: usize) -> Option<NativeUploadPart> {
        let footprint = &self.geometry.footprints[i];
        let rows = self.geometry.rows[i] as usize;
        let (mip, slice) = self.part(i);
        let (source, depth) = dds.upload_part(mip, slice)?;
        let pitch = footprint.Footprint.RowPitch as usize;
        let offset = footprint.Offset as usize;
        let span = (source.rows - 1) * pitch + source.row_bytes;
        (footprint.Footprint.Depth == depth && rows.checked_mul(depth as usize) == Some(source.rows)
            && source.row_bytes <= pitch && offset + span <= output_bytes)
            .then_some(NativeUploadPart { source, offset, pitch, span })
    }

    /// A failed replacement leaves the previous staging bytes intact.
    /// The transaction holds only the selected native rows, without gaps
    /// for skipped mips or Windows footprint padding.
    fn replace_converted_parts(
        &self, converted: &mut converted::Rows, output: &mut [u8],
        parts: impl Iterator<Item = Option<NativeUploadPart>> + Clone, publish: impl FnOnce() -> bool,
    ) -> bool {
        let Some((bytes, begin, end)) = parts.clone().try_fold((0usize, u64::MAX, 0), |(sum, begin, end), part| {
            let part = part?;
            let bytes = part.bytes();
            Some((sum.checked_add(bytes)?, begin.min(part.source.offset), end.max(part.source.offset + bytes as u64)))
        }) else {
            return false;
        };
        if bytes == 0 { return false; }
        converted::with_upload_transaction(bytes, |packed| {
            let filled = converted.with_rows(|source| {
                let mut parts = parts.clone().flatten().peekable();
                let mut at = 0;
                while let Some(first) = parts.next() {
                    let mut len = first.bytes();
                    while let Some(next) = parts.next_if(|next| next.source.offset == first.source.offset + len as u64) {
                        len += next.bytes();
                    }
                    if !source.read_payload(first.source.offset, &mut packed[at..at + len]) {
                        return false;
                    }
                    at += len;
                }
                true
            });
            if !filled || !publish() { return false; }
            // Scatter after releasing the shared reader lock.
            let mut at = 0;
            for part in parts.flatten() {
                let len = part.bytes();
                let rows = &packed[at..at + len];
                if part.pitch == part.source.row_bytes {
                    output[part.offset..part.offset + len].copy_from_slice(rows);
                } else {
                    for (row, data) in rows.chunks_exact(part.source.row_bytes).enumerate() {
                        let start = part.offset + row * part.pitch;
                        output[start..start + data.len()].copy_from_slice(data);
                    }
                }
                at += len;
            }
            converted::NATIVE_UPLOADS[0].fetch_add(end.saturating_sub(begin).saturating_sub(bytes as u64), std::sync::atomic::Ordering::Relaxed);
            true
        })
    }

    fn read_converted_rows(&self, converted: &mut converted::Rows, output: &mut [u8]) -> bool {
        self.read_converted_indices(converted, output, 0..self.geometry.footprints.len())
    }

    fn read_converted_indices(
        &self, converted: &mut converted::Rows, output: &mut [u8], indices: impl Iterator<Item = usize>,
    ) -> bool {
        converted.with_rows(|source| {
            let dds = source.geometry();
            let bytes = output.len();
            let mut parts = indices.map(|i| self.native_part(dds, bytes, i)).peekable();
            let mut joined = 0;
            while let Some(first) = parts.next() {
                let Some(first) = first else { return false };
                if first.pitch != first.source.row_bytes {
                    let linear = &mut output[first.offset..first.offset + first.span];
                    if !source.copy_part(first.source, linear, first.pitch) { return false; }
                    continue;
                }
                let mut len = first.bytes();
                while let Some(Some(next)) = parts.next_if(|next| next.is_some_and(|next| {
                    next.pitch == next.source.row_bytes && next.source.offset == first.source.offset + len as u64
                        && next.offset == first.offset + len
                })) {
                    len += next.bytes();
                    joined += 1;
                }
                if !source.read_payload(first.source.offset, &mut output[first.offset..first.offset + len]) {
                    return false;
                }
            }
            if joined != 0 {
                converted::NATIVE_UPLOADS[1].fetch_add(joined, std::sync::atomic::Ordering::Relaxed);
            }
            true
        })
    }

    fn detile_parts(&self, tiled: &[u8], hash: Option<Digest>, revision: Option<crate::watch::PublishedRevision>) -> bool {
        let mut pending = self.pending_parts.lock().unwrap_or_else(|e| e.into_inner());
        self.dirty.store(true, std::sync::atomic::Ordering::Relaxed);
        // Levels on demand: which levels are the title's is judged here,
        // once, for what the staging buffer holds from now on. The step
        // that gives levels their memory goes by this answer.
        let held = if self.on_demand {
            use std::sync::atomic::Ordering::Relaxed;
            let judged = self.judgement();
            self.judged[0].store(judged[0], Relaxed);
            self.judged[1].store(judged[1], Relaxed);
            let held = self.held_levels(judged);
            self.detiled.store(held, Relaxed);
            held
        } else {
            u32::MAX
        };
        #[cfg(feature = "diagnostics")]
        if tiled.iter().all(|&b| b == 0) {
            tracing::debug!(
                memory = ?self.memory,
                desc = ?self.layout.desc,
                "a sampled texture's memory is all zero (not streamed yet, or a failed BCPack read)"
            );
        }
        let compile = compiled_detile();
        let mut compiled = 0;
        let mut compiled_ns = 0;
        // Only complete immutable snapshots can select an offline conversion.
        // Partial updates and streamed mip prefixes keep their existing path.
        let mut converted = if !self.on_demand && self.first == 0
            && victory_formats::pc_texture::supports_native_layout(&self.layout.desc)
            && tiled.len() as u64 == self.layout.size {
            converted::Rows::open(&self.layout.desc, self.source_format, tiled)
        } else { None };
        for (i, (footprint, &rows)) in self.geometry.footprints.iter().zip(&self.geometry.rows).enumerate() {
            pending[i] = true;
            let (mip, slice) = self.part(i);
            let f = footprint.Footprint;
            let pitch = f.RowPitch as usize;
            // The last row of the last subresource is not padded to its pitch
            // (VIctory 4fc9d70): to the end of the buffer at most, where a
            // block of the pool goes on with another texture's.
            let len = (pitch * rows as usize * f.Depth as usize)
                .min(self.bytes.saturating_sub(footprint.Offset) as usize);
            // SAFETY: the subresource's part of the mapped staging buffer.
            let linear = unsafe {
                std::slice::from_raw_parts_mut(self.data.add(footprint.Offset as usize), len)
            };
            if mip < 32 && held & (1 << mip) == 0 {
                // Not the title's: zeros, not what lies in that memory.
                linear.fill(0);
                continue;
            }
            if converted.as_mut().is_some_and(|rows| rows.copy(mip, slice, linear, pitch)) {
                continue;
            }
            let plan = match &self.layout {
                StagingLayout::Prepared(layout) if compile => layout.plan(),
                _ => None,
            };
            let result = if let Some(plan) = plan.filter(|plan| plan.has_mip(mip)) {
                let started = std::time::Instant::now();
                let result = plan.detile(tiled, mip, slice, linear, pitch, pitch * rows as usize);
                compiled += 1;
                compiled_ns += started.elapsed().as_nanos() as u64;
                result
            } else {
                self.layout.detile(tiled, mip, slice, linear, pitch, pitch * rows as usize)
            };
            if let Err(e) = result {
                tracing::warn!(?e, mip, slice, "texture not detiled");
                return false;
            }
        }
        if let Some(Fingerprint::Uploading(upload)) = &self.upload_evidence {
            if let Some(revision) = revision {
                upload.record_revision(revision);
            } else {
                upload.record_digest(hash.unwrap_or_else(|| digest(tiled)));
            }
        }
        if compiled > 0 {
            use std::sync::atomic::Ordering::Relaxed;
            COMPILED_DETILE[0].fetch_add(compiled, Relaxed);
            COMPILED_DETILE[1].fetch_add(compiled_ns, Relaxed);
        }
        true
    }
}

fn take_stream_prepared(resource: This, copy: &crate::resource::HostTexture) -> Option<Arc<Staging>> {
    if !stream_prepare_enabled() { return None; }
    let staging = {
        let mut cache = STAGING.try_lock().ok()?;
        let entries = &mut cache.as_mut()?.entries;
        let std::collections::hash_map::Entry::Occupied(entry) = entries.entry(resource as usize) else { return None };
        let prepared = entry.get();
        if prepared.serial != copy.serial || prepared.first != 0
            || !prepared.stream_prepared.as_ref().is_some_and(StreamPrepared::pending)
            || Arc::strong_count(prepared) != 1
        {
            return None;
        }
        entry.remove()
    };
    staging.adopt_stream_preparation();
    Some(staging)
}

/// Lets go of a title texture's staging buffer (lists that recorded an
/// upload from it hold it until they have run); the next upload makes one
/// anew.
pub(crate) fn unstage(resource: This) {
    let retired = {
        let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        cache.as_mut().and_then(|cache| {
            cache.building.remove(&(resource as usize));
            cache.entries.remove(&(resource as usize))
        })
    };
    drop(retired);
}

/// Evidence for the exact source span of the staged upload.
pub(crate) fn staged_evidence(resource: This) -> Option<(u64, u64, Fingerprint)> {
    let map = STAGING.lock().unwrap_or_else(|e| e.into_inner());
    map.as_ref()?.entries.get(&(resource as usize))?.upload_evidence()
}

impl Staging {
    fn upload_evidence(&self) -> Option<(u64, u64, Fingerprint)> {
        Some((self.memory as u64, self.read as u64, self.upload_evidence.clone()?))
    }
}

#[derive(Debug, Default)]
pub(crate) struct UploadSample(std::sync::atomic::AtomicU64, Mutex<Option<UploadProof>>);

#[derive(Clone, Debug)]
enum UploadProof {
    Whole(crate::watch::PublishedRevision),
    Array(Arc<NativeArrayRevision>),
}

impl PartialEq for UploadSample {
    fn eq(&self, other: &Self) -> bool {
        std::ptr::eq(self, other)
    }
}

impl Eq for UploadSample {}

impl UploadSample {
    const ABANDONED: u64 = 2; // completed byte-digest samples are always odd
    const GUARDED: u64 = 4;

    fn abandon(&self) {
        use std::sync::atomic::Ordering::{Relaxed, Release};
        let _ = self.0.compare_exchange(0, Self::ABANDONED, Release, Relaxed);
    }

    fn record_digest(&self, digest: Digest) {
        use std::sync::atomic::Ordering::{Acquire, Release};
        if self.0.load(Acquire) == Self::GUARDED {
            *self.1.lock().unwrap_or_else(|e| e.into_inner()) = None;
        }
        self.0.store(digest.fingerprint(), Release);
    }

    fn record_revision(&self, revision: crate::watch::PublishedRevision) {
        self.record_proof(UploadProof::Whole(revision));
    }

    fn record_array(&self, revision: Arc<NativeArrayRevision>) {
        self.record_proof(UploadProof::Array(revision));
    }

    fn record_proof(&self, proof: UploadProof) {
        *self.1.lock().unwrap_or_else(|e| e.into_inner()) = Some(proof);
        self.0.store(Self::GUARDED, std::sync::atomic::Ordering::Release);
    }

    fn proof(&self) -> Option<UploadProof> {
        if self.0.load(std::sync::atomic::Ordering::Acquire) != Self::GUARDED { return None; }
        self.1.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn get(&self) -> Option<u64> {
        let print = self.0.load(std::sync::atomic::Ordering::Acquire);
        (print & 1 != 0).then_some(print)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum SampleRevision {
    Guarded(crate::watch::PublishedRevision),
    Sparse(crate::watch::PublishedRevision),
    Private(crate::watch::PrivateRevision),
}

/// Evidence carried from a texture upload to the next queue check.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum Fingerprint {
    Revision(SampleRevision),
    Array(Arc<NativeArrayRevision>),
    Sample(u64),
    Uploading(Arc<UploadSample>),
}

impl Fingerprint {
    /// Take the revision before the upload reads bytes. A later write makes
    /// this evidence stale even if the upload was queued but has not run yet.
    pub(crate) fn revision(at: u64, len: u64) -> Option<Self> {
        let (start, bytes) = (at as usize, len as usize);
        crate::watch::published_revision(start, bytes).map(SampleRevision::Guarded)
            .or_else(|| crate::watch::private_revision(start, bytes).map(SampleRevision::Private))
            .or_else(|| crate::watch::sparse_revision(start, bytes).map(SampleRevision::Sparse))
            .map(Self::Revision)
    }

    #[cfg(test)]
    pub(crate) fn sample_bytes(at: u64, len: u64) -> Self {
        Self::Sample(fingerprint(at, len))
    }

    #[cfg(test)]
    pub(crate) fn sample_snapshot(bytes: &[u8]) -> Self {
        Self::Sample(digest(bytes).fingerprint())
    }

    /// Private write watch must be asked to observe CPU stores; untracked
    /// bytes have no write notification. Guarded/sparse views are woken by
    /// their write and remap producers instead.
    pub(crate) fn needs_write_poll(&self) -> bool {
        match self {
            Self::Revision(SampleRevision::Guarded(_) | SampleRevision::Sparse(_)) | Self::Array(_) => false,
            Self::Revision(SampleRevision::Private(_)) | Self::Sample(_) | Self::Uploading(_) => true,
        }
    }

    pub(crate) fn waiting_for_upload(&self) -> bool {
        matches!(self, Self::Uploading(upload) if upload.0.load(std::sync::atomic::Ordering::Acquire) == 0)
    }

    pub(crate) fn recheck(&self, at: u64, len: u64) -> Option<Self> {
        let (start, bytes) = (at as usize, len as usize);
        let before = match self {
            Self::Revision(SampleRevision::Private(before)) => {
                return (crate::watch::private_revision(start, bytes) == Some(*before)).then(|| self.clone());
            }
            Self::Revision(SampleRevision::Guarded(before)) => {
                return (crate::watch::published_revision(start, bytes) == Some(*before)).then(|| self.clone());
            }
            Self::Revision(SampleRevision::Sparse(before)) => {
                return (crate::watch::sparse_revision(start, bytes) == Some(*before)).then(|| self.clone());
            }
            Self::Array(before) => {
                return (before.covers(start, bytes) && before.current()).then(|| self.clone());
            }
            Self::Uploading(upload) => {
                match upload.proof() {
                    Some(UploadProof::Whole(before)) => {
                        return (crate::watch::published_revision(start, bytes) == Some(before))
                            .then_some(Self::Revision(SampleRevision::Guarded(before)));
                    }
                    Some(UploadProof::Array(before)) => {
                        return (before.covers(start, bytes) && before.current()).then_some(Self::Array(before));
                    }
                    None => upload.get()?,
                }
            }
            Self::Sample(before) => *before,
        };
        // Take the proof before comparing to the upload's actual bytes.
        // If the read matches, subsequent rechecks can use this revision.
        let revision = Self::revision(at, len).or_else(|| {
            // One-shot indexed uploads can finish before any buffer or
            // staged texture has guarded their backing. Establish the same
            // alias-aware guards here instead of hashing them every frame.
            // Unknown backing still has no proof and keeps the byte check.
            crate::watch::writes(start, start.checked_add(bytes)?, true)?;
            Self::revision(at, len)
        });
        (fingerprint(at, len) == before)
            .then(|| revision.unwrap_or(Self::Sample(before)))
    }

    #[cfg(test)]
    pub(crate) fn capture(at: u64, len: u64) -> Self {
        Self::revision(at, len).unwrap_or_else(|| Self::sample_bytes(at, len))
    }

    #[cfg(test)]
    pub(crate) fn sample(sample: u64) -> Self {
        Self::Sample(sample)
    }
}

/// A fallback fingerprint of all title bytes `[at, at + len)`, never 0.
/// Backing without a write producer may change anywhere, including within
/// a mip. Read through the kernel in bounded chunks; holes count as zeros.
/// Tracked uploads/rechecks use revisions instead of reading these bytes.
pub(crate) fn fingerprint(at: u64, len: u64) -> u64 {
    thread_local! {
        static READ: std::cell::RefCell<Box<[u8]>> = std::cell::RefCell::new(vec![0; FINGERPRINT_CHUNK].into_boxed_slice());
    }
    READ.with(|read| {
        let mut read = read.borrow_mut();
        let mut state = DigestState::new();
        let len = len as usize;
        let mut from = 0;
        loop {
            let bytes = (len - from).min(FINGERPRINT_CHUNK);
            let buffer = &mut read[..bytes];
            buffer.fill(0);
            crate::host::copy_mapped(buffer.as_mut_ptr(), (at as usize + from) as *const u8, bytes, false);
            let (blocks, rest) = buffer.as_chunks::<64>();
            state.blocks(blocks);
            from += bytes;
            if from == len {
                return state.finish(rest, len).fingerprint();
            }
        }
    })
}

const FINGERPRINT_CHUNK: usize = 64 << 10;

/// Whether a title texture has a staging buffer: a list recorded its
/// upload, and the lists that sample it check it at submission.
/// For the frame listing: whether a list has uploaded `resource`'s staging
/// buffer, and whether it was detiled since. None: it has none.
#[cfg(feature = "diagnostics")]
pub(crate) fn staged_state(resource: This) -> Option<(bool, bool)> {
    use std::sync::atomic::Ordering::Relaxed;
    let map = STAGING.lock().unwrap_or_else(|e| e.into_inner());
    let staging = map.as_ref()?.entries.get(&(resource as usize))?;
    Some((staging.uploaded.load(Relaxed), staging.dirty.load(Relaxed)))
}

/// Whether the levels from `first` on of `resource`'s host copy were filled
/// from the bytes title memory holds now: an upload would bring nothing new.
/// (Of 787 repeated uploads of a frame that streams 398 were equal in every
/// byte, and a texture uploaded again costs a staging buffer, a detiling and
/// a copy more than this look.) `VICTORY_TEXTURE_SAME=0`: not asked.
pub(crate) fn unchanged(resource: This, first: u32) -> bool {
    unchanged_snapshot(resource, first, |_, _, _| ()).is_some()
}

pub(crate) enum HeldObservation {
    Revision(crate::watch::PublishedRevision),
    Array(Arc<NativeArrayRevision>),
    Digest(Digest),
}

impl HeldObservation {
    pub(crate) fn fingerprint(self) -> Fingerprint {
        match self {
            Self::Revision(revision) => Fingerprint::Revision(SampleRevision::Guarded(revision)),
            Self::Array(revision) => Fingerprint::Array(revision),
            Self::Digest(digest) => Fingerprint::Sample(digest.fingerprint()),
        }
    }
}

/// Runs `snapshot` on the proof that the existing host copy is current.
pub(crate) fn unchanged_snapshot<T>(
    resource: This, first: u32, snapshot: impl FnOnce(u64, u64, HeldObservation) -> T,
) -> Option<T> {
    let copy = crate::resource::made_copy(resource)?;
    unchanged_snapshot_copy(resource, first, &copy, snapshot)
}

/// Checks the contents of the retained copy that the caller will publish.
pub(crate) fn unchanged_snapshot_copy<T>(
    resource: This, first: u32, copy: &crate::resource::HostTexture,
    snapshot: impl FnOnce(u64, u64, HeldObservation) -> T,
) -> Option<T> {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if !*ON.get_or_init(|| std::env::var_os("VICTORY_TEXTURE_SAME").is_none_or(|v| v != "0")) {
        return None;
    }
    let held = copy.holds.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
    let (memory, desc) = crate::resource::texture_memory(resource)?;
    let layout = crate::resource::texture_layout(&desc)?;
    let first = staging_first_mip(&layout, copy, first);
    let layout = &layout.planes[0].layout;
    if held.first > first.max(copy.base) {
        return None;
    }
    let size = layout.bytes_from(held.first) as usize;
    if let Some(array) = held.array {
        return (array.covers(memory as usize, size) && array.current())
            .then(|| snapshot(memory as u64, size as u64, HeldObservation::Array(array)));
    }
    if let Some(revision) = held.guarded {
        return (crate::watch::published_revision(memory as usize, size) == Some(revision))
            .then(|| snapshot(memory as u64, size as u64, HeldObservation::Revision(revision)));
    }
    // Digest comparison remains available for backing that never supplied
    // a complete producer proof.
    let hash = held.hash?;
    (digest_there(memory, size)? == hash)
        .then(|| snapshot(memory as u64, size as u64, HeldObservation::Digest(hash)))
}

pub(crate) fn is_staged(resource: This) -> bool {
    let map = STAGING.lock().unwrap_or_else(|e| e.into_inner());
    map.as_ref().is_some_and(|map| map.entries.contains_key(&(resource as usize)))
}

/// The bytes of a title texture's memory, and whether all of it is mapped,
/// if the texture has been staged for upload.
/// (Whether it is mapped is asked only if `ask`; else it counts as mapped.)
/// Only of a texture at an address the title mapped
/// ([`crate::resource::at_title_address`]): the memory of any other is all
/// there while it lives. The pass over textures picked by index asked it of
/// every texture object it took, 20,000-57,000 every 5 seconds, most of them
/// read through tables (a question per 256 pages: 18-111 us for 1-16 MB,
/// milliseconds when the pages had left the working set, and each such page
/// read back into it), for 66 found not all there in a whole run
/// (coolfox-20261126-223059); the pass's unattributed time went with their
/// count, 13 us each. Of one at a title address, the runtime's views of
/// physical pages answer where they cover the memory ([`all_there`]: one
/// look, under a microsecond), as they do for placed textures
/// ([`mapped_bytes`]). `VICTORY_STAGED_ASK_ALL=1`: Windows is asked of every
/// texture, as before.
pub(crate) fn staged(resource: This, ask: bool) -> Option<(u64, bool)> {
    static ALL: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    let s = {
        let map = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        map.as_ref()?.entries.get(&(resource as usize))?.clone()
    };
    let whole = !ask
        || if *ALL.get_or_init(|| std::env::var_os("VICTORY_STAGED_ASK_ALL").is_some_and(|v| v == "1")) {
            committed(s.memory, s.read)
        } else {
            !crate::resource::at_title_address(resource) || all_there(s.memory, s.read)
        };
    Some((s.read as u64, whole))
}

/// Whether all of `[at, at + len)` is mapped: by the runtime's views of
/// physical pages where any lies there (as [`mapped_bytes`] asks), else by
/// asking Windows ([`committed`]).
fn all_there(at: *const u8, len: usize) -> bool {
    match by_views().then(|| crate::inplace::shown_bytes(at as usize, len)).flatten() {
        Some(there) => there >= len as u64,
        None => committed(at, len),
    }
}

/// Whether how much of title memory is mapped is asked of the runtime's
/// views of physical pages first (`VICTORY_MAPPED_BY_VIEWS=0`: of Windows).
fn by_views() -> bool {
    static BY_VIEWS: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *BY_VIEWS.get_or_init(|| std::env::var_os("VICTORY_MAPPED_BY_VIEWS").is_none_or(|v| v != "0"))
}

/// Whether `[at, at + len)` is committed memory (streamed textures may be
/// unmapped until their pages arrive).
pub(crate) fn committed(at: *const u8, len: usize) -> bool {
    let runs = crate::watch::soft().map(|_| crate::watch::soft_runs(at as usize, len));
    committed_with_runs(at, len, runs.as_deref())
}

/// With the soft view runs already observed under the caller's mapping lease.
fn committed_with_runs(at: *const u8, len: usize, soft_runs: Option<&[(usize, usize)]>) -> bool {
    if let Some(runs) = soft_runs {
        // Views the runtime keeps in its books alone (`VICTORY_SOFT_VIEWS`)
        // are committed as far as the title goes, and stay as they are;
        // Windows is asked about what lies between them.
        return committed_between(at, len, runs.iter().copied());
    }
    // Memory the runtime mapped lazily is committed as far as the title
    // goes: made real before Windows is asked.
    crate::watch::materialize(at as usize, len);
    native_committed(at, len)
}

/// Only native gaps need a readable-memory proof. The borrowed soft
/// backing and the legacy run query both describe these same gaps.
fn committed_between(at: *const u8, len: usize, runs: impl Iterator<Item = (usize, usize)>) -> bool {
    let (mut from, end) = (at as usize, at as usize + len);
    for (run, bytes) in runs {
        if run > from && !native_committed(from as *const u8, run - from) {
            return false;
        }
        from = run + bytes;
    }
    from >= end || native_committed(from as *const u8, end - from)
}

/// [`committed`], of memory the host has mapped or has not.
pub(crate) fn native_committed(at: *const u8, len: usize) -> bool {
    if by_query() {
        return committed_by_query(at, len);
    }
    if len == 0 {
        return true;
    }
    let (there, of) = readable(at as usize, len, true);
    there == of
}

/// Whether the two questions above and below are put to `VirtualQuery`, as
/// they were (`VICTORY_COMMITTED_QUERY=1`). `VirtualQuery` answers with the
/// length of the run of pages in the same state, which it finds by walking
/// the page tables to the run's end: 8.8 ms for one question in the title's
/// 1.1 GB block (round 6). The pass over the heap's views asks three or
/// more of them for every texture slot that is due, 3,000 slots a frame
/// when the card has no room (run 75): that pass then ran 208-264 ms, and
/// while it ran the submitting thread's write-watch askings waited behind
/// the walks (run 76: 8-22 askings a frame of 6-21 ms each, 46-172 ms).
fn by_query() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_COMMITTED_QUERY").is_some_and(|v| v == "1"))
}

/// Of the kernel's pages that hold `[at, at + len)` (`len > 0`): how many
/// can be read, and how many there are; with `all`, it stops at the first
/// that cannot. One question to the kernel for up to 256 pages at once
/// (`QueryWorkingSetEx`: the state of each page asked about, no walk); a
/// page not in the working set may still be there (never touched, or
/// trimmed), and a one-byte read through the kernel says.
/// A page that is committed and may not be read counts as not there, which
/// is what the callers ask for: they read or write the memory next.
fn readable(at: usize, len: usize, all: bool) -> (usize, usize) {
    use windows_sys::Win32::System::ProcessStatus::{K32QueryWorkingSetEx, PSAPI_WORKING_SET_EX_INFORMATION};
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    const KERNEL_PAGE: usize = 4096;
    let (first, last) = (at / KERNEL_PAGE, at.saturating_add(len - 1) / KERNEL_PAGE);
    let of = last - first + 1;
    let mut there = 0;
    // SAFETY: plain data.
    let mut info: [PSAPI_WORKING_SET_EX_INFORMATION; 256] = unsafe { std::mem::zeroed() };
    let mut page = first;
    while page <= last {
        let n = (last - page + 1).min(info.len());
        for (i, entry) in info[..n].iter_mut().enumerate() {
            entry.VirtualAddress = ((page + i) * KERNEL_PAGE) as *mut _;
        }
        // SAFETY: `n` entries of the size given; our own process.
        let asked = unsafe {
            K32QueryWorkingSetEx(
                GetCurrentProcess(),
                info.as_mut_ptr().cast(),
                (n * size_of::<PSAPI_WORKING_SET_EX_INFORMATION>()) as u32,
            )
        } != 0;
        for (i, entry) in info[..n].iter().enumerate() {
            // Bit 0 of the answer: the page is in the working set.
            // SAFETY: plain data the query filled in.
            let valid = asked && unsafe { entry.VirtualAttributes.Flags } & 1 != 0;
            let mut byte = [0u8];
            if valid || crate::host::read_into(((page + i) * KERNEL_PAGE) as *const u8, &mut byte) {
                there += 1;
            } else if all {
                return (there, of);
            }
        }
        page += n;
    }
    (there, of)
}

fn committed_by_query(at: *const u8, len: usize) -> bool {
    use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEMORY_BASIC_INFORMATION, PAGE_GUARD, PAGE_NOACCESS, VirtualQuery};
    let mut p = at as usize;
    let end = p + len;
    while p < end {
        // SAFETY: plain data filled in by the query.
        let mut info: MEMORY_BASIC_INFORMATION = unsafe { std::mem::zeroed() };
        // SAFETY: a valid out pointer of the right size.
        let n = unsafe { VirtualQuery(p as *const _, &mut info, size_of_val(&info)) };
        if n == 0 || info.State != MEM_COMMIT || info.Protect & (PAGE_GUARD | PAGE_NOACCESS) != 0 {
            return false;
        }
        p = info.BaseAddress as usize + info.RegionSize;
    }
    true
}

/// How many bytes of `[at, at + len)` are committed memory: all of a
/// texture that is there, some of one streaming in (its smaller mips lie
/// at the start of its memory, and their pages are mapped first), none of
/// one not there. With neither the first nor the last page committed the
/// answer is none without a look at the pages between (two queries for the
/// slots whose texture is away, which are asked again and again).
pub(crate) fn mapped_bytes(at: *const u8, len: usize) -> u64 {
    use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEMORY_BASIC_INFORMATION, VirtualQuery};
    if len == 0 {
        return 0;
    }
    let start = at as usize;
    let end = start.saturating_add(len);
    // Streamed textures lie in views of physical pages, of which the runtime
    // knows which are there: one look, where the host was asked for every
    // 64 KiB of the texture (and once more for each that is not there).
    // `VICTORY_MAPPED_BY_VIEWS=0`: the host is asked, as before.
    if by_views()
        && let Some(there) = crate::inplace::shown_bytes(start, len)
    {
        return there;
    }
    if !committed(at, 1) && !committed((end - 1) as *const u8, 1) {
        return 0;
    }
    if !by_query() {
        static BY_PAGE: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        if *BY_PAGE.get_or_init(|| std::env::var_os("VICTORY_MAPPED_BY_PAGE").is_some_and(|v| v == "1")) {
            // By page, without the walk: whole pages, cut to the range.
            let (there, _) = readable(start, len, false);
            return (there as u64 * 4096).min(len as u64);
        }
        // By 64 KiB block, one page asked of each: the title's memory is
        // mapped in blocks of that size (the console's page), and the
        // answer is a measure of how much of a texture has arrived, not a
        // promise that every byte can be read (the upload reads through the
        // kernel). By page, a texture half there cost a failed kernel read
        // for each of its missing pages, every frame it stayed due: 1,663
        // textures "uploaded in part" kept the pass over the heap's views at
        // 90-160 ms a frame (run 81). `VICTORY_MAPPED_BY_PAGE=1`: by page.
        const BLOCK: usize = 64 << 10;
        let mut there = 0u64;
        let mut block = start & !(BLOCK - 1);
        while block < end {
            let (lo, hi) = (block.max(start), block.saturating_add(BLOCK).min(end));
            if readable(lo, 1, true).0 == 1 {
                there += (hi - lo) as u64;
            }
            block = block.saturating_add(BLOCK);
        }
        return there;
    }
    let (mut p, mut there) = (start, 0u64);
    while p < end {
        // SAFETY: plain data filled in by the query.
        let mut info: MEMORY_BASIC_INFORMATION = unsafe { std::mem::zeroed() };
        // SAFETY: a valid out pointer of the right size.
        let n = unsafe { VirtualQuery(p as *const _, &mut info, size_of_val(&info)) };
        let next = (info.BaseAddress as usize).saturating_add(info.RegionSize).min(end);
        if n == 0 || next <= p {
            break;
        }
        if info.State == MEM_COMMIT {
            there += (next - p) as u64;
        }
        p = next;
    }
    there
}

/// The staging state of a title texture, made on first use.
fn staging(resource: This, copy: &crate::resource::HostTexture, first: u32) -> Option<Arc<Staging>> {
    let key = resource as usize;
    let matches = |s: &&Arc<Staging>| s.first <= first.max(copy.base) && s.serial == copy.serial;
    {
        let cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(s) = cache.as_ref().and_then(|cache| cache.entries.get(&key)).filter(matches) {
            s.adopt_stream_preparation();
            return Some(s.clone());
        }
    }
    // Serialize creation only for this copy. Retirement can cancel its claim
    // without waiting for D3D allocation or for a list retaining the old copy.
    let _creation = copy.staging_creation.lock().unwrap_or_else(|e| e.into_inner());
    {
        let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        let cache = cache.get_or_insert_with(StagingCache::default);
        if let Some(s) = cache.entries.get(&key).filter(matches) {
            s.adopt_stream_preparation();
            return Some(s.clone());
        }
        let serial = cache.building.entry(key).or_insert(copy.serial);
        *serial = (*serial).max(copy.serial);
    }

    let staging = make_staging(resource, copy, first, crate::pool::StagingInit::Clear);
    let published = crate::resource::with_current_copy(resource, copy, || {
        let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        let cache = cache.as_mut().unwrap();
        if cache.building.get(&key) != Some(&copy.serial) {
            return None;
        }
        cache.building.remove(&key);
        staging.as_ref().and_then(|s| cache.entries.insert(key, s.clone()))
    });
    if published.is_none() {
        let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        let cache = cache.as_mut().unwrap();
        if cache.building.get(&key) == Some(&copy.serial) {
            cache.building.remove(&key);
        }
    }
    drop(published);
    staging
}

const STREAM_PREPARED_LIMIT: u64 = 32 << 20;
static STREAM_PREPARED: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

struct StreamPrepared(std::sync::atomic::AtomicU64);

impl StreamPrepared {
    fn pending(&self) -> bool {
        self.0.load(std::sync::atomic::Ordering::Relaxed) != 0
    }

    fn release(&self) -> u64 {
        use std::sync::atomic::Ordering::Relaxed;
        let bytes = self.0.swap(0, Relaxed);
        if bytes != 0 { STREAM_PREPARED.fetch_sub(bytes, Relaxed); }
        bytes
    }
}

impl Drop for StreamPrepared {
    fn drop(&mut self) {
        self.release();
    }
}

impl Staging {
    fn adopt_stream_preparation(&self) {
        if let Some(prepared) = &self.stream_prepared && prepared.pending() {
            crate::streaming::native_adopted(prepared.release());
        }
    }
}

pub(crate) fn stream_prepare_enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| crate::streaming::stream_uploads_on()
        && crate::switch::on("VICTORY_STREAM_PREPARE_NATIVE_TEXTURES") && converted::configured())
}

pub(crate) fn prepare_created(resource: usize, serial: u64, start: u64, end: u64) -> u64 {
    let resource = resource as This;
    let Some(copy) = crate::resource::made_copy(resource).filter(|copy| copy.serial == serial) else { return 0; };
    prefill_streamed(resource, &copy, start, start, end).unwrap_or(0)
}

pub(crate) fn prepare_streamed(arrival: crate::streaming::Arrival, coverage: crate::streaming::Arrival) -> u64 {
    if !stream_prepare_enabled() {
        return 0;
    }
    let start = coverage.start.max(arrival.start.saturating_sub(64 << 20));
    let mut prepared = 0;
    let mut accepted = 0;
    for (at, _, key) in crate::resource::streamed_placed_candidates(start, arrival.end) {
        if at < coverage.start { continue; }
        let resource = key as This;
        let Some(copy) = crate::resource::made_copy(resource) else { continue };
        if let Some(bytes) = prefill_streamed(resource, &copy, at, arrival.start, coverage.end) {
            prepared += bytes;
            accepted += 1;
            if accepted == 2 { break; }
        }
    }
    prepared
}

fn prefill_streamed(resource: This, copy: &crate::resource::HostTexture, at: u64, arrived: u64, covered: u64) -> Option<u64> {
    use std::sync::atomic::Ordering::Relaxed;
    let key = resource as usize;
    if copy.tiled.is_some() || copy.flags() & 0x7 != 0 || host_wrote(key) {
        return None;
    }
    let (memory, desc) = crate::resource::texture_memory(resource)?;
    if memory as u64 != at { return None; }
    let layout = crate::resource::texture_layout(&desc)?;
    let allow_hashed = guarded_staging_layout(copy, &layout);
    let lazy_refresh = copy.base == 0 && (allow_hashed || lazy_native_staging())
        && copy.holds.lock().unwrap_or_else(|e| e.into_inner())
            .as_ref().is_some_and(|held| held.first == 0 && (allow_hashed || held.hash.is_none()) && held.guarded.is_some());
    if !lazy_refresh && !crate::pool::fresh(&copy.texture) { return None; }
    let [plane] = layout.planes.as_slice() else { return None };
    let layout = &plane.layout;
    if layout.desc.swizzle.xor() { return None; }
    let mips = copy.base + u32::from(copy.upload_desc().MipLevels);
    // The small levels occupy a prefix of the title allocation. Pick the
    // widest exact upload that this arrival can supply. A deferred refresh
    // of a populated full texture still needs every level.
    let mut levels = if lazy_refresh { 0..1 } else { copy.base..mips };
    let (first, size) = levels.find_map(|level| {
        let first = crate::resource::read_from(layout, level).max(copy.base).min(mips - 1);
        let size = layout.bytes_from(first);
        let end = at.checked_add(size)?;
        (arrived < end && end <= covered).then_some((first, size))
    })?;
    let unclaimed = |current: &Arc<Staging>| {
        current.serial == copy.serial && current.first >= first
            && current.stream_prepared.as_ref().is_some_and(StreamPrepared::pending)
            && Arc::strong_count(current) == 1
    };
    {
        let cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        let current = cache.as_ref().and_then(|cache| cache.entries.get(&key));
        if current.is_some_and(|current| !unclaimed(current))
            || STREAM_PREPARED.load(Relaxed) >= STREAM_PREPARED_LIMIT
                && current.is_none_or(|current| current.first != first)
        {
            return None;
        }
    }
    let (mut rows, revision) = converted::Rows::from_source(
        &layout.desc, desc.format(), memory as usize, layout.size as usize, size as usize,
    )?;
    let stale_same_range = |current: &Staging| {
        current.first == first && current.read as u64 == size
            && matches!(&current.upload_evidence, Some(Fingerprint::Revision(SampleRevision::Guarded(old))) if *old != revision)
    };
    let retired = {
        let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(cache) = cache.as_mut() && let Some(current) = cache.entries.get(&key) {
            if !unclaimed(current) { return None; }
            if current.first == first {
                if !stale_same_range(current) { return None; }
                cache.entries.remove(&key)
            } else { None }
        } else { None }
    };
    // The superseded preparation has no consumer. Return its pool piece and
    // reservation before making another preparation for the same bytes.
    drop(retired);
    let bytes = copy.upload_layout(host()?, first - copy.base).bytes;
    STREAM_PREPARED.fetch_update(Relaxed, Relaxed, |used| {
        (bytes <= STREAM_PREPARED_LIMIT - used).then_some(used + bytes)
    }).ok()?;
    let reserved = StreamPrepared(std::sync::atomic::AtomicU64::new(bytes));
    // Fill an unpublished allocation. The normal path can still win while
    // the worker reads DDS rows, and it never waits for the worker's I/O.
    let picking = PICKING.replace(Some(u64::MAX));
    let staging = make_staging(resource, copy, first, crate::pool::StagingInit::PrefillExisting);
    PICKING.set(picking);
    let mut staging = staging?;
    if staging.first != first || staging.read as u64 != size { return None; }
    let unpublished = Arc::get_mut(&mut staging).unwrap();
    unpublished.stream_prepared = Some(reserved);
    unpublished.upload_evidence = Some(Fingerprint::Revision(SampleRevision::Guarded(revision)));
    // SAFETY: this staging allocation is private until every row has been
    // read. If a read is short, drop the allocation without publishing it.
    let output = unsafe { std::slice::from_raw_parts_mut(staging.data, staging.bytes as usize) };
    if !staging.read_converted_rows(&mut rows, output)
        || crate::watch::published_revision(memory as usize, size as usize) != Some(revision)
    {
        return None;
    }
    {
        let mut last = staging.last.lock().unwrap_or_else(|e| e.into_inner());
        last.refreshed = true;
        last.guarded = Some(GuardedSnapshot::Whole(revision));
    }
    let _creation = copy.staging_creation.try_lock().ok()?;
    let prior = crate::resource::with_current_copy(resource, copy, || {
        let mut cache = STAGING.lock().unwrap_or_else(|e| e.into_inner());
        let cache = cache.get_or_insert_with(StagingCache::default);
        if cache.entries.get(&key).is_some_and(|current| !unclaimed(current) || current.first == first) {
            return None;
        }
        Some(cache.entries.insert(key, staging))
    }).flatten()?;
    drop(prior);
    Some(bytes)
}

fn make_staging(
    resource: This, copy: &crate::resource::HostTexture, first: u32, init: crate::pool::StagingInit,
) -> Option<Arc<Staging>> {
    let on_demand = copy.tiled.is_some();
    let (memory, desc) = crate::resource::texture_memory(resource)?;
    let Some(texture_layout) = crate::resource::texture_layout(&desc)
    else {
        once!(
            ?desc,
            "texture contents without a console layout not uploaded"
        );
        return None;
    };
    let guarded_deferred = guarded_staging_layout(copy, &texture_layout);
    let layout = &texture_layout.planes[0].layout;
    if layout.desc.swizzle.xor() {
        once!(?desc, "texture contents in an XOR mode not uploaded");
        return None;
    }
    let host = host()?;
    let d = copy.upload_desc();
    let level0 = copy.base;
    let mips = level0 + u32::from(d.MipLevels);
    let first = staging_first_mip(&texture_layout, copy, first).max(level0).min(mips - 1);
    let read = layout.bytes_from(first) as usize;
    let upload_evidence = TRACK_PICKED_UPLOAD.get().then(|| {
        let may_read_array_slices = first != 0 && layout.slices > 1 && !on_demand && converted::configured();
        (!may_read_array_slices).then(|| Fingerprint::revision(memory as u64, read as u64)).flatten()
            .unwrap_or_else(|| Fingerprint::Uploading(Arc::new(UploadSample::default())))
    });
    let geometry = copy.upload_layout(host, first - level0);
    let total = geometry.bytes;
    let (piece, buffer, base, data) = match crate::pool::staging(host, total, init) {
        Some((piece, buffer, base, data)) => (Some(piece), buffer, base, data),
        None if matches!(init, crate::pool::StagingInit::PrefillExisting) => return None,
        None => {
            let speculative = PICKING.get().is_some() && !BAKING.get();
            if crate::residency::upload_refused()
                || (speculative && !crate::residency::allow_staging_growth(false))
            {
                crate::residency::note_staging_deferred();
                return None;
            }
            let (buffer, data) = host.upload_buffer(total)?;
            crate::host::name(&buffer, || {
                format!(
                    "staging of {resource:?} {}x{}x{} f{}",
                    d.Width, d.Height, d.DepthOrArraySize, d.Format.0
                )
            });
            (None, buffer, 0, data)
        }
    };
    tracing::debug!(?desc, total, "texture contents uploaded from title memory");
    STAGED[0].fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    STAGED[1].fetch_add(total, std::sync::atomic::Ordering::Relaxed);
    let compile = compiled_detile();
    #[cfg(feature = "diagnostics")]
    let compile = compile || crate::ab::bit("VICTORY_COMPILED_DETILE").is_some();
    let layout = if compile && layout.desc.swizzle != victory_formats::texture::Swizzle::LINEAR {
        StagingLayout::Prepared(copy.prepared_layout(layout))
    } else {
        StagingLayout::Original(layout.clone())
    };
    Some(Arc::new(Staging {
        buffer,
        base,
        _piece: piece,
        #[cfg(feature = "diagnostics")]
        size: total,
        data,
        pending_parts: Mutex::new(vec![true; geometry.footprints.len()]),
        geometry,
        layout,
        source_format: desc.format(),
        stream_prepared: None,
        guarded_deferred: guarded_deferred && first == 0 && level0 == 0 && !on_demand
            && !BAKING.get() && crate::resource::at_title_address(resource),
        mips,
        first,
        level0,
        read,
        serial: copy.serial,
        resource_key: resource as usize,
        holds: copy.holds.clone(),
        upload_evidence,
        once: std::sync::atomic::AtomicBool::new(once() && !on_demand && PICKING.get().is_some()),
        bytes: total,
        memory,
        last: Mutex::default(),
        dirty: std::sync::atomic::AtomicBool::new(true),
        uploaded: std::sync::atomic::AtomicBool::new(false),
        used: std::sync::atomic::AtomicU64::new(crate::host::moment()),
        expected: std::sync::atomic::AtomicU64::new(0),
        on_demand,
        detiled: std::sync::atomic::AtomicU32::new(0),
        judged: [const { std::sync::atomic::AtomicU64::new(0) }; 2],
        waiting: std::sync::atomic::AtomicU64::new(0),
        exact: std::sync::atomic::AtomicBool::new(BAKING.get()),
    }))
}

fn staging_first_mip(texture: &victory_formats::texture::Texture, copy: &crate::resource::HostTexture, first: u32) -> u32 {
    let layout = &texture.planes[0].layout;
    if first != 0 && texture.planes.len() == 1 && copy.tiled.is_none()
        && layout.slices > 1 && layout.desc.samples == 1
        && layout.desc.dimension == victory_formats::texture::Dimension::Tex2d
        && crate::resource::array_mip_staging()
    {
        first
    } else {
        crate::resource::read_from(layout, first)
    }
}

#[cfg(test)]
mod title_memory_tests {
    #[test]
    fn prepared_layout_is_lazy_reused_and_detiles_new_payloads_without_rebuilding() {
        use std::sync::Arc;
        use victory_formats::texture::{Desc, Dimension, Layout, Swizzle, DetilePlan};
        let layout = Layout::new(&Desc { dimension: Dimension::Tex2d, width: 31, height: 17,
            depth: 2, mips: 5, element_bytes: 16, block: 4, samples: 1, swizzle: Swizzle::SW_64KB_D }).unwrap();
        let prepared = Arc::new(super::PreparedLayout::new(layout.clone()));
        let retained = prepared.clone();
        assert!(prepared.compiled.get().is_none(), "native-row consumers need not compile a detile plan");
        let plan = prepared.plan().unwrap();
        assert!(plan.metadata_bytes() <= DetilePlan::metadata_bound(&layout));
        for seed in [7usize, 29] {
            let tiled: Vec<u8> = (0..layout.size as usize).map(|i| (i * 73 + i / 251 + seed) as u8).collect();
            for slice in 0..layout.desc.depth {
                for (mip, geometry) in layout.mips.iter().enumerate() {
                    let row = geometry.width as usize * layout.desc.element_bytes as usize;
                    let mut expected = vec![0; row * geometry.height as usize];
                    let mut actual = expected.clone();
                    layout.detile(&tiled, mip as u32, slice, &mut expected, row, row * geometry.height as usize).unwrap();
                    plan.detile(&tiled, mip as u32, slice, &mut actual, row, row * geometry.height as usize).unwrap();
                    assert_eq!(actual, expected);
                }
            }
            assert!(std::ptr::eq(plan, retained.plan().unwrap()), "new contents reuse immutable address geometry");
        }
        let weak = Arc::downgrade(&prepared);
        drop(prepared);
        assert!(weak.upgrade().is_some());
        drop(retained);
        assert!(weak.upgrade().is_none(), "no global plan cache retains the owner or budget reservation");
    }

    #[test]
    fn subresource_spans_cover_all_texels_including_shared_tails() {
        use victory_formats::texture::{Desc, Dimension, Layout, Swizzle};
        for swizzle in [0, 1, 2, 5, 6, 9, 10] {
            let layout = Layout::new(&Desc { dimension: Dimension::Tex2d,
                width: 257, height: 129, depth: 2, mips: 9, element_bytes: 4,
                block: 1, samples: 1, swizzle: Swizzle(swizzle) }).unwrap();
            for slice in 0..layout.slices {
                for (mip, m) in layout.mips.iter().enumerate() {
                    let (from, to) = super::subresource_span(&layout, mip as u32, slice).unwrap();
                    for y in 0..m.height {
                        for x in 0..m.width {
                            let at = layout.offset(mip as u32, x, y, slice).unwrap();
                            assert!(from <= at && at + 4 <= to, "swizzle {swizzle}, mip {mip}, slice {slice}: {at} outside {from}..{to}");
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn watched_texture_updates_only_dirty_mips_and_keeps_other_gpu_levels() {
        use std::sync::atomic::Ordering::Relaxed;
        use windows::Win32::Graphics::Direct3D12::*;
        let host = crate::host::host().expect("Direct3D 12 device");
        let desc = [3u32, 0, 0, 0, 1024, 0, 1024, 0xb_0001, 98, 1, 0, 0x105, 0, 0];
        let bytes = crate::resource::placed_bytes(&desc).unwrap() as usize;
        let memory = crate::watch::allocate_private_watched(bytes, crate::watch::PAGE).unwrap();
        let at = memory.as_ptr() as u64;
        // SAFETY: this test owns the allocation until all GPU work completes.
        unsafe { memory.as_ptr().write_bytes(7, bytes) };
        let resource = crate::resource::texture_at(at, &desc).unwrap();
        let copy = crate::resource::host_copy(resource).unwrap();
        let staging = super::staging(resource, &copy, 0).unwrap();
        assert!(staging.geometry.footprints.len() > 2);
        let upload = super::PreludeUpload {
            staging: staging.clone(), copy: copy.clone(), on_demand: None, submission_owned: false,
        };
        let send = || {
            assert!(upload.finish_refresh().is_some());
            let list = host.new_list().unwrap();
            let before = D3D12_RESOURCE_STATES(copy.state.swap(D3D12_RESOURCE_STATE_COPY_DEST.0 as u32, Relaxed) as i32);
            if before != D3D12_RESOURCE_STATE_COPY_DEST {
                unsafe { list.list.ResourceBarrier(&[crate::host::transition(&copy.texture, before, D3D12_RESOURCE_STATE_COPY_DEST)]) };
            }
            upload.record(&list.list);
            list.close();
            host.execute_sync_internal(&list);
        };
        let fetch = || {
            let (back, data) = host.shared_buffer(staging.bytes).unwrap();
            let list = host.new_list().unwrap();
            let before = D3D12_RESOURCE_STATES(copy.state.swap(D3D12_RESOURCE_STATE_COPY_SOURCE.0 as u32, Relaxed) as i32);
            unsafe {
                list.list.ResourceBarrier(&[crate::host::transition(&copy.texture, before, D3D12_RESOURCE_STATE_COPY_SOURCE)]);
                for (i, footprint) in staging.geometry.footprints.iter().enumerate() {
                    let to = D3D12_TEXTURE_COPY_LOCATION { pResource: std::mem::transmute_copy(&back),
                        Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
                        Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { PlacedFootprint: *footprint } };
                    let from = D3D12_TEXTURE_COPY_LOCATION { pResource: std::mem::transmute_copy(&copy.texture),
                        Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
                        Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 { SubresourceIndex: i as u32 } };
                    list.list.CopyTextureRegion(&to, 0, 0, 0, &from, None);
                }
            }
            list.close();
            host.execute_sync_internal(&list);
            staging.geometry.footprints.iter().zip(&staging.geometry.rows).map(|(f, &rows)| {
                let row_bytes = f.Footprint.Width.div_ceil(4) as usize * 16;
                (0..rows as usize).flat_map(|row| {
                    // SAFETY: the readback completed; read only the BC7 blocks, excluding row padding.
                    unsafe { std::slice::from_raw_parts(data.add(f.Offset as usize + row * f.Footprint.RowPitch as usize), row_bytes) }
                }).copied().collect::<Vec<_>>()
            }).collect::<Vec<_>>()
        };
        assert_eq!(staging.refresh_timed(), staging.read);
        send();
        let initial = fetch();
        assert!(initial.iter().flatten().all(|&byte| byte == 7));
        // Stay away from a mip boundary: one watched page may span two mips.
        let offset = staging.layout.mips[0].offset as usize + 2 * crate::watch::PAGE;
        unsafe { memory.as_ptr().add(offset).write_volatile(31) };
        let read = staging.refresh_timed();
        assert!(read > 0 && read < staging.read, "read {read} of {} bytes", staging.read);
        let pending = staging.pending_parts.lock().unwrap().clone();
        assert!(pending[0]);
        assert!(pending[1..].iter().all(|&part| !part));
        send();
        let updated = fetch();
        assert_eq!(updated[0].iter().filter(|&&byte| byte == 31).count(), 1);
        assert_eq!(updated[1..], initial[1..]);
        assert_eq!(staging.refresh_timed(), 0);
        // Several CPU updates before a submission must retain their union.
        unsafe { memory.as_ptr().add(offset + 16).write_volatile(63) };
        assert!(staging.refresh_timed() > 0);
        let tail = staging.layout.offset(staging.mips - 1, 0, 0, 0).unwrap() as usize;
        unsafe { memory.as_ptr().add(tail).write_volatile(47) };
        assert!(staging.refresh_timed() > 0);
        assert!(staging.pending_parts.lock().unwrap()[0]);
        send();
        let accumulated = fetch();
        assert_eq!(accumulated[0].iter().filter(|&&byte| byte == 63).count(), 1);
        assert_eq!(accumulated.last().unwrap()[0], 47);
        staging.mark_all_dirty();
        assert!(staging.pending_parts.lock().unwrap().iter().all(|&part| part));
        super::unstage(resource);
        crate::object::release(resource);
        drop((upload, staging, copy));
        unsafe { crate::watch::free_private_watched(memory) };
    }

    #[test]
    fn streamed_digests_preserve_existing_values_and_block_boundaries() {
        for (len, expected) in [
            (0, 0xc5a718dea03f8951e234e420255d53ed),
            (1, 0x358d6284d391437348e615d48e7df9a2),
            (63, 0x41b5188cf6f1837c0038f759ea09b5d5),
            (64, 0xc30ffdf8c84b4e86c060345ee2ff73d3),
            (65, 0x050fc63b014bb617feb04e3e9c7db9fe),
            (65536, 0xab6f94d1b6e7df85c5ba35c07cab05e1),
            (65537, 0x961d8d6c0a9191e938a842346dceef83),
        ] {
            let bytes: Vec<u8> = (0..len).map(|i| ((i * 17 + 3) % 251) as u8).collect();
            assert_eq!(super::digest(&bytes).0, expected);
            let (blocks, rest) = bytes.as_chunks::<64>();
            for count in [1, 3, 1024] {
                let mut streamed = super::DigestState::new();
                for part in blocks.chunks(count) {
                    streamed.blocks(part);
                }
                assert_eq!(streamed.finish(rest, len).0, expected);
            }
        }
    }

    #[test]
    fn fallback_fingerprints_cover_chunk_boundaries_and_keep_repeated_chunks() {
        use super::Fingerprint;
        for len in [0, 1, (64 << 10) - 1, 64 << 10, (64 << 10) + 1, 3 * (64 << 10) + 17] {
            let bytes: Vec<u8> = (0..len).map(|n| (n * 17) as u8).collect();
            let recorded = super::UploadSample::default();
            recorded.record_digest(super::digest(&bytes));
            let before = Fingerprint::sample_snapshot(&bytes);
            assert_eq!(recorded.get(), match before { Fingerprint::Sample(value) => Some(value), _ => unreachable!() });
            assert_eq!(before, Fingerprint::sample_bytes(bytes.as_ptr() as u64, bytes.len() as u64));
        }
        // A pure XOR/rotation fold loses repeated chunks at its cycle
        // boundary. Distinct solid sources must still have distinct prints.
        let len = 256 * (64 << 10);
        assert_ne!(Fingerprint::sample_snapshot(&vec![0; len]), Fingerprint::sample_snapshot(&vec![1; len]));
    }

    #[test]
    fn untracked_texture_writes_between_sample_windows_are_not_reused() {
        use windows_sys::Win32::System::Memory::*;
        let len = 256 << 10;
        // SAFETY: this fixture owns an ordinary, non-write-watched private
        // allocation. Its stores have no runtime write/remap notification.
        unsafe {
            let at = VirtualAlloc(std::ptr::null(), len, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE).cast::<u8>();
            assert!(!at.is_null());
            crate::watch::title_memory_remapped(at as usize, len);
            at.write_bytes(7, len);
            let before = super::Fingerprint::capture(at as u64, len as u64);
            assert!(matches!(before, super::Fingerprint::Sample(_)));
            assert!(before.recheck(at as u64, len as u64).is_some());
            at.add((16 << 10) + 64).write_volatile(31);
            assert!(before.recheck(at as u64, len as u64).is_none(), "an unannounced write outside the old 48 KiB sample must invalidate the upload");
            crate::watch::title_memory_freed(at as usize, len);
            assert_ne!(VirtualFree(at.cast(), 0, MEM_RELEASE), 0);
        }
    }

    use super::with_title;

    #[test]
    fn copied_partial_texture_retries_and_detects_unannounced_completion() {
        use crate::watch::test_books::{IN_BOOKS, books};
        use windows_sys::Win32::System::Memory::{
            MEM_COMMIT, MEM_DECOMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_NOACCESS, PAGE_READWRITE,
            VirtualAlloc, VirtualFree,
        };

        books();
        let page = crate::watch::PAGE;
        let desc = [3u32, 0, 0, 0, 256, 0, 256, 0x9_0001, 98, 1, 0, 0x105, 0, 0];
        let mut first = vec![7u8; page];
        // SAFETY: the reservation and soft backing belong to this test.
        // Only committed native pages are accessed directly.
        unsafe {
            let at = VirtualAlloc(std::ptr::null(), 2 * page, MEM_RESERVE, PAGE_NOACCESS).cast::<u8>();
            assert!(!at.is_null());
            IN_BOOKS.lock().unwrap().push((at as usize, page, first.as_ptr() as usize));
            let resource = crate::resource::texture_at(at as u64, &desc).expect("title texture");
            let copy = crate::resource::host_copy(resource).expect("host texture");
            let staging = super::staging(resource, &copy, 0).expect("staging buffer");
            assert!((page + 1..=2 * page).contains(&staging.read));
            let state = || {
                let last = staging.last.lock().unwrap();
                (last.hash, last.partial)
            };
            assert_eq!(staging.refresh_timed(), staging.read);
            let initial = state();
            assert!(initial.0.is_some());
            assert!(initial.1.is_some());
            assert_eq!(staging.refresh_timed(), 0);

            // A scheduled retry reads the current partial contents.
            for _ in 0..30 {
                crate::frame::test_advance();
            }
            first.fill(13);
            assert_eq!(staging.refresh_timed(), staging.read);
            let updated = state();
            assert_ne!(updated.0, initial.0);
            assert!(updated.1.is_some());
            assert_eq!(staging.refresh_timed(), 0);

            // An exact read bypasses the delay, but an entirely absent
            // source must preserve the already usable upload.
            first.fill(0);
            staging.exact.store(true, std::sync::atomic::Ordering::Relaxed);
            assert_eq!(staging.refresh_timed(), staging.read);
            assert_eq!(state().0, updated.0);

            // No title notification: completeness is still discovered
            // during the delay, and a complete zero texture is uploaded.
            let tail = at.add(page);
            assert_eq!(VirtualAlloc(tail.cast(), page, MEM_COMMIT, PAGE_READWRITE), tail.cast());
            assert_eq!(staging.refresh_timed(), staging.read);
            let complete = state();
            assert!(complete.1.is_none());
            assert_ne!(complete.0, updated.0);
            assert_eq!(complete.0, Some(super::digest(&vec![0; staging.read])));

            // An announced remap invalidates the delay immediately.
            {
                let _changing = crate::watch::title_memory_remapping();
                assert_ne!(VirtualFree(tail.cast(), page, MEM_DECOMMIT), 0);
                crate::watch::title_memory_unmapping(tail as usize, page);
            }
            first.fill(19);
            assert_eq!(staging.refresh_timed(), staging.read);
            let partial = state();
            assert!(partial.1.is_some());
            assert_ne!(partial.0, complete.0);
            {
                let _changing = crate::watch::title_memory_remapping();
                assert_eq!(VirtualAlloc(tail.cast(), page, MEM_COMMIT, PAGE_READWRITE), tail.cast());
                tail.write_bytes(23, page);
                crate::watch::title_memory_committed(tail as usize, page);
            }
            assert_eq!(staging.refresh_timed(), staging.read);
            assert!(state().1.is_none());
            assert_ne!(state().0, partial.0);

            IN_BOOKS.lock().unwrap().retain(|view| view.0 != at as usize);
            crate::object::release(resource);
            crate::watch::title_memory_unmapping(at as usize, 2 * page);
            assert_ne!(VirtualFree(at.cast(), 0, MEM_RELEASE), 0);
        }
    }

    #[test]
    fn fragmented_refresh_hashes_the_staged_snapshot() {
        use crate::watch::test_books::{IN_BOOKS, books};
        use windows_sys::Win32::System::Memory::{MEM_RELEASE, MEM_RESERVE, PAGE_NOACCESS, VirtualAlloc, VirtualFree};

        books();
        let page = crate::watch::PAGE;
        let desc = [3u32, 0, 0, 0, 256, 0, 256, 0x9_0001, 98, 1, 0, 0x105, 0, 0];
        let mut first = vec![7u8; page];
        let second = vec![13u8; page];
        // SAFETY: the texture owns a reservation and its backing arrays
        // remain live for the duration of the soft view registrations.
        unsafe {
            let at = VirtualAlloc(std::ptr::null(), 2 * page, MEM_RESERVE, PAGE_NOACCESS) as usize;
            assert_ne!(at, 0);
            let resource = crate::resource::texture_at(at as u64, &desc).expect("title texture");
            let copy = crate::resource::host_copy(resource).expect("host texture");
            let staging = super::staging(resource, &copy, 0).expect("staging buffer");
            assert!((page + 1..=2 * page).contains(&staging.read));
            let lease = crate::watch::title_memory_reading();
            let mut last = staging.last.lock().unwrap();
            {
                let mut views = IN_BOOKS.lock().unwrap();
                views.push((at, page, first.as_ptr() as usize));
                views.push((at + page, page, second.as_ptr() as usize));
            }

            let expected = |first: &[u8]| {
                let mut tiled = first.to_vec();
                tiled.extend_from_slice(&second[..staging.read - page]);
                super::digest(&tiled)
            };
            assert_eq!(staging.refresh_fragmented(staging.read, &mut last), Some(true));
            assert_eq!(last.hash, Some(expected(&first)));
            assert_eq!(staging.data.read(), 7);

            staging.dirty.store(false, std::sync::atomic::Ordering::Relaxed);
            assert_eq!(staging.refresh_fragmented(staging.read, &mut last), Some(false));
            assert!(!staging.dirty.load(std::sync::atomic::Ordering::Relaxed));

            first.fill(9);
            assert_eq!(staging.refresh_fragmented(staging.read, &mut last), Some(true));
            assert_eq!(last.hash, Some(expected(&first)));
            assert_eq!(staging.data.read(), 9);
            {
                let mut views = IN_BOOKS.lock().unwrap();
                views.retain(|view| view.0 != at + page);
            }
            assert_eq!(staging.refresh_fragmented(staging.read, &mut last), None);
            assert_eq!(last.hash, Some(expected(&first)));

            IN_BOOKS.lock().unwrap().retain(|view| view.0 != at);
            drop(last);
            drop(lease);
            crate::object::release(resource);
            assert_ne!(VirtualFree(at as *mut _, 0, MEM_RELEASE), 0);
        }
    }

    #[test]
    fn staged_sparse_texture_tracks_guarded_pages_and_known_holes() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{
            CreateFileMappingW, MEM_PRESERVE_PLACEHOLDER, MEM_RELEASE, MEM_REPLACE_PLACEHOLDER, MEM_RESERVE,
            MEM_RESERVE_PLACEHOLDER, MapViewOfFile3, PAGE_NOACCESS, PAGE_READWRITE, UnmapViewOfFile2, VirtualAlloc2, VirtualFree,
        };
        use windows_sys::Win32::System::Threading::GetCurrentProcess;

        let page = crate::watch::PAGE;
        let desc = [3u32, 0, 0, 0, 256, 0, 256, 0x9_0001, 98, 1, 0, 0x105, 0, 0];
        // SAFETY: the reservations, section and views are owned by this test.
        unsafe {
            let process = GetCurrentProcess();
            let at = VirtualAlloc2(
                process, std::ptr::null(), 2 * page, MEM_RESERVE | MEM_RESERVE_PLACEHOLDER,
                PAGE_NOACCESS, std::ptr::null_mut(), 0,
            ) as usize;
            assert_ne!(at, 0);
            assert_ne!(VirtualFree(at as *mut _, page, MEM_RELEASE | MEM_PRESERVE_PLACEHOLDER), 0);
            let section = CreateFileMappingW(
                INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, (2 * page) as u32, std::ptr::null(),
            );
            assert!(!section.is_null());
            let map = |offset: usize| {
                let _changing = crate::watch::title_memory_remapping();
                let address = at + offset;
                let view = MapViewOfFile3(
                    section, process, address as *const _, offset as u64, page, MEM_REPLACE_PLACEHOLDER,
                    PAGE_READWRITE, std::ptr::null_mut(), 0,
                );
                assert_eq!(view.Value as usize, address);
                crate::watch::title_memory_remapped(address, page);
                crate::inplace::title_memory_view(address, page, section as usize, offset as u64);
                view
            };
            let first = map(0);
            (at as *mut u8).write_volatile(3);
            let resource = crate::resource::texture_at(at as u64, &desc).expect("title texture");
            let copy = crate::resource::host_copy(resource).expect("host texture");
            let staging = super::staging(resource, &copy, 0).expect("staging buffer");
            assert!((page + 1..=2 * page).contains(&staging.read));
            let state = || {
                let last = staging.last.lock().unwrap();
                (last.guarded, last.hash)
            };
            assert_eq!(staging.refresh_timed(), staging.read);
            let initial = state();
            assert!(matches!(initial.0, Some(super::GuardedSnapshot::Sparse(_))));
            // Upload capture can retain the sparse producer revision
            // immediately, without an intermediate byte sample.
            let captured = super::Fingerprint::revision(at as u64, staging.read as u64)
                .expect("sparse source revision");
            assert!(matches!(captured, super::Fingerprint::Revision(super::SampleRevision::Sparse(_))));
            let initial_queue = super::Fingerprint::sample_bytes(at as u64, staging.read as u64)
                .recheck(at as u64, staging.read as u64).expect("matching sparse sample");
            assert!(matches!(initial_queue, super::Fingerprint::Revision(super::SampleRevision::Sparse(_))));
            assert_eq!(captured, initial_queue);
            assert_eq!(initial_queue.recheck(at as u64, staging.read as u64), Some(initial_queue.clone()));
            assert_eq!(staging.refresh_timed(), 0);

            (at as *mut u8).write_volatile(9);
            assert!(captured.recheck(at as u64, staging.read as u64).is_none());
            assert!(initial_queue.recheck(at as u64, staging.read as u64).is_none());
            assert_eq!(staging.refresh_timed(), staging.read);
            let written = state();
            assert_ne!(written.1, initial.1);
            assert!(matches!(written.0, Some(super::GuardedSnapshot::Sparse(_))));
            let written_queue = super::Fingerprint::sample_bytes(at as u64, staging.read as u64)
                .recheck(at as u64, staging.read as u64).expect("matching sparse sample");
            assert!(matches!(written_queue, super::Fingerprint::Revision(super::SampleRevision::Sparse(_))));
            let captured = super::Fingerprint::revision(at as u64, staging.read as u64)
                .expect("updated sparse source revision");
            assert_eq!(captured, written_queue);
            assert_eq!(staging.refresh_timed(), 0);

            let second = map(page);
            assert!(captured.recheck(at as u64, staging.read as u64).is_none());
            assert!(written_queue.recheck(at as u64, staging.read as u64).is_none());
            ((at + page) as *mut u8).write_volatile(5);
            assert_eq!(staging.refresh_timed(), staging.read);
            let mapped = state();
            assert_ne!(mapped.1, written.1);
            assert!(matches!(mapped.0, Some(super::GuardedSnapshot::Whole(_))));
            assert_eq!(staging.refresh_timed(), 0);

            crate::object::release(resource);
            crate::watch::title_memory_unmapping(at, 2 * page);
            for view in [first, second] {
                assert_ne!(UnmapViewOfFile2(process, view, MEM_PRESERVE_PLACEHOLDER), 0);
                assert_ne!(VirtualFree(view.Value.cast(), 0, MEM_RELEASE), 0);
            }
            CloseHandle(section);
        }
    }

    #[test]
    fn staged_texture_reuses_revision_until_alias_write_or_remap() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{
            CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, MapViewOfFileEx, PAGE_READWRITE, UnmapViewOfFile,
        };

        let desc = [3u32, 0, 0, 0, 256, 0, 256, 0x9_0001, 98, 1, 0, 0x105, 0, 0];
        let bytes = (crate::resource::placed_bytes(&desc).unwrap() as usize).next_multiple_of(crate::watch::PAGE);
        let new_section = || unsafe {
            CreateFileMappingW(INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, bytes as u32, std::ptr::null())
        };
        // SAFETY: the mappings and their resource stay live for each refresh.
        unsafe {
            let section = new_section();
            let replacement = new_section();
            assert!(!section.is_null() && !replacement.is_null());
            let view = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, bytes);
            let alias = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, bytes);
            assert!(!view.Value.is_null() && !alias.Value.is_null());
            let at = view.Value as usize;
            crate::inplace::title_memory_view(at, bytes, section as usize, 0);
            crate::inplace::title_memory_view(alias.Value as usize, bytes, section as usize, 0);
            let resource = crate::resource::texture_at(at as u64, &desc).expect("title texture");
            let copy = crate::resource::host_copy(resource).expect("host texture");
            super::unstage(resource);
            let previous = super::TRACK_PICKED_UPLOAD.replace(true);
            let staging = super::staging(resource, &copy, 0);
            super::TRACK_PICKED_UPLOAD.set(previous);
            let staging = staging.expect("staging buffer");
            let (upload_at, upload_len, upload) = super::staged_evidence(resource).expect("upload evidence");
            super::unstage(resource);
            assert!(super::staged_evidence(resource).is_none());
            assert!(upload.waiting_for_upload());
            let hash = || staging.last.lock().unwrap().hash;
            let revision = || staging.last.lock().unwrap().guarded;

            assert_eq!(staging.refresh_timed(), staging.read);
            assert!(hash().is_none(), "the guarded refresh does not hash the source");
            assert!(!upload.waiting_for_upload());
            let tracked = upload.recheck(upload_at, upload_len).expect("completed upload evidence");
            assert!(matches!(tracked, super::Fingerprint::Revision(super::SampleRevision::Guarded(_))));
            assert_eq!(tracked.recheck(upload_at, upload_len), Some(tracked.clone()));
            assert_eq!(staging.refresh_timed(), 0);
            staging.note_held();
            let (start, len, published) = super::unchanged_snapshot(resource, 0, |start, len, observed| {
                assert!(matches!(observed, super::HeldObservation::Revision(_)));
                (start, len, observed.fingerprint())
            }).expect("evidence from the held upload");
            let mut held = copy.holds.lock().unwrap();
            let fallback = held.as_mut().unwrap();
            fallback.guarded = None;
            fallback.hash = super::digest_there(at as *const u8, staging.read);
            drop(held);
            let sample = super::unchanged_snapshot(resource, 0, |_, _, observed| {
                assert!(matches!(observed, super::HeldObservation::Digest(_)));
                observed.fingerprint()
            }).expect("evidence from the compared bytes");
            assert_eq!(sample, super::Fingerprint::sample_bytes(start, len));
            let before = revision();
            let Some(super::GuardedSnapshot::Whole(mapping)) = before else {
                panic!("full source coverage");
            };
            alias.Value.cast::<u8>().write_volatile(31);
            assert!(mapping.mapping_current(at, staging.read), "a write preserves resident coverage");
            assert!(published.recheck(start, len).is_none());
            assert!(sample.recheck(start, len).is_none());
            assert!(tracked.recheck(upload_at, upload_len).is_none());
            assert!(upload.recheck(upload_at, upload_len).is_none());
            assert_eq!(staging.refresh_timed(), staging.read);
            let written = revision();
            assert_ne!(written, before);
            assert!(hash().is_none());
            assert_eq!(staging.refresh_timed(), 0);

            let replaced = {
                let _changing = crate::watch::title_memory_remapping();
                crate::watch::title_memory_unmapping(at, bytes);
                assert_ne!(UnmapViewOfFile(view), 0);
                let replaced = MapViewOfFileEx(replacement, FILE_MAP_WRITE, 0, 0, bytes, at as *const _);
                assert_eq!(replaced.Value as usize, at);
                crate::watch::title_memory_remapped(at, bytes);
                crate::inplace::title_memory_view(at, bytes, replacement as usize, 0);
                replaced
            };
            assert!(!mapping.mapping_current(at, staging.read), "a remap expires resident coverage");
            assert_eq!(staging.refresh_timed(), staging.read);
            assert_ne!(revision(), written);
            assert!(hash().is_none());
            assert_eq!(staging.refresh_timed(), 0);
            staging.exact.store(true, std::sync::atomic::Ordering::Relaxed);
            assert_eq!(staging.refresh_timed(), staging.read);
            assert_eq!(staging.refresh_timed(), 0);

            let page = crate::watch::PAGE;
            let replace_prefix = |view, previous_len, section| {
                let _changing = crate::watch::title_memory_remapping();
                crate::watch::title_memory_unmapping(at, previous_len);
                assert_ne!(UnmapViewOfFile(view), 0);
                let mapped = MapViewOfFileEx(section, FILE_MAP_WRITE, 0, 0, page, at as *const _);
                assert_eq!(mapped.Value as usize, at);
                crate::watch::title_memory_remapped(at, page);
                crate::inplace::title_memory_view(at, page, section as usize, 0);
                mapped
            };
            assert!(staging.read > page);
            let partial = replace_prefix(replaced, bytes, section);
            assert_eq!(staging.refresh_timed(), staging.read);
            assert!(hash().is_some());
            {
                let last = staging.last.lock().unwrap();
                assert!(last.partial.is_some() || matches!(last.guarded, Some(super::GuardedSnapshot::Sparse(_))));
            }
            assert_eq!(staging.refresh_timed(), 0);
            let resident = hash();
            let partial = replace_prefix(partial, page, replacement);
            assert_eq!(staging.refresh_timed(), staging.read);
            assert_eq!(hash(), resident, "empty partial read keeps the current upload");
            assert_eq!(staging.refresh_timed(), 0);

            crate::object::release(resource);
            crate::watch::title_memory_unmapping(at, page);
            crate::watch::title_memory_unmapping(alias.Value as usize, bytes);
            assert_ne!(UnmapViewOfFile(partial), 0);
            assert_ne!(UnmapViewOfFile(alias), 0);
            CloseHandle(replacement);
            CloseHandle(section);
        }
    }

    /// Whether memory is all there is answered by the runtime's views of
    /// physical pages where they lie, and by Windows where none does.
    #[test]
    fn all_there_asks_the_views_where_they_lie() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_READWRITE, VirtualAlloc, VirtualFree};
        const BLOCK: usize = 64 << 10;
        // SAFETY: a reservation of our own, its first two blocks committed.
        let at = unsafe {
            let at = VirtualAlloc(std::ptr::null(), 4 * BLOCK, MEM_RESERVE, PAGE_READWRITE);
            VirtualAlloc(at, 2 * BLOCK, MEM_COMMIT, PAGE_READWRITE);
            at as usize
        };
        let there = |len| super::all_there(at as *const u8, len);
        assert!(there(2 * BLOCK));
        assert!(!there(3 * BLOCK));
        // The runtime's views of the first two blocks answer for them.
        for block in 0..2 {
            crate::title_memory_view(at + block * BLOCK, BLOCK, 9, 0);
        }
        assert!(there(2 * BLOCK));
        assert!(!there(3 * BLOCK));
        crate::inplace::views_gone(at, 4 * BLOCK);
        // SAFETY: our reservation, released whole.
        unsafe { VirtualFree(at as *mut _, 0, MEM_RELEASE) };
    }

    /// Title memory whose tail is reserved and not committed reads through
    /// the copy as its bytes and then zeros, without a fault; so does
    /// memory a page of which is taken away between two reads, and the
    /// zeros are zeros whatever the read buffer held before.
    #[test]
    fn an_uncommitted_tail_reads_as_zeros() {
        use windows_sys::Win32::System::Memory::*;
        const HEAD: usize = 0xb_0000;
        const SIZE: usize = 0x20_0000;
        // SAFETY: a private reservation of our own; only committed pages
        // are written in place, and nothing else reads them in place.
        unsafe {
            // The read buffer holds something else first.
            let other = vec![0x77u8; SIZE];
            with_title(other.as_ptr(), SIZE, |bytes| assert!(bytes.iter().all(|&b| b == 0x77)));
            let base = VirtualAlloc(std::ptr::null(), SIZE, MEM_RESERVE, PAGE_NOACCESS).cast::<u8>();
            assert!(!base.is_null());
            assert_eq!(VirtualAlloc(base.cast(), HEAD, MEM_COMMIT, PAGE_READWRITE), base.cast());
            base.write_bytes(0x5a, HEAD);
            with_title(base, SIZE, |bytes| {
                assert!(bytes[..HEAD].iter().all(|&b| b == 0x5a), "what is mapped");
                assert!(bytes[HEAD..].iter().all(|&b| b == 0), "what is not: zeros");
            });
            // The title takes a page in the middle away: zeros from then
            // on, the rest as before.
            assert_ne!(VirtualFree(base.add(0x4_0000).cast(), 0x1_0000, MEM_DECOMMIT), 0);
            with_title(base, SIZE, |bytes| {
                assert!(bytes[..0x4_0000].iter().all(|&b| b == 0x5a));
                assert!(bytes[0x4_0000..0x5_0000].iter().all(|&b| b == 0));
                assert!(bytes[0x5_0000..HEAD].iter().all(|&b| b == 0x5a));
                assert!(bytes[HEAD..].iter().all(|&b| b == 0));
            });
            assert_ne!(VirtualFree(base.cast(), 0, MEM_RELEASE), 0);
        }
    }

    /// The texture both device-loss runs named last (16 texels wide, 4 or 8
    /// high, format 10, layout 0x100, console flags 0x300000; its memory
    /// began 0x300 into a page in run 73 and 0x700 in run 72, and here also
    /// 0xf00, so that a page line runs through it): what the detiling is
    /// given and what it writes are the same read in place and read through
    /// the copy, and the rows it writes end where the staging buffer the
    /// host sizes for it ends (896 bytes for 4 rows of 128 bytes 256 apart,
    /// 1,920 for 8).
    #[test]
    fn the_small_texture_of_runs_72_and_73_detiles_the_same_both_ways() {
        use windows_sys::Win32::System::Memory::*;
        for (height, within) in [(4u32, 0x300usize), (8, 0x700), (4, 0xf00), (8, 0xf00)] {
            // The description as the log printed it, word for word.
            let words: [u32; 14] = [3, 0, 0, 0, 16, 0, height, 65537, 10, 1, 0, 256, 3_145_728, 0];
            // SAFETY: fourteen words are a resource description (56 bytes,
            // plain numbers).
            let desc: crate::resource::ResourceDesc = unsafe { std::mem::transmute(words) };
            let layout = crate::resource::texture_layout(&desc)
                .expect("a console layout")
                .planes[0]
                .layout
                .clone();
            let size = layout.size as usize;
            let (row, pitch) = (16 * 8, 256usize);
            assert!(size >= row * height as usize, "the layout holds every texel");
            // Committed pages and a reserved one after them; the texture
            // begins `within` bytes into the first, as the title placed it.
            // SAFETY: our own reservation; the committed part is written
            // and read in place, by this thread alone.
            unsafe {
                let pages = size.div_ceil(4096) + 1;
                let base = VirtualAlloc(std::ptr::null(), (pages + 1) * 4096, MEM_RESERVE, PAGE_NOACCESS).cast::<u8>();
                assert!(!base.is_null());
                assert_eq!(VirtualAlloc(base.cast(), pages * 4096, MEM_COMMIT, PAGE_READWRITE), base.cast());
                for i in 0..pages * 4096 {
                    base.add(i).write((i * 7 + i / 251) as u8);
                }
                let memory = base.add(within);
                let in_place = std::slice::from_raw_parts(memory, size);
                // The bytes: the same in place and through the copy.
                with_title(memory, size, |copied| assert_eq!(copied, in_place));
                // What the detiling writes: the same, and inside the bytes
                // the host's staging buffer for this texture has.
                let staged = (height as usize - 1) * pitch + row;
                assert_eq!(staged, if height == 4 { 896 } else { 1920 });
                let detile = |tiled: &[u8]| {
                    // The slice `Staging::detile` hands over: whole rows.
                    let mut linear = vec![0xeeu8; pitch * height as usize];
                    layout
                        .detile(tiled, 0, 0, &mut linear, pitch, pitch * height as usize)
                        .expect("detiled");
                    linear
                };
                let direct = detile(in_place);
                let through = with_title(memory, size, |copied| detile(copied));
                assert_eq!(direct, through);
                for y in 0..height as usize {
                    assert!(direct[y * pitch..][..row].iter().any(|&b| b != 0xee), "row {y} written");
                    assert!(direct[y * pitch + row..(y + 1) * pitch].iter().all(|&b| b == 0xee), "nothing past row {y}");
                }
                // A buffer of exactly the staged bytes is enough.
                let mut exact = vec![0u8; staged];
                layout
                    .detile(in_place, 0, 0, &mut exact, pitch, pitch * height as usize)
                    .expect("the staging buffer's bytes are enough");
                assert_ne!(VirtualFree(base.cast(), 0, MEM_RELEASE), 0);
            }
        }
    }
}

/// [`claim_upload`] (ported from Belobug/VIctory-Belobug-AMD 5d6bd84).
#[cfg(test)]
mod prelude_upload_tests {
    use super::claim_upload;
    use std::sync::atomic::{AtomicBool, Ordering::Release};

    /// The first upload is claimed, a second list of the submission skips,
    /// an unchanged texture skips, a changed one is claimed in the same
    /// submission, every time it changes.
    #[test]
    fn first_upload_clean_skip_and_immediate_same_frame_reupload() {
        let uploaded = AtomicBool::new(false);
        let dirty = AtomicBool::new(true);
        assert_eq!(claim_upload(&uploaded, &dirty), Some(true));
        assert_eq!(claim_upload(&uploaded, &dirty), None);
        assert_eq!(claim_upload(&uploaded, &dirty), None);
        dirty.store(true, Release);
        assert_eq!(claim_upload(&uploaded, &dirty), Some(false));
        dirty.store(true, Release);
        assert_eq!(claim_upload(&uploaded, &dirty), Some(false));
    }

    /// A ring of three buffers written in turn (a video's) never shows a
    /// picture older than the one its buffer holds, a held picture
    /// included.
    #[test]
    fn three_buffer_ring_never_displays_stale_frame() {
        let ring: [(AtomicBool, AtomicBool); 3] = std::array::from_fn(|_| (AtomicBool::new(false), AtomicBool::new(true)));
        let mut shown = [0u32; 3];
        let schedule = [
            (0, 1, true),
            (1, 2, true),
            (2, 3, true),
            (0, 4, true),
            (1, 5, true),
            (1, 5, false),
            (2, 6, true),
            (0, 7, true),
            (1, 8, true),
            (2, 9, true),
            (0, 10, true),
            (1, 11, true),
        ];
        for (slot, picture, changed) in schedule {
            let (uploaded, dirty) = &ring[slot];
            if changed {
                dirty.store(true, Release);
            }
            if claim_upload(uploaded, dirty).is_some() {
                shown[slot] = picture;
            }
            assert_eq!(shown[slot], picture, "slot {slot} shows picture {} instead of {picture}", shown[slot]);
        }
    }
}

/// How long this PC's card takes to make the allocations a staged texture needs, for
/// `cargo test -p victory-gpu allocation_costs -- --ignored --nocapture`.
#[cfg(test)]
mod allocation_costs {
    use windows::Win32::Graphics::Direct3D12::*;
    use windows::Win32::Graphics::Dxgi::Common::*;

    fn texture(size: u32) -> D3D12_RESOURCE_DESC {
        D3D12_RESOURCE_DESC {
            Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
            Width: u64::from(size),
            Height: size,
            DepthOrArraySize: 1,
            MipLevels: 0,
            Format: DXGI_FORMAT_BC7_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            ..Default::default()
        }
    }

    fn buffer(size: u64) -> D3D12_RESOURCE_DESC {
        D3D12_RESOURCE_DESC {
            Dimension: D3D12_RESOURCE_DIMENSION_BUFFER,
            Width: size,
            Height: 1,
            DepthOrArraySize: 1,
            MipLevels: 1,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Layout: D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
            ..Default::default()
        }
    }

    fn committed(device: &ID3D12Device, kind: D3D12_HEAP_TYPE, flags: D3D12_HEAP_FLAGS, desc: &D3D12_RESOURCE_DESC) -> ID3D12Resource {
        let heap = D3D12_HEAP_PROPERTIES { Type: kind, ..Default::default() };
        let state = if kind == D3D12_HEAP_TYPE_UPLOAD { D3D12_RESOURCE_STATE_GENERIC_READ } else { D3D12_RESOURCE_STATE_COMMON };
        let mut out = None;
        // SAFETY: plain creation.
        unsafe { device.CreateCommittedResource(&heap, flags, desc, state, None, &mut out) }.expect("committed");
        out.unwrap()
    }

    fn timed(what: &str, n: usize, threads: usize, make: &(dyn Fn(usize) -> ID3D12Resource + Sync)) {
        let began = std::time::Instant::now();
        let all: Vec<_> = std::thread::scope(|s| {
            (0..threads)
                .map(|t| s.spawn(move || (t..n).step_by(threads).map(make).collect::<Vec<_>>()))
                .collect::<Vec<_>>()
                .into_iter()
                .flat_map(|h| h.join().unwrap())
                .collect()
        });
        let took = began.elapsed().as_secs_f64() * 1e3;
        println!("{what}, {threads} thread(s): {n} in {took:.1} ms, {:.0} us each", took * 1e3 / n as f64);
        drop(all);
    }

    /// What a look at how much of a texture is there costs: by questions to
    /// the host, and by the runtime's record of its views.
    #[test]
    #[ignore = "a measurement, not a check"]
    fn look_costs() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RESERVE, PAGE_READWRITE, VirtualAlloc};
        const BLOCK: usize = 64 << 10;
        for (name, blocks, there) in [("350 KB, all there", 6, 6), ("22 MB, all there", 350, 350), ("22 MB, 1 MB there", 350, 16)] {
            let make = || {
                // SAFETY: a reservation of our own, of which the first part
                // is committed and touched.
                unsafe {
                    let at = VirtualAlloc(std::ptr::null(), blocks * BLOCK, MEM_RESERVE, PAGE_READWRITE);
                    VirtualAlloc(at, there * BLOCK, MEM_COMMIT, PAGE_READWRITE);
                    std::ptr::write_bytes(at.cast::<u8>(), 1, there * BLOCK);
                    at as usize
                }
            };
            let (asked, noted) = (make(), make());
            for block in 0..there {
                crate::title_memory_view(noted + block * BLOCK, BLOCK, 9, 0);
            }
            for (how, at) in [("asking the host", asked), ("by the views", noted)] {
                const N: u32 = 200;
                let began = std::time::Instant::now();
                for _ in 0..N {
                    assert_eq!(super::mapped_bytes(at as *const u8, blocks * BLOCK), (there * BLOCK) as u64);
                }
                println!("{name}, {how}: {:.1} us a look", began.elapsed().as_secs_f64() * 1e6 / f64::from(N));
            }
            crate::inplace::views_gone(noted, blocks * BLOCK);
        }
    }

    /// What the pass over textures picked by index pays per slot outside its
    /// timed parts (2026-11-26): asking whether a staged texture's memory is
    /// all there (`staged(_, true)`, a question per 256 pages), and the
    /// fallback fingerprint over untracked source bytes after an upload or
    /// a texture found the same. For `cargo test -p victory-gpu --release --lib pass_costs --
    /// --ignored --nocapture`.
    #[test]
    #[ignore = "a measurement, not a check"]
    fn pass_costs() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RESERVE, PAGE_READWRITE, VirtualAlloc};
        use windows_sys::Win32::System::ProcessStatus::K32EmptyWorkingSet;
        use windows_sys::Win32::System::Threading::GetCurrentProcess;
        for mb in [1usize, 4, 16] {
            let len = mb << 20;
            // SAFETY: memory of our own, committed and touched.
            let at = unsafe {
                let at = VirtualAlloc(std::ptr::null(), len, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
                std::ptr::write_bytes(at.cast::<u8>(), 1, len);
                at as usize
            };
            const N: u32 = 200;
            let began = std::time::Instant::now();
            for _ in 0..N {
                assert!(super::committed(at as *const u8, len));
            }
            println!("{mb} MB, all in the working set: whether it is all there, {:.1} us", began.elapsed().as_secs_f64() * 1e6 / f64::from(N));
            // Pages out of the working set (trimmed, as Windows does to a
            // process under pressure) are asked again by a read of a byte.
            let mut worst = 0f64;
            for _ in 0..5 {
                // SAFETY: our own process.
                unsafe { K32EmptyWorkingSet(GetCurrentProcess()) };
                let began = std::time::Instant::now();
                assert!(super::committed(at as *const u8, len));
                worst = worst.max(began.elapsed().as_secs_f64() * 1e6);
            }
            println!("{mb} MB, just trimmed from the working set: {worst:.1} us");
            let began = std::time::Instant::now();
            for _ in 0..N {
                std::hint::black_box(super::fingerprint(at as u64, len as u64));
            }
            println!("{mb} MB: a fingerprint, {:.1} us", began.elapsed().as_secs_f64() * 1e6 / f64::from(N));
        }
    }

    /// The digest tells every length and every changed byte apart, zeros
    /// among them.
    #[test]
    fn a_digest_tells_bytes_apart() {
        use super::digest;
        let zeros = [0u8; 400];
        let mut seen: Vec<super::Digest> = (0..400).map(|n| digest(&zeros[..n])).collect();
        for at in 0..400 {
            for value in [1u8, 0x80, 0xff] {
                let mut bytes = zeros;
                bytes[at] = value;
                seen.push(digest(&bytes));
            }
        }
        let text: Vec<u8> = (0..400u32).map(|i| ((i * 37) >> 2) as u8).collect();
        for at in 0..399 {
            let mut bytes = text.clone();
            bytes.swap(at, at + 1);
            if bytes != text {
                seen.push(digest(&bytes));
            }
        }
        seen.push(digest(&text));
        let n = seen.len();
        seen.sort_unstable_by_key(|d| d.0);
        seen.dedup();
        assert_eq!(seen.len(), n);
        assert_eq!(digest(&text), digest(&text.clone()));
    }

    /// What a texture met for the first time costs, by step, in
    /// milliseconds a megabyte on one thread: for whether a store of
    /// detiled copies on disk could be worth it (its key is a hash of the
    /// title's bytes, so reading and hashing them stay; `VICTORY_BENCH_FILE`
    /// is a big file to read past the system's cache).
    #[test]
    #[ignore = "a measurement, not a check"]
    fn cold_texture_costs() {
        let Some(host) = crate::host::host() else { return };
        let desc = [3u32, 0, 0, 0, 1024, 0, 1024, 0xb_0001, 98, 1, 0, 0x105, 0, 0];
        // SAFETY: 56 bytes in the description's layout.
        let desc = unsafe { desc.as_ptr().cast::<crate::resource::ResourceDesc>().read_unaligned() };
        let layout = crate::resource::texture_layout(&desc).unwrap().planes[0].layout.clone();
        let size = layout.size as usize;
        let title: Vec<u8> = (0..size).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
        let (_buffer, up) = host.upload_buffer(2 * layout.size).unwrap();
        // SAFETY: the mapping.
        let up = unsafe { std::slice::from_raw_parts_mut(up, 2 * size) };
        let mut read = vec![0u8; size];
        const N: u32 = 200;
        let per_mb = |t: std::time::Duration| t.as_secs_f64() * 1e3 / (f64::from(N) * size as f64 / 1e6);
        let timed = |what: &str, f: &mut dyn FnMut()| {
            f();
            let started = std::time::Instant::now();
            (0..N).for_each(|_| f());
            println!("{what}: {:.3} ms/MB", per_mb(started.elapsed()));
        };
        timed("read through the kernel or a safe copy", &mut || {
            std::hint::black_box(crate::host::read_into(title.as_ptr(), &mut read));
        });
        timed("blake3", &mut || {
            std::hint::black_box(blake3::hash(&title));
        });
        timed("digest", &mut || {
            std::hint::black_box(super::digest(&title));
        });
        timed("detiled into upload memory", &mut || {
            let mut at = 0;
            for (mip, m) in layout.mips.iter().enumerate() {
                let pitch = (m.width as usize * 16).next_multiple_of(256);
                let len = pitch * m.height as usize;
                layout.detile(&title, mip as u32, 0, &mut up[at..at + len], pitch, len).unwrap();
                at += len.next_multiple_of(512);
            }
        });
        timed("copied into upload memory", &mut || up[..size].copy_from_slice(&title));
        if let Some(file) = std::env::var_os("VICTORY_BENCH_FILE") {
            use std::os::windows::fs::{FileExt, OpenOptionsExt};
            const NO_BUFFERING: u32 = 0x2000_0000;
            let file = std::fs::OpenOptions::new().read(true).custom_flags(NO_BUFFERING).open(file).unwrap();
            let len = file.metadata().unwrap().len();
            let mut block = vec![0u8; size + 4096];
            let skew = block.as_ptr().align_offset(4096);
            let n = size / 4096 * 4096;
            let mut at = 0u64;
            timed("read from the disk, one request at a time", &mut || {
                at = (at + 7919 * 4096 * 64) % (len - n as u64) / 4096 * 4096;
                file.seek_read(&mut block[skew..skew + n], at).unwrap();
            });
        }
    }

    #[test]
    #[ignore = "a measurement, not a check"]
    fn allocation_costs() {
        let Some(host) = crate::host::host() else { return };
        let device = &host.device;
        let not_zeroed = D3D12_HEAP_FLAG_CREATE_NOT_ZEROED;
        const N: usize = 1000;
        for size in [128u32, 512, 1024] {
            let (t, b) = (texture(size), buffer(u64::from(size * size) * 4 / 3 + 65536));
            println!("-- BC7 {size}x{size}");
            for threads in [1, 4, 8] {
                timed("texture committed", N, threads, &|_| committed(device, D3D12_HEAP_TYPE_DEFAULT, D3D12_HEAP_FLAG_NONE, &t));
                timed("texture committed not zeroed", N, threads, &|_| committed(device, D3D12_HEAP_TYPE_DEFAULT, not_zeroed, &t));
                let mapped = |flags| {
                    let b = &b;
                    move |_| {
                        let r = committed(device, D3D12_HEAP_TYPE_UPLOAD, flags, b);
                        let mut data = std::ptr::null_mut();
                        // SAFETY: a live upload buffer.
                        unsafe { r.Map(0, None, Some(&mut data)) }.unwrap();
                        // SAFETY: the first byte of the mapping (its first touch).
                        unsafe { data.cast::<u8>().write_volatile(1) };
                        r
                    }
                };
                timed("staging committed and mapped", N, threads, &mapped(D3D12_HEAP_FLAG_NONE));
                timed("staging committed and mapped, not zeroed", N, threads, &mapped(not_zeroed));
            }
            // SAFETY: plain query.
            let info = unsafe { device.GetResourceAllocationInfo(0, &[t]) };
            let per_heap = ((64u64 << 20) / info.SizeInBytes).max(1) as usize;
            let heaps: Vec<ID3D12Heap> = (0..N.div_ceil(per_heap))
                .map(|_| {
                    let desc = D3D12_HEAP_DESC {
                        SizeInBytes: per_heap as u64 * info.SizeInBytes,
                        Properties: D3D12_HEAP_PROPERTIES { Type: D3D12_HEAP_TYPE_DEFAULT, ..Default::default() },
                        Flags: D3D12_HEAP_FLAG_ALLOW_ONLY_NON_RT_DS_TEXTURES | not_zeroed,
                        ..Default::default()
                    };
                    let mut heap = None;
                    // SAFETY: plain creation.
                    unsafe { device.CreateHeap(&desc, &mut heap) }.expect("heap");
                    heap.unwrap()
                })
                .collect();
            let place = |i: usize| {
                let mut out: Option<ID3D12Resource> = None;
                let at = (i % per_heap) as u64 * info.SizeInBytes;
                // SAFETY: a part of a live heap no other texture has.
                unsafe { device.CreatePlacedResource(&heaps[i / per_heap], at, &t, D3D12_RESOURCE_STATE_COMMON, None, &mut out) }.expect("placed");
                out.unwrap()
            };
            timed("texture placed in 64 MB heaps", N, 1, &place);
            timed("texture placed in 64 MB heaps", N, 8, &place);
        }
    }
}

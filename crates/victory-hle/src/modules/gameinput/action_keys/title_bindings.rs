//! Adds keyboard records to RAGE actions before the title links the records.
//! Adapted from proneonn/Vertex@2022b711c282a2283fb0f68c5744a7587db2243c
//! crates/victory-loader/src/keyboard_events.rs (GPL-3.0-or-later).

use std::io;
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::sync::atomic::{AtomicU64, Ordering};

/// The title's action activation (it links an action's sources to it), its first 19 bytes (all
/// position independent), and its allocator `(align, size) -> block`.
const ACTIVATE: usize = 0x1d_67c0;
const ACTIVATE_PROLOGUE: [u8; 19] = [
    0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x56, 0x57, 0x55, 0x53, 0x48, 0x81, 0xec, 0xc8,
    0, 0, 0,
];
const ALLOCATE: usize = 0x4d9_c140;
const FREE: usize = 0x4d9_c130;

static BINDS: OnceLock<Vec<(u32, u32, u32)>> = OnceLock::new();
static TRAMPOLINE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static IMAGE: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static ADDED: AtomicU64 = AtomicU64::new(0);
static KEYS: [AtomicU64; super::SOURCE_WORDS] = [const { AtomicU64::new(0) }; super::SOURCE_WORDS];
static AUDIT: OnceLock<Option<Mutex<HashMap<u32, Vec<u32>>>>> = OnceLock::new();

pub(super) fn linked(key: u32) -> bool {
    let key = key as usize;
    KEYS[key / 64].load(Ordering::Acquire) & (1 << (key % 64)) != 0
}

/// The title's constructor for a list of entries, used when it loads an
/// action's bindings. It builds the entries, scratch space and source list.
const ATTACH_BINDINGS: usize = 0x140_5470;
const ATTACH_PROLOGUE: [u8; 16] = [
    0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x56, 0x57, 0x55, 0x53, 0x48, 0x83, 0xec, 0x28,
];
const ENTRY_FACTORY: usize = 0x140_5630;
const ENTRY_VTABLE: usize = 0x65b_4c80;
const SOURCE_MAP: usize = 0xab7_7e80;
const LOOK_UP_SOURCE: usize = 0x1d_6bf0;

#[repr(C)]
struct NativeList<T> {
    capacity: u32,
    count: u32,
    items: *const T,
}

#[repr(C)]
struct Descriptor {
    records: NativeList<[u32; 3]>,
    extra: [u64; 2],
}

#[repr(C)]
struct Group {
    owner: usize,
    descriptors: *const NativeList<Descriptor>,
    reserved: usize,
}

/// Use the game's constructor to add an independent entry. Existing pad
/// descriptors can be shared; changing their counts in place also changes
/// what other entries read, without growing those entries' scratch space.
unsafe extern "system" fn activate(action: usize) {
    let base = IMAGE.load(Ordering::Relaxed);
    let (id, added) = unsafe { add_entry(base, action) };
    let original = TRAMPOLINE.load(Ordering::Relaxed);
    unsafe { std::mem::transmute::<usize, unsafe extern "system" fn(usize)>(original)(action) };
    let Some(binds) = BINDS.get() else { return };
    let first = binds.partition_point(|bind| bind.0 < id);
    let last = binds.partition_point(|bind| bind.0 <= id);
    if first == last {
        return;
    }
    let (groups, table) = unsafe {
        (
            ((base + SOURCE_MAP) as *const u32).read_volatile(),
            ((base + SOURCE_MAP + 8) as *const usize).read_volatile(),
        )
    };
    let find = unsafe {
        std::mem::transmute::<usize, unsafe extern "system" fn(u32, usize, u32) -> usize>(
            base + LOOK_UP_SOURCE,
        )
    };
    let mut linked = 0;
    let audit = AUDIT.get().and_then(Option::as_ref);
    let mut linked_sources = audit.map(|_| Vec::new());
    // An entry added while its action was inactive may only be linked on
    // a later activation. Check existing sources as well as new ones.
    for &(_, key, _) in &binds[first..last] {
        if groups != 0 && table != 0 && unsafe { find(groups, table, key) } != 0 {
            KEYS[key as usize / 64].fetch_or(1 << (key % 64), Ordering::Release);
            linked += 1;
            if let Some(sources) = &mut linked_sources {
                sources.push(key);
            }
        }
    }
    if let (Some(audit), Some(sources)) = (audit, linked_sources) {
        let mut logged = audit.lock().unwrap_or_else(|error| error.into_inner());
        if logged.get(&id) != Some(&sources) {
            tracing::info!(
                action = format_args!("{id:#010x}"),
                configured = ?&binds[first..last],
                linked,
                linked_sources = ?sources,
                "native input audit"
            );
            logged.insert(id, sources);
        }
    }
    if added.is_empty() {
        return;
    }
    let times = ADDED.fetch_add(1, Ordering::Relaxed) + 1;
    if times <= 64 || times.is_power_of_two() {
        tracing::info!(action = format_args!("{id:#010x}"), keys = ?added, linked, "native keyboard entry linked");
    }
}

/// Called during the title's activation on the thread that owns the action.
unsafe fn add_entry(base: usize, action: usize) -> (u32, Vec<u32>) {
    let read32 = |at: usize| unsafe { (at as *const u32).read_volatile() };
    let read = |at: usize| unsafe { (at as *const usize).read_volatile() };
    let id = read32(action + 0x128);
    let Some(binds) = BINDS.get() else {
        return (id, Vec::new());
    };
    let start = binds.partition_point(|bind| bind.0 < id);
    let end = binds.partition_point(|bind| bind.0 <= id);
    let count = read32(action + 4) as usize;
    let entries = read(action + 8);
    if start == end || !(1..32).contains(&count) || entries == 0 {
        return (id, Vec::new());
    }
    let mut template = None;
    let mut missing = binds[start..end].to_vec();
    for i in 0..count {
        let entry = read(entries + i * 8);
        if entry == 0 || read(entry) != base + ENTRY_VTABLE {
            continue;
        }
        let owner = read(entry + 8);
        let desc = read(entry + 0x10);
        if owner == 0 || desc == 0 {
            continue;
        }
        let factory = read(owner);
        if factory == 0 || read(factory + 0x20) != base + ENTRY_FACTORY {
            continue;
        }
        let n = read32(desc + 4) as usize;
        let records = read(desc + 8);
        if n > 32 || records == 0 {
            continue;
        }
        template.get_or_insert((owner, desc));
        missing.retain(|&(_, key, _)| !(0..n).any(|i| read32(records + i * 12) == key));
    }
    let Some((owner, desc)) = template else {
        return (id, Vec::new());
    };
    if missing.is_empty() || missing.len() > 16 {
        return (id, Vec::new());
    }
    let allocate = unsafe {
        std::mem::transmute::<usize, unsafe extern "system" fn(usize, usize) -> *mut u8>(
            base + ALLOCATE,
        )
    };
    let records = unsafe { allocate(4, missing.len() * 12) }.cast::<[u32; 3]>();
    if records.is_null() {
        return (id, Vec::new());
    }
    let descriptors_buf =
        unsafe { allocate(8, missing.len() * std::mem::size_of::<Descriptor>()) }
            .cast::<Descriptor>();
    if descriptors_buf.is_null() {
        let free = unsafe {
            std::mem::transmute::<usize, unsafe extern "system" fn(*mut u8)>(base + FREE)
        };
        unsafe { free(records.cast()) };
        return (id, Vec::new());
    }
    let extra = [read(desc + 0x10) as u64, read(desc + 0x18) as u64];
    for (i, &(_, key, flags)) in missing.iter().enumerate() {
        unsafe {
            let rec = records.add(i);
            rec.write([key, 0xf000, flags]);
            descriptors_buf.add(i).write(Descriptor {
                records: NativeList {
                    capacity: 1,
                    count: 1,
                    items: rec,
                },
                extra,
            });
        }
    }
    let descriptors = NativeList {
        capacity: missing.len() as u32,
        count: missing.len() as u32,
        items: descriptors_buf,
    };
    let group = Group {
        owner,
        descriptors: &descriptors,
        reserved: 0,
    };
    let groups = NativeList {
        capacity: 1,
        count: 1,
        items: &group,
    };
    let attach = unsafe {
        std::mem::transmute::<usize, unsafe extern "system" fn(usize, *const NativeList<Group>)>(
            base + ATTACH_BINDINGS,
        )
    };
    unsafe { attach(action, &groups) };
    if read32(action + 4) as usize == count {
        let free = unsafe {
            std::mem::transmute::<usize, unsafe extern "system" fn(*mut u8)>(base + FREE)
        };
        unsafe {
            free(descriptors_buf.cast());
            free(records.cast());
        }
        return (id, Vec::new());
    }
    (id, missing.into_iter().map(|(_, key, _)| key).collect())
}

/// Puts [`activate`] in front of the title's activation.
///
/// # Safety
/// The image at `base` is mapped and none of its code has run yet.
pub(super) unsafe fn install(base: usize, bindings: Vec<(u32, u32, u32)>) -> io::Result<()> {
    AUDIT.get_or_init(|| {
        std::env::var_os("VICTORY_INPUT_AUDIT")
            .is_some_and(|value| value == "1")
            .then(|| Mutex::new(HashMap::new()))
    });
    use windows_sys::Win32::System::Diagnostics::Debug::FlushInstructionCache;
    use windows_sys::Win32::System::Memory::{
        MEM_COMMIT, MEM_RESERVE, PAGE_EXECUTE_READ, PAGE_EXECUTE_READWRITE, PAGE_READWRITE,
        VirtualAlloc, VirtualProtect,
    };
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    let at = base + ACTIVATE;
    // SAFETY: inside the mapped image; nothing runs yet.
    let found = unsafe { std::slice::from_raw_parts(at as *const u8, ACTIVATE_PROLOGUE.len()) };
    if found != ACTIVATE_PROLOGUE {
        return Err(io::Error::other(
            "unexpected RAGE action activation prologue",
        ));
    }
    let attach = unsafe {
        std::slice::from_raw_parts((base + ATTACH_BINDINGS) as *const u8, ATTACH_PROLOGUE.len())
    };
    if attach != ATTACH_PROLOGUE {
        return Err(io::Error::other("unexpected RAGE binding constructor"));
    }
    let jump = |to: usize| -> [u8; 14] {
        let mut j = [0xff, 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        j[6..].copy_from_slice(&(to as u64).to_le_bytes());
        j
    };
    // SAFETY: a fresh page of our own for the trampoline.
    let trampoline = unsafe {
        VirtualAlloc(
            std::ptr::null(),
            64,
            MEM_COMMIT | MEM_RESERVE,
            PAGE_READWRITE,
        )
    }
    .cast::<u8>();
    if trampoline.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: our page: the displaced prologue, then a jump back after it.
    unsafe {
        std::ptr::copy_nonoverlapping(
            ACTIVATE_PROLOGUE.as_ptr(),
            trampoline,
            ACTIVATE_PROLOGUE.len(),
        );
        let back = jump(at + ACTIVATE_PROLOGUE.len());
        std::ptr::copy_nonoverlapping(
            back.as_ptr(),
            trampoline.add(ACTIVATE_PROLOGUE.len()),
            back.len(),
        );
    }
    let mut protection = 0;
    if unsafe { VirtualProtect(trampoline.cast(), 64, PAGE_EXECUTE_READ, &mut protection) } == 0 {
        return Err(io::Error::last_os_error());
    }
    unsafe { FlushInstructionCache(GetCurrentProcess(), trampoline.cast(), 64) };
    BINDS
        .set(bindings)
        .map_err(|_| io::Error::other("RAGE bindings already installed"))?;
    TRAMPOLINE.store(trampoline as usize, Ordering::Relaxed);
    IMAGE.store(base, Ordering::Relaxed);
    let mut patch = [0x90u8; 19];
    patch[..14].copy_from_slice(&jump(activate as unsafe extern "system" fn(usize) as usize));
    let mut old = 0;
    // SAFETY: the title's function head (checked above), made writable for the write and put back.
    unsafe {
        if VirtualProtect(
            at as *const _,
            patch.len(),
            PAGE_EXECUTE_READWRITE,
            &mut old,
        ) == 0
        {
            return Err(io::Error::last_os_error());
        }
        std::ptr::copy_nonoverlapping(patch.as_ptr(), at as *mut u8, patch.len());
        VirtualProtect(at as *const _, patch.len(), old, &mut old);
        FlushInstructionCache(GetCurrentProcess(), at as *const _, patch.len());
    }
    tracing::info!(
        binds = BINDS.get().map_or(0, Vec::len),
        "installed native RAGE action-binding mod"
    );
    Ok(())
}

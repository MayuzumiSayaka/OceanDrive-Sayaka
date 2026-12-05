//! Clamps of many executions in one pass: the arguments of every indirect
//! execution between two points where they may change are bounded together,
//! at the first of them.
//!
//! The executions that come after it are not known yet when the pass is
//! recorded, so it reads what to clamp from a table of jobs in upload
//! memory, which the CPU goes on filling while the list is recorded: the
//! pass is as wide as the table and its threads past the count do nothing.
//! An execution that asks for a record already in the table (the title's
//! tile classes) reads the same clamped one.
//!
//! What the records charge the list's budget is as for records clamped
//! alone, times the executions that read them.

use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::hash::BuildHasherDefault;
use windows::Win32::Graphics::Direct3D12::*;
use windows::core::Interface;

use super::{Clamp, uav_barrier, uav_barrier_for};
use crate::host::{AddressHash, transition};

/// The jobs of one pass.
pub(crate) const JOBS: u32 = 256;
/// The bytes of its table in upload memory: the count, then the jobs.
pub(crate) const TABLE: u64 = 16 + 16 * JOBS as u64;
/// The bytes of a clamped record's place in the scratch buffer.
pub(crate) const SLOT: u32 = 32;
/// The source buffers a pass can read.
pub(crate) const SOURCES: usize = 4;
/// The most executions charged by one job: the most a record costs (2^26)
/// as often still fits 32 bits.
pub(crate) const TIMES: u32 = 31;

pub(crate) const SOURCE: &str = r#"
#define RS "SRV(t0), SRV(t1), SRV(t2), SRV(t3), SRV(t4), UAV(u0), UAV(u1)"
ByteAddressBuffer src0 : register(t0);
ByteAddressBuffer src1 : register(t1);
ByteAddressBuffer src2 : register(t2);
ByteAddressBuffer src3 : register(t3);
// The count, 12 bytes of nothing, then per job: source (bits 0-1), kind
// (4-7), words (8-11) and the executions that read it (16-31); the
// record's offset in the source; its place in the scratch buffer; nothing.
ByteAddressBuffer jobs : register(t4);
RWByteAddressBuffer dst_args : register(u0);
RWByteAddressBuffer budget : register(u1);
static const uint BUDGET = 1u << 27;
static const uint GROUPS = 1u << 20;
groupshared uint costs[64];
groupshared uint fits[64];
groupshared uint largest_asked;
groupshared uint all_asked;
uint load(uint source, uint at) {
    if (source == 0) return src0.Load(at);
    if (source == 1) return src1.Load(at);
    if (source == 2) return src2.Load(at);
    return src3.Load(at);
}
[RootSignature(RS)]
[numthreads(64, 1, 1)]
void main(uint3 id : SV_DispatchThreadID, uint gi : SV_GroupIndex) {
    uint count = jobs.Load(0);
    bool active = id.x < count;
    uint4 job = uint4(0, 0, 0, 0);
    uint record[5] = {0, 0, 0, 0, 0};
    uint cost = 0;
    uint asked = 0;
    uint kind = 0;
    uint words = 0;
    if (gi == 0) {
        largest_asked = 0;
        all_asked = 0;
    }
    // As the clamp of one execution (`super::SOURCE`) bounds them.
    if (active) {
        job = jobs.Load4(16 + id.x * 16);
        kind = (job.x >> 4) & 15;
        words = min((job.x >> 8) & 15, 5);
        for (uint w = 0; w < words; w++) {
            record[w] = load(job.x & 3, job.y + w * 4);
        }
        if (kind <= 1) {
            if (record[0] >= 1u << 23) {
                record[0] = 0;
                record[1] = 0;
            }
            record[1] = min(record[1], (1u << 26) / max(record[0], 1u));
            cost = record[0] * record[1];
        } else if (kind == 2) {
            uint3 g = uint3(record[0], record[1], record[2]);
            g = min(g, uint3(g.x <= WIDEST ? WIDEST : 65535u, 65535u, 65535u));
            if ((g.y != 0 && g.x > GROUPS / g.y) || (g.z != 0 && g.x * g.y > GROUPS / g.z)) {
                g = uint3(0, 0, 0);
            }
            cost = g.x * g.y * g.z * 64u;
            record[0] = g.x;
            record[1] = g.y;
            record[2] = g.z;
        } else {
            if (record[0] > 65535u) {
                record[0] = 0;
                record[1] = 0;
                record[2] = 0;
            }
            asked = record[0];
            record[1] = min(record[1], 1u);
            record[2] = min(record[2], 1u);
            cost = record[0] * record[1] * record[2] * 128u;
        }
        cost *= job.x >> 16;
    }
    costs[gi] = cost;
    GroupMemoryBarrierWithGroupSync();
    if (active && kind > 2) {
        uint was;
        InterlockedMax(largest_asked, asked, was);
        InterlockedAdd(all_asked, min(asked, 1u << 24), was);
    }
    uint first = id.x - gi;
    uint n = count > first ? min(64u, count - first) : 0u;
    if (gi == 0 && n > 0) {
        uint before;
        budget.InterlockedOr(0, 0, before);
        [allow_uav_condition]
        while (before < BUDGET) {
            uint next = before;
            for (uint j = 0; j < n; j++) {
                uint c = costs[j];
                if (c > 0 && next < BUDGET) {
                    next = (BUDGET - next < c) ? (REST ? BUDGET : next) : (next + c);
                }
            }
            if (next == before) break;
            uint prev;
            budget.InterlockedCompareExchange(0, before, next, prev);
            if (prev == before) break;
            before = prev;
        }
        uint at = before;
        uint refused = 0;
        uint biggest = 0;
        for (uint k = 0; k < n; k++) {
            uint c = costs[k];
            uint fit = 1;
            if (c > 0) {
                fit = (at < BUDGET && BUDGET - at >= c) ? 1u : 0u;
                at = (at >= BUDGET || BUDGET - at < c) ? (REST ? BUDGET : at) : (at + c);
                refused += 1 - fit;
                biggest = max(biggest, c);
            }
            fits[k] = fit;
        }
        // Diagnostics: the records that run empty for want of budget, and
        // the largest cost there was (small ones are not told).
        uint told;
        if (refused > 0) {
            budget.InterlockedAdd(12, refused, told);
        }
        if (biggest >= (1u << 22)) {
            budget.InterlockedMax(16, biggest, told);
        }
    }
    GroupMemoryBarrierWithGroupSync();
    if (gi == 0 && n > 0 && all_asked > 0) {
        uint was;
        budget.InterlockedMax(4, largest_asked, was);
        budget.InterlockedAdd(8, all_asked, was);
    }
    if (!active) {
        return;
    }
    if (fits[gi] == 0) {
        record[0] = 0;
        record[1] = 0;
        if (kind > 1) {
            record[2] = 0;
        }
    }
    for (uint s = 0; s < words; s++) {
        dst_args.Store(job.z + s * 4, record[s]);
    }
}
"#;

/// The words of a record of `kind` (PC argument numbering).
pub(crate) fn words(kind: u32) -> Option<u32> {
    super::min_stride(kind).map(|bytes| bytes / 4)
}

/// A job's first word.
pub(crate) fn job(source: u32, kind: u32, times: u32) -> u32 {
    source | (kind << 4) | (words(kind).unwrap_or(0) << 8) | (times << 16)
}

/// The jobs of a pass as the CPU fills them ([`SOURCE`]), and where it
/// keeps which record is where.
#[derive(Default)]
pub(crate) struct Table {
    /// The table in upload memory ([`TABLE`] bytes).
    at: usize,
    /// The place of the first clamped record in the scratch buffer.
    base: u32,
    /// The host copies it can read, by number ([`crate::shadow::Shadow::id`];
    /// 0: none).
    sources: [u64; SOURCES],
    count: u32,
    /// Latest job and use count for a packed (source, offset, kind).
    known: HashMap<u64, Job, BuildHasherDefault<AddressHash>>,
    #[cfg(feature = "diagnostics")]
    reference: Option<ReferenceJobs>,
}

#[derive(Clone, Copy)]
struct Job {
    index: u32,
    times: u32,
}

#[cfg(feature = "diagnostics")]
#[derive(Default)]
struct ReferenceJobs {
    times: Vec<u32>,
    known: HashMap<(u32, u32, u32), u32>,
}

#[cfg(feature = "diagnostics")]
impl ReferenceJobs {
    fn place(&mut self, key: (u32, u32, u32)) -> Option<Job> {
        if let Some(&index) = self.known.get(&key) && self.times[index as usize] < TIMES {
            self.times[index as usize] += 1;
            return Some(Job { index, times: self.times[index as usize] });
        }
        let index = self.times.len() as u32;
        if index == JOBS {
            return None;
        }
        self.times.push(1);
        self.known.insert(key, index);
        Some(Job { index, times: 1 })
    }
}

#[cfg(feature = "diagnostics")]
fn packed_jobs() -> bool {
    static BIT: std::sync::OnceLock<Option<u32>> = std::sync::OnceLock::new();
    if let Some(bit) = *BIT.get_or_init(|| crate::ab::bit("VICTORY_PACKED_CLAMP_JOBS")) {
        return crate::ab::on(bit);
    }
    true
}

impl Table {
    /// A table at `at`, with no job yet.
    ///
    /// # Safety
    /// `at` is [`TABLE`] bytes of mapped upload memory, 4-byte aligned, that
    /// live until the list that reads them is recorded and is not run
    /// before.
    pub(crate) unsafe fn new(at: *mut u8, base: u32, sources: [u64; SOURCES]) -> Table {
        // SAFETY: the caller's.
        unsafe { at.cast::<u32>().write_volatile(0) };
        Table {
            at: at as usize,
            base,
            sources,
            #[cfg(feature = "diagnostics")]
            reference: (!packed_jobs()).then(ReferenceJobs::default),
            ..Table::default()
        }
    }

    fn find_job(&mut self, source: u32, offset: u32, kind: u32) -> Option<Job> {
        #[cfg(feature = "diagnostics")]
        if let Some(reference) = &mut self.reference {
            return reference.place((source, offset, kind));
        }

        let key = u64::from(offset) | (u64::from(source) << 32) | (u64::from(kind) << 34);
        let mut entry = self.known.entry(key);
        if let Entry::Occupied(job) = &mut entry && job.get().times < TIMES {
            let job = job.get_mut();
            job.times += 1;
            return Some(*job);
        }
        let index = self.count;
        if index == JOBS {
            return None;
        }
        let job = Job { index, times: 1 };
        match entry {
            Entry::Occupied(mut entry) => { entry.insert(job); }
            Entry::Vacant(entry) => { entry.insert(job); }
        }
        self.count += 1;
        Some(job)
    }

    /// The place in the scratch buffer of the record of `kind` at `offset`
    /// of the host copy `id`, once the pass has run: a job of it is added if
    /// there is none. `None` if the pass cannot read that copy or has no
    /// room for another job.
    pub(crate) fn place(&mut self, id: u64, offset: u64, kind: u32) -> Option<u64> {
        let source = self.sources.iter().position(|&s| s == id)? as u32;
        let offset = u32::try_from(offset).ok().filter(|o| o.is_multiple_of(4))?;
        offset.checked_add(words(kind)? * 4)?;
        let Job { index, times } = self.find_job(source, offset, kind)?;
        let table = self.at as *mut u32;
        let place = self.base + index * SLOT;
        // SAFETY: the job number is below [`JOBS`] and the table is mapped.
        unsafe {
            let to = table.add(4 + 4 * index as usize);
            to.write_volatile(job(source, kind, times));
            if times == 1 {
                to.add(1).write_volatile(offset);
                to.add(2).write_volatile(place);
                to.add(3).write_volatile(0);
                table.write_volatile(index + 1);
            }
        }
        Some(u64::from(place))
    }
}

#[cfg(all(test, feature = "diagnostics"))]
#[test]
fn packed_jobs_write_the_same_clamp_table_as_the_reference() {
    let mut fast_bytes = [0xaaaa_aaaau32; TABLE as usize / 4];
    let mut reference_bytes = fast_bytes;
    let sources = [7, 9, 13, 15];
    // SAFETY: both arrays are aligned and cover the complete job table.
    let (mut fast, mut reference) = unsafe {
        (
            Table::new(fast_bytes.as_mut_ptr().cast(), 4096, sources),
            Table::new(reference_bytes.as_mut_ptr().cast(), 4096, sources),
        )
    };
    fast.reference = None;
    reference.reference = Some(ReferenceJobs::default());
    let mut compare = |id, offset, kind| {
        assert_eq!(fast.place(id, offset, kind), reference.place(id, offset, kind));
    };
    for _ in 0..TIMES + 2 {
        for kind in [0, 1, 2, 10] {
            for id in sources {
                compare(id, 4, kind);
            }
        }
    }
    for i in 0..JOBS + 8 {
        compare(9, u64::from(i) * 32, 2);
    }
    compare(7, 4, 1);
    compare(9, 3, 2);
    compare(7, u64::from(u32::MAX) - 3, 0);
    compare(15, 4, u32::MAX);
    compare(1, 4, 2);
    assert_eq!(fast_bytes, reference_bytes);
}

/// Records the pass over the table at `jobs` (a host address) into `dst`,
/// which is in state `before` and left in `INDIRECT_ARGUMENT`: after every
/// earlier shader write (the title's argument passes), before what reads
/// the clamped records.
pub(super) fn record(
    c: &Clamp,
    host_list: Option<&crate::host::HostList>,
    l: &ID3D12GraphicsCommandList,
    (dst, before): (&ID3D12Resource, D3D12_RESOURCE_STATES),
    budget: u64,
    sources: [u64; SOURCES],
    jobs: u64,
    uav_resources: &[&ID3D12Resource],
) {
    let after = transition(
        dst,
        D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
        D3D12_RESOURCE_STATE_INDIRECT_ARGUMENT,
    );
    let mut barriers = [
        transition(dst, before, D3D12_RESOURCE_STATE_UNORDERED_ACCESS),
        uav_barrier(),
        uav_barrier(),
        uav_barrier(),
        uav_barrier(),
        uav_barrier(),
        uav_barrier(),
    ];
    let mut n = 1usize;
    if uav_resources.is_empty() {
        barriers[n] = uav_barrier();
        n += 1;
    } else {
        let mut seen = [std::ptr::null_mut::<std::ffi::c_void>(); SOURCES + 1];
        let mut seen_len = 0usize;
        for &res in uav_resources {
            let raw = res.as_raw();
            if !seen[..seen_len].contains(&raw) && n < barriers.len() {
                seen[seen_len] = raw;
                seen_len += 1;
                barriers[n] = uav_barrier_for(res);
                n += 1;
            }
        }
    }
    // SAFETY: an open list; our root signature and pipeline; live buffers:
    // the sources and the table are read in the common state (promoted).
    unsafe {
        if let Some(hl) = host_list {
            hl.push_barriers(&barriers[..n]);
            hl.flush_barriers();
        } else {
            l.ResourceBarrier(&barriers[..n]);
        }
        l.SetComputeRootSignature(&c.root);
        l.SetPipelineState(&c.pso);
        for (i, source) in sources.into_iter().enumerate() {
            l.SetComputeRootShaderResourceView(i as u32, source);
        }
        l.SetComputeRootShaderResourceView(SOURCES as u32, jobs);
        l.SetComputeRootUnorderedAccessView(SOURCES as u32 + 1, dst.GetGPUVirtualAddress());
        l.SetComputeRootUnorderedAccessView(SOURCES as u32 + 2, budget);
        l.Dispatch(JOBS.div_ceil(64), 1, 1);
        // Nothing else the pass writes is read before the next full wait
        // (the budget, by the next pass): only the records have to be there.
        if let Some(hl) = host_list {
            hl.push_barriers(&[after]);
            hl.flush_barriers();
        } else {
            l.ResourceBarrier(&[after]);
        }
    }
}

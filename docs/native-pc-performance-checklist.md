# Ocean Drive native PC performance checklist

## Objective

Complete this checklist to reduce gameplay-time graphics adaptation, CPU submission
cost, stutters, RAM use and VRAM use. Make PC-compatible resources authoritative
where possible instead of keeping an Xbox representation and a PC representation
of the same data. Eliminate avoidable duplicate backing, stale caches and staging
retention. Do not interpret a second virtual mapping of the same physical pages
as a second physical copy.

This is an implementation and validation goal, not a claim that a complete binary
conversion has already been demonstrated. The latest capture established no
meaningful overall FPS improvement. Runtime-generated data still needs correct
runtime handling; static conversion must not bake in changing values.

## Completion rules

- Check an item only after its implementation and acceptance conditions are met.
- Preserve existing user changes, controls and graphics settings; make changes
  non-destructively and retain a runnable comparison build.
- Enforce freshness through write/remap producers and resource lifetimes. Do not
  add redundant hot-path verification or delete required synchronization.
- Validate gameplay gains using the same scene/route, settings, foreground state,
  frame-generation state and cache state. Separate rendered and generated FPS.
- Measure memory by category and lifetime. Count shared physical backing once;
  distinguish resident usage, committed bytes, reserved heaps and reusable holes.
- A cache hit, successful compilation or isolated microbenchmark is not proof of
  a whole-game improvement. Keep experimental regressions disabled by default.
- Keep raw traces and harness artifacts local and untracked. Record concise
  results here or in progress notes, without committing evidence bundles.

## Checklist

- [ ] **1. Rewrite eligible graphics-command producers ahead of gameplay.**
  - Inventory imported graphics entry points and binary routines that directly
    construct Xbox command structures; identify arguments, callers and ownership.
  - Implement and validate ahead-of-time patches/recompilation for identified
    routines to issue compatible Windows operations.
  - Acceptance: supported paths bypass their former runtime adaptation without
    changing output or ordering; remaining paths and reasons are documented.
  - Current: import interception exists; broader binary rewriting is proposed.
  - The existing loader has four optional graphics call-site patches. The
    read-only tool documented in `docs/native-graphics-inventory.md` inventories
    IAT/thunk calls and unresolved indirect-call candidates in unwind ranges.
    This does not yet establish complete producer coverage or patch eligibility.
  - Typed scalar root-constant producers now pack adjacent same-stage updates
    into one recording header and one worker state-lock batch. Draws, dispatches,
    other bindings and stage changes preserve batch boundaries. Nine recording,
    state-equivalence and zero-cursor invariant tests passed; runtime compilation
    passed. Existing game logs use the affected thin path. Actual live batch sizes
    and net CPU savings remain to be measured.

- [ ] **2. Make resource representation Windows-compatible throughout.**
  - Adapt handles, descriptors, GPU addresses, layouts and synchronization used
    by rewritten producers and their consumers.
  - Acceptance: affected paths directly consume PC resources, with no hidden
    dependence on the retired Xbox representation.

- [ ] **3. Convert eligible static assets offline.**
  - [x] Identify standalone texture stores as a first entry point and record
    the implementation sequence in `docs/offline-texture-conversion-plan.md`.
  - Identify archive/index formats, compression, texture layouts, mesh layouts
    and asset identifiers; build a reproducible converter and manifest.
  - Validate converted bytes, mip chains, formats and geometry against source
    semantics; preserve originals and write converted output separately.
  - Acceptance: supported static assets are converted before play and do not
    repeat their layout conversion while loading during gameplay.

- [ ] **4. Load converted assets directly.**
  - Offline conversions now emit bounded, versioned decoded-chunk-to-texture
    provenance records, including cross-chunk coverage and exact layout/DDS keys.
    Runtime publication now assembles matched decoded chunks across completed
    requests and mapped aliases, before reporting completion. Known writes,
    opened guard scope, remaps and unclassified writes expire affected evidence.
    Full, guarded 2D/array chains can read DDS rows before making a tiled snapshot;
    incomplete/untracked cases retain the old path. Candidate metadata is bounded
    and retains no payload or title allocation. The upload carries a guarded
    revision instead of requiring a source digest. The original stream decode
    and backing remain; skipping them and adapting CPU consumers are still open.
    Offline-index validation: 11 relevant tests passed. Eight installed assets produced 25
    source segments (seven textures crossed chunks); independent parsing verified
    complete coverage, bounds and DDS references. No gameplay gain is claimed.
  - Streaming producer correction: completed writes through runtime-owned section
    aliases now publish all shown title ranges in one write-journal transaction
    without opening the title aliases' CPU write guards. Changed source proofs
    expire; later native CPU stores still fault. Raw writes through title virtual
    addresses retain their required kernel-write handling. Direct provenance
    publication/consumption now uses these preserved guards.
    Validation: 50 write-tracking tests, 18 DirectStorage tests and three physical
    page tests passed (one existing benchmark ignored). The regression uses a
    third writable section view, confirms both title aliases remain read-only,
    preserves an untouched block's proof and observes a later native atomic store.
    Live fault/reprotection counts and frame-time savings remain unmeasured.
  - Runtime validation: 126 tests passed, eight existing measurement/reference
    cases ignored. The isolated streamed-source fixture uploads every mip from
    DDS with zero tiled snapshot bytes and no source digest, then observes a
    native write through another alias and falls back to the changed source.
    Interval coverage is checked against an independent byte oracle; metadata
    eviction retires tokens. Completion retains the actual written sections
    through publication instead of resolving page numbers a second time.
  - Current: opt-in preconverted DDS rows can bypass snapshot/hash/detiling using
    complete streamed provenance, or bypass detiling after an exact source match.
    Original decompression/backing remain; duplicate backing is not eliminated.
  - Redirect supported loading requests to the converted package while preserving
    the game's identifiers, metadata, streaming behavior and range semantics.
  - Acceptance: loading creates PC-ready resources without first constructing
    a temporary Xbox-layout asset; fallback coverage is explicitly recorded.

- [ ] **5. Eliminate avoidable Xbox/PC duplicate memory.**
  - Inventory source backing, CPU mirrors, device-local copies, converted
    textures, staging, snapshots, readbacks, caches and in-flight retention.
  - Use one authoritative backing for each supported resource; extend sharing
    where valid and release redundant source data after conversion/upload.
  - Give every remaining copy an explicit purpose, owner and release condition.
  - Acceptance: measured RAM/VRAM accounting shows eliminated duplication;
    resources do not retain both representations merely because the port used
    to need them. Preserve in-flight GPU work and required CPU access.
  - Current: some buffers share title storage; textures and other buffers still
    have separate representations. Upload snapshots remain for pending work.
  - CPU references used to detect GPU buffer writes now reserve a stable virtual
    address range and commit backing only for declared write ranges, rounded to
    64 KiB. They no longer allocate full-buffer heap capacity. These references
    remain necessary to distinguish GPU writes from concurrent CPU writes;
    pending flights and landing workers retain ownership until copy-back ends.
    Existing opt-in retained references keep their separate lifetime/budget.
    This does not eliminate the original source or GPU buffer representation.
  - Scattered read-only root SRVs: byte and 16-bit buffer loads now use the
    existing physical-page directory instead of excluding the entire root slot
    from that path. Mixed dword/narrow reads retain a single interpretation.
    Signed extension, containing-word alignment, page-crossing halfwords and
    logical byte/halfword bounds are handled in the precompiled PC shader.
    Global narrow reads also use those rules. Typed buffer accesses and registered
    GPU-authored buffers still retain their existing representations; this does
    not establish that every buffer can discard its mirror. The translator's
    source fingerprint invalidates affected cached translations automatically.
    Global VGPR offsets copied from root constants are now classified as numeric
    offsets rather than second root addresses. Validation: both executable
    page-read tests passed on hardware and WARP (nine narrow/mixed access modes,
    plus existing scalar/vector/global dword reads), and 38 resource-tracking
    checks passed. Coverage includes unaligned roots, signed extension, missing
    pages, word/page crossings, partial/empty views and offset overflow. Actual
    game mirror savings, coverage and frame-time effects remain unmeasured.
  - Heap reclamation: sparse-heap relocation now claims the selected allocation
    revision under the pool lock. Allocation/free/reuse invalidates an old
    selection; cancellation cannot change a replacement heap in a reused slot.
    Candidate membership uses a keyed lookup during the resource scan. This
    fixes a reclamation race, but released bytes and live FPS still need capture.
    Validation: 17 pool tests passed, including allocation-after-snapshot,
    equal-byte piece reuse, and cancellation after heap-slot reuse; the runtime
    compilation check passed.

- [ ] **6. Adapt CPU reads and writes of converted resources.**
  - Trace CPU consumers, mutations, aliases and remaps that assume Xbox layouts.
  - Patch those accesses or provide an explicit compatible representation with
    a bounded lifetime, instead of retaining unrestricted duplicate backing.
  - Acceptance: source removal remains correct across CPU access, updates,
    streaming, address reuse and resource release.

- [ ] **7. Bound streaming/upload memory and prepare resources early.**
  - Schedule conversion/upload as data becomes ready, with bounded staging and
    residency budgets; release idle allocations after their actual last use.
  - Reclaim sparse texture heaps and prevent cache/snapshot growth over long
    driving sessions. Cache capacity must not be treated as released VRAM.
  - Acceptance: same-route captures show read-to-first-usable-draw latency and
    RAM/VRAM high-water marks; retained allocations have justified lifetimes
    and repeated sessions do not accumulate unnecessary memory.
  - Current: upload-ahead, memory reclamation and bounded texture draining exist;
    fragmentation and streaming stalls remain.
  - Completed CPU buffer references now obey a strict committed-byte pool budget
    (512 MiB normally, 128 MiB under pressure), plus the configured entry count.
    Oversized entries are released without discarding smaller entries that fit.
    Reserved virtual space, committed backing, and idle-pool commitment are
    logged separately at the existing aggregate reporting interval; none is
    presented as measured resident RAM. Live savings and FPS remain unmeasured.
    Validation: 53 snapshot/copy-back checks and 30 refresh checks passed (five
    existing benchmark cases ignored); the diagnostics runtime compilation check
    passed. A 128 MiB synthetic reservation with two separated write ranges
    committed only 128 KiB, left the gap reserved, and preserved pointer offsets
    and bytes across repeated preparation. This is an allocator result, not a
    measured reduction in the game's working set.
  - Upload acquisition: the latest pre-change run spent 5.20 ms/frame acquiring
    submission upload memory, including 5.19 ms in native allocation, despite
    118 MiB idle in the upload pool. Exact-size-only reuse could churn between
    size classes at its existing byte cap. Acquisition now prefers an exact
    completed buffer, then the smallest completed buffer no more than twice
    the requested capacity and no larger than the current part limit. It never
    borrows an in-flight buffer or increases the pool's byte budget. Aggregate
    counters report larger-class reuse and excess leased capacity, separately
    from resident usage. Live allocation/frame-time improvement remains unmeasured.
    Validation: five pool-retention/reuse tests and six upload tests passed;
    two existing benchmarks were ignored. Coverage includes exact-size LIFO,
    best-fit bounds, part limits, in-flight exclusion, GPU byte preservation,
    and native/direct scatter equivalence. A synthetic 100-request alternating
    size-class sequence incurred 100 allocations with exact-only reuse and zero
    with fitted reuse after the same initial allocation and at the same byte cap.

- [ ] **8. Fix materialization and mapping-access stalls.**
  - Separate page preparation, mapping-lock acquisition, retries, alias draining
    and copying in the current combined timer; identify the actual wait owner.
  - [x] Split the opt-in combined timer into materialization, lock acquisition,
    alias resolution, read draining and byte-copy phases; measure mapping-writer
    acquisition and hold times too.
  - [x] Copies with retained owners for both private reservations no longer
    materialize xmem views or wait for unrelated global remapping.
  - [x] Shared-backed sources can now be borrowed directly into owned private
    destinations. Contiguous or fragmented source windows stay alive through
    their callback; borrowing occurs after pending destination reads drain.
    This avoids source materialization and the global mapping lease for covered
    copies, with no additional payload snapshot. Other copies retain the normal
    path. Aggregate logs report coverage; live savings are still unmeasured.
    Validation: 30 refresh tests passed, three ignored, using the existing
    harness's serial execution requirement. Includes borrowing during an
    unrelated remap, reader ordering, protected destinations, and retained
    destination ownership through successful borrowing and native fallback.
    The HLE test retaining real section windows after their views and physical
    pages are released also passed. Runtime compilation passed. This does not
    establish a live frame-time gain or permit removal of the original backing.
  - Remove avoidable blocking/repeated work at its producer while preserving
    mapping stability for active CPU/GPU operations.
  - Acceptance: reproduce and reduce the measured waits without lost writes,
    stale aliases or new correctness failures.
  - Latest evidence: combined phase averaged 4.13 ms per rendered frame and one
    operation reached 118 ms; its timer does not isolate lock waiting alone.

- [ ] **9. Reduce descriptor synchronization work.**
  - Record exact descriptor writes where producers expose them and process only
    affected records. Retain dirty-subpage comparisons for unknown raw stores.
  - Acceptance: fewer records inspected and lower synchronization time in the
    same workload, including direct writes, descriptor copies and remaps.
  - [x] Reuse per-worker scan scratch and hoist immutable frame policy.
  - Current: broad raw-write comparisons remain; exact-record producer coverage
    has not been established.

- [ ] **10. Avoid unnecessary unchanged-buffer refresh jobs.**
  - Reuse valid read/refresh proofs until a relevant CPU/GPU write or remap;
    avoid creating or scheduling work that its producer already knows is moot.
  - Acceptance: preserve mixed/overlapping writes, aliases and remaps while
    reducing actual preparation time in representative workloads.
  - Current: batched journals and compiled refresh plans exist. Aggressive
    early filtering is optional because mixed-write microbenchmarks regressed.

- [ ] **11. Prepare shaders and complete pipeline signatures before use.**
  - Audit existing translation caches, recorded-pipeline warm-up, startup reuse
    and discovery of new pipeline combinations; fix demonstrated gaps.
  - Acceptance: discovered signatures persist and warm correctly across runs;
    first-use misses and compilation stalls are measured and explained.
  - Current: content-keyed shader caches, pipeline libraries, startup reuse and
    background persistence already exist. New runtime states can still miss.
  - [ ] Preserve first-use order and rank background pipeline preparation.
    - Current: `crates/victory-gpu/src/pipeline/library.rs` records used pipeline
      keys in a `HashSet`, so persistence loses their first-use order.
      `pipeline/make.rs` queues early builds in creation order. Membership alone
      cannot put the opening scene's first-needed pipelines ahead of later ones.
    - Record the first request for each complete pipeline key in an ordered,
      deduplicated journal. Persist through a background writer; keep file I/O
      out of draw/dispatch submission. Flush pending entries on normal shutdown,
      tolerate a partial final record, and preserve earlier valid entries.
    - Assign stable ranks when loading the journal and use them to order eligible
      background builds. Preserve requested-work promotion, screen/bake priorities
      and slow-compile concurrency limits. Pipelines absent from earlier runs
      still need discovery and first-use handling; ranking is not proof of readiness.
    - Keep complete shader/state identity and existing cache invalidation in
      pipeline signatures. Scope device-owned objects to their device/process.
    - Add optional first-use/build timing records: pipeline key, first-use rank,
      ready/cold state, queue wait, build duration and frame/present milestone.
      Use these to distinguish scheduling delays from translation/driver cost.
    - Validate duplicate keys, stable ordering across reload, old unordered-list
      migration, incomplete writes, shutdown flushing and promotion of queued
      work without duplicate builds. Preserve current warm-cache behavior.
    - Acceptance: a matched repeated launch starts earlier-needed pipelines
      first and reduces first-use waits or missed passes without starving urgent
      work or losing one-time scene/bake output. Compare startup time, first-world
      frame time, missed passes, median/p95 frame time and retained cache memory.
      Test cold and warm caches separately; a new scene can still introduce misses.

- [ ] **12. Precompute/cache reusable calculations with bounded memory.**
  - Audit immutable layouts, command-list dependencies, descriptor metadata,
    upload/scatter geometry and repeated calculations throughout these paths.
  - Cache metadata only where keys fully describe it; retain current payloads,
    addresses, mappings, resource ownership and fence dependencies.
  - Acceptance: demonstrate useful live hit rates and net preparation savings;
    remove or adjust caches that cost more than they save or retain needless RAM.
  - [x] Cache immutable console texture-layout metadata (64 entries per thread).
  - [x] Cache upload layout geometry (four bounded entries per thread).
  - [x] Document existing precomputation and remaining opportunities in
    `docs/nvidia-performance.md`.
  - Current: upload-layout reuse was only 4.8% in the latest run. Synthetic gains
    have not produced a measurable whole-game FPS improvement.

- [x] **13. Restore Streamline presentation bookkeeping.**
  - DLSS without frame generation uses the existing presentation proxy by
    default; the FG path retains its own presentation handling.
  - Validation: the GPU smoke check completed 120 upscales/presents, and the
    subsequent game run reported the proxy active with no missing-presentation
    error. This does not establish that all driver/runtime memory is reclaimed.

- [ ] **14. Complete DirectStorage memory accounting and queue behavior.**
  - [ ] Charge all temporary decode allocations to the streaming budget (item 7).
    - Implemented: admission now reserves file input, combined intermediate
      capacity, possible scattered output and BCPack records/history. The decoder
      exposes scratch size from its shared format geometry. Borrowed memory and
      final title backing are not additional staging. Combined decode explicitly
      drops compressed input before BCPack/output allocation, so its reservation
      is the maximum overlapping phase rather than the sum of disjoint phases.
      Oversized reads fail without allocation; eligible heads in other queues
      can use spare budget while one lane waits. Running jobs retire reservations
      on both success and failure. Aggregate logs expose current/peak/limit,
      waits, oversized counts and persistent zlib-state count. Ownership and
      exclusions are documented in `docs/streaming-memory.md`. Controlled live
      memory/throughput/readiness and driving-tail acceptance remain open.
      Validation: 12 retained BCPack tests and 23 DirectStorage tests passed;
      three existing benchmark/reference cases were ignored. Coverage includes
      file/memory inputs, combined decode into scattered pages across a partial
      page boundary, concurrent queue reservations, budget waits, close/discard,
      failure retirement and ordered oversized failure followed by valid work.
    - Inventory owned input, intermediate buffers, destination staging and codec
      scratch for each request path. Charge actual temporary ownership; borrowed
      input and the title's final destination are not additional staging copies.
    - Compute the required reservation before admitting a request. Transfer its
      ownership with queued/running work and release it on success, decode/read
      failure, cancellation and queue close. Include overlapping decode-stage
      lifetimes rather than assuming one buffer replaces another immediately.
    - Define oversized-request handling explicitly: fail with the appropriate
      result or use a bounded supported path, without waiting forever for a
      reservation larger than the budget. Keep arithmetic and size validation at
      request admission, rather than adding repeated checks to consuming paths.
    - Expose aggregate current/peak staging bytes and budget waits alongside
      existing streaming timings. Distinguish budgeted bytes from resident RAM.
    - Validate file and memory sources, zlib-only, BCPack-only and combined paths,
      concurrent queues, oversized requests, failures and close with work pending.
    - Acceptance: all temporary decode ownership is accounted for, reservations
      return to zero after drain/close, and concurrent streaming stays within the
      configured budget. Measure process commitment, staging peaks, throughput,
      read-to-first-usable-draw latency and driving p95 at the same budget.
  - [ ] Implement missing queue methods using the supported console interface ABI.
    - Current: `QUEUE_VTABLE` still has placeholders for fence signals (0x28),
      cancellation by tag (0x38), error event (0x48), error record (0x50) and queue
      information (0x58). Confirm argument layouts and interface versions before
      implementing each slot.
    - Fence signals must become visible only after preceding queue work completes,
      including failures/cancellation as required by the interface. Retain the
      fence until its queued signal is retired and preserve status-entry ordering.
    - Match cancellation tags with the requested mask/value and an enqueue-sequence
      cutoff. Cancel eligible work that has not started; do not cancel later
      requests accidentally or release buffers still used by running workers.
      Preserve completion ordering and the interface's cancellation/error rules.
    - Implement error-event ownership, error-record layout and retrieval/reset
      semantics, plus queue-information fields from authoritative queue state.
      Preserve the first-failure ordering already used for status entries.
    - Validate fence/status ordering, matching and nonmatching tags, cancellation
      before/after submit and during admission waits, later enqueues, error
      retrieval/reset, repeated queries, and close with queued/in-flight work.
    - Acceptance: supported methods return correct results and lifetimes under
      deterministic queue tests and a fixture that exercises each method. Check
      the current title for regressions and record which methods it actually
      calls. Broader API coverage alone does not establish an FPS improvement.

## Final acceptance

- [ ] Complete every open item above and document any remaining necessary
  runtime adaptation and copies, including why they cannot be removed.
- [ ] Establish a controlled rendered-FPS/frame-time comparison, including tail
  latency during driving and streaming, rather than attributing scene changes
  or generated frames to an optimization.
- [ ] Establish RAM/VRAM reductions with category accounting and long-session
  stability; no avoidable dual Xbox/PC resource representation remains in
  the converted paths.
- [ ] Build a runnable local package with source, runtime dependencies and
  preserved settings; leave commits ready for review without merging/publishing
  unless separately authorized.

## Starting priority

Fix the measured materialization/mapping stalls and memory pressure, trace
write producers, then develop offline conversion/direct loading for an asset
class. Expand binary command rewriting together with its resource representation.

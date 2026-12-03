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

Implementation workflow: finish the remaining checklist code before running
further builds, tests, benchmarks or gameplay validation. Run the accumulated
validation as one final batch. Keep unvalidated implementation separate from
completed acceptance; the current user-requested test deferral does not prove
correctness or performance.

- [ ] **1. Rewrite eligible graphics-command producers ahead of gameplay.**
  - Inventory imported graphics entry points and binary routines that directly
    construct Xbox command structures; identify arguments, callers and ownership.
  - Implement and validate ahead-of-time patches/recompilation for identified
    routines to issue compatible Windows operations.
  - Acceptance: supported paths bypass their former runtime adaptation without
    changing output or ordering; remaining paths and reasons are documented.
  - Current: import interception exists; broader binary rewriting is proposed.
  - Image preparation now emits 52 optional graphics and compute call-site
    replacements into a separate PE cache variant, including the shared
    enhanced-barrier flush at RVA `0x320fd` and the buffer, texture and
    whole-resource copy branches of the helper at `0x4f4210`, plus the
    full-target color and depth/stencil clears in the pass helper at
    `0x50a5eb0`. Five further sites are written for a resolved buffer copy,
    two texture copy shapes and two driver hint toggles. Their original
    operands and continuations are preserved in cache image revision
    `native-r19`. They await validation. This includes the root
    SRV, root UAV and constant-array branches adjacent to the two existing
    graphics-table sites as well as ten corresponding compute binding sites
    and four compute pipeline or root-signature calls. The compute signature
    bridge preserves the title's comparison and returns the post-call value
    for the title to store.
    Adjacent group flushes with no intervening command now emit one global
    UAV barrier in deferred playback. Legacy barrier translation allocates
    overflow storage only when more than 13 Windows barriers are actually
    emitted. It folds adjacent global UAV barriers and an identical tail
    wait. Optional `VICTORY_SCOPED_BUFFER_BARRIERS=1` rewrites verified
    whole-buffer UAV-to-UAV groups to Windows resource-scoped waits for
    exclusive, committed card copies. Deferred playback checks the recorded
    buffer identity before emitting scoped waits and uses the global wait
    if any entry is ineligible. Broader group coverage and validation remain
    open.
    Both compute table paths in each function are rewritten together to
    preserve the shared loop continuation. Four direct draws and ten
    single-record indirect sites preserve the original Windows ABI inputs.
    Loading fills only their
    process-specific call addresses. A read-only pass against the local
    executable matched all 52 original byte spans in executable sections,
    with no overlap between sites or with DIR64 relocations. This confirms
    input eligibility and leaves bridge execution and gameplay ordering open.
    The loader binds bridge addresses by page, and benchmark reports include
    the number of entries selected by each run's flags.
    The graphics pipeline and root-signature binds use two entries in one
    prepared instruction span. The optional PSO check, the original signature
    entry at `0x327bc` and the return to `0x327cb` remain in place.
    Primitive topology and stencil reference now enter the typed Windows
    recording path. The title still selects their values and tracks changes.
    Scissor, viewport and blend-factor binds use the original arrays and
    state pointers. Their three bridge addresses live in bytes skipped by
    the prepared topology path, allowing the original short calls and
    subsequent title bookkeeping to fit in place.
    Vertex and index binding now use the title's existing Windows-format
    stack records directly through typed list entries. The separate null
    route still clears the index binding.
    Render-target binding and depth bounds enter the existing Windows typed
    recording path with the original arrays, depth pointer and float operands.
    Resource state tracking remains owned by their native command list.
    The prepared shading-rate and pixel-depth-order hint sites preserve
    the runtime's existing behavior and forward the original operands for
    other command-list implementations.
    The read-only tool documented in `docs/native-graphics-inventory.md` inventories
    IAT/thunk calls and unresolved indirect-call candidates in unwind ranges.
    It now records local receiver and vtable loads for indirect calls and tail
    jumps. Interface ownership and alternate entries still need separate proof.
    Image preparation rejects overlapping selected replacements before editing
    bytes. Load-time bridge binding writes each page independently, including
    bridge addresses split across two pages. Validation is pending.
    The launcher's `--prepare` path now writes the selected Windows image
    before warming shaders and pipelines. `victory run GAME --prepare-image`
    exposes the same operation and exits before mapping or starting the title.
    Gameplay still resolves the process-specific bridge addresses. Image
    preparation reuses the original file buffer in place, and equality checks
    against an existing cache entry read in 64 KiB chunks. This removes two
    transient image-sized allocations from peak launch memory. Validation
    is pending.
  - Typed scalar root-constant producers now pack adjacent same-stage updates
    into one recording header and one worker state-lock batch. Draws, dispatches,
    other bindings and stage changes preserve batch boundaries. Nine recording,
    state-equivalence and zero-cursor invariant tests passed; runtime compilation
    passed. Existing game logs use the affected thin path. Actual live batch sizes
    and net CPU savings remain to be measured.
    Within a packed binding batch, recording now keeps the final value for
    each common table slot and folds consecutive scalar writes to the same
    slot and offset. It retains the existing draw, dispatch and stage
    boundaries. Logs count omitted overwrites separately from emitted
    bindings. The recording fixture awaits the final validation batch.
    Array and scalar writes now share the same stage-specific batch. Array
    payloads keep two constants per stream word. Playback selects the root
    set once and applies each write in order under one binding lock,
    retaining the original array write and its state-change accounting.
    Validation is pending.
  - One-argument indirect signatures now classify their immutable layout
    when created. The title signature stores the common one-argument
    description inline. `VICTORY_PREPARE_INDIRECT=1` prepares its exact
    Windows signature during creation, including nonstandard valid strides.
    Patched calls use the typed layout and ordinary calls reuse the already
    prepared Windows signature. Dynamic counts, resource lookup and clamp
    ordering retain their existing paths. Validation is pending.
    Common signature strides now use fixed shared slots. Warm hits avoid
    thread-local scans, locks and COM reference operations. Merged draws
    retain the cached signature by reference and reuse it for later
    records in the same run. Unusual padded strides now use a 128-entry
    shared cache. A title signature prepared at creation retains its own
    reference, and each recorded host list retains any padded signature it
    names until reset after completion. The typed stream carries padded
    argument layout through its existing non-static fallback. Eviction drops
    cache ownership without disturbing active references. Validation is pending.
    An emitted Windows signature now carries the validated indirect clamp
    layout. Draw recording reuses it at the prepared step and validates a
    newly inferred window step only when it differs. Dynamic buffer offsets
    and output size are resolved once before scratch admission and reused by
    command recording. Existing alignment and GPU clamp tests await the final
    validation batch.
    Ordinary single-record indirect calls and both patched graphics call sites
    now use the prepared Windows signature for valid padded argument layouts.
    The recording owns each distinct padded signature until playback, and
    the host list retains it through GPU completion. This extends the typed
    command path without a raw borrow of the title object. Validation is pending.
    Indirect playback now reuses the host pipeline selected before the clamp.
    Pipeline construction records whether any shader writes buffers. Draws use
    that flag to decide when to retire clamped argument batches. Both clamp
    paths use the buffer GPU addresses captured at creation, including the
    correct base for a biased shared window. GPU ordering and resource
    retention are unchanged. Validation is pending.
  - Resource barrier recording now normalizes the Windows texture state
    and packs only the required fields into three words per barrier.
    Playback consumes the prepared records in order. Typical batches use
    stack storage for driver barriers, and buffer waits still follow the
    complete batch. The transition tracker passes its already legalized
    state to the driver barrier without querying the texture again.
    This covers the existing typed graphics frontend.
    Validation is pending.
    Pipeline synchronization on the immediate list now records one title
    call and flushes pending indirect work once. Repeated binds of an
    already-logged pipeline no longer update its first-bind atomic flag.
    Validation is pending.
  - Render-target and depth bindings and clears now record typed view
    snapshots. Playback consumes those values directly. Draw state owns
    the snapshots through command-list splits, so rebinding after a split
    uses the original descriptors even after the worker releases the
    recording chunk or the title rewrites its slots. Validation is pending.
    Explicit descriptor formats are prepared in the Windows representation at
    creation. Target binding uses inline scratch for the eight hardware slots
    and reuses per-list cache storage. Binds and clears use the immutable host
    resource format captured at creation. The cache still compares the actual
    host backing, and clears preserve their resource transitions.
  - Texture copy recording now reads the active location union member only.
    A subresource-to-subresource copy without a source box takes six stream
    words instead of fourteen. Upload span sizes and readback row pitches are
    computed at the producer and carried into playback. Resource lookup and
    ordering still happen on the playback list. Validation is pending.
  - Buffer-copy recording resolves and bounds the source and destination
    address ranges while the caller owns the title resource objects. The
    command carries three words instead of five. Playback still resolves
    current mappings and orders the copy against GPU access. Vertex and
    index records omit redundant presence words. Vertex recording clips
    the count to the 32 slots the Windows input assembler can consume,
    and draw preparation visits the pipeline's populated slots directly.
    Repeated draws can reuse the exact registered Windows buffer for each
    vertex or index binding without hashing the request in the thread-local
    cache. Each slot remembers a weak reference against the registry
    generation. Remaps and changed ranges still go through lookup, and
    buffer refresh still follows recorded writes. Validation is pending.
  - Direct draw, indexed draw and compute dispatch producers now pack
    pairs of 32-bit Windows arguments into each stream word. This reduces
    their argument payloads from four, five and three words to two, three
    and two respectively. Playback uses the packed values and preserves
    signed base-vertex offsets. Full-resource buffer copies record resolved
    address ranges through the existing buffer-copy opcode. Texture copies
    retain their playback resource transitions. Validation is pending.
    Extended compute and direct mesh dispatches now use two words each,
    retaining all dimensions and the extended compute flags. Split replay
    submits the retained Windows topology and reuses its scissor records
    directly. Validation is pending.
  - Prepared image revision `native-r20` also selects typed targets for
    two confirmed compute Dispatch tails and one DispatchMesh tail.
    The title's dimensions, branch entries and original epilogues are
    retained. The direct-draw switch selects these patches, and validation
    is pending.

- [ ] **2. Make resource representation Windows-compatible throughout.**
  - Adapt handles, descriptors, GPU addresses, layouts and synchronization used
    by rewritten producers and their consumers.
  - Texture copies, readbacks and resolves now retain the selected Windows
    resource and use it for upload and state transitions. Resolves and tiled
    write preparation reuse its captured description. Alias copies key
    reusable footprints and recorded copy state by both Windows copy
    generations, so replacement textures cannot inherit stale geometry.
    Recorded commands retain the resource and staging owners. Validation is
    pending.
  - Copies between different subresources of the same Windows texture now
    transition only the destination subresource to COPY_DEST. The source
    stays in COPY_SOURCE, and the recorded uniform texture state is restored
    immediately afterward. The implementation needs no intermediate texture
    and keeps the existing handling for same-subresource requests.
    [Windows CopyTextureRegion rules](https://learn.microsoft.com/en-us/windows/win32/api/d3d12/nf-d3d12-id3d12graphicscommandlist-copytextureregion)
  - Placed views that have no compatible render-target alias remember the
    generation of the target index at their address. Resource registration
    and retirement expire that proof before changing the index. An actual
    alias returns the exact Windows destination it prepared, which shader
    views and external passes can use without resolving it again.
    DLSS input preparation and transition now use the same retained Windows
    texture. A repeated format-alias read reuses its recorded copy before
    acquiring copy scratch if the exact source has stayed in copy-source
    state. Ordinary title uploads do not mark an alias copy as complete.
  - Acceptance: affected paths directly consume PC resources, with no hidden
    dependence on the retired Xbox representation.
  - Buffer-to-texture copies now take aligned shader-written footprints
    directly from their Windows buffer, preserving synchronization before
    and after the read. Unaligned sources retain the GPU copy through an
    intermediate buffer. CPU-filled footprints reuse aligned space in
    an existing list upload chunk when it fits. The command list retains
    that chunk until the list can be recycled, and GPU-filled fallbacks
    still retain their own allocations. Validation is pending.
    Copies within one GPU buffer and unaligned GPU-to-texture footprints
    now use the existing copy scratch pool. A footprint holds its buffer
    through the texture copy so intervening commands cannot reuse it.
    Finished copies return scratch to COMMON, letting the same list
    reuse it. The list retains ownership through retirement.
    With `VICTORY_ENHANCED_SELF_COPY=1`, disjoint ranges of a card-backed
    buffer can instead use one Windows copy with barriers scoped to that
    buffer. Overlapping ranges and older interfaces retain the scratch
    path. The renderer now caches the enhanced-barrier interface per
    command list. Driver and live coverage validation are pending.
    [Direct3D 12 enhanced-barrier self-copy rules](https://microsoft.github.io/DirectX-Specs/d3d/D3D12EnhancedBarriers.html#self-resource-copy)

- [ ] **3. Convert eligible static assets offline.**
  - [x] Identify standalone texture stores as a first entry point and record
    the implementation sequence in `docs/offline-texture-conversion-plan.md`.
  - Identify archive/index formats, compression, texture layouts, mesh layouts
    and asset identifiers; build a reproducible converter and manifest.
  - Validate converted bytes, mip chains, formats and geometry against source
    semantics; preserve originals and write converted output separately.
  - New texture indexes carry the exact DXGI format with each source recipe.
    CPU and GPU direct readers select matching DDS metadata, including when
    equal-sized UNORM and sRGB assets share identical chunks. Legacy indexes
    remain readable and their DDS headers must agree with the caller's format.
    Mesh conversion and validation remain open. With
    `VICTORY_GEOMETRY_CAPTURE=1` and a new external `VICTORY_DSTORAGE_LOG`
    path, file completions retain exact decoded offsets across physical aliases.
    Vertex and index bindings record the archive operand, stride or index
    format, and BLAKE3 of the observed bytes. The capture is limited to recent
    coverage, 4,096 bindings and 256 MiB hashed. The offline converter must
    independently decode the original file range and match the digest before
    using a binding. The `convert-geometry CAPTURE GAME_DIR OUTPUT` command
    now does that check with a 64 MiB per-request decode budget. It writes
    verified linear vertex/index slices and a manifest with game-relative
    archive paths. Complete decoded coverage also emits a content-keyed
    request recipe for the PC loader. Verified spans may leave gaps filled
    entirely with zeroes in the original decode. The recipe retains those bytes
    exactly and any nonzero uncovered bytes or mismatched observations rule
    out this admission. Conversion reports zero-gap admissions and partial
    requests separately. Mismatches appear in `rejected.tsv`.
    The geometry converter also accepts a directory of up to 16 capture
    logs. It resolves each process's file IDs independently, then merges
    binding observations for the same archive request before decoding it.
    Repeated bindings collapse and different scenes can provide complementary
    coverage for one request. The runtime index has a matching finite limit.
    Capture now preserves the unaffected portions of a partially overwritten
    span and evicts the oldest spans individually. Large vertex and index
    views can record separate matching pieces from different archive reads.
    Each observation retains the existing 2 MiB hash limit. Index pieces
    contain whole elements, and transient read failures leave the binding
    eligible for a later capture. These changes await validation.
    Runtime consumption is now written for indexed complete requests.
    `--verify` reads each emitted slice and complete payload back in 64 KiB
    chunks and compares its size and digest to the original decode. Complete
    requests store their bytes once: the binding manifest names ranges in
    the shared decoded payload, or in the original archive for raw requests.
    Partial requests still emit their independently verified slices. It also
    reopens the indexes through the Windows runtime reader and checks that
    compressed records name a payload of the correct length. A CLI fixture
    passed with one raw request, one fully covered compressed request and
    one compressed request containing geometry and other data. It verified
    the two packed payloads and retained the raw data in its archive.
    Live capture coverage and gameplay validation remain open.
    New packages use one compressed-request payload file with an offset
    index, including standalone slices that did not cover a whole request.
    The manifest points into that file. Raw complete requests still use
    the original archive. The runtime pins the pack against modification
    and checks each requested payload once before admitting it. Readers
    share the verified file and use absolute offsets. Version 1 packages
    retain their separate-file loader. Benchmarks record the new index
    fingerprint separately.
    When a compressed request contains verified geometry and other data,
    the converter can also store its exact offline-decoded bytes in the
    pack. Its separate mixed index cannot mark unclassified ranges as
    linear geometry. The loader uses it to bypass repeated decompression,
    gives possible deferred DDS matches priority, and verifies both the
    encoded source and decoded payload. This can spend more disk space
    for unclassified ranges. Benchmarks identify the mixed index and log
    its runtime uses separately.
    Exact mixed requests with no possible converted texture match can now
    defer interior title pages under the geometry-package backing switch.
    Those pages use an opaque decoded-byte recipe. Ordinary copying readers
    may read its exact bytes from the pack, while texture and linear geometry
    lookups exclude it. A writable or directly mapped title view restores
    the bytes through the usual ordered materialization path. Metrics report
    its uncommitted byte count and direct reads independently.
    Windows upload fills and cold buffer refreshes can now coalesce exact
    byte reads over linear and opaque package pages. Their source revision
    must survive the read. Allocation policies that require known linear
    geometry, and the separate DDS reader, keep their narrower admission.
  - A directory of standalone texture stores can now produce one runtime
    package, with recursive discovery, relative per-store provenance and
    shared DDS/CPU files. The local census found 57 stores, 357,115 texture
    entries and 1,026,833 chunks. Its maximum encoded-plus-decoded chunk
    was 8,353,290 bytes. The offline converter now caps chunk scratch at
    8 MiB, up from 4 MiB, and records out-of-budget chunks as unsupported.
    The initial vehicle-store attempt refused 11 chunks under the old budget.
    The revised `--verify` run converted 763 textures, skipped 13 unsupported
    entries, and completed with zero decode errors. Verification covered DDS
    bytes and exact tiled CPU reconstruction for these 763 entries. The whole
    vehicles directory was then verified with the optimized CLI: 10,385
    converted, 781 unsupported and zero decode errors across three stores.
    It emitted 31,634 source records with no omitted recipes and 31,631
    packed records. The whole local store set and runtime loading still need
    validation. Converted packages now write sorted file-backed indexes
    instead of omitting recipes beyond the old 32 MiB in-memory index limit.
    The offline sorter spills hash partitions, sorts one partition at a time
    and writes each exact record once. The Windows loader maps the finished
    indexes read-only, validates them at admission and uses their existing
    record layout without making a heap copy. Legacy packages remain readable.
    A fixture retained 262,145 records in each index and looked up the last
    record through the Windows mappings. A verified sample across the three
    vehicle stores reopened both emitted indexes and matched their counts
    after converting 179 textures. Full-store conversion and live residency
    validation remain open.
    Conversions check the target volume periodically and preserve 8 GiB of
    free space. A stopped conversion leaves its files without a completion
    marker. Large conversions report cumulative counts after each store.
    The first whole-tree run found descriptors whose declared mip count could
    exceed the legal chain for their dimensions. The converter now requires
    DDS-compatible geometry before accepting a mip layout. It still permits
    an inferred count only when one compatible chain matches the store span.
    The restarted 57-store run passed the graphics store with 874 converted,
    38 unsupported and zero decode errors. The remaining stores are in progress.
    The newer converter reads both parts of the descriptor's mip count. For
    streamed cubemaps it checks the archive chunk boundaries and selects the
    final six-face snapshot. A fresh lighting-store verification converted
    1,158 entries out of 1,159 with zero decode errors. The one rejected cube
    could not prove an exclusive archive chunk. The already-running whole-tree
    conversion uses the earlier converter and does not include this expansion.
    [Leonida's measured texture layouts](https://git.qilk.de/mirror/Leonida/src/branch/main/tools/ttpf_mips.py)
    The converter now handles single-mip R16_FLOAT and R16G16B16A16_FLOAT
    3D textures with the measured 4 KiB standard swizzle and exact archive
    extent. Volume DDS files encode one 3D resource and store every
    depth slice. A Windows upload uses one volume footprint. CPU
    reconstruction visits only the depth slabs touched by the requested
    tiled range and reconstructs padding with the existing sidecar.
    Other volume layouts retain their usual path. Validation is pending.
    [Leonida's volume layout and format limits](https://git.qilk.de/mirror/Leonida/src/branch/main/tools/ttpf_mips.py#L1512)
    The converter now decodes the archive's dimension and mode fields
    separately. This corrects volume discovery and distinguishes arrays
    stored mip-first in the 64 KiB display layout. It reads the packed
    tail and each standalone mip directly into their slice-major ranges
    in the one existing tiled conversion buffer. Provenance records keep
    both the exact archive chunk offsets and the destination offsets.
    The packed index records exact decoded ranges within each compressed
    chunk, including when the chunk spans textures. DirectStorage can
    rebuild a full chunk from up to eight admitted DDS/sidecar pairs. It
    requires gap-free coverage and prefers one asset if it covers the
    request. Deferred recipes own at most 128 ranges and pin only the
    readers they use. Each restore releases one reader's lock before taking
    another, and holds no duplicate texel payload. A native upload still
    requires all of its bytes to identify one exact asset at the expected
    subresource offsets. Incomplete coverage or an unreadable source uses
    the archive decoder. Live archive and placement coverage await validation.
    [Leonida's layout reference](https://github.com/ubiquitarianism/leonida/blob/main/tools/tex_headers.py)
    `victory merge-texture-packages OUTPUT INPUT_1 INPUT_2` now joins verified
    packages with sorted indexes. It hard-links each DDS and reconstruction
    pair on the same volume, checks duplicate payloads for equality, and
    merges the decoded, packed and shape tables into a new package. Each
    emitted record must refer to a linked pair. Original packages remain
    usable and all linked payloads are immutable. It requires no other copy
    of the texture data. Implementation is written and validation is pending.
    Conversion processes each store independently under the existing
    scratch limits. Validation is pending.
  - The offline converter has a `--verify` pass that compares DDS elements
    with the original tiled address calculation and checks full CPU
    reconstruction in 1 MiB windows. Any mismatch keeps the package
    incomplete. Execution is deferred to the final validation batch.
  - `victory prepare-native-assets TEXTURE_INPUT GEOMETRY_CAPTURE GAME_DIR OUTPUT`
    runs both converters with verification in a new external directory.
    An already verified texture package with sorted indexes can serve as
    `TEXTURE_INPUT` on the same volume, reusing its payloads without conversion.
    `GEOMETRY_CAPTURE` can also identify a verified geometry package on the
    same volume. The command links the converted payloads and reopens their
    indexes through the runtime reader before publishing the combined package.
    Packed geometry retains one byte of private verification state per payload.
    Workers requesting the same payload share its first read. Other payloads
    can verify in parallel. Transient read errors leave the entry eligible for
    a retry, and a completed digest mismatch rejects the immutable payload.
    The launcher accepts `--geometry-capture NEW_LOG --play` for the
    recording run. It passes the capture switches explicitly and requires
    a new log in an existing directory. Use a separate run for performance
    measurements because recording adds work to DirectStorage and draw calls.
    `OceanDrive.exe --native-assets OUTPUT --play` selects the two packages
    and the native performance profile together. The launcher checks the
    completion marker, created only after both converters finish. Individual
    converter reports still describe unsupported assets, rejected bindings,
    and requests for which the runtime will need its original path.
    `OceanDrive.exe --native-assets --play` uses `native-assets` under the
    selected launcher cache. Standalone package selections remain available
    for comparisons that hold the assets constant. These launcher and reuse
    changes await the final validation batch.
  - Acceptance: supported static assets are converted before play and do not
    repeat their layout conversion while loading during gameplay.

- [ ] **4. Load converted assets directly.**
  - `VICTORY_PC_GEOMETRY` points to a completed geometry package. The
    runtime matches the codec, encoded and decoded lengths, intermediate
    capacity, and encoded digest before bypassing decompression. The payload's
    length and digest are checked before publication. Exact matches can
    skip the original archive read on later requests from the same open file.
    A per-file cache also remembers completed digest comparisons that found
    no geometry match. Repeat requests skip the geometry probe and use the
    ordinary decoder. The cache keeps 64 misses per open file and 2,048
    across all files. Archive I/O errors and package admission failures stay
    retryable. Aggregate logs count avoided probes. Validation is pending.
    New packages use the captured offset and request dimensions to select
    candidates before reserving extra geometry staging or hashing archive
    bytes. File offsets only narrow the search. A candidate still requires
    the same encoded digest match, including when archives share offsets.
    Older packages can still select candidates by request dimensions alone.
    DirectStorage uses the verified payload as its scatter buffer and releases
    the archive input before publishing. Requests with insufficient staging
    room or unreadable payloads follow the original path. The ordinary title
    destination and GPU upload can consume these linear bytes. With
    `VICTORY_DEFER_GEOMETRY_BACKING=1`, `VICTORY_DEFER_SOFT_COMMIT=1` and
    `VICTORY_SOFT_VIEWS=1`, aligned file requests can retain verified package
    handles instead of immediately committing their physical pages. Copying
    consumers can read package ranges directly. A shared-section import
    routes a pending geometry range to the copy path. Native writable access
    materializes the pages and retains original-archive recovery. Streaming
    logs report geometry bytes deferred and read directly. Validation has not run.
    Requests for the same payload digest and length now share a verified
    read-only handle while any physical recipe retains it. Concurrent
    admissions serialize verification for that payload. A weak index retains
    no file handle or payload after the final owner retires. Ordinary staged
    reads can reuse an already verified handle. Validation is pending.
    Geometry request, location and payload indexes now use read-only
    file mappings. Startup checks the existing sorted formats before
    exposing the records to streaming workers. This removes private
    copies of those records and retains only the payload verification
    state separately. The converter closes index writers before reopening
    its output through the same reader. No package format change is needed.
    Validation is pending. File-backed pages may still be resident.
    Exact captured raw mesh reads can now retain their original read-shared
    archive as backing. The converter indexes their unchanged linear bytes
    without producing a second complete payload. Aligned requests with a
    verified match defer title-page commitment. Copying readers use the
    retained archive range directly. Other raw requests retain their existing
    read and publication path. Validation is pending.
    Raw and converted mesh requests can also defer complete interior pages
    when the destination starts or ends inside a page. Both edge reads and
    windows are ready before any destination bytes change. Only the edge
    bytes belonging to the request are written. Repeating destinations use
    the existing ordered scatter. Validation is pending.
  - An opt-in path is written for exact DirectStorage requests
    with complete converted coverage inside one texture. The offline converter
    records compressed chunk digests as it decodes the store. Runtime lookup
    binds the compressed bytes, codec and decoded size before running the
    original decoder. On a match, the DDS and CPU sidecar reconstruct the
    request bytes into bounded temporary storage before publishing them to the
    title destination. A failed reconstruction leaves the destination untouched
    for the original decoder. Partial coverage and movie replacement use the
    normal path. The experiment is enabled by
    `VICTORY_PC_PACKED_TEXTURES=1` alongside `VICTORY_PC_TEXTURES`. The counters
    measure decoder bypasses and reconstruction work. After restoring title
    backing, DirectStorage carries the selected source record through write
    completion and publishes it directly, avoiding a second digest over the
    reconstructed bytes. Coherency invalidates the old source first, and new
    source publication precedes upload-readiness hints. The code is unvalidated
    and needs a cost and coverage comparison
    before adoption because reconstruction may cost more than decompression.
    Packed index version 2 records the encoded length and codec. Runtime
    lookup rejects requests with no matching encoded/decoded size and codec
    before hashing compressed bytes. Exact digest matching still determines
    eligibility for reconstruction. Version 1 remains readable. Counters
    and compatibility fixtures are written and awaiting validation.
    Repeated file requests can now skip the original compressed read and
    digest when the same live DirectStorage file already supplied an exact
    successful match for that offset, encoded length, decoded length and
    codec. Windows read sharing protects that file lifetime. Results store
    package metadata only, up to 1,024 ranges per file and 16,384 in total,
    and retire at file close. Original read and decode remain available on
    package failure. Counts and live savings await the final validation batch.
    Combined zlib/BCPack requests can match the existing package against the
    exact BCPack bytes produced by zlib. A first successful match bypasses
    BCPack. Repeat requests for the same live file range can skip the input
    read and both decode stages. The cache includes the intermediate capacity,
    and fallback still has its original reservation. The streaming log counts
    combined decodes skipped by file-range reuse. Validation is pending.
    A packed match now retains every equivalent recipe for that exact
    request. Reconstruction prefers its already-open reader, tries up to four
    distinct package backings, and publishes the complete set of matches.
    This preserves candidates for differently laid-out textures that share
    the same decoded bytes. Title-visible scratch is allocated only after
    a backing is admitted. Validation is pending.
    A busy storage worker retains one admitted reconstruction reader for
    consecutive requests to the same texture. A texture change or read failure
    drops it, and idle workers close the files outside the scheduler lock.
    The reader shares the existing 64 MiB source budget. Range reconstruction
    visits only overlapping array slices for DDS copies and skips coverage-map
    allocation when the requested range has no nonzero padding records.
    DDS admission precomputes the mip byte offsets and array stride.
    Range visits skip disjoint mip allocations before building column runs,
    reuse buffered reads across adjacent rows, and seek once for consecutive
    padding records. These changes target reconstruction overhead and await
    the final validation batch.
    Range traversal now selects linear rows by pitch and tiled rows by
    block-row stride. Packed mip tails retain their shared-block traversal.
    Coverage tests now compare every emitted byte against the element
    address oracle for both broad and narrow unaligned ranges. They are unrun.
    Scattered destinations reuse their already reserved decode buffer for
    reconstruction. This removes the second request-sized buffer and copy.
    For direct title destinations the temporary transaction still protects
    the previous bytes if reconstruction fails. Counters report bytes of
    temporary allocation avoided by the scattered path.
    If a destination refuses deferred pages, the worker first restores
    through the package reader admitted for that request. Scattered output
    uses its reserved buffer. Contiguous writes still use a transaction so
    a failed read cannot overwrite the destination. Other equivalent recipes
    and the original archive remain available after a read failure.
    Native DDS uploads now join adjacent file and footprint ranges when
    their row pitches match. Transactional updates reserve only the rows
    they use, including when a mip suffix skips data between array slices.
    The reader lock is released before scattering the complete transaction
    into Windows footprints. Open DDS sources hold read-only sharing, and
    logs count skipped file bytes and joined reads. Native DDS reads now
    use absolute offsets. Prepared and deferred readers share the immutable
    native handle without a cursor lock spanning the whole upload. The
    texture source revision must still be current at the publication after
    a full native read, as with partial updates. Validation is pending.
    [Rust positioned Windows file reads](https://doc.rust-lang.org/std/os/windows/fs/trait.FileExt.html#tymethod.seek_read)
    A new streaming arrival can replace an unused prefill for the same mip
    range when its source revision changed. It returns the superseded upload
    piece and reservation before reading the replacement. Arrivals cannot
    retire a stage already claimed by a list, and a replacement that loses
    its source revision during I/O never enters the cache.
    Full and dirty-subresource uploads can use retained physical recipes
    when the converted-source journal lacks coverage. The recipes must
    describe a single converted asset with consecutive tiled offsets and
    matching format/layout. The upload carries the captured mapping and
    write revision and reads Windows DDS rows without a tiled snapshot.
    Those uploads now share the deferred backing's admitted DDS handle and
    row metadata with CPU reconstruction. They no longer reopen that DDS
    or retain a parallel file owner. Shared-reader use is logged apart
    from ordinary prepared or demand-opened texture readers.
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
    An ordinary mip-suffix upload can now use the DDS when its entire tiled
    prefix has arrived and is guarded. Larger mips can remain unstreamed.
    Replacing staging reads only the file range that covers its footprints.
    Known writes and remaps expire the source proof. Sparse on-demand
    textures retain their existing tile path. Validation is pending.
    The streaming worker can now fill Windows upload footprints for the
    available mip suffix of a fresh texture, including copies created at a
    nonzero base level. It requires proven source coverage and charges the
    existing upload preparation budget. A wider arrival can replace an
    unused preparation for the same copy. A staging allocation that recording
    has adopted remains owned by its existing consumer. Validation is pending.
  - Acceptance: loading creates PC-ready resources without first constructing
    a temporary Xbox-layout asset; fallback coverage is explicitly recorded.

- [ ] **5. Eliminate avoidable Xbox/PC duplicate memory.**
  - CPU reconstruction prerequisite written, validation deferred: converted DDS
    now has a bounded padding-only sidecar so original tiled bytes can be
    reconstructed exactly when required. The helper writes an unpublished
    caller-owned mapping using coverage bits and one row of scratch; it retains
    no second whole-texture snapshot. Range reconstruction now reads only touched
    native rows and intersects padding blocks, so a small CPU access does not
    require full-texture temporary coverage or reconstruction. This additional
    code includes a bounded direct-seek padding directory, row-span addressing
    and synthetic partial-access/I/O-coverage tests; all remain unvalidated.
    Reconstructing a range now gathers its padding coverage during the same
    layout walk that writes native rows into the tiled destination. Boundary
    blocks still contribute complete coverage, with reads limited to rows
    that intersect the requested bytes. Source admission sizes its temporary
    bitset to the span containing actual padding records. Validation is pending.
    An owner-scoped reader now keeps admitted metadata and source handles across
    accesses, avoiding repeated file opens/header/index parsing. It retains no
    restored texels or range scratch between calls. Aggregate source-capacity
    accounting retires with that reader; it does not assert original-page savings.
    Source admission now proves padding geometry for every record before it can
    authorize retiring bytes. A shared 64 MiB reservation limit covers retained
    readers and temporary admission coverage; failure/drop retires reservations.
    Each restoration now also reserves a bound for its row buffer, tiling
    geometry and padding coverage from that same budget. Coverage starts at the
    first relevant sidecar record and ends at the last, so a wide read with
    sparse padding near one end needs a smaller bitset. DirectStorage charges
    its optional publication transaction separately from reconstruction scratch.
    Admission exhaustion preserves original backing and does not evict a reader
    another owner may require. This integration remains unvalidated and does not
    yet connect retirement to every CPU/GPU access path.
    Original pages are not released yet:
    CPU/GPU access interception, page completeness and owner/fence integration
    must establish when retirement and later reconstruction are valid. No
    resident/committed RAM reduction is claimed for this new code.
  - Inventory source backing, CPU mirrors, device-local copies, converted
    textures, staging, snapshots, readbacks, caches and in-flight retention.
  - CPU texture read scratch is now shared across workers, capped at 64 MiB
    and 16 idle buffers. It previously retained a separate largest-ever
    allocation on each submitting thread. Active reads own their buffers;
    excess capacity is released on return and idle buffers are released on
    the normal sweep after five seconds or under memory pressure. The cap
    applies to idle capacity, not simultaneous active reads. Validation and
    live memory accounting are pending.
    Small row reads now leave oversized cached buffers available for concurrent
    full snapshots. The comparison separates active scratch, idle scratch,
    converted-source reservations, detile metadata, stream preparation and
    temporary pipeline blob reads. Peak and time-matched memory series keep
    these ownership categories alongside actual process and DXGI memory.
  - Prepared DDS readers retain their parsed geometry and file handle without
    a private 64 KiB read buffer. Packed rows read directly into the destination.
    Padded rows borrow the shared scratch only while reading and batch several
    rows into each read without touching destination padding. The preparation
    limit is 1,024 open handles, including owners outside the cache. The count
    retires with the last owner. Existing tight/padded copy and source-lifetime
    fixtures await the final validation batch.
    Prepared readers and queued opens now share one key per immutable DDS
    identity and digest across title aliases. Address-specific write/remap
    proofs remain separate. Idle readers can retire after five seconds, and
    pressure trims cache ownership while active uploads keep their references.
    The shared-alias and pressure-retirement fixture remains unrun.
    Complete native uploads now borrow a prepared reader once per texture.
    Consecutive DDS subresources read from the current file position, skipping
    per-mip lock acquisitions and seeks. Nonsequential reads still seek, and a
    failed read invalidates the cursor before fallback. Validation is pending.
  - Use one authoritative backing for each supported resource; extend sharing
    where valid and release redundant source data after conversion/upload.
  - A recorded buffer copy whose CPU title writeback must wait for an
    in-flight write now fills its upload allocation directly. It no longer
    allocates an equally sized temporary CPU snapshot just to fill the
    upload. Copies that also write title memory immediately keep one
    snapshot through send retirement, so reference bytes match the exact
    value delivered to both destinations. Both paths can read deferred
    geometry through the normal upload source. Validation is pending.
  - Watched ordinary 2D textures in fragmented software mappings can now
    detile directly from retained section windows into Windows upload rows.
    The existing fragmented-read switch controls this path. It requires
    complete source coverage and retains only per-window offsets and
    footprint metadata, removing the whole-texture temporary CPU copy
    on covered uploads. Incomplete and unsupported sources use the
    existing upload path. The upload log counts scattered reads separately.
  - Shared and in-place buffers now start without per-page copy history or
    mirrored-buffer accounting. They still retain the backing and participate
    in existing GPU ordering. Their destruction also skips the registry for
    mirrors waiting on backing. Validation is pending.
  - Experimental physical-pool sharding, written and unvalidated. On Windows,
    `VICTORY_PHYSICAL_SECTION_MIB` accepts 64–2048 MiB for new physical sections.
    A fully retired shard can release its backing even if other page numbers
    from the same title allocation are still alive. Mapped views and active I/O
    keep their existing `Arc` ownership. Wine and the single-section placement
    experiment keep the original allocator. Streaming logs count section spans,
    touched spans and cumulative touched spans retired, counted once across
    aliases. These counts describe backing ownership, separate from resident
    RAM, and sharding cannot retire live texture pages by itself.
  - Experimental lazy commitment, written and unvalidated. On Windows,
    `VICTORY_DEFER_SOFT_COMMIT=1` lets a lazy view retain its section without
    committing all pages it shows. Storage writes, soft CPU access and raw
    Windows aliases commit the ranges they actually use. A title access that
    requires a real view still commits that view before returning. The normal
    eager behavior remains the default, and Wine and the single-section
    placement experiment keep eager commitment. Measure touched section bytes
    and first-use delays together before enabling this for comparison runs.
    In deferred mode, soft reads of untouched spans can serve zeros without
    committing those pages. A native mapping publishes its commitment before
    exposing writable bytes to the title. Streaming logs count bytes served
    this way. A read that crosses loaded and untouched pages now copies only
    the loaded runs and serves zeros for the intervening runs. Read-only
    borrowed views fall back to that reader when no contiguous committed
    slice is available. Writable and native alias access still commits the
    required pages before exposure. In normal eager mode, contiguous maps
    can prime section windows
    before taking the mapping locks. Validation remains pending.
  - Deferred original backing is written for eligible streamed textures.
    `VICTORY_DEFER_TEXTURE_BACKING=1` with `VICTORY_DEFER_SOFT_COMMIT=1` and
    `VICTORY_SOFT_VIEWS=1`
    lets a complete file request install its exact package
    recipe into uncommitted physical section pages, including scattered
    destinations. A request with partial edges can defer its complete
    interior pages. The edges are copied into their existing backing and
    contribute source provenance like ordinary storage writes. The shared
    reader reserves bounded scratch for the final short source span and can
    reconstruct physical pages at different offsets from the file chunks.
    Direct PC uploads
    can consume converted rows while those pages remain uncommitted. CPU
    reads, writes and native aliases reconstruct required pages before
    exposing them. The original archive handle remains available for a
    serialized, bounded decode if package I/O fails. Adjacent requests for
    the same verified package identity share its two read-only files, parsed
    layout, and one decoder scratch reservation. Each request keeps its own
    output-page allowance and source range. The shared reader grows its
    reservation only if a later range needs more scratch and closes when the
    last recipe using it retires. An index of weak references is capped at
    1,024 identities. Diagnostics count shared-reader admissions.
    The streaming report counts live deferred bytes and restored bytes
    separately. Coverage, correctness and gameplay savings remain unvalidated.
    Page-aligned virtual-address storage requests can also adopt exact
    package recipes when software views cover the entire destination.
    Publication installs the recipe against the retained mapping, then
    reports the physical write across its aliases. Unaligned or mixed
    virtual destinations keep the ordinary write path.
    Deferred texture and geometry callback registration now derives its settings
    without re-entering soft-view initialization. The native-performance
    launcher uses soft pool mappings and page-mapping copies when a package is
    configured unless the user already set a soft-view mode. Comparison reports
    show the runtime's active soft-view and deferral modes.
    Software mappings created after the request also publish provenance from
    the physical page recipes once the remap finishes. A mapping lease keeps
    the alias bound to its backing during publication. The section keeps
    those recipes uncommitted until the write guards are established.
    When Windows can split the placeholder, a CPU fault or explicit access
    materializes only the aligned pages it needs. The adjacent software
    views keep their physical recipes and existing mapping identity.
    A new exact request can replace existing recipes directly across its
    scattered destination. For a fully decoded contiguous write, overwritten
    pages use the new data directly and only partial edge pages restore old
    bytes. Streaming logs distinguish bytes replaced from bytes reconstructed.
    Ordered title copies between aligned software sections can now share
    the immutable package references for up to 16 MiB of fully deferred
    source pages. Destination pages must still be uncommitted. The copy
    updates their recipes as one transaction without restoring either range
    or allocating a payload buffer. Each destination has independent page
    ownership for later writes, and ordered write publication invalidates
    previous destination proofs across aliases. Copied texture recipes then
    publish their exact source offsets for the normal native DDS preparation
    path, without inheriting the earlier archive request's timing. The copy
    takes the recipe locks only when they are immediately available. Runtime
    logs report bytes copied this way. Coverage and memory savings are unmeasured.
    Copying reads of deferred textures reconstruct into the caller's output,
    up to eight adjacent pages from the same recipe per reader lease. They
    decode together when the existing scratch suffices, or one page at a time
    under that lease. Successful reads leave title pages uncommitted. Native
    mappings, writable access and failed package reads still materialize.
    Streaming logs
    report direct texture package reads separately from page restorations.
    A renderer fallback snapshot wholly covered by immutable texture recipes
    now reads outside the address-space lease, including ranges split across
    storage requests or physical sections. It publishes only when
    the guarded mapping and write revision survived the read. A failed read or
    changed source keeps the existing fallback. Validation is pending.
    Validation is pending.
    Explicit range materialization can now restore and commit up to eight
    adjacent requested pages from one recipe together. Geometry reads the
    span in one package operation. Texture reconstruction holds one shared
    reader lease and uses its existing one-page decoder reservation. Concurrent
    batches can share the extra 448 KiB of package output scratch. Requests
    without spare capacity still use one page. A failed package read returns
    its scratch before waiting for serialized archive recovery.
    Publication rechecks ownership after I/O and reports bytes committed
    in package batches separately from archive recovery. Validation is pending.
    When converted package I/O fails, compressed archive recovery now covers
    up to 8 MiB of consecutive requested pages from the same recipe in one
    decode. It previously restarted the stream after each 512 KiB at most.
    The serialized recovery owns the temporary output through publication.
    The normal package read still uses the smaller batch. Validation is pending.
    Shared Windows buffer imports now decline ranges with pending texture
    or geometry recipes before they can restore those pages under the
    mapping lease. The commitment decision is serialized with recipe
    admission. The existing explicit writable and copying paths retain
    their separate semantics. Aligned full-page scattered writes prepare
    every destination before writing and retire overwritten recipes
    without reading the old asset data. Validation is pending.
    Experimental `VICTORY_GEOMETRY_GPU_UPLOAD=1` lets a registered buffer
    whose full range is backed by deferred geometry use one CPU-mapped
    Windows GPU allocation in place of the normal split buffer and staging
    pair. Admission uses the existing device and residency checks, limits
    each candidate to 8 MiB and their combined live allocation to 256 MiB,
    and requires synchronous queue mode. The shape check selects allocation
    only. The normal refresh and GPU writeback paths still handle future
    mutations. A budget, coverage or driver refusal takes the ordinary
    buffer path. The benchmark reports its allocation gauge. This option is
    off by default and awaits driver, ordering and gameplay validation.
    The launcher offers `--sync-geometry-upload` for an explicit comparison
    with relay and late waits disabled. Set `VICTORY_GEOMETRY_GPU_UPLOAD=0`
    in launcher extras for the same synchronous control without this allocation
    path. The ordinary native profile uses its existing queue mode. The
    report records whether the driver and submission mode enabled the
    experiment. Complete deferred coverage can span adjacent
    software views and sections. Gaps and non-geometry pages retain the
    ordinary allocation path.
    Flights now retain mapped geometry named by recorded or generated
    buffer refreshes, explicit shared-buffer reads, GPU write declarations,
    and picked ranges scheduled for writeback or comparison. A refresh with
    an active flight and stale or unclassified source pages requires
    retirement before writing into the mapped buffer. The allocation
    remains synchronous-only. Every list with a bindless buffer shader now
    retains the live mapped-geometry set at submission, even when an
    earlier list refreshed the heap. Shader indices are only known on the
    GPU, so this set is conservative and applies only to the opt-in mapped
    geometry allocation. Separate lists are cut before a recorded title
    write if an earlier list may read mapped geometry. Submission also
    waits before refreshing an in-flight allocation if a deferred title
    write could invalidate the page versions sampled during preparation.
    Buffer and memory copy producers now also split a single recorded
    list before a CPU write if its earlier commands could have read mapped
    geometry. The split replays graphics state onto the fresh list. The
    per-list usage flag replaces a dependency scan during submission.
    These rules conservatively include potential aliases. A bindless flight
    now registers before submission and retains mapped buffers as they are
    published, including ones created after the flight began. New mapped
    allocations in asynchronous mode must be primed from the current linear
    package before publication. Unavailable sources take the ordinary mirror.
    `VICTORY_GEOMETRY_ASYNC_UPLOAD=1` alongside `VICTORY_GEOMETRY_GPU_UPLOAD=1`
    opts into this path without disabling asynchronous submission. Active
    read/write ownership and the cost of settling stale buffers remain to be
    validated in gameplay.
    Recorded writes to retained private destinations can keep the current
    recording or submission together when their watched pages cannot touch
    mapped geometry. Refresh settling compares the affected pages against
    each buffer's refresh range. An unclassified destination still takes the
    conservative path, since it could write a section alias.
    `--async-geometry-upload` in the launcher selects the asynchronous
    comparison mode. `--sync-geometry-upload` selects the synchronous
    control. Benchmark reports record the active mode and time settlement
    involving a stale mapped geometry buffer separately from general submit
    time. A settlement may also cover other stale buffers in the same batch.
  - A first refresh of a card-buffer range with no prior GPU snapshot now
    fills its upload allocation directly. It no longer copies each page into
    thread-local scratch before copying it again into staging. Deferred mesh
    data can reach the upload allocation from its package read in this path.
    Later writes still use the existing comparison rules. Validation is pending.
    A page-sized or larger refresh with full guarded geometry coverage can
    coalesce package offsets across adjacent software views and physical
    sections. The package reads directly into the Windows upload range
    without committing the original pages. If the source revision expires
    during I/O, the regular title-memory copy replaces the result.
    Large complete geometry ranges now use the existing refresh workers
    alongside the independent ordinary ranges. A package range stays intact
    instead of issuing one positioned read per small worker job. Workers
    borrow packed or raw archive views directly into the Windows upload
    destination when available. If the source changes or a read fails,
    the normal fallback runs in parallel before publishing the buffer.
    Initial single-allocation geometry uploads reuse the source revision
    that covers their write-journal snapshot. Validation is pending.
    The same direct path serves submission scratch fills. Wide cold
    refreshes try one coalesced read before splitting into jobs that would
    contend for the package handle. GPU-write reconciliation keeps its
    comparison path. A failed package read can reconstruct the same
    interval from the archive straight into upload memory.
    Immediate geometry reads and deferred page admission now share one
    immutable file verification when they overlap for the same payload.
    Verification uses 64 KiB of scratch and publishes a read-only handle.
    Immediate reads fill a contiguous destination from that handle, with
    one staging allocation only when the destination is scattered. The
    original decoder stays available if the package fails. Up to 32
    recently used verified handles can survive between requests for five
    seconds. They share the existing handle limit and retain no decoded
    buffers. Pressure or a new page recipe that needs a slot can retire
    idle owners while active readers retain their handles.
  - Give every remaining copy an explicit purpose, owner and release condition.
  - Submission upload buffers preserve bytes until the matching GPU completion.
    Completed buffers now expire after five seconds without reuse. At the
    critical commit threshold the pool releases all idle buffers, including
    newly returned ones. The benchmark reports live and idle quantities
    separately. Validation is pending.
  - Texture format-alias copies now cache only footprint metadata per view.
    Sequential GPU copies reuse list-owned scratch, with barriers between
    writing and reading it. A larger request keeps the earlier allocation
    alive through completion. Retired lists can return scratch to a shared
    32 MiB idle pool. The memory-pressure sweep releases idle capacity.
    Diagnostics report active and idle scratch separately. Validation is pending.
    Aliases with matching Windows texture shapes, sample settings and format
    families now use one D3D12 resource copy with no intermediate buffer.
    Cross-family, depth and tiled cases retain the existing path. Aliases
    already sharing the same Windows resource skip copying. The new log
    counts direct copies for the final correctness and performance comparison.
  - The default graphics allocator now advertises when Windows already
    zeroed a fresh private allocation. Resource creation leaves those bytes
    untouched and skips an allocation-sized CPU write. Title allocator hooks
    retain explicit initialization. Logs count bytes of avoided initialization,
    separate from resident RAM or commitment savings. Validation is pending.
  - Native-upload ownership correction written, validation deferred: PC texture
    content evidence can now consist of a guarded source revision without a
    tiled-source digest. Previously native DDS uploads left the hash absent and
    therefore lost all held-content evidence at `note_held`. The PC texture now
    retains that small revision after staging-cache removal and staging-owner
    destruction, so normal unchanged-content reuse need not depend on retaining
    the upload payload. A write/remap that expires a revision-only proof requests
    normal refresh directly; it does not invent a digest or hash original bytes
    for a fallback comparison. Digest-backed paths retain their existing fallback.
    The synthetic native-upload fixture now covers owner destruction and alias
    mutation, but has not run. This changes neither the staging eviction schedule
    nor original title backing; no resident RAM or FPS saving is established.
  - One-shot native staging retirement is now written, validation deferred:
    handing revision-only content evidence to the PC texture releases the cache's
    reference to that exact staging object. Recorded/in-flight lists and ahead
    jobs keep their own references until their existing completion/reset points;
    returning a pool piece happens only after the final owner drops. On-demand
    tiled paths retain their existing cache policy. An
    exact staging identity match prevents a late old callback from deleting a
    replacement at the same resource key. Aggregate counters report retired cache
    ownership bytes, not resident RAM freed or pool capacity released. Test code
    covers automatic retirement, regular-path retention and late replacement
    callbacks, but has not run. Original title backing remains open work.
    Ahead uploads now transfer their staging reference to the copy worker.
    Descriptor callbacks and list waiters retain only the host texture and
    upload receipt. The worker releases its staging reference as soon as the
    copy fence completes and the host texture has its content proof. Slow
    callbacks no longer pin the completed batch's upload buffers. Any separate
    cache or recorded owner retains its existing lifetime. Validation is pending.
  - Experimental `VICTORY_NATIVE_TEXTURE_LAZY_STAGING=1` also releases cached
    upload payloads for regularly sampled textures with a complete guarded
    native upload, when prelude uploads are enabled. Future lists record an
    ordered source dependency and retain the placement and PC texture. At
    submission they reuse the PC contents while the revision stands, or
    acquire a submission-owned upload buffer after a write/remap. This
    buffer cannot be overwritten by another flight and is released by the
    matching flight's fence completion. Synchronous submission keeps it
    through the wait and stops on a failed wait. Logs distinguish reuse and
    refresh. The explicit native-performance profile requests this with a
    configured texture package. A newly created transient refresh starts
    clean for any already populated texture; an unsuccessful source read
    alone cannot submit the zero-initialized allocation. An adopted prefill
    also loses its queued copies when its producer revision expires. Only
    a subsequent refresh can publish replacement rows in that allocation.
    Correctness,
    frame-time and original-page commitment still need gameplay measurement.
  - A failed package read can no longer leave partly replaced rows in a
    reused staging buffer. The first upload still reads directly and restores
    the initial zero buffer on failure. A replacement uses a temporary
    transaction charged to the shared 64 MiB native source budget and commits
    it only after all rows arrive. Admission or read failure leaves the old
    upload intact for normal fallback. A short-read fixture is written and
    awaits the final validation batch.
    Replacing an existing native upload now reads one packed DDS payload into
    its transaction. It allocates only texel bytes and writes destination rows
    after the full read succeeds. Windows row padding and placement gaps are
    excluded from both the scratch allocation and copy. Validation is pending.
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
    Under pressure the sweep now selects whole sparse heaps before individual
    evictions can send their pieces into quarantine. Allocation headroom uses
    the pool's free ranges and excludes draining heaps. Logs distinguish those
    unavailable holes from local heaps actually released by the sweep.
    This follow-up awaits validation.

- [ ] **6. Adapt CPU reads and writes of converted resources.**
  - XG CPU-copy adaptation written, validation deferred: the texture computer's
    copy-out method attempts a converted-source row copy before constructing or
    dereferencing a tiled-source slice. Current, fully published converted 2D
    sources can copy native DDS mip/array rows directly. The destination uses
    the existing kernel-write lifetime so file reads cannot write into a guard
    that is rearmed concurrently, and completion publishes destination writes.
    Destination setup precedes source-proof acquisition, including aliases.
    Native I/O retains its source file instead of holding the global mapping
    lease. Changed/unmatched sources or failed reads keep the normal detile path.
    Counters report completed CPU-native copies, destination spans, time and copy
    failures. Padded-row/sentinel and alias-mutation fixture code is written but
    unexecuted. This covers one named CPU API, not arbitrary native pointer
    accesses, every CPU consumer or original-page retirement. Runtime call
    coverage and any performance gain remain unmeasured.
    XG copy-out now requests only the source interval of its mip and array
    slice. It can use DDS before other mips or slices arrive, with packed
    tails still sharing a conservative proof span. Guard revision acquisition
    and producer invalidation remain in place. Validation is pending.
    The source cache retains up to eight recent exact-range proofs per asset.
    A write expires overlapping proofs and preserves disjoint ones, including
    when an overlapping whole-chain proof expires. Eviction retires every
    proof owned by the asset. CPU copy-out tests its provenance token after
    acquiring the guard revision so stale authority cannot accompany a newer
    guard. Validation is pending.
    When the texture source journal cannot supply a copy-out proof, the CPU
    can use an exact physical recipe covering the whole requested subresource.
    Each contributing range must belong to the same converted asset and
    match its tiled offsets. The existing admitted reader copies DDS rows
    directly without restoring the original pages, then confirms the source
    mapping and write revision survived the I/O. Validation is pending.
    Native DDS reads now open one independent cursor on demand per admitted
    source. CPU row copies and GPU upload preparation can use it while another
    thread reconstructs tiled CPU pages from the same file. The cursor is
    charged to the source budget, retains no payload buffer, and closes with
    the source. If the second cursor cannot be opened, reads reuse the
    reconstruction cursor. Contention and live savings remain unmeasured.
  - XG copy-in now owns and publishes the selected supported 2D subresource's
    storage interval across the CPU write. The existing write-scope mechanism
    prevents guard rearming during the copy and publishes completion to mapped
    aliases. Other mip allocations are excluded; packed tail mips conservatively
    share their allocation interval. Unsupported layouts keep their existing
    CPU-fault path. The storage-span definition is shared with GPU subresource
    refresh, avoiding separate geometry rules. Synthetic tile writes/address
    containment, array/mip bounds and unsupported-mode tests are written but
    unexecuted. This is producer-side write tracking, not arbitrary CPU-store
    adaptation or proof that original backing can be discarded.
  - Trace CPU consumers, mutations, aliases and remaps that assume Xbox layouts.
    Ordered CPU buffer copies into retained private allocations can now
    consume deferred geometry from its package. Source I/O uses at most
    1 MiB of reusable scratch and verifies the source revision before the
    fault-safe copy writes the destination. The ordered write journal sees
    the finished copy. Verified payload packs now also expose read-only
    spans. Ordered copies into retained private destinations borrow those
    spans without allocating a source scratch buffer, including copies
    larger than 1 MiB. The source revision is checked after gathering the
    spans, and the fault-safe copy publishes destination writes as before.
    A failed mapped copy uses the normal materialization path. The packed
    file stays mapped for the process and Windows can reclaim its file-backed
    pages. Verified raw geometry can borrow the same bytes from a read-only
    view of its original archive. All recipes from the same open file
    share the view, and opening a view uses the existing geometry backing
    budget. The file keeps a weak reference so the view retires with the
    last recipe or active borrow. Legacy
    packs and unavailable mappings keep the bounded scratch path.
    Usage is logged separately from GPU uploads. Validation is pending.
    Ordinary software reads now select zero spans and archived spans in one
    recipe lookup. They retain the selected recipe while reading outside its
    registry lock. Reads of prepared geometry reuse an existing immutable
    file view when available and can fall back to positioned reads. This
    avoids materializing title pages just to serve the read. Validation is pending.
  - Patch those accesses or provide an explicit compatible representation with
    a bounded lifetime, instead of retaining unrestricted duplicate backing.
  - Acceptance: source removal remains correct across CPU access, updates,
    streaming, address reuse and resource release.

- [ ] **7. Bound streaming/upload memory and prepare resources early.**
  - Texture upload pool sweeps now release wholly free blocks after five
    seconds of availability, including on machines with spare memory.
    Occupied blocks and pieces still resting keep their normal lifetimes.
    Time-based releases drop the driver buffers outside the pool lock, with
    released buffer capacity logged separately. The policy is written and
    awaits the final validation batch for memory and allocation churn.
    Upload-pool growth now calls the driver outside the pool mutex. A
    separate growth lock bounds it to one concurrent allocation. Existing
    ranges can be reused or returned while the driver works. If a fence
    frees a usable range during growth, the extra buffer is dropped outside
    the pool lock. This change also awaits validation.
    Budget and idle sweeps now detach empty upload buffers and texture heaps
    under the pool locks and release their driver objects afterward. Upload
    allocations recycle completed slices immediately and leave whole-block
    trimming to the sweep. Logs distinguish budget trims from idle expiry.
  - Texture staging creation now allocates and prepares layouts outside the
    global cache lock. Creation is serialized per host copy, and retirement
    cancels pending publication. A list that retains a replaced copy keeps its
    own staging and tile ownership. Idle staging destruction also runs outside
    the cache lock. Validation is pending.
  - With `VICTORY_PRELUDE_UPLOADS=1` and
    `VICTORY_GUARDED_TEXTURE_LAZY_STAGING=1`, complete guarded 2D sampled
    textures can retire cached staging after upload even if their source was
    detiled at runtime. Recorded work and GPU flights still own their uploads.
    An unchanged source revision reuses the Windows texture without staging.
    Changes acquire fresh staging or an unused stream preparation. A source
    read that produces no refresh leaves the existing Windows texture intact.
    This experiment is off by default pending the final validation batch.
    Submission-owned staging now returns its upload slices after fence
    completion and before CPU readback and merge work. This applies to
    synchronous, deferred-wait and relay submissions. A failed completion
    wait retains ownership through the GPU failure report.
    Full package-backed sampled 2D textures can also defer their initial
    staging to submission when the native profile is enabled. Recording
    establishes complete package coverage using metadata. Submission
    resolves the current source, uses an available stream preparation, and
    records the first-upload alias barrier if needed. An unreadable first
    source leaves the upload pending for a later submission. This path
    still needs validation with cold textures, remaps, and held lists.
  - Schedule conversion/upload as data becomes ready, with bounded staging and
    residency budgets; release idle allocations after their actual last use.
    Parallel texture refreshes now use waves capped at 64 MiB of possible
    source snapshots, or 32 MiB under RAM pressure or limited-memory policy.
    A larger individual snapshot runs alone. Workers never have to wait for
    a reservation while holding staging or mapping locks. The benchmark
    reports split counts, the peak scheduled source footprint, and larger
    serial jobs. These are admission estimates and do not include the idle
    scratch pool or other staging. Validation is pending.
    With `VICTORY_STREAM_PREPARE_NATIVE_TEXTURES=1` and a converted package,
    the streaming worker can fill Windows upload staging from DDS before the
    texture pass. It only considers existing host copies with a complete
    guarded source. The worker fills privately, uses a separate 32 MiB staging
    reservation, and yields if normal recording already claimed the texture.
    The usual revision and fence rules still govern GPU uploads. Logs count
    bytes successfully staged early and bytes adopted by normal uploads.
    Adoption returns the speculative reservation without releasing active
    upload storage. Unused preparations become eligible for the idle sweep
    after three seconds and four frames. Runtime validation is pending.
    An unpublished preparation now fills every valid DDS row before
    publication and skips clearing a reused pool slice first. A failed read
    drops the private slice. Regular uploads still clear reused storage for
    missing rows. Logs count bytes of avoided clearing. Validation is pending.
    Streamed DDS prefills now require an existing upload-pool slice. They
    bypass the driver allocation and the pool growth lock, and can reuse
    a slice below the commit threshold for growing the pool. If no slice
    fits, preparation is skipped and demand upload retains its existing
    allocation path. Streaming diagnostics count these skips so validation
    can compare memory growth with actual preparation coverage.
    When a permanent placed texture gets a Windows resource after storage
    completed, creation now schedules exact preparation from the recent
    coverage. The worker verifies the copy serial and current source
    revision, shares the same queue and staging caps, and never creates a
    second texture. Logs distinguish bytes prepared through that route.
    A deferred refresh can take an unused prepared upload out of the cache
    and own it for that flight. This also covers existing textures using
    lazy staging after a new stream write. If the upload already has an owner
    or preparation is contended, the flight keeps its independent allocation.
    Ahead uploads now reserve their padded Windows staging footprint before
    allocation, with a 96 MiB limit or 32 MiB on limited-memory hosts. Copy
    batch sizing uses those same bytes. Failed admission, canceled preparation
    and fence completion release the reservation. A normal list may take over
    while staging is being prepared, and a pending upload becomes visible only
    with its actual queue job. This work awaits validation.
  - Reclaim sparse texture heaps and prevent cache/snapshot growth over long
    driving sessions. Cache capacity must not be treated as released VRAM.
    The registry for textures backed by system memory now keeps one entry
    per live copy. Creation and retirement update it, so old addresses and
    repeated allocation of the same texture cannot grow the registry.
    The sweep checks at most 4,096 candidates for return to the GPU per pass,
    uses the copy's recorded heap type, and fits each candidate into the
    remaining local-memory allowance. The ordinary idle sweep now wraps at
    the end of its registry and skips copies another worker is creating.
    Sweep timing includes candidate selection and sorting. Validation is pending.
  - Acceptance: same-route captures show read-to-first-usable-draw latency and
    RAM/VRAM high-water marks; retained allocations have justified lifetimes
    and repeated sessions do not accumulate unnecessary memory.
    Streaming timing now samples complete multi-read coverage in addition to
    one-request matches. It reports the latest contributing read to queue or
    mesh binding, and the earliest contributing texture request to upload
    fence. Missing or expired component records produce no sample. The upload
    fence and the mesh binding are separate milestones. Validation is pending.
    Ahead uploads also report the first successful descriptor publication for
    the exact uploaded copy. Multiple views of the same upload count once,
    and replaced or rejected slots do not count. The interval from the
    completion callback to publication measures descriptor delay. Actual GPU
    sampling is a later milestone and remains unmeasured here.
    Mesh timing now samples a vertex or index range at emitted Windows draw
    commands, after binding and draw admission succeed. It reports elapsed
    times from the first contributing request and the last contributing
    arrival. Dropped draws and CPU-expanded rectangles are excluded. Merged
    indirect commands, GPU execution, and shader sampling are outside this
    measurement. The comparison keeps these fields distinct from earlier
    first-binding metrics. Validation is pending.
  - Current: upload-ahead, memory reclamation and bounded texture draining exist;
    fragmentation and streaming stalls remain.
  - Paged-root template byte limits are written, validation deferred: cached
    plans now admit at most 16 MiB of plan/vector metadata and retain references
    to at most 128 MiB of distinct nonshared shadow spans, in addition to the
    existing 16,384-entry limit. Several plans referencing the same shadow charge
    that span once. Original physical storage shared directly by the GPU is not
    charged as an additional mirror. Capacity eviction and mapping/idle removal
    update these ownership counts; oversized plans remain caller-owned without
    displacing smaller cache entries. Recorded, active and retired work keeps
    its existing references, and other shadow caches retain their own lifetimes.
    Logs expose cache ownership separately from resident/committed RAM or VRAM.
    The remap registry now retains one plan link per 4 MiB bucket rather than
    one per 64 KiB page. Remaps still test exact page overlap within each
    bucket, and the template budget includes its registry links. Validation
    is pending.
    Shared physical page imports now serialize only per backing key, with
    driver creation outside the cache lock. The shared view cache retains at
    most 16,384 entries. Active plans may own uncached views and still retain
    their original pages. Templates publish under their mapping lease, and a
    concurrent equivalent template is reused. Oversized root ranges are
    rejected before page import. These changes await validation.
    Unregistered root ranges that span consecutive pages in one physical
    section can now bind a single imported Windows view. The translated
    shader uses its existing linear directory encoding, including the
    byte bias at an unaligned root, and equivalent aliases share one view.
    Registered buffers retain their authority for GPU-authored contents.
    Scattered and unimportable ranges retain their existing path. Cached
    views are limited to 16,384 entries and 1 GiB of summed section spans,
    including overlapping views. The contiguous alias fixture is unrun.
    Linear paged reads now record their shader-visible range as the GPU
    dependency, including containing and adjacent dwords read by narrow loads. Physical
    aliases still inherit that dependency through fence retirement. Other
    shared bindings keep whole-buffer tracking. Validation is pending.
    A smaller contiguous read can reuse a completed import that covers its
    physical range in the same section and generation. The shader keeps its
    requested byte offset and dependency range. Reuses are counted in the log.
    Scattered root directories now also reuse covering imports for each run
    or fallback page, preserving their individual byte offsets. A covering
    import can serve either path while an exact import is still pending.
    Scattered reads continue to track the full imported view for ordering.
    Contiguous imports now take their own section alias under the mapping
    lease, then release the lease while waiting for or creating the driver
    view. The completed plan publishes only if the physical section, generation,
    offset and extent still match. Buffer registration also participates in
    invalidation so a new registered owner takes precedence. Validation is pending.
    Scattered buffers now combine adjacent pages in a single section into
    one imported view per physical run. Individual shader directory entries
    retain per-page offsets, while neighboring entries reuse one descriptor.
    A refused run import falls back directly to individual pages. Holes and
    private-page mirror handling stay on their existing paths. Builds and
    gameplay validation are pending.
    Root directories now write directly into the list's mapped scratch
    allocation, without temporary slot and word vectors or a final metadata
    copy. A directory first used through a direct root SRV can later get its
    own table descriptor pointing at the same bytes. The null fallback
    remains reserved for missing source pages. Validation is pending.
    Hash-table/order/index overhead is bounded separately by existing entry/index
    policies. Reference-union and metadata-pressure/oversized lifetime tests are
    written but unrun. Live peak-memory and driving-tail improvements remain open.
  - New implementation, validation deferred: complete converted-source
    publications enqueue native DDS file/geometry preparation on a single
    worker, with at most 64 metadata-only queued jobs. Uploads can reuse prepared
    readers rather than opening/parsing files on the submission path. Exact
    publication ownership prevents stale results from attaching after writes or
    remaps. Prepared readers share the 64 MiB source budget and retire in least
    recently used batches under pressure; active uploads retain their own reader.
    Missing/late preparations preserve the existing demand path. Aggregate reuse
    and queue counters and a deterministic fixture path are written but unrun.
    Demand-open readers now share the same budget, including their DDS read
    buffers. Provenance-selected GPU uploads open and parse demand files before
    acquiring the title mapping lease. They establish the source revision after
    opening and retain it through the upload, so remaps can proceed during I/O.
    Validation is pending.
    This does not prepare the GPU resource early or release original CPU backing;
    native texture loading remains opt-in and no live FPS gain is established.
  - Stream-ready scheduling correction written, validation deferred: readiness
    hints now use a sequence-numbered bounded history with an independent cursor
    for each descriptor heap. One heap no longer drains hints before another
    heap can prioritize its matching textures. Each heap advances once per batch;
    unchanged cursors return immediately, and new-event lookup uses a binary
    search. History remains capped at 1,024 entries and expires hints after three
    seconds. Logs distinguish overwritten history/buffer hints from actual
    per-heap rollover misses. Independent consumers, rollover and expiry cases
    have test code written but unexecuted. This fixes readiness fan-out, not
    source coherency or every GPU-upload stall.
    A buffer registered after its file write now queues the exact generation
    when recent readiness coverage contains it. Deferred assets also publish
    readiness when their pages gain a title alias, using the current section
    binding. These paths use the existing worker, queue, upload reservation,
    and freshness checks. Logs distinguish bytes warmed after registration.
  - Cross-request priority assembly is now written but unvalidated: a shared
    interval/age index joins completed byte ranges before publishing a texture
    hint. A chunk arriving in a later frame can therefore complete the priority
    range even if a heap consumed earlier chunks already. Gaps remain gaps, and
    the oldest constituent controls the three-second assembly lifetime. Both
    indexes hold at most 1,024 components. The old 512-slot hint cutoff is removed;
    it discarded later matches after consuming their event. Marking all matches
    puts them ahead of speculative rechecks in the next texture batch, oldest
    write first. Up to a quarter of the selection remains available for normal
    work when there is a backlog. Failed or partial attempts lose the priority
    hint. The existing texture-pass, staging and residency budgets still apply.
    Synthetic gap/bridge, byte-union, expiry and index-bound cases are written
    but unrun. These hints schedule preparation; existing write/remap ownership
    and GPU dependencies still decide whether a resource can be used.
  - Ahead-upload completion correction written, validation deferred: a failed
    copy/reset/signal/wait now enters the renderer's existing GPU-failure report
    while the batch still retains its resources. It no longer runs successful
    descriptor callbacks, recycles staging or resets the allocator after unknown
    GPU completion. Initializing only the first of two workers now leaves a usable
    single-worker service rather than abandoning it. Batch selection respects the
    16 MiB target before taking another texture; one oversized texture runs alone,
    within the existing global 96 MiB (32 MiB under host-memory pressure) admission
    limit. A command list that encounters an upload already on the copy queue
    now waits on that exact job's completion and wakes before descriptor
    publication. The previous wait polled the shared queue and could proceed
    after a second even with the upload outstanding. Descriptor drains still
    wait for their publication callbacks. Logs report aggregate command-list
    wait time. Correctness and live latency await the final validation batch.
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

      Drafted separate restoration lanes for disjoint batches in packed
      geometry sources. Requests for the same source offsets still serialize,
      and each positioned batch ends before the next lane's range. The global
      increase in simultaneous base scratch is capped at three 64 KiB pages.
      Compressed archive recovery retains its existing global lock.
  - Physical DirectStorage completion now uses one alias snapshot of the
    section slices it actually wrote. Write invalidation, converted-source
    publication and upload hints reuse that snapshot. This removes a second
    physical-page-table lookup and temporary per-page alias allocations.
    A failed in-place decode still invalidates its destination. Short
    successful reads publish readiness only for their completed prefix.
    These changes await the final validation batch.
  - Scattered DirectStorage copies now open all destination windows before
    writing any bytes. A later mapping or commitment failure can retry without
    leaving an unpublished partial copy behind. The prepared windows alias
    the destination sections and carry no additional payload. Temporary
    views also use the section commitment bitmap so an already committed
    page does not need another commit call with lean mapping enabled.
    DirectStorage now resolves and retains the destination sections once per
    page-list snapshot. Direct decode, scattered writes, mapping retries and
    write publication use those same sections. The compatibility retry for
    a changed title page list still starts with an explicit new snapshot.
    A list that never resolves fails before decode. Validation is pending.
    Uncompressed reads from retained private memory now copy directly to
    their physical destinations, including scattered pages. They can skip
    the request-sized intermediate output buffer. Enqueue retains proven
    private backing through completion, cancellation or close, enabling
    admission with no temporary payload reservation. Unknown sources keep
    their normal reservation. The byte counter and unaligned scatter fixture
    are written and unrun.
  - Lazy materialization now rejects non-overlapping requests using one
    allocation-free range lookup. It collects extra view starts only when
    a request spans multiple lazy views. With the normal lean mapping policy,
    it relies on the section commit that lazy placement already performed.
    Failed host mappings stay lazy and do not publish a writable view.
    These changes are written and await the final validation batch.
    Guarding a soft view now checks complete coverage without allocating a
    range list. When a view becomes writable, its coalesced aliases enter the
    descriptor journal in one batch. Converted source proofs for an unguard
    batch are also revoked under one registry lock before any block is opened.
    The same physical writes still invalidate every affected alias.
    GPU stores and runtime-owned section writes now invalidate converted
    source proofs under one registry lock per alias batch. CPU write faults
    use the same batch and notify the descriptor journal once. Private faults
    bypass the alias lookup, and a proof invalidation affecting a single
    texture avoids allocating a set of matching assets. Validation is pending.
    Deferred texture faults now release the physical-view lock before reading
    reconstructed pages. Page I/O releases the section registry lock as well.
    Section commitment for untouched pages now runs outside the physical-view
    lock too. Materialization retains the physical owner while it commits and
    resolves the current title view again before mapping it. If another fault
    installed that view in the meantime, the faulting instruction can retry.
    A retained request serializes its one-page scratch budget, and a concurrent
    overwrite supersedes an older restore before it can publish. The fault
    resolves the current view again before mapping it. Eager contiguous maps
    prepare existing recipes before taking the mapping locks. The streaming
    summary separates time waiting on the request from reconstruction time.
    A failed package read can recover up to 8 MiB of consecutive requested
    pages of that same asset in one archive pass. Publication rechecks the
    physical recipes and falls back to committing one page under memory
    pressure. Soft reads consume the newly committed prefix. Ordinary
    package reads retain their single-page scratch. Validation is pending.
  - Normal contiguous maps now resolve page numbers into consecutive section
    runs before taking the mapping locks, using the same resolver as storage.
    There is one retained section owner per run. An unknown page leaves the
    previous contiguous mapping in place. Scatter maps also prepare each group
    before acquiring those locks. Lock-wait timing excludes this preparation.
    The low-address placement experiment keeps its existing lookup ordering.
    Validation is pending.
    Deferred soft-pool scatter calls now retain up to 64 mapping owners
    before taking one remap lock for the group. They leave untouched pages
    uncommitted, end the group at a repeated destination, and keep the
    original successful-prefix behavior when a later page cannot be mapped.
    The ordinary scatter path now uses the same bounded mapping transaction
    even when converted assets and soft mappings are disabled. It prepares
    retained section owners and any required backing before taking the lease.
    Repeated destinations and failed pages preserve the sequential result.
    The candidate run's worst title-copy interval recorded 776.2 ms per frame
    waiting for the mapping lease out of 776.9 ms in title copies overall.
    The 33 XMem correctness tests passed, including 200-page scatter,
    repeated destinations, unknown-page failure and concurrent readers.
    The two performance tests were skipped. Gameplay still needs to measure
    how much this change reduces the wait.
    Nonoverlapping GPU alias copies can now publish one soft view for up
    to 64 consecutive section pages when the destination placeholder permits
    it. On CPU access to an uncommitted span, only the requested aligned
    pages are materialized when the placeholder can be split. Validation is
    pending.
    Nonoverlapping page-mapping copies now walk the source view tree once
    in address order. They retain one section owner per consecutive run
    during the remap and derive individual offsets only where the destination
    requires separate mappings. A source hole still ends the successful
    prefix. Overlapping copies keep their existing sequential behavior.
    Post-remap recipe publishers share a mapping read lease in groups of
    eight. Each part still resolves its current section and offset before
    publishing a proof or readiness notification. The remap write lock and
    physical-view lock are already released during publication.
  - Title copies from retained private backing can now write directly into
    an already committed contiguous soft destination section window. The
    ordered write drains readers of every affected alias and publishes the
    write while the mapping lease keeps its physical ownership stable.
    Destination materialization and CPU guard opening are avoided on this
    path. Mixed destinations retain normal handling. Coverage is logged,
    and correctness and live timing validation are pending.
    The same path now accepts already committed source sections and
    fragmented destination sections. It admits every window before
    writing and rejects overlapping aliases. The mapping lease covers
    the copy and publication, and this path cannot map or reconstruct a
    section while it holds the lease. Aligned full-page copies into an
    existing contiguous deferred section can replace old recipes without
    reading their archive bytes. A single page of scratch captures the new
    bytes before committing and publishing that page. Partial or unknown
    destinations and failed copies still use normal handling. Validation
    is pending.
  - Section commit lookups and publication now use masked bitmap words.
    Large mapped ranges check up to 64 title pages with one atomic load
    and publish successful commits with one atomic update per word.
    Storage windows still group missing pages into contiguous commit calls.
    The bitmap only records successful commits and concurrent publishers
    preserve neighboring pages. Boundary test code is written and unrun.
  - Root buffer remaps now walk just the indexed pages in the affected
    address range. Overlapping pages retire each plan once, and an eviction
    preserves any current plan published for the same address in the meantime.
    Recorded command lists keep their original plan until completion.
    This change awaits the final validation batch.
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
  - First use of a registered buffer now builds under that registration's
    own creation lock, outside the global buffer registry. An alias retains
    its mapping lease through publication. A mirror releases the lease before
    allocating, and a registration that disappeared or was replaced cannot
    receive the old result. The caller resolves overlap priority again after
    a cold build. Stream warm-up skips buffers with a direct-sharing source so
    it cannot publish a mirror ahead of their normal import. The worker also
    receives assembled read coverage, allowing it to prepare a buffer that
    spans multiple requests. Each hint examines at most 32 registrations that
    could overlap the latest arrival and keeps the existing staging budgets.
    Validation is pending.
    The remap producer now indexes only published registered aliases. It can
    retire every overlapping alias, including a long one behind hundreds of
    newer registrations. The live largest alias length bounds the search,
    and entries and lengths retire with the alias. Ordinary mirrored buffer
    registrations stay out of this index. Coverage is written and unrun.
    Registered-buffer lookup now resolves the full enclosing range, rather
    than falling back to a raw mirror after 64 shorter registrations. Sparse
    address buckets track their furthest live endpoint so a lookup can skip
    buckets that cannot hold the request. Draw lookup, descriptor peeks and
    root-buffer plans use the same registry decision. Coverage is written and
    awaits the validation batch.
    Raw windows now select existing backing under a shared cache lock and
    import or allocate outside it. Cold requests for one exact window share a
    short-lived creation lock. The producer rechecks the preferred window
    before publication, and imports retain the mapping lease through that
    publication. Remaps use the largest published alias span when looking
    back, so they also retire affected aliases wider than the nominal window
    grid. Correctness and live wait changes are pending validation.
    Contiguous raw and registered section imports now capture an independent
    section view, release their mapping lease for the driver import, and
    reacquire it before publishing. Publication requires the same physical
    section, generation and offset. A busy writer or changed mapping uses
    the normal fallback. Owned private imports still retain their lease;
    multi-page root plans can retain their outer lease for snapshot coherence.
    Aggregate logs count discarded imports. Validation is pending.
    Shared imports of contiguous physical sections can now keep the runtime's
    existing window alive through GPU retirement, including for native title
    mappings. This skips a separate Windows map/unmap per successful import.
    A driver refusal retries with an independent alias, and publication checks
    the original physical identity. The last title page owner retires the
    registration independently of the mapped storage retained by GPU work.
    Section counters keep charging that storage until its final release.
    Reuse and refusal counts are logged. Validation is pending.
    CPU writeback through an unguarded section alias also registers the
    runtime's existing whole-section window when available. It keeps exact
    reverse lookup from that window to the title aliases, rechecks the
    section generation before publication, and takes ownership only until
    the title's section registration retires. Validation is pending.
  - Shared-buffer flight retirement removes each read by its exact key.
    Remapping walks only outstanding accesses to that section generation.
    Alias lookup visits mapped pages in the actual physical span, and known
    partial writes publish their exact byte ranges at each alias. Adjacent
    data in the same page no longer inherits the entire GPU write. Existing
    remapped-address and overlapping-flight coverage awaits validation.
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
  - Descriptor synchronization now limits write-watch queries to pages with
    host counterparts and clips byte reads to the mirrored slot range. A heap
    with no dirty mirrored bytes skips snapshot preparation and worker dispatch.
    The final partial page is observed once at page granularity so its discarded
    tail does not keep the page marked dirty. Validation is pending.
    The raw scanner now coalesces dirty bytes into disjoint slot intervals
    before dispatch. A descriptor touching two subpages is compared once,
    including unaligned heap placements. Failed reads reopen only their
    affected tracked pages for retry. Validation is pending.
    Each pass shares its scan-range, worker-part, mirror and retry buffers
    across heaps, and skips heaps with no mirrored slots.
  - Pending buffer-view changes now drain only the bitmap words named by
    a producer. A mark arriving during a drain can be processed in that
    drain or the next without losing its slot. The rotating rescan also
    avoids mirroring a live slot twice if it is already in the change queue
    and in that pass's periodic partition. Changed removals still run.
    The rotating pass no longer walks empty slot positions to rediscover
    those removals. Its own mirrored records update the retained range
    directly without enqueuing themselves again. API writes, raw stores,
    and table reads still publish their changes to the next pass.
    Heap binding recording assigns the view and sampler handles to their
    immutable roles directly, so playback does not scan the original array.
    Validation is pending.
  - The bindless buffer sweep now keeps each host copy's covered range
    across passes. An unchanged slot leaves that range alone. A removed
    boundary triggers a walk of only the slots that reference its copy.
    Rotating and write-driven mirroring still handle stale and remapped
    slots. The rotating pass also selects its slots directly from bitmap
    words. Each copy has one retained owner in the coverage index, and
    per-slot links add eight bytes of metadata. Frame logs report the number
    of slots visited for boundary rebuilds. Validation is pending.
  - Dynamic Windows descriptor slots now track ownership in a packed
    bitmap, one bit per slot. The search finds free runs a word at a time
    and preserves cursor order, including runs crossing the cursor and
    word boundaries. Releases use word masks and count only slots that
    were owned. Diagnostic logging runs outside the heap allocator lock.
    For 262,144 slots the occupancy map drops from 256 KiB to 32 KiB.
    The existing fixture now covers multiword runs. Validation is pending.
  - Descriptor remap batches now publish exact ranges under one journal lock.
    Touching and overlapping remaps merge at the tail while no heap has
    taken that snapshot. Disjoint ranges keep separate records. A snapshot
    seals its version before queue processing, so a concurrent producer
    cannot hide a new remap behind a version already seen by a heap.
    Texture passes append all affected slots into one work vector without
    allocating a temporary vector or refinding a span for each range. Stream
    readiness walks fully covered spans directly and retains the existing mip
    coverage and preceding-neighbor rules. These changes await validation.
    Physical writes now use the same unsealed range joining, reducing journal
    turnover when completions touch the same pages. Heap cursors reuse their
    range snapshots and discard oversized scratch after processing. Each
    reader still seals its snapshot before another producer can extend it.
    Placed-texture writes resolve full and held-mip geometry together before
    taking the span lock. Draws and descriptor writers share the same bounded
    1,024-entry metadata cache per calling thread, using a typed description
    without padding words. This replaces the unbounded mip and per-heap size
    tables. Conflicting spans are removed during one ordered walk, preserving
    the existing overlap rules and stale-slot handling. Validation is pending.
  - Implementation written, validation deferred: hooked Create*View/sampler
    producers pass their known record words into host mirroring instead of
    rereading them. Hooked descriptor copies capture the same three view words.
    Successfully mirrored records enter a bounded acknowledgement journal;
    synchronization advances those words before comparing unknown writes.
    Two reusable buffers keep journal locks out of the snapshot update. They
    hold at most 4,096 entries each (128 KiB combined at 16 bytes per entry).
    Overflow discards acknowledgements and retains the
    ordinary scan. Aggregate counters report issuance, application and overflow.
    Unknown native stores still require dirty-page comparisons; initial pending
    writes replayed before host-heap publication retain their existing path.
    The snapshot now stores 12 bytes per slot. The buffered and fault-safe
    scanners inspect only the words read by view decoding, so a tail-only
    write does not requeue a slot. Both keep the original title slot stride.
    Mixed raw writes, record tails, overflow and concurrent-batch cases have
    test code written but unexecuted. Net preparation savings remain unproven.
    Contiguous API copies inside one live heap now batch texture-queue
    updates and snapshot acknowledgements in groups of up to 64 slots.
    Each record keeps its exact words and individual mirror result.
    Cross-heap and nonmatching strides retain the existing path, and raw
    title writes still use dirty-page comparison. Validation is pending.
    The grace-period queue now sets one bit per descriptor slot per frame.
    Multiple submissions in a frame reuse the same ticket. When several
    frames expire together, the queue merges their touched words and emits
    each due slot once in slot order. A later unexpired ticket retains its
    own deadline. The scan reuses both its pending and ready vectors across
    heaps. Interval logs count coalesced tickets. Validation is pending.

- [ ] **10. Avoid unnecessary unchanged-buffer refresh jobs.**
  - Reuse valid read/refresh proofs until a relevant CPU/GPU write or remap;
    avoid creating or scheduling work that its producer already knows is moot.
    Recording can now reuse a covering read of the same host buffer within
    the current write interval. Disjoint private writes are resolved from
    their producer journal without walking unrelated recorded commands.
    A merged copy extends its journal entry, and reused proofs keep their
    original interval. Indirect clamp fallback skips a second declaration
    when batch admission already requested the same bytes. Validation is pending.
    A list now remembers covering reads for up to eight alternating host
    buffers. A match in the same write interval skips the refresh hash lookup
    and job. A GPU declaration now expires the hint for its own Windows
    copy, matching the copy-specific flush. A covering hint can advance
    past disjoint title writes once the private allocation is retained and
    the whole recorded range is proved unchanged. That advancement fences
    the next copy join so the journal entry cannot grow after it was used.
    The exact refresh journal handles other cases. Validation is pending.
    Refreshes, scratch snapshots, table constants and GPU write declarations
    now advance their saved cursor after a successful disjoint-write proof.
    Each group of 32 writes stores its touched address bounds, so unrelated
    groups are skipped without visiting each entry. Reuse also fences the
    next adjacent copy merge so it cannot extend a write used by the proof.
    Scratch snapshots are linked by their retained allocation addresses.
    Asynchronous heap refreshes can insert steps without shifting those links,
    and copy joining preserves the pending refresh's place in the sequence.
    Submission discards each snapshot's metadata after its last dependent fill,
    including fills handled on the GPU. Validation is pending.
    For a buffer range already copied in full, refresh planning now visits
    journal writes newer than that copy. Clean gaps still break the copy
    runs, and new or partially initialized ranges still visit every page.
    This reduces per-page planning work for sparse writes. Validation is pending.
    Freshness queries now combine the covering-range version and per-page
    versions before walking journal writes. The former post-refresh
    diagnostic sampled title memory after the copy and has been removed.
    Producer write and remap events determine which bytes to refresh.
    In-flight buffer overlap checks walk the sorted write journal once and
    stop at the first stale page. Only merge work collects the full list.
    The disjoint-refresh profile now preserves widely separated ranges in
    the ordinary ordered queue too. A write entirely between those ranges
    does not drain them, and flushes keep all ranges of one buffer on the
    same worker. Single-range copies keep their existing path.
  - Acceptance: preserve mixed/overlapping writes, aliases and remaps while
    reducing actual preparation time in representative workloads.
  - Complete guarded texture refreshes now use their write/remap revision
    to decide freshness. When a refresh is due, it detiles the observed
    bytes and records the revision without hashing them for a second
    comparison. A retained texture with an expired complete proof returns
    to refresh directly. Untracked and partial sources keep their bounded
    content-comparison path. Validation is pending.
  - Publishing a host copy for an already selected buffer registration now
    preserves existing lookup hints. Read-only diagnostics also leave them
    current. Registration changes and remaps that remove a published alias
    still invalidate lookup hints before changing the answer. Regression
    coverage is written and unrun.
  - Current: batched journals and compiled refresh plans exist. Aggressive
    early filtering is optional because mixed-write microbenchmarks regressed.
    The batched filter now carries a compact stale-range mask through
    compaction. Workers send those ranges directly to the ordinary refresh
    without consulting freshness again. Unknown ranges keep the worker
    query. A stale hint cannot skip a copy or change write ordering, and
    does not bypass the submission's write-watch asking. The existing
    dense-write benchmark now exercises this path. Validation is pending.
  - Implementation written, validation deferred: `VICTORY_REFRESH_ADMISSION=1`
    classifies large buffer-only flush waves after their combined write-watch
    asking. Only a completely classified wave removes known-current jobs; its
    remaining jobs go directly to refresh without the worker's repeated
    freshness queries. Any incomplete/unavailable proof retains the entire
    original wave and the existing worker path. Mixed texture/split front waves
    keep their existing ordering. Known changed/uncopied and unknown-source
    cases have test code written but unexecuted. This experiment stays off by
    default until the final controlled CPU/frame-time comparison establishes
    a net gain; removing a worker job is not itself proof of a frame-time gain.
    Admission now distinguishes an actually stale copy from a range whose
    journal does not cover every relevant write. Uncovered ranges preserve the
    ordinary wave. The admission work uses one bit per tentative omission and
    skips compaction when no job can be omitted. Validation is pending.
  - Whole-allocation frees now resolve the allocation extent before Windows
    releases it. Texture provenance, mapping revisions, and waiting buffer
    refreshes receive that exact range. Unrelated proofs and refresh sleepers
    survive ordinary releases. Matching buffer subscriptions are removed in
    one pass, with the refresh state updated after the registry lock is released.
    Validation is pending.
  - At the mapping-revision index limit, compact 512 adjacent runs near the
    current change into their highest revision. This keeps the index bounded
    without resetting proofs elsewhere. Compaction can expire an unchanged
    proof inside its span and can never make a stale proof current. Regression
    coverage is written and awaits the final validation batch.
  - Partial converted-texture invalidation now removes page references when
    the last sourced bytes on that page are overwritten. A later write to a
    page with no source coverage does not revisit the asset. Unaligned ranges
    retain their still-covered boundary pages, and streaming can re-enroll a
    page later. Regression coverage is written and unrun.
  - Write-watch texture refresh now detiles supported dirty 2D subresources
    from one bounded source window at a time. Packed mip tails at the same
    offset share one snapshot. With direct uploads enabled, a stable section
    window or a large, proven-readable private mapping can be used directly.
    Scratch demand is bounded by the largest changed span that still needs a
    copy. The log reports bytes borrowed and the reduction against a whole
    snapshot request. Full refresh remains available for unsupported layouts.
    Validation is pending.
    A dirty mip group can now use its own exact package coverage even when
    the complete texture cannot. The DDS transaction copies only the chosen
    Windows footprints. A failed or superseded read keeps the previous bytes
    until ordinary detiling runs. Logs separate mip-group package bytes from
    borrowed tiled bytes. Validation is pending.
    Compatible linear mip/array uploads can copy straight to their Windows
    footprints without a tiled snapshot or CPU detile. Adjacent copy spans
    coalesce when their offsets continue in both layouts. Full uploads can
    also borrow established native physical windows without a page-by-page
    readability query. Validation is pending.
  - Fragmented texture refresh can compare a digest directly over its mapped
    segments. An unchanged result skips the full snapshot. A changed result
    still hashes and detiles the same private snapshot so those bytes agree.
    Digest-only reuse checks for previously uploaded textures request at most
    1 MiB of scratch, using one mapping plan and the same unreadable-byte
    behavior as the full snapshot reader. Validation is pending.

- [ ] **11. Prepare shaders and complete pipeline signatures before use.**
  - Audit existing translation caches, recorded-pipeline warm-up, startup reuse
    and discovery of new pipeline combinations; fix demonstrated gaps.
  - Acceptance: discovered signatures persist and warm correctly across runs;
    first-use misses and compilation stalls are measured and explained.
  - Current: content-keyed shader caches, pipeline libraries, startup reuse and
    background persistence already exist. New runtime states can still miss.
  - Generated rectangle geometry stages now use the same content-addressed disk
    cache during offline warming and gameplay. A key covers the generator
    fingerprint and both translated shader inputs. Pipelines with the same
    inputs can reuse the generated stage across fixed-function states and
    launches. Reads are size-bounded and verify the output digest. If an entry
    cannot be consumed, generation still runs through the original path.
  - Indirect execution now caches compiled Windows clamp bytecode by the
    complete shader source and the dispatch-limit and budget policy defines.
    Device root signatures and PSOs are still created on the current device.
    `VICTORY_PREPARE_INDIRECT=1` prepares the ordinary and enabled batched
    clamp and the fixed draw/indexed/dispatch signatures during offline
    warming or title startup. Cache rejection falls back to compilation.
    Dynamic draw counts still follow the existing GPU clamp and ordering.
    The implementation awaits the final validation batch.
  - [ ] Preserve first-use order and rank background pipeline preparation.
    - Implementation written, validation deferred: a bounded ordered journal
      records first requests independently of driver-library saves, preserves
      legacy membership without assigning invented ranks, and flushes on its own
      background worker and normal shutdown. Queued background builds use saved
      ranks and FIFO ties while preserving requested/screen/bake promotion and
      slow-compile limits. Optional `VICTORY_PIPELINE_FIRST_USE_TIMING=1` records
      first-request readiness, rank, frame, queue wait and build duration.
      No matched-launch performance acceptance has been established.
    - Exact and legacy pipeline identities now take one journal lock when
      selecting the earliest remembered rank. Unranked legacy membership
      still counts as previously requested. Validation is pending.
    - Promoting a pipeline on first draw now removes its original background
      entry immediately. General and screen workers have separate wakeups, so
      enqueuing one pipeline no longer wakes the whole pool. An unavailable
      general pool falls back to inline creation. Validation is pending.
    - Both same-process startup preparation and the offline `warm` command
      now use the journal parser, including legacy membership and the ranked
      format. Previously both treated ranked records as literal keys and
      missed them. Same-process startup deduplicates keys and ranks before
      applying the limit. The offline command prioritizes ranked, legacy-used
      and unseen keys in that order. Regression coverage is written and unrun.
    - Pipeline archive writes now resume from the exact byte offset after a
      failed append. Shader bytes are written before referencing pipeline
      records, and completed bytes are not repeated on retry. A single writer
      owns startup tail recovery and appending across processes. Pipeline
      archive scans read record headers and keys only. Queued entries retain
      offsets into the same opened archive, and build workers reuse one payload
      buffer each. Opening/read errors no longer count as evidence of a torn
      file. Regression coverage is unrun.
    - Offline warming and startup reuse an already interned shader by its
      complete archive hash. A cold read verifies its bytes and transfers the
      allocation to the shared shader. Future pipelines skip the read, hash,
      and allocation for that container. Recording new pipeline signatures
      reuses each shader's stored hash. Corrupt-payload and reuse coverage is
      written and awaits the final validation batch.
    - Concurrent cold requests for the same stage and container now share a
      verified archive read. A read or hash failure leaves another worker
      free to retry with its own source. Startup builds the shader-offset
      index for the selected pipelines only, with a full index if selected
      metadata could not be read. This bounds the retained index by the
      startup selection even when the archive keeps growing.
    - Offline warming now matches each helper's start and completion messages
      to the scheduled archive ordinal. A helper that fails before starting
      a pipeline leaves that pipeline eligible for a retry. Only a failed
      process with a confirmed in-progress pipeline can retire that ordinal
      as a compiler failure. The watchdog wakes immediately on normal exit.
    - Offline warm-up sizes its process pool from CPU concurrency and the
      smaller of available physical and commit memory. Each helper admission
      budgets 1 GiB with a 2 GiB reserve and rechecks between batches. Existing
      helpers finish when headroom contracts. A memory stop preserves completed
      receipts and leaves unfinished pipelines eligible for retry.
    - Warm-up helpers seek directly to the pipeline records selected by the
      parent. They check the requested headers before reporting a started
      pipeline, so a changed archive leaves the batch eligible for retry.
      The parent also builds the shader index once and passes the existing
      offsets for each helper's selected stages. Helpers seek directly to
      those shader records when the batch has complete locations. Manual
      ordinals and incomplete batches still use the archive scan. Startup
      timing is pending.
    - Offline `warm` helpers now export Windows PSO blobs keyed by the exact
      Windows description and adapter, driver and runtime fingerprint. Later
      launches try them on a normal library miss, including compute, graphics,
      depth-bounds and mesh pipelines. A driver refusal retries the original
      creation path. Reads are limited to 8 MiB per blob and 64 MiB across
      workers, and no read buffer survives PSO creation. The benchmark still
      needs to establish how much these blobs reduce first-use stalls.
      [Direct3D 12 cached pipeline state](https://learn.microsoft.com/en-us/windows/win32/api/d3d12/ns-d3d12-d3d12_cached_pipeline_state)
      The launcher's existing `warm --used` step exports the blobs. The
      cache fingerprint now collects adapter capabilities before hashing
      shader settings, so preparation and gameplay use the same identity.
      Launch now reads the matching blob directory once and keeps at most
      2 MiB of sorted keys. A missing key skips an attempted file open,
      where available blobs still go to the driver for admission. Warm-up
      exporters retain live lookups, and catalog failure uses normal
      reads. The fingerprint is reused within the process and hashes
      runtime DLLs in 64 KiB windows. Startup compiler workers reopen the
      indexed pipeline and shader archives by handle with independent
      cursors. Pipeline workers can use the original locked handle if
      reopening is refused. Validation is pending.
    - An earlier offline `warm --used` run prepared 4,469 of 4,472 known
      pipelines in 712 seconds on this PC. Three had no host pipeline and
      none remained queued. The run confirms offline coverage of that
      archive. The gameplay comparison still needs to measure first-use stalls.
      The report counts accepted and rejected blobs before the route and
      during fully observed foreground intervals.
      The optimized candidate prepared 96 recorded pipelines in 32 seconds
      with two workers and wrote 95 driver blob files (6,869,282 bytes). A
      repeat of the same 96 entries took five seconds. Per-pipeline p90 fell
      from 989.9 ms to 10.1 ms. This is offline warm-up timing. It includes
      reuse from the driver cache and does not measure gameplay stalls.
      Warm-up now aggregates cached-state acceptance separately from pipeline
      creation success. Repeating a 24-entry diagnostics batch reported 24
      accepted blobs and zero driver refusals. The optimized candidate began
      preparing its remaining 4,472 previously used records with two workers.
    - Shader interning now preserves the declared pipeline stage as well as
      the exact container hash. The sweep can release old cache-only containers
      and translations above 256 MiB, or 64 MiB under memory pressure. Active
      pipelines retain their own references, and disk translation entries stay
      available. These limits trigger reclamation; live ownership can keep usage
      above them. Runtime validation is pending.
    - A translated shader can release its resident original container as soon
      as an archive append or a verified archive read establishes its exact
      disk location. Live pipelines retain translated code and binding plans.
      Optional original-container consumers can reopen and verify the archived
      bytes. Structure-builder and named-kernel classifications are memoized.
      Shaders without a proven archive location keep their original bytes.
    - Startup retention keeps the live Windows pipeline without holding a
      second copy of its creation recipe. First matching title creation takes
      the strong reference, and equivalent active title objects can still
      share it through a weak cache entry. The normal memory-pressure sweep
      drops unclaimed startup pipelines and expired entries outside the lock.
      Driver cache data remains available for later creation. Startup and live
      memory effects await the final validation batch.
    - Live pipeline objects now share the pending pipeline's interned shader
      list. The compiler takes and releases the original graphics description
      and input names when the Windows build finishes. An adopted startup
      pipeline releases that description immediately. The archive writer
      writes immutable shader containers from their existing allocations and
      releases each one when its record is done. Partial appends still resume
      from the saved byte position. Validation is pending.
    - Live startup adoption now matches full shader hashes and binary graphics
      fields, including exact float bits and untruncated input-name lengths.
      The legacy archive/first-use key still selects a candidate and preserves
      saved ranks; its display-derived identity alone cannot authorize reuse.
      Regression coverage is written and unrun.
    - Equivalent live requests, including an overlapping startup warm-up,
      share one pending or ready Windows pipeline by full binary identity.
      This shares the shader binding plan and root signature as well as the
      PSO. The live index holds at most 32,768 weak entries. Startup claims,
      first-use ranks and the legacy archive format remain separate. The
      device's sampler feature is queried once. Validation is pending.
    - New pipeline archive records and first-use entries derive their key
      from full shader identities and binary graphics state. The new record
      format preserves full input-name lengths and rejects payloads that do
      not match their key. This keeps pipelines with identical display text
      but different state in separate records. Legacy archives remain
      readable, and earlier request ranks can still seed live scheduling.
    - Startup and offline warming now merge legacy and exact records for
      the same binary recipe before applying a pipeline limit. Legacy identity
      is recovered from metadata without reading the shader containers. The
      offline command carries forward success and failure receipts, and live
      scheduling keeps historical slow-build classification and request rank.
    - Concurrent misses for the same Windows pipeline library key now share
      one driver build. Registration occurs before releasing the same-name
      library load lock. Compiler work remains outside the library locks.
      The asynchronous writer retains the result through its store, closing
      the gap in which another request could compile the same pipeline before
      the store became visible. The pending entry expires with its final owner.
      Static-sampler library bypass and unrelated builds keep their paths.
      Build sharing is counted in the library log, with live validation pending.
    - The Windows graphics and mesh pipeline library uses binary state keys,
      including exact float bits, actual depth-bounds support, the root
      signature and generated rectangle stages. Legacy keys can still load
      through driver descriptor matching. Legacy hits do not write a second
      entry; new compilations use the exact key. Validation is pending.
    - Pipelines with different shaders or fixed-function state can now
      share the same Windows root signature and serialized bytes. The
      cache compares the ordered parameter and range fields and all
      static-sampler fields, including exact float bits, on the same
      device. Concurrent builds share preparation for that recipe. The
      4,096-entry weak index keeps no idle root payloads. Creation and
      reuse are logged separately. Validation is pending.
    - A second bounded weak index identifies common stage combinations
      before allocating root parameter, descriptor range, or sampler
      arrays. It keys on the same device, exact shader identities,
      visibility, and sampler capability. A miss uses the exact recipe
      cache, so different shaders can still share identical layouts.
      Cold preparation packs descriptor ranges into one allocation rather
      than one allocation per table.
    - Constant-copy and root binding plans now live on the translated
      shader, with parameter numbers relative to each shader stage. Each
      pipeline supplies its stage base. The root-signature builder uses
      the same plan as draw preparation, and a pipeline stores its view-heap
      requirement once. This removes per-pipeline binding-plan allocations
      when the same shaders appear in multiple state combinations.
    - Pipeline completion now wakes only recorders waiting for that exact
      pipeline. A pipeline already ready after promotion does not reserve any
      wait budget. The shared per-frame and separate screen budgets still apply.
    - With `VICTORY_PIPELINE_SPECULATIVE=1`, title creation can queue a new
      state combination while all of its shader translations are already
      available. The queue holds at most 64 weak entries and starts only one
      such build at a time, with at least two general workers and no current
      RAM pressure. Requested and ranked work are picked first. An actual
      draw promotes pending work without duplicating it. Logs count starts
      and readiness at first use. The explicit native-performance profile
      requests it. Live readiness and contention still need validation.
    - Same-process startup retains at most 4,096 pipeline candidates in saved
      priority order. Workers stop taking more if physical or commit headroom
      drops below the 3 GiB reserve, while admitted builds can finish.
      Deferred pipelines remain eligible for ordinary live preparation.
    - With `VICTORY_PIPELINE_RECORD_AHEAD=1`, the thin command stream can
      queue its exact bound pipeline at the first draw or dispatch after a
      bind, before the playback worker reaches the command. Direct and
      indirect work share the existing requested queue and pending build.
      In-order passes continue creating pipelines through playback. The
      first-use journal still records playback requests, so an abandoned
      recording cannot claim a first-use rank. The opt-in scheduling mode
      awaits validation against readiness, build time and draw drops.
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
  - Partial texture refresh now gets each storage span directly from the
    layout's existing mip order, including shared tail bounds. It searches
    only the relevant pages of the sorted write journal and carries dirty
    spans into the refresh without a second geometry pass. This adds no
    retained metadata or payload.
  - Additional immutable texture-footprint ownership is written, validation
    deferred: each actual PC texture retains its immutable resource description
    and lazily builds driver upload geometry once per requested physical mip
    suffix. Staging generations share the same geometry arrays by Arc rather
    than copying them or repeating GetDesc/GetCopyableFootprints. The index is
    bounded by that resource's mip count; growth/replacement creates a separate
    owner. Equal complete Windows descriptions and mip suffixes now share
    footprint arrays across textures on the same device, through a 4,096-entry
    weak index. A miss builds outside the index lock. No source addresses, payload bytes, write revisions or GPU upload
    allocations are cached here. Metadata outlives its texture only while a
    staging owner still retains it. Aggregate logs expose requests, builds, live
    geometry and record capacity; baseline object/index overhead is separate.
    Driver-oracle, same-device sharing and final-owner lifetime test code is written
    but unexecuted. This does not change the dynamic submission-range cache or
    establish a live preparation/FPS gain.
    `VICTORY_ARRAY_MIP_STAGING=1` packs the selected Windows mip suffix for
    single-plane, single-sample 2D array views. Each slice keeps its correct
    Windows subresource index in immediate, prelude and ahead uploads. The
    original console-read range remains whole when needed for tile layout and
    write coverage. The driver-footprint fixture covers the new array case and
    awaits the combined validation batch.
    Ordinary table uploads of that suffix can now read DDS before the
    larger mips arrive. Each slice proves its own tiled prefix, and all
    prefixes must identify the same converted asset. Later changes refresh
    only the affected slices. A missing proof or mismatched asset keeps the
    existing update path. Bindless staging now carries the same per-slice
    evidence into slot rechecks and retains it on the Windows texture after
    staging retires. A descriptor rebind can reuse the uploaded suffix if
    its slices are still current. Existing retries for incomplete mappings
    remain in place for those uploads.
    With lazy native staging enabled, table submissions also use that retained
    proof. An unchanged array suffix allocates no persistent upload staging.
    A changed suffix writes and submits only changed slices when their DDS
    source can still be proven. The replacement staging allocation uses the
    existing full-suffix geometry and remains owned by the recorded lists
    through completion. Failed DDS reads retain the ordinary refresh path.
    [Direct3D 12 subresource indexing](https://learn.microsoft.com/en-us/windows/win32/direct3d12/d3d12calcsubresource)
  - Shared lazy detile preparation is also written, validation deferred: a PC
    texture retains at most one complete immutable source-layout key. Staging
    generations share its address plan; a different layout replaces that cache
    entry without mutating a plan retained by older work. The plan and owner
    share one Layout allocation. Compilation occurs only at a real detile, after
    converted-row copies have had their opportunity, so native DDS uploads do
    not compile unused address maps. Compiled metadata and temporary vector
    growth are admitted to a shared 32 MiB budget, then charged at retained
    capacity. Each plan still has the existing 64 KiB address-map limit. Failure
    keeps the ordinary detiler and does not poll/retry admission per subresource.
    The final owner releases its reservation. Original Layout/index object
    overhead is separate from this compiled-map budget; no payload is cached.
    Logs expose build time, current/peak reservations and denied admissions.
    Lazy reuse, changed-payload equivalence, layout replacement and lifetime
    test code is written but unexecuted; live net CPU/RAM/FPS gains remain open.
    A bounded weak index now lets separate textures share the same exact
    detile layout and its lazily compiled plan. A matching description only
    supplies a candidate. The full layout, including mip placement and
    swizzle metadata, must agree. The index keeps no texture, upload payload
    or owning reference. Staging cache hits no longer clone the source layout.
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

      Drafted direct scatter reads for converted geometry. When the final
      section windows are available, a seekable package fills them in request
      order without allocating a full decoded output buffer. If the deferred
      backing cannot be installed and the windows cannot all be opened at
      once, one 256 KiB buffer writes individual ranges. The compressed input
      used to find the package is dropped before the writes start. A package
      I/O error invalidates the attempted destination. The reservation stays
      available through all destination retries for the original archive
      decoder. Requests that may supply a texture retain their whole-buffer
      source discovery path. Validation is pending.
      A staged scattered write with a partial first or last page now restores
      those edges only. Complete pages replace their deferred asset recipes
      without reconstructing data that the write covers.
      Raw file reads share the direct-scatter path when their size cannot
      match the converted texture index. Potential texture matches retain
      whole-chunk provenance, and deferred writes retain their first chance
      to leave title backing uncommitted.
      Admission reserves at most 256 KiB of destination scratch for these raw
      reads, plus the existing unbuffered I/O allowance where applicable. When
      the direct path cannot open a window, one buffer serves page-aligned
      subranges in request order. A failed read or write invalidates the
      attempted destination, and no completed source is published for it.
  - [ ] Charge all temporary decode allocations to the streaming budget (item 7).
    - Implemented: admission now reserves file input, combined intermediate
      capacity, possible scattered output and BCPack history. The decoder
      exposes scratch size from its shared format geometry. Borrowed memory and
      final title backing are not additional staging. Combined decode drops
      compressed input before BCPack, so its reservation is the maximum
      overlapping phase. Input admission also covers already allocated output
      when a packed-cache lookup falls back.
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
    - BCPack now packs each block as the lane scheduler emits it. The
      whole-texture symbol allocation is gone, leaving only the fixed
      256-block history on the heap. Admission and deferred archive recovery
      use the smaller requirement. Raw scatter reads also release their input
      alignment reservation before mapping retries. Validation is pending.
    - Eligible combined requests feed the BCPack decoder from a bounded
      64 KiB zlib output buffer. Large file inputs also use bounded reads.
      The packed-texture and geometry paths remain available for matching
      requests. The stream and whole declared file range are checked before
      success. Queue admission charges both chunks and any scatter output.
      Geometry probes for those requests now hash the archive in bounded
      chunks. After a miss, the normal bounded decoder can still run. After
      a hit, the probe buffer has already retired before package output is
      allocated. Admission reserves the maximum of these phases.
      DirectStorage also records exact packed texture misses against the
      immutable open file. Later requests skip hashing that range again.
      Large repeat zlib/BCPack and scattered zlib misses can select the
      existing bounded streaming decode at enqueue. The cache is capped at
      64 misses per file and 2,048 across files. Read failures and refused
      package admissions never count as misses.
      Existing fixtures now cover file and memory variants. Validation is pending.
    - Original-archive fallback now recovers only the requested decoded range
      using bounded file and inflate chunks. BCPack maintains its block
      history for the full stream while packing only overlapping blocks.
      The previous serialized recovery admission bound remains in place.
      Validation is pending.
    - Once a scattered destination requires staging, a changed page-list
      retry reuses its completed bytes and source proof. The request keeps one
      reserved payload through those retries and still publishes each new
      physical write. Unbuffered file reads use aligned interiors directly and
      bounce only the partial ends when address and file alignment agree.
      Bounce buffers now belong to the request and retire after file input.
      The reservation includes their worst-case aligned capacity and covers
      the overlap between decoded destination scratch and input buffers on a
      packed-cache fallback. Archive recovery accounts for alignment scratch
      and releases temporary codec state on return.
      Validation is pending.
    - Combined file-backed zlib/BCPack requests now read zlib input larger
      than 256 KiB in bounded chunks. The first-phase admission includes one
      input chunk plus the intermediate, and the BCPack phase starts after the
      chunk is dropped. The whole declared input still must be readable before
      any bytes reach the title destination. Regression code covers multi-chunk
      output, overflow, and truncated input after the member. It is unrun.
      Large zlib-only requests also use those chunks when a page destination
      requires staging and the packed index cannot match its shape. Continuous
      destinations still write in place after the complete input is readable.
      The paths share one peak reservation, and the Direct I/O chunk buffer
      matches the file alignment so its extra scratch is limited to end sectors.
    - Workers now release excess reservation after the input phase ends, and
      release decoder input and scratch once a scattered destination has
      completed output. Only that output remains charged through mapping
      retries. The release wakes another worker without retiring the request
      or changing fence/status order. Streaming logs report bytes released
      early. Validation is pending.
    - Enqueued reads now retain their computed staging charge, so worker
      retries and concurrent lane scans reuse the original admission result.
      Storage submit wakes one worker, and a worker that finds more runnable
      reads wakes the next. This preserves parallel decoding while avoiding a
      full worker-pool wakeup on each submit or released reservation. A submit
      also wakes blocked enqueuers when it can retire notification-only work
      without a decoder completion. Validation is pending.
    - Queue close now drops discarded source owners and notifications outside
      the scheduler lock before waiting for active reads. Submitted batches
      reuse their bounded command storage, and empty submits skip scanning
      other queues for priority. Validation is pending.
    - Storage completion captures only scheduler counters under the queue
      lock. Physical backing diagnostics and log output run after releasing
      it, so an interval report no longer blocks admission and retirement.
      Changing the staging limit also wakes workers waiting for capacity.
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
    - Cancellation implementation written, validation deferred: the scheduler
      lock establishes the cutoff; matching unsubmitted/waiting reads are
      removed, running reads keep their ownership and complete normally, and
      status notifications retain their ordering without a cancellation error.
      The 0x38 slot now calls this implementation. Contract reference: Microsoft's public
      [IDStorageQueueX cancellation documentation](https://learn.microsoft.com/en-us/gaming/gdk/docs/reference/system/dstorage/interfaces/idstoragequeuex/methods/idstoragequeuex_cancelrequestswithtag).
    - Additional implementation written, validation deferred: fence signals
      (0x28), duplicate error-event handles (0x48), error records (0x50) and
      base queue information (0x58) now have method bodies. Ordered retirement
      bounds completed-but-not-retired metadata by queue capacity. Decode
      reservations retire when workers finish; status failure history retains
      one first error rather than an unbounded per-read map. Fences remain owned
      through GPU-queue wake-up outside the storage lock. Query copies the public
      base description, excluding the extra creation word, and reflects the
      configured submission policy. References and limits are documented in
      `docs/streaming-memory.md`. No final tests or title regression runs have run.
      Deferred GPU queue waits now retain the fence they inspect, rather than
      keeping an unowned raw fence address. Deferred signals retain it through
      both held-queue and GPU-flight retirement, including transfer between them.
      That ownership code is also awaiting
      the final validation batch; it does not allocate duplicate payload backing.
      File requests retain their source object until completion, cancellation,
      or close. Managed private memory sources keep their allocation owner
      through the same lifetime. The runtime stores the path on its live file
      object and copies error details before releasing the source. It no longer
      retains a separate history of every opened path.
    - An enqueued status enters the pending state only after the queue
      accepts it. A scheduler that cannot start any worker fails queue
      creation instead of accepting requests it could never retire.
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
  - The capture and comparison code is written. It uses frame intervals
    bracketed by foreground samples, checks build and settings metadata,
    and compares RAM, DXGI and streaming readiness by category. The final
    validation batch still needs matching logs from both runtimes.
    The launcher can select the candidate paths together with local texture
    and geometry packages for a single run. Benchmark mode disables both
    bundled frame generators, including FSR.
    The preserved earlier runtime lacks the raw frame-interval marker. Use
    the instrumented runtime in its default configuration as the control for
    a native-profile comparison. The capture script can select a unique log
    from the target process start time and use the launcher settings by
    default. An ambiguous log selection requires the exact log path.
    The native candidate profile enables compiled refresh planning, disjoint
    ranges and the direct upload paths together. Explicit launcher extras can
    switch individual paths off. Benchmark reports include their configured
    values, as well as the selected asset backing and streaming switches.
    DirectStorage comparisons now normalize reconstruction waits and I/O,
    restored and replaced bytes, and direct package reads by observed time.
    Rates use only whole intervals bracketed by foreground sampling, with
    per-metric coverage reported separately.
    The report now also measures avoided packed and geometry probes, avoided
    archive reads and combined decodes, and intermediate capacity avoided by
    the streaming decoder. These rates describe avoided work or temporary
    capacity. Actual process memory is captured separately. A synthetic
    foreground interval check passed, and the parser read 36 storage intervals
    from an earlier gameplay log. The new build still needs a capture.
    Live deferred physical recipes report texture and geometry backing
    separately, counted once per physical page regardless of aliases.
    Earlier logs supply only the combined gauge. These are uncommitted source
    bytes with an active recipe; actual RAM and VRAM still come from the
    process and DXGI samples.
  - Benchmark mode emits split ownership gauges for Windows mirrors,
    device and mapped buffer copies, texture resources and heap holes,
    upload staging, and alias scratch. The report keeps these separate
    from physical title sections and DXGI residency. It compares foreground
    peaks and, when the capture has enough samples per window, the change
    from the median in the first fifth to the median in the final fifth
    of captures at least 60 seconds long. Live captures can run up to
    30 minutes. Gauge categories can overlap and are not summed.
    The comparison also pairs foreground medians in five equal elapsed-time
    windows for each memory category. It includes the sample count on both
    sides and leaves undersampled deltas empty. Compare these windows on
    the same driving route to see when a reduction persists or disappears.
  - Captures now report title image identity, console profile, the resolution
    prepared by the image patch, and the upscaler that successfully prepared.
    Comparisons reject title or presentation mismatches when both runtimes
    report them. Texture and geometry index fingerprints document the
    asset-package input, with `-RequireAssetMatch` for comparisons holding it
    constant. Older logs disclose missing evidence in the comparison report.
    These are index fingerprints, with payload verification handled separately.
    A release submission benchmark passed all 17 selected correctness groups.
    Batching reduced synthetic p95 from 203.0 to 153.8 microseconds with no
    writes, and from 239.8 to 201.3 microseconds with sparse writes. The dense
    workload rose from 449.5 to 482.6 microseconds. These measurements cover
    CPU preparation for 2,048 ranges, not rendered frame time.
- [ ] Establish RAM/VRAM reductions with category accounting and long-session
  stability; no avoidable dual Xbox/PC resource representation remains in
  the converted paths.
- [ ] Build a runnable local package with source, runtime dependencies and
  preserved settings; leave commits ready for review without merging/publishing
  unless separately authorized.
  - The packager's `-LocalCandidate` mode now copies the working-tree sources
    into a separate package and compiles that copy. It includes new source files
    from the project directories and labels the base commit separately from the
    packaged hashes. Existing builds and launcher settings stay in place.
    Adding `-ValidateCandidate` runs the Rust workspace and Python fixture
    suites against that same source snapshot before the optimized build.
    Rust test binaries run their fixtures serially. Either suite can fail
    the candidate without replacing an earlier release. The local package
    still needs the matched gameplay captures for frame-time and memory
    acceptance.
    The combined workspace first compiled and reached execution on the
    2026-12-02 14:08 local candidate. That snapshot had seven GPU unit
    failures, one replay failure, one DirectStorage fixture failure and one
    repository policy failure due to `host.rs` exceeding its source-size cap.
    The shader suite passed 294 tests and skipped four existing cases.
    The working tree repairs descriptor queue publication ordering and the
    replay filter, and updates fixtures for guarded sources, asynchronous
    pipeline persistence and scatter replay. The existing host refresh tests
    now live in their own module within the size cap. The follow-up workspace
    run passed replay, all 217 HLE tests, all 294 shader tests and the six
    repository policy tests. Its only failure was a fixture trying to modify
    an immutable DDS handle. The corrected short-read injection then passed
    the full GPU unit suite with 703 passed, 45 ignored and zero failures. The
    six Python fixtures passed in the workspace run. Candidate gameplay and
    performance measurements remain open.
    Local candidate `OceanDrive-native-1202-142759` built with the optimized
    profile. Packaging checked 387 ZIP entries and bundled the signed
    Streamline and Agility runtimes. The packaged CLI responds to `--help`.
    The baseline was preserved and the candidate was kept local. The vehicle
    texture package stays separate from the source and release archive.
    Candidate `OceanDrive-native-1202-144751` adds the mapped texture indexes
    and launcher geometry capture. Its optimized build, 389 ZIP entries and
    packaged CLI were checked locally. The earlier full texture run reached
    339,046 converted assets at store 42 of 57 with zero decode errors and
    2,397 unsupported entries. It was suspended when C: reached approximately
    12 GB free. The same retained process was resumed after C: reported
    approximately 243 GiB free. That run has now completed all 57 stores:
    354,214 converted and verified textures, 2,901 unsupported, zero decode
    errors. Its output occupies approximately 139 GiB. This proves conversion,
    not lower gameplay memory or higher FPS. A new title capture is still
    needed for the geometry corpus.
    The next combined validation batch reached workspace execution after
    compile fixes in the native bridge table, geometry capture callback and
    mapped geometry index iterator. The GPU suite passed 704 tests with 45
    ignored. The HLE suite passed 217 with three ignored. The CLI fixture
    exposed a four-mip case whose synthetic archive header declared three
    mips. The fixture now declares all four. The resulting source snapshot
    passed that focused fixture rerun.
    All 294 shader cases and six repository policy tests passed. Two
    doctest targets lost their build files when a different candidate used
    the same build directory. Future candidate validation uses one build
    directory per snapshot. The two doctest targets completed on rerun.
    The compiled CLI published the `native-r20-7` image with all three
    graphics patch groups selected for the installed Series build. This
    verifies offline image preparation. Runtime bridge execution and matched
    gameplay measurements remain open.
    Candidate `OceanDrive-native-1202-1796223731033` built with the optimized
    profile and passed the 392-entry ZIP check. Its packaged runner prepared
    the same installed image with 60 bridge addresses without executing it.
    The previous comparison build remains available. The package stays local.
    The user's first launch of that candidate prepared 4,565 of 4,568
    pipelines and reported three unavailable. The Series S run then began
    rendering with 60 native bridge addresses configured, DLSS Balanced,
    frame generation off, and the configured 40 FPS cap. Its startup windows
    were near 25 ms. This establishes basic launch and rendering. The run
    has texture and geometry packages disabled and has no matched driving
    capture. The offline submission benchmark remains paused at user request.
    The same run then recovered from a 21.3-second frame during the first
    heavy loading transition. Nearby telemetry showed remap acquisition
    waits up to 479 ms and 36–43 ms per frame of card-copy preparation
    after the stall. The sampled log span around the long frame contained
    3,431 individual card-buffer allocation messages. Per-allocation logging
    is now debug-level in the checkout, while aggregate card memory counters
    remain available. This edit is unbuilt. The timing identifies work to
    investigate, without assigning the stall to a single cause.
    Near the end of the same run, the render queue reported 7–15% busy and
    almost no submitting-thread wait for the GPU. The thread recorded
    141–159 ms per frame in copy/fill steps and 45–57 ms preparing card
    copies, while local usage was about 9.0–9.2 GB against a 15.2 GB budget.
    The current root-buffer source now indexes plans before dropping the
    mapping lease around GPU buffer allocation and shared-view import.
    Overlapping remaps retire the in-progress plan before publication.
    This addresses one lock-hold path. A live run must measure its effect.
    All six root-page correctness checks passed after the lease changes,
    including scattered GPU reads, shared physical aliases and cached-hole
    invalidation after commitment or freeing a reservation.
    Card-copy preparation now indexes buffer identities when merging picked
    ranges and detecting copies already present in the dirty list. The initial
    hash pass retains identities instead of another buffer owner, and an empty
    upload plan skips upload-pass initialization. Benchmark logging separates
    collection, hash setup, payload preparation and command recording. The GPU
    crate compiles with these changes. Live savings are still unmeasured.
    The existing picked-range checks passed two cases and the upload suite
    passed six correctness cases, including GPU byte preservation, bounded
    layouts and native scatter equivalence. Its two benchmarks were skipped.
    Local candidate `OceanDrive-mapping-fixes-1796225438759` packages these
    changes, the root-buffer lease changes and ordinary scatter grouping.
    Its optimized build and 392-entry ZIP check passed. The packaged CLI
    starts, and the launcher, Streamline and Agility runtime files are present.
    The earlier comparison build is preserved. Gameplay acceptance remains open.

## Starting priority

The user's mapping-fixes gameplay run regressed to approximately 9 FPS.
The log `ocean-drive-20261202-163617.log` contains large frame spikes and
GPU queue gaps. In its final window, aggregate translation-worker wall time
was 523 ms per rendered frame, the title waited 192 ms at presents, and
submission preparation took 31 ms. Mapping acquisition and title copies
were small in that window. Concurrent and nested timings cannot be summed
into frame time or treated as proof of a particular cause. Acceptance remains
open. New opt-in command playback timing (`--translate-timing`) accumulates
per-opcode counts, wall time and maximum duration locally per chunk; the
existing stall capture additionally measures chunk CPU time. Seven existing
thin-recording correctness tests pass. This is attribution, not an FPS fix.
The offline submission benchmark remains paused.
Local build `OceanDrive-playback-diagnostics-20261202` compiled with the dist
profile; its CLI starts and both launch/runtime binaries plus Streamline and
Agility are present. Its default CPU compilation target differs from packaged
x86-64-v3 builds, so use it for attribution rather than an FPS comparison.
No gameplay launch or new performance result has been established.

Fix the measured materialization/mapping stalls and memory pressure, trace
write producers, then develop offline conversion/direct loading for an asset
class. Expand binary command rewriting together with its resource representation.

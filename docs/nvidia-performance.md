# NVIDIA memory and descriptor performance changes

This change is based on the memory-only baseline `06e94b3`. Shared CPU-visible backing, tracked remaps, dirty texture uploads and paged root buffers remain in place.

## GPU-read-only memory

Adapted from [VIctory-NVIDIA's measured read-only range clipping](https://github.com/trustno1-coder/VIctory-NVIDIA/blob/main/docs/findings.md#clipping-gpu-read-only-sub-ranges-from-shader-uav-writes-2026-11-28).

A large unordered-access view can cover both GPU-read-only constants and GPU-writable data. Treating the whole view as a shader-write destination makes unrelated constant reads wait for those submissions and creates unnecessary copy-back work. The port now records the title's GPU protections and declares shader writes only for writable sub-ranges. Explicit copy destinations still use the full requested range.

Classification follows allocation and protection events, including the placeholder-replacement path. Writable changes clear old classifications. Freeing a complete reservation clears its interior read-only ranges before address reuse. CPU page permissions, shared backing and mapping leases continue to use their existing mechanisms. No per-draw verification pass is added.

`VICTORY_GPU_RO_SKIP=0` disables clipping for a direct runtime comparison. The log reports `shader write declarations exclude GPU-read-only memory` and `mib_per_frame`; this counts declarations avoided, including repeated declarations, not physical RAM or VRAM freed.

## Descriptor lookups

Adapted from [Capt-Speed's VIctory-NVIDIA PR #666](https://github.com/trustno1-coder/VIctory-NVIDIA/pull/666): placed-view shapes have a separate lock, descriptor and shape indexes use a non-cryptographic hash map, and resource release avoids taking the exclusive descriptor lock when that resource has no entries. Descriptor generations and ownership rules remain unchanged.

## Launcher behavior

The synthetic GPU keep-awake workload is off in the normal launch settings, following the tested configuration paired with [PR #548](https://github.com/trustno1-coder/VIctory-NVIDIA/pull/548) in the upstream findings. Its individual FPS contribution was not isolated in that experiment. Allocation counting already runs only in diagnostics builds here, so that restriction needs no new patch.

Our launcher already runs pipeline warm-up independently of frame generation and does not erase the pipeline discovery list when shader translations change. Those behaviors are preserved. These changes do not alter translated shaders or invalidate the pipeline ABI.

Upstream measurements are not measurements of this build. Actual FPS changes need the same scene and settings on the user's hardware.

## Submission preparation and precomputation audit

Large refresh batches now discard ranges proven current by the write journal
before worker scheduling, using nonblocking journal/metadata reads. Unknown or
GPU-written ranges keep their ordered update path. This extends the early
filter beyond the old 256-range ceiling. It does not remove write/remap tracking.

Descriptor scans reuse per-worker page/changed-index/bitmask scratch storage.
The frame/configuration policy is calculated once per heap scan, while slot
stamps remain live atomics. Dirty-page comparison remains necessary for raw
CPU stores whose precise record offsets are unavailable. No global dirty-page
scan was added. The existing AVX2 comparison reads only tracked changed spans.

The large-batch early filter is opt-in (`VICTORY_REFRESH_PREFILTER_LARGE=1`):
the offline mixed-write case regressed, so the established parallel path stays
the default. Small-batch filtering remains enabled as before.

Submission upload layout metadata is shared by immutable Arc plans and retained
in a four-entry per-thread cache. Both the ordered range lists and upload part
limit identify a layout. At most 4096 buffers/ranges per entry are retained;
one-off larger plans remain uncached. Actual payloads, addresses, memory
ownership, native command records and completion fences are rebuilt from the
current submission. Cache hit/build counts appear in the normal timing log.

Console texture-layout metadata is a pure descriptor calculation. A per-thread
64-entry cache now returns immutable Arc layouts, including negative results.
The full ResourceDesc is the key; mapping/content changes do not change layout.
Render-XOR specialization clones the plane before mutating it.

| Work | Current treatment | Further opportunity or constraint |
| --- | --- | --- |
| Shader translation | Existing content-keyed disk cache | Translate newly discovered shader containers ahead of play; changed translator options require new entries. |
| Native pipeline compilation | Existing library, startup object reuse and recorded-pipeline warm mode | Warm recorded full pipeline signatures; previously unseen render states still require new pipelines. |
| Cache persistence | Bounded background writer | No compilation-worker disk flush; serialization may still contend inside the driver. |
| Closed command-list dependencies | Existing RefreshPlan compiled at close | Reused on submission; dynamic writes invalidate affected read proofs. |
| Upload offsets/copy geometry | New bounded immutable layout cache | Live hit counts determine usefulness; changing range shapes miss by design. |
| Console mip/plane/swizzle geometry | New immutable descriptor-keyed cache | Layout metadata is reusable across textures with the same descriptor. |
| Descriptor frame policy/scratch | Hoisted/reused in this change | Exact producer-side record-write tracking could reduce remaining comparisons; raw CPU stores currently only identify dirty subpages. |
| Descriptor contents | Existing generation-keyed host descriptors | Future bytes cannot be precomputed; resource release, remaps and dynamic writes must remain visible. |
| Texture detiling/uploads | Existing staged dirty textures and upload-ahead path | Offline conversion needs a stable asset-to-layout index; preloading every texture would exceed RAM/VRAM. |
| GPU-written buffer contents | Explicit ordered transfer/landing paths | Values are produced during play and cannot be baked into cached payloads. |
| Submission splitting/scatter | Existing native scatter batches and reusable scratch | Geometry can be cached, but current addresses and fence ownership must be supplied each submission. |
| Streamline bookkeeping | Existing swap-chain proxy enabled by default for DLSS without FG | Ensures presents reach Streamline; VICTORY_STREAMLINE_PRESENT=0 opts out. FG keeps its own swap-chain path. |

Offline correctness and microbenchmarks are not game FPS measurements. Compare
the same route, settings, warm-cache state and foreground intervals after restart.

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

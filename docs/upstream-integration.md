# Upstream integration, December 1, 2026

This batch preserves the shared-buffer, dirty-subresource and paged-root work already in Ocean Drive. These are source integrations, not measured FPS claims. Shader and pipeline cache fingerprints change automatically with translator and binding changes.

## Included

- [x] Per-pipeline completion wakeups: pipeline workers wake only threads waiting for that pipeline. The shared frame wait budget is unchanged. Adapted from [Foxhound effe3e3](https://github.com/readmet3xt-lab/foxhound/commit/effe3e380b100bbddf49beafafa7c345ea6ae21f).
- [x] 64 KiB reads in the fallback buffer comparison path, preserving page-level dirty runs, unmapped-hole handling and upload counters. Based on [VIvidia acf392a](https://github.com/RedLightDOWN/VIvidia/commit/acf392afee0077fb5491cc8c76e7e473eefcd954).
- [x] Dynamic descriptor-table/heap buffer addresses and the Wave32 mask availability correction. Adapted from [VIvidia 4da6396](https://github.com/RedLightDOWN/VIvidia/commit/4da63965a8ddda5cc8de6efe73ebd6251ec4ad08), including descriptor replacement/clear paths and our compiled root-binding plan.
- [x] Per-draw sample-mask support for complementary object-detail fades, separate masked pixel translations and pipeline twins, and replay preservation of the masked variant. Adapted from [Miranda 0938dd9](https://github.com/OBERON-gg/miranda/commit/0938dd9b073a13b8c22f1bd1dbe460b01c290909) and [1fc6123](https://github.com/OBERON-gg/miranda/commit/1fc61231b1064111da76a773553a42a2dcdef1b0). Mask state resets with the command list. Existing Ocean Drive translation settings remain authoritative.
- [x] A persistent AMD driver-cache directory shared by warm-up and gameplay, honoring an existing `AMD_SHADER_DISK_CACHE_PATH`. Based on [Vesper](https://github.com/monte-alt/vesper/tree/6c09b001f3712da81c687b5157264312dfac1008).
- [x] Budgeted GPU-upload scratch placement, separate CPU/card pools, oldest-idle eviction and fallback after allocation failure or excessive allocation churn. Adapted from [mandy](https://github.com/ProjectLeonida/mandy/commit/9d231d373cc39eae98995e8591341385dc48b921). Automatic placement requires GPU-upload support and an initial local budget of at least 9 GiB. New allocations leave texture/mesh headroom; idle card scratch is released under VRAM pressure.
- [x] Optional DXGI local working-set reservation, updated during the existing memory sweep. Based on [ReVIctory 30f351d](https://github.com/ReTerryDavis/ReVIctory/commit/30f351de58f5922bde62506d169b1ce16e09886e). Reservation does not allocate memory, increase the reported budget, or guarantee an FPS gain.
- [x] Vertex/index lookup preparation reuses Ocean Drive's existing mutation-aware range hints. Refresh, remap and GPU-write tracking remain active. This applies the draw-preparation reuse idea without introducing a second, potentially stale refresh cache.
- [x] Unique-copy accounting and oldest-idle reclamation for loose buffer aliases. Optional `VICTORY_WINDOW_BUDGET_MB` bounds retained idle windows; buffers held by lists or descriptors remain alive.
- [x] Driver compiler diagnostics also cover pipelines made without the pipeline library. Optional AMD-only compile serialization provides a diagnostic mode without catching access violations or pretending a failed pipeline rendered correctly.
- [x] Stage-contiguous FFT twiddles, precomputed reversal pairs and AVX2/FMA FFT/convolution arithmetic adapted from [ReVIctory 3e5cb1d](https://github.com/ReTerryDavis/ReVIctory/commit/3e5cb1d). Ocean Drive's unscaled inverse and existing gain normalization are preserved; unsupported CPUs retain scalar arithmetic.

## Controls

| Variable | Behavior |
| --- | --- |
| `VICTORY_SCRATCH_CARD=0/1` | Override automatic GPU-upload scratch selection. Hardware support and memory admission still apply. |
| `VICTORY_SCRATCH_CARD_SPARE_MB` | Maximum idle GPU scratch pool; default is budget/16, between 256 MiB and 1 GiB. |
| `VICTORY_SCRATCH_SPARE_MB` | Maximum idle CPU scratch pool. |
| `VICTORY_WINDOW_BUDGET_MB` | Optional retention target for loose copies; never frees in-flight copies. |
| `VICTORY_VRAM_RESERVE=0` | Disable the DXGI reservation request. |
| `VICTORY_AMD_COMPILER_SERIAL=1` | Serialize pipeline creation on AMD for driver-fault diagnosis; off by default. |

## Audit exclusions and overlaps

- VIvidia's global Wave64 UAV scratch fallback hashes threadgroup IDs into a fixed buffer. That implementation can collide across groups or overlapping dispatches. It is not imported; the existing LDS/wave retry paths remain.
- AMD/ReVIctory's in-process compiler fault handler parks a faulting thread indefinitely and substitutes a refused pipeline. It can retain driver or application locks; it is not imported. Existing subprocess warm-up isolation remains available.
- ReVIctory's broad preparation memo assumes events that differ from Ocean Drive's shared/remapped buffer model. Range lookup reuse is included; skipping refresh under those stamps is not.
- Withdrawn CLEAN_STAMP/GUARD_REST settings from klbf-lab are not defaults. Hardware-RT stand-ins and OOM-prone native-RT defaults are not enabled.
- Older DexNom, RTX3050-4gb and VIctory-NVIDIA changes already represented by existing warm-up, optimized builds, sampler ordering, residency policies and launcher profiles are not counted again as new gains.
- Foxhound BCPack study utilities are research tooling, not a replacement decoder. No game assets or new binary tables are added.
- Kelvaroq uses a different runtime architecture; no compatible drop-in patch was established. Whiplash had no public source to integrate.

Validation results belong in progress/release notes. Game performance and AMD driver stability require actual hardware runs; compilation alone cannot establish them.

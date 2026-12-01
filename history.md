# Ocean Drive history

## Unreleased: bounded preparation metadata caches

Reuse upload copy-layout plans in a bounded four-entry per-thread cache, and
console mip/swizzle layouts in a 64-entry per-thread cache. Cache metadata only;
payload bytes, live addresses and GPU completion ownership remain current.
Descriptor scans reuse worker scratch storage and hoist immutable frame policy.

The large-refresh early filter is available as VICTORY_REFRESH_PREFILTER_LARGE=1,
but stays off by default because mixed-write offline workloads regressed. The
existing parallel refresh path and all memory improvements remain enabled.

DLSS without frame generation now uses the existing Streamline presentation
proxy by default, addressing missing presentation bookkeeping notifications.
VICTORY_STREAMLINE_PRESENT=0 opts out; frame generation keeps its own proxy.

The preparation/cache audit is in docs/nvidia-performance.md. Targeted byte,
alias, remap, descriptor and cache tests passed. Synthetic upload layout
planning measured 8.30 to 0.96 microseconds; console layout calculation measured
0.167 to 0.047 microseconds on this PC. These are metadata microbenchmarks, not
a measured game FPS gain.

## Unreleased: Windows adaptations of VIctory-xmem performance work

Pipeline wait budgets advance monotonically: an older recording thread cannot
reset a newer frame's budget. Pipeline cache stores and saves now use a bounded
background queue, returning newly compiled pipelines without waiting for cache
serialization. Queue saturation drops cache entries rather than delaying draws.
Normal saves are limited to once a minute; unchanged list files are not rewritten.

Under VRAM pressure, drain one sparse texture block at a time, with a configurable
128 MiB-per-second ceiling (`VICTORY_POOL_MOVE_MB`). Only blocks whose allocations
are entirely reconstructible from title memory qualify. Copy destinations are
marked before recording obtains their host texture. Old copies retain their
existing GPU/list/slot lifetimes, and replacements become visible after upload.
Every descriptor heap receives relocation events through its own journal cursor.
`VICTORY_POOL_MOVE=0` disables relocation. Previous memory changes remain enabled.

Imported the optional dominated raw-SRV-load optimizer from VIctory-xmem commit
fd19a20614b5e080b4bf6211ac5b7ebda682afc9. The normal optimization mask remains 63;
191 adds the experimental pass and uses distinct shader cache keys. It is not
enabled by default without image and GPU-time comparisons. Cache scheduling and
relocation adapt ideas from lobomfz/VIctory-xmem and crbns/victory-tapin.

The Linux/RADV title-memory page mover and its BAR readback path are not imported:
this Windows build does not migrate title pages into that custom GPU-memory
backend. Shared title buffers use system-memory storage, and GPU-only copies
already have explicit readback paths. No gameplay FPS gain is established by
the offline checks.

## Unreleased: VRAM-aware idle memory reclamation

Publish VRAM pressure from the existing memory sweep, entering at 90% of the
Windows budget and clearing below 85%. Retire idle upload/snapshot caches under
that pressure even when system RAM has room. Limit idle submission upload
storage to 256 MiB normally and 128 MiB under pressure. Reclaim empty texture
blocks and pack new allocations into fuller blocks while pressure persists;
keep existing live allocations and completion/quarantine rules.

Under physical VRAM pressure, idle-texture eviction now counts resident bytes
without crediting fragmented holes as released memory. A captured-budget
regression case previously retained idle textures for ten minutes and now
selects the existing five-second reclaim policy. Descriptor/list ownership and
GPU retirement requirements still govern release.

The stall capture now distinguishes title copies, moves, mapping acquisition
and upload fills, and records upload-cache and texture-pool counters. These
changes do not establish a measured gameplay FPS improvement.

## Unreleased: durable live captures

Read active launcher logs with compatible file sharing. Flush each external
sample to disk during capture and preserve capture metadata before analysis.
Reports can be rebuilt from those saved samples after a finalization failure.

## Unreleased: shared-read dependency scaling

Merge shared-buffer read ranges once per command list instead of repeatedly
sorting the growing union for each buffer. Preserve the dependency union at
every list boundary. Add an offline growth benchmark and opt-in timing for
the previously unmeasured cut planning, full host submit and post-send stages.
Synthetic timing improvements do not establish gameplay FPS gains.

## Unreleased: live stall benchmark

Add opt-in elapsed/thread-CPU timings across submission, presentation and frame
statistics. A live capture correlates them with game focus, CPU threads, GPU
activity, VRAM, available RAM and paging. Normal play leaves the additional
accounting off. The memory-enabled build retains shared backing, dirty texture
uploads, remap tracking and paged root buffers.

## Unreleased: submission preparation

Reuse the resource-range plan gathered for background write-watch queries;
only append reads from the generated prelude. Refresh workers now batch
journal lookups by default instead of taking a shared journal lock for each
unchanged range. Existing write, remap and GPU dependency tracking is retained.
These CPU-path changes do not establish a measured gameplay FPS improvement.

An offline submission suite checks resource writes, aliases, remaps, holes,
lifetimes and queue ordering, then measures production CPU preparation against
an independent byte oracle. See [benchmark usage and limits](docs/submission-benchmark.md).

## Unreleased: NVIDIA memory dependencies

Shader write declarations now honor GPU-read-only sub-ranges, including
placeholder replacements, protection changes and whole-reservation frees.
Descriptor shapes use a separate lock and faster lookup maps. The launcher
no longer enables synthetic GPU keep-awake work. Existing shared-memory work,
controls, frame generation settings and pipeline discovery caches are retained.
See [implementation notes and upstream credits](docs/nvidia-performance.md).

## Ocean Drive 0.1.1

Integrated Foxhound v0.8.2 (7281175): NVIDIA float lowering, water tile lighting, terrain UAV backing, particle shader translation, batched card comparisons and guards, split submissions, deferred slot writes, texture-pool packing, DLSS override handling, ocean height read-back, Sony HID controllers, keep-awake support and Wine pipeline-library initialization.

The release bundles the signed Microsoft Direct3D 12 Agility runtime in `D3D12/` for supported Windows 10 systems. Existing NVIDIA defaults, controls, branding, credits and the external cache/save locations are retained. Shader translations refresh once because the translator changed.

Frame Generation now also offers AMD FSR 3 and an external Lossless Scaling setup. FSR needs AMD's signed `amd_fidelityfx_loader_dx12.dll` and `amd_fidelityfx_framegeneration_dx12.dll` (FidelityFX SDK 2.3.0 or 2.4.0) in `fidelityfx/` beside `victory.exe`; those optional AMD files and the separate Lossless Scaling application are not bundled. DLSS still uses the bundled Streamline runtime.

Upstream performance measurements are not measurements of this integrated build. RX 9070 XT driver-compiler crashes remain under investigation; this release does not claim to fix them.

## Ocean Drive 0.1.2

Previously used pipelines are now materialized on the game's own device before title execution and kept for reuse by normal pipeline creation. The loading window reports preparation progress. Static samplers retain their correct in-process state; the cross-process library bypass is unchanged. A first visit can still discover pipelines that no earlier session recorded.

Driver warm-up now prioritizes previously used pipelines, marks only successful creations complete, identifies adapter/runtime/backend changes, and excludes device initialization from timing. New slow-pipeline classifications use slow-pipelines-v2.txt so initialization-contaminated older timings are not reused. Cache and game files remain outside the release.

## Ocean Drive 0.1.3

A Play-first launcher dashboard separates Graphics & system, Files and Updates,
with a persistent Play button, display scaling, saved settings, controls, credits
and SpaYco's X link. The updater uses a configurable HTTPS feed, checks archive
and file hashes, and backs up installed files before replacement. It checks in
background; downloading and installing require the player's action and a closed
game. The official feed must be published before automatic updates are available.
See [publishing updates](docs/launcher-updates.md) for the feed generator and
hosting options. Runtime rendering and performance defaults are unchanged.

## Ocean Drive 0.1.4

The launcher now checks the self-hosted Ocean Drive update feed by default:
https://vps-3a0340d4.vps.ovh.ca/updates/stable.json

Source and releases are available at
https://vps-3a0340d4.vps.ovh.ca/SpaYco/OceanDrive .
This release changes the default hosting address; game rendering, controls and
performance settings are unchanged.

## Ocean Drive 0.1.5

Updates require a publisher signature. If the update host cannot be reached,
the launcher offers a domain replacement dialog. Upload logs sends a selected
diagnostic report with the player's consent to private storage capped at 10 GB.

Official releases include source and required runtimes. Completed builds appear
on the website and in the launcher update feed. See
[release builds](deployment/builder/README.md).

# Ocean Drive (MayuzumiSayaka Fork — OceanDrive0.9.42-Sayaka4)

> **Modified fork notice (2026-12-15, GPL-3.0-or-later):** This repository is a modified fork of [SpaYco/OceanDrive](https://oceanport.site/SpaYco/OceanDrive) rebased on upstream `v0.9.42`. It keeps all upstream `0.9.42` improvements (XeSS / XeFG, Hardware VRS, SEH-guarded PSO compilation, dynamic mesh counts, sharded MMCSS Pro Audio XMA decoding, and its 3 shader fixes), removes the launcher intro jumpscare, carries forward the full DLSS 4.5 / Frame Generation / Ray Reconstruction / Reflex 2 and RT Ultra shadow / native-resolution shader upgrades, and ports stability and zero-shader-rebuild performance upgrades from `skuza-oss/vodka` (`v0.7.1`–`v0.7.4`). Ready-to-run Windows packages are published under [GitHub Releases](https://github.com/MayuzumiSayaka/OceanDrive-Sayaka/releases).

### What's new in `OceanDrive0.9.42-Sayaka4`

#### Streamed Memory Warm Pool & Off-Lock Decommits (`pager.rs`)
- **512 MiB Per-Order LIFO `WarmPool` + Off-Lock `VirtualFree` (`crates/victory-gpu/src/pager.rs`):** Retains recently freed streamed-memory blocks committed in a bounded per-order LIFO pool (up to 512 MiB normally, automatically stepping down to 128 MiB below 6 GiB commit headroom and 0 MiB below 3 GiB commit headroom or 2 GiB free RAM; configurable via `VICTORY_ARENA_KEEP`), eliminating synchronous `VirtualAlloc`/`VirtualFree` syscalls and OS page-zeroing faults under the pager lock during open-world traversal. Evictions and shrinking-block trims decommit off-lock with `DecommitGuard` + `ArenaPublication` lifecycle safety and transparent buddy-reclaim retries, cutting streaming churn overhead by ~40× in benchmarks.

### Included from `OceanDrive0.9.42-Sayaka3`

#### Zero-Shader-Rebuild Performance Upgrades Ported from `skuza-oss/vodka` (`v0.7.4`)
- **Dynamic LPT & 4-Way Lighting/Phase 11 Subrender Scheduler (`apps/victory/src/subrender.rs`, `replay.rs`):** Adds ready-aware Longest-Processing-Time subrender scheduling with 4-way Lighting & Phase 11 parallel splits, `ABOVE_NORMAL` critical-path thread priority boost (leaving OS audio/present/submit preemptive), a 4,096-slot `track_cell` cache, CET-safe `E9` jump stubs, fail-closed retail byte-signature verification, and a fast `victory_replay_dirty_thunk` path for dirty-flag setters.
- **Lock-Free View & Radix Guard Hot Paths (`titleviews.rs`, `watch.rs`, `safecopy.rs`, `descriptor.rs`):** Replaces `VIEWS` mutex contention with a lock-free `ShownCache` seqlock + `SectionIndex` + `RwLock`, replaces `watch.rs` `Guards` `BTreeSet` scans with an O(1) 3-level `PageBits` radix bitset (zero heap allocation on clean ranges), elides `safecopy::Step` TLS writes in release builds, and adds a yielding spin budget to `descriptor::read_record`.
- **Scoped Buffer Barriers, Sharded Heaps & RT/BVH Hot Paths (`barriers.rs`, `host.rs`, `heaps.rs`, `bvh.rs`, `rt.rs`):** Replaces legacy null UAV barriers in `HostList::card_constants_at` with scoped D3D12 Enhanced Buffer Barriers (`card_copy_before` / `card_copy_after`), shards placed-buffer `POOLS` per heap kind (`[Mutex<Pool>; 4]`), adds TLS scratch + VEH-guarded in-place reads to `bvh::read` / `packed_indices`, and optimizes `rt::live()` (single-pass COM pointer dedup before `AddRef`) and `rt::heap_structures()` (single-lock `SLOTS_EPOCH` snapshot + inline 32-entry `Titles`).
- **Precomputed AVX2+FMA XMA2 Audio Decoder (`victory-formats/src/xma.rs`):** Replaces per-sample `sin_cos()` and heap allocations with precomputed twiddle tables, fast VLC lookup, stack buffers, and bit-exact AVX2+FMA FFT/window kernels (`VICTORY_XMA_SIMD=0` opt-out).
- **DirectStorage Parallel RPF Reads & Windows EcoQoS Opt-Out (`dstorage.rs`, `runtime.rs`):** Reopens independent per-worker OS file handles via `ReOpenFile` so concurrent RPF `seek_read` calls no longer serialize on Windows' kernel `FILE_OBJECT` lock, raises staging headroom to 64 MiB (14+ GiB RAM) / 96 MiB (20+ GiB RAM), and opts out of Windows 11 EcoQoS execution-speed throttling by default (`VICTORY_DISABLE_ECOQOS=0` opt-out) with independent fallback for older Windows 10.

### Included from `OceanDrive0.9.42-Sayaka2`

#### Rebase on Ocean Drive `0.9.42` & Launcher Cleanup
- **Upstream `0.9.42` kept intact:** Retains Intel XeSS / XeFG, Hardware VRS, SEH-guarded PSO creation, dynamic mesh count lowering (`MeshCountPlan`), sharded multi-threaded MMCSS Pro Audio XMA decoding, the Experiments settings tab, and upstream `0.9.42`'s 3 shader fixes (`43fc2af1` `NonUniformResourceIndex`, `4e816e1e` Wave32 cross-wave shadow reductions, and `c0782359` local shadow packing).
- **Launcher jumpscare removed:** Removes the random 1-in-10 intro splash jumpscare in `launcher/IntroSplash.cs` so the normal synthwave splash plays every time, and whitelists RR / Frame Warp / native DLAA overrides in `launcher/Launcher.cs`.

#### Stability & GPU Fixes Ported from `skuza-oss/vodka` (`v0.7.1`–`v0.7.3`)
- **32-lane wave-pairing & particle/hang fixes (`pairs.rs`, `shader.rs`, `lower.rs`, `emit/mod.rs`):** Enables single-wave 64-lane group-memory pairing with per-lane barrier/order hazard checks and automatically routes shaders with divergent-loop group barriers or split returning LDS counter atomics to safe lane-pairing (preventing GPU hangs and blinking/mismatched particle cards on 32-lane NVIDIA/RDNA GPUs).
- **D3D12 barrier deduplication & compute-queue layout fixes (`barriers.rs`):** Fixes `access_covers(a, ACCESS_COMMON)` so zero bitmasks cannot drop real `ACCESS_COMMON` global barriers, fixes `dedup_globals()` mutual-equivalence drops, and supports compute-queue layouts (`24..=29`) in `written_layout()` / `holds()`.
- **Descriptor staging race fixes (`descriptor/stage.rs`):** Uses monotonic `fetch_max` frame timestamps, stamps newly published views right before exposure (`mark_published`), and re-checks idle entry timestamps/keys under `kept.try_lock()` in `sweep()`.
- **Deferred background WDDM heap release (`heaps.rs`):** Offloads 128 MiB `ID3D12Heap` destruction onto a below-normal background reaper capped at 256 MiB pending, automatically falling back to immediate off-lock release whenever VRAM approaches budget.
- **SMT XMA audio heap safety (`audio.rs`, `#416`):** Pins active decoder packet ranges with `Arc<Block>` + `Input::pin()` so `ApuFree` and overlapping writes cannot cause use-after-free under multi-threaded sharded XMA decoding, allocates/zeroes off-lock, validates aligned notification words, and upgrades `Context` word access to `AtomicU32` `Acquire`/`AcqRel`.
- **Core-aware subrender workers (`subrender.rs`):** Scales default command-recording workers by logical core count (`(logical / 2).clamp(6, most)`) while keeping `VICTORY_SUBRENDER_WORKERS` overrides.
- **DXIL validator RAII (`validator.rs`, `#1711`):** Wraps COM interfaces and the loaded `dxil.dll` module in RAII guards and checks the `GetStatus` HRESULT.

#### DLSS 4.5, Frame Generation (MFG), Ray Reconstruction & Reflex 2
- **DLSS 4.5 Super Resolution & Native 1080p DLAA:** Uses NVIDIA's per-mode Transformer presets by default (**K** for DLAA / Ultra Quality / Quality / Balanced, **M** for Performance, **L** for Ultra Performance; `VICTORY_DLSS_PRESET` overrides all modes), preserves exact `1920x1080` native DLAA (`VICTORY_NATIVE_DLAA`), and retains upstream `0.9.42`'s `VICTORY_DLSS_REACTIVE`, `VICTORY_DLSS_AUTO_EXPOSURE`, and `VICTORY_DLSS_MIP_BIAS` controls.
- **Real DLSS 4.5 Ray Reconstruction (`rr.rs`, Preset F):** Replaces `0.9.42`'s status-only stub with the full NGX `nvngx_dlssd.dll` pipeline (`VICTORY_DLSS_RR` / `VICTORY_RR`), observes indirect compute dispatches for per-frame camera matrices (`WorldToViewMatrix` + `ViewToClipMatrix` gated as a pair) and specular reflection hit distances, uses an exposure-normalized HDR luminance bias mask for RR by default (`VICTORY_DLSS_BIAS_MASK=auto|fallback|title|off`) with alias-safe RAII reactive-mask transitions for opt-in SR (`VICTORY_DLSS_REACTIVE`), and fixes the `OCT24` sky-pixel check to inspect `.gba`.
- **DLSS Frame Generation / Multi-Frame Generation (Streamline 2.14):** Unifies Streamline and NGX project IDs and queries the hardware MFG ceiling on the present thread so **4×** unlocks immediately on RTX 50-series GPUs.
- **Reflex 2 Frame Warp (`warp.rs`, NGX Feature 15) & Reflex:** Snapshots each frame's consumed look pose at `frameheap_flip` (invalidated across menus/wheel/capture resets), allows up to **16 px** non-FG / **4 px** FG warp (`VICTORY_FRAME_WARP_MAX_PX`), binds real `MotionVectors`, reads the swapchain directly when formats match, uses 40 ms pacing + `+128 MiB` VRAM hysteresis, honors both `VICTORY_FRAME_WARP` and `VICTORY_REFLEX_WARP`, and emits Reflex `InputSample` (`Kind = 6`) markers.

#### Shadow & RT Ultra Fixes
- **RT Ultra runtime fixes:** Restores oversized BLAS slab leasing (`rt.rs`), preserves `ALLOW_COMPACTION` across dynamic BLAS updates until compacted (`rt.rs`), restores `DATA_VOLATILE` descriptor safety (`pipeline/host.rs`), unconditional RT & depth-twin barrier sync (`rt.rs`, `barriers.rs`), `Acquire`/`Release` `Twin::asked` (`resource.rs`), replaced pixel `quad_translated` (`pipeline.rs`), and the ScreenSpaceOnly linear shadow atlas pass (`opt.rs` / `shader.rs`).
- **RT Ultra local-light shadows:** Keeps our 6 rebuilt RT-Ultra local-light shadow compute shaders (`002e`, `07c9`, `0e64`, `96cc`, `b1eb`, `dbdb` + `shadow_history.hlsli`) so character, vehicle, and interior RT shadows render cleanly without smudging or missing casters.
- **Native-resolution shader upgrades (all 19 remaining sub-res passes):** Keeps all 19 upgraded native-resolution shadow, AO, and lighting replacement shaders in `shaders/replace/`, fixing the sky-edge depth=0 raytrace bug and the single-phase tile classification/penumbra bug across all 12 `OneOver{2,4,8}RPP` directional sun RT shadow shaders.

---

# Ocean Drive by SpaYco

Ocean Drive is a Windows launcher and VIctory compatibility runtime for an Xbox Series title. Bring your own game files; no game files, converted assets, saves or caches are included.

## Website and downloads

Browse the source at https://oceanport.site/ and download the complete Windows
package at https://oceanport.site/download . The main site includes a download
banner and release notes. Existing VPS-hostname links redirect to this domain.

Ocean Drive is also listed on [RecompLauncher](https://recomplauncher.com/) and
includes `recomplauncher.json` in release packages for launcher setup and save
detection.

## Run

Extract the entire release ZIP, keep its folders together, and start `OceanDrive.exe`. Choose your game folder on first launch, then press Play. The bundled `streamline/bin/x64` runtime is detected automatically on supported NVIDIA hardware.

The release defaults match SpaYco's current setup: **1080p, DLSS Balanced, Frame Generation on, fullscreen**, automatic VRAM and texture settings, ambient 0.8, the title's frame-rate target, normal priority and full logs. These are defaults, not performance guarantees. Use **Recommended settings** to review choices for your hardware. The adjacent **Credits** button lists contributors and licenses.

Requires Windows 10 (supported Agility SDK build) or Windows 11 x64, DirectX 12 / Shader Model 6.6, an AVX2-capable CPU, current graphics drivers and sufficient RAM/page file. DLSS requires compatible NVIDIA hardware; Frame Generation requires supported RTX hardware. The runtime is unsigned.

See [launcher/README.txt](launcher/README.txt) for controls, runtime options and troubleshooting. Settings and logs live in `%LOCALAPPDATA%\OceanDrive`; the engine's default cache remains `%LOCALAPPDATA%\victory\cache` and saves remain `%LOCALAPPDATA%\victory\data`. None of those folders is bundled.

## Benchmarks

Observed on SpaYco's PC on **7 December 2026**, using Ocean Drive **0.9.12**:

- **CPU:** AMD Ryzen 9 9950X3D (16 cores / 32 threads).
- **GPU:** NVIDIA GeForce RTX 5080, 16 GB VRAM.
- **RAM:** 64 GB installed.
- **Settings:** **Native 4K (3840 x 2160)** output (`Series X` profile), hardware DXR ray tracing enabled, **DLSS Off**, **Frame Generation Off**, fullscreen, uncapped (`VICTORY_FRAME_INTERVAL_MS=0`).

| Preset | Median sampled FPS | Middle 80% of samples | Average FPS | Range |
| --- | ---: | ---: | ---: | ---: |
| **Native 4K RT** (16 gameplay intervals, `>= 1,000` draws/frame) | **48.6** | 39.9–50.8 | **46.2** | 28.6–50.8 |

These are session observations from logged 5-second intervals with at least 1,000 draws/frame (averaging 3,712 draws/frame, from 2,379 to 11,396 draws/frame), not a fixed-scene replay or an external display capture. The percentile bands describe logged intervals, not individual-frame 1% lows. Scenes and settings affect results.

## Source and builds

The ZIP's `source/` folder contains the corresponding project source without Git metadata, build output or local configuration. Requires Rust (see `rust-toolchain.toml`), Visual Studio C++ build tools / Windows SDK and .NET Framework's C# compiler.

From a source checkout:

```powershell
.\scripts\build-launcher.ps1
cargo build --release --locked -p victory
```

To build an uploadable package with the NVIDIA runtime you have obtained:

```powershell
.\scripts\package-ocean-drive.ps1 -StreamlineDir 'D:\SDKs\Streamline' -OutputDirectory 'D:\Releases'
```

The packager builds the optimized runtime, includes source and license notices, and copies only the required Streamline runtime files and Microsoft's signed Direct3D 12 Agility runtime with its license. It refuses to overwrite an existing release. For a source tree extracted from a release, its included source manifest replaces Git's file list.

For command-line launching, see `scripts/play-ocean-drive.ps1`. Technical notes are in `docs/`. Never commit or distribute game files or captures. Run `cargo xtask policy` to check the source asset policy.

## Credits and licensing

[CREDITS.txt](CREDITS.txt) names upstream projects, maintainers and contributors. Ocean Drive builds on their work; rebranding does not transfer their ownership. Source is GPL-3.0-or-later; see [LICENSE](LICENSE). The BCPack constant-table exception is documented in [docs/asset-policy.md](docs/asset-policy.md). NVIDIA runtime components retain their own bundled licenses. Release packages include Rust dependency license texts in `THIRD_PARTY_NOTICES.txt`.

Ocean Drive is not affiliated with or endorsed by the game's developer or publisher, Microsoft or NVIDIA.

## Release history

See [history.md](history.md) for version updates and release history.

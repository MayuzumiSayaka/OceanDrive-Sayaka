# Ocean Drive (MayuzumiSayaka Fork — OceanDrive0.9.41-Sayaka)

> **Modified fork notice (2026-12-14, GPL-3.0-or-later):** This repository is a modified fork of [SpaYco/OceanDrive](https://oceanport.site/SpaYco/OceanDrive) based on upstream `v0.9.41`. It keeps all upstream `0.9.41` improvements while upgrading the DLSS 4.5 / Frame Generation / Ray Reconstruction / Reflex 2 pipeline and fixing RT Ultra shadows and sub-resolution shadow/lighting passes. Ready-to-run Windows packages are published under [GitHub Releases](https://github.com/MayuzumiSayaka/OceanDrive-Sayaka/releases).

### What's changed in `OceanDrive0.9.41-Sayaka`

#### DLSS 4.5, Frame Generation (MFG), Ray Reconstruction & Reflex 2
- **DLSS 4.5 Super Resolution:** Uses NVIDIA's per-mode Transformer presets by default (**K** for DLAA / Ultra Quality / Quality / Balanced, **M** for Performance, **L** for Ultra Performance; `VICTORY_DLSS_PRESET` still overrides all modes) and wires the engine's real reactive mask into `DLSS.Input.Bias.Current.Color.Mask` (with proper UAV-to-SRV resource transitions).
- **DLSS 4.5 Ray Reconstruction (Preset F):** Combines the engine's reactive mask with an exposure-normalized HDR luma fallback (`inv_pre_exposure`) in the G-buffer conversion pass and fixes the `OCT24` unwritten/sky-pixel check to inspect `.gba` (encoded normals) rather than `.rgb` (gloss).
- **DLSS Frame Generation / Multi-Frame Generation (Streamline 2.14):** Unifies Streamline and NGX project IDs, removes the init-thread `slDLSSGGetState` thread warning and 3× startup cap, and queries the hardware MFG ceiling on the present thread so **4×** unlocks immediately on RTX 50-series GPUs.
- **Reflex 2 Frame Warp (NGX Feature 15) & Reflex:** Fixes the wiped mouse-delta bug by snapshotting each frame's consumed look pose at `frameheap_flip` (invalidated cleanly across menus/wheel/capture resets), raises the default non-FG warp range from 2 px to **16 px** (FG **4 px**, overridable via `VICTORY_FRAME_WARP_MAX_PX`), binds real `MotionVectors` + `Latewarp.MV.Subrect.*`, removes a redundant full-res copy when swapchain format matches, relaxes FG Frame Warp pacing to 40 ms with `+128 MiB` VRAM hysteresis recovery, and emits Reflex `InputSample` (`Kind = 6`) markers.

#### Shadow & RT Ultra Fixes
- **RT Ultra runtime fixes:** Preserves `ALLOW_COMPACTION` across dynamic BLAS updates until compacted (`rt.rs`), restores `DATA_VOLATILE` descriptor safety (`pipeline/host.rs`), depth-twin barrier sync (`barriers.rs`), `quad_translated` (`pipeline.rs`), removes `ALLOW_RECIPROCAL` NaN/precision drift (`lower.rs`), and adds the ScreenSpaceOnly linear shadow atlas pass (`opt.rs` / `shader.rs`).
- **RT Ultra local-light shadows:** Rebuilds the 6 RT-Ultra local-light shadow compute shaders (`002e`, `07c9`, `0e64`, `96cc`, `b1eb`, `dbdb` + `shadow_history.hlsli`) so character, vehicle, and interior RT shadows render cleanly without smudging or missing casters.
- **Native-resolution shader upgrades (all 19 remaining sub-res passes):** Upgrades all 19 remaining sub-resolution shadow, AO, and lighting replacement shaders in `shaders/replace/` to native resolution, fixing the sky-edge depth=0 raytrace bug and the single-phase tile classification/penumbra bug across all 12 `OneOver{2,4,8}RPP` directional sun RT shadow shaders.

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

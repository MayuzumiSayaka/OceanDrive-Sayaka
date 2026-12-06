# Ocean Drive by SpaYco

Ocean Drive is a Windows launcher and VIctory compatibility runtime for an Xbox Series title. Bring your own game files; no game files, converted assets, saves or caches are included.

## Website and downloads

Browse the source at https://oceanport.site/ and download the complete Windows
package at https://oceanport.site/download . The main site includes a download
banner and release notes. Existing VPS-hostname links redirect to this domain.

## Run

Extract the entire release ZIP, keep its folders together, and start `OceanDrive.exe`. Choose your game folder on first launch, then press Play. The bundled `streamline/bin/x64` runtime is detected automatically on supported NVIDIA hardware.

The release defaults match SpaYco's current setup: **1080p, DLSS Balanced, Frame Generation on, fullscreen**, automatic VRAM and texture settings, ambient 0.8, the title's frame-rate target, normal priority and full logs. These are defaults, not performance guarantees. Use **Recommended settings** to review choices for your hardware. The adjacent **Credits** button lists contributors and licenses.

Requires Windows 10 (supported Agility SDK build) or Windows 11 x64, DirectX 12 / Shader Model 6.6, an AVX2-capable CPU, current graphics drivers and sufficient RAM/page file. DLSS requires compatible NVIDIA hardware; Frame Generation requires supported RTX hardware. The runtime is unsigned.

See [launcher/README.txt](launcher/README.txt) for controls, runtime options and troubleshooting. Settings and logs live in `%LOCALAPPDATA%\OceanDrive`; the engine's default cache remains `%LOCALAPPDATA%\victory\cache` and saves remain `%LOCALAPPDATA%\victory\data`. None of those folders is bundled.

## Benchmarks

Observed on SpaYco's PC on **6 December 2026**, using runtime **0.9.10** (`257441a`):

- **CPU:** AMD Ryzen 9 9950X3D (16 cores / 32 threads).
- **GPU:** NVIDIA GeForce RTX 5080, 16 GB VRAM.
- **RAM:** 64 GB installed.
- **Settings:** 1920 x 1080 native output (`Series S`), hardware DXR ray tracing enabled,
  **DLSS Off**, **DLSS Frame Generation Off**, fullscreen, full logging, and uncapped
  (`VICTORY_FRAME_INTERVAL_MS=0`).

| Build & session | Median sampled FPS | Middle 80% of samples | Average FPS |
| --- | ---: | ---: | ---: |
| **0.9.10** (`257441a`, 18 gameplay intervals, native 1080p RT, no FG/DLSS) | **55.8** | 43.2–59.3 | 51.8 |
| **0.9.9 / 0.9.10** (74 gameplay intervals, ~6 min session, native 1080p RT) | **54.2** | 43.7–60.1 | 52.4 |
| *Previous baseline:* `0.1.11` base renderer (1 Dec 2026, 1080p DLSS Balanced) | 27.9 | 22.3–31.4 | — |
| *Previous baseline:* `0.1.11` presented output (1 Dec 2026, with DLSS Frame Gen) | 31.9 | 26.4–56.8 | 39.1 |

In **0.9.10**, median native base framerate nearly doubled from **27.9 FPS** (`0.1.11` with DLSS Balanced) to **55.8 FPS** (at native 1080p without DLSS or Frame Generation), and async depth-only / quad-mask PSO compilation eliminated almost all mid-gameplay stalls. Occasional first-time compile hitches remain on uncached UAV-only rasterizer passes (range across sampled intervals: `4.6–59.4 FPS` in the `0.9.10` run and `4.3–60.7 FPS` in the 6-minute run).

These are session observations from logged 5-second intervals with at least 1,000 draws/frame, not a fixed-scene replay or an external display capture. The percentile bands describe logged intervals, not individual-frame 1% lows. Scenes and settings affect results.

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

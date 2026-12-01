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

Signed source published through SSH triggers the local Windows builder. HTTPS
access to the site is read-only: no login, Git pushes or release uploads.
It publishes a complete source-and-runtime ZIP and automatically updates the
website download and launcher feed. The server has no login or incoming build
connection to the PC. See [automatic releases](deployment/builder/README.md).

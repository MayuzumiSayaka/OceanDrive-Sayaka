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

## Release history

See [history.md](history.md) for version updates and release history.

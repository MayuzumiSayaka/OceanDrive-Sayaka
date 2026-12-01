# Ocean Drive history

## Unreleased: upstream integration

Added per-pipeline wakeups, 64 KiB fallback reads, dynamic descriptor addresses,
sample-mask rendering for object-detail fades and matching replay variants,
a shared persistent AMD driver-cache path, budgeted GPU-upload scratch pools,
DXGI working-set reservations, mutation-aware geometry lookups, idle alias
reclamation and AVX2/FMA convolution arithmetic. Shared-memory and paged-root
changes are retained. AMD compiler serialization is optional; driver access
violations are not caught or hidden. See [integration scope](docs/upstream-integration.md)
for upstream credits, controls and exclusions. FPS gains remain unmeasured.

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

# Offline texture conversion and direct loading

This work remains incomplete. Exporting an image does not replace the game's
resource loading or eliminate its original backing.

- [ ] Add a bounded, seek-based reader for standalone texture-store metadata.
- [ ] Preserve stable asset identifiers, dimensions, exact GPU formats, mip
  chains, array slices, cube faces and volume geometry.
- [ ] Convert a supported static texture class using synthetic reference cases
  and independent byte/image validation. Preserve compressed GPU blocks and
  data channels; do not substitute viewer fallback colours or lower mips.
- [ ] Write a versioned PC package outside both source and original game data.
- [ ] Include PC upload geometry so repeated loading does not repeat layout
  conversion. Bound decompression scratch and chunk-cache memory.
- [ ] Connect resource creation to the converted package using provenance from
  loading requests. Do not pass converted bytes to Xbox-layout CPU consumers.
- [ ] Trace and adapt CPU reads/mutations before releasing original backing.
- [ ] Release redundant source data after the actual last CPU/GPU use. Preserve
  pending work and resource ownership rather than retaining permanent duplicates.
- [ ] Validate same-scene RAM, VRAM, first-usable-draw latency and frame-time tails.

The first reader targets standalone texture stores. Structured archive access,
mesh conversion and binary command rewriting remain separate open work. Keep all
per-install manifests and converted payloads outside this repository, following
the existing asset policy.

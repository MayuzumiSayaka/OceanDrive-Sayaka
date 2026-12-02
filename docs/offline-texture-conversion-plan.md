# Offline texture conversion and direct loading

This work remains incomplete. Offline output does not replace the game's
resource loading or eliminate its original backing.

- [ ] Preserve stable asset identifiers, dimensions, exact GPU formats, mip
  chains, array slices, cube faces and volume geometry.
- [ ] Convert a supported static texture class using synthetic reference cases
  and independent byte/image validation. Preserve compressed GPU blocks and
  data channels; do not substitute viewer fallback colours or lower mips.
- [ ] Write a versioned PC package outside both source and original game data.
- [ ] Include PC upload geometry so repeated loading does not repeat layout
  conversion. Bound decompression scratch and chunk-cache memory.
- [x] Add a seek-based RDS5/ETPF metadata reader using fixed-size batches.
  The `texture-stores` CLI inventories standalone stores without decoding payloads.
  Raw descriptors remain authoritative; declared mip counts are not corrected.
- [ ] Create a reproducible conversion manifest and payload converter.
  A first `convert-texture-store INPUT OUTPUT [--limit N]` implementation writes
  DDS files, a per-entry status/hash manifest and source BLAKE3 provenance into a
  new directory outside the repository. It supports bounded 2D/array conversion
  using the existing BC decoder and texture layout code. Unsupported formats,
  ambiguous mip spans and decode failures remain explicit. Independent validation
  and full source-loading integration are still required before this item is complete.
  Initial validation: 26 relevant tests passed; two installed stores produced
  20 DDS files without decoding errors, with one unsupported entry. A separate
  parser confirmed DDS structure and complete subresource payload sizes. A third
  store had no supported layout. These checks do not establish pixel equivalence
  or gameplay gains.
- [x] Add budgeted virtual-range reads using on-disk chunk-table binary search
  and one retained decoded chunk. Stored chunks use no packed temporary copy.
  Codec 0x20 has exact-size zlib decoding; other codecs require a decoder supplied
  by the converter. Decoder workspace and caller output are separate from the
  packed-plus-decoded chunk budget. This is not yet a texture conversion path.
- [ ] Connect resource creation to the converted package using provenance from
  loading requests. Do not pass converted bytes to Xbox-layout CPU consumers.
  An opt-in `VICTORY_PC_TEXTURES` directory now supplies preconverted DDS rows
  for complete source snapshots whose exact content and layout match the cache
  key. Matching happens on changed texture content, not every draw. The upload
  reads native rows with a bounded 64 KiB buffer; incomplete/changed subresource
  updates retain the regular detiler. Missing or incompatible entries also use
  that path. Hits, misses and matching/read cost are logged in aggregate.
  This bridge still reads and hashes Xbox source bytes and retains their backing;
  source provenance, CPU access adaptation and backing release remain open.
  New conversions also write `source-index.bin`: a 16-byte `ODPCSRC` version-1
  header followed by 128-byte records. Each record contains a decoded-chunk
  BLAKE3 key, chunk size/offset, texture offset/length, total tiled size, the
  44-byte layout identity and the converted DDS key. Hash input is the source
  domain, decoded length as little-endian u64, then all decoded chunk bytes.
  Records for each converted texture cover its tiled span in order, including
  partial chunks and textures crossing chunk boundaries. A complete decoded
  chunk is hashed once while resident in the converter's existing chunk cache.
  Only its last hash and at most 16,386 source records for the current texture
  are retained; index output streams to disk. Flushes must succeed before the
  conversion's completion marker is written. No source paths or process pointers
  enter this index. The opt-in runtime now consumes this index at DirectStorage
  completion. It hashes each decoded chunk once, retains metadata only and
  assembles complete texture coverage across requests and shown aliases. Matching
  destinations acquire guards before completion is reported. Snapshots of shown
  mappings are validated against the retained section identity under the mapping
  lease, after physical-table/shown-view locks have been released.
  Index validation passed 11 format/reader/converter tests. An installed-store
  conversion produced eight DDS assets and 25 source segments; seven textures
  crossed chunk boundaries. An independent parser confirmed complete gap-free
  per-texture coverage, record bounds, referenced DDS files and matching geometry.
  Generated validation payloads are not part of the source distribution.
  Stream completion now distinguishes writes through runtime-owned section views
  from writes through title addresses. The former publish exact shown ranges while
  preserving title write protection, rather than opening whole guarded blocks
  after data has already arrived. This is needed to retain provenance across
  independently completed chunks without hiding later native stores. The live
  receiver cancels overlapping claims on known writes, cancels guard scope when
  it is opened, and cancels remapped/unclassified state. Retired source-owner
  tokens cannot be replaced by new guards at a reused address. Index metadata is
  capped at 32 MiB; candidate/interval/page-reference caches are bounded and old
  vector capacity is released after coalescing/retirement. There are no payload
  snapshots or title-allocation owners in that cache.
  A complete, guarded, full-chain 2D/array texture can now upload directly from
  DDS rows without reading, hashing or detiling its tiled source again. Upload
  evidence carries the pre-read guard revision rather than inventing a source
  digest. Missing files, incomplete recipes, untracked destinations and streamed
  prefixes keep the existing path. The game still receives decoded original
  bytes: skipping that decompression, adapting CPU consumers and releasing that
  original backing remain open. This is not yet the final direct-load acceptance.
  It is disabled by default until useful coverage and net live savings are shown.
  Runtime validation: 126 checks passed; eight existing measurement/reference
  cases were ignored. A section-backed, cross-chunk fixture uploads and compares
  every mip directly from DDS with zero tiled snapshot bytes, then detects a CPU
  mutation through another alias and falls back. Coverage mutations match an
  independent byte oracle, and eviction retires outstanding tokens. Physical
  write completion retains its actual section slices through alias publication;
  freeing their page numbers does not replace the written data with a new lookup.
  Bridge validation: 89 tests passed (five unrelated reference/benchmark tests
  were ignored). The native-row test covers exact source/layout selection,
  padded host rows, invalid subresources and short destination spans. A real
  small store generated four content-keyed entries with zero decode errors;
  gameplay coverage and speed have not been measured.
- [ ] Trace and adapt CPU reads/mutations before releasing original backing.
- [ ] Release redundant source data after the actual last CPU/GPU use. Preserve
  pending work and resource ownership rather than retaining permanent duplicates.
- [ ] Validate same-scene RAM, VRAM, first-usable-draw latency and frame-time tails.

The first reader targets standalone texture stores. Structured archive access,
mesh conversion and binary command rewriting remain separate open work. Keep all
per-install manifests and converted payloads outside this repository, following
the existing asset policy.

Format research reference: SixNG, revision
`82d48558f562c9a0c5357f7b244b5f7dc5c4db2a`,
https://github.com/holdmysocks/SixNG/blob/82d48558f562c9a0c5357f7b244b5f7dc5c4db2a/crates/sixng-core/src/ttpf.rs.

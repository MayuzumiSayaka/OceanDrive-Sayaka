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
  Package format 2 makes the exact DXGI format part of each DDS key. Asset IDs
  that share a virtual offset use the next distinct offset to find the source
  span. Identical bytes declared as UNORM and sRGB therefore keep their own DDS
  headers and manifest entries. Newly emitted provenance records point at those
  keys. Exact snapshot lookup prefers the title's format and can still read
  legacy packages. The decoded-source index admits complete recipes within its
  32 MiB runtime limit, with omitted recipes counted in the package metadata.
  These changes are written and await the final validation batch.
  The command also accepts a directory of `.ttpf` files. It processes
  them in filename order, one store at a time, and uses one payload namespace
  and one pair of bounded source indexes. `stores.tsv` records each source
  digest, and multi-store manifest rows identify their store. Identical
  payloads share files and exact repeated runtime source records coalesce.
  The runtime still loads one package directory. Validation is pending.
  Add `--verify` to the conversion command to compare every exported element
  with its original tiled address and reconstruct the original CPU bytes
  through the sidecar in 1 MiB windows. DDS geometry and exact format are
  checked before the payload comparison. A mismatch prevents the package
  completion marker, and a successful pass records the number of verified
  textures in `source.txt`. The new verification pass has not been run.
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
  Conversions write `source-index.bin` with a 16-byte `ODPCSRC` header
  followed by 128-byte records. Each record contains a decoded-chunk
  BLAKE3 key, chunk size/offset, texture offset/length, total tiled size, the
  44-byte layout identity and the converted DDS key. Hash input is the source
  domain, decoded length as little-endian u64, then all decoded chunk bytes.
  Records for each converted texture cover its tiled span, including
  partial chunks and textures crossing chunk boundaries. A complete decoded
  chunk is hashed once while resident in the converter's existing chunk cache.
  Only its last hash and at most 16,386 source records for the current texture
  are retained; index output streams to disk. Flushes must succeed before the
  conversion's completion marker is written. No source paths or process pointers
  enter this index. The opt-in runtime now consumes this index at DirectStorage
  completion. Version 2 uses the last layout-identity word for the exact
  DXGI format. Packed index version 3 carries the same format identity.
  Legacy records remain readable, and direct CPU/GPU readers still require
  the DDS header to match the requested format.
  Source index version 3 sorts the records by chunk key. Packed index version
  4 stores sorted segments followed by a separate table for encoded-size and
  codec admission. Bounded disk partitions let the offline converter emit
  every recipe. Windows retains read-only mappings of the two index files
  and borrows matching records directly. Existing grouped versions still use
  the in-memory reader. Verified conversion reopens both emitted indexes
  through the runtime reader before publishing completion.
  The runtime hashes each decoded chunk once, retains metadata only and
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
  - Additional implementation written, validation deferred: complete stream
    publications queue DDS source preparation on one background worker. The
    queue holds at most 64 metadata-only jobs. Preparation opens/validates the
    native file without holding the provenance registry or title mapping lease;
    installation belongs to the exact publication token, so stale jobs cannot
    attach to a remapped/replaced source. Uploads reuse the retained file and
    parsed DDS geometry. A late/unavailable preparation keeps the existing demand
    path; neither the completion producer nor the renderer waits for this worker.
    Prepared file buffers share the 64 MiB source budget with reconstruction
    readers. Budget pressure retires up to 32 least-recently-used prepared readers,
    outside the registry lock; an active upload retains its reader and reservation
    until done. Source writes/eviction clear retained readers with their proof.
    Counters distinguish queued/ready/obsolete/unavailable/evicted work and
    prepared reuses versus demand opens. This is file/metadata preparation, not
    an early GPU upload or elimination of original CPU pages. The existing
    synthetic streamed-upload fixture has been extended to require prepared
    source selection; it has not been executed for this batch.
- [ ] Trace and adapt CPU reads/mutations before releasing original backing.
  - First CPU API adaptation written, validation deferred: XG texture copy-out
    can copy mip/array rows from the retained converted DDS source before making
    any tiled-source slice. A kernel-write scope owns destination preparation
    and completion; the source proof is acquired after destination setup, so an
    alias cannot silently preserve a proof revoked by that setup. The immutable
    source file remains owned during native I/O without holding the mapping
    lease. Unmatched/changed sources and native-copy failures retain ordinary
    detiling. The shared native fixture now includes padded CPU output, boundary
    sentinels and rejection after an alias mutation; it has not been executed.
    This does not adapt arbitrary CPU loads or authorize original-page removal.
  - Copy-in also now holds a producer write scope over the selected supported
    2D subresource's allocation until tiling finishes, publishing writes at all
    mapped aliases. It excludes unrelated mip allocations; packed tail mips
    retain their conservative shared interval. Other layouts keep the existing
    fault-driven path. The shared span helper and synthetic tile-write bounds
    tests are written but unrun. General CPU stores still require adaptation.
  - Exact CPU-reconstruction code is written but unvalidated. Conversions now
    emit a content-keyed `.cpu` sidecar alongside DDS. It records nonzero tiled
    padding only; native texel payload remains in DDS. Zero padding requires
    only the 128-byte header. Records are bounded to one per 4 KiB block and
    preserve original padding bytes that CPU hashes/copies could observe.
    A contiguous directory stores each block index, packed-padding length and
    file offset (16 bytes per record), followed by packed unused elements.
    Range reads parse the bounded directory once and seek directly to relevant
    payloads, avoiding a seek/read for every unrelated block. Reconstruction retile-writes native rows
    and restores padding into an unpublished caller-owned destination. Its range
    entry point reads only touched DDS rows and seeks past unrelated padding.
    Coverage bits span intersecting 4 KiB blocks, rather than the whole texture;
    a full reconstruction uses at most 8 MiB. Scratch also includes one linear
    row (at most 256 KiB for supported DDS),
    and bounded stream buffers, rather than a second whole tiled snapshot.
    The immutable content key binds both files; no per-draw content polling or
    full-source reread is added. Legacy DDS-only packages remain upload-capable
    but cannot reconstruct released CPU backing through this path.
    The GPU-facing helper exposes reconstruction and aggregate timing; it does
    not itself release, discard, protect or publish title pages. CPU/GPU access
    adaptation, complete-page eligibility and lifetime integration remain open.
    A backing-owner-scoped reader now retains the parsed layout, padding index
    and two read-only file handles across range restores. Admission validates
    the reconstruction format once; later accesses reuse that metadata. The
    reader retains no restored texel payload or coverage/row scratch between
    calls, and is released with its backing owner. At the 64 MiB texture limit,
    its directory has at most 16,384 entries (384 KiB on x64), plus mip metadata
    and 128 KiB of stream buffers. Aggregate logs distinguish admission time,
    reconstruction time and current/peak retained capacity; these are not
    resident-memory measurements. There is no new unbounded global reader cache.
    Before a reader can authorize retirement, admission proves every recorded
    padding length against complete layout coverage. That temporary bitset is
    released at admission; restoring a range relies on the admitted geometry.
    Reader metadata, stream buffers and concurrent admission coverage share a
    64 MiB reservation limit. Reservation precedes source-file/buffer allocation,
    shrinks to retained capacity after admission, and releases on failure/drop.
    Exhaustion rejects admission rather than evicting an already-owned source;
    callers must retain original backing until admission succeeds. Range scratch
    and the caller's final destination are separate from this metadata budget.
    Synthetic array/mip/BC7, zero/nonzero padding, malformed/truncated metadata,
    partial/unaligned access, row-span address equivalence, repeated-reader reuse
    and converter round-trip test code is written but has
    not been executed.
- [ ] Release redundant source data after the actual last CPU/GPU use. Preserve
  pending work and resource ownership rather than retaining permanent duplicates.
  - Native DDS uploads now retain revision-only held-content metadata in their
    PC texture owner. Staging no longer needs a fabricated tiled digest to hand
    that evidence over. The existing staging eviction policy can drop the upload
    owner while unchanged-copy lookup retains its revision proof; expired proofs
    use normal refresh without a digest fallback. This code and the extended
    owner-destruction/alias-write fixture are unvalidated. Original title pages
    still remain, and staging-pool capacity is not measured resident RAM freed.
  - One-shot native uploads now retire their staging-cache reference when handing
    revision-only content evidence to the PC texture. Lists/jobs continue owning
    the exact staging until their existing GPU lifetime ends; ordinary and tiled
    staging keep the existing cache policy. Identity matching excludes a newer
    staging entry under the same resource key, and final destruction occurs
    outside the cache lock. The extended synthetic fixture covers retirement,
    regular-path retention and a late old callback after replacement. None of
    these new cases has run. The retired-byte log is an ownership counter, not
    measured RAM savings or a claim that original title pages were freed.
- [ ] Validate same-scene RAM, VRAM, first-usable-draw latency and frame-time tails.

The first reader targets standalone texture stores. Structured archive access,
mesh conversion and binary command rewriting remain separate open work. Keep all
per-install manifests and converted payloads outside this repository, following
the existing asset policy.

Format research reference: SixNG, revision
`82d48558f562c9a0c5357f7b244b5f7dc5c4db2a`,
https://github.com/holdmysocks/SixNG/blob/82d48558f562c9a0c5357f7b244b5f7dc5c4db2a/crates/sixng-core/src/ttpf.rs.

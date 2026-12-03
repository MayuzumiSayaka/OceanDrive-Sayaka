# DirectStorage memory ownership

The streaming budget covers owned temporary payload buffers and BCPack decode
scratch. It is a reservation upper bound, not process RAM or GPU residency.
Requests reserve before allocating. The worker releases capacity no longer
needed after the input phase or once it has staged final output for a
scattered destination. Any remaining reservation retires on success or failure.
Unsubmitted and waiting reads own no decoded payload reservation; closing a
queue discards those reads and waits for running requests to retire normally.

| Storage | Owner and purpose | Release condition | Budget treatment |
| --- | --- | --- | --- |
| Compressed file input | Request's `Cow::Owned`; feeds zlib or BCPack | After zlib in a combined request, after successful scatter staging, or on return/error | Input phase |
| Unbuffered read alignment scratch | Request-owned bounce buffer for unaligned Direct I/O | When file input ends, including read errors | At most 1 MiB plus one sector, charged to the input phase |
| Memory input | Borrowed caller storage | Caller observes completion | No additional copy charged |
| Combined intermediate | Request-owned zlib output for BCPack | BCPack completion/error | Allocated capacity, including a short decode's unused capacity |
| Scattered destination scratch | Request-owned output when pages lack one writable window | Physical write succeeds/fails, before completion | Reserve full possible output even when a direct window avoids it |
| BCPack history | Decoder-owned 256-block history | Decoder return/error | 10 to 29 KiB per request, depending on format. Lane state and one block of symbols are on the stack |
| zlib state/window | One reusable thread-local codec instance per worker that uses zlib | Worker exits | Separate persistent codec count; no payload retained |
| BCPack tables | Shared immutable format dictionaries | Process shutdown | Separate persistent shared storage |
| Final title storage | Caller-owned destination; available for CPU/game use | Title frees it and mappings/owners retire | Final backing, not temporary staging |
| Physical sections retained by completion | References to the sections actually written | Alias publication completes | Shared ownership; no duplicate payload allocation |

Combined file requests release their read buffer before BCPack decoding.
If a packed package restore fails, the destination scratch can already be
allocated when the worker opens the original file. Admission reserves the
larger of:

- compressed input plus intermediate capacity, destination scratch and any
  unbuffered read alignment scratch;
- intermediate capacity plus scattered output plus BCPack history.

Other compressed file requests reserve input and output plus the larger of
alignment or codec scratch. Memory sources exclude input and alignment storage
but still reserve intermediate, output and BCPack scratch. Raw file reads
reserve alignment scratch in Direct mode, and raw page reads also reserve their
scatter fallback. Size calculations use request
metadata and the decoder's shared BC-format geometry before execution.
After a successful scatter decode or raw read, page-list and mapping retries
reuse the staged output. The input allocation and its reservation can retire before
those retries. Logs expose the reservation released early separately from
peak staging.

BCPack now packs each block as soon as its lane symbols arrive. The previous
whole-texture symbol array used 1.5 to 2 bytes per byte of decoded output.
Eliminating it reduces both allocated scratch and the reservation for each
eligible decode. A malformed stream may already have written a prefix when it
reports an error. The request still follows failure retirement, and a staged
decode publishes to the title only on success. Validation is pending.

Combined zlib/BCPack requests with no possible packed-texture recipe or
admitted geometry package now use a 64 KiB intermediate instead of the
entire declared zlib output. Large file inputs also use bounded 256 KiB reads.
The worker consumes the zlib trailer and checks the full declared file range
before reporting success, even when BCPack needs fewer symbols. Scattered
output remains reserved until publication. Logs count successful requests on
this path and the intermediate capacity they avoided. Validation is pending.

Packaged geometry that needs immediate publication uses the same verified
read-only file as deferred page recipes. Verification uses at most 64 KiB
of scratch. The subsequent read writes directly into a contiguous title
destination or into one charged buffer for scattered pages. The original
decode reservation remains available until that read succeeds.
The geometry cache can retain up to 32 recently used read-only handles
for five seconds, so consecutive requests can reuse a verified file.
These entries carry no decoded bytes. They share the 256-handle limit
with live readers. An idle handle can be retired to admit a live request,
or dropped by the pressure sweep.

Archive recovery for a deferred page runs one decode at a time. It reads up
to 256 KiB at once and retains up to 64 KiB of zlib output, plus BCPack
history when applicable. The recipe retains only the original buffered
archive handle. Direct I/O alignment scratch and worker-specific handles
stay with the storage file object and retire with it. Recovery copies only the requested
range into the caller's output. The existing 8 MiB admission bound still
limits the work of a serialized recovery. Its temporary zlib state is
released on return. Validation is pending.

Archive fallback can fill up to 8 MiB of consecutive requested pages with
the same recipe and source progression. The temporary output belongs to the
serialized recovery and retires after publication. Ordinary package recovery
can temporarily grow from one 64 KiB page to 512 KiB when the shared batch
slot is free. A concurrent write that replaces a recipe supersedes the old
recovery. The log reports archive calls and bytes actually committed.
Validation is pending.

An uncompressed memory-to-page request can retain a proven private source
at enqueue and copy directly into its destination sections. Scattered writes
open all required windows first, so a failure can retry against the same owners
without publishing a partial write. Admission charges no payload scratch for
this path. Unclassified requests still reserve their possible scatter buffer.
The pin follows the request through execution and is released outside the
scheduler lock on completion, cancellation or close. The
`private_memory_page_copy_bytes` counter measures completed direct-copy
payload, including contiguous destinations. The new path awaits validation.

Large zlib-only file requests without an eligible packed-texture shape use
256 KiB input chunks when the destination needs scatter staging. A contiguous
destination can still decode in place after reading the complete input, and
releases that input before any retry can allocate scatter staging. The budget
covers the larger of those two paths. Direct I/O aligns the chunk buffer to
the request's file offset so only partial sectors use the bounce buffer.

When `VICTORY_PC_GEOMETRY` is configured, complete verified requests may hold
the encoded input and one verified linear payload during the package lookup.
This optional phase is admitted only if its peak fits the current staging
budget. The encoded input is dropped before publication, and the geometry
payload is the scatter buffer through page-list retries. A geometry cache
entry contains package metadata and disappears when the corresponding source
file closes. No decoded bytes are retained in that cache.

The optional deferred geometry path verifies the payload in 64 KiB windows and
keeps its read-shared file handle until the last physical recipe retires. Up to
256 such handles may be live. Matching digest and length share one verified
handle and one admission. The index keeps weak references. Copying reads can
consume contiguous file ranges without committing title pages. Native access
can use the ordinary package batch described above. Original-archive recovery
uses the same bounded decoder as texture fallback.

## Graphics backing and upload lifetimes

| Allocation | Purpose and owner | Release condition |
| --- | --- | --- |
| Deferred physical page recipe | A physical section retains the exact archive or converted asset range while the page is uncommitted. Soft aliases share that recipe. | A CPU/native access materializes the page, a producer replaces it, or the section retires. |
| Committed title pages | Preserve byte layout and address semantics for native CPU accesses, writable aliases and consumers outside the converted path. | The section and its last mapping or active operation retire. A successful Windows texture upload does not by itself prove that a title page can be discarded. |
| Windows texture | The resource owner retains the D3D12 representation used by sampling, rendering and copies. This is the GPU representation for a converted texture. | The title owner, retained views and submitted work release the resource. Pool backing can outlive individual resources while allocated to neighbors or waiting for GPU retirement. |
| Depth/stencil companion textures | Windows uses separate color textures for shader writes to depth or stencil values when a depth resource cannot expose the required unordered-access view. The runtime copies or draws the current values into the format the next operation uses. | The depth resource and the last command lists or views using the companion release it. A GPU-written plane may be the only current copy until synchronization. |
| Texture upload rows | A staging owner holds bytes until the GPU transfer has read them. The reusable cache also keeps some stages for later updates. | Eligible native stages release cache ownership after upload. Submission-owned stages can return to the pool after the fence and before CPU readbacks. Reusable recordings keep stages through list reset. Idle pool blocks are reclaimed separately. |
| Ahead upload receipt | The copy worker owns upload rows through the copy fence. Descriptor callbacks and waiting lists retain the Windows texture and exact upload evidence. | The worker drops its staging reference after the fence and before callbacks. Any record or cache that separately owns the allocation retains it until its own retirement. |
| Buffer mirror and device copy | A non-shared device-local buffer uses a CPU-visible staging/reference mapping to transfer title updates and reconcile GPU writes, plus the device resource used by shaders or the input assembler. | The registered range, its aliases and the last recorded or submitted consumers release the buffer. An active comparison/reference range stays until merge or readback completes. |
| GPU readback and pre-write snapshot | Readback carries GPU results to the CPU. A snapshot holds the earlier CPU bytes where copy-back must preserve intervening title writes. In-place shared buffers can avoid this pair when the single backing already carries the write. | Return readback storage and snapshot pages after fence completion and reconciliation. The idle snapshot pool has a separate committed-byte limit. |
| Single-allocation geometry | Eligible synchronous geometry uses one CPU-mapped Windows GPU buffer for upload and draw. The package or archive owns the immutable source, and soft title pages stay uncommitted while consumers use it directly. | Registrations and flight owners release the buffer, and each source recipe retires independently. The launch experiment requires a supported GPU-upload heap. |
| Mapped archive and package pages | File-backed spans serve immutable geometry directly. Multiple recipes and consumers can share the same bytes without allocating a private CPU payload. | Packed geometry retains its shared file view for the process. Raw archive views retire with the last recipe or active borrower. Windows can reclaim file-backed pages while the views still exist. |
| CPU reconstruction scratch | A CPU access that needs Xbox-layout bytes restores only its requested rows or pages. A full-page replacement can use one scratch page to capture the new bytes before retiring the old recipe. | Temporary bytes retire after reconstruction or publication. Any page exposed for native writes becomes committed title backing with its ordinary lifetime. |
| Copy scratch | Format-alias copies, copies within one GPU buffer, and unaligned GPU buffer-to-texture copies share temporary device-local storage. The recording reserves it until the consuming GPU copy and return to COMMON have been recorded. | The command list owns the allocation through GPU completion. Finished buffers can go back to the bounded idle pool after retirement. |
| Native source reader and layout cache | Retained read-only files, row descriptions, footprints and address maps let later reads reuse immutable metadata. These allocations contain no decoded asset payload. | Owner or cache eviction retires metadata. Read-shared source files close when the last reading or restoration owner retires. |

The asynchronous path distinguishes shared title-memory reads from mirrored
buffer reads. The flight journal protects the former against title writes
and reconciles the latter against GPU writes. A CPU-mapped local geometry
allocation also needs ordering against prior GPU reads before the CPU can
overwrite it. The explicit asynchronous geometry mode retains mapped buffer
owners through the relevant flights and waits for overlapping GPU reads at
the write. The synchronous mode avoids that overlap. Deferred source recipes
and direct file reads into ordinary staging work with either policy.

The benchmark reports these ownership gauges separately from process private
bytes, working set and DXGI local/nonlocal usage. For example, live texture
staging can be part of the upload pool, and local buffer allocation can be
included in DXGI usage. Adding those gauges together double-counts memory.
The report includes active and idle texture-read buffer capacity, retained
converted-source metadata, the source budget including temporary row
transactions, detile-plan bytes, reserved stream preparation, and active PSO
blob input. Some reservations overlap with retained capacities or upload-pool
usage. A short-lived allocation can finish between samples.

A request exceeding the limit completes with `E_OUTOFMEMORY` without allocating
or waiting indefinitely. Unsupported BC geometry completes with `INVALID_DATA`.
These outcomes follow normal queue status ordering. A lane awaiting budget does
not prevent a different queue's smaller eligible head request from starting;
each lane remains FIFO and eligible lanes retain weighted priority scheduling.

Changing the configured limit cannot release buffers already owned by running
requests. New admissions obey the new limit while existing reservations drain.
Current, lifetime-peak and limit bytes, budget waits, oversized requests and
retained zlib-state count appear in the aggregate streaming log every five
seconds of completed work. Allocator overhead, page/run/alias metadata, tracing
metadata, final title memory, host texture uploads and GPU allocations remain
separate categories; this counter must not be presented as total streaming RAM.

Controlled gameplay commitment, streaming throughput, read-to-first-usable-draw
latency and driving tail latency remain required. A lower concurrency limit can
reduce memory while delaying asset readiness; offline queue tests cannot settle
that tradeoff.

Validation: 12 retained BCPack checks and 23 DirectStorage checks passed, with
three existing measurement/reference cases ignored. They cover supported codec
geometry, file and borrowed memory inputs, combined decoding across an unaligned
scattered-page boundary, bounded overlapping queues, progress beside a budget
wait, failure retirement, pending close/discard and oversized status ordering.

## Queue-completion additions awaiting final validation

Stream-ready texture hints now remain in a bounded sequence history, rather than
being destructively taken by the first descriptor heap. Each heap owns a cursor;
advancing one cannot consume another's hints. The history holds at most 1,024
arrival records, with the existing three-second hint lifetime. After rollover a
slow heap receives the remaining recent hints; ordinary mapping/write-driven
texture processing still handles resources whose priority hints expired. The
buffer warm-up queue keeps its separate single-consumer behavior. This new
fan-out code and its synthetic consumer/rollover/expiry tests remain unexecuted.

Completed texture-priority ranges also assemble across separate requests and
frames. A shared interval map and age index retain at most 1,024 connected
components; overlap/adjacency merge without covering gaps. The oldest constituent
expires the component, so further writes cannot indefinitely renew old coverage.
Only texture priority hints use these assembled ranges; request timing and buffer
warming retain their original byte-exact arrivals. Matching slots are all marked
ready; the texture pass and upload/residency budgets still bound actual work.
This assembly code and its synthetic gap/union/expiry/bound tests are unvalidated.

The working implementation retains queue slots until reads retire in FIFO
order, including reads finished behind an earlier active request. Those slots
hold completion metadata, not the already-released decode scratch. Failed reads
capture bounded diagnostic fields before caller-owned names can be released.
Status history retains one first error between notifications; the separate
error-event record counts failures and retains the first. Cancellation removes
matching pending reads without generating a failure.

Fence completion owns a reference through ordered CPU publication and subsequent
GPU-queue resume outside the storage lock. Closing a queue discards pending
notifications and waits for running work. Error state remains owned by the queue
object after close. Returned error-event handles are duplicates, so a caller's
CloseHandle cannot invalidate the queue's original event.

Deferred GPU queue waits and detached wait queries retain the fence they read.
Signals retain ownership through held queues, joined submissions and flight
landing. This is a reference to the existing fence object, not another fence or
another payload allocation. Each reference retires when its corresponding
wait/query/signal is removed or completed, or its owning queue is destroyed.

The error-record fields follow the public Xbox declaration. Base queue information
contains the four documented description fields, empty slots and submission
distance, excluding the title's extra creation word. The port's existing
deferred-half-submit behavior is preserved.

These additions are unvalidated code. ABI offsets, virtual methods, fence
lifetime/order, error retrieval/reset, close with active work and title behavior
still require the final execution batch. No FPS gain is claimed.

Primary interface references:

- [Fence notifications](https://learn.microsoft.com/en-us/gaming/gdk/docs/reference/system/dstorage/interfaces/idstoragequeuex/methods/idstoragequeuex_enqueuesignal)
- [Cancellation](https://learn.microsoft.com/en-us/gaming/gdk/docs/reference/system/dstorage/interfaces/idstoragequeuex/methods/idstoragequeuex_cancelrequestswithtag)
- [Error records](https://learn.microsoft.com/en-us/gaming/gdk/docs/reference/system/dstorage/structs/dstorage_error_record)
- [Error-event ownership](https://learn.microsoft.com/en-us/gaming/gdk/docs/reference/system/dstorage/interfaces/idstoragequeuex/methods/idstoragequeuex_geterrorevent)
- [Base queue information](https://learn.microsoft.com/en-us/gaming/gdk/docs/reference/system/dstorage/structs/dstorage_queue_info)

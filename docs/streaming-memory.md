# DirectStorage memory ownership

The streaming budget covers owned temporary payload buffers and BCPack decode
scratch. It is a reservation upper bound, not process RAM or GPU residency.
Requests reserve before allocating and retain that reservation until execution
has released its temporary buffers. The worker retires it on success or failure.
Unsubmitted and waiting reads own no decoded payload reservation; closing a
queue discards those reads and waits for running requests to retire normally.

| Storage | Owner and purpose | Release condition | Budget treatment |
| --- | --- | --- | --- |
| Compressed file input | Request's `Cow::Owned`; feeds zlib or BCPack | After zlib in a combined request; otherwise return/error | Input phase |
| Memory input | Borrowed caller storage | Caller observes completion | No additional copy charged |
| Combined intermediate | Request-owned zlib output for BCPack | BCPack completion/error | Allocated capacity, including a short decode's unused capacity |
| Scattered destination scratch | Request-owned output when pages lack one writable window | Physical write succeeds/fails, before completion | Reserve full possible output even when a direct window avoids it |
| BCPack records and history | Decoder-owned lane records and 256-block history | Decoder return/error | Both overlap; exact geometry-derived sizes |
| zlib state/window | One reusable thread-local codec instance per worker that uses zlib | Worker exits | Separate persistent codec count; no payload retained |
| BCPack tables | Shared immutable format dictionaries | Process shutdown | Separate persistent shared storage |
| Final title storage | Caller-owned destination; available for CPU/game use | Title frees it and mappings/owners retire | Final backing, not temporary staging |
| Physical sections retained by completion | References to the sections actually written | Alias publication completes | Shared ownership; no duplicate payload allocation |

For combined file requests the input is explicitly released before BCPack and
destination scratch allocations. Admission reserves the larger of:

- compressed input plus intermediate capacity;
- intermediate capacity plus scattered output plus BCPack records/history.

Other compressed file requests reserve input plus scattered output and codec
scratch. Memory sources exclude input storage but still reserve intermediate,
output and BCPack scratch. Raw virtual-address reads need no payload staging;
raw page reads reserve their scatter fallback. Size calculations use request
metadata and the decoder's shared BC-format geometry before execution.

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

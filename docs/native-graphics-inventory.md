# Native graphics producer inventory

Image preparation writes Windows call instructions for five graphics-root sites,
one graphics pipeline site, one graphics signature site and two scalar
graphics state sites,
three graphics array or blend state sites,
two input-assembler binding sites,
two render-target or depth state sites,
two shading hint sites,
fourteen compute-state sites, ten single-record indirect sites, four direct draws,
one enhanced barrier flush, two buffer-copy sites, two texture-copy sites and
two full-target clear sites
into a separate cached PE variant. The loader fills
the host function addresses after mapping and before any title code runs. The
original instruction signatures, executable section bounds, and DIR64 relocation
overlap are checked during preparation. The ABI is documented in
`crates/victory-loader/src/native_render.rs`. These patches are optional and
do not establish that the remaining producers issue Windows operations directly.
Their entry points still enter the compatibility frontend in
`crates/victory-gpu/src/list/thin.rs`; they are not a complete replacement of
resource/descriptor handling with direct Windows interfaces.

The flush at `0x320fd` is reached by the title's group-count guard and
`0x320e0` list initialization path. The replacement passes the producer in
RSI as the second ABI argument. The bridge reads the original group count
and preserves the group pointer for foreign lists. Title counters are reset
by the original code after the call. Deferred Windows lists record only
whether a global flush is needed, or retain the exact buffer registrations
for opt-in scoped barriers. Title helper `0x95e0` emits type-2 groups with
40-byte records. It stores two 32-bit sync fields, two 32-bit access
fields, the resource from the wrapper's `+0x20` field, and the byte
range. `VICTORY_SCOPED_BUFFER_BARRIERS=1` currently accepts only whole
buffer UAV-to-UAV records for exclusive committed buffer registrations
with an existing Windows card copy. The stream captures that copy's ID and
playback retains the matching Windows resource. Other group types, access
patterns, overlapping registrations and stale copy IDs retain the global
wait until their semantics can be established.

The buffer upload helper at `0x4f4210` uses the ring-buffer copy at
`0x4f45d6` and the separately allocated source at `0x4f4a73`. Both target
slot 15 with six original operands. Preparation passes the destination
record and, for the separate allocation, the source record as additional
stack arguments. The bridge applies the original `0x2040` offset selection
and enters typed buffer-copy preparation. The two original continuations
retain their stack restores and source cleanup.

The same upload helper's subresource-copy path at `0x4f455f` uses newer
slot 85 (CopyTextureRegionX). The prepared bridge retains the title's two
copy locations, X/Y offsets and optional source box. The original Z and
flags are zero. The full-resource branch at `0x4f4b3b` uses newer slot 86
with zero flags and retains the existing cleanup jump. Both Windows paths
retain deferred ownership and normal resource-state handling. The current
image cache is revision 18.

`scripts/inventory_native_graphics.py` is a read-only tool for the next inventory.
It requires Python 3.10+ and Capstone (the development installation has 5.0.7).
Pass an x64 PE image and a new `--output` JSON path outside the source tree.
Optional repeated `--seed-rva` values identify already investigated locations;
`--caller-depth` controls how many caller layers are included, from zero to four.

The report records a source SHA-256, tool version, normal and delay imports,
decoded call counts and candidate function/call RVAs. It resolves direct IAT
calls and direct calls through RIP-relative import jump thunks, including
thunks that load an import into a register before jumping. An in-function
register call immediately after a matching IAT load is reported as a candidate
with the load RVA. Another branch could enter that call with a different
value, so these sites still require control-flow analysis. The expanded
inventory is written and awaits the final validation batch.
A displacement such as a familiar graphics vtable slot never proves the object
type or authorizes rewriting the call.

The tool also inventories adjacent pointer-load/comparison/branch sequences
using the cursor/end field offsets of the existing inline-producer patches.
Matching registers and object bases are required. These structural candidates
are separate from graphics seeds: non-graphics containers can use that layout.
This helps locate inline producers that an import-only census cannot identify.

Coverage is deliberately explicit. Only file-backed executable ranges named by
the PE exception/unwind table are decoded. Leaf routines, generated code, inline
command-stream stores, and calls whose targets are loaded earlier into registers
are not completely identified. Linear decoding can include inline data or
unreachable bytes. Candidate selection needs control-flow and ABI validation
before any patch is implemented; raw site counts are not execution counts or
performance measurements.

Keep generated reports local and outside the repository. They contain information
derived from the installed image. This tool never executes or patches that image.

Initial validation passed five synthetic tests covering import/thunk resolution,
delay imports and ordinals, file/executable bounds, structural guard matching,
and rejection of source-tree output. An installed-image run examined 299,257
unwind ranges and 92,353,193 function bytes, with 508 bytes not decoded. It counted
38,504 import calls and identified seven graphics/explicit seed functions plus
one caller layer (24 candidate functions). These are static counts only.

The structural scan found 14 guards in four functions. Two match the existing
graphics-table patch starts; twelve additional guards occur in three functions
whose graphics object types remain unproven. Those three functions are the next
ABI/control-flow investigation targets. Their matches are not new binary patches,
nor evidence of a gameplay performance improvement.

The follow-up source/ABI review identified these as packet-writing command-list
paths. `List::put` and its limits are kept at zero by the compatibility runtime
(`list::tests::every_inline_command_falls_back_to_the_table`), so the packet
branches already reach typed methods. Removing those guard branches alone does
not remove graphics preparation or memory adaptation.

Scalar compute/graphics root-constant entry points now emit packed, stage-specific
updates into the existing recording stream. Adjacent updates share a header,
worker dispatch and draw-state lock, while preserving every value, slot, offset
and ordered overwrite. Other commands and stage changes end the batch. This is
an optimization of the existing frontend; it is not a native recompilation of
the title, and live performance gains remain unmeasured.

The supported binding function at `0x32130` now includes three additional
prepared sites. Its SRV and UAV paths add the loop index to the root slot and
pass the 64-bit address in R8 to vtable slots 44 and 46. The constant-array path
passes the count in R8D, the existing array address in R9, and zero in the fifth
argument slot for vtable slot 40. The loader verifies the full replaced byte
spans and rejects relocation overlap. The UAV span includes its internal
fallback target.

The paired compute binding functions at `0x248c2a0` and `0x248c6b0` now
prepare two descriptor-table paths, an SRV address, a UAV address and a
constant array each. They use the same list object and the slot 35/43/45/39
calling conventions. In both functions the second table path formerly
jumped into the first path's overwritten call, so both are patched together
and the second explicitly resumes at the original loop latch. The two
constant paths retain their distinct array addresses. Both functions also
prepare their pipeline-state and root-signature calls. The title's signature
comparison and store remain in place. The bridge replaces the post-call field
reload and returns its value in RAX.
Validation of the prepared image and in-game bindings
is pending.

The graphics state producer at `0x32520` calls the existing graphics binding
function at `0x32130`. Its graphics pipeline slot 25 uses R14 as the list and
RDX as the PSO. The prepared site at `0x327a2` reaches the shared typed PSO
entry. The slot 34 signature path uses R14 and R15. It retains `0x327bc` as
an alternate entry, so the null-PSO and inline packet branches can skip the
PSO call. Both routes reach the same Windows argument setup before the
signature call and continue at `0x327cb`. The runtime's standard slot is a
no-op because it selects its Windows root signature from the pipeline;
other vtables still receive the original call. This span uses the
graphics/compute state preparation switch.

The same graphics producer prepares the topology packet/fallback at
`0x3258a` (slot 20) and the stencil-reference packet/fallback at `0x32978`
(slot 24). R14 retains the command list and EDX holds the state already
selected by the title. The state comparisons, value selection and tracking
stores lie outside the replacements. The original continuations are
`0x325c0` and `0x329a1`.

Three further state calls use RIP-relative bridge pointers placed in the
skipped topology span. Blend at `0x329ef` retains both nonvolatile pointers
used by the following title copy. Scissor at `0x333fb` still stores the
computed rectangle before calling slot 22. Viewport at `0x3341f` keeps the
original count and pointer for slot 21. The original state bookkeeping
after all three calls remains in place.

The input assembler's index path at `0x32876` uses the index view already
constructed on the stack. Its separate entry at `0x32896` clears the binding
with a null pointer. Vertex binding at `0x32942` passes the already selected
count and array with first slot zero. The title's range and format selection
precede the patches, and dynamic GPU-address resolution stays in the Windows
resource path.

Render-target binding at `0x332f7` keeps both entries into the span, including
the branch from the command-list initialization path. RDX is the count, R8 the
handle array, R9D the range flag and the fifth argument the depth handle pointer.
Depth bounds at `0x33382` preserves the original tracking store and XMM1/XMM2
arguments to the newer vtable's slot 70. Their pointer slots use the skipped
topology and stencil packets, respectively.

Shading rate at `0x3262b` uses the count-independent rate and combiner
pointer already selected by the title and the newer slot 126. Pixel-depth
order at `0x32811` uses its selected byte through newer slot 75. The
compatibility list continues to ignore these hints, and other list types
keep their original calls. No new shading behavior is enabled.

The helpers at `0x2bd5340` and `0x2bda780` use an RSI-owned interface with
unproven type. Its calls at `0x2bd5462`, `0x2bd557f` and `0x2bda947` resemble
dispatch by slot and arguments. Other calls on the same object pass a
small selector and resource pointer to slot 25, and a pointer to slot 12.
Those shapes differ from the command-list pipeline and draw methods, so the
three sites retain their original code until the object type is established.

The render-pass helper at `0x50a5eb0` prepares full-target clears at
`0x50a62c9` (slot 52) and `0x50a6491` (slot 51). The color path retains
the title's selected descriptor and color array. The depth path retains
the descriptor, flags, depth in XMM3 and stencil byte on the stack.
Both bridges supply the original zero rectangle count and null list.
Compatibility lists use the typed clear path and foreign interfaces
receive the original call shape.

Three additional branches in the same upload helper now prepare typed
Windows recording calls. At `0x4f46a5` the title has already resolved
both buffer offsets and the copy length. The call uses a pointer stored
in the skipped standalone-copy bytes. At `0x4f47f4` the volume copy
keeps the dynamic X, Y and Z destination coordinates and has no source
box. At `0x4f499f` the slice copy keeps the chosen source box or null
and sets Z to its original zero. Foreign list interfaces receive the same
original operands. The pass's hint toggles at `0x50a6640` and
`0x50a665c` preserve selector 2 and the original enabled value. The
compatibility list handles that hint with its existing return value of zero.
These five replacements use cache image revision `native-r19`.
Execution and gameplay validation are pending.

Callers of the verified graphics and compute binding functions also exposed
four direct draw sites and eight further single-record indirect sites. The
direct sites use slots 12 and 13 and keep their original stack arguments,
including the signed base vertex. The indirect sites fix the record count
to one and pass no counter. The replacement retains each original offset
calculation, including a site that sets RCX before a RIP-relative instruction
outside the replaced span. Cached compute signatures use the typed
single-record path on both deferred and immediate compatibility lists.
Immediate lists reach it without decoding the signature again.
The direct group is opt-in through
`VICTORY_NATIVE_DIRECT_DRAWS=1`. The indirect group uses the existing
`VICTORY_NATIVE_INDIRECT_DRAWS=1` switch.

That direct group now prepares the compute Dispatch tails at `0x56b1d`
and `0x13e3f6` and the mesh DispatchMesh tail at `0x555e778`. The
compute callers bind through `0x248c2a0` and `0x248c6b0` and share
a prepared target after the first function's return. Their packet paths
and cursor guards retain the original branch. The mesh caller binds
through `0x32520` and preserves both entries into its prepared tail,
with X from ESI and Y and Z both one. All three retain their original
epilogues and jumps. The image revision is `native-r20`. Execution and
gameplay validation are pending.

The inventory now records candidate receiver and vtable loads for indirect
calls and tail jumps in the selected functions. This distinguishes a local
vtable-call shape from an instruction that merely uses the same displacement.
The scan stops at control transfers and tracks partial register clobbers.
Alternate entries and the object's interface still require proof before a
site is eligible for preparation. The new inventory output is unvalidated.

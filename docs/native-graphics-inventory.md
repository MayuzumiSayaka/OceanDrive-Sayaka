# Native graphics producer inventory

The existing loader patches two graphics-table call sites and two indirect-draw
call sites in the supported image. Their ABI and source instructions are pinned
in `crates/victory-loader/src/native_render.rs`. These patches are optional and
do not establish that the remaining producers issue Windows operations directly.
Their entry points still enter the compatibility frontend in
`crates/victory-gpu/src/list/thin.rs`; they are not a complete replacement of
resource/descriptor handling with direct Windows interfaces.

`scripts/inventory_native_graphics.py` is a read-only tool for the next inventory.
It requires Python 3.10+ and Capstone (the development installation has 5.0.7).
Pass an x64 PE image and a new `--output` JSON path outside the source tree.
Optional repeated `--seed-rva` values identify already investigated locations;
`--caller-depth` controls how many caller layers are included, from zero to four.

The report records a source SHA-256, tool version, normal and delay imports,
decoded call counts and candidate function/call RVAs. It resolves direct IAT
calls and direct calls through RIP-relative import jump thunks. Calls through
memory or registers remain unresolved unless their import is actually known.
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

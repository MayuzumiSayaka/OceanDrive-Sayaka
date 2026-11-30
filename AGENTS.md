# Ocean Drive development rules

- Do not add redundant runtime verification or defensive checks around invariants the port already guarantees. Establish the invariant where the state is created or changed, and let hot-path callers rely on it.
- Keep buffer and texture refresh correct by construction. Record writes and remaps where they occur, invalidate the affected ranges, and order required copies before their first GPU use. Reuse known-current state across passes and submission batches until a relevant event changes it.
- Apply this rule throughout the port, especially in draw, dispatch, refresh, and upload paths. When removing an existing check, trace the producers that can change the state and enforce the invariant there. Work that can write to unknown ranges must publish its effects or end the scope in which earlier results are valid.

//! Per-shader three-tier optimization rule table (`by_hash`).
//!
//! Keyed by `(code_len, fnv1a_64)`:
//! 1. Pre-decode GFX10 machine code patches (`CodePatch` / `patched_code`).
//! 2. Per-shader opt-in lowering [`Rules`] flags (`rules_for`).
//! 3. Whole-shader override hook when a bespoke DXIL replacement exists.

use crate::native::NativeProgram;

/// FNV-1a 64-bit hash over raw GFX10 shader machine code bytes.
#[inline]
pub const fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    let mut i = 0;
    while i < bytes.len() {
        hash ^= bytes[i] as u64;
        hash = hash.wrapping_mul(0x0100_0000_01b3);
        i += 1;
    }
    hash
}

#[derive(Clone, Copy, Debug)]
pub struct CodePatch {
    pub offset: usize,
    pub expected: &'static [u8],
    pub replacement: &'static [u8],
    pub wave32_only: bool,
}

#[derive(Clone, Copy, Debug)]
pub struct Rules {
    pub code_len: usize,
    pub own_barriers: bool,
    pub counted_views: bool,
    pub ordered_views: bool,
    pub batched_lane_reads: bool,
    pub exchanged_adds: bool,
    pub half_wave_lds: bool,
    pub idle_lds_reads: bool,
    pub stripped_gone: bool,
    pub chosen_samplers: bool,
    pub defrag_scan: bool,
    pub patches: &'static [CodePatch],
    pub whole_override: Option<fn(&NativeProgram) -> Option<Vec<u8>>>,
}

impl Rules {
    pub const fn empty() -> Self {
        Self {
            code_len: 0,
            own_barriers: false,
            counted_views: false,
            ordered_views: false,
            batched_lane_reads: false,
            exchanged_adds: false,
            half_wave_lds: false,
            idle_lds_reads: false,
            stripped_gone: false,
            chosen_samplers: false,
            defrag_scan: false,
            patches: &[],
            whole_override: None,
        }
    }
}

pub static DEFAULT_RULES: Rules = Rules::empty();

/// Sorted ascending by `fnv1a_64` hash for O(log n) lookup.
pub static TABLE: &[(u64, Rules)] = &[
    // Example rule slot for transmission tile wave-append shader (2112 bytes).
    (
        0x377a_8d97_4fb8_631f,
        Rules {
            code_len: 2112,
            own_barriers: true,
            ..Rules::empty()
        },
    ),
];

#[inline]
pub fn rules_for(hash: u64) -> &'static Rules {
    TABLE
        .binary_search_by_key(&hash, |&(h, _)| h)
        .map(|i| &TABLE[i].1)
        .unwrap_or(&DEFAULT_RULES)
}

#[inline]
pub fn rules_for_program(code_len: usize, hash: u64) -> &'static Rules {
    let r = rules_for(hash);
    if r.code_len == 0 || r.code_len == code_len {
        r
    } else {
        &DEFAULT_RULES
    }
}

pub fn apply_patches(code: &mut [u8], patches: &[CodePatch], wave32_host: bool) -> usize {
    let mut applied = 0;
    for patch in patches {
        if patch.wave32_only && !wave32_host {
            continue;
        }
        let end = patch.offset.saturating_add(patch.expected.len());
        if patch.expected.len() != patch.replacement.len() || end > code.len() {
            continue;
        }
        if &code[patch.offset..end] == patch.expected {
            code[patch.offset..end].copy_from_slice(patch.replacement);
            applied += 1;
        }
    }
    applied
}

impl NativeProgram {
    /// Apply pre-decode GFX10 code patches for this shader's `(code_len, fnv1a_64)` entry.
    pub fn apply_hash_patches(&mut self, wave32_host: bool) -> &'static Rules {
        let hash = fnv1a_64(&self.code);
        let rules = rules_for_program(self.code.len(), hash);
        if !rules.patches.is_empty() {
            let _ = apply_patches(&mut self.code, rules.patches, wave32_host);
        }
        rules
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn table_is_sorted_and_binary_search_finds_entries() {
        for w in TABLE.windows(2) {
            assert!(w[0].0 < w[1].0, "by_hash::TABLE must stay strictly sorted");
        }
        let hit = rules_for(0x377a_8d97_4fb8_631f);
        assert!(hit.own_barriers);
        assert_eq!(hit.code_len, 2112);

        let wrong_len = rules_for_program(1024, 0x377a_8d97_4fb8_631f);
        assert!(!wrong_len.own_barriers);

        let miss = rules_for(0xdead_beef_cafe_babe);
        assert!(!miss.own_barriers);
    }

    #[test]
    fn applies_pre_decode_gfx10_patches_only_when_expected_bytes_and_wave_match() {
        let patch = CodePatch {
            offset: 4,
            expected: &[0x80, 0x14, 0xa4, 0x7d],
            replacement: &[0x0a, 0x15, 0xa4, 0x7d],
            wave32_only: true,
        };
        let orig = [0u8, 1, 2, 3, 0x80, 0x14, 0xa4, 0x7d, 9, 10];
        let mut buf = orig;
        assert_eq!(apply_patches(&mut buf, &[patch], false), 0);
        assert_eq!(buf, orig);

        assert_eq!(apply_patches(&mut buf, &[patch], true), 1);
        assert_eq!(&buf[4..8], &[0x0a, 0x15, 0xa4, 0x7d]);

        // Re-applying fails safely because expected bytes no longer match.
        assert_eq!(apply_patches(&mut buf, &[patch], true), 0);
    }
}

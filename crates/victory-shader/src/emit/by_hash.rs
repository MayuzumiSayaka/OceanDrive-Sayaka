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
    /// Apply pre-decode GFX10 water patches that match `(code.len(), fnv1a_64(&code))`
    /// before `water_light_writers` mutates instruction words.
    pub fn apply_water_fnv_patches(&mut self, wave32_host: bool) -> usize {
        let len = self.code.len();
        let hash = fnv1a_64(&self.code);
        apply_fnv_patches(&mut self.code, len, hash, wave32_host)
    }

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

/// Byte-range GFX10 machine-code patch indexed by `(code_len, fnv1a_64)`.
#[derive(Clone, Copy, Debug)]
struct FnvPatch {
    from: usize,
    to: usize,
    words: &'static [u32],
    wave32_only: bool,
}

const S_NOP: u32 = 0xBF80_0000;

/// Water dark-blocks fixes ported from upstream `by_hash/code.rs`:
/// - `CS_TV_Tiled` (`5dc3b25986622949`, len 14528)
/// - `TV_Tiled_LocalLights` (`6f225b641c5b0708`, len 22592)
/// - `CS_TransmissionVolumetrics` (`6871d6e4b3ac9a10`, len 44800)
/// - `CS_TransmissionVolumetrics_VolumePortalsOnly` (`a10179ab7eda0dc3`, len 44032)
/// - `VS_WaterResolveTiled_Variant` (`24abbd85477b8da6`, len 704)
const WATER_FNV_TABLE: &[(usize, u64, &[FnvPatch])] = &[
    (
        14528,
        0xdd96_a4a9_16a1_62b7,
        &[FnvPatch { from: 0x224, to: 0x228, words: &[S_NOP], wave32_only: false }],
    ),
    (
        22592,
        0x8ea4_3934_218a_8a8f,
        &[
            FnvPatch { from: 0x238, to: 0x23c, words: &[S_NOP], wave32_only: false },
            FnvPatch {
                from: 0x3030,
                to: 0x3044,
                words: &[0xBED8_0300, 0xBF82_0002, 0xBED8_0306],
                wave32_only: true,
            },
        ],
    ),
    (
        44800,
        0x19f9_5310_bb6c_3a94,
        &[
            FnvPatch { from: 0x1c0, to: 0x1c4, words: &[S_NOP], wave32_only: false },
            FnvPatch { from: 0x58b8, to: 0x58bc, words: &[S_NOP], wave32_only: false },
        ],
    ),
    (
        44032,
        0x3167_8bb5_96b1_579e,
        &[
            FnvPatch { from: 0x1c0, to: 0x1c4, words: &[S_NOP], wave32_only: false },
            FnvPatch { from: 0x5728, to: 0x572c, words: &[S_NOP], wave32_only: false },
        ],
    ),
    (
        704,
        0x38bf_6bf8_a176_2414,
        &[FnvPatch {
            from: 0x1a4,
            to: 0x1dc,
            words: &[
                0x7E0A_540F,
                0x7E02_0D01,
                0x7E04_0D02,
                0x2C06_0682,
                0x1608_0686,
                0x4C06_0900,
                0x7E08_540E,
                0x4A06_0681,
                0x2C06_0681,
                0x3606_0682,
                0x4A00_0700,
                0x0E08_08FF,
                0x4380_0000,
            ],
            wave32_only: false,
        }],
    ),
];

fn apply_fnv_patches(code: &mut [u8], len: usize, hash: u64, wave32_host: bool) -> usize {
    let Some((_, _, patches)) = WATER_FNV_TABLE.iter().find(|&&(l, h, _)| l == len && h == hash) else {
        return 0;
    };
    let mut applied = 0;
    for p in *patches {
        if p.wave32_only && !wave32_host {
            continue;
        }
        if p.from >= p.to || p.to > code.len() || (p.to - p.from) % 4 != 0 || p.words.len() * 4 > p.to - p.from {
            continue;
        }
        let mut cursor = p.from;
        for &w in p.words {
            code[cursor..cursor + 4].copy_from_slice(&w.to_le_bytes());
            cursor += 4;
        }
        while cursor < p.to {
            code[cursor..cursor + 4].copy_from_slice(&S_NOP.to_le_bytes());
            cursor += 4;
        }
        applied += 1;
    }
    applied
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

    #[test]
    fn water_fnv_patches_apply_and_pad_trailing_nops() {
        // VS_WaterResolveTiled_Variant entry: 704 bytes, 13 words written into a 14-word range.
        let mut code = vec![0u8; 704];
        assert_eq!(apply_fnv_patches(&mut code, 704, 0x38bf_6bf8_a176_2414, false), 1);
        assert_eq!(u32::from_le_bytes(code[0x1a4..0x1a8].try_into().unwrap()), 0x7E0A_540F);
        assert_eq!(u32::from_le_bytes(code[0x1d4..0x1d8].try_into().unwrap()), 0x4380_0000);
        assert_eq!(u32::from_le_bytes(code[0x1d8..0x1dc].try_into().unwrap()), S_NOP);

        // TV_Tiled_LocalLights has one every-host patch and one wave32-only patch.
        let mut local_w64 = vec![0u8; 22592];
        assert_eq!(apply_fnv_patches(&mut local_w64, 22592, 0x8ea4_3934_218a_8a8f, false), 1);
        let mut local_w32 = vec![0u8; 22592];
        assert_eq!(apply_fnv_patches(&mut local_w32, 22592, 0x8ea4_3934_218a_8a8f, true), 2);
        assert_eq!(u32::from_le_bytes(local_w32[0x3030..0x3034].try_into().unwrap()), 0xBED8_0300);
        assert_eq!(u32::from_le_bytes(local_w32[0x303c..0x3040].try_into().unwrap()), S_NOP);
        assert_eq!(u32::from_le_bytes(local_w32[0x3040..0x3044].try_into().unwrap()), S_NOP);
    }
}

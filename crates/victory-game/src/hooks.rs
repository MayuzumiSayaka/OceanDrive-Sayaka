//! Build-verified function detours, `Pieces` GPU-address rewriting,
//! stream-budget clamping, and frame-rate cap overrides.

pub const SERIES_X_STREAM_BUDGET_MB: u32 = 6236;
pub const SERIES_S_STREAM_BUDGET_MB: u32 = 3977;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DetourKind {
    PiecesAlloc,
    PiecesLookup,
    StreamBudget,
    FrameRateCap,
}

#[derive(Clone, Copy, Debug)]
pub struct DetourSpec {
    pub kind: DetourKind,
    pub rva: u32,
    pub prologue: &'static [u8],
}

impl DetourSpec {
    /// Verify expected prologue signature at the image RVA before applying a binary detour.
    #[inline]
    pub fn matches_prologue(&self, image: &[u8]) -> bool {
        let start = self.rva as usize;
        let end = start.saturating_add(self.prologue.len());
        end <= image.len() && &image[start..end] == self.prologue
    }
}

/// Pieces address-load offset translation (`+0x18` title field -> `+0x38` GPU-resident address).
pub const PIECE_TITLE_GPU_ADDR_OFFSET: usize = 0x18;
pub const PIECE_HOST_GPU_ADDR_OFFSET: usize = 0x38;

#[inline]
pub fn rewrite_piece_addr_offset(disp: usize) -> usize {
    if disp == PIECE_TITLE_GPU_ADDR_OFFSET {
        PIECE_HOST_GPU_ADDR_OFFSET
    } else {
        disp
    }
}

/// Clamp or override the title's console streaming budget (MB).
#[inline]
pub fn effective_stream_budget_mb(console_default_mb: u32, override_mb: Option<u32>) -> u32 {
    match override_mb {
        Some(v) if v >= 512 => v.min(console_default_mb.max(v)),
        _ => console_default_mb,
    }
}

pub fn stream_budget_override_from_env() -> Option<u32> {
    std::env::var("VICTORY_STREAM_BUDGET_MB")
        .ok()
        .and_then(|v| v.trim().parse::<u32>().ok())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FpsCap {
    Uncapped,
    Fps30,
    Fps40,
    Fps60,
}

impl FpsCap {
    pub fn from_env() -> Self {
        match std::env::var("VICTORY_FPS_CAP")
            .ok()
            .and_then(|v| v.trim().parse::<u32>().ok())
        {
            Some(30) => Self::Fps30,
            Some(40) => Self::Fps40,
            Some(60) => Self::Fps60,
            _ => Self::Uncapped,
        }
    }

    #[inline]
    pub const fn frame_interval_us(self) -> u64 {
        match self {
            Self::Uncapped => 0,
            Self::Fps30 => 33_333,
            Self::Fps40 => 25_000,
            Self::Fps60 => 16_667,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prologue_signature_must_match_exact_rva_bytes() {
        let image = [0u8, 0x90, 0x48, 0x89, 0x5c, 0x24, 0x08, 0xc3];
        let spec = DetourSpec {
            kind: DetourKind::StreamBudget,
            rva: 2,
            prologue: &[0x48, 0x89, 0x5c, 0x24, 0x08],
        };
        assert!(spec.matches_prologue(&image));
        let bad = DetourSpec { rva: 1, ..spec };
        assert!(!bad.matches_prologue(&image));
        let oob = DetourSpec { rva: 6, ..spec };
        assert!(!oob.matches_prologue(&image));
    }

    #[test]
    fn piece_offset_and_fps_cap_values() {
        assert_eq!(rewrite_piece_addr_offset(0x18), 0x38);
        assert_eq!(rewrite_piece_addr_offset(0x20), 0x20);
        assert_eq!(effective_stream_budget_mb(SERIES_S_STREAM_BUDGET_MB, Some(2000)), 2000);
        assert_eq!(FpsCap::Fps30.frame_interval_us(), 33_333);
        assert_eq!(FpsCap::Fps40.frame_interval_us(), 25_000);
        assert_eq!(FpsCap::Fps60.frame_interval_us(), 16_667);
    }
}

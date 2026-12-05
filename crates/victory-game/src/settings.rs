//! Mapping of the title's `0x6F8`-byte `frame_settings_mgr_apply` configuration block.
//!
//! Provides typed field descriptors ([`Setting`], [`Kind`], [`Target`]) and
//! `options.ini` persistence so graphics, upscaler, frame generation, and Reflex
//! settings can be inspected and modified live.

use std::fmt::Write;
use std::path::Path;

pub const SETTINGS_BLOCK_SIZE: usize = 0x6F8;
pub const PROFILE_OFFSET: usize = 0x10;
pub const SYSTEM_OFFSET: usize = 0x450;
pub const GRAPHICS_OFFSET: usize = 0x460;
pub const ADVANCED_GRAPHICS_OFFSET: usize = 0x4E0;
pub const VIDEO_OFFSET: usize = 0x628;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Section {
    Profile,
    System,
    Graphics,
    AdvancedGraphics,
    Video,
}

impl Section {
    #[inline]
    pub const fn base_offset(self) -> usize {
        match self {
            Self::Profile => PROFILE_OFFSET,
            Self::System => SYSTEM_OFFSET,
            Self::Graphics => GRAPHICS_OFFSET,
            Self::AdvancedGraphics => ADVANCED_GRAPHICS_OFFSET,
            Self::Video => VIDEO_OFFSET,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Bool,
    U32Enum(&'static [(&'static str, u32)]),
    F32Range { min_bits: u32, max_bits: u32 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Target {
    TitleBlock { section: Section, rel_offset: usize },
    HostEnv(&'static str),
}

#[derive(Clone, Copy, Debug)]
pub struct Setting {
    pub key: &'static str,
    pub label: &'static str,
    pub kind: Kind,
    pub target: Target,
}

pub const UPSCALER_VALUES: &[(&str, u32)] = &[("Off", 0), ("DLSS", 1), ("FSR", 2)];
pub const FRAMEGEN_VALUES: &[(&str, u32)] = &[("Off", 0), ("DLSS-FG", 1), ("FSR-FG", 2)];
pub const QUALITY_VALUES: &[(&str, u32)] = &[("Low", 0), ("Medium", 1), ("High", 2), ("Ultra", 3)];

pub const DESCRIPTORS: &[Setting] = &[
    Setting {
        key: "upscaler",
        label: "Upscaler",
        kind: Kind::U32Enum(UPSCALER_VALUES),
        target: Target::HostEnv("VICTORY_DLSS"),
    },
    Setting {
        key: "framegen",
        label: "Frame Generation",
        kind: Kind::U32Enum(FRAMEGEN_VALUES),
        target: Target::HostEnv("VICTORY_FRAMEGEN"),
    },
    Setting {
        key: "reflex",
        label: "NVIDIA Reflex",
        kind: Kind::Bool,
        target: Target::TitleBlock { section: Section::System, rel_offset: 0x04 },
    },
    Setting {
        key: "sharpening",
        label: "Sharpening",
        kind: Kind::F32Range {
            min_bits: 0.0f32.to_bits(),
            max_bits: 1.0f32.to_bits(),
        },
        target: Target::TitleBlock { section: Section::Graphics, rel_offset: 0x10 },
    },
    Setting {
        key: "shadow_quality",
        label: "Shadow Quality",
        kind: Kind::U32Enum(QUALITY_VALUES),
        target: Target::TitleBlock { section: Section::AdvancedGraphics, rel_offset: 0x08 },
    },
    Setting {
        key: "present_interval",
        label: "VSync Interval",
        kind: Kind::U32Enum(&[("Off", 0), ("On", 1)]),
        target: Target::TitleBlock { section: Section::Video, rel_offset: 0x00 },
    },
];

/// Read a `u32` setting inside a raw `0x6F8`-byte settings buffer.
#[inline]
pub fn read_u32(block: &[u8; SETTINGS_BLOCK_SIZE], section: Section, rel_offset: usize) -> Option<u32> {
    let at = section.base_offset().checked_add(rel_offset)?;
    let bytes: [u8; 4] = block.get(at..at + 4)?.try_into().ok()?;
    Some(u32::from_le_bytes(bytes))
}

/// Write a `u32` setting inside a raw `0x6F8`-byte settings buffer.
#[inline]
pub fn write_u32(
    block: &mut [u8; SETTINGS_BLOCK_SIZE],
    section: Section,
    rel_offset: usize,
    value: u32,
) -> bool {
    let Some(at) = section.base_offset().checked_add(rel_offset) else {
        return false;
    };
    let Some(dst) = block.get_mut(at..at + 4) else {
        return false;
    };
    dst.copy_from_slice(&value.to_le_bytes());
    true
}

/// Serialize key=value pairs in INI format for `data/options.ini`.
pub fn format_ini(pairs: &[(&str, &str)]) -> String {
    let mut out = String::from("[Options]\n");
    for &(k, v) in pairs {
        let _ = writeln!(out, "{k}={v}");
    }
    out
}

pub fn save_ini(path: &Path, pairs: &[(&str, &str)]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::write(path, format_ini(pairs))
}

pub fn load_ini(path: &Path) -> std::io::Result<Vec<(String, String)>> {
    let text = std::fs::read_to_string(path)?;
    Ok(parse_ini(&text))
}

pub fn parse_ini(text: &str) -> Vec<(String, String)> {
    text.lines()
        .filter_map(|line| {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('[') || trimmed.starts_with(';') || trimmed.starts_with('#') {
                return None;
            }
            let (k, v) = trimmed.split_once('=')?;
            Some((k.trim().to_owned(), v.trim().to_owned()))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_sections_fit_0x6f8_block_and_round_trip() {
        assert_eq!(PROFILE_OFFSET, 0x10);
        assert_eq!(SYSTEM_OFFSET, 0x450);
        assert_eq!(GRAPHICS_OFFSET, 0x460);
        assert_eq!(ADVANCED_GRAPHICS_OFFSET, 0x4E0);
        assert_eq!(VIDEO_OFFSET, 0x628);

        let mut block = [0u8; SETTINGS_BLOCK_SIZE];
        assert!(write_u32(&mut block, Section::AdvancedGraphics, 0x08, 3));
        assert_eq!(read_u32(&block, Section::AdvancedGraphics, 0x08), Some(3));
        assert!(!write_u32(&mut block, Section::Video, 0x200, 1));
    }

    #[test]
    fn ini_round_trip() {
        let ini = format_ini(&[("upscaler", "FSR"), ("framegen", "DLSS-FG")]);
        assert_eq!(
            parse_ini(&ini),
            vec![
                ("upscaler".to_owned(), "FSR".to_owned()),
                ("framegen".to_owned(), "DLSS-FG".to_owned())
            ]
        );
    }
}

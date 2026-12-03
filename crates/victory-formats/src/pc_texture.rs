//! Native DDS upload geometry for offline-converted textures.
//! Geometry metadata and exact CPU reconstruction helpers. Source files and
//! final backing ownership belong to the caller.

use crate::texture::{Desc, Dimension, Swizzle};

pub mod source;
pub mod restore;

pub const CACHE_DOMAIN: &[u8] = b"OceanDrive-PC-texture-v1\0";
/// The format-specific key hashes this domain, the legacy 32-byte source key,
/// and the exact DXGI format as a little-endian u32.
pub const FORMAT_CACHE_DOMAIN: &[u8] = b"OceanDrive-PC-texture-format-v2\0";

pub fn geometry(format: u32) -> Option<(u32, u32)> {
    Some(match format {
        2 => (16, 1),
        10 | 11 | 16 => (8, 1),
        28 | 29 | 34 | 41 | 87 | 91 => (4, 1),
        49 | 54 => (2, 1),
        61 | 65 => (1, 1),
        71 | 72 | 80 | 81 => (8, 4),
        74 | 75 | 77 | 78 | 83 | 84 | 95 | 96 | 98 | 99 => (16, 4),
        _ => return None,
    })
}

pub fn supports_native_layout(desc: &Desc) -> bool {
    desc.samples == 1 && (desc.dimension == Dimension::Tex2d
        || desc.dimension == Dimension::Tex3d && desc.mips == 1 && desc.block == 1
            && desc.swizzle == Swizzle::SW_4KB_S)
}

/// Stable, versioned key material; callers append the complete tiled snapshot
/// to a BLAKE3 hash. A geometry match alone never establishes asset identity.
pub fn identity(desc: &Desc) -> [u8; 44] {
    let mut key = [0u8; 44];
    for (i, value) in [1, match desc.dimension { Dimension::Tex1d => 1, Dimension::Tex2d => 2, Dimension::Tex3d => 3 },
        desc.width, desc.height, desc.depth, desc.mips, desc.element_bytes, desc.block, desc.samples, desc.swizzle.0, 0]
        .into_iter().enumerate() {
        key[i * 4..i * 4 + 4].copy_from_slice(&u32::to_le_bytes(value));
    }
    key
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Part {
    pub offset: u64,
    pub row_bytes: usize,
    pub rows: usize,
}

#[derive(Debug, Clone, Copy)]
pub struct Dds {
    desc: Desc,
    pub format: u32,
    // At most 15 mips for the admitted 16,384-texel dimensions. The
    // terminal entry is the full byte stride between array slices.
    mip_offsets: [u64; 16],
}

impl Dds {
    /// Validate once when a converted file is opened. No payload allocation and
    /// no title-sized metadata vectors are necessary to describe its rows.
    pub fn parse(header: &[u8; 148], desc: &Desc, file_bytes: u64) -> Option<Self> {
        let word = |at| u32::from_le_bytes(header[at..at + 4].try_into().unwrap());
        let volume = desc.dimension == Dimension::Tex3d;
        let shape_matches = if volume {
            (word(132), word(140), word(24)) == (4, 1, desc.depth)
                && desc.width <= 2048 && desc.height <= 2048
                && word(8) & 0x800000 != 0 && word(112) & 0x200000 != 0
        } else {
            (word(132), word(140)) == (3, desc.depth)
        };
        if &header[..4] != b"DDS " || word(4) != 124 || word(76) != 32 || word(80) != 4
            || &header[84..88] != b"DX10" || word(136) != 0 || !shape_matches || !supports_native_layout(desc)
            || desc.width == 0 || desc.height == 0 || desc.depth == 0
            || desc.width > 16384 || desc.height > 16384 || desc.depth > 2048
            || desc.mips == 0 || desc.mips > 32 - desc.width.max(desc.height).leading_zeros()
            || (word(16), word(12), word(28)) != (desc.width, desc.height, desc.mips)
            || geometry(word(128)) != Some((desc.element_bytes, desc.block)) {
            return None;
        }
        let mut dds = Self { desc: *desc, format: word(128), mip_offsets: [0; 16] };
        for mip in 0..desc.mips {
            let (row, rows) = dds.mip(mip);
            dds.mip_offsets[mip as usize + 1] = dds.mip_offsets[mip as usize] + row as u64 * rows as u64;
        }
        let bytes = dds.mip_offsets[desc.mips as usize].checked_mul(u64::from(desc.depth))?.checked_add(148)?;
        (bytes == file_bytes).then_some(dds)
    }

    fn mip(&self, mip: u32) -> (usize, usize) {
        let row = (self.desc.width >> mip).max(1).div_ceil(self.desc.block) as usize * self.desc.element_bytes as usize;
        let rows = (self.desc.height >> mip).max(1).div_ceil(self.desc.block) as usize;
        (row, rows)
    }

    pub fn payload_bytes(&self) -> u64 {
        self.mip_offsets[self.desc.mips as usize] * u64::from(self.desc.depth)
    }

    pub fn part(&self, mip: u32, slice: u32) -> Option<Part> {
        if mip >= self.desc.mips || slice >= self.desc.depth { return None; }
        let prior = self.mip_offsets[mip as usize];
        let slice_bytes = self.mip_offsets[self.desc.mips as usize];
        let (row_bytes, rows) = self.mip(mip);
        Some(Part { offset: 148 + u64::from(slice) * slice_bytes + prior, row_bytes, rows })
    }

    /// Windows copies each array slice separately and a single-mip volume
    /// as one footprint with equally pitched rows across all depth slices.
    pub fn upload_part(&self, mip: u32, slice: u32) -> Option<(Part, u32)> {
        let mut part = self.part(mip, slice)?;
        let depth = if self.desc.dimension == Dimension::Tex3d {
            if slice != 0 { return None; }
            self.desc.depth
        } else { 1 };
        part.rows *= depth as usize;
        Some((part, depth))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::texture::Swizzle;

    #[test]
    fn array_mip_offsets_preserve_odd_bc_dimensions_and_reject_wrong_files() {
        let desc = Desc { dimension: Dimension::Tex2d, width: 9, height: 5, depth: 2,
            mips: 3, element_bytes: 16, block: 4, samples: 1, swizzle: Swizzle::SW_4KB_S };
        let mut header = [0u8; 148];
        header[..4].copy_from_slice(b"DDS ");
        header[84..88].copy_from_slice(b"DX10");
        for (at, value) in [(4, 124u32), (76, 32), (80, 4), (132, 3), (128, 99),
            (16, 9), (12, 5), (28, 3), (140, 2)] {
            header[at..at + 4].copy_from_slice(&value.to_le_bytes());
        }
        let dds = Dds::parse(&header, &desc, 404).unwrap();
        assert_eq!(dds.part(0, 0), Some(Part { offset: 148, row_bytes: 48, rows: 2 }));
        assert_eq!(dds.part(1, 0).unwrap().offset, 244);
        assert_eq!(dds.part(0, 1).unwrap().offset, 276);
        assert!(dds.part(3, 0).is_none());
        assert!(Dds::parse(&header, &desc, 403).is_none());
        assert!(Dds::parse(&header, &Desc { width: 8, ..desc }, 404).is_none());
        header[128..132].copy_from_slice(&71u32.to_le_bytes());
        assert!(Dds::parse(&header, &desc, 404).is_none());
        assert_ne!(identity(&desc), identity(&Desc { swizzle: Swizzle::SW_64KB_D, ..desc }));
    }
}

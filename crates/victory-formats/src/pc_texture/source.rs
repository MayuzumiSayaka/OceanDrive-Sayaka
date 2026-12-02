//! Stream-load provenance for converted textures. Records map a decoded source
//! chunk's bytes to a portion of one tiled texture and its converted DDS key.
//! No file paths, asset names, pointers or payload bytes belong in this format.

pub const HASH_DOMAIN: &[u8] = b"OceanDrive-decoded-source-v1\0";
pub const RECORD_BYTES: usize = 128;
pub const HEADER: [u8; 16] = *b"ODPCSRC\0\x01\0\0\0\x80\0\0\0";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Segment {
    pub chunk_hash: [u8; 32],
    pub chunk_bytes: u32,
    pub chunk_offset: u32,
    pub texture_offset: u32,
    pub bytes: u32,
    pub tiled_bytes: u32,
    pub identity: [u8; 44],
    pub converted_key: [u8; 32],
}

impl Segment {
    pub fn encode(&self) -> [u8; RECORD_BYTES] {
        let mut out = [0u8; RECORD_BYTES];
        out[..32].copy_from_slice(&self.chunk_hash);
        for (i, word) in [self.chunk_bytes, self.chunk_offset, self.texture_offset, self.bytes, self.tiled_bytes].into_iter().enumerate() {
            out[32 + i * 4..36 + i * 4].copy_from_slice(&word.to_le_bytes());
        }
        out[52..96].copy_from_slice(&self.identity);
        out[96..].copy_from_slice(&self.converted_key);
        out
    }

    /// External metadata is validated once, before any lookup relies on it.
    pub fn decode(bytes: &[u8; RECORD_BYTES]) -> Option<Self> {
        let word = |at| u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap());
        let segment = Self {
            chunk_hash: bytes[..32].try_into().unwrap(),
            chunk_bytes: word(32), chunk_offset: word(36), texture_offset: word(40),
            bytes: word(44), tiled_bytes: word(48), identity: bytes[52..96].try_into().unwrap(),
            converted_key: bytes[96..].try_into().unwrap(),
        };
        if segment.bytes == 0 || segment.chunk_offset.checked_add(segment.bytes)? > segment.chunk_bytes
            || segment.texture_offset.checked_add(segment.bytes)? > segment.tiled_bytes {
            return None;
        }
        Some(segment)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn source_segments_round_trip_without_payload_or_process_addresses() {
        let segment = Segment { chunk_hash: [1; 32], chunk_bytes: 65536, chunk_offset: 17,
            texture_offset: 65536, bytes: 1234, tiled_bytes: 131072, identity: [2; 44], converted_key: [3; 32] };
        let encoded = segment.encode();
        assert_eq!(Segment::decode(&encoded), Some(segment));
        assert_eq!(HEADER.len(), 16);
        assert_eq!(&encoded[32..36], &65536u32.to_le_bytes());
    }

    #[test]
    fn external_source_ranges_reject_out_of_bounds_overflow_and_empty_segments() {
        let mut segment = Segment { chunk_hash: [0; 32], chunk_bytes: 32, chunk_offset: 16,
            texture_offset: 8, bytes: 16, tiled_bytes: 24, identity: [0; 44], converted_key: [0; 32] };
        assert!(Segment::decode(&segment.encode()).is_some());
        segment.bytes = 17;
        assert!(Segment::decode(&segment.encode()).is_none());
        segment.bytes = 0;
        assert!(Segment::decode(&segment.encode()).is_none());
        segment.bytes = 16;
        segment.chunk_offset = u32::MAX - 3;
        assert!(Segment::decode(&segment.encode()).is_none());
        segment.chunk_offset = 16;
        segment.texture_offset = u32::MAX - 3;
        assert!(Segment::decode(&segment.encode()).is_none());
    }
}

//! Stream-load provenance for converted textures. Records map a decoded source
//! chunk's bytes to a portion of one tiled texture and its converted DDS key.
//! No file paths, asset names, pointers or payload bytes belong in this format.

pub const HASH_DOMAIN: &[u8] = b"OceanDrive-decoded-source-v1\0";
pub const RECORD_BYTES: usize = 128;
pub const HEADER: [u8; 16] = *b"ODPCSRC\0\x01\0\0\0\x80\0\0\0";
pub const FORMAT_HEADER: [u8; 16] = *b"ODPCSRC\0\x02\0\0\0\x80\0\0\0";
/// Same record layout as the decoded index, with a separate hash domain and
/// only records that cover the entire decoded request.
pub const PACKED_HEADER: [u8; 16] = *b"ODPCPKD\0\x01\0\0\0\x80\0\0\0";
/// Version 2 adds the encoded byte count and codec to each packed record.
pub const PACKED_SHAPED_HEADER: [u8; 16] = *b"ODPCPKD\0\x02\0\0\0\x88\0\0\0";
pub const PACKED_FORMAT_HEADER: [u8; 16] = *b"ODPCPKD\0\x03\0\0\0\x88\0\0\0";
pub const PACKED_SHAPED_BYTES: usize = RECORD_BYTES + 8;
pub const PACKED_HASH_DOMAIN: &[u8] = b"OceanDrive-packed-source-v1\0";
pub const SORTED_HEADER: [u8; 16] = *b"ODPCSRC\0\x03\0\0\0\x80\0\0\0";
pub const SORTED_PACKED_HEADER: [u8; 16] = *b"ODPCPKD\0\x04\0\0\0\x80\0\0\0";
/// Version 5 permits multiple records to supply one packed chunk.
pub const SEGMENTED_PACKED_HEADER: [u8; 16] = *b"ODPCPKD\0\x05\0\0\0\x80\0\0\0";
pub const SORTED_PACKED_PREFIX: usize = 32;
pub const MAX_SORTED_INDEX: u64 = 512 << 20;
pub const MAX_CHUNK_BYTES: usize = 4 << 20;
pub const MAX_TILED_BYTES: usize = 64 << 20;

/// The last layout word is reserved in legacy files and stores the declared
/// DXGI format in the format-aware index. The tiled content key is unchanged.
pub fn format_identity(mut identity: [u8; 44], format: u32) -> [u8; 44] {
    identity[40..44].copy_from_slice(&format.to_le_bytes());
    identity
}

pub fn declared_format(identity: &[u8; 44]) -> Option<u32> {
    let format = u32::from_le_bytes(identity[40..44].try_into().unwrap());
    (format != 0).then_some(format)
}

pub fn valid_format(identity: &[u8; 44]) -> bool {
    let element = u32::from_le_bytes(identity[24..28].try_into().unwrap());
    let block = u32::from_le_bytes(identity[28..32].try_into().unwrap());
    declared_format(identity).and_then(super::geometry) == Some((element, block))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PackedShape {
    pub encoded: u32,
    pub codec: u8,
}

impl PackedShape {
    pub fn encode(self) -> [u8; 8] {
        let mut bytes = [0; 8];
        bytes[..4].copy_from_slice(&self.encoded.to_le_bytes());
        bytes[4] = self.codec;
        bytes
    }

    pub fn decode(bytes: [u8; 8]) -> Option<Self> {
        let encoded = u32::from_le_bytes(bytes[..4].try_into().unwrap());
        let codec = bytes[4];
        (encoded != 0 && matches!(codec, 1 | 2 | 6 | 8 | 10 | 12 | 14)
            && bytes[5..] == [0; 3]).then_some(Self { encoded, codec })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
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

const _: () = assert!(std::mem::size_of::<Segment>() == RECORD_BYTES);

/// Packed-source admission key, stored after the sorted segments. A separate
/// table keeps all segments contiguous so they can be borrowed from a mapping.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
pub struct PackedChunkShape {
    pub decoded: u32,
    pub encoded: u32,
    pub codec: u32,
}

impl PackedChunkShape {
    pub const BYTES: usize = 12;

    pub fn encode(self) -> [u8; Self::BYTES] {
        let mut bytes = [0; Self::BYTES];
        bytes[..4].copy_from_slice(&self.decoded.to_le_bytes());
        bytes[4..8].copy_from_slice(&self.encoded.to_le_bytes());
        bytes[8..].copy_from_slice(&self.codec.to_le_bytes());
        bytes
    }

    pub fn valid(self) -> bool {
        (1..=MAX_CHUNK_BYTES as u32).contains(&self.decoded)
            && (1..=MAX_CHUNK_BYTES as u32).contains(&self.encoded)
            && matches!(self.codec, 1 | 2 | 6 | 8 | 10 | 12 | 14)
    }
}

const _: () = assert!(std::mem::size_of::<PackedChunkShape>() == PackedChunkShape::BYTES);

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
        segment.valid().then_some(segment)
    }

    pub fn valid(&self) -> bool {
        self.bytes != 0
            && self.chunk_offset.checked_add(self.bytes).is_some_and(|end| end <= self.chunk_bytes)
            && self.texture_offset.checked_add(self.bytes).is_some_and(|end| end <= self.tiled_bytes)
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

//! Byte formats for converted geometry and exact decoded archive payloads.

pub const HEADER: [u8; 16] = *b"ODPCGEOM\x01\0\0\0\0\0\0\0";
pub const RECORD_BYTES: usize = 80;
pub const COMPLETE: &str = "complete";
pub const INDEX: &str = "geometry-index.bin";
pub const MIXED_INDEX: &str = "geometry-mixed-index.bin";
pub const MIXED_HEADER: [u8; 16] = *b"ODGEOMIX\x01\0\0\0\0\0\0\0";
pub const LOCATIONS: &str = "geometry-locations.bin";
pub const LOCATIONS_HEADER: [u8; 16] = *b"ODGEOLOC\x01\0\0\0\0\0\0\0";
pub const LOCATION_BYTES: usize = 24;
pub const PAYLOAD_FILE: &str = "geometry-payloads.bin";
pub const PAYLOAD_INDEX: &str = "geometry-payload-index.bin";
pub const PAYLOAD_HEADER: [u8; 16] = *b"ODGEOPAY\x01\0\0\0\0\0\0\0";
pub const PAYLOAD_BYTES: usize = 48;
pub const HASH_DOMAIN: &[u8] = b"Ocean Drive packed geometry v1\0";
pub const MAX_FILES: usize = 8192;
pub const MAX_BINDINGS: usize = 4096;
pub const MAX_CAPTURE_LOGS: usize = 16;
pub const MAX_PACKAGE_REQUESTS: usize = MAX_CAPTURE_LOGS * MAX_BINDINGS;
pub const MAX_VIEW: u32 = 2 << 20;

#[derive(Clone, Copy)]
#[repr(C)]
pub struct Payload {
    pub digest: [u8; 32],
    pub offset: u64,
    pub len: u64,
}

impl Payload {
    pub fn encode(self) -> [u8; PAYLOAD_BYTES] {
        let mut bytes = [0; PAYLOAD_BYTES];
        bytes[..32].copy_from_slice(&self.digest);
        bytes[32..40].copy_from_slice(&self.offset.to_le_bytes());
        bytes[40..].copy_from_slice(&self.len.to_le_bytes());
        bytes
    }

    pub fn decode(bytes: &[u8; PAYLOAD_BYTES]) -> Self {
        Self {
            digest: *bytes.first_chunk().unwrap(),
            offset: u64::from_le_bytes(bytes[32..40].try_into().unwrap()),
            len: u64::from_le_bytes(*bytes.last_chunk().unwrap()),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
pub struct Shape {
    pub codec: u8,
    pub encoded: u32,
    pub intermediate: u32,
    pub decoded: u32,
}

impl Shape {
    pub fn encode(self) -> [u8; 16] {
        let mut bytes = [0; 16];
        bytes[0] = self.codec;
        bytes[4..8].copy_from_slice(&self.encoded.to_le_bytes());
        bytes[8..12].copy_from_slice(&self.intermediate.to_le_bytes());
        bytes[12..16].copy_from_slice(&self.decoded.to_le_bytes());
        bytes
    }

    pub fn decode(bytes: &[u8; 16]) -> Option<Self> {
        if bytes[1..4] != [0; 3] || bytes[0] & !0x1f != 0 { return None; }
        let word = |at| u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap());
        let shape = Self { codec: bytes[0], encoded: word(4), intermediate: word(8), decoded: word(12) };
        (shape.encoded != 0 && shape.decoded != 0
            && (shape.intermediate != 0) == (shape.codec & 1 != 0 && shape.codec & 0x1e != 0)
            && (shape.codec != 0 || shape.encoded == shape.decoded)).then_some(shape)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
pub struct Location {
    pub shape: Shape,
    pub offset: u64,
}

impl Location {
    pub fn encode(self) -> [u8; LOCATION_BYTES] {
        let mut bytes = [0; LOCATION_BYTES];
        bytes[..16].copy_from_slice(&self.shape.encode());
        bytes[16..].copy_from_slice(&self.offset.to_le_bytes());
        bytes
    }

    pub fn decode(bytes: &[u8; LOCATION_BYTES]) -> Option<Self> {
        Some(Self {
            shape: Shape::decode(bytes.first_chunk()?)?,
            offset: u64::from_le_bytes(*bytes.last_chunk()?),
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
#[repr(C)]
pub struct Record {
    pub shape: Shape,
    pub source: [u8; 32],
    pub payload: [u8; 32],
}

// The Windows runtime borrows these tables directly from the original file.
// Keep the existing encoded layout and guard the field offsets used by it.
const _: () = {
    use std::mem::{offset_of, size_of};
    assert!(size_of::<Shape>() == 16 && offset_of!(Shape, encoded) == 4
        && offset_of!(Shape, intermediate) == 8 && offset_of!(Shape, decoded) == 12);
    assert!(size_of::<Location>() == LOCATION_BYTES && offset_of!(Location, offset) == 16);
    assert!(size_of::<Record>() == RECORD_BYTES && offset_of!(Record, source) == 16
        && offset_of!(Record, payload) == 48);
    assert!(size_of::<Payload>() == PAYLOAD_BYTES && offset_of!(Payload, offset) == 32
        && offset_of!(Payload, len) == 40);
};

impl Record {
    pub fn encode(self) -> [u8; RECORD_BYTES] {
        let mut bytes = [0; RECORD_BYTES];
        bytes[..16].copy_from_slice(&self.shape.encode());
        bytes[16..48].copy_from_slice(&self.source);
        bytes[48..].copy_from_slice(&self.payload);
        bytes
    }

    pub fn decode(bytes: &[u8; RECORD_BYTES]) -> Option<Self> {
        Some(Self { shape: Shape::decode(bytes.first_chunk()?)?,
            source: bytes[16..48].try_into().ok()?, payload: *bytes.last_chunk()? })
    }
}

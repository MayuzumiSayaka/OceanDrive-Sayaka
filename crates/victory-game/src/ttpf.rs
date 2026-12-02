//! Seek-based RDS5/ETPF metadata reader for offline texture conversion.
//! Format reference: SixNG `ttpf.rs`, revision 82d48558f562c9a0c5357f7b244b5f7dc5c4db2a.
//! No payload, extracted table or game-specific identifier is embedded here.

use std::io::{self, Read, Seek, SeekFrom};
use std::ops::Range;

fn invalid(message: &'static str) -> io::Error { io::Error::new(io::ErrorKind::InvalidData, message) }
fn word(bytes: &[u8], at: usize) -> u32 { u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap()) }

#[derive(Debug, Clone, Copy)]
pub struct Header {
    pub file_bytes: u64,
    pub virtual_bytes: u64,
    pub chunk_entries: u32,
    pub textures: u32,
    pub index_version: u32,
    index_at: u64,
}

/// Raw descriptor words remain authoritative: inferred mip corrections are
/// deliberately not applied by this metadata reader.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Texture {
    pub id: u64,
    pub words: [u32; 4],
}

impl Texture {
    pub fn width(self) -> u32 { (self.words[0] & 0x3fff) + 1 }
    pub fn height(self) -> u32 { ((self.words[0] >> 14) & 0x3fff) + 1 }
    pub fn format(self) -> u32 { (self.words[1] >> 3) & 0x7f }
    pub fn kind(self) -> u32 { (self.words[1] >> 20) & 15 }
    pub fn declared_mips(self) -> u32 { (self.words[0] >> 28) + 1 }
    pub fn location(self) -> u64 { u64::from(self.words[2]) | u64::from(self.words[3]) << 32 }
    pub fn virtual_start(self) -> u64 { (self.location() & 0x1f_ffff) * 4096 + 4096 }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chunk {
    pub stored: Range<u64>,
    pub virtual_range: Range<u64>,
    pub codec: u8,
}

#[derive(Clone, Copy)]
struct Entry { file: u64, virtual_at: u64, padding: u64, codec: u8 }

fn entry(bytes: [u8; 8]) -> Option<Entry> {
    let (a, b) = (word(&bytes, 0), word(&bytes, 4));
    (a != 0 || b != 0).then_some(Entry {
        file: u64::from(a & 0x03ff_ffff) << 8,
        virtual_at: 4096 + u64::from(b & 0x000f_ffff) * 16384 + u64::from(a >> 30) * 4096,
        padding: u64::from(b >> 20),
        codec: ((a >> 24) & 0x3c) as u8,
    })
}

pub struct Store<R> { reader: R, pub header: Header }

impl<R: Read + Seek> Store<R> {
    pub fn open(mut reader: R) -> io::Result<Self> {
        let file_bytes = reader.seek(SeekFrom::End(0))?;
        reader.seek(SeekFrom::Start(0))?;
        let mut bytes = [0u8; 24];
        reader.read_exact(&mut bytes)?;
        if &bytes[..4] != b"RDS5" { return Err(invalid("not an RDS5 texture store")); }
        let chunk_entries = word(&bytes, 4);
        if chunk_entries < 2 { return Err(invalid("missing chunk terminator")); }
        let index_at = (16 + u64::from(chunk_entries) * 8 + 255) & !255;
        if index_at + 16 > file_bytes { return Err(invalid("chunk table extends past file")); }
        let virtual_bytes = u64::from(word(&bytes, 8)) | u64::from(bytes[12]) << 32;
        reader.seek(SeekFrom::Start(index_at))?;
        let mut index = [0u8; 16];
        reader.read_exact(&mut index)?;
        if &index[..4] != b"ETPF" { return Err(invalid("missing ETPF texture index")); }
        let textures = word(&index, 8);
        if index_at + 16 + u64::from(textures) * 24 > file_bytes {
            return Err(invalid("texture index extends past file"));
        }
        Ok(Self { reader, header: Header { file_bytes, virtual_bytes, chunk_entries,
            textures, index_version: word(&index, 4), index_at } })
    }

    /// Streams adjacent chunk-table records with constant scratch space.
    /// The last record describes the end, rather than a payload chunk.
    pub fn visit_chunks(&mut self, mut visit: impl FnMut(Chunk) -> io::Result<()>) -> io::Result<()> {
        self.reader.seek(SeekFrom::Start(24))?;
        let mut bytes = [0u8; 8];
        self.reader.read_exact(&mut bytes)?;
        let Some(mut previous) = entry(bytes) else { return Ok(()) };
        for _ in 1..self.header.chunk_entries - 1 {
            self.reader.read_exact(&mut bytes)?;
            let Some(next) = entry(bytes) else { break };
            let end = next.file.checked_sub(previous.padding).ok_or_else(|| invalid("chunk padding exceeds extent"))?;
            if previous.file > end || next.file > self.header.file_bytes || previous.virtual_at >= next.virtual_at {
                return Err(invalid("unordered or out-of-file chunk extent"));
            }
            visit(Chunk { stored: previous.file..end, virtual_range: previous.virtual_at..next.virtual_at,
                codec: previous.codec })?;
            previous = next;
        }
        Ok(())
    }

    /// Descriptors and IDs are separate arrays. Read bounded batches rather
    /// than alternating disk seeks per texture or allocating the full index.
    pub fn visit_textures(&mut self, mut visit: impl FnMut(Texture) -> io::Result<()>) -> io::Result<()> {
        const BATCH: usize = 128;
        let mut descriptors = [0u8; BATCH * 16];
        let mut ids = [0u8; BATCH * 8];
        let start = self.header.index_at + 16;
        let count = self.header.textures as usize;
        for first in (0..count).step_by(BATCH) {
            let n = (count - first).min(BATCH);
            self.reader.seek(SeekFrom::Start(start + first as u64 * 16))?;
            self.reader.read_exact(&mut descriptors[..n * 16])?;
            self.reader.seek(SeekFrom::Start(start + count as u64 * 16 + first as u64 * 8))?;
            self.reader.read_exact(&mut ids[..n * 8])?;
            for i in 0..n {
                visit(Texture { id: u64::from_le_bytes(ids[i * 8..i * 8 + 8].try_into().unwrap()),
                    words: std::array::from_fn(|j| word(&descriptors, i * 16 + j * 4)) })?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn fixture() -> Vec<u8> {
        let mut bytes = vec![0u8; 768];
        bytes[..4].copy_from_slice(b"RDS5");
        for (at, value) in [(4, 3u32), (8, 20480), (24, 2), (32, 3), (36, 1),
            (260, 0x27a), (264, 1), (272, 15 | 7 << 14), (276, 98 << 3 | 2 << 20)] {
            bytes[at..at + 4].copy_from_slice(&value.to_le_bytes());
        }
        bytes[256..260].copy_from_slice(b"ETPF");
        bytes[288..296].copy_from_slice(&12345u64.to_le_bytes());
        bytes[512..].fill(171);
        bytes
    }

    #[test]
    fn metadata_streaming_preserves_words_ids_and_extents_without_reading_payload() {
        struct MetadataOnly(Cursor<Vec<u8>>);
        impl Read for MetadataOnly {
            fn read(&mut self, to: &mut [u8]) -> io::Result<usize> {
                assert!(self.0.position() + to.len() as u64 <= 512, "reader touched payload");
                self.0.read(to)
            }
        }
        impl Seek for MetadataOnly {
            fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> { self.0.seek(pos) }
        }
        let mut store = Store::open(MetadataOnly(Cursor::new(fixture()))).unwrap();
        let mut chunks = Vec::new();
        store.visit_chunks(|chunk| { chunks.push(chunk); Ok(()) }).unwrap();
        assert_eq!(chunks, [Chunk { stored: 512..768, virtual_range: 4096..20480, codec: 0 }]);
        let mut textures = Vec::new();
        store.visit_textures(|texture| { textures.push(texture); Ok(()) }).unwrap();
        assert_eq!(textures.len(), 1);
        let texture = textures[0];
        assert_eq!((texture.id, texture.width(), texture.height(), texture.format(), texture.kind(), texture.virtual_start()),
            (12345, 16, 8, 98, 2, 4096));
    }

    #[test]
    fn texture_batches_preserve_order_across_the_partial_last_batch() {
        let count = 259usize;
        let mut bytes = fixture();
        bytes.resize(272 + count * 24, 0);
        bytes[264..268].copy_from_slice(&(count as u32).to_le_bytes());
        for i in 0..count {
            bytes[272 + i * 16..276 + i * 16].copy_from_slice(&(i as u32).to_le_bytes());
            let at = 272 + count * 16 + i * 8;
            bytes[at..at + 8].copy_from_slice(&(i as u64 + 1000).to_le_bytes());
        }
        let mut store = Store::open(Cursor::new(bytes)).unwrap();
        let mut seen = 0usize;
        store.visit_textures(|texture| {
            assert_eq!(texture.id, seen as u64 + 1000);
            assert_eq!(texture.words[0], seen as u32);
            seen += 1;
            Ok(())
        }).unwrap();
        assert_eq!(seen, count);
    }

    #[test]
    fn invalid_chunk_extent_is_not_exposed() {
        let mut bytes = fixture();
        bytes[32..36].copy_from_slice(&4u32.to_le_bytes());
        let mut store = Store::open(Cursor::new(bytes)).unwrap();
        let error = store.visit_chunks(|_| panic!("invalid chunk was exposed")).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn file_counts_cannot_trigger_unbounded_allocations_and_virtual_size_is_40_bit() {
        let mut bytes = fixture();
        bytes[12] = 3;
        assert_eq!(Store::open(Cursor::new(bytes.clone())).unwrap().header.virtual_bytes, 3u64 << 32 | 20480);
        bytes[4..8].copy_from_slice(&u32::MAX.to_le_bytes());
        assert_eq!(Store::open(Cursor::new(bytes)).err().unwrap().kind(), io::ErrorKind::InvalidData);
        let mut bytes = fixture();
        bytes[264..268].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(Store::open(Cursor::new(bytes)).is_err());
    }
}
